import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';

import 'support/headless_device.dart';
import 'support/qr_frames.dart';
import 'support/scenario.dart';

void main() {
  scenario('the app scans the code its other device shows', (scenario) async {
    final camera = HeldUpQrCamera();
    QrCameraBackend.debugOverride = camera;
    final homeserver = scenario.homeserver;
    final me = await homeserver.register('me');
    homeserver.hideOAuth();
    final otherDevice = await HeadlessDevice.logIn(homeserver.url, me);
    addTearDown(otherDevice.close);

    final app = await scenario.launchApp();
    await app.logInWithPassword(homeserver.url, me);
    await otherDevice.waitForOtherDevice();

    await otherDevice.requestVerification();
    await app.tap(find.text('Accept').hitTestable());
    await app.tap(find.text('Scan their code').hitTestable());
    await app.waitUntil('the camera to open', () => camera.isOpen);
    await camera.holdUp(paintQrModules(await otherDevice.shownQrCode()));

    await app.waitFor(find.text('Your other device is now verified.'));
  });
}
