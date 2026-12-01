import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Makes the avatars of a notification ready for each platform's
/// notification API.
///
/// Rust fetches the pictures and keeps them as small PNG files
/// (`native/meteor-matrix/src/notify/avatar.rs`). A push comes with the path
/// of its room's picture; what sync tells of comes with the paths of the
/// pictures that are kept already, and the room's is asked for here
/// ([fetchPath]) while the notification is on its way, as it may take a
/// request. This reads such a file and hands it on as the platform takes it:
/// the PNG itself, its pixels, or a file of its own.
/// Keeps one avatar per room, which [forgetRoom] drops once the room leaves
/// the room list and [clear] drops for every room once the account signs out.
class NotificationAvatarLoader {
  NotificationAvatarLoader._();

  static final NotificationAvatarLoader instance = NotificationAvatarLoader._();

  static const int iconSize = 96;

  /// How many files of avatars no notification is being shown with are kept:
  /// Windows shows an avatar from its file for as long as the notification
  /// stays, so a file goes only once this many others were written after it.
  /// Darwin moves each file into its own store when it shows it.
  static const int maxTempFiles = 200;

  /// How long a notification waits for its room's picture, which it shows
  /// without after that.
  static const Duration _fetchTimeout = Duration(seconds: 4);

  /// Has Rust fetch the picture at an avatar's address and says where it
  /// keeps it. Only the app has one: a push handler shows what came with
  /// the push.
  Future<String?> Function(String avatarUrl)? fetchPath;

  final Map<String, _CachedAvatar> _prepared = {};

  /// The latest load started for each room, the only one whose result may
  /// still be cached: a forgotten room, or an older avatar finishing after a
  /// newer one, must not be written back.
  final Map<String, Object> _latestLoads = {};
  Directory? _tempDir;

  /// Whether the platform takes an avatar as pixels, which then are decoded
  /// along with it. Linux does, in the `image-data` hint.
  @visibleForTesting
  bool decodesPixels = Platform.isLinux;

  /// How many shows are under way with each file, which nothing removes
  /// until they are through.
  final Map<String, int> _heldFiles = {};

  /// When each file was written in this run, as a count rather than the
  /// clock, which may be set back. Files of earlier runs come before them.
  final Map<String, int> _writtenAt = {};
  int _writes = 0;

  @visibleForTesting
  int tempFileCapacity = maxTempFiles;

  /// Called before a file of an earlier run is looked at to place it among
  /// the others, where a test can have it disappear.
  @visibleForTesting
  Future<void> Function(File file)? beforeLookingAt;

  /// Bumped by [clear], so that a picture fetched for the session before it
  /// is none.
  int _clears = 0;

  void clear() {
    _clears++;
    _prepared.clear();
    _latestLoads.clear();
  }

  void forgetRoom(String roomId) {
    _prepared.remove(roomId);
    _latestLoads.remove(roomId);
  }

  @visibleForTesting
  int get cachedRoomCount => _prepared.length;

  /// Starts over in [directory], or in the temporary directory if null.
  @visibleForTesting
  set tempDirectory(Directory? directory) {
    _tempDir = directory;
    _heldFiles.clear();
    _writtenAt.clear();
    _writes = 0;
    tempFileCapacity = maxTempFiles;
    beforeLookingAt = null;
  }

  /// The room's avatar from the file at [path], which Rust named for
  /// [avatarUrl], or else from the file [fetchPath] gets for [avatarUrl];
  /// null if there is none or it can't be read.
  Future<PreparedNotificationAvatar?> prepare({
    required String roomId,
    required String? avatarUrl,
    String? path,
  }) async {
    final url = avatarUrl?.trim() ?? '';
    final named = path != null && path.isNotEmpty;
    if (!named && (url.isEmpty || fetchPath == null)) {
      return null;
    }

    final cached = _prepared[roomId];
    if (cached != null &&
        (named ? cached.path == path : cached.avatarUrl == url)) {
      return cached.avatar;
    }

    final load = Object();
    _latestLoads[roomId] = load;
    final file = named ? path : await _fetched(url);
    final avatar = file == null ? null : await _load(file);
    if (identical(_latestLoads[roomId], load)) {
      _latestLoads.remove(roomId);
      if (avatar != null) {
        _prepared[roomId] = _CachedAvatar(file!, url, avatar);
      }
    }
    return avatar;
  }

  /// A picture that takes too long, or that the account that asked for it
  /// is gone before it comes, is none.
  Future<String?> _fetched(String avatarUrl) async {
    final fetch = fetchPath;
    if (fetch == null) {
      return null;
    }
    final clears = _clears;
    try {
      final path = await fetch(avatarUrl).timeout(_fetchTimeout);
      return clears == _clears && path != null && path.isNotEmpty ? path : null;
    } on Exception {
      return null;
    }
  }

  /// The avatar of someone in [roomId] from the file at [path]. People are
  /// many, so theirs are not kept here as the rooms' are.
  Future<PreparedNotificationAvatar?> prepareLoaded({
    required String roomId,
    required String? avatarUrl,
    String? path,
  }) async => path == null || path.isEmpty ? null : _load(path);

  /// A PNG file of [avatar] for a notification to show, which stays until
  /// [releaseTempPng] says the show is through, null if it can't be written.
  /// Named after the avatar's URI: hashing rather than [String.hashCode],
  /// which collides, so a notification never shows another room's avatar,
  /// and the same file serves every room sharing the avatar.
  Future<String?> holdTempPng({
    required String avatarUrl,
    required PreparedNotificationAvatar avatar,
  }) async {
    final Directory directory;
    final File file;
    try {
      directory = await _notificationTempDir();
      file = File(
        '${directory.path}${Platform.pathSeparator}'
        '${tempFileName(avatarUrl)}',
      );
    } catch (_) {
      return null;
    }
    _heldFiles.update(file.path, (holds) => holds + 1, ifAbsent: () => 1);
    try {
      await file.writeAsBytes(avatar.pngBytes, flush: true);
    } on FileSystemException {
      releaseTempPng(file.path);
      return null;
    }
    _writtenAt[file.path] = ++_writes;
    await _makeRoom(directory);
    return file.path;
  }

  void releaseTempPng(String path) {
    final holds = _heldFiles[path];
    if (holds == null) {
      return;
    }
    if (holds > 1) {
      _heldFiles[path] = holds - 1;
    } else {
      _heldFiles.remove(path);
    }
  }

  /// Leaves, besides the files shows hold, the [tempFileCapacity] written
  /// last. A file that can't be looked at or removed, gone or in use, is
  /// left to whoever has it, without failing the write that came before.
  Future<void> _makeRoom(Directory directory) async {
    final List<File> files;
    try {
      files = await directory
          .list()
          .where((e) => e is File)
          .cast<File>()
          .toList();
    } on FileSystemException {
      return;
    }
    final unheld = files.where((f) => !_heldFiles.containsKey(f.path)).toList();
    if (unheld.length <= tempFileCapacity) {
      return;
    }
    final placed = <(int, DateTime, String)>[];
    for (final file in unheld) {
      final written = _writtenAt[file.path];
      if (written != null) {
        placed.add((written, DateTime(0), file.path));
        continue;
      }
      try {
        await beforeLookingAt?.call(file);
        placed.add((0, await file.lastModified(), file.path));
      } on FileSystemException {
        continue;
      }
    }
    placed.sort((a, b) {
      final byRun = a.$1.compareTo(b.$1);
      if (byRun != 0) return byRun;
      final byTime = a.$2.compareTo(b.$2);
      return byTime != 0 ? byTime : a.$3.compareTo(b.$3);
    });
    final excess = placed.length - tempFileCapacity;
    for (final (_, _, path) in placed.take(excess < 0 ? 0 : excess)) {
      // A show may have taken the file while this looked at the others.
      if (_heldFiles.containsKey(path)) continue;
      try {
        await File(path).delete();
        _writtenAt.remove(path);
      } on FileSystemException {
        continue;
      }
    }
  }

  @visibleForTesting
  static String tempFileName(String avatarUrl) =>
      'avatar_${sha256.convert(utf8.encode(avatarUrl.trim()))}.png';

  Future<PreparedNotificationAvatar?> _load(String path) async {
    final Uint8List png;
    try {
      png = await File(path).readAsBytes();
    } on FileSystemException {
      return null;
    }
    if (png.isEmpty) {
      return null;
    }
    if (!decodesPixels) {
      return PreparedNotificationAvatar(
        width: 0,
        height: 0,
        rgbaBytes: Uint8List(0),
        pngBytes: png,
      );
    }
    return _withPixels(png);
  }

  /// The engine decodes off the UI thread, so this stalls nothing.
  static Future<PreparedNotificationAvatar?> _withPixels(Uint8List png) async {
    ui.Codec? codec;
    ui.Image? image;
    try {
      codec = await ui.instantiateImageCodec(
        png,
        targetWidth: iconSize,
        targetHeight: iconSize,
      );
      image = (await codec.getNextFrame()).image;
      final pixels = await image.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      );
      if (pixels == null) {
        return null;
      }
      return PreparedNotificationAvatar(
        width: image.width,
        height: image.height,
        rgbaBytes: pixels.buffer.asUint8List(
          pixels.offsetInBytes,
          pixels.lengthInBytes,
        ),
        pngBytes: png,
      );
    } on Exception {
      // No picture the engine reads: the notification goes without it.
      return null;
    } finally {
      image?.dispose();
      codec?.dispose();
    }
  }

  Future<Directory> _notificationTempDir() async {
    final existing = _tempDir;
    if (existing != null) {
      return existing;
    }

    final supportDir = await getTemporaryDirectory();
    final directory = Directory(
      '${supportDir.path}${Platform.pathSeparator}meteor_notification_avatars',
    );
    await directory.create(recursive: true);
    _tempDir = directory;
    return directory;
  }
}

class _CachedAvatar {
  const _CachedAvatar(this.path, this.avatarUrl, this.avatar);

  final String path;
  final String avatarUrl;
  final PreparedNotificationAvatar avatar;
}

/// An avatar as the platforms' notification APIs take it: [pngBytes], and
/// its pixels where [NotificationAvatarLoader.decodesPixels].
class PreparedNotificationAvatar {
  const PreparedNotificationAvatar({
    required this.width,
    required this.height,
    required this.rgbaBytes,
    required this.pngBytes,
  });

  final int width;
  final int height;
  final Uint8List rgbaBytes;
  final Uint8List pngBytes;
}
