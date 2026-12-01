import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/typing_users.dart';
import 'package:meteor/services/native/hub.dart';

/// Who is typing in each room, for the room list, with one listenable per
/// room so a change only rebuilds the tiles of that room.
///
/// Values come from the account's `typingUsers` events, which Rust sends for
/// every room whose list changes; [reload] fetches what Rust already knows,
/// e.g. after a hot restart or once a session is running.
class TypingStore {
  TypingStore(this._hub, this._events);

  @visibleForTesting
  TypingStore.forTesting()
    : _hub = const AccountHub(null),
      _events = const AccountEvents(null);

  final AccountCommands _hub;
  final AccountEventStreams _events;

  final Map<String, ValueNotifier<List<TypingUser>>> _rooms = {};

  /// Rooms that had an event since the running [reload] started, whose
  /// fetched list may already be stale.
  Set<String>? _updatedDuringReload;
  StreamSubscription<TypingUsers>? _changes;

  void start() {
    _changes ??= _events.typingUsers.listen(apply);
    unawaited(reload());
  }

  /// Stops following the account and forgets every list.
  void dispose() {
    unawaited(_changes?.cancel());
    _changes = null;
    _updatedDuringReload = null;
    for (final users in _rooms.values) {
      users.value = const [];
    }
  }

  ValueListenable<List<TypingUser>> watch(String roomId) =>
      _rooms.putIfAbsent(roomId, () => ValueNotifier(const []));

  @visibleForTesting
  void apply(TypingUsers typing) {
    _updatedDuringReload?.add(typing.roomId);
    _set(typing.roomId, typing.users);
  }

  Future<void> reload() async {
    final updated = _updatedDuringReload = {};
    try {
      final all = await _hub.allTypingUsers();
      if (!identical(updated, _updatedDuringReload)) {
        return;
      }
      final typingRoomIds = {for (final typing in all) typing.roomId};
      for (final MapEntry(key: roomId, value: users) in _rooms.entries) {
        if (users.value.isNotEmpty &&
            !typingRoomIds.contains(roomId) &&
            !updated.contains(roomId)) {
          users.value = const [];
        }
      }
      for (final typing in all) {
        if (!updated.contains(typing.roomId)) {
          _set(typing.roomId, typing.users);
        }
      }
    } on HubException {
      // Typing is decoration; the next change arrives as an event anyway.
    } finally {
      if (identical(updated, _updatedDuringReload)) {
        _updatedDuringReload = null;
      }
    }
  }

  void _set(String roomId, List<TypingUser> users) {
    final notifier = _rooms[roomId];
    if (notifier == null) {
      if (users.isNotEmpty) {
        _rooms[roomId] = ValueNotifier(users);
      }
    } else {
      notifier.value = users;
    }
  }
}
