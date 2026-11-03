import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_tap_router.dart';

import '../../support/test_settings.dart';

const _roomId = '!general:localhost';

Map<String, Object?> _room(String notificationMode) => {
  'id': _roomId,
  'name': 'General',
  'isInvited': false,
  'isEncrypted': false,
  'isPinned': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 3,
  'joinedMembersCount': 3,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': false,
  'aliases': <String>[],
  'heroNames': <String>[],
  'notificationMode': notificationMode,
};

class _FakeNative extends MeteorNative {
  _FakeNative(this.initialMode) : super.forTesting();

  final String initialMode;
  final StreamController<NativeEvent> _events = StreamController.broadcast();
  final savedModes = <Object?>[];
  bool failSaves = false;

  @override
  Stream<NativeEvent> get events => _events.stream;

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    if (name == 'set_room_notification_mode') {
      expect(args['roomId'], _roomId);
      savedModes.add(args['mode']);
      if (failSaves) {
        return const NativeCommandResult(
          ok: false,
          error: 'push rules unavailable',
          json: null,
          bytes: null,
          errorCode: 'network',
        );
      }
      // The hub re-emits the room once its push rules change.
      _events.add(
        NativeEvent(name: 'room_summary', payload: _room('${args['mode']}')),
      );
    }
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
        'room_list' => jsonEncode([_room(initialMode)]),
        'space_list' => '[]',
        _ => null,
      },
      bytes: null,
    );
  }
}

/// Checks the room list's one-tap mute toggle against a fake native layer.
void main() {
  late _FakeNative native;

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester, String initialMode) async {
    native = _FakeNative(initialMode);
    MeteorNative.instanceForTesting = native;
    tester.view.physicalSize = const Size(500, 800);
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
            child: const RoomListPage(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openMenu(WidgetTester tester) async {
    await tester.longPress(find.text('General'));
    await tester.pumpAndSettle();
  }

  Future<void> chooseFromMenu(WidgetTester tester, String label) async {
    await openMenu(tester);
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
  }

  final mentionsOnlyMarker = find.byIcon(Icons.notifications_paused_outlined);

  testWidgets('muting a room notifying for all messages sets mentions only', (
    tester,
  ) async {
    await pumpPage(tester, 'allMessages');
    await openMenu(tester);
    expect(find.text('Mute'), findsOneWidget);
    expect(find.text('Unmute'), findsNothing);
    expect(find.text('Notifications'), findsNothing);

    await tester.tap(find.text('Mute'));
    await tester.pumpAndSettle();

    expect(native.savedModes, ['mentionsOnly']);
    expect(find.byType(AlertDialog), findsNothing);
    expect(mentionsOnlyMarker, findsOneWidget);

    await openMenu(tester);
    expect(find.text('Unmute'), findsOneWidget);
    expect(find.text('Mute'), findsNothing);
  });

  for (final mode in ['mentionsOnly', 'mute']) {
    testWidgets('unmuting a $mode room sets all messages', (tester) async {
      await pumpPage(tester, mode);

      await chooseFromMenu(tester, 'Unmute');

      expect(native.savedModes, ['allMessages']);
      expect(mentionsOnlyMarker, findsNothing);
      expect(find.byIcon(Icons.notifications_off_outlined), findsNothing);
    });
  }

  testWidgets('a failed mute keeps the previous mode without a snackbar', (
    tester,
  ) async {
    await pumpPage(tester, 'allMessages');
    native.failSaves = true;

    await chooseFromMenu(tester, 'Mute');

    expect(native.savedModes, ['mentionsOnly']);
    expect(find.byType(SnackBar), findsNothing);
    expect(mentionsOnlyMarker, findsNothing);
    await openMenu(tester);
    expect(find.text('Mute'), findsOneWidget);
  });

  testWidgets('a failed unmute keeps the room muted', (tester) async {
    await pumpPage(tester, 'mute');
    native.failSaves = true;

    await chooseFromMenu(tester, 'Unmute');

    expect(native.savedModes, ['allMessages']);
    expect(find.byType(SnackBar), findsNothing);
    expect(find.byIcon(Icons.notifications_off_outlined), findsOneWidget);
  });
}
