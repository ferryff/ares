// The bot-first launch landing: a list of Hermes profiles (one row per bot)
// with a "Bots | Rooms" toggle to the session list. Reads the roster from
// `profiles.list` (one RPC) and opens a bot's canonical chat on demand,
// reusing the same profile-scoped chat page the Bots screen opens.
import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/models/session.dart';
import '../../core/screens/bots_screen.dart';
import '../../core/screens/bot_profile_forms.dart';
import '../../core/services/remote_workspace.dart';
import '../nextgen_l10n.dart';
import '../theme/nextgen_theme.dart';
import 'nextgen_scope.dart';
import 'sessions_sidebar.dart';
import 'widgets.dart';

enum _LandingTab { bots, rooms }

class NgBotsLanding extends StatefulWidget {
  const NgBotsLanding({
    super.key,
    required this.sessions,
    required this.docked,
    required this.onNewChat,
    required this.onOpenSession,
    required this.onOpenChats,
  });

  final NgSessionsModel sessions;

  /// The sidebar sits beside this pane (wide windows): no drawer button.
  final bool docked;
  final VoidCallback onNewChat;
  final ValueChanged<Session> onOpenSession;

  /// Opens the sessions drawer (compact windows).
  final VoidCallback onOpenChats;

  @override
  State<NgBotsLanding> createState() => _NgBotsLandingState();
}

class _NgBotsLandingState extends State<NgBotsLanding> {
  RemoteWorkspaceOwner? _owner;
  WorkspaceRoute? _route;
  WorkspacePane? _pane;
  WorkspaceTarget? _target;
  Object _token = Object();

  _LandingTab _tab = _LandingTab.bots;
  List<BotRosterProfile> _roster = const [];
  bool _loading = true;
  WorkspaceFailure? _failure;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = NgScope.of(context);
    final owner = scope.gateway.workspace;
    if (!identical(_owner, owner)) {
      _owner = owner;
      _route = owner.route();
      _pane?.close();
      _pane = owner.pane();
      _target = null;
      // Load after the first frame: `profiles.list` opens the lazy socket and
      // must not fire a gateway notification while the tree is building.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_load());
      });
    }
  }

  @override
  void dispose() {
    _token = Object();
    _pane?.close();
    super.dispose();
  }

  Future<WorkspaceTarget> _bound() async {
    final owner = _owner;
    final route = _route;
    if (owner == null || route == null) {
      throw const WorkspaceException(WorkspaceFailure.stale);
    }
    final existing = _target;
    if (existing != null && existing.isCurrent) return existing;
    _pane?.close();
    final pane = _pane = owner.pane();
    final bound = await pane.bind(route);
    _target = bound;
    return bound;
  }

  Future<void> _load() async {
    final token = _token = Object();
    setState(() {
      _loading = true;
      _failure = null;
    });
    try {
      final target = await _bound();
      final roster = await target.botRoster(includeSessions: true);
      if (!mounted || !identical(token, _token)) return;
      setState(() {
        _roster = roster.profiles;
        _loading = false;
      });
    } on WorkspaceException catch (e) {
      if (!mounted || !identical(token, _token)) return;
      setState(() {
        _loading = false;
        _failure = e.reason;
      });
    } catch (_) {
      if (!mounted || !identical(token, _token)) return;
      setState(() {
        _loading = false;
        _failure = WorkspaceFailure.unavailable;
      });
    }
  }

  Future<void> _openBot(BotRosterProfile bot) async {
    final scope = NgScope.of(context);
    final connection = scope.connection;
    try {
      final target = await _bound();
      final chat = await target.resolveCanonicalChat(bot.name);
      if (!mounted) return;
      final page = BotChatPage(
        connection: connection,
        storedId: chat.sessionId,
        title: botCanonicalChatTitle,
        profile: chat.profile,
        bot: bot,
      );
      await Navigator.of(
        context,
      ).push(MaterialPageRoute<void>(builder: (_) => page));
      if (mounted) setState(() {});
    } on WorkspaceException catch (e) {
      if (mounted) ngToast(context, ngL.ng_bots_chat_open_failed(e.reason.name));
    } catch (e) {
      if (mounted) ngToast(context, ngL.ng_bots_chat_open_failed('$e'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = NgColors.of(context);
    final title = _tab == _LandingTab.bots ? ngL.ng_more_bots : ngL.ng_chats;
    return ColoredBox(
      color: c.background,
      child: NgGlow(
        child: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 8, 4),
                child: Row(
                  children: [
                    if (!widget.docked)
                      IconButton(
                        key: const ValueKey('ng-sidebar-button'),
                        tooltip: ngL.ng_chats,
                        color: c.text2,
                        icon: const Icon(Icons.view_sidebar_outlined),
                        onPressed: widget.onOpenChats,
                      ),
                    Expanded(
                      child: Text(
                        title,
                        style: NgType.display.copyWith(color: c.text),
                      ),
                    ),
                    IconButton(
                      key: const ValueKey('ng-brand-new-chat'),
                      tooltip: ngL.ng_new_chat,
                      icon: const Icon(Icons.edit_square),
                      onPressed: widget.onNewChat,
                    ),
                  ],
                ),
              ),
              Expanded(
                child: _tab == _LandingTab.bots
                    ? _botsBody()
                    : _roomsBody(),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
                child: NgSegmented<_LandingTab>(
                  values: const [_LandingTab.bots, _LandingTab.rooms],
                  selected: _tab,
                  labelOf: (tab) => tab == _LandingTab.bots
                      ? ngL.ng_more_bots
                      : ngL.ng_bots_tab_rooms,
                  onChanged: (tab) => setState(() => _tab = tab),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _botsBody() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_failure != null) {
      return NgEmpty(
        icon: Icons.cloud_off_outlined,
        title: ngL.ng_more_bots,
        body: _failure!.name,
      );
    }
    if (_roster.isEmpty) {
      return NgEmpty(icon: Icons.pets_outlined, title: ngL.ng_more_bots);
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
      itemCount: _roster.length,
      itemBuilder: (context, index) => _botRow(_roster[index]),
    );
  }

  Widget _botRow(BotRosterProfile bot) {
    final c = NgColors.of(context);
    final look = botAppearance(bot.name, bot.look);
    final preview = bot.activityPreview ?? bot.lastSessionPreview ?? '';
    final time = bot.lastActive > 0
        ? ngAgo(DateTime.fromMillisecondsSinceEpoch((bot.lastActive * 1000).round()))
        : '';
    return InkWell(
      key: ValueKey('ng-bots-row-${bot.name}'),
      borderRadius: BorderRadius.circular(16),
      onTap: () => _openBot(bot),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            BotFace(
              name: bot.name,
              shape: look.shape,
              color: look.color,
              size: 46,
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    botDesktopDisplayName(bot),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: NgType.heading.copyWith(color: c.text),
                  ),
                  if (preview.isNotEmpty)
                    Text(
                      preview,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: NgType.caption.copyWith(color: c.text3),
                    ),
                ],
              ),
            ),
            if (time.isNotEmpty) ...[
              const SizedBox(width: 8),
              Text(time, style: NgType.caption.copyWith(color: c.text3)),
            ],
          ],
        ),
      ),
    );
  }

  Widget _roomsBody() {
    final c = NgColors.of(context);
    return ListenableBuilder(
      listenable: widget.sessions,
      builder: (context, _) {
        final sessions = widget.sessions.sessions
            .where(widget.sessions.includesChat)
            .toList();
        if (sessions.isEmpty) {
          return NgEmpty(
            icon: Icons.chat_bubble_outline,
            title: ngL.ng_bots_no_rooms,
          );
        }
        return ListView.builder(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
          itemCount: sessions.length,
          itemBuilder: (context, index) {
            final s = sessions[index];
            return InkWell(
              key: ValueKey('ng-rooms-row-${s.id}'),
              borderRadius: BorderRadius.circular(16),
              onTap: () => widget.onOpenSession(s),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                child: Row(
                  children: [
                    Icon(Icons.chat_bubble_outline, size: 17, color: c.text3),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        ngSessionTitle(s),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NgType.label.copyWith(color: c.text),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Text(
                      ngAgo(ngSessionTime(s)),
                      style: NgType.caption.copyWith(color: c.text3),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
}
