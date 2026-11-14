import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_details_page.dart';
import 'package:meteor/pages/room_list/detail_pane_navigator.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/room_list/room_search_bar.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/pages/user_profile_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';

import '../../support/fake_native.dart';
import '../../support/fake_qr_camera.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!direct:localhost';
const _annId = '@ann:localhost';
const _annAvatarUrl = 'mxc://localhost/ann';
const _withAnn = DirectPartner(userId: _annId, isPresent: true);

const _annProfiles = {
  'profiles': [
    {'userId': _annId, 'displayName': 'Ann', 'avatarUrl': _annAvatarUrl},
  ],
  'failedUserIds': <String>[],
};

Map<String, Object?>? _partnerJson(DirectPartner? partner) => partner == null
    ? null
    : {'userId': partner.userId, 'isPresent': partner.isPresent};

Map<String, Object?> _responses(DirectPartner? partner) => {
  ...chatRoomResponses,
  'room_details': (Map<String, Object?> args) => {
    'id': args['roomId'],
    'name': 'Ann',
    'isEncrypted': true,
    'isEncryptionKnown': true,
    'isDirect': partner != null,
    'directPartner': _partnerJson(partner),
    'joinedMembersCount': 2,
    'notificationMode': 'allMessages',
    'profilePermissions': {
      'canEditName': false,
      'canEditTopic': false,
      'canEditAvatar': false,
    },
  },
  'room_member_profiles': _annProfiles,
  'user_presence': (Map<String, Object?> args) => {
    'userId': args['userId'],
    'presence': 'offline',
    'currentlyActive': false,
  },
  'user_presences': <Object>[],
  'user_verification_status': {'userId': _annId, 'status': 'unverified'},
  'ignored_users': <String>[],
  'account_info': {'matrixId': '@me:localhost', 'displayName': 'Me'},
  'start_user_verification': 'flow-1',
};

FakeNative _fakeNative(DirectPartner? partner, {List<Object?>? rooms}) {
  final native = FakeNative(responses: _responses(partner), rooms: rooms);
  MeteorNative.instanceForTesting = native;
  addTearDown(() {
    clearChatRoomCaches();
    MeteorNative.instanceForTesting = null;
  });
  return native;
}

final _annMessage = ChatMessage(
  id: 'm1',
  eventId: r'$m1',
  senderId: _annId,
  senderName: 'Ann',
  body: 'hello there',
  timestamp: DateTime(2026, 11, 10, 9),
  isMe: false,
);

/// Opens the chat on its own. [directUserId] is whom the room list shows
/// for it, also when it is with nobody alone.
Future<FakeNative> _openRoom(
  WidgetTester tester, {
  required DirectPartner? partner,
  String? directUserId,
  Size size = const Size(600, 900),
  void Function(FakeNative native)? prepare,
}) async {
  final native = _fakeNative(partner);
  prepare?.call(native);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final settings = createTestSettings();
  addTearDown(settings.dispose);
  await tester.pumpWidget(
    AppSettingsScope(
      controller: settings,
      child: MaterialApp(
        locale: const Locale('en'),
        theme: ThemeData(platform: TargetPlatform.linux),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: ChatRoomPage(
          roomId: _roomId,
          roomName: 'Ann',
          directUserId: directUserId ?? partner?.userId,
          directPartner: partner,
          joinedMembersCount: 2,
          timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
              FakeTimeline(messages: [_annMessage]),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return native;
}

Future<void> _openHeaderMenu(WidgetTester tester) async {
  await tester.tap(find.byIcon(Icons.more_vert));
  await tester.pumpAndSettle();
}

Future<void> _openProfileFromMenu(WidgetTester tester) async {
  await _openHeaderMenu(tester);
  await tester.tap(find.text('View profile'));
  await tester.pumpAndSettle();
}

Future<void> _pressBack(WidgetTester tester) async {
  await tester.binding.handlePopRoute();
  await tester.pumpAndSettle();
}

Finder get _profileName => find.descendant(
  of: find.byType(UserProfilePage),
  matching: find.text('Ann'),
);

String? _profileAvatarUrl(WidgetTester tester) => tester
    .widget<Avatar>(
      find.descendant(
        of: find.byType(UserProfilePage),
        matching: find.byType(Avatar),
      ),
    )
    .avatarUrl;

const _lookupFailed = NativeCommandResult(
  ok: false,
  error: 'the homeserver is unreachable',
  json: null,
  bytes: null,
);

UserProfilePage _shownProfile(WidgetTester tester) =>
    tester.widget<UserProfilePage>(find.byType(UserProfilePage));

Finder get _annAvatar => find.byWidgetPredicate(
  (widget) =>
      widget is Semantics && widget.properties.label == 'Open Ann profile',
);

void main() {
  testWidgets("a direct chat's menu opens the other member's profile, where "
      'they can be verified', (tester) async {
    final native = await _openRoom(tester, partner: _withAnn);
    expect(native.argsOf('room_member_profiles'), [
      {
        'roomId': _roomId,
        'userIds': [_annId],
      },
    ]);

    await _openProfileFromMenu(tester);

    final profile = _shownProfile(tester);
    expect(profile.userId, _annId);
    expect(profile.sourceRoomId, _roomId);
    expect(_profileName, findsOneWidget);
    expect(find.text('Message'), findsNothing);

    QrCameraBackend.debugOverride = FakeQrCamera(present: false);
    addTearDown(() => QrCameraBackend.debugOverride = null);
    await tester.tap(find.text('Verify'));
    await tester.pumpAndSettle();

    expect(native.argsOf('start_user_verification'), [
      {'userId': _annId, 'canScanQrCode': false},
    ]);
  });

  testWidgets('the menu of a room that is no direct chat offers no profile', (
    tester,
  ) async {
    await _openRoom(tester, partner: null);

    await _openHeaderMenu(tester);

    expect(find.text('Room details'), findsOneWidget);
    expect(find.text('View profile'), findsNothing);
  });

  for (final (layout, size) in [
    ('phone', const Size(400, 850)),
    ('desktop', const Size(1280, 720)),
  ]) {
    testWidgets("a direct chat's title leads to the other member through the "
        'room details ($layout)', (tester) async {
      await _openRoom(tester, partner: _withAnn, size: size);

      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('room-header')),
          matching: find.text('Ann'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(RoomDetailsPage), findsOneWidget);
      expect(find.text('Chatting with'), findsOneWidget);

      await tester.tap(find.text(_annId));
      await tester.pumpAndSettle();

      expect(_shownProfile(tester).userId, _annId);
      expect(_profileName, findsOneWidget);
      expect(find.text('Message'), findsNothing);
      expect(find.text('Verify'), findsOneWidget);
    });
  }

  testWidgets("the avatar beside the other member's message opens their "
      'profile without offering the chat the user is in', (tester) async {
    await _openRoom(tester, partner: _withAnn);

    await tester.tap(_annAvatar);
    await tester.pumpAndSettle();

    expect(_shownProfile(tester).userId, _annId);
    expect(find.text('Message'), findsNothing);
    expect(find.text('Verify'), findsOneWidget);
  });

  testWidgets("a sender's profile opened in a group offers messaging them", (
    tester,
  ) async {
    await _openRoom(tester, partner: null);

    await tester.tap(_annAvatar);
    await tester.pumpAndSettle();

    expect(_shownProfile(tester).userId, _annId);
    expect(find.text('Message'), findsOneWidget);
  });

  testWidgets('a direct chat somebody else joined offers nobody as the one '
      'it is with, and messaging whoever wrote in it', (tester) async {
    await _openRoom(tester, partner: null, directUserId: _annId);

    await _openHeaderMenu(tester);
    expect(find.text('View profile'), findsNothing);
    await tester.tap(find.text('Room details'));
    await tester.pumpAndSettle();
    expect(find.byType(RoomDetailsPage), findsOneWidget);
    expect(find.text('Chatting with'), findsNothing);
    await _pressBack(tester);

    await tester.tap(_annAvatar);
    await tester.pumpAndSettle();

    expect(_shownProfile(tester).userId, _annId);
    expect(find.text('Message'), findsOneWidget);
  });

  testWidgets('a partner who left the chat can be messaged from each way '
      'to their profile', (tester) async {
    const gone = DirectPartner(userId: _annId, isPresent: false);
    await _openRoom(tester, partner: gone);

    await _openProfileFromMenu(tester);
    expect(_shownProfile(tester).userId, _annId);
    expect(find.text('Message'), findsOneWidget);
    await _pressBack(tester);

    await tester.tap(_annAvatar);
    await tester.pumpAndSettle();
    expect(find.text('Message'), findsOneWidget);
    await _pressBack(tester);

    await _openHeaderMenu(tester);
    await tester.tap(find.text('Room details'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(_annId));
    await tester.pumpAndSettle();
    expect(_shownProfile(tester).userId, _annId);
    expect(find.text('Message'), findsOneWidget);
  });

  testWidgets('a profile opened before the name and avatar are known shows '
      'them once they are', (tester) async {
    final lookup = Completer<void>();
    await _openRoom(
      tester,
      partner: _withAnn,
      prepare: (native) => native.gates['room_member_profiles'] = lookup,
    );

    await _openProfileFromMenu(tester);
    expect(_profileName, findsNothing);
    expect(_profileAvatarUrl(tester), isNull);

    lookup.complete();
    await tester.pumpAndSettle();

    expect(_profileName, findsOneWidget);
    expect(_profileAvatarUrl(tester), _annAvatarUrl);
  });

  for (final (failure, answer) in <(String, Object)>[
    ('the lookup fails', _lookupFailed),
    (
      'the lookup could not tell of them',
      {
        'profiles': <Object>[],
        'failedUserIds': [_annId],
      },
    ),
  ]) {
    testWidgets('a profile opened again looks the name and avatar up again '
        'after $failure, which is shown nowhere', (tester) async {
      final native = await _openRoom(
        tester,
        partner: _withAnn,
        prepare: (native) => native.responses['room_member_profiles'] = answer,
      );

      await _openProfileFromMenu(tester);
      expect(_profileName, findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      await _pressBack(tester);

      native.responses['room_member_profiles'] = _annProfiles;
      await _openProfileFromMenu(tester);

      expect(_profileName, findsOneWidget);
      expect(_profileAvatarUrl(tester), _annAvatarUrl);
      expect(find.byType(SnackBar), findsNothing);
    });
  }

  group('beside or over the room list', () {
    const compact = 500.0;
    const expanded = 1200.0;
    final roomList = find.byType(RoomSearchBar);
    Finder shown(Type page) => find.byType(page);

    Future<void> openChat(WidgetTester tester, {required double width}) async {
      _fakeNative(
        _withAnn,
        rooms: [
          {
            'id': _roomId,
            'name': 'Ann',
            'isInvited': false,
            'isEncrypted': true,
            'isEncryptionKnown': true,
            'isPinned': false,
            'isLowPriority': false,
            'isDirect': true,
            'isSpace': false,
            'activeMembersCount': 2,
            'joinedMembersCount': 2,
            'unreadCount': 0,
            'unreadMentionsCount': 0,
            'isMarkedUnread': false,
            'isOutdatedVersion': false,
            'showsMediaPreviews': true,
            'canSendMessages': true,
            'directUserId': _annId,
            'directPartner': _partnerJson(_withAnn),
            'aliases': <String>[],
            'folders': <String>[],
            'heroNames': <String>[],
            'notificationMode': 'allMessages',
          },
        ],
      ).responses.addAll({
        'space_list': <Object>[],
        'account_management': {'isExternal': false},
        'list_accounts': {
          'accounts': [
            {
              'id': 'me',
              'userId': '@me:localhost',
              'homeserverUrl': 'http://localhost:8008/',
              'displayName': 'Me',
              'isActive': true,
              'needsSignIn': false,
              'unreadCount': 0,
              'unreadMentionsCount': 0,
            },
          ],
        },
      });
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final settings = createTestSettings();
      addTearDown(settings.dispose);
      final notificationTarget = ValueNotifier<NotificationTarget?>(null);
      addTearDown(notificationTarget.dispose);
      await tester.pumpWidget(
        AppSettingsScope(
          controller: settings,
          child: MaterialApp(
            locale: const Locale('en'),
            theme: ThemeData(platform: TargetPlatform.linux),
            localizationsDelegates: appLocalizationsDelegates,
            supportedLocales: appSupportedLocales,
            builder: (context, child) => AppShortcuts(child: child!),
            home: NotificationCoordinatorScope(
              coordinator: NotificationCoordinator(
                settings: settings,
                taps: NotificationTapRouter(),
              ),
              child: RoomListPage(
                pendingNotificationTarget: notificationTarget,
                timelineFactory: (
                  roomId, {
                  threadRootEventId,
                  focusedEventId,
                }) => FakeTimeline(messages: [_annMessage]),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(of: find.byType(RoomTile), matching: find.text('Ann')),
      );
      await tester.pumpAndSettle();
    }

    Future<void> openDetails(WidgetTester tester) async {
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('room-header')),
          matching: find.text('Ann'),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('over the list of a narrow window, back leads from the '
        'profile through the details and the chat to the list', (tester) async {
      await openChat(tester, width: compact);
      expect(roomList, findsNothing);

      await openDetails(tester);
      await tester.tap(find.text(_annId));
      await tester.pumpAndSettle();
      expect(_shownProfile(tester).userId, _annId);
      expect(find.text('Message'), findsNothing);

      await _pressBack(tester);
      expect(shown(UserProfilePage), findsNothing);
      expect(shown(RoomDetailsPage), findsOneWidget);

      await _pressBack(tester);
      expect(shown(RoomDetailsPage), findsNothing);
      expect(shown(ChatRoomPage), findsOneWidget);

      await _openProfileFromMenu(tester);
      expect(_shownProfile(tester).userId, _annId);
      await _pressBack(tester);
      expect(shown(UserProfilePage), findsNothing);
      expect(shown(ChatRoomPage), findsOneWidget);

      await _pressBack(tester);
      expect(shown(ChatRoomPage), findsNothing);
      expect(roomList, findsOneWidget);
    });

    testWidgets('beside the list of a wide window, the profile and the '
        'details open in the pane of the chat and back leads to the chat', (
      tester,
    ) async {
      Finder inDetailPane(Type page) => find.descendant(
        of: find.byType(DetailPaneNavigator),
        matching: find.byType(page),
      );
      await openChat(tester, width: expanded);

      await openDetails(tester);
      await tester.tap(find.text(_annId));
      await tester.pumpAndSettle();
      expect(inDetailPane(UserProfilePage), findsOneWidget);
      expect(_shownProfile(tester).userId, _annId);
      expect(find.text('Message'), findsNothing);
      expect(roomList, findsOneWidget);

      await _pressBack(tester);
      expect(shown(UserProfilePage), findsNothing);
      expect(inDetailPane(RoomDetailsPage), findsOneWidget);

      await _pressBack(tester);
      expect(shown(RoomDetailsPage), findsNothing);
      expect(shown(ChatRoomPage), findsOneWidget);

      await _openProfileFromMenu(tester);
      expect(inDetailPane(UserProfilePage), findsOneWidget);
      expect(roomList, findsOneWidget);

      await _pressBack(tester);
      expect(shown(UserProfilePage), findsNothing);
      expect(shown(ChatRoomPage), findsOneWidget);
      expect(roomList, findsOneWidget);
    });
  });
}
