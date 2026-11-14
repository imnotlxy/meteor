import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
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

/// Checks the calls destination beside the chats and the spaces, and the
/// badge of the missed calls the user has not seen there.
void main() {
  late FakeNative native;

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
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester, {required double width}) async {
    tester.view.physicalSize = Size(width, 800);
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
          home: NotificationCoordinatorScope(
            coordinator: NotificationCoordinator(
              settings: settings,
              taps: NotificationTapRouter(),
            ),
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

  Badge badge(WidgetTester tester) =>
      tester.widget<Badge>(find.byKey(const ValueKey('callsBadge')).first);

  for (final (name, width, bar) in [
    ('compact', 500.0, NavigationBar),
    ('expanded', 1200.0, NavigationRail),
  ]) {
    testWidgets('$name: calls come after chats and spaces', (tester) async {
      await pumpPage(tester, width: width);
      final labels = find.descendant(
        of: find.byType(bar),
        matching: find.byType(Text),
      );

      final texts = [
        for (final label in labels.evaluate()) (label.widget as Text).data,
      ].whereType<String>().where((text) => int.tryParse(text) == null);
      expect(texts, ['Chats', 'Spaces', 'Calls']);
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
