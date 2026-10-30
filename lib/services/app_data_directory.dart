import 'dart:io';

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
}
