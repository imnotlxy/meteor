import 'package:meteor/models/json.dart';

/// A room just created. When it was created inside a space, linking it from
/// the space can fail after the room already exists; [addedToSpace] is then
/// false.
class CreatedRoom {
  final String roomId;
  final bool addedToSpace;

  const CreatedRoom({required this.roomId, this.addedToSpace = true});

  /// Decodes `CreatedRoomData` from `native/meteor-dto/src/rooms.rs`.
  factory CreatedRoom.fromJson(JsonMap json) => CreatedRoom(
    roomId: json.string('roomId'),
    addedToSpace: json.boolean('addedToSpace'),
  );
}
