import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:livekit_client/livekit_client.dart'
    show VideoTrack, VideoViewFit;
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/pages/call/call_button.dart';
import 'package:meteor/pages/call/call_layer.dart';
import 'package:meteor/pages/call/call_mini_bar.dart';
import 'package:meteor/pages/call/call_page.dart';
import 'package:meteor/pages/call/call_stage_model.dart';
import 'package:meteor/pages/call/call_status.dart';
import 'package:meteor/pages/call/call_video_view.dart';
import 'package:meteor/pages/call/incoming_call.dart';
import 'package:meteor/services/call/call_media_controller.dart';
import 'package:meteor/widgets/motion_reveal.dart';

import 'call_fakes.dart';

const _probe = Key('probe');
const _carol = '@carol:x';
const _dave = '@dave:x';
const _erin = '@erin:x';

/// The call layer over a page whose bottom keeps clear of the system's
/// insets, with motion as [reduced] says.
Future<void> _pumpLayer(
  WidgetTester tester,
  CallHarness harness,
  ValueListenable<bool> reduced, {
  Size size = const Size(400, 800),
  double bottomInset = 0,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.view.padding = FakeViewPadding(bottom: bottomInset);
  addTearDown(tester.view.reset);
  final navigatorKey = GlobalKey<NavigatorState>();
  await tester.pumpWidget(
    MaterialApp(
      navigatorKey: navigatorKey,
      locale: const Locale('en'),
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: appSupportedLocales,
      builder: (context, child) => ValueListenableBuilder(
        valueListenable: reduced,
        builder: (_, isReduced, _) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: isReduced),
          child: CallLayer(
            center: harness.center,
            navigatorKey: navigatorKey,
            pageDepth: ValueNotifier(2),
            child: child!,
          ),
        ),
      ),
      home: Scaffold(
        appBar: AppBar(actions: const [CallButton(roomId: dm)]),
        body: const SafeArea(
          child: Align(
            alignment: Alignment.bottomCenter,
            child: SizedBox(key: _probe, width: 10, height: 10),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

CallMediaState _talking(
  List<String> others, {
  Map<String, VideoTrack> cameras = const {},
}) => mediaState(
  session: callSession(own: OwnCallState.joined, others: others),
  phase: CallMediaPhase.connected,
  participants: [
    for (final other in others)
      peerMedia(userId: other, videoTrack: cameras[other]),
  ],
  sfu: Uri.parse('wss://sfu.example.org'),
);

/// Stands in for the WebRTC renderer of each camera, and keeps count of
/// when one is made, built and released.
class _Renderers {
  final live = <VideoTrack, State>{};
  final created = <VideoTrack, int>{};
  final disposed = <VideoTrack, int>{};
  final builds = <VideoTrack, int>{};

  Widget call(VideoTrack track, VideoViewFit fit) =>
      _Renderer(track: track, renderers: this);

  int buildsOf(Iterable<VideoTrack> tracks) =>
      tracks.fold(0, (sum, track) => sum + (builds[track] ?? 0));
}

class _Renderer extends StatefulWidget {
  const _Renderer({required this.track, required this.renderers});

  final VideoTrack track;
  final _Renderers renderers;

  @override
  State<_Renderer> createState() => _RendererState();
}

class _RendererState extends State<_Renderer> {
  late final VideoTrack _track = widget.track;

  @override
  void initState() {
    super.initState();
    final renderers = widget.renderers;
    renderers.live[_track] = this;
    renderers.created.update(_track, (n) => n + 1, ifAbsent: () => 1);
  }

  @override
  void dispose() {
    final renderers = widget.renderers;
    if (identical(renderers.live[_track], this)) renderers.live.remove(_track);
    renderers.disposed.update(_track, (n) => n + 1, ifAbsent: () => 1);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    widget.renderers.builds.update(
      widget.track,
      (n) => n + 1,
      ifAbsent: () => 1,
    );
    return const SizedBox.expand();
  }
}

Finder _inIncoming(Finder finder) =>
    find.descendant(of: find.byType(IncomingCallView), matching: finder);

double _incomingOpacity(WidgetTester tester) => tester
    .widget<FadeTransition>(_inIncoming(find.byType(FadeTransition)).first)
    .opacity
    .value;

double _incomingScale(WidgetTester tester) => tester
    .widget<ScaleTransition>(_inIncoming(find.byType(ScaleTransition)).first)
    .scale
    .value;

bool _ignored(WidgetTester tester, Finder finder) => tester
    .widgetList<IgnorePointer>(
      find.ancestor(of: finder, matching: find.byType(IgnorePointer)),
    )
    .any((ignore) => ignore.ignoring);

double _probeBottom(WidgetTester tester) =>
    tester.getBottomLeft(find.byKey(_probe)).dy;

/// The height under the page that the bar of the layer takes, with what it
/// keeps clear of below it.
double _dockHeight(WidgetTester tester) => tester
    .getSize(
      find
          .ancestor(
            of: find.byType(MotionReveal),
            matching: find.byType(ColoredBox),
          )
          .first,
    )
    .height;

void main() {
  group('a ringing call', () {
    testWidgets('on a phone fades in as a page whose content grows from '
        '0.96, over a medium step', (tester) async {
      final harness = CallHarness();
      await harness.center.start();
      await _pumpLayer(tester, harness, ValueNotifier(false));

      harness.directory.ring([incoming()]);
      await tester.pump();
      await tester.pump();
      expect(_incomingOpacity(tester), lessThan(0.05));
      expect(_incomingScale(tester), closeTo(0.96, 0.002));

      await tester.pump(const Duration(milliseconds: 60));
      final opacity = _incomingOpacity(tester);
      final scale = _incomingScale(tester);
      expect(opacity, inExclusiveRange(0.2, 0.95));
      expect(scale, inExclusiveRange(0.96, 0.999));
      expect(scale, closeTo(0.96 + 0.04 * opacity, 0.001));
      // The page itself does not shrink, so nothing behind it shows around
      // its content.
      expect(
        tester.getSize(find.byType(IncomingCallView)),
        const Size(400, 800),
      );
      final page = tester.widget<Material>(
        _inIncoming(find.byType(Material)).first,
      );
      expect(
        find.ancestor(
          of: _inIncoming(find.byWidget(page)),
          matching: find.byType(ScaleTransition),
        ),
        findsNothing,
      );

      await tester.pump(Durations.medium1);
      expect(_incomingOpacity(tester), 1);
      expect(_incomingScale(tester), 1);
    });

    testWidgets('in a large window, the scrim fades in and the dialog grows '
        'from 0.96 as it fades in', (tester) async {
      final harness = CallHarness();
      await harness.center.start();
      await _pumpLayer(
        tester,
        harness,
        ValueNotifier(false),
        size: const Size(1280, 800),
      );

      harness.directory.ring([incoming()]);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      final barrier = tester.widget<FadeTransition>(
        find
            .ancestor(
              of: _inIncoming(find.byType(ModalBarrier)),
              matching: find.byType(FadeTransition),
            )
            .first,
      );
      expect(barrier.opacity.value, inExclusiveRange(0.2, 0.95));
      final dialog = find
          .ancestor(
            of: find.text('Answer'),
            matching: find.byType(ScaleTransition),
          )
          .first;
      final scale = tester.widget<ScaleTransition>(dialog).scale.value;
      expect(scale, inExclusiveRange(0.96, 0.999));
      expect(
        find.ancestor(
          of: _inIncoming(find.byType(ModalBarrier)),
          matching: find.byType(ScaleTransition),
        ),
        findsNothing,
      );
      final growing = tester.getRect(find.text('Answer')).width;

      await tester.pump(Durations.medium1);
      expect(barrier.opacity.value, 1);
      final grown = tester.getRect(find.text('Answer')).width;
      expect(growing, closeTo(grown * scale, 0.01));
    });

    testWidgets('that stops ringing fades out a step faster, out of reach of '
        'pointers and the keyboard', (tester) async {
      final harness = CallHarness();
      await harness.center.start();
      await _pumpLayer(
        tester,
        harness,
        ValueNotifier(false),
        size: const Size(1280, 800),
      );
      harness.directory.ring([incoming()]);
      await tester.pump();
      await tester.pump();
      await tester.pump(Durations.medium2);
      expect(_incomingOpacity(tester), 1);

      // Answered elsewhere, hung up or timed out: it no longer rings.
      harness.directory.ring([]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(_incomingOpacity(tester), inExclusiveRange(0.05, 0.95));
      expect(_ignored(tester, find.text('Answer')), isTrue);
      await tester.tap(find.text('Answer'), warnIfMissed: false);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(harness.log.where((line) => line.startsWith('join')), isEmpty);

      await tester.pump(Durations.short3);
      expect(find.byType(IncomingCallView), findsNothing);
      expect(harness.log.where((line) => line.startsWith('join')), isEmpty);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('answered, gives way to the call page at once', (tester) async {
      final harness = CallHarness();
      await harness.center.start();
      await _pumpLayer(tester, harness, ValueNotifier(false));
      harness.directory.ring([incoming()]);
      await tester.pump();
      await tester.pump();
      await tester.pump(Durations.medium2);

      await tester.tap(find.text('Answer'));
      await tester.pump();
      await tester.pump();
      expect(harness.log, contains('join $dm audio mic=true camera=false'));
      expect(find.byType(CallPage), findsOneWidget);
      expect(find.byType(IncomingCallView), findsOneWidget);
      expect(_ignored(tester, find.text('Answer')), isTrue);
      await tester.tap(find.text('Answer'), warnIfMissed: false);
      expect(
        harness.log.where((line) => line.startsWith('join')),
        hasLength(1),
      );

      await tester.pump(Durations.short3);
      await tester.pump(Durations.short3);
      expect(find.byType(IncomingCallView), findsNothing);
      expect(find.byType(CallPage), findsOneWidget);
    });

    testWidgets('comes and goes at once under reduced motion, also when '
        'motion is reduced on its way', (tester) async {
      final harness = CallHarness();
      await harness.center.start();
      final reduced = ValueNotifier(true);
      await _pumpLayer(tester, harness, reduced);

      harness.directory.ring([incoming()]);
      await tester.pump();
      await tester.pump();
      expect(_incomingOpacity(tester), 1);
      expect(_incomingScale(tester), 1);
      harness.directory.ring([]);
      await tester.pump();
      await tester.pump();
      expect(find.byType(IncomingCallView), findsNothing);

      reduced.value = false;
      harness.directory.ring([incoming()]);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(_incomingOpacity(tester), lessThan(1));
      reduced.value = true;
      await tester.pump();
      expect(_incomingOpacity(tester), 1);
      expect(_incomingScale(tester), 1);
    });
  });

  group('the call bar', () {
    Future<CallHarness> minimized(
      WidgetTester tester,
      ValueNotifier<bool> reduced,
    ) async {
      final harness = CallHarness();
      await _pumpLayer(tester, harness, reduced, bottomInset: 30);
      await tester.tap(find.byTooltip('Start voice call'));
      await tester.pumpAndSettle();
      harness.media.single.tell(_talking([bob]));
      await tester.pump();
      return harness;
    }

    testWidgets('opens and closes over the bottom of the page, which only '
        'ever moves one way', (tester) async {
      final reduced = ValueNotifier(true);
      await minimized(tester, reduced);
      reduced.value = false;
      await tester.pump();

      await tester.tap(find.byTooltip('Minimize call'));
      // The call page goes first.
      for (
        var frame = 0;
        frame < 60 && find.byType(CallMiniBar).evaluate().isEmpty;
        frame++
      ) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      final opening = [_probeBottom(tester)];
      for (var frame = 0; frame < 30; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
        opening.add(_probeBottom(tester));
      }
      expect(find.byType(CallMiniBar), findsOneWidget);
      final barTop = tester
          .getTopLeft(
            find.ancestor(
              of: find.byType(CallMiniBar),
              matching: find.byType(MotionReveal),
            ),
          )
          .dy;
      expect(opening.last, barTop);
      expect(opening.first, 800 - 30);
      for (var i = 1; i < opening.length; i++) {
        expect(opening[i], lessThanOrEqualTo(opening[i - 1]), reason: '$i');
      }
      expect(
        opening.where((y) => y < 800 - 30 && y > barTop),
        isNotEmpty,
        reason: 'opens over frames',
      );

      final closing = [_probeBottom(tester)];
      await tester.tap(find.byIcon(Icons.call_end));
      await tester.pump();
      closing.add(_probeBottom(tester));
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.byType(CallMiniBar), findsOneWidget);
      expect(_ignored(tester, find.byType(CallMiniBar)), isTrue);
      closing.add(_probeBottom(tester));
      expect(closing.last, inExclusiveRange(barTop, 800 - 30));
      for (var frame = 0; frame < 20; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
        closing.add(_probeBottom(tester));
      }
      for (var i = 1; i < closing.length; i++) {
        expect(closing[i], greaterThanOrEqualTo(closing[i - 1]), reason: '$i');
      }
      expect(closing.last, 800 - 30);
      expect(find.byType(CallMiniBar), findsNothing);
      expect(_dockHeight(tester), 0);
    });

    testWidgets('under reduced motion, comes and goes at once', (tester) async {
      final reduced = ValueNotifier(true);
      await minimized(tester, reduced);
      await tester.tap(find.byTooltip('Minimize call'));
      await tester.pumpAndSettle();
      expect(find.byType(CallMiniBar), findsOneWidget);
      expect(
        _probeBottom(tester),
        tester
            .getTopLeft(
              find.ancestor(
                of: find.byType(CallMiniBar),
                matching: find.byType(MotionReveal),
              ),
            )
            .dy,
      );

      await tester.tap(find.byIcon(Icons.call_end));
      await tester.pump();
      expect(find.byType(CallMiniBar), findsNothing);
      expect(_probeBottom(tester), 800 - 30);
      expect(_dockHeight(tester), 0);
    });

    testWidgets('reducing motion while it closes gives the page its bottom '
        'back at once', (tester) async {
      final reduced = ValueNotifier(true);
      await minimized(tester, reduced);
      await tester.tap(find.byTooltip('Minimize call'));
      await tester.pumpAndSettle();
      reduced.value = false;
      await tester.pump();

      await tester.tap(find.byIcon(Icons.call_end));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.byType(CallMiniBar), findsOneWidget);
      expect(_dockHeight(tester), greaterThan(30));

      reduced.value = true;
      await tester.pump();
      expect(find.byType(CallMiniBar), findsNothing);
      expect(_dockHeight(tester), 0);
      expect(_probeBottom(tester), 800 - 30);
      await tester.pump(Durations.medium2);
      expect(_dockHeight(tester), 0);
      expect(_probeBottom(tester), 800 - 30);
    });

    testWidgets('in the room list slot, opens over a medium step and still '
        'opens the call', (tester) async {
      final harness = CallHarness();
      final reduced = ValueNotifier(true);
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final navigatorKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigatorKey,
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          locale: const Locale('en'),
          builder: (context, child) => ValueListenableBuilder(
            valueListenable: reduced,
            builder: (_, isReduced, _) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(disableAnimations: isReduced),
              child: CallLayer(
                center: harness.center,
                navigatorKey: navigatorKey,
                pageDepth: ValueNotifier(1),
                child: child!,
              ),
            ),
          ),
          home: Scaffold(
            appBar: AppBar(actions: const [CallButton(roomId: dm)]),
            bottomNavigationBar: const CallMiniBarSlot(),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.byTooltip('Start voice call'));
      await tester.pumpAndSettle();
      harness.media.single.tell(_talking([bob]));
      await tester.pump();
      reduced.value = false;
      await tester.pump();

      await tester.tap(find.byTooltip('Minimize call'));
      for (
        var frame = 0;
        frame < 60 && find.byType(CallMiniBar).evaluate().isEmpty;
        frame++
      ) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      final heights = <double>[];
      for (var frame = 0; frame < 25; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
        heights.add(tester.getSize(find.byType(CallMiniBarSlot)).height);
      }
      expect(heights.first, lessThan(heights.last));
      expect(heights.where((h) => h > 0 && h < heights.last), isNotEmpty);

      await tester.tap(find.byType(CallMiniBar));
      await tester.pump();
      expect(harness.center.screenShown, isTrue);
      await tester.pump(Durations.medium4);
      expect(find.byType(CallPage), findsOneWidget);
    });
  });

  group('the grid', () {
    ValueListenable<RoomMemberProfile?> profileOf(String userId) =>
        ValueNotifier(RoomMemberProfile(userId: userId, displayName: userId));

    Future<ValueNotifier<CallMediaState>> pumpGrid(
      WidgetTester tester,
      List<String> others,
      ValueListenable<bool> reduced, {
      Map<String, VideoTrack> cameras = const {},
      _Renderers? renderers,
    }) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final live = ValueNotifier(_talking(others, cameras: cameras));
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          locale: const Locale('en'),
          builder: (context, child) => CallVideoRendering(
            renderer: (renderers ?? _Renderers()).call,
            child: child!,
          ),
          home: ValueListenableBuilder(
            valueListenable: reduced,
            builder: (context, isReduced, _) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(disableAnimations: isReduced),
              child: ValueListenableBuilder(
                valueListenable: live,
                builder: (context, state, _) => CallView(
                  status: const CallStatus(CallStage.inCall),
                  media: state,
                  live: live,
                  profileOf: profileOf,
                  peerName: 'Team',
                  roomName: 'Team',
                  isGroup: true,
                  onMinimize: () {},
                  onOpenChat: () {},
                  onHangUp: () {},
                  onClose: () {},
                  onRetry: () {},
                  onAllowMicrophone: () {},
                  onSetMicrophone: (_) {},
                  onSetCamera: (_) {},
                  onUseDevice: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('call-grid')), findsOneWidget);
      return live;
    }

    Finder tile(String userId) => find.byKey(
      ValueKey(('call-tile', CallTileId.of(peerMedia(userId: userId)))),
    );

    double opacityOf(WidgetTester tester, Finder finder) => tester
        .widget<Opacity>(
          find.ancestor(of: finder, matching: find.byType(Opacity)).first,
        )
        .opacity;

    double scaleOf(WidgetTester tester, Finder finder) => tester
        .widget<Transform>(
          find.ancestor(of: finder, matching: find.byType(Transform)).first,
        )
        .transform
        .entry(0, 0);

    bool rests(WidgetTester tester) => identical(
      tester
          .widget<AnimatedBuilder>(find.byKey(const ValueKey('call-grid')))
          .animation,
      kAlwaysCompleteAnimation,
    );

    testWidgets('someone who comes grows from 0.9 and fades in while the '
        'others move, keeping their tiles', (tester) async {
      final live = await pumpGrid(tester, [bob, _carol], ValueNotifier(false));
      expect(rests(tester), isTrue);
      final carol = tester.element(tile(_carol));
      final carolBefore = tester.getRect(tile(_carol));

      live.value = _talking([bob, _carol, _dave]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      final opacity = opacityOf(tester, tile(_dave));
      expect(opacity, inExclusiveRange(0.2, 0.95));
      expect(scaleOf(tester, tile(_dave)), closeTo(0.9 + 0.1 * opacity, 1e-6));
      expect(tester.element(tile(_carol)), same(carol));
      final carolMoving = tester.getRect(tile(_carol));

      await tester.pump(Durations.medium1);
      expect(rests(tester), isTrue);
      expect(opacityOf(tester, tile(_dave)), 1);
      expect(scaleOf(tester, tile(_dave)), 1);
      final carolAfter = tester.getRect(tile(_carol));
      expect(carolAfter, isNot(carolBefore));
      expect(carolMoving, isNot(carolBefore));
      expect(carolMoving, isNot(carolAfter));
      expect(
        (carolMoving.center - carolBefore.center).distance +
            (carolAfter.center - carolMoving.center).distance,
        closeTo((carolAfter.center - carolBefore.center).distance, 1),
      );
      expect(tester.element(tile(_carol)), same(carol));
      expect(carol.mounted, isTrue);
    });

    testWidgets('someone who leaves fades out where they were, out of reach', (
      tester,
    ) async {
      final live = await pumpGrid(tester, [
        bob,
        _carol,
        _dave,
      ], ValueNotifier(false));
      Rect cellOf() => tester.getRect(
        find
            .ancestor(of: find.text(_carol), matching: find.byType(Transform))
            .first,
      );
      final carolAt = cellOf();
      live.value = _talking([bob, _dave]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text(_carol), findsOneWidget);
      expect(cellOf(), carolAt);
      expect(
        opacityOf(tester, find.text(_carol)),
        inExclusiveRange(0.05, 0.95),
      );
      expect(_ignored(tester, find.text(_carol)), isTrue);
      final cells = tester
          .widget<Stack>(
            find
                .descendant(
                  of: find.byKey(const ValueKey('call-grid')),
                  matching: find.byType(Stack),
                )
                .first,
          )
          .children;
      expect(
        cells.last.key,
        ValueKey(CallTileId.of(peerMedia(userId: _carol))),
        reason: 'what leaves is painted over what moves into its place',
      );
      final carolText = tester.renderObject(find.text(_carol));
      final hits = tester.hitTestOnBinding(tester.getCenter(find.text(_carol)));
      expect(hits.path.where((entry) => entry.target == carolText), isEmpty);
      await tester.pump(Durations.medium1);
      expect(find.text(_carol), findsNothing);
      expect(rests(tester), isTrue);
    });

    final cameras = {
      for (final userId in [bob, _carol, _dave, _erin])
        userId: FakeVideoTrack(userId),
    };

    Future<void> settle(WidgetTester tester) async {
      await tester.pump();
      await tester.pump(Durations.medium1);
      // An animation is done only once past its end, and then lets go.
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump();
      expect(rests(tester), isTrue);
    }

    testWidgets('keeps the renderer of each camera that stays, builds none '
        'of them for the frames of a change, and releases the one that '
        'leaves', (tester) async {
      final renderers = _Renderers();
      final live = await pumpGrid(
        tester,
        [bob, _carol],
        ValueNotifier(false),
        cameras: cameras,
        renderers: renderers,
      );
      final bobRenderer = renderers.live[cameras[bob]]!;
      final carolRenderer = renderers.live[cameras[_carol]]!;

      Future<void> change(List<String> others, List<String> staying) async {
        final kept = {
          for (final userId in staying) userId: renderers.live[cameras[userId]],
        };
        final tracks = [for (final userId in staying) cameras[userId]!];
        live.value = _talking(others, cameras: cameras);
        await tester.pump();
        final built = renderers.buildsOf(tracks);
        for (var frame = 0; frame < 20; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(rests(tester), isTrue);
        expect(
          renderers.buildsOf(tracks),
          built,
          reason: 'the frames of a change and its end only move the tiles',
        );
        for (final MapEntry(key: userId, value: renderer) in kept.entries) {
          expect(renderers.live[cameras[userId]], same(renderer));
        }
      }

      // A third tile moves the others along their row; a fourth breaks the
      // row in two, which moves Dave into the second.
      await change([bob, _carol, _dave], [bob, _carol]);
      final daveRow = tester.getRect(tile(_dave)).top;
      await change([bob, _carol, _dave, _erin], [bob, _carol, _dave]);
      expect(tester.getRect(tile(_dave)).top, isNot(daveRow));
      for (final userId in [bob, _carol, _dave]) {
        expect(renderers.created[cameras[userId]], 1);
        expect(renderers.disposed[cameras[userId]], isNull);
      }

      // Erin, after Dave, takes his place in the order of the tiles.
      final erinRenderer = renderers.live[cameras[_erin]]!;
      live.value = _talking([bob, _carol, _erin], cameras: cameras);
      await tester.pump();
      expect(renderers.live[cameras[_erin]], same(erinRenderer));
      expect(renderers.disposed[cameras[_dave]], 1);
      expect(renderers.live, isNot(contains(cameras[_dave])));
      expect(find.text(_dave), findsOneWidget, reason: 'it fades out');
      await settle(tester);
      expect(find.text(_dave), findsNothing);
      expect(renderers.created[cameras[_dave]], 1);
      expect(renderers.live.keys, {
        cameras[bob],
        cameras[_carol],
        cameras[_erin],
      });
      expect(renderers.live[cameras[bob]], same(bobRenderer));
      expect(renderers.live[cameras[_carol]], same(carolRenderer));
      expect(renderers.live[cameras[_erin]], same(erinRenderer));
      expect(renderers.created[cameras[_erin]], 1);
    });

    Future<void> togglePin(WidgetTester tester, String userId) async {
      await tester.tap(tile(userId), warnIfMissed: false);
      await tester.pump();
    }

    bool pinned(WidgetTester tester) =>
        find.byIcon(Icons.push_pin).evaluate().isNotEmpty;

    testWidgets('someone who comes back while leaving takes their tile up '
        'again from where it got to, once, and in reach', (tester) async {
      final renderers = _Renderers();
      final live = await pumpGrid(
        tester,
        [bob, _carol, _dave],
        ValueNotifier(false),
        cameras: cameras,
        renderers: renderers,
      );
      live.value = _talking([bob, _dave], cameras: cameras);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      final fading = opacityOf(tester, find.text(_carol));
      expect(fading, inExclusiveRange(0, 1));

      live.value = _talking([bob, _carol, _dave], cameras: cameras);
      await tester.pump();
      expect(find.text(_carol), findsOneWidget);
      expect(tile(_carol), findsOneWidget);
      expect(_ignored(tester, tile(_carol)), isFalse);
      expect(opacityOf(tester, tile(_carol)), closeTo(fading, 0.05));
      await settle(tester);
      expect(find.text(_carol), findsOneWidget);
      expect(opacityOf(tester, tile(_carol)), 1);
      expect(renderers.created[cameras[_carol]], 2);
      expect(renderers.disposed[cameras[_carol]], 1);
      expect(renderers.live.keys, {
        cameras[bob],
        cameras[_carol],
        cameras[_dave],
      });

      await togglePin(tester, _carol);
      expect(pinned(tester), isTrue);
    });

    testWidgets('someone who leaves while the spotlight comes and goes is '
        'gone, and the grid after it works', (tester) async {
      final renderers = _Renderers();
      final live = await pumpGrid(
        tester,
        [bob, _carol, _dave],
        ValueNotifier(false),
        cameras: cameras,
        renderers: renderers,
      );
      live.value = _talking([bob, _dave], cameras: cameras);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.text(_carol), findsOneWidget);

      await togglePin(tester, bob);
      expect(pinned(tester), isTrue);
      expect(find.byKey(const ValueKey('call-grid')), findsNothing);
      expect(find.text(_carol), findsNothing);
      await tester.pump(const Duration(milliseconds: 30));
      await togglePin(tester, bob);
      expect(pinned(tester), isFalse);
      expect(find.text(_carol), findsNothing);
      expect(rests(tester), isTrue);

      await tester.pump(Durations.medium1);
      expect(find.text(_carol), findsNothing);
      expect(renderers.live.keys, {cameras[bob], cameras[_dave]});
      expect(renderers.created[cameras[_carol]], 1);
      expect(renderers.disposed[cameras[_carol]], 1);
      await togglePin(tester, _dave);
      expect(pinned(tester), isTrue);
    });

    testWidgets('someone who leaves while the grid has to scroll and fits '
        'again is gone, and the grid after it works', (tester) async {
      final renderers = _Renderers();
      final live = await pumpGrid(
        tester,
        [bob, _carol, _dave, _erin],
        ValueNotifier(false),
        cameras: cameras,
        renderers: renderers,
      );
      live.value = _talking([bob, _dave, _erin], cameras: cameras);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.text(_carol), findsOneWidget);

      // Too small for three tiles of the smallest size.
      tester.view.physicalSize = const Size(360, 400);
      await tester.pump();
      expect(find.byKey(const ValueKey('call-grid-scrolling')), findsOneWidget);
      expect(find.text(_carol), findsNothing);
      await tester.pump(const Duration(milliseconds: 30));

      tester.view.physicalSize = const Size(1280, 720);
      await tester.pump();
      expect(find.byKey(const ValueKey('call-grid')), findsOneWidget);
      expect(find.text(_carol), findsNothing);
      expect(rests(tester), isTrue);
      expect(renderers.live.keys, {
        cameras[bob],
        cameras[_dave],
        cameras[_erin],
      });
      expect(renderers.disposed[cameras[_carol]], 1);
      for (final userId in [bob, _dave, _erin]) {
        expect(_ignored(tester, tile(userId)), isFalse);
        expect(opacityOf(tester, tile(userId)), 1);
      }
      await togglePin(tester, _erin);
      expect(pinned(tester), isTrue);
    });

    testWidgets('under reduced motion, tiles come and go at once', (
      tester,
    ) async {
      final reduced = ValueNotifier(true);
      final live = await pumpGrid(tester, [bob, _carol], reduced);
      live.value = _talking([bob, _carol, _dave]);
      await tester.pump();
      expect(rests(tester), isTrue);
      expect(opacityOf(tester, tile(_dave)), 1);
      live.value = _talking([bob, _dave]);
      await tester.pump();
      expect(find.text(_carol), findsNothing);

      reduced.value = false;
      await tester.pump();
      live.value = _talking([bob, _carol, _dave]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(rests(tester), isFalse);
      reduced.value = true;
      await tester.pump();
      expect(rests(tester), isTrue);
      expect(opacityOf(tester, tile(_carol)), 1);
    });
  });

  group('the banners of a call', () {
    testWidgets('open over a medium step and close a step faster', (
      tester,
    ) async {
      final media = ValueNotifier(_talking([bob]));
      Widget view(bool denied) => MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        locale: const Locale('en'),
        home: CallView(
          status: const CallStatus(CallStage.inCall),
          media: media.value,
          roomName: 'Bob',
          peerName: 'Bob',
          microphoneDenied: denied,
          onMinimize: () {},
          onOpenChat: () {},
          onHangUp: () {},
          onClose: () {},
          onRetry: () {},
          onAllowMicrophone: () {},
          onSetMicrophone: (_) {},
          onSetCamera: (_) {},
          onUseDevice: (_) {},
        ),
      );
      Finder banner() => find.ancestor(
        of: find.text(
          'Meteor may not use the microphone, so nobody hears you.',
        ),
        matching: find.byType(MotionReveal),
      );

      await tester.pumpWidget(view(false));
      await tester.pumpWidget(view(true));
      await tester.pump(const Duration(milliseconds: 60));
      final opening = tester.getSize(banner()).height;
      await tester.pump(Durations.medium1);
      final full = tester.getSize(banner()).height;
      expect(opening, inExclusiveRange(0, full));
      expect(
        tester
            .widget<FadeTransition>(
              find.descendant(
                of: banner(),
                matching: find.byType(FadeTransition),
              ),
            )
            .opacity,
        same(kAlwaysCompleteAnimation),
      );

      await tester.pumpWidget(view(false));
      await tester.pump(const Duration(milliseconds: 60));
      expect(tester.getSize(banner()).height, inExclusiveRange(0, full));
      expect(
        _ignored(
          tester,
          find.text('Meteor may not use the microphone, so nobody hears you.'),
        ),
        isTrue,
      );
      await tester.pump(Durations.short4);
      expect(
        find.text('Meteor may not use the microphone, so nobody hears you.'),
        findsNothing,
      );
    });
  });
}
