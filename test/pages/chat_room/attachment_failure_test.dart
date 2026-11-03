import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor_files/meteor_files.dart';

import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!attachments:localhost';
const _fileSelectorChannel = MethodChannel('plugins.flutter.io/file_selector');
const _recorderChannel = MethodChannel('com.llfbandit.record/messages');

class _FakeTransfer implements AttachmentTransfer {
  _FakeTransfer(this.answers);

  final List<ClipboardAttachment> answers;
  int reads = 0;

  @override
  bool get isSupported => true;

  @override
  Stream<AttachmentDragEvent> get drags => const Stream.empty();

  @override
  Future<ClipboardAttachment> readClipboard() async => answers[reads++];
}

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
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
        'roomId': args['roomId'],
        'warnings': <Object>[],
      }),
      'typing_users' => jsonEncode({'roomId': _roomId, 'users': <Object>[]}),
      _ => null,
    };
    return NativeCommandResult(ok: true, error: null, json: json, bytes: null);
  }
}

List<ChatMessage> _timelineMessages() => [
  ChatMessage(
    id: 'id0',
    eventId: r'$event0',
    senderId: '@bob:localhost',
    senderName: 'bob',
    body: 'hello',
    timestamp: DateTime(2026, 10, 30),
  ),
];

Future<void> _openRoom(WidgetTester tester) async {
  MeteorNative.instanceForTesting = _FakeNative();
  tester.view.physicalSize = const Size(600, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final settings = createTestSettings();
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
              FakeTimeline(messages: _timelineMessages()),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

final _composer = find.byType(TextField);

String _composerText(WidgetTester tester) =>
    tester.widget<TextField>(_composer).controller!.text;

Future<void> _paste(WidgetTester tester) async {
  await _pressPaste(tester);
  await tester.pumpAndSettle();
}

Future<void> _pressPaste(WidgetTester tester) async {
  await tester.tap(_composer);
  await tester.pump();
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
}

void main() {
  late int textPastes;

  _FakeTransfer clipboard(List<ClipboardAttachment> answers) {
    final transfer = _FakeTransfer(answers);
    AttachmentTransfer.instanceForTesting = transfer;
    return transfer;
  }

  setUp(() {
    textPastes = 0;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        textPastes++;
        return {'text': 'caption that came along'};
      }
      return null;
    });
    messenger.setMockMethodCallHandler(_recorderChannel, (call) async => null);
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    AttachmentTransfer.instanceForTesting = null;
    messenger
      ..setMockMethodCallHandler(SystemChannels.platform, null)
      ..setMockMethodCallHandler(_fileSelectorChannel, null)
      ..setMockMethodCallHandler(_recorderChannel, null);
    MeteorNative.instanceForTesting = null;
    ComposerDraftRegistry.instance.clear();
  });

  testWidgets('a copied image that cannot be read is reported beside the '
      'composer instead of pasting its text', (tester) async {
    final transfer = clipboard([
      const ClipboardImageFailure(ClipboardImageError.undecodable),
      ClipboardImage(Uint8List.fromList([1, 2, 3]), 'image/png'),
    ]);
    await _openRoom(tester);

    await _paste(tester);

    expect(
      find.text('The copied image is damaged or in an unsupported format'),
      findsOne,
    );
    expect(_composerText(tester), isEmpty);
    expect(textPastes, 0);
    expect(find.byType(SnackBar), findsNothing);

    await tester.tap(find.widgetWithText(TextButton, 'Retry'));
    await tester.pumpAndSettle();

    expect(transfer.reads, 2);
    expect(
      find.text('The copied image is damaged or in an unsupported format'),
      findsNothing,
    );
    expect(find.widgetWithText(FilledButton, 'Send'), findsOne);
  });

  testWidgets('a copied web link pastes as text', (tester) async {
    final transfer = clipboard([
      const ClipboardFiles(
        TransferredFiles(uriList: 'https://example.org/page\n'),
      ),
    ]);
    await _openRoom(tester);

    await _paste(tester);

    expect(transfer.reads, 1);
    expect(textPastes, 1);
    expect(_composerText(tester), 'caption that came along');
    expect(find.widgetWithText(FilledButton, 'Send'), findsNothing);
  });

  testWidgets('a copied local file is previewed as an attachment', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('meteor_paste');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/notes.txt')
      ..writeAsStringSync('notes');
    final transfer = clipboard([
      ClipboardFiles(TransferredFiles(uriList: '${Uri.file(file.path)}\n')),
    ]);
    await _openRoom(tester);

    await _pressPaste(tester);
    // Inspecting the file is real I/O, which the fake clock never advances.
    while (find.text('notes.txt').evaluate().isEmpty && textPastes == 0) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(transfer.reads, 1);
    expect(textPastes, 0);
    expect(find.text('notes.txt'), findsOne);
    expect(find.widgetWithText(FilledButton, 'Send'), findsOne);
  });

  testWidgets('copied files the portal could not hand over are reported as '
      'an attachment problem instead of pasting text', (tester) async {
    final transfer = clipboard([
      const ClipboardFiles(
        TransferredFiles(portalFailure: PortalFailure.failed),
      ),
    ]);
    await _openRoom(tester);

    await _paste(tester);

    expect(transfer.reads, 1);
    expect(textPastes, 0);
    expect(
      find.text(
        'The files could not be received through the desktop portal. '
        'Try again or pick them instead.',
      ),
      findsOne,
    );
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('a picker that fails leaves a retry beside the composer, not a '
      'snack bar', (tester) async {
    var picks = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_fileSelectorChannel, (call) async {
          picks++;
          if (picks == 1) {
            throw PlatformException(code: 'portal');
          }
          return null;
        });
    await _openRoom(tester);

    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();
    await tester.tap(find.text('File'));
    await tester.pumpAndSettle();

    expect(find.text('The attachments could not be added'), findsOne);
    expect(find.byType(SnackBar), findsNothing);

    await tester.tap(find.widgetWithText(TextButton, 'Retry'));
    await tester.pumpAndSettle();

    expect(picks, 2);
    expect(find.text('The attachments could not be added'), findsNothing);

    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();
    await tester.tap(find.text('File'));
    await tester.pumpAndSettle();
    expect(picks, 3);
    expect(find.text('The attachments could not be added'), findsNothing);
  });
}
