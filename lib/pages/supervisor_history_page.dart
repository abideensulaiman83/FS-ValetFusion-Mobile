// lib/pages/supervisor_history_page.dart
//
// SUPERVISOR History tab: one month at a time (GET /me/visits + GET /me/shifts, same from&to;
// < > to change month). Each day shows its shift hours, km, time at properties / unknown and the
// place timeline when there was a shift.
// Totals on top - days worked, hours on duty, visits, minutes outside the radius - then the
// visits grouped by day, newest first, each with check-in/out times, duration, minutes on site
// and outside, the check-in photo thumbnail and the notes / incidents of the visit. Tapping a
// visit opens its details.
import 'package:material_ui/material_ui.dart';
import '../components/supervisor/sv_break_notes.dart' show SvNotesList;
import '../components/supervisor/sv_shift.dart';
import '../components/supervisor/sv_ui.dart';
import '../l10n/app_strings.dart';
import '../services/supervision_logic.dart';
import '../services/supervision_models.dart';
import '../services/supervision_shift.dart';
import '../services/supervisor_tracker.dart';
import '../theme/app_theme.dart';

/// Visits grouped by local check-in day, newest day first and newest visit first within a day.
List<MapEntry<DateTime, List<SvVisit>>> groupVisitsByDay(List<SvVisit> visits) {
  final map = <DateTime, List<SvVisit>>{};
  for (final v in visits) {
    final d = DateTime(v.checkInAt.year, v.checkInAt.month, v.checkInAt.day);
    map.putIfAbsent(d, () => []).add(v);
  }
  final days = map.entries.toList()..sort((a, b) => b.key.compareTo(a.key));
  for (final e in days) {
    e.value.sort((a, b) => b.checkInAt.compareTo(a.checkInAt));
  }
  return days;
}

class SupervisorHistoryView extends StatefulWidget {
  const SupervisorHistoryView({super.key});

  @override
  State<SupervisorHistoryView> createState() => SupervisorHistoryViewState();
}

class SupervisorHistoryViewState extends State<SupervisorHistoryView> {
  DateTime _month = DateTime(DateTime.now().year, DateTime.now().month);
  final Map<DateTime, List<SvVisit>> _cache = {};
  final Map<DateTime, List<SvShift>> _shiftCache = {};
  String? _error;
  bool _loading = false;

  bool get _isCurrentMonth {
    final now = DateTime.now();
    return _month.year == now.year && _month.month == now.month;
  }

  @override
  void initState() {
    super.initState();
    reload();
  }

  Future<void> reload() async {
    final api = SupervisorTracker.instance.api;
    if (api == null || _loading) return;
    final month = _month;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final (from, to) = monthRange(month, DateTime.now());
      // Visits and shifts of the same month in parallel. A failing shifts call never hides the
      // visits; an older server (no /me/shifts) may still send them inside /me/visits.
      final shiftsFuture = api.shifts(from, to).then<List<SvShift>?>((s) => s, onError: (_) => null);
      final list = await api.visits(from, to);
      final fetched = await shiftsFuture;
      final shifts = (fetched == null || fetched.isEmpty) && api.lastShifts.isNotEmpty ? api.lastShifts : (fetched ?? const <SvShift>[]);
      if (mounted) {
        setState(() {
          _cache[month] = list;
          _shiftCache[month] = shifts;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString().replaceAll('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _go(int delta) {
    final next = DateTime(_month.year, _month.month + delta);
    final now = DateTime.now();
    if (next.isAfter(DateTime(now.year, now.month))) return;
    setState(() => _month = next);
    // Past months do not change: load once; the current month always reloads.
    if (!_cache.containsKey(next) || _isCurrentMonth) reload();
  }

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    final visits = _cache[_month];
    final groups = groupVisitsByDay(visits ?? const []);
    final shiftDays = shiftsByDay(_shiftCache[_month] ?? const []);
    final visitsByDay = {for (final g in groups) g.key: g.value};
    // Days with visits and/or a shift, newest first.
    final days = {...visitsByDay.keys, ...shiftDays.keys}.toList()..sort((a, b) => b.compareTo(a));
    final summary = summarizeMonth(visits ?? const [], _month);
    return RefreshIndicator(
      onRefresh: reload,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Row(children: [
            IconButton(
              tooltip: tr(context, 'Previous month'),
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              onPressed: _loading ? null : () => _go(-1),
              icon: const Icon(Icons.chevron_left), // mirrors itself in Arabic
            ),
            Expanded(
              child: Text(
                MaterialLocalizations.of(context).formatMonthYear(_month),
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
            IconButton(
              tooltip: tr(context, 'Next month'),
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              onPressed: _loading || _isCurrentMonth ? null : () => _go(1),
              icon: const Icon(Icons.chevron_right),
            ),
          ]),
          const SizedBox(height: 8),
          LayoutBuilder(builder: (context, c) {
            final w = (c.maxWidth - 10) / 2;
            String v(String s) => visits == null ? '—' : s;
            return Wrap(spacing: 10, runSpacing: 10, children: [
              _Stat(width: w, icon: Icons.event_available, color: vf.live, label: tr(context, 'Days worked'), value: v('${summary.daysWorked}')),
              _Stat(width: w, icon: Icons.timer_outlined, color: vf.success, label: tr(context, 'On duty'), value: v(svDuration(context, summary.minutesOnDuty))),
              _Stat(width: w, icon: Icons.apartment, color: vf.brass, label: tr(context, 'Visits'), value: v('${summary.visits}')),
              _Stat(
                width: w,
                icon: Icons.directions_walk,
                color: summary.minutesOutside > 0 ? vf.warning : vf.textSecondary,
                label: tr(context, 'Outside the radius'),
                value: v(svDuration(context, summary.minutesOutside)),
              ),
            ]);
          }),
          const SizedBox(height: 8),
          if (visits == null && _loading) ...[
            const SizedBox(height: 8),
            for (var i = 0; i < 3; i++)
              Container(height: 76, margin: const EdgeInsets.only(bottom: 10), decoration: BoxDecoration(color: vf.line, borderRadius: BorderRadius.circular(16))),
          ],
          if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Column(children: [
                Text(_error!, textAlign: TextAlign.center, style: TextStyle(color: vf.danger)),
                TextButton(onPressed: reload, child: Text(tr(context, 'Try again'))),
              ]),
            ),
          if (visits != null && visits.isEmpty && shiftDays.isEmpty)
            Padding(
              padding: const EdgeInsets.all(32),
              child: Column(children: [
                Icon(Icons.event_busy, size: 40, color: vf.textSecondary),
                const SizedBox(height: 8),
                Text(tr(context, 'No visits this month.'), textAlign: TextAlign.center, style: TextStyle(color: vf.textSecondary)),
              ]),
            ),
          for (final day in days) ...[
            Padding(
              padding: const EdgeInsets.only(top: 14, bottom: 6),
              child: Row(children: [
                Expanded(
                  child: Text(MaterialLocalizations.of(context).formatFullDate(day), style: TextStyle(fontWeight: FontWeight.w700, color: vf.textPrimary)),
                ),
                if (visitsByDay[day] != null)
                  Text(tr(context, 'Total {d}', {'d': svDuration(context, visitsByDay[day]!.fold<int>(0, (s, v) => s + v.durationMinutes()))}),
                      style: TextStyle(color: vf.textSecondary)),
              ]),
            ),
            if (shiftDays[day] != null) ShiftDayLine(day: shiftDays[day]!),
            ...?visitsByDay[day]?.map((v) => SupervisorVisitTile(visit: v)),
          ],
        ],
      ),
    );
  }
}

class _Stat extends StatelessWidget {
  final double width;
  final IconData icon;
  final Color color;
  final String label;
  final String value;
  const _Stat({required this.width, required this.icon, required this.color, required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    return Container(
      width: width,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: vf.card, borderRadius: BorderRadius.circular(16), border: Border.all(color: vf.line)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon, color: color, size: 22),
        const SizedBox(height: 8),
        Text(value, style: AppTheme.numeral(size: 26, color: vf.textPrimary)),
        const SizedBox(height: 2),
        Text(label, style: TextStyle(color: vf.textSecondary, fontSize: 13)),
      ]),
    );
  }
}

/// One visit: photo, property, "08:02 - 10:15", duration, on site / outside minutes, notes count.
/// Tap for the details.
class SupervisorVisitTile extends StatelessWidget {
  final SvVisit visit;
  const SupervisorVisitTile({super.key, required this.visit});

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    final v = visit;
    final times = v.isOpen
        ? tr(context, '{from} - now', {'from': svTime(context, v.checkInAt)})
        : '${svTime(context, v.checkInAt)} - ${svTime(context, v.checkOutAt!)}';
    final parts = <String>[svDuration(context, v.durationMinutes())];
    if (v.minutesOnSite != null) parts.add(tr(context, '{d} on site', {'d': svDuration(context, v.minutesOnSite!)}));
    if ((v.minutesOutside ?? 0) > 0) parts.add(tr(context, '{d} outside', {'d': svDuration(context, v.minutesOutside!)}));
    final offSiteCheckIn = v.checkInOnSite == false;
    final incidents = v.notes.where((n) => n.isIncident).length;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: SvCard(
        padding: const EdgeInsets.all(12),
        onTap: () => showVisitDetails(context, v),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (v.selfieUrl != null)
            SvPhoto(url: v.selfieUrl, size: 48, radius: 12)
          else
            Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(color: v.isOpen ? vf.successSoft : vf.card2, borderRadius: BorderRadius.circular(12)),
              child: Icon(v.isOpen ? Icons.timelapse : Icons.check_circle_outline, color: v.isOpen ? vf.success : vf.textSecondary),
            ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Expanded(child: Text(v.propertyName, style: TextStyle(fontWeight: FontWeight.w700, fontSize: 15, color: vf.textPrimary))),
                if (v.isOpen) SvPill(text: tr(context, 'In progress'), color: vf.success, background: vf.successSoft),
              ]),
              Text(times, style: TextStyle(color: vf.textBody)),
              Text(parts.join(' · '), style: TextStyle(color: vf.textSecondary, fontSize: 13)),
              if (offSiteCheckIn)
                Text(
                    v.checkInDistanceM != null
                        ? tr(context, 'Checked in off-site ({m} m away)', {'m': v.checkInDistanceM})
                        : tr(context, 'Checked in off-site'),
                    style: TextStyle(color: vf.warning, fontSize: 12)),
              if (v.notes.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Wrap(spacing: 6, children: [
                    SvPill(
                        text: tr(context, '{n} notes', {'n': v.notes.length - incidents}),
                        icon: Icons.sticky_note_2_outlined,
                        color: vf.live,
                        background: vf.infoSoft),
                    if (incidents > 0)
                      SvPill(text: tr(context, '{n} incidents', {'n': incidents}), icon: Icons.report_outlined, color: vf.danger, background: vf.dangerSoft),
                  ]),
                ),
            ]),
          ),
        ]),
      ),
    );
  }
}

/// Bottom sheet with everything about one visit.
Future<void> showVisitDetails(BuildContext context, SvVisit v) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (ctx) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.7,
      maxChildSize: 0.95,
      builder: (ctx, scroll) {
        final vf = ctx.vf;
        Widget row(IconData icon, String label, String value, {Color? color}) => Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Row(children: [
                Icon(icon, size: 22, color: color ?? vf.textSecondary),
                const SizedBox(width: 12),
                Expanded(child: Text(label, style: TextStyle(color: vf.textSecondary))),
                Text(value, style: TextStyle(fontWeight: FontWeight.w700, color: color ?? vf.textPrimary)),
              ]),
            );
        return ListView(
          controller: scroll,
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
          children: [
            Text(v.propertyName, style: Theme.of(ctx).textTheme.headlineMedium),
            Text(MaterialLocalizations.of(ctx).formatFullDate(v.checkInAt), style: TextStyle(color: vf.textSecondary)),
            const SizedBox(height: 16),
            if (v.selfieUrl != null) ...[
              Center(
                child: InkWell(
                  onTap: () => openSvPhoto(ctx, url: v.selfieUrl, title: tr(ctx, 'Check-in photo')),
                  child: SvPhoto(url: v.selfieUrl, size: 160, radius: 20),
                ),
              ),
              Center(child: Padding(padding: const EdgeInsets.only(top: 6, bottom: 12), child: Text(tr(ctx, 'Check-in photo'), style: TextStyle(color: vf.textSecondary, fontSize: 12)))),
            ],
            row(Icons.login, tr(ctx, 'Checked in'), svTime(ctx, v.checkInAt)),
            row(Icons.logout, tr(ctx, 'Checked out'), v.checkOutAt == null ? tr(ctx, 'In progress') : svTime(ctx, v.checkOutAt!)),
            row(Icons.timer_outlined, tr(ctx, 'Duration'), svDuration(ctx, v.durationMinutes())),
            if (v.minutesOnSite != null) row(Icons.verified_outlined, tr(ctx, 'On site'), svDuration(ctx, v.minutesOnSite!), color: vf.success),
            if (v.minutesOutside != null)
              row(Icons.directions_walk, tr(ctx, 'Outside the radius'), svDuration(ctx, v.minutesOutside!), color: (v.minutesOutside ?? 0) > 0 ? vf.warning : null),
            if (v.checkInOnSite == false)
              row(Icons.wrong_location_outlined, tr(ctx, 'Check-in position'),
                  v.checkInDistanceM != null ? tr(ctx, '{m} m away', {'m': v.checkInDistanceM}) : tr(ctx, 'Off-site'),
                  color: vf.warning),
            const SizedBox(height: 8),
            SvSectionHeader(title: tr(ctx, 'Notes and incidents')),
            if (v.notes.isEmpty)
              Text(tr(ctx, 'No notes for this visit.'), style: TextStyle(color: vf.textSecondary))
            else
              SvNotesList(notes: [...v.notes]..sort((a, b) => b.at.compareTo(a.at))),
          ],
        );
      },
    ),
  );
}
