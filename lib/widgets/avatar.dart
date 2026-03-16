import 'package:flutter/material.dart';
import 'package:meteor/models/room_summary.dart';

/// A widget that displays a user's or room's avatar placeholder.
///
/// It displays the first letter of the provided name on a colored background,
/// and optionally overlays a presence indicator in the bottom-right corner.
class Avatar extends StatelessWidget {
  final String name;
  final PresenceState presenceState;

  const Avatar({
    super.key,
    required this.name,
    this.presenceState = PresenceState.unknown,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final indicatorColor = switch (presenceState) {
      PresenceState.online => Colors.green,
      PresenceState.offline => Colors.grey,
      PresenceState.unknown => null,
    };

    return Stack(
      clipBehavior: Clip.none,
      children: [
        CircleAvatar(
          radius: 24,
          backgroundColor: colorScheme.primaryContainer,
          child: Text(
            name.isNotEmpty ? name[0].toUpperCase() : '?',
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.bold,
              color: colorScheme.onPrimaryContainer,
            ),
          ),
        ),
        if (indicatorColor != null)
          Positioned(
            right: 0,
            bottom: 0,
            child: Container(
              width: 12,
              height: 12,
              decoration: BoxDecoration(
                color: indicatorColor,
                shape: BoxShape.circle,
                border: Border.all(color: colorScheme.surface, width: 2),
              ),
            ),
          ),
      ],
    );
  }
}
