import 'dart:async';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/interrupted_room_folder_save.dart';
import 'package:meteor/models/knock_requests.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/call/call_mini_bar.dart';
import 'package:meteor/pages/call/call_button.dart';
import 'package:meteor/pages/call/call_scope.dart';
import 'package:meteor/pages/calls/calls_pane.dart';
import 'package:meteor/pages/calls/start_call_page.dart';
import 'package:meteor/pages/chat_room/audio/message_audio.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/timeline/chat_timeline.dart';
import 'package:meteor/pages/new_chat/discover_page.dart';
import 'package:meteor/pages/new_chat/new_direct_chat_page.dart';
import 'package:meteor/pages/new_chat/new_room_page.dart';
import 'package:meteor/pages/room_link_sheet.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/pages/share_target_page.dart';
import 'package:meteor/pages/spaces/spaces_pane.dart';
import 'package:meteor/pages/user_profile_page.dart';
import 'package:meteor/services/incoming_shares.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/one_at_a_time.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/pages/room_list/detail_pane_navigator.dart';
import 'package:meteor/pages/room_list/favourite_order.dart';
import 'package:meteor/pages/room_list/optimistic_room_field.dart';
import 'package:meteor/pages/room_list/room_folder_editor_page.dart';
import 'package:meteor/pages/global_search_page.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/pages/room_list/room_folders.dart';
import 'package:meteor/pages/room_list/room_folders_dialog.dart';
import 'package:meteor/pages/room_list/room_list_filter.dart';
import 'package:meteor/pages/room_list/room_navigation.dart';
import 'package:meteor/pages/room_list/room_row_motion.dart';
import 'package:meteor/pages/room_list/room_search_bar.dart';
import 'package:meteor/pages/room_list/room_switcher.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/pages/room_list/selected_room_key.dart';
import 'package:meteor/pages/room_list/sync_status_title.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/shortcuts/shortcuts_help_dialog.dart';
import 'package:meteor/widgets/account_switcher.dart';
import 'package:meteor/widgets/add_menu_button.dart';
import 'package:meteor/widgets/decline_invite_dialog.dart';
import 'package:meteor/pages/invite_preview_sheet.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/fab_clearance.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/motion_presence.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor/widgets/status_view.dart';
import 'package:meteor/widgets/transfers_button.dart';
import 'package:meteor/widgets/veil_transition.dart';
import 'package:meteor/widgets/back_scope.dart';

/// The main room list entry page with responsive single-pane and two-pane modes.
///
/// This page keeps two-pane selection state locally while using real navigation
/// routes for narrow-screen chat pages. That lets Android predictive back pop a
/// chat route normally, while resize transitions can still restore the selected
/// room inside the two-pane layout.
///
/// While shown, it opens the links [MatrixLinkRouter] routes, and asks
/// where to send what other apps share, which [shares] holds.
class RoomListPage extends StatefulWidget {
  const RoomListPage({
    this.pendingNotificationTarget,
    this.timelineFactory = NativeTimeline.new,
    this.shares,
    super.key,
  });

  final ValueNotifier<NotificationTarget?>? pendingNotificationTarget;
  final ChatTimelineFactory timelineFactory;

  /// [IncomingShares.instance] unless a test passes its own.
  final IncomingShares? shares;

  @override
  State<RoomListPage> createState() => _RoomListPageState();
}

class _RoomListPageState extends State<RoomListPage>
    with SingleTickerProviderStateMixin
    implements MatrixLinkHandler {
  static const int _leftPaneFlex = 32;
  static const int _rightPaneFlex = 68;
  static const ScrollPhysics _roomListScrollPhysics = BouncingScrollPhysics(
    parent: AlwaysScrollableScrollPhysics(),
  );
  static const int _maxRecentRoomCount = 20;
  static const Duration _searchDebounce = Duration(milliseconds: 250);

  final GlobalKey<SpacesPaneState> _spacesPaneKey = GlobalKey();
  final GlobalKey<AddMenuButtonState> _newChatButtonKey = GlobalKey();
  late final ScrollController _roomListScrollController;
  late final StreamSubscription _roomListSubscription;
  late final StreamSubscription _roomSummaryUpdateSubscription;
  late final StreamSubscription<OwnMembershipChange> _ownMembershipSubscription;
  late final StreamSubscription<int> _callLogSubscription;

  /// The missed calls the user has not seen, which badge the calls.
  int _unseenMissedCalls = 0;
  List<RoomSummary> _serverRooms = [];
  List<RoomSummary> _rooms = [];
  List<RoomSummary> _filteredRooms = [];
  List<RoomSummary>? _sortedRoomsSource;
  List<RoomSummary> _sortedRooms = const [];
  final Set<String> _pendingInviteRoomIds = <String>{};

  /// Listenable so the single-pane room route, built once by its route,
  /// shows the pending state too.
  final ValueNotifier<Set<String>> _pendingLeaveRoomIds = ValueNotifier(
    const {},
  );
  final Map<String, Route<Object?>> _leaveRoomRoutesToPop = {};
  final PageCommands _tagWrites = PageCommands();

  /// One field for pinning and low priority, as a room has at most one of
  /// them: the menu's two entries are two ways of toggling it.
  late final OptimisticRoomField<RoomPriority> _priority = OptimisticRoomField(
    read: (room) => room.priority,
    apply: (room, priority) => room.copyWith(
      isPinned: priority == RoomPriority.favourite,
      isLowPriority: priority == RoomPriority.lowPriority,
    ),
    toggled: (priority) => priority == RoomPriority.favourite
        ? RoomPriority.normal
        : RoomPriority.favourite,
    write: (roomId, priority) => _tagWrites.run(
      (cancellation) =>
          Hub.setRoomPriority(roomId, priority, cancellation: cancellation),
    ),
    failureMessage: (l10n, priority) => priority == RoomPriority.lowPriority
        ? l10n.roomListLowPriorityFailed
        : l10n.roomListPinFailed,
  );
  final OptimisticRoomField<bool> _direct = OptimisticRoomField(
    read: (room) => room.isDirect,
    apply: (room, isDirect) => room.copyWith(isDirect: isDirect),
    toggled: (isDirect) => !isDirect,
    write: Hub.setRoomDirect,
    failureMessage: (l10n, _) => l10n.roomListDirectFlagFailed,
  );

  /// Muting from the list only quiets a room to mentions; silencing it fully
  /// is a deliberate choice left to the room details page.
  final OptimisticRoomField<RoomNotificationMode> _notificationMode =
      OptimisticRoomField(
        read: (room) => room.notificationMode,
        apply: (room, mode) => room.copyWith(notificationMode: mode),
        toggled: (mode) => mode == RoomNotificationMode.allMessages
            ? RoomNotificationMode.mentionsOnly
            : RoomNotificationMode.allMessages,
        write: Hub.setRoomNotificationMode,
        failureMessage: (l10n, _) => l10n.roomNotificationModeSaveFailed,
      );

  /// Only flips the room's own mark; its unread counts and read receipts stay
  /// as they are.
  final OptimisticRoomField<bool> _markedUnread = OptimisticRoomField(
    read: (room) => room.isMarkedUnread,
    apply: (room, isMarkedUnread) =>
        room.copyWith(isMarkedUnread: isMarkedUnread),
    toggled: (isMarkedUnread) => !isMarkedUnread,
    write: Hub.setRoomMarkedUnread,
    failureMessage: (l10n, _) => l10n.roomListMarkUnreadFailed,
    isSyncedOnAnswer: true,
  );
  late final List<OptimisticRoomField<Object>> _optimisticFields = [
    _priority,
    _direct,
    _notificationMode,
    _markedUnread,
  ];
  late final FavouriteOrderWrites _favouriteOrders = FavouriteOrderWrites(
    write: (orders) => _tagWrites.run(
      (cancellation) =>
          Hub.setRoomFavouriteOrders(orders, cancellation: cancellation),
    ),
    onWritten: _handleFavouriteOrdersWritten,
  );

  /// The rows as they were when a favourite was lifted, shown until it is
  /// dropped so that sync cannot move the rows its indices refer to.
  List<RoomSummary>? _roomsWhileDragging;
  int? _dragStartIndex;
  int _favouriteDrag = 0;
  int _favouriteDragShown = 0;
  final RoomRowMotion _rowMotion = RoomRowMotion();

  /// What changed while the app could not be seen is simply there when it
  /// shows again.
  late final AppLifecycleListener _rowMotionLifecycle;
  final RoomFolderEdits _folderEdits = RoomFolderEdits();
  final SelectedRoomKey _responsiveChatRoomKey = SelectedRoomKey();
  final Map<String, FocusNode> _roomTileFocusNodes = <String, FocusNode>{};
  final TextEditingController _searchController = TextEditingController();
  Timer? _searchDebounceTimer;
  String _searchQuery = '';
  Set<RoomListFilter> _filters = const {};

  /// The custom folder chosen to narrow the list along with [_filters].
  String? _folder;
  final _folderEditor = OneAtATime();
  List<RoomSummary>? _foldersSource;
  List<RoomFolder> _folders = const [];
  List<RoomSummary>? _filterCountsSource;
  String? _filterCountsQuery;
  Map<RoomListFilter, int> _filterCounts = const {};
  List<RoomSummary>? _waitingChatsSource;
  int _waitingChats = 0;
  final List<String> _recentRoomIds = [];
  String? _selectedRoomId;

  /// The open room's last summary once the user is no longer in it, so its
  /// page stays open and says why instead of vanishing with the room.
  RoomSummary? _selectedRoomNoLongerJoined;
  String? _focusComposerOnOpenRoomId;
  bool _isSharePickerOpen = false;

  IncomingShares get _shares => widget.shares ?? IncomingShares.instance;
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
  final GlobalKey<NavigatorState> _detailNavigatorKey = GlobalKey();
  bool _detailPaneHandlesBack = false;
  bool _isLoading = true;
  _RoomListSection _shownSection = _RoomListSection.chats;

  /// Brings in the section switched to as Material's top level destinations
  /// do, fading it through from the ground instead of sliding.
  late final AnimationController _sectionFade = AnimationController(
    vsync: this,
    value: 1,
  );
  late final CurvedAnimation _sectionShown = CurvedAnimation(
    parent: _sectionFade,
    curve: Motion.enter,
  );
  var _callsShown = false;

  /// Whether calls are on, which the calls section is there for.
  var _offersCalls = false;
  NotificationCoordinator? _notificationCoordinator;

  @override
  void initState() {
    super.initState();
    _roomListScrollController = ScrollController();
    widget.pendingNotificationTarget?.addListener(_handlePendingOpenRoom);
    _searchController.addListener(_onSearchTextChanged);
    _roomListSubscription = HubEvents.roomList.listen(_applyServerRooms);
    _rowMotionLifecycle = AppLifecycleListener(onShow: _showRowsInPlace);
    _roomSummaryUpdateSubscription = HubEvents.roomSummary.listen((room) {
      if (!mounted) {
        return;
      }
      _applyRoomSummaryUpdate(room);
    });
    _ownMembershipSubscription = HubEvents.ownMembershipChanged.listen(
      _onOwnMembershipChanged,
    );
    _callLogSubscription = HubEvents.callLogChanged.listen(
      _onUnseenMissedCalls,
    );
    unawaited(_loadUnseenMissedCalls());
    final rooms = Hub.roomList();
    if (rooms != null) {
      _takeServerRooms(rooms);
      _handlePendingOpenRoomAfterFrame();
    }
    // Links and shares waiting for a session open once the page can
    // navigate.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        MatrixLinkRouter.instance.attach(this);
        _shares.pending.addListener(_handlePendingShare);
        _handlePendingShare();
      }
    });
  }

  /// Takes the room list as it is now, which the room list events may not
  /// have told of yet.
  void _refreshRoomList() {
    final rooms = Hub.roomList();
    if (rooms != null) {
      _applyServerRooms(rooms);
    }
  }

  void _applyServerRooms(List<RoomSummary> serverRooms) {
    if (!mounted) {
      return;
    }

    setState(() => _takeServerRooms(serverRooms));
    _openRoomOnceListed();
    _handlePendingOpenRoomAfterFrame();
  }

  void _takeServerRooms(List<RoomSummary> serverRooms) {
    _isLoading = false;
    _serverRooms = serverRooms;
    _removeSyncedOverrides(serverRooms);
    _reapplyRoomOverrides();
    if (_selectedRoomId != null &&
        _selectedRoomNoLongerJoined?.id != _selectedRoomId &&
        !_rooms.any((room) => room.id == _selectedRoomId)) {
      _selectedRoomId = null;
      _showDetailPaneInSinglePane = false;
      _notificationCoordinator?.setActiveRoom(null);
    }
  }

  void _handlePendingOpenRoomAfterFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _handlePendingOpenRoom();
      }
    });
  }

  /// A room left in this app closes its page; one left elsewhere keeps it.
  void _onOwnMembershipChanged(OwnMembershipChange change) {
    if (change.roomId != _selectedRoomId ||
        change.membership == SpaceRoomMembership.joined ||
        _pendingLeaveRoomIds.value.contains(change.roomId)) {
      return;
    }
    _selectedRoomNoLongerJoined = _selectedRoom;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final callScope = CallScope.maybeOf(context);
    _offersCalls = callScope?.offersCalls ?? false;
    if (!_offersCalls && _shownSection == _RoomListSection.calls) {
      _shownSection = _RoomListSection.chats;
    }
    final callPlacement = callScope?.placement;
    if (callPlacement != _callPlacement) {
      _callPlacement?.detach(_callScreenNavigator);
      _callPlacement = callPlacement?..attach(_callScreenNavigator);
    }
    _notificationCoordinator = NotificationCoordinatorScope.of(context);
    _notificationCoordinator?.setActiveRoom(_selectedRoomId);
    _followBreakpoint(MediaQuery.widthOf(context) >= kTwoPaneBreakpoint);
    if (Motion.of(context).isReduced) {
      _sectionFade.value = 1;
    }
  }

  _RoomListSection get _section => _shownSection;

  set _section(_RoomListSection section) {
    if (section == _shownSection) {
      return;
    }
    _shownSection = section;
    final duration = Motion.of(context).short4;
    if (duration == Duration.zero) {
      _sectionFade.value = 1;
    } else {
      _sectionFade
        ..duration = duration
        ..forward(from: 0);
    }
  }

  /// Collapsing to a single pane keeps the selected room on screen instead
  /// of dropping back to the list.
  void _followBreakpoint(bool isTwoPane) {
    final wasTwoPane = _isTwoPane;
    if (wasTwoPane == isTwoPane) {
      return;
    }
    _isTwoPane = isTwoPane;
    _showDetailPaneInSinglePane =
        !isTwoPane &&
        wasTwoPane == true &&
        (_selectedRoomId != null || _detailPaneHasPages);
  }

  NavigatorState? get _detailNavigator => _detailNavigatorKey.currentState;

  CallScreenPlacement? _callPlacement;

  /// The call screen opens in the detail pane while it is next to the list.
  NavigatorState? _callScreenNavigator() =>
      _isTwoPane == true && ModalRoute.isCurrentOf(context) != false
      ? _detailNavigator
      : null;

  bool get _detailPaneHasPages => _detailNavigator?.canPop() ?? false;

  void _onDetailPaneHistoryChanged(bool handlesBack) {
    if (!mounted) {
      return;
    }
    setState(() {
      _detailPaneHandlesBack = handlesBack;
      // The pane stood in for the list only to keep its pages open.
      if (_isTwoPane == false &&
          _selectedRoom == null &&
          !_detailPaneHasPages) {
        _showDetailPaneInSinglePane = false;
      }
    });
  }

  /// The navigator for a page opened from the list: the detail pane's, while
  /// it is next to the list, so that the list stays in view.
  NavigatorState _pageNavigator() {
    if (_isTwoPane == true && ModalRoute.isCurrentOf(context) != false) {
      final detailNavigator = _detailNavigator;
      if (detailNavigator != null) {
        return detailNavigator;
      }
    }
    return Navigator.of(context);
  }

  /// Closes the pages open in the detail pane one at a time through
  /// `maybePop`, like [_switchToRoom] does with those over a room; false if
  /// one refused to close.
  Future<bool> _closeDetailPanePages() async {
    while (mounted) {
      final navigator = _detailNavigator;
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

  /// Closes the pages open in the detail pane outright, as [_popToRoomList]
  /// does with those over the room list.
  void _popDetailPanePages() {
    _detailNavigator?.popUntil((route) => route.isFirst);
  }

  @override
  void dispose() {
    _sectionShown.dispose();
    _sectionFade.dispose();
    _rowMotionLifecycle.dispose();
    _callPlacement?.detach(_callScreenNavigator);
    _tagWrites.cancelAll();
    MatrixLinkRouter.instance.detach(this);
    _shares.pending.removeListener(_handlePendingShare);
    widget.pendingNotificationTarget?.removeListener(_handlePendingOpenRoom);
    _notificationCoordinator?.setActiveRoom(null);
    _roomSummaryUpdateSubscription.cancel();
    _ownMembershipSubscription.cancel();
    _callLogSubscription.cancel();
    _roomListSubscription.cancel();
    _roomListScrollController.dispose();
    _searchDebounceTimer?.cancel();
    _searchController.dispose();
    _pendingLeaveRoomIds.dispose();
    super.dispose();
  }

  RoomSummary? get _selectedRoom {
    if (_selectedRoomId == null) {
      return null;
    }

    for (final room in _rooms) {
      if (room.id == _selectedRoomId) {
        return room;
      }
    }
    if (_selectedRoomNoLongerJoined case final room?
        when room.id == _selectedRoomId) {
      return room;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return _ShortcutScope(
      actions: _shortcutActions,
      child: _isTwoPane! ? _buildTwoPaneLayout() : _buildSinglePaneLayout(),
    );
  }

  late final Map<Type, Action<Intent>> _shortcutActions = _chatShortcutActions(
    _shownChatRoom,
  );

  /// While focus is outside the chat room, e.g. in the room list's search
  /// field, room shortcuts are forwarded to [chatRoom].
  Map<Type, Action<Intent>> _chatShortcutActions(
    ChatRoomShortcutTarget? Function() chatRoom,
  ) {
    return {
      OpenRoomSwitcherIntent: AppShortcutAction<OpenRoomSwitcherIntent>(
        onInvoke: () => unawaited(_openRoomSwitcher()),
      ),
      ShowShortcutsHelpIntent: AppShortcutAction<ShowShortcutsHelpIntent>(
        onInvoke: () => unawaited(showShortcutsHelpDialog(context)),
      ),
      SearchRoomMessagesIntent: AppShortcutAction<SearchRoomMessagesIntent>(
        onInvoke: () => chatRoom()?.searchMessages(),
        enabledWhen: () => chatRoom() != null,
      ),
      SearchAllMessagesIntent: AppShortcutAction<SearchAllMessagesIntent>(
        onInvoke: () => unawaited(_openGlobalSearch('')),
      ),
      NewChatIntent: AppShortcutAction<NewChatIntent>(
        onInvoke: _openNewChatFromKeyboard,
      ),
      // Escape closes a page open in the detail pane before it goes back to
      // the room's composer.
      FocusComposerIntent: AppShortcutAction<FocusComposerIntent>(
        onInvoke: () {
          if (_detailPaneHasPages) {
            unawaited(_detailNavigator?.maybePop());
            return;
          }
          chatRoom()?.focusComposer();
        },
        enabledWhen: () => _detailPaneHasPages || chatRoom() != null,
      ),
      ReplyToAdjacentMessageIntent:
          AppShortcutAction<ReplyToAdjacentMessageIntent>.withIntent(
            onInvoke: (intent) =>
                chatRoom()?.replyToAdjacentMessage(older: intent.older),
            enabledWhen: () => chatRoom() != null,
          ),
      SwitchRoomIntent: AppShortcutAction<SwitchRoomIntent>.withIntent(
        onInvoke: _switchToAdjacentRoom,
      ),
    };
  }

  void _switchToAdjacentRoom(SwitchRoomIntent intent) {
    final room = adjacentRoom(
      shown: _sortedRoomsOf(_filteredRooms),
      order: [
        for (final room in _sortRooms(_rooms.where(_isListed).toList()))
          room.id,
      ],
      currentRoomId: _selectedRoomId,
      forward: intent.forward,
      unreadOnly: intent.unreadOnly,
    );
    if (room == null) {
      return;
    }
    _focusComposerOnOpenRoomId = room.id;
    unawaited(_switchToRoom(room));
  }

  ChatRoomShortcutTarget? _shownChatRoom() {
    final roomId = _selectedRoomId;
    if (roomId == null || _detailPaneHasPages) {
      return null;
    }
    return _shortcutTargetOf(_responsiveChatRoomKey.keyOf(roomId));
  }

  ChatRoomShortcutTarget? _shortcutTargetOf(GlobalKey? key) {
    return switch (key?.currentState) {
      final ChatRoomShortcutTarget target => target,
      _ => null,
    };
  }

  Future<void> _openRoomSwitcher() async {
    final room = await showRoomSwitcher(
      context,
      rooms: _sortedRoomsOf(_rooms.where(_isListed).toList()),
      recentRoomIds: _recentRoomIds,
      currentRoomId: _selectedRoomId,
    );
    if (room == null || !mounted) {
      return;
    }
    _focusComposerOnOpenRoomId = room.id;
    unawaited(_switchToRoom(room));
  }

  /// Opens [room] in place of whatever room is showing. A single-pane room
  /// route is closed first, so its close handler opens [room] once it is gone
  /// instead of the new selection being stranded behind it.
  ///
  /// Pages above the room are closed one at a time through `maybePop`, so a
  /// page guarding unsaved work (an image editor, a send in progress) can
  /// refuse; the switch is then dropped rather than discarding that work.
  Future<void> _switchToRoom(RoomSummary room) async {
    if (_activeRoomRouteId != null) {
      _roomToOpenAfterRouteClose = room;
      final navigator = Navigator.of(context);
      final roomListRoute = ModalRoute.of(context);
      while (mounted &&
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
    if (_detailPaneHasPages && !await _closeDetailPanePages()) {
      if (_focusComposerOnOpenRoomId == room.id) {
        _focusComposerOnOpenRoomId = null;
      }
      return;
    }
    if (!mounted) {
      return;
    }
    _showDetailPaneInSinglePane = false;
    _openRoom(
      room,
      isTwoPane: MediaQuery.widthOf(context) >= kTwoPaneBreakpoint,
    );
  }

  // ---------------------------------------------------------------------------
  // Single-pane layout: show the room list, or keep the active chat visible when
  // resizing from two-pane to single-pane.
  // ---------------------------------------------------------------------------

  Widget _buildSinglePaneLayout() {
    if (_showDetailPaneInSinglePane && _activeRoomRouteId == null) {
      return _buildSinglePaneDetail();
    }

    if (MediaQuery.widthOf(context) >= kMediumWidthBreakpoint) {
      return _buildMediumLayout();
    }
    return _buildSinglePaneList(hasRail: false);
  }

  Widget _buildSinglePaneDetail() {
    return BackScope(
      canPop: false,
      onBack: () {
        if (_detailPaneHandlesBack) {
          unawaited(_detailNavigator?.maybePop());
        } else {
          _closeSinglePaneInlineRoom();
        }
      },
      child: Column(
        children: [
          Expanded(child: _buildDetailPaneNavigator()),
          const CallMiniBarSlot(bottomSafeArea: true),
        ],
      ),
    );
  }

  /// A medium window has room for a navigation rail beside the list, but not
  /// yet for the room next to it.
  Widget _buildMediumLayout() {
    final colorScheme = Theme.of(context).colorScheme;

    return Material(
      color: colorScheme.surface,
      child: Row(
        children: [
          SafeArea(
            right: false,
            child: _buildNavigationRail(backgroundColor: colorScheme.surface),
          ),
          Expanded(child: _buildSinglePaneList(hasRail: true)),
        ],
      ),
    );
  }

  Widget _buildNavigationRail({required Color backgroundColor}) {
    final l10n = context.l10n;

    return NavigationRail(
      backgroundColor: backgroundColor,
      selectedIndex: _sections.indexOf(_section),
      onDestinationSelected: (index) => _selectSection(_sections[index]),
      labelType: NavigationRailLabelType.all,
      groupAlignment: -1,
      destinations: [
        NavigationRailDestination(
          icon: _ChatsIcon(waitingCount: _waitingChatsCount),
          selectedIcon: _ChatsIcon(
            waitingCount: _waitingChatsCount,
            isSelected: true,
          ),
          label: Text(l10n.roomListChats),
        ),
        NavigationRailDestination(
          icon: _SpacesIcon(inviteCount: _spaceInvites.length),
          selectedIcon: _SpacesIcon(
            inviteCount: _spaceInvites.length,
            isSelected: true,
          ),
          label: Text(l10n.roomListSpaces),
        ),
        if (_offersCalls)
          NavigationRailDestination(
            icon: _CallsIcon(unseenMissed: _unseenMissedCalls),
            selectedIcon: _CallsIcon(
              unseenMissed: _unseenMissedCalls,
              isSelected: true,
            ),
            label: Text(l10n.roomListCalls),
          ),
      ],
    );
  }

  Widget _buildSinglePaneList({required bool hasRail}) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    final isChats = _section == _RoomListSection.chats;
    final motion = Motion.of(context);

    return Scaffold(
      appBar: isChats
          ? _fadingInWithSection(
              AppBar(
                title: const SyncStatusTitle(),
                backgroundColor: colorScheme.surface,
                surfaceTintColor: Colors.transparent,
                scrolledUnderElevation: 0,
                actions: [
                  const TransfersButton(),
                  IconButton(
                    tooltip: l10n.globalSearchTitle,
                    icon: const Icon(Icons.manage_search),
                    onPressed: () => unawaited(_openGlobalSearch('')),
                  ),
                  IconButton(
                    tooltip: l10n.settingsTitle,
                    icon: const Icon(Icons.settings),
                    onPressed: _openSettings,
                  ),
                  AccountSwitcherButton(onManageAccount: _openSettings),
                  const SizedBox(width: 4),
                ],
              ),
            )
          : null,
      body: VeilTransition(
        shown: _sectionShown,
        color: colorScheme.surface,
        child: Column(
          children: [
            // The spaces section has no app bar to sit under.
            if (isChats) const VoicePlaybackBar(),
            Expanded(child: _buildSinglePaneSections(hasRail: hasRail)),
          ],
        ),
      ),
      floatingActionButton: hasRail
          ? null
          : MotionPresence(
              enter: motion.short3,
              exit: motion.short2,
              child: isChats
                  ? FloatingActionButton.extended(
                      heroTag: null,
                      onPressed: _openNewChatSheet,
                      icon: const Icon(Icons.add),
                      label: Text(l10n.roomListNewChat),
                    )
                  : null,
            ),
      bottomNavigationBar: hasRail
          ? const CallMiniBarSlot(bottomSafeArea: true)
          : _withCallMiniBar(
              NavigationBar(
                selectedIndex: _sections.indexOf(_section),
                onDestinationSelected: (index) =>
                    _selectSection(_sections[index]),
                destinations: [
                  NavigationDestination(
                    icon: _ChatsIcon(waitingCount: _waitingChatsCount),
                    selectedIcon: _ChatsIcon(
                      waitingCount: _waitingChatsCount,
                      isSelected: true,
                    ),
                    label: l10n.roomListChats,
                  ),
                  NavigationDestination(
                    icon: _SpacesIcon(inviteCount: _spaceInvites.length),
                    selectedIcon: _SpacesIcon(
                      inviteCount: _spaceInvites.length,
                      isSelected: true,
                    ),
                    label: l10n.roomListSpaces,
                  ),
                  if (_offersCalls)
                    NavigationDestination(
                      icon: _CallsIcon(unseenMissed: _unseenMissedCalls),
                      selectedIcon: _CallsIcon(
                        unseenMissed: _unseenMissedCalls,
                        isSelected: true,
                      ),
                      label: l10n.roomListCalls,
                    ),
                ],
              ),
            ),
    );
  }

  /// An app bar that comes with a section comes in with it.
  PreferredSizeWidget _fadingInWithSection(AppBar appBar) => PreferredSize(
    preferredSize: appBar.preferredSize,
    child: VeilTransition(
      shown: _sectionShown,
      color: appBar.backgroundColor!,
      child: appBar,
    ),
  );

  /// The bar of a minimized call floats above the navigation bar.
  Widget _withCallMiniBar(Widget navigationBar) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [const CallMiniBarSlot(), navigationBar],
  );

  Widget _buildSinglePaneSections({required bool hasRail}) {
    return IndexedStack(
      index: _section.index,
      children: [
        Column(
          children: [
            RoomSearchBar(
              controller: _searchController,
              action: hasRail ? _buildNewChatButton() : null,
            ),
            _buildFilterBar(),
            Expanded(child: _buildRoomListBody(isTwoPane: false)),
          ],
        ),
        SafeArea(
          bottom: false,
          child: _buildSpacesPane(isTwoPane: false, hasRail: hasRail),
        ),
        SafeArea(
          bottom: false,
          child: _buildCallsPane(isTwoPane: false, hasRail: hasRail),
        ),
      ],
    );
  }

  /// Beside a navigation rail the ways to start a chat open from the list
  /// they add to, where a narrow window has its floating button.
  Widget _buildNewChatButton() {
    final l10n = context.l10n;
    final platform = Theme.of(context).platform;

    return AddMenuButton(
      key: _newChatButtonKey,
      icon: Icons.edit_outlined,
      tooltip: isDesktopPlatform(platform)
          ? l10n.roomListNewChatTooltip(primaryShortcutLabel('N', platform))
          : l10n.roomListNewChat,
      dimension: RoomSearchBar.height,
      entries: [
        AddMenuEntry(
          icon: Icons.person_add_outlined,
          title: l10n.roomListDirectChat,
          subtitle: l10n.roomListDirectChatSubtitle,
          onSelected: () =>
              unawaited(_startNewChat(_NewChatAction.newDirectChat)),
        ),
        AddMenuEntry(
          icon: Icons.group_add_outlined,
          title: l10n.roomListNewRoom,
          subtitle: l10n.roomListNewRoomSubtitle,
          onSelected: () => unawaited(_startNewChat(_NewChatAction.newRoom)),
        ),
        AddMenuEntry(
          icon: Icons.explore_outlined,
          title: l10n.roomListDiscover,
          subtitle: l10n.roomListDiscoverSubtitle,
          onSelected: () => unawaited(_startNewChat(_NewChatAction.discover)),
        ),
      ],
    );
  }

  Widget _buildSpacesPane({required bool isTwoPane, required bool hasRail}) {
    return SpacesPane(
      key: _spacesPaneKey,
      spaceInvites: _spaceInvites,
      selectedRoomId: isTwoPane ? _selectedRoomId : null,
      isActive: _section == _RoomListSection.spaces,
      isTwoPane: isTwoPane,
      addsFromHeader: hasRail,
      onOpenRoom: _openSpaceRoom,
      onOpenSettings: _openSettings,
    );
  }

  Widget _buildCallsPane({required bool isTwoPane, required bool hasRail}) {
    // The call log loads once the calls are first shown, not with the app.
    if (!_callsShown || !_offersCalls) return const SizedBox.shrink();
    return CallsPane(
      roomOf: _findRoom,
      isTwoPane: isTwoPane,
      startsFromHeader: hasRail,
      onOpenCall: (entry) => _showLinkedRoom(
        _findRoom(entry.roomId) ??
            RoomSummary(id: entry.roomId, name: entry.roomId),
        eventId: entry.eventId,
      ),
      onOpenRoom: (roomId) => _showLinkedRoom(
        _findRoom(roomId) ?? RoomSummary(id: roomId, name: roomId),
      ),
      onStartCall: () => unawaited(_startCall()),
      onOpenSettings: _openSettings,
    );
  }

  Future<void> _startCall() async {
    final target = await _pageNavigator().push<CallTarget>(
      MaterialPageRoute(builder: (context) => StartCallPage(rooms: _rooms)),
    );
    if (!mounted || target == null) {
      return;
    }
    _refreshRoomList();
    await enterCall(context, target.roomId, video: target.video);
  }

  Future<void> _loadUnseenMissedCalls() async {
    try {
      _onUnseenMissedCalls(await Hub.unseenMissedCalls());
    } on HubException {
      // The next change of the call log tells the count again.
    }
  }

  /// Missed calls that come in while the calls are on screen are seen.
  void _onUnseenMissedCalls(int unseen) {
    if (!mounted) {
      return;
    }
    if (unseen > 0 && _section == _RoomListSection.calls) {
      unawaited(_markMissedCallsSeen());
    }
    setState(() => _unseenMissedCalls = unseen);
  }

  Future<void> _markMissedCallsSeen() async {
    try {
      await Hub.markMissedCallsSeen();
    } on HubException {
      // The badge stays until the calls are opened again.
    }
  }

  /// The sections the navigation offers, in its order.
  List<_RoomListSection> get _sections => [
    _RoomListSection.chats,
    _RoomListSection.spaces,
    if (_offersCalls) _RoomListSection.calls,
  ];

  void _selectSection(_RoomListSection section) {
    if (section == _RoomListSection.calls && _unseenMissedCalls > 0) {
      unawaited(_markMissedCallsSeen());
    }
    setState(() {
      _section = section;
      _callsShown |= section == _RoomListSection.calls;
    });
  }

  // ---------------------------------------------------------------------------
  // Two-pane layout: room list on the left, chat detail on the right.
  // ---------------------------------------------------------------------------

  Widget _buildTwoPaneLayout() {
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      backgroundColor: colorScheme.surfaceContainer,
      body: Row(
        children: [
          // Tab walks the panes as they are laid out, and inside the list
          // its rows from the top; reading order over everything at once
          // jumps between them, as the controls differ in height.
          FocusTraversalGroup(
            child: _buildNavigationRail(backgroundColor: Colors.transparent),
          ),
          Expanded(
            flex: _leftPaneFlex,
            child: FocusTraversalGroup(
              child: Column(
                children: [
                  Expanded(
                    child: VeilTransition(
                      shown: _sectionShown,
                      color: colorScheme.surfaceContainer,
                      child: IndexedStack(
                        index: _section.index,
                        children: [
                          Column(
                            children: [
                              // Lines the title up with the chat header inside the
                              // inset detail pane.
                              const SizedBox(height: 8),
                              FocusTraversalGroup(
                                child: _RoomListHeader(
                                  onSearchAllMessages: () =>
                                      unawaited(_openGlobalSearch('')),
                                  onOpenSettings: _openSettings,
                                ),
                              ),
                              if (_selectedRoom == null)
                                const VoicePlaybackBar(inset: true),
                              RoomSearchBar(
                                controller: _searchController,
                                action: _buildNewChatButton(),
                              ),
                              FocusTraversalGroup(child: _buildFilterBar()),
                              Expanded(
                                child: FocusTraversalGroup(
                                  child: _buildRoomListBody(isTwoPane: true),
                                ),
                              ),
                            ],
                          ),
                          _buildSpacesPane(isTwoPane: true, hasRail: true),
                          _buildCallsPane(isTwoPane: true, hasRail: true),
                        ],
                      ),
                    ),
                  ),
                  const CallMiniBarSlot(
                    padding: EdgeInsetsDirectional.fromSTEB(8, 4, 0, 8),
                    bottomSafeArea: true,
                  ),
                ],
              ),
            ),
          ),
          Expanded(
            flex: _rightPaneFlex,
            child: FocusTraversalGroup(
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(0, 8, 8, 8),
                child: Material(
                  color: colorScheme.surface,
                  clipBehavior: Clip.antiAlias,
                  shape: const RoundedRectangleBorder(
                    borderRadius: BorderRadius.all(Radius.circular(24)),
                  ),
                  child: BackScope(
                    canPop: !_detailPaneHandlesBack,
                    onBack: () => unawaited(_detailNavigator?.maybePop()),
                    child: _buildDetailPaneNavigator(),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDetailPaneNavigator() {
    return DetailPaneNavigator(
      navigatorKey: _detailNavigatorKey,
      onHistoryChanged: _onDetailPaneHistoryChanged,
      hasFocusableContent: _selectedRoom != null,
      child: _buildDetailPaneRoot(),
    );
  }

  /// The selected room, under whatever pages are open in the detail pane.
  Widget _buildDetailPaneRoot() {
    final selectedRoom = _selectedRoom;
    return DetailPaneContent(
      contentId: selectedRoom?.id,
      child: _buildDetailPaneContent(selectedRoom, isTwoPane: _isTwoPane!),
    );
  }

  Widget _buildDetailPaneContent(
    RoomSummary? selectedRoom, {
    required bool isTwoPane,
  }) {
    if (selectedRoom == null) {
      // A single pane shows the pane only while pages are open in it, and
      // goes back to the list once they are closed.
      return isTwoPane
          ? const _ChatPlaceholder()
          : ColoredBox(color: Theme.of(context).colorScheme.surface);
    }

    return ChatRoomPage(
      key: _responsiveChatRoomKey.keyFor(selectedRoom.id),
      roomId: selectedRoom.id,
      roomName: selectedRoom.name,
      initialJumpEventId: _linkedEventIn(selectedRoom.id),
      directUserId: selectedRoom.directUserId,
      directPartner: selectedRoom.directPartner,
      joinedMembersCount: selectedRoom.joinedMembersCount,
      successor: selectedRoom.successor,
      predecessor: selectedRoom.predecessor,
      unreadMentionsCount: selectedRoom.unreadMentionsCount,
      timelineFactory: widget.timelineFactory,
      shares: _shares,
      focusComposerOnOpen: _takeFocusComposerOnOpen(selectedRoom.id),
      onBack: isTwoPane ? null : _closeSinglePaneInlineRoom,
      onLeaveRoom: ({bool confirmed = false}) =>
          _leaveRoom(selectedRoom, confirmed: confirmed),
      isLeaveRoomPending: _pendingLeaveRoomIds.value.contains(selectedRoom.id),
    );
  }

  // ---------------------------------------------------------------------------
  // Shared helpers
  // ---------------------------------------------------------------------------

  Widget _buildFilterBar() {
    return RoomListFilterBar(
      selected: _filters,
      counts: _filterCountsOf(_rooms, _searchQuery),
      onToggled: _onFilterToggled,
      folders: _roomFolders,
      selectedFolder: _shownFolder,
      onFolderSelected: _onFolderSelected,
      onEditFolder: (name) => unawaited(_openFolderEditor(name)),
      onDeleteFolder: (name) => unawaited(_deleteFolder(name)),
      onNewFolder: () => unawaited(_openFolderEditor(null)),
    );
  }

  /// While the search bar holds a query, the list starts with the way to
  /// look for it in the messages too. Messages are searched on their own
  /// page rather than in the list: every keystroke here filters the rooms,
  /// and should not go to the homeserver as a search.
  Widget _buildRoomListBody({required bool isTwoPane}) {
    final content = LoadingTransition(
      child: _buildRoomListContent(isTwoPane: isTwoPane),
    );
    final query = _searchQuery.trim();
    return Column(
      children: [
        // Grows in with the first letter typed rather than pushing the
        // rooms down at once; later letters only change its text.
        MotionReveal(
          pace: RevealPace.strip,
          child: query.isEmpty || _isLoading
              ? null
              : _SearchMessagesEntry(
                  query: query,
                  onTap: () => unawaited(_openGlobalSearch(query)),
                ),
        ),
        Expanded(child: content),
      ],
    );
  }

  /// The button and the shortcut that open the search stay within reach
  /// while it is open in the detail pane, and must not open it once more.
  bool _isGlobalSearchOpen = false;

  Future<void> _openGlobalSearch(String query) async {
    if (_isGlobalSearchOpen) {
      return;
    }
    _isGlobalSearchOpen = true;
    final GlobalMessageSearchResult? found;
    try {
      found = await _pushGlobalSearch(query);
    } finally {
      _isGlobalSearchOpen = false;
    }
    if (!mounted || found == null) {
      return;
    }
    _showLinkedRoom(
      _findRoom(found.roomId) ??
          RoomSummary(id: found.roomId, name: found.roomId),
      eventId: found.message.id,
    );
  }

  Future<GlobalMessageSearchResult?> _pushGlobalSearch(String query) {
    return _pageNavigator().push<GlobalMessageSearchResult>(
      MaterialPageRoute(
        builder: (context) => GlobalSearchPage(
          initialQuery: query,
          roomOf: (roomId) {
            final room = _findRoom(roomId);
            return room == null
                ? null
                : (
                    name: room.name,
                    avatarUrl: room.avatarUrl,
                    isSpace: room.isSpace,
                  );
          },
        ),
      ),
    );
  }

  Widget _buildRoomListContent({required bool isTwoPane}) {
    if (_isLoading) {
      return const DelayedProgressIndicator();
    }

    final hasRooms = _rooms.any(_isListed);
    if (hasRooms && _filteredRooms.isNotEmpty) {
      return _buildRoomList(isTwoPane: isTwoPane);
    }

    _rowMotion.follow(
      const [],
      query: _searchQuery,
      motion: Motion.of(context),
    );
    if (_rowMotion.leavingAlone.isNotEmpty) {
      return _buildLastRowsLeaving(isTwoPane: isTwoPane);
    }
    if (!hasRooms) {
      return StatusView(
        icon: Icons.chat_bubble_outline,
        title: context.l10n.roomListEmptyTitle,
        message: context.l10n.roomListEmptyMessage,
      );
    }
    return _NoSearchResultsState(
      query: _searchQuery,
      filters: _filters,
      folder: _shownFolder,
    );
  }

  /// The last rows of the list go the way any row leaves, and what the
  /// empty list says comes after them.
  Widget _buildLastRowsLeaving({required bool isTwoPane}) {
    return Align(
      alignment: Alignment.topCenter,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: _buildLeavingRows(
          _rowMotion.leavingAlone,
          isTwoPane: isTwoPane,
        ),
      ),
    );
  }

  Color _roomListGround({required bool isTwoPane}) {
    final colorScheme = Theme.of(context).colorScheme;
    return isTwoPane ? colorScheme.surfaceContainer : colorScheme.surface;
  }

  List<Widget> _buildLeavingRows(
    List<RoomSummary> rooms, {
    required bool isTwoPane,
  }) => [
    for (final room in rooms)
      LeavingRoomRow(
        key: ValueKey(room.id),
        onGone: () => _forgetLeavingRow(room.id),
        ground: _roomListGround(isTwoPane: isTwoPane),
        child: _buildSelectableRoomTile(room, isTwoPane: isTwoPane),
      ),
  ];

  Widget _buildRoomList({required bool isTwoPane}) {
    final sortedRooms = _roomsWhileDragging ?? _sortedRoomsOf(_filteredRooms);
    final indexByRoomId = {
      for (final (index, room) in sortedRooms.indexed) room.id: index,
    };
    final platform = Theme.of(context).platform;
    final ground = _roomListGround(isTwoPane: isTwoPane);
    _rowMotion.follow(
      sortedRooms,
      query: _searchQuery,
      motion: Motion.of(context),
    );

    List<Widget> leavingRows(List<RoomSummary> rooms) =>
        _buildLeavingRows(rooms, isTwoPane: isTwoPane);

    Widget rowAt(int index, {int? reorderIndex}) {
      final room = sortedRooms[index];
      final tile = _RoomTileFocusHandoff(
        key: ValueKey(room.id),
        roomId: room.id,
        index: index,
        focusNodes: _roomTileFocusNodes,
        onRemovedWhileFocused: _handOffRoomTileFocus,
        child: RoomRowTransition(
          roomId: room.id,
          motion: _rowMotion,
          ground: ground,
          leavingAbove: leavingRows(_rowMotion.leavingAbove(room.id)),
          leavingBelow: leavingRows(_rowMotion.leavingBelow(room.id)),
          child: _buildSelectableRoomTile(
            room,
            isTwoPane: isTwoPane,
            reorderIndex: reorderIndex,
          ),
        ),
      );
      if (reorderIndex == null) {
        return tile;
      }
      return _FavouriteMoveShortcuts(
        key: ValueKey(room.id),
        platform: platform,
        onMove: (offset) => _moveFavouriteBy(room.id, offset),
        child: tile,
      );
    }

    // A row that moves keeps its element, and with it its focus, instead of
    // being rebuilt from scratch at its new index.
    Widget rowsBetween(int start, int end) => RoomRowHits(
      motion: _rowMotion,
      sliver: SliverList(
        delegate: SliverChildBuilderDelegate(
          (context, index) => rowAt(start + index),
          childCount: end - start,
          // Each row has one of its own, under what moves it.
          addRepaintBoundaries: false,
          findChildIndexCallback: (key) {
            final index = key is ValueKey<String>
                ? indexByRoomId[key.value]
                : null;
            return index != null && index >= start && index < end
                ? index - start
                : null;
          },
        ),
      ),
    );

    // With a navigation rail the button sits in the rail, not over the list.
    final fabClearance = SliverPadding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.widthOf(context) >= kMediumWidthBreakpoint
            ? MediaQuery.paddingOf(context).bottom + 8
            : extendedFabClearance(context),
      ),
    );

    final favourites = _reorderableFavouritesRange(sortedRooms);
    if (favourites == null) {
      return CustomScrollView(
        controller: _roomListScrollController,
        physics: _roomListScrollPhysics,
        slivers: [rowsBetween(0, sortedRooms.length), fabClearance],
      );
    }
    final (:start, :end) = favourites;
    return CustomScrollView(
      controller: _roomListScrollController,
      physics: _roomListScrollPhysics,
      slivers: [
        rowsBetween(0, start),
        RoomRowHits(
          motion: _rowMotion,
          sliver: SliverReorderableList(
            itemCount: end - start,
            onReorderStart: (index) => _startFavouriteDrag(sortedRooms, index),
            onReorderEnd: (insertIndex) {
              // The list only reports a drop that moves the row.
              final start = _dragStartIndex;
              if (start == null ||
                  insertIndex == start ||
                  insertIndex == start + 1) {
                setState(_endFavouriteDrag);
              }
            },
            onReorderItem: (from, to) =>
                _dropFavourite(sortedRooms.sublist(start, end), from, to),
            proxyDecorator: (child, index, animation) {
              final drag = _favouriteDrag;
              return _FavouriteDragProxy(
                room: sortedRooms[start + index],
                lift: animation,
                onShown: () => _favouriteDragShown = drag,
                onGone: () => _handleFavouriteDragProxyGone(drag),
              );
            },
            itemBuilder: (context, index) =>
                rowAt(start + index, reorderIndex: index),
          ),
        ),
        rowsBetween(end, sortedRooms.length),
        fabClearance,
      ],
    );
  }

  /// What moved while the app could not be seen, or was still moving when
  /// it went out of sight, is simply in its place when it shows again.
  void _showRowsInPlace() {
    _rowMotion.jumpNext();
    if (mounted) {
      setState(() {});
    }
  }

  void _forgetLeavingRow(String roomId) {
    if (mounted && _rowMotion.forgetLeaving(roomId)) {
      setState(() {});
    }
  }

  Widget _buildSelectableRoomTile(
    RoomSummary room, {
    required bool isTwoPane,
    int? reorderIndex,
  }) {
    final isOpen = isTwoPane && room.id == _selectedRoomId;
    return _SelectableRoomTile(
      isSelected: isOpen,
      child: RoomTile(
        room: room,
        actions: _roomTileActions(room, isTwoPane: isTwoPane, isOpen: isOpen),
        pending: RoomTilePending(
          invite: _pendingInviteRoomIds.contains(room.id),
          leave: _pendingLeaveRoomIds.value.contains(room.id),
          priority: _priority.isPending(room.id),
          direct: _direct.isPending(room.id),
          mute: _notificationMode.isPending(room.id),
          markUnread: _markedUnread.isPending(room.id),
        ),
        reorderIndex: reorderIndex,
      ),
    );
  }

  RoomTileActions _roomTileActions(
    RoomSummary room, {
    required bool isTwoPane,
    required bool isOpen,
  }) {
    if (room.isInvited) {
      return RoomTileActions(
        onTap: () => unawaited(_previewInvite(room)),
        onPinToggle: () => _toggle(_priority, room.id),
        onAcceptInvite: () => _acceptInvite(room.id),
        onRejectInvite: () => _rejectInvite(room.id),
        onDeclineAndBlockInvite: () => _declineAndBlockInvite(room),
      );
    }
    return RoomTileActions(
      onTap: isTwoPane
          ? () => unawaited(_switchToRoom(room))
          : () => _openRoom(room, isTwoPane: false),
      onPinToggle: () => _toggle(_priority, room.id),
      onLowPriorityToggle: () => _toggle(
        _priority,
        room.id,
        toggled: (priority) => priority == RoomPriority.lowPriority
            ? RoomPriority.normal
            : RoomPriority.lowPriority,
      ),
      onEditFolders: () => unawaited(_editRoomFolders(room.id)),
      onDirectToggle: () => _toggle(_direct, room.id),
      onMuteToggle: () => _toggle(_notificationMode, room.id),
      onMarkUnreadToggle: isOpen ? null : () => _toggle(_markedUnread, room.id),
      onLeaveRoom: () => _leaveRoom(room),
    );
  }

  /// Gives focus back once the focused room [roomId] lost its tile: to the
  /// room's new tile when it is still listed, as the favourites' reorderable
  /// list builds a row anew whenever its index changes or it moves between
  /// sections; otherwise to the tile that took over [index], e.g. when
  /// opening the room dropped it out of the active filter.
  void _handOffRoomTileFocus(String roomId, int index) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      final rooms = _roomsWhileDragging ?? _sortedRoomsOf(_filteredRooms);
      if (rooms.isEmpty) {
        return;
      }
      final focusedRoomId = rooms.any((room) => room.id == roomId)
          ? roomId
          : rooms[min(index, rooms.length - 1)].id;
      final tile = _roomTileFocusNodes[focusedRoomId];
      if (tile == null || tile.hasFocus) {
        return;
      }
      tile.traversalDescendants.firstOrNull?.requestFocus();
    });
  }

  Future<void> _acceptInvite(String roomId) => _runInviteAction(
    roomId,
    Hub.acceptRoomInvite,
    failureMessage: (l10n) => l10n.roomListAcceptInviteFailed,
  );

  Future<bool> _rejectInvite(String roomId) => _runInviteAction(
    roomId,
    Hub.rejectRoomInvite,
    failureMessage: (l10n) => l10n.roomListRejectInviteFailed,
  );

  Future<void> _previewInvite(RoomSummary room) async {
    if (_pendingInviteRoomIds.contains(room.id)) {
      return;
    }
    await showInvitePreviewSheet(context, room);
  }

  Future<void> _declineAndBlockInvite(RoomSummary room) async {
    final choice = await showDeclineInviteDialog(context, room);
    if (!mounted || choice == null) return;
    if (!await _rejectInvite(room.id) || !mounted) return;
    await applyDeclineInviteChoice(context, roomId: room.id, choice: choice);
  }

  /// Returns whether the action succeeded.
  Future<bool> _runInviteAction(
    String roomId,
    Future<void> Function(String roomId) action, {
    required _FailureMessage failureMessage,
  }) async {
    if (_pendingInviteRoomIds.contains(roomId)) {
      return false;
    }

    setState(() {
      _pendingInviteRoomIds.add(roomId);
    });
    HubException? error;
    try {
      await action(roomId);
    } on HubException catch (exception) {
      error = exception;
    }
    _handleInviteActionResponse(
      roomId: roomId,
      error: error,
      failureMessage: failureMessage,
    );
    return error == null;
  }

  Future<void> _leaveRoom(
    RoomSummary room, {
    bool confirmed = false,
    Route<Object?>? roomRouteToPop,
  }) async {
    if (_pendingLeaveRoomIds.value.contains(room.id)) {
      return;
    }

    if (!confirmed && !await _confirmLeaveRoom(room)) {
      return;
    }
    if (!mounted) {
      return;
    }

    setState(() {
      _pendingLeaveRoomIds.value = {..._pendingLeaveRoomIds.value, room.id};
      if (roomRouteToPop != null) {
        _leaveRoomRoutesToPop[room.id] = roomRouteToPop;
      }
    });
    HubException? error;
    try {
      await Hub.leaveRoom(room.id);
    } on HubException catch (exception) {
      error = exception;
    }
    _handleLeaveRoomResponse(room.id, error: error);
  }

  Future<bool> _confirmLeaveRoom(RoomSummary room) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.l10n.roomListLeaveRoomTitle),
        content: Text(context.l10n.roomListLeaveRoomMessage(room.name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(context.l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(context.l10n.roomListLeave),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  void _openRoom(RoomSummary room, {required bool isTwoPane}) {
    // Whatever was still waiting for its room must not pull the user away
    // from the one chosen now.
    widget.pendingNotificationTarget?.value = null;
    _recentRoomIds
      ..remove(room.id)
      ..insert(0, room.id);
    if (_recentRoomIds.length > _maxRecentRoomCount) {
      _recentRoomIds.removeLast();
    }
    final wasMarkedUnread = (_findRoom(room.id) ?? room).isMarkedUnread;
    // Beside the list the keyboard goes on to the room it opened. Where
    // typing brings up a keyboard on the screen, that would cover the room
    // each time one is only looked into.
    if (isTwoPane && isDesktopPlatform(Theme.of(context).platform)) {
      _focusComposerOnOpenRoomId = room.id;
    }
    setState(() {
      _selectedRoomId = room.id;
      _selectedRoomNoLongerJoined = null;
      _markedUnread.dropOverride(room.id);
      _setRooms(_markRoomAsReadLocally(_rooms, room.id));
    });
    _notificationCoordinator?.setActiveRoom(room.id);
    if (wasMarkedUnread) {
      unawaited(_clearMarkedUnreadOnOpen(room.id));
    }

    if (isTwoPane) {
      return;
    }

    _pushRoomRoute(room);
  }

  /// Opens a room picked from a space. It may have been joined so recently
  /// that the room list has not caught up yet, or that its name has not been
  /// synced, so the hierarchy's name stands in.
  Future<void> _openSpaceRoom(SpaceRoom spaceRoom) async {
    final roomId = spaceRoom.roomId;
    var room = _findRoom(roomId);
    if (room == null) {
      _refreshRoomList();
      room = _findRoom(roomId);
    }
    if (room == null || room.name == roomId) {
      room = (room ?? RoomSummary(id: roomId, name: roomId)).copyWith(
        name: spaceRoom.name,
      );
    }
    await _switchToRoom(room);
  }

  // ---------------------------------------------------------------------------
  // Shares from other apps
  // ---------------------------------------------------------------------------

  void _handlePendingShare() {
    if (!mounted || _isSharePickerOpen || _shares.pending.value == null) {
      return;
    }
    unawaited(_pickShareTarget());
  }

  Future<void> _pickShareTarget() async {
    _isSharePickerOpen = true;
    final RoomSummary? room;
    try {
      room = await showShareTargetPage(context, shares: _shares);
    } finally {
      _isSharePickerOpen = false;
    }
    // Without a room, the share was dropped, or is left for the next
    // account's room list after an account switch closed the picker.
    final content = _shares.pending.value;
    if (!mounted || room == null || content == null) {
      return;
    }
    if (content.text?.trim().isNotEmpty ?? false) {
      _focusComposerOnOpenRoomId = room.id;
    }
    _showLinkedRoom(room);
    await _shares.deliver(content, accountId: Hub.accountId, roomId: room.id);
    _handlePendingShare();
  }

  // ---------------------------------------------------------------------------
  // Matrix links
  // ---------------------------------------------------------------------------

  @override
  void openRoomLink(MatrixRoomLink link) => unawaited(_openRoomLink(link));

  @override
  void openUserLink(MatrixUserLink link) {
    unawaited(
      _pageNavigator().push(
        MaterialPageRoute<void>(
          builder: (context) =>
              UserProfilePage(userId: link.userId, displayName: link.userId),
        ),
      ),
    );
  }

  Future<void> _openRoomLink(MatrixRoomLink link) async {
    var known = _joinedRoomFor(link.roomIdOrAlias);
    if (known == null) {
      // The room may have been joined just now, e.g. a room's upgraded
      // successor, before the room list caught up.
      _refreshRoomList();
      known = _joinedRoomFor(link.roomIdOrAlias);
    }
    if (known != null) {
      known.isSpace
          ? _showLinkedSpace(
              SpaceRoom(
                roomId: known.id,
                name: known.name,
                avatarUrl: known.avatarUrl,
                isSpace: true,
                membership: SpaceRoomMembership.joined,
              ),
            )
          : _showLinkedRoom(known, eventId: link.eventId);
      return;
    }

    _popToRoomList();
    final joined = await showRoomLinkSheet(context, link);
    if (!mounted || joined == null) {
      return;
    }
    if (joined.isSpace) {
      _showLinkedSpace(_joinedSpaceFrom(joined));
      return;
    }
    var room = _findRoom(joined.roomId);
    if (room == null) {
      _refreshRoomList();
      room = _findRoom(joined.roomId);
    }
    _showLinkedRoom(
      room ?? RoomSummary(id: joined.roomId, name: joined.name),
      eventId: link.eventId,
    );
  }

  /// A joined room or space by its ID or one of its aliases.
  RoomSummary? _joinedRoomFor(String roomIdOrAlias) {
    for (final room in _serverRooms) {
      if (!room.isInvited &&
          (room.id == roomIdOrAlias || room.aliases.contains(roomIdOrAlias))) {
        return room;
      }
    }
    return null;
  }

  SpaceRoom _joinedSpaceFrom(DiscoverRoomEntry space) => SpaceRoom(
    roomId: space.roomId,
    name: space.name,
    canonicalAlias: space.alias.startsWith('#') ? space.alias : null,
    avatarUrl: space.avatarUrl,
    isSpace: true,
    membership: SpaceRoomMembership.joined,
  );

  /// Closes whatever was opened on top of this page, including a chat route,
  /// so the link's destination shows right away.
  void _popToRoomList() {
    final ownRoute = ModalRoute.of(context);
    if (ownRoute != null) {
      Navigator.of(context).popUntil((route) => route == ownRoute);
    }
    _popDetailPanePages();
  }

  void _showLinkedSpace(SpaceRoom space) {
    _popToRoomList();
    setState(() => _section = _RoomListSection.spaces);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _spacesPaneKey.currentState?.showSpace(space);
      }
    });
  }

  /// Shows [room], scrolled to [eventId] if given. A room that is open
  /// already keeps its page, which jumps to the event.
  void _showLinkedRoom(RoomSummary room, {String? eventId}) {
    final navigator = Navigator.of(context);
    final shownPage = _shownChatRoomPage(room.id);
    if (shownPage != null) {
      final pageRoute = _activeRoomRouteId == room.id
          ? _activeRoomRoute
          : ModalRoute.of(context);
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
      _popToRoomList();
      return;
    }
    _popToRoomList();
    _showDetailPaneInSinglePane = false;
    _openRoom(
      room,
      isTwoPane: MediaQuery.widthOf(context) >= kTwoPaneBreakpoint,
    );
  }

  ChatRoomLinkTarget? _shownChatRoomPage(String roomId) {
    if (_selectedRoomId != roomId) {
      return null;
    }
    final key = _activeRoomRouteId == roomId
        ? _activeRoomRouteKey
        : _responsiveChatRoomKey.keyOf(roomId);
    return switch (key?.currentState) {
      final ChatRoomLinkTarget page => page,
      _ => null,
    };
  }

  /// The event to show first when the page for [roomId] is built now.
  /// Pages read it once, when they are created, so it is dropped after this
  /// frame.
  String? _linkedEventIn(String roomId) {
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
  /// does, so like [_linkedEventIn] the request is dropped after this frame;
  /// rooms opened later over the list leave the focus where it is.
  bool _takeFocusComposerOnOpen(String roomId) {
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

  void _closeSinglePaneInlineRoom() {
    final closedRoomId = _selectedRoomId;
    setState(() {
      _selectedRoomId = null;
      _showDetailPaneInSinglePane = false;
      _refilterRooms();
    });
    _notificationCoordinator?.setActiveRoom(null);
    if (closedRoomId != null) {
      _focusRoomTileOnceListed(closedRoomId);
    }
  }

  /// The list takes the place of the room that held the focus, and the
  /// keyboard goes on from that room's tile rather than from the top.
  void _focusRoomTileOnceListed(String roomId) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _roomTileFocusNodes[roomId]?.traversalDescendants.firstOrNull
            ?.requestFocus();
      }
    });
  }

  void _handlePendingOpenRoom() {
    final target = widget.pendingNotificationTarget?.value;
    if (target == null || !mounted) {
      return;
    }
    final roomId = target.roomId;

    // A push can arrive before sync tells about the room. Until then it is
    // unknown whether this is a chat or an invite, so the request stays, and
    // the next update of the list answers it.
    final room =
        _findRoom(roomId) ??
        _serverRooms.where((room) => room.id == roomId).firstOrNull;
    if (room == null) {
      return;
    }

    widget.pendingNotificationTarget?.value = null;

    if (room.isInvited) {
      // An invite has no chat to show and nothing could be sent from it: it
      // is accepted or declined in the list.
      _popToRoomList();
      return;
    }

    final isTwoPane = MediaQuery.widthOf(context) >= kTwoPaneBreakpoint;
    final eventId = target.eventId;
    _linkedEvent = eventId == null ? null : (roomId: roomId, eventId: eventId);
    if (_selectedRoomId == roomId) {
      _notificationCoordinator?.setActiveRoom(roomId);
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

    unawaited(_switchToRoom(room));
  }

  /// Brings the chat in the detail pane back into view, closing the pages
  /// open over it the way [_switchToRoom] does, so one guarding unsaved work
  /// can refuse.
  Future<void> _revealRoomInDetailPane(String roomId, String? eventId) async {
    _linkedEvent = null;
    if (_detailPaneHasPages && !await _closeDetailPanePages()) {
      return;
    }
    if (!mounted || eventId == null) {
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
    final chatRoomKey = _activeRoomRouteKey = GlobalKey();
    final initialJumpEventId = _linkedEventIn(room.id);
    final focusComposerOnOpen = _takeFocusComposerOnOpen(room.id);
    final route = _activeRoomRoute = MaterialPageRoute<void>(
      builder: (routeContext) => _ShortcutScope(
        actions: _chatShortcutActions(() => _shortcutTargetOf(chatRoomKey)),
        child: ValueListenableBuilder(
          valueListenable: _pendingLeaveRoomIds,
          builder: (context, pendingLeaveRoomIds, _) => ChatRoomPage(
            key: chatRoomKey,
            roomId: room.id,
            roomName: room.name,
            initialJumpEventId: initialJumpEventId,
            directUserId: room.directUserId,
            directPartner: room.directPartner,
            joinedMembersCount: room.joinedMembersCount,
            successor: room.successor,
            predecessor: room.predecessor,
            unreadMentionsCount: room.unreadMentionsCount,
            timelineFactory: widget.timelineFactory,
            shares: _shares,
            focusComposerOnOpen: focusComposerOnOpen,
            onBack: () => Navigator.of(routeContext).pop(),
            onEnterTwoPane: () =>
                _moveRoomRouteToTwoPane(room.id, routeContext),
            onLeaveRoom: ({bool confirmed = false}) => _leaveRoom(
              room,
              confirmed: confirmed,
              roomRouteToPop: ModalRoute.of(routeContext),
            ),
            isLeaveRoomPending: pendingLeaveRoomIds.contains(room.id),
          ),
        ),
      ),
    );
    unawaited(
      Navigator.of(context)
          .push(route)
          .then((_) => _handleRoomRouteClosed(room.id)),
    );
  }

  void _moveRoomRouteToTwoPane(String roomId, BuildContext routeContext) {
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
      if (mounted) {
        _openRoom(
          roomToOpen,
          isTwoPane: MediaQuery.widthOf(context) >= kTwoPaneBreakpoint,
        );
      }
      return;
    }

    final shouldKeepSelection = _roomRoutePopKeepsSelectionId == roomId;
    if (shouldKeepSelection) {
      _roomRoutePopKeepsSelectionId = null;
    }

    if (!mounted || shouldKeepSelection || _selectedRoomId != roomId) {
      return;
    }

    setState(() {
      _selectedRoomId = null;
      _showDetailPaneInSinglePane = false;
      _refilterRooms();
    });
    _notificationCoordinator?.setActiveRoom(null);
  }

  void _onSearchTextChanged() {
    _searchDebounceTimer?.cancel();
    if (_searchController.text == _searchQuery) {
      return;
    }
    _searchDebounceTimer = Timer(_searchDebounce, () {
      final query = _searchController.text;
      setState(() {
        _searchQuery = query;
        _refilterRooms();
      });
    });
  }

  void _onFilterToggled(RoomListFilter filter) {
    setState(() {
      _filters = RoomListFilter.toggle(_filters, filter);
      if (!_filters.every((filter) => filter.combinesWithFolders)) {
        _folder = null;
      }
      _refilterRooms();
    });
  }

  void _onFolderSelected(String? folder) {
    setState(() {
      _folder = folder;
      if (folder != null) {
        _filters = {..._filters.where((filter) => filter.combinesWithFolders)};
      }
      _refilterRooms();
    });
  }

  /// The open room follows the filter like any other: once reading it drops
  /// it out, it leaves the list while its chat stays open.
  void _refilterRooms() {
    final normalizedQuery = _searchQuery.trim().toLowerCase();
    final folder = _shownFolder;
    _filteredRooms = _rooms
        .where(
          (room) =>
              _isListed(room) &&
              _matchesSearch(room, normalizedQuery) &&
              RoomListFilter.matchAll(_filters, room) &&
              (folder == null || room.folders.contains(folder)),
        )
        .toList();
  }

  void _setRooms(List<RoomSummary> rooms) {
    _rooms = rooms;
    _refilterRooms();
  }

  void _reapplyRoomOverrides() => _setRooms(_applyRoomOverrides(_serverRooms));

  /// The custom folders of the listed rooms, collected again only when the
  /// rooms change.
  List<RoomFolder> get _roomFolders {
    if (!identical(_rooms, _foldersSource)) {
      _foldersSource = _rooms;
      _folders = roomFoldersOf(_rooms.where(_isListed));
    }
    return _folders;
  }

  /// The chosen folder while it exists; once its last room leaves it, here
  /// or on another device, every room shows again.
  String? get _shownFolder {
    final folder = _folder;
    if (folder == null) {
      return null;
    }
    return _roomFolders.any((candidate) => candidate.name == folder)
        ? folder
        : null;
  }

  /// A room the user followed to its upgraded successor is listed as that
  /// successor; it stays known, so that the successor's link to its history
  /// opens it.
  static bool _isListed(RoomSummary room) => !room.isOutdatedVersion;

  static bool _matchesSearch(RoomSummary room, String normalizedQuery) =>
      normalizedQuery.isEmpty ||
      room.name.toLowerCase().contains(normalizedQuery);

  /// Like [_sortedRoomsOf], recounted only when the rooms or the query change
  /// rather than on every rebuild.
  Map<RoomListFilter, int> _filterCountsOf(
    List<RoomSummary> rooms,
    String query,
  ) {
    if (!identical(rooms, _filterCountsSource) || query != _filterCountsQuery) {
      _filterCountsSource = rooms;
      _filterCountsQuery = query;
      final normalizedQuery = query.trim().toLowerCase();
      _filterCounts = RoomListFilter.countsOf(
        rooms.where(
          (room) => _isListed(room) && _matchesSearch(room, normalizedQuery),
        ),
      );
    }
    return _filterCounts;
  }

  /// The chats that wait for the user, badged on the Chats destination so
  /// they show while the Spaces destination is open; recounted only when the
  /// rooms change.
  int get _waitingChatsCount {
    if (!identical(_rooms, _waitingChatsSource)) {
      _waitingChatsSource = _rooms;
      _waitingChats = _rooms
          .where((room) => _isListed(room) && (room.isInvited || room.isUnread))
          .length;
    }
    return _waitingChats;
  }

  void _applyRoomSummaryUpdate(RoomSummary updatedRoom) {
    final nextServerRooms = List<RoomSummary>.of(_serverRooms);
    final index = nextServerRooms.indexWhere(
      (room) => room.id == updatedRoom.id,
    );
    if (index >= 0) {
      nextServerRooms[index] = updatedRoom;
    } else {
      nextServerRooms.add(updatedRoom);
    }

    setState(() {
      _isLoading = false;
      _serverRooms = nextServerRooms;
      _removeSyncedOverrides(_serverRooms);
      _reapplyRoomOverrides();
    });
    if (widget.pendingNotificationTarget?.value?.roomId == updatedRoom.id) {
      _handlePendingOpenRoomAfterFrame();
    }
  }

  /// Spaces are reached through the Spaces destination, so they never show up
  /// among the chats.
  List<RoomSummary> _applyRoomOverrides(List<RoomSummary> rooms) {
    final chats = rooms.where((room) => !room.isSpace).toList(growable: false);
    return _markRoomAsReadLocally(
      _markedUnread.applyTo(
        _notificationMode.applyTo(
          _direct.applyTo(
            _folderEdits.apply(
              _favouriteOrders.apply(_priority.applyTo(chats)),
            ),
          ),
        ),
      ),
      _selectedRoomId,
    );
  }

  List<RoomSummary> get _spaceInvites => _serverRooms
      .where((room) => room.isSpace && room.isInvited)
      .toList(growable: false);

  void _removeSyncedOverrides(List<RoomSummary> serverRooms) {
    _favouriteOrders.removeSynced(serverRooms);
    _folderEdits.removeSynced(serverRooms);
    for (final field in _optimisticFields) {
      field.removeSynced(serverRooms);
    }
  }

  List<RoomSummary> _markRoomAsReadLocally(
    List<RoomSummary> rooms,
    String? roomId,
  ) {
    if (roomId == null) {
      return rooms;
    }

    return rooms
        .map(
          (room) => room.id == roomId
              ? room.copyWith(
                  unreadCount: 0,
                  unreadMentionsCount: 0,
                  isMarkedUnread: false,
                )
              : room,
        )
        .toList(growable: false);
  }

  void _openSettings() {
    _pageNavigator().push(
      MaterialPageRoute(builder: (context) => const SettingsPage()),
    );
  }

  /// The shortcut opens the menu of the button beside the room search, and
  /// the sheet of the floating button where the layout has no such button.
  void _openNewChatFromKeyboard() {
    if (_section != _RoomListSection.chats) {
      setState(() => _section = _RoomListSection.chats);
    }
    final button = _newChatButtonKey.currentState;
    if (button == null) {
      unawaited(_openNewChatSheet());
    } else {
      button.openFromKeyboard();
    }
  }

  Future<void> _openNewChatSheet() async {
    final action = await showModalBottomSheet<_NewChatAction>(
      context: context,
      showDragHandle: true,
      builder: (context) => const _NewChatActionsSheet(),
    );

    if (!mounted || action == null) {
      return;
    }
    await _startNewChat(action);
  }

  Future<void> _startNewChat(_NewChatAction action) async {
    switch (action) {
      case _NewChatAction.discover:
        final opened = await _pageNavigator().push<Object>(
          MaterialPageRoute(builder: (context) => DiscoverPage()),
        );
        if (!mounted) {
          return;
        }
        switch (opened) {
          case final SpaceRoom space:
            setState(() => _section = _RoomListSection.spaces);
            _spacesPaneKey.currentState?.showSpace(space);
          case final String roomId:
            _openJoinedRoom(roomId);
        }
      case _NewChatAction.newDirectChat:
        await _openRoomCreationPage(builder: (context) => NewDirectChatPage());
      case _NewChatAction.newRoom:
        await _openRoomCreationPage(builder: (context) => const NewRoomPage());
    }
  }

  Future<void> _openRoomCreationPage({required WidgetBuilder builder}) async {
    final roomId = await _pageNavigator().push<String>(
      MaterialPageRoute(builder: builder),
    );

    if (!mounted || roomId == null) {
      return;
    }
    _openJoinedRoom(roomId);
  }

  /// Opens a room the user has just created or joined as soon as the room
  /// list has it, which may be only with a later update of the list.
  void _openJoinedRoom(String roomId) {
    _roomToOpenOnceListed = (
      roomId: roomId,
      selectedWhenAsked: _selectedRoomId,
    );
    _refreshRoomList();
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
    final room = _findRoom(pending.roomId);
    if (room == null) {
      return;
    }
    _roomToOpenOnceListed = null;
    unawaited(_switchToRoom(room));
  }

  RoomSummary? _findRoom(String roomId) {
    for (final room in _rooms) {
      if (room.id == roomId) {
        return room;
      }
    }
    return null;
  }

  void _handleLeaveRoomResponse(String roomId, {required HubException? error}) {
    if (!mounted) {
      return;
    }

    final success = error == null;
    final wasSelectedRoom = _selectedRoomId == roomId;
    final roomRouteToPop = _leaveRoomRoutesToPop.remove(roomId);
    setState(() {
      _pendingLeaveRoomIds.value = {..._pendingLeaveRoomIds.value}
        ..remove(roomId);
      if (success) {
        for (final field in _optimisticFields) {
          field.forget(roomId);
        }
        _folderEdits.forget(roomId);
        if (wasSelectedRoom) {
          _selectedRoomId = null;
          _showDetailPaneInSinglePane = false;
        }
        _serverRooms = _serverRooms
            .where((room) => room.id != roomId)
            .toList(growable: false);
        _setRooms(
          _rooms.where((room) => room.id != roomId).toList(growable: false),
        );
      }
    });

    if (success) {
      if (wasSelectedRoom) {
        _notificationCoordinator?.setActiveRoom(null);
      }
      // Whatever was opened on top of the room stays; the room page is
      // only closed while it is the one showing. It no longer guards
      // anything worth keeping, so it is popped outright.
      if (roomRouteToPop != null && roomRouteToPop.isCurrent) {
        Navigator.of(context).pop();
      }
      return;
    }

    showHubErrorSnackBar(
      context,
      context.l10n.roomListLeaveRoomFailed,
      error,
      kind: ErrorVisibility.essential,
    );
  }

  void _handleInviteActionResponse({
    required String roomId,
    required HubException? error,
    required _FailureMessage failureMessage,
  }) {
    if (!mounted) {
      return;
    }

    setState(() {
      _pendingInviteRoomIds.remove(roomId);
    });

    if (error == null || error.code == HubErrorCode.sessionEnded) {
      return;
    }

    showHubErrorSnackBar(
      context,
      failureMessage(context.l10n),
      error,
      kind: ErrorVisibility.essential,
    );
  }

  /// Rebuilds happen on every hover, selection and sync tick, but the room
  /// lists are only ever replaced, never mutated in place, so each new list
  /// needs sorting just once.
  List<RoomSummary> _sortedRoomsOf(List<RoomSummary> rooms) {
    if (!identical(rooms, _sortedRoomsSource)) {
      _sortedRoomsSource = rooms;
      _sortedRooms = _sortRooms(rooms);
    }
    return _sortedRooms;
  }

  List<RoomSummary> _sortRooms(List<RoomSummary> rooms) {
    final invited = rooms.where((room) => room.isInvited).toList();
    List<RoomSummary> joinedWith(RoomPriority priority) => rooms
        .where((room) => !room.isInvited && room.priority == priority)
        .toList();
    final pinned = joinedWith(RoomPriority.favourite);
    final normal = joinedWith(RoomPriority.normal);
    final lowPriority = joinedWith(RoomPriority.lowPriority);

    int compareByLastMessage(RoomSummary a, RoomSummary b) {
      final aTime = a.latestMessage?.timestamp ?? DateTime(1970);
      final bTime = b.latestMessage?.timestamp ?? DateTime(1970);
      return bTime.compareTo(aTime);
    }

    invited.sort(compareByLastMessage);
    pinned.sort((a, b) => compareFavourites(a, b, compareByLastMessage));
    normal.sort(compareByLastMessage);
    lowPriority.sort(compareByLastMessage);

    return [...invited, ...pinned, ...normal, ...lowPriority];
  }

  static bool _isFavouriteRow(RoomSummary room) =>
      !room.isInvited && room.isPinned;

  /// Where the favourites are among [rows] when they can be reordered: only
  /// while every room is listed, as their order is among all of them, and
  /// only once there are two to put in order. They follow the invites.
  ({int start, int end})? _reorderableFavouritesRange(List<RoomSummary> rows) {
    if (_filters.isNotEmpty ||
        _shownFolder != null ||
        _searchQuery.trim().isNotEmpty) {
      return null;
    }
    final start = rows.indexWhere(_isFavouriteRow);
    if (start < 0) {
      return null;
    }
    var end = start;
    while (end < rows.length && _isFavouriteRow(rows[end])) {
      end++;
    }
    return end - start > 1 ? (start: start, end: end) : null;
  }

  void _startFavouriteDrag(List<RoomSummary> rows, int index) {
    final drag = ++_favouriteDrag;
    setState(() {
      _roomsWhileDragging = rows;
      _dragStartIndex = index;
    });
    // The lifted row shows up in the next frame unless the drag ended before.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_favouriteDragShown != drag) {
        _endFavouriteDragOf(drag);
      }
    });
  }

  /// The list ends every drag, dropped, cancelled or cut short by the list
  /// going away, by taking its lifted row off the screen; only a drop is
  /// reported, so the rows are let go of here too.
  void _handleFavouriteDragProxyGone(int drag) {
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _endFavouriteDragOf(drag),
    );
  }

  void _endFavouriteDragOf(int drag) {
    if (mounted && drag == _favouriteDrag && _roomsWhileDragging != null) {
      setState(_endFavouriteDrag);
    }
  }

  void _endFavouriteDrag() {
    _roomsWhileDragging = null;
    _dragStartIndex = null;
  }

  /// [from] and [to] index [favourites], [to] counted with the row taken out.
  void _dropFavourite(List<RoomSummary> favourites, int from, int to) {
    // The list has moved the rows out of the dragged one's way already.
    _rowMotion.jumpNext();
    setState(_endFavouriteDrag);
    _moveFavourite(favourites, from, to);
  }

  /// Moves a favourite one place up ([offset] -1) or down (1) from the
  /// keyboard.
  void _moveFavouriteBy(String roomId, int offset) {
    if (_roomsWhileDragging != null) {
      return;
    }
    final favourites = _sortedRoomsOf(_filteredRooms)
        .where(_isFavouriteRow)
        .toList();
    final from = favourites.indexWhere((room) => room.id == roomId);
    final to = from + offset;
    if (from < 0 || to < 0 || to >= favourites.length) {
      return;
    }
    _moveFavourite(favourites, from, to);
  }

  void _moveFavourite(List<RoomSummary> favourites, int from, int to) {
    if (from == to) {
      return;
    }
    final orders = favouriteOrderWrites(favourites, from, to);
    if (orders.isEmpty) {
      return;
    }
    setState(() {
      _favouriteOrders.move(orders, _serverRooms);
      _reapplyRoomOverrides();
    });
  }

  void _handleFavouriteOrdersWritten(HubException? error) {
    if (!mounted) {
      return;
    }
    setState(() {
      _favouriteOrders.removeSynced(_serverRooms);
      _reapplyRoomOverrides();
    });
    if (error != null && error.code != HubErrorCode.sessionEnded) {
      showHubErrorSnackBar(context, context.l10n.roomListReorderFailed, error);
    }
  }

  /// The chats that can go in a folder, in the order the list shows them.
  List<RoomSummary> get _folderCandidates => _sortRooms(
    _rooms.where((room) => _isListed(room) && !room.isInvited).toList(),
  );

  List<String> get _folderNames => [
    for (final folder in _roomFolders) folder.name,
  ];

  Future<void> _editRoomFolders(String roomId) async {
    final room = _findRoom(roomId);
    if (room == null) {
      return;
    }
    final folders = await showRoomFoldersDialog(
      context,
      room: room,
      folders: _folderNames,
    );
    if (!mounted || folders == null) {
      return;
    }
    final chosen = folders.toSet();
    final shown = room.folders.toSet();
    final change = RoomFolderChange(
      added: chosen.difference(shown),
      removed: shown.difference(chosen),
    );
    if (change.added.isEmpty && change.removed.isEmpty) {
      return;
    }
    final error = await _writeFolders(
      {roomId: change},
      () => _tagWrites.run(
        (cancellation) => Hub.setRoomFolders(
          roomId,
          added: change.added.toList(),
          removed: change.removed.toList(),
          cancellation: cancellation,
        ),
      ),
    );
    if (mounted && error != null && error.code != HubErrorCode.sessionEnded) {
      showHubErrorSnackBar(
        context,
        context.l10n.roomListFolderSaveFailed,
        error,
      );
    }
  }

  /// Creates a folder when [folderName] is null, else edits that folder.
  Future<void> _openFolderEditor(String? folderName) =>
      _folderEditor.run(() => _showFolderEditor(folderName));

  Future<void> _showFolderEditor(String? folderName) async {
    final interrupted = folderName == null
        ? null
        : await _interruptedFolderSave(folderName);
    if (!mounted) {
      return;
    }
    await showRoomFolderEditor(
      context,
      folderName: folderName,
      rooms: _folderCandidates,
      folderNames: _folderNames,
      interrupted: interrupted,
      onSave: (save, cancellation) =>
          _saveFolder(folderName, save, cancellation),
      onDelete: () {
        if (folderName != null) {
          unawaited(_deleteFolder(folderName, confirmed: true));
        }
      },
    );
  }

  /// Nothing to carry on with is the likely answer, and also all that can be
  /// said when asking fails: the editor then opens as usual.
  Future<InterruptedRoomFolderSave?> _interruptedFolderSave(String name) async {
    try {
      return await Hub.interruptedRoomFolderSave(name);
    } on HubException {
      return null;
    }
  }

  /// The folder saved is shown, so the user sees what it now holds; a failed
  /// save goes back to what was shown and leaves telling why to the editor.
  Future<HubException?> _saveFolder(
    String? previousName,
    RoomFolderSave save,
    CommandCancellation cancellation,
  ) async {
    final previousFolder = _folder;
    final previousFilters = _filters;
    _folder = save.name;
    _filters = const {};
    final error = await _writeFolders(
      roomFolderChanges(
        _rooms,
        previousName: previousName,
        name: save.name,
        addedRoomIds: save.addedRoomIds,
        removedRoomIds: save.removedRoomIds,
      ),
      () => Hub.saveRoomFolder(
        previousName: previousName,
        name: save.name,
        addedRoomIds: save.addedRoomIds.toList(),
        removedRoomIds: save.removedRoomIds.toList(),
        cancellation: cancellation,
      ),
    );
    if (mounted && error != null) {
      setState(() {
        _folder = previousFolder;
        _filters = previousFilters;
        _refilterRooms();
      });
    }
    return error;
  }

  Future<void> _deleteFolder(String name, {bool confirmed = false}) async {
    if (!confirmed && !await confirmDeleteRoomFolder(context, name)) {
      return;
    }
    if (!mounted) {
      return;
    }
    if (_folder == name) {
      _folder = null;
    }
    final error = await _writeFolders(
      roomFolderChanges(_rooms, previousName: name),
      () => _tagWrites.run(
        (cancellation) =>
            Hub.deleteRoomFolder(name, cancellation: cancellation),
      ),
    );
    if (mounted && error != null) {
      showHubErrorSnackBar(
        context,
        context.l10n.roomListFolderDeleteFailed,
        error,
      );
    }
  }

  /// Shows [changes] until [write] has stored them and sync brought them
  /// back, or until it failed, resolving to why.
  Future<HubException?> _writeFolders(
    Map<String, RoomFolderChange> changes,
    Future<void> Function() write,
  ) async {
    late final int edit;
    setState(() {
      edit = _folderEdits.begin(changes);
      _reapplyRoomOverrides();
    });
    HubException? error;
    try {
      await write();
    } on HubException catch (exception) {
      error = exception;
    }
    if (mounted) {
      setState(() {
        _folderEdits.finish(edit, failed: error != null);
        _removeSyncedOverrides(_serverRooms);
        _reapplyRoomOverrides();
      });
    }
    return error;
  }

  /// The reverted room already shows a failure, so the snackbar only appears
  /// with more error messages turned on.
  /// [toggled] stands in for the field's own toggle, for a field the menu
  /// changes in more than one way.
  Future<void> _toggle<T extends Object>(
    OptimisticRoomField<T> field,
    String roomId, {
    T Function(T value)? toggled,
  }) async {
    if (field.isPending(roomId)) {
      return;
    }

    final room = _findRoom(roomId);
    if (room == null) {
      return;
    }

    final value = (toggled ?? field.toggled)(field.read(room));
    setState(() {
      field.begin(roomId, value);
      _reapplyRoomOverrides();
    });
    HubException? error;
    try {
      await field.write(roomId, value);
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted) {
      return;
    }

    setState(() {
      if (error != null || field.isSyncedOnAnswer) {
        field.forget(roomId);
      } else {
        field.awaitSync(roomId);
        _removeSyncedOverrides(_serverRooms);
      }
      _reapplyRoomOverrides();
    });

    if (error != null && error.code != HubErrorCode.sessionEnded) {
      showHubErrorSnackBar(
        context,
        field.failureMessage(context.l10n, value),
        error,
      );
    }
  }

  /// Opening the room clears its mark on the server directly: the chat sends
  /// no read receipt, which clears it too, while its timeline is empty. A
  /// failure is not shown: the room keeps its mark and shows it again once
  /// it is closed.
  Future<void> _clearMarkedUnreadOnOpen(String roomId) async {
    try {
      await Hub.setRoomMarkedUnread(roomId, false);
    } on HubException {
      return;
    }
  }
}

// =============================================================================
// Private widgets
// =============================================================================

typedef _FailureMessage = String Function(AppLocalizations l10n);

enum _NewChatAction { discover, newDirectChat, newRoom }

/// Provides the page's shortcut actions and keeps focus inside them.
///
/// Initially nothing is focused, and a focused widget that goes away hands
/// focus back to its enclosing scope. Without a scope of its own that would be
/// the route's, which sits above these actions, and every shortcut would stop
/// working until something on the page was clicked.
class _ShortcutScope extends StatelessWidget {
  final Map<Type, Action<Intent>> actions;
  final Widget child;

  const _ShortcutScope({required this.actions, required this.child});

  @override
  Widget build(BuildContext context) {
    return Actions(
      actions: actions,
      child: FocusScope(autofocus: true, child: child),
    );
  }
}

/// The ways to start a new conversation, as the bottom sheet of the floating
/// button.
class _NewChatActionsSheet extends StatelessWidget {
  const _NewChatActionsSheet();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: Text(
                  l10n.roomListNewChat,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
            ),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 24),
              leading: const Icon(Icons.person_add_outlined),
              title: Text(l10n.roomListDirectChat),
              subtitle: Text(l10n.roomListDirectChatSubtitle),
              onTap: () =>
                  Navigator.of(context).pop(_NewChatAction.newDirectChat),
            ),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 24),
              leading: const Icon(Icons.group_add_outlined),
              title: Text(l10n.roomListNewRoom),
              subtitle: Text(l10n.roomListNewRoomSubtitle),
              onTap: () => Navigator.of(context).pop(_NewChatAction.newRoom),
            ),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 24),
              leading: const Icon(Icons.explore_outlined),
              title: Text(l10n.roomListDiscover),
              subtitle: Text(l10n.roomListDiscoverSubtitle),
              onTap: () => Navigator.of(context).pop(_NewChatAction.discover),
            ),
          ],
        ),
      ),
    );
  }
}

enum _RoomListSection { chats, spaces, calls }

/// Navigation icon of the Chats destination, badged with the chats that hold
/// unread messages or a pending invite.
class _ChatsIcon extends StatelessWidget {
  final int waitingCount;
  final bool isSelected;

  const _ChatsIcon({required this.waitingCount, this.isSelected = false});

  @override
  Widget build(BuildContext context) {
    return Badge.count(
      count: waitingCount,
      isLabelVisible: waitingCount > 0,
      child: Icon(isSelected ? Icons.chat_bubble : Icons.chat_bubble_outline),
    );
  }
}

/// Navigation icon of the Calls destination, badged with the missed calls
/// the user has not seen.
class _CallsIcon extends StatelessWidget {
  final int unseenMissed;
  final bool isSelected;

  const _CallsIcon({required this.unseenMissed, this.isSelected = false});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Badge.count(
      key: const ValueKey('callsBadge'),
      count: unseenMissed,
      isLabelVisible: unseenMissed > 0,
      backgroundColor: colorScheme.error,
      textColor: colorScheme.onError,
      child: Icon(isSelected ? Icons.call : Icons.call_outlined),
    );
  }
}

/// Navigation icon of the Spaces destination, badged with pending invites.
class _SpacesIcon extends StatelessWidget {
  final int inviteCount;
  final bool isSelected;

  const _SpacesIcon({required this.inviteCount, this.isSelected = false});

  @override
  Widget build(BuildContext context) {
    return Badge(
      isLabelVisible: inviteCount > 0,
      label: Text('$inviteCount'),
      child: Icon(isSelected ? Icons.workspaces : Icons.workspaces_outline),
    );
  }
}

/// Reports a room tile that leaves the list while it holds focus, which would
/// otherwise drop focus back to the top of the page and lose the keyboard
/// user's place in the list.
class _RoomTileFocusHandoff extends StatefulWidget {
  final String roomId;
  final int index;
  final Map<String, FocusNode> focusNodes;
  final void Function(String roomId, int index) onRemovedWhileFocused;
  final Widget child;

  const _RoomTileFocusHandoff({
    super.key,
    required this.roomId,
    required this.index,
    required this.focusNodes,
    required this.onRemovedWhileFocused,
    required this.child,
  });

  @override
  State<_RoomTileFocusHandoff> createState() => _RoomTileFocusHandoffState();
}

class _RoomTileFocusHandoffState extends State<_RoomTileFocusHandoff> {
  final _focusNode = FocusNode(canRequestFocus: false, skipTraversal: true);

  @override
  void initState() {
    super.initState();
    widget.focusNodes[widget.roomId] = _focusNode;
  }

  @override
  void deactivate() {
    if (_focusNode.hasFocus) {
      widget.onRemovedWhileFocused(widget.roomId, widget.index);
    }
    super.deactivate();
  }

  @override
  void dispose() {
    if (widget.focusNodes[widget.roomId] == _focusNode) {
      widget.focusNodes.remove(widget.roomId);
    }
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      Focus(focusNode: _focusNode, child: widget.child);
}

class _SelectableRoomTile extends StatelessWidget {
  final bool isSelected;
  final RoomTile child;

  const _SelectableRoomTile({required this.isSelected, required this.child});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isHighlighted = isSelected && !child.room.isInvited;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: AnimatedContainer(
        // In step with the room fading in next to it.
        duration: Motion.of(context).short3,
        curve: Motion.inPlace,
        decoration: ShapeDecoration(
          // The open room takes the detail pane's surface so it reads as
          // connected to it; tonal containers would hide fallback avatars.
          color: isHighlighted
              ? colorScheme.surface
              : colorScheme.surface.withValues(alpha: 0),
          shape: roomTileShape,
        ),
        child: child,
      ),
    );
  }
}

/// Moves a favourite one place up or down with Ctrl+Shift+arrow (⌘⇧ on
/// Apple platforms) while its row has focus. Screen readers get the same
/// from the reorderable list's own actions.
class _FavouriteMoveShortcuts extends StatelessWidget {
  final TargetPlatform platform;
  final ValueChanged<int> onMove;
  final Widget child;

  const _FavouriteMoveShortcuts({
    super.key,
    required this.platform,
    required this.onMove,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        primaryShortcut(
          LogicalKeyboardKey.arrowUp,
          platform,
          shift: true,
        ): () =>
            onMove(-1),
        primaryShortcut(
          LogicalKeyboardKey.arrowDown,
          platform,
          shift: true,
        ): () =>
            onMove(1),
      },
      child: child,
    );
  }
}

/// A lifted favourite, raised above the list while it is dragged.
///
/// It is on screen exactly as long as the drag, so it reports when it shows
/// up and when it goes.
class _FavouriteDragProxy extends StatefulWidget {
  final RoomSummary room;
  final Animation<double> lift;
  final VoidCallback onShown;
  final VoidCallback onGone;

  const _FavouriteDragProxy({
    required this.room,
    required this.lift,
    required this.onShown,
    required this.onGone,
  });

  @override
  State<_FavouriteDragProxy> createState() => _FavouriteDragProxyState();
}

class _FavouriteDragProxyState extends State<_FavouriteDragProxy> {
  @override
  void initState() {
    super.initState();
    widget.onShown();
  }

  @override
  void dispose() {
    widget.onGone();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: widget.lift,
      builder: (context, child) => Material(
        color: colorScheme.surfaceContainerHigh,
        elevation: Curves.easeOut.transform(widget.lift.value) * 6,
        shape: roomTileShape,
        child: child,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: RoomTile(
          room: widget.room,
          actions: RoomTileActions(onPinToggle: () {}),
        ),
      ),
    );
  }
}

class _RoomListHeader extends StatelessWidget {
  final VoidCallback onSearchAllMessages;
  final VoidCallback onOpenSettings;

  const _RoomListHeader({
    required this.onSearchAllMessages,
    required this.onOpenSettings,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      type: MaterialType.transparency,
      child: SafeArea(
        bottom: false,
        child: Container(
          height: kToolbarHeight,
          padding: const EdgeInsetsDirectional.only(start: 16, end: 4),
          child: Row(
            children: [
              Expanded(
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: SyncStatusTitle(
                    style: Theme.of(context).textTheme.titleLarge
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
              ),
              const TransfersButton(),
              IconButton(
                tooltip: context.l10n.globalSearchTitle,
                icon: const Icon(Icons.manage_search),
                onPressed: onSearchAllMessages,
              ),
              IconButton(
                tooltip: context.l10n.settingsTitle,
                icon: const Icon(Icons.settings),
                onPressed: onOpenSettings,
              ),
              AccountSwitcherButton(onManageAccount: onOpenSettings),
            ],
          ),
        ),
      ),
    );
  }
}

class _ChatPlaceholder extends StatelessWidget {
  const _ChatPlaceholder();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color: colorScheme.secondaryContainer,
                  shape: BoxShape.circle,
                ),
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Icon(
                    Icons.forum_outlined,
                    size: 48,
                    color: colorScheme.onSecondaryContainer,
                  ),
                ),
              ),
              const SizedBox(height: 24),
              Text(
                context.l10n.roomListSelectRoomTitle,
                style: Theme.of(context).textTheme.headlineSmall
                    ?.copyWith(fontWeight: FontWeight.w600),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),
              Text(
                context.l10n.roomListSelectRoomMessage,
                style: Theme.of(context).textTheme.bodyLarge
                    ?.copyWith(color: colorScheme.onSurfaceVariant),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Leads from a query in the room search bar to the messages that have it.
class _SearchMessagesEntry extends StatelessWidget {
  final String query;
  final VoidCallback onTap;

  const _SearchMessagesEntry({required this.query, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
      leading: CircleAvatar(
        backgroundColor: colorScheme.secondaryContainer,
        foregroundColor: colorScheme.onSecondaryContainer,
        child: const Icon(Icons.manage_search),
      ),
      title: Text(
        context.l10n.roomListSearchMessages(query),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: onTap,
    );
  }
}

class _NoSearchResultsState extends StatelessWidget {
  final String query;
  final Set<RoomListFilter> filters;
  final String? folder;

  const _NoSearchResultsState({
    required this.query,
    required this.filters,
    this.folder,
  });

  String _title(AppLocalizations l10n, String trimmedQuery) {
    if (trimmedQuery.isNotEmpty) {
      return l10n.roomListNoResultsForQuery(trimmedQuery);
    }
    if (filters.isEmpty) {
      return folder == null ? l10n.roomListNoResults : l10n.roomListFolderEmpty;
    }
    if (filters.length > 1 || folder != null) {
      return l10n.roomListFilterNoMatches;
    }
    return switch (filters.single) {
      RoomListFilter.unread => l10n.roomListFilterNoUnread,
      RoomListFilter.mentions => l10n.roomListFilterNoMentions,
      RoomListFilter.direct => l10n.roomListFilterNoDirect,
      RoomListFilter.rooms => l10n.roomListFilterNoRooms,
      RoomListFilter.pinned => l10n.roomListFilterNoPinned,
      RoomListFilter.lowPriority => l10n.roomListFilterNoLowPriority,
      RoomListFilter.invites => l10n.roomListFilterNoInvites,
    };
  }

  @override
  Widget build(BuildContext context) {
    return StatusView(
      icon: Icons.search_off,
      title: _title(context.l10n, query.trim()),
      message: filters.isEmpty && folder == null
          ? context.l10n.roomListNoResultsHint
          : context.l10n.roomListFilterEmptyHint,
    );
  }
}
