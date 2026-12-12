import 'package:material_ui/material_ui.dart';

import '../api/git.dart';
import '../design/design.dart';
import '../logic/locale.dart';
import '../src/rust/api/types.dart';
import '../ui/core/button.dart';
import '../ui/core/i18n.dart';
import '../ui/feedback/modal_shell.dart';
import 'git_actions.dart';
import 'git_controller.dart';
import 'git_snapshot_banner.dart';

/// Actions that [GitUndoBar] and the history sheet can take back.
bool isUndoableAction(ReflogAction action) => switch (action) {
  ReflogAction.commit ||
  ReflogAction.amend ||
  ReflogAction.merge ||
  ReflogAction.pull ||
  ReflogAction.reset ||
  ReflogAction.cherryPick ||
  ReflogAction.revert => true,
  _ => false,
};

String undoActionLabel(ReflogAction action) => gitTr(switch (action) {
  ReflogAction.commit => 'undo_action_commit',
  ReflogAction.amend => 'undo_action_amend',
  ReflogAction.merge => 'undo_action_merge',
  ReflogAction.pull => 'undo_action_pull',
  ReflogAction.reset => 'undo_action_reset',
  ReflogAction.cherryPick => 'undo_action_cherry_pick',
  ReflogAction.revert => 'undo_action_revert',
  _ => 'undo_action_other',
});

String historyActionLabel(ReflogAction action) => gitTr('history_action_${_actionKey(action)}');

String _actionKey(ReflogAction action) => switch (action) {
  ReflogAction.cherryPick => 'cherry_pick',
  _ => action.name,
};

/// The one-line bar above the commit bar: the action just taken and a button to take it back. It goes away by itself
/// (the controller drops the offer after 30 seconds or at the next action).
class GitUndoBar extends StatelessWidget {
  const GitUndoBar({super.key, required this.controller, required this.onUndo});

  final GitRepoController controller;
  final ValueChanged<ReflogEntry> onUndo;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final offer = controller.undoOffer;
      if (offer == null) return const SizedBox.shrink();
      final theme = GhTheme.of(context);
      return Container(
        key: const ValueKey('git-undo-bar'),
        padding: EdgeInsetsDirectional.fromSTEB(theme.space(3), theme.space(1.5), theme.space(2), theme.space(1.5)),
        decoration: BoxDecoration(
          color: theme.base.withValues(alpha: 0.5),
          border: Border(top: BorderSide(color: theme.line)),
        ),
        child: Row(
          spacing: theme.space(2),
          children: [
            GhIcon(GhIcons.history, size: theme.space(3.5), color: theme.mutedText(0.7)),
            Expanded(
              child: Text(
                offer.message,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.text(size: GhTextSize.x2s, color: theme.mutedText(0.8)),
              ),
            ),
            Flexible(
              child: GhButton(
                key: const ValueKey('git-undo-button'),
                onPressed: controller.busy == null ? () => onUndo(offer) : null,
                label: undoActionLabel(offer.action),
                variant: GhButtonVariant.outline,
                size: GhTextSize.x2s,
                paddingX: 2,
                paddingY: 1,
              ),
            ),
          ],
        ),
      );
    },
  );
}

Future<void> showGitHistorySheet(
  BuildContext context, {
  required GitRepoController controller,
  required Future<String?> Function(ReflogEntry entry) onUndo,
  bool upgradesEnabled = false,
}) => showGhModal<void>(
  context,
  (modal) =>
      _GitHistorySheet(controller: controller, onUndo: onUndo, onClose: () => Navigator.of(modal).pop(), upgradesEnabled: upgradesEnabled),
);

class _GitHistorySheet extends StatefulWidget {
  const _GitHistorySheet({required this.controller, required this.onUndo, required this.onClose, this.upgradesEnabled = false});

  final GitRepoController controller;

  /// Whether the sheet lists the Godot upgrade snapshots (Version snapshot is on).
  final bool upgradesEnabled;

  /// Returns why the undo failed, or null when it worked.
  final Future<String?> Function(ReflogEntry entry) onUndo;
  final VoidCallback onClose;

  @override
  State<_GitHistorySheet> createState() => _GitHistorySheetState();
}

class _GitHistorySheetState extends State<_GitHistorySheet> {
  /// The sheet shows only the sections whose feature is on: the reflog needs Undo, the saved discards need Safe discard.
  late final bool _showUndo = widget.controller.undoEnabled;
  late final bool _showDiscards = widget.controller.safeDiscardEnabled;

  late Future<List<ReflogEntry>> _entries = _loadEntries();

  Future<List<ReflogEntry>> _loadEntries() =>
      _showUndo ? Future.sync(() => GitApi.reflog(widget.controller.path, 30)) : Future.value(const <ReflogEntry>[]);

  /// The saved discards, read only while Safe discard is on. A failed read just means no section.
  late final Future<List<DiscardSnapshot>> _snapshots = _showDiscards
      ? Future.sync(() => GitApi.discardSnapshots(widget.controller.path)).catchError((Object _) => <DiscardSnapshot>[])
      : Future.value(const <DiscardSnapshot>[]);

  Future<void> _restore(DiscardSnapshot snapshot) async {
    final ok = await gitAct(() => widget.controller.restoreSnapshot(snapshot.id), gitTr('restored_ok'));
    if (ok && mounted) widget.onClose();
  }

  Widget _snapshotRow(GhTheme theme, DiscardSnapshot snapshot) {
    final time = formatLocaleDateTime(DateTime.fromMillisecondsSinceEpoch(snapshot.timestamp * 1000));
    return Container(
      key: ValueKey('git-snapshot-${snapshot.id}'),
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
                  ghTr('file_count', count: snapshot.fileCount),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.text(size: GhTextSize.xs, weight: GhWeight.medium, color: theme.ink),
                ),
                Text(
                  time,
                  style: theme.text(size: GhTextSize.x3s, mono: true, color: theme.mutedText(0.5)),
                ),
              ],
            ),
          ),
          GhButton(
            key: ValueKey('git-snapshot-restore-${snapshot.id}'),
            onPressed: widget.controller.busy == null ? () => _restore(snapshot) : null,
            label: gitTr('restore_discarded'),
            variant: GhButtonVariant.outline,
            size: GhTextSize.x3s,
            paddingX: 2,
            paddingY: 1,
          ),
        ],
      ),
    );
  }

  Widget _snapshotsSection(GhTheme theme) => FutureBuilder<List<DiscardSnapshot>>(
    future: _snapshots,
    builder: (context, snapshot) {
      final snapshots = snapshot.data;
      if (snapshots == null || snapshots.isEmpty) return const SizedBox.shrink();
      return Padding(
        padding: EdgeInsets.only(top: theme.space(4)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: theme.space(2),
          children: [
            Text(
              gitTr('history_discarded'),
              style: theme.text(size: GhTextSize.xs, weight: GhWeight.medium, color: theme.mutedText(0.8)),
            ),
            for (final entry in snapshots) _snapshotRow(theme, entry),
          ],
        ),
      );
    },
  );

  /// Why the last undo failed. The sheet stays open and shows it, so the history can be read again.
  String? _undoError;

  Future<void> _undo(ReflogEntry entry) async {
    setState(() => _undoError = null);
    final error = await widget.onUndo(entry);
    if (!mounted) return;
    if (error == null) {
      widget.onClose();
    } else {
      // The undo was refused because the history moved on: read it again so the list shows what is there now.
      setState(() {
        _undoError = error;
        _entries = _loadEntries();
      });
    }
  }

  Widget _row(GhTheme theme, ReflogEntry entry, {required bool first}) {
    final undoable = first && isUndoableAction(entry.action);
    final time = formatLocaleDateTime(DateTime.fromMillisecondsSinceEpoch(entry.timestamp * 1000));
    return Container(
      key: ValueKey('git-history-${entry.id}'),
      padding: EdgeInsets.symmetric(horizontal: theme.space(2.5), vertical: theme.space(2)),
      decoration: BoxDecoration(
        color: theme.base.withValues(alpha: 0.4),
        borderRadius: BorderRadius.circular(theme.radiusItem),
        border: Border.all(color: theme.line.withValues(alpha: 0.6)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: theme.space(2),
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: theme.space(0.5),
              children: [
                Text(
                  historyActionLabel(entry.action),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.text(size: GhTextSize.xs, weight: GhWeight.medium, color: theme.ink),
                ),
                Text(
                  entry.message,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.text(size: GhTextSize.x2s, color: theme.mutedText(0.8)),
                ),
                Text(
                  time,
                  style: theme.text(size: GhTextSize.x3s, mono: true, color: theme.mutedText(0.5)),
                ),
                if (undoable && !entry.reversible)
                  Text(
                    gitTr('undo_blocked_hint'),
                    key: const ValueKey('git-undo-blocked'),
                    style: theme.text(size: GhTextSize.x3s, color: theme.amberText),
                  ),
              ],
            ),
          ),
          if (undoable)
            Flexible(
              child: GhButton(
                key: const ValueKey('git-history-undo'),
                onPressed: entry.reversible && widget.controller.busy == null ? () => _undo(entry) : null,
                label: undoActionLabel(entry.action),
                variant: GhButtonVariant.outline,
                size: GhTextSize.x3s,
                paddingX: 2,
                paddingY: 1,
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return GhModalShell(
      icon: GhIcon(GhIcons.history, size: theme.space(5), color: theme.accent),
      title: gitTr('history_of_actions'),
      maxWidth: GhModalWidth.md,
      onClose: widget.onClose,
      child: ListenableBuilder(listenable: widget.controller, builder: (context, _) => _body(theme)),
    );
  }

  Widget _body(GhTheme theme) {
    return Padding(
      padding: EdgeInsets.fromLTRB(theme.space(6), 0, theme.space(6), theme.space(6)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_showUndo) Flexible(child: _entriesList(theme)),
          if (_undoError case final error?)
            Padding(
              padding: EdgeInsets.only(top: theme.space(3)),
              child: Text(
                error,
                key: const ValueKey('git-undo-error'),
                style: theme.text(size: GhTextSize.xs, color: theme.amberText),
              ),
            ),
          _snapshotsSection(theme),
          if (widget.upgradesEnabled)
            GitUpgradeSnapshotsSection(
              path: widget.controller.path,
              enabled: true,
              onRolledBack: () {
                widget.controller.refreshAll().ignore();
                widget.onClose();
              },
            ),
        ],
      ),
    );
  }

  Widget _entriesList(GhTheme theme) => FutureBuilder<List<ReflogEntry>>(
    future: _entries,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return Text(
          gitTr('history_load_failed'),
          style: theme.text(size: GhTextSize.sm, color: theme.mutedText(0.6)),
        );
      }
      final entries = snapshot.data;
      if (entries == null) return const SizedBox(height: 80);
      if (entries.isEmpty) {
        return Text(
          gitTr('history_empty'),
          style: theme.text(size: GhTextSize.sm, color: theme.mutedText(0.6)),
        );
      }
      return ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 420),
        child: ListView.separated(
          shrinkWrap: true,
          itemCount: entries.length,
          separatorBuilder: (_, _) => SizedBox(height: theme.space(2)),
          itemBuilder: (context, i) => _row(theme, entries[i], first: i == 0),
        ),
      );
    },
  );
}
