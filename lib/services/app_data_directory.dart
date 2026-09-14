import 'dart:io';

import 'package:meteor/services/darwin_platform.dart';
import 'package:path_provider/path_provider.dart';

/// Resolves the directory holding the Matrix session, stores and settings.
///
/// On iOS and macOS the directory lives in the App Group container so the
/// notification service extension can open the same session store. Existing
/// installs are migrated from the previous Application Support location on
/// first launch; everywhere else the Application Support location is used.
abstract final class AppDataDirectory {
  static const _directoryName = 'meteor';

  static Future<String> resolve() async {
    final legacyPath = await _legacyPath();
    final groupContainer = await DarwinPlatform.appGroupContainerPath();
    if (groupContainer == null) {
      return legacyPath;
    }

    final sharedPath = '$groupContainer${Platform.pathSeparator}$_directoryName';
    await _migrate(from: legacyPath, to: sharedPath);
    return sharedPath;
  }

  static Future<String> _legacyPath() async {
    final appSupportDirectory = await getApplicationSupportDirectory();
    return '${appSupportDirectory.path}${Platform.pathSeparator}$_directoryName';
  }

  static Future<void> _migrate({
    required String from,
    required String to,
  }) async {
    final source = Directory(from);
    final target = Directory(to);
    if (await target.exists() || !await source.exists()) {
      return;
    }

    await target.parent.create(recursive: true);
    try {
      await source.rename(to);
      return;
    } on FileSystemException {
      // Cross-volume rename is not possible; fall through to a copy.
    }

    try {
      await _copyDirectory(source, target);
      await source.delete(recursive: true);
    } on FileSystemException {
      // Leave both copies in place rather than risk losing the session; the
      // next launch retries because the target may be incomplete.
      if (await target.exists()) {
        await target.delete(recursive: true);
      }
    }
  }

  static Future<void> _copyDirectory(Directory source, Directory target) async {
    await target.create(recursive: true);
    await for (final entity in source.list(followLinks: false)) {
      final targetPath =
          '${target.path}${Platform.pathSeparator}${entity.uri.pathSegments.where((s) => s.isNotEmpty).last}';
      if (entity is Directory) {
        await _copyDirectory(entity, Directory(targetPath));
      } else if (entity is File) {
        await entity.copy(targetPath);
      }
    }
  }
}
