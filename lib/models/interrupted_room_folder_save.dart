import 'package:meteor/models/json.dart';

/// What is left of a folder rename that stopped part way: the name it was
/// heading for and the rooms it did not get to add or remove.
class InterruptedRoomFolderSave {
  final String name;
  final List<String> addedRoomIds;
  final List<String> removedRoomIds;

  const InterruptedRoomFolderSave({
    required this.name,
    this.addedRoomIds = const [],
    this.removedRoomIds = const [],
  });

  factory InterruptedRoomFolderSave.fromJson(JsonMap json) {
    return InterruptedRoomFolderSave(
      name: json.string('name'),
      addedRoomIds: json.stringList('addedRoomIds'),
      removedRoomIds: json.stringList('removedRoomIds'),
    );
  }
}
