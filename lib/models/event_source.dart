import 'package:meteor/models/json.dart';
import 'package:meteor/models/generated/event_source.g.dart';

export 'package:meteor/models/generated/event_source.g.dart' show EventSource;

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

/// What the user interface asks of a [EventSource].
extension EventSourceReading on EventSource {
  bool get isEncrypted => decryptedJson != null || decryptionFailure != null;
}
