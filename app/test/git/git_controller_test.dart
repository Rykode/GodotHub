import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:godothub/api/events.dart';
import 'package:godothub/git/git_controller.dart';
import 'package:godothub/src/rust/api/types.dart';
import 'package:godothub/state/app_signals.dart';
import 'package:godothub/state/git_status.dart' show refreshGitStatusSignal;

import '../projects/project_actions_test.dart' as base;
import '../support/fake_git.dart';
import '../support/fake_rust.dart';

late FakeRustApi rust;

const origin = GitRemoteInfo(name: 'origin', webUrl: 'https://github.com/me/game', repoName: 'me/game');

final other = Project(
  id: 'p2',
  name: 'Other',
  path: 'C:/games/other',
  godotVersion: '4.3',
  createdAt: '2026-01-01T00:00:00Z',
  pinned: false,
  sortOrder: 0,
  launchArguments: '',
  tags: const [],
  totalTimeSeconds: BigInt.zero,
  timeTodaySeconds: BigInt.zero,
  timeWeekSeconds: BigInt.zero,
  missing: false,
);

GitRepoController controllerFor(Project project, {GitStatus? status}) {
  final controller = GitRepoController(project: project, gitStatus: status);
  addTearDown(controller.dispose);
  return controller;
}

int Function() countStatusRefreshes() {
  var count = 0;
  final sub = AppSignals.on(refreshGitStatusSignal).listen((_) => count++);
  addTearDown(sub.cancel);
  return () => count;
}

GitAheadBehind counts(int ahead, int behind) => GitAheadBehind(ahead: BigInt.from(ahead), behind: BigInt.from(behind));

void main() {
  setUp(() => rust = installFakeRust());

  test('start loads files, remotes, branches, commits, stashes and ahead/behind', () async {
    FakeGitRepo(
      files: const [
        GitChangedFile(path: 'a.gd', status: 'M '),
        GitChangedFile(path: 'b.gd', status: '??'),
      ],
      remotes: const [origin],
      stashes: [GitStashEntry(index: BigInt.zero, message: 'WIP')],
      aheadBehind: GitAheadBehind(ahead: BigInt.two, behind: BigInt.zero),
    ).install(rust);
    final controller = controllerFor(base.demo);
    expect(controller.changesLoading, isTrue);
    await controller.start();
    expect(controller.files.length, 2);
    expect(controller.remotes.single.name, 'origin');
    expect(controller.currentBranchName, 'main');
    expect(controller.aheadBehind!.ahead, BigInt.two);
    expect(controller.stashes.single.message, 'WIP');
    expect(controller.changesLoading, isFalse);
    expect(controller.busy, isNull);
  });

  test('detached HEAD is recognised whatever language git printed its label in', () async {
    for (final label in [
      '(HEAD detached at 1a2b3c4)',
      '(HEAD détachée sur 1a2b3c4)',
      '(HEAD losgelöst bei 1a2b3c4)',
      '(no branch, rebasing main)',
    ]) {
      FakeGitRepo(branches: [GitBranchInfo(name: label, isCurrent: true, hasUpstream: false)]).install(rust);
      final controller = controllerFor(base.demo);
      await controller.start();
      expect(controller.detached, isTrue, reason: label);
    }
    FakeGitRepo(branches: const [GitBranchInfo(name: 'feature/(wip)', isCurrent: true, hasUpstream: false)]).install(rust);
    final controller = controllerFor(base.demo);
    await controller.start();
    expect(controller.detached, isFalse);
  });

  test('stage then unstage refreshes files', () async {
    final repo = FakeGitRepo(
      files: const [GitChangedFile(path: 'a.gd', status: ' M')],
    )..install(rust);
    final controller = controllerFor(base.demo);
    await controller.start();
    repo.files = const [GitChangedFile(path: 'a.gd', status: 'M ')];
    await controller.stage('a.gd');
    expect(repo.calls, contains('stage:a.gd'));
    expect(controller.files.single.status, 'M ');
    repo.files = const [GitChangedFile(path: 'a.gd', status: ' M')];
    await controller.unstage('a.gd');
    expect(repo.calls, contains('unstage:a.gd'));
    expect(controller.files.single.status, ' M');
  });

  test('operations are exclusive', () async {
    final repo = FakeGitRepo(remotes: const [origin])..install(rust);
    final slow = Completer<String>();
    rust.on('crateApiGitGitFetch', ({required String path}) {
      repo.calls.add('fetch');
      return slow.future;
    });
    final controller = controllerFor(base.demo);
    await controller.start();
    final fetch = controller.fetch();
    expect(controller.busy, 'fetch');
    await expectLater(controller.pull(), throwsA(isA<StateError>()));
    expect(repo.calls, isNot(contains('pull')));
    slow.complete('');
    await fetch;
    expect(controller.busy, isNull);
  });

  test('a slow account reload that started before sign-out cannot bring back the connected state', () async {
    final repo = FakeGitRepo(
      remotes: const [origin],
      auth: const GitAuthState(
        github: GitAccountInfo(username: 'ryko'),
        pats: [],
      ),
    )..install(rust);
    final controller = controllerFor(base.demo);
    await controller.start();
    expect(controller.auth?.github?.username, 'ryko');

    final stale = Completer<GitAuthState>();
    var first = true;
    rust.on('crateApiGitAuthGetGitAuthState', () {
      if (first) {
        first = false;
        return stale.future;
      }
      return Future.value(repo.auth);
    });
    final reload = controller.refreshAuth();
    repo.auth = const GitAuthState(pats: []);
    await controller.disconnect('github');
    expect(controller.auth?.github, isNull);

    stale.complete(
      const GitAuthState(
        github: GitAccountInfo(username: 'ryko'),
        pats: [],
      ),
    );
    await reload;
    expect(controller.auth?.github, isNull);
  });

  test('sign-out while an operation runs fails clearly and keeps the real account state', () async {
    final repo = FakeGitRepo(
      remotes: const [origin],
      auth: const GitAuthState(
        github: GitAccountInfo(username: 'ryko'),
        pats: [],
      ),
    )..install(rust);
    final slow = Completer<String>();
    rust.on('crateApiGitGitPush', ({required String path, bool? force}) => slow.future);
    final controller = controllerFor(base.demo);
    await controller.start();
    final push = controller.push();
    await expectLater(controller.disconnect('github'), throwsStateError);
    expect(repo.calls, isNot(contains('disconnect:github')));
    expect(controller.auth?.github?.username, 'ryko');
    slow.complete('');
    await push;
    expect(controller.busy, isNull);
  });

  testWidgets('auto-fetch skips while an operation runs and never throws', (tester) async {
    final repo = FakeGitRepo(remotes: const [origin])..install(rust);
    final slow = Completer<String>();
    rust.on('crateApiGitGitPush', ({required String path, bool? force}) {
      repo.calls.add('push');
      return slow.future;
    });
    final controller = GitRepoController(project: base.demo)..setAutoFetch(true);
    addTearDown(controller.dispose);
    await controller.start();
    await tester.pump();
    int fetches() => repo.calls.where((c) => c == 'fetch').length;
    expect(fetches(), 1);
    await tester.pump(gitAutoFetchInterval);
    expect(fetches(), 2);

    final push = controller.push();
    expect(controller.busy, 'push');
    await tester.pump(gitAutoFetchInterval);
    expect(fetches(), 2);

    repo.files = const [GitChangedFile(path: 'new.gd', status: '??')];
    rust.emit(fakeEvent(AppEventKind.gitProjectChanged));
    await tester.pump();
    expect(controller.files.single.path, 'new.gd');

    slow.complete('');
    await push;
    expect(controller.busy, isNull);
  });

  test('compound operations do not re-enter the guard', () async {
    final repo = FakeGitRepo(
      files: const [GitChangedFile(path: 'a.gd', status: ' M')],
      remotes: const [origin],
    )..install(rust);
    final controller = controllerFor(base.demo);
    await controller.start();
    await controller.sync();
    expect(controller.busy, isNull);
    await controller.commit('Add jump');
    expect(controller.busy, isNull);
    await controller.discardAll();
    expect(controller.busy, isNull);
    expect(repo.calls, containsAllInOrder(['pull', 'push', 'stage:.', 'commit:Add jump', 'stash', 'discard-all']));
  });

  test('a failing operation clears busy and rethrows the git message', () async {
    FakeGitRepo(remotes: const [origin]).install(rust);
    rust.on('crateApiGitGitPush', ({required String path, bool? force}) async => throw 'rejected');
    final controller = controllerFor(base.demo);
    await controller.start();
    await expectLater(controller.push(), throwsA(contains('rejected')));
    expect(controller.busy, isNull);
  });

  test('switchProject ignores results from the old project', () async {
    FakeGitRepo().install(rust);
    final slowA = Completer<List<GitChangedFile>>();
    rust.on('crateApiGitGitChangedFiles', ({required String path}) {
      if (path == base.demo.path) return slowA.future;
      return Future.value(const [GitChangedFile(path: 'b.gd', status: '??')]);
    });
    final controller = controllerFor(base.demo);
    final startA = controller.start();
    controller.switchProject(other, null);
    await pumpEventQueue();
    slowA.complete(const [GitChangedFile(path: 'a.gd', status: '??')]);
    await startA;
    await pumpEventQueue();
    expect(controller.path, other.path);
    expect([for (final f in controller.files) f.path], ['b.gd']);
  });

  test('switchProject forgets the half-done operation and the identity of the old project', () async {
    FakeGitRepo(
      merging: true,
      conflicts: const ['a.gd'],
      identity: const GitIdentity(name: '', email: ''),
    ).install(rust);
    final controller = controllerFor(base.demo);
    await controller.start();
    await pumpEventQueue();
    expect(controller.merging, isTrue);
    expect(controller.identityMissing, isTrue);
    // The new project answers slowly, so what the controller shows in the meantime is only what was reset.
    final slow = Completer<OperationState>();
    rust.on('crateApiGitGitOperationState', ({required String path}) => slow.future);
    final identity = Completer<GitIdentity>();
    rust.on('crateApiGitGitIdentityGet', ({required String path, required IdentityScope scope}) => identity.future);
    controller.switchProject(other, null);
    expect(controller.operation, OperationState.idle);
    expect(controller.merging, isFalse);
    expect(controller.identity, isNull);
    expect(controller.identityMissing, isFalse);
    slow.complete(OperationState.idle);
    identity.complete(const GitIdentity(name: 'Ryko', email: 'r@e.x'));
    await pumpEventQueue();
  });

  test('a failed abort still reads the state again, so a stale banner clears', () async {
    final repo = FakeGitRepo(merging: true, conflicts: const ['a.gd'])
      ..operation = OperationState.cherryPicking
      ..abortError = 'Nothing is in progress.'
      ..failureClearsOperation = true
      ..install(rust);
    final controller = controllerFor(base.demo);
    await controller.start();
    expect(controller.operation, OperationState.cherryPicking);
    await expectLater(controller.abortOperation(), throwsA('Nothing is in progress.'));
    expect(controller.operation, OperationState.idle);
    expect(controller.merging, isFalse);
    expect(controller.conflicts, isEmpty);
    expect(controller.busy, isNull);
    expect(repo.calls, contains('operation-abort'));
  });

  test('a continue that fails leaves the operation and conflicts as they are', () async {
    final repo = FakeGitRepo(merging: true)
      ..operation = OperationState.cherryPicking
      ..continueError = 'The cherry-pick could not finish: hook said no'
      ..install(rust);
    final controller = controllerFor(base.demo);
    await controller.start();
    await expectLater(controller.continueOperation(), throwsA(contains('hook said no')));
    expect(controller.operation, OperationState.cherryPicking);
    expect(controller.busy, isNull);
    expect(repo.calls, contains('operation-continue'));
  });

  test('switchProject releases the lock held by the old project', () async {
    final repo = FakeGitRepo(remotes: const [origin])..install(rust);
    final slow = Completer<String>();
    rust.on('crateApiGitGitPush', ({required String path, bool? force}) {
      repo.calls.add('push:$path');
      return slow.future;
    });
    rust.on('crateApiGitGitStageFile', ({required String path, required String filePath}) async {
      repo.calls.add('stage:$path:$filePath');
    });
    final controller = controllerFor(base.demo);
    await controller.start();
    final push = controller.push();
    expect(controller.busy, 'push');
    controller.switchProject(other, null);
    expect(controller.busy, isNull);
    await pumpEventQueue();
    await controller.stage('b.gd');
    expect(repo.calls, contains('stage:${other.path}:b.gd'));
    final stage = Completer<void>();
    rust.on('crateApiGitGitStageFile', ({required String path, required String filePath}) => stage.future);
    final pending = controller.stage('c.gd');
    expect(controller.busy, 'stage:c.gd');
    slow.complete('');
    await push;
    expect(controller.busy, 'stage:c.gd');
    stage.complete();
    await pending;
    expect(controller.busy, isNull);
  });

  test('currentBranchName falls back', () async {
    FakeGitRepo(branches: const []).install(rust);
    final dev = controllerFor(base.demo, status: const GitStatus(branch: 'dev', hasUncommitted: false, isRepo: true));
    await dev.start();
    expect(dev.currentBranchName, 'dev');
    final none = controllerFor(base.demo);
    await none.start();
    expect(none.currentBranchName, '…');
  });

  test('a force push emits one status refresh', () async {
    final repo = FakeGitRepo(remotes: const [origin], aheadBehind: counts(1, 2))..install(rust);
    final controller = controllerFor(base.demo);
    await controller.start();
    final refreshes = countStatusRefreshes();
    repo.aheadBehind = counts(0, 0);
    await controller.push(force: true);
    await pumpEventQueue();
    expect(repo.calls, contains('push-force'));
    expect(refreshes(), 1);
  });

  testWidgets('auto-fetch emits a status refresh only when ahead/behind changed', (tester) async {
    final repo = FakeGitRepo(remotes: const [origin])..install(rust);
    final refreshes = countStatusRefreshes();
    final controller = GitRepoController(project: base.demo)..setAutoFetch(true);
    addTearDown(controller.dispose);
    await controller.start();
    await tester.pump();
    expect(refreshes(), 0);
    await tester.pump(gitAutoFetchInterval);
    expect(repo.calls.where((c) => c == 'fetch').length, 2);
    expect(refreshes(), 0);
    repo.aheadBehind = counts(0, 1);
    await tester.pump(gitAutoFetchInterval);
    expect(controller.aheadBehind!.behind, BigInt.one);
    expect(refreshes(), 1);
  });

  test('the watcher refresh emits a status refresh only when ahead/behind changed', () async {
    final repo = FakeGitRepo()..install(rust);
    final controller = controllerFor(base.demo);
    await controller.start();
    final refreshes = countStatusRefreshes();
    rust.emit(fakeEvent(AppEventKind.gitProjectChanged));
    await pumpEventQueue();
    expect(refreshes(), 0);
    repo.aheadBehind = counts(3, 0);
    rust.emit(fakeEvent(AppEventKind.gitProjectChanged));
    await pumpEventQueue();
    expect(controller.aheadBehind!.ahead, BigInt.from(3));
    expect(refreshes(), 1);
  });

  group('staging, branch loading and restore edge cases', () {
    test('commit decides whether to stage everything from git, not from the cached list', () async {
      final repo = FakeGitRepo(
        files: const [GitChangedFile(path: 'a.gd', status: 'M ')],
      )..install(rust);
      final controller = controllerFor(base.demo);
      await controller.start();
      repo.files = const [GitChangedFile(path: 'a.gd', status: ' M')];
      await controller.commit('msg');
      expect(repo.calls, containsAllInOrder(['stage:.', 'commit:msg']));
    });

    test('commit does not stage unmerged files, which would mark them resolved', () async {
      final repo = FakeGitRepo(
        files: const [GitChangedFile(path: 'a.gd', status: 'UU')],
      )..install(rust);
      final controller = controllerFor(base.demo);
      await controller.start();
      await controller.commit('msg');
      expect(repo.calls, isNot(contains('stage:.')));
    });

    test('an unmerged file is listed once, under Changes', () {
      const conflicted = GitChangedFile(path: 'a.gd', status: 'UU');
      expect(isStagedChange(conflicted), isFalse);
      expect(isUnstagedChange(conflicted), isTrue);
      expect(isConflictedStatus('AA'), isTrue);
      expect(isConflictedStatus('M '), isFalse);
      expect(isConflictedStatus('??'), isFalse);
    });

    test('unstaging a rename restores both paths; staging one adds only the new path', () async {
      final repo = FakeGitRepo(
        files: const [GitChangedFile(path: 'old.gd -> new.gd', status: 'RM')],
      )..install(rust);
      final controller = controllerFor(base.demo);
      await controller.start();
      await controller.unstageChange(controller.files.single);
      expect(repo.calls, containsAllInOrder(['unstage:old.gd', 'unstage:new.gd']));
      await controller.stageChange(controller.files.single);
      expect(repo.calls.where((c) => c.startsWith('stage:')), ['stage:new.gd']);
    });

    test('discarding a rename discards both paths', () async {
      final repo = FakeGitRepo(
        files: const [GitChangedFile(path: 'old.gd -> new.gd', status: 'RM')],
      )..install(rust);
      final controller = controllerFor(base.demo);
      await controller.start();
      await controller.discardChange(controller.files.single);
      expect(repo.calls, containsAllInOrder(['discard:old.gd', 'discard:new.gd']));
      controller.setSafeDiscardEnabled(true);
      await controller.discardChange(controller.files.single);
      expect(repo.calls, contains('discard-safe:old.gd,new.gd'));
    });

    test('a branch that was created but could not be switched to is still listed', () async {
      final repo = FakeGitRepo()..install(rust);
      rust.on('crateApiGitGitCreateBranch', ({required String path, required String name}) async {
        repo.branches = [...repo.branches, GitBranchInfo(name: name, isCurrent: false, hasUpstream: false)];
      });
      rust.on('crateApiGitGitSwitchBranch', ({required String path, required String name}) async => throw 'would overwrite changes');
      final controller = controllerFor(base.demo);
      await controller.start();
      await expectLater(controller.createBranch('topic'), throwsA(contains('overwrite')));
      expect(controller.branches.map((b) => b.name), contains('topic'));
      expect(controller.busy, isNull);
    });

    test('a pull that fails on conflicts still reads the merge state again', () async {
      final repo = FakeGitRepo(remotes: const [origin])..install(rust);
      rust.on('crateApiGitGitPull', ({required String path}) async {
        repo.merging = true;
        repo.conflicts = const ['a.gd'];
        throw 'CONFLICT (content): Merge conflict in a.gd';
      });
      final controller = controllerFor(base.demo);
      await controller.start();
      expect(controller.merging, isFalse);
      await expectLater(controller.pull(), throwsA(contains('CONFLICT')));
      expect(controller.merging, isTrue);
      expect(controller.conflicts, ['a.gd']);
    });

    test('a failed first load of the branches is an error, and Retry reads them again', () async {
      final repo = FakeGitRepo()..install(rust);
      var failing = true;
      rust.on('crateApiGitGitListBranches', ({required String path}) async {
        if (failing) throw 'cannot list';
        return repo.branches;
      });
      final controller = controllerFor(base.demo);
      await controller.start();
      expect(controller.branchesError, isTrue);
      expect(controller.branches, isEmpty);
      failing = false;
      await controller.retryRefs();
      expect(controller.branchesError, isFalse);
      expect(controller.branches.single.name, 'main');
    });

    test('a Restore for another project runs in that project and leaves this one alone', () async {
      final repo = FakeGitRepo()..install(rust);
      final paths = <String>[];
      rust.on('crateApiGitGitRestoreSnapshot', ({required String path, required String id}) async {
        paths.add(path);
        repo.calls.add('restore:$id');
        return <String>[];
      });
      final controller = controllerFor(base.demo);
      await controller.start();
      final restore = controller.snapshotRestorer;
      controller.switchProject(other, null);
      await pumpEventQueue();
      await restore('snap1');
      expect(paths, [base.demo.path]);
      expect(controller.busy, isNull);
    });

    test('commit to a pull request that fails before the commit goes back to the branch it started on', () async {
      final repo = FakeGitRepo(
        files: const [GitChangedFile(path: 'a.gd', status: ' M')],
        remotes: const [origin],
      )..install(rust);
      rust.on('crateApiGitGitCommit', ({required String path, required String message, required bool amend}) async => throw 'hook failed');
      final controller = controllerFor(base.demo);
      await controller.start();
      await expectLater(controller.commitToPullRequest('topic', 'msg', 'msg'), throwsA(contains('hook failed')));
      expect(repo.calls, containsAllInOrder(['create:topic', 'switch:topic', 'switch:main', 'delete:topic']));
      expect(controller.currentBranchName, 'main');
    });

    test('commit to a pull request that fails after the commit keeps the new branch and the commit', () async {
      final repo = FakeGitRepo(
        files: const [GitChangedFile(path: 'a.gd', status: ' M')],
        remotes: const [origin],
      )..install(rust);
      rust.on('crateApiGitGitBranchPublish', ({required String path, required String name}) async => throw 'permission denied');
      final controller = controllerFor(base.demo);
      await controller.start();
      var committed = false;
      await expectLater(
        controller.commitToPullRequest('topic', 'msg', 'msg', onCommitted: () => committed = true),
        throwsA(contains('permission denied')),
      );
      expect(committed, isTrue);
      expect(repo.calls, isNot(contains('delete:topic')));
      expect(controller.currentBranchName, 'topic');
    });

    test('an external change to the refs reloads branches, stashes and tags', () async {
      final repo = FakeGitRepo()..install(rust);
      final controller = controllerFor(base.demo);
      await controller.start();
      repo.branches = const [
        GitBranchInfo(name: 'main', isCurrent: false, hasUpstream: true),
        GitBranchInfo(name: 'topic', isCurrent: true, hasUpstream: false),
      ];
      repo.stashes = [GitStashEntry(index: BigInt.zero, message: 'WIP')];
      rust.emit(fakeEvent(AppEventKind.gitProjectChanged));
      rust.emit(fakeEvent(AppEventKind.gitProjectChanged));
      await Future<void>.delayed(gitRefsDebounce + const Duration(milliseconds: 200));
      await pumpEventQueue();
      expect(controller.currentBranchName, 'topic');
      expect(controller.stashes.single.message, 'WIP');
    });

    test('auto-fetch takes the operation lock', () async {
      final repo = FakeGitRepo(remotes: const [origin])..install(rust);
      final slow = Completer<String>();
      rust.on('crateApiGitGitFetch', ({required String path}) {
        repo.calls.add('fetch');
        return slow.future;
      });
      final controller = controllerFor(base.demo);
      await controller.start();
      controller.setAutoFetch(true);
      await pumpEventQueue();
      expect(controller.busy, 'auto-fetch');
      slow.complete('');
      await pumpEventQueue();
      expect(controller.busy, isNull);
    });

    test('a user operation waits for a running auto-fetch instead of being refused', () async {
      final repo = FakeGitRepo(remotes: const [origin])..install(rust);
      final slow = Completer<String>();
      rust.on('crateApiGitGitFetch', ({required String path}) {
        repo.calls.add('fetch');
        return slow.future;
      });
      final controller = controllerFor(base.demo);
      await controller.start();
      controller.setAutoFetch(true);
      await pumpEventQueue();
      expect(controller.busy, 'auto-fetch');
      var pulled = false;
      final pull = controller.pull().then((_) => pulled = true);
      await pumpEventQueue();
      expect(pulled, isFalse);
      slow.complete('');
      await pull;
      expect(repo.calls, containsAllInOrder(['fetch', 'pull']));
      expect(controller.busy, isNull);
    });

    testWidgets('a user operation is refused as busy when auto-fetch outlasts the wait', (tester) async {
      final repo = FakeGitRepo(remotes: const [origin])..install(rust);
      rust.on('crateApiGitGitFetch', ({required String path}) {
        repo.calls.add('fetch');
        return Completer<String>().future;
      });
      final controller = GitRepoController(project: base.demo);
      addTearDown(controller.dispose);
      await controller.start();
      controller.setAutoFetch(true);
      await tester.pump();
      expect(controller.busy, 'auto-fetch');
      Object? error;
      controller.pull().catchError((Object e) {
        error = e;
      });
      await tester.pump(gitAutoFetchUserWait + const Duration(seconds: 1));
      expect(error, isA<StateError>());
    });
  });
}
