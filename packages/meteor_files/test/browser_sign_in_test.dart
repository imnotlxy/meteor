import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_files/meteor_files.dart';

const _channel = MethodChannel('cc.lxy.meteor/browser_sign_in');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall call) answer;

  setUp(() {
    calls = [];
    messenger.setMockMethodCallHandler(_channel, (call) {
      calls.add(call);
      return answer(call);
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(_channel, null));

  Future<String?> open() => BrowserSignIn.open(
    url: 'https://auth.example.org/authorize?state=s',
    callbackScheme: 'org.example.app',
  );

  test('opens the page and returns where it came back to', () async {
    answer = (_) async => 'org.example.app:/callback?state=s&code=c';

    expect(await open(), 'org.example.app:/callback?state=s&code=c');
    expect(calls.single.method, 'open');
    expect(calls.single.arguments, {
      'url': 'https://auth.example.org/authorize?state=s',
      'callbackScheme': 'org.example.app',
    });
  });

  test('a page the user closed is no error', () async {
    answer = (_) async => null;

    expect(await open(), isNull);
  });

  test('platform error codes become typed errors', () async {
    const expected = {
      'no_browser': BrowserSignInError.noBrowser,
      'sign_in_in_progress': BrowserSignInError.inProgress,
      'sign_in_failed': BrowserSignInError.failed,
      'anything_else': BrowserSignInError.failed,
    };
    for (final MapEntry(key: code, value: error) in expected.entries) {
      answer = (_) async =>
          throw PlatformException(code: code, message: 'because $code');
      await expectLater(
        open(),
        throwsA(
          isA<BrowserSignInException>()
              .having((e) => e.error, 'error', error)
              .having((e) => e.message, 'message', 'because $code'),
        ),
      );
    }
  });
}
