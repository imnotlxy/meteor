// Where the call media engine notes the peer connection that holds WebRTC's
// audio device open, so that the engine after a hot restart can close it.
import 'dart:ffi';

import 'package:ffi/ffi.dart';

/// One guard id at a time, kept beyond the Dart isolate.
abstract interface class CallMediaGuardRecord {
  /// The record of the process, in the hub library, which a hot restart
  /// leaves alone just like the WebRTC plugin.
  static final CallMediaGuardRecord process = _HubGuardRecord();

  /// Records [id], or nothing, and returns the id recorded before.
  String? swap(String? id);
}

class _HubGuardRecord implements CallMediaGuardRecord {
  @override
  String? swap(String? id) {
    final stored = id == null ? nullptr : id.toNativeUtf8(allocator: malloc);
    final previous = _meteorCallMediaGuardSwap(stored.address);
    if (previous == 0) return null;
    final text = Pointer<Utf8>.fromAddress(previous);
    try {
      return text.toDartString();
    } finally {
      malloc.free(text);
    }
  }
}

@Native<UintPtr Function(UintPtr)>(
  symbol: 'meteor_call_media_guard_swap',
  assetId: 'package:meteor/hub',
  isLeaf: true,
)
external int _meteorCallMediaGuardSwap(int value);
