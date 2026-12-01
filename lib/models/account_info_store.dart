import 'package:meteor/models/account_profile.dart';
import 'package:meteor/services/native/hub.dart';

/// Caches the signed-in user's account profile so pages can render it
/// instantly on entry instead of waiting for a fresh Rust round-trip each visit.
///
/// The cache belongs to one session of the account: a request that is still
/// in flight when the session ends fills the cache of that session, which
/// nothing reads any more.
class AccountInfoStore {
  AccountInfoStore(this._hub);

  final AccountCommands _hub;
  AccountProfile? _profile;

  AccountProfile? get profile => _profile;

  /// Returns the in-memory profile, or else the one Rust persisted from the
  /// last fetch, so pages can show it right after an app restart.
  Future<AccountProfile?> loadCached() async {
    if (profile case final profile?) {
      return profile;
    }
    final AccountProfile? cached;
    try {
      cached = await _hub.cachedAccountInfo();
    } on HubException {
      return null;
    }
    return _store(cached);
  }

  /// Fetches the current profile from Rust and refreshes the cache. `null`
  /// also once the session has ended, which has no profile to show.
  Future<AccountProfile?> fetch() async {
    final AccountProfile? profile;
    try {
      profile = await _hub.accountInfo();
    } on HubException catch (error) {
      if (error.code == HubErrorCode.sessionEnded) {
        return null;
      }
      rethrow;
    }
    if (profile == null) {
      return null;
    }
    return _store(profile);
  }

  Future<AccountProfile> update({
    String? displayName,
    AvatarChange avatar = const KeepAvatar(),
  }) async {
    final profile = await _hub.updateAccountProfile(
      displayName: displayName,
      avatar: avatar,
    );
    _store(profile);
    return profile;
  }

  void dispose() {
    _profile = null;
  }

  AccountProfile? _store(AccountProfile? profile) => _profile = profile;
}
