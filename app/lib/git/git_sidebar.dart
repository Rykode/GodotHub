import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/api.dart';
import '../api/git.dart';
import '../design/design.dart';
import '../logic/commit_groups.dart';
import '../logic/git_features.dart';
import '../logic/settings_copy.dart';
import '../shell/git_sidebar_overlay.dart' show GitSidebarLayout;
import '../modals/commit_details_modal.dart';
import '../modals/diff_viewer_modal.dart';
import '../modals/protected_branch_modal.dart';
import '../src/rust/api/types.dart';
import '../state/app_signals.dart';
import '../state/git_status.dart' show refreshGitStatusSignal;
import '../state/settings.dart';
import '../ui/core/i18n.dart';
import '../ui/core/interaction.dart';
import '../ui/feedback/confirm_dialog.dart';
import '../ui/feedback/confirm_removal.dart';
import '../ui/feedback/modal_shell.dart';
import '../ui/feedback/toast.dart';
import '../ui/overlays/context_menu.dart';
import '../ui/overlays/menu.dart';
import '../ui/reusables/card_kit.dart';
import 'git_accounts_modal.dart';
import 'git_actions.dart';
import 'git_branch_menu.dart';
import 'git_remotes_modal.dart';
import 'git_split_dialog.dart';
import 'git_branches_tab.dart';
import 'git_changes_tab.dart';
import 'git_commit_bar.dart';
import 'git_identity_modal.dart';
import 'git_controller.dart';
import 'git_precommit_runner.dart';
import 'git_diff_pane.dart';
import 'git_header.dart';
import 'git_history_tab.dart';
import 'git_merge_banner.dart';
import 'git_sync.dart';
import 'git_undo.dart';
import '../ui/shell/smooth_scroll.dart';

export 'git_controller.dart' show gitAutoFetchInterval, isStagedChange, isUnstagedChange;

String suggestedPrBranch(String message) {
  var slug = message.split('\n').first.toLowerCase().replaceAll(RegExp('[^a-z0-9]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '');
  if (slug.length > 48) slug = slug.substring(0, 48);
  slug = slug.replaceFirst(RegExp(r'-+$'), '');
  return slug.isEmpty ? 'changes' : slug;
}

enum GitTab { changes, history, branches }

class GitSidebar extends ConsumerStatefulWidget {
  const GitSidebar({
    super.key,
    required this.project,
    this.gitStatus,
    required this.onClose,
    required this.onRefresh,
    this.onSwitchProject,
    this.connected = false,
    this.layout = const GitSidebarLayout(),
  });

  final Project project;
  final GitStatus? gitStatus;
  final VoidCallback onClose;
  final VoidCallback onRefresh;
  final Future<void> Function(Project project)? onSwitchProject;
  final bool connected;

  /// Collapsed (diffs open in a modal) or expanded (a diff pane beside the list).
  final GitSidebarLayout layout;

  /// The open tab, kept for the rest of the app run.
  static GitTab lastTab = GitTab.changes;

  /// Whether [feature] is switched on in Settings → Git. Watches the setting, so a UI that calls this from `build`
  /// disappears when the switch is turned off. Falls back to the defaults while settings load.
  static bool featureOn(WidgetRef ref, GitFeature feature) =>
      ref.watch(settingsProvider.select((s) => gitFeatureOn(s.value ?? defaultSettings, feature)));

  @override
  ConsumerState<GitSidebar> createState() => _GitSidebarState();
}

/// Unsent commit messages by project path. Kept in memory so a draft
/// survives closing and reopening the sidebar, but not an app restart.
final Map<String, String> _commitDrafts = {};

class _GitSidebarState extends ConsumerState<GitSidebar> {
  final TextEditingController _message = TextEditingController();
  final GitPrecommitRunner _precommit = GitPrecommitRunner();
  final TextEditingController _query = TextEditingController();
  late final GitRepoController _git = GitRepoController(project: widget.project, gitStatus: widget.gitStatus)
    ..onHeadChanged = (() => widget.onRefresh())
    ..onError = _fail
    ..onSwitchProject = widget.onSwitchProject;
  ({Offset position, bool visible, int key})? _menu;
  int _menuKey = 0;
  String? _diffPath;
  bool _diffStaged = false;
  bool _undoOn = false;
  bool _safeOn = false;
  bool _upgradeOn = false;
  bool _splitOn = false;
  bool _sceneOn = false;
  bool _assetOn = false;

  String get _path => widget.project.path;

  List<GitChangedFile> get _files => _git.files;

  /// The file shown in the diff pane, resolved from the current list so a committed or discarded file clears it. A rename
  /// is shown by its new path, which is the one git can diff.
  GitChangedFile? get _diffFile {
    final path = _diffPath;
    if (path == null) return null;
    for (final f in _files) {
      if (f.path == path) return GitChangedFile(path: changeTarget(f), status: f.status);
    }
    return null;
  }

  /// The side of the open file that the pane shows. When the side the user opened has no changes left (its last hunk
  /// was just staged or unstaged), it follows the changes to the other side.
  bool get _diffSideStaged {
    final file = _diffFile;
    if (file == null) return _diffStaged;
    if (_diffStaged && isStagedChange(file)) return true;
    if (!_diffStaged && isUnstagedChange(file)) return false;
    return isStagedChange(file);
  }

  List<GitBranchInfo> get _branches => _git.branches;
  List<GitLogEntry> get _commits => _git.commits;
  bool get _branchProtected => _git.branchProtected;
  GitBranchInfo? get _currentBranchInfo => _git.currentBranch;
  bool get _unpublished => _git.unpublished;

  bool get _committing => _git.busy == 'commit' || _git.busy == 'commit-pr';
  String? get _stashBusy => _git.busy == 'stash' ? 'push' : gitBusyArg(_git.busy, 'stash:');

  @override
  void initState() {
    super.initState();
    _message.text = _commitDrafts[_path] ?? '';
    _message.addListener(_saveDraft);
    _git.addListener(_dropGoneSelection);
    _git.setAutoFetch(ref.read(settingsProvider).value?.gitAutoFetch ?? false);
    _undoOn = gitFeatureOn(ref.read(settingsProvider).value ?? defaultSettings, GitFeature.undo);
    _git.setUndoEnabled(_undoOn);
    _safeOn = gitFeatureOn(ref.read(settingsProvider).value ?? defaultSettings, GitFeature.safeDiscard);
    _git.setSafeDiscardEnabled(_safeOn);
    _git.setPrStatusEnabled(gitFeatureOn(ref.read(settingsProvider).value ?? defaultSettings, GitFeature.prStatus));
    _git.setWorktreeBranchesEnabled(gitFeatureOn(ref.read(settingsProvider).value ?? defaultSettings, GitFeature.worktreeBranches));
    _git.setSceneMergeEnabled(gitFeatureOn(ref.read(settingsProvider).value ?? defaultSettings, GitFeature.sceneMerge));
    _git.start();
  }

  @override
  void didUpdateWidget(GitSidebar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.project.path != widget.project.path) _resetForProject();
    _git.onSwitchProject = widget.onSwitchProject;
    _git.switchProject(widget.project, widget.gitStatus);
  }

  @override
  void dispose() {
    _precommit.dispose();
    _git.dispose();
    _message.dispose();
    _query.dispose();
    super.dispose();
  }

  /// A committed or discarded file leaves the list for good: forget it, so it does not come back selected if it changes again.
  void _dropGoneSelection() {
    if (_diffPath != null && _diffFile == null) _diffPath = null;
  }

  void _saveDraft() {
    final text = _message.text;
    if (text.trim().isEmpty) {
      _commitDrafts.remove(_path);
    } else {
      _commitDrafts[_path] = text;
    }
  }

  /// Clears the draft of [path] once its commit of [sent] has landed, even if the sidebar moved to another project. Text the
  /// user typed since (while the pre-commit check ran) is a new message and stays.
  void _clearDraft(String path, String sent) {
    if (!mounted || path != _path) {
      if (_commitDrafts[path]?.trim() == sent) _commitDrafts.remove(path);
    } else if (_message.text.trim() == sent) {
      _message.clear();
    }
  }

  void _resetForProject() {
    // A check (or its failure panel) belongs to the project it ran in: drop it so nothing commits on the new one.
    _precommit.reset();
    setState(() {
      _menu = null;
      _diffPath = null;
    });
    _message.text = _commitDrafts[_path] ?? '';
    _query.clear();
  }

  void _notifyStatus() => AppSignals.emit(refreshGitStatusSignal);

  void _ok(String message) {
    ghToasts.pushToast(GhToastType.success, message);
  }

  void _fail(Object error) => ghToasts.pushToast(GhToastType.error, gitShortError(error));

  void _notifyDesktop(String message) {
    if (ref.read(settingsProvider).value?.desktopNotificationsEnabled ?? false) {
      Api.notify('GOLEM', message).catchError((Object _) {});
    }
  }

  Future<bool> _act(Future<void> Function() action, [String? success]) => gitAct(action, success);

  Future<void> _stashAction(Future<void> Function() action, String success) async {
    if (_stashBusy != null) return;
    await _act(action, gitTr(success));
  }

  Future<void> _stashPush() => _stashAction(_git.stash, 'changes_stashed_ok');

  Future<void> _fileAction(Future<void> Function() action, String success) => _act(action, gitTr(success));

  Future<void> _discardAll() async {
    // The Restore toast outlives this call and must act on the project the discard was made in.
    final restore = _git.snapshotRestorer;
    if (!_safeOn) {
      final ok = await confirmRemoval(
        context,
        RemovalConfirm.gitDiscardAll,
        title: gitTr('discard_all_confirm_title'),
        description: gitTr('discard_all_confirm_desc'),
        confirmLabel: gitTr('discard_all'),
        variant: GhConfirmVariant.danger,
      );
      if (!ok || !mounted) return;
    }
    await gitDiscardAct(_git.discardAll, restore, gitTr('discard_all_ok'));
  }

  Future<void> _undo(Future<void> Function() action, String success) => _act(action, gitTr(success));

  /// Takes back [entry]. Returns the reason it failed, or null when it worked (or another action was running).
  Future<String?> _runUndo(ReflogEntry entry) async {
    try {
      await _git.undo(entry);
    } on GitUndoStale {
      return gitTr('undo_stale');
    } catch (e) {
      return isBusyError(e) ? null : '$e';
    }
    _ok(gitTr('undo_action_done'));
    return null;
  }

  Future<void> _undoEntry(ReflogEntry entry) async {
    final error = await _runUndo(entry);
    if (error != null) _fail(error);
  }

  Future<void> _syncAction(GitSyncAction action) async {
    if (_git.busy != null || action == GitSyncAction.none) return;
    final publishing = _unpublished && _currentBranchInfo != null;
    final (Future<void> Function() run, String label) = switch (action) {
      GitSyncAction.publish || GitSyncAction.push => (_git.push, publishing ? gitTr('branch_published') : gitTr('pushed_ok')),
      GitSyncAction.pull => (_git.pull, gitTr('pulled_ok')),
      GitSyncAction.fetch => (_git.fetch, gitTr('fetched_ok')),
      GitSyncAction.sync => (_git.sync, gitTr('synced_ok')),
      GitSyncAction.none => (_git.fetch, ''),
    };
    if (await _act(run, label)) _notifyDesktop(label);
  }

  Future<void> _confirmForcePush() async {
    final ok = await showGhConfirmDialog(
      context,
      title: gitTr('force_push_confirm_title'),
      description: gitTr('force_push_confirm_desc'),
      confirmLabel: gitTr('force_push'),
      variant: GhConfirmVariant.danger,
    );
    if (!ok) return;
    await _act(() => _git.push(force: true), gitTr('force_pushed'));
  }

  Future<void> _disconnect(String provider) async {
    try {
      await _git.disconnect(provider);
    } catch (e) {
      _fail(e);
      rethrow;
    }
  }

  Future<void> _commit({bool force = false}) async {
    final msg = _message.text.trim();
    if (msg.isEmpty || _committing) return;
    // The identity may have been set outside the app (the core's own error message suggests `git config`).
    if (!await gitEnsureIdentity(context, _git) || !mounted) return;
    if (_branchProtected && !force) {
      _openProtectedPrompt();
      return;
    }
    final target = _commitTarget();
    if (!await _precommitGate(target)) return;
    try {
      await _git.commit(msg);
    } catch (e) {
      if (!isBusyError(e)) _fail(e);
      return;
    }
    _clearDraft(target.path, msg);
    if (mounted && _path == target.path) _query.clear();
    _ok(gitTr('committed_ok'));
  }

  /// The project and branch a commit was started for. Taken before anything is awaited.
  ({String path, String? branch}) _commitTarget() => (path: _path, branch: _git.currentBranch?.name);

  /// Whether the sidebar still points at [target]'s project and branch. An unknown branch (not loaded yet) never counts as a move.
  bool _stillOn(({String path, String? branch}) target) {
    if (!mounted || _path != target.path || _git.path != target.path) return false;
    final now = _git.currentBranch?.name;
    return target.branch == null || now == null || now == target.branch;
  }

  /// Runs the pre-commit check (when it is on, has a command and there is something to commit) in [target]'s project. True
  /// when the commit may go on: the check passed or was skipped, and the project and branch are still the ones it started
  /// for. A failing check holds the answer until the user picks Commit anyway or Close in the commit bar.
  Future<bool> _precommitGate(({String path, String? branch}) target) async {
    final settings = ref.read(settingsProvider).value ?? defaultSettings;
    final go = await _precommit.gate(
      path: target.path,
      command: settings.gitPrecommitCommand,
      enabled: gitFeatureOn(settings, GitFeature.precommitCheck),
      hasChanges: _git.files.isNotEmpty,
    );
    if (!go) return false;
    if (!_stillOn(target)) {
      if (mounted) _fail(gitTr('precommit_context_changed'));
      return false;
    }
    return true;
  }

  void _split(List<CommitGroup> groups) {
    final target = _commitTarget();
    gitSplitFlow(context, _git, groups, precommit: () => _precommitGate(target)).ignore();
  }

  void _editIdentity() => showGitIdentityModal(context, controller: _git).ignore();

  /// True when the modal that asked can close: the pull request was opened, or the commit landed and only the publish step
  /// failed (the error is toasted, and the work is safe on the new branch). A failure before the commit is thrown, so the
  /// modal shows it and stays open for another try.
  Future<bool> _commitToPullRequest(String branch) async {
    final msg = _message.text.trim();
    if (msg.isEmpty || _currentBranchInfo == null || _git.busy != null) return false;
    final target = _commitTarget();
    if (!await _precommitGate(target)) return false;
    var committed = false;
    try {
      await _git.commitToPullRequest(
        branch,
        msg,
        msg.split('\n').first,
        onCommitted: () {
          committed = true;
          _clearDraft(target.path, msg);
        },
      );
    } catch (e) {
      if (isBusyError(e)) return false;
      if (!committed) throw gitShortError(e);
      _fail(e);
      return true;
    }
    _ok(gitTr('pr_opened_ok', args: {'branch': branch}));
    return true;
  }

  void _openProtectedPrompt() {
    final current = _currentBranchInfo;
    if (current == null) return;
    showGhModal<void>(context, (modal) {
      void close() => Navigator.of(modal).pop();
      return ProtectedBranchModal(
        branch: current.name,
        suggestedBranch: suggestedPrBranch(_message.text),
        existingBranches: [for (final b in _branches) b.name],
        onCommitAnyway: () {
          close();
          _commit(force: true);
        },
        onCreatePullRequest: (branch) async {
          if (await _commitToPullRequest(branch)) close();
        },
        onClose: close,
      );
    }).ignore();
  }

  void _openDiff(String title, Future<GitDiffResult> Function() fetch) => showGhModal<void>(
    context,
    (modal) => DiffViewerModal(title: title, fetchDiff: fetch, onClose: () => Navigator.of(modal).pop()),
  ).ignore();

  void _openFileDiff(GitChangedFile file, bool staged) {
    if (widget.layout.expanded) {
      setState(() {
        _diffPath = file.path;
        _diffStaged = staged;
      });
    } else {
      final target = changeTarget(file);
      _openDiff(target, () => staged ? GitApi.fileDiffSide(_path, target, staged: true) : GitApi.fileDiff(_path, target));
    }
  }

  void _openCommit(String hash) => showGhModal<void>(
    context,
    (modal) => CommitDetailsModal(projectPath: _path, hash: hash, onClose: () => Navigator.of(modal).pop()),
  ).ignore();

  List<GhMenuItem> _menuItems() {
    void run(Future<void> Function() action) => action();
    final nothingChanged = _files.isEmpty;
    final noHistory = _commits.isEmpty;
    return [
      if (_files.any(isStagedChange))
        GhMenuItem(
          id: 'unstage-all',
          label: gitTr('unstage_all_changes'),
          icon: GhIcons.chevronUp,
          onSelected: () => run(() => _fileAction(_git.unstageAll, 'unstage_all_ok')),
        ),
      GhMenuItem(
        id: 'stage-all',
        label: gitTr('stage_all'),
        icon: GhIcons.plus,
        disabled: !_files.any(isUnstagedChange),
        onSelected: () => run(() => _fileAction(_git.stageAll, 'stage_all_ok')),
      ),
      GhMenuItem(id: 'stash', label: gitTr('stash'), icon: GhIcons.download, disabled: nothingChanged, onSelected: () => run(_stashPush)),
      GhMenuItem(
        id: 'discard-all',
        label: gitTr('discard_all'),
        icon: GhIcons.trash,
        danger: true,
        dividerAfter: true,
        disabled: nothingChanged,
        onSelected: () => run(_discardAll),
      ),
      GhMenuItem(
        id: 'undo-commit',
        label: gitTr('undo_last_commit'),
        icon: GhIcons.history,
        disabled: noHistory,
        onSelected: () => run(() => _undo(_git.undoCommit, 'undo_commit_done')),
      ),
      GhMenuItem(
        id: 'undo-pull',
        label: gitTr('undo_pull'),
        icon: GhIcons.cloudArrowDown,
        disabled: noHistory || _git.remotes.isEmpty,
        onSelected: () => run(() => _undo(_git.undoPull, 'undo_pull_done')),
      ),
    ];
  }

  List<GhMenuItem> _moreItems() => [
    GhMenuItem(
      id: 'accounts',
      label: gitTr('auth_connected_accounts'),
      icon: GhIcons.user,
      onSelected: () => showGitAccountsModal(context, auth: _git.auth, onDisconnect: _disconnect).ignore(),
    ),
    GhMenuItem(
      id: 'terminal',
      label: ghTr('open_terminal'),
      icon: GhIcons.terminal,
      dividerAfter: true,
      onSelected: () => GitApi.openTerminal(_path).catchError(_fail),
    ),
    GhMenuItem(id: 'identity', label: gitTr('identity_menu'), icon: GhIcons.user, onSelected: _editIdentity),
    GhMenuItem(
      id: 'remotes',
      label: gitTr('manage_remotes'),
      icon: GhIcons.cloud,
      onSelected: () => showGitRemotesModal(context, controller: _git).ignore(),
    ),
    ..._menuItems(),
    if (_undoOn || _safeOn || _upgradeOn)
      GhMenuItem(
        id: 'history-of-actions',
        label: gitTr('history_of_actions'),
        icon: GhIcons.history,
        onSelected: () => showGitHistorySheet(context, controller: _git, onUndo: _runUndo, upgradesEnabled: _upgradeOn).ignore(),
      ),
  ];

  @override
  Widget build(BuildContext context) {
    ref.listen(settingsProvider.select((value) => value.value?.gitAutoFetch ?? false), (_, enabled) => _git.setAutoFetch(enabled));
    ref.listen(
      settingsProvider.select((value) => gitFeatureOn(value.value ?? defaultSettings, GitFeature.undo)),
      (_, on) => _git.setUndoEnabled(on),
    );
    ref.listen(
      settingsProvider.select((value) => gitFeatureOn(value.value ?? defaultSettings, GitFeature.safeDiscard)),
      (_, on) => _git.setSafeDiscardEnabled(on),
    );
    ref.listen(
      settingsProvider.select((value) => gitFeatureOn(value.value ?? defaultSettings, GitFeature.prStatus)),
      (_, on) => _git.setPrStatusEnabled(on),
    );
    ref.listen(
      settingsProvider.select((value) => gitFeatureOn(value.value ?? defaultSettings, GitFeature.worktreeBranches)),
      (_, on) => _git.setWorktreeBranchesEnabled(on),
    );
    ref.listen(
      settingsProvider.select((value) => gitFeatureOn(value.value ?? defaultSettings, GitFeature.sceneMerge)),
      (_, on) => _git.setSceneMergeEnabled(on),
    );
    _undoOn = GitSidebar.featureOn(ref, GitFeature.undo);
    _safeOn = GitSidebar.featureOn(ref, GitFeature.safeDiscard);
    _upgradeOn = GitSidebar.featureOn(ref, GitFeature.versionSnapshot);
    _splitOn = GitSidebar.featureOn(ref, GitFeature.splitSuggestions);
    _sceneOn = GitSidebar.featureOn(ref, GitFeature.sceneDiff);
    _assetOn = GitSidebar.featureOn(ref, GitFeature.assetPreview);
    final settings = ref.watch(settingsProvider).value;
    return AnimatedBuilder(animation: _git, builder: (context, _) => _sidebar(context, settings));
  }

  void _openMenu(Offset position) => setState(() => _menu = (position: position, visible: true, key: ++_menuKey));

  void _selectTab(GitTab tab) => setState(() => GitSidebar.lastTab = tab);

  Widget _tabs(GhTheme theme) {
    Widget tab(GitTab tab, String label, int count) {
      final active = GitSidebar.lastTab == tab;
      return GhPressable(
        key: ValueKey('git-tab-${tab.name}'),
        onPressed: () => _selectTab(tab),
        onSecondaryTapUp: tab == GitTab.changes ? (details) => _openMenu(details.globalPosition) : null,
        selected: active,
        borderRadius: BorderRadius.vertical(top: Radius.circular(theme.radiusSm)),
        builder: (context, states) => GhAnimatedBox(
          padding: EdgeInsets.symmetric(horizontal: theme.space(1.5), vertical: theme.space(2)),
          border: Border(
            bottom: BorderSide(
              width: 2,
              color: active ? theme.accent : (states.highlighted ? theme.outline : theme.outline.withValues(alpha: 0)),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: theme.space(1.5),
            children: [
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.text(
                    size: GhTextSize.xs,
                    weight: GhWeight.semibold,
                    color: active || states.highlighted ? theme.ink : theme.muted,
                  ),
                ),
              ),
              GhBadge(label: '$count', mono: true, tone: active ? GhTone.accent : GhTone.muted, size: GhTextSize.x4s),
            ],
          ),
        ),
      );
    }

    return Container(
      padding: EdgeInsetsDirectional.fromSTEB(theme.space(2), theme.space(1), theme.space(2), 0),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: theme.line)),
      ),
      child: GhScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            tab(GitTab.changes, gitTr('changes_title'), _files.length),
            tab(GitTab.history, gitTr('commits_title'), _commits.length),
            tab(GitTab.branches, gitTr('branches_title'), _branches.length),
          ],
        ),
      ),
    );
  }

  Widget _body(GhTheme theme) => switch (GitSidebar.lastTab) {
    GitTab.changes => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: GitChangesTab(
            controller: _git,
            query: _query,
            onOpenDiff: _openFileDiff,
            selectedPath: widget.layout.expanded ? _diffFile?.path : null,
            selectedStaged: _diffSideStaged,
          ),
        ),
        if (_undoOn) GitUndoBar(controller: _git, onUndo: _undoEntry),
        GitCommitBar(
          controller: _git,
          message: _message,
          onCommit: _commit,
          onEditIdentity: _editIdentity,
          onSplit: _splitOn ? _split : null,
          largeFileWarning: _assetOn,
          precommit: _precommit,
        ),
      ],
    ),
    GitTab.history => GitHistoryTab(controller: _git, onOpenCommit: _openCommit, historyReachable: _safeOn),
    GitTab.branches => GitBranchesTab(
      controller: _git,
      project: widget.project,
      onSwitchProject: widget.onSwitchProject,
      onChanged: () {
        widget.onRefresh();
        _notifyStatus();
      },
    ),
  };

  Widget _sidebar(BuildContext context, AppSettings? settings) {
    final theme = GhTheme.of(context);
    final menu = _menu;
    final autoFetch = settings?.gitAutoFetch ?? false;
    final layout = widget.layout;
    final column = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GitSidebarHeader(
          title: widget.project.name,
          expanded: widget.layout.expanded,
          canExpand: widget.layout.canExpand,
          onToggleExpand: widget.layout.toggleExpand,
          onClose: widget.onClose,
          moreItems: _moreItems(),
        ),
        Container(
          padding: EdgeInsets.fromLTRB(theme.space(3), theme.space(2.5), theme.space(3), theme.space(2)),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: theme.line)),
          ),
          child: GitStatusBlock(
            controller: _git,
            onSync: _syncAction,
            onForcePush: _confirmForcePush,
            onAutoFetchChanged: (value) {
              if (settings != null) ref.read(settingsProvider.notifier).save(copySettings(settings, gitAutoFetch: value)).ignore();
            },
            autoFetch: autoFetch,
            branchButton: GitBranchMenuButton(controller: _git),
          ),
        ),
        if (_git.merging)
          Padding(
            padding: EdgeInsetsDirectional.fromSTEB(theme.space(3), theme.space(2.5), theme.space(3), 0),
            child: GitMergeBanner(controller: _git),
          ),
        _tabs(theme),
        Expanded(child: _body(theme)),
      ],
    );
    return Stack(
      children: [
        Positioned.fill(
          child: Container(
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: theme.raised,
              borderRadius: widget.connected ? null : BorderRadius.circular(theme.radiusCard),
              border: widget.connected ? BorderDirectional(start: BorderSide(color: theme.line)) : null,
            ),
            child: layout.expanded
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(width: layout.listWidth, child: column),
                      VerticalDivider(width: 1, thickness: 1, color: theme.line),
                      Expanded(
                        child: GitDiffPane(
                          projectPath: _path,
                          file: _diffFile,
                          staged: _diffSideStaged,
                          revision: _git.filesRevision,
                          enabled: _git.busy == null,
                          sceneDiff: _sceneOn,
                          assetPreview: _assetOn,
                          onOpenCommit: _openCommit,
                          onStagePatch: (patch, {required reverse}) => _git.stagePatch(patch, reverse: reverse),
                        ),
                      ),
                    ],
                  )
                : column,
          ),
        ),
        if (menu != null)
          GhContextMenu(
            key: ValueKey(menu.key),
            position: menu.position,
            visible: menu.visible,
            items: _menuItems(),
            onClose: () => setState(() => _menu = (position: menu.position, visible: false, key: menu.key)),
            onExited: () {
              if (_menu?.key == menu.key) setState(() => _menu = null);
            },
          ),
      ],
    );
  }
}
