import 'dart:async';

import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/focused_timeline.dart';
import 'package:meteor/services/native/native_timeline.dart';

/// A [ChatTimelineSource] for widget tests that shows [messages] and loads
/// nothing unless told otherwise.
///
/// Tests configure loading through the `on…` callbacks, drive the timeline
/// with [replaceMessages], [notifyChanged] and [emitLifecycle], and subclass
/// it when the fake needs state of its own.
class FakeTimeline implements ChatTimelineSource {
  FakeTimeline({
    this.messages = const [],
    this.focusedEventId,
    this.onOpen,
    this.onLoadPrevious,
    this.onLoadNext,
    this.onFetchReplyDetails,
    this.readMarkerMessageId,
  });

  List<ChatMessage> messages;

  @override
  String? readMarkerMessageId;

  @override
  final String? focusedEventId;

  final Future<FocusedTimelineOpening> Function()? onOpen;

  /// Returns whether the start of the history has been reached; `true`
  /// without it.
  final Future<bool> Function(int limit)? onLoadPrevious;

  /// Returns whether the newest message has been reached; `true` without it.
  final Future<bool> Function(int limit)? onLoadNext;

  /// Returns whether the timeline holds the reply; `true` without it.
  final Future<bool> Function(String replyEventId)? onFetchReplyDetails;

  int loadPreviousCalls = 0;
  int reads = 0;
  bool isDisposed = false;

  final StreamController<int> _changes = StreamController.broadcast();
  final StreamController<TimelineLifecycle> _lifecycle =
      StreamController.broadcast();
  int _revision = 0;

  @override
  Stream<int> get changes => _changes.stream;

  @override
  Stream<TimelineLifecycle> get lifecycle => _lifecycle.stream;

  void replaceMessages(List<ChatMessage> next) {
    messages = next;
    notifyChanged();
  }

  /// Tells the page that [readMessages] returns something new.
  void notifyChanged() => _changes.add(++_revision);

  void emitLifecycle(TimelineLifecycle event) => _lifecycle.add(event);

  @override
  Future<FocusedTimelineOpening> open() =>
      onOpen?.call() ?? Future.value(const FocusedTimelineOpening());

  @override
  Future<bool> loadPrevious(int limit) {
    loadPreviousCalls++;
    return onLoadPrevious?.call(limit) ?? Future.value(true);
  }

  @override
  Future<bool> loadNext(int limit) =>
      onLoadNext?.call(limit) ?? Future.value(true);

  @override
  Future<bool> fetchReplyDetails(String replyEventId) =>
      onFetchReplyDetails?.call(replyEventId) ?? Future.value(true);

  @override
  List<ChatMessage>? readMessages() {
    reads++;
    return messages;
  }

  @override
  void dispose() => isDisposed = true;
}
