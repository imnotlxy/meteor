import 'package:flutter/services.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/services/notification_target.dart';

/// The notifications clicked after the process that showed them had ended,
/// on Linux those of the UnifiedPush helper `meteor-unifiedpush`: the
/// notification portal activates the app's `open-notification` action, which
/// the runner hands over on `cc.lxy.meteor/notification_activation`
/// (`linux/runner/notification_activation.cc`). A click that started the app
/// is opened like a launch's tap, once its session is settled.
class NotificationActivation {
  NotificationActivation(
    this._taps, {
    this.channel = const MethodChannel('cc.lxy.meteor/notification_activation'),
  });

  final NotificationTapRouter _taps;
  final MethodChannel channel;

  Future<void> listen() async {
    channel.setMethodCallHandler((call) async {
      final target = call.method == 'open' ? _targetOf(call.arguments) : null;
      if (target != null) {
        _taps.open(target);
      }
    });
    final Object? pending;
    try {
      pending = await channel.invokeMethod<Object?>('listen');
    } on MissingPluginException {
      return;
    }
    if (_targetOf(pending) case final target?) {
      _taps.openLaunchTap(target);
    }
  }

  static NotificationTarget? _targetOf(Object? arguments) =>
      switch (arguments) {
        [final String account, final String room, final String event]
            when room.isNotEmpty =>
          NotificationTarget(
            accountId: account.isEmpty ? null : account,
            roomId: room,
            eventId: event.isEmpty ? null : event,
          ),
        _ => null,
      };
}
