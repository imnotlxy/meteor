import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/room_list/room_folder_editor_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/app_harness.dart';
import '../../support/builders.dart';

final _room = roomJson(
  id: '!general:localhost',
  name: 'General',
  members: 2,
  folders: <String>['Work'],
);

void main() {
  late FakeNative native;

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester) async {
    native = FakeNative(rooms: [_room], responses: {'space_list': <Object>[]});
    MeteorNative.instanceForTesting = native;
    await pumpRoomList(
      tester,
      viewSize: const Size(500, 800),
      locale: const Locale('en'),
    );
    await tester.pumpAndSettle();
  }

  Future<void> chooseEdit(WidgetTester tester) async {
    final chip = find.widgetWithText(FilterChip, 'Work');
    await tester.ensureVisible(chip);
    await tester.pumpAndSettle();
    await tester.tap(chip, buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit folder'));
    await tester.pumpAndSettle();
  }

  testWidgets('editing a folder again while it is looked up opens one editor', (
    tester,
  ) async {
    await pumpPage(tester);
    final lookup = native.gates['interrupted_room_folder_save'] =
        Completer<void>();

    await chooseEdit(tester);
    await chooseEdit(tester);
    expect(find.byType(RoomFolderEditorPage), findsNothing);

    lookup.complete();
    await tester.pumpAndSettle();
    // A second editor would cover the first, which then goes offstage.
    expect(
      find.byType(RoomFolderEditorPage, skipOffstage: false),
      findsOneWidget,
    );
  });
}
