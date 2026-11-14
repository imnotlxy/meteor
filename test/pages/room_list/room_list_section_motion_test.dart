import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/room_list/room_search_bar.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/widgets/motion_presence.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor/widgets/veil_transition.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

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
  'activeMembersCount': 3,
  'joinedMembersCount': 3,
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

const _compact = 500.0;
const _expanded = 1200.0;
const _searchDebounce = Duration(milliseconds: 250);

/// Checks how the room list moves between its sections, and how the ways to
/// start a chat and to search the messages come and go with them.
void main() {
  setUp(() {
    MeteorNative.instanceForTesting = FakeNative(
      rooms: [
        _room('!general:localhost', 'General'),
        _room('!design:localhost', 'Design'),
      ],
      responses: {
        ...chatRoomResponses,
        'space_list': <Object>[],
        'account_info': {'matrixId': '@me:localhost', 'displayName': 'Me'},
        'account_management': {'isExternal': false},
        'user_presences': <Object>[],
        'list_accounts': {'accounts': <Object>[]},
      },
    );
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(
    WidgetTester tester, {
    required double width,
    bool reducedMotion = false,
  }) async {
    tester.view.physicalSize = Size(width, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    if (reducedMotion) {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
    }
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          builder: (context, child) => AppShortcuts(child: child!),
          home: NotificationCoordinatorScope(
            coordinator: NotificationCoordinator(
              settings: settings,
              taps: NotificationTapRouter(),
            ),
            child: RoomListPage(
              pendingNotificationTarget: ValueNotifier<NotificationTarget?>(
                null,
              ),
              timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                  FakeTimeline(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tapSection(WidgetTester tester, String name) async {
    final destinations = find.byType(NavigationBar).evaluate().isEmpty
        ? find.byType(NavigationRail)
        : find.byType(NavigationBar);
    await tester.tap(
      find.descendant(of: destinations, matching: find.text(name)),
    );
    await tester.pump();
  }

  final searchField = find.descendant(
    of: find.byType(RoomSearchBar, skipOffstage: false),
    matching: find.byType(TextField, skipOffstage: false),
  );

  /// The veil over the sections, the one the chats are under.
  VeilTransition sectionsVeil(WidgetTester tester) => tester.widget(
    find
        .ancestor(
          of: find.byType(RoomSearchBar, skipOffstage: false),
          matching: find.byType(VeilTransition, skipOffstage: false),
        )
        .first,
  );

  double sectionShown(WidgetTester tester) => sectionsVeil(tester).shown.value;

  bool hitsChats(WidgetTester tester, Offset position) {
    final searchBox = tester.renderObject(searchField);
    final underSearch = <RenderObject>{};
    void collect(RenderObject object) {
      underSearch.add(object);
      object.visitChildren(collect);
    }

    collect(searchBox);
    return tester
        .hitTestOnBinding(position)
        .path
        .any((entry) => underSearch.contains(entry.target));
  }

  for (final (layout, width, ground) in [
    ('single pane', _compact, (ColorScheme scheme) => scheme.surface),
    ('two panes', _expanded, (ColorScheme scheme) => scheme.surfaceContainer),
  ]) {
    group(layout, () {
      testWidgets('the section switched to fades in from the ground over '
          'short4, while the one left takes no input', (tester) async {
        await pumpPage(tester, width: width);
        final colorScheme = Theme.of(tester.element(find.byType(RoomListPage)))
            .colorScheme;
        expect(sectionsVeil(tester).color, ground(colorScheme));
        expect(sectionShown(tester), 1);
        final searchAt = tester.getCenter(searchField);
        expect(hitsChats(tester, searchAt), isTrue);
        await tester.enterText(searchField, 'gen');
        await tester.pumpAndSettle();

        await tapSection(tester, 'Spaces');
        expect(sectionShown(tester), 0);
        await tester.pump(Durations.short4 ~/ 2);
        // Decelerating: well over halfway at half the time.
        expect(sectionShown(tester), inExclusiveRange(0.5, 1));
        expect(find.byType(RoomSearchBar), findsNothing);
        expect(hitsChats(tester, searchAt), isFalse);
        await tester.pump(Durations.short4 ~/ 2);
        expect(sectionShown(tester), 1);

        await tapSection(tester, 'Chats');
        expect(sectionShown(tester), 0);
        expect(hitsChats(tester, searchAt), isTrue);
        await tester.pumpAndSettle();
        expect(sectionShown(tester), 1);
        expect(tester.widget<TextField>(searchField).controller!.text, 'gen');
      });

      testWidgets('under reduced motion the section is simply there', (
        tester,
      ) async {
        await pumpPage(tester, width: width, reducedMotion: true);

        await tapSection(tester, 'Spaces');
        expect(sectionShown(tester), 1);
        await tapSection(tester, 'Chats');
        expect(sectionShown(tester), 1);
      });
    });
  }

  group('the floating new chat button', () {
    final fab = find.widgetWithText(FloatingActionButton, 'New Chat');
    final presence = find.ancestor(
      of: fab,
      matching: find.byType(MotionPresence),
    );
    double scale(WidgetTester tester) => tester
        .widget<ScaleTransition>(
          find.descendant(of: presence, matching: find.byType(ScaleTransition)),
        )
        .scale
        .value;
    double opacity(WidgetTester tester) => tester
        .widget<FadeTransition>(
          find.descendant(of: presence, matching: find.byType(FadeTransition)),
        )
        .opacity
        .value;

    testWidgets('shrinks away with the chats and takes no tap meanwhile, and '
        'grows back with them', (tester) async {
      await pumpPage(tester, width: _compact);
      expect(scale(tester), 1);
      final fabAt = tester.getCenter(fab);

      await tapSection(tester, 'Spaces');
      await tester.pump(Durations.short2 ~/ 2);
      expect(scale(tester), inExclusiveRange(0, 1));
      expect(opacity(tester), inExclusiveRange(0, 1));
      await tester.tapAt(fabAt);
      await tester.pump(Durations.short2 ~/ 2);
      await tester.pump(const Duration(milliseconds: 1));
      expect(fab, findsNothing);
      await tester.pumpAndSettle();
      // Whatever the spaces have there may take the tap, but not this.
      expect(find.text('Start a private conversation'), findsNothing);
      if (find.byType(BottomSheet).evaluate().isNotEmpty) {
        Navigator.of(tester.element(find.byType(BottomSheet))).pop();
        await tester.pumpAndSettle();
      }

      await tapSection(tester, 'Chats');
      expect(scale(tester), 0);
      await tester.pump(Durations.short3 ~/ 2);
      expect(scale(tester), inExclusiveRange(0.5, 1));
      expect(opacity(tester), inExclusiveRange(0.5, 1));
      await tester.pump(Durations.short3 ~/ 2);
      expect(scale(tester), 1);
      expect(opacity(tester), 1);
    });

    testWidgets('comes and goes at once under reduced motion', (tester) async {
      await pumpPage(tester, width: _compact, reducedMotion: true);

      await tapSection(tester, 'Spaces');
      expect(fab, findsNothing);
      await tapSection(tester, 'Chats');
      expect(scale(tester), 1);
      expect(opacity(tester), 1);
    });
  });

  group('the way to search the messages', () {
    final reveal = find.ancestor(
      of: find.textContaining('Search messages'),
      matching: find.byType(MotionReveal),
    );
    final entry = find.descendant(of: reveal, matching: find.byType(ListTile));
    double height(WidgetTester tester) => tester.getSize(reveal).height;

    testWidgets('grows in with the first letter and stays with the next', (
      tester,
    ) async {
      await pumpPage(tester, width: _compact);
      final listTop = tester.getTopLeft(find.text('Design')).dy;

      await tester.enterText(searchField, 'g');
      await tester.pump(_searchDebounce);
      expect(height(tester), 0);
      final full = tester.getSize(entry).height;
      await tester.pump(Durations.short4 ~/ 2);
      expect(height(tester), inExclusiveRange(full / 2, full));
      await tester.pump(Durations.short4 ~/ 2);
      expect(height(tester), full);

      await tester.enterText(searchField, 'ge');
      await tester.pump(_searchDebounce);
      expect(height(tester), full);
      expect(tester.binding.transientCallbackCount, 0);
      expect(find.textContaining('“ge”'), findsOneWidget);

      await tester.enterText(searchField, '');
      await tester.pump(_searchDebounce);
      await tester.pumpAndSettle();
      expect(entry, findsNothing);
      expect(tester.getTopLeft(find.text('Design')).dy, listTop);
    });

    testWidgets('is simply there under reduced motion', (tester) async {
      await pumpPage(tester, width: _compact, reducedMotion: true);

      await tester.enterText(searchField, 'g');
      await tester.pump(_searchDebounce);
      expect(height(tester), tester.getSize(entry).height);
      expect(height(tester), greaterThan(0));
    });
  });
}
