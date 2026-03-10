import 'package:flutter/material.dart';
import 'package:meteor/models/room_summary.dart';

/// A widget that displays a room's avatar or a placeholder.
///
/// For now it displays the first letter of the room name on a colored background.
class Avatar extends StatelessWidget {
  final RoomSummary roomSummary;

  const Avatar({super.key, required this.roomSummary});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return CircleAvatar(
      radius: 24,
      backgroundColor: colorScheme.primaryContainer,
      child: Text(
        roomSummary.name.isNotEmpty ? roomSummary.name[0].toUpperCase() : '?',
        style: TextStyle(
          fontSize: 20,
          fontWeight: FontWeight.bold,
          color: colorScheme.onPrimaryContainer,
        ),
      ),
    );
  }
}
