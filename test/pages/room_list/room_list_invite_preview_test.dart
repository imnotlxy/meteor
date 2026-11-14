import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/services/notification_target.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _invite = {
  'id': '!club:remote.example',
  'name': 'Book Club',
  'isInvited': true,
  'isEncrypted': false,
  'isEncryptionKnown': true,
  'isPinned': false,
  'isLowPriority': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 3,
  'joinedMembersCount': 3,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': false,
  'showsMediaPreviews': true,
  'canSendMessages': true,
  'aliases': <String>[],
  'folders': <String>[],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
  'inviter': {'userId': '@bob:remote.example', 'displayName': 'Bob'},
};

/// Opening an invite in the room list previews it before it is answered.
void main() {
  late FakeNative native;

  setUp(() {
    native = FakeNative(
      rooms: [_invite],
      responses: {
        ...chatRoomResponses,
        'space_list': <Object>[],
        'preview_room': {'joinedMembers': 3},
        'own_membership': (Map<String, Object?> args) => {
          'roomId': args['roomId'],
          'membership': 'invited',
        },
      },
    );
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester) async {
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    final coordinator = NotificationCoordinator(
      settings: settings,
      taps: NotificationTapRouter(),
    );
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: NotificationCoordinatorScope(
            coordinator: coordinator,
            child: RoomListPage(
              pendingNotificationTarget: ValueNotifier<NotificationTarget?>(
                null,
              ),
              timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                  FakeTimeline(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('tapping an invite previews it, and accepting it there joins', (
    tester,
  ) async {
    await pumpPage(tester);

    await tester.tap(
      find.descendant(
        of: find.byType(RoomTile),
        matching: find.text('Book Club'),
      ),
    );
    await tester.pumpAndSettle();

    final sheet = find.byType(BottomSheet);
    expect(
      find.descendant(of: sheet, matching: find.text('Bob invited you')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: sheet, matching: find.text('3 members')),
      findsOneWidget,
    );
    expect(
      native.argsOf('preview_room').single['roomIdOrAlias'],
      '!club:remote.example',
    );
    expect(native.argsOf('accept_room_invite'), isEmpty);

    await tester.tap(
      find.descendant(
        of: sheet,
        matching: find.widgetWithText(FilledButton, 'Accept invite'),
      ),
    );
    await tester.pumpAndSettle();
    expect(native.argsOf('accept_room_invite'), [
      {'roomId': '!club:remote.example'},
    ]);
  });
}
