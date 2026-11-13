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
  StreamSubscription<void>? _changes;
  StreamSubscription<AccountUnreadChange>? _unreadChanges;

  /// The last total told of each account, by when. Rust records a total
  /// before telling it, so a listing asked for after [_unreadRevision] has it
  /// and one asked for before may not.
  final Map<String, ({int revision, AccountUnread unread})> _toldUnread = {};
  int _unreadRevision = 0;

  /// Follows what the accounts that are not in front do by themselves.
  void start() {
    _changes ??= HubEvents.accountsChanged.listen((_) => refresh());
    _unreadChanges ??= HubEvents.accountUnread.listen(_applyUnread);
  }

  @visibleForTesting
  Future<void> stop() async {
    await _changes?.cancel();
    await _unreadChanges?.cancel();
    _changes = null;
    _unreadChanges = null;
    _toldUnread.clear();
  }

  void _applyUnread(AccountUnreadChange change) {
    _toldUnread[change.accountId] = (
      revision: ++_unreadRevision,
      unread: change.unread,
    );
    value = [
      for (final account in value)
        account.id == change.accountId
            ? account.withUnread(change.unread)
            : account,
    ];
  }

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

  /// Lists the running account no more once it signed out, before [refresh]
  /// has the listing that leaves it out, so that nothing shows it meanwhile.
  void forgetActive() {
    value = others;
  }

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
      final askedAt = _unreadRevision;
      try {
        value = _withUnreadToldSince(askedAt, await Hub.listAccounts());
      } on HubException catch (error) {
        debugPrint('AccountsStore: listing the accounts failed: $error');
      }
    } while (_refreshAgain);
    return value;
  }

  List<AccountSummary> _withUnreadToldSince(
    int askedAt,
    List<AccountSummary> listed,
  ) {
    final ids = {for (final account in listed) account.id};
    _toldUnread.removeWhere(
      (id, told) => told.revision <= askedAt || !ids.contains(id),
    );
    return [
      for (final account in listed)
        switch (_toldUnread[account.id]) {
          final told? => account.withUnread(told.unread),
          null => account,
        },
    ];
  }

  @visibleForTesting
  int get toldUnreadCount => _toldUnread.length;

  @visibleForTesting
  set accountsForTesting(List<AccountSummary> accounts) => value = accounts;
}
