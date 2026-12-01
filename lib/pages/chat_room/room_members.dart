import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/room_member_profiles.dart';
import 'package:meteor/services/account_scope.dart';

/// The chat room's members, loaded when the composer's @mentions or the
/// timeline's read receipts first need them and again once sync changed the
/// room's state, and the read receipts named from them.
class ChatRoomMembers extends ChangeNotifier {
  ChatRoomMembers({
    required this._account,
    required this.roomId,
    required this._isMentionListOpen,
    required this._onLoaded,
  }) {
    _roomStateSubscription = _account.events.roomDetailsChanged.listen(
      _onRoomStateChanged,
    );
  }

  final AccountScope _account;
  final String roomId;
  bool _isDisposed = false;
  final bool Function() _isMentionListOpen;
  final VoidCallback _onLoaded;

  late final StreamSubscription<String> _roomStateSubscription;

  int _roomMembersRevision = 0;
  int _readReceiptsMessageRevision = -1;
  int _readReceiptsMembersRevision = -1;
  int? _readReceiptsJoinedMembersCount;
  Map<String, List<ReadReceiptUser>> _cachedReadReceiptsByMessageId = const {};

  List<RoomMember> _roomMembers = [];
  Future<void>? _roomMembersLoad;

  /// Who reacted is named from these, not [members], whose full load
  /// is slow in big rooms.
  late final RoomMemberProfileStore profiles = RoomMemberProfileStore.acquire(
    _account,
    roomId,
  );

  bool _roomMembersLoaded = false;

  /// Set when sync changed the room's state after [members] were
  /// loaded, so the next request for them loads them again.
  bool _roomMembersStale = false;

  bool _canNotifyRoom = false;

  List<RoomMember> get members => _roomMembers;
  bool get isLoaded => _roomMembersLoaded;
  bool get canNotifyRoom => _canNotifyRoom;

  @override
  void dispose() {
    _isDisposed = true;
    profiles.release();
    unawaited(_roomStateSubscription.cancel());
    super.dispose();
  }

  /// Loads the members once the messages show read receipts to name.
  void requestForReadReceipts(List<ChatMessage> messages) {
    if (_roomMembersLoaded ||
        _roomMembersLoad != null ||
        !messages.any((message) => message.readReceipts.isNotEmpty)) {
      return;
    }
    request();
  }

  Future<void> request() async {
    if (_roomMembersLoaded && !_roomMembersStale) {
      return;
    }
    return _roomMembersLoad ??= _loadRoomMembers();
  }

  /// Members and power levels are room state; an open @mention list follows
  /// them at once, anything else when it next asks for the members.
  void _onRoomStateChanged(String roomId) {
    if (roomId != this.roomId || !_roomMembersLoaded) {
      return;
    }
    _roomMembersStale = true;
    if (_isMentionListOpen()) {
      unawaited(request());
    }
  }

  Future<void> _loadRoomMembers() async {
    _roomMembersStale = false;
    final RoomMembers roomMembers;
    try {
      roomMembers = await _account.hub.roomMembers(roomId);
    } on HubException {
      // Read receipts and mentions degrade gracefully without members; the
      // next request for them tries again.
      _roomMembersStale = _roomMembersLoaded;
      return;
    } finally {
      _roomMembersLoad = null;
    }
    if (_isDisposed) {
      return;
    }
    final members = roomMembers.members;
    _roomMembers = members;
    _canNotifyRoom = roomMembers.canNotifyRoom;
    _roomMembersLoaded = true;
    _roomMembersRevision++;
    notifyListeners();
    _onLoaded();
    profiles.addMembers(members);
    // The state changed again while this load was under way.
    if (_roomMembersStale && _isMentionListOpen()) {
      unawaited(request());
    }
  }

  /// Who read up to each of the user's messages, recomputed only when the
  /// [messages], as of [messageRevision], or the members changed.
  Map<String, List<ReadReceiptUser>> readReceiptsByMessageId(
    List<ChatMessage> messages, {
    required int messageRevision,
    required int? joinedMembersCount,
  }) {
    if (_readReceiptsMessageRevision == messageRevision &&
        _readReceiptsMembersRevision == _roomMembersRevision &&
        _readReceiptsJoinedMembersCount == joinedMembersCount) {
      return _cachedReadReceiptsByMessageId;
    }

    final membersByUserId = {
      for (final member in _roomMembers) member.userId: member,
    };
    final latestOwnMessageIdByReader = <String, String>{};
    final readAtByReader = <String, DateTime?>{};
    String? latestOwnMessageId;
    for (final message in messages) {
      if (message.isMe && !message.isSystem && message.eventId != null) {
        latestOwnMessageId = message.id;
      }
      if (latestOwnMessageId == null) {
        continue;
      }
      for (final receipt in message.readReceipts) {
        latestOwnMessageIdByReader[receipt.userId] = latestOwnMessageId;
        readAtByReader[receipt.userId] = receipt.timestamp;
      }
    }

    final isOneToOne = joinedMembersCount == 2;
    final receiptsByMessageId = <String, List<ReadReceiptUser>>{};
    for (final entry in latestOwnMessageIdByReader.entries) {
      final member = membersByUserId[entry.key];
      receiptsByMessageId
          .putIfAbsent(entry.value, () => <ReadReceiptUser>[])
          .add(
            ReadReceiptUser(
              userId: entry.key,
              displayName: member?.displayName ?? entry.key,
              avatarUrl: member?.avatarUrl,
              isSoleOtherMember: isOneToOne,
              readAt: isOneToOne ? readAtByReader[entry.key] : null,
            ),
          );
    }
    for (final readers in receiptsByMessageId.values) {
      readers.sort((a, b) => a.displayName.compareTo(b.displayName));
    }

    _readReceiptsMessageRevision = messageRevision;
    _readReceiptsMembersRevision = _roomMembersRevision;
    _readReceiptsJoinedMembersCount = joinedMembersCount;
    _cachedReadReceiptsByMessageId = receiptsByMessageId;
    return receiptsByMessageId;
  }
}
