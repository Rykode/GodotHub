import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:godothub/git/git_sidebar.dart';
import 'package:godothub/logic/settings_copy.dart';
import 'package:godothub/src/rust/api/types.dart';
import 'package:godothub/state/projects.dart' show copyProject;
import 'package:godothub/src/ui_prefs.dart';
import 'package:godothub/ui/core/i18n.dart';
import 'package:material_ui/material_ui.dart';

import '../projects/project_actions_test.dart' as base;
import '../support/fake_git.dart';
import '../support/fake_rust.dart';
import '../titlebar_test.dart' show baseSettings;
import '../ui/i18n_setup.dart';

String g(String key, [Map<String, Object?> args = const {}]) => ghTr('git:$key', args: args);

GitChangedFile f(String path, [String status = ' M']) => GitChangedFile(path: path, status: status);

const origin = [GitRemoteInfo(name: 'origin', webUrl: 'https://github.com/me/game', repoName: 'me/game')];
const command = 'godot --headless --path . --quit';

PrecommitResult failing({String output = 'ERROR: parse error at player.gd:12', int? code = 1, bool timedOut = false, String error = ''}) =>
    PrecommitResult(ok: false, exitCode: code, outputTail: output, truncated: false, timedOut: timedOut, error: error);

Finder key(String k) => find.byKey(ValueKey(k));

Widget sidebar({double width = 380}) => Directionality(
  textDirection: TextDirection.ltr,
  child: SizedBox(
    width: width,
    height: 800,
    child: GitSidebar(project: base.demo, onClose: () {}, onRefresh: () {}),
  ),
);

/// A sidebar whose project can be switched from the test, the way the app swaps projects under an open sidebar.
Widget switchable(ValueNotifier<Project> project) => Directionality(
  textDirection: TextDirection.ltr,
  child: SizedBox(
    width: 380,
    height: 800,
    child: ValueListenableBuilder<Project>(
      valueListenable: project,
      builder: (context, p, _) => GitSidebar(project: p, onClose: () {}, onRefresh: () {}),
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

  Future<FakeGitRepo> pump(WidgetTester tester, FakeGitRepo repo, {bool on = true, String cmd = command, bool split = false}) async {
    repo.install(rust);
    await tester.pumpWidget(const SizedBox());
    await base.drainToasts(tester);
    await base.pumpHost(
      tester,
      settings: copySettings(
        baseSettings,
        setupComplete: true,
        gitPrecommitCheck: on,
        gitPrecommitCommand: cmd,
        gitSplitSuggestions: split,
        gitUndo: false,
      ),
      body: sidebar(),
    );
    await base.settle(tester);
    return repo;
  }

  FakeGitRepo repoWith([List<GitChangedFile>? files]) =>
      FakeGitRepo(files: files ?? [f('scripts/player.gd')], remotes: origin)..simulateIndex = true;

  Future<void> commit(WidgetTester tester, [String message = 'Fix player']) async {
    await tester.enterText(find.descendant(of: key('git-commit-message'), matching: find.byType(TextField)), message);
    await tester.pump();
    await tester.ensureVisible(key('git-commit-button'));
    await tester.tap(key('git-commit-button'));
    await base.settle(tester, 6);
    await base.drainToasts(tester);
  }

  List<String> commitCalls(FakeGitRepo repo) => [
    for (final c in repo.calls)
      if (c.startsWith('commit:')) c,
  ];

  group('Pre-commit check', () {
    testWidgets('a passing check runs once with the 60 second timeout and the commit lands', (tester) async {
      final repo = await pump(tester, repoWith());
      await commit(tester);
      expect(repo.precommitCalls, ['$command|60']);
      expect(commitCalls(repo), ['commit:Fix player']);
      expect(key('git-precommit-panel'), findsNothing);
    });

    testWidgets("commit with a failing check is blocked and shows output with 'Commit anyway'", (tester) async {
      final repo = await pump(tester, repoWith());
      repo.precommitResult = failing();
      await commit(tester);
      expect(commitCalls(repo), isEmpty);
      expect(key('git-precommit-panel'), findsOneWidget);
      expect(find.text('ERROR: parse error at player.gd:12', findRichText: true), findsOneWidget);
      expect(find.text(g('precommit_exit_code', {'code': 1})), findsOneWidget);
      expect(find.text(g('precommit_commit_anyway')), findsOneWidget);
      expect(find.text(g('precommit_close')), findsOneWidget);
      // The commit button stays off while the panel is up.
      await tester.tap(key('git-commit-button'), warnIfMissed: false);
      await base.settle(tester);
      expect(repo.precommitCalls, hasLength(1));
    });

    testWidgets('Commit anyway commits', (tester) async {
      final repo = await pump(tester, repoWith());
      repo.precommitResult = failing();
      await commit(tester);
      await tester.ensureVisible(key('git-precommit-anyway'));
      await tester.tap(key('git-precommit-anyway'));
      await base.settle(tester, 6);
      await base.drainToasts(tester);
      expect(commitCalls(repo), ['commit:Fix player']);
      expect(key('git-precommit-panel'), findsNothing);
    });

    testWidgets('Close drops the panel without committing', (tester) async {
      final repo = await pump(tester, repoWith());
      repo.precommitResult = failing();
      await commit(tester);
      await tester.ensureVisible(key('git-precommit-close'));
      await tester.tap(key('git-precommit-close'));
      await base.settle(tester);
      expect(key('git-precommit-panel'), findsNothing);
      expect(commitCalls(repo), isEmpty);
    });

    testWidgets('the copy button puts the output on the clipboard', (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      final repo = await pump(tester, repoWith());
      repo.precommitResult = failing(output: 'line one\nline two\n');
      await commit(tester);
      await tester.tap(key('git-precommit-copy'));
      await tester.pump();
      expect(copied, 'line one\nline two');
      await base.drainToasts(tester);
    });

    testWidgets('an empty command skips the check', (tester) async {
      final repo = await pump(tester, repoWith(), cmd: '   ');
      repo.precommitResult = failing();
      await commit(tester);
      expect(repo.precommitCalls, isEmpty);
      expect(commitCalls(repo), ['commit:Fix player']);
    });

    testWidgets('the disabled flag skips the check', (tester) async {
      final repo = await pump(tester, repoWith(), on: false);
      repo.precommitResult = failing();
      await commit(tester);
      expect(repo.precommitCalls, isEmpty);
      expect(commitCalls(repo), ['commit:Fix player']);
    });

    testWidgets('nothing to commit skips the check', (tester) async {
      final repo = await pump(tester, repoWith(const []));
      await commit(tester);
      expect(repo.precommitCalls, isEmpty);
    });

    testWidgets('a timeout blocks the commit and says so', (tester) async {
      final repo = await pump(tester, repoWith());
      repo.precommitResult = failing(output: 'partial', code: null, timedOut: true, error: 'did not finish within 60 seconds');
      await commit(tester);
      expect(commitCalls(repo), isEmpty);
      expect(key('git-precommit-timeout-note'), findsOneWidget);
      expect(find.text(g('precommit_timed_out', {'seconds': 60})), findsOneWidget);
      expect(key('git-precommit-exit-code'), findsNothing);
    });

    testWidgets('a missing executable shows the error clearly', (tester) async {
      final repo = await pump(tester, repoWith());
      repo.precommitResult = failing(output: '', code: null, error: 'Command not found: godot');
      await commit(tester);
      expect(commitCalls(repo), isEmpty);
      expect(find.text(g('precommit_not_run')), findsOneWidget);
      expect(find.text('Command not found: godot'), findsOneWidget);
      expect(find.text(g('precommit_commit_anyway')), findsOneWidget);
    });

    testWidgets('a backend error blocks the commit with its message', (tester) async {
      final repo = await pump(tester, repoWith());
      repo.precommitError = 'backend exploded';
      await commit(tester);
      expect(commitCalls(repo), isEmpty);
      expect(find.textContaining('backend exploded'), findsOneWidget);
    });

    testWidgets('progress shows while it runs and Cancel stops the commit', (tester) async {
      final repo = await pump(tester, repoWith());
      repo.precommitGate = Completer<void>();
      await commit(tester);
      expect(key('git-precommit-running'), findsOneWidget);
      expect(find.text(g('precommit_running')), findsOneWidget);
      await tester.tap(key('git-precommit-cancel'));
      await base.settle(tester);
      expect(key('git-precommit-running'), findsNothing);
      repo.precommitGate!.complete();
      await base.settle(tester);
      expect(commitCalls(repo), isEmpty);
      expect(key('git-precommit-panel'), findsNothing);
    });

    testWidgets('switching project while the check runs drops it and nothing is committed on the new project', (tester) async {
      final repo = repoWith()..install(rust);
      final project = ValueNotifier(base.demo);
      await tester.pumpWidget(const SizedBox());
      await base.drainToasts(tester);
      await base.pumpHost(
        tester,
        settings: copySettings(baseSettings, setupComplete: true, gitPrecommitCheck: true, gitPrecommitCommand: command, gitUndo: false),
        body: switchable(project),
      );
      await base.settle(tester);
      repo.precommitGate = Completer<void>();
      await commit(tester);
      expect(key('git-precommit-running'), findsOneWidget);
      project.value = copyProject(base.demo, path: '${base.demo.path}-other');
      await base.settle(tester, 4);
      expect(key('git-precommit-running'), findsNothing, reason: 'the check of project A does not follow the user to B');
      repo.precommitGate!.complete();
      await base.settle(tester, 6);
      await base.drainToasts(tester);
      expect(commitCalls(repo), isEmpty);
      expect(key('git-precommit-panel'), findsNothing);
    });

    testWidgets("a failure panel of one project is gone after switching, and 'Commit anyway' cannot commit on the other", (tester) async {
      final repo = repoWith()..install(rust);
      final project = ValueNotifier(base.demo);
      await tester.pumpWidget(const SizedBox());
      await base.drainToasts(tester);
      await base.pumpHost(
        tester,
        settings: copySettings(baseSettings, setupComplete: true, gitPrecommitCheck: true, gitPrecommitCommand: command, gitUndo: false),
        body: switchable(project),
      );
      await base.settle(tester);
      repo.precommitResult = failing();
      await commit(tester);
      expect(key('git-precommit-panel'), findsOneWidget);
      project.value = copyProject(base.demo, path: '${base.demo.path}-other');
      await base.settle(tester, 6);
      expect(key('git-precommit-panel'), findsNothing);
      expect(key('git-precommit-anyway'), findsNothing);
      expect(commitCalls(repo), isEmpty);
    });

    testWidgets('Cancel frees Commit at once, without waiting for the cancelled run to end', (tester) async {
      final repo = await pump(tester, repoWith());
      repo.precommitGate = Completer<void>();
      await commit(tester);
      await tester.tap(key('git-precommit-cancel'));
      await base.settle(tester);
      expect(key('git-precommit-running'), findsNothing);
      repo.precommitGate = null;
      await tester.tap(key('git-commit-button'));
      await base.settle(tester, 6);
      await base.drainToasts(tester);
      expect(repo.precommitCalls, hasLength(2), reason: 'the cancelled run is no longer waited for');
      expect(commitCalls(repo), ['commit:Fix player']);
    });

    testWidgets('a split runs the check once before all the groups, and a failure stops the split', (tester) async {
      final files = [
        f('scripts/player.gd'),
        f('scripts/enemy.gd'),
        f('levels/one.tscn'),
        f('art/hero.png', '??'),
        f('art/hero.png.import', '??'),
      ];
      final repo = await pump(tester, repoWith(files), split: true);
      repo.precommitResult = failing();
      await tester.ensureVisible(key('git-split-button'));
      await tester.tap(key('git-split-button'));
      await base.settle(tester, 4);
      await tester.tap(key('git-split-confirm'));
      await base.settle(tester, 6);
      expect(repo.precommitCalls, hasLength(1));
      expect(commitCalls(repo), isEmpty);
      await tester.ensureVisible(key('git-precommit-anyway'));
      await tester.tap(key('git-precommit-anyway'));
      await base.settle(tester, 8);
      await base.drainToasts(tester);
      expect(repo.precommitCalls, hasLength(1));
      expect(commitCalls(repo), hasLength(3));
    });
  });
}
