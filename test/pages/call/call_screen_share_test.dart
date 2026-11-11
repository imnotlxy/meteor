import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/pages/call/call_page.dart';
import 'package:meteor/pages/call/call_stage_model.dart';
import 'package:meteor/pages/call/call_status.dart';
import 'package:meteor/pages/call/call_widgets.dart';
import 'package:meteor/pages/call/screen_share_picker.dart';
import 'package:meteor/services/call/call_media_controller.dart';
import 'package:meteor/services/call/screen_share_platform.dart';
import 'package:meteor/services/call/screen_share_slot.dart';

import 'call_fakes.dart';
import 'call_ui_test.dart' show pumpCallApp, talking;

const _en = Locale('en');
const _zh = Locale('zh', 'Hans');
const _team = '!team:x';
const _carol = '@carol:x';

final _names = {bob: 'Bob', _carol: 'Carol'};

ValueListenable<RoomMemberProfile?> _profileOf(String userId) => ValueNotifier(
  RoomMemberProfile(userId: userId, displayName: _names[userId] ?? userId),
);

/// A call in [_team] with [participants] besides this device.
CallMediaState _call(
  List<CallMediaParticipant> participants, {
  CallMediaPhase phase = CallMediaPhase.connected,
  bool screenShareOn = false,
  bool screenShareFailed = false,
  bool screenShareDenied = false,
}) => mediaState(
  session: CallSession(
    roomId: _team,
    slot: const CallSlot(status: CallSlotStatus.open, canOpen: false),
    mediaEncrypted: true,
    participants: [
      participant(me, own: true, joinedAt: DateTime.now()),
      for (final p in participants)
        if (p.member != null) participant(p.member!.userId),
    ],
    own: const OwnCall(state: OwnCallState.joined),
    canJoin: true,
    membership: const CallMembership(
      mayPublish: true,
      membersMayPublish: true,
      canOpenToMembers: false,
    ),
  ),
  phase: phase,
  participants: participants,
  sfu: Uri.parse('wss://sfu.example.org'),
  screenShareOn: screenShareOn,
  screenShareFailed: screenShareFailed,
  screenShareDenied: screenShareDenied,
);

Future<ValueNotifier<CallMediaState>> _pump(
  WidgetTester tester,
  CallMediaState media, {
  List<String>? log,
  bool canShareScreen = true,
  Size size = const Size(1280, 720),
  Locale locale = _en,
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
          isGroup: true,
          onMinimize: () => calls.add('minimize'),
          onOpenChat: () => calls.add('open chat'),
          onHangUp: () => calls.add('hang up'),
          onClose: () => calls.add('close'),
          onRetry: () => calls.add('retry'),
          onAllowMicrophone: () => calls.add('allow microphone'),
          onSetMicrophone: (enabled) => calls.add('microphone $enabled'),
          onSetCamera: (enabled) => calls.add('camera $enabled'),
          onUseDevice: (device) => calls.add('use ${device.deviceId}'),
          canShareScreen: canShareScreen,
          onSetScreenShare: (enabled) => calls.add('screen share $enabled'),
          onOpenScreenShareSettings: () => calls.add('screen share settings'),
        ),
      ),
    ),
  );
  await tester.pump();
  return live;
}

final _shareButton = find.byKey(const ValueKey('call-screen-share'));
final _screensToggle = find.byKey(const ValueKey('call-screens-toggle'));
final _strip = find.byKey(const ValueKey('call-strip'));
final _grid = find.byKey(const ValueKey('call-grid'));

Finder _tile(CallTileId id) => find.byKey(ValueKey(('call-tile', id)));

CallTileId _screenOf(String userId) =>
    CallTileId.screenOf(peerMedia(userId: userId, screenShare: true));

String? _toggleTooltip(WidgetTester tester) =>
    tester.widget<IconButton>(_screensToggle).tooltip;

IconButton _button(WidgetTester tester) => tester.widget<IconButton>(
  find.descendant(of: _shareButton, matching: find.byType(IconButton)),
);

ScreenShareSource _source(String id, String name, ScreenShareSourceKind kind) =>
    ScreenShareSource(id: id, name: name, kind: kind, thumbnails: Stream.empty);

void main() {
  group('share button', () {
    testWidgets('is there only where screens can be shared', (tester) async {
      await _pump(tester, _call([peerMedia()]), canShareScreen: false);
      expect(_shareButton, findsNothing);

      await _pump(tester, _call([peerMedia()]));
      expect(_shareButton, findsOneWidget);
    });

    testWidgets('starts a share once connected', (tester) async {
      final log = <String>[];
      final live = await _pump(
        tester,
        _call([peerMedia()], phase: CallMediaPhase.connecting),
        log: log,
      );
      expect(_button(tester).onPressed, isNull);

      live.value = _call([peerMedia()]);
      await tester.pump();
      expect(_button(tester).onPressed, isNotNull);
      expect(find.byTooltip('Share screen'), findsOneWidget);
      // The same shape and color as the other controls on the console.
      final action = tester.widget<RoundCallAction>(_shareButton);
      final colorScheme = Theme.of(tester.element(_shareButton)).colorScheme;
      expect(action.background, colorScheme.secondaryContainer);
      expect(action.foreground, colorScheme.onSecondaryContainer);

      await tester.tap(_shareButton);
      expect(log, ['screen share true']);
    });

    testWidgets('stops a share in one click, also while reconnecting', (
      tester,
    ) async {
      final log = <String>[];
      await _pump(
        tester,
        _call(
          [peerMedia()],
          phase: CallMediaPhase.reconnecting,
          screenShareOn: true,
        ),
        log: log,
      );
      expect(
        find.descendant(
          of: _shareButton,
          matching: find.byIcon(Icons.stop_screen_share_outlined),
        ),
        findsOneWidget,
      );
      expect(find.byTooltip('Stop sharing'), findsOneWidget);

      await tester.tap(_shareButton);
      expect(log, ['screen share false']);
    });
  });

  group('notices', () {
    testWidgets('a share that did not start is told, with a way to try '
        'again', (tester) async {
      final log = <String>[];
      await _pump(
        tester,
        _call([peerMedia()], screenShareFailed: true),
        log: log,
      );
      expect(find.text('Your screen could not be shared.'), findsOneWidget);

      await tester.tap(find.text('Try again'));
      expect(log, ['screen share true']);
    });

    testWidgets('a share the system does not let the app record is told, '
        'with the way to where it is allowed', (tester) async {
      final log = <String>[];
      await _pump(
        tester,
        _call([peerMedia()], screenShareFailed: true, screenShareDenied: true),
        log: log,
      );
      expect(
        find.text('Meteor may not record the screen, so it cannot be shared.'),
        findsOneWidget,
      );
      expect(find.text('Your screen could not be shared.'), findsNothing);
      expect(find.text('Try again'), findsNothing);

      await tester.tap(find.text('Open System Settings'));
      expect(log, ['screen share settings']);
    });

    testWidgets('the denial in Chinese', (tester) async {
      await _pump(
        tester,
        _call([peerMedia()], screenShareFailed: true, screenShareDenied: true),
        locale: _zh,
      );
      expect(find.text('Meteor 没有录制屏幕的权限，无法共享屏幕。'), findsOneWidget);
      expect(find.text('打开系统设置'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the same in Chinese', (tester) async {
      await _pump(
        tester,
        _call([peerMedia()], screenShareFailed: true),
        locale: _zh,
      );
      expect(find.text('无法共享屏幕。'), findsOneWidget);
      expect(find.text('停止共享'), findsNothing);
      expect(find.text('共享屏幕'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('shared screens', () {
    testWidgets('one shared goes into the spotlight, named for whose it is', (
      tester,
    ) async {
      await _pump(
        tester,
        _call([peerMedia(screenShare: true), peerMedia(userId: _carol)]),
      );
      final screen = _tile(_screenOf(bob));
      expect(screen, findsOneWidget);
      expect(find.descendant(of: _strip, matching: screen), findsNothing);
      expect(_grid, findsNothing);
      expect(find.text("Bob's screen"), findsOneWidget);
      expect(
        find.descendant(of: _strip, matching: find.text('Bob')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: screen, matching: find.byTooltip('Shared screen')),
        findsOneWidget,
      );
      expect(
        tester.getSize(screen).width,
        greaterThan(tester.getSize(_tile(_idOf(_carol))).width),
      );
    });

    testWidgets('a muted share is no share', (tester) async {
      await _pump(
        tester,
        _call([
          peerMedia(screenShare: true, screenShareMuted: true),
          peerMedia(userId: _carol),
        ]),
      );
      expect(_tile(_screenOf(bob)), findsNothing);
      expect(_screensToggle, findsNothing);
      expect(_grid, findsOneWidget);
    });

    testWidgets('the toggle goes back to everyone and to the screen again', (
      tester,
    ) async {
      await _pump(
        tester,
        _call([peerMedia(screenShare: true), peerMedia(userId: _carol)]),
      );
      expect(_toggleTooltip(tester), 'Show everyone');

      await tester.tap(_screensToggle);
      await tester.pumpAndSettle();
      expect(_grid, findsOneWidget);
      expect(
        find.descendant(of: _grid, matching: _tile(_screenOf(bob))),
        findsOneWidget,
      );
      expect(_toggleTooltip(tester), 'Show shared screen');

      await tester.tap(_screensToggle);
      await tester.pumpAndSettle();
      expect(_grid, findsNothing);
      expect(
        find.descendant(of: _strip, matching: _tile(_screenOf(bob))),
        findsNothing,
      );
    });

    testWidgets('tapping the spotlit screen takes it out, and a new share '
        'comes back in', (tester) async {
      final live = await _pump(
        tester,
        _call([peerMedia(screenShare: true), peerMedia(userId: _carol)]),
      );
      await tester.tap(_tile(_screenOf(bob)));
      await tester.pumpAndSettle();
      expect(_grid, findsOneWidget);

      live.value = _call([peerMedia(), peerMedia(userId: _carol)]);
      await tester.pumpAndSettle();
      expect(_screensToggle, findsNothing);

      live.value = _call([
        peerMedia(screenShare: true),
        peerMedia(userId: _carol),
      ]);
      await tester.pumpAndSettle();
      expect(_grid, findsNothing);
      expect(
        find.descendant(of: _strip, matching: _tile(_screenOf(bob))),
        findsNothing,
      );
    });

    testWidgets('a screen that does not decrypt shows a lock, not the share', (
      tester,
    ) async {
      await _pump(
        tester,
        _call([
          peerMedia(screenShare: true, undecryptable: true),
          peerMedia(userId: _carol),
        ]),
      );
      final screen = _tile(_screenOf(bob));
      final error = Theme.of(tester.element(screen)).colorScheme.error;
      final placeholder = find.descendant(
        of: screen,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Icon &&
              widget.icon == Icons.lock_outline &&
              widget.color == error &&
              (widget.size ?? 0) > 24,
        ),
      );
      expect(placeholder, findsOneWidget);
      expect(
        find
            .descendant(of: screen, matching: find.byType(Icon))
            .evaluate()
            .where(
              (e) =>
                  (e.widget as Icon).icon == Icons.screen_share_outlined &&
                  ((e.widget as Icon).size ?? 0) > 24,
            ),
        isEmpty,
      );
    });

    testWidgets('fits a phone in both languages', (tester) async {
      for (final locale in [_en, _zh]) {
        await _pump(
          tester,
          _call([
            peerMedia(screenShare: true),
            peerMedia(userId: _carol),
          ], screenShareOn: true),
          size: const Size(360, 640),
          locale: locale,
        );
        expect(tester.takeException(), isNull, reason: '$locale');
        expect(_tile(_screenOf(bob)), findsOneWidget);
      }
    });
  });

  group('stage', () {
    test('a shared screen takes the spotlight unless dismissed or another '
        'tile is pinned', () {
      final participants = [
        peerMedia(),
        peerMedia(userId: _carol, screenShare: true),
      ];
      final screen = CallTileId.screenOf(participants[1]);

      final shown = callStageOf(participants: participants, selfVideo: false);
      expect(shown.layout, CallLayout.spotlight);
      expect(shown.spotlight, screen);
      expect(shown.pinned, isTrue);
      expect(shown.tiles, [_idOf(bob), _idOf(_carol)]);

      final dismissed = callStageOf(
        participants: participants,
        selfVideo: false,
        dismissed: {screen},
      );
      expect(dismissed.layout, CallLayout.grid);
      expect(dismissed.tiles, [_idOf(bob), screen, _idOf(_carol)]);

      final pinned = callStageOf(
        participants: participants,
        selfVideo: false,
        pinned: _idOf(bob),
      );
      expect(pinned.spotlight, _idOf(bob));
    });

    test('a screen and its sharer are different tiles', () {
      final sharer = peerMedia(screenShare: true);
      expect(CallTileId.screenOf(sharer), isNot(CallTileId.of(sharer)));
      expect(CallTileId.screenOf(sharer).isScreenShare, isTrue);
      expect(CallTileId.of(sharer).isScreenShare, isFalse);
    });
  });

  group('picker', () {
    testWidgets('screens come first and are named by their place', (
      tester,
    ) async {
      String? picked = 'unset';
      await tester.pumpWidget(
        MaterialApp(
          locale: _en,
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async => picked = await Navigator.of(context).push(
                screenSharePickerRoute(
                  context,
                  sources: () async => [
                    _source('window:7', 'Quarterly plan', .window),
                    _source('screen:0', 'screen', .screen),
                    _source('screen:1', 'screen', .screen),
                  ],
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text('Share your screen'), findsOneWidget);
      expect(find.text('Screen 1'), findsOneWidget);
      expect(find.text('Screen 2'), findsOneWidget);
      expect(find.text('screen'), findsNothing);
      expect(
        tester.getTopLeft(find.text('Screens')).dy,
        lessThan(tester.getTopLeft(find.text('Windows')).dy),
      );
      expect(find.byIcon(Icons.web_asset_outlined), findsOneWidget);

      await tester.tap(find.text('Quarterly plan'));
      await tester.pumpAndSettle();
      expect(picked, 'window:7');
      expect(find.text('Share your screen'), findsNothing);
    });

    testWidgets('shows a thumbnail where there is one', (tester) async {
      final png = Uint8List.fromList(_onePixelPng);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: Scaffold(
            body: ScreenShareSourceDialog(
              sources: () async => [
                ScreenShareSource(
                  id: 'screen:0',
                  name: 'screen',
                  kind: ScreenShareSourceKind.screen,
                  thumbnails: () => Stream.value(png),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(Image), findsOneWidget);
      expect(find.byIcon(Icons.monitor_outlined), findsNothing);
    });

    testWidgets('thumbnails are listened to only while the picker is open', (
      tester,
    ) async {
      final pictures = StreamController<Uint8List>();
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: Scaffold(
            body: ScreenShareSourceDialog(
              sources: () async => [
                ScreenShareSource(
                  id: 'screen:0',
                  name: 'screen',
                  kind: ScreenShareSourceKind.screen,
                  thumbnails: () => pictures.stream,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(pictures.hasListener, isTrue);

      await tester.pumpWidget(const SizedBox());
      expect(pictures.hasListener, isFalse);
    });

    testWidgets('tells when there is nothing to share', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: Scaffold(
            body: ScreenShareSourceDialog(sources: () async => const []),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('There is no screen or window to share.'), findsOne);
    });
  });

  group('call page', () {
    Future<CallHarness> inCall(
      WidgetTester tester,
      ScreenSharePicker picker,
    ) async {
      final harness = CallHarness()
        ..configure = (media) => media
          ..screenSharing = ScreenSharePlatform(picker: picker)
          ..screenSources = [
            _source('screen:0', 'screen', .screen),
            _source('window:7', 'Quarterly plan', .window),
          ];
      await pumpCallApp(tester, harness);
      await tester.tap(find.byTooltip('Start voice call'));
      await tester.pumpAndSettle();
      harness.media.single.tell(talking());
      await tester.pump();
      harness.log.clear();
      return harness;
    }

    testWidgets('where the app asks, the source picked is shared', (
      tester,
    ) async {
      final harness = await inCall(tester, ScreenSharePicker.app);
      await tester.tap(_shareButton);
      await tester.pumpAndSettle();
      expect(harness.log, ['list screens']);

      await tester.tap(find.text('Screen 1'));
      await tester.pumpAndSettle();
      expect(harness.log, ['list screens', 'screen share true screen:0']);
    });

    testWidgets('picking nothing shares nothing', (tester) async {
      final harness = await inCall(tester, ScreenSharePicker.app);
      await tester.tap(_shareButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(harness.log, ['list screens']);
    });

    testWidgets('the picker goes when the call does, and picks nothing', (
      tester,
    ) async {
      final harness = await inCall(tester, ScreenSharePicker.app);
      final pictures = StreamController<Uint8List>();
      harness.media.single.screenSources = [
        ScreenShareSource(
          id: 'screen:0',
          name: 'screen',
          kind: ScreenShareSourceKind.screen,
          thumbnails: () => pictures.stream,
        ),
      ];
      await tester.tap(_shareButton);
      await tester.pumpAndSettle();
      expect(find.text('Share your screen'), findsOneWidget);
      expect(pictures.hasListener, isTrue);

      await tester.tap(find.byTooltip('Minimize call'), warnIfMissed: false);
      await harness.center.hangUp();
      await tester.pumpAndSettle();
      expect(find.text('Share your screen'), findsNothing);
      expect(find.byType(CallPage), findsNothing);
      expect(pictures.hasListener, isFalse);
      expect(
        harness.log.where((line) => line.startsWith('screen share')),
        isEmpty,
      );
    });

    testWidgets('the picker goes with the page, whatever removes it', (
      tester,
    ) async {
      await inCall(tester, ScreenSharePicker.app);
      await tester.tap(_shareButton);
      await tester.pumpAndSettle();
      final page = ModalRoute.of(tester.element(find.byType(CallPage)))!;

      page.navigator!.removeRoute(page);
      await tester.pumpAndSettle();
      expect(find.byType(CallPage), findsNothing);
      expect(find.text('Share your screen'), findsNothing);
    });

    testWidgets('answering another call closes the picker of this one', (
      tester,
    ) async {
      final harness = await inCall(tester, ScreenSharePicker.app);
      await harness.center.start();
      await tester.tap(_shareButton);
      await tester.pumpAndSettle();
      expect(find.text('Share your screen'), findsOneWidget);

      harness.directory.ring([incoming(roomId: '!other:x')]);
      await tester.pump();
      unawaited(harness.center.answer(harness.center.ringing.single));
      await tester.pumpAndSettle();

      expect(harness.center.active?.roomId, '!other:x');
      expect(find.byType(CallPage), findsOneWidget);
      expect(find.text('Share your screen'), findsNothing);
      expect(
        harness.log.where((line) => line.startsWith('screen share')),
        isEmpty,
      );
    });

    testWidgets('where the system asks, the app does not', (tester) async {
      final harness = await inCall(tester, ScreenSharePicker.system);
      await tester.tap(_shareButton);
      await tester.pumpAndSettle();
      expect(find.text('Share your screen'), findsNothing);
      expect(harness.log, ['screen share true']);
    });

    testWidgets('the page follows a share starting, failing and stopping', (
      tester,
    ) async {
      final harness = await inCall(tester, ScreenSharePicker.system);
      final media = harness.media.single;
      // One session throughout, so that only the share tells the page apart.
      final session = talking().session;
      CallMediaState sharing({bool on = false, bool failed = false}) =>
          mediaState(
            session: session,
            phase: CallMediaPhase.connected,
            participants: [peerMedia()],
            screenShareOn: on,
            screenShareFailed: failed,
          );
      media.tell(sharing());
      await tester.pump();
      expect(find.text('Share screen'), findsOneWidget);

      media.tell(sharing(on: true));
      await tester.pump();
      expect(find.text('Stop sharing'), findsOneWidget);

      media.tell(sharing(failed: true));
      await tester.pump();
      expect(find.text('Share screen'), findsOneWidget);
      expect(find.text('Your screen could not be shared.'), findsOneWidget);

      media.tell(sharing());
      await tester.pump();
      expect(find.text('Your screen could not be shared.'), findsNothing);
    });

    testWidgets('where screens cannot be shared, there is no button', (
      tester,
    ) async {
      await inCall(tester, ScreenSharePicker.unsupported);
      expect(_shareButton, findsNothing);
    });

    testWidgets('the call bar stops a share in one click', (tester) async {
      final harness = await inCall(tester, ScreenSharePicker.system);
      final media = harness.media.single;
      media.tell(
        mediaState(
          session: talking().session,
          phase: CallMediaPhase.connected,
          participants: [peerMedia()],
          screenShareOn: true,
        ),
      );
      await tester.pump();
      await tester.tap(find.byTooltip('Minimize call'));
      await tester.pumpAndSettle();
      final stop = find.byKey(const ValueKey('call-bar-stop-screen-share'));
      expect(stop, findsOneWidget);

      await tester.tap(stop);
      expect(harness.log, ['screen share false']);

      media.tell(talking());
      await tester.pump();
      expect(stop, findsNothing);
    });
  });

  group('share slot', () {
    late List<String> log;
    late ScreenShareSlot<String> slot;
    setUp(() {
      log = [];
      slot = ScreenShareSlot<String>(
        publish: (capture) async => log.add('publish $capture'),
        unpublish: (capture) async => log.add('unpublish $capture'),
        release: (capture) async => log.add('release $capture'),
      );
    });

    test(
      'shares, and a new share takes the place of the one there is',
      () async {
        expect(await slot.start(() async => 'a'), isTrue);
        expect(await slot.start(() async => 'b'), isTrue);
        await slot.stop();
        expect(log, ['publish a', 'unpublish a', 'publish b', 'unpublish b']);
        expect(slot.sharing, isFalse);
      },
    );

    test('a capture that comes after a stop is released, never sent', () async {
      final picked = Completer<String>();
      final started = slot.start(() => picked.future);
      await pumpEventQueue();
      await slot.stop();
      picked.complete('late');
      expect(await started, isFalse);
      expect(log, ['release late']);
      expect(slot.sharing, isFalse);
    });

    test(
      'closing gives up a capture under way, and shares nothing more',
      () async {
        final picked = Completer<String>();
        final started = slot.start(() => picked.future);
        await pumpEventQueue();
        await slot.close();
        picked.complete('late');
        expect(await started, isFalse);
        expect(await slot.start(() async => 'after'), isFalse);
        expect(log, ['release late']);
      },
    );

    test('a share the system ended is taken back', () async {
      await slot.start(() async => 'a');
      await slot.end('a');
      expect(log, ['publish a', 'unpublish a']);
      expect(slot.sharing, isFalse);
    });

    test('the end of an earlier share leaves the one there is', () async {
      await slot.start(() async => 'a');
      await slot.start(() async => 'b');
      final picked = Completer<String>();
      final started = slot.start(() => picked.future);
      await pumpEventQueue();
      await slot.end('a');
      await slot.end('b');
      picked.complete('c');
      expect(await started, isTrue);
      expect(log, [
        'publish a',
        'unpublish a',
        'publish b',
        'unpublish b',
        'publish c',
      ]);
      expect(slot.sharing, isTrue);
    });

    test('a stop while publishing releases the capture at once, and takes '
        'back what was published of it', () async {
      final published = Completer<void>();
      final stopping = ScreenShareSlot<String>(
        publish: (capture) => published.future,
        unpublish: (capture) async => log.add('unpublish $capture'),
        release: (capture) async => log.add('release $capture'),
      );
      final started = stopping.start(() async => 'a');
      await pumpEventQueue();
      await stopping.stop();
      expect(log, ['release a']);
      published.complete();
      expect(await started, isFalse);
      expect(log, ['release a', 'unpublish a']);
      expect(stopping.sharing, isFalse);
    });

    test('a capture given up while publishing that cannot be sent is '
        'released once, and nothing failed', () async {
      final published = Completer<void>();
      final stopping = ScreenShareSlot<String>(
        publish: (capture) => published.future,
        unpublish: (capture) async => log.add('unpublish $capture'),
        release: (capture) async => log.add('release $capture'),
      );
      final started = stopping.start(() async => 'a');
      await pumpEventQueue();
      await stopping.stop();
      published.completeError(StateError('its track stopped'));
      expect(await started, isFalse);
      expect(log, ['release a']);
    });

    test('a new share releases the one still publishing', () async {
      final published = Completer<void>();
      final replacing = ScreenShareSlot<String>(
        publish: (capture) =>
            capture == 'a' ? published.future : Future.value(),
        unpublish: (capture) async => log.add('unpublish $capture'),
        release: (capture) async => log.add('release $capture'),
      );
      final first = replacing.start(() async => 'a');
      await pumpEventQueue();
      expect(await replacing.start(() async => 'b'), isTrue);
      expect(log, ['release a']);
      published.complete();
      expect(await first, isFalse);
      expect(log, ['release a', 'unpublish a']);
      expect(replacing.sharing, isTrue);
    });

    test('a capture that fails after a stop tells nothing', () async {
      final picked = Completer<String>();
      final started = slot.start(() => picked.future);
      await pumpEventQueue();
      await slot.stop();
      picked.completeError(StateError('gone'));
      expect(await started, isFalse);
      expect(log, isEmpty);
    });

    test('a capture that cannot be sent is released', () async {
      final failing = ScreenShareSlot<String>(
        publish: (capture) async => throw StateError('gone'),
        unpublish: (capture) async => log.add('unpublish $capture'),
        release: (capture) async => log.add('release $capture'),
      );
      await expectLater(failing.start(() async => 'a'), throwsStateError);
      expect(log, ['release a']);
    });
  });

  group('thumbnails', () {
    test('the pictures there are and those to come, until cancelled', () async {
      final changes = StreamController<Uint8List>.broadcast();
      final answer = Completer<Uint8List?>();
      final pictures = <int>[];
      final subscription = WebRtcScreenShareSources.thumbnailsOf(
        current: Uint8List.fromList([1]),
        changes: changes.stream,
        ask: () => answer.future,
      ).listen((picture) => pictures.add(picture.single));
      await pumpEventQueue();
      changes.add(Uint8List(0));
      changes.add(Uint8List.fromList([2]));
      await pumpEventQueue();
      expect(pictures, [1, 2]);
      expect(changes.hasListener, isTrue);

      await subscription.cancel();
      expect(changes.hasListener, isFalse);
      answer.complete(Uint8List.fromList([3]));
      await pumpEventQueue();
      expect(pictures, [1, 2]);
    });

    test('asks again after a pause while there is no picture, one at a '
        'time, until one comes', () async {
      final asked = _Asked();
      final pictures = <int>[];
      final subscription = WebRtcScreenShareSources.thumbnailsOf(
        current: null,
        changes: const Stream.empty(),
        ask: asked.ask,
        pause: asked.pause,
      ).listen((picture) => pictures.add(picture.single));
      await pumpEventQueue();
      expect(asked.answers, hasLength(1));

      asked.answers.last.complete(Uint8List(0));
      await pumpEventQueue();
      expect(asked.answers, hasLength(1), reason: 'asked before the pause');
      expect(asked.pauses, hasLength(1));
      asked.pauses.last.complete();
      await pumpEventQueue();
      expect(asked.answers, hasLength(2));

      asked.answers.last.complete(null);
      await pumpEventQueue();
      asked.pauses.last.complete();
      await pumpEventQueue();
      expect(asked.answers, hasLength(3));

      asked.answers.last.complete(Uint8List.fromList([7]));
      await pumpEventQueue();
      expect(pictures, [7]);
      expect(asked.pauses, hasLength(2), reason: 'paused after a picture');
      expect(asked.answers, hasLength(3));
      await subscription.cancel();
    });

    test('asks no more once a picture came as a change', () async {
      final asked = _Asked();
      final changes = StreamController<Uint8List>();
      final pictures = <int>[];
      final subscription = WebRtcScreenShareSources.thumbnailsOf(
        current: null,
        changes: changes.stream,
        ask: asked.ask,
        pause: asked.pause,
      ).listen((picture) => pictures.add(picture.single));
      await pumpEventQueue();
      changes.add(Uint8List.fromList([5]));
      asked.answers.single.complete(Uint8List(0));
      await pumpEventQueue();
      expect(pictures, [5]);
      expect(asked.pauses, isEmpty);
      await subscription.cancel();
    });

    test('asks no more once cancelled, also in a pause', () async {
      final asked = _Asked();
      final subscription = WebRtcScreenShareSources.thumbnailsOf(
        current: null,
        changes: const Stream.empty(),
        ask: asked.ask,
        pause: asked.pause,
      ).listen((_) {});
      await pumpEventQueue();
      asked.answers.single.complete(null);
      await pumpEventQueue();
      await subscription.cancel();
      asked.pauses.single.complete();
      await pumpEventQueue();
      expect(asked.answers, hasLength(1));
    });

    test('asks no more of a source that is gone', () async {
      final asked = _Asked();
      final subscription = WebRtcScreenShareSources.thumbnailsOf(
        current: null,
        changes: const Stream.empty(),
        ask: asked.ask,
        pause: asked.pause,
      ).listen((_) {});
      await pumpEventQueue();
      asked.answers.single.completeError(StateError('gone'));
      await pumpEventQueue();
      expect(asked.pauses, isEmpty);
      expect(asked.answers, hasLength(1));
      await subscription.cancel();
    });
  });

  group('a thumbnail taken by the plugin', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('FlutterWebRTC.Method');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    void answer(Object? Function(MethodCall call) thumbnail) {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'getDesktopSourceThumbnail') return null;
        return thumbnail(call);
      });
    }

    test('is the picture the plugin took of that source', () async {
      final asked = <Object?>[];
      answer((call) {
        asked.add(call.arguments);
        return Uint8List.fromList([4, 2]);
      });
      expect(await WebRtcScreenShareSources.takeThumbnail('7'), [4, 2]);
      expect(asked, [
        {
          'sourceId': '7',
          'thumbnailSize': {'width': 320, 'height': 180},
        },
      ]);
    });

    test('is nothing when the capture found nothing', () async {
      answer((_) => Uint8List(0));
      expect(await WebRtcScreenShareSources.takeThumbnail('7'), isEmpty);
    });

    test('fails once the plugin no longer knows the source', () async {
      answer((_) => throw PlatformException(code: 'Bad Arguments'));
      await expectLater(
        WebRtcScreenShareSources.takeThumbnail('7'),
        throwsA(isA<PlatformException>()),
      );
    });
  });

  group('platform', () {
    test('Wayland leaves asking to the portal, X11 to the app', () {
      ScreenSharePicker on(
        Map<String, String> environment, {
        bool linux = true,
        bool portal = true,
      }) => ScreenSharePlatform.detect(
        linux: linux,
        environment: environment,
        portal: portal,
      ).picker;

      expect(
        on({'XDG_SESSION_TYPE': 'wayland', 'WAYLAND_DISPLAY': 'wayland-1'}),
        ScreenSharePicker.system,
      );
      expect(
        on({'XDG_SESSION_TYPE': 'x11', 'DISPLAY': ':0'}),
        ScreenSharePicker.app,
      );
      expect(on({'XDG_SESSION_TYPE': 'wayland'}), ScreenSharePicker.app);
      expect(
        on({'WAYLAND_DISPLAY': 'wayland-1', 'DISPLAY': ':0'}),
        ScreenSharePicker.app,
      );
      expect(
        on({
          'XDG_SESSION_TYPE': 'wayland',
          'WAYLAND_DISPLAY': 'w',
        }, linux: false),
        ScreenSharePicker.unsupported,
      );
    });

    test('Wayland shares nothing with a library that opens no shares', () {
      ScreenSharePicker without(Map<String, String> environment) =>
          ScreenSharePlatform.detect(
            linux: true,
            environment: environment,
            portal: false,
          ).picker;

      expect(
        without({'XDG_SESSION_TYPE': 'wayland', 'WAYLAND_DISPLAY': 'w'}),
        ScreenSharePicker.unsupported,
      );
      expect(
        without({'XDG_SESSION_TYPE': 'x11', 'DISPLAY': ':0'}),
        ScreenSharePicker.app,
      );
    });

    test('macOS leaves asking to the system, and shares no system audio', () {
      final platform = ScreenSharePlatform.detect(
        linux: false,
        macos: true,
        environment: const {},
        portal: false,
      );
      expect(platform.picker, ScreenSharePicker.system);
      expect(platform.systemAudio, isFalse);
      expect(platform.supported, isTrue);
    });

    test('Windows asks in the app, and shares what the system plays', () {
      final platform = ScreenSharePlatform.detect(
        linux: false,
        windows: true,
        environment: const {},
        portal: false,
      );
      expect(platform.picker, ScreenSharePicker.app);
      expect(platform.systemAudio, isTrue);
      expect(platform.supported, isTrue);
    });

    test('Linux shares no system audio', () {
      for (final type in ['x11', 'wayland']) {
        final platform = ScreenSharePlatform.detect(
          linux: true,
          environment: {'XDG_SESSION_TYPE': type, 'WAYLAND_DISPLAY': 'w'},
          portal: true,
        );
        expect(platform.systemAudio, isFalse);
        expect(platform.supported, isTrue);
      }
    });
  });
}

CallTileId _idOf(String userId) => CallTileId.of(peerMedia(userId: userId));

const _onePixelPng = [
  0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, //
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4, 0x89, 0x00, 0x00, 0x00,
  0x0d, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0xf0,
  0x1f, 0x00, 0x05, 0x00, 0x01, 0xff, 0x89, 0x99, 0x3d, 0x1d, 0x00, 0x00,
  0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
];

/// Answers of a source that shows nothing until told, and pauses that
/// end when the test says.
final class _Asked {
  final answers = <Completer<Uint8List?>>[];
  final pauses = <Completer<void>>[];

  Future<Uint8List?> ask() {
    final answer = Completer<Uint8List?>();
    answers.add(answer);
    return answer.future;
  }

  Future<void> pause() {
    final pause = Completer<void>();
    pauses.add(pause);
    return pause.future;
  }
}
