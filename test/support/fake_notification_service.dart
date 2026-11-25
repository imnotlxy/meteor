import 'dart:async';

import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/notification_conversation.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/services/notification_target.dart';

/// A message notification as [FakeNotificationService] shows it.
class ShownMessage {
  const ShownMessage({required this.body, required this.isMention});

  final String body;
  final bool isMention;
}

/// Notifications that only record what they are asked to show, whatever the
/// host has for a notification server or plugin.
class FakeNotificationService implements NotificationService {
  FakeNotificationService({this.launchRoomId, this.initGate});

  /// Reported from `init()`, the way launch details are on a cold start.
  final String? launchRoomId;

  /// Holds `init()` back, like a slow plugin initialization.
  final Future<void>? initGate;
  final List<ShownMessage> shown = [];
  final List<RoomNotification> shownNotifications = [];
  final List<RoomNotification> replaced = [];
  final List<RoomNotification> withdrawn = [];
  final List<Map<String, ReadRoom>> cancelledReadRooms = [];

  @override
  void watchBackgroundReplies() {}

  @override
  Future<void> cancelReadRooms(Map<String, ReadRoom> readRooms) async {
    cancelledReadRooms.add(readRooms);
  }

  @override
  bool keepsNotificationsUp = true;

  @override
  Future<void> cancelReadRoom(String roomId) => cancelRoom(roomId);

  final List<String> cancelledRoomIds = [];
  final List<String> localeNames = [];
  final StreamController<NotificationTarget> _tappedTargets =
      StreamController.broadcast();

  @override
  Stream<NotificationTarget> get onNotificationTapped => _tappedTargets.stream;

  @override
  Future<void> init() async {
    await initGate;
    final roomId = launchRoomId;
    if (roomId != null) {
      _tappedTargets.add(NotificationTarget(roomId: roomId));
    }
  }

  @override
  Future<bool> requestPermission() async => true;

  @override
  Future<void> setLocalizations(AppLocalizations l10n) async {
    localeNames.add(l10n.localeName);
  }

  @override
  Future<void> showMessage(RoomNotification notification) async {
    shown.add(
      ShownMessage(
        body: notification.line.body,
        isMention: notification.isMention,
      ),
    );
    shownNotifications.add(notification);
  }

  @override
  Future<void> replaceMessage(RoomNotification notification) async {
    replaced.add(notification);
  }

  @override
  Future<void> withdrawMessage(RoomNotification notification) async {
    withdrawn.add(notification);
  }

  @override
  Future<void> cancelRoom(String roomId) async {
    cancelledRoomIds.add(roomId);
  }

  @override
  Future<void> cancelAll() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
