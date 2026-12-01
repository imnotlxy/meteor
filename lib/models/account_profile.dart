import 'dart:typed_data';

import 'package:meteor/models/generated/account.g.dart';

export 'package:meteor/models/generated/account.g.dart'
    show AccountManagement, AccountProfile;

import 'package:meteor/models/json.dart';

/// What the user interface asks of a [AccountProfile].
extension AccountProfileReading on AccountProfile {
  /// The server part of [matrixId], which new room addresses end in.
  String get serverName => matrixId.substring(matrixId.indexOf(':') + 1);
}

/// What saving the profile does to the account avatar.
sealed class AvatarChange {
  const AvatarChange();

  JsonMap toJson();
}

final class KeepAvatar extends AvatarChange {
  const KeepAvatar();

  @override
  JsonMap toJson() => {'kind': 'keep'};
}

final class ReplaceAvatar extends AvatarChange {
  const ReplaceAvatar(this.bytes, {this.contentType});

  /// Sent as the command payload, not in [toJson].
  final Uint8List bytes;
  final String? contentType;

  @override
  JsonMap toJson() => {'kind': 'replace', 'contentType': contentType};
}

final class RemoveAvatar extends AvatarChange {
  const RemoveAvatar();

  @override
  JsonMap toJson() => {'kind': 'remove'};
}
