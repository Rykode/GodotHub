import 'package:flutter_test/flutter_test.dart';
import 'package:godothub/projects/project_actions.dart';
import 'package:godothub/projects/project_icon.dart';
import 'package:godothub/src/rust/api/types.dart';

import '../state/data_fixtures.dart';

void main() {
  group('toggleSelection', () {
    const order = ['a', 'b', 'c', 'd'];

    test('plain click toggles and sets the anchor', () {
      var r = toggleSelection({}, order, 'b');
      expect(r.selected, {'b'});
      expect(r.anchor, 'b');
      r = toggleSelection(r.selected, order, 'b', anchor: r.anchor);
      expect(r.selected, isEmpty);
    });

    test('shift click selects the range from the anchor', () {
      final r = toggleSelection({'a'}, order, 'c', anchor: 'a', shift: true);
      expect(r.selected, {'a', 'b', 'c'});
    });

    test('a stale anchor or a missing id never throws', () {
      expect(toggleSelection({'x'}, order, 'c', anchor: 'gone', shift: true).selected, {'x', 'c'});
      final r = toggleSelection({'a'}, order, 'gone', anchor: 'a', shift: true);
      expect(r.selected, {'a'});
      expect(r.anchor, 'a');
    });
  });

  group('projectRestoreUpdate', () {
    test('nothing to restore for a default project', () {
      expect(projectRestoreUpdate(project('a')), isNull);
    });

    test('keeps pin, tags and launch arguments', () {
      final p = Project(
        id: 'a',
        name: 'A',
        path: '/a',
        godotVersion: '4.3',
        createdAt: '',
        pinned: true,
        sortOrder: 0,
        launchArguments: '--headless',
        tags: const ['x'],
        totalTimeSeconds: BigInt.zero,
        timeTodaySeconds: BigInt.zero,
        timeWeekSeconds: BigInt.zero,
        missing: false,
      );
      final update = projectRestoreUpdate(p)!;
      expect(update.pinned, isTrue);
      expect(update.tags, ['x']);
      expect(update.launchArguments, '--headless');
    });
  });

  test('installRequiredItem only appears when the pinned version is missing', () {
    expect(installRequiredItem(project('a'), null), isNotNull);
    expect(installRequiredItem(project('a'), installedStub), isNull);
  });

  test('project initials never split an emoji', () {
    expect(projectInitials('\u{1F3AE}Game'), '\u{1F3AE}G');
    expect(projectInitials('\u{1F3AE}', tileStyle: true), '\u{1F3AE}');
    expect(projectInitials('my game', tileStyle: true), 'MG');
  });
}

const installedStub = InstalledGodotVersion(
  tag: '4.3-stable',
  version: '4.3',
  executablePath: '/g',
  isMono: false,
  installedAt: '',
  supportsConsole: true,
);
