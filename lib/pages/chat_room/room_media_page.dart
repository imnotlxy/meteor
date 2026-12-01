/// The page listing a room's photos, videos and files.
library;

import 'dart:async';

import 'package:intl/intl.dart' show DateFormat;
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/models/transfer.dart';
import 'package:meteor/pages/chat_room/audio/message_audio.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_route.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_thumbnails.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/pages/chat_room/gallery/thumbnail_page_route.dart';
import 'package:meteor/pages/chat_room/media/file_download.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/pages/video_player_page.dart';
import 'package:meteor/services/file_downloads.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/media_preview_gate.dart';
import 'package:meteor/widgets/message_image_preview.dart';
import 'package:meteor/widgets/status_view.dart';
import 'package:meteor/widgets/transfer_progress.dart';
import 'package:meteor/widgets/video_thumbnail.dart';
import 'package:meteor/services/account_scope.dart';

typedef RoomMediaHistoryLoader = Future<RoomMediaHistoryPage> Function({
  required String roomId,
  String? from,
  required int limit,
});

/// Grid of a room's images and videos, newest first and grouped by month.
/// It pages through the room's history on its own, so browsing old media
/// never back-paginates the chat's live timeline. Images open in the image
/// gallery, which keeps paging through this grid; videos open in the video
/// player.
class RoomMediaGridPage extends StatefulWidget {
  final String roomId;

  /// Replaceable so widget tests can run without Rust.
  /// In place of the account's own, for tests.
  final RoomMediaHistoryLoader? loadHistory;

  const RoomMediaGridPage({super.key, required this.roomId, this.loadHistory});

  @override
  State<RoomMediaGridPage> createState() => _RoomMediaGridPageState();
}

class _RoomMediaGridPageState extends State<RoomMediaGridPage>
    with AccountScoped {
  static const int _pageSize = 60;

  /// How close to the end of the grid the next page starts loading, so that
  /// fast scrolling rarely reaches the spinner.
  static const double _loadMoreExtent = 800;
  static const double _tileMaxExtent = 132;
  static const double _tileSpacing = 3;

  final ScrollController _scrollController = ScrollController();
  final GalleryThumbnails _galleryThumbnails = GalleryThumbnails();
  final List<RoomMediaHistoryItem> _items = [];
  final Set<String> _eventIds = {};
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
      page = await (widget.loadHistory ?? hub.roomMediaHistory)(
        roomId: widget.roomId,
        from: _nextToken,
        limit: _pageSize,
      );
    } on HubException catch (error) {
      if (error.isSessionEnd) return;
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
        !isMediaSpoilerHidden(
          account.part(SpoilerReveals.of),
          messageId: item.eventId,
          isSpoiler: item.isSpoiler,
        ) &&
        !isMediaPreviewHidden(
          account.mediaPreviews,
          roomId: widget.roomId,
          messageId: item.eventId,
          isOwn: item.isMe,
        );
  }

  void _openItem(RoomMediaHistoryItem item) {
    // Opening it is asking for it, so settings that tighten later leave it.
    account.mediaPreviews.reveal(item.eventId);
    switch (item.kind) {
      case RoomMediaKind.image:
        _openGallery(item);
      case RoomMediaKind.video:
        _playVideo(item);
    }
  }

  void _playVideo(RoomMediaHistoryItem item) {
    MessageAudioPlaybackController.instance.stop();
    final width = item.width;
    final height = item.height;
    unawaited(
      VideoPlayerPage.open(
        context,
        messageId: item.eventId,
        thumbnails: _galleryThumbnails,
        badge: VideoBadge(duration: item.duration),
        video: PlayableVideo(
          roomId: widget.roomId,
          source: item.source,
          fileName: item.fileName,
          mimeType: item.mimeType,
          size: item.size,
          thumbnailSource: item.thumbnailSource,
          blurhash: item.blurhash,
          aspectRatio: width != null && height != null && height > 0
              ? width / height
              : null,
        ),
      ),
    );
  }

  FileDownload _videoDownload(RoomMediaHistoryItem item) =>
      account.downloads.of(
        roomId: widget.roomId,
        source: item.source,
        fileName: item.fileName,
        mimeType: item.mimeType,
        declaredSize: item.size,
      );

  void _openGallery(RoomMediaHistoryItem item) {
    final images = _items.reversed
        .where(_isGalleryImage)
        .map((image) => GalleryImageItem.fromData(image.toGalleryItem()))
        .toList(growable: false);
    final initialIndex = images.indexWhere(
      (image) => image.messageId == item.eventId,
    );
    if (initialIndex < 0) {
      return;
    }
    var isGalleryOpen = true;
    unawaited(
      Navigator.of(context, rootNavigator: true)
          .push(
            GalleryRoute<void>(
              motion: Motion.of(context),
              thumbnails: _galleryThumbnails,
              builder: (context) => ImageGalleryPage(
                roomId: widget.roomId,
                images: images,
                initialIndex: initialIndex,
                onSaveEditedImage: (bytes) =>
                    saveEditedGalleryImage(context, bytes),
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
  /// has already loaded first, and only then the grid's next pages. A page
  /// that fails reaches the gallery as the failure, so that the gallery holds
  /// back further swipes instead of asking again right away. The scan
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
      final error = _error;
      if (error != null) {
        throw error;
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
      body: GalleryThumbnailScope(
        thumbnails: _galleryThumbnails,
        child: LoadingTransition(child: _buildBody(context)),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final l10n = context.l10n;
    final error = _error;
    if (_items.isEmpty) {
      if (error != null) {
        return StatusView.error(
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
                child: StatusView(
                  icon: Icons.photo_library_outlined,
                  message: l10n.roomMediaEmpty,
                ),
              ),
            ),
          ),
        );
      }
      return const DelayedProgressIndicator();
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
                        download: item.kind == RoomMediaKind.video
                            ? _videoDownload(item)
                            : null,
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
  final FileDownload? download;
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

    return LayoutBuilder(
      builder: (context, constraints) => MediaPreviewGate(
        roomId: roomId,
        messageId: item.eventId,
        isOwn: item.isMe,
        kind: isVideo ? HiddenMediaKind.video : HiddenMediaKind.image,
        width: constraints.maxWidth,
        height: constraints.maxHeight,
        builder: (context) => MediaSpoilerCover(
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
                  Positioned.fill(
                    child: Material(
                      type: MaterialType.transparency,
                      child: InkWell(onTap: onTap),
                    ),
                  ),
                  if (download case final download?)
                    Positioned.fill(
                      child: _RoomMediaDownloadOverlay(download: download),
                    ),
                ],
              ),
            ),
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
    return switch (item.kind) {
      RoomMediaKind.image => GalleryThumbnail(
        messageId: item.eventId,
        fit: BoxFit.cover,
        child: MessageImagePreview(
          roomId: roomId,
          imageSource: item.source,
          imageThumbnailSource: item.thumbnailSource,
          blurhash: item.blurhash,
          width: extent,
          height: extent,
          borderRadius: BorderRadius.zero,
          fit: BoxFit.cover,
        ),
      ),
      // The badge is hidden with the picture, and the player's route
      // carries one like it on the way.
      RoomMediaKind.video => GalleryThumbnail(
        messageId: item.eventId,
        fit: BoxFit.cover,
        child: Stack(
          fit: StackFit.expand,
          children: [
            VideoThumbnail(
              roomId: roomId,
              thumbnailSource: item.thumbnailSource,
              blurhash: item.blurhash,
              width: extent,
              height: extent,
            ),
            PositionedDirectional(
              end: thumbnailBadgeInset,
              bottom: thumbnailBadgeInset,
              child: VideoBadge(duration: item.duration),
            ),
          ],
        ),
      ),
    };
  }
}

/// Shows a video's download progress over the tile, with a button to cancel
/// it or to retry once it failed. Outside the button, taps reach the tile.
class _RoomMediaDownloadOverlay extends StatelessWidget {
  final FileDownload download;

  const _RoomMediaDownloadOverlay({required this.download});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return ListenableBuilder(
      listenable: download,
      builder: (context, _) {
        final transfer = download.transfer;
        final failed = switch (download.stage) {
          FileDownloadStage.locationFailed ||
          FileDownloadStage.startFailed ||
          FileDownloadStage.exportFailed => true,
          _ => transfer?.phase == TransferPhase.failed,
        };
        final Widget? content;
        if (transfer != null && (transfer.canCancel || transfer.canRetry)) {
          content = Stack(
            alignment: Alignment.center,
            children: [
              if (transfer.isActive)
                SizedBox.square(
                  dimension: 40,
                  child: CircularProgressIndicator(
                    value: transfer.fraction,
                    strokeWidth: 3,
                    color: colorScheme.onPrimaryContainer,
                  ),
                ),
              TransferActionButton(
                transfer: transfer,
                color: failed
                    ? colorScheme.onError
                    : colorScheme.onPrimaryContainer,
                onCancel: () => unawaited(download.cancel()),
                onRetry: () => unawaited(download.retry()),
              ),
            ],
          );
        } else if (download.isBusy) {
          content = SizedBox.square(
            dimension: 28,
            child: CircularProgressIndicator(
              strokeWidth: 3,
              color: colorScheme.onPrimaryContainer,
            ),
          );
        } else if (failed) {
          content = Padding(
            padding: const EdgeInsets.all(4),
            child: Icon(Icons.error_outline, color: colorScheme.onError),
          );
        } else {
          content = null;
        }
        if (content == null) {
          return const SizedBox.shrink();
        }
        final background = failed
            ? colorScheme.error
            : colorScheme.primaryContainer;
        return Center(
          child: Tooltip(
            message: fileDownloadStatusLabel(context.l10n, download) ?? '',
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: background.withValues(alpha: 0.9),
                shape: BoxShape.circle,
              ),
              child: Padding(padding: const EdgeInsets.all(4), child: content),
            ),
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
