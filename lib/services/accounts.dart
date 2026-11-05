import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/account_summary.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/hub.dart';

/// Stores what was typed in the running account's composers, which only it
/// can write. Call before anything replaces that account: its end discards
/// whatever the debounce still holds back.
Future<void> keepDraftsOfRunningAccount() =>
    ComposerDraftRegistry.instance.flushAll();

/// Replaces the running account with [accountId]'s.
Future<void> switchToAccount(String accountId) async {
  await keepDraftsOfRunningAccount();
  await Hub.switchAccount(accountId);
}

/// Removes [accountId], an account that needs a new login, from this device.
Future<void> removeAccount(String accountId) async {
  await Hub.removeAccount(accountId);
  await AccountsStore.instance.refresh();
}

/// The accounts signed in on this device, for the account switcher.
///
/// Unlike the account-scoped caches it outlives every session: [refresh]
/// runs whenever an account starts or ends, and whenever the switcher opens,
/// since the running account records its profile as it goes.
class AccountsStore extends ValueNotifier<List<AccountSummary>> {
  AccountsStore._() : super(const []);

  static final AccountsStore instance = AccountsStore._();

  Future<List<AccountSummary>>? _refreshing;
  bool _refreshAgain = false;

  /// The running account, `null` while signed out or not known yet.
  AccountSummary? get active {
    for (final account in value) {
      if (account.isActive) {
        return account;
      }
    }
    return null;
  }

  /// The signed-in accounts other than the running one.
  List<AccountSummary> get others =>
      value.where((account) => !account.isActive).toList(growable: false);

  /// A refresh asked for while one is running runs again once it finishes,
  /// as the list may have changed in between.
  Future<List<AccountSummary>> refresh() {
    final refreshing = _refreshing;
    if (refreshing != null) {
      _refreshAgain = true;
      return refreshing;
    }
    return _refreshing = _load().whenComplete(() => _refreshing = null);
  }

  Future<List<AccountSummary>> _load() async {
    do {
      _refreshAgain = false;
      try {
        value = await Hub.listAccounts();
      } on HubException catch (error) {
        debugPrint('AccountsStore: listing the accounts failed: $error');
      }
    } while (_refreshAgain);
    return value;
  }

  @visibleForTesting
  set accountsForTesting(List<AccountSummary> accounts) => value = accounts;
}
