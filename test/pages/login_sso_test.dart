import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/account_summary.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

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

/// Stands in for the system's authentication session, which the page under
/// test reaches through the channel of `BrowserSignIn`.
class _SignInSession {
  static const _channel = MethodChannel('cc.lxy.meteor/browser_sign_in');

  final opened = <Object?>[];
  var closedByTheApp = 0;
  Completer<String?>? _answer;

  bool get isOpen => _answer != null;

  void install(TestDefaultBinaryMessenger messenger) {
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method == 'close') {
        closedByTheApp++;
        if (isOpen) close();
        return null;
      }
      opened.add(call.arguments);
      return (_answer = Completer()).future;
    });
  }

  void uninstall(TestDefaultBinaryMessenger messenger) =>
      messenger.setMockMethodCallHandler(_channel, null);

  void _end(void Function(Completer<String?> answer) end) {
    final answer = _answer!;
    _answer = null;
    end(answer);
  }

  void comeBackWith(String redirect) => _end((it) => it.complete(redirect));

  void close() => _end((it) => it.complete(null));

  void failWith(String code) =>
      _end((it) => it.completeError(PlatformException(code: code)));
}

final _desktop = TargetPlatformVariant.only(TargetPlatform.linux);

const _authUrl = 'https://auth.example.org/authorize';
const _redirectUri = 'org.example.meteor:/login/callback';

Map<String, Object?> _loginUrl(
  int attempt, {
  String? redirectUri,
  String? redirectState,
}) => {
  'attempt': attempt,
  'authUrl': _authUrl,
  'redirectUri': redirectUri,
  'redirectState': redirectState,
};

void main() {
  late FakeNative native;
  late _Browser browser;
  late _SignInSession session;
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
          'supportsQrLogin': false,
          'qrLoginCanShow': false,
          'supportsRegistration': false,
        },
        'oauth_login': (_) => _loginUrl(nextAttempt++),
      },
    );
    MeteorNative.instanceForTesting = native;
    browser = _Browser();
    final platformBrowser = UrlLauncherPlatform.instance;
    UrlLauncherPlatform.instance = browser;
    addTearDown(() => UrlLauncherPlatform.instance = platformBrowser);
    session = _SignInSession()
      ..install(
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger,
      );
    settings = createTestSettings();
  });
  tearDown(() {
    session.uninstall(
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger,
    );
    MeteorNative.instanceForTesting = null;
    settings.dispose();
  });

  Future<void> showSsoSection(
    WidgetTester tester, {
    AccountSummary? signInAgainTo,
  }) async {
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: LoginPage(signInAgainTo: signInAgainTo),
        ),
      ),
    );
    if (signInAgainTo == null) {
      await tester.enterText(find.byType(TextFormField), 'example.org');
    }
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

  group('where the server registers accounts', () {
    void offerRegistration() {
      final probe =
          native.responses['probe_login_types']! as Map<String, Object?>;
      probe['supportsRegistration'] = true;
    }

    Future<void> startRegistration(WidgetTester tester) async {
      await tester.tap(find.text('Create account'));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
    }

    testWidgets('creating an account is the same login, started there', (
      tester,
    ) async {
      offerRegistration();
      await showSsoSection(tester);

      await startRegistration(tester);

      final args = native.argsOf('oauth_login').single;
      expect(args['createAccount'], isTrue);
      expect(args['serverNameOrUrl'], 'https://matrix.example.org/');
      expect(browser.opened, [_authUrl]);
      expect(find.text('Waiting for browser…'), findsOneWidget);
      expect(find.text('Continue with Single Sign-On'), findsOneWidget);
      expect(find.text('Create account'), findsNothing);
    }, variant: _desktop);

    testWidgets('signing in there asks for no registration', (tester) async {
      offerRegistration();
      await showSsoSection(tester);

      await startLogin(tester);

      expect(native.argsOf('oauth_login').single['createAccount'], isFalse);
      expect(find.text('Create account'), findsOneWidget);
      expect(find.text('Continue with Single Sign-On'), findsNothing);
    }, variant: _desktop);

    testWidgets('a registration given up can be followed by a login', (
      tester,
    ) async {
      offerRegistration();
      await showSsoSection(tester);
      await startRegistration(tester);

      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await startLogin(tester);

      expect(aborted(), [1]);
      expect(
        [
          for (final args in native.argsOf('oauth_login'))
            args['createAccount'],
        ],
        [true, false],
      );
      expect(find.text('Create account'), findsOneWidget);
    }, variant: _desktop);

    testWidgets('a registration that does not start leaves both ways open', (
      tester,
    ) async {
      offerRegistration();
      native.responses['oauth_login'] = (Map<String, Object?> args) =>
          args['createAccount'] == true
          ? const NativeCommandResult(
              ok: false,
              error: 'the server does not offer to create accounts',
              errorCode: 'unknown',
              json: null,
              bytes: null,
            )
          : _loginUrl(nextAttempt++);
      await showSsoSection(tester);

      await startRegistration(tester);

      expect(find.text('Login failed'), findsOneWidget);
      final reveal = tester.widget<MotionReveal>(
        find.ancestor(
          of: find.text('Login failed'),
          matching: find.byType(MotionReveal),
        ),
      );
      expect(reveal.pace, RevealPace.notice);
      expect(find.text('Waiting for browser…'), findsNothing);
      expect(browser.opened, isEmpty);
      expect(aborted(), isEmpty);
      for (final label in ['Continue with Single Sign-On', 'Create account']) {
        final button = tester.widget<ButtonStyleButton>(
          find.ancestor(
            of: find.text(label),
            matching: find.bySubtype<ButtonStyleButton>(),
          ),
        );
        expect(button.onPressed, isNotNull, reason: label);
      }

      await startLogin(tester);
      await tester.pump(Durations.short3);

      expect(native.argsOf('oauth_login').last['createAccount'], isFalse);
      expect(browser.opened, [_authUrl]);
      expect(find.text('Login failed'), findsNothing);
    }, variant: _desktop);

    testWidgets('an account signed in to again is not created', (tester) async {
      offerRegistration();
      await showSsoSection(
        tester,
        signInAgainTo: const AccountSummary(
          id: 'account',
          userId: '@me:example.org',
          homeserverUrl: 'https://matrix.example.org/',
          needsSignIn: true,
        ),
      );

      expect(find.text('Continue with Single Sign-On'), findsOneWidget);
      expect(find.text('Create account'), findsNothing);
    }, variant: _desktop);

    testWidgets('on mobile it goes through the session of the system as well', (
      tester,
    ) async {
      offerRegistration();
      native.responses['oauth_login'] = (_) => _loginUrl(
        nextAttempt++,
        redirectUri: _redirectUri,
        redirectState: 's',
      );
      await showSsoSection(tester);

      await startRegistration(tester);

      expect(native.argsOf('oauth_login').single['createAccount'], isTrue);
      expect(session.opened, [
        {'url': _authUrl, 'callbackUri': _redirectUri, 'callbackState': 's'},
      ]);
      expect(browser.opened, isEmpty);

      const redirect = '$_redirectUri?state=s&code=c';
      session.comeBackWith(redirect);
      await tester.pump();

      final delivered = native.commands.last;
      expect(delivered.name, 'oauth_redirect');
      expect(delivered.args, {'attempt': 1, 'redirectUrl': redirect});
      expect(aborted(), isEmpty);
    });
  });

  testWidgets('a server that registers no accounts offers none', (
    tester,
  ) async {
    await showSsoSection(tester);

    expect(find.text('Continue with Single Sign-On'), findsOneWidget);
    expect(find.text('Create account'), findsNothing);
  }, variant: _desktop);

  group('with only m.login.sso', () {
    void offerLegacySso(List<Object> providers) {
      native.responses['probe_login_types'] = {
        'homeserverUrl': 'https://matrix.example.org/',
        'supportsPassword': false,
        'supportsSso': true,
        'supportsOauth': false,
        'ssoOauthAwarePreferred': false,
        'ssoIdentityProviders': providers,
        'supportsQrLogin': false,
        'qrLoginCanShow': false,
        'supportsRegistration': false,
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

    testWidgets('registration is no part of this login, whatever is said', (
      tester,
    ) async {
      offerLegacySso([]);
      final probe =
          native.responses['probe_login_types']! as Map<String, Object?>;
      probe['supportsRegistration'] = true;
      await showSsoSection(tester);

      expect(find.text('Continue with Single Sign-On'), findsOneWidget);
      expect(find.text('Create account'), findsNothing);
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
      native.responses['oauth_login'] = (_) => _loginUrl(
        nextAttempt++,
        redirectUri: _redirectUri,
        redirectState: 's',
      );
    });

    List<Map<String, Object?>> delivered() => [
      for (final command in native.commands)
        if (command.name == 'oauth_redirect') command.args,
    ];

    testWidgets('the page opens in the session of the system', (tester) async {
      await showSsoSection(tester);
      await startLogin(tester);

      expect(session.opened, [
        {'url': _authUrl, 'callbackUri': _redirectUri, 'callbackState': 's'},
      ]);
      expect(browser.opened, isEmpty);
      expect(find.text('Waiting for browser…'), findsOneWidget);
      expect(aborted(), isEmpty);
    });

    testWidgets('closing the page aborts and allows another try', (
      tester,
    ) async {
      await showSsoSection(tester);
      await startLogin(tester);

      session.close();
      await tester.pumpAndSettle();

      expect(aborted(), [1]);
      expect(delivered(), isEmpty);
      expect(find.text('Waiting for browser…'), findsNothing);
      expect(find.text('Login failed'), findsNothing);

      await startLogin(tester);
      const redirect = '$_redirectUri?state=s&code=c';
      session.comeBackWith(redirect);
      await tester.pump();

      expect(session.opened, hasLength(2));
      expect(delivered(), [
        {'attempt': 2, 'redirectUrl': redirect},
      ]);
      expect(aborted(), [1]);
    });

    testWidgets('the redirect goes to its attempt and aborts nothing', (
      tester,
    ) async {
      await showSsoSection(tester);
      await startLogin(tester);

      const redirect = '$_redirectUri?state=s&code=c';
      session.comeBackWith(redirect);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(delivered(), [
        {'attempt': 1, 'redirectUrl': redirect},
      ]);
      expect(aborted(), isEmpty);
      expect(find.text('Waiting for browser…'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    for (final code in [
      'no_browser',
      'sign_in_in_progress',
      'sign_in_failed',
    ]) {
      testWidgets('a page that does not open ($code) allows another try', (
        tester,
      ) async {
        await showSsoSection(tester);
        await startLogin(tester);

        session.failWith(code);
        await tester.pumpAndSettle();

        expect(aborted(), [1]);
        expect(delivered(), isEmpty);
        expect(
          find.text('Could not open browser for OAuth login'),
          findsOneWidget,
        );
        expect(find.text('Continue with Single Sign-On'), findsOneWidget);
        expect(find.text('Waiting for browser…'), findsNothing);
      });
    }

    testWidgets('a redirect after leaving still goes to its own attempt', (
      tester,
    ) async {
      await showSsoSection(tester);
      await startLogin(tester);
      await leaveMethodsPage(tester);
      expect(aborted(), [1]);

      const redirect = '$_redirectUri?state=s&code=c';
      session.comeBackWith(redirect);
      await tester.pump();

      expect(delivered(), [
        {'attempt': 1, 'redirectUrl': redirect},
      ]);
      expect(aborted(), [1]);
    });

    testWidgets('closing the page of an attempt left behind aborts no other', (
      tester,
    ) async {
      await showSsoSection(tester);
      await startLogin(tester);
      await leaveMethodsPage(tester);

      session.close();
      await tester.pump();

      expect(aborted(), [1]);
    });

    group('with a page that comes back to an address Rust listens on', () {
      setUp(() {
        native.responses['oauth_login'] = (_) => _loginUrl(nextAttempt++);
      });

      testWidgets('the session watches for no redirect', (tester) async {
        await showSsoSection(tester);
        await startLogin(tester);

        expect(session.opened, [
          {
            'url': _authUrl,
            'callbackUri': null,
            'callbackState': null,
            'noticeChannel': 'Sign-in',
            'noticeTitle': 'Waiting for browser…',
          },
        ]);
        expect(browser.opened, isEmpty);
        expect(find.text('Waiting for browser…'), findsOneWidget);
        expect(aborted(), isEmpty);
      });

      testWidgets('the page is closed once it came back', (tester) async {
        await showSsoSection(tester);
        await startLogin(tester);

        native.emit('browser_login_finishing', 1);
        await tester.pump();
        await tester.pump();

        expect(session.closedByTheApp, 1);
        expect(session.isOpen, isFalse);
        expect(find.text('Finishing sign-in…'), findsOneWidget);
        expect(aborted(), isEmpty);
        expect(delivered(), isEmpty);
        await tester.pumpWidget(const SizedBox.shrink());
      });

      testWidgets('the page of another attempt stays open', (tester) async {
        await showSsoSection(tester);
        await startLogin(tester);

        native.emit('browser_login_finishing', 7);
        await tester.pump();
        await tester.pump();

        expect(session.closedByTheApp, 0);
        expect(session.isOpen, isTrue);
        expect(find.text('Waiting for browser…'), findsOneWidget);
      });

      testWidgets('closing the page aborts and allows another try', (
        tester,
      ) async {
        await showSsoSection(tester);
        await startLogin(tester);

        session.close();
        await tester.pumpAndSettle();

        expect(aborted(), [1]);
        expect(find.text('Login failed'), findsNothing);
        expect(find.text('Continue with Single Sign-On'), findsOneWidget);
      });
    });
  });
}
