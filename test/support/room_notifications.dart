import 'package:meteor/services/notification_conversation.dart';

/// A [RoomNotification] with nothing but what a test cares about. Each
/// message is from a moment of its own unless [at] says otherwise.
RoomNotification roomNotification({
  required String roomId,
  required String body,
  String roomName = 'Room',
  bool isDirect = false,
  bool isMention = false,
  String senderId = '@friend:localhost',
  String senderName = 'Friend',
  String? accountId,
  String? eventId,
  String? avatarUrl,
  String? senderAvatarUrl,
  DateTime? at,
}) => RoomNotification(
  accountId: accountId,
  roomId: roomId,
  roomName: roomName,
  isDirect: isDirect,
  isMention: isMention,
  eventId: eventId,
  avatarUrl: avatarUrl,
  senderAvatarUrl: senderAvatarUrl,
  line: NotificationLine(
    senderId: senderId,
    senderName: senderName,
    text: body,
    body: body,
    timestamp: at ?? DateTime.fromMillisecondsSinceEpoch(++_moment),
  ),
);

int _moment = 0;
