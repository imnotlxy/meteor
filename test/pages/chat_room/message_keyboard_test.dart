import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!keys:localhost';

ChatMessage _message(
  int index,
  String body, {
  bool isMe = false,
  bool canEdit = false,
  bool isSystem = false,
}) => ChatMessage(
  id: 'id$index',
  eventId: '\$event$index',
  senderId: isMe ? '@me:localhost' : '@bob:localhost',
  senderName: isMe ? 'me' : 'bob',
  body: body,
  isMe: isMe,
  canEdit: canEdit,
  content: isSystem ? _joined : TextContent.text,
  timestamp: DateTime(2026, 10, 30, 12, index),
);

const _joined = RoomEventContent(
  RoomEvent(kind: RoomEventKind.memberJoined, senderName: 'bob'),
);

/// Own messages in the middle, the newest one by someone else.
List<ChatMessage> _conversation() => [
  _message(0, 'first'),
  _message(1, 'mine, editable', isMe: true, canEdit: true),
  _message(2, 'mine, too old to edit', isMe: true),
  _message(3, 'newest'),
];

const _members = {
  'members': [
    {
      'userId': '@carol:localhost',
      'displayName': 'Carol',
      'avatarUrl': null,
      'membership': 'joined',
      'role': 'user',
      'isCurrentUser': false,
      'powerLevel': 0,
      'canKick': false,
      'canBan': false,
      'canUnban': false,
      'canChangePowerLevel': false,
      'verification': 'unknown',
    },
  ],
  'canChangePowerLevels': false,
  'maxGrantablePowerLevel': 0,
  'defaultPowerLevel': 0,
  'canNotifyRoom': false,
};

/// Runs the real chat room under the app's shortcut bindings.
void main() {
  late List<String> announcements;
  late FakeNative native;

  setUp(() {
    MeteorNative.instanceForTesting = native = FakeNative(
      responses: {...chatRoomResponses, 'room_members': _members},
    );
    announcements = [];
  });
  tearDown(() {
    MeteorNative.instanceForTesting = null;
    ComposerDraftRegistry.instance.clear();
  });

  Future<FakeTimeline> pumpRoom(
    WidgetTester tester, {
    List<ChatMessage>? messages,
    Future<bool> Function(int limit)? onLoadPrevious,
    bool settle = true,
  }) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockDecodedMessageHandler<Object?>(
      SystemChannels.accessibility,
      (message) async {
        final map = message! as Map<Object?, Object?>;
        if (map['type'] == 'announce') {
          final data = map['data']! as Map<Object?, Object?>;
          announcements.add(data['message']! as String);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger
          .setMockDecodedMessageHandler<Object?>(
            SystemChannels.accessibility,
            null,
          ),
    );
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    final timeline = FakeTimeline(
      messages: messages ?? _conversation(),
      onLoadPrevious: onLoadPrevious,
    );
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          builder: (context, child) => AppShortcuts(child: child!),
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Room',
            focusComposerOnOpen: true,
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                timeline,
          ),
        ),
      ),
    );
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump();
      await tester.pump();
    }
    return timeline;
  }

  EditableTextState composer() => FocusManager.instance.primaryFocus!.context!
      .findAncestorStateOfType<EditableTextState>()!;

  Future<void> setComposerText(WidgetTester tester, String text) async {
    composer().widget.controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    await tester.pump();
  }

  LogicalKeyboardKey primaryModifier() =>
      defaultTargetPlatform == TargetPlatform.macOS
      ? LogicalKeyboardKey.metaLeft
      : LogicalKeyboardKey.controlLeft;

  Future<void> pressWith(
    WidgetTester tester,
    LogicalKeyboardKey modifier,
    LogicalKeyboardKey key,
  ) async {
    await tester.sendKeyDownEvent(modifier);
    await tester.sendKeyEvent(key);
    await tester.sendKeyUpEvent(modifier);
    await tester.pumpAndSettle();
  }

  Future<void> replyToOlder(WidgetTester tester) =>
      pressWith(tester, primaryModifier(), LogicalKeyboardKey.arrowUp);

  Future<void> replyToNewer(WidgetTester tester) =>
      pressWith(tester, primaryModifier(), LogicalKeyboardKey.arrowDown);

  Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyEvent(key);
    await tester.pumpAndSettle();
  }

  /// The body of the message the reply preview above the composer quotes.
  String? replyPreviewBody(WidgetTester tester) {
    final title = find.textContaining('Replying to ');
    if (title.evaluate().isEmpty) {
      return null;
    }
    final preview = find
        .ancestor(of: title, matching: find.byType(Column))
        .first;
    final texts = tester
        .widgetList<Text>(
          find.descendant(of: preview, matching: find.byType(Text)),
        )
        .toList();
    return texts[1].data;
  }

  /// The ids of the rows whose jump flash currently shows.
  List<String> flashingMessageIds(WidgetTester tester) {
    const prefix = 'jump-highlight-';
    return [
      for (final box in tester.widgetList<DecoratedBox>(
        find.byType(DecoratedBox),
      ))
        if (box.key case ValueKey<String>(:final value)
            when value.startsWith(prefix) &&
                (box.decoration as BoxDecoration).color!.a > 0)
          value.substring(prefix.length),
    ];
  }

  final l10n = lookupAppLocalizations(const Locale('en'));
  final desktop = TargetPlatformVariant.desktop();

  group('↑ in the composer', () {
    testWidgets('edits the last editable own message when empty', (
      tester,
    ) async {
      await pumpRoom(tester);

      await press(tester, LogicalKeyboardKey.arrowUp);

      expect(find.text(l10n.composeEditingMessage), findsOneWidget);
      expect(composer().widget.controller.text, 'mine, editable');
    }, variant: desktop);

    testWidgets('moves the caret instead when the composer has text', (
      tester,
    ) async {
      await pumpRoom(tester);
      await setComposerText(tester, 'draft');

      await press(tester, LogicalKeyboardKey.arrowUp);

      expect(find.text(l10n.composeEditingMessage), findsNothing);
      expect(composer().widget.controller.text, 'draft');
    }, variant: desktop);

    testWidgets('leaves a reply in progress alone', (tester) async {
      await pumpRoom(tester);
      await replyToOlder(tester);
      expect(find.text(l10n.composeReplyingTo('bob')), findsOneWidget);

      await press(tester, LogicalKeyboardKey.arrowUp);

      expect(find.text(l10n.composeEditingMessage), findsNothing);
      expect(find.text(l10n.composeReplyingTo('bob')), findsOneWidget);
    }, variant: desktop);

    testWidgets('leaves an edit in progress alone', (tester) async {
      await pumpRoom(tester);
      await press(tester, LogicalKeyboardKey.arrowUp);
      await setComposerText(tester, '');

      await press(tester, LogicalKeyboardKey.arrowUp);

      expect(find.text(l10n.composeEditingMessage), findsOneWidget);
      expect(composer().widget.controller.text, isEmpty);
    }, variant: desktop);

    testWidgets('does nothing without an editable own message', (tester) async {
      await pumpRoom(
        tester,
        messages: [
          _message(0, 'theirs'),
          _message(1, 'mine, too old to edit', isMe: true),
        ],
      );

      await press(tester, LogicalKeyboardKey.arrowUp);

      expect(find.text(l10n.composeEditingMessage), findsNothing);
    }, variant: desktop);

    testWidgets('moves through mention suggestions instead', (tester) async {
      await pumpRoom(tester);
      await setComposerText(tester, '@');
      await tester.pumpAndSettle();
      expect(find.text('Carol'), findsOneWidget);

      await press(tester, LogicalKeyboardKey.arrowUp);

      expect(find.text(l10n.composeEditingMessage), findsNothing);
      expect(find.text('Carol'), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  });

  group('Ctrl+↑/↓', () {
    testWidgets('replies to the newest message, moves the reply up and '
        'down, and drops it below the newest', (tester) async {
      await pumpRoom(tester);
      await setComposerText(tester, 'half written');
      final composerFocus = FocusManager.instance.primaryFocus;

      await replyToOlder(tester);
      expect(replyPreviewBody(tester), 'newest');
      await replyToOlder(tester);
      expect(replyPreviewBody(tester), 'mine, too old to edit');
      await replyToNewer(tester);
      expect(replyPreviewBody(tester), 'newest');
      expect(FocusManager.instance.primaryFocus, composerFocus);

      await replyToNewer(tester);
      expect(replyPreviewBody(tester), isNull);
      expect(composer().widget.controller.text, 'half written');
      expect(FocusManager.instance.primaryFocus, composerFocus);
    }, variant: desktop);

    testWidgets('skips system events', (tester) async {
      await pumpRoom(
        tester,
        messages: [
          _message(0, 'first'),
          _message(1, 'joined', isSystem: true),
          _message(2, 'newest'),
        ],
      );

      await replyToOlder(tester);
      await replyToOlder(tester);

      expect(replyPreviewBody(tester), 'first');
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('flashes the row of each new reply target, which then fades '
        'without leaving an outline', (tester) async {
      await pumpRoom(tester);
      final borderedBoxesInRow = find.descendant(
        of: find.byKey(const ValueKey('selectable-id2')),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is DecoratedBox &&
              widget.decoration is BoxDecoration &&
              (widget.decoration as BoxDecoration).border != null,
        ),
      );
      final borderedBoxesBefore = borderedBoxesInRow.evaluate().length;
      Future<void> pressAndGlance(LogicalKeyboardKey key) async {
        await tester.sendKeyDownEvent(primaryModifier());
        await tester.sendKeyEvent(key);
        await tester.sendKeyUpEvent(primaryModifier());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
      }

      await pressAndGlance(LogicalKeyboardKey.arrowUp);
      expect(flashingMessageIds(tester), ['id3']);
      await pressAndGlance(LogicalKeyboardKey.arrowUp);
      expect(flashingMessageIds(tester), ['id2']);

      await tester.pumpAndSettle();
      expect(flashingMessageIds(tester), isEmpty);
      expect(replyPreviewBody(tester), 'mine, too old to edit');
      expect(borderedBoxesInRow, findsNWidgets(borderedBoxesBefore));
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('Enter sends the composer text as a reply', (tester) async {
      await pumpRoom(tester);
      await setComposerText(tester, 'answer');
      await replyToOlder(tester);
      await replyToOlder(tester);

      await press(tester, LogicalKeyboardKey.enter);

      expect(native.argsOf('send_message'), hasLength(1));
      expect(native.argsOf('send_message').single['body'], 'answer');
      expect(
        native.argsOf('send_message').single['replyToEventId'],
        r'$event2',
      );
      expect(replyPreviewBody(tester), isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('Esc cancels the reply and keeps the composer', (tester) async {
      await pumpRoom(tester);
      await setComposerText(tester, 'half written');
      final composerFocus = FocusManager.instance.primaryFocus;
      await replyToOlder(tester);

      await press(tester, LogicalKeyboardKey.escape);

      expect(replyPreviewBody(tester), isNull);
      expect(composer().widget.controller.text, 'half written');
      expect(FocusManager.instance.primaryFocus, composerFocus);
    }, variant: desktop);

    testWidgets('typing keeps the reply', (tester) async {
      await pumpRoom(tester);
      await replyToOlder(tester);

      await setComposerText(tester, 'x');

      expect(replyPreviewBody(tester), 'newest');
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('does nothing while editing a message', (tester) async {
      await pumpRoom(tester);
      await press(tester, LogicalKeyboardKey.arrowUp);
      expect(find.text(l10n.composeEditingMessage), findsOneWidget);

      await replyToOlder(tester);

      expect(find.text(l10n.composeEditingMessage), findsOneWidget);
      expect(replyPreviewBody(tester), isNull);
      expect(composer().widget.controller.text, 'mine, editable');
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('announces the new reply target', (tester) async {
      await pumpRoom(tester);

      await replyToOlder(tester);

      expect(announcements, [
        l10n.chatRoomReplyTargetAnnouncement('bob', 'newest'),
      ]);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('brings focus back to the composer from elsewhere', (
      tester,
    ) async {
      await pumpRoom(tester);
      final composerFocus = FocusManager.instance.primaryFocus;
      Focus.of(tester.element(find.byIcon(Icons.search))).requestFocus();
      await tester.pump();
      expect(FocusManager.instance.primaryFocus, isNot(composerFocus));

      await replyToOlder(tester);

      expect(replyPreviewBody(tester), 'newest');
      expect(FocusManager.instance.primaryFocus, composerFocus);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('loads older messages past the oldest and goes on there', (
      tester,
    ) async {
      final loaded = Completer<bool>();
      final timeline = await pumpRoom(
        tester,
        messages: [_message(5, 'oldest loaded'), _message(6, 'newest')],
        onLoadPrevious: (limit) => loaded.future,
        settle: false,
      );
      // The history loading indicator spins until the load completes.
      Future<void> replyToOlderWhileLoading() async {
        await tester.sendKeyDownEvent(primaryModifier());
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.sendKeyUpEvent(primaryModifier());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
      }

      await replyToOlderWhileLoading();
      await replyToOlderWhileLoading();
      expect(replyPreviewBody(tester), 'oldest loaded');

      await replyToOlderWhileLoading();
      expect(replyPreviewBody(tester), 'oldest loaded');
      expect(timeline.loadPreviousCalls, greaterThan(0));

      timeline.replaceMessages([
        _message(4, 'older'),
        _message(5, 'oldest loaded'),
        _message(6, 'newest'),
      ]);
      loaded.complete(true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      // The preview fades over to the message.
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pump();

      expect(replyPreviewBody(tester), 'older');
      expect(flashingMessageIds(tester), ['id4']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('goes on past the oldest after retrying a failed load', (
      tester,
    ) async {
      final retried = Completer<bool>();
      var loads = 0;
      final timeline = await pumpRoom(
        tester,
        messages: [_message(5, 'oldest loaded'), _message(6, 'newest')],
        onLoadPrevious: (limit) =>
            ++loads <= 2 ? Future.error(StateError('offline')) : retried.future,
        settle: false,
      );
      Future<void> replyToOlderWhileLoading() async {
        await tester.sendKeyDownEvent(primaryModifier());
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.sendKeyUpEvent(primaryModifier());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
      }

      await replyToOlderWhileLoading();
      await replyToOlderWhileLoading();
      await replyToOlderWhileLoading();
      expect(replyPreviewBody(tester), 'oldest loaded');

      await replyToOlderWhileLoading();
      expect(loads, 3);
      timeline.replaceMessages([
        _message(4, 'older'),
        _message(5, 'oldest loaded'),
        _message(6, 'newest'),
      ]);
      retried.complete(true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      // The preview fades over to the message.
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pump();

      expect(replyPreviewBody(tester), 'older');
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  });

  testWidgets('Tab reaches the rows of the room in selection mode, and Space '
      'adds to the selection', (tester) async {
    await pumpRoom(tester);
    await tester.longPress(find.textContaining('newest', findRichText: true));
    await tester.pumpAndSettle();
    await tester.tap(find.text('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select'));
    await tester.pumpAndSettle();
    expect(find.text('1 selected'), findsOne);

    final page = tester.getRect(find.byType(ChatRoomPage));
    bool isOnARow() {
      final focused = FocusManager.instance.primaryFocus!.rect;
      return focused.top > kToolbarHeight && focused.width > page.width / 2;
    }

    for (var i = 0; i < 12 && !isOnARow(); i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();

    expect(find.text('2 selected'), findsOne);
  });
}
