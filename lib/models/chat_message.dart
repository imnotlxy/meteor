import 'dart:convert';

import 'package:meteor/models/generated/messages.g.dart';

export 'package:meteor/models/generated/messages.g.dart' show ChatMessage;

export 'package:meteor/models/generated/messages.g.dart'
    show
        ChangedIdentity,
        ChatAudio,
        ChatFailedChange,
        ChatImage,
        ChatMessageReaction,
        ChatMessageReactionSender,
        ChatMessageSendState,
        ChatPoll,
        ChatPollAnswer,
        ChatPollVoter,
        ChatReadReceipt,
        ChatRedaction,
        PollEditOutcome;

import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/chat_call.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/message_document.dart';
import 'package:meteor/models/message_preview.dart';

/// What the user interface asks of a [ChatMessageReaction].
extension ChatMessageReactionReading on ChatMessageReaction {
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
}

/// What the user interface asks of a [ChatPoll].
extension ChatPollReading on ChatPoll {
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

/// What the user interface asks of a [ChatImage].
extension ChatImageReading on ChatImage {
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

/// What the user interface asks of a [ChatRedaction].
extension ChatRedactionReading on ChatRedaction {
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

final _openingParagraph = RegExp(r'^\s*<p(\s[^>]*)?>');

/// What the user interface asks of a [ChatMessage].
extension ChatMessageReading on ChatMessage {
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
}
