import 'package:flutter_test/flutter_test.dart';
import 'package:godothub/logic/naming_convention.dart';

void main() {
  test('isValidFolderName rejects Windows reserved names, leading spaces and trailing dots', () {
    for (final bad in ['CON', 'nul', 'Com1', 'LPT9', 'con.txt', ' space', 'trail.', 'trail ', 'a:b', '']) {
      expect(isValidFolderName(bad), isFalse, reason: bad);
    }
    for (final good in ['Game', 'my-game_2', 'Café', 'console', 'COM10', 'lpt0']) {
      expect(isValidFolderName(good), isTrue, reason: good);
    }
  });

  test('naming conventions keep non-ASCII letters', () {
    expect(applyNamingConvention('Café Racer', NamingConvention.kebabCase), 'café-racer');
    expect(applyNamingConvention('Café Racer', NamingConvention.snakeCase), 'café_racer');
    expect(applyNamingConvention('café racer', NamingConvention.pascalCase), 'CaféRacer');
  });
}
