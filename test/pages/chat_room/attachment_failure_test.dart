import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/focused_timeline.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/native_timeline.dart';

const _roomId = '!attachments:localhost';
const _transferChannel = MethodChannel('cc.lxy.meteor/attachment_transfer');
const _fileSelectorChannel = MethodChannel('plugins.flutter.io/file_selector');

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
      'pinned_messages' => jsonEncode({
        'roomId': _roomId,
        'canPin': false,
        'isLoading': false,
        'messages': <Object>[],
      }),
      'typing_users' => jsonEncode({'roomId': _roomId, 'users': <Object>[]}),
      _ => null,
    };
    return NativeCommandResult(ok: true, error: null, json: json, bytes: null);
  }
}

class _FakeTimeline implements ChatTimelineSource {
  @override
  String? get focusedEventId => null;

  @override
  Stream<int> get changes => const Stream.empty();

  @override
  Stream<TimelineLifecycle> get lifecycle => const Stream.empty();

  @override
  Future<bool> fetchReplyDetails(String replyEventId) async => true;

  @override
  Future<FocusedTimelineOpening> open() async => const FocusedTimelineOpening();

  @override
  Future<bool> loadPrevious(int limit) async => true;

  @override
  Future<bool> loadNext(int limit) async => true;

  @override
  List<ChatMessage>? readMessages() => [
    ChatMessage(
      id: 'id0',
      eventId: r'$event0',
      senderId: '@bob:localhost',
      senderName: 'bob',
      body: 'hello',
      timestamp: DateTime(2026, 10, 30),
    ),
  ];

  @override
  void dispose() {}
}

Future<void> _openRoom(WidgetTester tester) async {
  MeteorNative.instanceForTesting = _FakeNative();
  tester.view.physicalSize = const Size(600, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final settings = AppSettingsController(dataDir: Directory.systemTemp.path);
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
              _FakeTimeline(),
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
  await tester.tap(_composer);
  await tester.pump();
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pumpAndSettle();
}

void main() {
  late List<Object?> clipboardAnswers;
  late int clipboardReads;
  late int textPastes;

  setUp(() {
    clipboardReads = 0;
    textPastes = 0;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_transferChannel, (call) async {
      if (call.method != 'read') {
        return null;
      }
      return clipboardAnswers[clipboardReads++];
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        textPastes++;
        return {'text': 'caption that came along'};
      }
      return null;
    });
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger
      ..setMockMethodCallHandler(_transferChannel, null)
      ..setMockMethodCallHandler(SystemChannels.platform, null)
      ..setMockMethodCallHandler(_fileSelectorChannel, null);
    MeteorNative.instanceForTesting = null;
    ComposerDraftRegistry.instance.clear();
  });

  testWidgets('a copied image that cannot be read is reported beside the '
      'composer instead of pasting its text', (tester) async {
    clipboardAnswers = [
      {'kind': 'imageError', 'error': 'undecodable'},
      {
        'kind': 'image',
        'mimeType': 'image/png',
        'bytes': Uint8List.fromList([1, 2, 3]),
      },
    ];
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

    expect(clipboardReads, 2);
    expect(
      find.text('The copied image is damaged or in an unsupported format'),
      findsNothing,
    );
    expect(find.widgetWithText(FilledButton, 'Send'), findsOne);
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
