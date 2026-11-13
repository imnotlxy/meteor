import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_files/meteor_files.dart';
import 'package:meteor_files/src/native_clipboard.dart';

const _channel = MethodChannel('cc.lxy.meteor/attachment_transfer');
const _codec = StandardMethodCodec();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final transfer = AttachmentTransfer.instance;

  group('readClipboard', () {
    late Object? answer;

    setUp(() {
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method != 'read') {
          return null;
        }
        if (answer case final PlatformException error) {
          throw error;
        }
        return answer;
      });
    });

    tearDown(() => messenger.setMockMethodCallHandler(_channel, null));

    Future<ClipboardAttachment> read(Object? payload) {
      answer = payload;
      return transfer.readClipboard();
    }

    test('an image becomes an attachment', () async {
      final content = await read({
        'kind': 'image',
        'mimeType': 'image/png',
        'bytes': Uint8List.fromList([137, 80, 78, 71]),
      });
      expect(content, isA<ClipboardImage>());
      expect((content as ClipboardImage).mimeType, 'image/png');
      expect(content.bytes, hasLength(4));
    });

    test('no answer, an unknown kind or a failed read pastes text', () async {
      expect(await read(null), isA<ClipboardText>());
      expect(await read({'kind': 'other'}), isA<ClipboardText>());
      expect(
        await read(PlatformException(code: 'whatever')),
        isA<ClipboardText>(),
      );
    });

    test('an image that could not be read is a failure, not text', () async {
      expect(
        await read({
          'kind': 'image',
          'mimeType': 'image/png',
          'bytes': Uint8List(0),
        }),
        isA<ClipboardImageFailure>().having(
          (failure) => failure.error,
          'error',
          ClipboardImageError.unreadable,
        ),
      );
      for (final error in ClipboardImageError.values) {
        expect(
          await read({'kind': 'imageError', 'error': error.name}),
          isA<ClipboardImageFailure>().having(
            (failure) => failure.error,
            'error',
            error,
          ),
        );
      }
      expect(
        await read({'kind': 'imageError'}),
        isA<ClipboardImageFailure>().having(
          (failure) => failure.error,
          'error',
          ClipboardImageError.unreadable,
        ),
      );
    });

    test('copied files carry their portal paths and uri-list, ignoring '
        'unknown error kinds', () async {
      final content = await read({
        'kind': 'files',
        'portalPaths': ['/run/user/1/doc/x/a', '', 7],
        'portalError': 'unavailable',
        'uriList': 'file:///a',
      });
      final files = (content as ClipboardFiles).files;
      expect(files.portalPaths, ['/run/user/1/doc/x/a']);
      expect(files.portalFailure, PortalFailure.unavailable);
      expect(files.uriList, 'file:///a');

      final failed = await read({'kind': 'files', 'portalError': 'failed'});
      expect(
        (failed as ClipboardFiles).files.portalFailure,
        PortalFailure.failed,
      );
      final unknown = await read({'kind': 'files', 'portalError': 'whatever'});
      expect((unknown as ClipboardFiles).files.portalFailure, isNull);
    });

    test('files the system names directly carry their paths', () async {
      final content = await read({
        'kind': 'files',
        'paths': [r'C:\a b\图片.png', '', 7, r'\\host\share\x.txt'],
      });
      final files = (content as ClipboardFiles).files;
      expect(files.paths, [r'C:\a b\图片.png', r'\\host\share\x.txt']);
      expect(files.portalPaths, isEmpty);
      expect(files.uriList, isNull);
    });

    test('copies of Android\'s content URIs carry their folder and why the '
        'others could not be taken', () async {
      final content = await read({
        'kind': 'files',
        'paths': ['/cache/pasted/1/a.png'],
        'temporaryDirectory': '/cache/pasted/1',
        'failures': [
          {'name': 'secret.pdf', 'error': 'permissionDenied'},
          {'name': 'gone.txt', 'error': 'missing'},
          {'name': 'odd.bin', 'error': 'something new'},
          'malformed',
        ],
      });
      final files = (content as ClipboardFiles).files;
      expect(files.paths, ['/cache/pasted/1/a.png']);
      expect(files.temporaryDirectory, '/cache/pasted/1');
      expect(
        [for (final failure in files.failures) (failure.name, failure.error)],
        [
          ('secret.pdf', FileTransferError.permissionDenied),
          ('gone.txt', FileTransferError.missing),
          ('odd.bin', FileTransferError.unreadable),
        ],
      );
    });

    test('a paste the user declined is neither attachment nor text', () async {
      expect(await read({'kind': 'declined'}), isA<ClipboardDeclined>());
    });

    test('files without copies have nothing to discard', () async {
      final content = await read({
        'kind': 'files',
        'paths': ['/a'],
      });
      final files = (content as ClipboardFiles).files;
      expect(files.temporaryDirectory, isNull);
      expect(files.failures, isEmpty);
      await files.discardCopies();
    });
  }, skip: !Platform.isLinux);

  test('discarding copies deletes their folder, once', () async {
    final directory = Directory.systemTemp.createTempSync('meteor_pasted');
    File('${directory.path}/a.png').writeAsBytesSync([1]);
    final files = TransferredFiles(
      paths: ['${directory.path}/a.png'],
      temporaryDirectory: directory.path,
    );

    await files.discardCopies();
    await files.discardCopies();

    expect(directory.existsSync(), isFalse);
  });

  group('clipboardMayHoldAttachment', () {
    late List<MethodCall> calls;
    Object? answer;

    setUp(() {
      calls = [];
      answer = null;
      NativeClipboard.overrideForTesting(null);
      messenger.setMockMethodCallHandler(_channel, (call) async {
        calls.add(call);
        if (answer case final PlatformException error) throw error;
        return answer;
      });
    });

    tearDown(() {
      messenger.setMockMethodCallHandler(_channel, null);
      NativeClipboard.resetForTesting();
    });

    test('asks the platform', () async {
      answer = true;
      expect(await transfer.clipboardMayHoldAttachment(), isTrue);
      answer = false;
      expect(await transfer.clipboardMayHoldAttachment(), isFalse);
      expect(calls.map((call) => call.method), [
        'mayHoldAttachment',
        'mayHoldAttachment',
      ]);
    });

    test('is false where the platform does not answer', () async {
      expect(await transfer.clipboardMayHoldAttachment(), isFalse);
      answer = PlatformException(code: 'whatever');
      expect(await transfer.clipboardMayHoldAttachment(), isFalse);
    });

    test('is false with the macOS and Windows clipboard, which has no '
        'channel', () async {
      NativeClipboard.overrideForTesting(_FakeClipboard());
      expect(await transfer.clipboardMayHoldAttachment(), isFalse);
      expect(calls, isEmpty);
    });
  }, skip: !Platform.isLinux);

  test('the systems with a clipboard for attachments', () {
    for (final system in ['linux', 'macos', 'windows', 'android', 'ios']) {
      expect(hasAttachmentClipboard(system), isTrue, reason: system);
    }
    for (final system in ['fuchsia', 'web', '']) {
      expect(hasAttachmentClipboard(system), isFalse, reason: system);
    }
  });

  group('the macOS and Windows answer', () {
    test('names files, an image or why the image failed', () {
      final files = clipboardAttachmentOf([
        'files',
        [r'C:\a\图片 #1.png', ''],
      ]);
      expect((files as ClipboardFiles).files.paths, [r'C:\a\图片 #1.png']);

      final image = clipboardAttachmentOf([
        'image',
        'image/gif',
        Uint8List.fromList([71, 73, 70]),
      ]);
      expect((image as ClipboardImage).mimeType, 'image/gif');
      expect(image.bytes, [71, 73, 70]);

      final failure = clipboardAttachmentOf(['imageError', 'undecodable']);
      expect(
        (failure as ClipboardImageFailure).error,
        ClipboardImageError.undecodable,
      );
    });

    test('an image without bytes is a failure, not text', () {
      final content = clipboardAttachmentOf([
        'image',
        'image/png',
        Uint8List(0),
      ]);
      expect(
        (content as ClipboardImageFailure).error,
        ClipboardImageError.unreadable,
      );
    });

    test('nothing or anything malformed pastes text', () {
      expect(clipboardAttachmentOf(['nothing']), isA<ClipboardText>());
      expect(clipboardAttachmentOf([]), isA<ClipboardText>());
      expect(clipboardAttachmentOf(['files', 'x']), isA<ClipboardText>());
    });
  });

  test('without the plugin a paste stays text', () async {
    expect(await transfer.readClipboard(), isA<ClipboardText>());
  }, skip: !Platform.isLinux);

  group('the macOS and Windows clipboard', () {
    late _FakeClipboard native;

    setUp(() {
      native = _FakeClipboard();
      NativeClipboard.overrideForTesting(native);
    });

    tearDown(NativeClipboard.resetForTesting);

    test('is what a paste reads', () async {
      native.pasted = [
        'image',
        'image/png',
        Uint8List.fromList([137, 80, 78, 71]),
      ];
      final image = await transfer.readClipboard();
      expect((image as ClipboardImage).mimeType, 'image/png');
      expect(image.bytes, [137, 80, 78, 71]);

      native.pasted = [
        'files',
        [r'\\host\share\x.txt'],
      ];
      final files = await transfer.readClipboard();
      expect((files as ClipboardFiles).files.paths, [r'\\host\share\x.txt']);

      native.pasted = ['nothing'];
      expect(await transfer.readClipboard(), isA<ClipboardText>());
      expect(native.pastes, 3);
    });
  });

  group('drags', () {
    Future<void> send(String method, [Object? arguments]) async {
      await messenger.handlePlatformMessage(
        _channel.name,
        _codec.encodeMethodCall(MethodCall(method, arguments)),
        (_) {},
      );
    }

    test('arrive as typed events in logical pixels', () async {
      final events = <AttachmentDragEvent>[];
      final subscription = transfer.drags.listen(events.add);
      addTearDown(subscription.cancel);

      await send('dragOver', {'x': 12.0, 'y': 34.0});
      await send('dragLeave');
      await send('drop', {
        'kind': 'files',
        'x': 5.0,
        'y': 6.0,
        'portalPaths': ['/run/user/1/doc/x/a'],
        'uriList': 'file:///home/me/a\r\n',
      });
      await pumpEventQueue();

      expect(events, hasLength(3));
      expect(
        events[0],
        isA<AttachmentDragOver>().having(
          (event) => event.position,
          'position',
          const Offset(12, 34),
        ),
      );
      expect(events[1], isA<AttachmentDragLeave>());
      final drop = events[2] as AttachmentDrop;
      expect(drop.position, const Offset(5, 6));
      expect(drop.files.portalPaths, ['/run/user/1/doc/x/a']);
      expect(drop.files.uriList, 'file:///home/me/a\r\n');
      expect(drop.files.portalFailure, isNull);
    });
  });

  test('a fake can stand in for the platform', () {
    final fake = _FakeTransfer();
    AttachmentTransfer.instanceForTesting = fake;
    expect(AttachmentTransfer.instance, same(fake));
    AttachmentTransfer.instanceForTesting = null;
    expect(AttachmentTransfer.instance, same(transfer));
  });
}

class _FakeTransfer implements AttachmentTransfer {
  @override
  bool get supportsDrops => true;

  @override
  bool get supportsClipboard => true;

  @override
  Stream<AttachmentDragEvent> get drags => const Stream.empty();

  @override
  Future<ClipboardAttachment> readClipboard() async => const ClipboardText();

  @override
  Future<bool> clipboardMayHoldAttachment() async => false;
}

class _FakeClipboard implements NativeClipboard {
  List<Object?> pasted = ['nothing'];
  int pastes = 0;

  @override
  Future<List<Object?>> paste() async {
    pastes++;
    return pasted;
  }

  @override
  Future<NativeCopy> copy(
    Uint8List png, {
    required Uint8List original,
    required String? originalMimeType,
  }) => throw UnimplementedError();
}
