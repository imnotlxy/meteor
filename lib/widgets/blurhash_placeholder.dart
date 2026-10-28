import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/blurhash.dart';

/// Paints the blurred preview of an image's [blurhash] stretched over its
/// box, showing [fallback] until the hash is decoded or if it is malformed.
class BlurhashPlaceholder extends StatefulWidget {
  final String blurhash;
  final Widget fallback;
  final BlurhashImageCache? cache;

  const BlurhashPlaceholder({
    super.key,
    required this.blurhash,
    required this.fallback,
    this.cache,
  });

  @override
  State<BlurhashPlaceholder> createState() => _BlurhashPlaceholderState();
}

class _BlurhashPlaceholderState extends State<BlurhashPlaceholder> {
  ui.Image? _image;

  BlurhashImageCache get _cache => widget.cache ?? BlurhashImageCache.instance;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(covariant BlurhashPlaceholder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.blurhash != widget.blurhash ||
        oldWidget.cache != widget.cache) {
      _resolve();
    }
  }

  void _resolve() {
    final hash = widget.blurhash;
    _image = _cache.decodedImageFor(hash);
    if (_image != null) {
      return;
    }
    _cache.imageFor(hash).then((image) {
      if (mounted && widget.blurhash == hash) {
        setState(() => _image = image);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    if (image == null) {
      return widget.fallback;
    }
    return RawImage(
      image: image,
      width: double.infinity,
      height: double.infinity,
      fit: BoxFit.fill,
      filterQuality: FilterQuality.medium,
    );
  }
}
