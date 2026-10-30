import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/spaces/space_room_list_view.dart';
import 'package:meteor/services/native/meteor_native.dart';

const _space = SpaceRoom(
  roomId: '!space:localhost',
  name: 'Club',
  isSpace: true,
  membership: SpaceRoomMembership.joined,
);

/// Shows an empty space the user may add rooms to, and creates rooms that
/// could not be added to it.
class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    final json = switch (name) {
      'open_space_room_list' => jsonEncode({
        'spaceId': _space.roomId,
        'rooms': <Object?>[],
        'isLoading': false,
        'endReached': true,
        'canManageChildren': true,
      }),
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

  testWidgets('a room created from a space opens even when it could not be '
      'added to the space', (tester) async {
    MeteorNative.instanceForTesting = _FakeNative();
    final settings = AppSettingsController(dataDir: Directory.systemTemp.path);
    addTearDown(settings.dispose);
    final openedRoomIds = <String>[];
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SpaceRoomListView(
              space: _space,
              onBack: () {},
              onOpenSpace: (_) {},
              onOpenRoom: (room) => openedRoomIds.add(room.roomId),
              onLeftSpace: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Add Rooms').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create a new room'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'Photos');
    await tester.ensureVisible(find.text('Create Room'));
    await tester.tap(find.text('Create Room'));
    await tester.pumpAndSettle();

    expect(openedRoomIds, ['!new:localhost']);
  });
}
