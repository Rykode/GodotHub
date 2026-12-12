import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:godothub/api/events.dart';
import 'package:godothub/design/design.dart';
import 'package:godothub/git/commit_graph.dart';
import 'package:godothub/logic/git_features.dart';
import 'package:godothub/logic/settings_copy.dart';
import 'package:godothub/state/settings.dart';
import 'package:godothub/git/git_branch_menu.dart';
import 'package:godothub/git/git_branches_tab.dart';
import 'package:godothub/git/git_changes_tab.dart';
import 'package:godothub/git/git_commit_bar.dart';
import 'package:godothub/git/git_history_tab.dart';
import 'package:godothub/git/git_sidebar.dart';
import 'package:godothub/git/git_worktrees.dart';
import 'package:godothub/modals/commit_details_modal.dart';
import 'package:godothub/git/git_diff_pane.dart';
import 'package:godothub/modals/diff_viewer_modal.dart';
import 'package:godothub/modals/protected_branch_modal.dart';
import 'package:godothub/shell/git_sidebar_overlay.dart';
import 'package:godothub/src/rust/api/types.dart';
import 'package:godothub/src/ui_prefs.dart';
import 'package:godothub/ui/controls/checkbox.dart';
import 'package:godothub/ui/feedback/confirm_dialog.dart';
import 'package:godothub/ui/core/interaction.dart';
import 'package:godothub/ui/core/i18n.dart';
import 'package:godothub/ui/reusables/card_kit.dart';
import 'package:godothub/ui/reusables/modal_kit.dart';
import 'package:godothub/ui/reusables/state_panel.dart';

import '../projects/project_actions_test.dart' as base;
import '../support/fake_git.dart';
import '../support/fake_rust.dart';
import '../titlebar_test.dart' show baseSettings;
import '../ui/i18n_setup.dart';

const origin = [GitRemoteInfo(name: 'origin', webUrl: 'https://github.com/me/game', repoName: 'me/game')];

String g(String key) => ghTr('git:$key');

GitAheadBehind ab(int ahead, int behind) => GitAheadBehind(ahead: BigInt.from(ahead), behind: BigInt.from(behind));

GitLogEntry commit(int i) => GitLogEntry(
  hash: 'c$i'.padRight(40, '0'),
  parents: [if (i > 0) 'c${i - 1}'.padRight(40, '0')],
  message: 'Commit $i',
  author: 'Ryko',
  date: '2026-11-0${i % 9 + 1}',
);

Finder get syncFinder => find.byKey(const ValueKey('git-sync-button'));

GhPressable syncButton(WidgetTester tester) => tester.widget<GhPressable>(syncFinder);

/// The ahead (up) or behind count shown inside the Sync button.
Finder syncCount(bool up, int count) =>
    find.descendant(of: find.byKey(ValueKey(up ? 'git-sync-ahead' : 'git-sync-behind')), matching: find.text('$count'));

Finder tab(GitTab tab) => find.byKey(ValueKey('git-tab-${tab.name}'));

GitLogEntry named(String hash, String message, String author, [List<String> parents = const []]) => GitLogEntry(
  hash: hash.padRight(40, '0'),
  parents: [for (final p in parents) p.padRight(40, '0')],
  message: message,
  author: author,
  date: '2026-11-01',
);

Finder get historySearch => find.descendant(of: find.byKey(const ValueKey('git-history-search')), matching: find.byType(TextField));

Finder graphNode(String hash) => find.descendant(
  of: find.byKey(ValueKey(hash.padRight(40, '0'))),
  matching: find.byWidgetPredicate((w) => w is CustomPaint && w.painter is RowGraphPainter),
);

Finder get commitField => find.descendant(of: find.byKey(const ValueKey('git-commit-message')), matching: find.byType(TextField));

Finder get filterField => find.descendant(of: find.byKey(const ValueKey('git-changes-filter')), matching: find.byType(TextField));

GhBusyButton commitButton(WidgetTester tester) =>
    tester.widget<GhBusyButton>(find.descendant(of: find.byKey(const ValueKey('git-commit-button')), matching: find.byType(GhBusyButton)));

Finder labeled(String label) => find.byWidgetPredicate((w) => w is Semantics && w.properties.label == label).first;

Future<void> hover(WidgetTester tester, Finder target) async {
  final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await gesture.addPointer(location: Offset.zero);
  addTearDown(gesture.removePointer);
  await tester.pump();
  await gesture.moveTo(tester.getCenter(target));
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> commitWithKeyboard(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.enter);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
}

Widget sidebar({
  double width = 360,
  double scale = 1,
  TextDirection direction = TextDirection.ltr,
  GitSidebarLayout layout = const GitSidebarLayout(),
}) => Builder(
  builder: (context) => MediaQuery(
    data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
    child: Directionality(
      textDirection: direction,
      child: SizedBox(
        width: width,
        height: 1000,
        child: GitSidebar(project: base.demo, onClose: () {}, onRefresh: () {}, layout: layout),
      ),
    ),
  ),
);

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

  Future<FakeGitRepo> pump(
    WidgetTester tester,
    FakeGitRepo repo, {
    double width = 360,
    double scale = 1,
    TextDirection direction = TextDirection.ltr,
    GitSidebarLayout layout = const GitSidebarLayout(),
    bool safeDiscard = true,
  }) async {
    repo.install(rust);
    await tester.pumpWidget(const SizedBox());
    await base.pumpHost(
      tester,
      settings: copySettings(baseSettings, setupComplete: true, projectTodosEnabled: true, gitSafeDiscard: safeDiscard),
      body: sidebar(width: width, scale: scale, direction: direction, layout: layout),
    );
    await base.settle(tester);
    return repo;
  }

  group('git sidebar header and status', () {
    testWidgets('the sync button carries the ahead and behind counts', (tester) async {
      await pump(tester, FakeGitRepo(remotes: origin, aheadBehind: ab(2, 1)));
      expect(find.descendant(of: syncFinder, matching: find.text(g('sync'))), findsOneWidget);
      expect(find.descendant(of: syncFinder, matching: syncCount(true, 2)), findsOneWidget);
      expect(find.descendant(of: syncFinder, matching: syncCount(false, 1)), findsOneWidget);
      expect(find.byType(GhBadge), findsNWidgets(GitTab.values.length));
      expect(find.text('main'), findsOneWidget);

      final label = tester.getCenter(find.byKey(const ValueKey('git-sync-label'))).dy;
      for (final part in [
        syncCount(true, 2),
        syncCount(false, 1),
        find.descendant(of: find.byKey(const ValueKey('git-sync-ahead')), matching: find.byType(GhIcon)),
        find.descendant(of: find.byKey(const ValueKey('git-sync-behind')), matching: find.byType(GhIcon)),
      ]) {
        expect(tester.getCenter(part).dy, moreOrLessEquals(label, epsilon: 1));
      }
      final labelStyle = tester.widget<Text>(find.byKey(const ValueKey('git-sync-label'))).style!;
      final countStyle = tester.widget<Text>(syncCount(true, 2)).style!;
      expect(countStyle.fontFamily, labelStyle.fontFamily);
      expect(countStyle.fontSize, labelStyle.fontSize);
      expect(countStyle.fontWeight, labelStyle.fontWeight);
    });

    testWidgets('a narrow sidebar gives Sync its own line instead of cutting the label', (tester) async {
      await pump(
        tester,
        FakeGitRepo(
          remotes: origin,
          branches: const [GitBranchInfo(name: 'feature/very-long-name-for-the-boss-fight', isCurrent: true, hasUpstream: true)],
          aheadBehind: ab(12, 3),
        ),
        width: 280,
        scale: 1.3,
        direction: TextDirection.rtl,
      );
      expect(tester.takeException(), isNull);
      final label = tester.renderObject<RenderParagraph>(
        find.descendant(of: find.byKey(const ValueKey('git-sync-label')), matching: find.byType(RichText)),
      );
      expect(label.didExceedMaxLines, isFalse);
      expect(syncCount(true, 12), findsOneWidget);
      expect(syncCount(false, 3), findsOneWidget);
      expect(
        tester.getTopLeft(syncFinder).dy,
        greaterThan(tester.getBottomLeft(find.text('feature/very-long-name-for-the-boss-fight')).dy),
      );
      expect(find.byKey(const ValueKey('git-sync-menu')), findsOneWidget);

      await pump(tester, FakeGitRepo(remotes: origin, aheadBehind: ab(2, 1)), width: 360);
      expect(
        tester.getCenter(syncFinder).dy,
        moreOrLessEquals(tester.getCenter(find.text('main')).dy, epsilon: 1),
        reason: 'Sync shares the branch row when it fits',
      );
    });

    testWidgets('sync button follows state', (tester) async {
      for (final (a, b) in [(2, 0), (0, 1), (0, 0), (2, 1)]) {
        final repo = await pump(tester, FakeGitRepo(remotes: origin, aheadBehind: ab(a, b)));
        expect(
          find.descendant(of: syncFinder, matching: find.text(g('sync'))),
          findsOneWidget,
          reason: '$a/$b',
        );
        expect(syncCount(true, a), a > 0 ? findsOneWidget : findsNothing);
        expect(syncCount(false, b), b > 0 ? findsOneWidget : findsNothing);
        await tester.tap(syncFinder);
        await base.settle(tester);
        expect(repo.calls, containsAllInOrder(['pull', 'push']), reason: '$a/$b');
        expect(repo.calls.indexOf('pull'), lessThan(repo.calls.indexOf('push')));
        await base.drainToasts(tester);
      }

      await pump(
        tester,
        FakeGitRepo(
          remotes: origin,
          branches: const [GitBranchInfo(name: 'main', isCurrent: true, hasUpstream: false)],
        ),
      );
      expect(find.descendant(of: syncFinder, matching: find.text(g('publish_branch'))), findsOneWidget);

      await pump(tester, FakeGitRepo());
      expect(find.descendant(of: syncFinder, matching: find.text(g('sync'))), findsOneWidget);
      expect(syncButton(tester).onPressed, isNull);
    });

    testWidgets('the sync menu still runs single actions', (tester) async {
      final repo = await pump(tester, FakeGitRepo(remotes: origin, aheadBehind: ab(2, 1)));
      for (final (key, call) in [('pull', 'pull'), ('push', 'push')]) {
        repo.calls.clear();
        await tester.tap(find.byKey(const ValueKey('git-sync-menu')));
        await base.settle(tester, 4);
        await tester.tap(find.text(g(key)).last);
        await base.settle(tester);
        expect(repo.calls, contains(call));
        expect(repo.calls, isNot(contains(call == 'pull' ? 'push' : 'pull')));
        await base.drainToasts(tester);
      }
    });

    testWidgets('an unpublished branch offers to publish it', (tester) async {
      final repo = await pump(
        tester,
        FakeGitRepo(
          remotes: origin,
          branches: const [GitBranchInfo(name: 'main', isCurrent: true, hasUpstream: false)],
        ),
      );
      await tester.tap(find.bySemanticsLabel(g('publish_branch')));
      await base.settle(tester);
      expect(repo.calls, contains('publish:main'));
      await base.drainToasts(tester);
    });

    testWidgets('the sync menu runs a fetch', (tester) async {
      final repo = await pump(tester, FakeGitRepo(remotes: origin));
      expect(syncFinder, findsOneWidget);
      final menu = find.byKey(const ValueKey('git-sync-menu'));
      expect(menu, findsOneWidget);
      expect(tester.widget<GhPressable>(menu).onPressed, isNotNull);
      expect(tester.getTopLeft(menu).dx, greaterThan(tester.getTopRight(syncFinder).dx));
      expect(tester.getSize(menu).width, tester.getSize(menu).height);
      expect(tester.getSize(menu).height, tester.getSize(syncFinder).height);
      await tester.tap(find.byKey(const ValueKey('git-sync-menu')));
      await base.settle(tester, 4);
      for (final key in ['pull', 'push', 'fetch', 'force_push']) {
        expect(find.text(g(key)), findsWidgets, reason: key);
      }
      expect(find.text(g('auto_fetch_label')), findsOneWidget);
      await tester.tap(find.text(g('fetch')).last);
      await base.settle(tester);
      expect(repo.calls, contains('fetch'));
      await base.drainToasts(tester);
    });

    testWidgets('long branch names keep their text', (tester) async {
      const name = 'feature/very-long-name-for-the-boss-fight-rework-2026';
      await pump(
        tester,
        FakeGitRepo(
          remotes: origin,
          branches: const [GitBranchInfo(name: name, isCurrent: true, hasUpstream: true)],
          aheadBehind: ab(2, 1),
        ),
        width: 280,
        scale: 1.3,
      );
      expect(tester.takeException(), isNull);
      final text = tester.widget<Text>(find.text(name));
      expect(text.overflow, TextOverflow.ellipsis);
      expect(syncCount(true, 2), findsOneWidget);
      expect(syncCount(false, 1), findsOneWidget);
    });

    testWidgets('an unpublished long branch fits a narrow right-to-left sidebar', (tester) async {
      const name = 'feature/very-long-name-for-the-boss-fight-rework-2026';
      await pump(
        tester,
        FakeGitRepo(
          remotes: origin,
          branches: const [GitBranchInfo(name: name, isCurrent: true, hasUpstream: false)],
          aheadBehind: ab(12, 3),
        ),
        width: 280,
        scale: 1.3,
        direction: TextDirection.rtl,
      );
      expect(tester.takeException(), isNull);
      expect(find.text(name), findsOneWidget);
      expect(find.descendant(of: syncFinder, matching: find.text(g('publish_branch'))), findsOneWidget);
    });

    testWidgets('sync is disabled and shows progress while an operation runs', (tester) async {
      final release = Completer<void>();
      final repo = FakeGitRepo(remotes: origin);
      repo.install(rust);
      rust.on('crateApiGitGitPull', ({required String path}) async {
        repo.calls.add('pull');
        await release.future;
        return '';
      });
      await tester.pumpWidget(const SizedBox());
      await base.pumpHost(tester, body: sidebar());
      await base.settle(tester);
      expect(find.descendant(of: syncFinder, matching: find.text(g('sync'))), findsOneWidget);
      await tester.tap(syncFinder);
      await tester.pump();
      expect(find.descendant(of: syncFinder, matching: find.text(ghTr('syncing'))), findsOneWidget);
      expect(syncButton(tester).onPressed, isNull);
      expect(tester.widget<GhPressable>(find.byKey(const ValueKey('git-sync-menu'))).onPressed, isNull);
      release.complete();
      await base.settle(tester);
      expect(repo.calls, containsAllInOrder(['pull', 'push']));
      await base.drainToasts(tester);
    });

    testWidgets('merge banner appears only while merging and aborts', (tester) async {
      await pump(tester, FakeGitRepo());
      expect(find.text(g('merge_in_progress')), findsNothing);

      final repo = await pump(tester, FakeGitRepo(merging: true, conflicts: const ['scene.tscn']));
      expect(find.text(g('merge_in_progress')), findsOneWidget);
      expect(find.text('scene.tscn'), findsOneWidget);
      await tester.tap(find.text(g('use_theirs')));
      await base.settle(tester);
      expect(repo.calls, contains('theirs:scene.tscn'));
      await base.drainToasts(tester);
      await tester.tap(find.text(g('abort_merge')));
      await base.settle(tester, 4);
      await tester.tap(find.descendant(of: find.byType(GhConfirmDialog), matching: find.text(g('abort_merge'))));
      await base.settle(tester);
      expect(repo.calls, contains('abort-merge'));
      await base.drainToasts(tester);
    });

    testWidgets('more menu opens the accounts modal', (tester) async {
      await pump(
        tester,
        FakeGitRepo(
          auth: const GitAuthState(
            github: GitAccountInfo(username: 'ryko'),
            pats: [],
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('git-more-menu')));
      await base.settle(tester, 4);
      await tester.tap(find.text(g('auth_connected_accounts')));
      await base.settle(tester, 4);
      expect(find.text(g('auth_connected_accounts').toUpperCase()), findsOneWidget);
      expect(find.text('@ryko'), findsOneWidget);
    });

    testWidgets('fetch automatically is a visible toggle, not a sync menu item', (tester) async {
      await pump(tester, FakeGitRepo(remotes: origin));
      final toggle = find.byKey(const ValueKey('git-auto-fetch'));
      expect(toggle, findsOneWidget);
      expect(tester.widget<GhCheckbox>(toggle).checked, isFalse);
      expect(tester.widget<GhCheckbox>(toggle).disabled, isFalse);
      await tester.tap(toggle);
      await base.settle(tester);
      expect(tester.widget<GhCheckbox>(toggle).checked, isTrue);
      await tester.tap(find.byKey(const ValueKey('git-sync-menu')));
      await base.settle(tester, 4);
      expect(find.text(g('force_push')), findsOneWidget);
      expect(find.text(g('auto_fetch_label')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await base.settle(tester, 4);
      await tester.tap(toggle);
      await base.settle(tester);
      expect(tester.widget<GhCheckbox>(toggle).checked, isFalse);
      await base.drainToasts(tester);
    });

    group('the Git settings switches drive the sidebar', () {
      AppSettings withAutoFetch(bool on) => copySettings(baseSettings, setupComplete: true, gitAutoFetch: on);

      Future<ProviderContainer> pumpWith(WidgetTester tester, FakeGitRepo repo, AppSettings settings, {Widget? extra}) async {
        repo.install(rust);
        await tester.pumpWidget(const SizedBox());
        await base.pumpHost(
          tester,
          settings: settings,
          body: Column(
            children: [
              ?extra,
              Expanded(child: sidebar()),
            ],
          ),
        );
        await base.settle(tester);
        return ProviderScope.containerOf(tester.element(find.byType(GitSidebar)));
      }

      int fetches(FakeGitRepo repo) => repo.calls.where((c) => c == 'fetch').length;

      testWidgets('auto-fetch on in settings fetches at once and shows the toggle checked', (tester) async {
        final repo = FakeGitRepo(remotes: origin);
        await pumpWith(tester, repo, withAutoFetch(true));
        expect(fetches(repo), 1);
        expect(tester.widget<GhCheckbox>(find.byKey(const ValueKey('git-auto-fetch'))).checked, isTrue);
        await tester.pump(gitAutoFetchInterval);
        expect(fetches(repo), 2);
        await base.drainToasts(tester);
      });

      testWidgets('turning auto-fetch off in settings stops the background fetch and unchecks the toggle', (tester) async {
        final repo = FakeGitRepo(remotes: origin);
        final container = await pumpWith(tester, repo, withAutoFetch(true));
        expect(fetches(repo), 1);
        final toggle = find.byKey(const ValueKey('git-auto-fetch'));
        expect(tester.widget<GhCheckbox>(toggle).checked, isTrue);

        await container.read(settingsProvider.notifier).save(withAutoFetch(false));
        await base.settle(tester);
        expect(tester.widget<GhCheckbox>(toggle).checked, isFalse);
        await tester.pump(gitAutoFetchInterval * 3);
        expect(fetches(repo), 1);
        expect(tester.takeException(), isNull);

        await container.read(settingsProvider.notifier).save(withAutoFetch(true));
        await base.settle(tester);
        expect(tester.widget<GhCheckbox>(toggle).checked, isTrue);
        expect(fetches(repo), 2);
        await base.drainToasts(tester);
      });

      testWidgets('the sidebar toggle writes the same setting the Git category edits', (tester) async {
        final repo = FakeGitRepo(remotes: origin);
        final container = await pumpWith(tester, repo, withAutoFetch(false));
        expect(fetches(repo), 0);
        await tester.tap(find.byKey(const ValueKey('git-auto-fetch')));
        await base.settle(tester);
        expect(container.read(settingsProvider).value!.gitAutoFetch, isTrue);
        expect(fetches(repo), 1);
        await base.drainToasts(tester);
      });

      testWidgets('GitSidebar.featureOn follows the setting and a switch flipped while the sidebar is open does not throw', (tester) async {
        final repo = FakeGitRepo(remotes: origin);
        final seen = <bool>[];
        final container = await pumpWith(
          tester,
          repo,
          copySettings(baseSettings, setupComplete: true, gitUndo: true),
          extra: Consumer(
            builder: (context, ref, _) {
              final on = GitSidebar.featureOn(ref, GitFeature.undo);
              seen.add(on);
              return on ? const Text('undo-ui') : const SizedBox();
            },
          ),
        );
        expect(find.text('undo-ui'), findsOneWidget);
        final s = container.read(settingsProvider).value!;
        await container.read(settingsProvider.notifier).save(gitFeatureSet(s, GitFeature.undo, false));
        await base.settle(tester);
        expect(find.text('undo-ui'), findsNothing);
        expect(tester.takeException(), isNull);
        expect(seen.last, isFalse);
        await base.drainToasts(tester);
      });
    });

    testWidgets('the status block names the repository', (tester) async {
      await pump(tester, FakeGitRepo(remotes: origin));
      expect(find.text('me/game'), findsOneWidget);
      expect(find.text('origin'), findsNothing);
    });

    testWidgets('a failed push shows the git error and no success toast', (tester) async {
      final repo = await pump(tester, FakeGitRepo(remotes: origin, aheadBehind: ab(1, 0))..pushError = 'rejected: fetch first');
      await tester.tap(syncFinder);
      await base.settle(tester);
      expect(find.textContaining('rejected: fetch first'), findsOneWidget);
      expect(find.text(g('synced_ok')), findsNothing);
      expect(repo.calls, contains('pull'));
      expect(repo.calls, isNot(contains('push')));
      expect(find.descendant(of: syncFinder, matching: find.text(g('sync'))), findsOneWidget);
      expect(syncButton(tester).onPressed, isNotNull);
      await base.drainToasts(tester);
    });
  });

  group('git sidebar tabs and changes', () {
    testWidgets('tabs switch between changes history and branches', (tester) async {
      await pump(
        tester,
        FakeGitRepo(
          files: FakeGitRepo.manyFiles(5),
          commits: [for (var i = 7; i >= 0; i--) commit(i)],
          branches: const [
            GitBranchInfo(name: 'main', isCurrent: true, hasUpstream: true),
            GitBranchInfo(name: 'dev', isCurrent: false, hasUpstream: true),
            GitBranchInfo(name: 'old', isCurrent: false, hasUpstream: false),
          ],
        ),
      );
      expect(find.descendant(of: tab(GitTab.changes), matching: find.text('5')), findsOneWidget);
      expect(find.descendant(of: tab(GitTab.history), matching: find.text('8')), findsOneWidget);
      expect(find.descendant(of: tab(GitTab.branches), matching: find.text('3')), findsOneWidget);
      expect(find.descendant(of: tab(GitTab.branches), matching: find.text(g('branches_title'))), findsOneWidget);
      expect(find.byType(GitChangesTab), findsOneWidget);
      expect(find.byType(GitCommitBar), findsOneWidget);

      await tester.tap(tab(GitTab.history));
      await base.settle(tester, 4);
      expect(find.byType(CommitGraph), findsOneWidget);
      expect(find.byType(GitChangesTab), findsNothing);
      expect(find.byType(GitCommitBar), findsNothing);

      await tester.tap(tab(GitTab.branches));
      await base.settle(tester, 4);
      expect(find.byType(GitWorktrees), findsOneWidget);
      expect(find.byType(CommitGraph), findsNothing);
      expect(GitSidebar.lastTab, GitTab.branches);

      await pump(tester, FakeGitRepo());
      expect(find.byType(GitWorktrees), findsOneWidget);
    });

    testWidgets('changes tab groups staged and unstaged and stages a row on hover', (tester) async {
      final repo = await pump(
        tester,
        FakeGitRepo(
          files: const [
            GitChangedFile(path: 'player.gd', status: 'M '),
            GitChangedFile(path: 'enemy.gd', status: '??'),
          ],
          remotes: origin,
        ),
      );
      expect(find.text(g('staged_changes')), findsOneWidget);
      expect(find.byType(GitChangeRow), findsNWidgets(2));
      expect(find.text('?'), findsOneWidget);
      await hover(tester, find.text('enemy.gd'));
      await tester.tap(labeled(g('stage_file')));
      await base.settle(tester);
      expect(repo.calls, contains('stage:enemy.gd'));
      await base.drainToasts(tester);

      await tester.tap(labeled(g('unstage_all_changes')));
      await base.settle(tester);
      expect(repo.calls, contains('unstage:.'));
      await base.drainToasts(tester);
    });

    testWidgets('discarding a file asks first (Safe discard off)', (tester) async {
      final repo = await pump(
        tester,
        FakeGitRepo(
          files: const [GitChangedFile(path: 'enemy.gd', status: ' M')],
        ),
        safeDiscard: false,
      );
      await hover(tester, find.text('enemy.gd'));
      await tester.tap(labeled(g('discard_file')));
      await base.settle(tester);
      expect(repo.calls, isNot(contains('discard:enemy.gd')));
      await tester.tap(find.text(g('discard_file')).last);
      await base.settle(tester);
      expect(repo.calls, contains('discard:enemy.gd'));
      await base.drainToasts(tester);
    });

    testWidgets('changes list is virtualized', (tester) async {
      await pump(tester, FakeGitRepo(files: FakeGitRepo.manyFiles(5000)));
      expect(find.byType(GitChangeRow).evaluate().length, lessThan(100));
      final list = find.descendant(of: find.byKey(const ValueKey('git-changes-list')), matching: find.byType(Scrollable)).first;
      for (var i = 0; i < 40 && find.text('file_4999.gd').evaluate().isEmpty; i++) {
        final position = tester.state<ScrollableState>(list).position;
        position.jumpTo(position.maxScrollExtent);
        await tester.pump();
      }
      expect(find.text('file_4999.gd'), findsOneWidget);
      expect(find.byType(GitChangeRow).evaluate().length, lessThan(100));
    });

    testWidgets('filter narrows the list instantly', (tester) async {
      await pump(
        tester,
        FakeGitRepo(
          files: const [
            GitChangedFile(path: 'scenes/boss.tscn', status: 'A '),
            GitChangedFile(path: 'scripts/boss.gd', status: ' M'),
            GitChangedFile(path: 'scripts/player.gd', status: ' M'),
          ],
        ),
      );
      await tester.enterText(filterField, 'boss');
      await tester.pump();
      expect(find.text('scenes/boss.tscn'), findsOneWidget);
      expect(find.text('scripts/boss.gd'), findsOneWidget);
      expect(find.text('scripts/player.gd'), findsNothing);
      await tester.enterText(filterField, 'nothing-like-this');
      await tester.pump();
      expect(find.byType(GitChangeRow), findsNothing);
      expect(find.text(g('no_matching_changes')), findsOneWidget);
    });

    testWidgets('failed changes load shows an error panel with retry, not a clean tree', (tester) async {
      await pump(
        tester,
        FakeGitRepo(
          files: const [GitChangedFile(path: 'player.gd', status: ' M')],
        )..changedFilesFailures = 1,
      );
      expect(find.byWidgetPredicate((w) => w is GhStatePanel && w.kind == GhStateKind.error), findsOneWidget);
      expect(find.text(g('working_tree_clean')), findsNothing);
      await tester.tap(find.text(ghTr('retry')));
      await base.settle(tester);
      expect(find.text('player.gd'), findsOneWidget);
      expect(find.byWidgetPredicate((w) => w is GhStatePanel && w.kind == GhStateKind.error), findsNothing);
    });

    testWidgets('commit bar stays pinned and commits with Ctrl+Enter', (tester) async {
      final repo = await pump(tester, FakeGitRepo(files: FakeGitRepo.manyFiles(400, status: 'M ')));
      final barTop = tester.getTopLeft(find.byType(GitCommitBar)).dy;
      final list = find.descendant(of: find.byKey(const ValueKey('git-changes-list')), matching: find.byType(Scrollable)).first;
      final position = tester.state<ScrollableState>(list).position;
      position.jumpTo(position.maxScrollExtent / 2);
      await tester.pump();
      expect(tester.getTopLeft(find.byType(GitCommitBar)).dy, barTop);
      expect(find.descendant(of: find.byKey(const ValueKey('git-changes-list')), matching: find.byType(GitCommitBar)), findsNothing);
      await tester.enterText(commitField, 'Add jump');
      await commitWithKeyboard(tester);
      await base.settle(tester);
      expect(repo.calls, contains('commit:Add jump'));
      await base.drainToasts(tester);

      await pump(
        tester,
        FakeGitRepo(
          protectedBranch: true,
          remotes: origin,
          files: const [GitChangedFile(path: 'a.gd', status: 'M ')],
        ),
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('git-commit-button')),
          matching: find.byWidgetPredicate((w) => w is GhIcon && w.icon == GhIcons.lock),
        ),
        findsOneWidget,
      );
      await tester.enterText(commitField, 'Tune jump');
      await base.settle(tester, 3);
      await tester.tap(find.byKey(const ValueKey('git-commit-button')));
      await base.settle(tester);
      expect(find.byType(ProtectedBranchModal), findsOneWidget);
    });

    testWidgets('commit with nothing staged stages all first', (tester) async {
      final repo = await pump(
        tester,
        FakeGitRepo(
          files: const [GitChangedFile(path: 'a.gd', status: ' M')],
        ),
      );
      await tester.enterText(commitField, '');
      await tester.pump();
      expect(commitButton(tester).onPressed, isNull);
      await tester.enterText(commitField, 'Add jump');
      await tester.pump();
      expect(commitButton(tester).onPressed, isNotNull);
      await tester.tap(find.byKey(const ValueKey('git-commit-button')));
      await base.settle(tester);
      expect(repo.calls, containsAllInOrder(['stage:.', 'commit:Add jump']));
      expect(tester.widget<TextField>(commitField).controller!.text, isEmpty);
      await base.drainToasts(tester);
    });

    testWidgets('failed commit shows an error and re-enables the button', (tester) async {
      final repo = await pump(
        tester,
        FakeGitRepo(
          files: const [GitChangedFile(path: 'a.gd', status: 'M ')],
        )..commitError = 'Author identity unknown',
      );
      await tester.enterText(commitField, 'Add jump');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('git-commit-button')));
      await base.settle(tester);
      expect(find.textContaining('Author identity unknown'), findsOneWidget);
      expect(find.text(g('committed_ok')), findsNothing);
      expect(repo.calls.where((c) => c.startsWith('commit:')), isEmpty);
      expect(tester.widget<TextField>(commitField).controller!.text, 'Add jump');
      expect(commitButton(tester).onPressed, isNotNull);
      expect(commitButton(tester).busy, isFalse);
      await base.drainToasts(tester);
    });

    testWidgets('empty repo with no remote', (tester) async {
      await pump(tester, FakeGitRepo(branches: const []));
      expect(tester.takeException(), isNull);
      expect(find.byWidgetPredicate((w) => w is GhStatePanel && w.kind == GhStateKind.empty), findsOneWidget);
      expect(find.text(g('working_tree_clean')), findsOneWidget);
      expect(find.descendant(of: syncFinder, matching: find.text(g('sync'))), findsOneWidget);
      expect(syncButton(tester).onPressed, isNull);
      expect(tester.widget<GhPressable>(find.byKey(const ValueKey('git-sync-menu'))).onPressed, isNull);
      expect(tester.widget<GhCheckbox>(find.byKey(const ValueKey('git-auto-fetch'))).disabled, isTrue);
      await tester.tap(tab(GitTab.history));
      await base.settle(tester, 4);
      await tester.tap(tab(GitTab.branches));
      await base.settle(tester, 4);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the merge banner does not push the commit bar off the bottom', (tester) async {
      await pump(tester, FakeGitRepo(merging: true, conflicts: const ['scene.tscn'], files: FakeGitRepo.manyFiles(3)));
      expect(find.text(g('merge_in_progress')), findsOneWidget);
      expect(tester.getBottomLeft(find.byType(GitCommitBar)).dy, moreOrLessEquals(tester.getBottomLeft(find.byType(GitSidebar)).dy));
    });

    testWidgets('the merge banner keeps Abort visible with many conflicts and scrolls only the file list', (tester) async {
      await pump(
        tester,
        FakeGitRepo(merging: true, conflicts: [for (var i = 0; i < 8; i++) 'scenes/level_$i.tscn'], files: FakeGitRepo.manyFiles(3)),
        width: 280,
        scale: 1.3,
      );
      expect(tester.takeException(), isNull);
      final abort = find.text(g('abort_merge'));
      expect(abort, findsOneWidget);
      expect(tester.getBottomLeft(abort).dy, lessThan(tester.getTopLeft(find.byType(GitCommitBar)).dy));
      expect(tester.getBottomLeft(find.byType(GitCommitBar)).dy, moreOrLessEquals(tester.getBottomLeft(find.byType(GitSidebar)).dy));
    });

    testWidgets('tabs fit a narrow right-to-left sidebar with large text', (tester) async {
      await pump(
        tester,
        FakeGitRepo(files: FakeGitRepo.manyFiles(1200), commits: [for (var i = 99; i >= 0; i--) commit(i)]),
        width: 280,
        scale: 1.3,
        direction: TextDirection.rtl,
      );
      expect(tester.takeException(), isNull);
      expect(find.byType(GitCommitBar), findsOneWidget);
    });
  });

  group('git history tab', () {
    final history = [
      named('aaa1111', 'Add enemy spawner', 'Ryko', ['bbb2222']),
      named('bbb2222', 'Fix jump height', 'Sam', ['ccc3333']),
      named('ccc3333', 'Initial import', 'Ryko'),
    ];

    Future<void> openHistory(WidgetTester tester, FakeGitRepo repo, {double width = 360, double scale = 1}) async {
      GitSidebar.lastTab = GitTab.history;
      await pump(tester, repo, width: width, scale: scale);
    }

    testWidgets('history tab lists commits and opens details on tap', (tester) async {
      rust.on(
        'crateApiGitGitShowCommit',
        ({required String path, required String hash}) async => GitCommitDetails(
          hash: hash,
          message: 'Add enemy spawner',
          author: 'Ryko',
          date: '2026-11-01',
          files: const [],
          diff: const GitDiffResult(hunks: []),
        ),
      );
      await openHistory(tester, FakeGitRepo(commits: history));
      expect(find.byType(GitHistoryTab), findsOneWidget);
      expect(find.text('Add enemy spawner'), findsOneWidget);
      expect(find.text('Initial import'), findsOneWidget);
      await tester.tap(graphNode('bbb2222'));
      await base.settle(tester, 4);
      final modal = tester.widget<CommitDetailsModal>(find.byType(CommitDetailsModal));
      expect(modal.hash, 'bbb2222'.padRight(40, '0'));
    });

    testWidgets('search filters commits by message and hash prefix', (tester) async {
      await openHistory(tester, FakeGitRepo(commits: history));
      await tester.enterText(historySearch, 'jump');
      await base.settle(tester, 4);
      expect(find.text('Fix jump height'), findsOneWidget);
      expect(find.text('Add enemy spawner'), findsNothing);

      await tester.enterText(historySearch, 'CCC33');
      await base.settle(tester, 4);
      expect(find.text('Initial import'), findsOneWidget);
      expect(find.text('Fix jump height'), findsNothing);

      await tester.enterText(historySearch, 'sam');
      await base.settle(tester, 4);
      expect(find.text('Fix jump height'), findsOneWidget);
      expect(find.text('Initial import'), findsNothing);

      await tester.enterText(historySearch, 'nothing matches this');
      await base.settle(tester, 4);
      expect(find.byType(CommitGraph), findsNothing);
      expect(find.text(g('no_commits_found')), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.enterText(historySearch, '');
      await base.settle(tester, 4);
      expect(find.text('Add enemy spawner'), findsOneWidget);
    });

    testWidgets('no commits shows the empty state', (tester) async {
      await openHistory(tester, FakeGitRepo());
      expect(find.byType(CommitGraph), findsNothing);
      expect(find.byWidgetPredicate((w) => w is GhStatePanel && w.kind == GhStateKind.empty), findsOneWidget);
      expect(find.text(g('no_commits_found')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a failing log shows an error with retry instead of an empty history', (tester) async {
      await openHistory(tester, FakeGitRepo(commits: history)..logFailures = 1);
      expect(find.text(g('no_commits_found')), findsNothing);
      expect(find.text(ghTr('retry')), findsOneWidget);
      await tester.tap(find.text(ghTr('retry')));
      await base.settle(tester, 4);
      expect(find.text('Add enemy spawner'), findsOneWidget);
    });

    testWidgets('history scrolls as one list', (tester) async {
      String id(int i) => 'x${i.toString().padLeft(3, '0')}';
      await openHistory(
        tester,
        FakeGitRepo(
          commits: [
            for (var i = 0; i < 100; i++) named(id(i), 'Commit ${id(i)}', 'Ryko', [if (i < 99) id(i + 1)]),
          ],
        ),
      );
      final scrollables = find.descendant(
        of: find.byType(GitHistoryTab),
        matching: find.byWidgetPredicate((w) => w is Scrollable && w.axis == Axis.vertical),
      );
      expect(scrollables, findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(GitHistoryTab),
          matching: find.byWidgetPredicate((w) => w is Scrollable && w.axis == Axis.horizontal && w.restorationId != 'editable'),
        ),
        findsNothing,
      );
      final before = tester.getTopLeft(find.text('Commit ${id(0)}')).dy;
      await tester.drag(scrollables, const Offset(0, -300));
      await base.settle(tester, 4);
      expect(tester.getTopLeft(find.text('Commit ${id(0)}')).dy, lessThan(before));
      expect(tester.takeException(), isNull);
    });

    testWidgets('long messages fit a narrow right-to-left sidebar with large text', (tester) async {
      final long = [
        named(
          'aaa1111',
          'A very long commit message that cannot possibly fit on one line in a narrow sidebar',
          'Somebody With A Long Name',
          ['bbb2222', 'ccc3333'],
        ),
        named('bbb2222', 'Side branch work', 'Sam', ['ddd4444']),
        named('ccc3333', 'Another side branch', 'Sam', ['ddd4444']),
        named('ddd4444', 'Root', 'Ryko'),
      ];
      GitSidebar.lastTab = GitTab.history;
      await pump(tester, FakeGitRepo(commits: long), width: 280, scale: 1.3, direction: TextDirection.rtl);
      expect(tester.takeException(), isNull);
      expect(find.byType(CommitGraph), findsOneWidget);
    });

    testWidgets('keyboard focus on a row highlights the node and shows the commit card', (tester) async {
      FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
      addTearDown(() => FocusManager.instance.highlightStrategy = FocusHighlightStrategy.automatic);
      await openHistory(tester, FakeGitRepo(commits: history));
      bool highlighted(String hash) => (tester.widget<CustomPaint>(graphNode(hash)).painter! as RowGraphPainter).highlighted;
      expect(highlighted('bbb2222'), isFalse);
      GhInputModality.keyboard.value = true;
      Focus.of(tester.element(find.text('bbb2222').first)).requestFocus();
      await tester.pump(const Duration(milliseconds: 400));
      expect(highlighted('bbb2222'), isTrue);
      expect(highlighted('aaa1111'), isFalse);
      expect(find.text('Fix jump height'), findsNWidgets(2));
      expect(find.text('bbb2222'.padRight(12, '0')), findsOneWidget);
    });
  });

  group('git branches tab', () {
    const branches = [
      GitBranchInfo(name: 'main', isCurrent: true, hasUpstream: true),
      GitBranchInfo(name: 'old', isCurrent: false, hasUpstream: false),
      GitBranchInfo(name: 'dev', isCurrent: false, hasUpstream: true),
    ];

    Future<FakeGitRepo> openBranches(
      WidgetTester tester,
      FakeGitRepo repo, {
      double width = 360,
      double scale = 1,
      TextDirection direction = TextDirection.ltr,
    }) async {
      GitSidebar.lastTab = GitTab.branches;
      return pump(tester, repo, width: width, scale: scale, direction: direction);
    }

    Finder inTab(Finder f) => find.descendant(of: find.byType(GitBranchesTab), matching: f);

    Finder rowOf(String name) => find.ancestor(of: inTab(find.text(name)), matching: find.byType(GitBranchRow)).first;

    Finder checkIn(Finder row) => find.descendant(of: row, matching: find.byWidgetPredicate((w) => w is GhIcon && w.icon == GhIcons.check));

    testWidgets('branches tab lists local branches and switches', (tester) async {
      final repo = await openBranches(tester, FakeGitRepo(branches: branches));
      expect(find.byType(GitBranchesTab), findsOneWidget);
      for (final name in ['main', 'old', 'dev']) {
        expect(inTab(find.text(name)), findsOneWidget);
      }
      await tester.tap(inTab(find.text('old')));
      await base.settle(tester);
      expect(repo.calls, contains('switch:old'));
      await base.drainToasts(tester);
    });

    testWidgets('the branches search filters the list', (tester) async {
      await openBranches(tester, FakeGitRepo(branches: branches));
      await tester.enterText(
        find.descendant(of: find.byKey(const ValueKey('git-branches-search')), matching: find.byType(TextField)),
        'de',
      );
      await base.settle(tester, 3);
      expect(inTab(find.text('dev')), findsOneWidget);
      expect(inTab(find.text('old')), findsNothing);
    });

    testWidgets('current branch is marked', (tester) async {
      await openBranches(tester, FakeGitRepo(branches: branches));
      expect(checkIn(rowOf('main')), findsOneWidget);
      expect(checkIn(rowOf('old')), findsNothing);
    });

    testWidgets('deleting the current branch is not offered', (tester) async {
      final repo = await openBranches(tester, FakeGitRepo(branches: branches));
      expect(find.descendant(of: rowOf('main'), matching: find.bySemanticsLabel(g('delete_branch'))), findsNothing);
      final delete = find.descendant(of: rowOf('old'), matching: find.bySemanticsLabel(g('delete_branch')));
      expect(delete, findsOneWidget);
      await tester.tap(delete);
      await base.settle(tester);
      expect(repo.calls, isNot(contains('delete:old')), reason: 'asks first');
      await tester.tap(find.text(g('delete_branch')).last);
      await base.settle(tester);
      expect(repo.calls, contains('delete:old'));
      await base.drainToasts(tester);
    });

    testWidgets('no branch offers to publish when the repo has no remotes', (tester) async {
      await openBranches(tester, FakeGitRepo(branches: branches));
      expect(find.bySemanticsLabel(g('publish_branch')), findsNothing);
    });

    testWidgets('the detached HEAD row never offers to publish', (tester) async {
      await openBranches(
        tester,
        FakeGitRepo(
          remotes: origin,
          branches: const [
            GitBranchInfo(name: '(HEAD détachée sur 1a2b3c4)', isCurrent: true, hasUpstream: false),
            GitBranchInfo(name: 'old', isCurrent: false, hasUpstream: false),
          ],
        ),
      );
      expect(find.descendant(of: rowOf('(HEAD détachée sur 1a2b3c4)'), matching: find.bySemanticsLabel(g('publish_branch'))), findsNothing);
      expect(find.descendant(of: rowOf('old'), matching: find.bySemanticsLabel(g('publish_branch'))), findsOneWidget);
    });

    testWidgets('an unpublished branch offers to publish', (tester) async {
      final repo = await openBranches(tester, FakeGitRepo(branches: branches, remotes: origin));
      expect(find.descendant(of: rowOf('dev'), matching: find.bySemanticsLabel(g('publish_branch'))), findsNothing);
      await tester.tap(find.descendant(of: rowOf('old'), matching: find.bySemanticsLabel(g('publish_branch'))));
      await base.settle(tester);
      expect(repo.calls, contains('publish:old'));
      await base.drainToasts(tester);
    });

    testWidgets('stash rows apply pop and drop', (tester) async {
      final repo = await openBranches(
        tester,
        FakeGitRepo(
          stashes: [
            GitStashEntry(index: BigInt.zero, message: 'WIP on main'),
            GitStashEntry(index: BigInt.one, message: 'spike'),
          ],
        ),
      );
      expect(find.text('WIP on main'), findsOneWidget);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      Future<void> act(String text, int index, String label, String call) async {
        await mouse.moveTo(tester.getCenter(find.text(text).first));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.descendant(of: find.byKey(ValueKey(index)), matching: find.bySemanticsLabel(label)));
        await base.settle(tester);
        if (call.startsWith('drop')) {
          expect(repo.calls, isNot(contains(call)), reason: 'asks first');
          await tester.tap(find.text(g('drop_stash')).last);
          await base.settle(tester);
        }
        expect(repo.calls, contains(call));
        await base.drainToasts(tester);
      }

      await act('WIP on main', 0, g('apply_stash'), 'apply:0');
      await act('WIP on main', 0, g('pop_stash'), 'pop:0');
      await act('spike', 1, g('drop_stash'), 'drop:1');
    });

    testWidgets('stash changes stashes the working tree', (tester) async {
      final repo = await openBranches(
        tester,
        FakeGitRepo(
          files: const [GitChangedFile(path: 'a.gd', status: ' M')],
        ),
      );
      await tester.tap(inTab(find.text(g('stash'))));
      await base.settle(tester);
      expect(repo.calls, contains('stash'));
      await base.drainToasts(tester);
    });

    testWidgets('sections share one scrolling list and remember their open state', (tester) async {
      await openBranches(
        tester,
        FakeGitRepo(
          branches: branches,
          stashes: [GitStashEntry(index: BigInt.zero, message: 'WIP')],
        ),
      );
      expect(find.byType(GitWorktrees), findsOneWidget);
      expect(inTab(find.byWidgetPredicate((w) => w is Scrollable && w.axis == Axis.vertical)), findsOneWidget);
      await tester.tap(inTab(find.text(g('stashes_title'))));
      await base.settle(tester, 3);
      expect(UiPrefsStore.instance.getItem('git-sidebar-stashes'), '0');
      await tester.tap(inTab(find.text(g('branches_title'))));
      await base.settle(tester, 3);
      expect(UiPrefsStore.instance.getItem('git-sidebar-branches'), '0');
    });

    testWidgets('switching project clears a typed branch search without a build error', (tester) async {
      FakeGitRepo(branches: branches).install(rust);
      GitSidebar.lastTab = GitTab.branches;
      final project = ValueNotifier(base.demo);
      addTearDown(project.dispose);
      await base.pumpHost(
        tester,
        body: ValueListenableBuilder<Project>(
          valueListenable: project,
          builder: (context, p, _) => SizedBox(
            width: 360,
            height: 1000,
            child: GitSidebar(project: p, onClose: () {}, onRefresh: () {}),
          ),
        ),
      );
      await base.settle(tester);
      final field = find.descendant(of: find.byKey(const ValueKey('git-branches-search')), matching: find.byType(TextField));
      await tester.enterText(field, 'de');
      await base.settle(tester, 3);
      expect(inTab(find.text('old')), findsNothing);
      project.value = Project(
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
      await base.settle(tester);
      expect(tester.takeException(), isNull);
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      expect(inTab(find.text('old')), findsOneWidget);
    });

    testWidgets('a long branch name fits a narrow right-to-left sidebar with large text', (tester) async {
      const long = 'feature/very-long-name-for-the-boss-fight-with-a-lot-of-extra-words';
      await openBranches(
        tester,
        FakeGitRepo(
          branches: const [
            GitBranchInfo(name: long, isCurrent: true, hasUpstream: false),
            GitBranchInfo(name: '$long-2', isCurrent: false, hasUpstream: false),
          ],
          stashes: [GitStashEntry(index: BigInt.zero, message: 'A very long stash message that cannot fit on one line in a narrow panel')],
        ),
        width: 280,
        scale: 1.3,
        direction: TextDirection.rtl,
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('git expanded view', () {
    const expanded = GitSidebarLayout(expanded: true, canExpand: true, listWidth: 360);
    const twoLines = GitDiffResult(
      hunks: [
        GitDiffHunk(
          oldStart: 3,
          oldLines: 2,
          newStart: 3,
          newLines: 3,
          lines: [
            GitDiffLine(kind: 'context', content: 'extends Node'),
            GitDiffLine(kind: 'delete', content: 'var speed = 1'),
            GitDiffLine(kind: 'add', content: 'var speed = 2'),
            GitDiffLine(kind: 'add', content: 'var jump = 4'),
          ],
        ),
      ],
    );
    const files = [GitChangedFile(path: 'player.gd', status: ' M'), GitChangedFile(path: 'enemy.gd', status: ' M')];

    Future<FakeGitRepo> pumpExpanded(WidgetTester tester, {int diffFailures = 0}) async {
      final repo = FakeGitRepo(files: files, remotes: origin)
        ..diff = twoLines
        ..fileDiffFailures = diffFailures;
      await pump(tester, repo, width: 1000, layout: expanded);
      return repo;
    }

    testWidgets('no file selected shows the empty panel and loads nothing', (tester) async {
      final repo = await pumpExpanded(tester);
      expect(find.byType(GitDiffPane), findsOneWidget);
      expect(find.text(g('diff_select_file')), findsOneWidget);
      expect(repo.calls.where((c) => c.startsWith('diff:')), isEmpty);
    });

    testWidgets('selecting a file shows its diff and counts in the pane, not a modal', (tester) async {
      final repo = await pumpExpanded(tester);
      await tester.tap(find.text('player.gd'));
      await base.settle(tester);
      expect(repo.calls, contains('diff:player.gd'));
      expect(find.byType(DiffViewerModal), findsNothing);
      expect(find.text(g('diff_select_file')), findsNothing);
      expect(find.text('var speed = 2'), findsOneWidget);
      expect(find.text('@@ -3,2 +3,3 @@'), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const ValueKey('git-diff-adds'))).data, '+2');
      expect(tester.widget<Text>(find.byKey(const ValueKey('git-diff-dels'))).data, '−1');
      expect(tester.widget<Text>(find.byKey(const ValueKey('git-diff-path'))).data, 'player.gd');
      await tester.tap(find.text('enemy.gd'));
      await base.settle(tester);
      expect(repo.calls, contains('diff:enemy.gd'));
    });

    testWidgets('a file without hunks shows the no diff note', (tester) async {
      final repo = await pumpExpanded(tester);
      repo.diff = const GitDiffResult(hunks: []);
      await tester.tap(find.text('player.gd'));
      await base.settle(tester);
      // A modified file with no text hunks is a binary file or only a permission change: the pane says so.
      expect(find.text(g('partial_refused_no_text')), findsOneWidget);
    });

    testWidgets('a diff load failure shows an error with retry', (tester) async {
      final repo = await pumpExpanded(tester, diffFailures: 1);
      await tester.tap(find.text('player.gd'));
      await base.settle(tester);
      expect(find.byType(GhStatePanel), findsOneWidget);
      expect(find.text('cannot read the diff'), findsOneWidget);
      expect(find.text('var speed = 2'), findsNothing);
      await tester.tap(find.text(ghTr('retry')));
      await base.settle(tester);
      expect(find.text('var speed = 2'), findsOneWidget);
      expect(repo.calls.where((c) => c == 'diff:player.gd').length, 2);
    });

    testWidgets('collapsing returns to the modal behaviour', (tester) async {
      final repo = FakeGitRepo(files: files, remotes: origin)..diff = twoLines;
      repo.install(rust);
      final layout = ValueNotifier(expanded);
      addTearDown(layout.dispose);
      await tester.pumpWidget(const SizedBox());
      await base.pumpHost(
        tester,
        body: ValueListenableBuilder<GitSidebarLayout>(
          valueListenable: layout,
          builder: (context, value, _) => sidebar(width: 1000, layout: value),
        ),
      );
      await base.settle(tester);
      await tester.tap(find.text('player.gd'));
      await base.settle(tester);
      expect(find.text('var speed = 2'), findsOneWidget);

      layout.value = const GitSidebarLayout(canExpand: true);
      await base.settle(tester);
      expect(find.byType(GitDiffPane), findsNothing);
      await tester.tap(find.text('enemy.gd'));
      await base.settle(tester);
      expect(find.byType(DiffViewerModal), findsOneWidget);
    });

    const newHunk = GitDiffResult(
      hunks: [
        GitDiffHunk(
          oldStart: 1,
          oldLines: 1,
          newStart: 1,
          newLines: 1,
          lines: [GitDiffLine(kind: 'add', content: 'var fresh = 9')],
        ),
      ],
    );

    testWidgets('a file that leaves the list (committed or discarded) clears the pane', (tester) async {
      final repo = await pumpExpanded(tester);
      await tester.tap(find.text('player.gd'));
      await base.settle(tester);
      expect(find.text('var speed = 2'), findsOneWidget);

      repo.files = const [GitChangedFile(path: 'enemy.gd', status: ' M')];
      rust.emit(fakeEvent(AppEventKind.gitProjectChanged));
      await base.settle(tester);
      expect(find.text(g('diff_select_file')), findsOneWidget);
      expect(find.text('var speed = 2'), findsNothing);

      repo.files = files;
      rust.emit(fakeEvent(AppEventKind.gitProjectChanged));
      await base.settle(tester);
      expect(find.text(g('diff_select_file')), findsOneWidget);
    });

    testWidgets('a refresh with the same file reloads its diff', (tester) async {
      final repo = await pumpExpanded(tester);
      await tester.tap(find.text('player.gd'));
      await base.settle(tester);
      expect(find.text('var speed = 2'), findsOneWidget);

      repo.diff = newHunk;
      rust.emit(fakeEvent(AppEventKind.gitProjectChanged));
      await base.settle(tester);
      expect(find.text('var fresh = 9'), findsOneWidget);
      expect(find.text('var speed = 2'), findsNothing);
      expect(repo.calls.where((c) => c == 'diff:player.gd').length, 2);
    });

    testWidgets('the selected file row is highlighted in the list', (tester) async {
      await pumpExpanded(tester);
      bool selected(String path) =>
          tester.widget<GitChangeRow>(find.byWidgetPredicate((w) => w is GitChangeRow && w.file.path == path)).selected;
      expect(selected('player.gd'), isFalse);
      await tester.tap(find.text('player.gd'));
      await base.settle(tester);
      expect(selected('player.gd'), isTrue);
      expect(selected('enemy.gd'), isFalse);
      await tester.tap(find.text('enemy.gd'));
      await base.settle(tester);
      expect(selected('player.gd'), isFalse);
      expect(selected('enemy.gd'), isTrue);
    });

    testWidgets('switching project clears the selected file', (tester) async {
      final repo = FakeGitRepo(files: files, remotes: origin)..diff = twoLines;
      repo.install(rust);
      final project = ValueNotifier(base.demo);
      addTearDown(project.dispose);
      await base.pumpHost(
        tester,
        body: ValueListenableBuilder<Project>(
          valueListenable: project,
          builder: (context, p, _) => SizedBox(
            width: 1000,
            height: 1000,
            child: GitSidebar(project: p, onClose: () {}, onRefresh: () {}, layout: expanded),
          ),
        ),
      );
      await base.settle(tester);
      await tester.tap(find.text('player.gd'));
      await base.settle(tester);
      expect(find.text('var speed = 2'), findsOneWidget);
      project.value = Project(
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
      await base.settle(tester);
      expect(find.text(g('diff_select_file')), findsOneWidget);
    });

    testWidgets('the header expand toggle appears only when expanding is possible and calls toggleExpand', (tester) async {
      await pump(tester, FakeGitRepo(files: files, remotes: origin));
      expect(find.byKey(const ValueKey('git-expand-toggle')), findsNothing);

      var toggled = 0;
      await pump(
        tester,
        FakeGitRepo(files: files, remotes: origin),
        layout: GitSidebarLayout(canExpand: true, toggleExpand: () => toggled++),
      );
      await tester.tap(find.byKey(const ValueKey('git-expand-toggle')));
      await base.settle(tester);
      expect(toggled, 1);
    });

    testWidgets('long paths and right-to-left fit the expanded split', (tester) async {
      final repo = FakeGitRepo(
        files: const [
          GitChangedFile(path: 'addons/some/very/deep/folder/structure/with/a_really_long_script_name_for_testing.gd', status: ' M'),
        ],
        remotes: origin,
      )..diff = twoLines;
      await pump(
        tester,
        repo,
        width: 700,
        scale: 1.3,
        direction: TextDirection.rtl,
        layout: const GitSidebarLayout(expanded: true, canExpand: true, listWidth: 280),
      );
      await tester.tap(find.byType(GitChangeRow).first);
      await base.settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('var speed = 2'), findsOneWidget);
    });
  });

  group('git sidebar hardening', () {
    Project otherProject() => Project(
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

    Future<ValueNotifier<Project>> pumpSwitchable(WidgetTester tester, FakeGitRepo repo) async {
      repo.install(rust);
      final project = ValueNotifier(base.demo);
      addTearDown(project.dispose);
      await base.pumpHost(
        tester,
        body: ValueListenableBuilder<Project>(
          valueListenable: project,
          builder: (context, p, _) => SizedBox(
            width: 360,
            height: 1000,
            child: GitSidebar(project: p, onClose: () {}, onRefresh: () {}),
          ),
        ),
      );
      await base.settle(tester);
      return project;
    }

    testWidgets('switching project with the branch menu open closes it without a build error', (tester) async {
      final project = await pumpSwitchable(tester, FakeGitRepo(remotes: origin));
      await tester.tap(find.byType(GitBranchMenuButton));
      await base.settle(tester, 4);
      expect(find.byType(GitBranchRow), findsOneWidget);
      project.value = otherProject();
      await base.settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byType(GitBranchRow), findsNothing);
    });

    testWidgets('switching project clears a typed history search', (tester) async {
      GitSidebar.lastTab = GitTab.history;
      final project = await pumpSwitchable(tester, FakeGitRepo(commits: [for (var i = 3; i >= 0; i--) commit(i)]));
      await tester.enterText(historySearch, 'Commit 2');
      await base.settle(tester, 3);
      expect(find.text('Commit 1'), findsNothing);
      project.value = otherProject();
      await base.settle(tester);
      expect(tester.takeException(), isNull);
      expect(tester.widget<TextField>(historySearch).controller!.text, isEmpty);
      expect(find.text('Commit 1'), findsOneWidget);
    });

    testWidgets('switching project while a slow fetch runs shows the new project and never the old one', (tester) async {
      final release = Completer<void>();
      final repo = FakeGitRepo(
        files: const [GitChangedFile(path: 'old_project.gd', status: ' M')],
        remotes: origin,
      );
      repo.install(rust);
      rust
        ..on('crateApiGitGitChangedFiles', ({required String path}) async {
          return path.contains('other')
              ? const [GitChangedFile(path: 'new_project.gd', status: ' M')]
              : const [GitChangedFile(path: 'old_project.gd', status: ' M')];
        })
        ..on('crateApiGitGitFetch', ({required String path}) async {
          repo.calls.add('fetch:$path');
          await release.future;
          return '';
        });
      final project = ValueNotifier(base.demo);
      addTearDown(project.dispose);
      await tester.pumpWidget(const SizedBox());
      await base.pumpHost(
        tester,
        body: ValueListenableBuilder<Project>(
          valueListenable: project,
          builder: (context, p, _) => SizedBox(
            width: 360,
            height: 1000,
            child: GitSidebar(project: p, onClose: () {}, onRefresh: () {}),
          ),
        ),
      );
      await base.settle(tester);
      expect(find.text('old_project.gd'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('git-sync-menu')));
      await base.settle(tester, 4);
      await tester.tap(find.text(g('fetch')).last);
      await tester.pump();
      expect(repo.calls.where((c) => c.startsWith('fetch:')), hasLength(1));

      project.value = otherProject();
      await base.settle(tester);
      expect(find.text('new_project.gd'), findsOneWidget);
      expect(find.text('old_project.gd'), findsNothing);

      release.complete();
      await base.settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('new_project.gd'), findsOneWidget);
      expect(find.text('old_project.gd'), findsNothing);
      await base.drainToasts(tester);
    });

    testWidgets('detached HEAD shows the detached label and a disabled Sync', (tester) async {
      const label = '(HEAD detached at 1a2b3c4)';
      await pump(
        tester,
        FakeGitRepo(
          remotes: origin,
          branches: const [GitBranchInfo(name: label, isCurrent: true, hasUpstream: false)],
        ),
      );
      expect(find.text(label), findsOneWidget);
      expect(find.descendant(of: syncFinder, matching: find.text(g('publish_branch'))), findsNothing);
      expect(find.descendant(of: syncFinder, matching: find.text(g('sync'))), findsOneWidget);
      expect(syncButton(tester).onPressed, isNull);
      expect(tester.widget<GhPressable>(find.byKey(const ValueKey('git-sync-menu'))).onPressed, isNull);
    });

    final longName = 'feature/very-long-name-for-the-boss-fight-rework-2026-with-extra-words';
    const longPath = 'addons/some/very/deep/folder/structure/with/a_really_long_script_name_for_testing.gd';
    final variants = <String, ({double width, double scale, TextDirection direction})>{
      '280 px': (width: 280, scale: 1, direction: TextDirection.ltr),
      'font scale 1.3': (width: 360, scale: 1.3, direction: TextDirection.ltr),
      'right-to-left': (width: 360, scale: 1, direction: TextDirection.rtl),
    };
    for (final entry in variants.entries) {
      testWidgets('long names at ${entry.key} do not overflow on any tab', (tester) async {
        final v = entry.value;
        final repo = FakeGitRepo(
          files: [
            const GitChangedFile(path: longPath, status: ' M'),
            const GitChangedFile(path: longPath, status: 'A '),
          ],
          remotes: origin,
          branches: [
            GitBranchInfo(name: longName, isCurrent: true, hasUpstream: true),
            GitBranchInfo(name: '$longName-2', isCurrent: false, hasUpstream: false),
          ],
          commits: [
            named('a1', 'A very long commit message that cannot possibly fit on one line of a narrow panel', 'Someone With A Long Name'),
          ],
          stashes: [GitStashEntry(index: BigInt.zero, message: 'A very long stash message that cannot fit on one line in a narrow panel')],
          aheadBehind: ab(12, 3),
          merging: true,
          conflicts: const [longPath],
        );
        for (final t in GitTab.values) {
          GitSidebar.lastTab = t;
          await pump(tester, repo, width: v.width, scale: v.scale, direction: v.direction);
          expect(tester.takeException(), isNull, reason: '${t.name} at ${entry.key}');
        }
        GitSidebar.lastTab = GitTab.changes;
        await pump(
          tester,
          repo,
          width: v.width + 420,
          scale: v.scale,
          direction: v.direction,
          layout: GitSidebarLayout(expanded: true, canExpand: true, listWidth: v.width),
        );
        await tester.tap(find.byType(GitChangeRow).first);
        await base.settle(tester);
        expect(tester.takeException(), isNull, reason: 'expanded split at ${entry.key}');
      });
    }
  });

  group('History cap, Commit and Stash button states, row menu and filter reset', () {
    testWidgets('the History tab says when the list stops at the latest commits', (tester) async {
      GitSidebar.lastTab = GitTab.history;
      final many = [
        for (var i = 0; i < 100; i++)
          named('a${i.toString().padLeft(3, '0')}', 'Commit $i', 'Ryko', [if (i < 99) 'a${(i + 1).toString().padLeft(3, '0')}']),
      ];
      await pump(tester, FakeGitRepo(commits: many));
      await tester.dragUntilVisible(find.byKey(const ValueKey('git-history-cap')), find.byType(CommitGraph), const Offset(0, -300));
      expect(find.byKey(const ValueKey('git-history-cap')), findsOneWidget);
    });

    testWidgets('no cap line for a short history', (tester) async {
      GitSidebar.lastTab = GitTab.history;
      await pump(tester, FakeGitRepo(commits: [commit(0), commit(1)]));
      expect(find.byKey(const ValueKey('git-history-cap')), findsNothing);
    });

    testWidgets('Commit stays off while there is nothing to commit', (tester) async {
      await pump(tester, FakeGitRepo());
      await tester.enterText(commitField, 'Something');
      await tester.pump();
      expect(commitButton(tester).onPressed, isNull);
    });

    testWidgets('an unmerged file is listed once, with a U', (tester) async {
      await pump(
        tester,
        FakeGitRepo(
          files: const [
            GitChangedFile(path: 'a.gd', status: 'UU'),
            GitChangedFile(path: 'b.gd', status: '??'),
          ],
        ),
      );
      expect(find.byType(GitChangeRow), findsNWidgets(2));
      expect(find.text('U'), findsOneWidget);
      expect(find.text('?'), findsOneWidget);
      expect(find.text(g('staged_changes')), findsNothing);
    });

    testWidgets('Stash and Discard all are off when nothing has changed', (tester) async {
      final repo = await pump(tester, FakeGitRepo(), safeDiscard: false);
      await tester.tap(find.byKey(const ValueKey('git-tab-changes')), buttons: kSecondaryButton);
      await base.settle(tester, 4);
      await tester.tap(find.text(g('stash')));
      await tester.tap(find.text(g('discard_all')));
      await base.settle(tester);
      expect(find.byType(GhConfirmDialog), findsNothing);
      expect(repo.calls.where((c) => c == 'stash' || c.startsWith('discard')), isEmpty);
    });

    testWidgets('a History row has a visible menu button that opens the commit menu and not the commit', (tester) async {
      GitSidebar.lastTab = GitTab.history;
      await pump(tester, FakeGitRepo(commits: [named('aaa1111', 'Add enemy spawner', 'Ryko')]));
      await tester.tap(find.byKey(ValueKey('commit-more-${'aaa1111'.padRight(40, '0')}')));
      await base.settle(tester, 4);
      expect(find.text(g('commit_copy_hash')), findsOneWidget);
      expect(find.byType(CommitDetailsModal), findsNothing);
      await tester.tap(find.text(g('commit_copy_hash')));
      await base.settle(tester, 4);
      await base.drainToasts(tester);
    });

    testWidgets('the filter is cleared once a commit has landed', (tester) async {
      await pump(
        tester,
        FakeGitRepo(
          files: const [
            GitChangedFile(path: 'a.gd', status: ' M'),
            GitChangedFile(path: 'b.gd', status: ' M'),
          ],
        ),
      );
      await tester.enterText(filterField, 'a.gd');
      await tester.pump();
      await tester.enterText(commitField, 'msg');
      await tester.pump();
      await commitWithKeyboard(tester);
      await base.settle(tester, 6);
      await base.drainToasts(tester);
      expect(tester.widget<TextField>(filterField).controller!.text, isEmpty);
    });

    testWidgets('a failed first load of the branches shows an error with Retry', (tester) async {
      GitSidebar.lastTab = GitTab.branches;
      final repo = FakeGitRepo()..install(rust);
      var failing = true;
      rust.on('crateApiGitGitListBranches', ({required String path}) async {
        if (failing) throw 'cannot list';
        return repo.branches;
      });
      await tester.pumpWidget(const SizedBox());
      await base.pumpHost(tester, settings: copySettings(baseSettings, setupComplete: true), body: sidebar());
      await base.settle(tester);
      expect(find.byType(GhStatePanel), findsWidgets);
      expect(find.text(g('no_branches')), findsNothing);
      failing = false;
      await tester.tap(find.text(ghTr('retry')).first);
      await base.settle(tester, 4);
      expect(find.descendant(of: find.byType(GitBranchesTab), matching: find.text('main')), findsWidgets);
    });

    testWidgets('Sync says why it is off when there is no remote', (tester) async {
      await pump(tester, FakeGitRepo());
      expect(syncButton(tester).onPressed, isNull);
      await hover(tester, syncFinder);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text(g('sync_no_remote')), findsWidgets);
    });
  });
}
