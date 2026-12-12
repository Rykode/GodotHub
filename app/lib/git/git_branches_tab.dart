import 'package:material_ui/material_ui.dart';

import '../api/git.dart';
import '../design/design.dart';
import '../modals/diff_viewer_modal.dart';
import '../src/rust/api/types.dart';
import '../ui/controls/spin.dart';
import '../ui/controls/text_input.dart';
import '../ui/core/i18n.dart';
import '../ui/core/tooltip.dart';
import '../ui/feedback/confirm_dialog.dart';
import '../ui/feedback/confirm_removal.dart';
import '../ui/feedback/modal_shell.dart';
import '../ui/reusables/state_panel.dart';
import '../ui/shell/smooth_scroll.dart';
import 'git_actions.dart';
import 'git_branch_menu.dart';
import 'git_commit_bar.dart';
import 'git_controller.dart';
import 'git_section.dart';
import 'git_tags_section.dart';
import 'git_worktrees.dart';

/// Branches, worktrees and stashes of the open repository in one scrolling list.
class GitBranchesTab extends StatefulWidget {
  const GitBranchesTab({
    super.key,
    required this.controller,
    required this.project,
    required this.onSwitchProject,
    required this.onChanged,
  });

  final GitRepoController controller;
  final Project project;
  final Future<void> Function(Project)? onSwitchProject;
  final VoidCallback onChanged;

  @override
  State<GitBranchesTab> createState() => _GitBranchesTabState();
}

class _GitBranchesTabState extends State<GitBranchesTab> {
  final TextEditingController _search = TextEditingController();
  late String _path = widget.controller.path;

  GitRepoController get _git => widget.controller;

  @override
  void initState() {
    super.initState();
    _search.addListener(_changed);
    _git.addListener(_onController);
  }

  @override
  void didUpdateWidget(GitBranchesTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onController);
      widget.controller.addListener(_onController);
      _onController();
    }
  }

  /// A project switch clears the search; deferred so it never notifies while the tree is building.
  void _onController() {
    if (_path == _git.path) return;
    _path = _git.path;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _search.text.isNotEmpty) _search.clear();
    });
  }

  @override
  void dispose() {
    _git.removeListener(_onController);
    _search.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _openStashDiff(String title, int index) => showGhModal<void>(
    context,
    (modal) => DiffViewerModal(title: title, fetchDiff: () => GitApi.stashShow(_git.path, index), onClose: () => Navigator.of(modal).pop()),
  ).ignore();

  Future<void> _stashAction(Future<void> Function() action, String success) async {
    if (_git.busy != null) return;
    await gitAct(action, gitTr(success));
  }

  Future<void> _dropStash(int index, String ref) async {
    if (_git.busy != null) return;
    final ok = await confirmRemoval(
      context,
      RemovalConfirm.gitStashDrop,
      title: gitTr('drop_stash_title', args: {'stash': ref}),
      description: gitTr('drop_stash_desc'),
      confirmLabel: gitTr('drop_stash'),
      variant: GhConfirmVariant.danger,
    );
    if (!ok || !mounted) return;
    await _stashAction(() => _git.stashDrop(index), 'stash_dropped_ok');
  }

  Widget _branchesSection(GhTheme theme) {
    final query = _search.text.trim().toLowerCase();
    final branches = [
      for (final b in _git.branches)
        if (query.isEmpty || b.name.toLowerCase().contains(query)) b,
    ];
    return GitSection(
      title: gitTr('branches_title'),
      count: _git.branches.length,
      storageKey: 'git-sidebar-branches',
      children: [
        GhTextInput(
          key: const ValueKey('git-branches-search'),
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
        if (_git.branchesLoading)
          _hint(theme, ghTr('loading'))
        else if (_git.branches.isEmpty && _git.branchesError)
          GhStatePanel.error(title: ghTr('app_error_title'), compact: true, onRetry: _git.retryRefs)
        else if (branches.isEmpty)
          _hint(theme, gitTr('no_branches'))
        else
          for (final b in branches) GitBranchRow(key: ValueKey(b.name), controller: _git, branch: b),
      ],
    );
  }

  Widget _hint(GhTheme theme, String text) => Padding(
    padding: EdgeInsets.symmetric(horizontal: theme.space(2.5), vertical: theme.space(2)),
    child: Text(
      text,
      style: theme.text(size: GhTextSize.x2s, color: theme.mutedText(0.5)),
    ),
  );

  Widget _stashesSection(GhTheme theme) {
    final busy = _git.busy != null;
    final pushing = _git.busy == 'stash';
    final stashes = _git.stashes;
    return GitSection(
      title: gitTr('stashes_title'),
      count: stashes.length,
      storageKey: 'git-sidebar-stashes',
      children: [
        DashedAction(
          label: pushing ? gitTr('stashing') : gitTr('stash'),
          icon: pushing
              ? GhSpinning(
                  child: GhIcon(GhIcons.download, size: theme.space(3.5), color: theme.muted),
                )
              : GhIcon(GhIcons.download, size: theme.space(3.5), color: theme.muted),
          onPressed: busy || _git.files.isEmpty ? null : () => _stashAction(_git.stash, 'changes_stashed_ok'),
        ),
        if (stashes.isEmpty && _git.stashesError)
          GhStatePanel.error(title: ghTr('app_error_title'), compact: true, onRetry: _git.retryRefs)
        else
          for (final s in stashes) _stashRow(theme, s, busy),
      ],
    );
  }

  Widget _stashRow(GhTheme theme, GitStashEntry s, bool busy) {
    final index = s.index.toInt();
    final ref = 'stash@{$index}';
    final label = s.message.isNotEmpty ? s.message : ref;
    return GitHoverRow(
      key: ValueKey(index),
      bordered: true,
      onPressed: () => _openStashDiff(ref, index),
      actions: [
        GitIconAction(
          tooltip: gitTr('apply_stash'),
          icon: GhIcons.play,
          hover: theme.mint,
          spin: _git.busy == 'stash:apply:$index',
          onPressed: busy ? null : () => _stashAction(() => _git.stashApply(index), 'stash_applied_ok'),
        ),
        GitIconAction(
          tooltip: gitTr('pop_stash'),
          icon: GhIcons.chevronUp,
          hover: theme.amber,
          spin: _git.busy == 'stash:pop:$index',
          onPressed: busy ? null : () => _stashAction(() => _git.stashPop(index), 'stash_popped_ok'),
        ),
        GitIconAction(
          tooltip: gitTr('drop_stash'),
          icon: GhIcons.trash,
          hover: theme.danger,
          spin: _git.busy == 'stash:drop:$index',
          onPressed: busy ? null : () => _dropStash(index, ref),
        ),
      ],
      child: Row(
        spacing: theme.space(1.5),
        children: [
          GhIcon(GhIcons.download, size: theme.space(3), color: theme.muted.withValues(alpha: 0.4)),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                GhTooltip(
                  message: label,
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.text(size: GhTextSize.x2s, color: theme.ink),
                  ),
                ),
                GhTooltip(
                  message: ref,
                  child: Text(
                    ref,
                    style: theme.text(size: GhTextSize.x4s, mono: true, color: theme.mutedText(0.5)),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget? _remotes(GhTheme theme) {
    if (_git.remotesLoading) return null;
    final remotes = _git.remotes;
    if (remotes.isEmpty && _git.remotesError) {
      return GhStatePanel.error(title: ghTr('app_error_title'), compact: true, onRetry: _git.retryRefs);
    }
    if (remotes.isEmpty) return DashedNote(text: gitTr('no_remotes'));
    if (remotes.length < 2) return null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: theme.space(1),
      children: [
        for (final r in remotes.skip(1))
          Column(
            key: ValueKey(r.name),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: theme.space(0.5),
            children: [
              Padding(
                padding: EdgeInsets.symmetric(horizontal: theme.space(1)),
                child: Text(
                  r.name,
                  style: theme.text(size: GhTextSize.x4s, weight: GhWeight.semibold, color: theme.mutedText(0.6), letterSpacingEm: 0.05),
                ),
              ),
              GitRemoteLink(remote: r, showName: true),
            ],
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return ListenableBuilder(
      listenable: _git,
      builder: (context, _) {
        final remotes = _remotes(theme);
        return GhScrollView(
          padding: EdgeInsets.all(theme.space(3)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: theme.space(3),
            children: [
              ?remotes,
              _branchesSection(theme),
              GitTagsSection(controller: _git),
              GitWorktrees(
                key: ValueKey(_git.path),
                controller: _git,
                project: widget.project,
                onSwitchProject: widget.onSwitchProject,
                onChanged: () {
                  widget.onChanged();
                  _git.refreshWorktrees();
                },
              ),
              _stashesSection(theme),
            ],
          ),
        );
      },
    );
  }
}

class DashedNote extends StatelessWidget {
  const DashedNote({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: theme.space(2), vertical: theme.space(1.5)),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(theme.radiusItem),
        border: Border.all(color: theme.outline.withValues(alpha: 0.6)),
      ),
      child: Text(
        text,
        style: theme.text(size: GhTextSize.x3s, color: theme.mutedText(0.5)),
      ),
    );
  }
}
