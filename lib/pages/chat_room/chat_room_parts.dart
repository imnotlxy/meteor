import 'package:flutter/foundation.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/chat_room/chat_room_effects.dart';
import 'package:meteor/pages/chat_room/composer/chat_composer.dart';
import 'package:meteor/pages/chat_room/composer/composer_attachments.dart';
import 'package:meteor/pages/chat_room/composer/voice_recorder.dart';
import 'package:meteor/pages/chat_room/message_actions/chat_message_actions.dart';
import 'package:meteor/pages/chat_room/message_keys.dart';
import 'package:meteor/pages/chat_room/room_members.dart';
import 'package:meteor/pages/chat_room/room_status.dart';
import 'package:meteor/pages/chat_room/timeline/chat_timeline.dart';
import 'package:meteor/services/account_scope.dart';
import 'package:meteor/services/attachments/media_picker.dart';
import 'package:meteor/services/incoming_shares.dart';
import 'package:meteor/services/native/hub.dart';

/// The parts of an open chat room or thread, made and disposed together.
///
/// They read and change each other in circles: the composer sends what the
/// recorder holds, and the recorder ends the composer's reply. So each part
/// takes this and reaches the others through it, and what happens on screen
/// through [effects].
class ChatRoomParts {
  ChatRoomParts({
    required this.account,
    required this.effects,
    required this.roomId,
    required this.threadRootEventId,
    required OpenedRoom opened,
    required this.directUserId,
    required this.directPartner,
    required ChatTimelineFactory timelineFactory,
    required MediaPicker mediaPicker,
    required IncomingShares shares,
    required this._onMessagesApplied,
  }) {
    voiceRecorder = VoiceRecorder(this);
    attachments = ComposerAttachments(
      this,
      mediaPicker: mediaPicker,
      shares: shares,
    );
    composer = ChatComposer(this);
    timeline = ChatTimeline(this, timelineFactory: timelineFactory);
    messageKeys = MessageKeys(this);
    messageActions = ChatMessageActions(this);
    status = ChatRoomStatus(
      account: account,
      roomId: roomId,
      isThread: isThread,
      opened: opened,
      onUnreadMentionsCount: timeline.onSyncedUnreadMentionCount,
    );
    members = ChatRoomMembers(
      account: account,
      roomId: roomId,
      isMentionListOpen: () => composer.mentions.query != null,
      onLoaded: composer.refreshMentionSuggestions,
    );
  }

  /// The account the room is of, with its stores and caches.
  final AccountScope account;

  /// The commands and events of [account].
  AccountHub get hub => account.hub;
  AccountEvents get events => account.events;

  final ChatRoomEffects effects;
  final String roomId;
  final String? threadRootEventId;
  final VoidCallback _onMessagesApplied;

  /// The other member of a direct chat.
  String? directUserId;

  /// The other member while the chat is with them alone.
  DirectPartner? directPartner;

  late final VoiceRecorder voiceRecorder;
  late final ComposerAttachments attachments;
  late final ChatComposer composer;
  late final ChatTimeline timeline;
  late final MessageKeys messageKeys;
  late final ChatMessageActions messageActions;
  late final ChatRoomStatus status;
  late final ChatRoomMembers members;

  /// Bumped after every snapshot that changed the messages, for what follows
  /// one message outside the list, like the open list of who reacted.
  final ValueNotifier<int> timelineChanges = ValueNotifier(0);

  bool get isThread => threadRootEventId != null;

  /// Every part. A region of the page looks at what it shows whenever one
  /// of them changed, as they change each other.
  late final Listenable all = Listenable.merge([
    voiceRecorder,
    attachments,
    composer,
    timeline,
    messageActions,
    status,
    members,
  ]);

  /// What the messages are built from besides the room's status.
  late final Listenable messageParts = Listenable.merge([
    timeline,
    members,
    messageActions,
  ]);

  /// What the compose bar is built from.
  late final Listenable composeParts = Listenable.merge([
    composer,
    attachments,
    voiceRecorder,
  ]);

  bool get isSelecting => messageActions.selection.isActive;

  bool get canFocusComposer =>
      !isSelecting &&
      !status.isClosedToSending &&
      composer.inputFocusNode.context != null;

  void focusComposer() {
    if (canFocusComposer) {
      composer.inputFocusNode.requestFocus();
    }
  }

  /// After a timeline snapshot changed the shown messages.
  void noteMessagesApplied() {
    members.requestForReadReceipts(timeline.messages);
    timelineChanges.value++;
    _onMessagesApplied();
  }

  /// With [keepTimelineOpen], something else took over the timeline shown
  /// and disposes it.
  void dispose({required bool keepTimelineOpen}) {
    messageKeys.dispose();
    members.dispose();
    timelineChanges.dispose();
    composer.dispose();
    timeline.dispose(keepShownOpen: keepTimelineOpen);
    messageActions.dispose();
    status.dispose();
    voiceRecorder.dispose();
    attachments.dispose();
  }
}
