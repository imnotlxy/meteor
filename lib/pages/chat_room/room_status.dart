import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/models/typing_users.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/own_membership.dart';
import 'package:meteor/services/account_scope.dart';

/// What the chat room was opened with, before sync reported anything newer.
typedef OpenedRoom = ({
  String name,
  int? joinedMembersCount,
  RoomSuccessor? successor,
  RoomPredecessor? predecessor,
});

/// What sync tells the open chat room about the room: its name and versions,
/// the user's own membership, who is typing and how far a key backup
/// download got.
class ChatRoomStatus extends ChangeNotifier {
  ChatRoomStatus({
    required AccountScope account,
    required this.roomId,
    required this.isThread,
    required this._opened,
    required this._onUnreadMentionsCount,
  }) : _hub = account.hub,
       _events = account.events,
       _listedAtOpen = account.hub
           .roomList()
           ?.where((room) => room.id == roomId)
           .firstOrNull {
    _keyDownloadSubscription = _events.roomKeyDownload.listen(
      _onRoomKeyDownload,
    );
    _typingUsersSubscription = _events.typingUsers.listen((typing) {
      if (!_isDisposed && !isThread && typing.roomId == roomId) {
        _hasTypingUsersUpdate = true;
        _typingUsers = typing.displayNames;
        notifyListeners();
      }
    });
    _listenToRoomUpdates();
    _ownMembership = OwnMembershipNotifier(roomId, account: _hub)
      ..addListener(_onOwnMembershipChanged);
    unawaited(_loadTypingUsers());
  }

  final AccountHub _hub;
  final AccountEventStreams _events;
  final String roomId;
  final bool isThread;
  bool _isDisposed = false;
  final ValueChanged<int> _onUnreadMentionsCount;
  OpenedRoom _opened;

  late final StreamSubscription<RoomKeyDownload> _keyDownloadSubscription;
  late final StreamSubscription<TypingUsers> _typingUsersSubscription;
  late final StreamSubscription<RoomSummary> _roomUpdatesSubscription;
  late final OwnMembershipNotifier _ownMembership;

  /// The room's name as sync last reported it, which may be newer than the
  /// one this page was opened with.
  String? _syncedRoomName;

  /// The room's latest summary from sync, once one arrived.
  RoomSummary? _syncedRoom;

  /// The room as the room list had it when the page opened, which stands in
  /// until sync tells of the room. Read once rather than whenever it is
  /// asked for: the list is ahead of the events that tell of it, so what it
  /// says now is no measure of whether an event changed anything.
  final RoomSummary? _listedAtOpen;

  List<String> _typingUsers = const [];
  bool _hasTypingUsersUpdate = false;

  /// The latest incomplete key backup download, or `null` once dismissed.
  RoomKeyDownload? _keyDownload;
  bool _isRetryingDecryption = false;

  String get roomName => _syncedRoomName ?? _opened.name;

  int? get joinedMembersCount =>
      _syncedRoom?.joinedMembersCount ?? _opened.joinedMembersCount;

  RoomSuccessor? get successor =>
      _syncedRoom == null ? _opened.successor : _syncedRoom!.successor;

  RoomPredecessor? get predecessor =>
      _syncedRoom == null ? _opened.predecessor : _syncedRoom!.predecessor;

  bool get _isReplaced => successor != null;

  bool get allowsTakingPart => _ownMembership.allowsTakingPart;

  /// The user's own membership once it no longer lets them take part.
  SpaceRoomMembership? get lostMembership =>
      _ownMembership.allowsTakingPart ? null : _ownMembership.value;

  /// Nothing can be sent to a room that was replaced or that the user is no
  /// longer in.
  bool get isClosedToSending => _isReplaced || lostMembership != null;

  /// How the room notifies, as sync last told, else as the room list has it
  /// from before the page opened.
  RoomNotificationMode get notificationMode =>
      (_syncedRoom ?? _listedAtOpen)?.notificationMode ??
      RoomNotificationMode.allMessages;

  /// Whether the room is encrypted, as sync last told, else as the room list
  /// has it from before the page opened, else as the homeserver answered;
  /// null while none of them knows, as right after joining.
  bool? get isEncrypted {
    final room = _syncedRoom ?? _listedAtOpen;
    if (room != null && room.isEncryptionKnown) {
      return room.isEncrypted;
    }
    return _isEncryptedByServer;
  }

  /// Asked of the homeserver while sync did not tell; see [learnEncryption].
  bool? _isEncryptedByServer;
  bool _isLearningEncryption = false;

  /// Bumped when sync tells, so that an answer to an earlier question does
  /// not count for a later one.
  int _encryptionQuestion = 0;

  /// Asks the homeserver whether the room is encrypted, once, if nothing
  /// else told yet; only what needs to know asks, so opening a room does
  /// not. Should the homeserver not tell, sync does with the room's next
  /// update.
  void learnEncryption() {
    if (isEncrypted != null || _isLearningEncryption) {
      return;
    }
    _isLearningEncryption = true;
    unawaited(_loadEncryption());
  }

  List<String> get typingUsers => _typingUsers;
  RoomKeyDownload? get keyDownload => _keyDownload;
  bool get isRetryingDecryption => _isRetryingDecryption;

  /// The page was opened anew with [opened]; a new name replaces the one
  /// sync reported.
  void updateOpened(OpenedRoom opened) {
    if (opened.name != _opened.name) {
      _syncedRoomName = null;
    }
    _opened = opened;
  }

  @override
  void dispose() {
    _isDisposed = true;
    _keyDownloadSubscription.cancel();
    _typingUsersSubscription.cancel();
    unawaited(_roomUpdatesSubscription.cancel());
    _ownMembership.dispose();
    super.dispose();
  }

  void _listenToRoomUpdates() {
    _roomUpdatesSubscription = _events.roomUpdates(roomId).listen((room) {
      if (_isDisposed) {
        return;
      }
      _onUnreadMentionsCount(room.unreadMentionsCount);
      final wasEncrypted = isEncrypted;
      final versionsChanged =
          room.successor != successor || room.predecessor != predecessor;
      final changed =
          room.name != roomName ||
          room.joinedMembersCount != joinedMembersCount ||
          versionsChanged;
      _syncedRoom = room;
      if (room.isEncryptionKnown) {
        // What the homeserver said before goes stale once sync tells, and
        // the room may lose it again on leaving, then be asked anew.
        _isEncryptedByServer = null;
        _isLearningEncryption = false;
        _encryptionQuestion++;
      }
      if (changed || isEncrypted != wasEncrypted) {
        _syncedRoomName = room.name;
        notifyListeners();
      }
    });
  }

  void _onOwnMembershipChanged() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  /// Typing is room-wide, so a thread view shows none; it would suggest a
  /// reply in this very thread.
  Future<void> _loadTypingUsers() async {
    if (isThread) {
      return;
    }
    try {
      final typing = await _hub.typingUsers(roomId);
      if (!_isDisposed && !_hasTypingUsersUpdate) {
        _typingUsers = typing.displayNames;
        notifyListeners();
      }
    } on HubException {
      // The indicator appears with the next `typing_users` event instead.
    }
  }

  Future<void> _loadEncryption() async {
    final question = _encryptionQuestion;
    try {
      final isEncrypted = await _hub.roomEncryption(roomId);
      if (!_isDisposed && question == _encryptionQuestion) {
        _isEncryptedByServer = isEncrypted;
        notifyListeners();
      }
    } on HubException {
      // Sync tells with the room's next update instead.
    }
  }

  void _onRoomKeyDownload(RoomKeyDownload result) {
    if (_isDisposed || result.roomId != roomId) {
      return;
    }
    _keyDownload = result.isComplete ? null : result;
    notifyListeners();
  }

  Future<void> retryDecryption() async {
    _isRetryingDecryption = true;
    notifyListeners();
    HubException? error;
    try {
      // On success the outcome arrives as a `roomKeyDownload` event.
      await _hub.retryRoomDecryption(roomId);
    } on HubException catch (exception) {
      error = exception;
    }
    if (_isDisposed || (error?.isSessionEnd ?? false)) {
      return;
    }
    _isRetryingDecryption = false;
    if (error != null) {
      _keyDownload = RoomKeyDownload(
        roomId: roomId,
        status: RoomKeyDownloadStatus.failed,
        errorCode: error.code,
        details: error.details,
      );
    }
    notifyListeners();
  }

  void dismissKeyDownload() {
    _keyDownload = null;
    notifyListeners();
  }
}
