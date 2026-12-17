// Supervisor app v2 (1.3.21) without a phone or server: check-in photo decisions, the break clock,
// the left-site trigger (server rule + grace + hysteresis), search / area filter / sort over 120
// properties, the arrival suggestion, the queued check-in with its photo (stored, replayed,
// multipart), push payload routing, the new /me fields, month totals, links, and that every
// supervisor string has Arabic and lays out right-to-left with large text.
import 'dart:convert';
import 'dart:io';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_localizations/flutter_localizations.dart' hide GlobalMaterialLocalizations, GlobalCupertinoLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:fs_valetfusion/components/supervisor/sv_break_notes.dart';
import 'package:fs_valetfusion/components/supervisor/sv_ui.dart';
import 'package:fs_valetfusion/l10n/app_strings.dart';
import 'package:fs_valetfusion/pages/supervisor_home_page.dart' show dutyStateFor, DutyState;
import 'package:fs_valetfusion/services/notification_service.dart' show AppAlert;
import 'package:fs_valetfusion/services/supervision_api.dart';
import 'package:fs_valetfusion/services/supervision_checkin_queue.dart';
import 'package:fs_valetfusion/services/supervision_logic.dart';
import 'package:fs_valetfusion/services/supervision_models.dart';
import 'package:fs_valetfusion/services/supervisor_tracker.dart' show LeftSiteStatus, SvBreak;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _origin = (lat: 25.0, lng: 55.0);

/// 120 properties in 6 areas, spread north of the origin (property i is ~ i * 111 m away).
List<SvProperty> _many() => List.generate(120, (i) {
      final areas = ['Marina', 'Downtown', 'Deira', 'JLT', 'Business Bay', 'Al Barsha'];
      return SvProperty(
        id: i + 1,
        name: 'Site ${(120 - i).toString().padLeft(3, '0')}',
        client: i.isEven ? 'ACME' : 'Globex',
        address: '${i + 1} Street',
        area: areas[i % areas.length],
        lat: _origin.lat + (i + 1) / 1000,
        lng: _origin.lng,
        radiusM: 100,
      );
    });

void main() {
  // -------------------------------------------------------------------------------------------
  group('check-in photo', () {
    test('mode follows settings; the old server takes no photo', () {
      expect(selfieModeFor(const SvSettings(requireSelfie: true), legacy: false), SelfieMode.required);
      expect(selfieModeFor(const SvSettings(), legacy: false), SelfieMode.optional);
      expect(selfieModeFor(const SvSettings(requireSelfie: true), legacy: true), SelfieMode.off);
    });

    test('required: camera first, no check-in without a photo', () {
      expect(selfieNeeded(SelfieMode.required, hasPhoto: false), isTrue);
      expect(selfieNeeded(SelfieMode.required, hasPhoto: true), isFalse);
      expect(canSendCheckIn(SelfieMode.required, hasPhoto: false), isFalse); // camera cancelled
      expect(canSendCheckIn(SelfieMode.required, hasPhoto: true), isTrue);
    });

    test('optional: never blocks, the added photo goes along', () {
      expect(selfieNeeded(SelfieMode.optional, hasPhoto: false), isFalse);
      expect(canSendCheckIn(SelfieMode.optional, hasPhoto: false), isTrue);
      expect(selfieToSend(SelfieMode.optional, '/p.jpg'), '/p.jpg');
      expect(selfieToSend(SelfieMode.off, '/p.jpg'), isNull);
      expect(canSendCheckIn(SelfieMode.off, hasPhoto: false), isTrue);
    });

    test('compression size and square crop', () {
      expect(fitWithin(4032, 3024, 1280), (width: 1280, height: 960));
      expect(fitWithin(3024, 4032, 1280), (width: 960, height: 1280));
      expect(fitWithin(800, 600, 1280), (width: 800, height: 600)); // never enlarged
      expect(centerSquare(4000, 3000), (left: 500, top: 0, side: 3000));
      expect(centerSquare(3000, 4000), (left: 0, top: 500, side: 3000));
    });
  });

  // -------------------------------------------------------------------------------------------
  group('break clock', () {
    final start = DateTime(2026, 12, 18, 13, 0);
    const clock30 = Duration(minutes: 1);

    test('warning comes a fifth before the limit, 1 to 5 minutes', () {
      expect(BreakClock(startedAt: start, maxMin: 30).warnBeforeMin, 5);
      expect(BreakClock(startedAt: start, maxMin: 60).warnBeforeMin, 5);
      expect(BreakClock(startedAt: start, maxMin: 10).warnBeforeMin, 2);
      expect(BreakClock(startedAt: start, maxMin: 3).warnBeforeMin, 1);
    });

    test('running -> near end -> over', () {
      final c = BreakClock(startedAt: start, maxMin: 30);
      expect(c.phase(start), BreakPhase.running);
      expect(c.phase(start.add(const Duration(minutes: 24, seconds: 59))), BreakPhase.running);
      expect(c.phase(start.add(const Duration(minutes: 25))), BreakPhase.nearEnd);
      expect(c.phase(start.add(const Duration(minutes: 29, seconds: 59))), BreakPhase.nearEnd);
      expect(c.phase(start.add(const Duration(minutes: 30))), BreakPhase.over);
      expect(c.remaining(start.add(const Duration(minutes: 32))), -const Duration(minutes: 2));
      expect(c.progress(start.add(const Duration(minutes: 15))), closeTo(0.5, 1e-9));
      expect(c.progress(start.add(const Duration(minutes: 45))), 1.0);
      expect(svClock(c.elapsed(start.add(clock30 * 12 + const Duration(seconds: 5)))), '12:05');
    });

    test('clock before the start (phone clock behind) shows zero; no limit never warns', () {
      final c = BreakClock(startedAt: start, maxMin: 0);
      expect(c.elapsed(start.subtract(const Duration(minutes: 1))), Duration.zero);
      expect(c.phase(start.add(const Duration(hours: 5))), BreakPhase.running);
      expect(c.progress(start.add(const Duration(hours: 5))), 0);
    });
  });

  // -------------------------------------------------------------------------------------------
  group('left the property', () {
    test('a point is outside beyond radius + max(accuracy, 25 m)', () {
      expect(isOutsidePoint(125, 100, 10), isFalse);
      expect(isOutsidePoint(125.1, 100, 10), isTrue);
      expect(isOutsidePoint(125.1, 100, null), isTrue);
      expect(isOutsidePoint(155, 100, 60), isFalse); // poor fix: 60 m allowance
      expect(isOutsidePoint(161, 100, 60), isTrue);
    });

    test('two outside points in a row confirm it, from the first of them', () {
      final d = LeftSiteDetector();
      final t0 = DateTime(2026, 12, 18, 10);
      expect(d.add(distanceM: 400, radiusM: 100, accuracyM: 10, at: t0), isFalse); // one stray fix
      expect(d.add(distanceM: 50, radiusM: 100, accuracyM: 10, at: t0.add(const Duration(seconds: 10))), isFalse);
      expect(d.add(distanceM: 300, radiusM: 100, accuracyM: 10, at: t0.add(const Duration(seconds: 20))), isFalse);
      expect(d.add(distanceM: 320, radiusM: 100, accuracyM: 10, at: t0.add(const Duration(seconds: 30))), isTrue);
      expect(d.outsideSince, t0.add(const Duration(seconds: 20)));
      expect(d.lastDistanceM, 320);
    });

    test('grace period counts from leaving', () {
      final d = LeftSiteDetector();
      final t0 = DateTime(2026, 12, 18, 10);
      d.add(distanceM: 300, radiusM: 100, accuracyM: 10, at: t0);
      d.add(distanceM: 300, radiusM: 100, accuracyM: 10, at: t0.add(const Duration(seconds: 10)));
      expect(d.graceOver(t0.add(const Duration(minutes: 4, seconds: 59)), 5), isFalse);
      expect(d.graceOver(t0.add(const Duration(minutes: 5)), 5), isTrue);
      expect(d.graceOver(t0, 0), isTrue);
    });

    test('hysteresis: one inside fix keeps it, two clear it', () {
      final d = LeftSiteDetector();
      final t0 = DateTime(2026, 12, 18, 10);
      d.add(distanceM: 300, radiusM: 100, accuracyM: 10, at: t0);
      d.add(distanceM: 300, radiusM: 100, accuracyM: 10, at: t0);
      expect(d.isOutside, isTrue);
      expect(d.add(distanceM: 80, radiusM: 100, accuracyM: 10, at: t0), isTrue);
      expect(d.add(distanceM: 300, radiusM: 100, accuracyM: 10, at: t0), isTrue); // still out, same episode
      expect(d.outsideSince, t0);
      d.add(distanceM: 80, radiusM: 100, accuracyM: 10, at: t0);
      expect(d.add(distanceM: 110, radiusM: 100, accuracyM: 10, at: t0), isFalse); // within the buffer counts as back
      expect(d.outsideSince, isNull);
      d.reset();
      expect(d.lastDistanceM, isNull);
    });

    test('banner shows after grace or on the server push, never on a break or snoozed', () {
      bool show({bool grace = false, bool server = false, bool brk = false, bool snoozed = false, bool checkedIn = true}) =>
          showLeftSiteBanner(checkedIn: checkedIn, onBreak: brk, localGraceOver: grace, serverAlert: server, snoozed: snoozed);
      expect(show(), isFalse);
      expect(show(grace: true), isTrue);
      expect(show(server: true), isTrue);
      expect(show(grace: true, brk: true), isFalse);
      expect(show(server: true, snoozed: true), isFalse);
      expect(show(grace: true, checkedIn: false), isFalse);

      final now = DateTime(2026, 12, 18, 10);
      final s = LeftSiteStatus(graceOver: true, distanceM: 320, snoozedUntil: now.add(const Duration(minutes: 10)));
      expect(s.visible(checkedIn: true, onBreak: false, now: now), isFalse);
      expect(s.visible(checkedIn: true, onBreak: false, now: now.add(const Duration(minutes: 11))), isTrue);
      expect(s.copyWith(clearSnooze: true).visible(checkedIn: true, onBreak: false, now: now), isTrue);
    });
  });

  // -------------------------------------------------------------------------------------------
  group('120 properties: search, area, sort, paging', () {
    final all = _many();

    test('distance sort (default): nearest first', () {
      final list = filterProperties(all, lat: _origin.lat, lng: _origin.lng);
      expect(list.length, 120);
      expect(list.first.property.id, 1);
      expect(list[1].property.id, 2);
      expect(list.last.property.id, 120);
      for (var i = 1; i < list.length; i++) {
        expect(list[i].distanceM! >= list[i - 1].distanceM!, isTrue);
      }
    });

    test('name sort: A to Z whatever the distance', () {
      final list = filterProperties(all, sort: PropertySort.name, lat: _origin.lat, lng: _origin.lng);
      expect(list.first.property.name, 'Site 001');
      expect(list.last.property.name, 'Site 120');
      expect(list.first.distanceM, isNotNull); // distance still shown
    });

    test('areas and area filter (case-insensitive)', () {
      expect(propertyAreas(all), ['Al Barsha', 'Business Bay', 'Deira', 'Downtown', 'JLT', 'Marina']);
      final marina = filterProperties(all, area: 'marina', lat: _origin.lat, lng: _origin.lng);
      expect(marina.length, 20);
      expect(marina.every((p) => p.property.area == 'Marina'), isTrue);
      expect(marina.first.property.id, 1);
    });

    test('search: every word, any of name / client / address / area', () {
      expect(filterProperties(all, query: 'site 007').single.property.name, 'Site 007');
      expect(filterProperties(all, query: 'GLOBEX').length, 60);
      expect(filterProperties(all, query: 'globex marina').length, 0); // Marina rows are all even -> ACME
      expect(filterProperties(all, query: 'acme marina', area: 'Marina').length, 20);
      expect(filterProperties(all, query: '  ').length, 120);
      expect(filterProperties(all, query: 'nowhere'), isEmpty);
    });

    test('only 20 drawn at first, pages of 20 after', () {
      expect(visibleCount(120, kPropertyPageSize), 20);
      expect(visibleCount(120, 40), 40);
      expect(visibleCount(120, 140), 120);
      expect(visibleCount(7, kPropertyPageSize), 7);
      expect(visibleCount(0, kPropertyPageSize), 0);
    });

    test('without GPS: unknown distances, name order', () {
      final list = filterProperties(all, area: 'JLT');
      expect(list.every((p) => p.distanceM == null), isTrue);
      final names = list.map((p) => p.property.name).toList();
      expect(names, [...names]..sort());
    });
  });

  // -------------------------------------------------------------------------------------------
  group('arrival suggestion', () {
    const mall = SvProperty(id: 1, name: 'Test Mall', lat: 25.0, lng: 55.0, radiusM: 150);
    const office = SvProperty(id: 2, name: 'Test Office', lat: 25.0009, lng: 55.0, radiusM: 50); // ~100 m away
    const big = SvProperty(id: 3, name: 'Big Park', lat: 25.002, lng: 55.0, radiusM: 400); // ~222 m, inside its radius

    test('nearest property whose radius we are in', () {
      expect(arrivalSuggestion([office, mall, big], lat: 25.0, lng: 55.0, checkedIn: false)!.id, 1);
      expect(arrivalSuggestion([office, big], lat: 25.0, lng: 55.0, checkedIn: false)!.id, 3); // office radius too small
      expect(arrivalSuggestion([office], lat: 25.0, lng: 55.0, checkedIn: false), isNull);
    });

    test('not while checked in, waiting to send, without GPS, or after "not now"', () {
      expect(arrivalSuggestion([mall], lat: 25.0, lng: 55.0, checkedIn: true), isNull);
      expect(arrivalSuggestion([mall], lat: 25.0, lng: 55.0, checkedIn: false, pendingCheckIn: true), isNull);
      expect(arrivalSuggestion([mall], lat: null, lng: null, checkedIn: false), isNull);
      expect(arrivalSuggestion([mall, big], lat: 25.0, lng: 55.0, checkedIn: false, dismissed: {1})!.id, 3);
    });
  });

  // -------------------------------------------------------------------------------------------
  group('queued check-in with photo', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    final p = PendingCheckIn(
      propertyId: 4,
      propertyName: 'Test Mall',
      lat: 25.1,
      lng: 55.2,
      accuracyM: 12.5,
      at: DateTime.utc(2026, 12, 18, 6, 30),
      selfiePath: '/data/app/supervision_photos/checkin_1.jpg',
    );

    test('JSON round trip keeps the photo path and UTC time', () {
      final j = jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>;
      expect(j['at'], '2026-12-18T06:30:00.000Z');
      expect(j['selfiePath'], p.selfiePath);
      final back = PendingCheckIn.fromJson(j);
      expect(back.propertyId, 4);
      expect(back.propertyName, 'Test Mall');
      expect(back.accuracyM, 12.5);
      expect(back.at, p.at);
      expect(back.selfiePath, p.selfiePath);
      final noPhoto = PendingCheckIn(propertyId: 1, propertyName: 'X', lat: 1, lng: 2, at: DateTime.utc(2026)).toJson();
      expect(noPhoto.containsKey('selfiePath'), isFalse);
      expect(noPhoto.containsKey('accuracyM'), isFalse);
    });

    test('survives an app restart', () async {
      await CheckInStore().save(p);
      final reopened = CheckInStore();
      await reopened.load();
      expect(reopened.pending.value!.selfiePath, p.selfiePath);
      expect(reopened.pending.value!.at, p.at);
    });

    SvVisit visit() => SvVisit(id: 9, propertyId: 4, propertyName: 'Test Mall', checkInAt: DateTime(2026, 12, 18, 10, 30));

    test('no signal keeps it; sent clears it and deletes the photo', () async {
      final store = CheckInStore();
      await store.save(p);
      final deleted = <String?>[];
      var (r, v) = await store.flush((_) async => throw const SocketException('offline'),
          isNetwork: isSupervisionRetryable, onDone: (x) async => deleted.add(x.selfiePath));
      expect(r, CheckInFlushResult.kept);
      expect(store.pending.value, isNotNull);
      expect(deleted, isEmpty);

      (r, v) = await store.flush((x) async {
        expect(x.selfiePath, p.selfiePath);
        return visit();
      }, isNetwork: isSupervisionRetryable, onDone: (x) async => deleted.add(x.selfiePath));
      expect(r, CheckInFlushResult.sent);
      expect(v!.id, 9);
      expect(store.pending.value, isNull);
      expect(deleted, [p.selfiePath]);
      final reopened = CheckInStore();
      await reopened.load();
      expect(reopened.pending.value, isNull);
    });

    test('a refusal drops it and keeps the reason; a 503 keeps it', () async {
      final store = CheckInStore();
      await store.save(p);
      var (r, _) = await store.flush((_) async => throw SupervisionRetryLater(503, 'Down'), isNetwork: isSupervisionRetryable);
      expect(r, CheckInFlushResult.kept);
      (r, _) = await store.flush((_) async => throw Exception('A photo is required to check in'), isNetwork: isSupervisionRetryable);
      expect(r, CheckInFlushResult.rejected);
      expect(store.pending.value, isNull);
      expect(store.lastRejection.value, 'A photo is required to check in');
    });

    test('check-in with a photo goes multipart with the "selfie" file; without, JSON', () async {
      final dir = await Directory.systemTemp.createTemp('sv_test');
      final file = File('${dir.path}/selfie.jpg')..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 0xFF, 0xD9]);
      final seen = <http.Request>[];
      final api = SupervisionV2Api(
        client: MockClient((req) async {
          seen.add(req);
          return http.Response(jsonEncode({'id': 9, 'propertyId': 4, 'propertyName': 'Test Mall', 'checkInAt': '2026-12-18T06:30:00Z', 'selfieUrl': '/api/v1/supervision/photos/1'}), 200);
        }),
        token: () async => 'tok',
        baseUrl: 'https://x/api/v1/supervision',
      );
      final v = await api.checkIn(4, lat: 25.1, lng: 55.2, accuracyM: 12.5, selfiePath: file.path, at: p.at);
      expect(v.selfieUrl, '/api/v1/supervision/photos/1');
      final m = seen.single;
      expect(m.url.toString(), 'https://x/api/v1/supervision/me/check-in');
      expect(m.headers['content-type'], startsWith('multipart/form-data'));
      expect(m.headers['Authorization'], 'Bearer tok');
      final body = latin1.decode(m.bodyBytes);
      expect(body, contains('name="selfie"; filename="selfie.jpg"'));
      expect(body, contains('content-type: image/jpeg'));
      expect(body, contains('name="propertyId"\r\n\r\n4\r\n'));
      expect(body, contains('name="accuracyM"\r\n\r\n12.5\r\n'));
      expect(body, contains('name="at"\r\n\r\n2026-12-18T06:30:00.000Z\r\n'));

      seen.clear();
      await api.checkIn(4, lat: 25.1, lng: 55.2);
      expect(seen.single.headers['Content-Type'], startsWith('application/json'));
      expect(jsonDecode(seen.single.body), {'propertyId': 4, 'lat': 25.1, 'lng': 55.2});
      await dir.delete(recursive: true);
    });

    test('server errors: 400 is a refusal, 5xx / 401 retry later', () async {
      Future<Object?> err(int status) async {
        final api = SupervisionV2Api(
            client: MockClient((_) async => http.Response('{"message":"A photo is required to check in"}', status)), token: () async => 't', baseUrl: 'https://x');
        try {
          await api.checkIn(1, lat: 1, lng: 1);
          return null;
        } catch (e) {
          return e;
        }
      }

      final e400 = await err(400);
      expect(isSupervisionRetryable(e400!), isFalse);
      expect(e400.toString(), 'A photo is required to check in');
      expect(isSupervisionRetryable((await err(503))!), isTrue);
      expect(isSupervisionRetryable((await err(401))!), isTrue);
      expect(isSupervisionRetryable(const SocketException('x')), isTrue);
    });

    test('break, notes and photo endpoints', () async {
      final calls = <String>[];
      final dir = await Directory.systemTemp.createTemp('sv_test');
      final photo = File('${dir.path}/n.jpg')..writeAsBytesSync([1, 2, 3]);
      final api = SupervisionV2Api(
        client: MockClient((req) async {
          calls.add('${req.method} ${req.url.path} ${req.headers['content-type']?.split(';').first}');
          if (req.url.path.endsWith('/me/break')) {
            expect(jsonDecode(req.body), calls.length == 1 ? {'action': 'START', 'reason': 'Prayer'} : {'action': 'END'});
            return http.Response('{"onBreak":true,"breakStartedAt":"2026-12-18T09:00:00Z"}', 200);
          }
          if (req.url.path.endsWith('/me/notes')) {
            final body = latin1.decode(req.bodyBytes);
            expect('name="photo"'.allMatches(body).length, 3); // max 3 even if 4 given
            expect(body, contains('name="type"\r\n\r\nINCIDENT'));
            return http.Response('{"id":5,"type":"INCIDENT","text":"Gate broken","createdAt":"2026-12-18T09:05:00Z","photoUrls":["/a","/b","/c"]}', 201);
          }
          return http.Response('{"photoUrl":"/api/v1/supervision/me/photo/7"}', 200);
        }),
        token: () async => 't',
        baseUrl: 'https://x/api/v1/supervision',
      );
      final r = await api.setBreak(start: true, reason: 'Prayer');
      expect(parseServerTime(r!['breakStartedAt'])!.toUtc(), DateTime.utc(2026, 12, 18, 9));
      await api.setBreak(start: false, reason: 'ignored');
      final n = await api.addNote(type: 'INCIDENT', text: 'Gate broken', photoPaths: List.filled(4, photo.path));
      expect(n.isIncident, isTrue);
      expect(n.photoUrls, ['/a', '/b', '/c']);
      expect(await api.uploadProfilePhoto(photo.path), '/api/v1/supervision/me/photo/7');
      expect(calls, [
        'POST /api/v1/supervision/me/break application/json',
        'POST /api/v1/supervision/me/break application/json',
        'POST /api/v1/supervision/me/notes multipart/form-data',
        'POST /api/v1/supervision/me/photo multipart/form-data',
      ]);
      await dir.delete(recursive: true);
    });
  });

  // -------------------------------------------------------------------------------------------
  group('push payloads', () {
    test('types route to the supervisor home', () {
      expect(supervisionPushKind({'type': 'SUPERVISION_LEFT_SITE', 'propertyId': '4'}), SvPushKind.leftSite);
      expect(supervisionPushKind({'type': 'supervision_break_over'}), SvPushKind.breakOver);
      expect(supervisionPushKind({'type': 'ARRIVED'}), isNull);
      expect(supervisionPushKind({}), isNull);
      expect(routeForPush({'type': 'SUPERVISION_LEFT_SITE'}), '/supervisor/home');
      expect(routeForPush({'type': 'SUPERVISION_BREAK_OVER'}), kSupervisorHomeRoute);
      expect(routeForPush({'type': 'DELIVERY_ASSIGNED'}), isNull);
      expect(pushPropertyId({'propertyId': '12'}), 12);
      expect(pushPropertyId({'propertyId': 12}), 12);
      expect(pushPropertyId({}), isNull);
    });

    test('data-only messages get their wording; tap data keeps the property', () {
      LocaleController.locale.value = null;
      final a = AppAlert.fromData({'type': 'SUPERVISION_LEFT_SITE', 'propertyId': '4', 'propertyName': 'Test Office'}, tapped: true);
      expect(a.title, 'Outside your property');
      expect(a.body, 'You are outside Test Office. Please return or check out.');
      expect(a.propertyId, 4);
      expect(a.isSupervision, isTrue);
      expect(a.urgent, isTrue);
      expect(routeForPush(a.toData()), '/supervisor/home');
      expect(a.toData()['propertyId'], '4');

      final noName = AppAlert.fromData({'type': 'SUPERVISION_LEFT_SITE'});
      expect(noName.body, 'You are outside the property. Please return or check out.');
      final over = AppAlert.fromData({'type': 'SUPERVISION_BREAK_OVER', 'propertyId': '4'});
      expect(over.title, 'Break time is over');
      // The server's own text wins.
      expect(AppAlert.fromData({'type': 'SUPERVISION_LEFT_SITE', 'title': 'T', 'body': 'B'}).body, 'B');
      // Other alerts are unchanged.
      final other = AppAlert.fromData({'type': 'ARRIVED', 'title': 'Car', 'body': 'Here'});
      expect(other.isSupervision, isFalse);
      expect(other.toData().containsKey('propertyId'), isFalse);

      LocaleController.locale.value = const Locale('ar');
      expect(AppAlert.fromData({'type': 'SUPERVISION_BREAK_OVER'}).title, 'انتهى وقت الاستراحة');
      LocaleController.locale.value = null;
    });
  });

  // -------------------------------------------------------------------------------------------
  group('new /me fields', () {
    final me = SvMe.fromJson({
      'person': {'id': 7, 'firstName': 'Sara', 'lastName': 'Ali', 'photoUrl': '/api/v1/supervision/me/photo/7'},
      'onBreak': true,
      'breakStartedAt': '2026-12-18T09:00:00',
      'settings': {
        'requireSelfie': true,
        'selfServicePhoto': true,
        'maxBreakMin': 45,
        'leftSiteGraceMin': 3,
        'pingIntervalSec': 30,
        'requireOnSiteCheckIn': true,
        'noSignalAfterMin': 15,
        'managerName': 'Omar',
        'managerPhone': '+971 50 123 4567',
      },
      'properties': [
        {'id': 1, 'name': 'Test Mall', 'area': 'Marina', 'contactName': 'Ahmed', 'contactPhone': '+97150000', 'lat': 25.0, 'lng': 55.0},
      ],
      'todayPlan': [
        {'propertyId': 2, 'name': 'Office', 'visitedToday': false},
        {'propertyId': 1, 'name': 'Test Mall', 'scheduledStart': '09:30:00', 'visitedToday': true},
      ],
    });

    test('settings, person, properties, plan', () {
      expect(me.person.photoUrl, '/api/v1/supervision/me/photo/7');
      expect(me.person.initials, 'SA');
      expect(me.onBreak, isTrue);
      expect(me.breakStartedAt!.toUtc(), DateTime.utc(2026, 12, 18, 9));
      final s = me.settings;
      expect([s.requireSelfie, s.selfServicePhoto, s.maxBreakMin, s.leftSiteGraceMin, s.noSignalAfterMin], [true, true, 45, 3, 15]);
      final p = me.properties.single;
      expect([p.area, p.contactName, p.contactPhone], ['Marina', 'Ahmed', '+97150000']);
      final plan = [...me.todayPlan]..sort((a, b) => a.sortKey.compareTo(b.sortKey));
      expect(plan.map((e) => e.propertyId), [1, 2]); // scheduled first, unscheduled last
      expect(plan.first.scheduledTime, (hour: 9, minute: 30));
      expect(plan.first.visitedToday, isTrue);
      expect(plan.last.scheduledTime, isNull);
    });

    test('quick contact: /me first, settings second, none hides the button', () {
      expect(me.quickContact!.name, 'Omar');
      final withManager = SvMe.fromJson({
        'person': {'id': 1},
        'manager': {'name': 'Head', 'phone': '+97155', 'role': 'Division head'},
        'settings': {'managerPhone': '+97150'},
      });
      expect(withManager.quickContact!.phone, '+97155');
      expect(withManager.quickContact!.role, 'Division head');
      expect(SvMe.fromJson({'person': {'id': 1}, 'manager': {'name': 'No phone'}}).quickContact, isNull);
      expect(SvMe.fromJson({'person': {'id': 1}}).quickContact, isNull);
    });

    test('defaults when the server is older', () {
      final old = SvMe.fromJson({'person': {'id': 1}, 'properties': [], 'settings': {}});
      expect(old.onBreak, isFalse);
      expect(old.todayPlan, isEmpty);
      expect(old.settings.requireSelfie, isFalse);
      expect(old.settings.maxBreakMin, 30);
      expect(old.settings.leftSiteGraceMin, 5);
    });

    test('visit photo and notes', () {
      final v = SvVisit.fromJson({
        'id': 1,
        'propertyId': 1,
        'propertyName': 'Test Mall',
        'checkInAt': '2026-12-18T05:00:00Z',
        'selfieUrl': '/s/1',
        'notes': [
          {'id': 3, 'type': 'incident', 'text': 'Gate', 'createdAt': '2026-12-18T05:10:00Z', 'photos': [{'url': '/p/1'}]},
          {'id': 4, 'text': 'All good'},
        ],
      });
      expect(v.selfieUrl, '/s/1');
      expect(v.notes.first.isIncident, isTrue);
      expect(v.notes.first.photoUrls, ['/p/1']);
      expect(v.notes.last.type, 'NOTE');
      final stored = SvNote.fromStored(jsonDecode(jsonEncode(v.notes.first.toStored())) as Map<String, dynamic>);
      expect(stored.text, 'Gate');
      expect(stored.at.toUtc(), DateTime.utc(2026, 12, 18, 5, 10));
    });

    test('status card on a break and while waiting to send', () {
      const mall = SvProperty(id: 1, name: 'Mall', lat: 25.0, lng: 55.0, radiusM: 100);
      expect(dutyStateFor(checkedIn: true, property: mall, lat: 25.003, lng: 55.0, gpsOk: true, onBreak: true), DutyState.onBreak);
      expect(dutyStateFor(checkedIn: false, gpsOk: true, waitingToSend: true), DutyState.waitingToSend);
      expect(dutyStateFor(checkedIn: false, gpsOk: true), DutyState.offDuty);
    });
  });

  // -------------------------------------------------------------------------------------------
  group('history month', () {
    SvVisit v(int month, int day, int minutes, {int outside = 0}) => SvVisit(
          id: month * 100 + day,
          propertyId: 1,
          propertyName: 'P',
          checkInAt: DateTime(2026, month, day, 9),
          checkOutAt: DateTime(2026, month, day, 9).add(Duration(minutes: minutes)),
          minutesOutside: outside,
        );

    test('totals for the month only', () {
      final s = summarizeMonth([v(12, 1, 60, outside: 5), v(12, 1, 30), v(12, 3, 90, outside: 10), v(11, 30, 600)], DateTime(2026, 12));
      expect(s.daysWorked, 2);
      expect(s.visits, 3);
      expect(s.minutesOnDuty, 180);
      expect(s.minutesOutside, 15);
    });

    test('range: whole past month, current month up to today', () {
      expect(monthRange(DateTime(2026, 11), DateTime(2026, 12, 18)), (DateTime(2026, 11, 1), DateTime(2026, 11, 30)));
      expect(monthRange(DateTime(2026, 12), DateTime(2026, 12, 18, 15)), (DateTime(2026, 12, 1), DateTime(2026, 12, 18)));
      expect(monthRange(DateTime(2028, 2), DateTime(2028, 3, 1)).$2, DateTime(2028, 2, 29));
    });
  });

  // -------------------------------------------------------------------------------------------
  group('links', () {
    test('photo urls', () {
      expect(resolvePhotoUrl('https://cdn/x.jpg', 'https://vf/api'), 'https://cdn/x.jpg');
      expect(resolvePhotoUrl('/api/v1/supervision/me/photo/7', 'https://vf/api'), 'https://vf/api/v1/supervision/me/photo/7');
      expect(resolvePhotoUrl('/v1/photos/1', 'https://vf/api'), 'https://vf/api/v1/photos/1');
    });

    test('phone, WhatsApp, maps', () {
      expect(telUri('+971 50 123-4567').toString(), 'tel:+971501234567');
      expect(whatsAppUri('+971 50 123 4567').toString(), 'https://wa.me/971501234567');
      expect(whatsAppUri('00971501234567').toString(), 'https://wa.me/971501234567');
      expect(googleMapsUri(25.2, 55.3).toString(), 'https://www.google.com/maps/dir/?api=1&destination=25.200000,55.300000');
      expect(wazeUri(25.2, 55.3).toString(), 'https://waze.com/ul?ll=25.200000,55.300000&navigate=yes');
      expect(appleMapsUri(25.2, 55.3).toString(), contains('daddr=25.200000,55.300000'));
    });
  });

  // -------------------------------------------------------------------------------------------
  group('Arabic and layout', () {
    test('every string on the supervisor screens has Arabic', () {
      final files = [
        'lib/pages/supervisor_home_page.dart',
        'lib/pages/supervisor_history_page.dart',
        'lib/services/notification_service.dart',
        'lib/services/supervisor_tracker.dart',
        ...Directory('lib/components/supervisor').listSync().whereType<File>().map((f) => f.path),
      ];
      final pattern = RegExp(r'''\b(?:tr\(\s*\w+,\s*|trNow\(\s*)(?:'((?:\\.|[^'\\])*)'|"((?:\\.|[^"\\])*)")''');
      final keys = <String>{};
      for (final f in files) {
        for (final m in pattern.allMatches(File(f).readAsStringSync())) {
          keys.add((m.group(1) ?? m.group(2)!).replaceAll(r"\'", "'"));
        }
      }
      keys.addAll(kBreakReasons);
      expect(keys.length, greaterThan(150));
      LocaleController.locale.value = const Locale('ar');
      final missing = keys.where((k) => trNow(k) == k).toList();
      LocaleController.locale.value = null;
      expect(missing, isEmpty);
    });

    Widget app(Widget child, {double scale = 1}) => MaterialApp(
          locale: const Locale('ar'),
          supportedLocales: const [Locale('en'), Locale('ar')],
          localizationsDelegates: [GlobalMaterialLocalizations.delegate, GlobalWidgetsLocalizations.delegate, GlobalCupertinoLocalizations.delegate],
          builder: (context, w) => MediaQuery(data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)), child: w!),
          home: Scaffold(body: SingleChildScrollView(padding: const EdgeInsets.all(16), child: child)),
        );

    testWidgets('break card and left-site banner: right-to-left, 2x text, no overflow', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.binding.setSurfaceSize(const Size(360, 1600));
      await tester.pumpWidget(app(
        Column(children: [
          Builder(
            builder: (context) => SvBanner(
              icon: Icons.directions_walk,
              color: Colors.orange,
              background: Colors.orange.shade50,
              title: tr(context, 'Outside your property'),
              text: tr(context, 'You are {d} from {property} - return or check out.', {'d': svDistance(context, 320), 'property': 'Test Office'}),
              onClose: () {},
              actions: [
                OutlinedButton(onPressed: () {}, child: Text(tr(context, "I'm on a break"))),
                FilledButton(onPressed: () {}, child: Text(tr(context, 'Check out'))),
              ],
            ),
          ),
          BreakCard(
            brk: SvBreak(startedAt: DateTime.now().subtract(const Duration(minutes: 26)), reason: 'Prayer'),
            maxBreakMin: 30,
            onEnd: () {},
          ),
        ]),
        scale: 2,
      ));
      await tester.pump();
      expect(find.text('أنا في استراحة'), findsOneWidget);
      expect(find.textContaining('320 م'), findsOneWidget);
      expect(find.text('إنهاء الاستراحة'), findsOneWidget);
      expect(find.textContaining('صلاة'), findsOneWidget);
      expect(Directionality.of(tester.element(find.text('إنهاء الاستراحة'))), TextDirection.rtl);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox()); // stop the break clock
      await tester.binding.setSurfaceSize(null);
    });
  });
}
