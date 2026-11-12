import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/motion_reveal.dart';

import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!room:localhost';

/// Answers `own_membership` with the membership the hub holds, which every
/// emitted change updates first, as the hub does.
class _EventsNative extends MeteorNative {
  _EventsNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();
  final Map<String, String> memberships = {};

  /// Holds back the answer to `own_membership` while set.
  Completer<void>? answerHeldBack;

  @override
  Stream<NativeEvent> get events => _events.stream;

  void emitMembership(String roomId, String membership) {
    memberships[roomId] = membership;
    _events.add(
      NativeEvent(
        name: 'own_membership_changed',
        payload: {'roomId': roomId, 'membership': membership},
      ),
    );
  }

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    if (name != 'own_membership') {
      return const NativeCommandResult(
        ok: false,
        error: 'not faked',
        json: null,
        bytes: null,
      );
    }
    final roomId = args['roomId'] as String;
    final membership = memberships[roomId] ?? 'joined';
    await answerHeldBack?.future;
    return NativeCommandResult(
      ok: true,
      error: null,
      json: jsonEncode({'roomId': roomId, 'membership': membership}),
      bytes: null,
    );
  }
}

/// The open room page once the user's own membership changes elsewhere.
void main() {
  late _EventsNative native;

  setUp(() {
    native = _EventsNative();
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(
    WidgetTester tester, {
    Key? key,
    String? threadRootEventId,
    LeaveRoomCallback? onLeaveRoom,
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
            key: key,
            roomId: _roomId,
            threadRootEventId: threadRootEventId,
            onLeaveRoom: onLeaveRoom,
            roomName: 'Room',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                FakeTimeline(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  final banner = find.byKey(const ValueKey('room-left-banner'));
  final composer = find.byType(TextField);

  testWidgets('leaving elsewhere replaces the composer with the reason', (
    tester,
  ) async {
    await pumpPage(tester);
    expect(banner, findsNothing);

    native.emitMembership(_roomId, 'left');
    await tester.pumpAndSettle();

    expect(banner, findsOneWidget);
    expect(find.text("You're no longer in this room"), findsOneWidget);
    expect(composer.hitTestable(), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('the banner opens over a step and closes over a shorter one', (
    tester,
  ) async {
    double height() => tester
        .getSize(find.ancestor(of: banner, matching: find.byType(MotionReveal)))
        .height;
    await pumpPage(tester);

    native.emitMembership(_roomId, 'left');
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final opening = height();
    expect(opening, greaterThan(0));
    await tester.pump(const Duration(milliseconds: 151));
    final open = height();
    expect(open, greaterThan(opening));
    await tester.pump(const Duration(milliseconds: 100));
    expect(height(), open);

    native.emitMembership(_roomId, 'joined');
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(height(), inExclusiveRange(0, open));
    await tester.pump(const Duration(milliseconds: 101));
    await tester.pump();
    expect(banner, findsNothing);
  });

  testWidgets('a ban says so', (tester) async {
    await pumpPage(tester);

    native.emitMembership(_roomId, 'banned');
    await tester.pumpAndSettle();

    expect(find.text('You were banned from this room'), findsOneWidget);
    expect(composer.hitTestable(), findsNothing);
  });

  testWidgets('joining again brings the composer back', (tester) async {
    await pumpPage(tester);
    native.emitMembership(_roomId, 'left');
    await tester.pumpAndSettle();

    native.emitMembership(_roomId, 'joined');
    await tester.pumpAndSettle();

    expect(banner, findsNothing);
    expect(composer.hitTestable(), findsOneWidget);
  });

  testWidgets("another room's membership leaves this page alone", (
    tester,
  ) async {
    await pumpPage(tester);

    native.emitMembership('!other:localhost', 'left');
    await tester.pumpAndSettle();

    expect(banner, findsNothing);
    expect(composer.hitTestable(), findsOneWidget);
  });

  testWidgets('a page built after leaving shows the banner too', (
    tester,
  ) async {
    await pumpPage(tester, key: const ValueKey('before'));
    native.emitMembership(_roomId, 'left');
    await tester.pumpAndSettle();

    await pumpPage(tester, key: const ValueKey('rebuilt'));

    expect(banner, findsOneWidget);
    expect(composer.hitTestable(), findsNothing);
  });

  testWidgets('a thread opened after leaving shows the banner', (tester) async {
    native.memberships[_roomId] = 'left';

    await pumpPage(tester, threadRootEventId: r'$root');

    expect(banner, findsOneWidget);
    expect(composer.hitTestable(), findsNothing);
  });

  testWidgets('a change seen before the answer wins over the answer', (
    tester,
  ) async {
    native.memberships[_roomId] = 'left';
    final heldBack = native.answerHeldBack = Completer<void>();
    await pumpPage(tester);

    native.emitMembership(_roomId, 'joined');
    native.memberships[_roomId] = 'left';
    heldBack.complete();
    await tester.pumpAndSettle();

    expect(banner, findsNothing);
    expect(composer.hitTestable(), findsOneWidget);
  });

  testWidgets('leaving is offered only while in the room', (tester) async {
    await pumpPage(tester, onLeaveRoom: ({confirmed = false}) {});
    final leave = find.text('Leave room');

    Future<void> openMenu() async {
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
    }

    Future<void> closeMenu() async {
      await tester.tapAt(Offset.zero);
      await tester.pumpAndSettle();
    }

    await openMenu();
    expect(leave, findsOneWidget);
    expect(
      tester.widget<Text>(leave).style?.color,
      isNull,
      reason: 'the row has to give the label its destructive color',
    );
    await closeMenu();

    native.emitMembership(_roomId, 'left');
    await tester.pumpAndSettle();
    await openMenu();
    expect(leave, findsNothing);
    await closeMenu();

    native.emitMembership(_roomId, 'joined');
    await tester.pumpAndSettle();
    await openMenu();
    expect(leave, findsOneWidget);
  });
}
