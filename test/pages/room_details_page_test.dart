import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_details_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/room_notification_mode_dialog.dart';

const _roomId = '!room:localhost';

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();
  final savedModes = <String>[];

  @override
  Stream<NativeEvent> get events => _events.stream;

  void emit(String name, Object? payload) {
    _events.add(NativeEvent(name: name, payload: payload));
  }

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    if (name == 'set_room_notification_mode') {
      savedModes.add(args['mode'] as String);
    }
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
        'room_details' => jsonEncode({
          'id': _roomId,
          'name': 'Room',
          'isEncrypted': false,
          'isDirect': false,
          'joinedMembersCount': 3,
          'notificationMode': 'allMessages',
        }),
        _ => null,
      },
      bytes: null,
    );
  }
}

Map<String, Object?> _summary(String notificationMode) => {
  'id': _roomId,
  'name': 'Room',
  'isInvited': false,
  'isEncrypted': false,
  'isPinned': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 3,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'aliases': <String>[],
  'heroNames': <String>[],
  'notificationMode': notificationMode,
};

void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('shows a mode changed on another device and lets the user '
      'restore the previous one', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        locale: Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: RoomDetailsPage(roomId: _roomId, roomName: 'Room'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('All messages'), findsOneWidget);

    native.emit('room_summary', _summary('mute'));
    await tester.pumpAndSettle();
    expect(find.text('Mute'), findsOneWidget);
    expect(find.text('All messages'), findsNothing);

    await tester.tap(find.text('Mute'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<RadioGroup<RoomNotificationMode>>(
            find.byType(RadioGroup<RoomNotificationMode>),
          )
          .groupValue,
      RoomNotificationMode.mute,
    );

    await tester.tap(find.text('All messages'));
    await tester.pumpAndSettle();

    expect(native.savedModes, ['allMessages']);
    expect(find.byType(RoomNotificationModeDialog), findsNothing);
    expect(find.text('All messages'), findsOneWidget);
  });
}
