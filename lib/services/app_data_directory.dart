import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// Resolves the directory holding the Matrix session, stores and settings,
/// which lives in Application Support. Android leaves the app's data out of
/// the system's backups by its manifest; see docs/backups.md.
abstract final class AppDataDirectory {
  static const _directoryName = 'meteor';

  static Future<String> resolve() async {
    final baseDirectory = (await getApplicationSupportDirectory()).path;
    return '$baseDirectory${Platform.pathSeparator}$_directoryName';
  }
}
