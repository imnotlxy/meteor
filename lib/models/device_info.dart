import 'package:meteor/models/json.dart';

/// A login session of the current account as returned by `list_devices`.
class DeviceInfo {
  final String deviceId;
  final String? displayName;
  final String? lastSeenIp;
  final DateTime? lastSeenAt;
  final bool isCurrentDevice;
  final bool hasEncryptionKeys;
  final bool isVerified;
  final bool isCrossSigned;

  const DeviceInfo({
    required this.deviceId,
    this.displayName,
    this.lastSeenIp,
    this.lastSeenAt,
    required this.isCurrentDevice,
    required this.hasEncryptionKeys,
    required this.isVerified,
    required this.isCrossSigned,
  });

  String get label {
    final name = displayName?.trim();
    return name == null || name.isEmpty ? deviceId : name;
  }

  factory DeviceInfo.fromJson(JsonMap json) {
    final lastSeenTs = json.integerOrNull('lastSeenTs');
    return DeviceInfo(
      deviceId: json.string('deviceId'),
      displayName: json.stringOrNull('displayName'),
      lastSeenIp: json.stringOrNull('lastSeenIp'),
      lastSeenAt: lastSeenTs == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(lastSeenTs),
      isCurrentDevice: json.boolean('isCurrentDevice'),
      hasEncryptionKeys: json.boolean('hasEncryptionKeys'),
      isVerified: json.boolean('isVerified'),
      isCrossSigned: json.boolean('isCrossSigned'),
    );
  }
}

/// Result of `delete_device`; the server may demand re-authentication first.
sealed class DeleteDeviceOutcome {
  const DeleteDeviceOutcome();

  factory DeleteDeviceOutcome.fromJson(JsonMap json) {
    return switch (json.string('kind')) {
      'deleted' => const DeviceDeleted(),
      'passwordRequired' => const DevicePasswordRequired(),
      'accountManagementRequired' => DeviceAccountManagementRequired(
        url: json.stringOrNull('url'),
      ),
      final kind => throw FormatException('Unknown delete outcome: $kind'),
    };
  }
}

class DeviceDeleted extends DeleteDeviceOutcome {
  const DeviceDeleted();
}

class DevicePasswordRequired extends DeleteDeviceOutcome {
  const DevicePasswordRequired();
}

/// The homeserver delegates session removal to its OAuth account page.
class DeviceAccountManagementRequired extends DeleteDeviceOutcome {
  final String? url;

  const DeviceAccountManagementRequired({this.url});
}
