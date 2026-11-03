import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/room_notification_mode_dialog.dart';

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();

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
    return NativeCommandResult(ok: true, error: null, json: null, bytes: null);
  }
}

Map<String, Object?> _room(String id, String notificationMode) => {
  'id': id,
  'name': 'Room',
  'isInvited': false,
  'isEncrypted': false,
  'isPinned': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 3,
  'joinedMembersCount': 3,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': false,
  'aliases': <String>[],
  'heroNames': <String>[],
  'notificationMode': notificationMode,
};

void main() {
  late Directory dataDir;
  late AppSettingsController settings;
  late _FakeNative native;

  setUp(() async {
    dataDir = await Directory.systemTemp.createTemp('meteor_room_notif_dialog');
    settings = AppSettingsController(dataDir: dataDir.path);
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() async {
    MeteorNative.instanceForTesting = null;
    settings.dispose();
    await dataDir.delete(recursive: true);
  });

  Future<Future<RoomNotificationMode?>> openDialog(
    WidgetTester tester, {
    required RoomNotificationModeSaver save,
  }) async {
    late BuildContext context;
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (builderContext) {
              context = builderContext;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    final result = showRoomNotificationModeDialog(
      context,
      roomId: '!room:localhost',
      currentMode: RoomNotificationMode.allMessages,
      save: save,
    );
    await tester.pumpAndSettle();
    return result;
  }

  RoomNotificationMode? selectedMode(WidgetTester tester) {
    return tester
        .widget<RadioGroup<RoomNotificationMode>>(
          find.byType(RadioGroup<RoomNotificationMode>),
        )
        .groupValue;
  }

  testWidgets('saves the picked mode before closing', (tester) async {
    final saved = <(String, RoomNotificationMode)>[];
    final result = await openDialog(
      tester,
      save: (roomId, mode) async => saved.add((roomId, mode)),
    );

    await tester.tap(find.text('Mute'));
    await tester.pumpAndSettle();

    expect(saved, [('!room:localhost', RoomNotificationMode.mute)]);
    expect(await result, RoomNotificationMode.mute);
    expect(find.byType(RoomNotificationModeDialog), findsNothing);
  });

  testWidgets('keeps showing the previous mode while saving and after a '
      'failure', (tester) async {
    final pending = Completer<void>();
    final result = await openDialog(tester, save: (_, _) => pending.future);

    await tester.tap(find.text('Mentions only'));
    await tester.pump();
    expect(selectedMode(tester), RoomNotificationMode.allMessages);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    pending.completeError(
      const HubException('push rules', code: HubErrorCode.network),
    );
    await tester.pumpAndSettle();

    expect(find.byType(RoomNotificationModeDialog), findsOneWidget);
    expect(selectedMode(tester), RoomNotificationMode.allMessages);
    expect(
      find.textContaining('Could not change notifications for this room'),
      findsOneWidget,
    );
    expect(find.textContaining('push rules'), findsNothing);

    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(await result, isNull);
  });

  testWidgets('follows a mode changed on another device and saves picking '
      'the mode it was opened with', (tester) async {
    final saved = <RoomNotificationMode>[];
    final result = await openDialog(
      tester,
      save: (_, mode) async => saved.add(mode),
    );

    native.emit('room_list', [_room('!room:localhost', 'mute')]);
    native.emit('room_summary', _room('!other:localhost', 'mentionsOnly'));
    await tester.pumpAndSettle();
    expect(selectedMode(tester), RoomNotificationMode.mute);

    await tester.tap(find.text('All messages'));
    await tester.pumpAndSettle();

    expect(saved, [RoomNotificationMode.allMessages]);
    expect(await result, RoomNotificationMode.allMessages);
  });

  group('with notifications turned off globally', () {
    setUp(() => settings.setNotificationsEnabled(false));

    testWidgets('explains that the global switch wins', (tester) async {
      await openDialog(tester, save: (_, _) async {});

      expect(
        find.text(
          'Notifications are turned off in Settings, so no room notifies.',
        ),
        findsOneWidget,
      );
    });
  });
}
