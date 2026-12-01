import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/knock_requests.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_list/room_list_model.dart';
import 'package:meteor/pages/room_list/selected_room_key.dart';
import 'package:meteor/services/notification_target.dart';

/// What [OpenRoomCoordinator] asks of the page it opens rooms for: where the
/// page is in the app's navigation, how wide the window is right now, and
/// the route a room's page takes over the list.
abstract interface class OpenRoomHost {
  bool get mounted;

  /// The navigator the page is in.
  NavigatorState get navigator;

  /// The page's own route in [navigator].
  ModalRoute<Object?>? get route;

  /// Whether [route] is on top; null without a route.
  bool? get isRouteCurrent;

  /// Whether the window has room for a chat beside the list, as of now
  /// rather than as of the last build.
  bool get isWideEnoughForTwoPanes;

  /// Whether typing needs no keyboard on the screen, which would cover a
  /// room each time one is only looked into.
  bool get hasHardwareKeyboard;

  /// The route that shows [room] over the list, its page under [pageKey].
  Route<void> buildRoomRoute(
    RoomSummary room, {
    required GlobalKey pageKey,
    required String? initialJumpEventId,
    required bool focusComposerOnOpen,
  });

  /// Whether the user is leaving [roomId] from this app right now.
  bool isLeaving(String roomId);

  /// The list took the place of [roomId]'s chat, which held the focus.
  void focusRoomTile(String roomId);
}

/// Which room is open and where: beside the list in the detail pane, or as
/// a route over the list where the window has one pane. Every way to open a
/// room ends up here: a tap, the room switcher and its shortcuts, a Matrix
/// link, a notification, a share, a room just created or joined.
///
/// The selection outlives the way it is shown, so that resizing across the
/// breakpoint moves the open room between the pane and a route without
/// closing it. A route is a real one, which Android's predictive back pops
/// like any other; this class hears of that only once it is gone.
///
/// Pages above a room are closed one at a time through `maybePop`, so that
/// one guarding unsaved work can refuse, which drops whatever asked for
/// another room.
class OpenRoomCoordinator extends ChangeNotifier {
  OpenRoomCoordinator({
    required this._host,
    required this._rooms,
    required Stream<OwnMembershipChange> ownMembershipChanges,
    required this._setActiveRoom,
    this._pendingTarget,
  }) {
    _ownMembership = ownMembershipChanges.listen(_onOwnMembershipChanged);
    _pendingTarget?.addListener(handlePendingTarget);
  }

  static const int _maxRecentRoomCount = 20;

  final OpenRoomHost _host;
  final RoomListModel _rooms;

  /// Tells notifications which room is on screen, so that it raises none.
  final void Function(String? roomId) _setActiveRoom;

  /// The room a tapped notification asks for, until it was opened.
  final ValueNotifier<NotificationTarget?>? _pendingTarget;
  late final StreamSubscription<OwnMembershipChange> _ownMembership;

  final List<String> _recentRoomIds = [];
  String? _selectedRoomId;

  /// The open room's last summary once the user is no longer in it, so its
  /// page stays open and says why instead of vanishing with the room.
  RoomSummary? _selectedRoomNoLongerJoined;
  String? _focusComposerOnOpenRoomId;
  RoomSummary? _roomToOpenAfterRouteClose;

  /// A room just created or joined, to open once the room list has it unless
  /// the user picked another room in the meantime.
  ({String roomId, String? selectedWhenAsked})? _roomToOpenOnceListed;
  String? _activeRoomRouteId;
  GlobalKey? _activeRoomRouteKey;
  Route<void>? _activeRoomRoute;

  /// The event a room opened from a link shows first, until its page is
  /// built.
  ({String roomId, String eventId})? _linkedEvent;
  String? _roomRoutePopKeepsSelectionId;
  bool? _isTwoPane;

  /// Whether a single pane shows the detail pane in place of the list, as it
  /// does after collapsing from two panes with a room or a page open there.
  bool _showDetailPaneInSinglePane = false;
  bool _detailPaneHandlesBack = false;
  final SelectedRoomKey _detailPageKey = SelectedRoomKey();

  /// The key of the detail pane's navigator, which goes along from one
  /// layout to the next with the pages open in it.
  final GlobalKey<NavigatorState> detailNavigatorKey = GlobalKey();

  @override
  void dispose() {
    _pendingTarget?.removeListener(handlePendingTarget);
    _setActiveRoom(null);
    unawaited(_ownMembership.cancel());
    super.dispose();
  }

  /// The rooms opened last, the latest first.
  List<String> get recentRoomIds => _recentRoomIds;

  String? get selectedRoomId => _selectedRoomId;

  RoomSummary? get selectedRoom {
    final selectedRoomId = _selectedRoomId;
    if (selectedRoomId == null) {
      return null;
    }
    if (_rooms.find(selectedRoomId) case final room?) {
      return room;
    }
    if (_selectedRoomNoLongerJoined case final room?
        when room.id == selectedRoomId) {
      return room;
    }
    return null;
  }

  /// Whether the layout has the detail pane beside the list; null before
  /// the first [followBreakpoint].
  bool? get isTwoPane => _isTwoPane;

  /// Whether a single pane shows the detail pane rather than the list.
  bool get showsDetailPaneInPlaceOfList =>
      _showDetailPaneInSinglePane && _activeRoomRouteId == null;

  /// Whether the detail pane wants back for itself: to close a page, or
  /// because the page it shows asks for it.
  bool get detailPaneHandlesBack => _detailPaneHandlesBack;

  NavigatorState? get detailNavigator => detailNavigatorKey.currentState;

  bool get detailPaneHasPages => detailNavigator?.canPop() ?? false;

  /// The key of [roomId]'s page in the detail pane, the same across layouts
  /// so that the page keeps its state when the layout changes.
  GlobalKey detailPageKeyFor(String roomId) => _detailPageKey.keyFor(roomId);

  /// The chat in the detail pane while nothing covers it.
  ChatRoomShortcutTarget? get shownChatRoomInPane {
    final roomId = _selectedRoomId;
    if (roomId == null || detailPaneHasPages) {
      return null;
    }
    return switch (_detailPageKey.keyOf(roomId)?.currentState) {
      final ChatRoomShortcutTarget target => target,
      _ => null,
    };
  }

  /// Follows the layout the window's width asks for. Collapsing to a single
  /// pane keeps the selected room on screen instead of dropping back to the
  /// list. Called while the page builds, so it tells no listener.
  void followBreakpoint({required bool isTwoPane}) {
    final wasTwoPane = _isTwoPane;
    if (wasTwoPane == isTwoPane) {
      return;
    }
    _isTwoPane = isTwoPane;
    _showDetailPaneInSinglePane =
        !isTwoPane &&
        wasTwoPane == true &&
        (_selectedRoomId != null || detailPaneHasPages);
  }

  /// The call screen opens in the detail pane while it is next to the list.
  NavigatorState? callScreenNavigator() =>
      _isTwoPane == true && _host.isRouteCurrent != false
      ? detailNavigator
      : null;

  /// The navigator for a page opened from the list: the detail pane's, while
  /// it is next to the list, so that the list stays in view.
  NavigatorState pageNavigator() {
    if (_isTwoPane == true && _host.isRouteCurrent != false) {
      final detailNavigator = this.detailNavigator;
      if (detailNavigator != null) {
        return detailNavigator;
      }
    }
    return _host.navigator;
  }

  /// Pages opened or closed in the detail pane.
  void onDetailPaneHistoryChanged(bool handlesBack) {
    if (!_host.mounted) {
      return;
    }
    _detailPaneHandlesBack = handlesBack;
    // The pane stood in for the list only to keep its pages open.
    if (_isTwoPane == false && selectedRoom == null && !detailPaneHasPages) {
      _showDetailPaneInSinglePane = false;
    }
    notifyListeners();
  }

  /// Closes the pages open in the detail pane one at a time through
  /// `maybePop`, like [switchToRoom] does with those over a room; false if
  /// one refused to close.
  Future<bool> _closeDetailPanePages() async {
    while (_host.mounted) {
      final navigator = detailNavigator;
      if (navigator == null || !navigator.canPop()) {
        return true;
      }
      late final Route<dynamic> topRoute;
      navigator.popUntil((route) {
        topRoute = route;
        return true;
      });
      await navigator.maybePop();
      if (topRoute.isActive) {
        return false;
      }
    }
    return false;
  }

  /// Closes the pages open in the detail pane outright, as [popToRoomList]
  /// does with those over the room list.
  void _popDetailPanePages() {
    detailNavigator?.popUntil((route) => route.isFirst);
  }

  /// A room left in this app closes its page; one left elsewhere keeps it.
  void _onOwnMembershipChanged(OwnMembershipChange change) {
    if (change.roomId != _selectedRoomId ||
        change.membership == SpaceRoomMembership.joined ||
        _host.isLeaving(change.roomId)) {
      return;
    }
    _selectedRoomNoLongerJoined = selectedRoom;
  }

  /// The room list told of every room: the room that was open is gone with
  /// it unless its page stays open to say why, and a room that was waiting
  /// to be listed may be there now.
  void wholeListTaken() {
    final selectedRoomId = _selectedRoomId;
    if (selectedRoomId != null &&
        _selectedRoomNoLongerJoined?.id != selectedRoomId &&
        _rooms.find(selectedRoomId) == null) {
      _selectedRoomId = null;
      _showDetailPaneInSinglePane = false;
      notifyListeners();
      _rooms.markClosed();
      _setActiveRoom(null);
    }
    _openRoomOnceListed();
    handlePendingTargetAfterFrame();
  }

  /// A room reads differently, which may be the one a notification waits
  /// for.
  void roomChanged(RoomSummary room) {
    if (_pendingTarget?.value?.roomId == room.id) {
      handlePendingTargetAfterFrame();
    }
  }

  /// Leaving [roomId] succeeded; true if it was the open room, which is
  /// closed.
  bool roomLeft(String roomId) {
    if (_selectedRoomId != roomId) {
      return false;
    }
    _selectedRoomId = null;
    _showDetailPaneInSinglePane = false;
    notifyListeners();
    _rooms.markClosed();
    _setActiveRoom(null);
    return true;
  }

  /// Opens [room] in place of whatever room is showing. A single-pane room
  /// route is closed first, so its close handler opens [room] once it is gone
  /// instead of the new selection being stranded behind it.
  ///
  /// Pages above the room are closed one at a time through `maybePop`, so a
  /// page guarding unsaved work (an image editor, a send in progress) can
  /// refuse; the switch is then dropped rather than discarding that work.
  ///
  /// With [focusComposer] the keyboard goes on to the room's composer.
  Future<void> switchToRoom(
    RoomSummary room, {
    bool focusComposer = false,
  }) async {
    if (focusComposer) {
      _focusComposerOnOpenRoomId = room.id;
    }
    if (_activeRoomRouteId != null) {
      _roomToOpenAfterRouteClose = room;
      final navigator = _host.navigator;
      final roomListRoute = _host.route;
      while (_host.mounted &&
          identical(_roomToOpenAfterRouteClose, room) &&
          roomListRoute != null &&
          !roomListRoute.isCurrent) {
        late final Route<dynamic> topRoute;
        navigator.popUntil((route) {
          topRoute = route;
          return true;
        });
        await navigator.maybePop();
        if (topRoute.isActive) {
          if (identical(_roomToOpenAfterRouteClose, room)) {
            _roomToOpenAfterRouteClose = null;
            _focusComposerOnOpenRoomId = null;
          }
          return;
        }
      }
      return;
    }
    if (detailPaneHasPages && !await _closeDetailPanePages()) {
      if (_focusComposerOnOpenRoomId == room.id) {
        _focusComposerOnOpenRoomId = null;
      }
      return;
    }
    if (!_host.mounted) {
      return;
    }
    _showDetailPaneInSinglePane = false;
    open(room, isTwoPane: _host.isWideEnoughForTwoPanes);
  }

  /// Selects [room] and shows it: beside the list when [isTwoPane], else as
  /// a route over it. Whoever calls made sure nothing is in the way; see
  /// [switchToRoom].
  void open(RoomSummary room, {required bool isTwoPane}) {
    // Whatever was still waiting for its room must not pull the user away
    // from the one chosen now.
    _pendingTarget?.value = null;
    _recentRoomIds
      ..remove(room.id)
      ..insert(0, room.id);
    if (_recentRoomIds.length > _maxRecentRoomCount) {
      _recentRoomIds.removeLast();
    }
    final wasMarkedUnread = (_rooms.find(room.id) ?? room).isMarkedUnread;
    // Beside the list the keyboard goes on to the room it opened. Where
    // typing brings up a keyboard on the screen, that would cover the room
    // each time one is only looked into.
    if (isTwoPane && _host.hasHardwareKeyboard) {
      _focusComposerOnOpenRoomId = room.id;
    }
    _selectedRoomId = room.id;
    _selectedRoomNoLongerJoined = null;
    notifyListeners();
    _rooms.markOpened(room.id);
    _setActiveRoom(room.id);
    if (wasMarkedUnread) {
      unawaited(_rooms.clearMarkedUnread(room.id));
    }

    if (isTwoPane) {
      return;
    }

    _pushRoomRoute(room);
  }

  /// Closes whatever was opened on top of the page, including a chat route,
  /// so that what a link leads to shows right away.
  void popToRoomList() {
    final ownRoute = _host.route;
    if (ownRoute != null) {
      _host.navigator.popUntil((route) => route == ownRoute);
    }
    _popDetailPanePages();
  }

  /// Shows [room], scrolled to [eventId] if given. A room that is open
  /// already keeps its page, which jumps to the event. With [focusComposer]
  /// a page made for the room takes the keyboard to its composer.
  void showLinkedRoom(
    RoomSummary room, {
    String? eventId,
    bool focusComposer = false,
  }) {
    if (focusComposer) {
      _focusComposerOnOpenRoomId = room.id;
    }
    final navigator = _host.navigator;
    final shownPage = _shownChatRoomPage(room.id);
    if (shownPage != null) {
      final pageRoute = _activeRoomRouteId == room.id
          ? _activeRoomRoute
          : _host.route;
      navigator.popUntil((route) => route == pageRoute);
      _popDetailPanePages();
      if (eventId != null) {
        shownPage.showEvent(eventId);
      }
      return;
    }

    _linkedEvent = eventId == null ? null : (roomId: room.id, eventId: eventId);
    if (_activeRoomRouteId != null) {
      // The room opens once the current chat route has closed.
      _roomToOpenAfterRouteClose = room;
      popToRoomList();
      return;
    }
    popToRoomList();
    _showDetailPaneInSinglePane = false;
    open(room, isTwoPane: _host.isWideEnoughForTwoPanes);
  }

  ChatRoomLinkTarget? _shownChatRoomPage(String roomId) {
    if (_selectedRoomId != roomId) {
      return null;
    }
    final key = _activeRoomRouteId == roomId
        ? _activeRoomRouteKey
        : _detailPageKey.keyOf(roomId);
    return switch (key?.currentState) {
      final ChatRoomLinkTarget page => page,
      _ => null,
    };
  }

  /// The event to show first when the page for [roomId] is built now.
  /// Pages read it once, when they are created, so it is dropped after this
  /// frame.
  String? takeLinkedEvent(String roomId) {
    final linkedEvent = _linkedEvent;
    if (linkedEvent == null || linkedEvent.roomId != roomId) {
      return null;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (identical(_linkedEvent, linkedEvent)) {
        _linkedEvent = null;
      }
    });
    return linkedEvent.eventId;
  }

  /// Whether the page for [roomId] created now should focus its composer.
  /// Only a page opened beside the list on a desktop or by the room switcher
  /// does, so like [takeLinkedEvent] the request is dropped after this
  /// frame; rooms opened later over the list leave the focus where it is.
  bool takeFocusComposerOnOpen(String roomId) {
    if (_focusComposerOnOpenRoomId != roomId) {
      return false;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_focusComposerOnOpenRoomId == roomId) {
        _focusComposerOnOpenRoomId = null;
      }
    });
    return true;
  }

  /// Goes back from the room a single pane shows in place of the list.
  void closeRoomInPlace() {
    final closedRoomId = _selectedRoomId;
    _selectedRoomId = null;
    _showDetailPaneInSinglePane = false;
    notifyListeners();
    _rooms.markClosed();
    _setActiveRoom(null);
    if (closedRoomId != null) {
      _host.focusRoomTile(closedRoomId);
    }
  }

  void handlePendingTargetAfterFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_host.mounted) {
        handlePendingTarget();
      }
    });
  }

  /// Opens the room a tapped notification asks for, once the list knows it.
  void handlePendingTarget() {
    final target = _pendingTarget?.value;
    if (target == null || !_host.mounted) {
      return;
    }
    final roomId = target.roomId;

    // A push can arrive before sync tells about the room. Until then it is
    // unknown whether this is a chat or an invite, so the request stays, and
    // the next update of the list answers it.
    final room = _rooms.find(roomId) ?? _rooms.findServerRoom(roomId);
    if (room == null) {
      return;
    }

    _pendingTarget?.value = null;

    if (room.isInvited) {
      // An invite has no chat to show and nothing could be sent from it: it
      // is accepted or declined in the list.
      popToRoomList();
      return;
    }

    final isTwoPane = _host.isWideEnoughForTwoPanes;
    final eventId = target.eventId;
    _linkedEvent = eventId == null ? null : (roomId: roomId, eventId: eventId);
    if (_selectedRoomId == roomId) {
      _setActiveRoom(roomId);
      if (_activeRoomRouteId == null &&
          (isTwoPane || _showDetailPaneInSinglePane)) {
        unawaited(_revealRoomInDetailPane(roomId, eventId));
      } else if (_activeRoomRouteId == null) {
        _pushRoomRoute(room);
      } else if (eventId != null) {
        _linkedEvent = null;
        _shownChatRoomPage(roomId)?.showEvent(eventId);
      }
      return;
    }

    unawaited(switchToRoom(room));
  }

  /// Brings the chat in the detail pane back into view, closing the pages
  /// open over it the way [switchToRoom] does, so one guarding unsaved work
  /// can refuse.
  Future<void> _revealRoomInDetailPane(String roomId, String? eventId) async {
    _linkedEvent = null;
    if (detailPaneHasPages && !await _closeDetailPanePages()) {
      return;
    }
    if (!_host.mounted || eventId == null) {
      return;
    }
    _shownChatRoomPage(roomId)?.showEvent(eventId);
  }

  void _pushRoomRoute(RoomSummary room) {
    if (_activeRoomRouteId != null) {
      return;
    }

    _activeRoomRouteId = room.id;
    // A fresh key per push: while switching rooms the closing route is still
    // animating out when the next one is pushed.
    final pageKey = _activeRoomRouteKey = GlobalKey();
    final route = _activeRoomRoute = _host.buildRoomRoute(
      room,
      pageKey: pageKey,
      initialJumpEventId: takeLinkedEvent(room.id),
      focusComposerOnOpen: takeFocusComposerOnOpen(room.id),
    );
    unawaited(
      _host.navigator.push(route).then((_) => _handleRoomRouteClosed(room.id)),
    );
  }

  /// The window grew wide enough for two panes while [roomId]'s route was
  /// on top: the route goes, and the room stays selected for the pane.
  void moveRoomRouteToTwoPane(String roomId, BuildContext routeContext) {
    _roomRoutePopKeepsSelectionId = roomId;
    Navigator.of(routeContext).pop();
  }

  void _handleRoomRouteClosed(String roomId) {
    if (_activeRoomRouteId == roomId) {
      _activeRoomRouteId = null;
      _activeRoomRouteKey = null;
      _activeRoomRoute = null;
    }

    final roomToOpen = _roomToOpenAfterRouteClose;
    if (roomToOpen != null) {
      _roomToOpenAfterRouteClose = null;
      if (_host.mounted) {
        open(roomToOpen, isTwoPane: _host.isWideEnoughForTwoPanes);
      }
      return;
    }

    final shouldKeepSelection = _roomRoutePopKeepsSelectionId == roomId;
    if (shouldKeepSelection) {
      _roomRoutePopKeepsSelectionId = null;
    }

    if (!_host.mounted || shouldKeepSelection || _selectedRoomId != roomId) {
      return;
    }

    _selectedRoomId = null;
    _showDetailPaneInSinglePane = false;
    notifyListeners();
    _rooms.markClosed();
    _setActiveRoom(null);
  }

  /// Opens a room the user has just created or joined as soon as the room
  /// list has it, which may be only with a later update of the list.
  void openOnceListed(String roomId) {
    _roomToOpenOnceListed = (
      roomId: roomId,
      selectedWhenAsked: _selectedRoomId,
    );
    _rooms.refresh();
  }

  void _openRoomOnceListed() {
    final pending = _roomToOpenOnceListed;
    if (pending == null) {
      return;
    }
    if (_selectedRoomId != pending.selectedWhenAsked) {
      _roomToOpenOnceListed = null;
      return;
    }
    final room = _rooms.find(pending.roomId);
    if (room == null) {
      return;
    }
    _roomToOpenOnceListed = null;
    unawaited(switchToRoom(room));
  }
}
