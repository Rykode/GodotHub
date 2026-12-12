final _panic = RegExp(r'^PanicException\((.*)\)$', dotAll: true);

/// Short readable text for an error shown inline: no Dart type prefixes, first line only.
String friendlyError(Object? e) {
  var text = '$e'.trim();
  for (var i = 0; i < 3; i++) {
    final panic = _panic.firstMatch(text);
    if (panic != null) {
      text = panic[1]!.trim();
      continue;
    }
    if (text.startsWith('Exception: ')) {
      text = text.substring('Exception: '.length).trim();
    } else if (text.startsWith('Bad state: ')) {
      text = text.substring('Bad state: '.length).trim();
    } else {
      break;
    }
  }
  final newline = text.indexOf('\n');
  return (newline < 0 ? text : text.substring(0, newline)).trim();
}
