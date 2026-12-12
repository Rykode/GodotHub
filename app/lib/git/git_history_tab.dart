import 'package:material_ui/material_ui.dart';

import '../design/design.dart';
import '../src/rust/api/types.dart';
import '../ui/controls/text_input.dart';
import '../ui/core/i18n.dart';
import '../ui/reusables/state_panel.dart';
import '../ui/shell/smooth_scroll.dart';
import 'commit_graph.dart';
import 'commit_playtime.dart';
import 'git_controller.dart';
import 'git_history_actions.dart';

/// The History tab: a search field, then the commit graph in one scrolling list.
class GitHistoryTab extends StatefulWidget {
  const GitHistoryTab({super.key, required this.controller, required this.onOpenCommit, this.historyReachable = true});

  final GitRepoController controller;
  final ValueChanged<String> onOpenCommit;

  /// Whether the History of actions sheet lists saved snapshots (it does when Safe discard is on). A hard reset's
  /// confirm points at the sheet only then; otherwise it says the Restore button appears right after.
  final bool historyReachable;

  @override
  State<GitHistoryTab> createState() => _GitHistoryTabState();
}

class _GitHistoryTabState extends State<GitHistoryTab> {
  final TextEditingController _query = TextEditingController();
  List<GitLogEntry>? _source;
  String? _cachedQuery;
  List<GitLogEntry> _filtered = const [];
  late String _path = widget.controller.path;
  CommitPlaytimeResolver? _playtime;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onController);
    _query.addListener(_changed);
  }

  @override
  void didUpdateWidget(GitHistoryTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onController);
      widget.controller.addListener(_onController);
      _clearOnSwitch();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onController);
    _query.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _onController() {
    _clearOnSwitch();
    _changed();
  }

  /// A project switch clears the search; deferred so it never notifies while the tree is building.
  void _clearOnSwitch() {
    if (_path == widget.controller.path) return;
    _path = widget.controller.path;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _query.text.isNotEmpty) _query.clear();
    });
  }

  List<GitLogEntry> _visible() {
    final commits = widget.controller.commits;
    final query = _query.text.trim().toLowerCase();
    if (identical(commits, _source) && query == _cachedQuery) return _filtered;
    _source = commits;
    _cachedQuery = query;
    if (query.isEmpty) return _filtered = commits;
    return _filtered = [
      for (final c in commits)
        if (c.message.toLowerCase().contains(query) || c.author.toLowerCase().contains(query) || c.hash.toLowerCase().startsWith(query)) c,
    ];
  }

  Widget _panel(GhTheme theme, Widget panel) => GhScrollView(padding: EdgeInsets.all(theme.space(3)), child: panel);

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final git = widget.controller;
    final commits = _visible();
    // One resolver per project: a refreshed log hands over a new list on every fetch, and starting over would blank the chips.
    final playtime = _playtime = CommitPlaytimeResolver.keep(_playtime, git.path);
    if (git.commits.isEmpty) {
      if (git.commitsLoading) return _panel(theme, GhStatePanel.loading(title: ghTr('loading'), compact: true));
      if (git.commitsError) {
        return _panel(theme, GhStatePanel.error(title: ghTr('app_error_title'), compact: true, onRetry: git.retryCommits));
      }
      return _panel(theme, GhStatePanel.empty(title: ghTr('git:no_commits_found'), icon: GhIcons.history, compact: true));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsetsDirectional.fromSTEB(theme.space(3), theme.space(2.5), theme.space(3), theme.space(1)),
          child: GhTextInput(
            key: const ValueKey('git-history-search'),
            controller: _query,
            size: GhTextSize.x2s,
            placeholder: ghTr('search'),
            semanticLabel: ghTr('search'),
            background: theme.base.withValues(alpha: 0.5),
            borderColor: theme.outline.withValues(alpha: 0.5),
            focusBorderColor: theme.accentDim,
            borderRadius: BorderRadius.circular(theme.radiusItem),
            padding: EdgeInsets.symmetric(horizontal: theme.space(2.5), vertical: theme.space(1.5)),
          ),
        ),
        Expanded(
          child: commits.isEmpty
              ? _panel(theme, GhStatePanel.empty(title: ghTr('git:no_commits_found'), icon: GhIcons.search, compact: true))
              : GhScrollView(
                  padding: EdgeInsetsDirectional.fromSTEB(theme.space(2), theme.space(1), theme.space(2), theme.space(2)),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      CommitGraph(
                        commits: commits,
                        refs: git.refsByHash,
                        remoteUrl: git.remotes.firstOrNull?.webUrl,
                        onOpenDetails: widget.onOpenCommit,
                        trailing: (commit) => CommitPlaytimeChip(resolver: playtime, hash: commit.hash),
                        menuItems: (commit) => gitCommitMenuItems(context, git, commit, historyReachable: widget.historyReachable),
                      ),
                      if (git.commits.length >= gitHistoryLimit && _query.text.trim().isEmpty)
                        Padding(
                          key: const ValueKey('git-history-cap'),
                          padding: EdgeInsets.symmetric(horizontal: theme.space(3), vertical: theme.space(2.5)),
                          child: Text(
                            ghTr('git:history_capped', args: {'count': gitHistoryLimit}),
                            textAlign: TextAlign.center,
                            style: theme.text(size: GhTextSize.x3s, color: theme.mutedText(0.6)),
                          ),
                        ),
                    ],
                  ),
                ),
        ),
      ],
    );
  }
}
