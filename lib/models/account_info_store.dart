import 'dart:typed_data';

import 'package:meteor/models/account_profile.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/native/hub.dart';

/// Caches the signed-in user's account profile so pages can render it
/// instantly on entry instead of waiting for a fresh Rust round-trip each visit.
///
/// The cache belongs to one [AccountSession]: [clear] runs on every logout,
/// and a request that was still in flight then is dropped instead of filling
/// the cache of whichever account signs in next.
class AccountInfoStore {
  AccountInfoStore._();

  static final AccountInfoStore instance = AccountInfoStore._();

  AccountProfile? _profile;

  AccountProfile? get profile => _profile;

  /// Returns the in-memory profile, or else the one Rust persisted from the
  /// last fetch, so pages can show it right after an app restart.
  Future<AccountProfile?> loadCached() async {
    if (_profile != null) {
      return _profile;
    }
    final session = AccountSession.current;
    final AccountProfile? cached;
    try {
      cached = await Hub.cachedAccountInfo();
    } on HubException {
      return null;
    }
    return _store(session, cached);
  }

  /// Fetches the current profile from Rust and refreshes the cache.
  Future<AccountProfile?> fetch() async {
    final session = AccountSession.current;
    final profile = await Hub.accountInfo();
    if (profile == null) {
      return null;
    }
    return _store(session, profile);
  }

  Future<AccountProfile> update({
    String? displayName,
    required bool updateAvatar,
    bool removeAvatar = false,
    String? avatarContentType,
    Uint8List? avatarBytes,
  }) async {
    final session = AccountSession.current;
    final profile = await Hub.updateAccountProfile(
      displayName: displayName,
      updateAvatar: updateAvatar,
      removeAvatar: removeAvatar,
      avatarContentType: avatarContentType,
      avatarBytes: avatarBytes,
    );
    _store(session, profile);
    return profile;
  }

  void clear() {
    _profile = null;
  }

  AccountProfile? _store(AccountSession session, AccountProfile? profile) {
    if (!session.isCurrent) {
      return null;
    }
    return _profile = profile;
  }
}
