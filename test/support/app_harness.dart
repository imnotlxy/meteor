/// The app shell widget tests pump their widgets in: view size, settings
/// scope, localizations and theme are set here, so that a change to what
/// the app puts around its pages is made once for every test.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/timeline/chat_timeline.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/account_scope.dart';
import 'package:meteor/services/incoming_shares.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/services/notification_target.dart';

import 'fake_timeline.dart';
import 'test_settings.dart';

/// Lays the test's view out at [size] logical pixels until the test ends.
void useViewSize(
  WidgetTester tester,
  Size size, {
  double devicePixelRatio = 1,
}) {
  tester.view.physicalSize = size * devicePixelRatio;
  tester.view.devicePixelRatio = devicePixelRatio;
  addTearDown(tester.view.reset);
}

/// The app around [home]: a `MaterialApp` with the app's localizations,
/// inside the scope of [settings] when given.
///
/// Without [locale] the app follows the test platform's, which is English.
/// [disableAnimations] says what the platform asks about motion, and
/// [builder] goes inside of that. [localizationsDelegates] and
/// [supportedLocales] are the app's own unless a test is about others.
Widget testApp({
  required Widget home,
  AppSettingsController? settings,
  Locale? locale,
  ThemeData? theme,
  bool? disableAnimations,
  TransitionBuilder? builder,
  GlobalKey<NavigatorState>? navigatorKey,
  List<NavigatorObserver> navigatorObservers = const [],
  Iterable<LocalizationsDelegate<Object?>> localizationsDelegates =
      appLocalizationsDelegates,
  Iterable<Locale> supportedLocales = appSupportedLocales,
}) {
  final app = MaterialApp(
    navigatorKey: navigatorKey,
    navigatorObservers: navigatorObservers,
    locale: locale,
    theme: theme,
    localizationsDelegates: localizationsDelegates,
    supportedLocales: supportedLocales,
    builder: disableAnimations == null
        ? builder
        : (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(disableAnimations: disableAnimations),
            child: builder == null
                ? child!
                : Builder(builder: (context) => builder(context, child)),
          ),
    home: home,
  );
  return settings == null
      ? app
      : AppSettingsScope(controller: settings, child: app);
}

/// Pumps [home] inside [testApp], in a view of [viewSize] when given.
Future<void> pumpApp(
  WidgetTester tester,
  Widget home, {
  Size? viewSize,
  AppSettingsController? settings,
  Locale? locale,
  ThemeData? theme,
  bool? disableAnimations,
  TransitionBuilder? builder,
  GlobalKey<NavigatorState>? navigatorKey,
  List<NavigatorObserver> navigatorObservers = const [],
  Iterable<LocalizationsDelegate<Object?>> localizationsDelegates =
      appLocalizationsDelegates,
  Iterable<Locale> supportedLocales = appSupportedLocales,
}) {
  if (viewSize != null) useViewSize(tester, viewSize);
  return tester.pumpWidget(
    testApp(
      home: home,
      settings: settings,
      locale: locale,
      theme: theme,
      disableAnimations: disableAnimations,
      builder: builder,
      navigatorKey: navigatorKey,
      navigatorObservers: navigatorObservers,
      localizationsDelegates: localizationsDelegates,
      supportedLocales: supportedLocales,
    ),
  );
}

/// Gives [child] the notification coordinator pages look up, one nothing
/// taps into unless a test passes its own [coordinator].
Widget withNotifications(
  AppSettingsController settings,
  Widget child, {
  NotificationCoordinator? coordinator,
}) => NotificationCoordinatorScope(
  coordinator:
      coordinator ??
      NotificationCoordinator(
        settings: settings,
        taps: NotificationTapRouter(),
      ),
  child: child,
);

/// A [ChatTimelineFactory] whose rooms are all empty.
ChatTimelineSource emptyTimelines(
  String roomId, {
  String? threadRootEventId,
  String? focusedEventId,
}) => FakeTimeline();

/// Pumps the room list page the way the app shows it, inside [pumpApp] and
/// [withNotifications]. Its rooms are those of the `FakeNative` installed
/// before. Without [settings] it gets [testSettings]; without
/// [timelineFactory] its rooms open Rust's timelines, as in the app.
Future<void> pumpRoomList(
  WidgetTester tester, {
  Size? viewSize,
  AppSettingsController? settings,
  NotificationCoordinator? coordinator,
  ValueNotifier<NotificationTarget?>? pendingNotificationTarget,
  ChatTimelineFactory? timelineFactory,
  IncomingShares? shares,
  Locale? locale,
  ThemeData? theme,
  bool? disableAnimations,
  TransitionBuilder? builder,
}) {
  settings ??= testSettings();
  return pumpApp(
    tester,
    withNotifications(
      settings,
      coordinator: coordinator,
      RoomListPage(
        pendingNotificationTarget: pendingNotificationTarget,
        timelineFactory: timelineFactory,
        shares: shares,
      ),
    ),
    viewSize: viewSize,
    settings: settings,
    locale: locale,
    theme: theme,
    disableAnimations: disableAnimations,
    builder: builder,
  );
}

/// Pumps a chat room page inside [pumpApp], showing [timeline], or
/// [messages] in a new [FakeTimeline] for each timeline the page opens.
/// Without [settings] it gets [testSettings]. A test that needs more of the page's parameters builds
/// the page itself and pumps it with [pumpApp].
Future<void> pumpChatRoom(
  WidgetTester tester, {
  String roomId = '!room:example.org',
  String roomName = 'Room',
  String? threadRootEventId,
  List<ChatMessage> messages = const [],
  ChatTimelineSource? timeline,
  Key? pageKey,
  Size? viewSize,
  AppSettingsController? settings,
  Locale? locale,
  ThemeData? theme,
  bool? disableAnimations,
  TransitionBuilder? builder,
}) {
  return pumpApp(
    tester,
    ChatRoomPage(
      key: pageKey,
      roomId: roomId,
      roomName: roomName,
      threadRootEventId: threadRootEventId,
      timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
          timeline ?? FakeTimeline(messages: messages),
    ),
    viewSize: viewSize,
    settings: settings ?? testSettings(),
    locale: locale,
    theme: theme,
    disableAnimations: disableAnimations,
    builder: builder,
  );
}

/// Runs the tests of the file or group it is called in as the app shows
/// what is there outside of any session: no widget is lent the scope tests
/// otherwise get, so one that asks for an account without need throws, as
/// it would on a device nobody is signed in on.
void outsideOfAnySession() {
  setUp(() => AccountScope.lendsToTests = false);
  tearDown(() => AccountScope.lendsToTests = true);
}
