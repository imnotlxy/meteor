part of 'chat_room_page.dart';

enum _GalleryEdgeDirection { previous, next }

class _GalleryImageItem {
  final String messageId;
  final String imageSource;
  final String? imageThumbnailSource;
  final String? imageBlurhash;
  final int? imageWidth;
  final int? imageHeight;
  final DateTime timestamp;
  final bool isSpoiler;

  const _GalleryImageItem({
    required this.messageId,
    required this.imageSource,
    required this.imageThumbnailSource,
    required this.imageBlurhash,
    required this.imageWidth,
    required this.imageHeight,
    required this.timestamp,
    this.isSpoiler = false,
  });

  factory _GalleryImageItem.fromMessage(ChatMessage message) {
    return _GalleryImageItem(
      messageId: message.id,
      imageSource: message.imageSource!,
      imageThumbnailSource: message.imageThumbnailSource,
      imageBlurhash: message.imageBlurhash,
      imageWidth: message.imageWidth,
      imageHeight: message.imageHeight,
      timestamp: message.timestamp,
      isSpoiler: message.isSpoiler,
    );
  }

  factory _GalleryImageItem.fromData(RoomMediaItem data) {
    return _GalleryImageItem(
      messageId: data.messageId,
      imageSource: data.imageSource,
      imageThumbnailSource: data.imageThumbnailSource,
      imageBlurhash: data.imageBlurhash,
      imageWidth: data.imageWidth,
      imageHeight: data.imageHeight,
      timestamp: data.timestamp,
      isSpoiler: data.isSpoiler,
    );
  }
}

class _ImageGalleryPage extends StatefulWidget {
  final String roomId;
  final List<_GalleryImageItem> images;
  final int initialIndex;
  final Future<void> Function(Uint8List bytes) onSaveEditedImage;

  const _ImageGalleryPage({
    required this.roomId,
    required this.images,
    required this.initialIndex,
    required this.onSaveEditedImage,
  });

  @override
  State<_ImageGalleryPage> createState() => _ImageGalleryPageState();
}

class _ImageGalleryPageState extends State<_ImageGalleryPage> {
  static const int _mediaPageSize = 40;
  static final _MessageImageRepository _imageRepository =
      _MessageImageRepository.instance;

  late final PageController _pageController;
  late final FocusNode _focusNode;
  late List<_GalleryImageItem> _images;
  late int _currentIndex;
  double _activeScale = 1;
  bool _isLoadingOlder = false;
  bool _isLoadingNewer = false;
  bool _hasReachedOldest = false;
  bool _hasReachedNewest = false;
  bool _openLoadedOlderPage = false;
  bool _openLoadedNewerPage = false;

  @override
  void initState() {
    super.initState();
    _images = widget.images;
    _currentIndex = widget.initialIndex.clamp(0, _images.length - 1);
    _pageController = PageController(initialPage: _currentIndex);
    _focusNode = FocusNode();
  }

  @override
  void dispose() {
    _pageController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _handleKeyEvent(KeyEvent event) {
    if (event is! KeyDownEvent) {
      return;
    }

    if (event.logicalKey == LogicalKeyboardKey.escape) {
      Navigator.of(context).maybePop();
      return;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      _goToIndex(_currentIndex - 1);
      return;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
      _goToIndex(_currentIndex + 1);
    }
  }

  void _handlePageChanged(int index) {
    setState(() {
      _currentIndex = index;
      _activeScale = 1;
    });
  }

  void _handleScaleChanged(int pageIndex, double scale) {
    if (pageIndex != _currentIndex) {
      return;
    }

    final normalizedScale = scale <= 1.01 ? 1.0 : scale;
    final scaleChangedEnough =
        (_activeScale - normalizedScale).abs() >= 0.03 ||
        (_activeScale == 1) != (normalizedScale == 1);
    if (!scaleChangedEnough) {
      return;
    }

    setState(() {
      _activeScale = normalizedScale;
    });
  }

  bool _handleEdgeSwipe(_GalleryEdgeDirection direction) {
    final targetIndex = switch (direction) {
      _GalleryEdgeDirection.previous => _currentIndex - 1,
      _GalleryEdgeDirection.next => _currentIndex + 1,
    };
    if (targetIndex < 0) {
      _loadOlderImages(openLoadedPage: true);
      return !_hasReachedOldest;
    }
    if (targetIndex >= _images.length) {
      _loadNewerImages(openLoadedPage: true);
      return !_hasReachedNewest;
    }

    _goToIndex(targetIndex);
    return true;
  }

  void _goToIndex(int index) {
    if (index < 0 || index >= _images.length || index == _currentIndex) {
      return;
    }

    setState(() {
      _activeScale = 1;
    });
    _pageController.animateToPage(
      index,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  bool _handleGalleryOverscroll(OverscrollNotification notification) {
    if (_activeScale > 1.01 || notification.metrics.axis != Axis.horizontal) {
      return false;
    }

    if (notification.overscroll < 0 && _currentIndex == 0) {
      _loadOlderImages(openLoadedPage: true);
    } else if (notification.overscroll > 0 &&
        _currentIndex == _images.length - 1) {
      _loadNewerImages(openLoadedPage: true);
    }

    return false;
  }

  Future<void> _loadOlderImages({required bool openLoadedPage}) async {
    if (_isLoadingOlder || _hasReachedOldest || _images.isEmpty) {
      return;
    }

    setState(() {
      _isLoadingOlder = true;
      _openLoadedOlderPage = openLoadedPage;
    });
    final page = await _fetchMediaPage(
      anchorMessageId: _images.first.messageId,
      direction: RoomMediaPageDirection.older,
    );
    if (!mounted) {
      return;
    }
    _handleOlderMediaPageResponse(page);
  }

  Future<void> _loadNewerImages({required bool openLoadedPage}) async {
    if (_isLoadingNewer || _hasReachedNewest || _images.isEmpty) {
      return;
    }

    setState(() {
      _isLoadingNewer = true;
      _openLoadedNewerPage = openLoadedPage;
    });
    final page = await _fetchMediaPage(
      anchorMessageId: _images.last.messageId,
      direction: RoomMediaPageDirection.newer,
    );
    if (!mounted) {
      return;
    }
    _handleNewerMediaPageResponse(page);
  }

  /// Fetches a media page, treating failures as an empty, non-terminal page.
  Future<RoomMediaPage> _fetchMediaPage({
    required String anchorMessageId,
    required RoomMediaPageDirection direction,
  }) async {
    try {
      return await Hub.roomMediaPage(
        roomId: widget.roomId,
        anchorMessageId: anchorMessageId,
        direction: direction,
        limit: _mediaPageSize,
      );
    } on HubException {
      return const RoomMediaPage(items: [], reachedBoundary: false);
    }
  }

  void _handleOlderMediaPageResponse(RoomMediaPage response) {
    final newItems = _deduplicateMediaItems(
      response.items.map(_GalleryImageItem.fromData),
    ).toList(growable: false);
    final targetIndex = _openLoadedOlderPage && newItems.isNotEmpty
        ? newItems.length - 1
        : _currentIndex + newItems.length;

    setState(() {
      _isLoadingOlder = false;
      _openLoadedOlderPage = false;
      _hasReachedOldest = response.reachedBoundary;
      if (newItems.isNotEmpty) {
        _images = [...newItems, ..._images];
        _currentIndex = targetIndex;
        _activeScale = 1;
      }
    });
    if (newItems.isNotEmpty) {
      _jumpGalleryToIndex(targetIndex);
    }
  }

  void _handleNewerMediaPageResponse(RoomMediaPage response) {
    final newItems = _deduplicateMediaItems(
      response.items.map(_GalleryImageItem.fromData),
    ).toList(growable: false);
    final shouldOpenLoadedPage = _openLoadedNewerPage && newItems.isNotEmpty;
    final targetIndex = shouldOpenLoadedPage ? _images.length : _currentIndex;

    setState(() {
      _isLoadingNewer = false;
      _openLoadedNewerPage = false;
      _hasReachedNewest = response.reachedBoundary;
      if (newItems.isNotEmpty) {
        _images = [..._images, ...newItems];
        if (shouldOpenLoadedPage) {
          _currentIndex = targetIndex;
          _activeScale = 1;
        }
      }
    });
    if (shouldOpenLoadedPage) {
      _jumpGalleryToIndex(targetIndex);
    }
  }

  Iterable<_GalleryImageItem> _deduplicateMediaItems(
    Iterable<_GalleryImageItem> items,
  ) {
    final existingIds = _images.map((image) => image.messageId).toSet();
    return items.where(
      (image) =>
          !_isMediaSpoilerHidden(
            messageId: image.messageId,
            isSpoiler: image.isSpoiler,
          ) &&
          existingIds.add(image.messageId),
    );
  }

  void _jumpGalleryToIndex(int index) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_pageController.hasClients || !mounted) {
        return;
      }

      _pageController.jumpToPage(index);
    });
  }

  Future<void> _openCurrentImageEditor() async {
    if (_images.isEmpty ||
        _currentIndex < 0 ||
        _currentIndex >= _images.length) {
      return;
    }

    final image = _images[_currentIndex];
    final key = _imageRepository.buildKey(widget.roomId, image.imageSource);
    var bytes = _imageRepository.bestAvailableBytesFor(key);
    if (bytes == null) {
      final viewportSize = MediaQuery.sizeOf(context);
      final devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
      _imageRepository.request(
        roomId: widget.roomId,
        imageSource: image.imageSource,
        imageThumbnailSource: image.imageThumbnailSource,
        width: (viewportSize.width * devicePixelRatio).ceil(),
        height: (viewportSize.height * devicePixelRatio).ceil(),
      );
      if (!mounted) {
        return;
      }
      showErrorSnackBar(
        context,
        context.l10n.galleryImageStillLoading,
        kind: ErrorVisibility.essential,
      );
      return;
    }

    final editorBytes = bytes;
    final result = await Navigator.of(context).push<_ImageEditorResult>(
      MaterialPageRoute(
        builder: (context) => _ImageEditorPage(
          bytes: editorBytes,
          entryPoint: _ImageEditorEntryPoint.gallery,
        ),
      ),
    );
    if (!mounted ||
        result == null ||
        result.action != _ImageEditorAction.save) {
      return;
    }

    await widget.onSaveEditedImage(result.bytes);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final viewportSize = MediaQuery.sizeOf(context);
    final devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
    final targetWidth = (viewportSize.width * devicePixelRatio).ceil();
    final targetHeight = (viewportSize.height * devicePixelRatio).ceil();
    final showDesktopControls = viewportSize.width >= 720;

    return Scaffold(
      backgroundColor: colorScheme.scrim,
      body: KeyboardListener(
        autofocus: true,
        focusNode: _focusNode,
        onKeyEvent: _handleKeyEvent,
        child: ColoredBox(
          color: colorScheme.scrim,
          child: Stack(
            children: [
              NotificationListener<OverscrollNotification>(
                onNotification: _handleGalleryOverscroll,
                child: PageView.builder(
                  controller: _pageController,
                  physics: _activeScale > 1.01
                      ? const NeverScrollableScrollPhysics()
                      : const BouncingScrollPhysics(),
                  itemCount: _images.length,
                  onPageChanged: _handlePageChanged,
                  itemBuilder: (context, index) => _GalleryImageView(
                    roomId: widget.roomId,
                    image: _images[index],
                    targetWidth: targetWidth,
                    targetHeight: targetHeight,
                    isActive: index == _currentIndex,
                    onScaleChanged: (scale) =>
                        _handleScaleChanged(index, scale),
                    onEdgeSwipe: _handleEdgeSwipe,
                  ),
                ),
              ),
              PositionedDirectional(
                top: 0,
                start: 0,
                end: 0,
                child: _GalleryToolbar(
                  currentIndex: _currentIndex,
                  imageCount: _images.length,
                  onBack: () => Navigator.of(context).maybePop(),
                  onEdit: _openCurrentImageEditor,
                ),
              ),
              if (_isLoadingOlder || _isLoadingNewer)
                const PositionedDirectional(
                  top: 0,
                  start: 0,
                  end: 0,
                  child: SafeArea(
                    bottom: false,
                    child: LinearProgressIndicator(minHeight: 2),
                  ),
                ),
              if (showDesktopControls) ...[
                _GalleryPageButton(
                  alignment: Alignment.centerLeft,
                  icon: Icons.chevron_left,
                  enabled:
                      _currentIndex > 0 ||
                      (!_hasReachedOldest && !_isLoadingOlder),
                  onPressed: _currentIndex > 0
                      ? () => _goToIndex(_currentIndex - 1)
                      : () => _loadOlderImages(openLoadedPage: true),
                ),
                _GalleryPageButton(
                  alignment: Alignment.centerRight,
                  icon: Icons.chevron_right,
                  enabled:
                      _currentIndex < _images.length - 1 ||
                      (!_hasReachedNewest && !_isLoadingNewer),
                  onPressed: _currentIndex < _images.length - 1
                      ? () => _goToIndex(_currentIndex + 1)
                      : () => _loadNewerImages(openLoadedPage: true),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _GalleryToolbar extends StatelessWidget {
  final int currentIndex;
  final int imageCount;
  final VoidCallback onBack;
  final VoidCallback onEdit;

  const _GalleryToolbar({
    required this.currentIndex,
    required this.imageCount,
    required this.onBack,
    required this.onEdit,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final foregroundColor = colorScheme.brightness == Brightness.dark
        ? colorScheme.onSurface
        : colorScheme.surface;
    final buttonStyle = IconButton.styleFrom(
      foregroundColor: foregroundColor,
      backgroundColor: colorScheme.scrim.withValues(alpha: 0.48),
    );

    return SafeArea(
      bottom: false,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(
          children: [
            IconButton(
              tooltip: context.l10n.galleryBack,
              style: buttonStyle,
              icon: const Icon(Icons.arrow_back),
              onPressed: onBack,
            ),
            Expanded(
              child: Center(
                child: Text(
                  '${currentIndex + 1} / $imageCount',
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    color: foregroundColor,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: context.l10n.edit,
              style: buttonStyle,
              icon: const Icon(Icons.edit_outlined),
              onPressed: onEdit,
            ),
            const SizedBox(width: 4),
            IconButton(
              tooltip: context.l10n.galleryShare,
              style: buttonStyle,
              icon: const Icon(Icons.ios_share_outlined),
              onPressed: () {},
            ),
          ],
        ),
      ),
    );
  }
}

class _GalleryPageButton extends StatelessWidget {
  final Alignment alignment;
  final IconData icon;
  final bool enabled;
  final VoidCallback onPressed;

  const _GalleryPageButton({
    required this.alignment,
    required this.icon,
    required this.enabled,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Align(
      alignment: alignment,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: IconButton.filledTonal(
            color: colorScheme.onSecondaryContainer,
            iconSize: 32,
            icon: Icon(icon),
            onPressed: enabled ? onPressed : null,
          ),
        ),
      ),
    );
  }
}

class _GalleryImageView extends StatefulWidget {
  final String roomId;
  final _GalleryImageItem image;
  final int targetWidth;
  final int targetHeight;
  final bool isActive;
  final ValueChanged<double> onScaleChanged;
  final bool Function(_GalleryEdgeDirection direction) onEdgeSwipe;

  const _GalleryImageView({
    required this.roomId,
    required this.image,
    required this.targetWidth,
    required this.targetHeight,
    required this.isActive,
    required this.onScaleChanged,
    required this.onEdgeSwipe,
  });

  @override
  State<_GalleryImageView> createState() => _GalleryImageViewState();
}

class _GalleryImageViewState extends State<_GalleryImageView> {
  static const double _maxScale = 5;
  static const double _edgeSwipeDistance = 72;
  static const double _edgeTolerance = 8;
  static final _MessageImageRepository _repository =
      _MessageImageRepository.instance;

  final TransformationController _transformationController =
      TransformationController();

  _MessageImageSubscription? _subscription;
  Timer? _retryTimer;
  String? _activeKey;
  Uint8List? _bytes;
  bool _isUnavailable = false;
  bool _edgeNavigationInProgress = false;
  double _edgeDragDistance = 0;

  @override
  void initState() {
    super.initState();
    _transformationController.addListener(_handleTransformChanged);
    _syncImageRequest();
  }

  @override
  void didUpdateWidget(covariant _GalleryImageView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId ||
        oldWidget.image.imageSource != widget.image.imageSource ||
        oldWidget.image.imageThumbnailSource !=
            widget.image.imageThumbnailSource ||
        oldWidget.targetWidth != widget.targetWidth ||
        oldWidget.targetHeight != widget.targetHeight) {
      _syncImageRequest();
    }
    if (!oldWidget.isActive && widget.isActive) {
      _resetZoom();
    }
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    _subscription?.cancel();
    _transformationController.removeListener(_handleTransformChanged);
    _transformationController.dispose();
    super.dispose();
  }

  void _syncImageRequest() {
    final key = _repository.buildKey(widget.roomId, widget.image.imageSource);
    if (_activeKey != key) {
      _subscription?.cancel();
      _activeKey = key;
      _subscription = _repository.watch(key, _handleImageChanged);
      _resetZoom();
    }

    final targetLongSide = widget.targetWidth > widget.targetHeight
        ? widget.targetWidth
        : widget.targetHeight;
    _bytes = _repository.bestAvailableBytesFor(key);
    _isUnavailable = _repository.isUnavailable(key);
    if (_repository.cachedBytesFor(key, minLongSide: targetLongSide) == null) {
      _repository.request(
        roomId: widget.roomId,
        imageSource: widget.image.imageSource,
        imageThumbnailSource: widget.image.imageThumbnailSource,
        width: widget.targetWidth,
        height: widget.targetHeight,
      );
    }
    if (_bytes == null) {
      _scheduleRetry();
    } else {
      _retryTimer?.cancel();
    }
  }

  void _scheduleRetry() {
    if (_retryTimer?.isActive ?? false) {
      return;
    }

    _retryTimer = Timer(_MessageImageRepository.retryDelay, () {
      if (mounted) {
        setState(_syncImageRequest);
      }
    });
  }

  void _handleImageChanged() {
    if (!mounted) {
      return;
    }

    setState(_syncImageRequest);
  }

  void _handleTransformChanged() {
    if (!widget.isActive) {
      return;
    }

    widget.onScaleChanged(_currentScale);
  }

  double get _currentScale {
    return _transformationController.value.getMaxScaleOnAxis();
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (!widget.isActive ||
        _edgeNavigationInProgress ||
        _currentScale <= 1.01 ||
        event.delta.dx.abs() <= event.delta.dy.abs()) {
      _edgeDragDistance = 0;
      return;
    }

    final direction = event.delta.dx > 0
        ? _GalleryEdgeDirection.previous
        : _GalleryEdgeDirection.next;
    if (!_isAtHorizontalEdge(direction)) {
      _edgeDragDistance = 0;
      return;
    }

    _edgeDragDistance += event.delta.dx;
    if (_edgeDragDistance.abs() < _edgeSwipeDistance) {
      return;
    }

    _resetZoom();
    _edgeNavigationInProgress = widget.onEdgeSwipe(direction);
    if (!_edgeNavigationInProgress) {
      _edgeDragDistance = 0;
    }
  }

  void _handleInteractionEnd(ScaleEndDetails details) {
    _edgeDragDistance = 0;
    _edgeNavigationInProgress = false;
    if (_currentScale <= 1.01) {
      _resetZoom();
    }
  }

  bool _isAtHorizontalEdge(_GalleryEdgeDirection direction) {
    final renderObject = context.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) {
      return false;
    }

    final size = renderObject.size;
    final matrix = _transformationController.value;
    final transformedLeft = MatrixUtils.transformPoint(matrix, Offset.zero).dx;
    final transformedRight = MatrixUtils.transformPoint(
      matrix,
      Offset(size.width, 0),
    ).dx;

    return switch (direction) {
      _GalleryEdgeDirection.previous => transformedLeft >= -_edgeTolerance,
      _GalleryEdgeDirection.next =>
        transformedRight <= size.width + _edgeTolerance,
    };
  }

  void _resetZoom() {
    _edgeDragDistance = 0;
    _edgeNavigationInProgress = false;
    _transformationController.value = Matrix4.identity();
  }

  Widget _buildPlaceholder(Color foregroundColor) {
    final statusIcon = Icon(
      _isUnavailable ? Icons.broken_image_outlined : Icons.image_outlined,
      size: 48,
      color: foregroundColor,
    );
    final blurhash = widget.image.imageBlurhash;
    final width = widget.image.imageWidth;
    final height = widget.image.imageHeight;
    if (blurhash == null ||
        width == null ||
        height == null ||
        width <= 0 ||
        height <= 0) {
      return statusIcon;
    }
    return AspectRatio(
      aspectRatio: width / height,
      child: Stack(
        fit: StackFit.expand,
        children: [
          BlurhashPlaceholder(blurhash: blurhash, fallback: statusIcon),
          if (_isUnavailable) Center(child: statusIcon),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final foregroundColor = colorScheme.brightness == Brightness.dark
        ? colorScheme.onSurface
        : colorScheme.surface;
    final bytes = _bytes;

    return Listener(
      onPointerMove: _handlePointerMove,
      onPointerUp: (_) {
        _edgeDragDistance = 0;
        _edgeNavigationInProgress = false;
      },
      onPointerCancel: (_) {
        _edgeDragDistance = 0;
        _edgeNavigationInProgress = false;
      },
      child: Center(
        child: bytes == null
            ? _buildPlaceholder(foregroundColor)
            : InteractiveViewer(
                transformationController: _transformationController,
                minScale: 1,
                maxScale: _maxScale,
                boundaryMargin: EdgeInsets.zero,
                trackpadScrollCausesScale: true,
                onInteractionEnd: _handleInteractionEnd,
                child: SizedBox.expand(
                  child: Image.memory(
                    bytes,
                    fit: BoxFit.contain,
                    gaplessPlayback: true,
                    errorBuilder: (context, error, stackTrace) => Icon(
                      Icons.broken_image_outlined,
                      size: 48,
                      color: foregroundColor,
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}
