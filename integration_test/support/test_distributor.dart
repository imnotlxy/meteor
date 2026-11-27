import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';

import 'actor.dart';
import 'meteor_app.dart';

/// A push server on this machine, after UnifiedPush's Matrix specification:
/// it says at `GET /_matrix/push/v1/notify` whether it has a Matrix gateway,
/// and takes what the homeserver pushes there, as a gateway would before
/// handing it on to the endpoint.
class LocalPushServer {
  LocalPushServer._(this._server, {required this.hasGateway});

  final HttpServer _server;
  final bool hasGateway;

  /// The bodies of the pushes the homeserver sent here.
  final List<Map<String, Object?>> notifies = [];

  /// How often the app asked whether this server has a gateway.
  int discoveries = 0;

  static Future<LocalPushServer> start({required bool hasGateway}) async {
    final server = LocalPushServer._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      hasGateway: hasGateway,
    );
    server._server.listen(server._answer);
    return server;
  }

  String get origin => 'http://127.0.0.1:${_server.port}';

  String get gatewayUrl => '$origin/_matrix/push/v1/notify';

  Future<void> _answer(HttpRequest request) async {
    final response = request.response;
    if (request.uri.path != '/_matrix/push/v1/notify') {
      response.statusCode = HttpStatus.notFound;
    } else if (request.method == 'GET') {
      discoveries++;
      if (hasGateway) {
        response.write(
          jsonEncode({
            'unifiedpush': {'gateway': 'matrix'},
          }),
        );
      } else {
        response.statusCode = HttpStatus.notFound;
      }
    } else if (request.method == 'POST') {
      final body = await utf8.decoder.bind(request).join();
      notifies.add(jsonDecode(body) as Map<String, Object?>);
      response.write(jsonEncode({'rejected': <String>[]}));
    } else {
      response.statusCode = HttpStatus.methodNotAllowed;
    }
    await response.close();
  }

  Future<void> close() => _server.close(force: true);
}

/// A UnifiedPush distributor on the scenario's session bus, after
/// UnifiedPush's D-Bus specification: it owns `org.unifiedpush.Distributor.e2e`
/// and gives each registration an endpoint on [server].
class TestDistributor extends DBusObject {
  TestDistributor._(this._bus, this.server)
    : super(const DBusObjectPath.unchecked('/org/unifiedpush/Distributor'));

  static const name = 'e2e';
  static const busName = 'org.unifiedpush.Distributor.$name';

  final DBusClient _bus;
  final LocalPushServer server;
  String? _service;
  String? _token;
  int _endpoints = 0;

  /// The endpoint given out last.
  String? endpoint;

  static Future<TestDistributor> start(LocalPushServer server) async {
    final bus = DBusClient.session();
    final distributor = TestDistributor._(bus, server);
    await bus.registerObject(distributor);
    await bus.requestName(busName, flags: {DBusRequestNameFlag.doNotQueue});
    return distributor;
  }

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    final args = call.values.first.asStringVariantDict();
    switch (call.name) {
      case 'Register':
        _service = args['service']!.asString();
        final token = args['token']!.asString();
        if (token != _token) {
          _token = token;
          endpoint = _nextEndpoint();
        }
        // The endpoint follows the answer, as a distributor's does.
        Timer.run(
          () => _call('NewEndpoint', {'endpoint': DBusString(endpoint!)}),
        );
        return DBusMethodSuccessResponse([
          DBusDict.stringVariant({
            'success': const DBusString('REGISTRATION_SUCCEEDED'),
          }),
        ]);
      case 'Unregister':
        _token = null;
        endpoint = null;
        return DBusMethodSuccessResponse([DBusDict.stringVariant({})]);
      default:
        return DBusMethodErrorResponse.unknownMethod();
    }
  }

  /// Gives the registration a new endpoint, as when the push server moved.
  Future<void> changeEndpoint() async {
    endpoint = _nextEndpoint();
    await _call('NewEndpoint', {'endpoint': DBusString(endpoint!)});
  }

  /// Hands the app a push the gateway took in, as the distributor's server
  /// would: to the app's name, whichever process holds it, or the bus starts.
  Future<void> deliver(Map<String, Object?> notify) => _call('Message', {
    'message': DBusArray.byte(utf8.encode(jsonEncode(notify))),
  });

  /// Ends the registration, as when the user removed the app in the
  /// distributor.
  Future<void> endRegistration() async {
    await _call('Unregistered', {});
    _token = null;
    endpoint = null;
  }

  String _nextEndpoint() => '${server.origin}/up/$_token/${_endpoints++}';

  Future<void> _call(String method, Map<String, DBusValue> args) =>
      _bus.callMethod(
        destination: _service!,
        path: const DBusObjectPath.unchecked('/org/unifiedpush/Connector'),
        interface: 'org.unifiedpush.Connector2',
        name: method,
        values: [
          DBusDict.stringVariant({'token': DBusString(_token!), ...args}),
        ],
        replySignature: DBusSignature('a{sv}'),
      );

  Future<void> close() => _bus.close();
}

const onlyLinuxHasUnifiedPush =
    'UnifiedPush goes over D-Bus here, which only Linux has';

/// Opens the notification settings and picks UnifiedPush as push service,
/// with [beforeChoosing] run on the page as it was.
Future<void> chooseUnifiedPush(
  MeteorApp app, {
  Future<void> Function()? beforeChoosing,
}) async {
  await app.tap(find.byTooltip('Settings'));
  await app.reveal(find.text('Notifications'));
  await app.tap(find.text('Notifications'));
  await app.waitFor(find.text('Push service'));
  await app.settle();
  await beforeChoosing?.call();
  await app.reveal(find.text('UnifiedPush'));
  await app.tap(find.text('UnifiedPush'));
}

/// Waits until the server has the app's pushers, and no others, as
/// (pushkey, gateway) pairs.
/// Waits until the server has the app's pushers, and no others, as
/// (pushkey, gateway) pairs.
Future<void> waitForPushers(
  MeteorApp app,
  Actor me,
  List<(String, String)> expected,
) async {
  String describe(List<Map<String, Object?>> pushers) => [
    for (final pusher in pushers)
      if (pusher case {
        'pushkey': final String key,
        'app_id': 'cc.lxy.meteor',
        'kind': 'http',
        'data': {'url': final String url, 'format': 'event_id_only'},
      })
        '$key -> $url'
      else
        'unexpected $pusher',
  ].join(', ');
  final wanted = [for (final (key, url) in expected) '$key -> $url'].join(', ');

  await app.waitUntil('the pushers [$wanted]', () async {
    return describe(await me.pushers()) == wanted;
  });
}
