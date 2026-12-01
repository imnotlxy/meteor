import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/desktop_notification.dart';
import 'package:meteor/models/generated/commands_desktop.g.dart';
import 'package:meteor/services/call/call_notifications.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/notification_conversation.dart';
import 'package:meteor/services/notification_target.dart';

/// The notifications of the Linux desktop, which Rust shows over D-Bus
/// (`native/meteor-dbus`, `native/hub/src/ffi/desktop`): one per room, a
/// conversation of its latest messages with buttons to open it, mark it read
/// and, where the server can, reply; and one per ringing call. The helper
/// that shows pushes while the app does not run sends the same.
///
/// What Rust tells of while sync runs, Rust shows from the first step to the
/// last, asking right before it shows whether the event still stands. What
/// only the app knows it is told with [setPresence]. Like the rest of desktop
/// integration, nothing here throws when the desktop can't be reached.
///
/// Rust takes what is asked here in the order it is asked, so nothing is
/// asked before [start] has brought the desktop up: until then each call
/// waits, and they go in the order they were made.
class LinuxDesktopNotifications implements CallNotifications {
  LinuxDesktopNotifications({this._desktop = Hub});

  /// The account in front's commands, which the desktop's are among.
  final AccountCommands _desktop;
  LinuxNotificationHandlers _handlers = const LinuxNotificationHandlers();
  StreamSubscription<DesktopNotificationEvent>? _events;
  StreamSubscription<DesktopCallPressed>? _presses;
  final Completer<void> _started = Completer<void>();

  /// The conversation each reply was written in, as its event named it,
  /// until the reply's line is added to it.
  final Map<NotificationTarget, int?> _repliedIn = {};

  @override
  CallNotificationHandlers? get callHandlers => _callHandlers;

  @override
  set callHandlers(CallNotificationHandlers? handlers) {
    _callHandlers = handlers;
    if (handlers == null) return;
    final unhandled = _unhandledPresses.toList();
    _unhandledPresses.clear();
    for (final press in unhandled) {
      press(handlers);
    }
  }

  CallNotificationHandlers? _callHandlers;

  /// The presses on calls' buttons while nobody handled them, as in the
  /// switch of accounts, whose next account's handlers take them.
  final List<void Function(CallNotificationHandlers handlers)>
  _unhandledPresses = [];

  /// [handlers] receive what the user does with a room's notification.
  /// Rust connects without the app waiting for the bus.
  Future<void> start(
    String dataDir,
    LinuxNotificationHandlers handlers, {
    Stream<DesktopNotificationEvent>? events,
    Stream<DesktopCallPressed>? presses,
  }) async {
    _handlers = handlers;
    _events ??= (events ?? HubEvents.desktopNotifications).listen(_act);
    _presses ??= (presses ?? HubEvents.desktopCallPresses).listen(_pressCall);
    try {
      await _ignoringErrors(
        () => _desktop.desktopNotificationsStart(dataDir: dataDir),
      );
    } finally {
      if (!_started.isCompleted) _started.complete();
    }
  }

  /// Runs [call] once the desktop is started, after every call made before:
  /// at once when nothing waits.
  Future<T> _onceStarted<T>(Future<T> Function() call) {
    if (_started.isCompleted && _waiting == 0) {
      return call();
    }
    _waiting++;
    return _started.future.then((_) {
      _waiting--;
      return call();
    });
  }

  /// The calls made before the desktop was started that are yet to run.
  int _waiting = 0;

  void _act(DesktopNotificationEvent event) {
    final target = event.target.notificationTarget;
    switch (event.deed) {
      case DesktopNotificationDeed.opened:
        _handlers.onOpened?.call(target);
      case DesktopNotificationDeed.markedRead:
        _handlers.onMarkedRead?.call(target);
      case DesktopNotificationDeed.replied:
        _repliedIn[target] = event.conversation;
        _handlers.onReplied?.call(target, event.text ?? '');
    }
  }

  void _pressCall(DesktopCallPressed pressed) {
    final call = (
      accountId: pressed.accountId,
      roomId: pressed.roomId,
      callId: pressed.callId,
    );
    void press(CallNotificationHandlers handlers) {
      switch (pressed.press) {
        case DesktopCallPress.open:
          handlers.onOpened(call, pressed.activationToken);
        case DesktopCallPress.answer:
          handlers.onAnswered(call, pressed.activationToken);
        case DesktopCallPress.decline:
          handlers.onDeclined(call);
      }
    }

    if (_callHandlers case final handlers?) {
      press(handlers);
    } else {
      _unhandledPresses.add(press);
    }
  }

  /// What only the app knows of whether a room's notification may show:
  /// whether it [shows] any (it runs and is signed in), whether it is
  /// [inFront] and which room it has open, whether the user wants
  /// notifications while it is in front, and which kinds of calls its own
  /// alerts tell of.
  Future<void> setPresence({
    required bool shows,
    required bool inFront,
    required String? openRoomId,
    required bool notifiesInFront,
    required Iterable<IncomingCallKind> alertedCalls,
    required LinuxNotificationLabels labels,
  }) => _quietly(
    () => _desktop.desktopSetPresence(
      shows: shows,
      inFront: inFront,
      openRoomId: openRoomId,
      notifiesInFront: notifiesInFront,
      alertedCalls: alertedCalls.toList(),
      labels: labels.toDesktop(),
    ),
  );

  /// Shows [notification] in its room's notification, unless something told
  /// of it before, and then has its line read as it reads now.
  Future<void> show(
    RoomNotification notification, {
    required LinuxNotificationLabels labels,
    bool inPlaceOfWithdrawn = false,
  }) => _quietly(
    () => _desktop.desktopShowMessage(
      roomId: notification.roomId,
      eventId: notification.eventId,
      message: _message(notification),
      inPlaceOfWithdrawn: inPlaceOfWithdrawn,
      labels: labels.toDesktop(),
    ),
  );

  /// Shows the event as it stands right now, as Rust says it, unless a call
  /// of one of [alertedCalls] rings with it.
  Future<DesktopShown> showStanding({
    required String roomId,
    required String eventId,
    required Iterable<IncomingCallKind> alertedCalls,
    required LinuxNotificationLabels labels,
    bool inPlaceOfWithdrawn = false,
  }) async {
    try {
      return await _onceStarted(
        () => _desktop.desktopShowMessage(
          roomId: roomId,
          eventId: eventId,
          standingButForCalls: alertedCalls.toList(),
          inPlaceOfWithdrawn: inPlaceOfWithdrawn,
          labels: labels.toDesktop(),
        ),
      );
    } on HubException catch (error) {
      debugPrint('LinuxDesktopNotifications: $error');
      return DesktopShown.nothing;
    }
  }

  Future<void> replace(
    RoomNotification notification, {
    required LinuxNotificationLabels labels,
  }) => _quietly(
    () => _desktop.desktopReplaceMessage(
      message: _message(notification),
      labels: labels.toDesktop(),
    ),
  );

  Future<void> withdraw(
    String roomId,
    NotificationLine line, {
    required String? eventId,
    required LinuxNotificationLabels labels,
  }) => _quietly(
    () => _desktop.desktopWithdrawMessage(
      roomId: roomId,
      line: _line(line, eventId: eventId),
      labels: labels.toDesktop(),
    ),
  );

  /// Adds what the user wrote from the notification of [target], or that it
  /// was not sent, to what it shows. One that is gone by now stays gone, and
  /// so does one of another account or begun since.
  Future<void> addOwnLine(
    NotificationTarget target,
    String text, {
    required LinuxNotificationLabels labels,
  }) {
    final conversation = _repliedIn.remove(target);
    return _quietly(
      () => _desktop.desktopAddOwnLine(
        accountId: target.accountId,
        roomId: target.roomId,
        conversation: conversation,
        text: text,
        labels: labels.toDesktop(),
      ),
    );
  }

  /// Takes the room's notification away, at once as far as clicks and later
  /// notifications go.
  Future<void> close(String roomId) =>
      _quietly(() => _desktop.desktopCloseRoom(roomId));

  /// Like [close] for every room, for when the account changes.
  Future<void> closeAll() => _quietly(_desktop.desktopCloseAll);

  @override
  bool get ringsForCalls => false;

  @override
  Future<bool> showCall({
    required NotifiedCall call,
    required String title,
    required String body,
    required CallNotificationLabels labels,
    required bool ringsHere,
  }) async {
    try {
      return await _onceStarted(
        () => _desktop.desktopShowCall(
          accountId: call.accountId,
          roomId: call.roomId,
          callId: call.callId,
          title: title,
          body: body,
          labels: DesktopCallLabels(
            open: labels.open,
            answer: labels.answer,
            decline: labels.decline,
          ),
          ringsHere: ringsHere,
        ),
      );
    } on HubException catch (error) {
      debugPrint('LinuxDesktopNotifications: $error');
      return false;
    }
  }

  @override
  Future<void> closeCall(String callId) =>
      _quietly(() => _desktop.desktopCloseCall(callId));

  static DesktopMessage _message(RoomNotification notification) =>
      DesktopMessage(
        accountId: notification.accountId,
        roomId: notification.roomId,
        roomName: notification.roomName,
        eventId: notification.eventId,
        avatarUrl: notification.avatarUrl,
        avatarPath: notification.avatarPath,
        senderAvatarPath: notification.senderAvatarPath,
        isUnreadable: notification.isUnreadable,
        // A message's line is of its event.
        line: _line(notification.line, eventId: notification.eventId),
      );

  static DesktopLine _line(NotificationLine line, {String? eventId}) =>
      DesktopLine(
        senderId: line.senderId,
        body: line.body,
        timestampMillis: line.timestamp.millisecondsSinceEpoch,
        eventId: line.eventId ?? eventId,
      );

  /// A notification is a convenience: one that can't be shown, or taken
  /// back, is no error anyone has to hear of.
  Future<void> _quietly(Future<void> Function() call) =>
      _ignoringErrors(() => _onceStarted(call));

  static Future<void> _ignoringErrors(Future<void> Function() call) async {
    try {
      await call();
    } on HubException catch (error) {
      debugPrint('LinuxDesktopNotifications: $error');
    }
  }
}

/// What the user can do with a room's notification, each given what it
/// leads to: its newest message.
class LinuxNotificationHandlers {
  const LinuxNotificationHandlers({
    this.onOpened,
    this.onMarkedRead,
    this.onReplied,
  });

  final void Function(NotificationTarget target)? onOpened;
  final void Function(NotificationTarget target)? onMarkedRead;
  final void Function(NotificationTarget target, String text)? onReplied;
}

/// The words on a room's notification.
class LinuxNotificationLabels {
  const LinuxNotificationLabels({
    required this.open,
    required this.markRead,
    required this.reply,
    required this.replyPlaceholder,
  });

  final String open;
  final String markRead;
  final String reply;
  final String replyPlaceholder;

  DesktopRoomLabels toDesktop() => DesktopRoomLabels(
    open: open,
    markRead: markRead,
    reply: reply,
    replyPlaceholder: replyPlaceholder,
  );
}
