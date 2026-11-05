import 'package:meteor/models/json.dart';

/// One account signed in on this device, as the account switcher shows it.
///
/// Only [id], [userId] and [isActive] are always known: the profile is what
/// the account recorded while it last ran, since an account that does not
/// run cannot ask its homeserver.
class AccountSummary {
  final String id;
  final String userId;
  final String homeserverUrl;
  final String? displayName;
  final String? avatarUrl;

  /// A local copy of the avatar, for accounts that do not run.
  final String? avatarPath;
  final bool isActive;

  /// The account's session can't start again: only a new login brings it
  /// back, or the user removes it.
  final bool needsSignIn;

  const AccountSummary({
    required this.id,
    required this.userId,
    required this.homeserverUrl,
    this.displayName,
    this.avatarUrl,
    this.avatarPath,
    this.isActive = false,
    this.needsSignIn = false,
  });

  factory AccountSummary.fromJson(JsonMap json) {
    return AccountSummary(
      id: json.string('id'),
      userId: json.string('userId'),
      homeserverUrl: json.string('homeserverUrl'),
      displayName: json.stringOrNull('displayName'),
      avatarUrl: json.stringOrNull('avatarUrl'),
      avatarPath: json.stringOrNull('avatarPath'),
      isActive: json.boolean('isActive'),
      needsSignIn: json.boolean('needsSignIn'),
    );
  }

  static List<AccountSummary> listFromJson(JsonMap json) =>
      json.list('accounts', AccountSummary.fromJson);

  /// The display name, or the user ID while none is known.
  String get name {
    final displayName = this.displayName?.trim();
    return displayName == null || displayName.isEmpty ? userId : displayName;
  }
}
