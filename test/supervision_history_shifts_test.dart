// History shifts: GET /me/shifts (parsing, X-Device-Id, 404 = empty), the old {items, shifts}
// fallback still parsed, the per-day aggregation, and the day card in English and Arabic.
import 'dart:convert';
import 'package:flutter_localizations/flutter_localizations.dart' hide GlobalMaterialLocalizations, GlobalCupertinoLocalizations;
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fs_valetfusion/components/supervisor/sv_shift.dart';
import 'package:fs_valetfusion/services/supervision_api.dart';
import 'package:fs_valetfusion/services/supervision_models.dart';
import 'package:fs_valetfusion/services/supervision_shift.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

SupervisionV2Api _api(MockClient c) =>
    SupervisionV2Api(client: c, token: () async => 't', baseUrl: 'https://x/api/v1/supervision', deviceId: () async => 'dev-1');

final _shiftJson = {
  'id': 7,
  'startedAt': '2026-12-24T04:00:00Z',
  'endedAt': '2026-12-24T12:00:00Z',
  'endedBy': 'SUPERVISOR',
  'minutesOnDuty': 480,
  'distanceKm': 12.4,
  'minutesAtProperties': 300,
  'minutesUnknown': 150,
  'places': [
    {'placeId': 3, 'name': 'Mall', 'kind': 'PLACE', 'from': '2026-12-24T04:00:00Z', 'to': '2026-12-24T09:00:00Z', 'minutes': 300},
    {'placeId': null, 'name': null, 'kind': 'PLACE', 'from': '2026-12-24T09:00:00Z', 'to': '2026-12-24T11:30:00Z', 'minutes': 150},
    {'placeId': null, 'name': null, 'kind': 'NO_SIGNAL', 'from': '2026-12-24T11:30:00Z', 'to': '2026-12-24T12:00:00Z', 'minutes': 30},
  ],
};

void main() {
  group('GET /me/shifts', () {
    test('parses the list, sends the dates and X-Device-Id', () async {
      late http.Request seen;
      final api = _api(MockClient((r) async {
        seen = r;
        return http.Response(jsonEncode([_shiftJson]), 200);
      }));
      final list = await api.shifts(DateTime(2026, 12, 1), DateTime(2026, 12, 27));
      expect(seen.url.path, '/api/v1/supervision/me/shifts');
      expect(seen.url.queryParameters, {'from': '2026-12-01', 'to': '2026-12-27'});
      expect(seen.headers[kDeviceIdHeader], 'dev-1');
      final s = list.single;
      expect(s.id, 7);
      expect(s.endedBy, 'SUPERVISOR');
      expect(s.durationMinutes(), 480);
      expect(s.distanceKm, 12.4);
      expect(s.minutesAtProperties, 300);
      expect(s.minutesUnknown, 150);
      expect(s.places.map((p) => p.placeId), [3, null, null]);
      expect(s.places.map((p) => p.name), ['Mall', null, null]);
      expect(s.places.map((p) => p.atProperty), [true, false, false]);
      expect(s.places.map((p) => p.unknown), [false, true, false]);
      expect(s.places.map((p) => p.noSignal), [false, false, true]);
      expect(s.places.map((p) => p.durationMinutes()), [300, 150, 30]);
    });

    test('404 (server not upgraded) is an empty list, no error', () async {
      final api = _api(MockClient((_) async => http.Response('', 404)));
      expect(await api.shifts(DateTime(2026, 12, 1), DateTime(2026, 12, 27)), isEmpty);
    });

    test('other errors are thrown', () async {
      final api = _api(MockClient((_) async => http.Response('{"message":"boom"}', 500)));
      expect(api.shifts(DateTime(2026, 12, 1), DateTime(2026, 12, 27)), throwsA(anything));
    });

    test('a missing kind is a place; minutes fall back to to - from', () {
      final p = SvShiftPlace.fromJson({'name': 'Tower', 'from': '2026-12-24T04:00:00Z', 'to': '2026-12-24T04:45:00Z'});
      expect(p.kind, 'PLACE');
      expect(p.atProperty, isTrue);
      expect(p.durationMinutes(), 45);
      expect(SvShift.fromJson({'id': 1, 'startedAt': '2026-12-24T04:00:00Z'}).distanceKm, isNull);
    });

    test('parseShiftList accepts a plain list or a wrapped one', () {
      expect(SupervisionV2Api.parseShiftList([_shiftJson]).length, 1);
      expect(SupervisionV2Api.parseShiftList({'items': [_shiftJson]}).length, 1);
      expect(SupervisionV2Api.parseShiftList({'shifts': [_shiftJson]}).length, 1);
      expect(SupervisionV2Api.parseShiftList(null), isEmpty);
    });

    test('old {items, shifts} inside /me/visits still fills lastShifts', () async {
      final api = _api(MockClient((_) async => http.Response(jsonEncode({'items': [], 'shifts': [_shiftJson]}), 200)));
      await api.visits(DateTime(2026, 12, 24), DateTime(2026, 12, 24));
      expect(api.lastShifts.single.places.last.noSignal, isTrue);
    });
  });

  group('per-day aggregation', () {
    final d = DateTime(2026, 12, 24);
    test('server totals are summed across the shifts of a day', () {
      final day = shiftsByDay([
        SvShift.fromJson(_shiftJson),
        SvShift(
            id: 8,
            startedAt: DateTime(2026, 12, 24, 20),
            endedAt: DateTime(2026, 12, 24, 21),
            minutesOnDuty: 60,
            distanceKm: 1.6,
            minutesAtProperties: 40,
            minutesUnknown: 20),
      ])[DateTime(2026, 12, 24)]!;
      expect(day.minutes(), 540);
      expect(day.distanceKm, closeTo(14.0, 1e-9));
      expect(day.minutesAtProperties(), 340);
      expect(day.minutesUnknown(), 170);
      expect(day.minutesNoSignal(), 30);
      expect(day.hasBreakdown, isTrue);
    });

    test('without server totals the timeline is summed; no km means null', () {
      final day = ShiftDay(d, [
        SvShift(id: 1, startedAt: DateTime(2026, 12, 24, 8), endedAt: DateTime(2026, 12, 24, 12), places: [
          SvShiftPlace(name: 'Mall', from: DateTime(2026, 12, 24, 8), to: DateTime(2026, 12, 24, 10)),
          SvShiftPlace(from: DateTime(2026, 12, 24, 10), to: DateTime(2026, 12, 24, 10, 45)),
          SvShiftPlace(kind: 'NO_SIGNAL', from: DateTime(2026, 12, 24, 10, 45), to: DateTime(2026, 12, 24, 11)),
          SvShiftPlace(name: 'Tower', from: DateTime(2026, 12, 24, 11), to: DateTime(2026, 12, 24, 12)),
        ]),
      ]);
      expect(day.distanceKm, isNull);
      expect(day.minutesAtProperties(), 180);
      expect(day.minutesUnknown(), 45);
      expect(day.minutesNoSignal(), 15);
    });

    test('a bare shift (old server) has no breakdown', () {
      final day = ShiftDay(d, [SvShift(id: 1, startedAt: DateTime(2026, 12, 24, 8), endedAt: DateTime(2026, 12, 24, 9))]);
      expect(day.hasBreakdown, isFalse);
      expect(day.minutesAtProperties(), 0);
    });
  });

  testWidgets('day card shows km, at properties / unknown and the No signal segment (Arabic too)', (t) async {
    final day = shiftsByDay([SvShift.fromJson(_shiftJson)]).values.single;
    for (final lang in ['en', 'ar']) {
      await t.pumpWidget(MaterialApp(
        locale: Locale(lang),
        supportedLocales: const [Locale('en'), Locale('ar')],
        localizationsDelegates: [GlobalMaterialLocalizations.delegate, GlobalWidgetsLocalizations.delegate, GlobalCupertinoLocalizations.delegate],
        home: Scaffold(body: ShiftDayLine(day: day)),
      ));
      await t.pumpAndSettle();
      expect(find.text('Mall'), findsOneWidget);
      expect(find.byKey(const ValueKey('shift-km')), findsOneWidget);
      expect(find.byKey(const ValueKey('shift-at-properties')), findsOneWidget);
      expect(find.byKey(const ValueKey('shift-unknown')), findsOneWidget);
      expect(find.text(lang == 'en' ? 'No signal' : 'بدون إشارة'), findsOneWidget);
      expect(find.text(lang == 'en' ? 'Unknown location' : 'موقع غير معروف'), findsOneWidget);
    }
  });
}
