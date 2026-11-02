import 'dart:math' as math;

/// Throttles automatic pagination after failures.
///
/// Prefetch runs on every snapshot refresh, scroll tick or swipe past the
/// last page, so a broken connection would otherwise retry in a tight loop.
/// After each consecutive failure automatic loads are held back for an
/// exponentially growing, capped delay; explicit retries ignore the hold.
class HistoryPaginationBackoff {
  static const Duration initialDelay = Duration(seconds: 2);
  static const Duration maxDelay = Duration(minutes: 1);

  final DateTime Function() _now;
  int _consecutiveFailures = 0;
  DateTime? _retryAt;

  HistoryPaginationBackoff({DateTime Function()? now})
    : _now = now ?? DateTime.now;

  bool get hasFailed => _consecutiveFailures > 0;

  bool get allowsAutomaticLoad {
    final retryAt = _retryAt;
    return retryAt == null || !_now().isBefore(retryAt);
  }

  /// Registers a failure and returns how long automatic loads are held back.
  Duration recordFailure() {
    _consecutiveFailures++;
    final multiplier = 1 << math.min(_consecutiveFailures - 1, 16);
    final delay = initialDelay * multiplier;
    final cappedDelay = delay > maxDelay ? maxDelay : delay;
    _retryAt = _now().add(cappedDelay);
    return cappedDelay;
  }

  void reset() {
    _consecutiveFailures = 0;
    _retryAt = null;
  }
}
