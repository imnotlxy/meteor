/// Turns files handed over by a drop or the clipboard into attachments.
///
/// On Linux the files arrive as an XDG FileTransfer portal key, which the
/// runner resolves into document portal paths (`/run/user/<uid>/doc/…`), and
/// usually also as a `text/uri-list` of the source's own paths. Inside a
/// Flatpak sandbox only the portal paths are guaranteed to be readable, so
/// they win, and every path is checked before it reaches the preview.
library;

import 'dart:io';

import 'package:meta/meta.dart';
import 'package:meteor/services/attachments/pending_attachment.dart';

/// Why the FileTransfer portal handed over no files.
enum PortalFailure {
  /// No document portal on the session bus.
  unavailable,

  /// The portal refused the key: it expired, was already used, or the
  /// source cancelled the transfer.
  failed,
}

/// The file representations a drop or the clipboard offered.
@immutable
class TransferredFiles {
  /// Document portal paths, when a portal key was offered and resolved.
  final List<String> portalPaths;

  /// Set when a portal key was offered but could not be resolved.
  final PortalFailure? portalFailure;

  /// The `text/uri-list` the source offered alongside, if any.
  final String? uriList;

  const TransferredFiles({
    this.portalPaths = const [],
    this.portalFailure,
    this.uriList,
  });

  static PortalFailure? _portalFailure(Object? value) => switch (value) {
    'unavailable' => PortalFailure.unavailable,
    'failed' => PortalFailure.failed,
    _ => null,
  };

  /// Reads the map the runner sends for a drop or a clipboard read.
  factory TransferredFiles.fromChannel(Map<Object?, Object?> map) {
    final portalPaths = map['portalPaths'];
    final uriList = map['uriList'];
    return TransferredFiles(
      portalPaths: portalPaths is List
          ? portalPaths.whereType<String>().where((p) => p.isNotEmpty).toList()
          : const [],
      portalFailure: _portalFailure(map['portalError']),
      uriList: uriList is String ? uriList : null,
    );
  }
}

/// The local paths in a `text/uri-list` (RFC 2483), and how many entries
/// were not local files, e.g. web links or `smb://` shares.
@immutable
class FileUriList {
  final List<String> paths;
  final int otherUris;

  const FileUriList(this.paths, this.otherUris);
}

FileUriList parseFileUriList(String text) {
  final paths = <String>[];
  var otherUris = 0;
  for (final rawLine in text.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) {
      continue;
    }
    final path = _localFilePath(line);
    if (path == null) {
      otherUris++;
    } else if (!paths.contains(path)) {
      paths.add(path);
    }
  }
  return FileUriList(paths, otherUris);
}

String? _localFilePath(String uriText) {
  final Uri uri;
  try {
    uri = Uri.parse(uriText);
  } on FormatException {
    return null;
  }
  if (uri.scheme != 'file') {
    return null;
  }
  // Some file managers name the local host; any other host is remote.
  final host = uri.host.toLowerCase();
  if (host.isNotEmpty && host != 'localhost') {
    return null;
  }
  try {
    final path = Uri(scheme: 'file', path: uri.path).toFilePath();
    return path.isEmpty ? null : path;
  } on UnsupportedError {
    return null;
  } on ArgumentError {
    return null;
  }
}

/// What to inspect for a transfer: portal paths when the portal delivered,
/// the source's own paths otherwise. [failure] is set when neither yielded a
/// path but the source clearly offered files.
@immutable
class TransferPaths {
  final List<String> paths;
  final bool viaPortal;
  final AttachmentProblem? failure;

  const TransferPaths(this.paths, {this.viaPortal = false, this.failure});

  bool get isEmpty => paths.isEmpty && failure == null;
}

TransferPaths resolveTransferPaths(TransferredFiles files) {
  if (files.portalPaths.isNotEmpty) {
    return TransferPaths(files.portalPaths, viaPortal: true);
  }
  final uriPaths = switch (files.uriList) {
    final uriList? => parseFileUriList(uriList).paths,
    null => const <String>[],
  };
  if (uriPaths.isNotEmpty) {
    return TransferPaths(uriPaths);
  }
  if (files.portalFailure != null) {
    return const TransferPaths([], failure: AttachmentProblem.portalFailed);
  }
  return const TransferPaths([]);
}

/// Facts about the process that decide how an unreadable path is explained.
@immutable
class AttachmentEnvironment {
  final bool isFlatpak;

  /// `$XDG_RUNTIME_DIR`, under which the document portal is mounted.
  final String? runtimeDirectory;

  const AttachmentEnvironment({required this.isFlatpak, this.runtimeDirectory});

  static final AttachmentEnvironment current = AttachmentEnvironment(
    isFlatpak: Platform.environment.containsKey('FLATPAK_ID'),
    runtimeDirectory: Platform.environment['XDG_RUNTIME_DIR'],
  );

  static final _defaultDocumentPortal = RegExp(r'^/run/user/\d+/doc/');

  bool isDocumentPortalPath(String path) {
    final runtimeDirectory = this.runtimeDirectory;
    if (runtimeDirectory != null &&
        runtimeDirectory.isNotEmpty &&
        path.startsWith('$runtimeDirectory/doc/')) {
      return true;
    }
    return _defaultDocumentPortal.hasMatch(path);
  }
}

/// Checks that [path] is a readable, non-empty file and describes it as an
/// attachment, or explains why it cannot be sent.
Future<PendingAttachment> inspectAttachmentPath(
  String path, {
  String? mimeType,
  bool portalFailed = false,
  AttachmentEnvironment? environment,
}) async {
  final env = environment ?? AttachmentEnvironment.current;
  final name = attachmentFileName(path);
  PendingAttachment unusable(AttachmentProblem problem) =>
      PendingAttachment.unusable(name, problem);

  if (await FileSystemEntity.isDirectory(path)) {
    return unusable(AttachmentProblem.folder);
  }
  final int size;
  try {
    final file = await File(path).open();
    try {
      size = await file.length();
    } finally {
      await file.close();
    }
  } on PathNotFoundException {
    return unusable(_missingProblem(path, env, portalFailed: portalFailed));
  } on PathAccessException {
    // The document portal refuses access once the grant is gone, and a
    // sandbox can be refused host paths it was never given.
    return unusable(
      env.isFlatpak || env.isDocumentPortalPath(path)
          ? _missingProblem(path, env, portalFailed: portalFailed)
          : AttachmentProblem.permissionDenied,
    );
  } on FileSystemException {
    return unusable(AttachmentProblem.unreadable);
  }
  if (size == 0) {
    return unusable(AttachmentProblem.empty);
  }
  return PendingAttachment(
    name: name,
    mimeType: attachmentMimeType(name, provided: mimeType),
    data: AttachmentFile(path: path, size: size),
  );
}

AttachmentProblem _missingProblem(
  String path,
  AttachmentEnvironment env, {
  required bool portalFailed,
}) {
  if (env.isDocumentPortalPath(path)) {
    return AttachmentProblem.staleReference;
  }
  if (env.isFlatpak) {
    return portalFailed
        ? AttachmentProblem.portalFailed
        : AttachmentProblem.notShared;
  }
  return AttachmentProblem.missing;
}

/// Inspects every file of a transfer, keeping unusable ones so the preview
/// can explain them.
Future<List<PendingAttachment>> inspectTransferredFiles(
  TransferredFiles files, {
  AttachmentEnvironment? environment,
}) async {
  final resolved = resolveTransferPaths(files);
  if (resolved.failure case final failure?) {
    return [PendingAttachment.unusable('', failure)];
  }
  return [
    for (final path in resolved.paths)
      await inspectAttachmentPath(
        path,
        portalFailed: files.portalFailure != null,
        environment: environment,
      ),
  ];
}
