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

  final SupervisionApiResolver resolver = SupervisionApiResolver();
  final PingQueue queue = PingQueue();
  final CheckInStore checkins = CheckInStore();
  final LeftSiteDetector _leftSite = LeftSiteDetector();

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

  int get _intervalSec => (me.value?.settings.pingIntervalSec ?? 60).clamp(15, 900);

  /// Checked in on the server, or waiting to send a check-in.
  bool get onDuty => visit.value != null || checkins.pending.value != null;

  int? get _dutyPropertyId => visit.value?.propertyId ?? checkins.pending.value?.propertyId;
  String? get _dutyPropertyName => visit.value?.propertyName ?? checkins.pending.value?.propertyName;

  Future<void> start() async {
    if (!_running) {
      _running = true;
      WidgetsBinding.instance.addObserver(this);
      await queue.load();
      await checkins.load();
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
    await _setMode(_GpsMode.off);
    resolver.reset();
    await queue.clear();
    await discardKeptPhoto(checkins.pending.value?.selfiePath);
    await checkins.clear();
    checkins.lastRejection.value = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_breakKey);
    await prefs.remove(_notesKey);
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
        _pingOnNextFix = onDuty;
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
    await _syncBreak(m);
    await _applyMode();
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
    if (onDuty && (_foreground || backgroundAllowed)) return _GpsMode.tracking;
    return _foreground ? _GpsMode.idle : _GpsMode.off;
  }

  Future<void> _applyMode() => _setMode(_desiredMode);

  Future<void> _setMode(_GpsMode mode) async {
    final propertyName = _dutyPropertyName;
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
          if (_pingOnNextFix && _mode == _GpsMode.tracking) {
            _pingOnNextFix = false;
            unawaited(_tick());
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
          notificationTitle: trNow('ValetFusion - checked in at {property}', {'property': propertyName}),
          notificationText: trNow('Your visit is being recorded until you check out.'),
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

  Future<void> _tick() async {
    final api = this.api;
    if (_ticking || api == null || !onDuty) return;
    final fix = position.value;
    if (fix == null || !isFresh(fix)) return; // no GPS - the server shows the gap
    _ticking = true;
    try {
      final point = PingPoint(lat: fix.latitude, lng: fix.longitude, accuracyM: fix.accuracy, at: DateTime.now().toUtc());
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
          // e.g. the visit was closed on the portal - reload instead of reporting into nothing.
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
}
