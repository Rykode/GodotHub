import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../design/design.dart';
import '../../logic/git_features.dart';
import '../../logic/settings_copy.dart';
import '../../state/settings.dart';
import '../../ui/controls/text_input.dart';
import '../../ui/controls/toggle.dart';
import '../../ui/core/interaction.dart';
import '../../ui/core/tooltip.dart';
import '../settings_parts.dart';
import 'git_accounts_section.dart';
import 'look_parts.dart';
import 'settings_option_controls.dart';

/// Order follows the sidebar: sidebar behaviour, safety, commits, then Godot files. `hygieneChecks` has no switch here: the
/// repository hygiene feature does not exist yet, so its setting is kept only for compatibility.
const _switches = <(GitFeature, String)>[
  (GitFeature.autoFetch, 'git_feat_auto_fetch'),
  (GitFeature.prStatus, 'git_feat_pr_status'),
  (GitFeature.worktreeBranches, 'git_feat_worktree_branches'),
  (GitFeature.undo, 'git_feat_undo'),
  (GitFeature.safeDiscard, 'git_feat_safe_discard'),
  (GitFeature.versionSnapshot, 'git_feat_version_snapshot'),
  (GitFeature.splitSuggestions, 'git_feat_split_suggestions'),
  (GitFeature.playtimeLinks, 'git_feat_playtime_links'),
  (GitFeature.precommitCheck, 'git_feat_precommit_check'),
  (GitFeature.sceneDiff, 'git_feat_scene_diff'),
  (GitFeature.sceneMerge, 'git_feat_scene_merge'),
  (GitFeature.assetPreview, 'git_feat_asset_preview'),
];

/// Switches whose name does not explain itself get an info icon; the tooltip text is the key plus `_info`. Undo is plain enough to skip.
const _withInfo = {
  GitFeature.autoFetch,
  GitFeature.prStatus,
  GitFeature.worktreeBranches,
  GitFeature.safeDiscard,
  GitFeature.versionSnapshot,
  GitFeature.splitSuggestions,
  GitFeature.playtimeLinks,
  GitFeature.precommitCheck,
  GitFeature.sceneDiff,
  GitFeature.sceneMerge,
  GitFeature.assetPreview,
};

class _InfoTitle extends StatelessWidget {
  const _InfoTitle({required this.title, required this.info});

  final String title;
  final String info;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: theme.space(2),
      children: [
        Flexible(
          child: Text(
            title,
            style: theme.text(size: GhTextSize.sm, weight: GhWeight.medium, color: theme.ink),
          ),
        ),
        // focusable so keyboard users reach the tooltip, which opens on focus
        GhTooltip(
          message: info,
          child: GhPressable(
            onPressed: () {},
            semanticLabel: info,
            borderRadius: BorderRadius.circular(999),
            builder: (context, states) => Padding(
              padding: EdgeInsets.all(theme.space(0.5)),
              child: GhIcon(GhIcons.info, size: theme.space(3.5), color: states.active ? theme.ink : theme.mutedText(0.7)),
            ),
          ),
        ),
      ],
    );
  }
}

class GitSettings extends ConsumerWidget {
  const GitSettings({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = GhTheme.of(context);
    final settings = ref.watch(settingsProvider).value ?? defaultSettings;
    Widget toggle(GitFeature feature, String key) => SettingsSubsection(
      id: 'git-${feature.name}',
      inline: true,
      title: lts(key),
      titleWidget: _withInfo.contains(feature) ? _InfoTitle(title: lts(key), info: lts('${key}_info')) : null,
      searchText: _withInfo.contains(feature) ? '${lts(key)} ${lts('${key}_info')}' : lts(key),
      child: GhToggle(
        checked: gitFeatureOn(settings, feature),
        label: lts(key),
        onChanged: (value) => saveSettings(ref, (s) => gitFeatureSet(s, feature, value)).ignore(),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: theme.space(3),
      children: [
        const GitAccountsSection(),
        for (final (feature, key) in _switches) ...[
          toggle(feature, key),
          if (feature == GitFeature.precommitCheck) _PrecommitCommand(enabled: settings.gitPrecommitCheck),
        ],
      ],
    );
  }
}

class _PrecommitCommand extends ConsumerStatefulWidget {
  const _PrecommitCommand({required this.enabled});

  final bool enabled;

  @override
  ConsumerState<_PrecommitCommand> createState() => _PrecommitCommandState();
}

class _PrecommitCommandState extends ConsumerState<_PrecommitCommand> {
  final _controller = TextEditingController();
  String? _synced;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _commit() {
    final value = _controller.text.trim();
    if (value != _controller.text) _controller.text = value;
    if (value == (ref.read(settingsProvider).value?.gitPrecommitCommand ?? value)) return;
    _synced = value;
    saveSettings(ref, (s) => copySettings(s, gitPrecommitCommand: value)).ignore();
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final settings = ref.watch(settingsProvider).value;
    if (settings != null && settings.gitPrecommitCommand != _synced) {
      // follow changes from outside (import, reset) unless the user has unsaved text
      if (_synced == null || _controller.text.trim() == _synced) _controller.text = settings.gitPrecommitCommand;
      _synced = settings.gitPrecommitCommand;
    }
    return SettingsSubsection(
      id: 'git-precommit-command',
      title: lts('git_precommit_command_label'),
      searchText: '${lts('git_precommit_command_label')} ${lts('git_precommit_hint')}',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: theme.space(2),
        children: [
          Text(
            lts('git_precommit_hint'),
            style: theme.text(size: GhTextSize.xs, color: theme.mutedText()),
          ),
          GhTextInput(
            key: const ValueKey('git-precommit-command'),
            controller: _controller,
            enabled: widget.enabled,
            placeholder: lts('git_precommit_command_placeholder'),
            semanticLabel: lts('git_precommit_command_label'),
            mono: true,
            size: GhTextSize.xs,
            onSubmitted: (_) => _commit(),
            onBlur: _commit,
            background: theme.overlay,
            borderColor: theme.outline.withValues(alpha: 0.5),
            focusBorderColor: theme.accentDim,
            borderRadius: BorderRadius.circular(theme.radiusBtn),
            padding: EdgeInsets.symmetric(horizontal: theme.space(3.5), vertical: theme.space(2.5)),
          ),
        ],
      ),
    );
  }
}
