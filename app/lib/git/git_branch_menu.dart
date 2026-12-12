import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../design/design.dart';
import '../modals/create_worktree_modal.dart';
import '../logic/worktree_paths.dart';
import '../src/rust/api/types.dart';
import '../ui/feedback/confirm_dialog.dart';
import '../ui/feedback/confirm_removal.dart';
import '../ui/feedback/modal_shell.dart';
import '../ui/controls/text_input.dart';
import '../ui/core/i18n.dart';
import '../ui/core/interaction.dart';
import '../ui/feedback/toast.dart';
import '../ui/overlays/context_menu.dart';
import '../ui/overlays/menu.dart';
import '../ui/reusables/state_panel.dart';
import '../ui/shell/smooth_scroll.dart';
import 'git_actions.dart';
import 'git_controller.dart';
import 'git_merge_dialog.dart';
import 'git_pr_status.dart';
import 'git_rebase.dart';
import 'git_worktree_branches.dart';

class GitBranchMenuButton extends StatefulWidget {
  const GitBranchMenuButton({super.key, required this.controller});

  final GitRepoController controller;

  static const double minMenuWidth = 260;

  @override
  State<GitBranchMenuButton> createState() => _GitBranchMenuButtonState();
}

class _GitBranchMenuButtonState extends State<GitBranchMenuButton> {
  final OverlayPortalController _portal = OverlayPortalController();
  final Object _group = Object();
  final TextEditingController _search = TextEditingController();
  final TextEditingController _newBranch = TextEditingController();
  bool _newBranchMode = false;
  late String _path = widget.controller.path;

  GitRepoController get _git => widget.controller;

  @override
  void initState() {
    super.initState();
    _git.addListener(_onController);
    _search.addListener(_changed);
    _newBranch.addListener(_changed);
  }

  @override
  void didUpdateWidget(GitBranchMenuButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onController);
      widget.controller.addListener(_onController);
      _onController();
    }
  }

  @override
  void dispose() {
    _git.removeListener(_onController);
    _search.dispose();
    _newBranch.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  /// A project switch must not leave the old project's menu or half-typed branch name open.
  void _onController() {
    if (_path == _git.path) return;
    _path = _git.path;
    // Deferred: this can run while the tree is building (didUpdateWidget), where hiding the portal or clearing a
    // controller would notify listeners mid-build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_portal.isShowing) _portal.hide();
      _search.clear();
      _newBranch.clear();
      setState(() => _newBranchMode = false);
    });
  }

  void _toggle() {
    if (_portal.isShowing) {
      _close();
    } else {
      _portal.show();
      setState(() {});
    }
  }

  void _close() {
    if (_portal.isShowing) _portal.hide();
    _search.clear();
    if (mounted) setState(() {});
  }

  Future<void> _create() async {
    final name = _newBranch.text.trim();
    if (name.isEmpty || _git.busy != null) return;
    if (!await gitAct(() => _git.createBranch(name))) return;
    if (!mounted) return;
    _newBranch.clear();
    setState(() => _newBranchMode = false);
    ghToasts.pushToast(GhToastType.success, gitTr('branch_created'));
  }

  Widget _hint(GhTheme theme, String text) => Padding(
    padding: EdgeInsets.symmetric(horizontal: theme.space(2.5), vertical: theme.space(2)),
    child: Text(
      text,
      style: theme.text(size: GhTextSize.x2s, color: theme.mutedText(0.5)),
    ),
  );

  /// At least [GitBranchMenuButton.minMenuWidth] so branch names are readable, but never wider than the window
  /// allows from the trigger's start edge.
  double _menuWidth(BuildContext context, Rect anchor) {
    final window = MediaQuery.sizeOf(context).width;
    final room = Directionality.of(context) == TextDirection.rtl ? anchor.right : window - anchor.left;
    return math.min(math.max(anchor.width, GitBranchMenuButton.minMenuWidth), math.max(anchor.width, room - 8));
  }

  Widget _menu(GhTheme theme, double width) {
    final query = _search.text.trim().toLowerCase();
    final branches = [
      for (final b in _git.branches)
        if (query.isEmpty || b.name.toLowerCase().contains(query)) b,
    ];
    final rows = <Widget>[];
    if (_git.branchesLoading) {
      rows.add(_hint(theme, ghTr('loading')));
    } else if (_git.branches.isEmpty && _git.branchesError) {
      rows.add(GhStatePanel.error(title: ghTr('app_error_title'), compact: true, onRetry: _git.retryRefs));
    } else if (branches.isEmpty) {
      rows.add(_hint(theme, gitTr('no_branches')));
    } else {
      for (final b in branches) {
        rows.add(GitBranchRow(key: ValueKey(b.name), controller: _git, branch: b, onBeforeSwitch: _close));
      }
    }
    final footer = _newBranchMode
        ? Row(
            spacing: theme.space(1),
            children: [
              Expanded(
                child: GhTextInput(
                  controller: _newBranch,
                  autofocus: true,
                  size: GhTextSize.x2s,
                  placeholder: gitTr('new_branch_placeholder'),
                  onSubmitted: (_) => _create(),
                  onKeyEvent: (node, event) {
                    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) {
                      _newBranch.clear();
                      setState(() => _newBranchMode = false);
                      return KeyEventResult.handled;
                    }
                    return KeyEventResult.ignored;
                  },
                  background: theme.base,
                  borderColor: theme.outline.withValues(alpha: 0.5),
                  focusBorderColor: theme.accentDim,
                  borderRadius: BorderRadius.circular(theme.radiusItem),
                  padding: EdgeInsets.symmetric(horizontal: theme.space(2), vertical: theme.space(1.5)),
                ),
              ),
              GitIconAction(
                tooltip: gitTr('new_branch_btn'),
                icon: GhIcons.check,
                hover: theme.mintText,
                size: 3.5,
                pad: 1.5,
                onPressed: _newBranch.text.trim().isEmpty ? null : _create,
              ),
            ],
          )
        : GhPressable(
            onPressed: () => setState(() => _newBranchMode = true),
            borderRadius: BorderRadius.circular(theme.radiusItem),
            builder: (context, states) => GhAnimatedBox(
              color: states.active ? theme.raised : theme.raised.withValues(alpha: 0),
              borderRadius: BorderRadius.circular(theme.radiusItem),
              padding: EdgeInsets.symmetric(horizontal: theme.space(2), vertical: theme.space(1.5)),
              child: Row(
                spacing: theme.space(1.5),
                children: [
                  GhIcon(GhIcons.plus, size: theme.space(3), color: theme.accent),
                  Text(
                    gitTr('new_branch_label'),
                    style: theme.text(size: GhTextSize.x2s, weight: GhWeight.medium, color: states.active ? theme.ink : theme.muted),
                  ),
                ],
              ),
            ),
          );
    return TapRegion(
      groupId: _group,
      onTapOutside: (_) => _close(),
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: (node, event) {
          if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) {
            _close();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: Material(
          type: MaterialType.transparency,
          child: Container(
            width: width,
            constraints: BoxConstraints(maxHeight: theme.space(64)),
            padding: EdgeInsets.all(theme.space(1.5)),
            decoration: BoxDecoration(
              color: theme.overlay,
              borderRadius: BorderRadius.circular(theme.radiusCard),
              border: Border.all(color: theme.outline.withValues(alpha: 0.5)),
              boxShadow: GhShadows.md(Colors.black.withValues(alpha: 0.1)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              spacing: theme.space(1),
              children: [
                GhTextInput(
                  controller: _search,
                  size: GhTextSize.x2s,
                  placeholder: ghTr('search'),
                  semanticLabel: ghTr('search'),
                  background: theme.base,
                  borderColor: theme.outline.withValues(alpha: 0.5),
                  focusBorderColor: theme.accentDim,
                  borderRadius: BorderRadius.circular(theme.radiusItem),
                  padding: EdgeInsets.symmetric(horizontal: theme.space(2), vertical: theme.space(1.5)),
                ),
                Flexible(
                  child: GhScrollView(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: rows),
                  ),
                ),
                Container(
                  padding: EdgeInsets.only(top: theme.space(1)),
                  decoration: BoxDecoration(
                    border: Border(top: BorderSide(color: theme.outline.withValues(alpha: 0.4))),
                  ),
                  child: footer,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return ListenableBuilder(
      listenable: _git,
      builder: (context, _) {
        final open = _portal.isShowing;
        final current = gitBusyArg(_git.busy, 'switch:') ?? _git.currentBranchName;
        return OverlayPortal.overlayChildLayoutBuilder(
          controller: _portal,
          overlayLocation: OverlayChildLocation.rootOverlay,
          overlayChildBuilder: (context, info) {
            final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
            final width = _menuWidth(context, anchor);
            final rtl = Directionality.of(context) == TextDirection.rtl;
            return Stack(
              children: [
                Positioned(left: rtl ? anchor.right - width : anchor.left, top: anchor.bottom + theme.space(1), child: _menu(theme, width)),
              ],
            );
          },
          child: TapRegion(
            groupId: _group,
            child: GhPressable(
              onPressed: _toggle,
              expanded: open,
              borderRadius: BorderRadius.circular(theme.radiusItem),
              builder: (context, states) => GhAnimatedBox(
                color: states.active ? theme.raised : theme.raised.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(theme.radiusItem),
                border: Border.all(color: theme.outline.withValues(alpha: 0.5)),
                padding: EdgeInsets.symmetric(horizontal: theme.space(2.5), vertical: theme.space(2)),
                child: Row(
                  spacing: theme.space(1.5),
                  children: [
                    GhIcon(GhIcons.gitBranch, size: theme.space(3), color: theme.accent),
                    Expanded(
                      child: Text(
                        current,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.text(size: GhTextSize.x2s, weight: GhWeight.semibold, color: theme.ink),
                      ),
                    ),
                    AnimatedRotation(
                      turns: open ? 0.5 : 0,
                      duration: GhDurations.iconTransform,
                      child: GhIcon(GhIcons.chevronDown, size: theme.space(3), color: theme.muted.withValues(alpha: 0.6)),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// A branch row with switch, publish and delete, shared by the branch menu and the Branches tab.
class GitBranchRow extends StatefulWidget {
  const GitBranchRow({super.key, required this.controller, required this.branch, this.onBeforeSwitch});

  final GitRepoController controller;
  final GitBranchInfo branch;

  /// Called right before a switch starts, so a popup can close itself.
  final VoidCallback? onBeforeSwitch;

  @override
  State<GitBranchRow> createState() => _GitBranchRowState();
}

class _GitBranchRowState extends State<GitBranchRow> {
  bool _hovered = false;
  bool _focused = false;

  GitRepoController get _git => widget.controller;

  Future<void> _switch() async {
    final name = widget.branch.name;
    if (_git.busy != null || widget.branch.isCurrent) return;
    widget.onBeforeSwitch?.call();
    await gitAct(() => _git.switchBranch(name), gitTr('switched_ok', args: {'branch': name}));
  }

  Future<void> _delete() async {
    if (_git.busy != null) return;
    final name = widget.branch.name;
    final ok = await confirmRemoval(
      context,
      RemovalConfirm.gitBranchDelete,
      title: gitTr('delete_branch_title', args: {'branch': name}),
      description: gitTr('delete_branch_desc'),
      confirmLabel: gitTr('delete_branch'),
      variant: GhConfirmVariant.danger,
    );
    if (!ok || !mounted) return;
    await gitAct(() => _git.deleteBranch(name), gitTr('branch_deleted'));
  }

  bool get _canMerge =>
      !widget.branch.isCurrent && !GitRepoController.isDetachedLabel(widget.branch.name) && !_git.merging && !_git.detached;

  Future<void> _merge() async {
    if (_git.busy != null || !_canMerge) return;
    widget.onBeforeSwitch?.call();
    await gitMergeInto(context, _git, widget.branch.name);
  }

  bool get _canRebase => _canMerge;

  Future<void> _rebase() async {
    if (_git.busy != null || !_canRebase) return;
    widget.onBeforeSwitch?.call();
    await gitRebaseOnto(context, _git, widget.branch.name);
  }

  /// Whether a worktree can be made for this branch: it is not checked out anywhere, and its name can be a folder name,
  /// which is how git picks an existing branch for a new worktree.
  bool get _canCreateWorktree =>
      _git.worktreeBranchesOn &&
      !widget.branch.isCurrent &&
      !GitRepoController.isDetachedLabel(widget.branch.name) &&
      branchFitsWorktreeFolder(widget.branch.name) &&
      normalizeWorktreePath(branchWorktreePath(_git.worktreeRoot, widget.branch.name)) != normalizeWorktreePath(_git.worktreeRoot) &&
      _git.worktreeOf(widget.branch.name) == null;

  Future<void> _createWorktree() async {
    if (_git.busy != null || !_canCreateWorktree) return;
    final branch = widget.branch.name;
    final root = _git.worktreeRoot;
    widget.onBeforeSwitch?.call();
    await showGhModal<void>(
      context,
      (modal) => CreateWorktreeModal(
        repositoryPath: root,
        existingBranch: branch,
        onClose: () => Navigator.of(modal).pop(),
        onCreated: () {
          Navigator.of(modal).pop();
          _git.refreshWorktrees();
          _git.onHeadChanged?.call();
          ghToasts.pushToast(GhToastType.success, gitTr('worktree_created_ok'));
        },
      ),
    );
  }

  Future<void> _openInGodot() async {
    final other = _git.worktreeOf(widget.branch.name);
    final switchTo = _git.onSwitchProject;
    if (other == null || other.missing || switchTo == null || _git.busy != null) return;
    widget.onBeforeSwitch?.call();
    try {
      await openWorktreeInGodot(_git.project, _git.worktreeRoot, other.worktree, switchTo);
    } catch (e) {
      ghToasts.pushToast(GhToastType.error, gitShortError(e));
    }
  }

  Future<void> _publish() async {
    if (_git.busy != null) return;
    await gitAct(() => _git.publishBranch(widget.branch.name), gitTr('branch_published'));
  }

  Widget content(GhTheme theme, String name, bool highlighted, bool switching) {
    final current = widget.branch.isCurrent;
    return GhAnimatedBox(
      color: current
          ? theme.accent.withValues(alpha: 0.1)
          : (highlighted ? theme.raised.withValues(alpha: 0.6) : theme.raised.withValues(alpha: 0)),
      borderRadius: BorderRadius.circular(theme.radiusItem),
      padding: EdgeInsetsDirectional.fromSTEB(theme.space(2), theme.space(1.5), theme.space(1), theme.space(1.5)),
      child: Row(
        spacing: theme.space(1.5),
        children: [
          GhIcon(GhIcons.gitBranch, size: theme.space(3), color: current ? theme.accent : theme.muted.withValues(alpha: 0.4)),
          Expanded(
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.text(size: GhTextSize.x2s, weight: GhWeight.medium, color: current || highlighted ? theme.ink : theme.muted),
            ),
          ),
          if (_git.worktreeOf(name) case final other?) GitWorktreeBadge(key: const ValueKey('git-worktree-badge'), entry: other),
          if (switching)
            Text(
              ghTr('git:switching'),
              style: theme.text(size: GhTextSize.x3s, color: theme.mutedText(0.5)),
            ),
          if (current) GhIcon(GhIcons.check, size: theme.space(3), color: theme.accent),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final branch = widget.branch;
    final name = branch.name;
    final current = branch.isCurrent;
    final idle = _git.busy == null;
    final switching = gitBusyArg(_git.busy, 'switch:') == name;
    final publishing = gitBusyArg(_git.busy, 'publish:') == name;
    final deleting = gitBusyArg(_git.busy, 'delete:') == name;
    final merging = gitBusyArg(_git.busy, 'merge:') == name;
    final inWorktree = _git.worktreeOf(name);
    final trailing = <Widget>[
      if (inWorktree != null && _git.onSwitchProject != null)
        GitIconAction(
          tooltip: inWorktree.missing ? gitTr('worktree_folder_missing') : gitTr('worktree_open_editor'),
          icon: GhIcons.externalLink,
          hover: theme.accent,
          onPressed: inWorktree.missing ? null : _openInGodot,
        ),
      if (_canRebase)
        GitIconAction(
          key: ValueKey('git-branch-rebase:$name'),
          tooltip: gitTr('rebase_onto'),
          icon: GhIcons.gitBranch,
          hover: theme.accent,
          onPressed: idle ? _rebase : null,
        ),
      if (_canCreateWorktree)
        GitIconAction(
          tooltip: gitTr('create_worktree_from_branch'),
          icon: GhIcons.clone,
          hover: theme.accent,
          onPressed: idle ? _createWorktree : null,
        ),
      if (_canMerge)
        GitIconAction(
          tooltip: gitTr('merge_into_current'),
          icon: GhIcons.node,
          hover: theme.accent,
          spin: merging,
          onPressed: idle ? _merge : null,
        ),
      if (!branch.hasUpstream && !GitRepoController.isDetachedLabel(name) && _git.remotes.isNotEmpty)
        GitIconAction(
          tooltip: gitTr('publish_branch'),
          icon: GhIcons.arrowUp,
          hover: theme.accent,
          spin: publishing,
          onPressed: idle ? _publish : null,
        ),
      if (!current)
        GitIconAction(
          tooltip: gitTr('delete_branch'),
          icon: GhIcons.trash,
          hover: theme.danger,
          spin: deleting,
          onPressed: idle ? _delete : null,
        ),
    ];
    final reveal = !current && branch.hasUpstream;
    return GhContextMenuArea(
      enabled: _canMerge || _canRebase || (inWorktree != null && _git.onSwitchProject != null) || _canCreateWorktree,
      compact: true,
      dropBelow: true,
      items: () => [
        if (_canMerge)
          GhMenuItem(id: 'merge', label: gitTr('merge_into_current'), icon: GhIcons.node, disabled: _git.busy != null, onSelected: _merge),
        if (_canRebase)
          GhMenuItem(id: 'rebase', label: gitTr('rebase_onto'), icon: GhIcons.gitBranch, disabled: _git.busy != null, onSelected: _rebase),
        if (_git.worktreeOf(name) case final other?)
          GhMenuItem(
            id: 'open-worktree',
            label: gitTr('worktree_open_editor'),
            icon: GhIcons.externalLink,
            disabled: other.missing,
            onSelected: _openInGodot,
          ),
        if (_canCreateWorktree)
          GhMenuItem(
            id: 'create-worktree',
            label: gitTr('create_worktree_from_branch'),
            icon: GhIcons.clone,
            disabled: _git.busy != null,
            onSelected: _createWorktree,
          ),
      ],
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onFocusChange: (value) => setState(() => _focused = value),
          child: Row(
            children: [
              Expanded(
                child: current
                    ? content(theme, name, true, switching)
                    : GhPressable(
                        onPressed: idle ? _switch : null,
                        disabledOpacity: 0.4,
                        disabledCursor: SystemMouseCursors.forbidden,
                        borderRadius: BorderRadius.circular(theme.radiusItem),
                        builder: (context, states) => content(theme, name, states.highlighted, switching),
                      ),
              ),
              if (_git.prStatusOf(name) case final ci? when !ci.isEmpty)
                Padding(
                  padding: EdgeInsetsDirectional.only(end: theme.space(1)),
                  child: GitPrStatusChip(status: ci),
                ),
              if (trailing.isNotEmpty)
                Padding(
                  padding: EdgeInsetsDirectional.only(end: theme.space(1)),
                  child: IgnorePointer(
                    ignoring: reveal && !_hovered && !_focused,
                    child: Opacity(
                      opacity: !reveal || _hovered || _focused ? 1 : 0,
                      child: Row(mainAxisSize: MainAxisSize.min, children: trailing),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
