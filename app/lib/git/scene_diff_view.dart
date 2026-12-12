import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../api/git.dart';
import '../design/design.dart';
import '../modals/diff_viewer_modal.dart' show DiffSkeleton;
import '../motion/motion.dart';
import '../src/rust/api/types.dart';
import '../ui/core/interaction.dart';
import '../ui/core/tooltip.dart';
import '../ui/feedback/modal_shell.dart';
import '../ui/feedback/toast.dart';
import '../ui/reusables/segmented.dart';
import 'git_actions.dart' show gitTr;

/// Revision sentinels understood by `git_scene_diff`.
const String sceneRevIndex = ':0';
const String sceneRevWorktree = 'WORKTREE';

bool isSceneFile(String path) {
  final p = path.toLowerCase();
  return p.endsWith('.tscn') || p.endsWith('.tres');
}

/// Which view of a scene file the diff pane shows. Remembered for the session, so opening the next scene file keeps
/// the choice.
class SceneDiffMode {
  const SceneDiffMode._();

  static bool scene = true;
}

FaIconData sceneNodeIcon(String? type) {
  final t = (type ?? '').toLowerCase();
  if (t.isEmpty) return GhIcons.node;
  if (t.contains('window') || t.contains('dialog') || t.contains('popup')) return GhIcons.windowMaximize;
  if (t.contains('sprite') || t.contains('texture') || t.contains('image')) return GhIcons.image;
  if (t.contains('camera')) return GhIcons.camera;
  if (t.contains('audio')) return GhIcons.music;
  if (t.contains('animation') || t.contains('video')) return GhIcons.film;
  if (t.contains('light')) return GhIcons.lightbulb;
  if (t.contains('collision') || t.contains('area') || t.contains('body')) return GhIcons.shield;
  if (t.contains('timer')) return GhIcons.clock;
  if (t.contains('tilemap') || t.contains('gridmap') || t.contains('container')) return GhIcons.layoutGrid;
  if (t.contains('label') || t.contains('text') || t.contains('edit')) return GhIcons.textDirection;
  if (t.contains('button') || t.contains('control') || t.contains('rect') || t.contains('range')) return GhIcons.square;
  if (t.contains('mesh') || t.contains('3d') || t.contains('shape')) return GhIcons.cube;
  if (t.contains('script') || t.contains('shader')) return GhIcons.code;
  if (t.contains('particle')) return GhIcons.flame;
  return GhIcons.node;
}

/// Node paths, values and signal names are code: they read left to right even in an RTL layout, aligned to the start.
Widget _code(BuildContext context, Widget Function(TextAlign align) build) {
  final align = Directionality.of(context) == TextDirection.rtl ? TextAlign.right : TextAlign.left;
  return Directionality(textDirection: TextDirection.ltr, child: build(align));
}

/// What a row is: drives the marker glyph, the colour, the tint and the state word.
enum _State { added, removed, changed, moved }

_State _nodeState(NodeChangeKind kind) => switch (kind) {
  NodeChangeKind.added => _State.added,
  NodeChangeKind.removed => _State.removed,
  NodeChangeKind.renamed || NodeChangeKind.moved => _State.moved,
  NodeChangeKind.changed => _State.changed,
};

_State _changeState(ChangeKind kind) => switch (kind) {
  ChangeKind.added => _State.added,
  ChangeKind.removed => _State.removed,
  ChangeKind.changed => _State.changed,
};

String _glyph(_State s) => switch (s) {
  _State.added => '+',
  _State.removed => '−',
  _State.changed => '~',
  _State.moved => '→',
};

Color _stateColor(GhTheme theme, _State s) => switch (s) {
  _State.added => theme.mintText,
  _State.removed => theme.dangerText,
  _State.changed => theme.amberText,
  _State.moved => theme.accentBright,
};

String _nodeKindLabel(NodeChangeKind kind) => gitTr(switch (kind) {
  NodeChangeKind.added => 'scene_added',
  NodeChangeKind.removed => 'scene_removed',
  NodeChangeKind.renamed => 'scene_renamed',
  NodeChangeKind.moved => 'scene_moved',
  NodeChangeKind.changed => 'scene_changed',
});

String _changeKindLabel(ChangeKind kind) => gitTr(switch (kind) {
  ChangeKind.added => 'scene_added',
  ChangeKind.removed => 'scene_removed',
  ChangeKind.changed => 'scene_changed',
});

/// One line of the node tree: a changed node, or an unchanged ancestor kept so the hierarchy reads.
class _TreeNode {
  _TreeNode(this.path, this.segments, this.change);

  final String path;
  final List<String> segments;
  final NodeChange? change;
  int depth = 0;
}

int _comparePaths(_TreeNode a, _TreeNode b) {
  final n = a.segments.length < b.segments.length ? a.segments.length : b.segments.length;
  for (var i = 0; i < n; i++) {
    final x = a.segments[i];
    final y = b.segments[i];
    final c = x.toLowerCase().compareTo(y.toLowerCase());
    if (c != 0) return c;
    if (x != y) return x.compareTo(y);
  }
  return a.segments.length.compareTo(b.segments.length);
}

/// Changed nodes plus the unchanged ancestors they hang from, sorted by path so a parent precedes its children.
/// A path of `.` is the scene root; when it is part of the diff every other node sits one level below it.
List<_TreeNode> _buildTree(List<NodeChange> nodes) {
  final byPath = {for (final n in nodes) n.path: n};
  final hasRoot = byPath.containsKey('.');
  final tree = <String, _TreeNode>{};
  for (final n in nodes) {
    tree[n.path] = _TreeNode(n.path, n.path == '.' ? const [] : n.path.split('/'), n);
  }
  for (final n in nodes) {
    if (n.path == '.') continue;
    final parts = n.path.split('/');
    for (var i = 1; i < parts.length; i++) {
      final ancestor = parts.sublist(0, i).join('/');
      tree.putIfAbsent(ancestor, () => _TreeNode(ancestor, parts.sublist(0, i), null));
    }
  }
  final list = tree.values.toList()..sort(_comparePaths);
  for (final t in list) {
    t.depth = hasRoot ? t.segments.length : (t.segments.isEmpty ? 0 : t.segments.length - 1);
  }
  return list;
}

const double _indentStep = 14;

/// The scene-level diff of one file: a node tree, then resources and signal connections.
class SceneDiffView extends StatefulWidget {
  const SceneDiffView({super.key, required this.diff, this.embedded = false});

  final SceneDiff diff;

  /// Lays the rows out in a plain column, for a view inside another scrollable.
  final bool embedded;

  @override
  State<SceneDiffView> createState() => _SceneDiffViewState();
}

class _SceneDiffViewState extends State<SceneDiffView> {
  /// Rows whose property list was flipped from its default (open for three or fewer changes, closed above).
  final Set<String> _flipped = {};

  bool _open(String id, int props) => (props <= 3) != _flipped.contains(id);

  void _toggle(String id) => setState(() => _flipped.contains(id) ? _flipped.remove(id) : _flipped.add(id));

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final diff = widget.diff;
    final items = <Widget>[];
    final summary = _Summary(diff: diff);
    if (summary.total > 0) items.add(summary);
    if (diff.nodes.isNotEmpty) {
      items.add(_SectionTitle(id: 'nodes', title: gitTr('scene_nodes'), count: diff.nodes.length));
      for (final t in _buildTree(diff.nodes)) {
        final change = t.change;
        if (change == null) {
          items.add(_parentRow(t));
        } else {
          items.add(_nodeRow(t, change));
        }
      }
    }
    if (diff.resources.isNotEmpty) {
      items.add(_SectionTitle(id: 'resources', title: gitTr('scene_resources'), count: diff.resources.length));
      for (var i = 0; i < diff.resources.length; i++) {
        items.add(_resourceRow(diff.resources[i], i));
      }
    }
    if (diff.connections.isNotEmpty) {
      items.add(_SectionTitle(id: 'connections', title: gitTr('scene_connections'), count: diff.connections.length));
      for (var i = 0; i < diff.connections.length; i++) {
        items.add(_connectionRow(diff.connections[i], i));
      }
    }
    if (widget.embedded) return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: items);
    return ListView.builder(
      key: const ValueKey('scene-diff-list'),
      padding: EdgeInsetsDirectional.fromSTEB(theme.space(3), theme.space(2), theme.space(3), theme.space(4)),
      itemCount: items.length,
      itemBuilder: (context, i) => items[i],
    );
  }

  Widget _parentRow(_TreeNode t) {
    final name = t.segments.isEmpty ? '.' : t.segments.last;
    return _DiffRow(
      key: ValueKey('scene-parent:${t.path}'),
      depth: t.depth,
      glyph: GhIcons.node,
      dim: true,
      semanticLabel: name,
      tooltip: t.path,
      content: _RichLine(titleKey: 'scene-parent-title:${t.path}', name: name, meta: const [], dim: true),
    );
  }

  Widget _nodeRow(_TreeNode t, NodeChange change) {
    final state = _nodeState(change.kind);
    final word = _nodeKindLabel(change.kind);
    final name = change.path == '.' ? change.name : t.segments.last;
    final meta = <String>[
      if (change.type != null) change.type!,
      if (change.instance != null) change.instance!,
      if (change.oldPath != null && change.oldPath != change.path)
        gitTr('scene_was', args: {'path': change.oldPath == '.' ? (change.oldName ?? '.') : change.oldPath}),
    ];
    final id = 'n:${change.path}';
    return _DiffRow(
      key: ValueKey('scene-node:${change.path}'),
      depth: t.depth,
      state: state,
      stateWord: word,
      markerKey: 'scene-marker:${change.path}',
      glyph: sceneNodeIcon(change.type),
      semanticLabel: '$word: $name${meta.isEmpty ? '' : ', ${meta.join(', ')}'}',
      tooltip: [change.path == '.' ? name : change.path, ...meta].join('  ·  '),
      content: _RichLine(titleKey: 'scene-node-title:${change.path}', name: name, meta: meta, struck: state == _State.removed),
      props: change.props,
      propKey: 'scene-prop:${change.path}',
      expanded: _open(id, change.props.length),
      onToggle: change.props.isEmpty ? null : () => _toggle(id),
    );
  }

  Widget _resourceRow(ResChange change, int index) {
    final state = _changeState(change.kind);
    final word = _changeKindLabel(change.kind);
    final kindName = gitTr(switch (change.resKind) {
      ResKind.ext => 'scene_res_ext',
      ResKind.sub => 'scene_res_sub',
      ResKind.main => 'scene_res_main',
    });
    final title = change.path ?? (change.type ?? kindName);
    final meta = <String>[
      kindName,
      if (change.path != null && change.type != null) change.type! else if (change.path == null && change.id.isNotEmpty) change.id,
    ];
    final key = 'res$index';
    final id = 'r:$index';
    final icon = sceneNodeIcon(change.type);
    return _DiffRow(
      key: ValueKey('scene-res:$key'),
      state: state,
      stateWord: word,
      markerKey: 'scene-marker:$key',
      glyph: icon == GhIcons.node ? GhIcons.cube : icon,
      semanticLabel: '$word: $title, ${meta.join(', ')}',
      tooltip: '$title  ·  ${meta.join('  ·  ')}',
      content: _ResourceLine(titleKey: 'scene-res-title:$key', title: title, meta: meta.join('  ·  ')),
      props: change.props,
      propKey: 'scene-res-prop:$key',
      expanded: _open(id, change.props.length),
      onToggle: change.props.isEmpty ? null : () => _toggle(id),
    );
  }

  Widget _connectionRow(ConnChange change, int index) {
    final state = _changeState(change.kind);
    final word = _changeKindLabel(change.kind);
    final key = 'conn$index';
    final id = 'c:$index';
    final target = change.to == '.' ? change.method : '${change.to}.${change.method}';
    return _DiffRow(
      key: ValueKey('scene-conn:$key'),
      state: state,
      stateWord: word,
      markerKey: 'scene-marker:$key',
      glyph: GhIcons.plug,
      semanticLabel: '$word: ${change.signal}, ${change.from} → ${change.to}, ${change.method}',
      tooltip: '${change.signal}  ·  ${change.from} → ${change.to}  ·  ${change.method}()',
      content: _RichLine(titleKey: 'scene-conn-title:$key', name: change.signal, meta: ['${change.from} → $target'], metaMono: true),
      props: change.props,
      propKey: 'scene-conn-prop:$key',
      expanded: _open(id, change.props.length),
      onToggle: change.props.isEmpty ? null : () => _toggle(id),
    );
  }
}

/// "9 added · 2 changed · 1 removed": plain muted text, only the counts carry a colour.
class _Summary extends StatelessWidget {
  const _Summary({required this.diff});

  final SceneDiff diff;

  Map<_State, int> get _counts {
    final c = {for (final s in _State.values) s: 0};
    void add(_State s) => c[s] = c[s]! + 1;
    for (final n in diff.nodes) {
      add(_nodeState(n.kind));
    }
    for (final r in diff.resources) {
      add(_changeState(r.kind));
    }
    for (final r in diff.connections) {
      add(_changeState(r.kind));
    }
    c[_State.changed] = c[_State.changed]! + c.remove(_State.moved)!;
    return c;
  }

  int get total => _counts.values.fold(0, (a, b) => a + b);

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final counts = _counts;
    final muted = theme.text(size: GhTextSize.x2s, color: theme.mutedText(0.7));
    final spans = <InlineSpan>[];
    for (final (state, key) in [
      (_State.added, 'scene_sum_added'),
      (_State.changed, 'scene_sum_changed'),
      (_State.removed, 'scene_sum_removed'),
    ]) {
      final n = counts[state]!;
      if (n == 0) continue;
      if (spans.isNotEmpty) spans.add(const TextSpan(text: ' · '));
      final text = gitTr(key, args: {'n': n}).replaceAll(' ', ' ');
      final at = text.indexOf('$n');
      if (at < 0) {
        spans.add(TextSpan(text: text));
        continue;
      }
      spans.add(TextSpan(text: text.substring(0, at)));
      spans.add(
        TextSpan(
          text: '$n',
          style: TextStyle(color: _stateColor(theme, state), fontWeight: GhWeight.semibold),
        ),
      );
      spans.add(TextSpan(text: text.substring(at + '$n'.length)));
    }
    return Padding(
      padding: EdgeInsetsDirectional.only(top: theme.space(0.5), bottom: theme.space(0.5), start: theme.space(1.5)),
      child: Text.rich(
        TextSpan(children: spans),
        key: const ValueKey('scene-summary'),
        style: muted,
      ),
    );
  }
}

/// A thin divider with the section name and its count: "Nodes  9".
class _SectionTitle extends StatelessWidget {
  const _SectionTitle({required this.id, required this.title, required this.count});

  final String id;
  final String title;
  final int count;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final style = theme.text(size: GhTextSize.x3s, weight: GhWeight.medium, color: theme.mutedText(0.7));
    return Padding(
      padding: EdgeInsetsDirectional.only(top: theme.space(4), bottom: theme.space(2)),
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: theme.line.withValues(alpha: 0.6))),
        ),
        child: Padding(
          padding: EdgeInsetsDirectional.fromSTEB(theme.space(1.5), 0, theme.space(1.5), theme.space(1)),
          child: Row(
            spacing: theme.space(2),
            children: [
              Expanded(
                child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
              ),
              Text(
                '$count',
                key: ValueKey('scene-section:$id'),
                style: style.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Faint vertical lines under the marker column of every ancestor level.
class _GuidePainter extends CustomPainter {
  _GuidePainter({required this.levels, required this.color, required this.rtl, required this.offset});

  final int levels;
  final Color color;
  final bool rtl;
  final double offset;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1;
    for (var i = 0; i < levels; i++) {
      final x = i * _indentStep + offset;
      final dx = rtl ? size.width - x : x;
      canvas.drawLine(Offset(dx, 0), Offset(dx, size.height), paint);
    }
  }

  @override
  bool shouldRepaint(_GuidePainter old) => old.levels != levels || old.color != color || old.rtl != rtl || old.offset != offset;
}

/// One dense row: marker, type glyph, content, and (for a changed row with properties) a chevron that opens the
/// property diffs under it. No card, no border: the state shows in the marker and a faint tint.
class _DiffRow extends StatefulWidget {
  const _DiffRow({
    super.key,
    this.depth = 0,
    this.state,
    this.stateWord = '',
    this.markerKey,
    required this.glyph,
    required this.content,
    required this.semanticLabel,
    this.tooltip,
    this.dim = false,
    this.props = const [],
    this.propKey = '',
    this.expanded = false,
    this.onToggle,
  });

  final int depth;
  final _State? state;
  final String stateWord;
  final String? markerKey;
  final FaIconData glyph;
  final Widget content;
  final String semanticLabel;
  final String? tooltip;
  final bool dim;
  final List<PropChange> props;
  final String propKey;
  final bool expanded;
  final VoidCallback? onToggle;

  @override
  State<_DiffRow> createState() => _DiffRowState();
}

class _DiffRowState extends State<_DiffRow> {
  bool _hovered = false;

  Widget _body(BuildContext context, GhTheme theme, bool highlighted) {
    final radius = BorderRadius.circular(theme.radiusSm);
    final state = widget.state;
    final color = state == null ? null : _stateColor(theme, state);
    final tint = color == null ? theme.raised.withValues(alpha: 0) : color.withValues(alpha: 0.05);
    final bg = highlighted ? Color.alphaBlend(theme.raised.withValues(alpha: 0.5), tint) : tint;
    final markerStyle = theme.text(size: GhTextSize.x2s, weight: GhWeight.bold, mono: true, color: color ?? theme.muted);
    Widget marker = SizedBox(
      width: theme.space(4),
      child: Center(child: Text(state == null ? '' : _glyph(state), style: markerStyle)),
    );
    if (state != null) {
      marker = GhTooltip(key: widget.markerKey == null ? null : ValueKey(widget.markerKey!), message: widget.stateWord, child: marker);
    }
    final chevron = widget.props.isEmpty
        ? null
        : AnimatedRotation(
            turns: widget.expanded ? 0 : (Directionality.of(context) == TextDirection.rtl ? 0.25 : -0.25),
            duration: GhMotion.of(context).css(GhDurations.color),
            curve: GhCurves.outExpo,
            child: GhIcon(GhIcons.chevronDown, size: theme.space(3), color: theme.mutedText(0.7)),
          );
    Widget content = widget.content;
    if (widget.tooltip != null) content = GhTooltip(message: widget.tooltip, child: content);
    return Padding(
      padding: EdgeInsetsDirectional.only(start: widget.depth * _indentStep),
      child: GhAnimatedBox(
        color: bg,
        borderRadius: radius,
        constraints: BoxConstraints(minHeight: theme.space(8)),
        alignment: AlignmentDirectional.centerStart,
        padding: EdgeInsetsDirectional.only(end: theme.space(1.5), top: theme.space(1.5), bottom: theme.space(1.5)),
        child: Row(
          children: [
            marker,
            SizedBox(width: theme.space(1.5)),
            GhIcon(widget.glyph, size: theme.space(3.5), color: widget.dim ? theme.mutedText(0.4) : theme.mutedText(0.7)),
            SizedBox(width: theme.space(2)),
            Expanded(child: content),
            if (chevron != null) ...[SizedBox(width: theme.space(1)), chevron],
          ],
        ),
      ),
    );
  }

  Widget _props(GhTheme theme) {
    final open = widget.expanded && widget.props.isNotEmpty;
    final start = widget.depth * _indentStep + theme.space(4) + theme.space(1.5) + theme.space(3.5) + theme.space(2);
    return AnimatedSize(
      duration: GhMotion.of(context).css(GhDurations.color),
      curve: GhCurves.outExpo,
      alignment: AlignmentDirectional.topStart,
      child: !open
          ? const SizedBox(width: double.infinity)
          : Padding(
              padding: EdgeInsetsDirectional.only(start: start, end: theme.space(1.5), top: theme.space(0.5), bottom: theme.space(1.5)),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: theme.space(1.5),
                children: [for (final p in widget.props) _PropBlock(change: p, keyName: '${widget.propKey}:${p.key}')],
              ),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final radius = BorderRadius.circular(theme.radiusSm);
    final Widget row;
    if (widget.onToggle != null) {
      row = GhPressable(
        onPressed: widget.onToggle,
        borderRadius: radius,
        ripple: false,
        pressMotion: false,
        semanticLabel: widget.semanticLabel,
        expanded: widget.expanded,
        excludeChildSemantics: true,
        builder: (context, states) => _body(context, theme, states.highlighted || _hovered),
      );
    } else {
      row = Semantics(
        container: true,
        label: widget.semanticLabel,
        child: ExcludeSemantics(child: _body(context, theme, _hovered)),
      );
    }
    final column = Padding(
      padding: EdgeInsetsDirectional.only(bottom: theme.space(0.75)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [row, _props(theme)]),
    );
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: widget.depth == 0
          ? column
          : CustomPaint(
              painter: _GuidePainter(
                levels: widget.depth,
                color: theme.line.withValues(alpha: 0.55),
                rtl: Directionality.of(context) == TextDirection.rtl,
                offset: theme.space(2),
              ),
              child: column,
            ),
    );
  }
}

/// Name in ink, then the type (and instance, and "was ...") muted on the same line. The tail ellipsizes first.
class _RichLine extends StatelessWidget {
  const _RichLine({
    required this.titleKey,
    required this.name,
    required this.meta,
    this.dim = false,
    this.struck = false,
    this.metaMono = false,
  });

  final String titleKey;
  final String name;
  final List<String> meta;
  final bool dim;
  final bool struck;
  final bool metaMono;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final nameStyle = theme
        .text(
          size: GhTextSize.xs,
          weight: GhWeight.medium,
          color: dim ? theme.mutedText(0.55) : (struck ? theme.mutedText(0.9) : theme.ink),
        )
        .copyWith(decoration: struck ? TextDecoration.lineThrough : null, decorationColor: theme.mutedText(0.6));
    final metaStyle = theme.text(size: GhTextSize.x2s, mono: metaMono, color: theme.mutedText(0.7));
    return _code(
      context,
      (align) => Text.rich(
        key: ValueKey(titleKey),
        textAlign: align,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        TextSpan(
          children: [
            TextSpan(text: name, style: nameStyle),
            if (meta.isNotEmpty) TextSpan(text: '   ${meta.join('  ·  ')}', style: metaStyle),
          ],
        ),
      ),
    );
  }
}

double _textWidth(BuildContext context, String text, TextStyle style) {
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
    maxLines: 1,
  )..layout();
  final width = painter.width;
  painter.dispose();
  return width;
}

/// [text] cut from the start so its end stays readable: `res://addons/gut/UserFileViewer.gd` becomes
/// `.../gut/UserFileViewer.gd`, whole segments first and single characters only for the last one.
String _cutFromStart(BuildContext context, String text, TextStyle style, double maxWidth) {
  bool fits(String s) => _textWidth(context, s, style) <= maxWidth - 10;
  if (fits(text)) return text;
  final parts = text.split('/');
  for (var i = 1; i < parts.length; i++) {
    final candidate = '…/${parts.sublist(i).join('/')}';
    if (fits(candidate)) return candidate;
  }
  final last = parts.last;
  var lo = 0;
  var hi = last.length;
  while (lo < hi) {
    final mid = (lo + hi + 1) ~/ 2;
    if (fits('…${last.substring(last.length - mid)}')) {
      lo = mid;
    } else {
      hi = mid - 1;
    }
  }
  return '…${last.substring(last.length - lo)}';
}

class _StartEllipsisText extends StatelessWidget {
  const _StartEllipsisText({required this.textKey, required this.text, required this.style, required this.width});

  final String textKey;
  final String text;
  final TextStyle style;
  final double width;

  @override
  Widget build(BuildContext context) {
    final shown = _cutFromStart(context, text, style, width);
    return _code(
      context,
      (align) =>
          Text(shown, key: ValueKey(textKey), textAlign: align, maxLines: 1, softWrap: false, overflow: TextOverflow.clip, style: style),
    );
  }
}

/// A resource path in mono, ellipsized from the start, with "External resource · Script" after it when it fits and
/// under it when it does not.
class _ResourceLine extends StatelessWidget {
  const _ResourceLine({required this.titleKey, required this.title, required this.meta});

  final String titleKey;
  final String title;
  final String meta;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final pathStyle = theme.text(size: GhTextSize.x2s, mono: true, color: theme.ink);
    final metaStyle = theme.text(size: GhTextSize.x2s, color: theme.mutedText(0.7));
    final gap = theme.space(2);
    return LayoutBuilder(
      builder: (context, box) {
        final pathWidth = _textWidth(context, title, pathStyle);
        final metaWidth = _textWidth(context, meta, metaStyle);
        final metaText = Text(meta, maxLines: 1, overflow: TextOverflow.ellipsis, style: metaStyle);
        if (pathWidth + gap + metaWidth <= box.maxWidth) {
          return Row(
            children: [
              _StartEllipsisText(textKey: titleKey, text: title, style: pathStyle, width: pathWidth + 12),
              SizedBox(width: gap),
              Flexible(child: metaText),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _StartEllipsisText(textKey: titleKey, text: title, style: pathStyle, width: box.maxWidth),
            SizedBox(height: theme.space(0.5)),
            metaText,
          ],
        );
      },
    );
  }
}

/// A property change: the key as a small muted label, then `- old` and `+ new` lines. Long values ellipsize, show in
/// full in a tooltip and copy on tap.
class _PropBlock extends StatelessWidget {
  const _PropBlock({required this.change, required this.keyName});

  final PropChange change;
  final String keyName;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final old = change.old;
    final value = change.new_;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: theme.space(0.5),
      children: [
        _code(
          context,
          (align) => Text(
            change.key,
            key: ValueKey(keyName),
            textAlign: align,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.text(size: GhTextSize.x3s, mono: true, color: theme.mutedText(0.75)),
          ),
        ),
        if (old != null) _ValueLine(keyName: '$keyName:old', sign: '−', value: old, color: theme.dangerText),
        if (value != null) _ValueLine(keyName: '$keyName:new', sign: '+', value: value, color: theme.mintText),
      ],
    );
  }
}

class _ValueLine extends StatelessWidget {
  const _ValueLine({required this.keyName, required this.sign, required this.value, required this.color});

  final String keyName;
  final String sign;
  final String value;
  final Color color;

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: value));
    ghToasts.pushToast(GhToastType.success, gitTr('scene_value_copied'));
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final style = theme.text(size: GhTextSize.x2s, mono: true, color: color);
    return GhTooltip(
      message: value,
      child: GhPressable(
        onPressed: _copy,
        semanticLabel: '$sign $value',
        borderRadius: BorderRadius.circular(theme.radiusSm),
        builder: (context, states) => DecoratedBox(
          decoration: BoxDecoration(
            color: color.withValues(alpha: states.highlighted ? 0.16 : 0.08),
            borderRadius: BorderRadius.circular(theme.radiusSm),
          ),
          child: Padding(
            padding: EdgeInsetsDirectional.symmetric(horizontal: theme.space(1.5), vertical: theme.space(0.5)),
            child: Row(
              spacing: theme.space(1.5),
              children: [
                SizedBox(
                  width: theme.space(2.5),
                  child: Text(
                    sign,
                    textAlign: TextAlign.center,
                    style: style.copyWith(fontWeight: GhWeight.bold),
                  ),
                ),
                Expanded(
                  child: _code(
                    context,
                    (align) =>
                        Text(value, key: ValueKey(keyName), textAlign: align, maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A note above a text diff that stands in for a scene view that could not be built.
class SceneFallbackNote extends StatelessWidget {
  const SceneFallbackNote({super.key, required this.reason});

  final String reason;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return Container(
      key: const ValueKey('scene-fallback'),
      padding: EdgeInsetsDirectional.symmetric(horizontal: theme.space(4), vertical: theme.space(2.5)),
      decoration: BoxDecoration(
        color: theme.amberText.withValues(alpha: 0.08),
        border: Border(bottom: BorderSide(color: theme.line)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: theme.space(0.5),
        children: [
          Text(
            gitTr('scene_fallback'),
            style: theme.text(size: GhTextSize.x2s, color: theme.amberText),
          ),
          if (reason.isNotEmpty)
            Text(
              reason,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: theme.text(size: GhTextSize.x3s, mono: true, color: theme.mutedText(0.6)),
            ),
        ],
      ),
    );
  }
}

/// The "Scene | Text" switch above a scene file's diff.
class SceneModeBar extends StatelessWidget {
  const SceneModeBar({super.key, required this.scene, required this.onChanged});

  final bool scene;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return Container(
      alignment: AlignmentDirectional.centerStart,
      padding: EdgeInsetsDirectional.symmetric(horizontal: theme.space(3), vertical: theme.space(1.5)),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: theme.line.withValues(alpha: 0.6))),
      ),
      child: GhSegmented(
        key: const ValueKey('scene-mode'),
        value: scene ? 'scene' : 'text',
        options: [ghSegment('scene', gitTr('scene_tab_scene')), ghSegment('text', gitTr('scene_tab_text'))],
        onChanged: (v) => onChanged(v == 'scene'),
      ),
    );
  }
}

/// Loads and shows the scene diff of [file] between two revisions. When the file cannot be read as a scene (or is too
/// large) it says so and shows [textBuilder] instead.
class SceneDiffBody extends StatefulWidget {
  const SceneDiffBody({
    super.key,
    required this.projectPath,
    required this.file,
    required this.revA,
    required this.revB,
    required this.textBuilder,
    this.revision = 0,
  });

  final String projectPath;
  final String file;
  final String revA;
  final String revB;
  final WidgetBuilder textBuilder;

  /// A change reloads the diff in place, without a loading flash.
  final int revision;

  @override
  State<SceneDiffBody> createState() => _SceneDiffBodyState();
}

class _SceneDiffBodyState extends State<SceneDiffBody> {
  SceneDiff? _diff;
  String? _error;
  int _token = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(SceneDiffBody old) {
    super.didUpdateWidget(old);
    if (old.projectPath != widget.projectPath || old.file != widget.file || old.revA != widget.revA || old.revB != widget.revB) {
      _diff = null;
      _load();
    } else if (old.revision != widget.revision) {
      _load();
    }
  }

  @override
  void dispose() {
    _token++;
    super.dispose();
  }

  void _load() {
    final token = ++_token;
    _error = null;
    GitApi.sceneDiff(widget.projectPath, widget.file, widget.revA, widget.revB).then(
      (diff) {
        if (!mounted || token != _token) return;
        setState(() => _diff = diff);
      },
      onError: (Object e) {
        if (!mounted || token != _token) return;
        setState(() => _error = '$e');
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final diff = _diff;
    if (_error != null) {
      // The bridge never throws for a file it cannot read; this is a failed call. Same fallback as an unreadable scene.
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SceneFallbackNote(reason: _error!),
          Expanded(child: widget.textBuilder(context)),
        ],
      );
    }
    if (diff == null) return const SingleChildScrollView(child: DiffSkeleton());
    final reason = diff.fallbackReason;
    if (reason != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SceneFallbackNote(reason: reason),
          Expanded(child: widget.textBuilder(context)),
        ],
      );
    }
    if (diff.nodes.isEmpty && diff.resources.isEmpty && diff.connections.isEmpty) {
      return Center(
        child: Padding(
          padding: EdgeInsets.all(theme.space(5)),
          child: Text(
            key: const ValueKey('scene-empty'),
            gitTr('scene_no_changes'),
            textAlign: TextAlign.center,
            style: theme.text(size: GhTextSize.xs, color: theme.mutedText(0.6)),
          ),
        ),
      );
    }
    return SceneDiffView(diff: diff);
  }
}

/// The scene diff of one file in a modal, for a commit's changed file.
class SceneDiffModal extends StatefulWidget {
  const SceneDiffModal({
    super.key,
    required this.projectPath,
    required this.file,
    required this.revA,
    required this.revB,
    required this.textBuilder,
    required this.onClose,
  });

  final String projectPath;
  final String file;
  final String revA;
  final String revB;
  final WidgetBuilder textBuilder;
  final VoidCallback onClose;

  @override
  State<SceneDiffModal> createState() => _SceneDiffModalState();
}

class _SceneDiffModalState extends State<SceneDiffModal> {
  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return GhModalShell(
      icon: GhIcon(GhIcons.node, size: theme.space(5), color: theme.accentBright),
      title: widget.file,
      maxWidth: GhModalWidth.x3l,
      onClose: widget.onClose,
      bodyHeight: diffModalBodyHeightFor(context),
      child: SceneDiffBody(
        projectPath: widget.projectPath,
        file: widget.file,
        revA: widget.revA,
        revB: widget.revB,
        textBuilder: widget.textBuilder,
      ),
    );
  }
}

double diffModalBodyHeightFor(BuildContext context) => (MediaQuery.sizeOf(context).height * 0.88 - 96).clamp(160.0, 560.0);
