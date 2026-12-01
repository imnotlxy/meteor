import 'dart:async';
import 'dart:typed_data';

import 'package:meteor/models/account_profile.dart';
import 'package:meteor/models/account_summary.dart';
import 'package:meteor/models/call_log.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/chat_message.dart' show PollEditOutcome;
import 'package:meteor/models/composer_draft.dart';
import 'package:meteor/models/created_room.dart';
import 'package:meteor/models/device_info.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/event_source.dart';
import 'package:meteor/models/focused_timeline.dart';
import 'package:meteor/models/forward_result.dart';
import 'package:meteor/models/identity_warning.dart';
import 'package:meteor/models/image_pack.dart';
import 'package:meteor/models/interrupted_room_folder_save.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/knock_requests.dart';
import 'package:meteor/models/link_preview.dart';
import 'package:meteor/models/login_types.dart';
import 'package:meteor/models/media_file.dart';
import 'package:meteor/models/media_preview_config.dart';
import 'package:meteor/models/message_edit_history.dart';
import 'package:meteor/models/message_search_filter.dart';
import 'package:meteor/models/notification_defaults.dart';
import 'package:meteor/models/pinned_messages.dart';
import 'package:meteor/models/notification_news.dart';
import 'package:meteor/models/push_gateway.dart';
import 'package:meteor/services/push/push_notification_content.dart';
import 'package:meteor/models/qr_login.dart';
import 'package:meteor/models/room_details.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/models/room_power_levels.dart';
import 'package:meteor/models/room_security.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/room_thread.dart';
import 'package:meteor/models/share_send.dart';
import 'package:meteor/models/shared_content.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/models/timeline_lifecycle.dart';
import 'package:meteor/models/transfer.dart';
import 'package:meteor/models/typing_users.dart';
import 'package:meteor/models/user_presence.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/room_list_reader.dart';

/// Ends a command once its answer no longer matters. A search that the server
/// keeps failing goes on until then, so whoever starts one has to cancel it.
class CommandCancellation {
  /// Hears of every failure the command goes on from, which [cancel] or its
  /// answer ends.
  final void Function(HubException failure)? onTrouble;

  CommandCancellation({this.onTrouble});

  MeteorNative? _native;
  int? _requestId;
  bool _isCancelled = false;

  bool get isCancelled => _isCancelled;

  void cancel() {
    _isCancelled = true;
    final requestId = _requestId;
    if (requestId != null) {
      _native?.cancelCommand(requestId);
    }
  }

  /// Ends the command's wait for its next attempt, unless the server asked
  /// for that wait.
  void retryNow() {
    final requestId = _requestId;
    if (requestId != null) {
      _native?.retryCommand(requestId);
    }
  }

  void _attach(MeteorNative native, int requestId) {
    _native = native;
    _requestId = requestId;
    if (_isCancelled) {
      native.cancelCommand(requestId);
    }
  }
}

/// The commands a page leaves running, to give up on them when it goes.
class PageCommands {
  final Set<CommandCancellation> _running = {};

  Future<T> run<T>(Future<T> Function(CommandCancellation) command) async {
    final cancellation = CommandCancellation();
    _running.add(cancellation);
    try {
      return await command(cancellation);
    } finally {
      _running.remove(cancellation);
    }
  }

  void cancelAll() {
    for (final cancellation in _running) {
      cancellation.cancel();
    }
  }
}

/// The typed commands of an account, over the Rust hub.
///
/// Every method maps 1:1 to a command handled in
/// `native/hub/src/ffi/commands/`. Failures surface as [HubException]; the
/// message list itself is read synchronously through `NativeTimeline`.
abstract base class AccountCommands {
  const AccountCommands();

  /// The account these commands run on. Rust answers commands without one as
  /// it does while signed out, so that they can't reach an account their
  /// caller has not heard of yet.
  String? get accountId;

  Future<NativeCommandResult> _run(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    CommandCancellation? cancellation,
  ]) async {
    final native = MeteorNative.instance;
    final (answer, requestId) = native.reachableCommand(
      name,
      args,
      payload,
      accountId,
    );
    cancellation?._attach(native, requestId);
    final onTrouble = cancellation?.onTrouble;
    final troubles = onTrouble == null
        ? null
        : native.events
              .where((event) => event.name == 'command_trouble')
              .map((event) => event.payload as JsonMap)
              .where((trouble) => trouble['requestId'] == requestId)
              .listen(
                (trouble) => onTrouble(
                  HubException.fromWire(
                    readHubFailure(
                      trouble['errorCode'] as String,
                      trouble['message'] as String,
                    ),
                    fallback: '',
                  ),
                ),
              );
    final result = await answer;
    unawaited(troubles?.cancel());
    if (!result.ok) {
      throw HubException.fromResult(name, result);
    }
    return result;
  }

  Future<void> _call(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    CommandCancellation? cancellation,
  ]) async {
    await _run(name, args, payload, cancellation);
  }

  Future<T> _decode<T>(
    String name,
    Map<String, Object?> args,
    T Function(JsonMap) decode,
  ) async {
    final result = await _run(name, args);
    return decode(result.value as JsonMap);
  }

  Future<List<T>> _decodeList<T>(
    String name,
    Map<String, Object?> args,
    T Function(JsonMap) decode, {
    CommandCancellation? cancellation,
  }) async {
    final result = await _run(name, args, null, cancellation);
    return (result.value as List<Object?>)
        .map((item) => decode(item as JsonMap))
        .toList();
  }

  /// Media commands answer with raw bytes; an empty buffer means "no media".
  Future<Uint8List?> _bytes(String name, Map<String, Object?> args) async {
    final result = await _run(name, args);
    final bytes = result.bytes;
    return bytes == null || bytes.isEmpty ? null : bytes;
  }

  // Session

  Future<void> logout() => _call('logout');

  /// Where the running account's chat backgrounds belong; it may not exist
  /// yet. Rust removes it along with the account.
  Future<String> chatBackgroundDir() async {
    final result = await _run('chat_background_dir');
    return result.value! as String;
  }

  // Rooms

  /// The room list as it is now, read without waiting; `null` while there
  /// is no account to read it of.
  List<RoomSummary>? roomList() => RoomListReader.of(accountId).read();

  Future<Uint8List?> roomAvatar({
    required String roomId,
    required String avatarUrl,
    required int width,
    required int height,
  }) => _bytes('room_avatar', {
    'roomId': roomId,
    'avatarUrl': avatarUrl,
    'width': width,
    'height': height,
  });

  Future<Uint8List?> accountAvatar({
    required String avatarUrl,
    required int width,
    required int height,
  }) => _bytes('account_avatar', {
    'avatarUrl': avatarUrl,
    'width': width,
    'height': height,
  });

  Future<void> acceptRoomInvite(String roomId) =>
      _call('accept_room_invite', {'roomId': roomId});

  Future<void> rejectRoomInvite(String roomId) =>
      _call('reject_room_invite', {'roomId': roomId});

  Future<void> leaveRoom(String roomId) =>
      _call('leave_room', {'roomId': roomId});

  /// Makes the room a favourite, one of low priority or neither; it is
  /// never both.
  Future<void> setRoomPriority(
    String roomId,
    RoomPriority priority, {
    CommandCancellation? cancellation,
  }) => _call(
    'set_room_priority',
    {'roomId': roomId, 'priority': priority.name},
    null,
    cancellation,
  );

  /// Writes each room's place among the favourites, [orders] mapping room
  /// IDs to their new `m.favourite` tag order.
  Future<void> setRoomFavouriteOrders(
    Map<String, double> orders, {
    CommandCancellation? cancellation,
  }) => _call(
    'set_room_favourite_orders',
    {
      'orders': [
        for (final MapEntry(key: roomId, value: order) in orders.entries)
          {'roomId': roomId, 'order': order},
      ],
    },
    null,
    cancellation,
  );

  /// Puts the room in the custom folders [added] and takes it out of
  /// [removed], kept as its `u.*` tags. Its other folders stay.
  Future<void> setRoomFolders(
    String roomId, {
    required List<String> added,
    required List<String> removed,
    CommandCancellation? cancellation,
  }) => _call(
    'set_room_folders',
    {'roomId': roomId, 'added': added, 'removed': removed},
    null,
    cancellation,
  );

  /// Creates folder [name], or edits folder [previousName], renaming it to
  /// [name] on every room it is on, even those the user was not offered:
  /// [addedRoomIds] go in and [removedRoomIds] go out, the rest stay. Fails
  /// with [HubErrorCode.folderExists] when another folder has the name.
  Future<void> saveRoomFolder({
    String? previousName,
    required String name,
    required List<String> addedRoomIds,
    required List<String> removedRoomIds,
    CommandCancellation? cancellation,
  }) => _call(
    'save_room_folder',
    {
      'previousName': previousName,
      'name': name,
      'addedRoomIds': addedRoomIds,
      'removedRoomIds': removedRoomIds,
    },
    null,
    cancellation,
  );

  /// What is left of a rename of folder [previousName] that stopped part way
  /// in this session, or null when there is none. Saving it finishes the
  /// rename.
  Future<InterruptedRoomFolderSave?> interruptedRoomFolderSave(
    String previousName,
  ) async {
    final result = await _run('interrupted_room_folder_save', {
      'previousName': previousName,
    });
    final json = result.value as JsonMap?;
    return json == null ? null : InterruptedRoomFolderSave.fromJson(json);
  }

  /// Takes folder [name] off every room. The rooms themselves stay.
  Future<void> deleteRoomFolder(
    String name, {
    CommandCancellation? cancellation,
  }) => _call('delete_room_folder', {'name': name}, null, cancellation);

  Future<void> setRoomNotificationMode(
    String roomId,
    RoomNotificationMode mode,
  ) => _call('set_room_notification_mode', {
    'roomId': roomId,
    'mode': mode.name,
  });

  /// What there is to tell of the event right now, which Rust told of
  /// through [HubEvents.notifications] a moment ago: it may be read by now,
  /// taken back, or switched off, and then nothing
  /// [PushNotificationContent.shows] of it.
  Future<PushNotificationContent> standingNotification({
    required String roomId,
    required String eventId,
  }) => _decode('standing_notification', {
    'roomId': roomId,
    'eventId': eventId,
  }, PushNotificationContent.fromJson);

  /// The file Rust keeps a small picture of [avatarUrl] in for a
  /// notification to show, fetched unless it is there; `null` if it can't
  /// be had.
  Future<String?> notificationAvatar(String avatarUrl) async {
    final result = await _run('notification_avatar', {'avatarUrl': avatarUrl});
    return result.value as String?;
  }

  /// The account's notification defaults as its stored push rules say.
  Future<NotificationDefaults> notificationDefaults() =>
      _decode('notification_defaults', {}, NotificationDefaults.fromJson);

  /// Writes the push rules of [chats], encrypted and not, to [mode]; the
  /// change comes back through [HubEvents.notificationDefaults].
  Future<void> setDefaultNotificationMode(
    ChatKind chats,
    DefaultNotificationMode mode,
  ) => _call('set_default_notification_mode', {
    'chats': chats.name,
    'mode': mode.name,
  });

  Future<void> setNotificationSwitch(
    NotificationSwitch notificationSwitch,
    bool enabled,
  ) => _call('set_notification_switch', {
    'switch': notificationSwitch.name,
    'enabled': enabled,
  });

  Future<void> setRoomMarkedUnread(String roomId, bool unread) =>
      _call('set_room_marked_unread', {'roomId': roomId, 'unread': unread});

  Future<void> setRoomDirect(String roomId, bool isDirect) =>
      _call('set_room_direct', {'roomId': roomId, 'isDirect': isDirect});

  Future<CreatedRoom> createRoom({
    required String name,
    String? topic,
    String? roomAliasName,
    required List<String> inviteUserIds,
    required RoomJoinRule joinRule,
    required bool publishInDirectory,
    required bool isEncrypted,
    String? parentSpaceId,
  }) => _decode('create_room', {
    'name': name,
    'topic': topic,
    'roomAliasName': roomAliasName,
    'inviteUserIds': inviteUserIds,
    'joinRule': joinRule.name,
    'publishInDirectory': publishInDirectory,
    'isEncrypted': isEncrypted,
    'parentSpaceId': parentSpaceId,
  }, CreatedRoom.fromJson);

  /// Returns the direct chat room id.
  Future<String> createDirectChat(String userId) async {
    final result = await _run('create_direct_chat', {'userId': userId});
    return result.value as String;
  }

  Future<void> inviteUserToRoom(String roomId, String userId) =>
      _call('invite_user_to_room', {'roomId': roomId, 'userId': userId});

  Future<RoomMembers> roomMembers(String roomId) =>
      _decode('room_members', {'roomId': roomId}, RoomMembers.fromJson);

  /// The profiles of just [userIds], from the local member store or, for
  /// those it lacks, their member events; far cheaper than [roomMembers]
  /// in a big room.
  Future<RoomMemberProfiles> roomMemberProfiles(
    String roomId,
    List<String> userIds,
  ) => _decode('room_member_profiles', {
    'roomId': roomId,
    'userIds': userIds,
  }, RoomMemberProfiles.fromJson);

  /// The people of the joined rooms whose name or user ID contains [query],
  /// those last in touch first, and the user themself; for picking whose
  /// messages a search across rooms looks for. Only the first few dozen:
  /// more come with a narrower [query].
  Future<List<MessageSender>> messageSenders(String query) =>
      _decodeList('message_senders', {'query': query}, MessageSender.fromJson);

  /// Each moderation command throws a [HubErrorCode.forbidden] error when
  /// the caller's power level does not allow it, checked against the latest
  /// synced power levels before anything is sent, and resolves once sync has
  /// delivered the change. A null or blank [reason] sends none.
  Future<void> kickRoomMember(String roomId, String userId, {String? reason}) =>
      _call('kick_room_member', {
        'roomId': roomId,
        'userId': userId,
        'reason': reason,
      });

  Future<void> banRoomMember(String roomId, String userId, {String? reason}) =>
      _call('ban_room_member', {
        'roomId': roomId,
        'userId': userId,
        'reason': reason,
      });

  Future<void> unbanRoomMember(String roomId, String userId) =>
      _call('unban_room_member', {'roomId': roomId, 'userId': userId});

  /// Lowering the caller's own level is allowed; raising anyone above it is
  /// not.
  Future<void> setRoomMemberPowerLevel(
    String roomId,
    String userId,
    int powerLevel,
  ) => _call('set_room_member_power_level', {
    'roomId': roomId,
    'userId': userId,
    'powerLevel': powerLevel,
  });

  /// Reads the power level each room action needs from the synced power
  /// levels.
  Future<RoomPowerLevelSettings> roomPowerLevelSettings(String roomId) =>
      _decode('room_power_level_settings', {
        'roomId': roomId,
      }, RoomPowerLevelSettings.fromJson);

  /// Throws a [HubErrorCode.forbidden] error when the caller may not change
  /// power levels, or when the current or the new [powerLevel] is above
  /// their own; resolves once sync has delivered the change, or after a
  /// short wait if sync is slow.
  Future<void> setRoomPowerLevelThreshold(
    String roomId,
    PowerLevelAction action,
    int powerLevel,
  ) => _call('set_room_power_level_threshold', {
    'roomId': roomId,
    'action': action.name,
    'powerLevel': powerLevel,
  });

  /// Whether the room is encrypted, asked of the homeserver while sync has
  /// not told yet; see `RoomSummary.isEncryptionKnown`.
  Future<bool> roomEncryption(String roomId) async {
    final result = await _run('room_encryption', {'roomId': roomId});
    return result.value as bool;
  }

  Future<RoomDetails> roomDetails(String roomId) =>
      _decode('room_details', {'roomId': roomId}, RoomDetails.fromJson);

  /// Sets the caller's display name within a single room. A null or blank
  /// [nickname] reverts to the account-wide display name.
  Future<void> setMyRoomNickname(String roomId, String? nickname) =>
      _call('set_my_room_nickname', {'roomId': roomId, 'nickname': nickname});

  /// Throws a [HubErrorCode.forbidden] error when the caller's power level no
  /// longer allows the change. Each of these resolves once sync has delivered
  /// the change, or after a short wait if sync is slow.
  ///
  /// An empty [name] removes the room's own name, leaving one computed from
  /// its members.
  Future<void> setRoomName(String roomId, String name) =>
      _call('set_room_name', {'roomId': roomId, 'name': name});

  /// A null or blank [topic] removes it.
  Future<void> setRoomTopic(String roomId, String? topic) =>
      _call('set_room_topic', {'roomId': roomId, 'topic': topic});

  Future<void> setRoomAvatar(
    String roomId, {
    required String contentType,
    required Uint8List bytes,
  }) => _call('set_room_avatar', {
    'roomId': roomId,
    'contentType': contentType,
  }, bytes);

  Future<void> removeRoomAvatar(String roomId) =>
      _call('remove_room_avatar', {'roomId': roomId});

  /// Reads the room's access, history, encryption and address settings;
  /// the directory listing and the addresses come from the homeserver and
  /// are `null` when it could not be asked.
  /// The room's pending requests to join, as last published; changes arrive
  /// through [HubEvents.knockRequests] while its live timeline is open.
  Future<KnockRequests> knockRequests(String roomId) =>
      _decode('knock_requests', {'roomId': roomId}, KnockRequests.fromJson);

  /// Invites the user; fails with [HubErrorCode.notFound] once the request
  /// is no longer pending.
  Future<void> acceptKnockRequest(String roomId, String userId) =>
      _call('accept_knock_request', {'roomId': roomId, 'userId': userId});

  /// Declines by removing the user from the room, or banning them with
  /// [ban], so they cannot ask again.
  Future<void> declineKnockRequest(
    String roomId,
    String userId, {
    String? reason,
    bool ban = false,
  }) => _call('decline_knock_request', {
    'roomId': roomId,
    'userId': userId,
    'reason': reason,
    'ban': ban,
  });

  Future<void> markKnockRequestsSeen(String roomId, List<String> userIds) =>
      _call('mark_knock_requests_seen', {'roomId': roomId, 'userIds': userIds});

  // Calls

  /// The room's call; changes arrive through [HubEvents.callSession] from
  /// here on.
  Future<CallSession> callSession(String roomId) =>
      _decode('call_session', {'roomId': roomId}, CallSession.fromJson);

  /// Joins the room's call, or changes the intent of the call this device is
  /// in. Fails with [HubErrorCode.forbidden] where the slot or the power
  /// levels don't allow it, and [HubErrorCode.unsupported] where the
  /// homeserver names no SFU.
  Future<void> joinCall(String roomId, CallIntent intent) =>
      _call('join_call', {'roomId': roomId, 'intent': intent.name});

  /// Returns once the leave is out.
  Future<void> leaveCall(String roomId) =>
      _call('leave_call', {'roomId': roomId});

  /// Opens the room for calls, as admins and moderators may by default,
  /// and lets every member write call memberships where the user may change
  /// the power levels, as admins may by default.
  Future<CallSlotOpened> openCallSlot(String roomId) =>
      _decode('open_call_slot', {'roomId': roomId}, CallSlotOpened.fromJson);

  /// A token for the SFU this device is in the room's call on.
  Future<CallToken> callLivekitToken(String roomId) =>
      _decode('call_livekit_token', {'roomId': roomId}, CallToken.fromJson);

  /// The media keys of the room's call this device knows now, its own among
  /// them; later ones arrive through [HubEvents.callMediaKey]. Empty unless
  /// this device is in the call, and in calls of unencrypted rooms.
  Future<List<CallMediaKey>> callMediaKeys(String roomId) =>
      _decodeList('call_media_keys', {'roomId': roomId}, CallMediaKey.fromJson);

  /// The call's media is connected to the SFU, which takes over the leave
  /// that goes out when this device drops out of the call.
  Future<void> callMediaConnected(String roomId) =>
      _call('call_media_connected', {'roomId': roomId});

  /// The calls ringing for the account now; changes arrive through
  /// [HubEvents.incomingCalls].
  Future<List<IncomingCall>> incomingCalls() =>
      _decodeList('incoming_calls', const {}, IncomingCall.fromJson);

  /// The calls this device is joining or in, each as [callSession] tells
  /// of it, which outlive a hot restart of the user interface.
  /// The calls going on in the account's rooms, and those this device is
  /// joining or in, each as [callSession] tells of it; later changes arrive
  /// through [HubEvents.callSession], and a call starting through
  /// [HubEvents.callLogChanged].
  Future<List<CallSession>> ongoingCalls() =>
      _decodeList('ongoing_calls', const {}, CallSession.fromJson);

  /// A page of the calls of the account's joined rooms, the newest first,
  /// older than [before] when given. [query] keeps the calls of rooms named
  /// like it or with someone named like it.
  Future<CallLogPage> callLog({
    CallLogEntry? before,
    int limit = 50,
    bool missedOnly = false,
    String? query,
  }) => _decode('call_log', {
    'before': before?.position,
    'limit': limit,
    'missedOnly': missedOnly,
    'query': query,
  }, CallLogPage.fromJson);

  /// Removes the call from the log on this device only.
  Future<void> hideCallLogEntry(String roomId, String eventId) =>
      _call('hide_call_log_entry', {'roomId': roomId, 'eventId': eventId});

  /// The user has seen the missed calls, which badge the calls no more.
  Future<void> markMissedCallsSeen() => _call('mark_missed_calls_seen');

  /// The missed calls the user has not seen; changes arrive through
  /// [HubEvents.callLogChanged].
  Future<int> unseenMissedCalls() async {
    final result = await _run('unseen_missed_calls');
    return result.value as int;
  }

  Future<List<CallSession>> ownCalls() =>
      _decodeList('own_calls', const {}, CallSession.fromJson);

  /// Takes the call [eventId] rang in the room with as answered on this
  /// device, which it then rings no more whatever becomes of the join, and
  /// tells whether it would still ring had it not been answered.
  Future<bool> answerCall(String roomId, String eventId) async {
    final result = await _run('answer_call', {
      'roomId': roomId,
      'eventId': eventId,
    });
    return result.value as bool;
  }

  /// Declines the call [eventId] rang in the room with, on every device of
  /// the account and for the caller. Answering is [answerCall], then
  /// [joinCall].
  Future<void> declineCall(String roomId, String eventId) =>
      _call('decline_call', {'roomId': roomId, 'eventId': eventId});

  Future<RoomSecuritySettings> roomSecuritySettings(String roomId) => _decode(
    'room_security_settings',
    {'roomId': roomId},
    RoomSecuritySettings.fromJson,
  );

  /// Like [setRoomName], these throw a [HubErrorCode.forbidden] error when
  /// the caller's power level does not allow the change, and resolve once
  /// sync has delivered it, or after a short wait if sync is slow.
  ///
  /// [allowedSpaceIds] names the spaces whose members may join a restricted
  /// room and must not be empty for one.
  Future<void> setRoomJoinRule(
    String roomId,
    RoomJoinRule joinRule, {
    List<String> allowedSpaceIds = const [],
  }) => _call('set_room_join_rule', {
    'roomId': roomId,
    'joinRule': joinRule.name,
    'allowedSpaceIds': allowedSpaceIds,
  });

  Future<void> setRoomHistoryVisibility(
    String roomId,
    RoomHistoryVisibility visibility,
  ) => _call('set_room_history_visibility', {
    'roomId': roomId,
    'historyVisibility': visibility.name,
  });

  /// Encryption can never be turned off again.
  Future<void> enableRoomEncryption(String roomId) =>
      _call('enable_room_encryption', {'roomId': roomId});

  Future<void> setRoomDirectoryVisibility(
    String roomId, {
    required bool published,
  }) => _call('set_room_directory_visibility', {
    'roomId': roomId,
    'published': published,
  });

  /// Publishes `#[localpart]:` the user's homeserver for the room; a room
  /// without a main address gets it as one when the user may set it. Throws
  /// a [HubErrorCode.invalid] error for a malformed [localpart].
  Future<AddedRoomAlias> addRoomAlias(String roomId, String localpart) =>
      _decode('add_room_alias', {
        'roomId': roomId,
        'localpart': localpart,
      }, AddedRoomAlias.fromJson);

  /// Also drops [alias] from the room's main and alternative addresses,
  /// which needs [RoomSecurityPermissions.canChangeMainAddress]; deleting
  /// the address itself is up to the homeserver.
  Future<void> removeRoomAlias(String roomId, String alias) =>
      _call('remove_room_alias', {'roomId': roomId, 'alias': alias});

  /// [alias] must already be published; `null` removes the main address.
  Future<void> setRoomCanonicalAlias(String roomId, String? alias) =>
      _call('set_room_canonical_alias', {'roomId': roomId, 'alias': alias});

  /// Throws when the read receipt could not be sent; Rust then retries it
  /// once sync recovers from a failure.
  Future<void> markRoomAsRead(String roomId) =>
      _call('mark_room_as_read', {'roomId': roomId});

  /// Moves the room's read marker and read receipt up to [eventId], the
  /// newest message the user has seen; with [reachedLatest] the whole room
  /// counts as read, as with [markRoomAsRead]. Neither ever moves back.
  /// Without [showsDeletedMessages] the page hides them, so none of them is
  /// a message the user has yet to see.
  Future<void> markRoomReadUpTo(
    String roomId,
    String eventId, {
    required bool reachedLatest,
    required bool showsDeletedMessages,
  }) => _call('mark_room_read_up_to', {
    'roomId': roomId,
    'eventId': eventId,
    'reachedLatest': reachedLatest,
    'showsDeletedMessages': showsDeletedMessages,
  });

  /// The event to load a focused timeline around to show where the room's
  /// unread messages start, when the live timeline has not loaded that far
  /// back; `null` when it has, or nothing is unread.
  Future<String?> timelineUnloadedOldestUnreadEvent(String roomId) async {
    final result = await _run('timeline_unloaded_oldest_unread_event', {
      'roomId': roomId,
    });
    return result.value as String?;
  }

  /// The event IDs of the room's unread mentions of the user, oldest first:
  /// the messages that make up the room's unread mention count.
  Future<List<String>> roomUnreadMentions(String roomId) async {
    final result = await _run('room_unread_mentions', {'roomId': roomId});
    return (result.value as List<Object?>).cast<String>();
  }

  /// Whether the homeserver can find a room's event by date
  /// (`timestamp_to_event`).
  Future<bool> jumpToDateSupported() async {
    final result = await _run('jump_to_date_supported', const {});
    return result.value as bool;
  }

  /// The first event at or after [time] that the room's main view can be
  /// focused on, or null when the room has nothing from then on. Throws with
  /// [HubErrorCode.unsupported] when the homeserver cannot look it up.
  Future<String?> roomEventAt(String roomId, DateTime time) async {
    final result = await _run('room_event_at', {
      'roomId': roomId,
      'timestampMs': time.millisecondsSinceEpoch,
    });
    return result.value as String?;
  }

  /// Downloads the keys of the room's undecryptable messages from key backup
  /// and retries decrypting them. Throws with the reason when some keys could
  /// not be obtained.
  Future<void> retryRoomDecryption(String roomId) =>
      _call('retry_room_decryption', {'roomId': roomId});

  // Timeline

  // Timeline commands accept an optional `threadRootEventId`; when set they
  // act on that thread's timeline instead of the room's main timeline. Those
  // that act on shown messages also accept `focusedEventId`, the event a
  // focused timeline opened with [focusedTimelineOpen] was loaded around.

  Future<void> timelineOpen(String roomId, {String? threadRootEventId}) =>
      _call('timeline_open', {
        'roomId': roomId,
        'threadRootEventId': threadRootEventId,
      });

  /// Returns whether the start of the room (or thread) history has been
  /// reached.
  Future<bool> timelineLoadPrevious(
    String roomId,
    int limit, {
    String? threadRootEventId,
    String? focusedEventId,
  }) async {
    final result = await _run('timeline_load_previous', {
      'roomId': roomId,
      'threadRootEventId': threadRootEventId,
      'focusedEventId': focusedEventId,
      'limit': limit,
    });
    return result.value as bool;
  }

  /// Returns whether the newest message has been reached, which a live
  /// timeline always has.
  Future<bool> timelineLoadNext(
    String roomId,
    int limit, {
    String? threadRootEventId,
    String? focusedEventId,
  }) async {
    final result = await _run('timeline_load_next', {
      'roomId': roomId,
      'threadRootEventId': threadRootEventId,
      'focusedEventId': focusedEventId,
      'limit': limit,
    });
    return result.value as bool;
  }

  /// Fetches the message the reply [eventId] quotes with a single request;
  /// the reply's `replyDetails` in the timeline then show it.
  ///
  /// Returns `false` when the timeline does not hold the reply yet, e.g. one
  /// carried over from the timeline a rebuilt one replaced.
  Future<bool> timelineFetchReplyDetails(
    String roomId,
    String eventId, {
    String? threadRootEventId,
    String? focusedEventId,
  }) async {
    final result = await _run('timeline_fetch_reply_details', {
      'roomId': roomId,
      'threadRootEventId': threadRootEventId,
      'focusedEventId': focusedEventId,
      'eventId': eventId,
    });
    return result.value as bool;
  }

  /// Loads the timeline around [eventId] with a single request, however old
  /// the event is. Fails when the event cannot be loaded (offline, no access,
  /// deleted).
  Future<FocusedTimelineOpening> focusedTimelineOpen(
    String roomId,
    String eventId, {
    String? threadRootEventId,
  }) => _decode('focused_timeline_open', {
    'roomId': roomId,
    'threadRootEventId': threadRootEventId,
    'focusedEventId': eventId,
  }, FocusedTimelineOpening.fromJson);

  /// Releases a timeline opened with [focusedTimelineOpen].
  Future<void> focusedTimelineClose(
    String roomId,
    String eventId, {
    String? threadRootEventId,
  }) => _call('focused_timeline_close', {
    'roomId': roomId,
    'threadRootEventId': threadRootEventId,
    'focusedEventId': eventId,
  });

  /// Releases a room's main timeline opened with [timelineOpen]. Rust keeps
  /// it for a while for the room list, but may drop it once released.
  Future<void> timelineClose(String roomId) =>
      _call('timeline_close', {'roomId': roomId});

  /// Releases a thread timeline opened with [timelineOpen].
  Future<void> threadTimelineClose(String roomId, String threadRootEventId) =>
      _call('thread_timeline_close', {
        'roomId': roomId,
        'threadRootEventId': threadRootEventId,
      });

  /// Without [loadMore] the list is reloaded from the first page.
  Future<RoomThreadsPage> roomThreads(String roomId, {bool loadMore = false}) =>
      _decode('room_threads', {
        'roomId': roomId,
        'loadMore': loadMore,
      }, RoomThreadsPage.fromJson);

  /// Fetches the latest reply of a thread whose summary arrived without one.
  Future<ThreadEventPreview?> threadLatestReply(
    String roomId,
    String threadRootEventId,
  ) async {
    final result = await _run('thread_latest_reply', {
      'roomId': roomId,
      'threadRootEventId': threadRootEventId,
    });
    final json = result.value;
    return json == null ? null : ThreadEventPreview.fromJson(json as JsonMap);
  }

  // Drafts

  Future<ComposerDraft?> loadComposerDraft(
    String roomId,
    ComposerDraftSlot slot, {
    String? threadRootEventId,
  }) async {
    final result = await _run('load_composer_draft', {
      'roomId': roomId,
      'threadRootEventId': threadRootEventId,
      'slot': slot.name,
    });
    final json = result.value;
    return json == null ? null : ComposerDraft.fromJson(json as JsonMap);
  }

  /// Stores [draft] in [slot], or removes the stored draft when it is empty.
  Future<void> saveComposerDraft(
    String roomId,
    ComposerDraftSlot slot,
    ComposerDraft draft, {
    String? threadRootEventId,
  }) => _call('save_composer_draft', {
    'roomId': roomId,
    'threadRootEventId': threadRootEventId,
    'slot': slot.name,
    'draft': draft.toJson(),
  });

  /// Loads one event outside any timeline, e.g. the reply target of a
  /// restored draft that the timeline has not paginated to.
  Future<ThreadEventPreview?> roomEventPreview(
    String roomId,
    String eventId,
  ) async {
    final result = await _run('room_event_preview', {
      'roomId': roomId,
      'eventId': eventId,
    });
    final json = result.value;
    return json == null ? null : ThreadEventPreview.fromJson(json as JsonMap);
  }

  /// Searches the room's recent history for messages matching [query] and
  /// [filter]; an empty query lists every message the filter lets through.
  ///
  /// With [useServerSearch], a query in an unencrypted room is searched on
  /// the homeserver instead, across all of its history; its pages continue
  /// from [serverNextBatch] rather than [anchorMessageId].
  Future<MessageSearchPage> searchMessages({
    required String roomId,
    required String query,
    MessageSearchFilter filter = MessageSearchFilter.none,
    String? anchorMessageId,
    required int limit,
    required int searchBackwardsLimit,
    bool useServerSearch = false,
    bool useLocalIndex = false,
    String? serverNextBatch,
  }) => _decode('message_search', {
    'roomId': roomId,
    'query': query,
    'filter': filter.toJson(),
    'anchorMessageId': anchorMessageId,
    'limit': limit,
    'searchBackwardsLimit': searchBackwardsLimit,
    'useServerSearch': useServerSearch,
    'useLocalIndex': useLocalIndex,
    'serverNextBatch': serverNextBatch,
  }, MessageSearchPage.fromJson);

  /// Stops the room's in-flight search from backfilling further history.
  Future<void> cancelMessageSearch(String roomId) =>
      _call('message_search_cancel', {'roomId': roomId});

  /// Searches every room the account is in for [query], newest first: the
  /// encrypted ones in the local index, the others on the homeserver with
  /// [useServerSearch] and otherwise in what this device holds of them.
  ///
  /// Without a [cursor] this starts a search, which ends the one before;
  /// the cursor of a page gets the next one.
  Future<GlobalMessageSearchPage> searchAllMessages({
    required String query,
    MessageSearchFilter filter = MessageSearchFilter.none,
    required int limit,
    bool useServerSearch = false,
    String? cursor,
  }) => _decode('global_message_search', {
    'query': query,
    'filter': filter.toJson(),
    'limit': limit,
    'useServerSearch': useServerSearch,
    'cursor': cursor,
  }, GlobalMessageSearchPage.fromJson);

  /// Stops the search across rooms that is in flight, if any.
  Future<void> cancelGlobalMessageSearch() =>
      _call('global_message_search_cancel');

  Future<RoomMediaPage> roomMediaPage({
    required String roomId,
    String? anchorMessageId,
    required RoomMediaPageDirection direction,
    required int limit,
  }) => _decode('room_media_page', {
    'roomId': roomId,
    'anchorMessageId': anchorMessageId,
    'direction': direction.name,
    'limit': limit,
  }, RoomMediaPage.fromJson);

  /// Room images and videos older than [from] (the newest when omitted),
  /// paged through the room's history without touching the open timeline.
  Future<RoomMediaHistoryPage> roomMediaHistory({
    required String roomId,
    String? from,
    required int limit,
  }) => _decode('room_media_history', {
    'roomId': roomId,
    'from': from,
    'limit': limit,
  }, RoomMediaHistoryPage.fromJson);

  // Media

  Future<Uint8List?> messageImage({
    required String roomId,
    required String imageSource,
    String? imageThumbnailSource,
    required int width,
    required int height,
    bool original = false,
    bool animated = false,
    bool refetch = false,
  }) => _bytes('message_image', {
    'roomId': roomId,
    'imageSource': imageSource,
    'imageThumbnailSource': imageThumbnailSource,
    'width': width,
    'height': height,
    'original': original,
    'animated': animated,
    'refetch': refetch,
  });

  /// Fetches an image addressed only by its mxc URI, such as an inline
  /// emoticon; [original] skips thumbnailing so animations survive. With
  /// [refetch] (and in [messageImage]), copies in Rust's media cache are
  /// dropped first, for when the stored copy did not decode.
  Future<Uint8List?> mxcImage({
    required String url,
    required int width,
    required int height,
    bool original = false,
    bool refetch = false,
  }) => _bytes('mxc_image', {
    'url': url,
    'width': width,
    'height': height,
    'original': original,
    'refetch': refetch,
  });

  /// What the homeserver reads of the web page at [url], linked to in a
  /// message of [roomId], cached in Rust by URL. Its preview is null when
  /// there is nothing to show, also where the server could not read the page
  /// or has no previews. Rust refuses where the room is encrypted, unless
  /// [inEncryptedRooms], or not known to be either.
  Future<LinkPreviewAnswer> linkPreview(
    String roomId,
    String url, {
    required bool inEncryptedRooms,
  }) => _decode('link_preview', {
    'roomId': roomId,
    'url': url,
    'inEncryptedRooms': inEncryptedRooms,
  }, LinkPreviewAnswer.fromJson);

  /// Returns a local, decrypted copy of a message's media for playing it,
  /// fetching it first unless it is cached. The cache keeps the copy until
  /// the lease is released, which the caller does once its player is done
  /// with it. Progress arrives on [HubEvents.mediaFileProgress]. [fileName]
  /// and [mimeType] give the copy the extension some players go by. A file
  /// turning out larger than [maxBytes], whatever [declaredSize] said, is
  /// not fetched further and throws [HubErrorCode.tooLarge].
  Future<MediaFileLease> mediaFile({
    required String roomId,
    required String mediaSource,
    String? fileName,
    String? mimeType,
    int? declaredSize,
    int? maxBytes,
  }) async {
    // The lease outlives the switch that ends the player holding it, and it
    // is only the account that gave it out that can take it back.
    final account = AccountHub(accountId);
    final result = await account._run('message_media_file', {
      'roomId': roomId,
      'mediaSource': mediaSource,
      'fileName': ?fileName,
      'mimeType': ?mimeType,
      'declaredSize': ?declaredSize,
      'maxBytes': ?maxBytes,
    });
    final json = result.value as JsonMap;
    final lease = json.integer('lease');
    return MediaFileLease(
      json.string('path'),
      () => unawaited(
        account
            ._call('message_media_file_release', {'lease': lease})
            .then<void>((_) {}, onError: (_) {}),
      ),
    );
  }

  /// Starts saving a message's file to [destinationPath] and returns the id
  /// of the [Transfer] that reports its progress. [declaredSize], the size
  /// the message states, is the total shown when the server sends no length.
  Future<String> startFileDownload({
    required String roomId,
    required String fileSource,
    required String destinationPath,
    required String fileName,
    int? declaredSize,
  }) async {
    final result = await _run('message_file_download', {
      'roomId': roomId,
      'fileSource': fileSource,
      'destinationPath': destinationPath,
      'fileName': fileName,
      'declaredSize': ?declaredSize,
    });
    return result.value as String;
  }

  /// Saves [bytes] to [destinationPath], replacing a file there only once
  /// all of them are written, so a failed save keeps it as it was.
  Future<void> saveFile({
    required String destinationPath,
    required Uint8List bytes,
  }) => _call('save_file', {'destinationPath': destinationPath}, bytes);

  // Transfers

  Future<List<Transfer>> transfers() async {
    final result = await _run('transfer_list');
    return (result.value as List<Object?>)
        .map((item) => Transfer.fromJson(item as JsonMap))
        .toList();
  }

  /// Returns `false` when the transfer finished before it could be stopped.
  Future<bool> cancelTransfer(String transferId) async {
    final result = await _run('transfer_cancel', {'transferId': transferId});
    return result.value as bool;
  }

  Future<void> retryTransfer(String transferId) =>
      _call('transfer_retry', {'transferId': transferId});

  Future<void> dismissTransfer(String transferId) =>
      _call('transfer_dismiss', {'transferId': transferId});

  // Messages

  /// Sends an `m.text`, or an `m.emote` when [isEmote].
  Future<void> sendMessage({
    required String roomId,
    String? threadRootEventId,
    required String body,
    String? formattedBody,
    List<String> mentions = const [],
    bool mentionsRoom = false,
    String? replyToEventId,
    bool isEmote = false,
  }) => _call('send_message', {
    'roomId': roomId,
    'threadRootEventId': threadRootEventId,
    'body': body,
    'formattedBody': formattedBody,
    'mentions': mentions,
    'mentionsRoom': mentionsRoom,
    'replyToEventId': replyToEventId,
    'isEmote': isEmote,
  });

  /// Sends the image at [sourcePath], which Rust reads itself, or [bytes] for
  /// an image that only exists in memory. Rust compresses it and removes its
  /// metadata, unless [sendOriginal] asks for the file as it is.
  Future<void> sendImage({
    required String roomId,
    String? threadRootEventId,
    required String fileName,
    required String mimeType,
    String? sourcePath,
    Uint8List? bytes,
    required int width,
    required int height,
    String? replyToEventId,
    bool isSpoiler = false,
    String? spoilerReason,
    String? caption,
    bool sendOriginal = false,
  }) {
    assert((sourcePath == null) != (bytes == null));
    return _call('send_image', {
      'roomId': roomId,
      'threadRootEventId': threadRootEventId,
      'fileName': fileName,
      'mimeType': mimeType,
      'sourcePath': sourcePath,
      'width': width,
      'height': height,
      'replyToEventId': replyToEventId,
      'isSpoiler': isSpoiler,
      'spoilerReason': spoilerReason,
      'caption': caption,
      'sendOriginal': sendOriginal,
    }, bytes);
  }

  Future<void> sendAudio({
    required String roomId,
    String? threadRootEventId,
    required String fileName,
    required String mimeType,
    required String sourcePath,
    required int durationMillis,
    String? replyToEventId,
  }) => _call('send_audio', {
    'roomId': roomId,
    'threadRootEventId': threadRootEventId,
    'fileName': fileName,
    'mimeType': mimeType,
    'sourcePath': sourcePath,
    'durationMillis': durationMillis,
    'replyToEventId': replyToEventId,
  });

  /// Like [sendVideo], a file [isTemporary] may be deleted once this
  /// returns.
  Future<void> sendFile({
    required String roomId,
    String? threadRootEventId,
    required String fileName,
    required String mimeType,
    required String sourcePath,
    required int fileSize,
    String? caption,
    String? replyToEventId,
    bool isTemporary = false,
  }) => _call('send_file', {
    'roomId': roomId,
    'threadRootEventId': threadRootEventId,
    'fileName': fileName,
    'mimeType': mimeType,
    'sourcePath': sourcePath,
    'fileSize': fileSize,
    'caption': caption,
    'replyToEventId': replyToEventId,
    'isTemporary': isTemporary,
  });

  /// Sends a video with the size, length and still frame the platform read
  /// of it. Without a [thumbnail] it is sent without a still frame. Its
  /// metadata, such as where it was recorded, is left out unless
  /// [sendOriginal] asks for the file as it is; a video whose metadata cannot
  /// be found fails with [HubErrorCode.metadataNotRemovable] then.
  ///
  /// A file [isTemporary] is copied before this returns, so the caller may
  /// delete it then; others may be read from where they are until uploaded.
  Future<void> sendVideo({
    required String roomId,
    String? threadRootEventId,
    required String fileName,
    required String mimeType,
    required String sourcePath,
    required int fileSize,
    required int width,
    required int height,
    Duration? duration,
    VideoThumbnailFile? thumbnail,
    String? caption,
    String? replyToEventId,
    bool isTemporary = false,
    bool sendOriginal = false,
  }) => _call('send_video', {
    'roomId': roomId,
    'threadRootEventId': threadRootEventId,
    'fileName': fileName,
    'mimeType': mimeType,
    'sourcePath': sourcePath,
    'fileSize': fileSize,
    'width': width,
    'height': height,
    'durationMillis': duration?.inMilliseconds,
    'thumbnail': thumbnail?.toJson(),
    'caption': caption,
    'replyToEventId': replyToEventId,
    'isTemporary': isTemporary,
    'sendOriginal': sendOriginal,
  });

  Future<void> editMessage({
    required String roomId,
    String? threadRootEventId,
    String? focusedEventId,
    required String eventId,
    required String body,
    String? formattedBody,
    List<String> mentions = const [],
    bool mentionsRoom = false,
  }) => _call('edit_message', {
    'roomId': roomId,
    'threadRootEventId': threadRootEventId,
    'focusedEventId': focusedEventId,
    'eventId': eventId,
    'body': body,
    'formattedBody': formattedBody,
    'mentions': mentions,
    'mentionsRoom': mentionsRoom,
  });

  Future<void> deleteMessage(
    String roomId,
    String eventId, {
    String? threadRootEventId,
    String? focusedEventId,
  }) => _call('delete_message', {
    'roomId': roomId,
    'threadRootEventId': threadRootEventId,
    'focusedEventId': focusedEventId,
    'eventId': eventId,
  });

  /// Fails with a readable reason when the user may not change the pins.
  Future<void> pinMessage(String roomId, String eventId) =>
      _call('pin_message', {'roomId': roomId, 'eventId': eventId});

  Future<void> unpinMessage(String roomId, String eventId) =>
      _call('unpin_message', {'roomId': roomId, 'eventId': eventId});

  /// Fetched from the homeserver on every call, since edits of a message
  /// the timeline has not loaded are not known locally.
  ///
  /// [shownEditEventId] is the edit the timeline item shows, which the
  /// history marks as current.
  Future<MessageEditHistory> messageEditHistory(
    String roomId,
    String eventId, {
    String? shownEditEventId,
  }) => _decode('message_edit_history', {
    'roomId': roomId,
    'eventId': eventId,
    'shownEditEventId': ?shownEditEventId,
  }, MessageEditHistory.fromJson);

  /// Read from the store, fetching the event only if it is not there.
  Future<EventSource> eventSource(String roomId, String eventId) => _decode(
    'event_source',
    {'roomId': roomId, 'eventId': eventId},
    EventSource.fromJson,
  );

  /// Updates arrive through [HubEvents.pinnedMessages] while the room's
  /// timeline is open.
  Future<PinnedMessages> pinnedMessages(String roomId) =>
      _decode('pinned_messages', {'roomId': roomId}, PinnedMessages.fromJson);

  /// Updates arrive through [HubEvents.typingUsers].
  Future<TypingUsers> typingUsers(String roomId) =>
      _decode('typing_users', {'roomId': roomId}, TypingUsers.fromJson);

  /// The rooms where someone is typing now; updates arrive through
  /// [HubEvents.typingUsers].
  Future<List<TypingUsers>> allTypingUsers() =>
      _decodeList('all_typing_users', const {}, TypingUsers.fromJson);

  /// Each notice that the user is typing lasts a few seconds; see
  /// `TypingNoticeSender` for how they are renewed and throttled.
  Future<void> sendTypingNotice(String roomId, {required bool typing}) =>
      _call('send_typing_notice', {'roomId': roomId, 'typing': typing});

  Future<void> retryMessage(
    String roomId,
    String transactionId, {
    String? threadRootEventId,
  }) => _call('retry_message', {
    'roomId': roomId,
    'threadRootEventId': threadRootEventId,
    'transactionId': transactionId,
  });

  Future<void> discardUnsentMessage(
    String roomId,
    String transactionId, {
    String? threadRootEventId,
  }) => _call('discard_unsent_message', {
    'roomId': roomId,
    'threadRootEventId': threadRootEventId,
    'transactionId': transactionId,
  });

  Future<void> reportMessage({
    required String roomId,
    required String eventId,
    String? reason,
  }) => _call('report_message', {
    'roomId': roomId,
    'eventId': eventId,
    'reason': reason,
  });

  /// Reports the room itself, not a message in it, to the homeserver
  /// administrators. The reason may be empty.
  Future<void> reportRoom({required String roomId, required String reason}) =>
      _call('report_room', {'roomId': roomId, 'reason': reason});

  Future<ForwardMessagesResult> forwardMessages({
    required String sourceRoomId,
    String? sourceThreadRootEventId,
    String? sourceFocusedEventId,
    required List<String> sourceEventIds,
    required List<String> targetRoomIds,
  }) => _decode('forward_messages', {
    'sourceRoomId': sourceRoomId,
    'sourceThreadRootEventId': sourceThreadRootEventId,
    'sourceFocusedEventId': sourceFocusedEventId,
    'sourceEventIds': sourceEventIds,
    'targetRoomIds': targetRoomIds,
  }, ForwardMessagesResult.fromJson);

  /// Returns whether the reaction was added (true) or removed (false).
  /// [shortcode] names a custom image reaction whose [key] is an mxc URI
  /// (MSC4027); it is sent when the reaction is added.
  Future<bool> toggleReaction({
    required String roomId,
    String? threadRootEventId,
    String? focusedEventId,
    required String eventId,
    required String key,
    String? shortcode,
  }) async {
    final result = await _run('toggle_reaction', {
      'roomId': roomId,
      'threadRootEventId': threadRootEventId,
      'focusedEventId': focusedEventId,
      'eventId': eventId,
      'key': key,
      'shortcode': shortcode,
    });
    return result.value as bool;
  }

  // Stickers and image packs (MSC2545)

  /// The user's personal pack first, then packs of [roomId], then room packs
  /// enabled in every room.
  Future<List<ImagePack>> imagePacks({String? roomId}) =>
      _decodeList('image_packs', {'roomId': roomId}, ImagePack.fromJson);

  // Recent emoji (account data)

  /// The account's recently used emoji, most used first.
  Future<List<String>> recentEmoji() => _stringList('recent_emoji');

  /// What sync last stored, with Element's defaults for what is not set.
  Future<MediaPreviewConfig> mediaPreviewConfig() =>
      _decode('media_preview_config', {}, MediaPreviewConfig.fromJson);

  /// Changes what is given and keeps the rest; the change comes back through
  /// [HubEvents.mediaPreviewConfig] once sync brings it.
  Future<void> setMediaPreviewConfig({
    MediaPreviewMode? mediaPreviews,
    bool? hidesInviteAvatars,
  }) => _call('set_media_preview_config', {
    'mediaPreviews': ?mediaPreviews?.name,
    'hidesInviteAvatars': ?hidesInviteAvatars,
  });

  /// Counts one use of each of [emoji]; Rust writes them in the background
  /// and reports the new list through [HubEvents.recentEmoji].
  Future<void> recordRecentEmoji(Iterable<String> emoji) =>
      _call('record_recent_emoji', {'emoji': emoji.toList()});

  Future<List<String>> _stringList(
    String command, [
    Map<String, Object?> args = const {},
  ]) async {
    final result = await _run(command, args);
    return List.unmodifiable((result.value as List<Object?>).cast<String>());
  }

  Future<void> sendSticker({
    required String roomId,
    String? threadRootEventId,
    required ImagePackImage image,
    String? replyToEventId,
  }) => _call('send_sticker', {
    'roomId': roomId,
    'threadRootEventId': threadRootEventId,
    'image': image.toJson(),
    'replyToEventId': replyToEventId,
  });

  /// Adds the image of a message, whose `MediaSource` JSON is [source], to
  /// the personal pack. One that came encrypted is uploaded again readable,
  /// as packs cannot carry keys, and the `url` of [image] is replaced by
  /// where it went. An image the pack already has is not added again.
  ///
  /// Pack edits answer with the refreshed pack list for [roomId].
  Future<List<ImagePack>> addMessageImageToUserPack({
    required String source,
    required ImagePackImage image,
    String? roomId,
  }) => _decodeList('add_message_image_to_user_pack', {
    'source': source,
    'image': image.toJson(),
    'roomId': roomId,
  }, ImagePack.fromJson);

  /// Uploads [bytes] and adds them to the personal pack; the `url` of [image]
  /// is replaced by the uploaded content URI.
  Future<List<ImagePack>> uploadImageToUserPack({
    required ImagePackImage image,
    required Uint8List bytes,
    String? roomId,
  }) async {
    final result = await _run('upload_image_to_user_pack', {
      'image': image.toJson(),
      'roomId': roomId,
    }, bytes);
    return (result.value as List<Object?>)
        .map((item) => ImagePack.fromJson(item as JsonMap))
        .toList();
  }

  Future<List<ImagePack>> removeImageFromUserPack({
    required String shortcode,
    String? roomId,
  }) => _decodeList('remove_image_from_user_pack', {
    'shortcode': shortcode,
    'roomId': roomId,
  }, ImagePack.fromJson);

  Future<List<ImagePack>> setImagePackEnabledGlobally({
    required String packRoomId,
    required String stateKey,
    required bool enabled,
    String? roomId,
  }) => _decodeList('set_image_pack_enabled_globally', {
    'packRoomId': packRoomId,
    'stateKey': stateKey,
    'enabled': enabled,
    'roomId': roomId,
  }, ImagePack.fromJson);

  Future<void> sendPoll({
    required String roomId,
    String? threadRootEventId,
    required String question,
    required List<String> answers,
    required bool hideResultsUntilClosed,
    required int maxSelections,
  }) => _call('send_poll', {
    'roomId': roomId,
    'threadRootEventId': threadRootEventId,
    'question': question,
    'answers': answers,
    'hideResultsUntilClosed': hideResultsUntilClosed,
    'maxSelections': maxSelections,
  });

  /// Replaces the user's own poll while it is open and nobody has voted;
  /// otherwise nothing is sent and the outcome says why.
  Future<PollEditOutcome> editPoll({
    required String roomId,
    String? threadRootEventId,
    String? focusedEventId,
    required String pollEventId,
    required String question,
    required List<String> answers,
    required bool hideResultsUntilClosed,
    required int maxSelections,
  }) async {
    final result = await _run('edit_poll', {
      'roomId': roomId,
      'threadRootEventId': threadRootEventId,
      'focusedEventId': focusedEventId,
      'pollEventId': pollEventId,
      'question': question,
      'answers': answers,
      'hideResultsUntilClosed': hideResultsUntilClosed,
      'maxSelections': maxSelections,
    });
    return enumFromJson(PollEditOutcome.values, result.value as String);
  }

  Future<void> endPoll(
    String roomId,
    String pollEventId, {
    String? threadRootEventId,
    String? focusedEventId,
  }) => _call('end_poll', {
    'roomId': roomId,
    'threadRootEventId': threadRootEventId,
    'focusedEventId': focusedEventId,
    'pollEventId': pollEventId,
  });

  /// Chooses [answerId] of a poll, or takes it back; the hub works out the
  /// whole choice from the user's latest one, sent or not.
  Future<void> togglePollAnswer({
    required String roomId,
    String? threadRootEventId,
    String? focusedEventId,
    required String pollEventId,
    required String answerId,
  }) => _call('toggle_poll_answer', {
    'roomId': roomId,
    'threadRootEventId': threadRootEventId,
    'focusedEventId': focusedEventId,
    'pollEventId': pollEventId,
    'answerId': answerId,
  });

  // Discovery

  Future<List<DiscoverRoomEntry>> discoverRooms({
    required String homeserver,
    required String query,
    bool spacesOnly = false,
    CommandCancellation? cancellation,
  }) => _decodeList(
    'discover_rooms',
    {'homeserver': homeserver, 'query': query, 'spacesOnly': spacesOnly},
    DiscoverRoomEntry.fromJson,
    cancellation: cancellation,
  );

  /// The room an entered address or ID points to, or `null` when [query] is
  /// neither. Offered even when the room cannot be previewed. [via] names
  /// servers that know the room, as a link to it does.
  Future<DiscoverRoomEntry?> lookupRoomAddress(
    String query, {
    List<String> via = const [],
  }) async {
    final result = await _run('lookup_room_address', {
      'query': query,
      'via': via,
    });
    final json = result.value as JsonMap?;
    return json == null ? null : DiscoverRoomEntry.fromJson(json);
  }

  /// The summary of a room the user is not in, and its recent history when
  /// anyone may read it. Stores nothing: closing the preview leaves no trace
  /// of the room.
  Future<RoomPreview> previewRoom(
    String roomIdOrAlias, {
    List<String> via = const [],
  }) => _decode('preview_room', {
    'roomIdOrAlias': roomIdOrAlias,
    'via': via,
  }, RoomPreview.fromJson);

  /// Upgrades [roomId] to the version its details offered, and returns the
  /// id of the new room, which the user is already in.
  Future<String> upgradeRoom(String roomId) async {
    final result = await _run('upgrade_room', {'roomId': roomId});
    return result.value as String;
  }

  /// Joins the room that replaced the upgraded [roomId], unless the user is
  /// in it already, and returns its id.
  Future<String> joinSuccessorRoom(String roomId) async {
    final result = await _run('join_successor_room', {'roomId': roomId});
    return result.value as String;
  }

  /// Returns the joined room id.
  Future<String> joinDiscoveredRoom(
    String roomIdOrAlias, {
    List<String> via = const [],
  }) async {
    final result = await _run('join_discovered_room', {
      'roomIdOrAlias': roomIdOrAlias,
      'via': via,
    });
    return result.value as String;
  }

  /// Asks to join a room that lets people in on request. A room that also
  /// lets space members in ([SpaceJoinAction.joinOrKnock]) is joined right
  /// away when the user is one of them.
  Future<KnockOutcome> knockRoom(
    String roomIdOrAlias, {
    List<String> via = const [],
    String? reason,
    SpaceJoinAction joinAction = SpaceJoinAction.knock,
  }) => _decode('knock_discovered_room', {
    'roomIdOrAlias': roomIdOrAlias,
    'via': via,
    'reason': reason,
    'joinAction': joinAction.name,
  }, KnockOutcome.fromJson);

  /// The user's own membership of the room now, which
  /// [HubEvents.ownMembershipChanged] keeps current from then on.
  Future<OwnMembershipChange> ownMembership(String roomId) => _decode(
    'own_membership',
    {'roomId': roomId},
    OwnMembershipChange.fromJson,
  );

  /// Withdraws a pending request to join.
  Future<void> retractKnock(String roomId) =>
      _call('retract_knock', {'roomId': roomId});

  /// May load the room's members first, to pick the servers that route it.
  Future<RoomPermalinkTarget> roomPermalink(String roomId) => _decode(
    'room_permalink',
    {'roomId': roomId},
    RoomPermalinkTarget.fromJson,
  );

  Future<List<DirectChatUserEntry>> searchDirectChatUsers(
    String query, {
    CommandCancellation? cancellation,
  }) => _decodeList(
    'search_direct_chat_users',
    {'query': query},
    DirectChatUserEntry.fromJson,
    cancellation: cancellation,
  );

  /// The user an entered full user ID names, or `null` when [query] is not
  /// one. Offered even when the profile cannot be fetched.
  Future<DirectChatUserEntry?> lookupDirectChatUser(String query) async {
    final result = await _run('lookup_direct_chat_user', {'query': query});
    final json = result.value as JsonMap?;
    return json == null ? null : DirectChatUserEntry.fromJson(json);
  }

  // Spaces

  /// The joined spaces that are not a child of another joined space.
  Future<List<SpaceRoom>> spaceList() =>
      _decodeList('space_list', const {}, SpaceRoom.fromJson);

  /// Starts loading the space's hierarchy; later changes arrive through
  /// [HubEvents.spaceRoomList]. Balance every call with [closeSpaceRoomList].
  Future<SpaceRoomListSnapshot> openSpaceRoomList(String spaceId) => _decode(
    'open_space_room_list',
    {'spaceId': spaceId},
    SpaceRoomListSnapshot.fromJson,
  );

  Future<void> paginateSpaceRoomList(String spaceId) =>
      _call('paginate_space_room_list', {'spaceId': spaceId});

  Future<void> reloadSpaceRoomList(String spaceId) =>
      _call('reload_space_room_list', {'spaceId': spaceId});

  Future<void> closeSpaceRoomList(String spaceId) =>
      _call('close_space_room_list', {'spaceId': spaceId});

  Future<JoinSpaceRoomOutcome> joinSpaceRoom(SpaceRoom room) async {
    final result = await _run('join_space_room', {
      'roomId': room.roomId,
      'via': room.via,
      'joinAction': room.joinAction.name,
    });
    return enumFromJson(JoinSpaceRoomOutcome.values, result.value as String);
  }

  /// Returns the new space's room id. [aliasLocalpart] is only used for
  /// public spaces.
  Future<String> createSpace({
    required String name,
    String? topic,
    String? aliasLocalpart,
    required bool isPublic,
    String? avatarContentType,
    Uint8List? avatarBytes,
  }) async {
    final result = await _run('create_space', {
      'name': name,
      'topic': topic,
      'aliasLocalpart': aliasLocalpart,
      'isPublic': isPublic,
      'avatarContentType': avatarContentType,
    }, avatarBytes);
    return result.value as String;
  }

  /// Adds joined rooms or subspaces to a space as its children.
  Future<AddRoomsToSpaceResult> addRoomsToSpace(
    String spaceId,
    List<String> roomIds,
  ) => _decode('add_rooms_to_space', {
    'spaceId': spaceId,
    'roomIds': roomIds,
  }, AddRoomsToSpaceResult.fromJson);

  /// The space itself and the joined rooms below it that leaving can include.
  Future<List<LeaveSpaceRoom>> leaveSpacePreview(String spaceId) => _decodeList(
    'leave_space_preview',
    {'spaceId': spaceId},
    LeaveSpaceRoom.fromJson,
  );

  /// Leaves the space along with the given rooms below it.
  Future<void> leaveSpace(String spaceId, List<String> roomIds) =>
      _call('leave_space', {'spaceId': spaceId, 'roomIds': roomIds});

  // Account

  /// `null` when no session is active.
  Future<AccountProfile?> accountInfo() async {
    final result = await _run('account_info');
    final json = result.value as JsonMap?;
    return json == null ? null : AccountProfile.fromJson(json);
  }

  Future<AccountManagement> accountManagement() =>
      _decode('account_management', const {}, AccountManagement.fromJson);

  /// The profile from the local store only; `null` before the first
  /// successful [accountInfo] fetch of this session.
  Future<AccountProfile?> cachedAccountInfo() async {
    final result = await _run('cached_account_info');
    final json = result.value as JsonMap?;
    return json == null ? null : AccountProfile.fromJson(json);
  }

  Future<SyncStatus> syncState() =>
      _decode('sync_state', const {}, SyncStatus.fromJson);

  Future<SearchIndexCoverage> searchIndexCoverage(String roomId) => _decode(
    'search_index_coverage',
    {'roomId': roomId},
    SearchIndexCoverage.fromJson,
  );

  /// Skips the remaining backoff delay after a failed sync.
  Future<void> retrySyncNow() => _call('retry_sync_now');

  Future<List<String>> ignoredUsers() async {
    final result = await _run('ignored_users');
    return (result.value as List<Object?>).cast<String>();
  }

  Future<void> setUserIgnored(String userId, bool ignored) =>
      _call('set_user_ignored', {'userId': userId, 'ignored': ignored});

  // Presence

  /// Asks the server when sync has not delivered this user's presence yet.
  Future<UserPresence> userPresence(String userId) =>
      _decode('user_presence', {'userId': userId}, UserPresence.fromJson);

  /// Locally known presence only; never touches the network.
  Future<List<UserPresence>> userPresences(List<String> userIds) => _decodeList(
    'user_presences',
    {'userIds': userIds},
    UserPresence.fromJson,
  );

  /// Sets our presence on the server and announces it with every sync.
  Future<void> setOwnPresence(PresenceState presence) {
    assert(presence != PresenceState.unknown);
    return _call('set_own_presence', {'presence': presence.name});
  }

  Future<AccountProfile> updateAccountProfile({
    String? displayName,
    AvatarChange avatar = const KeepAvatar(),
  }) async {
    final result = await _run(
      'update_account_profile',
      {'displayName': displayName, 'avatar': avatar.toJson()},
      switch (avatar) {
        ReplaceAvatar(:final bytes) => bytes,
        KeepAvatar() || RemoveAvatar() => null,
      },
    );
    return AccountProfile.fromJson(result.value as JsonMap);
  }

  Future<void> changePassword({
    required String currentPassword,
    required String newPassword,
  }) => _call('change_password', {
    'currentPassword': currentPassword,
    'newPassword': newPassword,
  });

  /// Permanently deactivates the account. On success Rust drops the local
  /// session and emits `HubEvents.loggedOut`, exactly like a logout.
  Future<void> deactivateAccount({required String password}) =>
      _call('deactivate_account', {'password': password});

  // Push

  /// Registers (or replaces) the HTTP pusher for this device on the
  /// homeserver. [dataMessage] selects the gateway's payload flavour
  /// (`android` / `ios` for hedwig). An empty [deviceDisplayName] lets Rust
  /// fall back to the device name known to the homeserver.
  Future<void> setPusher({
    required String pushkey,
    required String appId,
    required String gatewayUrl,
    String? dataMessage,
    String? deviceDisplayName,
    required String lang,
  }) => _call('set_pusher', {
    'pushkey': pushkey,
    'appId': appId,
    'gatewayUrl': gatewayUrl,
    'dataMessage': dataMessage,
    'deviceDisplayName': deviceDisplayName,
    'lang': lang,
  });

  Future<void> deletePusher({required String pushkey, required String appId}) =>
      _call('delete_pusher', {'pushkey': pushkey, 'appId': appId});

  // Devices

  Future<List<DeviceInfo>> listDevices() =>
      _decodeList('list_devices', const {}, DeviceInfo.fromJson);

  Future<void> renameDevice({
    required String deviceId,
    required String displayName,
  }) => _call('rename_device', {
    'deviceId': deviceId,
    'displayName': displayName,
  });

  /// Logs out another session. Pass [password] to answer a
  /// [DevicePasswordRequired] outcome from a previous attempt.
  Future<DeleteDeviceOutcome> deleteDevice({
    required String deviceId,
    String? password,
  }) => _decode('delete_device', {
    'deviceId': deviceId,
    'password': password,
  }, DeleteDeviceOutcome.fromJson);

  // Verification

  Future<VerificationStatus> verificationStatus() =>
      _decode('verification_status', const {}, VerificationStatus.fromJson);

  Future<UserVerificationStatusResult> userVerificationStatus(String userId) =>
      _decode('user_verification_status', {
        'userId': userId,
      }, UserVerificationStatusResult.fromJson);

  /// Updates arrive through [HubEvents.roomIdentityWarnings] while a chat
  /// view shows the room.
  Future<RoomIdentityWarnings> roomIdentityWarnings(String roomId) => _decode(
    'room_identity_warnings',
    {'roomId': roomId},
    RoomIdentityWarnings.fromJson,
  );

  /// Accepts the user's changed identity so it no longer raises a warning: a
  /// verification the identity no longer satisfies is withdrawn, an
  /// unverified one is pinned.
  Future<void> acknowledgeIdentityChange(String userId) =>
      _call('acknowledge_identity_change', {'userId': userId});

  Future<void> recoverWithKey(String recoveryKey) =>
      _call('recover_with_key', {'recoveryKey': recoveryKey});

  /// Returns the new recovery key when the server issued one.
  Future<String?> enableBackup() async {
    final result = await _run('enable_backup');
    return result.value as String?;
  }

  /// Returns the new recovery key when the server issued one.
  Future<String?> resetBackup() async {
    final result = await _run('reset_backup');
    return result.value as String?;
  }

  /// Deletes the key backup and secret storage and replaces the
  /// cross-signing identity; the homeserver usually asks to authenticate.
  Future<IdentityResetStep> startIdentityReset() =>
      _decode('start_identity_reset', const {}, IdentityResetStep.fromJson);

  Future<IdentityResetStep> submitIdentityResetPassword(String password) =>
      _decode('submit_identity_reset_password', {
        'password': password,
      }, IdentityResetStep.fromJson);

  /// Completes once the user approved the reset in the browser, or with
  /// [IdentityResetCancelled] after [cancelIdentityReset].
  Future<IdentityResetStep> awaitIdentityResetApproval() => _decode(
    'await_identity_reset_approval',
    const {},
    IdentityResetStep.fromJson,
  );

  /// Makes [awaitIdentityResetApproval] ask the homeserver again at once,
  /// as when the user is back from the browser.
  Future<void> retryIdentityResetApproval() =>
      _call('retry_identity_reset_approval');

  Future<void> cancelIdentityReset() => _call('cancel_identity_reset');

  /// Returns the flow ID; the flow shows up in [VerificationStatus.flows].
  /// [canScanQrCode] tells whether this device has a camera to scan the
  /// other device's QR code with.
  Future<String> startSasVerification(
    String deviceId, {
    bool canScanQrCode = false,
  }) async {
    final result = await _run('start_sas_verification', {
      'deviceId': deviceId,
      'canScanQrCode': canScanQrCode,
    });
    return result.value as String;
  }

  /// Returns the flow ID; the flow shows up in [VerificationStatus.flows].
  Future<String> startUserVerification(
    String userId, {
    bool canScanQrCode = false,
  }) async {
    final result = await _run('start_user_verification', {
      'userId': userId,
      'canScanQrCode': canScanQrCode,
    });
    return result.value as String;
  }

  Future<void> acceptSasVerification({
    required String userId,
    required String flowId,
    bool canScanQrCode = false,
  }) => _call('accept_sas_verification', {
    'userId': userId,
    'flowId': flowId,
    'canScanQrCode': canScanQrCode,
  });

  /// Whether this account can let a new device in over a QR code.
  Future<QrLoginSupport> qrLoginSupport() =>
      _decode('qr_login_support', const {}, QrLoginSupport.fromJson);

  /// Lets a new device into this account: with the QR code it shows in
  /// [scanned], or else by showing one for it to scan. Answers the attempt
  /// `qr_login_progress` tells of.
  Future<int> qrLoginGrant({Uint8List? scanned}) async {
    final result = await _run('qr_login_grant', const {}, scanned);
    return result.value as int;
  }

  /// Hands over the content of the other device's QR code the user scanned,
  /// see [VerificationFlow.canScanQrCode].
  Future<QrScanResult> scanQrVerification({
    required String userId,
    required String flowId,
    required Uint8List code,
  }) async {
    final result = await _run('scan_qr_verification', {
      'userId': userId,
      'flowId': flowId,
    }, code);
    return enumFromJson(QrScanResult.values, result.value as String);
  }

  /// Starts the emoji comparison of an accepted request whose other side
  /// has not started it, see [VerificationFlow.canStart].
  Future<void> startSasComparison({
    required String userId,
    required String flowId,
  }) => _call('start_sas_comparison', {'userId': userId, 'flowId': flowId});

  /// Declines or withdraws a request, or stops a running comparison.
  Future<void> cancelSasVerification({
    required String userId,
    required String flowId,
  }) => _call('cancel_sas_verification', {'userId': userId, 'flowId': flowId});

  Future<void> confirmSasVerification({
    required String userId,
    required String flowId,
  }) => _call('confirm_sas_verification', {'userId': userId, 'flowId': flowId});

  /// Cancels the emoji comparison with the mismatched-SAS code.
  Future<void> mismatchSasVerification({
    required String userId,
    required String flowId,
  }) =>
      _call('mismatch_sas_verification', {'userId': userId, 'flowId': flowId});

  /// The device that scanned our QR code shows the verification as
  /// successful.
  Future<void> confirmQrVerification({
    required String userId,
    required String flowId,
  }) => _call('confirm_qr_verification', {'userId': userId, 'flowId': flowId});

  /// The device that scanned our QR code does not show success; cancels.
  Future<void> denyQrVerification({
    required String userId,
    required String flowId,
  }) => _call('deny_qr_verification', {'userId': userId, 'flowId': flowId});

  /// Forgets a finished flow once its outcome has been shown.
  Future<void> dismissSasVerification({
    required String userId,
    required String flowId,
  }) => _call('dismiss_sas_verification', {'userId': userId, 'flowId': flowId});
}

/// One account's commands, whichever account is in front. A caller that must
/// stay with its account across a switch holds on to one of these.
final class AccountHub extends AccountCommands {
  const AccountHub(this.accountId);

  @override
  final String? accountId;

  /// Everything this account emits.
  AccountEvents get events => AccountEvents(accountId);
}

const _noAccount = AccountHub(null);

/// What the share extension asks, in its own process beside the app with no
/// account running: each command names the app's data directory, and the
/// account it is about.
final class ShareHub extends AccountCommands {
  const ShareHub(this.dataDir);

  final String dataDir;

  @override
  String? get accountId => null;

  /// The signed-in accounts, the one the app shows first.
  Future<List<AccountSummary>> accounts() => _decode('share_accounts', {
    'dataDir': dataDir,
  }, AccountSummary.listFromJson);

  /// The rooms of [account] as they were last stored, without asking the
  /// server.
  Future<ShareRooms> rooms(String account) => _decode('share_rooms', {
    'dataDir': dataDir,
    'accountId': account,
  }, ShareRooms.fromJson);

  /// The rooms of [account] as the server has them now. Fails without the
  /// server, which leaves what [rooms] gives as it was.
  Future<ShareRooms> refreshRooms(String account) => _decode(
    'share_refresh_rooms',
    {'dataDir': dataDir, 'accountId': account},
    ShareRooms.fromJson,
  );

  /// The file of an avatar's thumbnail, `null` if it can't be had.
  Future<String?> avatar(String account, String url) async {
    final result = await _run('share_avatar', {
      'dataDir': dataDir,
      'accountId': account,
      'url': url,
    });
    return result.value as String?;
  }

  /// Sends [text] and [files] to [roomId] and completes once all of it is
  /// through; [HubEvents.shareProgress] tells how far it is. After a failure
  /// the same [shareId] sends only what is still missing. [cancel] ends it
  /// with [HubErrorCode.cancelled].
  Future<void> send({
    required String shareId,
    required String account,
    required String roomId,
    String? text,
    List<SharedFile> files = const [],
  }) => _call('share_send', {
    'dataDir': dataDir,
    'shareId': shareId,
    'accountId': account,
    'roomId': roomId,
    'text': ?text,
    'files': [
      for (final file in files)
        {
          'path': file.path,
          'fileName': file.name,
          'mimeType': file.mimeType ?? 'application/octet-stream',
          'width': ?file.width,
          'height': ?file.height,
          'durationMillis': ?file.durationMillis,
          'isAnimated': file.isAnimated,
          if (file.thumbnail case final thumbnail?)
            'thumbnail': {
              'path': thumbnail.path,
              'mimeType': thumbnail.mimeType,
              'width': thumbnail.width,
              'height': thumbnail.height,
            },
        },
    ],
  });

  Future<void> cancel(String shareId) =>
      _call('share_cancel', {'shareId': shareId});

  /// Lets go of every account once no share is under way, so that the
  /// process can end.
  Future<void> close() => _call('share_close');
}

/// The commands of whichever account is in front when they are called, and
/// those of the app as a whole, which belong to no account.
final class ForegroundHub extends AccountCommands {
  const ForegroundHub._();

  @override
  String? get accountId => MeteorNative.instance.foregroundAccountId;

  /// The account in front now, also after it stopped being in front.
  AccountHub get current => AccountHub(accountId);

  /// Also applies [hideUnknownEvents] and [sendReadReceipts] before the
  /// session is restored, so the first timelines, previews and receipts
  /// already follow them.
  Future<void> configureStorage(
    String dataDir, {
    required bool hideUnknownEvents,
    required bool sendReadReceipts,
  }) => _noAccount._call('configure_storage', {
    'dataDir': dataDir,
    'hideUnknownEvents': hideUnknownEvents,
    'sendReadReceipts': sendReadReceipts,
  });

  /// Rebuilds open timelines and refreshes room previews to follow the
  /// "Hide unknown events" setting.
  Future<void> setHideUnknownEvents(bool hide) =>
      _noAccount._call('set_hide_unknown_events', {'hide': hide});

  /// Whether reading a room sends public `m.read` receipts rather than
  /// `m.read.private` ones.
  Future<void> setSendReadReceipts(bool send) =>
      _noAccount._call('set_send_read_receipts', {'send': send});

  /// The switches for notifications as the app has them, which Rust goes by
  /// for what it tells of from here on, whatever the settings file says.
  Future<void> setNotificationSwitches({
    required bool enabled,
    required bool mentionsOnly,
  }) => _noAccount._call('set_notification_switches', {
    'enabled': enabled,
    'mentionsOnly': mentionsOnly,
  });

  /// The languages Rust words notifications in where the settings name
  /// none, best first and separated by commas: the one the interface shows.
  Future<void> setNotificationLocales(String locales) =>
      _noAccount._call('set_notification_locales', {'locales': locales});

  /// Makes logins that come back to the app's scheme come back to
  /// [scheme], the one Android's manifest claims for this build.
  Future<void> setBrowserLoginScheme(String scheme) =>
      _noAccount._call('set_browser_login_scheme', {'scheme': scheme});

  /// The Matrix push gateway on the server of the UnifiedPush [endpoint].
  Future<PushGateway> discoverPushGateway(String endpoint) =>
      _noAccount._decode('discover_push_gateway', {
        'endpoint': endpoint,
      }, PushGateway.fromJson);

  Future<LoginTypes> probeLoginTypes(String serverNameOrUrl) =>
      _noAccount._decode('probe_login_types', {
        'serverNameOrUrl': serverNameOrUrl,
      }, LoginTypes.fromJson);

  Future<void> login({
    required String homeserverUrl,
    required String username,
    required String password,
    String? expectedUserId,
  }) => _noAccount._call('login', {
    'homeserverUrl': homeserverUrl,
    'username': username,
    'password': password,
    'expectedUserId': ?expectedUserId,
  });

  /// Every account signed in on this device, in the order they were added.
  Future<List<AccountSummary>> listAccounts() async {
    final result = await _noAccount._run('list_accounts');
    final json = result.value as JsonMap?;
    return json == null ? const [] : AccountSummary.listFromJson(json);
  }

  /// Lets the accounts behind the one in front fetch what they missed where
  /// they do not stay connected, as on phones. Returns before they have.
  Future<void> catchUpOtherAccounts() =>
      _noAccount._call('catch_up_other_accounts');

  /// Leaves the calls of every account, as quitting does.
  Future<void> leaveAllCalls() => _noAccount._call('leave_all_calls');

  /// Refreshes the tokens of the running accounts whose access token is past
  /// half its life, so that the processes the system cuts short, like the
  /// notification service extension, rarely have to. Returns before that.
  Future<void> refreshTokensAhead() => _noAccount._call('refresh_tokens_ahead');

  /// Returns once the answers to the refresh tokens that went out are stored,
  /// and keeps any other from going out. For quitting: an answer the process
  /// takes with it costs the session where the server takes a token once.
  Future<void> landRefreshesBeforeQuitting() =>
      _noAccount._call('land_refreshes_before_quitting');

  /// Ends the running account's session and restores [accountId]'s.
  /// [HubEvents.accountSwitching] and then [HubEvents.sessionRestored]
  /// follow, like a launch.
  Future<void> switchAccount(String accountId) =>
      _noAccount._call('switch_account', {'accountId': accountId});

  /// Removes [accountId], an account that needs a new login, with everything
  /// stored of it on this device.
  Future<void> removeAccount(String accountId) =>
      _noAccount._call('remove_account', {'accountId': accountId});

  /// Stores [drafts] in [accountId], which has left the front, or does
  /// nothing when it is gone.
  Future<void> keepComposerDrafts(
    String accountId,
    List<LeftComposerDraft> drafts,
  ) => _noAccount._call('keep_composer_drafts', {
    'accountId': accountId,
    'drafts': [for (final draft in drafts) draft.toJson()],
  });

  /// [expectedUserId] is the account the login has to end up in, for signing
  /// in again to one that lost its session. With [createAccount] the browser
  /// starts at the server's registration, which only a server whose
  /// [LoginTypes.supportsRegistration] is set has.
  Future<BrowserLoginUrl> oauthLogin(
    String serverNameOrUrl, {
    String? expectedUserId,
    bool createAccount = false,
    required BrowserLoginPage callbackPage,
  }) => _noAccount._decode('oauth_login', {
    'serverNameOrUrl': serverNameOrUrl,
    'createAccount': createAccount,
    'expectedUserId': ?expectedUserId,
    'callbackPage': callbackPage.toJson(),
  }, BrowserLoginUrl.fromJson);

  /// Like [oauthLogin], for a server with only `m.login.sso`. [idpId] is the
  /// identity provider the user chose, if the server names any.
  Future<BrowserLoginUrl> ssoLogin(
    String serverNameOrUrl, {
    String? idpId,
    String? expectedUserId,
    required BrowserLoginPage callbackPage,
  }) => _noAccount._decode('sso_login', {
    'serverNameOrUrl': serverNameOrUrl,
    'idpId': ?idpId,
    'expectedUserId': ?expectedUserId,
    'callbackPage': callbackPage.toJson(),
  }, BrowserLoginUrl.fromJson);

  /// Null when the server has no icon to give before signing in.
  Future<Uint8List?> ssoProviderIcon({
    required String homeserverUrl,
    required String mxcUri,
  }) => _noAccount._bytes('sso_provider_icon', {
    'homeserverUrl': homeserverUrl,
    'mxcUri': mxcUri,
  });

  /// Signs in with the help of a signed-in device, see [QrLoginProgress]:
  /// with the QR code of that device in [scanned], or else by showing one
  /// for it to scan. Answers the attempt `qr_login_progress` tells of; one
  /// that succeeds also ends in `login_completed`.
  Future<int> qrLoginStart({
    required String serverNameOrUrl,
    Uint8List? scanned,
  }) async {
    final result = await _noAccount._run('qr_login_start', {
      'serverNameOrUrl': serverNameOrUrl,
    }, scanned);
    return result.value as int;
  }

  /// The two digits the device that scanned shows.
  Future<void> qrLoginCheckCode(int attempt, String code) => _noAccount._call(
    'qr_login_check_code',
    {'attempt': attempt, 'code': code},
  );

  /// Whether [QrLoginProgress.verificationUri] could be put before the user.
  Future<void> qrLoginVerificationOpened(int attempt, {required bool opened}) =>
      _noAccount._call('qr_login_verification_opened', {
        'attempt': attempt,
        'opened': opened,
      });

  Future<void> qrLoginCancel(int attempt) =>
      _noAccount._call('qr_login_cancel', {'attempt': attempt});

  Future<void> oauthAbortLogin(int attempt) =>
      _noAccount._call('oauth_abort_login', {'attempt': attempt});

  Future<void> oauthRedirect(int attempt, String redirectUrl) =>
      _noAccount._call('oauth_redirect', {
        'attempt': attempt,
        'redirectUrl': redirectUrl,
      });
}

/// The entry point for the user interface, which shows one account at a time.
///
/// An instance rather than a class of static methods, so that [AccountHub]
/// shares every command with it.
// ignore: constant_identifier_names
const Hub = ForegroundHub._();

/// Rust-initiated notifications of an account, decoded into models. Names
/// match `AccountEvent` in `native/meteor-matrix/src/accounts/events.rs`.
abstract base class AccountEventStreams {
  const AccountEventStreams();

  /// Each event's model, decoded by its first subscriber and shared with the
  /// others: the room list alone has several at once, which would otherwise
  /// each decode every room again.
  static final _decodedByName = <String, Expando<Object>>{};

  bool _carries(NativeEvent event);

  Stream<T> _on<T>(String name, T Function(Object? payload) decode) =>
      _onEvent(name, (event) => decode(event.payload));

  Stream<T> _onEvent<T>(String name, T Function(NativeEvent event) decode) {
    final decoded = _decodedByName[name] ??= Expando<Object>(name);
    return MeteorNative.instance.events
        .where((event) => event.name == name && _carries(event))
        .map((event) {
          final cached = decoded[event];
          if (cached != null) {
            return cached as T;
          }
          final value = decode(event);
          if (value != null) {
            decoded[event] = value;
          }
          return value;
        });
  }

  /// Progress alone arrives at most about ten times a second per transfer.
  Stream<Transfer> get transferUpdated => _on(
    'transfer_updated',
    (payload) => Transfer.fromJson(payload as JsonMap),
  );

  Stream<String> get transferRemoved =>
      _on('transfer_removed', (payload) => payload as String);

  Stream<SyncStatus> get syncState =>
      _on('sync_state', (payload) => SyncStatus.fromJson(payload as JsonMap));

  Stream<({String roomId, SearchIndexCoverage coverage})>
  get searchIndexCoverage => _on('search_index_coverage', (payload) {
    final json = payload as JsonMap;
    return (
      roomId: json['roomId'] as String,
      coverage: SearchIndexCoverage.fromJson(json),
    );
  });

  /// Each new revision of the room list, read from its snapshot once for
  /// every listener.
  Stream<RoomListChange> get _roomListChanges => _onEvent(
    'room_list_changed',
    (event) => RoomListReader.of(event.accountId)
        .announce(wholeList: (event.payload as JsonMap).boolean('wholeList')),
  );

  /// Every room, whenever a room comes or goes, or a listener may have
  /// missed what came before; [roomSummary] tells of the other changes.
  Stream<List<RoomSummary>> get roomList => _roomListChanges
      .where((change) => change.isWholeList)
      .map((change) => change.rooms);

  /// A room that reads differently, in a list that kept its rooms.
  Stream<RoomSummary> get roomSummary => _roomListChanges
      .where((change) => !change.isWholeList)
      .expand((change) => change.changed);

  /// [roomId]'s summary each time the hub re-emits it, alone or within the
  /// whole room list.
  Stream<RoomSummary> roomUpdates(String roomId) {
    final subscriptions = <StreamSubscription<RoomSummary>>[];
    late final StreamController<RoomSummary> controller;
    controller = StreamController(
      onListen: () => subscriptions
        ..add(
          roomSummary.where((room) => room.id == roomId).listen(controller.add),
        )
        ..add(
          roomList
              .expand((rooms) => rooms.where((room) => room.id == roomId))
              .listen(controller.add),
        ),
      onCancel: () => Future.wait(
        subscriptions.map((subscription) => subscription.cancel()),
      ),
    );
    return controller.stream;
  }

  /// The id of a room whose image packs sync changed, or `null` when the
  /// packs offered in every room may have changed.
  Stream<String?> get imagePacksChanged =>
      _on('image_packs_changed', (payload) => payload as String?);

  /// The id of a room whose state sync changed, so its details may be stale.
  Stream<String> get roomDetailsChanged =>
      _on('room_details_changed', (payload) => payload as String);

  Stream<List<SpaceRoom>> get spaceList => _on(
    'space_list',
    (payload) => (payload as List<Object?>)
        .map((item) => SpaceRoom.fromJson(item as JsonMap))
        .toList(),
  );

  Stream<SpaceRoomListSnapshot> get spaceRoomList => _on(
    'space_room_list',
    (payload) => SpaceRoomListSnapshot.fromJson(payload as JsonMap),
  );

  /// Batches of presence changes; Rust coalesces bursts from one sync.
  Stream<List<UserPresence>> get presenceChanged => _on(
    'presence_changed',
    (payload) => (payload as List<Object?>)
        .map((item) => UserPresence.fromJson(item as JsonMap))
        .toList(),
  );

  Stream<List<String>> get ignoredUsers => _on(
    'ignored_users',
    (payload) => List.unmodifiable((payload as List<Object?>).cast<String>()),
  );

  /// The account's notification defaults after its push rules changed, here
  /// or on another device.
  Stream<NotificationDefaults> get notificationDefaults => _on(
    'notification_defaults',
    (payload) => NotificationDefaults.fromJson(payload as JsonMap),
  );

  Stream<List<String>> get recentEmoji => _on(
    'recent_emoji',
    (payload) => List.unmodifiable((payload as List<Object?>).cast<String>()),
  );

  Stream<MediaPreviewConfig> get mediaPreviewConfig => _on(
    'media_preview_config',
    (payload) => MediaPreviewConfig.fromJson(payload as JsonMap),
  );

  Stream<VerificationStatus> get verificationStatus => _on(
    'verification_status',
    (payload) => VerificationStatus.fromJson(payload as JsonMap),
  );

  Stream<TimelineChanged> get timelineChanged =>
      _on('timeline_changed', (payload) {
        final json = payload as JsonMap;
        return TimelineChanged(
          timelineKey: json.string('timelineKey'),
          revision: json.integer('revision'),
        );
      });

  /// In the order Rust emitted them, across their kinds.
  Stream<TimelineLifecycle> get timelineLifecycle => MeteorNative
      .instance
      .events
      .where(
        (event) =>
            _carries(event) &&
            TimelineLifecycle.eventNames.contains(event.name),
      )
      .map(
        (event) =>
            TimelineLifecycle.fromEvent(event.name, event.payload as JsonMap),
      );

  Stream<KnockRequests> get knockRequests => _on(
    'knock_requests',
    (payload) => KnockRequests.fromJson(payload as JsonMap),
  );

  /// The call of a room someone asked about through [Hub.callSession] reads
  /// differently.
  Stream<CallSession> get callSession => _on(
    'call_session',
    (payload) => CallSession.fromJson(payload as JsonMap),
  );

  /// The call log reads differently, or a call may have started or ended;
  /// carries the missed calls the user has not seen.
  Stream<int> get callLogChanged => _on(
    'call_log_changed',
    (payload) => (payload as JsonMap).integer('unseenMissed'),
  );

  /// The calls ringing for the account across its rooms, all of them, each
  /// time that changes.
  Stream<List<IncomingCall>> get incomingCalls => _on(
    'incoming_calls',
    (payload) => List.unmodifiable(
      (payload as List<Object?>).map(
        (item) => IncomingCall.fromJson(item as JsonMap),
      ),
    ),
  );

  /// A media key of a call this device is in: a participant's to decrypt
  /// with, or this device's own to encrypt with from now on.
  Stream<CallMediaKey> get callMediaKey => _on(
    'call_media_key',
    (payload) => CallMediaKey.fromJson(payload as JsonMap),
  );

  Stream<OwnMembershipChange> get ownMembershipChanged => _on(
    'own_membership_changed',
    (payload) => OwnMembershipChange.fromJson(payload as JsonMap),
  );

  Stream<PinnedMessages> get pinnedMessages => _on(
    'pinned_messages',
    (payload) => PinnedMessages.fromJson(payload as JsonMap),
  );

  /// An empty list clears the room's indicator, e.g. while sync reconnects.
  Stream<TypingUsers> get typingUsers => _on(
    'typing_users',
    (payload) => TypingUsers.fromJson(payload as JsonMap),
  );

  /// The full list for a room each time it changes; an empty list clears
  /// the warning.
  Stream<RoomIdentityWarnings> get roomIdentityWarnings => _on(
    'room_identity_warnings',
    (payload) => RoomIdentityWarnings.fromJson(payload as JsonMap),
  );

  /// Statuses shown for these users, e.g. from [Hub.userVerificationStatus]
  /// or [Hub.roomMembers], are stale.
  Stream<UserIdentitiesChanged> get userIdentitiesChanged => _on(
    'user_identities_changed',
    (payload) => UserIdentitiesChanged.fromJson(payload as JsonMap),
  );

  Stream<RoomKeyDownload> get roomKeyDownload => _on(
    'room_key_download',
    (payload) => RoomKeyDownload.fromJson(payload as JsonMap),
  );

  /// The events sync brings that are to be told of, each with all that
  /// shows of it, and what becomes of those told of before.
  Stream<NotificationNews> get notifications => _on(
    'notification',
    (payload) => NotificationNews.fromJson(payload as JsonMap),
  );
}

/// Everything one account emits, whether it is in front or not.
final class AccountEvents extends AccountEventStreams {
  const AccountEvents(this.accountId);

  final String? accountId;

  @override
  bool _carries(NativeEvent event) => event.accountId == accountId;
}

/// What the user interface shows: the events of the account in front, whose
/// streams go on with the next account after a switch, and those of the app
/// as a whole. Events of other accounts never come through here.
final class ForegroundEvents extends AccountEventStreams {
  const ForegroundEvents._();

  @override
  bool _carries(NativeEvent event) => event.isInForeground;

  Stream<bool> get sessionRestored =>
      _on('session_restored', (payload) => payload as bool);

  /// Emitted for every login attempt that reached the network, including
  /// browser logins that finish after `Hub.oauthLogin` returned the URL.
  Stream<LoginCompleted> get loginCompleted =>
      _on('login_completed', (payload) {
        final json = payload as JsonMap;
        final failure = readHubFailure(
          json.stringOrNull('errorCode'),
          json.stringOrNull('error'),
        );
        return LoginCompleted(
          attempt: json.integerOrNull('attempt'),
          success: json.boolean('success'),
          error: failure.details,
          errorCode: failure.code,
        );
      });

  /// Every step of the attempts started with `Hub.qrLoginStart` and
  /// `AccountCommands.qrLoginGrant`.
  Stream<QrLoginProgress> get qrLoginProgress => _on(
    'qr_login_progress',
    (payload) => QrLoginProgress.fromJson(payload as JsonMap),
  );

  /// The attempt of a browser login that came back and is being exchanged for
  /// a session: it can't be cancelled any more and ends with [loginCompleted].
  Stream<int> get browserLoginFinishing =>
      _on('browser_login_finishing', (payload) => payload as int);

  Stream<void> get loggedOut => _on('logged_out', (_) {});

  /// The running account's session ended and another signed-in account's
  /// starts next. Carries whether the one that ended was signed out, rather
  /// than switched away from.
  Stream<bool> get accountSwitching => _on(
    'account_switching',
    (payload) => (payload as JsonMap).boolean('signedOut'),
  );

  Stream<MediaFileProgress> get mediaFileProgress => _on(
    'media_file_progress',
    (payload) => MediaFileProgress.fromJson(payload as JsonMap),
  );

  /// How far a [ShareHub.send] has got.
  Stream<ShareProgress> get shareProgress => _on(
    'share_progress',
    (payload) => ShareProgress.fromJson(payload as JsonMap),
  );

  /// What [Hub.listAccounts] said no longer holds: an account other than the
  /// one in front started, ended or lost its session.
  Stream<void> get accountsChanged => _on('accounts_changed', (_) {});

  /// The totals of every account, unlike the other events here: the account
  /// switcher shows those that are not in front.
  Stream<AccountUnreadChange> get accountUnread => MeteorNative.instance.events
      .where((event) => event.name == 'account_unread')
      .map(
        (event) => AccountUnreadChange(
          accountId: event.accountId!,
          unread: AccountUnread.fromJson(event.payload as JsonMap),
        ),
      );
}

/// The events for the user interface, see [ForegroundEvents].
// ignore: constant_identifier_names
const HubEvents = ForegroundEvents._();

class LoginCompleted {
  /// The browser login this is the outcome of, as in
  /// [BrowserLoginUrl.attempt]; null for a password login.
  final int? attempt;
  final bool success;

  /// The raw error; show [errorCode] instead.
  final String? error;
  final HubErrorCode? errorCode;

  const LoginCompleted({
    this.attempt,
    required this.success,
    this.error,
    this.errorCode,
  });
}

class TimelineChanged {
  /// The room id for a room's main timeline, or a thread timeline key (see
  /// `NativeTimeline`).
  final String timelineKey;
  final int revision;

  const TimelineChanged({required this.timelineKey, required this.revision});
}

/// Mirrors `RoomKeyDownloadStatus` in `native/meteor-dto/src/verification.rs`.
enum RoomKeyDownloadStatus {
  complete,

  /// This device cannot access key backup until it is verified or the
  /// recovery key is entered.
  backupUnavailable,

  /// The backup lacks some keys; retrying cannot help.
  keysNotInBackup,
  failed;

  static RoomKeyDownloadStatus fromWire(String? name) =>
      enumFromJsonOrNull(values, name) ?? RoomKeyDownloadStatus.failed;
}

/// Outcome of downloading a room's missing message keys from key backup.
class RoomKeyDownload {
  final String roomId;
  final RoomKeyDownloadStatus status;

  /// Set when [status] is [RoomKeyDownloadStatus.failed] or
  /// [RoomKeyDownloadStatus.keysNotInBackup].
  final HubErrorCode? errorCode;

  /// The raw error, for "Show more error messages".
  final String? details;

  const RoomKeyDownload({
    required this.roomId,
    required this.status,
    this.errorCode,
    this.details,
  });

  factory RoomKeyDownload.fromJson(JsonMap json) {
    final failure = readHubFailure(
      json.stringOrNull('errorCode'),
      json.stringOrNull('details'),
    );
    return RoomKeyDownload(
      roomId: json.string('roomId'),
      status: RoomKeyDownloadStatus.fromWire(json.stringOrNull('status')),
      errorCode: failure.code,
      details: failure.details,
    );
  }

  bool get isComplete => status == RoomKeyDownloadStatus.complete;
}

/// Broad failure category of a [HubException], mirroring `ErrorCode` in
/// `native/hub/src/error.rs`.
enum HubErrorCode {
  network,
  timeout,
  rateLimited,
  forbidden,
  sessionEnded,
  notFound,
  tooLarge,
  storageFull,
  unsupported,
  server,
  invalid,
  incorrectPassword,
  userDeactivated,
  userLocked,
  loginCancelled,
  cancelled,
  accountExists,
  accountInUse,
  refreshTokensRequired,
  needsSignIn,
  wrongAccount,
  folderExists,
  metadataNotRemovable,
  addressInUse,
  invalidServerAddress,
  serverNotFound,
  notMatrixServer,
  insecureDiscovery,
  syncKeepsFailing,
  unknown;

  static HubErrorCode fromWire(String? name) =>
      enumFromJsonOrNull(values, name) ?? HubErrorCode.unknown;
}

/// A failure as Rust sends it, in a command's result or in an event: the name
/// of its `ErrorCode` and the raw English message. Neither is there when
/// nothing failed.
typedef HubFailure = ({HubErrorCode? code, String? details});

/// The one place that reads a failure off the wire, whatever carries it.
HubFailure readHubFailure(String? errorCode, String? details) => (
  code: errorCode == null ? null : HubErrorCode.fromWire(errorCode),
  details: details,
);

/// A failed hub command. [details] is the raw English error from Rust: never
/// show it on its own, use `describeHubError` and pass [details] as the
/// snackbar details instead.
class HubException implements Exception {
  final HubErrorCode code;
  final String details;

  const HubException(this.details, {this.code = HubErrorCode.unknown});

  /// A [failure] that came without a message says [fallback], and one that
  /// came without a code is unknown.
  factory HubException.fromWire(
    HubFailure failure, {
    required String fallback,
  }) {
    return HubException(
      failure.details ?? fallback,
      code: failure.code ?? HubErrorCode.unknown,
    );
  }

  factory HubException.fromResult(String command, NativeCommandResult result) {
    return HubException.fromWire(
      readHubFailure(result.errorCode, result.error),
      fallback: 'Command $command failed',
    );
  }

  @override
  String toString() => 'HubException(${code.name}): $details';
}
