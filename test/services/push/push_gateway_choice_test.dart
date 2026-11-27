import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/push_gateway.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/push/unified_push/push_gateway_choice.dart';

const _endpoint = 'https://up.example:8443/up/abc';
const _ownGateway = 'https://up.example:8443/_matrix/push/v1/notify';
const _localDefault = 'http://127.0.0.1:9/_matrix/push/v1/notify';

void main() {
  late Directory dataDir;
  late List<Object> answers;
  late List<String> asked;

  setUp(() async {
    dataDir = await Directory.systemTemp.createTemp('push_gateway_choice');
    answers = [];
    asked = [];
  });

  tearDown(() => dataDir.delete(recursive: true));

  PushGatewayChoice choice({String? defaultGateway = _localDefault}) =>
      PushGatewayChoice(
        dataDir: dataDir.path,
        defaultGateway: defaultGateway,
        discover: (endpoint) async {
          asked.add(endpoint);
          final answer = answers.removeAt(0);
          if (answer is HubException) throw answer;
          return answer as PushGateway;
        },
      );

  const network = HubException('down', code: HubErrorCode.network);
  const server = HubException('503', code: HubErrorCode.server);

  test('takes the gateway on the server of the endpoint', () async {
    answers.add(const PushGateway(gatewayUrl: _ownGateway));

    expect(await choice().gatewayFor(_endpoint), _ownGateway);
    expect(asked, [_endpoint]);
  });

  test('takes the default gateway where the server has none', () async {
    answers.add(const PushGateway(gatewayUrl: null));

    expect(await choice().gatewayFor(_endpoint), _localDefault);
  });

  test('the default gateway is the public one of UnifiedPush', () async {
    answers.add(const PushGateway(gatewayUrl: null));

    expect(
      await choice(defaultGateway: null).gatewayFor(_endpoint),
      'https://matrix.gateway.unifiedpush.org/_matrix/push/v1/notify',
    );
  });

  test('a scenario can stand a local gateway in for the public one', () async {
    PushGatewayChoice.debugDefaultGatewayOverride = _localDefault;
    addTearDown(() => PushGatewayChoice.debugDefaultGatewayOverride = null);
    answers.add(const PushGateway(gatewayUrl: null));

    expect(
      await choice(defaultGateway: null).gatewayFor(_endpoint),
      _localDefault,
    );
  });

  for (final failure in [network, server]) {
    test('keeps the gateway last taken for the endpoint while its server '
        'fails (${failure.code.name})', () async {
      answers
        ..add(const PushGateway(gatewayUrl: _ownGateway))
        ..add(failure);
      await choice().gatewayFor(_endpoint);

      expect(await choice().gatewayFor(_endpoint), _ownGateway);
    });

    test('takes the default gateway when the server of an endpoint never '
        'answered (${failure.code.name})', () async {
      answers.add(failure);

      expect(await choice().gatewayFor(_endpoint), _localDefault);
    });
  }

  test('the gateway of another endpoint is not kept for a new one', () async {
    answers
      ..add(const PushGateway(gatewayUrl: _ownGateway))
      ..add(network);
    await choice().gatewayFor(_endpoint);

    expect(
      await choice().gatewayFor('https://other.example/up/xyz'),
      _localDefault,
    );
  });

  test('the default gateway taken last is kept too', () async {
    answers
      ..add(const PushGateway(gatewayUrl: null))
      ..add(network);
    await choice(defaultGateway: 'http://127.0.0.1:7/_matrix/push/v1/notify')
        .gatewayFor(_endpoint);

    expect(
      await choice().gatewayFor(_endpoint),
      'http://127.0.0.1:7/_matrix/push/v1/notify',
    );
  });
}
