import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/attachments/pending_attachment.dart';
import 'package:meteor/models/media_file.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/video_metadata.dart';
import 'package:meteor/shortcuts/send_message_shortcut.dart';
import 'package:meteor/pages/chat_room/composer/attachment_send_sheet.dart';

typedef _Sent = ({String name, String? caption, bool isSpoiler});

typedef _ImageEditor = Future<PendingAttachment?> Function(
  PendingAttachment attachment, {
  required bool Function() isStillWanted,
});

PendingAttachment _file(String name, {int size = 10}) => PendingAttachment(
  name: name,
  mimeType: 'application/pdf',
  data: AttachmentFile(path: '/tmp/$name', size: size),
);

PendingAttachment _video(String name, {int size = 10}) => PendingAttachment(
  name: name,
  mimeType: 'video/mp4',
  data: AttachmentFile(path: '/videos/$name', size: size),
);

/// Real deletion runs on the IO thread pool, which no test can wait for. Done
/// here, a frame is gone as soon as the microtasks that follow the sheet's
/// decision have run, so [_settleDeletions] is all a test needs.
Future<void> _deleteFrameAtOnce(String path) async => File(path).deleteSync();

/// Only a timer that fires after the microtask queue has drained, not a wait
/// for anything that takes time.
Future<void> _settleDeletions() => Future<void>.delayed(Duration.zero);

/// A real JPEG, so the preview can decode the still frame.
const _jpegFrame = [
  0xFF,
  0xD8,
  0xFF,
  0xDB,
  0x00,
  0x43,
  0x00,
  0x03,
  0x02,
  0x02,
  0x02,
  0x02,
  0x02,
  0x03,
  0x02,
  0x02,
  0x02,
  0x03,
  0x03,
  0x03,
  0x03,
  0x04,
  0x06,
  0x04,
  0x04,
  0x04,
  0x04,
  0x04,
  0x08,
  0x06,
  0x06,
  0x05,
  0x06,
  0x09,
  0x08,
  0x0A,
  0x0A,
  0x09,
  0x08,
  0x09,
  0x09,
  0x0A,
  0x0C,
  0x0F,
  0x0C,
  0x0A,
  0x0B,
  0x0E,
  0x0B,
  0x09,
  0x09,
  0x0D,
  0x11,
  0x0D,
  0x0E,
  0x0F,
  0x10,
  0x10,
  0x11,
  0x10,
  0x0A,
  0x0C,
  0x12,
  0x13,
  0x12,
  0x10,
  0x13,
  0x0F,
  0x10,
  0x10,
  0x10,
  0xFF,
  0xC9,
  0x00,
  0x0B,
  0x08,
  0x00,
  0x01,
  0x00,
  0x01,
  0x01,
  0x01,
  0x11,
  0x00,
  0xFF,
  0xCC,
  0x00,
  0x06,
  0x00,
  0x10,
  0x10,
  0x05,
  0xFF,
  0xDA,
  0x00,
  0x08,
  0x01,
  0x01,
  0x00,
  0x00,
  0x3F,
  0x00,
  0xD2,
  0xCF,
  0x20,
  0xFF,
  0xD9,
];

PendingAttachment _image(String name) => PendingAttachment(
  name: name,
  mimeType: 'image/png',
  data: AttachmentBytes(Uint8List.fromList([1, 2, 3])),
);

void main() {
  late List<_Sent> sent;
  late List<String> sentAsOriginal;
  late Set<String> failing;
  late TextEditingController composer;

  setUp(() {
    sent = [];
    sentAsOriginal = [];
    failing = {};
    composer = TextEditingController(text: 'half-written message');
  });

  tearDown(() => composer.dispose());

  Future<void> send(
    PendingAttachment attachment, {
    required String? caption,
    required bool isSpoiler,
    required bool sendOriginal,
    required VideoMetadata? video,
  }) async {
    if (failing.contains(attachment.name)) {
      throw HubException('upload limit', code: HubErrorCode.tooLarge);
    }
    sent.add((name: attachment.name, caption: caption, isSpoiler: isSpoiler));
    if (sendOriginal) {
      sentAsOriginal.add(attachment.name);
    }
  }

  final navigatorKey = GlobalKey<NavigatorState>();

  Future<void> openSheet(
    WidgetTester tester,
    List<PendingAttachment> attachments, {
    _ImageEditor? onEditImage,
    Future<void> Function(
      PendingAttachment attachment, {
      required String? caption,
      required bool isSpoiler,
      required bool sendOriginal,
      required VideoMetadata? video,
    })?
    onSend,
    TargetPlatform? platform,
    SendMessageShortcut? sendMessageShortcut,
    VideoMetadataRead? readVideoMetadata,
  }) async {
    final dataDir = Directory.systemTemp.createTempSync('meteor_caption_test');
    addTearDown(() => dataDir.deleteSync(recursive: true));
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    if (sendMessageShortcut != null) {
      settings.setSendMessageShortcut(sendMessageShortcut).ignore();
    }
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          theme: platform == null ? null : ThemeData(platform: platform),
          navigatorKey: navigatorKey,
          localizationsDelegates: appLocalizationsDelegates,
          home: Scaffold(
            body: Builder(
              builder: (context) => Column(
                children: [
                  TextField(controller: composer),
                  TextButton(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (context) => Dialog(
                        child: attachmentSendSheetForTesting(
                          attachments: attachments,
                          onSend: onSend ?? send,
                          onEditImage: onEditImage,
                          readVideoMetadata: readVideoMetadata,
                          deleteStillFrame: _deleteFrameAtOnce,
                        ),
                      ),
                    ),
                    child: const Text('open'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('sends every attachment with the caption on the last one', (
    tester,
  ) async {
    await openSheet(tester, [_file('a.pdf'), _file('b.pdf')]);
    expect(find.text('Send 2 attachments'), findsOne);

    await tester.enterText(
      find.widgetWithText(TextField, 'Add a caption'),
      '  Both reports  ',
    );
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    expect(sent, [
      (name: 'a.pdf', caption: null, isSpoiler: false),
      (name: 'b.pdf', caption: 'Both reports', isSpoiler: false),
    ]);
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('a removed attachment is not sent', (tester) async {
    await openSheet(tester, [_file('a.pdf'), _file('b.pdf')]);

    await tester.tap(find.byTooltip('Remove a.pdf'));
    await tester.pumpAndSettle();
    expect(find.text('Send attachment'), findsOne);
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    expect(sent.map((s) => s.name), ['b.pdf']);
  });

  testWidgets('cancelling sends nothing and keeps the composer draft', (
    tester,
  ) async {
    await openSheet(tester, [_image('shot.png')]);
    await tester.enterText(
      find.widgetWithText(TextField, 'Add a caption'),
      'caption',
    );

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(sent, isEmpty);
    expect(find.byType(Dialog), findsNothing);
    expect(composer.text, 'half-written message');
  });

  testWidgets('cancelling while a video is read gives up on it and sends '
      'nothing', (tester) async {
    final reading = <String, Future<void>?>{};
    await openSheet(
      tester,
      [_video('clip.mp4'), _file('b.pdf')],
      readVideoMetadata: (path, {cancelled}) async {
        reading[path] = cancelled;
        // Like a still frame that never comes, until given up on.
        await cancelled;
        return null;
      },
    );

    await tester.tap(find.text('Send'));
    await tester.pump();
    expect(reading.keys, ['/videos/clip.mp4']);
    expect(sent, isEmpty);

    var givenUp = false;
    unawaited(reading['/videos/clip.mp4']!.then((_) => givenUp = true));
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(givenUp, isTrue);
    expect(sent, isEmpty, reason: 'b.pdf is not sent either');
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('a preview that goes away gives up on reading its videos', (
    tester,
  ) async {
    Future<void>? whenCancelled;
    await openSheet(
      tester,
      [_video('clip.mp4')],
      readVideoMetadata: (path, {cancelled}) {
        whenCancelled = cancelled;
        return Completer<VideoMetadata?>().future;
      },
    );
    var givenUp = false;
    unawaited(whenCancelled!.then((_) => givenUp = true));

    await tester.pumpWidget(const SizedBox());
    await tester.pump();

    expect(givenUp, isTrue);
  });

  group('videos', () {
    late Directory frames;
    late List<String> reads;
    late List<VideoMetadata?> sentVideos;

    setUp(() {
      frames = Directory.systemTemp.createTempSync('meteor_video_frames');
      reads = [];
      sentVideos = [];
    });

    tearDown(() => frames.deleteSync(recursive: true));

    Future<VideoMetadata?> read(String path, {Future<void>? cancelled}) async {
      reads.add(path);
      if (path.contains('broken')) {
        return null;
      }
      final frame = File('${frames.path}/${reads.length}.jpg')
        ..writeAsBytesSync(_jpegFrame);
      return VideoMetadata(
        width: 1280,
        height: 720,
        duration: const Duration(minutes: 1, seconds: 5),
        thumbnail: VideoThumbnailFile(
          path: frame.path,
          mimeType: 'image/jpeg',
          width: 1,
          height: 1,
        ),
      );
    }

    Future<void> sendVideo(
      PendingAttachment attachment, {
      required String? caption,
      required bool isSpoiler,
      required bool sendOriginal,
      required VideoMetadata? video,
    }) async {
      sentVideos.add(video);
      if (video?.thumbnail case final thumbnail?) {
        expect(File(thumbnail.path).existsSync(), isTrue);
      }
      await send(
        attachment,
        caption: caption,
        isSpoiler: isSpoiler,
        sendOriginal: sendOriginal,
        video: video,
      );
    }

    List<String> framesLeft() =>
        frames.listSync().map((entry) => entry.path).toList();

    testWidgets('show their still frame and length beside the photos', (
      tester,
    ) async {
      await tester.runAsync(
        () => openSheet(tester, [
          _image('shot.png'),
          _video('clip.mp4'),
          _video('broken.mp4'),
        ], readVideoMetadata: read),
      );
      await tester.pumpAndSettle();

      final clipTile = find.ancestor(
        of: find.text('clip.mp4'),
        matching: find.byType(Row),
      );
      expect(
        find.descendant(of: clipTile.first, matching: find.byType(Image)),
        findsOne,
      );
      expect(find.textContaining('1:05'), findsOne);
      expect(
        find.byIcon(Icons.movie_outlined),
        findsOne,
        reason: 'the unreadable video shows a placeholder',
      );
      expect(find.byIcon(Icons.play_arrow_rounded), findsNWidgets(2));
    });

    testWidgets('a single video previews large with its length', (
      tester,
    ) async {
      await tester.runAsync(
        () => openSheet(tester, [_video('clip.mp4')], readVideoMetadata: read),
      );
      await tester.pumpAndSettle();

      expect(find.byType(AspectRatio), findsOne);
      expect(find.text('1:05'), findsOne);
    });

    testWidgets('are read once and sent with what the preview read', (
      tester,
    ) async {
      await tester.runAsync(
        () => openSheet(
          tester,
          [_video('clip.mp4'), _video('broken.mp4')],
          readVideoMetadata: read,
          onSend: sendVideo,
        ),
      );
      await tester.pumpAndSettle();

      await tester.runAsync(() async {
        await tester.tap(find.text('Send'));
        await tester.pumpAndSettle();
        await _settleDeletions();
      });
      await tester.pumpAndSettle();

      expect(reads, ['/videos/clip.mp4', '/videos/broken.mp4']);
      expect(sent.map((sent) => sent.name), ['clip.mp4', 'broken.mp4']);
      expect(
        sentVideos.first?.duration,
        const Duration(minutes: 1, seconds: 5),
      );
      expect(sentVideos.last, isNull);
      expect(framesLeft(), isEmpty);
    });

    testWidgets('removing a video deletes its still frame', (tester) async {
      await tester.runAsync(
        () => openSheet(tester, [
          _video('clip.mp4'),
          _file('a.pdf'),
        ], readVideoMetadata: read),
      );
      await tester.pumpAndSettle();
      expect(framesLeft(), hasLength(1));

      await tester.runAsync(() async {
        await tester.tap(find.byTooltip('Remove clip.mp4'));
        await tester.pumpAndSettle();
        await _settleDeletions();
      });

      expect(framesLeft(), isEmpty);
      expect(find.text('clip.mp4'), findsNothing);
    });

    testWidgets('cancelling the preview deletes every still frame', (
      tester,
    ) async {
      await tester.runAsync(
        () => openSheet(tester, [
          _video('a.mp4'),
          _video('b.mp4'),
        ], readVideoMetadata: read),
      );
      await tester.pumpAndSettle();
      expect(framesLeft(), hasLength(2));

      await tester.runAsync(() async {
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        await _settleDeletions();
      });

      expect(framesLeft(), isEmpty);
      expect(sent, isEmpty);
    });

    testWidgets('a video being sent keeps its still frame after the preview '
        'closes, until its send ends', (tester) async {
      final sending = Completer<void>();
      await tester.runAsync(
        () => openSheet(
          tester,
          [_video('clip.mp4')],
          readVideoMetadata: read,
          onSend: (
            attachment, {
            required caption,
            required isSpoiler,
            required sendOriginal,
            required video,
          }) => sending.future,
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Send'));
      await tester.pump();
      await tester.runAsync(() async {
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        await _settleDeletions();
      });

      expect(find.byType(Dialog), findsNothing);
      expect(framesLeft(), hasLength(1));

      await tester.runAsync(() async {
        sending.complete();
        await _settleDeletions();
      });

      expect(framesLeft(), isEmpty);
    });

    testWidgets('a failed video keeps its still frame and retries with what '
        'the preview read', (tester) async {
      failing.add('clip.mp4');
      await tester.runAsync(
        () => openSheet(
          tester,
          [_video('clip.mp4')],
          readVideoMetadata: read,
          onSend: sendVideo,
        ),
      );
      await tester.pumpAndSettle();

      await tester.runAsync(() async {
        await tester.tap(find.text('Send'));
        await tester.pumpAndSettle();
        await _settleDeletions();
      });
      expect(find.text('Retry'), findsOne);
      expect(framesLeft(), hasLength(1));

      failing.clear();
      await tester.runAsync(() async {
        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();
        await _settleDeletions();
      });
      await tester.pumpAndSettle();

      expect(reads, ['/videos/clip.mp4']);
      expect(sent.map((sent) => sent.name), ['clip.mp4']);
      expect(sentVideos, hasLength(2));
      expect(sentVideos.last, isNotNull);
      expect(sentVideos.last, same(sentVideos.first));
      expect(framesLeft(), isEmpty);
      expect(find.byType(Dialog), findsNothing);
    });

    testWidgets('a still frame read after its video was removed is deleted', (
      tester,
    ) async {
      final reading = Completer<void>();
      await openSheet(
        tester,
        [_video('clip.mp4'), _file('a.pdf')],
        readVideoMetadata: (path, {cancelled}) async {
          await reading.future;
          return read(path);
        },
      );

      await tester.tap(find.byTooltip('Remove clip.mp4'));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        reading.complete();
        await _settleDeletions();
      });

      expect(reads, ['/videos/clip.mp4']);
      expect(framesLeft(), isEmpty);
    });
  });

  testWidgets('images are compressed unless the original is asked for', (
    tester,
  ) async {
    await openSheet(tester, [_image('shot.png'), _file('a.pdf')]);

    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    expect(sent, hasLength(2));
    expect(sentAsOriginal, isEmpty);
  });

  testWidgets('only images and videos go out as originals', (tester) async {
    await openSheet(tester, [
      _image('shot.png'),
      _video('clip.mp4'),
      _file('a.pdf'),
    ]);

    expect(
      find.text(
        'Full-size images; images and videos keep location and other details',
      ),
      findsOneWidget,
    );
    await tester.ensureVisible(find.text('Send original'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Send original'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    expect(sentAsOriginal, ['shot.png', 'clip.mp4']);
  });

  testWidgets('videos alone offer to keep where they were recorded', (
    tester,
  ) async {
    await openSheet(tester, [_video('clip.mp4')]);

    expect(
      find.text('With location and other recording details'),
      findsOneWidget,
    );

    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    expect(sent.map((item) => item.name), ['clip.mp4']);
    expect(sentAsOriginal, isEmpty);
  });

  group('an image whose metadata cannot be removed', () {
    final heic = PendingAttachment(
      name: 'photo.heic',
      mimeType: 'image/heic',
      data: const AttachmentFile(path: '/photos/photo.heic', size: 10),
    );
    Finder sendButton() => find.text('Send');
    bool canSend(WidgetTester tester) => tester
        .widget<ButtonStyleButton>(
          find.ancestor(
            of: sendButton(),
            matching: find.byWidgetPredicate(
              (widget) => widget is ButtonStyleButton,
            ),
          ),
        )
        .enabled;

    testWidgets('waits for the original to be asked for', (tester) async {
      await openSheet(tester, [heic]);

      expect(find.textContaining('details cannot be removed'), findsOneWidget);
      expect(canSend(tester), isFalse);

      await tester.tap(find.text('Send original'));
      await tester.pumpAndSettle();

      expect(find.textContaining('details cannot be removed'), findsNothing);
      expect(canSend(tester), isTrue);

      await tester.tap(sendButton());
      await tester.pumpAndSettle();

      expect(sent.map((item) => item.name), ['photo.heic']);
    });

    testWidgets('too large to process is not read for a preview', (
      tester,
    ) async {
      await openSheet(tester, [
        const PendingAttachment(
          name: 'scan.png',
          mimeType: 'image/png',
          data: AttachmentFile(
            path: '/photos/scan.png',
            size: maxProcessableImageBytes + 1,
          ),
        ),
      ]);

      expect(find.textContaining('details cannot be removed'), findsOneWidget);
      expect(find.byType(Image), findsNothing);
      expect(canSend(tester), isFalse);
    });

    testWidgets('can be removed instead', (tester) async {
      await openSheet(tester, [heic, _file('notes.pdf')]);

      await tester.tap(find.byTooltip('Remove photo.heic'));
      await tester.pumpAndSettle();

      expect(canSend(tester), isTrue);
    });

    testWidgets('found only while sending stays to be decided on', (
      tester,
    ) async {
      var refuses = true;
      await openSheet(
        tester,
        [_image('shot.png')],
        onSend:
            (
              attachment, {
              required caption,
              required isSpoiler,
              required sendOriginal,
              required video,
            }) async {
              if (refuses && !sendOriginal) {
                throw const HubException(
                  'refused',
                  code: HubErrorCode.metadataNotRemovable,
                );
              }
              refuses = false;
              sent.add((
                name: attachment.name,
                caption: caption,
                isSpoiler: isSpoiler,
              ));
            },
      );

      await tester.tap(sendButton());
      await tester.pumpAndSettle();

      expect(sent, isEmpty);
      expect(find.textContaining('details cannot be removed'), findsOneWidget);
      expect(canSend(tester), isFalse);

      await tester.ensureVisible(find.text('Send original'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send original'));
      await tester.pumpAndSettle();
      await tester.tap(sendButton());
      await tester.pumpAndSettle();

      expect(sent.map((item) => item.name), ['shot.png']);
    });
  });

  testWidgets('a video whose metadata cannot be removed waits for the user', (
    tester,
  ) async {
    await openSheet(
      tester,
      [_video('clip.webm')],
      onSend:
          (
            attachment, {
            required caption,
            required isSpoiler,
            required sendOriginal,
            required video,
          }) async {
            if (!sendOriginal) {
              throw const HubException(
                'refused',
                code: HubErrorCode.metadataNotRemovable,
              );
            }
            sent.add((
              name: attachment.name,
              caption: caption,
              isSpoiler: isSpoiler,
            ));
          },
    );

    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    expect(sent, isEmpty);
    expect(
      find.textContaining('cannot be removed from this video'),
      findsOneWidget,
    );

    await tester.ensureVisible(find.text('Send original'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Send original'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    expect(sent.map((item) => item.name), ['clip.webm']);
  });

  testWidgets('files alone offer no original to send', (tester) async {
    await openSheet(tester, [_file('a.pdf')]);

    expect(find.text('Send original'), findsNothing);
  });

  testWidgets('images can be sent as spoilers, files never are', (
    tester,
  ) async {
    await openSheet(tester, [_image('shot.png'), _file('a.pdf')]);

    await tester.tap(find.text('Mark as spoiler'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    expect(sent, [
      (name: 'shot.png', caption: null, isSpoiler: true),
      (name: 'a.pdf', caption: null, isSpoiler: false),
    ]);
  });

  testWidgets(
    'an attachment that cannot be read blocks sending until removed',
    (tester) async {
      await openSheet(tester, [
        _file('a.pdf'),
        PendingAttachment.unusable('host.txt', AttachmentProblem.notShared),
      ]);

      expect(
        find.text(
          'Meteor was not given access to this file. Drop it from a file '
          'manager or pick it again.',
        ),
        findsOne,
      );
      expect(
        find.text('Remove the attachments that cannot be sent to continue'),
        findsOne,
      );
      await tester.tap(find.text('Send'));
      await tester.pumpAndSettle();
      expect(sent, isEmpty);

      await tester.tap(find.byTooltip('Remove host.txt'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send'));
      await tester.pumpAndSettle();
      expect(sent.map((s) => s.name), ['a.pdf']);
    },
  );

  testWidgets('a failed send stays in the preview to retry', (tester) async {
    failing.add('b.pdf');
    await openSheet(tester, [_file('a.pdf'), _file('b.pdf')]);

    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    expect(sent.map((s) => s.name), ['a.pdf']);
    expect(find.text('Send attachment'), findsOne);
    expect(find.textContaining('Could not send file'), findsOne);
    expect(find.text('Retry'), findsOne);

    failing.clear();
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(sent.map((s) => s.name), ['a.pdf', 'b.pdf']);
    expect(find.byType(Dialog), findsNothing);
  });

  group('editing an image', () {
    // Created inside each test, so it completes in the test's fake async zone.
    late Completer<PendingAttachment?> editorResult;
    late List<bool Function()> editRequests;

    Future<PendingAttachment?> edit(
      PendingAttachment attachment, {
      required bool Function() isStillWanted,
    }) {
      editRequests.add(isStillWanted);
      return editorResult.future;
    }

    bool isEnabled(WidgetTester tester, Finder button) {
      final widget = tester.widget<ButtonStyleButton>(button);
      return widget.onPressed != null;
    }

    VoidCallback? iconAction(WidgetTester tester, IconData icon) => tester
        .widget<IconButton>(find.widgetWithIcon(IconButton, icon))
        .onPressed;

    void startEditing() {
      editorResult = Completer();
      editRequests = [];
    }

    testWidgets('locks the preview until the editor returns', (tester) async {
      startEditing();
      await openSheet(tester, [_image('shot.png')], onEditImage: edit);

      await tester.tap(find.byTooltip('Edit image'));
      await tester.pump();

      expect(editRequests, hasLength(1));
      expect(
        isEnabled(tester, find.widgetWithText(TextButton, 'Cancel')),
        isFalse,
      );
      expect(
        isEnabled(tester, find.widgetWithText(FilledButton, 'Send')),
        isFalse,
      );
      expect(iconAction(tester, Icons.edit_outlined), isNull);
      expect(iconAction(tester, Icons.close), isNull);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.tapAt(const Offset(5, 5));
      await tester.pump();
      expect(find.byType(Dialog), findsOne);
      expect(editRequests.single(), isTrue);

      editorResult.complete(
        PendingAttachment(
          name: 'shot_edited.png',
          mimeType: 'image/png',
          data: AttachmentBytes(Uint8List.fromList([4, 5, 6])),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('shot_edited.png'), findsOne);
      expect(
        isEnabled(tester, find.widgetWithText(FilledButton, 'Send')),
        isTrue,
      );
      await tester.tap(find.text('Send'));
      await tester.pumpAndSettle();
      expect(sent.map((s) => s.name), ['shot_edited.png']);
    });

    testWidgets('a preview that went away no longer wants its editor', (
      tester,
    ) async {
      startEditing();
      await openSheet(tester, [_image('shot.png')], onEditImage: edit);
      await tester.tap(find.byTooltip('Edit image'));
      await tester.pump();
      expect(editRequests.single(), isTrue);

      await tester.pumpWidget(const SizedBox());

      expect(editRequests.single(), isFalse);
      editorResult.complete(null);
    });

    testWidgets('a finished send closes only the preview', (tester) async {
      final sending = Completer<void>();
      await openSheet(
        tester,
        [_image('shot.png')],
        onSend: (
          attachment, {
          required caption,
          required isSpoiler,
          required sendOriginal,
          required video,
        }) => sending.future,
      );

      await tester.tap(find.text('Send'));
      await tester.pump();
      unawaited(
        navigatorKey.currentState!.push(
          MaterialPageRoute<void>(builder: (_) => const Text('above')),
        ),
      );
      await tester.pumpAndSettle();

      sending.complete();
      await tester.pumpAndSettle();

      expect(find.text('above'), findsOne);
      expect(find.byType(Dialog, skipOffstage: false), findsNothing);
    });
  });

  group('the caption', () {
    final caption = find.widgetWithText(TextField, 'Add a caption');

    Future<bool> pressEnter(
      WidgetTester tester, [
      LogicalKeyboardKey? modifier,
    ]) async {
      if (modifier != null) {
        await tester.sendKeyDownEvent(modifier);
      }
      final handled = await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      if (modifier != null) {
        await tester.sendKeyUpEvent(modifier);
      }
      await tester.pumpAndSettle();
      return handled;
    }

    testWidgets('spans lines on desktop and sends from the keyboard on '
        'phones', (tester) async {
      await openSheet(tester, [_file('a.pdf')], platform: TargetPlatform.linux);
      var field = tester.widget<TextField>(caption);
      expect(field.keyboardType, TextInputType.multiline);
      expect(field.textInputAction, TextInputAction.newline);

      await tester.pumpWidget(const SizedBox());
      await openSheet(tester, [
        _file('a.pdf'),
      ], platform: TargetPlatform.android);
      field = tester.widget<TextField>(caption);
      expect(field.textInputAction, TextInputAction.send);
    });

    testWidgets('a held send key that cannot send adds no line breaks', (
      tester,
    ) async {
      await openSheet(tester, [
        _file('a.pdf'),
        PendingAttachment.unusable('host.txt', AttachmentProblem.notShared),
      ], platform: TargetPlatform.linux);
      await tester.enterText(caption, 'Report');

      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      expect(await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter), isTrue);
      expect(await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter), isTrue);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(sent, isEmpty);
      expect(tester.widget<TextField>(caption).controller?.text, 'Report');
    });

    for (final (shortcut, sendModifier, newLineModifier) in [
      (SendMessageShortcut.enter, null, LogicalKeyboardKey.shiftLeft),
      (
        SendMessageShortcut.primaryModifierEnter,
        LogicalKeyboardKey.controlLeft,
        null,
      ),
    ]) {
      testWidgets('follows the send shortcut (${shortcut.name})', (
        tester,
      ) async {
        await openSheet(
          tester,
          [_file('a.pdf')],
          platform: TargetPlatform.linux,
          sendMessageShortcut: shortcut,
        );
        await tester.enterText(caption, 'Report');

        expect(await pressEnter(tester, newLineModifier), isFalse);
        expect(sent, isEmpty);
        expect(await pressEnter(tester, sendModifier), isTrue);
        expect(sent, [(name: 'a.pdf', caption: 'Report', isSpoiler: false)]);
      });

      testWidgets('waits for the IME to commit (${shortcut.name})', (
        tester,
      ) async {
        await openSheet(
          tester,
          [_file('a.pdf')],
          platform: TargetPlatform.linux,
          sendMessageShortcut: shortcut,
        );
        await tester.showKeyboard(caption);
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: 'baogao',
            selection: TextSelection.collapsed(offset: 6),
            composing: TextRange(start: 0, end: 6),
          ),
        );
        await tester.pump();

        expect(await pressEnter(tester, sendModifier), isFalse);
        expect(sent, isEmpty);
        expect(find.byType(Dialog), findsOne);
      });
    }
  });
}
