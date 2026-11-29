import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/services/app_icon_badge.dart';
import 'package:meteor/services/call/call_alerts.dart' as call_alerts;
import 'package:meteor/services/darwin_platform.dart';
import 'package:meteor/services/notification_avatar.dart';
import 'package:meteor/services/notification_conversation.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/notification_text.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/unread_badge.dart';

/// Tells the platform how pushes show while the app is in front.
typedef ForegroundRuleTeller = Future<void> Function({
  required bool notifies,
  required String? openRoomId,
  required String? accountId,
});

/// Tracks room summary updates and shows local notifications for new messages.
///
/// Uses [HubEvents.roomList] and [HubEvents.roomSummary] as the signal source
/// while the app process is alive. Filtering (active room, lifecycle, own
/// messages, settings) lives here; platform presentation is delegated to
/// [NotificationService].
class NotificationCoordinator {
  NotificationCoordinator({
    required this._settings,
    required this._taps,
    NotificationService? notificationService,
    AppIconBadge? appIconBadge,
    bool Function(IncomingCallKind kind)? callAlertsTellOf,
    ForegroundRuleTeller? tellForegroundRule,
    String? Function()? runningAccountId,
  }) : _notifications = notificationService ?? NotificationService.instance,
       _tellForegroundRule =
           tellForegroundRule ?? DarwinPlatform.setForegroundRule,
       _runningAccountId =
           runningAccountId ??
           (() => MeteorNative.foregroundAccountIdIfRunning),
       _appIconBadge = appIconBadge ?? AppIconBadge.forPlatform(),
       _callAlertsTellOf = callAlertsTellOf ?? call_alerts.callAlertsTellOf;

  final AppSettingsController _settings;
  final NotificationTapRouter _taps;
  final NotificationService _notifications;
  final AppIconBadge _appIconBadge;
  final bool Function(IncomingCallKind kind) _callAlertsTellOf;
  final ForegroundRuleTeller _tellForegroundRule;
  final String? Function() _runningAccountId;
  late final UnreadBadge _unreadBadge = UnreadBadge(
    icon: _appIconBadge,
    localizations: () => _l10n,
  );

  final Map<String, _RoomNotificationSnapshot> _snapshots = {};
  final Set<String> _pendingReadRoomIds = <String>{};

  /// The rooms whose latest message is a call that rings, as last summed up.
  final Map<String, RoomSummary> _ringingRooms = {};
  late bool _callsEnabled = _settings.callsEnabled;

  StreamSubscription<List<RoomSummary>>? _roomListSubscription;
  StreamSubscription<RoomSummary>? _roomSummarySubscription;
  StreamSubscription<SyncStatus>? _syncSubscription;
  StreamSubscription<NotificationTarget>? _tapSubscription;

  AppLifecycleState _lifecycle = AppLifecycleState.resumed;
  String? _activeRoomId;
  bool _isAuthenticated = false;
  bool _baselineReady = false;
  bool _started = false;

  /// Whether sync has caught up. Until then a room's state is what was cached
  /// when the app last ran, which says nothing about a notification that a
  /// push put up since.
  bool _roomsAreFresh = false;

  /// Moves on when the session ends, so a room list requested during it is
  /// not taken for the next account's: without a client the answer is empty.
  int _session = 0;

  bool get isAuthenticated => _isAuthenticated;
  String? get activeRoomId => _activeRoomId;

  /// Subscribes before awaiting anything, so a [stop] while the plugin is
  /// still initializing cancels every subscription this call made.
  Future<void> start() async {
    if (_started) {
      return;
    }
    _started = true;

    _tapSubscription = _notifications.onNotificationTapped.listen(_taps.open);
    _settings.addListener(_applyNotificationLanguage);
    _applyNotificationLanguage();
    _callsEnabled = _settings.callsEnabled;
    _settings.addListener(_handOverRingsOnCallsSwitch);
    _settings.addListener(_applyForegroundRule);
    _applyForegroundRule();
    _roomListSubscription = HubEvents.roomList.listen(_handleRoomList);
    _roomSummarySubscription = HubEvents.roomSummary.listen(_handleRoomSummary);
    _syncSubscription = HubEvents.syncState.listen(_handleSyncStatus);
    _notifications.watchBackgroundReplies();
    await _notifications.init();
  }

  Future<void> stop() async {
    _started = false;
    _settings.removeListener(_applyNotificationLanguage);
    _settings.removeListener(_handOverRingsOnCallsSwitch);
    _settings.removeListener(_applyForegroundRule);
    _isAuthenticated = false;
    _session++;
    _baselineReady = false;
    _roomsAreFresh = false;
    _activeRoomId = null;
    _snapshots.clear();
    _ringingRooms.clear();
    _pendingReadRoomIds.clear();
    _unreadBadge.clear();
    NotificationAvatarLoader.instance.clear();
    // Taken synchronously so a start() during the awaits below keeps the
    // subscriptions it makes.
    final subscriptions = [
      _roomListSubscription,
      _roomSummarySubscription,
      _syncSubscription,
      _tapSubscription,
    ];
    _roomListSubscription = null;
    _roomSummarySubscription = null;
    _syncSubscription = null;
    _tapSubscription = null;
    await Future.wait([
      for (final subscription in subscriptions)
        if (subscription != null) subscription.cancel(),
      _notifications.cancelAll(),
    ]);
  }

  void setAuthenticated(bool authenticated) {
    if (_isAuthenticated == authenticated) {
      return;
    }
    _isAuthenticated = authenticated;
    _roomsAreFresh = false;
    _applyForegroundRule();
    if (!authenticated) {
      _session++;
      _baselineReady = false;
      _activeRoomId = null;
      _snapshots.clear();
      _ringingRooms.clear();
      _pendingReadRoomIds.clear();
      unawaited(_notifications.cancelAll());
      _unreadBadge.clear();
      return;
    }

    // Wait for the next room list before notifying so session restore does not
    // replay every unread room as a fresh message.
    _baselineReady = false;
    unawaited(_notifications.requestPermission());
  }

  /// Forgets each room's latest message, so the next summary of every room
  /// is taken as it is rather than as news. Hiding or showing unknown events
  /// changes which message is a room's latest, which is nothing new.
  void rebaseline() {
    _snapshots.clear();
  }

  AppLocalizations get _l10n => appLocalizationsFor(_settings.language);

  /// Pushes the system shows while the app is in front follow the rules of
  /// [_tellOf], or a push the notification service extension marked would
  /// alert nobody, as the app then takes it as told of.
  void _applyForegroundRule() {
    unawaited(
      _tellForegroundRule(
        notifies:
            _settings.notificationsEnabled &&
            _settings.notifyWhenAppInForeground,
        openRoomId: _activeRoomId,
        accountId: _runningAccountId(),
      ),
    );
  }

  void _applyNotificationLanguage() {
    unawaited(_notifications.setLocalizations(_l10n));
    _unreadBadge.refreshDescription();
  }

  void setLifecycle(AppLifecycleState state) {
    final cameBack =
        state == AppLifecycleState.resumed &&
        _lifecycle != AppLifecycleState.resumed;
    _lifecycle = state;
    final openRoomId = _activeRoomId;
    if (cameBack && openRoomId != null) {
      unawaited(_notifications.cancelRoom(openRoomId));
    }
    if (cameBack && _isAuthenticated && _appIconBadge.isSetByPushes) {
      _reclaimBadge();
    }
  }

  /// Takes the icon back from the pushes that set it while the app was away.
  /// Reads the room list because sync tells nothing when nothing has changed.
  void _reclaimBadge() {
    _unreadBadge.distrustIcon();
    final rooms = Hub.roomList();
    if (rooms != null && _unreadBadge.awaitsRooms) {
      _unreadBadge.setRooms(rooms.where(_isListed));
    }
  }

  /// A room the user followed to its new version is hidden from the room
  /// list, so it neither counts towards the badge nor keeps notifications.
  bool _isListed(RoomSummary room) => !room.isOutdatedVersion;

  void setActiveRoom(String? roomId) {
    _activeRoomId = roomId;
    _applyForegroundRule();

    if (roomId != null) {
      // The snapshot intentionally keeps the pre-open unread count: the server
      // count only drops once our read receipt is echoed back, so a stale
      // re-emission must compare as "not increased" rather than as new mail.
      // The room stays in the pending set after it is closed until the count
      // reaches zero.
      _pendingReadRoomIds.add(roomId);
      unawaited(_notifications.cancelRoom(roomId));
    }
  }

  void _handleRoomList(List<RoomSummary> allRooms) {
    if (!_isAuthenticated) {
      return;
    }

    final rooms = allRooms.where(_isListed).toList(growable: false);

    _unreadBadge.setRooms(rooms);

    final nextSnapshots = <String, _RoomNotificationSnapshot>{};
    for (final room in rooms) {
      nextSnapshots[room.id] = _snapshotFromRoom(room);
    }

    if (!_baselineReady) {
      _snapshots
        ..clear()
        ..addAll(nextSnapshots);
      _baselineReady = true;
      if (_roomsAreFresh) {
        _clearNotificationsOfReadRooms();
      } else {
        unawaited(_catchUpWithSync());
      }
      return;
    }

    for (final room in rooms) {
      _evaluateRoom(room);
    }

    final removedRoomIds = _snapshots.keys
        .where((roomId) => !nextSnapshots.containsKey(roomId))
        .toList(growable: false);
    for (final roomId in removedRoomIds) {
      _forgetRoom(roomId);
    }
  }

  /// Sync may have caught up before this session's first room list.
  Future<void> _catchUpWithSync() async {
    final session = _session;
    final SyncStatus status;
    try {
      status = await Hub.syncState();
    } on HubException {
      // The next sync state event says the same.
      return;
    }
    if (session == _session) {
      _handleSyncStatus(status);
    }
  }

  void _handleSyncStatus(SyncStatus status) {
    final caughtUp = status.state == SyncState.idle;
    final hadCaughtUp = _roomsAreFresh;
    _roomsAreFresh = caughtUp && _isAuthenticated;
    if (_roomsAreFresh && !hadCaughtUp && _baselineReady) {
      _clearNotificationsOfReadRooms();
    }
  }

  /// What was read while nothing here watched left its notification up.
  void _clearNotificationsOfReadRooms() {
    final readRooms = {
      for (final MapEntry(key: roomId, value: room) in _snapshots.entries)
        if (room.unreadCount == 0)
          roomId: ReadRoom(
            latestEventId: room.lastMessageEventId,
            latestTimestamp: room.lastMessageTimestamp,
          ),
    };
    unawaited(_notifications.cancelReadRooms(readRooms));
  }

  void _forgetRoom(String roomId) {
    _snapshots.remove(roomId);
    _ringingRooms.remove(roomId);
    _pendingReadRoomIds.remove(roomId);
    _unreadBadge.forgetRoom(roomId);
    NotificationAvatarLoader.instance.forgetRoom(roomId);
    unawaited(_notifications.cancelRoom(roomId));
  }

  void _handleRoomSummary(RoomSummary room) {
    if (!_isAuthenticated) {
      return;
    }

    if (room.isOutdatedVersion) {
      _forgetRoom(room.id);
      return;
    }

    _unreadBadge.updateRoom(room);

    if (!_baselineReady) {
      _snapshots[room.id] = _snapshotFromRoom(room);
      return;
    }

    _evaluateRoom(room);
  }

  void _evaluateRoom(RoomSummary room) {
    final previous = _snapshots[room.id];
    final next = _snapshotFromRoom(
      room,
      notifiedEventId: previous?.notifiedEventId,
      notifiedUndecrypted: previous?.notifiedUndecrypted ?? false,
      notificationShown: previous?.notificationShown ?? false,
    );
    _snapshots[room.id] = next;
    if (room.latestMessage?.ringing != null) {
      _ringingRooms[room.id] = room;
    } else {
      _ringingRooms.remove(room.id);
    }

    if (previous == null) {
      return;
    }

    if (room.unreadCount == 0) {
      _pendingReadRoomIds.remove(room.id);
      if (_roomsAreFresh || !_notifications.keepsNotificationsUp) {
        unawaited(_notifications.cancelReadRoom(room.id));
      }
      return;
    }

    if (_pendingReadRoomIds.contains(room.id) &&
        room.unreadCount <= previous.unreadCount) {
      return;
    }

    if (room.id == _activeRoomId && _isAppInForeground) {
      unawaited(_notifications.cancelRoom(room.id));
      return;
    }

    final lastMessage = room.latestMessage;
    if (lastMessage == null || lastMessage.isOwnMessage) {
      return;
    }

    // Everything but what it says is known, so the row goes out; what the
    // summary without this mark brings is news against what came before.
    if (lastMessage.awaitsKey) {
      _snapshots[room.id] = previous;
      return;
    }

    if (lastMessage.ringing case final kind? when _alertsTellOf(kind)) {
      _snapshots[room.id] = next.withNotified(
        lastMessage.eventId,
        undecrypted: false,
        shown: false,
      );
      // A key, or the caller's membership, may come only after the message
      // was shown: the call's alerts tell of it now.
      if (previous.notificationShown &&
          lastMessage.eventId == previous.notifiedEventId) {
        unawaited(
          _notifications.withdrawMessage(
            _notificationOf(
              room,
              lastMessage,
              isMention: lastMessage.isMention,
            ),
          ),
        );
      }
      return;
    }

    final unreadIncreased = room.unreadCount > previous.unreadCount;
    final mentionIncreased =
        room.unreadMentionsCount > previous.unreadMentionsCount;
    final messageChanged =
        !lastMessage.isReplacement &&
        (lastMessage.timestamp != previous.lastMessageTimestamp ||
            lastMessage.eventId != previous.lastMessageEventId);
    final newerOrChangedUnreadMessage =
        messageChanged &&
        (previous.lastMessageTimestamp == null ||
            !lastMessage.timestamp.isBefore(previous.lastMessageTimestamp!));
    final decrypted =
        previous.lastMessageUndecrypted &&
        !_isUndecrypted(lastMessage) &&
        lastMessage.eventId == previous.lastMessageEventId;
    final countsRose = unreadIncreased || mentionIncreased;

    // Only the latest message says what there is to notify about. Counts are
    // written before the timeline this summary's message comes from catches
    // up, so a rise alone may be describing a message that is yet to show up.
    // Also accept a newer latest message so a second message in an
    // already-unread room still updates the notification. Only stable
    // identifiers are compared: the preview is worded in the app language and
    // changes along with it.
    final isNews =
        newerOrChangedUnreadMessage ||
        (countsRose && (messageChanged || decrypted));
    if (!isNews) {
      if (countsRose) {
        _snapshots[room.id] = next.withCountsOf(previous);
      } else if (previous.notifiedUndecrypted &&
          !_isUndecrypted(lastMessage) &&
          lastMessage.eventId == previous.notifiedEventId) {
        // A key may come after its message, which sync brings separately: the
        // notification is up by then, and only here does it get to read well.
        _snapshots[room.id] = next.withNotified(
          lastMessage.eventId,
          undecrypted: false,
          shown: true,
        );
        unawaited(
          _notifications.replaceMessage(
            _notificationOf(
              room,
              lastMessage,
              isMention: lastMessage.isMention,
            ),
          ),
        );
      }
      return;
    }

    // Summaries built concurrently can arrive out of order, which brings an
    // already announced message back as if it were newer.
    if (!decrypted &&
        lastMessage.eventId != null &&
        lastMessage.eventId == previous.notifiedEventId) {
      return;
    }

    // The room's mention count stays above zero while any older mention is
    // unread, so it cannot tell whether this update brought a new one.
    _tellOf(
      room,
      lastMessage,
      next,
      isMention: lastMessage.isMention || mentionIncreased,
    );
  }

  /// [inPlaceOfWithdrawn] for a message the call alerts no longer tell of,
  /// which a notification may have told of before they took over.
  void _tellOf(
    RoomSummary room,
    RoomMessageBrief lastMessage,
    _RoomNotificationSnapshot snapshot, {
    required bool isMention,
    bool inPlaceOfWithdrawn = false,
  }) {
    if (!_settings.notificationsEnabled) {
      return;
    }

    if (_isAppInForeground &&
        !_settings.notifyWhenAppInForeground &&
        room.id != _activeRoomId) {
      return;
    }

    if (!_roomAllows(room.notificationMode, isMention: isMention)) {
      return;
    }

    _snapshots[room.id] = snapshot.withNotified(
      lastMessage.eventId,
      undecrypted: _isUndecrypted(lastMessage),
      shown: true,
    );

    unawaited(
      _notifications.showMessage(
        _notificationOf(room, lastMessage, isMention: isMention),
        inPlaceOfWithdrawn: inPlaceOfWithdrawn,
      ),
    );
  }

  bool _alertsTellOf(IncomingCallKind kind) =>
      _settings.callsEnabled && _callAlertsTellOf(kind);

  /// Turned on, calls tell of a ringing call with alerts of their own, which
  /// take over from the message told of it; turned off, those alerts are
  /// gone and the message is told of instead.
  void _handOverRingsOnCallsSwitch() {
    final enabled = _settings.callsEnabled;
    if (enabled == _callsEnabled) return;
    _callsEnabled = enabled;
    if (!_isAuthenticated || !_baselineReady) return;
    for (final room in [..._ringingRooms.values]) {
      _handOverRing(room);
    }
  }

  void _handOverRing(RoomSummary room) {
    final snapshot = _snapshots[room.id];
    final lastMessage = room.latestMessage;
    final kind = lastMessage?.ringing;
    if (snapshot == null ||
        lastMessage == null ||
        kind == null ||
        lastMessage.eventId != snapshot.notifiedEventId) {
      return;
    }
    if (_alertsTellOf(kind)) {
      if (!snapshot.notificationShown) return;
      _snapshots[room.id] = snapshot.withNotified(
        lastMessage.eventId,
        undecrypted: false,
        shown: false,
      );
      unawaited(
        _notifications.withdrawMessage(
          _notificationOf(room, lastMessage, isMention: lastMessage.isMention),
        ),
      );
    } else if (!snapshot.notificationShown &&
        room.unreadCount > 0 &&
        !(room.id == _activeRoomId && _isAppInForeground)) {
      _tellOf(
        room,
        lastMessage,
        snapshot,
        isMention: lastMessage.isMention,
        inPlaceOfWithdrawn: true,
      );
    }
  }

  RoomNotification _notificationOf(
    RoomSummary room,
    RoomMessageBrief lastMessage, {
    required bool isMention,
  }) {
    final sender = lastMessage.isSystem ? null : lastMessage.senderName;
    String wordedFor({required bool isDirect}) => notificationBody(
      _l10n,
      preview: lastMessage.preview,
      sender: sender,
      roomName: room.name,
      isDirect: isDirect,
      isMention: isMention,
    );

    return RoomNotification(
      roomId: room.id,
      roomName: room.name,
      isDirect: room.isDirect,
      isMention: isMention,
      eventId: lastMessage.eventId,
      avatarUrl: room.avatarUrl,
      senderAvatarUrl: lastMessage.senderAvatarUrl,
      isUnreadable: _isUndecrypted(lastMessage),
      line: NotificationLine(
        senderId: lastMessage.senderId,
        senderName: lastMessage.senderName,
        text: wordedFor(isDirect: true),
        body: wordedFor(isDirect: room.isDirect),
        timestamp: lastMessage.timestamp,
        eventId: lastMessage.eventId,
      ),
    );
  }

  /// The global switches only narrow a room's own mode, never widen it: a
  /// room set to all messages still notifies only for mentions while the
  /// global "mentions only" is on, and a muted room never notifies.
  bool _roomAllows(RoomNotificationMode mode, {required bool isMention}) {
    return switch (mode) {
      RoomNotificationMode.mute => false,
      RoomNotificationMode.mentionsOnly => isMention,
      RoomNotificationMode.allMessages =>
        isMention || !_settings.notifyMentionsOnly,
    };
  }

  bool get _isAppInForeground {
    return _lifecycle == AppLifecycleState.resumed;
  }

  bool _isUndecrypted(RoomMessageBrief message) =>
      message.preview.type == MessagePreviewType.unableToDecrypt;

  _RoomNotificationSnapshot _snapshotFromRoom(
    RoomSummary room, {
    String? notifiedEventId,
    bool notifiedUndecrypted = false,
    bool notificationShown = false,
  }) {
    final lastMessage = room.latestMessage;
    return _RoomNotificationSnapshot(
      unreadCount: room.unreadCount,
      unreadMentionsCount: room.unreadMentionsCount,
      lastMessageEventId: lastMessage?.eventId,
      lastMessageTimestamp: lastMessage?.timestamp,
      lastMessageUndecrypted:
          lastMessage != null && _isUndecrypted(lastMessage),
      notifiedEventId: notifiedEventId,
      notifiedUndecrypted: notifiedUndecrypted,
      notificationShown: notificationShown,
    );
  }
}

class _RoomNotificationSnapshot {
  const _RoomNotificationSnapshot({
    required this.unreadCount,
    required this.unreadMentionsCount,
    required this.lastMessageEventId,
    required this.lastMessageTimestamp,
    required this.lastMessageUndecrypted,
    required this.notifiedEventId,
    required this.notifiedUndecrypted,
    required this.notificationShown,
  });

  final int unreadCount;
  final int unreadMentionsCount;
  final String? lastMessageEventId;
  final DateTime? lastMessageTimestamp;
  final bool lastMessageUndecrypted;

  /// The latest message a notification was shown for, or that the call
  /// alerts tell of.
  final String? notifiedEventId;

  /// Whether that notification says its message could not be read.
  final bool notifiedUndecrypted;

  /// Whether a notification of that message is up, which the call alerts
  /// have yet to take over.
  final bool notificationShown;

  /// Keeps the rise from [earlier]'s counts unconsumed, so that the message
  /// behind it is still recognized as unread once it arrives.
  _RoomNotificationSnapshot withCountsOf(_RoomNotificationSnapshot earlier) {
    return _RoomNotificationSnapshot(
      unreadCount: earlier.unreadCount,
      unreadMentionsCount: earlier.unreadMentionsCount,
      lastMessageEventId: lastMessageEventId,
      lastMessageTimestamp: lastMessageTimestamp,
      lastMessageUndecrypted: lastMessageUndecrypted,
      notifiedEventId: notifiedEventId,
      notifiedUndecrypted: notifiedUndecrypted,
      notificationShown: notificationShown,
    );
  }

  _RoomNotificationSnapshot withNotified(
    String? eventId, {
    required bool undecrypted,
    required bool shown,
  }) {
    return _RoomNotificationSnapshot(
      unreadCount: unreadCount,
      unreadMentionsCount: unreadMentionsCount,
      lastMessageEventId: lastMessageEventId,
      lastMessageTimestamp: lastMessageTimestamp,
      lastMessageUndecrypted: lastMessageUndecrypted,
      notifiedEventId: eventId,
      notifiedUndecrypted: undecrypted,
      notificationShown: shown,
    );
  }
}

/// Exposes the app-wide [NotificationCoordinator] below the root widget.
class NotificationCoordinatorScope extends InheritedWidget {
  const NotificationCoordinatorScope({
    required this.coordinator,
    required super.child,
    super.key,
  });

  final NotificationCoordinator coordinator;

  static NotificationCoordinator of(BuildContext context) {
    final scope = context
        .dependOnInheritedWidgetOfExactType<NotificationCoordinatorScope>();
    assert(
      scope != null,
      'NotificationCoordinatorScope was not found in the widget tree.',
    );
    return scope!.coordinator;
  }

  @override
  bool updateShouldNotify(NotificationCoordinatorScope oldWidget) {
    return coordinator != oldWidget.coordinator;
  }
}
