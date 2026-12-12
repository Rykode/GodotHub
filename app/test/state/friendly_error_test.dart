import 'package:flutter_test/flutter_test.dart';
import 'package:godothub/logic/friendly_error.dart';

void main() {
  test('strips prefixes and keeps the first line', () {
    expect(friendlyError(Exception('disk full\nstack')), 'disk full');
    expect(friendlyError(StateError('busy')), 'busy');
    expect(friendlyError('PanicException(Exception: boom)'), 'boom');
    expect(friendlyError('plain'), 'plain');
  });
}
