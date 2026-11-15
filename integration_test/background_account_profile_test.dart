import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/account_switcher.dart';

import 'support/scenario.dart';

const _green = (40, 160, 90);
const _red = (200, 40, 40);

List<int> _solidAvatar((int, int, int) color) {
  final (red, green, blue) = color;
  final avatar = img.Image(width: 128, height: 128)
    ..clear(img.ColorRgb8(red, green, blue));
  return img.encodePng(avatar);
}

bool _near(Color shown, (int, int, int) color) {
  final (red, green, blue) = color;
  int channel(double value) => (value * 255).round();
  return (channel(shown.r) - red).abs() < 8 &&
      (channel(shown.g) - green).abs() < 8 &&
      (channel(shown.b) - blue).abs() < 8;
}

void main() {
  scenario('an account that never came to the front shows its name and avatar '
      'in the switcher, and the avatar it changes to', (scenario) async {
    final me = await scenario.homeserver.register('me');
    final other = await scenario.homeserver.register('other');
    await other.setDisplayName('Night Shift');
    await other.setAvatar(
      await other.uploadMedia(_solidAvatar(_green), contentType: 'image/png'),
    );
    await other.createRoom('Night desk');
    await me.createRoom('Rocket lab');

    final app = await scenario.launchApp(signedInAs: me, alsoSignedIn: [other]);
    await app.waitFor(find.text('Rocket lab'));

    await app.tap(find.byType(AccountSwitcherButton));
    final tile = find.widgetWithText(ListTile, other.userId);
    await app.waitFor(
      find.descendant(of: tile, matching: find.text('Night Shift')),
    );
    final avatar = find.descendant(
      of: tile,
      matching: find.byWidgetPredicate(
        (widget) => widget is RawImage && widget.image != null,
      ),
    );
    Future<bool> shows((int, int, int) color) async =>
        avatar.tryEvaluate() &&
        _near(await app.colorAt(app.rectOf(avatar).center), color);
    await app.waitUntil('the first avatar on the screen', () => shows(_green));
    await app.shot('switcher');
    // A phone syncs only the account in front (SyncPolicy), and hears of the
    // others only through push, which carries no profile changes.
    if (Platform.isAndroid || Platform.isIOS) {
      return;
    }

    await other.setAvatar(
      await other.uploadMedia(_solidAvatar(_red), contentType: 'image/png'),
    );
    await app.waitUntil('the new avatar on the screen', () => shows(_red));
    await app.shot('switcher-new-avatar');
  });
}
