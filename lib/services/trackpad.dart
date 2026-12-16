import 'package:meteor/services/linux_window_frame.dart';

/// What the Linux runner adds to Flutter's view of the trackpad: on X11 the
/// kind of display.
abstract final class Trackpad {
  /// Whether a pan starts and ends with the fingers on the trackpad. X11
  /// scroll events carry no such phases, so GDK can only take a zero delta for
  /// an end, and a gesture that commits on lifting the fingers can't rely on
  /// it.
  static bool get reportsGesturePhases =>
      LinuxWindowFrame.state.value?.isX11 != true;
}
