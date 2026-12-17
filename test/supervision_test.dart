// Supervisor app logic without a phone or server: distance / inside-radius, sorting properties by
// distance, the offline ping queue (persisted, replayed in order, rejected batches dropped), the
// new-vs-old API detection, the status card state and tenantless-supervisor login rules.
import 'dart:convert';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_localizations/flutter_localizations.dart' hide GlobalMaterialLocalizations, GlobalCupertinoLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:fs_valetfusion/l10n/app_strings.dart';
import 'package:fs_valetfusion/l10n/staff/ar_supervisor.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fs_valetfusion/pages/supervisor_history_page.dart';
import 'package:fs_valetfusion/pages/supervisor_home_page.dart';
import 'package:fs_valetfusion/services/authentication_service.dart';
import 'package:fs_valetfusion/services/supervision_api.dart';
import 'package:fs_valetfusion/services/supervision_location.dart';
import 'package:fs_valetfusion/services/supervision_models.dart';
import 'package:fs_valetfusion/services/supervision_ping_queue.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeLegacy extends SupervisionApi {
  @override
  bool get isLegacy => true;
  @override
  Future<SvMe> me() async => const SvMe(person: SvPerson(id: 0, firstName: 'Old', lastName: ''), properties: [], settings: SvSettings());
  @override
  Future<SvVisit> checkIn(int propertyId, {required double lat, required double lng, double? accuracyM, String? selfiePath, DateTime? at}) =>
      throw UnimplementedError();
  @override
  Future<SvVisit> checkOut({double? lat, double? lng, double? accuracyM, Map<String, bool>? checklist, String? notes}) =>
      throw UnimplementedError();
  @override
  Future<void> ping(PingPoint p) async {}
  @override
  Future<void> pings(List<PingPoint> batch) async {}
  @override
  Future<List<SvVisit>> visits(DateTime from, DateTime to) async => [];
}

const _meJson = {
  'person': {'id': 7, 'firstName': 'Sara', 'lastName': 'Ali', 'designation': 'Area supervisor', 'groupName': 'North'},
  'properties': [
    {'id': 1, 'name': 'Mall', 'client': 'ACME', 'address': 'Main St', 'lat': 25.2, 'lng': 55.3, 'radiusM': 150, 'openTime': '08:00:00', 'closeTime': '22:00'},
  ],
  'openVisit': {'id': 9, 'propertyId': 1, 'propertyName': 'Mall', 'checkInAt': '2026-12-17T04:02:00'},
  'settings': {'pingIntervalSec': 30, 'requireOnSiteCheckIn': false},
};

PingPoint _pt(int i) => PingPoint(lat: 25 + i / 1000, lng: 55, accuracyM: 10, at: DateTime.utc(2026, 12, 17, 8, i));

void main() {
  group('distance and radius', () {
    test('haversine matches known distances', () {
      expect(distanceMeters(25.2, 55.3, 25.2, 55.3), 0);
      // 0.001 deg latitude ~ 111.2 m
      expect(distanceMeters(25.0, 55.0, 25.001, 55.0), closeTo(111.2, 0.5));
      // Dubai -> Abu Dhabi roughly 120-130 km
      expect(distanceMeters(25.2048, 55.2708, 24.4539, 54.3773) / 1000, inInclusiveRange(115, 135));
    });

    test('inside radius includes the edge, unknown is outside', () {
      expect(isInsideRadius(149.9, 150), isTrue);
      expect(isInsideRadius(150, 150), isTrue);
      expect(isInsideRadius(150.1, 150), isFalse);
      expect(isInsideRadius(null, 150), isFalse);
    });

    test('distance to a property without a position is unknown', () {
      const p = SvProperty(id: 1, name: 'X');
      expect(distanceToProperty(p, 25, 55), isNull);
      const q = SvProperty(id: 2, name: 'Y', lat: 25, lng: 55);
      expect(distanceToProperty(q, null, null), isNull);
      expect(distanceToProperty(q, 25, 55), 0);
    });
  });

  group('sorting by distance', () {
    const far = SvProperty(id: 1, name: 'Far', lat: 25.1, lng: 55.0);
    const near = SvProperty(id: 2, name: 'Near', lat: 25.001, lng: 55.0);
    const noPos = SvProperty(id: 3, name: 'Alpha (no position)');
    const mid = SvProperty(id: 4, name: 'Mid', lat: 25.01, lng: 55.0);

    test('nearest first, unknown distances last, nearest preselected', () {
      final sorted = sortByDistance([far, noPos, mid, near], 25.0, 55.0);
      expect(sorted.map((e) => e.property.id), [2, 4, 1, 3]);
      expect(sorted.first.inside, isTrue); // ~111 m within default 200 m
      expect(sorted[1].inside, isFalse);
      expect(nearestProperty(sorted)!.id, 2);
    });

    test('without a position the list is alphabetical', () {
      final sorted = sortByDistance([far, near, noPos, mid], null, null);
      expect(sorted.map((e) => e.property.name), ['Alpha (no position)', 'Far', 'Mid', 'Near']);
      expect(nearestProperty(const []), isNull);
    });
  });

  group('offline ping queue', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('points persist across a restart', () async {
      final q = PingQueue();
      await q.add(_pt(1));
      await q.add(_pt(2));
      expect(q.pending.value, 2);

      final reopened = PingQueue();
      await reopened.load();
      expect(reopened.pending.value, 2);
      expect(reopened.points.first.at, DateTime.utc(2026, 12, 17, 8, 1));
      expect(reopened.points.last.lat, closeTo(25.002, 1e-9));
    });

    test('replay sends in order and in batches, then empties', () async {
      final q = PingQueue(batchSize: 2);
      for (var i = 0; i < 5; i++) {
        await q.add(_pt(i));
      }
      final sent = <List<int>>[];
      final empty = await q.flush((batch) async => sent.add(batch.map((p) => p.at.minute).toList()));
      expect(empty, isTrue);
      expect(sent, [
        [0, 1],
        [2, 3],
        [4]
      ]);
      expect(q.pending.value, 0);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('vf_supervision_pings'), isNull);
    });

    test('network failure keeps everything; later replay succeeds', () async {
      final q = PingQueue(batchSize: 2);
      for (var i = 0; i < 3; i++) {
        await q.add(_pt(i));
      }
      var calls = 0;
      final first = await q.flush((batch) async {
        calls++;
        if (calls == 2) throw const PingSendException(PingSendFailure.network, 'offline');
      });
      expect(first, isFalse);
      expect(q.pending.value, 1); // first batch went, the second stayed
      final reopened = PingQueue();
      await reopened.load();
      expect(reopened.points.single.at.minute, 2);
      expect(await reopened.flush((_) async {}), isTrue);
    });

    test('a refused batch is dropped, a server error is kept', () async {
      final q = PingQueue(batchSize: 1);
      await q.add(_pt(1));
      await q.add(_pt(2));
      await q.flush((batch) async {
        if (batch.first.at.minute == 1) throw const PingSendException(PingSendFailure.rejected, 'Not checked in');
        throw const PingSendException(PingSendFailure.server, 'HTTP 500');
      });
      expect(q.points.map((p) => p.at.minute), [2]);
    });

    test('the queue is capped, oldest points go first', () async {
      final q = PingQueue(maxPoints: 3);
      for (var i = 0; i < 5; i++) {
        await q.add(_pt(i));
      }
      expect(q.points.map((p) => p.at.minute), [2, 3, 4]);
    });

    test('ping JSON carries time in UTC and skips missing fields', () {
      final j = PingPoint(lat: 1, lng: 2, at: DateTime.utc(2026, 1, 2, 3, 4, 5)).toJson();
      expect(j, {'lat': 1.0, 'lng': 2.0, 'at': '2026-01-02T03:04:05.000Z'});
    });
  });

  group('API detection and fallback', () {
    test('status codes', () {
      expect(flavorForStatus(200), SupervisionFlavor.v2);
      expect(flavorForStatus(404), SupervisionFlavor.legacy);
      expect(flavorForStatus(401), isNull);
      expect(flavorForStatus(403), isNull);
      expect(flavorForStatus(500), isNull);
    });

    SupervisionApiResolver resolver(MockClient c) =>
        SupervisionApiResolver(client: c, token: () async => 'tok', apiBase: 'https://x/api', legacyFactory: _FakeLegacy.new);

    test('200 on /supervision/me -> new API, /me reused, token sent', () async {
      final seen = <String>[];
      final r = resolver(MockClient((req) async {
        seen.add('${req.method} ${req.url.path} ${req.headers['Authorization']}');
        return http.Response(jsonEncode(_meJson), 200);
      }));
      final (api, me) = await r.resolve();
      expect(api, isA<SupervisionV2Api>());
      expect(api.isLegacy, isFalse);
      expect(me!.person.fullName, 'Sara Ali');
      expect(me.settings.requireOnSiteCheckIn, isFalse);
      expect(me.openVisit!.propertyName, 'Mall');
      expect(me.properties.single.hours, '08:00 - 22:00');
      expect(seen, ['GET /api/v1/supervision/me Bearer tok']);
      // Detected once per session.
      final (again, probe) = await r.resolve();
      expect(identical(again, api), isTrue);
      expect(probe, isNull);
      expect(seen.length, 1);
    });

    test('404 -> old API', () async {
      final r = resolver(MockClient((_) async => http.Response('{"error":"Not Found"}', 404)));
      final (api, me) = await r.resolve();
      expect(api.isLegacy, isTrue);
      expect(api.supportsBatchReplay, isFalse);
      expect(me, isNull);
    });

    test('other errors are thrown and asked again next time', () async {
      var code = 503;
      final r = resolver(MockClient((_) async => http.Response(code == 200 ? jsonEncode(_meJson) : '{"message":"Down"}', code)));
      await expectLater(r.resolve(), throwsA(anything));
      expect(r.current, isNull); // not locked into the old flow by an outage
      code = 200;
      expect((await r.resolve()).$1.isLegacy, isFalse);
    });

    test('new API ping errors are classified for the queue', () async {
      Future<PingSendFailure?> kind(int status) async {
        final api = SupervisionV2Api(
            client: MockClient((_) async => http.Response('{"message":"x"}', status)), token: () async => 't', baseUrl: 'https://x');
        try {
          await api.ping(_pt(1));
          return null;
        } on PingSendException catch (e) {
          return e.kind;
        }
      }

      expect(await kind(200), isNull);
      expect(await kind(400), PingSendFailure.rejected);
      expect(await kind(409), PingSendFailure.rejected);
      expect(await kind(401), PingSendFailure.server);
      expect(await kind(502), PingSendFailure.server);

      final offline = SupervisionV2Api(
          client: MockClient((_) async => throw http.ClientException('no route')), token: () async => 't', baseUrl: 'https://x');
      await expectLater(offline.ping(_pt(1)),
          throwsA(isA<PingSendException>().having((e) => e.kind, 'kind', PingSendFailure.network)));
    });

    test('replay posts the array to /me/pings and visits use a date range', () async {
      final calls = <String>[];
      final api = SupervisionV2Api(
        client: MockClient((req) async {
          calls.add('${req.method} ${req.url}');
          if (req.method == 'POST') {
            expect((jsonDecode(req.body) as List).length, 2);
            return http.Response('', 204);
          }
          return http.Response(jsonEncode([
            {'id': 1, 'propertyId': 1, 'propertyName': 'Mall', 'checkInAt': '2026-12-17T04:00:00', 'checkOutAt': '2026-12-17T06:30:00', 'minutesOnSite': 140, 'minutesOutside': 10}
          ]), 200);
        }),
        token: () async => 't',
        baseUrl: 'https://x/api/v1/supervision',
      );
      await api.pings([_pt(1), _pt(2)]);
      final v = await api.visits(DateTime(2026, 12, 11), DateTime(2026, 12, 17));
      expect(calls, [
        'POST https://x/api/v1/supervision/me/pings',
        'GET https://x/api/v1/supervision/me/visits?from=2026-12-11&to=2026-12-17',
      ]);
      expect(v.single.durationMinutes(), 150);
      expect(v.single.minutesOutside, 10);
    });
  });

  group('screen logic', () {
    const mall = SvProperty(id: 1, name: 'Mall', lat: 25.0, lng: 55.0, radiusM: 100);

    test('status card state', () {
      expect(dutyStateFor(checkedIn: false, gpsOk: true), DutyState.offDuty);
      expect(dutyStateFor(checkedIn: true, property: mall, lat: 25.0005, lng: 55.0, gpsOk: true), DutyState.onSite);
      expect(dutyStateFor(checkedIn: true, property: mall, lat: 25.003, lng: 55.0, gpsOk: true), DutyState.outside);
      expect(dutyStateFor(checkedIn: true, property: mall, lat: 25.0, lng: 55.0, gpsOk: false), DutyState.noGps);
      expect(dutyStateFor(checkedIn: true, property: const SvProperty(id: 2, name: 'X'), lat: 25, lng: 55, gpsOk: true),
          DutyState.checkedInUnknown);
    });

    test('fresh fix picker keeps the most accurate and stops at 100 m', () {
      final picker = FixPicker<double>(accuracyOf: (a) => a);
      expect(picker.offer(450), isFalse);
      expect(picker.offer(600), isFalse);
      expect(picker.best, 450);
      expect(picker.offer(80), isTrue);
      expect(picker.best, 80);
    });

    test('fresh fix returns the best reading when 100 m is never reached', () async {
      final fix = await freshFix<double>(
        source: Stream.fromIterable([300.0, 150.0, 220.0]),
        accuracyOf: (a) => a,
        maxWait: const Duration(milliseconds: 50),
      );
      expect(fix, 150);
      final quick = await freshFix<double>(source: Stream.fromIterable([300.0, 40.0, 10.0]), accuracyOf: (a) => a);
      expect(quick, 40);
    });

    test('history groups by day, newest first', () {
      SvVisit v(int day, int hour) => SvVisit(id: day * 100 + hour, propertyId: 1, propertyName: 'P', checkInAt: DateTime(2026, 12, day, hour));
      final g = groupVisitsByDay([v(15, 9), v(17, 8), v(15, 14), v(17, 12)]);
      expect(g.map((e) => e.key.day), [17, 15]);
      expect(g.first.value.map((e) => e.checkInAt.hour), [12, 8]);
    });

    test('tenantless supervisors skip the location check and the company plan', () {
      expect(AuthenticationService.isTenantlessSupervisor(['SUPERVISOR'], 5), isTrue);
      expect(AuthenticationService.isTenantlessSupervisor(['SUPERVISOR', 'DRIVER'], 0), isTrue);
      expect(AuthenticationService.isTenantlessSupervisor(['SUPERVISOR', 'DRIVER'], 5), isFalse);
      expect(AuthenticationService.isTenantlessSupervisor(['DRIVER'], 0), isFalse);
      expect(AuthenticationService.loadsCompanyPlan(['SUPERVISOR'], 0), isFalse);
      expect(AuthenticationService.loadsCompanyPlan(['DRIVER'], 5), isTrue);
      expect(AuthenticationService.loadsCompanyPlan(['CUSTOMER'], 5), isFalse);
    });

    test('server times without a zone are UTC', () {
      final t = parseServerTime('2026-12-17T04:02:00')!;
      expect(t.toUtc(), DateTime.utc(2026, 12, 17, 4, 2));
      expect(parseServerTime('2026-12-17T04:02:00Z')!.toUtc(), DateTime.utc(2026, 12, 17, 4, 2));
      expect(parseServerTime(null), isNull);
    });
  });

  group('Arabic', () {
    test('the Arabic keeps every placeholder', () {
      final placeholder = RegExp(r'\{(\w+)\}');
      arSupervisor.forEach((en, ar) {
        final want = placeholder.allMatches(en).map((m) => m.group(1)).toSet();
        final got = placeholder.allMatches(ar).map((m) => m.group(1)).toSet();
        expect(got, want, reason: en);
      });
    });

    test('the Android notification follows the chosen language', () {
      LocaleController.locale.value = const Locale('ar');
      expect(trNow('ValetFusion - checked in at {property}', {'property': 'Mall'}), 'ValetFusion - مسجّل الحضور في Mall');
      LocaleController.locale.value = null;
      expect(trNow('ValetFusion - checked in at {property}', {'property': 'Mall'}), 'ValetFusion - checked in at Mall');
    });

    testWidgets('a visit renders right-to-left in Arabic', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final visit = SvVisit(
          id: 1, propertyId: 1, propertyName: 'Mall', checkInAt: DateTime(2026, 12, 17, 8, 2), checkOutAt: DateTime(2026, 12, 17, 10, 32), minutesOnSite: 140, minutesOutside: 10);
      await tester.pumpWidget(MaterialApp(
        locale: const Locale('ar'),
        supportedLocales: const [Locale('en'), Locale('ar')],
        localizationsDelegates: [GlobalMaterialLocalizations.delegate, GlobalWidgetsLocalizations.delegate, GlobalCupertinoLocalizations.delegate],
        home: Scaffold(body: SupervisorVisitTile(visit: visit)),
      ));
      await tester.pumpAndSettle();
      expect(Directionality.of(tester.element(find.text('Mall'))), TextDirection.rtl);
      expect(find.textContaining('في الموقع'), findsOneWidget);
      expect(find.textContaining('خارج الموقع'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
