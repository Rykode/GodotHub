import 'package:flutter_test/flutter_test.dart';
import 'package:godothub/logic/blame.dart';
import 'package:godothub/src/rust/api/types.dart';

BlameRange range(int start, int count, {String author = 'Ada Lovelace', String hash = 'abcdef0123456789', bool uncommitted = false}) =>
    BlameRange(
      start: start,
      count: count,
      hash: uncommitted ? '' : hash,
      author: uncommitted ? '' : author,
      time: uncommitted ? 0 : 1000,
      summary: uncommitted ? '' : 'summary',
      uncommitted: uncommitted,
      boundary: false,
    );

void main() {
  group('BlameIndex', () {
    final index = BlameIndex([range(1, 3), range(4, 1, uncommitted: true), range(5, 10)]);

    test('finds the range that holds a line, at the edges too', () {
      expect(index.rangeAt(1)?.start, 1);
      expect(index.rangeAt(3)?.start, 1);
      expect(index.rangeAt(4)?.uncommitted, isTrue);
      expect(index.rangeAt(5)?.start, 5);
      expect(index.rangeAt(14)?.start, 5);
    });

    test('a line outside every range has none', () {
      expect(index.rangeAt(0), isNull);
      expect(index.rangeAt(15), isNull);
      expect(BlameIndex(const []).rangeAt(1), isNull);
    });

    test('knows the last line and when a file is too long to show', () {
      expect(index.lastLine, 14);
      expect(index.tooLarge, isFalse);
      expect(BlameIndex([range(1, blameMaxLines + 1)]).tooLarge, isTrue);
      expect(BlameIndex([range(1, blameMaxLines)]).tooLarge, isFalse);
    });
  });

  group('author chips', () {
    test('initials come from the first and last word, or the start of a single name', () {
      expect(blameInitials('Ada Lovelace'), 'AL');
      expect(blameInitials('  grace  brewster murray hopper '), 'GH');
      expect(blameInitials('ryko'), 'RY');
      expect(blameInitials('x'), 'X');
      expect(blameInitials(''), '');
    });

    test('an author always gets the same colour', () {
      expect(blameColorIndex('Ada Lovelace', 3), blameColorIndex(' ada lovelace ', 3));
      expect(blameColorIndex('anyone', 3), inInclusiveRange(0, 2));
    });
  });

  group('relative age', () {
    final now = DateTime.fromMillisecondsSinceEpoch(1000000 * 1000);
    ({BlameAgeUnit unit, int count}) age(int secondsAgo) => blameAge(1000000 - secondsAgo, now);

    test('picks the coarsest unit that is at least one', () {
      expect(age(5).unit, BlameAgeUnit.now);
      expect(age(60), (unit: BlameAgeUnit.minutes, count: 1));
      expect(age(3 * 3600), (unit: BlameAgeUnit.hours, count: 3));
      expect(age(2 * 86400), (unit: BlameAgeUnit.days, count: 2));
      expect(age(45 * 86400), (unit: BlameAgeUnit.months, count: 1));
      expect(age(800 * 86400), (unit: BlameAgeUnit.years, count: 2));
    });

    test('a time in the future reads as now', () {
      expect(age(-500).unit, BlameAgeUnit.now);
    });
  });

  group('blameAge', () {
    test('360 to 364 days are 11 months, not 12', () {
      final now = DateTime.utc(2026, 12, 1);
      final at = now.millisecondsSinceEpoch ~/ 1000;
      expect(blameAge(at - 360 * 86400, now), (unit: BlameAgeUnit.months, count: 11));
      expect(blameAge(at - 364 * 86400, now), (unit: BlameAgeUnit.months, count: 11));
      expect(blameAge(at - 365 * 86400, now), (unit: BlameAgeUnit.years, count: 1));
    });
  });

  group('parseGitAge', () {
    test('reads the English text git prints', () {
      expect(parseGitAge('3 days ago'), (unit: BlameAgeUnit.days, count: 3));
      expect(parseGitAge('1 hour ago'), (unit: BlameAgeUnit.hours, count: 1));
      expect(parseGitAge('30 seconds ago'), (unit: BlameAgeUnit.now, count: 0));
      expect(parseGitAge('1 year, 2 months ago'), (unit: BlameAgeUnit.years, count: 1));
      expect(parseGitAge('2 weeks ago'), (unit: BlameAgeUnit.days, count: 14));
      expect(parseGitAge('6 weeks ago'), (unit: BlameAgeUnit.months, count: 1));
    });

    test('leaves anything else alone', () {
      expect(parseGitAge('vor 3 Tagen'), isNull);
      expect(parseGitAge('today'), isNull);
    });
  });
}
