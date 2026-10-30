import 'package:flutter/foundation.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/byte_budget_cache.dart';
import 'package:meteor/services/native/hub.dart';

typedef MessageImageChangeListener = void Function();

/// In-memory cache of message images (timeline bubbles, the gallery, pinned
/// messages and room list thumbnails), keyed by room and media source, with
/// request deduplication and a retry backoff for failed downloads.
///
/// Each key holds one copy, either a thumbnail for a requested size or the
/// original file; a copy only satisfies requests it can serve without losing
/// detail, so a room list thumbnail never stands in for the gallery's
/// original. Evicted copies are cheap to restore: the SDK keeps downloaded
/// media in its on-disk store.
class MessageImageRepository {
  static const Duration retryDelay = Duration(seconds: 10);
  static const int maxCachedBytes = 64 * 1024 * 1024;
  static final MessageImageRepository instance = MessageImageRepository._();

  late final ByteBudgetCache<_CachedImage> _cache =
      ByteBudgetCache<_CachedImage>(
        maxBytes: maxCachedBytes,
        sizeOf: (image) => image.bytes.lengthInBytes,
        isRetained: _listeners.containsKey,
      );

  /// A key may have several downloads of different sizes in flight; each is
  /// joinable until it finishes.
  final Map<String, List<_ImageRequest>> _inFlightByKey =
      <String, List<_ImageRequest>>{};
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

  /// Clock for the retry backoff; replaceable so widget tests can step past
  /// it in fake time.
  @visibleForTesting
  DateTime Function() now = DateTime.now;

  MessageImageRepository._();

  /// Forgets every downloaded image so another account never sees them.
  void clear() {
    _cache.clear();
    _inFlightByKey.clear();
    _failedAtByKey.clear();
  }

  String buildKey(String roomId, String imageSource) {
    return '$roomId|$imageSource';
  }

  /// Returns the cached copy only if it is good enough for [minLongSide] or,
  /// with [original], is the original file.
  Uint8List? cachedBytesFor(
    String key, {
    int? minLongSide,
    bool original = false,
  }) {
    final image = _cache.get(key);
    if (image == null) {
      return null;
    }
    return image.satisfies(longSide: minLongSide ?? 0, original: original)
        ? image.bytes
        : null;
  }

  Uint8List? bestAvailableBytesFor(String key) {
    return _cache.get(key)?.bytes;
  }

  @visibleForTesting
  void seedForTesting(String key, Uint8List bytes) {
    _cache.put(key, _CachedImage(bytes, longSide: 0, isOriginal: true));
  }

  @visibleForTesting
  int get cachedBytesTotalForTesting => _cache.totalBytes;

  /// Downloaded bytes the engine could not decode. Kept by identity, so a
  /// fresh download starts out trusted again.
  final Expando<bool> _undecodable = Expando<bool>();

  /// Records that [bytes] of [key] did not decode, so whatever stands in for
  /// a broken picture can show.
  void markUndecodable(String key, Uint8List bytes) {
    if (_undecodable[bytes] ?? false) {
      return;
    }
    _undecodable[bytes] = true;
    _notify(key);
  }

  bool isUndecodable(Uint8List bytes) => _undecodable[bytes] ?? false;

  /// Whether the last download failed and none is still running, so the
  /// image cannot appear without a retry.
  bool isUnavailable(String key) {
    return _failedAtByKey.containsKey(key) && !_inFlightByKey.containsKey(key);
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
        _cache.trim();
      }
    });
  }

  /// Completes once the download this call started or joined has finished.
  /// The download itself is never abandoned: a slow result still fills the
  /// cache, so retrying callers simply wait for it instead of starting
  /// duplicate downloads.
  Future<void> request({
    required String roomId,
    required String imageSource,
    required String? imageThumbnailSource,
    required int width,
    required int height,
    bool original = false,
  }) {
    final key = buildKey(roomId, imageSource);
    final requestedLongSide = width > height ? width : height;
    if (_cache
            .get(key)
            ?.satisfies(longSide: requestedLongSide, original: original) ??
        false) {
      return Future<void>.value();
    }

    final inFlight = _inFlightByKey[key]?.where(
      (request) =>
          request.satisfies(longSide: requestedLongSide, original: original),
    );
    if (inFlight != null && inFlight.isNotEmpty) {
      return inFlight.first.completion;
    }

    final failedAt = _failedAtByKey[key];
    if (failedAt != null && now().difference(failedAt) < retryDelay) {
      return Future<void>.value();
    }
    _failedAtByKey.remove(key);

    final request = _ImageRequest(
      longSide: requestedLongSide,
      original: original,
    );
    (_inFlightByKey[key] ??= <_ImageRequest>[]).add(request);
    request.completion = _fetch(
      key: key,
      request: request,
      roomId: roomId,
      imageSource: imageSource,
      imageThumbnailSource: imageThumbnailSource,
      width: width,
      height: height,
    );
    return request.completion;
  }

  Future<void> _fetch({
    required String key,
    required _ImageRequest request,
    required String roomId,
    required String imageSource,
    required String? imageThumbnailSource,
    required int width,
    required int height,
  }) async {
    final session = AccountSession.current;
    Uint8List? bytes;
    try {
      bytes = await fetcher(
        roomId: roomId,
        imageSource: imageSource,
        imageThumbnailSource: imageThumbnailSource,
        width: width.clamp(1, 2048).toInt(),
        height: height.clamp(1, 2048).toInt(),
        original: request.original,
      );
    } on HubException {
      bytes = null;
    }
    if (!session.isCurrent) {
      return;
    }
    final inFlight = _inFlightByKey[key];
    if (inFlight != null) {
      inFlight.remove(request);
      if (inFlight.isEmpty) {
        _inFlightByKey.remove(key);
      }
    }

    if (bytes != null && bytes.isNotEmpty) {
      final fetched = _CachedImage(
        bytes,
        longSide: request.longSide,
        isOriginal: request.original,
      );
      // Requests for the same key may finish out of order; a smaller copy
      // arriving late must not replace a better one.
      final cached = _cache.get(key);
      if (cached == null || fetched.isBetterThan(cached)) {
        _cache.put(key, fetched);
      }
      _failedAtByKey.remove(key);
    } else {
      // Backs off new downloads even while other sizes are still running;
      // those stay joinable and clear the failure once they succeed.
      _failedAtByKey[key] = now();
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

class _CachedImage {
  final Uint8List bytes;

  /// The long side the thumbnail was requested for. Servers may return a
  /// smaller thumbnail, but asking again for the same size would not get a
  /// better one; only the original can.
  final int longSide;
  final bool isOriginal;

  const _CachedImage(
    this.bytes, {
    required this.longSide,
    required this.isOriginal,
  });

  bool satisfies({required int longSide, required bool original}) {
    return isOriginal || (!original && this.longSide >= longSide);
  }

  bool isBetterThan(_CachedImage other) {
    if (other.isOriginal) {
      return false;
    }
    return isOriginal || longSide > other.longSide;
  }
}

class _ImageRequest {
  final int longSide;
  final bool original;
  late final Future<void> completion;

  _ImageRequest({required this.longSide, required this.original});

  bool satisfies({required int longSide, required bool original}) {
    return this.original || (!original && this.longSide >= longSide);
  }
}
