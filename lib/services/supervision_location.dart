// lib/services/supervision_location.dart
//
// Location access and GPS fixes for the supervisor screens.
//  * [LocationAccess] - where we stand with permission / the phone's location switch, so the
//    screen can explain why it needs location before the system prompt, and offer "Open
//    settings" once it was refused for good.
//  * [freshFix] - check-in / check-out need a fix taken now: it listens to the GPS until a
//    reading is within 100 m (or 15 s pass) and returns the most accurate one seen.
// The GPS stream itself is owned by SupervisorTracker.
import 'dart:async';
import 'dart:developer' as developer;
import 'package:geolocator/geolocator.dart';

enum LocationAccess { granted, notAsked, denied, deniedForever, serviceOff }

class SupervisionLocation {
  SupervisionLocation._();

  /// Current state, without prompting.
  static Future<LocationAccess> check() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) return LocationAccess.serviceOff;
      final p = await Geolocator.checkPermission();
      return _map(p, asked: false);
    } catch (e) {
      developer.log('Location check failed: $e');
      return LocationAccess.denied;
    }
  }

  /// Shows the system prompt (only call after explaining why).
  static Future<LocationAccess> request() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) return LocationAccess.serviceOff;
      final p = await Geolocator.requestPermission();
      return _map(p, asked: true);
    } catch (e) {
      developer.log('Location request failed: $e');
      return LocationAccess.denied;
    }
  }

  static LocationAccess _map(LocationPermission p, {required bool asked}) {
    switch (p) {
      case LocationPermission.always:
      case LocationPermission.whileInUse:
        return LocationAccess.granted;
      case LocationPermission.deniedForever:
        return LocationAccess.deniedForever;
      case LocationPermission.denied:
      case LocationPermission.unableToDetermine:
        // Android reports "denied" both before the first prompt and after a refusal; either way
        // the next step is the explanation + prompt.
        return asked ? LocationAccess.denied : LocationAccess.notAsked;
    }
  }

  static Future<void> openAppSettings() => Geolocator.openAppSettings();
  static Future<void> openLocationSettings() => Geolocator.openLocationSettings();
}

/// Keeps the most accurate reading and says when it is good enough. Pure, for tests.
class FixPicker<T> {
  FixPicker({this.targetAccuracyM = 100, required this.accuracyOf});
  final double targetAccuracyM;
  final double Function(T) accuracyOf;
  T? best;

  /// Offers a reading; returns true once the best one is within the target.
  bool offer(T fix) {
    if (best == null || accuracyOf(fix) < accuracyOf(best as T)) best = fix;
    return isGoodEnough;
  }

  bool get isGoodEnough => best != null && accuracyOf(best as T) <= targetAccuracyM;
}

/// A fix taken now from [source] (the tracker's live GPS stream - Android allows only one
/// stream per app): returns as soon as a reading is within [targetAccuracyM], otherwise the best
/// seen within [maxWait] (null when the GPS gave nothing). [onProgress] gets every reading so the
/// screen can show "±35 m". [isFresh] drops cached readings from before we asked.
Future<T?> freshFix<T>({
  required Stream<T> source,
  required double Function(T) accuracyOf,
  bool Function(T)? isFresh,
  double targetAccuracyM = 100,
  Duration maxWait = const Duration(seconds: 15),
  void Function(T p)? onProgress,
}) async {
  final picker = FixPicker<T>(targetAccuracyM: targetAccuracyM, accuracyOf: accuracyOf);
  final done = Completer<T?>();
  StreamSubscription<T>? sub;
  Timer? timer;

  void finish() {
    if (!done.isCompleted) done.complete(picker.best);
  }

  try {
    sub = source.listen((p) {
      if (isFresh != null && !isFresh(p)) return;
      onProgress?.call(p);
      if (picker.offer(p)) finish();
    }, onError: (Object e) {
      developer.log('Fresh fix stream error: $e');
    });
    timer = Timer(maxWait, finish);
    return await done.future;
  } finally {
    timer?.cancel();
    await sub?.cancel();
  }
}
