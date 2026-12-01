import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/generated/messages.g.dart';

export 'package:meteor/models/generated/messages.g.dart'
    show ChatThreadSummary, RoomThreadsPage, ThreadEventPreview;

/// What the user interface asks of a [ChatThreadSummary].
extension ChatThreadSummaryReading on ChatThreadSummary {
  String replyCountLabel(AppLocalizations l10n) =>
      l10n.threadReplyCount(replyCount);
}

/// An entry of a room's thread list.
class RoomThread {
  final ThreadEventPreview root;
  final ChatThreadSummary summary;

  const RoomThread({required this.root, required this.summary});

  String? get rootEventId => root.eventId;

  DateTime get latestActivity =>
      summary.latestReply?.timestamp ?? root.timestamp;

  /// Decodes `RoomThreadData` from `native/meteor-dto/src/messages.rs`.
  factory RoomThread.fromJson(JsonMap json) {
    return RoomThread(
      root: ThreadEventPreview.fromJson(json.mapOrNull('root')!),
      summary: ChatThreadSummary.fromJson(json),
    );
  }
}
