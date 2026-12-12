import '../i18n/i18n.dart';

/// Looks a key up and uses [fallback] when no locale has it.
String trOr(String key, String fallback) {
  final value = ghTr(key);
  return value == key.substring(key.indexOf(':') + 1) ? fallback : value;
}
