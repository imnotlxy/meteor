import 'package:flutter/foundation.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/native/hub.dart';

typedef MessageImageChangeListener = void Function();

/// In-memory cache of message images (timeline bubbles, the gallery, pinned
/// messages and room list thumbnails), keyed by room and media source, with
/// request deduplication and a retry backoff for failed downloads.
class MessageImageRepository {
  static const Duration retryDelay = Duration(seconds: 10);
  static const Duration pendingTimeout = Duration(seconds: 25);
  static final MessageImageRepository instance = MessageImageRepository._();

  final Map<String, Uint8List> _cache = <String, Uint8List>{};
  final Map<String, int> _cacheLongSideByKey = <String, int>{};
  final Map<String, DateTime> _pendingAtByKey = <String, DateTime>{};
  final Map<String, int> _pendingLongSideByKey = <String, int>{};
  final Map<String, DateTime> _failedAtByKey = <String, DateTime>{};
  final Map<String, Set<MessageImageChangeListener>> _listeners =
      <String, Set<MessageImageChangeListener>>{};

  /// Downloads an image; replaceable so widget tests can run without Rust.
  @visibleForTesting
  Future<Uint8List?> Function({
    required String roomId,
    required String imageSource,
    required String? imageThumbnailSource,
    required int width,
    required int height,
    required bool original,
  })
  fetcher = Hub.messageImage;

  MessageImageRepository._();

  /// Forgets every downloaded image so another account never sees them.
  void clear() {
    _cache.clear();
    _cacheLongSideByKey.clear();
    _pendingAtByKey.clear();
    _pendingLongSideByKey.clear();
    _failedAtByKey.clear();
  }

  String buildKey(String roomId, String imageSource) {
    return '$roomId|$imageSource';
  }

  Uint8List? cachedBytesFor(String key, {int? minLongSide}) {
    final bytes = _cache[key];
    if (bytes == null || minLongSide == null) {
      return bytes;
    }

    final cachedLongSide = _cacheLongSideByKey[key] ?? 0;
    return cachedLongSide >= minLongSide ? bytes : null;
  }

  Uint8List? bestAvailableBytesFor(String key) {
    return _cache[key];
  }

  @visibleForTesting
  void seedForTesting(String key, Uint8List bytes) {
    _cache[key] = bytes;
    _cacheLongSideByKey[key] = 1 << 20;
  }

  bool isUnavailable(String key) {
    return _failedAtByKey.containsKey(key);
  }

  MessageImageSubscription watch(
    String key,
    MessageImageChangeListener listener,
  ) {
    (_listeners[key] ??= <MessageImageChangeListener>{}).add(listener);
    return MessageImageSubscription(() {
      final listeners = _listeners[key];
      if (listeners == null) {
        return;
      }
      listeners.remove(listener);
      if (listeners.isEmpty) {
        _listeners.remove(key);
      }
    });
  }

  Future<void> request({
    required String roomId,
    required String imageSource,
    required String? imageThumbnailSource,
    required int width,
    required int height,
    bool original = false,
  }) async {
    final key = buildKey(roomId, imageSource);
    final requestedLongSide = width > height ? width : height;
    final cachedLongSide = _cacheLongSideByKey[key];
    if (cachedLongSide != null && cachedLongSide >= requestedLongSide) {
      return;
    }

    final now = DateTime.now();
    final pendingAt = _pendingAtByKey[key];
    if (pendingAt != null && now.difference(pendingAt) < pendingTimeout) {
      return;
    }
    if (pendingAt != null) {
      _pendingAtByKey.remove(key);
      _pendingLongSideByKey.remove(key);
    }

    final failedAt = _failedAtByKey[key];
    if (failedAt != null && now.difference(failedAt) < retryDelay) {
      return;
    }

    _failedAtByKey.remove(key);
    _pendingAtByKey[key] = now;
    _pendingLongSideByKey[key] = requestedLongSide;
    final session = AccountSession.current;

    Uint8List? bytes;
    try {
      bytes = await fetcher(
        roomId: roomId,
        imageSource: imageSource,
        imageThumbnailSource: imageThumbnailSource,
        width: width.clamp(1, 2048).toInt(),
        height: height.clamp(1, 2048).toInt(),
        original: original,
      );
    } on HubException {
      bytes = null;
    }

    // A logout or a newer request for the same key may have superseded
    // this one.
    if (!session.isCurrent || _pendingAtByKey[key] != now) {
      return;
    }
    _pendingLongSideByKey.remove(key);
    _pendingAtByKey.remove(key);

    if (bytes != null && bytes.isNotEmpty) {
      _cache[key] = bytes;
      _cacheLongSideByKey[key] = requestedLongSide;
      _failedAtByKey.remove(key);
    } else {
      _failedAtByKey[key] = DateTime.now();
    }

    _notify(key);
  }

  void _notify(String key) {
    final listeners = _listeners[key];
    if (listeners == null || listeners.isEmpty) {
      return;
    }

    for (final listener in List<MessageImageChangeListener>.of(listeners)) {
      listener();
    }
  }
}

class MessageImageSubscription {
  final VoidCallback _cancel;

  MessageImageSubscription(this._cancel);

  void cancel() {
    _cancel();
  }
}
