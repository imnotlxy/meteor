import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/new_chat/discover_page.dart';
import 'package:meteor/pages/new_chat/new_direct_chat_page.dart';
import 'package:meteor/pages/new_chat/new_room_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/spaces/new_space_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/widgets/add_menu_button.dart';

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
const _medium = 700.0;
const _expanded = 1200.0;

const _newChatWays = ['Direct Chat', 'New Room', 'Discover'];

const _club = {
  'roomId': '!club:localhost',
  'name': 'Club',
  'isSpace': true,
  'joinedMembersCount': 2,
  'childrenCount': 0,
  'membership': 'joined',
  'joinRule': 'public',
  'joinAction': 'join',
  'suggested': false,
  'via': ['localhost'],
};

const _railWidths = [('medium', _medium), ('expanded', _expanded)];

/// Checks where chats and spaces are added from: a button on the list beside
/// a navigation rail, whose menu opens below it and answers to the keyboard,
/// and the floating button of a compact window.
void main() {
  void installNative({List<Object> spaces = const []}) {
    MeteorNative.instanceForTesting = FakeNative(
      rooms: [_room('!general:localhost', 'General')],
      responses: {
        ...chatRoomResponses,
        'space_list': spaces,
        'open_space_room_list': {
          'spaceId': _club['roomId'],
          'rooms': <Object>[],
          'isLoading': false,
          'endReached': true,
          'canManageChildren': true,
        },
        'discover_rooms': <Object>[],
        'account_info': {'matrixId': '@me:localhost', 'displayName': 'Me'},
        'account_management': {'isExternal': false},
        'user_presences': <Object>[],
        'list_accounts': {
          'accounts': [
            {
              'id': 'me',
              'userId': '@me:localhost',
              'homeserverUrl': 'http://localhost:8008/',
              'displayName': 'Me',
              'isActive': true,
              'needsSignIn': false,
              'unreadCount': 0,
              'unreadMentionsCount': 0,
            },
          ],
        },
      },
    );
  }

  setUp(installNative);
  tearDown(() => MeteorNative.instanceForTesting = null);

  final linux = TargetPlatformVariant.only(TargetPlatform.linux);
  final notificationTarget = ValueNotifier<NotificationTarget?>(null);

  Future<void> pumpPage(WidgetTester tester, {required double width}) async {
    tester.view.physicalSize = Size(width, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    notificationTarget.value = null;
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
              pendingNotificationTarget: notificationTarget,
              timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                  FakeTimeline(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> setWidth(WidgetTester tester, double width) async {
    tester.view.physicalSize = Size(width, 800);
    await tester.pumpAndSettle();
  }

  Future<void> selectSection(WidgetTester tester, String name) async {
    await tester.tap(
      find.descendant(
        of: find.byType(NavigationRail),
        matching: find.text(name),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyEvent(key);
    await tester.pumpAndSettle();
  }

  Future<void> pressNewChatShortcut(WidgetTester tester) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
  }

  final newChatButton = find.byTooltip('New Chat (Ctrl+N)');
  final addSpaceButton = find.byTooltip('Add Space');
  final searchBar = find.byType(SearchBar);
  final menuItems = find.byType(MenuItemButton);
  final newChatIconButton = find.descendant(
    of: find.byType(AddMenuButton),
    matching: find.byType(IconButton),
  );

  List<String> menuTitles(WidgetTester tester) => [
    for (final item in menuItems.evaluate())
      tester
          .widget<Text>(
            find
                .descendant(
                  of: find.byWidget(item.widget),
                  matching: find.byType(Text),
                )
                .first,
          )
          .data!,
  ];

  for (final (name, width) in _railWidths) {
    group('$name window', () {
      testWidgets('the new chat button sits beside the room search', (
        tester,
      ) async {
        await pumpPage(tester, width: width);

        expect(newChatButton, findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(NavigationRail),
            matching: newChatButton,
          ),
          findsNothing,
        );
        final buttonRect = tester.getRect(
          find.descendant(
            of: find.byType(AddMenuButton),
            matching: find.byType(Material),
          ),
        );
        final searchRect = tester.getRect(searchBar);
        expect(buttonRect.top, searchRect.top);
        expect(buttonRect.height, searchRect.height);
        expect(buttonRect.width, buttonRect.height);
        expect(buttonRect.left, searchRect.right + 8);
      }, variant: linux);

      testWidgets('its menu opens right below it and not as a dialog', (
        tester,
      ) async {
        await pumpPage(tester, width: width);

        await tester.tap(newChatButton);
        await tester.pumpAndSettle();

        expect(find.byType(Dialog), findsNothing);
        expect(find.byType(BottomSheet), findsNothing);
        expect(menuTitles(tester), _newChatWays);
        expect(find.text('Start a private conversation'), findsOneWidget);
        expect(find.byIcon(Icons.person_add_outlined), findsOneWidget);
        final buttonRect = tester.getRect(find.byType(AddMenuButton));
        final menuRect = tester
            .getRect(menuItems.first)
            .expandToInclude(tester.getRect(menuItems.last));
        expect(menuRect.top, greaterThanOrEqualTo(buttonRect.bottom));
        expect(menuRect.top - buttonRect.bottom, lessThan(16));
        expect(menuRect.right, buttonRect.right);
        expect(menuRect.left, greaterThanOrEqualTo(0));

        await tester.tap(newChatButton);
        await tester.pumpAndSettle();
        expect(menuItems, findsNothing);
      }, variant: linux);

      for (final (entry, page) in [
        ('Direct Chat', NewDirectChatPage),
        ('New Room', NewRoomPage),
        ('Discover', DiscoverPage),
      ]) {
        testWidgets('"$entry" opens its page', (tester) async {
          await pumpPage(tester, width: width);

          await tester.tap(newChatButton);
          await tester.pumpAndSettle();
          await tester.tap(find.text(entry));
          await tester.pumpAndSettle();

          expect(find.byType(page), findsOneWidget);
          expect(menuItems, findsNothing);
        }, variant: linux);
      }

      testWidgets('the shortcut opens the menu ready for the arrow keys', (
        tester,
      ) async {
        await pumpPage(tester, width: width);

        await pressNewChatShortcut(tester);
        expect(menuTitles(tester), _newChatWays);

        await press(tester, LogicalKeyboardKey.arrowDown);
        await press(tester, LogicalKeyboardKey.enter);
        expect(find.byType(NewRoomPage), findsOneWidget);
      }, variant: linux);

      testWidgets('the shortcut comes back from the spaces to the chats', (
        tester,
      ) async {
        await pumpPage(tester, width: width);
        await selectSection(tester, 'Spaces');
        expect(newChatButton.hitTestable(), findsNothing);

        await pressNewChatShortcut(tester);
        expect(newChatButton.hitTestable(), findsOneWidget);
        expect(menuItems, findsNWidgets(3));

        await press(tester, LogicalKeyboardKey.enter);
        expect(find.byType(NewDirectChatPage), findsOneWidget);
      }, variant: linux);

      testWidgets('Tab goes from the search to the button, Enter opens it, '
          'arrows choose', (tester) async {
        await pumpPage(tester, width: width);
        final buttonFocus = tester
            .widget<IconButton>(newChatIconButton.first)
            .focusNode!;

        await tester.tap(searchBar);
        await tester.pump();
        await press(tester, LogicalKeyboardKey.tab);
        expect(buttonFocus.hasPrimaryFocus, isTrue);

        await press(tester, LogicalKeyboardKey.enter);
        expect(menuItems, findsNWidgets(3));
        expect(buttonFocus.hasPrimaryFocus, isTrue);

        await press(tester, LogicalKeyboardKey.arrowDown);
        await press(tester, LogicalKeyboardKey.arrowDown);
        await press(tester, LogicalKeyboardKey.arrowDown);
        await press(tester, LogicalKeyboardKey.enter);
        expect(find.byType(DiscoverPage), findsOneWidget);
      }, variant: linux);

      testWidgets('Escape closes the menu and leaves focus on the button', (
        tester,
      ) async {
        await pumpPage(tester, width: width);

        await pressNewChatShortcut(tester);
        await press(tester, LogicalKeyboardKey.escape);

        expect(menuItems, findsNothing);
        expect(
          tester
              .widget<IconButton>(newChatIconButton.first)
              .focusNode!
              .hasPrimaryFocus,
          isTrue,
        );
      }, variant: linux);

      testWidgets('assistive technology finds a named button', (tester) async {
        final semantics = tester.ensureSemantics();
        await pumpPage(tester, width: width);
        expect(
          tester.getSemantics(newChatIconButton.first),
          isSemantics(
            tooltip: 'New Chat (Ctrl+N)',
            isButton: true,
            isEnabled: true,
            isFocusable: true,
            hasTapAction: true,
          ),
        );

        await tester.tap(newChatButton);
        await tester.pumpAndSettle();
        expect(
          tester.getSemantics(find.text('Direct Chat')),
          isSemantics(
            label: 'Direct Chat\nStart a private conversation',
            isEnabled: true,
            isFocusable: true,
            hasTapAction: true,
          ),
        );
        semantics.dispose();
      }, variant: linux);

      testWidgets('spaces are added from their header and not from a '
          'floating button', (tester) async {
        await pumpPage(tester, width: width);
        await selectSection(tester, 'Spaces');

        expect(find.byType(FloatingActionButton), findsNothing);
        expect(addSpaceButton, findsOneWidget);
        final buttonRect = tester.getRect(find.byType(AddMenuButton).last);
        final settingsRect = tester.getRect(
          find.byTooltip('Settings').hitTestable(),
        );
        expect(buttonRect.center.dy, settingsRect.center.dy);
        expect(buttonRect.left, greaterThanOrEqualTo(settingsRect.right));

        await tester.tap(addSpaceButton);
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsNothing);
        expect(menuTitles(tester), ['Create a space', 'Join a space']);
        expect(
          tester.getRect(menuItems.first).top,
          greaterThanOrEqualTo(buttonRect.bottom),
        );
        expect(tester.getRect(menuItems.first).right, buttonRect.right);

        await tester.tap(find.text('Create a space'));
        await tester.pumpAndSettle();
        expect(find.byType(NewSpacePage), findsOneWidget);
      }, variant: linux);

      testWidgets('joining a space starts from the same menu', (tester) async {
        await pumpPage(tester, width: width);
        await selectSection(tester, 'Spaces');

        await tester.tap(addSpaceButton);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Join a space'));
        await tester.pumpAndSettle();

        expect(
          tester.widget<DiscoverPage>(find.byType(DiscoverPage)).spacesOnly,
          isTrue,
        );
      }, variant: linux);

      testWidgets('rooms are added to an open space from its header and not '
          'from a floating button', (tester) async {
        installNative(spaces: [_club]);
        await pumpPage(tester, width: width);
        await selectSection(tester, 'Spaces');
        await tester.tap(find.text('Club'));
        await tester.pumpAndSettle();

        expect(find.byType(FloatingActionButton), findsNothing);
        final button = find.byTooltip('Add Rooms');
        final buttonRect = tester.getRect(
          find.ancestor(of: button, matching: find.byType(AddMenuButton)),
        );
        final infoRect = tester.getRect(find.byTooltip('Space info'));
        expect(buttonRect.center.dy, infoRect.center.dy);
        expect(buttonRect.left, greaterThanOrEqualTo(infoRect.right));

        await tester.tap(button);
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsNothing);
        expect(menuTitles(tester), ['Add existing rooms', 'Create a new room']);
        expect(
          tester.getRect(menuItems.first).top,
          greaterThanOrEqualTo(buttonRect.bottom),
        );
        expect(tester.getRect(menuItems.first).right, buttonRect.right);

        await tester.tap(find.text('Create a new room'));
        await tester.pumpAndSettle();
        expect(
          tester.widget<NewRoomPage>(find.byType(NewRoomPage)).parentSpace,
          isNotNull,
        );
      }, variant: linux);

      testWidgets('an open space without rooms offers the same menu', (
        tester,
      ) async {
        installNative(spaces: [_club]);
        await pumpPage(tester, width: width);
        await selectSection(tester, 'Spaces');
        await tester.tap(find.text('Club'));
        await tester.pumpAndSettle();

        await tester.tap(find.widgetWithText(FilledButton, 'Add Rooms'));
        await tester.pumpAndSettle();

        expect(find.byType(BottomSheet), findsNothing);
        expect(menuTitles(tester), ['Add existing rooms', 'Create a new room']);
      }, variant: linux);

      testWidgets('the empty spaces list offers the same menu', (tester) async {
        await pumpPage(tester, width: width);
        await selectSection(tester, 'Spaces');

        await tester.tap(find.widgetWithText(FilledButton, 'Add Space'));
        await tester.pumpAndSettle();

        expect(find.byType(BottomSheet), findsNothing);
        expect(menuTitles(tester), ['Create a space', 'Join a space']);
      }, variant: linux);
    });
  }

  group('compact window', () {
    testWidgets('chats are started from the floating button and its sheet', (
      tester,
    ) async {
      await pumpPage(tester, width: _compact);

      expect(find.byType(AddMenuButton), findsNothing);
      expect(tester.getSize(searchBar).width, _compact - 32);
      final fab = find.widgetWithText(FloatingActionButton, 'New Chat');
      expect(tester.widget<FloatingActionButton>(fab).isExtended, isTrue);

      await tester.tap(fab);
      await tester.pumpAndSettle();
      expect(menuItems, findsNothing);
      final sheet = find.byType(BottomSheet);
      expect([
        for (final tile
            in find
                .descendant(of: sheet, matching: find.byType(ListTile))
                .evaluate())
          ((tile.widget as ListTile).title! as Text).data,
      ], _newChatWays);

      await tester.tap(find.text('New Room'));
      await tester.pumpAndSettle();
      expect(find.byType(NewRoomPage), findsOneWidget);
    }, variant: linux);

    testWidgets('the shortcut opens the sheet', (tester) async {
      await pumpPage(tester, width: _compact);

      await pressNewChatShortcut(tester);

      expect(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text('Direct Chat'),
        ),
        findsOneWidget,
      );
    }, variant: linux);

    testWidgets('spaces are added from the floating button and its sheet', (
      tester,
    ) async {
      await pumpPage(tester, width: _compact);
      await tester.tap(
        find.descendant(
          of: find.byType(NavigationBar),
          matching: find.text('Spaces'),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(AddMenuButton), findsNothing);
      final fab = find.widgetWithText(FloatingActionButton, 'Add Space');
      expect(tester.widget<FloatingActionButton>(fab).isExtended, isTrue);

      await tester.tap(fab);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text('Join a space'),
        ),
        findsOneWidget,
      );
    }, variant: linux);
  });

  testWidgets('a compact window adds rooms to an open space from the floating '
      'button and its sheet', (tester) async {
    installNative(spaces: [_club]);
    await pumpPage(tester, width: _compact);
    await tester.tap(
      find.descendant(
        of: find.byType(NavigationBar),
        matching: find.text('Spaces'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Club'));
    await tester.pumpAndSettle();

    expect(find.byType(AddMenuButton), findsNothing);
    final fab = find.widgetWithText(FloatingActionButton, 'Add Rooms');
    expect(tester.widget<FloatingActionButton>(fab).isExtended, isTrue);

    await tester.tap(fab);
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.text('Add existing rooms'),
      ),
      findsOneWidget,
    );
  }, variant: linux);

  testWidgets('the button and the floating one trade places as the window '
      'changes width', (tester) async {
    await pumpPage(tester, width: _compact);
    expect(find.byType(FloatingActionButton), findsOneWidget);
    expect(newChatButton, findsNothing);

    await setWidth(tester, _medium);
    expect(find.byType(FloatingActionButton), findsNothing);
    expect(newChatButton, findsOneWidget);

    await setWidth(tester, _expanded);
    expect(find.byType(FloatingActionButton), findsNothing);
    expect(newChatButton, findsOneWidget);

    await setWidth(tester, _compact);
    expect(find.byType(FloatingActionButton), findsOneWidget);
    expect(newChatButton, findsNothing);
  }, variant: linux);

  testWidgets('a touch platform names the button without a shortcut', (
    tester,
  ) async {
    await pumpPage(tester, width: _expanded);

    expect(find.byTooltip('New Chat'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
