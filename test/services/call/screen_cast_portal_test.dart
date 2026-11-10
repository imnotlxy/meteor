import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/call/screen_cast_portal.dart';

class _FakeLibrary implements ScreenCastLibrary {
  _FakeLibrary({this.available = true});

  final bool available;
  final ports = <int, SendPort>{};
  final cursors = <int, bool>{};
  final closed = <int>[];
  var _next = 0;

  @override
  int open(SendPort port, {required bool showCursor}) {
    if (!available) return 0;
    final share = ++_next;
    ports[share] = port;
    cursors[share] = showCursor;
    return share;
  }

  @override
  void close(int share) => closed.add(share);

  void post(int share, int outcome) => ports[share]!.send(share * 8 + outcome);
}

/// Lets the port deliver what was posted to it.
Future<void> _delivered() => Future<void>.delayed(Duration.zero);

void main() {
  test('the test runner links no library', () {
    expect(NativeScreenCastPortal.native, isNull);
  });

  test('opens nothing where the library shares no screens', () {
    final portal = NativeScreenCastPortal(_FakeLibrary(available: false));

    expect(portal.open(), isNull);
  });

  test('lists a ready share under its own source id', () async {
    final library = _FakeLibrary();
    final portal = NativeScreenCastPortal(library);
    portal.open();
    final share = portal.open(showCursor: false)!;

    expect(share.sourceId, 'meteor-screencast-2');
    expect(library.cursors[2], isFalse);
    library.post(2, 1);
    expect(await share.picked, ScreenCastPick.ready);
  });

  test('ends a ready share when the library says it ended', () async {
    final library = _FakeLibrary();
    final share = NativeScreenCastPortal(library).open()!;
    var ended = false;
    share.ended.then((_) => ended = true);

    library.post(1, 1);
    await _delivered();
    expect(ended, isFalse);
    library.post(1, 4);
    await _delivered();
    expect(ended, isTrue);
    expect(await share.picked, ScreenCastPick.ready);
    expect(library.closed, isEmpty);
  });

  test('a share said to have ended before it was ready failed', () async {
    final library = _FakeLibrary();
    final share = NativeScreenCastPortal(library).open()!;

    library.post(1, 4);
    expect(await share.picked, ScreenCastPick.failed);
    await share.ended;
  });

  test('tells cancelled and failed apart, and ends either', () async {
    final library = _FakeLibrary();
    final portal = NativeScreenCastPortal(library);
    final cancelled = portal.open()!;
    final failed = portal.open()!;

    library.post(1, 2);
    library.post(2, 3);
    expect(await cancelled.picked, ScreenCastPick.cancelled);
    expect(await failed.picked, ScreenCastPick.failed);
    await cancelled.ended;
    await failed.ended;
  });

  test('ignores what is posted for another share', () async {
    final library = _FakeLibrary();
    final share = NativeScreenCastPortal(library).open()!;
    var picked = false;
    share.picked.then((_) => picked = true);

    library.ports[1]!.send(2 * 8 + 1);
    await _delivered();
    expect(picked, isFalse);
  });

  test('closing a share still asked about cancels it once', () async {
    final library = _FakeLibrary();
    final share = NativeScreenCastPortal(library).open()!;

    share.close();
    share.close();
    expect(library.closed, [1]);
    expect(await share.picked, ScreenCastPick.cancelled);
    await share.ended;
    library.post(1, 1);
    await _delivered();
    expect(await share.picked, ScreenCastPick.cancelled);
  });

  test('closing a ready share ends it', () async {
    final library = _FakeLibrary();
    final share = NativeScreenCastPortal(library).open()!;
    library.post(1, 1);
    expect(await share.picked, ScreenCastPick.ready);

    share.close();
    await share.ended;
    expect(library.closed, [1]);
  });

  test('a share that ended needs no closing', () async {
    final library = _FakeLibrary();
    final share = NativeScreenCastPortal(library).open()!;
    library.post(1, 2);
    await share.ended;

    share.close();
    expect(library.closed, isEmpty);
  });
}
