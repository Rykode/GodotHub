import 'package:material_ui/material_ui.dart';

import '../design/design.dart';
import '../motion/motion.dart';
import '../ui/controls/spin.dart';
import '../ui/core/i18n.dart';
import '../ui/core/interaction.dart';
import '../ui/core/tooltip.dart';
import '../ui/feedback/toast.dart';

String gitTr(String key, {num? count, Map<String, Object?> args = const {}}) => ghTr('git:$key', count: count, args: args);

/// The first meaningful line of an error, cut short: a failed commit or pull carries git's whole output, which no toast can show.
String gitShortError(Object? error) {
  final text = '$error'.replaceFirst('CoreError: ', '');
  final line = text.split('\n').map((l) => l.trim()).firstWhere((l) => l.isNotEmpty, orElse: () => text.trim());
  return line.length > 160 ? '${line.substring(0, 160)}…' : line;
}

bool isBusyError(Object error) => error is StateError && error.message == 'busy';

/// The argument of a busy key such as `switch:<name>`, or null when [busy] has another prefix.
String? gitBusyArg(String? busy, String prefix) => busy != null && busy.startsWith(prefix) ? busy.substring(prefix.length) : null;

/// Runs a controller operation and toasts [success] or the git error. Returns whether it succeeded;
/// a call refused because another operation is running is dropped silently.
/// [errorAction] may offer a button on the error toast (a failed discard offers Restore).
Future<bool> gitAct(Future<void> Function() action, [String? success, GhToastAction? Function(Object error)? errorAction]) async {
  try {
    await action();
  } catch (e) {
    if (!isBusyError(e)) {
      final button = errorAction?.call(e);
      ghToasts.pushToast(
        GhToastType.error,
        gitShortError(e),
        ttlMs: button == null ? GhToastStore.defaultTtlMs : gitRestoreToastMs,
        action: button,
      );
    }
    return false;
  }
  if (success != null) ghToasts.pushToast(GhToastType.success, success);
  return true;
}

/// Like [gitAct], but for an action the user asked for explicitly and cannot repeat (a Restore button on a toast that
/// has already closed). While another operation holds the controller it waits and tries again every [poll], up to
/// [wait]. Returns whether it ran and succeeded; false when it gave up waiting, in which case [onGaveUp] runs.
Future<bool> gitActWhenFree(
  Future<void> Function() action, {
  String? success,
  Duration poll = const Duration(milliseconds: 200),
  Duration wait = const Duration(seconds: 60),
  void Function()? onGaveUp,
}) async {
  final deadline = DateTime.now().add(wait);
  while (true) {
    try {
      await action();
    } catch (e) {
      if (isBusyError(e)) {
        if (DateTime.now().isAfter(deadline)) {
          onGaveUp?.call();
          return false;
        }
        await Future<void>.delayed(poll);
        continue;
      }
      ghToasts.pushToast(GhToastType.error, gitShortError(e));
      return false;
    }
    if (success != null) ghToasts.pushToast(GhToastType.success, success);
    return true;
  }
}

/// How long the Restore toast stays after a discard.
const gitRestoreToastMs = 10000;

/// Runs a discard that returns the snapshot it saved. With a snapshot, the success toast stays 10 seconds and has a
/// Restore button that calls [restore]. Returns whether the discard succeeded.
Future<bool> gitDiscardAct(Future<String?> Function() discard, Future<void> Function(String id) restore, String success) async {
  GhToastAction restoreAction(String id) => GhToastAction(label: gitTr('restore_discarded'), onClick: () => _restoreFromToast(id, restore));
  String? snapshot;
  final ok = await gitAct(() async => snapshot = await discard(), null, (e) {
    final id = snapshotIdInError('$e');
    return id == null ? null : restoreAction(id);
  });
  if (!ok) return false;
  final id = snapshot;
  if (id == null) {
    ghToasts.pushToast(GhToastType.success, success);
  } else {
    ghToasts.pushToast(GhToastType.success, success, ttlMs: gitRestoreToastMs, action: restoreAction(id));
  }
  return true;
}

/// How long a Restore pressed on the toast waits for the controller to free up. Tests shorten it.
Duration gitRestoreWait = const Duration(seconds: 60);

/// The toast closes when its button is pressed, so a Restore that finds the controller busy waits for it instead of
/// doing nothing. If the wait runs out the toast comes back with the same button.
Future<void> _restoreFromToast(String id, Future<void> Function(String id) restore) {
  late GhToastAction again;
  again = GhToastAction(label: gitTr('restore_discarded'), onClick: () => _restoreFromToast(id, restore));
  return gitActWhenFree(
    () => restore(id),
    success: gitTr('restored_ok'),
    wait: gitRestoreWait,
    onGaveUp: () => ghToasts.pushToast(GhToastType.error, gitTr('restore_busy'), ttlMs: gitRestoreToastMs, action: again),
  );
}

/// The id of the snapshot a failed discard saved first. Rust ends such an error with
/// `(your changes are saved as snapshot <id> and can be restored)`; this reads it back (null for any other error).
String? snapshotIdInError(String message) => RegExp(r'saved as snapshot (\d+(?:-\d+)?) and can be restored').firstMatch(message)?.group(1);

/// A small icon button for row actions; [hover] tints the glyph on hover or keyboard focus.
class GitIconAction extends StatelessWidget {
  const GitIconAction({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    required this.hover,
    this.spin = false,
    this.size = 3,
    this.pad = 1,
  });

  final String tooltip;
  final FaIconData icon;
  final VoidCallback? onPressed;
  final Color hover;
  final bool spin;
  final double size;
  final double pad;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return GhTooltip(
      message: tooltip,
      child: GhPressable(
        onPressed: onPressed,
        semanticLabel: tooltip,
        disabledOpacity: 0.4,
        borderRadius: BorderRadius.circular(theme.radiusSm),
        builder: (context, states) {
          Widget glyph = GhIcon(icon, size: theme.space(size), color: states.highlighted ? hover : theme.muted.withValues(alpha: 0.6));
          if (spin) glyph = GhSpinning(child: glyph);
          return GhAnimatedBox(
            padding: EdgeInsets.all(theme.space(pad)),
            color: states.highlighted ? theme.raised : theme.raised.withValues(alpha: 0),
            borderRadius: BorderRadius.circular(theme.radiusSm),
            child: glyph,
          );
        },
      ),
    );
  }
}

/// A pressable row whose [actions] appear on hover or when anything in the row has keyboard focus.
class GitHoverRow extends StatefulWidget {
  const GitHoverRow({
    super.key,
    required this.child,
    required this.actions,
    required this.onPressed,
    this.bordered = false,
    this.selected = false,
  });

  final Widget child;
  final List<Widget> actions;
  final VoidCallback onPressed;
  final bool bordered;
  final bool selected;

  @override
  State<GitHoverRow> createState() => _GitHoverRowState();
}

class _GitHoverRowState extends State<GitHoverRow> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final reveal = _hovered || _focused;
    final radius = widget.bordered ? BorderRadius.circular(theme.radiusItem) : BorderRadius.circular(theme.radiusSm);
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onFocusChange: (value) => setState(() => _focused = value),
        child: Stack(
          alignment: AlignmentDirectional.centerEnd,
          children: [
            GhPressable(
              onPressed: widget.onPressed,
              borderRadius: radius,
              builder: (context, states) => GhAnimatedBox(
                color: widget.selected
                    ? theme.accent.withValues(alpha: 0.14)
                    : reveal || states.highlighted
                    ? theme.raised.withValues(alpha: 0.6)
                    : (widget.bordered ? theme.base.withValues(alpha: 0.4) : theme.raised.withValues(alpha: 0)),
                borderRadius: radius,
                border: widget.bordered ? Border.all(color: theme.line.withValues(alpha: 0.6)) : null,
                padding: EdgeInsets.symmetric(horizontal: theme.space(2.5), vertical: theme.space(1.5)),
                child: widget.child,
              ),
            ),
            PositionedDirectional(
              end: theme.space(1.5),
              child: IgnorePointer(
                ignoring: !reveal,
                child: AnimatedOpacity(
                  opacity: reveal ? 1 : 0,
                  duration: GhMotion.of(context).css(GhDurations.color),
                  alwaysIncludeSemantics: true,
                  child: Container(
                    padding: EdgeInsets.all(theme.space(0.5)),
                    decoration: BoxDecoration(
                      color: theme.base.withValues(alpha: 0.8),
                      borderRadius: BorderRadius.circular(theme.radiusMd),
                    ),
                    child: Row(mainAxisSize: MainAxisSize.min, spacing: theme.space(0.5), children: widget.actions),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
