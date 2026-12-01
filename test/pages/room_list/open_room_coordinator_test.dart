import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_list/detail_pane_navigator.dart';
import 'package:meteor/pages/room_list/open_room_coordinator.dart';
import 'package:meteor/pages/room_list/room_list_model.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/widgets/back_scope.dart';

import '../../support/app_harness.dart';
import '../../support/builders.dart';
import '../../support/fake_native.dart';

const _twoPaneWidth = 1000.0;

String _id(String name) => '!$name:localhost';

Map<String, Object?> _room(
  String name, {
  int unreadCount = 0,
  bool isMarkedUnread = false,
  bool isInvited = false,
}) => roomJson(
  id: _id(name),
  name: name,
  unreadCount: unreadCount,
  isMarkedUnread: isMarkedUnread,
  isInvited: isInvited,
);

/// Stands in for a chat page: says which room it shows and what it was
/// opened with, and records the events it was asked to show.
class _RoomPage extends StatefulWidget {
  const _RoomPage({
    super.key,
    required this.room,
    this.initialJumpEventId,
    this.focusComposerOnOpen = false,
    this.onBack,
    this.onEnterTwoPane,
  });

  final RoomSummary room;
  final String? initialJumpEventId;
  final bool focusComposerOnOpen;
  final VoidCallback? onBack;
  final VoidCallback? onEnterTwoPane;

  @override
  State<_RoomPage> createState() => _RoomPageState();
}

class _RoomPageState extends State<_RoomPage>
    implements ChatRoomLinkTarget, ChatRoomShortcutTarget {
  final shownEvents = <String>[];
  late final openedWith =
      '${widget.initialJumpEventId ?? 'latest'}'
      '${widget.focusComposerOnOpen ? ', composer focused' : ''}';

  @override
  void showEvent(String eventId) => shownEvents.add(eventId);

  @override
  void focusComposer() {}

  @override
  void searchMessages() {}

  @override
  void replyToAdjacentMessage({required bool older}) {}

  @override
  Widget build(BuildContext context) {
    if (widget.onEnterTwoPane != null &&
        MediaQuery.widthOf(context) >= _twoPaneWidth &&
        ModalRoute.isCurrentOf(context) == true) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ModalRoute.of(context)?.isCurrent == true) {
          widget.onEnterTwoPane!();
        }
      });
    }
    return Material(
      child: Column(
        children: [
          Text('chat ${widget.room.name} at $openedWith'),
          if (widget.onBack != null)
            TextButton(onPressed: widget.onBack, child: const Text('back')),
        ],
      ),
    );
  }
}

/// A page that refuses to close until told to give in.
class _GuardedPage extends StatelessWidget {
  const _GuardedPage();

  @override
  Widget build(BuildContext context) => BackScope(
    canPop: false,
    onBack: () {},
    child: const Material(child: Text('unsaved work')),
  );
}

/// The least of a page that shows rooms through a coordinator: the list as
/// a line of text, the detail pane, and room routes over it.
class _Host extends StatefulWidget {
  const _Host({required this.pendingTarget, super.key});

  final ValueNotifier<NotificationTarget?> pendingTarget;

  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> implements OpenRoomHost {
  late final RoomListModel model = RoomListModel(
    commands: Hub,
    events: HubEvents,
  );
  late final OpenRoomCoordinator nav = OpenRoomCoordinator(
    host: this,
    rooms: model,
    ownMembershipChanges: HubEvents.ownMembershipChanged,
    setActiveRoom: activeRooms.add,
    pendingTarget: widget.pendingTarget,
  );
  final activeRooms = <String?>[];
  final focusedTiles = <String>[];
  final leaving = <String>{};

  @override
  bool hasHardwareKeyboard = false;

  @override
  void initState() {
    super.initState();
    model
      ..onWholeListTaken = nav.wholeListTaken
      ..onRoomChanged = nav.roomChanged
      ..addListener(_rebuild)
      ..start();
    nav.addListener(_rebuild);
  }

  void _rebuild() => setState(() {});

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    nav.followBreakpoint(isTwoPane: isWideEnoughForTwoPanes);
  }

  @override
  void dispose() {
    nav.dispose();
    model.dispose();
    super.dispose();
  }

  @override
  NavigatorState get navigator => Navigator.of(context);

  @override
  ModalRoute<Object?>? get route => ModalRoute.of(context);

  @override
  bool? get isRouteCurrent => ModalRoute.isCurrentOf(context);

  @override
  bool get isWideEnoughForTwoPanes =>
      MediaQuery.widthOf(context) >= _twoPaneWidth;

  @override
  bool isLeaving(String roomId) => leaving.contains(roomId);

  @override
  void focusRoomTile(String roomId) => focusedTiles.add(roomId);

  @override
  Route<void> buildRoomRoute(
    RoomSummary room, {
    required GlobalKey pageKey,
    required String? initialJumpEventId,
    required bool focusComposerOnOpen,
  }) => MaterialPageRoute<void>(
    builder: (routeContext) => _RoomPage(
      key: pageKey,
      room: room,
      initialJumpEventId: initialJumpEventId,
      focusComposerOnOpen: focusComposerOnOpen,
      onBack: () => Navigator.of(routeContext).pop(),
      onEnterTwoPane: () => nav.moveRoomRouteToTwoPane(room.id, routeContext),
    ),
  );

  Widget _detailPane() {
    final room = nav.selectedRoom;
    return DetailPaneNavigator(
      navigatorKey: nav.detailNavigatorKey,
      onHistoryChanged: nav.onDetailPaneHistoryChanged,
      hasFocusableContent: room != null,
      child: room == null
          ? const Text('no chat')
          : _RoomPage(
              key: nav.detailPageKeyFor(room.id),
              room: room,
              initialJumpEventId: nav.takeLinkedEvent(room.id),
              focusComposerOnOpen: nav.takeFocusComposerOnOpen(room.id),
              onBack: nav.isTwoPane! ? null : nav.closeRoomInPlace,
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    const list = Material(child: Text('the list'));
    if (nav.isTwoPane!) {
      return Row(
        children: [
          const Expanded(child: list),
          Expanded(child: _detailPane()),
        ],
      );
    }
    return nav.showsDetailPaneInPlaceOfList ? _detailPane() : list;
  }
}

void main() {
  late FakeNative native;
  late ValueNotifier<NotificationTarget?> pendingTarget;
  final hostKey = GlobalKey<_HostState>();

  setUp(() {
    native = FakeNative(
      rooms: [_room('a'), _room('b'), _room('c'), _room('i', isInvited: true)],
    );
    MeteorNative.instanceForTesting = native;
    pendingTarget = ValueNotifier(null);
  });
  tearDown(() {
    MeteorNative.instanceForTesting = null;
    pendingTarget.dispose();
  });

  Future<_HostState> pumpHost(
    WidgetTester tester, {
    required double width,
  }) async {
    await pumpApp(
      tester,
      _Host(key: hostKey, pendingTarget: pendingTarget),
      viewSize: Size(width, 800),
    );
    await tester.pumpAndSettle();
    return hostKey.currentState!;
  }

  Future<void> setWidth(WidgetTester tester, double width) async {
    tester.view.physicalSize = Size(width, 800);
    await tester.pumpAndSettle();
  }

  RoomSummary room(_HostState host, String name) => host.model.find(_id(name))!;

  _RoomPageState page(WidgetTester tester, String name) => tester
      .element(find.textContaining('chat $name at', skipOffstage: false))
      .findAncestorStateOfType<_RoomPageState>()!;

  Future<void> pushOverList(WidgetTester tester, Widget pageWidget) async {
    hostKey.currentState!.navigator.push(
      MaterialPageRoute<void>(builder: (_) => pageWidget),
    );
    await tester.pumpAndSettle();
  }

  group('beside the list', () {
    testWidgets('a room opens in the pane, reads as read and is the active '
        'one', (tester) async {
      native.emitRoom(_room('a', unreadCount: 3, isMarkedUnread: true));
      final host = await pumpHost(tester, width: 1200);

      host.nav.open(room(host, 'a'), isTwoPane: true);
      await tester.pumpAndSettle();

      expect(find.text('the list'), findsOneWidget);
      expect(find.text('chat a at latest'), findsOneWidget);
      expect(host.nav.selectedRoomId, _id('a'));
      expect(host.model.find(_id('a'))!.isUnread, isFalse);
      expect(host.activeRooms.last, _id('a'));
      expect(native.argsOf('set_room_marked_unread'), [
        {'roomId': _id('a'), 'unread': false},
      ]);
      expect(host.nav.shownChatRoomInPane, same(page(tester, 'a')));
    });

    testWidgets('the composer takes the keyboard only where there is one, '
        'and only for the page made then', (tester) async {
      final host = await pumpHost(tester, width: 1200);

      host.nav.open(room(host, 'a'), isTwoPane: true);
      await tester.pumpAndSettle();
      expect(find.text('chat a at latest'), findsOneWidget);

      host.hasHardwareKeyboard = true;
      host.nav.open(room(host, 'b'), isTwoPane: true);
      await tester.pumpAndSettle();
      expect(find.text('chat b at latest, composer focused'), findsOneWidget);

      host.hasHardwareKeyboard = false;
      host.nav.open(room(host, 'a'), isTwoPane: true);
      await tester.pumpAndSettle();
      host.nav.open(room(host, 'b'), isTwoPane: true);
      await tester.pumpAndSettle();
      expect(find.text('chat b at latest'), findsOneWidget);
    });

    testWidgets('switching closes the pages open in the pane first, and is '
        'dropped when one refuses', (tester) async {
      final host = await pumpHost(tester, width: 1200);
      host.nav.open(room(host, 'a'), isTwoPane: true);
      await tester.pumpAndSettle();
      host.nav.pageNavigator().push(
        MaterialPageRoute<void>(builder: (_) => const Text('details')),
      );
      await tester.pumpAndSettle();
      expect(host.nav.detailPaneHasPages, isTrue);
      expect(host.nav.detailPaneHandlesBack, isTrue);
      expect(host.nav.shownChatRoomInPane, isNull);

      await tester.runAsync(() => host.nav.switchToRoom(room(host, 'b')));
      await tester.pumpAndSettle();

      expect(find.text('details'), findsNothing);
      expect(find.text('chat b at latest'), findsOneWidget);
      expect(host.nav.detailPaneHandlesBack, isFalse);

      host.nav.pageNavigator().push(
        MaterialPageRoute<void>(builder: (_) => const _GuardedPage()),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => host.nav.switchToRoom(room(host, 'c'), focusComposer: true),
      );
      await tester.pumpAndSettle();

      expect(find.text('unsaved work'), findsOneWidget);
      expect(host.nav.selectedRoomId, _id('b'));
      host.nav.detailNavigator!.pop();
      await tester.pumpAndSettle();
      host.nav.open(room(host, 'c'), isTwoPane: true);
      await tester.pumpAndSettle();
      expect(
        find.text('chat c at latest'),
        findsOneWidget,
        reason: 'the dropped switch left no request for the composer behind',
      );
    });

    testWidgets('a link to the open room keeps its page, which shows the '
        'event, and closes what covers it', (tester) async {
      final host = await pumpHost(tester, width: 1200);
      host.nav.open(room(host, 'a'), isTwoPane: true);
      await tester.pumpAndSettle();
      final shown = page(tester, 'a');
      host.nav.pageNavigator().push(
        MaterialPageRoute<void>(builder: (_) => const Text('details')),
      );
      await tester.pumpAndSettle();

      host.nav.showLinkedRoom(room(host, 'a'), eventId: r'$event');
      await tester.pumpAndSettle();

      expect(find.text('details'), findsNothing);
      expect(page(tester, 'a'), same(shown));
      expect(shown.shownEvents, [r'$event']);
    });

    testWidgets('a link to another room opens it at the event, which the '
        'next room opened no longer starts at', (tester) async {
      final host = await pumpHost(tester, width: 1200);
      host.nav.open(room(host, 'a'), isTwoPane: true);
      await tester.pumpAndSettle();

      host.nav.showLinkedRoom(room(host, 'b'), eventId: r'$event');
      await tester.pumpAndSettle();
      expect(find.text(r'chat b at $event'), findsOneWidget);

      host.nav.open(room(host, 'a'), isTwoPane: true);
      await tester.pumpAndSettle();
      host.nav.open(room(host, 'b'), isTwoPane: true);
      await tester.pumpAndSettle();
      expect(find.text('chat b at latest'), findsOneWidget);
    });

    testWidgets('the open room goes with a list that no longer has it', (
      tester,
    ) async {
      final host = await pumpHost(tester, width: 1200);
      host.nav.open(room(host, 'a'), isTwoPane: true);
      await tester.pumpAndSettle();

      native.emitRooms([_room('b'), _room('c')], wholeList: true);
      await tester.pumpAndSettle();

      expect(host.nav.selectedRoomId, isNull);
      expect(find.text('no chat'), findsOneWidget);
      expect(host.activeRooms.last, isNull);
      expect(host.model.openRoomId, isNull);
    });

    testWidgets('a room left elsewhere keeps its page open, one left here '
        'does not', (tester) async {
      final host = await pumpHost(tester, width: 1200);
      host.nav.open(room(host, 'a'), isTwoPane: true);
      await tester.pumpAndSettle();

      native.emit('own_membership_changed', {
        'roomId': _id('a'),
        'membership': SpaceRoomMembership.left.name,
      });
      await tester.pumpAndSettle();
      native.emitRooms([_room('b'), _room('c')], wholeList: true);
      await tester.pumpAndSettle();

      expect(host.nav.selectedRoomId, _id('a'));
      expect(find.text('chat a at latest'), findsOneWidget);

      host.nav.open(room(host, 'b'), isTwoPane: true);
      await tester.pumpAndSettle();
      host.leaving.add(_id('b'));
      native.emit('own_membership_changed', {
        'roomId': _id('b'),
        'membership': SpaceRoomMembership.left.name,
      });
      await tester.pumpAndSettle();
      expect(host.nav.roomLeft(_id('c')), isFalse);
      expect(host.nav.roomLeft(_id('b')), isTrue);
      await tester.pumpAndSettle();

      expect(host.nav.selectedRoomId, isNull);
      expect(find.text('no chat'), findsOneWidget);
    });
  });

  group('over the list', () {
    testWidgets('a room opens as a route, and going back closes it', (
      tester,
    ) async {
      final host = await pumpHost(tester, width: 500);

      host.nav.open(room(host, 'a'), isTwoPane: false);
      await tester.pumpAndSettle();

      expect(find.text('the list'), findsNothing);
      expect(find.text('chat a at latest'), findsOneWidget);
      expect(host.nav.showsDetailPaneInPlaceOfList, isFalse);

      await tester.tap(find.text('back'));
      await tester.pumpAndSettle();

      expect(find.text('the list'), findsOneWidget);
      expect(host.nav.selectedRoomId, isNull);
      expect(host.activeRooms, [_id('a'), null]);
      expect(host.model.openRoomId, isNull);
    });

    testWidgets('the system going back closes it the same way', (tester) async {
      final host = await pumpHost(tester, width: 500);
      host.nav.open(room(host, 'a'), isTwoPane: false);
      await tester.pumpAndSettle();

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(find.text('the list'), findsOneWidget);
      expect(host.nav.selectedRoomId, isNull);
    });

    testWidgets('another room opens once the route of the open one is '
        'gone, with the pages over it', (tester) async {
      final host = await pumpHost(tester, width: 500);
      host.nav.open(room(host, 'a'), isTwoPane: false);
      await tester.pumpAndSettle();
      await pushOverList(tester, const Material(child: Text('details')));

      await tester.runAsync(
        () => host.nav.switchToRoom(room(host, 'b'), focusComposer: true),
      );
      await tester.pumpAndSettle();

      expect(find.text('details'), findsNothing);
      expect(find.textContaining('chat a'), findsNothing);
      expect(find.text('chat b at latest, composer focused'), findsOneWidget);
      expect(host.nav.selectedRoomId, _id('b'));
      expect(host.nav.recentRoomIds, [_id('b'), _id('a')]);
    });

    testWidgets('a page that refuses to close keeps the room and drops the '
        'switch for good', (tester) async {
      final host = await pumpHost(tester, width: 500);
      host.nav.open(room(host, 'a'), isTwoPane: false);
      await tester.pumpAndSettle();
      await pushOverList(tester, const _GuardedPage());

      await tester.runAsync(
        () => host.nav.switchToRoom(room(host, 'b'), focusComposer: true),
      );
      await tester.pumpAndSettle();

      expect(find.text('unsaved work'), findsOneWidget);
      expect(host.nav.selectedRoomId, _id('a'));

      host.navigator.pop();
      await tester.pumpAndSettle();
      await tester.tap(find.text('back'));
      await tester.pumpAndSettle();

      expect(
        find.text('the list'),
        findsOneWidget,
        reason: 'the room dropped does not open once the route is gone',
      );
      host.nav.open(room(host, 'b'), isTwoPane: false);
      await tester.pumpAndSettle();
      expect(find.text('chat b at latest'), findsOneWidget);
    });

    testWidgets('a link to the open room shows the event on its page; one '
        'to another room opens that at the event', (tester) async {
      final host = await pumpHost(tester, width: 500);
      host.nav.open(room(host, 'a'), isTwoPane: false);
      await tester.pumpAndSettle();
      final shown = page(tester, 'a');
      await pushOverList(tester, const Material(child: Text('details')));

      host.nav.showLinkedRoom(room(host, 'a'), eventId: r'$one');
      await tester.pumpAndSettle();

      expect(find.text('details'), findsNothing);
      expect(shown.shownEvents, [r'$one']);

      host.nav.showLinkedRoom(room(host, 'b'), eventId: r'$two');
      await tester.pumpAndSettle();

      expect(find.text(r'chat b at $two'), findsOneWidget);
      expect(host.nav.selectedRoomId, _id('b'));
    });
  });

  group('across the breakpoint', () {
    testWidgets('a window growing wide moves the open room from its route '
        'into the pane and keeps it selected', (tester) async {
      final host = await pumpHost(tester, width: 500);
      host.nav.open(room(host, 'a'), isTwoPane: false);
      await tester.pumpAndSettle();

      await setWidth(tester, 1200);

      expect(find.text('the list'), findsOneWidget);
      expect(find.text('chat a at latest'), findsOneWidget);
      expect(find.text('back'), findsNothing);
      expect(host.nav.selectedRoomId, _id('a'));
      expect(host.activeRooms.last, _id('a'));
    });

    testWidgets('a window growing narrow keeps the open room in place of '
        'the list, with the page it had, until it is closed', (tester) async {
      final host = await pumpHost(tester, width: 1200);
      host.nav.open(room(host, 'a'), isTwoPane: true);
      await tester.pumpAndSettle();
      final shown = page(tester, 'a');

      await setWidth(tester, 500);

      expect(host.nav.showsDetailPaneInPlaceOfList, isTrue);
      expect(find.text('the list'), findsNothing);
      expect(page(tester, 'a'), same(shown));

      await tester.tap(find.text('back'));
      await tester.pumpAndSettle();

      expect(find.text('the list'), findsOneWidget);
      expect(host.nav.selectedRoomId, isNull);
      expect(host.focusedTiles, [_id('a')]);
      expect(host.activeRooms.last, isNull);
    });

    testWidgets('a narrow window without a room goes back to the list', (
      tester,
    ) async {
      final host = await pumpHost(tester, width: 1200);

      await setWidth(tester, 500);

      expect(host.nav.showsDetailPaneInPlaceOfList, isFalse);
      expect(find.text('the list'), findsOneWidget);
    });

    testWidgets('pages open in the pane keep it in place of the list until '
        'the last one closed', (tester) async {
      final host = await pumpHost(tester, width: 1200);
      host.nav.pageNavigator().push(
        MaterialPageRoute<void>(builder: (_) => const Text('settings')),
      );
      await tester.pumpAndSettle();

      await setWidth(tester, 500);
      expect(find.text('settings'), findsOneWidget);
      expect(host.nav.showsDetailPaneInPlaceOfList, isTrue);

      host.nav.detailNavigator!.pop();
      await tester.pumpAndSettle();

      expect(host.nav.showsDetailPaneInPlaceOfList, isFalse);
      expect(find.text('the list'), findsOneWidget);
    });

    testWidgets('a page opens in the pane only while it is beside the list', (
      tester,
    ) async {
      final host = await pumpHost(tester, width: 1200);
      expect(host.nav.pageNavigator(), same(host.nav.detailNavigator));
      expect(host.nav.callScreenNavigator(), same(host.nav.detailNavigator));

      await setWidth(tester, 500);

      expect(host.nav.pageNavigator(), same(host.navigator));
      expect(host.nav.callScreenNavigator(), isNull);
    });
  });

  group('a room just created or joined', () {
    testWidgets('opens once the list has it', (tester) async {
      final host = await pumpHost(tester, width: 1200);

      host.nav.openOnceListed(_id('new'));
      await tester.pumpAndSettle();
      expect(host.nav.selectedRoomId, isNull);

      native.emitRooms([_room('a'), _room('new')], wholeList: true);
      await tester.pumpAndSettle();

      expect(find.text('chat new at latest'), findsOneWidget);
    });

    testWidgets('opens at once when the list has it but told of no event '
        'yet', (tester) async {
      final host = await pumpHost(tester, width: 1200);
      native.setRooms([_room('a'), _room('new')]);

      host.nav.openOnceListed(_id('new'));
      await tester.pumpAndSettle();

      expect(find.text('chat new at latest'), findsOneWidget);
    });

    testWidgets('stays closed when the user opened another room meanwhile', (
      tester,
    ) async {
      final host = await pumpHost(tester, width: 1200);
      host.nav.openOnceListed(_id('new'));
      host.nav.open(room(host, 'a'), isTwoPane: true);
      await tester.pumpAndSettle();

      native.emitRooms([_room('a'), _room('new')], wholeList: true);
      await tester.pumpAndSettle();
      native.emitRooms([_room('a'), _room('new'), _room('b')], wholeList: true);
      await tester.pumpAndSettle();

      expect(host.nav.selectedRoomId, _id('a'));
    });
  });

  group('a notification', () {
    testWidgets('opens its room at its event once the list knows the room', (
      tester,
    ) async {
      final host = await pumpHost(tester, width: 500);

      pendingTarget.value = NotificationTarget(
        roomId: _id('late'),
        eventId: r'$event',
      );
      await tester.pumpAndSettle();
      expect(host.nav.selectedRoomId, isNull);
      expect(pendingTarget.value, isNotNull);

      native.emitRooms([_room('a'), _room('late')], wholeList: true);
      await tester.pumpAndSettle();

      expect(find.text(r'chat late at $event'), findsOneWidget);
      expect(pendingTarget.value, isNull);
    });

    testWidgets('of an invite stays with the list and closes what covers it', (
      tester,
    ) async {
      final host = await pumpHost(tester, width: 500);
      host.nav.open(room(host, 'a'), isTwoPane: false);
      await tester.pumpAndSettle();

      pendingTarget.value = NotificationTarget(roomId: _id('i'));
      await tester.pumpAndSettle();

      expect(find.text('the list'), findsOneWidget);
      expect(pendingTarget.value, isNull);
    });

    testWidgets('for the room open as a route shows the event on its page', (
      tester,
    ) async {
      final host = await pumpHost(tester, width: 500);
      host.nav.open(room(host, 'a'), isTwoPane: false);
      await tester.pumpAndSettle();

      pendingTarget.value = NotificationTarget(
        roomId: _id('a'),
        eventId: r'$event',
      );
      await tester.pumpAndSettle();

      expect(page(tester, 'a').shownEvents, [r'$event']);
      expect(host.activeRooms.last, _id('a'));
    });

    testWidgets('for the room in the pane closes the pages over it unless '
        'one refuses', (tester) async {
      final host = await pumpHost(tester, width: 1200);
      host.nav.open(room(host, 'a'), isTwoPane: true);
      await tester.pumpAndSettle();
      host.nav.pageNavigator().push(
        MaterialPageRoute<void>(builder: (_) => const Text('details')),
      );
      await tester.pumpAndSettle();

      await tester.runAsync(() async {
        pendingTarget.value = NotificationTarget(
          roomId: _id('a'),
          eventId: r'$one',
        );
        await Future<void>.delayed(Duration.zero);
      });
      await tester.pumpAndSettle();

      expect(find.text('details'), findsNothing);
      expect(page(tester, 'a').shownEvents, [r'$one']);

      host.nav.pageNavigator().push(
        MaterialPageRoute<void>(builder: (_) => const _GuardedPage()),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        pendingTarget.value = NotificationTarget(
          roomId: _id('a'),
          eventId: r'$two',
        );
        await Future<void>.delayed(Duration.zero);
      });
      await tester.pumpAndSettle();

      expect(find.text('unsaved work'), findsOneWidget);
      expect(
        tester
            .state<_RoomPageState>(find.byType(_RoomPage, skipOffstage: false))
            .shownEvents,
        [r'$one'],
      );
    });

    testWidgets('gives way to a room the user opens while it waits', (
      tester,
    ) async {
      final host = await pumpHost(tester, width: 1200);
      pendingTarget.value = NotificationTarget(roomId: _id('late'));
      await tester.pumpAndSettle();

      host.nav.open(room(host, 'a'), isTwoPane: true);
      await tester.pumpAndSettle();

      expect(pendingTarget.value, isNull);
    });
  });

  testWidgets('the rooms opened last are remembered, the latest first, up '
      'to twenty', (tester) async {
    native.setRooms([
      for (var index = 0; index < 25; index++) _room('r$index'),
    ]);
    final host = await pumpHost(tester, width: 1200);

    for (var index = 0; index < 25; index++) {
      host.nav.open(room(host, 'r$index'), isTwoPane: true);
    }
    host.nav.open(room(host, 'r10'), isTwoPane: true);
    await tester.pumpAndSettle();

    expect(host.nav.recentRoomIds, hasLength(20));
    expect(host.nav.recentRoomIds.take(3), [
      _id('r10'),
      _id('r24'),
      _id('r23'),
    ]);
    expect(host.nav.recentRoomIds.last, _id('r5'));
  });
}
