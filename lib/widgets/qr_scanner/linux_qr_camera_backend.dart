import 'dart:async';

import 'package:meteor/services/native/qr_decoder.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';
import 'package:meteor_gstreamer/meteor_gstreamer.dart';

/// Cameras through GStreamer: V4L2 or PipeWire, or the camera portal inside
/// Flatpak. The camera's pipeline hands its grayscale frames straight to
/// the hub's decoder.
class LinuxQrCameraBackend implements QrCameraBackend {
  @override
  QrCameraLookup listCameras() => _LinuxLookup(MeteorGstreamer.listCameras());

  @override
  Future<bool> isCameraPresent() => MeteorGstreamer.isCameraPresent();
}

class _LinuxLookup implements QrCameraLookup {
  _LinuxLookup(this._lookup);

  final GstCameraLookup _lookup;

  @override
  late final Future<QrCameraListing> listing = _lookup.listing.then(
    (listing) => QrCameraListing(
      [
        for (final camera in listing.cameras)
          QrCamera(id: camera.id, name: camera.name),
      ],
      problem: switch (listing.failure) {
        null => null,
        final failure => _problem(failure),
      },
    ),
  );

  @override
  void release() => _lookup.release();

  @override
  QrCameraSession open(QrCamera camera) {
    final decoder = QrDecoder.start();
    final handle = decoder?.handleForCamera();
    final opened = _lookup.open(
      camera.id,
      frames: handle == null
          ? null
          : GstFrameSink(
              decoder: handle.decoder,
              offer: handle.offer,
              release: handle.release,
            ),
    );
    return _LinuxSession(opened, decoder);
  }
}

QrCameraProblem _problem(GstCameraFailure failure) => switch (failure) {
  GstCameraFailure.permissionDenied => QrCameraProblem.permissionDenied,
  GstCameraFailure.noCamera => QrCameraProblem.noCamera,
  GstCameraFailure.busy => QrCameraProblem.busy,
  GstCameraFailure.unavailable => QrCameraProblem.unavailable,
  GstCameraFailure.other => QrCameraProblem.failed,
};

class _LinuxSession implements QrCameraSession {
  _LinuxSession(this._camera, this._decoder);

  final GstCamera _camera;
  final QrDecoder? _decoder;

  @override
  int? get textureId => _camera.textureId;

  @override
  late final Stream<QrCameraEvent> events = _camera.events.map(
    (event) => switch (event) {
      GstCameraStarted(:final size) => QrCameraStarted(size),
      GstCameraFailed(:final failure) => QrCameraFailed(_problem(failure)),
    },
  );

  @override
  Stream<ScannedQrCode> get codes => _decoder?.codes ?? const Stream.empty();

  @override
  void close() {
    _camera.close();
    _decoder?.dispose();
  }
}
