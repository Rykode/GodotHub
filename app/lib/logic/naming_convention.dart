enum NamingConvention {
  keep('keep'),
  kebabCase('kebab-case'),
  snakeCase('snake_case'),
  camelCase('camelCase'),
  pascalCase('PascalCase'),
  titleCase('Title Case');

  const NamingConvention(this.id);

  final String id;

  static NamingConvention parse(String id) {
    for (final value in values) {
      if (value.id == id) return value;
    }
    return keep;
  }
}

final _alnum = RegExp(r'[\p{L}\p{N}]', unicode: true);
final _lowerOrDigit = RegExp(r'[\p{Ll}\p{N}]', unicode: true);
final _upper = RegExp(r'\p{Lu}', unicode: true);
final _lower = RegExp(r'\p{Ll}', unicode: true);

String _capitalizeWord(String word) => word.isEmpty ? word : word[0].toUpperCase() + word.substring(1).toLowerCase();

List<String> _splitNamingWords(String name) {
  final words = <String>[];
  var current = '';
  for (var i = 0; i < name.length; i++) {
    final c = name[i];
    if (!_alnum.hasMatch(c)) {
      if (current.isNotEmpty) {
        words.add(current);
        current = '';
      }
      continue;
    }
    if (current.isNotEmpty) {
      final last = current[current.length - 1];
      final next = i + 1 < name.length ? name[i + 1] : null;
      final split =
          (_lowerOrDigit.hasMatch(last) && _upper.hasMatch(c)) ||
          (_upper.hasMatch(last) && _upper.hasMatch(c) && next != null && _lower.hasMatch(next));
      if (split) {
        words.add(current);
        current = '';
      }
    }
    current += c;
  }
  if (current.isNotEmpty) words.add(current);
  return words;
}

String applyNamingConvention(String name, NamingConvention convention) {
  final words = _splitNamingWords(name);
  if (words.isEmpty) return name.trim();
  return switch (convention) {
    NamingConvention.kebabCase => words.map((w) => w.toLowerCase()).join('-'),
    NamingConvention.snakeCase => words.map((w) => w.toLowerCase()).join('_'),
    NamingConvention.camelCase => [
      for (var i = 0; i < words.length; i++) i == 0 ? words[i].toLowerCase() : _capitalizeWord(words[i]),
    ].join(),
    NamingConvention.pascalCase => words.map(_capitalizeWord).join(),
    NamingConvention.titleCase => words.map(_capitalizeWord).join(' '),
    NamingConvention.keep => name,
  };
}

final _invalidFolderChars = RegExp(r'[<>:"/\\|?*\x00-\x1f]');
final _reservedFolderName = RegExp(r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])$', caseSensitive: false);

bool isValidFolderName(String folder) {
  if (folder.isEmpty || _invalidFolderChars.hasMatch(folder)) return false;
  if (folder.startsWith(' ') || folder.endsWith(' ') || folder.endsWith('.')) return false;
  // Windows treats "con.txt" like "con"
  final stem = folder.split('.').first.trimRight();
  return !_reservedFolderName.hasMatch(stem);
}
