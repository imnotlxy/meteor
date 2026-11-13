import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/verification_flows_dialog.dart';

import 'support/headless_device.dart';
import 'support/qr_frames.dart';
import 'support/scenario.dart';

void main() {
  scenario('the other device scans the code the app shows in either theme', (
    scenario,
  ) async {
    final homeserver = scenario.homeserver;
    final me = await homeserver.register('me');
    homeserver.hideOAuth();
    final otherDevice = await HeadlessDevice.logIn(homeserver.url, me);
    addTearDown(otherDevice.close);

    final app = await scenario.launchApp();
    await app.logInWithPassword(homeserver.url, me);
    await app.useTheme(ThemeMode.dark, Brightness.dark);
    await otherDevice.waitForOtherDevice();

    await otherDevice.requestVerification(canScanQrCode: true);
    await app.tap(find.text('Accept').hitTestable());
    expect(find.text('Scan their code'), findsNothing);
    final shownCode = find.byType(VerificationQrCodeView);
    Future<List<int>> read() async {
      await app.settle();
      final shown = await app.pixelsOf(shownCode);
      return decodeQrFrame(grayFromRgba(shown.rgba, shown.width, shown.height));
    }

    final inDark = await read();
    await app.useTheme(ThemeMode.light, Brightness.light);
    expect(await read(), inDark);

    expect(await otherDevice.scanQrCode(inDark), 'scanned');
    await app.tap(find.text('Yes').hitTestable());
    await app.waitFor(find.text('Your other device is now verified.'));
  });
}
