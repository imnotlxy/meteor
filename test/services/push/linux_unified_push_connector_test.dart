import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/push/unified_push/linux_unified_push_connector.dart';
import 'package:meteor_unifiedpush/meteor_unifiedpush.dart';

import '../../support/fake_native.dart';

/// What the app makes of what Rust says of UnifiedPush on Linux; the D-Bus
/// side is tested in `native/meteor-dbus/src/unifiedpush`.
void main() {
  late FakeNative native;
  late LinuxUnifiedPushConnector connector;

  setUp(() {
    native = FakeNative(
      responses: {
        'unified_push_distributors': {
          'available': true,
          'distributors': [
            {'id': 'org.unifiedpush.Distributor.test', 'name': 'test'},
          ],
        },
        'unified_push_registration': {
          'distributor': 'org.unifiedpush.Distributor.test',
          'endpoint': 'https://up.example/1',
          'ended': false,
        },
        'unified_push_register': {'available': true},
        'unified_push_unregister': {'available': true},
      },
    );
    MeteorNative.instanceForTesting = native;
    connector = LinuxUnifiedPushConnector(dataDir: '/data');
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  test('lists the distributors on the bus', () async {
    expect(await connector.distributors(), [
      const UnifiedPushDistributor(
        id: 'org.unifiedpush.Distributor.test',
        name: 'test',
      ),
    ]);
    expect(native.argsOf('unified_push_distributors').single, {
      'dataDir': '/data',
    });
  });

  test('reads the registration as Rust keeps it, every time', () async {
    expect(await connector.distributor(), 'org.unifiedpush.Distributor.test');
    expect(await connector.endpoint(), 'https://up.example/1');
    expect(await connector.registrationEnded(), isFalse);
    expect(native.argsOf('unified_push_registration'), hasLength(3));
  });

  test('registers with the distributor chosen', () async {
    await connector.register('org.unifiedpush.Distributor.test');

    expect(native.argsOf('unified_push_register').single, {
      'dataDir': '/data',
      'distributor': 'org.unifiedpush.Distributor.test',
    });
  });

  test('a bus that cannot be reached is unavailable, not a failure', () async {
    native.responses
      ..['unified_push_distributors'] = {
        'available': false,
        'distributors': <Object?>[],
      }
      ..['unified_push_register'] = {'available': false}
      ..['unified_push_unregister'] = {'available': false};

    await expectLater(
      connector.distributors(),
      throwsA(isA<UnifiedPushUnavailable>()),
    );
    await expectLater(
      connector.register('org.unifiedpush.Distributor.test'),
      throwsA(isA<UnifiedPushUnavailable>()),
    );
    await expectLater(
      connector.unregister(),
      throwsA(isA<UnifiedPushUnavailable>()),
    );
  });

  test('a hub that can\'t answer is unavailable', () async {
    native.responses['unified_push_registration'] = FakeNative.notFaked;

    await expectLater(
      connector.endpoint(),
      throwsA(isA<UnifiedPushUnavailable>()),
    );
  });

  test('tells what the distributor says', () async {
    final told = connector.events.take(4).toList();

    for (final news in [
      {'news': 'newEndpoint', 'endpoint': 'https://up.example/2'},
      {'news': 'unregistered'},
      {'news': 'registrationFailed', 'reason': 'NAME_TAKEN'},
      {'news': 'distributorBack'},
    ]) {
      native.emit('unified_push', news);
    }

    final events = await told;
    expect(
      (events[0] as UnifiedPushNewEndpoint).endpoint,
      'https://up.example/2',
    );
    expect(events[1], isA<UnifiedPushUnregistered>());
    expect(
      (events[2] as UnifiedPushRegistrationFailed).reason,
      UnifiedPushRegistrationFailed.nameTaken,
    );
    expect(events[3], isA<UnifiedPushDistributorBack>());
  });

  test('lets go of the name when closed', () async {
    await connector.close();

    expect(native.commandNames, ['unified_push_close']);
  });
}
