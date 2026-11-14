import 'dart:io';

/// Web pages the test homeserver previews for the scenarios, on a host of
/// their own that nothing resolves: the homeserver reaches it only through
/// this server, which it takes for an HTTP proxy for that host and no other
/// (see `TestHomeserver.start`). So the app sees links to an ordinary web
/// address, while no request leaves the machine.
class WebPages {
  WebPages._(this._server);

  static const host = 'pages.e2e.test';

  final HttpServer _server;
  final Map<String, ({ContentType type, List<int> body})> _pages = {};

  /// The paths the homeserver asked for, in order.
  final List<String> asked = [];

  static Future<WebPages> start() async {
    final pages = WebPages._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    pages._server.listen(pages._answer);
    return pages;
  }

  /// The proxy the homeserver goes through for [host].
  Uri get proxy => Uri.parse('http://127.0.0.1:${_server.port}');

  /// The address of the page at [path], as messages link to it.
  String url(String path) => 'http://$host$path';

  void serve(String path, ContentType type, List<int> body) =>
      _pages[path] = (type: type, body: body);

  void _answer(HttpRequest request) {
    final path = request.uri.path;
    final response = request.response;
    final page = request.uri.host == host ? _pages[path] : null;
    if (request.method == 'GET') {
      asked.add(path);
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
