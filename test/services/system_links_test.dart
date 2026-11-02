import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/services/system_links.dart';

class _RecordingHandler implements MatrixLinkHandler {
  final opened = <MatrixLink>[];

  @override
  void openRoomLink(MatrixRoomLink link) => opened.add(link);

  @override
  void openUserLink(MatrixUserLink link) => opened.add(link);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/system_links');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  void answerListen(String? launchUrl) {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'listen');
      return launchUrl;
    });
  }

  Future<void> pushFromPlatform(String method, Object? arguments) async {
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(MethodCall(method, arguments)),
      (_) {},
    );
  }

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('opens the link the app was launched with once signed in', () async {
    answerListen('matrix:r/club:example.org');
    final router = MatrixLinkRouter();

    await SystemLinks(router, channel: channel).listen();
    final handler = _RecordingHandler();
    router.sessionStarted();
    router.attach(handler);

    expect(handler.opened, const [MatrixRoomLink('#club:example.org')]);
  });

  test('opens links the platform pushes later', () async {
    answerListen(null);
    final router = MatrixLinkRouter();
    final handler = _RecordingHandler();
    router.attach(handler);

    await SystemLinks(router, channel: channel).listen();
    await pushFromPlatform(
      'open',
      'https://matrix.to/#/!room:example.org/\$event?via=example.org',
    );
    await pushFromPlatform('open', 'matrix:u/bob:example.org');

    expect(handler.opened, const [
      MatrixRoomLink(
        '!room:example.org',
        eventId: '\$event',
        via: ['example.org'],
      ),
      MatrixUserLink('@bob:example.org'),
    ]);
  });

  test('keeps only the latest link while signed out', () async {
    answerListen('matrix:r/first:example.org');
    final router = MatrixLinkRouter();

    await SystemLinks(router, channel: channel).listen();
    await pushFromPlatform('open', 'matrix:r/second:example.org');
    await pushFromPlatform('open', 'https://example.org/not-a-matrix-link');
    final handler = _RecordingHandler();
    router.sessionStarted();
    router.attach(handler);

    expect(handler.opened, const [MatrixRoomLink('#second:example.org')]);
  });

  test('ignores platforms without the channel', () async {
    final router = MatrixLinkRouter();

    await SystemLinks(router, channel: channel).listen();
    final handler = _RecordingHandler();
    router.attach(handler);

    expect(handler.opened, isEmpty);
  });
}
