import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/events.dart';
import '../api/git.dart';
import '../api/git_auth.dart';
import '../api/opener.dart';
import '../logic/commit_groups.dart';
import '../logic/worktree_paths.dart';
import '../src/rust/api/types.dart';
import '../state/app_lifecycle.dart';
import '../state/app_signals.dart';
import '../state/git_status.dart' show refreshGitStatusSignal;
import '../ui/core/i18n.dart';
import 'git_worktree_branches.dart';
import 'git_worktrees.dart' show currentWorktreeOf;

const gitAutoFetchInterval = Duration(milliseconds: 180000);
const gitAutoFetchUserWait = Duration(seconds: 10);

/// How often pull request and CI status is refreshed while it is shown. The core never asks a host about one branch
/// more often either, and with nothing to show the poller slows down to [gitPrMaxInterval].
const gitPrPollInterval = Duration(seconds: 60);
const gitPrMaxInterval = Duration(minutes: 5);

/// The current branch and the first others that have an upstream are polled; a long branch list is not.
const gitPrMaxOtherBranches = 9;

/// At most this many branches are looked up at once, and a whole round that is still not done after [gitPrPollTimeout]
/// (a hung network) is given up on and tried again later, so it can never stall the poller for minutes.
const gitPrConcurrency = 3;
const gitPrPollTimeout = Duration(seconds: 40);

/// A commit, push or pull asks again after this short wait (the core still answers from its minute cache when it is
/// too early), instead of waiting out the rest of the normal pause.
const gitPrNudgeDelay = Duration(seconds: 2);

/// What is known about the pull request and checks of one branch.
class BranchCiStatus {
  const BranchCiStatus({this.pr, this.checks});

  final PrInfo? pr;
  final ChecksSummary? checks;

  bool get isEmpty => pr == null && (checks == null || checks!.state == CheckState.none);
}

/// File events come in bursts; the branch, stash and tag lists are read once after the last one.
const gitRefsDebounce = Duration(milliseconds: 300);

/// How many commits the core lists for the History tab.
const gitHistoryLimit = 100;

/// How long the Undo bar stays up after an action.
const gitUndoOfferDuration = Duration(seconds: 30);

/// An unmerged path (`UU`, `AA`, `DD`, `AU`...). It is listed once, under Changes, until it is resolved.
bool isConflictedStatus(String status) => status.contains('U') || status == 'AA' || status == 'DD';

bool isStagedChange(GitChangedFile f) => f.status.isNotEmpty && f.status[0] != ' ' && f.status[0] != '?' && !isConflictedStatus(f.status);

bool isUnstagedChange(GitChangedFile f) =>
    f.status == '??' || isConflictedStatus(f.status) || (f.status.length > 1 && f.status[1] != ' ' && f.status[1] != '?');

/// The newest history entry is not the one the user chose to undo, so nothing was changed.
class GitUndoStale implements Exception {
  const GitUndoStale();

  @override
  String toString() => 'The history changed, nothing was undone.';
}

/// Repository state and git operations for one project. Never touches UI: operations throw the git error
/// on failure and callers show it.
///
/// [busy] keys: `stage:<file>`, `unstage:<file>`, `stage-all`, `unstage-all`, `discard:<file>`, `discard-all`,
/// `stash`, `stash:apply:<i>`, `stash:pop:<i>`, `stash:drop:<i>`, `commit`, `commit-pr`, `push`, `pull`, `fetch`,
/// `sync`, `switch:<name>`, `create-branch`, `delete:<name>`, `publish:<name>`, `resolve:<kind>`, `abort-merge`,
/// `undo-commit`, `undo-pull`, `undo`, `restore`, `disconnect`, `merge:<branch>`, `tag:create`, `tag:delete:<name>`, `tag:push:<name>`,
/// `tag:delete-remote:<name>`, `remote:add`, `remote:remove:<name>`, `remote:rename:<name>`, `remote:url:<name>`, `reset`, `revert`,
/// `cherry-pick`, `continue-operation`, `abort-operation`, `rebase:<onto>`, `rebase-skip`, `ignore`, `identity`, `stage-patch`, `unstage-patch`.
class GitRepoController extends ChangeNotifier {
  GitRepoController({required this._project, this._gitStatus}) {
    _changes = AppEvents.of(AppEventKind.gitProjectChanged).listen((_) => _onRepoChanged());
  }

  Project _project;
  GitStatus? _gitStatus;
  StreamSubscription<AppEvent>? _changes;
  Timer? _autoFetch;
  Future<void>? _autoFetchOp;
  int _userWaiting = 0;
  Timer? _undoTimer;
  Timer? _refsTimer;
  bool _autoFetchEnabled = false;
  bool _undoEnabled = false;
  bool _safeDiscardEnabled = false;
  bool _sceneMergeEnabled = false;
  ReflogEntry? _undoOffer;
  bool _disposed = false;
  int _generation = 0;
  String _protectionKey = '';
  bool _prEnabled = false;
  int _prRun = 0;
  int _prMisses = 0;
  String _prKey = '';
  Timer? _prTimer;
  final Map<String, BranchCiStatus> _prStatus = {};
  bool _worktreesEnabled = false;
  int _worktreesRun = 0;
  List<GitWorktree> _worktrees = const [];
  Set<String> _missingWorktrees = const {};

  /// Called when HEAD, the index or the project list may have changed (the sidebar's `onRefresh`).
  VoidCallback? onHeadChanged;

  /// Errors from fire-and-forget follow-ups, such as opening the pull request page.
  void Function(Object error)? onError;

  /// Points the app at another worktree of this project (the sidebar's `onSwitchProject`); null when it cannot.
  Future<void> Function(Project project)? onSwitchProject;

  List<GitChangedFile> _files = const [];
  int _filesRevision = 0;
  bool _changesLoading = true;
  bool _changesError = false;
  List<GitRemoteInfo> _remotes = const [];
  bool _remotesLoading = true;
  bool _remotesError = false;
  List<GitBranchInfo> _branches = const [];
  bool _branchesLoading = true;
  bool _branchesError = false;
  List<GitLogEntry> _commits = const [];
  bool _commitsLoading = true;
  bool _commitsError = false;
  List<GitStashEntry> _stashes = const [];
  bool _stashesError = false;
  List<TagInfo> _tags = const [];
  bool _tagsLoading = true;
  bool _tagsError = false;
  int _changesSeq = 0;
  GitAheadBehind? _aheadBehind;
  bool _merging = false;
  OperationState _operation = OperationState.idle;
  RebaseProgress? _rebaseProgress;
  String? _rebaseOnto;
  List<RefLabel> _refs = const [];
  Map<String, List<RefLabel>> _refsByHash = const {};
  GitIdentity? _identity;
  List<String> _conflicts = const [];
  bool _branchProtected = false;
  GitAuthState? _auth;
  String? _busy;
  Object? _busyToken;

  List<GitChangedFile> get files => _files;

  /// Bumped every time the changed-file list is reloaded, even when it looks the same, because a file's content may differ.
  int get filesRevision => _filesRevision;
  bool get changesLoading => _changesLoading;
  bool get changesError => _changesError;
  List<GitRemoteInfo> get remotes => _remotes;
  bool get remotesLoading => _remotesLoading;

  /// The last read of the remotes, branches, stashes or tags failed (the lists then show what was loaded before, if anything).
  bool get remotesError => _remotesError;
  List<GitBranchInfo> get branches => _branches;
  bool get branchesLoading => _branchesLoading;
  bool get branchesError => _branchesError;
  bool get stashesError => _stashesError;
  bool get tagsError => _tagsError;
  List<GitLogEntry> get commits => _commits;
  bool get commitsLoading => _commitsLoading;
  bool get commitsError => _commitsError;
  List<GitStashEntry> get stashes => _stashes;

  /// The repository's tags, newest first.
  List<TagInfo> get tags => _tags;
  bool get tagsLoading => _tagsLoading;
  GitAheadBehind? get aheadBehind => _aheadBehind;
  bool get merging => _merging;

  /// What is half done: a merge, rebase, cherry-pick or revert. [merging] is true for any of them.
  OperationState get operation => _operation;

  /// Which step of a rebase is being applied, or null when no rebase is in progress.
  RebaseProgress? get rebaseProgress => _rebaseProgress;

  /// The ref the rebase in progress was started onto from this sidebar; null when it was started elsewhere.
  String? get rebaseOnto => _rebaseOnto;

  /// Branch, remote, tag and HEAD labels per full commit hash, for the History graph.
  Map<String, List<RefLabel>> get refsByHash => _refsByHash;

  /// The identity git would commit with, or null while unknown (a failed lookup never blocks a commit).
  GitIdentity? get identity => _identity;

  /// Known to be missing a name or an email, so a commit would fail.
  bool get identityMissing => _identity != null && (_identity!.name.trim().isEmpty || _identity!.email.trim().isEmpty);
  List<String> get conflicts => _conflicts;
  bool get branchProtected => _branchProtected;
  GitAuthState? get auth => _auth;
  String? get busy => _busy;

  /// The action the Undo bar offers to take back, or null. Set only right after an action made in this sidebar.
  ReflogEntry? get undoOffer => _undoOffer;

  Project get project => _project;
  GitStatus? get gitStatus => _gitStatus;
  String get path => _project.path;

  /// The pull request and checks known for [branch], or null while unknown, when there is none, or when the feature is off.
  BranchCiStatus? prStatusOf(String branch) => _prEnabled ? _prStatus[branch] : null;

  /// [prStatusOf] for the checked-out branch.
  BranchCiStatus? get currentPrStatus => detached ? null : prStatusOf(currentBranchName);

  /// Whether branches show where they are checked out (Settings → Git → worktrees as branches).
  bool get worktreeBranchesOn => _worktreesEnabled;

  /// The worktree the open project lives in, or null while unknown.
  GitWorktree? get currentWorktree => currentWorktreeOf(path, _worktrees);

  /// The root of the repository checkout the open project is in; the project path itself while worktrees are unknown.
  String get worktreeRoot => currentWorktree?.path ?? path;

  /// Where [branch] is checked out when that is a worktree other than the open one, or null (also with the feature off).
  BranchWorktree? worktreeOf(String branch) {
    if (!_worktreesEnabled || isDetachedLabel(branch)) return null;
    final current = currentWorktree;
    for (final wt in _worktrees) {
      if (wt.branch == branch && !identical(wt, current)) {
        return BranchWorktree(worktree: wt, missing: _missingWorktrees.contains(normalizeWorktreePath(wt.path)));
      }
    }
    return null;
  }

  GitBranchInfo? get currentBranch => _branches.where((b) => b.isCurrent).firstOrNull;

  String get currentBranchName => currentBranch?.name ?? _gitStatus?.branch ?? '…';

  /// HEAD points at a commit, not a branch.
  bool get detached => isDetachedLabel(currentBranch?.name);

  /// git lists a detached HEAD as `(HEAD detached at <hash>)`, translated into the user's language. A real branch
  /// name can never contain whitespace, so any listed name that does is that placeholder, whatever the language.
  static bool isDetachedLabel(String? name) => name != null && name.contains(RegExp(r'\s'));

  /// The current branch has no upstream yet, so a push publishes it. A detached HEAD has no branch to publish.
  bool get unpublished => currentBranch != null && !detached && !currentBranch!.hasUpstream && _remotes.isNotEmpty;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  bool _live(int generation) => !_disposed && generation == _generation;

  Future<T?> _quiet<T>(Future<T> future) => future.then<T?>((value) => value, onError: (Object _) => null);

  Future<void> start() async {
    final generation = ++_generation;
    final path = this.path;
    _changesLoading = true;
    _remotesLoading = true;
    _branchesLoading = true;
    _commitsLoading = true;
    _notify();
    Future.sync(() => GitApi.startFsWatcher(path)).catchError((Object _) {});
    _loadAuth(generation);
    _loadIdentity(generation);
    final results = await Future.wait<Object?>([
      _quiet(GitApi.changedFiles(path)),
      _quiet(GitApi.listRemotes(path)),
      _quiet(GitApi.listBranches(path)),
      _quiet(GitApi.logEntries(path)),
      _quiet(GitApi.stashList(path)),
      _quiet<GitAheadBehind?>(GitApi.aheadBehind(path)),
      _quiet(GitApi.operationState(path)),
      _quiet(GitApi.mergeConflictFiles(path)),
      _quiet(GitApi.listTags(path)),
      _quiet(GitApi.logRefs(path)),
    ]);
    if (!_live(generation)) return;
    if (results[0] case final List<GitChangedFile> v) {
      _files = v;
      _filesRevision++;
      _changesError = false;
    } else {
      _changesError = true;
    }
    _remotesError = results[1] is! List<GitRemoteInfo>;
    if (results[1] case final List<GitRemoteInfo> v) _remotes = v;
    _branchesError = results[2] is! List<GitBranchInfo>;
    if (results[2] case final List<GitBranchInfo> v) _branches = v;
    if (results[3] case final List<GitLogEntry> v) {
      _commits = v;
      _commitsError = false;
    } else {
      _commitsError = true;
    }
    _stashesError = results[4] is! List<GitStashEntry>;
    if (results[4] case final List<GitStashEntry> v) _stashes = v;
    if (results[5] case final GitAheadBehind v) _aheadBehind = v;
    if (results[6] case final OperationState v) _setOperation(v);
    if (results[7] case final List<String> v) _conflicts = v;
    _tagsError = results[8] is! List<TagInfo>;
    if (results[8] case final List<TagInfo> v) _tags = v;
    if (results[9] case final List<RefLabel> v) _setRefs(v);
    if (_operation == OperationState.rebasing) {
      final progress = await _quiet(GitApi.rebaseProgress(path));
      if (!_live(generation)) return;
      _rebaseProgress = progress;
    }
    _tagsLoading = false;
    _changesLoading = false;
    _remotesLoading = false;
    _branchesLoading = false;
    _commitsLoading = false;
    _notify();
    _syncProtection();
    _syncAutoFetch();
    _syncPrPoll();
    unawaited(refreshWorktrees());
  }

  /// Points the controller at [project]. A different path drops all state and reloads; the same path only
  /// takes the new [status].
  void switchProject(Project project, GitStatus? status) {
    final moved = project.path != path;
    final changed = project != _project || status != _gitStatus;
    _project = project;
    _gitStatus = status;
    if (!moved) {
      if (changed) _notify();
      return;
    }
    Future.sync(GitApi.stopFsWatcher).catchError((Object _) {});
    _generation++;
    _autoFetch?.cancel();
    _autoFetch = null;
    _refsTimer?.cancel();
    _stopPrPoll();
    _prStatus.clear();
    _worktreesRun++;
    _worktrees = const [];
    _missingWorktrees = const {};
    _dropUndoOffer();
    _branches = const [];
    _files = const [];
    _commits = const [];
    _commitsError = false;
    _remotes = const [];
    _stashes = const [];
    _tags = const [];
    _tagsLoading = true;
    _remotesError = _branchesError = _stashesError = _tagsError = false;
    _changesSeq++;
    _aheadBehind = null;
    _merging = false;
    _operation = OperationState.idle;
    _rebaseProgress = null;
    _rebaseOnto = null;
    _refs = const [];
    _refsByHash = const {};
    _identity = null;
    _conflicts = const [];
    _protectionKey = '';
    _branchProtected = false;
    _busy = null;
    _busyToken = null;
    start();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _changes?.cancel();
    _autoFetch?.cancel();
    _refsTimer?.cancel();
    _prTimer?.cancel();
    _undoTimer?.cancel();
    Future.sync(GitApi.stopFsWatcher).catchError((Object _) {});
    super.dispose();
  }

  /// Runs one user operation. Only one runs at a time; a second call fails with `StateError('busy')`.
  /// A running background auto-fetch is not a reason to refuse: the call waits for it (up to [gitAutoFetchUserWait]).
  Future<T> run<T>(String key, Future<T> Function() action, {bool keepUndo = false}) async {
    final fetching = _autoFetchOp;
    if (_busy == 'auto-fetch' && key != 'auto-fetch' && fetching != null) {
      _userWaiting++;
      try {
        await fetching.timeout(gitAutoFetchUserWait);
      } on TimeoutException {
        // Fetch is stuck; fall through so the call is refused as busy.
      } finally {
        _userWaiting--;
      }
    }
    if (_busy != null) throw StateError('busy');
    final token = Object();
    _busyToken = token;
    _busy = key;
    if (!keepUndo) _dropUndoOffer(notify: false);
    _notify();
    try {
      return await action();
    } finally {
      if (identical(_busyToken, token)) {
        _busy = null;
        _busyToken = null;
        _notify();
      }
    }
  }

  void _emitStatus() => AppSignals.emit(refreshGitStatusSignal);

  void _headChanged() {
    _nudgePr();
    onHeadChanged?.call();
    _emitStatus();
  }

  void _onRepoChanged() {
    final generation = _generation;
    final path = this.path;
    _dropOfferIfHeadMoved(path, generation);
    _refreshChanges(path, generation);
    _refreshLog(path, generation);
    _refreshAheadBehind(path, generation, emitOnChange: true);
    _refreshMergeState(path, generation);
    // An external checkout, branch, stash or tag moves HEAD or the refs without touching the files.
    _refsTimer?.cancel();
    _refsTimer = Timer(gitRefsDebounce, () {
      if (!_live(generation)) return;
      _refreshBranches(path, generation).catchError((Object _) {});
      _refreshStashes(path, generation);
      _refreshTags(path, generation);
    });
  }

  Future<void> refreshAll() async {
    final generation = _generation;
    final path = this.path;
    await Future.wait([
      _refreshChanges(path, generation),
      _refreshLog(path, generation),
      _refreshAheadBehind(path, generation),
      _refreshMergeState(path, generation),
      _refreshStashes(path, generation),
      _refreshBranches(path, generation).catchError((Object _) {}),
      _refreshRemotes(path, generation),
      _refreshTags(path, generation),
      _loadAuth(generation),
      refreshWorktrees(),
    ]);
  }

  /// Worktree badges follow the user's setting. Turning it off forgets what was loaded and stops asking git for worktrees.
  void setWorktreeBranchesEnabled(bool enabled) {
    if (_worktreesEnabled == enabled) return;
    _worktreesEnabled = enabled;
    if (enabled) {
      // While the first load is running, start() asks for the worktrees itself.
      if (!_branchesLoading) unawaited(refreshWorktrees());
    } else {
      _worktreesRun++;
      _worktrees = const [];
      _missingWorktrees = const {};
      _notify();
    }
  }

  Future<List<GitWorktree>>? _listing;
  String? _listingPath;

  /// The repository's worktrees. Asks made while one lookup is running share it, so the Branches tab and the badges do not
  /// each run `git worktree list` for the same change.
  /// [fresh] starts a new lookup even when one is running, for a caller that just changed the worktrees.
  Future<List<GitWorktree>> listWorktrees({bool fresh = false}) {
    final path = this.path;
    final running = _listing;
    if (!fresh && running != null && _listingPath == path) return running;
    final list = GitApi.worktreeList(path);
    _listing = list;
    _listingPath = path;
    list.then<void>(
      (_) {
        if (identical(_listing, list)) _listing = null;
      },
      onError: (Object _) {
        if (identical(_listing, list)) _listing = null;
      },
    );
    return list;
  }

  /// Reloads the repository's worktrees and which of their folders are gone. Does nothing with the feature off.
  Future<void> refreshWorktrees({bool fresh = false}) async {
    if (!_worktreesEnabled || _disposed) return;
    final run = ++_worktreesRun;
    final generation = _generation;
    List<GitWorktree> list;
    final missing = <String>{};
    try {
      list = await listWorktrees(fresh: fresh);
      for (final wt in list) {
        if (!await worktreeFolderExists(wt.path)) missing.add(normalizeWorktreePath(wt.path));
      }
    } catch (_) {
      list = const [];
      missing.clear();
    }
    if (!_live(generation) || !_worktreesEnabled || run != _worktreesRun) return;
    if (_sameWorktrees(list, _worktrees) && missing.length == _missingWorktrees.length && missing.containsAll(_missingWorktrees)) return;
    _worktrees = list;
    _missingWorktrees = missing;
    _notify();
  }

  static bool _sameWorktrees(List<GitWorktree> a, List<GitWorktree> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Future<void> _refreshTags(String path, int generation) async {
    if (!_live(generation)) return;
    try {
      final value = await GitApi.listTags(path);
      if (!_live(generation)) return;
      _tags = value;
      _tagsLoading = false;
      _tagsError = false;
      _notify();
    } catch (_) {
      if (_live(generation)) {
        _tagsError = true;
        _tagsLoading = false;
        _notify();
      }
    }
    await _refreshRefs(path, generation);
  }

  Future<void> _refreshRemotes(String path, int generation) async {
    if (!_live(generation)) return;
    try {
      final value = await GitApi.listRemotes(path);
      if (!_live(generation)) return;
      _remotes = value;
      _remotesError = false;
      _remotesLoading = false;
      _notify();
      _syncProtection();
      _syncAutoFetch();
      _syncPrPoll();
    } catch (_) {
      if (_live(generation)) {
        _remotesError = true;
        _remotesLoading = false;
        _notify();
      }
    }
  }

  /// Reads the remotes, branches, stashes and tags again after a failed first load (the Retry of their error panels).
  Future<void> retryRefs() async {
    final generation = _generation;
    final path = this.path;
    _branchesLoading = true;
    _tagsLoading = true;
    _remotesLoading = true;
    _notify();
    await Future.wait([
      _refreshRemotes(path, generation),
      _refreshBranches(path, generation).catchError((Object _) {}),
      _refreshStashes(path, generation),
      _refreshTags(path, generation),
    ]);
    if (!_live(generation)) return;
    _branchesLoading = false;
    _tagsLoading = false;
    _remotesLoading = false;
    _notify();
  }

  Future<void> retryChanges() async {
    final generation = _generation;
    _changesLoading = true;
    _notify();
    await _refreshChanges(path, generation);
    if (!_live(generation)) return;
    _changesLoading = false;
    _notify();
  }

  int _authLoads = 0;

  Future<void> _loadAuth(int generation) async {
    final load = ++_authLoads;
    try {
      final state = await GitAuthApi.getState();
      // A newer reload (after sign-out, say) already answered: this older reply must not bring back a stale account.
      if (_disposed || load != _authLoads) return;
      _auth = state;
      _notify();
      if (_live(generation)) {
        _syncProtection();
        _syncPrPoll();
      }
    } catch (_) {}
  }

  Future<void> _refreshChanges(String path, int generation) async {
    if (!_live(generation)) return;
    final seq = ++_changesSeq;
    try {
      final value = await GitApi.changedFiles(path);
      // A later read was started while this one ran: its answer is the newer one.
      if (!_live(generation) || seq != _changesSeq) return;
      _files = value;
      _filesRevision++;
      _changesError = false;
    } catch (_) {
      if (!_live(generation) || seq != _changesSeq) return;
      _changesError = true;
    }
    _notify();
  }

  Future<void> _refreshLog(String path, int generation) async {
    if (!_live(generation)) return;
    try {
      final value = await GitApi.logEntries(path);
      if (!_live(generation)) return;
      _commits = value;
      _commitsError = false;
      _notify();
    } catch (_) {
      if (!_live(generation)) return;
      _commitsError = true;
      _notify();
    }
    await _refreshRefs(path, generation);
  }

  /// Reads the branch, remote and tag labels again. A failed read keeps the labels already there.
  Future<void> _refreshRefs(String path, int generation) async {
    if (!_live(generation)) return;
    final value = await _quiet(GitApi.logRefs(path));
    if (value == null || !_live(generation)) return;
    final before = _refs;
    _setRefs(value);
    if (!identical(before, _refs)) _notify();
  }

  void _setRefs(List<RefLabel> value) {
    if (_refs.length == value.length) {
      var same = true;
      for (var i = 0; i < value.length && same; i++) {
        same = _refs[i] == value[i];
      }
      if (same) return;
    }
    _refs = value;
    final byHash = <String, List<RefLabel>>{};
    for (final ref in value) {
      (byHash[ref.hash] ??= []).add(ref);
    }
    _refsByHash = byHash;
  }

  Future<void> retryCommits() async {
    final generation = _generation;
    _commitsLoading = true;
    _notify();
    await _refreshLog(path, generation);
    if (!_live(generation)) return;
    _commitsLoading = false;
    _notify();
  }

  Future<void> _refreshStashes(String path, int generation) async {
    if (!_live(generation)) return;
    try {
      final value = await GitApi.stashList(path);
      if (!_live(generation)) return;
      _stashes = value;
      _stashesError = false;
      _notify();
    } catch (_) {
      if (_live(generation)) {
        _stashesError = true;
        _notify();
      }
    }
  }

  /// [emitOnChange] tells the rest of the app (project chips) when the counts moved, for refreshes that do not
  /// already emit the status signal.
  Future<void> _refreshAheadBehind(String path, int generation, {bool emitOnChange = false}) async {
    if (!_live(generation)) return;
    try {
      final value = await GitApi.aheadBehind(path);
      if (!_live(generation)) return;
      final before = _aheadBehind;
      _aheadBehind = value;
      _notify();
      if (emitOnChange && (before?.ahead != value?.ahead || before?.behind != value?.behind)) _emitStatus();
    } catch (_) {}
  }

  void _setOperation(OperationState state) {
    _operation = state;
    _merging = state != OperationState.idle;
    if (state != OperationState.rebasing) {
      _rebaseProgress = null;
      _rebaseOnto = null;
    }
  }

  /// Reads the identity again. A read: it never takes the operation lock and never throws.
  Future<void> reloadIdentity() => _loadIdentity(_generation);

  Future<void> _loadIdentity(int generation) async {
    final path = this.path;
    final value = await _quiet(GitApi.identityGet(path, IdentityScope.effective));
    if (!_live(generation)) return;
    _identity = value;
    _notify();
  }

  /// Reads the merge/operation state and the conflicts again. A read: it never takes the operation lock and never
  /// throws. The banner calls it before it decides which abort to run.
  Future<void> reloadMergeState() => _refreshMergeState(path, _generation);

  Future<void> _refreshMergeState(String path, int generation) async {
    if (!_live(generation)) return;
    try {
      final results = await Future.wait<Object>([GitApi.operationState(path), GitApi.mergeConflictFiles(path)]);
      if (!_live(generation)) return;
      _setOperation(results[0] as OperationState);
      _conflicts = results[1] as List<String>;
      if (_operation == OperationState.rebasing) {
        final progress = await _quiet(GitApi.rebaseProgress(path));
        if (!_live(generation)) return;
        _rebaseProgress = progress;
      }
      _notify();
    } catch (_) {}
  }

  /// Throws on failure, like the branch operations that await it.
  Future<void> _refreshBranches(String path, int generation) async {
    if (!_live(generation)) return;
    final List<GitBranchInfo> value;
    try {
      value = await GitApi.listBranches(path);
    } catch (_) {
      if (_live(generation)) {
        _branchesError = true;
        _branchesLoading = false;
        _notify();
      }
      rethrow;
    }
    if (!_live(generation)) return;
    _branches = value;
    _branchesError = false;
    _branchesLoading = false;
    _notify();
    _syncProtection();
    _syncPrPoll();
    unawaited(refreshWorktrees());
    unawaited(_refreshRefs(path, generation));
  }

  void _syncProtection() {
    final branch = currentBranch?.name;
    final path = this.path;
    final key = '$path|${branch ?? ''}|${_remotes.isNotEmpty}|${_auth?.github?.username ?? ''}|${_auth?.gitlab?.username ?? ''}';
    if (key == _protectionKey) return;
    _protectionKey = key;
    if (_branchProtected) {
      _branchProtected = false;
      _notify();
    }
    if (branch == null || _remotes.isEmpty) return;
    GitAuthApi.branchProtection(path).then((value) {
      if (_disposed || _protectionKey != key) return;
      _branchProtected = value;
      _notify();
    }, onError: (Object _) {});
  }

  /// Pull request and CI status follows the user's setting. Turning it off stops the poller and forgets what it found.
  void setPrStatusEnabled(bool enabled) {
    if (_prEnabled == enabled) return;
    _prEnabled = enabled;
    if (enabled) {
      _syncPrPoll();
    } else {
      _stopPrPoll();
      _prStatus.clear();
      _notify();
    }
  }

  /// The branches to poll: the checked-out one first, then up to [gitPrMaxOtherBranches] others that have an upstream.
  /// Needs a remote.
  List<String> get _prBranches {
    if (_remotes.isEmpty) return const [];
    final current = currentBranch;
    bool eligible(GitBranchInfo b) => b.hasUpstream && !isDetachedLabel(b.name);
    return [
      if (current != null && eligible(current)) current.name,
      ...[
        for (final b in _branches)
          if (b != current && eligible(b)) b.name,
      ].take(gitPrMaxOtherBranches),
    ];
  }

  void _stopPrPoll() {
    _prRun++;
    _prTimer?.cancel();
    _prTimer = null;
    _prKey = '';
    _prMisses = 0;
  }

  /// Starts polling, or restarts it right away when the set of branches changed (a switch, a new branch, a new remote).
  /// A lookup still in flight for the old set is dropped when it answers.
  void _syncPrPoll() {
    if (_disposed) return;
    final branches = _prEnabled ? _prBranches : const <String>[];
    if (branches.isEmpty) {
      _stopPrPoll();
      if (_prStatus.isNotEmpty) {
        _prStatus.clear();
        _notify();
      }
      return;
    }
    // The accounts are part of the key: signing in or out asks again at once instead of waiting out a long pause.
    final key = '$path|${_auth?.github?.username ?? ''}|${_auth?.gitlab?.username ?? ''}|${branches.join('|')}';
    if (key == _prKey) return;
    _prKey = key;
    _prMisses = 0;
    _prRun++;
    _prTimer?.cancel();
    if (_prStatus.keys.any((b) => !branches.contains(b))) {
      _prStatus.removeWhere((b, _) => !branches.contains(b));
      _notify();
    }
    _prTimer = Timer(Duration.zero, _pollPr);
  }

  /// A push, pull, commit or switch is when a pull request or CI run appears: do not sit out a long pause after one.
  void _nudgePr() {
    // No timer means a round is running (it schedules the next one itself) or nothing is polled at all.
    if (!_prEnabled || _prKey.isEmpty || _prTimer == null) return;
    _prMisses = 0;
    _prTimer!.cancel();
    _prTimer = Timer(gitPrNudgeDelay, _pollPr);
  }

  Future<void> _pollPr() async {
    _prTimer = null;
    if (_disposed || !_prEnabled) return;
    if (ghAppHidden()) {
      // Minimised or in the background: no network for a decoration. Look again at the normal pace.
      _prTimer = Timer(gitPrPollInterval, _pollPr);
      return;
    }
    final run = ++_prRun;
    final path = this.path;
    var anyData = false;
    var anyFailed = false;
    var givenUp = false;
    // False once something newer (another branch set, another project, the setting turned off) took over, or this
    // round was given up on.
    bool current() => !_disposed && _prEnabled && run == _prRun && !givenUp;
    final queue = [..._prBranches];

    Future<void> lookup(String branch) async {
      // What is shown stays when a lookup cannot be answered (offline, rate limited): the core says so by failing, and
      // only a real "none" (a null or an empty result) takes the chip away. This is decoration, never an error.
      final before = _prStatus[branch];
      var pr = before?.pr;
      var checks = before?.checks;
      try {
        pr = await GitAuthApi.pullRequestForBranch(path, branch);
      } catch (_) {
        anyFailed = true;
      }
      if (!current()) return;
      try {
        checks = await GitAuthApi.checksForRef(path, branch);
      } catch (_) {
        anyFailed = true;
      }
      if (!current()) return;
      final status = BranchCiStatus(pr: pr, checks: checks);
      if (status.isEmpty) {
        _prStatus.remove(branch);
      } else {
        _prStatus[branch] = status;
        anyData = true;
      }
      _notify();
    }

    Future<void> worker() async {
      while (queue.isNotEmpty && current()) {
        await lookup(queue.removeAt(0));
      }
    }

    await Future.wait([for (var i = 0; i < gitPrConcurrency; i++) worker()]).timeout(
      gitPrPollTimeout,
      onTimeout: () {
        givenUp = true;
        anyFailed = true;
        return const [];
      },
    );
    if (_disposed || !_prEnabled || run != _prRun) return;
    // Nothing to show anywhere (no pull requests, no CI, or the network is down): ask less often, up to every few
    // minutes. A round that failed backs off even when an older chip is still shown.
    _prMisses = anyData && !anyFailed ? 0 : _prMisses + 1;
    final delay = gitPrPollInterval * (1 << _prMisses.clamp(0, 4));
    _prTimer = Timer(delay > gitPrMaxInterval ? gitPrMaxInterval : delay, _pollPr);
  }

  /// Auto-fetch follows the user's setting; it also needs a remote.
  void setAutoFetch(bool enabled) {
    _autoFetchEnabled = enabled;
    _syncAutoFetch();
  }

  void _syncAutoFetch() {
    if (_disposed) return;
    if (!_autoFetchEnabled || _remotes.isEmpty) {
      _autoFetch?.cancel();
      _autoFetch = null;
      return;
    }
    if (_autoFetch != null) return;
    _runAutoFetch();
    _autoFetch = Timer.periodic(gitAutoFetchInterval, (_) => _runAutoFetch());
  }

  Future<void> _runAutoFetch() async {
    if (_busy != null || _userWaiting > 0 || ghAppHidden() || _remotes.isEmpty) return;
    final generation = _generation;
    final path = this.path;
    try {
      // Takes the operation lock, so it never overlaps a user operation; a user call that arrives meanwhile waits for it.
      final op = run('auto-fetch', () => GitApi.fetch(path), keepUndo: true);
      _autoFetchOp = op.then<void>((_) {}, onError: (Object _) {});
      await op;
    } catch (_) {
      return;
    } finally {
      _autoFetchOp = null;
    }
    _refreshAheadBehind(path, generation, emitOnChange: true);
  }

  Future<void> _afterHeadChange(String path, int generation, {bool merge = false}) async {
    _headChanged();
    await _refreshChanges(path, generation);
    _refreshLog(path, generation);
    _refreshAheadBehind(path, generation);
    if (merge) _refreshMergeState(path, generation);
  }

  Future<void> _fileOp(String key, Future<void> Function(String path) action) => run(key, () async {
    final generation = _generation;
    final path = this.path;
    await action(path);
    await _refreshChanges(path, generation);
    _emitStatus();
  });

  Future<void> stage(String file) => _fileOp('stage:$file', (path) => GitApi.stageFile(path, file));

  Future<void> unstage(String file) => _fileOp('unstage:$file', (path) => GitApi.unstageFile(path, file));

  /// Stages a Changes entry. A rename that shows here has its old path staged already (that is what makes it a rename), so
  /// only the new path is added: `git add` on a path that is gone from both the index and the work tree would fail.
  Future<void> stageChange(GitChangedFile file) => _fileOp('stage:${file.path}', (path) => GitApi.stageFile(path, changeTarget(file)));

  /// Unstages a Changes entry; for a rename both paths, so the old file is back in the index as well.
  Future<void> unstageChange(GitChangedFile file) => _fileOp('unstage:${file.path}', (path) async {
    for (final p in changePaths(file)) {
      await GitApi.unstageFile(path, p);
    }
  });

  /// Stages the hunks and lines in [patch] (a diff of one file), or unstages them when [reverse] is true.
  Future<void> stagePatch(String patch, {required bool reverse}) =>
      _fileOp(reverse ? 'unstage-patch' : 'stage-patch', (path) => GitApi.stagePatch(path, patch, reverse: reverse));

  Future<void> stageAll() => _fileOp('stage-all', (path) => GitApi.stageFile(path, '.'));

  Future<void> unstageAll() => _fileOp('unstage-all', (path) => GitApi.unstageFile(path, '.'));

  /// Safe discard follows the Settings switch. Off keeps the old behaviour (a stash for discard all, nothing for one file).
  bool get safeDiscardEnabled => _safeDiscardEnabled;

  void setSafeDiscardEnabled(bool enabled) => _safeDiscardEnabled = enabled;

  /// Whether "Resolve by node" is offered on conflicted scene files (Settings → Git, Scene merge).
  bool get sceneMergeEnabled => _sceneMergeEnabled;

  void setSceneMergeEnabled(bool enabled) {
    if (_sceneMergeEnabled == enabled) return;
    _sceneMergeEnabled = enabled;
    _notify();
  }

  /// Writes the merged scene for [resolutions] and stages it, so the file leaves the conflict list. Throws what the
  /// core says when nothing could be written; the file is then untouched.
  Future<void> applySceneMerge(String file, List<Resolution> resolutions) => run('scene-merge', () async {
    final generation = _generation;
    final path = this.path;
    await GitApi.sceneMergeApply(path, file, resolutions);
    await _refreshMergeState(path, generation);
    await _refreshChanges(path, generation);
  });

  /// Returns the snapshot id that [restoreSnapshot] takes, or null when nothing was saved (Safe discard off, or nothing to discard).
  Future<String?> discardFile(String file) => _discard('discard:$file', [file]);

  /// [discardFile] for a Changes entry; a rename discards both of its paths.
  Future<String?> discardChange(GitChangedFile file) => _discard('discard:${file.path}', changePaths(file));

  /// With Safe discard off, stashes everything first so the discarded work can still be recovered.
  Future<String?> discardAll() => _discard('discard-all', const []);

  Future<String?> _discard(String key, List<String> files) => run(key, () async {
    final generation = _generation;
    final path = this.path;
    String? snapshot;
    if (_safeDiscardEnabled) {
      final result = await GitApi.discardSafe(path, files);
      if (result.snapshotId.isNotEmpty) snapshot = result.snapshotId;
    } else if (files.isEmpty) {
      await GitApi.stashPush(path);
      await GitApi.discardChanges(path, false);
      await _refreshStashes(path, generation);
    } else {
      for (final file in files) {
        await GitApi.discardFile(path, file);
      }
    }
    await _refreshChanges(path, generation);
    _emitStatus();
    if (files.isEmpty) _refreshLog(path, generation);
    return snapshot;
  });

  /// Puts a discard snapshot back: the files and what was staged. [path] is the project the snapshot was made in; when the
  /// sidebar has moved to another project since, it is restored there without touching this controller's state.
  Future<void> restoreSnapshot(String id, {String? path}) {
    final target = path ?? this.path;
    if (target != this.path) {
      return GitApi.restoreSnapshot(target, id).then((_) => _emitStatus());
    }
    return run('restore', () async {
      final generation = _generation;
      await GitApi.restoreSnapshot(target, id);
      await _refreshChanges(target, generation);
      _emitStatus();
    });
  }

  /// [restoreSnapshot] pinned to the project open now, for a Restore button that may be pressed after the project changed.
  Future<void> Function(String id) get snapshotRestorer {
    final path = this.path;
    return (id) => restoreSnapshot(id, path: path);
  }

  Future<void> _stashOp(String key, Future<void> Function(String path) action, {bool refreshChanges = true}) => run(key, () async {
    final generation = _generation;
    final path = this.path;
    await action(path);
    await _refreshStashes(path, generation);
    if (refreshChanges) {
      await _refreshChanges(path, generation);
      _emitStatus();
      _refreshLog(path, generation);
    }
  });

  Future<void> stash() => _stashOp('stash', (path) => GitApi.stashPush(path));

  Future<void> stashApply(int index) => _stashOp('stash:apply:$index', (path) => GitApi.stashApply(path, index));

  Future<void> stashPop(int index) => _stashOp('stash:pop:$index', (path) => GitApi.stashPop(path, index));

  Future<void> stashDrop(int index) => _stashOp('stash:drop:$index', (path) => GitApi.stashDrop(path, index), refreshChanges: false);

  /// Whether a commit needs no staging first: something is staged, or files are unmerged (staging those would mark them
  /// resolved). Read from git, because the cached list may be a moment old.
  Future<bool> _hasStagedNow(String path) async {
    var files = _files;
    try {
      files = await GitApi.changedFiles(path);
    } catch (_) {}
    return files.any(isStagedChange) || files.any((f) => isConflictedStatus(f.status));
  }

  /// Stages everything first when nothing is staged.
  Future<void> commit(String message, {bool amend = false}) => run('commit', () async {
    final generation = _generation;
    final path = this.path;
    if (!await _hasStagedNow(path)) await GitApi.stageFile(path, '.');
    await GitApi.commit(path, message, amend);
    _headChanged();
    _refreshChanges(path, generation);
    _refreshLog(path, generation);
    _refreshAheadBehind(path, generation);
    await _offerUndo(path, generation);
  });

  /// Makes one commit per group (see [executeSplit]). Never throws for a failed group: the result says which landed.
  /// Calls the API directly, so the staged-files shortcut in [commit] cannot sweep the other groups into the first commit.
  Future<SplitCommitResult> splitCommit(List<CommitGroup> groups) => run('split', () async {
    final generation = _generation;
    final path = this.path;
    final before = List<GitChangedFile>.of(_files);
    final result = await executeSplit(
      groups: groups,
      before: before,
      unstageAll: () => GitApi.unstageFile(path, '.'),
      stage: (file) => GitApi.stageFile(path, file),
      commit: (message) => GitApi.commit(path, message, false),
      hasStaged: () async => (await GitApi.changedFiles(path)).any((f) => isIndexed(f.status)),
    );
    if (result.landed.isNotEmpty) _headChanged();
    await _refreshChanges(path, generation);
    _emitStatus();
    if (result.landed.isNotEmpty) {
      _refreshLog(path, generation);
      _refreshAheadBehind(path, generation);
      await _offerUndo(path, generation);
    }
    return result;
  });

  /// Commits on a new [branch], publishes it and opens a pull request against the current branch.
  /// [onCommitted] runs right after the commit lands, before publishing.
  /// A failure before the commit lands puts you back on the branch you started on and removes the new branch, so the
  /// message and the changes are still there and the same name can be tried again. After the commit landed the work is
  /// safe on the new branch, so the error is shown and you stay there.
  Future<void> commitToPullRequest(String branch, String message, String title, {VoidCallback? onCommitted}) => run('commit-pr', () async {
    final generation = _generation;
    final path = this.path;
    final base = currentBranch?.name;
    if (base == null) throw ghTr('git:no_current_branch');
    var created = false;
    var landed = false;
    try {
      final hasStaged = await _hasStagedNow(path);
      await GitApi.createBranch(path, branch);
      created = true;
      await GitApi.switchBranch(path, branch);
      if (!hasStaged) await GitApi.stageFile(path, '.');
      await GitApi.commit(path, message, false);
      landed = true;
      onCommitted?.call();
      await GitApi.branchPublish(path, branch);
      final url = await GitAuthApi.openPullRequest(path, branch, base, title);
      OpenerApi.openUrl(url).catchError((Object e) => onError?.call(e));
    } catch (_) {
      if (created && !landed) {
        try {
          await GitApi.switchBranch(path, base);
          await GitApi.deleteBranch(path, branch);
        } catch (_) {}
      }
      rethrow;
    } finally {
      await _refreshBranches(path, generation).catchError((Object _) {});
      _headChanged();
      _refreshChanges(path, generation);
      _refreshLog(path, generation);
      _refreshAheadBehind(path, generation);
    }
  });

  /// Publishes the branch instead when it has no upstream yet. [force] always pushes.
  Future<void> push({bool force = false}) => run('push', () async {
    final generation = _generation;
    final path = this.path;
    if (force) {
      await GitApi.pushForce(path);
      _emitStatus();
      _refreshAheadBehind(path, generation);
      return;
    }
    final current = currentBranch;
    if (unpublished && current != null) {
      await GitApi.branchPublish(path, current.name);
      await _refreshBranches(path, generation);
    } else {
      await GitApi.push(path);
    }
    await _afterHeadChange(path, generation, merge: true);
  });

  /// A pull that stops on conflicts may come back as an error; the merge banner has to show what is really there.
  Future<T> _mergeAware<T>(String path, int generation, Future<T> Function() action) async {
    try {
      return await action();
    } catch (_) {
      await _refreshMergeState(path, generation);
      await _refreshChanges(path, generation);
      rethrow;
    }
  }

  Future<void> pull() => run('pull', () async {
    final generation = _generation;
    final path = this.path;
    await _mergeAware(path, generation, () => GitApi.pull(path));
    await _afterHeadChange(path, generation, merge: true);
    await _offerUndo(path, generation);
  });

  Future<void> fetch() => run('fetch', () async {
    final generation = _generation;
    final path = this.path;
    await GitApi.fetch(path);
    await _afterHeadChange(path, generation, merge: true);
  });

  Future<void> sync() => run('sync', () async {
    final generation = _generation;
    final path = this.path;
    await _mergeAware(path, generation, () async {
      await GitApi.pull(path);
      await GitApi.push(path);
    });
    await _afterHeadChange(path, generation, merge: true);
  });

  /// Refuses [action] on a branch another worktree has checked out, without asking git. The worktree list may have gone
  /// stale (another tool moved that worktree), so the refusal is made on a fresh list, never on the cached one alone.
  Future<void> _refuseWorktreeBranch(String name, WorktreeRefusedAction action) async {
    if (worktreeOf(name) == null) return;
    await refreshWorktrees(fresh: true);
    if (worktreeOf(name) case final other?) throw worktreeRefusal(action, name, other.path);
  }

  /// What to throw for a git error from [action] on [name]. With the feature on, a fresh worktree list tells whether another
  /// worktree holds the branch (whatever language git speaks); otherwise git's English message is read; otherwise it is as is.
  Future<Object> _explainGitRefusal(Object error, String name, WorktreeRefusedAction action) async {
    if (!_worktreesEnabled) return error;
    await refreshWorktrees(fresh: true);
    if (worktreeOf(name) case final other?) return worktreeRefusal(action, name, other.path);
    return worktreeRefusalFromGitError(error, action, name) ?? error;
  }

  Future<void> switchBranch(String name) async {
    if (_branches.any((b) => b.name == name && b.isCurrent)) return;
    // git refuses a branch that another worktree has checked out; say so without asking it.
    await _refuseWorktreeBranch(name, WorktreeRefusedAction.switchTo);
    await run('switch:$name', () async {
      final generation = _generation;
      final path = this.path;
      try {
        await GitApi.switchBranch(path, name);
      } catch (e) {
        throw await _explainGitRefusal(e, name, WorktreeRefusedAction.switchTo);
      }
      await _refreshBranches(path, generation);
      await _afterHeadChange(path, generation);
    });
  }

  Future<void> createBranch(String name) => run('create-branch', () async {
    final generation = _generation;
    final path = this.path;
    try {
      await GitApi.createBranch(path, name);
      await GitApi.switchBranch(path, name);
    } finally {
      // The branch exists even when the switch failed, so the list has to show it.
      await _refreshBranches(path, generation).catchError((Object _) {});
    }
    await _afterHeadChange(path, generation);
  });

  Future<void> deleteBranch(String name) async {
    await _refuseWorktreeBranch(name, WorktreeRefusedAction.delete);
    await run('delete:$name', () async {
      final generation = _generation;
      final path = this.path;
      try {
        await GitApi.deleteBranch(path, name);
      } catch (e) {
        throw await _explainGitRefusal(e, name, WorktreeRefusedAction.delete);
      }
      await _refreshBranches(path, generation);
    });
  }

  Future<void> publishBranch(String name) => run('publish:$name', () async {
    final generation = _generation;
    final path = this.path;
    await GitApi.branchPublish(path, name);
    await _refreshBranches(path, generation);
    _refreshAheadBehind(path, generation);
    _refreshLog(path, generation);
  });

  /// Merges [branch] into the current branch. A merge that stops on conflicts leaves the repository merging, so the
  /// merge banner takes over; a squash that conflicts is rolled back by the core and reported only in the result.
  Future<MergeResult> merge(String branch, MergeStrategy strategy) => run('merge:$branch', () async {
    final generation = _generation;
    final path = this.path;
    final MergeResult result;
    try {
      result = await GitApi.merge(path, branch, strategy);
    } catch (_) {
      await _refreshMergeState(path, generation);
      rethrow;
    }
    await _afterHeadChange(path, generation);
    await _refreshMergeState(path, generation);
    if (result.state == MergeState.clean && strategy != MergeStrategy.squash) await _offerUndo(path, generation);
    return result;
  });

  /// The remote tags are pushed to: `origin`, else the first one.
  String? get tagRemote => _remotes.any((r) => r.name == 'origin') ? 'origin' : _remotes.firstOrNull?.name;

  /// Tags the current commit. A non-blank [message] makes the tag annotated.
  Future<void> createTag(String name, {String? message}) => run('tag:create', () async {
    final generation = _generation;
    final path = this.path;
    await GitApi.createTag(path, name, '', message);
    await _refreshTags(path, generation);
  });

  Future<void> deleteTag(String name) => run('tag:delete:$name', () async {
    final generation = _generation;
    final path = this.path;
    await GitApi.deleteTag(path, name);
    await _refreshTags(path, generation);
  });

  Future<void> pushTag(String name) => run('tag:push:$name', () async {
    final remote = tagRemote;
    if (remote == null) throw ghTr('git:no_remote_configured');
    await GitApi.pushTag(path, remote, name);
  });

  Future<void> deleteRemoteTag(String name) => run('tag:delete-remote:$name', () async {
    final remote = tagRemote;
    if (remote == null) throw ghTr('git:no_remote_configured');
    await GitApi.deleteRemoteTag(path, remote, name);
  });

  /// The remotes with their raw URLs, for the remotes modal. A read: it never takes the operation lock.
  Future<List<RemoteDetail>> remoteDetails() => GitApi.remoteDetails(path);

  Future<void> _remoteOp(String key, Future<void> Function(String path) action) => run(key, () async {
    final generation = _generation;
    final path = this.path;
    await action(path);
    await _refreshRemotes(path, generation);
    await _refreshBranches(path, generation).catchError((Object _) {});
    _refreshAheadBehind(path, generation, emitOnChange: true);
  });

  Future<void> addRemote(String name, String url) => _remoteOp('remote:add', (path) => GitApi.remoteAdd(path, name, url));

  Future<void> removeRemote(String name) => _remoteOp('remote:remove:$name', (path) => GitApi.remoteRemove(path, name));

  Future<void> renameRemote(String name, String to) => _remoteOp('remote:rename:$name', (path) => GitApi.remoteRename(path, name, to));

  Future<void> setRemoteUrl(String name, String url) => _remoteOp('remote:url:$name', (path) => GitApi.remoteSetUrl(path, name, url));

  /// [kind] is `ours`, `theirs` or `manual`.
  Future<void> resolve(String kind, String file) => run('resolve:$kind', () async {
    final generation = _generation;
    final path = this.path;
    await switch (kind) {
      'ours' => GitApi.resolveConflictOurs(path, file),
      'theirs' => GitApi.resolveConflictTheirs(path, file),
      _ => GitApi.resolveConflictManual(path, file),
    };
    await _refreshMergeState(path, generation);
    await _refreshChanges(path, generation);
  });

  /// Throws when there is nothing to abort. The merge state and the file list are read again either way, so a banner
  /// that was showing a state that is already gone clears itself.
  Future<void> abortMerge() => run('abort-merge', () async {
    final generation = _generation;
    final path = this.path;
    try {
      await GitApi.abortMerge(path);
    } finally {
      await _refreshAfterOperation(path, generation);
    }
  });

  /// Reads everything an abort or a continue can change, whether or not it worked.
  Future<void> _refreshAfterOperation(String path, int generation) async {
    await _refreshMergeState(path, generation);
    await _refreshChanges(path, generation);
    _refreshLog(path, generation);
    _headChanged();
  }

  /// The merge state after a cherry-pick, revert or continue that failed: the core leaves the operation as it was,
  /// and the banner has to show what is really there.
  Future<void> _failedSequence(String path, int generation) async {
    await _refreshMergeState(path, generation);
    await _refreshChanges(path, generation);
  }

  /// Moves the branch to [target]. A hard reset saves the uncommitted work first; the returned result carries the
  /// snapshot id for a Restore button. The move is in the reflog, so Undo is offered afterwards.
  Future<ResetResult> reset(String target, ResetMode mode) => run('reset', () async {
    final generation = _generation;
    final path = this.path;
    final result = await GitApi.reset(path, target, mode);
    await _afterHeadChange(path, generation);
    await _offerUndo(path, generation);
    return result;
  });

  /// Whether [target] is already in this branch's history. False means a reset would leave this branch's own commits
  /// behind. A read: it never takes the operation lock; a failed lookup counts as false so the user is asked.
  Future<bool> resetTargetIsAncestor(String target) async => await _quiet(GitApi.resetTargetIsAncestor(path, target)) ?? false;

  /// Reverts [hash] with a new commit. Conflicts leave the repository reverting, so the banner takes over.
  Future<MergeResult> revert(String hash) => run('revert', () async {
    final generation = _generation;
    final path = this.path;
    final MergeResult result;
    try {
      result = await GitApi.revert(path, hash);
    } catch (_) {
      await _failedSequence(path, generation);
      rethrow;
    }
    await _afterSequence(path, generation, result);
    return result;
  });

  /// Cherry-picks [hash] onto the current branch. Conflicts leave the repository cherry-picking.
  Future<MergeResult> cherryPick(String hash) => run('cherry-pick', () async {
    final generation = _generation;
    final path = this.path;
    final MergeResult result;
    try {
      result = await GitApi.cherryPick(path, [hash]);
    } catch (_) {
      await _failedSequence(path, generation);
      rethrow;
    }
    await _afterSequence(path, generation, result);
    return result;
  });

  /// Continues a cherry-pick or revert once its conflicts are resolved.
  Future<MergeResult> continueOperation() => run('continue-operation', () async {
    final generation = _generation;
    final path = this.path;
    final MergeResult result;
    try {
      result = await GitApi.operationContinue(path);
    } catch (_) {
      await _failedSequence(path, generation);
      rethrow;
    }
    await _afterSequence(path, generation, result);
    return result;
  });

  /// Abandons a cherry-pick or revert (or a rebase) and restores the work tree.
  Future<void> abortOperation() => run('abort-operation', () async {
    final generation = _generation;
    final path = this.path;
    try {
      await GitApi.operationAbort(path);
    } finally {
      await _refreshAfterOperation(path, generation);
    }
  });

  /// Replays the current branch's commits on top of [onto]. [autostash] keeps uncommitted work out of the way and puts it
  /// back afterwards; without it git refuses while tracked files have changes. A conflict leaves the repository rebasing,
  /// so the banner takes over.
  Future<MergeResult> rebase(String onto, {bool autostash = false}) => run('rebase:$onto', () async {
    final generation = _generation;
    final path = this.path;
    final MergeResult result;
    try {
      result = await GitApi.rebase(path, onto, autostash: autostash);
    } catch (_) {
      await _failedSequence(path, generation);
      rethrow;
    }
    await _afterHeadChange(path, generation);
    await _refreshMergeState(path, generation);
    if (_live(generation) && _operation == OperationState.rebasing) _rebaseOnto = onto;
    if (result.state == MergeState.clean) await _offerUndo(path, generation);
    return result;
  });

  /// Drops the commit the rebase stopped on and goes on with the next one.
  Future<MergeResult> rebaseSkip() => run('rebase-skip', () async {
    final generation = _generation;
    final path = this.path;
    final MergeResult result;
    try {
      result = await GitApi.rebaseSkip(path);
    } catch (_) {
      await _failedSequence(path, generation);
      rethrow;
    }
    await _afterSequence(path, generation, result);
    return result;
  });

  Future<void> _afterSequence(String path, int generation, MergeResult result) async {
    await _afterHeadChange(path, generation);
    await _refreshMergeState(path, generation);
    if (result.state == MergeState.clean) await _offerUndo(path, generation);
  }

  /// Adds [pattern] to the ignore list. The file list is reloaded because ignored files stop being listed.
  Future<IgnoreResult> ignore(String pattern, IgnoreScope scope) => run('ignore', () async {
    final generation = _generation;
    final path = this.path;
    final result = await GitApi.ignoreAdd(path, pattern, scope);
    await _refreshChanges(path, generation);
    _emitStatus();
    return result;
  });

  /// Reads one scope's identity for the identity modal. A read: it never takes the operation lock.
  Future<GitIdentity> readIdentity(IdentityScope scope) => GitApi.identityGet(path, scope);

  Future<void> setIdentity(IdentityScope scope, String name, String email) => run('identity', () async {
    final generation = _generation;
    await GitApi.identitySet(path, scope, name, email);
    await _loadIdentity(generation);
  });

  Future<void> undoCommit() => run('undo-commit', () async {
    final generation = _generation;
    final path = this.path;
    await GitApi.undoCommit(path);
    await _refreshChanges(path, generation);
    _refreshLog(path, generation);
    _headChanged();
  });

  Future<void> undoPull() => run('undo-pull', () async {
    final generation = _generation;
    final path = this.path;
    await GitApi.undoPull(path);
    await _refreshChanges(path, generation);
    _refreshLog(path, generation);
    _refreshAheadBehind(path, generation);
    _headChanged();
  });

  bool get undoEnabled => _undoEnabled;

  /// Undo follows the Settings switch. Off means no reflog reads at all and no bar.
  void setUndoEnabled(bool enabled) {
    if (_undoEnabled == enabled) return;
    _undoEnabled = enabled;
    if (!enabled) _dropUndoOffer();
  }

  void _dropUndoOffer({bool notify = true}) {
    _undoTimer?.cancel();
    _undoTimer = null;
    if (_undoOffer == null) return;
    _undoOffer = null;
    if (notify) _notify();
  }

  /// After an action: reads the history and, when its newest entry can be taken back, offers it for
  /// [gitUndoOfferDuration]. Never throws; a failed read just means no offer.
  Future<void> _offerUndo(String path, int generation) async {
    if (!_undoEnabled) return;
    List<ReflogEntry>? entries;
    try {
      entries = await GitApi.reflog(path, 2);
    } catch (_) {}
    if (!_live(generation) || !_undoEnabled) return;
    final newest = entries?.firstOrNull;
    if (newest == null || !newest.reversible) {
      _dropUndoOffer();
      return;
    }
    _undoOffer = newest;
    _undoTimer?.cancel();
    _undoTimer = Timer(gitUndoOfferDuration, _dropUndoOffer);
    _notify();
  }

  /// The Undo offer is only valid while HEAD is still where the action left it. A change made by another tool drops it.
  Future<void> _dropOfferIfHeadMoved(String path, int generation) async {
    final offer = _undoOffer;
    if (offer == null) return;
    String? head;
    try {
      head = (await GitApi.reflog(path, 1)).firstOrNull?.hash;
    } catch (_) {}
    if (!_live(generation) || !identical(_undoOffer, offer)) return;
    if (head != offer.hash) _dropUndoOffer();
  }

  /// Takes back [entry], the newest history entry. The history is read again inside the lock: when its newest
  /// entry is no longer [entry], nothing is touched and [GitUndoStale] is thrown.
  Future<void> undo(ReflogEntry entry) => run('undo', () async {
    final generation = _generation;
    final path = this.path;
    final now = await GitApi.reflog(path, 2);
    if (now.firstOrNull?.hash != entry.hash) throw const GitUndoStale();
    await GitApi.undo(path, now.first.id, entry.hash);
    await _afterHeadChange(path, generation, merge: true);
  });

  /// Background reload of the connected accounts; never takes the operation lock and never throws.
  Future<void> refreshAuth() => _loadAuth(_generation);

  Future<void> disconnect(String provider) => run('disconnect', () async {
    await GitAuthApi.disconnect(provider);
    await _loadAuth(_generation);
  });
}
