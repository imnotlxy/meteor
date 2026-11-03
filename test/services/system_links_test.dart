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

  late List<String?> reportedKept;

  void answerListen(String? launchUrl) {
    reportedKept = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'listen':
          return launchUrl;
        case 'kept':
          reportedKept.add(call.arguments as String?);
          return null;
      }
      fail('unexpected ${call.method}');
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

  test(
    'tells the runner which link waits for sign-in until it opens',
    () async {
      answerListen('matrix:r/club:example.org');
      final router = MatrixLinkRouter();

      await SystemLinks(router, channel: channel).listen();
      await pushFromPlatform('open', 'https://example.org/not-a-matrix-link');
      expect(reportedKept, [
        'matrix:r/club:example.org',
        'matrix:r/club:example.org',
      ]);

      router.sessionStarted();
      router.attach(_RecordingHandler());
      expect(reportedKept.last, isNull);
    },
  );

  test('tells the runner a link that opens at once is not kept', () async {
    answerListen(null);
    final router = MatrixLinkRouter();
    router.attach(_RecordingHandler());

    await SystemLinks(router, channel: channel).listen();
    await pushFromPlatform('open', 'matrix:r/club:example.org');

    expect(reportedKept, [null]);
  });

  test('tells the runner when a kept link is dropped or replaced', () async {
    answerListen(null);
    final router = MatrixLinkRouter();
    router.sessionStarted();

    await SystemLinks(router, channel: channel).listen();
    await pushFromPlatform('open', 'matrix:r/club:example.org');
    router.open(const MatrixUserLink('@bob:example.org'));
    expect(reportedKept, ['matrix:r/club:example.org', null]);

    await pushFromPlatform('open', 'matrix:r/club:example.org');
    router.sessionEnded();
    expect(reportedKept.last, isNull);
  });

  test('stops telling runners that do not take kept links', () async {
    var keptCalls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'kept') {
        keptCalls++;
        throw MissingPluginException();
      }
      return null;
    });
    final router = MatrixLinkRouter();

    await SystemLinks(router, channel: channel).listen();
    await pushFromPlatform('open', 'matrix:r/first:example.org');
    await pushFromPlatform('open', 'matrix:r/second:example.org');
    final handler = _RecordingHandler();
    router.attach(handler);

    expect(keptCalls, 1);
    expect(handler.opened, const [MatrixRoomLink('#second:example.org')]);
  });
}
