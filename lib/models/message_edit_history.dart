import 'package:meteor/models/json.dart';
import 'package:meteor/models/message_document.dart';

/// One version of an edited message: the original or one of its edits.
class MessageVersion {
  final String eventId;
  final DateTime timestamp;

  /// The body, or a media message's caption; empty when [isUnableToDecrypt].
  final String body;
  final String? formattedBody;

  /// What Rust read out of [formattedBody].
  final MessageDocumentData? document;
  final bool isUnableToDecrypt;

  /// The version the bubble shows.
  final bool isCurrent;

  const MessageVersion({
    required this.eventId,
    required this.timestamp,
    required this.body,
    this.formattedBody,
    this.document,
    this.isUnableToDecrypt = false,
    this.isCurrent = false,
  });

  factory MessageVersion.fromJson(JsonMap json) {
    return MessageVersion(
      eventId: json.string('eventId'),
      timestamp: DateTime.fromMillisecondsSinceEpoch(
        json.integer('timestampMillis'),
      ),
      body: json.string('body'),
      formattedBody: json.stringOrNull('formattedBody'),
      document: switch (json.mapOrNull('document')) {
        final document? => MessageDocumentData.fromJson(document),
        null => null,
      },
      isUnableToDecrypt: json.boolean('isUnableToDecrypt'),
      isCurrent: json.boolean('isCurrent'),
    );
  }
}

/// Every version of a message, decoded from `MessageEditHistoryData` in
/// `native/meteor-dto/src/edit_history.rs`.
class MessageEditHistory {
  /// Edits newest first by server timestamp, then the original. At most one
  /// is [MessageVersion.isCurrent], none while the shown edit is being sent.
  final List<MessageVersion> versions;

  const MessageEditHistory(this.versions);

  factory MessageEditHistory.fromJson(JsonMap json) {
    return MessageEditHistory(json.list('versions', MessageVersion.fromJson));
  }
}
