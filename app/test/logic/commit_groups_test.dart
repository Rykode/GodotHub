import 'package:flutter_test/flutter_test.dart';
import 'package:godothub/logic/commit_groups.dart';
import 'package:godothub/src/rust/api/types.dart';

GitChangedFile f(String path, [String status = ' M']) => GitChangedFile(path: path, status: status);

final mixed = [
  f('scripts/player.gd'),
  f('scripts/enemy.gd'),
  f('levels/one.tscn'),
  f('art/hero.png', '??'),
  f('art/hero.png.import', '??'),
];

void main() {
  group('suggestCommitGroups', () {
    test('groups by kind then folder', () {
      final groups = suggestCommitGroups([...mixed, f('art/tree.png', '??'), f('levels/two.tscn'), f('addons/x/tool.gd')]);
      expect([for (final g in groups) '${g.kind.name}:${g.folder}'], ['scripts:addons', 'scripts:scripts', 'scenes:levels', 'assets:art']);
      expect(groups.firstWhere((g) => g.folder == 'art').paths, ['art/hero.png', 'art/hero.png.import', 'art/tree.png']);
      expect(groups.firstWhere((g) => g.kind == CommitGroupKind.scenes).paths, ['levels/one.tscn', 'levels/two.tscn']);
    });

    test('config, docs and root files get their own kinds and the default messages say what changed', () {
      final groups = suggestCommitGroups([
        f('project.godot'),
        f('export_presets.cfg'),
        f('.gitignore'),
        f('README.md', '??'),
        f('notes.txt', '??'),
        f('main.gd'),
        f('old.gd', ' D'),
      ]);
      expect([for (final g in groups) g.kind], [CommitGroupKind.config, CommitGroupKind.scripts, CommitGroupKind.docs]);
      expect(groups[0].paths, hasLength(3));
      expect([for (final g in groups) g.label], ['Update project settings', 'Update scripts', 'Add docs']);
      expect(
        suggestCommitGroups([f('a/x.gd', ' D'), f('a/y.gd', ' D'), f('b/z.tscn', ' D'), f('c/q.png', ' D')])[0].label,
        'Remove scripts in a',
      );
    });

    test('sidecar files follow the file they belong to', () {
      expect(commitKindOf('a/player.gd.uid'), CommitGroupKind.scripts);
      expect(commitKindOf('a/hero.png.import'), CommitGroupKind.assets);
      expect(commitKindOf('Makefile'), CommitGroupKind.other);
      expect(commitKindOf('A/LEVEL.TSCN'), CommitGroupKind.scenes);
    });

    test('a single-folder small change gets no suggestion', () {
      expect(suggestCommitGroups([f('scripts/a.gd'), f('scripts/b.gd')]), isEmpty);
      expect(suggestCommitGroups([f('scripts/a.gd'), f('levels/b.tscn')]), isEmpty);
    });

    test('more than 15 files in several groups, or 3 groups of few files, are offered', () {
      expect(suggestCommitGroups([f('a.gd'), f('b/a.tscn'), f('c/a.png')]), hasLength(3));
      final many = [for (var i = 0; i < 16; i++) f(i.isEven ? 's/$i.gd' : 'l/$i.tscn')];
      expect(suggestCommitGroups(many), hasLength(2));
      expect(suggestCommitGroups([for (var i = 0; i < 40; i++) f('s/$i.gd')]), isEmpty, reason: 'one group is nothing to split');
    });

    test('a renamed file keeps both halves in one group, classified by the new path', () {
      final groups = suggestCommitGroups([
        f('old/player.gd -> new/player.gd', 'R '),
        f('my dir/a b.tscn" -> "my dir/c d.tscn', 'R '),
        f('x.png', '??'),
      ]);
      final scripts = groups.firstWhere((g) => g.kind == CommitGroupKind.scripts);
      expect(scripts.folder, 'new');
      expect(scripts.paths, ['old/player.gd', 'new/player.gd']);
      final scenes = groups.firstWhere((g) => g.kind == CommitGroupKind.scenes);
      expect(scenes.paths, ['my dir/a b.tscn', 'my dir/c d.tscn']);
      expect(changePaths(f('a -> "b c"', 'R ')), ['a', 'b c']);
      expect(changePaths(f('a -> b.gd')), ['a -> b.gd'], reason: 'only renames are split');
      expect(changePaths(f('new.gd', 'R ')), ['new.gd'], reason: 'a rename reported by its new path alone is one path');
      expect(changeTarget(f('old.gd -> new.gd', 'R ')), 'new.gd');
      expect(changeTarget(f('a.gd')), 'a.gd');
    });

    test('conflicted files are left out', () {
      final groups = suggestCommitGroups([f('a.gd', 'UU'), f('b.gd', 'AA'), f('c.tscn'), f('d.png', '??'), f('e.md', '??')]);
      expect(groups.expand((g) => g.paths), isNot(contains('a.gd')));
      expect(groups.expand((g) => g.paths), isNot(contains('b.gd')));
    });

    test('5000 files group in under 200 ms (loose, by count)', () {
      const dirs = ['art', 'levels', 'scripts', 'docs'];
      const exts = ['png', 'tscn', 'gd', 'md'];
      final files = [for (var i = 0; i < 5000; i++) f('${dirs[i % 4]}/dir${i % 50}/file$i.${exts[i % 4]}', '??')];
      final watch = Stopwatch()..start();
      final groups = suggestCommitGroups(files);
      watch.stop();
      expect(groups, hasLength(4));
      expect(groups.fold<int>(0, (n, g) => n + g.paths.length), 5000);
      expect(watch.elapsedMilliseconds, lessThan(200));
    });
  });

  group('executeSplit', () {
    late List<String> log;
    late List<String> staged;
    CommitGroup g(String label, List<String> paths) => CommitGroup(kind: CommitGroupKind.scripts, folder: '', label: label, paths: paths);

    Future<SplitCommitResult> run(
      List<CommitGroup> groups,
      List<GitChangedFile> before, {
      int? failCommit,
      bool failUnstage = false,
      List<String>? alreadyStaged,
    }) {
      log = [];
      staged = [...?alreadyStaged];
      var commits = 0;
      return executeSplit(
        groups: groups,
        before: before,
        unstageAll: () async {
          log.add('unstage');
          if (failUnstage) throw 'no HEAD';
          staged.clear();
        },
        stage: (p) async {
          log.add('stage:$p');
          staged.add(p);
        },
        commit: (m) async {
          commits++;
          if (commits == failCommit) throw 'hook failed';
          log.add('commit:$m:${staged.join('+')}');
          staged.clear();
        },
      );
    }

    test('a group that stages nothing is skipped, not an error, and the other groups still commit', () async {
      final committed = <String>[];
      var staged = <String>[];
      final r = await executeSplit(
        groups: [
          g('one', ['a']),
          g('only line endings', ['crlf.import']),
          g('three', ['c']),
        ],
        before: const [],
        unstageAll: () async => staged = [],
        // Git drops a line-ending-only change when it is staged.
        stage: (p) async {
          if (!p.endsWith('.import')) staged.add(p);
        },
        hasStaged: () async => staged.isNotEmpty,
        commit: (m) async => committed.add(m),
      );
      expect(r.ok, isTrue);
      expect(committed, ['one', 'three']);
      expect(r.landed.map((x) => x.label), ['one', 'three']);
      expect(r.skipped.map((x) => x.label), ['only line endings']);
    });

    test('commits each group in order, unstaging first', () async {
      final r = await run(
        [
          g('one', ['a', 'b']),
          g('two', ['c']),
        ],
        [f('a'), f('b'), f('c')],
      );
      expect(r.ok, isTrue);
      expect(r.landed.map((x) => x.label), ['one', 'two']);
      expect(log.where((e) => e.startsWith('commit')), ['commit:one:a+b', 'commit:two:c']);
      expect(log.first, 'unstage');
    });

    test('a skipped group stays uncommitted and keeps its staged state', () async {
      final before = [f('a', 'M '), f('b', 'M '), f('c'), f('d', 'A ')];
      final r = await run(
        [
          g('one', ['a']),
        ],
        before,
        alreadyStaged: ['a', 'b', 'd'],
      );
      expect(r.landed, hasLength(1));
      expect(staged, ['b', 'd'], reason: 'b and d were staged before and are not in a commit; c was not staged and stays so');
      expect(log.where((e) => e.startsWith('commit')), ['commit:one:a']);
    });

    test('a renamed file is staged by both halves and put back by both halves', () async {
      final before = [f('old.gd -> new.gd', 'R '), f('x.gd', 'M ')];
      final r = await run([
        g('x', ['x.gd']),
      ], before);
      expect(r.ok, isTrue);
      expect(staged, ['old.gd', 'new.gd']);
    });

    test('a failing commit midway reports the groups that landed and puts the index back', () async {
      final before = [f('a'), f('b'), f('c', 'M ')];
      final r = await run(
        [
          g('one', ['a']),
          g('two', ['b']),
          g('three', ['c']),
        ],
        before,
        failCommit: 2,
        alreadyStaged: ['c'],
      );
      expect(r.ok, isFalse);
      expect(r.landed.map((x) => x.label), ['one']);
      expect(r.failed?.label, 'two');
      expect(r.error, 'hook failed');
      expect(log.where((e) => e.startsWith('commit')), ['commit:one:a']);
      expect(staged, ['c'], reason: 'the failed group is unstaged again; the file that was staged before is staged again');
    });

    test('when the first unstage fails nothing was touched and nothing landed', () async {
      final r = await run(
        [
          g('one', ['a']),
        ],
        [f('a', 'M ')],
        failUnstage: true,
        alreadyStaged: ['a'],
      );
      expect(r.landed, isEmpty);
      expect(r.failed?.label, 'one');
      expect(log, ['unstage'], reason: 'no restore attempt: the index was never changed');
      expect(staged, ['a']);
    });

    test('a partly staged file cannot be put back as it was and is reported', () async {
      final r = await run(
        [
          g('one', ['a']),
        ],
        [f('a'), f('b', 'MM')],
      );
      expect(r.leftUnstaged, ['b']);
      expect(staged, isEmpty);
    });
  });
}
