import 'package:meteor/models/room_summary.dart';

/// Utility class to generate mock room data for UI prototyping.
class MockRooms {
  static List<RoomSummary> generateMockRooms() {
    final now = DateTime.now();
    return [
      RoomSummary(
        id: '1',
        name: 'General Discussion',
        isEncrypted: true,
        isPinned: true,
        presenceState: PresenceState.online,
        lastMessage: RoomMessageBrief(
          content: 'Has anyone tried the new feature?',
          timestamp: now.subtract(const Duration(minutes: 5)),
          senderName: 'Alice',
        ),
        unreadCount: 3,
        unreadMentionsCount: 1,
      ),
      RoomSummary(
        id: '2',
        name: 'Project Alpha Team',
        isPinned: true,
        presenceState: PresenceState.offline,
        lastMessage: RoomMessageBrief(
          content: 'The deadline is next Friday, please review the docs',
          timestamp: now.subtract(const Duration(minutes: 15)),
          senderName: 'Bob',
        ),
        unreadCount: 12,
      ),
      RoomSummary(
        id: '3',
        name: 'Random',
        isEncrypted: true,
        presenceState: PresenceState.unknown,
        lastMessage: RoomMessageBrief(
          content: 'Check out this funny cat video!',
          timestamp: now.subtract(const Duration(hours: 1)),
          senderName: 'Charlie',
        ),
        unreadCount: 150,
        unreadMentionsCount: 2,
      ),
      RoomSummary(
        id: '4',
        name: 'Design Team',
        presenceState: PresenceState.online,
        lastMessage: RoomMessageBrief(
          content: 'I updated the Figma file with new mockups',
          timestamp: now.subtract(const Duration(hours: 3)),
          senderName: 'Diana',
        ),
      ),
      RoomSummary(
        id: '5',
        name: 'Engineering',
        isEncrypted: true,
        presenceState: PresenceState.offline,
        lastMessage: RoomMessageBrief(
          content: 'Build passed on CI',
          timestamp: now.subtract(const Duration(hours: 5)),
          senderName: 'Eve',
        ),
        unreadCount: 5,
      ),
      RoomSummary(
        id: '6',
        name: 'Marketing Updates',
        presenceState: PresenceState.unknown,
        lastMessage: RoomMessageBrief(
          content: 'New campaign launched successfully!',
          timestamp: now.subtract(const Duration(days: 1)),
          senderName: 'Frank',
        ),
      ),
      RoomSummary(
        id: '7',
        name: 'HR Announcements',
        isPinned: false,
        presenceState: PresenceState.online,
        lastMessage: RoomMessageBrief(
          content: 'Office will be closed next Monday',
          timestamp: now.subtract(const Duration(days: 2)),
          senderName: 'Grace',
        ),
        unreadCount: 1,
      ),
      RoomSummary(
        id: '8',
        name: 'A Very Long Chat Name That Should Be Truncated With Ellipsis',
        isEncrypted: true,
        presenceState: PresenceState.offline,
        lastMessage: RoomMessageBrief(
          content:
              'This is a very long message content that should be truncated when displayed in the chat list tile',
          timestamp: now.subtract(const Duration(days: 3)),
          senderName: 'Henry',
        ),
        unreadCount: 99,
        unreadMentionsCount: 5,
      ),
      RoomSummary(
        id: '9',
        name: 'Empty Chat',
        presenceState: PresenceState.unknown,
      ),
      RoomSummary(
        id: '10',
        name: 'Archived Project',
        presenceState: PresenceState.offline,
        lastMessage: RoomMessageBrief(
          content: 'This project has been completed',
          timestamp: now.subtract(const Duration(days: 30)),
          senderName: 'Ivy',
        ),
      ),
    ];
  }
}
