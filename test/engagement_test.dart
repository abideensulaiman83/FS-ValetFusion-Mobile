// What's New + the usage rating prompt without a phone or server: parsing of the pending list and
// the prompt answers, the request bodies and headers, 404 / old server = nothing, the "at most once
// per session, 30 s after home, never after What's New" gate, the rating -> next step mapping, and
// that the sheets have Arabic and lay out right-to-left.
import 'dart:convert';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_localizations/flutter_localizations.dart' hide GlobalMaterialLocalizations, GlobalCupertinoLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:fs_valetfusion/components/engagement/engagement_sheets.dart';
import 'package:fs_valetfusion/l10n/app_strings.dart';
import 'package:fs_valetfusion/l10n/staff/ar_engagement.dart';
import 'package:fs_valetfusion/services/engagement_service.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

const _pendingJson = '''
[
  {"id": 3, "version": "1.3.21", "title": "Older", "summary": "", "publishedAt": "2026-11-01T08:00:00Z", "items": []},
  {"id": 7, "version": "1.3.22", "title": "Faster receive", "summary": "Two fixes and a new board.",
   "publishedAt": "2026-12-20T08:00:00Z",
   "items": [
     {"id": 70, "kind": "NEW", "title": "Live board", "body": "See every car."},
     {"id": 71, "kind": "IMPROVED", "title": "Quicker OCR"},
     {"id": 72, "kind": "FIXED", "title": "Crash on scan", "body": null},
     {"id": "bad"}
   ]}
]
''';

EngagementApi _api(MockClient client) =>
    EngagementApi(client: client, baseUrl: 'https://x/api/v1', headers: () async => {'X-App-Version': '1.3.22+33', 'Authorization': 'Bearer t'});

void main() {
  group('parsing', () {
    test('pending releases newest first, kinds and bad items', () {
      final list = parsePendingReleases(_pendingJson);
      expect(list.map((r) => r.id), [7, 3]);
      final r = list.first;
      expect(r.version, '1.3.22');
      expect(r.title, 'Faster receive');
      expect(r.summary, 'Two fixes and a new board.');
      expect(r.publishedAt, DateTime.utc(2026, 12, 20, 8));
      expect(r.items.map((i) => i.id), [70, 71, 72]);
      expect(r.items.map((i) => i.kind), [WhatsNewKind.newFeature, WhatsNewKind.improved, WhatsNewKind.fixed]);
      expect(r.items[1].body, '');
      expect(r.items[2].body, '');
    });

    test('no date sorts after dated, then by id; junk is empty', () {
      final list = parsePendingReleases('[{"id":1},{"id":2},{"id":5,"publishedAt":"2026-01-01T00:00:00Z"}]');
      expect(list.map((r) => r.id), [5, 2, 1]);
      expect(parsePendingReleases('not json'), isEmpty);
      expect(parsePendingReleases('{"error":"x"}'), isEmpty);
      expect(parsePendingReleases('[]'), isEmpty);
      expect(whatsNewKindFrom('fixed'), WhatsNewKind.fixed);
      expect(whatsNewKindFrom(null), WhatsNewKind.newFeature);
    });

    test('prompt decision and answer', () {
      final d = FeedbackPromptDecision.fromBody('{"show":true,"storeRating":true}');
      expect(d.show, isTrue);
      expect(d.storeRating, isTrue);
      expect(FeedbackPromptDecision.fromBody('{"show":"yes"}').show, isFalse);
      expect(FeedbackPromptDecision.fromBody('').show, isFalse);
      expect(parseAskStoreRating('{"askStoreRating":true}'), isTrue);
      expect(parseAskStoreRating('{"askStoreRating":false}'), isFalse);
      expect(parseAskStoreRating('oops'), isFalse);
    });

    test('feedback body sends only what was filled in', () {
      expect(whatsNewFeedbackBody(), {'items': []});
      expect(
        whatsNewFeedbackBody(rating: 4, comment: '  nice  ', thumbs: {70: Thumbs.up, 72: Thumbs.down}),
        {
          'rating': 4,
          'comment': 'nice',
          'items': [
            {'itemId': 70, 'thumbs': 'UP'},
            {'itemId': 72, 'thumbs': 'DOWN'},
          ],
        },
      );
      expect(whatsNewFeedbackBody(rating: 9, comment: ' '), {'items': []});
    });
  });

  group('api', () {
    test('calls, headers and bodies', () async {
      final calls = <http.Request>[];
      final api = _api(MockClient((req) async {
        calls.add(req);
        if (req.url.path.endsWith('/whats-new/pending')) return http.Response(_pendingJson, 200);
        if (req.url.path.endsWith('/feedback-prompt/next')) return http.Response('{"show":true,"storeRating":false}', 200);
        if (req.url.path.endsWith('/feedback-prompt/answer')) return http.Response('{"askStoreRating":true}', 200);
        return http.Response('', 204);
      }));
      expect((await api.pending())!.first.id, 7);
      expect(await api.markSeen(7), isTrue);
      expect(await api.sendReleaseFeedback(7, rating: 5, thumbs: {70: Thumbs.up}), isTrue);
      expect((await api.nextPrompt()).show, isTrue);
      expect(await api.answerPrompt(rating: 2, comment: 'slow', wantsContact: true), isTrue);
      await api.dismissPrompt();

      expect(calls.map((c) => '${c.method} ${c.url.path}${c.url.hasQuery ? '?${c.url.query}' : ''}'), [
        'GET /api/v1/whats-new/pending?platform=APP',
        'POST /api/v1/whats-new/7/seen',
        'POST /api/v1/whats-new/7/feedback',
        'GET /api/v1/feedback-prompt/next?platform=APP',
        'POST /api/v1/feedback-prompt/answer',
        'POST /api/v1/feedback-prompt/dismiss',
      ]);
      expect(calls.every((c) => c.headers['X-App-Version'] == '1.3.22+33'), isTrue);
      expect(jsonDecode(calls[2].body), {
        'rating': 5,
        'items': [
          {'itemId': 70, 'thumbs': 'UP'},
        ],
      });
      expect(jsonDecode(calls[4].body), {'rating': 2, 'comment': 'slow', 'wantsContact': true, 'platform': 'APP'});
    });

    test('404 / old server and errors read as nothing to show', () async {
      final notFound = _api(MockClient((_) async => http.Response('Not Found', 404)));
      expect(await notFound.pending(), isEmpty);
      expect((await notFound.nextPrompt()).show, isFalse);
      expect(await notFound.answerPrompt(rating: 5), isNull);
      expect(await notFound.markSeen(1), isFalse);

      final down = _api(MockClient((_) async => throw http.ClientException('offline')));
      expect(await down.pending(), isNull); // could not ask - tried again later
      expect((await down.nextPrompt()).show, isFalse);
      await down.dismissPrompt(); // never throws

      final error = _api(MockClient((_) async => http.Response('boom', 500)));
      expect(await error.pending(), isNull);
    });
  });

  group('session gate', () {
    final t0 = DateTime(2026, 12, 27, 9);

    test('prompt at most once, 30 s or more after the home screen', () {
      final s = EngagementSession();
      expect(s.canAskPrompt(t0), isFalse); // home not shown yet
      expect(s.promptDueIn(t0), isNull);
      s.markHomeShown(t0);
      s.markHomeShown(t0.add(const Duration(minutes: 5))); // first time counts
      expect(s.canAskPrompt(t0.add(const Duration(seconds: 29))), isFalse);
      expect(s.promptDueIn(t0.add(const Duration(seconds: 10))), const Duration(seconds: 20));
      expect(s.canAskPrompt(t0.add(const Duration(seconds: 30))), isTrue);
      expect(s.promptDueIn(t0.add(const Duration(minutes: 2))), Duration.zero);
      s.promptAsked = true;
      expect(s.canAskPrompt(t0.add(const Duration(minutes: 10))), isFalse);
      expect(s.promptDueIn(t0.add(const Duration(minutes: 10))), isNull);
    });

    test('never in a session that showed What\'s New; What\'s New checked once', () {
      final s = EngagementSession()..markHomeShown(t0);
      expect(s.shouldCheckWhatsNew, isTrue);
      s.whatsNewChecked = true;
      s.whatsNewShown = true;
      expect(s.shouldCheckWhatsNew, isFalse);
      expect(s.canAskPrompt(t0.add(const Duration(hours: 1))), isFalse);
      expect(s.promptDueIn(t0.add(const Duration(hours: 1))), isNull);
    });

    test('checked but nothing pending still allows the prompt; sign-out resets', () {
      final s = EngagementSession()
        ..markHomeShown(t0)
        ..whatsNewChecked = true;
      expect(s.canAskPrompt(t0.add(const Duration(seconds: 31))), isTrue);
      s
        ..promptAsked = true
        ..whatsNewShown = true
        ..reset();
      expect(s.homeShownAt, isNull);
      expect(s.shouldCheckWhatsNew, isTrue);
      s.markHomeShown(t0);
      expect(s.canAskPrompt(t0.add(const Duration(seconds: 30))), isTrue);
    });
  });

  group('rating -> next step', () {
    test('1-3 ask what to improve, 4-5 do not', () {
      expect([1, 2, 3, 4, 5].map(asksForImprovement), [true, true, true, false, false]);
      expect(asksForImprovement(0), isFalse);
    });

    test('store review only for 4-5 stars the server asked for', () {
      for (final r in [1, 2, 3]) {
        expect(nextStepAfterAnswer(rating: r, askStoreRating: true), PromptNextStep.thanks);
      }
      for (final r in [4, 5]) {
        expect(nextStepAfterAnswer(rating: r, askStoreRating: true), PromptNextStep.storeReview);
        expect(nextStepAfterAnswer(rating: r, askStoreRating: false), PromptNextStep.thanks);
      }
    });

    test('store links', () {
      expect(StoreReview.androidMarketUri('com.focalsoft.fsvalet.fs_valetfusion').toString(),
          'market://details?id=com.focalsoft.fsvalet.fs_valetfusion');
      expect(StoreReview.androidWebUri('a.b').toString(), 'https://play.google.com/store/apps/details?id=a.b');
      expect(StoreReview.iosWriteReviewUrl, 'https://apps.apple.com/app/id6828825706?action=write-review');
    });
  });

  group('ui', () {
    Widget host(Widget child, {String lang = 'en'}) => MaterialApp(
          locale: Locale(lang),
          supportedLocales: const [Locale('en'), Locale('ar')],
          localizationsDelegates: [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          home: Scaffold(body: child),
        );

    test('every What\'s New string has Arabic', () {
      for (final v in arEngagement.values) {
        expect(v.trim(), isNotEmpty);
      }
    });

    testWidgets('panel in Arabic: chips, thumbs, stars, send', (tester) async {
      final calls = <http.Request>[];
      final api = _api(MockClient((req) async {
        calls.add(req);
        return http.Response('', 204);
      }));
      var done = 0;
      final release = parsePendingReleases(_pendingJson).first;
      await tester.pumpWidget(host(WhatsNewPanel(release: release, api: api, onDone: () => done++), lang: 'ar'));
      expect(find.text(arEngagement['New']!), findsOneWidget);
      expect(find.text(arEngagement['Improved']!), findsOneWidget);
      expect(find.text(arEngagement['Fixed']!), findsOneWidget);
      expect(Directionality.of(tester.element(find.byType(WhatsNewPanel))), TextDirection.rtl);

      await tester.tap(find.byIcon(Icons.thumb_up_alt_outlined).first);
      await tester.tap(find.byIcon(Icons.star_outline_rounded).at(3)); // 4 stars
      await tester.pump();
      expect(find.byIcon(Icons.star_rounded), findsNWidgets(4));
      await tester.tap(find.text(arEngagement['Send']!));
      await tester.pumpAndSettle();
      expect(done, 1);
      expect(jsonDecode(calls.single.body), {
        'rating': 4,
        'items': [
          {'itemId': 70, 'thumbs': 'UP'},
        ],
      });

      await tester.pumpWidget(host(WhatsNewPanel(release: release, api: api, onDone: () => done++)));
      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.tap(find.text('Later'));
      expect(done, 3);
      expect(tr(tester.element(find.byType(WhatsNewPanel)), "What's new in {version}", {'version': '1.3.22'}), "What's new in 1.3.22");
    });
  });
}
