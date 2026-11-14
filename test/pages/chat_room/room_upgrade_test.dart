import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!old:localhost';
const _successorId = '!new:localhost';

class _RecordingLinkHandler implements MatrixLinkHandler {
  final roomLinks = <MatrixRoomLink>[];

  @override
  void openRoomLink(MatrixRoomLink link) => roomLinks.add(link);

  @override
  void openUserLink(MatrixUserLink link) {}
}

Map<String, Object?> _summary({
  Map<String, Object?>? successor,
  Map<String, Object?>? predecessor,
}) => {
  'id': _roomId,
  'name': 'Old room',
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
  'successor': ?successor,
  'predecessor': ?predecessor,
};

void main() {
  late FakeNative native;
  late _RecordingLinkHandler links;

  setUp(() {
    native = FakeNative(
      responses: {...chatRoomResponses, 'join_successor_room': _successorId},
    );
    MeteorNative.instanceForTesting = native;
    links = _RecordingLinkHandler();
    MatrixLinkRouter.instance.attach(links);
  });
  tearDown(() {
    MatrixLinkRouter.instance.detach(links);
    MeteorNative.instanceForTesting = null;
  });

  Future<void> pumpPage(
    WidgetTester tester, {
    RoomSuccessor? successor,
    RoomPredecessor? predecessor,
  }) async {
    tester.view.physicalSize = const Size(600, 900);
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
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Old room',
            successor: successor,
            predecessor: predecessor,
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                FakeTimeline(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  final banner = find.byKey(const ValueKey('room-replaced-banner'));
  final composer = find.byType(TextField);

  testWidgets('a replaced room shows the banner in place of the composer', (
    tester,
  ) async {
    await pumpPage(
      tester,
      successor: const RoomSuccessor(roomId: _successorId),
    );

    expect(banner, findsOneWidget);
    expect(find.text('This room has been replaced'), findsOneWidget);
    expect(composer.hitTestable(), findsNothing);
  });

  testWidgets('a tombstone synced while the room is open closes the composer', (
    tester,
  ) async {
    await pumpPage(tester);
    expect(banner, findsNothing);
    expect(composer.hitTestable(), findsOneWidget);

    native.emitRoom(_summary(successor: {'roomId': _successorId}));
    await tester.pumpAndSettle();

    expect(banner, findsOneWidget);
    expect(composer.hitTestable(), findsNothing);
  });

  testWidgets('going to the new room joins it, then opens it', (tester) async {
    await pumpPage(
      tester,
      successor: const RoomSuccessor(roomId: _successorId),
    );

    await tester.tap(find.text('Go to new room'));
    await tester.pumpAndSettle();

    expect(native.argsOf('join_successor_room'), [
      {'roomId': _roomId},
    ]);
    expect(links.roomLinks, [const MatrixRoomLink(_successorId)]);
  });

  testWidgets('a failed join is explained in the banner and can be retried', (
    tester,
  ) async {
    native.responses['join_successor_room'] = NativeCommandResult(
      ok: false,
      error: 'Failed to join the new room: forbidden',
      errorCode: 'forbidden',
      json: null,
      bytes: null,
    );
    await pumpPage(
      tester,
      successor: const RoomSuccessor(roomId: _successorId),
    );

    await tester.tap(find.text('Go to new room'));
    await tester.pumpAndSettle();

    expect(links.roomLinks, isEmpty);
    expect(find.byType(SnackBar), findsNothing);
    expect(
      find.descendant(of: banner, matching: find.byIcon(Icons.error_outline)),
      findsOneWidget,
    );

    native.responses['join_successor_room'] = _successorId;
    await tester.tap(find.text('Go to new room'));
    await tester.pumpAndSettle();
    expect(links.roomLinks, [const MatrixRoomLink(_successorId)]);
  });

  testWidgets('the start of an upgraded room links to the room it replaced', (
    tester,
  ) async {
    await pumpPage(
      tester,
      predecessor: const RoomPredecessor(
        roomId: '!older:localhost',
        via: ['localhost'],
      ),
    );

    expect(find.text('Beginning of room'), findsNothing);
    await tester.tap(find.text('View older messages'));
    await tester.pumpAndSettle();

    expect(links.roomLinks, [
      const MatrixRoomLink('!older:localhost', via: ['localhost']),
    ]);
  });

  testWidgets('a room without a predecessor just shows its beginning', (
    tester,
  ) async {
    await pumpPage(tester);

    expect(find.text('Beginning of room'), findsOneWidget);
    expect(find.text('View older messages'), findsNothing);
  });
}
