import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/keyed_listeners.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/native/hub.dart';

/// Shows an image addressed only by its mxc URI, such as a custom emoticon or
/// an image pack entry.
///
/// Bytes come from Rust through [Hub.mxcImage] so authenticated media works,
/// and are kept in the shared [MediaByteCache].
class MxcImage extends StatefulWidget {
  final String url;
  final double? width;
  final double height;
  final BoxFit fit;

  /// Downloads the original file instead of a thumbnail, which keeps animated
  /// stickers and emoticons moving.
  final bool original;
  final String? semanticLabel;

  /// Replaces the placeholder while loading and the broken-image icon, e.g.
  /// with the emoticon's shortcode.
  final Widget? fallback;

  /// Lets a tap on the broken-image icon download the image again. Off
  /// where an ancestor already handles taps, such as a sticker picker cell.
  final bool retriesOnTap;

  const MxcImage({
    super.key,
    required this.url,
    this.width,
    required this.height,
    this.fit = BoxFit.contain,
    this.original = false,
    this.semanticLabel,
    this.fallback,
    this.retriesOnTap = false,
  });

  @override
  State<MxcImage> createState() => _MxcImageState();
}

class _MxcImageState extends State<MxcImage> {
  static final MxcImageCache _cache = MxcImageCache.instance;

  KeyedSubscription? _subscription;
  String? _activeKey;
  int _extent = 0;
  Uint8List? _bytes;
  bool _isUnavailable = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncRequest();
  }

  @override
  void didUpdateWidget(covariant MxcImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url ||
        oldWidget.original != widget.original ||
        oldWidget.width != widget.width ||
        oldWidget.height != widget.height) {
      _syncRequest();
    }
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  void _syncRequest() {
    final key = _cache.buildKey(widget.url);
    if (_activeKey != key) {
      _subscription?.cancel();
      _activeKey = key;
      _subscription = _cache.watch(key, _handleChanged);
    }
    final devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
    _extent = ((widget.width ?? widget.height) * devicePixelRatio).ceil().clamp(
      32,
      1024,
    );
    _bytes = _cache.cachedBytesFor(
      key,
      extent: _extent,
      original: widget.original,
    );
    if (_bytes == null) {
      _cache.request(widget.url, extent: _extent, original: widget.original);
    }
    _isUnavailable = _bytes == null && _cache.isUnavailable(key);
  }

  void _handleChanged() {
    if (mounted) {
      setState(_syncRequest);
    }
  }

  void _retry() {
    _cache.request(
      widget.url,
      extent: _extent,
      original: widget.original,
      retryIfFailed: true,
    );
  }

  /// Listeners rebuild, so they hear of it only after this frame.
  void _reportUndecodable(Uint8List bytes) {
    final key = _activeKey;
    if (key == null || _cache.isUndecodable(bytes)) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _cache.markUndecodable(key, bytes),
    );
  }

  Widget _buildBroken(ColorScheme colorScheme) {
    final icon = SizedBox(
      width: widget.width ?? widget.height,
      height: widget.height,
      child: Icon(
        Icons.broken_image_outlined,
        size: widget.height * 0.6,
        color: colorScheme.onSurfaceVariant,
      ),
    );
    if (!widget.retriesOnTap) {
      return icon;
    }
    return GestureDetector(
      onTap: _retry,
      behavior: HitTestBehavior.opaque,
      child: icon,
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final bytes = _bytes;
    final fallback = widget.fallback;
    if (bytes == null && fallback != null) {
      return fallback;
    }
    if (bytes == null) {
      if (_isUnavailable) {
        return _buildBroken(colorScheme);
      }
      return SizedBox(
        width: widget.width ?? widget.height,
        height: widget.height,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(widget.height / 6),
          ),
        ),
      );
    }
    return Image.memory(
      bytes,
      width: widget.width,
      height: widget.height,
      fit: widget.fit,
      gaplessPlayback: true,
      semanticLabel: widget.semanticLabel,
      errorBuilder: (context, error, stackTrace) {
        _reportUndecodable(bytes);
        return widget.fallback ?? _buildBroken(colorScheme);
      },
    );
  }
}

/// Downloads an emoticon or sticker; see [Hub.mxcImage].
typedef MxcImageFetcher = Future<Uint8List?> Function(
  String url,
  int extent, {
  required bool original,
  required bool refetch,
});

/// Emoticons and stickers addressed only by mxc URI, in the shared
/// [MediaByteCache]. A copy only serves requests up to the size it was
/// fetched for, or any size once it is the original file.
class MxcImageCache {
  static final MxcImageCache instance = MxcImageCache._();

  final MediaByteCache _cache = MediaByteCache.instance;

  /// Downloads an image; replaceable so widget tests can run without Rust.
  @visibleForTesting
  MxcImageFetcher fetcher = _fetchFromHub;

  MxcImageCache._();

  static Future<Uint8List?> _fetchFromHub(
    String url,
    int extent, {
    required bool original,
    required bool refetch,
  }) => Hub.mxcImage(
    url: url,
    width: extent,
    height: extent,
    original: original,
    refetch: refetch,
  );

  String buildKey(String url) => 'mxc|$url';

  Uint8List? cachedBytesFor(
    String key, {
    required int extent,
    required bool original,
  }) => _cache.cachedBytesFor(key, minLongSide: extent, original: original);

  bool isUnavailable(String key) => _cache.isUnavailable(key);

  void markUndecodable(String key, Uint8List bytes) =>
      _cache.markUndecodable(key, bytes);

  bool isUndecodable(Uint8List bytes) => _cache.isUndecodable(bytes);

  KeyedSubscription watch(String key, VoidCallback listener) =>
      _cache.watch(key, listener);

  /// See [MediaByteCache.request].
  Future<void> request(
    String url, {
    required int extent,
    required bool original,
    bool retryIfFailed = false,
  }) => _cache.request(
    buildKey(url),
    longSide: extent,
    original: original,
    retryIfFailed: retryIfFailed,
    fetch: ({required refetch}) =>
        fetcher(url, extent, original: original, refetch: refetch),
  );
}
