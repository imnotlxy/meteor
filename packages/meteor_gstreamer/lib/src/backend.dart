import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

import 'bindings.dart';
import 'camera.dart';
import 'events.dart';

/// The Rust player library and the port its events arrive on, one per
/// isolate. Opened as each isolate starts, which after a hot restart makes
/// Rust release the players the previous isolate left behind right away.
class GstBackend {
  GstBackend._(this._bindings, this._port) {
    _port.listen(_handleMessage);
  }

  @visibleForTesting
  GstBackend.forTesting(GstBindings bindings, ReceivePort port)
    : this._(bindings, port);

  static GstBackend? _instance;

  static GstBackend get instance => _instance ??= _open();

  /// The backend if this isolate opened it already.
  @visibleForTesting
  static GstBackend? get opened => _instance;

  static GstBackend _open() {
    final port = ReceivePort('meteor_gstreamer');
    try {
      final bindings = GstBindings(
        DynamicLibrary.open(
          defaultTargetPlatform == TargetPlatform.windows
              ? 'meteor_gstreamer.dll'
              : 'libmeteor_gstreamer.so',
        ),
      );
      bindings.init(NativeApi.postCObject.cast(), port.sendPort.nativePort);
      return GstBackend._(bindings, port);
    } on ArgumentError {
      return GstBackend._(null, port);
    }
  }

  final GstBindings? _bindings;

  /// Whether GStreamer loaded; without it every player fails with
  /// [GstUnavailable]. Asked only once a player needs it, as GStreamer
  /// loads in the background from when the isolate starts.
  late final bool isAvailable = _bindings?.available() ?? false;
  final ReceivePort _port;
  final Map<int, StreamController<GstPlayerEvent>> _players = {};
  final Map<int, Completer<Map<String, Object?>>> _probes = {};
  int _nextProbe = 1;
  final Map<int, Completer<GstCameraListing>> _cameraListings = {};
  final Map<int, Completer<bool>> _cameraPresence = {};
  int _nextCameraListing = 1;
  final Map<int, StreamController<GstCameraEvent>> _cameras = {};

  /// The URI each player opened, and why it failed if it did; kept until the
  /// player is disposed, which its owner does after asking [failureFor].
  final Map<int, String> _uris = {};
  final Map<int, GstPlaybackFailure> _failures = {};

  /// Why the last [open] could not make a player, for that call's URI only.
  ({String uri, GstPlaybackFailure failure})? _openFailure;

  GstBindings? get bindings => _bindings;

  /// Why the latest player of [uri] failed, while it is not disposed.
  GstPlaybackFailure? failureFor(String uri) {
    final failedPlayer = _uris.entries
        .where((player) => player.value == uri && _failures[player.key] != null)
        .map((player) => player.key)
        .lastOrNull;
    if (failedPlayer != null) {
      return _failures[failedPlayer];
    }
    return switch (_openFailure) {
      (uri: final failedUri, :final failure) when failedUri == uri => failure,
      _ => null,
    };
  }

  @visibleForTesting
  int get trackedPlayerCount => _uris.length;

  /// Creates a player and starts opening [uri]. Its events are buffered
  /// until [events] is listened to, and the player is disposed once they
  /// are no longer listened to. Returns null when none could be made,
  /// recording why under [uri].
  ({int id, int? textureId})? open(String uri, {required bool video}) {
    _openFailure = null;
    final bindings = _bindings;
    if (bindings == null || !isAvailable) {
      _openFailure = (uri: uri, failure: const GstUnavailable());
      return null;
    }
    final (id, textureId) = bindings.create(video: video);
    if (id == 0) {
      _openFailure = (uri: uri, failure: const GstUnavailable());
      return null;
    }
    final controller = StreamController<GstPlayerEvent>();
    _players[id] = controller;
    // The stream can be listened to only once, so nothing can hear of the
    // player again.
    controller.onCancel = () => dispose(id);
    _uris[id] = uri;
    bindings.open(id, uri);
    return (id: id, textureId: textureId);
  }

  Stream<GstPlayerEvent> events(int id) =>
      _players[id]?.stream ?? const Stream.empty();

  /// Stops the player in Rust. Disposing one that is gone already does
  /// nothing.
  void dispose(int id) {
    if (_uris.remove(id) == null) {
      return;
    }
    _failures.remove(id);
    _bindings?.dispose(id);
    unawaited(_players.remove(id)?.close());
  }

  /// Waits as long as GStreamer takes, which a broken file can make forever,
  /// unless [cancelled] completes first.
  Future<GstVideoProbe?> probeVideo(
    String uri,
    String thumbnailPath, {
    Future<void>? cancelled,
  }) async {
    final bindings = _bindings;
    if (bindings == null || !isAvailable) {
      return null;
    }
    final request = _nextProbe++;
    final completer = Completer<Map<String, Object?>>();
    _probes[request] = completer;
    bindings.probeVideo(request, uri, thumbnailPath);
    unawaited(
      cancelled?.then((_) {
        if (_probes.containsKey(request)) {
          bindings.cancelProbe(request);
        }
      }),
    );
    final result = await completer.future;
    final probe = result['probe'];
    if (probe is! Map<String, Object?>) {
      return null;
    }
    return GstVideoProbe(
      width: probe['width'] as int? ?? 0,
      height: probe['height'] as int? ?? 0,
      duration: switch (probe['durationMs']) {
        final int millis => Duration(milliseconds: millis),
        _ => null,
      },
      thumbnailPath: thumbnailPath,
      thumbnailWidth: probe['thumbnailWidth'] as int? ?? 0,
      thumbnailHeight: probe['thumbnailHeight'] as int? ?? 0,
    );
  }

  /// Whether there is a camera, told without asking the user for access.
  /// Rust answers false when GStreamer does not load, so this does not wait
  /// for it here, where it would hold up the UI.
  Future<bool> isCameraPresent() {
    final bindings = _bindings;
    if (bindings == null || !bindings.hasCameras) {
      return Future.value(false);
    }
    final request = _nextCameraListing++;
    final completer = Completer<bool>();
    _cameraPresence[request] = completer;
    bindings.cameraPresent(request);
    return completer.future;
  }

  /// Inside Flatpak, waits for the user to answer the camera portal.
  GstCameraLookup listCameras() {
    final bindings = _bindings;
    if (bindings == null || !bindings.hasCameras || !isAvailable) {
      return GstCameraLookup(
        listing: Future.value(
          const GstCameraListing([], failure: GstCameraFailure.unavailable),
        ),
        open: (device, {frames}) => _openCamera(0, device, frames),
        release: () {},
      );
    }
    final request = _nextCameraListing++;
    final completer = Completer<GstCameraListing>();
    _cameraListings[request] = completer;
    bindings.listCameras(request);
    var released = false;
    return GstCameraLookup(
      listing: completer.future,
      open: (device, {frames}) => _openCamera(request, device, frames),
      release: () {
        if (released) {
          return;
        }
        released = true;
        _cameraListings
            .remove(request)
            ?.complete(
              const GstCameraListing([], failure: GstCameraFailure.other),
            );
        _bindings?.releaseCameras(request);
      },
    );
  }

  /// Opens the camera [device] of the listing [request]. Its events are
  /// buffered until listened to. Rust owns [frames] from here on, even when
  /// the camera could not be opened.
  GstCamera _openCamera(int request, String device, GstFrameSink? frames) {
    final bindings = _bindings;
    if (bindings == null || !bindings.hasCameras || !isAvailable) {
      return GstCamera(
        textureId: null,
        events: Stream.value(
          const GstCameraFailed(GstCameraFailure.unavailable),
        ),
        close: () {},
      );
    }
    final (id, textureId) = bindings.openCamera(request, device, frames);
    final controller = StreamController<GstCameraEvent>();
    _cameras[id] = controller;
    return GstCamera(
      textureId: textureId,
      events: controller.stream,
      close: () => _closeCamera(id),
    );
  }

  void _closeCamera(int id) {
    final controller = _cameras.remove(id);
    if (controller == null) {
      return;
    }
    _bindings?.closeCamera(id);
    unawaited(controller.close());
  }

  @visibleForTesting
  int get openCameraCount => _cameras.length;

  void _handleCameraMessage(Map<String, Object?> message) {
    if (message case {
      'type': 'cameraPresence',
      'request': final int request,
      'present': final bool present,
    }) {
      _cameraPresence.remove(request)?.complete(present);
      return;
    }
    if (message['type'] == 'cameras') {
      final request = message['request'];
      if (request is! int) {
        return;
      }
      final failure = message['failure'];
      _cameraListings
          .remove(request)
          ?.complete(
            GstCameraListing(
              [
                for (final camera
                    in message['cameras'] as List<Object?>? ?? const [])
                  if (camera case {
                    'id': final String id,
                    'name': final String name,
                  })
                    GstCameraInfo(id: id, name: name),
              ],
              failure: failure == null
                  ? null
                  : GstCameraFailure.fromJson(failure),
            ),
          );
      return;
    }
    final camera = message['camera'];
    final event = GstCameraEvent.fromJson(message);
    final controller = camera is int ? _cameras[camera] : null;
    if (event != null && controller != null && !controller.isClosed) {
      controller.add(event);
    }
  }

  void _handleMessage(Object? message) {
    if (message is! String) {
      return;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(message);
    } on FormatException {
      return;
    }
    if (decoded is! Map<String, Object?>) {
      return;
    }
    if (decoded['type']
        case 'cameras' ||
            'cameraPresence' ||
            'cameraStarted' ||
            'cameraFailed') {
      _handleCameraMessage(decoded);
      return;
    }
    if (decoded['type'] == 'probed') {
      final request = decoded['request'];
      if (request is int) {
        _probes.remove(request)?.complete(decoded);
      }
      return;
    }
    final player = decoded['player'];
    if (player is! int) {
      return;
    }
    final event = GstPlayerEvent.fromJson(decoded);
    if (event == null) {
      return;
    }
    if (event is GstFailed) {
      final uri = _uris[player];
      if (uri != null) {
        _failures[player] = event.failure;
      }
      debugPrint('GStreamer could not play $uri: ${event.failure.code}');
    }
    final controller = _players[player];
    if (controller != null && !controller.isClosed) {
      controller.add(event);
    }
  }
}
