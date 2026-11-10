// Quitting while the portal asks for the cameras.
import 'dart:async';
import 'dart:ui';

import 'package:meteor/services/linux_window_frame.dart';

import 'camera_portal.dart';

/// Lets the app quit only once the portal's question for the cameras is off
/// the screen: the portal stores a denial, for good, when the app that asked
/// goes away under its question. Until the user answers, the app runs on
/// without its window, as it would have looked had it quit.
class CameraQuestionExit {
  CameraQuestionExit({this._portal, this._hideWindow = LinuxWindowFrame.hide});

  final CameraPortal? _portal;
  final Future<void> Function() _hideWindow;
  Completer<void>? _shownAgain;
  var _hidden = false;

  /// Whether the app may quit, once it may. It may not when the user brought
  /// the window back while the question was still asked.
  Future<bool> mayExit() async {
    final answered = _portal?.questionAnswered;
    if (answered == null) return true;
    final shownAgain = _shownAgain = Completer<void>();
    _hidden = false;
    await _hideWindow();
    final exits = await Future.any([
      answered.then((_) => true),
      shownAgain.future.then((_) => false),
    ]);
    if (_shownAgain == shownAgain) _shownAgain = null;
    return exits;
  }

  void lifecycleChanged(AppLifecycleState state) {
    final shownAgain = _shownAgain;
    if (shownAgain == null || shownAgain.isCompleted) return;
    switch (state) {
      case AppLifecycleState.hidden:
        _hidden = true;
      // The window was on the screen until the hiding took effect, which
      // these also tell of.
      case AppLifecycleState.resumed || AppLifecycleState.inactive:
        if (_hidden) shownAgain.complete();
      case AppLifecycleState.paused || AppLifecycleState.detached:
    }
  }
}
