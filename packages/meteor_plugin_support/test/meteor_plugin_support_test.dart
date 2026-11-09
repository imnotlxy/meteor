import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_plugin_support/meteor_plugin_support.dart';

enum _Reason { known, other }

_Reason _reasonOf(String code) =>
    code == 'known_code' ? _Reason.known : _Reason.other;

void main() {
  test('a platform error code becomes the reason it stands for', () async {
    await expectLater(
      withPlatformErrors<void, _Reason>(
        () async => throw PlatformException(code: 'known_code', message: 'why'),
        _reasonOf,
      ),
      throwsA(
        isA<PlatformCallException<_Reason>>()
            .having((error) => error.error, 'error', _Reason.known)
            .having((error) => error.message, 'message', 'why'),
      ),
    );
  });

  test('what the call returns is passed on', () async {
    expect(await withPlatformErrors(() async => 7, _reasonOf), 7);
  });

  test('errors other than platform errors pass through unchanged', () async {
    await expectLater(
      withPlatformErrors<void, _Reason>(
        () async => throw MissingPluginException(),
        _reasonOf,
      ),
      throwsA(isA<MissingPluginException>()),
    );
  });
}
