// lib/components/engagement/engagement_scope.dart
//
// Decides WHEN "What's New" and the usage prompt appear (lib/services/engagement_service.dart has
// the API and the rules). A role's home screen wraps itself in [EngagementScope]; once it is on
// screen the coordinator:
//   1. fetches the pending What's New (once per sign-in) and shows the newest one;
//   2. otherwise, 30 s or more after the home screen appeared and at most once per app session,
//      asks /feedback-prompt/next and shows the small rating sheet when the server says so.
// Nothing is shown while anything else is on top of the home screen (a dialog, a sheet, the
// scanner, another page), while the app is in the background (the native camera is open), or
// while the screen reports work in progress (a check-in, a vehicle being received or saved) -
// the coordinator waits until the screen is calm again.
import 'dart:async';
import 'package:material_ui/material_ui.dart';
import '../../services/engagement_service.dart';
import 'engagement_sheets.dart';

class EngagementScope extends StatefulWidget {
  final Widget child;

  /// true while the screen is in the middle of something that must not be interrupted.
  final bool Function()? isBusy;

  const EngagementScope({super.key, required this.child, this.isBusy});

  @override
  State<EngagementScope> createState() => _EngagementScopeState();
}

class _EngagementScopeState extends State<EngagementScope> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) EngagementCoordinator.instance._attach(this);
    });
  }

  @override
  void dispose() {
    EngagementCoordinator.instance._detach(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class EngagementCoordinator {
  EngagementCoordinator();
  static final EngagementCoordinator instance = EngagementCoordinator();

  static const Duration _settle = Duration(seconds: 2);
  static const Duration _poll = Duration(seconds: 2);
  static const Duration _maxWait = Duration(minutes: 10);

  final EngagementSession session = EngagementSession();
  EngagementApi api = EngagementApi.instance;

  final Set<Object> _busy = {};
  _EngagementScopeState? _host;
  Timer? _promptTimer;
  bool _whatsNewRunning = false;
  bool _promptRunning = false;
  bool _showing = false;

  /// Widgets inside the home screen (e.g. the driver's receive flow) report work in progress here.
  void markBusy(Object owner, bool busy) => busy ? _busy.add(owner) : _busy.remove(owner);

  /// Sign-out: the next sign-in is a new session.
  void reset() {
    _promptTimer?.cancel();
    _promptTimer = null;
    _busy.clear();
    session.reset();
  }

  void _attach(_EngagementScopeState host) {
    _host = host;
    session.markHomeShown(DateTime.now());
    if (session.shouldCheckWhatsNew) {
      _checkWhatsNew();
    } else {
      _schedulePrompt();
    }
  }

  void _detach(_EngagementScopeState host) {
    if (_host == host) _host = null;
  }

  bool get _calm {
    final h = _host;
    if (h == null || !h.mounted || _showing || _busy.isNotEmpty) return false;
    if (h.widget.isBusy?.call() == true) return false;
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null && state != AppLifecycleState.resumed) return false;
    return ModalRoute.of(h.context)?.isCurrent ?? false;
  }

  /// The home screen's context once nothing is in the way (null after [_maxWait] or when the home
  /// screen went away).
  Future<BuildContext?> _waitForCalm() async {
    final until = DateTime.now().add(_maxWait);
    while (DateTime.now().isBefore(until)) {
      if (_host == null) return null;
      if (_calm) return _host!.context;
      await Future<void>.delayed(_poll);
    }
    return null;
  }

  Future<void> _checkWhatsNew() async {
    if (_whatsNewRunning) return;
    _whatsNewRunning = true;
    try {
      await Future<void>.delayed(_settle);
      final list = await api.pending();
      if (list == null) return; // could not ask now; tried again next time the home screen opens
      session.whatsNewChecked = true;
      if (list.isEmpty) return;
      final ctx = await _waitForCalm();
      if (ctx == null || !ctx.mounted) return;
      session.whatsNewShown = true;
      _showing = true;
      try {
        await showWhatsNewSheet(ctx, list.first, api: api);
      } finally {
        _showing = false;
      }
    } finally {
      _whatsNewRunning = false;
      if (session.whatsNewChecked) _schedulePrompt();
    }
  }

  void _schedulePrompt() {
    final due = session.promptDueIn(DateTime.now());
    if (due == null || _promptRunning) return;
    _promptTimer?.cancel();
    _promptTimer = Timer(due, _askPrompt);
  }

  Future<void> _askPrompt() async {
    if (_promptRunning || !session.canAskPrompt(DateTime.now())) return;
    _promptRunning = true;
    try {
      if (await _waitForCalm() == null) return;
      if (!session.canAskPrompt(DateTime.now())) return;
      session.promptAsked = true;
      final decision = await api.nextPrompt();
      if (!decision.show) return;
      final ctx = await _waitForCalm();
      if (ctx == null || !ctx.mounted) return;
      _showing = true;
      try {
        await showFeedbackPromptSheet(ctx, api: api);
      } finally {
        _showing = false;
      }
    } finally {
      _promptRunning = false;
    }
  }
}
