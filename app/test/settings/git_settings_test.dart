import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:godothub/design/design.dart';
import 'package:godothub/logic/git_features.dart';
import 'package:godothub/logic/settings_category_nav.dart';
import 'package:godothub/logic/settings_copy.dart';
import 'package:godothub/modals/git_auth_modal.dart';
import 'package:godothub/settings/categories/git_accounts_section.dart';
import 'package:godothub/settings/categories/git_settings.dart';
import 'package:godothub/src/rust/api/dto.dart' as dto;
import 'package:godothub/versions/version_settings.dart';
import 'package:godothub/settings/settings_view.dart';
import 'package:godothub/src/rust/api/types.dart';
import 'package:godothub/src/ui_prefs.dart';
import 'package:godothub/state/section_search.dart';
import 'package:godothub/ui/controls/text_input.dart';
import 'package:godothub/ui/controls/toggle.dart';
import 'package:godothub/ui/core/i18n.dart';
import 'package:godothub/ui/feedback/toast_host.dart';
import 'package:material_ui/material_ui.dart';

import '../projects/project_actions_test.dart' as base;
import '../support/fake_rust.dart';
import '../support/settings_fakes.dart';
import '../titlebar_test.dart' show baseSettings;
import '../ui/i18n_setup.dart';

late FakeRustApi rust;
final calls = <String>[];
GitAuthState _auth = const GitAuthState(pats: []);

String ts(String key, {Map<String, Object?> args = const {}}) => ghTr('settings:$key', args: args);

const _labelKeys = <GitFeature, String>{
  GitFeature.autoFetch: 'git_feat_auto_fetch',
  GitFeature.undo: 'git_feat_undo',
  GitFeature.safeDiscard: 'git_feat_safe_discard',
  GitFeature.splitSuggestions: 'git_feat_split_suggestions',
  GitFeature.prStatus: 'git_feat_pr_status',
  GitFeature.assetPreview: 'git_feat_asset_preview',
  GitFeature.versionSnapshot: 'git_feat_version_snapshot',
  GitFeature.playtimeLinks: 'git_feat_playtime_links',
  GitFeature.worktreeBranches: 'git_feat_worktree_branches',
  GitFeature.precommitCheck: 'git_feat_precommit_check',
  GitFeature.sceneDiff: 'git_feat_scene_diff',
  GitFeature.sceneMerge: 'git_feat_scene_merge',
};

/// Every feature that has a switch. Hygiene checks has none while the feature does not exist; its setting stays for compatibility.
final _switched = GitFeature.values.where((f) => f != GitFeature.hygieneChecks).toList();

Finder switchFor(GitFeature f) => find.byWidgetPredicate((w) => w is GhToggle && w.label == ts(_labelKeys[f]!));

Future<(List<AppSettings>, ProviderContainer)> pumpGit(WidgetTester tester, {AppSettings? settings}) async {
  tester.view.physicalSize = const Size(1200, 3000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final saved = <AppSettings>[];
  late ProviderContainer container;
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        fakeSettings(
          () => settings ?? copySettings(baseSettings, setupComplete: true),
          onSave: (next) {
            saved.add(next);
            return next;
          },
        ),
      ],
      child: MaterialApp(
        theme: GhTheme.defaults().toThemeData(),
        home: Scaffold(
          body: GhToastHost(
            child: Consumer(
              builder: (context, ref, _) {
                container = ProviderScope.containerOf(context);
                return const SingleChildScrollView(child: GitSettings());
              },
            ),
          ),
        ),
      ),
    ),
  );
  await base.settle(tester, 4);
  return (saved, container);
}

void main() {
  setUpAll(() async {
    await base.loadFont('Inter', ['assets/fonts/inter-latin.ttf']);
    await base.loadFont('MapleMono', ['assets/fonts/maple-mono-nf-400.ttf', 'assets/fonts/maple-mono-nf-500.ttf']);
  });
  setUp(setUpTestI18n);
  setUp(() {
    rust = installFakeRust();
    calls.clear();
    _auth = const GitAuthState(pats: []);
    rust
      ..on('crateApiGitAuthGetGitAuthState', () async => _auth)
      ..on('crateApiGitAuthDisconnectGitAuth', ({required String provider}) async {
        calls.add('disconnect:$provider');
        _auth = GitAuthState(
          github: provider == 'github' ? null : _auth.github,
          gitlab: provider == 'gitlab' ? null : _auth.gitlab,
          pats: _auth.pats,
        );
      })
      ..on('crateApiGitAuthStartDeviceFlow', ({required String provider, String? baseUrl, String? clientId}) async {
        calls.add('start:$provider:$baseUrl:$clientId');
        return DeviceFlowStart(
          provider: provider,
          deviceCode: 'dev',
          userCode: 'ABCD-1234',
          verificationUri: 'https://example.com/device',
          verificationUriComplete: '',
          interval: BigInt.from(5),
          expiresIn: BigInt.from(900),
        );
      })
      ..on('crateApiDtoPollDeviceFlow', ({required String provider, required String deviceCode, String? baseUrl, String? clientId}) async {
        return const dto.DeviceFlowPoll(status: dto.DeviceFlowStatus.pending);
      });
    UiPrefsStore.instance = UiPrefsStore(MemoryUiPrefsBackend());
    consumePendingSettingsCategory();
  });

  test('git category appears in the rail between integrations and data', () {
    final ids = settingsCategories.map((c) => c.$1).toList();
    expect(ids.indexOf('git'), ids.indexOf('integrations') + 1);
    expect(ids.indexOf('data'), ids.indexOf('git') + 1);
    expect(settingsCategoryLabel('git'), ts('git'));
    expect(settingsCategoryContent('git'), isA<GitSettings>());
  });

  test('every feature has its own label key', () {
    expect(_labelKeys.keys.toSet(), _switched.toSet());
    expect(_labelKeys.values.toSet().length, _switched.length);
  });

  testWidgets('there is no switch for the repository hygiene setting, which has no feature behind it', (tester) async {
    await pumpGit(tester);
    expect(find.byWidgetPredicate((w) => w is GhToggle && w.label == ts('git_feat_hygiene_checks')), findsNothing);
  });

  testWidgets('each feature switch toggles its field and persists', (tester) async {
    final (saved, _) = await pumpGit(tester);
    for (final f in _switched) {
      final before = gitFeatureOn(saved.isEmpty ? copySettings(baseSettings, setupComplete: true) : saved.last, f);
      expect(switchFor(f), findsOneWidget, reason: '$f');
      expect(tester.widget<GhToggle>(switchFor(f)).checked, before, reason: '$f shows its value');
      await tester.tap(switchFor(f));
      await base.settle(tester, 3);
      expect(gitFeatureOn(saved.last, f), !before, reason: '$f flipped');
    }
  });

  testWidgets('hovering the info icon next to a switch shows what it does; undo has none', (tester) async {
    await pumpGit(tester);
    String infoOf(GitFeature f) => ts('${_labelKeys[f]!}_info');
    for (final f in _switched.where((f) => f != GitFeature.undo)) {
      expect(find.bySemanticsLabel(infoOf(f)), findsOneWidget, reason: '$f has an info icon');
    }
    expect(find.bySemanticsLabel(infoOf(GitFeature.safeDiscard)), findsOneWidget);
    expect(find.text(infoOf(GitFeature.safeDiscard)), findsNothing);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(find.bySemanticsLabel(infoOf(GitFeature.safeDiscard))));
    await base.settle(tester, 6);
    expect(find.text(infoOf(GitFeature.safeDiscard)), findsOneWidget);
  });

  testWidgets("searching 'undo' shows only the undo switch", (tester) async {
    final (_, container) = await pumpGit(tester);
    container.read(sectionSearchProvider.notifier).setQuery('undo');
    await base.settle(tester, 3);
    expect(switchFor(GitFeature.undo), findsOneWidget);
    for (final f in _switched.where((f) => f != GitFeature.undo)) {
      expect(switchFor(f), findsNothing, reason: '$f');
    }
  });

  testWidgets('the pre-commit command field is disabled while its switch is off', (tester) async {
    final (saved, _) = await pumpGit(tester, settings: copySettings(baseSettings, setupComplete: true, gitPrecommitCheck: false));
    final field = find.byKey(const ValueKey('git-precommit-command'));
    expect(tester.widget<GhTextInput>(field).enabled, isFalse);
    await tester.tap(switchFor(GitFeature.precommitCheck));
    await base.settle(tester, 3);
    expect(saved.last.gitPrecommitCheck, isTrue);
    expect(tester.widget<GhTextInput>(field).enabled, isTrue);
    await tester.enterText(find.descendant(of: field, matching: find.byType(EditableText)), 'dart analyze');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await base.settle(tester, 3);
    expect(saved.last.gitPrecommitCommand, 'dart analyze');
  });

  group('accounts', () {
    testWidgets('signed out: GitHub and GitLab cards with connect buttons, accounts first', (tester) async {
      await pumpGit(tester);
      expect(find.byType(GitAccountsSection), findsOneWidget);
      expect(find.text(ts('git_sign_in_github')), findsOneWidget);
      expect(find.text(ts('git_sign_in_gitlab')), findsOneWidget);
      expect(find.text(ts('git_disconnect')), findsNothing);
      expect(find.byType(GithubTokenField), findsOneWidget);
      final accountsY = tester.getTopLeft(find.byType(GitAccountsSection)).dy;
      expect(accountsY, lessThan(tester.getTopLeft(switchFor(GitFeature.autoFetch)).dy));
    });

    testWidgets('connecting GitHub opens the device-flow modal with provider github', (tester) async {
      await pumpGit(tester);
      await tester.tap(find.text(ts('git_sign_in_github')));
      await base.settle(tester);
      expect(find.byType(GitAuthModal), findsOneWidget);
      expect(tester.widget<GitAuthModal>(find.byType(GitAuthModal)).provider, 'github');
      expect(calls, ['start:github:null:null']);
    });

    testWidgets('connecting self-hosted GitLab passes the base url and client id', (tester) async {
      await pumpGit(tester);
      await tester.enterText(find.bySemanticsLabel(ts('git_self_hosted_url_placeholder')), ' https://git.example.com ');
      await tester.enterText(find.bySemanticsLabel(ts('git_self_hosted_client_id')), 'cid');
      await base.settle(tester, 2);
      await tester.tap(find.text(ts('git_sign_in_self_hosted')));
      await base.settle(tester);
      final modal = tester.widget<GitAuthModal>(find.byType(GitAuthModal));
      expect((modal.provider, modal.baseUrl, modal.clientId), ('gitlab', 'https://git.example.com', 'cid'));
    });

    testWidgets('disconnect clears the account and the card returns to signed out', (tester) async {
      _auth = const GitAuthState(
        github: GitAccountInfo(username: 'octo'),
        pats: [],
      );
      await pumpGit(tester);
      expect(find.text(ts('git_connected_as', args: {'username': 'octo'})), findsOneWidget);
      expect(find.byType(GithubTokenField), findsNothing);
      await tester.tap(find.text(ts('git_disconnect')));
      await base.settle(tester);
      expect(calls, isEmpty);
      await tester.tap(find.text(ts('git_disconnect')).last);
      await base.settle(tester);
      expect(calls, ['disconnect:github']);
      expect(find.text(ts('git_connected_as', args: {'username': 'octo'})), findsNothing);
      expect(find.text(ts('git_sign_in_github')), findsOneWidget);
    });

    testWidgets('personal access tokens can be added and removed', (tester) async {
      rust
        ..on('crateApiGitAuthSaveGitPat', ({required String host, required String username, required String token}) async {
          calls.add('pat:$host:$username:$token');
          _auth = GitAuthState(
            pats: [GitPatInfo(host: host, username: username)],
          );
        })
        ..on('crateApiGitAuthRemoveGitPat', ({required String host}) async {
          calls.add('remove:$host');
          _auth = const GitAuthState(pats: []);
        });
      await pumpGit(tester);
      expect(find.text(ts('git_pat_empty')), findsOneWidget);
      await tester.tap(find.text(ts('git_pat_add')));
      await base.settle(tester);
      await tester.enterText(find.bySemanticsLabel(ts('git_pat_host_placeholder')), 'git.example.com');
      await tester.enterText(find.bySemanticsLabel(ts('git_pat_username')), 'me');
      await tester.enterText(find.bySemanticsLabel(ts('git_pat_token')), 'secret');
      await tester.tap(find.text(ts('git_pat_save')));
      await base.settle(tester);
      expect(calls, ['pat:git.example.com:me:secret']);
      await tester.tap(find.bySemanticsLabel(ts('git_pat_remove')));
      await base.settle(tester);
      expect(calls.last, startsWith('pat:'));
      await tester.tap(find.text(ts('git_pat_remove')).last);
      await base.settle(tester);
      expect(calls.last, 'remove:git.example.com');
      expect(find.text(ts('git_pat_empty')), findsOneWidget);
    });

    testWidgets('settings search finds the accounts rows and hides the switches', (tester) async {
      final (_, container) = await pumpGit(tester);
      container.read(sectionSearchProvider.notifier).setQuery('gitlab');
      await base.settle(tester, 3);
      expect(find.byType(GitAccountsSection), findsOneWidget);
      expect(find.text(ts('git_sign_in_gitlab')), findsOneWidget);
      expect(switchFor(GitFeature.undo), findsNothing);
    });

    test('integrations no longer owns the sign-in cards', () {
      final source = File('lib/settings/categories/integrations_settings.dart').readAsStringSync();
      expect(source, isNot(contains('git_sign_in_github')));
      expect(source, isNot(contains('GithubTokenField')));
    });
  });
}
