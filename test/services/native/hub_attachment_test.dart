import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

class _RecordingNative extends MeteorNative {
  _RecordingNative() : super.forTesting();

  Map<String, Object?>? args;
  Uint8List? payload;

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    this.args = args;
    this.payload = payload;
    return const NativeCommandResult(
      ok: true,
      error: null,
      json: null,
      bytes: null,
    );
  }
}

void main() {
  late _RecordingNative native;

  setUp(() {
    native = _RecordingNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  test('an image file is sent by path, without a payload', () async {
    await Hub.sendImage(
      roomId: '!room:localhost',
      fileName: 'photo.jpg',
      mimeType: 'image/jpeg',
      sourcePath: '/picked/photo.jpg',
      width: 4,
      height: 3,
    );

    expect(native.args?['sourcePath'], '/picked/photo.jpg');
    expect(native.args?['sendOriginal'], isFalse);
    expect(native.payload, isNull);
  });

  test('an image can ask to go out as the original', () async {
    await Hub.sendImage(
      roomId: '!room:localhost',
      fileName: 'photo.jpg',
      mimeType: 'image/jpeg',
      sourcePath: '/picked/photo.jpg',
      width: 4,
      height: 3,
      sendOriginal: true,
    );

    expect(native.args?['sendOriginal'], isTrue);
  });

  test('a video asks for its metadata to stay only as the original', () async {
    Future<void> sendVideo({required bool sendOriginal}) => Hub.sendVideo(
      roomId: '!room:localhost',
      fileName: 'clip.mp4',
      mimeType: 'video/mp4',
      sourcePath: '/picked/clip.mp4',
      fileSize: 10,
      width: 4,
      height: 3,
      sendOriginal: sendOriginal,
    );

    await sendVideo(sendOriginal: false);
    expect(native.args?['sendOriginal'], isFalse);

    await sendVideo(sendOriginal: true);
    expect(native.args?['sendOriginal'], isTrue);
  });

  test('an image that only exists in memory is sent as the payload', () async {
    final bytes = Uint8List.fromList([1, 2, 3]);

    await Hub.sendImage(
      roomId: '!room:localhost',
      fileName: 'edited.png',
      mimeType: 'image/png',
      bytes: bytes,
      width: 4,
      height: 3,
    );

    expect(native.args?['sourcePath'], isNull);
    expect(native.payload, same(bytes));
  });
}
