import 'package:meteor/models/json.dart';

/// An attachment upload or download, decoded from `TransferData` in
/// `native/meteor-dto/src/transfers.rs`.
class Transfer {
  final String id;
  final TransferDirection direction;
  final String roomId;

  /// The local echo an upload belongs to.
  final String? transactionId;

  /// The media source a download was started with.
  final String? mediaSource;
  final String fileName;
  final TransferPhase phase;
  final int transferredBytes;

  /// `null` while the size is unknown.
  final int? totalBytes;
  final TransferFailure? failure;

  /// The raw error, only for users who opted into verbose errors.
  final String? errorMessage;

  /// A failed upload the send queue resumes on its own.
  final bool retriesAutomatically;
  final bool canCancel;
  final bool canRetry;

  const Transfer({
    required this.id,
    required this.direction,
    required this.roomId,
    this.transactionId,
    this.mediaSource,
    required this.fileName,
    required this.phase,
    this.transferredBytes = 0,
    this.totalBytes,
    this.failure,
    this.errorMessage,
    this.retriesAutomatically = false,
    this.canCancel = false,
    this.canRetry = false,
  });

  factory Transfer.fromJson(JsonMap json) {
    final failure = json.stringOrNull('failure');
    return Transfer(
      id: json.string('id'),
      direction: enumFromJson(
        TransferDirection.values,
        json.string('direction'),
      ),
      roomId: json.string('roomId'),
      transactionId: json.stringOrNull('transactionId'),
      mediaSource: json.stringOrNull('mediaSource'),
      fileName: json.string('fileName'),
      phase: enumFromJson(TransferPhase.values, json.string('phase')),
      transferredBytes: json.integer('transferredBytes'),
      totalBytes: json.integerOrNull('totalBytes'),
      failure: failure == null
          ? null
          : enumFromJsonOrNull(TransferFailure.values, failure) ??
                TransferFailure.unknown,
      errorMessage: json.stringOrNull('errorMessage'),
      retriesAutomatically: json.boolean('retriesAutomatically'),
      canCancel: json.boolean('canCancel'),
      canRetry: json.boolean('canRetry'),
    );
  }

  bool get isActive => phase.isActive;

  /// Over for good: dismissing it loses nothing. A failed upload is not, as
  /// its message still waits in the send queue.
  bool get isFinished => switch (phase) {
    TransferPhase.completed || TransferPhase.cancelled => true,
    TransferPhase.failed => direction == TransferDirection.download,
    _ => false,
  };

  /// Still under way, including an upload the send queue retries by itself.
  bool get isPending =>
      isActive || (phase == TransferPhase.failed && retriesAutomatically);

  /// Between 0 and 1 while bytes are being counted against a known total;
  /// `null` when the phase cannot measure itself or the size is unknown.
  double? get fraction {
    final total = totalBytes;
    if (!phase.isMeasured || total == null || total <= 0) {
      return null;
    }
    return (transferredBytes / total).clamp(0.0, 1.0);
  }
}

enum TransferDirection { upload, download }

enum TransferPhase {
  preparing,
  encrypting,
  uploading,
  sending,
  downloading,
  decrypting,
  saving,
  completed,
  failed,
  cancelled;

  bool get isActive => switch (this) {
    completed || failed || cancelled => false,
    _ => true,
  };

  /// The phases that count bytes as they go; the others report nothing until
  /// they are over.
  bool get isMeasured => switch (this) {
    uploading || downloading || decrypting || saving => true,
    _ => false,
  };
}

enum TransferFailure {
  network,
  timeout,
  rateLimited,
  forbidden,
  signedOut,
  notFound,
  tooLarge,
  server,
  unsupported,
  invalid,
  decryption,
  saveDenied,
  storageFull,
  fileChanged,
  unknown,
}
