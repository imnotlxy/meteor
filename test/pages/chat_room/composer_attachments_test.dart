import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/chat_room/chat_room_parts.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/services/attachments/media_picker.dart';
import 'package:meteor/services/attachments/pending_attachment.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/builders.dart';
import '../../support/chat_room_parts.dart';
import '../../support/fake_native.dart';

class _FakeMediaPicker implements MediaPicker {
  List<PickedMedia> picked = const [];
  PickedMedia? photo;
  bool hasCameraApp = true;
  Completer<void>? gate;
  final List<String> filterLabels = [];

  @override
  Future<List<PickedMedia>> pickMedia({required String filterLabel}) async {
    filterLabels.add(filterLabel);
    await gate?.future;
    return picked;
  }

  @override
  Future<PickedMedia?> takePhoto() async {
    if (!hasCameraApp) {
      throw const NoCameraAppException();
    }
    return photo;
  }

  @override
  Future<PickedMedia?> captureMedia() async => null;

  @override
  Future<PickedMedia?> recordVideo() async => null;
}

List<String> _sends(FakeNative native) => [
  for (final command in native.commands)
    if (command.name.startsWith('send_')) command.name,
];

/// Attachments are picked, previewed and sent with no page around them: the
/// stand-in for the page plays the user in the preview, through the same
/// callbacks the preview calls.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory files;
  late FakeNative native;
  late FakeChatRoomEffects effects;
  late _FakeMediaPicker picker;

  setUp(() {
    files = Directory.systemTemp.createTempSync('composer_attachments');
    native = FakeNative(responses: chatRoomResponses);
    MeteorNative.instanceForTesting = native;
    effects = FakeChatRoomEffects();
    picker = _FakeMediaPicker();
  });
  tearDown(() {
    closeChatRoomParts();
    MeteorNative.instanceForTesting = null;
    ComposerDraftRegistry.instance.clear();
    files.deleteSync(recursive: true);
  });

  PickedMedia file(String name) {
    final file = File('${files.path}/$name')..writeAsBytesSync([1, 2, 3]);
    return (path: file.path, mimeType: null);
  }

  ChatRoomParts open({bool disposesAtEnd = true}) => openChatRoomParts(
    effects: effects,
    mediaPicker: picker,
    disposesAtEnd: disposesAtEnd,
  );

  /// The user sends every attachment the preview shows.
  void sendAllInPreview() {
    effects.onPreviewAttachments =
        (
          attachments, {
          required replyingToName,
          required onSend,
          required onEditImage,
        }) async {
          for (final attachment in attachments) {
            await onSend(
              attachment,
              caption: 'look',
              isSpoiler: false,
              sendOriginal: false,
              video: null,
            );
          }
        };
  }

  test('what the user picks is previewed, under the label the page words, '
      'and sent from there', () async {
    picker.picked = [file('notes.txt'), file('data.bin')];
    final parts = open();
    sendAllInPreview();

    await parts.attachments.pickMedia();

    expect(picker.filterLabels, [effects.mediaFilterLabel]);
    expect(
      [
        for (final attachment in effects.previewedAttachments.single)
          attachment.name,
      ],
      ['notes.txt', 'data.bin'],
    );
    expect(_sends(native), ['send_file', 'send_file']);
    expect(native.argsOf('send_file').first['caption'], 'look');
    expect(parts.attachments.canAdd, isTrue);
    expect(parts.attachments.failure, isNull);
  });

  test('nothing more can be added while some are being collected or '
      'previewed, and the page is told', () async {
    picker
      ..picked = [file('notes.txt')]
      ..gate = Completer();
    final parts = open();
    final states = <(bool, bool)>[];
    parts.attachments.addListener(
      () =>
          states.add((parts.attachments.isPreparing, parts.attachments.canAdd)),
    );
    final previewing = Completer<void>();
    effects.onPreviewAttachments =
        (
          attachments, {
          required replyingToName,
          required onSend,
          required onEditImage,
        }) {
          expect(parts.attachments.canAdd, isFalse);
          return previewing.future;
        };

    final picking = parts.attachments.pickMedia();
    expect(parts.attachments.isPreparing, isTrue);
    expect(parts.attachments.canAdd, isFalse);
    picker.gate!.complete();
    await Future.doWhile(() async {
      await Future<void>.delayed(const Duration(milliseconds: 1));
      return effects.previewedAttachments.isEmpty;
    });
    expect(parts.attachments.isPreparing, isFalse);

    previewing.complete();
    await picking;

    expect(parts.attachments.canAdd, isTrue);
    expect(states, [
      (true, false),
      (false, true),
      (false, false),
      (false, true),
    ]);
  });

  test('a preview the user closed without sending keeps the reply; one '
      'they sent from ends it', () async {
    picker.picked = [file('notes.txt')];
    final parts = open();
    parts.composer.replyTo(
      chatMessage(id: 'm1', eventId: r'$m1', senderName: 'Ann'),
    );

    await parts.attachments.pickMedia();
    expect(effects.previewReplyNames, ['Ann']);
    expect(_sends(native), isEmpty);
    expect(parts.composer.replyingToMessage?.id, 'm1');

    sendAllInPreview();
    await parts.attachments.pickMedia();
    expect(native.argsOf('send_file').single['replyToEventId'], r'$m1');
    expect(parts.composer.replyingToMessage, isNull);
  });

  test('a camera that is not there is told of beside the composer, where '
      'it can be tried again', () async {
    picker.hasCameraApp = false;
    final parts = open();

    await parts.attachments.takePhoto();

    final failure = parts.attachments.failure!;
    expect(failure.isNoCameraApp, isTrue);
    expect(failure.clipboardError, isNull);
    expect(effects.previewedAttachments, isEmpty);

    picker
      ..hasCameraApp = true
      ..photo = file('photo.bin');
    failure.retry();
    await Future.doWhile(() async {
      await Future<void>.delayed(const Duration(milliseconds: 1));
      return effects.previewedAttachments.isEmpty;
    });

    expect(parts.attachments.failure, isNull);
    expect(effects.previewedAttachments.single.single.name, 'photo.bin');
  });

  test('nothing is added to a message being edited', () async {
    picker.picked = [file('notes.txt')];
    final parts = open();
    parts.composer.edit(
      chatMessage(id: 'm1', eventId: r'$m1', isMe: true, canEdit: true),
    );
    await pumpEventQueue();
    expect(parts.composer.editingMessage, isNotNull);

    expect(parts.attachments.canAdd, isFalse);
    await parts.attachments.pickMedia();

    expect(effects.previewedAttachments, isEmpty);
  });

  test(
    'an image edited in the preview comes back as a new attachment',
    () async {
      picker.picked = [file('photo.bin')];
      final parts = open();
      effects.editedImage = ImageEditorResult(
        action: ImageEditorAction.apply,
        bytes: Uint8List.fromList([9, 9]),
        width: 4,
        height: 3,
      );
      PendingAttachment? edited;
      effects.onPreviewAttachments =
          (
            attachments, {
            required replyingToName,
            required onSend,
            required onEditImage,
          }) async {
            edited = await onEditImage(
              attachments.single,
              isStillWanted: () => true,
            );
          };

      await parts.attachments.pickMedia();

      expect(effects.editedImageSources.single, [1, 2, 3]);
      expect(edited?.name, 'photo_edited.png');
      expect(edited?.mimeType, 'image/png');
      expect((edited?.width, edited?.height), (4, 3));
    },
  );

  test('an image the preview no longer wants edited opens no editor', () async {
    picker.picked = [file('photo.bin')];
    final parts = open();
    PendingAttachment? edited;
    effects.onPreviewAttachments =
        (
          attachments, {
          required replyingToName,
          required onSend,
          required onEditImage,
        }) async {
          edited = await onEditImage(
            attachments.single,
            isStillWanted: () => false,
          );
        };

    await parts.attachments.pickMedia();

    expect(edited, isNull);
    expect(effects.editedImageSources, isEmpty);
  });

  test('what was picked is not previewed once the parts are gone', () async {
    picker
      ..picked = [file('notes.txt')]
      ..gate = Completer();
    final parts = open(disposesAtEnd: false);
    final picking = parts.attachments.pickMedia();

    parts.dispose(keepTimelineOpen: false);
    picker.gate!.complete();
    await picking;

    expect(effects.previewedAttachments, isEmpty);
  });
}
