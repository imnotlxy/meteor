import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/main.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/widgets/verification_flows_dialog.dart';

import 'support/builders.dart';
import 'support/fake_native.dart';
import 'support/test_settings.dart';

const _first = 'first';
const _second = 'second';

Map<String, Object?> _flow(
  String flowId,
  String state, {
  String userId = '@first:localhost',
  bool weStarted = true,
  List<Object?> emojis = const [],
  Map<String, Object?>? qrCode,
}) => {
  'userId': userId,
  'deviceId': 'PHONE',
  'flowId': flowId,
  'weStarted': weStarted,
  'isSelfVerification': userId == '@first:localhost',
  'state': state,
  'canStart': false,
  'canScanQrCode': false,
  'emojis': emojis,
  'qrCode': ?qrCode,
};

Map<String, Object?> _status(List<Map<String, Object?>> flows) => {
  ...noVerifications,
  'flows': flows,
};

/// One of each kind the first account may have under way, and one that is
/// over and only waits to be dismissed.
final _flowsOfFirst = [
  _flow('requested-of-us', 'requested', weStarted: false),
  _flow(
    'comparing-with-friend',
    'readyToCompare',
    userId: '@friend:localhost',
    emojis: [
      {'symbol': '🚀', 'description': 'Rocket'},
    ],
  ),
  _flow(
    'showing-a-code',
    'showingQrCode',
    qrCode: {
      'size': 21,
      'modules': [
        for (var index = 0; index < 21 * 21; index++) index.isEven ? '1' : '0',
      ].join(),
    },
  ),
  _flow('waiting-for-friend', 'requested', userId: '@friend:localhost'),
  _flow('over-already', 'done'),
];

const _underWay = {
  'requested-of-us',
  'comparing-with-friend',
  'showing-a-code',
  'waiting-for-friend',
};

/// Answers each account with its own: [of] by account and command name,
/// before what [FakeNative.responses] has for every account.
class _Accounts extends FakeNative {
  _Accounts()
    : super(
        responses: {
          ...chatRoomResponses,
          'space_list': <Object>[],
          'account_management': {'isExternal': false},
          'user_presences': <Object>[],
          'transfer_list': <Object>[],
          'all_typing_users': <Object>[],
          'recent_emoji': <Object>[],
          'account_info': {
            'matrixId': '@someone:localhost',
            'displayName': 'Someone',
          },
        },
        failUnanswered: true,
      );

  /// A JSON value or a [NativeCommandResult] returned as is.
  final Map<(String, String), Object?> of = {};

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    commands.add((
      name: name,
      args: args,
      payload: payload,
      accountId: accountId,
    ));
    final key = (accountId ?? '', name);
    if (!of.containsKey(key)) return onCommand(name, args, payload);
    return switch (of[key]) {
      final NativeCommandResult result => result,
      final value => commandAnswer(value),
    };
  }
}

/// Switching to another account cancels the verifications the account
/// switched away from has under way, and nothing of them stays on screen.
void main() {
  late _Accounts native;

  setUp(() {
    native = _Accounts()
      ..setRooms([roomJson(id: '!lab:localhost', name: 'Rocket lab')], _first)
      ..setRooms([roomJson(id: '!pad:localhost', name: 'Launch pad')], _second)
      ..of[(_first, 'verification_status')] = _status(_flowsOfFirst)
      ..of[(_first, 'cancel_sas_verification')] = null
      ..of[(_second, 'verification_status')] = noVerifications;
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  /// Not until nothing moves any more: the dialog and the page between two
  /// sessions spin for as long as they show.
  Future<void> deliver(WidgetTester tester) async {
    await tester.idle();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> launch(WidgetTester tester) async {
    tester.view
      ..physicalSize = const Size(1400, 900)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MainApp(
        dataDir: '/unused',
        settings: createTestSettings(),
        initialFonts: const AppFonts(emoji: 'emoji', monospace: 'monospace'),
      ),
    );
  }

  Future<void> start(WidgetTester tester, String account) async {
    native
      ..emit('foreground_account', account)
      ..emit('session_restored', true);
    await deliver(tester);
    expect(find.byType(RoomListPage), findsOneWidget);
  }

  Future<void> firstVerifying(WidgetTester tester) async {
    await launch(tester);
    await start(tester, _first);
    expect(find.byType(VerificationFlowsDialog), findsOneWidget);
    expect(find.text('🚀'), findsOneWidget);
    native.commands.clear();
  }

  Future<void> switchToSecond(
    WidgetTester tester, {
    bool signedOut = false,
  }) async {
    native
      ..emit('account_switching', {'signedOut': signedOut})
      ..emit('foreground_account', null);
    await deliver(tester);
    await start(tester, _second);
  }

  Set<(String?, String)> cancelled() => {
    for (final command in native.commands)
      if (command.name == 'cancel_sas_verification')
        (command.accountId, command.args['flowId']! as String),
  };

  void expectNothingOfFirstShown(WidgetTester tester) {
    expect(find.byType(VerificationFlowsDialog), findsNothing);
    expect(find.text('🚀'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    expect(find.text('Launch pad'), findsOneWidget);
    expect(tester.takeException(), isNull);
  }

  testWidgets('a switch cancels every verification under way of the account '
      'switched away from, and closes its dialog', (tester) async {
    await firstVerifying(tester);

    await switchToSecond(tester);

    expect(cancelled(), {for (final flow in _underWay) (_first, flow)});
    expectNothingOfFirstShown(tester);
  });

  testWidgets('the account switched away from having stopped already, as on '
      'a phone, is no failure', (tester) async {
    await firstVerifying(tester);
    native.of[(_first, 'cancel_sas_verification')] = commandFailure(
      'The account the command was issued for has ended',
      'sessionEnded',
    );

    await switchToSecond(tester);

    expect(cancelled(), {for (final flow in _underWay) (_first, flow)});
    expectNothingOfFirstShown(tester);
  });

  testWidgets('a verification of the account switched away from that ends '
      'after the switch tells the next account nothing', (tester) async {
    await firstVerifying(tester);

    await switchToSecond(tester);
    native.emit(
      'verification_status',
      _status([
        for (final flow in _flowsOfFirst)
          {
            ...flow,
            'state': 'cancelled',
            'cancellation': {
              'userId': flow['userId'],
              'flowId': flow['flowId'],
              'isSelfVerification': flow['isSelfVerification'],
              'cancelledByUs': false,
              'code': 'timeout',
              'reason': 'The other side took too long.',
            },
          },
      ]),
      _first,
    );
    await deliver(tester);

    expectNothingOfFirstShown(tester);
  });

  testWidgets('an account that signed out leaves its verifications to end '
      'with it', (tester) async {
    await firstVerifying(tester);

    await switchToSecond(tester, signedOut: true);

    expect(cancelled(), isEmpty);
    expectNothingOfFirstShown(tester);
  });
}
