import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/app_data_directory.dart';

import 'support/headless_device.dart';
import 'support/logging_proxy.dart';
import 'support/notification_process.dart';
import 'support/scenario.dart';

const _keyNewsConnection = 'meteor-push-key-news';
const _appKeysConnection = 'meteor-e2ee';

void main() {
  scenario('a request the notification process took in first reaches the app', (
    scenario,
  ) async {
    final homeserver = scenario.homeserver;
    final me = await homeserver.register('me');
    homeserver.hideOAuth();
    final room = await me.createRoom('Vault');
    await me.enableEncryption(room);
    final unreadable = await me.sendUndecryptable(room, 'session-nobody-has');
    final otherDevice = await HeadlessDevice.logIn(homeserver.url, me);
    addTearDown(otherDevice.close);

    final app = await scenario.launchApp();
    await app.logInWithPassword(homeserver.url, me);
    await otherDevice.waitForOtherDevice();
    await app.waitFor(find.text('Vault'));

    final notifications = await NotificationProcess.start();
    addTearDown(notifications.close);
    final dataDir = await AppDataDirectory.resolve();

    bool isOf(RecordedRequest sync, String connection) =>
        sync.jsonBody?['conn_id'] == connection;
    List<RecordedRequest> syncsOf(String connection) => [
      for (final sync in homeserver.requests.fromApp(
        method: 'POST',
        pathEnding: '/sync',
      ))
        if (isOf(sync, connection)) sync,
    ];
    // The app is cut off from its to-device messages, as it is in the
    // background of a phone, while a push still gets its process through.
    final cutOff = homeserver.requests.refuse(
      (request) =>
          request.path.endsWith('/sync') && isOf(request, _appKeysConnection),
    );
    // The request the app waits with got through before that.
    await me.sendOwnDevicesNothing();
    await app.waitUntil(
      'the app to be cut off from its to-device messages',
      () =>
          syncsOf(_appKeysConnection)
              .any((sync) => sync.status == HttpStatus.serviceUnavailable),
    );

    await otherDevice.requestVerification();
    notifications.fetch(dataDir: dataDir, roomId: room, eventId: unreadable);
    // A process only listens for news of keys after it took in what the
    // server held and still could not read the event.
    await app.waitUntil(
      'the notification process to have taken in the request',
      () => syncsOf(_keyNewsConnection).isNotEmpty,
    );
    // The server gives the request to nobody else, and the app takes what
    // was handed over to it before each of its refused requests.
    await app.waitFor(find.text('Accept'));
    cutOff.stop();

    await app.tap(find.text('Accept').hitTestable());
    await app.tap(find.text('They Match').hitTestable());
    await app.waitFor(find.text('Your other device is now verified.'));
  });
}
