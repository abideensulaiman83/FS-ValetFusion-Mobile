// lib/services/supervision_api.dart
//
// The supervisor screens talk to one [SupervisionApi]. Two servers are supported:
//   * new  - /api/v1/supervision/me/** (person, properties with radius, pings with timestamps,
//            batch replay of offline points, on-site/outside minutes). Supervisors may have no
//            company (tenant) at all here, so nothing tenant-scoped is called.
//   * old  - /api/v1/supervisor/me/** (SupervisorService), for a server not yet upgraded.
// [SupervisionApiResolver.resolve] asks GET /api/v1/supervision/me once per session: 200 = new,
// 404 = old. Anything else (offline, 401, 500) is an error and is asked again next time, so a
// network blip never locks the app into the old flow.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart' show MediaType;
import 'authentication_service.dart';
import 'device_identity.dart';
import 'plan_service.dart' show apiErrorFrom;
import 'secure_store.dart';
import 'valet_service.dart' show ValetApiException;
import 'supervision_models.dart';
import 'supervision_ping_queue.dart';
import 'supervisor_service.dart';

typedef TokenProvider = Future<String?> Function();
typedef DeviceIdProvider = Future<String> Function();

/// Sent on every /api/v1/supervision call so the server can tell which phone this is.
const String kDeviceIdHeader = 'X-Device-Id';

String _dateParam(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

bool _isNetwork(Object e) =>
    e is SocketException || e is TimeoutException || e is http.ClientException || e is HandshakeException;

/// No signal / server unreachable (as opposed to the server refusing the request).
bool isSupervisionNetworkError(Object e) => _isNetwork(e);

/// The server could not take it now (session renewing, overloaded, down) - worth trying again.
class SupervisionRetryLater extends ValetApiException {
  final int statusCode;
  SupervisionRetryLater(this.statusCode, String message) : super(message);
}

/// 401 / 408 / 429 / 5xx: keep a queued item and try later; other errors are a refusal.
bool _retryable(int status) => status == 401 || status == 408 || status == 429 || status >= 500;

Exception _httpError(http.Response r) => _retryable(r.statusCode) ? SupervisionRetryLater(r.statusCode, apiErrorFrom(r).message) : apiErrorFrom(r);

/// A queued check-in stays queued on these (no signal, or the server could not take it now).
bool isSupervisionRetryable(Object e) => _isNetwork(e) || e is SupervisionRetryLater;

/// The supervisor's own extras (photo, break, notes) are not on the old server.
class SupervisionUnsupported implements Exception {
  const SupervisionUnsupported();
  @override
  String toString() => 'Not available on this server yet.';
}

abstract class SupervisionApi {
  /// true for the old /api/v1/supervisor server (checklist at check-out, no batch replay).
  bool get isLegacy;

  /// The old server can not place a late point on the timeline - only the newest is worth sending.
  bool get supportsBatchReplay => !isLegacy;

  /// Photo, break, notes and selfie: new server only.
  bool get supportsExtras => !isLegacy;

  Future<SvMe> me();

  /// [selfiePath] goes as the multipart file "selfie"; [at] is when the check-in was made (a
  /// queued one arrives late).
  Future<SvVisit> checkIn(int propertyId,
      {required double lat, required double lng, double? accuracyM, String? selfiePath, DateTime? at});
  Future<SvVisit> checkOut({double? lat, double? lng, double? accuracyM, Map<String, bool>? checklist, String? notes});

  /// One live point. Throws [PingSendException].
  Future<void> ping(PingPoint p);

  /// Offline replay. Throws [PingSendException].
  Future<void> pings(List<PingPoint> batch);

  /// Visits whose check-in falls between [from] and [to] (local dates, inclusive).
  Future<List<SvVisit>> visits(DateTime from, DateTime to);

  /// POST /me/photo - the new profile photo's url.
  Future<String?> uploadProfilePhoto(String filePath) => throw const SupervisionUnsupported();

  /// POST /me/break {action: START | END, reason?}. Returns /me's break fields when sent back.
  Future<Map<String, dynamic>?> setBreak({required bool start, String? reason}) => throw const SupervisionUnsupported();

  // --- Shift mode, GPS health and SOS (new server only) -----------------------------------------

  /// POST /me/shift/start.
  Future<SvShift> startShift({required double lat, required double lng, double? accuracyM}) => throw const SupervisionUnsupported();

  /// POST /me/shift/end - also checks out an open visit.
  Future<SvShift> endShift({double? lat, double? lng, double? accuracyM}) => throw const SupervisionUnsupported();

  /// POST /me/health {gpsOn, reason?} -> 204.
  Future<void> health({required bool gpsOn, String? reason}) => throw const SupervisionUnsupported();

  /// POST /me/sos -> the alert id (null when the server does not send one).
  Future<int?> sos({required double lat, required double lng, double? accuracyM, String? note}) => throw const SupervisionUnsupported();

  /// Shifts (with their place timeline, when the server sends it) of the range last asked of
  /// [visits] - same response, no second request. Empty when the server sends none.
  List<SvShift> get lastShifts => const [];

  /// GET /me/shifts?from&to (local dates, inclusive, at most 62 days) - shifts with totals and the
  /// place timeline. Empty on a server without the endpoint (404) and on the old server.
  Future<List<SvShift>> shifts(DateTime from, DateTime to) async => const [];

  /// POST /me/notes (multipart: type NOTE | INCIDENT, text, up to 3 photos).
  Future<SvNote> addNote({required String type, required String text, List<String> photoPaths = const []}) =>
      throw const SupervisionUnsupported();
}

/// New server: /api/v1/supervision.
class SupervisionV2Api extends SupervisionApi {
  SupervisionV2Api({http.Client? client, TokenProvider? token, String? baseUrl, DeviceIdProvider? deviceId})
      : _client = client ?? http.Client(),
        _token = token ?? SecureStore.token,
        _deviceId = deviceId ?? DeviceIdentity.instance.id,
        _base = baseUrl ?? '${AuthenticationService.apiBaseUrl}/v1/supervision';

  final http.Client _client;
  final TokenProvider _token;
  final DeviceIdProvider _deviceId;
  final String _base;
  List<SvShift> _shifts = const [];
  static const Duration _timeout = Duration(seconds: 30);

  @override
  bool get isLegacy => false;

  Future<Map<String, String>> _headers() async {
    final t = await _token();
    return {
      'Content-Type': 'application/json',
      'Accept': 'application/json',
      if (t != null) 'Authorization': 'Bearer $t',
      kDeviceIdHeader: await _deviceId(),
    };
  }

  Future<dynamic> _get(String path) async {
    final r = await _client.get(Uri.parse('$_base$path'), headers: await _headers()).timeout(_timeout);
    if (r.statusCode != 200) throw apiErrorFrom(r);
    return r.body.isEmpty ? null : jsonDecode(r.body);
  }

  Future<dynamic> _post(String path, Object body) async {
    final r = await _client
        .post(Uri.parse('$_base$path'), headers: await _headers(), body: jsonEncode(body))
        .timeout(_timeout);
    if (r.statusCode < 200 || r.statusCode >= 300) throw _httpError(r);
    return r.body.isEmpty ? null : jsonDecode(r.body);
  }

  @override
  Future<SvMe> me() async => SvMe.fromJson((await _get('/me') as Map).cast<String, dynamic>());

  /// Multipart POST; [files] maps a field name to the photo paths sent under it.
  Future<dynamic> _multipart(String path, Map<String, String> fields, Map<String, List<String>> files) async {
    final t = await _token();
    final req = http.MultipartRequest('POST', Uri.parse('$_base$path'))
      ..headers['Accept'] = 'application/json'
      ..fields.addAll(fields);
    if (t != null) req.headers['Authorization'] = 'Bearer $t';
    req.headers[kDeviceIdHeader] = await _deviceId();
    for (final e in files.entries) {
      for (final f in e.value) {
        req.files.add(await http.MultipartFile.fromPath(e.key, f, contentType: MediaType('image', 'jpeg')));
      }
    }
    final r = await http.Response.fromStream(await _client.send(req).timeout(const Duration(seconds: 60)));
    if (r.statusCode < 200 || r.statusCode >= 300) throw _httpError(r);
    return r.body.isEmpty ? null : jsonDecode(r.body);
  }

  @override
  Future<SvVisit> checkIn(int propertyId,
      {required double lat, required double lng, double? accuracyM, String? selfiePath, DateTime? at}) async {
    final body = checkInFields(propertyId, lat: lat, lng: lng, accuracyM: accuracyM, at: at);
    // JSON when there is no photo (also what an older new-API server understands).
    final data = selfiePath == null
        ? await _post('/me/check-in', body)
        : await _multipart('/me/check-in', body.map((k, v) => MapEntry(k, '$v')), {
            'selfie': [selfiePath]
          });
    return SvVisit.fromJson((data as Map).cast<String, dynamic>());
  }

  /// The check-in form fields (also used as the JSON body).
  static Map<String, Object> checkInFields(int propertyId, {required double lat, required double lng, double? accuracyM, DateTime? at}) => {
        'propertyId': propertyId,
        'lat': lat,
        'lng': lng,
        'accuracyM': ?accuracyM,
        'at': ?at?.toUtc().toIso8601String(),
      };

  @override
  Future<String?> uploadProfilePhoto(String filePath) async {
    final data = await _multipart('/me/photo', const {}, {
      'file': [filePath]
    });
    return data is Map ? data['photoUrl'] as String? : null;
  }

  @override
  Future<Map<String, dynamic>?> setBreak({required bool start, String? reason}) async {
    final data = await _post('/me/break', {
      'action': start ? 'START' : 'END',
      if (start && reason != null && reason.trim().isNotEmpty) 'reason': reason.trim(),
    });
    return data is Map ? data.cast<String, dynamic>() : null;
  }

  @override
  Future<SvNote> addNote({required String type, required String text, List<String> photoPaths = const []}) async {
    final data = await _multipart('/me/notes', {'type': type, 'text': text}, {'photo': photoPaths.take(3).toList()});
    return data is Map
        ? SvNote.fromJson(data.cast<String, dynamic>())
        : SvNote(type: type, text: text, at: DateTime.now(), localPhotoPaths: photoPaths);
  }

  @override
  Future<SvVisit> checkOut({double? lat, double? lng, double? accuracyM, Map<String, bool>? checklist, String? notes}) async =>
      SvVisit.fromJson((await _post('/me/check-out', {
        'lat': ?lat,
        'lng': ?lng,
        'accuracyM': ?accuracyM,
      }) as Map)
          .cast<String, dynamic>());

  Future<void> _send(String path, Object body) async {
    http.Response r;
    try {
      r = await _client
          .post(Uri.parse('$_base$path'), headers: await _headers(), body: jsonEncode(body))
          .timeout(_timeout);
    } catch (e) {
      throw PingSendException(PingSendFailure.network, e.toString());
    }
    if (r.statusCode >= 200 && r.statusCode < 300) return;
    // 401 = session expired: keep the points, they go once the token is renewed.
    if (r.statusCode == 401 || r.statusCode == 408 || r.statusCode == 429 || r.statusCode >= 500) {
      throw PingSendException(PingSendFailure.server, 'HTTP ${r.statusCode}');
    }
    throw PingSendException(PingSendFailure.rejected, apiErrorFrom(r).toString());
  }

  @override
  Future<SvShift> startShift({required double lat, required double lng, double? accuracyM}) async =>
      SvShift.fromJson((await _post('/me/shift/start', {'lat': lat, 'lng': lng, 'accuracyM': ?accuracyM}) as Map).cast<String, dynamic>());

  @override
  Future<SvShift> endShift({double? lat, double? lng, double? accuracyM}) async {
    final data = await _post('/me/shift/end', {'lat': ?lat, 'lng': ?lng, 'accuracyM': ?accuracyM});
    return data is Map ? SvShift.fromJson(data.cast<String, dynamic>()) : SvShift(id: 0, startedAt: DateTime.now(), endedAt: DateTime.now());
  }

  @override
  Future<void> health({required bool gpsOn, String? reason}) async {
    await _post('/me/health', {'gpsOn': gpsOn, if (reason != null && reason.isNotEmpty) 'reason': reason});
  }

  @override
  Future<int?> sos({required double lat, required double lng, double? accuracyM, String? note}) async {
    final data = await _post('/me/sos', {
      'lat': lat,
      'lng': lng,
      'accuracyM': ?accuracyM,
      if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
    });
    return data is Map ? (data['alertId'] as num?)?.toInt() : null;
  }

  @override
  List<SvShift> get lastShifts => _shifts;

  @override
  Future<void> ping(PingPoint p) => _send('/me/ping', p.toJson());

  @override
  Future<void> pings(List<PingPoint> batch) => _send('/me/pings', batch.map((p) => p.toJson()).toList());

  @override
  Future<List<SvVisit>> visits(DateTime from, DateTime to) async {
    final data = await _get('/me/visits?from=${_dateParam(from)}&to=${_dateParam(to)}');
    // Shift totals / timeline ride along when the server sends them ({items, shifts}).
    _shifts = data is Map && data['shifts'] is List
        ? (data['shifts'] as List).whereType<Map>().map((e) => SvShift.fromJson(e.cast<String, dynamic>())).toList()
        : const [];
    final list = data is List ? data : (data is Map && data['items'] is List ? data['items'] as List : const []);
    return list.whereType<Map>().map((e) => SvVisit.fromJson(e.cast<String, dynamic>())).toList();
  }

  @override
  Future<List<SvShift>> shifts(DateTime from, DateTime to) async {
    final r = await _client
        .get(Uri.parse('$_base/me/shifts?from=${_dateParam(from)}&to=${_dateParam(to)}'), headers: await _headers())
        .timeout(_timeout);
    if (r.statusCode == 404) return const []; // server not upgraded yet
    if (r.statusCode != 200) throw apiErrorFrom(r);
    return parseShiftList(r.body.isEmpty ? null : jsonDecode(r.body));
  }

  /// A plain list, or {items: [...]} / {shifts: [...]}; anything else is no shifts.
  static List<SvShift> parseShiftList(dynamic data) {
    final list = data is List
        ? data
        : (data is Map && data['items'] is List
            ? data['items'] as List
            : (data is Map && data['shifts'] is List ? data['shifts'] as List : const []));
    return list.whereType<Map>().map((e) => SvShift.fromJson(e.cast<String, dynamic>())).toList();
  }
}

/// Old server: adapts SupervisorService (/api/v1/supervisor/me) to [SupervisionApi].
class LegacySupervisionApi extends SupervisionApi {
  LegacySupervisionApi([SupervisorService? service]) : _svc = service ?? SupervisorService();
  final SupervisorService _svc;

  @override
  bool get isLegacy => true;

  static SvVisit _visit(SupervisorVisit v) => SvVisit(
        id: v.id,
        propertyId: v.locationId,
        propertyName: v.locationName,
        checkInAt: v.checkInAt,
        checkOutAt: v.checkOutAt,
        checkInOnSite: v.checkInOnSite,
        checkInDistanceM: v.checkInDistanceM,
        minutesOutside: v.offSiteMinutes,
        minutesOnSite: v.checkOutAt == null ? null : (v.durationMinutes - v.offSiteMinutes).clamp(0, 1 << 30),
        serverDurationMinutes: v.durationMinutes,
      );

  static SvMe fromLegacy(SupervisorMe m) {
    final parts = m.name.trim().split(RegExp(r'\s+'));
    return SvMe(
      person: SvPerson(id: 0, firstName: parts.isEmpty ? '' : parts.first, lastName: parts.length > 1 ? parts.sublist(1).join(' ') : ''),
      properties: m.sites
          .map((s) => SvProperty(id: s.id, name: s.name, client: s.code, lat: s.lat, lng: s.lng, radiusM: m.geofenceRadiusM))
          .toList(),
      openVisit: m.openVisit == null ? null : _visit(m.openVisit!),
      // The old server never refused an off-site check-in; it only noted the distance.
      settings: SvSettings(pingIntervalSec: m.pingIntervalSec, requireOnSiteCheckIn: false),
    );
  }

  @override
  Future<SvMe> me() async => fromLegacy(await _svc.me());

  /// The old server takes no photo and stamps the check-in "now".
  @override
  Future<SvVisit> checkIn(int propertyId,
          {required double lat, required double lng, double? accuracyM, String? selfiePath, DateTime? at}) async =>
      _visit(await _svc.checkIn(propertyId, lat: lat, lng: lng, accuracyM: accuracyM));

  @override
  Future<SvVisit> checkOut({double? lat, double? lng, double? accuracyM, Map<String, bool>? checklist, String? notes}) async =>
      _visit(await _svc.checkOut(lat: lat, lng: lng, checklist: checklist ?? const {}, notes: notes));

  @override
  Future<void> ping(PingPoint p) async {
    try {
      await _svc.ping(p.lat, p.lng, p.accuracyM);
    } on ValetApiException catch (e) {
      throw PingSendException(PingSendFailure.rejected, e.toString());
    } catch (e) {
      throw PingSendException(_isNetwork(e) ? PingSendFailure.network : PingSendFailure.server, e.toString());
    }
  }

  /// No batch endpoint on the old server, and it would stamp every point "now": send the newest only.
  @override
  Future<void> pings(List<PingPoint> batch) async {
    if (batch.isEmpty) return;
    await ping(batch.last);
  }

  @override
  Future<List<SvVisit>> visits(DateTime from, DateTime to) async {
    final start = DateTime(from.year, from.month, from.day);
    final end = DateTime(to.year, to.month, to.day).add(const Duration(days: 1));
    return (await _svc.myVisits())
        .map(_visit)
        .where((v) => !v.checkInAt.isBefore(start) && v.checkInAt.isBefore(end))
        .toList();
  }
}

/// Which server flavour a GET /api/v1/supervision/me status code means.
enum SupervisionFlavor { v2, legacy }

/// 200 -> new API; 404 (route not there) -> old API; anything else -> unknown (null): an error to
/// show and ask again, never a reason to switch flows.
SupervisionFlavor? flavorForStatus(int statusCode) {
  if (statusCode == 200) return SupervisionFlavor.v2;
  if (statusCode == 404) return SupervisionFlavor.legacy;
  return null;
}

class SupervisionApiResolver {
  SupervisionApiResolver({http.Client? client, TokenProvider? token, String? apiBase, SupervisionApi Function()? legacyFactory, DeviceIdProvider? deviceId})
      : _client = client ?? http.Client(),
        _token = token ?? SecureStore.token,
        _deviceId = deviceId ?? DeviceIdentity.instance.id,
        _apiBase = apiBase ?? AuthenticationService.apiBaseUrl,
        _legacyFactory = legacyFactory ?? (() => LegacySupervisionApi());

  final http.Client _client;
  final TokenProvider _token;
  final DeviceIdProvider _deviceId;
  final String _apiBase;
  final SupervisionApi Function() _legacyFactory;

  SupervisionApi? _api;
  SupervisionApi? get current => _api;

  void reset() => _api = null;

  /// The API to use, detected once per session. Also returns the /me already fetched by the
  /// probe on a new server so the caller does not ask twice.
  Future<(SupervisionApi, SvMe?)> resolve() async {
    if (_api != null) return (_api!, null);
    final t = await _token();
    final r = await _client.get(Uri.parse('$_apiBase/v1/supervision/me'), headers: {
      'Accept': 'application/json',
      if (t != null) 'Authorization': 'Bearer $t',
      kDeviceIdHeader: await _deviceId(),
    }).timeout(const Duration(seconds: 30));
    switch (flavorForStatus(r.statusCode)) {
      case SupervisionFlavor.v2:
        final api = SupervisionV2Api(client: _client, token: _token, baseUrl: '$_apiBase/v1/supervision', deviceId: _deviceId);
        _api = api;
        return (api, SvMe.fromJson((jsonDecode(r.body) as Map).cast<String, dynamic>()));
      case SupervisionFlavor.legacy:
        final api = _legacyFactory();
        _api = api;
        return (api, null);
      case null:
        throw apiErrorFrom(r);
    }
  }
}
