import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/git.dart';
import '../src/rust/api/types.dart';

/// Seconds the pre-commit check may run before the backend stops it.
const gitPrecommitTimeoutSecs = 60;

enum GitPrecommitPhase { idle, running, failed }

/// Runs the user's pre-commit command through the backend and decides whether a commit may go on.
///
/// [gate] answers true to commit and false to stop. A failing check holds the answer until the user picks "Commit anyway"
/// ([commitAnyway]) or "Close" ([close]), so the caller just awaits it. The command only ever runs in the Rust backend.
class GitPrecommitRunner extends ChangeNotifier {
  GitPrecommitPhase _phase = GitPrecommitPhase.idle;
  PrecommitResult? _result;
  int _token = 0;
  void Function(bool)? _decide;
  bool _disposed = false;
  VoidCallback? _cancelRun;
  String? _runPath;
  final Map<String, int> _outstanding = {};

  GitPrecommitPhase get phase => _phase;
  bool get running => _phase == GitPrecommitPhase.running;
  bool get failed => _phase == GitPrecommitPhase.failed;

  /// Whether a commit in [path] must wait: a check is running or failed, or a run is still going after the project or branch
  /// changed. A run the user cancelled does not block: the backend ends it on its own timeout, and its answer is dropped.
  bool isBlocked(String path) => _phase != GitPrecommitPhase.idle || (_outstanding[path] ?? 0) > 0;

  /// The failing run, while [failed].
  PrecommitResult? get result => _result;

  /// Whether a check should run at all: the switch is on, the command is not blank and there is something to commit.
  static bool shouldRun({required bool enabled, required String command, required bool hasChanges}) =>
      enabled && hasChanges && command.trim().isNotEmpty;

  /// Runs [command] in [path] when [shouldRun] allows it. True when the commit may go on.
  Future<bool> gate({required String path, required String command, required bool enabled, required bool hasChanges}) async {
    if (!shouldRun(enabled: enabled, command: command, hasChanges: hasChanges)) return true;
    if (isBlocked(path)) return false;
    final token = ++_token;
    _set(GitPrecommitPhase.running, null);
    final cancelled = Completer<PrecommitResult?>();
    _cancelRun = () {
      if (!cancelled.isCompleted) cancelled.complete(null);
    };
    _outstanding[path] = (_outstanding[path] ?? 0) + 1;
    _runPath = path;
    final run = GitApi.runPrecommit(path, command.trim(), timeoutSecs: gitPrecommitTimeoutSecs).then<PrecommitResult?>(
      (r) => r,
      onError: (Object e) => PrecommitResult(ok: false, exitCode: null, outputTail: '', truncated: false, timedOut: false, error: '$e'),
    );
    unawaited(
      run.whenComplete(() {
        final left = (_outstanding[path] ?? 1) - 1;
        if (left <= 0) {
          _outstanding.remove(path);
        } else {
          _outstanding[path] = left;
        }
        if (!_disposed) notifyListeners();
      }),
    );
    final result = await Future.any([run, cancelled.future]);
    // Cancelled (or disposed) while it ran: the backend still ends the process on its own timeout and its answer is dropped.
    if (result == null || token != _token || _disposed) return false;
    _cancelRun = null;
    if (result.ok) {
      _set(GitPrecommitPhase.idle, null);
      return true;
    }
    _set(GitPrecommitPhase.failed, result);
    return _wait();
  }

  Future<bool> _wait() {
    _decide?.call(false);
    final done = Completer<bool>();
    _decide = (ok) {
      if (!done.isCompleted) done.complete(ok);
    };
    return done.future;
  }

  /// Stops waiting for a running check; the commit does not happen.
  void cancel() {
    if (!running) return;
    _token++;
    final stop = _cancelRun;
    _cancelRun = null;
    if (_runPath case final path?) _outstanding.remove(path);
    _set(GitPrecommitPhase.idle, null);
    stop?.call();
  }

  /// Drops whatever is running or waiting (the project or branch changed): nothing is committed and the panel goes away.
  void reset() {
    _token++;
    final stop = _cancelRun;
    _cancelRun = null;
    final decide = _decide;
    _decide = null;
    if (_phase != GitPrecommitPhase.idle) _set(GitPrecommitPhase.idle, null);
    stop?.call();
    decide?.call(false);
  }

  void commitAnyway() => _finish(true);

  void close() => _finish(false);

  void _finish(bool ok) {
    if (!failed) return;
    final decide = _decide;
    _decide = null;
    _set(GitPrecommitPhase.idle, null);
    decide?.call(ok);
  }

  void _set(GitPrecommitPhase phase, PrecommitResult? result) {
    _phase = phase;
    _result = result;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _token++;
    _cancelRun?.call();
    _decide?.call(false);
    _decide = null;
    super.dispose();
  }
}
