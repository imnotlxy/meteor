import 'dart:async';
import 'dart:convert';
import 'dart:ffi' hide Size;
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart'
    show PointerDeviceKind, PointerEvent, kSecondaryButton;
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:flutter/services.dart' show LogicalKeyboardKey, SystemChannels;
import 'package:flutter/widgets.dart'
    show Navigator, Offset, Scrollable, Size, SizedBox, ValueKey, Widget;
import 'package:ffi/ffi.dart'
    show Utf16, Utf8, calloc, StringUtf16Pointer, StringUtf8Pointer;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart'
    show
        Brightness,
        FilledButton,
        ListTile,
        MenuItemButton,
        Scaffold,
        TextFormField,
        Theme,
        ThemeMode;
import 'package:meteor/widgets/account_switcher.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/main.dart' as meteor;
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/account_scope.dart';
import 'package:meteor/services/app_data_directory.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';
import 'package:meteor/services/app_lock/app_lock_store.dart';
import 'package:meteor/services/app_lock/pin_hash.dart';

import 'actor.dart';
import 'e2e_environment.dart';
import 'logging_proxy.dart';
import 'text_entry.dart';

/// The real app with the real Rust hub, signed in with a seeded session and
/// driven by Key, text or semantics label instead of pixel coordinates.
///
/// A process holds one running hub, so a scenario file launches the app once.
class MeteorApp {
  MeteorApp._(this._tester, this._deadline, this._semantics);

  static const _seededAccountId = 'e2e';

  /// Screenshots are for reading in a PR, at twice the 1280x720 test screen.
  static const _shotPixelRatio = 2.0;

  final WidgetTester _tester;

  /// What the app holds of the session that runs, for a scenario to change
  /// how it works, like how long drafts wait to be written.
  AccountScope get account =>
      AccountScope.of(_tester.element(find.byType(RoomListPage)));
  final Stopwatch _deadline;
  final SemanticsHandle _semantics;
  int _lastFinger = 100;

  /// Never decides a result: only stops a scenario from hanging forever.
  static const scenarioLimit = Duration(minutes: 3);

  /// 12 logical pixels a frame, at the 1.5 of each move of [dragMouseFrom].
  static const _mouseMovesPerFrame = 8;

  static Future<MeteorApp> launch(
    WidgetTester tester, {
    required Uri homeserver,
    required Actor? signedInAs,
    List<Actor> alsoSignedIn = const [],
    Map<Actor, String> damagedStores = const {},
    Map<String, Object?> settings = const {},
    String? appLockPin,
  }) async {
    final dataDir = await AppDataDirectory.resolve();
    _requireScratch(dataDir);
    final accountDirs = {
      if (signedInAs != null)
        signedInAs.userId: await _seedAccount(
          dataDir,
          homeserver,
          signedInAs,
          _seededAccountId,
        ),
      for (final (index, actor) in alsoSignedIn.indexed)
        actor.userId: await _seedAccount(
          dataDir,
          homeserver,
          actor,
          '$_seededAccountId-${index + 1}',
        ),
    };
    if (signedInAs != null) {
      await File('$dataDir/active_account').writeAsString(_seededAccountId);
    }
    for (final MapEntry(key: actor, value: database) in damagedStores.entries) {
      await _damageStore(accountDirs[actor.userId]!, database);
    }
    await _seedSettings(settings);
    if (appLockPin != null) {
      await _seedAppLock(dataDir, appLockPin);
    }
    // The integration binding leaves text input to the real keyboard.
    tester.testTextInput.register();
    final semantics = tester.ensureSemantics();
    // Scenarios find widgets by their English labels, whatever language
    // the machine is set to.
    tester.platformDispatcher.localesTestValue = const [ui.Locale('en')];
    tester.platformDispatcher.localeTestValue = const ui.Locale('en');
    final shown = Platform.isLinux ? await _WindowShown.watch() : null;
    await meteor.main();
    final app = MeteorApp._(tester, Stopwatch()..start(), semantics);
    if (shown != null) {
      try {
        await app.waitUntil('sway to show the window', () => shown.isShown);
      } finally {
        shown.stop();
      }
    } else if (Platform.isWindows) {
      // The runner shows the window with the first frame the engine draws,
      // and the engine draws no frame of another size than the window's.
      await app.waitUntil('the window to show', () => _User32.ourWindow != 0);
      // A user starts the app in the foreground. Started by a scheduled task,
      // it is not, and focus changes would not reach it. Windows gives the
      // foreground to a window the user clicks, whatever has it.
      final window = _User32.ourWindow;
      _User32.clickTitleBar(window);
      await app.waitUntil(
        'the window to be in the foreground',
        () => _User32.foregroundWindow() == window,
      );
    } else if (Platform.isMacOS) {
      // Started from a shell rather than by the Finder, the app is not
      // activated on its own, and only an active app gets the keyboard and
      // counts as resumed.
      await app.waitUntil('the app to be active with its window', () {
        if (!_AppKit.isActive) {
          _AppKit.activate();
        }
        return _AppKit.isActive && _AppKit.hasKeyWindow;
      });
    }
    // The size sway gave the window reached the app before sway showed it,
    // and this lays the app out at it. Elsewhere the screen may be too small
    // for the window, so the app lays out at the size of sway's screen
    // regardless, which the window no longer shows.
    if (!Platform.isLinux) {
      app._layOutAtScreenSize();
    }
    await tester.pump();
    return app;
  }

  /// Refuses to start an app that would find another app's data, such as
  /// that of the user the scenario runs as.
  static void _requireScratch(String dataDir) {
    String pathOf(String path) {
      final normalized = Uri.directory(path).path;
      return Platform.isWindows ? normalized.toLowerCase() : normalized;
    }

    final scratch = pathOf(E2eEnvironment.workDir.absolute.path);
    if (!pathOf(dataDir).startsWith(scratch)) {
      throw StateError(
        'the app would keep its data in $dataDir, outside $scratch',
      );
    }
  }

  static Future<Directory> _seedAccount(
    String dataDir,
    Uri homeserver,
    Actor actor,
    String accountId,
  ) async {
    final login = await actor.logInNewDevice();
    final account = await Directory('$dataDir/accounts/$accountId')
        .create(recursive: true);
    await File('${account.path}/meteor_session.json').writeAsString(
      jsonEncode({
        'homeserver_url': '$homeserver/',
        'session': {
          'Matrix': {
            'user_id': login.userId,
            'device_id': login.deviceId,
            'access_token': login.accessToken,
          },
        },
      }),
    );
    return account;
  }

  /// Leaves [database], a path within [account], a file SQLite refuses as not
  /// being a database. Done before the launch, since accounts stay open
  /// behind the one in front and a process only launches the app once.
  static Future<void> _damageStore(Directory account, String database) async {
    final file = File('${account.path}/$database');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List.filled(4096, 0x5a));
  }

  static Future<void> _seedSettings(Map<String, Object?> settings) async {
    if (settings.isEmpty) {
      return;
    }
    final dataDir = await AppDataDirectory.resolve();
    await Directory(dataDir).create(recursive: true);
    await File('$dataDir/settings.json').writeAsString(jsonEncode(settings));
  }

  static Future<void> _seedAppLock(String dataDir, String pin) async {
    await Directory(dataDir).create(recursive: true);
    final record = AppLockRecord(
      pin: await PinHash.of(pin, salt: Uint8List.fromList([5, 4, 3, 2, 1])),
    );
    await AppLockStore(dataDir)
        .transaction((transaction) => transaction.write(record));
  }

  /// Types [pin] on the PIN pad of the lock screen or of setting a PIN up.
  Future<void> enterPin(String pin) async {
    for (final digit in pin.split('')) {
      await tap(find.byKey(ValueKey('pin-key-$digit')));
    }
  }

  /// Takes the app off the screen and brings it back [away] later by the
  /// clock the app lock reads. No workspace switch stands in for this: a
  /// window sway does not show gets no frames to wait with.
  Future<void> leaveFor(Duration away) async {
    final binding = _tester.binding;
    final left = AppLockController.debugClock?.call() ?? Duration.zero;
    AppLockController.debugClock = () => left;
    addTearDown(() => AppLockController.debugClock = null);
    binding.handleAppLifecycleStateChanged(ui.AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(ui.AppLifecycleState.hidden);
    AppLockController.debugClock = () => left + away;
    binding.handleAppLifecycleStateChanged(ui.AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(ui.AppLifecycleState.resumed);
    await _tester.pump();
  }

  /// Opens the account switcher and picks [actor]'s account.
  Future<void> switchTo(Actor actor) async {
    await tap(find.byType(AccountSwitcherButton));
    await tap(find.widgetWithText(ListTile, actor.userId).first);
  }

  /// The widget [finder] matches.
  T widget<T extends Widget>(Finder finder) => _tester.widget<T>(finder);

  /// Where [finder]'s widget is on the screen.
  Rect rectOf(Finder finder) => _tester.getRect(finder);

  /// The size of the screen the scenarios are written for, the one of the
  /// headless sway on Linux.
  static const screenSize = Size(1280, 720);

  void _layOutAtScreenSize() =>
      _tester.view.physicalSize = screenSize * _tester.view.devicePixelRatio;

  /// Pumps frames until [finder] matches something.
  Future<void> waitFor(Finder finder) =>
      waitUntil(finder.describeMatch(Plurality.one), finder.tryEvaluate);

  /// Waits for the server to have taken the read receipt on [eventId] that
  /// [requests] logged. A message showing in the room does not mean it was
  /// read: the list lays the messages out before it knows where the room
  /// opens, and only what the user can see from there on counts as read.
  Future<void> waitForReadReceipt(RequestLog requests, String eventId) =>
      waitUntil(
        'the read receipt on $eventId',
        () => requests.tookReadReceipt(eventId),
      );

  /// Pumps frames until [condition] holds, however long the app takes.
  Future<void> waitUntil(
    String description,
    FutureOr<bool> Function() condition,
  ) async {
    while (!await condition()) {
      if (_deadline.elapsed > scenarioLimit) {
        throw TimeoutException('gave up waiting for $description');
      }
      await _tester.pump();
    }
  }

  /// Taps [finder] once it can be hit, which something still sliding in from
  /// off the screen cannot.
  Future<void> tap(Finder finder) async {
    await waitFor(finder.hitTestable());
    await _tester.tap(finder);
    await _tester.pump();
  }

  /// Scrolls [finder]'s widget into view, for a screen too small to show
  /// all of what holds it, as a phone's is.
  Future<void> reveal(Finder finder) async {
    await waitFor(finder);
    await Scrollable.ensureVisible(finder.evaluate().single);
    await _tester.pump();
  }

  /// Clicks [finder] with the mouse, for what tells it from a touch.
  Future<void> click(Finder finder) async {
    await waitFor(finder.hitTestable());
    await _tester.tap(finder, kind: PointerDeviceKind.mouse);
    await _tester.pump();
  }

  /// Taps twice at [position] with a finger, with no frame and so no time
  /// between the taps: how fast frames come must not decide whether the two
  /// still count as a double tap.
  Future<void> doubleTapAt(Offset position) async {
    for (var tap = 0; tap < 2; tap++) {
      final finger = TestPointer(++_lastFinger);
      _send(finger.down(position));
      _send(finger.up());
    }
    await _tester.pump();
  }

  /// Puts a finger on [finder] and keeps it there until [release].
  Future<TestPointer> press(Finder finder) async {
    await waitFor(finder.hitTestable());
    final finger = TestPointer(++_lastFinger);
    await _touch(finger.down(_tester.getCenter(finder)));
    return finger;
  }

  /// Touches the screen at [position], for what only counts as hit by where
  /// exactly the finger lands.
  Future<void> touchAt(Offset position) async {
    final finger = TestPointer(++_lastFinger);
    await _touch(finger.down(position));
    await _touch(finger.up());
  }

  /// Slides [finger] by [offset].
  Future<void> slide(TestPointer finger, Offset offset) =>
      _touch(finger.move(finger.location! + offset));

  Future<void> release(TestPointer finger) => _touch(finger.up());

  /// Comes in the way the window's events do, because the binding marks the
  /// test's own touches with a crosshair, which would end up in [shot].
  Future<void> _touch(PointerEvent event) async {
    _send(event);
    await _tester.pump();
  }

  /// Hands [event] to the app without a frame after it, so that the next
  /// event meets the screen as this one found it.
  void _send(PointerEvent event) {
    final binding = _tester.binding;
    binding.shouldPropagateDevicePointerEvents = true;
    binding.handlePointerEventForSource(
      event,
      source: TestBindingEventSource.device,
    );
    binding.shouldPropagateDevicePointerEvents = false;
  }

  /// Right-clicks [finder] with a mouse that comes and goes with the click,
  /// which opens a message's or a room's menu on desktop. A touch with the
  /// secondary button, which no device sends, never let go of a room tile
  /// whose menu it opened, so that the tile took no second right-click.
  ///
  /// The click lands where the last frame showed [finder], and only once
  /// nothing covers it there: a room list row on its way to a new place
  /// passes under others, which would take the click instead.
  Future<void> secondaryTap(Finder finder) async {
    await waitFor(finder);
    final mouse = TestPointer(
      ++_lastFinger,
      PointerDeviceKind.mouse,
      null,
      kSecondaryButton,
    );
    await _touch(mouse.addPointer(location: _tester.getCenter(finder)));
    await waitFor(finder.hitTestable());
    // The frames the mouse arrived with may have moved what it aims at, as a
    // message moves while the composer closes over what it replied to. The
    // button goes down where the target is on the screen now, with no frame
    // in between: a hand follows what it sees.
    final position = _tester.getCenter(finder);
    if (position != mouse.location) {
      _send(mouse.hover(position));
    }
    await _touch(mouse.down(position));
    await _touch(mouse.up());
    await _touch(mouse.removePointer());
  }

  /// Holds the left mouse button and drags from the middle of [finder] by
  /// [by], moving as slowly as a careful hand does: 1.5 pixels at a time.
  Future<void> dragMouse(Finder finder, Offset by) async {
    await waitFor(finder.hitTestable());
    await dragMouseFrom(_tester.getCenter(finder), by);
  }

  /// [dragMouse] from a place on the screen, for what is under something
  /// that takes the pointer in its stead, as a message being selected is.
  Future<void> dragMouseFrom(Offset start, Offset by) async {
    final steps = (by.distance / 1.5).ceil();
    final gesture = await _tester.startGesture(
      start,
      kind: PointerDeviceKind.mouse,
    );
    for (var step = 1; step <= steps; step++) {
      await gesture.moveBy(by / steps.toDouble());
      // A mouse reports several moves for every frame drawn.
      if (step % _mouseMovesPerFrame == 0 || step == steps) {
        await _tester.pump();
      }
    }
    await gesture.up();
    // Every test mouse is device 1, so a mouse left here would already be
    // there when the next one, like that of [secondaryTap], is added.
    await gesture.removePointer();
    await _tester.pump();
  }

  /// Pans two fingers on a trackpad by [by] with the pointer over the middle
  /// of [finder], in as few events as a quick flick takes when [steps] is low.
  Future<void> panTrackpad(Finder finder, Offset by, {int steps = 20}) async {
    await waitFor(finder.hitTestable());
    final at = _tester.getCenter(finder);
    final gesture = await _tester.createGesture(
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomStart(at);
    await _tester.pump();
    for (var step = 1; step <= steps; step++) {
      await gesture.panZoomUpdate(at, pan: by * (step / steps));
      await _tester.pump();
    }
    await gesture.panZoomEnd();
    await _tester.pump();
  }

  Future<void> enterText(Finder finder, String text) async {
    await waitFor(finder);
    await typeWithKeyboard(_tester, finder, text, waitUntil: waitUntil);
  }

  /// Goes through the login page up to signing in as [actor] with a password.
  Future<void> logInWithPassword(Uri homeserver, Actor actor) async {
    await enterText(
      find.widgetWithText(TextFormField, 'Server Name or URL'),
      '$homeserver',
    );
    await tap(find.text('Continue'));
    await enterText(
      find.widgetWithText(TextFormField, 'Username'),
      actor.localpart,
    );
    await enterText(
      find.widgetWithText(TextFormField, 'Password'),
      actor.password,
    );
    await tap(find.widgetWithText(FilledButton, 'Sign In'));
  }

  /// The settings the app runs with, whose changes apply at once.
  AppSettingsController get settings => AppSettingsScope.maybeRead(
    _tester.element(find.byType(Navigator).first),
  )!;

  /// Pumps frames until nothing animates any more. Only for a screen without
  /// a running indicator, which would never let this end.
  Future<void> settle() async {
    await _tester.pump();
    await waitUntil(
      'the animations to end',
      () => SchedulerBinding.instance.transientCallbackCount == 0,
    );
  }

  /// Lays the app out at [size], as a window of that size would; null goes
  /// back to the real window.
  Future<void> resize(Size? size) async {
    if (size == null) {
      _tester.view.resetPhysicalSize();
      if (!Platform.isLinux) {
        _layOutAtScreenSize();
      }
    } else {
      _tester.view.physicalSize = size * _tester.view.devicePixelRatio;
    }
    await _tester.pump();
  }

  /// Switches the theme, waiting out the animation, which never ends for
  /// [settle] on a page with a blinking cursor.
  Future<void> useTheme(ThemeMode mode, Brightness brightness) async {
    await settings.setThemeMode(mode);
    final anywhere = find.byType(Scaffold).first;
    Color? lastSurface;
    await waitUntil('the theme to arrive', () {
      final theme = Theme.of(anywhere.evaluate().first);
      final isSteady = theme.colorScheme.surface == lastSurface;
      lastSurface = theme.colorScheme.surface;
      return isSteady && theme.brightness == brightness;
    });
  }

  Future<void> pressKey(LogicalKeyboardKey key) async {
    await _tester.sendKeyEvent(key);
    await _tester.pump();
  }

  /// Goes back as Android's back gesture or button does, or the escape
  /// gesture of VoiceOver on iOS, which the engine passes on as the same.
  Future<void> pressSystemBack() async {
    await _tester.binding.handlePopRoute();
    await _tester.pump();
  }

  /// Leaves what is open on top as the user of the platform would: with
  /// Escape, which on Android goes back only as the system's fallback for a
  /// key the app leaves alone, so there by going back. On iOS, where the
  /// app's keyboard shortcuts are left out and a tap gives a menu no focus
  /// for Escape, a menu closes with a tap beside it, in the screen's corner,
  /// and anything else by going back.
  Future<void> dismiss() async {
    if (Platform.isAndroid) {
      await pressSystemBack();
    } else if (Platform.isIOS) {
      if (find.byType(MenuItemButton).hitTestable().tryEvaluate()) {
        await _tester.tapAt(const Offset(1, 1));
        await _tester.pump();
      } else {
        await pressSystemBack();
      }
    } else {
      await pressKey(LogicalKeyboardKey.escape);
    }
  }

  /// Drags the [finder]'s content up by [distance].
  Future<void> scrollUp(Finder finder, double distance) async {
    await waitFor(finder.hitTestable());
    await _tester.drag(finder, Offset(0, -distance));
    await _tester.pump();
  }

  /// Drags the [finder]'s content down by [distance].
  Future<void> scrollDown(Finder finder, double distance) =>
      scrollUp(finder, -distance);

  /// Moves the keyboard focus away from the app's window: on Linux to the
  /// session's empty second screen, as another workspace would take the
  /// window off the screen, where it gets no frames and [waitUntil] would
  /// never get to pump one; on Windows to a window of a process of its own;
  /// on macOS to the Finder, which always runs. A phone app can put nothing
  /// in front of itself, so on Android and iOS it gets the message the
  /// system sends while something covers it without hiding it, such as the
  /// notification shade.
  Future<void> loseWindowFocus() async {
    if (Platform.isAndroid || Platform.isIOS) {
      await _sendLifecycle(ui.AppLifecycleState.inactive);
    } else if (Platform.isWindows) {
      _focusTaker = await _FocusTaker.start();
    } else if (Platform.isMacOS) {
      _AppKit.activateFinder();
    } else {
      await _focusOutput('HEADLESS-2');
    }
    await _waitForLifecycle(ui.AppLifecycleState.inactive);
  }

  Future<void> regainWindowFocus() async {
    if (Platform.isAndroid || Platform.isIOS) {
      await _sendLifecycle(ui.AppLifecycleState.resumed);
    } else if (Platform.isWindows) {
      await _focusTaker?.stop();
      _focusTaker = null;
    } else if (Platform.isMacOS) {
      _AppKit.activate();
    } else {
      await _focusOutput('HEADLESS-1');
    }
    await _waitForLifecycle(ui.AppLifecycleState.resumed);
  }

  _FocusTaker? _focusTaker;

  Future<void> _sendLifecycle(ui.AppLifecycleState state) =>
      _tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        SystemChannels.lifecycle.name,
        SystemChannels.lifecycle.codec.encodeMessage('$state'),
        (_) {},
      );

  Future<void> _focusOutput(String output) async {
    final result = await Process.run('swaymsg', ['focus', 'output', output]);
    if (result.exitCode != 0) {
      throw StateError('swaymsg failed: ${result.stdout}${result.stderr}');
    }
  }

  Future<void> _waitForLifecycle(ui.AppLifecycleState state) => waitUntil(
    'the app to be ${state.name}',
    () => _tester.binding.lifecycleState == state,
  );

  Offset topLeftOf(Finder finder) => _tester.getTopLeft(finder);

  /// The color the app shows at [position], in logical pixels.
  Future<Color> colorAt(Offset position) async {
    await _tester.pump();
    final renderView = _tester.binding.renderViews.first;
    final layer = renderView.debugLayer! as OffsetLayer;
    final image = await layer.toImage(
      _physical(position) & const Size.square(1),
    );
    final pixel = await image.toByteData();
    image.dispose();
    final [red, green, blue, alpha] = pixel!.buffer.asUint8List();
    return Color.fromARGB(alpha, red, green, blue);
  }

  /// What the app shows where [finder]'s widget is, as RGBA pixels at the
  /// screen's pixel ratio.
  Future<({Uint8List rgba, int width, int height})> pixelsOf(
    Finder finder,
  ) async {
    await waitFor(finder);
    final renderView = _tester.binding.renderViews.first;
    final layer = renderView.debugLayer! as OffsetLayer;
    final rect = _tester.getRect(finder);
    final image = await layer.toImage(
      Rect.fromPoints(_physical(rect.topLeft), _physical(rect.bottomRight)),
    );
    final pixels = await image.toByteData();
    final (width, height) = (image.width, image.height);
    image.dispose();
    return (rgba: pixels!.buffer.asUint8List(), width: width, height: height);
  }

  /// [position] in the coordinates of the root layer, which are physical
  /// pixels.
  Offset _physical(Offset position) => position * _tester.view.devicePixelRatio;

  /// Renders the app to `<name>.png` in the output directory.
  Future<void> shot(String name) async {
    await _tester.pump();
    final renderView = _tester.binding.renderViews.first;
    final layer = renderView.debugLayer! as OffsetLayer;
    final image = await layer.toImage(
      renderView.paintBounds,
      pixelRatio: _shotPixelRatio / _tester.view.devicePixelRatio,
    );
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    await File('${E2eEnvironment.outputDir.path}/$name.png')
        .writeAsBytes(png!.buffer.asUint8List());
  }

  /// Records what the app showed when the scenario failed.
  Future<void> captureFailure() async {
    await File('${E2eEnvironment.outputDir.path}/failure-widgets.txt')
        .writeAsString(_tester.binding.rootElement?.toStringDeep() ?? '');
    await shot('failure');
  }

  /// Takes the app off the screen, ending the scenario's hold on it.
  Future<void> close() async {
    await _tester.pumpWidget(const SizedBox.shrink());
    _tester.view.resetPhysicalSize();
    _semantics.dispose();
    _tester.testTextInput.unregister();
  }
}

/// Whether sway shows the app's window yet. Only then does the window have
/// the size it keeps: until sway sizes it, the app lays out at the default
/// size of the runner, and whatever a scenario found there moves.
class _WindowShown {
  _WindowShown._(this._events);

  final Process _events;
  bool isShown = false;

  /// Subscribes before looking, so that the window cannot be shown between
  /// the two unseen.
  static Future<_WindowShown> watch() async {
    final events = await Process.start('swaymsg', [
      '--type',
      'subscribe',
      '--monitor',
      '["window"]',
    ]);
    final watch = _WindowShown._(events);
    events.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          final event = jsonDecode(line) as Map<String, Object?>;
          if (event['change'] == 'new' && _isOurs(event['container'])) {
            watch.isShown = true;
          }
        });
    final tree = await Process.run('swaymsg', ['--type', 'get_tree']);
    if (tree.exitCode != 0) {
      events.kill();
      throw StateError('swaymsg failed: ${tree.stdout}${tree.stderr}');
    }
    if (_holdsOurs(jsonDecode(tree.stdout as String))) {
      watch.isShown = true;
    }
    return watch;
  }

  void stop() => _events.kill();

  static bool _isOurs(Object? node) =>
      node is Map<String, Object?> && node['pid'] == pid;

  static bool _holdsOurs(Object? node) {
    if (node is! Map<String, Object?>) {
      return false;
    }
    if (_isOurs(node)) {
      return true;
    }
    return [
      ...?node['nodes'] as List<Object?>?,
      ...?node['floating_nodes'] as List<Object?>?,
    ].any(_holdsOurs);
  }
}

/// A window that takes the focus from the app on Windows, and gives it back
/// as it closes. A process the app starts may take the foreground, as the
/// app has it.
class _FocusTaker {
  _FocusTaker._(this._process);

  final Process _process;

  static Future<_FocusTaker> start() async {
    // Windows lets a process take the foreground only with the leave of the
    // one that has it.
    const anyProcess = 0xFFFFFFFF;
    _User32.allowSetForegroundWindow(anyProcess);
    final process = await Process.start('powershell', [
      '-NoProfile',
      '-WindowStyle',
      'Hidden',
      '-Command',
      'Add-Type -AssemblyName System.Windows.Forms; '
          r'$form = New-Object System.Windows.Forms.Form; '
          r'$form.Text = "Focus taker"; '
          r'$form.Add_Shown({ $form.Activate() }); '
          r'[System.Windows.Forms.Application]::Run($form)',
    ]);
    final taker = _FocusTaker._(process);
    addTearDown(taker.stop);
    return taker;
  }

  Future<void> stop() async {
    _process.kill();
    await _process.exitCode;
  }
}

/// The few window functions of Windows the scenarios need.
abstract final class _User32 {
  static final _library = DynamicLibrary.open('user32.dll');

  static final allowSetForegroundWindow = _library
      .lookupFunction<Int32 Function(Uint32), int Function(int)>(
        'AllowSetForegroundWindow',
      );

  static final _findWindowEx = _library
      .lookupFunction<
        IntPtr Function(IntPtr, IntPtr, Pointer<Utf16>, Pointer<Utf16>),
        int Function(int, int, Pointer<Utf16>, Pointer<Utf16>)
      >('FindWindowExW');

  static final _getWindowThreadProcessId = _library
      .lookupFunction<
        Uint32 Function(IntPtr, Pointer<Uint32>),
        int Function(int, Pointer<Uint32>)
      >('GetWindowThreadProcessId');

  static final _isWindowVisible = _library
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
        'IsWindowVisible',
      );

  static final foregroundWindow = _library
      .lookupFunction<IntPtr Function(), int Function()>('GetForegroundWindow');

  static final _getWindowRect = _library
      .lookupFunction<
        Int32 Function(IntPtr, Pointer<Int32>),
        int Function(int, Pointer<Int32>)
      >('GetWindowRect');

  static final _getSystemMetrics = _library
      .lookupFunction<Int32 Function(Int32), int Function(int)>(
        'GetSystemMetrics',
      );

  static final _setCursorPos = _library
      .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
        'SetCursorPos',
      );

  static final _mouseEvent = _library
      .lookupFunction<
        Void Function(Uint32, Uint32, Uint32, Uint32, UintPtr),
        void Function(int, int, int, int, int)
      >('mouse_event');

  /// Clicks the middle of [window]'s title bar, where a click does nothing
  /// but activate the window.
  static void clickTitleBar(int window) {
    final rect = calloc<Int32>(4);
    try {
      if (_getWindowRect(window, rect) == 0) {
        throw StateError('GetWindowRect failed');
      }
      const captionHeight = 4;
      const frameHeight = 33;
      final x = (rect[0] + rect[2]) ~/ 2;
      final y =
          rect[1] +
          _getSystemMetrics(frameHeight) +
          _getSystemMetrics(captionHeight) ~/ 2;
      if (_setCursorPos(x, y) == 0) {
        throw StateError('SetCursorPos failed');
      }
      const leftDown = 0x0002;
      const leftUp = 0x0004;
      _mouseEvent(leftDown, 0, 0, 0, 0);
      _mouseEvent(leftUp, 0, 0, 0, 0);
    } finally {
      calloc.free(rect);
    }
  }

  /// This process's runner window once it is visible, or 0. Other processes
  /// may have windows of the same class, such as the app the user runs.
  static int get ourWindow {
    final className = 'FLUTTER_RUNNER_WIN32_WINDOW'.toNativeUtf16();
    final owner = calloc<Uint32>();
    try {
      var window = 0;
      while ((window = _findWindowEx(0, window, className, nullptr)) != 0) {
        _getWindowThreadProcessId(window, owner);
        if (owner.value == pid) {
          return _isWindowVisible(window) != 0 ? window : 0;
        }
      }
      return 0;
    } finally {
      calloc
        ..free(className)
        ..free(owner);
    }
  }
}

/// The few calls into AppKit the scenarios need on macOS, made on the
/// thread the Dart code runs on, which is the main thread there.
abstract final class _AppKit {
  static final _objc = DynamicLibrary.open('/usr/lib/libobjc.A.dylib');

  static final _getClass = _objc
      .lookupFunction<
        Pointer<Void> Function(Pointer<Utf8>),
        Pointer<Void> Function(Pointer<Utf8>)
      >('objc_getClass');

  static final _registerName = _objc
      .lookupFunction<
        Pointer<Void> Function(Pointer<Utf8>),
        Pointer<Void> Function(Pointer<Utf8>)
      >('sel_registerName');

  static final _sendForObject = _objc
      .lookupFunction<
        Pointer<Void> Function(Pointer<Void>, Pointer<Void>),
        Pointer<Void> Function(Pointer<Void>, Pointer<Void>)
      >('objc_msgSend');

  static final _sendForBool = _objc
      .lookupFunction<
        Bool Function(Pointer<Void>, Pointer<Void>),
        bool Function(Pointer<Void>, Pointer<Void>)
      >('objc_msgSend');

  static final _sendWithObject = _objc
      .lookupFunction<
        Pointer<Void> Function(Pointer<Void>, Pointer<Void>, Pointer<Void>),
        Pointer<Void> Function(Pointer<Void>, Pointer<Void>, Pointer<Void>)
      >('objc_msgSend');

  static final _sendWithString = _objc
      .lookupFunction<
        Pointer<Void> Function(Pointer<Void>, Pointer<Void>, Pointer<Utf8>),
        Pointer<Void> Function(Pointer<Void>, Pointer<Void>, Pointer<Utf8>)
      >('objc_msgSend');

  static final _sendWithOptions = _objc
      .lookupFunction<
        Bool Function(Pointer<Void>, Pointer<Void>, UnsignedLong),
        bool Function(Pointer<Void>, Pointer<Void>, int)
      >('objc_msgSend');

  static final _sendWithBool = _objc
      .lookupFunction<
        Void Function(Pointer<Void>, Pointer<Void>, Bool),
        void Function(Pointer<Void>, Pointer<Void>, bool)
      >('objc_msgSend');

  static Pointer<Void> _class(String name) {
    final native = name.toNativeUtf8();
    try {
      return _getClass(native);
    } finally {
      calloc.free(native);
    }
  }

  static Pointer<Void> _selector(String name) {
    final native = name.toNativeUtf8();
    try {
      return _registerName(native);
    } finally {
      calloc.free(native);
    }
  }

  static final Pointer<Void> _application = _sendForObject(
    _class('NSApplication'),
    _selector('sharedApplication'),
  );

  static bool get isActive => _sendForBool(_application, _selector('isActive'));

  static bool get hasKeyWindow =>
      _sendForObject(_application, _selector('keyWindow')) != nullptr;

  static void activate() => _sendWithBool(
    _application,
    _selector('activateIgnoringOtherApps:'),
    true,
  );

  /// Hands the activation over to the Finder, as an app can no longer
  /// just step back: macOS keeps it active until another one takes over.
  static void activateFinder() {
    final identifier = 'com.apple.finder'.toNativeUtf8();
    try {
      final string = _sendWithString(
        _class('NSString'),
        _selector('stringWithUTF8String:'),
        identifier,
      );
      final running = _sendWithObject(
        _class('NSRunningApplication'),
        _selector('runningApplicationsWithBundleIdentifier:'),
        string,
      );
      final finder = _sendForObject(running, _selector('firstObject'));
      if (finder == nullptr) {
        throw StateError('the Finder does not run');
      }
      _sendWithObject(
        _application,
        _selector('yieldActivationToApplication:'),
        finder,
      );
      if (!_sendWithOptions(finder, _selector('activateWithOptions:'), 0)) {
        throw StateError('the Finder was not activated');
      }
    } finally {
      calloc.free(identifier);
    }
  }
}
