import 'dart:async';

import 'package:flutter/services.dart';

/// Why a camera shows nothing, as the platform tells it.
enum ScanCameraFailure {
  permissionDenied,
  noCamera,
  busy,
  unavailable,
  failed;

  static ScanCameraFailure? _named(Object? name) => name == null
      ? null
      : values.where((failure) => failure.name == name).firstOrNull ?? failed;
}

typedef ScanCameraInfo = ({String id, String name});

/// The cameras found, or why none could be looked for.
class ScanCameraListing {
  final List<ScanCameraInfo> cameras;
  final ScanCameraFailure? failure;

  /// The system no longer asks the user about the camera, or would not say
  /// that it does: only its settings certainly let them allow it.
  final bool askInSettings;

  const ScanCameraListing(
    this.cameras, {
    this.failure,
    this.askInSettings = false,
  });
}

sealed class ScanCameraEvent {
  const ScanCameraEvent();
}

/// Frames arrive, or the display turned while they did. The texture holds
/// the picture as the sensor lies: turned by [quarterTurns] clockwise it is
/// upright and of [size], and [mirrored] says to flip it sideways after.
final class ScanCameraStarted extends ScanCameraEvent {
  final Size size;
  final int quarterTurns;
  final bool mirrored;

  const ScanCameraStarted(
    this.size, {
    required this.quarterTurns,
    required this.mirrored,
  });
}

/// The camera stopped for good; it still has to be closed.
final class ScanCameraFailed extends ScanCameraEvent {
  final ScanCameraFailure failure;

  /// Only the system's settings give access back, as on Windows, which
  /// tells of a refusal only when a camera is opened.
  final bool askInSettings;

  const ScanCameraFailed(this.failure, {this.askInSettings = false});
}

/// The cameras of Android's CameraX, of AVFoundation on iOS and macOS and
/// of Media Foundation on Windows, each previewing in a texture and handing
/// its luma frames to a QR decoder of the hub without passing through Dart.
/// Other platforms have no implementation.
abstract final class ScanCameras {
  static const MethodChannel _channel = MethodChannel(
    'cc.lxy.meteor/qr_camera',
  );
  static final Map<int, ScanCamera> _open = {};
  static int _nextSession = 0;

  /// Cameras the isolate before a hot restart left open are closed first.
  static final Future<void> _ready = () {
    _channel.setMethodCallHandler(_onEvent);
    return _channel.invokeMethod<void>('reset');
  }();

  /// Whether the device has a camera, told without asking the user for it.
  static Future<bool> isPresent() async {
    try {
      await _ready;
      return await _channel.invokeMethod<bool>('hasCamera') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Asks the user for the camera when they have not answered yet.
  static Future<ScanCameraListing> list() async {
    try {
      await _ready;
      final listing = await _channel.invokeMapMethod<String, Object?>('list');
      return ScanCameraListing(
        [
          for (final camera
              in listing?['cameras'] as List<Object?>? ?? const [])
            if (camera case {'id': final int id, 'name': final String name})
              (id: '$id', name: name),
        ],
        failure: ScanCameraFailure._named(listing?['problem']),
        askInSettings: listing?['askInSettings'] == true,
      );
    } on MissingPluginException {
      return const ScanCameraListing(
        [],
        failure: ScanCameraFailure.unavailable,
      );
    } on PlatformException {
      return const ScanCameraListing([], failure: ScanCameraFailure.failed);
    }
  }

  /// Opens the camera [id] of the last [list]. The platform owns the
  /// decoder handle at address [decoder] from then on, offers frames to it
  /// through the C function at [offer], and gives it up through the one at
  /// [release] once the camera stopped; [releaseDecoder] is called when it
  /// never got it. Android calls the hub itself and needs no functions.
  static ScanCamera open(
    String id, {
    required int decoder,
    required int offer,
    required int release,
    required void Function() releaseDecoder,
  }) {
    final camera = ScanCamera._(_nextSession++);
    _open[camera._session] = camera;
    unawaited(
      camera._start(id, (
        decoder: decoder,
        offer: offer,
        release: release,
      ), releaseDecoder),
    );
    return camera;
  }

  /// Shows the system's page of the app, where the user allows the camera.
  static Future<void> openSettings() async {
    await _ready;
    await _channel.invokeMethod<void>('openSettings');
  }

  static Future<void> _onEvent(MethodCall call) async {
    final Map<Object?, Object?> event = call.arguments;
    final camera = _open[event['session']];
    if (camera == null) {
      return;
    }
    switch (call.method) {
      case 'started':
        camera._events.add(
          ScanCameraStarted(
            Size(
              (event['width']! as int).toDouble(),
              (event['height']! as int).toDouble(),
            ),
            quarterTurns: event['quarterTurns']! as int,
            mirrored: event['mirrored'] == true,
          ),
        );
      case 'failed':
        camera._events.add(
          ScanCameraFailed(
            ScanCameraFailure._named(event['problem']) ??
                ScanCameraFailure.failed,
            askInSettings: event['askInSettings'] == true,
          ),
        );
    }
  }
}

/// One open camera.
class ScanCamera {
  ScanCamera._(this._session);

  final int _session;
  final _events = StreamController<ScanCameraEvent>();
  bool _closed = false;

  /// Known by the time the camera reports [ScanCameraStarted].
  int? get textureId => _textureId;
  int? _textureId;

  Stream<ScanCameraEvent> get events => _events.stream;

  Future<void> _start(
    String id,
    ({int decoder, int offer, int release}) handle,
    void Function() releaseDecoder,
  ) async {
    final camera = int.tryParse(id);
    try {
      await ScanCameras._ready;
      // Closing sent nothing if it came first, so neither may this.
      if (_closed || camera == null) {
        releaseDecoder();
        _fail(ScanCameraFailure.noCamera);
        return;
      }
      _textureId = await ScanCameras._channel.invokeMethod<int>('open', {
        'session': _session,
        'camera': camera,
        'decoder': handle.decoder,
        'offer': handle.offer,
        'release': handle.release,
      });
    } on MissingPluginException {
      releaseDecoder();
      _fail(ScanCameraFailure.unavailable);
    } on PlatformException {
      releaseDecoder();
      _fail(ScanCameraFailure.failed);
    }
  }

  void _fail(ScanCameraFailure failure) {
    if (!_closed) {
      _events.add(ScanCameraFailed(failure));
    }
  }

  /// Lets go of the camera, for other applications to use.
  void close() {
    if (_closed) {
      return;
    }
    _closed = true;
    ScanCameras._open.remove(_session);
    unawaited(_events.close());
    unawaited(_sendClose());
  }

  Future<void> _sendClose() async {
    try {
      await ScanCameras._channel.invokeMethod<void>('close', _session);
    } on MissingPluginException {
      // Nothing was opened either.
    }
  }
}
