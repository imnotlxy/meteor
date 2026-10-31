import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

import 'bindings.dart';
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
        DynamicLibrary.open('libmeteor_gstreamer.so'),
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

  /// The last failure of each URI a player failed to play, until a player
  /// opens it again.
  final Map<String, GstPlaybackFailure> _failures = {};

  GstBindings? get bindings => _bindings;

  GstPlaybackFailure? failureFor(String uri) => _failures[uri];

  /// Creates a player and starts opening [uri]. Its events are buffered
  /// until [events] is listened to. Returns null when none could be made,
  /// recording why under [uri].
  ({int id, int? textureId})? open(String uri, {required bool video}) {
    _failures.remove(uri);
    final bindings = _bindings;
    if (bindings == null || !isAvailable) {
      _failures[uri] = const GstUnavailable();
      return null;
    }
    final (id, textureId) = bindings.create(video: video);
    if (id == 0) {
      _failures[uri] = const GstUnavailable();
      return null;
    }
    final controller = StreamController<GstPlayerEvent>();
    _players[id] = controller;
    controller.onCancel = () => _players.remove(id);
    _uris[id] = uri;
    bindings.open(id, uri);
    return (id: id, textureId: textureId);
  }

  final Map<int, String> _uris = {};

  Stream<GstPlayerEvent> events(int id) =>
      _players[id]?.stream ?? const Stream.empty();

  void dispose(int id) {
    _bindings?.dispose(id);
    _uris.remove(id);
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
        _failures[uri] = event.failure;
      }
      debugPrint('GStreamer could not play $uri: ${event.failure.code}');
    }
    final controller = _players[player];
    if (controller != null && !controller.isClosed) {
      controller.add(event);
    }
  }
}
