import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/darwin_platform.dart';
import 'package:meteor/services/notification_avatar.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/services/native/hub.dart';

/// Tracks room summary updates and shows local notifications for new messages.
///
/// Uses [HubEvents.roomList] and [HubEvents.roomSummary] as the signal source
/// while the app process is alive. Filtering (active room, lifecycle, own
/// messages, settings) lives here; platform presentation is delegated to
/// [NotificationService].
class NotificationCoordinator {
  NotificationCoordinator({
    required this._settings,
    NotificationService? notificationService,
  }) : _notifications = notificationService ?? NotificationService.instance;

  final AppSettingsController _settings;
  final NotificationService _notifications;

  final Map<String, _RoomNotificationSnapshot> _snapshots = {};
  final Set<String> _pendingReadRoomIds = <String>{};

  StreamSubscription<List<RoomSummary>>? _roomListSubscription;
  StreamSubscription<RoomSummary>? _roomSummarySubscription;
  StreamSubscription<String>? _tapSubscription;

  AppLifecycleState _lifecycle = AppLifecycleState.resumed;
  String? _activeRoomId;
  String? _launchTapRoomId;
  bool _isAuthenticated = false;
  bool _sessionSettled = false;
  bool _baselineReady = false;
  bool _started = false;
  void Function(String roomId)? onOpenRoom;

  bool get isAuthenticated => _isAuthenticated;
  String? get activeRoomId => _activeRoomId;

  Future<void> start() async {
    if (_started) {
      return;
    }
    _started = true;

    _tapSubscription = _notifications.onNotificationTapped.listen(
      _handleNotificationTap,
    );
    await _notifications.init();
    _settings.addListener(_applyNotificationLanguage);
    _applyNotificationLanguage();
    _roomListSubscription = HubEvents.roomList.listen(_handleRoomList);
    _roomSummarySubscription = HubEvents.roomSummary.listen(_handleRoomSummary);
  }

  Future<void> stop() async {
    _started = false;
    _settings.removeListener(_applyNotificationLanguage);
    _isAuthenticated = false;
    _baselineReady = false;
    _activeRoomId = null;
    _launchTapRoomId = null;
    _snapshots.clear();
    _pendingReadRoomIds.clear();
    NotificationAvatarLoader.instance.clear();
    await _roomListSubscription?.cancel();
    await _roomSummarySubscription?.cancel();
    await _tapSubscription?.cancel();
    _roomListSubscription = null;
    _roomSummarySubscription = null;
    _tapSubscription = null;
    await _notifications.cancelAll();
  }

  void setAuthenticated(bool authenticated) {
    _sessionSettled = true;
    if (!authenticated) {
      _launchTapRoomId = null;
    }
    if (_isAuthenticated == authenticated) {
      return;
    }
    _isAuthenticated = authenticated;
    if (!authenticated) {
      _baselineReady = false;
      _activeRoomId = null;
      _snapshots.clear();
      _pendingReadRoomIds.clear();
      NotificationAvatarLoader.instance.clear();
      unawaited(_notifications.cancelAll());
      unawaited(DarwinPlatform.setBadgeCount(0));
      return;
    }

    // Wait for the next room list before notifying so session restore does not
    // replay every unread room as a fresh message.
    _baselineReady = false;
    unawaited(_notifications.requestPermission());

    final launchTapRoomId = _launchTapRoomId;
    _launchTapRoomId = null;
    if (launchTapRoomId != null) {
      onOpenRoom?.call(launchTapRoomId);
    }
  }

  void _handleNotificationTap(String roomId) {
    // A cold-launch tap arrives while the session is still being restored;
    // the app only opens rooms once it is authenticated. Once no session
    // could be restored, the tap belongs to an account that is gone.
    if (!_isAuthenticated) {
      if (!_sessionSettled) {
        _launchTapRoomId = roomId;
      }
      return;
    }
    onOpenRoom?.call(roomId);
  }

  AppLocalizations get _l10n => appLocalizationsFor(_settings.language);

  void _applyNotificationLanguage() {
    unawaited(_notifications.setLocalizations(_l10n));
  }

  void setLifecycle(AppLifecycleState state) {
    _lifecycle = state;
  }

  void setActiveRoom(String? roomId) {
    _activeRoomId = roomId;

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

    // A room the user followed to its new version is hidden from the room
    // list, so it neither counts towards the badge nor keeps notifications.
    final rooms = allRooms
        .where((room) => !room.isOutdatedVersion)
        .toList(growable: false);

    // Keep the app icon badge equal to the server-side unread notification
    // count that pushes carry, so reading a room while the app is open
    // clears what the push set.
    unawaited(
      DarwinPlatform.setBadgeCount(
        rooms.fold(0, (total, room) => total + room.unreadCount),
      ),
    );

    final nextSnapshots = <String, _RoomNotificationSnapshot>{};
    for (final room in rooms) {
      nextSnapshots[room.id] = _snapshotFromRoom(room);
    }

    if (!_baselineReady) {
      _snapshots
        ..clear()
        ..addAll(nextSnapshots);
      _baselineReady = true;
      return;
    }

    for (final room in rooms) {
      _evaluateRoom(room);
    }

    final removedRoomIds = _snapshots.keys
        .where((roomId) => !nextSnapshots.containsKey(roomId))
        .toList(growable: false);
    for (final roomId in removedRoomIds) {
      _snapshots.remove(roomId);
      _pendingReadRoomIds.remove(roomId);
      unawaited(_notifications.cancelRoom(roomId));
    }
  }

  void _handleRoomSummary(RoomSummary room) {
    if (!_isAuthenticated) {
      return;
    }

    if (room.isOutdatedVersion) {
      _snapshots.remove(room.id);
      _pendingReadRoomIds.remove(room.id);
      unawaited(_notifications.cancelRoom(room.id));
      return;
    }

    if (!_baselineReady) {
      _snapshots[room.id] = _snapshotFromRoom(room);
      return;
    }

    _evaluateRoom(room);
  }

  void _evaluateRoom(RoomSummary room) {
    final previous = _snapshots[room.id];
    final next = _snapshotFromRoom(room);
    _snapshots[room.id] = next;

    if (previous == null) {
      return;
    }

    if (room.unreadCount == 0) {
      _pendingReadRoomIds.remove(room.id);
      unawaited(_notifications.cancelRoom(room.id));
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

    final lastMessage = room.lastMessage;
    if (lastMessage == null || lastMessage.isOwnMessage) {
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

    // Prefer unread/mention bumps. Also accept a newer latest message so a
    // second message in an already-unread room still updates the
    // notification. Only stable identifiers are compared: the preview is
    // worded in the app language and changes along with it.
    if (!unreadIncreased && !mentionIncreased && !newerOrChangedUnreadMessage) {
      return;
    }

    if (!_settings.notificationsEnabled) {
      return;
    }

    if (_isAppInForeground &&
        !_settings.notifyWhenAppInForeground &&
        room.id != _activeRoomId) {
      return;
    }

    // The room's mention count stays above zero while any older mention is
    // unread, so it cannot tell whether this update brought a new one.
    final isMention = lastMessage.isMention || mentionIncreased;
    if (!_roomAllows(room.notificationMode, isMention: isMention)) {
      return;
    }

    final body = _notificationBody(
      roomName: room.name,
      lastMessage: lastMessage,
      isMention: isMention,
    );

    unawaited(
      _notifications.showMessage(
        roomId: room.id,
        roomName: room.name,
        body: body,
        isMention: isMention,
        avatarUrl: room.avatarUrl,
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

  _RoomNotificationSnapshot _snapshotFromRoom(RoomSummary room) {
    return _RoomNotificationSnapshot(
      unreadCount: room.unreadCount,
      unreadMentionsCount: room.unreadMentionsCount,
      lastMessageEventId: room.lastMessage?.eventId,
      lastMessageTimestamp: room.lastMessage?.timestamp,
    );
  }

  String _notificationBody({
    required String roomName,
    required RoomMessageBrief lastMessage,
    required bool isMention,
  }) {
    final l10n = _l10n;
    final content = lastMessage.preview.describe(l10n).trim();
    final preview = content.isEmpty ? l10n.notificationNewMessage : content;
    final sender = lastMessage.senderName.trim();

    // `System` and `You` are sender names the native layer uses for events
    // without a human sender, not UI text. Room events already name whoever
    // caused them.
    if (lastMessage.preview.isRoomEvent ||
        sender.isEmpty ||
        sender == roomName ||
        sender == 'System' ||
        sender == 'You') {
      return isMention ? l10n.notificationMentionBody(preview) : preview;
    }

    final body = l10n.notificationSenderBody(sender, preview);
    return isMention ? l10n.notificationMentionBody(body) : body;
  }
}

class _RoomNotificationSnapshot {
  const _RoomNotificationSnapshot({
    required this.unreadCount,
    required this.unreadMentionsCount,
    required this.lastMessageEventId,
    required this.lastMessageTimestamp,
  });

  final int unreadCount;
  final int unreadMentionsCount;
  final String? lastMessageEventId;
  final DateTime? lastMessageTimestamp;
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
