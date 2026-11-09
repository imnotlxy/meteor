import 'package:meteor/models/json.dart';

/// Why an encrypted event has no clear copy, decoded from
/// `DecryptionFailureData` in `native/meteor-dto/src/event_source.rs`.
sealed class DecryptionFailure {
  const DecryptionFailure();

  factory DecryptionFailure.fromJson(JsonMap json) => switch (json.string(
    'kind',
  )) {
    'missingKey' => MissingKeyFailure(json.stringOrNull('sessionId')),
    'withheld' => WithheldKeyFailure(json.string('code')),
    'unknownMessageIndex' => const OtherDecryptionFailure(
      DecryptionFailureKind.unknownMessageIndex,
    ),
    'malformedEvent' => const OtherDecryptionFailure(
      DecryptionFailureKind.malformedEvent,
    ),
    'decryptionFailed' => const OtherDecryptionFailure(
      DecryptionFailureKind.decryptionFailed,
    ),
    'invalidPayload' => const OtherDecryptionFailure(
      DecryptionFailureKind.invalidPayload,
    ),
    'mismatchedIdentityKeys' => const OtherDecryptionFailure(
      DecryptionFailureKind.mismatchedIdentityKeys,
    ),
    'senderNotTrusted' => const OtherDecryptionFailure(
      DecryptionFailureKind.senderNotTrusted,
    ),
    'redacted' => const OtherDecryptionFailure(DecryptionFailureKind.redacted),
    _ => const OtherDecryptionFailure(DecryptionFailureKind.unknown),
  };
}

final class MissingKeyFailure extends DecryptionFailure {
  final String? sessionId;

  const MissingKeyFailure(this.sessionId);
}

/// The sender's device declined to share the key, e.g. with `m.unverified`.
final class WithheldKeyFailure extends DecryptionFailure {
  final String code;

  const WithheldKeyFailure(this.code);
}

enum DecryptionFailureKind {
  unknownMessageIndex,
  malformedEvent,
  decryptionFailed,
  invalidPayload,
  mismatchedIdentityKeys,
  senderNotTrusted,
  redacted,
  unknown,
}

final class OtherDecryptionFailure extends DecryptionFailure {
  final DecryptionFailureKind kind;

  const OtherDecryptionFailure(this.kind);
}

/// An event as the store holds it, with its JSON already indented by Rust,
/// decoded from `EventSourceData` in `native/meteor-dto/src/event_source.rs`.
class EventSource {
  final String eventId;
  final String roomId;
  final String sender;
  final DateTime timestamp;

  /// `m.room.encrypted` for an encrypted event.
  final String json;
  final String? decryptedJson;
  final DecryptionFailure? decryptionFailure;

  const EventSource({
    required this.eventId,
    required this.roomId,
    required this.sender,
    required this.timestamp,
    required this.json,
    this.decryptedJson,
    this.decryptionFailure,
  });

  bool get isEncrypted => decryptedJson != null || decryptionFailure != null;

  factory EventSource.fromJson(JsonMap json) {
    return EventSource(
      eventId: json.string('eventId'),
      roomId: json.string('roomId'),
      sender: json.string('sender'),
      timestamp: DateTime.fromMillisecondsSinceEpoch(
        json.integer('timestampMillis'),
      ),
      json: json.string('json'),
      decryptedJson: json.stringOrNull('decryptedJson'),
      decryptionFailure: switch (json.mapOrNull('decryptionFailure')) {
        final failure? => DecryptionFailure.fromJson(failure),
        null => null,
      },
    );
  }
}
