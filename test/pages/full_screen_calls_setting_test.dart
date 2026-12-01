import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/full_screen_calls_setting.dart';

import '../support/app_harness.dart';

class _Access implements FullScreenCallAccess {
  _Access({required this.allows});

  bool allows;
  var opened = 0;

  @override
  Future<bool> allowed() async => allows;

  @override
  Future<void> openSettings() async => opened++;
}

Future<void> _pump(WidgetTester tester, FullScreenCallAccess access) async {
  await pumpApp(
    tester,
    Scaffold(body: FullScreenCallsSetting(access: access)),
    locale: const Locale('en'),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('says nothing while Android lets calls take the screen', (
    tester,
  ) async {
    await _pump(tester, _Access(allows: true));
    expect(find.byType(ListTile), findsNothing);
  });

  testWidgets('leads to the system setting while it does not', (tester) async {
    final access = _Access(allows: false);
    await _pump(tester, access);
    await tester.tap(find.text('Show calls on the full screen'));
    expect(access.opened, 1);
  });

  testWidgets('goes away once the user allowed it there', (tester) async {
    final access = _Access(allows: false);
    await _pump(tester, access);
    access.allows = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.byType(ListTile), findsNothing);
  });
}
