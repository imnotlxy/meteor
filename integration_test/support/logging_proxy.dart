import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Header that marks a request as an [Actor]'s; the proxy strips it again.
const actorHeader = 'x-meteor-e2e-actor';

/// One request as the homeserver's clients made it.
class RecordedRequest {
  RecordedRequest({
    required this.method,
    required this.path,
    required this.query,
    required this.actor,
  });

  final String method;
  final String path;
  final String query;

  /// The actor who sent the request; null when the app did.
  final String? actor;

  /// The device that sent the request, known from the login through this
  /// proxy that gave it its access token; null for an app whose session the
  /// scenario seeded. Requests of the app and of headless devices are told
  /// apart by it alone.
  String? device;

  /// Null until the homeserver answered.
  int? status;

  /// The request's JSON body, there from before the request is held or
  /// refused. Only kept in memory: a login's holds a password,
  /// so it stays out of the log file.
  Map<String, Object?>? jsonBody;

  Map<String, Object?> toJson() => {
    'method': method,
    'path': path,
    if (query.isNotEmpty) 'query': query,
    if (actor != null) 'actor': actor,
    if (device != null) 'device': device,
    'status': status,
  };
}

/// What the proxy answers in the homeserver's place: [json], [bytes], or a
/// redirect to [location].
typedef StandInAnswer = ({
  int status,
  Object? json,
  List<int>? bytes,
  Uri? location,
});

/// Requests kept from reaching the homeserver, to look at the app while it
/// waits for them.
class HeldRequests {
  HeldRequests._(this._matches);

  final bool Function(RecordedRequest) _matches;
  final _released = Completer<void>();

  void release() => _released.complete();
}

/// Requests answered with a server error in the homeserver's place, as they
/// are while the homeserver can't be reached.
class RefusedRequests {
  RefusedRequests._(this._matches);

  final bool Function(RecordedRequest) _matches;
  var _stopped = false;

  void stop() => _stopped = true;
}

/// Changes the JSON answers to requests that match, to show the app something
/// the homeserver cannot be made to send, such as an event from the past.
class _JsonRewrite {
  _JsonRewrite(this.matches, this.rewrite);

  final bool Function(RecordedRequest) matches;
  final void Function(Map<String, Object?> answer) rewrite;
}

/// Every request that passed the proxy, in the order they arrived, so that
/// scenarios can assert on what the app did or did not ask the server.
class RequestLog {
  RequestLog(this._file);

  final File _file;
  final List<RecordedRequest> _requests = [];
  final List<HeldRequests> _holds = [];
  final List<RefusedRequests> _refusals = [];
  final List<_JsonRewrite> _rewrites = [];

  /// The app's requests, counted from the moment they arrive at the proxy.
  List<RecordedRequest> fromApp({String? method, String? pathEnding}) => [
    for (final request in _requests)
      if (request.actor == null &&
          (method == null || request.method == method) &&
          (pathEnding == null || request.path.endsWith(pathEnding)))
        request,
  ];

  /// Whether the server took the app's read receipt on [eventId], from which
  /// on it counts the room's unread messages. Reading up to an event sends
  /// it last, after the read marker.
  bool tookReadReceipt(String eventId) => fromApp(
    method: 'POST',
    pathEnding: '/receipt/m.read/$eventId',
  ).any((request) => request.status == HttpStatus.ok);

  /// Holds back every request from now on that [matches], until released. A
  /// held request is already in the log, without a status.
  HeldRequests hold(bool Function(RecordedRequest) matches) {
    final hold = HeldRequests._(matches);
    _holds.add(hold);
    return hold;
  }

  /// Answers every request from now on that [matches] with a server error,
  /// until stopped. [matches] gets to see the request's JSON body.
  RefusedRequests refuse(bool Function(RecordedRequest) matches) {
    final refusal = RefusedRequests._(matches);
    _refusals.add(refusal);
    return refusal;
  }

  bool _refuses(RecordedRequest request) => _refusals.any(
    (refusal) => !refusal._stopped && refusal._matches(request),
  );

  /// Passes every successful JSON answer from now on to a request that
  /// [matches] through [rewrite], which changes it in place.
  void rewriteJsonAnswers(
    bool Function(RecordedRequest) matches,
    void Function(Map<String, Object?> answer) rewrite,
  ) => _rewrites.add(_JsonRewrite(matches, rewrite));

  List<_JsonRewrite> _rewritesOf(RecordedRequest request) => [
    for (final rewrite in _rewrites)
      if (rewrite.matches(request)) rewrite,
  ];

  Future<void> _untilReleased(RecordedRequest request) async {
    for (final hold in _holds) {
      if (hold._matches(request)) {
        await hold._released.future;
      }
    }
  }

  void _add(RecordedRequest request) => _requests.add(request);

  /// Written request by request, so that it survives a crash of the app.
  void _write(RecordedRequest request) => _file.writeAsStringSync(
    '${jsonEncode(request)}\n',
    mode: FileMode.append,
  );
}

/// An HTTP client whose every connection goes to the Unix socket at [path].
HttpClient unixSocketClient(String path) => HttpClient()
  ..connectionFactory = (_, _, _) => Socket.startConnect(
    InternetAddress(path, type: InternetAddressType.unix),
    0,
  );

/// HTTP proxy in front of a homeserver's Unix socket.
///
/// Its listening socket is the server's only port. The kernel picks it and
/// the proxy holds it from then on, so concurrent runs can never collide.
class LoggingProxy {
  LoggingProxy._(this._server, this._upstream, this.log) {
    _server.listen((request) => unawaited(_forward(request)));
  }

  static Future<LoggingProxy> start({
    required String upstreamSocket,
    required File logFile,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final upstream = unixSocketClient(upstreamSocket)..autoUncompress = false;
    return LoggingProxy._(server, upstream, RequestLog(logFile));
  }

  static const _hopByHopHeaders = {
    'connection',
    'content-length',
    'host',
    'keep-alive',
    'transfer-encoding',
    actorHeader,
  };

  final HttpServer _server;
  final HttpClient _upstream;
  final RequestLog log;

  /// Merged into the homeserver's answers to the app's logins, which makes it
  /// answer what no test homeserver can be configured to.
  Map<String, Object?>? loginResponseAdditions;

  /// Whether the app is told the homeserver has no OAuth 2.0 server.
  bool hidesOAuth = false;

  /// By path ending: answers to the app's requests for what no test
  /// homeserver can be configured to offer. A null answer lets the request
  /// through.
  final standIns = <String, StandInAnswer? Function(String method, Uri url)>{};

  Uri get url => Uri.parse('http://127.0.0.1:${_server.port}');

  Future<void> stop() async {
    await _server.close(force: true);
    _upstream.close(force: true);
  }

  static bool _isLogin(HttpRequest request) =>
      request.method == 'POST' && request.uri.path.endsWith('/login');

  static bool _isRefresh(HttpRequest request) =>
      request.method == 'POST' && request.uri.path.endsWith('/refresh');

  final _devicesByToken = <String, String>{};

  static String? _tokenOf(HttpRequest request) {
    const scheme = 'Bearer ';
    final authorization = request.headers.value(
      HttpHeaders.authorizationHeader,
    );
    if (authorization == null || !authorization.startsWith(scheme)) {
      return null;
    }
    return authorization.substring(scheme.length);
  }

  /// A refresh keeps the device of the token it was made with.
  void _learnDevice(Map<String, Object?> answer, String? device) {
    final token = answer['access_token'];
    final answeredDevice = answer['device_id'] ?? device;
    if (token is String && answeredDevice is String) {
      _devicesByToken[token] = answeredDevice;
    }
  }

  StandInAnswer? _standInFor(HttpRequest request) {
    for (final MapEntry(key: ending, value: answer) in standIns.entries) {
      if (request.uri.path.endsWith(ending)) {
        return answer(request.method, request.uri);
      }
    }
    return null;
  }

  /// Reads the body of a request that sends JSON, which is small, and keeps
  /// it with [recorded]. Null for every other request, whose body is still
  /// to be read.
  static Future<Uint8List?> _jsonBodyOf(
    HttpRequest request,
    RecordedRequest recorded,
  ) async {
    if (request.headers.contentType?.mimeType != 'application/json') {
      return null;
    }
    final body = BytesBuilder(copy: false);
    try {
      await request.forEach(body.add);
    } on IOException {
      return Uint8List(0);
    }
    final bytes = body.takeBytes();
    if (bytes.isNotEmpty) {
      recorded.jsonBody =
          jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
    }
    return bytes;
  }

  Future<void> _forward(HttpRequest request) async {
    final recorded = RecordedRequest(
      method: request.method,
      path: request.uri.path,
      query: request.uri.query,
      actor: request.headers.value(actorHeader),
    );
    if (_tokenOf(request) case final token?) {
      recorded.device = _devicesByToken[token];
    }
    log._add(recorded);
    final sentJson = await _jsonBodyOf(request, recorded);
    await log._untilReleased(recorded);
    final additions = recorded.actor == null && _isLogin(request)
        ? loginResponseAdditions
        : null;
    try {
      if (hidesOAuth &&
          recorded.actor == null &&
          request.uri.path.endsWith('/auth_metadata')) {
        recorded.status = HttpStatus.notFound;
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      if (log._refuses(recorded)) {
        recorded.status = HttpStatus.serviceUnavailable;
        request.response
          ..statusCode = HttpStatus.serviceUnavailable
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'errcode': 'M_UNKNOWN', 'error': 'Unavailable'}));
        await request.response.close();
        return;
      }
      final standIn = recorded.actor == null ? _standInFor(request) : null;
      if (standIn != null) {
        recorded.status = standIn.status;
        request.response.statusCode = standIn.status;
        if (standIn.location case final location?) {
          request.response.headers.set(HttpHeaders.locationHeader, '$location');
        }
        if (standIn.json case final json?) {
          request.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(json));
        }
        if (standIn.bytes case final bytes?) {
          request.response.add(bytes);
        }
        await request.response.close();
        return;
      }
      final forwarded = await _upstream.openUrl(
        request.method,
        Uri.parse('http://homeserver').resolveUri(request.uri),
      );
      forwarded
        ..followRedirects = false
        // A kept-alive connection the server has just closed would fail
        // the next request; a new Unix socket connection costs nothing.
        ..persistentConnection = false
        ..contentLength = request.contentLength;
      request.headers.forEach((name, values) {
        if (!_hopByHopHeaders.contains(name)) {
          forwarded.headers.set(name, values);
        }
      });
      final rewrites = log._rewritesOf(recorded);
      final changesAnswer = additions != null || rewrites.isNotEmpty;
      final learnsDevice =
          recorded.actor == null && (_isLogin(request) || _isRefresh(request));
      if (changesAnswer || learnsDevice) {
        forwarded.headers.removeAll(HttpHeaders.acceptEncodingHeader);
      }
      if (sentJson != null) {
        forwarded.add(sentJson);
      } else {
        await forwarded.addStream(request);
      }
      final answer = await forwarded.close();

      recorded.status = answer.statusCode;
      final response = request.response..statusCode = answer.statusCode;
      response.headers
        ..clear()
        ..chunkedTransferEncoding = answer.contentLength < 0;
      response.contentLength = answer.contentLength;
      answer.headers.forEach((name, values) {
        if (!_hopByHopHeaders.contains(name)) {
          response.headers.set(name, values);
        }
      });
      if ((changesAnswer || learnsDevice) &&
          answer.statusCode == HttpStatus.ok) {
        final body = await answer.transform(utf8.decoder).join();
        final json = {
          ...jsonDecode(body) as Map<String, Object?>,
          ...?additions,
        };
        if (learnsDevice) {
          _learnDevice(json, recorded.device);
        }
        for (final rewrite in rewrites) {
          rewrite.rewrite(json);
        }
        final merged = utf8.encode(jsonEncode(json));
        response
          ..contentLength = merged.length
          ..add(merged);
        await response.close();
      } else {
        await answer.pipe(response);
      }
    } on IOException {
      // The app gave up on the request, or the scenario is shutting down.
      if (recorded.status == null) {
        request.response.statusCode = HttpStatus.badGateway;
      }
      await request.response.close().catchError((_) {});
    } finally {
      log._write(recorded);
    }
  }
}
