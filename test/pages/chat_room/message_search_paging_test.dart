import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/pages/chat_room/message_search.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/test_settings.dart';

ChatMessage _result(int index) => ChatMessage(
  id: '\$result$index',
  senderId: '@alice:test',
  senderName: 'Alice',
  body: 'meteor result $index',
  timestamp: DateTime(2026, 10, 30).subtract(Duration(hours: index)),
);

/// Delivers sync state events; the page sends no commands through it.
class _SyncEventsNative extends MeteorNative {
  _SyncEventsNative() : super.forTesting();

  final _events = StreamController<NativeEvent>.broadcast();

  @override
  Stream<NativeEvent> get events => _events.stream;

  void emitSyncState(String state) {
    _events.add(NativeEvent(name: 'sync_state', payload: {'state': state}));
  }

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async => const NativeCommandResult(
    ok: false,
    error: 'not faked',
    json: null,
    bytes: null,
  );
}

Future<int Function()> _pumpSearchWithFailingNextPage(
  WidgetTester tester,
) async {
  tester.view.physicalSize = const Size(800, 600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final settings = createTestSettings();
  addTearDown(settings.dispose);
  var nextPageRequests = 0;
  await tester.pumpWidget(
    AppSettingsScope(
      controller: settings,
      child: MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: RoomMessageSearchPage(
          roomId: '!search:test',
          searchMessages:
              ({
                required roomId,
                required query,
                required filter,
                anchorMessageId,
                required limit,
                required searchBackwardsLimit,
              }) async {
                if (anchorMessageId == null) {
                  return MessageSearchPage(
                    messages: [for (var i = 0; i < limit; i++) _result(i)],
                    reachedStart: false,
                  );
                }
                nextPageRequests++;
                throw const HubException('offline', code: HubErrorCode.network);
              },
        ),
      ),
    ),
  );
  await tester.enterText(find.byType(TextField), 'meteor');
  await tester.pumpAndSettle(const Duration(milliseconds: 300));
  return () => nextPageRequests;
}

void main() {
  testWidgets('sync recovering lets the next scroll request a failed page', (
    tester,
  ) async {
    final native = _SyncEventsNative();
    MeteorNative.instanceForTesting = native;
    addTearDown(() => MeteorNative.instanceForTesting = null);
    final nextPageRequests = await _pumpSearchWithFailingNextPage(tester);

    for (var i = 0; i < 10; i++) {
      await tester.drag(find.byType(ListView), const Offset(0, -400));
      await tester.pumpAndSettle();
    }
    expect(nextPageRequests(), 1);

    native
      ..emitSyncState('connecting')
      ..emitSyncState('idle');
    await tester.pump();
    await tester.drag(find.byType(ListView), const Offset(0, 400));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, -400));
    await tester.pumpAndSettle();
    expect(nextPageRequests(), 2);
  });

  testWidgets('a failed next page is not requested again on every scroll, '
      'but at once on retry', (tester) async {
    MeteorNative.instanceForTesting = _SyncEventsNative();
    addTearDown(() => MeteorNative.instanceForTesting = null);
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    var nextPageRequests = 0;
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: RoomMessageSearchPage(
            roomId: '!search:test',
            searchMessages:
                ({
                  required roomId,
                  required query,
                  required filter,
                  anchorMessageId,
                  required limit,
                  required searchBackwardsLimit,
                }) async {
                  if (anchorMessageId == null) {
                    return MessageSearchPage(
                      messages: [for (var i = 0; i < limit; i++) _result(i)],
                      reachedStart: false,
                    );
                  }
                  nextPageRequests++;
                  throw const HubException(
                    'offline',
                    code: HubErrorCode.network,
                  );
                },
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), 'meteor');
    await tester.pumpAndSettle(const Duration(milliseconds: 300));

    for (var i = 0; i < 10; i++) {
      await tester.drag(find.byType(ListView), const Offset(0, -400));
      await tester.pumpAndSettle();
    }
    expect(nextPageRequests, 1);

    await tester.tap(find.widgetWithText(TextButton, 'Retry'));
    await tester.pumpAndSettle();
    expect(nextPageRequests, 2);
  });
}
