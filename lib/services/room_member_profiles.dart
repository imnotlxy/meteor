import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/services/account_scope.dart';
import 'package:meteor/services/native/hub.dart';

/// The names and avatars of the members a room's pages show by user id,
/// e.g. who reacted, looked up for just those users rather than by loading
/// the whole member list, which is slow in a big room.
///
/// One store per room, shared by every open page of it (the room and its
/// threads): [acquire] it and [release] it once done; the last release
/// forgets the profiles, so reopening the room shows renamed members anew.
class RoomMemberProfileStore extends ChangeNotifier {
  RoomMemberProfileStore._(this._hub, this._open, this.roomId);

  /// A store of its own, not shared with the room's pages, e.g. for tests.
  RoomMemberProfileStore.detached(this.roomId)
    : _hub = const AccountHub(null),
      _open = {},
      _holders = 1;

  /// The stores of an account's rooms that are in use.
  static final _openOf = AccountPart<Map<String, RoomMemberProfileStore>>(
    (_) => {},
  );

  /// The store of [roomId] of [account], shared by all who hold it.
  static RoomMemberProfileStore acquire(AccountScope account, String roomId) {
    final open = account.part(_openOf);
    final store = open.putIfAbsent(
      roomId,
      () => RoomMemberProfileStore._(account.hub, open, roomId),
    );
    store._holders++;
    return store;
  }

  final AccountCommands _hub;
  final Map<String, RoomMemberProfileStore> _open;
  final String roomId;
  int _holders = 0;
  bool _isDisposed = false;

  final Map<String, RoomMemberProfile> _profiles = {};

  /// Users looked up without a profile: they have no member event the user
  /// may see, so they keep showing as their user id.
  final Set<String> _withoutProfile = {};
  final Set<String> _inFlight = {};

  /// Users whose rows were built this frame, looked up together after it.
  final Set<String> _shownThisFrame = {};

  void release() {
    if (--_holders > 0) {
      return;
    }
    if (identical(_open[roomId], this)) {
      _open.remove(roomId);
    }
    dispose();
  }

  RoomMemberProfile? operator [](String userId) => _profiles[userId];

  /// Takes the profiles of a member list loaded anyway, e.g. for read
  /// receipts, which saves looking them up one by one.
  void addMembers(Iterable<RoomMember> members) {
    var changed = false;
    for (final member in members) {
      final known = _profiles[member.userId];
      if (known?.displayName == member.displayName &&
          known?.avatarUrl == member.avatarUrl) {
        continue;
      }
      _profiles[member.userId] = RoomMemberProfile(
        userId: member.userId,
        displayName: member.displayName,
        avatarUrl: member.avatarUrl,
      );
      changed = true;
    }
    if (changed) {
      notifyListeners();
    }
  }

  /// Looks up those of [userIds] not known yet, once each; a lookup that
  /// failed is tried again by the next request naming the user.
  void request(Iterable<String> userIds) {
    final missing = <String>{
      for (final userId in userIds)
        if (!_profiles.containsKey(userId) &&
            !_withoutProfile.contains(userId) &&
            !_inFlight.contains(userId))
          userId,
    };
    if (missing.isEmpty || _isDisposed) {
      return;
    }
    _inFlight.addAll(missing);
    unawaited(_lookUp(missing.toList()));
  }

  /// Looks [userId] up along with everyone else shown in the same frame, so
  /// a list building its visible rows one by one asks for them in one go.
  void requestShown(String userId) {
    if (_profiles.containsKey(userId) ||
        _withoutProfile.contains(userId) ||
        _inFlight.contains(userId) ||
        !_shownThisFrame.add(userId) ||
        _shownThisFrame.length > 1) {
      return;
    }
    SchedulerBinding.instance.addPostFrameCallback((_) {
      final shown = _shownThisFrame.toList();
      _shownThisFrame.clear();
      request(shown);
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  Future<void> _lookUp(List<String> userIds) async {
    try {
      final result = await _hub.roomMemberProfiles(roomId, userIds);
      if (_isDisposed) {
        return;
      }
      for (final profile in result.profiles) {
        _profiles[profile.userId] = profile;
      }
      final failed = result.failedUserIds.toSet();
      _withoutProfile.addAll(
        userIds.where(
          (userId) =>
              !_profiles.containsKey(userId) && !failed.contains(userId),
        ),
      );
      if (result.profiles.isNotEmpty) {
        notifyListeners();
      }
    } on HubException {
      // Names fall back to user ids until the next request retries.
    } finally {
      _inFlight.removeAll(userIds);
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    super.dispose();
  }
}

/// The names and avatars of the people a search across rooms offers whom
/// the device knows only by user id, because lazy loading left out their
/// membership: each is looked up when first shown, in the room they spoke
/// in, through that room's [RoomMemberProfileStore]. Asked once for as long
/// as the page searches, even when the lookup failed, while a profile the
/// store gets later, e.g. for the room's own page, still shows.
///
/// Owned by the page that searches: [dispose] releases the stores.
class SearchSenderProfiles extends ChangeNotifier {
  SearchSenderProfiles(this._account);

  final AccountScope _account;
  final Map<String, String> _roomOf = {};
  final Map<String, RoomMemberProfileStore> _stores = {};
  final Set<String> _asked = {};

  /// Notes where to look up those of [senders] without a profile.
  void learn(Iterable<MessageSender> senders) {
    for (final sender in senders) {
      if (sender.profileRoomId case final roomId?) {
        _roomOf.putIfAbsent(sender.profile.userId, () => roomId);
      }
    }
  }

  /// [sender] with the name and avatar looked up for them, once there.
  RoomMemberProfile resolve(RoomMemberProfile sender) {
    final roomId = _roomOf[sender.userId];
    return (roomId == null ? null : _stores[roomId]?[sender.userId]) ?? sender;
  }

  /// Looks [userId] up, along with the others shown in the same frame, if
  /// they are one to look up and were not asked for before.
  void requestShown(String userId) {
    final roomId = _roomOf[userId];
    if (roomId == null || !_asked.add(userId)) {
      return;
    }
    _stores
        .putIfAbsent(
          roomId,
          () =>
              RoomMemberProfileStore.acquire(_account, roomId)
                ..addListener(notifyListeners),
        )
        .requestShown(userId);
  }

  @override
  void dispose() {
    for (final store in _stores.values) {
      store
        ..removeListener(notifyListeners)
        ..release();
    }
    super.dispose();
  }
}
