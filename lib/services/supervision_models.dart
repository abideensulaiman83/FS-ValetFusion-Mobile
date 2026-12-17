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

class SvPerson {
  final int id;
  final String firstName;
  final String lastName;
  final String? designation;
  final String? groupName;
  const SvPerson({required this.id, required this.firstName, required this.lastName, this.designation, this.groupName});

  String get fullName => [firstName, lastName].where((p) => p.trim().isNotEmpty).join(' ');

  factory SvPerson.fromJson(Map<String, dynamic> j) => SvPerson(
        id: _i(j['id']) ?? 0,
        firstName: _s(j['firstName']),
        lastName: _s(j['lastName']),
        designation: _sn(j['designation']),
        groupName: _sn(j['groupName']),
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
      );
}

class SvSettings {
  final int pingIntervalSec;
  final bool requireOnSiteCheckIn;
  const SvSettings({this.pingIntervalSec = 60, this.requireOnSiteCheckIn = true});

  factory SvSettings.fromJson(Map<String, dynamic>? j) => SvSettings(
        pingIntervalSec: _i(j?['pingIntervalSec']) ?? 60,
        requireOnSiteCheckIn: j?['requireOnSiteCheckIn'] is bool ? j!['requireOnSiteCheckIn'] as bool : true,
      );
}

class SvMe {
  final SvPerson person;
  final List<SvProperty> properties;
  final SvVisit? openVisit;
  final SvSettings settings;
  const SvMe({required this.person, required this.properties, this.openVisit, required this.settings});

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
      settings: SvSettings.fromJson((j['settings'] as Map?)?.cast<String, dynamic>()),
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
