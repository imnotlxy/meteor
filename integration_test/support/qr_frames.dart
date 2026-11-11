import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ffi/ffi.dart';
import 'package:meteor/services/native/qr_decoder.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';

/// A grayscale picture, one byte per pixel, rows without padding.
typedef GrayFrame = ({Uint8List pixels, int width, int height});

/// Reads [frame] with the app's own QR decoder, as a camera's frame would be.
Future<Uint8List> decodeQrFrame(GrayFrame frame) async {
  final decoder = QrDecoder.start()!;
  try {
    final read = decoder.codes.first;
    final handle = decoder.handleForCamera();
    try {
      final offer = handle.offer
          .cast<
            NativeFunction<
              Bool Function(
                Pointer<Void>,
                Pointer<Uint8>,
                Size,
                Uint32,
                Uint32,
                Size,
              )
            >
          >()
          .asFunction<
            bool Function(Pointer<Void>, Pointer<Uint8>, int, int, int, int)
          >();
      final data = malloc<Uint8>(frame.pixels.length);
      data.asTypedList(frame.pixels.length).setAll(0, frame.pixels);
      final taken = offer(
        handle.decoder,
        data,
        frame.pixels.length,
        frame.width,
        frame.height,
        frame.width,
      );
      malloc.free(data);
      if (!taken) {
        throw StateError('a new decoder refused its first frame');
      }
    } finally {
      QrDecoder.releaseHandle(handle);
    }
    return (await read).bytes;
  } finally {
    decoder.dispose();
  }
}

/// Paints a QR code's modules black on white, with the quiet zone the
/// standard asks for, [scale] pixels per module.
GrayFrame paintQrModules(
  ({int size, List<bool> modules}) code, {
  int scale = 4,
}) {
  const quietZone = 4;
  final side = (code.size + 2 * quietZone) * scale;
  final pixels = Uint8List(side * side)..fillRange(0, side * side, 0xff);
  for (var y = 0; y < side; y++) {
    for (var x = 0; x < side; x++) {
      final row = y ~/ scale - quietZone;
      final column = x ~/ scale - quietZone;
      final inside =
          row >= 0 && row < code.size && column >= 0 && column < code.size;
      if (inside && code.modules[row * code.size + column]) {
        pixels[y * side + x] = 0;
      }
    }
  }
  return (pixels: pixels, width: side, height: side);
}

/// Turns RGBA pixels into the luma a camera hands the decoder.
GrayFrame grayFromRgba(Uint8List rgba, int width, int height) {
  final pixels = Uint8List(width * height);
  for (var i = 0; i < pixels.length; i++) {
    final red = rgba[4 * i];
    final green = rgba[4 * i + 1];
    final blue = rgba[4 * i + 2];
    pixels[i] = (299 * red + 587 * green + 114 * blue) ~/ 1000;
  }
  return (pixels: pixels, width: width, height: height);
}

/// A camera that sees only what a scenario holds up to it, and reads it with
/// the app's own decoder, so the app's scanner gets what a real camera of
/// that picture would give it.
class HeldUpQrCamera implements QrCameraBackend {
  final _sessions = <_HeldUpSession>[];

  /// Holds [frame] up to every open camera.
  Future<void> holdUp(GrayFrame frame) async {
    final code = await decodeQrFrame(frame);
    for (final session in _sessions.where((session) => !session.closed)) {
      session.seen.add(ScannedQrCode(text: '', bytes: code));
    }
  }

  bool get isOpen => _sessions.any((session) => !session.closed);

  @override
  Future<bool> isCameraPresent() async => true;

  @override
  QrCameraLookup listCameras() => _Lookup(this);
}

class _Lookup implements QrCameraLookup {
  _Lookup(this._camera);

  final HeldUpQrCamera _camera;

  @override
  Future<QrCameraListing> get listing async =>
      const QrCameraListing([QrCamera(id: 'held-up', name: 'Held-up camera')]);

  @override
  QrCameraSession open(QrCamera camera) {
    final session = _HeldUpSession();
    _camera._sessions.add(session);
    return session;
  }

  @override
  void release() {}
}

class _HeldUpSession implements QrCameraSession {
  final seen = StreamController<ScannedQrCode>.broadcast();
  bool closed = false;

  @override
  int? get textureId => 1;

  @override
  Stream<QrCameraEvent> get events =>
      Stream.value(const QrCameraStarted(ui.Size(640, 480)));

  @override
  Stream<ScannedQrCode> get codes => seen.stream;

  @override
  void close() => closed = true;
}

/// A backend that says there is no camera.
class NoQrCamera implements QrCameraBackend {
  @override
  Future<bool> isCameraPresent() async => false;

  @override
  QrCameraLookup listCameras() =>
      throw StateError('the app looked for a camera it was told is not there');
}
