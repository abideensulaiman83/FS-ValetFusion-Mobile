// lib/services/supervision_models.dart
//
// Supervisor app data (backend /api/v1/supervision/me/**) plus the pure helpers the supervisor
// screens use: distance between two GPS points, "inside the property radius", and the property
// list sorted by distance from where the supervisor stands. No Flutter / plugin imports here so
// everything can be unit-tested.
import 'dart:math' as math;

/// Backend times are UTC; older endpoints send them without a zone suffix.
DateTime? parseServerTime(dynamic s) {
  if (s == null) return null;
  final str = s.toString();
  if (str.isEmpty) return null;
  final hasZone = RegExp(r'([zZ]|[+-]\d\d:?\d\d)$').hasMatch(str);
  return DateTime.tryParse(hasZone ? str : '${str}Z')?.toLocal();
}

double? _d(dynamic v) => v is num ? v.toDouble() : (v is String ? double.tryParse(v) : null);
int? _i(dynamic v) => v is num ? v.toInt() : (v is String ? int.tryParse(v) : null);
String _s(dynamic v) => v == null ? '' : v.toString();
String? _sn(dynamic v) => v == null || v.toString().trim().isEmpty ? null : v.toString();

bool? _b(dynamic v) => v is bool ? v : (v == 'true' ? true : (v == 'false' ? false : null));
List<Map<String, dynamic>> _maps(dynamic v) =>
    v is List ? v.whereType<Map>().map((e) => e.cast<String, dynamic>()).toList() : const [];

class SvPerson {
  final int id;
  final String firstName;
  final String lastName;
  final String? designation;
  final String? groupName;
  final String? photoUrl;
  const SvPerson({required this.id, required this.firstName, required this.lastName, this.designation, this.groupName, this.photoUrl});

  String get fullName => [firstName, lastName].where((p) => p.trim().isNotEmpty).join(' ');

  /// "SA" for Sara Ali; '' when there is no name.
  String get initials => fullName.split(' ').where((w) => w.isNotEmpty).take(2).map((w) => w[0].toUpperCase()).join();

  SvPerson copyWith({String? photoUrl}) => SvPerson(
      id: id, firstName: firstName, lastName: lastName, designation: designation, groupName: groupName, photoUrl: photoUrl ?? this.photoUrl);

  factory SvPerson.fromJson(Map<String, dynamic> j) => SvPerson(
        id: _i(j['id']) ?? 0,
        firstName: _s(j['firstName']),
        lastName: _s(j['lastName']),
        designation: _sn(j['designation']),
        groupName: _sn(j['groupName']),
        photoUrl: _sn(j['photoUrl']),
      );
}

/// Someone the supervisor can call (manager / division head). Only exists with a phone number.
class SvContact {
  final String? name;
  final String phone;
  final String? role;
  const SvContact({this.name, required this.phone, this.role});

  /// From {name, phone, role} (or mobile / designation); null without a phone.
  static SvContact? fromJson(dynamic j) {
    if (j is! Map) return null;
    final phone = _sn(j['phone']) ?? _sn(j['mobile']) ?? _sn(j['contactPhone']);
    if (phone == null) return null;
    return SvContact(
        name: _sn(j['name']) ?? _sn(j['fullName']) ?? _sn(j['contactName']), phone: phone, role: _sn(j['role']) ?? _sn(j['designation']));
  }

  /// Flat keys, e.g. settings {managerName, managerPhone}.
  static SvContact? fromFlat(Map<String, dynamic>? j, String prefix) {
    if (j == null) return null;
    final phone = _sn(j['${prefix}Phone']) ?? _sn(j['${prefix}Mobile']);
    return phone == null ? null : SvContact(name: _sn(j['${prefix}Name']), phone: phone);
  }
}

/// One line of today's plan: a property the supervisor is expected at.
class SvPlanItem {
  final int propertyId;
  final String name;
  /// As sent: "09:30", "09:30:00" or a full date-time.
  final String? scheduledStart;
  final bool visitedToday;
  const SvPlanItem({required this.propertyId, required this.name, this.scheduledStart, this.visitedToday = false});

  /// Local time of day of [scheduledStart], or null.
  ({int hour, int minute})? get scheduledTime {
    final s = scheduledStart;
    if (s == null) return null;
    if (s.contains('T')) {
      final d = parseServerTime(s);
      return d == null ? null : (hour: d.hour, minute: d.minute);
    }
    final m = RegExp(r'^(\d{1,2}):(\d{2})').firstMatch(s);
    return m == null ? null : (hour: int.parse(m.group(1)!), minute: int.parse(m.group(2)!));
  }

  /// Minutes after midnight, for ordering (unscheduled last).
  int get sortKey {
    final t = scheduledTime;
    return t == null ? 24 * 60 : t.hour * 60 + t.minute;
  }

  factory SvPlanItem.fromJson(Map<String, dynamic> j) => SvPlanItem(
        propertyId: _i(j['propertyId']) ?? 0,
        name: _s(j['name'] ?? j['propertyName']),
        scheduledStart: _sn(j['scheduledStart']),
        visitedToday: _b(j['visitedToday']) ?? false,
      );
}

/// A note or incident report written during a visit.
class SvNote {
  final int? id;
  final String type; // NOTE | INCIDENT
  final String text;
  final DateTime at;
  final List<String> photoUrls;
  final int? visitId;
  /// Photos on the phone (sent, but the server did not return their urls) - shown from the files.
  final List<String> localPhotoPaths;
  const SvNote({this.id, required this.type, required this.text, required this.at, this.photoUrls = const [], this.visitId, this.localPhotoPaths = const []});

  bool get isIncident => type == 'INCIDENT';
  int get photoCount => photoUrls.isNotEmpty ? photoUrls.length : localPhotoPaths.length;

  factory SvNote.fromJson(Map<String, dynamic> j) {
    final photos = j['photoUrls'] ?? j['photos'];
    final type = _s(j['type']).toUpperCase();
    return SvNote(
      id: _i(j['id']),
      type: type.isEmpty ? 'NOTE' : type,
      text: _s(j['text']),
      at: parseServerTime(j['createdAt'] ?? j['at']) ?? DateTime.now(),
      photoUrls: photos is List ? photos.map((e) => e is Map ? _sn(e['url']) : _sn(e)).whereType<String>().toList() : const [],
      visitId: _i(j['visitId']),
    );
  }

  /// For the phone's own list of today's notes.
  Map<String, dynamic> toStored() => {
        'id': ?id,
        'type': type,
        'text': text,
        'at': at.toUtc().toIso8601String(),
        'photoUrls': photoUrls,
        'visitId': ?visitId,
        'localPhotoPaths': localPhotoPaths,
      };

  factory SvNote.fromStored(Map<String, dynamic> j) => SvNote(
        id: _i(j['id']),
        type: _s(j['type']),
        text: _s(j['text']),
        at: DateTime.tryParse(_s(j['at']))?.toLocal() ?? DateTime.now(),
        photoUrls: (j['photoUrls'] as List?)?.map((e) => '$e').toList() ?? const [],
        visitId: _i(j['visitId']),
        localPhotoPaths: (j['localPhotoPaths'] as List?)?.map((e) => '$e').toList() ?? const [],
      );
}

class SvProperty {
  final int id;
  final String name;
  final String? client;
  final String? address;
  final double? lat;
  final double? lng;
  final int radiusM;
  final String? openTime; // "08:00" (server LocalTime, seconds dropped for display)
  final String? closeTime;
  final String? area;
  final String? contactName;
  final String? contactPhone;
  const SvProperty({
    required this.id,
    required this.name,
    this.client,
    this.address,
    this.lat,
    this.lng,
    this.radiusM = 200,
    this.openTime,
    this.closeTime,
    this.area,
    this.contactName,
    this.contactPhone,
  });

  bool get hasPosition => lat != null && lng != null;

  /// "08:00 - 22:00", or null when the hours are not set.
  String? get hours {
    final o = _hhmm(openTime), c = _hhmm(closeTime);
    if (o == null && c == null) return null;
    return '${o ?? '--:--'} - ${c ?? '--:--'}';
  }

  static String? _hhmm(String? t) {
    if (t == null || t.isEmpty) return null;
    final parts = t.split(':');
    return parts.length >= 2 ? '${parts[0].padLeft(2, '0')}:${parts[1].padLeft(2, '0')}' : t;
  }

  factory SvProperty.fromJson(Map<String, dynamic> j) => SvProperty(
        id: _i(j['id']) ?? 0,
        name: _s(j['name']),
        client: _sn(j['client']),
        address: _sn(j['address']),
        lat: _d(j['lat']),
        lng: _d(j['lng']),
        radiusM: _i(j['radiusM']) ?? 200,
        openTime: _sn(j['openTime']),
        closeTime: _sn(j['closeTime']),
        area: _sn(j['area']),
        contactName: _sn(j['contactName']),
        contactPhone: _sn(j['contactPhone']),
      );
}

class SvVisit {
  final int id;
  final int propertyId;
  final String propertyName;
  final DateTime checkInAt;
  final DateTime? checkOutAt;
  final bool? checkInOnSite;
  final int? checkInDistanceM;
  final int? minutesOnSite;
  final int? minutesOutside;
  final int? serverDurationMinutes; // legacy API only
  final String? selfieUrl;
  final List<SvNote> notes;

  const SvVisit({
    required this.id,
    required this.propertyId,
    required this.propertyName,
    required this.checkInAt,
    this.checkOutAt,
    this.checkInOnSite,
    this.checkInDistanceM,
    this.minutesOnSite,
    this.minutesOutside,
    this.serverDurationMinutes,
    this.selfieUrl,
    this.notes = const [],
  });

  bool get isOpen => checkOutAt == null;

  /// Minutes from check-in to check-out (or to [now] while still open).
  int durationMinutes([DateTime? now]) {
    if (serverDurationMinutes != null && checkOutAt != null) return serverDurationMinutes!;
    final end = checkOutAt ?? now ?? DateTime.now();
    final m = end.difference(checkInAt).inMinutes;
    return m < 0 ? 0 : m;
  }

  factory SvVisit.fromJson(Map<String, dynamic> j) => SvVisit(
        id: _i(j['id']) ?? 0,
        propertyId: _i(j['propertyId']) ?? 0,
        propertyName: _s(j['propertyName']),
        checkInAt: parseServerTime(j['checkInAt']) ?? DateTime.now(),
        checkOutAt: parseServerTime(j['checkOutAt']),
        checkInOnSite: j['checkInOnSite'] is bool ? j['checkInOnSite'] as bool : null,
        checkInDistanceM: _i(j['checkInDistanceM']),
        minutesOnSite: _i(j['minutesOnSite']),
        minutesOutside: _i(j['minutesOutside']),
        selfieUrl: _sn(j['selfieUrl']) ?? _sn(j['checkInPhotoUrl']),
        notes: _maps(j['notes']).map(SvNote.fromJson).toList(),
      );
}

/// A shift: from "Start shift" to "End shift", with visits to properties inside it.
class SvShift {
  final int id;
  final DateTime startedAt;
  final DateTime? endedAt;
  /// Server's own count (GET /me); the clock on screen uses [startedAt].
  final int? minutesOnDuty;
  /// Places visited, in order (history only; empty when the server sends none).
  final List<SvShiftPlace> places;
  /// History (GET /me/shifts): who ended it, distance travelled and the server's split of the
  /// shift into time at properties / unknown location. null when the server did not send them.
  final String? endedBy;
  final double? distanceKm;
  final int? minutesAtProperties;
  final int? minutesUnknown;
  const SvShift({
    required this.id,
    required this.startedAt,
    this.endedAt,
    this.minutesOnDuty,
    this.places = const [],
    this.endedBy,
    this.distanceKm,
    this.minutesAtProperties,
    this.minutesUnknown,
  });

  bool get isOpen => endedAt == null;

  int durationMinutes([DateTime? now]) {
    final end = endedAt ?? now ?? DateTime.now();
    final m = end.difference(startedAt).inMinutes;
    if (m < 0) return 0;
    return endedAt == null ? m : (minutesOnDuty ?? m);
  }

  factory SvShift.fromJson(Map<String, dynamic> j) => SvShift(
        id: _i(j['id']) ?? 0,
        startedAt: parseServerTime(j['startedAt']) ?? DateTime.now(),
        endedAt: parseServerTime(j['endedAt']),
        minutesOnDuty: _i(j['minutesOnDuty'] ?? j['durationMinutes']),
        places: _maps(j['places'] ?? j['timeline']).map(SvShiftPlace.fromJson).toList(),
        endedBy: _sn(j['endedBy']),
        distanceKm: _d(j['distanceKm']),
        minutesAtProperties: _i(j['minutesAtProperties']),
        minutesUnknown: _i(j['minutesUnknown']),
      );
}

/// One stop on a shift's timeline: a property ([name] set), "Unknown location" ([name] null), or a
/// stretch with no position reported ([noSignal]).
class SvShiftPlace {
  final int? placeId;
  final String? name;
  /// Server kind: "PLACE" (default) or "NO_SIGNAL".
  final String kind;
  final DateTime from;
  final DateTime? to;
  /// Server's own length of the segment; [durationMinutes] falls back to [to] - [from].
  final int? minutes;
  const SvShiftPlace({this.placeId, this.name, this.kind = 'PLACE', required this.from, this.to, this.minutes});

  bool get noSignal => kind == 'NO_SIGNAL';
  bool get atProperty => !noSignal && name != null;
  bool get unknown => !noSignal && name == null;

  int durationMinutes([DateTime? now]) {
    if (minutes != null) return minutes! < 0 ? 0 : minutes!;
    final m = (to ?? now ?? DateTime.now()).difference(from).inMinutes;
    return m < 0 ? 0 : m;
  }

  factory SvShiftPlace.fromJson(Map<String, dynamic> j) => SvShiftPlace(
        placeId: _i(j['placeId'] ?? j['propertyId']),
        name: _sn(j['propertyName'] ?? j['name']),
        kind: (_sn(j['kind']) ?? 'PLACE').toUpperCase(),
        from: parseServerTime(j['from'] ?? j['startedAt'] ?? j['checkInAt']) ?? DateTime.now(),
        to: parseServerTime(j['to'] ?? j['endedAt'] ?? j['checkOutAt']),
        minutes: _i(j['minutes']),
      );
}

class SvSettings {
  final int pingIntervalSec;
  final bool requireOnSiteCheckIn;
  final bool requireSelfie;
  final bool selfServicePhoto;
  final int maxBreakMin;
  final int leftSiteGraceMin;
  final int noSignalAfterMin;
  /// A shift is reminded at 80% of this many hours.
  final int maxShiftHours;
  /// The SOS button is shown unless the server says false (older servers do not send it).
  final bool sosEnabled;
  /// Manager phone kept in the settings - used when /me has no contact of its own.
  final SvContact? managerContact;
  const SvSettings({
    this.pingIntervalSec = 60,
    this.requireOnSiteCheckIn = true,
    this.requireSelfie = false,
    this.selfServicePhoto = false,
    this.maxBreakMin = 30,
    this.leftSiteGraceMin = 5,
    this.noSignalAfterMin = 10,
    this.maxShiftHours = 12,
    this.sosEnabled = true,
    this.managerContact,
  });

  factory SvSettings.fromJson(Map<String, dynamic>? j) => SvSettings(
        pingIntervalSec: _i(j?['pingIntervalSec']) ?? 60,
        requireOnSiteCheckIn: _b(j?['requireOnSiteCheckIn']) ?? true,
        requireSelfie: _b(j?['requireSelfie']) ?? false,
        selfServicePhoto: _b(j?['selfServicePhoto']) ?? false,
        maxBreakMin: _i(j?['maxBreakMin']) ?? 30,
        leftSiteGraceMin: _i(j?['leftSiteGraceMin']) ?? 5,
        noSignalAfterMin: _i(j?['noSignalAfterMin']) ?? 10,
        maxShiftHours: ((_i(j?['maxShiftHours']) ?? 12) <= 0) ? 12 : (_i(j?['maxShiftHours']) ?? 12),
        sosEnabled: _b(j?['sosEnabled']) ?? true,
        managerContact: SvContact.fromJson(j?['managerContact']) ??
            SvContact.fromFlat(j, 'manager') ??
            SvContact.fromFlat(j, 'divisionHead') ??
            SvContact.fromFlat(j, 'contact'),
      );
}

class SvMe {
  final SvPerson person;
  final List<SvProperty> properties;
  final SvVisit? openVisit;
  final SvSettings settings;
  final bool onBreak;
  final DateTime? breakStartedAt;
  final String? breakReason;
  final List<SvPlanItem> todayPlan;
  /// manager / divisionHead / contact from /me; null when the server sends none.
  final SvContact? contact;
  /// The shift in progress (null = none).
  final SvShift? openShift;
  /// The server knows shifts (GET /me has an "openShift" field, null or not). False on a server
  /// that is not upgraded yet: the Start shift card stays hidden there.
  final bool shiftSupported;
  const SvMe({
    required this.person,
    required this.properties,
    this.openVisit,
    this.openShift,
    this.shiftSupported = false,
    required this.settings,
    this.onBreak = false,
    this.breakStartedAt,
    this.breakReason,
    this.todayPlan = const [],
    this.contact,
  });

  /// Who "Call my manager" rings: the server's contact, else the one in settings, else nobody.
  SvContact? get quickContact => contact ?? settings.managerContact;

  SvMe copyWith({SvPerson? person, bool? onBreak, DateTime? breakStartedAt, String? breakReason, bool clearBreak = false}) => SvMe(
        person: person ?? this.person,
        properties: properties,
        openVisit: openVisit,
        openShift: openShift,
        shiftSupported: shiftSupported,
        settings: settings,
        onBreak: onBreak ?? this.onBreak,
        breakStartedAt: clearBreak ? null : (breakStartedAt ?? this.breakStartedAt),
        breakReason: clearBreak ? null : (breakReason ?? this.breakReason),
        todayPlan: todayPlan,
        contact: contact,
      );

  SvProperty? property(int id) {
    for (final p in properties) {
      if (p.id == id) return p;
    }
    return null;
  }

  factory SvMe.fromJson(Map<String, dynamic> j) {
    final ov = j['openVisit'];
    return SvMe(
      person: SvPerson.fromJson((j['person'] as Map?)?.cast<String, dynamic>() ?? const {}),
      properties: ((j['properties'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => SvProperty.fromJson(e.cast<String, dynamic>()))
          .toList(),
      openVisit: ov is Map ? SvVisit.fromJson(ov.cast<String, dynamic>()) : null,
      openShift: j['openShift'] is Map ? SvShift.fromJson((j['openShift'] as Map).cast<String, dynamic>()) : null,
      shiftSupported: j.containsKey('openShift') || ((j['settings'] as Map?)?.containsKey('maxShiftHours') ?? false),
      settings: SvSettings.fromJson((j['settings'] as Map?)?.cast<String, dynamic>()),
      onBreak: _b(j['onBreak']) ?? false,
      breakStartedAt: parseServerTime(j['breakStartedAt']),
      breakReason: _sn(j['breakReason']),
      todayPlan: _maps(j['todayPlan']).map(SvPlanItem.fromJson).toList(),
      contact: SvContact.fromJson(j['manager']) ??
          SvContact.fromJson(j['divisionHead']) ??
          SvContact.fromJson(j['contact']) ??
          SvContact.fromFlat((j['person'] as Map?)?.cast<String, dynamic>(), 'manager'),
    );
  }
}

// ---------------------------------------------------------------------------------------------
// Geometry

const double _earthRadiusM = 6371008.8;

/// Great-circle (haversine) distance in metres.
double distanceMeters(double lat1, double lng1, double lat2, double lng2) {
  double rad(double deg) => deg * math.pi / 180;
  final dLat = rad(lat2 - lat1);
  final dLng = rad(lng2 - lng1);
  final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(rad(lat1)) * math.cos(rad(lat2)) * math.sin(dLng / 2) * math.sin(dLng / 2);
  return 2 * _earthRadiusM * math.asin(math.min(1.0, math.sqrt(a)));
}

/// Distance from (lat, lng) to [p], or null when either position is unknown.
double? distanceToProperty(SvProperty p, double? lat, double? lng) {
  if (!p.hasPosition || lat == null || lng == null) return null;
  return distanceMeters(lat, lng, p.lat!, p.lng!);
}

/// Inside the property's check-in radius (the edge counts as inside).
bool isInsideRadius(double? distanceM, int radiusM) => distanceM != null && distanceM <= radiusM;

class PropertyDistance {
  final SvProperty property;
  final double? distanceM;
  const PropertyDistance(this.property, this.distanceM);
  bool get inside => isInsideRadius(distanceM, property.radiusM);
}

/// Properties nearest first; ones whose distance is unknown (no position on either side) go last,
/// alphabetically. Equal distances keep name order so the list does not jump around.
List<PropertyDistance> sortByDistance(List<SvProperty> properties, double? lat, double? lng) {
  final list = properties.map((p) => PropertyDistance(p, distanceToProperty(p, lat, lng))).toList();
  list.sort((a, b) {
    final da = a.distanceM, db = b.distanceM;
    if (da != null && db != null && da != db) return da.compareTo(db);
    if (da == null && db != null) return 1;
    if (da != null && db == null) return -1;
    return a.property.name.toLowerCase().compareTo(b.property.name.toLowerCase());
  });
  return list;
}

/// The property to preselect: the nearest one, or the first when no distance is known.
SvProperty? nearestProperty(List<PropertyDistance> sorted) => sorted.isEmpty ? null : sorted.first.property;

/// "450 m" / "1.2 km".
String formatDistance(double m) => m < 1000 ? '${m.round()} m' : '${(m / 1000).toStringAsFixed(1)} km';
