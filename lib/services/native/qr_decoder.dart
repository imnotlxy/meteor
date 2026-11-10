/// The hub's QR code decoder (`native/hub/src/ffi/qr.rs`), which camera
/// backends hand their frames to without passing through Dart.
@DefaultAsset('package:meteor/hub')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

/// A QR code a camera saw.
class ScannedQrCode {
  /// The content as text, in the character set the code declares.
  final String text;

  /// The content as the code stores it, for codes that carry binary data,
  /// such as Matrix verification codes.
  final Uint8List bytes;

  const ScannedQrCode({required this.text, required this.bytes});

  static ScannedQrCode? fromJson(Object? json) => switch (json) {
    {'text': final String text, 'bytes': final List<Object?> bytes} =>
      ScannedQrCode(
        text: text,
        bytes: Uint8List.fromList([
          for (final byte in bytes)
            if (byte is int) byte,
        ]),
      ),
    _ => null,
  };
}

/// A handle to a decoder for a camera backend to own, with the functions it
/// offers frames to and gives the handle up with.
typedef QrDecoderHandle = ({
  Pointer<Void> decoder,
  Pointer<NativeFunction> offer,
  Pointer<NativeFunction> release,
});

/// One decoder thread in Rust, reporting what it reads on [codes]. Frames
/// reach it through the handles [handleForCamera] gives out; it stops once
/// they and this object are all released.
class QrDecoder {
  QrDecoder._(this._port, this._handle) {
    _port.listen((message) {
      if (message is! String) {
        return;
      }
      final code = ScannedQrCode.fromJson(jsonDecode(message));
      if (code != null) {
        _codes.add(code);
      }
    });
  }

  /// Null when the decoder's thread could not start.
  static QrDecoder? start() {
    final port = ReceivePort('meteor_qr_decoder');
    final handle = _meteorQrDecoderNew(port.sendPort.nativePort);
    if (handle == nullptr) {
      port.close();
      return null;
    }
    return QrDecoder._(port, handle);
  }

  final ReceivePort _port;
  Pointer<Void> _handle;
  final StreamController<ScannedQrCode> _codes = StreamController.broadcast();

  /// Each code once in a row, as the decoder reads it.
  Stream<ScannedQrCode> get codes => _codes.stream;

  QrDecoderHandle handleForCamera() => (
    decoder: _meteorQrDecoderRetain(_handle),
    offer:
        Native.addressOf<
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
            >(_meteorQrDecoderOffer)
            .cast(),
    release: Native.addressOf<NativeFunction<Void Function(Pointer<Void>)>>(
      _meteorQrDecoderRelease,
    ).cast(),
  );

  /// Gives up a handle of [handleForCamera] that no camera took.
  static void releaseHandle(QrDecoderHandle handle) =>
      _meteorQrDecoderRelease(handle.decoder);

  void dispose() {
    if (_handle == nullptr) {
      return;
    }
    _meteorQrDecoderRelease(_handle);
    _handle = nullptr;
    _port.close();
    unawaited(_codes.close());
  }
}

@Native<Pointer<Void> Function(Int64)>(symbol: 'meteor_qr_decoder_new')
external Pointer<Void> _meteorQrDecoderNew(int port);

@Native<Pointer<Void> Function(Pointer<Void>)>(
  symbol: 'meteor_qr_decoder_retain',
  isLeaf: true,
)
external Pointer<Void> _meteorQrDecoderRetain(Pointer<Void> decoder);

@Native<Void Function(Pointer<Void>)>(symbol: 'meteor_qr_decoder_release')
external void _meteorQrDecoderRelease(Pointer<Void> decoder);

@Native<
  Bool Function(Pointer<Void>, Pointer<Uint8>, Size, Uint32, Uint32, Size)
>(symbol: 'meteor_qr_decoder_offer')
external bool _meteorQrDecoderOffer(
  Pointer<Void> decoder,
  Pointer<Uint8> data,
  int len,
  int width,
  int height,
  int stride,
);
