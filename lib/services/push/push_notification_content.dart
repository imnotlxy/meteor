import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/message_preview.dart';

/// Mirrors `PushNotificationStatus` in `native/meteor-dto/src/push.rs`.
enum PushNotificationStatus { event, notFound, filteredOut, redacted, failed }

/// What Rust says to tell of an event, decoded from `PushNotificationData`
/// (`native/meteor-dto/src/push.rs`): whether anything shows, and with which
/// words and pictures. Nothing here decides or words anything.
class PushNotificationContent {
  const PushNotificationContent({
    required this.status,
    required this.roomId,
    required this.eventId,
    this.roomName,
    this.roomAvatarUrl,
    this.roomAvatarPath,
    this.isDirect = false,
    this.senderId,
    this.senderName,
    this.preview,
    this.isMention = false,
    this.isNoisy = true,
    this.awaitingKey = false,
    this.timestamp,
    this.ringing,
    this.error,
    this.title,
    this.body,
    this.text,
    this.senderAvatarUrl,
    this.senderAvatarPath,
    bool? isUnreadable,
  }) : isUnreadable = isUnreadable ?? status != PushNotificationStatus.event;

  final PushNotificationStatus status;
  final String roomId;
  final String eventId;
  final String? roomName;
  final String? roomAvatarUrl;

  /// Local thumbnail of the room avatar cached by Rust, if available.
  final String? roomAvatarPath;
  final bool isDirect;
  final String? senderId;
  final String? senderName;
  final MessagePreview? preview;
  final bool isMention;
  final bool isNoisy;

  /// The event shows as encrypted for lack of its key, which waiting for may
  /// still change.
  final bool awaitingKey;

  /// When the event was sent; `null` for an invite or what could not be read.
  final DateTime? timestamp;

  /// The call the event rings the account into while it still rings.
  final IncomingCall? ringing;
  final String? error;

  /// The notification's heading, `null` where nothing shows.
  final String? title;

  /// What the notification says, naming the sender where [title] does not.
  final String? body;

  /// [body] without the sender, for a platform that shows the sender
  /// separately.
  final String? text;
  final String? senderAvatarUrl;

  /// Local thumbnail of the sender's avatar cached by Rust, if available.
  final String? senderAvatarPath;

  /// Whether what shows of the event says nothing of what the message says.
  final bool isUnreadable;

  factory PushNotificationContent.fromJson(JsonMap json) {
    final preview = json.mapOrNull('preview');
    final ringing = json.mapOrNull('ringing');
    return PushNotificationContent(
      status: enumFromJson(
        PushNotificationStatus.values,
        json.string('status'),
      ),
      roomId: json.string('roomId'),
      eventId: json.string('eventId'),
      roomName: json.stringOrNull('roomName'),
      roomAvatarUrl: json.stringOrNull('roomAvatarUrl'),
      roomAvatarPath: json.stringOrNull('roomAvatarPath'),
      isDirect: json.boolean('isDirect'),
      senderId: json.stringOrNull('senderId'),
      senderName: json.stringOrNull('senderName'),
      preview: preview == null ? null : MessagePreview.fromJson(preview),
      isMention: json.boolean('isMention'),
      awaitingKey: json.boolean('awaitingKey'),
      timestamp: switch (json.integerOrNull('timestampMillis')) {
        final millis? => DateTime.fromMillisecondsSinceEpoch(millis),
        null => null,
      },
      isNoisy: json.boolean('isNoisy'),
      ringing: ringing == null ? null : IncomingCall.fromJson(ringing),
      error: json.stringOrNull('error'),
      title: json.stringOrNull('title'),
      body: json.stringOrNull('body'),
      text: json.stringOrNull('text'),
      senderAvatarUrl: json.stringOrNull('senderAvatarUrl'),
      senderAvatarPath: json.stringOrNull('senderAvatarPath'),
      isUnreadable: json.booleanOrNull('isUnreadable'),
    );
  }

  factory PushNotificationContent.failed({
    required String roomId,
    required String eventId,
    required String error,
  }) {
    return PushNotificationContent(
      status: PushNotificationStatus.failed,
      roomId: roomId,
      eventId: eventId,
      error: error,
    );
  }

  /// What shows for a push that Rust gave no answer to, or one that could
  /// not be read: [failed] made here has no words, where a failure Rust
  /// reports comes worded. The push did come, so a notification says so in
  /// words of the app's own, [title] and [body].
  PushNotificationContent orUnanswered({
    required String title,
    required String body,
  }) {
    if (status != PushNotificationStatus.failed || shows) {
      return this;
    }
    return PushNotificationContent(
      status: status,
      roomId: roomId,
      eventId: eventId,
      error: error,
      title: title,
      body: body,
      text: body,
    );
  }

  /// Whether a notification shows for the event. One Rust could not look at
  /// comes as [PushNotificationStatus.failed] with the words that say so.
  bool get shows =>
      (status == PushNotificationStatus.event ||
          status == PushNotificationStatus.failed) &&
      title != null &&
      body != null;
}
