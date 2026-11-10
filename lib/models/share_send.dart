import 'package:meteor/models/json.dart';
import 'package:meteor/models/room_summary.dart';

/// The rooms of an account for the share extension to choose from.
class ShareRooms {
  /// `false` while nothing is stored of the account's rooms yet, so that
  /// [rooms] being empty says nothing: the list comes with refreshing it.
  final bool isStored;
  final List<RoomSummary> rooms;

  const ShareRooms({required this.isStored, required this.rooms});

  factory ShareRooms.fromJson(JsonMap json) => ShareRooms(
    isStored: json.string('state') == 'stored',
    rooms: json.list('rooms', RoomSummary.fromJson),
  );
}

/// How far the share [shareId] has got: [sent] of its [messages] are through,
/// and [transferredBytes] of the file on its way.
class ShareProgress {
  final String shareId;
  final int sent;
  final int messages;
  final int transferredBytes;
  final int? totalBytes;

  const ShareProgress({
    required this.shareId,
    required this.sent,
    required this.messages,
    this.transferredBytes = 0,
    this.totalBytes,
  });

  factory ShareProgress.fromJson(JsonMap json) => ShareProgress(
    shareId: json.string('shareId'),
    sent: json.integer('sent'),
    messages: json.integer('messages'),
    transferredBytes: json.integer('transferredBytes'),
    totalBytes: json.integerOrNull('totalBytes'),
  );

  /// The part that is done, `null` before anything is known of it.
  double? get fraction {
    if (messages == 0) return null;
    final total = totalBytes;
    final ofFile = total == null || total == 0
        ? 0.0
        : (transferredBytes / total).clamp(0.0, 1.0);
    return ((sent + ofFile) / messages).clamp(0.0, 1.0);
  }
}
