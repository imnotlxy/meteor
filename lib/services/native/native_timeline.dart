import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

/// Per-room (or per-thread) facade over the synchronous timeline snapshot FFI.
///
/// - [readMessages] is a synchronous pull of the current Rust-side snapshot.
///   Decoded [ChatMessage] objects are cached by item revision, so unchanged
///   messages keep their identity across reads (the list widget relies on
///   `identical()` to keep measurements) and only new/edited items are decoded.
/// - [open] / [loadPrevious] are async commands completed by Rust.
/// - [changes] emits the snapshot revision whenever Rust publishes a new one;
///   the payload is deliberately not included, callers pull it instead.
class NativeTimeline {
  NativeTimeline(this.roomId, {this.threadRootEventId})
    : _keyUtf8 = NativeUtf8(_key(roomId, threadRootEventId));

  static final _jsonUtf8 = const Utf8Decoder().fuse(const JsonDecoder());

  final String roomId;

  /// Set when this is the timeline of a thread rather than the room's main
  /// timeline.
  final String? threadRootEventId;
  final NativeUtf8 _keyUtf8;
  Map<int, ChatMessage> _decodedByRevision = {};

  /// Mirrors `TimelineTarget::key` in `native/hub/src/client/timeline.rs`.
  static String _key(String roomId, String? threadRootEventId) =>
      threadRootEventId == null ? roomId : '$roomId|thread|$threadRootEventId';

  Stream<int> get changes {
    final key = _key(roomId, threadRootEventId);
    return HubEvents.timelineChanged
        .where((event) => event.timelineKey == key)
        .map((event) => event.revision);
  }

  Future<void> open() =>
      Hub.timelineOpen(roomId, threadRootEventId: threadRootEventId);

  /// Returns whether the start of the room (or thread) history has been
  /// reached.
  Future<bool> loadPrevious(int limit) => Hub.timelineLoadPrevious(
    roomId,
    limit,
    threadRootEventId: threadRootEventId,
  );

  /// Returns `null` until Rust has published a snapshot for this room.
  List<ChatMessage>? readMessages() {
    final native = MeteorNative.instance;
    final snapshot = native.timelineSnapshot(_keyUtf8.pointer, _keyUtf8.length);
    if (snapshot == nullptr) {
      return null;
    }

    try {
      final length = native.snapshotLen(snapshot);
      final messages = <ChatMessage>[];
      final retained = <int, ChatMessage>{};
      for (var index = 0; index < length; index++) {
        final revision = native.snapshotItemRevision(snapshot, index);
        final message =
            _decodedByRevision[revision] ?? _decode(native, snapshot, index);
        retained[revision] = message;
        messages.add(message);
      }
      _decodedByRevision = retained;
      return messages;
    } finally {
      native.snapshotRelease(snapshot);
    }
  }

  ChatMessage _decode(MeteorNative native, Pointer<Void> snapshot, int index) {
    final slice = native.snapshotItemBytes(snapshot, index);
    // The view borrows snapshot memory; decoding copies everything out before
    // the snapshot is released in `readMessages`.
    final bytes = slice.ptr.asTypedList(slice.len);
    return ChatMessage.fromJson(_jsonUtf8.convert(bytes) as JsonMap);
  }

  void dispose() {
    _keyUtf8.dispose();
    final threadRootEventId = this.threadRootEventId;
    if (threadRootEventId != null) {
      unawaited(Hub.threadTimelineClose(roomId, threadRootEventId));
    }
  }
}
