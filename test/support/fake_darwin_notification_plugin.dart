import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// The notification plugin as the user notification center of macOS backs
/// it: what is delivered stays until cancelled, whichever run showed it.
class FakeDarwinNotificationPlugin implements FlutterLocalNotificationsPlugin {
  final log = <String>[];

  /// What is up, by ID.
  final delivered =
      <
        int,
        ({
          String? title,
          String? body,
          String? payload,
          NotificationDetails? details,
        })
      >{};

  /// Holds `show` back while set.
  Completer<void>? showGate;

  /// Makes `show` fail, as when the user did not allow notifications.
  var refusesToShow = false;

  DidReceiveNotificationResponseCallback? onResponse;

  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) async {
    onResponse = onDidReceiveNotificationResponse;
    return true;
  }

  @override
  Future<NotificationAppLaunchDetails?>
  getNotificationAppLaunchDetails() async => null;

  @override
  Future<void> show({
    required int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails,
    String? payload,
  }) async {
    await showGate?.future;
    if (refusesToShow) {
      throw PlatformException(code: 'Error', message: 'not allowed');
    }
    log.add('show $id');
    delivered[id] = (
      title: title,
      body: body,
      payload: payload,
      details: notificationDetails,
    );
  }

  @override
  Future<void> cancel({required int id, String? tag}) async {
    log.add('cancel $id');
    delivered.remove(id);
  }

  @override
  Future<List<ActiveNotification>> getActiveNotifications() async => [
    for (final MapEntry(key: id, value: notification) in delivered.entries)
      ActiveNotification(
        id: id,
        title: notification.title,
        body: notification.body,
        payload: notification.payload,
      ),
  ];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
