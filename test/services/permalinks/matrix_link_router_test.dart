import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';

class _RecordingHandler implements MatrixLinkHandler {
  final opened = <MatrixLink>[];

  @override
  void openRoomLink(MatrixRoomLink link) => opened.add(link);

  @override
  void openUserLink(MatrixUserLink link) => opened.add(link);
}

void main() {
  test('opens Matrix links and leaves other URLs to the caller', () {
    final router = MatrixLinkRouter();
    final handler = _RecordingHandler();
    router.attach(handler);

    expect(router.openUrl('https://example.org/'), isFalse);
    expect(router.openUrl('https://matrix.to/#/#club:example.org'), isTrue);
    expect(router.openUrl('matrix:u/bob:example.org'), isTrue);

    expect(handler.opened, const [
      MatrixRoomLink('#club:example.org'),
      MatrixUserLink('@bob:example.org'),
    ]);
  });

  test('keeps the latest link until a handler attaches', () {
    final router = MatrixLinkRouter();
    router.openUrl('matrix:r/first:example.org');
    router.openUrl('matrix:r/second:example.org');

    final handler = _RecordingHandler();
    router.attach(handler);
    router.attach(handler);

    expect(handler.opened, const [MatrixRoomLink('#second:example.org')]);
  });

  test('a detached handler no longer receives links', () {
    final router = MatrixLinkRouter();
    final first = _RecordingHandler();
    final second = _RecordingHandler();
    router.attach(first);
    router.attach(second);
    router.detach(first);

    router.openUrl('matrix:r/club:example.org');
    router.detach(second);
    router.openUrl('matrix:r/later:example.org');

    expect(first.opened, isEmpty);
    expect(second.opened, const [MatrixRoomLink('#club:example.org')]);
  });

  group('across sessions', () {
    test('drops a link a session kept when it ends', () {
      final router = MatrixLinkRouter()..sessionStarted();
      router.openUrl('matrix:r/for-a:example.org');
      router.sessionEnded();

      router.sessionStarted();
      final handler = _RecordingHandler();
      router.attach(handler);

      expect(handler.opened, isEmpty);
    });

    test('keeps a link from before any session for the next sign-in', () {
      final router = MatrixLinkRouter();
      router.openUrl('matrix:r/launch:example.org');
      router.sessionEnded();

      router.sessionStarted();
      final handler = _RecordingHandler();
      router.attach(handler);

      expect(handler.opened, const [MatrixRoomLink('#launch:example.org')]);
    });

    test('keeps a link opened while signed out for the next sign-in', () {
      final router = MatrixLinkRouter()..sessionStarted();
      router.sessionEnded();
      router.openUrl('matrix:r/later:example.org');

      router.sessionStarted();
      final handler = _RecordingHandler();
      router.attach(handler);

      expect(handler.opened, const [MatrixRoomLink('#later:example.org')]);
    });

    test('a link from before sign-in belongs to the session that started', () {
      final router = MatrixLinkRouter();
      router.openUrl('matrix:r/launch:example.org');
      router.sessionStarted();
      router.sessionEnded();

      router.sessionStarted();
      final handler = _RecordingHandler();
      router.attach(handler);

      expect(handler.opened, isEmpty);
    });
  });
}
