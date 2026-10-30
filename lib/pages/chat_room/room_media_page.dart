part of 'chat_room_page.dart';

typedef RoomMediaHistoryLoader = Future<RoomMediaHistoryPage> Function({
  required String roomId,
  String? from,
  required int limit,
});

/// Grid of a room's images and videos, newest first and grouped by month.
/// It pages through the room's history on its own, so browsing old media
/// never back-paginates the chat's live timeline. Images open in the image
/// gallery, which keeps paging through this grid; videos download like video
/// messages do, since there is no video player yet.
class RoomMediaGridPage extends StatefulWidget {
  final String roomId;

  /// Replaceable so widget tests can run without Rust.
  final RoomMediaHistoryLoader loadHistory;

  const RoomMediaGridPage({
    super.key,
    required this.roomId,
    this.loadHistory = Hub.roomMediaHistory,
  });

  @override
  State<RoomMediaGridPage> createState() => _RoomMediaGridPageState();
}

class _RoomMediaGridPageState extends State<RoomMediaGridPage> {
  static const int _pageSize = 60;

  /// How close to the end of the grid the next page starts loading, so that
  /// fast scrolling rarely reaches the spinner.
  static const double _loadMoreExtent = 800;
  static const double _tileMaxExtent = 132;
  static const double _tileSpacing = 3;

  final ScrollController _scrollController = ScrollController();
  final List<RoomMediaHistoryItem> _items = [];
  final Set<String> _eventIds = {};
  final Map<String, _MessageFileDownload> _videoDownloads = {};
  List<RoomMediaMonthGroup> _groups = const [];
  String? _nextToken;
  bool _reachedStart = false;
  bool _isLoading = true;
  HubException? _error;
  Future<void>? _pendingLoad;

  /// Bumped by pull-to-refresh so pages requested before it are dropped.
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_loadMore());
  }

  @override
  void dispose() {
    _scrollController.dispose();
    for (final download in _videoDownloads.values) {
      download.dispose();
    }
    super.dispose();
  }

  Future<void> _loadMore() {
    if (_reachedStart) {
      return Future<void>.value();
    }
    final pending = _pendingLoad;
    if (pending != null) {
      return pending;
    }
    late final Future<void> load;
    load = _fetchNextPage().whenComplete(() {
      if (identical(_pendingLoad, load)) {
        _pendingLoad = null;
      }
    });
    return _pendingLoad = load;
  }

  Future<void> _fetchNextPage() async {
    final generation = _generation;
    // The first page starts from initState, already marked as loading.
    if (!_isLoading || _error != null) {
      setState(() {
        _isLoading = true;
        _error = null;
      });
    }
    RoomMediaHistoryPage page;
    try {
      page = await widget.loadHistory(
        roomId: widget.roomId,
        from: _nextToken,
        limit: _pageSize,
      );
    } on HubException catch (error) {
      if (mounted && generation == _generation) {
        setState(() {
          _isLoading = false;
          _error = error;
        });
      }
      return;
    }
    if (!mounted || generation != _generation) {
      return;
    }
    setState(() {
      _isLoading = false;
      _items.addAll(page.items.where((item) => _eventIds.add(item.eventId)));
      _groups = groupRoomMediaByMonth(_items);
      _nextToken = page.nextToken;
      _reachedStart = page.nextToken == null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _fillViewport());
  }

  /// Keeps loading while the grid is too short to scroll, since no scroll
  /// event would ever ask for the next page then. Pages that held no media
  /// leave only a spinner without any scroll position at all, so those keep
  /// loading until media or the room's start turns up; each page waits for a
  /// frame, which keeps the UI responsive during a long scan.
  void _fillViewport() {
    if (!mounted) {
      return;
    }
    final needsMore = _items.isEmpty
        ? !_reachedStart && !_isLoading && _error == null
        : _scrollController.hasClients &&
              _shouldLoadMore(_scrollController.position);
    if (needsMore) {
      unawaited(_loadMore());
    }
  }

  bool _shouldLoadMore(ScrollMetrics metrics) {
    return !_reachedStart &&
        !_isLoading &&
        _error == null &&
        metrics.extentAfter < _loadMoreExtent;
  }

  bool _handleScrollNotification(ScrollNotification notification) {
    if (notification.depth == 0 && _shouldLoadMore(notification.metrics)) {
      unawaited(_loadMore());
    }
    return false;
  }

  Future<void> _refresh() async {
    setState(() {
      _generation++;
      _pendingLoad = null;
      _items.clear();
      _eventIds.clear();
      _groups = const [];
      _nextToken = null;
      _reachedStart = false;
    });
    await _loadMore();
  }

  void _retry() {
    setState(() => _error = null);
    unawaited(_loadMore());
  }

  bool _isGalleryImage(RoomMediaHistoryItem item) {
    return item.kind == RoomMediaKind.image &&
        !_isMediaSpoilerHidden(
          messageId: item.eventId,
          isSpoiler: item.isSpoiler,
        );
  }

  void _openItem(RoomMediaHistoryItem item) {
    switch (item.kind) {
      case RoomMediaKind.image:
        _openGallery(item);
      case RoomMediaKind.video:
        _downloadVideo(item);
    }
  }

  /// Downloads are kept per video rather than per tile, so their progress
  /// survives the tile scrolling out of view.
  void _downloadVideo(RoomMediaHistoryItem item) {
    var download = _videoDownloads[item.eventId];
    if (download == null) {
      download = _MessageFileDownload(
        roomId: widget.roomId,
        source: item.source,
        fileName: item.fileName,
        mimeType: item.mimeType,
      );
      setState(() => _videoDownloads[item.eventId] = download!);
    }
    unawaited(download.start(context));
  }

  void _openGallery(RoomMediaHistoryItem item) {
    final images = _items.reversed
        .where(_isGalleryImage)
        .map((image) => _GalleryImageItem.fromData(image.toGalleryItem()))
        .toList(growable: false);
    final initialIndex = images.indexWhere(
      (image) => image.messageId == item.eventId,
    );
    if (initialIndex < 0) {
      return;
    }
    var isGalleryOpen = true;
    unawaited(
      Navigator.of(context)
          .push(
            MaterialPageRoute<void>(
              builder: (context) => _ImageGalleryPage(
                roomId: widget.roomId,
                images: images,
                initialIndex: initialIndex,
                onSaveEditedImage: (bytes) =>
                    _saveEditedGalleryImage(context, bytes),
                loadPage: ({required anchorMessageId, required direction}) =>
                    _loadGalleryPage(
                      anchorMessageId: anchorMessageId,
                      direction: direction,
                      isGalleryOpen: () => isGalleryOpen,
                    ),
              ),
            ),
          )
          .whenComplete(() => isGalleryOpen = false),
    );
  }

  /// Lets the gallery keep swiping into older media: it gets what this grid
  /// has already loaded first, and only then the grid's next pages. The scan
  /// for older images stops once the gallery closes, since the grid outlives
  /// it and would otherwise keep paging for nobody.
  Future<RoomMediaPage> _loadGalleryPage({
    required String anchorMessageId,
    required RoomMediaPageDirection direction,
    required bool Function() isGalleryOpen,
  }) async {
    if (direction == RoomMediaPageDirection.newer) {
      return const RoomMediaPage(items: [], reachedBoundary: true);
    }
    while (mounted && isGalleryOpen()) {
      final anchorIndex = _items.indexWhere(
        (item) => item.eventId == anchorMessageId,
      );
      if (anchorIndex < 0) {
        return const RoomMediaPage(items: [], reachedBoundary: true);
      }
      final olderImages = _items
          .skip(anchorIndex + 1)
          .where(_isGalleryImage)
          .toList(growable: false);
      if (olderImages.isNotEmpty || _reachedStart) {
        return RoomMediaPage(
          items: [
            for (final image in olderImages.reversed) image.toGalleryItem(),
          ],
          reachedBoundary: _reachedStart,
        );
      }
      await _loadMore();
      if (_error != null) {
        break;
      }
    }
    return const RoomMediaPage(items: [], reachedBoundary: false);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      backgroundColor: colorScheme.surface,
      appBar: AppBar(title: Text(context.l10n.roomMediaTitle)),
      body: _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    final l10n = context.l10n;
    final error = _error;
    if (_items.isEmpty) {
      if (error != null) {
        return _RoomMediaMessage(
          icon: Icons.error_outline,
          message: hubErrorMessage(l10n, l10n.roomMediaLoadFailed, error),
          onRetry: _retry,
        );
      }
      if (_reachedStart) {
        return RefreshIndicator(
          onRefresh: _refresh,
          child: LayoutBuilder(
            builder: (context, constraints) => SingleChildScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              child: SizedBox(
                height: constraints.maxHeight,
                child: _RoomMediaMessage(
                  icon: Icons.photo_library_outlined,
                  message: l10n.roomMediaEmpty,
                ),
              ),
            ),
          ),
        );
      }
      return const Center(child: CircularProgressIndicator());
    }

    return RefreshIndicator(
      onRefresh: _refresh,
      child: NotificationListener<ScrollNotification>(
        onNotification: _handleScrollNotification,
        child: Scrollbar(
          controller: _scrollController,
          child: CustomScrollView(
            controller: _scrollController,
            physics: const AlwaysScrollableScrollPhysics(),
            slivers: [
              for (final group in _groups) ...[
                SliverToBoxAdapter(
                  child: _RoomMediaMonthHeader(month: group.month),
                ),
                SliverPadding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  sliver: SliverGrid.builder(
                    gridDelegate:
                        const SliverGridDelegateWithMaxCrossAxisExtent(
                          maxCrossAxisExtent: _tileMaxExtent,
                          mainAxisSpacing: _tileSpacing,
                          crossAxisSpacing: _tileSpacing,
                        ),
                    itemCount: group.items.length,
                    itemBuilder: (context, index) {
                      final item = group.items[index];
                      return _RoomMediaTile(
                        key: ValueKey(item.eventId),
                        roomId: widget.roomId,
                        item: item,
                        download: _videoDownloads[item.eventId],
                        onTap: () => _openItem(item),
                      );
                    },
                  ),
                ),
              ],
              SliverToBoxAdapter(
                child: _RoomMediaFooter(
                  isLoading: _isLoading,
                  error: error == null
                      ? null
                      : hubErrorMessage(l10n, l10n.roomMediaLoadFailed, error),
                  onRetry: _retry,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RoomMediaMonthHeader extends StatelessWidget {
  final DateTime month;

  const _RoomMediaMonthHeader({required this.month});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final label = DateFormat.yMMMM(context.l10n.localeName).format(month);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Semantics(
        header: true,
        child: Text(
          label,
          style: theme.textTheme.titleSmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

class _RoomMediaTile extends StatelessWidget {
  final String roomId;
  final RoomMediaHistoryItem item;
  final _MessageFileDownload? download;
  final VoidCallback onTap;

  const _RoomMediaTile({
    super.key,
    required this.roomId,
    required this.item,
    required this.download,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final isVideo = item.kind == RoomMediaKind.video;

    return _MediaSpoilerCover(
      messageId: item.eventId,
      isSpoiler: item.isSpoiler,
      reason: item.spoilerReason,
      child: Semantics(
        button: true,
        label: isVideo
            ? l10n.roomMediaVideoLabel(item.fileName)
            : l10n.roomMediaImageLabel(item.fileName),
        excludeSemantics: true,
        child: LayoutBuilder(
          builder: (context, constraints) => Stack(
            fit: StackFit.expand,
            children: [
              _RoomMediaPicture(
                roomId: roomId,
                item: item,
                extent: constraints.biggest.shortestSide,
              ),
              if (isVideo)
                PositionedDirectional(
                  end: 4,
                  bottom: 4,
                  child: _RoomMediaVideoBadge(duration: item.duration),
                ),
              if (download case final download?)
                Positioned.fill(
                  child: _RoomMediaDownloadOverlay(download: download),
                ),
              Positioned.fill(
                child: Material(
                  type: MaterialType.transparency,
                  child: InkWell(onTap: onTap),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RoomMediaPicture extends StatelessWidget {
  final String roomId;
  final RoomMediaHistoryItem item;
  final double extent;

  const _RoomMediaPicture({
    required this.roomId,
    required this.item,
    required this.extent,
  });

  @override
  Widget build(BuildContext context) {
    final (imageSource, thumbnailSource) = switch (item.kind) {
      RoomMediaKind.image => (item.source, item.thumbnailSource),
      RoomMediaKind.video => (item.thumbnailSource, null),
    };
    if (imageSource == null) {
      return _RoomMediaVideoPlaceholder(blurhash: item.blurhash);
    }
    return MessageImagePreview(
      roomId: roomId,
      imageSource: imageSource,
      imageThumbnailSource: thumbnailSource,
      blurhash: item.blurhash,
      width: extent,
      height: extent,
      borderRadius: BorderRadius.zero,
      fit: BoxFit.cover,
    );
  }
}

class _RoomMediaVideoPlaceholder extends StatelessWidget {
  final String? blurhash;

  const _RoomMediaVideoPlaceholder({required this.blurhash});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final icon = Center(
      child: Icon(Icons.movie_outlined, color: colorScheme.onSurfaceVariant),
    );
    final blurhash = this.blurhash;

    return ColoredBox(
      color: colorScheme.surfaceContainerHighest,
      child: blurhash == null
          ? icon
          : BlurhashPlaceholder(blurhash: blurhash, fallback: icon),
    );
  }
}

class _RoomMediaVideoBadge extends StatelessWidget {
  final Duration? duration;

  const _RoomMediaVideoBadge({required this.duration});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final foreground = colorScheme.brightness == Brightness.dark
        ? colorScheme.onSurface
        : colorScheme.surface;
    final duration = this.duration;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.scrim.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(2, 1, 6, 1),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.play_arrow_rounded, size: 16, color: foreground),
            if (duration != null)
              Text(
                _formatDuration(duration),
                style: theme.textTheme.labelSmall?.copyWith(
                  color: foreground,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Shows a video's download progress, or its failure, over the tile.
class _RoomMediaDownloadOverlay extends StatelessWidget {
  final _MessageFileDownload download;

  const _RoomMediaDownloadOverlay({required this.download});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return ListenableBuilder(
      listenable: download,
      builder: (context, _) {
        final icon = switch (download.status) {
          _FileDownloadStatus.choosingLocation ||
          _FileDownloadStatus.downloading => SizedBox.square(
            dimension: 28,
            child: CircularProgressIndicator(
              strokeWidth: 3,
              color: colorScheme.onPrimaryContainer,
            ),
          ),
          _FileDownloadStatus.failed => Tooltip(
            message: download.error ?? '',
            child: Icon(Icons.error_outline, color: colorScheme.onError),
          ),
          _FileDownloadStatus.idle || _FileDownloadStatus.saved => null,
        };
        if (icon == null) {
          return const SizedBox.shrink();
        }
        final background = download.status == _FileDownloadStatus.failed
            ? colorScheme.error
            : colorScheme.primaryContainer;
        return Center(
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: background.withValues(alpha: 0.9),
              shape: BoxShape.circle,
            ),
            child: Padding(padding: const EdgeInsets.all(8), child: icon),
          ),
        );
      },
    );
  }
}

class _RoomMediaFooter extends StatelessWidget {
  final bool isLoading;
  final String? error;
  final VoidCallback onRetry;

  const _RoomMediaFooter({
    required this.isLoading,
    required this.error,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    final error = this.error;
    final Widget? child = error != null
        ? Column(
            children: [
              Text(
                error,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              FilledButton.tonalIcon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh),
                label: Text(context.l10n.retry),
              ),
            ],
          )
        : isLoading
        ? const Center(child: CircularProgressIndicator())
        : null;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
      child: child,
    );
  }
}

class _RoomMediaMessage extends StatelessWidget {
  final IconData icon;
  final String message;
  final VoidCallback? onRetry;

  const _RoomMediaMessage({
    required this.icon,
    required this.message,
    this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final onRetry = this.onRetry;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 48, color: theme.colorScheme.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyLarge?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            if (onRetry != null) ...[
              const SizedBox(height: 18),
              FilledButton.icon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh),
                label: Text(context.l10n.retry),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
