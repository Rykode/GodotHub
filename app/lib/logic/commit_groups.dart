import '../src/rust/api/types.dart';

/// What kind of Godot file a change is. The declaration order is the order groups are committed in.
enum CommitGroupKind { config, scripts, scenes, assets, docs, other }

/// A set of changed files that make one commit. [label] is the default (English) commit message; the dialog lets the user edit it.
class CommitGroup {
  const CommitGroup({required this.kind, required this.folder, required this.label, required this.paths});

  final CommitGroupKind kind;

  /// The top-level folder the files sit in, or an empty string for files at the project root.
  final String folder;
  final String label;

  /// Every path to stage. A renamed file contributes both its old and its new path.
  final List<String> paths;

  CommitGroup copyWith({String? label, List<String>? paths}) =>
      CommitGroup(kind: kind, folder: folder, label: label ?? this.label, paths: paths ?? this.paths);
}

/// More than this many changed files make a split worth offering, even when they fall into few groups.
const splitFileThreshold = 15;

/// At least this many groups make a split worth offering, even for a few files.
const splitGroupThreshold = 3;

const _scenes = {'tscn', 'tres', 'scn', 'res'};
const _scripts = {'gd', 'cs', 'gdshader', 'gdshaderinc'};
const _assets = {
  'png', 'jpg', 'jpeg', 'webp', 'svg', 'bmp', 'tga', 'exr', 'hdr', 'gif', //
  'wav', 'ogg', 'mp3', 'flac', //
  'glb', 'gltf', 'fbx', 'obj', 'dae', 'blend', //
  'ttf', 'otf', 'woff', 'woff2', //
  'mp4', 'webm', 'ogv',
};
const _docs = {'md', 'txt', 'rst'};
const _configNames = {'project.godot', 'export_presets.cfg', '.gitignore', '.gitattributes', '.editorconfig', '.gdignore'};

/// Sidecar files Godot writes next to the file they describe; they belong to that file's group.
const _sidecars = ['.uid', '.import'];

CommitGroupKind commitKindOf(String path) {
  var name = path.split('/').last.toLowerCase();
  if (_configNames.contains(name)) return CommitGroupKind.config;
  for (final sidecar in _sidecars) {
    if (name.length > sidecar.length && name.endsWith(sidecar)) {
      name = name.substring(0, name.length - sidecar.length);
      break;
    }
  }
  if (_configNames.contains(name)) return CommitGroupKind.config;
  final dot = name.lastIndexOf('.');
  if (dot < 0) return CommitGroupKind.other;
  final ext = name.substring(dot + 1);
  if (ext == 'cfg') return CommitGroupKind.config;
  if (_scenes.contains(ext)) return CommitGroupKind.scenes;
  if (_scripts.contains(ext)) return CommitGroupKind.scripts;
  if (_assets.contains(ext)) return CommitGroupKind.assets;
  if (_docs.contains(ext)) return CommitGroupKind.docs;
  return CommitGroupKind.other;
}

/// The paths a Changes entry stands for: `old -> new` for a rename or copy (quoted halves are unquoted), one path for anything else,
/// including a rename the core reports by its new path alone.
List<String> changePaths(GitChangedFile file) {
  final status = file.status;
  final path = file.path;
  if (!status.contains('R') && !status.contains('C')) return [path];
  // Both halves quoted: the core already removed the outer quotes, so what is left is `from" -> "to`.
  final both = path.indexOf('" -> "');
  if (both >= 0) return [path.substring(0, both), path.substring(both + 6)];
  final plain = path.indexOf(' -> ');
  if (plain < 0) return [path];
  String unquote(String s) => s.length >= 2 && s.startsWith('"') && s.endsWith('"') ? s.substring(1, s.length - 1) : s;
  return [unquote(path.substring(0, plain)), unquote(path.substring(plain + 4))];
}

/// The path a diff, blame or preview is read for: the new path of a rename, the path itself otherwise.
String changeTarget(GitChangedFile file) => changePaths(file).last;

bool _conflicted(String status) => status.contains('U') || status == 'AA' || status == 'DD';

class _Bucket {
  _Bucket(this.kind, this.folder);

  final CommitGroupKind kind;
  final String folder;
  final paths = <String>[];
  var files = 0;
  var added = 0;
  var removed = 0;
}

String _noun(CommitGroupKind kind) => switch (kind) {
  CommitGroupKind.config => 'project settings',
  CommitGroupKind.scripts => 'scripts',
  CommitGroupKind.scenes => 'scenes',
  CommitGroupKind.assets => 'assets',
  CommitGroupKind.docs => 'docs',
  CommitGroupKind.other => 'other files',
};

String _label(_Bucket b) {
  final verb = b.added == b.files ? 'Add' : (b.removed == b.files ? 'Remove' : 'Update');
  return b.folder.isEmpty ? '$verb ${_noun(b.kind)}' : '$verb ${_noun(b.kind)} in ${b.folder}';
}

/// Splits the changed [files] into commit-sized groups, by kind of file and then by top-level folder.
///
/// Returns an empty list when a split is not worth offering: not more than [splitFileThreshold] files and fewer than
/// [splitGroupThreshold] groups, or only one group (nothing to split). Conflicted files are left out. One pass over the files.
List<CommitGroup> suggestCommitGroups(List<GitChangedFile> files) {
  final buckets = <(CommitGroupKind, String), _Bucket>{};
  final seen = <String>{};
  var count = 0;
  for (final file in files) {
    if (_conflicted(file.status)) continue;
    final paths = changePaths(file);
    if (!seen.add(paths.last)) continue;
    count++;
    final target = paths.last;
    final slash = target.indexOf('/');
    final folder = slash > 0 ? target.substring(0, slash) : '';
    final kind = commitKindOf(target);
    final bucket = buckets.putIfAbsent((kind, folder), () => _Bucket(kind, folder));
    bucket.paths.addAll(paths);
    bucket.files++;
    final s = file.status;
    if (s == '??' || s[0] == 'A') {
      bucket.added++;
    } else if (s.contains('D') && paths.length == 1) {
      bucket.removed++;
    }
  }
  if (buckets.length < 2 || (count <= splitFileThreshold && buckets.length < splitGroupThreshold)) return const [];
  final ordered = buckets.values.toList()
    ..sort((a, b) {
      final byKind = a.kind.index.compareTo(b.kind.index);
      if (byKind != 0) return byKind;
      if (a.folder.isEmpty != b.folder.isEmpty) return a.folder.isEmpty ? -1 : 1;
      return a.folder.compareTo(b.folder);
    });
  return [for (final b in ordered) CommitGroup(kind: b.kind, folder: b.folder, label: _label(b), paths: b.paths)];
}

/// What [executeSplit] did. [landed] are the groups that became commits, in order; [failed] is the group that stopped
/// the run (null when all landed) with its [error].
class SplitCommitResult {
  const SplitCommitResult({required this.landed, this.failed, this.error, this.leftUnstaged = const [], this.skipped = const []});

  final List<CommitGroup> landed;

  /// Groups that had nothing to commit once staged (for example files that only differ by line endings): left alone, not an error.
  final List<CommitGroup> skipped;
  final CommitGroup? failed;
  final Object? error;

  /// Partly staged files (staged and changed again) that were staged before and are now unstaged, because they cannot be
  /// put back as they were with a whole-file stage. Their changes are all still in the working tree.
  final List<String> leftUnstaged;

  bool get ok => failed == null;
}

/// Makes one commit per group, in order: unstage everything, stage the group's paths, commit with the group's label.
/// Stops at the first failure. Whatever happens, the index is put back afterwards: files that were staged before and are
/// not in a landed commit are staged again, so skipped groups look as they did. Nothing is ever discarded.
///
/// [before] is the Changes list as it was when the split started.
Future<SplitCommitResult> executeSplit({
  required List<CommitGroup> groups,
  required List<GitChangedFile> before,
  required Future<void> Function() unstageAll,
  required Future<void> Function(String path) stage,
  required Future<void> Function(String message) commit,
  Future<bool> Function()? hasStaged,
}) async {
  final landed = <CommitGroup>[];
  final skipped = <CommitGroup>[];
  CommitGroup? failed;
  Object? error;
  var touched = false;
  for (final group in groups) {
    try {
      await unstageAll();
      touched = true;
      for (final path in group.paths) {
        await stage(path);
      }
      // Git lists a file as modified for a line-ending change that staging then drops: there is nothing to commit.
      if (hasStaged != null && !await hasStaged()) {
        skipped.add(group);
        continue;
      }
      await commit(group.label);
      landed.add(group);
    } catch (e) {
      failed = group;
      error = e;
      break;
    }
  }
  final leftUnstaged = <String>[];
  if (touched) {
    final done = {for (final g in landed) ...g.paths};
    try {
      await unstageAll();
      for (final file in before) {
        final status = file.status;
        if (!isIndexed(status)) continue;
        final paths = changePaths(file);
        if (paths.any(done.contains)) continue;
        if (status.length > 1 && status[1] != ' ') {
          leftUnstaged.add(paths.last);
          continue;
        }
        try {
          for (final path in paths) {
            await stage(path);
          }
        } catch (_) {
          leftUnstaged.add(paths.last);
        }
      }
    } catch (_) {
      // The index could not be reset; the files themselves are untouched.
    }
  }
  return SplitCommitResult(landed: landed, failed: failed, error: error, leftUnstaged: leftUnstaged, skipped: skipped);
}

/// True when the first status column says something is staged.
bool isIndexed(String status) => status.isNotEmpty && status[0] != ' ' && status[0] != '?';
