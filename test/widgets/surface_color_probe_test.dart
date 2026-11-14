import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/surface_color_probe.dart';

const _red = Color(0xFFFF0000);
const _blue = Color(0xFF0000FF);

void main() {
  final root = GlobalKey();

  Future<Color?> probe(WidgetTester tester, Widget child) async {
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: SizedBox.expand(key: root, child: child),
      ),
    );
    final box = tester.renderObject<RenderBox>(find.byKey(root));
    return surfaceColorAt(box, Offset(box.size.width / 2, 0));
  }

  Widget surface(Color color, {Widget? child}) => DecoratedBox(
    decoration: BoxDecoration(color: color),
    child: child,
  );

  testWidgets('sees the topmost surface', (tester) async {
    expect(
      await probe(
        tester,
        Stack(
          fit: StackFit.expand,
          children: [
            surface(_red),
            const Material(color: _blue),
          ],
        ),
      ),
      _blue,
    );
  });

  testWidgets('sees nothing where no surface is', (tester) async {
    expect(await probe(tester, const Text('only content')), isNull);
  });

  testWidgets('fades a subtree as a whole', (tester) async {
    expect(
      await probe(
        tester,
        surface(
          _red,
          child: Opacity(
            opacity: 0.25,
            child: surface(const Color(0xFF00FF00), child: surface(_blue)),
          ),
        ),
      ),
      Color.alphaBlend(_blue.withValues(alpha: 0.25), _red),
    );
  });

  testWidgets('skips what is offstage or faded out', (tester) async {
    expect(
      await probe(
        tester,
        surface(
          _red,
          child: Stack(
            fit: StackFit.expand,
            children: [
              Offstage(child: surface(_blue)),
              FadeTransition(
                opacity: kAlwaysDismissedAnimation,
                child: surface(_blue),
              ),
            ],
          ),
        ),
      ),
      _red,
    );
  });

  testWidgets('follows a surface where a transform moves it', (tester) async {
    Widget scaled(double scale) => surface(
      _red,
      child: Transform.scale(scale: scale, child: surface(_blue)),
    );

    expect(await probe(tester, scaled(0.9)), _red);
    expect(await probe(tester, scaled(1.1)), _blue);
  });

  testWidgets('puts a foreground decoration over the content', (tester) async {
    expect(
      await probe(
        tester,
        DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: const BoxDecoration(color: _red),
          child: surface(_blue),
        ),
      ),
      _red,
    );
  });
}
