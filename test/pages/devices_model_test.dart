import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/device_info.dart';
import 'package:meteor/pages/devices_model.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';

Map<String, Object?> _device(String id, {bool isCurrentDevice = false}) => {
  'deviceId': id,
  'displayName': 'Device $id',
  'lastSeenIp': null,
  'lastSeenTs': null,
  'isCurrentDevice': isCurrentDevice,
  'hasEncryptionKeys': true,
  'isVerified': false,
  'isCrossSigned': false,
};

Map<String, Object?> _status(String flowId, String state) => {
  'ownDeviceStatus': 'verified',
  'recoveryState': 'disabled',
  'keyBackupState': 'notSetUp',
  'devices': <Object>[],
  'flows': [
    {
      'userId': '@me:x',
      'deviceId': 'OTHER',
      'flowId': flowId,
      'weStarted': true,
      'isSelfVerification': true,
      'state': state,
      'canStart': false,
      'canScanQrCode': false,
      'emojis': <Object>[],
    },
  ],
};

void main() {
  late FakeNative native;
  late DevicesModel model;
  late List<(DevicesReport, HubException?)> reports;

  DevicesModel open({bool canScan = false}) {
    reports = [];
    return model = DevicesModel(
      const AccountHub(null),
      const AccountEvents(null),
      canScanQrCodes: () async => canScan,
    )..onReport = (report, error) => reports.add((report, error));
  }

  List<String> ids() => [
    for (final device in model.devices.value ?? const <DeviceInfo>[])
      device.deviceId,
  ];

  setUp(() {
    native = FakeNative(
      responses: {
        'list_devices': [
          _device('CURRENT', isCurrentDevice: true),
          _device('OTHER'),
        ],
        'qr_login_support': {'canScan': true, 'canShow': false},
      },
      failUnanswered: true,
    );
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() {
    model.dispose();
    MeteorNative.instanceForTesting = null;
  });

  test('loads the devices as it opens', () async {
    open();
    expect(model.devices.hasValue, isFalse);
    await pumpEventQueue();

    expect(ids(), ['CURRENT', 'OTHER']);
  });

  test('keeps the devices it has when asking again fails', () async {
    open();
    await pumpEventQueue();
    native.responses['list_devices'] = commandFailure('offline', 'network');

    await model.devices.load();

    expect(ids(), ['CURRENT', 'OTHER']);
    expect(model.devices.error?.code, HubErrorCode.network);
  });

  test('an older list answering last does not bring a device back', () async {
    open();
    await pumpEventQueue();
    final older = native.gates['list_devices'] = Completer<void>();
    final asked = model.devices.load();
    await pumpEventQueue();
    native
      ..gates.remove('list_devices')
      ..responses['list_devices'] = [_device('CURRENT', isCurrentDevice: true)];
    await model.devices.load();
    expect(ids(), ['CURRENT']);

    native.responses['list_devices'] = [
      _device('CURRENT', isCurrentDevice: true),
      _device('OTHER'),
    ];
    older.complete();
    await asked;

    expect(ids(), ['CURRENT']);
  });

  test('offers to let a device in only by what this one can do', () async {
    open();
    await pumpEventQueue();
    expect(model.letIn, isNull);
    model.dispose();

    open(canScan: true);
    await pumpEventQueue();
    expect(model.letIn, (canScan: true, canShow: false));
    model.dispose();

    native.responses['qr_login_support'] = commandFailure('no', 'unsupported');
    open(canScan: true);
    await pumpEventQueue();
    expect(model.letIn, isNull);
  });

  test('a verification that finished loads the devices again, once', () async {
    open();
    await pumpEventQueue();
    final before = native.argsOf('list_devices').length;

    native.emit('verification_status', _status(r'$flow', 'requested'));
    await pumpEventQueue();
    expect(native.argsOf('list_devices'), hasLength(before));

    native.emit('verification_status', _status(r'$flow', 'done'));
    await pumpEventQueue();
    native.emit('verification_status', _status(r'$flow', 'done'));
    await pumpEventQueue();

    expect(native.argsOf('list_devices'), hasLength(before + 1));
  });

  test('renaming says so and loads the devices again', () async {
    native.responses['rename_device'] = null;
    open();
    await pumpEventQueue();
    final before = native.argsOf('list_devices').length;

    await model.rename('OTHER', 'Laptop');
    await pumpEventQueue();

    expect(native.argsOf('rename_device'), [
      {'deviceId': 'OTHER', 'displayName': 'Laptop'},
    ]);
    expect(reports, [(DevicesReport.renamed, null)]);
    expect(native.argsOf('list_devices'), hasLength(before + 1));
    expect(model.busy.isEmpty, isTrue);
  });

  test('a rename that failed reports why and still loads again', () async {
    native.responses['rename_device'] = commandFailure('no', 'forbidden');
    open();
    await pumpEventQueue();
    final before = native.argsOf('list_devices').length;

    await model.rename('OTHER', 'Laptop');
    await pumpEventQueue();

    expect(reports.single.$1, DevicesReport.renameFailed);
    expect(reports.single.$2?.code, HubErrorCode.forbidden);
    expect(native.argsOf('list_devices'), hasLength(before + 1));
  });

  test('a device is busy for as long as what is done with it takes, and '
      'nothing else starts with it', () async {
    open();
    await pumpEventQueue();
    final asking = Completer<void>();
    var second = false;

    final acting = model.act(
      'OTHER',
      DevicesReport.logOutFailed,
      () => asking.future,
    );
    await model.act(
      'OTHER',
      DevicesReport.logOutFailed,
      () async => second = true,
    );
    expect(model.busy.contains('OTHER'), isTrue);
    expect(model.busy.contains('CURRENT'), isFalse);
    expect(second, isFalse);

    asking.complete();
    await acting;
    expect(model.busy.isEmpty, isTrue);
  });

  test('asks for one verification of a device at a time', () async {
    native.responses['start_sas_verification'] = r'$flow';
    final sent = native.gates['start_sas_verification'] = Completer<void>();
    open(canScan: true);
    await pumpEventQueue();

    final first = model.verify('OTHER');
    await model.verify('OTHER');
    await pumpEventQueue();
    expect(model.busy.contains('OTHER'), isTrue);
    sent.complete();
    await first;

    expect(native.argsOf('start_sas_verification'), [
      {'deviceId': 'OTHER', 'canScanQrCode': true},
    ]);
    expect(model.busy.isEmpty, isTrue);
    expect(reports, isEmpty);
  });

  test('a verification or a change whose answer the end of the session cut '
      'short is reported as nothing', () async {
    final sessionEnded = commandFailure('over', 'sessionEnded');
    native.responses['start_sas_verification'] = sessionEnded;
    native.responses['rename_device'] = sessionEnded;
    open();
    await pumpEventQueue();

    await model.verify('OTHER');
    await model.rename('OTHER', 'Laptop');

    expect(reports, isEmpty);
  });

  test('a verification that could not start is reported', () async {
    native.responses['start_sas_verification'] = commandFailure('no');
    open();
    await pumpEventQueue();

    await model.verify('OTHER');

    expect(reports.single.$1, DevicesReport.verificationFailed);
  });

  test(
    'what ends once the page is gone reports nothing and loads nothing',
    () async {
      native.responses['rename_device'] = null;
      final renamed = native.gates['rename_device'] = Completer<void>();
      open();
      await pumpEventQueue();
      final renaming = model.rename('OTHER', 'Laptop');
      await pumpEventQueue();
      final before = native.argsOf('list_devices').length;
      model.dispose();

      renamed.complete();
      await renaming;
      await pumpEventQueue();

      expect(reports, isEmpty);
      expect(native.argsOf('list_devices'), hasLength(before));
      open();
    },
  );
}
