import 'dart:async';

/// Lets whoever started some work give up on it. The work checks
/// [isCancelled] between steps, or hands [whenCancelled] to a step that
/// would otherwise wait for as long as it takes.
class Cancellation {
  final Completer<void> _cancelled = Completer<void>();

  bool get isCancelled => _cancelled.isCompleted;

  Future<void> get whenCancelled => _cancelled.future;

  void cancel() {
    if (!isCancelled) {
      _cancelled.complete();
    }
  }
}
