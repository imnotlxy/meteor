import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/push/push_notification_content.dart';

typedef _FetchNative =
    Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);
typedef _FreeNative = Void Function(Pointer<Utf8>);
typedef _FreeDart = void Function(Pointer<Utf8>);

/// Resolves an `event_id_only` push through `meteor_fetch_notification`.
///
/// The Rust entry point blocks for up to ~25 s, so it runs on a helper
/// isolate. It does not need `meteor_init`; when the main hub is alive in the
/// same process Rust reuses its client, otherwise it restores a standalone one
/// from [dataDir].
abstract final class PushNotificationFetcher {
  static Future<PushNotificationContent> fetch({
    required String dataDir,
    required String roomId,
    required String eventId,
  }) async {
    try {
      final json = await Isolate.run(
        () => _fetchBlocking(dataDir, roomId, eventId),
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

  static String? _fetchBlocking(String dataDir, String roomId, String eventId) {
    final library = MeteorNative.openLibrary();
    final fetch = library.lookupFunction<_FetchNative, _FetchNative>(
      'meteor_fetch_notification',
    );
    final free = library.lookupFunction<_FreeNative, _FreeDart>(
      'meteor_string_free',
    );

    final dataDirPtr = dataDir.toNativeUtf8();
    final roomIdPtr = roomId.toNativeUtf8();
    final eventIdPtr = eventId.toNativeUtf8();
    Pointer<Utf8> result = nullptr;
    try {
      result = fetch(dataDirPtr, roomIdPtr, eventIdPtr);
      return result == nullptr ? null : result.toDartString();
    } finally {
      if (result != nullptr) {
        free(result);
      }
      malloc.free(dataDirPtr);
      malloc.free(roomIdPtr);
      malloc.free(eventIdPtr);
    }
  }
}
