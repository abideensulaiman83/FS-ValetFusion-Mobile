// lib/pages/supervisor_home_page.dart
//
// SUPERVISOR app (two tabs: Today and History).
//
// Today:
//  * header - name, designation, group;
//  * status card - Off duty / On site at <property> since 08:02 / Outside the property radius -
//    320 m away / No GPS;
//  * off duty: the assigned properties sorted by distance from where the supervisor stands
//    (distance, "Inside radius" badge, address, opening hours), the nearest preselected, and a
//    "Check in at <property>" button - enabled inside the radius, or always when the company does
//    not require an on-site check-in (then with a "You are 450 m away - check in anyway?" check);
//  * checked in: live timer, distance to the property with on-site/outside indicator, "Check out"
//    (confirm), today's visits;
//  * banners for location permission (explained before the system prompt, "Open settings" once
//    refused for good), offline points waiting, and the iPhone "keep the app open" hint.
// Check-in and check-out take a fresh GPS fix first (<= 100 m, or the best within 15 s) and show
// its accuracy. SupervisorTracker does the GPS, pings and offline queue; on an older server
// (no /api/v1/supervision) the same screen runs on the old API, with its check-out checklist.
import 'dart:async';
import 'dart:io' show Platform;
import 'package:geolocator/geolocator.dart' show Position;
import 'package:material_ui/material_ui.dart';
import '../components/notification_bell.dart';
import '../config/ios_background_location.dart';
import '../l10n/app_strings.dart';
import '../services/authentication_service.dart';
import '../services/supervision_location.dart';
import '../services/supervision_models.dart';
import '../services/supervisor_tracker.dart';
import '../theme/app_theme.dart';
import 'supervisor_history_page.dart';

// Old server only: English keys are what it stores; the sheet shows them through tr().
const List<String> kSupervisorChecklist = [
  'Valet team present and in uniform',
  'Queue and drop-off under control',
  'Key box secure and in order',
  'Podium / desk clean and tidy',
  'Equipment and tickets available',
  'No open guest complaints',
];

/// "450 m" / "1.2 km" in the current language.
String svDistance(BuildContext context, double m) => m < 1000
    ? tr(context, '{m} m', {'m': m.round()})
    : tr(context, '{km} km', {'km': (m / 1000).toStringAsFixed(1)});

String svTime(BuildContext context, DateTime d) =>
    MaterialLocalizations.of(context).formatTimeOfDay(TimeOfDay.fromDateTime(d), alwaysUse24HourFormat: true);

String svDuration(BuildContext context, int min) =>
    min < 60 ? tr(context, '{n} min', {'n': min}) : tr(context, '{h} h {m} min', {'h': min ~/ 60, 'm': min % 60});

enum DutyState { offDuty, onSite, outside, noGps, checkedInUnknown }

/// What the big status card says. [gpsOk] = permission granted and a recent fix.
DutyState dutyStateFor({required bool checkedIn, SvProperty? property, double? lat, double? lng, required bool gpsOk}) {
  if (!checkedIn) return DutyState.offDuty;
  if (!gpsOk || lat == null || lng == null) return DutyState.noGps;
  final d = property == null ? null : distanceToProperty(property, lat, lng);
  if (d == null) return DutyState.checkedInUnknown;
  return isInsideRadius(d, property!.radiusM) ? DutyState.onSite : DutyState.outside;
}

class SupervisorHomePage extends StatefulWidget {
  const SupervisorHomePage({super.key});

  @override
  State<SupervisorHomePage> createState() => _SupervisorHomePageState();
}

class _SupervisorHomePageState extends State<SupervisorHomePage> {
  final _tracker = SupervisorTracker.instance;
  final _historyKey = GlobalKey<SupervisorHistoryViewState>();
  int _tab = 0;
  List<SvVisit> _today = [];
  bool _loading = true;
  bool _busy = false;
  String? _error;
  int? _selectedId;
  bool _askedOnce = false;

  @override
  void initState() {
    super.initState();
    _load(first: true);
  }

  Future<void> _load({bool first = false}) async {
    if (first) setState(() => _loading = true);
    try {
      await _tracker.start();
      _error = null;
      await _loadToday();
    } catch (e) {
      final msg = _msg(e);
      if (_tracker.me.value == null) {
        _error = msg;
      } else if (mounted) {
        _snack(msg, error: true);
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
    if (first && mounted && _tracker.access.value == LocationAccess.notAsked && !_askedOnce) {
      _askedOnce = true;
      await _askLocation();
    }
  }

  Future<void> _loadToday() async {
    final api = _tracker.api;
    if (api == null) return;
    final now = DateTime.now();
    try {
      final list = await api.visits(now, now);
      list.sort((a, b) => b.checkInAt.compareTo(a.checkInAt));
      if (mounted) setState(() => _today = list);
    } catch (_) {
      // Keep the last list; the main screen still works without it.
    }
  }

  String _msg(Object e) => e.toString().replaceAll('Exception: ', '');

  void _snack(String msg, {bool error = false}) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      backgroundColor: error ? context.vf.danger : context.vf.success,
    ));
  }

  // -------------------------------------------------------------------------------------------
  // Location permission: explain first, then the system prompt; settings once refused for good.

  Future<bool> _askLocation() async {
    final access = _tracker.access.value;
    if (access == LocationAccess.granted) return true;
    if (access == LocationAccess.serviceOff) {
      await SupervisionLocation.openLocationSettings();
      return false;
    }
    if (access == LocationAccess.deniedForever) {
      await SupervisionLocation.openAppSettings();
      return false;
    }
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.location_on_outlined),
        title: Text(tr(ctx, 'Location for your visits')),
        content: Text(tr(ctx,
            'ValetFusion uses your location to check you in at a property and, while you are checked in, to record that you are on site. Nothing is shared when you are off duty.')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr(ctx, 'Not now'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr(ctx, 'Continue'))),
        ],
      ),
    );
    if (go != true) return false;
    return await _tracker.requestAccess() == LocationAccess.granted;
  }

  /// Fresh fix with a small progress dialog showing the accuracy as it improves.
  Future<Position?> _takeFix() async {
    final accuracy = ValueNotifier<double?>(null);
    var cancelled = false;
    final dialog = showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        content: Row(children: [
          const SizedBox(width: 28, height: 28, child: CircularProgressIndicator(strokeWidth: 3)),
          const SizedBox(width: 16),
          Expanded(
            child: ValueListenableBuilder<double?>(
              valueListenable: accuracy,
              builder: (ctx, a, _) => Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(tr(ctx, 'Getting your GPS position...')),
                  const SizedBox(height: 4),
                  Text(a == null ? tr(ctx, 'Waiting for GPS') : tr(ctx, 'Accuracy ±{m} m', {'m': a.round()}),
                      style: TextStyle(color: ctx.vf.textSecondary, fontSize: 13)),
                ],
              ),
            ),
          ),
        ]),
        actions: [
          TextButton(
            onPressed: () {
              cancelled = true;
              Navigator.pop(ctx);
            },
            child: Text(tr(ctx, 'Cancel')),
          ),
        ],
      ),
    );
    final fix = await _tracker.freshFix(onProgress: (p) => accuracy.value = p.accuracy);
    if (!cancelled && mounted) Navigator.of(context).pop();
    await dialog;
    accuracy.dispose();
    return cancelled ? null : fix;
  }

  // -------------------------------------------------------------------------------------------
  // Check-in / check-out

  Future<void> _checkIn(SvProperty property) async {
    if (_busy) return;
    if (!await _askLocation()) {
      if (mounted) _snack(tr(context, 'Allow location for ValetFusion to check in.'), error: true);
      return;
    }
    setState(() => _busy = true);
    try {
      final fix = await _takeFix();
      if (!mounted) return;
      if (fix == null) {
        _snack(tr(context, 'No GPS fix. Move outside or near a window and try again.'), error: true);
        return;
      }
      final required = _tracker.me.value?.settings.requireOnSiteCheckIn ?? true;
      final d = distanceToProperty(property, fix.latitude, fix.longitude);
      if (d != null && !isInsideRadius(d, property.radiusM)) {
        if (required) {
          await _info(
            tr(context, 'Too far from {property}', {'property': property.name}),
            tr(context, 'You are {d} away. Move within {r} m of the property to check in (GPS ±{a} m).',
                {'d': svDistance(context, d), 'r': property.radiusM, 'a': fix.accuracy.round()}),
          );
          return;
        }
        final go = await _confirm(
          tr(context, 'You are {d} away - check in anyway?', {'d': svDistance(context, d)}),
          tr(context, 'Your check-in at {property} will be marked as off-site (GPS ±{a} m).',
              {'property': property.name, 'a': fix.accuracy.round()}),
          tr(context, 'Check in anyway'),
        );
        if (go != true) return;
      }
      final v = await _tracker.checkIn(property, fix);
      if (!mounted) return;
      _snack(tr(context, 'Checked in at {property} (GPS ±{a} m).', {'property': v.propertyName, 'a': fix.accuracy.round()}));
      await _loadToday();
    } catch (e) {
      if (mounted) _snack(_msg(e), error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _checkOut(SvVisit visit) async {
    if (_busy) return;
    Map<String, bool>? checklist;
    String? notes;
    if (_tracker.api?.isLegacy ?? false) {
      final result = await showModalBottomSheet<_CheckOutResult>(
        context: context,
        isScrollControlled: true,
        builder: (_) => _CheckOutSheet(siteName: visit.propertyName),
      );
      if (result == null) return;
      checklist = result.checklist;
      notes = result.notes;
    } else {
      final go = await _confirm(
        tr(context, 'Check out of {property}?', {'property': visit.propertyName}),
        tr(context, 'Your visit ends now and your location stops being recorded.'),
        tr(context, 'Check out'),
      );
      if (go != true) return;
    }
    if (!mounted) return;
    setState(() => _busy = true);
    try {
      Position? fix;
      if (_tracker.access.value == LocationAccess.granted) fix = await _takeFix();
      if (!mounted) return;
      if (fix == null) {
        final go = await _confirm(
          tr(context, 'No GPS fix'),
          tr(context, 'Check out without your position? Head office will see the check-out without a location.'),
          tr(context, 'Check out'),
        );
        if (go != true) return;
      }
      final v = await _tracker.checkOut(fix, checklist: checklist, notes: notes);
      if (!mounted) return;
      _snack(v.minutesOnSite != null
          ? tr(context, 'Checked out of {property} - {d} ({s} on site).',
              {'property': v.propertyName.isEmpty ? visit.propertyName : v.propertyName, 'd': svDuration(context, v.durationMinutes()), 's': svDuration(context, v.minutesOnSite!)})
          : tr(context, 'Checked out of {property}.', {'property': visit.propertyName}));
      await _loadToday();
    } catch (e) {
      if (mounted) _snack(_msg(e), error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool?> _confirm(String title, String body, String action) => showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr(ctx, 'Cancel'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(action)),
          ],
        ),
      );

  Future<void> _info(String title, String body) => showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: Text(tr(ctx, 'OK')))],
        ),
      );

  Future<void> _logout() async {
    final visit = _tracker.visit.value;
    if (visit != null) {
      final go = await _confirm(
        tr(context, 'You are still checked in'),
        tr(context, 'Logging out stops recording your visit at {property}. Check out first if you are leaving.', {'property': visit.propertyName}),
        tr(context, 'Log out'),
      );
      if (go != true) return;
    }
    await AuthenticationService().logoutApi();
    if (mounted) Navigator.of(context).pushNamedAndRemoveUntil('/', (route) => false);
  }

  // -------------------------------------------------------------------------------------------
  // UI

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(tr(context, 'Supervisor')),
        actions: [
          const NotificationBell(),
          PopupMenuButton<String>(
            onSelected: (v) {
              if (v == 'lang') LocaleController.set(isArabic(context) ? 'en' : 'ar');
              if (v == 'logout') _logout();
            },
            itemBuilder: (ctx) => [
              PopupMenuItem(value: 'lang', child: Text(isArabic(ctx) ? 'English' : 'العربية')),
              PopupMenuItem(value: 'logout', child: Text(tr(ctx, 'Log out'))),
            ],
          ),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) {
          setState(() => _tab = i);
          if (i == 1) _historyKey.currentState?.reload();
        },
        destinations: [
          NavigationDestination(icon: const Icon(Icons.my_location), label: tr(context, 'Today')),
          NavigationDestination(icon: const Icon(Icons.history), label: tr(context, 'History')),
        ],
      ),
      body: SafeArea(
        child: IndexedStack(
          index: _tab,
          children: [
            _homeTab(),
            SupervisorHistoryView(key: _historyKey),
          ],
        ),
      ),
    );
  }

  Widget _homeTab() {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.cloud_off, size: 40, color: context.vf.textSecondary),
            const SizedBox(height: 12),
            Text(_error!, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            FilledButton(onPressed: () => _load(first: true), child: Text(tr(context, 'Try again'))),
          ]),
        ),
      );
    }
    return ListenableBuilder(
      listenable: Listenable.merge([
        _tracker.me,
        _tracker.visit,
        _tracker.position,
        _tracker.access,
        _tracker.online,
        _tracker.pendingPings,
        _tracker.lastPingAt,
      ]),
      builder: (context, _) {
        final me = _tracker.me.value;
        final visit = _tracker.visit.value;
        final pos = _tracker.position.value;
        final gpsOk = _tracker.access.value == LocationAccess.granted && _tracker.isFresh(pos);
        final lat = gpsOk ? pos?.latitude : null;
        final lng = gpsOk ? pos?.longitude : null;
        final sorted = sortByDistance(me?.properties ?? const [], lat, lng);
        // Preselect the nearest until the supervisor picks one.
        if (_selectedId == null || !sorted.any((p) => p.property.id == _selectedId)) {
          _selectedId = nearestProperty(sorted)?.id;
        }
        final selected = sorted.where((p) => p.property.id == _selectedId).firstOrNull;
        final visitProperty = visit == null ? null : me?.property(visit.propertyId);

        return Column(
          children: [
            Expanded(
              child: RefreshIndicator(
                onRefresh: _load,
                child: ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                  children: [
                    if (me != null) _header(me),
                    const SizedBox(height: 12),
                    ..._banners(visit),
                    _statusCard(visit, visitProperty, lat, lng, gpsOk),
                    const SizedBox(height: 16),
                    if (visit != null)
                      _dutyCard(visit, visitProperty, lat, lng, gpsOk, pos)
                    else
                      ..._propertyList(sorted, me),
                    const SizedBox(height: 20),
                    ..._todayList(),
                  ],
                ),
              ),
            ),
            if (visit == null && selected != null) _checkInBar(selected, me, gpsOk),
          ],
        );
      },
    );
  }

  Widget _header(SvMe me) {
    final name = me.person.fullName;
    final sub = [me.person.designation, me.person.groupName].whereType<String>().join(' · ');
    final initials = name.split(' ').where((w) => w.isNotEmpty).take(2).map((w) => w[0].toUpperCase()).join();
    return Row(children: [
      CircleAvatar(radius: 24, child: Text(initials.isEmpty ? '?' : initials)),
      const SizedBox(width: 12),
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(name.isEmpty ? tr(context, 'Supervisor') : name, style: Theme.of(context).textTheme.titleLarge),
          if (sub.isNotEmpty) Text(sub, style: TextStyle(color: context.vf.textSecondary)),
        ]),
      ),
    ]);
  }

  List<Widget> _banners(SvVisit? visit) {
    final out = <Widget>[];
    final access = _tracker.access.value;
    if (access != LocationAccess.granted) {
      final String text;
      final String button;
      switch (access) {
        case LocationAccess.serviceOff:
          text = tr(context, 'Location is turned off on this phone. Turn it on to check in and record your visits.');
          button = tr(context, 'Turn on location');
          break;
        case LocationAccess.deniedForever:
          text = tr(context, 'Location is blocked for ValetFusion. Open settings and allow location while using the app.');
          button = tr(context, 'Open settings');
          break;
        default:
          text = tr(context, 'ValetFusion needs your location to check you in at a property and record your visit.');
          button = tr(context, 'Continue');
      }
      out.add(_banner(Icons.location_off, context.vf.danger, context.vf.dangerSoft, text,
          action: TextButton(onPressed: _askLocation, child: Text(button))));
    }
    final pending = _tracker.pendingPings.value;
    if (pending > 0 || !_tracker.online.value) {
      out.add(_banner(Icons.cloud_off, context.vf.warning, context.vf.warningSoft,
          pending > 0 ? tr(context, 'Offline - {n} points waiting', {'n': pending}) : tr(context, 'Offline'),
          action: pending > 0 && _tracker.online.value
              ? TextButton(onPressed: () => _tracker.flushQueue(), child: Text(tr(context, 'Send now')))
              : null));
    }
    if (visit != null && Platform.isIOS && !kIosBackgroundLocation) {
      out.add(_banner(Icons.phone_iphone, context.vf.live, context.vf.infoSoft,
          tr(context, 'Keep the app open on iPhone so your visit is recorded.')));
    }
    return out;
  }

  Widget _banner(IconData icon, Color color, Color bg, String text, {Widget? action}) => Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsetsDirectional.fromSTEB(12, 10, 8, 10),
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(12)),
        child: Row(children: [
          Icon(icon, color: color),
          const SizedBox(width: 10),
          Expanded(child: Text(text)),
          ?action,
        ]),
      );

  Widget _statusCard(SvVisit? visit, SvProperty? property, double? lat, double? lng, bool gpsOk) {
    final state = dutyStateFor(checkedIn: visit != null, property: property, lat: lat, lng: lng, gpsOk: gpsOk);
    final vf = context.vf;
    late final Color color;
    late final IconData icon;
    late final String title;
    String? sub;
    final since = visit == null ? '' : svTime(context, visit.checkInAt);
    switch (state) {
      case DutyState.offDuty:
        color = vf.textSecondary;
        icon = Icons.bedtime_outlined;
        title = tr(context, 'Off duty');
        sub = tr(context, 'Pick the property you are at and check in.');
        break;
      case DutyState.onSite:
        color = vf.success;
        icon = Icons.verified;
        title = tr(context, 'On site at {property}', {'property': visit!.propertyName});
        sub = tr(context, 'Since {time}', {'time': since});
        break;
      case DutyState.outside:
        final d = distanceToProperty(property!, lat, lng)!;
        color = vf.warning;
        icon = Icons.directions_walk;
        title = tr(context, 'Outside the property radius - {d} away', {'d': svDistance(context, d)});
        sub = tr(context, 'Checked in at {property} since {time}', {'property': visit!.propertyName, 'time': since});
        break;
      case DutyState.noGps:
        color = vf.danger;
        icon = Icons.gps_off;
        title = tr(context, 'No GPS');
        sub = tr(context, 'Checked in at {property} since {time}', {'property': visit!.propertyName, 'time': since});
        break;
      case DutyState.checkedInUnknown:
        color = vf.success;
        icon = Icons.location_on;
        title = tr(context, 'Checked in at {property}', {'property': visit!.propertyName});
        sub = tr(context, 'Since {time}', {'time': since});
        break;
    }
    return Card(
      color: color.withValues(alpha: 0.10),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18), side: BorderSide(color: color, width: 1.5)),
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Row(children: [
          Icon(icon, color: color, size: 40),
          const SizedBox(width: 14),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: Theme.of(context).textTheme.titleLarge?.copyWith(color: color, fontWeight: FontWeight.w700)),
              const SizedBox(height: 4),
              Text(sub, style: TextStyle(color: vf.textBody)),
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _dutyCard(SvVisit visit, SvProperty? property, double? lat, double? lng, bool gpsOk, Position? pos) {
    final vf = context.vf;
    final d = property == null ? null : distanceToProperty(property, lat, lng);
    final inside = property != null && isInsideRadius(d, property.radiusM);
    final last = _tracker.lastPingAt.value;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(visit.propertyName, style: Theme.of(context).textTheme.titleMedium),
          if (property?.address != null) Text(property!.address!, style: TextStyle(color: vf.textSecondary)),
          const SizedBox(height: 12),
          Center(child: _LiveTimer(since: visit.checkInAt)),
          Center(child: Text(tr(context, 'Time on duty'), style: TextStyle(color: vf.textSecondary))),
          const SizedBox(height: 12),
          Row(children: [
            Icon(d == null ? Icons.gps_off : (inside ? Icons.check_circle : Icons.warning_amber_rounded),
                color: d == null ? vf.textSecondary : (inside ? vf.success : vf.warning)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                d == null
                    ? (property?.hasPosition == false ? tr(context, 'Property position not set') : tr(context, 'Waiting for GPS'))
                    : inside
                        ? tr(context, 'On site - {d} from the property', {'d': svDistance(context, d)})
                        : tr(context, 'Outside - {d} from the property (radius {r} m)', {'d': svDistance(context, d), 'r': property!.radiusM}),
                style: TextStyle(fontWeight: FontWeight.w600, color: d == null ? vf.textSecondary : (inside ? vf.success : vf.warning)),
              ),
            ),
          ]),
          if (gpsOk && pos != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(start: 32, top: 2),
              child: Text(tr(context, 'GPS accuracy ±{m} m', {'m': pos.accuracy.round()}), style: TextStyle(fontSize: 12, color: vf.textSecondary)),
            ),
          if (last != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(start: 32, top: 2),
              child: Text(tr(context, 'Last report {time}', {'time': svTime(context, last)}), style: TextStyle(fontSize: 12, color: vf.textSecondary)),
            ),
          const SizedBox(height: 16),
          FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            onPressed: _busy ? null : () => _checkOut(visit),
            icon: const Icon(Icons.logout),
            label: Text(tr(context, 'Check out')),
          ),
        ]),
      ),
    );
  }

  List<Widget> _propertyList(List<PropertyDistance> sorted, SvMe? me) {
    if (sorted.isEmpty) {
      return [Text(tr(context, 'No properties are assigned to you yet. Ask your manager to assign them on the portal.'))];
    }
    final vf = context.vf;
    return [
      Text(tr(context, 'Your properties'), style: Theme.of(context).textTheme.titleMedium),
      const SizedBox(height: 8),
      ...sorted.map((pd) {
        final p = pd.property;
        final selected = p.id == _selectedId;
        final details = [p.client, p.address].whereType<String>().join(' · ');
        return Card(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: selected ? Theme.of(context).colorScheme.primary : vf.line, width: selected ? 2 : 1),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () => setState(() => _selectedId = p.id),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(selected ? Icons.radio_button_checked : Icons.radio_button_off,
                    color: selected ? Theme.of(context).colorScheme.primary : vf.textSecondary),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(p.name, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
                    if (details.isNotEmpty) Text(details, style: TextStyle(color: vf.textSecondary)),
                    if (p.hours != null)
                      Row(children: [
                        Icon(Icons.schedule, size: 14, color: vf.textSecondary),
                        const SizedBox(width: 4),
                        Text(tr(context, 'Open {hours}', {'hours': p.hours}),
                            textDirection: TextDirection.ltr, style: TextStyle(fontSize: 12, color: vf.textSecondary)),
                      ]),
                  ]),
                ),
                const SizedBox(width: 8),
                Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  Text(pd.distanceM == null ? (p.hasPosition ? '—' : tr(context, 'No position')) : svDistance(context, pd.distanceM!),
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                  if (pd.inside)
                    Container(
                      margin: const EdgeInsets.only(top: 4),
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      decoration: BoxDecoration(color: vf.successSoft, borderRadius: BorderRadius.circular(20)),
                      child: Text(tr(context, 'Inside radius'), style: TextStyle(fontSize: 11, color: vf.success, fontWeight: FontWeight.w700)),
                    ),
                ]),
              ]),
            ),
          ),
        );
      }),
    ];
  }

  Widget _checkInBar(PropertyDistance selected, SvMe? me, bool gpsOk) {
    final required = me?.settings.requireOnSiteCheckIn ?? true;
    final p = selected.property;
    // Required: only inside the radius (a property without a position is left to the server).
    final enabled = !_busy && (!required || selected.inside || !p.hasPosition);
    String? hint;
    if (required && !enabled && !_busy) {
      hint = !gpsOk
          ? tr(context, 'Waiting for your GPS position...')
          : tr(context, 'Move within {r} m of {property} to check in.', {'r': p.radiusM, 'property': p.name});
    } else if (!required && selected.distanceM != null && !selected.inside) {
      hint = tr(context, 'You are outside the property radius.');
    }
    return Material(
      elevation: 8,
      color: Theme.of(context).colorScheme.surface,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (hint != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(hint, textAlign: TextAlign.center, style: TextStyle(color: context.vf.textSecondary, fontSize: 13)),
            ),
          FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            onPressed: enabled ? () => _checkIn(p) : null,
            icon: _busy ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.login),
            label: Text(tr(context, 'Check in at {property}', {'property': p.name}), overflow: TextOverflow.ellipsis),
          ),
        ]),
      ),
    );
  }

  List<Widget> _todayList() {
    final vf = context.vf;
    return [
      Text(tr(context, "Today's visits"), style: Theme.of(context).textTheme.titleMedium),
      const SizedBox(height: 6),
      if (_today.isEmpty) Text(tr(context, 'No visits yet today.'), style: TextStyle(color: vf.textSecondary)),
      ..._today.map((v) => SupervisorVisitTile(visit: v)),
    ];
  }
}

/// HH:MM:SS since [since], ticking every second.
class _LiveTimer extends StatefulWidget {
  final DateTime since;
  const _LiveTimer({required this.since});

  @override
  State<_LiveTimer> createState() => _LiveTimerState();
}

class _LiveTimerState extends State<_LiveTimer> {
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
  Widget build(BuildContext context) {
    var s = DateTime.now().difference(widget.since).inSeconds;
    if (s < 0) s = 0;
    String two(int n) => n.toString().padLeft(2, '0');
    return Text(
      '${two(s ~/ 3600)}:${two(s % 3600 ~/ 60)}:${two(s % 60)}',
      textDirection: TextDirection.ltr,
      style: Theme.of(context).textTheme.displaySmall?.copyWith(fontWeight: FontWeight.w700, fontFeatures: const [FontFeature.tabularFigures()]),
    );
  }
}

// ---------------------------------------------------------------------------------------------
// Old server only: the check-out checklist it expects.

class _CheckOutResult {
  final Map<String, bool> checklist;
  final String notes;
  _CheckOutResult(this.checklist, this.notes);
}

class _CheckOutSheet extends StatefulWidget {
  final String siteName;
  const _CheckOutSheet({required this.siteName});

  @override
  State<_CheckOutSheet> createState() => _CheckOutSheetState();
}

class _CheckOutSheetState extends State<_CheckOutSheet> {
  final Map<String, bool> _answers = {for (final item in kSupervisorChecklist) item: true};
  final _notes = TextEditingController();

  @override
  void dispose() {
    _notes.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(tr(context, 'Check out of {site}', {'site': widget.siteName}), style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 4),
              Text(tr(context, 'Untick anything that was not OK.')),
              ...kSupervisorChecklist.map((item) => CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    value: _answers[item],
                    title: Text(tr(context, item)),
                    onChanged: (v) => setState(() => _answers[item] = v ?? false),
                  )),
              TextField(
                controller: _notes,
                maxLines: 3,
                decoration: InputDecoration(labelText: tr(context, 'Notes / incidents (optional)'), border: const OutlineInputBorder()),
              ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () => Navigator.pop(context, _CheckOutResult(_answers, _notes.text)),
                child: Text(tr(context, 'Check out')),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
