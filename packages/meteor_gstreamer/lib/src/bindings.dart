import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import 'camera.dart';

/// The C ABI of the Rust player, `rust/src/ffi.rs`.
final class GstBindings {
  GstBindings(DynamicLibrary library)
    : init = library
          .lookupFunction<
            Void Function(Pointer<Void>, Int64),
            void Function(Pointer<Void>, int)
          >('meteor_gst_init'),
      available = library.lookupFunction<Bool Function(), bool Function()>(
        'meteor_gst_available',
      ),
      _create = library
          .lookupFunction<
            Int64 Function(Int32, Pointer<Int64>),
            int Function(int, Pointer<Int64>)
          >('meteor_gst_create'),
      _open = library
          .lookupFunction<
            Void Function(Int64, Pointer<Utf8>),
            void Function(int, Pointer<Utf8>)
          >('meteor_gst_open'),
      play = library.lookupFunction<Void Function(Int64), void Function(int)>(
        'meteor_gst_play',
      ),
      pause = library.lookupFunction<Void Function(Int64), void Function(int)>(
        'meteor_gst_pause',
      ),
      seek = library
          .lookupFunction<Void Function(Int64, Int64), void Function(int, int)>(
            'meteor_gst_seek',
          ),
      setVolume = library
          .lookupFunction<
            Void Function(Int64, Double),
            void Function(int, double)
          >('meteor_gst_set_volume'),
      setRate = library
          .lookupFunction<
            Void Function(Int64, Double),
            void Function(int, double)
          >('meteor_gst_set_rate'),
      setLooping = library
          .lookupFunction<Void Function(Int64, Bool), void Function(int, bool)>(
            'meteor_gst_set_looping',
          ),
      position = library
          .lookupFunction<Int64 Function(Int64), int Function(int)>(
            'meteor_gst_position',
          ),
      dispose = library
          .lookupFunction<Void Function(Int64), void Function(int)>(
            'meteor_gst_dispose',
          ),
      _probeVideo = library
          .lookupFunction<
            Void Function(Int64, Pointer<Utf8>, Pointer<Utf8>),
            void Function(int, Pointer<Utf8>, Pointer<Utf8>)
          >('meteor_gst_probe_video'),
      cancelProbe = library
          .lookupFunction<Void Function(Int64), void Function(int)>(
            'meteor_gst_cancel_probe',
          ),
      hasCameras = library.providesSymbol('meteor_gst_list_cameras'),
      listCameras = _cameraFunction(
        library,
        (library) =>
            library.lookupFunction<Void Function(Int64), void Function(int)>(
              'meteor_gst_list_cameras',
            ),
        (_) => _noCameras(),
      ),
      cameraPresent = _cameraFunction(
        library,
        (library) =>
            library.lookupFunction<Void Function(Int64), void Function(int)>(
              'meteor_gst_camera_present',
            ),
        (_) => _noCameras(),
      ),
      releaseCameras = _cameraFunction(
        library,
        (library) =>
            library.lookupFunction<Void Function(Int64), void Function(int)>(
              'meteor_gst_cameras_release',
            ),
        (_) => _noCameras(),
      ),
      _openCamera = _cameraFunction(
        library,
        (library) =>
            library.lookupFunction<
              Int64 Function(
                Int64,
                Pointer<Utf8>,
                Pointer<Void>,
                Pointer<Void>,
                Pointer<Void>,
                Pointer<Int64>,
              ),
              int Function(
                int,
                Pointer<Utf8>,
                Pointer<Void>,
                Pointer<Void>,
                Pointer<Void>,
                Pointer<Int64>,
              )
            >('meteor_gst_camera_open'),
        (_, _, _, _, _, _) => _noCameras(),
      ),
      closeCamera = _cameraFunction(
        library,
        (library) =>
            library.lookupFunction<Void Function(Int64), void Function(int)>(
              'meteor_gst_camera_close',
            ),
        (_) => _noCameras(),
      );

  /// The library's function for cameras, which only the Linux library has.
  static T _cameraFunction<T extends Function>(
    DynamicLibrary library,
    T Function(DynamicLibrary) lookup,
    T missing,
  ) => library.providesSymbol('meteor_gst_list_cameras')
      ? lookup(library)
      : missing;

  static Never _noCameras() =>
      throw UnsupportedError('This platform has no GStreamer cameras');

  /// Stands in for the library in tests, with no GStreamer behind it.
  @visibleForTesting
  GstBindings.from({
    required this.init,
    required this.available,
    required this._create,
    required this._open,
    required this.play,
    required this.pause,
    required this.seek,
    required this.setVolume,
    required this.setRate,
    required this.setLooping,
    required this.position,
    required this.dispose,
    required this._probeVideo,
    required this.cancelProbe,
    required this.listCameras,
    required this.cameraPresent,
    required this.releaseCameras,
    required this._openCamera,
    required this.closeCamera,
    this.hasCameras = true,
  });

  /// Installs the isolate's port and starts loading GStreamer.
  final void Function(Pointer<Void> postCObject, int port) init;

  /// Whether GStreamer loaded, waiting for it to finish loading.
  final bool Function() available;
  final int Function(int kind, Pointer<Int64> textureId) _create;
  final void Function(int id, Pointer<Utf8> uri) _open;
  final void Function(int id) play;
  final void Function(int id) pause;
  final void Function(int id, int positionMs) seek;
  final void Function(int id, double volume) setVolume;
  final void Function(int id, double rate) setRate;
  final void Function(int id, bool looping) setLooping;
  final int Function(int id) position;
  final void Function(int id) dispose;
  final void Function(int request, Pointer<Utf8> uri, Pointer<Utf8> path)
  _probeVideo;

  /// Ends a probe, which then answers as failed.
  final void Function(int request) cancelProbe;

  /// Whether the library can list and open cameras; without, the camera
  /// functions must not be called.
  final bool hasCameras;

  /// Answers with a `cameras` event for [request].
  final void Function(int request) listCameras;

  /// Answers with a `cameraPresence` event for [request], without asking
  /// the user for access.
  final void Function(int request) cameraPresent;

  /// Lets go of the listing [request], or stops it looking.
  final void Function(int request) releaseCameras;
  final int Function(
    int listing,
    Pointer<Utf8> device,
    Pointer<Void> decoder,
    Pointer<Void> offer,
    Pointer<Void> release,
    Pointer<Int64> textureId,
  )
  _openCamera;
  final void Function(int id) closeCamera;

  /// Returns the player id, 0 when none could be made, and the texture id
  /// of a video player.
  (int, int?) create({required bool video}) {
    final textureId = calloc<Int64>();
    try {
      final id = _create(video ? 0 : 1, textureId);
      return (id, video && textureId.value >= 0 ? textureId.value : null);
    } finally {
      calloc.free(textureId);
    }
  }

  void open(int id, String uri) {
    final native = uri.toNativeUtf8();
    try {
      _open(id, native);
    } finally {
      calloc.free(native);
    }
  }

  void probeVideo(int request, String uri, String thumbnailPath) {
    final nativeUri = uri.toNativeUtf8();
    final nativePath = thumbnailPath.toNativeUtf8();
    try {
      _probeVideo(request, nativeUri, nativePath);
    } finally {
      calloc.free(nativeUri);
      calloc.free(nativePath);
    }
  }

  /// Returns the camera's id and its preview's texture id. The camera owns
  /// [frames] from here on, and reports how it went as events.
  (int, int?) openCamera(int listing, String device, GstFrameSink? frames) {
    final nativeDevice = device.toNativeUtf8();
    final textureId = calloc<Int64>();
    try {
      final id = _openCamera(
        listing,
        nativeDevice,
        frames?.decoder ?? nullptr,
        frames?.offer.cast() ?? nullptr,
        frames?.release.cast() ?? nullptr,
        textureId,
      );
      return (id, textureId.value >= 0 ? textureId.value : null);
    } finally {
      calloc.free(nativeDevice);
      calloc.free(textureId);
    }
  }
}
