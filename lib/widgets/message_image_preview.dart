import 'dart:math' as math;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/keyed_listeners.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/widgets/blurhash_placeholder.dart';

/// A message's picture, from timeline bubbles down to room list thumbnails.
/// While the bytes load it shows the event's blurhash, if any, and crossfades
/// to the image once it is decoded.
class MessageImagePreview extends StatefulWidget {
  final String roomId;
  final String imageSource;
  final String? imageThumbnailSource;
  final String? blurhash;
  final double width;
  final double height;
  final BorderRadius borderRadius;
  final BoxFit fit;

  /// Stickers are fetched as the original file, since thumbnails drop
  /// animation, and drawn without a backdrop once loaded so transparent
  /// stickers float freely.
  final bool isSticker;
  final String? semanticLabel;
  final VoidCallback? onTap;

  /// Without [onTap], lets a tap on a broken picture download it again.
  /// Off where an ancestor already handles taps, such as a room list tile.
  final bool retriesOnTap;

  const MessageImagePreview({
    super.key,
    required this.roomId,
    required this.imageSource,
    required this.imageThumbnailSource,
    required this.blurhash,
    required this.width,
    required this.height,
    required this.borderRadius,
    this.fit = BoxFit.contain,
    this.isSticker = false,
    this.semanticLabel,
    this.onTap,
    this.retriesOnTap = false,
  });

  @override
  State<MessageImagePreview> createState() => MessageImagePreviewState();
}

class MessageImagePreviewState extends State<MessageImagePreview> {
  static const Duration _revealDuration = Duration(milliseconds: 200);
  static final MessageImageRepository _repository =
      MessageImageRepository.instance;

  KeyedSubscription? _subscription;
  String? _activeKey;
  Uint8List? _bytes;
  bool _isUnavailable = false;

  /// Only images that were not in memory when the bubble appeared fade in,
  /// so scrolling back to already loaded images never flashes the blurhash.
  bool _revealsOnLoad = false;

  @override
  void initState() {
    super.initState();
    _syncImageRequest();
    _revealsOnLoad = _bytes == null;
  }

  @override
  void didUpdateWidget(covariant MessageImagePreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId ||
        oldWidget.imageSource != widget.imageSource ||
        oldWidget.imageThumbnailSource != widget.imageThumbnailSource ||
        oldWidget.width != widget.width ||
        oldWidget.height != widget.height) {
      _syncImageRequest();
    }
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  void _syncImageRequest() {
    final key = _repository.buildKey(widget.roomId, widget.imageSource);
    if (_activeKey != key) {
      _subscription?.cancel();
      _activeKey = key;
      _subscription = _repository.watch(key, _handleImageChanged);
    }

    // Keep showing the previous bytes while a new source (e.g. the local echo
    // being replaced by the uploaded mxc URI) is still being fetched, instead
    // of flashing the placeholder in between.
    final width = widget.width.ceil();
    final height = widget.height.ceil();
    _bytes = _repository.bestAvailableBytesFor(key) ?? _bytes;
    _isUnavailable = _repository.isUnavailable(key);
    // A smaller copy, e.g. a room list thumbnail, only stands in until one
    // large enough for this box arrives.
    if (_repository.cachedBytesFor(
          key,
          minLongSide: math.max(width, height),
          original: widget.isSticker,
        ) !=
        null) {
      return;
    }
    _request(retryIfFailed: false);
  }

  void _request({required bool retryIfFailed}) {
    _repository.request(
      roomId: widget.roomId,
      imageSource: widget.imageSource,
      imageThumbnailSource: widget.imageThumbnailSource,
      width: widget.width.ceil(),
      height: widget.height.ceil(),
      original: widget.isSticker,
      retryIfFailed: retryIfFailed,
    );
  }

  bool get _isBroken {
    final bytes = _bytes;
    return bytes == null ? _isUnavailable : _repository.isUndecodable(bytes);
  }

  VoidCallback? get _tapHandler {
    if (widget.onTap != null || !widget.retriesOnTap || !_isBroken) {
      return widget.onTap;
    }
    return () => _request(retryIfFailed: true);
  }

  void _handleImageChanged() {
    if (!mounted) {
      return;
    }

    setState(_syncImageRequest);
  }

  Widget _decoratedImage(ColorScheme colorScheme, Widget image) {
    if (widget.isSticker) {
      return image;
    }
    return ColoredBox(color: colorScheme.surfaceContainerHighest, child: image);
  }

  /// Listeners rebuild, so they hear of it only after this frame.
  void _reportUndecodable(Uint8List bytes) {
    final key = _activeKey;
    if (key == null || _repository.isUndecodable(bytes)) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _repository.markUndecodable(key, bytes),
    );
  }

  void _handleRevealed() {
    if (mounted && _revealsOnLoad) {
      setState(() => _revealsOnLoad = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final bytes = _bytes;
    final blurhash = widget.blurhash;
    final statusIcon = Icon(
      _isUnavailable
          ? Icons.broken_image_outlined
          : widget.isSticker
          ? Icons.emoji_emotions_outlined
          : Icons.image_outlined,
      size: math.min(24, math.min(widget.width, widget.height) * 0.75),
      color: colorScheme.onSurfaceVariant,
    );
    final Widget placeholder = ColoredBox(
      color: colorScheme.surfaceContainerHighest,
      child: blurhash == null
          ? Center(child: statusIcon)
          : Stack(
              fit: StackFit.expand,
              children: [
                BlurhashPlaceholder(
                  blurhash: blurhash,
                  fallback: Center(child: statusIcon),
                ),
                if (_isUnavailable) Center(child: statusIcon),
              ],
            ),
    );

    return GestureDetector(
      onTap: _tapHandler,
      behavior: HitTestBehavior.opaque,
      child: ClipRRect(
        borderRadius: widget.borderRadius,
        child: SizedBox(
          width: widget.width,
          height: widget.height,
          child: _decoratedImage(
            colorScheme,
            Stack(
              fit: StackFit.expand,
              children: [
                if (bytes == null || _revealsOnLoad) placeholder,
                if (bytes != null)
                  Image.memory(
                    bytes,
                    fit: widget.fit,
                    gaplessPlayback: true,
                    semanticLabel: widget.semanticLabel,
                    frameBuilder: _revealsOnLoad ? _buildRevealingFrame : null,
                    errorBuilder: (context, error, stackTrace) {
                      _reportUndecodable(bytes);
                      return Icon(
                        Icons.broken_image_outlined,
                        color: colorScheme.onSurfaceVariant,
                      );
                    },
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildRevealingFrame(
    BuildContext context,
    Widget child,
    int? frame,
    bool wasSynchronouslyLoaded,
  ) {
    if (wasSynchronouslyLoaded) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _handleRevealed());
      return child;
    }
    return AnimatedOpacity(
      opacity: frame == null ? 0 : 1,
      duration: _revealDuration,
      curve: Curves.easeOut,
      onEnd: _handleRevealed,
      child: child,
    );
  }
}

/// Tells [builder] whether a message's picture failed to load or decode and
/// has no earlier copy to show, so text that a thumbnail stands in for, such
/// as "Image", can come back when only a broken-image icon would be left.
class MessageImageFailureBuilder extends StatefulWidget {
  final String roomId;
  final String imageSource;
  final Widget Function(BuildContext context, bool hasFailed) builder;

  const MessageImageFailureBuilder({
    super.key,
    required this.roomId,
    required this.imageSource,
    required this.builder,
  });

  @override
  State<MessageImageFailureBuilder> createState() =>
      _MessageImageFailureBuilderState();
}

class _MessageImageFailureBuilderState
    extends State<MessageImageFailureBuilder> {
  static final MessageImageRepository _repository =
      MessageImageRepository.instance;

  KeyedSubscription? _subscription;
  String? _key;
  bool _hasFailed = false;

  @override
  void initState() {
    super.initState();
    _watch();
  }

  @override
  void didUpdateWidget(covariant MessageImageFailureBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId ||
        oldWidget.imageSource != widget.imageSource) {
      _watch();
    }
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  void _watch() {
    final key = _repository.buildKey(widget.roomId, widget.imageSource);
    _subscription?.cancel();
    _key = key;
    _subscription = _repository.watch(key, _handleImageChanged);
    _hasFailed = _hasNoBytes(key)
        ? _repository.isUnavailable(key)
        : _hasUndecodableBytes(key);
  }

  bool _hasNoBytes(String key) =>
      _repository.bestAvailableBytesFor(key) == null;

  bool _hasUndecodableBytes(String key) {
    final bytes = _repository.bestAvailableBytesFor(key);
    return bytes != null && _repository.isUndecodable(bytes);
  }

  void _handleImageChanged() {
    final key = _key;
    if (!mounted || key == null) {
      return;
    }
    // Once failed, stay failed until bytes arrive: a retry or another size
    // still in flight is no reason to hide the label again.
    final hasFailed = _hasNoBytes(key)
        ? _hasFailed || _repository.isUnavailable(key)
        : _hasUndecodableBytes(key);
    if (hasFailed != _hasFailed) {
      setState(() => _hasFailed = hasFailed);
    }
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _hasFailed);
}
