import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// The animation controllers made while it watches, and which of them are
/// still to be disposed: what rests should hold none.
class AnimationControllerWatch {
  AnimationControllerWatch() {
    FlutterMemoryAllocations.instance.addListener(_onEvent);
  }

  final created = <Object>{};
  final _disposed = <Object>{};

  Iterable<Object> get undisposed =>
      created.where((controller) => !_disposed.contains(controller));

  /// What the app's own motion widgets made, apart from the controllers
  /// that the framework's widgets keep for as long as they live.
  Iterable<AnimationController> get ownMotion =>
      created.cast<AnimationController>().where(
        (controller) => controller.debugLabel?.startsWith('Motion') ?? false,
      );

  Iterable<AnimationController> get undisposedOwnMotion =>
      ownMotion.where((controller) => !_disposed.contains(controller));

  void _onEvent(ObjectEvent event) {
    if (event.object is! AnimationController) {
      return;
    }
    switch (event) {
      case ObjectCreated():
        created.add(event.object);
      case ObjectDisposed():
        _disposed.add(event.object);
    }
  }

  void dispose() => FlutterMemoryAllocations.instance.removeListener(_onEvent);
}
