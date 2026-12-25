// lib/services/supervisor_tracker.dart
//
// Owns the supervisor's GPS from the moment the supervisor screen opens until logout:
//
//  * Off duty, app on screen ("idle"): a plain position stream so the property list can be sorted
//    by distance, the check-in button knows whether we are inside the radius, and the screen can
//    suggest "You're at <property> - check in?". Nothing is sent to the server. Stopped as soon as
//    the app leaves the screen.
//  * Checked in ("tracking"): every pingIntervalSec (server setting) the latest fix is sent with
//    POST /me/ping.
//      - Android: the stream runs as a foreground service with a persistent notification
//        "ValetFusion - checked in at <property>", so pings continue with the screen off or the
//        app in the background, until check-out.
//      - iPhone: background location is OFF (kIosBackgroundLocation, App Store 2.5.4), so the
//        stream and the timer stop when the app leaves the screen and resume - with an immediate
//        ping - when it comes back. The screen tells the supervisor to keep the app open.
//  * No signal: points go to PingQueue (kept on the phone) and are replayed with POST /me/pings
//    when the connection is back (connectivity change, next tick, pull to refresh). A check-in
//    made without signal waits in CheckInStore with its photo ("Waiting to send"); it goes first,
//    and the points recorded meanwhile follow it.
//  * Left the property: each fix while checked in feeds LeftSiteDetector (the server's rule:
//    beyond radius + max(accuracy, 25 m) for 2 points in a row). Once outside for
//    leftSiteGraceMin the screen shows a calm banner. The server's SUPERVISION_LEFT_SITE push shows
//    the same banner; SUPERVISION_BREAK_OVER raises the break-over one.
//  * Break: START / END on the server; the start time is also kept on the phone for the timer.
//  * Notes: today's notes / incidents sent from this phone are listed (kept for the day).
//  * Shift (1.3.22): Start shift / End shift on the server. The GPS and the pings run for the whole
//    shift, visit or not (Android foreground service "ValetFusion - shift in progress"; iPhone:
//    app open only). The live line "At <property>" is worked out here from the assigned
//    properties (PlaceResolver); pings are skipped while the phone sits still (PingGate) but a
//    heartbeat goes at least every 3 intervals.
//  * Location off during a shift / visit: reported with POST /me/health (queued offline) and shown
//    as a red banner; SOS: POST /me/sos with the position (queued offline, retried).
//
// One GPS stream at a time (Android geolocator allows only one per app); check-in/out fixes
// ([freshFix]) listen to the same stream.
import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io' show Platform;
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../config/ios_background_location.dart';
import '../l10n/app_strings.dart';
import 'notification_service.dart';
import 'supervision_api.dart';
import 'supervision_checkin_queue.dart';
import 'supervision_location.dart' as loc;
import 'supervision_location.dart' show LocationAccess, SupervisionLocation;
import 'supervision_logic.dart';
import 'supervision_models.dart';
import 'supervision_photos.dart';
import 'supervision_ping_queue.dart';
import 'supervision_safety_queue.dart';
import 'supervision_shift.dart';
import 'valet_service.dart' show ValetApiException;

enum _GpsMode { off, idle, tracking }

/// The break in progress.
class SvBreak {
  final DateTime startedAt;
  final String? reason;
  const SvBreak({required this.startedAt, this.reason});
}

/// What the left-site banner needs.
class LeftSiteStatus {
  /// Outside (detected on this phone) for longer than the grace period.
  final bool graceOver;
  /// The server's SUPERVISION_LEFT_SITE reminder arrived and we have not been seen back inside.
  final bool serverAlert;
  final double? distanceM;
  final DateTime? snoozedUntil;
  const LeftSiteStatus({this.graceOver = false, this.serverAlert = false, this.distanceM, this.snoozedUntil});

  static const none = LeftSiteStatus();

  bool snoozed(DateTime now) => snoozedUntil != null && now.isBefore(snoozedUntil!);

  bool visible({required bool checkedIn, required bool onBreak, DateTime? now}) => showLeftSiteBanner(
      checkedIn: checkedIn, onBreak: onBreak, localGraceOver: graceOver, serverAlert: serverAlert, snoozed: snoozed(now ?? DateTime.now()));

  LeftSiteStatus copyWith({bool? graceOver, bool? serverAlert, double? distanceM, DateTime? snoozedUntil, bool clearSnooze = false}) =>
      LeftSiteStatus(
        graceOver: graceOver ?? this.graceOver,
        serverAlert: serverAlert ?? this.serverAlert,
        distanceM: distanceM ?? this.distanceM,
        snoozedUntil: clearSnooze ? null : (snoozedUntil ?? this.snoozedUntil),
      );

  @override
  bool operator ==(Object other) =>
      other is LeftSiteStatus &&
      other.graceOver == graceOver &&
      other.serverAlert == serverAlert &&
      other.distanceM?.round() == distanceM?.round() &&
      other.snoozedUntil == snoozedUntil;

  @override
  int get hashCode => Object.hash(graceOver, serverAlert, distanceM?.round(), snoozedUntil);
}

/// How an SOS left the phone.
enum SosOutcome { sent, queued }

/// Outcome of tapping Check in: on the server, or kept on the phone until there is signal.
class CheckInOutcome {
  final SvVisit? visit;
  final PendingCheckIn? queued;
  const CheckInOutcome({this.visit, this.queued});
}

class SupervisorTracker with WidgetsBindingObserver {
  SupervisorTracker._();
  static final SupervisorTracker instance = SupervisorTracker._();

  /// Pings keep going with the app in the background (Android always; iPhone only if
  /// kIosBackgroundLocation is ever switched back on).
  static bool get backgroundAllowed => !Platform.isIOS || kIosBackgroundLocation;

  static const String _breakKey = 'vf_supervision_break';
  static const String _notesKey = 'vf_supervision_notes';
  static const String _shiftLocalKey = 'vf_supervision_shift_local';
  static const String _remindedKey = 'vf_supervision_shift_reminded';

  final SupervisionApiResolver resolver = SupervisionApiResolver();
  final PingQueue queue = PingQueue();
  final CheckInStore checkins = CheckInStore();
  final LeftSiteDetector _leftSite = LeftSiteDetector();
  final HealthQueue healthQueue = HealthQueue();
  final SosStore sosStore = SosStore();
  final ShiftState _shiftState = ShiftState();
  final PlaceResolver _place = PlaceResolver();
  final PingGate _gate = PingGate();
  final TravelMeter _travel = TravelMeter();
  final GpsHealthState _health = GpsHealthState();

  SupervisionApi? get api => resolver.current;

  /// Latest /me from the server (null until loaded).
  final ValueNotifier<SvMe?> me = ValueNotifier(null);
  /// The open visit (null = off duty, or a check-in still waiting to be sent).
  final ValueNotifier<SvVisit?> visit = ValueNotifier(null);
  /// Latest GPS reading on this phone.
  final ValueNotifier<Position?> position = ValueNotifier(null);
  final ValueNotifier<LocationAccess> access = ValueNotifier(LocationAccess.notAsked);
  final ValueNotifier<bool> online = ValueNotifier(true);
  final ValueNotifier<DateTime?> lastPingAt = ValueNotifier(null);
  final ValueNotifier<SvBreak?> currentBreak = ValueNotifier(null);
  final ValueNotifier<LeftSiteStatus> leftSite = ValueNotifier(LeftSiteStatus.none);
  /// The server said the break is over (push) - until the break ends.
  final ValueNotifier<bool> breakOverAlert = ValueNotifier(false);
  final ValueNotifier<List<SvNote>> todayNotes = ValueNotifier(const []);
  /// The shift in progress (null = none).
  final ValueNotifier<SvShift?> shift = ValueNotifier(null);
  /// Property the phone is at during a shift (null = unknown location).
  final ValueNotifier<int?> placeId = ValueNotifier(null);
  /// Metres travelled since the shift started.
  final ValueNotifier<double> travelledM = ValueNotifier(0);
  /// Set when /me says the shift is over although this phone did not end it (head office / auto).
  final ValueNotifier<DateTime?> shiftEndedByServer = ValueNotifier(null);
  /// When the last SOS went to head office (this session).
  final ValueNotifier<DateTime?> sosSentAt = ValueNotifier(null);
  ValueNotifier<PendingSos?> get pendingSos => sosStore.pending;
  ValueNotifier<int> get pendingPings => queue.pending;
  ValueNotifier<PendingCheckIn?> get pendingCheckIn => checkins.pending;

  final StreamController<Position> _fixes = StreamController<Position>.broadcast();

  bool _running = false;
  bool _foreground = true;
  bool get isForeground => _foreground;
  _GpsMode _mode = _GpsMode.off;
  String? _trackingProperty;
  StreamSubscription<Position>? _positionSub;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  StreamSubscription<AppAlert>? _alertSub;
  Timer? _pingTimer;
  bool _ticking = false;
  bool _pingOnNextFix = false;
  DateTime? _serverAlertAt;
  Timer? _healthTimer;
  Timer? _reminderTimer;
  StreamSubscription<ServiceStatus>? _serviceSub;
  DateTime? _shiftStartedHere;

  int get _intervalSec => clampPingInterval(me.value?.settings.pingIntervalSec ?? 60);

  /// Checked in on the server, or waiting to send a check-in.
  bool get onDuty => visit.value != null || checkins.pending.value != null;

  /// A shift is on.
  bool get onShift => shift.value != null;

  /// Something is being recorded: a shift, a visit, or a check-in waiting to be sent.
  bool get recording => onDuty || onShift;

  int? get _dutyPropertyId => visit.value?.propertyId ?? checkins.pending.value?.propertyId;
  String? get _dutyPropertyName => visit.value?.propertyName ?? checkins.pending.value?.propertyName;

  /// Key of the Android notification: the property while checked in, '' for a plain shift.
  String? get _notificationKey => _dutyPropertyName ?? (onShift ? '' : null);

  Future<void> start() async {
    if (!_running) {
      _running = true;
      WidgetsBinding.instance.addObserver(this);
      await queue.load();
      await checkins.load();
      await healthQueue.load();
      await sosStore.load();
      await _loadNotes();
      _alertSub = NotificationService.instance.alerts.listen(_onAlert);
      _connectivitySub = Connectivity().onConnectivityChanged.listen((results) {
        online.value = results.any((r) => r != ConnectivityResult.none);
        if (online.value) unawaited(flushQueue());
      });
      try {
        final now = await Connectivity().checkConnectivity();
        online.value = now.any((r) => r != ConnectivityResult.none);
      } catch (_) {}
      _healthTimer = Timer.periodic(const Duration(seconds: 20), (_) => unawaited(_healthCheck()));
      try {
        _serviceSub = Geolocator.getServiceStatusStream().listen((_) => unawaited(_healthCheck()), onError: (Object _) {});
      } catch (_) {}
      // Supervisors get reminders by push - make sure this phone is registered (also without a
      // company; the login already does it, this covers a session restored from an older build).
      unawaited(NotificationService.instance.registerDevice());
    }
    await refresh();
  }

  /// Logout: stop everything and forget this user's state (queued points belong to their visit).
  Future<void> stop() async {
    if (!_running) return;
    _running = false;
    WidgetsBinding.instance.removeObserver(this);
    await _connectivitySub?.cancel();
    _connectivitySub = null;
    await _alertSub?.cancel();
    _alertSub = null;
    _healthTimer?.cancel();
    _healthTimer = null;
    _reminderTimer?.cancel();
    _reminderTimer = null;
    await _serviceSub?.cancel();
    _serviceSub = null;
    await _setMode(_GpsMode.off);
    resolver.reset();
    await queue.clear();
    await healthQueue.clear();
    await sosStore.clear();
    sosStore.lastRejection.value = null;
    _shiftState.clear();
    shift.value = null;
    shiftEndedByServer.value = null;
    sosSentAt.value = null;
    _resetShiftLocal();
    await discardKeptPhoto(checkins.pending.value?.selfiePath);
    await checkins.clear();
    checkins.lastRejection.value = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_breakKey);
    await prefs.remove(_notesKey);
    await prefs.remove(_shiftLocalKey);
    await prefs.remove(_remindedKey);
    me.value = null;
    visit.value = null;
    position.value = null;
    lastPingAt.value = null;
    currentBreak.value = null;
    breakOverAlert.value = false;
    todayNotes.value = const [];
    _resetLeftSite();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_running) return;
    switch (state) {
      case AppLifecycleState.resumed:
        _foreground = true;
        _pingOnNextFix = recording;
        refresh().catchError((Object e) => developer.log('Supervisor refresh on resume failed: $e'));
        break;
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        _foreground = false;
        unawaited(_applyMode());
        break;
      case AppLifecycleState.inactive:
        break; // permission dialogs, notification shade - not leaving the app
    }
  }

  /// Reloads /me (detecting the server flavour the first time), the location permission, and
  /// switches the GPS to the right mode. Throws when the server can not be reached.
  Future<void> refresh() async {
    access.value = await SupervisionLocation.check();
    final (api, probe) = await resolver.resolve();
    final m = probe ?? await api.me();
    me.value = m;
    final previous = visit.value;
    final waiting = checkins.pending.value;
    if (waiting != null && m.openVisit != null && m.openVisit!.propertyId == waiting.propertyId) {
      // The waiting check-in reached the server after all (answer lost on the way back).
      await checkins.clear();
      await discardKeptPhoto(waiting.selfiePath);
    }
    visit.value = m.openVisit;
    if (previous?.id != m.openVisit?.id) _resetLeftSite();
    await _syncShift(m);
    await _syncBreak(m);
    await _applyMode();
    _reportHealth(access.value == LocationAccess.granted);
    unawaited(flushQueue());
  }

  /// Explain-then-ask is done by the screen; this shows the system prompt.
  Future<LocationAccess> requestAccess() async {
    access.value = await SupervisionLocation.request();
    await _applyMode();
    return access.value;
  }

  /// Re-reads permission without prompting (back from Settings).
  Future<void> recheckAccess() async {
    access.value = await SupervisionLocation.check();
    await _applyMode();
  }

  // -------------------------------------------------------------------------------------------
  // GPS

  _GpsMode get _desiredMode {
    if (!_running || access.value != LocationAccess.granted) return _GpsMode.off;
    if (recording && (_foreground || backgroundAllowed)) return _GpsMode.tracking;
    return _foreground ? _GpsMode.idle : _GpsMode.off;
  }

  Future<void> _applyMode() => _setMode(_desiredMode);

  Future<void> _setMode(_GpsMode mode) async {
    final propertyName = _notificationKey;
    if (mode == _mode && (mode != _GpsMode.tracking || propertyName == _trackingProperty)) return;
    _pingTimer?.cancel();
    _pingTimer = null;
    await _positionSub?.cancel();
    _positionSub = null;
    // Entering tracking (app reopened while checked in, iPhone back on screen): report at once.
    if (mode == _GpsMode.tracking && _mode != _GpsMode.tracking) _pingOnNextFix = true;
    _mode = mode;
    _trackingProperty = mode == _GpsMode.tracking ? propertyName : null;
    if (mode == _GpsMode.off) return;

    try {
      _positionSub = Geolocator.getPositionStream(locationSettings: _settings(mode, propertyName ?? '')).listen(
        (p) {
          position.value = p;
          _fixes.add(p);
          _checkLeftSite(p);
          if (onShift) _updatePlace(p);
          if (_pingOnNextFix && _mode == _GpsMode.tracking) {
            _pingOnNextFix = false;
            unawaited(_tick(force: true));
          }
        },
        onError: (Object e) {
          developer.log('Supervisor position stream error: $e');
          unawaited(recheckAccess());
        },
      );
      if (mode == _GpsMode.tracking) {
        _pingTimer = Timer.periodic(Duration(seconds: _intervalSec), (_) => _tick());
      }
    } catch (e) {
      developer.log('Could not start supervisor GPS: $e');
      _mode = _GpsMode.off;
    }
  }

  LocationSettings _settings(_GpsMode mode, String propertyName) {
    if (Platform.isIOS) {
      final background = mode == _GpsMode.tracking && kIosBackgroundLocation;
      return AppleSettings(
        accuracy: LocationAccuracy.high,
        activityType: ActivityType.other,
        distanceFilter: 0,
        pauseLocationUpdatesAutomatically: false,
        allowBackgroundLocationUpdates: background, // false while kIosBackgroundLocation is false
        showBackgroundLocationIndicator: background,
      );
    }
    if (mode == _GpsMode.tracking) {
      return AndroidSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: 0,
        intervalDuration: const Duration(seconds: 10),
        foregroundNotificationConfig: ForegroundNotificationConfig(
          notificationTitle: propertyName.isEmpty
              ? trNow('ValetFusion - shift in progress')
              : trNow('ValetFusion - checked in at {property}', {'property': propertyName}),
          notificationText: propertyName.isEmpty
              ? trNow('Your shift is being recorded until you end it.')
              : trNow('Your visit is being recorded until you check out.'),
          notificationChannelName: trNow('Supervisor visit'),
          enableWakeLock: true,
          setOngoing: true,
        ),
      );
    }
    return AndroidSettings(accuracy: LocationAccuracy.high, distanceFilter: 0, intervalDuration: const Duration(seconds: 5));
  }

  /// A reading older than this is not "where I am now".
  Duration get staleAfter => Duration(seconds: (_intervalSec * 2).clamp(120, 1800));

  bool isFresh(Position? p, [Duration? maxAge]) =>
      p != null && DateTime.now().difference(p.timestamp) <= (maxAge ?? staleAfter);

  /// A fix taken now for check-in / check-out (accuracy <= 100 m, or the best within 15 s).
  Future<Position?> freshFix({void Function(Position p)? onProgress}) async {
    if (_mode == _GpsMode.off) {
      if (access.value != LocationAccess.granted) return null;
      await _setMode(_GpsMode.idle);
    }
    final current = position.value;
    if (current != null && isFresh(current, const Duration(seconds: 10)) && current.accuracy <= 100) {
      onProgress?.call(current);
      return current;
    }
    return loc.freshFix<Position>(
      source: _fixes.stream,
      accuracyOf: (p) => p.accuracy,
      isFresh: (p) => DateTime.now().difference(p.timestamp).inSeconds <= 30,
      onProgress: onProgress,
    );
  }

  // -------------------------------------------------------------------------------------------
  // Left the property

  void _resetLeftSite() {
    _leftSite.reset();
    _serverAlertAt = null;
    leftSite.value = LeftSiteStatus.none;
  }

  /// Foreground (and Android background) fixes while on duty. The banner is the screen's; in the
  /// background the server's push does the reminding.
  void _checkLeftSite(Position p) {
    final id = _dutyPropertyId;
    final property = id == null ? null : me.value?.property(id);
    if (property == null || !property.hasPosition) return;
    final d = distanceToProperty(property, p.latitude, p.longitude)!;
    final now = DateTime.now();
    _leftSite.add(distanceM: d, radiusM: property.radiusM, accuracyM: p.accuracy, at: now);
    var s = leftSite.value;
    // Seen back inside the radius after the server's reminder: it no longer applies.
    if (s.serverAlert && _serverAlertAt != null && now.isAfter(_serverAlertAt!) && isInsideRadius(d, property.radiusM)) {
      s = s.copyWith(serverAlert: false);
      _serverAlertAt = null;
    }
    if (!_leftSite.isOutside && !s.serverAlert) s = s.copyWith(clearSnooze: true);
    leftSite.value = s.copyWith(graceOver: _leftSite.graceOver(now, me.value?.settings.leftSiteGraceMin ?? 5), distanceM: d);
  }

  /// "Not now" on the banner: quiet for 10 minutes (it comes back if still outside).
  void snoozeLeftSite() => leftSite.value = leftSite.value.copyWith(snoozedUntil: DateTime.now().add(const Duration(minutes: 10)));

  void _onAlert(AppAlert a) {
    switch (supervisionPushKind(a.toData())) {
      case SvPushKind.leftSite:
        if (!onDuty) break;
        _serverAlertAt = DateTime.now();
        leftSite.value = leftSite.value.copyWith(serverAlert: true, clearSnooze: true);
        break;
      case SvPushKind.breakOver:
        if (currentBreak.value != null) breakOverAlert.value = true;
        break;
      case null:
        return;
    }
    refresh().catchError((Object e) => developer.log('Supervisor refresh after push failed: $e'));
  }

  // -------------------------------------------------------------------------------------------
  // Check-in / check-out

  /// Sends the check-in (with [selfiePath] when given). Without signal it is kept on the phone
  /// with a copy of the photo and sent when the network is back ([CheckInOutcome.queued]).
  Future<CheckInOutcome> checkIn(SvProperty property, Position fix, {String? selfiePath}) async {
    final api = this.api ?? (await resolver.resolve()).$1;
    final at = DateTime.now().toUtc();
    Future<CheckInOutcome> queueIt() async {
      final kept = selfiePath == null ? null : await keepPhoto(selfiePath);
      final p = PendingCheckIn(
          propertyId: property.id, propertyName: property.name, lat: fix.latitude, lng: fix.longitude, accuracyM: fix.accuracy, at: at, selfiePath: kept);
      await checkins.save(p);
      _resetLeftSite();
      await _applyMode();
      return CheckInOutcome(queued: p);
    }

    if (!online.value) return queueIt();
    try {
      final v = await api.checkIn(property.id,
          lat: fix.latitude, lng: fix.longitude, accuracyM: fix.accuracy, selfiePath: selfiePath, at: at);
      visit.value = v;
      lastPingAt.value = DateTime.now();
      _resetLeftSite();
      await _applyMode();
      return CheckInOutcome(visit: v);
    } catch (e) {
      if (isSupervisionNetworkError(e)) return queueIt();
      rethrow;
    }
  }

  /// Drops the check-in still waiting for signal (and the points recorded for it).
  Future<void> cancelPendingCheckIn() async {
    await discardKeptPhoto(checkins.pending.value?.selfiePath);
    await checkins.clear();
    await queue.clear();
    _resetLeftSite();
    await _applyMode();
  }

  Future<SvVisit> checkOut(Position? fix, {Map<String, bool>? checklist, String? notes}) async {
    final api = this.api ?? (await resolver.resolve()).$1;
    // Get the offline points in first so the visit's timeline is complete when it closes.
    await flushQueue();
    final v = await api.checkOut(
        lat: fix?.latitude, lng: fix?.longitude, accuracyM: fix?.accuracy, checklist: checklist, notes: notes);
    visit.value = null;
    _resetLeftSite();
    // Checking out ends a break too.
    await _setBreakLocal(null);
    await _applyMode();
    return v;
  }

  // -------------------------------------------------------------------------------------------
  // Break

  Future<void> _syncBreak(SvMe m) async {
    if (!m.onBreak) {
      if (currentBreak.value != null) await _setBreakLocal(null);
      return;
    }
    if (currentBreak.value != null && m.breakStartedAt == null) return;
    // The server's start time when it sends one, else the one kept on this phone, else now.
    final prefs = await SharedPreferences.getInstance();
    DateTime? kept;
    String? keptReason;
    final raw = prefs.getString(_breakKey);
    if (raw != null) {
      try {
        final j = jsonDecode(raw) as Map<String, dynamic>;
        kept = DateTime.tryParse('${j['startedAt']}')?.toLocal();
        keptReason = j['reason'] as String?;
      } catch (_) {}
    }
    await _setBreakLocal(SvBreak(startedAt: m.breakStartedAt ?? kept ?? DateTime.now(), reason: m.breakReason ?? keptReason));
  }

  Future<void> _setBreakLocal(SvBreak? b) async {
    currentBreak.value = b;
    if (b == null) breakOverAlert.value = false;
    final prefs = await SharedPreferences.getInstance();
    if (b == null) {
      await prefs.remove(_breakKey);
    } else {
      await prefs.setString(_breakKey, jsonEncode({'startedAt': b.startedAt.toUtc().toIso8601String(), 'reason': b.reason}));
    }
  }

  Future<void> startBreak(String? reason) async {
    final api = this.api ?? (await resolver.resolve()).$1;
    final r = await api.setBreak(start: true, reason: reason);
    final started = parseServerTime(r?['breakStartedAt']) ?? DateTime.now();
    await _setBreakLocal(SvBreak(startedAt: started, reason: reason));
    me.value = me.value?.copyWith(onBreak: true, breakStartedAt: started, breakReason: reason);
    leftSite.value = leftSite.value.copyWith(serverAlert: false);
  }

  Future<void> endBreak() async {
    final api = this.api ?? (await resolver.resolve()).$1;
    await api.setBreak(start: false);
    await _setBreakLocal(null);
    me.value = me.value?.copyWith(onBreak: false, clearBreak: true);
  }

  // -------------------------------------------------------------------------------------------
  // Profile photo

  Future<String?> uploadProfilePhoto(String path) async {
    final api = this.api ?? (await resolver.resolve()).$1;
    final url = await api.uploadProfilePhoto(path);
    final m = me.value;
    if (url != null) {
      forgetSupervisionPhoto(url);
      if (m != null) me.value = m.copyWith(person: m.person.copyWith(photoUrl: url));
    }
    return url;
  }

  // -------------------------------------------------------------------------------------------
  // Notes / incidents

  static String _day(DateTime d) => '${d.year}-${d.month}-${d.day}';

  Future<void> _loadNotes() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_notesKey);
    var list = <SvNote>[];
    if (raw != null) {
      try {
        final j = jsonDecode(raw) as Map<String, dynamic>;
        if (j['day'] == _day(DateTime.now())) {
          list = (j['notes'] as List).whereType<Map>().map((e) => SvNote.fromStored(e.cast<String, dynamic>())).toList();
        }
      } catch (_) {}
    }
    todayNotes.value = list;
  }

  Future<SvNote> addNote({required String type, required String text, List<String> photoPaths = const []}) async {
    final api = this.api ?? (await resolver.resolve()).$1;
    var note = await api.addNote(type: type, text: text, photoPaths: photoPaths);
    if (note.photoUrls.isEmpty && photoPaths.isNotEmpty) {
      // The server did not send the urls back: show the photos from the phone today.
      final kept = <String>[];
      for (final p in photoPaths) {
        kept.add(await keepPhoto(p));
      }
      note = SvNote(id: note.id, type: note.type, text: note.text, at: note.at, visitId: note.visitId, localPhotoPaths: kept);
    }
    final today = _day(DateTime.now());
    final list = [note, ...todayNotes.value.where((n) => _day(n.at) == today)];
    todayNotes.value = list;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_notesKey, jsonEncode({'day': today, 'notes': list.map((n) => n.toStored()).toList()}));
    return note;
  }

  // -------------------------------------------------------------------------------------------
  // Pings

  Future<void> _tick({bool force = false}) async {
    final api = this.api;
    if (_ticking || api == null || !recording) return;
    final fix = position.value;
    if (fix == null || !isFresh(fix)) return; // no GPS - the server shows the gap
    final now = DateTime.now();
    // Battery: a phone that sits still is heard from once per 3 intervals, not every interval.
    if (!force && !_gate.shouldSend(lat: fix.latitude, lng: fix.longitude, now: now, intervalSec: _intervalSec)) return;
    _ticking = true;
    try {
      _gate.sent(lat: fix.latitude, lng: fix.longitude, at: now);
      final point = PingPoint(lat: fix.latitude, lng: fix.longitude, accuracyM: fix.accuracy, at: now.toUtc(), gpsOn: true, shift: onShift);
      unawaited(_saveLocal());
      if (queue.pending.value > 0 || checkins.pending.value != null) {
        // Keep the order: this point goes behind the ones already waiting (and behind a check-in
        // that is still waiting to be sent).
        await queue.add(point);
        await flushQueue();
        return;
      }
      try {
        await api.ping(point);
        lastPingAt.value = DateTime.now();
      } on PingSendException catch (e) {
        if (e.kind == PingSendFailure.rejected) {
          // e.g. the visit / shift was closed on the portal - reload instead of reporting into nothing.
          developer.log('Supervisor ping refused: $e');
          await refresh();
        } else {
          await queue.add(point);
        }
      }
    } catch (e) {
      developer.log('Supervisor ping failed: $e');
    } finally {
      _ticking = false;
    }
  }

  /// Sends what waits on the phone: the check-in first, then the points recorded after it.
  Future<void> flushQueue() async {
    final api = this.api;
    if (api == null) return;
    await _flushSafety(api);
    if (checkins.pending.value != null) {
      final (result, v) = await checkins.flush(
        (p) => api.checkIn(p.propertyId, lat: p.lat, lng: p.lng, accuracyM: p.accuracyM, selfiePath: p.selfiePath, at: p.at),
        isNetwork: isSupervisionRetryable,
        onDone: (p) => discardKeptPhoto(p.selfiePath),
      );
      if (result == CheckInFlushResult.sent && v != null) {
        visit.value = v;
        lastPingAt.value = DateTime.now();
        await _applyMode();
      } else if (result == CheckInFlushResult.rejected) {
        await queue.clear(); // points of a visit that never started
        _resetLeftSite();
        await _applyMode();
      }
      if (checkins.pending.value != null) return; // still waiting: the points wait behind it
    }
    if (queue.pending.value == 0) return;
    final empty = await queue.flush(api.pings);
    if (empty) lastPingAt.value = DateTime.now();
  }

  // -------------------------------------------------------------------------------------------
  // Shift

  /// POST /me/shift/start with a fresh fix. Throws on a refusal / no signal (the screen words it).
  Future<SvShift> startShift(Position fix) async {
    final api = this.api ?? (await resolver.resolve()).$1;
    final s = await api.startShift(lat: fix.latitude, lng: fix.longitude, accuracyM: fix.accuracy);
    _shiftState.started(s);
    shift.value = s;
    shiftEndedByServer.value = null;
    _shiftStartedHere = DateTime.now();
    _resetShiftLocal();
    _travel.add(fix.latitude, fix.longitude, fix.accuracy);
    _updatePlace(fix);
    _health.reset();
    lastPingAt.value = DateTime.now();
    _gate.sent(lat: fix.latitude, lng: fix.longitude, at: DateTime.now());
    await _saveLocal();
    _scheduleReminder();
    await _applyMode();
    _reportHealth(access.value == LocationAccess.granted);
    return s;
  }

  /// POST /me/shift/end. The server also checks out an open visit; a check-in that never left
  /// the phone is dropped. Needs signal: the offline points go first, then the end.
  Future<void> endShift(Position? fix) async {
    final api = this.api ?? (await resolver.resolve()).$1;
    await flushQueue();
    await api.endShift(lat: fix?.latitude, lng: fix?.longitude, accuracyM: fix?.accuracy);
    _shiftState.endedHere();
    shift.value = null;
    visit.value = null;
    if (checkins.pending.value != null) await cancelPendingCheckIn();
    _resetLeftSite();
    await _setBreakLocal(null);
    _onShiftGone();
    await _applyMode();
  }

  void _onShiftGone() {
    _reminderTimer?.cancel();
    _reminderTimer = null;
    _resetShiftLocal();
    _health.reset();
    SharedPreferences.getInstance().then((p) => p.remove(_shiftLocalKey)).catchError((Object _) => false);
  }

  void _resetShiftLocal() {
    _place.reset();
    _travel.reset();
    _gate.reset();
    placeId.value = null;
    travelledM.value = 0;
  }

  /// Takes the shift from /me. A shift that was on and is gone was ended elsewhere (portal / auto).
  Future<void> _syncShift(SvMe m) async {
    var open = m.openShift;
    final local = shift.value;
    final justStarted = _shiftStartedHere != null && DateTime.now().difference(_shiftStartedHere!) < const Duration(seconds: 30);
    // A /me asked just before Start shift answered must not undo it.
    if (open == null && local != null && justStarted) open = local;
    final change = _shiftState.fromServer(open);
    shift.value = open;
    if (change.endedBy == ShiftEnd.server) {
      shiftEndedByServer.value = DateTime.now();
      _onShiftGone();
    } else if (open != null) {
      if (change.started) await _restoreLocal(open.id);
      if (_reminderTimer == null) _scheduleReminder();
    }
  }

  void _updatePlace(Position p) {
    final props = me.value?.properties ?? const <SvProperty>[];
    placeId.value = _place.update(props, lat: p.latitude, lng: p.longitude, accuracyM: p.accuracy);
    _travel.add(p.latitude, p.longitude, p.accuracy);
    travelledM.value = _travel.totalM;
  }

  /// Distance travelled survives the app being closed during the shift.
  Future<void> _saveLocal() async {
    final s = shift.value;
    if (s == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_shiftLocalKey, jsonEncode({'id': s.id, 'travelledM': _travel.totalM}));
    } catch (_) {}
  }

  Future<void> _restoreLocal(int shiftId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_shiftLocalKey);
      if (raw == null) return;
      final j = jsonDecode(raw) as Map<String, dynamic>;
      if (j['id'] == shiftId) {
        _travel.totalM = (j['travelledM'] as num?)?.toDouble() ?? 0;
        travelledM.value = _travel.totalM;
      }
    } catch (_) {}
  }

  // -------------------------------------------------------------------------------------------
  // Shift reminder (Android, local, at 80% of the maximum shift length)

  void _scheduleReminder() {
    _reminderTimer?.cancel();
    _reminderTimer = null;
    final s = shift.value;
    if (s == null || !Platform.isAndroid) return;
    final delay = reminderDelay(s.startedAt, me.value?.settings.maxShiftHours ?? 12, DateTime.now());
    _reminderTimer = Timer(delay, () => unawaited(_fireReminder(s)));
  }

  Future<void> _fireReminder(SvShift s) async {
    if (shift.value?.id != s.id) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getInt(_remindedKey) == s.id) return; // once per shift
      await prefs.setInt(_remindedKey, s.id);
    } catch (_) {}
    await NotificationService.instance.show(AppAlert(
      type: 'SUPERVISION_SHIFT_REMINDER',
      title: trNow('Shift reminder'),
      body: trNow('Your shift has been on for {h} hours - end it if you are done.', {'h': reminderHours(s.startedAt, DateTime.now())}),
    ));
  }

  // -------------------------------------------------------------------------------------------
  // Location switched off / on

  /// Re-reads the permission / location switch (also on a timer: Android gives no event for a
  /// permission revoked in Settings), restarts the GPS when it changed and reports it.
  Future<void> _healthCheck() async {
    if (!_running) return;
    final a = await SupervisionLocation.check();
    if (a != access.value) {
      access.value = a;
      await _applyMode();
    }
    _reportHealth(a == LocationAccess.granted);
  }

  void _reportHealth(bool on) {
    if (!recording) {
      _health.reset();
      return;
    }
    final changed = _health.update(on);
    if (changed == null) return;
    final reason = changed
        ? 'LOCATION_BACK_ON'
        : (access.value == LocationAccess.serviceOff ? 'LOCATION_SERVICE_OFF' : 'LOCATION_PERMISSION_OFF');
    unawaited(healthQueue.add(HealthReport(gpsOn: changed, reason: reason, at: DateTime.now().toUtc())).then((_) => flushQueue()));
  }

  Future<void> _flushSafety(SupervisionApi api) async {
    if (healthQueue.pending.value > 0 && !api.isLegacy) {
      await healthQueue.flush((r) async {
        try {
          await api.health(gpsOn: r.gpsOn, reason: r.reason);
          return SendVerdict.delivered;
        } catch (e) {
          return isSupervisionRetryable(e) ? SendVerdict.keep : SendVerdict.drop;
        }
      });
    }
    if (sosStore.pending.value != null) {
      await sosStore.flush((p) async {
        try {
          await api.sos(lat: p.lat, lng: p.lng, accuracyM: p.accuracyM, note: p.note);
          sosSentAt.value = DateTime.now();
          return SendVerdict.delivered;
        } catch (e) {
          if (isSupervisionRetryable(e)) return SendVerdict.keep;
          rethrow;
        }
      });
    }
  }

  // -------------------------------------------------------------------------------------------
  // SOS

  /// Sends an SOS with the best position known (a reading under 2 minutes old, else a fresh one).
  /// Without signal it is kept on the phone and retried ([SosOutcome.queued]).
  Future<SosOutcome> sendSos({String? note}) async {
    final api = this.api ?? (await resolver.resolve()).$1;
    var fix = position.value;
    if (fix == null || DateTime.now().difference(fix.timestamp) > const Duration(minutes: 2)) {
      fix = await freshFix() ?? fix;
    }
    if (fix == null) {
      throw ValetApiException(trNow('Your position is not known yet. Move outside or near a window and try again - or call your manager.'));
    }
    final sos = PendingSos(lat: fix.latitude, lng: fix.longitude, accuracyM: fix.accuracy, note: note, at: DateTime.now().toUtc());
    try {
      await api.sos(lat: sos.lat, lng: sos.lng, accuracyM: sos.accuracyM, note: sos.note);
      sosSentAt.value = DateTime.now();
      return SosOutcome.sent;
    } catch (e) {
      if (!isSupervisionRetryable(e)) rethrow;
      await sosStore.save(sos);
      return SosOutcome.queued;
    }
  }

}
