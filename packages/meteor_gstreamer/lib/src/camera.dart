import 'dart:ffi' hide Size;
import 'dart:ui' show Size;

/// A handle to a frame decoder in another native library, which a camera
/// hands every grayscale frame it can take from its own streaming thread.
/// The camera owns [decoder] once opened and gives it up through [release]
/// after it stopped. See `rust/src/camera.rs` for the signatures.
class GstFrameSink {
  final Pointer<Void> decoder;

  /// `bool offer(decoder, data, len, width, height, stride)`.
  final Pointer<NativeFunction> offer;

  /// `void release(decoder)`.
  final Pointer<NativeFunction> release;

  const GstFrameSink({
    required this.decoder,
    required this.offer,
    required this.release,
  });
}

/// Why a camera shows nothing, as `rust/src/camera.rs` tells it.
enum GstCameraFailure {
  permissionDenied,
  noCamera,
  busy,
  unavailable,
  other;

  static GstCameraFailure fromJson(Object? json) =>
      values.where((failure) => failure.name == json).firstOrNull ?? other;
}

class GstCameraInfo {
  /// Valid for opening until the cameras are listed again.
  final String id;
  final String name;

  const GstCameraInfo({required this.id, required this.name});
}

/// The cameras found, or why none could be looked for.
class GstCameraListing {
  final List<GstCameraInfo> cameras;
  final GstCameraFailure? failure;

  const GstCameraListing(this.cameras, {this.failure});
}

sealed class GstCameraEvent {
  const GstCameraEvent();

  static GstCameraEvent? fromJson(Map<String, Object?> json) =>
      switch (json['type']) {
        'cameraStarted' => GstCameraStarted(
          Size(
            (json['width'] as int? ?? 0).toDouble(),
            (json['height'] as int? ?? 0).toDouble(),
          ),
        ),
        'cameraFailed' => GstCameraFailed(
          GstCameraFailure.fromJson(json['failure']),
        ),
        _ => null,
      };
}

/// The first frame is on its way to the preview.
final class GstCameraStarted extends GstCameraEvent {
  final Size size;

  const GstCameraStarted(this.size);
}

/// The camera stopped for good; it still has to be closed.
final class GstCameraFailed extends GstCameraEvent {
  final GstCameraFailure failure;

  const GstCameraFailed(this.failure);
}

/// One look for the cameras, which they are opened from until it is
/// released. Inside Flatpak it holds the camera portal's PipeWire remote,
/// and while the user has not answered the portal yet, releasing it takes
/// the question back. Cameras it opened keep running after.
class GstCameraLookup {
  /// Released before it was answered: no cameras, failing as other.
  final Future<GstCameraListing> listing;
  final GstCamera Function(String id, {GstFrameSink? frames}) _open;

  /// Lets go of the cameras' listing, or stops looking for them.
  final void Function() release;

  GstCameraLookup({
    required this.listing,
    required this._open,
    required this.release,
  });

  /// Opens the camera [id] of [listing], handing its frames to [frames] as
  /// well as to the preview. The camera owns [frames] from here on, even
  /// when it could not be opened.
  GstCamera open(String id, {GstFrameSink? frames}) =>
      _open(id, frames: frames);
}

/// An open camera. Its preview shows in a `Texture` of [textureId].
class GstCamera {
  final int? textureId;
  final Stream<GstCameraEvent> events;

  /// Stops the camera, which then lets go of the device and its frame sink.
  final void Function() close;

  GstCamera({
    required this.textureId,
    required this.events,
    required this.close,
  });
}
