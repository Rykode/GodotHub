import 'package:flutter/widgets.dart';
import 'package:intl/intl.dart' show Bidi;

import '../../i18n/i18n_controller.dart';

TextDirection? ghPlaintextDirection(String text, {GhI18n? i18n}) {
  final source = i18n ?? GhI18n.instance;
  if (source.textDirection != TextDirection.rtl || source.layoutDirection == TextDirection.rtl) return null;
  return Bidi.startsWithRtl(text) ? TextDirection.rtl : null;
}

Widget ghPlaintext(String text, Widget child) {
  final direction = ghPlaintextDirection(text);
  return direction == null ? child : Directionality(textDirection: direction, child: child);
}

final _caseless = RegExp(r'[֐-ࣿऀ-෿฀-႟぀-ヿ㐀-鿿가-힯]');

/// False for text with scripts that have no letter case, or join letters (Arabic, Hebrew, Indic, Thai, CJK).
/// Upper-casing and letter spacing are skipped for those.
bool ghHasLetterCase(String text) => !_caseless.hasMatch(text);
