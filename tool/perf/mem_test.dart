// Memory soak scenarios for `flutter drive --profile` on Linux; see
// "Memory" in tool/perf/README.md. A scenario repeats one interaction
// MEM_N times and samples the process's memory every MEM_EVERY iterations;
// tool/perf/perf_driver.dart writes the samples to metrics.json.
//
// Needs the rooms from `tool/perf/seed.py --mem-rooms`.
import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart' hide Size;
import 'package:meteor/main.dart' as app;
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_details_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/pages/video_player_page.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/message_image_preview.dart';
import 'package:vm_service/vm_service.dart' as vm;
import 'package:vm_service/vm_service_io.dart';

import 'perf_app.dart';

const _scenario = String.fromEnvironment('MEM_SCENARIO');

/// Iterations and sample interval per scenario, used unless MEM_N and
/// MEM_EVERY are given. Each run takes at most about ten minutes, so it ends
/// well before tool/perf/perf_driver.dart gives up after twenty.
const _defaults = <String, ({int iterations, int every})>{
  'idle': (iterations: 100, every: 10),
  'enter_exit': (iterations: 200, every: 25),
  'enter_exit_two_pane': (iterations: 200, every: 25),
  'cycle': (iterations: 40, every: 5),
  'incoming': (iterations: 200, every: 25),
  'paginate': (iterations: 8, every: 1),
  'scroll': (iterations: 80, every: 10),
  'gallery': (iterations: 160, every: 20),
  'video': (iterations: 120, every: 15),
  'voice': (iterations: 200, every: 25),
  'pages': (iterations: 200, every: 25),
  'panes': (iterations: 200, every: 25),
  'relogin': (iterations: 40, every: 1),
};
final _scenarioDefaults =
    _defaults[_scenario] ??
    (throw ArgumentError.value(_scenario, 'MEM_SCENARIO'));
final _iterations = const bool.hasEnvironment('MEM_N')
    ? const int.fromEnvironment('MEM_N')
    : _scenarioDefaults.iterations;
final _every = const bool.hasEnvironment('MEM_EVERY')
    ? const int.fromEnvironment('MEM_EVERY')
    : _scenarioDefaults.every;

final _memRooms = [
  for (var i = 1; i <= 24; i++) 'Mem room ${i.toString().padLeft(2, '0')}',
];

final class _Mallinfo2 extends Struct {
  @Size()
  external int arena;
  @Size()
  external int ordblks;
  @Size()
  external int smblks;
  @Size()
  external int hblks;
  @Size()
  external int hblkhd;
  @Size()
  external int usmblks;
  @Size()
  external int fsmblks;
  @Size()
  external int uordblks;
  @Size()
  external int fordblks;
  @Size()
  external int keepcost;
}

final _libc = DynamicLibrary.process();
final _mallinfo2 = _libc
    .lookupFunction<_Mallinfo2 Function(), _Mallinfo2 Function()>('mallinfo2');
final _mallocTrim = _libc
    .lookupFunction<Int32 Function(Size), int Function(int)>('malloc_trim');

/// The heap counters of a hub built with the `memdebug` cargo feature, or
/// null for a normal build.
final class _HubHeaps {
  _HubHeaps._(this.rust, this.sqlite);

  final int Function() rust;
  final int Function() sqlite;

  static _HubHeaps? open() {
    // Already loaded by the app; the soname finds it again.
    final library = DynamicLibrary.open('libhub.so');
    if (!library.providesSymbol('meteor_debug_rust_heap_bytes')) {
      return null;
    }
    return _HubHeaps._(
      library.lookupFunction<Int64 Function(), int Function()>(
        'meteor_debug_rust_heap_bytes',
      ),
      library.lookupFunction<Int64 Function(), int Function()>(
        'meteor_debug_sqlite_heap_bytes',
      ),
    );
  }
}

class _Sampler {
  _Sampler(this._service, this._isolateId, this._hubHeaps);

  final vm.VmService _service;
  final String _isolateId;
  final _HubHeaps? _hubHeaps;

  /// A few numbers per sample, so keeping them in the heap does not show up
  /// as growth.
  final samples = <Map<String, Object?>>[];

  static Future<_Sampler> connect() async {
    final info = await developer.Service.getInfo();
    final service = await vmServiceConnectUri(
      info.serverWebSocketUri!.toString(),
    );
    final hubHeaps = _HubHeaps.open();
    if (hubHeaps == null) {
      stdout.writeln(
        'hub was built without the memdebug feature; '
        'the Rust and SQLite heaps are not sampled',
      );
    }
    return _Sampler(
      service,
      developer.Service.getIsolateId(Isolate.current)!,
      hubHeaps,
    );
  }

  static Map<String, int> _procStatus() {
    final values = <String, int>{};
    for (final line in File('/proc/self/status').readAsLinesSync()) {
      final match = RegExp(r'^(VmRSS|Threads):\s+(\d+)').firstMatch(line);
      if (match != null) {
        values[match[1]!] = int.parse(match[2]!);
      }
    }
    return values;
  }

  Future<void> sample(int iteration, {String? phase}) async {
    // Lets animations, image decodes and the sync triggered by the last
    // interaction finish.
    await wait(1500);
    await SchedulerBinding.instance.endOfFrame;
    // The second collection also frees what finalizers released during the
    // first one, such as native buffers held by Dart objects.
    await _service.getAllocationProfile(_isolateId, gc: true);
    await wait(300);
    final memory = (await _service.getAllocationProfile(
      _isolateId,
      gc: true,
    )).memoryUsage;
    // Returns freed pages to the system, so RSS follows what is in use.
    _mallocTrim(0);
    final malloc = _mallinfo2();
    final status = _procStatus();
    final sample = <String, Object?>{
      'i': iteration,
      'phase': ?phase,
      'dartHeap': memory?.heapUsage,
      'dartExternal': memory?.externalUsage,
      'imageCache': PaintingBinding.instance.imageCache.currentSizeBytes,
      'malloc': malloc.uordblks + malloc.hblkhd,
      'rust': _hubHeaps?.rust(),
      'sqlite': _hubHeaps?.sqlite(),
      'rss': status['VmRSS']! * 1024,
      'threads': status['Threads'],
    };
    samples.add(sample);
    // Also in the log, so a run that fails halfway still has its samples.
    stdout.writeln('MEMSAMPLE ${jsonEncode(sample)}');
  }
}

Finder _typeNamed(String name) =>
    find.byWidgetPredicate((widget) => widget.runtimeType.toString() == name);

List<InkWell> _inkWellsUnder(Element root) {
  final found = <InkWell>[];
  void visit(Element element) {
    if (element.widget case final InkWell inkWell) {
      found.add(inkWell);
    }
    element.visitChildren(visit);
  }

  root.visitChildren(visit);
  return found;
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('memory $_scenario', (tester) async {
    await prepareDataDirectory();
    unawaited(app.main());
    await wait(500);
    await resizeWindow(windowWidth, windowHeight);
    await waitForRoomList();
    // Lets the first sync after startup settle before the first sample.
    await wait(4000);
    final sampler = await _Sampler.connect();

    ScrollPosition position() =>
        tester.state<ScrollableState>(chatScrollable()).position;

    Future<void> waitInteractive() => waitUntil(() {
      if (chatScrollable().evaluate().isEmpty) {
        return false;
      }
      final current = position();
      return current.hasContentDimensions && current.maxScrollExtent > 0;
    }, what: 'an interactive timeline');

    Future<void> openRoom(String name) async {
      await revealRoom(name);
      await tester.tap(roomTile(name).first, warnIfMissed: false);
      await waitInteractive();
    }

    Future<void> popTop() async {
      await tester
          .state<NavigatorState>(find.byType(Navigator).last)
          .maybePop();
      await wait(450);
    }

    Future<void> fling({required bool older}) => tester.fling(
      chatScrollable(),
      Offset(0, older ? 700 : -700),
      6000,
      warnIfMissed: false,
    );

    Future<void> flingOlderFor(int milliseconds) async {
      final watch = Stopwatch()..start();
      while (watch.elapsedMilliseconds < milliseconds) {
        await fling(older: true);
        await wait(500);
      }
    }

    /// Scrolls toward older messages until [finder] has a match.
    Future<void> scrollTo(Finder finder) async {
      for (var i = 0; i < 40 && finder.evaluate().isEmpty; i++) {
        await tester.fling(
          chatScrollable(),
          const Offset(0, 500),
          3000,
          warnIfMissed: false,
        );
        await wait(500);
      }
    }

    /// Opens enough small rooms that the hub drops the timelines it keeps
    /// for recently opened rooms, including the big ones.
    Future<void> evictTimelines() async {
      for (final name in _memRooms.take(11)) {
        await openRoom(name);
        await wait(300);
      }
    }

    Future<void> sampleEvery(int iteration, {String? phase}) async {
      if (iteration % _every == 0) {
        await sampler.sample(iteration, phase: phase);
      }
    }

    // The baseline; in scenarios with phases, it is the only sample without
    // one.
    await sampler.sample(0);
    switch (_scenario) {
      case 'idle':
        for (var i = 1; i <= _iterations; i++) {
          await wait(5000);
          await sampleEvery(i);
        }
      case 'enter_exit':
        // Single pane: the chat page is pushed and popped like on a phone.
        await resizeWindow(600, windowHeight);
        await wait(1000);
        for (var i = 1; i <= _iterations; i++) {
          await openRoom(mixedRoom);
          await wait(500);
          await tester.tap(
            find
                .descendant(
                  of: find.byType(ChatRoomPage),
                  matching: find.byIcon(Icons.arrow_back),
                )
                .first,
          );
          await waitUntil(
            () => find.byType(ChatRoomPage).evaluate().isEmpty,
            what: 'the chat page to close',
          );
          await wait(200);
          await sampleEvery(i);
        }
      case 'enter_exit_two_pane':
        for (var i = 1; i <= _iterations; i++) {
          await openRoom(mixedRoom);
          await wait(400);
          await openRoom(_memRooms.first);
          await wait(400);
          await sampleEvery(i);
        }
      case 'cycle':
        final rooms = [..._memRooms, mixedRoom, textRoom, mediaRoom];
        for (var i = 1; i <= _iterations; i++) {
          for (final name in rooms) {
            await openRoom(name);
            await wait(150);
          }
          await sampleEvery(i);
        }
      case 'incoming':
        final remote = RemoteSender();
        await remote.login();
        await openRoom(mixedRoom);
        await wait(1000);
        for (var i = 1; i <= _iterations; i++) {
          for (var j = 0; j < 20; j++) {
            unawaited(
              remote.sendText(
                perfMixedRoomId,
                'incoming $i.$j ${'lorem ipsum ' * (j % 7)}',
              ),
            );
            await wait(66);
          }
          await sampleEvery(i, phase: 'receiving');
        }
        await evictTimelines();
        await sampler.sample(_iterations + 1, phase: 'after evict');
      case 'paginate':
        for (var i = 1; i <= _iterations; i++) {
          await openRoom(mixedRoom);
          await flingOlderFor(30000);
          await openRoom(textRoom);
          await flingOlderFor(6000);
          await openRoom(mediaRoom);
          await flingOlderFor(8000);
          await sampler.sample(i, phase: 'loaded');
          await evictTimelines();
          await sampler.sample(i, phase: 'after evict');
        }
      case 'scroll':
        await openRoom(mixedRoom);
        await flingOlderFor(30000);
        await sampler.sample(0, phase: 'loaded');
        for (var i = 1; i <= _iterations; i++) {
          for (final older in [true, false]) {
            for (var k = 0; k < 6; k++) {
              await fling(older: older);
              await wait(300);
            }
          }
          await sampleEvery(i, phase: 'scrolling');
        }
      case 'gallery':
        await openRoom(mediaRoom);
        await wait(1500);
        for (var i = 1; i <= _iterations; i++) {
          final images = _typeNamed('_ImageMessageContent');
          final preview = find.descendant(
            of: images.at(i % images.evaluate().length),
            matching: find.byType(MessageImagePreview),
          );
          tester.widget<MessageImagePreview>(preview.first).onTap!();
          await waitFor(_typeNamed('_ImageGalleryPage'), what: 'the gallery');
          await wait(900);
          // Flips through a few neighbours so several full-size images
          // decode.
          for (var k = 0; k < 3; k++) {
            final buttons = _typeNamed('_GalleryPageButton');
            if (buttons.evaluate().isNotEmpty) {
              (tester.widget(buttons.first) as dynamic).onPressed();
            }
            await wait(400);
          }
          await popTop();
          await waitUntil(
            () => _typeNamed('_ImageGalleryPage').evaluate().isEmpty,
            what: 'the gallery to close',
          );
          if (i % 4 == 0) {
            await tester.fling(
              chatScrollable(),
              Offset(0, i % 40 < 20 ? 500 : -500),
              3000,
              warnIfMissed: false,
            );
            await wait(600);
          }
          await sampleEvery(i);
        }
      case 'video':
        await openRoom(mediaRoom);
        await wait(1500);
        for (var i = 1; i <= _iterations; i++) {
          final videos = _typeNamed('_VideoMessageContent');
          await scrollTo(videos);
          _inkWellsUnder(videos.evaluate().first).first.onTap!();
          await waitFor(find.byType(VideoPlayerPage), what: 'the video page');
          await wait(3000);
          await popTop();
          await waitUntil(
            () => find.byType(VideoPlayerPage).evaluate().isEmpty,
            what: 'the video page to close',
          );
          await sampleEvery(i);
        }
      case 'voice':
        await openRoom(mixedRoom);
        await wait(1500);
        for (var i = 1; i <= _iterations; i++) {
          final players = _typeNamed('_MessageAudioPlayer');
          await scrollTo(players);
          void togglePlayback() =>
              _inkWellsUnder(players.evaluate().first)
                  .firstWhere((inkWell) => inkWell.onTap != null)
                  .onTap!();
          togglePlayback();
          await wait(1500);
          togglePlayback();
          await wait(300);
          if (i % 10 == 0) {
            // Leaves and comes back so the player widgets are rebuilt.
            await openRoom(textRoom);
            await openRoom(mixedRoom);
            await wait(800);
          }
          await sampleEvery(i);
        }
      case 'pages':
        await openRoom(mixedRoom);
        await wait(1000);
        final navigator = Navigator.of(
          tester.element(find.byType(ChatRoomPage)),
        );
        for (var i = 1; i <= _iterations; i++) {
          unawaited(
            navigator.push(
              MaterialPageRoute<void>(builder: (_) => const SettingsPage()),
            ),
          );
          await wait(700);
          await popTop();
          unawaited(
            navigator.push(
              MaterialPageRoute<void>(
                builder: (_) => const RoomDetailsPage(
                  roomId: perfMixedRoomId,
                  roomName: mixedRoom,
                ),
              ),
            ),
          );
          await wait(900);
          await popTop();
          await sampleEvery(i);
        }
      case 'panes':
        await openRoom(mixedRoom);
        await wait(1000);
        for (var i = 1; i <= _iterations; i++) {
          await resizeWindow(600, windowHeight);
          await wait(500);
          await resizeWindow(windowWidth, windowHeight);
          await wait(500);
          await sampleEvery(i);
        }
      case 'relogin':
        for (var i = 1; i <= _iterations; i++) {
          await openRoom(mixedRoom);
          await openRoom(mediaRoom);
          await wait(1500);
          await Hub.logout();
          await waitUntil(
            () => find.byType(RoomListPage).evaluate().isEmpty,
            what: 'the logout',
          );
          await wait(1000);
          await sampler.sample(i, phase: 'logged out');
          await Hub.login(
            homeserverUrl: perfHomeserver,
            username: perfUser,
            password: perfPassword,
          );
          await waitForRoomList();
          await wait(4000);
          await sampler.sample(i, phase: 'logged in');
        }
      default:
        throw ArgumentError.value(_scenario, 'MEM_SCENARIO');
    }

    binding.reportData = {
      'metrics': {
        'scenario': _scenario,
        'iterations': _iterations,
        'every': _every,
        'samples': sampler.samples,
      },
    };
  });
}
