import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:godothub/api/opener.dart';
import 'package:godothub/git/git_controller.dart';
import 'package:godothub/git/git_header.dart' show GitStatusBlock;
import 'package:godothub/git/git_sidebar.dart';
import 'package:godothub/logic/git_features.dart';
import 'package:godothub/logic/settings_copy.dart';
import 'package:godothub/src/rust/api/types.dart';
import 'package:godothub/src/ui_prefs.dart';
import 'package:godothub/state/settings.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../projects/project_actions_test.dart' as base;
import '../support/fake_git.dart';
import '../support/fake_rust.dart';
import '../titlebar_test.dart' show baseSettings;
import '../ui/i18n_setup.dart';

const origin = [GitRemoteInfo(name: 'origin', webUrl: 'https://github.com/me/game', repoName: 'me/game')];

const mainBranch = GitBranchInfo(name: 'main', isCurrent: true, hasUpstream: true);
const feature = GitBranchInfo(name: 'feature', isCurrent: false, hasUpstream: true);

PrInfo pr(int n, {PrState state = PrState.open, PrReview review = PrReview.none}) =>
    PrInfo(number: n, title: 'Pull $n', url: 'https://github.com/me/game/pull/$n', state: state, review: review);

ChecksSummary checks(
  CheckState state,
  int passed,
  int failed,
  int pending, [
  String url = 'https://github.com/me/game/commit/abc/checks',
]) => ChecksSummary(state: state, passed: passed, failed: failed, pending: pending, url: url);

Widget sidebar({double width = 360, double scale = 1, TextDirection direction = TextDirection.ltr, VoidCallback? onClose}) => Builder(
  builder: (context) => MediaQuery(
    data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
    child: Directionality(
      textDirection: direction,
      child: SizedBox(
        width: width,
        height: 900,
        child: GitSidebar(project: base.demo, onClose: onClose ?? () {}, onRefresh: () {}),
      ),
    ),
  ),
);

Finder get prChip => find.byKey(const ValueKey('git-pr-chip'));
Finder get checksChip => find.byKey(const ValueKey('git-checks-chip'));

int calls(FakeGitRepo repo, String prefix) => repo.calls.where((c) => c.startsWith(prefix)).length;

void main() {
  late FakeRustApi rust;
  setUpAll(() async {
    await base.loadFont('Inter', ['assets/fonts/inter-latin.ttf']);
    await base.loadFont('MapleMono', ['assets/fonts/maple-mono-nf-400.ttf', 'assets/fonts/maple-mono-nf-500.ttf']);
  });
  setUp(setUpTestI18n);
  setUp(() {
    rust = installFakeRust();
    base.rust = rust;
    UiPrefsStore.instance = UiPrefsStore(MemoryUiPrefsBackend());
    GitSidebar.lastTab = GitTab.changes;
  });
  tearDown(() => OpenerApi.debugOpenUrl = null);

  FakeGitRepo repoWithPrs() => FakeGitRepo(remotes: origin, branches: const [mainBranch, feature])
    ..pullRequests['main'] = pr(5, review: PrReview.approved)
    ..checksByRef['main'] = checks(CheckState.success, 4, 0, 0)
    ..pullRequests['feature'] = pr(12, state: PrState.draft)
    ..checksByRef['feature'] = checks(CheckState.failure, 2, 1, 0, 'https://github.com/me/game/commit/def/checks');

  Future<ProviderContainer> pump(
    WidgetTester tester,
    FakeGitRepo repo, {
    bool prStatus = true,
    double width = 360,
    double scale = 1,
    TextDirection direction = TextDirection.ltr,
    Widget? body,
  }) async {
    repo.install(rust);
    await tester.pumpWidget(const SizedBox());
    await base.pumpHost(
      tester,
      settings: copySettings(baseSettings, setupComplete: true, gitPrStatus: prStatus, gitUndo: false, gitSafeDiscard: false),
      body: body ?? sidebar(width: width, scale: scale, direction: direction),
    );
    await base.settle(tester);
    return ProviderScope.containerOf(
      tester.element(find.byType(GitSidebar).evaluate().isEmpty ? find.byType(Scaffold) : find.byType(GitSidebar)),
    );
  }

  Future<void> elapse(WidgetTester tester, Duration d) async {
    await tester.pump(d);
    await base.settle(tester, 3);
  }

  group('chip', () {
    testWidgets('branch row shows PR number and check state', (tester) async {
      GitSidebar.lastTab = GitTab.branches;
      await pump(tester, repoWithPrs());
      // the draft pull request and its failing checks sit on the feature row
      final row = find.byKey(const ValueKey('feature'));
      expect(find.descendant(of: row, matching: find.text('#12')), findsOneWidget);
      expect(find.descendant(of: row, matching: find.text('1/3')), findsOneWidget);
      // and the current branch row has its own
      final current = find.byKey(const ValueKey('main'));
      expect(find.descendant(of: current, matching: find.text('#5')), findsOneWidget);
      expect(find.descendant(of: current, matching: find.text('4/4')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await base.drainToasts(tester);
    });

    testWidgets('the header shows the current branch status', (tester) async {
      await pump(tester, repoWithPrs());
      expect(find.descendant(of: prChip, matching: find.text('#5')), findsOneWidget);
      expect(find.descendant(of: checksChip, matching: find.text('4/4')), findsOneWidget);
      expect(find.text('#12'), findsNothing, reason: 'only the current branch is in the header');
      await base.drainToasts(tester);
    });

    testWidgets('clicking the chips opens the pull request and the checks page', (tester) async {
      final opened = <String>[];
      OpenerApi.debugOpenUrl = (url) async => opened.add(url);
      await pump(tester, repoWithPrs());
      await tester.tap(prChip);
      await base.settle(tester, 2);
      await tester.tap(checksChip);
      await base.settle(tester, 2);
      expect(opened, ['https://github.com/me/game/pull/5', 'https://github.com/me/game/commit/abc/checks']);
      await base.drainToasts(tester);
    });

    testWidgets('a branch with neither a pull request nor checks shows no chip', (tester) async {
      await pump(tester, FakeGitRepo(remotes: origin));
      expect(prChip, findsNothing);
      expect(checksChip, findsNothing);
      await base.drainToasts(tester);
    });

    testWidgets('checks alone show without a pull request', (tester) async {
      final repo = FakeGitRepo(remotes: origin)..checksByRef['main'] = checks(CheckState.pending, 1, 0, 2);
      await pump(tester, repo);
      expect(prChip, findsNothing);
      expect(find.descendant(of: checksChip, matching: find.text('2/3')), findsOneWidget);
      await base.drainToasts(tester);
    });

    testWidgets('the feature off shows nothing and asks nothing', (tester) async {
      final repo = await () async {
        final r = repoWithPrs();
        await pump(tester, r, prStatus: false);
        return r;
      }();
      expect(prChip, findsNothing);
      expect(calls(repo, 'pr:'), 0);
      expect(calls(repo, 'checks:'), 0);
      await base.drainToasts(tester);
    });

    testWidgets('chips do not overflow at 280 px, 1.3x text and RTL', (tester) async {
      GitSidebar.lastTab = GitTab.branches;
      for (final (width, scale, direction) in [
        (280.0, 1.0, TextDirection.ltr),
        (280.0, 1.3, TextDirection.ltr),
        (280.0, 1.3, TextDirection.rtl),
      ]) {
        await pump(tester, repoWithPrs(), width: width, scale: scale, direction: direction);
        expect(tester.takeException(), isNull, reason: '$width $scale $direction branches');
        expect(prChip, findsWidgets);
      }
      GitSidebar.lastTab = GitTab.changes;
      await pump(tester, repoWithPrs(), width: 280, scale: 1.3, direction: TextDirection.rtl);
      expect(tester.takeException(), isNull);
      await base.drainToasts(tester);
    });
  });

  group('polling', () {
    testWidgets('asks at once, then at most once a minute', (tester) async {
      final repo = await () async {
        final r = repoWithPrs();
        await pump(tester, r);
        return r;
      }();
      expect(calls(repo, 'pr:main'), 1);
      await elapse(tester, const Duration(seconds: 50));
      expect(calls(repo, 'pr:main'), 1, reason: 'not before the minute is up');
      await elapse(tester, const Duration(seconds: 10));
      expect(calls(repo, 'pr:main'), 2);
      await base.drainToasts(tester);
    });

    testWidgets('polling stops when the sidebar closes', (tester) async {
      final repo = await () async {
        final r = repoWithPrs();
        await pump(tester, r);
        return r;
      }();
      final asked = calls(repo, 'pr:');
      expect(asked, greaterThan(0));
      await tester.pumpWidget(const SizedBox());
      await elapse(tester, const Duration(minutes: 10));
      expect(calls(repo, 'pr:'), asked);
      expect(calls(repo, 'checks:'), asked);
      expect(tester.takeException(), isNull);
    });

    testWidgets('polling stops and the chips go when the flag is turned off, and returns when it is turned on', (tester) async {
      final repo = repoWithPrs();
      final container = await pump(tester, repo);
      expect(prChip, findsOneWidget);
      var s = container.read(settingsProvider).value!;
      await container.read(settingsProvider.notifier).save(gitFeatureSet(s, GitFeature.prStatus, false));
      await base.settle(tester);
      expect(prChip, findsNothing);
      final asked = calls(repo, 'pr:');
      await elapse(tester, const Duration(minutes: 10));
      expect(calls(repo, 'pr:'), asked);

      s = container.read(settingsProvider).value!;
      await container.read(settingsProvider.notifier).save(gitFeatureSet(s, GitFeature.prStatus, true));
      await base.settle(tester);
      expect(calls(repo, 'pr:'), greaterThan(asked));
      expect(prChip, findsOneWidget);
      await base.drainToasts(tester);
    });

    testWidgets('offline hides the chip, shows no error and slows down', (tester) async {
      final repo = repoWithPrs()..prLookupFails = true;
      await pump(tester, repo);
      expect(prChip, findsNothing);
      expect(checksChip, findsNothing);
      expect(find.textContaining('offline'), findsNothing, reason: 'no error toast');
      final first = calls(repo, 'pr:main');
      expect(first, 1);
      // nothing to show: the next ask is later than the normal minute
      await elapse(tester, const Duration(seconds: 61));
      expect(calls(repo, 'pr:main'), first);
      await elapse(tester, const Duration(seconds: 60));
      expect(calls(repo, 'pr:main'), first + 1);

      // back online: the chip returns at the next ask
      repo.prLookupFails = false;
      await elapse(tester, const Duration(minutes: 5));
      expect(prChip, findsOneWidget);
      await base.drainToasts(tester);
    });

    testWidgets('a switch to another branch asks about it at once and shows its chip', (tester) async {
      GitSidebar.lastTab = GitTab.branches;
      final repo = repoWithPrs();
      await pump(tester, repo);
      await tester.tap(find.descendant(of: find.byKey(const ValueKey('feature')), matching: find.text('feature')));
      await base.settle(tester, 20);
      expect(repo.calls, contains('switch:feature'));
      expect(find.descendant(of: prChip, matching: find.text('#12')), findsWidgets);
      await base.drainToasts(tester);
    });
  });

  group('fix round 1', () {
    List<GitBranchInfo> many(int others) => [
      mainBranch,
      for (var i = 1; i <= others; i++) GitBranchInfo(name: 'b$i', isCurrent: false, hasUpstream: true),
    ];

    Set<String> asked(FakeGitRepo repo) => repo.calls.where((c) => c.startsWith('pr:')).map((c) => c.substring(3)).toSet();

    testWidgets('the chip stays after a poll that failed', (tester) async {
      final repo = repoWithPrs();
      await pump(tester, repo);
      expect(prChip, findsOneWidget);
      expect(find.descendant(of: prChip, matching: find.text('#5')), findsOneWidget);
      repo.prLookupFails = true;
      await elapse(tester, const Duration(seconds: 61));
      expect(calls(repo, 'pr:main'), 2, reason: 'it did ask again');
      expect(prChip, findsOneWidget, reason: 'a failed poll is not "there is no pull request"');
      expect(find.descendant(of: checksChip, matching: find.text('4/4')), findsOneWidget);
      expect(find.textContaining('offline'), findsNothing);
      // and when the pull request really is gone the chip goes
      repo.prLookupFails = false;
      repo.pullRequests.remove('main');
      repo.checksByRef.remove('main');
      await elapse(tester, const Duration(minutes: 5));
      expect(prChip, findsNothing);
      await base.drainToasts(tester);
    });

    testWidgets('a failed poll does not replace the data on the chip either', (tester) async {
      final repo = repoWithPrs();
      await pump(tester, repo);
      repo.prLookupFails = true;
      repo.pullRequests['main'] = pr(99);
      await elapse(tester, const Duration(minutes: 5));
      expect(find.descendant(of: prChip, matching: find.text('#5')), findsOneWidget);
      await base.drainToasts(tester);
    });

    testWidgets('nothing is asked while the window is hidden, and it picks up again when it is back', (tester) async {
      final repo = repoWithPrs();
      await pump(tester, repo);
      expect(calls(repo, 'pr:main'), 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await elapse(tester, const Duration(minutes: 3));
      expect(calls(repo, 'pr:main'), 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await elapse(tester, const Duration(seconds: 61));
      expect(calls(repo, 'pr:main'), 2);
      await base.drainToasts(tester);
    });

    testWidgets('the pause grows with each empty poll and stops growing at five minutes', (tester) async {
      final repo = repoWithPrs()..prLookupFails = true;
      await pump(tester, repo);
      // asks at 0, 2, 6, then every 5 minutes: 11 and 16 minutes (an uncapped doubling would not have asked at 11)
      var seconds = 0;
      Future<void> until(int target) async {
        while (seconds < target) {
          await elapse(tester, const Duration(seconds: 30));
          seconds += 30;
        }
      }

      await until(2 * 60 + 30);
      expect(calls(repo, 'pr:main'), 2);
      await until(6 * 60 + 30);
      expect(calls(repo, 'pr:main'), 3);
      await until(11 * 60 + 30);
      expect(calls(repo, 'pr:main'), 4);
      await until(16 * 60 + 30);
      expect(calls(repo, 'pr:main'), 5);
      expect(gitPrMaxInterval, const Duration(minutes: 5));
      await base.drainToasts(tester);
    });

    testWidgets('the current branch and at most nine others are asked about', (tester) async {
      final repo = FakeGitRepo(remotes: origin, branches: many(14));
      repo.install(rust);
      final controller = GitRepoController(project: base.demo)..setPrStatusEnabled(true);
      await controller.start();
      await base.settle(tester, 5);
      final names = asked(repo);
      expect(names, {'main', for (var i = 1; i <= 9; i++) 'b$i'});
      expect(names.length, 10);
      controller.dispose();
      await base.drainToasts(tester);
    });

    testWidgets('a branch without upstream is skipped and does not eat into the nine', (tester) async {
      final repo = FakeGitRepo(
        remotes: origin,
        branches: [
          mainBranch,
          const GitBranchInfo(name: 'local-only', isCurrent: false, hasUpstream: false),
          ...many(10).skip(1),
        ],
      );
      repo.install(rust);
      final controller = GitRepoController(project: base.demo)..setPrStatusEnabled(true);
      await controller.start();
      await base.settle(tester, 5);
      final names = asked(repo);
      expect(names, {'main', for (var i = 1; i <= 9; i++) 'b$i'});
      controller.dispose();
      await base.drainToasts(tester);
    });

    testWidgets('no more than three lookups are in flight at once', (tester) async {
      final repo = FakeGitRepo(remotes: origin, branches: many(5));
      for (final b in many(5)) {
        repo.prGates[b.name] = Completer();
      }
      repo.install(rust);
      final controller = GitRepoController(project: base.demo)..setPrStatusEnabled(true);
      await controller.start();
      await base.settle(tester, 5);
      expect(calls(repo, 'pr:'), 3);
      repo.prGates['main']!.complete();
      await base.settle(tester, 5);
      expect(calls(repo, 'pr:'), 4, reason: 'one finished, the next one starts');
      for (final g in repo.prGates.values) {
        if (!g.isCompleted) g.complete();
      }
      await base.settle(tester, 8);
      expect(asked(repo).length, 6);
      controller.dispose();
      await base.drainToasts(tester);
    });

    testWidgets('a hung network does not stall the poller for minutes', (tester) async {
      final repo = FakeGitRepo(remotes: origin, branches: many(5));
      for (final b in many(5)) {
        repo.prGates[b.name] = Completer();
      }
      repo.install(rust);
      final controller = GitRepoController(project: base.demo)..setPrStatusEnabled(true);
      await controller.start();
      await base.settle(tester, 5);
      expect(calls(repo, 'pr:'), 3);
      // nothing ever answers; after the cap the poll is given up on and tried again later, it does not wait forever
      await elapse(tester, gitPrPollTimeout + const Duration(seconds: 5));
      expect(controller.prStatusOf('main'), isNull);
      await elapse(tester, gitPrMaxInterval + const Duration(seconds: 5));
      expect(calls(repo, 'pr:'), greaterThan(3), reason: 'the next poll did start');
      for (final g in repo.prGates.values) {
        if (!g.isCompleted) g.complete();
      }
      await base.settle(tester, 5);
      controller.dispose();
      await base.drainToasts(tester);
    });

    testWidgets('a commit, push or pull asks again soon even when chips are shown', (tester) async {
      final repo = repoWithPrs();
      repo.install(rust);
      final controller = GitRepoController(project: base.demo)..setPrStatusEnabled(true);
      await controller.start();
      await base.settle(tester, 5);
      expect(controller.prStatusOf('main')?.pr?.number, 5);
      final before = calls(repo, 'pr:main');
      expect(before, 1);
      await controller.pull();
      await elapse(tester, const Duration(seconds: 5));
      expect(calls(repo, 'pr:main'), greaterThan(before), reason: 'well inside the normal minute');
      controller.dispose();
      await base.drainToasts(tester);
    });
  });

  group('stale answers', () {
    Project other() => Project(
      id: 'p2',
      name: 'Other',
      path: 'C:/games/other',
      godotVersion: '4.3',
      createdAt: '2026-01-01T00:00:00Z',
      pinned: false,
      sortOrder: 1,
      launchArguments: '',
      tags: const [],
      totalTimeSeconds: BigInt.zero,
      timeTodaySeconds: BigInt.zero,
      timeWeekSeconds: BigInt.zero,
      missing: false,
    );

    testWidgets('an answer that arrives after a project switch is discarded', (tester) async {
      final repo = FakeGitRepo(remotes: origin)..pullRequests['main'] = pr(1);
      repo.install(rust);
      final gate = repo.prGates['main'] = Completer();
      final controller = GitRepoController(project: base.demo)..setPrStatusEnabled(true);
      await controller.start();
      await base.settle(tester, 3);
      expect(calls(repo, 'pr:main'), 1, reason: 'the first lookup is waiting on the gate');

      // switch to another project whose branch has its own pull request, answered at once
      repo.prGates.remove('main');
      repo.pullRequests['main'] = pr(2);
      controller.switchProject(other(), null);
      await base.settle(tester, 5);
      expect(controller.prStatusOf('main')?.pr?.number, 2);

      // now the old project's lookup finally answers with its own, stale, pull request
      gate.complete();
      await base.settle(tester, 3);
      expect(controller.prStatusOf('main')?.pr?.number, 2);
      controller.dispose();
      await base.drainToasts(tester);
    });

    testWidgets('an answer for a branch that is no longer the current one never lands on the new one', (tester) async {
      GitSidebar.lastTab = GitTab.branches;
      final repo = repoWithPrs();
      repo.prGates['main'] = Completer();
      await pump(tester, repo);
      // main's lookup is hanging; switch to feature, whose chip comes from its own lookup
      await tester.tap(find.descendant(of: find.byKey(const ValueKey('feature')), matching: find.text('feature')));
      await base.settle(tester, 20);
      repo.prGates['main']!.complete();
      await base.settle(tester, 5);
      final header = find.byType(GitStatusBlock);
      expect(find.descendant(of: header, matching: find.text('#12')), findsOneWidget);
      expect(find.descendant(of: header, matching: find.text('#5')), findsNothing);
      await base.drainToasts(tester);
    });
  });
}
