import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_tap_router.dart';

import '../../support/fake_native.dart';
import '../../support/test_settings.dart';

Map<String, Object?> _room(
  String name, {
  bool isPinned = true,
  double? order,
}) => {
  'id': '!${name.toLowerCase()}:localhost',
  'name': name,
  'isInvited': false,
  'isEncrypted': false,
  'isEncryptionKnown': true,
  'isPinned': isPinned,
  'isLowPriority': false,
  'favouriteOrder': ?order,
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

/// Listed against their tag order, which the room list has to restore.
final _initialRooms = [
  _room('Delta', isPinned: false),
  _room('Gamma', order: 0.6),
  _room('Beta', order: 0.4),
  _room('Alpha', order: 0.2),
];

const _failure = NativeCommandResult(
  ok: false,
  error: 'tag refused',
  json: null,
  bytes: null,
);

/// Drags favourites in the real room list against a fake hub, checking the
/// rows it shows and the tag orders it writes.
void main() {
  late FakeNative native;

  setUp(() {
    native = FakeNative(
      rooms: _initialRooms,
      responses: {...chatRoomResponses, 'space_list': <Object>[]},
    );
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester) async {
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

  Finder row(String name) =>
      find.descendant(of: find.byType(RoomTile), matching: find.text(name));

  List<String> shownOrder(WidgetTester tester) {
    final names = ['Alpha', 'Beta', 'Gamma', 'Delta'];
    names.sort(
      (a, b) =>
          tester.getCenter(row(a)).dy.compareTo(tester.getCenter(row(b)).dy),
    );
    return names;
  }

  List<Object?> writtenOrders() => [
    for (final args in native.argsOf('set_room_favourite_orders'))
      args['orders'],
  ];

  double rowHeight(WidgetTester tester) =>
      tester.getCenter(row('Beta')).dy - tester.getCenter(row('Alpha')).dy;

  Future<void> mouseDrag(WidgetTester tester, String name, double dy) async {
    final gesture = await tester.startGesture(
      tester.getCenter(row(name)),
      kind: PointerDeviceKind.mouse,
      buttons: kPrimaryButton,
    );
    for (var step = 1; step <= 10; step++) {
      await gesture.moveBy(Offset(0, dy / 10));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await gesture.up();
    await tester.pumpAndSettle();
  }

  Future<void> pressMoveUp(WidgetTester tester) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
  }

  testWidgets('favourites follow their tag order', (tester) async {
    await pumpPage(tester);
    expect(shownOrder(tester), ['Alpha', 'Beta', 'Gamma', 'Delta']);
  });

  testWidgets('dragging a favourite to the top writes only its own order', (
    tester,
  ) async {
    await pumpPage(tester);
    await mouseDrag(tester, 'Gamma', -2.5 * rowHeight(tester));

    expect(shownOrder(tester), ['Gamma', 'Alpha', 'Beta', 'Delta']);
    expect(writtenOrders(), [
      [
        {'roomId': '!gamma:localhost', 'order': 0.1},
      ],
    ]);
  });

  testWidgets('the rooms a dragged favourite pushed aside stay where the '
      'drag left them when it is dropped', (tester) async {
    await pumpPage(tester);
    final gesture = await tester.startGesture(
      tester.getCenter(row('Gamma')),
      kind: PointerDeviceKind.mouse,
      buttons: kPrimaryButton,
    );
    for (var step = 1; step <= 10; step++) {
      await gesture.moveBy(Offset(0, -2.5 * rowHeight(tester) / 10));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pumpAndSettle();
    final pushedAside = {
      for (final name in ['Alpha', 'Beta']) name: tester.getCenter(row(name)),
    };

    await gesture.up();
    for (var frame = 0; frame < 60; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      for (final MapEntry(key: name, value: place) in pushedAside.entries) {
        expect(tester.getCenter(row(name)), place, reason: 'frame $frame');
      }
    }
    expect(shownOrder(tester), ['Gamma', 'Alpha', 'Beta', 'Delta']);
    expect(writtenOrders(), hasLength(1));
  });

  testWidgets('a favourite dropped among the other rooms stays the last '
      'favourite', (tester) async {
    await pumpPage(tester);
    await mouseDrag(tester, 'Alpha', 3.5 * rowHeight(tester));

    expect(shownOrder(tester), ['Beta', 'Gamma', 'Alpha', 'Delta']);
    expect(writtenOrders(), [
      [
        {'roomId': '!alpha:localhost', 'order': 0.8},
      ],
    ]);
  });

  testWidgets('a click still opens a favourite instead of dragging it', (
    tester,
  ) async {
    await pumpPage(tester);
    await tester.tap(row('Beta'), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(writtenOrders(), isEmpty);
    expect(find.byType(ChatRoomPage), findsOneWidget);
  });

  testWidgets('the dropped room stays until the write fails, then goes back', (
    tester,
  ) async {
    final gate = native.gates['set_room_favourite_orders'] = Completer<void>();
    native.responses['set_room_favourite_orders'] = _failure;
    await pumpPage(tester);
    await mouseDrag(tester, 'Gamma', -2.5 * rowHeight(tester));
    expect(shownOrder(tester), ['Gamma', 'Alpha', 'Beta', 'Delta']);

    gate.complete();
    await tester.pumpAndSettle();
    expect(shownOrder(tester), ['Alpha', 'Beta', 'Gamma', 'Delta']);
  });

  testWidgets('an order changed by another client moves the room', (
    tester,
  ) async {
    await pumpPage(tester);
    native.emitRoom(_room('Alpha', order: 0.9));
    await tester.pumpAndSettle();

    expect(shownOrder(tester), ['Beta', 'Gamma', 'Alpha', 'Delta']);
  });

  testWidgets('after a written order synced back, later remote changes show', (
    tester,
  ) async {
    await pumpPage(tester);
    await mouseDrag(tester, 'Gamma', -2.5 * rowHeight(tester));
    native.emitRoom(_room('Gamma', order: 0.1));
    await tester.pumpAndSettle();
    expect(shownOrder(tester), ['Gamma', 'Alpha', 'Beta', 'Delta']);

    native.emitRoom(_room('Gamma', order: 0.5));
    await tester.pumpAndSettle();
    expect(shownOrder(tester), ['Alpha', 'Beta', 'Gamma', 'Delta']);
  });

  testWidgets('Ctrl+Shift+arrow moves the focused favourite and keeps focus', (
    tester,
  ) async {
    await pumpPage(tester);
    Focus.of(tester.element(row('Beta'))).requestFocus();
    await tester.pump();
    await pressMoveUp(tester);

    expect(shownOrder(tester), ['Beta', 'Alpha', 'Gamma', 'Delta']);
    expect(writtenOrders(), [
      [
        {'roomId': '!beta:localhost', 'order': 0.1},
      ],
    ]);
    expect(Focus.of(tester.element(row('Beta'))).hasFocus, isTrue);
  });

  testWidgets('a focused favourite keeps focus when sync moves the rooms', (
    tester,
  ) async {
    await pumpPage(tester);
    Focus.of(tester.element(row('Beta'))).requestFocus();
    await tester.pump();

    native.emitRoom(_room('Alpha', order: 0.9));
    await tester.pumpAndSettle();
    expect(shownOrder(tester), ['Beta', 'Gamma', 'Alpha', 'Delta']);
    expect(Focus.of(tester.element(row('Beta'))).hasFocus, isTrue);

    native.emitRoom(_room('Beta', isPinned: false));
    await tester.pumpAndSettle();
    expect(Focus.of(tester.element(row('Beta'))).hasFocus, isTrue);
  });

  testWidgets('a focused favourite keeps focus when a failed move reverts', (
    tester,
  ) async {
    final gate = native.gates['set_room_favourite_orders'] = Completer<void>();
    native.responses['set_room_favourite_orders'] = _failure;
    await pumpPage(tester);
    Focus.of(tester.element(row('Beta'))).requestFocus();
    await tester.pump();
    await pressMoveUp(tester);
    expect(shownOrder(tester), ['Beta', 'Alpha', 'Gamma', 'Delta']);

    gate.complete();
    await tester.pumpAndSettle();
    expect(shownOrder(tester), ['Alpha', 'Beta', 'Gamma', 'Delta']);
    expect(Focus.of(tester.element(row('Beta'))).hasFocus, isTrue);
  });

  testWidgets('quick drags write one after another and the last one stays', (
    tester,
  ) async {
    final writes = <Completer<void>>[];
    native.responses['set_room_favourite_orders'] =
        (Map<String, Object?> args) {
          final written = Completer<void>();
          writes.add(written);
          return written.future;
        };
    await pumpPage(tester);
    final height = rowHeight(tester);
    await mouseDrag(tester, 'Gamma', -2.5 * height);
    expect(shownOrder(tester), ['Gamma', 'Alpha', 'Beta', 'Delta']);
    await mouseDrag(tester, 'Gamma', height);
    expect(shownOrder(tester), ['Alpha', 'Gamma', 'Beta', 'Delta']);
    expect(writtenOrders(), [
      [
        {'roomId': '!gamma:localhost', 'order': 0.1},
      ],
    ]);

    writes[0].complete();
    await tester.pumpAndSettle();
    expect(writtenOrders(), [
      [
        {'roomId': '!gamma:localhost', 'order': 0.1},
      ],
      [
        {'roomId': '!gamma:localhost', 'order': 0.30000000000000004},
      ],
    ]);
    writes[1].complete();
    await tester.pumpAndSettle();

    native.emitRoom(_room('Gamma', order: 0.1));
    await tester.pumpAndSettle();
    expect(shownOrder(tester), ['Alpha', 'Gamma', 'Beta', 'Delta']);
    native.emitRoom(_room('Gamma', order: 0.30000000000000004));
    await tester.pumpAndSettle();
    expect(shownOrder(tester), ['Alpha', 'Gamma', 'Beta', 'Delta']);
    expect(writtenOrders(), hasLength(2));
  });

  testWidgets('a cancelled drag lets sync move the rooms again', (
    tester,
  ) async {
    await pumpPage(tester);
    final gesture = await tester.startGesture(
      tester.getCenter(row('Gamma')),
      kind: PointerDeviceKind.mouse,
      buttons: kPrimaryButton,
    );
    for (var step = 1; step <= 5; step++) {
      await gesture.moveBy(const Offset(0, -10));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await gesture.cancel();
    await tester.pumpAndSettle();

    native.emitRoom(_room('Alpha', order: 0.9));
    await tester.pumpAndSettle();
    expect(shownOrder(tester), ['Beta', 'Gamma', 'Alpha', 'Delta']);
    expect(writtenOrders(), isEmpty);
  });

  testWidgets('a drag cut short by the list going away lets sync move the '
      'rooms again', (tester) async {
    await pumpPage(tester);
    final gesture = await tester.startGesture(
      tester.getCenter(row('Gamma')),
      kind: PointerDeviceKind.mouse,
      buttons: kPrimaryButton,
    );
    for (var step = 1; step <= 5; step++) {
      await gesture.moveBy(const Offset(0, -10));
      await tester.pump(const Duration(milliseconds: 16));
    }
    // A search lists the rooms without the reorderable favourites.
    await tester.enterText(find.byType(TextField), 'a');
    await tester.pumpAndSettle();
    await gesture.up();
    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();

    native.emitRoom(_room('Alpha', order: 0.9));
    await tester.pumpAndSettle();
    expect(shownOrder(tester), ['Beta', 'Gamma', 'Alpha', 'Delta']);
    expect(writtenOrders(), isEmpty);
  });

  testWidgets('screen readers can move favourites but no other room', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await pumpPage(tester);

    final moveDown = CustomSemanticsAction(label: 'Move down');
    SemanticsNode nodeOf(String name) => tester.getSemantics(row(name));
    bool offers(SemanticsNode node, CustomSemanticsAction action) {
      var current = node;
      while (true) {
        final data = current.getSemanticsData();
        if (data.customSemanticsActionIds?.contains(
              CustomSemanticsAction.getIdentifier(action),
            ) ??
            false) {
          return true;
        }
        final parent = current.parent;
        if (parent == null) return false;
        current = parent;
      }
    }

    expect(offers(nodeOf('Alpha'), moveDown), isTrue);
    expect(offers(nodeOf('Delta'), moveDown), isFalse);

    final alpha = _ancestorWith(nodeOf('Alpha'), moveDown);
    alpha.owner!.performAction(
      alpha.id,
      SemanticsAction.customAction,
      CustomSemanticsAction.getIdentifier(moveDown),
    );
    await tester.pumpAndSettle();
    expect(shownOrder(tester), ['Beta', 'Alpha', 'Gamma', 'Delta']);
    semantics.dispose();
  });

  testWidgets('a long press released in place opens the menu without a move', (
    tester,
  ) async {
    await pumpPage(tester);
    await tester.longPress(row('Beta'));
    await tester.pumpAndSettle();

    expect(find.text('Unpin'), findsOneWidget);
    expect(writtenOrders(), isEmpty);
    expect(shownOrder(tester), ['Alpha', 'Beta', 'Gamma', 'Delta']);
  });

  testWidgets('a long press lifts a favourite to drag it by touch', (
    tester,
  ) async {
    await pumpPage(tester);
    final height = rowHeight(tester);
    final gesture = await tester.startGesture(tester.getCenter(row('Alpha')));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    for (var step = 1; step <= 10; step++) {
      await gesture.moveBy(Offset(0, height / 10));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await gesture.up();
    await tester.pumpAndSettle();

    expect(find.text('Unpin'), findsNothing);
    expect(shownOrder(tester), ['Beta', 'Alpha', 'Gamma', 'Delta']);
    expect(writtenOrders(), [
      [
        {'roomId': '!alpha:localhost', 'order': 0.5},
      ],
    ]);
  });

  testWidgets('a search leaves favourites in place', (tester) async {
    await pumpPage(tester);
    await tester.enterText(find.byType(TextField), 'a');
    await tester.pumpAndSettle();
    await mouseDrag(tester, 'Gamma', -2.5 * rowHeight(tester));

    expect(writtenOrders(), isEmpty);
  });
}

SemanticsNode _ancestorWith(SemanticsNode node, CustomSemanticsAction action) {
  var current = node;
  while (!(current.getSemanticsData().customSemanticsActionIds?.contains(
        CustomSemanticsAction.getIdentifier(action),
      ) ??
      false)) {
    current = current.parent!;
  }
  return current;
}
