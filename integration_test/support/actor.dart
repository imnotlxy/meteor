import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'logging_proxy.dart';

/// A Matrix request the homeserver refused, which no scenario expects.
class ActorRequestFailed implements Exception {
  ActorRequestFailed(this.method, this.path, this.status, this.body);

  final String method;
  final String path;
  final int status;
  final String body;

  @override
  String toString() => '$method $path answered $status: $body';
}

/// The session a login created, which the app can be seeded with.
typedef DeviceLogin = ({String userId, String deviceId, String accessToken});

/// Someone other than the app, acting over the Matrix client-server API:
/// seeds rooms and history, and plays the other side of a conversation.
class Actor {
  Actor._(this._homeserver, this.localpart);

  static const _clientApi = '/_matrix/client/v3';
  static const _longPollMilliseconds = 30000;

  final Uri _homeserver;
  final String localpart;
  late final DeviceLogin _login;
  final HttpClient _http = HttpClient();
  int _nextTransactionId = 0;

  String get userId => _login.userId;

  String get deviceId => _login.deviceId;

  String get password => _password(localpart);

  static String _password(String localpart) => '$localpart-e2e-password';

  static Future<Actor> register({
    required Uri homeserver,
    required String localpart,
    required String registrationToken,
  }) async {
    final actor = Actor._(homeserver, localpart);
    final session = await actor._beginRegistration();
    await actor._send('POST', '$_clientApi/register', {
      'username': localpart,
      'password': _password(localpart),
      'inhibit_login': true,
      'auth': {
        'type': 'm.login.registration_token',
        'token': registrationToken,
        'session': session,
      },
    });
    actor._login = await actor.logInNewDevice();
    return actor;
  }

  /// Registration answers its first step with 401 and the session to go on.
  Future<String> _beginRegistration() async {
    try {
      await _send('POST', '$_clientApi/register', {});
    } on ActorRequestFailed catch (failure) {
      if (failure.status == HttpStatus.unauthorized) {
        return (jsonDecode(failure.body) as Map<String, Object?>)['session']
            as String;
      }
      rethrow;
    }
    throw StateError('registration needs no token on this homeserver');
  }

  Future<DeviceLogin> logInNewDevice() async {
    final login = await _send('POST', '$_clientApi/login', {
      'type': 'm.login.password',
      'identifier': {'type': 'm.id.user', 'user': localpart},
      'password': _password(localpart),
    });
    return (
      userId: login['user_id'] as String,
      deviceId: login['device_id'] as String,
      accessToken: login['access_token'] as String,
    );
  }

  /// The devices the server knows of, which this actor sees like any other
  /// signed-in device.
  Future<Set<String>> deviceIds() async {
    final answer = await _request('GET', '$_clientApi/devices');
    final devices = answer['devices'] as List<Object?>;
    return {
      for (final device in devices.cast<Map<String, Object?>>())
        device['device_id'] as String,
    };
  }

  /// Signs [deviceId] out, as the user does from another of their devices,
  /// which ends that device's session on the server.
  Future<void> signOutDevice(String deviceId) async {
    final path = '$_clientApi/devices/$deviceId';
    final String session;
    try {
      await _request('DELETE', path, {});
      throw StateError('signing a device out needs no password here');
    } on ActorRequestFailed catch (failure) {
      if (failure.status != HttpStatus.unauthorized) rethrow;
      session =
          (jsonDecode(failure.body) as Map<String, Object?>)['session']
              as String;
    }
    await _request('DELETE', path, {
      'auth': {
        'type': 'm.login.password',
        'identifier': {'type': 'm.id.user', 'user': localpart},
        'password': password,
        'session': session,
      },
    });
  }

  /// A token that signs in as this actor once, as an SSO login hands out.
  Future<String> mintLoginToken() async {
    const path = '/_matrix/client/v1/login/get_token';
    final String session;
    try {
      await _request('POST', path, {});
      throw StateError('a login token needs no password on this homeserver');
    } on ActorRequestFailed catch (failure) {
      if (failure.status != HttpStatus.unauthorized) rethrow;
      session =
          (jsonDecode(failure.body) as Map<String, Object?>)['session']
              as String;
    }
    final minted = await _request('POST', path, {
      'auth': {
        'type': 'm.login.password',
        'identifier': {'type': 'm.id.user', 'user': localpart},
        'password': password,
        'session': session,
      },
    });
    return minted['login_token'] as String;
  }

  /// Makes [displayName] this actor's display name in every room joined from
  /// now on.
  Future<void> setDisplayName(String displayName) => _request(
    'PUT',
    '$_clientApi/profile/${Uri.encodeComponent(userId)}/displayname',
    {'displayname': displayName},
  );

  /// Makes [avatarUrl] this actor's avatar in every room joined from now on.
  Future<void> setAvatar(String avatarUrl) => _request(
    'PUT',
    '$_clientApi/profile/${Uri.encodeComponent(userId)}/avatar_url',
    {'avatar_url': avatarUrl},
  );

  /// Creates an unencrypted private room, or with [isPublic] one anybody may
  /// join, and returns its id. [aliasLocalPart] also gives it the address
  /// made of that and the name of the server.
  Future<String> createRoom(
    String name, {
    List<Actor> invite = const [],
    String? aliasLocalPart,
    bool isDirect = false,
    bool isPublic = false,
  }) async {
    final room = await _request('POST', '$_clientApi/createRoom', {
      'name': name,
      'preset': isPublic ? 'public_chat' : 'private_chat',
      'invite': [for (final actor in invite) actor.userId],
      'room_alias_name': ?aliasLocalPart,
      if (isDirect) 'is_direct': true,
    });
    return room['room_id'] as String;
  }

  /// The id of the room [alias], such as `#lobby:localhost`, points at.
  Future<String> roomOfAlias(String alias) async {
    final room = await _request(
      'GET',
      '$_clientApi/directory/room/${Uri.encodeComponent(alias)}',
    );
    return room['room_id'] as String;
  }

  /// The name of a room this actor is in.
  Future<String> roomName(String roomId) async {
    final name = await _request(
      'GET',
      '${_roomPath(roomId)}/state/m.room.name',
    );
    return name['name'] as String;
  }

  /// Lists the room in the server's public room directory.
  Future<void> publishToDirectory(String roomId) => _request(
    'PUT',
    '$_clientApi/directory/list/room/${Uri.encodeComponent(roomId)}',
    {'visibility': 'public'},
  );

  /// The ids of the users in the room, as the server has them.
  Future<Set<String>> joinedMembers(String roomId) async {
    final members = await _request(
      'GET',
      '${_roomPath(roomId)}/joined_members',
    );
    return (members['joined'] as Map<String, Object?>).keys.toSet();
  }

  /// The pushers of this actor's user, those of the app's device among them,
  /// as the server has them.
  Future<List<Map<String, Object?>>> pushers() async {
    final answer = await _request('GET', '$_clientApi/pushers');
    return (answer['pushers'] as List<Object?>).cast<Map<String, Object?>>();
  }

  Future<void> join(String roomId) =>
      _request('POST', '$_clientApi/join/${Uri.encodeComponent(roomId)}', {});

  /// Returns the id of the sent event.
  Future<String> sendText(
    String roomId,
    String body, {
    List<Actor> mentioning = const [],
    String? replyingTo,
    String? inThread,
  }) async {
    final sent = await _request(
      'PUT',
      '${_roomPath(roomId)}/send/m.room.message/${_nextTransactionId++}',
      {
        'msgtype': 'm.text',
        'body': body,
        if (mentioning.isNotEmpty)
          'm.mentions': {
            'user_ids': [for (final actor in mentioning) actor.userId],
          },
        if (replyingTo != null)
          'm.relates_to': {
            'm.in_reply_to': {'event_id': replyingTo},
          },
        if (inThread != null)
          'm.relates_to': {'rel_type': 'm.thread', 'event_id': inThread},
      },
    );
    return sent['event_id'] as String;
  }

  Future<void> sendImage(
    String roomId,
    String url, {
    required String fileName,
    required int width,
    required int height,
  }) => _request(
    'PUT',
    '${_roomPath(roomId)}/send/m.room.message/${_nextTransactionId++}',
    {
      'msgtype': 'm.image',
      'body': fileName,
      'url': url,
      'info': {'mimetype': 'image/png', 'w': width, 'h': height},
    },
  );

  /// Returns the id of the sent event.
  Future<String> sendEvent(
    String roomId,
    String type,
    Map<String, Object?> content,
  ) async {
    final sent = await _request(
      'PUT',
      '${_roomPath(roomId)}/send/${Uri.encodeComponent(type)}/'
          '${_nextTransactionId++}',
      content,
    );
    return sent['event_id'] as String;
  }

  /// Returns the id of the sent event.
  Future<String> setState(
    String roomId,
    String type,
    String stateKey,
    Map<String, Object?> content,
  ) async {
    final sent = await _request(
      'PUT',
      '${_roomPath(roomId)}/state/${Uri.encodeComponent(type)}/'
          '${Uri.encodeComponent(stateKey)}',
      content,
    );
    return sent['event_id'] as String;
  }

  Future<void> setRoomAvatar(String roomId, String url) =>
      _request('PUT', '${_roomPath(roomId)}/state/m.room.avatar', {'url': url});

  Future<void> redact(String roomId, String eventId) => _request(
    'PUT',
    '${_roomPath(roomId)}/redact/${Uri.encodeComponent(eventId)}/'
        '${_nextTransactionId++}',
    {},
  );

  Future<void> sendReaction(String roomId, String eventId, String key) =>
      _request(
        'PUT',
        '${_roomPath(roomId)}/send/m.reaction/${_nextTransactionId++}',
        {
          'm.relates_to': {
            'rel_type': 'm.annotation',
            'event_id': eventId,
            'key': key,
          },
        },
      );

  /// The event this account's read marker in the room is on, wherever one of
  /// its devices moved it to.
  Future<String?> readMarker(String roomId) async {
    final userId = Uri.encodeComponent(_login.userId);
    final room = Uri.encodeComponent(roomId);
    try {
      final marker = await _request(
        'GET',
        '$_clientApi/user/$userId/rooms/$room/account_data/m.fully_read',
      );
      return marker['event_id'] as String?;
    } on ActorRequestFailed catch (failure) {
      if (failure.status == HttpStatus.notFound) {
        return null;
      }
      rethrow;
    }
  }

  /// The names of the tags this account has on [roomId].
  Future<Set<String>> roomTags(String roomId) async {
    final userId = Uri.encodeComponent(_login.userId);
    final room = Uri.encodeComponent(roomId);
    final tags = await _request(
      'GET',
      '$_clientApi/user/$userId/rooms/$room/tags',
    );
    return (tags['tags'] as Map<String, Object?>? ?? const {}).keys.toSet();
  }

  /// Puts tag [name] on [roomId], as another device of this user would.
  Future<void> tagRoom(String roomId, String name) => _request(
    'PUT',
    '$_clientApi/user/${Uri.encodeComponent(_login.userId)}/rooms/'
        '${Uri.encodeComponent(roomId)}/tags/${Uri.encodeComponent(name)}',
    const {},
  );

  Future<void> enableEncryption(String roomId) => _request(
    'PUT',
    '${_roomPath(roomId)}/state/m.room.encryption/',
    {'algorithm': 'm.megolm.v1.aes-sha2'},
  );

  /// Sends every device of this actor a to-device event that means nothing
  /// to it, which answers the request it waits for such events with.
  Future<void> sendOwnDevicesNothing() => _request(
    'PUT',
    '$_clientApi/sendToDevice/cc.lxy.meteor.e2e.nothing/${_nextTransactionId++}',
    {
      'messages': {
        userId: {'*': const <String, Object?>{}},
      },
    },
  );

  /// Sends a message nobody can decrypt, of the Megolm session [sessionId],
  /// and returns its event id.
  Future<String> sendUndecryptable(String roomId, String sessionId) async {
    final sent = await _request(
      'PUT',
      '${_roomPath(roomId)}/send/m.room.encrypted/${_nextTransactionId++}',
      {
        'algorithm': 'm.megolm.v1.aes-sha2',
        'ciphertext': 'AwgAEhAAAAAA',
        'device_id': _login.deviceId,
        'sender_key': 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        'session_id': sessionId,
      },
    );
    return sent['event_id'] as String;
  }

  /// Mutes [roomId], the push rule behind the app's "mute" room mode.
  Future<void> muteRoom(String roomId) => _request(
    'PUT',
    '$_clientApi/pushrules/global/override/${Uri.encodeComponent(roomId)}',
    {
      'actions': ['dont_notify'],
      'conditions': [
        {'kind': 'event_match', 'key': 'room_id', 'pattern': roomId},
      ],
    },
  );

  /// Lets only mentions in [roomId] notify, the push rule behind the app's
  /// "mentions only" room mode.
  Future<void> notifyMentionsOnlyIn(String roomId) => _request(
    'PUT',
    '$_clientApi/pushrules/global/room/${Uri.encodeComponent(roomId)}',
    {
      'actions': ['dont_notify'],
    },
  );

  /// The account's push rule [ruleId] of [kind], as the server keeps it.
  Future<Map<String, Object?>> pushRule(String kind, String ruleId) => _request(
    'GET',
    '$_clientApi/pushrules/global/$kind/${Uri.encodeComponent(ruleId)}',
  );

  /// Creates the account's key backup, as another device of this user would,
  /// and returns its version.
  Future<String> createKeyBackup() async {
    final backup = await _request('POST', '$_clientApi/room_keys/version', {
      'algorithm': 'm.megolm_backup.v1.curve25519-aes-sha2',
      'auth_data': {
        'public_key': 'hSDwCYkwp1R0i33ctD73Wg2/Og0mOBr066SpjqqbTmo',
      },
    });
    return backup['version'] as String;
  }

  /// The version of the account's current key backup.
  Future<String> keyBackupVersion() async {
    final backup = await _request('GET', '$_clientApi/room_keys/version');
    return backup['version'] as String;
  }

  /// This user's account data of the given [type]; null when there is none.
  Future<Map<String, Object?>?> accountData(String type) async {
    try {
      return await _request(
        'GET',
        '$_clientApi/user/${Uri.encodeComponent(userId)}/account_data/'
            '${Uri.encodeComponent(type)}',
      );
    } on ActorRequestFailed catch (failure) {
      if (failure.status == HttpStatus.notFound) {
        return null;
      }
      rethrow;
    }
  }

  /// Publishes [content] as this user's account data of the given [type].
  Future<void> setAccountData(String type, Map<String, Object?> content) =>
      _request(
        'PUT',
        '$_clientApi/user/${Uri.encodeComponent(userId)}/account_data/'
            '${Uri.encodeComponent(type)}',
        content,
      );

  /// Uploads a file and returns its `mxc://` URL.
  Future<String> uploadMedia(
    List<int> bytes, {
    required String contentType,
  }) async {
    final request = await _http.postUrl(
      _homeserver.resolve('/_matrix/media/v3/upload'),
    );
    request.headers
      ..set(actorHeader, localpart)
      ..set(HttpHeaders.authorizationHeader, 'Bearer ${_login.accessToken}')
      ..set(HttpHeaders.contentTypeHeader, contentType);
    request.add(bytes);
    final uploaded = await _decodedResponse(
      await request.close(),
      'POST',
      request.uri.path,
    );
    return uploaded['content_uri'] as String;
  }

  /// Returns once [body] is in the room.
  Future<void> waitForText(String roomId, String body) =>
      waitForEvent(roomId, (event) => _contentOf(event)['body'] == body);

  /// The first event of the room, newest first, that [matches] accepts, as
  /// the homeserver stores it. Woken by the server's long poll rather than by
  /// asking again and again.
  Future<Map<String, Object?>> waitForEvent(
    String roomId,
    bool Function(Map<String, Object?> event) matches,
  ) async {
    var since = (await _sync(null, timeoutMilliseconds: 0))['next_batch'];
    while (true) {
      final page = await _request(
        'GET',
        '${_roomPath(roomId)}/messages?dir=b&limit=100',
      );
      final events = (page['chunk'] as List<Object?>)
          .cast<Map<String, Object?>>();
      for (final event in events) {
        if (matches(event)) {
          return event;
        }
      }
      since = (await _sync(
        since as String,
        timeoutMilliseconds: _longPollMilliseconds,
      ))['next_batch'];
    }
  }

  /// Fetches media as the server stores it, the way a receiver would: for
  /// encrypted media that is the ciphertext.
  Future<Uint8List> download(String mxcUri) async {
    final uri = Uri.parse(mxcUri);
    final path = '/_matrix/client/v1/media/download/${uri.host}${uri.path}';
    final request = await _http.openUrl('GET', _homeserver.resolve(path));
    request.headers
      ..set(actorHeader, localpart)
      ..set(HttpHeaders.authorizationHeader, 'Bearer ${_login.accessToken}');
    final response = await request.close();
    final bytes = BytesBuilder(copy: false);
    await response.forEach(bytes.add);
    if (response.statusCode != HttpStatus.ok) {
      throw ActorRequestFailed('GET', path, response.statusCode, '');
    }
    return bytes.takeBytes();
  }

  static Map<String, Object?> _contentOf(Map<String, Object?> event) =>
      event['content'] as Map<String, Object?>;

  Future<Map<String, Object?>> _sync(
    String? since, {
    required int timeoutMilliseconds,
  }) => _request(
    'GET',
    '$_clientApi/sync?timeout=$timeoutMilliseconds'
        '${since == null ? '' : '&since=${Uri.encodeQueryComponent(since)}'}',
  );

  String _roomPath(String roomId) =>
      '$_clientApi/rooms/${Uri.encodeComponent(roomId)}';

  Future<Map<String, Object?>> _request(
    String method,
    String pathAndQuery, [
    Map<String, Object?>? body,
  ]) => _send(method, pathAndQuery, body, accessToken: _login.accessToken);

  Future<Map<String, Object?>> _send(
    String method,
    String pathAndQuery,
    Map<String, Object?>? body, {
    String? accessToken,
  }) async {
    final request = await _http.openUrl(
      method,
      _homeserver.resolve(pathAndQuery),
    );
    request.headers.set(actorHeader, localpart);
    if (accessToken != null) {
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer $accessToken',
      );
    }
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    return _decodedResponse(await request.close(), method, pathAndQuery);
  }

  Future<Map<String, Object?>> _decodedResponse(
    HttpClientResponse response,
    String method,
    String pathAndQuery,
  ) async {
    final text = await response.transform(utf8.decoder).join();
    if (response.statusCode != HttpStatus.ok) {
      throw ActorRequestFailed(method, pathAndQuery, response.statusCode, text);
    }
    return jsonDecode(text) as Map<String, Object?>;
  }
}
