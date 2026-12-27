// lib/components/engagement/engagement_sheets.dart
//
// The "What's New" sheet (also embedded in the What's New page), the small usage rating sheet and
// the What's New page opened from the menu. Closing either sheet (X, "Later", swipe down) counts:
// What's New is marked seen, the rating prompt is dismissed. Directional paddings and Rows only,
// so Arabic lays out right-to-left without special cases.
import 'package:material_ui/material_ui.dart';
import '../../l10n/app_strings.dart';
import '../../services/engagement_service.dart';
import '../../theme/app_theme.dart';

// ---------------------------------------------------------------------------------------------
// What's New

/// Shows [release]; marks it seen however it is closed.
Future<void> showWhatsNewSheet(BuildContext context, WhatsNewRelease release, {EngagementApi? api}) async {
  final a = api ?? EngagementApi.instance;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: false,
    builder: (sheetContext) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(sheetContext).bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.88),
        child: WhatsNewPanel(release: release, api: a, onDone: () => Navigator.of(sheetContext).pop()),
      ),
    ),
  );
  await a.markSeen(release.id);
}

class WhatsNewPanel extends StatefulWidget {
  final WhatsNewRelease release;
  final EngagementApi api;

  /// In the sheet: closes it (X, Later, after Send). null on the page (no X / Later).
  final VoidCallback? onDone;

  const WhatsNewPanel({super.key, required this.release, required this.api, this.onDone});

  @override
  State<WhatsNewPanel> createState() => _WhatsNewPanelState();
}

class _WhatsNewPanelState extends State<WhatsNewPanel> {
  final Map<int, Thumbs> _thumbs = {};
  final _comment = TextEditingController();
  int _rating = 0;
  bool _sending = false;
  bool _sent = false;

  @override
  void dispose() {
    _comment.dispose();
    super.dispose();
  }

  bool get _hasFeedback => _rating > 0 || _thumbs.isNotEmpty || _comment.text.trim().isNotEmpty;

  Future<void> _send() async {
    setState(() => _sending = true);
    final ok = await widget.api.sendReleaseFeedback(
      widget.release.id,
      rating: _rating > 0 ? _rating : null,
      comment: _comment.text,
      thumbs: Map.of(_thumbs),
    );
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final text = tr(context, ok ? 'Thanks for your feedback!' : 'Could not send your feedback. Please try again later.');
    setState(() {
      _sending = false;
      _sent = ok;
    });
    if (ok) widget.onDone?.call();
    messenger?.showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.release;
    final vf = context.vf;
    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsetsDirectional.fromSTEB(20, widget.onDone == null ? 16 : 12, 4, 4),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.auto_awesome_rounded, size: 18, color: vf.brass),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            r.version.isEmpty ? tr(context, "What's new") : tr(context, "What's new in {version}", {'version': r.version}),
                            style: theme.textTheme.labelLarge?.copyWith(color: vf.brass, fontWeight: FontWeight.w700),
                          ),
                        ),
                      ],
                    ),
                    if (r.title.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        r.title,
                        style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800, color: vf.textPrimary),
                      ),
                    ],
                  ],
                ),
              ),
              if (widget.onDone != null)
                IconButton(
                  tooltip: tr(context, 'Close'),
                  onPressed: widget.onDone,
                  icon: Icon(Icons.close_rounded, color: vf.textSecondary),
                ),
            ],
          ),
        ),
        _scrollable(
          ListView(
            shrinkWrap: true,
            physics: widget.onDone == null ? const NeverScrollableScrollPhysics() : null,
            padding: const EdgeInsetsDirectional.fromSTEB(20, 4, 20, 8),
            children: [
              if (r.summary.isNotEmpty) ...[
                Text(r.summary, style: theme.textTheme.bodyMedium?.copyWith(color: vf.textBody, height: 1.4)),
                const SizedBox(height: 12),
              ],
              for (final item in r.items) _itemTile(item),
              const SizedBox(height: 8),
              Text(
                tr(context, 'How do you like this update?'),
                style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700, color: vf.textPrimary),
              ),
              const SizedBox(height: 4),
              StarRating(value: _rating, onChanged: _sent ? null : (v) => setState(() => _rating = v)),
              const SizedBox(height: 8),
              TextField(
                controller: _comment,
                enabled: !_sent,
                minLines: 1,
                maxLines: 4,
                maxLength: 1000,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(labelText: tr(context, 'Comment (optional)'), counterText: ''),
              ),
            ],
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(16, 4, 16, 12),
            child: Row(
              children: [
                if (widget.onDone != null) TextButton(onPressed: _sending ? null : widget.onDone, child: Text(tr(context, 'Later'))),
                const Spacer(),
                FilledButton.icon(
                  onPressed: _sending || _sent || !_hasFeedback ? null : _send,
                  icon: _sending
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.send_rounded, size: 18),
                  label: Text(tr(context, _sent ? 'Sent' : 'Send')),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// In the sheet the list scrolls inside the sheet's height; on the page the page scrolls.
  Widget _scrollable(Widget list) => widget.onDone == null ? list : Flexible(child: list);

  Widget _itemTile(WhatsNewItem item) {
    final vf = context.vf;
    final theme = Theme.of(context);
    final t = _thumbs[item.id];
    void set(Thumbs v) => setState(() {
      if (t == v) {
        _thumbs.remove(item.id);
      } else {
        _thumbs[item.id] = v;
      }
    });
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsetsDirectional.fromSTEB(12, 10, 4, 10),
      decoration: BoxDecoration(
        color: vf.card2,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: vf.line),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                WhatsNewKindChip(kind: item.kind),
                const SizedBox(height: 6),
                Text(
                  item.title,
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700, color: vf.textPrimary),
                ),
                if (item.body.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(item.body, style: theme.textTheme.bodySmall?.copyWith(color: vf.textSecondary, height: 1.35)),
                ],
              ],
            ),
          ),
          IconButton(
            tooltip: tr(context, 'Helpful'),
            visualDensity: VisualDensity.compact,
            onPressed: _sent ? null : () => set(Thumbs.up),
            icon: Icon(
              t == Thumbs.up ? Icons.thumb_up_alt_rounded : Icons.thumb_up_alt_outlined,
              size: 20,
              color: t == Thumbs.up ? vf.success : vf.textSecondary,
            ),
          ),
          IconButton(
            tooltip: tr(context, 'Not helpful'),
            visualDensity: VisualDensity.compact,
            onPressed: _sent ? null : () => set(Thumbs.down),
            icon: Icon(
              t == Thumbs.down ? Icons.thumb_down_alt_rounded : Icons.thumb_down_alt_outlined,
              size: 20,
              color: t == Thumbs.down ? vf.danger : vf.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}

class WhatsNewKindChip extends StatelessWidget {
  final WhatsNewKind kind;
  const WhatsNewKindChip({super.key, required this.kind});

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    final (label, fg, bg) = switch (kind) {
      WhatsNewKind.newFeature => ('New', vf.success, vf.successSoft),
      WhatsNewKind.improved => ('Improved', vf.live, vf.infoSoft),
      WhatsNewKind.fixed => ('Fixed', vf.warning, vf.warningSoft),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(6)),
      child: Text(
        tr(context, label),
        style: TextStyle(color: fg, fontSize: 11.5, fontWeight: FontWeight.w700),
      ),
    );
  }
}

/// 1-5 stars; null [onChanged] = read only.
class StarRating extends StatelessWidget {
  final int value;
  final ValueChanged<int>? onChanged;
  const StarRating({super.key, required this.value, this.onChanged});

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 1; i <= 5; i++)
          IconButton(
            tooltip: tr(context, '{n} of 5 stars', {'n': i}),
            onPressed: onChanged == null ? null : () => onChanged!(i),
            icon: Icon(
              i <= value ? Icons.star_rounded : Icons.star_outline_rounded,
              size: 32,
              color: i <= value ? vf.brass : vf.textSecondary,
            ),
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------------------------
// Usage rating prompt

class _PromptAnswer {
  final int rating;
  final bool? askStoreRating; // null = could not be sent
  const _PromptAnswer(this.rating, this.askStoreRating);
}

/// The small "How is ValetFusion working for you?" sheet. X / swipe down = dismiss.
Future<void> showFeedbackPromptSheet(BuildContext context, {EngagementApi? api}) async {
  final a = api ?? EngagementApi.instance;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final answer = await showModalBottomSheet<_PromptAnswer>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: false,
    builder: (sheetContext) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(sheetContext).bottom),
      child: _FeedbackPromptPanel(api: a),
    ),
  );
  if (answer == null) {
    await a.dismissPrompt();
    return;
  }
  if (!context.mounted) return;
  messenger?.showSnackBar(
    SnackBar(
      content: Text(
        tr(context, answer.askStoreRating == null ? 'Could not send your feedback. Please try again later.' : 'Thanks for your feedback!'),
      ),
    ),
  );
  if (answer.askStoreRating == null) return;
  if (nextStepAfterAnswer(rating: answer.rating, askStoreRating: answer.askStoreRating!) == PromptNextStep.storeReview) {
    await StoreReview.request();
  }
}

class _FeedbackPromptPanel extends StatefulWidget {
  final EngagementApi api;
  const _FeedbackPromptPanel({required this.api});

  @override
  State<_FeedbackPromptPanel> createState() => _FeedbackPromptPanelState();
}

class _FeedbackPromptPanelState extends State<_FeedbackPromptPanel> {
  final _comment = TextEditingController();
  int _rating = 0;
  bool _contact = false;
  bool _sending = false;

  @override
  void dispose() {
    _comment.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    setState(() => _sending = true);
    final improve = asksForImprovement(_rating);
    final ask = await widget.api.answerPrompt(rating: _rating, comment: _comment.text, wantsContact: improve && _contact);
    if (!mounted) return;
    Navigator.of(context).pop(_PromptAnswer(_rating, ask));
  }

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    final theme = Theme.of(context);
    final improve = asksForImprovement(_rating);
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsetsDirectional.fromSTEB(20, 12, 4, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Text(
                      tr(context, 'How is ValetFusion working for you?'),
                      style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800, color: vf.textPrimary),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: tr(context, 'Close'),
                  onPressed: _sending ? null : () => Navigator.of(context).pop(),
                  icon: Icon(Icons.close_rounded, color: vf.textSecondary),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsetsDirectional.only(end: 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: StarRating(value: _rating, onChanged: _sending ? null : (v) => setState(() => _rating = v)),
                  ),
                  if (_rating > 0) ...[
                    const SizedBox(height: 8),
                    TextField(
                      controller: _comment,
                      enabled: !_sending,
                      minLines: 2,
                      maxLines: 4,
                      maxLength: 1000,
                      decoration: InputDecoration(
                        labelText: tr(context, improve ? 'What should we improve?' : 'Anything else? (optional)'),
                        counterText: '',
                      ),
                    ),
                    if (improve)
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        controlAffinity: ListTileControlAffinity.leading,
                        value: _contact,
                        onChanged: _sending ? null : (v) => setState(() => _contact = v == true),
                        title: Text(tr(context, 'Contact me about this')),
                      ),
                    const SizedBox(height: 8),
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: FilledButton.icon(
                        onPressed: _sending ? null : _send,
                        icon: _sending
                            ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.send_rounded, size: 18),
                        label: Text(tr(context, 'Send')),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------------------------
// What's New page (menu entry)

class WhatsNewPage extends StatefulWidget {
  final EngagementApi? api;
  const WhatsNewPage({super.key, this.api});

  static Future<void> open(BuildContext context) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const WhatsNewPage()));

  @override
  State<WhatsNewPage> createState() => _WhatsNewPageState();
}

class _WhatsNewPageState extends State<WhatsNewPage> {
  late final EngagementApi _api = widget.api ?? EngagementApi.instance;
  List<WhatsNewRelease>? _releases;
  String _version = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final results = await Future.wait<Object?>([_api.pending(), appVersionLabel()]);
    if (!mounted) return;
    final list = (results[0] as List<WhatsNewRelease>?) ?? const <WhatsNewRelease>[];
    setState(() {
      _releases = list;
      _version = results[1] as String;
    });
    // Read here = seen; the home screen will not pop them up again.
    for (final r in list) {
      _api.markSeen(r.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final list = _releases;
    return Scaffold(
      appBar: AppBar(title: Text(tr(context, "What's new"))),
      body: list == null
          ? const Center(child: CircularProgressIndicator())
          : list.isEmpty
          ? _upToDate()
          : ListView(
              padding: const EdgeInsets.only(bottom: 16),
              children: [
                WhatsNewPanel(release: list.first, api: _api),
                for (final older in list.skip(1)) _OlderRelease(release: older),
              ],
            ),
    );
  }

  Widget _upToDate() {
    final vf = context.vf;
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.verified_rounded, size: 56, color: vf.success),
            const SizedBox(height: 14),
            Text(
              tr(context, "You're up to date"),
              textAlign: TextAlign.center,
              style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800, color: vf.textPrimary),
            ),
            if (_version.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                tr(context, 'ValetFusion {version}', {'version': _version}),
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(color: vf.textSecondary),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _OlderRelease extends StatelessWidget {
  final WhatsNewRelease release;
  const _OlderRelease({required this.release});

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(20, 8, 20, 0),
      child: ExpansionTile(
        tilePadding: EdgeInsets.zero,
        title: Text(
          [if (release.version.isNotEmpty) release.version, if (release.title.isNotEmpty) release.title].join(' · '),
          style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700, color: vf.textPrimary),
        ),
        children: [
          if (release.summary.isNotEmpty)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: Text(release.summary, style: TextStyle(color: vf.textBody)),
            ),
          for (final item in release.items)
            ListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              leading: WhatsNewKindChip(kind: item.kind),
              title: Text(item.title),
              subtitle: item.body.isEmpty ? null : Text(item.body),
            ),
        ],
      ),
    );
  }
}
