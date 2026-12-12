import 'package:material_ui/material_ui.dart';

import '../design/design.dart';
import '../src/rust/api/types.dart';
import '../ui/controls/text_input.dart';
import '../ui/core/button.dart';
import '../ui/core/i18n.dart';
import '../ui/core/tooltip.dart';
import '../ui/feedback/confirm_dialog.dart';
import '../ui/feedback/toast.dart';
import '../ui/reusables/card_kit.dart';
import '../ui/reusables/state_panel.dart';
import 'git_actions.dart';
import 'git_controller.dart';
import 'git_section.dart';
import 'git_worktrees.dart' show DashedAction;

/// The repository's tags, newest first, with create, delete and push. Lives in the Branches tab.
class GitTagsSection extends StatefulWidget {
  const GitTagsSection({super.key, required this.controller});

  final GitRepoController controller;

  @override
  State<GitTagsSection> createState() => _GitTagsSectionState();
}

class _GitTagsSectionState extends State<GitTagsSection> {
  final TextEditingController _name = TextEditingController();
  final TextEditingController _message = TextEditingController();
  bool _creating = false;
  late String _path;

  GitRepoController get _git => widget.controller;

  @override
  void initState() {
    super.initState();
    _path = widget.controller.path;
    _name.addListener(_changed);
    _git.addListener(_onController);
  }

  @override
  void didUpdateWidget(GitTagsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onController);
      widget.controller.addListener(_onController);
      _onController();
    }
  }

  @override
  void dispose() {
    _git.removeListener(_onController);
    _name.dispose();
    _message.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  /// A project switch must not leave a half-typed tag for the old project.
  void _onController() {
    if (_path == _git.path) return;
    _path = _git.path;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _name.clear();
      _message.clear();
      setState(() => _creating = false);
    });
  }

  void _cancel() {
    _name.clear();
    _message.clear();
    setState(() => _creating = false);
  }

  Future<void> _create() async {
    final name = _name.text.trim();
    if (name.isEmpty || _git.busy != null) return;
    final message = _message.text.trim();
    final ok = await gitAct(() => _git.createTag(name, message: message.isEmpty ? null : message), gitTr('tag_created'));
    if (ok && mounted) _cancel();
  }

  Future<void> _delete(TagInfo tag) async {
    if (_git.busy != null) return;
    // An annotated tag's message lives only in the tag object, so deleting the tag deletes it too.
    final message = tag.annotated ? tag.message.trim().split('\n').first : '';
    final ok = await showGhConfirmDialog(
      context,
      title: gitTr('delete_tag_title', args: {'tag': tag.name}),
      description: message.isEmpty ? gitTr('delete_tag_desc') : gitTr('delete_tag_desc_annotated', args: {'message': message}),
      confirmLabel: gitTr('delete_tag'),
      variant: GhConfirmVariant.danger,
    );
    if (!ok || !mounted) return;
    await gitAct(() => _git.deleteTag(tag.name), gitTr('tag_deleted'));
  }

  Future<void> _push(TagInfo tag) async {
    final remote = _git.tagRemote;
    if (_git.busy != null || remote == null) return;
    await gitAct(() => _git.pushTag(tag.name), gitTr('tag_pushed', args: {'remote': remote}));
  }

  Future<void> _deleteRemote(TagInfo tag) async {
    final remote = _git.tagRemote;
    if (_git.busy != null || remote == null) return;
    final ok = await showGhConfirmDialog(
      context,
      title: gitTr('delete_remote_tag_title', args: {'tag': tag.name, 'remote': remote}),
      description: gitTr('delete_remote_tag_desc'),
      confirmLabel: gitTr('delete_remote_tag'),
      variant: GhConfirmVariant.danger,
    );
    if (!ok || !mounted) return;
    await gitAct(() => _git.deleteRemoteTag(tag.name), gitTr('tag_remote_deleted', args: {'remote': remote}));
  }

  InputBox _field(GhTheme theme, TextEditingController controller, String placeholder, {bool autofocus = false, bool submit = true}) {
    return InputBox(controller: controller, placeholder: placeholder, autofocus: autofocus, onSubmitted: submit ? (_) => _create() : null);
  }

  Widget _form(GhTheme theme) {
    final canCreate = _name.text.trim().isNotEmpty && _git.busy == null;
    return Container(
      padding: EdgeInsets.all(theme.space(2)),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(theme.radiusItem),
        border: Border.all(color: theme.outline.withValues(alpha: 0.6)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: theme.space(1.5),
        children: [
          _field(theme, _name, gitTr('tag_name_placeholder'), autofocus: true),
          _field(theme, _message, gitTr('tag_message_placeholder'), submit: false),
          Row(
            spacing: theme.space(1.5),
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              GhButton(onPressed: _cancel, label: ghTr('cancel'), size: GhTextSize.x3s, paddingX: 2, paddingY: 1),
              GhButton(
                key: const ValueKey('git-tag-create'),
                onPressed: canCreate ? _create : null,
                label: gitTr('create_tag'),
                variant: GhButtonVariant.primary,
                size: GhTextSize.x3s,
                paddingX: 2.5,
                paddingY: 1,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _row(GhTheme theme, TagInfo tag) {
    final idle = _git.busy == null;
    final hasRemote = _git.tagRemote != null;
    final shortHash = tag.target.length > 7 ? tag.target.substring(0, 7) : tag.target;
    final detail = tag.annotated && tag.message.isNotEmpty ? tag.message.split('\n').first : null;
    return GitHoverRow(
      key: ValueKey('git-tag-${tag.name}'),
      bordered: true,
      onPressed: () => ghToasts.pushToast(GhToastType.info, gitTr('tag_on_commit', args: {'hash': shortHash})),
      actions: [
        GitIconAction(
          tooltip: gitTr('push_tag'),
          icon: GhIcons.arrowUp,
          hover: theme.accent,
          spin: _git.busy == 'tag:push:${tag.name}',
          onPressed: idle && hasRemote ? () => _push(tag) : null,
        ),
        GitIconAction(
          tooltip: gitTr('delete_remote_tag'),
          icon: GhIcons.cloud,
          hover: theme.danger,
          spin: _git.busy == 'tag:delete-remote:${tag.name}',
          onPressed: idle && hasRemote ? () => _deleteRemote(tag) : null,
        ),
        GitIconAction(
          tooltip: gitTr('delete_tag'),
          icon: GhIcons.trash,
          hover: theme.danger,
          spin: _git.busy == 'tag:delete:${tag.name}',
          onPressed: idle ? () => _delete(tag) : null,
        ),
      ],
      child: Row(
        spacing: theme.space(1.5),
        children: [
          GhIcon(GhIcons.tags, size: theme.space(3), color: theme.muted.withValues(alpha: 0.4)),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                GhTooltip(
                  message: tag.name,
                  child: Text(
                    tag.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.text(size: GhTextSize.x2s, color: theme.ink),
                  ),
                ),
                Text(
                  detail ?? shortHash,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textDirection: detail == null ? TextDirection.ltr : null,
                  style: theme.text(size: GhTextSize.x4s, mono: detail == null, color: theme.mutedText(0.5)),
                ),
              ],
            ),
          ),
          if (tag.annotated) GhBadge(label: gitTr('tag_annotated'), tone: GhTone.accent),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return ListenableBuilder(
      listenable: _git,
      builder: (context, _) {
        final noCommits = !_git.commitsLoading && _git.commits.isEmpty;
        return GitSection(
          title: gitTr('tags_title'),
          count: _git.tags.length,
          storageKey: 'git-sidebar-tags',
          children: [
            if (_creating)
              _form(theme)
            else
              DashedAction(
                key: const ValueKey('git-tag-new'),
                label: gitTr('new_tag'),
                icon: GhIcon(GhIcons.plus, size: theme.space(3.5), color: theme.muted),
                onPressed: noCommits ? null : () => setState(() => _creating = true),
              ),
            if (noCommits) _hint(theme, gitTr('tag_no_commits')),
            if (_git.tags.isEmpty && _git.tagsError && !_git.tagsLoading)
              GhStatePanel.error(title: ghTr('app_error_title'), compact: true, onRetry: _git.retryRefs)
            else if (_git.tags.isEmpty && !_git.tagsLoading && !noCommits)
              _hint(theme, ghTr('common:no_tags'))
            else
              for (final tag in _git.tags) _row(theme, tag),
          ],
        );
      },
    );
  }

  Widget _hint(GhTheme theme, String text) => Padding(
    padding: EdgeInsets.symmetric(horizontal: theme.space(2.5), vertical: theme.space(1.5)),
    child: Text(
      text,
      style: theme.text(size: GhTextSize.x2s, color: theme.mutedText(0.5)),
    ),
  );
}

/// The compact text field the tag and remote forms share.
class InputBox extends StatelessWidget {
  const InputBox({
    super.key,
    required this.controller,
    required this.placeholder,
    this.autofocus = false,
    this.onSubmitted,
    this.mono = false,
    this.enabled = true,
  });

  final TextEditingController controller;
  final String placeholder;
  final bool autofocus;
  final ValueChanged<String>? onSubmitted;
  final bool mono;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return GhTextInput(
      controller: controller,
      autofocus: autofocus,
      enabled: enabled,
      mono: mono,
      size: GhTextSize.x2s,
      placeholder: placeholder,
      semanticLabel: placeholder,
      onSubmitted: onSubmitted,
      background: theme.base,
      borderColor: theme.outline.withValues(alpha: 0.5),
      focusBorderColor: theme.accentDim,
      borderRadius: BorderRadius.circular(theme.radiusItem),
      padding: EdgeInsets.symmetric(horizontal: theme.space(2), vertical: theme.space(1.5)),
    );
  }
}
