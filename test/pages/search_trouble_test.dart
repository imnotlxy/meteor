import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/invite_users_page.dart';
import 'package:meteor/pages/new_chat/discover_page.dart';
import 'package:meteor/pages/new_chat/new_room_page.dart';
import 'package:meteor/pages/new_chat/own_knocks.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/directory_search_error.dart';

import '../support/test_settings.dart';

/// Leaves every command unanswered, as a server in trouble would, and can
/// say that one of them has failed and goes on.
class _TroubledNative extends MeteorNative {
  _TroubledNative() : super.forTesting();

  final _events = StreamController<NativeEvent>.broadcast(sync: true);
  final _requestIds = <String, int>{};
  final retried = <int>[];

  void reportTrouble(String command) => _events.add(
    NativeEvent(
      name: 'command_trouble',
      payload: {
        'requestId': _requestIds[command],
        'errorCode': 'network',
        'message': 'offline',
      },
    ),
  );

  int requestIdOf(String command) => _requestIds[command] ?? 0;

  @override
  Stream<NativeEvent> get events => _events.stream;

  @override
  (Future<NativeCommandResult>, int) reachableCommand(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) {
    final requestId = _requestIds[name] = _requestIds.length + 1;
    return (Completer<NativeCommandResult>().future, requestId);
  }

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) => Completer<NativeCommandResult>().future;

  @override
  void cancelCommand(int requestId) {}

  @override
  void retryCommand(int requestId) => retried.add(requestId);
}

Widget _app(Widget home, AppSettingsController settings) => AppSettingsScope(
  controller: settings,
  child: MaterialApp(
    localizationsDelegates: appLocalizationsDelegates,
    home: home,
  ),
);

void main() {
  late _TroubledNative native;
  late AppSettingsController settings;

  setUp(() {
    native = _TroubledNative();
    MeteorNative.instanceForTesting = native;
    settings = createTestSettings();
  });
  tearDown(() {
    settings.dispose();
    MeteorNative.instanceForTesting = null;
  });

  Future<void> expectErrorInPlaceOfProgress(
    WidgetTester tester,
    String command,
  ) async {
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    native.reportTrouble(command);
    await tester.pump();

    expect(find.byType(DirectorySearchError), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    await tester.ensureVisible(find.text('Retry'));
    await tester.pump();
    await tester.tap(find.text('Retry'));
    await tester.pump();

    expect(native.retried, [native.requestIdOf(command)]);
    expect(find.byType(DirectorySearchError), findsNothing);
  }

  testWidgets('the room directory shows a failure it goes on from', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        DiscoverPage(ownKnocks: () => OwnKnocks(changes: const Stream.empty())),
        settings,
      ),
    );

    await expectErrorInPlaceOfProgress(tester, 'discover_rooms');
  });

  testWidgets('inviting shows a failure the search goes on from', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        const InviteUsersPage(roomId: '!room:hs', roomName: 'Room'),
        settings,
      ),
    );
    await tester.enterText(find.byType(TextField), 'bob');

    await expectErrorInPlaceOfProgress(tester, 'search_direct_chat_users');
  });

  testWidgets('a new room shows a failure the invitee search goes on from', (
    tester,
  ) async {
    await tester.pumpWidget(_app(const NewRoomPage(), settings));
    await tester.enterText(
      find.widgetWithText(TextField, 'Search user to invite'),
      'bob',
    );

    await expectErrorInPlaceOfProgress(tester, 'search_direct_chat_users');
  });
}
