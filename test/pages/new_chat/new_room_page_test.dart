import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/new_chat/new_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

/// Creates the room, but fails to add it to its space.
class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  int createCalls = 0;

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    if (name == 'create_room') createCalls++;
    final json = switch (name) {
      'create_room' => jsonEncode({
        'roomId': '!new:localhost',
        'addedToSpace': false,
      }),
      _ => null,
    };
    return NativeCommandResult(ok: true, error: null, json: json, bytes: null);
  }
}

void main() {
  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('a room created in a space opens even when it could not be '
      'added to the space', (tester) async {
    final native = _FakeNative();
    MeteorNative.instanceForTesting = native;
    final settings = AppSettingsController(dataDir: Directory.systemTemp.path);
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
}
