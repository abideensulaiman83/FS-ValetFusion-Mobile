// lib/pages/supervisor_home_page.dart
//
// SUPERVISOR app (two tabs: Today and History).
//
// Today, top to bottom:
//  * header - profile photo (tap to change it when the company allows), name, designation, group,
//    and "Call my manager" when a contact is known;
//  * banners - location permission (explained before the system prompt, "Open settings" once
//    refused for good), offline (with points / check-in waiting), the iPhone "keep the app open"
//    hint, and the calm left-site banner "You are 320 m from Test Office - return or check out"
//    (Check out / I'm on a break) after leftSiteGraceMin outside, or when the server's reminder
//    push arrives;
//  * "You're at Test Mall - check in?" when the phone is inside a property radius and the
//    supervisor is off duty (foreground only - no background geofencing);
//  * shift (1.3.22): "Start shift" (big) when no shift; during one a running clock, "At <property>"
//    / "Unknown location", distance travelled, last report and "End shift" (which also checks out
//    an open visit); the SOS press-and-hold button on a shift or a visit; the red "Location is off"
//    banner when the phone's location switches off while recording;
//  * status card - Off duty / On site / Outside the radius / On a break / No GPS / Waiting to send;
//  * checked in: live timer, distance, the check-in photo, Break / Note / Incident, Check out;
//    on a break: the break clock (amber near maxBreakMin, red when over) and End break;
//  * today's notes and incidents, today's plan (visited ticks, tap for details);
//  * off duty: the assigned properties - search, area chips, sort by distance (default) or name,
//    the first 20 drawn and "Show more" (lists of 120+ stay smooth); the nearest preselected;
//    the "Check in at <property>" bar with "Add photo" (or the required photo, taken at check-in);
//  * today's visits.
// Check-in and check-out take a fresh GPS fix first (<= 100 m, or the best within 15 s) and show
// its accuracy. SupervisorTracker does the GPS, pings, offline queues, break and left-site
// detection; on an older server (no /api/v1/supervision) the same screen runs on the old API,
// with its check-out checklist and without photo / break / notes.
import 'dart:async';
import 'dart:io' show Platform;
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart' show Position;
import 'package:material_ui/material_ui.dart';
import '../components/engagement/engagement_scope.dart';
import '../components/engagement/engagement_sheets.dart';
import '../components/notification_bell.dart';
import '../components/supervisor/sv_break_notes.dart';
import '../components/supervisor/sv_photo_capture.dart';
import '../components/supervisor/sv_property_sheet.dart';
import '../components/supervisor/sv_shift.dart';
import '../components/supervisor/sv_ui.dart';
import '../config/ios_background_location.dart';
import '../l10n/app_strings.dart';
import '../services/authentication_service.dart';
import '../services/notification_service.dart';
import '../services/supervision_api.dart' show isSupervisionNetworkError;
import '../services/supervision_checkin_queue.dart';
import '../services/supervision_location.dart';
import '../services/supervision_logic.dart';
import '../services/supervision_models.dart';
import '../services/supervision_shift.dart';
import '../services/supervisor_tracker.dart';
import '../services/valet_service.dart' show ValetApiException;
import '../theme/app_theme.dart';
import 'supervisor_history_page.dart';

export '../components/supervisor/sv_ui.dart' show svDistance, svTime, svDuration;

// Old server only: English keys are what it stores; the sheet shows them through tr().
const List<String> kSupervisorChecklist = [
  'Valet team present and in uniform',
  'Queue and drop-off under control',
  'Key box secure and in order',
  'Podium / desk clean and tidy',
  'Equipment and tickets available',
  'No open guest complaints',
];

enum DutyState { offDuty, onSite, outside, noGps, checkedInUnknown, onBreak, waitingToSend }

/// What the big status card says. [gpsOk] = permission granted and a recent fix.
DutyState dutyStateFor({
  required bool checkedIn,
  SvProperty? property,
  double? lat,
  double? lng,
  required bool gpsOk,
  bool onBreak = false,
  bool waitingToSend = false,
}) {
  if (waitingToSend) return DutyState.waitingToSend;
  if (!checkedIn) return DutyState.offDuty;
  if (onBreak) return DutyState.onBreak;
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
  final _search = TextEditingController();
  final _photoBusy = ValueNotifier<bool>(false);
  int _tab = 0;
  List<SvVisit> _today = [];
  bool _loading = true;
  bool _busy = false;
  bool _breakBusy = false;
  bool _shiftBusy = false;
  String? _error;
  int? _selectedId;
  bool _askedOnce = false;
  String? _area;
  PropertySort _sort = PropertySort.distance;
  int _shown = kPropertyPageSize;
  final Set<int> _dismissedArrivals = {};
  /// "Add photo" taken before tapping Check in (optional photo mode).
  String? _optionalPhoto;

  @override
  void initState() {
    super.initState();
    NotificationService.supervisorScreenActive = true;
    _tracker.checkins.lastRejection.addListener(_onRejected);
    _tracker.shiftEndedByServer.addListener(_onShiftEndedByServer);
    _tracker.sosStore.lastRejection.addListener(_onSosRejected);
    _search.addListener(() => setState(() => _shown = kPropertyPageSize));
    _load(first: true);
  }

  @override
  void dispose() {
    NotificationService.supervisorScreenActive = false;
    _tracker.checkins.lastRejection.removeListener(_onRejected);
    _tracker.shiftEndedByServer.removeListener(_onShiftEndedByServer);
    _tracker.sosStore.lastRejection.removeListener(_onSosRejected);
    _search.dispose();
    _photoBusy.dispose();
    super.dispose();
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

  void _snack(String msg, {bool error = false, bool warning = false}) {
    final vf = context.vf;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      backgroundColor: error ? vf.danger : (warning ? vf.warning : vf.success),
    ));
  }

  /// A check-in that waited for signal was refused by the server: say why, once.
  void _onRejected() {
    final msg = _tracker.checkins.lastRejection.value;
    if (msg == null || !mounted) return;
    _tracker.checkins.lastRejection.value = null;
    HapticFeedback.heavyImpact();
    _info(tr(context, 'Your check-in could not be sent'), tr(context, 'The server refused the saved check-in: {reason}. Check in again.', {'reason': msg}));
  }

  /// Head office (or the maximum shift length) ended the shift while this phone was running it.
  void _onShiftEndedByServer() {
    if (_tracker.shiftEndedByServer.value == null || !mounted) return;
    _tracker.shiftEndedByServer.value = null;
    HapticFeedback.heavyImpact();
    _info(tr(context, 'Your shift has ended'),
        tr(context, 'Head office, or the system at the end of the maximum shift length, ended your shift. Start a new shift if you are still working.'));
    _loadToday();
  }

  void _onSosRejected() {
    final msg = _tracker.sosStore.lastRejection.value;
    if (msg == null || !mounted) return;
    _tracker.sosStore.lastRejection.value = null;
    HapticFeedback.heavyImpact();
    _info(tr(context, 'SOS not sent'), tr(context, 'The server refused the SOS: {reason}. Call your manager.', {'reason': msg}));
  }

  /// Network errors in plain words; anything else as the server said it.
  String _friendly(Object e) =>
      isSupervisionNetworkError(e) ? tr(context, 'No signal. Connect to the internet and try again.') : _msg(e);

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

  SelfieMode get _selfieMode =>
      selfieModeFor(_tracker.me.value?.settings ?? const SvSettings(), legacy: !(_tracker.api?.supportsExtras ?? false));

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
        if (go != true || !mounted) return;
      }
      final mode = _selfieMode;
      var photo = selfieToSend(mode, _optionalPhoto);
      if (selfieNeeded(mode, hasPhoto: photo != null)) {
        photo = await captureCheckInPhoto(context, propertyName: property.name, required: true);
        if (!mounted) return;
        if (!canSendCheckIn(mode, hasPhoto: photo != null)) {
          _snack(tr(context, 'A photo is required to check in.'), error: true);
          return;
        }
      }
      CheckInOutcome out;
      try {
        out = await _tracker.checkIn(property, fix, selfiePath: photo);
      } on ValetApiException catch (e) {
        // Settings changed on the portal since /me was loaded: the server now wants a photo.
        if (photo != null || mode == SelfieMode.off || !e.message.toLowerCase().contains('photo') || !mounted) rethrow;
        photo = await captureCheckInPhoto(context, propertyName: property.name, required: true);
        if (photo == null || !mounted) return;
        out = await _tracker.checkIn(property, fix, selfiePath: photo);
      }
      if (!mounted) return;
      HapticFeedback.mediumImpact();
      _optionalPhoto = null;
      if (out.queued != null) {
        _snack(tr(context, 'No signal - your check-in at {property} is saved and will be sent when you are back online.', {'property': property.name}),
            warning: true);
      } else {
        _snack(tr(context, 'Checked in at {property} (GPS ±{a} m).', {'property': out.visit!.propertyName, 'a': fix.accuracy.round()}));
        await _loadToday();
      }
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
        _tracker.onShift
            ? tr(context, 'Your visit ends now. Your shift keeps being recorded.')
            : tr(context, 'Your visit ends now and your location stops being recorded.'),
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
      HapticFeedback.mediumImpact();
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

  Future<void> _cancelPending(PendingCheckIn p) async {
    final go = await _confirm(
      tr(context, 'Cancel this check-in?'),
      tr(context, 'The check-in at {property} saved on this phone is deleted and not sent.', {'property': p.propertyName}),
      tr(context, 'Delete check-in'),
    );
    if (go != true) return;
    await _tracker.cancelPendingCheckIn();
  }

  Future<void> _addOptionalPhoto(SvProperty p) async {
    final path = await captureCheckInPhoto(context, propertyName: p.name, required: false);
    if (path != null && mounted) setState(() => _optionalPhoto = path);
  }

  // -------------------------------------------------------------------------------------------
  // Shift / SOS

  Future<void> _startShift() async {
    if (_shiftBusy || _busy) return;
    if (!await _askLocation()) {
      if (mounted) _snack(tr(context, 'Allow location for ValetFusion to start your shift.'), error: true);
      return;
    }
    setState(() => _shiftBusy = true);
    try {
      final fix = await _takeFix();
      if (!mounted) return;
      if (fix == null) {
        _snack(tr(context, 'No GPS fix. Move outside or near a window and try again.'), error: true);
        return;
      }
      await _tracker.startShift(fix);
      if (!mounted) return;
      HapticFeedback.mediumImpact();
      _snack(tr(context, 'Shift started. Your location is recorded until you end it.'));
      await _loadToday();
    } catch (e) {
      if (!mounted) return;
      _snack(_friendly(e), error: true);
      // "Already on shift" etc.: pick up the server's truth.
      if (!isSupervisionNetworkError(e)) _tracker.refresh().catchError((Object _) {});
    } finally {
      if (mounted) setState(() => _shiftBusy = false);
    }
  }

  Future<void> _endShift() async {
    if (_shiftBusy || _busy) return;
    final shift = _tracker.shift.value;
    if (shift == null) return;
    final alsoOut = visitEndedByShiftEnd(openVisit: _tracker.visit.value, waitingPropertyName: _tracker.pendingCheckIn.value?.propertyName);
    final go = await _confirm(
      tr(context, 'End your shift?'),
      alsoOut == null
          ? tr(context, 'Your location stops being recorded.')
          : tr(context, 'This will also check you out of {property}. Your location stops being recorded.', {'property': alsoOut}),
      tr(context, 'End shift'),
    );
    if (go != true || !mounted) return;
    setState(() => _shiftBusy = true);
    try {
      Position? fix;
      if (_tracker.access.value == LocationAccess.granted) fix = await _takeFix();
      fix ??= _tracker.position.value;
      if (!mounted) return;
      await _tracker.endShift(fix);
      if (!mounted) return;
      HapticFeedback.mediumImpact();
      _snack(tr(context, 'Shift ended - {d} on duty.', {'d': svDuration(context, DateTime.now().difference(shift.startedAt).inMinutes)}));
      await _loadToday();
    } catch (e) {
      if (mounted) _snack(_friendly(e), error: true);
    } finally {
      if (mounted) setState(() => _shiftBusy = false);
    }
  }

  /// After the 2-second hold: note, confirm, send.
  Future<void> _sos() async {
    final note = await showSosConfirm(context);
    if (note == null || !mounted) return;
    try {
      final r = await _tracker.sendSos(note: note);
      if (!mounted) return;
      HapticFeedback.heavyImpact();
      if (r == SosOutcome.sent) {
        _snack(tr(context, 'SOS sent at {time}.', {'time': svTime(context, DateTime.now())}));
      } else {
        _snack(tr(context, 'No signal - your SOS is saved and is sent as soon as you are online.'), warning: true);
      }
    } catch (e) {
      if (mounted) _info(tr(context, 'SOS not sent'), '${_friendly(e)}\n\n${tr(context, 'Call your manager now.')}');
    }
  }

  Future<void> _sosFromMenu() async {
    if (await showSosHoldDialog(context) && mounted) await _sos();
  }

  bool _sosAvailable(SvMe? me) => sosAvailable(
      onShift: _tracker.onShift,
      onVisit: _tracker.onDuty,
      sosEnabled: me?.settings.sosEnabled ?? true,
      legacy: _tracker.api?.isLegacy ?? true);

  // -------------------------------------------------------------------------------------------
  // Break / notes

  Future<void> _startBreak() async {
    if (_breakBusy) return;
    final max = _tracker.me.value?.settings.maxBreakMin ?? 30;
    final reason = await askBreakReason(context, maxBreakMin: max);
    if (reason == null || !mounted) return;
    setState(() => _breakBusy = true);
    try {
      await _tracker.startBreak(reason);
      HapticFeedback.mediumImpact();
      if (mounted) _snack(tr(context, 'Break started. Enjoy - tap End break when you are back.'));
    } catch (e) {
      if (mounted) _snack(_msg(e), error: true);
    } finally {
      if (mounted) setState(() => _breakBusy = false);
    }
  }

  Future<void> _endBreak() async {
    if (_breakBusy) return;
    final started = _tracker.currentBreak.value?.startedAt;
    setState(() => _breakBusy = true);
    try {
      await _tracker.endBreak();
      HapticFeedback.mediumImpact();
      if (mounted) {
        _snack(started == null
            ? tr(context, 'Break ended.')
            : tr(context, 'Welcome back - your break lasted {d}.', {'d': svDuration(context, DateTime.now().difference(started).inMinutes)}));
      }
    } catch (e) {
      if (mounted) _snack(_msg(e), error: true);
    } finally {
      if (mounted) setState(() => _breakBusy = false);
    }
  }

  Future<void> _note(String type, String propertyName) async {
    final note = await showNoteComposer(context, type: type, propertyName: propertyName);
    if (note != null && mounted) {
      _snack(note.isIncident ? tr(context, 'Incident reported.') : tr(context, 'Note saved.'));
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
    if (_tracker.onShift) {
      final go = await _confirm(
        tr(context, 'Your shift is still on'),
        tr(context, 'Logging out stops recording your shift. End your shift first if you are done.'),
        tr(context, 'Log out'),
      );
      if (go != true) return;
    } else if (visit != null) {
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

  void _callContact(SvContact c) => svLaunch(context, telUri(c.phone));

  void _openDetails(SvProperty p, {bool offDuty = false, SvPlanItem? plan}) {
    showPropertyDetails(context, p, plan: plan, onCheckIn: offDuty
        ? () {
            setState(() => _selectedId = p.id);
            _checkIn(p);
          }
        : null);
  }

  // -------------------------------------------------------------------------------------------
  // UI

  @override
  Widget build(BuildContext context) {
    final contact = _tracker.me.value?.quickContact;
    final showSos = _sosAvailable(_tracker.me.value);
    // What's New / the rating prompt wait while a check-in (GPS, photo), shift, break or photo
    // change is in progress, and never cover a dialog, sheet or the camera.
    return EngagementScope(
      isBusy: () => _busy || _shiftBusy || _breakBusy || _photoBusy.value,
      child: Scaffold(
      appBar: AppBar(
        title: Text(tr(context, 'Supervisor')),
        actions: [
          const NotificationBell(),
          PopupMenuButton<String>(
            onSelected: (v) {
              if (v == 'lang') LocaleController.set(isArabic(context) ? 'en' : 'ar');
              if (v == 'call' && contact != null) _callContact(contact);
              if (v == 'sos') _sosFromMenu();
              if (v == 'whatsnew') WhatsNewPage.open(context);
              if (v == 'logout') _logout();
            },
            itemBuilder: (ctx) => [
              if (showSos)
                PopupMenuItem(value: 'sos', child: Row(children: [Icon(Icons.sos, color: ctx.vf.danger), const SizedBox(width: 10), Text(tr(ctx, 'SOS'))])),
              if (contact != null) PopupMenuItem(value: 'call', child: Text(tr(ctx, 'Call my manager'))),
              PopupMenuItem(value: 'lang', child: Text(isArabic(ctx) ? 'English' : 'العربية')),
              PopupMenuItem(value: 'whatsnew', child: Text(tr(ctx, "What's new"))),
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
          NavigationDestination(icon: const Icon(Icons.calendar_month_outlined), label: tr(context, 'History')),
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
      ),
    );
  }

  Widget _homeTab() {
    if (_loading) return const SvSkeleton();
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.cloud_off, size: 48, color: context.vf.textSecondary),
            const SizedBox(height: 12),
            Text(_error!, textAlign: TextAlign.center),
            const SizedBox(height: 16),
            FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size(200, 52)),
              onPressed: () => _load(first: true),
              icon: const Icon(Icons.refresh),
              label: Text(tr(context, 'Try again')),
            ),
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
        _tracker.pendingCheckIn,
        _tracker.lastPingAt,
        _tracker.currentBreak,
        _tracker.leftSite,
        _tracker.breakOverAlert,
        _tracker.todayNotes,
        _tracker.shift,
        _tracker.placeId,
        _tracker.travelledM,
        _tracker.sosSentAt,
        _tracker.pendingSos,
      ]),
      builder: (context, _) {
        final me = _tracker.me.value;
        final visit = _tracker.visit.value;
        final pending = _tracker.pendingCheckIn.value;
        final brk = _tracker.currentBreak.value;
        final pos = _tracker.position.value;
        final gpsOk = _tracker.access.value == LocationAccess.granted && _tracker.isFresh(pos);
        final lat = gpsOk ? pos?.latitude : null;
        final lng = gpsOk ? pos?.longitude : null;
        final all = me?.properties ?? const <SvProperty>[];
        final byDistance = sortByDistance(all, lat, lng);
        // Preselect the nearest until the supervisor picks one.
        if (_selectedId == null || !byDistance.any((p) => p.property.id == _selectedId)) {
          _selectedId = nearestProperty(byDistance)?.id;
        }
        final selected = byDistance.where((p) => p.property.id == _selectedId).firstOrNull;
        final visitProperty = visit == null ? null : me?.property(visit.propertyId);
        final offDuty = visit == null && pending == null;
        final list = offDuty
            ? filterProperties(all, query: _search.text, area: _area, sort: _sort, lat: lat, lng: lng)
            : const <PropertyDistance>[];
        final shown = visibleCount(list.length, _shown);
        final arrival = me == null
            ? null
            : arrivalSuggestion(all, lat: lat, lng: lng, checkedIn: visit != null, pendingCheckIn: pending != null, dismissed: _dismissedArrivals);

        final top = <Widget>[
          if (me != null) _header(me),
          const SizedBox(height: 14),
          ..._banners(visit, pending),
          if (visit != null && visitProperty != null) ..._leftSiteBanner(visit, visitProperty),
          ..._shiftSection(me, gpsOk && pos != null),
          if (arrival != null && !_busy) _arrivalCard(arrival, lat!, lng!),
          if (_tracker.onShift && visit == null && pending == null)
            const SizedBox.shrink()
          else ...[
            _statusCard(visit, visitProperty, lat, lng, gpsOk, pending, brk),
            const SizedBox(height: 14),
          ],
          if (pending != null)
            _pendingCard(pending)
          else if (visit != null) ...[
            if (brk != null) ...[
              BreakCard(
                brk: brk,
                maxBreakMin: me?.settings.maxBreakMin ?? 30,
                busy: _breakBusy,
                serverSaysOver: _tracker.breakOverAlert.value,
                onEnd: _endBreak,
              ),
              const SizedBox(height: 14),
            ],
            _dutyCard(visit, visitProperty, lat, lng, gpsOk, pos, brk != null),
          ],
          ..._notesSection(visit),
          if (me != null && me.todayPlan.isNotEmpty) ..._planSection(me, lat, lng, offDuty),
          if (offDuty) ..._propertyControls(all, list.length, shown),
        ];
        final bottom = <Widget>[
          if (offDuty && list.length > shown)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: OutlinedButton.icon(
                style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                onPressed: () => setState(() => _shown = shown + kPropertyPageSize),
                icon: const Icon(Icons.expand_more),
                label: Text(tr(context, 'Show more ({n} left)', {'n': list.length - shown})),
              ),
            ),
          const SizedBox(height: 20),
          ..._todayList(),
        ];

        return Column(
          children: [
            Expanded(
              child: RefreshIndicator(
                onRefresh: _load,
                child: CustomScrollView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  slivers: [
                    SliverPadding(padding: const EdgeInsets.fromLTRB(16, 12, 16, 0), sliver: SliverList.list(children: top)),
                    if (offDuty)
                      SliverPadding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        sliver: SliverList.builder(
                          itemCount: shown,
                          itemBuilder: (context, i) => _propertyTile(list[i]),
                        ),
                      ),
                    SliverPadding(padding: const EdgeInsets.fromLTRB(16, 0, 16, 24), sliver: SliverList.list(children: bottom)),
                  ],
                ),
              ),
            ),
            if (offDuty && selected != null) _checkInBar(selected, me, gpsOk),
          ],
        );
      },
    );
  }

  Widget _header(SvMe me) {
    final vf = context.vf;
    final name = me.person.fullName;
    final sub = [me.person.designation, me.person.groupName].whereType<String>().join(' · ');
    final canEditPhoto = me.settings.selfServicePhoto && (_tracker.api?.supportsExtras ?? false);
    final contact = me.quickContact;
    return Row(children: [
      ValueListenableBuilder<bool>(
        valueListenable: _photoBusy,
        builder: (context, busy, _) => SvAvatar(
          person: me.person,
          radius: 28,
          busy: busy,
          onTap: canEditPhoto ? () => changeProfilePhoto(context, busy: _photoBusy) : null,
        ),
      ),
      const SizedBox(width: 12),
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(name.isEmpty ? tr(context, 'Supervisor') : name, style: Theme.of(context).textTheme.titleLarge),
          if (sub.isNotEmpty) Text(sub, style: TextStyle(color: vf.textSecondary)),
        ]),
      ),
      if (contact != null)
        Tooltip(
          message: contact.name == null ? tr(context, 'Call my manager') : tr(context, 'Call {name}', {'name': contact.name}),
          child: IconButton.filledTonal(
            constraints: const BoxConstraints(minWidth: 52, minHeight: 52),
            onPressed: () => _callContact(contact),
            icon: const Icon(Icons.support_agent),
          ),
        ),
    ]);
  }

  /// Shift card (Start / running) and the SOS button. Hidden on an old server.
  List<Widget> _shiftSection(SvMe? me, bool hasFix) {
    if (me == null || (_tracker.api?.isLegacy ?? true)) return const [];
    final vf = context.vf;
    final shift = _tracker.shift.value;
    final out = <Widget>[];
    if (me.shiftSupported || shift != null) {
      if (shift == null) {
        out.add(ShiftStartCard(busy: _shiftBusy, onStart: _busy ? null : _startShift));
      } else {
        final id = _tracker.placeId.value;
        final name = id == null ? null : me.property(id)?.name;
        out.add(ShiftActiveCard(
          shift: shift,
          placeLine: shiftPlaceLine(context, hasFix: hasFix, propertyName: name),
          atProperty: hasFix && name != null,
          travelledM: _tracker.travelledM.value,
          lastReport: _tracker.lastPingAt.value,
          busy: _shiftBusy,
          onEnd: _busy ? null : _endShift,
        ));
      }
      out.add(const SizedBox(height: 14));
    }
    if (_sosAvailable(me)) {
      final waiting = _tracker.pendingSos.value;
      final sent = _tracker.sosSentAt.value;
      out.add(SosHoldButton(onHeld: _sos));
      if (waiting != null) {
        out.add(Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(tr(context, 'SOS waiting to send - saved at {time}', {'time': svTime(context, waiting.at.toLocal())}),
              key: const ValueKey('sos-waiting'), style: TextStyle(color: vf.warning, fontWeight: FontWeight.w600)),
        ));
      } else if (sent != null) {
        out.add(Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(tr(context, 'SOS sent at {time}', {'time': svTime(context, sent)}),
              key: const ValueKey('sos-sent'), style: TextStyle(color: vf.success, fontWeight: FontWeight.w600)),
        ));
      }
      out.add(const SizedBox(height: 14));
    }
    return out;
  }

  List<Widget> _banners(SvVisit? visit, PendingCheckIn? pending) {
    final vf = context.vf;
    final out = <Widget>[];
    final access = _tracker.access.value;
    if (access != LocationAccess.granted && _tracker.recording) {
      // Shift / visit running with the location off: nothing is being recorded - say it loudly.
      out.add(SvBanner(
        icon: Icons.location_off,
        color: vf.danger,
        background: vf.dangerSoft,
        title: tr(context, 'Location is off'),
        text: _tracker.onShift
            ? tr(context, 'Location is off - your shift is not being recorded. Turn it on.')
            : tr(context, 'Location is off - your visit is not being recorded. Turn it on.'),
        actions: [
          FilledButton.icon(
            style: FilledButton.styleFrom(backgroundColor: vf.danger, foregroundColor: Colors.white, minimumSize: const Size(0, 44)),
            onPressed: _askLocation,
            icon: const Icon(Icons.settings, size: 18),
            label: Text(tr(context, 'Open settings')),
          ),
        ],
      ));
    } else if (access != LocationAccess.granted) {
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
      out.add(SvBanner(
          icon: Icons.location_off, color: vf.danger, background: vf.dangerSoft, text: text, actions: [TextButton(onPressed: _askLocation, child: Text(button))]));
    }
    final points = _tracker.pendingPings.value;
    final online = _tracker.online.value;
    if (!online || points > 0) {
      final parts = <String>[
        if (pending != null) tr(context, 'Check-in waiting to send'),
        if (points > 0) tr(context, '{n} points waiting', {'n': points}),
      ];
      out.add(SvBanner(
        icon: online ? Icons.cloud_upload_outlined : Icons.cloud_off,
        color: vf.warning,
        background: vf.warningSoft,
        title: online ? tr(context, 'Sending saved data') : tr(context, 'You are offline'),
        text: [
          if (!online) tr(context, 'Check-ins and your position are saved on this phone and sent when you are back online.'),
          ...parts,
        ].join(' · '),
        actions: [
          if (online && (points > 0 || pending != null)) TextButton(onPressed: () => _tracker.flushQueue(), child: Text(tr(context, 'Send now'))),
        ],
      ));
    }
    if ((visit != null || pending != null || _tracker.onShift) && Platform.isIOS && !kIosBackgroundLocation) {
      out.add(SvBanner(
          icon: Icons.phone_iphone,
          color: vf.live,
          background: vf.infoSoft,
          text: _tracker.onShift
              ? tr(context, 'Keep the app open on iPhone so your shift is recorded.')
              : tr(context, 'Keep the app open on iPhone so your visit is recorded.')));
    }
    return out;
  }

  List<Widget> _leftSiteBanner(SvVisit visit, SvProperty property) {
    final s = _tracker.leftSite.value;
    if (!s.visible(checkedIn: true, onBreak: _tracker.currentBreak.value != null)) return const [];
    final vf = context.vf;
    final d = s.distanceM;
    return [
      SvBanner(
        icon: Icons.directions_walk,
        color: vf.warning,
        background: vf.warningSoft,
        title: tr(context, 'Outside your property'),
        text: d != null
            ? tr(context, 'You are {d} from {property} - return or check out.', {'d': svDistance(context, d), 'property': property.name})
            : tr(context, 'You are outside {property}. Please return or check out.', {'property': property.name}),
        onClose: _tracker.snoozeLeftSite,
        actions: [
          if (_tracker.api?.supportsExtras ?? false)
            OutlinedButton.icon(onPressed: _breakBusy ? null : _startBreak, icon: const Icon(Icons.free_breakfast_outlined, size: 18), label: Text(tr(context, "I'm on a break"))),
          FilledButton.icon(onPressed: _busy ? null : () => _checkOut(visit), icon: const Icon(Icons.logout, size: 18), label: Text(tr(context, 'Check out'))),
        ],
      ),
    ];
  }

  Widget _arrivalCard(SvProperty p, double lat, double lng) {
    final vf = context.vf;
    final d = distanceToProperty(p, lat, lng);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: SvCard(
        color: vf.successSoft,
        borderColor: vf.success.withValues(alpha: 0.4),
        padding: const EdgeInsets.fromLTRB(16, 14, 8, 12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(Icons.where_to_vote, color: vf.success, size: 30),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(tr(context, "You're at {property} - check in?", {'property': p.name}),
                    style: TextStyle(fontWeight: FontWeight.w700, fontSize: 16, color: vf.textPrimary)),
                if (d != null) Text(tr(context, '{d} from the entrance point', {'d': svDistance(context, d)}), style: TextStyle(color: vf.textBody)),
              ]),
            ),
            IconButton(
              tooltip: tr(context, 'Not now'),
              onPressed: () => setState(() => _dismissedArrivals.add(p.id)),
              icon: Icon(Icons.close, color: vf.textSecondary),
            ),
          ]),
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsetsDirectional.only(end: 8),
            child: FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50), backgroundColor: vf.success, foregroundColor: Colors.white),
              onPressed: _busy
                  ? null
                  : () {
                      setState(() => _selectedId = p.id);
                      _checkIn(p);
                    },
              icon: const Icon(Icons.login),
              label: Text(tr(context, 'Check in at {property}', {'property': p.name}), overflow: TextOverflow.ellipsis),
            ),
          ),
        ]),
      ),
    );
  }

  Widget _statusCard(SvVisit? visit, SvProperty? property, double? lat, double? lng, bool gpsOk, PendingCheckIn? pending, SvBreak? brk) {
    final state = dutyStateFor(
        checkedIn: visit != null, property: property, lat: lat, lng: lng, gpsOk: gpsOk, onBreak: brk != null, waitingToSend: pending != null);
    final vf = context.vf;
    late final Color color;
    late final Color soft;
    late final IconData icon;
    late final String title;
    String? sub;
    final since = visit == null ? '' : svTime(context, visit.checkInAt);
    switch (state) {
      case DutyState.offDuty:
        color = vf.textSecondary;
        soft = vf.card2;
        icon = Icons.bedtime_outlined;
        title = tr(context, 'Off duty');
        sub = tr(context, 'Pick the property you are at and check in.');
        break;
      case DutyState.onSite:
        color = vf.success;
        soft = vf.successSoft;
        icon = Icons.verified;
        title = tr(context, 'On site at {property}', {'property': visit!.propertyName});
        sub = tr(context, 'Since {time}', {'time': since});
        break;
      case DutyState.outside:
        final d = distanceToProperty(property!, lat, lng)!;
        color = vf.warning;
        soft = vf.warningSoft;
        icon = Icons.directions_walk;
        title = tr(context, 'Outside the property radius - {d} away', {'d': svDistance(context, d)});
        sub = tr(context, 'Checked in at {property} since {time}', {'property': visit!.propertyName, 'time': since});
        break;
      case DutyState.noGps:
        color = vf.danger;
        soft = vf.dangerSoft;
        icon = Icons.gps_off;
        title = tr(context, 'No GPS');
        sub = tr(context, 'Checked in at {property} since {time}', {'property': visit!.propertyName, 'time': since});
        break;
      case DutyState.checkedInUnknown:
        color = vf.success;
        soft = vf.successSoft;
        icon = Icons.location_on;
        title = tr(context, 'Checked in at {property}', {'property': visit!.propertyName});
        sub = tr(context, 'Since {time}', {'time': since});
        break;
      case DutyState.onBreak:
        color = vf.live;
        soft = vf.infoSoft;
        icon = Icons.free_breakfast_outlined;
        title = tr(context, 'On a break');
        sub = tr(context, 'Checked in at {property} since {time}', {'property': visit!.propertyName, 'time': since});
        break;
      case DutyState.waitingToSend:
        color = vf.warning;
        soft = vf.warningSoft;
        icon = Icons.cloud_upload_outlined;
        title = tr(context, 'Checked in at {property} - waiting to send', {'property': pending!.propertyName});
        sub = tr(context, 'Saved on this phone at {time}. It is sent as soon as you are online.', {'time': svTime(context, pending.at.toLocal())});
        break;
    }
    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: soft,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: color.withValues(alpha: 0.45), width: 1.5),
        ),
        child: Row(children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(color: color.withValues(alpha: 0.16), shape: BoxShape.circle),
            child: Icon(icon, color: color, size: 30),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: Theme.of(context).textTheme.titleLarge?.copyWith(color: color, fontWeight: FontWeight.w800, fontSize: 19)),
              const SizedBox(height: 2),
              Text(sub, style: TextStyle(color: vf.textBody)),
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _pendingCard(PendingCheckIn p) {
    final vf = context.vf;
    final online = _tracker.online.value;
    return SvCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (p.selfiePath != null) ...[
            InkWell(onTap: () => openSvPhoto(context, path: p.selfiePath), child: SvPhoto(path: p.selfiePath, size: 64, radius: 12)),
            const SizedBox(width: 12),
          ],
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(p.propertyName, style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 2),
              SvPill(text: tr(context, 'Waiting to send'), icon: Icons.schedule_send, color: vf.warning, background: vf.warningSoft),
              const SizedBox(height: 4),
              Text(tr(context, 'Checked in {time} (GPS ±{a} m)', {'time': svTime(context, p.at.toLocal()), 'a': (p.accuracyM ?? 0).round()}),
                  style: TextStyle(color: vf.textSecondary, fontSize: 13)),
            ]),
          ),
        ]),
        const SizedBox(height: 12),
        Center(child: _LiveTimer(since: p.at.toLocal())),
        Center(child: Text(tr(context, 'Time on duty'), style: TextStyle(color: vf.textSecondary))),
        const SizedBox(height: 12),
        Wrap(spacing: 10, runSpacing: 8, alignment: WrapAlignment.center, children: [
          if (online)
            FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size(140, 48)),
              onPressed: () => _tracker.flushQueue(),
              icon: const Icon(Icons.send),
              label: Text(tr(context, 'Send now')),
            ),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(minimumSize: const Size(140, 48), foregroundColor: vf.danger),
            onPressed: () => _cancelPending(p),
            icon: const Icon(Icons.delete_outline),
            label: Text(tr(context, 'Delete check-in')),
          ),
        ]),
      ]),
    );
  }

  Widget _dutyCard(SvVisit visit, SvProperty? property, double? lat, double? lng, bool gpsOk, Position? pos, bool onBreak) {
    final vf = context.vf;
    final d = property == null ? null : distanceToProperty(property, lat, lng);
    final inside = property != null && isInsideRadius(d, property.radiusM);
    final last = _tracker.lastPingAt.value;
    final extras = _tracker.api?.supportsExtras ?? false;
    return SvCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (visit.selfieUrl != null) ...[
            InkWell(
              onTap: () => openSvPhoto(context, url: visit.selfieUrl, title: tr(context, 'Check-in photo')),
              child: SvPhoto(url: visit.selfieUrl, size: 52, radius: 12),
            ),
            const SizedBox(width: 12),
          ],
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(visit.propertyName, style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
              if (property?.address != null) Text(property!.address!, style: TextStyle(color: vf.textSecondary)),
            ]),
          ),
          if (property != null)
            IconButton(
              tooltip: tr(context, 'Property details'),
              onPressed: () => _openDetails(property),
              icon: const Icon(Icons.info_outline),
            ),
        ]),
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
        if (extras) ...[
          const SizedBox(height: 16),
          Row(children: [
            if (!onBreak) ...[
              Expanded(child: _ActionTile(icon: Icons.free_breakfast_outlined, label: tr(context, 'Break'), color: vf.live, onTap: _breakBusy ? null : _startBreak)),
              const SizedBox(width: 8),
            ],
            Expanded(child: _ActionTile(icon: Icons.sticky_note_2_outlined, label: tr(context, 'Note'), color: vf.textBody, onTap: () => _note('NOTE', visit.propertyName))),
            const SizedBox(width: 8),
            Expanded(child: _ActionTile(icon: Icons.report_outlined, label: tr(context, 'Incident'), color: vf.danger, onTap: () => _note('INCIDENT', visit.propertyName))),
          ]),
        ],
        const SizedBox(height: 12),
        FilledButton.icon(
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
          onPressed: _busy ? null : () => _checkOut(visit),
          icon: const Icon(Icons.logout),
          label: Text(tr(context, 'Check out')),
        ),
      ]),
    );
  }

  List<Widget> _notesSection(SvVisit? visit) {
    final local = _tracker.todayNotes.value;
    final ids = local.map((n) => n.id).whereType<int>().toSet();
    final fromServer = _today.expand((v) => v.notes).where((n) => n.id == null || !ids.contains(n.id));
    final notes = [...local, ...fromServer]..sort((a, b) => b.at.compareTo(a.at));
    if (notes.isEmpty) return const [];
    return [
      const SizedBox(height: 8),
      SvSectionHeader(title: tr(context, "Today's notes"), subtitle: tr(context, '{n} sent', {'n': notes.length})),
      SvNotesList(notes: notes),
    ];
  }

  List<Widget> _planSection(SvMe me, double? lat, double? lng, bool offDuty) {
    final vf = context.vf;
    final visitedIds = _today.map((v) => v.propertyId).toSet();
    final currentId = _tracker.visit.value?.propertyId ?? _tracker.pendingCheckIn.value?.propertyId;
    final items = [...me.todayPlan]..sort((a, b) => a.sortKey.compareTo(b.sortKey));
    final done = items.where((i) => i.visitedToday || visitedIds.contains(i.propertyId)).length;
    return [
      const SizedBox(height: 8),
      SvSectionHeader(
        title: tr(context, "Today's plan"),
        subtitle: tr(context, '{done} of {total} visited', {'done': done, 'total': items.length}),
        trailing: SizedBox(
          width: 56,
          height: 56,
          child: Stack(alignment: Alignment.center, children: [
            CircularProgressIndicator(
                value: items.isEmpty ? 0 : done / items.length, strokeWidth: 5, color: vf.success, backgroundColor: vf.line),
            Text('$done/${items.length}', textDirection: TextDirection.ltr, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12)),
          ]),
        ),
      ),
      ...items.map((item) {
        final visited = item.visitedToday || visitedIds.contains(item.propertyId);
        final current = item.propertyId == currentId;
        final property = me.property(item.propertyId);
        final d = property == null ? null : distanceToProperty(property, lat, lng);
        final t = item.scheduledTime;
        final color = current ? vf.live : (visited ? vf.success : vf.textSecondary);
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: SvCard(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            onTap: property == null ? null : () => _openDetails(property, offDuty: offDuty, plan: item),
            child: Row(children: [
              Icon(current ? Icons.radio_button_checked : (visited ? Icons.check_circle : Icons.radio_button_unchecked), color: color, size: 28),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(item.name.isEmpty ? (property?.name ?? '') : item.name,
                      style: TextStyle(fontWeight: FontWeight.w700, fontSize: 15.5, color: vf.textPrimary)),
                  Text(
                    [
                      t == null
                          ? tr(context, 'Any time')
                          : tr(context, 'Scheduled {time}', {'time': '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}'}),
                      current ? tr(context, 'You are here now') : (visited ? tr(context, 'Visited') : tr(context, 'Not visited yet')),
                    ].join(' · '),
                    style: TextStyle(color: current ? vf.live : vf.textSecondary, fontSize: 13),
                  ),
                ]),
              ),
              if (d != null) Text(svDistance(context, d), style: const TextStyle(fontWeight: FontWeight.w700)),
              Icon(Icons.chevron_right, color: vf.textSecondary),
            ]),
          ),
        );
      }),
    ];
  }

  List<Widget> _propertyControls(List<SvProperty> all, int matches, int shown) {
    if (all.isEmpty) {
      return [
        const SizedBox(height: 8),
        SvCard(
          child: Row(children: [
            Icon(Icons.apartment_outlined, color: context.vf.textSecondary, size: 32),
            const SizedBox(width: 12),
            Expanded(child: Text(tr(context, 'No properties are assigned to you yet. Ask your manager to assign them on the portal.'))),
          ]),
        ),
      ];
    }
    final vf = context.vf;
    final areas = propertyAreas(all);
    final searchable = all.length > 5;
    return [
      const SizedBox(height: 8),
      SvSectionHeader(
        title: tr(context, 'Your properties'),
        subtitle: matches == all.length
            ? tr(context, '{n} assigned', {'n': all.length})
            : tr(context, '{n} of {total} match', {'n': matches, 'total': all.length}),
        trailing: SegmentedButton<PropertySort>(
          showSelectedIcon: false,
          style: SegmentedButton.styleFrom(visualDensity: VisualDensity.compact, minimumSize: const Size(0, 40)),
          segments: [
            ButtonSegment(value: PropertySort.distance, icon: const Icon(Icons.near_me_outlined, size: 18), tooltip: tr(context, 'Nearest first'), label: Text(tr(context, 'Distance'))),
            ButtonSegment(value: PropertySort.name, icon: const Icon(Icons.sort_by_alpha, size: 18), tooltip: tr(context, 'A to Z'), label: Text(tr(context, 'Name'))),
          ],
          selected: {_sort},
          onSelectionChanged: (s) => setState(() {
            _sort = s.first;
            _shown = kPropertyPageSize;
          }),
        ),
      ),
      if (searchable)
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: TextField(
            controller: _search,
            textInputAction: TextInputAction.search,
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search),
              hintText: tr(context, 'Search name, client, address or area'),
              suffixIcon: _search.text.isEmpty
                  ? null
                  : IconButton(tooltip: tr(context, 'Clear'), onPressed: _search.clear, icon: const Icon(Icons.close)),
            ),
          ),
        ),
      if (areas.isNotEmpty)
        SizedBox(
          height: 48,
          child: ListView(
            scrollDirection: Axis.horizontal,
            children: [
              _areaChip(null, tr(context, 'All areas')),
              ...areas.map((a) => _areaChip(a, a)),
            ],
          ),
        ),
      if (matches == 0)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 24),
          child: Column(children: [
            Icon(Icons.search_off, size: 36, color: vf.textSecondary),
            const SizedBox(height: 6),
            Text(tr(context, 'No property matches your search.'), textAlign: TextAlign.center, style: TextStyle(color: vf.textSecondary)),
          ]),
        ),
      const SizedBox(height: 6),
    ];
  }

  Widget _areaChip(String? area, String label) {
    final selected = _area == area;
    return Padding(
      padding: const EdgeInsetsDirectional.only(end: 8),
      child: FilterChip(
        label: Text(label),
        selected: selected,
        showCheckmark: false,
        onSelected: (_) => setState(() {
          _area = area;
          _shown = kPropertyPageSize;
        }),
      ),
    );
  }

  Widget _propertyTile(PropertyDistance pd) {
    final vf = context.vf;
    final p = pd.property;
    final primary = Theme.of(context).colorScheme.primary;
    final selected = p.id == _selectedId;
    final details = [p.client, p.address].whereType<String>().join(' · ');
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: selected ? primary.withValues(alpha: 0.07) : vf.card,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: selected ? primary : vf.line, width: selected ? 2 : 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => setState(() => _selectedId = p.id),
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(12, 12, 4, 12),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Icon(selected ? Icons.radio_button_checked : Icons.radio_button_off, color: selected ? primary : vf.textSecondary),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(p.name, style: TextStyle(fontWeight: FontWeight.w700, fontSize: 16, color: vf.textPrimary)),
                  if (details.isNotEmpty) Text(details, style: TextStyle(color: vf.textSecondary), maxLines: 2, overflow: TextOverflow.ellipsis),
                  const SizedBox(height: 4),
                  Wrap(spacing: 6, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                    if (pd.inside) SvPill(text: tr(context, 'Inside radius'), icon: Icons.check, color: vf.success, background: vf.successSoft),
                    if (p.area != null) SvPill(text: p.area!, color: vf.textBody, background: vf.card2),
                    if (p.hours != null)
                      Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.schedule, size: 14, color: vf.textSecondary),
                        const SizedBox(width: 4),
                        Text(tr(context, 'Open {hours}', {'hours': p.hours}), textDirection: TextDirection.ltr, style: TextStyle(fontSize: 12, color: vf.textSecondary)),
                      ]),
                  ]),
                ]),
              ),
              const SizedBox(width: 8),
              Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                Text(pd.distanceM == null ? (p.hasPosition ? '—' : tr(context, 'No position')) : svDistance(context, pd.distanceM!),
                    style: TextStyle(fontWeight: FontWeight.w700, color: vf.textPrimary)),
                IconButton(
                  tooltip: tr(context, 'Property details'),
                  onPressed: () => _openDetails(p, offDuty: true),
                  icon: Icon(Icons.info_outline, color: vf.textSecondary),
                ),
              ]),
            ]),
          ),
        ),
      ),
    );
  }

  Widget _checkInBar(PropertyDistance selected, SvMe? me, bool gpsOk) {
    final vf = context.vf;
    final required = me?.settings.requireOnSiteCheckIn ?? true;
    final p = selected.property;
    final mode = _selfieMode;
    // Required: only inside the radius (a property without a position is left to the server).
    final enabled = !_busy && (!required || selected.inside || !p.hasPosition);
    String? hint;
    if (required && !enabled && !_busy) {
      hint = !gpsOk
          ? tr(context, 'Waiting for your GPS position...')
          : tr(context, 'Move within {r} m of {property} to check in.', {'r': p.radiusM, 'property': p.name});
    } else if (!required && selected.distanceM != null && !selected.inside) {
      hint = tr(context, 'You are outside the property radius.');
    } else if (mode == SelfieMode.required) {
      hint = tr(context, 'A photo of you is taken when you check in.');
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
              child: Text(hint, textAlign: TextAlign.center, style: TextStyle(color: vf.textSecondary, fontSize: 13)),
            ),
          Row(children: [
            if (mode == SelfieMode.optional) ...[
              if (_optionalPhoto != null)
                Stack(clipBehavior: Clip.none, children: [
                  InkWell(onTap: () => openSvPhoto(context, path: _optionalPhoto), child: SvPhoto(path: _optionalPhoto, size: 52, radius: 12)),
                  PositionedDirectional(
                    top: -10,
                    end: -10,
                    child: IconButton.filledTonal(
                      visualDensity: VisualDensity.compact,
                      tooltip: tr(context, 'Remove photo'),
                      onPressed: () => setState(() => _optionalPhoto = null),
                      icon: const Icon(Icons.close, size: 14),
                    ),
                  ),
                ])
              else
                Tooltip(
                  message: tr(context, 'Add photo'),
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(minimumSize: const Size(56, 54), padding: const EdgeInsets.symmetric(horizontal: 12)),
                    onPressed: _busy ? null : () => _addOptionalPhoto(p),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      const Icon(Icons.add_a_photo_outlined, size: 20),
                      Text(tr(context, 'Add photo'), style: const TextStyle(fontSize: 11)),
                    ]),
                  ),
                ),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: FilledButton.icon(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
                onPressed: enabled ? () => _checkIn(p) : null,
                icon: _busy
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : Icon(mode == SelfieMode.required ? Icons.photo_camera_front_outlined : Icons.login),
                label: Text(tr(context, 'Check in at {property}', {'property': p.name}), overflow: TextOverflow.ellipsis),
              ),
            ),
          ]),
        ]),
      ),
    );
  }

  List<Widget> _todayList() {
    final vf = context.vf;
    return [
      SvSectionHeader(title: tr(context, "Today's visits")),
      if (_today.isEmpty) Text(tr(context, 'No visits yet today.'), style: TextStyle(color: vf.textSecondary)),
      ..._today.map((v) => SupervisorVisitTile(visit: v)),
    ];
  }
}

/// Big square-ish button with an icon over its label (Break / Note / Incident).
class _ActionTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback? onTap;
  const _ActionTile({required this.icon, required this.label, required this.color, this.onTap});

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    return Material(
      color: vf.card2,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14), side: BorderSide(color: vf.line)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 68),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              Icon(icon, color: onTap == null ? vf.textSecondary : color, size: 26),
              const SizedBox(height: 4),
              Text(label, textAlign: TextAlign.center, style: TextStyle(fontWeight: FontWeight.w600, color: vf.textPrimary)),
            ]),
          ),
        ),
      ),
    );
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
      style: AppTheme.numeral(size: 44, color: context.vf.textPrimary),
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
