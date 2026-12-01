import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/focused_timeline.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/timeline_lifecycle.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

export 'package:meteor/models/timeline_lifecycle.dart';

/// A timeline the chat page can show; [NativeTimeline] in the app.
abstract interface class ChatTimelineSource {
  /// Set when the timeline was loaded around this event rather than
  /// following the live end.
  String? get focusedEventId;

  /// Emits whenever [readMessages] would return something new.
  Stream<int> get changes;

  /// What happens to the timeline as a whole, e.g. when it is rebuilt.
  Stream<TimelineLifecycle> get lifecycle;

  /// For a focused timeline, the result tells whether the event turned out to
  /// belong to a thread the view cannot show.
  Future<FocusedTimelineOpening> open();

  /// Returns whether the start of the history has been reached.
  Future<bool> loadPrevious(int limit);

  /// Returns whether the newest message has been reached.
  Future<bool> loadNext(int limit);

  /// Fetches the message the reply [replyEventId] quotes, which its
  /// [ChatMessage.replyDetails] then show. Returns `false` when the timeline
  /// does not hold the reply yet.
  Future<bool> fetchReplyDetails(String replyEventId);

  /// Returns `null` until the timeline has been loaded.
  List<ChatMessage>? readMessages();

  /// The id of the oldest unread message, which the `m.fully_read` marker
  /// precedes, in what [readMessages] returned last; `null` when every
  /// message there is read.
  String? get readMarkerMessageId;

  void dispose();
}

/// Per-room (or per-thread) facade over the synchronous timeline snapshot FFI.
///
/// With [focusedEventId] it reads the timeline loaded around that event by
/// [Hub.focusedTimelineOpen] instead of the live one.
///
/// It stays with the account in front when it was made: after a switch it
/// neither shows nor touches the room of the same id of the next account.
///
/// - [readMessages] is a synchronous pull of the current Rust-side snapshot.
///   Decoded [ChatMessage] objects are cached by item revision, so unchanged
///   messages keep their identity across reads (the list widget relies on
///   `identical()` to keep measurements) and only new/edited items are decoded.
/// - [open] / [loadPrevious] / [loadNext] are async commands completed by
///   Rust.
/// - [changes] emits the snapshot revision whenever Rust publishes a new one;
///   the payload is deliberately not included, callers pull it instead.
class NativeTimeline implements ChatTimelineSource {
  /// Of the account of [hub], or without one of the account in front now.
  NativeTimeline(
    String roomId, {
    String? threadRootEventId,
    String? focusedEventId,
    AccountHub? hub,
  }) : this._(roomId, threadRootEventId, focusedEventId, hub ?? Hub.current);

  NativeTimeline._(
    this.roomId,
    this.threadRootEventId,
    this.focusedEventId,
    this._hub,
  ) : _accountUtf8 = NativeUtf8(_hub.accountId ?? ''),
      _keyUtf8 = NativeUtf8(_key(roomId, threadRootEventId, focusedEventId));

  static final _jsonUtf8 = const Utf8Decoder().fuse(const JsonDecoder());

  final String roomId;

  /// Set when this is the timeline of a thread rather than the room's main
  /// timeline.
  final String? threadRootEventId;

  /// Set when this timeline was loaded around an event rather than following
  /// the live end; it then gets no new messages from sync.
  @override
  final String? focusedEventId;
  final AccountHub _hub;
  final NativeUtf8 _accountUtf8;
  final NativeUtf8 _keyUtf8;
  bool _opened = false;

  @override
  String? readMarkerMessageId;

  /// Decoded messages by item revision per view key, least recently read
  /// first. Rust keeps a room's main timeline after its view closes, and
  /// revisions are global, so reopening a room reuses the unchanged messages
  /// instead of decoding the whole snapshot again.
  static final _decodedByKey = <String, Map<int, ChatMessage>>{};

  /// Mirrors `MAX_RETAINED_MAIN_TIMELINES` in
  /// `native/meteor-matrix/src/timelines/mod.rs`, but evicts by last read
  /// and counts thread and focused timelines too: a miss only costs one
  /// decode of the snapshot, which does not justify mirroring Rust's policy.
  static const _maxRetainedDecodes = 10;

  /// Open views of thread and focused timelines per view key. Rust drops
  /// those on the first close, while a voice message playing on can keep one
  /// open next to a page showing it.
  static final _openViewsByKey = <String, int>{};

  /// Forgets every decoded message, which holds decrypted content of the
  /// signed-in account, and the views of its timelines.
  static void clearSessionState() {
    _decodedByKey.clear();
    _openViewsByKey.clear();
  }

  /// Timeline keys only say which room, which two accounts can share.
  String get _viewKey =>
      '${_hub.accountId}|${_key(roomId, threadRootEventId, focusedEventId)}';

  /// Mirrors `TimelineTarget::key` in `native/meteor-matrix/src/timelines/target.rs`.
  static String _key(
    String roomId,
    String? threadRootEventId,
    String? focusedEventId,
  ) => [
    roomId,
    if (threadRootEventId != null) 'thread|$threadRootEventId',
    if (focusedEventId != null) 'focus|$focusedEventId',
  ].join('|');

  @override
  Stream<int> get changes {
    final key = _key(roomId, threadRootEventId, focusedEventId);
    return _hub.events.timelineChanged
        .where((event) => event.timelineKey == key)
        .map((event) => event.revision);
  }

  @override
  Stream<TimelineLifecycle> get lifecycle {
    final key = _key(roomId, threadRootEventId, focusedEventId);
    return _hub.events.timelineLifecycle.where(
      (event) => event.timelineKey == key,
    );
  }

  @override
  Future<FocusedTimelineOpening> open() async {
    final focusedEventId = this.focusedEventId;
    if (!_opened && _isDroppedOnClose) {
      _openViewsByKey.update(_viewKey, (views) => views + 1, ifAbsent: () => 1);
    }
    _opened = true;
    if (focusedEventId == null) {
      await _hub.timelineOpen(roomId, threadRootEventId: threadRootEventId);
      return const FocusedTimelineOpening();
    }
    return _hub.focusedTimelineOpen(
      roomId,
      focusedEventId,
      threadRootEventId: threadRootEventId,
    );
  }

  /// Returns whether the start of the room (or thread) history has been
  /// reached.
  @override
  Future<bool> loadPrevious(int limit) => _hub.timelineLoadPrevious(
    roomId,
    limit,
    threadRootEventId: threadRootEventId,
    focusedEventId: focusedEventId,
  );

  /// Returns whether the newest message has been reached, which a live
  /// timeline always has.
  @override
  Future<bool> loadNext(int limit) => _hub.timelineLoadNext(
    roomId,
    limit,
    threadRootEventId: threadRootEventId,
    focusedEventId: focusedEventId,
  );

  @override
  Future<bool> fetchReplyDetails(String replyEventId) =>
      _hub.timelineFetchReplyDetails(
        roomId,
        replyEventId,
        threadRootEventId: threadRootEventId,
        focusedEventId: focusedEventId,
      );

  /// Returns `null` until Rust has published a snapshot for this room.
  @override
  List<ChatMessage>? readMessages() {
    final native = MeteorNative.instance;
    final snapshot = native.timelineSnapshot(
      _accountUtf8.pointer,
      _accountUtf8.length,
      _keyUtf8.pointer,
      _keyUtf8.length,
    );
    if (snapshot == nullptr) {
      return null;
    }

    try {
      final length = native.snapshotLen(snapshot);
      final key = _viewKey;
      final decodedByRevision = _decodedByKey.remove(key) ?? const {};
      final messages = <ChatMessage>[];
      final retained = <int, ChatMessage>{};
      for (var index = 0; index < length; index++) {
        final revision = native.snapshotItemRevision(snapshot, index);
        final message =
            decodedByRevision[revision] ?? _decode(native, snapshot, index);
        retained[revision] = message;
        messages.add(message);
      }
      _decodedByKey[key] = retained;
      if (_decodedByKey.length > _maxRetainedDecodes) {
        _decodedByKey.remove(_decodedByKey.keys.first);
      }
      final readMarkerIndex = native.snapshotReadMarkerIndex(snapshot);
      readMarkerMessageId = readMarkerIndex >= 0 && readMarkerIndex < length
          ? messages[readMarkerIndex].id
          : null;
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

  bool get _isDroppedOnClose =>
      threadRootEventId != null || focusedEventId != null;

  /// Counts this view out and tells whether another one still shows the
  /// timeline.
  bool _leavesOtherViews() {
    final key = _viewKey;
    final remaining = (_openViewsByKey[key] ?? 0) - 1;
    if (remaining > 0) {
      _openViewsByKey[key] = remaining;
      return true;
    }
    _openViewsByKey.remove(key);
    return false;
  }

  /// Nobody is left to tell of a close that failed: the view is gone.
  static Future<void> _closing(Future<void> close) async {
    try {
      await close;
    } on HubException catch (error) {
      debugPrint('NativeTimeline: closing failed: $error');
    }
  }

  @override
  void dispose() {
    _accountUtf8.dispose();
    _keyUtf8.dispose();
    if (_isDroppedOnClose) {
      if (_opened && _leavesOtherViews()) {
        return;
      }
      _decodedByKey.remove(_viewKey);
    }
    final threadRootEventId = this.threadRootEventId;
    final focusedEventId = this.focusedEventId;
    if (focusedEventId != null) {
      unawaited(
        _closing(
          _hub.focusedTimelineClose(
            roomId,
            focusedEventId,
            threadRootEventId: threadRootEventId,
          ),
        ),
      );
    } else if (threadRootEventId != null) {
      unawaited(_closing(_hub.threadTimelineClose(roomId, threadRootEventId)));
    } else if (_opened) {
      // Rust balances every close against an open, so a view that never
      // opened must not close.
      unawaited(_closing(_hub.timelineClose(roomId)));
    }
  }
}
