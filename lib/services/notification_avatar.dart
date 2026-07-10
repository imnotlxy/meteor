import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:meteor/src/bindings/bindings.dart';
import 'package:path_provider/path_provider.dart';
import 'package:rinf/rinf.dart';

/// Loads and caches room avatar bytes for system notifications.
///
/// Reuses the existing Rust media pipeline via [RequestRoomAvatar], then
/// normalizes the image into formats each platform notification API accepts.
class NotificationAvatarLoader {
  NotificationAvatarLoader._();

  static final NotificationAvatarLoader instance = NotificationAvatarLoader._();

  static const int iconSize = 96;
  static const Duration _requestTimeout = Duration(seconds: 4);

  final Map<String, Uint8List> _encodedCache = {};
  final Map<String, PreparedNotificationAvatar> _preparedCache = {};
  final Map<String, Future<Uint8List?>> _inflight = {};
  final Map<String, Completer<Uint8List?>> _waiters = {};
  StreamSubscription<RustSignalPack<RoomAvatarResponse>>? _subscription;
  Directory? _tempDir;

  void ensureListening() {
    _subscription ??= RoomAvatarResponse.rustSignalStream.listen(
      _handleRoomAvatarResponse,
    );
  }

  void clear() {
    _encodedCache.clear();
    _preparedCache.clear();
    _inflight.clear();
    for (final waiter in _waiters.values) {
      if (!waiter.isCompleted) {
        waiter.complete(null);
      }
    }
    _waiters.clear();
  }

  Future<PreparedNotificationAvatar?> prepare({
    required String roomId,
    required String? avatarUrl,
  }) async {
    ensureListening();

    final normalizedUrl = avatarUrl?.trim();
    if (normalizedUrl == null || normalizedUrl.isEmpty) {
      return null;
    }

    final cacheKey = _cacheKey(roomId, normalizedUrl);
    final cached = _preparedCache[cacheKey];
    if (cached != null) {
      return cached;
    }

    final encoded = await _loadEncodedBytes(
      roomId: roomId,
      avatarUrl: normalizedUrl,
      cacheKey: cacheKey,
    );
    if (encoded == null) {
      return null;
    }

    final prepared = await _prepareAvatar(encoded);
    if (prepared == null) {
      return null;
    }

    _preparedCache[cacheKey] = prepared;
    return prepared;
  }

  Future<String?> writeTempPng({
    required String roomId,
    required PreparedNotificationAvatar avatar,
  }) async {
    try {
      final directory = await _notificationTempDir();
      final file = File(
        '${directory.path}${Platform.pathSeparator}'
        'room_${roomId.hashCode & 0x7fffffff}.png',
      );
      await file.writeAsBytes(avatar.pngBytes, flush: true);
      return file.path;
    } catch (_) {
      return null;
    }
  }

  Future<Uint8List?> _loadEncodedBytes({
    required String roomId,
    required String avatarUrl,
    required String cacheKey,
  }) async {
    final cached = _encodedCache[cacheKey];
    if (cached != null) {
      return cached;
    }

    final inflight = _inflight[cacheKey];
    if (inflight != null) {
      return inflight;
    }

    final future = _requestEncodedBytes(
      roomId: roomId,
      avatarUrl: avatarUrl,
      cacheKey: cacheKey,
    );
    _inflight[cacheKey] = future;
    try {
      return await future;
    } finally {
      _inflight.remove(cacheKey);
    }
  }

  Future<Uint8List?> _requestEncodedBytes({
    required String roomId,
    required String avatarUrl,
    required String cacheKey,
  }) async {
    final completer = Completer<Uint8List?>();
    _waiters[cacheKey] = completer;

    RequestRoomAvatar(
      roomId: roomId,
      avatarUrl: avatarUrl,
      width: iconSize,
      height: iconSize,
    ).sendSignalToRust();

    try {
      return await completer.future.timeout(
        _requestTimeout,
        onTimeout: () => null,
      );
    } finally {
      final waiter = _waiters.remove(cacheKey);
      if (waiter != null && !waiter.isCompleted) {
        waiter.complete(null);
      }
    }
  }

  void _handleRoomAvatarResponse(RustSignalPack<RoomAvatarResponse> pack) {
    final response = pack.message;
    final cacheKey = _cacheKey(response.roomId, response.avatarUrl);
    final waiter = _waiters[cacheKey];
    if (waiter == null || waiter.isCompleted) {
      if (response.success) {
        final bytes = _toUint8List(response.bytes);
        if (bytes != null) {
          _encodedCache[cacheKey] = bytes;
        }
      }
      return;
    }

    if (!response.success) {
      waiter.complete(null);
      return;
    }

    final bytes = _toUint8List(response.bytes);
    if (bytes != null) {
      _encodedCache[cacheKey] = bytes;
    }
    waiter.complete(bytes);
  }

  Future<PreparedNotificationAvatar?> _prepareAvatar(Uint8List encoded) async {
    return Future(() {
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
    });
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

  static String _cacheKey(String roomId, String avatarUrl) {
    return '$roomId|$avatarUrl';
  }

  static Uint8List? _toUint8List(List<int>? bytes) {
    if (bytes == null || bytes.isEmpty) {
      return null;
    }
    if (bytes is Uint8List) {
      return bytes;
    }
    return Uint8List.fromList(bytes);
  }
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
