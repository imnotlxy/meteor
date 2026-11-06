import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/message_preview.dart';

/// One-line preview of a thread root or thread reply.
class ThreadEventPreview {
  final String? eventId;
  final String senderId;
  final String senderName;
  final String? senderAvatarUrl;
  final MessagePreview preview;
  final DateTime timestamp;

  const ThreadEventPreview({
    this.eventId,
    required this.senderId,
    required this.senderName,
    this.senderAvatarUrl,
    required this.preview,
    required this.timestamp,
  });

  /// Decodes `ThreadEventPreviewData` from `native/meteor-dto/src/messages.rs`.
  factory ThreadEventPreview.fromJson(JsonMap json) {
    return ThreadEventPreview(
      eventId: json.stringOrNull('eventId'),
      senderId: json.string('senderId'),
      senderName: json.string('senderName'),
      senderAvatarUrl: json.stringOrNull('senderAvatarUrl'),
      preview: MessagePreview.fromJson(json.mapOrNull('preview')!),
      timestamp: DateTime.fromMillisecondsSinceEpoch(
        json.integer('timestampMillis'),
      ),
    );
  }
}

/// Reply count and latest reply shown under a thread root.
class ChatThreadSummary {
  final int replyCount;

  /// `null` while the latest reply has not been loaded yet.
  final ThreadEventPreview? latestReply;

  const ChatThreadSummary({required this.replyCount, this.latestReply});

  String replyCountLabel(AppLocalizations l10n) =>
      l10n.threadReplyCount(replyCount);

  /// Decodes `ChatThreadSummaryData` from `native/meteor-dto/src/messages.rs`.
  factory ChatThreadSummary.fromJson(JsonMap json) {
    final latestReply = json.mapOrNull('latestReply');
    return ChatThreadSummary(
      replyCount: json.integer('numReplies'),
      latestReply: latestReply == null
          ? null
          : ThreadEventPreview.fromJson(latestReply),
    );
  }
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

class RoomThreadsPage {
  final List<RoomThread> threads;
  final bool endReached;

  const RoomThreadsPage({required this.threads, required this.endReached});

  /// Decodes `RoomThreadsPageData` from `native/meteor-dto/src/messages.rs`.
  factory RoomThreadsPage.fromJson(JsonMap json) {
    return RoomThreadsPage(
      threads: json.list('threads', RoomThread.fromJson),
      endReached: json.boolean('endReached'),
    );
  }
}
