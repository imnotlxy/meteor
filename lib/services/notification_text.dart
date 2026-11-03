import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/message_preview.dart';

/// Notification body shared by the in-app [NotificationCoordinator] and
/// pushes resolved while the app is not running, so both word a message the
/// same way.
///
/// The sender is prefixed in group rooms only: a direct chat is titled with
/// its counterpart, and room events already name whoever caused them.
/// An emote names its sender as part of the action, in direct chats too.
/// [sender] is null when the message has no human sender.
String notificationBody(
  AppLocalizations l10n, {
  required MessagePreview? preview,
  required String? sender,
  required String roomName,
  required bool isDirect,
  required bool isMention,
}) {
  final senderName = sender?.trim() ?? '';
  final text = (preview?.describe(l10n) ?? '').trim();
  final previewText = text.isEmpty ? l10n.notificationNewMessage : text;
  final isEmote = text.isNotEmpty && (preview?.isEmote ?? false);
  final omitSender =
      isDirect ||
      senderName.isEmpty ||
      senderName == roomName.trim() ||
      (preview?.isRoomEvent ?? false);
  final body = isEmote
      ? preview!.describeBy(l10n, senderName)
      : omitSender
      ? previewText
      : l10n.notificationSenderBody(senderName, previewText);
  return isMention ? l10n.notificationMentionBody(body) : body;
}
