import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/json.dart';

/// Mirrors `RoomEventKind` in `native/hub/src/dto/previews.rs`. [unknown]
/// covers kinds added on the Rust side that this build cannot word yet.
enum RoomEventKind {
  memberJoined,
  memberLeft,
  memberInvited,
  invitationAccepted,
  invitationRejected,
  invitationRevoked,
  memberKicked,
  memberBanned,
  memberUnbanned,
  memberKickedAndBanned,
  knockRequested,
  knockAccepted,
  knockRetracted,
  knockDenied,
  displayNameChanged,
  displayNameRemoved,
  avatarChanged,
  avatarRemoved,
  roomCreated,
  roomNameChanged,
  roomNameRemoved,
  topicChanged,
  topicRemoved,
  roomAvatarChanged,
  roomAvatarRemoved,
  encryptionEnabled,
  messagePinned,
  messageUnpinned,
  pinnedMessagesChanged,
  unknown,
}

/// A membership, profile or room state change, decoded from `RoomEventData`
/// and worded in the current locale by [describe].
class RoomEvent {
  final RoomEventKind kind;
  final String senderName;
  final bool senderIsMe;

  /// The member a membership change applies to.
  final String? targetName;
  final bool targetIsMe;

  /// New display name, room name or topic.
  final String? value;

  /// Previous display name.
  final String? previousValue;

  const RoomEvent({
    required this.kind,
    required this.senderName,
    this.senderIsMe = false,
    this.targetName,
    this.targetIsMe = false,
    this.value,
    this.previousValue,
  });

  factory RoomEvent.fromJson(JsonMap json) {
    final kind = json.string('kind');
    return RoomEvent(
      kind: RoomEventKind.values.firstWhere(
        (value) => value.name == kind,
        orElse: () => RoomEventKind.unknown,
      ),
      senderName: json.string('senderName'),
      senderIsMe: json.boolean('senderIsMe'),
      targetName: json.stringOrNull('targetName'),
      targetIsMe: json.boolean('targetIsMe'),
      value: json.stringOrNull('value'),
      previousValue: json.stringOrNull('previousValue'),
    );
  }

  String describe(AppLocalizations l10n) {
    final senderPerspective = senderIsMe ? 'you' : 'other';
    final sender = senderName;
    final target = targetName ?? senderName;
    // Self-directed membership changes (joining, leaving, ...) are worded
    // after the member, which is the sender for all but forged events.
    final memberPerspective = targetIsMe ? 'you' : 'other';
    final twoPartyPerspective = senderIsMe
        ? 'sender'
        : targetIsMe
        ? 'target'
        : 'other';
    final newValue = value ?? '';
    return switch (kind) {
      RoomEventKind.memberJoined => l10n.roomEventMemberJoined(
        memberPerspective,
        target,
      ),
      RoomEventKind.memberLeft => l10n.roomEventMemberLeft(
        memberPerspective,
        target,
      ),
      RoomEventKind.invitationAccepted => l10n.roomEventInvitationAccepted(
        memberPerspective,
        target,
      ),
      RoomEventKind.invitationRejected => l10n.roomEventInvitationRejected(
        memberPerspective,
        target,
      ),
      RoomEventKind.knockRequested => l10n.roomEventKnockRequested(
        memberPerspective,
        target,
      ),
      RoomEventKind.knockRetracted => l10n.roomEventKnockRetracted(
        memberPerspective,
        target,
      ),
      RoomEventKind.memberInvited => l10n.roomEventMemberInvited(
        twoPartyPerspective,
        sender,
        target,
      ),
      RoomEventKind.invitationRevoked => l10n.roomEventInvitationRevoked(
        twoPartyPerspective,
        sender,
        target,
      ),
      RoomEventKind.memberKicked => l10n.roomEventMemberKicked(
        twoPartyPerspective,
        sender,
        target,
      ),
      RoomEventKind.memberBanned => l10n.roomEventMemberBanned(
        twoPartyPerspective,
        sender,
        target,
      ),
      RoomEventKind.memberUnbanned => l10n.roomEventMemberUnbanned(
        twoPartyPerspective,
        sender,
        target,
      ),
      RoomEventKind.memberKickedAndBanned =>
        l10n.roomEventMemberKickedAndBanned(
          twoPartyPerspective,
          sender,
          target,
        ),
      RoomEventKind.knockAccepted => l10n.roomEventKnockAccepted(
        twoPartyPerspective,
        sender,
        target,
      ),
      RoomEventKind.knockDenied => l10n.roomEventKnockDenied(
        twoPartyPerspective,
        sender,
        target,
      ),
      RoomEventKind.displayNameChanged => l10n.roomEventDisplayNameChanged(
        senderPerspective,
        previousValue ?? sender,
        newValue,
      ),
      RoomEventKind.displayNameRemoved => l10n.roomEventDisplayNameRemoved(
        senderPerspective,
        previousValue ?? sender,
      ),
      RoomEventKind.avatarChanged => l10n.roomEventAvatarChanged(
        senderPerspective,
        sender,
      ),
      RoomEventKind.avatarRemoved => l10n.roomEventAvatarRemoved(
        senderPerspective,
        sender,
      ),
      RoomEventKind.roomCreated => l10n.roomEventRoomCreated(
        senderPerspective,
        sender,
      ),
      RoomEventKind.roomNameChanged => l10n.roomEventRoomNameChanged(
        senderPerspective,
        sender,
        newValue,
      ),
      RoomEventKind.roomNameRemoved => l10n.roomEventRoomNameRemoved(
        senderPerspective,
        sender,
      ),
      RoomEventKind.topicChanged => l10n.roomEventTopicChanged(
        senderPerspective,
        sender,
        newValue,
      ),
      RoomEventKind.topicRemoved => l10n.roomEventTopicRemoved(
        senderPerspective,
        sender,
      ),
      RoomEventKind.roomAvatarChanged => l10n.roomEventRoomAvatarChanged(
        senderPerspective,
        sender,
      ),
      RoomEventKind.roomAvatarRemoved => l10n.roomEventRoomAvatarRemoved(
        senderPerspective,
        sender,
      ),
      RoomEventKind.encryptionEnabled => l10n.roomEventEncryptionEnabled(
        senderPerspective,
        sender,
      ),
      RoomEventKind.messagePinned => l10n.roomEventMessagePinned(
        senderPerspective,
        sender,
      ),
      RoomEventKind.messageUnpinned => l10n.roomEventMessageUnpinned(
        senderPerspective,
        sender,
      ),
      RoomEventKind.pinnedMessagesChanged =>
        l10n.roomEventPinnedMessagesChanged(senderPerspective, sender),
      RoomEventKind.unknown => l10n.roomEventGeneric(senderPerspective, sender),
    };
  }
}

/// Mirrors the `type` tag of `MessagePreviewData` in
/// `native/hub/src/dto/previews.rs`. [unknown] covers types added on the Rust
/// side that this build cannot word yet.
enum MessagePreviewType {
  text,
  image,
  audio,
  voiceMessage,
  file,
  sticker,
  poll,
  unableToDecrypt,
  encrypted,
  deleted,
  incomingCall,
  sending,
  invitation,
  message,
  roomEvent,
  unknown,
}

/// Single-line summary of an event for the room list, thread previews and
/// notifications. Rust only describes the event; [describe] words it.
class MessagePreview {
  final MessagePreviewType type;

  /// Text of a [MessagePreviewType.text] preview.
  final String? body;

  /// File name of a [MessagePreviewType.file] preview.
  final String? fileName;

  /// Question of a [MessagePreviewType.poll] preview.
  final String? question;

  /// Set for [MessagePreviewType.roomEvent].
  final RoomEvent? event;

  const MessagePreview({
    required this.type,
    this.body,
    this.fileName,
    this.question,
    this.event,
  });

  const MessagePreview.text(String this.body)
    : type = MessagePreviewType.text,
      fileName = null,
      question = null,
      event = null;

  const MessagePreview.roomEvent(RoomEvent this.event)
    : type = MessagePreviewType.roomEvent,
      body = null,
      fileName = null,
      question = null;

  factory MessagePreview.fromJson(JsonMap json) {
    final type = json.string('type');
    final event = json.mapOrNull('event');
    return MessagePreview(
      type: MessagePreviewType.values.firstWhere(
        (value) => value.name == type,
        orElse: () => MessagePreviewType.unknown,
      ),
      body: json.stringOrNull('body'),
      fileName: json.stringOrNull('name'),
      question: json.stringOrNull('question'),
      event: event == null ? null : RoomEvent.fromJson(event),
    );
  }

  bool get isRoomEvent => event != null;

  String describe(AppLocalizations l10n) {
    return switch (type) {
      MessagePreviewType.text => body ?? '',
      MessagePreviewType.image => l10n.messagePreviewImage,
      MessagePreviewType.audio => l10n.messagePreviewAudio,
      MessagePreviewType.voiceMessage => l10n.messagePreviewVoiceMessage,
      MessagePreviewType.file => l10n.messagePreviewFile(
        fileName ?? l10n.messagePreviewAttachment,
      ),
      MessagePreviewType.sticker => l10n.messagePreviewSticker,
      MessagePreviewType.poll => l10n.messagePreviewPoll(question ?? ''),
      MessagePreviewType.unableToDecrypt => l10n.messagePreviewUnableToDecrypt,
      MessagePreviewType.encrypted => l10n.messagePreviewEncrypted,
      MessagePreviewType.deleted => l10n.messagePreviewDeleted,
      MessagePreviewType.incomingCall => l10n.messagePreviewIncomingCall,
      MessagePreviewType.sending => l10n.messagePreviewSending,
      MessagePreviewType.invitation => l10n.roomTileInvitedYou,
      MessagePreviewType.roomEvent =>
        event?.describe(l10n) ?? l10n.messagePreviewGeneric,
      MessagePreviewType.message ||
      MessagePreviewType.unknown => l10n.messagePreviewGeneric,
    };
  }
}
