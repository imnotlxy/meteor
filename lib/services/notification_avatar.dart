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
  static const Duration _requestTimeout = Duration(seconds: 4);

  final Map<String, _CachedAvatar> _prepared = {};
  final Map<String, Future<PreparedNotificationAvatar?>> _inflight = {};

  /// The latest load started for each room, the only one whose result may
  /// still be cached: a forgotten room, or an older avatar URL finishing
  /// after a newer one, must not be written back.
  final Map<String, Object> _latestLoads = {};
  Directory? _tempDir;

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

  /// Named after the avatar's URI: hashing rather than [String.hashCode],
  /// which collides, so a notification never shows another room's avatar,
  /// and the same file serves every room sharing the avatar.
  Future<String?> writeTempPng({
    required String avatarUrl,
    required PreparedNotificationAvatar avatar,
  }) async {
    try {
      final directory = await _notificationTempDir();
      final file = File(
        '${directory.path}${Platform.pathSeparator}'
        '${tempFileName(avatarUrl)}',
      );
      await file.writeAsBytes(avatar.pngBytes, flush: true);
      return file.path;
    } catch (_) {
      return null;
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
