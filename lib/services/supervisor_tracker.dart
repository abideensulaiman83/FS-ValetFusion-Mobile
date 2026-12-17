// lib/services/supervisor_tracker.dart
//
// Owns the supervisor's GPS from the moment the supervisor screen opens until logout:
//
//  * Off duty, app on screen ("idle"): a plain position stream so the property list can be sorted
//    by distance and the check-in button knows whether we are inside the radius. Nothing is sent
//    to the server. Stopped as soon as the app leaves the screen.
//  * Checked in ("tracking"): every pingIntervalSec (server setting) the latest fix is sent with
//    POST /me/ping.
//      - Android: the stream runs as a foreground service with a persistent notification
//        "ValetFusion - checked in at <property>", so pings continue with the screen off or the
//        app in the background, until check-out.
//      - iPhone: background location is OFF (kIosBackgroundLocation, App Store 2.5.4), so the
//        stream and the timer stop when the app leaves the screen and resume - with an immediate
//        ping - when it comes back. The screen tells the supervisor to keep the app open.
//  * No signal: points go to PingQueue (kept on the phone) and are replayed with POST /me/pings
//    when the connection is back (connectivity change, next tick, pull to refresh).
//
// One GPS stream at a time (Android geolocator allows only one per app); check-in/out fixes
// ([freshFix]) listen to the same stream.
import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io' show Platform;
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:geolocator/geolocator.dart';
import '../config/ios_background_location.dart';
import '../l10n/app_strings.dart';
import 'supervision_api.dart';
import 'supervision_location.dart' as loc;
import 'supervision_location.dart' show LocationAccess, SupervisionLocation;
import 'supervision_models.dart';
import 'supervision_ping_queue.dart';

enum _GpsMode { off, idle, tracking }

class SupervisorTracker with WidgetsBindingObserver {
  SupervisorTracker._();
  static final SupervisorTracker instance = SupervisorTracker._();

  /// Pings keep going with the app in the background (Android always; iPhone only if
  /// kIosBackgroundLocation is ever switched back on).
  static bool get backgroundAllowed => !Platform.isIOS || kIosBackgroundLocation;

  final SupervisionApiResolver resolver = SupervisionApiResolver();
  final PingQueue queue = PingQueue();

  SupervisionApi? get api => resolver.current;

  /// Latest /me from the server (null until loaded).
  final ValueNotifier<SvMe?> me = ValueNotifier(null);
  /// The open visit (null = off duty).
  final ValueNotifier<SvVisit?> visit = ValueNotifier(null);
  /// Latest GPS reading on this phone.
  final ValueNotifier<Position?> position = ValueNotifier(null);
  final ValueNotifier<LocationAccess> access = ValueNotifier(LocationAccess.notAsked);
  final ValueNotifier<bool> online = ValueNotifier(true);
  final ValueNotifier<DateTime?> lastPingAt = ValueNotifier(null);
  ValueNotifier<int> get pendingPings => queue.pending;

  final StreamController<Position> _fixes = StreamController<Position>.broadcast();

  bool _running = false;
  bool _foreground = true;
  _GpsMode _mode = _GpsMode.off;
  String? _trackingProperty;
  StreamSubscription<Position>? _positionSub;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  Timer? _pingTimer;
  bool _ticking = false;
  bool _pingOnNextFix = false;

  int get _intervalSec => (me.value?.settings.pingIntervalSec ?? 60).clamp(15, 900);

  Future<void> start() async {
    if (!_running) {
      _running = true;
      WidgetsBinding.instance.addObserver(this);
      await queue.load();
      _connectivitySub = Connectivity().onConnectivityChanged.listen((results) {
        online.value = results.any((r) => r != ConnectivityResult.none);
        if (online.value) unawaited(flushQueue());
      });
      try {
        final now = await Connectivity().checkConnectivity();
        online.value = now.any((r) => r != ConnectivityResult.none);
      } catch (_) {}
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
    await _setMode(_GpsMode.off);
    resolver.reset();
    await queue.clear();
    me.value = null;
    visit.value = null;
    position.value = null;
    lastPingAt.value = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_running) return;
    switch (state) {
      case AppLifecycleState.resumed:
        _foreground = true;
        _pingOnNextFix = visit.value != null;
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
    visit.value = m.openVisit;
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
    if (visit.value != null && (_foreground || backgroundAllowed)) return _GpsMode.tracking;
    return _foreground ? _GpsMode.idle : _GpsMode.off;
  }

  Future<void> _applyMode() => _setMode(_desiredMode);

  Future<void> _setMode(_GpsMode mode) async {
    final propertyName = visit.value?.propertyName;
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
  // Check-in / check-out

  Future<SvVisit> checkIn(SvProperty property, Position fix) async {
    final api = this.api ?? (await resolver.resolve()).$1;
    final v = await api.checkIn(property.id, lat: fix.latitude, lng: fix.longitude, accuracyM: fix.accuracy);
    visit.value = v;
    lastPingAt.value = DateTime.now();
    await _applyMode();
    return v;
  }

  Future<SvVisit> checkOut(Position? fix, {Map<String, bool>? checklist, String? notes}) async {
    final api = this.api ?? (await resolver.resolve()).$1;
    // Get the offline points in first so the visit's timeline is complete when it closes.
    await flushQueue();
    final v = await api.checkOut(
        lat: fix?.latitude, lng: fix?.longitude, accuracyM: fix?.accuracy, checklist: checklist, notes: notes);
    visit.value = null;
    await _applyMode();
    return v;
  }

  // -------------------------------------------------------------------------------------------
  // Pings

  Future<void> _tick() async {
    final api = this.api;
    if (_ticking || api == null || visit.value == null) return;
    final fix = position.value;
    if (fix == null || !isFresh(fix)) return; // no GPS - the server shows the gap
    _ticking = true;
    try {
      final point = PingPoint(lat: fix.latitude, lng: fix.longitude, accuracyM: fix.accuracy, at: DateTime.now().toUtc());
      if (queue.pending.value > 0) {
        // Keep the order: this point goes behind the ones already waiting.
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

  Future<void> flushQueue() async {
    final api = this.api;
    if (api == null || queue.pending.value == 0) return;
    final empty = await queue.flush(api.pings);
    if (empty) lastPingAt.value = DateTime.now();
  }
}
