// A bot's profile: its face, SOUL, model, about text and capabilities.
// Read-only summary of `profiles.describe`; editing reuses the same
// BotEditForm the Bots screen opens, so SOUL, model, skills and toolsets are
// managed by the surface Ares already ships.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../core/screens/bot_profile_forms.dart';
import '../../core/services/remote_workspace.dart';
import '../nextgen_l10n.dart';
import '../theme/nextgen_theme.dart';
import 'nextgen_scope.dart';
import 'widgets.dart';

class BotProfilePage extends StatefulWidget {
  const BotProfilePage({super.key, required this.bot, this.chatModel});

  final BotRosterProfile bot;

  /// The model the chat this page was opened from is using, if known.
  final String? chatModel;

  @override
  State<BotProfilePage> createState() => _BotProfilePageState();
}

class _BotProfilePageState extends State<BotProfilePage> {
  RemoteWorkspaceOwner? _owner;
  WorkspaceRoute? _route;
  WorkspacePane? _pane;
  WorkspaceTarget? _target;
  Object _token = Object();

  BotProfileDescription? _desc;
  Uint8List? _avatar;
  String? _avatarUrl;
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
      // Load after the first frame: `profiles.describe` opens the lazy socket
      // and must not fire a gateway notification while the tree is building.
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

  bool _owns(WorkspaceTarget target) =>
      mounted && identical(target, _target) && target.isCurrent;

  Future<void> _load() async {
    final token = _token = Object();
    setState(() {
      _loading = true;
      _failure = null;
    });
    try {
      final target = await _bound();
      final desc = await target.botProfileDescribe(widget.bot.name);
      Uint8List? avatar;
      String? avatarUrl;
      try {
        avatarUrl = await target.botProfileAvatarUrl(widget.bot.name);
        avatar = DisplayThumbnail.decode(avatarUrl);
      } catch (_) {
        avatar = null;
        avatarUrl = null;
      }
      if (!mounted || !identical(token, _token)) return;
      setState(() {
        _desc = desc;
        _avatar = avatar;
        _avatarUrl = avatarUrl;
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

  void _openEdit() {
    final target = _target;
    if (target == null || !_owns(target)) return;
    unawaited(
      showBotForm(
        context,
        BotEditForm(
          bot: widget.bot,
          image: _avatarUrl,
          pickImage: pickBotAvatarImage,
          loadAdvanced: () async {
            final described = await target.botProfileDescribe(widget.bot.name);
            if (!_owns(target)) {
              throw const WorkspaceException(WorkspaceFailure.stale);
            }
            return described;
          },
          confirm: (title, message, ok) =>
              _confirm(title: title, message: message, confirmLabel: ok),
          onSubmit: (edit) => _save(target, edit),
        ),
      ),
    );
  }

  Future<bool> _confirm({
    required String title,
    required String message,
    required String confirmLabel,
  }) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ngL.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(confirmLabel),
          ),
        ],
      ),
    );
    return ok == true;
  }

  Future<BotFormResult> _save(
    WorkspaceTarget target,
    BotProfileEdit edit,
  ) async {
    if (!_owns(target)) return const BotFormDropped();
    final failed = <String>[];
    var modelKept = false;
    try {
      if (edit.look != null || edit.lookRemove.isNotEmpty) {
        final saved = await target.botSaveLook(
          widget.bot.name,
          edit.look ?? const {},
          remove: edit.lookRemove,
        );
        if (!_owns(target)) return const BotFormDropped();
        if (saved == BotLookSave.failed) failed.add('ui_meta');
      }
      if (edit.imageChanged) {
        await target.botProfileSetAvatar(widget.bot.name, edit.image);
        if (!_owns(target)) return const BotFormDropped();
      }
      if (edit.description != null || edit.advanced) {
        final result = await target.botProfileConfigure(
          widget.bot.name,
          description: edit.description,
          soul: edit.soul,
          model: edit.model,
          provider: edit.provider,
          disabledSkills: edit.disabledSkills,
          enabledToolsets: edit.enabledToolsets,
          enabledMcpServers: edit.enabledMcpServers,
        );
        if (!_owns(target)) return const BotFormDropped();
        failed.addAll(result.failed);
        final message = result.confirmMessage;
        if (message != null && edit.model != null) {
          final ok = await _confirm(
            title: ngL.ng_bots_model_confirm_title,
            message: message,
            confirmLabel: ngL.ng_bots_model_confirm_ok,
          );
          if (!_owns(target)) return const BotFormDropped();
          if (ok) {
            final confirmed = await target.botProfileConfigure(
              widget.bot.name,
              model: edit.model,
              provider: edit.provider,
              confirmExpensiveModel: true,
            );
            if (!_owns(target)) return const BotFormDropped();
            failed.addAll(confirmed.failed);
          } else {
            modelKept = true;
          }
        }
      }
    } on BotProfileRefusal catch (e) {
      if (!_owns(target)) return const BotFormDropped();
      return BotFormFailed(e.message);
    } on WorkspaceException catch (e) {
      if (!_owns(target)) return const BotFormDropped();
      return BotFormFailed(ngL.ng_bots_request_failed(e.reason.name));
    }
    unawaited(_load());
    if (failed.isNotEmpty) {
      return BotFormFailed(ngL.ng_bots_sections_failed(failed.join(', ')));
    }
    final shown = edit.look?['title'] is String &&
            (edit.look!['title'] as String).trim().isNotEmpty
        ? (edit.look!['title'] as String).trim()
        : widget.bot.title;
    if (mounted) {
      ngToast(
        context,
        [
          ngL.ng_bots_updated(shown),
          if (modelKept) ngL.ng_bots_model_not_switched,
        ].join('\n'),
      );
    }
    return const BotFormDone();
  }

  @override
  Widget build(BuildContext context) {
    final c = NgColors.of(context);
    final look = botAppearance(widget.bot.name, widget.bot.look);
    return Scaffold(
      backgroundColor: c.background,
      appBar: AppBar(
        backgroundColor: c.background,
        surfaceTintColor: Colors.transparent,
        title: Text(widget.bot.title),
      ),
      body: NgGlow(
        child: SafeArea(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _failure != null
              ? NgEmpty(
                  icon: Icons.cloud_off_outlined,
                  title: ngL.ng_more_bots,
                  body: _failure!.name,
                )
              : _body(look),
        ),
      ),
    );
  }

  Widget _body(({String shape, String? color}) look) {
    final c = NgColors.of(context);
    final desc = _desc;
    final defaultModel = (desc?.model ?? '').trim().isNotEmpty
        ? desc!.model
        : widget.bot.model;
    final provider = (desc?.provider ?? '').trim().isNotEmpty
        ? desc!.provider
        : widget.bot.provider;
    final skills = desc?.skills ?? const <BotProfileToggle>[];
    final toolsets = desc?.toolsets ?? const <BotProfileToggle>[];
    final mcp = desc?.mcpServers ?? const <BotProfileToggle>[];
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
      children: [
        Center(
          child: Column(
            children: [
              BotFace(
                name: widget.bot.name,
                shape: look.shape,
                color: look.color,
                image: _avatar,
                size: 88,
              ),
              const SizedBox(height: 12),
              Text(
                botDesktopDisplayName(widget.bot),
                textAlign: TextAlign.center,
                style: NgType.title.copyWith(color: c.text),
              ),
              const SizedBox(height: 4),
              Text(
                ngL.ng_bots_profile_id(widget.bot.name),
                style: NgType.caption.copyWith(color: c.text3),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        _section(ngL.ng_bots_model, [
          _field(ngL.ng_bots_model, defaultModel.trim().isEmpty
              ? ngL.ng_bots_no_model
              : defaultModel),
          if (provider.isNotEmpty) _field(ngL.ng_bots_provider, provider),
          if (widget.chatModel != null &&
              widget.chatModel!.isNotEmpty &&
              widget.chatModel != defaultModel)
            _field(ngL.ng_bots_model, widget.chatModel!),
        ]),
        if ((desc?.description ?? widget.bot.description).isNotEmpty)
          _section(ngL.ng_bots_field_description, [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                desc?.description ?? widget.bot.description,
                style: NgType.body.copyWith(color: c.text),
              ),
            ),
          ]),
        if ((desc?.soul ?? '').isNotEmpty)
          _section(ngL.ng_bots_soul_edit, [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: SelectableText(
                desc!.soul,
                style: NgType.body.copyWith(color: c.text),
              ),
            ),
          ]),
        const SizedBox(height: 4),
        NgCard(
          key: const ValueKey('bot-profile-capabilities'),
          onTap: _openEdit,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                ngL.ng_capabilities,
                style: NgType.heading.copyWith(color: c.text),
              ),
              const SizedBox(height: 8),
              Text(
                [
                  ngL.ng_bots_skill_count(
                    widget.bot.skillCount > 0
                        ? widget.bot.skillCount
                        : skills.length,
                  ),
                  '${toolsets.length} ${ngL.ng_bots_toolsets}',
                  '${mcp.length} ${ngL.ng_bots_mcp_servers}',
                ].join(' · '),
                style: NgType.bodySmall.copyWith(color: c.text3),
              ),
              const SizedBox(height: 12),
              Text(
                ngL.ng_bots_advanced,
                style: NgType.caption.copyWith(color: c.text3),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        NgSecondaryButton(
          key: const ValueKey('bot-profile-edit'),
          label: ngL.ng_bots_edit_profile,
          icon: Icons.edit_outlined,
          onPressed: _openEdit,
        ),
      ],
    );
  }

  Widget _section(String title, List<Widget> children) {
    final c = NgColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: NgCard(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: NgType.eyebrow.copyWith(color: c.text3)),
            const SizedBox(height: 8),
            ...children,
          ],
        ),
      ),
    );
  }

  Widget _field(String label, String value) {
    final c = NgColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 96,
            child: Text(
              label,
              style: NgType.caption.copyWith(color: c.text3),
            ),
          ),
          Expanded(
            child: Text(value, style: NgType.bodySmall.copyWith(color: c.text)),
          ),
        ],
      ),
    );
  }
}
