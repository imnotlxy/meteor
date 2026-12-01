import 'dart:convert';

import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/chat_call.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/link_preview.dart';
import 'package:meteor/models/message_document.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/models/room_thread.dart';

/// Someone who reacted to a message with a given key.
class ChatMessageReactionSender {
  final String userId;

  /// When the reaction was sent; local time for a local echo.
  final DateTime timestamp;
  final bool isMe;

  const ChatMessageReactionSender({
    required this.userId,
    required this.timestamp,
    this.isMe = false,
  });

  factory ChatMessageReactionSender.fromJson(JsonMap json) {
    return ChatMessageReactionSender(
      userId: json.string('userId'),
      timestamp: DateTime.fromMillisecondsSinceEpoch(json.integer('timestamp')),
      isMe: json.boolean('isMe'),
    );
  }
}

/// Another user's public read receipt on a message.
class ChatReadReceipt {
  final String userId;

  /// When they read it; null when the receipt carries no time, which the
  /// spec allows.
  final DateTime? timestamp;

  const ChatReadReceipt({required this.userId, this.timestamp});

  factory ChatReadReceipt.fromJson(JsonMap json) {
    final timestamp = json.integerOrNull('timestamp');
    return ChatReadReceipt(
      userId: json.string('userId'),
      timestamp: timestamp == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(timestamp),
    );
  }
}

/// A grouped emoji reaction attached to a chat message.
class ChatMessageReaction {
  final String key;

  /// MSC4027 shortcode sent with a custom image reaction, e.g. `:party:`.
  final String? shortcode;
  final int count;
  final bool isMe;

  /// The current user first, then the others earliest first, as Rust
  /// orders them, so the first few names need no pass over everyone.
  final List<ChatMessageReactionSender> senders;

  const ChatMessageReaction({
    required this.key,
    this.shortcode,
    required this.count,
    this.isMe = false,
    this.senders = const [],
  });

  /// Whether [key] is an mxc URI of a custom image rather than an emoji.
  bool get isImage => key.startsWith('mxc://');

  /// How the reaction is named in text: the emoji itself, or the shortcode of
  /// a custom image.
  String label(AppLocalizations l10n) {
    if (!isImage) {
      return key;
    }
    final name = shortcode?.trim().replaceAll(RegExp(r'^:+|:+$'), '');
    return name == null || name.isEmpty ? l10n.messageCustomEmoji : ':$name:';
  }

  factory ChatMessageReaction.fromJson(JsonMap json) {
    return ChatMessageReaction(
      key: json.string('key'),
      shortcode: json.stringOrNull('shortcode'),
      count: json.integer('count'),
      isMe: json.boolean('isMe'),
      senders: json.list('senders', ChatMessageReactionSender.fromJson),
    );
  }
}

/// Someone who chose a poll answer. Mirrors `ChatPollVoterData`.
class ChatPollVoter {
  final String userId;
  final bool isMe;

  const ChatPollVoter({required this.userId, this.isMe = false});

  factory ChatPollVoter.fromJson(JsonMap json) {
    return ChatPollVoter(
      userId: json.string('userId'),
      isMe: json.boolean('isMe'),
    );
  }
}

/// A single answer option in a poll message.
class ChatPollAnswer {
  final String id;
  final String text;

  /// Null while the results are hidden.
  final int? voteCount;
  final bool isSelected;

  /// The user first; empty while the results are hidden.
  final List<ChatPollVoter> voters;

  const ChatPollAnswer({
    required this.id,
    required this.text,
    this.voteCount,
    this.isSelected = false,
    this.voters = const [],
  });

  factory ChatPollAnswer.fromJson(JsonMap json) {
    return ChatPollAnswer(
      id: json.string('id'),
      text: json.string('text'),
      voteCount: json.integerOrNull('voteCount'),
      isSelected: json.boolean('isSelected'),
      voters: json.list('voters', ChatPollVoter.fromJson),
    );
  }
}

/// Represents a Matrix poll embedded in a chat message.
class ChatPoll {
  final String question;
  final List<ChatPollAnswer> answers;

  /// Null while the results are hidden.
  final int? totalVotes;

  /// Whether anyone voted, even while the results are hidden.
  final bool hasVotes;
  final int maxSelections;

  /// Not MSC3381 `disclosed`: results stay hidden until the poll ends.
  final bool hideResultsUntilClosed;
  final bool resultsVisible;
  final bool isClosed;

  const ChatPoll({
    required this.question,
    required this.answers,
    this.totalVotes,
    this.hasVotes = false,
    this.maxSelections = 1,
    this.hideResultsUntilClosed = false,
    this.resultsVisible = true,
    this.isClosed = false,
  });

  factory ChatPoll.fromJson(JsonMap json) {
    return ChatPoll(
      question: json.string('question'),
      answers: json.list('answers', ChatPollAnswer.fromJson),
      totalVotes: json.integerOrNull('totalVotes'),
      hasVotes: json.boolean('hasVotes'),
      maxSelections: json.integer('maxSelections'),
      hideResultsUntilClosed: json.boolean('hideResultsUntilClosed'),
      resultsVisible: json.boolean('resultsVisible'),
      isClosed: json.boolean('isClosed'),
    );
  }

  bool get isMultipleChoice => maxSelections > 1;

  /// Whether choosing [answerId] would choose more than [maxSelections].
  /// A single choice poll takes the tapped answer instead, and a multiple
  /// choice one can always take an answer back.
  bool isAtLimitFor(String answerId) {
    if (!isMultipleChoice) {
      return false;
    }
    final selected = answers.where((answer) => answer.isSelected);
    return selected.length >= maxSelections &&
        !selected.any((answer) => answer.id == answerId);
  }
}

/// What became of an edit of a poll. Mirrors `PollEditOutcome`.
enum PollEditOutcome {
  sent,

  /// Someone voted meanwhile, so the poll can no longer be edited.
  hasVotes,
  ended,
}

/// What a video message shows before it is downloaded. Mirrors
/// `ChatVideoData` in `native/meteor-dto/src/messages.rs`.
class ChatMessageVideo {
  /// The video's own still frame, the only picture a video can have.
  final String? thumbnailSource;
  final String? blurhash;
  final Duration? duration;

  /// Lets the timeline size the video's place before its frame loads.
  final int? width;
  final int? height;

  /// Marked by the sender as a GIF-like clip meant to loop silently, as
  /// bridges mark the videos they convert from GIFs.
  final bool loops;

  const ChatMessageVideo({
    this.thumbnailSource,
    this.blurhash,
    this.duration,
    this.width,
    this.height,
    this.loops = false,
  });

  /// Width over height, when the sender gave both.
  double? get aspectRatio {
    final width = this.width;
    final height = this.height;
    if (width == null || height == null || width <= 0 || height <= 0) {
      return null;
    }
    return width / height;
  }

  factory ChatMessageVideo.fromJson(JsonMap json) {
    final durationMillis = json.integerOrNull('durationMillis');
    return ChatMessageVideo(
      thumbnailSource: json.stringOrNull('thumbnailSource'),
      blurhash: json.stringOrNull('blurhash'),
      duration: durationMillis == null
          ? null
          : Duration(milliseconds: durationMillis),
      width: json.integerOrNull('width'),
      height: json.integerOrNull('height'),
      loops: json.boolean('loops'),
    );
  }
}

/// An image or a sticker. Mirrors `ChatImageData` in
/// `native/meteor-dto/src/messages.rs`.
class ChatImage {
  /// `MediaSource` JSON, which the media commands take back.
  final String source;
  final String? thumbnailSource;
  final String? blurhash;
  final int? width;
  final int? height;

  /// What saving the image names the file; null for stickers.
  final String? fileName;
  final String? mimeType;
  final int? size;

  /// MSC4230: whether the sender says the image is animated; null when it
  /// did not say, which leaves it to [mimeType].
  final bool? isAnimated;

  const ChatImage({
    required this.source,
    this.thumbnailSource,
    this.blurhash,
    this.width,
    this.height,
    this.fileName,
    this.mimeType,
    this.size,
    this.isAnimated,
  });

  /// The mxc URI of an unencrypted image, which other events can reuse.
  String? get plainUrl {
    try {
      final decoded = jsonDecode(source);
      final url = decoded is Map ? decoded['url'] : null;
      return url is String && url.startsWith('mxc://') ? url : null;
    } on FormatException {
      return null;
    }
  }

  factory ChatImage.fromJson(JsonMap json) {
    return ChatImage(
      source: json.string('source'),
      thumbnailSource: json.stringOrNull('thumbnailSource'),
      blurhash: json.stringOrNull('blurhash'),
      width: json.integerOrNull('width'),
      height: json.integerOrNull('height'),
      fileName: json.stringOrNull('fileName'),
      mimeType: json.stringOrNull('mimeType'),
      size: json.integerOrNull('size'),
      isAnimated: json.booleanOrNull('isAnimated'),
    );
  }
}

/// MSC4193: the media is blurred until the user reveals it.
class ChatSpoiler {
  final String? reason;

  const ChatSpoiler({this.reason});

  static ChatSpoiler? fromJsonOrNull(JsonMap? json) =>
      json == null ? null : ChatSpoiler(reason: json.stringOrNull('reason'));
}

/// A file to download, or the file of a video. Mirrors `ChatFileData`.
class ChatMediaFile {
  final String source;
  final String name;
  final String? mimeType;
  final int? size;

  const ChatMediaFile({
    required this.source,
    required this.name,
    this.mimeType,
    this.size,
  });

  factory ChatMediaFile.fromJson(JsonMap json) {
    return ChatMediaFile(
      source: json.string('source'),
      name: json.string('name'),
      mimeType: json.stringOrNull('mimeType'),
      size: json.integerOrNull('size'),
    );
  }
}

/// Mirrors `ChatAudioData`.
class ChatAudio {
  final String source;
  final String? mimeType;
  final Duration? duration;
  final int? size;

  /// What saving the audio names the file.
  final String fileName;
  final List<int> waveform;

  const ChatAudio({
    required this.source,
    this.mimeType,
    this.duration,
    this.size,
    required this.fileName,
    this.waveform = const [],
  });

  factory ChatAudio.fromJson(JsonMap json) {
    final durationMillis = json.integerOrNull('durationMillis');
    return ChatAudio(
      source: json.string('source'),
      mimeType: json.stringOrNull('mimeType'),
      duration: durationMillis == null
          ? null
          : Duration(milliseconds: durationMillis),
      size: json.integerOrNull('size'),
      fileName: json.string('fileName'),
      waveform: json.intList('waveform'),
    );
  }
}

/// What kind of message it is, with what only that kind carries. Mirrors
/// `MessageContent` in `native/meteor-dto/src/messages.rs`.
sealed class MessageContent {
  const MessageContent();

  factory MessageContent.fromJson(JsonMap json) {
    return switch (json.string('kind')) {
      'notice' => TextContent.notice,
      'emote' => TextContent.emote,
      'image' => ImageContent(
        ChatImage.fromJson(json.mapOrNull('image')!),
        spoiler: ChatSpoiler.fromJsonOrNull(json.mapOrNull('spoiler')),
      ),
      'sticker' => StickerContent(ChatImage.fromJson(json.mapOrNull('image')!)),
      'video' => VideoContent(
        ChatMediaFile.fromJson(json.mapOrNull('file')!),
        ChatMessageVideo.fromJson(json.mapOrNull('video')!),
        spoiler: ChatSpoiler.fromJsonOrNull(json.mapOrNull('spoiler')),
      ),
      'audio' => AudioContent(ChatAudio.fromJson(json.mapOrNull('audio')!)),
      'voice' => AudioContent(
        ChatAudio.fromJson(json.mapOrNull('audio')!),
        isVoiceMessage: true,
      ),
      'file' => FileContent(ChatMediaFile.fromJson(json.mapOrNull('file')!)),
      'poll' => PollContent(ChatPoll.fromJson(json.mapOrNull('poll')!)),
      'call' => CallContent(ChatCall.fromJson(json.mapOrNull('call')!)),
      'roomEvent' => RoomEventContent(
        RoomEvent.fromJson(json.mapOrNull('event')!),
      ),
      'redacted' => RedactedContent(
        ChatRedaction.fromJson(json.mapOrNull('redaction')!),
      ),
      'unableToDecrypt' => const UndecryptableContent(),
      // The spec has messages of unknown types shown as their body.
      _ => TextContent.text,
    };
  }
}

/// Text, a notice or an emote; also media whose source could not be read
/// and message types this client does not know, shown as their body.
final class TextContent extends MessageContent {
  final ChatTextKind kind;

  const TextContent(this.kind);

  static const text = TextContent(ChatTextKind.text);
  static const notice = TextContent(ChatTextKind.notice);
  static const emote = TextContent(ChatTextKind.emote);
}

final class ImageContent extends MessageContent {
  final ChatImage image;
  final ChatSpoiler? spoiler;

  const ImageContent(this.image, {this.spoiler});
}

/// An `m.sticker` event: the message body is its alt text, not a caption,
/// and it renders without a bubble.
final class StickerContent extends MessageContent {
  final ChatImage image;

  const StickerContent(this.image);
}

final class VideoContent extends MessageContent {
  final ChatMediaFile file;
  final ChatMessageVideo video;
  final ChatSpoiler? spoiler;

  const VideoContent(this.file, this.video, {this.spoiler});
}

final class AudioContent extends MessageContent {
  final ChatAudio audio;

  /// MSC3245: recorded as a voice message rather than sent as a file.
  final bool isVoiceMessage;

  const AudioContent(this.audio, {this.isVoiceMessage = false});
}

final class FileContent extends MessageContent {
  final ChatMediaFile file;

  const FileContent(this.file);
}

final class PollContent extends MessageContent {
  final ChatPoll poll;

  const PollContent(this.poll);
}

/// The item of a call, which stands for all the events of it.
final class CallContent extends MessageContent {
  final ChatCall call;

  const CallContent(this.call);
}

/// A state event shown as a system line.
final class RoomEventContent extends MessageContent {
  final RoomEvent event;

  const RoomEventContent(this.event);
}

/// A deleted message, which the timeline shows only when the user asked to
/// see them.
final class RedactedContent extends MessageContent {
  final ChatRedaction redaction;

  const RedactedContent(this.redaction);
}

final class UndecryptableContent extends MessageContent {
  const UndecryptableContent();
}

/// Who deleted a message, and why. Mirrors `ChatRedactionData` in
/// `native/meteor-dto/src/messages.rs`.
class ChatRedaction {
  /// `null` when the deletion could not be loaded.
  final String? redactedById;
  final String? redactedByName;
  final bool isRedactedByMe;
  final String? reason;

  const ChatRedaction({
    this.redactedById,
    this.redactedByName,
    this.isRedactedByMe = false,
    this.reason,
  });

  factory ChatRedaction.fromJson(JsonMap json) {
    return ChatRedaction(
      redactedById: json.stringOrNull('redactedById'),
      redactedByName: json.stringOrNull('redactedByName'),
      isRedactedByMe: json.boolean('isRedactedByMe'),
      reason: json.stringOrNull('reason'),
    );
  }

  /// The note shown where [message], which this deleted, used to be.
  String describe(AppLocalizations l10n, ChatMessage message) {
    final deleterName = redactedByName ?? redactedById;
    final String deletion;
    if (deleterName == null) {
      deletion = l10n.messagePreviewDeleted;
    } else if (isRedactedByMe) {
      deletion = message.isMe
          ? l10n.messageDeletedByYou
          : l10n.messageDeletedOthersByYou(message.senderName);
    } else if (redactedById == message.senderId) {
      deletion = l10n.messageDeletedOwnBy(deleterName);
    } else {
      deletion = l10n.messageDeletedOthersBy(deleterName, message.senderName);
    }
    final reason = this.reason;
    return reason == null
        ? deletion
        : l10n.messageDeletedWithReason(deletion, reason);
  }
}

/// How a [TextContent] reads.
enum ChatTextKind {
  text,

  /// `m.notice`, sent by bots and bridges.
  notice,

  /// `m.emote`, an action of its sender ("/me waves").
  emote,
}

/// Delivery state of an outgoing local echo; `null` on [ChatMessage] means the
/// server has acknowledged the event.
///
/// [waiting] means the room's send queue is paused, e.g. after a transient
/// failure; it resumes on its own, so it is not shown as an error.
enum ChatMessageSendState {
  sending,
  waiting,
  failed;

  static ChatMessageSendState? fromJson(String? value) =>
      enumFromJsonOrNull(values, value);
}

/// Why a failed local echo is held back, where the user has more to do about
/// it than to retry or delete it.
sealed class ChatSendFailure {
  const ChatSendFailure();

  static ChatSendFailure? fromJson(JsonMap? json) {
    if (json == null) return null;
    return switch (json.string('kind')) {
      'verifiedIdentityChanged' => ChatSendFailureIdentityChanged(
        json.list('users', ChangedIdentity.fromJson),
      ),
      _ => null,
    };
  }
}

/// Members the user had verified have a new identity, which gets no key for
/// the message until the user verifies it again or withdraws the
/// verification.
final class ChatSendFailureIdentityChanged extends ChatSendFailure {
  final List<ChangedIdentity> users;

  const ChatSendFailureIdentityChanged(this.users);
}

/// A change of a message, like an edit, that failed to send. It has no bubble
/// of its own, so the message it changes offers to retry or discard it.
class ChatFailedChange {
  final String transactionId;
  final ChatSendFailure? failure;

  const ChatFailedChange({required this.transactionId, this.failure});

  static ChatFailedChange? fromJson(JsonMap? json) {
    if (json == null) return null;
    return ChatFailedChange(
      transactionId: json.string('transactionId'),
      failure: ChatSendFailure.fromJson(json.mapOrNull('failure')),
    );
  }
}

/// A member as the room named them when their identity held a message back.
class ChangedIdentity {
  final String userId;
  final String displayName;

  const ChangedIdentity({required this.userId, required this.displayName});

  factory ChangedIdentity.fromJson(JsonMap json) => ChangedIdentity(
    userId: json.string('userId'),
    displayName: json.string('displayName'),
  );
}

enum ChatReplyStatus {
  /// Not fetched yet; `NativeTimeline.fetchReplyDetails` fetches it.
  unavailable,
  pending,

  /// The reply was carried over from a timeline a rebuilt one replaced,
  /// which can fetch it only once it holds the reply itself.
  awaitingTimeline,
  ready,

  /// It could not be fetched, e.g. because it was deleted for good or the
  /// user may not see it.
  error,
}

/// What the timeline knows of the message a reply quotes.
class ChatReplyDetails {
  final ChatReplyStatus status;

  /// Set when [status] is [ChatReplyStatus.ready].
  final ThreadEventPreview? preview;

  const ChatReplyDetails(this.status, {this.preview});

  /// Decodes `ChatReplyDetailsData` from `native/meteor-dto/src/messages.rs`.
  factory ChatReplyDetails.fromJson(JsonMap json) {
    final preview = json.mapOrNull('preview');
    return ChatReplyDetails(
      enumFromJsonOrNull(ChatReplyStatus.values, json.string('status')) ??
          ChatReplyStatus.unavailable,
      preview: preview == null ? null : ThreadEventPreview.fromJson(preview),
    );
  }
}

/// Represents a single chat message in a room.
class ChatMessage {
  final String id;
  final String? eventId;
  final String senderId;
  final String senderName;
  final String? senderAvatarUrl;

  /// The text, a media caption, a sticker's description or a poll's
  /// question. Empty for system events and undecryptable messages; see
  /// [displayBody].
  final String body;

  /// The HTML of [body], for text and media captions.
  final String? formattedBody;

  /// What a bubble lays out of [formattedBody], which Rust read when it
  /// sanitized the HTML: there whenever the message came from Rust with
  /// HTML.
  final MessageDocumentData? document;

  /// What a bubble lays out of the [formattedBody] of an emote, in front
  /// of which it names the sender: see [bubbleDocument].
  final MessageEmoteDocumentData? emoteDocument;
  final MessageContent content;
  final DateTime timestamp;
  final bool isMe;

  /// Someone else's message that mentions the user or matches one of their
  /// keyword push rules, as it reads now.
  final bool isHighlighted;
  final bool canDelete;
  final bool canEdit;
  final bool canForward;
  final bool isPinned;

  /// The user may change the pins and this event can be pinned.
  final bool canPin;

  /// The user may send reactions and this event takes them.
  final bool canReact;
  final bool isEdited;

  /// The edit the bubble shows; null while [isEdited] if that edit is still
  /// a local echo.
  final String? latestEditEventId;
  final List<ChatMessageReaction> reactions;
  final List<ChatReadReceipt> readReceipts;
  final String? replyToEventId;

  /// Set on replies; the quote shows it when the replied-to message isn't
  /// loaded itself.
  final ChatReplyDetails? replyDetails;

  /// Set on thread roots in the room's main timeline.
  final ChatThreadSummary? threadSummary;
  final ChatMessageSendState? sendState;

  /// Set on some failed local echoes, see [ChatSendFailure].
  final ChatSendFailure? sendFailure;
  final String? transactionId;
  final ChatFailedChange? failedChange;

  /// The previews of its links the sender's client bundled (MSC4095): null
  /// where it bundled none, empty where the sender wants none shown.
  final List<LinkPreview>? linkPreviews;

  /// System messages tell of the room rather than say something.
  bool get isSystem => switch (content) {
    CallContent() || RoomEventContent() || RedactedContent() => true,
    _ => false,
  };

  bool get isDeleted => content is RedactedContent;

  bool get isUnableToDecrypt => content is UndecryptableContent;

  bool get isSticker => content is StickerContent;

  ChatTextKind get textKind => switch (content) {
    TextContent(:final kind) => kind,
    _ => ChatTextKind.text,
  };

  /// The picture of an image or a sticker.
  ChatImage? get image => switch (content) {
    ImageContent(:final image) || StickerContent(:final image) => image,
    _ => null,
  };

  ChatAudio? get audio => switch (content) {
    AudioContent(:final audio) => audio,
    _ => null,
  };

  bool get isVoiceMessage => switch (content) {
    AudioContent(:final isVoiceMessage) => isVoiceMessage,
    _ => false,
  };

  ChatPoll? get poll => switch (content) {
    PollContent(:final poll) => poll,
    _ => null,
  };

  ChatSpoiler? get spoiler => switch (content) {
    ImageContent(:final spoiler) || VideoContent(:final spoiler) => spoiler,
    _ => null,
  };

  bool get isSending => sendState == ChatMessageSendState.sending;

  bool get isSendFailed => sendState == ChatMessageSendState.failed;

  /// Waiting and failed local echoes can be retried or discarded.
  bool get hasUnsentActions =>
      sendState == ChatMessageSendState.waiting || isSendFailed;

  /// Whether the bubble says that it, or a change of it, was not sent.
  bool get showsSendFailure => isSendFailed || failedChange != null;

  /// The send queue row that retrying or discarding acts on: the message
  /// itself while it is unsent, else a change of it that failed.
  String? get unsentTransactionId =>
      hasUnsentActions ? transactionId : failedChange?.transactionId;

  ChatSendFailure? get unsentFailure =>
      hasUnsentActions ? sendFailure : failedChange?.failure;

  /// Discarding drops a failed change and keeps the message as it was.
  bool get unsentIsChange => !hasUnsentActions && failedChange != null;

  /// The picture a preview may show: none while it is a spoiler the user has
  /// not [revealed], so every preview masks spoilers the same way.
  String? previewImageSource({required bool revealed}) =>
      spoiler != null && !revealed ? null : image?.source;

  /// Poll edits are not listed, as the edit history only reads message
  /// versions.
  bool get hasEditHistory =>
      isEdited && eventId != null && content is! PollContent;

  /// The bubble shows an edit that has not reached the homeserver yet.
  bool get hasPendingEdit => isEdited && latestEditEventId == null;

  /// Media messages keep their attachment when edited; only the caption, which
  /// may be empty, is replaced.
  bool get hasAttachment => switch (content) {
    ImageContent() ||
    StickerContent() ||
    VideoContent() ||
    AudioContent() ||
    FileContent() => true,
    _ => false,
  };

  /// Text shown in the timeline for this message.
  String displayBody(AppLocalizations l10n) {
    return switch (content) {
      CallContent(:final call) => call.describe(l10n),
      RoomEventContent(:final event) => event.describe(l10n),
      UndecryptableContent() => l10n.messagePreviewUnableToDecrypt,
      RedactedContent(:final redaction) => redaction.describe(l10n, this),
      _ => body,
    };
  }

  /// [displayBody] as the bubble shows it: an emote reads as an action of
  /// its sender.
  String bubbleBody(AppLocalizations l10n) {
    final body = displayBody(l10n);
    return textKind == ChatTextKind.emote
        ? l10n.messageEmote(senderName, body)
        : body;
  }

  /// [formattedBody] to go with [bubbleBody].
  String? bubbleFormattedBody(AppLocalizations l10n) {
    final html = formattedBody;
    if (html == null || textKind != ChatTextKind.emote) {
      return html;
    }
    const escape = HtmlEscape(HtmlEscapeMode.element);
    // The action joins the first paragraph rather than standing apart
    // from it. Rust leaves room for the sender in the same place, see
    // `emote_document_of_shown_html`.
    final openingParagraph = _openingParagraph.firstMatch(html);
    if (openingParagraph == null) {
      return l10n.messageEmote(escape.convert(senderName), html);
    }
    return html.replaceRange(
      openingParagraph.end,
      openingParagraph.end,
      l10n.messageEmote(escape.convert(senderName), ''),
    );
  }

  static final _openingParagraph = RegExp(r'^\s*<p(\s[^>]*)?>');

  /// The document of [bubbleFormattedBody]: for an emote, the one Rust
  /// left room in for the sender, with the sender written there.
  MessageDocumentData? bubbleDocument(AppLocalizations l10n) =>
      textKind == ChatTextKind.emote
      ? emoteDocument?.withSender(l10n.messageEmote(senderName, ''))
      : document;

  /// Text that follows this message's picture in a preview: only the
  /// caption, or a sticker's description, since the picture already says
  /// what kind of media it is.
  String? get captionBesideImage {
    final caption = body.trim().replaceAll(RegExp(r'\s+'), ' ');
    return caption.isEmpty ? null : caption;
  }

  /// Names the kind of picture this message has, for screen readers.
  String imageLabel(AppLocalizations l10n) =>
      isSticker ? l10n.messagePreviewSticker : l10n.messagePreviewImage;

  String previewText(AppLocalizations l10n) {
    final content = this.content;
    switch (content) {
      case RedactedContent():
        return l10n.messagePreviewDeleted;
      case RoomEventContent() || UndecryptableContent() || CallContent():
        return displayBody(l10n);
      case StickerContent():
        return l10n.messagePreviewSticker;
      default:
    }
    if (body.trim().isNotEmpty) {
      final text = body.trim().replaceAll(RegExp(r'\s+'), ' ');
      return textKind == ChatTextKind.emote
          ? l10n.messageEmote(senderName, text)
          : text;
    }
    return switch (content) {
      ImageContent() => l10n.messagePreviewImage,
      AudioContent(isVoiceMessage: true) => l10n.messagePreviewVoiceMessage,
      AudioContent() => l10n.messagePreviewAudio,
      VideoContent(:final file) ||
      FileContent(:final file) => l10n.messagePreviewFile(file.name),
      PollContent(:final poll) => l10n.messagePreviewPoll(poll.question),
      _ => l10n.messagePreviewGeneric,
    };
  }

  const ChatMessage({
    required this.id,
    this.eventId,
    required this.senderId,
    required this.senderName,
    this.senderAvatarUrl,
    required this.body,
    this.formattedBody,
    this.document,
    this.emoteDocument,
    this.content = TextContent.text,
    required this.timestamp,
    this.isMe = false,
    this.isHighlighted = false,
    this.canDelete = false,
    this.canEdit = false,
    this.canForward = false,
    this.isPinned = false,
    this.canPin = false,
    this.canReact = false,
    this.isEdited = false,
    this.latestEditEventId,
    this.reactions = const [],
    this.readReceipts = const [],
    this.replyToEventId,
    this.replyDetails,
    this.threadSummary,
    this.sendState,
    this.sendFailure,
    this.transactionId,
    this.failedChange,
    this.linkPreviews,
  });

  /// Decodes `ChatMessageData` from `native/meteor-dto/src/messages.rs`.
  factory ChatMessage.fromJson(JsonMap json) {
    final threadSummary = json.mapOrNull('threadSummary');
    final replyDetails = json.mapOrNull('replyDetails');
    return ChatMessage(
      id: json.string('id'),
      eventId: json.stringOrNull('eventId'),
      senderId: json.string('senderId'),
      senderName: json.string('senderName'),
      senderAvatarUrl: json.stringOrNull('senderAvatarUrl'),
      body: json.string('body'),
      formattedBody: json.stringOrNull('formattedBody'),
      document: switch (json.mapOrNull('document')) {
        final document? => MessageDocumentData.fromJson(document),
        null => null,
      },
      emoteDocument: switch (json.mapOrNull('emoteDocument')) {
        final emote? => MessageEmoteDocumentData.fromJson(emote),
        null => null,
      },
      content: MessageContent.fromJson(json.mapOrNull('content')!),
      timestamp: DateTime.fromMillisecondsSinceEpoch(
        json.integer('timestampMillis'),
      ),
      isMe: json.boolean('isMe'),
      isHighlighted: json.boolean('isHighlighted'),
      canDelete: json.boolean('canDelete'),
      canEdit: json.boolean('canEdit'),
      canForward: json.boolean('canForward'),
      isPinned: json.boolean('isPinned'),
      canPin: json.boolean('canPin'),
      canReact: json.boolean('canReact'),
      isEdited: json.boolean('isEdited'),
      latestEditEventId: json.stringOrNull('latestEditEventId'),
      reactions: json.list('reactions', ChatMessageReaction.fromJson),
      readReceipts: json.list('readReceipts', ChatReadReceipt.fromJson),
      replyToEventId: json.stringOrNull('replyToEventId'),
      replyDetails: replyDetails == null
          ? null
          : ChatReplyDetails.fromJson(replyDetails),
      threadSummary: threadSummary == null
          ? null
          : ChatThreadSummary.fromJson(threadSummary),
      sendState: ChatMessageSendState.fromJson(json.stringOrNull('sendState')),
      sendFailure: ChatSendFailure.fromJson(json.mapOrNull('sendFailure')),
      transactionId: json.stringOrNull('transactionId'),
      failedChange: ChatFailedChange.fromJson(json.mapOrNull('failedChange')),
      linkPreviews: json['linkPreviews'] == null
          ? null
          : json.list('linkPreviews', LinkPreview.fromJson),
    );
  }
}
