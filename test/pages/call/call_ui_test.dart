import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart'
    show NotificationResponse, NotificationResponseType;
import 'package:flutter_test/flutter_test.dart';
import 'package:livekit_client/livekit_client.dart' show MediaDevice;
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/pages/call/call_button.dart';
import 'package:meteor/pages/call/call_layer.dart';
import 'package:meteor/pages/call/call_mini_bar.dart';
import 'package:meteor/pages/call/call_page.dart';
import 'package:meteor/pages/call/call_scope.dart';
import 'package:meteor/pages/call/call_widgets.dart';
import 'package:meteor/pages/call/incoming_call.dart';
import 'package:meteor/pages/call/call_status.dart';
import 'package:meteor/services/call/call_alerts.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/call/call_media_controller.dart';
import 'package:meteor/services/call/call_media_devices.dart';
import 'package:meteor/services/call/call_notifications.dart';
import 'package:meteor/services/call/call_system.dart';
import 'package:meteor/services/darwin_call_notifications.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/notification_target.dart';

import '../../support/fake_darwin_notification_plugin.dart';
import '../../support/test_settings.dart';
import 'call_fakes.dart';

const _en = Locale('en');
const _zh = Locale('zh', 'Hans');
final lightScheme = ColorScheme.fromSeed(seedColor: const Color(0xFF00696D));
final darkScheme = ColorScheme.fromSeed(
  seedColor: const Color(0xFF00696D),
  brightness: Brightness.dark,
);

/// Pumps an app with the call layer over [home]. Animations are off, as
/// people who turn them off get them, so that the ringing avatar keeps still
/// and the app settles.
Future<void> pumpCallApp(
  WidgetTester tester,
  CallHarness harness, {
  Widget? home,
  Locale locale = _en,
  Size? size,
  ValueListenable<int>? pageDepth,
  CallAlertOutlets? alertOutlets,
  AppSettingsController? settings,
  ThemeData? theme,
}) async {
  if (size != null) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }
  final navigatorKey = GlobalKey<NavigatorState>();
  final app = MaterialApp(
    navigatorKey: navigatorKey,
    locale: locale,
    theme: theme,
    localizationsDelegates: appLocalizationsDelegates,
    supportedLocales: appSupportedLocales,
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: true),
      child: CallLayer(
        center: harness.center,
        navigatorKey: navigatorKey,
        pageDepth: pageDepth,
        alertOutlets: alertOutlets,
        child: child!,
      ),
    ),
    home:
        home ??
        Scaffold(
          appBar: AppBar(
            title: const Text('Bob'),
            actions: const [CallButton(roomId: dm)],
          ),
        ),
  );
  await tester.pumpWidget(
    settings == null ? app : AppSettingsScope(controller: settings, child: app),
  );
  await tester.pumpAndSettle();
}

/// The call the harness is in, with Bob and connected media.
CallMediaState talking({
  List<CallMediaParticipant>? participants,
  bool encrypted = true,
  Uri? sfu,
}) => mediaState(
  session: CallSession(
    roomId: dm,
    slot: const CallSlot(status: CallSlotStatus.open, canOpen: false),
    mediaEncrypted: encrypted,
    participants: [
      participant(me, own: true, joinedAt: DateTime.now()),
      participant(bob, joinedAt: DateTime.now()),
    ],
    own: const OwnCall(state: OwnCallState.joined),
    canJoin: true,
    membership: const CallMembership(
      mayPublish: true,
      membersMayPublish: true,
      canOpenToMembers: false,
    ),
  ),
  phase: CallMediaPhase.connected,
  participants: participants ?? [peerMedia()],
  sfu: sfu ?? Uri.parse('wss://sfu.example.org'),
);

Future<void> pumpCallView(
  WidgetTester tester, {
  required CallStatus status,
  required CallMediaState media,
  bool microphoneDenied = false,
  List<String>? log,
  Size size = const Size(400, 800),
  Locale locale = _en,
  List<TelecomRoute>? routes,
  String? currentRoute,
  bool routeRefused = false,
}) async {
  final calls = log ?? <String>[];
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      locale: locale,
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: appSupportedLocales,
      home: CallView(
        status: status,
        media: media,
        roomName: 'Bob',
        peerName: 'Bob',
        microphoneDenied: microphoneDenied,
        onMinimize: () => calls.add('minimize'),
        onOpenChat: () => calls.add('open chat'),
        onHangUp: () => calls.add('hang up'),
        onClose: () => calls.add('close'),
        onRetry: () => calls.add('retry'),
        onAllowMicrophone: () => calls.add('allow microphone'),
        onSetMicrophone: (enabled) => calls.add('microphone $enabled'),
        onSetCamera: (enabled) => calls.add('camera $enabled'),
        onUseDevice: (device) => calls.add('use ${device.deviceId}'),
        systemAudio: routes != null,
        routes: routes ?? const [],
        currentRoute: currentRoute,
        routeRefused: routeRefused,
        onRoute: (route) => calls.add('route ${route.id}'),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  group('with the notification settings', () {
    late AppSettingsController settings;

    setUp(() async {
      settings = createTestSettings();
      await settings.setNotificationsEnabled(false);
    });

    testWidgets('a ringing call is notified of once they allow it', (
      tester,
    ) async {
      final harness = CallHarness();
      final alerts = AlertHarness();
      await harness.center.start();
      await pumpCallApp(
        tester,
        harness,
        alertOutlets: alerts.outlets,
        settings: settings,
      );
      harness.directory.ring([incoming()]);
      await tester.pumpAndSettle();
      expect(find.text('Incoming voice call'), findsOneWidget);
      expect(alerts.ringtone.playing, isTrue);
      expect(alerts.notifications.shown, isEmpty);

      await tester.runAsync(() => settings.setNotificationsEnabled(true));
      await tester.pumpAndSettle();
      expect(alerts.notifications.shown.keys, [r'$ring']);
    });
  });

  group('ringing', () {
    testWidgets('a ringing call shows over the page and is answered', (
      tester,
    ) async {
      final harness = CallHarness();
      await harness.center.start();
      await pumpCallApp(tester, harness);
      harness.directory.ring([incoming()]);
      await tester.pumpAndSettle();

      expect(find.text('Incoming voice call'), findsOneWidget);
      expect(find.text('Bob'), findsWidgets);

      await tester.tap(find.text('Answer'));
      await tester.pumpAndSettle();
      expect(harness.log, contains('join $dm audio mic=true camera=false'));
      expect(find.byType(CallPage), findsOneWidget);
      expect(find.text('Incoming voice call'), findsNothing);

      harness.media.single.tell(
        mediaState(
          session: callSession(own: OwnCallState.joined),
          phase: CallMediaPhase.connected,
        ),
      );
      await tester.pump();
      expect(find.text('Waiting for others…'), findsOneWidget);

      harness.media.single.tell(talking());
      await tester.pump();
      expect(find.textContaining(RegExp(r'^\d+:\d\d$')), findsOneWidget);
      expect(find.text('sfu.example.org'), findsOneWidget);
    });

    testWidgets('a video call comes in as a voice call and is answered '
        'without the camera, and a call in a group room names it', (
      tester,
    ) async {
      final harness = CallHarness();
      harness.directory.rooms['!group:x'] = const CallRoomInfo(
        name: 'Team',
        isDirect: false,
      );
      await harness.center.start();
      await pumpCallApp(tester, harness);
      harness.directory.ring([
        incoming(
          roomId: '!group:x',
          kind: IncomingCallKind.notification,
          intent: CallIntent.video,
        ),
      ]);
      await tester.pumpAndSettle();
      expect(find.text('Incoming voice call · Call in Team'), findsOneWidget);

      await tester.tap(find.text('Answer'));
      await tester.pumpAndSettle();
      expect(
        harness.log,
        contains('join !group:x audio mic=true camera=false'),
      );
    });

    testWidgets('declining names the call, and a failure stays on the card', (
      tester,
    ) async {
      final harness = CallHarness();
      harness.directory.declineError = const HubException(
        'offline',
        code: HubErrorCode.network,
      );
      await harness.center.start();
      await pumpCallApp(tester, harness);
      harness.directory.ring([incoming()]);
      await tester.pumpAndSettle();

      await tester.tap(find.text('Decline'));
      await tester.pumpAndSettle();
      expect(harness.log, contains('decline $dm \$ring'));
      expect(find.textContaining('No network connection'), findsOneWidget);
      expect(find.text('Incoming voice call'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);

      harness.directory.ring(const []);
      await tester.pumpAndSettle();
      expect(find.text('Incoming voice call'), findsNothing);
    });

    testWidgets('the buttons of its notification answer and decline as the '
        'app does', (tester) async {
      final harness = CallHarness();
      final alerts = AlertHarness();
      await harness.center.start();
      await pumpCallApp(tester, harness, alertOutlets: alerts.outlets);
      harness.directory.ring([
        incoming(),
        incoming(roomId: '!other:x', eventId: r'$other'),
      ]);
      await tester.pumpAndSettle();
      expect(alerts.notifications.shown.keys, [r'$ring', r'$other']);
      expect(alerts.ringtone.playing, isTrue);

      alerts.notifications.callHandlers!.onDeclined(
        notified(r'$other', roomId: '!other:x'),
      );
      await tester.pumpAndSettle();
      expect(harness.log, contains(r'decline !other:x $other'));

      alerts.notifications.callHandlers!.onAnswered(
        notified(r'$ring'),
        'token',
      );
      await tester.pumpAndSettle();
      expect(harness.log, contains('join $dm audio mic=true camera=false'));
      expect(find.byType(CallPage), findsOneWidget);
      expect(alerts.log, contains('present token'));
      expect(alerts.log, contains(r'withdraw $ring'));

      harness.directory.ring([]);
      await tester.pumpAndSettle();
      expect(alerts.notifications.shown, isEmpty);
      expect(alerts.ringtone.playing, isFalse);
      expect(alerts.log, contains('clear attention'));
    });

    testWidgets('on macOS, the panel shows while the window is not in front, '
        'in the app\'s colors and words, and answers as the app does', (
      tester,
    ) async {
      final harness = CallHarness();
      final alerts = AlertHarness();
      await harness.center.start();
      final light = ThemeData(colorScheme: lightScheme);
      await pumpCallApp(
        tester,
        harness,
        locale: _zh,
        theme: light,
        alertOutlets: alerts.outletsWithPanel,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      addTearDown(
        () => tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        ),
      );
      harness.directory.ring([incoming()]);
      await tester.pumpAndSettle();

      final shown = alerts.panel.shown!;
      expect((shown.title, shown.subtitle), ('Bob', '语音来电'));
      expect((shown.answer, shown.decline), ('接听', '拒绝'));
      expect(shown.colors, light.colorScheme);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(alerts.panel.shown, isNull);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pumpAndSettle();
      expect(alerts.panel.shown, isNotNull);

      final dark = ThemeData(colorScheme: darkScheme);
      await pumpCallApp(
        tester,
        harness,
        locale: _zh,
        theme: dark,
        alertOutlets: alerts.outletsWithPanel,
      );
      expect(alerts.panel.shown!.colors, dark.colorScheme);

      alerts.panel.callHandlers!.onAnswered(notified(r'$ring'), null);
      await tester.pumpAndSettle();
      expect(harness.log, contains('join $dm audio mic=true camera=false'));
      expect(find.byType(CallPage), findsOneWidget);
      expect(alerts.log, contains('present null'));
      expect(alerts.panel.shown, isNull);
    });

    testWidgets('on macOS, the panel\'s decline declines as the app does', (
      tester,
    ) async {
      final harness = CallHarness();
      final alerts = AlertHarness();
      await harness.center.start();
      await pumpCallApp(tester, harness, alertOutlets: alerts.outletsWithPanel);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      addTearDown(
        () => tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        ),
      );
      harness.directory.ring([incoming()]);
      await tester.pumpAndSettle();
      expect(alerts.panel.shown, isNotNull);

      alerts.panel.callHandlers!.onDeclined(notified(r'$ring'));
      await tester.pumpAndSettle();
      expect(harness.log, contains('decline $dm \$ring'));

      harness.directory.ring([]);
      await tester.pumpAndSettle();
      expect(alerts.panel.shown, isNull);
    });

    testWidgets('on macOS, the buttons of its notification answer and '
        'decline as the app does', (tester) async {
      final harness = CallHarness();
      final alerts = AlertHarness();
      final plugin = FakeDarwinNotificationPlugin();
      final notifications = DarwinCallNotifications(
        plugin: plugin,
        ready: () async {},
        registerCategory: ({required answer, required decline}) async =>
            alerts.log.add('category $answer/$decline'),
        removePushes: (_) async {},
      );
      await harness.center.start();
      await pumpCallApp(
        tester,
        harness,
        alertOutlets: CallAlertOutlets(
          notifications: notifications,
          ringtone: alerts.ringtone,
          attention: alerts.attention,
        ),
      );
      harness.directory.ring([
        incoming(),
        incoming(roomId: '!other:x', eventId: r'$other'),
      ]);
      await tester.pumpAndSettle();
      final ringId = DarwinCallNotifications.notificationIdFor(r'$ring');
      final otherId = DarwinCallNotifications.notificationIdFor(r'$other');
      expect(plugin.delivered.keys, unorderedEquals([ringId, otherId]));
      expect(alerts.log, contains('category Answer/Decline'));
      expect(alerts.log, contains('ask attention'));

      bool press(int id, String action) => notifications.handleResponse(
        NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          id: id,
          actionId: action,
          payload: plugin.delivered[id]!.payload,
        ),
      );

      expect(press(otherId, DarwinCallNotifications.declineAction), isTrue);
      await tester.pumpAndSettle();
      expect(harness.log, contains(r'decline !other:x $other'));

      expect(press(ringId, DarwinCallNotifications.answerAction), isTrue);
      await tester.pumpAndSettle();
      expect(harness.log, contains('join $dm audio mic=true camera=false'));
      expect(find.byType(CallPage), findsOneWidget);
      expect(alerts.log, contains('present null'));

      harness.directory.ring([]);
      await tester.pumpAndSettle();
      expect(plugin.delivered, isEmpty);
      expect(alerts.ringtone.playing, isFalse);
      expect(alerts.log, contains('clear attention'));
    });

    testWidgets('on macOS, answering from a notification that starts the '
        'app answers once the call rings again', (tester) async {
      final harness = CallHarness();
      final alerts = AlertHarness();
      final plugin = FakeDarwinNotificationPlugin();
      final notifications = DarwinCallNotifications(
        plugin: plugin,
        ready: () async {},
        removePushes: (_) async {},
        registerCategory: ({required answer, required decline}) async {},
      );
      // What the system hands over at launch, before any account is up.
      notifications.handleResponse(
        NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          actionId: DarwinCallNotifications.answerAction,
          payload: DarwinCallNotifications.payloadOf(notified(r'$ring')),
        ),
      );
      await harness.center.start();
      await pumpCallApp(
        tester,
        harness,
        alertOutlets: CallAlertOutlets(
          notifications: notifications,
          ringtone: alerts.ringtone,
          attention: alerts.attention,
        ),
      );
      await tester.pumpAndSettle();
      expect(harness.log, isNot(contains(startsWith('join'))));

      harness.directory.ring([incoming()]);
      await tester.pumpAndSettle();
      expect(harness.log, contains('join $dm audio mic=true camera=false'));
      expect(find.byType(CallPage), findsOneWidget);
    });

    testWidgets('answering another account\'s call from its notification '
        'switches to that account and answers there', (tester) async {
      const them = '@them:x';
      const theirRoom = '!theirs:x';
      final mine = CallHarness();
      final theirs = CallHarness(accountId: them);
      final alerts = AlertHarness();
      final opened = <NotificationTarget>[];
      final declined = <NotifiedCall>[];
      final switched = <String>[];
      final center = ValueNotifier(mine.center);
      addTearDown(center.dispose);
      await mine.center.start();
      final navigatorKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigatorKey,
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          builder: (context, child) => ValueListenableBuilder(
            valueListenable: center,
            builder: (context, center, _) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: CallLayer(
                center: center,
                navigatorKey: navigatorKey,
                alertOutlets: alerts.outlets,
                openInAccount: opened.add,
                declineInAccount: (call) async => declined.add(call),
                switchToAccount: (accountId) async => switched.add(accountId),
                child: child!,
              ),
            ),
          ),
          home: const Scaffold(),
        ),
      );
      final call = notified(r'$ring', roomId: theirRoom, accountId: them);

      alerts.notifications.callHandlers!.onDeclined(call);
      await tester.pumpAndSettle();
      expect(declined, [call]);
      expect(opened, isEmpty);

      alerts.notifications.callHandlers!.onAnswered(call, 'token');
      await tester.pumpAndSettle();
      expect(switched, [them]);
      expect(opened, isEmpty);
      expect(alerts.log, contains('present token'));
      expect(mine.log, isNot(contains(startsWith('join'))));

      // The account kept running, and its call rings in the first list it
      // tells of.
      theirs.directory.incoming = [incoming(roomId: theirRoom)];
      await theirs.center.start();
      center.value = theirs.center;
      await tester.pumpAndSettle();
      expect(
        theirs.log,
        contains('join $theirRoom audio mic=true camera=false'),
      );
      expect(find.byType(CallPage), findsOneWidget);
    });

    testWidgets('on macOS, the panel tells of a call of an account in the '
        'background, and stays up through the switch its answer asks for', (
      tester,
    ) async {
      const them = '@them:x';
      const theirRoom = '!theirs:x';
      final mine = CallHarness();
      final theirs = CallHarness(accountId: them);
      final alerts = AlertHarness();
      final accounts = FakeAccountsRinging(alerts.log);
      final declined = <NotifiedCall>[];
      final switched = <String>[];
      final center = ValueNotifier<CallCenter?>(mine.center);
      addTearDown(center.dispose);
      await mine.center.start();
      final navigatorKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigatorKey,
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          builder: (context, child) => ValueListenableBuilder(
            valueListenable: center,
            builder: (context, center, _) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: CallLayer(
                center: center,
                navigatorKey: navigatorKey,
                alertOutlets: alerts.outletsWithPanel,
                accountsRinging: () => accounts,
                declineInAccount: (call) async => declined.add(call),
                switchToAccount: (accountId) async => switched.add(accountId),
                child: child!,
              ),
            ),
          ),
          home: const Scaffold(),
        ),
      );
      final call = notified(r'$ring', roomId: theirRoom, accountId: them);

      // The window in front shows no call of that account.
      accounts.ring(them, [incoming(roomId: theirRoom)]);
      await tester.pumpAndSettle();
      expect(alerts.panel.shown!.call, call);

      alerts.panel.callHandlers!.onDeclined(call);
      await tester.pumpAndSettle();
      expect(declined, [call]);

      alerts.panel.callHandlers!.onAnswered(call, null);
      await tester.pumpAndSettle();
      expect(switched, [them]);
      expect(alerts.log, contains('present null'));
      alerts.log.clear();

      center.value = null;
      await tester.pumpAndSettle();
      // With no account in front, its buttons still reach the call's.
      alerts.panel.callHandlers!.onDeclined(call);
      await tester.pumpAndSettle();
      expect(declined, [call, call]);
      theirs.directory.incoming = [incoming(roomId: theirRoom)];
      await theirs.center.start();
      center.value = theirs.center;
      await tester.pumpAndSettle();
      expect(
        theirs.log,
        contains('join $theirRoom audio mic=true camera=false'),
      );
      expect(alerts.log.where((line) => line.contains('panel')), [
        'close panel',
      ]);

      await tester.pumpWidget(const SizedBox());
      expect(accounts.disposed, isTrue);
    });

    testWidgets('an answer from another account\'s notification is not '
        'carried past the switch it asked for', (tester) async {
      const them = '@them:x';
      final mine = CallHarness();
      final again = CallHarness();
      final theirs = CallHarness(accountId: them);
      final alerts = AlertHarness();
      final center = ValueNotifier<CallCenter?>(mine.center);
      addTearDown(center.dispose);
      await mine.center.start();
      final navigatorKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigatorKey,
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          builder: (context, child) => ValueListenableBuilder(
            valueListenable: center,
            builder: (context, center, _) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: CallLayer(
                center: center,
                navigatorKey: navigatorKey,
                alertOutlets: alerts.outlets,
                switchToAccount: (_) async {},
                child: child!,
              ),
            ),
          ),
          home: const Scaffold(),
        ),
      );

      alerts.notifications.callHandlers!.onAnswered(
        notified(r'$ring', accountId: them),
        null,
      );
      // The switch fails, and the account that was in front comes back.
      center.value = null;
      await tester.pumpAndSettle();
      await again.center.start();
      center.value = again.center;
      await tester.pumpAndSettle();
      // The same call, in a room both accounts are in.
      again.directory.ring([incoming()]);
      await tester.pumpAndSettle();
      expect(again.log, isNot(contains(startsWith('join'))));
      again.directory.ring([]);
      await tester.pumpAndSettle();
      await theirs.center.start();
      center.value = theirs.center;
      await tester.pumpAndSettle();
      theirs.directory.ring([incoming()]);
      await tester.pumpAndSettle();

      expect(theirs.log, isNot(contains(startsWith('join'))));
      expect(find.text('Incoming voice call'), findsOneWidget);
    });

    testWidgets('an answer from another account\'s notification whose switch '
        'failed is not taken by a later switch', (tester) async {
      const them = '@them:x';
      final mine = CallHarness();
      final theirs = CallHarness(accountId: them);
      final alerts = AlertHarness();
      final center = ValueNotifier<CallCenter?>(mine.center);
      addTearDown(center.dispose);
      await mine.center.start();
      final navigatorKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigatorKey,
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          builder: (context, child) => ValueListenableBuilder(
            valueListenable: center,
            builder: (context, center, _) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: CallLayer(
                center: center,
                navigatorKey: navigatorKey,
                alertOutlets: alerts.outlets,
                switchToAccount: (_) async => throw const HubException(
                  'refused',
                  code: HubErrorCode.unknown,
                ),
                child: child!,
              ),
            ),
          ),
          home: const Scaffold(),
        ),
      );

      alerts.notifications.callHandlers!.onAnswered(
        notified(r'$ring', accountId: them),
        null,
      );
      await tester.pumpAndSettle();
      // The user switches to that account later, as the call rings anew.
      theirs.directory.incoming = [incoming()];
      await theirs.center.start();
      center.value = theirs.center;
      await tester.pumpAndSettle();

      expect(theirs.log, isNot(contains(startsWith('join'))));
      expect(find.text('Incoming voice call'), findsOneWidget);
    });

    testWidgets('with calls off, a call rings nowhere until they are turned '
        'on', (tester) async {
      final harness = CallHarness();
      final alerts = AlertHarness();
      harness.center.enabled = false;
      await harness.center.start();
      await pumpCallApp(tester, harness, alertOutlets: alerts.outlets);
      harness.directory.ring([incoming()]);
      await tester.pumpAndSettle();

      expect(find.text('Incoming voice call'), findsNothing);
      expect(alerts.notifications.shown, isEmpty);
      expect(alerts.ringtone.playing, isFalse);
      expect(harness.system.log, isEmpty);
      expect(harness.ringWatches, isEmpty);

      harness.center.enabled = true;
      await tester.pumpAndSettle();
      expect(find.text('Incoming voice call'), findsOneWidget);
      expect(alerts.notifications.shown.keys, [r'$ring']);
      expect(alerts.ringtone.playing, isTrue);
      expect(harness.system.log, [r'ring !dm:x $ring Bob']);
    });

    testWidgets('turning calls off stops a call ringing, in the app and in '
        'the system', (tester) async {
      final harness = CallHarness();
      final alerts = AlertHarness();
      await harness.center.start();
      await pumpCallApp(tester, harness, alertOutlets: alerts.outlets);
      harness.directory.ring([incoming()]);
      await tester.pumpAndSettle();
      expect(find.text('Incoming voice call'), findsOneWidget);

      harness.center.enabled = false;
      await tester.pumpAndSettle();
      expect(find.text('Incoming voice call'), findsNothing);
      expect(alerts.notifications.shown, isEmpty);
      expect(alerts.ringtone.playing, isFalse);
      expect(harness.system.log.last, r'ring stopped !dm:x $ring missed');
      expect(harness.ringWatches.values.single.isCompleted, isTrue);
    });

    testWidgets('the keyboard answers and declines', (tester) async {
      final harness = CallHarness();
      await harness.center.start();
      await pumpCallApp(
        tester,
        harness,
        home: const Scaffold(body: TextField(autofocus: true)),
      );
      harness.directory.ring([incoming()]);
      await tester.pumpAndSettle();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(harness.log, contains('decline $dm \$ring'));

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(harness.log, contains('join $dm audio mic=true camera=false'));
      expect(find.byType(CallPage), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  });

  group('call button', () {
    testWidgets('starts a call, which rings until someone comes', (
      tester,
    ) async {
      final harness = CallHarness();
      await pumpCallApp(tester, harness);

      await tester.tap(find.byTooltip('Start voice call'));
      await tester.pumpAndSettle();
      expect(harness.log, [
        'ask microphone',
        'start $dm',
        'join $dm audio mic=true camera=false',
      ]);
      harness.media.single.tell(
        mediaState(
          session: callSession(own: OwnCallState.joined),
          phase: CallMediaPhase.connected,
        ),
      );
      await tester.pump();
      expect(find.text('Calling…'), findsOneWidget);
    });

    testWidgets('joins a call going on, and goes back to one it is in', (
      tester,
    ) async {
      final harness = CallHarness();
      harness.link.sessionsByRoom[dm] = callSession(others: [bob]);
      await pumpCallApp(tester, harness);
      expect(find.byTooltip('Join call'), findsOneWidget);

      harness.link.tell(callSession(own: OwnCallState.joined, others: [bob]));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Return to call'), findsOneWidget);
    });

    testWidgets('admins open the room for calls, then call', (tester) async {
      final harness = CallHarness();
      harness.link.sessionsByRoom[dm] = callSession(
        slot: CallSlotStatus.absent,
        canJoin: false,
        canOpen: true,
      );
      harness.directory.openError = const HubException(
        'no',
        code: HubErrorCode.forbidden,
      );
      await pumpCallApp(tester, harness);

      await tester.tap(find.byTooltip('Start voice call'));
      await tester.pumpAndSettle();
      expect(find.text('Calls are off in this room'), findsOneWidget);
      await tester.tap(find.text('Turn on calls'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Could not turn on calls'), findsOneWidget);
      expect(harness.log, ['open slot $dm']);

      harness.directory.openError = null;
      await tester.tap(find.text('Turn on calls'));
      await tester.pumpAndSettle();
      expect(harness.log, [
        'open slot $dm',
        'open slot $dm',
        'ask microphone',
        'start $dm',
        'join $dm audio mic=true camera=false',
      ]);
      expect(find.byType(CallPage), findsOneWidget);
    });

    testWidgets('others are told an admin has to open the room first', (
      tester,
    ) async {
      final harness = CallHarness();
      harness.link.sessionsByRoom[dm] = callSession(
        slot: CallSlotStatus.absent,
        canJoin: false,
      );
      await pumpCallApp(tester, harness);

      await tester.tap(find.byTooltip('Start voice call'));
      await tester.pumpAndSettle();
      expect(
        find.text('An admin has not turned on calls in this room yet.'),
        findsOneWidget,
      );
      expect(harness.log, isEmpty);
    });

    testWidgets('the same in Chinese', (tester) async {
      final harness = CallHarness();
      harness.link.sessionsByRoom[dm] = callSession(
        slot: CallSlotStatus.absent,
        canJoin: false,
      );
      await pumpCallApp(tester, harness, locale: _zh);
      await tester.tap(find.byTooltip('发起语音通话'));
      await tester.pumpAndSettle();
      expect(find.text('管理员尚未开启通话。'), findsOneWidget);
    });

    testWidgets('shows only while calls are on, and the call goes on when '
        'they are turned off', (tester) async {
      final harness = CallHarness();
      harness.center.enabled = false;
      await pumpCallApp(tester, harness);
      expect(find.byType(IconButton), findsNothing);

      harness.center.enabled = true;
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Start voice call'));
      await tester.pumpAndSettle();
      harness.media.single.tell(talking());
      await tester.pump();
      expect(find.byType(CallPage), findsOneWidget);

      harness.center.enabled = false;
      await tester.pumpAndSettle();
      expect(find.byType(CallPage), findsOneWidget);
      expect(harness.center.active?.roomId, dm);
      await tester.tap(find.byTooltip('Minimize call'));
      await tester.pumpAndSettle();
      expect(find.byType(CallMiniBar), findsOneWidget);
      expect(find.byTooltip('Return to call'), findsNothing);
      expect(harness.log, isNot(contains('leave $dm')));
    });

    testWidgets('a homeserver without calls has no button, while a room not '
        'open for calls tells why', (tester) async {
      final harness = CallHarness();
      harness.link.sessionsByRoom[dm] = callSession(sfu: false);
      await pumpCallApp(tester, harness);
      expect(find.byType(IconButton), findsNothing);

      harness.link.tell(
        callSession(slot: CallSlotStatus.absent, canJoin: false),
      );
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.phone_disabled_outlined), findsOneWidget);
    });

    testWidgets('nothing shows without the call layer', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: CallButton(roomId: dm)),
        ),
      );
      expect(find.byType(IconButton), findsNothing);
    });
  });

  group('call screen', () {
    testWidgets('goes to the bar and back, and hanging up closes it', (
      tester,
    ) async {
      final harness = CallHarness();
      await pumpCallApp(tester, harness);
      await tester.tap(find.byTooltip('Start voice call'));
      await tester.pumpAndSettle();
      harness.media.single.tell(talking());
      await tester.pump();

      await tester.tap(find.byTooltip('Minimize call'));
      await tester.pumpAndSettle();
      expect(find.byType(CallPage), findsNothing);
      expect(find.byType(CallMiniBar), findsOneWidget);
      final semantics = tester.ensureSemantics();
      await tester.pump();
      expect(find.bySemanticsLabel('Call with Bob'), findsOneWidget);
      semantics.dispose();

      await tester.tap(find.byType(CallMiniBar));
      await tester.pumpAndSettle();
      expect(find.byType(CallPage), findsOneWidget);
      expect(find.byType(CallMiniBar), findsNothing);

      await tester.tap(find.byTooltip('Hang up'));
      await tester.pumpAndSettle();
      expect(find.byType(CallPage), findsNothing);
      expect(find.byType(CallMiniBar), findsNothing);
      expect(harness.log, containsAllInOrder(['leave $dm', 'dispose $dm']));
    });

    testWidgets('tells when the other one hung up, until closed', (
      tester,
    ) async {
      final harness = CallHarness();
      await pumpCallApp(tester, harness);
      await tester.tap(find.byTooltip('Start voice call'));
      await tester.pumpAndSettle();
      final media = harness.media.single..tell(talking());
      await tester.pump();

      media.tell(
        mediaState(
          session: callSession(own: OwnCallState.joined),
          phase: CallMediaPhase.connected,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Bob hung up'), findsOneWidget);
      expect(find.text('Call ended'), findsOneWidget);
      expect(harness.log.last, 'leave $dm');

      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(find.byType(CallPage), findsNothing);
      expect(harness.center.active, isNull);
    });

    testWidgets('tells when the call it rang was declined or not answered', (
      tester,
    ) async {
      for (final (ring, text) in [
        (OutgoingRingState.declined, 'Bob declined'),
        (OutgoingRingState.unanswered, 'No answer'),
      ]) {
        final harness = CallHarness();
        await pumpCallApp(tester, harness);
        await tester.tap(find.byTooltip('Start voice call'));
        await tester.pumpAndSettle();
        harness.media.single.tell(
          mediaState(
            session: callSession(own: OwnCallState.joined, ring: ring),
            phase: CallMediaPhase.connected,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text(text), findsOneWidget);
        expect(find.text('Call ended'), findsOneWidget);
        expect(harness.log.last, 'leave $dm');
      }
    });

    testWidgets('shows the far side muting', (tester) async {
      await pumpCallView(
        tester,
        status: const CallStatus(CallStage.inCall),
        media: talking(participants: [peerMedia(audioMuted: true)]),
      );
      expect(find.text('Muted'), findsOneWidget);

      await pumpCallView(
        tester,
        status: const CallStatus(CallStage.inCall),
        media: talking(),
      );
      expect(find.text('Muted'), findsNothing);
    });

    testWidgets('warns of unencrypted media and an unverified device', (
      tester,
    ) async {
      await pumpCallView(
        tester,
        status: const CallStatus(CallStage.inCall),
        media: talking(
          encrypted: false,
          participants: [peerMedia(unverified: true, undecryptable: true)],
        ),
      );
      expect(find.text('Media is not encrypted'), findsOneWidget);
      expect(find.text('The other device is not verified'), findsOneWidget);
      expect(find.text("Cannot decrypt Bob's audio"), findsOneWidget);

      await pumpCallView(
        tester,
        status: const CallStatus(CallStage.inCall),
        media: talking(),
      );
      // Banners close over a step before they are gone.
      await tester.pump(Durations.short4);
      expect(find.text('Media is not encrypted'), findsNothing);
      expect(find.text('The other device is not verified'), findsNothing);
    });

    testWidgets('mutes by button and keyboard', (tester) async {
      final log = <String>[];
      await pumpCallView(
        tester,
        status: const CallStatus(CallStage.inCall),
        media: talking(),
        log: log,
      );
      await tester.tap(find.byTooltip('Mute'));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(log, ['microphone false', 'microphone false']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('chooses where the audio plays', (tester) async {
      final log = <String>[];
      await pumpCallView(
        tester,
        status: const CallStatus(CallStage.inCall),
        media: mediaState(
          session: talking().session,
          phase: CallMediaPhase.connected,
          devices: const CallMediaDevices(
            audioOutputs: [
              MediaDevice('speaker', 'Speaker', 'audiooutput', null),
              MediaDevice('headset', 'Headset', 'audiooutput', null),
            ],
            audioInputs: [MediaDevice('mic', 'Built-in', 'audioinput', null)],
            choice: CallDeviceChoice(audioInput: false, audioOutput: true),
            listed: true,
          ),
        ),
        log: log,
      );
      await tester.tap(find.byTooltip('Audio devices'));
      await tester.pumpAndSettle();
      expect(find.text('Built-in'), findsNothing, reason: 'not choosable');
      await tester.tap(find.text('Headset'));
      await tester.pumpAndSettle();
      expect(log, ['use headset']);
    });

    group('the device menu', () {
      // As flutter_webrtc lists them on a Mac mini without a microphone.
      const macDevices = [
        MediaDevice('default', 'Mac mini扬声器', 'audiooutput', null),
        MediaDevice('BuiltInSpeakerDevice', 'Mac mini扬声器', 'audiooutput', null),
        MediaDevice('', '', 'audioinput', null),
      ];
      const systemFirst = CallDeviceChoice(
        audioInput: true,
        audioOutput: true,
        systemAudioFirst: true,
      );

      CallMediaDevices listedDevices(
        List<MediaDevice> all, {
        CallDeviceChoice choice = systemFirst,
        Map<CallDeviceKind, MediaDevice> inUse = const {},
        bool listed = true,
      }) => CallMediaDevices(
        audioInputs: [
          for (final d in all)
            if (d.kind == 'audioinput') d,
        ],
        audioOutputs: [
          for (final d in all)
            if (d.kind == 'audiooutput') d,
        ],
        inUse: inUse,
        choice: choice,
        listed: listed,
      );

      Future<List<String>> pumpMenu(
        WidgetTester tester,
        CallMediaDevices devices, {
        bool microphoneDenied = false,
      }) async {
        final log = <String>[];
        await pumpCallView(
          tester,
          status: const CallStatus(CallStage.inCall),
          media: mediaState(
            session: talking().session,
            phase: CallMediaPhase.connected,
            devices: devices,
          ),
          microphoneDenied: microphoneDenied,
          log: log,
        );
        await tester.tap(find.byTooltip('Audio devices'));
        await tester.pumpAndSettle();
        return log;
      }

      Finder item(String text) => find.widgetWithText(MenuItemButton, text);
      IconData markOf(WidgetTester tester, String text) => tester
          .widget<Icon>(
            find.descendant(of: item(text), matching: find.byType(Icon)),
          )
          .icon!;
      bool enabled(WidgetTester tester, String text) =>
          tester.widget<MenuItemButton>(item(text)).onPressed != null;

      testWidgets('shows each speaker once and says there is no microphone', (
        tester,
      ) async {
        final log = await pumpMenu(
          tester,
          listedDevices(
            macDevices,
            inUse: {CallDeviceKind.audioOutput: macDevices.first},
          ),
        );
        expect(item('Mac mini扬声器'), findsOneWidget);
        expect(markOf(tester, 'System default'), Icons.radio_button_checked);
        expect(markOf(tester, 'Mac mini扬声器'), Icons.radio_button_unchecked);
        expect(item('No microphone found'), findsOneWidget);
        expect(enabled(tester, 'No microphone found'), isFalse);
        expect(find.byType(MenuItemButton), findsNWidgets(3));

        await tester.tap(item('Mac mini扬声器'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Audio devices'));
        await tester.pumpAndSettle();
        await tester.tap(item('System default'));
        await tester.pumpAndSettle();
        expect(log, ['use BuiltInSpeakerDevice', 'use default']);
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

      testWidgets('marks the device chosen, not the system\'s', (tester) async {
        await pumpMenu(
          tester,
          listedDevices(
            macDevices,
            inUse: {CallDeviceKind.audioOutput: macDevices[1]},
          ),
        );
        expect(markOf(tester, 'System default'), Icons.radio_button_unchecked);
        expect(markOf(tester, 'Mac mini扬声器'), Icons.radio_button_checked);
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

      testWidgets('shows PulseAudio\'s default sink by no second name', (
        tester,
      ) async {
        await pumpMenu(
          tester,
          listedDevices(const [
            MediaDevice(
              'default: Speaker',
              'default: Speaker',
              'audiooutput',
              null,
            ),
            MediaDevice('Speaker', 'Speaker', 'audiooutput', null),
            MediaDevice('Headphones', 'Headphones', 'audiooutput', null),
            MediaDevice('default: Mic', 'default: Mic', 'audioinput', null),
            MediaDevice('Mic', 'Mic', 'audioinput', null),
          ]),
        );
        expect(find.textContaining('default:'), findsNothing);
        expect(item('System default'), findsNWidgets(2));
        for (final name in ['Speaker', 'Headphones', 'Mic']) {
          expect(item(name), findsOneWidget, reason: name);
        }
      }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

      testWidgets('lists every device where the system\'s is not listed', (
        tester,
      ) async {
        await pumpMenu(
          tester,
          listedDevices(
            const [
              MediaDevice('{1}', 'Speakers', 'audiooutput', null),
              MediaDevice('{2}', 'Headset', 'audiooutput', null),
            ],
            choice: const CallDeviceChoice(audioInput: true, audioOutput: true),
          ),
        );
        expect(item('System default'), findsNothing);
        expect(item('Speakers'), findsOneWidget);
        expect(item('Headset'), findsOneWidget);
        expect(item('No microphone found'), findsOneWidget);
      }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

      testWidgets('says there is no speaker', (tester) async {
        await pumpMenu(tester, listedDevices(const [], choice: systemFirst));
        expect(item('No speaker found'), findsOneWidget);
        expect(enabled(tester, 'No speaker found'), isFalse);
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

      testWidgets('asks for the microphone the user did not allow', (
        tester,
      ) async {
        final log = await pumpMenu(
          tester,
          listedDevices(const [
            ...macDevices,
            MediaDevice('default', 'USB mic', 'audioinput', null),
            MediaDevice('usb', 'USB mic', 'audioinput', null),
          ]),
          microphoneDenied: true,
        );
        expect(item('USB mic'), findsNothing);
        expect(item('No microphone found'), findsNothing);
        expect(item('System default'), findsOneWidget, reason: 'speakers');
        await tester.tap(item('Allow microphone'));
        await tester.pumpAndSettle();
        expect(log, ['allow microphone']);
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

      testWidgets('lists every camera, as none is the system\'s', (
        tester,
      ) async {
        const builtIn = MediaDevice('cam1', 'Built-in', 'videoinput', null);
        const usb = MediaDevice('cam2', 'USB camera', 'videoinput', null);
        await pumpCallView(
          tester,
          status: const CallStatus(CallStage.inCall),
          media: mediaState(
            session: talking().session,
            phase: CallMediaPhase.connected,
            devices: const CallMediaDevices(
              videoInputs: [builtIn, usb],
              choice: systemFirst,
              listed: true,
            ),
          ),
        );
        await tester.tap(find.byTooltip('Devices'));
        await tester.pumpAndSettle();
        expect(item('Built-in'), findsOneWidget);
        expect(item('USB camera'), findsOneWidget);
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

      testWidgets('is not there until the devices are listed', (tester) async {
        await pumpCallView(
          tester,
          status: const CallStatus(CallStage.inCall),
          media: mediaState(
            session: talking().session,
            phase: CallMediaPhase.connected,
            devices: listedDevices(const [], listed: false),
          ),
        );
        expect(find.byTooltip('Audio devices'), findsNothing);
        expect(find.byTooltip('Devices'), findsNothing);
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
    });

    group('where the system routes the audio', () {
      const earpiece = TelecomRoute(
        id: 'e',
        name: 'x',
        kind: TelecomRouteKind.earpiece,
      );
      const speaker = TelecomRoute(
        id: 's',
        name: 'x',
        kind: TelecomRouteKind.speaker,
      );
      const headphones = TelecomRoute(
        id: 'b',
        name: 'Headphones',
        kind: TelecomRouteKind.bluetooth,
      );

      Future<List<String>> pump(
        WidgetTester tester,
        List<TelecomRoute> routes,
        String? current,
      ) async {
        final log = <String>[];
        await pumpCallView(
          tester,
          status: const CallStatus(CallStage.inCall),
          media: mediaState(
            session: talking().session,
            phase: CallMediaPhase.connected,
            devices: const CallMediaDevices(
              audioOutputs: [
                MediaDevice('webrtc', 'WebRTC speaker', 'audiooutput', null),
              ],
              choice: CallDeviceChoice(audioInput: false, audioOutput: true),
            ),
          ),
          routes: routes,
          currentRoute: current,
          log: log,
        );
        return log;
      }

      testWidgets('a tap turns between the earpiece and the speaker', (
        tester,
      ) async {
        var log = await pump(tester, const [earpiece, speaker], 'e');
        expect(find.byIcon(Icons.phone_in_talk), findsOneWidget);
        expect(find.byTooltip('Audio devices'), findsNothing);
        await tester.tap(find.byTooltip('Earpiece'));
        await tester.pumpAndSettle();
        expect(log, ['route s']);
        expect(find.byType(MenuItemButton), findsNothing);

        log = await pump(tester, const [earpiece, speaker], 's');
        expect(find.byIcon(Icons.phone_in_talk), findsNothing);
        await tester.tap(find.byTooltip('Speaker'));
        expect(log, ['route e']);
      });

      testWidgets('a route the system refuses is told of on the screen', (
        tester,
      ) async {
        final harness = CallHarness();
        await harness.center.start();
        await pumpCallApp(tester, harness);
        await tester.tap(find.byTooltip('Start voice call'));
        await tester.pumpAndSettle();
        harness.media.single.tell(talking());
        harness.system.actionController.add(
          const TelecomRoutes(
            me,
            dm,
            routes: [earpiece, speaker],
            current: 'e',
          ),
        );
        await tester.pumpAndSettle();

        harness.system.routeFailure = const CallRouteRefused();
        await tester.tap(find.byTooltip('Earpiece'));
        await tester.pumpAndSettle();
        expect(
          find.text('The call could not be played there.'),
          findsOneWidget,
        );
        expect(find.byTooltip('Earpiece'), findsOneWidget);
      });

      testWidgets('with a headset the button lists them all', (tester) async {
        final log = await pump(tester, const [
          earpiece,
          speaker,
          headphones,
        ], 'b');
        expect(find.byIcon(Icons.bluetooth_audio), findsOneWidget);
        await tester.tap(find.byTooltip('Headphones'));
        await tester.pumpAndSettle();
        expect(log, isEmpty);
        expect(find.text('WebRTC speaker'), findsNothing);
        expect(find.byType(MenuItemButton), findsNWidgets(3));
        expect(
          find.descendant(
            of: find.widgetWithText(MenuItemButton, 'Headphones'),
            matching: find.byIcon(Icons.check),
          ),
          findsOneWidget,
        );
        expect(find.byIcon(Icons.check), findsOneWidget);
        await tester.tap(find.widgetWithText(MenuItemButton, 'Speaker'));
        await tester.pumpAndSettle();
        expect(log, ['route s']);
      });

      testWidgets('with one place to play there is nothing to choose', (
        tester,
      ) async {
        await pump(tester, const [speaker], 's');
        expect(find.byTooltip('Speaker'), findsNothing);
        expect(find.byTooltip('Audio devices'), findsNothing);
      });

      testWidgets('until the system tells where it plays, the button lists', (
        tester,
      ) async {
        final log = await pump(tester, const [earpiece, speaker], null);
        await tester.tap(find.byTooltip('Audio devices'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(MenuItemButton, 'Earpiece'));
        await tester.pumpAndSettle();
        expect(log, ['route e']);
      });

      test('the next route is the other of the earpiece and the speaker', () {
        expect(nextRouteOf(const [earpiece, speaker], 'e'), speaker);
        expect(nextRouteOf(const [earpiece, speaker], 's'), earpiece);
        expect(nextRouteOf(const [earpiece, speaker], null), isNull);
        expect(nextRouteOf(const [earpiece, speaker, headphones], 'e'), null);
        expect(nextRouteOf(const [speaker, headphones], 's'), isNull);
      });
    });

    testWidgets('failures are told on the screen, with a way to retry', (
      tester,
    ) async {
      final cases = {
        const CallMediaFailed(CallMediaFailure.noAudioService):
            'No sound service is running, which calls need.',
        const CallMediaFailed(CallMediaFailure.sfuUnreachable):
            'Could not reach the call server',
        const CallMediaFailed(CallMediaFailure.replaced):
            'The call was taken over on another device',
        const CallMediaFailed(CallMediaFailure.session):
            'Could not get into the call',
        const CallMediaFailed(CallMediaFailure.media):
            "Could not start the call's audio",
        const CallJoinFailure(HubErrorCode.forbidden):
            'Could not join the call: ',
      };
      for (final MapEntry(key: failure, value: text) in cases.entries) {
        final log = <String>[];
        await pumpCallView(
          tester,
          status: CallStatus(CallStage.failed, failure: failure),
          media: mediaState(),
          log: log,
        );
        expect(find.textContaining(text), findsOneWidget, reason: text);
        await tester.tap(find.text('Try again'));
        expect(log, ['retry']);
      }
    });

    testWidgets('a call that keeps reconnecting says why, with a way to try '
        'now', (tester) async {
      final log = <String>[];
      await pumpCallView(
        tester,
        status: const CallStatus(
          CallStage.reconnecting,
          failure: CallMediaFailed(CallMediaFailure.sfuUnreachable),
        ),
        media: mediaState(
          session: talking().session,
          phase: CallMediaPhase.reconnecting,
          failure: CallMediaFailure.sfuUnreachable,
        ),
        log: log,
      );
      expect(find.text('Reconnecting…'), findsOneWidget);
      expect(find.text('Could not reach the call server'), findsOneWidget);
      expect(find.byTooltip('Hang up'), findsOneWidget);
      await tester.tap(find.text('Try again'));
      expect(log, ['retry']);
    });

    testWidgets('asks for the microphone again', (tester) async {
      final log = <String>[];
      await pumpCallView(
        tester,
        status: const CallStatus(CallStage.inCall),
        media: talking(),
        microphoneDenied: true,
        log: log,
      );
      expect(
        find.text('Meteor may not use the microphone, so nobody hears you.'),
        findsOneWidget,
      );
      expect(find.byTooltip('Unmute'), findsOneWidget);
      await tester.tap(find.text('Allow microphone'));
      expect(log, ['allow microphone']);
    });

    testWidgets('a microphone that failed is tried again', (tester) async {
      final log = <String>[];
      await pumpCallView(
        tester,
        status: const CallStatus(CallStage.inCall),
        media: mediaState(
          session: talking().session,
          phase: CallMediaPhase.connected,
          microphoneFailed: true,
        ),
        log: log,
      );
      expect(find.text('The microphone could not be used.'), findsOneWidget);
      await tester.tap(find.text('Try again'));
      expect(log, ['microphone true']);
    });

    testWidgets('every state fits a phone and a desktop, in both languages', (
      tester,
    ) async {
      final everything = talking(
        encrypted: false,
        participants: [
          peerMedia(audioMuted: true, unverified: true, undecryptable: true),
        ],
        sfu: Uri.parse('wss://a-very-long-sfu-host-name.example.org:7880'),
      );
      for (final size in const [Size(360, 640), Size(1280, 720)]) {
        for (final locale in const [_en, _zh]) {
          for (final status in [
            const CallStatus(CallStage.ringing),
            const CallStatus(CallStage.inCall),
            const CallStatus(
              CallStage.failed,
              failure: CallMediaFailed(CallMediaFailure.noAudioService),
            ),
            const CallStatus(CallStage.ended, end: CallEnd.othersLeft),
            const CallStatus(CallStage.ended, end: CallEnd.declined),
            const CallStatus(CallStage.ended, end: CallEnd.unanswered),
          ]) {
            await pumpCallView(
              tester,
              status: status,
              media: everything,
              microphoneDenied: true,
              size: size,
              locale: locale,
            );
            expect(tester.takeException(), isNull, reason: '$size $locale');
          }
        }
      }
    });
  });

  group('layout', () {
    testWidgets('on a phone, a ringing call takes the whole page', (
      tester,
    ) async {
      final harness = CallHarness();
      await harness.center.start();
      await pumpCallApp(tester, harness, size: const Size(400, 800));
      harness.directory.ring([incoming()]);
      await tester.pumpAndSettle();

      expect(find.text('Incoming call'), findsOneWidget);
      expect(
        tester.getSize(find.byType(IncomingCallView)),
        const Size(400, 800),
      );
      expect(
        find.descendant(
          of: find.byType(IncomingCallView),
          matching: find.byType(ModalBarrier),
        ),
        findsNothing,
      );
      final decline = tester.getCenter(find.text('Decline'));
      final answer = tester.getCenter(find.text('Answer'));
      expect(decline.dx, lessThan(200));
      expect(answer.dx, greaterThan(200));
      expect(decline.dy, answer.dy);

      await tester.tap(find.text('Answer'));
      await tester.pumpAndSettle();
      expect(harness.log, contains('join $dm audio mic=true camera=false'));
      expect(find.byType(IncomingCallView), findsNothing);
      expect(find.byType(CallPage), findsOneWidget);
    });

    testWidgets('on a desktop, a ringing call is a dialog that tells its '
        'shortcuts', (tester) async {
      final harness = CallHarness();
      await harness.center.start();
      await pumpCallApp(tester, harness, size: const Size(1280, 800));
      harness.directory.ring([incoming()]);
      await tester.pumpAndSettle();

      expect(find.text('Incoming call'), findsNothing);
      expect(find.text('Incoming voice call'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(IncomingCallView),
          matching: find.byType(ModalBarrier),
        ),
        findsOneWidget,
      );
      expect(
        find.text('Ctrl+Shift+A to answer · Ctrl+Shift+D to decline'),
        findsOneWidget,
      );
      final colorScheme = Theme.of(
        tester.element(find.byType(IncomingCallView)),
      ).colorScheme;
      final declineStyle = tester
          .widget<ButtonStyleButton>(
            find.ancestor(
              of: find.text('Decline'),
              matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
            ),
          )
          .style;
      expect(
        declineStyle?.backgroundColor?.resolve({}),
        colorScheme.errorContainer,
      );
      expect(
        tester.getCenter(find.text('Decline')).dy,
        tester.getCenter(find.text('Answer')).dy,
      );
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('next to a list, the call screen takes only the detail pane, '
        'and the list holds the bar once it is minimized', (tester) async {
      final harness = CallHarness();
      final paneKey = GlobalKey<NavigatorState>();
      await pumpCallApp(
        tester,
        harness,
        size: const Size(1280, 800),
        pageDepth: ValueNotifier(1),
        home: _ListDetailHost(paneKey: paneKey),
      );
      await tester.tap(find.byTooltip('Start voice call'));
      await tester.pumpAndSettle();
      harness.media.single.tell(talking());
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const ValueKey('detail pane')),
          matching: find.byType(CallPage),
        ),
        findsOneWidget,
      );
      expect(find.text('Rooms'), findsOneWidget);
      expect(tester.getTopLeft(find.byType(CallView)).dx, 320);

      await tester.tap(find.byTooltip('Minimize call'));
      await tester.pumpAndSettle();
      expect(find.byType(CallPage), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('list pane')),
          matching: find.byType(CallMiniBar),
        ),
        findsOneWidget,
      );
      expect(find.byType(CallMiniBar), findsOneWidget, reason: 'not the layer');
      expect(
        find.textContaining(RegExp(r'^In call · \d+:\d\d$')),
        findsOneWidget,
      );

      await tester.tap(find.byTooltip('Mute'));
      await tester.pump();
      expect(harness.log, contains('microphone false'));

      await tester.tap(
        find.descendant(
          of: find.byType(CallMiniBar),
          matching: find.text('Bob'),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('detail pane')),
          matching: find.byType(CallPage),
        ),
        findsOneWidget,
      );

      await tester.tap(find.byTooltip('Minimize call'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Hang up'));
      await tester.pumpAndSettle();
      expect(find.byType(CallMiniBar), findsNothing);
      expect(harness.log, contains('leave $dm'));
    });

    testWidgets('over other pages, the layer floats the bar at the bottom, '
        'out of the way of the keyboard', (tester) async {
      final harness = CallHarness();
      await pumpCallApp(
        tester,
        harness,
        size: const Size(400, 800),
        pageDepth: ValueNotifier(2),
      );
      await tester.tap(find.byTooltip('Start voice call'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Minimize call'));
      await tester.pumpAndSettle();

      expect(find.byType(CallMiniBar), findsOneWidget);
      expect(tester.getBottomLeft(find.byType(CallMiniBar)).dy, 792);
      expect(
        tester.getBottomLeft(find.byType(Scaffold).first).dy,
        lessThanOrEqualTo(tester.getTopLeft(find.byType(CallMiniBar)).dy),
      );

      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      addTearDown(tester.view.resetViewInsets);
      await tester.pump();
      expect(find.byType(CallMiniBar), findsNothing);
    });

    testWidgets('the person pulses until the call reaches them, then rings '
        'in primary while they speak; the SFU shows only then', (tester) async {
      await pumpCallView(
        tester,
        status: const CallStatus(CallStage.ringing),
        media: talking(),
      );
      var avatar = tester.widget<CallAvatar>(find.byType(CallAvatar));
      expect(avatar.pulsing, isTrue);
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.hasRunningAnimations, isTrue);
      expect(find.text('sfu.example.org'), findsNothing);
      expect(find.text('Calling…'), findsOneWidget);

      await pumpCallView(
        tester,
        status: const CallStatus(CallStage.inCall),
        media: talking(participants: [peerMedia(speaking: true)]),
      );
      avatar = tester.widget<CallAvatar>(find.byType(CallAvatar));
      expect(avatar.pulsing, isFalse);
      expect(avatar.speaking, isTrue);
      await tester.pumpAndSettle();
      final ring =
          tester
                  .widget<AnimatedContainer>(
                    find.descendant(
                      of: find.byType(CallAvatar),
                      matching: find.byType(AnimatedContainer),
                    ),
                  )
                  .decoration!
              as BoxDecoration;
      final colorScheme = Theme.of(tester.element(find.byType(CallView)))
          .colorScheme;
      expect((ring.border! as Border).top.color, colorScheme.primary);

      await tester.tap(find.text('sfu.example.org'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          "This server relays the call's audio and can see your IP address.",
        ),
        findsOneWidget,
      );
    });

    testWidgets('the controls share one shape, and only hanging up is red', (
      tester,
    ) async {
      await pumpCallView(
        tester,
        status: const CallStatus(CallStage.inCall),
        media: mediaState(
          session: talking().session,
          phase: CallMediaPhase.connected,
          devices: const CallMediaDevices(
            audioOutputs: [
              MediaDevice('speaker', 'Speaker', 'audiooutput', null),
            ],
            audioInputs: [],
            choice: CallDeviceChoice(audioInput: false, audioOutput: true),
            listed: true,
          ),
        ),
      );
      final colorScheme = Theme.of(tester.element(find.byType(CallView)))
          .colorScheme;
      final actions = tester
          .widgetList<RoundCallAction>(find.byType(RoundCallAction))
          .toList();
      expect(actions.map((a) => a.label), [
        'Mute',
        'Turn on camera',
        'Audio devices',
        'Hang up',
      ]);
      expect(actions.map((a) => a.background), [
        colorScheme.secondaryContainer,
        colorScheme.secondaryContainer,
        colorScheme.secondaryContainer,
        colorScheme.error,
      ]);
      final sizes = [
        for (final finder
            in find
                .descendant(
                  of: find.byType(CallConsole),
                  matching: find.byType(IconButton),
                )
                .evaluate())
          tester.getSize(find.byWidget(finder.widget)),
      ];
      expect(sizes.toSet(), {const Size(64, 64)});
    });

    testWidgets('a route the system refused is told of in the call only', (
      tester,
    ) async {
      const routes = [
        TelecomRoute(id: 'e', kind: TelecomRouteKind.earpiece, name: ''),
        TelecomRoute(id: 's', kind: TelecomRouteKind.speaker, name: ''),
      ];
      await pumpCallView(
        tester,
        status: const CallStatus(CallStage.inCall),
        media: talking(),
        routes: routes,
        currentRoute: 'e',
        routeRefused: true,
      );
      expect(find.text('The call could not be played there.'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);

      await pumpCallView(
        tester,
        status: const CallStatus(CallStage.inCall),
        media: talking(),
        routes: routes,
        currentRoute: 'e',
      );
      await tester.pump(Durations.short4);
      expect(find.text('The call could not be played there.'), findsNothing);

      await pumpCallView(
        tester,
        status: const CallStatus(CallStage.ended, end: CallEnd.othersLeft),
        media: talking(),
        routes: routes,
        currentRoute: 'e',
        routeRefused: true,
      );
      expect(find.text('The call could not be played there.'), findsNothing);
    });

    testWidgets('unencrypted media is a banner that explains itself', (
      tester,
    ) async {
      await pumpCallView(
        tester,
        status: const CallStatus(CallStage.inCall),
        media: talking(encrypted: false),
      );
      final colorScheme = Theme.of(tester.element(find.byType(CallView)))
          .colorScheme;
      final banner = tester.widget<Material>(
        find
            .ancestor(
              of: find.text('Media is not encrypted'),
              matching: find.byType(Material),
            )
            .first,
      );
      expect(banner.color, colorScheme.errorContainer);
      expect(
        tester.getTopLeft(find.text('Media is not encrypted')).dy,
        lessThan(tester.getTopLeft(find.byType(CallAvatar)).dy),
      );

      await tester.tap(find.text('Learn more'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          "This room is not encrypted, so the call's audio passes the server "
          'unencrypted.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('the chat button of the app bar goes to the room', (
      tester,
    ) async {
      final log = <String>[];
      await pumpCallView(
        tester,
        status: const CallStatus(CallStage.inCall),
        media: talking(),
        log: log,
      );
      expect(
        find.descendant(of: find.byType(AppBar), matching: find.text('Bob')),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('Open chat'));
      await tester.tap(find.byTooltip('Minimize call'));
      expect(log, ['open chat', 'minimize']);
    });
  });
}

/// A list with a detail pane next to it, which takes the call screen like
/// the room list does in wide windows.
class _ListDetailHost extends StatefulWidget {
  const _ListDetailHost({required this.paneKey});

  final GlobalKey<NavigatorState> paneKey;

  @override
  State<_ListDetailHost> createState() => _ListDetailHostState();
}

class _ListDetailHostState extends State<_ListDetailHost> {
  CallScreenPlacement? _placement;

  NavigatorState? _paneNavigator() => widget.paneKey.currentState;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _placement = CallScope.maybeOf(context)?.placement?..attach(_paneNavigator);
  }

  @override
  void dispose() {
    _placement?.detach(_paneNavigator);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Row(
        children: [
          SizedBox(
            key: const ValueKey('list pane'),
            width: 320,
            child: const Column(
              children: [
                Expanded(child: Center(child: Text('Rooms'))),
                CallMiniBarSlot(),
              ],
            ),
          ),
          Expanded(
            child: KeyedSubtree(
              key: const ValueKey('detail pane'),
              child: Navigator(
                key: widget.paneKey,
                onGenerateRoute: (_) => MaterialPageRoute<void>(
                  builder: (_) => Scaffold(
                    appBar: AppBar(
                      title: const Text('Bob'),
                      actions: const [CallButton(roomId: dm)],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
