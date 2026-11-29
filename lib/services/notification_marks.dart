@DefaultAsset('package:meteor/hub')
library;

import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

@Native<
  Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>)
>(symbol: 'meteor_mark_told')
external int _markTold(
  Pointer<Utf8> dataDir,
  Pointer<Utf8> accountId,
  Pointer<Utf8> roomId,
  Pointer<Utf8> eventId,
);

/// Marks [eventId] of [roomId] as told of by a notification of the account,
/// through `meteor_mark_told`: `true` for the first to mark it of the app's
/// isolates and processes, among them the notification service extensions of
/// Apple platforms, and `false` for any after it. `null` if it could not be
/// marked, as for an account that signed out.
///
/// That entry point instead of [Hub] because pushes arrive on a background
/// isolate. It waits for the file system, hence the helper isolate.
Future<bool?> markTold({
  required String dataDir,
  required String? accountId,
  required String roomId,
  required String eventId,
}) async {
  final marked = await Isolate.run(
    () => _markBlocking(dataDir, accountId, roomId, eventId),
  );
  return switch (marked) {
    1 => true,
    0 => false,
    _ => null,
  };
}

int _markBlocking(
  String dataDir,
  String? accountId,
  String roomId,
  String eventId,
) {
  final dataDirPtr = dataDir.toNativeUtf8();
  final accountIdPtr = accountId?.toNativeUtf8() ?? nullptr;
  final roomIdPtr = roomId.toNativeUtf8();
  final eventIdPtr = eventId.toNativeUtf8();
  try {
    return _markTold(dataDirPtr, accountIdPtr, roomIdPtr, eventIdPtr);
  } finally {
    for (final pointer in [dataDirPtr, accountIdPtr, roomIdPtr, eventIdPtr]) {
      if (pointer != nullptr) {
        malloc.free(pointer);
      }
    }
  }
}
