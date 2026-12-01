import 'package:meteor/models/json.dart';
import 'package:meteor/services/native/generated/event_names.g.dart';

/// What happened to a timeline as a whole, beyond its messages changing.
///
/// Mirrors the `timeline_history_gap` event of `AccountEvent`.
sealed class TimelineLifecycle {
  /// The key of the timeline, see `TimelineChanged.timelineKey`.
  final String timelineKey;

  const TimelineLifecycle(this.timelineKey);

  static const eventNames = {HubEventNames.timelineHistoryGap};

  /// Decodes one of [eventNames].
  static TimelineLifecycle fromEvent(String name, JsonMap json) =>
      TimelineHistoryGap(
        json.string('timelineKey'),
        filled: json.boolean('filled'),
        reachedStart: json.boolean('reachedStart'),
      );
}

/// Loading back the history a rebuilt timeline carries over failed, leaving a
/// gap below it, or it is loaded now ([filled]). Rust tries again once sync
/// recovers; until then, paginating carries on loading it.
final class TimelineHistoryGap extends TimelineLifecycle {
  final bool filled;

  /// Set once [filled] and the start of the history is loaded as well.
  final bool reachedStart;

  const TimelineHistoryGap(
    super.timelineKey, {
    required this.filled,
    required this.reachedStart,
  });
}
