import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/message_menu_actions.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_timeline.dart';
import '../../support/message_documents.dart';

const _roomId = '!history:localhost';

/// Answers what the chat room page asks for when it opens, and the edit
/// history with [history], or fails it while [failHistory] is set.
class _HistoryNative extends MeteorNative {
  _HistoryNative() : super.forTesting();

  final List<Map<String, Object?>> historyRequests = [];
  bool failHistory = false;
  Map<String, Object?> history = const {'versions': <Object>[]};

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    if (name == 'message_edit_history') {
      historyRequests.add(args);
      if (failHistory) {
        return const NativeCommandResult(
          ok: false,
          error: 'relations request failed: M_UNKNOWN',
          errorCode: 'network',
          json: null,
          bytes: null,
        );
      }
      return NativeCommandResult(
        ok: true,
        error: null,
        json: jsonEncode(history),
        bytes: null,
      );
    }
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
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
        _ => null,
      },
      bytes: null,
    );
  }
}

final _edited = ChatMessage(
  id: 'edited',
  eventId: r'$original',
  senderId: '@erin:localhost',
  senderName: 'Erin',
  body: 'Third take',
  timestamp: DateTime(2026, 1, 1, 10),
  isEdited: true,
  latestEditEventId: r'$edit2',
);

Map<String, Object?> _version(
  String eventId,
  String body, {
  required DateTime at,
  String? formattedBody,
  bool isUnableToDecrypt = false,
  bool isCurrent = false,
}) => {
  'eventId': eventId,
  'timestampMillis': at.millisecondsSinceEpoch,
  'body': body,
  'formattedBody': formattedBody,
  'isUnableToDecrypt': isUnableToDecrypt,
  'isCurrent': isCurrent,
};

final _threeVersions = {
  'versions': [
    _version(
      r'$edit2',
      'Third take',
      formattedBody: '<b>Third</b> take',
      at: DateTime(2026, 1, 1, 10, 20),
      isCurrent: true,
    ),
    _version(
      r'$edit1',
      '',
      isUnableToDecrypt: true,
      at: DateTime(2026, 1, 1, 10, 10),
    ),
    _version(r'$original', 'First take', at: DateTime(2026, 1, 1, 10)),
  ],
};

void main() {
  readHtmlWithoutDocuments();
  late Directory dataDir;
  late _HistoryNative native;

  setUp(() async {
    native = _HistoryNative()..history = _threeVersions;
    MeteorNative.instanceForTesting = native;
    dataDir = await Directory.systemTemp.createTemp('meteor_edit_history');
  });
  tearDown(() async {
    MeteorNative.instanceForTesting = null;
    await dataDir.delete(recursive: true);
  });

  Future<void> openRoom(
    WidgetTester tester, {
    required Size size,
    bool showMoreErrorMessages = false,
    ChatMessage? message,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    if (showMoreErrorMessages) {
      await tester.runAsync(() => settings.setShowMoreErrorMessages(true));
    }
    final timeline = FakeTimeline(messages: [message ?? _edited]);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Room',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                timeline,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder versionText(String text) => find.descendant(
    of: find.byType(ListView).last,
    matching: find.textContaining(text, findRichText: true),
  );

  test('only edited messages offer their edit history', () {
    MessageMenuActions actionsFor(ChatMessage message) =>
        MessageMenuActions.forMessage(
          message,
          canReplyInThread: false,
          canTranscribe: false,
          canReplyPrivately: false,
          canCopyImages: false,
        );

    expect(
      actionsFor(_edited).more,
      contains(MessageMenuAction.viewEditHistory),
    );
    final unedited = ChatMessage(
      id: 'plain',
      eventId: r'$plain',
      senderId: '@erin:localhost',
      senderName: 'Erin',
      body: 'hello',
      timestamp: DateTime(2026),
    );
    expect([
      ...actionsFor(unedited).primary,
      ...actionsFor(unedited).more,
    ], isNot(contains(MessageMenuAction.viewEditHistory)));
  });

  test('edited polls offer no edit history', () {
    final poll = ChatMessage(
      id: 'poll',
      eventId: r'$poll',
      senderId: '@erin:localhost',
      senderName: 'Erin',
      body: 'Lunch?',
      timestamp: DateTime(2026),
      isEdited: true,
      latestEditEventId: r'$pollEdit',
      content: const PollContent(
        ChatPoll(question: 'Lunch?', answers: [], totalVotes: 0),
      ),
    );
    final actions = MessageMenuActions.forMessage(
      poll,
      canReplyInThread: false,
      canTranscribe: false,
      canReplyPrivately: false,
      canCopyImages: false,
    );

    expect(poll.hasEditHistory, isFalse);
    expect([
      ...actions.primary,
      ...actions.more,
    ], isNot(contains(MessageMenuAction.viewEditHistory)));
  });

  testWidgets('the current label follows the version the bubble shows, not '
      'the newest one', (tester) async {
    native.history = {
      'versions': [
        _version(r'$edit2', 'Later clock', at: DateTime(2026, 1, 1, 10, 20)),
        _version(
          r'$edit1',
          'Shown take',
          at: DateTime(2026, 1, 1, 10, 10),
          isCurrent: true,
        ),
        _version(r'$original', 'First take', at: DateTime(2026, 1, 1, 10)),
      ],
    };
    await openRoom(tester, size: const Size(1200, 900));

    await tester.tap(find.byIcon(Icons.edit_rounded));
    await tester.pumpAndSettle();

    final currentBadge = tester.getTopLeft(find.text('Current'));
    final shown = tester.getTopLeft(versionText('Shown take'));
    final later = tester.getTopLeft(versionText('Later clock'));
    expect(find.text('Current'), findsOneWidget);
    expect(currentBadge.dy, greaterThan(later.dy));
    expect(currentBadge.dy, lessThan(shown.dy));
  });

  testWidgets('an edit still being sent is the current version', (
    tester,
  ) async {
    native.history = {
      'versions': [
        _version(r'$edit1', 'Sent take', at: DateTime(2026, 1, 1, 10, 10)),
        _version(r'$original', 'First take', at: DateTime(2026, 1, 1, 10)),
      ],
    };
    final pending = ChatMessage(
      id: 'edited',
      eventId: r'$original',
      senderId: '@erin:localhost',
      senderName: 'Erin',
      body: 'Unsent take',
      timestamp: DateTime(2026, 1, 1, 10),
      isEdited: true,
    );
    await openRoom(tester, size: const Size(1200, 900), message: pending);

    await tester.tap(find.byIcon(Icons.edit_rounded));
    await tester.pumpAndSettle();

    expect(
      native.historyRequests.single.containsKey('shownEditEventId'),
      isFalse,
    );
    final currentBadge = tester.getTopLeft(find.text('Current'));
    final unsent = tester.getTopLeft(versionText('Unsent take'));
    final sent = tester.getTopLeft(versionText('Sent take'));
    expect(find.text('Current'), findsOneWidget);
    expect(versionText('Sending'), findsOneWidget);
    expect(currentBadge.dy, lessThan(unsent.dy));
    expect(unsent.dy, lessThan(sent.dy));
  });

  testWidgets('tapping the edited marker lists every version newest first '
      'in a dialog', (tester) async {
    await openRoom(tester, size: const Size(1200, 900));

    await tester.tap(find.byIcon(Icons.edit_rounded));
    await tester.pumpAndSettle();

    expect(native.historyRequests, [
      {
        'roomId': _roomId,
        'eventId': r'$original',
        'shownEditEventId': r'$edit2',
      },
    ]);
    expect(find.byType(Dialog), findsOneWidget);
    expect(find.text('Edit history'), findsOneWidget);

    final newest = tester.getTopLeft(versionText('Third'));
    final undecryptable = tester.getTopLeft(
      versionText('Unable to decrypt message'),
    );
    final original = tester.getTopLeft(versionText('First take'));
    expect(newest.dy, lessThan(undecryptable.dy));
    expect(undecryptable.dy, lessThan(original.dy));
    expect(find.text('Current'), findsOneWidget);
    expect(find.text('Original'), findsOneWidget);

    final boldRun = tester
        .widgetList<RichText>(
          find.descendant(
            of: find.byType(ListView).last,
            matching: find.byType(RichText),
          ),
        )
        .map((text) => text.text)
        .whereType<TextSpan>()
        .expand((span) {
          final runs = <InlineSpan>[];
          span.visitChildren((child) {
            runs.add(child);
            return true;
          });
          return runs;
        })
        .whereType<TextSpan>()
        .where((span) => span.text == 'Third');
    expect(boldRun.single.style?.fontWeight, FontWeight.bold);

    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('the message menu opens the edit history as a sheet on '
      'narrow layouts', (tester) async {
    await openRoom(tester, size: const Size(600, 900));

    await tester.longPress(find.textContaining('Third take'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit history'));
    await tester.pumpAndSettle();

    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.byType(Dialog), findsNothing);
    expect(versionText('First take'), findsOneWidget);
  });

  testWidgets('a failed load stays in the view and can be retried', (
    tester,
  ) async {
    native.failHistory = true;
    await openRoom(tester, size: const Size(1200, 900));

    await tester.tap(find.byIcon(Icons.edit_rounded));
    await tester.pumpAndSettle();

    expect(
      find.textContaining('Could not load the edit history'),
      findsOneWidget,
    );
    expect(find.textContaining('M_UNKNOWN'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);

    native.failHistory = false;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(native.historyRequests, hasLength(2));
    expect(versionText('First take'), findsOneWidget);
  });

  testWidgets('the raw error only shows with more error messages on', (
    tester,
  ) async {
    native.failHistory = true;
    await openRoom(
      tester,
      size: const Size(1200, 900),
      showMoreErrorMessages: true,
    );

    await tester.tap(find.byIcon(Icons.edit_rounded));
    await tester.pumpAndSettle();

    expect(find.textContaining('M_UNKNOWN'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });
}
