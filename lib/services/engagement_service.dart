// lib/services/engagement_service.dart
//
// "What's New" release notes and the usage-based "How is ValetFusion working for you?" prompt.
//   GET  /api/v1/whats-new/pending?platform=APP   -> [{id, version, title, summary, publishedAt,
//                                                    items:[{id, kind NEW|IMPROVED|FIXED, title, body}]}]
//   POST /api/v1/whats-new/{id}/seen
//   POST /api/v1/whats-new/{id}/feedback           {rating?, comment?, items:[{itemId, thumbs UP|DOWN}]}
//   GET  /api/v1/feedback-prompt/next?platform=APP -> {show, storeRating}
//   POST /api/v1/feedback-prompt/answer            {rating, comment?, wantsContact?, platform:'APP'} -> {askStoreRating}
//   POST /api/v1/feedback-prompt/dismiss
// Every call carries X-App-Version (version+build) and, for supervisors, X-Device-Id. A server
// without these endpoints (404), no signal or any other failure reads as "nothing to show" - none
// of this may ever get in the way of the work screens.
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'package:http/http.dart' as http;
import 'package:in_app_review/in_app_review.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'authentication_service.dart';
import 'device_identity.dart';
import 'secure_store.dart';
import 'supervision_api.dart' show kDeviceIdHeader;

// ---------------------------------------------------------------------------------------------
// Models

enum WhatsNewKind { newFeature, improved, fixed }

WhatsNewKind whatsNewKindFrom(Object? v) {
  switch ('${v ?? ''}'.toUpperCase()) {
    case 'IMPROVED':
      return WhatsNewKind.improved;
    case 'FIXED':
      return WhatsNewKind.fixed;
    default:
      return WhatsNewKind.newFeature;
  }
}

enum Thumbs { up, down }

String thumbsWire(Thumbs t) => t == Thumbs.up ? 'UP' : 'DOWN';

int? _int(Object? v) => v is num ? v.toInt() : int.tryParse('${v ?? ''}');
String _str(Object? v) => v == null ? '' : '$v';

class WhatsNewItem {
  final int id;
  final WhatsNewKind kind;
  final String title;
  final String body;
  const WhatsNewItem({required this.id, required this.kind, required this.title, this.body = ''});

  static WhatsNewItem? fromJson(Object? j) {
    if (j is! Map) return null;
    final id = _int(j['id']);
    if (id == null) return null;
    return WhatsNewItem(id: id, kind: whatsNewKindFrom(j['kind']), title: _str(j['title']), body: _str(j['body']));
  }
}

class WhatsNewRelease {
  final int id;
  final String version;
  final String title;
  final String summary;
  final DateTime? publishedAt;
  final List<WhatsNewItem> items;
  const WhatsNewRelease({required this.id, this.version = '', this.title = '', this.summary = '', this.publishedAt, this.items = const []});

  static WhatsNewRelease? fromJson(Object? j) {
    if (j is! Map) return null;
    final id = _int(j['id']);
    if (id == null) return null;
    final rawItems = j['items'];
    return WhatsNewRelease(
      id: id,
      version: _str(j['version']),
      title: _str(j['title']),
      summary: _str(j['summary']),
      publishedAt: j['publishedAt'] is String ? DateTime.tryParse(j['publishedAt'] as String) : null,
      items: rawItems is List ? rawItems.map(WhatsNewItem.fromJson).whereType<WhatsNewItem>().toList() : const [],
    );
  }
}

/// The pending list, newest first (publishedAt, then id). Anything that is not a list gives [].
List<WhatsNewRelease> parsePendingReleases(String body) {
  Object? data;
  try {
    data = jsonDecode(body);
  } catch (_) {
    return const [];
  }
  if (data is Map && data['items'] is List && data['id'] == null) data = data['items']; // tolerate {items:[...]}
  if (data is! List) return const [];
  final list = data.map(WhatsNewRelease.fromJson).whereType<WhatsNewRelease>().toList();
  list.sort((a, b) {
    final pa = a.publishedAt, pb = b.publishedAt;
    if (pa != null && pb != null && pa != pb) return pb.compareTo(pa);
    if (pa != null && pb == null) return -1;
    if (pa == null && pb != null) return 1;
    return b.id.compareTo(a.id);
  });
  return list;
}

class FeedbackPromptDecision {
  final bool show;
  final bool storeRating;
  const FeedbackPromptDecision({this.show = false, this.storeRating = false});
  static const none = FeedbackPromptDecision();

  static FeedbackPromptDecision fromBody(String body) {
    try {
      final j = jsonDecode(body);
      if (j is! Map) return none;
      return FeedbackPromptDecision(show: j['show'] == true, storeRating: j['storeRating'] == true);
    } catch (_) {
      return none;
    }
  }
}

/// POST /answer -> {askStoreRating}; false for anything else.
bool parseAskStoreRating(String body) {
  try {
    final j = jsonDecode(body);
    return j is Map && j['askStoreRating'] == true;
  } catch (_) {
    return false;
  }
}

/// Body of POST /whats-new/{id}/feedback. Only filled-in parts are sent.
Map<String, Object?> whatsNewFeedbackBody({int? rating, String? comment, Map<int, Thumbs> thumbs = const {}}) => {
  if (rating != null && rating >= 1 && rating <= 5) 'rating': rating,
  if (comment != null && comment.trim().isNotEmpty) 'comment': comment.trim(),
  'items': [
    for (final e in thumbs.entries) {'itemId': e.key, 'thumbs': thumbsWire(e.value)},
  ],
};

// ---------------------------------------------------------------------------------------------
// Rating -> next step

/// 1-3 stars ask "What should we improve?" with a "Contact me" box; 4-5 only an optional comment.
bool asksForImprovement(int rating) => rating >= 1 && rating <= 3;

enum PromptNextStep { thanks, storeReview }

/// After the answer was sent: the store review only for a 4-5 star answer the server asked to
/// take to the store; everything else ends with a thank-you.
PromptNextStep nextStepAfterAnswer({required int rating, required bool askStoreRating}) =>
    askStoreRating && rating >= 4 ? PromptNextStep.storeReview : PromptNextStep.thanks;

// ---------------------------------------------------------------------------------------------
// Session gate

/// What may be shown in this run of the app: What's New is fetched once per session (per sign-in),
/// the usage prompt is asked at most once per session, 30 s or more after the home screen
/// appeared, and never in a session that already showed What's New.
class EngagementSession {
  static const Duration promptDelay = Duration(seconds: 30);

  DateTime? homeShownAt;
  bool whatsNewChecked = false;
  bool whatsNewShown = false;
  bool promptAsked = false;

  void markHomeShown(DateTime now) => homeShownAt ??= now;

  bool get shouldCheckWhatsNew => !whatsNewChecked;

  /// Not yet asked, no What's New this session, and the home screen has been up long enough.
  bool canAskPrompt(DateTime now) {
    final shown = homeShownAt;
    if (promptAsked || whatsNewShown || shown == null) return false;
    return now.difference(shown) >= promptDelay;
  }

  /// When the prompt becomes due (null when it never will this session).
  Duration? promptDueIn(DateTime now) {
    final shown = homeShownAt;
    if (promptAsked || whatsNewShown || shown == null) return null;
    final left = promptDelay - now.difference(shown);
    return left.isNegative ? Duration.zero : left;
  }

  void reset() {
    homeShownAt = null;
    whatsNewChecked = false;
    whatsNewShown = false;
    promptAsked = false;
  }
}

// ---------------------------------------------------------------------------------------------
// API

typedef EngagementTokenProvider = Future<String?> Function();
typedef EngagementHeaderProvider = Future<Map<String, String>> Function();

/// "1.3.22+33" from the installed build ('' when unknown).
Future<String> appVersionLabel() async {
  try {
    final info = await PackageInfo.fromPlatform();
    return info.buildNumber.isEmpty ? info.version : '${info.version}+${info.buildNumber}';
  } catch (_) {
    return '';
  }
}

Future<bool> _isSupervisor() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final s = prefs.getString(AuthenticationService.userKey);
    if (s == null) return false;
    return List<String>.from((jsonDecode(s) as Map)['roles'] ?? const []).contains('SUPERVISOR');
  } catch (_) {
    return false;
  }
}

Future<Map<String, String>> _defaultHeaders() async {
  final token = await SecureStore.token();
  final version = await appVersionLabel();
  return {
    'Content-Type': 'application/json',
    'Accept': 'application/json',
    if (token != null) 'Authorization': 'Bearer $token',
    if (version.isNotEmpty) 'X-App-Version': version,
    if (await _isSupervisor()) kDeviceIdHeader: await DeviceIdentity.instance.id(),
  };
}

class EngagementApi {
  EngagementApi({http.Client? client, EngagementHeaderProvider? headers, String? baseUrl})
    : _client = client,
      _headers = headers ?? _defaultHeaders,
      _base = baseUrl ?? '${AuthenticationService.apiBaseUrl}/v1';

  static final EngagementApi instance = EngagementApi();
  static const Duration _timeout = Duration(seconds: 15);

  final http.Client? _client;
  final EngagementHeaderProvider _headers;
  final String _base;

  Future<http.Response> _get(String path) async {
    final uri = Uri.parse('$_base$path');
    final h = await _headers();
    return (_client == null ? http.get(uri, headers: h) : _client.get(uri, headers: h)).timeout(_timeout);
  }

  Future<http.Response> _post(String path, [Object? body]) async {
    final uri = Uri.parse('$_base$path');
    final h = await _headers();
    final b = body == null ? null : jsonEncode(body);
    return (_client == null ? http.post(uri, headers: h, body: b) : _client.post(uri, headers: h, body: b)).timeout(_timeout);
  }

  /// Pending releases, newest first; [] on 404 / old server / offline. null = could not ask
  /// (network or server error) so the caller may try again later.
  Future<List<WhatsNewRelease>?> pending() async {
    try {
      final r = await _get('/whats-new/pending?platform=APP');
      if (r.statusCode == 200) return parsePendingReleases(r.body);
      if (r.statusCode == 204 || r.statusCode == 404 || r.statusCode == 403) return const [];
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<bool> markSeen(int releaseId) async {
    try {
      final r = await _post('/whats-new/$releaseId/seen');
      return r.statusCode >= 200 && r.statusCode < 300;
    } catch (_) {
      return false;
    }
  }

  Future<bool> sendReleaseFeedback(int releaseId, {int? rating, String? comment, Map<int, Thumbs> thumbs = const {}}) async {
    try {
      final r = await _post('/whats-new/$releaseId/feedback', whatsNewFeedbackBody(rating: rating, comment: comment, thumbs: thumbs));
      return r.statusCode >= 200 && r.statusCode < 300;
    } catch (_) {
      return false;
    }
  }

  Future<FeedbackPromptDecision> nextPrompt() async {
    try {
      final r = await _get('/feedback-prompt/next?platform=APP');
      if (r.statusCode != 200) return FeedbackPromptDecision.none;
      return FeedbackPromptDecision.fromBody(r.body);
    } catch (_) {
      return FeedbackPromptDecision.none;
    }
  }

  /// null when the answer could not be sent; otherwise whether to ask for a store rating.
  Future<bool?> answerPrompt({required int rating, String? comment, bool wantsContact = false}) async {
    try {
      final r = await _post('/feedback-prompt/answer', {
        'rating': rating,
        if (comment != null && comment.trim().isNotEmpty) 'comment': comment.trim(),
        if (wantsContact) 'wantsContact': true,
        'platform': 'APP',
      });
      if (r.statusCode < 200 || r.statusCode >= 300) return null;
      return parseAskStoreRating(r.body);
    } catch (_) {
      return null;
    }
  }

  Future<void> dismissPrompt() async {
    try {
      await _post('/feedback-prompt/dismiss');
    } catch (_) {}
  }
}

// ---------------------------------------------------------------------------------------------
// Store rating

class StoreReview {
  static const String iosAppId = '6828825706';
  static const String iosWriteReviewUrl = 'https://apps.apple.com/app/id$iosAppId?action=write-review';

  static Uri androidMarketUri(String applicationId) => Uri.parse('market://details?id=$applicationId');
  static Uri androidWebUri(String applicationId) => Uri.parse('https://play.google.com/store/apps/details?id=$applicationId');

  /// The system review sheet when the platform offers it, otherwise the store listing.
  static Future<void> request() async {
    try {
      final review = InAppReview.instance;
      if (await review.isAvailable()) {
        await review.requestReview();
        return;
      }
    } catch (_) {}
    await openListing();
  }

  static Future<void> openListing() async {
    try {
      if (Platform.isIOS) {
        await launchUrl(Uri.parse(iosWriteReviewUrl), mode: LaunchMode.externalApplication);
        return;
      }
      final id = (await PackageInfo.fromPlatform()).packageName;
      var ok = false;
      try {
        ok = await launchUrl(androidMarketUri(id), mode: LaunchMode.externalApplication);
      } catch (_) {}
      if (!ok) await launchUrl(androidWebUri(id), mode: LaunchMode.externalApplication);
    } catch (_) {}
  }
}
