@DefaultAsset('package:meteor/hub')
library;

import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:meteor/services/notification_actions.dart';

/// Why a call stopped ringing for the account. Mirrors the codes of
/// `meteor_watch_ring` in `native/hub/src/ffi/mod.rs`.
enum RingEnd {
  /// One of the account's devices declined it.
  declined,

  /// One of the account's devices joined the call.
  answered,

  /// The caller is no longer in the call.
  callerLeft,

  /// It rang for as long as a ring may.
  rangOut,

  /// Rust could not tell, or the watch was called off.
  untold;

  static RingEnd fromCode(int code) =>
      code >= 0 && code < untold.index ? values[code] : untold;
}

@Native<
  Int32 Function(
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Void>,
  )
>(symbol: 'meteor_watch_ring')
external int _watchRing(
  Pointer<Utf8> dataDir,
  Pointer<Utf8> accountId,
  Pointer<Utf8> roomId,
  Pointer<Utf8> eventId,
  Pointer<Void> work,
);

@Native<
  Int32 Function(
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Void>,
  )
>(symbol: 'meteor_decline_call')
external int _declineCall(
  Pointer<Utf8> dataDir,
  Pointer<Utf8> accountId,
  Pointer<Utf8> roomId,
  Pointer<Utf8> eventId,
  Pointer<Void> work,
);

@Native<Pointer<Void> Function()>(symbol: 'meteor_work_new')
external Pointer<Void> _workNew();

@Native<Void Function(Pointer<Void>)>(symbol: 'meteor_work_cancel')
external void _workCancel(Pointer<Void> work);

@Native<Void Function(Pointer<Void>)>(symbol: 'meteor_work_free')
external void _workFree(Pointer<Void> work);

/// What a native cancellation token is made, cancelled and freed with.
typedef WorkOps = ({
  Pointer<Void> Function() create,
  void Function(Pointer<Void> work) cancel,
  void Function(Pointer<Void> work) free,
});

const WorkOps _nativeWork = (
  create: _workNew,
  cancel: _workCancel,
  free: _workFree,
);

/// A native cancellation token, which is live until it is freed and then
/// gone: once freed, this no longer has its address to cancel or free it
/// with.
class WorkToken {
  WorkToken([this._ops = _nativeWork]) : _work = _ops.create();

  final WorkOps _ops;
  Pointer<Void>? _work;

  /// The address for the work it cancels, while that runs.
  int get address => _work?.address ?? 0;

  void cancel() {
    final work = _work;
    if (work != null) _ops.cancel(work);
  }

  void free() {
    final work = _work;
    _work = null;
    if (work != null) _ops.free(work);
  }
}

/// Follows the call that the notification [eventId] rang [accountId] into,
/// until it stops ringing, through `meteor_watch_ring`: in the running
/// session when the account runs in this process, and otherwise on a
/// connection of its own. It blocks while it waits, hence the helper isolate.
///
/// Its token is freed as the watch returns, in the same turn as [end]
/// completes, so a [cancel] from then on finds nothing to cancel.
class RingWatch {
  RingWatch({
    required String dataDir,
    required String? accountId,
    required String roomId,
    required String eventId,
  }) : this.running(
         (work) => Isolate.run(
           () => _watchBlocking(dataDir, accountId, roomId, eventId, work),
         ),
       );

  /// Runs [watch] with the address of the token it ends with.
  @visibleForTesting
  RingWatch.running(
    Future<int> Function(int work) watch, [
    WorkOps ops = _nativeWork,
  ]) : _token = WorkToken(ops) {
    end = watch(_token.address)
        .then(RingEnd.fromCode, onError: (Object _) => RingEnd.untold)
        .whenComplete(_token.free);
  }

  final WorkToken _token;
  late final Future<RingEnd> end;

  /// Ends the watch, which then tells [RingEnd.untold].
  void cancel() => _token.cancel();
}

/// Declines the call, through `meteor_decline_call`, for a process where the
/// account may not run, such as one a push started.
Future<NotificationActionOutcome> declineRingingCall({
  required String dataDir,
  required String? accountId,
  required String roomId,
  required String eventId,
}) async {
  final code = await Isolate.run(
    () => _withStrings(
      [dataDir, accountId, roomId, eventId],
      (strings) =>
          _declineCall(strings[0], strings[1], strings[2], strings[3], nullptr),
    ),
  );
  return NotificationActionOutcome.values[code];
}

int _watchBlocking(
  String dataDir,
  String? accountId,
  String roomId,
  String eventId,
  int work,
) => _withStrings(
  [dataDir, accountId, roomId, eventId],
  (strings) => _watchRing(
    strings[0],
    strings[1],
    strings[2],
    strings[3],
    Pointer.fromAddress(work),
  ),
);

int _withStrings(
  List<String?> texts,
  int Function(List<Pointer<Utf8>> strings) call,
) {
  final strings = [
    for (final text in texts) text?.toNativeUtf8() ?? nullptr.cast<Utf8>(),
  ];
  try {
    return call(strings);
  } finally {
    for (final string in strings) {
      if (string != nullptr) malloc.free(string);
    }
  }
}
