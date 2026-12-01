// Timeline frame-timing scenarios for `flutter drive --profile`; see
// tool/perf/README.md. Each scenario is recorded with `traceAction` under its
// own report key, and tool/perf/perf_driver.dart turns the traces into
// timeline summaries.
//
// Needs the rooms from tool/perf/seed.py; their ids, the homeserver and the
// accounts come from the perf.json it writes (`--dart-define-from-file`).
import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart' show Icons;
import 'package:meteor/main.dart' as app;
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/pages/chat_room/media/message_media.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/widgets/message_image_preview.dart';

import 'perf_app.dart';

/// Comma-separated scenario keys to trace, `none` to only start the app, or
/// empty for all of them.
const _scenarios = String.fromEnvironment('PERF_SCENARIOS');

bool _enabled(String key) =>
    _scenarios.isEmpty || _scenarios.split(',').contains(key);

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('timeline perf', (tester) async {
    final metrics = <String, Object>{};
    await prepareDataDirectory();
    unawaited(app.main());
    await wait(500);
    await resizeWindow(windowWidth, windowHeight);
    if (perfDataMode == 'login') {
      await waitFor(find.byType(LoginPage), what: 'the login page');
      await Hub.login(
        homeserverUrl: perfHomeserver,
        username: perfUser,
        password: perfPassword,
      );
    }
    await waitForRoomList();
    // Lets the first sync after startup settle before anything is traced.
    await wait(3000);

    Future<void> trace(String key, Future<void> Function() action) async {
      if (!_enabled(key)) {
        return;
      }
      await binding.traceAction(
        action,
        reportKey: key,
        streams: const ['Dart', 'Embedder', 'GC'],
      );
    }

    ScrollPosition position() =>
        tester.state<ScrollableState>(chatScrollable()).position;

    Future<void> waitInteractive() async {
      while (true) {
        if (chatScrollable().evaluate().isNotEmpty) {
          final current = position();
          if (current.hasContentDimensions && current.maxScrollExtent > 0) {
            return;
          }
        }
        await wait(1);
      }
    }

    /// Returns the milliseconds from the tap until the timeline scrolls.
    Future<int> openRoom(String name) async {
      await revealRoom(name);
      final watch = Stopwatch()..start();
      await tester.tap(roomTile(name).first, warnIfMissed: false);
      await waitInteractive();
      return watch.elapsedMilliseconds;
    }

    if (_scenarios == 'none') {
      // Opening each room once leaves the event cache like a returning
      // user's, which is the state the snapshot should capture.
      if (perfDataMode == 'login') {
        for (final name in [mixedRoom, textRoom, mediaRoom]) {
          await openRoom(name);
          await wait(2000);
        }
      }
      return;
    }

    final remote = RemoteSender();
    await remote.login();

    /// Drags at a constant speed, one pointer move per frame.
    Future<void> uniformDrag(double pixelsPerSecond, int milliseconds) async {
      final gesture = await tester.startGesture(
        tester.getCenter(chatScrollable()),
      );
      final watch = Stopwatch()..start();
      var last = 0;
      await gesture.moveBy(const Offset(0, 20));
      while (watch.elapsedMilliseconds < milliseconds) {
        await SchedulerBinding.instance.endOfFrame;
        final now = watch.elapsedMicroseconds;
        await gesture.moveBy(Offset(0, pixelsPerSecond * (now - last) / 1e6));
        last = now;
      }
      await gesture.up();
      await wait(800);
    }

    Future<void> flings(int count, {required bool older}) async {
      for (var i = 0; i < count; i++) {
        await tester.fling(
          chatScrollable(),
          Offset(0, older ? 500 : -500),
          4000,
          warnIfMissed: false,
        );
        await wait(1100);
      }
    }

    /// The middle of an image message well inside the list, scrolling to
    /// older messages until there is one.
    Future<Offset> imageInView() async {
      while (true) {
        // A tap on a list that still moves only stops it.
        while (position().isScrollingNotifier.value) {
          await wait(50);
        }
        final list = tester.getRect(chatScrollable()).deflate(48);
        final pictures = find.descendant(
          of: find.byWidgetPredicate(
            (widget) =>
                widget is ImageMessageContent && !widget.message.isSticker,
          ),
          matching: find.byType(MessageImagePreview),
        );
        for (final picture in pictures.evaluate()) {
          final box = picture.renderObject! as RenderBox;
          final middle = box.localToGlobal(box.size.center(Offset.zero));
          if (list.contains(middle)) {
            return middle;
          }
        }
        await tester.drag(
          chatScrollable(),
          const Offset(0, 200),
          warnIfMissed: false,
        );
        await wait(300);
      }
    }

    List<String> newestEventIds(int count, {bool own = false}) {
      final messages =
          NativeTimeline(perfMixedRoomId).readMessages() ?? const [];
      return [
        for (final message in messages.reversed)
          if (message.eventId case final eventId?
              when !message.isDeleted &&
                  !message.isSystem &&
                  (!own || message.isMe))
            eventId,
      ].take(count).toList();
    }

    await revealRoom(mixedRoom);

    await trace('open_room', () async {
      final watch = Stopwatch()..start();
      int? firstFrame;
      await tester.tap(roomTile(mixedRoom).first, warnIfMissed: false);
      void probe(Duration _) {
        if (find.byType(ChatRoomPage).evaluate().isNotEmpty) {
          firstFrame = watch.elapsedMilliseconds;
        } else {
          SchedulerBinding.instance.addPostFrameCallback(probe);
        }
      }

      SchedulerBinding.instance.addPostFrameCallback(probe);
      await waitInteractive();
      metrics['open_interactive_ms'] = watch.elapsedMilliseconds;
      metrics['open_first_frame_ms'] = firstFrame ?? -1;
      await wait(2500);
    });
    if (!_enabled('open_room')) {
      await openRoom(mixedRoom);
      await wait(2500);
    }

    await trace('scroll_mixed', () => uniformDrag(1200, 8000));
    position().jumpTo(0);
    await wait(1500);
    await trace('fling_mixed', () async {
      await flings(6, older: true);
      await flings(6, older: false);
    });

    position().jumpTo(0);
    await wait(1500);
    final messagesBefore =
        NativeTimeline(perfMixedRoomId).readMessages()?.length ?? 0;
    await trace('paginate', () async {
      final watch = Stopwatch()..start();
      while (watch.elapsedMilliseconds < 25000) {
        await tester.fling(
          chatScrollable(),
          const Offset(0, 700),
          6000,
          warnIfMissed: false,
        );
        await wait(700);
      }
    });
    metrics['paginate_messages_before'] = messagesBefore;
    metrics['paginate_messages_after'] =
        NativeTimeline(perfMixedRoomId).readMessages()?.length ?? 0;

    // Not a traced scenario: the synchronous snapshot read is timed
    // directly, with a fresh decode cache (cold) and a filled one (warm).
    if (_enabled('snapshot')) {
      final cold = <int>[];
      final warm = <int>[];
      for (var i = 0; i < 10; i++) {
        final timeline = NativeTimeline(perfMixedRoomId);
        var watch = Stopwatch()..start();
        metrics['snapshot_length'] = timeline.readMessages()?.length ?? 0;
        cold.add(watch.elapsedMicroseconds);
        for (var j = 0; j < 5; j++) {
          watch = Stopwatch()..start();
          timeline.readMessages();
          warm.add(watch.elapsedMicroseconds);
        }
        timeline.dispose();
      }
      metrics['snapshot_cold_us'] = cold;
      metrics['snapshot_warm_us'] = warm;
    }

    position().jumpTo(0);
    await wait(2000);
    await trace('incoming_burst', () async {
      for (var i = 0; i < 60; i++) {
        unawaited(remote.sendText(perfMixedRoomId, 'burst message $i'));
        await wait(66);
      }
      await wait(3000);
    });

    final reactionTargets = newestEventIds(5);
    await trace('reactions', () async {
      // The second pass removes the reactions the first one added.
      for (var pass = 0; pass < 2; pass++) {
        for (final eventId in reactionTargets) {
          unawaited(
            Hub.toggleReaction(
              roomId: perfMixedRoomId,
              eventId: eventId,
              key: '🦄',
            ),
          );
          await wait(400);
        }
      }
      await wait(1500);
    });

    if (_enabled('delete')) {
      for (var i = 0; i < 6; i++) {
        await Hub.sendMessage(
          roomId: perfMixedRoomId,
          body: 'to be deleted $i',
        );
        await wait(150);
      }
      await wait(2500);
    }
    final deleteTargets = _enabled('delete')
        ? newestEventIds(6, own: true)
        : const <String>[];
    await trace('delete', () async {
      for (final eventId in deleteTargets) {
        unawaited(Hub.deleteMessage(perfMixedRoomId, eventId));
        await wait(700);
      }
      await wait(2500);
    });

    await openRoom(textRoom);
    await wait(2000);
    await trace('scroll_text', () => uniformDrag(1200, 8000));
    await trace('fling_text', () async {
      await flings(5, older: true);
      await flings(5, older: false);
    });
    await openRoom(mediaRoom);
    await wait(2000);
    await trace('scroll_media', () => uniformDrag(1200, 8000));
    await trace('fling_media', () async {
      await flings(5, older: true);
      await flings(5, older: false);
    });
    await trace('open_image', () async {
      for (var i = 0; i < 6; i++) {
        await tester.tapAt(await imageInView());
        await waitFor(find.byType(ImageGalleryPage), what: 'the gallery');
        await wait(900);
        await tester.tap(find.byIcon(Icons.arrow_back).hitTestable().last);
        await wait(900);
      }
    });

    await trace('switch_rooms', () async {
      final opens = <int>[];
      for (final name in [
        mixedRoom,
        textRoom,
        mediaRoom,
        mixedRoom,
        textRoom,
        mediaRoom,
        mixedRoom,
      ]) {
        opens.add(await openRoom(name));
        await wait(1200);
      }
      metrics['switch_interactive_ms'] = opens;
    });

    // Crosses the single/two-pane breakpoint in both directions.
    await trace('resize', () async {
      for (final width in [
        for (var w = windowWidth; w >= 600; w -= 40) w,
        for (var w = 600; w <= windowWidth; w += 40) w,
      ]) {
        await resizeWindow(width, windowHeight);
        await wait(100);
      }
      await wait(1000);
    });

    binding.reportData = {...?binding.reportData, 'metrics': metrics};
  });
}
