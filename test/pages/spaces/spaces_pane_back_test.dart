import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/spaces/spaces_pane.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/test_settings.dart';

const _spaceJson = {
  'roomId': '!space:localhost',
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

void main() {
  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('back closes the open add menu of a space and stays in it', (
    tester,
  ) async {
    MeteorNative.instanceForTesting = FakeNative(
      responses: {
        'space_list': [_spaceJson],
        'open_space_room_list': {
          'spaceId': '!space:localhost',
          'rooms': <Object>[],
          'isLoading': false,
          'endReached': true,
          'canManageChildren': true,
        },
      },
    );
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SpacesPane(
              spaceInvites: const [],
              isActive: true,
              isTwoPane: true,
              addsFromHeader: true,
              onOpenRoom: (_) {},
              onOpenSettings: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(tester.element(find.byType(SpacesPane)));

    await tester.tap(find.text('Club'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(l10n.spaceAddRoomsTooltip));
    await tester.pumpAndSettle();
    expect(find.byType(MenuItemButton), findsWidgets);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(find.byType(MenuItemButton), findsNothing);
    expect(find.byTooltip(l10n.spaceAddRoomsTooltip), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(find.byTooltip(l10n.spaceAddRoomsTooltip), findsNothing);
    expect(find.text(l10n.roomListSpaces), findsOneWidget);
  });
}
