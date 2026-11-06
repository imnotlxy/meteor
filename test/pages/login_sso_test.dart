import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import '../support/fake_native.dart';
import '../support/test_settings.dart';

class _Browser extends UrlLauncherPlatform {
  final opened = <String>[];
  bool opens = true;

  /// The next launch answers only with this.
  Completer<bool>? nextLaunch;

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> canLaunch(String url) async => true;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    opened.add(url);
    final launch = nextLaunch;
    nextLaunch = null;
    return launch == null ? opens : launch.future;
  }
}

class _WebViews extends WebViewPlatform {
  NavigationRequestCallback? onNavigationRequest;

  @override
  PlatformNavigationDelegate createPlatformNavigationDelegate(
    PlatformNavigationDelegateCreationParams params,
  ) => _Delegate(params, this);

  @override
  PlatformWebViewController createPlatformWebViewController(
    PlatformWebViewControllerCreationParams params,
  ) => _Controller(params);

  @override
  PlatformWebViewWidget createPlatformWebViewWidget(
    PlatformWebViewWidgetCreationParams params,
  ) => _WebViewWidget(params);
}

class _Delegate extends PlatformNavigationDelegate {
  _Delegate(super.params, this._webViews) : super.implementation();

  final _WebViews _webViews;

  @override
  Future<void> setOnNavigationRequest(
    NavigationRequestCallback onNavigationRequest,
  ) async => _webViews.onNavigationRequest = onNavigationRequest;
}

class _Controller extends PlatformWebViewController {
  _Controller(super.params) : super.implementation();

  @override
  Future<void> setJavaScriptMode(JavaScriptMode mode) async {}

  @override
  Future<void> setPlatformNavigationDelegate(
    PlatformNavigationDelegate handler,
  ) async {}

  @override
  Future<void> loadRequest(LoadRequestParams params) async {}
}

class _WebViewWidget extends PlatformWebViewWidget {
  _WebViewWidget(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

final _desktop = TargetPlatformVariant.only(TargetPlatform.linux);

const _authUrl = 'https://auth.example.org/authorize';
const _redirectUri = 'http://127.0.0.1:1234/callback';

Map<String, Object?> _loginUrl(int attempt, {String? redirectUri}) => {
  'attempt': attempt,
  'authUrl': _authUrl,
  'redirectUri': redirectUri,
};

void main() {
  late FakeNative native;
  late _Browser browser;
  late _WebViews webViews;
  late AppSettingsController settings;
  var nextAttempt = 1;

  List<Object?> aborted() => [
    for (final command in native.commands)
      if (command.name == 'oauth_abort_login') command.args['attempt'],
  ];

  setUp(() {
    nextAttempt = 1;
    native = FakeNative(
      responses: {
        'probe_login_types': {
          'homeserverUrl': 'https://matrix.example.org/',
          'supportsPassword': false,
          'supportsSso': true,
          'supportsOauth': true,
          'ssoOauthAwarePreferred': true,
          'ssoIdentityProviders': <Object>[],
        },
        'oauth_login': (_) => _loginUrl(nextAttempt++),
      },
    );
    MeteorNative.instanceForTesting = native;
    browser = _Browser();
    UrlLauncherPlatform.instance = browser;
    webViews = _WebViews();
    WebViewPlatform.instance = webViews;
    settings = createTestSettings();
  });
  tearDown(() {
    MeteorNative.instanceForTesting = null;
    settings.dispose();
  });

  Future<void> showSsoSection(WidgetTester tester) async {
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: const MaterialApp(
          locale: Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: LoginPage(),
        ),
      ),
    );
    await tester.enterText(find.byType(TextFormField), 'example.org');
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
  }

  Future<void> startLogin(WidgetTester tester) async {
    await tester.tap(find.text('Continue with Single Sign-On'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
  }

  Future<void> leaveMethodsPage(WidgetTester tester) async {
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
  }

  testWidgets('tells the browser page what to say in the app language', (
    tester,
  ) async {
    await showSsoSection(tester);
    await startLogin(tester);

    final args = native.commands
        .lastWhere((command) => command.name == 'oauth_login')
        .args;
    expect(args['callbackPage'], {
      'finishingTitle': 'Finishing sign-in…',
      'successTitle': 'Signed in',
      'successMessage': 'You can close this tab and return to Meteor.',
      'failureTitle': 'Sign-in failed',
      'failureMessage': 'You can close this tab and try again in Meteor.',
    });
    expect(browser.opened, [_authUrl]);
  }, variant: _desktop);

  testWidgets('leaving the page aborts the attempt in the browser', (
    tester,
  ) async {
    await showSsoSection(tester);
    await startLogin(tester);

    await leaveMethodsPage(tester);

    expect(aborted(), [1]);
  }, variant: _desktop);

  testWidgets('leaving while the login starts aborts what it started', (
    tester,
  ) async {
    await showSsoSection(tester);
    final started = native.gates['oauth_login'] = Completer();
    await startLogin(tester);

    await leaveMethodsPage(tester);
    expect(aborted(), isEmpty);
    started.complete();
    await tester.pumpAndSettle();

    expect(aborted(), [1]);
    expect(browser.opened, isEmpty);
  }, variant: _desktop);

  testWidgets('cancelling while the login starts opens no browser', (
    tester,
  ) async {
    await showSsoSection(tester);
    final started = native.gates['oauth_login'] = Completer();
    await startLogin(tester);

    await tester.tap(find.text('Cancel'));
    await tester.pump();
    started.complete();
    await tester.pumpAndSettle();

    expect(aborted(), [1]);
    expect(browser.opened, isEmpty);
    expect(find.text('Continue with Single Sign-On'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('the outcome of an earlier attempt is not this one\'s', (
    tester,
  ) async {
    await showSsoSection(tester);
    await startLogin(tester);
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await startLogin(tester);

    native.emit('login_completed', {
      'attempt': 1,
      'success': false,
      'errorCode': 'server',
    });
    await tester.pump();
    await tester.pump();
    expect(find.text('Waiting for browser…'), findsOneWidget);

    native.emit('login_completed', {
      'attempt': 2,
      'success': false,
      'errorCode': 'loginCancelled',
    });
    await tester.pumpAndSettle();
    expect(find.text('The sign-in was cancelled in the browser'), findsOne);
    expect(find.text('Continue with Single Sign-On'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('a browser that does not open gives the attempt up', (
    tester,
  ) async {
    browser.opens = false;
    await showSsoSection(tester);
    await startLogin(tester);
    await tester.pumpAndSettle();

    expect(aborted(), [1]);
    expect(find.text('Continue with Single Sign-On'), findsOneWidget);
  }, variant: _desktop);

  group('when the launch of an attempt given up on fails late', () {
    Future<Completer<bool>> leaveLaunchingForTheNext(
      WidgetTester tester,
    ) async {
      final launch = browser.nextLaunch = Completer<bool>();
      await showSsoSection(tester);
      await startLogin(tester);
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await startLogin(tester);
      return launch;
    }

    void expectNextStillWaiting(WidgetTester tester) {
      expect(aborted(), [1]);
      expect(find.text('Waiting for browser…'), findsOneWidget);
      expect(find.text('Could not open browser for OAuth login'), findsNothing);
    }

    testWidgets('a refused launch leaves the next attempt alone', (
      tester,
    ) async {
      final launch = await leaveLaunchingForTheNext(tester);

      launch.complete(false);
      await tester.pump();

      expectNextStillWaiting(tester);
    }, variant: _desktop);

    testWidgets('a launch that throws leaves the next attempt alone', (
      tester,
    ) async {
      final launch = await leaveLaunchingForTheNext(tester);

      launch.completeError(PlatformException(code: 'no_browser'));
      await tester.pump();

      expectNextStillWaiting(tester);
    }, variant: _desktop);
  });

  testWidgets('a launch that throws for the current attempt gives it up', (
    tester,
  ) async {
    final launch = browser.nextLaunch = Completer<bool>();
    await showSsoSection(tester);
    await startLogin(tester);

    launch.completeError(PlatformException(code: 'no_browser'));
    await tester.pump();

    expect(aborted(), [1]);
    expect(find.text('Continue with Single Sign-On'), findsOneWidget);
  }, variant: _desktop);

  group('once the browser came back', () {
    Future<void> startFinishing(WidgetTester tester) async {
      await showSsoSection(tester);
      await startLogin(tester);
      native.emit('browser_login_finishing', 1);
      await tester.pump();
    }

    testWidgets('the attempt can be neither cancelled nor left', (
      tester,
    ) async {
      await startFinishing(tester);

      expect(find.text('Finishing sign-in…'), findsOneWidget);
      expect(find.text('Cancel'), findsNothing);
      expect(find.text('Waiting for browser…'), findsNothing);

      await tester.tap(find.byType(BackButton));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));

      expect(find.text('Finishing sign-in…'), findsOneWidget);
      expect(aborted(), isEmpty);
      expect(native.argsOf('oauth_login'), hasLength(1));
      native.emit('login_completed', {
        'attempt': 1,
        'success': false,
        'errorCode': 'forbidden',
      });
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: _desktop);

    testWidgets('a failure hands the choice back', (tester) async {
      await startFinishing(tester);

      native.emit('login_completed', {
        'attempt': 1,
        'success': false,
        'errorCode': 'forbidden',
      });
      await tester.pump();

      expect(find.text('Finishing sign-in…'), findsNothing);
      await startLogin(tester);
      expect(native.argsOf('oauth_login'), hasLength(2));
    }, variant: _desktop);

    testWidgets('news of another attempt changes nothing', (tester) async {
      await showSsoSection(tester);
      await startLogin(tester);

      native.emit('browser_login_finishing', 7);
      await tester.pump();

      expect(find.text('Waiting for browser…'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);
    }, variant: _desktop);

    testWidgets('leaving anyway does not abort what is being committed', (
      tester,
    ) async {
      await startFinishing(tester);

      await tester.pumpWidget(const SizedBox.shrink());

      expect(aborted(), isEmpty);
    }, variant: _desktop);
  });

  group('with only m.login.sso', () {
    void offerLegacySso(List<Object> providers) {
      native.responses['probe_login_types'] = {
        'homeserverUrl': 'https://matrix.example.org/',
        'supportsPassword': false,
        'supportsSso': true,
        'supportsOauth': false,
        'ssoOauthAwarePreferred': false,
        'ssoIdentityProviders': providers,
      };
      native.responses['sso_login'] = (_) => _loginUrl(nextAttempt++);
    }

    testWidgets('each identity provider has a button that starts at it', (
      tester,
    ) async {
      offerLegacySso([
        {'id': 'rocket', 'name': 'Rocket ID', 'icon': 'mxc://x/rocket'},
        {'id': 'probe', 'name': 'Probe Pass'},
      ]);
      await showSsoSection(tester);

      expect(find.text('Continue with Single Sign-On'), findsNothing);
      expect(find.text('Continue with Rocket ID'), findsOneWidget);
      expect(native.argsOf('sso_provider_icon').single, {
        'homeserverUrl': 'https://matrix.example.org/',
        'mxcUri': 'mxc://x/rocket',
      });

      await tester.tap(find.text('Continue with Probe Pass'));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));

      expect(native.argsOf('sso_login').single['idpId'], 'probe');
      expect(native.argsOf('oauth_login'), isEmpty);
      expect(find.text('Continue with Rocket ID'), findsOneWidget);
      expect(find.text('Waiting for browser…'), findsOneWidget);
      expect(browser.opened, [_authUrl]);
    }, variant: _desktop);

    testWidgets('without named providers one button starts the login', (
      tester,
    ) async {
      offerLegacySso([]);
      await showSsoSection(tester);
      await startLogin(tester);

      expect(native.argsOf('sso_login').single.containsKey('idpId'), isFalse);
      expect(browser.opened, [_authUrl]);
    }, variant: _desktop);
  });

  group('on mobile', () {
    setUp(() {
      native.responses['oauth_login'] = (_) =>
          _loginUrl(nextAttempt++, redirectUri: _redirectUri);
    });

    testWidgets('the system back button aborts and allows another try', (
      tester,
    ) async {
      await showSsoSection(tester);
      await startLogin(tester);
      await tester.pump(const Duration(seconds: 1));
      expect(browser.opened, isEmpty);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(aborted(), [1]);
      expect(find.text('Continue with Single Sign-On'), findsOneWidget);
    });

    testWidgets('the close button aborts as well', (tester) async {
      await showSsoSection(tester);
      await startLogin(tester);
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();

      expect(aborted(), [1]);
      expect(find.text('Continue with Single Sign-On'), findsOneWidget);
    });

    testWidgets('the redirect goes to its attempt and aborts nothing', (
      tester,
    ) async {
      await showSsoSection(tester);
      await startLogin(tester);
      await tester.pumpAndSettle();

      const redirect = '$_redirectUri?state=s&code=c';
      final decision = await webViews.onNavigationRequest!(
        const NavigationRequest(url: redirect, isMainFrame: true),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(decision, NavigationDecision.prevent);
      final delivered = native.commands.last;
      expect(delivered.name, 'oauth_redirect');
      expect(delivered.args, {'attempt': 1, 'redirectUrl': redirect});
      expect(aborted(), isEmpty);
      expect(find.text('Waiting for browser…'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('no redirect to watch for ends the wait', (tester) async {
      native.responses['oauth_login'] = (_) => _loginUrl(nextAttempt++);
      await showSsoSection(tester);
      await startLogin(tester);
      await tester.pumpAndSettle();

      expect(aborted(), [1]);
      expect(find.text('Login failed'), findsOneWidget);
      expect(find.text('Continue with Single Sign-On'), findsOneWidget);
    });
  });
}
