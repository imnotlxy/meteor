import 'package:meteor/models/json.dart';

/// What happened to a timeline as a whole, beyond its messages changing.
///
/// Mirrors the `timeline_reset`, `timeline_replaced` and
/// `timeline_history_gap` events in `native/hub/src/ffi/events.rs`.
sealed class TimelineLifecycle {
  /// The key of the timeline, see `TimelineChanged.timelineKey`.
  final String timelineKey;

  const TimelineLifecycle(this.timelineKey);

  static const eventNames = {
    'timeline_reset',
    'timeline_replaced',
    'timeline_history_gap',
  };

  /// Decodes one of [eventNames].
  static TimelineLifecycle fromEvent(String name, JsonMap json) {
    final timelineKey = json.string('timelineKey');
    return switch (name) {
      'timeline_reset' => TimelineReset(timelineKey),
      'timeline_replaced' => TimelineReplaced(timelineKey),
      _ => TimelineHistoryGap(
        timelineKey,
        filled: json.boolean('filled'),
        reachedStart: json.boolean('reachedStart'),
      ),
    };
  }
}

/// Rebuilding the live timeline failed, so it starts over: what paginating it
/// returned so far no longer holds.
final class TimelineReset extends TimelineLifecycle {
  const TimelineReset(super.timelineKey);
}

/// Another instance took over the timeline, e.g. one rebuilt after a
/// reconnect: what was requested of the previous one no longer applies.
final class TimelineReplaced extends TimelineLifecycle {
  const TimelineReplaced(super.timelineKey);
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
