import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/main.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/accounts.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/widgets/root_page_switcher.dart';

import 'support/fake_app_lock.dart';
import 'support/fake_native.dart';
import 'support/test_settings.dart';
import 'support/fake_notification_service.dart';

Map<String, Object?> _room(String id, String name) => {
  'id': id,
  'name': name,
  'isInvited': false,
  'isEncrypted': false,
  'isEncryptionKnown': true,
  'isPinned': false,
  'isLowPriority': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 2,
  'joinedMembersCount': 2,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': false,
  'showsMediaPreviews': true,
  'canSendMessages': true,
  'aliases': <String>[],
  'folders': <String>[],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
};

/// Nothing of an account that signed out stays on screen, not even for the
/// frames a switch of the root page or a pop would take.
void main() {
  late FakeNative native;

  setUp(() {
    native = FakeNative(
      rooms: [_room('!lab:localhost', 'Rocket lab')],
      responses: {
        ...chatRoomResponses,
        'space_list': <Object>[],
        'account_info': {'matrixId': '@me:localhost', 'displayName': 'Me'},
        'account_management': {'isExternal': false},
        'user_presences': <Object>[],
      },
      failUnanswered: true,
    );
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> launchSignedIn(WidgetTester tester) async {
    tester.view
      ..physicalSize = const Size(1400, 900)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MainApp(
        dataDir: '/unused',
        settings: createTestSettings(),
        initialFonts: const AppFonts(emoji: 'emoji', monospace: 'monospace'),
        notificationService: FakeNotificationService(),
      ),
    );
    native.emit('session_restored', true);
    await tester.pumpAndSettle();
    expect(find.byType(RoomListPage), findsOneWidget);
  }

  /// Hands [name] to the app, and shows the first frame after it.
  Future<void> deliver(
    WidgetTester tester,
    String name, [
    Object? payload,
  ]) async {
    native.emit(name, payload);
    await tester.idle();
    await tester.pump();
  }

  final leavingPicture = find.descendant(
    of: find.byType(RootPageSwitcher),
    matching: find.byType(RawImage),
  );

  void expectNewPageAtRest(WidgetTester tester) {
    expect(leavingPicture, findsNothing);
    final page = find.descendant(
      of: find.byType(RootPageSwitcher),
      matching: find.byType(FadeTransition),
    );
    expect(tester.widget<FadeTransition>(page.first).opacity.value, 1);
    final scale = find.descendant(
      of: find.byType(RootPageSwitcher),
      matching: find.byType(ScaleTransition),
    );
    expect(tester.widget<ScaleTransition>(scale.first).scale.value, 1);
  }

  testWidgets('signing out shows the login page in the next frame with no '
      'picture of the room list', (tester) async {
    await launchSignedIn(tester);

    await deliver(tester, 'logged_out');

    expect(find.byType(RoomListPage), findsNothing);
    expect(find.byType(LoginPage), findsOneWidget);
    expectNewPageAtRest(tester);
  });

  testWidgets('signing out while the room list still fades in ends that '
      'switch', (tester) async {
    await tester.pumpWidget(
      MainApp(
        dataDir: '/unused',
        settings: createTestSettings(),
        initialFonts: const AppFonts(emoji: 'emoji', monospace: 'monospace'),
        notificationService: FakeNotificationService(),
      ),
    );
    native.emit('session_restored', false);
    await tester.pumpAndSettle();
    await deliver(tester, 'login_completed', {'success': true});
    await tester.pump(const Duration(milliseconds: 150));
    expect(leavingPicture, findsOneWidget);

    await deliver(tester, 'logged_out');

    expect(find.byType(LoginPage), findsOneWidget);
    expectNewPageAtRest(tester);
  });

  testWidgets('an account that signed out is switched away from at once, '
      'one switched to by choice fades', (tester) async {
    await launchSignedIn(tester);

    await deliver(tester, 'account_switching', {'signedOut': true});
    expect(find.byType(RoomListPage), findsNothing);
    expectNewPageAtRest(tester);

    native.emit('session_restored', true);
    await tester.pumpAndSettle();
    await deliver(tester, 'account_switching', {'signedOut': false});
    expect(leavingPicture, findsOneWidget);
  });

  testWidgets('the login page does not list the account that signed out '
      'while the accounts are listed anew', (tester) async {
    native.responses['list_accounts'] = {
      'accounts': [
        {
          'id': 'me',
          'userId': '@me:localhost',
          'homeserverUrl': 'http://localhost',
          'displayName': 'Signed out',
          'isActive': true,
          'needsSignIn': false,
          'unreadCount': 0,
          'unreadMentionsCount': 0,
        },
      ],
    };
    await launchSignedIn(tester);
    await tester.runAsync(AccountsStore.instance.refresh);
    expect(AccountsStore.instance.active?.displayName, 'Signed out');
    native.gates['list_accounts'] = Completer();

    await deliver(tester, 'logged_out');

    expect(find.byType(LoginPage), findsOneWidget);
    expect(find.text('Signed out'), findsNothing);
    expect(find.text('@me:localhost'), findsNothing);
    native.gates.remove('list_accounts')!.complete();
  });

  testWidgets('pages over the room list go without a pop when the account '
      'signs out', (tester) async {
    await launchSignedIn(tester);
    tester
        .state<NavigatorState>(find.byType(Navigator).first)
        .push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Private page')),
          ),
        );
    await tester.pumpAndSettle();
    expect(find.text('Private page'), findsOneWidget);

    await deliver(tester, 'logged_out');

    expect(find.text('Private page'), findsNothing);
    expect(find.byType(LoginPage), findsOneWidget);
  });

  testWidgets('logging in from a page over the login page fades it out with '
      'the login page instead of popping it', (tester) async {
    await tester.pumpWidget(
      MainApp(
        dataDir: '/unused',
        settings: createTestSettings(),
        initialFonts: const AppFonts(emoji: 'emoji', monospace: 'monospace'),
        notificationService: FakeNotificationService(),
      ),
    );
    native.emit('session_restored', false);
    await tester.pumpAndSettle();
    tester
        .state<NavigatorState>(find.byType(Navigator).first)
        .push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Password page')),
          ),
        );
    await tester.pumpAndSettle();

    await deliver(tester, 'login_completed', {'success': true});

    expect(find.text('Password page'), findsNothing);
    expect(leavingPicture, findsOneWidget);
    await tester.pump(const Duration(milliseconds: 50));
    final picture = tester.widget<FadeTransition>(
      find
          .ancestor(of: leavingPicture, matching: find.byType(FadeTransition))
          .first,
    );
    expect(picture.opacity.value, inExclusiveRange(0, 1));
  });

  testWidgets('a root page that changed while the app was locked shows at '
      'rest once it is unlocked', (tester) async {
    final store = MemoryAppLockStore();
    await createAppLockOn(store).setPin('2580');
    var now = Duration.zero;
    final appLock = AppLockController(
      store: store,
      system: FakeAppLockSystem(),
      clock: () => now,
      pinIterations: testPinIterations,
    );
    await appLock.load();
    await tester.pumpWidget(
      MainApp(
        dataDir: '/unused',
        settings: createTestSettings(),
        initialFonts: const AppFonts(emoji: 'emoji', monospace: 'monospace'),
        notificationService: FakeNotificationService(),
        appLock: appLock,
      ),
    );
    native.emit('session_restored', false);
    await tester.runAsync(() => appLock.unlockWithPin('2580'));
    await tester.pumpAndSettle();
    expect(find.byType(LoginPage), findsOneWidget);
    appLock.handleLifecycle(AppLifecycleState.paused);
    now += AppLockController.gracePeriod;
    appLock.handleLifecycle(AppLifecycleState.resumed);
    await tester.pump();
    expect(appLock.isLocked, isTrue);

    await deliver(tester, 'login_completed', {'success': true});
    await tester.runAsync(() => appLock.unlockWithPin('2580'));
    await tester.pump();

    expect(appLock.isLocked, isFalse);
    expect(find.byType(RoomListPage), findsOneWidget);
    expectNewPageAtRest(tester);
  });
}
