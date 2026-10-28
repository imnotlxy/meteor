import 'package:meteor/models/json.dart';

/// Outcome of forwarding messages into one target room.
class ForwardTargetResult {
  final String roomId;
  final int forwardedCount;
  final String? error;

  const ForwardTargetResult({
    required this.roomId,
    required this.forwardedCount,
    this.error,
  });

  bool get succeeded => error == null;

  factory ForwardTargetResult.fromJson(JsonMap json) {
    return ForwardTargetResult(
      roomId: json.string('roomId'),
      forwardedCount: json.integer('forwardedCount'),
      error: json.stringOrNull('error'),
    );
  }
}

/// Decodes `ForwardMessagesResultData` from `native/hub/src/dto/messages.rs`.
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
