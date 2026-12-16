import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

/// Makes the avatars of a notification ready for each platform's
/// notification API.
///
/// Rust fetches the pictures and keeps them as small PNG files
/// (`native/meteor-matrix/src/notify/avatar.rs`). A push comes with the path
/// of its room's picture; what sync tells of comes with the paths of the
/// pictures that are kept already, and the room's is asked for here
/// ([fetchPath]) while the notification is on its way, as it may take a
/// request. This reads such a file and hands it on as the platform takes it:
/// the PNG itself or its pixels.
/// Keeps one avatar per room, which [forgetRoom] drops once the room leaves
/// the room list and [clear] drops for every room once the account signs out.
class NotificationAvatarLoader {
  NotificationAvatarLoader._();

  static final NotificationAvatarLoader instance = NotificationAvatarLoader._();

  static const int iconSize = 96;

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

  /// Whether the platform takes an avatar as pixels, which then are decoded
  /// along with it. Linux does, in the `image-data` hint.
  @visibleForTesting
  bool decodesPixels = Platform.isLinux;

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
