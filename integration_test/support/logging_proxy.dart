import 'dart:async';
import 'dart:convert';
import 'dart:io';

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

  /// Null until the homeserver answered.
  int? status;

  Map<String, Object?> toJson() => {
    'method': method,
    'path': path,
    if (query.isNotEmpty) 'query': query,
    if (actor != null) 'actor': actor,
    'status': status,
  };
}

/// Requests kept from reaching the homeserver, to look at the app while it
/// waits for them.
class HeldRequests {
  HeldRequests._(this._matches);

  final bool Function(RecordedRequest) _matches;
  final _released = Completer<void>();

  void release() => _released.complete();
}

/// Every request that passed the proxy, in the order they arrived, so that
/// scenarios can assert on what the app did or did not ask the server.
class RequestLog {
  RequestLog(this._file);

  final File _file;
  final List<RecordedRequest> _requests = [];
  final List<HeldRequests> _holds = [];

  /// The app's requests, counted from the moment they arrive at the proxy.
  List<RecordedRequest> fromApp({String? method, String? pathEnding}) => [
    for (final request in _requests)
      if (request.actor == null &&
          (method == null || request.method == method) &&
          (pathEnding == null || request.path.endsWith(pathEnding)))
        request,
  ];

  /// Holds back every request from now on that [matches], until released. A
  /// held request is already in the log, without a status.
  HeldRequests hold(bool Function(RecordedRequest) matches) {
    final hold = HeldRequests._(matches);
    _holds.add(hold);
    return hold;
  }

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

  Uri get url => Uri.parse('http://127.0.0.1:${_server.port}');

  Future<void> stop() async {
    await _server.close(force: true);
    _upstream.close(force: true);
  }

  Future<void> _forward(HttpRequest request) async {
    final recorded = RecordedRequest(
      method: request.method,
      path: request.uri.path,
      query: request.uri.query,
      actor: request.headers.value(actorHeader),
    );
    log._add(recorded);
    await log._untilReleased(recorded);
    try {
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
      await forwarded.addStream(request);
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
      await answer.pipe(response);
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
