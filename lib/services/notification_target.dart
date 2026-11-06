import 'dart:convert';

import 'package:meteor/models/json.dart';

/// How far a room is known to be read: up to its latest message.
class ReadRoom {
  const ReadRoom({this.latestEventId, this.latestTimestamp});

  final String? latestEventId;
  final DateTime? latestTimestamp;
}

/// What a notification leads to, carried in its payload: the account it
/// belongs to, its room, and the message to show there.
class NotificationTarget {
  const NotificationTarget({
    required this.roomId,
    this.accountId,
    this.eventId,
    this.timestamp,
  });

  /// `null` for the account that is running.
  final String? accountId;
  final String roomId;
  final String? eventId;

  /// When the message of [eventId] arrived, to tell whether it is older than
  /// another message of the room.
  final DateTime? timestamp;

  /// Whether [room] being read covers this notification's message. A message
  /// the room does not know of yet came in after what was read.
  bool isCoveredBy(ReadRoom room) {
    final eventId = this.eventId;
    if (eventId == null || eventId == room.latestEventId) {
      return true;
    }
    final timestamp = this.timestamp;
    final latest = room.latestTimestamp;
    return timestamp != null && latest != null && !timestamp.isAfter(latest);
  }

  /// Whether this notification's message came after that of [other].
  bool isNewerThan(NotificationTarget other) {
    final timestamp = this.timestamp;
    final otherTimestamp = other.timestamp;
    return eventId != other.eventId &&
        timestamp != null &&
        otherTimestamp != null &&
        timestamp.isAfter(otherTimestamp);
  }

  String encode() => jsonEncode({
    'roomId': roomId,
    if (accountId != null) 'accountId': accountId,
    if (eventId != null) 'eventId': eventId,
    if (timestamp != null) 'timestamp': timestamp!.millisecondsSinceEpoch,
  });

  /// A notification posted by an earlier version outlives the update, and
  /// names nothing but its room.
  static NotificationTarget? decode(String? payload) {
    if (payload == null || payload.isEmpty) {
      return null;
    }
    if (!payload.startsWith('{')) {
      return NotificationTarget(roomId: payload);
    }
    try {
      final json = jsonDecode(payload) as JsonMap;
      final timestamp = json['timestamp'] as int?;
      return NotificationTarget(
        roomId: json.string('roomId'),
        accountId: json.stringOrNull('accountId'),
        eventId: json.stringOrNull('eventId'),
        timestamp: timestamp == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(timestamp),
      );
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is NotificationTarget &&
      other.roomId == roomId &&
      other.accountId == accountId &&
      other.eventId == eventId &&
      other.timestamp == timestamp;

  @override
  int get hashCode => Object.hash(roomId, accountId, eventId, timestamp);

  @override
  String toString() => 'NotificationTarget(${encode()})';
}
