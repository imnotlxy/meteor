import 'dart:async';

import 'package:flutter/services.dart';
import 'package:meteor_plugin_support/meteor_plugin_support.dart';

/// Why a file could not be handed to the system to save.
enum FileExportError {
  /// The request lacked a path, name or MIME type.
  invalidFile,

  /// No file at the source path.
  missingFile,

  /// Another save dialog is still open.
  exportInProgress,

  /// The dialog could not be opened, or the file could not be written.
  failed,
}

typedef FileExportException = PlatformCallException<FileExportError>;

/// Saves a file where the user picks through the system's save dialog: the
/// document creator on Android and the document picker on iOS. Other
/// platforms have no implementation.
class FileExporter {
  FileExporter._();

  static const MethodChannel _channel = MethodChannel(
    'cc.lxy.meteor/file_exporter',
  );

  static Future<void> _queue = Future<void>.value();

  /// Copies [sourcePath] to where the user chooses, suggesting [fileName].
  /// Returns false when the user closed the dialog without saving.
  ///
  /// Exports run one at a time because the platform shows one dialog at
  /// once.
  static Future<bool> exportFile({
    required String sourcePath,
    required String fileName,
    required String mimeType,
  }) {
    final completer = Completer<bool>();
    _queue = _queue.catchError((_) {}).then((_) async {
      try {
        completer.complete(
          await _export(
            sourcePath: sourcePath,
            fileName: fileName,
            mimeType: mimeType,
          ),
        );
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  static Future<bool> _export({
    required String sourcePath,
    required String fileName,
    required String mimeType,
  }) async {
    final exported = await withPlatformErrors(
      () => _channel.invokeMethod<bool>('exportFile', {
        'sourcePath': sourcePath,
        'fileName': fileName,
        'mimeType': mimeType,
      }),
      _errorOf,
    );
    return exported ?? false;
  }

  static FileExportError _errorOf(String code) => switch (code) {
    'invalid_file' => FileExportError.invalidFile,
    'missing_file' => FileExportError.missingFile,
    'export_in_progress' => FileExportError.exportInProgress,
    _ => FileExportError.failed,
  };
}
