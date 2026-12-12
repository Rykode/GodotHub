import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart';

import '../design/design.dart';
import '../logic/commit_groups.dart';
import '../ui/controls/checkbox.dart';
import '../ui/core/button.dart';
import '../ui/core/i18n.dart';
import '../ui/feedback/modal_shell.dart';
import '../ui/feedback/toast.dart';
import 'git_actions.dart';
import 'git_controller.dart';
import 'git_identity_modal.dart';
import 'git_tags_section.dart' show InputBox;

/// How many file names a group row lists before it says how many more there are.
const gitSplitSamplePaths = 3;

/// Asks how to split [groups] into commits. Returns the groups to commit, in order, with the messages typed, or null when cancelled.
Future<List<CommitGroup>?> showGitSplitDialog(BuildContext context, List<CommitGroup> groups) => showGhModal<List<CommitGroup>>(
  context,
  (modal) => GitSplitDialog(groups: groups, onClose: (chosen) => Navigator.of(modal).pop(chosen)),
);

/// The commit bar's "Split into commits" flow: ask, check the identity, commit the chosen groups in order and report.
/// [precommit] is the project check, run once before the first commit; false stops the split. Returns true when every chosen group landed.
Future<bool> gitSplitFlow(
  BuildContext context,
  GitRepoController git,
  List<CommitGroup> groups, {
  Future<bool> Function()? precommit,
}) async {
  if (git.busy != null || groups.isEmpty) return false;
  final chosen = await showGitSplitDialog(context, groups);
  if (chosen == null || chosen.isEmpty || !context.mounted) return false;
  if (!await gitEnsureIdentity(context, git)) return false;
  // One check before the whole split (the files are the same across the groups), not one per commit.
  if (precommit != null && !await precommit()) return false;
  SplitCommitResult? result;
  final ran = await gitAct(() async => result = await git.splitCommit(chosen));
  final done = result;
  if (!ran || done == null) return false;
  if (done.ok) {
    if (done.landed.isNotEmpty) {
      ghToasts.pushToast(GhToastType.success, gitTr('split_done', count: done.landed.length));
    }
    if (done.skipped.isNotEmpty) {
      ghToasts.pushToast(GhToastType.info, gitTr('split_skipped_empty', count: done.skipped.length));
    }
    if (done.leftUnstaged.isNotEmpty) {
      ghToasts.pushToast(GhToastType.info, gitTr('split_left_unstaged', count: done.leftUnstaged.length));
    }
    return true;
  }
  final args = {
    'message': done.failed?.label.split('\n').first ?? '',
    'error': gitShortError(done.error),
    'landed': done.landed.map((g) => g.label.split('\n').first).join(', '),
  };
  ghToasts.pushToast(
    GhToastType.error,
    done.landed.isEmpty ? gitTr('split_stopped_none', args: args) : gitTr('split_stopped', args: args, count: done.landed.length),
    ttlMs: gitRestoreToastMs,
  );
  return false;
}

class _Draft {
  _Draft(CommitGroup group) : group = group, message = TextEditingController(text: group.label);

  CommitGroup group;
  final TextEditingController message;
  bool include = true;
}

class GitSplitDialog extends StatefulWidget {
  const GitSplitDialog({super.key, required this.groups, required this.onClose});

  final List<CommitGroup> groups;
  final ValueChanged<List<CommitGroup>?> onClose;

  @override
  State<GitSplitDialog> createState() => _GitSplitDialogState();
}

class _GitSplitDialogState extends State<GitSplitDialog> {
  late final List<_Draft> _drafts = [for (final g in widget.groups) _Draft(g)];

  @override
  void initState() {
    super.initState();
    for (final d in _drafts) {
      d.message.addListener(_changed);
    }
  }

  @override
  void dispose() {
    for (final d in _drafts) {
      d.message.dispose();
    }
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  List<_Draft> get _chosen => [
    for (final d in _drafts)
      if (d.include) d,
  ];

  bool get _valid {
    final chosen = _chosen;
    return chosen.isNotEmpty && chosen.every((d) => d.message.text.trim().isNotEmpty);
  }

  /// Folding is only offered between two groups that are both in or both out, so a group the user left out is never
  /// committed with its neighbour (and one that is in never loses files to it).
  bool _canMergeUp(int index) => index > 0 && _drafts[index].include == _drafts[index - 1].include;

  /// Folds the group at [index] into the one before it. The upper group keeps its message.
  void _mergeUp(int index) {
    if (index <= 0) return;
    final upper = _drafts[index - 1];
    final lower = _drafts.removeAt(index);
    upper.group = upper.group.copyWith(paths: [...upper.group.paths, ...lower.group.paths]);
    lower.message.dispose();
    setState(() {});
  }

  void _confirm() {
    if (!_valid) return;
    widget.onClose([for (final d in _chosen) d.group.copyWith(label: d.message.text.trim())]);
  }

  String _files(CommitGroup g) {
    final shown = g.paths.take(gitSplitSamplePaths).join(', ');
    final more = g.paths.length - gitSplitSamplePaths;
    final count = gitTr('split_files', count: g.paths.length);
    return more > 0 ? '$count: $shown, ${gitTr('split_more', args: {'count': '$more'})}' : '$count: $shown';
  }

  Widget _row(GhTheme theme, int index) {
    final draft = _drafts[index];
    return Container(
      padding: EdgeInsets.all(theme.space(3)),
      decoration: BoxDecoration(
        color: theme.base.withValues(alpha: draft.include ? 0.4 : 0.2),
        borderRadius: BorderRadius.circular(theme.radiusItem),
        border: Border.all(color: theme.line.withValues(alpha: 0.6)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: theme.space(2),
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(minHeight: theme.space(7)),
            child: Row(
              spacing: theme.space(2),
              children: [
                GhCheckbox(
                  key: ValueKey('git-split-include-$index'),
                  checked: draft.include,
                  label: gitTr('split_include'),
                  onChanged: (v) => setState(() => draft.include = v),
                ),
                Expanded(
                  child: Text(
                    gitTr('split_commit_n', args: {'n': '${index + 1}'}),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.text(
                      size: GhTextSize.xs,
                      weight: GhWeight.medium,
                      color: draft.include ? theme.ink : theme.mutedText(0.6),
                    ),
                  ),
                ),
                if (index > 0)
                  GhButton(
                    key: ValueKey('git-split-merge-$index'),
                    onPressed: _canMergeUp(index) ? () => _mergeUp(index) : null,
                    label: gitTr('split_merge_up'),
                    variant: GhButtonVariant.outline,
                    size: GhTextSize.x2s,
                    paddingX: 2,
                    paddingY: 1,
                  ),
              ],
            ),
          ),
          InputBox(
            key: ValueKey('git-split-message-$index'),
            controller: draft.message,
            placeholder: gitTr('split_message'),
            enabled: draft.include,
          ),
          Text(
            _files(draft.group),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.text(size: GhTextSize.x2s, mono: true, color: theme.mutedText(0.7), lineHeight: 1.5),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final count = _chosen.length;
    return GhModalShell(
      icon: GhIcon(GhIcons.gitBranch, size: theme.space(5), color: theme.accent),
      title: gitTr('split_title'),
      maxWidth: GhModalWidth.md,
      onClose: () => widget.onClose(null),
      footer: [
        const Spacer(),
        GhButton(onPressed: () => widget.onClose(null), label: ghTr('cancel')),
        GhButton(
          key: const ValueKey('git-split-confirm'),
          onPressed: _valid ? _confirm : null,
          label: gitTr('split_confirm', count: count),
          variant: GhButtonVariant.primary,
          paddingX: 4,
        ),
      ],
      child: Padding(
        padding: EdgeInsets.fromLTRB(theme.space(6), 0, theme.space(6), theme.space(6)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: theme.space(2.5),
          children: [
            Text(
              gitTr('split_desc'),
              style: theme.text(size: GhTextSize.xs, color: theme.muted, lineHeight: 1.625),
            ),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 420),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: theme.space(2.5),
                  children: [for (var i = 0; i < _drafts.length; i++) _row(theme, i)],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
