import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/focused_timeline.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/native_timeline.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!room:localhost';

/// Answers the hub commands the page sends on opening, and those behind
/// unread mentions and jumping to a date as configured.
class _FakeNative extends FakeNative {
  _FakeNative() : super(responses: chatRoomResponses) {
    responses['room_unread_mentions'] = (_) => unreadMentions;
    responses['jump_to_date_supported'] = (_) => jumpToDateSupported;
    responses['room_event_at'] = (_) => eventAtDateError == null
        ? NativeCommandResult(
            ok: true,
            error: null,
            json: jsonEncode(eventAtDate),
            bytes: null,
          )
        : NativeCommandResult(
            ok: false,
            error: 'failed',
            errorCode: eventAtDateError,
            json: null,
            bytes: null,
          );
  }

  List<String> unreadMentions = const [];
  bool jumpToDateSupported = true;

  /// What `room_event_at` finds, or the error code it fails with.
  String? eventAtDate;
  String? eventAtDateError;

  int count(String name) => argsOf(name).length;
}

Map<String, Object?> _summary({required int unreadMentionsCount}) => {
  'id': _roomId,
  'name': 'Room',
  'isInvited': false,
  'isEncrypted': false,
  'isEncryptionKnown': true,
  'isPinned': false,
  'isLowPriority': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 3,
  'joinedMembersCount': 3,
  'unreadCount': 0,
  'unreadMentionsCount': unreadMentionsCount,
  'isMarkedUnread': false,
  'isOutdatedVersion': false,
  'showsMediaPreviews': true,
  'canSendMessages': true,
  'aliases': <String>[],
  'folders': <String>[],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
};

/// A search result for the live message with [index]; without an event ID
/// when [withEventId] is off, as a local echo has none.
Map<String, Object?> _searchHit(int index, {bool withEventId = true}) => {
  'id': 'id$index',
  if (withEventId) 'eventId': '\$event$index',
  'content': {'kind': 'text'},
  'senderId': '@bob:localhost',
  'senderName': 'bob',
  'body': 'needle $index',
  'timestampMillis': 0,
  'isMe': false,
  'isHighlighted': false,
  'canDelete': false,
  'canEdit': false,
  'canForward': false,
  'isPinned': false,
  'canPin': false,
  'canReact': false,
  'isEdited': false,
  'reactions': <Object>[],
  'readReceipts': <Object>[],
};

/// One message a minute on 29 October 2026 from noon on.
ChatMessage _message(int index) => ChatMessage(
  id: 'id$index',
  eventId: '\$event$index',
  senderId: '@bob:localhost',
  senderName: 'bob',
  body: 'message $index',
  timestamp: DateTime(2026, 10, 29, 12).add(Duration(minutes: index)),
);

/// A message of the user's that can be edited, sent at the time of number
/// [index].
ChatMessage _ownMessage(int index, {required String body}) => ChatMessage(
  id: 'id$index',
  eventId: '\$event$index',
  senderId: '@me:localhost',
  senderName: 'me',
  body: body,
  timestamp: DateTime(2026, 10, 29, 12).add(Duration(minutes: index)),
  isMe: true,
  canEdit: true,
);

/// History far older than the live timeline, from 1 January 2025 on;
/// `$ancient` is number 20.
ChatMessage _ancient(int index) => ChatMessage(
  id: 'ancient$index',
  eventId: index == 20 ? r'$ancient' : '\$ancient$index',
  senderId: '@bob:localhost',
  senderName: 'bob',
  body: 'ancient #$index.',
  timestamp: DateTime(2025, 1, 1 + index ~/ 10, 12, index % 10),
);

void main() {
  late _FakeNative native;
  late FakeTimeline live;
  late List<FakeTimeline> focused;

  /// How focused timelines open; right away unless set.
  Future<FocusedTimelineOpening> Function()? openFocused;
  final l10n = lookupAppLocalizations(const Locale('en'));

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
    live = FakeTimeline(messages: [for (var i = 0; i < 90; i++) _message(i)]);
    focused = [];
    openFocused = null;
  });

  tearDown(() {
    MeteorNative.instanceForTesting = null;
    clearChatRoomCaches();
  });

  ChatTimelineSource timelineFactory(
    String roomId, {
    String? threadRootEventId,
    String? focusedEventId,
  }) {
    if (focusedEventId == null) {
      return live;
    }
    final timeline = FakeTimeline(
      messages: [for (var i = 0; i <= 40; i++) _ancient(i)],
      focusedEventId: focusedEventId,
      onOpen: openFocused,
    );
    focused.add(timeline);
    return timeline;
  }

  Future<void> pumpPage(
    WidgetTester tester, {
    int unreadMentionsCount = 0,
    bool settle = true,
  }) async {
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
          locale: const Locale('en'),
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Room',
            unreadMentionsCount: unreadMentionsCount,
            timelineFactory: timelineFactory,
          ),
        ),
      ),
    );
    if (settle) {
      await tester.pumpAndSettle();
    }
  }

  double scrollOffset(WidgetTester tester) => tester
      .state<ScrollableState>(find.byType(Scrollable).first)
      .position
      .pixels;

  ScrollPosition scrollPosition(WidgetTester tester) =>
      tester.state<ScrollableState>(find.byType(Scrollable).first).position;

  double rowHeight(WidgetTester tester, String messageId) =>
      tester.getSize(find.byKey(ValueKey('jump-highlight-$messageId'))).height;

  /// What lies between the newest row and the bottom of the list.
  double gapBelowNewest(WidgetTester tester) {
    final newest = live.messages.last.id;
    return tester.getRect(find.byType(Scrollable).first).bottom -
        tester.getRect(find.byKey(ValueKey('jump-highlight-$newest'))).bottom;
  }

  /// Whether the row of the message with [messageId] shows in the list.
  bool isOnScreen(WidgetTester tester, String messageId) {
    final row = find.byKey(ValueKey('jump-highlight-$messageId'));
    if (row.evaluate().isEmpty) {
      return false;
    }
    final listRect = tester.getRect(find.byType(Scrollable).first);
    final rect = tester.getRect(row);
    return rect.bottom > listRect.top && rect.top < listRect.bottom;
  }

  Future<double> scrollIntoHistory(WidgetTester tester) async {
    // Past a viewport, where the button shows without any jump.
    for (var i = 0; i < 3; i++) {
      await tester.drag(find.byType(Scrollable).first, const Offset(0, 500));
      await tester.pumpAndSettle();
    }
    return scrollOffset(tester);
  }

  Finder mentionsButton() => find.byTooltip(l10n.chatRoomNextUnreadMention);

  group('unread mentions', () {
    testWidgets('no button without unread mentions', (tester) async {
      await pumpPage(tester);

      expect(native.count('room_unread_mentions'), 0);
      expect(mentionsButton().hitTestable(), findsNothing);
    });

    testWidgets('the button counts them and jumps to the oldest first', (
      tester,
    ) async {
      native.unreadMentions = [r'$event3', r'$ancient'];
      await pumpPage(tester, unreadMentionsCount: 2);

      expect(mentionsButton().hitTestable(), findsOneWidget);
      expect(find.text('2'), findsOneWidget);
      expect(
        find.bySemanticsLabel(l10n.chatRoomUnreadMentionCount(2)),
        findsOneWidget,
      );

      await tester.tap(mentionsButton());
      await tester.pumpAndSettle();

      expect(isOnScreen(tester, 'id3'), isTrue);
      expect(focused, isEmpty);
      expect(find.text('1'), findsOneWidget);

      await tester.tap(mentionsButton());
      await tester.pumpAndSettle();

      expect(focused.single.focusedEventId, r'$ancient');
      expect(isOnScreen(tester, 'ancient20'), isTrue);
      expect(mentionsButton().hitTestable(), findsNothing);
      // Going through mentions leaves nothing to go back to: the button
      // leads to the latest messages.
      expect(find.byTooltip(l10n.chatRoomJumpToLatest), findsOneWidget);
    });

    testWidgets('a changed mention count lists them again', (tester) async {
      native.unreadMentions = [r'$event3', r'$event5'];
      await pumpPage(tester, unreadMentionsCount: 2);
      expect(find.text('2'), findsOneWidget);

      native.unreadMentions = [r'$event5'];
      native.emitRoom(_summary(unreadMentionsCount: 1));
      await tester.pumpAndSettle();

      expect(native.count('room_unread_mentions'), 2);
      expect(find.text('1'), findsOneWidget);

      await tester.tap(mentionsButton());
      await tester.pumpAndSettle();
      expect(isOnScreen(tester, 'id5'), isTrue);

      native.emitRoom(_summary(unreadMentionsCount: 0));
      await tester.pumpAndSettle();
      // No count, nothing to list.
      expect(native.count('room_unread_mentions'), 2);
      expect(mentionsButton().hitTestable(), findsNothing);
    });

    testWidgets('a receipt passing one mention as another arrives lists '
        'them again', (tester) async {
      native.unreadMentions = [r'$event3'];
      await pumpPage(tester, unreadMentionsCount: 1);

      native.unreadMentions = [r'$event40'];
      native.emitRoom(_summary(unreadMentionsCount: 1));
      await tester.pumpAndSettle();

      expect(find.text('1'), findsOneWidget);
      await tester.tap(mentionsButton());
      await tester.pumpAndSettle();
      expect(isOnScreen(tester, 'id40'), isTrue);
      expect(isOnScreen(tester, 'id3'), isFalse);
    });

    testWidgets("a change of the room's messages lists them again", (
      tester,
    ) async {
      native.unreadMentions = [r'$event3'];
      await pumpPage(tester, unreadMentionsCount: 1);

      // E.g. decryption turned another message into the mention.
      native.unreadMentions = [r'$event40'];
      live.notifyChanged();
      await tester.pumpAndSettle();

      await tester.tap(mentionsButton());
      await tester.pumpAndSettle();
      expect(isOnScreen(tester, 'id40'), isTrue);
      expect(isOnScreen(tester, 'id3'), isFalse);
    });

    testWidgets('changes during a request list them once more after it', (
      tester,
    ) async {
      native.unreadMentions = [r'$event3'];
      final gate = native.gates['room_unread_mentions'] = Completer<void>();
      await pumpPage(tester, unreadMentionsCount: 1);
      live.notifyChanged();
      live.notifyChanged();
      await tester.pump();
      expect(native.count('room_unread_mentions'), 1);

      native.gates.remove('room_unread_mentions');
      native.unreadMentions = [r'$event40'];
      gate.complete();
      await tester.pumpAndSettle();

      expect(native.count('room_unread_mentions'), 2);
      await tester.tap(mentionsButton());
      await tester.pumpAndSettle();
      expect(isOnScreen(tester, 'id40'), isTrue);
    });

    testWidgets('a mention that failed to load stays next', (tester) async {
      native.unreadMentions = [r'$ancient'];
      var attempts = 0;
      openFocused = () async {
        if (attempts++ == 0) {
          throw const HubException('offline');
        }
        return const FocusedTimelineOpening();
      };
      await pumpPage(tester, unreadMentionsCount: 1);

      await tester.tap(mentionsButton());
      await tester.pumpAndSettle();
      expect(focused.single.isDisposed, isTrue);
      expect(find.text('1'), findsOneWidget);
      expect(mentionsButton().hitTestable(), findsOneWidget);

      ScaffoldMessenger.of(tester.element(find.byType(ChatRoomPage)))
          .removeCurrentSnackBar();
      await tester.pumpAndSettle();
      await tester.tap(mentionsButton());
      await tester.pumpAndSettle();
      expect(focused.last.isDisposed, isFalse);
      expect(isOnScreen(tester, 'ancient20'), isTrue);
      expect(mentionsButton().hitTestable(), findsNothing);
    });
  });

  group('returning after a jump', () {
    /// Follows a link to the event, as a reply quote does.
    Future<void> jumpTo(WidgetTester tester, String eventId) async {
      final page = tester.state(find.byType(ChatRoomPage));
      (page as ChatRoomLinkTarget).showEvent(eventId);
      await tester.pumpAndSettle();
    }

    testWidgets('the button leads back to where a jump left off', (
      tester,
    ) async {
      await pumpPage(tester);
      final offsetBefore = await scrollIntoHistory(tester);
      expect(offsetBefore, greaterThan(0));

      await jumpTo(tester, r'$event2');
      expect(isOnScreen(tester, 'id2'), isTrue);

      await tester.tap(find.byTooltip(l10n.chatRoomJumpBack));
      await tester.pumpAndSettle();

      expect(scrollOffset(tester), moreOrLessEquals(offsetBefore, epsilon: 1));
      expect(find.byTooltip(l10n.chatRoomJumpBack), findsNothing);

      await tester.tap(find.byTooltip(l10n.chatRoomScrollToBottom));
      await tester.pumpAndSettle();
      expect(scrollOffset(tester), 0);
    });

    Finder backButton() => find.byIcon(Icons.undo).hitTestable();
    Finder toNewestButton() => find.byIcon(Icons.arrow_downward).hitTestable();

    testWidgets('only somewhere to go back adds a button to the one to the '
        'newest messages', (tester) async {
      await pumpPage(tester);
      await scrollIntoHistory(tester);
      expect(toNewestButton(), findsOneWidget);
      expect(backButton(), findsNothing);

      await jumpTo(tester, r'$event2');
      expect(toNewestButton(), findsOneWidget);
      expect(backButton(), findsOneWidget);
      expect(
        tester.getCenter(backButton()).dy,
        lessThan(tester.getCenter(toNewestButton()).dy),
      );
    });

    testWidgets('each button says where it leads, and a gone one nothing', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      SemanticsFinder announced(String tooltip) => find.semantics.byPredicate(
        (node) => node.getSemanticsData().tooltip == tooltip,
      );
      await pumpPage(tester);
      expect(announced(l10n.chatRoomScrollToBottom), findsNothing);

      await scrollIntoHistory(tester);
      expect(announced(l10n.chatRoomScrollToBottom), findsOne);
      expect(announced(l10n.chatRoomJumpBack), findsNothing);

      await jumpTo(tester, r'$event2');
      expect(announced(l10n.chatRoomJumpBack), findsOne);
      expect(announced(l10n.chatRoomScrollToBottom), findsOne);

      await tester.tap(backButton());
      await tester.pumpAndSettle();
      expect(announced(l10n.chatRoomJumpBack), findsNothing);
      semantics.dispose();
    });

    testWidgets(
      'a button still fading out is already gone for screen readers',
      (tester) async {
        final semantics = tester.ensureSemantics();
        await pumpPage(tester);
        await scrollIntoHistory(tester);
        expect(find.byTooltip(l10n.chatRoomScrollToBottom), findsOneWidget);

        await tester.drag(
          find.byType(Scrollable).first,
          const Offset(0, -20000),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 16));

        final stillFading = find.ancestor(
          of: find.byTooltip(l10n.chatRoomScrollToBottom),
          matching: find.byType(FadeTransition),
        );
        expect(
          tester.widget<FadeTransition>(stillFading.first).opacity.value,
          greaterThan(0),
        );
        expect(
          find.semantics.byPredicate(
            (node) =>
                node.getSemanticsData().tooltip == l10n.chatRoomScrollToBottom,
          ),
          findsNothing,
        );
        await tester.pumpAndSettle();
        semantics.dispose();
      },
    );

    testWidgets('the button to the newest messages goes there past every '
        'place to go back to, and forgets them', (tester) async {
      await pumpPage(tester);
      final restingGap = gapBelowNewest(tester);
      await scrollIntoHistory(tester);
      await jumpTo(tester, r'$event30');
      await jumpTo(tester, r'$event2');

      await tester.tap(toNewestButton());
      await tester.pumpAndSettle();

      expect(scrollOffset(tester), 0);
      expect(gapBelowNewest(tester), moreOrLessEquals(restingGap, epsilon: 1));
      expect(toNewestButton(), findsNothing);
      expect(backButton(), findsNothing);
    });

    testWidgets('the button to the newest messages leaves a focused timeline '
        'past every place to go back to', (tester) async {
      await pumpPage(tester);
      await scrollIntoHistory(tester);
      await jumpTo(tester, r'$ancient');
      expect(focused.single.isDisposed, isFalse);
      expect(backButton(), findsOneWidget);

      await tester.tap(find.byTooltip(l10n.chatRoomJumpToLatest));
      await tester.pumpAndSettle();

      expect(focused.single.isDisposed, isTrue);
      expect(scrollOffset(tester), 0);
      expect(toNewestButton(), findsNothing);
      expect(backButton(), findsNothing);
    });

    testWidgets('the button back goes once per place, then only the one to '
        'the newest messages stays', (tester) async {
      await pumpPage(tester);
      final offsetBefore = await scrollIntoHistory(tester);
      await jumpTo(tester, r'$event30');
      final offsetAt30 = scrollOffset(tester);
      await jumpTo(tester, r'$event2');

      await tester.tap(backButton());
      await tester.pumpAndSettle();
      expect(scrollOffset(tester), moreOrLessEquals(offsetAt30, epsilon: 1));
      expect(backButton(), findsOneWidget);

      await tester.tap(backButton());
      await tester.pumpAndSettle();
      expect(scrollOffset(tester), moreOrLessEquals(offsetBefore, epsilon: 1));
      expect(backButton(), findsNothing);
      expect(toNewestButton(), findsOneWidget);
    });

    testWidgets('the mentions button stays clear of both buttons', (
      tester,
    ) async {
      native.unreadMentions = [r'$event3'];
      await pumpPage(tester, unreadMentionsCount: 1);
      await scrollIntoHistory(tester);
      await jumpTo(tester, r'$event2');

      expect(
        tester.getRect(mentionsButton()).bottom,
        lessThan(tester.getRect(backButton()).top),
      );
    });

    testWidgets('jumps one after the other lead back one after the other', (
      tester,
    ) async {
      await pumpPage(tester);
      final offsetBefore = await scrollIntoHistory(tester);
      await jumpTo(tester, r'$event30');
      final offsetAt30 = scrollOffset(tester);
      await jumpTo(tester, r'$event2');

      await tester.tap(find.byTooltip(l10n.chatRoomJumpBack));
      await tester.pumpAndSettle();
      expect(scrollOffset(tester), moreOrLessEquals(offsetAt30, epsilon: 1));

      await tester.tap(find.byTooltip(l10n.chatRoomJumpBack));
      await tester.pumpAndSettle();
      expect(scrollOffset(tester), moreOrLessEquals(offsetBefore, epsilon: 1));
      expect(find.byTooltip(l10n.chatRoomScrollToBottom), findsOneWidget);
    });

    testWidgets('a jump from the newest messages leaves nothing to go back '
        'to', (tester) async {
      await pumpPage(tester);

      await jumpTo(tester, r'$event2');

      expect(find.byTooltip(l10n.chatRoomJumpBack), findsNothing);
      expect(find.byTooltip(l10n.chatRoomScrollToBottom), findsOneWidget);
    });

    testWidgets('back from a focused timeline to the live one', (tester) async {
      await pumpPage(tester);
      final offsetBefore = await scrollIntoHistory(tester);

      await jumpTo(tester, r'$ancient');
      expect(focused.single.focusedEventId, r'$ancient');

      await tester.tap(find.byTooltip(l10n.chatRoomJumpBack));
      await tester.pumpAndSettle();

      expect(focused.single.isDisposed, isTrue);
      expect(live.isDisposed, isFalse);
      expect(scrollOffset(tester), moreOrLessEquals(offsetBefore, epsilon: 1));
      expect(find.byTooltip(l10n.chatRoomScrollToBottom), findsOneWidget);
    });

    testWidgets('back from the live timeline to a focused one', (tester) async {
      await pumpPage(tester);
      await jumpTo(tester, r'$ancient');
      expect(focused, hasLength(1));

      await jumpTo(tester, r'$event30');
      expect(focused.first.isDisposed, isTrue);
      expect(isOnScreen(tester, 'id30'), isTrue);

      await tester.tap(find.byTooltip(l10n.chatRoomJumpBack));
      await tester.pumpAndSettle();

      expect(focused, hasLength(2));
      // Focused on the message the reading position was at.
      expect(focused.last.focusedEventId, startsWith(r'$ancient'));
      expect(focused.last.isDisposed, isFalse);
      expect(find.byTooltip(l10n.chatRoomJumpToLatest), findsOneWidget);
    });

    Future<void> searchAndOpen(
      WidgetTester tester,
      Map<String, Object?> hit,
    ) async {
      native.responses['message_search'] = {
        'messages': [hit],
        'reachedStart': true,
        'searchedOnServer': false,
        'searchedIndex': false,
      };
      await tester.tap(find.byTooltip(l10n.messageSearchTitle));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, 'needle');
      await tester.pumpAndSettle(const Duration(milliseconds: 300));
      await tester.tap(find.text(hit['body']! as String, findRichText: true));
      await tester.pumpAndSettle();
    }

    testWidgets('back from a search result loaded while searching', (
      tester,
    ) async {
      await pumpPage(tester);
      final offsetBefore = await scrollIntoHistory(tester);

      // Not in the live timeline, so loaded before the search closes.
      await searchAndOpen(tester, {..._searchHit(0), 'eventId': r'$ancient'});
      expect(focused.single.focusedEventId, r'$ancient');
      expect(isOnScreen(tester, 'ancient20'), isTrue);

      await tester.tap(find.byTooltip(l10n.chatRoomJumpBack));
      await tester.pumpAndSettle();
      expect(focused.single.isDisposed, isTrue);
      expect(scrollOffset(tester), moreOrLessEquals(offsetBefore, epsilon: 1));
    });

    testWidgets('back from a search result without an event ID', (
      tester,
    ) async {
      live.messages = [
        for (final message in live.messages)
          message.id == 'id4'
              ? ChatMessage(
                  id: 'id4',
                  senderId: '@bob:localhost',
                  senderName: 'bob',
                  body: 'message 4',
                  timestamp: message.timestamp,
                )
              : message,
      ];
      await pumpPage(tester);
      final offsetBefore = await scrollIntoHistory(tester);

      await searchAndOpen(tester, _searchHit(4, withEventId: false));
      expect(isOnScreen(tester, 'id4'), isTrue);

      await tester.tap(find.byTooltip(l10n.chatRoomJumpBack));
      await tester.pumpAndSettle();
      expect(scrollOffset(tester), moreOrLessEquals(offsetBefore, epsilon: 1));
    });

    testWidgets('a cancelled search leaves nothing to go back to', (
      tester,
    ) async {
      await pumpPage(tester);
      await scrollIntoHistory(tester);

      await tester.tap(find.byTooltip(l10n.messageSearchTitle));
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();

      expect(find.byTooltip(l10n.chatRoomJumpBack), findsNothing);
    });

    testWidgets('scrolling to the newest messages forgets where to go back', (
      tester,
    ) async {
      await pumpPage(tester);
      await scrollIntoHistory(tester);
      await jumpTo(tester, r'$event2');
      expect(find.byTooltip(l10n.chatRoomJumpBack), findsOneWidget);

      await tester.fling(
        find.byType(Scrollable).first,
        const Offset(0, -20000),
        5000,
      );
      await tester.pumpAndSettle();

      expect(scrollOffset(tester), 0);
      expect(find.byTooltip(l10n.chatRoomJumpBack), findsNothing);
    });

    testWidgets('sending from a search result in older history returns to '
        'the newest messages and forgets where to go back', (tester) async {
      native.responses['send_message'] = null;
      await pumpPage(tester);
      await scrollIntoHistory(tester);
      await searchAndOpen(tester, {..._searchHit(0), 'eventId': r'$ancient'});
      expect(find.byTooltip(l10n.chatRoomJumpBack), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'back to the present');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pumpAndSettle();

      expect(native.argsOf('send_message').single['body'], contains('present'));
      expect(focused.single.isDisposed, isTrue);
      expect(scrollOffset(tester), 0);
      expect(isOnScreen(tester, 'id89'), isTrue);
      expect(find.byTooltip(l10n.chatRoomJumpBack), findsNothing);
    });

    testWidgets('saving an edit of an older message stays where it is', (
      tester,
    ) async {
      native.responses['edit_message'] = null;
      live.messages = [
        for (var i = 0; i < 90; i++) _ownMessage(i, body: 'message $i'),
      ];
      await pumpPage(tester);
      final offsetBefore = await scrollIntoHistory(tester);
      expect(offsetBefore, greaterThan(0));
      final oldestShown = [for (var i = 0; i < 90; i++) i]
          .firstWhere((i) => isOnScreen(tester, 'id$i'));
      final index = oldestShown + 2;

      await tester.longPress(
        find.textContaining('message $index', findRichText: true),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.edit));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'reworded');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.check_rounded));
      await tester.pumpAndSettle();

      expect(native.argsOf('edit_message').single['eventId'], '\$event$index');
      expect(scrollOffset(tester), moreOrLessEquals(offsetBefore, epsilon: 1));

      live.replaceMessages([
        for (var i = 0; i < 90; i++)
          _ownMessage(i, body: i == index ? 'reworded' : 'message $i'),
      ]);
      await tester.pumpAndSettle();

      expect(scrollOffset(tester), moreOrLessEquals(offsetBefore, epsilon: 1));
      expect(isOnScreen(tester, 'id$index'), isTrue);
    });
  });

  group('jumping to the newest messages', () {
    Finder bottomButton() => find.byTooltip(l10n.chatRoomScrollToBottom);

    bool isButtonShown(WidgetTester tester) =>
        bottomButton().hitTestable().evaluate().isNotEmpty;

    /// The room's newest row sits where it does in a room just opened, which
    /// [restingGap] measured, and nothing is left to press.
    void expectAtNewest(WidgetTester tester, double restingGap) {
      expect(scrollOffset(tester), 0);
      expect(gapBelowNewest(tester), moreOrLessEquals(restingGap, epsilon: 1));
      expect(isButtonShown(tester), isFalse);
    }

    /// Presses the button and runs [onFrame] on every frame of the scroll
    /// and a few after it.
    Future<void> pressAndWatch(
      WidgetTester tester,
      void Function(int frame) onFrame,
    ) async {
      await tester.tap(bottomButton());
      for (var frame = 0; frame < 20; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
        onFrame(frame);
      }
      await tester.pumpAndSettle();
    }

    ChatMessage grown(ChatMessage message) => ChatMessage(
      id: message.id,
      eventId: message.eventId,
      senderId: message.senderId,
      senderName: message.senderName,
      body: '${message.body}\n${'an image that loaded\n' * 12}',
      timestamp: message.timestamp,
    );

    void growNewest() => live.replaceMessages([
      ...live.messages.sublist(0, live.messages.length - 1),
      grown(live.messages.last),
    ]);

    testWidgets('a press reaches them from the oldest loaded message', (
      tester,
    ) async {
      await pumpPage(tester);
      final restingGap = gapBelowNewest(tester);
      final position = scrollPosition(tester);
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();

      await tester.tap(bottomButton());
      await tester.pumpAndSettle();

      expectAtNewest(tester, restingGap);
    });

    // The scroll takes about 14 frames.
    for (final frame in [0, 6, 12, 13, 14, 15]) {
      testWidgets('a message arriving on frame $frame of the scroll is '
          'reached too', (tester) async {
        await pumpPage(tester);
        final restingGap = gapBelowNewest(tester);
        await scrollIntoHistory(tester);

        await pressAndWatch(tester, (current) {
          if (current == frame) {
            live.replaceMessages([...live.messages, _message(90)]);
          }
        });

        expect(isOnScreen(tester, 'id90'), isTrue);
        expectAtNewest(tester, restingGap);
      });

      testWidgets('the newest row growing on frame $frame of the scroll '
          'stays at the bottom', (tester) async {
        await pumpPage(tester);
        final restingGap = gapBelowNewest(tester);
        await scrollIntoHistory(tester);

        await pressAndWatch(tester, (current) {
          if (current == frame) {
            growNewest();
          }
        });

        expectAtNewest(tester, restingGap);
      });
    }

    testWidgets('the newest row growing after the scroll stays at the bottom', (
      tester,
    ) async {
      await pumpPage(tester);
      final restingGap = gapBelowNewest(tester);
      await scrollIntoHistory(tester);
      await tester.tap(bottomButton());
      await tester.pumpAndSettle();
      final heightBefore = rowHeight(tester, 'id89');

      growNewest();
      await tester.pumpAndSettle();

      expect(rowHeight(tester, 'id89'), greaterThan(heightBefore));
      expectAtNewest(tester, restingGap);
    });

    testWidgets('a press drops a jump still loading, which would pull the '
        'list away again', (tester) async {
      native.unreadMentions = [r'$ancient'];
      final opening = Completer<FocusedTimelineOpening>();
      openFocused = () => opening.future;
      await pumpPage(tester, unreadMentionsCount: 1);
      final restingGap = gapBelowNewest(tester);
      await scrollIntoHistory(tester);

      await tester.tap(mentionsButton());
      await tester.pump();
      await tester.tap(bottomButton());
      await tester.pumpAndSettle();
      expectAtNewest(tester, restingGap);

      opening.complete(const FocusedTimelineOpening());
      await tester.pumpAndSettle();

      expect(focused.single.isDisposed, isTrue);
      expectAtNewest(tester, restingGap);
      expect(find.text('1'), findsOneWidget);
    });

    testWidgets('a press overrides a jump still scrolling', (tester) async {
      native.unreadMentions = [r'$event2'];
      await pumpPage(tester, unreadMentionsCount: 1);
      final restingGap = gapBelowNewest(tester);
      await scrollIntoHistory(tester);

      await tester.tap(mentionsButton());
      // The jump skips most of the way on its first frame and animates the
      // rest from the next one on, which must not take the press back.
      await tester.pump();
      await tester.tap(bottomButton());
      await tester.pumpAndSettle();

      expectAtNewest(tester, restingGap);
    });

    testWidgets('a press drops a jump about to start', (tester) async {
      native.unreadMentions = [r'$event2'];
      await pumpPage(tester, unreadMentionsCount: 1);
      final restingGap = gapBelowNewest(tester);
      await scrollIntoHistory(tester);

      // Both before the frame the jump waits for.
      await tester.tap(mentionsButton());
      await tester.tap(bottomButton());
      await tester.pumpAndSettle();

      expectAtNewest(tester, restingGap);
    });

    testWidgets('a press settles where the room opens, which would pull the '
        'list away again', (tester) async {
      const unreadQuery = 'timeline_unloaded_oldest_unread_event';
      await pumpPage(tester);
      final restingGap = gapBelowNewest(tester);
      await scrollIntoHistory(tester);
      await tester.pumpWidget(const SizedBox());

      live = FakeTimeline(messages: live.messages);
      native.responses[unreadQuery] = r'$ancient';
      final query = native.gates[unreadQuery] = Completer<void>();
      await pumpPage(tester, settle: false);
      for (var frame = 0; frame < 5; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(scrollOffset(tester), greaterThan(0));
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      await tester.tap(bottomButton());
      await tester.pump(const Duration(milliseconds: 300));
      query.complete();
      await tester.pump();
      await tester.pump();

      expect(focused, isEmpty);
      await tester.pumpAndSettle();
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(isOnScreen(tester, 'id89'), isTrue);
      expectAtNewest(tester, restingGap);
    });

    testWidgets('the button shows once messages arriving below push the list '
        'past a screen', (tester) async {
      await pumpPage(tester);
      final position = scrollPosition(tester);
      position.jumpTo(position.viewportDimension - 10);
      await tester.pumpAndSettle();
      expect(isButtonShown(tester), isFalse);

      live.replaceMessages([
        ...live.messages,
        for (var i = 90; i < 100; i++) _message(i),
      ]);
      await tester.pumpAndSettle();

      expect(scrollOffset(tester), greaterThan(position.viewportDimension));
      expect(isButtonShown(tester), isTrue);
    });
  });

  group('jumping to a date', () {
    Future<void> pickDate(WidgetTester tester, String day) async {
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.chatRoomJumpToDate));
      await tester.pumpAndSettle();
      await tester.tap(find.text(day));
      await tester.tap(find.text(l10n.chatRoomJumpToDateConfirm));
      await tester.pumpAndSettle();
    }

    testWidgets('a date the loaded messages cover needs no request', (
      tester,
    ) async {
      live.messages = [
        for (var i = 0; i < 30; i++)
          ChatMessage(
            id: 'day$i',
            eventId: '\$day$i',
            senderId: '@bob:localhost',
            senderName: 'bob',
            body: 'day $i',
            timestamp: DateTime(2026, 10, 1 + i, 12),
          ),
      ];
      await pumpPage(tester);

      // The picker opens on the month of the message shown at the bottom.
      await pickDate(tester, '5');

      expect(native.count('room_event_at'), 0);
      expect(isOnScreen(tester, 'day4'), isTrue);
      expect(find.byTooltip(l10n.chatRoomScrollToBottom), findsOneWidget);
    });

    testWidgets('an older date loads a focused timeline at the found event', (
      tester,
    ) async {
      native.eventAtDate = r'$ancient';
      live.messages = [
        for (var i = 0; i < 25; i++)
          ChatMessage(
            id: 'day$i',
            eventId: '\$day$i',
            senderId: '@bob:localhost',
            senderName: 'bob',
            body: 'day $i',
            timestamp: DateTime(2026, 10, 3 + i, 12),
          ),
      ];
      await pumpPage(tester);

      await pickDate(tester, '2');

      final request = native.commands.singleWhere(
        (command) => command.name == 'room_event_at',
      );
      expect(
        request.args['timestampMs'],
        DateTime(2026, 10, 2).millisecondsSinceEpoch,
      );
      expect(focused.single.focusedEventId, r'$ancient');
      // Left from the newest messages, where the button leads anyway.
      expect(find.byTooltip(l10n.chatRoomJumpToLatest), findsOneWidget);
    });

    testWidgets('a date after the last message leads back from the newest', (
      tester,
    ) async {
      await pumpPage(tester);
      final offsetBefore = await scrollIntoHistory(tester);

      await pickDate(tester, '30');

      expect(native.count('room_event_at'), 0);
      expect(scrollOffset(tester), 0);
      await tester.tap(find.byTooltip(l10n.chatRoomJumpBack));
      await tester.pumpAndSettle();
      expect(scrollOffset(tester), moreOrLessEquals(offsetBefore, epsilon: 1));
    });

    testWidgets('a date after a focused timeline keeps where to go back', (
      tester,
    ) async {
      await pumpPage(tester);
      await scrollIntoHistory(tester);
      final page = tester.state(find.byType(ChatRoomPage));
      (page as ChatRoomLinkTarget).showEvent(r'$ancient');
      await tester.pumpAndSettle();
      expect(focused, hasLength(1));

      // Nothing from then on: the newest messages.
      native.eventAtDate = null;
      await pickDate(tester, '20');

      expect(native.count('room_event_at'), 1);
      expect(focused.single.isDisposed, isTrue);
      await tester.tap(find.byTooltip(l10n.chatRoomJumpBack));
      await tester.pumpAndSettle();
      // Back to the focused timeline the date was picked from…
      expect(focused, hasLength(2));
      expect(find.byTooltip(l10n.chatRoomJumpBack), findsOneWidget);
      await tester.tap(find.byTooltip(l10n.chatRoomJumpBack));
      await tester.pumpAndSettle();
      // …and from there to where the first jump left off.
      expect(focused.last.isDisposed, isTrue);
      expect(find.byTooltip(l10n.chatRoomJumpBack), findsNothing);
    });

    testWidgets('support learnt after signing out is not kept for the next '
        'account', (tester) async {
      final probe = native.gates['jump_to_date_supported'] = Completer<void>();
      native.jumpToDateSupported = false;
      await pumpPage(tester);
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.chatRoomJumpToDate));
      await tester.pump();

      AccountSession.end();
      clearChatRoomCaches();
      probe.complete();
      await tester.pumpAndSettle();
      expect(find.text(l10n.chatRoomJumpToDateUnsupported), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await pumpPage(tester);
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      expect(find.text(l10n.chatRoomJumpToDate), findsOneWidget);
    });

    testWidgets('asking again while the server is asked shows one picker', (
      tester,
    ) async {
      final probe = native.gates['jump_to_date_supported'] = Completer<void>();
      await pumpPage(tester);
      for (var i = 0; i < 2; i++) {
        await tester.tap(find.byIcon(Icons.more_vert));
        await tester.pumpAndSettle();
        await tester.tap(find.text(l10n.chatRoomJumpToDate));
        await tester.pumpAndSettle();
      }
      expect(find.byType(DatePickerDialog), findsNothing);

      probe.complete();
      await tester.pumpAndSettle();
      expect(find.byType(DatePickerDialog), findsOneWidget);
    });

    testWidgets('an unsupported server says so once and drops the entry', (
      tester,
    ) async {
      native.jumpToDateSupported = false;
      await pumpPage(tester);
      expect(native.count('jump_to_date_supported'), 0);

      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.chatRoomJumpToDate));
      await tester.pumpAndSettle();

      expect(find.byType(DatePickerDialog), findsNothing);
      expect(find.text(l10n.chatRoomJumpToDateUnsupported), findsOneWidget);
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      expect(find.text(l10n.chatRoomJumpToDate), findsNothing);
    });

    testWidgets('a server that turns out not to support it hides the entry', (
      tester,
    ) async {
      native.eventAtDateError = 'unsupported';
      live.messages = [
        for (var i = 0; i < 25; i++)
          ChatMessage(
            id: 'day$i',
            eventId: '\$day$i',
            senderId: '@bob:localhost',
            senderName: 'bob',
            body: 'day $i',
            timestamp: DateTime(2026, 10, 3 + i, 12),
          ),
      ];
      await pumpPage(tester);

      await pickDate(tester, '2');

      expect(find.text(l10n.chatRoomJumpToDateUnsupported), findsOneWidget);
      expect(focused, isEmpty);
      expect(find.byTooltip(l10n.chatRoomJumpBack), findsNothing);
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      expect(find.text(l10n.chatRoomJumpToDate), findsNothing);
    });
  });
}
