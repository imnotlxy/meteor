import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/root_page_switcher.dart';
import 'package:meteor/widgets/snapshot_boundary.dart';

/// A page that counts how often it starts and ends, and what it is tapped,
/// and which asks for the focus on its own.
class _Page extends StatefulWidget {
  const _Page(this.name, {required this.log, super.key});

  final String name;
  final List<String> log;

  static final focusNodes = <String, FocusNode>{};

  @override
  State<_Page> createState() => _PageState();
}

class _PageState extends State<_Page> {
  @override
  void initState() {
    super.initState();
    widget.log.add('${widget.name} started');
  }

  @override
  void dispose() {
    widget.log.add('${widget.name} ended');
    _focusNode.dispose();
    super.dispose();
  }

  late final _focusNode = _Page.focusNodes[widget.name] = FocusNode(
    debugLabel: widget.name,
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Focus(
      focusNode: _focusNode,
      autofocus: true,
      onKeyEvent: (node, event) {
        if (event is KeyDownEvent) {
          widget.log.add('${widget.name} got ${event.logicalKey.keyLabel}');
        }
        return KeyEventResult.handled;
      },
      child: SizedBox.expand(
        child: TextButton(
          onPressed: () => widget.log.add('${widget.name} tapped'),
          child: Text(widget.name),
        ),
      ),
    ),
  );
}

void main() {
  late List<String> log;

  setUp(() => log = []);

  setUp(_Page.focusNodes.clear);

  Future<void> show(
    WidgetTester tester,
    String name, {
    bool leavesAtOnce = false,
    bool entersAtOnce = false,
    bool reducedMotion = false,
    bool isLocked = false,
  }) => tester.pumpWidget(
    MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(disableAnimations: reducedMotion),
        child: TickerMode(
          enabled: !isLocked,
          child: RootPageSwitcher(
            leavesAtOnce: leavesAtOnce,
            entersAtOnce: entersAtOnce,
            isLocked: isLocked,
            child: _Page(name, key: ValueKey(name), log: log),
          ),
        ),
      ),
    ),
  );

  Future<void> tapPage(WidgetTester tester) =>
      tester.tapAt(tester.getCenter(find.byType(RootPageSwitcher)));

  bool hasFocus(String name) => _Page.focusNodes[name]!.hasFocus;

  FadeTransition enteringFade(WidgetTester tester) => tester.widget(
    find
        .descendant(
          of: find.byType(RootPageSwitcher),
          matching: find.byType(FadeTransition),
        )
        .first,
  );

  ScaleTransition enteringScale(WidgetTester tester) => tester.widget(
    find
        .descendant(
          of: find.byType(RootPageSwitcher),
          matching: find.byType(ScaleTransition),
        )
        .first,
  );

  final leavingPicture = find.descendant(
    of: find.byType(RootPageSwitcher),
    matching: find.byType(RawImage),
  );

  double leavingOpacity(WidgetTester tester) => tester
      .widget<FadeTransition>(
        find
            .ancestor(of: leavingPicture, matching: find.byType(FadeTransition))
            .first,
      )
      .opacity
      .value;

  void expectAtRest(WidgetTester tester) {
    expect(leavingPicture, findsNothing);
    expect(enteringFade(tester).opacity.value, 1);
    expect(enteringScale(tester).scale.value, 1);
  }

  testWidgets('the first page shows at once', (tester) async {
    await show(tester, 'login');

    expectAtRest(tester);
  });

  testWidgets('the old page fades out first, then the new one fades in as it '
      'grows to its size', (tester) async {
    await show(tester, 'login');
    await show(tester, 'rooms');

    expect(leavingOpacity(tester), 1);
    expect(enteringFade(tester).opacity.value, 0);

    await tester.pump(const Duration(milliseconds: 50));
    expect(
      leavingOpacity(tester),
      closeTo(1 - Easing.emphasizedAccelerate.transform(0.5), 0.001),
    );
    expect(enteringFade(tester).opacity.value, 0);
    expect(enteringScale(tester).scale.value, 0.96);

    await tester.pump(const Duration(milliseconds: 50));
    expect(leavingOpacity(tester), 0);

    await tester.pump(const Duration(milliseconds: 125));
    final entered = Easing.emphasizedDecelerate.transform(0.5);
    expect(enteringFade(tester).opacity.value, closeTo(entered, 0.001));
    expect(
      enteringScale(tester).scale.value,
      closeTo(0.96 + 0.04 * entered, 0.001),
    );

    await tester.pump(const Duration(milliseconds: 126));
    expectAtRest(tester);
  });

  testWidgets('the old page ends at once, and each page starts once', (
    tester,
  ) async {
    await show(tester, 'login');
    await show(tester, 'rooms');

    const once = ['login started', 'rooms started', 'login ended'];
    expect(log, once);
    expect(find.text('login'), findsNothing);

    await tester.pumpAndSettle();
    expect(log, once);
  });

  testWidgets('the new page takes no taps, keys or focus until the switch is '
      'over, and then gets the focus it asked for', (tester) async {
    await show(tester, 'login');
    await tester.pump();
    expect(hasFocus('login'), isTrue);
    await show(tester, 'rooms');
    await tester.pump();

    for (final at in [20, 100, 150]) {
      await tester.pump(const Duration(milliseconds: 50));
      expect(leavingPicture, findsOneWidget, reason: 'at about $at ms');
      await tapPage(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      expect(hasFocus('rooms'), isFalse);
    }
    expect(log.where((entry) => entry.startsWith('rooms ')), ['rooms started']);

    await tester.pump(const Duration(milliseconds: 201));
    await tester.pump();
    expectAtRest(tester);
    expect(hasFocus('rooms'), isTrue);
    await tapPage(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    expect(log, [
      'login started',
      'rooms started',
      'login ended',
      'rooms tapped',
      'rooms got A',
    ]);
  });

  testWidgets('a page that has to enter at once leaves nothing of the one '
      'before on screen', (tester) async {
    await show(tester, 'rooms');
    await show(tester, 'login', entersAtOnce: true);

    expectAtRest(tester);
    expect(find.text('rooms'), findsNothing);
    await tapPage(tester);
    expect(log.last, 'login tapped');
  });

  testWidgets('a page that has to enter at once ends a switch still running', (
    tester,
  ) async {
    await show(tester, 'login');
    await show(tester, 'rooms');
    await tester.pump(const Duration(milliseconds: 50));
    expect(leavingPicture, findsOneWidget);

    await show(tester, 'signed out', entersAtOnce: true);

    expectAtRest(tester);
    expect(tester.hasRunningAnimations, isFalse);
    await tapPage(tester);
    expect(log.last, 'signed out tapped');
  });

  testWidgets('switching accounts quickly lets no tap reach an account before '
      'it shows', (tester) async {
    await show(tester, 'rooms of A');
    await show(tester, 'switching');
    await tester.pump(const Duration(milliseconds: 50));
    await show(tester, 'rooms of B');
    await tester.pump(const Duration(milliseconds: 50));

    await tapPage(tester);
    expect(log.where((entry) => entry.endsWith('tapped')), isEmpty);

    await tester.pumpAndSettle();
    await tapPage(tester);
    expect(log, [
      'rooms of A started',
      'switching started',
      'rooms of A ended',
      'rooms of B started',
      'switching ended',
      'rooms of B tapped',
    ]);
  });

  testWidgets('locking ends a running switch, and one while locked takes no '
      'picture', (tester) async {
    await show(tester, 'login');
    await show(tester, 'rooms');
    await tester.pump(const Duration(milliseconds: 50));

    await show(tester, 'rooms', isLocked: true);
    expectAtRest(tester);

    await show(tester, 'login', isLocked: true);
    expectAtRest(tester);
  });

  testWidgets('the picture is of all that shows with the page when it is '
      'given', (tester) async {
    final screen = GlobalKey();
    Future<void> showOnScreen(String name) => tester.pumpWidget(
      MaterialApp(
        home: SnapshotBoundary(
          key: screen,
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 200,
              height: 100,
              child: RootPageSwitcher(
                screen: screen,
                child: _Page(name, key: ValueKey(name), log: log),
              ),
            ),
          ),
        ),
      ),
    );
    await showOnScreen('login');
    await showOnScreen('rooms');

    final picture = tester.widget<RawImage>(leavingPicture).image!;
    expect(picture.width, 800 * tester.view.devicePixelRatio);
    expect(picture.height, 600 * tester.view.devicePixelRatio);
  });

  testWidgets('a page standing in for the first frame is replaced at once', (
    tester,
  ) async {
    await show(tester, 'startup', leavesAtOnce: true);
    await show(tester, 'rooms');

    expectAtRest(tester);
  });

  testWidgets('under reduced motion pages are replaced at once', (
    tester,
  ) async {
    await show(tester, 'login', reducedMotion: true);
    await show(tester, 'rooms', reducedMotion: true);

    expectAtRest(tester);
    expect(find.text('rooms'), findsOneWidget);
  });

  testWidgets('reducing motion during a switch ends it at once', (
    tester,
  ) async {
    await show(tester, 'login');
    await show(tester, 'rooms');
    await tester.pump(const Duration(milliseconds: 150));

    await show(tester, 'rooms', reducedMotion: true);

    expectAtRest(tester);
  });

  testWidgets('a page that only changes is no switch', (tester) async {
    await tester.pumpWidget(
      MaterialApp(home: RootPageSwitcher(child: Text('one'))),
    );
    await tester.pumpWidget(
      MaterialApp(home: RootPageSwitcher(child: Text('two'))),
    );

    expectAtRest(tester);
  });

  testWidgets('another switch during one starts over from what is on screen', (
    tester,
  ) async {
    await show(tester, 'login');
    await show(tester, 'rooms');
    await tester.pump(const Duration(milliseconds: 200));
    await show(tester, 'switching');

    expect(leavingPicture, findsOneWidget);
    expect(leavingOpacity(tester), 1);
    expect(enteringFade(tester).opacity.value, 0);
    expect(log, [
      'login started',
      'rooms started',
      'login ended',
      'switching started',
      'rooms ended',
    ]);

    await tester.pumpAndSettle();
    expectAtRest(tester);
  });
}
