import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/media_file.dart';
import 'package:meteor/pages/video_player_page.dart';
import 'package:meteor/services/media_autoplay.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:video_player/video_player.dart';
import 'package:meteor/services/account_scope.dart';

/// Hands out the few inline video players the timeline may run at once (see
/// [MediaAutoplay.maxInlineVideos]). A slot stays taken from the moment its
/// holder starts loading until its player is fully disposed, so players
/// still initializing or shutting down count too. Videos asking while all
/// are taken wait in line and get the next one freed, in the order they
/// asked.
class InlineVideoSlots {
  static final InlineVideoSlots instance = InlineVideoSlots(
    capacity: MediaAutoplay.maxInlineVideos,
  );

  final int capacity;
  int _held = 0;
  final Queue<InlineVideoSlotRequest> _waiting =
      Queue<InlineVideoSlotRequest>();

  InlineVideoSlots({required this.capacity});

  /// Asks for a slot: [onGranted] gets it right away if one is free, or
  /// once one is, unless the request is cancelled first.
  InlineVideoSlotRequest request(
    void Function(InlineVideoSlot slot) onGranted,
  ) {
    final request = InlineVideoSlotRequest._(this, onGranted);
    if (_held < capacity) {
      _grant(request);
    } else {
      _waiting.add(request);
    }
    return request;
  }

  void _grant(InlineVideoSlotRequest request) {
    _held++;
    request._isPending = false;
    request._onGranted(InlineVideoSlot._(this));
  }

  void _free() {
    _held--;
    while (_held < capacity && _waiting.isNotEmpty) {
      _grant(_waiting.removeFirst());
    }
  }

  @visibleForTesting
  int get heldCountForTesting => _held;

  @visibleForTesting
  int get waitingCountForTesting => _waiting.length;
}

/// A place in line for an [InlineVideoSlot].
class InlineVideoSlotRequest {
  final InlineVideoSlots _slots;
  final void Function(InlineVideoSlot slot) _onGranted;
  bool _isPending = true;

  InlineVideoSlotRequest._(this._slots, this._onGranted);

  /// Leaves the line; does nothing once the slot was granted.
  void cancel() {
    if (_isPending) {
      _isPending = false;
      _slots._waiting.remove(this);
    }
  }
}

/// One of the [InlineVideoSlots], held until [release].
class InlineVideoSlot {
  final InlineVideoSlots _slots;
  bool _isHeld = true;

  InlineVideoSlot._(this._slots);

  void release() {
    if (_isHeld) {
      _isHeld = false;
      _slots._free();
    }
  }
}

typedef InlineVideoControllerFactory = VideoPlayerController Function(
  String path,
);

Future<MediaFileLease> _loadFrom(AccountHub hub, PlayableVideo video) =>
    hub.mediaFile(
      roomId: video.roomId,
      mediaSource: video.source,
      fileName: video.fileName,
      mimeType: video.mimeType,
      declaredSize: video.size,
      maxBytes: MediaAutoplay.maxUntappedDownloadBytes,
    );

/// Inline clips are muted, so they must not take audio focus from music or
/// a call the user is listening to.
VideoPlayerController _mutedControllerForFile(String path) =>
    VideoPlayerController.file(
      File(path),
      videoPlayerOptions: VideoPlayerOptions(mixWithOthers: true),
    );

/// Loops a short video muted over [still] while [plays] is set, such as
/// while it is on screen. The player and the file lease exist only while it
/// plays: when [plays] turns off, both are released and [still] shows again.
/// A video that cannot be loaded or played just keeps showing [still]; the
/// full player explains why when the user opens it.
class InlineLoopingVideo extends StatefulWidget {
  final PlayableVideo video;
  final bool plays;
  final Widget still;

  /// Replaceable so widget tests can run without Rust or a real player.
  final VideoFileLoader? loadFile;
  final InlineVideoControllerFactory createController;
  final InlineVideoSlots? slots;

  const InlineLoopingVideo({
    super.key,
    required this.video,
    required this.plays,
    required this.still,
    this.loadFile,
    this.createController = _mutedControllerForFile,
    this.slots,
  });

  @override
  State<InlineLoopingVideo> createState() => _InlineLoopingVideoState();
}

class _InlineLoopingVideoState extends State<InlineLoopingVideo>
    with AccountScoped {
  VideoPlayerController? _controller;
  MediaFileLease? _lease;
  InlineVideoSlotRequest? _slotRequest;
  InlineVideoSlot? _slot;

  /// Bumped whenever playback stops, so a load still running for an earlier
  /// start lets go of what it gets.
  int _generation = 0;
  bool _isStarting = false;
  bool _hasFailed = false;

  InlineVideoSlots get _slots => widget.slots ?? InlineVideoSlots.instance;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(covariant InlineLoopingVideo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.video.source != widget.video.source) {
      _stop();
      _hasFailed = false;
    }
    _sync();
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  void _sync() {
    if (widget.plays && !_hasFailed) {
      _start();
    } else {
      _stop();
    }
  }

  void _start() {
    if (_isStarting || _controller != null) {
      return;
    }
    _isStarting = true;
    final generation = _generation;
    final request = _slots.request((slot) {
      _slotRequest = null;
      _slot = slot;
      unawaited(_open(generation));
    });
    if (_slot == null) {
      _slotRequest = request;
    }
  }

  Future<void> _open(int generation) async {
    final MediaFileLease lease;
    try {
      lease =
          await (widget.loadFile?.call(widget.video) ??
              _loadFrom(hub, widget.video));
    } on HubException {
      _fail(generation);
      return;
    }
    if (!mounted || generation != _generation) {
      lease.release();
      return;
    }
    final controller = widget.createController(lease.path);
    _lease = lease;
    _controller = controller;
    try {
      await controller.initialize();
      await controller.setVolume(0);
      await controller.setLooping(true);
    } on PlatformException {
      // The controller reports the error in its value, checked below.
    }
    if (!mounted || generation != _generation) {
      return;
    }
    if (controller.value.hasError || !controller.value.isInitialized) {
      _fail(generation);
      return;
    }
    controller.addListener(_handleControllerChanged);
    _isStarting = false;
    setState(() {});
    unawaited(controller.play());
  }

  /// A file can also fail midway, e.g. at a stream it has no decoder for.
  void _handleControllerChanged() {
    final controller = _controller;
    if (controller != null && controller.value.hasError) {
      _fail(_generation, later: true);
    }
  }

  void _fail(int generation, {bool later = false}) {
    if (!mounted || generation != _generation) {
      return;
    }
    _stop(later: later);
    setState(() => _hasFailed = true);
  }

  /// Disposes the player, and only once it let go of the file lets the
  /// cache evict it and another video have its slot. With [later], waits
  /// for a controller that may be notifying its listeners right now.
  void _stop({bool later = false}) {
    _generation++;
    _isStarting = false;
    _slotRequest?.cancel();
    _slotRequest = null;
    final slot = _slot;
    final controller = _controller;
    final lease = _lease;
    _slot = null;
    _controller = null;
    _lease = null;
    controller?.removeListener(_handleControllerChanged);
    void release() {
      if (controller == null) {
        lease?.release();
        slot?.release();
        return;
      }
      unawaited(
        controller.dispose().whenComplete(() {
          lease?.release();
          slot?.release();
        }),
      );
    }

    if (later) {
      scheduleMicrotask(release);
    } else {
      release();
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final videoSize = controller?.value.size ?? Size.zero;
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.still,
        if (controller != null && !videoSize.isEmpty)
          ClipRect(
            child: FittedBox(
              fit: BoxFit.cover,
              child: SizedBox.fromSize(
                size: videoSize,
                child: VideoPlayer(controller),
              ),
            ),
          ),
      ],
    );
  }
}
