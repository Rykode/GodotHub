import '../src/rust/api/types.dart';

/// A file with more lines than this is not blamed in the diff pane: the gutter would be a wall of ranges nobody reads.
const int blameMaxLines = 20000;

/// The blame ranges of one file, looked up by line. The ranges come sorted by start line and never overlap.
class BlameIndex {
  BlameIndex(List<BlameRange> ranges) : ranges = List.unmodifiable(ranges);

  final List<BlameRange> ranges;

  bool get isEmpty => ranges.isEmpty;

  /// The last line any range covers; 0 for an empty blame.
  int get lastLine => ranges.isEmpty ? 0 : ranges.last.start + ranges.last.count - 1;

  bool get tooLarge => lastLine > blameMaxLines;

  /// The range that holds the 1-based [line], or null when none does (a line past the end, or a gap).
  BlameRange? rangeAt(int line) {
    var lo = 0;
    var hi = ranges.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      final r = ranges[mid];
      if (line < r.start) {
        hi = mid - 1;
      } else if (line >= r.start + r.count) {
        lo = mid + 1;
      } else {
        return r;
      }
    }
    return null;
  }
}

/// Up to two capital letters for an author: the first letters of the first and last word, or the first two letters of one
/// word. Empty for an empty name.
String blameInitials(String author) {
  final words = author.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
  if (words.isEmpty) return '';
  String first(String word) => String.fromCharCode(word.runes.first).toUpperCase();
  if (words.length == 1) {
    final runes = words.first.runes.toList();
    return String.fromCharCodes(runes.take(2)).toUpperCase();
  }
  return first(words.first) + first(words.last);
}

/// Which of [palette] colours an author gets. Stable for a name, so the same person keeps the same chip colour.
int blameColorIndex(String author, int palette) {
  var h = 0;
  for (final unit in author.trim().toLowerCase().codeUnits) {
    h = (h * 31 + unit) & 0x7fffffff;
  }
  return h % palette;
}

enum BlameAgeUnit { now, minutes, hours, days, months, years }

/// How long ago [time] (unix seconds) was, in the coarsest unit that is at least one: "5 minutes", "3 days", "2 years".
({BlameAgeUnit unit, int count}) blameAge(int time, DateTime now) {
  final seconds = now.millisecondsSinceEpoch ~/ 1000 - time;
  if (seconds < 60) return (unit: BlameAgeUnit.now, count: 0);
  final minutes = seconds ~/ 60;
  if (minutes < 60) return (unit: BlameAgeUnit.minutes, count: minutes);
  final hours = minutes ~/ 60;
  if (hours < 24) return (unit: BlameAgeUnit.hours, count: hours);
  final days = hours ~/ 24;
  if (days < 30) return (unit: BlameAgeUnit.days, count: days);
  // 360 to 364 days are 12 whole 30-day months but not yet a year: stay at 11 months.
  if (days < 365) return (unit: BlameAgeUnit.months, count: (days ~/ 30).clamp(1, 11));
  return (unit: BlameAgeUnit.years, count: days ~/ 365);
}

final _gitAgo = RegExp(r'^(\d+) (second|minute|hour|day|week|month|year)s?(?:, .*)? ago$');

/// Reads git's English `%ar` text ("3 days ago", "1 year, 2 months ago") as an age, so the History list can show it in the
/// app's language. Null for text it does not know (git printed it in another language, or a date).
({BlameAgeUnit unit, int count})? parseGitAge(String text) {
  final m = _gitAgo.firstMatch(text.trim());
  if (m == null) return null;
  final n = int.parse(m.group(1)!);
  return switch (m.group(2)!) {
    'second' => (unit: BlameAgeUnit.now, count: 0),
    'minute' => (unit: BlameAgeUnit.minutes, count: n),
    'hour' => (unit: BlameAgeUnit.hours, count: n),
    'day' => (unit: BlameAgeUnit.days, count: n),
    'week' => n * 7 < 30 ? (unit: BlameAgeUnit.days, count: n * 7) : (unit: BlameAgeUnit.months, count: (n * 7 ~/ 30).clamp(1, 11)),
    'month' => (unit: BlameAgeUnit.months, count: n),
    _ => (unit: BlameAgeUnit.years, count: n),
  };
}

String blameShortHash(String hash) => hash.length > 7 ? hash.substring(0, 7) : hash;
