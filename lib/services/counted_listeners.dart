import 'package:flutter/foundation.dart';

/// Tells when a notifier gets its first listener and loses its last.
///
/// Counted rather than read from [hasListeners], which stays up while a
/// listener that removed itself during a notification is notified.
mixin CountedListeners on ChangeNotifier {
  int _listeners = 0;

  bool get isListenedTo => _listeners > 0;

  /// Runs before the first listener is added.
  void onFirstListener() {}

  /// Runs after the last listener is removed.
  void onNoListeners() {}

  @override
  void addListener(VoidCallback listener) {
    if (_listeners++ == 0) {
      onFirstListener();
    }
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (_listeners > 0 && --_listeners == 0) {
      onNoListeners();
    }
  }
}
