/// Lets one run of a flow the user starts through at a time.
///
/// A flow that waits before it shows its dialog leaves what started it
/// within reach meanwhile. Starting it again then is dropped rather than
/// queued, as it would only show the same dialog once more.
class OneAtATime {
  bool _isRunning = false;

  /// Runs [flow], or answers null without running it while an earlier run
  /// is not over.
  Future<T?> run<T>(Future<T> Function() flow) async {
    if (_isRunning) {
      return null;
    }
    _isRunning = true;
    try {
      return await flow();
    } finally {
      _isRunning = false;
    }
  }
}
