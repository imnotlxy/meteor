import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/call/call_scope.dart';
import 'package:meteor/pages/calls/calls_pane.dart';
import 'package:meteor/pages/calls/start_call_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/notification_tap_router.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';
import '../call/call_fakes.dart';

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

/// Checks the calls destination beside the chats and the spaces, there only
/// while calls are on, and the badge of the missed calls the user has not
/// seen there.
void main() {
  late FakeNative native;
  late ValueNotifier<bool> callsOn;

  setUp(() {
    native = FakeNative(
      rooms: [_room('!general:localhost', 'General')],
      responses: {
        ...chatRoomResponses,
        'space_list': <Object>[],
        'unseen_missed_calls': 2,
        'call_log': {'entries': <Object>[], 'hasMore': false},
        'ongoing_calls': <Object>[],
        'account_info': {'matrixId': '@me:localhost', 'displayName': 'Me'},
        'user_presences': <Object>[],
      },
    );
    MeteorNative.instanceForTesting = native;
    callsOn = ValueNotifier(true);
  });
  tearDown(() {
    MeteorNative.instanceForTesting = null;
    callsOn.dispose();
  });

  Future<void> pumpPage(WidgetTester tester, {required double width}) async {
    tester.view.physicalSize = Size(width, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    final calls = CallHarness();
    final placement = CallScreenPlacement();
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
            child: ValueListenableBuilder(
              valueListenable: callsOn,
              builder: (context, offersCalls, child) => CallScope(
                center: calls.center,
                showCallScreen: () {},
                placement: placement,
                offersCalls: offersCalls,
                child: child!,
              ),
              child: RoomListPage(
                pendingNotificationTarget: ValueNotifier<NotificationTarget?>(
                  null,
                ),
                timelineFactory: (
                  roomId, {
                  threadRootEventId,
                  focusedEventId,
                }) => FakeTimeline(),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  List<String> destinations(Type bar) => [
    for (final label
        in find
            .descendant(of: find.byType(bar), matching: find.byType(Text))
            .evaluate())
      ?(label.widget as Text).data,
  ].where((text) => int.tryParse(text) == null).toList();

  Badge badge(WidgetTester tester) =>
      tester.widget<Badge>(find.byKey(const ValueKey('callsBadge')).first);

  for (final (name, width, bar) in [
    ('compact', 500.0, NavigationBar),
    ('expanded', 1200.0, NavigationRail),
  ]) {
    testWidgets('$name: calls come after chats and spaces', (tester) async {
      await pumpPage(tester, width: width);
      expect(destinations(bar), ['Chats', 'Spaces', 'Calls']);
    });

    testWidgets('$name: with calls off there are no calls, and turning them '
        'off on the calls goes back to the chats', (tester) async {
      callsOn.value = false;
      await pumpPage(tester, width: width);
      expect(destinations(bar), ['Chats', 'Spaces']);

      callsOn.value = true;
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(of: find.byType(bar), matching: find.text('Calls')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(CallsPane), findsOneWidget);

      callsOn.value = false;
      await tester.pumpAndSettle();
      expect(destinations(bar), ['Chats', 'Spaces']);
      expect(find.byType(CallsPane), findsNothing);
      expect(find.text('General'), findsOneWidget);
    });

    testWidgets('$name: opening the calls marks the missed ones seen', (
      tester,
    ) async {
      await pumpPage(tester, width: width);
      expect(badge(tester).isLabelVisible, isTrue);
      expect(find.text('2'), findsWidgets);
      expect(native.commandNames, isNot(contains('mark_missed_calls_seen')));
      expect(native.commandNames, isNot(contains('call_log')));

      await tester.tap(
        find.descendant(of: find.byType(bar), matching: find.text('Calls')),
      );
      await tester.pumpAndSettle();

      expect(find.byType(CallsPane), findsOneWidget);
      expect(native.commandNames, contains('call_log'));
      expect(native.commandNames, contains('mark_missed_calls_seen'));
      native.emit('call_log_changed', {'unseenMissed': 0});
      await tester.pumpAndSettle();
      expect(badge(tester).isLabelVisible, isFalse);
    });
  }

  testWidgets('a missed call coming in elsewhere badges the calls', (
    tester,
  ) async {
    native.responses['unseen_missed_calls'] = 0;
    await pumpPage(tester, width: 1200);
    expect(badge(tester).isLabelVisible, isFalse);

    native.emit('call_log_changed', {'unseenMissed': 3});
    await tester.pumpAndSettle();

    expect(badge(tester).isLabelVisible, isTrue);
    expect(native.commandNames, isNot(contains('mark_missed_calls_seen')));
  });

  testWidgets('a missed call coming in while the calls show is seen', (
    tester,
  ) async {
    native.responses['unseen_missed_calls'] = 0;
    await pumpPage(tester, width: 1200);
    await tester.tap(
      find.descendant(
        of: find.byType(NavigationRail),
        matching: find.text('Calls'),
      ),
    );
    await tester.pumpAndSettle();

    native.emit('call_log_changed', {'unseenMissed': 1});
    await tester.pumpAndSettle();

    expect(native.commandNames, contains('mark_missed_calls_seen'));
  });

  testWidgets('the start call button opens the call picker', (tester) async {
    await pumpPage(tester, width: 1200);
    await tester.tap(
      find.descendant(
        of: find.byType(NavigationRail),
        matching: find.text('Calls'),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Start a call'));
    await tester.pumpAndSettle();

    expect(find.byType(StartCallPage), findsOneWidget);
    expect(find.text('General'), findsWidgets);
  });
}
