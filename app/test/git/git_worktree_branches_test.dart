import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:godothub/git/git_actions.dart' show gitTr;
import 'package:godothub/git/git_branch_menu.dart';
import 'package:godothub/git/git_controller.dart';
import 'package:godothub/git/git_sidebar.dart';
import 'package:godothub/git/git_worktree_branches.dart';
import 'package:godothub/logic/settings_copy.dart';
import 'package:godothub/logic/worktree_paths.dart';
import 'package:godothub/src/rust/api/types.dart';
import 'package:godothub/src/ui_prefs.dart';
import 'package:godothub/state/projects.dart' show copyProject;
import 'package:godothub/ui/core/i18n.dart';
import 'package:godothub/ui/core/tooltip.dart';
import 'package:material_ui/material_ui.dart';

import '../projects/project_actions_test.dart' as base;
import '../support/fake_git.dart';
import '../support/fake_rust.dart';
import '../titlebar_test.dart' show baseSettings;
import '../ui/i18n_setup.dart';

String g(String key, [Map<String, Object?> args = const {}]) => ghTr('git:$key', args: args);

const mainBranch = GitBranchInfo(name: 'main', isCurrent: true, hasUpstream: true);
const feature = GitBranchInfo(name: 'feature', isCurrent: false, hasUpstream: true);
const solo = GitBranchInfo(name: 'solo', isCurrent: false, hasUpstream: true);
const nested = GitBranchInfo(name: 'team/login', isCurrent: false, hasUpstream: true);

const mainTree = GitWorktree(path: 'C:/games/demo', branch: 'main', head: 'a1b2c3d4e5', hasUncommitted: false, isMain: true);
const featureTree = GitWorktree(path: 'C:/games/demo-feature', branch: 'feature', head: 'f1e2d3c4b5', hasUncommitted: false, isMain: false);

Project projectAt(String id, String path, {String version = '4.3'}) {
  final p = copyProject(base.demo, path: path, godotVersion: version);
  return Project(
    id: id,
    name: p.name,
    path: p.path,
    godotVersion: p.godotVersion,
    createdAt: p.createdAt,
    lastOpened: p.lastOpened,
    category: p.category,
    pinned: p.pinned,
    sortOrder: p.sortOrder,
    launchArguments: p.launchArguments,
    tags: p.tags,
    totalTimeSeconds: p.totalTimeSeconds,
    sessionStartedAtMs: p.sessionStartedAtMs,
    timeTodaySeconds: p.timeTodaySeconds,
    timeWeekSeconds: p.timeWeekSeconds,
    missing: p.missing,
  );
}

/// What the app was asked to do, in order: project switches and launches.
final List<String> events = [];

Widget sidebar({
  Project? project,
  double width = 360,
  double scale = 1,
  TextDirection direction = TextDirection.ltr,
  bool canSwitch = true,
}) => Builder(
  builder: (context) => MediaQuery(
    data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
    child: Directionality(
      textDirection: direction,
      child: SizedBox(
        width: width,
        height: 900,
        child: GitSidebar(
          project: project ?? base.demo,
          onClose: () {},
          onRefresh: () {},
          onSwitchProject: canSwitch ? (p) async => events.add('switched:${p.path}') : null,
        ),
      ),
    ),
  ),
);

Finder get badge => find.byKey(const ValueKey('git-worktree-badge'));
Finder row(String name) => find.byKey(ValueKey(name));
Finder tooltipWith(String message) => find.byWidgetPredicate((w) => w is GhTooltip && w.message == message);

void main() {
  late FakeRustApi rust;
  TestGesture? mouse;
  final realFolderExists = worktreeFolderExists;
  setUpAll(() async {
    await base.loadFont('Inter', ['assets/fonts/inter-latin.ttf']);
    await base.loadFont('MapleMono', ['assets/fonts/maple-mono-nf-400.ttf', 'assets/fonts/maple-mono-nf-500.ttf']);
  });
  setUp(setUpTestI18n);
  setUp(() {
    rust = installFakeRust();
    base.rust = rust;
    UiPrefsStore.instance = UiPrefsStore(MemoryUiPrefsBackend());
    GitSidebar.lastTab = GitTab.branches;
    mouse = null;
    events.clear();
    worktreeFolderExists = (_) async => true;
  });
  tearDown(() => worktreeFolderExists = realFolderExists);

  FakeGitRepo repoWith({List<GitWorktree> worktrees = const [mainTree, featureTree], List<GitBranchInfo>? branches}) =>
      FakeGitRepo(branches: branches ?? const [mainBranch, feature, solo, nested], worktrees: worktrees);

  Future<FakeGitRepo> pump(
    WidgetTester tester,
    FakeGitRepo repo, {
    bool flag = true,
    Project? project,
    bool canSwitch = true,
    double width = 360,
    double scale = 1,
    TextDirection direction = TextDirection.ltr,
  }) async {
    repo.install(rust);
    await tester.pumpWidget(const SizedBox());
    await base.pumpHost(
      tester,
      settings: copySettings(baseSettings, setupComplete: true, gitWorktreeBranches: flag, gitUndo: false, gitSafeDiscard: false),
      body: sidebar(project: project, width: width, scale: scale, direction: direction, canSwitch: canSwitch),
    );
    await base.settle(tester);
    return repo;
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
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> tapAction(WidgetTester tester, String branch, String label) async {
    await hover(tester, row(branch));
    await tester.tap(find.descendant(of: row(branch), matching: find.bySemanticsLabel(label)));
    await base.settle(tester, 6);
  }

  Future<void> confirmDelete(WidgetTester tester) async {
    await tester.tap(find.text(g('delete_branch')).last);
    await base.settle(tester, 6);
  }

  group('badge', () {
    testWidgets('a branch checked out in a worktree shows a worktree badge and its path', (tester) async {
      await pump(tester, repoWith());
      expect(find.descendant(of: row('feature'), matching: badge), findsOneWidget);
      expect(tooltipWith(g('branch_in_worktree', {'path': 'C:/games/demo-feature'})), findsOneWidget);
      expect(find.descendant(of: row('solo'), matching: badge), findsNothing);
      expect(tester.takeException(), isNull);
      await base.drainToasts(tester);
    });

    testWidgets('the current branch has no badge, and a single worktree gives none', (tester) async {
      await pump(tester, repoWith());
      expect(find.descendant(of: row('main'), matching: badge), findsNothing);
      await pump(tester, repoWith(worktrees: const [mainTree]));
      expect(badge, findsNothing);
      await base.drainToasts(tester);
    });

    testWidgets('the main worktree is marked as the main one', (tester) async {
      // the open project lives in the linked worktree, so the main branch is checked out somewhere else
      final repo = repoWith(
        branches: const [
          GitBranchInfo(name: 'feature', isCurrent: true, hasUpstream: true),
          mainBranch2,
          solo,
        ],
      );
      await pump(tester, repo, project: projectAt('p1', 'C:/games/demo-feature'));
      expect(find.descendant(of: row('main'), matching: badge), findsOneWidget);
      expect(tooltipWith(g('branch_in_main_worktree', {'path': 'C:/games/demo'})), findsOneWidget);
      expect(find.descendant(of: row('feature'), matching: badge), findsNothing);
      await base.drainToasts(tester);
    });

    testWidgets('a worktree whose folder is gone is shown as missing and cannot be opened', (tester) async {
      worktreeFolderExists = (path) async => path != 'C:/games/demo-feature';
      final repo = await pump(tester, repoWith());
      expect(tooltipWith(g('branch_worktree_missing', {'path': 'C:/games/demo-feature'})), findsOneWidget);
      await hover(tester, row('feature'));
      final open = find.descendant(of: row('feature'), matching: find.bySemanticsLabel(g('worktree_folder_missing')));
      expect(open, findsOneWidget);
      await tester.tap(open, warnIfMissed: false);
      await base.settle(tester, 4);
      expect(repo.calls.where((c) => c.startsWith('wt-switch:')), isEmpty, reason: 'a missing folder is never switched to or launched');
      expect(rust.callCount('crateApiProjectsOpenProject'), 0);
      await base.drainToasts(tester);
    });

    testWidgets('the header branch menu shows the badge too', (tester) async {
      GitSidebar.lastTab = GitTab.changes;
      await pump(tester, repoWith());
      expect(badge, findsNothing);
      await tester.tap(find.byType(GitBranchMenuButton));
      await base.settle(tester, 4);
      expect(find.descendant(of: row('feature'), matching: badge), findsOneWidget);
      await base.drainToasts(tester);
    });
  });

  group('open in Godot', () {
    void launches() => rust.on('crateApiProjectsOpenProject', ({required String id, required bool editor, bool? console}) async {
      events.add('open:$id:$editor');
    });

    testWidgets("'Open in Godot' on that row launches the worktree path", (tester) async {
      final repo = await pump(tester, repoWith());
      launches();
      await tapAction(tester, 'feature', gitTr('worktree_open_editor'));
      expect(repo.calls.where((c) => c.startsWith('wt-switch:')), ['wt-switch:C:/games/demo-feature']);
      expect(events, [
        'switched:C:/games/demo-feature',
        'open:p1:true',
      ], reason: 'the library project is pointed at the worktree first, then launched in the editor with its own Godot version');
      await base.drainToasts(tester);
    });

    testWidgets('a project in a subfolder opens the same subfolder of the worktree', (tester) async {
      final repo = await pump(tester, repoWith(), project: projectAt('p1', 'C:/games/demo/game'));
      launches();
      await tapAction(tester, 'feature', gitTr('worktree_open_editor'));
      expect(repo.calls, contains('wt-switch:C:/games/demo-feature/game'));
      expect(events, ['switched:C:/games/demo-feature/game', 'open:p1:true']);
      await base.drainToasts(tester);
    });

    testWidgets('a launch error is reported, not thrown', (tester) async {
      await pump(tester, repoWith());
      rust.on(
        'crateApiProjectsOpenProject',
        ({required String id, required bool editor, bool? console}) async => throw 'Godot 4.3 is broken',
      );
      await tapAction(tester, 'feature', gitTr('worktree_open_editor'));
      expect(find.textContaining('is broken'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await base.drainToasts(tester);
    });

    testWidgets('a worktree git refuses to switch to is reported and nothing is launched', (tester) async {
      await pump(tester, repoWith());
      launches();
      rust.on(
        'crateApiGitGitWorktreeSwitch',
        ({required String path, required String worktreePath}) async => throw 'Worktree directory does not exist',
      );
      await tapAction(tester, 'feature', gitTr('worktree_open_editor'));
      expect(find.textContaining('does not exist'), findsOneWidget);
      expect(events, isEmpty);
      await base.drainToasts(tester);
    });

    testWidgets('there is no Open in Godot where the app cannot switch worktrees', (tester) async {
      await pump(tester, repoWith(), canSwitch: false);
      await hover(tester, row('feature'));
      expect(find.bySemanticsLabel(gitTr('worktree_open_editor')), findsNothing);
      expect(badge, findsOneWidget, reason: 'the badge still shows');
      await base.drainToasts(tester);
    });
  });

  group('create worktree', () {
    testWidgets("'Create worktree' from a branch row opens the existing modal prefilled with that branch", (tester) async {
      final repo = await pump(tester, repoWith());
      await tapAction(tester, 'solo', g('create_worktree_from_branch'));
      expect(find.byKey(const ValueKey('worktree-path')), findsOneWidget);
      expect(find.text('C:/games/solo'), findsOneWidget, reason: 'a sibling of the repository, named like the branch');
      expect(find.text(g('worktree_checkout_branch', {'branch': 'solo'})), findsOneWidget);
      expect(find.text(g('worktree_branch_label')), findsNothing, reason: 'the branch is fixed, there is no new-branch field');
      await tester.tap(find.text(g('add_worktree_btn')));
      await base.settle(tester, 6);
      expect(repo.worktreeAdds, [('C:/games/solo', null)], reason: 'no -b: git checks out the existing branch named like the folder');
      expect(find.text(g('worktree_created_ok')), findsOneWidget);
      await base.drainToasts(tester);
    });

    testWidgets('a folder that is not named like the branch is refused', (tester) async {
      final repo = await pump(tester, repoWith());
      await tapAction(tester, 'solo', g('create_worktree_from_branch'));
      await tester.enterText(
        find.descendant(of: find.byKey(const ValueKey('worktree-path')), matching: find.byType(EditableText)),
        'C:/games/elsewhere',
      );
      await tester.pump();
      await tester.tap(find.text(g('add_worktree_btn')));
      await base.settle(tester, 4);
      expect(find.text(g('worktree_folder_must_match', {'branch': 'solo'})), findsOneWidget);
      expect(repo.worktreeAdds, isEmpty);
      await base.drainToasts(tester);
    });

    testWidgets('there is no create action for the current branch, a checked out branch or a name with a slash', (tester) async {
      await pump(tester, repoWith());
      final create = g('create_worktree_from_branch');
      for (final name in ['main', 'feature', 'team/login']) {
        expect(
          find.descendant(of: row(name), matching: find.bySemanticsLabel(create)),
          findsNothing,
          reason: name,
        );
      }
      await hover(tester, row('solo'));
      expect(find.descendant(of: row('solo'), matching: find.bySemanticsLabel(create)), findsOneWidget);
      await base.drainToasts(tester);
    });

    test('only branch names that every system accepts as a folder name get a create action', () {
      for (final ok in ['solo', 'feature-1', 'v1.2', 'a_b']) {
        expect(branchFitsWorktreeFolder(ok), isTrue, reason: ok);
      }
      for (final bad in ['', 'team/login', r'a\b', 'a:b', 'a?b', 'a"b', 'a<b', 'a|b', 'a b', 'con', 'NUL', 'com1', 'lpt9.txt', 'dot.']) {
        expect(branchFitsWorktreeFolder(bad), isFalse, reason: bad);
      }
    });

    testWidgets('a branch named like the repository folder gets no create action, the suggested folder would be the repository', (
      tester,
    ) async {
      await pump(
        tester,
        repoWith(
          branches: const [
            mainBranch,
            GitBranchInfo(name: 'demo', isCurrent: false, hasUpstream: true),
          ],
        ),
      );
      await hover(tester, row('demo'));
      expect(find.descendant(of: row('demo'), matching: find.bySemanticsLabel(g('create_worktree_from_branch'))), findsNothing);
      await base.drainToasts(tester);
    });

    testWidgets('the modal still creates a new branch when no branch is given', (tester) async {
      GitSidebar.lastTab = GitTab.branches;
      final repo = await pump(tester, repoWith());
      await tester.tap(find.text(g('worktrees_title')));
      await base.settle(tester, 4);
      await tester.tap(find.text(g('add_worktree')).last);
      await base.settle(tester, 4);
      expect(find.text(g('worktree_branch_label')), findsOneWidget);
      await tester.tap(find.text(g('add_worktree_btn')));
      await base.settle(tester, 4);
      expect(repo.worktreeAdds.single.$2, isNull);
      expect(worktreeFolderName(repo.worktreeAdds.single.$1), isNotEmpty);
      await base.drainToasts(tester);
    });
  });

  group('refusals', () {
    testWidgets('switching to a branch checked out in another worktree explains why and does not call git', (tester) async {
      final repo = await pump(tester, repoWith());
      await tester.tap(find.descendant(of: row('feature'), matching: find.text('feature')));
      await base.settle(tester, 6);
      expect(find.text(g('switch_refused_worktree', {'branch': 'feature', 'path': 'C:/games/demo-feature'})), findsOneWidget);
      expect(repo.calls.where((c) => c.startsWith('switch:')), isEmpty);
      await base.drainToasts(tester);
    });

    testWidgets('deleting a branch checked out in another worktree explains why and does not call git', (tester) async {
      final repo = await pump(tester, repoWith());
      await tapAction(tester, 'feature', g('delete_branch'));
      await confirmDelete(tester);
      expect(find.text(g('delete_refused_worktree', {'branch': 'feature', 'path': 'C:/games/demo-feature'})), findsOneWidget);
      expect(repo.calls.where((c) => c.startsWith('delete:')), isEmpty);
      await base.drainToasts(tester);
    });

    testWidgets('a badge that went stale is checked again before refusing, and git is asked when the worktree is gone', (tester) async {
      final repo = await pump(tester, repoWith());
      expect(badge, findsOneWidget);
      // another tool moved the other worktree to a different branch
      repo.worktrees = [mainTree, GitWorktree(path: featureTree.path, branch: 'other', head: 'abc', hasUncommitted: false, isMain: false)];
      await tester.tap(find.descendant(of: row('feature'), matching: find.text('feature')));
      await base.settle(tester, 6);
      expect(repo.calls, contains('switch:feature'), reason: 'the fresh list shows the branch is free, so git is asked');
      expect(find.textContaining('is checked out in the worktree'), findsNothing);
      await base.drainToasts(tester);
    });

    testWidgets('a worktree the list missed is found on the fresh list when git refuses, in any language', (tester) async {
      final repo = await pump(tester, repoWith(worktrees: const [mainTree]));
      repo.worktrees = const [mainTree, featureTree];
      rust.on('crateApiGitGitSwitchBranch', ({required String path, required String name}) async {
        throw "fatal: 'feature' est d\u00e9j\u00e0 utilis\u00e9 par l'arbre de travail \u00e0 'C:/games/demo-feature'";
      });
      await tester.tap(find.descendant(of: row('feature'), matching: find.text('feature')));
      await base.settle(tester, 6);
      expect(find.text(g('switch_refused_worktree', {'branch': 'feature', 'path': 'C:/games/demo-feature'})), findsOneWidget);
      await base.drainToasts(tester);
    });

    testWidgets("a stale worktree list falls back to git's own message, in either wording", (tester) async {
      final repo = await pump(tester, repoWith(worktrees: const [mainTree]));
      rust
        ..on('crateApiGitGitSwitchBranch', ({required String path, required String name}) async {
          throw "fatal: 'feature' is already checked out at 'D:/elsewhere/feature'";
        })
        ..on('crateApiGitGitDeleteBranch', ({required String path, required String name}) async {
          throw "error: cannot delete branch 'solo' used by worktree at 'D:/other/solo'";
        });
      await tester.tap(find.descendant(of: row('feature'), matching: find.text('feature')));
      await base.settle(tester, 6);
      expect(find.text(g('switch_refused_worktree', {'branch': 'feature', 'path': 'D:/elsewhere/feature'})), findsOneWidget);
      await tapAction(tester, 'solo', g('delete_branch'));
      await confirmDelete(tester);
      expect(find.text(g('delete_refused_worktree', {'branch': 'solo', 'path': 'D:/other/solo'})), findsOneWidget);
      expect(repo.calls, isNot(contains('switch:feature')));
      await base.drainToasts(tester);
    });

    testWidgets('any other git error keeps its own text', (tester) async {
      await pump(tester, repoWith(worktrees: const [mainTree]));
      rust.on(
        'crateApiGitGitSwitchBranch',
        ({required String path, required String name}) async => throw 'fatal: your local changes would be overwritten',
      );
      await tester.tap(find.descendant(of: row('feature'), matching: find.text('feature')));
      await base.settle(tester, 6);
      expect(find.textContaining('would be overwritten'), findsOneWidget);
      await base.drainToasts(tester);
    });
  });

  group('flag', () {
    testWidgets('hidden when gitWorktreeBranches is off', (tester) async {
      final repo = await pump(tester, repoWith(), flag: false);
      expect(badge, findsNothing);
      await hover(tester, row('solo'));
      expect(find.bySemanticsLabel(g('create_worktree_from_branch')), findsNothing);
      await hover(tester, row('feature'));
      expect(find.bySemanticsLabel(gitTr('worktree_open_editor')), findsNothing);
      // the branch behaves as before: git is asked, and its answer is shown
      await tester.tap(find.descendant(of: row('feature'), matching: find.text('feature')));
      await base.settle(tester, 6);
      expect(repo.calls, contains('switch:feature'));
      await base.drainToasts(tester);
    });

    testWidgets('git is not asked for worktrees while the feature is off, and is asked once it is on', (tester) async {
      GitSidebar.lastTab = GitTab.changes;
      await pump(tester, repoWith(), flag: false);
      expect(rust.callCount('crateApiGitGitWorktreeList'), 0);
      await pump(tester, repoWith());
      expect(rust.callCount('crateApiGitGitWorktreeList'), greaterThan(0));
      await base.drainToasts(tester);
    });

    testWidgets('the controller forgets worktrees when the feature is turned off and loads them when it is turned on', (tester) async {
      repoWith().install(rust);
      final controller = GitRepoController(project: base.demo);
      addTearDown(controller.dispose);
      controller.setWorktreeBranchesEnabled(true);
      await controller.start();
      await tester.pump(const Duration(milliseconds: 50));
      expect(controller.worktreeOf('feature')?.path, 'C:/games/demo-feature');
      controller.setWorktreeBranchesEnabled(false);
      expect(controller.worktreeOf('feature'), isNull);
      expect(() => controller.deleteBranch('feature'), returnsNormally);
      controller.setWorktreeBranchesEnabled(true);
      await tester.pump(const Duration(milliseconds: 50));
      expect(controller.worktreeOf('feature')?.path, 'C:/games/demo-feature');
      await tester.pump(const Duration(seconds: 1));
    });
  });

  testWidgets('worktree rows do not overflow at 280 px, 1.3x text and RTL', (tester) async {
    for (final (width, scale, direction) in [
      (280.0, 1.0, TextDirection.ltr),
      (280.0, 1.3, TextDirection.ltr),
      (280.0, 1.3, TextDirection.rtl),
    ]) {
      worktreeFolderExists = (path) async => path != 'C:/games/demo-feature';
      await pump(
        tester,
        repoWith(
          branches: const [
            mainBranch,
            feature,
            solo,
            GitBranchInfo(name: 'a-very-long-feature-branch-name-for-testing', isCurrent: false, hasUpstream: false),
          ],
          worktrees: const [
            mainTree,
            featureTree,
            GitWorktree(
              path: 'C:/games/a-very-long-folder-name/a-very-long-feature-branch-name-for-testing',
              branch: 'a-very-long-feature-branch-name-for-testing',
              head: 'abc',
              hasUncommitted: true,
              isMain: false,
            ),
          ],
        ),
        width: width,
        scale: scale,
        direction: direction,
      );
      expect(tester.takeException(), isNull, reason: '$width $scale $direction');
      expect(badge, findsWidgets);
    }
    await base.drainToasts(tester);
  });
}

const mainBranch2 = GitBranchInfo(name: 'main', isCurrent: false, hasUpstream: true);
