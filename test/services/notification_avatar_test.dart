import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_avatar.dart';

class _AvatarNative extends MeteorNative {
  _AvatarNative(this.avatar) : super.forTesting();

  final Uint8List avatar;

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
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

  setUp(() {
    MeteorNative.instanceForTesting = _AvatarNative(fullSizeAvatar);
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
}
