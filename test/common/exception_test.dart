import 'package:fl_clash/common/exception.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('MessageException renders as the bare message', () {
    expect(
      const MessageException('profile is invalid').toString(),
      'profile is invalid',
    );
  });

  test('MessageException is catchable as an Exception', () {
    Object? caught;
    try {
      throw const MessageException('core rejected the config');
    } on Exception catch (error) {
      caught = error;
    }

    expect(caught, isA<MessageException>());
  });
}
