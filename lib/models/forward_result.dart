import 'package:meteor/models/generated/messages.g.dart';

export 'package:meteor/models/generated/messages.g.dart'
    show ForwardMessagesResult, ForwardTargetResult;

/// What the user interface asks of a [ForwardTargetResult].
extension ForwardTargetResultReading on ForwardTargetResult {
  bool get succeeded => error == null;
}

/// What the user interface asks of a [ForwardMessagesResult].
extension ForwardMessagesResultReading on ForwardMessagesResult {
  Iterable<ForwardTargetResult> get failedTargets =>
      targets.where((target) => !target.succeeded);
}
