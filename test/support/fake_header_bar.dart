import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/linux_window_frame.dart';
import 'package:meteor/widgets/linux_header_bar_sync.dart';

/// A GTK runner that shows Meteor's header bar and keeps the colors it is
/// sent, until [dispose].
class FakeHeaderBar {
  FakeHeaderBar() {
    LinuxWindowFrame.state.value = const LinuxWindowFrameState(
      useSystemTitleBar: false,
      isHeaderBarActive: true,
      isX11: false,
    );
    _messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method == 'setHeaderBarColors') {
        final args = call.arguments as Map<Object?, Object?>;
        backgrounds.add(Color(args['background']! as int));
        foregrounds.add(Color(args['foreground']! as int));
        darks.add(args['dark']! as bool);
      }
      return null;
    });
  }

  static const _channel = MethodChannel('cc.lxy.meteor/window_frame');

  static TestDefaultBinaryMessenger get _messenger =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  final backgrounds = <Color>[];
  final foregrounds = <Color>[];

  /// Whether each of the bars sent was dark, for the window buttons.
  final darks = <bool>[];

  Color get background => backgrounds.last;

  void dispose() {
    _messenger.setMockMethodCallHandler(_channel, null);
    LinuxWindowFrame.state.value = null;
  }
}

/// Matches a color GTK gets as the same 8-bit color as [expected].
Matcher sameColor(Color expected) => isA<Color>().having(
  (color) => color.toARGB32(),
  'ARGB',
  expected.toARGB32(),
);

/// Matches a color GTK gets as [expected] composed by the rasterizer, which
/// may round a blend to the neighbouring 8-bit value.
Matcher paintedAs(Color expected) => isA<Color>().having(
  (color) => [
    for (final (a, b) in [
      (color.a, expected.a),
      (color.r, expected.r),
      (color.g, expected.g),
      (color.b, expected.b),
    ])
      ((a - b).abs() * 255).round(),
  ].reduce((a, b) => a > b ? a : b),
  'largest 8-bit difference to ${expected.toARGB32().toRadixString(16)}',
  lessThanOrEqualTo(1),
);

/// Waits until [LinuxHeaderBarSync] has sent the colors it reads back from
/// the frames pumped so far.
Future<void> headerBarCaughtUp(WidgetTester tester) async {
  final sync = tester.element(find.byType(LinuxHeaderBarSync));
  while (LinuxHeaderBarSync.debugIsReading(sync)) {
    // The engine answers a read on the real event loop, and the sync goes on
    // in the test's fake one.
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.idle();
  }
}

/// Pumps a frame and waits until the header bar has the color read from it.
Future<void> pumpAndCatchUp(WidgetTester tester, [Duration? duration]) async {
  await tester.pump(duration);
  await headerBarCaughtUp(tester);
}
