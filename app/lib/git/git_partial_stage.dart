import 'package:material_ui/material_ui.dart';

import '../design/design.dart';
import '../logic/git_patch.dart';
import '../ui/controls/checkbox.dart';
import '../ui/core/interaction.dart';
import '../ui/core/tooltip.dart';
import '../ui/reusables/modal_kit.dart';
import 'diff_body.dart';
import 'git_actions.dart';

/// A fingerprint of a diff's rows. A reload that gives the same fingerprint is the same diff, so a selection made
/// on it still points at the same lines; any other one means the file changed and the selection is dropped.
int diffFingerprint(List<DiffRow> rows) => Object.hashAll([rows.length, for (final r in rows) Object.hash(r.kind, r.content, r.text)]);

/// The text of the note that replaces the checkboxes when [refusal] applies.
String partialRefusalText(PatchRefusal refusal) => switch (refusal) {
  PatchRefusal.untracked => gitTr('partial_refused_untracked'),
  PatchRefusal.added => gitTr('partial_refused_added'),
  PatchRefusal.deleted => gitTr('partial_refused_deleted'),
  PatchRefusal.renamed => gitTr('partial_refused_renamed'),
  PatchRefusal.conflicted => gitTr('partial_refused_conflicted'),
  PatchRefusal.noText || PatchRefusal.special => gitTr('partial_refused_no_text'),
  PatchRefusal.nothingSelected => '',
};

/// A one-line note above or instead of the diff.
class GitPartialNote extends StatelessWidget {
  const GitPartialNote({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return Container(
      key: const ValueKey('git-partial-note'),
      width: double.infinity,
      padding: EdgeInsets.symmetric(horizontal: theme.space(4), vertical: theme.space(2.5)),
      decoration: BoxDecoration(
        color: theme.amber.withValues(alpha: 0.06),
        border: Border(bottom: BorderSide(color: theme.line)),
      ),
      child: Text(
        text,
        style: theme.text(size: GhTextSize.xs, color: theme.mutedText(0.8)),
      ),
    );
  }
}

/// The diff rows with a checkbox per hunk and per changed line. [selection] holds row indexes.
class GitPartialDiffSliver extends StatefulWidget {
  const GitPartialDiffSliver({super.key, required this.rows, required this.selection, required this.onChanged, this.enabled = true});

  final List<DiffRow> rows;
  final Set<int> selection;
  final ValueChanged<Set<int>> onChanged;
  final bool enabled;

  @override
  State<GitPartialDiffSliver> createState() => _GitPartialDiffSliverState();
}

class _GitPartialDiffSliverState extends State<GitPartialDiffSliver> {
  final DiffHScroll _scroll = DiffHScroll();

  List<DiffRow> get rows => widget.rows;
  Set<int> get selection => widget.selection;
  ValueChanged<Set<int>> get onChanged => widget.onChanged;
  bool get enabled => widget.enabled;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _toggle(Iterable<int> indexes, bool on) {
    final next = {...selection};
    if (on) {
      next.addAll(indexes);
    } else {
      next.removeAll(indexes);
    }
    onChanged(next);
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final boxWidth = theme.space(6);
    _scroll.measure(context, theme, rows);
    return SliverPadding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      sliver: SliverVariedExtentList.builder(
        itemCount: rows.length,
        itemExtentBuilder: (index, _) => index < rows.length ? rows[index].heightFor(theme) : null,
        itemBuilder: (context, index) {
          final row = rows[index];
          Widget box = const SizedBox.shrink();
          if (row.isHeader) {
            final changes = hunkChangeRows(rows, index);
            final picked = changes.where(selection.contains).length;
            final all = changes.isNotEmpty && picked == changes.length;
            box = GhCheckbox(
              key: ValueKey('git-hunk-$index'),
              checked: all,
              indeterminate: picked > 0 && !all,
              label: gitTr('partial_hunk'),
              onChanged: enabled && changes.isNotEmpty ? (on) => _toggle(changes, on) : null,
            );
          } else if (isChangeRow(row)) {
            box = GhCheckbox(
              key: ValueKey('git-line-$index'),
              checked: selection.contains(index),
              label: gitTr('partial_line', args: {'line': '${row.newNum ?? row.oldNum ?? index}'}),
              onChanged: enabled ? (on) => _toggle([index], on) : null,
            );
          }
          return Row(
            children: [
              SizedBox(
                width: boxWidth,
                child: Center(child: box),
              ),
              Expanded(
                child: DiffRowView(row: row, scroll: _scroll),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// The bar under a partial staging diff: the button that applies the selection, and a way to clear it.
class GitPartialBar extends StatelessWidget {
  const GitPartialBar({
    super.key,
    required this.count,
    required this.staged,
    required this.enabled,
    required this.onApply,
    required this.onClear,
  });

  final int count;

  /// True when the diff shown is the staged one, so the button unstages.
  final bool staged;
  final bool enabled;
  final VoidCallback onApply;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final label = gitTr(staged ? 'partial_unstage' : 'partial_stage', args: {'count': '$count'});
    return Container(
      padding: EdgeInsets.symmetric(horizontal: theme.space(3), vertical: theme.space(2)),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: theme.line)),
      ),
      child: Row(
        spacing: theme.space(2),
        children: [
          Expanded(
            child: GhBusyButton(
              key: const ValueKey('git-partial-apply'),
              onPressed: enabled && count > 0 ? onApply : null,
              busy: false,
              expand: true,
              icon: staged ? GhIcons.minus : GhIcons.plus,
              label: label,
            ),
          ),
          if (count > 0)
            GhTooltip(
              message: gitTr('partial_clear'),
              child: GhPressable(
                key: const ValueKey('git-partial-clear'),
                onPressed: onClear,
                semanticLabel: gitTr('partial_clear'),
                borderRadius: BorderRadius.circular(theme.radiusItem),
                builder: (context, states) => Padding(
                  padding: EdgeInsets.all(theme.space(1.5)),
                  child: GhIcon(GhIcons.x, size: theme.space(4), color: states.highlighted ? theme.ink : theme.mutedText(0.7)),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
