import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:godothub/git/commit_graph.dart';
import 'package:godothub/git/commit_playtime.dart';
import 'package:godothub/logic/commit_playtime.dart';
import 'package:godothub/logic/settings_copy.dart';
import 'package:godothub/src/rust/api/types.dart';
import 'package:godothub/state/settings.dart';
import 'package:material_ui/material_ui.dart';

import '../support/fake_git.dart';
import '../support/fake_rust.dart';
import '../support/settings_fakes.dart';
import '../ui/controls_test.dart' show host;
import '../ui/i18n_setup.dart';

String h(String s) => s.padRight(40, '0');
int sec(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
GitLogEntry entry(String hash, List<String> parents) =>
    GitLogEntry(hash: h(hash), parents: [for (final p in parents) h(p)], message: 'commit $hash', author: 'dev', date: 'today');

final day1 = DateTime(2026, 9, 1);
final day2 = DateTime(2026, 9, 2);

/// Daily totals only (sessions are long gone): 1h on Sep 1, 1h on Sep 2, with one far later session so nothing is exact.
final oldTime = ProjectTime(
  sessions: [TimeSession(startMs: DateTime(2026, 11, 20, 10).toUtc().millisecondsSinceEpoch, seconds: 600)],
  daily: const {'2026-09-01': 3600, '2026-09-02': 3600},
);

/// What the core would report for [t]: its sessions as spans and its daily totals.
ProjectTimeSessions tracked(ProjectTime? t) => ProjectTimeSessions(
  sessions: [for (final s in t?.sessions ?? <TimeSession>[]) TimeSessionSpan(startMs: s.startMs, endMs: s.endMs)],
  daily: [for (final e in (t?.daily ?? <String, int>{}).entries) DailyTime(date: e.key, seconds: BigInt.from(e.value))],
);

late FakeGitRepo repo;
late FakeRustApi rust;

/// Hashes asked of the core, in order.
List<String> get requested => [for (final call in repo.commitTimeCalls) ...call];

Widget app(Widget child, {AppSettings? settings}) =>
    ProviderScope(overrides: [fakeSettings(() => settings ?? defaultSettings)], child: host(child));

Widget graph(List<GitLogEntry> commits, CommitPlaytimeResolver resolver) => CommitGraph(
  commits: commits,
  trailing: (c) => CommitPlaytimeChip(resolver: resolver, hash: c.hash),
);

void main() {
  setUp(() async {
    await setUpTestI18n();
    repo = FakeGitRepo();
    rust = installFakeRust();
    repo.install(rust);
  });

  void fake(ProjectTime? time, Map<String, CommitStamp> stamps) {
    repo.timeSessions = tracked(time);
    repo.commitTimeOverrides = {
      for (final e in stamps.entries) e.key: CommitTime(hash: e.key, timestamp: e.value.timeSeconds, parents: e.value.parents),
    };
  }

  testWidgets('history row shows the approximate chip and tooltip explains the window', (tester) async {
    fake(oldTime, {
      h('c'): CommitStamp(timeSeconds: sec(day2), parents: [h('p')]),
      h('p'): CommitStamp(timeSeconds: sec(day1)),
    });
    final resolver = CommitPlaytimeResolver('/repo');
    await tester.pumpWidget(
      app(
        graph([
          entry('c', ['p']),
        ], resolver),
      ),
    );
    await tester.pumpAndSettle();
    final chip = find.byKey(const ValueKey('commit-playtime-chip'));
    expect(chip, findsOneWidget);
    expect(find.text('≈ 1h'), findsOneWidget);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(chip));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('previous commit'), findsOneWidget);
    expect(find.textContaining('Approximate'), findsOneWidget);
  });

  testWidgets('a chip that is built again shows its value in the first frame', (tester) async {
    fake(oldTime, {
      h('c'): CommitStamp(timeSeconds: sec(day2), parents: [h('p')]),
      h('p'): CommitStamp(timeSeconds: sec(day1)),
    });
    final resolver = CommitPlaytimeResolver('/repo');
    final commits = [
      entry('c', ['p']),
    ];
    await tester.pumpWidget(app(KeyedSubtree(key: const ValueKey('one'), child: graph(commits, resolver))));
    await tester.pumpAndSettle();
    expect(find.text('≈ 1h'), findsOneWidget);
    // Scrolling a row away and back, or any rebuild that makes new state, must not blank the chip while it asks again.
    await tester.pumpWidget(app(KeyedSubtree(key: const ValueKey('two'), child: graph(commits, resolver))));
    expect(find.text('≈ 1h'), findsOneWidget);
  });

  test('a resolver is kept for the same project and replaced for another', () {
    final first = CommitPlaytimeResolver('/repo');
    expect(identical(CommitPlaytimeResolver.keep(first, '/repo'), first), isTrue);
    expect(identical(CommitPlaytimeResolver.keep(first, '/other'), first), isFalse);
    expect(CommitPlaytimeResolver.keep(null, '/repo').projectPath, '/repo');
  });

  testWidgets('a refreshed log keeps the chips that were already shown', (tester) async {
    fake(oldTime, {
      h('c'): CommitStamp(timeSeconds: sec(day2), parents: [h('p')]),
      h('p'): CommitStamp(timeSeconds: sec(day1)),
    });
    var resolver = CommitPlaytimeResolver('/repo');
    await tester.pumpWidget(
      app(
        graph([
          entry('c', ['p']),
        ], resolver),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('≈ 1h'), findsOneWidget);
    final lookups = resolver.lookups;
    // The history tab gets a new list instance on every fetch; the project did not change.
    resolver = CommitPlaytimeResolver.keep(resolver, '/repo');
    await tester.pumpWidget(
      app(
        graph([
          entry('c', ['p']),
        ], resolver),
      ),
    );
    expect(find.text('≈ 1h'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.text('≈ 1h'), findsOneWidget);
    expect(resolver.lookups, lookups);
  });

  testWidgets('an exact value has no approximate marker', (tester) async {
    final start = DateTime(2026, 11, 20, 9);
    fake(
      ProjectTime(
        sessions: [TimeSession(startMs: start.toUtc().millisecondsSinceEpoch, seconds: 7800)],
        daily: const {},
      ),
      {
        h('c'): CommitStamp(timeSeconds: sec(start.add(const Duration(hours: 4))), parents: [h('p')]),
        h('p'): CommitStamp(timeSeconds: sec(start.subtract(const Duration(hours: 1)))),
      },
    );
    await tester.pumpWidget(
      app(
        graph([
          entry('c', ['p']),
        ], CommitPlaytimeResolver('/repo')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('2h 10m'), findsOneWidget);
    expect(find.textContaining('≈'), findsNothing);
  });

  testWidgets('no tracking data shows no chip and never asks git', (tester) async {
    fake(null, {});
    await tester.pumpWidget(
      app(
        graph([
          entry('c', ['p']),
        ], CommitPlaytimeResolver('/repo')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('commit-playtime-chip')), findsNothing);
    expect(requested, isEmpty);
    expect(repo.timeSessionCalls, ['/repo']);
  });

  testWidgets('the Settings switch hides the chip', (tester) async {
    fake(oldTime, {
      h('c'): CommitStamp(timeSeconds: sec(day2), parents: [h('p')]),
      h('p'): CommitStamp(timeSeconds: sec(day1)),
    });
    await tester.pumpWidget(
      app(
        graph([
          entry('c', ['p']),
        ], CommitPlaytimeResolver('/repo')),
        settings: copySettings(defaultSettings, gitPlaytimeLinks: false),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('commit-playtime-chip')), findsNothing);
    expect(requested, isEmpty);
  });

  testWidgets('5000 commits resolve only for the rows on screen, in one batch', (tester) async {
    final all = <String, CommitStamp>{};
    final commits = <GitLogEntry>[];
    for (var i = 0; i < 5000; i++) {
      final id = 'c${i.toString().padLeft(5, '0')}';
      final parent = i == 4999 ? null : 'c${(i + 1).toString().padLeft(5, '0')}';
      commits.add(entry(id, [?parent]));
      all[h(id)] = CommitStamp(timeSeconds: sec(day2) - i * 600, parents: [?parent == null ? null : h(parent)]);
    }
    fake(oldTime, all);
    final resolver = CommitPlaytimeResolver('/repo');
    tester.view.physicalSize = const Size(500, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(app(SizedBox(height: 600, child: SingleChildScrollView(child: graph(commits, resolver)))));
    await tester.pumpAndSettle();
    expect(requested, isNotEmpty);
    expect(requested.length, lessThan(100), reason: '${requested.length} lookups for 5000 rows');
    expect(resolver.lookups, lessThanOrEqualTo(2));
    expect(find.byKey(const ValueKey('commit-playtime-chip')), findsWidgets);
  });

  test('a merge commit measures from its first parent', () async {
    final start = DateTime(2026, 11, 20, 9);
    fake(
      ProjectTime(
        sessions: [TimeSession(startMs: start.toUtc().millisecondsSinceEpoch, seconds: 3600 * 5)],
        daily: const {},
      ),
      {
        h('m'): CommitStamp(timeSeconds: sec(start.add(const Duration(hours: 4))), parents: [h('a'), h('b')]),
        h('a'): CommitStamp(timeSeconds: sec(start.add(const Duration(hours: 3)))),
        h('b'): CommitStamp(timeSeconds: sec(start)),
      },
    );
    final r = await CommitPlaytimeResolver('/repo').resolve(h('m'));
    expect(r!.estimate.value, const Duration(hours: 1));
    expect(r.from, DateTime.fromMillisecondsSinceEpoch(sec(start.add(const Duration(hours: 3))) * 1000));
  });

  test('a root commit starts at the first tracked day', () async {
    fake(oldTime, {h('r'): CommitStamp(timeSeconds: sec(day2.add(const Duration(days: 1))))});
    final r = await CommitPlaytimeResolver('/repo').resolve(h('r'));
    expect(r!.from, isNull);
    expect(r.estimate.value, const Duration(hours: 2));
    expect(r.estimate.approximate, isTrue);
  });

  testWidgets('the details modal line shows the value and its window', (tester) async {
    fake(oldTime, {
      h('c'): CommitStamp(timeSeconds: sec(day2), parents: [h('p')]),
      h('p'): CommitStamp(timeSeconds: sec(day1)),
    });
    await tester.pumpWidget(app(CommitPlaytimeDetail(projectPath: '/repo', hash: h('c'))));
    await tester.pumpAndSettle();
    expect(find.textContaining('Tracked play time: ≈ 1h'), findsOneWidget);
    expect(find.textContaining('previous commit'), findsOneWidget);
  });

  test('a lookup that failed is asked again, not remembered as no answer', () async {
    fake(oldTime, {h('r'): CommitStamp(timeSeconds: sec(day2.add(const Duration(days: 1))))});
    var failing = true;
    final answer = repo.commitTimeOverrides;
    rust.on('crateApiGitGitCommitTimes', ({required String path, required List<String> hashes}) async {
      if (failing) throw 'repository busy';
      return [
        for (final hash in hashes)
          if (answer.containsKey(hash)) answer[hash]!,
      ];
    });
    final resolver = CommitPlaytimeResolver('/repo');
    expect(await resolver.resolve(h('r')), isNull);
    expect(resolver.answered(h('r')), isFalse);
    failing = false;
    expect(await resolver.resolve(h('r')), isNotNull);
  });
}
