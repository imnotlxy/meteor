import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/spaces/space_room_list_view.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/test_settings.dart';

const _space = SpaceRoom(
  roomId: '!space:localhost',
  name: 'Club',
  isSpace: true,
  membership: SpaceRoomMembership.joined,
);

/// Shows an empty space the user may add rooms to, and creates rooms that
/// could not be added to it.
class _FakeNative extends MeteorNative {
  _FakeNative({this.roomCount = 0}) : super.forTesting();

  final int roomCount;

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
        'rooms': [
          for (var i = 0; i < roomCount; i++)
            {
              'roomId': '!room$i:localhost',
              'name': 'Room $i',
              'isSpace': false,
              'joinedMembersCount': 2,
              'childrenCount': 0,
              'membership': 'joined',
              'joinRule': 'public',
              'joinAction': 'join',
              'suggested': false,
              'via': ['localhost'],
            },
        ],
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

Future<void> _pumpView(
  WidgetTester tester, {
  ValueChanged<SpaceRoom>? onOpenRoom,
}) async {
  final settings = createTestSettings();
  addTearDown(settings.dispose);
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
            onOpenRoom: onOpenRoom ?? (_) {},
            onLeftSpace: () {},
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('the header names the space only once its card scrolled away', (
    tester,
  ) async {
    MeteorNative.instanceForTesting = _FakeNative(roomCount: 30);
    await _pumpView(tester);
    double headerTitleOpacity() => tester
        .widget<AnimatedOpacity>(
          find.ancestor(
            of: find.text('Club').first,
            matching: find.byType(AnimatedOpacity),
          ),
        )
        .opacity;

    expect(find.text('Club'), findsNWidgets(2));
    expect(headerTitleOpacity(), 0);

    await tester.drag(find.byType(ListView), const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(headerTitleOpacity(), 1);

    await tester.drag(find.byType(ListView), const Offset(0, 600));
    await tester.pumpAndSettle();
    expect(headerTitleOpacity(), 0);
  });

  testWidgets('a room created from a space opens even when it could not be '
      'added to the space', (tester) async {
    MeteorNative.instanceForTesting = _FakeNative();
    final openedRoomIds = <String>[];
    await _pumpView(
      tester,
      onOpenRoom: (room) => openedRoomIds.add(room.roomId),
    );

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
