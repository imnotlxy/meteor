import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/account_summary.dart';
import 'package:meteor/pages/devices_page.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/services/app_lock/sign_out_everywhere.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/sign_out.dart';
import 'package:meteor/widgets/mxc_image.dart';
import 'package:meteor/services/account_scope.dart';

import '../support/fake_native.dart';
import '../support/test_settings.dart';
import '../support/message_documents.dart';
import '../support/app_harness.dart';

Map<String, Object?> _profile(String matrixId, String displayName) => {
  'matrixId': matrixId,
  'displayName': displayName,
  'avatarUrl': null,
};

Map<String, Object?> _account(
  String id,
  String userId, {
  bool isActive = false,
}) => {
  'id': id,
  'userId': userId,
  'homeserverUrl': 'http://localhost:8008/',
  'displayName': null,
  'avatarUrl': null,
  'avatarPath': null,
  'isActive': isActive,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'needsSignIn': false,
};

void main() {
  readHtmlWithoutDocuments();
  late FakeNative native;
  late List<String> calls;
  late SignOutController controller;

  setUp(() {
    native = FakeNative(logsOut: true);
    native.responses['user_presences'] = <Object>[];
    native.responses['account_management'] = {'isExternal': false};
    MeteorNative.instanceForTesting = native;
    calls = [];
    controller = SignOutController(
      removePusher: () async {
        calls.add('removePusher');
      },
      discardPushRegistration: () async {
        calls.add('discardPushRegistration');
      },
      // As the app does, which holds the scope of the session.
      endSession: () {
        AccountScope.endForTesting();
        clearSessionCaches();
      },
    )..start();
    AccountScope.endForTesting();
  });

  tearDown(() {
    controller.dispose();
    AccountScope.endForTesting();
    MeteorNative.instanceForTesting = null;
  });

  Future<void> signInAs(String matrixId, String displayName) async {
    native.responses['account_info'] = _profile(matrixId, displayName);
    await AccountScope.forTesting.accountInfo.fetch();
  }

  Future<void> pumpPage(WidgetTester tester, Widget page) async {
    useViewSize(tester, const Size(600, 1600));
    final settings = testSettings();
    await tester.pumpWidget(
      SignOutScope(
        controller: controller,
        child: testApp(settings: settings, home: page),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// The page keeps its logout spinner because nothing navigates away from it
  /// here, so the frames are pumped explicitly instead of settling.
  Future<void> settleSignOut(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  void expectSignedOutThroughTheSharedFlow() {
    expect(calls, ['removePusher', 'discardPushRegistration']);
    expect(native.commandNames.where((name) => name == 'logout'), hasLength(1));
    expect(AccountScope.forTesting.accountInfo.profile, isNull);
  }

  group('every logout entry point uses the shared flow', () {
    testWidgets('settings page', (tester) async {
      await signInAs('@tpl1:localhost', 'First');
      await pumpPage(tester, const SettingsPage());

      await tester.tap(find.text('Logout'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Logout'));
      await settleSignOut(tester);

      expectSignedOutThroughTheSharedFlow();
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('devices page, logging out this device', (tester) async {
      await signInAs('@tpl1:localhost', 'First');
      native.responses['list_devices'] = [
        {
          'deviceId': 'CURRENT',
          'displayName': 'This device',
          'lastSeenIp': null,
          'lastSeenTs': null,
          'isCurrentDevice': true,
          'hasEncryptionKeys': true,
          'isVerified': true,
          'isCrossSigned': true,
        },
      ];
      native.responses['verification_status'] = {
        'ownDeviceStatus': 'verified',
        'recoveryState': 'enabled',
        'keyBackupState': 'active',
        'devices': <Object>[],
        'flows': <Object>[],
      };
      native.responses['qr_login_support'] = {
        'canScan': false,
        'canShow': false,
      };
      await pumpPage(tester, const DevicesPage());

      await tester.tap(find.byTooltip('Device options'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Log out'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Log out'));
      await settleSignOut(tester);

      expectSignedOutThroughTheSharedFlow();
      expect(find.byType(SnackBar), findsNothing);
    });
  });

  test('logs out even when removing the pusher fails', () async {
    final failingPush = SignOutController(
      removePusher: () async => throw StateError('offline'),
      discardPushRegistration: () async {},
    );
    await failingPush.signOut();
    expect(native.commandNames, ['logout']);
  });

  test('a second sign-out joins the one in progress', () async {
    final gate = native.gates['logout'] = Completer<void>();
    final first = controller.signOut();
    await pumpEventQueue();
    final second = controller.signOut();
    await pumpEventQueue();
    gate.complete();
    await Future.wait([first, second]);

    expect(native.commandNames.where((name) => name == 'logout'), hasLength(1));
    expect(calls.where((call) => call == 'removePusher'), hasLength(1));
  });

  testWidgets('logs out when removing the pusher never finishes', (
    tester,
  ) async {
    final stuckPush = SignOutController(
      removePusher: () => Completer<void>().future,
      discardPushRegistration: () async {},
    );
    var signedOut = false;
    unawaited(stuckPush.signOut().then((_) => signedOut = true));

    await tester.pump(const Duration(seconds: 6));

    expect(native.commandNames, ['logout']);
    expect(signedOut, isTrue);
  });

  test('a logout Rust starts on its own clears the account', () async {
    await signInAs('@tpl1:localhost', 'First');

    // Emitted when the server revoked the token or the account was
    // deactivated, without any sign-out started from Dart.
    native.emit('logged_out');
    await pumpEventQueue();

    expect(AccountScope.forTesting.accountInfo.profile, isNull);
    expect(calls, ['discardPushRegistration']);
    expect(native.commandNames, isNot(contains('logout')));
  });

  test('a restored session that fails to start clears the account but keeps '
      'its push registration', () async {
    native.emit('session_restored', true);
    await signInAs('@tpl1:localhost', 'First');
    final restoredSession = AccountScope.forTesting;

    native.emit('session_restored', false);
    await pumpEventQueue();

    expect(AccountScope.forTesting.accountInfo.profile, isNull);
    expect(restoredSession.isDisposed, isTrue);
    expect(calls, isEmpty);
  });

  test('switching accounts clears the account but keeps the push '
      'registration for the next one', () async {
    native.emit('session_restored', true);
    await signInAs('@tpl1:localhost', 'First');
    final firstSession = AccountScope.forTesting;

    native.emit('account_switching', {'signedOut': false});
    await pumpEventQueue();

    expect(AccountScope.forTesting.accountInfo.profile, isNull);
    expect(firstSession.isDisposed, isTrue);
    expect(calls, isEmpty);
  });

  test('the account switched away from is left while its session still '
      'runs, unless it signed out', () async {
    controller.dispose();
    final left = <bool>[];
    controller = SignOutController(
      removePusher: () async {},
      discardPushRegistration: () async {},
      endSession: AccountScope.endForTesting,
      switchedAway: () => left.add(AccountScope.forTesting.isDisposed),
    )..start();
    native.emit('session_restored', true);
    await pumpEventQueue();

    native.emit('account_switching', {'signedOut': false});
    await pumpEventQueue();
    native.emit('session_restored', true);
    native.emit('account_switching', {'signedOut': true});
    native.emit('logged_out');
    await pumpEventQueue();

    expect(left, [false]);
  });

  testWidgets('a logout that leaves another account names the account it '
      'switches to', (tester) async {
    await signInAs('@tpl1:localhost', 'First');
    native.responses['list_accounts'] = {
      'accounts': [
        _account('a', '@tpl1:localhost', isActive: true),
        _account('b', '@tpl2:localhost'),
      ],
    };
    await pumpPage(tester, const SettingsPage());

    await tester.tap(find.text('Logout'));
    await tester.pumpAndSettle();

    expect(
      find.text(
        'Sign out of @tpl1:localhost? Its local chat history will be '
        'cleared, and Meteor switches to @tpl2:localhost.',
      ),
      findsOneWidget,
    );
  });

  test('a launch without a session to restore resets nothing', () async {
    final launch = AccountScope.forTesting;

    native.emit('session_restored', false);
    await pumpEventQueue();

    expect(launch.isDisposed, isFalse);
    expect(calls, isEmpty);
  });

  testWidgets('a logout drops the decoded images of the account', (
    tester,
  ) async {
    final image = (await tester.runAsync(createTestImage))!;
    final imageCache = PaintingBinding.instance.imageCache;
    const key = 'image of the first account';
    imageCache.putIfAbsent(
      key,
      () => OneFrameImageStreamCompleter(
        SynchronousFuture(ImageInfo(image: image)),
      ),
    );
    expect(imageCache.containsKey(key), isTrue);

    native.emit('logged_out');
    await tester.pump();

    expect(imageCache.containsKey(key), isFalse);
    expect(imageCache.currentSizeBytes, 0);
  });

  group('MessageDocumentCache', () {
    final documents = MessageDocumentCache.instance;
    const firstAccountMessage = '<p>read by <b>the first</b> account</p>';
    const secondAccountMessage = '<p>read by <b>the second</b> account</p>';

    setUp(documents.clear);
    tearDown(documents.clear);

    void read(String html) {
      documents.hasBlocks(html);
      expect(documents.holds(html), isTrue);
    }

    test('a logout from this device forgets the messages read', () async {
      read(firstAccountMessage);

      await controller.signOut();
      await pumpEventQueue();

      expect(documents.holds(firstAccountMessage), isFalse);
    });

    test('a logout Rust starts on its own forgets the messages read', () async {
      read(firstAccountMessage);

      native.emit('logged_out');
      await pumpEventQueue();

      expect(documents.holds(firstAccountMessage), isFalse);
    });

    test('switching accounts, or signing out of one of several, forgets the '
        'messages the previous one read', () async {
      for (final signedOut in [false, true]) {
        read(firstAccountMessage);

        native.emit('account_switching', {'signedOut': signedOut});
        await pumpEventQueue();

        expect(documents.holds(firstAccountMessage), isFalse);
      }
    });

    test(
      'a restored session that fails to start forgets the messages read',
      () async {
        native.emit('session_restored', true);
        read(firstAccountMessage);

        native.emit('session_restored', false);
        await pumpEventQueue();

        expect(documents.holds(firstAccountMessage), isFalse);
      },
    );

    test('the app lock signing every account out forgets the messages of '
        'each one', () async {
      final rounds = [
        [
          _account('a', '@tpl1:localhost', isActive: true),
          _account('b', '@tpl2:localhost'),
        ],
        [_account('b', '@tpl2:localhost', isActive: true)],
        <Map<String, Object?>>[],
      ];
      final shownBy = [firstAccountMessage, secondAccountMessage];
      var round = 0;
      read(shownBy[0]);

      await signOutEverywhere(
        listAccounts: () async =>
            rounds[round].map(AccountSummary.fromJson).toList(),
        signOutActive: () async {
          await controller.signOut();
          await pumpEventQueue();
          expect(documents.holds(shownBy[round]), isFalse);
          round++;
          if (round < shownBy.length) {
            read(shownBy[round]);
          }
        },
        removeAccount: (_) async => fail('no account waits for a sign-in'),
      );

      expect(round, 2);
      expect(documents.holds(firstAccountMessage), isFalse);
      expect(documents.holds(secondAccountMessage), isFalse);
    });

    test('an account in the background that signs out or is removed leaves '
        'the messages of the one in front', () async {
      native.emit('session_restored', true);
      read(firstAccountMessage);

      native.emit('accounts_changed');
      await pumpEventQueue();

      expect(documents.holds(firstAccountMessage), isTrue);
    });
  });

  group('MxcImageCache', () {
    final cache = MxcImageCache.instance;
    late MxcImageFetcher realFetcher;

    setUp(() => realFetcher = cache.fetcher);
    tearDown(() {
      cache.fetcher = realFetcher;
      MediaByteCache.instance.clear();
    });

    test('drops a download that finished after the logout', () async {
      final firstAccount = Completer<Uint8List?>();
      final secondAccount = Completer<Uint8List?>();
      final responses = [firstAccount, secondAccount];
      var fetches = 0;
      cache.fetcher = (url, extent, {required original, required refetch}) =>
          responses[fetches++].future;
      const url = 'mxc://example.org/same';
      final key = cache.buildKey(url);
      Uint8List? cached() =>
          cache.cachedBytesFor(key, extent: 64, original: false);

      final stale = cache.request(url, extent: 64, original: false);
      native.emit('logged_out');
      await pumpEventQueue();
      final fresh = cache.request(url, extent: 64, original: false);

      firstAccount.complete(Uint8List.fromList([1]));
      await stale;
      expect(cached(), isNull);
      expect(
        cache.request(url, extent: 64, original: false),
        same(fresh),
        reason: 'the stale download must not drop the new one',
      );

      secondAccount.complete(Uint8List.fromList([2]));
      await fresh;
      expect(cached(), [2]);
      expect(fetches, 2);
    });
  });

  group('AccountInfoStore', () {
    test('never shows the previous account after switching', () async {
      await signInAs('@tpl1:localhost', 'First');
      await controller.signOut();
      await pumpEventQueue();

      native.responses['cached_account_info'] = _profile(
        '@tpl2:localhost',
        'Second',
      );
      final cached = await AccountScope.forTesting.accountInfo.loadCached();

      expect(cached?.matrixId, '@tpl2:localhost');
      expect(
        AccountScope.forTesting.accountInfo.profile?.displayName,
        'Second',
      );
    });

    test('drops a fetch that finished after the logout', () async {
      native.responses['account_info'] = _profile('@tpl1:localhost', 'First');
      final gate = native.gates['account_info'] = Completer<void>();
      final staleFetch = AccountScope.forTesting.accountInfo.fetch();
      await pumpEventQueue();

      native.emit('logged_out');
      await pumpEventQueue();
      gate.complete();

      expect(await staleFetch, isNull);
      expect(AccountScope.forTesting.accountInfo.profile, isNull);
    });
  });
}
