import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/composer/image_pack_picker.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/services/formatting/message_html.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/widgets/formatting_text_field.dart';
import 'package:meteor/widgets/message_image_preview.dart';
import 'package:meteor_files/meteor_files.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/media_previews.dart';

const _roomId = '!group:localhost';
const _directRoomId = '!direct:localhost';
const _imageSource = '{"url":"mxc://localhost/photo"}';

class _FakeNative extends FakeNative {
  _FakeNative()
    : super(
        responses: {
          ...chatRoomResponses,
          'user_presence': FakeNative.notFaked,
          'user_presences': FakeNative.notFaked,
          'room_permalink': {
            'roomId': _roomId,
            'alias': null,
            'via': ['localhost'],
          },
          'create_direct_chat': _directRoomId,
        },
      );

  /// Saved message drafts by room.
  Map<String, Map<String, Object?>> get savedDrafts => {
    for (final args in argsOf('save_composer_draft'))
      if (args['slot'] == 'message')
        args['roomId']! as String: (args['draft']! as Map)
            .cast<String, Object?>(),
  };
}

class _FakeClipboard implements ImageClipboard {
  _FakeClipboard({required this.isSupported, this.failure});

  @override
  final bool isSupported;

  final ImageClipboardError? failure;

  final List<({Uint8List bytes, String? mimeType})> writes = [];

  @override
  Future<void> write(Uint8List bytes, {String? mimeType}) async {
    if (failure case final error?) {
      throw ImageClipboardException(error);
    }
    writes.add((bytes: bytes, mimeType: mimeType));
  }
}

class _LinkRecorder implements MatrixLinkHandler {
  final List<MatrixRoomLink> opened = [];

  @override
  void openRoomLink(MatrixRoomLink link) => opened.add(link);

  @override
  void openUserLink(MatrixUserLink link) {}
}

ChatMessage _message({
  String body = 'Lunch at noon?',
  String? imageSource,
  String? imageMimeType,
  String? imageFileName,
}) => ChatMessage(
  id: 'target',
  eventId: r'$target',
  senderId: '@erin:localhost',
  senderName: 'Erin',
  body: body,
  content: imageSource == null
      ? TextContent.text
      : ImageContent(
          ChatImage(
            source: imageSource,
            width: 200,
            height: 150,
            mimeType: imageMimeType,
            fileName: imageFileName,
          ),
        ),
  timestamp: DateTime(2026, 1, 1, 10),
);

final _desktop = TargetPlatformVariant.only(TargetPlatform.linux);

void main() {
  showMediaPreviews();
  late Directory dataDir;
  late _FakeNative native;
  late _LinkRecorder links;
  final originalFetcher = MessageImageRepository.instance.fetcher;

  setUp(() async {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
    links = _LinkRecorder();
    MatrixLinkRouter.instance.attach(links);
    dataDir = await Directory.systemTemp.createTemp('meteor_menu_extras');
  });
  tearDown(() async {
    MeteorNative.instanceForTesting = null;
    MatrixLinkRouter.instance.detach(links);
    ImageClipboard.instanceForTesting = null;
    ImagePackStore.instance.clear();
    MessageImageRepository.instance.fetcher = originalFetcher;
    await dataDir.delete(recursive: true);
  });

  Future<void> openRoom(
    WidgetTester tester,
    ChatMessage message, {
    String? directUserId,
  }) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Lounge',
            directUserId: directUserId,
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                FakeTimeline(messages: [message]),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> openMenu(WidgetTester tester, Finder target) async {
    await tester.longPress(target);
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> openMore(WidgetTester tester, Finder target) async {
    await openMenu(tester, target);
    await tester.tap(find.text('More'));
    await tester.pump(const Duration(seconds: 1));
  }

  group('reply privately', () {
    testWidgets('quotes the message in the direct chat with its sender', (
      tester,
    ) async {
      await openRoom(tester, _message());

      await openMore(tester, find.textContaining('Lunch at noon?'));
      await tester.tap(find.text('Reply privately'));
      await tester.pump(const Duration(seconds: 1));

      final directChat = native.commands.singleWhere(
        (call) => call.name == 'create_direct_chat',
      );
      expect(directChat.args['userId'], '@erin:localhost');
      final draft = native.savedDrafts[_directRoomId];
      expect(draft, isNotNull);
      expect(draft!['target'], isNull);
      expect(draft['plainText'], 'Erin wrote in Lounge:\nLunch at noon?\n');
      final html = draft['htmlText'] as String;
      expect(html, startsWith('<blockquote $literalQuoteAttribute>'));
      expect(
        html,
        contains(
          '<a href="https://matrix.to/#/!group%3Alocalhost/%24target'
          '?via=localhost">Erin wrote in Lounge:</a>',
        ),
      );
      expect(links.opened.single.roomIdOrAlias, _directRoomId);
      expect(native.savedDrafts.containsKey(_roomId), isFalse);
    });

    testWidgets('is not offered in a direct chat', (tester) async {
      await openRoom(tester, _message(), directUserId: '@erin:localhost');

      await openMore(tester, find.textContaining('Lunch at noon?'));

      expect(find.text('Copy link'), findsOneWidget);
      expect(find.text('Reply privately'), findsNothing);
    });
  });

  group('image actions', () {
    final picture = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]);

    void serveOriginal() {
      MessageImageRepository.instance.fetcher = ({
        required roomId,
        required imageSource,
        required imageThumbnailSource,
        required width,
        required height,
        required original,
        required animated,
        required refetch,
      }) async => picture;
    }

    testWidgets('copying puts the original picture on the clipboard', (
      tester,
    ) async {
      final clipboard = _FakeClipboard(isSupported: true);
      ImageClipboard.instanceForTesting = clipboard;
      serveOriginal();
      await openRoom(
        tester,
        _message(
          body: '',
          imageSource: _imageSource,
          imageMimeType: 'image/png',
        ),
      );

      await openMenu(tester, find.byType(MessageImagePreview));
      expect(find.text('Save'), findsOneWidget);
      await tester.tap(find.text('Copy image'));
      await tester.pump(const Duration(seconds: 1));

      expect(clipboard.writes.single.bytes, picture);
      expect(clipboard.writes.single.mimeType, 'image/png');
      expect(find.byType(SnackBar), findsNothing);
    });

    Future<void> copyFailing(
      WidgetTester tester,
      ImageClipboardError failure,
    ) async {
      ImageClipboard.instanceForTesting = _FakeClipboard(
        isSupported: true,
        failure: failure,
      );
      serveOriginal();
      await openRoom(tester, _message(body: '', imageSource: _imageSource));
      await openMenu(tester, find.byType(MessageImagePreview));
      await tester.tap(find.text('Copy image'));
      await tester.pump(const Duration(seconds: 1));
    }

    testWidgets('a failed copy says so', (tester) async {
      await copyFailing(tester, ImageClipboardError.unavailable);

      expect(find.byType(SnackBar), findsOneWidget);
    });

    testWidgets('a clipboard another app holds leaves the copy unsaid', (
      tester,
    ) async {
      await copyFailing(tester, ImageClipboardError.busy);

      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('copying is not offered without an image clipboard', (
      tester,
    ) async {
      ImageClipboard.instanceForTesting = _FakeClipboard(isSupported: false);
      serveOriginal();
      await openRoom(tester, _message(body: '', imageSource: _imageSource));

      await openMenu(tester, find.byType(MessageImagePreview));

      expect(find.text('Save'), findsOneWidget);
      expect(find.text('Copy image'), findsNothing);
    });

    testWidgets(
      'copying is offered where the platform has an image clipboard',
      (tester) async {
        serveOriginal();
        await openRoom(tester, _message(body: '', imageSource: _imageSource));

        await openMenu(tester, find.byType(MessageImagePreview));

        expect(find.text('Save'), findsOneWidget);
        expect(
          find.text('Copy image'),
          defaultTargetPlatform == TargetPlatform.fuchsia
              ? findsNothing
              : findsOneWidget,
        );
      },
      variant: TargetPlatformVariant.all(),
    );
  });

  group('replying to a selection', () {
    FormattedText composerText(WidgetTester tester) {
      final field = tester.widget<TextField>(find.byType(TextField));
      return (field.controller! as FormattingTextEditingController)
          .formattedText;
    }

    testWidgets('quotes only the selected words', (tester) async {
      await openRoom(tester, _message(body: 'first second third'));
      final text = find.textContaining('first second third');
      final start = tester.getTopLeft(text) + const Offset(1, 8);

      final gesture = await tester.startGesture(
        start,
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveBy(const Offset(30, 0));
      await tester.pump();
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 500));

      await tester.tap(
        text,
        buttons: kSecondaryButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.text('Reply'));
      await tester.pump(const Duration(seconds: 1));

      final composed = composerText(tester);
      final quoted = composed.text.split('\n').first;
      expect(quoted, isNotEmpty);
      expect('first second third'.startsWith(quoted), isTrue);
      expect(quoted.length, lessThan('first second third'.length));
      expect(composed.text, '$quoted\n');
      expect(
        composed.spansOf(TextFormat.quote).single,
        FormatSpan(TextFormat.quote, 0, quoted.length, isLiteral: true),
      );
      expect(find.text('Replying to Erin'), findsOneWidget);
    }, variant: _desktop);

    testWidgets('the select text sheet replies with what is selected', (
      tester,
    ) async {
      await openRoom(tester, _message(body: 'first second third'));

      await openMore(tester, find.textContaining('first second third'));
      await tester.tap(find.text('Select text'));
      await tester.pumpAndSettle();
      final sheetText = find.descendant(
        of: find.byType(SelectableText),
        matching: find.byType(EditableText),
      );
      await tester.longPressAt(
        tester.getTopLeft(sheetText) + const Offset(8, 8),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Reply'));
      await tester.pumpAndSettle();

      final composed = composerText(tester);
      expect(composed.text, 'first\n');
      expect(
        composed.spansOf(TextFormat.quote).single,
        FormatSpan(TextFormat.quote, 0, 5, isLiteral: true),
      );
      expect(find.text('Replying to Erin'), findsOneWidget);
      expect(find.byType(SelectableText), findsNothing);
    });

    testWidgets('without a selection replies as usual', (tester) async {
      await openRoom(tester, _message(body: 'first second third'));

      await tester.tap(
        find.textContaining('first second third'),
        buttons: kSecondaryButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.text('Reply'));
      await tester.pump(const Duration(seconds: 1));

      expect(composerText(tester).text, isEmpty);
      expect(find.text('Replying to Erin'), findsOneWidget);
    }, variant: _desktop);
  });

  group('adding a picture to my stickers', () {
    const encryptedSource =
        '{"file":{"url":"mxc://localhost/secret","v":"v2"}}';
    const myPack = {
      'id': 'user',
      'source': 'user',
      'displayName': 'My pack',
      'isEnabledGlobally': false,
      'images': [
        {
          'shortcode': 'holiday',
          'url': 'mxc://localhost/readable',
          'isSticker': true,
          'isEmoticon': false,
        },
      ],
    };

    Future<Map<String, Object?>> addedFrom(
      WidgetTester tester,
      ChatMessage message,
    ) async {
      await openRoom(tester, message);
      await openMore(tester, find.byType(MessageImagePreview));
      await tester.tap(find.text('Add to my stickers'));
      await tester.pump(const Duration(seconds: 1));
      return native.argsOf('add_message_image_to_user_pack').single;
    }

    testWidgets('an encrypted picture goes with the keys that read it', (
      tester,
    ) async {
      native.responses['add_message_image_to_user_pack'] = [myPack];

      final added = await addedFrom(
        tester,
        _message(
          body: 'holiday.final.jpg',
          imageSource: encryptedSource,
          imageMimeType: 'image/jpeg',
          imageFileName: 'holiday.final.jpg',
        ),
      );

      expect(added['source'], encryptedSource);
      expect(added['roomId'], _roomId);
      final image = added['image']! as Map;
      expect(image['shortcode'], 'holiday.final');
      expect(image['body'], 'holiday.final');
      expect(image['url'], '');
      expect(image['mimeType'], 'image/jpeg');
      expect(image['isEmoticon'], isFalse);
      expect(find.text('Added to your stickers'), findsOneWidget);
      final packs = ImagePackStore.instance.cached(_roomId);
      expect(packs?.single.images.single.shortcode, 'holiday');
    });

    testWidgets('a caption describes the sticker rather than the file name', (
      tester,
    ) async {
      native.responses['add_message_image_to_user_pack'] = [myPack];

      final added = await addedFrom(
        tester,
        _message(
          body: 'Party Cat',
          imageSource: _imageSource,
          imageFileName: 'IMG_0001.png',
        ),
      );

      expect(added['source'], _imageSource);
      final image = added['image']! as Map;
      expect(image['body'], 'Party Cat');
      expect(image['url'], 'mxc://localhost/photo');
    });

    testWidgets('a picture that could not be added says so once', (
      tester,
    ) async {
      native.responses['add_message_image_to_user_pack'] = FakeNative.notFaked;

      await addedFrom(tester, _message(body: '', imageSource: _imageSource));

      expect(find.text('Could not add to your stickers'), findsOneWidget);
      expect(find.byType(SnackBar), findsOneWidget);
    });
  });
}
