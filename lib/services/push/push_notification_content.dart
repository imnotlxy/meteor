import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/services/notification_text.dart';

/// Mirrors `PushNotificationStatus` in `native/meteor-dto/src/push.rs`.
enum PushNotificationStatus { event, notFound, filteredOut, redacted, failed }

/// Resolved content of an `event_id_only` push, decoded from
/// `PushNotificationData` (`native/meteor-dto/src/push.rs`).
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
  });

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

  /// Whether what shows of the push says nothing of what the message says.
  bool get isUnreadable =>
      status != PushNotificationStatus.event ||
      awaitingKey ||
      switch (preview?.type) {
        MessagePreviewType.encrypted ||
        MessagePreviewType.unableToDecrypt => true,
        _ => false,
      };

  /// Whether the user should see anything at all for this push.
  bool get shouldDisplay =>
      status == PushNotificationStatus.event ||
      status == PushNotificationStatus.failed;

  String get displayTitle {
    final name = roomName?.trim();
    if (name != null && name.isNotEmpty) {
      return name;
    }
    return 'Meteor';
  }

  String displayBody(AppLocalizations l10n) => _worded(l10n, isDirect);

  /// [displayBody] without naming the sender, for a platform that shows the
  /// sender separately.
  String displayText(AppLocalizations l10n) => _worded(l10n, true);

  String _worded(AppLocalizations l10n, bool omitSender) {
    if (status != PushNotificationStatus.event) {
      return l10n.notificationGenericBody;
    }
    return notificationBody(
      l10n,
      preview: preview,
      sender: senderName ?? senderId,
      roomName: roomName ?? '',
      isDirect: omitSender,
      isMention: isMention,
    );
  }
}
