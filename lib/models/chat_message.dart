import 'dart:convert';

import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/chat_call.dart';
import 'package:meteor/models/json.dart';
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

  /// The user's whole choice after tapping [answerId]: a single choice poll
  /// takes the tapped answer instead, a multiple choice one toggles it,
  /// unless that would choose more than [maxSelections]; null then.
  List<String>? choiceAfterTapping(String answerId) {
    final selected = [
      for (final answer in answers)
        if (answer.isSelected) answer.id,
    ];
    if (!isMultipleChoice) {
      return [answerId];
    }
    if (selected.contains(answerId)) {
      return selected.where((id) => id != answerId).toList();
    }
    if (selected.length >= maxSelections) {
      return null;
    }
    return [
      for (final answer in answers)
        if (answer.isSelected || answer.id == answerId) answer.id,
    ];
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

/// Delivery state of an outgoing local echo; `null` on [ChatMessage] means the
/// server has acknowledged the event.
///
/// [waiting] means the room's send queue is paused, e.g. after a transient
/// failure; it resumes on its own, so it is not shown as an error.
/// Mirrors `ChatTextKind` in `native/meteor-dto/src/messages.rs`: how a
/// text-like message reads. Media and unknown message types are [text].
enum ChatTextKind {
  text,

  /// `m.notice`, sent by bots and bridges.
  notice,

  /// `m.emote`, an action of its sender ("/me waves").
  emote,
}

enum ChatMessageSendState {
  sending,
  waiting,
  failed;

  static ChatMessageSendState? fromJson(String? value) =>
      enumFromJsonOrNull(values, value);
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
  final bool isSystem;
  final String senderId;
  final String senderName;
  final String? senderAvatarUrl;

  /// Empty for [roomEvent]s and undecryptable messages; see [displayBody].
  final String body;

  /// Set on system messages ([isSystem]).
  final RoomEvent? roomEvent;
  final bool isUnableToDecrypt;

  /// Set on deleted messages, which are system messages ([isSystem]) the
  /// timeline shows only when the user asked to see them.
  final ChatRedaction? redaction;
  final String? formattedBody;
  final ChatTextKind textKind;
  final String? imageSource;
  final String? imageThumbnailSource;
  final String? imageBlurhash;
  final int? imageWidth;
  final int? imageHeight;

  /// What saving the image names the file; null for stickers.
  final String? imageFileName;
  final String? imageMimeType;
  final int? imageSize;

  /// MSC4230: whether the sender says the image is animated; null when it
  /// did not say, which leaves it to [imageMimeType].
  final bool? imageIsAnimated;

  /// An `m.sticker` event: [body] is its alt text, not a caption.
  final bool isSticker;

  /// MSC4193: the media is blurred until the user reveals it.
  final bool isSpoiler;
  final String? spoilerReason;
  final String? audioSource;
  final String? audioMimeType;
  final int? audioDurationMillis;
  final int? audioSize;

  /// What saving the audio names the file.
  final String? audioFileName;
  final List<int> audioWaveform;
  final bool isVoiceMessage;
  final String? fileSource;
  final String? fileName;
  final String? fileMimeType;
  final int? fileSize;

  /// Set on videos, which also carry their file in the `file*` fields.
  final ChatMessageVideo? video;
  final ChatPoll? poll;

  /// Set on the item of a call, which stands for all the events of it.
  final ChatCall? call;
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
  final String? transactionId;

  bool get isDeleted => redaction != null;

  bool get isSending => sendState == ChatMessageSendState.sending;

  bool get isSendFailed => sendState == ChatMessageSendState.failed;

  /// Waiting and failed local echoes can be retried or discarded.
  bool get hasUnsentActions =>
      sendState == ChatMessageSendState.waiting || isSendFailed;

  bool get hasImage => imageSource != null;

  /// The picture a preview may show: none while it is a spoiler the user has
  /// not [revealed], so every preview masks spoilers the same way.
  String? previewImageSource({required bool revealed}) =>
      isSpoiler && !revealed ? null : imageSource;

  bool get hasAudio => audioSource != null;

  /// A file still uploading past the send queue has a name but no source yet.
  bool get hasFile => fileSource != null || fileName != null;

  bool get hasPoll => poll != null;

  /// Poll edits are not listed, as the edit history only reads message
  /// versions.
  bool get hasEditHistory => isEdited && eventId != null && !hasPoll;

  /// The bubble shows an edit that has not reached the homeserver yet.
  bool get hasPendingEdit => isEdited && latestEditEventId == null;

  /// The mxc URI of an unencrypted image, which other events can reuse.
  String? get plainImageUrl {
    final source = imageSource;
    if (source == null) {
      return null;
    }
    try {
      final decoded = jsonDecode(source);
      final url = decoded is Map ? decoded['url'] : null;
      return url is String && url.startsWith('mxc://') ? url : null;
    } on FormatException {
      return null;
    }
  }

  /// Media messages keep their attachment when edited; only the caption, which
  /// may be empty, is replaced.
  bool get hasAttachment => hasImage || hasAudio || hasFile;

  Duration? get audioDuration => audioDurationMillis == null
      ? null
      : Duration(milliseconds: audioDurationMillis!);

  /// Text shown in the timeline for this message.
  String displayBody(AppLocalizations l10n) {
    final call = this.call;
    if (call != null) {
      return call.describe(l10n);
    }
    final event = roomEvent;
    if (event != null) {
      return event.describe(l10n);
    }
    if (isUnableToDecrypt) {
      return l10n.messagePreviewUnableToDecrypt;
    }
    final redaction = this.redaction;
    if (redaction != null) {
      return redaction.describe(l10n, this);
    }
    return body;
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
    // from it.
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
    if (isDeleted) {
      return l10n.messagePreviewDeleted;
    }
    if (roomEvent != null || isUnableToDecrypt || call != null) {
      return displayBody(l10n);
    }
    if (isSticker) {
      return l10n.messagePreviewSticker;
    }
    if (body.trim().isNotEmpty) {
      final text = body.trim().replaceAll(RegExp(r'\s+'), ' ');
      return textKind == ChatTextKind.emote
          ? l10n.messageEmote(senderName, text)
          : text;
    }
    if (hasImage) {
      return l10n.messagePreviewImage;
    }
    if (hasAudio) {
      return isVoiceMessage
          ? l10n.messagePreviewVoiceMessage
          : l10n.messagePreviewAudio;
    }
    if (hasFile) {
      return l10n.messagePreviewFile(fileName ?? l10n.messagePreviewAttachment);
    }
    if (hasPoll) {
      return l10n.messagePreviewPoll(poll!.question);
    }
    return l10n.messagePreviewGeneric;
  }

  const ChatMessage({
    required this.id,
    this.eventId,
    this.isSystem = false,
    required this.senderId,
    required this.senderName,
    this.senderAvatarUrl,
    required this.body,
    this.roomEvent,
    this.isUnableToDecrypt = false,
    this.redaction,
    this.formattedBody,
    this.textKind = ChatTextKind.text,
    this.imageSource,
    this.imageThumbnailSource,
    this.imageBlurhash,
    this.imageWidth,
    this.imageHeight,
    this.imageFileName,
    this.imageMimeType,
    this.imageSize,
    this.imageIsAnimated,
    this.isSticker = false,
    this.isSpoiler = false,
    this.spoilerReason,
    this.audioSource,
    this.audioMimeType,
    this.audioDurationMillis,
    this.audioSize,
    this.audioFileName,
    this.audioWaveform = const [],
    this.isVoiceMessage = false,
    this.fileSource,
    this.fileName,
    this.fileMimeType,
    this.fileSize,
    this.video,
    this.poll,
    this.call,
    required this.timestamp,
    this.isMe = false,
    this.isHighlighted = false,
    this.canDelete = false,
    this.canEdit = false,
    this.canForward = false,
    this.isPinned = false,
    this.canPin = false,
    this.isEdited = false,
    this.latestEditEventId,
    this.reactions = const [],
    this.readReceipts = const [],
    this.replyToEventId,
    this.replyDetails,
    this.threadSummary,
    this.sendState,
    this.transactionId,
  });

  /// Decodes `ChatMessageData` from `native/meteor-dto/src/messages.rs`.
  factory ChatMessage.fromJson(JsonMap json) {
    final poll = json.mapOrNull('poll');
    final call = json.mapOrNull('call');
    final video = json.mapOrNull('video');
    final threadSummary = json.mapOrNull('threadSummary');
    final roomEvent = json.mapOrNull('roomEvent');
    final redaction = json.mapOrNull('redaction');
    final replyDetails = json.mapOrNull('replyDetails');
    return ChatMessage(
      id: json.string('id'),
      eventId: json.stringOrNull('eventId'),
      isSystem: json.boolean('isSystem'),
      senderId: json.string('senderId'),
      senderName: json.string('senderName'),
      senderAvatarUrl: json.stringOrNull('senderAvatarUrl'),
      body: json.string('body'),
      roomEvent: roomEvent == null ? null : RoomEvent.fromJson(roomEvent),
      isUnableToDecrypt: json.boolean('isUnableToDecrypt'),
      redaction: redaction == null ? null : ChatRedaction.fromJson(redaction),
      formattedBody: json.stringOrNull('formattedBody'),
      textKind:
          enumFromJsonOrNull(
            ChatTextKind.values,
            json.stringOrNull('textKind'),
          ) ??
          ChatTextKind.text,
      imageSource: json.stringOrNull('imageSource'),
      imageThumbnailSource: json.stringOrNull('imageThumbnailSource'),
      imageBlurhash: json.stringOrNull('imageBlurhash'),
      imageWidth: json.integerOrNull('imageWidth'),
      imageHeight: json.integerOrNull('imageHeight'),
      imageFileName: json.stringOrNull('imageFileName'),
      imageMimeType: json.stringOrNull('imageMimeType'),
      imageSize: json.integerOrNull('imageSize'),
      imageIsAnimated: json.booleanOrNull('imageIsAnimated'),
      isSticker: json.boolean('isSticker'),
      isSpoiler: json.boolean('isSpoiler'),
      spoilerReason: json.stringOrNull('spoilerReason'),
      audioSource: json.stringOrNull('audioSource'),
      audioMimeType: json.stringOrNull('audioMimeType'),
      audioDurationMillis: json.integerOrNull('audioDurationMillis'),
      audioSize: json.integerOrNull('audioSize'),
      audioFileName: json.stringOrNull('audioFileName'),
      audioWaveform: json.intList('audioWaveform'),
      isVoiceMessage: json.boolean('isVoiceMessage'),
      fileSource: json.stringOrNull('fileSource'),
      fileName: json.stringOrNull('fileName'),
      fileMimeType: json.stringOrNull('fileMimeType'),
      fileSize: json.integerOrNull('fileSize'),
      video: video == null ? null : ChatMessageVideo.fromJson(video),
      poll: poll == null ? null : ChatPoll.fromJson(poll),
      call: call == null ? null : ChatCall.fromJson(call),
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
      transactionId: json.stringOrNull('transactionId'),
    );
  }
}
