import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_list/detail_pane_navigator.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/widgets/veil_transition.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

Map<String, Object?> _room(String id, String name) => {
  'id': id,
  'name': name,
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
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': false,
  'showsMediaPreviews': true,
  'canSendMessages': true,
  'aliases': <String>[],
  'folders': <String>[],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
};

const _onePane = 500.0;
const _twoPanes = 1200.0;
const _fade = Duration(milliseconds: 150);

/// Checks when the room beside the list fades in: on changing to another
/// room in two panes, and never where a page transition or nothing at all
/// is what brings the room.
void main() {
  setUp(
    () => MeteorNative.instanceForTesting = FakeNative(
      rooms: [
        _room('!general:localhost', 'General'),
        _room('!design:localhost', 'Design'),
      ],
      responses: {...chatRoomResponses, 'space_list': <Object>[]},
    ),
  );
  tearDown(() => MeteorNative.instanceForTesting = null);

  final notificationTarget = ValueNotifier<NotificationTarget?>(null);

  Future<void> pumpPage(
    WidgetTester tester, {
    required double width,
    bool reducedMotion = false,
  }) async {
    tester.view.physicalSize = Size(width, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    if (reducedMotion) {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
    }
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    notificationTarget.value = null;
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: NotificationCoordinatorScope(
            coordinator: NotificationCoordinator(
              settings: settings,
              taps: NotificationTapRouter(),
            ),
            child: RoomListPage(
              pendingNotificationTarget: notificationTarget,
              timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                  FakeTimeline(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder roomTile(String name) =>
      find.descendant(of: find.byType(RoomTile), matching: find.text(name));

  Finder veiled() => find.descendant(
    of: find.byType(DetailPaneContent),
    matching: find.byType(VeilTransition),
  );

  /// How much of the detail pane's content shows, where there is such a
  /// pane.
  List<double> shown(WidgetTester tester) => [
    for (final veil in tester.widgetList<VeilTransition>(veiled()).take(1))
      veil.shown.value,
  ];

  PaintPattern paintsVeil(WidgetTester tester, Color color) =>
      paints..something(
        (method, arguments) =>
            method == #drawRect &&
            arguments[0] == Offset.zero & tester.getSize(veiled()) &&
            (arguments[1] as Paint).color.toARGB32() == color.toARGB32(),
      );

  String? openRoom(WidgetTester tester) => tester
      .widgetList<ChatRoomPage>(find.byType(ChatRoomPage))
      .map((page) => page.roomName)
      .singleOrNull;

  Future<void> tapRoom(WidgetTester tester, String name) async {
    await tester.tap(roomTile(name));
    await tester.pump();
  }

  testWidgets('a room opened beside the list fades in, in place of what was '
      'there', (tester) async {
    await pumpPage(tester, width: _twoPanes);
    expect(shown(tester), [1.0], reason: 'the placeholder is simply there');

    await tapRoom(tester, 'General');

    expect(openRoom(tester), 'General');
    expect(shown(tester), [0.0]);
    final surface = Theme.of(tester.element(veiled())).colorScheme.surface;
    expect(
      veiled(),
      paintsVeil(tester, surface),
      reason: 'nothing of it shows yet',
    );
    await tester.pump(_fade ~/ 2);
    expect(shown(tester).single, inExclusiveRange(0, 1));
    expect(
      veiled(),
      paintsVeil(tester, surface.withValues(alpha: 1 - shown(tester).single)),
    );
    await tester.pump(_fade ~/ 2);
    expect(shown(tester), [1.0]);
    expect(
      veiled(),
      isNot(paintsVeil(tester, surface.withValues(alpha: 0))),
      reason: 'nothing is painted over the room once it shows',
    );
    await tester.pumpAndSettle();

    await tapRoom(tester, 'Design');

    expect(openRoom(tester), 'Design', reason: 'General is gone at once');
    expect(shown(tester), [0.0]);
    await tester.pump(_fade ~/ 2);
    expect(shown(tester).single, inExclusiveRange(0, 1));
    await tester.pump(_fade ~/ 2);
    expect(shown(tester), [1.0]);
  });

  testWidgets('the room that is open does not fade in again', (tester) async {
    await pumpPage(tester, width: _twoPanes);
    await tapRoom(tester, 'General');
    await tester.pumpAndSettle();

    await tapRoom(tester, 'General');
    expect(shown(tester), [1.0]);

    // Going to a message of the open room is the timeline's to show.
    notificationTarget.value = const NotificationTarget(
      roomId: '!general:localhost',
      eventId: r'$new',
    );
    await tester.pump();
    expect(shown(tester), [1.0]);
    await tester.pump();
    expect(shown(tester), [1.0]);
    await tester.pumpAndSettle();
    expect(openRoom(tester), 'General');
  });

  testWidgets('under reduced motion the room is there at once', (tester) async {
    await pumpPage(tester, width: _twoPanes, reducedMotion: true);

    await tapRoom(tester, 'General');
    expect(openRoom(tester), 'General');
    expect(shown(tester), [1.0]);

    await tapRoom(tester, 'Design');
    expect(openRoom(tester), 'Design');
    expect(shown(tester), [1.0]);
  });

  testWidgets('in one pane the page transition alone brings the room', (
    tester,
  ) async {
    await pumpPage(tester, width: _onePane);

    await tapRoom(tester, 'General');
    expect(shown(tester), everyElement(1.0));
    await tester.pump(_fade ~/ 2);
    expect(shown(tester), everyElement(1.0));
    await tester.pumpAndSettle();
    expect(openRoom(tester), 'General');
  });
}
