import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' show Size;

import 'package:meteor/services/native/qr_decoder.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';

/// One camera that starts at once and reads whatever the test [show]s it.
class FakeQrCamera implements QrCameraBackend {
  FakeQrCamera({this.present = true});

  final bool present;
  int lookups = 0;

  /// How many times a camera was opened.
  int get opens => _sessions.length;
  final _sessions = <_Session>[];

  /// The code the open camera reads next.
  void show(List<int> bytes) {
    for (final session in _sessions.where((session) => !session.closed)) {
      session.seen.add(
        ScannedQrCode(text: '', bytes: Uint8List.fromList(bytes)),
      );
    }
  }

  bool get isOpen => _sessions.any((session) => !session.closed);

  @override
  Future<bool> isCameraPresent() async => present;

  @override
  QrCameraLookup listCameras() {
    lookups++;
    return _Lookup(this);
  }
}

class _Lookup implements QrCameraLookup {
  _Lookup(this._camera);

  final FakeQrCamera _camera;

  @override
  Future<QrCameraListing> get listing async =>
      const QrCameraListing([QrCamera(id: '1', name: 'Fake camera')]);

  @override
  QrCameraSession open(QrCamera camera) {
    final session = _Session();
    _camera._sessions.add(session);
    return session;
  }

  @override
  void release() {}
}

class _Session implements QrCameraSession {
  final seen = StreamController<ScannedQrCode>.broadcast();
  bool closed = false;

  @override
  int? get textureId => 1;

  @override
  Stream<QrCameraEvent> get events =>
      Stream.value(const QrCameraStarted(Size(640, 480)));

  @override
  Stream<ScannedQrCode> get codes => seen.stream;

  @override
  void close() => closed = true;
}
