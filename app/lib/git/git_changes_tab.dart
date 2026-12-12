import 'package:material_ui/material_ui.dart';

import '../design/design.dart';
import '../logic/commit_groups.dart' show changeTarget;
import '../src/rust/api/types.dart';
import '../ui/controls/checkbox.dart';
import '../ui/core/button.dart';
import '../ui/controls/text_input.dart';
import '../ui/core/i18n.dart';
import '../ui/core/tooltip.dart';
import '../ui/feedback/confirm_dialog.dart';
import '../ui/overlays/context_menu.dart';
import '../ui/overlays/menu.dart';
import '../ui/reusables/state_panel.dart';
import '../ui/shell/smooth_scroll.dart';
import 'git_actions.dart';
import 'git_controller.dart';
import 'git_ignore_dialog.dart';
import 'scene_merge_view.dart';

typedef _Item = ({GitChangedFile? file, bool staged, int count});

/// The Changes tab: a filter, then the Staged and Changes groups in one virtualized list.
class GitChangesTab extends StatefulWidget {
  const GitChangesTab({
    super.key,
    required this.controller,
    required this.onOpenDiff,
    required this.query,
    this.selectedPath,
    this.selectedStaged = false,
  });

  final GitRepoController controller;
  final void Function(GitChangedFile file, bool staged) onOpenDiff;
  final TextEditingController query;

  /// The file whose diff is open in the expanded pane, highlighted in the list.
  final String? selectedPath;

  /// Which of the two rows of a file with staged and unstaged changes is open.
  final bool selectedStaged;

  @override
  State<GitChangesTab> createState() => _GitChangesTabState();
}

class _GitChangesTabState extends State<GitChangesTab> {
  final GhSmoothScrollController _scroll = GhSmoothScrollController();
  List<GitChangedFile>? _cachedFiles;
  String? _cachedQuery;
  List<_Item> _items = const [];

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
    widget.query.addListener(_changed);
  }

  @override
  void didUpdateWidget(GitChangesTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
    }
    if (oldWidget.query != widget.query) {
      oldWidget.query.removeListener(_changed);
      widget.query.addListener(_changed);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    widget.query.removeListener(_changed);
    _scroll.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  String get _filter => widget.query.text.trim().toLowerCase();

  /// Every item, group headers included, has the height of one file row, so the list can jump anywhere without
  /// laying out the rows in between. Rebuilt only when the file list or the filter changes, so busy updates and
  /// hover stay cheap with thousands of files.
  List<_Item> _rows() {
    final files = widget.controller.files;
    final query = _filter;
    if (identical(files, _cachedFiles) && query == _cachedQuery) return _items;
    final staged = <_Item>[];
    final unstaged = <_Item>[];
    for (final f in files) {
      if (query.isNotEmpty && !f.path.toLowerCase().contains(query)) continue;
      if (isStagedChange(f)) staged.add((file: f, staged: true, count: 0));
      if (isUnstagedChange(f)) unstaged.add((file: f, staged: false, count: 0));
    }
    _cachedFiles = files;
    _cachedQuery = query;
    return _items = [
      if (staged.isNotEmpty) (file: null, staged: true, count: staged.length),
      ...staged,
      if (unstaged.isNotEmpty) (file: null, staged: false, count: unstaged.length),
      ...unstaged,
    ];
  }

  Widget _panel(GhTheme theme, Widget panel) => GhScrollView(padding: EdgeInsets.all(theme.space(3)), child: panel);

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final git = widget.controller;
    if (git.files.isEmpty) {
      if (git.changesLoading) return _panel(theme, GhStatePanel.loading(title: ghTr('checking_changes'), compact: true));
      if (git.changesError) {
        return _panel(theme, GhStatePanel.error(title: ghTr('app_error_title'), compact: true, onRetry: git.retryChanges));
      }
      return _panel(theme, GhStatePanel.empty(title: gitTr('working_tree_clean'), icon: GhIcons.check, compact: true));
    }
    final items = _rows();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // The last reload failed, so the list may be out of date.
        if (git.changesError) _staleNotice(theme, git),
        Padding(
          padding: EdgeInsetsDirectional.fromSTEB(theme.space(3), theme.space(2.5), theme.space(3), theme.space(1)),
          child: GhTextInput(
            key: const ValueKey('git-changes-filter'),
            controller: widget.query,
            size: GhTextSize.x2s,
            placeholder: gitTr('filter_changes'),
            semanticLabel: gitTr('filter_changes'),
            background: theme.base.withValues(alpha: 0.5),
            borderColor: theme.outline.withValues(alpha: 0.5),
            focusBorderColor: theme.accentDim,
            borderRadius: BorderRadius.circular(theme.radiusItem),
            padding: EdgeInsets.symmetric(horizontal: theme.space(2.5), vertical: theme.space(1.5)),
          ),
        ),
        Expanded(
          child: items.isEmpty
              ? _panel(theme, GhStatePanel.empty(title: gitTr('no_matching_changes'), icon: GhIcons.search, compact: true))
              : ListView.builder(
                  key: const ValueKey('git-changes-list'),
                  controller: _scroll,
                  padding: EdgeInsetsDirectional.fromSTEB(theme.space(2), 0, theme.space(2), theme.space(2)),
                  itemCount: items.length,
                  prototypeItem: GitChangeRow(
                    file: const GitChangedFile(path: 'prototype.gd', status: ' M'),
                    staged: false,
                    controller: git,
                    onOpenDiff: widget.onOpenDiff,
                  ),
                  itemBuilder: (context, index) {
                    final item = items[index];
                    final file = item.file;
                    if (file == null) return _groupHeader(theme, staged: item.staged, count: item.count);
                    return GitChangeRow(
                      key: ValueKey('${item.staged ? 's' : 'u'}:${file.path}'),
                      file: file,
                      staged: item.staged,
                      controller: git,
                      onOpenDiff: widget.onOpenDiff,
                      selected: changeTarget(file) == widget.selectedPath && item.staged == widget.selectedStaged,
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _staleNotice(GhTheme theme, GitRepoController git) => Padding(
    key: const ValueKey('git-changes-stale'),
    padding: EdgeInsetsDirectional.fromSTEB(theme.space(3), theme.space(2), theme.space(3), 0),
    child: Row(
      spacing: theme.space(2),
      children: [
        GhIcon(GhIcons.alertTriangle, size: theme.space(3.5), color: theme.amberText),
        Expanded(
          child: Text(
            ghTr('app_error_title'),
            style: theme.text(size: GhTextSize.x2s, color: theme.amberText),
          ),
        ),
        GhButton(
          onPressed: git.changesLoading ? null : git.retryChanges,
          label: ghTr('retry'),
          variant: GhButtonVariant.outline,
          size: GhTextSize.x2s,
        ),
      ],
    ),
  );

  Widget _groupHeader(GhTheme theme, {required bool staged, required int count}) {
    final git = widget.controller;
    final label = staged ? gitTr('staged_changes') : gitTr('changes_title');
    final action = staged ? gitTr('unstage_all_changes') : gitTr('stage_all');
    final filtered = _filter.isNotEmpty;
    final enabled = git.busy == null && !filtered;
    final style = theme.text(size: GhTextSize.x3s, weight: GhWeight.semibold, color: theme.mutedText(0.7));
    return Padding(
      padding: EdgeInsetsDirectional.fromSTEB(theme.space(1.5), 0, theme.space(2.5), 0),
      child: Row(
        spacing: theme.space(2),
        children: [
          GhTooltip(
            message: filtered ? gitTr('group_action_filtered') : action,
            child: GhCheckbox(
              checked: staged,
              label: action,
              onChanged: enabled
                  ? (_) => gitAct(staged ? git.unstageAll : git.stageAll, staged ? gitTr('unstage_all_ok') : gitTr('stage_all_ok'))
                  : null,
            ),
          ),
          Expanded(
            child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
          ),
          Text(
            '$count',
            style: theme.text(size: GhTextSize.x3s, weight: GhWeight.semibold, mono: true, color: theme.mutedText(0.7)),
          ),
        ],
      ),
    );
  }
}

/// One changed file: status letter and path, with stage or unstage and discard on hover or focus.
class GitChangeRow extends StatelessWidget {
  const GitChangeRow({
    super.key,
    required this.file,
    required this.staged,
    required this.controller,
    required this.onOpenDiff,
    this.selected = false,
  });

  final GitChangedFile file;
  final bool staged;
  final GitRepoController controller;
  final void Function(GitChangedFile file, bool staged) onOpenDiff;
  final bool selected;

  Future<void> _discard(BuildContext context) async {
    // With Safe discard on, the Restore toast is the safety net, so there is no confirm step.
    if (!controller.safeDiscardEnabled) {
      final ok = await showGhConfirmDialog(
        context,
        title: gitTr('discard_dialog_title'),
        description: file.path,
        confirmLabel: gitTr('discard_file'),
        variant: GhConfirmVariant.danger,
      );
      if (!ok) return;
    }
    await gitDiscardAct(() => controller.discardChange(file), controller.snapshotRestorer, gitTr('discarded_ok'));
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final idle = controller.busy == null;
    final conflicted = isConflictedStatus(file.status);
    final raw = file.status.length > (staged ? 0 : 1) ? file.status[staged ? 0 : 1] : ' ';
    // git's own letters: `?` is untracked, `U` is unmerged (whatever the two columns say).
    final ch = conflicted ? 'U' : raw;
    final color = switch (ch) {
      'A' => theme.mintText,
      'D' => theme.dangerText,
      'M' => theme.amberText,
      'U' => theme.dangerText,
      _ => theme.mutedText(0.6),
    };
    // Ignoring only does something for a file git does not track yet.
    return GhContextMenuArea(
      enabled: file.status == '??',
      compact: true,
      items: () => [
        GhMenuItem(
          id: 'ignore',
          label: gitTr('ignore_menu'),
          icon: GhIcons.eyeSlash,
          disabled: controller.busy != null,
          onSelected: () => gitIgnorePath(context, controller, file.path),
        ),
      ],
      child: _row(context, theme, idle, ch, color),
    );
  }

  Widget _row(BuildContext context, GhTheme theme, bool idle, String ch, Color color) {
    return GitHoverRow(
      onPressed: () => onOpenDiff(file, staged),
      selected: selected,
      actions: [
        if (!staged && canResolveByNode(controller, file.path))
          GitIconAction(
            key: ValueKey('git-row-resolve-by-node:${file.path}'),
            tooltip: gitTr('scene_merge_action'),
            icon: GhIcons.node,
            hover: theme.accentBright,
            onPressed: idle ? () => showSceneMerge(context, controller, file.path) : null,
          ),
        if (file.status == '??')
          GitIconAction(
            key: ValueKey('git-row-ignore:${file.path}'),
            tooltip: gitTr('ignore_menu'),
            icon: GhIcons.eyeSlash,
            hover: theme.accentBright,
            onPressed: idle ? () => gitIgnorePath(context, controller, file.path) : null,
          ),
        if (staged)
          GitIconAction(
            tooltip: gitTr('unstage_file'),
            icon: GhIcons.minus,
            hover: theme.amberText,
            onPressed: idle ? () => gitAct(() => controller.unstageChange(file), gitTr('unstaged_ok')) : null,
          )
        else
          GitIconAction(
            tooltip: gitTr('stage_file'),
            icon: GhIcons.plus,
            hover: theme.mintText,
            onPressed: idle ? () => gitAct(() => controller.stageChange(file), gitTr('staged_ok')) : null,
          ),
        GitIconAction(
          tooltip: gitTr('discard_file'),
          icon: GhIcons.trash,
          hover: theme.dangerText,
          onPressed: idle ? () => _discard(context) : null,
        ),
      ],
      child: Row(
        spacing: theme.space(1.5),
        children: [
          SizedBox(
            width: theme.space(3),
            child: Text(
              ch,
              textAlign: TextAlign.center,
              style: theme.text(size: GhTextSize.x4s, weight: GhWeight.bold, mono: true, color: color),
            ),
          ),
          Expanded(
            child: GhTooltip(
              message: file.path,
              child: Text(
                file.path,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme
                    .text(size: GhTextSize.x2s, mono: true, color: theme.muted)
                    .copyWith(decoration: ch == 'D' ? TextDecoration.lineThrough : null, decorationColor: theme.mutedText(0.6)),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
