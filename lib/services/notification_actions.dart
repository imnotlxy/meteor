@DefaultAsset('package:meteor/hub')
library;

import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:meteor/services/notification_target.dart';

/// Mirrors `NotificationActionOutcome` in
/// `native/meteor-matrix/src/notify/actions.rs`.
enum NotificationActionOutcome {
  done,

  /// The reply won't reach the homeserver.
  replyNotSent,

  /// It is safe, and goes out when the account's owner gets to it.
  deferred,
}

@Native<
  Int32 Function(
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Void>,
  )
>(symbol: 'meteor_notification_action')
external int _notificationAction(
  Pointer<Utf8> dataDir,
  Pointer<Utf8> accountId,
  Pointer<Utf8> roomId,
  Pointer<Utf8> readUpTo,
  Pointer<Utf8> reply,
  Pointer<Void> work,
);

/// Sends a reply to the room of [target] when [reply] is given, and marks the
/// room as read up to the message of [target], through
/// `meteor_notification_action`.
///
/// That entry point instead of [Hub] because Android runs notification
/// buttons on a background isolate, in a process that may have been started
/// just for them. It blocks while it works, hence the helper isolate.
Future<NotificationActionOutcome> runNotificationAction({
  required String dataDir,
  required NotificationTarget target,
  String? reply,
}) async {
  final code = await Isolate.run(
    () => _runBlocking(
      dataDir,
      target.accountId,
      target.roomId,
      target.eventId,
      reply,
    ),
  );
  return NotificationActionOutcome.values[code];
}

int _runBlocking(
  String dataDir,
  String? accountId,
  String roomId,
  String? readUpTo,
  String? reply,
) {
  Pointer<Utf8> native(String? text) => text?.toNativeUtf8() ?? nullptr;
  final arguments = [dataDir, accountId, roomId, readUpTo, reply].map(native);
  final [dataDirPtr, accountIdPtr, roomIdPtr, readUpToPtr, replyPtr] = arguments
      .toList();
  try {
    return _notificationAction(
      dataDirPtr,
      accountIdPtr,
      roomIdPtr,
      readUpToPtr,
      replyPtr,
      nullptr,
    );
  } finally {
    for (final pointer in [
      dataDirPtr,
      accountIdPtr,
      roomIdPtr,
      readUpToPtr,
      replyPtr,
    ]) {
      if (pointer != nullptr) {
        malloc.free(pointer);
      }
    }
  }
}
