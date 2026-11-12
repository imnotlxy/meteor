import 'dart:convert';
import 'dart:io';

import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

/// What a page answered with.
typedef VisitedPage = ({int status, String body});

/// Stands in for the browser a login opens, which a headless session lacks.
/// It only remembers what it was asked to open: a scenario plays the user and
/// the identity provider by visiting the app's redirect itself.
class HeadlessBrowser extends UrlLauncherPlatform {
  static final _refresh = RegExp(
    r'http-equiv="refresh" content="0;url=([^"]+)"',
  );

  final opened = <Uri>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> canLaunch(String url) async => true;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    opened.add(Uri.parse(url));
    return true;
  }

  /// Opens a connection without asking for anything, as browsers do ahead of
  /// a page they expect.
  Future<Socket> preconnect(Uri url) => Socket.connect(url.host, url.port);

  /// Fetches [url] and follows its redirects, and refreshes as a page without
  /// scripts does, like a tab would.
  Future<VisitedPage> visit(Uri url) async {
    final client = HttpClient();
    try {
      final response = await (await client.getUrl(url)).close();
      final body = await response.transform(utf8.decoder).join();
      final refresh = _refresh.firstMatch(body)?.group(1);
      if (refresh != null) {
        return await visit(
          response.redirects.lastOrNull?.location.resolve(refresh) ??
              url.resolve(refresh),
        );
      }
      return (status: response.statusCode, body: body);
    } finally {
      client.close(force: true);
    }
  }

  /// Whether anything still listens where [url] points.
  Future<bool> isListening(Uri url) async {
    try {
      (await preconnect(url)).destroy();
      return true;
    } on SocketException {
      return false;
    } on OSError {
      // A listener closing while the connection is made resets it, which
      // dart:io throws bare.
      return false;
    }
  }
}
