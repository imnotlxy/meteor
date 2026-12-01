import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/anchored_context_menu.dart';
import 'package:meteor/widgets/pop_dialog_menu.dart';

import '../support/app_harness.dart';

const _menuCorner = Offset(100, 100);
const _anchor = Rect.fromLTWH(20, 200, 200, 60);

/// Turns reduced motion on while a menu is shown.
final _reducedLater = ValueNotifier(false);

Widget _app({required WidgetBuilder button, bool reducedMotion = false}) =>
    testApp(
      builder: (context, child) => ValueListenableBuilder(
        valueListenable: _reducedLater,
        builder: (context, reducedLater, _) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(disableAnimations: reducedMotion || reducedLater),
          child: child!,
        ),
      ),
      home: Scaffold(body: Builder(builder: button)),
    );

Future<void> _openPopMenu(
  WidgetTester tester, {
  bool reducedMotion = false,
  ValueChanged<String?>? onResult,
}) async {
  await tester.pumpWidget(
    _app(
      reducedMotion: reducedMotion,
      button: (context) => TextButton(
        onPressed: () async {
          final result = await showPopDialogMenu<String>(
            context: context,
            position: RelativeRect.fromLTRB(
              _menuCorner.dx,
              _menuCorner.dy,
              _menuCorner.dx,
              _menuCorner.dy,
            ),
            items: const [
              PopDialogMenuItem(
                value: 'reply',
                icon: Icons.reply,
                label: 'Reply',
              ),
            ],
          );
          onResult?.call(result);
        },
        child: const Text('open'),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pump();
}

Future<void> _openContextMenu(
  WidgetTester tester, {
  bool reducedMotion = false,
  ValueChanged<String?>? onResult,
}) async {
  await tester.pumpWidget(
    _app(
      reducedMotion: reducedMotion,
      button: (context) => TextButton(
        onPressed: () async {
          final result = await showAnchoredContextMenu<String>(
            context: context,
            anchorRect: _anchor,
            actions: const [
              AnchoredMenuAction(
                value: 'reply',
                icon: Icons.reply,
                label: 'Reply',
              ),
            ],
            moreLabel: 'More',
          );
          onResult?.call(result);
        },
        child: const Text('open'),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pump();
}

Finder _menuOf(String label) =>
    find.ancestor(of: find.text(label), matching: find.byType(Material)).first;

double _opacityOf(WidgetTester tester, String label) => tester
    .widget<FadeTransition>(
      find
          .ancestor(of: find.text(label), matching: find.byType(FadeTransition))
          .first,
    )
    .opacity
    .value;

void main() {
  setUp(() => _reducedLater.value = false);

  for (final (name, open) in [
    ('a pop dialog menu', _openPopMenu),
    ('an anchored context menu', _openContextMenu),
  ]) {
    group('$name with reduced motion turned on', () {
      testWidgets('while it grows is at once in full', (tester) async {
        await open(tester);
        await tester.pump(const Duration(milliseconds: 20));
        expect(_opacityOf(tester, 'Reply'), lessThan(1));

        _reducedLater.value = true;
        await tester.pump();
        await tester.pump();
        expect(_opacityOf(tester, 'Reply'), 1);
      });

      testWidgets('while it is open closes at once', (tester) async {
        await open(tester);
        await tester.pumpAndSettle();

        _reducedLater.value = true;
        await tester.pump();
        await tester.pump();
        await tester.tapAt(const Offset(700, 500));
        await tester.pump();
        await tester.pump();
        expect(find.text('Reply'), findsNothing);
      });

      testWidgets('while it closes is at once gone', (tester) async {
        await open(tester);
        await tester.pumpAndSettle();
        await tester.tapAt(const Offset(700, 500));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));
        expect(find.text('Reply'), findsOneWidget);

        _reducedLater.value = true;
        await tester.pump();
        await tester.pump();
        expect(find.text('Reply'), findsNothing);
      });
    });
  }

  group('a pop dialog menu', () {
    testWidgets('grows from the corner it opens at while it fades in, over '
        'a short step', (tester) async {
      await _openPopMenu(tester);
      await tester.pumpAndSettle();
      final full = tester.getRect(_menuOf('Reply'));
      expect(full.topLeft, _menuCorner);
      await tester.tapAt(const Offset(700, 500));
      await tester.pumpAndSettle();

      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      final growing = tester.getRect(_menuOf('Reply'));
      expect(growing.topLeft.dx, moreOrLessEquals(_menuCorner.dx));
      expect(growing.topLeft.dy, moreOrLessEquals(_menuCorner.dy));
      expect(growing.width, inExclusiveRange(full.width * 0.8, full.width));
      expect(_opacityOf(tester, 'Reply'), inExclusiveRange(0.1, 0.9));

      await tester.pump(const Duration(milliseconds: 130));
      expect(tester.getRect(_menuOf('Reply')), full);
      expect(_opacityOf(tester, 'Reply'), 1);
    });

    testWidgets('is all but opaque while it still grows, and shrinks while it '
        'can still be seen on its way out', (tester) async {
      await _openPopMenu(tester);
      await tester.pumpAndSettle();
      final full = tester.getRect(_menuOf('Reply'));
      await tester.tapAt(const Offset(700, 500));
      await tester.pumpAndSettle();

      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      final fades = find.ancestor(
        of: find.text('Reply'),
        matching: find.byType(FadeTransition),
      );
      for (final fade in tester.widgetList<FadeTransition>(fades)) {
        expect(fade.opacity.value, 1);
      }
      expect(
        tester.getRect(_menuOf('Reply')).width,
        lessThan(full.width * 0.95),
      );
      await tester.pumpAndSettle();

      await tester.tapAt(const Offset(700, 500));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      expect(_opacityOf(tester, 'Reply'), greaterThan(0.5));
      expect(
        tester.getRect(_menuOf('Reply')).width,
        lessThan(full.width * 0.95),
      );
    });

    testWidgets('closes over a shorter step in which its items take no taps', (
      tester,
    ) async {
      final results = <String?>[];
      await _openPopMenu(tester, onResult: results.add);
      await tester.pumpAndSettle();
      final itemCenter = tester.getCenter(find.text('Reply'));

      await tester.tapAt(const Offset(700, 500));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      expect(find.text('Reply'), findsOneWidget);
      expect(_opacityOf(tester, 'Reply'), inExclusiveRange(0, 1));
      await tester.tapAt(itemCenter);
      await tester.pump(const Duration(milliseconds: 60));
      expect(_opacityOf(tester, 'Reply'), 0);
      // An animation ends on the first frame past its duration, and the
      // route goes once it has.
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();

      expect(find.text('Reply'), findsNothing);
      expect(results, [null]);
    });

    testWidgets('takes taps where its items are drawn while it grows, not '
        'where they will be', (tester) async {
      final results = <String?>[];
      await _openPopMenu(tester, onResult: results.add);
      await tester.pumpAndSettle();
      final item = tester.getRect(
        find
            .ancestor(of: find.text('Reply'), matching: find.byType(InkWell))
            .first,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      results.clear();

      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.tapAt(item.bottomRight - const Offset(2, 2));
      await tester.pumpAndSettle();
      expect(results, isNot(contains('reply')));
    });

    testWidgets('comes and goes at once under reduced motion', (tester) async {
      await _openPopMenu(tester, reducedMotion: true);
      expect(_opacityOf(tester, 'Reply'), 1);
      expect(tester.getRect(_menuOf('Reply')).topLeft, _menuCorner);
      final width = tester.getSize(_menuOf('Reply')).width;
      await tester.pump();
      expect(tester.getSize(_menuOf('Reply')).width, width);

      await tester.tapAt(const Offset(700, 500));
      await tester.pump();
      await tester.pump();
      expect(find.text('Reply'), findsNothing);
    });

    testWidgets('keeps Escape for closing it', (tester) async {
      final results = <String?>[];
      await _openPopMenu(tester, onResult: results.add);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Reply'), findsNothing);
      expect(results, [null]);
    });
  });

  group('an anchored context menu', () {
    testWidgets('grows from the edge that faces its anchor', (tester) async {
      await _openContextMenu(tester);
      await tester.pumpAndSettle();
      final full = tester.getRect(_menuOf('Reply'));
      expect(full.top, greaterThan(_anchor.bottom));
      await tester.tapAt(const Offset(700, 50));
      await tester.pumpAndSettle();

      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      final growing = tester.getRect(_menuOf('Reply'));
      expect(growing.top, moreOrLessEquals(full.top));
      expect(growing.height, inExclusiveRange(full.height * 0.8, full.height));
      expect(growing.width, inExclusiveRange(full.width * 0.8, full.width));
      expect(_opacityOf(tester, 'Reply'), inExclusiveRange(0.1, 0.9));

      await tester.pump(const Duration(milliseconds: 130));
      expect(tester.getRect(_menuOf('Reply')), full);
    });

    testWidgets('takes no taps while it closes', (tester) async {
      final results = <String?>[];
      await _openContextMenu(tester, onResult: results.add);
      await tester.pumpAndSettle();
      final itemCenter = tester.getCenter(find.text('Reply'));

      await tester.tapAt(const Offset(700, 50));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      expect(find.text('Reply'), findsOneWidget);
      await tester.tapAt(itemCenter);
      await tester.pump(const Duration(milliseconds: 60));
      expect(_opacityOf(tester, 'Reply'), 0);
      // An animation ends on the first frame past its duration, and the
      // route goes once it has.
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();

      expect(find.text('Reply'), findsNothing);
      expect(results, [null]);
    });

    testWidgets('is all but opaque while it still grows', (tester) async {
      await _openContextMenu(tester);
      await tester.pumpAndSettle();
      final full = tester.getRect(_menuOf('Reply'));
      await tester.tapAt(const Offset(700, 50));
      await tester.pumpAndSettle();

      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      final fades = find.ancestor(
        of: find.text('Reply'),
        matching: find.byType(FadeTransition),
      );
      for (final fade in tester.widgetList<FadeTransition>(fades)) {
        expect(fade.opacity.value, 1);
      }
      expect(
        tester.getRect(_menuOf('Reply')).height,
        lessThan(full.height * 0.95),
      );
    });

    testWidgets('a tap at an item while it grows chooses that item', (
      tester,
    ) async {
      final results = <String?>[];
      await _openContextMenu(tester, onResult: results.add);
      await tester.pump(const Duration(milliseconds: 20));

      await tester.tap(find.text('Reply'));
      await tester.pumpAndSettle();
      expect(results, ['reply']);
    });

    testWidgets('comes at once under reduced motion', (tester) async {
      await _openContextMenu(tester, reducedMotion: true);
      final rect = tester.getRect(_menuOf('Reply'));
      expect(_opacityOf(tester, 'Reply'), 1);
      await tester.pumpAndSettle();
      expect(tester.getRect(_menuOf('Reply')), rect);
    });
  });
}
