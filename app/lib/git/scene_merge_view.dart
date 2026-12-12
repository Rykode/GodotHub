import 'package:material_ui/material_ui.dart';

import '../api/git.dart';
import '../design/design.dart';
import '../modals/diff_viewer_modal.dart' show DiffSkeleton;
import '../src/rust/api/types.dart';
import '../ui/controls/text_input.dart';
import '../ui/core/button.dart';
import '../ui/core/i18n.dart';
import '../ui/feedback/modal_shell.dart';
import '../ui/feedback/toast.dart';
import 'git_actions.dart' show gitShortError, gitTr, isBusyError;
import 'git_controller.dart';
import 'scene_diff_view.dart';

/// Opens the resolver for one conflicted `.tscn` / `.tres`.
Future<void> showSceneMerge(BuildContext context, GitRepoController controller, String file) =>
    showGhModal<void>(context, (modal) => SceneMergeModal(controller: controller, file: file, onClose: () => Navigator.of(modal).pop()));

/// Whether "Resolve by node" is offered for [file]: a conflicted scene or resource, with Scene merge switched on.
bool canResolveByNode(GitRepoController controller, String file) =>
    controller.sceneMergeEnabled && isSceneFile(file) && controller.conflicts.contains(file);

String _id(NodeConflict c) => '${c.path}\u0000${c.key ?? ''}';

String _keyName(NodeConflict c) => 'merge:${c.path}:${c.key ?? ''}';

/// Node paths, values and signal names are code: they read left to right even in an RTL layout, aligned to the start.
Widget _ltr(BuildContext context, Widget Function(TextAlign align) build) {
  final align = Directionality.of(context) == TextDirection.rtl ? TextAlign.right : TextAlign.left;
  return Directionality(textDirection: TextDirection.ltr, child: build(align));
}

bool _canCustom(NodeConflict c) {
  final key = c.key;
  if (key == null || key.startsWith('@')) return false;
  return c.kind == ConflictKind.property || c.kind == ConflictKind.subResource || c.kind == ConflictKind.resource;
}

String _kindLabel(ConflictKind kind) => gitTr(switch (kind) {
  ConflictKind.property => 'scene_changed',
  ConflictKind.node => 'scene_merge_kind_node',
  ConflictKind.subResource => 'scene_merge_kind_sub',
  ConflictKind.resource => 'scene_merge_kind_resource',
  ConflictKind.header => 'scene_merge_kind_header',
  ConflictKind.connection => 'scene_merge_kind_connection',
});

FaIconData _kindIcon(ConflictKind kind) => switch (kind) {
  ConflictKind.property || ConflictKind.node => GhIcons.node,
  ConflictKind.subResource || ConflictKind.resource => GhIcons.cube,
  ConflictKind.header => GhIcons.code,
  ConflictKind.connection => GhIcons.plug,
};

/// The title line of a conflict: the node (or resource) and, for a property, its name.
String _title(NodeConflict c) {
  if (c.kind == ConflictKind.header) return gitTr('scene_merge_kind_header');
  if (c.kind == ConflictKind.property && c.path == '.') return '.';
  return c.path;
}

class _Pick {
  _Pick(this.choice, [String seed = '']) : text = TextEditingController(text: seed);

  MergeChoice choice;
  final TextEditingController text;
}

/// Resolves the conflicts of one scene file node by node, then writes the merged file and stages it. Shows what the
/// merge took over on its own, so the person sees the whole result before it is written.
class SceneMergeModal extends StatefulWidget {
  const SceneMergeModal({super.key, required this.controller, required this.file, required this.onClose});

  final GitRepoController controller;
  final String file;
  final VoidCallback onClose;

  @override
  State<SceneMergeModal> createState() => _SceneMergeModalState();
}

class _SceneMergeModalState extends State<SceneMergeModal> {
  SceneMerge? _merge;
  String? _loadError;
  String? _applyError;
  bool _applying = false;
  final Map<String, _Pick> _picks = {};

  @override
  void initState() {
    super.initState();
    GitApi.sceneMergePreview(widget.controller.path, widget.file).then(
      (merge) {
        if (!mounted) return;
        setState(() => _merge = merge);
      },
      onError: (Object e) {
        if (!mounted) return;
        setState(() => _loadError = '$e');
      },
    );
  }

  @override
  void dispose() {
    for (final p in _picks.values) {
      p.text.dispose();
    }
    super.dispose();
  }

  void _choose(NodeConflict c, MergeChoice choice) {
    setState(() {
      final existing = _picks[_id(c)];
      if (existing == null) {
        _picks[_id(c)] = _Pick(choice, choice == MergeChoice.custom ? (c.oursRaw ?? '') : '');
      } else {
        existing.choice = choice;
        if (choice == MergeChoice.custom && existing.text.text.isEmpty) existing.text.text = c.oursRaw ?? '';
      }
      _applyError = null;
    });
  }

  bool _resolved(NodeConflict c) {
    final pick = _picks[_id(c)];
    if (pick == null) return false;
    return pick.choice != MergeChoice.custom || pick.text.text.trim().isNotEmpty;
  }

  Future<void> _apply(SceneMerge merge) async {
    final resolutions = [
      for (final c in merge.conflicts)
        Resolution(
          path: c.path,
          key: c.key,
          choice: _picks[_id(c)]!.choice,
          custom: _picks[_id(c)]!.choice == MergeChoice.custom ? _picks[_id(c)]!.text.text.trim() : null,
        ),
    ];
    setState(() {
      _applying = true;
      _applyError = null;
    });
    try {
      await widget.controller.applySceneMerge(widget.file, resolutions);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _applying = false;
        _applyError = isBusyError(e) ? gitTr('operation_busy') : gitShortError(e).replaceFirst('Exception: ', '');
      });
      return;
    }
    ghToasts.pushToast(GhToastType.success, gitTr('scene_merge_applied', args: {'file': widget.file}));
    if (mounted) widget.onClose();
  }

  Widget _body(BuildContext context, GhTheme theme) {
    final error = _loadError;
    final merge = _merge;
    if (error != null) return _Note(key: const ValueKey('merge-fallback'), text: gitTr('scene_merge_fallback'), reason: error);
    if (merge == null) return const SingleChildScrollView(child: DiffSkeleton());
    final reason = merge.fallbackReason;
    if (reason != null) return _Note(key: const ValueKey('merge-fallback'), text: gitTr('scene_merge_fallback'), reason: reason);
    final auto = SceneDiff(nodes: merge.autoResolved, resources: merge.autoResources, connections: merge.autoConnections);
    final autoCount = auto.nodes.length + auto.resources.length + auto.connections.length;
    return ListView(
      key: const ValueKey('merge-list'),
      padding: EdgeInsetsDirectional.fromSTEB(theme.space(3), theme.space(2), theme.space(3), theme.space(3)),
      children: [
        if (merge.conflicts.isEmpty)
          Padding(
            padding: EdgeInsets.symmetric(vertical: theme.space(2)),
            child: Text(
              key: const ValueKey('merge-clean'),
              gitTr('scene_merge_clean'),
              style: theme.text(size: GhTextSize.xs, color: theme.mintText),
            ),
          )
        else ...[
          _SectionTitle(title: gitTr('scene_merge_conflicts'), count: merge.conflicts.length),
          for (final c in merge.conflicts)
            _ConflictCard(
              conflict: c,
              pick: _picks[_id(c)],
              resolved: _resolved(c),
              onChoose: (choice) => _choose(c, choice),
              onCustomChanged: () => setState(() => _applyError = null),
            ),
        ],
        if (autoCount > 0) ...[
          _SectionTitle(title: gitTr('scene_merge_auto'), count: autoCount),
          SceneDiffView(diff: auto, embedded: true),
        ],
        Padding(
          padding: EdgeInsets.only(top: theme.space(2)),
          child: Text(
            gitTr('scene_merge_backup'),
            style: theme.text(size: GhTextSize.x3s, color: theme.mutedText(0.55)),
          ),
        ),
      ],
    );
  }

  Widget _footer(BuildContext context, GhTheme theme) {
    final merge = _merge;
    final ready = merge != null && merge.fallbackReason == null;
    final total = ready ? merge.conflicts.length : 0;
    final done = ready ? merge.conflicts.where(_resolved).length : 0;
    final canApply = ready && done == total && !_applying;
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: theme.line)),
      ),
      child: Padding(
        padding: EdgeInsets.all(theme.space(3)),
        child: Wrap(
          spacing: theme.space(2),
          runSpacing: theme.space(2),
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.end,
          children: [
            if (ready && total > 0)
              Text(
                key: const ValueKey('merge-progress'),
                gitTr('scene_merge_progress', args: {'done': done, 'total': total}),
                style: theme.text(size: GhTextSize.x2s, color: theme.mutedText(0.7)),
              ),
            GhButton(
              key: const ValueKey('merge-cancel'),
              onPressed: _applying ? null : widget.onClose,
              label: ghTr('cancel'),
              size: GhTextSize.x2s,
              paddingX: 3,
              paddingY: 1.5,
            ),
            GhButton(
              key: const ValueKey('merge-apply'),
              onPressed: canApply ? () => _apply(merge) : null,
              label: gitTr('scene_merge_apply'),
              variant: GhButtonVariant.primary,
              size: GhTextSize.x2s,
              paddingX: 3,
              paddingY: 1.5,
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return GhModalShell(
      icon: GhIcon(GhIcons.node, size: theme.space(5), color: theme.accentBright),
      title: widget.file,
      maxWidth: GhModalWidth.x3l,
      onClose: _applying ? null : widget.onClose,
      bodyHeight: diffModalBodyHeightFor(context),
      error: _applyError,
      rawFooter: _footer(context, theme),
      child: _body(context, theme),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note({super.key, required this.text, required this.reason});

  final String text;
  final String reason;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return Align(
      alignment: AlignmentDirectional.topStart,
      child: Container(
        width: double.infinity,
        padding: EdgeInsetsDirectional.symmetric(horizontal: theme.space(4), vertical: theme.space(3)),
        color: theme.amberText.withValues(alpha: 0.08),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: theme.space(1),
          children: [
            Text(
              text,
              style: theme.text(size: GhTextSize.x2s, color: theme.amberText),
            ),
            if (reason.isNotEmpty)
              Text(
                reason,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: theme.text(size: GhTextSize.x3s, mono: true, color: theme.mutedText(0.6)),
              ),
          ],
        ),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle({required this.title, required this.count});

  final String title;
  final int count;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return Padding(
      padding: EdgeInsetsDirectional.only(top: theme.space(2), bottom: theme.space(1.5)),
      child: Text(
        '$title ($count)',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.text(size: GhTextSize.x2s, weight: GhWeight.bold, color: theme.mutedText(0.7)),
      ),
    );
  }
}

class _ConflictCard extends StatelessWidget {
  const _ConflictCard({
    required this.conflict,
    required this.pick,
    required this.resolved,
    required this.onChoose,
    required this.onCustomChanged,
  });

  final NodeConflict conflict;
  final _Pick? pick;
  final bool resolved;
  final ValueChanged<MergeChoice> onChoose;
  final VoidCallback onCustomChanged;

  String _shown(String? value) {
    if (value != null) return value;
    return gitTr(conflict.key == null && conflict.kind != ConflictKind.header ? 'scene_merge_deleted' : 'scene_merge_unset');
  }

  String get _result {
    final p = pick;
    if (p == null) return '';
    return switch (p.choice) {
      MergeChoice.ours => _shown(conflict.ours),
      MergeChoice.theirs => _shown(conflict.theirs),
      MergeChoice.custom => p.text.text.trim(),
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final c = conflict;
    final key = _keyName(c);
    final color = resolved ? theme.mintText : theme.amberText;
    final radius = BorderRadius.circular(theme.radiusBtn);
    final keyLabel = c.key?.startsWith('@') == true ? c.key!.substring(1) : c.key;
    Widget value(String label, Color labelColor, String? text, String name) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: theme.space(0.25),
      children: [
        Text(
          label,
          style: theme.text(size: GhTextSize.x3s, weight: GhWeight.semibold, color: labelColor),
        ),
        _ltr(
          context,
          (align) => Text(
            _shown(text),
            key: ValueKey('$key:$name'),
            textAlign: align,
            maxLines: 6,
            overflow: TextOverflow.ellipsis,
            style: theme.text(size: GhTextSize.x2s, mono: true, color: text == null ? theme.mutedText(0.5) : theme.muted),
          ),
        ),
      ],
    );
    Widget choice(MergeChoice value, String label) {
      final selected = pick?.choice == value;
      return GhButton(
        key: ValueKey('$key:${value.name}'),
        onPressed: () => onChoose(value),
        label: label,
        variant: selected ? GhButtonVariant.primary : GhButtonVariant.outline,
        size: GhTextSize.x3s,
        paddingX: 2.5,
        paddingY: 1,
      );
    }

    return Padding(
      padding: EdgeInsetsDirectional.only(bottom: theme.space(1.5)),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.overlay,
          borderRadius: radius,
          border: Border.all(color: theme.line.withValues(alpha: 0.5)),
        ),
        child: ClipRRect(
          borderRadius: radius,
          child: Stack(
            children: [
              Padding(
                padding: EdgeInsetsDirectional.only(
                  start: theme.space(3) + 3,
                  end: theme.space(2.5),
                  top: theme.space(2),
                  bottom: theme.space(2),
                ),
                child: Column(
                  key: ValueKey('merge-conflict:$key'),
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: theme.space(1.5),
                  children: [
                    Row(
                      spacing: theme.space(2),
                      children: [
                        GhIcon(_kindIcon(c.kind), size: theme.space(3.5), color: color),
                        Expanded(
                          child: _ltr(
                            context,
                            (align) => Text(
                              keyLabel == null ? _title(c) : '${_title(c)}  ·  $keyLabel',
                              key: ValueKey('$key:title'),
                              textAlign: align,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.text(size: GhTextSize.xs, weight: GhWeight.medium, mono: true, color: theme.ink),
                            ),
                          ),
                        ),
                        ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: theme.space(24)),
                          child: Text(
                            _kindLabel(c.kind),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.text(size: GhTextSize.x2s, weight: GhWeight.medium, color: theme.mutedText(0.7)),
                          ),
                        ),
                      ],
                    ),
                    value(gitTr('scene_merge_ours'), theme.accentBright, c.ours, 'ours-value'),
                    value(gitTr('scene_merge_theirs'), theme.mintText, c.theirs, 'theirs-value'),
                    if (c.base != null) value(gitTr('scene_merge_base'), theme.mutedText(0.6), c.base, 'base-value'),
                    Wrap(
                      spacing: theme.space(1),
                      runSpacing: theme.space(1),
                      children: [
                        choice(MergeChoice.ours, gitTr('scene_merge_ours')),
                        choice(MergeChoice.theirs, gitTr('scene_merge_theirs')),
                        if (_canCustom(c)) choice(MergeChoice.custom, gitTr('scene_merge_custom')),
                      ],
                    ),
                    if (pick?.choice == MergeChoice.custom)
                      Directionality(
                        textDirection: TextDirection.ltr,
                        child: GhTextInput(
                          key: ValueKey('$key:custom-input'),
                          controller: pick!.text,
                          size: GhTextSize.x2s,
                          mono: true,
                          maxLines: 3,
                          minLines: 1,
                          placeholder: gitTr('scene_merge_custom_placeholder'),
                          onChanged: (_) => onCustomChanged(),
                        ),
                      ),
                    if (pick != null && resolved)
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: theme.space(0.25),
                        children: [
                          Text(
                            gitTr('scene_merge_result'),
                            style: theme.text(size: GhTextSize.x3s, weight: GhWeight.semibold, color: theme.mintText),
                          ),
                          _ltr(
                            context,
                            (align) => Text(
                              _result,
                              key: ValueKey('$key:result'),
                              textAlign: align,
                              maxLines: 6,
                              overflow: TextOverflow.ellipsis,
                              style: theme.text(size: GhTextSize.x2s, mono: true, color: theme.ink),
                            ),
                          ),
                        ],
                      ),
                  ],
                ),
              ),
              PositionedDirectional(start: 0, top: 0, bottom: 0, width: 3, child: ColoredBox(color: color)),
            ],
          ),
        ),
      ),
    );
  }
}
