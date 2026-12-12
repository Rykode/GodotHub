import 'package:material_ui/material_ui.dart';

import '../api/opener.dart';
import '../design/design.dart';
import '../src/rust/api/types.dart';
import '../ui/core/interaction.dart';
import '../ui/core/tooltip.dart';
import '../ui/feedback/toast.dart';
import 'git_actions.dart';
import 'git_controller.dart';

/// The pull request and CI state of one branch: a pill with `#number` coloured by state, and a pill with the check
/// state and counts. Each opens its page in the browser. Shows nothing when neither is known.
class GitPrStatusChip extends StatelessWidget {
  const GitPrStatusChip({super.key, required this.status});

  final BranchCiStatus? status;

  static void _open(String url) =>
      OpenerApi.openUrl(url).catchError((Object error) => ghToasts.pushToast(GhToastType.error, gitShortError(error)));

  @override
  Widget build(BuildContext context) {
    final status = this.status;
    if (status == null || status.isEmpty) return const SizedBox.shrink();
    final theme = GhTheme.of(context);
    final pr = status.pr;
    final checks = status.checks;
    return Wrap(
      spacing: theme.space(1),
      runSpacing: theme.space(1),
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [if (pr != null) _prPill(theme, pr), if (checks != null && checks.state != CheckState.none) _checksPill(theme, checks)],
    );
  }

  Widget _prPill(GhTheme theme, PrInfo pr) {
    final (color, stateLabel) = switch (pr.state) {
      PrState.open => (theme.mintText, gitTr('pr_state_open')),
      PrState.draft => (theme.mutedText(), gitTr('pr_state_draft')),
      PrState.merged => (ghReadable(theme.accentBright, theme.base, toward: theme.ink), gitTr('pr_state_merged')),
      PrState.closed => (theme.dangerText, gitTr('pr_state_closed')),
    };
    final review = switch (pr.review) {
      PrReview.approved => gitTr('pr_review_approved'),
      PrReview.changesRequested => gitTr('pr_review_changes'),
      PrReview.pending => gitTr('pr_review_pending'),
      PrReview.none => null,
    };
    final tooltip = review == null
        ? gitTr('pr_tooltip', args: {'number': pr.number, 'state': stateLabel, 'title': pr.title})
        : gitTr('pr_tooltip_reviewed', args: {'number': pr.number, 'state': stateLabel, 'review': review, 'title': pr.title});
    return _Pill(
      key: const ValueKey('git-pr-chip'),
      icon: GhIcons.gitBranch,
      label: '#${pr.number}',
      color: color,
      tooltip: tooltip,
      onPressed: pr.url.isEmpty ? null : () => _open(pr.url),
      badge: switch (pr.review) {
        PrReview.approved => theme.mintText,
        PrReview.changesRequested => theme.dangerText,
        _ => null,
      },
    );
  }

  Widget _checksPill(GhTheme theme, ChecksSummary checks) {
    final total = checks.passed + checks.failed + checks.pending;
    final (color, icon, label, tooltip) = switch (checks.state) {
      CheckState.success => (
        theme.mintText,
        GhIcons.circleCheck,
        '${checks.passed}/$total',
        gitTr('checks_success', args: {'passed': checks.passed, 'total': total}),
      ),
      CheckState.failure => (
        theme.dangerText,
        GhIcons.circleX,
        '${checks.failed}/$total',
        gitTr('checks_failure', args: {'failed': checks.failed, 'total': total}),
      ),
      _ => (
        theme.amberText,
        GhIcons.clock,
        '${checks.pending}/$total',
        gitTr('checks_pending', args: {'pending': checks.pending, 'total': total}),
      ),
    };
    return _Pill(
      key: const ValueKey('git-checks-chip'),
      icon: icon,
      label: label,
      color: color,
      tooltip: tooltip,
      onPressed: checks.url.isEmpty ? null : () => _open(checks.url),
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill({super.key, required this.icon, required this.label, required this.color, required this.tooltip, this.onPressed, this.badge});

  final FaIconData icon;
  final String label;
  final Color color;
  final String tooltip;
  final VoidCallback? onPressed;

  /// A review verdict shown as a dot on the pill, or null for no verdict.
  final Color? badge;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return GhTooltip(
      message: tooltip,
      child: GhPressable(
        onPressed: onPressed,
        semanticLabel: tooltip,
        disabledOpacity: 1,
        disabledCursor: SystemMouseCursors.basic,
        borderRadius: BorderRadius.circular(theme.radiusSm),
        builder: (context, states) => GhAnimatedBox(
          padding: EdgeInsetsDirectional.symmetric(horizontal: theme.space(1.25), vertical: theme.space(0.5)),
          color: states.highlighted ? color.withValues(alpha: 0.2) : color.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(theme.radiusSm),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: theme.space(0.75),
            children: [
              GhIcon(icon, size: theme.space(2.5), color: color),
              Text(
                label,
                maxLines: 1,
                style: theme.text(size: GhTextSize.x3s, weight: GhWeight.medium, color: color),
              ),
              if (badge != null)
                Container(
                  width: theme.space(1.25),
                  height: theme.space(1.25),
                  decoration: BoxDecoration(color: badge, shape: BoxShape.circle),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
