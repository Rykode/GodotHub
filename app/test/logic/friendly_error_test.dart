import 'package:flutter_test/flutter_test.dart';
import 'package:godothub/logic/friendly_error.dart';

void main() {
  test('strips wrappers and keeps the first line', () {
    expect(friendlyError(Exception('disk full')), 'disk full');
    expect(friendlyError(StateError('bad json')), 'bad json');
    expect(friendlyError('Exception: Exception: nested\nstack'), 'nested');
    expect(friendlyError('  plain  '), 'plain');
  });

  test('unwraps a rust panic', () {
    expect(friendlyError('PanicException(no app data dir)'), 'no app data dir');
  });
}
