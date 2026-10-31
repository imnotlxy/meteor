import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/video_metadata.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('meteor/video_metadata');
  late Directory directory;
  late String thumbnailPath;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('meteor_video_metadata');
    thumbnailPath = '${directory.path}/frame.jpg';
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    directory.deleteSync(recursive: true);
  });

  /// Answers like the platform, writing the still frame only once [release]
  /// completes.
  void answerAfter(Future<void> release, {required Completer<void> written}) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          await release;
          final arguments = call.arguments as Map<Object?, Object?>;
          File(arguments['thumbnailPath']! as String).writeAsBytesSync([1]);
          written.complete();
          return {
            'width': 1280,
            'height': 720,
            'durationMs': 65000,
            'thumbnailWidth': 320,
            'thumbnailHeight': 180,
          };
        });
  }

  test('passes on the still frame the platform wrote', () async {
    final written = Completer<void>();
    answerAfter(Future.value(), written: written);

    final video = await VideoMetadataReader.readWithChannel(
      '/videos/clip.mp4',
      thumbnailPath: thumbnailPath,
      cancelled: Completer<void>().future,
    );

    expect(video?.duration, const Duration(seconds: 65));
    expect(video?.thumbnail?.path, thumbnailPath);
    expect(File(thumbnailPath).existsSync(), isTrue);
  });

  test('a still frame written after the read was given up on is deleted '
      'once written', () async {
    final release = Completer<void>();
    final written = Completer<void>();
    final cancel = Completer<void>();
    answerAfter(release.future, written: written);

    final reading = VideoMetadataReader.readWithChannel(
      '/videos/clip.mp4',
      thumbnailPath: thumbnailPath,
      cancelled: cancel.future,
    );
    cancel.complete();
    expect(await reading, isNull);
    expect(File(thumbnailPath).existsSync(), isFalse);

    release.complete();
    await written.future;
    await pumpEventQueue();

    expect(File(thumbnailPath).existsSync(), isFalse);
  });
}
