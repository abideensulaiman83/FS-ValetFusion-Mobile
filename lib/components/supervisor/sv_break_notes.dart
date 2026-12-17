// lib/components/supervisor/sv_break_notes.dart
//
// Break: [askBreakReason] (Prayer / Meal / Rest / Other chips) and [BreakCard] - the running break
// clock with time left, turning amber near maxBreakMin and red once over (one vibration and a
// message at each step), and a large "End break" button.
// Notes: [showNoteComposer] (note or incident, text, up to 3 photos) and [SvNotesList].
import 'dart:async';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import '../../l10n/app_strings.dart';
import '../../services/supervision_api.dart' show isSupervisionNetworkError;
import '../../services/supervision_logic.dart';
import '../../services/supervision_models.dart';
import '../../services/supervision_photos.dart';
import '../../services/supervisor_tracker.dart';
import '../../theme/app_theme.dart';
import 'sv_ui.dart';

IconData breakReasonIcon(String reason) {
  switch (reason) {
    case 'Prayer':
      return Icons.mosque_outlined;
    case 'Meal':
      return Icons.restaurant_outlined;
    case 'Rest':
      return Icons.weekend_outlined;
  }
  return Icons.more_horiz;
}

/// The break reason (English label, or what was typed for Other). Null = cancelled.
Future<String?> askBreakReason(BuildContext context, {required int maxBreakMin}) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) => _BreakReasonSheet(maxBreakMin: maxBreakMin),
  );
}

class _BreakReasonSheet extends StatefulWidget {
  final int maxBreakMin;
  const _BreakReasonSheet({required this.maxBreakMin});

  @override
  State<_BreakReasonSheet> createState() => _BreakReasonSheetState();
}

class _BreakReasonSheetState extends State<_BreakReasonSheet> {
  String? _reason;
  final _other = TextEditingController();

  @override
  void dispose() {
    _other.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
            Text(tr(context, 'Start a break'), style: Theme.of(context).textTheme.titleLarge),
            if (widget.maxBreakMin > 0)
              Text(tr(context, 'Breaks can last up to {n} min.', {'n': widget.maxBreakMin}), style: TextStyle(color: vf.textSecondary)),
            const SizedBox(height: 16),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: kBreakReasons.map((r) {
                final selected = _reason == r;
                return ChoiceChip(
                  showCheckmark: false,
                  avatar: Icon(breakReasonIcon(r), size: 20, color: selected ? Theme.of(context).colorScheme.onPrimary : vf.textSecondary),
                  label: Text(tr(context, r)),
                  labelStyle: TextStyle(
                      fontSize: 15, fontWeight: FontWeight.w600, color: selected ? Theme.of(context).colorScheme.onPrimary : vf.textPrimary),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  selected: selected,
                  selectedColor: Theme.of(context).colorScheme.primary,
                  onSelected: (_) => setState(() => _reason = r),
                );
              }).toList(),
            ),
            if (_reason == 'Other') ...[
              const SizedBox(height: 12),
              TextField(
                controller: _other,
                autofocus: true,
                maxLength: 80,
                decoration: InputDecoration(labelText: tr(context, 'Reason (optional)')),
              ),
            ],
            const SizedBox(height: 16),
            FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
              onPressed: _reason == null
                  ? null
                  : () => Navigator.pop(context, _reason == 'Other' && _other.text.trim().isNotEmpty ? _other.text.trim() : _reason),
              icon: const Icon(Icons.free_breakfast_outlined),
              label: Text(tr(context, 'Start break')),
            ),
          ]),
        ),
      ),
    );
  }
}

/// The break in progress: clock, time left, progress against the limit, End break.
class BreakCard extends StatefulWidget {
  final SvBreak brk;
  final int maxBreakMin;
  final bool busy;
  final bool serverSaysOver;
  final VoidCallback onEnd;
  const BreakCard({super.key, required this.brk, required this.maxBreakMin, required this.onEnd, this.busy = false, this.serverSaysOver = false});

  @override
  State<BreakCard> createState() => _BreakCardState();
}

class _BreakCardState extends State<BreakCard> {
  Timer? _t;
  BreakPhase? _lastPhase;

  @override
  void initState() {
    super.initState();
    _t = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    _lastPhase = _clock.phase(DateTime.now());
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  BreakClock get _clock => BreakClock(startedAt: widget.brk.startedAt, maxMin: widget.maxBreakMin);

  void _tick() {
    if (!mounted) return;
    final phase = _clock.phase(DateTime.now());
    if (phase != _lastPhase && _lastPhase != null && phase != BreakPhase.running) {
      HapticFeedback.heavyImpact();
      final vf = context.vf;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        backgroundColor: phase == BreakPhase.over ? vf.danger : vf.warning,
        content: Text(phase == BreakPhase.over
            ? tr(context, 'Your break time is over. Please end your break.')
            : tr(context, '{n} min of your break left.', {'n': _clock.warnBeforeMin})),
      ));
    }
    _lastPhase = phase;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    final now = DateTime.now();
    final clock = _clock;
    var phase = clock.phase(now);
    if (widget.serverSaysOver) phase = BreakPhase.over;
    final color = switch (phase) { BreakPhase.running => vf.live, BreakPhase.nearEnd => vf.warning, BreakPhase.over => vf.danger };
    final soft = switch (phase) { BreakPhase.running => vf.infoSoft, BreakPhase.nearEnd => vf.warningSoft, BreakPhase.over => vf.dangerSoft };
    final remaining = clock.remaining(now);
    final reason = widget.brk.reason;
    return SvCard(
      color: soft,
      borderColor: color.withValues(alpha: 0.4),
      padding: const EdgeInsets.all(18),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Icon(reason == null ? Icons.free_breakfast_outlined : breakReasonIcon(reason), color: color, size: 26),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              reason == null ? tr(context, 'On a break') : tr(context, 'On a break - {reason}', {'reason': tr(context, reason)}),
              style: TextStyle(fontWeight: FontWeight.w700, fontSize: 17, color: vf.textPrimary),
            ),
          ),
          Text(tr(context, 'Since {time}', {'time': svTime(context, widget.brk.startedAt)}), style: TextStyle(color: vf.textSecondary, fontSize: 13)),
        ]),
        const SizedBox(height: 10),
        Center(
          child: Semantics(
            liveRegion: false,
            label: tr(context, 'Break time'),
            child: Text(svClock(clock.elapsed(now)), textDirection: TextDirection.ltr, style: AppTheme.numeral(size: 48, color: color)),
          ),
        ),
        if (clock.hasLimit) ...[
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: LinearProgressIndicator(value: clock.progress(now), minHeight: 8, color: color, backgroundColor: color.withValues(alpha: 0.18)),
          ),
          const SizedBox(height: 6),
          Text(
            phase == BreakPhase.over
                ? tr(context, 'Over by {d}', {'d': svClock(remaining)})
                : tr(context, '{d} left of {n} min', {'d': svClock(remaining), 'n': widget.maxBreakMin}),
            textAlign: TextAlign.center,
            style: TextStyle(color: phase == BreakPhase.running ? vf.textBody : color, fontWeight: FontWeight.w600),
          ),
        ],
        const SizedBox(height: 14),
        FilledButton.icon(
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54), backgroundColor: color, foregroundColor: Colors.white),
          onPressed: widget.busy ? null : widget.onEnd,
          icon: widget.busy ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.play_arrow_rounded),
          label: Text(tr(context, 'End break')),
        ),
      ]),
    );
  }
}

// ---------------------------------------------------------------------------------------------
// Notes / incidents

/// Sheet to write a note or report an incident (text + up to 3 photos). Returns the sent note.
Future<SvNote?> showNoteComposer(BuildContext context, {String type = 'NOTE', String? propertyName}) {
  return showModalBottomSheet<SvNote>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (ctx) => _NoteComposer(initialType: type, propertyName: propertyName),
  );
}

class _NoteComposer extends StatefulWidget {
  final String initialType;
  final String? propertyName;
  const _NoteComposer({required this.initialType, this.propertyName});

  @override
  State<_NoteComposer> createState() => _NoteComposerState();
}

class _NoteComposerState extends State<_NoteComposer> {
  late String _type = widget.initialType;
  final _text = TextEditingController();
  final List<String> _photos = [];
  bool _busy = false;
  String? _error;

  static const int maxPhotos = 3;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _addPhoto(bool camera) async {
    try {
      final p = await pickSvPhoto(camera: camera);
      if (p != null && mounted) setState(() => _photos.add(p));
    } catch (_) {
      if (mounted) {
        setState(() => _error = tr(context, 'Camera access is off. Allow the camera for this app in your phone settings, then try again.'));
      }
    }
  }

  Future<void> _send() async {
    final text = _text.text.trim();
    if (text.isEmpty) {
      setState(() => _error = tr(context, 'Write what happened first.'));
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final note = await SupervisorTracker.instance.addNote(type: _type, text: text, photoPaths: List.of(_photos));
      HapticFeedback.mediumImpact();
      if (mounted) Navigator.pop(context, note);
    } catch (e) {
      if (mounted) {
        setState(() => _error = isSupervisionNetworkError(e)
            ? tr(context, 'No connection. Your note is still here - try again when you have signal.')
            : e.toString().replaceAll('Exception: ', ''));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    final incident = _type == 'INCIDENT';
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
          Text(incident ? tr(context, 'Report an incident') : tr(context, 'Add a note'), style: Theme.of(context).textTheme.titleLarge),
          if (widget.propertyName != null) Text(widget.propertyName!, style: TextStyle(color: vf.textSecondary)),
          const SizedBox(height: 14),
          SegmentedButton<String>(
            style: SegmentedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
            segments: [
              ButtonSegment(value: 'NOTE', icon: const Icon(Icons.sticky_note_2_outlined), label: Text(tr(context, 'Note'))),
              ButtonSegment(value: 'INCIDENT', icon: const Icon(Icons.report_outlined), label: Text(tr(context, 'Incident'))),
            ],
            selected: {_type},
            onSelectionChanged: _busy ? null : (s) => setState(() => _type = s.first),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _text,
            minLines: 3,
            maxLines: 6,
            maxLength: 1000,
            textCapitalization: TextCapitalization.sentences,
            decoration: InputDecoration(
              labelText: incident ? tr(context, 'What happened?') : tr(context, 'Note'),
              hintText: incident ? tr(context, 'Who, what, where - and what was done about it') : null,
              alignLabelWithHint: true,
            ),
          ),
          Text(tr(context, 'Photos ({n} of {max})', {'n': _photos.length, 'max': maxPhotos}), style: TextStyle(color: vf.textSecondary, fontSize: 13)),
          const SizedBox(height: 8),
          Wrap(spacing: 10, runSpacing: 10, children: [
            for (var i = 0; i < _photos.length; i++)
              Stack(clipBehavior: Clip.none, children: [
                InkWell(onTap: () => openSvPhoto(context, path: _photos[i]), child: SvPhoto(path: _photos[i], size: 76)),
                PositionedDirectional(
                  top: -8,
                  end: -8,
                  child: IconButton.filledTonal(
                    visualDensity: VisualDensity.compact,
                    tooltip: tr(context, 'Remove photo'),
                    onPressed: _busy ? null : () => setState(() => _photos.removeAt(i)),
                    icon: const Icon(Icons.close, size: 16),
                  ),
                ),
              ]),
            if (_photos.length < maxPhotos) ...[
              _addTile(context, Icons.add_a_photo_outlined, tr(context, 'Camera'), () => _addPhoto(true)),
              _addTile(context, Icons.photo_library_outlined, tr(context, 'Gallery'), () => _addPhoto(false)),
            ],
          ]),
          if (_error != null) ...[
            const SizedBox(height: 10),
            Text(_error!, style: TextStyle(color: vf.danger)),
          ],
          const SizedBox(height: 16),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(54),
              backgroundColor: incident ? vf.danger : null,
              foregroundColor: incident ? Colors.white : null,
            ),
            onPressed: _busy ? null : _send,
            icon: _busy ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.send),
            label: Text(incident ? tr(context, 'Send incident report') : tr(context, 'Save note')),
          ),
        ]),
      ),
    );
  }

  Widget _addTile(BuildContext context, IconData icon, String label, VoidCallback onTap) {
    final vf = context.vf;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: _busy ? null : onTap,
      child: Container(
        width: 76,
        height: 76,
        decoration: BoxDecoration(color: vf.card2, borderRadius: BorderRadius.circular(10), border: Border.all(color: vf.line)),
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Icon(icon, color: vf.textSecondary),
          const SizedBox(height: 4),
          Text(label, style: TextStyle(fontSize: 11, color: vf.textSecondary), overflow: TextOverflow.ellipsis),
        ]),
      ),
    );
  }
}

/// Today's notes and incidents, newest first.
class SvNotesList extends StatelessWidget {
  final List<SvNote> notes;
  const SvNotesList({super.key, required this.notes});

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    return Column(
      children: notes.map((n) {
        final color = n.isIncident ? vf.danger : vf.live;
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: SvCard(
            padding: const EdgeInsets.all(12),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(color: n.isIncident ? vf.dangerSoft : vf.infoSoft, borderRadius: BorderRadius.circular(10)),
                child: Icon(n.isIncident ? Icons.report_outlined : Icons.sticky_note_2_outlined, color: color, size: 20),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    Expanded(
                      child: Text(n.isIncident ? tr(context, 'Incident') : tr(context, 'Note'),
                          style: TextStyle(fontWeight: FontWeight.w700, color: color, fontSize: 13)),
                    ),
                    Text(svTime(context, n.at), style: TextStyle(color: vf.textSecondary, fontSize: 12)),
                  ]),
                  const SizedBox(height: 2),
                  Text(n.text, style: TextStyle(color: vf.textBody)),
                  if (n.photoCount > 0) ...[
                    const SizedBox(height: 8),
                    Wrap(spacing: 6, runSpacing: 6, children: [
                      for (final u in n.photoUrls) InkWell(onTap: () => openSvPhoto(context, url: u), child: SvPhoto(url: u, size: 56, radius: 8)),
                      if (n.photoUrls.isEmpty)
                        for (final p in n.localPhotoPaths) InkWell(onTap: () => openSvPhoto(context, path: p), child: SvPhoto(path: p, size: 56, radius: 8)),
                    ]),
                  ],
                ]),
              ),
            ]),
          ),
        );
      }).toList(),
    );
  }
}
