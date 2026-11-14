import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/room_list/room_folder_editor_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_tap_router.dart';

import '../../support/fake_native.dart';
import '../../support/test_settings.dart';

const _room = <String, Object?>{
  'id': '!general:localhost',
  'name': 'General',
  'isInvited': false,
  'isEncrypted': false,
  'isEncryptionKnown': true,
  'isPinned': false,
  'isLowPriority': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 2,
  'joinedMembersCount': 2,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': false,
  'showsMediaPreviews': true,
  'canSendMessages': true,
  'aliases': <String>[],
  'folders': <String>['Work'],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
};

void main() {
  late FakeNative native;

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester) async {
    native = FakeNative(rooms: [_room], responses: {'space_list': <Object>[]});
    MeteorNative.instanceForTesting = native;
    tester.view.physicalSize = const Size(500, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: NotificationCoordinatorScope(
            coordinator: NotificationCoordinator(
              settings: settings,
              taps: NotificationTapRouter(),
            ),
            child: const RoomListPage(),
          ),
        ),
      ),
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
