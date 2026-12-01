import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/app_harness.dart';
import '../../support/builders.dart';

const _roomId = '!general:localhost';

Map<String, Object?> _room(String notificationMode) =>
    roomJson(id: _roomId, name: 'General', notificationMode: notificationMode);

class _FakeNative extends FakeNative {
  _FakeNative(String initialMode)
    : super(rooms: [_room(initialMode)], responses: {'space_list': <Object>[]});

  bool failSaves = false;

  List<Object?> get savedModes => [
    for (final args in argsOf('set_room_notification_mode')) args['mode'],
  ];

  @override
  Future<NativeCommandResult> onCommand(
    String name,
    Map<String, Object?> args,
    Uint8List? payload,
  ) async {
    if (name == 'set_room_notification_mode') {
      expect(args['roomId'], _roomId);
      if (failSaves) {
        return commandFailure('push rules unavailable', 'network');
      }
      // The hub re-emits the room once its push rules change.
      emitRoom(_room('${args['mode']}'));
    }
    return super.onCommand(name, args, payload);
  }
}

/// Checks the room list's one-tap mute toggle against a fake native layer.
void main() {
  late _FakeNative native;

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester, String initialMode) async {
    native = _FakeNative(initialMode);
    MeteorNative.instanceForTesting = native;
    await pumpRoomList(
      tester,
      viewSize: const Size(500, 800),
      locale: const Locale('en'),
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

  testWidgets('the menu leaves reporting the room to its details page', (
    tester,
  ) async {
    await pumpPage(tester, 'allMessages');
    await openMenu(tester);

    expect(find.text('Leave room'), findsOneWidget);
    expect(find.text('Report room'), findsNothing);
  });
}
