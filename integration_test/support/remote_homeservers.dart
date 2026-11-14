import 'dart:convert';
import 'dart:io';

import 'web_pages.dart';

/// The homeservers `tool/e2e/windows/launcher.dart` starts on the machine
/// that runs the scenarios, for an app on another machine, which reaches
/// them on its own 127.0.0.1 through an ssh connection between the two.
class RemoteHomeservers {
  RemoteHomeservers(this._base, this._scenario);

  final Uri _base;
  final String _scenario;

  Future<RemoteHomeserver> start() async {
    final answer = await _request(
      'POST',
      _base.resolve('homeservers'),
      body: utf8.encode(jsonEncode({'scenario': _scenario})),
    );
    final started = jsonDecode(utf8.decode(answer)) as Map<String, Object?>;
    final server = _base.resolve('homeservers/${started['id']}/');
    return RemoteHomeserver._(
      server,
      _base.host,
      started['port']! as int,
      RemoteWebPages._(server),
    );
  }
}

/// A homeserver [RemoteHomeservers] started.
class RemoteHomeserver {
  RemoteHomeserver._(this._url, this._host, this._port, this.pages);

  final Uri _url;
  final String _host;
  final int _port;
  final RemoteWebPages pages;

  /// An HTTP client whose every connection goes to the server.
  HttpClient client() =>
      HttpClient()
        ..connectionFactory = (_, _, _) => Socket.startConnect(_host, _port);

  Future<void> stop() => _request('DELETE', _url).then((_) {});
}

/// The [WebPages] of a [RemoteHomeserver], which it serves itself.
class RemoteWebPages implements WebPages {
  RemoteWebPages._(this._server);

  final Uri _server;

  @override
  String url(String path) => 'http://${WebPages.host}$path';

  @override
  Future<void> serve(String path, ContentType type, List<int> body) => _request(
    'PUT',
    _server.resolve('pages${Uri(path: path)}'),
    type: type,
    body: body,
  );

  @override
  Future<List<String>> asked() async {
    final answer = await _request('GET', _server.resolve('asked'));
    return (jsonDecode(utf8.decode(answer)) as List<Object?>).cast<String>();
  }
}

Future<List<int>> _request(
  String method,
  Uri url, {
  ContentType? type,
  List<int>? body,
}) async {
  final client = HttpClient();
  try {
    final request = await client.openUrl(method, url);
    if (type != null) {
      request.headers.contentType = type;
    }
    if (body != null) {
      request.add(body);
    }
    final response = await request.close();
    final answer = await response.expand((chunk) => chunk).toList();
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException(
        '$method ${url.path} answered ${response.statusCode}: '
        '${utf8.decode(answer, allowMalformed: true)}',
        uri: url,
      );
    }
    return answer;
  } finally {
    client.close();
  }
}
