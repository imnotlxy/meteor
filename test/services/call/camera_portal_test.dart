import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/call/camera_portal.dart';

class _FakeLibrary implements CameraLibrary {
  _FakeLibrary({this.inSandbox = true});

  final bool inSandbox;
  final ports = <int, SendPort>{};
  final cancelled = <int>[];
  var _next = 0;

  @override
  int ask(SendPort port) {
    if (!inSandbox) return 0;
    ports[++_next] = port;
    return _next;
  }

  @override
  void cancel(int request) => cancelled.add(request);

  final watching = <SendPort>[];
  void Function()? questionAnswered;
  var asking = false;

  @override
  bool whenAnswered(void Function() answered) {
    if (asking) questionAnswered = answered;
    return asking;
  }

  @override
  void watch(SendPort port) => watching.add(port);

  void answer(int request, int access) =>
      ports[request]!.send(request * 8 + access);
}

/// Lets the port deliver what was posted to it.
Future<void> _delivered() => Future<void>.delayed(Duration.zero);

void main() {
  test('the test runner links no library', () {
    expect(NativeCameraPortal.native, isNull);
  });

  test('asks nothing outside a sandbox', () {
    expect(NativeCameraPortal(_FakeLibrary(inSandbox: false)).ask(), isNull);
  });

  test('tells the answers apart', () async {
    final library = _FakeLibrary();
    final portal = NativeCameraPortal(library);
    final allowed = portal.ask()!;
    final denied = portal.ask()!;
    final failed = portal.ask()!;

    library
      ..answer(1, 1)
      ..answer(2, 2)
      ..answer(3, 3);
    expect(await allowed.answered, CameraAccess.allowed);
    expect(await denied.answered, CameraAccess.denied);
    expect(await failed.answered, CameraAccess.failed);
  });

  test('ignores answers to another request', () async {
    final library = _FakeLibrary();
    final portal = NativeCameraPortal(library);
    final first = portal.ask()!;
    portal.ask();
    var answered = false;
    first.answered.then((_) => answered = true);

    library.ports[1]!.send(2 * 8 + 1);
    await _delivered();
    expect(answered, isFalse);
  });

  test('cancelling a request still asked gives it up once, and hears no '
      'answer after', () async {
    final library = _FakeLibrary();
    final request = NativeCameraPortal(library).ask()!;
    var answered = false;
    request.answered.then((_) => answered = true);

    request
      ..cancel()
      ..cancel();
    expect(library.cancelled, [1]);
    library.answer(1, 1);
    await _delivered();
    expect(answered, isFalse);
  });

  test('a request answered needs no cancelling', () async {
    final library = _FakeLibrary();
    final request = NativeCameraPortal(library).ask()!;
    library.answer(1, 2);
    await request.answered;

    request.cancel();
    expect(library.cancelled, isEmpty);
  });

  test('no question is on the screen unless the library says so', () {
    expect(NativeCameraPortal(_FakeLibrary()).questionAnswered, isNull);
  });

  test('a question on the screen is answered when the library says', () async {
    final library = _FakeLibrary()..asking = true;
    final answered = NativeCameraPortal(library).questionAnswered!;
    var done = false;
    answered.then((_) => done = true);
    await _delivered();
    expect(done, isFalse);

    library.questionAnswered!();
    await _delivered();
    expect(done, isTrue);
  });

  test('watches the cameras only while someone listens', () async {
    final library = _FakeLibrary();
    final portal = NativeCameraPortal(library);
    expect(library.watching, isEmpty);

    var changes = 0;
    final listening = portal.changes.listen((_) => changes++);
    library.watching.single.send(0);
    await _delivered();
    expect(changes, 1);

    await listening.cancel();
    library.watching.single.send(0);
    await _delivered();
    expect(changes, 1);
  });

  test('watches again for who listens later', () async {
    final library = _FakeLibrary();
    final portal = NativeCameraPortal(library);
    await portal.changes.listen((_) {}).cancel();

    var changes = 0;
    final listening = portal.changes.listen((_) => changes++);
    expect(library.watching, hasLength(2));
    library.watching.first.send(0);
    await _delivered();
    expect(changes, 0);
    library.watching.last.send(0);
    await _delivered();
    expect(changes, 1);
    await listening.cancel();
  });
}
