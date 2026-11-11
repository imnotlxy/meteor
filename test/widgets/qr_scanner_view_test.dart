import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/native/qr_decoder.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';
import 'package:meteor/widgets/qr_scanner/qr_scanner_view.dart';

class _FakeSession implements QrCameraSession {
  _FakeSession(this.camera);

  final QrCamera camera;
  final _events = StreamController<QrCameraEvent>();
  final _codes = StreamController<ScannedQrCode>.broadcast();
  bool closed = false;

  @override
  int? get textureId => 3;

  @override
  Stream<QrCameraEvent> get events => _events.stream;

  @override
  Stream<ScannedQrCode> get codes => _codes.stream;

  @override
  void close() => closed = true;

  void start([
    QrCameraStarted picture = const QrCameraStarted(Size(640, 480)),
  ]) => _events.add(picture);

  void fail(QrCameraProblem problem, {VoidCallback? openAccessSettings}) =>
      _events.add(
        QrCameraFailed(problem, openAccessSettings: openAccessSettings),
      );

  void see(String text) => _codes.add(
    ScannedQrCode(text: text, bytes: Uint8List.fromList(utf8.encode(text))),
  );
}

class _FakeLookup implements QrCameraLookup {
  _FakeLookup(this._backend);

  final _FakeBackend _backend;
  final _answer = Completer<QrCameraListing>();
  bool released = false;

  @override
  Future<QrCameraListing> get listing => _answer.future;

  void answer(QrCameraListing listing) => _answer.complete(listing);

  @override
  QrCameraSession open(QrCamera camera) {
    if (released) {
      throw StateError('opened ${camera.name} from a released lookup');
    }
    final session = _FakeSession(camera);
    _backend.sessions.add(session);
    return session;
  }

  @override
  void release() => released = true;
}

/// Answers lookups with [listing] at once, or leaves them to the test
/// while it is null, and keeps every session it opened.
class _FakeBackend implements QrCameraBackend {
  _FakeBackend(this.listing);

  QrCameraListing? listing;
  final lookups = <_FakeLookup>[];
  final sessions = <_FakeSession>[];

  int get listings => lookups.length;

  _FakeSession get last => sessions.last;

  @override
  Future<bool> isCameraPresent() async => true;

  Iterable<_FakeSession> get running =>
      sessions.where((session) => !session.closed);

  Iterable<_FakeLookup> get held => lookups.where((lookup) => !lookup.released);

  @override
  QrCameraLookup listCameras() {
    final lookup = _FakeLookup(this);
    lookups.add(lookup);
    if (listing case final listing?) {
      lookup.answer(listing);
    }
    return lookup;
  }
}

void _goToBackground(WidgetTester tester) {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
}

void _comeBack(WidgetTester tester) {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
}

/// Whether the picture is drawn with left and right exchanged.
bool _flipsSideways(WidgetTester tester) {
  final turned = find.ancestor(
    of: find.byType(Texture),
    matching: find.byType(RotatedBox),
  );
  final picture = find.ancestor(of: turned, matching: find.byType(SizedBox));
  final leftEdge = tester
      .renderObject<RenderBox>(turned)
      .localToGlobal(
        Offset.zero,
        ancestor: tester.renderObject<RenderBox>(picture.first),
      );
  return leftEdge.dx > 0;
}

const _front = QrCamera(id: '1', name: 'Front');
const _back = QrCamera(id: '2', name: 'Back');

Future<AppLocalizations> _pump(
  WidgetTester tester,
  _FakeBackend backend, {
  Future<bool> Function(ScannedQrCode code)? onScanned,
  Widget? notice,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: QrScannerView(
          backend: backend,
          onScanned: onScanned ?? (_) async => true,
          notice: notice,
        ),
      ),
    ),
  );
  await tester.pump();
  return AppLocalizations.of(tester.element(find.byType(QrScannerView)));
}

void main() {
  testWidgets('shows the camera and reports the first code it reads once', (
    tester,
  ) async {
    final backend = _FakeBackend(const QrCameraListing([_front]));
    final scanned = <String>[];
    final l10n = await _pump(
      tester,
      backend,
      onScanned: (code) async {
        scanned.add(code.text);
        return true;
      },
    );

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    backend.last.start();
    await tester.pump();
    expect(tester.widget<Texture>(find.byType(Texture)).textureId, 3);
    expect(find.text(l10n.qrScannerHint), findsOneWidget);

    backend.last
      ..see('first')
      ..see('second');
    await tester.pump();

    expect(scanned, ['first']);
    expect(backend.last.closed, isTrue, reason: 'the camera is let go');
    expect(find.text(l10n.qrScannerScanned), findsOneWidget);
    expect(find.byType(Texture), findsNothing);
    expect(backend.held, isEmpty, reason: 'nor are the cameras kept');
  });

  testWidgets('a refused camera says so and looks again on retry', (
    tester,
  ) async {
    final backend = _FakeBackend(
      const QrCameraListing([], problem: QrCameraProblem.permissionDenied),
    );
    final l10n = await _pump(tester, backend);

    expect(find.text(l10n.qrScannerPermissionDenied), findsOneWidget);
    expect(backend.sessions, isEmpty);
    expect(backend.held, isEmpty);

    backend.listing = const QrCameraListing([_front]);
    await tester.tap(find.text(l10n.retry));
    await tester.pump();

    expect(backend.listings, 2);
    expect(backend.running.single.camera, _front);
  });

  testWidgets('a refusal only the settings undo offers them beside retry', (
    tester,
  ) async {
    var settingsOpened = 0;
    final backend = _FakeBackend(
      QrCameraListing(
        const [],
        problem: QrCameraProblem.permissionDenied,
        openAccessSettings: () => settingsOpened++,
      ),
    );
    final l10n = await _pump(tester, backend);

    expect(find.text(l10n.qrScannerPermissionDenied), findsOneWidget);
    expect(find.text(l10n.retry), findsOneWidget);
    await tester.tap(find.text(l10n.qrScannerOpenSettings));
    await tester.pump();
    expect(settingsOpened, 1);
    expect(backend.listings, 1, reason: 'the settings are not a retry');

    backend.listing = const QrCameraListing([_back]);
    _goToBackground(tester);
    _comeBack(tester);
    await tester.pump();

    expect(backend.running.single.camera, _back);
    expect(find.text(l10n.qrScannerOpenSettings), findsNothing);
  });

  testWidgets('a refusal the system asks about again offers no settings', (
    tester,
  ) async {
    final backend = _FakeBackend(
      const QrCameraListing([], problem: QrCameraProblem.permissionDenied),
    );
    final l10n = await _pump(tester, backend);

    expect(find.text(l10n.retry), findsOneWidget);
    expect(find.text(l10n.qrScannerOpenSettings), findsNothing);
  });

  testWidgets('a camera failing later offers no settings', (tester) async {
    final backend = _FakeBackend(
      QrCameraListing(const [_back], openAccessSettings: () {}),
    );
    final l10n = await _pump(tester, backend);

    backend.last.fail(QrCameraProblem.busy);
    await tester.pump();

    expect(find.text(l10n.qrScannerBusy), findsOneWidget);
    expect(find.text(l10n.qrScannerOpenSettings), findsNothing);
  });

  testWidgets('a camera refused on opening offers the settings at once', (
    tester,
  ) async {
    var settingsOpened = 0;
    final backend = _FakeBackend(const QrCameraListing([_back]));
    final l10n = await _pump(tester, backend);

    backend.last.fail(
      QrCameraProblem.permissionDenied,
      openAccessSettings: () => settingsOpened++,
    );
    await tester.pump();

    expect(find.text(l10n.qrScannerPermissionDenied), findsOneWidget);
    expect(find.text(l10n.retry), findsOneWidget);
    await tester.tap(find.text(l10n.qrScannerOpenSettings));
    await tester.pump();
    expect(settingsOpened, 1);
    expect(backend.listings, 1, reason: 'the settings are not a retry');
  });

  testWidgets('a picture that lies as the sensor does is turned upright', (
    tester,
  ) async {
    final backend = _FakeBackend(const QrCameraListing([_back]));
    await _pump(tester, backend);

    backend.last.start(const QrCameraStarted(Size(480, 640), quarterTurns: 1));
    await tester.pump();

    final texture = find.byType(Texture);
    final turned = tester.widget<RotatedBox>(
      find.ancestor(of: texture, matching: find.byType(RotatedBox)),
    );
    expect(turned.quarterTurns, 1);
    expect(tester.getSize(texture), const Size(640, 480));
    expect(tester.getSize(find.byWidget(turned)), const Size(480, 640));
    expect(_flipsSideways(tester), isFalse);
  });

  testWidgets('follows the display as it turns under an open camera', (
    tester,
  ) async {
    final backend = _FakeBackend(const QrCameraListing([_back]));
    await _pump(tester, backend);
    backend.last.start(const QrCameraStarted(Size(480, 640), quarterTurns: 1));
    await tester.pump();

    backend.last.start(const QrCameraStarted(Size(640, 480)));
    await tester.pump();

    final texture = find.byType(Texture);
    expect(
      tester
          .widget<RotatedBox>(
            find.ancestor(of: texture, matching: find.byType(RotatedBox)),
          )
          .quarterTurns,
      0,
    );
    expect(tester.getSize(texture), const Size(640, 480));
    expect(backend.sessions, hasLength(1), reason: 'the camera stays open');
  });

  testWidgets('a camera facing the user shows them as a mirror would', (
    tester,
  ) async {
    final backend = _FakeBackend(const QrCameraListing([_front]));
    await _pump(tester, backend);

    backend.last.start(
      const QrCameraStarted(Size(480, 640), quarterTurns: 3, mirrored: true),
    );
    await tester.pump();

    expect(_flipsSideways(tester), isTrue);
  });

  testWidgets('no cameras found reads as no camera', (tester) async {
    final backend = _FakeBackend(const QrCameraListing([]));
    final l10n = await _pump(tester, backend);

    expect(find.text(l10n.qrScannerNoCamera), findsOneWidget);
  });

  testWidgets('a camera in use says so and opens it again on retry', (
    tester,
  ) async {
    final backend = _FakeBackend(const QrCameraListing([_front]));
    final l10n = await _pump(tester, backend);

    backend.last.fail(QrCameraProblem.busy);
    await tester.pump();

    expect(find.text(l10n.qrScannerBusy), findsOneWidget);
    expect(find.text(l10n.qrScannerBusyHint), findsOneWidget);
    expect(backend.running, isEmpty, reason: 'the failed session is closed');

    await tester.tap(find.text(l10n.retry));
    await tester.pump();

    expect(backend.listings, 1, reason: 'the camera is still there');
    expect(backend.held, hasLength(1));
    expect(backend.running.single.camera, _front);
  });

  for (final problem in [
    QrCameraProblem.noCamera,
    QrCameraProblem.permissionDenied,
    QrCameraProblem.failed,
  ]) {
    testWidgets('a camera that stopped (${problem.name}) is looked for again '
        'on retry, as it may be back as another device', (tester) async {
      final backend = _FakeBackend(const QrCameraListing([_front]));
      final l10n = await _pump(tester, backend);
      final first = backend.lookups.single;

      backend.last.fail(problem);
      await tester.pump();
      await tester.tap(find.text(l10n.retry));
      await tester.pump();

      expect(backend.listings, 2);
      expect(first.released, isTrue);
      expect(backend.held, isNot(contains(first)));
      expect(backend.running.single.camera, _front);
    });
  }

  testWidgets('without a usable camera there is nothing to retry', (
    tester,
  ) async {
    final backend = _FakeBackend(
      const QrCameraListing([], problem: QrCameraProblem.unavailable),
    );
    final l10n = await _pump(tester, backend);

    expect(find.text(l10n.qrScannerUnavailable), findsOneWidget);
    expect(find.text(l10n.retry), findsNothing);
  });

  testWidgets('switches between cameras when there are several', (
    tester,
  ) async {
    final backend = _FakeBackend(const QrCameraListing([_front, _back]));
    final l10n = await _pump(tester, backend);
    expect(backend.running.single.camera, _front);

    await tester.tap(find.byTooltip(l10n.qrScannerSwitchCamera));
    await tester.pump();
    expect(backend.running.single.camera, _back);

    await tester.tap(find.byTooltip(l10n.qrScannerSwitchCamera));
    await tester.pump();
    expect(backend.running.single.camera, _front);
    expect(backend.sessions, hasLength(3));
  });

  testWidgets('one camera offers no switching', (tester) async {
    final backend = _FakeBackend(const QrCameraListing([_front]));
    final l10n = await _pump(tester, backend);

    expect(find.byTooltip(l10n.qrScannerSwitchCamera), findsNothing);
  });

  testWidgets('lets go of the cameras in the background and resumes after', (
    tester,
  ) async {
    final backend = _FakeBackend(const QrCameraListing([_back]));
    await _pump(tester, backend);
    backend.last.start();
    await tester.pump();

    _goToBackground(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(backend.running, isEmpty);
    expect(backend.held, isEmpty);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    _comeBack(tester);
    await tester.pump();

    expect(backend.listings, 2, reason: 'the cameras are looked for anew');
    expect(backend.running.single.camera, _back);
    expect(backend.sessions, hasLength(2));
  });

  testWidgets('comes back to the camera it had switched to', (tester) async {
    final backend = _FakeBackend(const QrCameraListing([_front, _back]));
    final l10n = await _pump(tester, backend);
    await tester.tap(find.byTooltip(l10n.qrScannerSwitchCamera));
    await tester.pump();

    _goToBackground(tester);
    _comeBack(tester);
    await tester.pump();

    expect(backend.running.single.camera, _back);
  });

  testWidgets('a lookup overtaken while it looked is let go and ignored', (
    tester,
  ) async {
    final backend = _FakeBackend(null);
    final l10n = await _pump(tester, backend);
    final overtaken = backend.lookups.single;

    _goToBackground(tester);
    _comeBack(tester);
    await tester.pump();
    expect(overtaken.released, isTrue, reason: 'its prompt is taken back');
    final current = backend.lookups.last;
    current.answer(const QrCameraListing([_back]));
    await tester.pump();
    overtaken.answer(const QrCameraListing([_front]));
    await tester.pump();

    expect(backend.running.single.camera, _back);
    expect(current.released, isFalse);

    backend.last.fail(QrCameraProblem.busy);
    await tester.pump();
    await tester.tap(find.text(l10n.retry));
    await tester.pump();
    expect(backend.running.single.camera, _back);
    expect(backend.listings, 2);
  });

  testWidgets('leaving while it looks takes the question back', (tester) async {
    final backend = _FakeBackend(null);
    await _pump(tester, backend);

    await tester.pumpWidget(const SizedBox());
    backend.lookups.single.answer(const QrCameraListing([_front]));
    await tester.pump();

    expect(backend.lookups.single.released, isTrue);
    expect(backend.sessions, isEmpty);
  });

  testWidgets('a code read after scanning stays unreported', (tester) async {
    final backend = _FakeBackend(const QrCameraListing([_front]));
    final scanned = <String>[];
    await _pump(
      tester,
      backend,
      onScanned: (code) async {
        scanned.add(code.text);
        return true;
      },
    );
    backend.last.see('only');
    await tester.pump();

    _goToBackground(tester);
    _comeBack(tester);
    await tester.pump();

    expect(scanned, ['only']);
    expect(backend.sessions, hasLength(1), reason: 'no camera after a scan');
  });

  testWidgets('a code turned away leaves the camera reading', (tester) async {
    final backend = _FakeBackend(const QrCameraListing([_front]));
    final scanned = <String>[];
    final l10n = await _pump(
      tester,
      backend,
      onScanned: (code) async {
        scanned.add(code.text);
        return code.text == 'right';
      },
    );
    backend.last.start();
    await tester.pump();

    backend.last.see('wrong');
    await tester.pump();
    expect(scanned, ['wrong']);
    expect(backend.last.closed, isFalse);
    expect(find.byType(Texture), findsOneWidget);
    expect(find.text(l10n.qrScannerScanned), findsNothing);

    backend.last
      ..see('right')
      ..see('wrong');
    await tester.pump();
    expect(scanned, ['wrong', 'right'], reason: 'the same refusal again');
    expect(backend.sessions, hasLength(1));
  });

  testWidgets('the code turned away last is not handed on again', (
    tester,
  ) async {
    final backend = _FakeBackend(const QrCameraListing([_front]));
    final scanned = <String>[];
    await _pump(
      tester,
      backend,
      onScanned: (code) async {
        scanned.add(code.text);
        return false;
      },
    );
    backend.last.start();
    await tester.pump();

    backend.last.see('wrong');
    await tester.pump();
    backend.last.see('wrong');
    await tester.pump();
    _goToBackground(tester);
    _comeBack(tester);
    await tester.pump();
    backend.last
      ..start()
      ..see('wrong');
    await tester.pump();

    expect(scanned, ['wrong']);
  });

  testWidgets('a code read while one is answered waits its turn', (
    tester,
  ) async {
    final backend = _FakeBackend(const QrCameraListing([_front]));
    final answers = <Completer<bool>>[];
    final scanned = <String>[];
    await _pump(
      tester,
      backend,
      onScanned: (code) {
        scanned.add(code.text);
        answers.add(Completer());
        return answers.last.future;
      },
    );
    backend.last.start();
    await tester.pump();

    backend.last
      ..see('first')
      ..see('second')
      ..see('third');
    await tester.pump();
    expect(scanned, ['first']);

    answers.last.complete(false);
    await tester.pump();
    expect(scanned, ['first', 'third']);
    expect(find.byType(Texture), findsOneWidget);

    answers.last.complete(true);
    await tester.pump();
    expect(backend.last.closed, isTrue);
  });

  testWidgets('a notice lies over the picture without resizing it', (
    tester,
  ) async {
    final backend = _FakeBackend(const QrCameraListing([_front, _back]));
    await _pump(tester, backend);
    backend.last.start();
    await tester.pump();
    final size = tester.getSize(find.byType(QrScannerView));

    await _pump(tester, backend, notice: const Text('Not this one'));
    final l10n = AppLocalizations.of(
      tester.element(find.byType(QrScannerView)),
    );

    expect(tester.getSize(find.byType(QrScannerView)), size);
    final notice = tester.getRect(find.text('Not this one'));
    final switchButton = tester.getRect(
      find.byTooltip(l10n.qrScannerSwitchCamera),
    );
    expect(notice.overlaps(switchButton), isFalse);
  });

  testWidgets('leaving the view closes its camera and lets go of the rest', (
    tester,
  ) async {
    final backend = _FakeBackend(const QrCameraListing([_front]));
    await _pump(tester, backend);

    await tester.pumpWidget(const SizedBox());

    expect(backend.running, isEmpty);
    expect(backend.held, isEmpty);
  });
}
