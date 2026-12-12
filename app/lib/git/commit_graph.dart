import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../api/opener.dart';
import '../design/design.dart';
import '../logic/blame.dart';
import '../logic/git_graph.dart';
import '../src/rust/api/types.dart';
import '../ui/core/button.dart';
import '../ui/core/i18n.dart';
import '../ui/core/interaction.dart';
import '../ui/core/tooltip.dart';
import '../ui/core/ui_settings.dart';
import '../ui/feedback/toast.dart';
import '../ui/overlays/context_menu.dart';
import '../ui/overlays/dropdown.dart';
import '../ui/overlays/menu.dart';
import 'blame_gutter.dart' show blameAgeText;
import 'git_actions.dart' show gitShortError;
import 'ref_chips.dart';

class RowGraphPainter extends CustomPainter {
  RowGraphPainter({required this.row, required this.surface, this.height = rowH, this.highlighted = false, this.rtl = false});

  final GraphRow row;
  final Color surface;
  final double height;
  final bool highlighted;
  final bool rtl;

  static double laneX(int lane) => lane * laneW + laneW / 2;

  @override
  void paint(Canvas canvas, Size size) {
    final mid = height / 2;
    double laneX(int lane) => rtl ? size.width - RowGraphPainter.laneX(lane) : RowGraphPainter.laneX(lane);
    final nodeX = laneX(row.lane);

    Paint stroke(int lane, double alpha) => Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.butt
      ..color = colorFromHex(colorFor(lane)).withValues(alpha: alpha);

    void vertical(int lane, double from, double to, double alpha) {
      canvas.drawLine(Offset(laneX(lane), from), Offset(laneX(lane), to), stroke(lane, alpha));
    }

    void curve(int lane, Offset from, Offset to, double alpha) {
      final dy = to.dy - from.dy;
      final path = Path()
        ..moveTo(from.dx, from.dy)
        ..cubicTo(from.dx, from.dy + dy * 0.65, to.dx, to.dy - dy * 0.65, to.dx, to.dy);
      canvas.drawPath(path, stroke(lane, alpha));
    }

    for (var i = 0; i < row.cells.length; i++) {
      if (row.cells[i].type == LaneCellType.empty) continue;
      final top = row.hasTop(i);
      final bottom = row.hasBottom(i);
      if (i == row.lane) {
        if (top) vertical(i, 0, mid, 0.9);
        if (bottom) vertical(i, mid, height, 0.9);
        continue;
      }
      final joined = row.joins.contains(i);
      if (joined && top && !bottom) {
        curve(i, Offset(laneX(i), 0), Offset(nodeX, mid), 0.9);
      } else if (joined && bottom) {
        if (top) vertical(i, 0, height, 0.9);
        curve(i, Offset(nodeX, mid), Offset(laneX(i), height), 0.9);
      } else {
        if (top && bottom) {
          vertical(i, 0, height, 0.9);
        } else if (top) {
          vertical(i, 0, mid, 0.9);
        } else if (bottom) {
          vertical(i, mid, height, 0.9);
        }
      }
    }

    final color = colorFromHex(colorFor(row.lane));
    final center = Offset(nodeX, mid);
    if (highlighted) {
      canvas.drawCircle(center, dotR + 5, Paint()..color = color.withValues(alpha: 0.28));
    }
    final grow = highlighted ? 1.0 : 0.0;
    if (row.isMerge) {
      canvas.drawCircle(center, dotR + 0.5 + grow, Paint()..color = surface);
      canvas.drawCircle(
        center,
        dotR - 0.5 + grow,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2,
      );
    } else {
      canvas.drawCircle(center, dotR + 1.5 + grow, Paint()..color = surface);
      canvas.drawCircle(center, dotR + grow, Paint()..color = color);
    }
  }

  @override
  bool shouldRepaint(RowGraphPainter oldDelegate) =>
      oldDelegate.row != row ||
      oldDelegate.surface != surface ||
      oldDelegate.height != height ||
      oldDelegate.highlighted != highlighted ||
      oldDelegate.rtl != rtl;
}

class CommitGraph extends StatefulWidget {
  const CommitGraph({super.key, required this.commits, this.remoteUrl, this.onOpenDetails, this.menuItems, this.trailing, this.refs});

  final List<GitLogEntry> commits;

  /// Branch, remote, tag and HEAD labels by full commit hash; they show as chips before the commit message.
  final Map<String, List<RefLabel>>? refs;
  final String? remoteUrl;
  final ValueChanged<String>? onOpenDetails;

  /// The right-click menu of a commit row; null means rows have no menu.
  final List<GhMenuItem> Function(GitLogEntry commit)? menuItems;

  /// A small widget at the end of a commit row, such as the play time chip.
  final Widget Function(GitLogEntry commit)? trailing;

  @override
  State<CommitGraph> createState() => _CommitGraphState();
}

class _CommitGraphState extends State<CommitGraph> {
  late List<GraphRow> _rows = buildGraphRows(widget.commits);

  @override
  void didUpdateWidget(CommitGraph oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.commits, widget.commits)) _rows = buildGraphRows(widget.commits);
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    if (widget.commits.isEmpty) {
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: theme.space(3), vertical: theme.space(2.5)),
        child: Text(
          ghTr('git:no_commits_found'),
          style: theme.text(size: GhTextSize.x2s, color: theme.mutedText(0.5)),
        ),
      );
    }
    final remote = widget.remoteUrl;
    final base = remote == null || remote.isEmpty ? null : remote.replaceFirst(RegExp(r'/+$'), '');
    final lanes = _rows.fold<int>(1, (most, row) => row.cells.length > most ? row.cells.length : most);
    return LayoutBuilder(
      builder: (context, constraints) {
        final cap = constraints.hasBoundedWidth ? math.max(laneW, constraints.maxWidth * 0.45) : double.infinity;
        final graphWidth = math.min(lanes * laneW, cap);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [for (final row in _rows) _row(theme, row, base, graphWidth)],
        );
      },
    );
  }

  Widget _row(GhTheme theme, GraphRow row, String? base, double graphWidth) {
    final c = row.commit;
    final url = base != null ? '$base/commit/${c.hash}' : null;
    final open = widget.onOpenDetails;
    final clickable = open != null || url != null;
    final rowHeight = rowH * theme.fontScale.clamp(1.0, 1.5);
    final date = _date(c.date);
    final meta = [c.author, date].where((part) => part.isNotEmpty).join(' · ');
    final rtl = Directionality.of(context) == TextDirection.rtl;
    void activate() {
      if (open != null) {
        open(c.hash);
      } else {
        OpenerApi.openUrl(url!).catchError((Object error) => ghToasts.pushToast(GhToastType.error, gitShortError(error)));
      }
    }

    final menu = widget.menuItems;
    return GhContextMenuArea(
      key: ValueKey(c.hash),
      enabled: menu != null,
      compact: true,
      items: () => menu!(c),
      child: Row(
        children: [
          Expanded(
            child: GhTooltip(
              content: _card(theme, row),
              side: GhSide.left,
              maxWidth: 320,
              delay: const Duration(milliseconds: 120),
              child: GhPressable(
                onPressed: !clickable ? null : activate,
                disabledOpacity: null,
                cursor: clickable ? SystemMouseCursors.click : SystemMouseCursors.basic,
                borderRadius: BorderRadius.circular(theme.radiusMd),
                excludeChildSemantics: true,
                semanticLabel: [c.message, c.author, date, shortHash(c.hash)].where((part) => part.isNotEmpty).join(', '),
                builder: (context, states) => GhAnimatedBox(
                  height: rowHeight,
                  color: states.highlighted && clickable ? theme.raised.withValues(alpha: 0.6) : theme.raised.withValues(alpha: 0),
                  borderRadius: BorderRadius.circular(theme.radiusMd),
                  padding: EdgeInsetsDirectional.only(end: theme.space(2)),
                  child: Row(
                    spacing: theme.space(1.5),
                    children: [
                      ClipRect(
                        child: CustomPaint(
                          size: Size(graphWidth, rowHeight),
                          painter: RowGraphPainter(
                            row: row,
                            surface: theme.surface,
                            height: rowHeight,
                            highlighted: states.highlighted,
                            rtl: rtl,
                          ),
                        ),
                      ),
                      Text(
                        shortHash(c.hash),
                        style: theme.text(size: GhTextSize.x3s, weight: GhWeight.semibold, mono: true, color: theme.accentBright),
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (widget.refs?[c.hash] case final labels? when labels.isNotEmpty)
                              LayoutBuilder(
                                builder: (context, box) => Row(
                                  spacing: theme.space(1.5),
                                  children: [
                                    ConstrainedBox(
                                      constraints: BoxConstraints(maxWidth: box.maxWidth * 0.6),
                                      child: RefChips(refs: labels, visible: box.maxWidth < 260 ? 1 : refChipsVisible),
                                    ),
                                    Expanded(child: _message(theme, c)),
                                  ],
                                ),
                              )
                            else
                              _message(theme, c),
                            if (meta.isNotEmpty)
                              Padding(
                                padding: EdgeInsets.only(top: theme.space(0.5)),
                                child: Text(
                                  meta,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.text(size: GhTextSize.x3s, color: theme.muted),
                                ),
                              ),
                          ],
                        ),
                      ),
                      if (widget.trailing != null) widget.trailing!(c),
                    ],
                  ),
                ),
              ),
            ),
          ),
          // The same menu as a right-click, reachable by keyboard and without a secondary button.
          if (menu != null)
            GhDropdown(
              items: menu(c),
              trigger: (context, open, toggle) => GhIconButton(
                key: ValueKey('commit-more-${c.hash}'),
                icon: GhIcons.more,
                tooltip: ghTr('project_more_aria'),
                onPressed: toggle,
                padding: 1,
              ),
            ),
        ],
      ),
    );
  }

  /// git's `%ar` is English; shown in the app's language when it can be read.
  String _date(String text) {
    final age = parseGitAge(text);
    return age == null ? text : blameAgeText(age);
  }

  Widget _message(GhTheme theme, GitLogEntry c) => Text(
    c.message,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: theme.text(size: GhTextSize.xs, color: theme.ink, lineHeight: 1.375),
  );

  Widget _card(GhTheme theme, GraphRow row) {
    final c = row.commit;
    final lane = colorFromHex(colorFor(row.lane));
    final muted = ghReadable(theme.muted, theme.raised, toward: theme.ink);
    final hashColor = ghReadable(theme.accentBright, theme.raised, toward: theme.ink);
    Widget meta(FaIconData icon, String text) => Row(
      mainAxisSize: MainAxisSize.min,
      spacing: theme.space(1.5),
      children: [
        GhIcon(icon, size: theme.space(3), color: muted),
        Flexible(
          child: Text(
            text,
            style: theme.text(size: GhTextSize.x2s, color: muted),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      spacing: theme.space(1.5),
      children: [
        Text(
          c.message,
          maxLines: 6,
          overflow: TextOverflow.ellipsis,
          style: theme.text(size: GhTextSize.xs, weight: GhWeight.semibold, lineHeight: 1.4),
        ),
        if (c.author.isNotEmpty) meta(GhIcons.user, c.author),
        if (c.date.isNotEmpty) meta(GhIcons.clock, _date(c.date)),
        Row(
          mainAxisSize: MainAxisSize.min,
          spacing: theme.space(1.5),
          children: [
            Container(
              width: theme.space(2),
              height: theme.space(2),
              decoration: BoxDecoration(color: lane, shape: BoxShape.circle),
            ),
            Flexible(
              child: Text(
                c.hash.length > 12 ? c.hash.substring(0, 12) : c.hash,
                style: theme.text(size: GhTextSize.x2s, weight: GhWeight.semibold, mono: true, color: hashColor),
              ),
            ),
          ],
        ),
        if (c.parents.isNotEmpty) meta(GhIcons.gitBranch, c.parents.map(shortHash).join(' + ')),
      ],
    );
  }
}
