import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/route_on_top.dart';

class _OnTopProbe extends StatelessWidget {
  const _OnTopProbe(this.seen);

  final List<bool> seen;

  @override
  Widget build(BuildContext context) {
    seen.add(isRouteOnTop(context));
    return const SizedBox.expand();
  }
}

void main() {
  testWidgets('a page in a nested navigator is covered by a page over the '
      'whole window', (tester) async {
    final seen = <bool>[];
    final root = GlobalKey<NavigatorState>();
    final nested = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: root,
        home: EnclosingRouteScope(
          child: Navigator(
            key: nested,
            onGenerateInitialRoutes: (navigator, initialRoute) => [
              MaterialPageRoute<void>(builder: (context) => _OnTopProbe(seen)),
            ],
          ),
        ),
      ),
    );
    expect(seen.last, isTrue);

    root.currentState!.push(
      MaterialPageRoute<void>(builder: (context) => const Text('Gallery')),
    );
    await tester.pumpAndSettle();
    expect(seen.last, isFalse);

    root.currentState!.pop();
    await tester.pumpAndSettle();
    expect(seen.last, isTrue);

    nested.currentState!.push(
      MaterialPageRoute<void>(builder: (context) => const Text('Details')),
    );
    await tester.pumpAndSettle();
    expect(seen.last, isFalse);
  });
}
