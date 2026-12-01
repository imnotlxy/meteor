import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/notification_defaults.dart';
import 'package:meteor/pages/notification_rules_model.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';

Map<String, Object?> _defaults({bool invites = true}) => {
  'directChats': 'allMessages',
  'groupChats': 'allMessages',
  'roomMentions': true,
  'invites': invites,
  'calls': true,
};

void main() {
  late FakeNative native;
  late NotificationRulesModel model;

  NotificationRulesModel open() => model = NotificationRulesModel(
    const AccountHub(null),
    const AccountEvents(null),
  );

  bool? invites() => model.defaults.value?.switchOf(NotificationSwitch.invites);

  setUp(() {
    native = FakeNative(
      responses: {
        'notification_defaults': _defaults(),
        'set_notification_switch': null,
      },
      failUnanswered: true,
    );
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() {
    model.dispose();
    MeteorNative.instanceForTesting = null;
  });

  test('reads the rules as it opens and follows their changes', () async {
    open();
    expect(model.defaults.hasValue, isFalse);
    expect(model.loadFailed, isFalse);
    await pumpEventQueue();
    expect(invites(), isTrue);

    native.emit('notification_defaults', _defaults(invites: false));
    await pumpEventQueue();
    expect(invites(), isFalse);
  });

  test('what was read does not replace a change that came first', () async {
    final answer = native.gates['notification_defaults'] = Completer<void>();
    open();
    await pumpEventQueue();

    native.emit('notification_defaults', _defaults(invites: false));
    await pumpEventQueue();
    answer.complete();
    await pumpEventQueue();

    expect(invites(), isFalse);
  });

  test('a read that failed shows as failed until a change comes', () async {
    native.responses['notification_defaults'] = commandFailure('no', 'network');
    open();
    await pumpEventQueue();
    expect(model.loadFailed, isTrue);

    native.emit('notification_defaults', _defaults());
    await pumpEventQueue();
    expect(model.loadFailed, isFalse);
    expect(invites(), isTrue);
  });

  test('saves one switch at a time', () async {
    open();
    await pumpEventQueue();
    final saved = native.gates['set_notification_switch'] = Completer<void>();

    final saving = model.setSwitch(NotificationSwitch.invites, false);
    await model.setSwitch(NotificationSwitch.calls, false);
    await pumpEventQueue();
    expect(model.saving.contains(NotificationSwitch.invites), isTrue);
    expect(model.saving.contains(NotificationSwitch.calls), isFalse);
    saved.complete();
    await saving;

    expect(native.argsOf('set_notification_switch'), [
      {'switch': 'invites', 'enabled': false},
    ]);
    expect(model.saving.isEmpty, isTrue);
    expect(model.saveFailure, isNull);
  });

  test('a save that failed says why until the next save or until told to '
      'forget it', () async {
    native.responses['set_notification_switch'] = commandFailure(
      'no',
      'network',
    );
    open();
    await pumpEventQueue();

    await model.setSwitch(NotificationSwitch.invites, false);
    expect(model.saveFailure?.code, HubErrorCode.network);

    model.forgetSaveFailure();
    expect(model.saveFailure, isNull);

    await model.setSwitch(NotificationSwitch.invites, false);
    expect(model.saveFailure, isNotNull);
    native.responses['set_notification_switch'] = null;
    await model.setSwitch(NotificationSwitch.invites, false);
    expect(model.saveFailure, isNull);
  });

  test('an answer that comes once the page is gone tells nobody', () async {
    native.responses['set_notification_switch'] = commandFailure(
      'no',
      'network',
    );
    final saved = native.gates['set_notification_switch'] = Completer<void>();
    open();
    await pumpEventQueue();
    final saving = model.setSwitch(NotificationSwitch.invites, false);
    await pumpEventQueue();
    var notifications = 0;
    model.addListener(() => notifications++);
    model.dispose();

    saved.complete();
    await saving;

    expect(notifications, 0);
    expect(model.saveFailure, isNull);
    open();
  });
}
