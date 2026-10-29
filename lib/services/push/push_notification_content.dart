import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/message_preview.dart';

/// Mirrors `PushNotificationStatus` in `native/hub/src/dto/push.rs`.
enum PushNotificationStatus { event, notFound, filteredOut, redacted, failed }

/// Resolved content of an `event_id_only` push, decoded from
/// `PushNotificationData` (`native/hub/src/dto/push.rs`).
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
  final String? error;

  factory PushNotificationContent.fromJson(JsonMap json) {
    final preview = json.mapOrNull('preview');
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
      isNoisy: json.boolean('isNoisy'),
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

  /// Notification body matching `NotificationCoordinator`'s formatting: the
  /// sender is prefixed in group rooms, omitted in direct chats.
  String displayBody(AppLocalizations l10n) {
    if (status != PushNotificationStatus.event) {
      return l10n.notificationGenericBody;
    }
    final text = (preview?.describe(l10n) ?? '').trim();
    final previewText = text.isEmpty ? l10n.notificationNewMessage : text;
    final sender = (senderName ?? senderId ?? '').trim();
    // Room events already name whoever caused them.
    final withSender =
        isDirect ||
            sender.isEmpty ||
            sender == roomName?.trim() ||
            (preview?.isRoomEvent ?? false)
        ? previewText
        : l10n.notificationSenderBody(sender, previewText);
    return isMention ? l10n.notificationMentionBody(withSender) : withSender;
  }
}
