import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/json.dart';

/// Mirrors `RoomEventKind` in `native/meteor-dto/src/previews.rs`. [unknown]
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
    return RoomEvent(
      kind:
          enumFromJsonOrNull(RoomEventKind.values, json.string('kind')) ??
          RoomEventKind.unknown,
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
/// `native/meteor-dto/src/previews.rs`. [unknown] covers types added on the Rust
/// side that this build cannot word yet.
enum MessagePreviewType {
  text,
  image,
  video,
  audio,
  voiceMessage,
  file,
  sticker,
  poll,
  unableToDecrypt,
  encrypted,
  deleted,
  incomingCall,
  call,
  sending,
  invitation,
  message,
  roomEvent,
  reaction,
  unknown,
}

/// Media drawn as a small thumbnail in front of a preview, decoded from
/// `PreviewThumbnailData`.
class PreviewThumbnail {
  /// `MediaSource` JSON, loaded like `ChatMessage.imageSource`.
  final String source;
  final String? thumbnailSource;
  final String? blurhash;

  /// The media is behind a spoiler and must not be shown in the clear.
  final bool isSpoiler;

  const PreviewThumbnail({
    required this.source,
    this.thumbnailSource,
    this.blurhash,
    this.isSpoiler = false,
  });

  factory PreviewThumbnail.fromJson(JsonMap json) => PreviewThumbnail(
    source: json.string('source'),
    thumbnailSource: json.stringOrNull('thumbnailSource'),
    blurhash: json.stringOrNull('blurhash'),
    isSpoiler: json.boolean('isSpoiler'),
  );
}

/// A run of a text preview, decoded from `PreviewTextSpanData`: plain text
/// when [emoticonUrl] is null, otherwise a custom emoticon whose [text] is
/// its shortcode.
class PreviewTextSpan {
  final String text;
  final String? emoticonUrl;

  const PreviewTextSpan.text(this.text) : emoticonUrl = null;

  const PreviewTextSpan.emoticon({
    required String url,
    required String shortcode,
  }) : text = shortcode,
       emoticonUrl = url;

  factory PreviewTextSpan.fromJson(JsonMap json) {
    if (json.string('type') == 'emoticon') {
      return PreviewTextSpan.emoticon(
        url: json.string('url'),
        shortcode: json.string('shortcode'),
      );
    }
    return PreviewTextSpan.text(json.stringOrNull('text') ?? '');
  }
}

/// Single-line summary of an event for the room list, thread previews and
/// notifications. Rust only describes the event; [describe] words it.
class MessagePreview {
  final MessagePreviewType type;

  /// Text of a [MessagePreviewType.text] preview, or the description of a
  /// [MessagePreviewType.sticker].
  final String? body;

  /// Runs of a [MessagePreviewType.text] preview with custom emoticons;
  /// empty for plain text.
  final List<PreviewTextSpan> spans;

  /// Caption of a [MessagePreviewType.image] or [MessagePreviewType.video].
  final String? caption;

  /// Picture of an image, video or sticker preview.
  final PreviewThumbnail? thumbnail;

  /// File name of a [MessagePreviewType.file] preview.
  final String? fileName;

  /// Question of a [MessagePreviewType.poll] preview.
  final String? question;

  /// Set for [MessagePreviewType.roomEvent].
  final RoomEvent? event;

  /// A [MessagePreviewType.text] preview of an `m.emote`, which reads as an
  /// action of its sender; see [describeBy].
  final bool isEmote;

  /// A [MessagePreviewType.call] of a video call.
  final bool isVideo;

  /// What a [MessagePreviewType.reaction] reacted with: an emoji or other
  /// text, or the `mxc://` URL of a custom image.
  final String? reactionKey;

  /// The `:name:` of a custom image [reactionKey], when its sender gave one.
  final String? reactionShortcode;

  /// The user's message a [MessagePreviewType.reaction] is to.
  final MessagePreview? reactedMessage;

  const MessagePreview({
    required this.type,
    this.body,
    this.spans = const [],
    this.caption,
    this.thumbnail,
    this.fileName,
    this.question,
    this.event,
    this.isEmote = false,
    this.isVideo = false,
    this.reactionKey,
    this.reactionShortcode,
    this.reactedMessage,
  });

  const MessagePreview.text(
    String this.body, {
    this.spans = const [],
    this.isEmote = false,
  }) : type = MessagePreviewType.text,
       caption = null,
       thumbnail = null,
       fileName = null,
       question = null,
       event = null,
       isVideo = false,
       reactionKey = null,
       reactionShortcode = null,
       reactedMessage = null;

  const MessagePreview.roomEvent(RoomEvent this.event)
    : type = MessagePreviewType.roomEvent,
      body = null,
      spans = const [],
      caption = null,
      thumbnail = null,
      fileName = null,
      question = null,
      isEmote = false,
      isVideo = false,
      reactionKey = null,
      reactionShortcode = null,
      reactedMessage = null;

  factory MessagePreview.fromJson(JsonMap json) {
    final event = json.mapOrNull('event');
    final thumbnail = json.mapOrNull('thumbnail');
    final reactedMessage = json.mapOrNull('message');
    return MessagePreview(
      type:
          enumFromJsonOrNull(MessagePreviewType.values, json.string('type')) ??
          MessagePreviewType.unknown,
      body: json.stringOrNull('body'),
      spans: json['spans'] == null
          ? const []
          : json.list('spans', PreviewTextSpan.fromJson),
      caption: json.stringOrNull('caption'),
      thumbnail: thumbnail == null
          ? null
          : PreviewThumbnail.fromJson(thumbnail),
      fileName: json.stringOrNull('name'),
      question: json.stringOrNull('question'),
      event: event == null ? null : RoomEvent.fromJson(event),
      isEmote: json['isEmote'] as bool? ?? false,
      isVideo: json['isVideo'] as bool? ?? false,
      reactionKey: json.stringOrNull('key'),
      reactionShortcode: json.stringOrNull('shortcode'),
      reactedMessage: reactedMessage == null
          ? null
          : MessagePreview.fromJson(reactedMessage),
    );
  }

  bool get isRoomEvent => event != null;

  /// Text that follows a shown [thumbnail]: only the caption, or a sticker's
  /// description, since the picture already says what kind of media it is.
  String? get captionBesideThumbnail => switch (type) {
    MessagePreviewType.image || MessagePreviewType.video => caption,
    MessagePreviewType.sticker => body,
    _ => null,
  };

  /// Names the kind of media a [thumbnail] shows, for screen readers.
  String? mediaLabel(AppLocalizations l10n) => switch (type) {
    MessagePreviewType.image => l10n.messagePreviewImage,
    MessagePreviewType.video => l10n.messagePreviewVideo,
    MessagePreviewType.sticker => l10n.messagePreviewSticker,
    _ => null,
  };

  /// The custom image of a reaction, drawn in place of [reactionLabel] where
  /// pictures can be.
  String? get reactionImageUrl => switch (reactionKey) {
    final key? when key.startsWith('mxc://') => key,
    _ => null,
  };

  /// What a reaction reacted with, in text.
  String reactionLabel(AppLocalizations l10n) => reactionImageUrl == null
      ? reactionKey ?? ''
      : reactionShortcode ?? l10n.messageCustomEmoji;

  /// A reaction worded around [reaction]. A one-to-one chat already tells who
  /// reacted, so it passes no [sender].
  String describeReaction(
    AppLocalizations l10n, {
    required String reaction,
    String? sender,
  }) {
    final message = reactedMessage?.describe(l10n) ?? '';
    return sender == null || sender.isEmpty
        ? l10n.messagePreviewReaction(reaction, message)
        : l10n.messagePreviewReactionBy(sender, reaction, message);
  }

  /// [describe] with an emote's or a reaction's [sender] in front, where the
  /// preview names no sender otherwise.
  String describeBy(AppLocalizations l10n, String sender) {
    if (type == MessagePreviewType.reaction) {
      return describeReaction(
        l10n,
        reaction: reactionLabel(l10n),
        sender: sender,
      );
    }
    final text = describe(l10n);
    return isEmote && sender.isNotEmpty
        ? l10n.messageEmote(sender, text)
        : text;
  }

  String describe(AppLocalizations l10n) {
    return switch (type) {
      MessagePreviewType.text => body ?? '',
      MessagePreviewType.image => caption ?? l10n.messagePreviewImage,
      MessagePreviewType.video => caption ?? l10n.messagePreviewVideo,
      MessagePreviewType.audio => l10n.messagePreviewAudio,
      MessagePreviewType.voiceMessage => l10n.messagePreviewVoiceMessage,
      MessagePreviewType.file => l10n.messagePreviewFile(
        fileName ?? l10n.messagePreviewAttachment,
      ),
      MessagePreviewType.sticker => switch (body) {
        final description? => l10n.messagePreviewStickerWithDescription(
          description,
        ),
        null => l10n.messagePreviewSticker,
      },
      MessagePreviewType.poll => l10n.messagePreviewPoll(question ?? ''),
      MessagePreviewType.unableToDecrypt => l10n.messagePreviewUnableToDecrypt,
      MessagePreviewType.encrypted => l10n.messagePreviewEncrypted,
      MessagePreviewType.deleted => l10n.messagePreviewDeleted,
      MessagePreviewType.incomingCall => l10n.messagePreviewIncomingCall,
      MessagePreviewType.call => l10n.messagePreviewCall(
        isVideo ? 'video' : 'voice',
      ),
      MessagePreviewType.sending => l10n.messagePreviewSending,
      MessagePreviewType.invitation => l10n.roomTileInvitedYou,
      MessagePreviewType.roomEvent =>
        event?.describe(l10n) ?? l10n.messagePreviewGeneric,
      MessagePreviewType.reaction => describeReaction(
        l10n,
        reaction: reactionLabel(l10n),
      ),
      MessagePreviewType.message ||
      MessagePreviewType.unknown => l10n.messagePreviewGeneric,
    };
  }
}
