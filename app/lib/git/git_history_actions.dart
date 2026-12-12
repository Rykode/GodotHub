import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../design/design.dart';
import '../logic/git_graph.dart';
import '../src/rust/api/types.dart';
import '../ui/feedback/confirm_dialog.dart';
import '../ui/feedback/toast.dart';
import '../ui/overlays/menu.dart';
import 'git_actions.dart';
import 'git_controller.dart';
import 'git_identity_modal.dart';

/// The History tab's commit context menu. Everything that moves or rewrites the branch waits for the repository
/// to be idle and is hidden from use while a merge, rebase, cherry-pick or revert is half done.
List<GhMenuItem> gitCommitMenuItems(BuildContext context, GitRepoController git, GitLogEntry commit, {required bool historyReachable}) {
  final locked = git.busy != null || git.merging;
  return [
    GhMenuItem(
      id: 'revert',
      label: gitTr('commit_revert'),
      icon: GhIcons.history,
      disabled: locked,
      onSelected: () => gitRevertCommit(context, git, commit),
    ),
    GhMenuItem(
      id: 'cherry-pick',
      label: gitTr('commit_cherry_pick'),
      icon: GhIcons.node,
      disabled: locked,
      dividerAfter: true,
      onSelected: () => gitCherryPickCommit(context, git, commit),
    ),
    for (final mode in ResetMode.values)
      GhMenuItem(
        id: 'reset-${mode.name}',
        label: gitTr('commit_reset_${mode.name}'),
        icon: switch (mode) {
          ResetMode.soft => GhIcons.chevronsLeft,
          ResetMode.mixed => GhIcons.layoutList,
          ResetMode.hard => GhIcons.bomb,
        },
        danger: mode == ResetMode.hard,
        disabled: locked,
        dividerAfter: mode == ResetMode.hard,
        onSelected: () => gitResetTo(context, git, commit, mode, historyReachable: historyReachable),
      ),
    GhMenuItem(id: 'copy-hash', label: gitTr('commit_copy_hash'), icon: GhIcons.copy, onSelected: () => gitCopyHash(commit)),
  ];
}

Future<void> gitCopyHash(GitLogEntry commit) async {
  await Clipboard.setData(ClipboardData(text: commit.hash));
  ghToasts.pushToast(GhToastType.success, gitTr('hash_copied'));
}

void _reportSequence(MergeResult result, {required bool revert, required String success}) {
  switch (result.state) {
    case MergeState.upToDate:
      ghToasts.pushToast(GhToastType.info, gitTr(revert ? 'revert_nothing' : 'cherry_pick_nothing'));
    case MergeState.conflicts:
      final args = {'count': result.conflicts.length};
      ghToasts.pushToast(GhToastType.error, gitTr(revert ? 'revert_conflicts_found' : 'cherry_pick_conflicts_found', args: args));
    case MergeState.stopped:
      ghToasts.pushToast(GhToastType.error, gitTr('merge_stopped'));
    case MergeState.clean:
      ghToasts.pushToast(GhToastType.success, success);
  }
}

Future<void> gitRevertCommit(BuildContext context, GitRepoController git, GitLogEntry commit) async {
  if (git.busy != null || git.merging) return;
  if (!await gitEnsureIdentity(context, git)) return;
  MergeResult? result;
  final ok = await gitAct(() async => result = await git.revert(commit.hash));
  final done = result;
  if (ok && done != null) _reportSequence(done, revert: true, success: gitTr('reverted_ok'));
}

Future<void> gitCherryPickCommit(BuildContext context, GitRepoController git, GitLogEntry commit) async {
  if (git.busy != null || git.merging) return;
  if (!await gitEnsureIdentity(context, git)) return;
  MergeResult? result;
  final ok = await gitAct(() async => result = await git.cherryPick(commit.hash));
  final done = result;
  if (ok && done != null) _reportSequence(done, revert: false, success: gitTr('cherry_picked_ok'));
}

/// Soft and mixed resets run straight away (nothing is lost). A hard reset asks first, then shows a Restore button
/// for the uncommitted work it saved.
Future<void> gitResetTo(
  BuildContext context,
  GitRepoController git,
  GitLogEntry commit,
  ResetMode mode, {
  required bool historyReachable,
}) async {
  if (git.busy != null || git.merging) return;
  final args = {'hash': shortHash(commit.hash)};
  // A commit that is not in this branch's history leaves the branch's own commits behind, whatever the mode.
  final ancestor = await git.resetTargetIsAncestor(commit.hash);
  if (!context.mounted || git.busy != null || git.merging) return;
  final leftBehind = ancestor ? null : gitTr('reset_left_behind_desc', args: {...args, 'branch': git.currentBranchName});
  if (mode == ResetMode.hard || leftBehind != null) {
    final hard = mode == ResetMode.hard;
    final description = [if (hard) gitTr(historyReachable ? 'reset_hard_desc_history' : 'reset_hard_desc_toast'), ?leftBehind].join('\n\n');
    final ok = await showGhConfirmDialog(
      context,
      title: gitTr(hard ? 'reset_hard_title' : 'reset_title', args: args),
      description: description,
      confirmLabel: gitTr(hard ? 'reset_hard_confirm' : 'reset_anyway_confirm'),
      variant: hard ? GhConfirmVariant.danger : GhConfirmVariant.normal,
    );
    if (!ok) return;
  }
  await gitDiscardAct(
    () async {
      final result = await git.reset(commit.hash, mode);
      return result.snapshotId.isEmpty ? null : result.snapshotId;
    },
    git.snapshotRestorer,
    gitTr('reset_done', args: args),
  );
}
