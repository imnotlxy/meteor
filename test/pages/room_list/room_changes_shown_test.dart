import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/call/call_scope.dart';
import 'package:meteor/pages/calls/calls_pane.dart';
import 'package:meteor/pages/chat_room/bubble/link_preview_card.dart';
import 'package:meteor/pages/chat_room/chat_room_header.dart';
import 'package:meteor/pages/chat_room/room_replaced_banner.dart';
import 'package:meteor/pages/room_list/room_list_filter.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/widgets/avatar.dart';

import '../../support/app_harness.dart';
import '../../support/builders.dart';
import '../../support/fake_native.dart';
import '../../support/test_settings.dart';
import '../call/call_fakes.dart';

const _team = '!team:localhost';
const _lounge = '!lounge:localhost';
const _zed = '!zed:localhost';
const _me = '@me:localhost';

/// The room the changes are made to: listed between the two others, in a
/// folder, with a call in the log, and not the open one.
Map<String, Object?> _teamRoom({
  String name = 'Team',
  String? avatarUrl,
  String lastWords = 'hello',
  int at = 2000,
  bool isInvited = false,
  bool isEncrypted = false,
  bool isPinned = false,
  bool isLowPriority = false,
  List<String> folders = const ['Work'],
  bool isDirect = false,
  int unreadCount = 0,
  int unreadMentionsCount = 0,
  bool isMarkedUnread = false,
  String? directUserId,
  String? draftPreview,
  String notificationMode = 'allMessages',
  Map<String, Object?>? successor,
  bool isOutdatedVersion = false,
}) => roomJson(
  id: _team,
  name: name,
  avatarUrl: avatarUrl,
  lastMessage: lastMessageJson(
    preview: {'type': 'text', 'body': lastWords},
    timestampMillis: at,
  ),
  isInvited: isInvited,
  isEncrypted: isEncrypted,
  isPinned: isPinned,
  isLowPriority: isLowPriority,
  folders: folders,
  isDirect: isDirect,
  unreadCount: unreadCount,
  unreadMentionsCount: unreadMentionsCount,
  isMarkedUnread: isMarkedUnread,
  directUserId: directUserId,
  draftPreview: draftPreview,
  notificationMode: notificationMode,
  successor: successor,
  isOutdatedVersion: isOutdatedVersion,
);

/// The room that is open beside the list where there are two panes.
Map<String, Object?> _loungeRoom({
  String name = 'Lounge',
  int members = 4,
  bool isEncrypted = false,
  String? directUserId,
  Map<String, Object?>? successor,
}) => roomJson(
  id: _lounge,
  name: name,
  members: members,
  isEncrypted: isEncrypted,
  directUserId: directUserId,
  successor: successor,
  lastMessage: lastMessageJson(timestampMillis: 3000),
);

Map<String, Object?> _call(String roomId, String eventId) => {
  'roomId': roomId,
  'eventId': eventId,
  'call': {
    'intent': 'audio',
    'outcome': 'ended',
    'isOutgoing': false,
    'isOpen': false,
    'startedAtMillis': DateTime.now()
        .subtract(const Duration(minutes: 5))
        .millisecondsSinceEpoch,
    'participants': [
      for (final userId in [_me, '@bob:localhost', '@carol:localhost'])
        {'userId': userId, 'name': userId, 'isMe': userId == _me},
    ],
    'decliners': <Object>[],
  },
};

/// What the page shows of the rooms, read off the widgets wherever they
/// are: the chats and the calls share a stack that keeps both built.
extension on WidgetTester {
  Finder _everywhere(Finder Function() find) => find();

  Finder tile(String name) => find.ancestor(
    of: find.text(name, skipOffstage: false),
    matching: find.byType(RoomTile, skipOffstage: false),
  );

  Finder inTile(String name, Finder finder) =>
      find.descendant(of: tile(name), matching: finder);

  Finder inCalls(Finder finder) => find.descendant(
    of: find.byType(CallsPane, skipOffstage: false),
    matching: finder,
  );

  String chip(RoomListFilter filter) =>
      (widget<FilterChip>(
                _everywhere(
                  () => find.byKey(ValueKey(filter), skipOffstage: false),
                ),
              ).label
              as Text)
          .data!;

  List<String> get folderChips => [
    for (final element
        in find
            .byWidgetPredicate(
              (widget) =>
                  widget is FilterChip &&
                  widget.avatar is Icon &&
                  (widget.avatar! as Icon).icon == Icons.folder_outlined,
              skipOffstage: false,
            )
            .evaluate())
      (element.widget as FilterChip).tooltip!,
  ];

  String folderChip(String name) =>
      (((widget<FilterChip>(
                        find.byWidgetPredicate(
                          (widget) =>
                              widget is FilterChip && widget.tooltip == name,
                          skipOffstage: false,
                        ),
                      ).label
                      as ConstrainedBox)
                  .child!
              as Text)
          .data!);

  /// The badges of the navigation's destinations, by their icon.
  Badge _badgeOf(Set<IconData> icons) => widget<Badge>(
    find.byWidgetPredicate(
      (widget) =>
          widget is Badge &&
          widget.child is Icon &&
          icons.contains((widget.child! as Icon).icon),
    ),
  );

  /// How many chats the navigation says wait, 0 without a badge.
  int get waitingChats {
    final badge = _badgeOf({Icons.chat_bubble, Icons.chat_bubble_outline});
    return badge.isLabelVisible ? int.parse((badge.label! as Text).data!) : 0;
  }

  int get spaceInvites {
    final badge = _badgeOf({Icons.workspaces, Icons.workspaces_outline});
    return badge.isLabelVisible ? int.parse((badge.label! as Text).data!) : 0;
  }

  /// The rooms of the list from the top.
  List<String> get listedRooms {
    final tiles = [
      for (final element
          in find.byType(RoomTile, skipOffstage: false).evaluate())
        (
          name: (element.widget as RoomTile).room.name,
          top: getTopLeft(find.byWidget(element.widget, skipOffstage: false))
              .dy,
        ),
    ]..sort((a, b) => a.top.compareTo(b.top));
    return [for (final tile in tiles) tile.name];
  }
}

/// Sync tells of one thing of a room at a time, and everything that shows
/// it says so at once: the room's row, the counts of the filters and the
/// folders, the navigation's badges, the calls the room had and the chat
/// that is open beside the list. Nothing else comes in that could have
/// built any of them again.
void main() {
  late FakeNative native;

  setUp(() {
    native = FakeNative(
      rooms: [
        _loungeRoom(),
        _teamRoom(),
        roomJson(
          id: _zed,
          name: 'Zed',
          lastMessage: lastMessageJson(timestampMillis: 1000),
        ),
      ],
      responses: {
        ...chatRoomResponses,
        'space_list': <Object>[],
        'unseen_missed_calls': 0,
        'call_log': {
          'entries': [_call(_team, r'$call')],
          'hasMore': false,
        },
        'ongoing_calls': <Object>[],
        'account_info': {'matrixId': _me, 'displayName': 'Me'},
        'user_presences': <Object>[],
        'user_presence': (Map<String, Object?> args) => {
          'userId': args['userId'],
          'presence': 'offline',
          'currentlyActive': false,
        },
        'room_member_profiles': {
          'profiles': <Object>[],
          'failedUserIds': <String>[],
        },
      },
    );
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  /// The page with the calls loaded, back on the chats, and with the lounge
  /// open beside them where there are two panes.
  Future<void> pumpPage(WidgetTester tester, {required bool twoPanes}) async {
    useViewSize(tester, Size(twoPanes ? 1600 : 500, 800));
    final settings = testSettings();
    await pumpApp(
      tester,
      withNotifications(
        settings,
        CallScope(
          center: CallHarness().center,
          showCallScreen: () {},
          placement: CallScreenPlacement(),
          offersCalls: true,
          child: RoomListPage(
            pendingNotificationTarget: ValueNotifier<NotificationTarget?>(null),
            timelineFactory: emptyTimelines,
          ),
        ),
      ),
      settings: settings,
      locale: const Locale('en'),
    );
    await tester.pumpAndSettle();
    final bar = twoPanes ? NavigationRail : NavigationBar;
    for (final section in ['Calls', 'Chats']) {
      await tester.tap(
        find.descendant(of: find.byType(bar), matching: find.text(section)),
      );
      await tester.pumpAndSettle();
    }
    if (twoPanes) {
      await tester.tap(tester.tile('Lounge'));
      await tester.pumpAndSettle();
      expect(find.byType(ChatHeader), findsOneWidget);
    }
    expect(tester.inCalls(find.text('Team', skipOffstage: false)), findsOne);
    expect(tester.listedRooms, ['Lounge', 'Team', 'Zed']);
  }

  /// Taps a chip of the filter bar, which may be scrolled out of it.
  Future<void> pick(WidgetTester tester, Finder chip) async {
    await tester.ensureVisible(chip);
    await tester.pumpAndSettle();
    await tester.tap(chip);
    await tester.pumpAndSettle();
  }

  Future<void> tell(WidgetTester tester, Map<String, Object?> room) async {
    native.emitRoom(room);
    await tester.pumpAndSettle();
  }

  for (final twoPanes in [false, true]) {
    group(twoPanes ? 'two panes' : 'one pane', () {
      testWidgets('the name', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);

        await tell(tester, _teamRoom(name: 'Crew'));

        expect(tester.listedRooms, ['Lounge', 'Crew', 'Zed']);
        expect(find.text('Team', skipOffstage: false), findsNothing);
        expect(
          tester.inCalls(find.text('Crew', skipOffstage: false)),
          findsOne,
        );
      });

      testWidgets('the picture', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);
        Avatar ofTile() => tester.widget(
          tester.inTile('Team', find.byType(Avatar, skipOffstage: false)),
        );
        Avatar ofCall() => tester.widget(
          tester.inCalls(find.byType(Avatar, skipOffstage: false)),
        );
        expect((ofTile().avatarUrl, ofCall().avatarUrl), (null, null));

        await tell(tester, _teamRoom(avatarUrl: 'mxc://localhost/team'));

        expect(ofTile().avatarUrl, 'mxc://localhost/team');
        expect(ofCall().avatarUrl, 'mxc://localhost/team');
      });

      testWidgets('who the chat is with', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);
        Avatar ofTile() => tester.widget(
          tester.inTile('Team', find.byType(Avatar, skipOffstage: false)),
        );
        Avatar ofCall() => tester.widget(
          tester.inCalls(find.byType(Avatar, skipOffstage: false)),
        );
        expect(ofTile().presenceUserId, isNull);

        await tell(tester, _teamRoom(directUserId: '@bob:localhost'));

        expect(ofTile().presenceUserId, '@bob:localhost');
        expect(ofCall().presenceUserId, '@bob:localhost');
      });

      testWidgets('the latest message\'s words', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);

        await tell(tester, _teamRoom(lastWords: 'see you at nine'));

        expect(
          tester.inTile(
            'Team',
            find.textContaining(
              'see you at nine',
              findRichText: true,
              skipOffstage: false,
            ),
          ),
          findsOne,
        );
        expect(tester.listedRooms, ['Lounge', 'Team', 'Zed']);
      });

      testWidgets('the latest message\'s time', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);

        await tell(tester, _teamRoom(at: 9000));

        expect(tester.listedRooms, ['Team', 'Lounge', 'Zed']);
      });

      testWidgets('the unread messages', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);
        expect(tester.waitingChats, 0);
        expect(tester.chip(RoomListFilter.unread), 'Unread');
        expect(tester.folderChip('Work'), 'Work');

        await tell(tester, _teamRoom(unreadCount: 2));

        expect(
          tester.inTile('Team', find.text('2', skipOffstage: false)),
          findsOne,
        );
        expect(tester.waitingChats, 1);
        expect(tester.chip(RoomListFilter.unread), 'Unread 1');
        expect(tester.folderChip('Work'), 'Work 1');

        await tell(tester, _teamRoom());

        expect(
          tester.inTile('Team', find.text('2', skipOffstage: false)),
          findsNothing,
        );
        expect(tester.waitingChats, 0);
        expect(tester.chip(RoomListFilter.unread), 'Unread');
        expect(tester.folderChip('Work'), 'Work');
      });

      testWidgets('the unread mentions', (tester) async {
        native.setRooms([
          _loungeRoom(),
          _teamRoom(unreadCount: 1),
          roomJson(id: _zed, name: 'Zed'),
        ]);
        await pumpPage(tester, twoPanes: twoPanes);
        expect(tester.chip(RoomListFilter.mentions), 'Mentions');

        await tell(tester, _teamRoom(unreadCount: 1, unreadMentionsCount: 1));

        expect(
          tester.inTile('Team', find.text('@', skipOffstage: false)),
          findsOne,
        );
        expect(tester.chip(RoomListFilter.mentions), 'Mentions 1');
        expect(tester.chip(RoomListFilter.unread), 'Unread 1');
      });

      testWidgets('the mark as unread', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);
        final dot = find.byKey(
          const ValueKey('roomTileMarkedUnreadDot'),
          skipOffstage: false,
        );
        expect(dot, findsNothing);

        await tell(tester, _teamRoom(isMarkedUnread: true));

        expect(tester.inTile('Team', dot), findsOne);
        expect(tester.waitingChats, 1);
        expect(tester.chip(RoomListFilter.unread), 'Unread 1');
        expect(tester.folderChip('Work'), 'Work 1');
      });

      testWidgets('the encryption', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);
        final lock = find.byIcon(Icons.lock, skipOffstage: false);
        expect(tester.inTile('Team', lock), findsNothing);

        await tell(tester, _teamRoom(isEncrypted: true));

        expect(tester.inTile('Team', lock), findsOne);
      });

      testWidgets('being a direct chat', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);
        final people = find.textContaining('3 people', skipOffstage: false);
        expect(tester.inCalls(people), findsOne);

        await tell(tester, _teamRoom(isDirect: true));

        expect(tester.inCalls(people), findsNothing);
      });

      testWidgets('being a favourite', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);
        final pin = find.byIcon(Icons.push_pin, skipOffstage: false);
        expect(tester.inTile('Team', pin), findsNothing);

        await tell(tester, _teamRoom(isPinned: true));

        expect(tester.inTile('Team', pin), findsOne);
        expect(tester.listedRooms, ['Team', 'Lounge', 'Zed']);
      });

      testWidgets('being of low priority', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);

        await tell(tester, _teamRoom(isLowPriority: true));

        expect(tester.listedRooms, ['Lounge', 'Zed', 'Team']);
      });

      for (final (mode, icon) in [
        ('mentionsOnly', Icons.notifications_paused_outlined),
        ('mute', Icons.notifications_off_outlined),
      ]) {
        testWidgets('notifying as $mode', (tester) async {
          await pumpPage(tester, twoPanes: twoPanes);
          final marker = find.byIcon(icon, skipOffstage: false);
          expect(tester.inTile('Team', marker), findsNothing);

          await tell(tester, _teamRoom(notificationMode: mode));

          expect(tester.inTile('Team', marker), findsOne);
        });
      }

      testWidgets('the draft', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);
        final draft = find.textContaining(
          'half a thought',
          findRichText: true,
          skipOffstage: false,
        );

        await tell(tester, _teamRoom(draftPreview: 'half a thought'));
        expect(tester.inTile('Team', draft), findsOne);

        await tell(tester, _teamRoom());
        expect(tester.inTile('Team', draft), findsNothing);
      });

      testWidgets('being an invite', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);
        final accept = find.text('Accept', skipOffstage: false);
        expect(tester.chip(RoomListFilter.invites), 'Invites');
        expect(tester.folderChips, ['Work']);

        await tell(tester, _teamRoom(isInvited: true));

        expect(tester.inTile('Team', accept), findsOne);
        expect(tester.waitingChats, 1);
        expect(tester.chip(RoomListFilter.invites), 'Invites 1');
        expect(tester.listedRooms, ['Team', 'Lounge', 'Zed']);
        expect(tester.folderChips, isEmpty, reason: 'an invite is in none');

        await tell(tester, _teamRoom());

        expect(tester.inTile('Team', accept), findsNothing);
        expect(tester.waitingChats, 0);
        expect(tester.chip(RoomListFilter.invites), 'Invites');
        expect(tester.folderChips, ['Work']);
      });

      testWidgets('the folders', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);
        expect(tester.folderChips, ['Work']);

        await tell(tester, _teamRoom(folders: ['Work', 'Home', 'archive']));
        expect(tester.folderChips, ['archive', 'Home', 'Work']);

        await tell(tester, _teamRoom(folders: ['Home']));
        expect(tester.folderChips, ['Home']);

        await tell(tester, _teamRoom(folders: []));
        expect(tester.folderChips, isEmpty);
      });

      testWidgets('being replaced', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);
        final replaced = find.text(
          'Replaced by a new room',
          skipOffstage: false,
        );
        expect(tester.inTile('Team', replaced), findsNothing);

        await tell(tester, _teamRoom(successor: {'roomId': '!next:localhost'}));

        expect(tester.inTile('Team', replaced), findsOne);
      });

      testWidgets('being left for its successor', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);

        await tell(tester, _teamRoom(isOutdatedVersion: true));

        expect(tester.listedRooms, ['Lounge', 'Zed']);
        expect(tester.folderChips, isEmpty);
        expect(
          tester.inCalls(find.text('Team', skipOffstage: false)),
          findsOne,
          reason: 'the room is still known',
        );
      });

      for (final (filter, matching) in [
        (RoomListFilter.unread, _teamRoom(unreadCount: 1)),
        (RoomListFilter.mentions, _teamRoom(unreadMentionsCount: 1)),
        (RoomListFilter.direct, _teamRoom(isDirect: true)),
        (RoomListFilter.pinned, _teamRoom(isPinned: true)),
        (RoomListFilter.lowPriority, _teamRoom(isLowPriority: true)),
        (RoomListFilter.invites, _teamRoom(isInvited: true)),
      ]) {
        testWidgets('what the ${filter.name} filter shows', (tester) async {
          await pumpPage(tester, twoPanes: twoPanes);
          await pick(tester, find.byKey(ValueKey(filter)));
          expect(tester.listedRooms, isEmpty);

          await tell(tester, matching);
          expect(tester.listedRooms, ['Team']);

          await tell(tester, _teamRoom());
          expect(tester.listedRooms, isEmpty);
        });
      }

      testWidgets('what the rooms filter shows', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);
        await pick(tester, find.byKey(const ValueKey(RoomListFilter.rooms)));
        expect(tester.listedRooms, ['Lounge', 'Team', 'Zed']);

        await tell(tester, _teamRoom(isDirect: true));
        expect(tester.listedRooms, ['Lounge', 'Zed']);
      });

      testWidgets('what a folder shows', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);
        await pick(tester, find.byTooltip('Work'));
        expect(tester.listedRooms, ['Team']);

        await tell(tester, _teamRoom(folders: ['Home']));

        expect(tester.listedRooms, ['Lounge', 'Team', 'Zed']);
        expect(tester.folderChips, ['Home']);
      });

      testWidgets('an invite to a space', (tester) async {
        await pumpPage(tester, twoPanes: twoPanes);
        expect(tester.spaceInvites, 0);

        await tell(
          tester,
          roomJson(
            id: '!space:localhost',
            name: 'Club',
            isSpace: true,
            isInvited: true,
          ),
        );

        expect(tester.spaceInvites, 1);
        expect(tester.listedRooms, ['Lounge', 'Team', 'Zed']);
        expect(find.text('Club', skipOffstage: false), findsOne);
      });
    });
  }

  group('the chat open beside the list', () {
    Finder inHeader(Finder finder) =>
        find.descendant(of: find.byType(ChatHeader), matching: finder);

    testWidgets('the name', (tester) async {
      await pumpPage(tester, twoPanes: true);
      expect(inHeader(find.text('Lounge')), findsOne);

      await tell(tester, _loungeRoom(name: 'Parlour'));

      expect(inHeader(find.text('Parlour')), findsOne);
      expect(tester.listedRooms, ['Parlour', 'Team', 'Zed']);
    });

    testWidgets('how many are in it', (tester) async {
      await pumpPage(tester, twoPanes: true);
      expect(inHeader(find.text('4 members')), findsOne);

      await tell(tester, _loungeRoom(members: 5));

      expect(inHeader(find.text('5 members')), findsOne);
    });

    testWidgets('who the chat is with', (tester) async {
      await pumpPage(tester, twoPanes: true);
      expect(inHeader(find.text('4 members')), findsOne);

      await tell(tester, _loungeRoom(directUserId: '@bob:localhost'));

      expect(inHeader(find.text('4 members')), findsNothing);
    });

    testWidgets('the encryption', (tester) async {
      await pumpPage(tester, twoPanes: true);
      LinkPreviewScope scope() => tester.widget(find.byType(LinkPreviewScope));
      expect(scope().asksHomeserver, isTrue);

      await tell(tester, _loungeRoom(isEncrypted: true));

      expect(scope().asksHomeserver, isFalse);
      expect(tester.inTile('Lounge', find.byIcon(Icons.lock)), findsOne);
    });

    testWidgets('being replaced', (tester) async {
      await pumpPage(tester, twoPanes: true);
      expect(find.byType(RoomReplacedBanner), findsNothing);

      await tell(tester, _loungeRoom(successor: {'roomId': '!next:localhost'}));

      expect(find.byType(RoomReplacedBanner), findsOneWidget);
    });
  });
}
