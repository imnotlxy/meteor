import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/loading_transition.dart';

const _content = Text('content', textDirection: TextDirection.ltr);

Widget _host(Widget child, {bool reducedMotion = false}) => MediaQuery(
  data: MediaQueryData(disableAnimations: reducedMotion),
  child: Directionality(textDirection: TextDirection.ltr, child: child),
);

double _opacityOver(WidgetTester tester, Finder finder) => tester
    .widget<FadeTransition>(
      find.ancestor(of: finder, matching: find.byType(FadeTransition)).first,
    )
    .opacity
    .value;

double _spinnerOpacity(WidgetTester tester) =>
    _opacityOver(tester, find.byType(CircularProgressIndicator));

void main() {
  group('DelayedProgressIndicator', () {
    testWidgets('stays out of sight until the delay has passed', (
      tester,
    ) async {
      await tester.pumpWidget(_host(const DelayedProgressIndicator()));

      expect(_spinnerOpacity(tester), 0);
      expect(tester.binding.hasScheduledFrame, isFalse);

      await tester.pump(
        DelayedProgressIndicator.delay - const Duration(milliseconds: 1),
      );
      expect(_spinnerOpacity(tester), 0);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('fades in after the delay', (tester) async {
      await tester.pumpWidget(_host(const DelayedProgressIndicator()));
      final place = tester.getRect(find.byType(CircularProgressIndicator));

      await tester.pump(DelayedProgressIndicator.delay);
      expect(_spinnerOpacity(tester), 0);

      await tester.pump(const Duration(milliseconds: 100));
      expect(_spinnerOpacity(tester), inExclusiveRange(0, 1));

      await tester.pump(const Duration(milliseconds: 100));
      expect(_spinnerOpacity(tester), 1);
      expect(tester.getRect(find.byType(CircularProgressIndicator)), place);
    });

    testWidgets('shows at once after the delay under reduced motion', (
      tester,
    ) async {
      await tester.pumpWidget(
        _host(const DelayedProgressIndicator(), reducedMotion: true),
      );
      expect(_spinnerOpacity(tester), 0);

      await tester.pump(DelayedProgressIndicator.delay);
      expect(_spinnerOpacity(tester), 1);
    });

    testWidgets('leaves no timer behind when the load ends early', (
      tester,
    ) async {
      await tester.pumpWidget(_host(const DelayedProgressIndicator()));
      await tester.pumpWidget(_host(_content));
    });
  });

  group('LoadingTransition', () {
    testWidgets('shows content that is there from the start at once', (
      tester,
    ) async {
      await tester.pumpWidget(_host(const LoadingTransition(child: _content)));

      expect(_opacityOver(tester, find.text('content')), 1);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('fades the content in where it stays when the load ends', (
      tester,
    ) async {
      await tester.pumpWidget(
        _host(const LoadingTransition(child: DelayedProgressIndicator())),
      );
      await tester.pump(DelayedProgressIndicator.delay);
      await tester.pump(const Duration(milliseconds: 200));
      expect(_spinnerOpacity(tester), 1);

      await tester.pumpWidget(_host(const LoadingTransition(child: _content)));
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(_opacityOver(tester, find.text('content')), 0);
      final place = tester.getRect(find.text('content'));

      await tester.pump(const Duration(milliseconds: 100));
      expect(
        _opacityOver(tester, find.text('content')),
        Easing.emphasizedDecelerate.transform(0.5),
      );
      expect(tester.getRect(find.text('content')), place);

      await tester.pump(const Duration(milliseconds: 100));
      expect(_opacityOver(tester, find.text('content')), 1);
      expect(tester.getRect(find.text('content')), place);

      await tester.pump(const Duration(milliseconds: 1));
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('shows the content at once under reduced motion', (
      tester,
    ) async {
      await tester.pumpWidget(
        _host(
          const LoadingTransition(child: DelayedProgressIndicator()),
          reducedMotion: true,
        ),
      );
      await tester.pumpWidget(
        _host(const LoadingTransition(child: _content), reducedMotion: true),
      );

      expect(_opacityOver(tester, find.text('content')), 1);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('fades in content that was in the tree while it loaded', (
      tester,
    ) async {
      await tester.pumpWidget(
        _host(const LoadingTransition(isLoading: true, child: _content)),
      );
      expect(_opacityOver(tester, find.text('content')), 1);

      await tester.pumpWidget(
        _host(const LoadingTransition(isLoading: false, child: _content)),
      );
      expect(_opacityOver(tester, find.text('content')), 0);

      await tester.pump(const Duration(milliseconds: 200));
      expect(_opacityOver(tester, find.text('content')), 1);
    });

    testWidgets('does not fade again when the content changes', (tester) async {
      await tester.pumpWidget(
        _host(const LoadingTransition(child: DelayedProgressIndicator())),
      );
      await tester.pumpWidget(_host(const LoadingTransition(child: _content)));
      await tester.pump(const Duration(milliseconds: 200));

      await tester.pumpWidget(
        _host(
          const LoadingTransition(
            child: Text('other', textDirection: TextDirection.ltr),
          ),
        ),
      );
      expect(_opacityOver(tester, find.text('other')), 1);
    });
  });

  group('reduced motion turning on', () {
    testWidgets('keeps a spinner hidden while it waits out its delay', (
      tester,
    ) async {
      await tester.pumpWidget(_host(const DelayedProgressIndicator()));
      await tester.pump(DelayedProgressIndicator.delay ~/ 2);

      await tester.pumpWidget(
        _host(const DelayedProgressIndicator(), reducedMotion: true),
      );
      expect(_spinnerOpacity(tester), 0);

      await tester.pump(DelayedProgressIndicator.delay ~/ 2);
      expect(_spinnerOpacity(tester), 1);
    });

    testWidgets('shows a spinner fading in at once', (tester) async {
      await tester.pumpWidget(_host(const DelayedProgressIndicator()));
      await tester.pump(DelayedProgressIndicator.delay);
      await tester.pump(const Duration(milliseconds: 50));
      expect(_spinnerOpacity(tester), inExclusiveRange(0, 1));

      await tester.pumpWidget(
        _host(const DelayedProgressIndicator(), reducedMotion: true),
      );
      expect(_spinnerOpacity(tester), 1);
    });

    testWidgets('shows content fading in at once', (tester) async {
      await tester.pumpWidget(
        _host(const LoadingTransition(child: DelayedProgressIndicator())),
      );
      await tester.pumpWidget(_host(const LoadingTransition(child: _content)));
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        _opacityOver(tester, find.text('content')),
        inExclusiveRange(0, 1),
      );

      await tester.pumpWidget(
        _host(const LoadingTransition(child: _content), reducedMotion: true),
      );
      expect(_opacityOver(tester, find.text('content')), 1);
      await tester.pump(const Duration(milliseconds: 1));
      expect(tester.binding.hasScheduledFrame, isFalse);
    });
  });
}
