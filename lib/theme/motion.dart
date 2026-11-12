import 'package:material_ui/material_ui.dart';

/// The app's motion scale: Material 3 duration steps and easing curves, read
/// through [Motion.of] so that every animation ends at once when the system
/// asks for reduced motion. An animation with no time to run never shows the
/// shifted or scaled state it would start from, so nothing moves either.
///
/// Entering takes a step longer than leaving. Small elements such as icons
/// and badges take a short step, areas such as banners and panels a medium
/// one.
@immutable
class Motion {
  const Motion._({required this.isReduced});

  static const Motion _full = Motion._(isReduced: false);
  static const Motion _reduced = Motion._(isReduced: true);

  static Motion of(BuildContext context) =>
      MediaQuery.disableAnimationsOf(context) ? _reduced : _full;

  /// For something coming into view.
  static const Curve enter = Easing.emphasizedDecelerate;

  /// For something leaving the view.
  static const Curve exit = Easing.emphasizedAccelerate;

  /// For something that changes where it is.
  static const Curve inPlace = Easing.standard;

  /// Whether the system asks for reduced motion. Only what cannot be
  /// expressed as a duration needs to look at this.
  final bool isReduced;

  /// 100ms.
  Duration get short2 => _step(Durations.short2);

  /// 150ms.
  Duration get short3 => _step(Durations.short3);

  /// 200ms.
  Duration get short4 => _step(Durations.short4);

  /// 250ms.
  Duration get medium1 => _step(Durations.medium1);

  /// 300ms.
  Duration get medium2 => _step(Durations.medium2);

  /// 400ms.
  Duration get medium4 => _step(Durations.medium4);

  Duration _step(Duration full) => isReduced ? Duration.zero : full;
}
