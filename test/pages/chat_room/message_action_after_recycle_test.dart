import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_timeline.dart';
import '../../support/app_harness.dart';
import '../../support/builders.dart';
import '../../support/fake_native.dart';

const _roomId = '!recycle:localhost';

/// Answers what the chat room page asks for when it opens, and holds the
/// message report until the test lets it fail.
class _ReportingNative extends FakeNative {
  _ReportingNative() : super(responses: chatRoomResponses);

  final Completer<void> reportArrived = Completer();
  final Completer<void> failReport = Completer();

  @override
  Future<NativeCommandResult> onCommand(
    String name,
    Map<String, Object?> args,
    Uint8List? payload,
  ) async {
    if (name == 'report_message') {
      reportArrived.complete();
      await failReport.future;
      return commandFailure('report rejected');
    }
    return super.onCommand(name, args, payload);
  }
}

final _reported = chatMessage(
  id: 'reported',
  eventId: r'$reported',
  senderId: '@erin:localhost',
  senderName: 'Erin',
  body: 'Buy cheap watches',
  timestamp: DateTime(2026, 1, 1, 10),
);

void main() {
  late Directory dataDir;
  late _ReportingNative native;

  setUp(() async {
    native = _ReportingNative();
    MeteorNative.instanceForTesting = native;
    dataDir = await Directory.systemTemp.createTemp('meteor_recycle_test');
  });
  tearDown(() async {
    MeteorNative.instanceForTesting = null;
    await dataDir.delete(recursive: true);
  });

  testWidgets('a report failing after its message left the list still tells '
      'the user', (tester) async {
    useViewSize(tester, const Size(600, 900));
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    final timeline = FakeTimeline(messages: [_reported]);
    await pumpChatRoom(
      tester,
      roomId: _roomId,
      timeline: timeline,
      settings: settings,
    );
    await tester.pumpAndSettle();

    await tester.longPress(find.textContaining('Buy cheap watches'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Report'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Report'));
    await tester.pump();
    await tester.runAsync(() => native.reportArrived.future);

    timeline.replaceMessages(const []);
    await tester.pumpAndSettle();
    expect(find.textContaining('Buy cheap watches'), findsNothing);

    native.failReport.complete();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();

    expect(find.text('Could not report message'), findsOneWidget);
  });
}
