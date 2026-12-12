import 'package:material_ui/material_ui.dart';

import '../../design/design.dart';
import '../../motion/reveal.dart';
import '../core/bidi.dart';

class GhViewHeader extends StatelessWidget {
  const GhViewHeader({
    super.key,
    required this.title,
    this.badge,
    this.leadingAction,
    this.metric,
    this.actions = const [],
    this.child,
    this.connected = false,
  });

  final String title;
  final Widget? badge;
  final Widget? leadingAction;
  final List<Widget>? metric;
  final List<Widget> actions;
  final Widget? child;
  final bool connected;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final metric = this.metric;
    // Upper case and tracking only suit Latin script: joined scripts such as Arabic break apart with letter spacing,
    // and Turkish-style case mapping is wrong without the locale.
    final latin = ghHasLetterCase(title);
    return GhReveal(
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: theme.space(6), vertical: theme.space(4)),
        decoration: BoxDecoration(
          color: theme.raised,
          borderRadius: connected ? BorderRadius.zero : BorderRadius.circular(theme.radiusCard),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          spacing: theme.space(2),
          children: [
            Row(
              spacing: theme.space(3),
              children: [
                Expanded(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: theme.space(2),
                    children: [
                      Flexible(
                        child: GhReveal(
                          kind: GhRevealKind.heading,
                          child: ghPlaintext(
                            title,
                            FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: AlignmentDirectional.centerStart,
                              child: Text(
                                latin ? title.toUpperCase() : title,
                                maxLines: 1,
                                style: theme.text(
                                  size: GhTextSize.x4l,
                                  weight: GhWeight.bold,
                                  color: theme.ink,
                                  letterSpacingEm: latin ? 0.025 : 0,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      ?badge,
                      ?leadingAction,
                    ],
                  ),
                ),
                if (metric != null)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    spacing: theme.space(1),
                    children: metric,
                  ),
                if (actions.isNotEmpty) Row(mainAxisSize: MainAxisSize.min, spacing: theme.space(2), children: actions),
              ],
            ),
            ?child,
          ],
        ),
      ),
    );
  }
}
