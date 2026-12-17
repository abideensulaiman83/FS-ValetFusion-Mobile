// lib/services/supervision_logic.dart
//
// Decisions behind the supervisor screens, kept free of Flutter and plugins so they can be
// unit-tested: check-in photo (selfie) rules, the break clock, the "you left the property" trigger
// (same rule as the server), property search / area filter / sort for long lists, the "you're at
// <property> - check in?" suggestion, the month totals on History, push payload routing, photo
// urls and the map / phone / WhatsApp links.
import 'dart:math' as math;
import 'supervision_models.dart';

// ---------------------------------------------------------------------------------------------
// Check-in photo

/// required: no check-in without a photo (settings.requireSelfie); optional: "Add photo" offered;
/// off: the old server, which takes no photo.
enum SelfieMode { required, optional, off }

SelfieMode selfieModeFor(SvSettings settings, {required bool legacy}) =>
    legacy ? SelfieMode.off : (settings.requireSelfie ? SelfieMode.required : SelfieMode.optional);

/// The camera has to open before the check-in can be sent.
bool selfieNeeded(SelfieMode mode, {required bool hasPhoto}) => mode == SelfieMode.required && !hasPhoto;

/// The check-in may be sent with what we have (a required photo was taken).
bool canSendCheckIn(SelfieMode mode, {required bool hasPhoto}) => mode != SelfieMode.required || hasPhoto;

/// The photo that goes with the check-in (none to the old server).
String? selfieToSend(SelfieMode mode, String? path) => mode == SelfieMode.off ? null : path;

/// Size that fits [maxSide] keeping the aspect ratio (never enlarges).
({int width, int height}) fitWithin(int width, int height, int maxSide) {
  final longest = math.max(width, height);
  if (longest <= maxSide || longest == 0) return (width: width, height: height);
  final f = maxSide / longest;
  return (width: math.max(1, (width * f).round()), height: math.max(1, (height * f).round()));
}

/// Largest centred square inside width x height: (left, top, side).
({int left, int top, int side}) centerSquare(int width, int height) {
  final side = math.min(width, height);
  return (left: (width - side) ~/ 2, top: (height - side) ~/ 2, side: side);
}

// ---------------------------------------------------------------------------------------------
// Break

enum BreakPhase { running, nearEnd, over }

/// Reasons offered as chips; the English label is what the server stores.
const List<String> kBreakReasons = ['Prayer', 'Meal', 'Rest', 'Other'];

class BreakClock {
  final DateTime startedAt;
  /// 0 or less = no limit.
  final int maxMin;
  const BreakClock({required this.startedAt, required this.maxMin});

  bool get hasLimit => maxMin > 0;

  /// The warning comes this many minutes before the limit (a fifth of it, 1 to 5 minutes).
  int get warnBeforeMin => hasLimit ? (maxMin ~/ 5).clamp(1, 5) : 0;

  Duration elapsed(DateTime now) {
    final d = now.difference(startedAt);
    return d.isNegative ? Duration.zero : d;
  }

  /// Time left before the limit; negative once over.
  Duration remaining(DateTime now) => Duration(minutes: maxMin) - elapsed(now);

  BreakPhase phase(DateTime now) {
    if (!hasLimit) return BreakPhase.running;
    final r = remaining(now);
    if (r <= Duration.zero) return BreakPhase.over;
    if (r <= Duration(minutes: warnBeforeMin)) return BreakPhase.nearEnd;
    return BreakPhase.running;
  }

  /// 0..1 of the allowed time used (0 without a limit).
  double progress(DateTime now) =>
      hasLimit ? (elapsed(now).inMilliseconds / Duration(minutes: maxMin).inMilliseconds).clamp(0.0, 1.0) : 0.0;
}

// ---------------------------------------------------------------------------------------------
// Left the property (same rule as the server)

/// GPS noise allowance: never less than this, even with a very accurate fix.
const double kMinOutsideBufferM = 25;

/// One point is "outside" when it is beyond the radius by more than its own accuracy (min 25 m).
bool isOutsidePoint(double distanceM, int radiusM, double? accuracyM) =>
    distanceM > radiusM + math.max(accuracyM ?? 0, kMinOutsideBufferM);

/// Outside is confirmed after [requiredPoints] outside points in a row, and cleared after as many
/// points in a row that are not outside (hysteresis - one stray fix changes nothing either way).
/// [outsideSince] is the time of the first point of the confirming run, so the grace period counts
/// from when the supervisor actually walked out.
class LeftSiteDetector {
  LeftSiteDetector({this.requiredPoints = 2});
  final int requiredPoints;

  int _outsideRun = 0;
  int _insideRun = 0;
  DateTime? _runStart;
  DateTime? outsideSince;
  double? lastDistanceM;

  bool get isOutside => outsideSince != null;

  void reset() {
    _outsideRun = 0;
    _insideRun = 0;
    _runStart = null;
    outsideSince = null;
    lastDistanceM = null;
  }

  /// Feeds one GPS point; returns [isOutside] afterwards.
  bool add({required double distanceM, required int radiusM, double? accuracyM, required DateTime at}) {
    lastDistanceM = distanceM;
    if (isOutsidePoint(distanceM, radiusM, accuracyM)) {
      _insideRun = 0;
      if (_outsideRun == 0) _runStart = at;
      _outsideRun++;
      if (!isOutside && _outsideRun >= requiredPoints) outsideSince = _runStart;
    } else {
      _outsideRun = 0;
      _runStart = null;
      _insideRun++;
      if (isOutside && _insideRun >= requiredPoints) outsideSince = null;
    }
    return isOutside;
  }

  /// Outside for at least [graceMin] minutes.
  bool graceOver(DateTime now, int graceMin) =>
      outsideSince != null && now.difference(outsideSince!) >= Duration(minutes: math.max(0, graceMin));
}

/// The calm "You are 320 m from Test Office - return or check out" banner.
bool showLeftSiteBanner({
  required bool checkedIn,
  required bool onBreak,
  required bool localGraceOver,
  required bool serverAlert,
  required bool snoozed,
}) =>
    checkedIn && !onBreak && !snoozed && (localGraceOver || serverAlert);

// ---------------------------------------------------------------------------------------------
// Property list: search, area filter, sort

enum PropertySort { distance, name }

/// Properties drawn at first; "Show more" adds another page.
const int kPropertyPageSize = 20;

/// Area names present in the list, alphabetical, no duplicates.
List<String> propertyAreas(List<SvProperty> properties) {
  final seen = <String, String>{};
  for (final p in properties) {
    final a = p.area?.trim();
    if (a != null && a.isNotEmpty) seen.putIfAbsent(a.toLowerCase(), () => a);
  }
  final list = seen.values.toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  return list;
}

/// Every word of [query] must appear in the name, client, address or area (case-insensitive).
bool propertyMatches(SvProperty p, String query) {
  final words = query.toLowerCase().split(RegExp(r'\s+')).where((w) => w.isNotEmpty);
  if (words.isEmpty) return true;
  final hay = [p.name, p.client, p.address, p.area].whereType<String>().join(' ').toLowerCase();
  return words.every(hay.contains);
}

List<PropertyDistance> filterProperties(
  List<SvProperty> all, {
  String query = '',
  String? area,
  PropertySort sort = PropertySort.distance,
  double? lat,
  double? lng,
}) {
  final a = area?.toLowerCase();
  final picked = all.where((p) => (a == null || p.area?.trim().toLowerCase() == a) && propertyMatches(p, query)).toList();
  if (sort == PropertySort.distance) return sortByDistance(picked, lat, lng);
  final list = picked.map((p) => PropertyDistance(p, distanceToProperty(p, lat, lng))).toList();
  list.sort((x, y) => x.property.name.toLowerCase().compareTo(y.property.name.toLowerCase()));
  return list;
}

/// How many rows to draw: [shown] (a multiple of the page size), never more than there are.
int visibleCount(int total, int shown) => math.min(total, math.max(shown, kPropertyPageSize));

// ---------------------------------------------------------------------------------------------
// "You're at <property> - check in?"

/// The nearest property whose radius the phone is inside, when nobody is checked in (or waiting
/// to send a check-in) and the supervisor has not waved that suggestion away.
SvProperty? arrivalSuggestion(
  List<SvProperty> properties, {
  required double? lat,
  required double? lng,
  required bool checkedIn,
  bool pendingCheckIn = false,
  Set<int> dismissed = const {},
}) {
  if (checkedIn || pendingCheckIn || lat == null || lng == null) return null;
  // Radii differ per property, so every one is checked rather than only the nearest.
  PropertyDistance? best;
  for (final p in properties) {
    if (dismissed.contains(p.id)) continue;
    final d = distanceToProperty(p, lat, lng);
    if (!isInsideRadius(d, p.radiusM)) continue;
    if (best == null || d! < best.distanceM!) best = PropertyDistance(p, d);
  }
  return best?.property;
}

// ---------------------------------------------------------------------------------------------
// History: month totals

class MonthSummary {
  final int daysWorked;
  final int minutesOnDuty;
  final int visits;
  final int minutesOutside;
  const MonthSummary({required this.daysWorked, required this.minutesOnDuty, required this.visits, required this.minutesOutside});
}

/// Totals of the visits checked in during [month] (any day of it). Open visits count up to [now].
MonthSummary summarizeMonth(List<SvVisit> visits, DateTime month, {DateTime? now}) {
  final inMonth = visits.where((v) => v.checkInAt.year == month.year && v.checkInAt.month == month.month).toList();
  final days = inMonth.map((v) => DateTime(v.checkInAt.year, v.checkInAt.month, v.checkInAt.day)).toSet();
  return MonthSummary(
    daysWorked: days.length,
    minutesOnDuty: inMonth.fold(0, (s, v) => s + v.durationMinutes(now)),
    visits: inMonth.length,
    minutesOutside: inMonth.fold(0, (s, v) => s + (v.minutesOutside ?? 0)),
  );
}

/// First and last day of [month] - the last capped at [today] for the current month.
(DateTime, DateTime) monthRange(DateTime month, DateTime today) {
  final first = DateTime(month.year, month.month, 1);
  final last = DateTime(month.year, month.month + 1, 0);
  final t = DateTime(today.year, today.month, today.day);
  return (first, last.isAfter(t) ? t : last);
}

// ---------------------------------------------------------------------------------------------
// Push messages

enum SvPushKind { leftSite, breakOver }

const String kSupervisorHomeRoute = '/supervisor/home';

SvPushKind? supervisionPushKind(Map<String, dynamic> data) {
  switch ('${data['type'] ?? ''}'.toUpperCase()) {
    case 'SUPERVISION_LEFT_SITE':
      return SvPushKind.leftSite;
    case 'SUPERVISION_BREAK_OVER':
      return SvPushKind.breakOver;
  }
  return null;
}

/// Where tapping the notification goes (null = not a supervisor message).
String? routeForPush(Map<String, dynamic> data) => supervisionPushKind(data) == null ? null : kSupervisorHomeRoute;

int? pushPropertyId(Map<String, dynamic> data) => int.tryParse('${data['propertyId'] ?? ''}');

// ---------------------------------------------------------------------------------------------
// Links

/// Absolute url for a photo the server returned: full urls as they are; "/api/..." on the site;
/// anything else relative to the API base (like the condition photos).
String resolvePhotoUrl(String url, String apiBase) {
  if (url.startsWith('http://') || url.startsWith('https://')) return url;
  final site = apiBase.endsWith('/api') ? apiBase.substring(0, apiBase.length - 4) : apiBase;
  if (url.startsWith('/api/')) return '$site$url';
  return '$apiBase${url.startsWith('/') ? '' : '/'}$url';
}

String _coords(double lat, double lng) => '${lat.toStringAsFixed(6)},${lng.toStringAsFixed(6)}';

Uri googleMapsUri(double lat, double lng) =>
    Uri.parse('https://www.google.com/maps/dir/?api=1&destination=${_coords(lat, lng)}');
Uri wazeUri(double lat, double lng) => Uri.parse('https://waze.com/ul?ll=${_coords(lat, lng)}&navigate=yes');
Uri appleMapsUri(double lat, double lng) => Uri.parse('https://maps.apple.com/?daddr=${_coords(lat, lng)}&dirflg=d');

/// tel: link keeping a leading + and the digits.
Uri telUri(String phone) {
  final t = phone.trim();
  return Uri(scheme: 'tel', path: '${t.startsWith('+') ? '+' : ''}${t.replaceAll(RegExp(r'\D'), '')}');
}

/// wa.me link (digits only, international form; a leading 00 is dropped).
Uri whatsAppUri(String phone) {
  var digits = phone.replaceAll(RegExp(r'\D'), '');
  if (digits.startsWith('00')) digits = digits.substring(2);
  return Uri.parse('https://wa.me/$digits');
}
