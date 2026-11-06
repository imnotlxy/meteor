import 'package:meteor/models/json.dart';

/// Result of opening a focused timeline. Mirrors `FocusedTimelineData` in
/// `native/meteor-dto/src/messages.rs`.
class FocusedTimelineOpening {
  /// Set when the event belongs to this thread, which a room's main view
  /// cannot show; the focused timeline was opened for that thread's view
  /// instead.
  final String? threadRootEventId;

  const FocusedTimelineOpening({this.threadRootEventId});

  factory FocusedTimelineOpening.fromJson(JsonMap json) =>
      FocusedTimelineOpening(
        threadRootEventId: json.stringOrNull('threadRootEventId'),
      );
}
