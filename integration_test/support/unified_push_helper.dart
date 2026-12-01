import 'dart:io';

import 'package:dbus/dbus.dart';

import 'e2e_environment.dart';
import 'meteor_app.dart';
import 'test_distributor.dart';

/// Has the sandbox's session bus start the helper for calls to the app's
/// name, as the Flatpak's exported service file does. Outside the Flatpak it
/// shows notifications through `org.freedesktop.Notifications`. Every start
/// is noted on the way, for [unifiedPushHelperStarts].
Future<void> installUnifiedPushHelper(String dataDir) async {
  final services = E2eEnvironment.busServices;
  await services.create(recursive: true);
  if (_starts.existsSync()) _starts.deleteSync();
  final starting = File('${services.path}/meteor-unifiedpush-starting.sh');
  await starting.writeAsString(
    'echo started >> ${_starts.path}\n'
    'exec ${E2eEnvironment.unifiedPushHelper} --data-dir $dataDir\n',
  );
  await File('${services.path}/cc.lxy.meteor.UnifiedPush.service')
      .writeAsString(
        '[D-BUS Service]\n'
        'Name=cc.lxy.meteor.UnifiedPush\n'
        'Exec=/bin/sh ${starting.path}\n',
      );
  final bus = DBusClient.session();
  try {
    await bus.callMethod(
      destination: 'org.freedesktop.DBus',
      path: DBusObjectPath('/org/freedesktop/DBus'),
      interface: 'org.freedesktop.DBus',
      name: 'ReloadConfig',
      replySignature: DBusSignature(''),
    );
  } finally {
    await bus.close();
  }
}

File get _starts =>
    File('${E2eEnvironment.busServices.path}/meteor-unifiedpush-starts');

/// How often the bus started the helper so far.
int unifiedPushHelperStarts() {
  try {
    return _starts.readAsLinesSync().length;
  } on FileSystemException {
    return 0;
  }
}

/// The homeserver's push of [eventId] in [roomId], once the gateway took it
/// in.
Future<Map<String, Object?>> pushFor(
  MeteorApp app,
  LocalPushServer server,
  String roomId,
  String eventId,
) async {
  bool ofEvent(Map<String, Object?> body) => switch (body) {
    {
      'notification': {
        'room_id': final String room,
        'event_id': final String event,
      },
    } =>
      room == roomId && event == eventId,
    _ => false,
  };
  await app.waitUntil(
    'the homeserver pushing $eventId',
    () => server.notifies.any(ofEvent),
  );
  return server.notifies.lastWhere(ofEvent);
}

bool unifiedPushHelperRuns() {
  final helper = E2eEnvironment.unifiedPushHelper;
  for (final entry in Directory('/proc').listSync()) {
    final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (int.tryParse(name) == null) continue;
    try {
      final cmdline = File('${entry.path}/cmdline').readAsStringSync();
      if (cmdline.split('\u0000').contains(helper)) return true;
    } on FileSystemException {
      continue;
    }
  }
  return false;
}
