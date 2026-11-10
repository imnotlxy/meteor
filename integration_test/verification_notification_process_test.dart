import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/app_data_directory.dart';

import 'support/headless_device.dart';
import 'support/notification_process.dart';
import 'support/scenario.dart';

const _keyNewsConnection = 'meteor-push-key-news';

void main() {
  scenario(
    'a verification goes through while a notification process is after keys',
    (scenario) async {
      final homeserver = scenario.homeserver;
      final me = await homeserver.register('me');
      homeserver.hideOAuth();
      final room = await me.createRoom('Vault');
      await me.enableEncryption(room);
      final unreadable = [
        for (final session in ['first', 'second', 'third'])
          await me.sendUndecryptable(room, 'session-nobody-has-the-$session'),
      ];
      final otherDevice = await HeadlessDevice.logIn(homeserver.url, me);
      addTearDown(otherDevice.close);

      final app = await scenario.launchApp();
      await app.logInWithPassword(homeserver.url, me);
      await otherDevice.waitForOtherDevice();
      await app.waitFor(find.text('Vault'));

      final notifications = await NotificationProcess.start();
      addTearDown(notifications.close);
      final dataDir = await AppDataDirectory.resolve();

      await otherDevice.requestVerification();
      await app.tap(find.text('Accept').hitTestable());
      await app.waitFor(find.text('They Match').hitTestable());
      for (final eventId in unreadable) {
        notifications.fetch(dataDir: dataDir, roomId: room, eventId: eventId);
      }
      // A process only listens for news of keys after it went for the crypto
      // store itself and still could not read the event.
      await app.waitUntil(
        'the notification process to have gone for the keys',
        () => homeserver.requests
            .fromApp(method: 'POST', pathEnding: '/sync')
            .any((sync) => sync.jsonBody?['conn_id'] == _keyNewsConnection),
      );

      await app.tap(find.text('They Match').hitTestable());
      await app.waitFor(find.text('Your other device is now verified.'));
    },
  );
}
