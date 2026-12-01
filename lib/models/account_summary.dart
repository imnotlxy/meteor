import 'package:meteor/models/generated/account.g.dart';

export 'package:meteor/models/generated/account.g.dart' show AccountSummary;

export 'package:meteor/models/generated/account.g.dart' show AccountUnread;

/// The new total of the account [accountId].
class AccountUnreadChange {
  final String accountId;
  final AccountUnread unread;

  const AccountUnreadChange({required this.accountId, required this.unread});
}

/// What the user interface asks of a [AccountSummary].
extension AccountSummaryReading on AccountSummary {
  AccountSummary withUnread(AccountUnread unread) => AccountSummary(
    id: id,
    userId: userId,
    homeserverUrl: homeserverUrl,
    displayName: displayName,
    avatarUrl: avatarUrl,
    avatarPath: avatarPath,
    isActive: isActive,
    needsSignIn: needsSignIn,
    unread: unread,
  );

  /// The display name, or the user ID while none is known.
  String get name {
    final displayName = this.displayName?.trim();
    return displayName == null || displayName.isEmpty ? userId : displayName;
  }
}
