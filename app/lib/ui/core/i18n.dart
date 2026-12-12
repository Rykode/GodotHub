import 'package:flutter/widgets.dart';

import '../../i18n/i18n.dart';

export '../../i18n/i18n.dart';

extension GhTranslationsContext on BuildContext {
  Translations get tr =>
      dependOnInheritedWidgetOfExactType<InheritedLocaleData<AppLocale, Translations>>()?.translations ??
      LocaleSettings.instance.currentTranslations;
}

/// A string by key from the active locale, or [fallback] when the key is not in the tables.
String ghTrOr(BuildContext context, String key, String fallback) {
  final text = ghTr(key, translations: context.tr);
  return text == key ? fallback : text;
}
