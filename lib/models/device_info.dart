import 'package:meteor/models/generated/devices.g.dart';

export 'package:meteor/models/generated/devices.g.dart'
    show
        DeleteDeviceOutcome,
        DeviceAccountManagementRequired,
        DeviceDeleted,
        DeviceInfo,
        DevicePasswordRequired;

/// What the user interface asks of a [DeviceInfo].
extension DeviceInfoReading on DeviceInfo {
  String get label {
    final name = displayName?.trim();
    return name == null || name.isEmpty ? deviceId : name;
  }
}
