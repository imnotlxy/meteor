import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:meteor/services/notification_avatar.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory rustCache;
  late Uint8List png;

  /// A picture as Rust keeps it for notifications: a small PNG in a file.
  String kept(String name, {int side = 8}) {
    final file = File('${rustCache.path}/$name');
    file.writeAsBytesSync(
      name == 'old' ? png : img.encodePng(img.Image(width: side, height: side)),
    );
    return file.path;
  }

  setUp(() {
    rustCache = Directory.systemTemp.createTempSync('meteor-rust-avatars');
    png = img.encodePng(img.Image(width: 8, height: 8));
    NotificationAvatarLoader.instance
      ..clear()
      ..fetchPath = null
      ..decodesPixels = false;
  });

  tearDown(() {
    NotificationAvatarLoader.instance
      ..clear()
      ..fetchPath = null
      ..decodesPixels = Platform.isLinux;
    rustCache.deleteSync(recursive: true);
  });

  test('hands on the PNG Rust keeps, as it is', () async {
    final avatar = await NotificationAvatarLoader.instance.prepare(
      roomId: '!room:localhost',
      avatarUrl: 'mxc://localhost/avatar',
      path: kept('old'),
    );

    expect(avatar!.pngBytes, png);
  });

  test('decodes the pixels where the platform takes those', () async {
    final loader = NotificationAvatarLoader.instance..decodesPixels = true;

    final avatar = await loader.prepare(
      roomId: '!room:localhost',
      avatarUrl: 'mxc://localhost/avatar',
      path: kept('large', side: 128),
    );

    expect(avatar, isNotNull);
    expect(avatar!.width, NotificationAvatarLoader.iconSize);
    expect(avatar.height, NotificationAvatarLoader.iconSize);
    expect(avatar.rgbaBytes, hasLength(avatar.width * avatar.height * 4));
  });

  test('a room without a picture Rust kept has no avatar', () async {
    final loader = NotificationAvatarLoader.instance;
    final empty = File('${rustCache.path}/empty')..writeAsBytesSync(const []);

    final avatars = [
      await loader.prepare(roomId: '!a:localhost', avatarUrl: 'mxc://x/a'),
      await loader.prepare(
        roomId: '!a:localhost',
        avatarUrl: 'mxc://x/a',
        path: '${rustCache.path}/gone',
      ),
      await loader.prepare(
        roomId: '!a:localhost',
        avatarUrl: 'mxc://x/a',
        path: empty.path,
      ),
      await loader.prepareLoaded(roomId: '!a:localhost', avatarUrl: null),
    ];

    expect(avatars, everyElement(isNull));
    expect(loader.cachedRoomCount, 0);
  });

  test('what is no picture gives no avatar where pixels are taken', () async {
    final loader = NotificationAvatarLoader.instance..decodesPixels = true;
    final broken = File('${rustCache.path}/broken')
      ..writeAsBytesSync(const [1, 2, 3]);

    final avatar = await loader.prepare(
      roomId: '!a:localhost',
      avatarUrl: 'mxc://x/a',
      path: broken.path,
    );

    expect(avatar, isNull);
  });

  test('an avatar loading while the account signs out is not kept', () async {
    final loader = NotificationAvatarLoader.instance;

    final preparing = loader.prepare(
      roomId: '!room:localhost',
      avatarUrl: 'mxc://localhost/avatar',
      path: kept('old'),
    );
    loader.clear();
    await preparing;

    expect(loader.cachedRoomCount, 0);
  });

  test('keeps one avatar per room until the room is forgotten', () async {
    final loader = NotificationAvatarLoader.instance;
    final (old, latest) = (kept('old'), kept('new'));

    await loader.prepare(roomId: '!a:localhost', avatarUrl: 'x', path: old);
    await loader.prepare(roomId: '!a:localhost', avatarUrl: 'y', path: latest);
    await loader.prepare(roomId: '!b:localhost', avatarUrl: 'y', path: latest);
    expect(loader.cachedRoomCount, 2);

    loader.forgetRoom('!a:localhost');
    expect(loader.cachedRoomCount, 1);
  });

  test('an avatar loading while its room is forgotten is not kept', () async {
    final loader = NotificationAvatarLoader.instance;

    final preparing = loader.prepare(
      roomId: '!left:localhost',
      avatarUrl: 'mxc://localhost/avatar',
      path: kept('old'),
    );
    loader.forgetRoom('!left:localhost');

    expect(await preparing, isNotNull);
    expect(loader.cachedRoomCount, 0);
  });

  test('of two avatars loading for a room the later one is kept, and read '
      'once', () async {
    final loader = NotificationAvatarLoader.instance;
    final (old, latest) = (kept('old'), kept('new'));

    final first = loader.prepare(
      roomId: '!a:localhost',
      avatarUrl: 'x',
      path: old,
    );
    final second = loader.prepare(
      roomId: '!a:localhost',
      avatarUrl: 'y',
      path: latest,
    );
    await Future.wait([first, second]);
    expect(loader.cachedRoomCount, 1);

    File(latest).deleteSync();
    final again = await loader.prepare(
      roomId: '!a:localhost',
      avatarUrl: 'y',
      path: latest,
    );
    expect(again, isNotNull);
  });

  group('a room\'s picture Rust named no file of', () {
    late List<String> asked;

    setUp(() => asked = []);

    test('is asked for by its address, and read from where Rust then '
        'keeps it', () async {
      final loader = NotificationAvatarLoader.instance
        ..fetchPath = (avatarUrl) async {
          asked.add(avatarUrl);
          return kept('old');
        };

      final avatar = await loader.prepare(
        roomId: '!room:localhost',
        avatarUrl: 'mxc://localhost/avatar',
      );
      final again = await loader.prepare(
        roomId: '!room:localhost',
        avatarUrl: 'mxc://localhost/avatar',
      );

      expect(avatar!.pngBytes, png);
      expect(again, same(avatar));
      expect(asked, ['mxc://localhost/avatar']);
    });

    test('is not asked for where Rust named its file', () async {
      final loader = NotificationAvatarLoader.instance
        ..fetchPath = (avatarUrl) async {
          asked.add(avatarUrl);
          return null;
        };

      final avatar = await loader.prepare(
        roomId: '!room:localhost',
        avatarUrl: 'mxc://localhost/avatar',
        path: kept('old'),
      );

      expect(avatar, isNotNull);
      expect(asked, isEmpty);
    });

    test('is gone without where a push handler shows it, which has nobody '
        'to ask', () async {
      final avatar = await NotificationAvatarLoader.instance.prepare(
        roomId: '!room:localhost',
        avatarUrl: 'mxc://localhost/avatar',
      );

      expect(avatar, isNull);
    });

    test('is gone without where it can\'t be had', () async {
      final loader = NotificationAvatarLoader.instance
        ..fetchPath = (avatarUrl) async => null;

      final none = await loader.prepare(
        roomId: '!room:localhost',
        avatarUrl: 'mxc://localhost/avatar',
      );
      loader.fetchPath = (avatarUrl) async => throw Exception('no session');
      final failed = await loader.prepare(
        roomId: '!room:localhost',
        avatarUrl: 'mxc://localhost/avatar',
      );

      expect(none, isNull);
      expect(failed, isNull);
      expect(loader.cachedRoomCount, 0);
    });

    testWidgets('is not waited for longer than a notification may take', (
      tester,
    ) async {
      final loader = NotificationAvatarLoader.instance
        ..fetchPath = (avatarUrl) => Completer<String?>().future;
      PreparedNotificationAvatar? avatar;
      var done = false;

      unawaited(
        loader
            .prepare(
              roomId: '!room:localhost',
              avatarUrl: 'mxc://localhost/avatar',
            )
            .then((prepared) {
              avatar = prepared;
              done = true;
            }),
      );
      await tester.pump(const Duration(seconds: 3));
      expect(done, isFalse);
      await tester.pump(const Duration(seconds: 2));

      expect(done, isTrue);
      expect(avatar, isNull);
    });

    test('is never asked for where it is of a person: only the pictures '
        'that are kept already show', () async {
      final loader = NotificationAvatarLoader.instance
        ..fetchPath = (avatarUrl) async {
          asked.add(avatarUrl);
          return kept('old');
        };

      final avatar = await loader.prepareLoaded(
        roomId: '!room:localhost',
        avatarUrl: 'mxc://localhost/ann',
      );

      expect(avatar, isNull);
      expect(asked, isEmpty);
    });
  });

  test("people's avatars are read from their files and not kept", () async {
    final loader = NotificationAvatarLoader.instance;

    final avatar = await loader.prepareLoaded(
      roomId: '!a:localhost',
      avatarUrl: 'mxc://x/ann',
      path: kept('old'),
    );

    expect(avatar!.pngBytes, png);
    expect(loader.cachedRoomCount, 0);
  });
}
