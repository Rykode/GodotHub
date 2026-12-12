import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../api/git.dart';
import '../api/opener.dart';
import '../design/design.dart';
import '../logic/commit_groups.dart';
import '../logic/format_bytes.dart';
import '../src/rust/api/types.dart';
import '../ui/controls/text_input.dart';
import '../ui/core/button.dart';
import '../ui/core/i18n.dart';
import '../ui/core/interaction.dart';
import '../ui/core/tooltip.dart';
import '../ui/core/ui_settings.dart' show GhSide;
import '../ui/feedback/toast.dart';
import '../ui/reusables/modal_kit.dart';
import 'git_actions.dart';
import 'git_controller.dart';
import 'git_precommit_panel.dart';
import 'git_precommit_runner.dart';

/// The commit composer pinned under the Changes list: the primary remote, the message and the Commit button.
class GitCommitBar extends StatefulWidget {
  const GitCommitBar({
    super.key,
    required this.controller,
    required this.message,
    required this.onCommit,
    this.onEditIdentity,
    this.onSplit,
    this.largeFileWarning = false,
    this.precommit,
  });

  final GitRepoController controller;
  final TextEditingController message;

  /// Commits [message], or offers a pull request on a protected branch.
  final VoidCallback onCommit;

  /// Opens the identity form (the author line in the bar is its entry point).
  final VoidCallback? onEditIdentity;

  /// Opens the split dialog with the suggested groups. Null when Split suggestions is off.
  final ValueChanged<List<CommitGroup>>? onSplit;

  /// Warns when a staged file is over [gitLargeFileBytes] (Git LFS would have turned it into a small pointer).
  final bool largeFileWarning;

  /// The pre-commit check: its progress and failure output show above the Commit button. Null leaves them out.
  final GitPrecommitRunner? precommit;

  @override
  State<GitCommitBar> createState() => _GitCommitBarState();
}

class _GitCommitBarState extends State<GitCommitBar> {
  late bool _hasMessage = widget.message.text.trim().isNotEmpty;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
    widget.message.addListener(_messageChanged);
    widget.precommit?.addListener(_changed);
    _checkLarge();
  }

  @override
  void didUpdateWidget(GitCommitBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.largeFileWarning != widget.largeFileWarning) {
      _largeSignature = null;
      _checkLarge();
    }
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
    }
    if (oldWidget.precommit != widget.precommit) {
      oldWidget.precommit?.removeListener(_changed);
      widget.precommit?.addListener(_changed);
    }
    if (oldWidget.message != widget.message) {
      oldWidget.message.removeListener(_messageChanged);
      widget.message.addListener(_messageChanged);
      _messageChanged();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    widget.message.removeListener(_messageChanged);
    widget.precommit?.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    _checkLarge();
    setState(() {});
  }

  List<LargeStagedFile> _large = const [];
  String? _largeSignature;
  int _largeToken = 0;

  /// Looks for files over 50 MB that the next commit would add when the set of changes changed (one query, not per notify).
  /// With files staged that is the staged set; with none staged Commit stages everything, so all the changed files count.
  void _checkLarge() {
    if (!widget.largeFileWarning) {
      _largeToken++;
      _largeSignature = null;
      if (_large.isNotEmpty) _large = const [];
      return;
    }
    final git = widget.controller;
    final staged = [
      for (final f in git.files)
        if (isStagedChange(f)) '${f.status[0]}${f.path}',
    ];
    final all = staged.isEmpty;
    final changed = all
        ? [
            for (final f in git.files)
              if (!f.status.startsWith('D') && !f.status.endsWith('D')) '${f.status}${f.path}',
          ]
        : staged;
    final signature = '${git.path}|${all ? 'all' : 'staged'}|${changed.join('|')}';
    if (signature == _largeSignature) return;
    _largeSignature = signature;
    final token = ++_largeToken;
    if (changed.isEmpty) {
      if (_large.isNotEmpty) _large = const [];
      return;
    }
    final lookup = all ? GitApi.largePending(git.path, gitLargeFileBytes) : GitApi.largeStaged(git.path, gitLargeFileBytes);
    lookup.then(
      (found) {
        if (!mounted || token != _largeToken) return;
        setState(() => _large = found);
      },
      // The warning is a courtesy: a failed check says nothing rather than blocking the commit bar.
      onError: (Object e) {
        if (!mounted || token != _largeToken) return;
        setState(() => _large = const []);
      },
    );
  }

  /// Only the empty / not empty switch changes what is drawn, so typing does not rebuild the bar per keystroke.
  void _messageChanged() {
    final has = widget.message.text.trim().isNotEmpty;
    if (has == _hasMessage) return;
    _hasMessage = has;
    _changed();
  }

  List<GitChangedFile>? _suggestedFor;
  List<CommitGroup> _suggested = const [];

  /// The suggested groups, worked out again only when the Changes list is a new one (the bar rebuilds on every notify).
  List<CommitGroup> get _groups {
    final git = widget.controller;
    if (widget.onSplit == null || git.merging || git.operation != OperationState.idle || git.conflicts.isNotEmpty || git.branchProtected) {
      return const [];
    }
    if (!identical(_suggestedFor, git.files)) {
      _suggestedFor = git.files;
      _suggested = suggestCommitGroups(git.files);
    }
    return _suggested;
  }

  bool get _checking => widget.precommit?.isBlocked(widget.controller.path) ?? false;

  /// Something to commit: changed files, or a merge that finishes with a commit of its own. An unknown list (the read failed) does not block.
  bool get _hasChanges {
    final git = widget.controller;
    return git.files.isNotEmpty || git.merging || git.changesError;
  }

  bool get _canCommit => _hasMessage && _hasChanges && widget.controller.busy == null && !_checking;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final git = widget.controller;
    final groups = _groups;
    final committing = git.busy == 'commit' || git.busy == 'commit-pr';
    final protected = git.branchProtected;
    final remote = git.remotesLoading ? null : git.remotes.firstOrNull;
    final branch = gitBusyArg(git.busy, 'switch:') ?? git.currentBranchName;
    final tooltip = protected
        ? gitTr('protected_branch_tooltip', args: {'branch': branch})
        : !_hasChanges
        ? gitTr('commit_nothing')
        : _hasMessage
        ? gitTr('commit')
        : ghTr('git_commit_placeholder');
    return Container(
      padding: EdgeInsetsDirectional.fromSTEB(theme.space(3), theme.space(2.5), theme.space(3), theme.space(3)),
      decoration: BoxDecoration(
        color: theme.raised,
        border: Border(top: BorderSide(color: theme.line)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: theme.space(2),
        children: [
          if (remote != null)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: GitRemoteLink(remote: remote),
            ),
          if (git.identity != null) _AuthorLine(identity: git.identity!, missing: git.identityMissing, onTap: widget.onEditIdentity),
          if (widget.largeFileWarning && _large.isNotEmpty) _LargeFileWarning(files: _large),
          GhTextInput(
            key: const ValueKey('git-commit-message'),
            controller: widget.message,
            maxLines: 3,
            minLines: 3,
            size: GhTextSize.xs,
            placeholder: ghTr('git_commit_placeholder'),
            semanticLabel: ghTr('git_commit_placeholder'),
            background: theme.base.withValues(alpha: 0.5),
            borderColor: theme.outline.withValues(alpha: 0.5),
            focusBorderColor: theme.accentDim,
            borderRadius: BorderRadius.circular(theme.radiusItem),
            padding: EdgeInsets.symmetric(horizontal: theme.space(2.5), vertical: theme.space(2)),
            onKeyEvent: (node, event) {
              final keyboard = HardwareKeyboard.instance;
              if (event is KeyDownEvent &&
                  event.logicalKey == LogicalKeyboardKey.enter &&
                  (keyboard.isControlPressed || keyboard.isMetaPressed)) {
                if (_canCommit) widget.onCommit();
                return KeyEventResult.handled;
              }
              return KeyEventResult.ignored;
            },
          ),
          if (widget.precommit case final runner?) GitPrecommitStatus(runner: runner),
          GhTooltip(
            key: const ValueKey('git-commit-button'),
            message: tooltip,
            side: GhSide.top,
            child: GhBusyButton(
              onPressed: _canCommit ? widget.onCommit : null,
              busy: committing,
              expand: true,
              icon: protected ? GhIcons.lock : GhIcons.check,
              label: committing ? gitTr('committing') : gitTr('commit'),
            ),
          ),
          if (groups.isNotEmpty)
            GhButton(
              key: const ValueKey('git-split-button'),
              onPressed: git.busy == null && !_checking ? () => widget.onSplit!(groups) : null,
              icon: GhIcons.gitBranch,
              label: gitTr('split_action'),
              variant: GhButtonVariant.outline,
              size: GhTextSize.xs,
              expand: true,
            ),
        ],
      ),
    );
  }
}

/// Staged files at or over this size are warned about in the commit bar.
const gitLargeFileBytes = 50 * 1024 * 1024;

/// A staged file that a Git host can reject: say so before the commit, and name the way out (Git LFS).
class _LargeFileWarning extends StatelessWidget {
  const _LargeFileWarning({required this.files});

  final List<LargeStagedFile> files;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final biggest = files.first;
    final size = formatBytes(biggest.size.toInt());
    final text = files.length == 1
        ? gitTr('asset_large_one', args: {'file': biggest.path, 'size': size})
        : gitTr('asset_large_many', args: {'count': '${files.length}', 'file': biggest.path, 'size': size});
    return Container(
      key: const ValueKey('git-large-warning'),
      padding: EdgeInsets.symmetric(horizontal: theme.space(2.5), vertical: theme.space(2)),
      decoration: BoxDecoration(
        color: theme.amberText.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(theme.radiusItem),
        border: Border.all(color: theme.amberText.withValues(alpha: 0.3)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: theme.space(2),
        children: [
          GhIcon(GhIcons.alertTriangle, size: theme.space(3.5), color: theme.amberText),
          Expanded(
            child: Text(
              text,
              style: theme.text(size: GhTextSize.x2s, color: theme.amberText),
            ),
          ),
        ],
      ),
    );
  }
}

/// Who the next commit is by, or a prompt to say so. Tapping it opens the identity form.
class _AuthorLine extends StatelessWidget {
  const _AuthorLine({required this.identity, required this.missing, required this.onTap});

  final GitIdentity identity;
  final bool missing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final label = missing ? gitTr('identity_set_prompt') : gitTr('commit_as', args: {'name': identity.name});
    return GhTooltip(
      message: missing ? label : '${identity.name} <${identity.email}>',
      child: GhPressable(
        key: const ValueKey('git-author-line'),
        onPressed: onTap,
        semanticLabel: gitTr('identity_edit'),
        borderRadius: BorderRadius.circular(theme.radiusItem),
        builder: (context, states) => GhAnimatedBox(
          color: states.highlighted ? theme.base.withValues(alpha: 0.6) : theme.base.withValues(alpha: 0),
          borderRadius: BorderRadius.circular(theme.radiusItem),
          padding: EdgeInsets.symmetric(horizontal: theme.space(1.5), vertical: theme.space(1)),
          child: Row(
            spacing: theme.space(1.5),
            children: [
              GhIcon(GhIcons.user, size: theme.space(3), color: missing ? theme.amberText : theme.mutedText(0.6)),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.text(size: GhTextSize.x2s, color: missing ? theme.amberText : theme.mutedText(0.8)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Opens a remote's web page. [showName] is off where the repository name is already on screen.
class GitRemoteLink extends StatelessWidget {
  const GitRemoteLink({super.key, required this.remote, this.showName = false});

  final GitRemoteInfo remote;
  final bool showName;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    void open() => OpenerApi.openUrl(remote.webUrl).catchError((Object e) => ghToasts.pushToast(GhToastType.error, gitShortError(e)));
    return GhTooltip(
      message: remote.webUrl,
      child: GhPressable(
        onPressed: open,
        semanticLabel: remote.repoName,
        borderRadius: BorderRadius.circular(theme.radiusItem),
        builder: (context, states) => GhAnimatedBox(
          color: states.highlighted ? theme.base.withValues(alpha: 0.6) : theme.base.withValues(alpha: 0),
          borderRadius: BorderRadius.circular(theme.radiusItem),
          padding: EdgeInsets.symmetric(horizontal: theme.space(1.5), vertical: theme.space(1)),
          child: Row(
            mainAxisSize: showName ? MainAxisSize.max : MainAxisSize.min,
            spacing: theme.space(1.5),
            children: [
              ProviderBadge(webUrl: remote.webUrl),
              if (showName)
                Expanded(
                  child: Text(
                    remote.repoName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.text(size: GhTextSize.x2s, weight: GhWeight.medium, color: theme.ink),
                  ),
                ),
              GhIcon(GhIcons.externalLink, size: theme.space(3), color: states.highlighted ? theme.ink : theme.mutedText(0.6)),
            ],
          ),
        ),
      ),
    );
  }
}

class ProviderBadge extends StatelessWidget {
  const ProviderBadge({super.key, required this.webUrl});

  final String webUrl;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final (label, color) = webUrl.contains('gitlab.com')
        ? ('GitLab', theme.amberText)
        : webUrl.contains('github.com')
        ? ('GitHub', theme.ink)
        : ('', theme.muted);
    if (label.isEmpty) return GhIcon(GhIcons.gitBranch, size: theme.space(3), color: theme.mutedText(0.6));
    return Container(
      padding: EdgeInsets.symmetric(horizontal: theme.space(1.5), vertical: theme.space(0.5)),
      decoration: BoxDecoration(
        color: color.withValues(alpha: label == 'GitHub' ? 0.1 : 0.15),
        borderRadius: BorderRadius.circular(theme.radiusMd),
      ),
      child: Text(
        label,
        style: theme.text(size: GhTextSize.x4s, weight: GhWeight.semibold, color: color),
      ),
    );
  }
}
