import 'dart:ffi' hide Size;
import 'dart:ui' show Size;

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_gstreamer/meteor_gstreamer.dart';

import 'fake_rust.dart';

void main() {
  late FakeRust rust;

  setUp(() => rust = FakeRust());
  tearDown(() => rust.close());

  test('a look for a camera answers its own request', () async {
    final first = rust.backend.isCameraPresent();
    final second = rust.backend.isCameraPresent();
    expect(rust.cameraPresenceRequests, [1, 2]);

    rust.postRaw({'type': 'cameraPresence', 'request': 2, 'present': false});
    rust.postRaw({'type': 'cameraPresence', 'request': 1, 'present': true});

    expect(await first, isTrue);
    expect(await second, isFalse);
    expect(rust.cameraListings, isEmpty);
  });

  test('a look for a camera leaves loading GStreamer to Rust', () async {
    final present = rust.backend.isCameraPresent();

    expect(rust.cameraPresenceRequests, [1]);
    expect(rust.availabilityWaits, 0);
    rust.postRaw({'type': 'cameraPresence', 'request': 1, 'present': true});
    expect(await present, isTrue);
  });

  test('a library without cameras has none present', () async {
    final rust = FakeRust(hasCameras: false);
    addTearDown(rust.close);

    expect(await rust.backend.isCameraPresent(), isFalse);
    expect(rust.cameraPresenceRequests, isEmpty);
  });

  test('a listing answers its own request', () async {
    final first = rust.backend.listCameras();
    final second = rust.backend.listCameras();
    expect(rust.cameraListings, [1, 2]);

    rust.postRaw({
      'type': 'cameras',
      'request': 2,
      'cameras': <Object>[],
      'failure': 'permissionDenied',
    });
    rust.postRaw({
      'type': 'cameras',
      'request': 1,
      'cameras': [
        {'id': '4', 'name': 'Integrated Camera'},
      ],
      'failure': null,
    });

    final listed = await first.listing;
    expect(listed.failure, isNull);
    expect(listed.cameras.single.id, '4');
    expect(listed.cameras.single.name, 'Integrated Camera');
    expect((await second.listing).failure, GstCameraFailure.permissionDenied);
  });

  test('a library built without cameras has none, and is not asked', () async {
    final rust = FakeRust(hasCameras: false);
    addTearDown(rust.close);

    final lookup = rust.backend.listCameras();
    final camera = lookup.open('4');

    expect((await lookup.listing).failure, GstCameraFailure.unavailable);
    expect(camera.textureId, isNull);
    expect(
      await camera.events.first,
      isA<GstCameraFailed>().having(
        (event) => event.failure,
        'failure',
        GstCameraFailure.unavailable,
      ),
    );
    expect(rust.cameraListings, isEmpty);
    expect(rust.openedCameraListings, isEmpty);
  });

  test('a lookup opens its cameras from its own listing', () {
    final first = rust.backend.listCameras();
    final second = rust.backend.listCameras();

    second.open('4').close();
    first.open('4').close();

    expect(rust.openedCameraListings, [2, 1]);
  });

  test('releasing a lookup tells Rust once and ends its wait', () async {
    final lookup = rust.backend.listCameras();

    lookup
      ..release()
      ..release();

    expect(rust.releasedCameraListings, [1]);
    final listed = await lookup.listing;
    expect(listed.cameras, isEmpty);
    expect(listed.failure, GstCameraFailure.other);

    rust.postRaw({
      'type': 'cameras',
      'request': 1,
      'cameras': [
        {'id': '4', 'name': 'Late'},
      ],
      'failure': null,
    });
    await pumpEventQueue();
  });

  test('a camera hears only its own events and stops in Rust once', () async {
    final lookup = rust.backend.listCameras();
    final camera = lookup.open(
      '4',
      frames: GstFrameSink(
        decoder: Pointer.fromAddress(0x10),
        offer: Pointer.fromAddress(0x20),
        release: Pointer.fromAddress(0x30),
      ),
    );
    final other = lookup.open('5');
    expect(camera.textureId, 7);
    expect(rust.openedCameraFrames, [0x10, 0]);
    final events = <GstCameraEvent>[];
    camera.events.listen(events.add);

    rust.postRaw({
      'type': 'cameraStarted',
      'camera': 1,
      'width': 640,
      'height': 480,
    });
    rust.postRaw({'type': 'cameraFailed', 'camera': 2, 'failure': 'busy'});
    rust.postRaw({'type': 'cameraFailed', 'camera': 1, 'failure': 'busy'});
    await pumpEventQueue();

    expect(events, hasLength(2));
    expect((events[0] as GstCameraStarted).size, const Size(640, 480));
    expect((events[1] as GstCameraFailed).failure, GstCameraFailure.busy);

    camera.close();
    camera.close();
    other.close();
    expect(rust.closedCameras, [1, 2]);
    expect(rust.backend.openCameraCount, 0);
  });

  test('an unknown failure reads as other', () {
    expect(GstCameraFailure.fromJson('melted'), GstCameraFailure.other);
  });
}
