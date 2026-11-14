import 'dart:io';

/// Web pages the test homeserver previews for the scenarios, on a host of
/// their own that nothing resolves: the homeserver reaches it only through a
/// server of the scenario's, which it takes for an HTTP proxy for that host
/// and no other (see `Continuwuity.start`). So the app sees links to an
/// ordinary web address, while no request leaves the machine.
abstract interface class WebPages {
  static const host = 'pages.e2e.test';

  /// The address of the page at [path], as messages link to it.
  String url(String path);

  Future<void> serve(String path, ContentType type, List<int> body);

  /// The paths the homeserver asked for, in order.
  Future<List<String>> asked();
}

/// [WebPages] served from this process, next to a homeserver on this
/// machine.
class LocalWebPages implements WebPages {
  LocalWebPages._(this._server);

  final HttpServer _server;
  final Map<String, ({ContentType type, List<int> body})> _pages = {};
  final List<String> _asked = [];

  static Future<LocalWebPages> start() async {
    final pages = LocalWebPages._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    pages._server.listen(pages._answer);
    return pages;
  }

  /// The proxy the homeserver goes through for [WebPages.host].
  Uri get proxy => Uri.parse('http://127.0.0.1:${_server.port}');

  @override
  String url(String path) => 'http://${WebPages.host}$path';

  @override
  Future<void> serve(String path, ContentType type, List<int> body) async =>
      _pages[path] = (type: type, body: body);

  @override
  Future<List<String>> asked() async => List.of(_asked);

  void _answer(HttpRequest request) {
    final path = request.uri.path;
    final response = request.response;
    final page = request.uri.host == WebPages.host ? _pages[path] : null;
    if (request.method == 'GET') {
      _asked.add(path);
    }
    if (page == null) {
      response.statusCode = HttpStatus.notFound;
    } else {
      response.headers.contentType = page.type;
      response.add(page.body);
    }
    response.close();
  }

  Future<void> close() => _server.close(force: true);
}
