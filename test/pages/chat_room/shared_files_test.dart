import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/shared_content.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/incoming_shares.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!shared:localhost';
const _channel = MethodChannel('test/shared_files');
const _recorderChannel = MethodChannel('com.llfbandit.record/messages');

/// Files shared from another app reach the chat page of the room picked for
/// them, which previews them like picked ones and lets the runner delete its
/// copies afterwards.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory files;
  late FakeNative native;
  late List<String> finished;
  late IncomingShares shares;

  setUp(() {
    files = Directory.systemTemp.createTempSync('meteor_shared_files');
    finished = [];
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method == 'finish') finished.add(call.arguments as String);
      return null;
    });
    messenger.setMockMethodCallHandler(_recorderChannel, (call) async => null);
    native = FakeNative(responses: chatRoomResponses);
    MeteorNative.instanceForTesting = native;
    shares = IncomingShares(channel: _channel);
  });

  tearDown(() {
    messenger
      ..setMockMethodCallHandler(_channel, null)
      ..setMockMethodCallHandler(_recorderChannel, null);
    MeteorNative.instanceForTesting = null;
    ComposerDraftRegistry.instance.clear();
    files.deleteSync(recursive: true);
  });

  SharedContent share(
    List<String> names, {
    String? text,
    String id = 'share',
  }) => SharedContent(
    id: id,
    text: text,
    files: [
      for (final name in names)
        SharedFile(
          path: (File('${files.path}/$name')..writeAsStringSync('notes')).path,
          name: name,
          mimeType: 'text/plain',
          size: 5,
        ),
    ],
  );

  Future<void> openRoom(WidgetTester tester) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Room',
            shares: shares,
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                FakeTimeline(
                  messages: [
                    ChatMessage(
                      id: 'id0',
                      eventId: r'$event0',
                      senderId: '@bob:localhost',
                      senderName: 'bob',
                      body: 'hello',
                      timestamp: DateTime(2026, 11, 9),
                    ),
                    ChatMessage(
                      id: 'id1',
                      eventId: r'$event1',
                      senderId: '@me:localhost',
                      senderName: 'me',
                      body: 'my words',
                      timestamp: DateTime(2026, 11, 9, 1),
                      isMe: true,
                      canEdit: true,
                    ),
                  ],
                ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> pumpUntil(WidgetTester tester, bool Function() condition) async {
    for (var i = 0; i < 100 && !condition(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  Future<void> deliver(WidgetTester tester, SharedContent content) async {
    shares.receive(content);
    await tester.runAsync(
      () => shares.deliver(content, accountId: null, roomId: _roomId),
    );
    await pumpUntil(
      tester,
      () => find.byType(TextButton).evaluate().isNotEmpty,
    );
  }

  testWidgets('a shared file is previewed, sent as a copy, then finished', (
    tester,
  ) async {
    await openRoom(tester);

    await deliver(tester, share(['notes.txt']));
    await pumpUntil(
      tester,
      () => find.text('Send attachment').evaluate().isNotEmpty,
    );
    expect(find.text('Send attachment'), findsOne);
    expect(finished, isEmpty);

    await tester.tap(find.text('Send'));
    await pumpUntil(tester, () => finished.isNotEmpty);

    final sent = native.argsOf('send_file').single;
    expect(sent['fileName'], 'notes.txt');
    expect(sent['isTemporary'], isTrue);
    expect(finished, ['share']);
    expect(shares.delivered.value, isNull);
  });

  testWidgets('shared files go through one preview together', (tester) async {
    await openRoom(tester);

    await deliver(tester, share(['a.txt', 'b.txt']));
    await pumpUntil(
      tester,
      () => find.text('Send 2 attachments').evaluate().isNotEmpty,
    );
    expect(find.text('Send 2 attachments'), findsOne);

    await tester.tap(find.text('Send'));
    await pumpUntil(tester, () => finished.isNotEmpty);

    expect(native.argsOf('send_file').map((args) => args['fileName']), [
      'a.txt',
      'b.txt',
    ]);
    expect(finished, ['share']);
  });

  testWidgets('cancelling the preview sends nothing and finishes the share', (
    tester,
  ) async {
    await openRoom(tester);

    await deliver(tester, share(['notes.txt']));
    await pumpUntil(
      tester,
      () => find.text('Send attachment').evaluate().isNotEmpty,
    );

    await tester.tap(find.text('Cancel'));
    await pumpUntil(tester, () => finished.isNotEmpty);

    expect(find.text('Send attachment'), findsNothing);
    expect(native.argsOf('send_file'), isEmpty);
    expect(finished, ['share']);
  });

  testWidgets('shared files set an edit aside, which can be continued after', (
    tester,
  ) async {
    await openRoom(tester);
    await tester.longPress(find.textContaining('my words').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'my better words');
    await tester.pump();

    await deliver(tester, share(['notes.txt']));
    await pumpUntil(
      tester,
      () => find.text('Send attachment').evaluate().isNotEmpty,
    );
    expect(find.text('Send attachment'), findsOne);

    await tester.tap(find.text('Send'));
    await pumpUntil(tester, () => finished.isNotEmpty);
    expect(native.argsOf('send_file').single['fileName'], 'notes.txt');
    expect(finished, ['share']);

    expect(find.textContaining('An edit is not saved yet'), findsOne);
    await tester.tap(find.textContaining('An edit is not saved yet'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'my better words',
    );
  });

  testWidgets('files shared during a preview follow it', (tester) async {
    await openRoom(tester);
    await deliver(tester, share(['a.txt'], id: 'first'));
    await pumpUntil(
      tester,
      () => find.text('Send attachment').evaluate().isNotEmpty,
    );

    final second = share(['b.txt', 'c.txt'], id: 'second');
    await tester.runAsync(
      () => shares.deliver(second, accountId: null, roomId: _roomId),
    );
    await tester.pumpAndSettle();
    expect(find.text('Send 2 attachments'), findsNothing);
    expect(shares.delivered.value?.content, same(second));

    await tester.tap(find.text('Cancel'));
    await pumpUntil(
      tester,
      () => find.text('Send 2 attachments').evaluate().isNotEmpty,
    );

    expect(find.text('Send 2 attachments'), findsOne);
    expect(finished, ['first']);
  });

  testWidgets('shared text waits in the composer to be edited', (tester) async {
    await openRoom(tester);

    await tester.runAsync(
      () => shares.deliver(
        const SharedContent(id: 'link', text: 'https://a.example'),
        accountId: null,
        roomId: _roomId,
      ),
    );
    await pumpUntil(
      tester,
      () => find.text('https://a.example').evaluate().isNotEmpty,
    );

    expect(find.text('https://a.example'), findsOne);
    expect(native.commandNames, isNot(contains('send_message')));
    expect(finished, ['link']);
  });
}
