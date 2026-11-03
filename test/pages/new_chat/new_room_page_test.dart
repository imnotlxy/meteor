import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/new_chat/new_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/test_settings.dart';

class _FakeNative extends FakeNative {
  _FakeNative()
    : super(
        responses: {
          'create_room': {'roomId': '!new:localhost', 'addedToSpace': false},
        },
      );

  int get createCalls => argsOf('create_room').length;
  Map<String, Object?>? get createArgs => argsOf('create_room').lastOrNull;

  set createErrorCode(String code) =>
      responses['create_room'] = NativeCommandResult(
        ok: false,
        error: 'M_FORBIDDEN',
        json: null,
        bytes: null,
        errorCode: code,
      );
}

void main() {
  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('a room created in a space opens even when it could not be '
      'added to the space', (tester) async {
    final native = _FakeNative();
    MeteorNative.instanceForTesting = native;
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          navigatorKey: navigator,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(),
        ),
      ),
    );
    final created = navigator.currentState!.push<String>(
      MaterialPageRoute(
        builder: (context) => const NewRoomPage(
          parentSpace: SpaceRoom(roomId: '!space:localhost', name: 'Club'),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, 'Photos');
    await tester.ensureVisible(find.text('Create Room'));
    await tester.tap(find.text('Create Room'));
    await tester.pumpAndSettle();

    expect(await created, '!new:localhost');
    expect(native.createCalls, 1);
    expect(
      find.text('The room was created, but it could not be added to Club'),
      findsOneWidget,
    );
  });

  testWidgets('a room can let people ask to join and be listed', (
    tester,
  ) async {
    final native = _FakeNative();
    MeteorNative.instanceForTesting = native;
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const NewRoomPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final publish = find.widgetWithText(
      SwitchListTile,
      'Publish in room directory',
    );
    expect(tester.widget<SwitchListTile>(publish).onChanged, isNull);

    await tester.enterText(find.byType(TextField).first, 'Book club');
    await tester.ensureVisible(find.text('Ask to join'));
    await tester.tap(find.text('Ask to join'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(publish);
    await tester.tap(publish);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Create Room'));
    await tester.tap(find.text('Create Room'));
    await tester.pumpAndSettle();

    expect(native.createArgs, containsPair('joinRule', 'knock'));
    expect(native.createArgs, containsPair('publishInDirectory', true));
  });

  testWidgets('a missing name is marked on its field rather than in a '
      'snackbar', (tester) async {
    final native = _FakeNative()..createErrorCode = 'forbidden';
    MeteorNative.instanceForTesting = native;
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const NewRoomPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    InputDecoration nameDecoration() =>
        tester.widget<TextField>(find.byType(TextField).first).decoration!;

    await tester.ensureVisible(find.text('Create Room'));
    await tester.tap(find.text('Create Room'));
    await tester.pumpAndSettle();

    expect(native.createCalls, 0);
    expect(find.byType(SnackBar), findsNothing);
    expect(nameDecoration().errorText, 'Room name is required');
    expect(
      tester
          .widget<TextField>(find.byType(TextField).first)
          .focusNode!
          .hasFocus,
      isTrue,
    );

    await tester.enterText(find.byType(TextField).first, 'Photos');
    await tester.pump();
    expect(nameDecoration().errorText, isNull);

    await tester.ensureVisible(find.text('Create Room'));
    await tester.tap(find.text('Create Room'));
    await tester.pumpAndSettle();

    expect(native.createCalls, 1);
    expect(find.byType(SnackBar), findsNothing);
    expect(find.textContaining('Could not create room'), findsOneWidget);
  });
}
