import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart' as file_selector;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:meteor/models/transfer.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/transfers.dart';
import 'package:path_provider/path_provider.dart';

/// Where saving a message's file stands, beyond what its [Transfer] says.
enum FileDownloadStage {
  idle,
  choosingLocation,

  /// The user closed the save dialog, or the system's export sheet, without
  /// saving.
  notSaved,
  locationFailed,

  /// Rust refused to start, e.g. because the session just ended.
  startFailed,
  transferring,

  /// Mobile only: handing the downloaded file to the system to save.
  exporting,
  exportFailed,
  exported,
}

typedef DownloadLocationPicker = Future<String?> Function({
  required String fileName,
  required String confirmButtonText,
});

typedef DownloadStarter = Future<String> Function({
  required String roomId,
  required String fileSource,
  required String destinationPath,
  required String fileName,
  int? declaredSize,
});

typedef DownloadExporter = Future<bool> Function({
  required String sourcePath,
  required String fileName,
  required String mimeType,
});

/// Saves message attachments for the whole app, one [FileDownload] per file,
/// so a download started in a room keeps its state when the room is left and
/// shows it again when the room, or its media grid, is opened later. A file
/// nobody shows and that is not being saved is let go of; its transfer, if
/// any, is still in the [TransferStore] to pick up again.
///
/// Desktop asks where to save through `file_selector`, which goes through the
/// XDG portal on Linux, and Rust writes straight to the granted file. Mobile
/// has no such dialog: Rust downloads to a temporary file that is then handed
/// to the platform exporter, and removed afterwards.
class FileDownloads {
  FileDownloads({
    TransferStore? store,
    DownloadLocationPicker? pickLocation,
    DownloadStarter? startDownload,
    DownloadExporter? export,
    Future<Directory> Function()? temporaryDirectory,
    bool? exportsDownloads,
  }) : _store = store ?? TransferStore.instance,
       _pickLocation = pickLocation ?? _pickSaveLocation,
       _startDownload = startDownload ?? Hub.startFileDownload,
       _export = export ?? _exportDownloadedFile,
       _temporaryDirectory = temporaryDirectory ?? getTemporaryDirectory,
       exportsDownloads =
           exportsDownloads ??
           switch (defaultTargetPlatform) {
             TargetPlatform.android || TargetPlatform.iOS => true,
             _ => false,
           };

  static FileDownloads instance = FileDownloads();

  final TransferStore _store;
  final DownloadLocationPicker _pickLocation;
  final DownloadStarter _startDownload;
  final DownloadExporter _export;
  final Future<Directory> Function() _temporaryDirectory;

  /// Whether files are downloaded to a temporary file and exported, rather
  /// than saved where the user chose.
  final bool exportsDownloads;

  final Map<String, FileDownload> _downloads = {};
  int _nextRequest = 1;
  bool _releaseScheduled = false;

  TransferStore get store => _store;

  @visibleForTesting
  int get count => _downloads.length;

  FileDownload of({
    required String roomId,
    required String source,
    required String? fileName,
    required String? mimeType,
    int? declaredSize,
  }) {
    final key = _keyOf(roomId, source);
    final existing = _downloads[key];
    if (existing != null) {
      return existing;
    }
    final download = FileDownload._(
      this,
      roomId: roomId,
      source: source,
      fileName: safeFileName(fileName),
      mimeType: mimeType ?? 'application/octet-stream',
      declaredSize: declaredSize,
    );
    _downloads[key] = download;
    _scheduleRelease();
    return download;
  }

  /// Forgets the downloads of the account that signed out.
  void clear() {
    for (final download in _downloads.values) {
      download._detach();
    }
    _downloads.clear();
  }

  static String _keyOf(String roomId, String source) => '$roomId\n$source';

  /// A download looked up while building is listened to by the end of the
  /// frame, or was not needed after all.
  void _scheduleRelease() {
    if (_releaseScheduled) {
      return;
    }
    _releaseScheduled = true;
    scheduleMicrotask(() {
      _releaseScheduled = false;
      for (final download in [..._downloads.values]) {
        _releaseIfUnused(download);
      }
    });
  }

  void _releaseIfUnused(FileDownload download) {
    if (!download._isUnused) {
      return;
    }
    final key = _keyOf(download.roomId, download.source);
    if (identical(_downloads[key], download)) {
      _downloads.remove(key);
    }
    download._release();
  }

  /// Takes a released download back, unless another one replaced it or its
  /// account signed out; returns the one to use.
  FileDownload? _revive(FileDownload download) {
    if (download._isStale) {
      return null;
    }
    final key = _keyOf(download.roomId, download.source);
    final live = _downloads[key];
    if (live != null) {
      return live;
    }
    _downloads[key] = download;
    download._attach();
    return download;
  }

  Future<String> _temporaryDestination(String fileName) async {
    final temporary = await _temporaryDirectory();
    final request = Directory(
      [
        temporary.path,
        'meteor-downloads',
        '${_nextRequest++}',
      ].join(Platform.pathSeparator),
    );
    await request.create(recursive: true);
    return '${request.path}${Platform.pathSeparator}$fileName';
  }

  static Future<String?> _pickSaveLocation({
    required String fileName,
    required String confirmButtonText,
  }) async {
    final location = await file_selector.getSaveLocation(
      suggestedName: fileName,
      confirmButtonText: confirmButtonText,
      canCreateDirectories: true,
    );
    return location?.path;
  }
}

/// Saving one message's file. Listen to it for stage and progress changes.
class FileDownload extends ChangeNotifier {
  FileDownload._(
    this._owner, {
    required this.roomId,
    required this.source,
    required this.fileName,
    required this.mimeType,
    required this.declaredSize,
  }) : _watcher = _owner._store.watchDownload(roomId, source) {
    _attach();
  }

  final FileDownloads _owner;
  final String roomId;
  final String source;
  final String fileName;
  final String mimeType;
  final int? declaredSize;
  final ValueListenable<Transfer?> _watcher;

  final AccountSession _session = AccountSession.current;

  FileDownloadStage _stage = FileDownloadStage.idle;
  String? _transferId;
  String? _temporaryPath;
  String _confirmButtonText = '';
  bool _hasSeenTransfer = false;
  bool _attached = false;
  bool _detached = false;

  /// Of an account that signed out, so it must not start anything.
  bool get _isStale => _detached || !_session.isCurrent;

  /// Counted rather than read from [hasListeners], which stays up while a
  /// listener that removed itself during a notification is notified.
  int _listeners = 0;

  bool get _isUnused => _listeners == 0 && !isBusy;

  FileDownloadStage get stage => _stage;

  /// The transfer this download is waiting on, while it is.
  Transfer? get transfer {
    final transfer = _watcher.value;
    return _stage == FileDownloadStage.transferring &&
            transfer != null &&
            transfer.id == _transferId
        ? transfer
        : null;
  }

  bool get isSaved => switch (_stage) {
    FileDownloadStage.exported => true,
    FileDownloadStage.transferring =>
      transfer?.phase == TransferPhase.completed,
    _ => false,
  };

  bool get isBusy => switch (_stage) {
    FileDownloadStage.choosingLocation || FileDownloadStage.exporting => true,
    FileDownloadStage.transferring =>
      !_hasSeenTransfer || (transfer?.isActive ?? false),
    _ => false,
  };

  /// Asks where to save and starts downloading; does nothing while busy.
  Future<void> start({required String confirmButtonText}) async {
    if (isBusy || _isStale) {
      return;
    }
    _confirmButtonText = confirmButtonText;
    _setStage(FileDownloadStage.choosingLocation);
    await _discardTemporaryFile();
    final String destination;
    try {
      final chosen = _owner.exportsDownloads
          ? await _owner._temporaryDestination(fileName)
          : await _owner._pickLocation(
              fileName: fileName,
              confirmButtonText: confirmButtonText,
            );
      if (chosen == null) {
        _setStage(FileDownloadStage.notSaved);
        return;
      }
      destination = chosen;
    } on Exception {
      _setStage(FileDownloadStage.locationFailed);
      return;
    }
    if (_owner.exportsDownloads) {
      _temporaryPath = destination;
    }
    // The dialog can outlast the session; another account must not download
    // this one's file.
    if (_isStale) {
      await _discardTemporaryFile();
      return;
    }
    try {
      final id = await _owner._startDownload(
        roomId: roomId,
        fileSource: source,
        destinationPath: destination,
        fileName: fileName,
        declaredSize: declaredSize,
      );
      _transferId = id;
      _hasSeenTransfer = false;
      _setStage(FileDownloadStage.transferring);
      _handleTransferChanged();
    } on HubException {
      await _discardTemporaryFile();
      _setStage(FileDownloadStage.startFailed);
    }
  }

  Future<void> cancel() async {
    final transfer = this.transfer;
    if (transfer == null || !transfer.canCancel) {
      return;
    }
    try {
      await _owner._store.cancel(transfer.id);
    } on HubException {
      // It already ended; its final state arrives as an event.
    }
  }

  /// Downloads again to the same location.
  Future<void> retry() async {
    final transfer = this.transfer;
    if (transfer == null || !transfer.canRetry) {
      return;
    }
    try {
      await _owner._store.retry(transfer.id);
    } on HubException {
      _setStage(FileDownloadStage.startFailed);
    }
  }

  void _handleTransferChanged() {
    if (_detached || _stage != FileDownloadStage.transferring) {
      return;
    }
    try {
      _followTransfer();
    } finally {
      _owner._releaseIfUnused(this);
    }
  }

  void _followTransfer() {
    final current = _watcher.value;
    if (current == null || current.id != _transferId) {
      // Its first event may still be on its way, behind the command's reply.
      if (_hasSeenTransfer) {
        unawaited(_discardTemporaryFile());
        _setStage(FileDownloadStage.idle);
      }
      return;
    }
    _hasSeenTransfer = true;
    if (current.phase == TransferPhase.completed && _temporaryPath != null) {
      unawaited(_exportTemporaryFile());
      return;
    }
    notifyListeners();
  }

  Future<void> _exportTemporaryFile() async {
    final path = _temporaryPath;
    final id = _transferId;
    if (path == null || id == null) {
      return;
    }
    final store = _owner._store;
    _setStage(FileDownloadStage.exporting);
    store.exportStarted(id);
    FileDownloadStage outcome;
    try {
      final saved = await _owner._export(
        sourcePath: path,
        fileName: fileName,
        mimeType: mimeType,
      );
      outcome = saved ? FileDownloadStage.exported : FileDownloadStage.notSaved;
    } on Exception {
      outcome = FileDownloadStage.exportFailed;
    }
    await _discardTemporaryFile();
    if (_isStale) {
      return;
    }
    switch (outcome) {
      case FileDownloadStage.exported:
        store.exportSucceeded(id);
      case FileDownloadStage.notSaved:
        unawaited(store.exportCancelled(id));
      default:
        store.exportFailed(id, () => _saveAgain(id));
    }
    _setStage(outcome);
  }

  /// The temporary file is gone after a failed export, so saving again
  /// downloads the file anew, in place of the failed transfer.
  Future<void> _saveAgain(String failedId) async {
    final download = _owner._revive(this);
    if (download == null) {
      return;
    }
    await _owner._store.exportCancelled(failedId);
    await download.start(confirmButtonText: _confirmButtonText);
  }

  Future<void> _discardTemporaryFile() async {
    final path = _temporaryPath;
    _temporaryPath = null;
    if (path == null) {
      return;
    }
    try {
      final file = File(path);
      if (await file.exists()) {
        await file.delete();
      }
      await file.parent.delete();
    } on FileSystemException {
      // The temporary directory is cleared by the system eventually.
    }
  }

  void _setStage(FileDownloadStage stage) {
    if (_detached) {
      return;
    }
    _stage = stage;
    notifyListeners();
    _owner._releaseIfUnused(this);
  }

  @override
  void addListener(VoidCallback listener) {
    if (!_attached) {
      _owner._revive(this);
    }
    _listeners++;
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (_listeners > 0) {
      _listeners--;
    }
    _owner._releaseIfUnused(this);
  }

  /// Follows the transfer of this file, picking up one that ran meanwhile.
  void _attach() {
    if (_attached || _detached) {
      return;
    }
    _attached = true;
    _watcher.addListener(_handleTransferChanged);
    final running = _watcher.value;
    if (running == null) {
      if (_stage == FileDownloadStage.transferring && _hasSeenTransfer) {
        _stage = FileDownloadStage.idle;
      }
      return;
    }
    if (_stage == FileDownloadStage.transferring || !isBusy) {
      _stage = FileDownloadStage.transferring;
      _transferId = running.id;
      _hasSeenTransfer = true;
    }
  }

  void _release() {
    if (!_attached) {
      return;
    }
    _attached = false;
    _watcher.removeListener(_handleTransferChanged);
  }

  void _detach() {
    _detached = true;
    _release();
    unawaited(_discardTemporaryFile());
  }
}

String safeFileName(String? value) {
  final candidate = (value ?? '').trim().replaceAll(
    RegExp(r'[\\/:*?"<>|\x00-\x1f]'),
    '_',
  );
  if (candidate.isEmpty || candidate == '.' || candidate == '..') {
    return 'attachment';
  }
  return candidate.length <= 180
      ? candidate
      : candidate.substring(candidate.length - 180);
}

const MethodChannel _fileExporterChannel = MethodChannel(
  'meteor/file_exporter',
);
Future<void> _fileExportQueue = Future<void>.value();

/// Exports run one at a time because the platform shows one sheet at once.
Future<bool> _exportDownloadedFile({
  required String sourcePath,
  required String fileName,
  required String mimeType,
}) {
  final completer = Completer<bool>();
  _fileExportQueue = _fileExportQueue.catchError((_) {}).then((_) async {
    try {
      final saved =
          await _fileExporterChannel.invokeMethod<bool>('exportFile', {
            'sourcePath': sourcePath,
            'fileName': fileName,
            'mimeType': mimeType,
          }) ??
          false;
      completer.complete(saved);
    } catch (error, stackTrace) {
      completer.completeError(error, stackTrace);
    }
  });
  return completer.future;
}
