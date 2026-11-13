import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:meteor/services/darwin_platform.dart';
import 'package:path_provider/path_provider.dart';

/// Resolves the directory holding the Matrix session, stores and settings.
///
/// On iOS and macOS the directory lives in the App Group container so the
/// notification service extension can open the same session store. When the
/// container is unavailable (e.g. an unsigned development build without the
/// entitlement), and on every other platform, Application Support is used.
abstract final class AppDataDirectory {
  static const _directoryName = 'meteor';

  static Future<String> resolve() async {
    final baseDirectory =
        await DarwinPlatform.appGroupContainerPath() ??
        (await getApplicationSupportDirectory()).path;
    return '$baseDirectory${Platform.pathSeparator}$_directoryName';
  }

  /// [resolve] for the app's start, which also keeps the directory out of
  /// the system's backups before anything is stored there: a restored copy
  /// of its tokens and keys would be a clone of the device. Android leaves
  /// the app's data out by its manifest; see docs/backups.md.
  static Future<String> prepare({
    Future<String> Function() resolveDirectory = resolve,
    Future<void> Function(String path) excludeFromBackup =
        DarwinPlatform.excludeFromBackup,
  }) async {
    final directory = await resolveDirectory();
    try {
      await excludeFromBackup(directory);
    } on Exception catch (error) {
      // Not worth failing the start over: the next start tries again.
      debugPrint('AppDataDirectory: not excluded from backups: $error');
    }
    return directory;
  }
}
