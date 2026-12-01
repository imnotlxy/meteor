import 'package:meteor/models/generated/rooms.g.dart';

export 'package:meteor/models/generated/rooms.g.dart'
    show RoomMember, RoomMemberMembership, RoomMemberRole, RoomMembers;

/// What the user interface asks of a [RoomMember].
extension RoomMemberReading on RoomMember {
  bool get hasModerationActions =>
      canKick || canBan || canUnban || canChangePowerLevel;
}
