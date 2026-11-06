import 'package:meteor/models/json.dart';
import 'package:meteor/services/native/hub.dart';

/// Outcome of forwarding messages into one target room.
class ForwardTargetResult {
  final String roomId;
  final int forwardedCount;

  /// The raw error; show [errorCode] instead.
  final String? error;
  final HubErrorCode? errorCode;

  const ForwardTargetResult({
    required this.roomId,
    required this.forwardedCount,
    this.error,
    this.errorCode,
  });

  bool get succeeded => error == null;

  factory ForwardTargetResult.fromJson(JsonMap json) {
    final errorCode = json.stringOrNull('errorCode');
    return ForwardTargetResult(
      roomId: json.string('roomId'),
      forwardedCount: json.integer('forwardedCount'),
      error: json.stringOrNull('error'),
      errorCode: errorCode == null ? null : HubErrorCode.fromWire(errorCode),
    );
  }
}

/// Decodes `ForwardMessagesResultData` from `native/meteor-dto/src/messages.rs`.
class ForwardMessagesResult {
  final List<ForwardTargetResult> targets;
  final List<String> skippedEventIds;

  const ForwardMessagesResult({
    required this.targets,
    this.skippedEventIds = const [],
  });

  Iterable<ForwardTargetResult> get failedTargets =>
      targets.where((target) => !target.succeeded);

  factory ForwardMessagesResult.fromJson(JsonMap json) {
    return ForwardMessagesResult(
      targets: json.list('targets', ForwardTargetResult.fromJson),
      skippedEventIds: json.stringList('skippedEventIds'),
    );
  }
}
