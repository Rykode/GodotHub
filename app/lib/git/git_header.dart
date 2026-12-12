import 'package:material_ui/material_ui.dart';

import '../design/design.dart';
import '../src/rust/api/types.dart';
import '../ui/controls/checkbox.dart';
import '../ui/core/button.dart';
import '../ui/core/i18n.dart';
import '../ui/core/interaction.dart';
import '../ui/core/tooltip.dart';
import '../ui/core/ui_settings.dart' show GhSide;
import '../ui/overlays/dropdown.dart';
import '../ui/overlays/menu.dart';
import 'git_actions.dart';
import 'git_controller.dart';
import 'git_pr_status.dart';
import 'git_sync.dart';

class GitSidebarHeader extends StatelessWidget {
  const GitSidebarHeader({
    super.key,
    required this.title,
    required this.expanded,
    required this.canExpand,
    required this.onToggleExpand,
    required this.onClose,
    required this.moreItems,
  });

  final String title;
  final bool expanded;
  final bool canExpand;
  final VoidCallback onToggleExpand;
  final VoidCallback onClose;
  final List<GhMenuItem> moreItems;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final expandLabel = ghTr(expanded ? 'collapse_sidebar' : 'expand_sidebar');
    return Container(
      height: theme.space(12),
      padding: EdgeInsets.symmetric(horizontal: theme.space(3)),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: theme.line)),
      ),
      child: Row(
        spacing: theme.space(1),
        children: [
          Expanded(
            child: Padding(
              padding: EdgeInsetsDirectional.only(start: theme.space(1)),
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.text(size: GhTextSize.sm, weight: GhWeight.medium, color: theme.ink.withValues(alpha: 0.5)),
              ),
            ),
          ),
          if (canExpand)
            GhIconButton(
              key: const ValueKey('git-expand-toggle'),
              icon: expanded ? GhIcons.windowRestore : GhIcons.windowMaximize,
              tooltip: expandLabel,
              onPressed: onToggleExpand,
              padding: 2,
            ),
          GhDropdown(
            items: moreItems,
            trigger: (context, open, toggle) => GhIconButton(
              key: const ValueKey('git-more-menu'),
              icon: GhIcons.more,
              tooltip: ghTr('project_more_aria'),
              onPressed: toggle,
              padding: 2,
            ),
          ),
          GhIconButton(icon: GhIcons.x, tooltip: ghTr('close_sidebar'), onPressed: onClose, padding: 2),
        ],
      ),
    );
  }
}

class GitStatusBlock extends StatelessWidget {
  const GitStatusBlock({
    super.key,
    required this.controller,
    required this.onSync,
    required this.onForcePush,
    required this.onAutoFetchChanged,
    required this.autoFetch,
    required this.branchButton,
  });

  final GitRepoController controller;

  /// Runs a sync action: the one [syncActionFor] picked for the primary button, or Pull, Push or Fetch from the menu.
  final ValueChanged<GitSyncAction> onSync;
  final VoidCallback onForcePush;
  final ValueChanged<bool> onAutoFetchChanged;
  final bool autoFetch;
  final Widget branchButton;

  static String? _busyLabel(String? busy) {
    if (busy == null) return null;
    if (busy == 'push' || busy == 'publish' || busy.startsWith('publish:')) return gitTr('pushing');
    return switch (busy) {
      'pull' => gitTr('pulling'),
      'fetch' => gitTr('fetching'),
      'sync' => ghTr('syncing'),
      _ => null,
    };
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final theme = GhTheme.of(context);
      final ahead = controller.aheadBehind?.ahead.toInt() ?? 0;
      final behind = controller.aheadBehind?.behind.toInt() ?? 0;
      final hasRemote = !controller.remotesLoading && controller.remotes.isNotEmpty;
      final canSync = hasRemote && !controller.detached;
      final unpublished = controller.unpublished;
      final busy = controller.busy != null;
      final action = syncActionFor(hasRemote: canSync, branchPublished: !unpublished, ahead: ahead, behind: behind);
      final (label, icon) = switch (action) {
        GitSyncAction.publish => (gitTr('publish_branch'), GhIcons.arrowUp),
        GitSyncAction.push => (gitTr('push'), GhIcons.arrowUp),
        GitSyncAction.pull => (gitTr('pull'), GhIcons.cloudArrowDown),
        GitSyncAction.sync => (gitTr('sync'), GhIcons.refresh),
        GitSyncAction.fetch => (gitTr('fetch'), GhIcons.download),
        GitSyncAction.none => (gitTr('sync'), GhIcons.refresh),
      };
      final running = _busyLabel(controller.busy);
      final remote = controller.remotes.where((r) => r.name == 'origin').firstOrNull ?? controller.remotes.firstOrNull;
      final remoteOff = busy || !canSync;
      final items = [
        GhMenuItem(
          id: 'pull',
          label: gitTr('pull'),
          icon: GhIcons.cloudArrowDown,
          disabled: remoteOff,
          onSelected: () => onSync(GitSyncAction.pull),
        ),
        GhMenuItem(
          id: 'push',
          label: unpublished ? gitTr('publish_branch') : gitTr('push'),
          icon: GhIcons.arrowUp,
          disabled: remoteOff,
          onSelected: () => onSync(GitSyncAction.push),
        ),
        GhMenuItem(
          id: 'fetch',
          label: gitTr('fetch'),
          icon: GhIcons.download,
          disabled: remoteOff,
          dividerAfter: true,
          onSelected: () => onSync(GitSyncAction.fetch),
        ),
        GhMenuItem(
          id: 'force-push',
          label: gitTr('force_push'),
          icon: GhIcons.alertTriangle,
          danger: true,
          disabled: remoteOff || unpublished,
          onSelected: onForcePush,
        ),
      ];
      return LayoutBuilder(
        builder: (context, constraints) => _layout(
          context,
          theme,
          constraints.maxWidth,
          syncControl: _SyncControl(
            label: running ?? label,
            icon: icon,
            onPressed: busy || action == GitSyncAction.none ? null : () => onSync(action),
            items: items,
            ahead: canSync && !unpublished ? ahead : 0,
            behind: canSync && !unpublished ? behind : 0,
            menuEnabled: !remoteOff,
            publish: action == GitSyncAction.publish,
            disabledHint: controller.remotesLoading || canSync
                ? null
                : (controller.remotes.isEmpty ? gitTr('sync_no_remote') : gitTr('sync_detached')),
          ),
          remote: remote,
          ciStatus: controller.currentPrStatus,
          hasRemote: hasRemote,
        ),
      );
    },
  );

  /// The branch button takes what the Sync control leaves. When Sync with its counts needs more than its share of
  /// the row (narrow sidebar, large text), it moves to its own full-width line instead of squeezing its label.
  /// The auto-fetch toggle keeps its natural width up to a share of the row.
  Widget _layout(
    BuildContext context,
    GhTheme theme,
    double width, {
    required _SyncControl syncControl,
    required GitRemoteInfo? remote,
    required bool hasRemote,
    BranchCiStatus? ciStatus,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: theme.space(2),
    children: [
      if (syncControl.naturalWidth(context) <= width * 0.58)
        Row(
          spacing: theme.space(1.5),
          children: [
            Expanded(child: branchButton),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: width * 0.58),
              child: syncControl,
            ),
          ],
        )
      else ...[
        branchButton,
        syncControl.copyExpanded(),
      ],
      if (ciStatus != null && !ciStatus.isEmpty)
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: GitPrStatusChip(status: ciStatus),
        ),
      Row(
        spacing: theme.space(2),
        children: [
          Expanded(
            child: Text(
              remote == null ? '' : (remote.repoName.isNotEmpty ? remote.repoName : remote.name),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.text(size: GhTextSize.x3s, mono: true, color: theme.mutedText(0.6)),
            ),
          ),
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: width * 0.45),
            child: GhTooltip(
              message: gitTr('auto_fetch_hint'),
              child: GhCheckbox(
                key: const ValueKey('git-auto-fetch'),
                checked: autoFetch,
                label: gitTr('auto_fetch_label'),
                disabled: !hasRemote,
                onChanged: onAutoFetchChanged,
                child: Text(
                  gitTr('auto_fetch_label'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.text(size: GhTextSize.x3s, color: hasRemote ? theme.mutedText(0.8) : theme.mutedText(0.5)),
                ),
              ),
            ),
          ),
        ],
      ),
    ],
  );
}

/// The Sync button and its menu trigger, styled like the project card's Open control: an accent segment, then a
/// separate square button.
class _SyncControl extends StatelessWidget {
  const _SyncControl({
    required this.label,
    required this.icon,
    required this.onPressed,
    required this.items,
    required this.ahead,
    required this.behind,
    required this.menuEnabled,
    this.publish = false,
    this.expand = false,
    this.disabledHint,
  });

  /// Why Sync is off, shown as its tooltip.
  final String? disabledHint;

  /// Fills its line, for the narrow layout where Sync gets a line of its own.
  final bool expand;

  _SyncControl copyExpanded() => _SyncControl(
    label: label,
    icon: icon,
    onPressed: onPressed,
    items: items,
    ahead: ahead,
    behind: behind,
    menuEnabled: menuEnabled,
    publish: publish,
    expand: true,
    disabledHint: disabledHint,
  );

  static TextStyle _labelStyle(GhTheme theme, Color color) =>
      theme.text(size: GhTextSize.xs, weight: GhWeight.semibold, color: color).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);

  /// Fill, border and text colour for a tinted (not publish, not disabled) Sync button.
  (Color, Color, Color) _tone(GhTheme theme, bool hover) {
    final (Color color, Color text) = switch ((ahead > 0, behind > 0)) {
      (true, true) => (theme.danger, theme.dangerText),
      (true, false) => (
        theme.accent,
        ghReadable(theme.accentBright, Color.alphaBlend(theme.accent.withValues(alpha: 0.16), theme.base), toward: theme.ink),
      ),
      (false, true) => (theme.mint, theme.mintText),
      _ => (Colors.transparent, theme.ink),
    };
    if (color == Colors.transparent) {
      return (hover ? theme.overlay : theme.raised, theme.outline.withValues(alpha: 0.5), theme.ink);
    }
    return (color.withValues(alpha: hover ? 0.24 : 0.16), color.withValues(alpha: 0.55), text);
  }

  static double _glyph(BuildContext context, TextStyle style) => MediaQuery.textScalerOf(context).scale(style.fontSize ?? 12) * 0.85;

  List<(bool, int)> get _counts => [if (behind > 0) (false, behind), if (ahead > 0) (true, ahead)];

  /// The width this control needs to show its label and counts in full.
  double naturalWidth(BuildContext context) {
    final theme = GhTheme.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final style = _labelStyle(theme, theme.onAccent);
    double measure(String text) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      final width = painter.width;
      painter.dispose();
      return width;
    }

    var content = measure(label);
    if (_counts.isEmpty) {
      content += theme.space(3.5) + theme.space(1.5);
    } else {
      content += theme.space(1.5) + theme.space(1) * (_counts.length - 1);
      for (final (_, count) in _counts) {
        content += _glyph(context, style) + theme.space(1) + measure('$count');
      }
    }
    return content + theme.space(2.5) * 2 + 2 + theme.space(1) + theme.space(9) + 1;
  }

  /// Publishing an unpublished branch: the one state that is a solid accent button.
  final bool publish;

  final String label;
  final int ahead;
  final int behind;

  /// The menu trigger is off with no remote or while an operation runs, like the items in it.
  final bool menuEnabled;
  final FaIconData icon;
  final VoidCallback? onPressed;
  final List<GhMenuItem> items;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final direction = Directionality.of(context);
    final height = theme.space(9);
    final shadow = GhShadows.md(Colors.black.withValues(alpha: 0.1));
    final disabled = onPressed == null;
    final counts = [if (behind > 0) gitTr('commits_to_pull', count: behind), if (ahead > 0) gitTr('commits_to_push', count: ahead)];
    final mainRadius = BorderRadiusDirectional.horizontal(
      start: Radius.circular(theme.radiusDropdown),
      end: Radius.circular(theme.radiusSm),
    ).resolve(direction);
    final menuRadius = BorderRadiusDirectional.horizontal(
      start: Radius.circular(theme.radiusSm),
      end: Radius.circular(theme.radiusDropdown),
    ).resolve(direction);
    return Row(
      mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
      spacing: theme.space(1),
      children: [
        Flexible(
          fit: expand ? FlexFit.tight : FlexFit.loose,
          child: GhPressable(
            key: const ValueKey('git-sync-button'),
            onPressed: onPressed,
            disabledOpacity: null,
            disabledCursor: SystemMouseCursors.forbidden,
            borderRadius: mainRadius,
            semanticLabel: [label, ...counts].join(', '),
            tooltip: counts.isEmpty ? (disabled ? disabledHint : null) : counts.join(', '),
            excludeChildSemantics: true,
            rippleColor: theme.onAccent,
            builder: (context, states) {
              final hover = states.highlighted;
              // Publish is solid accent. Ahead, behind and diverged are tinted like the project card's branch chip
              // (blue, green, red). Up to date is neutral.
              final (Color fill, Color edge, Color ink) = disabled
                  ? (theme.raised, theme.outline.withValues(alpha: 0.5), theme.mutedText(0.4))
                  : publish
                  ? (hover ? theme.accentHover : theme.accent, theme.outline.withValues(alpha: 0.5), theme.onAccent)
                  : _tone(theme, hover);
              final foreground = ink;
              final style = _labelStyle(theme, foreground);
              final glyph = _glyph(context, style);
              return GhAnimatedBox(
                height: height,
                padding: EdgeInsets.symmetric(horizontal: theme.space(2.5)),
                alignment: Alignment.center,
                color: fill,
                borderRadius: mainRadius,
                border: Border.all(color: edge),
                boxShadow: shadow,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: theme.space(1.5),
                  children: [
                    if (counts.isEmpty) GhIcon(icon, size: theme.space(3.5), color: foreground),
                    Flexible(
                      child: Text(
                        label,
                        key: const ValueKey('git-sync-label'),
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: style,
                      ),
                    ),
                    if (counts.isNotEmpty)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: theme.space(1),
                        children: [
                          for (final (up, count) in _counts)
                            Row(
                              key: ValueKey(up ? 'git-sync-ahead' : 'git-sync-behind'),
                              mainAxisSize: MainAxisSize.min,
                              spacing: theme.space(1),
                              children: [
                                RotatedBox(
                                  quarterTurns: up ? 0 : 2,
                                  child: GhIcon(GhIcons.arrowUp, size: glyph, color: foreground),
                                ),
                                Text('$count', maxLines: 1, softWrap: false, style: style),
                              ],
                            ),
                        ],
                      ),
                  ],
                ),
              );
            },
          ),
        ),
        GhDropdown(
          items: items,
          compact: true,
          trigger: (context, open, toggle) => GhTooltip(
            message: ghTr('project_more_aria'),
            side: GhSide.top,
            child: GhPressable(
              key: const ValueKey('git-sync-menu'),
              onPressed: menuEnabled ? toggle : null,
              disabledOpacity: 0.5,
              disabledCursor: SystemMouseCursors.forbidden,
              expanded: open,
              semanticLabel: ghTr('project_more_aria'),
              borderRadius: menuRadius,
              builder: (context, states) {
                final hover = states.highlighted;
                return GhAnimatedBox(
                  width: height,
                  height: height,
                  alignment: Alignment.center,
                  color: open || hover ? theme.raised : theme.overlay,
                  borderRadius: menuRadius,
                  border: Border.all(color: open ? theme.accentDim.withValues(alpha: 0.6) : theme.outline.withValues(alpha: 0.5)),
                  boxShadow: shadow,
                  child: GhIcon(GhIcons.chevronDown, size: theme.space(3.5), color: open || hover ? theme.ink : theme.muted),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}
