import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_tap_router.dart';

import '../../support/fake_native.dart';
import '../../support/test_settings.dart';

const _roomId = '!general:localhost';

Map<String, Object?> _room([Map<String, Object?> changes = const {}]) => {
  'id': _roomId,
  'name': 'General',
  'isInvited': false,
  'isEncrypted': false,
  'isEncryptionKnown': true,
  'isPinned': false,
  'isLowPriority': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 2,
  'joinedMembersCount': 2,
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
  ...changes,
};

/// One of the room list's optimistic toggles, as the user and the hub see it.
class _Toggle {
  final String name;
  final String command;
  final String argument;
  final Object sentValue;

  /// The field of the room summary and the value that shows the change.
  final String field;
  final Object syncedValue;
  final Object originalValue;

  final String idleLabel;
  final String pendingLabel;
  final String doneLabel;
  final String failureMessage;

  /// Whether the change outlives the hub's answer until sync shows it. The
  /// unread mark is only answered once sync does.
  final bool waitsForSync;

  const _Toggle({
    required this.name,
    required this.command,
    required this.argument,
    required this.sentValue,
    required this.field,
    required this.syncedValue,
    required this.originalValue,
    required this.idleLabel,
    required this.pendingLabel,
    required this.doneLabel,
    required this.failureMessage,
    this.waitsForSync = true,
  });
}

const _toggles = [
  _Toggle(
    name: 'pin',
    command: 'set_room_priority',
    argument: 'priority',
    sentValue: 'favourite',
    field: 'isPinned',
    syncedValue: true,
    originalValue: false,
    idleLabel: 'Pin',
    pendingLabel: 'Unpinning…',
    doneLabel: 'Unpin',
    failureMessage: 'Failed to update pinned room',
  ),
  _Toggle(
    name: 'low priority',
    command: 'set_room_priority',
    argument: 'priority',
    sentValue: 'lowPriority',
    field: 'isLowPriority',
    syncedValue: true,
    originalValue: false,
    idleLabel: 'Mark as low priority',
    pendingLabel: 'Removing low priority…',
    doneLabel: 'Remove low priority',
    failureMessage: 'Failed to update low priority',
  ),
  _Toggle(
    name: 'direct',
    command: 'set_room_direct',
    argument: 'isDirect',
    sentValue: true,
    field: 'isDirect',
    syncedValue: true,
    originalValue: false,
    idleLabel: 'Mark as DM',
    pendingLabel: 'Unmarking as DM…',
    doneLabel: 'Unmark as DM',
    failureMessage: 'Failed to update direct message flag',
  ),
  _Toggle(
    name: 'mute',
    command: 'set_room_notification_mode',
    argument: 'mode',
    sentValue: 'mentionsOnly',
    field: 'notificationMode',
    syncedValue: 'mentionsOnly',
    originalValue: 'allMessages',
    idleLabel: 'Mute',
    pendingLabel: 'Unmute',
    doneLabel: 'Unmute',
    failureMessage: 'Could not change notifications for this room',
  ),
  _Toggle(
    name: 'mark unread',
    command: 'set_room_marked_unread',
    argument: 'unread',
    sentValue: true,
    field: 'isMarkedUnread',
    syncedValue: true,
    originalValue: false,
    idleLabel: 'Mark as unread',
    pendingLabel: 'Remove unread mark',
    doneLabel: 'Remove unread mark',
    failureMessage: "Couldn't update the unread mark",
    waitsForSync: false,
  ),
];

const _failure = NativeCommandResult(
  ok: false,
  error: 'server unavailable',
  json: null,
  bytes: null,
  errorCode: 'network',
);

/// Locks in what the optimistic toggles have in common and where they
/// differ: the change shows at once, a failure takes it back, and an answer
/// only ends it for the unread mark, the others waiting for sync.
void main() {
  late FakeNative native;

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(
    WidgetTester tester, {
    bool showMoreErrors = false,
  }) async {
    native = FakeNative(
      rooms: [_room()],
      responses: {'space_list': <Object>[]},
    );
    MeteorNative.instanceForTesting = native;
    tester.view.physicalSize = const Size(500, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    if (showMoreErrors) {
      await tester.runAsync(() => settings.setShowMoreErrorMessages(true));
    }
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

  Future<void> closeMenu(WidgetTester tester) async {
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
  }

  Future<void> expectMenuShows(WidgetTester tester, String label) async {
    await openMenu(tester);
    expect(find.text(label), findsOneWidget);
    await closeMenu(tester);
  }

  Future<void> choose(WidgetTester tester, String label) async {
    await openMenu(tester);
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
  }

  for (final toggle in _toggles) {
    group(toggle.name, () {
      testWidgets('shows at once and takes no second write meanwhile', (
        tester,
      ) async {
        await pumpPage(tester);
        final gate = native.gates[toggle.command] = Completer<void>();

        await choose(tester, toggle.idleLabel);

        expect(
          native.argsOf(toggle.command).single[toggle.argument],
          toggle.sentValue,
        );
        await openMenu(tester);
        await tester.tap(find.text(toggle.pendingLabel), warnIfMissed: false);
        await tester.pumpAndSettle();
        await closeMenu(tester);
        expect(native.argsOf(toggle.command), hasLength(1));

        gate.complete();
        await tester.pumpAndSettle();
      });

      testWidgets('a failed write takes the change back and tells so only '
          'with more error messages on', (tester) async {
        await pumpPage(tester);
        native.responses[toggle.command] = _failure;

        await choose(tester, toggle.idleLabel);

        expect(find.byType(SnackBar), findsNothing);
        await expectMenuShows(tester, toggle.idleLabel);
      });

      testWidgets('a failed write names what failed', (tester) async {
        await pumpPage(tester, showMoreErrors: true);
        native.responses[toggle.command] = _failure;

        await choose(tester, toggle.idleLabel);

        expect(
          find.descendant(
            of: find.byType(SnackBar),
            matching: find.textContaining(toggle.failureMessage),
          ),
          findsOneWidget,
        );
      });

      testWidgets('a failed write can be tried again', (tester) async {
        await pumpPage(tester);
        native.responses[toggle.command] = _failure;
        await choose(tester, toggle.idleLabel);

        native.responses.remove(toggle.command);
        await choose(tester, toggle.idleLabel);

        expect(native.argsOf(toggle.command), hasLength(2));
      });

      testWidgets('an answer ahead of sync '
          '${toggle.waitsForSync ? 'keeps' : 'ends'} the change', (
        tester,
      ) async {
        await pumpPage(tester);

        await choose(tester, toggle.idleLabel);

        await expectMenuShows(
          tester,
          toggle.waitsForSync ? toggle.doneLabel : toggle.idleLabel,
        );
      });

      testWidgets('sync takes over once it shows the change', (tester) async {
        await pumpPage(tester);
        await choose(tester, toggle.idleLabel);

        native.emitRoom(_room({toggle.field: toggle.syncedValue}));
        await tester.pumpAndSettle();
        await expectMenuShows(tester, toggle.doneLabel);

        native.emitRoom(_room({toggle.field: toggle.originalValue}));
        await tester.pumpAndSettle();
        await expectMenuShows(tester, toggle.idleLabel);
      });

      testWidgets('sync does not undo a write still under way', (tester) async {
        await pumpPage(tester);
        final gate = native.gates[toggle.command] = Completer<void>();
        await choose(tester, toggle.idleLabel);

        native.emitRoom(_room({toggle.field: toggle.syncedValue}));
        native.emitRoom(_room());
        await tester.pumpAndSettle();
        await expectMenuShows(tester, toggle.pendingLabel);

        gate.complete();
        await tester.pumpAndSettle();
      });

      testWidgets('leaving the room forgets a write under way', (tester) async {
        await pumpPage(tester);
        final gate = native.gates[toggle.command] = Completer<void>();
        await choose(tester, toggle.idleLabel);

        await choose(tester, 'Leave room');
        await tester.tap(find.widgetWithText(FilledButton, 'Leave'));
        await tester.pumpAndSettle();
        expect(find.text('General'), findsNothing);

        native.emitRoom(_room());
        await tester.pumpAndSettle();
        await choose(tester, toggle.idleLabel);
        expect(native.argsOf(toggle.command), hasLength(2));

        gate.complete();
        await tester.pumpAndSettle();
      });
    });
  }

  testWidgets('pinning and low priority wait for each other, as both are '
      'the room\'s priority', (tester) async {
    await pumpPage(tester);
    final gate = native.gates['set_room_priority'] = Completer<void>();
    await choose(tester, 'Pin');

    await openMenu(tester);
    await tester.tap(
      find.text('Marking as low priority…'),
      warnIfMissed: false,
    );
    await tester.pumpAndSettle();
    await closeMenu(tester);
    expect(native.argsOf('set_room_priority'), hasLength(1));

    gate.complete();
    await tester.pumpAndSettle();
  });

  testWidgets('low priority ends pinning and pinning ends low priority at '
      'once', (tester) async {
    await pumpPage(tester);
    native.emitRoom(_room({'isPinned': true}));
    await tester.pumpAndSettle();

    await choose(tester, 'Mark as low priority');
    await openMenu(tester);
    expect(find.text('Pin'), findsOneWidget);
    expect(find.text('Remove low priority'), findsOneWidget);
    await closeMenu(tester);

    native.emitRoom(_room({'isLowPriority': true}));
    await tester.pumpAndSettle();
    await choose(tester, 'Pin');
    await openMenu(tester);
    expect(find.text('Unpin'), findsOneWidget);
    expect(find.text('Mark as low priority'), findsOneWidget);
    await closeMenu(tester);

    expect(native.argsOf('set_room_priority').map((args) => args['priority']), [
      'lowPriority',
      'favourite',
    ]);
  });

  testWidgets('a room another client left with both tags shows as pinned and '
      'can be lowered again', (tester) async {
    await pumpPage(tester);
    native.emitRoom(_room({'isPinned': true, 'isLowPriority': true}));
    await tester.pumpAndSettle();

    await choose(tester, 'Mark as low priority');

    expect(
      native.argsOf('set_room_priority').single['priority'],
      'lowPriority',
    );
  });

  testWidgets('toggles of different kinds run side by side', (tester) async {
    await pumpPage(tester);
    final pinGate = native.gates['set_room_priority'] = Completer<void>();
    await choose(tester, 'Pin');

    await choose(tester, 'Mute');

    expect(native.argsOf('set_room_notification_mode'), hasLength(1));
    pinGate.complete();
    await tester.pumpAndSettle();
    await openMenu(tester);
    expect(find.text('Unpin'), findsOneWidget);
    expect(find.text('Unmute'), findsOneWidget);
    await closeMenu(tester);
  });
}
