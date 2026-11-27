import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/push_gateway.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/push/push_provider.dart';
import 'package:meteor/services/push/unified_push/push_gateway_choice.dart';
import 'package:meteor/services/push/unified_push/unified_push_provider.dart';
import 'package:meteor_unifiedpush/meteor_unifiedpush.dart';

import '../../support/fake_unified_push_connector.dart';

const _gateway = 'http://127.0.0.1:9/_matrix/push/v1/notify';

const _ntfy = UnifiedPushDistributor(id: 'io.heckel.ntfy', name: 'ntfy');
const _other = UnifiedPushDistributor(id: 'org.other', name: 'Other');

void main() {
  late Directory dataDir;

  setUp(() async {
    dataDir = await Directory.systemTemp.createTemp('unified_push_provider');
  });

  tearDown(() => dataDir.delete(recursive: true));

  UnifiedPushProvider providerOf(FakeUnifiedPushConnector connector) {
    final provider = UnifiedPushProvider(
      connector: connector,
      gateways: PushGatewayChoice(
        dataDir: dataDir.path,
        defaultGateway: 'http://127.0.0.1:7/_matrix/push/v1/notify',
        discover: (_) async => const PushGateway(gatewayUrl: _gateway),
      ),
    );
    addTearDown(provider.stop);
    return provider;
  }

  test('registers with the only distributor and gives its endpoint with '
      'the gateway found for it', () async {
    final connector = FakeUnifiedPushConnector([_ntfy]);
    final provider = providerOf(connector);
    final endpoint = provider.endpointChanges.first;

    await provider.start();

    expect(connector.calls, ['register io.heckel.ntfy']);
    expect(
      [await endpoint],
      [
        const PushEndpoint(
          pushkey: 'http://127.0.0.1:9/up/first',
          appId: 'cc.lxy.meteor',
          gatewayUrl: _gateway,
        ),
      ],
    );
    expect(provider.state.value.phase, UnifiedPushPhase.registered);
  });

  test('waits for a choice among several distributors', () async {
    final connector = FakeUnifiedPushConnector([_ntfy, _other]);
    final provider = providerOf(connector);

    await provider.start();
    expect(connector.calls, isEmpty);
    expect(provider.state.value.phase, UnifiedPushPhase.chooseDistributor);
    expect(provider.state.value.distributors, [_ntfy, _other]);

    final endpoint = provider.endpointChanges.first;
    await provider.choose('org.other');
    await endpoint;

    expect(connector.calls, ['register org.other']);
    expect(provider.state.value.phase, UnifiedPushPhase.registered);
  });

  test('says that a distributor has to be installed first', () async {
    final provider = providerOf(FakeUnifiedPushConnector([]));

    await provider.start();

    expect(provider.state.value.phase, UnifiedPushPhase.noDistributor);
  });

  test('registers again with the chosen distributor on every start, without '
      'giving the same endpoint twice', () async {
    final connector = FakeUnifiedPushConnector(
      [_ntfy, _other],
      chosen: 'org.other',
      registeredEndpoint: 'http://127.0.0.1:9/up/first',
    );
    final provider = providerOf(connector);
    final endpoints = <PushEndpoint>[];
    provider.endpointChanges.listen(endpoints.add);

    await provider.start();
    final current = await provider.currentEndpoint();
    connector.emit(const UnifiedPushNewEndpoint('http://127.0.0.1:9/up/first'));
    await provider.idle;

    expect(connector.calls, ['register org.other']);
    expect(current?.pushkey, 'http://127.0.0.1:9/up/first');
    expect(endpoints, isEmpty);
  });

  test('gives a changed endpoint', () async {
    final connector = FakeUnifiedPushConnector([_ntfy]);
    final provider = providerOf(connector);
    final endpoints = <String>[];
    provider.endpointChanges.listen((e) => endpoints.add(e.pushkey));
    final first = provider.endpointChanges.first;
    await provider.start();
    await first;

    final second = provider.endpointChanges.first;
    connector
      ..registeredEndpoint = 'http://127.0.0.1:9/up/second'
      ..emit(const UnifiedPushNewEndpoint('http://127.0.0.1:9/up/second'));
    await second;

    expect(endpoints, [
      'http://127.0.0.1:9/up/first',
      'http://127.0.0.1:9/up/second',
    ]);
  });

  test('tells of a registration the distributor ended', () async {
    final connector = FakeUnifiedPushConnector([_ntfy]);
    final provider = providerOf(connector);
    var losses = 0;
    provider.endpointLosses.listen((_) => losses++);
    final given = provider.endpointChanges.first;
    await provider.start();
    await given;
    losses = 0;

    connector
      ..registeredEndpoint = null
      ..emit(const UnifiedPushUnregistered());
    await provider.idle;

    expect(losses, 1);
    expect(provider.state.value.phase, UnifiedPushPhase.chooseDistributor);
  });

  test('tells on start of a registration that ended while the app was not '
      'running', () async {
    final connector = FakeUnifiedPushConnector([
      _ntfy,
    ], chosen: 'io.heckel.ntfy')..endpointOnRegister = null;
    final provider = providerOf(connector);
    var losses = 0;
    provider.endpointLosses.listen((_) => losses++);

    await provider.start();
    await provider.idle;

    expect(losses, 1);
  });

  test(
    'registers again after the endpoint was given up for a logout',
    () async {
      final connector = FakeUnifiedPushConnector([_ntfy]);
      final provider = providerOf(connector);
      final endpoints = <String>[];
      provider.endpointChanges.listen((e) => endpoints.add(e.pushkey));
      final first = provider.endpointChanges.first;
      await provider.start();
      await first;

      await provider.invalidateEndpoint();
      final again = provider.endpointChanges.first;
      expect(await provider.currentEndpoint(), isNull);
      await again;

      expect(connector.calls, [
        'register io.heckel.ntfy',
        'unregister',
        'register io.heckel.ntfy',
      ]);
      expect(endpoints, [
        'http://127.0.0.1:9/up/first',
        'http://127.0.0.1:9/up/first',
      ]);
    },
  );

  test('shows why the distributor turned the registration down', () async {
    final connector = FakeUnifiedPushConnector([_ntfy])
      ..endpointOnRegister = null;
    final provider = providerOf(connector);
    await provider.start();

    connector.emit(const UnifiedPushRegistrationFailed('NETWORK'));
    await provider.idle;

    expect(provider.state.value.phase, UnifiedPushPhase.failed);
    expect(provider.state.value.failureReason, 'NETWORK');
  });

  test('a distributor whose server does not answer keeps the gateway it '
      'had', () async {
    final connector = FakeUnifiedPushConnector([_ntfy]);
    var answers = <Object>[
      const PushGateway(gatewayUrl: _gateway),
      const HubException('down', code: HubErrorCode.network),
    ];
    PushGatewayChoice gateways() => PushGatewayChoice(
      dataDir: dataDir.path,
      defaultGateway: 'http://127.0.0.1:7/_matrix/push/v1/notify',
      discover: (_) async {
        final answer = answers.removeAt(0);
        if (answer is HubException) throw answer;
        return answer as PushGateway;
      },
    );
    final first = UnifiedPushProvider(
      connector: connector,
      gateways: gateways(),
    );
    await first.start();
    await first.idle;
    await first.stop();

    final second = UnifiedPushProvider(
      connector: connector,
      gateways: gateways(),
    );
    addTearDown(second.stop);
    await second.start();

    expect((await second.currentEndpoint())?.gatewayUrl, _gateway);
  });

  group('with gateways found only when the test lets them', () {
    late Map<String, Completer<PushGateway>> discoveries;

    UnifiedPushProvider heldProvider(FakeUnifiedPushConnector connector) {
      discoveries = {};
      final provider = UnifiedPushProvider(
        connector: connector,
        gateways: PushGatewayChoice(
          dataDir: dataDir.path,
          defaultGateway: 'http://127.0.0.1:7/_matrix/push/v1/notify',
          discover: (endpoint) =>
              (discoveries[endpoint] ??= Completer<PushGateway>()).future,
        ),
      );
      addTearDown(provider.stop);
      return provider;
    }

    /// Lets the gateway of [endpoint] be found, which the test may do before
    /// it is looked for.
    void found(String endpoint) {
      (discoveries[endpoint] ??= Completer<PushGateway>()).complete(
        const PushGateway(gatewayUrl: _gateway),
      );
    }

    test('gives no endpoint the distributor took back while its gateway was '
        'looked for', () async {
      final connector = FakeUnifiedPushConnector([_ntfy])
        ..endpointOnRegister = null;
      final provider = heldProvider(connector);
      final given = <String>[];
      var losses = 0;
      provider.endpointChanges.listen((e) => given.add(e.pushkey));
      await provider.start();
      provider.endpointLosses.listen((_) => losses++);

      connector
        ..registeredEndpoint = 'http://127.0.0.1:9/up/a'
        ..emit(const UnifiedPushNewEndpoint('http://127.0.0.1:9/up/a'));
      connector
        ..registeredEndpoint = null
        ..emit(const UnifiedPushUnregistered());
      found('http://127.0.0.1:9/up/a');
      await provider.idle;

      expect(given, isEmpty);
      expect(losses, 1);
      expect(provider.state.value.phase, UnifiedPushPhase.chooseDistributor);
    });

    test('of two endpoints in a row, gives the later one only', () async {
      final connector = FakeUnifiedPushConnector([_ntfy])
        ..endpointOnRegister = null;
      final provider = heldProvider(connector);
      final given = <String>[];
      provider.endpointChanges.listen((e) => given.add(e.pushkey));
      await provider.start();

      connector
        ..registeredEndpoint = 'http://127.0.0.1:9/up/a'
        ..emit(const UnifiedPushNewEndpoint('http://127.0.0.1:9/up/a'));
      connector
        ..registeredEndpoint = 'http://127.0.0.1:9/up/b'
        ..emit(const UnifiedPushNewEndpoint('http://127.0.0.1:9/up/b'));
      final later = provider.endpointChanges.first;
      found('http://127.0.0.1:9/up/b');
      found('http://127.0.0.1:9/up/a');

      expect((await later).pushkey, 'http://127.0.0.1:9/up/b');
      await provider.idle;
      expect(given, ['http://127.0.0.1:9/up/b']);
    });

    test('a distributor confirming the endpoint on start while it is given '
        'out does not have it given twice', () async {
      final connector = FakeUnifiedPushConnector(
        [_ntfy],
        chosen: 'io.heckel.ntfy',
        registeredEndpoint: 'http://127.0.0.1:9/up/a',
      );
      final provider = heldProvider(connector);
      final given = <String>[];
      provider.endpointChanges.listen((e) => given.add(e.pushkey));
      await provider.start();

      final current = provider.currentEndpoint();
      connector.emit(const UnifiedPushNewEndpoint('http://127.0.0.1:9/up/a'));
      found('http://127.0.0.1:9/up/a');

      expect((await current)?.pushkey, 'http://127.0.0.1:9/up/a');
      await provider.idle;
      expect(given, isEmpty);
    });
  });

  test('choosing another distributor gives up the endpoint of the one '
      'before', () async {
    final connector = FakeUnifiedPushConnector([
      _ntfy,
      _other,
    ], chosen: 'io.heckel.ntfy');
    final provider = providerOf(connector);
    var losses = 0;
    final first = provider.endpointChanges.first;
    await provider.start();
    await first;
    provider.endpointLosses.listen((_) => losses++);

    connector.endpointOnRegister = null;
    connector.registeredEndpoint = null;
    await provider.choose('org.other');
    await provider.idle;

    expect(losses, 1);
    expect(connector.calls.last, 'register org.other');
  });

  test('choosing the same distributor again keeps its endpoint', () async {
    final connector = FakeUnifiedPushConnector([
      _ntfy,
    ], chosen: 'io.heckel.ntfy');
    final provider = providerOf(connector);
    var losses = 0;
    final first = provider.endpointChanges.first;
    await provider.start();
    await first;
    provider.endpointLosses.listen((_) => losses++);

    await provider.choose('io.heckel.ntfy');
    await provider.idle;

    expect(losses, 0);
  });

  test('a registration the distributor ended is not made again on start, '
      'even with one distributor', () async {
    final connector = FakeUnifiedPushConnector([_ntfy])..ended = true;
    final provider = providerOf(connector);

    await provider.start();

    expect(connector.calls, isEmpty);
    expect(provider.state.value.phase, UnifiedPushPhase.chooseDistributor);
    expect(provider.state.value.ended, isTrue);

    await provider.refresh();
    expect(connector.calls, isEmpty);
  });

  test('says when the platform cannot be reached and starts again once it '
      'can', () async {
    final connector = FakeUnifiedPushConnector([_ntfy])..unavailable = 'no bus';
    final provider = providerOf(connector);

    await provider.start();
    expect(provider.state.value.phase, UnifiedPushPhase.unavailable);

    connector.unavailable = null;
    final given = provider.endpointChanges.first;
    await provider.start();

    expect((await given).pushkey, 'http://127.0.0.1:9/up/first');
    expect(connector.calls, ['register io.heckel.ntfy']);
  });

  test('registers again once the distributor that could not be reached is '
      'back', () async {
    final connector = FakeUnifiedPushConnector([
      _ntfy,
    ], chosen: 'io.heckel.ntfy')..endpointOnRegister = null;
    final provider = providerOf(connector);
    await provider.start();
    connector.emit(
      const UnifiedPushRegistrationFailed(
        UnifiedPushRegistrationFailed.unreachable,
      ),
    );
    await provider.idle;
    expect(provider.state.value.phase, UnifiedPushPhase.failed);

    connector.emit(const UnifiedPushDistributorBack());
    await provider.idle;

    expect(connector.calls, [
      'register io.heckel.ntfy',
      'register io.heckel.ntfy',
    ]);
  });

  test('lets go of the connector when stopped', () async {
    final connector = FakeUnifiedPushConnector([_ntfy]);
    final provider = providerOf(connector);
    await provider.start();

    await provider.stop();

    expect(connector.calls.last, 'close');
    expect(UnifiedPushProvider.running.value, isNull);
  });
}
