// lib/services/supervision_shift.dart
//
// Decisions behind shift mode, kept free of Flutter and plugins so they can be unit-tested:
//  * [ShiftState]     - none / on shift, who ended it (this phone or the server), what ending does
//                       to an open visit;
//  * [PlaceResolver]  - "At <property>" / "Unknown location" from the assigned properties, with the
//                       same hysteresis as the server's left-site rule;
//  * [PingGate]       - battery friendly reporting: skip a ping when the phone has not moved and the
//                       last one is recent, but never stay silent for more than 3 intervals;
//  * [TravelMeter]    - distance travelled, ignoring GPS jitter;
//  * [GpsHealthState] - location switched off / on, reported once per change;
//  * sosHold*         - press-and-hold 2 s before the SOS confirmation opens;
//  * shift reminder timing and the History day totals.
import 'dart:math' as math;
import 'supervision_logic.dart';
import 'supervision_models.dart';

// ---------------------------------------------------------------------------------------------
// Shift state

enum ShiftEnd { thisPhone, server }

/// What happened to the shift on the last change, for the screen to explain.
class ShiftChange {
  final bool started;
  final ShiftEnd? endedBy;
  const ShiftChange({this.started = false, this.endedBy});
  static const none = ShiftChange();
}

class ShiftState {
  SvShift? _shift;
  SvShift? get shift => _shift;
  bool get active => _shift != null;

  /// POST /me/shift/start answered.
  ShiftChange started(SvShift s) {
    _shift = s;
    return const ShiftChange(started: true);
  }

  /// POST /me/shift/end answered (the server also checks out an open visit - the caller clears it).
  ShiftChange endedHere() {
    if (_shift == null) return ShiftChange.none;
    _shift = null;
    return const ShiftChange(endedBy: ShiftEnd.thisPhone);
  }

  /// GET /me: a shift that was on and is gone was ended by head office or automatically.
  ShiftChange fromServer(SvShift? open) {
    final before = _shift;
    _shift = open;
    if (before != null && open == null) return const ShiftChange(endedBy: ShiftEnd.server);
    if (before == null && open != null) return const ShiftChange(started: true); // started on another screen / restored
    return ShiftChange.none;
  }

  void clear() => _shift = null;
}

/// Ending a shift also checks the supervisor out of an open visit (or drops a check-in that is
/// still waiting for signal): the confirmation names it. null = nothing else to warn about.
String? visitEndedByShiftEnd({SvVisit? openVisit, String? waitingPropertyName}) =>
    openVisit?.propertyName ?? waitingPropertyName;

// ---------------------------------------------------------------------------------------------
// Where am I (live line)

/// Property the phone is at, or null = "Unknown location".
///
/// Entering: inside a property's radius. Leaving: only when the server's own rule says outside -
/// beyond radius + max(accuracy, 25 m) for 2 points in a row - so one stray fix near the fence does
/// not flip the line. A point clearly inside another property's radius (and not inside the current
/// one) moves to that property at once.
class PlaceResolver {
  PlaceResolver({this.requiredPoints = 2}) : _detector = LeftSiteDetector(requiredPoints: requiredPoints);
  final int requiredPoints;
  LeftSiteDetector _detector;

  int? _currentId;
  int? get currentId => _currentId;

  void reset() {
    _currentId = null;
    _detector = LeftSiteDetector(requiredPoints: requiredPoints);
  }

  /// Feeds one fix; returns the property id (null = unknown location).
  int? update(List<SvProperty> properties, {required double lat, required double lng, double? accuracyM, DateTime? at}) {
    final when = at ?? DateTime.now();
    SvProperty? byId(int? id) {
      if (id == null) return null;
      for (final p in properties) {
        if (p.id == id) return p;
      }
      return null;
    }

    final current = byId(_currentId);
    if (current != null && current.hasPosition) {
      final d = distanceToProperty(current, lat, lng)!;
      _detector.add(distanceM: d, radiusM: current.radiusM, accuracyM: accuracyM, at: when);
      final insideCurrent = isInsideRadius(d, current.radiusM);
      final other = insideCurrent ? null : _nearestInside(properties, lat, lng, except: current.id);
      if (other == null && !_detector.isOutside) return _currentId; // still there
      // Left (or clearly somewhere else): fall through to pick the new place.
    }
    final next = _nearestInside(properties, lat, lng);
    if (next?.id != _currentId) _detector = LeftSiteDetector(requiredPoints: requiredPoints);
    _currentId = next?.id;
    return _currentId;
  }

  static SvProperty? _nearestInside(List<SvProperty> properties, double lat, double lng, {int? except}) {
    SvProperty? best;
    double? bestD;
    for (final p in properties) {
      if (p.id == except) continue;
      final d = distanceToProperty(p, lat, lng);
      if (!isInsideRadius(d, p.radiusM)) continue;
      if (bestD == null || d! < bestD) {
        best = p;
        bestD = d;
      }
    }
    return best;
  }
}

// ---------------------------------------------------------------------------------------------
// Reporting interval

/// Distance under which the phone counts as "not moved".
const double kStillDistanceM = 25;
/// A ping is sent at least this many intervals apart, moved or not.
const int kHeartbeatIntervals = 3;
/// The server accepts 30 s to 15 min.
const int kMinPingIntervalSec = 30;
const int kMaxPingIntervalSec = 900;

int clampPingInterval(int sec) => sec.clamp(kMinPingIntervalSec, kMaxPingIntervalSec);

class PingGate {
  PingGate();
  double? _lat;
  double? _lng;
  DateTime? _at;

  DateTime? get lastSentAt => _at;

  void reset() {
    _lat = null;
    _lng = null;
    _at = null;
  }

  /// Whether the tick at [now] should send. Moved more than 25 m since the last sent point,
  /// nothing sent yet, or the last one is [kHeartbeatIntervals] intervals old (heartbeat).
  bool shouldSend({required double lat, required double lng, required DateTime now, required int intervalSec}) {
    if (_lat == null || _lng == null || _at == null) return true;
    if (now.difference(_at!) >= Duration(seconds: intervalSec * kHeartbeatIntervals)) return true;
    return distanceMeters(_lat!, _lng!, lat, lng) > kStillDistanceM;
  }

  /// Call when a point was sent (or queued).
  void sent({required double lat, required double lng, required DateTime at}) {
    _lat = lat;
    _lng = lng;
    _at = at;
  }
}

// ---------------------------------------------------------------------------------------------
// Distance travelled

class TravelMeter {
  TravelMeter({this.totalM = 0});
  double totalM;
  double? _lat;
  double? _lng;

  /// Poor fixes and steps inside the GPS noise do not count (a phone on a desk "walks" a few
  /// metres a minute otherwise).
  void add(double lat, double lng, double? accuracyM) {
    if (accuracyM != null && accuracyM > 100) return;
    if (_lat == null || _lng == null) {
      _lat = lat;
      _lng = lng;
      return;
    }
    final d = distanceMeters(_lat!, _lng!, lat, lng);
    final noise = math.max(10.0, math.min(accuracyM ?? 0, 50.0));
    if (d < noise) return;
    totalM += d;
    _lat = lat;
    _lng = lng;
  }

  void reset() {
    totalM = 0;
    _lat = null;
    _lng = null;
  }
}

// ---------------------------------------------------------------------------------------------
// GPS off / on

class GpsHealthState {
  bool? _reported;

  /// The state the server was last told (null = nothing yet; it assumes on).
  bool? get reported => _reported;

  void reset() => _reported = null;

  /// Returns the value to report when it changed, else null. The first reading only reports when
  /// location is already off.
  bool? update(bool gpsOn) {
    final before = _reported ?? true;
    if (gpsOn == before) {
      _reported ??= gpsOn;
      return null;
    }
    _reported = gpsOn;
    return gpsOn;
  }
}

// ---------------------------------------------------------------------------------------------
// SOS

/// How long the button has to be held.
const Duration kSosHold = Duration(seconds: 2);

/// 0..1 for the ring around the button while the finger is down for [elapsed].
double sosHoldProgress(Duration elapsed, [Duration hold = kSosHold]) =>
    (elapsed.inMilliseconds / hold.inMilliseconds).clamp(0.0, 1.0);

/// Held long enough - only then does the confirmation sheet open. A shorter press, or a finger
/// that slides off, does nothing.
bool sosHoldReached(Duration elapsed, [Duration hold = kSosHold]) => elapsed >= hold;

/// The SOS button is shown on a shift or a visit, unless the server turned it off.
bool sosAvailable({required bool onShift, required bool onVisit, required bool sosEnabled, required bool legacy}) =>
    !legacy && sosEnabled && (onShift || onVisit);

// ---------------------------------------------------------------------------------------------
// Shift reminder

/// When to remind: at 80% of the maximum shift length.
Duration reminderOffset(int maxShiftHours) => Duration(minutes: (maxShiftHours * 60 * 0.8).round());

/// Time left until the reminder (zero = due now).
Duration reminderDelay(DateTime startedAt, int maxShiftHours, DateTime now) {
  final left = startedAt.add(reminderOffset(maxShiftHours)).difference(now);
  return left.isNegative ? Duration.zero : left;
}

/// "10" / "9.6" - hours the shift has been on, for the reminder text.
String reminderHours(DateTime startedAt, DateTime now) {
  final h = now.difference(startedAt).inMinutes / 60;
  return h == h.roundToDouble() ? '${h.round()}' : h.toStringAsFixed(1);
}

// ---------------------------------------------------------------------------------------------
// History: shift hours per day

class ShiftDay {
  final DateTime day;
  final List<SvShift> shifts;
  const ShiftDay(this.day, this.shifts);

  int minutes([DateTime? now]) => shifts.fold(0, (s, x) => s + x.durationMinutes(now));

  /// Places in order of time (empty when the server sent no timeline).
  List<SvShiftPlace> get places {
    final all = shifts.expand((s) => s.places).toList()..sort((a, b) => a.from.compareTo(b.from));
    return all;
  }

  /// Km travelled that day; null when no shift of the day carries a distance.
  double? get distanceKm {
    final known = shifts.where((s) => s.distanceKm != null);
    return known.isEmpty ? null : known.fold<double>(0, (s, x) => s + x.distanceKm!);
  }

  /// Minutes at properties: the server's figure per shift, else summed from its timeline.
  int minutesAtProperties([DateTime? now]) => shifts.fold(
      0, (s, x) => s + (x.minutesAtProperties ?? x.places.where((p) => p.atProperty).fold<int>(0, (a, p) => a + p.durationMinutes(now))));

  /// Minutes at an unknown location (server's figure per shift, else its "Unknown location" segments).
  int minutesUnknown([DateTime? now]) => shifts.fold(
      0, (s, x) => s + (x.minutesUnknown ?? x.places.where((p) => p.unknown).fold<int>(0, (a, p) => a + p.durationMinutes(now))));

  /// Minutes with no position reported (the "No signal" segments).
  int minutesNoSignal([DateTime? now]) =>
      places.where((p) => p.noSignal).fold(0, (s, p) => s + p.durationMinutes(now));

  /// Whether there is anything beyond the hours to show (totals or a timeline).
  bool get hasBreakdown =>
      places.isNotEmpty || shifts.any((s) => s.minutesAtProperties != null || s.minutesUnknown != null);
}

/// Shifts by the local day they started, keyed by midnight.
Map<DateTime, ShiftDay> shiftsByDay(List<SvShift> shifts) {
  final map = <DateTime, List<SvShift>>{};
  for (final s in shifts) {
    final d = DateTime(s.startedAt.year, s.startedAt.month, s.startedAt.day);
    map.putIfAbsent(d, () => []).add(s);
  }
  return {for (final e in map.entries) e.key: ShiftDay(e.key, e.value..sort((a, b) => a.startedAt.compareTo(b.startedAt)))};
}
