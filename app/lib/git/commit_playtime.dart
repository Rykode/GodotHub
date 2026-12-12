import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../api/api.dart';
import '../api/git.dart';
import '../design/design.dart';
import '../logic/commit_playtime.dart';
import '../logic/git_features.dart';
import '../logic/locale.dart';
import '../state/settings.dart';
import '../ui/core/tooltip.dart';
import 'git_actions.dart';

/// A commit's own time (Unix seconds) and its parents, as the core reports them.
class CommitStamp {
  const CommitStamp({required this.timeSeconds, this.parents = const []});

  final int timeSeconds;
  final List<String> parents;
}

/// Stamps of [hashes] and of their first parents, keyed by full hash. A commit the repository cannot find is left out.
Future<Map<String, CommitStamp>> _loadStamps(String projectPath, List<String> hashes) async {
  Future<Map<String, CommitStamp>> ask(List<String> wanted) async => {
    for (final c in await GitApi.commitTimes(projectPath, wanted)) c.hash: CommitStamp(timeSeconds: c.timestamp, parents: c.parents),
  };
  final stamps = await ask(hashes);
  final parents = {
    for (final s in stamps.values)
      if (s.parents.isNotEmpty && !stamps.containsKey(s.parents.first)) s.parents.first,
  }.toList();
  if (parents.isNotEmpty) stamps.addAll(await ask(parents));
  return stamps;
}

/// A lookup that failed for a reason that may pass (a busy repository, a read error): its answer is not remembered.
class _Transient implements Exception {
  const _Transient();
}

Future<ProjectTime?> _loadProjectTime(String projectPath) async {
  try {
    return ProjectTime.fromTracked(await Api.getProjectTimeSessions(projectPath));
  } catch (_) {
    throw const _Transient();
  }
}

/// The play time of one commit and the window it covers.
class CommitPlaytime {
  const CommitPlaytime({required this.estimate, required this.to, this.from});

  final PlaytimeEstimate estimate;

  /// The first parent's time, or null for a root commit (whose window starts at the first tracked day).
  final DateTime? from;
  final DateTime to;
}

/// Works out commit playtimes on demand. A row asks only when it is on screen; the asks of one frame become one batch of
/// git lookups, the time file is read once, and every answer is cached. A merge commit measures from its first parent.
class CommitPlaytimeResolver {
  CommitPlaytimeResolver(this.projectPath);

  /// The resolver to use for [projectPath]: [current] when it already serves that project, so a refreshed log does not throw
  /// away what is known and every chip on screen starts over.
  static CommitPlaytimeResolver keep(CommitPlaytimeResolver? current, String projectPath) =>
      current != null && current.projectPath == projectPath ? current : CommitPlaytimeResolver(projectPath);

  final String projectPath;
  final Map<String, CommitStamp> _stamps = {};
  final Map<String, Future<CommitPlaytime?>> _results = {};
  final Map<String, CommitPlaytime?> _answers = {};
  final Set<String> _wanted = {};
  final Set<String> _failedStamps = {};
  Future<void>? _flushing;
  Future<ProjectTime?>? _time;

  /// How many git lookups were made, for tests.
  int lookups = 0;

  Future<CommitPlaytime?> resolve(String hash) => _results.putIfAbsent(hash, () async {
    try {
      final answer = await _compute(hash);
      _answers[hash] = answer;
      return answer;
    } on _Transient {
      // Not cached: the next ask looks again.
      _results.remove(hash);
      return null;
    }
  });

  /// The answer for [hash] when it is already known, so a row built again can show it in its first frame.
  CommitPlaytime? cached(String hash) => _answers[hash];

  /// Whether [hash] has been answered, with or without a value.
  bool answered(String hash) => _answers.containsKey(hash);

  Future<CommitPlaytime?> _compute(String hash) async {
    final ProjectTime? time;
    try {
      time = await (_time ??= _loadProjectTime(projectPath));
    } on _Transient {
      _time = null;
      rethrow;
    }
    if (time == null || time.isEmpty) return null;
    final stamp = await _stamp(hash);
    if (stamp == null) return null;
    final parentHash = stamp.parents.isEmpty ? null : stamp.parents.first;
    final parent = parentHash == null ? null : await _stamp(parentHash);
    if (parentHash != null && parent == null) return null;
    final to = DateTime.fromMillisecondsSinceEpoch(stamp.timeSeconds * 1000);
    final from = parent == null ? null : DateTime.fromMillisecondsSinceEpoch(parent.timeSeconds * 1000);
    final estimate = workForCommit(time, from, to);
    return estimate.hidden ? null : CommitPlaytime(estimate: estimate, from: from, to: to);
  }

  Future<CommitStamp?> _stamp(String hash) async {
    final known = _stamps[hash];
    if (known != null) return known;
    _wanted.add(hash);
    await (_flushing ??= Future.microtask(_flush));
    final stamp = _stamps[hash];
    if (stamp == null && _failedStamps.remove(hash)) throw const _Transient();
    return stamp;
  }

  Future<void> _flush() async {
    final batch = _wanted.where((h) => !_stamps.containsKey(h)).toList();
    _wanted.clear();
    _flushing = null;
    if (batch.isEmpty) return;
    lookups++;
    try {
      _stamps.addAll(await _loadStamps(projectPath, batch));
    } catch (_) {
      _failedStamps.addAll(batch);
    }
  }
}

const _stampFormat = GhDateFormatOptions(
  year: GhDatePart.numeric,
  month: GhDatePart.numeric,
  day: GhDatePart.numeric,
  hour: GhDatePart.numeric,
  minute: GhDatePart.twoDigit,
);

String _fmt(DateTime t) => formatLocaleDateTime(t, _stampFormat);

String _shown(PlaytimeEstimate e) =>
    e.approximate ? gitTr('playtime_approx', args: {'time': formatPlaytime(e.value)}) : formatPlaytime(e.value);

/// The sentence(s) that say which window a value covers.
List<String> playtimeExplanation(CommitPlaytime p) => [
  p.from == null
      ? gitTr('playtime_tip_first', args: {'to': _fmt(p.to)})
      : gitTr('playtime_tip_between', args: {'from': _fmt(p.from!), 'to': _fmt(p.to)}),
  if (p.estimate.approximate) gitTr('playtime_tip_approx'),
  if (p.estimate.capped) gitTr('playtime_tip_capped'),
];

bool _playtimeOn(WidgetRef ref) =>
    ref.watch(settingsProvider.select((s) => gitFeatureOn(s.value ?? defaultSettings, GitFeature.playtimeLinks)));

/// Builds [builder] once the widget has scrolled near the viewport. Outside a scroll view it is visible at once.
class _OnScreen extends StatefulWidget {
  const _OnScreen({required this.builder});

  final WidgetBuilder builder;

  @override
  State<_OnScreen> createState() => _OnScreenState();
}

class _OnScreenState extends State<_OnScreen> {
  ScrollPosition? _position;
  bool _seen = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_seen) return;
    final next = Scrollable.maybeOf(context)?.position;
    if (!identical(next, _position)) {
      _position?.removeListener(_check);
      _position = next?..addListener(_check);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _check());
  }

  @override
  void dispose() {
    _position?.removeListener(_check);
    super.dispose();
  }

  void _check() {
    if (!mounted || _seen) return;
    final scrollable = Scrollable.maybeOf(context);
    final box = context.findRenderObject();
    final viewport = scrollable?.context.findRenderObject();
    var visible = scrollable == null;
    if (!visible && box is RenderBox && box.attached && viewport is RenderBox && viewport.hasSize) {
      final top = box.localToGlobal(Offset.zero, ancestor: viewport).dy;
      visible = top + box.size.height >= -200 && top <= viewport.size.height + 200;
    }
    if (!visible) return;
    _position?.removeListener(_check);
    _position = null;
    setState(() => _seen = true);
  }

  @override
  Widget build(BuildContext context) => _seen ? widget.builder(context) : const SizedBox.shrink();
}

/// The small "≈ 2h 10m" chip at the end of a History row. Shows nothing without tracked time, with the feature off, or until
/// the row is on screen.
class CommitPlaytimeChip extends ConsumerWidget {
  const CommitPlaytimeChip({super.key, required this.resolver, required this.hash});

  final CommitPlaytimeResolver resolver;
  final String hash;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!_playtimeOn(ref)) return const SizedBox.shrink();
    if (resolver.answered(hash)) return _ChipLoader(resolver: resolver, hash: hash);
    return _OnScreen(
      builder: (_) => _ChipLoader(resolver: resolver, hash: hash),
    );
  }
}

class _ChipLoader extends StatefulWidget {
  const _ChipLoader({required this.resolver, required this.hash});

  final CommitPlaytimeResolver resolver;
  final String hash;

  @override
  State<_ChipLoader> createState() => _ChipLoaderState();
}

class _ChipLoaderState extends State<_ChipLoader> {
  late CommitPlaytime? _value = widget.resolver.cached(widget.hash);

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(_ChipLoader old) {
    super.didUpdateWidget(old);
    if (old.hash != widget.hash || !identical(old.resolver, widget.resolver)) {
      // Another commit starts from what is known about it; the same commit under a new resolver keeps its chip until the new
      // answer arrives, so a refresh never makes it blink.
      _value = widget.resolver.cached(widget.hash) ?? (old.hash == widget.hash ? _value : null);
      _load();
    }
  }

  void _load() {
    final resolver = widget.resolver;
    final hash = widget.hash;
    if (resolver.answered(hash)) {
      _value = resolver.cached(hash);
      return;
    }
    resolver.resolve(hash).then((v) {
      if (mounted && identical(resolver, widget.resolver) && hash == widget.hash) setState(() => _value = v);
    }, onError: (Object _) {});
  }

  @override
  Widget build(BuildContext context) {
    final playtime = _value;
    if (playtime == null) return const SizedBox.shrink();
    final theme = GhTheme.of(context);
    final muted = ghReadable(theme.muted, theme.raised, toward: theme.ink);
    return GhTooltip(
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        spacing: theme.space(1.5),
        children: [
          for (final line in playtimeExplanation(playtime))
            Text(
              line,
              style: theme.text(size: GhTextSize.x2s, color: muted, lineHeight: 1.4),
            ),
        ],
      ),
      side: GhSide.left,
      maxWidth: 280,
      delay: const Duration(milliseconds: 120),
      child: Container(
        key: const ValueKey('commit-playtime-chip'),
        padding: EdgeInsets.symmetric(horizontal: theme.space(1.5), vertical: theme.space(0.5)),
        decoration: BoxDecoration(
          color: theme.raised.withValues(alpha: 0.8),
          borderRadius: BorderRadius.circular(theme.radiusItem),
          border: Border.all(color: theme.line.withValues(alpha: 0.6)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: theme.space(1),
          children: [
            GhIcon(GhIcons.clock, size: theme.space(2.5), color: muted),
            Text(
              _shown(playtime.estimate),
              maxLines: 1,
              style: theme.text(size: GhTextSize.x3s, weight: GhWeight.medium, mono: true, color: muted),
            ),
          ],
        ),
      ),
    );
  }
}

/// The "Tracked play time" line of the commit details modal, with the window it covers. Nothing when it is off or empty.
class CommitPlaytimeDetail extends ConsumerStatefulWidget {
  const CommitPlaytimeDetail({super.key, required this.projectPath, required this.hash});

  final String projectPath;
  final String hash;

  @override
  ConsumerState<CommitPlaytimeDetail> createState() => _CommitPlaytimeDetailState();
}

class _CommitPlaytimeDetailState extends ConsumerState<CommitPlaytimeDetail> {
  late final CommitPlaytimeResolver _resolver = CommitPlaytimeResolver(widget.projectPath);
  CommitPlaytime? _value;
  bool _started = false;

  void _start() {
    _started = true;
    _resolver.resolve(widget.hash).then((v) {
      if (mounted) setState(() => _value = v);
    }, onError: (Object _) {});
  }

  @override
  Widget build(BuildContext context) {
    if (!_playtimeOn(ref)) return const SizedBox.shrink();
    if (!_started) _start();
    final playtime = _value;
    if (playtime == null) return const SizedBox.shrink();
    final theme = GhTheme.of(context);
    return Padding(
      key: const ValueKey('commit-playtime-detail'),
      padding: EdgeInsets.fromLTRB(theme.space(5), theme.space(2.5), theme.space(5), theme.space(2.5)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: theme.space(2),
        children: [
          Padding(
            padding: EdgeInsets.only(top: theme.space(0.5)),
            child: GhIcon(GhIcons.clock, size: theme.space(3.5), color: theme.muted),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: theme.space(0.5),
              children: [
                Text(
                  gitTr('playtime_detail', args: {'time': _shown(playtime.estimate)}),
                  style: theme.text(size: GhTextSize.xs, weight: GhWeight.medium, color: theme.ink),
                ),
                for (final line in playtimeExplanation(playtime))
                  Text(
                    line,
                    style: theme.text(size: GhTextSize.x2s, color: theme.muted),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
