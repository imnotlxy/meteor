import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_unifiedpush/meteor_unifiedpush.dart';

const _service = 'cc.lxy.meteor.UnifiedPush';
const _connectorPath = DBusObjectPath.unchecked('/org/unifiedpush/Connector');

/// A distributor after UnifiedPush's D-Bus specification, which answers
/// each registration with an endpoint made of its token.
class _Distributor extends DBusObject {
  _Distributor(this.bus)
    : super(const DBusObjectPath.unchecked('/org/unifiedpush/Distributor'));

  final DBusClient bus;
  final List<String> calls = [];
  String? service;
  String? token;
  String answer = 'REGISTRATION_SUCCEEDED';

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    final args = call.values.first.asStringVariantDict();
    calls.add('${call.name} ${args['token']?.asString()}');
    if (call.name == 'Register') {
      service = args['service']!.asString();
      token = args['token']!.asString();
      if (answer == 'REGISTRATION_SUCCEEDED') {
        scheduleMicrotask(
          () => send('NewEndpoint', {
            'endpoint': DBusString('http://127.0.0.1:9/up/$token'),
          }),
        );
      }
      return DBusMethodSuccessResponse([
        DBusDict.stringVariant({
          'success': DBusString(answer),
          if (answer != 'REGISTRATION_SUCCEEDED')
            'reason': const DBusString('NETWORK'),
        }),
      ]);
    }
    return DBusMethodSuccessResponse([DBusDict.stringVariant({})]);
  }

  Future<DBusMethodSuccessResponse> send(
    String method,
    Map<String, DBusValue> args, {
    String? token,
  }) => bus.callMethod(
    destination: service!,
    path: _connectorPath,
    interface: 'org.unifiedpush.Connector2',
    name: method,
    values: [
      DBusDict.stringVariant({
        'token': DBusString(token ?? this.token!),
        ...args,
      }),
    ],
    replySignature: DBusSignature('a{sv}'),
  );
}

void main() {
  late Directory dir;
  late DBusServer server;
  late DBusAddress address;
  late DBusClient distributorClient;
  late _Distributor distributor;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('linux_connector');
    server = DBusServer();
    address = await server.listenAddress(
      DBusAddress.unix(path: '${dir.path}/bus'),
    );
    distributorClient = DBusClient(address);
    distributor = _Distributor(distributorClient);
    await distributorClient.registerObject(distributor);
    await distributorClient.requestName('org.unifiedpush.Distributor.test');
  });

  tearDown(() async {
    await distributorClient.close();
    await server.close();
    await dir.delete(recursive: true);
  });

  LinuxUnifiedPushConnector connector() {
    final client = DBusClient(address);
    addTearDown(client.close);
    return LinuxUnifiedPushConnector(
      serviceName: _service,
      stateFile: File('${dir.path}/unifiedpush.json'),
      connect: () => client,
    );
  }

  test('lists the distributors on the bus', () async {
    expect(await connector().distributors(), [
      const UnifiedPushDistributor(
        id: 'org.unifiedpush.Distributor.test',
        name: 'test',
      ),
    ]);
  });

  test('registers its service and keeps the endpoint it is given', () async {
    final up = connector();
    final event = up.events.first;

    await up.register('org.unifiedpush.Distributor.test');

    final endpoint = 'http://127.0.0.1:9/up/${distributor.token}';
    expect(distributor.service, _service);
    expect(((await event) as UnifiedPushNewEndpoint).endpoint, endpoint);
    expect(await up.endpoint(), endpoint);
    expect(await up.distributor(), 'org.unifiedpush.Distributor.test');
    expect(await connector().endpoint(), endpoint, reason: 'kept on disk');
  });

  test('registers again with the same token', () async {
    final up = connector();
    var event = up.events.first;
    await up.register('org.unifiedpush.Distributor.test');
    await event;
    final token = distributor.token;

    event = up.events.first;
    await up.register('org.unifiedpush.Distributor.test');
    await event;

    expect(distributor.token, token);
  });

  test('tells of the distributor ending the registration and waits for '
      'a new choice', () async {
    final up = connector();
    final registered = up.events.first;
    await up.register('org.unifiedpush.Distributor.test');
    await registered;

    final ended = up.events.first;
    await distributor.send('Unregistered', {});

    expect(await ended, isA<UnifiedPushUnregistered>());
    expect(await up.endpoint(), isNull);
    expect(await up.distributor(), isNull);
    expect(await up.registrationEnded(), isTrue);
    expect(await connector().registrationEnded(), isTrue, reason: 'kept');
  });

  test('unregisters and keeps the choice of distributor', () async {
    final up = connector();
    final registered = up.events.first;
    await up.register('org.unifiedpush.Distributor.test');
    await registered;
    final token = distributor.token;

    await up.unregister();

    expect(distributor.calls.last, 'Unregister $token');
    expect(await up.endpoint(), isNull);
    expect(await up.distributor(), 'org.unifiedpush.Distributor.test');
  });

  test('hands on a push', () async {
    final up = connector();
    final registered = up.events.first;
    await up.register('org.unifiedpush.Distributor.test');
    await registered;

    final pushed = up.events.first;
    await distributor.send('Message', {
      'message': DBusArray.byte([123, 125]),
      'id': const DBusString('1'),
    });

    expect(
      (await pushed as UnifiedPushMessage).content,
      Uint8List.fromList([123, 125]),
    );
  });

  test('turns away calls with a token it did not give', () async {
    final up = connector();
    final registered = up.events.first;
    await up.register('org.unifiedpush.Distributor.test');
    await registered;

    await expectLater(
      distributor.send('NewEndpoint', {
        'endpoint': const DBusString('http://evil/up'),
      }, token: 'other'),
      throwsA(isA<DBusMethodResponseException>()),
    );
    expect(await up.endpoint(), isNot('http://evil/up'));
  });

  test('tells of a refused registration', () async {
    distributor.answer = 'REGISTRATION_FAILED';
    final up = connector();
    final event = up.events.first;

    await up.register('org.unifiedpush.Distributor.test');

    expect((await event as UnifiedPushRegistrationFailed).reason, 'NETWORK');
  });

  test('waits for a distributor that is not on the bus and tells when it '
      'is back', () async {
    final up = connector();
    final failed = up.events.first;
    await up.register('org.unifiedpush.Distributor.later');

    expect(
      (await failed as UnifiedPushRegistrationFailed).reason,
      UnifiedPushRegistrationFailed.unreachable,
    );
    expect(await up.distributor(), 'org.unifiedpush.Distributor.later');

    final back = up.events.first;
    await distributorClient.requestName('org.unifiedpush.Distributor.later');

    expect(await back, isA<UnifiedPushDistributorBack>());
  });

  test('a distributor that left the bus keeps its registration', () async {
    final up = connector();
    final registered = up.events.first;
    await up.register('org.unifiedpush.Distributor.test');
    final endpoint = (await registered as UnifiedPushNewEndpoint).endpoint;

    await distributorClient.releaseName('org.unifiedpush.Distributor.test');

    expect(await up.distributor(), 'org.unifiedpush.Distributor.test');
    expect(await up.endpoint(), endpoint);
    expect(await up.registrationEnded(), isFalse);
  });

  test('takes its name over from the helper, which lets it', () async {
    final helper = DBusClient(address);
    addTearDown(helper.close);
    await helper.requestName(
      _service,
      flags: {DBusRequestNameFlag.allowReplacement},
    );
    final up = connector();
    final registered = up.events.first;

    await up.register('org.unifiedpush.Distributor.test');

    expect(await registered, isA<UnifiedPushNewEndpoint>());
    expect(distributor.service, _service);
  });

  test('registers nowhere while another process holds its name', () async {
    final squatter = DBusClient(address);
    addTearDown(squatter.close);
    await squatter.requestName(_service);
    final up = connector();
    final failed = up.events.first;

    await up.register('org.unifiedpush.Distributor.test');

    expect(
      (await failed as UnifiedPushRegistrationFailed).reason,
      UnifiedPushRegistrationFailed.nameTaken,
    );
    expect(distributor.calls, isEmpty);
  });

  test('turns away arguments of the wrong type', () async {
    final up = connector();
    final registered = up.events.first;
    await up.register('org.unifiedpush.Distributor.test');
    await registered;

    for (final args in <Map<String, DBusValue>>[
      {'token': const DBusUint32(7)},
      {'token': DBusString(distributor.token!), 'endpoint': const DBusByte(1)},
    ]) {
      await expectLater(
        distributorClient.callMethod(
          destination: _service,
          path: _connectorPath,
          interface: 'org.unifiedpush.Connector2',
          name: 'NewEndpoint',
          values: [DBusDict.stringVariant(args)],
          replySignature: DBusSignature('a{sv}'),
        ),
        throwsA(isA<DBusInvalidArgsException>()),
      );
    }
    await expectLater(
      distributor.send('Message', {'message': const DBusString('text')}),
      throwsA(isA<DBusInvalidArgsException>()),
    );
  });

  test('a bus that cannot be reached is no lasting failure', () async {
    var attempts = 0;
    final up = LinuxUnifiedPushConnector(
      serviceName: _service,
      stateFile: File('${dir.path}/unifiedpush.json'),
      connect: () {
        attempts++;
        return DBusClient(DBusAddress.unix(path: '${dir.path}/no-bus-here'));
      },
    );

    await expectLater(
      up.distributors(),
      throwsA(isA<UnifiedPushUnavailable>()),
    );
    await expectLater(
      up.distributors(),
      throwsA(isA<UnifiedPushUnavailable>()),
    );
    expect(attempts, 2);
  });

  test('lets go of its name when closed', () async {
    final up = connector();
    await up.distributors();

    await up.close();

    final next = DBusClient(address);
    addTearDown(next.close);
    expect(
      await next.requestName(_service, flags: {DBusRequestNameFlag.doNotQueue}),
      DBusRequestNameReply.primaryOwner,
    );
  });
}
