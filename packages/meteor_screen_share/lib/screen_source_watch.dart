/// Tells when a screen or window that flutter_webrtc captures on Windows
/// goes away: the window is closed, minimized, hidden or moved to another
/// virtual desktop, or the display is disconnected. flutter_webrtc's
/// capturer stops sending frames then, for a window for good even once it
/// is back, but tells nobody.
///
/// Sources are named as flutter_webrtc lists them: a window by its handle,
/// a screen by its display device's index.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// One source watched, from [ScreenSourceWatch.watch] until it is gone or
/// closed.
class ScreenSourceWatch {
  ScreenSourceWatch._(this.id);

  final int id;
  final _gone = Completer<void>();

  static const MethodChannel _channel = MethodChannel(
    'cc.lxy.meteor/screen_sources',
  );

  static final _watches = <int, ScreenSourceWatch>{};
  static var _lastWatch = 0;
  static var _attached = false;

  static bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  /// Completes when the source went away, also when it was gone already,
  /// and when the watch is [close]d. A platform side that fails to watch
  /// leaves it to the capture, which goes on without it.
  Future<void> get gone => _gone.future;

  /// Watches [source], a source id of flutter_webrtc's desktop capturer.
  static ScreenSourceWatch watch(String source) {
    _attach();
    final watch = ScreenSourceWatch._(++_lastWatch);
    _watches[watch.id] = watch;
    unawaited(
      _ask('watch', {'watch': watch.id, 'source': source}).then((watching) {
        if (watching == false) watch._end();
      }),
    );
    return watch;
  }

  /// Stops watching. [gone] completes, as nothing is told of the source
  /// any more.
  void close() {
    if (_gone.isCompleted) return;
    _end();
    unawaited(_ask('unwatch', {'watch': id}));
  }

  void _end() {
    _watches.remove(id);
    if (!_gone.isCompleted) _gone.complete();
  }

  /// Starts listening to the platform side, and drops the watches of a
  /// Dart side a hot restart replaced, whose ids this side uses again. For
  /// when the app starts.
  static void attach() {
    if (isSupported) _attach();
  }

  static void _attach() {
    if (_attached) return;
    _attached = true;
    _channel.setMethodCallHandler(_receive);
    unawaited(_ask('forget'));
  }

  static Future<Object?> _receive(MethodCall call) async {
    final arguments = call.arguments;
    if (call.method == 'gone' && arguments is Map) {
      _watches[arguments['watch']]?._end();
    }
    return null;
  }

  /// What the platform side answered, `null` if it did not take the call.
  static Future<Object?> _ask(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<Object?>(method, arguments);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }
}
