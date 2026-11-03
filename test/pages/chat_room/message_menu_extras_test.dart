import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/services/formatting/message_html.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/widgets/formatting_text_field.dart';
import 'package:meteor/widgets/message_image_preview.dart';
import 'package:meteor_files/meteor_files.dart';

import '../../support/fake_timeline.dart';

const _roomId = '!group:localhost';
const _directRoomId = '!direct:localhost';
const _imageSource = '{"url":"mxc://localhost/photo"}';

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final List<({String name, Map<String, Object?> args})> calls = [];

  /// Saved message drafts by room.
  final Map<String, Map<String, Object?>> savedDrafts = {};

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    calls.add((name: name, args: args));
    if (name.startsWith('user_presence')) {
      return const NativeCommandResult(
        ok: false,
        error: 'not faked',
        json: null,
        bytes: null,
      );
    }
    if (name == 'save_composer_draft' && args['slot'] == 'message') {
      savedDrafts[args['roomId'] as String] = (args['draft'] as Map)
          .cast<String, Object?>();
    }
    final json = switch (name) {
      'knock_requests' => jsonEncode({
        'roomId': args['roomId'],
        'requests': <Object>[],
      }),
      'own_membership' => jsonEncode({
        'roomId': args['roomId'],
        'membership': 'joined',
      }),
      'pinned_messages' => jsonEncode({
        'roomId': args['roomId'],
        'canPin': false,
        'isLoading': false,
        'messages': <Object>[],
      }),
      'room_identity_warnings' => jsonEncode({
        'roomId': args['roomId'],
        'warnings': <Object>[],
      }),
      'typing_users' => jsonEncode({
        'roomId': args['roomId'],
        'users': <Object>[],
      }),
      'room_permalink' => jsonEncode({
        'roomId': _roomId,
        'alias': null,
        'via': ['localhost'],
      }),
      'create_direct_chat' => jsonEncode(_directRoomId),
      _ => null,
    };
    return NativeCommandResult(ok: true, error: null, json: json, bytes: null);
  }
}

class _FakeClipboard implements ImageClipboard {
  _FakeClipboard({required this.isSupported});

  @override
  final bool isSupported;

  final List<({Uint8List bytes, String? mimeType})> writes = [];

  @override
  Future<void> write(Uint8List bytes, {String? mimeType}) async {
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
}) => ChatMessage(
  id: 'target',
  eventId: r'$target',
  senderId: '@erin:localhost',
  senderName: 'Erin',
  body: body,
  imageSource: imageSource,
  imageWidth: imageSource == null ? null : 200,
  imageHeight: imageSource == null ? null : 150,
  imageMimeType: imageMimeType,
  timestamp: DateTime(2026, 1, 1, 10),
);

final _desktop = TargetPlatformVariant.only(TargetPlatform.linux);

void main() {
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

      final directChat = native.calls.singleWhere(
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
}
