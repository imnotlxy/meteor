import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_thread.dart';
import 'package:meteor/pages/chat_room/bubble/link_preview_card.dart';
import 'package:meteor/pages/chat_room/chat_room_header.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/composer/compose_bar.dart';
import 'package:meteor/pages/chat_room/key_download_banner.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';
import 'package:meteor/pages/chat_room/room_left_banner.dart';
import 'package:meteor/pages/chat_room/room_replaced_banner.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/motion_reveal.dart';

import '../../support/app_harness.dart';
import '../../support/builders.dart';
import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!status:localhost';
const _members = 3;

/// The room as sync tells of it; without arguments, as the page was opened.
Map<String, Object?> _room({
  String name = 'Status',
  int members = _members,
  bool isEncrypted = false,
  bool isEncryptionKnown = true,
  Map<String, Object?>? successor,
  Map<String, Object?>? predecessor,
  int unreadCount = 0,
}) => roomJson(
  id: _roomId,
  name: name,
  members: members,
  isEncrypted: isEncrypted,
  isEncryptionKnown: isEncryptionKnown,
  successor: successor,
  predecessor: predecessor,
  unreadCount: unreadCount,
);

List<ChatMessage> _messages({bool withThread = false}) => [
  for (var index = 0; index < 3; index++)
    chatMessage(
      id: 'm$index',
      eventId: '\$m$index',
      body: 'message $index',
      timestamp: DateTime(2026, 11, 20, 10, index),
      threadSummary: withThread && index == 0
          ? const ChatThreadSummary(replyCount: 2)
          : null,
    ),
];

/// The page is opened the way the room list opens it, with what the list
/// says of the room, so that sync telling one thing of the room changes
/// only that, and is the first thing sync tells of the room since. Each
/// thing must show at once in the region that shows it, with nothing else
/// coming in that could have built the page again.
void main() {
  late FakeNative native;
  late Map<String, String> memberships;

  setUp(() {
    memberships = {};
    native = FakeNative(
      rooms: [_room()],
      responses: {
        ...chatRoomResponses,
        'own_membership': (Map<String, Object?> args) => {
          'roomId': args['roomId'],
          'membership': memberships[args['roomId']] ?? 'joined',
        },
      },
    );
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> openRoom(
    WidgetTester tester, {
    Size size = const Size(600, 900),
    bool withThread = false,
  }) async {
    await pumpApp(
      tester,
      ChatRoomPage(
        roomId: _roomId,
        roomName: 'Status',
        joinedMembersCount: _members,
        timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
            FakeTimeline(messages: _messages(withThread: withThread)),
      ),
      viewSize: size,
      settings: testSettings(),
      locale: const Locale('en'),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tell(WidgetTester tester, Map<String, Object?> room) async {
    native.emitRoom(room);
    await tester.pumpAndSettle();
  }

  Finder inHeader(Finder finder) =>
      find.descendant(of: find.byType(ChatHeader), matching: finder);

  bool composeBarShown(WidgetTester tester) => tester
      .widget<MotionCollapse>(
        find.ancestor(
          of: find.byType(ComposeBar, skipOffstage: false),
          matching: find.byType(MotionCollapse, skipOffstage: false),
        ),
      )
      .isShown;

  testWidgets('the name', (tester) async {
    await openRoom(tester);
    expect(inHeader(find.text('Status')), findsOne);

    await tell(tester, _room(name: 'Renamed'));

    expect(inHeader(find.text('Renamed')), findsOne);
  });

  testWidgets('how many are in it', (tester) async {
    await openRoom(tester);
    expect(inHeader(find.text('3 members')), findsOne);

    await tell(tester, _room(members: 7));

    expect(inHeader(find.text('7 members')), findsOne);
  });

  testWidgets('being encrypted', (tester) async {
    await openRoom(tester);
    LinkPreviewScope scope() => tester.widget(find.byType(LinkPreviewScope));
    expect(scope().asksHomeserver, isTrue);

    await tell(tester, _room(isEncrypted: true));
    expect(scope().asksHomeserver, isFalse);

    await tell(tester, _room());
    expect(scope().asksHomeserver, isTrue);
  });

  testWidgets('no longer knowing whether it is encrypted', (tester) async {
    native.gates['room_encryption'] = Completer<void>();
    await openRoom(tester);
    LinkPreviewScope scope() => tester.widget(find.byType(LinkPreviewScope));
    expect(scope().asksHomeserver, isTrue);

    await tell(tester, _room(isEncryptionKnown: false));

    expect(scope().asksHomeserver, isNull);
  });

  testWidgets('being replaced', (tester) async {
    await openRoom(tester);
    expect(find.byType(RoomReplacedBanner), findsNothing);
    expect(composeBarShown(tester), isTrue);

    await tell(tester, _room(successor: {'roomId': '!next:localhost'}));

    expect(find.byType(RoomReplacedBanner), findsOneWidget);
    expect(composeBarShown(tester), isFalse);
  });

  testWidgets('having replaced another room', (tester) async {
    await openRoom(tester);
    MessageList list() => tester.widget(find.byType(MessageList));
    expect(list().history.onOpenPredecessor, isNull);

    await tell(
      tester,
      _room(predecessor: {'roomId': '!before:localhost', 'via': <String>[]}),
    );

    expect(list().history.onOpenPredecessor, isNotNull);
  });

  testWidgets('who is typing', (tester) async {
    await openRoom(tester);
    MessageList list() => tester.widget(find.byType(MessageList));
    expect(list().typingUsers, isEmpty);

    native.emit('typing_users', {
      'roomId': _roomId,
      'users': [
        {'userId': '@bob:localhost', 'displayName': 'Bob'},
      ],
    });
    await tester.pump();
    await tester.pump();

    expect(list().typingUsers, ['Bob']);
  });

  testWidgets('keys that could not be had', (tester) async {
    await openRoom(tester);
    expect(find.byType(KeyDownloadBanner), findsNothing);

    native.emit('room_key_download', {
      'roomId': _roomId,
      'status': 'keysNotInBackup',
    });
    await tester.pumpAndSettle();
    expect(find.byType(KeyDownloadBanner), findsOneWidget);

    native.emit('room_key_download', {'roomId': _roomId, 'status': 'complete'});
    await tester.pumpAndSettle();
    expect(find.byType(KeyDownloadBanner), findsNothing);
  });

  testWidgets('no longer being in the room', (tester) async {
    await openRoom(tester);
    expect(find.byType(RoomLeftBanner), findsNothing);
    expect(composeBarShown(tester), isTrue);

    memberships[_roomId] = 'left';
    native.emit('own_membership_changed', {
      'roomId': _roomId,
      'membership': 'left',
    });
    await tester.pumpAndSettle();

    expect(find.byType(RoomLeftBanner), findsOneWidget);
    expect(composeBarShown(tester), isFalse);
  });

  testWidgets('what only the list shows of the room builds nothing of the '
      'page again, and the next thing still shows', (tester) async {
    await openRoom(tester);
    final header = tester.element(find.byType(ChatHeader));
    final list = tester.widget(find.byType(MessageList));

    await tell(tester, _room(unreadCount: 4));

    expect(tester.element(find.byType(ChatHeader)), same(header));
    expect(tester.widget(find.byType(MessageList)), same(list));

    await tell(tester, _room(unreadCount: 4, isEncrypted: true));

    expect(
      tester
          .widget<LinkPreviewScope>(find.byType(LinkPreviewScope))
          .asksHomeserver,
      isFalse,
    );
  });

  testWidgets('the thread beside the room shows the room\'s new name', (
    tester,
  ) async {
    await openRoom(tester, size: const Size(1400, 900), withThread: true);
    await tester.tap(find.textContaining('2 replies', findRichText: true));
    await tester.pumpAndSettle();
    expect(find.byType(ThreadHeader), findsOneWidget);
    Finder inThread(Finder finder) =>
        find.descendant(of: find.byType(ThreadHeader), matching: finder);
    expect(inThread(find.textContaining('Status')), findsOne);

    await tell(tester, _room(name: 'Renamed'));

    expect(inThread(find.textContaining('Renamed')), findsOne);
    expect(inHeader(find.text('Renamed')), findsOne);
  });
}
