import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../design/design.dart';
import '../src/rust/api/types.dart';
import '../ui/core/button.dart';
import '../ui/core/tooltip.dart';
import '../ui/feedback/confirm_dialog.dart';
import '../ui/feedback/toast.dart';
import '../ui/reusables/card_kit.dart';
import '../ui/reusables/modal_kit.dart';
import '../ui/shell/smooth_scroll.dart';
import 'git_actions.dart';
import 'git_controller.dart';
import 'git_identity_modal.dart';
import 'git_rebase.dart';
import 'scene_merge_view.dart';

final _conflictMarker = RegExp(r'^(<{7}( .*)?|={7}|>{7}( .*)?)$', multiLine: true);

/// Whether [text] still has git's conflict markers (`<<<<<<<`, `=======` and `>>>>>>>` on lines of their own).
bool hasConflictMarkers(String text) {
  final matches = _conflictMarker.allMatches(text.replaceAll('\r', '')).map((m) => m.group(0)![0]).toSet();
  return matches.contains('<') && matches.contains('>');
}

/// Reads [file] of the project and looks for conflict markers. False when it cannot be read (deleted, binary, too large).
bool gitFileHasMarkers(String projectPath, String file) {
  try {
    final f = File('$projectPath${Platform.pathSeparator}$file');
    if (!f.existsSync() || f.lengthSync() > 2 * 1024 * 1024) return false;
    return hasConflictMarkers(f.readAsStringSync());
  } catch (_) {
    return false;
  }
}

/// Shown while a merge, rebase, cherry-pick or revert is half done. It names the operation, lists the conflicts and
/// offers to abort it (and to continue a cherry-pick or revert once nothing conflicts any more).
class GitMergeBanner extends StatelessWidget {
  const GitMergeBanner({super.key, required this.controller});

  final GitRepoController controller;

  /// Aborting throws away what has been resolved so far, so it asks first. Which abort to run is decided after the
  /// answer, from the live state: the banner may have been showing a state that changed while the dialog was open.
  Future<void> abort(BuildContext context, String suffix) async {
    final ok = await showGhConfirmDialog(
      context,
      title: gitTr('abort_confirm_title'),
      description: gitTr('abort_confirm_desc'),
      confirmLabel: gitTr('abort_$suffix'),
      variant: GhConfirmVariant.danger,
    );
    if (!ok) return;
    await controller.reloadMergeState();
    await gitAct(
      () => controller.operation == OperationState.merging ? controller.abortMerge() : controller.abortOperation(),
      gitTr('${suffix}_aborted'),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      if (!controller.merging) return const SizedBox.shrink();
      final theme = GhTheme.of(context);
      final locked = controller.busy != null;
      final operation = controller.operation;
      final rebasing = operation == OperationState.rebasing;
      final sequence = operation == OperationState.cherryPicking || operation == OperationState.reverting || rebasing;
      Future<void> gitContinue(BuildContext context, String suffix) async {
        MergeResult? result;
        if (!await gitEnsureIdentity(context, controller)) return;
        final ok = await gitAct(() async => result = await controller.continueOperation());
        if (!ok) return;
        final done = result;
        if (done != null && done.state == MergeState.conflicts) {
          ghToasts.pushToast(
            GhToastType.error,
            suffix == 'rebase'
                ? gitRebaseConflictText(controller, done)
                : gitTr('${suffix}_conflicts_found', args: {'count': done.conflicts.length}),
          );
        } else {
          ghToasts.pushToast(GhToastType.success, gitTr('${suffix}_continued'));
        }
      }

      final suffix = switch (operation) {
        OperationState.cherryPicking => 'cherry_pick',
        OperationState.reverting => 'revert',
        OperationState.rebasing => 'rebase',
        _ => 'merge',
      };
      final progress = controller.rebaseProgress;
      final onto = controller.rebaseOnto;
      final title = rebasing && progress != null && progress.total > 0 && progress.branch.isNotEmpty
          ? gitTr(
              onto == null ? 'rebase_progress_plain' : 'rebase_progress',
              args: {'branch': progress.branch, 'onto': onto ?? '', 'step': progress.step, 'total': progress.total},
            )
          : gitTr('${suffix}_in_progress');
      Future<void> skip(BuildContext context) async {
        MergeResult? result;
        if (!await gitEnsureIdentity(context, controller)) return;
        final ok = await gitAct(() async => result = await controller.rebaseSkip());
        if (!ok) return;
        final done = result;
        if (done != null && done.state == MergeState.conflicts) {
          ghToasts.pushToast(GhToastType.error, gitRebaseConflictText(controller, done));
        } else {
          ghToasts.pushToast(GhToastType.success, gitTr(done?.state == MergeState.clean ? 'rebase_continued' : 'rebase_skipped'));
        }
      }

      Widget continueButton(BuildContext context) {
        final button = GhButton(
          key: const ValueKey('git-operation-continue'),
          onPressed: locked || controller.conflicts.isNotEmpty ? null : () => gitContinue(context, suffix),
          label: gitTr('continue_$suffix'),
          variant: GhButtonVariant.primary,
          size: GhTextSize.x3s,
          paddingX: 2.5,
          paddingY: 1.5,
        );
        return controller.conflicts.isEmpty ? button : GhTooltip(message: gitTr('operation_continue_hint'), child: button);
      }

      // In a rebase git swaps the sides: `--ours` is the branch being rebased onto and `--theirs` is the commit being
      // replayed (your own work). The buttons keep the user's meaning: "ours" is always your side.
      final mine = rebasing ? 'theirs' : 'ours';
      final other = rebasing ? 'ours' : 'theirs';
      Widget resolve(String kind, String file, String label, String success) => GhButton(
        onPressed: locked ? null : () => gitAct(() => controller.resolve(kind, file), gitTr(success)),
        label: label,
        variant: GhButtonVariant.outline,
        size: GhTextSize.x3s,
        paddingX: 2,
        paddingY: 1,
      );
      Future<void> markResolved(BuildContext context, String file) async {
        if (gitFileHasMarkers(controller.path, file)) {
          if (!context.mounted) return;
          final ok = await showGhConfirmDialog(
            context,
            title: gitTr('markers_left_title'),
            description: gitTr('markers_left_desc', args: {'file': file}),
            confirmLabel: gitTr('markers_left_confirm'),
            variant: GhConfirmVariant.danger,
          );
          if (!ok) return;
        }
        await gitAct(() => controller.resolve('manual', file), gitTr('resolved_manual'));
      }

      return GhAlertBox(
        tone: GhAlertTone.amber,
        padding: 2.5,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: theme.space(2),
          children: [
            Row(
              spacing: theme.space(2),
              children: [
                GhIcon(GhIcons.alertTriangle, size: theme.space(3.5), color: theme.amberText),
                Expanded(
                  child: Text(
                    title,
                    key: const ValueKey('git-operation-title'),
                    maxLines: rebasing ? 2 : 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.text(size: GhTextSize.xs, weight: GhWeight.semibold, color: theme.amberText),
                  ),
                ),
                if (controller.conflicts.isNotEmpty) GhBadge(label: '${controller.conflicts.length}', tone: GhTone.amber, mono: true),
              ],
            ),
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: theme.space(28)),
              child: GhScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: theme.space(2),
                  children: [
                    for (final file in controller.conflicts)
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: theme.space(1),
                        children: [
                          Text(
                            file,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.text(size: GhTextSize.x2s, mono: true, color: theme.ink),
                          ),
                          Wrap(
                            spacing: theme.space(1),
                            runSpacing: theme.space(1),
                            children: [
                              resolve(mine, file, gitTr('use_ours'), 'resolved_ours'),
                              resolve(other, file, gitTr('use_theirs'), 'resolved_theirs'),
                              GhButton(
                                onPressed: locked ? null : () => markResolved(context, file),
                                label: gitTr('i_resolved'),
                                variant: GhButtonVariant.outline,
                                size: GhTextSize.x3s,
                                paddingX: 2,
                                paddingY: 1,
                              ),
                              if (canResolveByNode(controller, file))
                                GhButton(
                                  key: ValueKey('git-resolve-by-node:$file'),
                                  onPressed: locked ? null : () => showSceneMerge(context, controller, file),
                                  label: gitTr('scene_merge_action'),
                                  variant: GhButtonVariant.primary,
                                  size: GhTextSize.x3s,
                                  paddingX: 2,
                                  paddingY: 1,
                                ),
                            ],
                          ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
            if (!sequence && controller.conflicts.isEmpty)
              Text(
                gitTr('merge_resolved_hint'),
                key: const ValueKey('git-merge-resolved-hint'),
                style: theme.text(size: GhTextSize.x2s, color: theme.mutedText(0.9)),
              ),
            Wrap(
              spacing: theme.space(2),
              runSpacing: theme.space(1.5),
              children: [
                if (sequence) continueButton(context),
                if (rebasing)
                  GhButton(
                    key: const ValueKey('git-operation-skip'),
                    onPressed: locked ? null : () => skip(context),
                    label: gitTr('skip_rebase'),
                    variant: GhButtonVariant.outline,
                    size: GhTextSize.x3s,
                    paddingX: 2.5,
                    paddingY: 1.5,
                  ),
                GhButton(
                  key: const ValueKey('git-operation-abort'),
                  onPressed: locked ? null : () => abort(context, suffix),
                  label: gitTr('abort_$suffix'),
                  variant: GhButtonVariant.danger,
                  size: GhTextSize.x3s,
                  paddingX: 2.5,
                  paddingY: 1.5,
                ),
              ],
            ),
          ],
        ),
      );
    },
  );
}
