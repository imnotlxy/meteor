import 'package:flutter/foundation.dart';
import 'package:meteor/services/keyed_listeners.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/native/hub.dart';

/// Message images (timeline bubbles, the gallery, pinned messages and room
/// list thumbnails) in the shared [MediaByteCache], keyed by room and media
/// source.
class MessageImageRepository {
  static final MessageImageRepository instance = MessageImageRepository._();

  final MediaByteCache _cache = MediaByteCache.instance;

  /// Downloads an image; replaceable so widget tests can run without Rust.
  @visibleForTesting
  Future<Uint8List?> Function({
    required String roomId,
    required String imageSource,
    required String? imageThumbnailSource,
    required int width,
    required int height,
    required bool original,
    required bool animated,
    required bool refetch,
  })
  fetcher = Hub.messageImage;

  MessageImageRepository._();

  /// [animated] names the animated thumbnail (MSC2705), a copy of its own:
  /// a still thumbnail of the same size must not stand in for it.
  String buildKey(String roomId, String imageSource, {bool animated = false}) {
    final key = 'message|$roomId|$imageSource';
    return animated ? '$key|animated' : key;
  }

  Uint8List? cachedBytesFor(
    String key, {
    int? minLongSide,
    bool original = false,
  }) => _cache.cachedBytesFor(
    key,
    minLongSide: minLongSide ?? 0,
    original: original,
  );

  Uint8List? bestAvailableBytesFor(String key) =>
      _cache.bestAvailableBytesFor(key);

  void markUndecodable(String key, Uint8List bytes) =>
      _cache.markUndecodable(key, bytes);

  bool isUndecodable(Uint8List bytes) => _cache.isUndecodable(bytes);

  bool isUnavailable(String key) => _cache.isUnavailable(key);

  /// Whether the image is too large to show, and can only be saved.
  bool isTooLarge(String key) => _cache.failureOf(key) == HubErrorCode.tooLarge;

  KeyedSubscription watch(String key, VoidCallback listener) =>
      _cache.watch(key, listener);

  /// See [MediaByteCache.request]. With [animated], asks for an animated
  /// thumbnail, cached under its own key (see [buildKey]).
  Future<void> request({
    required String roomId,
    required String imageSource,
    required String? imageThumbnailSource,
    required int width,
    required int height,
    bool original = false,
    bool animated = false,
    bool retryIfFailed = false,
  }) {
    return _cache.request(
      buildKey(roomId, imageSource, animated: animated),
      longSide: width > height ? width : height,
      original: original,
      retryIfFailed: retryIfFailed,
      fetch: ({required refetch}) => fetcher(
        roomId: roomId,
        imageSource: imageSource,
        imageThumbnailSource: imageThumbnailSource,
        width: width.clamp(1, 2048).toInt(),
        height: height.clamp(1, 2048).toInt(),
        original: original,
        animated: animated,
        refetch: refetch,
      ),
    );
  }
}
