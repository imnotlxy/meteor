import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_media/meteor_media.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('cc.lxy.meteor/video_metadata');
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

    final video = await SystemVideoReader.read(
      '/videos/clip.mp4',
      thumbnailPath: thumbnailPath,
      cancelled: Completer<void>().future,
    );

    expect(video?.duration, const Duration(seconds: 65));
    expect(video?.thumbnail?.path, thumbnailPath);
    expect(video?.thumbnail?.width, 320);
    expect(File(thumbnailPath).existsSync(), isTrue);
  });

  test('a still frame written after the read was given up on is deleted '
      'once written', () async {
    final release = Completer<void>();
    final written = Completer<void>();
    final cancel = Completer<void>();
    final slowDisk = Completer<void>();
    final deleteAsked = Completer<void>();
    final deleted = Completer<void>();
    answerAfter(release.future, written: written);

    final reading = IOOverrides.runZoned(
      () => SystemVideoReader.read(
        '/videos/clip.mp4',
        thumbnailPath: thumbnailPath,
        cancelled: cancel.future,
      ),
      createFile: (path) => _SlowlyDeletedFile(
        path,
        slowDisk.future,
        asked: deleteAsked,
        deleted: deleted,
      ),
    );
    cancel.complete();
    expect(await reading, isNull);
    expect(File(thumbnailPath).existsSync(), isFalse);
    await pumpEventQueue();
    expect(deleteAsked.isCompleted, isFalse);

    release.complete();
    await written.future;
    await pumpEventQueue();
    slowDisk.complete();
    await deleted.future;

    expect(File(thumbnailPath).existsSync(), isFalse);
  });

  void answer(Future<Object?> Function(MethodCall call) handler) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, handler);
  }

  test('asks for the video and where to write its still frame', () async {
    late MethodCall asked;
    answer((call) async {
      asked = call;
      return {'width': 720, 'height': 1280, 'durationMs': 0};
    });

    final video = await SystemVideoReader.read(
      '/videos/clip.mp4',
      thumbnailPath: thumbnailPath,
    );

    expect(asked.method, 'readVideo');
    expect(asked.arguments, {
      'path': '/videos/clip.mp4',
      'thumbnailPath': thumbnailPath,
    });
    expect(video?.width, 720);
    expect(video?.height, 1280);
    expect(video?.duration, isNull);
    expect(video?.thumbnail, isNull);
  });

  test('a still frame the platform did not hand back is deleted', () async {
    answer((call) async {
      File(thumbnailPath).writeAsBytesSync([1]);
      return {'width': 720, 'height': 1280, 'thumbnailWidth': 0};
    });

    final video = await SystemVideoReader.read(
      '/videos/clip.mp4',
      thumbnailPath: thumbnailPath,
    );

    expect(video?.thumbnail, isNull);
    expect(File(thumbnailPath).existsSync(), isFalse);
  });

  test('an unreadable video reads as null and leaves no still frame', () async {
    for (final reply in <Future<Object?> Function()>[
      () async => null,
      () async => {'width': 'wide'},
      () async => throw PlatformException(code: 'invalid_video'),
    ]) {
      answer((call) async {
        File(thumbnailPath).writeAsBytesSync([1]);
        return reply();
      });

      expect(
        await SystemVideoReader.read(
          '/videos/clip.mp4',
          thumbnailPath: thumbnailPath,
        ),
        isNull,
      );
      expect(File(thumbnailPath).existsSync(), isFalse);
    }
  });

  test('a platform without a reader reads as null', () async {
    expect(
      await SystemVideoReader.read(
        '/videos/clip.mp4',
        thumbnailPath: thumbnailPath,
      ),
      isNull,
    );
  });
}

/// A file whose deletion takes until [disk] completes, like one on a disk
/// slower than the event queue. It completes [asked] when its deletion is
/// asked for and [deleted] once it is gone.
class _SlowlyDeletedFile implements File {
  _SlowlyDeletedFile(
    this.path,
    this.disk, {
    required this.asked,
    required this.deleted,
  });

  @override
  final String path;
  final Future<void> disk;
  final Completer<void> asked;
  final Completer<void> deleted;

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    asked.complete();
    await disk;
    final file = await Zone.root.run(
      () => File(path).delete(recursive: recursive),
    );
    deleted.complete();
    return file;
  }

  @override
  void writeAsBytesSync(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) => Zone.root.run(
    () => File(path).writeAsBytesSync(bytes, mode: mode, flush: flush),
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
