import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_avatar.dart';

class _AvatarNative extends MeteorNative {
  _AvatarNative(this.avatar) : super.forTesting();

  final Uint8List avatar;
  Completer<void> answer = Completer()..complete();

  /// Answers for single avatar URLs, held back until completed.
  final Map<String, Completer<void>> answersByUrl = {};
  int commands = 0;

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    commands++;
    await answer.future;
    await answersByUrl[args['avatarUrl']]?.future;
    return NativeCommandResult(
      ok: true,
      error: null,
      json: null,
      bytes: avatar,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Uint8List fullSizeAvatar;

  setUpAll(() async {
    // What the server hands back when it has no thumbnail: the original.
    fullSizeAvatar = await Isolate.run(() {
      final image = img.Image(width: 4000, height: 4000);
      for (final pixel in image) {
        pixel
          ..r = pixel.x % 256
          ..g = pixel.y % 256
          ..b = (pixel.x ^ pixel.y) % 256;
      }
      return img.encodePng(image, level: 1);
    });
  });

  late Uint8List smallAvatar;
  late _AvatarNative native;

  setUpAll(() {
    smallAvatar = img.encodePng(img.Image(width: 8, height: 8));
  });

  setUp(() {
    native = _AvatarNative(fullSizeAvatar);
    MeteorNative.instanceForTesting = native;
    NotificationAvatarLoader.instance.clear();
  });

  tearDown(() {
    MeteorNative.instanceForTesting = null;
    NotificationAvatarLoader.instance.clear();
  });

  test(
    'decodes a full-size avatar without stalling the caller isolate',
    () async {
      var longestStall = Duration.zero;
      final sinceLastTick = Stopwatch()..start();
      final ticker = Timer.periodic(const Duration(milliseconds: 5), (_) {
        if (sinceLastTick.elapsed > longestStall) {
          longestStall = sinceLastTick.elapsed;
        }
        sinceLastTick.reset();
      });
      final decoding = Stopwatch()..start();

      final avatar = await NotificationAvatarLoader.instance.prepare(
        roomId: '!room:localhost',
        avatarUrl: 'mxc://localhost/avatar',
      );

      decoding.stop();
      ticker.cancel();
      if (sinceLastTick.elapsed > longestStall) {
        longestStall = sinceLastTick.elapsed;
      }
      expect(avatar, isNotNull);
      expect(avatar!.width, NotificationAvatarLoader.iconSize);
      expect(avatar.rgbaBytes, hasLength(avatar.width * avatar.height * 4));
      // Decoding on the caller's event loop would stall it for nearly the
      // whole decode.
      expect(decoding.elapsed, greaterThan(const Duration(milliseconds: 100)));
      printOnFailure("stall $longestStall of ${decoding.elapsed}");
      expect(longestStall * 3, lessThan(decoding.elapsed));
    },
  );

  test('an avatar loaded for an account that signed out is not kept', () async {
    native = _AvatarNative(smallAvatar)..answer = Completer();
    MeteorNative.instanceForTesting = native;
    final loader = NotificationAvatarLoader.instance;

    final preparing = loader.prepare(
      roomId: '!room:localhost',
      avatarUrl: 'mxc://localhost/avatar',
    );
    await pumpEventQueue();
    AccountSession.end();
    loader.clear();
    native.answer.complete();

    expect(await preparing, isNull);
    expect(loader.cachedRoomCount, 0);
  });

  test('keeps one avatar per room until the room is forgotten', () async {
    MeteorNative.instanceForTesting = _AvatarNative(smallAvatar);
    final loader = NotificationAvatarLoader.instance;

    await loader.prepare(roomId: '!a:localhost', avatarUrl: 'mxc://x/old');
    await loader.prepare(roomId: '!a:localhost', avatarUrl: 'mxc://x/new');
    await loader.prepare(roomId: '!b:localhost', avatarUrl: 'mxc://x/new');
    expect(loader.cachedRoomCount, 2);

    loader.forgetRoom('!a:localhost');
    expect(loader.cachedRoomCount, 1);
  });

  test('an avatar loading while its room is forgotten is not kept', () async {
    native = _AvatarNative(smallAvatar)..answer = Completer();
    MeteorNative.instanceForTesting = native;
    final loader = NotificationAvatarLoader.instance;

    final preparing = loader.prepare(
      roomId: '!left:localhost',
      avatarUrl: 'mxc://localhost/avatar',
    );
    await pumpEventQueue();
    loader.forgetRoom('!left:localhost');
    native.answer.complete();

    expect(await preparing, isNotNull);
    expect(loader.cachedRoomCount, 0);
  });

  test(
    'an older avatar finishing last does not replace the newer one',
    () async {
      native = _AvatarNative(smallAvatar);
      final oldAnswer = native.answersByUrl['mxc://x/old'] = Completer();
      final newAnswer = native.answersByUrl['mxc://x/new'] = Completer();
      MeteorNative.instanceForTesting = native;
      final loader = NotificationAvatarLoader.instance;

      final old = loader.prepare(
        roomId: '!a:localhost',
        avatarUrl: 'mxc://x/old',
      );
      final latest = loader.prepare(
        roomId: '!a:localhost',
        avatarUrl: 'mxc://x/new',
      );
      await pumpEventQueue();
      newAnswer.complete();
      await latest;
      oldAnswer.complete();
      await old;
      expect(loader.cachedRoomCount, 1);

      final commandsBefore = native.commands;
      await loader.prepare(roomId: '!a:localhost', avatarUrl: 'mxc://x/new');
      expect(native.commands, commandsBefore);
    },
  );

  test('temporary files are named without hash collisions', () {
    // Both share the 31 bits of `String.hashCode` names used to be made of.
    const first = 'mxc://localhost/avatar17395';
    const second = 'mxc://localhost/avatar26538';
    expect(first.hashCode & 0x7fffffff, second.hashCode & 0x7fffffff);

    expect(
      NotificationAvatarLoader.tempFileName(first),
      isNot(NotificationAvatarLoader.tempFileName(second)),
    );
    expect(
      NotificationAvatarLoader.tempFileName(first),
      NotificationAvatarLoader.tempFileName(' $first '),
    );
  });
}
