import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_gstreamer/meteor_gstreamer.dart';
import 'package:meteor_gstreamer/src/backend.dart';

void main() {
  test('registering opens the backend, so a hot restart cleans up at once', () {
    expect(GstBackend.opened, isNull);

    MeteorGstreamer.registerWith();

    expect(GstBackend.opened, isNotNull);
  });
}
