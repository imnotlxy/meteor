import 'package:meteor/models/account_summary.dart';

/// Accounts are left on the device and nothing more can be done about them
/// from here, e.g. one that neither runs nor waits for a new login.
class SignOutIncompleteException implements Exception {
  const SignOutIncompleteException();

  @override
  String toString() => 'SignOutIncompleteException';
}

/// Signs every account out of this device, one after the other: the one in
/// front like the "Log out" button does, after which the next comes to the
/// front, and those that already lost their session by removing them.
///
/// Every round has to leave fewer accounts than the one before, so this ends
/// with [SignOutIncompleteException] instead of going round in circles.
Future<void> signOutEverywhere({
  required Future<List<AccountSummary>> Function() listAccounts,
  required Future<void> Function() signOutActive,
  required Future<void> Function(String accountId) removeAccount,
}) async {
  var accounts = await listAccounts();
  while (accounts.isNotEmpty) {
    final running = accounts
        .where((account) => account.isActive && !account.needsSignIn)
        .firstOrNull;
    if (running != null) {
      await signOutActive();
    } else {
      final waiting = accounts
          .where((account) => account.needsSignIn)
          .firstOrNull;
      if (waiting == null) {
        throw const SignOutIncompleteException();
      }
      await removeAccount(waiting.id);
    }
    final left = await listAccounts();
    if (left.length >= accounts.length) {
      throw const SignOutIncompleteException();
    }
    accounts = left;
  }
}
