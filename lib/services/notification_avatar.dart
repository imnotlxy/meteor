import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:path_provider/path_provider.dart';

/// Loads and caches room avatar bytes for system notifications.
///
/// Reuses the existing Rust media pipeline via [Hub.roomAvatar], then
/// normalizes the image into formats each platform notification API accepts.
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
  static const Duration _requestTimeout = Duration(seconds: 4);

  final Map<String, _CachedAvatar> _prepared = {};
  final Map<String, Future<PreparedNotificationAvatar?>> _inflight = {};

  /// The latest load started for each room, the only one whose result may
  /// still be cached: a forgotten room, or an older avatar URL finishing
  /// after a newer one, must not be written back.
  final Map<String, Object> _latestLoads = {};
  Directory? _tempDir;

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

  void clear() {
    _prepared.clear();
    _inflight.clear();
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

  Future<PreparedNotificationAvatar?> prepare({
    required String roomId,
    required String? avatarUrl,
  }) async {
    final normalizedUrl = avatarUrl?.trim();
    if (normalizedUrl == null || normalizedUrl.isEmpty) {
      return null;
    }

    final cached = _prepared[roomId];
    if (cached != null && cached.avatarUrl == normalizedUrl) {
      return cached.avatar;
    }

    final requestKey = '$roomId|$normalizedUrl';
    final inflight = _inflight[requestKey];
    if (inflight != null) {
      return inflight;
    }
    final session = AccountSession.current;
    final load = Object();
    _latestLoads[roomId] = load;
    final request = _load(roomId: roomId, avatarUrl: normalizedUrl);
    _inflight[requestKey] = request;
    try {
      final avatar = await request;
      // A room's avatar loaded for the account that signed out stays out
      // of the next account's cache.
      if (!session.isCurrent) {
        return null;
      }
      if (identical(_latestLoads[roomId], load)) {
        _latestLoads.remove(roomId);
        if (avatar != null) {
          _prepared[roomId] = _CachedAvatar(normalizedUrl, avatar);
        }
      }
      return avatar;
    } finally {
      if (identical(_inflight[requestKey], request)) {
        _inflight.remove(requestKey);
      }
    }
  }

  /// The avatar as the app already shows it in [roomId], or null if it has
  /// not been loaded: unlike [prepare] this never downloads anything, so it
  /// suits people's avatars, which are many and rarely worth a request of
  /// their own.
  Future<PreparedNotificationAvatar?> prepareLoaded({
    required String roomId,
    required String? avatarUrl,
  }) async {
    if (avatarUrl == null) {
      return null;
    }
    final bytes = MediaByteCache.instance.bestAvailableBytesFor(
      avatarCacheKey(roomId, avatarUrl),
    );
    return bytes == null ? null : _prepareAvatar(bytes);
  }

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

  Future<PreparedNotificationAvatar?> _load({
    required String roomId,
    required String avatarUrl,
  }) async {
    Uint8List? bytes;
    try {
      bytes = await Hub.roomAvatar(
        roomId: roomId,
        avatarUrl: avatarUrl,
        width: iconSize,
        height: iconSize,
      ).timeout(_requestTimeout, onTimeout: () => null);
    } on HubException {
      return null;
    }
    if (bytes == null || bytes.isEmpty) {
      return null;
    }
    return _prepareAvatar(bytes);
  }

  Future<PreparedNotificationAvatar?> _prepareAvatar(Uint8List encoded) {
    // `package:image` is pure Dart, and without a server thumbnail the bytes
    // are the full-size original, so decoding can take hundreds of
    // milliseconds that must not stall the UI isolate.
    return Isolate.run(() => _decodeAvatar(encoded));
  }

  static PreparedNotificationAvatar? _decodeAvatar(Uint8List encoded) {
    final decoded = img.decodeImage(encoded);
    if (decoded == null) {
      return null;
    }

    final resized = img.copyResize(
      decoded,
      width: iconSize,
      height: iconSize,
      interpolation: img.Interpolation.average,
    );
    final rgbaImage = resized.numChannels == 4
        ? resized
        : resized.convert(numChannels: 4);
    final rgbaBytes = Uint8List.fromList(
      rgbaImage.getBytes(order: img.ChannelOrder.rgba),
    );
    final pngBytes = Uint8List.fromList(img.encodePng(rgbaImage));

    return PreparedNotificationAvatar(
      width: rgbaImage.width,
      height: rgbaImage.height,
      rgbaBytes: rgbaBytes,
      pngBytes: pngBytes,
    );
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
  const _CachedAvatar(this.avatarUrl, this.avatar);

  final String avatarUrl;
  final PreparedNotificationAvatar avatar;
}

/// Platform-ready avatar pixels for a notification.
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
