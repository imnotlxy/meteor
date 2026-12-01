import 'dart:async';

import 'package:meteor/models/device_info.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/page_model.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';

/// What the devices page tells the user of.
enum DevicesReport { renamed, renameFailed, logOutFailed, verificationFailed }

/// The account's devices and what the user does with each of them.
///
/// The list is asked for again whenever it may have changed: after each
/// action, when a verification finishes, which changes trust, and when the
/// page says so, as on return from the browser. An older list answering last
/// would bring back a device that was logged out, so only the list asked for
/// last counts.
class DevicesModel extends PageModel<DevicesReport> {
  DevicesModel(
    this._hub,
    AccountEventStreams events, {
    this._canScanQrCodes = canScanQrCodes,
  }) {
    follow(events.verificationStatus, _onVerificationStatus);
    unawaited(devices.load());
    unawaited(_loadLetIn());
  }

  final AccountCommands _hub;
  final Future<bool> Function() _canScanQrCodes;
  final Set<String> _finishedFlowIds = {};

  late final Loaded<List<DeviceInfo>> devices = loaded(_hub.listDevices);

  /// The devices something is being done with.
  late final PendingChanges<String> busy = pendingChanges();

  /// How this device can let a new one in; nothing until the server said,
  /// and nothing when it can't.
  ({bool canScan, bool canShow})? get letIn => _letIn;
  ({bool canScan, bool canShow})? _letIn;

  /// A failure leaves the entry out, as on a server without the feature.
  Future<void> _loadLetIn() async {
    try {
      final support = await _hub.qrLoginSupport();
      final canScan = support.canScan && await _canScanQrCodes();
      if (canScan || support.canShow) {
        update(() => _letIn = (canScan: canScan, canShow: support.canShow));
      }
    } on HubException {
      return;
    }
  }

  /// A finished verification changes trust flags; reload to reflect them.
  void _onVerificationStatus(VerificationStatus status) {
    final newlyFinished = status.flows.where(
      (flow) =>
          flow.state == VerificationFlowState.done &&
          _finishedFlowIds.add(flow.flowId),
    );
    if (newlyFinished.isNotEmpty) {
      unawaited(devices.load());
    }
  }

  Future<void> rename(String deviceId, String displayName) =>
      act(deviceId, DevicesReport.renameFailed, () async {
        await _hub.renameDevice(deviceId: deviceId, displayName: displayName);
        report(DevicesReport.renamed);
      });

  /// Logs [deviceId] out, or says what the server asks for first.
  Future<DeleteDeviceOutcome> delete(String deviceId, {String? password}) =>
      _hub.deleteDevice(deviceId: deviceId, password: password);

  /// Does [action] with [deviceId], which stays busy for as long, reports
  /// [failure] when it fails and asks for the list again in the end. The
  /// action may take as long as the user needs for what it asks them.
  Future<void> act(
    String deviceId,
    DevicesReport failure,
    Future<void> Function() action,
  ) async {
    final outcome = await busy.run(deviceId, action);
    if (outcome.wasDropped) {
      return;
    }
    if (outcome.error case final error?) {
      report(failure, error);
    }
    unawaited(devices.load());
  }

  /// The app-wide verification dialog takes over once the flow exists. A
  /// second request to the same device would make the crypto library cancel
  /// both, so the device stays busy until the first one is out.
  Future<void> verify(String deviceId) async {
    final outcome = await busy.run(
      deviceId,
      () async => _hub.startSasVerification(
        deviceId,
        canScanQrCode: await _canScanQrCodes(),
      ),
    );
    if (outcome.error case final error?) {
      report(DevicesReport.verificationFailed, error);
    }
  }
}
