// The screens and windows shared on Windows, watched by the app's plugin:
// flutter_webrtc's capturer stops when its window is closed or its display
// goes away, but tells nobody.
import 'package:meteor_screen_share/screen_source_watch.dart';

import 'screen_cast_capture.dart';

class NativeScreenSourceWatcher implements ScreenShareSourceWatcher {
  const NativeScreenSourceWatcher._();

  /// The watcher where the app has to watch what it shares, `null`
  /// anywhere but on Windows.
  static final ScreenShareSourceWatcher? native = ScreenSourceWatch.isSupported
      ? const NativeScreenSourceWatcher._()
      : null;

  /// For when the app starts: drops what a Dart side a hot restart replaced
  /// still watched.
  static void attach() => ScreenSourceWatch.attach();

  @override
  ScreenShareSourceWatch watch(String source) =>
      _Watch(ScreenSourceWatch.watch(source));
}

class _Watch implements ScreenShareSourceWatch {
  const _Watch(this._watch);

  final ScreenSourceWatch _watch;

  @override
  Future<void> get gone => _watch.gone;

  @override
  void close() => _watch.close();
}
