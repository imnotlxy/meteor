import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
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

  /// Stands in for the browser of desktops, which the app opens through
  /// url_launcher, and for the sign-in page phones open in a session of the
  /// system (`BrowserSignIn` of meteor_files), which ends when the app
  /// closes it.
  void install() {
    UrlLauncherPlatform.instance = this;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_signInChannel, _answerSignIn);
  }

  static const _signInChannel = MethodChannel('cc.lxy.meteor/browser_sign_in');
  Completer<String?>? _signIn;

  Future<Object?> _answerSignIn(MethodCall call) async {
    switch (call.method) {
      case 'open':
        if (_signIn != null) {
          throw PlatformException(code: 'sign_in_in_progress');
        }
        final arguments = call.arguments as Map<Object?, Object?>;
        opened.add(Uri.parse(arguments['url']! as String));
        final signIn = _signIn = Completer<String?>();
        try {
          return await signIn.future;
        } finally {
          _signIn = null;
        }
      case 'close':
        _signIn?.complete(null);
        return null;
      default:
        // What the session claims, such as its scheme, the real one answers.
        final reply = await TestDefaultBinaryMessengerBinding
            .instance
            .defaultBinaryMessenger
            .delegate
            .send(
              _signInChannel.name,
              _signInChannel.codec.encodeMethodCall(call),
            );
        if (reply == null) throw MissingPluginException();
        return _signInChannel.codec.decodeEnvelope(reply);
    }
  }

  /// The page goes to [url], an address under the app's own scheme, which
  /// the system's session hands to the app instead of loading it.
  void comeBack(Uri url) => _signIn!.complete('$url');

  /// The user goes back to the app without finishing the page. A phone's
  /// sign-in page lies over the app, so it closes on the way, while a
  /// desktop's browser stays open beside it.
  void leave() => _signIn?.complete(null);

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
