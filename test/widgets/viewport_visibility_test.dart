import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/viewport_visibility.dart';

void main() {
  testWidgets('items count as visible only while inside the viewport', (
    tester,
  ) async {
    final visibility = <int, bool>{};
    final controller = ScrollController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 300,
            child: ListView.builder(
              controller: controller,
              scrollCacheExtent: const ScrollCacheExtent.pixels(1000),
              itemCount: 10,
              itemBuilder: (context, index) => ViewportVisibilityBuilder(
                builder: (context, isVisible) {
                  visibility[index] = isVisible;
                  return SizedBox(height: 200, child: Text('$index'));
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(visibility[0], isTrue);
    expect(visibility[1], isTrue);
    expect(visibility[2], isFalse, reason: 'built in the cache extent only');

    controller.jumpTo(400);
    await tester.pump();
    await tester.pump();

    expect(visibility[0], isFalse);
    expect(visibility[2], isTrue);
  });

  testWidgets('content changing size without scrolling is noticed', (
    tester,
  ) async {
    var isVisible = false;
    var topHeight = 50.0;
    late StateSetter setOuter;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 300,
            child: StatefulBuilder(
              builder: (context, setState) {
                setOuter = setState;
                return ListView(
                  scrollCacheExtent: const ScrollCacheExtent.pixels(1000),
                  children: [
                    SizedBox(height: topHeight),
                    ViewportVisibilityBuilder(
                      builder: (context, visible) {
                        isVisible = visible;
                        return const SizedBox(height: 100);
                      },
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(isVisible, isTrue);

    setOuter(() => topHeight = 600);
    await tester.pump();
    await tester.pump();
    expect(isVisible, isFalse);
  });

  testWidgets('a disabled ticker mode counts as hidden', (tester) async {
    var isVisible = true;
    await tester.pumpWidget(
      MaterialApp(
        home: TickerMode(
          enabled: false,
          child: ViewportVisibilityBuilder(
            builder: (context, visible) {
              isVisible = visible;
              return const SizedBox(height: 100);
            },
          ),
        ),
      ),
    );
    await tester.pump();
    expect(isVisible, isFalse);
  });

  testWidgets('a widget moved into a box not laid out yet is not in view', (
    tester,
  ) async {
    final key = GlobalKey();
    final seen = <bool>[];
    Widget probe() => _ViewportProbe(key: key, onUpdate: seen.add);

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Center(child: SizedBox.square(dimension: 10, child: probe())),
      ),
    );
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: FractionalTranslation(
            translation: const Offset(0.5, 0),
            child: SizedBox.square(dimension: 10, child: probe()),
          ),
        ),
      ),
    );

    expect(tester.takeException(), isNull);
    expect(seen, [false]);
  });
}

/// Asks [isInScrollViewport] each time it is built anew.
class _ViewportProbe extends StatefulWidget {
  const _ViewportProbe({super.key, required this.onUpdate});

  final ValueChanged<bool> onUpdate;

  @override
  State<_ViewportProbe> createState() => _ViewportProbeState();
}

class _ViewportProbeState extends State<_ViewportProbe> {
  @override
  void didUpdateWidget(_ViewportProbe oldWidget) {
    super.didUpdateWidget(oldWidget);
    widget.onUpdate(isInScrollViewport(context));
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}
