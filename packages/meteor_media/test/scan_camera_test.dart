import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_media/meteor_media.dart';

const _channel = MethodChannel('cc.lxy.meteor/qr_camera');

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;

  // Every call of the file, as the channel resets the platform only once
  // in an isolate's life.
  final everyCall = <MethodCall>[];
  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall call) answer;

  setUp(() {
    calls = [];
    answer = (_) async => null;
    messenger.setMockMethodCallHandler(_channel, (call) {
      everyCall.add(call);
      calls.add(call);
      return answer(call);
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(_channel, null));

  Future<void> platformSays(String method, Map<String, Object?> event) =>
      messenger.handlePlatformMessage(
        _channel.name,
        _channel.codec.encodeMethodCall(MethodCall(method, event)),
        (_) {},
      );

  int sessionOf(MethodCall open) =>
      (open.arguments as Map<Object?, Object?>)['session']! as int;

  Future<(ScanCamera, MethodCall)> opened({int textureId = 7}) async {
    answer = (call) async => call.method == 'open' ? textureId : null;
    final camera = ScanCameras.open(
      '1',
      decoder: 0x1000,
      offer: 0x2000,
      release: 0x3000,
      releaseDecoder: () {},
    );
    await pumpEventQueue();
    return (camera, calls.lastWhere((call) => call.method == 'open'));
  }

  test('asks whether there is a camera without listing any', () async {
    answer = (call) async => call.method == 'hasCamera';

    expect(await ScanCameras.isPresent(), isTrue);

    expect(calls.map((call) => call.method), isNot(contains('list')));
  });

  test('a platform that cannot tell has no camera', () async {
    answer = (call) async => call.method == 'hasCamera'
        ? throw PlatformException(code: 'failed')
        : null;

    expect(await ScanCameras.isPresent(), isFalse);
  });

  test('lists the cameras by the platform\'s index and name', () async {
    answer = (call) async => switch (call.method) {
      'list' => {
        'cameras': [
          {'id': 1, 'name': 'Back camera'},
          {'id': 0, 'name': 'Front camera'},
        ],
      },
      _ => null,
    };

    final listing = await ScanCameras.list();

    expect(listing.cameras, [
      (id: '1', name: 'Back camera'),
      (id: '0', name: 'Front camera'),
    ]);
    expect(listing.failure, isNull);
    expect(listing.askInSettings, isFalse);
  });

  test(
    'cameras left open before a hot restart are closed once, first',
    () async {
      await ScanCameras.list();
      await ScanCameras.list();

      expect(everyCall.first.method, 'reset');
      expect(everyCall.where((call) => call.method == 'reset'), hasLength(1));
    },
  );

  test('a refusal names its reason and where to allow it', () async {
    const expected = {
      'permissionDenied': ScanCameraFailure.permissionDenied,
      'noCamera': ScanCameraFailure.noCamera,
      'busy': ScanCameraFailure.busy,
      'unavailable': ScanCameraFailure.unavailable,
      'failed': ScanCameraFailure.failed,
      'somethingNewer': ScanCameraFailure.failed,
    };
    for (final MapEntry(key: name, value: failure) in expected.entries) {
      for (final askInSettings in [true, false]) {
        answer = (_) async => {
          'cameras': <Object?>[],
          'problem': name,
          'askInSettings': askInSettings,
        };

        final listing = await ScanCameras.list();

        expect(listing.cameras, isEmpty);
        expect(listing.failure, failure, reason: name);
        expect(listing.askInSettings, askInSettings);
      }
    }
  });

  test(
    'a platform that cannot list says what kind of failure it was',
    () async {
      answer = (_) async => throw MissingPluginException();
      expect((await ScanCameras.list()).failure, ScanCameraFailure.unavailable);

      answer = (_) async => throw PlatformException(code: 'boom');
      expect((await ScanCameras.list()).failure, ScanCameraFailure.failed);
    },
  );

  test('opening hands the decoder over and learns the texture', () async {
    var released = 0;
    answer = (call) async => call.method == 'open' ? 7 : null;

    final camera = ScanCameras.open(
      '1',
      decoder: 0x1000,
      offer: 0x2000,
      release: 0x3000,
      releaseDecoder: () => released++,
    );
    expect(camera.textureId, isNull);
    await pumpEventQueue();

    final open = calls.singleWhere((call) => call.method == 'open');
    expect(open.arguments, {
      'session': sessionOf(open),
      'camera': 1,
      'decoder': 0x1000,
      'offer': 0x2000,
      'release': 0x3000,
    });
    expect(camera.textureId, 7);
    expect(released, 0, reason: 'the platform has the decoder now');

    camera.close();
    await pumpEventQueue();
    expect(calls.last.method, 'close');
    expect(calls.last.arguments, sessionOf(open));
    expect(released, 0);
  });

  test('each camera hears only its own events', () async {
    final (first, firstOpen) = await opened();
    final (second, secondOpen) = await opened(textureId: 8);
    expect(sessionOf(firstOpen), isNot(sessionOf(secondOpen)));
    final firstEvents = <ScanCameraEvent>[];
    final secondEvents = <ScanCameraEvent>[];
    first.events.listen(firstEvents.add);
    second.events.listen(secondEvents.add);

    await platformSays('started', {
      'session': sessionOf(secondOpen),
      'width': 960,
      'height': 1280,
      'quarterTurns': 1,
      'mirrored': true,
    });
    await platformSays('failed', {
      'session': sessionOf(firstOpen),
      'problem': 'busy',
    });
    await pumpEventQueue();

    final started = secondEvents.single as ScanCameraStarted;
    expect(started.size, const Size(960, 1280));
    expect(started.quarterTurns, 1);
    expect(started.mirrored, isTrue);
    expect(
      (firstEvents.single as ScanCameraFailed).failure,
      ScanCameraFailure.busy,
    );
    first.close();
    second.close();
  });

  test('a failure says whether only the settings give access back', () async {
    final (camera, open) = await opened();
    final events = <ScanCameraEvent>[];
    camera.events.listen(events.add);

    await platformSays('failed', {
      'session': sessionOf(open),
      'problem': 'permissionDenied',
      'askInSettings': true,
    });
    await pumpEventQueue();

    final failed = events.single as ScanCameraFailed;
    expect(failed.failure, ScanCameraFailure.permissionDenied);
    expect(failed.askInSettings, isTrue);
    camera.close();

    final (other, otherOpen) = await opened();
    final otherEvents = <ScanCameraEvent>[];
    other.events.listen(otherEvents.add);
    await platformSays('failed', {
      'session': sessionOf(otherOpen),
      'problem': 'permissionDenied',
    });
    await pumpEventQueue();
    expect((otherEvents.single as ScanCameraFailed).askInSettings, isFalse);
    other.close();
  });

  test('a turned display is reported again', () async {
    final (camera, open) = await opened();
    final events = <ScanCameraEvent>[];
    camera.events.listen(events.add);

    for (final (quarterTurns, width, height) in [
      (1, 960, 1280),
      (0, 1280, 960),
    ]) {
      await platformSays('started', {
        'session': sessionOf(open),
        'width': width,
        'height': height,
        'quarterTurns': quarterTurns,
        'mirrored': false,
      });
    }
    await pumpEventQueue();

    expect(
      [
        for (final event in events.cast<ScanCameraStarted>())
          event.quarterTurns,
      ],
      [1, 0],
    );
    expect((events.last as ScanCameraStarted).size, const Size(1280, 960));
    camera.close();
  });

  test('a closed camera hears nothing more and closes once', () async {
    final (camera, open) = await opened();
    var done = false;
    final events = <ScanCameraEvent>[];
    camera.events.listen(events.add, onDone: () => done = true);

    camera
      ..close()
      ..close();
    await platformSays('failed', {
      'session': sessionOf(open),
      'problem': 'failed',
    });
    await pumpEventQueue();

    expect(events, isEmpty);
    expect(done, isTrue);
    expect(calls.where((call) => call.method == 'close'), hasLength(1));
  });

  test('a decoder the platform never got is released here', () async {
    for (final (error, failure) in <(Exception, ScanCameraFailure)>[
      (MissingPluginException(), ScanCameraFailure.unavailable),
      (PlatformException(code: 'boom'), ScanCameraFailure.failed),
    ]) {
      var released = 0;
      answer = (call) async => call.method == 'open' ? throw error : null;

      final camera = ScanCameras.open(
        '0',
        decoder: 0x2000,
        offer: 0x2100,
        release: 0x2200,
        releaseDecoder: () => released++,
      );
      final events = <ScanCameraEvent>[];
      camera.events.listen(events.add);
      await pumpEventQueue();

      expect(released, 1, reason: '$error');
      expect((events.single as ScanCameraFailed).failure, failure);
      camera.close();
    }
  });

  test(
    'a camera closed before it was opened never reaches the platform',
    () async {
      var released = 0;
      await ScanCameras.list();
      calls.clear();

      ScanCameras.open(
        '0',
        decoder: 0x3000,
        offer: 0x3100,
        release: 0x3200,
        releaseDecoder: () => released++,
      ).close();
      await pumpEventQueue();

      expect(released, 1);
      expect(calls.where((call) => call.method == 'open'), isEmpty);
    },
  );

  test(
    'a camera that is not of the listing fails without the platform',
    () async {
      var released = 0;

      final camera = ScanCameras.open(
        'video0',
        decoder: 0x4000,
        offer: 0x4100,
        release: 0x4200,
        releaseDecoder: () => released++,
      );
      final events = <ScanCameraEvent>[];
      camera.events.listen(events.add);
      await pumpEventQueue();

      expect(released, 1);
      expect(
        (events.single as ScanCameraFailed).failure,
        ScanCameraFailure.noCamera,
      );
      expect(calls.where((call) => call.method == 'open'), isEmpty);
      camera.close();
    },
  );

  test('opens the system settings of the app', () async {
    await ScanCameras.openSettings();

    expect(calls.last.method, 'openSettings');
  });
}
