import 'dart:collection';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/native/hub.dart';

/// Shows an image addressed only by its mxc URI, such as a custom emoticon or
/// an image pack entry.
///
/// Bytes come from Rust through [Hub.mxcImage] so authenticated media works,
/// and are kept in a small in-memory cache shared by every instance.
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

  const MxcImage({
    super.key,
    required this.url,
    this.width,
    required this.height,
    this.fit = BoxFit.contain,
    this.original = false,
    this.semanticLabel,
    this.fallback,
  });

  @override
  State<MxcImage> createState() => _MxcImageState();
}

class _MxcImageState extends State<MxcImage> {
  Future<Uint8List?>? _bytes;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _bytes ??= _load();
  }

  @override
  void didUpdateWidget(covariant MxcImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url || oldWidget.original != widget.original) {
      _bytes = _load();
    }
  }

  Future<Uint8List?> _load() {
    final devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
    final extent = ((widget.width ?? widget.height) * devicePixelRatio)
        .ceil()
        .clamp(32, 1024);
    return MxcImageCache.instance.load(
      widget.url,
      extent: extent,
      original: widget.original,
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final placeholderWidth = widget.width ?? widget.height;

    return FutureBuilder<Uint8List?>(
      future: _bytes,
      initialData: MxcImageCache.instance.cachedBytes(
        widget.url,
        original: widget.original,
      ),
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        final fallback = widget.fallback;
        if (bytes == null && fallback != null) {
          return fallback;
        }
        if (bytes == null) {
          final isLoading = snapshot.connectionState != ConnectionState.done;
          return SizedBox(
            width: placeholderWidth,
            height: widget.height,
            child: isLoading
                ? DecoratedBox(
                    decoration: BoxDecoration(
                      color: colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(widget.height / 6),
                    ),
                  )
                : Icon(
                    Icons.broken_image_outlined,
                    size: widget.height * 0.6,
                    color: colorScheme.onSurfaceVariant,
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
          errorBuilder: (context, error, stackTrace) =>
              widget.fallback ??
              SizedBox(
                width: placeholderWidth,
                height: widget.height,
                child: Icon(
                  Icons.broken_image_outlined,
                  size: widget.height * 0.6,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
        );
      },
    );
  }
}

/// Least-recently-used cache of mxc image downloads, keyed by URI and whether
/// the original file was requested.
class MxcImageCache {
  static const int _maxEntries = 256;
  static final MxcImageCache instance = MxcImageCache._();

  final LinkedHashMap<String, Uint8List> _bytes =
      LinkedHashMap<String, Uint8List>();
  final Map<String, Future<Uint8List?>> _pending = {};

  /// Downloads an image; replaceable so widget tests can run without Rust.
  @visibleForTesting
  Future<Uint8List?> Function(String url, int extent, bool original) fetcher =
      _fetchFromHub;

  MxcImageCache._();

  void clear() {
    _bytes.clear();
    _pending.clear();
  }

  static Future<Uint8List?> _fetchFromHub(
    String url,
    int extent,
    bool original,
  ) =>
      Hub.mxcImage(url: url, width: extent, height: extent, original: original);

  String _key(String url, bool original) => '$original|$url';

  Uint8List? cachedBytes(String url, {required bool original}) {
    final key = _key(url, original);
    final bytes = _bytes.remove(key);
    if (bytes != null) {
      _bytes[key] = bytes;
    }
    return bytes;
  }

  Future<Uint8List?> load(
    String url, {
    required int extent,
    required bool original,
  }) {
    final cached = cachedBytes(url, original: original);
    if (cached != null) {
      return Future.value(cached);
    }
    final key = _key(url, original);
    return _pending[key] ??= _fetch(key, url, extent, original);
  }

  Future<Uint8List?> _fetch(
    String key,
    String url,
    int extent,
    bool original,
  ) async {
    final session = AccountSession.current;
    try {
      final bytes = await fetcher(url, extent, original);
      if (!session.isCurrent) {
        return null;
      }
      if (bytes != null) {
        _bytes[key] = bytes;
        while (_bytes.length > _maxEntries) {
          _bytes.remove(_bytes.keys.first);
        }
      }
      return bytes;
    } on HubException {
      return null;
    } finally {
      if (session.isCurrent) {
        _pending.remove(key);
      }
    }
  }
}
