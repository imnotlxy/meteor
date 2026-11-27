import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dbus/dbus.dart';
import 'package:flutter/foundation.dart';

import 'connector.dart';

const _distributorPrefix = 'org.unifiedpush.Distributor.';
const _distributorPath = DBusObjectPath.unchecked(
  '/org/unifiedpush/Distributor',
);
const _distributorInterface = 'org.unifiedpush.Distributor2';
const _connectorPath = DBusObjectPath.unchecked('/org/unifiedpush/Connector');
const _connectorInterface = 'org.unifiedpush.Connector2';

/// UnifiedPush on Linux, after its D-Bus specification: distributors own
/// `org.unifiedpush.Distributor.*` names, and the app owns [serviceName] with
/// an `org.unifiedpush.Connector2` object, which they call with endpoints and
/// pushes. The registration (distributor, token, endpoint) is kept in
/// [stateFile], which the helper `meteor-unifiedpush` (`native/
/// unifiedpush-helper`) reads and writes while the app does not run: the bus
/// starts it for calls to [serviceName] then. The app takes the name over
/// from a helper still at work, which lets it.
///
/// A distributor that is neither on the bus nor startable by it is waited
/// for rather than taken for removed: one started at login may come after the
/// app, or be on its way through an update. When it is back, the app hears of
/// it through [UnifiedPushDistributorBack].
class LinuxUnifiedPushConnector implements UnifiedPushConnector {
  LinuxUnifiedPushConnector({
    required this.serviceName,
    required this.stateFile,
    DBusClient Function()? connect,
  }) : _connect = connect ?? DBusClient.session;

  final String serviceName;
  final File stateFile;
  final DBusClient Function() _connect;
  final StreamController<UnifiedPushEvent> _events =
      StreamController.broadcast();

  DBusClient? _client;
  Future<DBusClient>? _opening;
  StreamSubscription<DBusNameOwnerChangedEvent>? _owners;
  bool _ownsName = false;

  /// The distributor a registration could not reach, until it is back.
  String? _awaited;

  @override
  Stream<UnifiedPushEvent> get events => _events.stream;

  @override
  Future<List<UnifiedPushDistributor>> distributors() => _guarded(() async {
    final client = await _open();
    final running = await client.listNames();
    // An installed distributor that is not running is started by the bus.
    final activatable = await client.listActivatableNames();
    final names = {
      ...running,
      ...activatable,
    }.where((name) => name.startsWith(_distributorPrefix)).toList()..sort();
    return [
      for (final name in names)
        UnifiedPushDistributor(
          id: name,
          name: name.substring(_distributorPrefix.length),
        ),
    ];
  });

  @override
  Future<String?> distributor() async => (await _load()).distributor;

  @override
  Future<bool> registrationEnded() async => (await _load()).ended;

  @override
  Future<void> register(String distributor) => _guarded(() async {
    final client = await _open();
    if (!_ownsName) {
      _events.add(
        const UnifiedPushRegistrationFailed(
          UnifiedPushRegistrationFailed.nameTaken,
        ),
      );
      return;
    }
    var state = await _load();
    if (state.distributor != distributor && state.token != null) {
      await _unregisterFrom(client, state);
      state = state.copy(token: null, endpoint: null);
    }
    state = state.copy(
      distributor: distributor,
      token: state.token ?? _newToken(),
      ended: false,
    );
    await _save(state);
    _awaited = null;
    final Map<String, DBusValue> answer;
    try {
      final response =
          await DBusRemoteObject(
            client,
            name: distributor,
            path: _distributorPath,
          ).callMethod(_distributorInterface, 'Register', [
            DBusDict.stringVariant({
              'service': DBusString(serviceName),
              'token': DBusString(state.token!),
              'description': const DBusString('Meteor'),
            }),
          ], replySignature: DBusSignature('a{sv}'));
      answer = response.returnValues.first.asStringVariantDict();
    } on DBusServiceUnknownException {
      _awaited = distributor;
      _events.add(
        const UnifiedPushRegistrationFailed(
          UnifiedPushRegistrationFailed.unreachable,
        ),
      );
      return;
    } on DBusMethodResponseException catch (error) {
      debugPrint('UnifiedPush: $distributor did not register: $error');
      _events.add(const UnifiedPushRegistrationFailed(null));
      return;
    } on DBusReplySignatureException catch (error) {
      debugPrint('UnifiedPush: $distributor answered strangely: $error');
      _events.add(const UnifiedPushRegistrationFailed(null));
      return;
    }
    if (answer['success'] case DBusString(value: 'REGISTRATION_SUCCEEDED')) {
      return;
    }
    final reason = switch (answer['reason']) {
      DBusString(:final value) => value,
      _ => null,
    };
    _events.add(UnifiedPushRegistrationFailed(reason));
  });

  @override
  Future<void> unregister() => _guarded(() async {
    _awaited = null;
    final state = await _load();
    if (state.token == null) {
      return;
    }
    await _unregisterFrom(await _open(), state);
    await _save(state.copy(token: null, endpoint: null));
  });

  @override
  Future<String?> endpoint() async => (await _load()).endpoint;

  @override
  Future<void> close() async {
    final opening = _opening;
    _opening = null;
    _awaited = null;
    var client = _client;
    if (client == null && opening != null) {
      try {
        client = await opening;
      } on Object {
        client = null;
      }
    }
    _client = null;
    _ownsName = false;
    await _owners?.cancel();
    _owners = null;
    if (client == null) {
      return;
    }
    try {
      await client.close();
    } on Object catch (error) {
      debugPrint('UnifiedPush: the bus connection did not close: $error');
    }
  }

  /// Runs [work], turning a bus that can't be reached into
  /// [UnifiedPushUnavailable].
  Future<T> _guarded<T>(Future<T> Function() work) async {
    try {
      return await work();
    } on SocketException catch (error) {
      throw UnifiedPushUnavailable(error);
    } on DBusClosedException catch (error) {
      throw UnifiedPushUnavailable(error);
    }
  }

  Future<void> _unregisterFrom(DBusClient client, _State state) async {
    final distributor = state.distributor;
    final token = state.token;
    if (distributor == null || token == null) {
      return;
    }
    try {
      await DBusRemoteObject(
        client,
        name: distributor,
        path: _distributorPath,
      ).callMethod(_distributorInterface, 'Unregister', [
        DBusDict.stringVariant({'token': DBusString(token)}),
      ], replySignature: DBusSignature('a{sv}'));
    } on DBusMethodResponseException catch (error) {
      // A distributor that is gone forgets the token along with itself.
      debugPrint('UnifiedPush: $distributor did not unregister: $error');
    } on DBusReplySignatureException catch (error) {
      debugPrint('UnifiedPush: $distributor answered strangely: $error');
    }
  }

  /// A failed attempt is not kept, so that the next call tries again.
  Future<DBusClient> _open() {
    final client = _client;
    if (client != null) {
      return Future.value(client);
    }
    final opening = _opening ??= _connectAndTakeName();
    return opening.then(
      (client) => _client = client,
      onError: (Object error, StackTrace stack) {
        if (identical(_opening, opening)) {
          _opening = null;
        }
        return Future<DBusClient>.error(error, stack);
      },
    );
  }

  Future<DBusClient> _connectAndTakeName() async {
    final client = _connect();
    try {
      await client.registerObject(_ConnectorObject(this));
      _owners = client.nameOwnerChanged.listen(_ownerChanged);
      // The helper started for a call lets the app take the name at once.
      final reply = await client.requestName(
        serviceName,
        flags: {
          DBusRequestNameFlag.doNotQueue,
          DBusRequestNameFlag.replaceExisting,
        },
      );
      _ownsName =
          reply == DBusRequestNameReply.primaryOwner ||
          reply == DBusRequestNameReply.alreadyOwner;
      if (!_ownsName) {
        debugPrint('UnifiedPush: $serviceName is held elsewhere ($reply)');
      }
      return client;
    } on Object {
      await _owners?.cancel();
      _owners = null;
      unawaited(client.close().catchError((_) {}));
      rethrow;
    }
  }

  void _ownerChanged(DBusNameOwnerChangedEvent change) {
    if (change.name == _awaited && change.newOwner != null) {
      _awaited = null;
      _events.add(const UnifiedPushDistributorBack());
    }
  }

  /// Read again on every call: the helper may have written it since.
  Future<_State> _load() async {
    try {
      return _State.fromJson(jsonDecode(await stateFile.readAsString()));
    } on FileSystemException {
      return const _State();
    } on FormatException {
      return const _State();
    }
  }

  Future<void> _save(_State state) async {
    await stateFile.parent.create(recursive: true);
    final temp = File('${stateFile.path}.$pid.tmp');
    await temp.writeAsString(jsonEncode(state.toJson()), flush: true);
    await temp.rename(stateFile.path);
  }

  Future<DBusMethodResponse> _handle(DBusMethodCall call) async {
    if (call.interface != _connectorInterface) {
      return DBusMethodErrorResponse.unknownInterface();
    }
    if (call.values case [DBusDict(:final children)]) {
      final args = {
        for (final MapEntry(:key, :value) in children.entries)
          if (key case DBusString(value: final name))
            name: value is DBusVariant ? value.value : value,
      };
      return _handleArgs(call.name, args);
    }
    return DBusMethodErrorResponse.invalidArgs();
  }

  Future<DBusMethodResponse> _handleArgs(
    String method,
    Map<String, DBusValue> args,
  ) async {
    final state = await _load();
    final token = switch (args['token']) {
      DBusString(:final value) => value,
      _ => null,
    };
    if (state.token == null || token != state.token) {
      return DBusMethodErrorResponse.invalidArgs('Unknown token');
    }
    switch (method) {
      case 'NewEndpoint':
        if (args['endpoint'] case DBusString(value: final endpoint)) {
          await _save(state.copy(endpoint: endpoint));
          _events.add(UnifiedPushNewEndpoint(endpoint));
        } else {
          return DBusMethodErrorResponse.invalidArgs('Expected an endpoint');
        }
      case 'Unregistered':
        await _save(_State.endedByDistributor);
        _events.add(const UnifiedPushUnregistered());
      case 'Message':
        if (args['message'] case DBusArray(
          childSignature: DBusSignature(value: 'y'),
          :final children,
        )) {
          _events.add(
            UnifiedPushMessage(
              Uint8List.fromList([
                for (final byte in children) (byte as DBusByte).value,
              ]),
            ),
          );
        } else {
          return DBusMethodErrorResponse.invalidArgs('Expected bytes');
        }
      default:
        return DBusMethodErrorResponse.unknownMethod();
    }
    return DBusMethodSuccessResponse([DBusDict.stringVariant({})]);
  }

  static String _newToken() {
    final random = Random.secure();
    return [
      for (var i = 0; i < 16; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
  }
}

class _ConnectorObject extends DBusObject {
  _ConnectorObject(this._connector) : super(_connectorPath);

  final LinuxUnifiedPushConnector _connector;

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall methodCall) =>
      _connector._handle(methodCall);

  @override
  List<DBusIntrospectInterface> introspect() => [
    DBusIntrospectInterface(
      _connectorInterface,
      methods: [
        for (final name in ['Message', 'NewEndpoint', 'Unregistered'])
          DBusIntrospectMethod(
            name,
            args: [
              DBusIntrospectArgument(
                DBusSignature('a{sv}'),
                DBusArgumentDirection.in_,
              ),
              DBusIntrospectArgument(
                DBusSignature('a{sv}'),
                DBusArgumentDirection.out,
              ),
            ],
          ),
      ],
    ),
  ];
}

/// The file's fields are those of `Registration` in the helper
/// (`native/unifiedpush-helper/src/registration.rs`).
@immutable
class _State {
  const _State({
    this.distributor,
    this.token,
    this.endpoint,
    this.ended = false,
  });

  factory _State.fromJson(Object? json) => switch (json) {
    {
      'distributor': final String? distributor,
      'token': final String? token,
      'endpoint': final String? endpoint,
    } =>
      _State(
        distributor: distributor,
        token: token,
        endpoint: endpoint,
        ended: json['ended'] == true,
      ),
    _ => const _State(),
  };

  final String? distributor;
  final String? token;
  final String? endpoint;
  final bool ended;

  static const _keep = Object();

  _State copy({
    Object? distributor = _keep,
    Object? token = _keep,
    Object? endpoint = _keep,
    bool? ended,
  }) => _State(
    distributor: identical(distributor, _keep)
        ? this.distributor
        : distributor as String?,
    token: identical(token, _keep) ? this.token : token as String?,
    endpoint: identical(endpoint, _keep) ? this.endpoint : endpoint as String?,
    ended: ended ?? this.ended,
  );

  /// The distributor ended the registration, as the helper keeps it too.
  static const endedByDistributor = _State(ended: true);

  Map<String, Object?> toJson() => {
    'distributor': distributor,
    'token': token,
    'endpoint': endpoint,
    'ended': ended,
  };
}
