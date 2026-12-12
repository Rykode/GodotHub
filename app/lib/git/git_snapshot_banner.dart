import 'package:material_ui/material_ui.dart';

import '../api/git.dart';
import '../design/design.dart';
import '../logic/locale.dart';
import '../src/rust/api/types.dart';
import '../ui/controls/checkbox.dart';
import '../ui/core/button.dart';
import '../ui/feedback/confirm_dialog.dart';
import '../ui/feedback/toast.dart';
import 'git_actions.dart';

/// How long the "Snapshot saved, Roll back" toast stays after the first open on the new version.
const int gitSnapshotBannerMs = 20000;

/// Snapshots taken by a version change that have not been announced yet, by project id. The toast shows on the first
/// open on the new version. A restart forgets them; the History of actions sheet still lists the snapshot.
final Map<String, ({String path, SnapshotInfo info})> _pending = {};

/// Whether [projectId] has a snapshot waiting for its first open. Tests read this.
bool gitHasPendingSnapshot(String projectId) => _pending.containsKey(projectId);

/// Forgets every waiting snapshot. Tests call it between cases.
void gitClearPendingSnapshots() => _pending.clear();

/// Forgets the snapshot waiting for [projectId]. A version change that failed leaves nothing to announce.
void gitDropPendingSnapshot(String projectId) => _pending.remove(projectId);

/// The whole version change: offer the snapshot, then run [apply]. Returns whether the version was changed. The "Snapshot
/// saved" toast is only armed once [apply] has worked, so a failed change never announces a snapshot. [knownRepo] is what
/// the status store already knows; when it does not know yet, the repository is looked up here instead of skipping the offer.
Future<bool> gitChangeVersionWithSnapshot(
  BuildContext context, {
  required String projectId,
  required String projectName,
  required String path,
  required String from,
  required String to,
  required bool featureOn,
  bool? knownRepo,
  required Future<void> Function() apply,
}) async {
  var isRepo = false;
  if (featureOn) {
    isRepo = knownRepo ?? await GitApi.status(path).then((s) => s.isRepo, onError: (Object _) => false);
    if (!context.mounted) return false;
  }
  final proceed = await gitOfferVersionSnapshot(
    context,
    projectId: projectId,
    projectName: projectName,
    path: path,
    from: from,
    to: to,
    isRepo: isRepo,
    featureOn: featureOn,
  );
  if (!proceed) return false;
  try {
    await apply();
  } catch (_) {
    gitDropPendingSnapshot(projectId);
    rethrow;
  }
  return true;
}

/// Asks before a project's Godot version changes. Returns false when the user backs out, true when the change should go
/// ahead. Plain projects (not a git repo, or the Version snapshot feature off) return true without asking. A snapshot that
/// cannot be saved never blocks the change: it toasts and returns true.
Future<bool> gitOfferVersionSnapshot(
  BuildContext context, {
  required String projectId,
  required String projectName,
  required String path,
  required String from,
  required String to,
  required bool isRepo,
  required bool featureOn,
}) async {
  if (!isRepo || !featureOn) return true;
  var snapshot = true;
  final args = {'name': projectName, 'from': from, 'to': to};
  final confirmed = await showGhConfirmDialog(
    context,
    title: gitTr('snapshot_dialog_title'),
    descriptionContent: _SnapshotChoice(
      description: gitTr(from.isEmpty ? 'snapshot_dialog_desc_no_from' : 'snapshot_dialog_desc', args: args),
      onChanged: (value) => snapshot = value,
    ),
    confirmLabel: gitTr('snapshot_dialog_confirm'),
  );
  if (!confirmed) return false;
  if (!snapshot) return true;
  try {
    final info = await GitApi.snapshotForUpgrade(path, from, to);
    if (!info.skipped) _pending[projectId] = (path: path, info: info);
  } catch (_) {
    ghToasts.pushToast(GhToastType.error, gitTr('snapshot_failed'));
  }
  return true;
}

class _SnapshotChoice extends StatefulWidget {
  const _SnapshotChoice({required this.description, required this.onChanged});

  final String description;
  final ValueChanged<bool> onChanged;

  @override
  State<_SnapshotChoice> createState() => _SnapshotChoiceState();
}

class _SnapshotChoiceState extends State<_SnapshotChoice> {
  bool _checked = true;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: theme.space(3),
      children: [
        Text(widget.description),
        GhCheckbox(
          key: const ValueKey('git-snapshot-checkbox'),
          checked: _checked,
          label: gitTr('snapshot_dialog_checkbox'),
          onChanged: (value) {
            setState(() => _checked = value);
            widget.onChanged(value);
          },
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: theme.space(0.5),
            children: [
              Text(
                gitTr('snapshot_dialog_checkbox'),
                style: theme.text(size: GhTextSize.sm, weight: GhWeight.medium, color: theme.ink),
              ),
              Text(
                gitTr('snapshot_dialog_hint'),
                style: theme.text(size: GhTextSize.xs, color: theme.mutedText(0.7)),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Call after a project opened. When its Godot version just changed with a snapshot, shows the "Snapshot saved" toast
/// with a Roll back button. Shows it once.
void gitAnnounceUpgradeSnapshot(BuildContext context, String projectId, {VoidCallback? onRolledBack}) {
  final pending = _pending.remove(projectId);
  if (pending == null) return;
  ghToasts.pushToast(
    GhToastType.info,
    gitTr('snapshot_banner_saved', args: {'to': pending.info.toVersion}),
    ttlMs: gitSnapshotBannerMs,
    action: GhToastAction(
      label: gitTr('snapshot_roll_back'),
      onClick: () async {
        if (!context.mounted) return;
        final done = await gitConfirmRollback(context, path: pending.path, info: pending.info);
        if (done) onRolledBack?.call();
      },
    ),
  );
}

bool _rollingBack = false;

/// Asks what a rollback does, then runs it. Returns whether the project files were rolled back. A second call while one is
/// asking or running does nothing.
Future<bool> gitConfirmRollback(BuildContext context, {required String path, required SnapshotInfo info}) async {
  if (_rollingBack) return false;
  _rollingBack = true;
  try {
    return await _confirmRollback(context, path: path, info: info);
  } finally {
    _rollingBack = false;
  }
}

Future<bool> _confirmRollback(BuildContext context, {required String path, required SnapshotInfo info}) async {
  final when = formatLocaleDateTime(DateTime.fromMillisecondsSinceEpoch(info.timestamp * 1000));
  final confirmed = await showGhConfirmDialog(
    context,
    title: gitTr('snapshot_rollback_title'),
    description: gitTr('snapshot_rollback_desc', args: {'when': when}),
    confirmLabel: gitTr('snapshot_rollback_confirm'),
  );
  if (!confirmed) return false;
  try {
    final result = await GitApi.rollbackUpgrade(path, info.id);
    ghToasts.pushToast(GhToastType.success, gitTr('snapshot_rollback_done'));
    // The backend only says that there is something to tell; the wording is here, in the app's language.
    if (result.note.isNotEmpty) {
      final keptDirty = info.dirtySnapshotId.isNotEmpty && !result.dirtyRestored;
      final note = keptDirty ? gitTr('snapshot_rollback_dirty_kept', args: {'id': info.dirtySnapshotId}) : gitTr('snapshot_rollback_moved');
      ghToasts.pushToast(GhToastType.info, note, ttlMs: GhToastStore.errorTtlMs);
    }
    return true;
  } catch (e) {
    ghToasts.reportError(e);
    return false;
  }
}

/// The "Godot upgrades" section of the History of actions sheet: every version snapshot of the project, newest first,
/// each with a Roll back button. A failed read just means no section.
class GitUpgradeSnapshotsSection extends StatefulWidget {
  const GitUpgradeSnapshotsSection({super.key, required this.path, required this.enabled, required this.onRolledBack});

  final String path;
  final bool enabled;
  final VoidCallback onRolledBack;

  @override
  State<GitUpgradeSnapshotsSection> createState() => _GitUpgradeSnapshotsSectionState();
}

class _GitUpgradeSnapshotsSectionState extends State<GitUpgradeSnapshotsSection> {
  late final Future<List<SnapshotInfo>> _snapshots = widget.enabled
      ? Future.sync(() => GitApi.upgradeSnapshots(widget.path)).catchError((Object _) => <SnapshotInfo>[])
      : Future.value(const <SnapshotInfo>[]);

  bool _rolling = false;

  Future<void> _rollBack(SnapshotInfo info) async {
    if (_rolling) return;
    setState(() => _rolling = true);
    final bool done;
    try {
      done = await gitConfirmRollback(context, path: widget.path, info: info);
    } finally {
      if (mounted) setState(() => _rolling = false);
    }
    if (done && mounted) widget.onRolledBack();
  }

  Widget _row(GhTheme theme, SnapshotInfo info) {
    final time = formatLocaleDateTime(DateTime.fromMillisecondsSinceEpoch(info.timestamp * 1000));
    return Container(
      key: ValueKey('git-upgrade-${info.id}'),
      padding: EdgeInsets.symmetric(horizontal: theme.space(2.5), vertical: theme.space(2)),
      decoration: BoxDecoration(
        color: theme.base.withValues(alpha: 0.4),
        borderRadius: BorderRadius.circular(theme.radiusItem),
        border: Border.all(color: theme.line.withValues(alpha: 0.6)),
      ),
      child: Row(
        spacing: theme.space(2),
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: theme.space(0.5),
              children: [
                Text(
                  gitTr('history_upgrade_title', args: {'to': info.toVersion}),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.text(size: GhTextSize.xs, weight: GhWeight.medium, color: theme.ink),
                ),
                if (info.fromVersion.isNotEmpty)
                  Text(
                    gitTr('history_upgrade_from', args: {'from': info.fromVersion}),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.text(size: GhTextSize.x2s, color: theme.mutedText(0.8)),
                  ),
                Text(
                  time,
                  style: theme.text(size: GhTextSize.x3s, mono: true, color: theme.mutedText(0.5)),
                ),
              ],
            ),
          ),
          GhButton(
            key: ValueKey('git-upgrade-rollback-${info.id}'),
            onPressed: _rolling ? null : () => _rollBack(info),
            label: gitTr('snapshot_roll_back'),
            variant: GhButtonVariant.outline,
            size: GhTextSize.x3s,
            paddingX: 2,
            paddingY: 1,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<SnapshotInfo>>(
    future: _snapshots,
    builder: (context, snapshot) {
      final snapshots = snapshot.data;
      if (snapshots == null || snapshots.isEmpty) return const SizedBox.shrink();
      final theme = GhTheme.of(context);
      return Padding(
        padding: EdgeInsets.only(top: theme.space(4)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: theme.space(2),
          children: [
            Text(
              gitTr('history_upgrades'),
              style: theme.text(size: GhTextSize.xs, weight: GhWeight.medium, color: theme.mutedText(0.8)),
            ),
            for (final info in snapshots) _row(theme, info),
          ],
        ),
      );
    },
  );
}
