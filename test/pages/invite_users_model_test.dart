import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/invite_users_model.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';

void main() {
  late FakeNative native;
  late InviteUsersModel model;
  late List<(InviteReport, HubException?)> reports;

  InviteUsersModel open() {
    reports = [];
    return model = InviteUsersModel(const AccountHub(null), '!room:x')
      ..onReport = (report, error) => reports.add((report, error));
  }

  setUp(() {
    native = FakeNative(
      responses: {'invite_user_to_room': null},
      failUnanswered: true,
    );
    MeteorNative.instanceForTesting = native;
    open();
  });
  tearDown(() {
    model.dispose();
    MeteorNative.instanceForTesting = null;
  });

  test('invites a user and remembers that it did', () async {
    await model.invite('@bob:x');

    expect(native.argsOf('invite_user_to_room'), [
      {'roomId': '!room:x', 'userId': '@bob:x'},
    ]);
    expect(model.isInvited('@bob:x'), isTrue);
    expect(model.isInvited('@carol:x'), isFalse);
    expect(reports, [((userId: '@bob:x', sent: true), null)]);
  });

  test('an invitation whose answer the end of the session cut short is '
      'neither sent nor failed to anyone', () async {
    native.responses['invite_user_to_room'] = commandFailure(
      'over',
      'sessionEnded',
    );

    await model.invite('@bob:x');

    expect(reports, isEmpty);
    expect(model.isInvited('@bob:x'), isFalse);
    expect(model.inviting.isEmpty, isTrue);
  });

  test('invites nobody twice, neither while inviting nor after', () async {
    final answer = native.gates['invite_user_to_room'] = Completer<void>();

    final inviting = model.invite('@bob:x');
    await model.invite('@bob:x');
    expect(model.inviting.contains('@bob:x'), isTrue);
    expect(model.inviting.contains('@carol:x'), isFalse);
    answer.complete();
    await inviting;
    await model.invite('@bob:x');

    expect(native.argsOf('invite_user_to_room'), hasLength(1));
    expect(reports, hasLength(1));
    expect(model.inviting.isEmpty, isTrue);
  });

  test('an invitation that failed is reported and can be sent again', () async {
    native.responses['invite_user_to_room'] = commandFailure('no', 'forbidden');

    await model.invite('@bob:x');

    expect(model.isInvited('@bob:x'), isFalse);
    expect(reports.single.$1, (userId: '@bob:x', sent: false));
    expect(reports.single.$2?.code, HubErrorCode.forbidden);

    native.responses['invite_user_to_room'] = null;
    await model.invite('@bob:x');
    expect(model.isInvited('@bob:x'), isTrue);
  });

  test('an answer that comes once the page is gone tells nobody', () async {
    final answer = native.gates['invite_user_to_room'] = Completer<void>();
    final inviting = model.invite('@bob:x');
    model.dispose();

    answer.complete();
    await inviting;

    expect(reports, isEmpty);
    open();
  });
}
