import 'dart:ui' show SemanticsAction;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:livekit_client/livekit_client.dart' show MediaDevice;
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/pages/call/call_button.dart';
import 'package:meteor/pages/call/call_layer.dart';
import 'package:meteor/pages/call/call_page.dart';
import 'package:meteor/pages/call/call_peer.dart';
import 'package:meteor/pages/call/call_stage_model.dart';
import 'package:meteor/pages/call/call_status.dart';
import 'package:meteor/pages/call/call_tile.dart';
import 'package:meteor/pages/call/call_widgets.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/call/call_media_controller.dart';
import 'package:meteor/services/call/call_media_devices.dart';

import 'call_fakes.dart';

const _en = Locale('en');
const _zh = Locale('zh', 'Hans');
const _team = '!team:x';
const _carol = '@carol:x';
const _dave = '@dave:x';

final _names = {
  bob: 'Bob',
  _carol: 'Carol',
  _dave: 'Dave',
  for (var i = 0; i < 20; i++) '@p$i:x': 'Person $i',
};

ValueListenable<RoomMemberProfile?> _profileOf(String userId) => ValueNotifier(
  RoomMemberProfile(userId: userId, displayName: _names[userId] ?? userId),
);

CallSession _groupSession(List<String> others) => CallSession(
  roomId: _team,
  slot: const CallSlot(status: CallSlotStatus.open, canOpen: false),
  mediaEncrypted: true,
  participants: [
    participant(me, own: true, joinedAt: DateTime.now()),
    for (final other in others) participant(other, joinedAt: DateTime.now()),
  ],
  own: const OwnCall(state: OwnCallState.joined),
  canJoin: true,
  membership: const CallMembership(
    mayPublish: true,
    membersMayPublish: true,
    canOpenToMembers: false,
  ),
);

/// A group call with [participants] besides this device.
CallMediaState _group(
  List<CallMediaParticipant> participants, {
  bool cameraWanted = false,
  bool cameraFailed = false,
  CallMediaDevices devices = const CallMediaDevices(
    choice: CallDeviceChoice(audioInput: true, audioOutput: true),
  ),
  CallSession? session,
}) => mediaState(
  session:
      session ??
      _groupSession([
        for (final p in participants)
          if (p.member != null) p.member!.userId,
      ]),
  phase: CallMediaPhase.connected,
  participants: participants,
  sfu: Uri.parse('wss://sfu.example.org'),
  cameraWanted: cameraWanted,
  cameraFailed: cameraFailed,
  devices: devices,
);

Future<ValueNotifier<CallMediaState>> _pumpGroup(
  WidgetTester tester,
  CallMediaState media, {
  List<String>? log,
  Size size = const Size(1280, 720),
  Locale locale = _en,
  bool isGroup = true,
}) async {
  final calls = log ?? <String>[];
  final live = ValueNotifier(media);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      locale: locale,
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: appSupportedLocales,
      home: ValueListenableBuilder(
        valueListenable: live,
        builder: (context, state, _) => CallView(
          status: const CallStatus(CallStage.inCall),
          media: state,
          live: live,
          profileOf: _profileOf,
          peerName: 'Bob',
          roomName: 'Team',
          isGroup: isGroup,
          onMinimize: () => calls.add('minimize'),
          onOpenChat: () => calls.add('open chat'),
          onHangUp: () => calls.add('hang up'),
          onClose: () => calls.add('close'),
          onRetry: () => calls.add('retry'),
          onAllowMicrophone: () => calls.add('allow microphone'),
          onSetMicrophone: (enabled) => calls.add('microphone $enabled'),
          onSetCamera: (enabled) => calls.add('camera $enabled'),
          onUseDevice: (device) => calls.add('use ${device.deviceId}'),
        ),
      ),
    ),
  );
  await tester.pump();
  return live;
}

Finder _tile(CallTileId id) => find.byKey(ValueKey(('call-tile', id)));

CallTileId _idOf(String userId) => CallTileId.of(peerMedia(userId: userId));

void main() {
  group('grid', () {
    testWidgets('shows everyone by name in tiles', (tester) async {
      await _pumpGroup(
        tester,
        _group([
          peerMedia(),
          peerMedia(userId: _carol),
          peerMedia(userId: _dave),
        ]),
      );
      expect(find.byKey(const ValueKey('call-grid')), findsOneWidget);
      for (final name in ['Bob', 'Carol', 'Dave']) {
        expect(find.text(name), findsOneWidget);
      }
      expect(find.text('Team'), findsOneWidget);
      expect(find.byTooltip('Connected via sfu.example.org'), findsOneWidget);
    });

    testWidgets(
      'media nobody claims shows as an unknown participant, never as a member',
      (tester) async {
        await _pumpGroup(
          tester,
          _group([peerMedia(), unknownMedia('$_carol-identity')]),
        );
        expect(find.text('Unknown participant'), findsOneWidget);
        expect(find.text('Carol'), findsNothing);
        expect(
          find.text('1 unknown participant is in the call'),
          findsOneWidget,
        );
      },
    );

    testWidgets('tells of a muted, undecryptable and unverified device', (
      tester,
    ) async {
      await _pumpGroup(
        tester,
        _group([
          peerMedia(audioMuted: true, undecryptable: true, unverified: true),
          peerMedia(userId: _carol),
        ]),
      );
      final bobTile = _tile(_idOf(bob));
      for (final tooltip in [
        'Muted',
        'Cannot decrypt media',
        'The other device is not verified',
      ]) {
        expect(
          find.descendant(of: bobTile, matching: find.byTooltip(tooltip)),
          findsOneWidget,
          reason: tooltip,
        );
      }
      final carolTile = _tile(_idOf(_carol));
      expect(
        find.descendant(of: carolTile, matching: find.byIcon(Icons.mic_off)),
        findsNothing,
      );
    });

    testWidgets('a speaker change rebuilds only the tile of who speaks', (
      tester,
    ) async {
      final participants = [
        peerMedia(),
        peerMedia(userId: _carol),
        peerMedia(userId: _dave),
      ];
      final live = await _pumpGroup(tester, _group(participants));
      final grid = tester.element(find.byKey(const ValueKey('call-grid')));
      final bob = tester.element(_tile(_idOf(_names.keys.first)));
      final carol = tester.element(_tile(_idOf(_carol)));
      final dave = tester.element(_tile(_idOf(_dave)));

      final speaking = _group([
        participants[0],
        peerMedia(userId: _carol, speaking: true),
        participants[2],
      ]);
      // The page rebuilds the view with the same layout, which updates
      // the tiles' widgets, but only Carol's tile builds anew from it.
      live.value = speaking;
      expect(carol.dirty, isTrue);
      expect(bob.dirty, isFalse);
      expect(dave.dirty, isFalse);
      await tester.pump();
      expect(grid.mounted, isTrue);
    });

    testWidgets('the page does not rebuild for a speaker change', (
      tester,
    ) async {
      final a = _group([peerMedia(), peerMedia(userId: _carol)]);
      final b = _group([
        peerMedia(speaking: true),
        peerMedia(userId: _carol),
      ], session: a.session);
      expect(CallScreenSummary(a), CallScreenSummary(b));
      final muted = _group([
        peerMedia(audioMuted: true),
        peerMedia(userId: _carol),
      ], session: a.session);
      expect(CallScreenSummary(a), CallScreenSummary(muted));
      final video = _group([
        peerMedia(video: true),
        peerMedia(userId: _carol),
      ], session: a.session);
      expect(CallScreenSummary(a), isNot(CallScreenSummary(video)));
      final unknown = _group([
        peerMedia(),
        unknownMedia('x'),
      ], session: a.session);
      expect(CallScreenSummary(a), isNot(CallScreenSummary(unknown)));
    });

    testWidgets('a tile is pinned and unpinned by tap and keyboard', (
      tester,
    ) async {
      await _pumpGroup(
        tester,
        _group([
          peerMedia(),
          peerMedia(userId: _carol),
          peerMedia(userId: _dave),
        ]),
      );
      final carol = _tile(_idOf(_carol));
      final before = tester.getSize(carol);
      await tester.tap(carol);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('call-grid')), findsNothing);
      expect(find.byKey(const ValueKey('call-strip')), findsOneWidget);
      expect(tester.getSize(carol).width, greaterThan(before.width));
      expect(find.byIcon(Icons.push_pin), findsOneWidget);

      await tester.tap(carol);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('call-grid')), findsOneWidget);

      // Tab to a tile and Enter pins it as well.
      Element? focused;
      for (var i = 0; i < 20 && focused == null; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        final node = FocusManager.instance.primaryFocus;
        final context = node?.context;
        if (context != null &&
            find
                .ancestor(
                  of: find.byElementPredicate((e) => e == context),
                  matching: _tile(_idOf(_dave)),
                )
                .evaluate()
                .isNotEmpty) {
          focused = context as Element;
        }
      }
      expect(focused, isNotNull);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('call-strip')), findsOneWidget);

      // A screen reader's tap takes it back out.
      final dave = tester.getSemantics(_tile(_idOf(_dave)));
      expect(dave.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      tester.semantics.tap(find.semantics.byPredicate((n) => n.id == dave.id));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('call-grid')), findsOneWidget);
    });

    testWidgets('many people scroll, building only the tiles in view', (
      tester,
    ) async {
      await _pumpGroup(
        tester,
        _group([for (var i = 0; i < 20; i++) peerMedia(userId: '@p$i:x')]),
        size: const Size(400, 800),
      );
      expect(find.byKey(const ValueKey('call-grid-scrolling')), findsOneWidget);
      final built = find.byType(CallTile).evaluate().length;
      expect(built, lessThan(20));
      expect(find.text('Person 0'), findsOneWidget);
      expect(find.text('Person 19'), findsNothing);
      await tester.dragUntilVisible(
        find.text('Person 19'),
        find.byKey(const ValueKey('call-grid-scrolling')),
        const Offset(0, -300),
      );
      expect(find.text('Person 19'), findsOneWidget);
    });
  });

  group('camera', () {
    testWidgets('is turned on and off by button and keyboard', (tester) async {
      final log = <String>[];
      final live = await _pumpGroup(
        tester,
        _group([peerMedia(), peerMedia(userId: _carol)]),
        log: log,
      );
      await tester.tap(find.byTooltip('Turn on camera'));
      expect(log, ['camera true']);

      live.value = _group([
        peerMedia(),
        peerMedia(userId: _carol),
      ], cameraWanted: true);
      await tester.pump();
      expect(find.text('You'), findsOneWidget);
      await tester.tap(find.byTooltip('Turn off camera'));
      expect(log.last, 'camera false');

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(log.last, 'camera false');
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('the own camera floats over the one other person', (
      tester,
    ) async {
      await _pumpGroup(
        tester,
        _group([peerMedia()], cameraWanted: true),
        isGroup: false,
      );
      final bobTile = tester.getRect(_tile(_idOf(bob)));
      final self = tester.getRect(_tile(CallTileId.self));
      expect(bobTile.contains(self.center), isTrue);
      expect(self.width, lessThan(bobTile.width / 2));
    });

    testWidgets('a failed camera is told, with a way to try again', (
      tester,
    ) async {
      final log = <String>[];
      await _pumpGroup(
        tester,
        _group([peerMedia(), peerMedia(userId: _carol)], cameraFailed: true),
        log: log,
      );
      expect(find.text('The camera could not be used.'), findsOneWidget);
      await tester.tap(find.text('Try again'));
      expect(log, ['camera true']);
    });

    testWidgets('phones turn between their cameras', (tester) async {
      final log = <String>[];
      const front = MediaDevice('front', 'Front', 'videoinput', null);
      const back = MediaDevice('back', 'Back', 'videoinput', null);
      await _pumpGroup(
        tester,
        _group(
          [peerMedia(), peerMedia(userId: _carol)],
          cameraWanted: true,
          devices: const CallMediaDevices(
            videoInputs: [front, back],
            inUse: {CallDeviceKind.videoInput: front},
            choice: CallDeviceChoice(audioInput: false, audioOutput: true),
          ),
        ),
        log: log,
        size: const Size(400, 800),
      );
      await tester.tap(find.byTooltip('Switch camera'));
      expect(log, ['use back']);
      expect(find.byTooltip('Devices'), findsNothing);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    test('the camera to turn to is the one after the camera in use, chosen '
        'or not', () {
      const front = MediaDevice('front', 'Front', 'videoinput', null);
      const back = MediaDevice('back', 'Back', 'videoinput', null);
      MediaDevice? next({MediaDevice? chosen, MediaDevice? inUse}) =>
          nextCameraOf(
            CallMediaDevices(
              videoInputs: const [front, back],
              chosen: {CallDeviceKind.videoInput: ?chosen},
              inUse: {CallDeviceKind.videoInput: ?inUse},
              choice: const CallDeviceChoice(
                audioInput: false,
                audioOutput: true,
              ),
            ),
          );
      expect(next(inUse: front), back);
      expect(next(inUse: back), front);
      expect(next(chosen: back, inUse: front), back);
      expect(next(), front);
      expect(
        nextCameraOf(
          const CallMediaDevices(
            choice: CallDeviceChoice(audioInput: false, audioOutput: true),
          ),
        ),
        isNull,
      );
    });

    testWidgets('desktops choose the camera from the device menu', (
      tester,
    ) async {
      final log = <String>[];
      const builtIn = MediaDevice('cam1', 'Built-in', 'videoinput', null);
      const usb = MediaDevice('cam2', 'USB camera', 'videoinput', null);
      await _pumpGroup(
        tester,
        _group(
          [peerMedia(), peerMedia(userId: _carol)],
          devices: const CallMediaDevices(
            videoInputs: [builtIn, usb],
            choice: CallDeviceChoice(audioInput: true, audioOutput: true),
          ),
        ),
        log: log,
      );
      expect(find.byTooltip('Switch camera'), findsNothing);
      await tester.tap(find.byTooltip('Devices'));
      await tester.pumpAndSettle();
      expect(find.text('Camera'), findsOneWidget);
      await tester.tap(find.text('USB camera'));
      await tester.pumpAndSettle();
      expect(log, ['use cam2']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('the device menu marks the devices in use and no others', (
      tester,
    ) async {
      const builtIn = MediaDevice('cam1', 'Built-in', 'videoinput', null);
      const usb = MediaDevice('cam2', 'USB camera', 'videoinput', null);
      const mic = MediaDevice('mic1', 'Microphone', 'audioinput', null);
      const headset = MediaDevice('mic2', 'Headset', 'audioinput', null);
      await _pumpGroup(
        tester,
        _group(
          [peerMedia(), peerMedia(userId: _carol)],
          devices: const CallMediaDevices(
            audioInputs: [mic, headset],
            videoInputs: [builtIn, usb],
            inUse: {CallDeviceKind.videoInput: usb},
            choice: CallDeviceChoice(audioInput: true, audioOutput: true),
          ),
        ),
        log: [],
      );
      await tester.tap(find.byTooltip('Devices'));
      await tester.pumpAndSettle();

      IconData markOf(String name) => tester
          .widget<Icon>(
            find.descendant(
              of: find.widgetWithText(MenuItemButton, name),
              matching: find.byType(Icon),
            ),
          )
          .icon!;
      expect(markOf('USB camera'), Icons.radio_button_checked);
      expect(markOf('Built-in'), Icons.radio_button_unchecked);
      expect(markOf('Microphone'), Icons.radio_button_unchecked);
      expect(markOf('Headset'), Icons.radio_button_unchecked);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  });

  group('consent', () {
    testWidgets('answering a video call never turns the camera on', (
      tester,
    ) async {
      final harness = CallHarness();
      await harness.center.start();
      await harness.center.answer(incoming(intent: CallIntent.video));
      expect(harness.log, contains('join $dm audio mic=true camera=false'));
      expect(harness.log.where((l) => l.startsWith('camera')), isEmpty);
    });

    testWidgets('joining from the header without video keeps it off', (
      tester,
    ) async {
      final harness = CallHarness();
      await _pumpApp(tester, harness);
      await tester.tap(find.byTooltip('Start voice call'));
      await tester.pumpAndSettle();
      expect(harness.log, contains('join $dm audio mic=true camera=false'));
    });

    testWidgets('only the video button starts with the camera', (tester) async {
      final harness = CallHarness();
      await _pumpApp(tester, harness);
      await tester.tap(find.byTooltip('Start video call'));
      await tester.pumpAndSettle();
      expect(harness.log, contains('join $dm video mic=true camera=true'));
    });

    testWidgets('trying again keeps what the user asked for', (tester) async {
      final harness = CallHarness();
      await harness.center.call(dm, video: true);
      // The session never loaded, so trying again enters the call anew.
      await harness.center.retry();
      expect(harness.media, hasLength(2));
      expect(
        harness.log.where((l) => l.startsWith('join')),
        everyElement('join $dm video mic=true camera=true'),
      );
    });
  });

  group('ongoing call bar', () {
    testWidgets('rings around the one other person while they speak', (
      tester,
    ) async {
      final harness = CallHarness();
      await _pumpApp(tester, harness);
      await harness.center.call(dm);
      await tester.pumpAndSettle();
      final session = _groupSession([bob]);
      harness.media.single.tell(_group([peerMedia()], session: session));
      await tester.pumpAndSettle();
      bool ringing() =>
          tester.widget<CallAvatar>(find.byType(CallAvatar)).speaking;
      expect(ringing(), isFalse);

      harness.media.single.tell(
        _group([peerMedia(speaking: true)], session: session),
      );
      await tester.pump();
      expect(ringing(), isTrue);
    });

    testWidgets('names a group call by its room and mutes from the bar', (
      tester,
    ) async {
      final harness = CallHarness();
      harness.directory.rooms[_team] = const CallRoomInfo(
        name: 'Team',
        isDirect: false,
      );
      await _pumpApp(tester, harness);
      await harness.center.call(_team);
      await tester.pumpAndSettle();
      harness.media.single.tell(
        _group([peerMedia(), peerMedia(userId: _carol)]),
      );
      await tester.pumpAndSettle();
      expect(find.text('Call in Team'), findsOneWidget);

      // Screen readers reach the bar over the pages under it.
      expect(find.bySemanticsLabel(RegExp('Call in Team')), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Mute'));
      expect(harness.log.last, 'microphone false');
      await tester.tap(find.bySemanticsLabel('Hang up'));
      await tester.pumpAndSettle();
      expect(harness.log, contains('leave $_team'));
      expect(find.text('Call in Team'), findsNothing);
    });
  });

  group('layouts', () {
    testWidgets('tiles keep the call screen of a voice call around them', (
      tester,
    ) async {
      final log = <String>[];
      await _pumpGroup(
        tester,
        _group([peerMedia(), unknownMedia('x')]),
        log: log,
      );
      final colorScheme = Theme.of(tester.element(find.byType(CallView)))
          .colorScheme;
      final appBar = find.byType(AppBar);
      expect(
        find.descendant(of: appBar, matching: find.text('Team')),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('Open chat'));
      await tester.tap(find.byTooltip('Minimize call'));
      expect(log, ['open chat', 'minimize']);

      final banner = tester.widget<Material>(
        find
            .ancestor(
              of: find.text('1 unknown participant is in the call'),
              matching: find.byType(Material),
            )
            .first,
      );
      expect(banner.color, colorScheme.errorContainer);
      expect(
        tester
            .getBottomLeft(find.text('1 unknown participant is in the call'))
            .dy,
        lessThan(tester.getTopLeft(find.byKey(const ValueKey('call-grid'))).dy),
      );

      final actions = tester
          .widgetList<RoundCallAction>(
            find.descendant(
              of: find.byType(CallConsole),
              matching: find.byType(RoundCallAction),
            ),
          )
          .toList();
      expect(actions.map((a) => a.label), [
        'Mute',
        'Turn on camera',
        'Hang up',
      ]);
      expect(actions.map((a) => a.background), [
        colorScheme.secondaryContainer,
        colorScheme.secondaryContainer,
        colorScheme.error,
      ]);
      expect(
        tester.getTopLeft(find.byType(CallConsole)).dy,
        greaterThan(
          tester.getBottomLeft(find.byKey(const ValueKey('call-grid'))).dy,
        ),
      );
    });

    testWidgets('fit phones, sideways phones and desktops, in both languages', (
      tester,
    ) async {
      for (final locale in [_en, _zh]) {
        for (final size in [
          const Size(400, 800),
          const Size(800, 400),
          const Size(1280, 720),
        ]) {
          for (final media in [
            _group([peerMedia(video: true)], cameraWanted: true),
            _group([
              peerMedia(video: true, audioMuted: true, unverified: true),
              peerMedia(userId: _carol, undecryptable: true),
              unknownMedia('x', video: true),
              peerMedia(userId: _dave, speaking: true),
            ], cameraWanted: true),
            _group([
              for (var i = 0; i < 12; i++) peerMedia(userId: '@p$i:x'),
            ], cameraFailed: true),
          ]) {
            await _pumpGroup(tester, media, size: size, locale: locale);
            expect(
              tester.takeException(),
              isNull,
              reason: '$locale $size ${media.participants.length}',
            );
          }
        }
      }
      // A sideways phone has its controls beside the tiles.
      await _pumpGroup(
        tester,
        _group([peerMedia(), peerMedia(userId: _carol)]),
        size: const Size(800, 400),
      );
      final hangUp = tester.getCenter(find.byTooltip('Hang up'));
      final grid = tester.getRect(find.byKey(const ValueKey('call-grid')));
      expect(hangUp.dx, greaterThan(grid.right));
      expect(
        tester.getRect(find.byType(CallConsole)).left,
        greaterThanOrEqualTo(grid.right),
      );
    });
  });
}

Future<void> _pumpApp(WidgetTester tester, CallHarness harness) async {
  final navigatorKey = GlobalKey<NavigatorState>();
  await tester.pumpWidget(
    MaterialApp(
      navigatorKey: navigatorKey,
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: appSupportedLocales,
      locale: _en,
      // The ringing call pulses for as long as it rings.
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: true),
        child: CallLayer(
          center: harness.center,
          navigatorKey: navigatorKey,
          child: child!,
        ),
      ),
      home: Scaffold(
        appBar: AppBar(
          title: const Text('Bob'),
          actions: const [CallButton(roomId: dm)],
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}
