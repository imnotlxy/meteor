import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// The GNU/Linux window as seen by the GTK runner.
@immutable
class LinuxWindowFrameState {
  const LinuxWindowFrameState({
    required this.useSystemTitleBar,
    required this.isHeaderBarActive,
    required this.isX11,
  });

  /// The stored preference, which only takes effect on the next launch.
  final bool useSystemTitleBar;

  /// Whether this run shows Meteor's tinted GtkHeaderBar.
  final bool isHeaderBarActive;

  /// Whether GDK drives this window through X11, XWayland included.
  final bool isX11;

  bool get needsRestart => useSystemTitleBar == isHeaderBarActive;
}

/// Colors for the GtkHeaderBar, which GTK styles outside Flutter's theme.
///
/// Two are the same when GTK gets the same 8-bit colors for them.
@immutable
class LinuxHeaderBarColors {
  const LinuxHeaderBarColors({
    required this.background,
    required this.foreground,
    required this.secondaryForeground,
    required this.isDark,
  });

  final Color background;
  final Color foreground;
  final Color secondaryForeground;
  final bool isDark;

  @override
  bool operator ==(Object other) =>
      other is LinuxHeaderBarColors &&
      other.background.toARGB32() == background.toARGB32() &&
      other.foreground.toARGB32() == foreground.toARGB32() &&
      other.secondaryForeground.toARGB32() == secondaryForeground.toARGB32() &&
      other.isDark == isDark;

  @override
  int get hashCode => Object.hash(
    background.toARGB32(),
    foreground.toARGB32(),
    secondaryForeground.toARGB32(),
    isDark,
  );
}

/// Talks to the GTK runner about the window's title bar on GNU/Linux.
///
/// The runner builds the window before Flutter starts, so it owns the
/// "Use system title bar" preference and applies changes on the next launch.
abstract final class LinuxWindowFrame {
  static const _channel = MethodChannel('cc.lxy.meteor/window_frame');

  /// Null when not on GNU/Linux or the runner does not offer the channel.
  static final state = ValueNotifier<LinuxWindowFrameState?>(null);

  static Future<void> initialize() async {
    if (!Platform.isLinux) {
      return;
    }

    try {
      final result = await _channel.invokeMapMethod<String, Object?>(
        'getState',
      );
      if (result == null) {
        return;
      }
      state.value = LinuxWindowFrameState(
        useSystemTitleBar: result['useSystemTitleBar'] as bool? ?? false,
        isHeaderBarActive: result['isHeaderBarActive'] as bool? ?? false,
        isX11: result['isX11'] as bool? ?? false,
      );
    } on MissingPluginException {
      // Test hosts and embedders other than the Meteor runner.
    }
  }

  /// Takes the window off the screen, with the app still running. Launching
  /// the app again shows it.
  static Future<void> hide() async {
    try {
      await _channel.invokeMethod<void>('hide');
    } on MissingPluginException {
      // Test hosts and embedders other than the Meteor runner.
    }
  }

  static Future<void> setUseSystemTitleBar(bool useSystemTitleBar) async {
    final current = state.value;
    if (current == null || current.useSystemTitleBar == useSystemTitleBar) {
      return;
    }

    await _channel.invokeMethod<void>(
      'setUseSystemTitleBar',
      useSystemTitleBar,
    );
    state.value = LinuxWindowFrameState(
      useSystemTitleBar: useSystemTitleBar,
      isHeaderBarActive: current.isHeaderBarActive,
      isX11: current.isX11,
    );
  }

  static Future<void> setHeaderBarColors(LinuxHeaderBarColors colors) async {
    if (state.value?.isHeaderBarActive != true) {
      return;
    }

    await _channel.invokeMethod<void>('setHeaderBarColors', {
      'background': colors.background.toARGB32(),
      'foreground': colors.foreground.toARGB32(),
      'secondaryForeground': colors.secondaryForeground.toARGB32(),
      'dark': colors.isDark,
    });
  }
}
