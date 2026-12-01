import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/qr_login_page.dart';
import 'package:meteor/services/account_scope.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';
import 'package:meteor/widgets/qr_scanner/qr_scanner_view.dart';
import 'package:meteor/widgets/verification_flows_dialog.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import '../support/fake_native.dart';
import '../support/fake_qr_camera.dart';
import '../support/app_harness.dart';

const _server = 'https://matrix.example.org/';
const _code = [0x4d, 0x41, 0x54, 0x52, 0x49, 0x58, 0x02];
const _approvalPage = 'https://auth.example.org/link?code=ABCD-EFGH';

/// The system's way of opening a page, which says where each one went.
class _Browser extends UrlLauncherPlatform {
  final opened = <(String, PreferredLaunchMode)>[];
  bool opens = true;
  bool breaks = false;

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> canLaunch(String url) async => true;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    opened.add((url, options.mode));
    if (breaks) throw PlatformException(code: 'ACTIVITY_NOT_FOUND');
    return opens;
  }
}

Map<String, Object?> _progress(
  int attempt,
  String step, {
  bool qr = false,
  String? checkCode,
  String? userCode,
  String? verificationUri,
  String? failure,
  String? errorCode,
}) => {
  'attempt': attempt,
  'step': step,
  'qr': qr ? [1, 2, 3] : null,
  'qrCode': qr ? {'size': 3, 'modules': '101010101'} : null,
  'checkCode': checkCode,
  'userCode': userCode,
  'verificationUri': verificationUri,
  'failure': failure,
  'errorCode': errorCode,
  'error': null,
};

void main() {
  late FakeNative native;
  late FakeQrCamera camera;
  var nextAttempt = 1;

  setUp(() {
    nextAttempt = 1;
    native = FakeNative(
      responses: {
        'qr_login_start': (_) => nextAttempt++,
        'qr_login_grant': (_) => nextAttempt++,
      },
    );
    MeteorNative.instanceForTesting = native;
    camera = FakeQrCamera();
    QrCameraBackend.debugOverride = camera;
  });
  tearDown(() {
    MeteorNative.instanceForTesting = null;
    QrCameraBackend.debugOverride = null;
  });

  /// A page that waits spins without end, so settling is a route's time.
  Future<void> routeSettles(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> show(WidgetTester tester, QrLoginPage page) async {
    await pumpApp(
      tester,
      Builder(
        builder: (context) => Center(
          child: TextButton(
            onPressed: () =>
                Navigator.of(context)
                    .push(MaterialPageRoute<void>(builder: (_) => page)),
            child: const Text('open'),
          ),
        ),
      ),
      locale: const Locale('en'),
    );
    await tester.tap(find.text('open'));
    await routeSettles(tester);
  }

  Future<void> progress(WidgetTester tester, Map<String, Object?> step) async {
    native.emit('qr_login_progress', step);
    await tester.pump();
    await tester.pump();
  }

  Future<void> scan(WidgetTester tester, List<int> code) async {
    camera.show(code);
    await tester.pump();
    await tester.pump();
    await tester.pump();
  }

  List<Object?> cancelled() => [
    for (final command in native.commands)
      if (command.name == 'qr_login_cancel') command.args['attempt'],
  ];

  const signInScanning = QrLoginPage.signIn(
    serverNameOrUrl: _server,
    canScan: true,
    canShow: true,
  );
  const signInShowing = QrLoginPage.signIn(
    serverNameOrUrl: _server,
    canScan: false,
    canShow: true,
  );

  testWidgets('a new device with a camera scans, shows its check code, then '
      'the code to compare, and ends signed in', (tester) async {
    await show(tester, signInScanning);
    expect(find.byType(QrScannerView), findsOneWidget);
    expect(native.commands, isEmpty);

    await scan(tester, _code);
    final start = native.commands.single;
    expect(start.name, 'qr_login_start');
    expect(start.payload, _code);
    await progress(tester, _progress(1, 'connecting'));
    expect(find.byType(QrScannerView), findsOneWidget);

    await progress(tester, _progress(1, 'showingCheckCode', checkCode: '07'));
    expect(find.byType(QrScannerView), findsNothing);
    expect(camera.isOpen, isFalse);
    expect(find.text('07'), findsOneWidget);
    expect(find.text('Enter it on the other device when it asks.'), findsOne);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    await progress(
      tester,
      _progress(
        1,
        'waitingForApproval',
        checkCode: '07',
        userCode: 'ABCD-EFGH',
      ),
    );
    expect(find.text('07'), findsNothing);
    expect(find.text('ABCD-EFGH'), findsOneWidget);

    await progress(tester, _progress(1, 'finishing', userCode: 'ABCD-EFGH'));
    expect(find.text('Signing in…'), findsOneWidget);
    expect(find.text('ABCD-EFGH'), findsNothing);

    await progress(tester, _progress(1, 'done'));
    expect(find.text('Signed in'), findsOneWidget);

    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await routeSettles(tester);
    expect(cancelled(), isEmpty);
  });

  testWidgets('a code that is not for signing in is turned away over the '
      'camera picture, which goes on scanning', (tester) async {
    await show(tester, signInScanning);

    await scan(tester, const [1, 2, 3]);
    await progress(tester, _progress(1, 'failed', failure: 'notALoginCode'));

    expect(find.byType(QrScannerView), findsOneWidget);
    expect(camera.isOpen, isTrue);
    expect(find.text('This is not a QR code for signing in.'), findsOneWidget);
    expect(find.text('Could not sign in with the QR code'), findsNothing);

    await scan(tester, _code);
    expect(native.commands.last.payload, _code);
    expect(find.text('This is not a QR code for signing in.'), findsNothing);
    await progress(tester, _progress(2, 'failed', failure: 'wrongKindOfCode'));
    expect(
      find.text(
        'This code is from a device that is signing in as well. Scan the '
        'code of a signed-in device.',
      ),
      findsOneWidget,
    );
    expect(cancelled(), isEmpty);
  });

  testWidgets('a new device without a camera shows a code, and asks for the '
      'check code once it was scanned', (tester) async {
    await show(tester, signInShowing);

    final start = native.commands.single;
    expect(start.name, 'qr_login_start');
    expect(start.args, {'serverNameOrUrl': _server});
    expect(start.payload, isNull);
    expect(find.text('Connecting…'), findsOneWidget);

    await progress(tester, _progress(1, 'showingQr', qr: true));
    expect(find.byType(VerificationQrCodeView), findsOneWidget);
    expect(find.bySemanticsLabel('QR code for signing in'), findsOneWidget);
    expect(find.text('Scan a QR code instead'), findsNothing);

    await progress(tester, _progress(1, 'enteringCheckCode', qr: true));
    expect(find.byType(VerificationQrCodeView), findsNothing);
    final proceed = find.widgetWithText(FilledButton, 'Continue');
    expect(tester.widget<FilledButton>(proceed).onPressed, isNull);

    await tester.enterText(find.byType(TextField), '4x23');
    await tester.pump();
    expect(find.text('42'), findsOneWidget);
    await tester.tap(proceed);
    await tester.pump();

    expect(native.argsOf('qr_login_check_code'), [
      {'attempt': 1, 'code': '42'},
    ]);
    expect(find.byType(TextField), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
  });

  testWidgets('switching between scanning and showing gives up what ran', (
    tester,
  ) async {
    await show(tester, signInScanning);

    await tester.tap(find.text('Show a QR code instead'));
    await tester.pump();
    await progress(tester, _progress(1, 'showingQr', qr: true));
    expect(find.byType(VerificationQrCodeView), findsOneWidget);
    expect(camera.isOpen, isFalse);

    await tester.tap(find.text('Scan a QR code instead'));
    await tester.pump();
    expect(cancelled(), [1]);
    expect(find.byType(QrScannerView), findsOneWidget);

    // What the attempt given up still says is for nobody.
    await progress(tester, _progress(1, 'failed', failure: 'cancelled'));
    expect(find.byType(QrScannerView), findsOneWidget);
  });

  testWidgets('progress that overtakes the answer naming its attempt is '
      'kept, and that of other attempts left out', (tester) async {
    final answer = native.gates['qr_login_start'] = Completer();
    await show(tester, signInShowing);

    await progress(tester, _progress(7, 'showingQr', qr: true));
    await progress(tester, _progress(1, 'showingQr', qr: true));
    await progress(tester, _progress(7, 'failed', failure: 'expired'));
    expect(find.byType(VerificationQrCodeView), findsNothing);

    answer.complete();
    await tester.pump();
    await tester.pump();

    expect(find.byType(VerificationQrCodeView), findsOneWidget);
    expect(find.text('Could not sign in with the QR code'), findsNothing);
  });

  testWidgets('leaving gives the attempt up, also one still starting', (
    tester,
  ) async {
    await show(tester, signInShowing);
    await progress(tester, _progress(1, 'showingQr', qr: true));
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await routeSettles(tester);
    expect(cancelled(), [1]);

    final answer = native.gates['qr_login_start'] = Completer();
    await tester.tap(find.text('open'));
    await routeSettles(tester);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await routeSettles(tester);
    expect(cancelled(), [1]);
    answer.complete();
    await tester.pump();
    await tester.pump();
    expect(cancelled(), [1, 2]);
  });

  testWidgets('a device that is not signed in opens it without an account, '
      'scanning or showing', (tester) async {
    AccountScope.lendsToTests = false;
    addTearDown(() => AccountScope.lendsToTests = true);

    await show(tester, signInScanning);
    expect(tester.takeException(), isNull);
    expect(find.byType(QrScannerView), findsOneWidget);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await routeSettles(tester);

    await tester.tap(find.text('open'));
    await routeSettles(tester);
    await tester.pumpWidget(const SizedBox());
    await show(tester, signInShowing);
    expect(tester.takeException(), isNull);
    expect(native.commands.single.name, 'qr_login_start');
    await progress(tester, _progress(1, 'showingQr', qr: true));
    expect(
      find.textContaining('Scan this code with a device that is already'),
      findsOneWidget,
    );
  });

  testWidgets('a failure says why, and trying again starts anew', (
    tester,
  ) async {
    await show(tester, signInShowing);
    await progress(tester, _progress(1, 'showingQr', qr: true));

    await progress(tester, _progress(1, 'failed', failure: 'wrongCheckCode'));
    expect(find.text('Could not sign in with the QR code'), findsOneWidget);
    expect(find.text('The check code did not match.'), findsOneWidget);
    expect(find.byType(VerificationQrCodeView), findsNothing);

    await tester.tap(find.text('Retry'));
    await tester.pump();
    expect(native.argsOf('qr_login_start'), hasLength(2));
    expect(cancelled(), isEmpty);
    await progress(tester, _progress(2, 'showingQr', qr: true));
    expect(find.byType(VerificationQrCodeView), findsOneWidget);

    await progress(
      tester,
      _progress(2, 'failed', failure: 'error', errorCode: 'network'),
    );
    expect(find.text('No network connection'), findsOneWidget);
  });

  testWidgets('a start the hub refuses is a failure to try again from', (
    tester,
  ) async {
    native.responses['qr_login_start'] = commandFailure(
      'refused',
      'unsupported',
    );
    await show(tester, signInShowing);

    expect(find.text('Could not sign in with the QR code'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
  });

  group('the signed-in device', () {
    late _Browser browser;
    late UrlLauncherPlatform platformBrowser;

    setUp(() {
      platformBrowser = UrlLauncherPlatform.instance;
      browser = _Browser();
      UrlLauncherPlatform.instance = browser;
    });
    tearDown(() => UrlLauncherPlatform.instance = platformBrowser);

    QrLoginPage letIn({required bool canScan}) =>
        QrLoginPage.letIn(canScan: canScan, canShow: true);

    Future<void> askedToApprove(WidgetTester tester) async {
      await show(tester, letIn(canScan: false));
      await progress(tester, _progress(1, 'showingQr', qr: true));
      await progress(
        tester,
        _progress(
          1,
          'openingVerification',
          userCode: 'ABCD-EFGH',
          verificationUri: _approvalPage,
        ),
      );
    }

    for (final platform in TargetPlatform.values) {
      testWidgets('approves in the browser of ${platform.name}, and in no '
          'page of the app', (tester) async {
        debugDefaultTargetPlatformOverride = platform;
        await askedToApprove(tester);
        await routeSettles(tester);

        expect(browser.opened, [
          (_approvalPage, PreferredLaunchMode.externalApplication),
        ]);
        expect(find.byType(QrLoginPage), findsOneWidget);
        expect(native.argsOf('qr_login_verification_opened'), [
          {'attempt': 1, 'opened': true},
        ]);
        debugDefaultTargetPlatformOverride = null;
      });

      testWidgets('tells the hub when ${platform.name} has no browser to '
          'open', (tester) async {
        debugDefaultTargetPlatformOverride = platform;
        browser.breaks = true;
        await askedToApprove(tester);

        expect(browser.opened, hasLength(1));
        expect(native.argsOf('qr_login_verification_opened'), [
          {'attempt': 1, 'opened': false},
        ]);
        debugDefaultTargetPlatformOverride = null;
      });
    }

    testWidgets('scans the new one, opens the page to approve it on, and '
        'says when the new device is in', (tester) async {
      await show(tester, letIn(canScan: true));
      expect(
        find.text(
          'On the new device, choose to sign in with a QR code, and scan '
          'the code it shows.',
        ),
        findsOneWidget,
      );

      await scan(tester, _code);
      final grant = native.commands.single;
      expect(grant.name, 'qr_login_grant');
      expect(grant.payload, _code);

      await progress(tester, _progress(1, 'showingCheckCode', checkCode: '31'));
      expect(find.text('31'), findsOneWidget);

      await progress(
        tester,
        _progress(
          1,
          'openingVerification',
          userCode: 'ABCD-EFGH',
          verificationUri: _approvalPage,
        ),
      );
      expect(browser.opened, [
        (_approvalPage, PreferredLaunchMode.externalApplication),
      ]);
      expect(native.argsOf('qr_login_verification_opened'), [
        {'attempt': 1, 'opened': true},
      ]);

      await progress(
        tester,
        _progress(
          1,
          'waitingForApproval',
          userCode: 'ABCD-EFGH',
          verificationUri: _approvalPage,
        ),
      );
      // The code is for the new device to show and this one's page to match.
      expect(find.text('ABCD-EFGH'), findsNothing);
      await tester.tap(find.text('Open the page again'));
      await tester.pump();
      expect(browser.opened, hasLength(2));
      expect(native.argsOf('qr_login_verification_opened'), hasLength(1));

      await progress(tester, _progress(1, 'done'));
      expect(find.text('The new device is signed in'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await routeSettles(tester);
      expect(find.text('open'), findsOneWidget);
      expect(cancelled(), isEmpty);
    });

    testWidgets('shows a code when it can not scan, and tells the hub when '
        'the page to approve on does not open', (tester) async {
      browser.opens = false;
      await show(tester, letIn(canScan: false));
      expect(native.commands.single.name, 'qr_login_grant');
      expect(native.commands.single.payload, isNull);

      await progress(tester, _progress(1, 'showingQr', qr: true));
      expect(
        find.text('Scan this code with the device you want to sign in.'),
        findsOneWidget,
      );

      await progress(
        tester,
        _progress(1, 'openingVerification', verificationUri: _approvalPage),
      );
      expect(native.argsOf('qr_login_verification_opened'), [
        {'attempt': 1, 'opened': false},
      ]);

      await progress(
        tester,
        _progress(1, 'failed', failure: 'cannotOpenVerification'),
      );
      expect(
        find.text("Your account's page could not be opened."),
        findsOneWidget,
      );
    });

    testWidgets('names the kind of code it wants when it scanned that of '
        'another signed-in device', (tester) async {
      await show(tester, letIn(canScan: true));
      await scan(tester, _code);
      await progress(
        tester,
        _progress(1, 'failed', failure: 'wrongKindOfCode'),
      );

      expect(
        find.text(
          'This code is from a signed-in device. Scan the code the new '
          'device shows.',
        ),
        findsOneWidget,
      );
      expect(find.byType(QrScannerView), findsOneWidget);
    });

    testWidgets('gives up an attempt that Rust made as the session ended, '
        'and shows nothing of it', (tester) async {
      final answer = native.gates['qr_login_grant'] = Completer();
      await show(tester, letIn(canScan: false));
      expect(native.commands.single.name, 'qr_login_grant');

      // The page is still there when the answer comes.
      AccountScope.endForTesting();
      answer.complete();
      await tester.pump();
      await tester.pump();

      expect(cancelled(), [1]);
      expect(tester.takeException(), isNull);
      expect(find.text('Could not sign in with the QR code'), findsNothing);

      await progress(tester, _progress(1, 'showingQr', qr: true));
      expect(
        find.text('Scan this code with the device you want to sign in.'),
        findsNothing,
      );
      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await routeSettles(tester);
      expect(cancelled(), [1]);
    });
  });
}
