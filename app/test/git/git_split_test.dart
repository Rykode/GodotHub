import 'package:flutter_test/flutter_test.dart';
import 'package:godothub/git/git_sidebar.dart';
import 'package:godothub/logic/settings_copy.dart';
import 'package:godothub/src/rust/api/types.dart';
import 'package:godothub/src/ui_prefs.dart';
import 'package:godothub/ui/core/button.dart';
import 'package:godothub/ui/core/i18n.dart';
import 'package:material_ui/material_ui.dart';

import '../projects/project_actions_test.dart' as base;
import '../support/fake_git.dart';
import '../support/fake_rust.dart';
import '../titlebar_test.dart' show baseSettings;
import '../ui/i18n_setup.dart';

const origin = [GitRemoteInfo(name: 'origin', webUrl: 'https://github.com/me/game', repoName: 'me/game')];

String g(String key, [Map<String, Object?> args = const {}]) => ghTr('git:$key', args: args);

GitChangedFile f(String path, [String status = ' M']) => GitChangedFile(path: path, status: status);

/// Scripts, scenes and assets: three groups.
List<GitChangedFile> threeGroups() => [
  f('scripts/player.gd'),
  f('scripts/enemy.gd'),
  f('levels/one.tscn'),
  f('art/hero.png', '??'),
  f('art/hero.png.import', '??'),
];

Finder get splitButton => find.byKey(const ValueKey('git-split-button'));
Finder get confirm => find.byKey(const ValueKey('git-split-confirm'));

Finder messageField(int i) => find.descendant(of: find.byKey(ValueKey('git-split-message-$i')), matching: find.byType(TextField));

Widget sidebar({double width = 360, double scale = 1, TextDirection direction = TextDirection.ltr}) => Builder(
  builder: (context) => MediaQuery(
    data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
    child: Directionality(
      textDirection: direction,
      child: SizedBox(
        width: width,
        height: 800,
        child: GitSidebar(project: base.demo, onClose: () {}, onRefresh: () {}),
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
    bool split = true,
    double width = 360,
    double scale = 1,
    TextDirection direction = TextDirection.ltr,
  }) async {
    repo.install(rust);
    await tester.pumpWidget(const SizedBox());
    await base.pumpHost(
      tester,
      settings: copySettings(baseSettings, setupComplete: true, gitSplitSuggestions: split, gitUndo: false),
      body: sidebar(width: width, scale: scale, direction: direction),
    );
    await base.settle(tester);
    return repo;
  }

  FakeGitRepo repoWith(List<GitChangedFile> files, {bool protected = false}) =>
      FakeGitRepo(files: files, remotes: origin, protectedBranch: protected)..simulateIndex = true;

  Future<void> openDialog(WidgetTester tester) async {
    await tester.ensureVisible(splitButton);
    await tester.tap(splitButton);
    await base.settle(tester, 4);
  }

  Future<void> accept(WidgetTester tester) async {
    await tester.tap(confirm);
    await base.settle(tester, 6);
    await base.drainToasts(tester);
  }

  List<String> commitCalls(FakeGitRepo repo) => [
    for (final c in repo.calls)
      if (c.startsWith('commit:')) c,
  ];

  group('Split into commits', () {
    testWidgets('is offered only when the changes are worth splitting and the switch is on', (tester) async {
      await pump(tester, repoWith([f('scripts/a.gd'), f('scripts/b.gd')]));
      expect(splitButton, findsNothing);
      await pump(tester, repoWith(threeGroups()), split: false);
      expect(splitButton, findsNothing);
      await pump(tester, repoWith(threeGroups()));
      expect(splitButton, findsOneWidget);
      expect(find.text(g('split_action')), findsOneWidget);
    });

    testWidgets('is not offered on a protected branch, mid merge or with conflicts', (tester) async {
      await pump(tester, repoWith(threeGroups(), protected: true));
      expect(splitButton, findsNothing);
      await pump(tester, repoWith(threeGroups())..merging = true);
      expect(splitButton, findsNothing);
      await pump(tester, repoWith(threeGroups())..conflicts = ['scripts/player.gd']);
      expect(splitButton, findsNothing);
    });

    testWidgets('accepting creates one commit per group with the typed messages in order and leaves the tree clean', (tester) async {
      final repo = await pump(tester, repoWith(threeGroups()));
      await openDialog(tester);
      expect(find.text(g('split_title')), findsWidgets);
      expect(messageField(0), findsOneWidget);
      expect(tester.widget<TextField>(messageField(0)).controller!.text, 'Update scripts in scripts');
      await tester.enterText(messageField(0), 'Rework player and enemy scripts');
      await tester.enterText(messageField(2), 'Add hero art');
      await tester.pump();
      await accept(tester);
      expect(commitCalls(repo), ['commit:Rework player and enemy scripts', 'commit:Update scenes in levels', 'commit:Add hero art']);
      expect(repo.commitFiles, [
        ['scripts/player.gd', 'scripts/enemy.gd'],
        ['levels/one.tscn'],
        ['art/hero.png', 'art/hero.png.import'],
      ]);
      expect(repo.files, isEmpty);
      expect(find.text(ghTr('git:split_done', count: 3)), findsOneWidget);
    });

    testWidgets('a skipped group stays uncommitted, and what was staged stays staged', (tester) async {
      final files = [f('scripts/player.gd', 'M '), f('scripts/enemy.gd'), f('levels/one.tscn', 'M '), f('art/hero.png', '??')];
      final repo = await pump(tester, repoWith(files));
      await openDialog(tester);
      await tester.tap(find.byKey(const ValueKey('git-split-include-1')));
      await tester.pump();
      expect(find.text(ghTr('git:split_confirm', count: 2)), findsOneWidget);
      await accept(tester);
      expect(commitCalls(repo), ['commit:Update scripts in scripts', 'commit:Add assets in art']);
      expect(repo.files.map((x) => '${x.status}${x.path}'), ['M levels/one.tscn'], reason: 'the skipped scene is still staged');
    });

    testWidgets('merge into previous makes one commit out of two groups', (tester) async {
      final repo = await pump(tester, repoWith(threeGroups()));
      await openDialog(tester);
      expect(find.byKey(const ValueKey('git-split-merge-0')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('git-split-merge-1')));
      await tester.pump();
      await accept(tester);
      expect(repo.commitFiles, [
        ['scripts/player.gd', 'scripts/enemy.gd', 'levels/one.tscn'],
        ['art/hero.png', 'art/hero.png.import'],
      ]);
    });

    testWidgets('an empty message blocks the confirm button', (tester) async {
      final repo = await pump(tester, repoWith(threeGroups()));
      await openDialog(tester);
      await tester.enterText(messageField(1), '   ');
      await tester.pump();
      expect(tester.widget<GhButton>(confirm).onPressed, isNull);
      expect(commitCalls(repo), isEmpty);
    });

    testWidgets('a renamed file is staged with both halves', (tester) async {
      final repo = await pump(tester, repoWith([f('old/a.gd -> new/a.gd', 'R '), f('levels/one.tscn'), f('art/x.png', '??')]));
      await openDialog(tester);
      await accept(tester);
      expect(repo.calls.where((c) => c.startsWith('stage:') && c.contains('a.gd')), ['stage:old/a.gd', 'stage:new/a.gd']);
      expect(repo.files, isEmpty);
    });

    testWidgets('a failing commit midway stops and reports which groups landed', (tester) async {
      final repo = await pump(tester, repoWith(threeGroups())..failCommitAt = 2);
      await openDialog(tester);
      await accept(tester);
      expect(commitCalls(repo), ['commit:Update scripts in scripts']);
      expect(repo.files.map((x) => x.path), [
        'levels/one.tscn',
        'art/hero.png',
        'art/hero.png.import',
      ], reason: 'nothing else was committed or lost');
      expect(
        find.text(
          ghTr(
            'git:split_stopped',
            count: 1,
            args: {'message': 'Update scenes in levels', 'error': 'pre-commit hook failed', 'landed': 'Update scripts in scripts'},
          ),
        ),
        findsOneWidget,
      );
    });

    testWidgets('the bar and the dialog do not overflow at 280 px, 1.3x text and RTL', (tester) async {
      for (final direction in [TextDirection.ltr, TextDirection.rtl]) {
        await pump(tester, repoWith(threeGroups()), width: 280, scale: 1.3, direction: direction);
        expect(tester.takeException(), isNull);
        await openDialog(tester);
        expect(find.byKey(const ValueKey('git-split-message-0')), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    });
  });

  group('split dialog group inclusion', () {
    testWidgets('a group that is left out is not folded into one that is included', (tester) async {
      await pump(tester, repoWith(threeGroups()));
      await openDialog(tester);
      await tester.tap(find.byKey(const ValueKey('git-split-include-1')));
      await tester.pump();
      expect(tester.widget<GhButton>(find.byKey(const ValueKey('git-split-merge-1'))).onPressed, isNull);
      expect(tester.widget<GhButton>(find.byKey(const ValueKey('git-split-merge-2'))).onPressed, isNull);
      await tester.tap(find.byKey(const ValueKey('git-split-include-2')));
      await tester.pump();
      expect(tester.widget<GhButton>(find.byKey(const ValueKey('git-split-merge-2'))).onPressed, isNotNull);
    });
  });
}
