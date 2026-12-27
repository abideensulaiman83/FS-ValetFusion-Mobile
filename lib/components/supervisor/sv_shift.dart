// lib/components/supervisor/sv_shift.dart
//
// Shift mode and SOS widgets for the supervisor screen:
//  * [ShiftStartCard]  - one big "Start shift" button (one-handed);
//  * [ShiftActiveCard] - running clock, "At <property>" / "Unknown location", distance travelled,
//                        last report, "End shift";
//  * [SosHoldButton]   - press and hold 2 s (ring fills, haptic ticks); a short press or a finger
//                        that slides away does nothing;
//  * [showSosConfirm]  - sheet with an optional note; only its red button sends;
//  * [showSosHoldDialog] - the same hold button for the menu entry;
//  * [ShiftDayLine]    - History: shift hours of a day and the small timeline of places.
import 'dart:async';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import '../../l10n/app_strings.dart';
import '../../services/supervision_models.dart';
import '../../services/supervision_shift.dart';
import '../../theme/app_theme.dart';
import 'sv_ui.dart';

/// "H:MM:SS" shift clock (digits always left-to-right).
String shiftClock(Duration d) {
  var s = d.inSeconds < 0 ? 0 : d.inSeconds;
  String two(int n) => n.toString().padLeft(2, '0');
  return '${s ~/ 3600}:${two(s % 3600 ~/ 60)}:${two(s % 60)}';
}

/// What the live line says: "At Mall" / "Unknown location" / "Waiting for GPS".
String shiftPlaceLine(BuildContext context, {required bool hasFix, required String? propertyName}) {
  if (!hasFix) return tr(context, 'Waiting for GPS');
  return propertyName == null ? tr(context, 'Unknown location') : tr(context, 'At {property}', {'property': propertyName});
}

class ShiftStartCard extends StatelessWidget {
  final bool busy;
  final VoidCallback? onStart;
  const ShiftStartCard({super.key, required this.busy, required this.onStart});

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    return SvCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Icon(Icons.work_history_outlined, color: vf.live, size: 28),
          const SizedBox(width: 10),
          Expanded(
            child: Text(tr(context, 'Start your shift when you begin work. Your location is recorded until you end it.'),
                style: TextStyle(color: vf.textBody)),
          ),
        ]),
        const SizedBox(height: 12),
        FilledButton.icon(
          key: const ValueKey('start-shift'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(76), textStyle: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
          onPressed: busy ? null : onStart,
          icon: busy
              ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5))
              : const Icon(Icons.play_circle_fill, size: 30),
          label: Text(tr(context, 'Start shift')),
        ),
      ]),
    );
  }
}

class ShiftActiveCard extends StatelessWidget {
  final SvShift shift;
  final String placeLine;
  final bool atProperty;
  final double travelledM;
  final DateTime? lastReport;
  final bool busy;
  final VoidCallback? onEnd;
  const ShiftActiveCard({
    super.key,
    required this.shift,
    required this.placeLine,
    required this.atProperty,
    required this.travelledM,
    required this.lastReport,
    required this.busy,
    required this.onEnd,
  });

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    return SvCard(
      color: vf.successSoft,
      borderColor: vf.success.withValues(alpha: 0.45),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Icon(Icons.work_history, color: vf.success),
          const SizedBox(width: 8),
          Expanded(
            child: Text(tr(context, 'Shift in progress'), style: TextStyle(fontWeight: FontWeight.w800, fontSize: 17, color: vf.success)),
          ),
          Text(tr(context, 'Since {time}', {'time': svTime(context, shift.startedAt)}), style: TextStyle(color: vf.textSecondary, fontSize: 13)),
        ]),
        const SizedBox(height: 8),
        Center(child: ShiftClock(since: shift.startedAt)),
        Center(child: Text(tr(context, 'Shift time'), style: TextStyle(color: vf.textSecondary))),
        const SizedBox(height: 10),
        Row(children: [
          Icon(atProperty ? Icons.location_on : Icons.location_searching, color: atProperty ? vf.success : vf.textSecondary),
          const SizedBox(width: 8),
          Expanded(child: Text(placeLine, key: const ValueKey('shift-place'), style: TextStyle(fontWeight: FontWeight.w700, fontSize: 16, color: vf.textPrimary))),
        ]),
        const SizedBox(height: 4),
        Row(children: [
          Icon(Icons.route, size: 20, color: vf.textSecondary),
          const SizedBox(width: 8),
          Expanded(child: Text(tr(context, 'Travelled {d}', {'d': svDistance(context, travelledM)}), style: TextStyle(color: vf.textBody))),
        ]),
        if (lastReport != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Row(children: [
              Icon(Icons.cloud_done_outlined, size: 20, color: vf.textSecondary),
              const SizedBox(width: 8),
              Expanded(child: Text(tr(context, 'Last report {time}', {'time': svTime(context, lastReport!)}), style: TextStyle(color: vf.textBody))),
            ]),
          ),
        const SizedBox(height: 14),
        FilledButton.icon(
          key: const ValueKey('end-shift'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(60), backgroundColor: vf.danger, foregroundColor: Colors.white),
          onPressed: busy ? null : onEnd,
          icon: busy
              ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2.5, color: Colors.white))
              : const Icon(Icons.stop_circle_outlined),
          label: Text(tr(context, 'End shift')),
        ),
      ]),
    );
  }
}

/// The running shift clock.
class ShiftClock extends StatefulWidget {
  final DateTime since;
  const ShiftClock({super.key, required this.since});

  @override
  State<ShiftClock> createState() => _ShiftClockState();
}

class _ShiftClockState extends State<ShiftClock> {
  Timer? _t;

  @override
  void initState() {
    super.initState();
    _t = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Text(
        shiftClock(DateTime.now().difference(widget.since)),
        key: const ValueKey('shift-clock'),
        textDirection: TextDirection.ltr,
        style: AppTheme.numeral(size: 44, color: context.vf.textPrimary),
      );
}

// ---------------------------------------------------------------------------------------------
// SOS

/// Red round button that fills as it is held; [onHeld] fires once after [kSosHold].
class SosHoldButton extends StatefulWidget {
  final VoidCallback onHeld;
  final bool enabled;
  const SosHoldButton({super.key, required this.onHeld, this.enabled = true});

  @override
  State<SosHoldButton> createState() => _SosHoldButtonState();
}

class _SosHoldButtonState extends State<SosHoldButton> with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_onTick);
  Duration _elapsed = Duration.zero;
  int _lastTick = 0;

  void _onTick(Duration elapsed) {
    _elapsed = elapsed;
    final secondsTick = elapsed.inMilliseconds ~/ 500;
    if (secondsTick != _lastTick && !sosHoldReached(elapsed)) {
      _lastTick = secondsTick;
      HapticFeedback.selectionClick();
    }
    if (sosHoldReached(elapsed)) {
      _ticker.stop();
      HapticFeedback.heavyImpact();
      setState(() => _elapsed = Duration.zero);
      widget.onHeld();
      return;
    }
    setState(() {});
  }

  void _down() {
    if (!widget.enabled || _ticker.isActive) return;
    _lastTick = 0;
    HapticFeedback.lightImpact();
    _ticker.start();
  }

  void _up() {
    if (_ticker.isActive) _ticker.stop();
    if (_elapsed != Duration.zero) setState(() => _elapsed = Duration.zero);
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    final progress = sosHoldProgress(_elapsed);
    final holding = _ticker.isActive;
    return Semantics(
      button: true,
      label: tr(context, 'SOS - press and hold for 2 seconds'),
      onLongPress: widget.enabled ? widget.onHeld : null,
      child: Listener(
        onPointerDown: (_) => _down(),
        onPointerUp: (_) => _up(),
        onPointerCancel: (_) => _up(),
        child: Container(
          key: const ValueKey('sos-hold'),
          constraints: const BoxConstraints(minHeight: 64),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: BoxDecoration(
            color: vf.dangerSoft,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: vf.danger, width: holding ? 3 : 1.5),
          ),
          child: Row(children: [
            SizedBox(
              width: 48,
              height: 48,
              child: Stack(alignment: Alignment.center, children: [
                CircularProgressIndicator(value: progress, strokeWidth: 5, color: vf.danger, backgroundColor: vf.danger.withValues(alpha: 0.2)),
                Icon(Icons.sos, color: vf.danger, size: 26),
              ]),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                Text(tr(context, 'SOS'), style: TextStyle(fontWeight: FontWeight.w900, fontSize: 18, color: vf.danger)),
                Text(holding ? tr(context, 'Keep holding...') : tr(context, 'Press and hold for 2 seconds to call for help'),
                    style: TextStyle(color: vf.textBody, fontSize: 13)),
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}

/// The confirmation after the hold: optional note, then the red Send button. Returns the note
/// ('' for none) when the supervisor confirms, null when they cancel.
Future<String?> showSosConfirm(BuildContext context) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    isDismissible: true,
    builder: (ctx) => const _SosConfirmSheet(),
  );
}

class _SosConfirmSheet extends StatefulWidget {
  const _SosConfirmSheet();

  @override
  State<_SosConfirmSheet> createState() => _SosConfirmSheetState();
}

class _SosConfirmSheetState extends State<_SosConfirmSheet> {
  final _note = TextEditingController();

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.sos, color: vf.danger, size: 44),
            const SizedBox(height: 8),
            Text(tr(context, 'Send an SOS?'), textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 6),
            Text(tr(context, 'Head office is alerted at once with your current location.'), textAlign: TextAlign.center, style: TextStyle(color: vf.textBody)),
            const SizedBox(height: 14),
            TextField(
              controller: _note,
              maxLines: 2,
              maxLength: 300,
              decoration: InputDecoration(labelText: tr(context, 'What is happening? (optional)'), border: const OutlineInputBorder()),
            ),
            const SizedBox(height: 8),
            FilledButton.icon(
              key: const ValueKey('sos-send'),
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(60), backgroundColor: vf.danger, foregroundColor: Colors.white),
              onPressed: () => Navigator.pop(context, _note.text.trim()),
              icon: const Icon(Icons.send),
              label: Text(tr(context, 'Send SOS')),
            ),
            const SizedBox(height: 8),
            TextButton(onPressed: () => Navigator.pop(context), child: Text(tr(context, 'Cancel'))),
          ]),
        ),
      ),
    );
  }
}

/// Menu entry: a small dialog holding the same press-and-hold button. true = held through.
Future<bool> showSosHoldDialog(BuildContext context) async {
  final held = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(tr(ctx, 'SOS')),
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(tr(ctx, 'Hold the button for 2 seconds. Nothing is sent until you confirm.')),
        const SizedBox(height: 12),
        SosHoldButton(onHeld: () => Navigator.pop(ctx, true)),
      ]),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr(ctx, 'Cancel')))],
    ),
  );
  return held == true;
}

// ---------------------------------------------------------------------------------------------
// History

/// "Shift 8 h 10 min" and, when the server sent them, today's places as a small timeline.
class ShiftDayLine extends StatelessWidget {
  final ShiftDay day;
  const ShiftDayLine({super.key, required this.day});

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    final places = day.places;
    final km = day.distanceKm;
    final noSignal = day.minutesNoSignal();
    Color segColor(SvShiftPlace p) => p.noSignal ? vf.warning : (p.atProperty ? vf.success : vf.textSecondary);
    final small = TextStyle(color: vf.textSecondary, fontSize: 13);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: SvCard(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(Icons.work_history_outlined, color: vf.live, size: 22),
            const SizedBox(width: 8),
            Expanded(child: Text(tr(context, 'Shift hours'), style: TextStyle(fontWeight: FontWeight.w700, color: vf.textPrimary))),
            Text(svDuration(context, day.minutes()), key: const ValueKey('shift-hours'), style: TextStyle(fontWeight: FontWeight.w800, color: vf.textPrimary)),
          ]),
          if (km != null || day.hasBreakdown)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Wrap(spacing: 12, runSpacing: 2, children: [
                if (km != null)
                  Text(tr(context, 'Travelled {d}', {'d': svDistance(context, km * 1000)}), key: const ValueKey('shift-km'), style: small),
                if (day.hasBreakdown) ...[
                  Text(tr(context, 'At properties {d}', {'d': svDuration(context, day.minutesAtProperties())}),
                      key: const ValueKey('shift-at-properties'), style: TextStyle(color: vf.success, fontSize: 13)),
                  Text(tr(context, 'Unknown location {d}', {'d': svDuration(context, day.minutesUnknown())}),
                      key: const ValueKey('shift-unknown'), style: small),
                  if (noSignal > 0)
                    Text(tr(context, 'No signal {d}', {'d': svDuration(context, noSignal)}), style: TextStyle(color: vf.warning, fontSize: 13)),
                ],
              ]),
            ),
          // Compact timeline: one bar, each segment as wide as its share of the day (mirrors in Arabic).
          if (places.any((p) => p.durationMinutes() > 0))
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: SizedBox(
                  height: 8,
                  child: Row(children: [
                    for (final p in places)
                      if (p.durationMinutes() > 0) Expanded(flex: p.durationMinutes(), child: Container(color: segColor(p))),
                  ]),
                ),
              ),
            ),
          for (final p in places)
            Padding(
              padding: const EdgeInsetsDirectional.only(top: 6, start: 4),
              child: Row(children: [
                Icon(p.noSignal ? Icons.signal_cellular_off : (p.atProperty ? Icons.location_on : Icons.location_searching),
                    size: 16, color: segColor(p)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                      p.noSignal ? tr(context, 'No signal') : (p.name ?? tr(context, 'Unknown location')),
                      style: TextStyle(color: p.atProperty ? vf.textBody : vf.textSecondary, fontSize: 13.5)),
                ),
                Text(
                  p.to == null ? '${svTime(context, p.from)} -' : '${svTime(context, p.from)} - ${svTime(context, p.to!)}',
                  textDirection: TextDirection.ltr,
                  style: TextStyle(color: vf.textSecondary, fontSize: 12.5),
                ),
              ]),
            ),
        ]),
      ),
    );
  }
}
