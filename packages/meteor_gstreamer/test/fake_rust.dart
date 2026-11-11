import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_gstreamer/src/backend.dart';
import 'package:meteor_gstreamer/src/bindings.dart';

/// A player library that answers nothing by itself: the test posts what
/// Rust would.
class FakeRust {
  FakeRust({this.hasCameras = true});

  /// Whether the library was built with cameras, as it is on Linux only.
  final bool hasCameras;
  final port = ReceivePort('meteor_gstreamer_test');
  final seeks = <int>[];
  final rates = <double>[];
  final cancelledProbes = <int>[];
  final disposed = <int>[];
  final cameraListings = <int>[];
  final cameraPresenceRequests = <int>[];
  final releasedCameraListings = <int>[];
  final openedCameraListings = <int>[];
  final openedCameraFrames = <int>[];
  final closedCameras = <int>[];
  int _lastCamera = 0;

  /// How often the backend waited on the calling isolate for GStreamer to
  /// load, which `available` does.
  int availabilityWaits = 0;
  late final backend = GstBackend.forTesting(
    GstBindings.from(
      init: (_, _) {},
      available: () {
        availabilityWaits++;
        return true;
      },
      create: (_, textureId) {
        textureId.value = -1;
        return 1;
      },
      open: (_, _) {},
      play: (_) {},
      pause: (_) {},
      seek: (_, positionMs) => seeks.add(positionMs),
      setVolume: (_, _) {},
      setRate: (_, rate) => rates.add(rate),
      setLooping: (_, _) {},
      position: (_) => 0,
      dispose: disposed.add,
      probeVideo: (_, _, _) {},
      cancelProbe: cancelledProbes.add,
      listCameras: cameraListings.add,
      cameraPresent: cameraPresenceRequests.add,
      releaseCameras: releasedCameraListings.add,
      openCamera: (listing, _, decoder, _, _, textureId) {
        openedCameraListings.add(listing);
        openedCameraFrames.add(decoder.address);
        textureId.value = 7;
        return ++_lastCamera;
      },
      closeCamera: closedCameras.add,
      hasCameras: hasCameras,
    ),
    port,
  );

  void postRaw(Map<String, Object?> event) =>
      port.sendPort.send(jsonEncode(event));

  void post(Map<String, Object?> event) =>
      port.sendPort.send(jsonEncode({'player': 1, ...event}));

  void fail() => post({
    'type': 'failed',
    'failure': {'kind': 'unsupported'},
  });

  void initialize() => post({
    'type': 'initialized',
    'durationMs': 4000,
    'width': 0,
    'height': 0,
  });

  void close() => port.close();
}

/// Whether [future] completed by the time everything already posted was
/// handled, with no time passing.
Future<bool> isDone(Future<void> future) async {
  var done = false;
  unawaited(future.then((_) => done = true));
  await pumpEventQueue();
  return done;
}
