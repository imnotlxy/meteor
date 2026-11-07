@DefaultAsset('package:meteor/hub')
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/services/push/push_notification_content.dart';

@Native<
  Pointer<Utf8> Function(
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Bool,
    Pointer<Void>,
  )
>(symbol: 'meteor_fetch_notification')
external Pointer<Utf8> _fetchNotification(
  Pointer<Utf8> dataDir,
  Pointer<Utf8> accountId,
  Pointer<Utf8> roomId,
  Pointer<Utf8> eventId,
  bool waitForKey,
  Pointer<Void> work,
);

@Native<Void Function(Pointer<Utf8>)>(symbol: 'meteor_string_free')
external void _freeString(Pointer<Utf8> string);

/// Resolves an `event_id_only` push through `meteor_fetch_notification`.
///
/// With [fetch]'s `waitForKey` the Rust entry point blocks until the event can
/// be read, or for as long as the process lives: the push handler of a platform
/// that gives no warning can't sit that out, and leaves that step running. It
/// blocks in any case, so it runs on a helper isolate. It does not need `meteor_init`; when the main hub is alive in the
/// same process Rust reuses its client, otherwise it restores a standalone one
/// from [dataDir].
abstract final class PushNotificationFetcher {
  static Future<PushNotificationContent> fetch({
    required String dataDir,
    required String? accountId,
    required String roomId,
    required String eventId,
    bool waitForKey = false,
  }) async {
    try {
      final json = await Isolate.run(
        () => _fetchBlocking(dataDir, accountId, roomId, eventId, waitForKey),
      );
      if (json == null) {
        return PushNotificationContent.failed(
          roomId: roomId,
          eventId: eventId,
          error: 'Native fetch returned nothing',
        );
      }
      return PushNotificationContent.fromJson(jsonDecode(json) as JsonMap);
    } catch (error) {
      return PushNotificationContent.failed(
        roomId: roomId,
        eventId: eventId,
        error: error.toString(),
      );
    }
  }

  static String? _fetchBlocking(
    String dataDir,
    String? accountId,
    String roomId,
    String eventId,
    bool waitForKey,
  ) {
    final dataDirPtr = dataDir.toNativeUtf8();
    final accountIdPtr = accountId?.toNativeUtf8() ?? nullptr;
    final roomIdPtr = roomId.toNativeUtf8();
    final eventIdPtr = eventId.toNativeUtf8();
    Pointer<Utf8> result = nullptr;
    try {
      result = _fetchNotification(
        dataDirPtr,
        accountIdPtr,
        roomIdPtr,
        eventIdPtr,
        waitForKey,
        nullptr,
      );
      return result == nullptr ? null : result.toDartString();
    } finally {
      if (result != nullptr) {
        _freeString(result);
      }
      malloc.free(dataDirPtr);
      if (accountIdPtr != nullptr) {
        malloc.free(accountIdPtr);
      }
      malloc.free(roomIdPtr);
      malloc.free(eventIdPtr);
    }
  }
}
