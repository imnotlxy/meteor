import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/rust_mappers.dart';
import 'package:meteor/services/notification_avatar.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/src/bindings/bindings.dart';
import 'package:rinf/rinf.dart';

/// Tracks room summary updates and shows local notifications for new messages.
///
/// Uses [RoomSummaryUpdateResponse] and [RoomListResponse] as the signal source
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

  StreamSubscription<RustSignalPack<RoomListResponse>>? _roomListSubscription;
  StreamSubscription<RustSignalPack<RoomSummaryUpdateResponse>>?
  _roomSummarySubscription;
  StreamSubscription<String>? _tapSubscription;

  AppLifecycleState _lifecycle = AppLifecycleState.resumed;
  String? _activeRoomId;
  bool _isAuthenticated = false;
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

    await _notifications.init();
    _tapSubscription = _notifications.onNotificationTapped.listen((roomId) {
      onOpenRoom?.call(roomId);
    });
    _roomListSubscription = RoomListResponse.rustSignalStream.listen((
      signalPack,
    ) {
      _handleRoomList(signalPack.message.toUiModels());
    });
    _roomSummarySubscription = RoomSummaryUpdateResponse.rustSignalStream
        .listen((signalPack) {
          _handleRoomSummary(signalPack.message.room.toUiModel());
        });
  }

  Future<void> stop() async {
    _started = false;
    _isAuthenticated = false;
    _baselineReady = false;
    _activeRoomId = null;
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
      return;
    }

    // Wait for the next room list before notifying so session restore does not
    // replay every unread room as a fresh message.
    _baselineReady = false;
    NotificationAvatarLoader.instance.ensureListening();
    unawaited(_notifications.requestPermission());
  }

  void setLifecycle(AppLifecycleState state) {
    _lifecycle = state;
  }

  void setActiveRoom(String? roomId) {
    final previousRoomId = _activeRoomId;
    _activeRoomId = roomId;

    if (roomId != null) {
      _pendingReadRoomIds.add(roomId);
      final snapshot = _snapshots[roomId];
      if (snapshot != null) {
        _snapshots[roomId] = snapshot.copyWith(
          unreadCount: 0,
          unreadMentionsCount: 0,
        );
      }
      unawaited(_notifications.cancelRoom(roomId));
    }

    if (previousRoomId != null &&
        previousRoomId != roomId &&
        _pendingReadRoomIds.contains(previousRoomId)) {
      // Keep the previous room suppressed until the server unread count
      // catches up after mark-as-read.
    }
  }

  void _handleRoomList(List<RoomSummary> rooms) {
    if (!_isAuthenticated) {
      return;
    }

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
      _evaluateRoom(room, isBaselineSeed: false);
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

    if (!_baselineReady) {
      _snapshots[room.id] = _snapshotFromRoom(room);
      return;
    }

    _evaluateRoom(room, isBaselineSeed: false);
  }

  void _evaluateRoom(RoomSummary room, {required bool isBaselineSeed}) {
    final previous = _snapshots[room.id];
    final next = _snapshotFromRoom(room);
    _snapshots[room.id] = next;

    if (isBaselineSeed || previous == null) {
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
        lastMessage.timestamp != previous.lastMessageTimestamp ||
        lastMessage.content != previous.lastMessageContent;
    final newerOrChangedUnreadMessage =
        messageChanged &&
        (previous.lastMessageTimestamp == null ||
            !lastMessage.timestamp.isBefore(previous.lastMessageTimestamp!));

    // Prefer unread/mention bumps. Also accept a changed unread preview so a
    // second message in an already-unread room still updates the notification.
    if (!unreadIncreased &&
        !mentionIncreased &&
        !newerOrChangedUnreadMessage) {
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

    if (_settings.notifyMentionsOnly && room.unreadMentionsCount == 0) {
      return;
    }

    final body = _notificationBody(
      roomName: room.name,
      lastMessage: lastMessage,
      isMention: room.unreadMentionsCount > 0,
    );

    unawaited(
      _notifications.showMessage(
        roomId: room.id,
        roomName: room.name,
        body: body,
        isMention: room.unreadMentionsCount > 0,
        avatarUrl: room.avatarUrl,
      ),
    );
  }

  bool get _isAppInForeground {
    return _lifecycle == AppLifecycleState.resumed;
  }

  _RoomNotificationSnapshot _snapshotFromRoom(RoomSummary room) {
    return _RoomNotificationSnapshot(
      unreadCount: room.unreadCount,
      unreadMentionsCount: room.unreadMentionsCount,
      lastMessageContent: room.lastMessage?.content,
      lastMessageTimestamp: room.lastMessage?.timestamp,
      lastMessageIsOwn: room.lastMessage?.isOwnMessage ?? false,
    );
  }

  String _notificationBody({
    required String roomName,
    required RoomMessageBrief lastMessage,
    required bool isMention,
  }) {
    final content = lastMessage.content.trim();
    final preview = content.isEmpty ? 'New message' : content;
    final sender = lastMessage.senderName.trim();

    if (sender.isEmpty ||
        sender == roomName ||
        sender == 'System' ||
        sender == 'You') {
      return isMention ? '@ $preview' : preview;
    }

    final body = '$sender: $preview';
    return isMention ? '@ $body' : body;
  }
}

class _RoomNotificationSnapshot {
  const _RoomNotificationSnapshot({
    required this.unreadCount,
    required this.unreadMentionsCount,
    required this.lastMessageContent,
    required this.lastMessageTimestamp,
    required this.lastMessageIsOwn,
  });

  final int unreadCount;
  final int unreadMentionsCount;
  final String? lastMessageContent;
  final DateTime? lastMessageTimestamp;
  final bool lastMessageIsOwn;

  _RoomNotificationSnapshot copyWith({
    int? unreadCount,
    int? unreadMentionsCount,
    String? lastMessageContent,
    DateTime? lastMessageTimestamp,
    bool? lastMessageIsOwn,
  }) {
    return _RoomNotificationSnapshot(
      unreadCount: unreadCount ?? this.unreadCount,
      unreadMentionsCount: unreadMentionsCount ?? this.unreadMentionsCount,
      lastMessageContent: lastMessageContent ?? this.lastMessageContent,
      lastMessageTimestamp: lastMessageTimestamp ?? this.lastMessageTimestamp,
      lastMessageIsOwn: lastMessageIsOwn ?? this.lastMessageIsOwn,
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
