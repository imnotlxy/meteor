import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/media_file.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/attachments/media_picker.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/video_metadata.dart';

import '../../support/fake_timeline.dart';

const _roomId = '!media:localhost';
const _recorderChannel = MethodChannel('com.llfbandit.record/messages');

/// A 1×1 JPEG, so photos and still frames decode.
final _jpeg = Uint8List.fromList(const [
  0xFF, 0xD8, 0xFF, 0xDB, 0x00, 0x43, 0x00, 0x03, 0x02, 0x02, 0x02, 0x02, //
  0x02, 0x03, 0x02, 0x02, 0x02, 0x03, 0x03, 0x03, 0x03, 0x04, 0x06, 0x04,
  0x04, 0x04, 0x04, 0x04, 0x08, 0x06, 0x06, 0x05, 0x06, 0x09, 0x08, 0x0A,
  0x0A, 0x09, 0x08, 0x09, 0x09, 0x0A, 0x0C, 0x0F, 0x0C, 0x0A, 0x0B, 0x0E,
  0x0B, 0x09, 0x09, 0x0D, 0x11, 0x0D, 0x0E, 0x0F, 0x10, 0x10, 0x11, 0x10,
  0x0A, 0x0C, 0x12, 0x13, 0x12, 0x10, 0x13, 0x0F, 0x10, 0x10, 0x10, 0xFF,
  0xC9, 0x00, 0x0B, 0x08, 0x00, 0x01, 0x00, 0x01, 0x01, 0x01, 0x11, 0x00,
  0xFF, 0xCC, 0x00, 0x06, 0x00, 0x10, 0x10, 0x05, 0xFF, 0xDA, 0x00, 0x08,
  0x01, 0x01, 0x00, 0x00, 0x3F, 0x00, 0xD2, 0xCF, 0x20, 0xFF, 0xD9,
]);

class _FakeNative extends MeteorNative {
  final List<(String, Map<String, Object?>)> sends = [];

  _FakeNative() : super.forTesting();

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    if (name.startsWith('send_')) {
      sends.add((name, args));
    }
    final json = switch (name) {
      'knock_requests' => jsonEncode({
        'roomId': _roomId,
        'requests': <Object>[],
      }),
      'own_membership' => jsonEncode({
        'roomId': _roomId,
        'membership': 'joined',
      }),
      'pinned_messages' => jsonEncode({
        'roomId': _roomId,
        'canPin': false,
        'isLoading': false,
        'messages': <Object>[],
      }),
      'room_identity_warnings' => jsonEncode({
        'roomId': _roomId,
        'warnings': <Object>[],
      }),
      'typing_users' => jsonEncode({'roomId': _roomId, 'users': <Object>[]}),
      _ => null,
    };
    return NativeCommandResult(ok: true, error: null, json: json, bytes: null);
  }
}

class _FakeMediaPicker implements MediaPicker {
  List<PickedMedia> picked = const [];
  PickedMedia? photo;
  PickedMedia? video;
  PickedMedia? captured;
  bool hasCameraApp = true;
  final List<String> calls = [];

  @override
  Future<List<PickedMedia>> pickMedia({required String filterLabel}) async {
    calls.add('pick');
    return picked;
  }

  @override
  Future<PickedMedia?> captureMedia() async {
    calls.add('camera');
    if (!hasCameraApp) {
      throw const NoCameraAppException();
    }
    return captured;
  }

  @override
  Future<PickedMedia?> takePhoto() async {
    calls.add('photo');
    if (!hasCameraApp) {
      throw const NoCameraAppException();
    }
    return photo;
  }

  @override
  Future<PickedMedia?> recordVideo() async {
    calls.add('video');
    return video;
  }
}

void main() {
  late Directory files;
  late _FakeNative native;
  late _FakeMediaPicker picker;
  late List<String> reads;

  setUp(() {
    files = Directory.systemTemp.createTempSync('meteor_media_pick');
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
    picker = _FakeMediaPicker();
    reads = [];
    // The page makes a voice recorder, whose plugin real time lets answer.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_recorderChannel, (call) async => null);
  });

  tearDown(() {
    MeteorNative.instanceForTesting = null;
    ComposerDraftRegistry.instance.clear();
    files.deleteSync(recursive: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_recorderChannel, null);
  });

  PickedMedia file(String name, List<int> bytes) {
    final file = File('${files.path}/$name')..writeAsBytesSync(bytes);
    return (path: file.path, mimeType: null);
  }

  Future<VideoMetadata?> readVideo(
    String path, {
    Future<void>? cancelled,
  }) async {
    reads.add(path);
    final frame = File('${files.path}/frame-${reads.length}.jpg')
      ..writeAsBytesSync(_jpeg);
    return VideoMetadata(
      width: 640,
      height: 360,
      duration: const Duration(seconds: 42),
      thumbnail: VideoThumbnailFile(
        path: frame.path,
        mimeType: 'image/jpeg',
        width: 1,
        height: 1,
      ),
    );
  }

  Future<void> openRoom(WidgetTester tester) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: files.path);
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Room',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                FakeTimeline(
                  messages: [
                    ChatMessage(
                      id: 'id0',
                      eventId: r'$event0',
                      senderId: '@bob:localhost',
                      senderName: 'bob',
                      body: 'hello',
                      timestamp: DateTime(2026, 10, 31),
                    ),
                  ],
                ),
            mediaPicker: picker,
            readVideoMetadata: readVideo,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> choose(WidgetTester tester, String item) async {
    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();
    await tester.tap(find.text(item));
    await tester.pump();
  }

  /// Lets real file reads finish, which fake time alone never does.
  Future<void> pumpUntilFound(
    WidgetTester tester,
    Finder finder, {
    Matcher matcher = findsOne,
  }) async {
    for (var i = 0; i < 100 && finder.evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(finder, matcher);
  }

  testWidgets('Android offers taking a photo and recording a video apart', (
    tester,
  ) async {
    await openRoom(tester);

    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();

    expect(find.text('Media'), findsOne);
    expect(find.byIcon(Icons.photo_library_outlined), findsOne);
    expect(find.text('Take photo'), findsOne);
    expect(find.text('Record video'), findsOne);
    expect(find.text('Camera'), findsNothing);
    expect(find.text('File'), findsOne);
    expect(find.text('Poll'), findsOne);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('iOS offers one camera for photos and videos', (tester) async {
    await openRoom(tester);

    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();

    expect(find.text('Media'), findsOne);
    expect(find.text('Camera'), findsOne);
    expect(find.text('Take photo'), findsNothing);
    expect(find.text('Record video'), findsNothing);
    expect(find.text('File'), findsOne);
    expect(find.text('Poll'), findsOne);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('desktops offer photos and videos without a camera', (
    tester,
  ) async {
    await openRoom(tester);

    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();

    expect(find.text('Media'), findsOne);
    expect(find.text('Take photo'), findsNothing);
    expect(find.text('Record video'), findsNothing);
    expect(find.text('Camera'), findsNothing);
    expect(find.text('File'), findsOne);
    expect(find.text('Poll'), findsOne);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('photos and videos picked together are previewed and each '
      'sent as its own message', (tester) async {
    picker.picked = [
      file('photo.jpg', _jpeg),
      file('clip.mp4', [1, 2, 3]),
    ];
    await openRoom(tester);

    await choose(tester, 'Media');
    await pumpUntilFound(tester, find.textContaining('0:42'));

    expect(find.text('Send 2 attachments'), findsOne);
    expect(find.text('photo.jpg'), findsOne);
    expect(find.text('clip.mp4'), findsOne);
    expect(find.textContaining('0:42'), findsOne);
    final clipRow = find.ancestor(
      of: find.text('clip.mp4'),
      matching: find.byType(Row),
    );
    expect(
      find.descendant(of: clipRow.first, matching: find.byType(Image)),
      findsOne,
    );

    await tester.tap(find.text('Send'));
    await tester.pump();
    for (var i = 0; i < 100 && native.sends.length < 2; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );

    expect(native.sends.map((send) => send.$1), ['send_image', 'send_video']);
    final video = native.sends.last.$2;
    expect(video['durationMillis'], 42000);
    expect(video['width'], 640);
    expect(video['thumbnail'], isA<Map<String, Object?>>());
    expect(reads, hasLength(1), reason: 'the preview read the video once');
    expect(
      files.listSync().where((entry) => entry.path.contains('frame-')),
      isEmpty,
      reason: 'the still frame is deleted once the video is sent',
    );
    expect(find.text('Send 2 attachments'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a photo taken with the camera app goes through the preview', (
    tester,
  ) async {
    picker.photo = file('camera.jpg', _jpeg);
    await openRoom(tester);

    await choose(tester, 'Take photo');
    await pumpUntilFound(tester, find.text('Send attachment'));

    expect(picker.calls, ['photo']);
    expect(find.text('Send attachment'), findsOne);
    expect(native.sends, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('a video recorded with the iOS camera goes through the preview', (
    tester,
  ) async {
    picker.captured = (
      path: file('camera.mov', [1, 2, 3]).path,
      mimeType: 'video/quicktime',
    );
    await openRoom(tester);

    await choose(tester, 'Camera');
    await pumpUntilFound(
      tester,
      find.textContaining('0:42'),
      matcher: findsWidgets,
    );

    expect(picker.calls, ['camera']);
    expect(find.text('Send attachment'), findsOne);
    expect(find.text('camera.mov'), findsOne);
    expect(native.sends, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('an iPhone without a camera says so beside the composer', (
    tester,
  ) async {
    picker.hasCameraApp = false;
    await openRoom(tester);

    await choose(tester, 'Camera');
    await tester.pumpAndSettle();

    expect(find.text('No camera app is available'), findsOne);
    expect(find.byType(SnackBar), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('a phone without a camera app says so beside the composer', (
    tester,
  ) async {
    picker.hasCameraApp = false;
    await openRoom(tester);

    await choose(tester, 'Take photo');
    await tester.pumpAndSettle();

    expect(find.text('No camera app is available'), findsOne);
    expect(find.byType(SnackBar), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  for (final (item, platform) in [
    ('Media', TargetPlatform.android),
    ('Take photo', TargetPlatform.android),
    ('Record video', TargetPlatform.android),
    ('Camera', TargetPlatform.iOS),
  ]) {
    testWidgets('backing out of "$item" changes nothing', (tester) async {
      await openRoom(tester);

      await choose(tester, item);
      await tester.pumpAndSettle();

      expect(picker.calls, hasLength(1));
      expect(find.byType(BottomSheet), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(find.text('The attachments could not be added'), findsNothing);
      expect(native.sends, isEmpty);
    }, variant: TargetPlatformVariant.only(platform));
  }
}
