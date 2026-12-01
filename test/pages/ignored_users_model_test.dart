import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/ignored_users_model.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';

void main() {
  late FakeNative native;
  late IgnoredUsersModel model;
  late List<(IgnoredUsersReport, HubException?)> reports;

  IgnoredUsersModel open() {
    reports = [];
    return model = IgnoredUsersModel(
      const AccountHub(null),
      const AccountEvents(null),
    )..onReport = (report, error) => reports.add((report, error));
  }

  setUp(() {
    native = FakeNative(
      responses: {
        'ignored_users': ['@zoe:x', '@adam:x'],
      },
      failUnanswered: true,
    );
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() {
    model.dispose();
    MeteorNative.instanceForTesting = null;
  });

  test('loads the users as it opens, in the order of their IDs', () async {
    open();
    expect(model.userIds.isLoading, isTrue);
    await pumpEventQueue();

    expect(model.userIds.value, ['@adam:x', '@zoe:x']);
    expect(model.userIds.isLoading, isFalse);
  });

  test('a load that failed can be tried again', () async {
    native.responses['ignored_users'] = commandFailure('offline', 'network');
    open();
    await pumpEventQueue();
    expect(model.userIds.error?.code, HubErrorCode.network);
    expect(model.userIds.isLoading, isFalse);

    native.responses['ignored_users'] = ['@adam:x'];
    await model.userIds.load();

    expect(model.userIds.error, isNull);
    expect(model.userIds.value, ['@adam:x']);
  });

  test('follows the changes Rust reports', () async {
    open();
    await pumpEventQueue();

    native.emit('ignored_users', ['@zoe:x', '@mia:x', '@adam:x']);
    await pumpEventQueue();

    expect(model.userIds.value, ['@adam:x', '@mia:x', '@zoe:x']);
  });

  test('a list asked for before a change does not undo the change', () async {
    final answer = native.gates['ignored_users'] = Completer<void>();
    open();
    await pumpEventQueue();

    native.emit('ignored_users', ['@adam:x']);
    await pumpEventQueue();
    expect(model.userIds.isLoading, isFalse);
    answer.complete();
    await pumpEventQueue();

    expect(model.userIds.value, ['@adam:x']);
  });

  test('unblocking takes the user off the list and says so', () async {
    native.responses['set_user_ignored'] = null;
    open();
    await pumpEventQueue();

    await model.unblock('@zoe:x');

    expect(native.argsOf('set_user_ignored'), [
      {'userId': '@zoe:x', 'ignored': false},
    ]);
    expect(model.userIds.value, ['@adam:x']);
    expect(reports, [(IgnoredUsersReport.unblocked, null)]);
    expect(model.unblocking.isEmpty, isTrue);
  });

  test('a second tap while a user is being unblocked asks nothing', () async {
    native.responses['set_user_ignored'] = null;
    final answer = native.gates['set_user_ignored'] = Completer<void>();
    open();
    await pumpEventQueue();

    final first = model.unblock('@zoe:x');
    await model.unblock('@zoe:x');
    expect(model.unblocking.contains('@zoe:x'), isTrue);
    expect(model.unblocking.contains('@adam:x'), isFalse);
    answer.complete();
    await first;

    expect(native.argsOf('set_user_ignored'), hasLength(1));
    expect(reports, hasLength(1));
  });

  test('an unblocking that failed leaves the user and reports why', () async {
    native.responses['set_user_ignored'] = commandFailure('no', 'forbidden');
    open();
    await pumpEventQueue();

    await model.unblock('@zoe:x');

    expect(model.userIds.value, ['@adam:x', '@zoe:x']);
    expect(reports.single.$1, IgnoredUsersReport.unblockFailed);
    expect(reports.single.$2?.code, HubErrorCode.forbidden);
    expect(model.unblocking.isEmpty, isTrue);
  });

  test('an answer that comes once the page is gone tells nobody', () async {
    native.responses['set_user_ignored'] = null;
    final answer = native.gates['set_user_ignored'] = Completer<void>();
    open();
    await pumpEventQueue();
    final unblocking = model.unblock('@zoe:x');
    model.dispose();

    answer.complete();
    await unblocking;

    expect(reports, isEmpty);
    // So that `tearDown` has one to dispose.
    open();
  });
}
