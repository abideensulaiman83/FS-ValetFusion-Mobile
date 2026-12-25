// Supervisor 1.3.22 without a phone or server: the device id (format, persistence, header), the
// two login refusals, the shift state machine with an open visit and its endpoints, the live
// "At <property>" line (hysteresis), the ping interval / heartbeat rule, GPS-off reports kept
// while offline, SOS press-and-hold + confirm + retry, the shift reminder, History shift hours,
// and that an old server (no shift fields, 404) still takes the old flow.
import 'dart:convert';
import 'dart:math' as math;
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_localizations/flutter_localizations.dart' hide GlobalMaterialLocalizations, GlobalCupertinoLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:fs_valetfusion/components/supervisor/sv_shift.dart';
import 'package:fs_valetfusion/l10n/app_strings.dart';
import 'package:fs_valetfusion/pages/login_page.dart' show LoginRefusalCard;
import 'package:fs_valetfusion/services/device_identity.dart';
import 'package:fs_valetfusion/services/supervision_api.dart';
import 'package:fs_valetfusion/services/supervision_models.dart';
import 'package:fs_valetfusion/services/supervision_ping_queue.dart';
import 'package:fs_valetfusion/services/supervision_safety_queue.dart';
import 'package:fs_valetfusion/services/supervision_shift.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemStorage implements DeviceIdStorage {
  String? value;
  int writes = 0;
  bool broken = false;
  @override
  Future<String?> read() async {
    if (broken) throw StateError('keystore');
    return value;
  }

  @override
  Future<void> write(String id) async {
    if (broken) throw StateError('keystore');
    writes++;
    value = id;
  }
}

SvProperty _prop(int id, String name, double lat, {int radius = 100}) =>
    SvProperty(id: id, name: name, lat: lat, lng: 55.0, radiusM: radius);

// ~111 m per 0.001 degree of latitude.
const double _m = 1 / 111000;

SupervisionV2Api _api(MockClient c) =>
    SupervisionV2Api(client: c, token: () async => 't', baseUrl: 'https://x/api/v1/supervision', deviceId: () async => 'dev-1');

void main() {
  group('device id', () {
    test('random UUID v4, within the 64 limit, different each time', () {
      final ids = {for (var i = 0; i < 50; i++) generateDeviceId(math.Random(i))};
      expect(ids.length, 50);
      for (final id in ids) {
        expect(isValidDeviceId(id), isTrue, reason: id);
        expect(id.length, lessThanOrEqualTo(64));
      }
      expect(isValidDeviceId(generateDeviceId()), isTrue);
      expect(isValidDeviceId('not-a-uuid'), isFalse);
    });

    test('made once, stored, and the same after a restart', () async {
      final store = _MemStorage();
      final first = await DeviceIdentity(storage: store).id();
      expect(store.value, first);
      final again = await DeviceIdentity(storage: store).id(); // new object = app restart
      expect(again, first);
      expect(store.writes, 1);
    });

    test('an unreadable stored value is replaced; a broken keystore still gives a stable id', () async {
      final store = _MemStorage()..value = 'garbage';
      final id = await DeviceIdentity(storage: store).id();
      expect(isValidDeviceId(id), isTrue);
      expect(store.value, id);
      final broken = DeviceIdentity(storage: _MemStorage()..broken = true);
      final a = await broken.id();
      expect(await broken.id(), a);
    });

    test('device name is the platform only, within 80 characters', () {
      expect(DeviceIdentity.deviceNameFor(isIOS: true), 'iPhone');
      expect(DeviceIdentity.deviceNameFor(isIOS: false), 'Android');
    });

    test('X-Device-Id goes on every supervision call (GET, POST, probe)', () async {
      final seen = <String>[];
      final client = MockClient((req) async {
        seen.add('${req.method} ${req.url.path} ${req.headers['X-Device-Id']}');
        return http.Response(req.method == 'GET' ? jsonEncode({'person': {}, 'properties': [], 'settings': {}}) : '', req.method == 'GET' ? 200 : 204);
      });
      final api = _api(client);
      await api.me();
      await api.health(gpsOn: false);
      await api.ping(PingPoint(lat: 1, lng: 2, at: DateTime.utc(2026)));
      final resolver = SupervisionApiResolver(client: client, token: () async => 't', apiBase: 'https://x/api', deviceId: () async => 'dev-1');
      await resolver.resolve();
      expect(seen, [
        'GET /api/v1/supervision/me dev-1',
        'POST /api/v1/supervision/me/health dev-1',
        'POST /api/v1/supervision/me/ping dev-1',
        'GET /api/v1/supervision/me dev-1',
      ]);
    });
  });

  group('login refusals', () {
    test('the two server messages map to a friendly kind, nothing else does', () {
      expect(loginRefusalFor(403, 'This account is linked to another phone. Please ask your administrator to reset it.'), LoginRefusalKind.otherPhone);
      expect(loginRefusalFor(400, 'Please update the app to sign in.'), LoginRefusalKind.updateApp);
      expect(loginRefusalFor(400, 'Invalid username or password'), isNull);
      expect(loginRefusalFor(401, 'This account is linked to another phone.'), isNull);
      expect(loginRefusalFor(500, 'Please update the app to sign in.'), isNull);
    });

    Future<void> pump(WidgetTester t, LoginRefusalKind kind, String lang) async {
      await t.pumpWidget(MaterialApp(
        locale: Locale(lang),
        supportedLocales: const [Locale('en'), Locale('ar')],
        localizationsDelegates: [GlobalMaterialLocalizations.delegate, GlobalWidgetsLocalizations.delegate, GlobalCupertinoLocalizations.delegate],
        home: Scaffold(body: SingleChildScrollView(child: LoginRefusalCard(kind: kind, onDismiss: () {}))),
      ));
      await t.pumpAndSettle();
    }

    testWidgets('other phone: icon card, no retry or store button', (t) async {
      await pump(t, LoginRefusalKind.otherPhone, 'en');
      expect(find.byKey(const ValueKey('login-refusal')), findsOneWidget);
      expect(find.byIcon(Icons.phonelink_lock), findsOneWidget);
      expect(find.text('This account is linked to another phone'), findsOneWidget);
      expect(find.text('Open the store'), findsNothing);
      expect(find.textContaining('Try again'), findsNothing);
    });

    testWidgets('update the app: store button, Arabic works', (t) async {
      await pump(t, LoginRefusalKind.updateApp, 'en');
      expect(find.byIcon(Icons.system_update), findsOneWidget);
      expect(find.text('Open the store'), findsOneWidget);
      await pump(t, LoginRefusalKind.updateApp, 'ar');
      expect(find.text('يرجى تحديث التطبيق'), findsOneWidget);
    });
  });

  group('shift state machine', () {
    final started = SvShift(id: 7, startedAt: DateTime(2026, 12, 25, 8));

    test('start -> on shift; end here -> none', () {
      final s = ShiftState();
      expect(s.active, isFalse);
      expect(s.started(started).started, isTrue);
      expect(s.active, isTrue);
      expect(s.endedHere().endedBy, ShiftEnd.thisPhone);
      expect(s.active, isFalse);
      expect(s.endedHere().endedBy, isNull); // nothing to end
    });

    test('/me without the shift = ended by the server (admin / auto); no false alarm otherwise', () {
      final s = ShiftState()..started(started);
      expect(s.fromServer(started).endedBy, isNull);
      expect(s.fromServer(null).endedBy, ShiftEnd.server);
      expect(s.active, isFalse);
      expect(s.fromServer(null).endedBy, isNull);
      expect(s.fromServer(started).started, isTrue); // restored from /me after a restart
    });

    test('ending names the visit it also checks out', () {
      final visit = SvVisit(id: 1, propertyId: 3, propertyName: 'Mall', checkInAt: DateTime(2026, 12, 25, 9));
      expect(visitEndedByShiftEnd(openVisit: visit), 'Mall');
      expect(visitEndedByShiftEnd(waitingPropertyName: 'Tower'), 'Tower');
      expect(visitEndedByShiftEnd(), isNull);
    });

    test('start and end hit the endpoints with the position; /me tells shift support', () async {
      final calls = <String>[];
      final api = _api(MockClient((req) async {
        calls.add('${req.method} ${req.url.path} ${req.body}');
        if (req.url.path.endsWith('/start')) return http.Response(jsonEncode({'id': 9, 'startedAt': '2026-12-25T04:00:00Z'}), 200);
        return http.Response(jsonEncode({'id': 9, 'startedAt': '2026-12-25T04:00:00Z', 'endedAt': '2026-12-25T12:00:00Z', 'minutesOnDuty': 480}), 200);
      }));
      final s = await api.startShift(lat: 25, lng: 55, accuracyM: 12);
      expect(s.id, 9);
      expect(s.isOpen, isTrue);
      final e = await api.endShift(lat: 25, lng: 55, accuracyM: 8);
      expect(e.isOpen, isFalse);
      expect(e.durationMinutes(), 480);
      expect(calls[0], startsWith('POST /api/v1/supervision/me/shift/start'));
      expect(jsonDecode(calls[0].split(' ').skip(2).join(' ')), {'lat': 25.0, 'lng': 55.0, 'accuracyM': 12.0});
      expect(calls[1], startsWith('POST /api/v1/supervision/me/shift/end'));
    });

    test('/me parses openShift, maxShiftHours and sosEnabled', () {
      final me = SvMe.fromJson({
        'person': {'id': 1, 'firstName': 'Sara', 'lastName': 'Ali'},
        'properties': [],
        'openShift': {'id': 4, 'startedAt': '2026-12-25T04:00:00Z', 'minutesOnDuty': 95},
        'settings': {'maxShiftHours': 10, 'sosEnabled': false, 'pingIntervalSec': 120},
      });
      expect(me.openShift!.id, 4);
      expect(me.openShift!.minutesOnDuty, 95);
      expect(me.shiftSupported, isTrue);
      expect(me.settings.maxShiftHours, 10);
      expect(me.settings.sosEnabled, isFalse);
      final none = SvMe.fromJson({'person': {}, 'properties': [], 'openShift': null, 'settings': {}});
      expect(none.openShift, isNull);
      expect(none.shiftSupported, isTrue); // the field is there: the server knows shifts
      expect(none.settings.sosEnabled, isTrue); // not sent -> shown
    });
  });

  group('old server', () {
    test('no shift fields: shifts hidden, SOS / shift / health calls are unsupported, 404 still means the old API', () async {
      final old = SvMe.fromJson({'person': {}, 'properties': [], 'settings': {'pingIntervalSec': 60}});
      expect(old.shiftSupported, isFalse);
      expect(old.settings.sosEnabled, isTrue);
      expect(sosAvailable(onShift: false, onVisit: true, sosEnabled: true, legacy: true), isFalse);

      final resolver = SupervisionApiResolver(
          client: MockClient((_) async => http.Response('{"error":"Not Found"}', 404)),
          token: () async => 't',
          apiBase: 'https://x/api',
          deviceId: () async => 'dev-1',
          legacyFactory: () => _Legacy());
      final (api, me) = await resolver.resolve();
      expect(api.isLegacy, isTrue);
      expect(me, isNull);
      expect(() => api.startShift(lat: 1, lng: 2), throwsA(isA<SupervisionUnsupported>()));
      expect(() => api.sos(lat: 1, lng: 2), throwsA(isA<SupervisionUnsupported>()));
      expect(api.lastShifts, isEmpty);
    });
  });

  group('live place (hysteresis)', () {
    final mall = _prop(1, 'Mall', 25.0);
    final tower = _prop(2, 'Tower', 25.01);
    final all = [mall, tower];

    test('inside the radius -> At Mall; far from everything -> unknown', () {
      final r = PlaceResolver();
      expect(r.update(all, lat: 25.0 + 50 * _m, lng: 55.0, accuracyM: 10), 1);
      final u = PlaceResolver();
      expect(u.update(all, lat: 25.005, lng: 55.0, accuracyM: 10), isNull);
    });

    test('one stray outside fix keeps the place; 2 in a row (beyond radius + max(accuracy, 25)) leave it', () {
      final r = PlaceResolver()..update(all, lat: 25.0, lng: 55.0, accuracyM: 5);
      // 140 m: beyond 100 + 25.
      expect(r.update(all, lat: 25.0 + 140 * _m, lng: 55.0, accuracyM: 5), 1);
      // back inside resets the run
      expect(r.update(all, lat: 25.0 + 20 * _m, lng: 55.0, accuracyM: 5), 1);
      expect(r.update(all, lat: 25.0 + 140 * _m, lng: 55.0, accuracyM: 5), 1);
      expect(r.update(all, lat: 25.0 + 150 * _m, lng: 55.0, accuracyM: 5), isNull);
    });

    test('a poor fix gets a wider buffer: 140 m with accuracy 80 is not outside', () {
      final r = PlaceResolver()..update(all, lat: 25.0, lng: 55.0, accuracyM: 5);
      expect(r.update(all, lat: 25.0 + 140 * _m, lng: 55.0, accuracyM: 80), 1);
      expect(r.update(all, lat: 25.0 + 140 * _m, lng: 55.0, accuracyM: 80), 1);
    });

    test('walking into another property switches to it at once', () {
      final r = PlaceResolver()..update(all, lat: 25.0, lng: 55.0, accuracyM: 5);
      expect(r.update(all, lat: 25.01, lng: 55.0, accuracyM: 5), 2);
      expect(r.currentId, 2);
    });
  });

  group('reporting interval', () {
    test('interval is 30..900 s', () {
      expect(clampPingInterval(10), 30);
      expect(clampPingInterval(30), 30);
      expect(clampPingInterval(300), 300);
      expect(clampPingInterval(5000), 900);
    });

    test('first ping always; still phone skipped; moved > 25 m sent; heartbeat at 3 x interval', () {
      final g = PingGate();
      final t0 = DateTime(2026, 12, 25, 9);
      expect(g.shouldSend(lat: 25, lng: 55, now: t0, intervalSec: 60), isTrue);
      g.sent(lat: 25, lng: 55, at: t0);
      // 10 m away, 1 interval later: skipped
      expect(g.shouldSend(lat: 25 + 10 * _m, lng: 55, now: t0.add(const Duration(seconds: 60)), intervalSec: 60), isFalse);
      expect(g.shouldSend(lat: 25 + 10 * _m, lng: 55, now: t0.add(const Duration(seconds: 119)), intervalSec: 60), isFalse);
      // moved 40 m: sent
      expect(g.shouldSend(lat: 25 + 40 * _m, lng: 55, now: t0.add(const Duration(seconds: 60)), intervalSec: 60), isTrue);
      // not moved, but 3 intervals old: heartbeat
      expect(g.shouldSend(lat: 25, lng: 55, now: t0.add(const Duration(seconds: 180)), intervalSec: 60), isTrue);
      g.sent(lat: 25, lng: 55, at: t0.add(const Duration(seconds: 180)));
      expect(g.shouldSend(lat: 25, lng: 55, now: t0.add(const Duration(seconds: 240)), intervalSec: 60), isFalse);
    });

    test('distance travelled ignores jitter and poor fixes', () {
      final m = TravelMeter();
      m.add(25, 55, 10);
      m.add(25 + 4 * _m, 55, 10); // noise
      m.add(25 + 500 * _m, 55, 300); // useless fix
      expect(m.totalM, 0);
      m.add(25 + 200 * _m, 55, 10);
      expect(m.totalM, closeTo(200, 2));
      m.add(25 + 400 * _m, 55, 10);
      expect(m.totalM, closeTo(400, 4));
    });

    test('points keep the shift marker on the phone but send gpsOn to the server', () {
      final p = PingPoint(lat: 1, lng: 2, at: DateTime.utc(2026, 12, 25), gpsOn: true, shift: true);
      expect(p.toJson()['gpsOn'], true);
      expect(p.toJson().containsKey('shift'), isFalse);
      expect(PingPoint.fromJson(p.toStored()).shift, isTrue);
      expect(PingPoint.fromJson({'lat': 1, 'lng': 2, 'at': '2026-12-25T00:00:00Z'}).shift, isFalse); // an older queue
    });

    test('shift points are queued offline and replayed in order', () async {
      SharedPreferences.setMockInitialValues({});
      final q = PingQueue(storageKey: 'shift_q');
      for (var i = 0; i < 3; i++) {
        await q.add(PingPoint(lat: 25 + i / 1000, lng: 55, at: DateTime.utc(2026, 12, 25, 9, i), shift: true));
      }
      final reloaded = PingQueue(storageKey: 'shift_q');
      await reloaded.load();
      expect(reloaded.points.every((p) => p.shift), isTrue);
      final sent = <double>[];
      expect(await reloaded.flush((b) async => sent.addAll(b.map((p) => p.lat))), isTrue);
      expect(sent, [25.0, 25.001, 25.002]);
    });
  });

  group('GPS off / on', () {
    test('reports only changes; first reading reports only when already off', () {
      final h = GpsHealthState();
      expect(h.update(true), isNull);
      expect(h.update(true), isNull);
      expect(h.update(false), false);
      expect(h.update(false), isNull);
      expect(h.update(true), true);
      final startedOff = GpsHealthState();
      expect(startedOff.update(false), false);
    });

    test('reports wait on the phone while offline and go in order when back', () async {
      SharedPreferences.setMockInitialValues({});
      final q = HealthQueue(storageKey: 'h1');
      await q.add(HealthReport(gpsOn: false, reason: 'LOCATION_SERVICE_OFF', at: DateTime.utc(2026, 12, 25, 9)));
      await q.add(HealthReport(gpsOn: true, at: DateTime.utc(2026, 12, 25, 9, 5)));
      // offline: nothing sent, everything kept
      expect(await q.flush((r) async => SendVerdict.keep), isFalse);
      expect(q.pending.value, 2);
      // app restarted meanwhile
      final again = HealthQueue(storageKey: 'h1');
      await again.load();
      final sent = <bool>[];
      expect(await again.flush((r) async {
        sent.add(r.gpsOn);
        return SendVerdict.delivered;
      }), isTrue);
      expect(sent, [false, true]);
      expect(again.pending.value, 0);
    });

    test('a refused report is dropped, an unreachable server keeps it, and the queue is capped', () async {
      SharedPreferences.setMockInitialValues({});
      final q = HealthQueue(storageKey: 'h2', maxItems: 3);
      for (var i = 0; i < 5; i++) {
        await q.add(HealthReport(gpsOn: i.isEven, at: DateTime.utc(2026, 12, 25, 9, i)));
      }
      expect(q.items.length, 3);
      await q.flush((r) async => SendVerdict.drop);
      expect(q.items, isEmpty);
    });

    test('POST /me/health sends gpsOn and the reason', () async {
      late String body;
      await _api(MockClient((req) async {
        body = req.body;
        return http.Response('', 204);
      })).health(gpsOn: false, reason: 'LOCATION_SERVICE_OFF');
      expect(jsonDecode(body), {'gpsOn': false, 'reason': 'LOCATION_SERVICE_OFF'});
    });
  });

  group('SOS', () {
    test('hold logic: 2 s needed, progress 0..1', () {
      expect(sosHoldReached(const Duration(milliseconds: 1999)), isFalse);
      expect(sosHoldReached(const Duration(seconds: 2)), isTrue);
      expect(sosHoldProgress(const Duration(seconds: 1)), 0.5);
      expect(sosHoldProgress(const Duration(seconds: 9)), 1);
    });

    test('shown on a shift or a visit unless the server switched it off (or the server is old)', () {
      expect(sosAvailable(onShift: true, onVisit: false, sosEnabled: true, legacy: false), isTrue);
      expect(sosAvailable(onShift: false, onVisit: true, sosEnabled: true, legacy: false), isTrue);
      expect(sosAvailable(onShift: false, onVisit: false, sosEnabled: true, legacy: false), isFalse);
      expect(sosAvailable(onShift: true, onVisit: true, sosEnabled: false, legacy: false), isFalse);
    });

    Widget host(Widget child, {String lang = 'en'}) => MaterialApp(
          locale: Locale(lang),
          supportedLocales: const [Locale('en'), Locale('ar')],
          localizationsDelegates: [GlobalMaterialLocalizations.delegate, GlobalWidgetsLocalizations.delegate, GlobalCupertinoLocalizations.delegate],
          home: Scaffold(body: Center(child: child)),
        );

    testWidgets('a short press or a tap does nothing; holding 2 s fires once', (t) async {
      var fired = 0;
      await t.pumpWidget(host(SosHoldButton(onHeld: () => fired++)));
      final center = t.getCenter(find.byKey(const ValueKey('sos-hold')));
      await t.tap(find.byKey(const ValueKey('sos-hold')));
      await t.pump(const Duration(seconds: 3));
      expect(fired, 0);
      var g = await t.startGesture(center);
      await t.pump(); // the ticker starts on the first frame
      await t.pump(const Duration(milliseconds: 1500));
      await g.up();
      await t.pump(const Duration(seconds: 3));
      expect(fired, 0);
      g = await t.startGesture(center);
      await t.pump();
      await t.pump(const Duration(milliseconds: 2100));
      await g.up();
      await t.pump(const Duration(seconds: 3));
      expect(fired, 1);
    });

    testWidgets('the confirm sheet sends only from its red button, with the note; cancel returns null', (t) async {
      String? result = 'unset';
      await t.pumpWidget(host(Builder(
        builder: (ctx) => TextButton(onPressed: () async => result = await showSosConfirm(ctx), child: const Text('open')),
      )));
      await t.tap(find.text('open'));
      await t.pumpAndSettle();
      expect(find.text('Send an SOS?'), findsOneWidget);
      await t.enterText(find.byType(TextField), 'Man is aggressive');
      await t.tap(find.byKey(const ValueKey('sos-send')));
      await t.pumpAndSettle();
      expect(result, 'Man is aggressive');
      await t.tap(find.text('open'));
      await t.pumpAndSettle();
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(result, isNull);
    });

    test('POST /me/sos sends the position and the note, returns the alert id', () async {
      late Map<String, dynamic> body;
      final id = await _api(MockClient((req) async {
        body = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response(jsonEncode({'ok': true, 'alertId': 31}), 200);
      })).sos(lat: 25.1, lng: 55.2, accuracyM: 9, note: ' help ');
      expect(id, 31);
      expect(body, {'lat': 25.1, 'lng': 55.2, 'accuracyM': 9.0, 'note': 'help'});
    });

    test('offline SOS is kept (also after a restart) and retried until it goes; a refusal drops it with the reason', () async {
      SharedPreferences.setMockInitialValues({});
      final store = SosStore(storageKey: 'sos1');
      await store.save(PendingSos(lat: 25, lng: 55, accuracyM: 7, note: 'x', at: DateTime.utc(2026, 12, 25, 9)));
      expect(await store.flush((p) async => SendVerdict.keep), isFalse);
      expect(store.pending.value, isNotNull);
      final restarted = SosStore(storageKey: 'sos1');
      await restarted.load();
      expect(restarted.pending.value!.note, 'x');
      var sentLat = 0.0;
      expect(await restarted.flush((p) async {
        sentLat = p.lat;
        return SendVerdict.delivered;
      }), isTrue);
      expect(sentLat, 25);
      expect(restarted.pending.value, isNull);

      await restarted.save(PendingSos(lat: 1, lng: 2, at: DateTime.utc(2026)));
      expect(await restarted.flush((p) async => throw Exception('SOS is turned off')), isFalse);
      expect(restarted.pending.value, isNull);
      expect(restarted.lastRejection.value, contains('SOS is turned off'));
    });
  });

  group('reminder and History', () {
    test('reminder comes at 80% of the maximum shift length', () {
      final start = DateTime(2026, 12, 25, 8);
      expect(reminderOffset(10), const Duration(hours: 8));
      expect(reminderDelay(start, 10, DateTime(2026, 12, 25, 10)), const Duration(hours: 6));
      expect(reminderDelay(start, 10, DateTime(2026, 12, 25, 17)), Duration.zero);
      expect(reminderHours(start, DateTime(2026, 12, 25, 16)), '8');
      expect(reminderHours(start, DateTime(2026, 12, 25, 16, 30)), '8.5');
    });

    test('shift hours per day and the place timeline in time order', () {
      final shifts = [
        SvShift(
            id: 1,
            startedAt: DateTime(2026, 12, 24, 8),
            endedAt: DateTime(2026, 12, 24, 16, 30),
            minutesOnDuty: 500,
            places: [
              SvShiftPlace(name: 'Mall', from: DateTime(2026, 12, 24, 9), to: DateTime(2026, 12, 24, 11)),
              SvShiftPlace(from: DateTime(2026, 12, 24, 8, 30), to: DateTime(2026, 12, 24, 9)),
            ]),
        SvShift(id: 2, startedAt: DateTime(2026, 12, 24, 18), endedAt: DateTime(2026, 12, 24, 19), minutesOnDuty: 60),
      ];
      final days = shiftsByDay(shifts);
      final day = days[DateTime(2026, 12, 24)]!;
      expect(day.minutes(), 560);
      expect(day.places.map((p) => p.name), [null, 'Mall']); // earliest first; null = Unknown location
    });

    test('the server may send shifts beside the visits; without them History shows visits only', () async {
      final withShifts = _api(MockClient((_) async => http.Response(
          jsonEncode({
            'items': [
              {'id': 1, 'propertyId': 1, 'propertyName': 'Mall', 'checkInAt': '2026-12-24T05:00:00Z', 'checkOutAt': '2026-12-24T06:00:00Z'}
            ],
            'shifts': [
              {
                'id': 3,
                'startedAt': '2026-12-24T04:00:00Z',
                'endedAt': '2026-12-24T12:00:00Z',
                'minutesOnDuty': 480,
                'places': [
                  {'propertyName': 'Mall', 'from': '2026-12-24T05:00:00Z', 'to': '2026-12-24T06:00:00Z'},
                  {'from': '2026-12-24T06:00:00Z', 'to': '2026-12-24T07:00:00Z'}
                ]
              }
            ]
          }),
          200)));
      expect((await withShifts.visits(DateTime(2026, 12, 24), DateTime(2026, 12, 24))).length, 1);
      expect(withShifts.lastShifts.single.durationMinutes(), 480);
      expect(withShifts.lastShifts.single.places.map((p) => p.name), ['Mall', null]);

      final plain = _api(MockClient((_) async => http.Response(jsonEncode([]), 200)));
      await plain.visits(DateTime(2026, 12, 24), DateTime(2026, 12, 24));
      expect(plain.lastShifts, isEmpty);
    });

    testWidgets('shift hours and places render (Arabic too)', (t) async {
      final day = ShiftDay(DateTime(2026, 12, 24), [
        SvShift(
            id: 1,
            startedAt: DateTime(2026, 12, 24, 8),
            endedAt: DateTime(2026, 12, 24, 16),
            minutesOnDuty: 480,
            places: [SvShiftPlace(name: 'Mall', from: DateTime(2026, 12, 24, 9), to: DateTime(2026, 12, 24, 11)), SvShiftPlace(from: DateTime(2026, 12, 24, 11))])
      ]);
      for (final lang in ['en', 'ar']) {
        await t.pumpWidget(MaterialApp(
          locale: Locale(lang),
          supportedLocales: const [Locale('en'), Locale('ar')],
          localizationsDelegates: [GlobalMaterialLocalizations.delegate, GlobalWidgetsLocalizations.delegate, GlobalCupertinoLocalizations.delegate],
          home: Scaffold(body: ShiftDayLine(day: day)),
        ));
        await t.pumpAndSettle();
        expect(find.text('Mall'), findsOneWidget);
        expect(find.text(lang == 'en' ? 'Unknown location' : 'موقع غير معروف'), findsOneWidget);
        expect(find.text(lang == 'en' ? 'Shift hours' : 'ساعات الوردية'), findsOneWidget);
      }
    });

    test('the live clock and the place line', () {
      expect(shiftClock(const Duration(hours: 2, minutes: 5, seconds: 9)), '2:05:09');
      expect(shiftClock(const Duration(seconds: -4)), '0:00:00');
    });
  });

  test('Arabic keeps the placeholders of every new string', () {
    LocaleController.locale.value = const Locale('ar');
    expect(trNow('Your shift has been on for {h} hours - end it if you are done.', {'h': 8}), contains('8'));
    expect(trNow('ValetFusion - shift in progress'), contains('ValetFusion'));
    LocaleController.locale.value = null;
  });
}

/// Stand-in for the old-server adapter.
class _Legacy extends SupervisionApi {
  @override
  bool get isLegacy => true;
  @override
  Future<SvMe> me() => throw UnimplementedError();
  @override
  Future<SvVisit> checkIn(int propertyId, {required double lat, required double lng, double? accuracyM, String? selfiePath, DateTime? at}) =>
      throw UnimplementedError();
  @override
  Future<SvVisit> checkOut({double? lat, double? lng, double? accuracyM, Map<String, bool>? checklist, String? notes}) => throw UnimplementedError();
  @override
  Future<void> ping(PingPoint p) async {}
  @override
  Future<void> pings(List<PingPoint> batch) async {}
  @override
  Future<List<SvVisit>> visits(DateTime from, DateTime to) async => [];
}
