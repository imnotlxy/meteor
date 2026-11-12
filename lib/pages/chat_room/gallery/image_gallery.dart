/// The full screen image gallery of a chat and the editor that crops, rotates
/// and draws on an image before it is sent or saved.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:file_selector/file_selector.dart' as file_selector;
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/media_preview_policy.dart';
import 'package:meteor/widgets/media_preview_gate.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/pages/chat_room/history_pagination_backoff.dart';
import 'package:meteor/pages/chat_room/image_mosaic.dart';
import 'package:meteor/pages/chat_room/media/file_download.dart';
import 'package:meteor/services/file_downloads.dart';
import 'package:meteor/services/keyed_listeners.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/theme/content_colors.dart';
import 'package:meteor/widgets/blurhash_placeholder.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor_media/meteor_media.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/theme/motion.dart';

part 'image_editor.dart';

enum _GalleryEdgeDirection { previous, next }

/// Fetches gallery images older or newer than [anchorMessageId], oldest
/// first. Throws [HubException] on failure.
typedef GalleryPageLoader = Future<RoomMediaPage> Function({
  required String anchorMessageId,
  required RoomMediaPageDirection direction,
});

/// What is known about the room's media past one end of the gallery.
class _GalleryEnd {
  final RoomMediaPageDirection direction;

  /// A swipe past the edge asks for the next page on every drag update, so
  /// failed pages hold such loads back; the page buttons still load at once.
  final HistoryPaginationBackoff backoff = HistoryPaginationBackoff();
  bool isLoading = false;
  bool isReached = false;

  _GalleryEnd(this.direction);

  bool get canLoad => !isLoading && !isReached;
}

class GalleryImageItem {
  final String messageId;
  final String imageSource;
  final String? imageThumbnailSource;
  final String? imageBlurhash;
  final int? imageWidth;
  final int? imageHeight;

  /// What saving the image names the file, and what it says of itself.
  final String? imageFileName;
  final String? imageMimeType;
  final int? imageSize;
  final DateTime timestamp;
  final bool isSpoiler;
  final bool isOwn;

  const GalleryImageItem({
    required this.messageId,
    required this.imageSource,
    required this.imageThumbnailSource,
    required this.imageBlurhash,
    required this.imageWidth,
    required this.imageHeight,
    this.imageFileName,
    this.imageMimeType,
    this.imageSize,
    required this.timestamp,
    this.isSpoiler = false,
    this.isOwn = false,
  });

  factory GalleryImageItem.ofImage(
    ChatMessage message,
    ChatImage image, {
    required bool isSpoiler,
  }) {
    return GalleryImageItem(
      messageId: message.id,
      imageSource: image.source,
      imageThumbnailSource: image.thumbnailSource,
      imageBlurhash: image.blurhash,
      imageWidth: image.width,
      imageHeight: image.height,
      imageFileName: image.fileName,
      imageMimeType: image.mimeType,
      imageSize: image.size,
      timestamp: message.timestamp,
      isSpoiler: isSpoiler,
      isOwn: message.isMe,
    );
  }

  factory GalleryImageItem.fromData(RoomMediaItem data) {
    return GalleryImageItem(
      messageId: data.messageId,
      imageSource: data.imageSource,
      imageThumbnailSource: data.imageThumbnailSource,
      imageBlurhash: data.imageBlurhash,
      imageWidth: data.imageWidth,
      imageHeight: data.imageHeight,
      imageFileName: data.imageFileName,
      imageMimeType: data.imageMimeType,
      imageSize: data.imageSize,
      timestamp: data.timestamp,
      isSpoiler: data.isSpoiler,
      isOwn: data.isMe,
    );
  }
}

/// Gallery over `mxc://test/0` … `mxc://test/<imageCount - 1>`; tests seed
/// [MessageImageRepository] with the bytes for those sources.
@visibleForTesting
Widget imageGalleryForTesting({
  required String roomId,
  required int imageCount,
  int initialIndex = 0,
  Future<RoomMediaPage> Function({
    required String anchorMessageId,
    required RoomMediaPageDirection direction,
  })?
  loadPage,
}) {
  return ImageGalleryPage(
    roomId: roomId,
    loadPage: loadPage,
    images: [
      for (var i = 0; i < imageCount; i++)
        GalleryImageItem(
          messageId: '$i',
          imageSource: 'mxc://test/$i',
          imageThumbnailSource: null,
          imageBlurhash: null,
          imageWidth: null,
          imageHeight: null,
          timestamp: DateTime(2026),
        ),
    ],
    initialIndex: initialIndex,
    onSaveEditedImage: (_) async {},
  );
}

class ImageGalleryPage extends StatefulWidget {
  final String roomId;
  final List<GalleryImageItem> images;
  final int initialIndex;
  final Future<void> Function(Uint8List bytes) onSaveEditedImage;

  /// Pages beyond [images]; defaults to the open room timeline.
  final GalleryPageLoader? loadPage;

  const ImageGalleryPage({
    super.key,
    required this.roomId,
    required this.images,
    required this.initialIndex,
    required this.onSaveEditedImage,
    this.loadPage,
  });

  @override
  State<ImageGalleryPage> createState() => _ImageGalleryPageState();
}

class _ImageGalleryPageState extends State<ImageGalleryPage> {
  static const int _mediaPageSize = 40;
  static final MessageImageRepository _imageRepository =
      MessageImageRepository.instance;

  late final PageController _pageController;
  late final FocusNode _focusNode;
  late List<GalleryImageItem> _images;
  late int _currentIndex;
  Drag? _pageDrag;
  VelocityTracker? _pageDragVelocity;
  final _GalleryEnd _oldest = _GalleryEnd(RoomMediaPageDirection.older);
  final _GalleryEnd _newest = _GalleryEnd(RoomMediaPageDirection.newer);
  late final StreamSubscription<SyncStatus> _syncRecovery;

  @override
  void initState() {
    super.initState();
    _images = widget.images;
    _currentIndex = widget.initialIndex.clamp(0, _images.length - 1);
    _pageController = PageController(initialPage: _currentIndex);
    _focusNode = FocusNode();
    _syncRecovery = resetBackoffsOnSyncRecovery([
      _oldest.backoff,
      _newest.backoff,
    ]);
  }

  @override
  void dispose() {
    unawaited(_syncRecovery.cancel());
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
    });
  }

  void _handlePageDragUpdate(DragUpdateDetails details) {
    if (!_pageController.hasClients) {
      return;
    }

    final position = _pageController.position;
    // Scrollables ignore pointers on their children while a touch drag or
    // its settle animation runs, which would hide a joining pinch finger, or
    // the next swipe, from the pages. Trackpad drags keep pointers flowing.
    _pageDrag ??= position.drag(
      DragStartDetails(
        globalPosition: details.globalPosition,
        kind: PointerDeviceKind.trackpad,
      ),
      () => _pageDrag = null,
    );
    _pageDrag!.update(details);
    final timeStamp = details.sourceTimeStamp;
    if (timeStamp != null) {
      (_pageDragVelocity ??= VelocityTracker.withKind(
        PointerDeviceKind.touch,
      )).addPosition(timeStamp, details.globalPosition);
    }

    if (position.pixels < position.minScrollExtent) {
      _loadPastEdge(_oldest);
    } else if (position.pixels > position.maxScrollExtent) {
      _loadPastEdge(_newest);
    }
  }

  /// Ends a forwarded swipe with the same fling rules as [PageView]'s own
  /// drag recognizer, or settles on the nearest page when [allowFling] is
  /// false.
  void _handlePageDragEnd({required bool allowFling}) {
    final estimate = _pageDragVelocity?.getVelocityEstimate();
    _pageDragVelocity = null;
    final drag = _pageDrag;
    if (drag == null) {
      return;
    }

    final physics = _pageController.position.physics;
    final isFling =
        allowFling &&
        estimate != null &&
        estimate.pixelsPerSecond.dx.abs() > physics.minFlingVelocity &&
        estimate.offset.dx.abs() > physics.minFlingDistance;
    final velocity = isFling
        ? estimate.pixelsPerSecond.dx.clamp(
            -physics.maxFlingVelocity,
            physics.maxFlingVelocity,
          )
        : 0.0;
    drag.end(
      DragEndDetails(
        velocity: Velocity(pixelsPerSecond: Offset(velocity, 0)),
        primaryVelocity: velocity,
      ),
    );
  }

  void _goToIndex(int index) {
    if (index < 0 || index >= _images.length || index == _currentIndex) {
      return;
    }

    final motion = Motion.of(context);
    // Scroll positions refuse to animate over no time.
    if (motion.isReduced) {
      _pageController.jumpToPage(index);
      return;
    }
    _pageController.animateToPage(
      index,
      duration: motion.short4,
      curve: Motion.inPlace,
    );
  }

  void _loadPastEdge(_GalleryEnd end) {
    if (end.backoff.allowsAutomaticLoad) {
      _loadImages(end);
    }
  }

  Future<void> _loadImages(_GalleryEnd end) async {
    if (!end.canLoad || _images.isEmpty) {
      return;
    }

    setState(() => end.isLoading = true);
    final page = await _fetchMediaPage(end);
    if (!mounted) {
      return;
    }
    if (page == null) {
      setState(() => end.isLoading = false);
      return;
    }
    _showLoadedPage(end, page);
  }

  /// Fetches the page past [end], or returns `null` after recording the
  /// failure in its backoff.
  ///
  /// An anchor the room's timeline does not show, e.g. an image of a focused
  /// timeline, fails as not found. That is no end of the room: the timeline
  /// may show it once it has paginated that far, so it is retried like any
  /// other failure.
  Future<RoomMediaPage?> _fetchMediaPage(_GalleryEnd end) async {
    final loadPage = widget.loadPage ?? _loadTimelinePage;
    final anchor = switch (end.direction) {
      RoomMediaPageDirection.older => _images.first,
      RoomMediaPageDirection.newer => _images.last,
    };
    try {
      final page = await loadPage(
        anchorMessageId: anchor.messageId,
        direction: end.direction,
      );
      end.backoff.reset();
      return page;
    } on HubException {
      end.backoff.recordFailure();
      return null;
    }
  }

  Future<RoomMediaPage> _loadTimelinePage({
    required String anchorMessageId,
    required RoomMediaPageDirection direction,
  }) => Hub.roomMediaPage(
    roomId: widget.roomId,
    anchorMessageId: anchorMessageId,
    direction: direction,
    limit: _mediaPageSize,
  );

  /// Moves on to the image next to the one the page was loaded from.
  void _showLoadedPage(_GalleryEnd end, RoomMediaPage response) {
    final newItems = _deduplicateMediaItems(
      response.items.map(GalleryImageItem.fromData),
    ).toList(growable: false);
    final (images, targetIndex) = switch (end.direction) {
      RoomMediaPageDirection.older => (
        [...newItems, ..._images],
        newItems.length - 1,
      ),
      RoomMediaPageDirection.newer => (
        [..._images, ...newItems],
        _images.length,
      ),
    };

    setState(() {
      end.isLoading = false;
      end.isReached = response.reachedBoundary;
      if (newItems.isNotEmpty) {
        _images = images;
        _currentIndex = targetIndex;
      }
    });
    if (newItems.isNotEmpty) {
      _jumpGalleryToIndex(targetIndex);
    }
  }

  Iterable<GalleryImageItem> _deduplicateMediaItems(
    Iterable<GalleryImageItem> items,
  ) {
    final existingIds = _images.map((image) => image.messageId).toSet();
    return items.where(
      (image) =>
          !isMediaSpoilerHidden(
            messageId: image.messageId,
            isSpoiler: image.isSpoiler,
          ) &&
          !isMediaPreviewHidden(
            roomId: widget.roomId,
            messageId: image.messageId,
            isOwn: image.isOwn,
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

  bool get _isCurrentHidden {
    if (_currentIndex < 0 || _currentIndex >= _images.length) {
      return false;
    }
    final image = _images[_currentIndex];
    return isMediaPreviewHidden(
      roomId: widget.roomId,
      messageId: image.messageId,
      isOwn: image.isOwn,
    );
  }

  Future<void> _openCurrentImageEditor() async {
    if (_images.isEmpty ||
        _currentIndex < 0 ||
        _currentIndex >= _images.length ||
        _isCurrentHidden) {
      return;
    }

    final image = _images[_currentIndex];
    final key = _imageRepository.buildKey(widget.roomId, image.imageSource);
    // The timeline's thumbnail may already be showing, but editing it would
    // save a downscaled copy.
    final bytes = _imageRepository.cachedBytesFor(key, original: true);
    if (bytes == null) {
      final viewportSize = MediaQuery.sizeOf(context);
      final devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
      _imageRepository.request(
        roomId: widget.roomId,
        imageSource: image.imageSource,
        imageThumbnailSource: image.imageThumbnailSource,
        width: (viewportSize.width * devicePixelRatio).ceil(),
        height: (viewportSize.height * devicePixelRatio).ceil(),
        original: true,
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
    final result = await Navigator.of(context).push<ImageEditorResult>(
      MaterialPageRoute(
        builder: (context) => ImageEditorPage(
          bytes: editorBytes,
          entryPoint: ImageEditorEntryPoint.gallery,
        ),
      ),
    );
    if (!mounted || result == null || result.action != ImageEditorAction.save) {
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
              PageView.builder(
                controller: _pageController,
                // PageView's own drag recognizer would win the gesture arena
                // as soon as the first finger slides, starving the pinch of
                // the second finger. The pages own every touch instead and
                // forward one-finger swipes through [_handlePageDragUpdate].
                physics: const NeverScrollableScrollPhysics(
                  parent: BouncingScrollPhysics(),
                ),
                itemCount: _images.length,
                onPageChanged: _handlePageChanged,
                // Settings that change while the gallery is open hide what
                // they now hide, before it is fetched.
                itemBuilder: (context, index) => LayoutBuilder(
                  builder: (context, constraints) => MediaPreviewGate(
                    roomId: widget.roomId,
                    messageId: _images[index].messageId,
                    isOwn: _images[index].isOwn,
                    kind: HiddenMediaKind.image,
                    width: constraints.maxWidth,
                    height: constraints.maxHeight,
                    builder: (context) => _GalleryImageView(
                      roomId: widget.roomId,
                      image: _images[index],
                      targetWidth: targetWidth,
                      targetHeight: targetHeight,
                      onPageDragUpdate: _handlePageDragUpdate,
                      onPageDragEnd: _handlePageDragEnd,
                    ),
                  ),
                ),
              ),
              PositionedDirectional(
                top: 0,
                start: 0,
                end: 0,
                child: ListenableBuilder(
                  listenable: MediaPreviewPolicy.instance,
                  builder: (context, _) => _GalleryToolbar(
                    currentIndex: _currentIndex,
                    imageCount: _images.length,
                    onBack: () => Navigator.of(context).maybePop(),
                    onEdit: _isCurrentHidden ? null : _openCurrentImageEditor,
                  ),
                ),
              ),
              if (_oldest.isLoading || _newest.isLoading)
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
                  enabled: _currentIndex > 0 || _oldest.canLoad,
                  onPressed: _currentIndex > 0
                      ? () => _goToIndex(_currentIndex - 1)
                      : () => _loadImages(_oldest),
                ),
                _GalleryPageButton(
                  alignment: Alignment.centerRight,
                  icon: Icons.chevron_right,
                  enabled:
                      _currentIndex < _images.length - 1 || _newest.canLoad,
                  onPressed: _currentIndex < _images.length - 1
                      ? () => _goToIndex(_currentIndex + 1)
                      : () => _loadImages(_newest),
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

  /// Null while the current image is hidden, as editing fetches it whole.
  final VoidCallback? onEdit;

  const _GalleryToolbar({
    required this.currentIndex,
    required this.imageCount,
    required this.onBack,
    required this.onEdit,
  });

  @override
  Widget build(BuildContext context) {
    final scrims = ScrimColors.of(context);
    final foregroundColor = scrims.onScrim;
    final buttonStyle = IconButton.styleFrom(
      foregroundColor: foregroundColor,
      backgroundColor: scrims.strong,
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
  final GalleryImageItem image;
  final int targetWidth;
  final int targetHeight;
  final GestureDragUpdateCallback onPageDragUpdate;
  final void Function({required bool allowFling}) onPageDragEnd;

  const _GalleryImageView({
    required this.roomId,
    required this.image,
    required this.targetWidth,
    required this.targetHeight,
    required this.onPageDragUpdate,
    required this.onPageDragEnd,
  });

  @override
  State<_GalleryImageView> createState() => _GalleryImageViewState();
}

/// One zoomable gallery page. It is the only touch gesture owner in the
/// gallery, so it decides per gesture whether a single finger pans the image
/// or swipes the page, and hands page swipes to the gallery's [PageView].
class _GalleryImageViewState extends State<_GalleryImageView>
    with SingleTickerProviderStateMixin {
  static const double _maxScale = 5;
  static const double _doubleTapScale = 2.5;
  static const double _zoomedScale = 1.01;
  static const double _edgeTolerance = 8;
  static final MessageImageRepository _repository =
      MessageImageRepository.instance;

  final TransformationController _transformationController =
      TransformationController();
  late final AnimationController _zoomAnimationController;
  Animation<Matrix4>? _zoomAnimation;

  KeyedSubscription? _subscription;
  String? _activeKey;
  Uint8List? _bytes;
  bool _isUnavailable = false;
  bool _isTooLarge = false;
  final Set<int> _touchingPointers = {};
  Offset? _singlePointerDownPosition;
  bool _mayTurnPage = false;
  bool _isTurningPage = false;
  double _edgePullDistance = 0;
  Offset _doubleTapPosition = Offset.zero;

  @override
  void initState() {
    super.initState();
    _zoomAnimationController = AnimationController(vsync: this)
      ..addListener(_applyZoomAnimation);
    _syncImageRequest();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.of(context).isReduced && _zoomAnimationController.isAnimating) {
      _zoomAnimationController.value = 1;
    }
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
  }

  @override
  void dispose() {
    _subscription?.cancel();
    _zoomAnimationController.dispose();
    _transformationController.dispose();
    super.dispose();
  }

  void _syncImageRequest() {
    final key = _repository.buildKey(widget.roomId, widget.image.imageSource);
    // Opening an image is the user asking for it, so it retries even after
    // a failure or a copy that did not decode; later changes only retry once
    // the cache allows it again.
    final isNewImage = _activeKey != key;
    if (isNewImage) {
      _subscription?.cancel();
      _activeKey = key;
      _subscription = _repository.watch(key, _handleImageChanged);
      _resetZoom();
    }

    _bytes = _repository.bestAvailableBytesFor(key);
    // Server thumbnails top out well below screen size and drop animation
    // frames, so the viewer shows the timeline's copy only until the original
    // arrives.
    if (isNewImage || _repository.cachedBytesFor(key, original: true) == null) {
      _repository.request(
        roomId: widget.roomId,
        imageSource: widget.image.imageSource,
        imageThumbnailSource: widget.image.imageThumbnailSource,
        width: widget.targetWidth,
        height: widget.targetHeight,
        original: true,
        retryIfFailed: isNewImage,
      );
    }
    _isUnavailable = _repository.isUnavailable(key);
    _isTooLarge = _repository.isTooLarge(key);
  }

  void _handleImageChanged() {
    if (!mounted) {
      return;
    }

    setState(_syncImageRequest);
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

  double get _currentScale {
    return _transformationController.value.getMaxScaleOnAxis();
  }

  void _handlePointerDown(PointerDownEvent event) {
    _touchingPointers.add(event.pointer);
    _singlePointerDownPosition = _touchingPointers.length == 1
        ? event.position
        : null;
  }

  void _handlePointerUpOrCancel(PointerEvent event) {
    _touchingPointers.remove(event.pointer);
    if (_touchingPointers.isEmpty) {
      _singlePointerDownPosition = null;
    }
  }

  void _handleInteractionStart(ScaleStartDetails details) {
    _zoomAnimationController.stop();
    _edgePullDistance = 0;
    // A finger left over from a pinch never turns the page; only a fresh
    // single-finger gesture from a device the app scrolls with does.
    _mayTurnPage =
        details.pointerCount == 1 &&
        _singlePointerDownPosition != null &&
        ScrollConfiguration.of(context).dragDevices.contains(details.kind);
  }

  void _handleInteractionUpdate(ScaleUpdateDetails details) {
    if (_isTurningPage) {
      if (details.pointerCount == 1) {
        _forwardPageDrag(details);
      } else {
        _stopTurningPage(allowFling: false);
      }
      return;
    }
    if (!_mayTurnPage || details.pointerCount != 1) {
      return;
    }

    if (_currentScale > _zoomedScale) {
      _updateEdgePull(details);
      return;
    }

    final downPosition = _singlePointerDownPosition;
    if (downPosition == null) {
      _mayTurnPage = false;
      return;
    }
    final travelled = details.focalPoint - downPosition;
    if (travelled.distance < kTouchSlop) {
      return;
    }
    _mayTurnPage = false;
    if (travelled.dx.abs() > travelled.dy.abs()) {
      _startTurningPage(details);
    }
  }

  void _updateEdgePull(ScaleUpdateDetails details) {
    final delta = details.focalPointDelta;
    final direction = delta.dx > 0
        ? _GalleryEdgeDirection.previous
        : _GalleryEdgeDirection.next;
    if (delta.dx.abs() <= delta.dy.abs() || !_isAtHorizontalEdge(direction)) {
      _edgePullDistance = 0;
      return;
    }

    _edgePullDistance += delta.dx;
    if (_edgePullDistance.abs() > kTouchSlop) {
      _startTurningPage(details);
    }
  }

  void _startTurningPage(ScaleUpdateDetails details) {
    setState(() {
      _isTurningPage = true;
    });
    _forwardPageDrag(details);
  }

  void _forwardPageDrag(ScaleUpdateDetails details) {
    final dx = details.focalPointDelta.dx;
    widget.onPageDragUpdate(
      DragUpdateDetails(
        globalPosition: details.focalPoint,
        localPosition: details.localFocalPoint,
        delta: Offset(dx, 0),
        primaryDelta: dx,
        sourceTimeStamp: details.sourceTimeStamp,
      ),
    );
  }

  void _stopTurningPage({required bool allowFling}) {
    widget.onPageDragEnd(allowFling: allowFling);
    setState(() {
      _isTurningPage = false;
    });
  }

  void _handleInteractionEnd(ScaleEndDetails details) {
    _mayTurnPage = false;
    if (_isTurningPage) {
      // A finger joining mid-swipe ends the swipe too; settle on the nearest
      // page instead of flinging away from the image about to be pinched.
      _stopTurningPage(allowFling: details.pointerCount == 0);
    }
    if (_currentScale <= _zoomedScale) {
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

  void _handleDoubleTap() {
    final scale = _doubleTapScale;
    final focus = _doubleTapPosition;
    final target = _currentScale > _zoomedScale
        ? Matrix4.identity()
        : (Matrix4.diagonal3Values(scale, scale, 1)..setTranslationRaw(
            -focus.dx * (scale - 1),
            -focus.dy * (scale - 1),
            0,
          ));
    _zoomAnimation =
        Matrix4Tween(
          begin: _transformationController.value,
          end: target,
        ).animate(
          CurvedAnimation(
            parent: _zoomAnimationController,
            curve: Motion.inPlace,
          ),
        );
    _zoomAnimationController
      ..duration = Motion.of(context).short4
      ..forward(from: 0);
  }

  void _applyZoomAnimation() {
    final animation = _zoomAnimation;
    if (animation != null) {
      _transformationController.value = animation.value;
    }
  }

  void _resetZoom() {
    _zoomAnimationController.stop();
    _edgePullDistance = 0;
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
    final foregroundColor = ScrimColors.of(context).onScrim;
    final bytes = _bytes;

    final view = Listener(
      onPointerDown: _handlePointerDown,
      onPointerUp: _handlePointerUpOrCancel,
      onPointerCancel: _handlePointerUpOrCancel,
      child: GestureDetector(
        onDoubleTapDown: bytes == null
            ? null
            : (details) => _doubleTapPosition = details.localPosition,
        onDoubleTap: bytes == null ? null : _handleDoubleTap,
        child: InteractiveViewer(
          transformationController: _transformationController,
          minScale: 1,
          maxScale: _maxScale,
          boundaryMargin: EdgeInsets.zero,
          panEnabled: !_isTurningPage,
          scaleEnabled: bytes != null,
          trackpadScrollCausesScale: true,
          onInteractionStart: _handleInteractionStart,
          onInteractionUpdate: _handleInteractionUpdate,
          onInteractionEnd: _handleInteractionEnd,
          child: SizedBox.expand(
            child: bytes == null
                ? Center(child: _buildPlaceholder(foregroundColor))
                : Image.memory(
                    bytes,
                    fit: BoxFit.contain,
                    gaplessPlayback: true,
                    errorBuilder: (context, error, stackTrace) {
                      _reportUndecodable(bytes);
                      return Icon(
                        Icons.broken_image_outlined,
                        size: 48,
                        color: foregroundColor,
                      );
                    },
                  ),
          ),
        ),
      ),
    );
    if (!_isTooLarge) {
      return view;
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        view,
        _OriginalTooLargeNotice(roomId: widget.roomId, image: widget.image),
      ],
    );
  }
}

/// Stands in for an original too large to load, which can still be saved:
/// saving streams it to disk rather than through memory.
class _OriginalTooLargeNotice extends StatelessWidget {
  final String roomId;
  final GalleryImageItem image;

  const _OriginalTooLargeNotice({required this.roomId, required this.image});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final scrims = ScrimColors.of(context);
    final textStyle = Theme.of(context).textTheme.bodyMedium
        ?.copyWith(color: scrims.onScrim);
    final download = FileDownloads.instance.of(
      roomId: roomId,
      source: image.imageSource,
      fileName: imageSaveFileName(
        fileName: image.imageFileName,
        mimeType: image.imageMimeType,
      ),
      mimeType: image.imageMimeType,
      declaredSize: image.imageSize,
    );
    return Align(
      alignment: Alignment.bottomCenter,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: scrims.strong,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(16, 8, 8, 8),
                child: ListenableBuilder(
                  listenable: download,
                  builder: (context, _) {
                    final status = fileDownloadStatusLabel(l10n, download);
                    return Row(
                      children: [
                        Expanded(
                          child: Text(
                            status ?? l10n.galleryImageTooLarge,
                            style: textStyle,
                          ),
                        ),
                        FileDownloadAction(
                          download: download,
                          color: scrims.onScrim,
                          onStart: () => unawaited(
                            download.start(confirmButtonText: l10n.save),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Saves an image edited in the gallery: to the photo library on mobile, to a
/// file the user picks on desktop.
Future<void> saveEditedGalleryImage(
  BuildContext context,
  Uint8List bytes,
) async {
  if (_shouldSaveEditedImageToFile) {
    await _saveEditedImageToFile(context, bytes);
    return;
  }

  try {
    await SystemGallery.savePng(bytes);
    if (!context.mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(context.l10n.chatRoomSavedToGallery)),
    );
  } on GallerySaveException catch (error) {
    if (!context.mounted) {
      return;
    }
    showErrorSnackBar(
      context,
      context.l10n.chatRoomSaveImageFailed,
      details: error.message ?? error.error.name,
      kind: ErrorVisibility.essential,
    );
  } catch (error) {
    if (!context.mounted) {
      return;
    }
    showErrorSnackBar(
      context,
      context.l10n.chatRoomSaveImageFailed,
      details: '$error',
      kind: ErrorVisibility.essential,
    );
  }
}

bool get _shouldSaveEditedImageToFile {
  if (kIsWeb) {
    return false;
  }

  return isDesktopPlatform(defaultTargetPlatform);
}

Future<void> _saveEditedImageToFile(
  BuildContext context,
  Uint8List bytes,
) async {
  try {
    final l10n = context.l10n;
    final location = await file_selector.getSaveLocation(
      acceptedTypeGroups: <file_selector.XTypeGroup>[
        file_selector.XTypeGroup(
          label: l10n.chatRoomPngImageFileType,
          extensions: const <String>['png'],
          mimeTypes: const <String>['image/png'],
          uniformTypeIdentifiers: const <String>['public.png'],
        ),
      ],
      suggestedName: _defaultEditedImageSaveName(),
      confirmButtonText: l10n.save,
      canCreateDirectories: true,
    );
    if (location == null) {
      return;
    }

    final path = _ensurePngFileExtension(location.path);
    final image = file_selector.XFile.fromData(
      bytes,
      mimeType: 'image/png',
      name: _fileNameFromPath(path),
    );
    await image.saveTo(path);
    if (!context.mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(context.l10n.chatRoomSavedToPath(path))),
    );
  } catch (error) {
    if (!context.mounted) {
      return;
    }
    showErrorSnackBar(
      context,
      context.l10n.chatRoomSaveImageFailed,
      details: '$error',
      kind: ErrorVisibility.essential,
    );
  }
}

String _defaultEditedImageSaveName() {
  return 'meteor_edited_${DateTime.now().millisecondsSinceEpoch}.png';
}

String _ensurePngFileExtension(String path) {
  return path.toLowerCase().endsWith('.png') ? path : '$path.png';
}

String _fileNameFromPath(String path) {
  final normalizedPath = path.replaceAll(r'\', '/');
  final slashIndex = normalizedPath.lastIndexOf('/');
  return slashIndex < 0
      ? normalizedPath
      : normalizedPath.substring(slashIndex + 1);
}
