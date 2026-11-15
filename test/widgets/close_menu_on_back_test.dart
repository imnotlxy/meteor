import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/back_scope.dart';
import 'package:meteor/widgets/menu_icon_button.dart';

void main() {
  late List<String> systemCalls;

  setUp(() {
    systemCalls = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          systemCalls.add(call.method);
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  Widget page(String title) => Scaffold(
    appBar: AppBar(
      title: Text(title),
      actions: [
        MenuIconButton(
          menuChildren: [
            MenuItemButton(onPressed: () {}, child: const Text('Leave')),
          ],
        ),
      ],
    ),
  );

  Future<void> openMenu(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    expect(find.text('Leave'), findsOneWidget);
  }

  testWidgets('back closes an open menu and leaves the page as it is', (
    tester,
  ) async {
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigator, home: page('Rooms')),
    );
    unawaited(
      navigator.currentState!.push(
        MaterialPageRoute<void>(builder: (_) => page('Lobby')),
      ),
    );
    await tester.pumpAndSettle();
    await openMenu(tester);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(find.text('Leave'), findsNothing);
    expect(find.text('Lobby'), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(find.text('Rooms'), findsOneWidget);
  });

  testWidgets('back closes an open menu of the first page instead of the app', (
    tester,
  ) async {
    await tester.pumpWidget(MaterialApp(home: page('Rooms')));
    await openMenu(tester);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(find.text('Leave'), findsNothing);
    expect(systemCalls, isNot(contains('SystemNavigator.pop')));

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(systemCalls, contains('SystemNavigator.pop'));
  });

  testWidgets('a page answering back hears nothing while its menu is open', (
    tester,
  ) async {
    var pageBacks = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: BackScope(
          canPop: false,
          onBack: () => pageBacks++,
          child: page('Space'),
        ),
      ),
    );
    await openMenu(tester);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(find.text('Leave'), findsNothing);
    expect(pageBacks, 0);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(pageBacks, 1);
  });

  testWidgets('on iOS an open menu leaves the swipe back to the page', (
    tester,
  ) async {
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigator, home: page('Rooms')),
    );
    unawaited(
      navigator.currentState!.push(
        MaterialPageRoute<void>(builder: (_) => page('Lobby')),
      ),
    );
    await tester.pumpAndSettle();
    await openMenu(tester);

    final route = ModalRoute.of(tester.element(find.text('Lobby')))!;
    expect(route.popDisposition, RoutePopDisposition.pop);

    await tester.dragFrom(const Offset(5, 300), const Offset(500, 0));
    await tester.pumpAndSettle();

    expect(find.text('Lobby'), findsNothing);
    expect(find.text('Rooms'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
