import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Gives the Android app the night mode of the theme mode chosen in Meteor
/// (`AppNightMode.kt`), so the splash screen Android shows while Meteor comes
/// back to a notification is light or dark like the app, not like the system.
class AndroidNightMode {
  static const _channel = MethodChannel('cc.lxy.meteor/night_mode');

  ThemeMode? _sent;

  Future<void> follow(ThemeMode themeMode) async {
    if (defaultTargetPlatform != TargetPlatform.android || themeMode == _sent) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('set', themeMode.name);
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
    _sent = themeMode;
  }
}
