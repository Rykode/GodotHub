import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../design/design.dart';
import '../src/rust/api/types.dart';

const double diffLineHeight = 20;
const double diffHeaderHeight = 28;

double diffLineHeightFor(GhTheme theme) => theme.rem(1.25);
double diffHeaderHeightFor(GhTheme theme) => theme.rem(1.75);

@immutable
class DiffRow {
  const DiffRow.header(String this.text) : kind = null, content = null, oldNum = null, newNum = null;

  const DiffRow.line({required String this.kind, required String this.content, this.oldNum, this.newNum}) : text = null;

  final String? text;
  final String? kind;
  final String? content;
  final int? oldNum;
  final int? newNum;

  bool get isHeader => text != null;

  double get height => isHeader ? diffHeaderHeight : diffLineHeight;

  double heightFor(GhTheme theme) => isHeader ? diffHeaderHeightFor(theme) : diffLineHeightFor(theme);
}

List<DiffRow> buildDiffRows(GitDiffResult diff) {
  final rows = <DiffRow>[];
  for (final h in diff.hunks) {
    rows.add(DiffRow.header('@@ -${h.oldStart},${h.oldLines} +${h.newStart},${h.newLines} @@'));
    var oldLn = h.oldStart;
    var newLn = h.newStart;
    for (final l in h.lines) {
      final isAdd = l.kind == 'add';
      final isDel = l.kind == 'delete';
      if (l.kind == 'no_newline') {
        // `\ No newline at end of file` (partial staging diffs only): not a line, so it takes no numbers.
        rows.add(DiffRow.line(kind: l.kind, content: l.content));
        continue;
      }
      rows.add(DiffRow.line(kind: l.kind, content: l.content, oldNum: isAdd ? null : oldLn, newNum: isDel ? null : newLn));
      if (isDel) {
        oldLn += 1;
      } else if (isAdd) {
        newLn += 1;
      } else {
        oldLn += 1;
        newLn += 1;
      }
    }
  }
  return rows;
}

({int adds, int dels}) diffCounts(GitDiffResult diff) {
  var adds = 0;
  var dels = 0;
  for (final h in diff.hunks) {
    for (final l in h.lines) {
      if (l.kind == 'add') adds++;
      if (l.kind == 'delete') dels++;
    }
  }
  return (adds: adds, dels: dels);
}

/// A tab is shown four columns wide; a raw tab would draw about one space.
String diffDisplayText(String content) => content.replaceAll('\r', '').replaceAll('\t', '    ');

/// The sideways scroll position that every row of one diff body shares, so long lines move together.
class DiffHScroll {
  final ValueNotifier<double> offset = ValueNotifier(0);

  /// Width of the longest line and of the area a row's text is drawn in; they bound [offset].
  double textWidth = 0;
  double viewWidth = 0;

  double get max => (textWidth - viewWidth).clamp(0, double.infinity);

  List<DiffRow>? _measured;
  bool _disposed = false;

  /// Measures the widest line once per list of [rows]. The font is monospace, so the line with the most characters is the
  /// widest. Resets the position, because the rows are a different diff.
  void measure(BuildContext context, GhTheme theme, List<DiffRow> rows) {
    if (identical(_measured, rows)) return;
    _measured = rows;
    var longest = '';
    for (final row in rows) {
      final text = row.content;
      if (text == null) continue;
      final shown = diffDisplayText(text);
      if (shown.length > longest.length) longest = shown;
    }
    final painter = TextPainter(
      text: TextSpan(
        text: longest,
        style: theme.text(size: GhTextSize.xs, mono: true),
      ),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    textWidth = painter.width;
    painter.dispose();
    if (offset.value != 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_disposed) offset.value = 0;
      });
    }
  }

  void by(double dx) => offset.value = (offset.value + dx).clamp(0, max);

  void dispose() {
    _disposed = true;
    offset.dispose();
  }
}

class DiffRowView extends StatelessWidget {
  const DiffRowView({super.key, required this.row, this.scroll});

  final DiffRow row;

  /// Shared sideways scroll. Null clips a long line.
  final DiffHScroll? scroll;

  /// The line's text. With a shared [scroll] it can be dragged sideways (or moved with Shift and the wheel) when it is
  /// wider than the row.
  Widget _code(TextStyle style) {
    final content = diffDisplayText(row.content!);
    final scroll = this.scroll;
    if (scroll == null) {
      return Text(content, maxLines: 1, softWrap: false, overflow: TextOverflow.clip, style: style);
    }
    return LayoutBuilder(
      builder: (context, box) {
        scroll.viewWidth = box.maxWidth;
        // A wider pane can leave the text shifted past its new end.
        if (scroll.offset.value > scroll.max) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (scroll.offset.value > scroll.max) scroll.by(0);
          });
        }
        return Listener(
          onPointerSignal: (event) {
            if (event is! PointerScrollEvent) return;
            final shift = HardwareKeyboard.instance.isShiftPressed;
            final dx = event.scrollDelta.dx != 0 ? event.scrollDelta.dx : (shift ? event.scrollDelta.dy : 0.0);
            if (dx == 0 || scroll.max == 0) return;
            GestureBinding.instance.pointerSignalResolver.register(event, (_) => scroll.by(dx));
          },
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onHorizontalDragUpdate: scroll.max == 0 ? null : (d) => scroll.by(-d.delta.dx),
            child: ClipRect(
              child: ValueListenableBuilder<double>(
                valueListenable: scroll.offset,
                builder: (context, x, _) => OverflowBox(
                  alignment: AlignmentDirectional.centerStart,
                  minWidth: 0,
                  maxWidth: double.infinity,
                  child: Transform.translate(
                    offset: Offset(-x, 0),
                    child: Text(content, maxLines: 1, softWrap: false, style: style),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    if (row.isHeader) {
      return Container(
        height: diffHeaderHeightFor(theme),
        alignment: AlignmentDirectional.centerStart,
        padding: EdgeInsets.symmetric(horizontal: theme.space(4)),
        decoration: BoxDecoration(
          color: theme.accent.withValues(alpha: 0.05),
          border: Border.symmetric(horizontal: BorderSide(color: theme.accent.withValues(alpha: 0.1))),
        ),
        child: Text(
          row.text!,
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.clip,
          style: theme.text(size: GhTextSize.x2s, weight: GhWeight.medium, mono: true, color: theme.accentBright),
        ),
      );
    }
    final isAdd = row.kind == 'add';
    final isDel = row.kind == 'delete';
    final gutter = theme.text(size: GhTextSize.xs, mono: true, color: theme.mutedText(0.4), lineHeight: 20 / 12);
    Widget number(int? value) => SizedBox(
      width: theme.rem(2.5),
      child: Padding(
        padding: EdgeInsetsDirectional.only(end: theme.space(3)),
        child: Text(value?.toString() ?? '', textAlign: TextAlign.end, maxLines: 1, style: gutter),
      ),
    );
    return Container(
      height: diffLineHeightFor(theme),
      color: isAdd
          ? theme.mint.withValues(alpha: 0.05)
          : isDel
          ? theme.danger.withValues(alpha: 0.05)
          : null,
      padding: EdgeInsets.symmetric(horizontal: theme.space(4)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          ExcludeSemantics(child: number(row.oldNum)),
          ExcludeSemantics(child: number(row.newNum)),
          SizedBox(
            width: theme.rem(1),
            child: Text(
              isAdd
                  ? '+'
                  : isDel
                  ? '-'
                  : ' ',
              style: gutter.copyWith(
                color: isAdd
                    ? theme.mintText
                    : isDel
                    ? theme.dangerText
                    : theme.muted.withValues(alpha: 0.3),
              ),
            ),
          ),
          Expanded(child: _code(gutter.copyWith(color: theme.ink.withValues(alpha: 0.9)))),
        ],
      ),
    );
  }
}

class DiffBodySliver extends StatefulWidget {
  const DiffBodySliver({super.key, required this.rows, this.gutter});

  final List<DiffRow> rows;

  /// A cell placed before each row, such as the blame gutter. It has to be as tall as its row.
  final Widget Function(BuildContext context, int index)? gutter;

  @override
  State<DiffBodySliver> createState() => _DiffBodySliverState();
}

class _DiffBodySliverState extends State<DiffBodySliver> {
  final DiffHScroll _scroll = DiffHScroll();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final rows = widget.rows;
    final gutter = widget.gutter;
    _scroll.measure(context, theme, rows);
    return SliverPadding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      sliver: SliverVariedExtentList.builder(
        itemCount: rows.length,
        itemExtentBuilder: (index, _) => index < rows.length ? rows[index].heightFor(theme) : null,
        itemBuilder: (context, index) => gutter == null
            ? DiffRowView(row: rows[index], scroll: _scroll)
            : Row(
                children: [
                  gutter(context, index),
                  Expanded(
                    child: DiffRowView(row: rows[index], scroll: _scroll),
                  ),
                ],
              ),
      ),
    );
  }
}
