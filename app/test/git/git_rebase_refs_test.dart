import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:godothub/git/commit_graph.dart';
import 'package:godothub/git/git_branch_menu.dart';
import 'package:godothub/git/git_branches_tab.dart';
import 'package:godothub/git/git_sidebar.dart';
import 'package:godothub/logic/settings_copy.dart';
import 'package:godothub/src/rust/api/types.dart';
import 'package:godothub/src/ui_prefs.dart';
import 'package:godothub/ui/core/button.dart';
import 'package:godothub/ui/core/i18n.dart';
import 'package:godothub/ui/feedback/confirm_dialog.dart';
import 'package:material_ui/material_ui.dart';

import '../projects/project_actions_test.dart' as base;
import '../support/fake_git.dart';
import '../support/fake_rust.dart';
import '../titlebar_test.dart' show baseSettings;
import '../ui/controls_test.dart' show host;
import '../ui/i18n_setup.dart';

const origin = [GitRemoteInfo(name: 'origin', webUrl: 'https://github.com/me/game', repoName: 'me/game')];
const branches = [
  GitBranchInfo(name: 'main', isCurrent: true, hasUpstream: true),
  GitBranchInfo(name: 'feature', isCurrent: false, hasUpstream: false),
];

String g(String key, [Map<String, Object?> args = const {}]) => ghTr('git:$key', args: args);

String full(String name) => name.padRight(40, '0');

GitLogEntry commit(String name, [List<String> parents = const []]) =>
    GitLogEntry(hash: full(name), parents: [for (final p in parents) full(p)], message: 'Commit $name', author: 'Ryko', date: '2026-11-01');

RefLabel ref(String commit, String name, RefKind kind, {bool current = false}) =>
    RefLabel(hash: full(commit), name: name, kind: kind, current: current);

Widget sidebar({double width = 360, TextDirection direction = TextDirection.ltr}) => Directionality(
  textDirection: direction,
  child: SizedBox(
    width: width,
    height: 1000,
    child: GitSidebar(project: base.demo, onClose: () {}, onRefresh: () {}),
  ),
);

Finder inTab(Finder f) => find.descendant(of: find.byType(GitBranchesTab), matching: f);

Finder get dialog => find.byType(GhConfirmDialog);

void main() {
  late FakeRustApi rust;
  TestGesture? mouse;
  setUpAll(() async {
    await base.loadFont('Inter', ['assets/fonts/inter-latin.ttf']);
    await base.loadFont('MapleMono', ['assets/fonts/maple-mono-nf-400.ttf', 'assets/fonts/maple-mono-nf-500.ttf']);
  });
  setUp(setUpTestI18n);
  setUp(() {
    rust = installFakeRust();
    base.rust = rust;
    UiPrefsStore.instance = UiPrefsStore(MemoryUiPrefsBackend());
    mouse = null;
  });

  Future<FakeGitRepo> pump(
    WidgetTester tester,
    FakeGitRepo repo, {
    GitTab tab = GitTab.branches,
    double width = 360,
    TextDirection direction = TextDirection.ltr,
  }) async {
    GitSidebar.lastTab = tab;
    repo.install(rust);
    await tester.pumpWidget(const SizedBox());
    await base.pumpHost(
      tester,
      settings: copySettings(baseSettings, setupComplete: true),
      body: sidebar(width: width, direction: direction),
    );
    await base.settle(tester);
    return repo;
  }

  Future<void> rightClick(WidgetTester tester, Finder target) async {
    final gesture = await tester.startGesture(tester.getCenter(target), kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    await gesture.up();
    await base.settle(tester, 4);
  }

  Future<void> hover(WidgetTester tester, Finder target) async {
    var gesture = mouse;
    if (gesture == null) {
      gesture = mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      addTearDown(gesture.removePointer);
    }
    await tester.pump();
    await gesture.moveTo(tester.getCenter(target));
    await tester.pump(const Duration(milliseconds: 400));
  }

  FakeGitRepo repoWith({List<GitChangedFile> files = const [], MergeResult? result}) =>
      FakeGitRepo(
          branches: branches,
          remotes: origin,
          files: files,
          commits: [
            commit('c2', ['c1']),
            commit('c1', ['c0']),
            commit('c0'),
          ],
        )
        ..refs = [
          ref('c2', 'HEAD', RefKind.head),
          ref('c2', 'main', RefKind.branch, current: true),
          ref('c1', 'feature', RefKind.branch),
          ref('c1', 'origin/main', RefKind.remote),
          ref('c0', 'v1.0', RefKind.tag),
        ]
        ..rebaseResult = result ?? const MergeResult(state: MergeState.clean, conflicts: [])
        ..rebaseProgressValue = const RebaseProgress(step: 1, total: 3, branch: 'main');

  Future<void> openRebase(WidgetTester tester) async {
    await rightClick(tester, inTab(find.text('feature')));
    await tester.tap(find.text(g('rebase_onto')).last);
    await base.settle(tester, 4);
  }

  Future<void> confirmRebase(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('git-rebase-confirm')));
    await base.settle(tester);
  }

  group('refs in the log', () {
    testWidgets('graph nodes show branch and tag chips', (tester) async {
      await tester.pumpWidget(
        host(
          CommitGraph(
            commits: [
              commit('c2', ['c1']),
              commit('c1', ['c0']),
              commit('c0'),
            ],
            refs: {
              full('c2'): [ref('c2', 'HEAD', RefKind.head), ref('c2', 'main', RefKind.branch, current: true)],
              full('c0'): [ref('c0', 'v1.0', RefKind.tag), ref('c0', 'origin/main', RefKind.remote)],
            },
          ),
        ),
      );
      expect(find.byKey(const ValueKey('git-ref:head:HEAD')), findsOneWidget);
      expect(find.byKey(const ValueKey('git-ref:branch:main')), findsOneWidget);
      expect(find.byKey(const ValueKey('git-ref:tag:v1.0')), findsOneWidget);
      expect(find.byKey(const ValueKey('git-ref:remote:origin/main')), findsOneWidget);
      expect(find.byKey(const ValueKey('git-ref:branch:feature')), findsNothing);
      expect(find.text('Commit c2'), findsOneWidget, reason: 'the message stays next to its chips');
      expect(tester.takeException(), isNull);
    });

    testWidgets('the History tab shows the labels the log reads, one chip per row at the default width', (tester) async {
      await pump(tester, repoWith(), tab: GitTab.history);
      expect(find.byKey(const ValueKey('git-ref:head:HEAD')), findsNothing, reason: 'the checked-out branch says it better');
      expect(find.byKey(const ValueKey('git-ref:branch:main')), findsOneWidget);
      expect(find.byKey(const ValueKey('git-ref:branch:feature')), findsOneWidget);
      expect(find.byKey(const ValueKey('git-ref:remote:origin/main')), findsNothing, reason: 'folded into +1');
      expect(find.text('+1'), findsOneWidget);
      expect(find.byKey(const ValueKey('git-ref:tag:v1.0')), findsOneWidget);
      expect(find.byType(CommitGraph), findsOneWidget);
    });

    testWidgets('extra labels fold into +N and a long name is cut with the whole name in the tooltip', (tester) async {
      const long = 'feature/a-really-long-branch-name-that-cannot-fit-in-a-row';
      await tester.pumpWidget(
        host(
          width: 280,
          CommitGraph(
            commits: [commit('c0')],
            refs: {
              full('c0'): [
                ref('c0', long, RefKind.branch),
                ref('c0', 'v1.0', RefKind.tag),
                ref('c0', 'v1.1', RefKind.tag),
                ref('c0', 'origin/x', RefKind.remote),
              ],
            },
          ),
        ),
      );
      expect(find.byKey(const ValueKey('git-ref-more')), findsOneWidget);
      expect(find.text('+3'), findsOneWidget, reason: 'a narrow row shows one chip and folds the rest');
      expect(find.byKey(const ValueKey('git-ref:tag:v1.1')), findsNothing, reason: 'folded');
      final chip = find.byKey(const ValueKey('git-ref:branch:$long'));
      expect(tester.getSize(chip).width, lessThanOrEqualTo(96));
      await hover(tester, chip);
      expect(find.text(g('ref_tip_branch', {'name': long})), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('chips lay out right to left too', (tester) async {
      await tester.pumpWidget(
        host(
          direction: TextDirection.rtl,
          width: 300,
          CommitGraph(
            commits: [commit('c0')],
            refs: {
              full('c0'): [ref('c0', 'main', RefKind.branch, current: true), ref('c0', 'v1.0', RefKind.tag)],
            },
          ),
        ),
      );
      final chip = tester.getTopRight(find.byKey(const ValueKey('git-ref:branch:main')));
      final message = tester.getTopRight(find.text('Commit c0'));
      expect(chip.dx, greaterThan(message.dx), reason: 'the chip sits on the start (right) side of the message');
      expect(tester.takeException(), isNull);
    });
  });

  group('rebase', () {
    testWidgets("the branch menu offers 'Rebase onto…' and rebases without auto-stash by default", (tester) async {
      final repo = await pump(tester, repoWith());
      await openRebase(tester);
      expect(find.byKey(const ValueKey('git-rebase-autostash')), findsOneWidget);
      expect(find.byKey(const ValueKey('git-rebase-dirty')), findsNothing);
      await confirmRebase(tester);
      expect(repo.calls, contains('rebase:feature:plain'));
      expect(find.text(g('rebased_ok', {'branch': 'main', 'onto': 'feature'})), findsOneWidget);
      await base.drainToasts(tester);
    });

    testWidgets('rebases from the branch popup in the header, which closes itself before the dialog opens', (tester) async {
      final repo = await pump(tester, repoWith(), tab: GitTab.changes);
      await tester.tap(find.byType(GitBranchMenuButton));
      await base.settle(tester, 4);
      await rightClick(tester, find.text('feature'));
      await tester.tap(find.text(g('rebase_onto')).last);
      await base.settle(tester, 4);
      await confirmRebase(tester);
      expect(repo.calls, contains('rebase:feature:plain'));
      await base.drainToasts(tester);
    });

    testWidgets('merges from the branch popup in the header, which closes itself before the dialog opens', (tester) async {
      final repo = await pump(tester, repoWith(), tab: GitTab.changes);
      await tester.tap(find.byType(GitBranchMenuButton));
      await base.settle(tester, 4);
      await rightClick(tester, find.text('feature'));
      await tester.tap(find.text(g('merge_into_current')).last);
      await base.settle(tester, 4);
      expect(find.byKey(const ValueKey('git-merge-confirm')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('git-merge-confirm')));
      await base.settle(tester);
      expect(repo.calls, contains('merge:feature:ff'));
      await base.drainToasts(tester);
    });

    testWidgets('the current branch has no rebase entry', (tester) async {
      await pump(tester, repoWith());
      await rightClick(tester, inTab(find.text('main')));
      expect(find.text(g('rebase_onto')), findsNothing);
    });

    testWidgets('rebase is refused with local uncommitted changes unless auto-stash is chosen', (tester) async {
      final repo = await pump(
        tester,
        repoWith(
          files: const [GitChangedFile(path: 'player.gd', status: ' M')],
        ),
      );
      await openRebase(tester);
      expect(find.byKey(const ValueKey('git-rebase-dirty')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('git-rebase-confirm')));
      await base.settle(tester);
      expect(repo.calls.where((c) => c.startsWith('rebase:')), isEmpty, reason: 'the button is off until auto-stash is ticked');
      expect(find.byKey(const ValueKey('git-rebase-dirty')), findsOneWidget, reason: 'the dialog is still open');

      await tester.tap(find.byKey(const ValueKey('git-rebase-autostash')));
      await tester.pump();
      await confirmRebase(tester);
      expect(repo.calls, contains('rebase:feature:autostash'));
      await base.drainToasts(tester);
    });

    testWidgets('untracked files do not count as uncommitted changes', (tester) async {
      final repo = await pump(
        tester,
        repoWith(
          files: const [GitChangedFile(path: 'new.gd', status: '??')],
        ),
      );
      await openRebase(tester);
      expect(find.byKey(const ValueKey('git-rebase-dirty')), findsNothing);
      await confirmRebase(tester);
      expect(repo.calls, contains('rebase:feature:plain'));
      await base.drainToasts(tester);
    });

    testWidgets("a refusal from git is shown and leaves no rebase banner", (tester) async {
      final repo = await pump(tester, repoWith());
      repo.rebaseError = 'You have uncommitted changes. Commit or stash them first.';
      await openRebase(tester);
      await confirmRebase(tester);
      expect(find.text('You have uncommitted changes. Commit or stash them first.'), findsOneWidget);
      expect(find.byKey(const ValueKey('git-operation-abort')), findsNothing);
      await base.drainToasts(tester);
    });

    testWidgets('an auto-stash that conflicts after the rebase finished says the stash is kept, not "resolve in the banner"', (
      tester,
    ) async {
      final repo = await pump(
        tester,
        repoWith(
          files: const [GitChangedFile(path: 'player.gd', status: ' M')],
          result: const MergeResult(state: MergeState.conflicts, conflicts: ['player.gd']),
        ),
      );
      repo.rebaseStashConflict = true;
      await openRebase(tester);
      await tester.tap(find.byKey(const ValueKey('git-rebase-autostash')));
      await tester.pump();
      await confirmRebase(tester);
      expect(find.text(g('rebase_stash_conflict', {'count': 1})), findsOneWidget);
      expect(find.text(g('rebase_conflicts_found', {'count': 1})), findsNothing);
      expect(find.byKey(const ValueKey('git-operation-abort')), findsNothing, reason: 'nothing is left rebasing');
      await base.drainToasts(tester);
    });

    testWidgets('an up to date branch says so', (tester) async {
      await pump(
        tester,
        repoWith(
          result: const MergeResult(state: MergeState.upToDate, conflicts: []),
        ),
      );
      await openRebase(tester);
      await confirmRebase(tester);
      expect(find.text(g('rebase_up_to_date', {'branch': 'main', 'onto': 'feature'})), findsOneWidget);
      await base.drainToasts(tester);
    });

    testWidgets('cancelling the dialog rebases nothing', (tester) async {
      final repo = await pump(tester, repoWith());
      await openRebase(tester);
      await tester.tap(find.text(ghTr('cancel')).last);
      await base.settle(tester);
      expect(repo.calls.where((c) => c.startsWith('rebase:')), isEmpty);
    });
  });

  group('rebase banner', () {
    Future<FakeGitRepo> conflicted(WidgetTester tester) async {
      final repo = await pump(
        tester,
        repoWith(
          result: const MergeResult(state: MergeState.conflicts, conflicts: ['scene.tscn']),
        ),
      );
      await openRebase(tester);
      await confirmRebase(tester);
      await base.drainToasts(tester);
      return repo;
    }

    testWidgets('rebase conflict puts the repo in rebasing state shown by the banner and abort restores', (tester) async {
      final repo = await conflicted(tester);
      expect(repo.operation, OperationState.rebasing);
      expect(
        find.text(g('rebase_progress', {'branch': 'main', 'onto': 'feature', 'step': 1, 'total': 3})),
        findsOneWidget,
        reason: 'the banner names the branch, what it goes onto and the step',
      );
      expect(find.text('scene.tscn'), findsWidgets);
      expect(find.byKey(const ValueKey('git-operation-continue')), findsOneWidget);
      expect(find.byKey(const ValueKey('git-operation-skip')), findsOneWidget);
      expect(find.byKey(const ValueKey('git-operation-abort')), findsOneWidget);
      await rightClick(tester, inTab(find.text('feature')));
      expect(find.text(g('rebase_onto')), findsNothing, reason: 'no second rebase while one is open');

      await tester.tapAt(const Offset(5, 5));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('git-operation-abort')));
      await base.settle(tester);
      expect(dialog, findsOneWidget);
      await tester.tap(find.descendant(of: dialog, matching: find.text(g('abort_rebase'))));
      await base.settle(tester);
      expect(repo.calls, contains('operation-abort'));
      expect(repo.operation, isNull);
      expect(find.byKey(const ValueKey('git-operation-abort')), findsNothing, reason: 'the banner is gone');
      await base.drainToasts(tester);
    });

    testWidgets('Continue waits for the conflicts, then finishes the rebase', (tester) async {
      final repo = await conflicted(tester);
      final continueButton = tester.widget<GhButton>(find.byKey(const ValueKey('git-operation-continue')));
      expect(continueButton.onPressed, isNull);
      repo.conflicts = [];
      await tester.tap(find.text(g('i_resolved')));
      await base.settle(tester);
      await base.drainToasts(tester);
      await tester.tap(find.byKey(const ValueKey('git-operation-continue')));
      await base.settle(tester);
      expect(repo.calls, contains('operation-continue'));
      expect(find.text(g('rebase_continued')), findsOneWidget);
      expect(find.byKey(const ValueKey('git-operation-abort')), findsNothing);
      await base.drainToasts(tester);
    });

    testWidgets('Skip drops the commit and goes on', (tester) async {
      final repo = await conflicted(tester);
      await tester.tap(find.byKey(const ValueKey('git-operation-skip')));
      await base.settle(tester);
      expect(repo.calls, contains('rebase-skip'));
      expect(find.byKey(const ValueKey('git-operation-abort')), findsNothing);
      await base.drainToasts(tester);
    });

    testWidgets('a rebase started elsewhere is named without a target', (tester) async {
      final repo = repoWith()
        ..operation = OperationState.rebasing
        ..merging = true
        ..conflicts = ['a.gd'];
      await pump(tester, repo);
      expect(find.text(g('rebase_progress_plain', {'branch': 'main', 'step': 1, 'total': 3})), findsOneWidget);
    });

    testWidgets('empty progress from git falls back to the plain title', (tester) async {
      final repo = repoWith()
        ..operation = OperationState.rebasing
        ..merging = true
        ..rebaseProgressValue = const RebaseProgress(step: 0, total: 0, branch: '')
        ..conflicts = ['a.gd'];
      await pump(tester, repo);
      expect(find.text(g('rebase_in_progress')), findsOneWidget);
    });

    testWidgets('a rebase with no progress known falls back to the plain title and fits a narrow RTL sidebar', (tester) async {
      final repo = repoWith()
        ..operation = OperationState.rebasing
        ..merging = true
        ..rebaseProgressValue = null
        ..conflicts = ['a.gd'];
      await pump(tester, repo, width: 280, direction: TextDirection.rtl);
      expect(find.text(g('rebase_in_progress')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('during a rebase Use ours keeps your own commit, which git calls theirs', (tester) async {
      final repo = repoWith()
        ..operation = OperationState.rebasing
        ..merging = true
        ..conflicts = ['a.gd'];
      await pump(tester, repo);
      await tester.tap(find.text(g('use_ours')));
      await base.settle(tester, 4);
      expect(repo.calls, contains('theirs:a.gd'));
      expect(repo.calls, isNot(contains('ours:a.gd')));
      await base.drainToasts(tester);
      await tester.tap(find.text(g('use_theirs')));
      await base.settle(tester, 4);
      expect(repo.calls, contains('ours:a.gd'));
      await base.drainToasts(tester);
    });

    testWidgets('a merge says what to do once every conflict is resolved', (tester) async {
      final repo = repoWith()
        ..operation = OperationState.merging
        ..merging = true
        ..conflicts = [];
      await pump(tester, repo);
      expect(find.byKey(const ValueKey('git-merge-resolved-hint')), findsOneWidget);
    });
  });
}
