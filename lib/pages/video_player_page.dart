import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/media_file.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_thumbnails.dart';
import 'package:meteor/pages/chat_room/gallery/thumbnail_page_route.dart';
import 'package:meteor/services/file_downloads.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/playback_problem.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/playback_problem_view.dart';
import 'package:meteor/widgets/video_thumbnail.dart';
import 'package:video_player/video_player.dart';
import 'package:meteor/services/account_scope.dart';

/// A video message's file, as the player plays and saves it.
class PlayableVideo {
  final String roomId;

  /// The file's serialized media source, as messages carry it.
  final String source;
  final String fileName;
  final String? mimeType;
  final int? size;
  final String? thumbnailSource;
  final String? blurhash;
  final double? aspectRatio;

  const PlayableVideo({
    required this.roomId,
    required this.source,
    required this.fileName,
    this.mimeType,
    this.size,
    this.thumbnailSource,
    this.blurhash,
    this.aspectRatio,
  });
}

typedef VideoFileLoader = Future<MediaFileLease> Function(PlayableVideo video);
typedef VideoControllerFactory = VideoPlayerController Function(String path);

Future<MediaFileLease> _loadFrom(AccountHub hub, PlayableVideo video) =>
    hub.mediaFile(
      roomId: video.roomId,
      mediaSource: video.source,
      fileName: video.fileName,
      mimeType: video.mimeType,
      declaredSize: video.size,
    );

VideoPlayerController _controllerForFile(String path) =>
    VideoPlayerController.file(File(path));

/// Plays a video message full screen. Rust fetches and decrypts the file
/// into its media cache first, which keeps it until the player is disposed;
/// the player and its texture are released when the page closes. Saving
/// stays available whether or not it plays.
class VideoPlayerPage extends StatefulWidget {
  final PlayableVideo video;

  /// What the thumbnail the page opens from shows, which stands in for the
  /// still frame until that is read. The page disposes of it.
  final ui.Image? still;

  /// Replaceable so widget tests can run without Rust or a real player.
  final VideoFileLoader? loadFile;
  final VideoControllerFactory createController;
  final PlaybackProblemResolver resolveProblem;

  const VideoPlayerPage({
    super.key,
    required this.video,
    this.still,
    this.loadFile,
    this.createController = _controllerForFile,
    this.resolveProblem = PlaybackProblem.forFile,
  });

  /// Opens [video] full window, out of the thumbnail of the message
  /// [messageId] in [thumbnails], or else in the [GalleryThumbnailScope]
  /// around [context], if any.
  static Future<void> open(
    BuildContext context, {
    required PlayableVideo video,
    required String messageId,
    GalleryThumbnails? thumbnails,
    Widget? badge,
  }) {
    thumbnails ??= context
        .getInheritedWidgetOfExactType<GalleryThumbnailScope>()
        ?.thumbnails;
    final still = thumbnails?.pictureOf(messageId);
    // Media fills the window, not the detail pane the list may be in.
    return Navigator.of(context, rootNavigator: true).push(
      ThumbnailPageRoute<void>(
        motion: Motion.of(context),
        thumbnails: thumbnails,
        messageId: messageId,
        badge: badge,
        builder: (context) => VideoPlayerPage(video: video, still: still),
      ),
    );
  }

  @override
  State<VideoPlayerPage> createState() => _VideoPlayerPageState();
}

class _VideoPlayerPageState extends State<VideoPlayerPage> with AccountScoped {
  StreamSubscription<MediaFileProgress>? _progressSubscription;
  double? _loadProgress;
  VideoPlayerController? _controller;
  MediaFileLease? _lease;
  PlaybackProblem? _problem;
  bool _loadFailed = false;

  late final FileDownload _download = account.downloads.of(
    roomId: widget.video.roomId,
    source: widget.video.source,
    fileName: widget.video.fileName,
    mimeType: widget.video.mimeType,
    declaredSize: widget.video.size,
  );

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  @override
  void dispose() {
    widget.still?.dispose();
    unawaited(_progressSubscription?.cancel());
    _releasePlayer();
    super.dispose();
  }

  Future<void> _open() async {
    setState(() {
      _loadFailed = false;
      _problem = null;
      _loadProgress = null;
    });
    _progressSubscription ??= HubEvents.mediaFileProgress
        .where((progress) => progress.source == widget.video.source)
        .listen((progress) {
          if (mounted) {
            setState(() => _loadProgress = progress.fraction);
          }
        });

    final MediaFileLease lease;
    try {
      lease =
          await (widget.loadFile?.call(widget.video) ??
              _loadFrom(hub, widget.video));
    } on HubException catch (error) {
      if (error.isSessionEnd) return;
      if (mounted) {
        setState(() {
          if (error.code == HubErrorCode.tooLarge) {
            _problem = const MediaTooLarge();
          } else {
            _loadFailed = true;
          }
        });
      }
      return;
    }
    if (!mounted) {
      lease.release();
      return;
    }

    final path = lease.path;
    final controller = widget.createController(path);
    _controller = controller;
    _lease = lease;
    try {
      await controller.initialize();
    } on PlatformException {
      // The controller already reports the error in its value.
    }
    if (!mounted) {
      return;
    }
    if (controller.value.hasError || !controller.value.isInitialized) {
      _showProblem(controller, path);
      return;
    }
    // A file can also fail midway, e.g. at a stream it has no decoder for.
    void watchForError() {
      if (controller.value.hasError) {
        controller.removeListener(watchForError);
        _showProblem(controller, path);
      }
    }

    controller.addListener(watchForError);
    setState(() {});
    unawaited(controller.play());
  }

  void _showProblem(VideoPlayerController controller, String path) {
    if (!identical(_controller, controller)) {
      return;
    }
    // The controller may be notifying its listeners right now, which it
    // must finish before it can be disposed.
    _releasePlayer(later: true);
    if (mounted) {
      setState(() => _problem = widget.resolveProblem(path));
    }
  }

  /// Disposes the player, and only once it let go of the file lets the
  /// cache evict it.
  void _releasePlayer({bool later = false}) {
    final controller = _controller;
    final lease = _lease;
    _controller = null;
    _lease = null;
    void release() {
      if (controller == null) {
        lease?.release();
        return;
      }
      unawaited(controller.dispose().whenComplete(() => lease?.release()));
    }

    if (later) {
      scheduleMicrotask(release);
    } else {
      release();
    }
  }

  void _save() {
    unawaited(_download.start(confirmButtonText: context.l10n.save));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final controller = _controller;
    final problem = _problem;

    final Widget body;
    if (problem != null) {
      body = Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: PlaybackProblemView(problem: problem, onDownload: _save),
          ),
        ),
      );
    } else if (_loadFailed) {
      body = _LoadFailed(onRetry: _open);
    } else if (controller == null || !controller.value.isInitialized) {
      body = _Preparing(
        video: widget.video,
        still: widget.still,
        progress: _loadProgress,
      );
    } else {
      body = _VideoView(controller: controller);
    }

    return Scaffold(
      backgroundColor: colorScheme.surfaceContainerLowest,
      appBar: AppBar(
        title: Text(widget.video.fileName, overflow: TextOverflow.ellipsis),
        actions: [
          ListenableBuilder(
            listenable: _download,
            builder: (context, _) => IconButton(
              tooltip: l10n.messageFileDownload(widget.video.fileName),
              onPressed: _download.isBusy ? null : _save,
              icon: _download.isSaved
                  ? const Icon(Icons.download_done_rounded)
                  : const Icon(Icons.download_outlined),
            ),
          ),
        ],
      ),
      body: SafeArea(child: body),
    );
  }
}

/// The still frame, dimmed under the progress of fetching the file. Both
/// come with the page, so that the frame first looks as its thumbnail did.
class _Preparing extends StatelessWidget {
  final PlayableVideo video;
  final ui.Image? still;
  final double? progress;

  const _Preparing({
    required this.video,
    required this.still,
    required this.progress,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final shown = ModalRoute.of(context)?.animation ?? kAlwaysCompleteAnimation;
    final still = this.still;
    return LayoutBuilder(
      builder: (context, constraints) {
        final aspectRatio = video.aspectRatio ?? 16 / 9;
        var width = constraints.maxWidth;
        var height = width / aspectRatio;
        if (height > constraints.maxHeight) {
          height = constraints.maxHeight;
          width = height * aspectRatio;
        }
        return Center(
          child: Stack(
            alignment: Alignment.center,
            children: [
              FadeTransition(
                opacity: shown.drive(Tween(begin: 1, end: 0.5)),
                child: ThumbnailPageTarget(
                  // The thumbnail's own picture is the whole still frame, as
                  // servers cannot thumbnail videos; fetching it again would
                  // show a placeholder over it.
                  child: still != null
                      ? RawImage(
                          image: still,
                          width: width,
                          height: height,
                          fit: BoxFit.cover,
                        )
                      : VideoThumbnail(
                          roomId: video.roomId,
                          thumbnailSource: video.thumbnailSource,
                          blurhash: video.blurhash,
                          width: width,
                          height: height,
                        ),
                ),
              ),
              FadeTransition(
                opacity: shown,
                child: Semantics(
                  label: context.l10n.videoPlayerPreparing,
                  child: CircularProgressIndicator(
                    value: progress,
                    color: colorScheme.primary,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _LoadFailed extends StatelessWidget {
  final VoidCallback onRetry;

  const _LoadFailed({required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(l10n.videoPlayerLoadFailed, style: theme.textTheme.bodyLarge),
          const SizedBox(height: 12),
          FilledButton.tonal(onPressed: onRetry, child: Text(l10n.retry)),
        ],
      ),
    );
  }
}

/// The playing video over its controls. Space toggles playback.
class _VideoView extends StatelessWidget {
  final VideoPlayerController controller;

  const _VideoView({required this.controller});

  void _toggle() {
    if (controller.value.isPlaying) {
      unawaited(controller.pause());
    } else {
      unawaited(controller.play());
    }
  }

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.space): _toggle},
      child: Focus(
        autofocus: true,
        child: Column(
          children: [
            Expanded(
              child: GestureDetector(
                onTap: _toggle,
                child: Center(
                  child: ThumbnailPageTarget(
                    child: AspectRatio(
                      aspectRatio: controller.value.aspectRatio,
                      child: VideoPlayer(controller),
                    ),
                  ),
                ),
              ),
            ),
            _VideoControls(controller: controller, onToggle: _toggle),
          ],
        ),
      ),
    );
  }
}

class _VideoControls extends StatefulWidget {
  final VideoPlayerController controller;
  final VoidCallback onToggle;

  const _VideoControls({required this.controller, required this.onToggle});

  @override
  State<_VideoControls> createState() => _VideoControlsState();
}

class _VideoControlsState extends State<_VideoControls> {
  /// Where the slider is held while dragging, so the position the player
  /// reports does not pull it back.
  double? _draggedMillis;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final timeStyle = theme.textTheme.labelMedium?.copyWith(
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: widget.controller,
      builder: (context, value, _) {
        final durationMillis = value.duration.inMilliseconds.toDouble();
        final positionMillis =
            _draggedMillis ??
            value.position.inMilliseconds
                .clamp(0, value.duration.inMilliseconds)
                .toDouble();
        return Padding(
          padding: const EdgeInsets.fromLTRB(8, 4, 16, 8),
          child: Row(
            children: [
              IconButton(
                tooltip: value.isPlaying
                    ? l10n.videoPlayerPause
                    : l10n.videoPlayerPlay,
                onPressed: widget.onToggle,
                icon: Icon(
                  value.isPlaying
                      ? Icons.pause_rounded
                      : Icons.play_arrow_rounded,
                ),
              ),
              Text(
                formatMediaDuration(
                  Duration(milliseconds: positionMillis.round()),
                ),
                style: timeStyle,
              ),
              Expanded(
                child: Slider(
                  value: positionMillis,
                  max: durationMillis > 0 ? durationMillis : 1,
                  onChanged: durationMillis > 0
                      ? (millis) => setState(() => _draggedMillis = millis)
                      : null,
                  onChangeEnd: (millis) {
                    unawaited(
                      widget.controller.seekTo(
                        Duration(milliseconds: millis.round()),
                      ),
                    );
                    setState(() => _draggedMillis = null);
                  },
                ),
              ),
              Text(formatMediaDuration(value.duration), style: timeStyle),
            ],
          ),
        );
      },
    );
  }
}
