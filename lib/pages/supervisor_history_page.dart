// lib/pages/supervisor_history_page.dart
//
// SUPERVISOR History tab: my visits of the last 7 days (GET /me/visits?from&to), grouped by day,
// newest first, each with check-in/out times, duration and - on the new server - minutes on site
// and outside the radius. A day header shows the day's total.
import 'package:material_ui/material_ui.dart';
import '../l10n/app_strings.dart';
import '../services/supervision_models.dart';
import '../services/supervisor_tracker.dart';
import '../theme/app_theme.dart';
import 'supervisor_home_page.dart' show svDuration, svTime;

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
  static const int days = 7;
  List<SvVisit>? _visits;
  String? _error;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    reload();
  }

  Future<void> reload() async {
    final api = SupervisorTracker.instance.api;
    if (api == null || _loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final now = DateTime.now();
      final list = await api.visits(now.subtract(const Duration(days: days - 1)), now);
      if (mounted) setState(() => _visits = list);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString().replaceAll('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    final visits = _visits;
    final groups = groupVisitsByDay(visits ?? const []);
    return RefreshIndicator(
      onRefresh: reload,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Text(tr(context, 'My visits - last {n} days', {'n': days}), style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 12),
          if (visits == null && _loading) const Padding(padding: EdgeInsets.all(32), child: Center(child: CircularProgressIndicator())),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Column(children: [
                Text(_error!, textAlign: TextAlign.center, style: TextStyle(color: vf.danger)),
                TextButton(onPressed: reload, child: Text(tr(context, 'Try again'))),
              ]),
            ),
          if (visits != null && visits.isEmpty)
            Padding(
              padding: const EdgeInsets.all(24),
              child: Text(tr(context, 'No visits in the last {n} days.', {'n': days}), textAlign: TextAlign.center, style: TextStyle(color: vf.textSecondary)),
            ),
          for (final g in groups) ...[
            Padding(
              padding: const EdgeInsets.only(top: 12, bottom: 4),
              child: Row(children: [
                Expanded(
                  child: Text(MaterialLocalizations.of(context).formatFullDate(g.key),
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                ),
                Text(tr(context, 'Total {d}', {'d': svDuration(context, g.value.fold<int>(0, (s, v) => s + v.durationMinutes()))}),
                    style: TextStyle(color: vf.textSecondary)),
              ]),
            ),
            ...g.value.map((v) => SupervisorVisitTile(visit: v)),
          ],
        ],
      ),
    );
  }
}

/// One visit: property, "08:02 - 10:15", duration, on site / outside minutes.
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
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: ListTile(
        leading: Icon(v.isOpen ? Icons.timelapse : Icons.check_circle_outline, color: v.isOpen ? vf.success : vf.textSecondary),
        title: Text(v.propertyName),
        subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(times),
          Text(parts.join(' · '), style: TextStyle(color: vf.textSecondary)),
          if (offSiteCheckIn)
            Text(
                v.checkInDistanceM != null
                    ? tr(context, 'Checked in off-site ({m} m away)', {'m': v.checkInDistanceM})
                    : tr(context, 'Checked in off-site'),
                style: TextStyle(color: vf.warning, fontSize: 12)),
        ]),
        trailing: v.isOpen
            ? Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(color: vf.successSoft, borderRadius: BorderRadius.circular(20)),
                child: Text(tr(context, 'In progress'), style: TextStyle(fontSize: 11, color: vf.success, fontWeight: FontWeight.w700)),
              )
            : null,
      ),
    );
  }
}
