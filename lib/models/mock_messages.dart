import 'package:meteor/models/chat_message.dart';

/// Provides mock chat message data for UI prototyping.
class MockMessages {
  static const String currentUserId = 'me';
  static const String currentUserName = 'Me';

  static List<ChatMessage> generateMockMessages() {
    final now = DateTime.now();
    return [
      ChatMessage(
        id: 'm1',
        senderId: 'alice',
        senderName: 'Alice',
        body: 'Hey everyone! How\'s the project going?',
        timestamp: now.subtract(const Duration(minutes: 60)),
      ),
      ChatMessage(
        id: 'm2',
        senderId: 'bob',
        senderName: 'Bob',
        body: 'Pretty good! I just finished the new dashboard layout.',
        timestamp: now.subtract(const Duration(minutes: 58)),
      ),
      ChatMessage(
        id: 'm3',
        senderId: 'bob',
        senderName: 'Bob',
        body: 'Still need to hook up the API though.',
        timestamp: now.subtract(const Duration(minutes: 57)),
      ),
      ChatMessage(
        id: 'm4',
        senderId: 'alice',
        senderName: 'Alice',
        body: 'Nice work! Let me know if you need help with the endpoints.',
        timestamp: now.subtract(const Duration(minutes: 55)),
      ),
      ChatMessage(
        id: 'm5',
        senderId: currentUserId,
        senderName: currentUserName,
        body: 'I can help with that! I just wrapped up the auth module.',
        timestamp: now.subtract(const Duration(minutes: 50)),
        isMe: true,
      ),
      ChatMessage(
        id: 'm6',
        senderId: currentUserId,
        senderName: currentUserName,
        body: 'The token refresh logic was tricky but it\'s working now.',
        timestamp: now.subtract(const Duration(minutes: 49)),
        isMe: true,
      ),
      ChatMessage(
        id: 'm7',
        senderId: 'charlie',
        senderName: 'Charlie',
        body: 'Great progress team! 🎉',
        timestamp: now.subtract(const Duration(minutes: 45)),
      ),
      ChatMessage(
        id: 'm8',
        senderId: 'alice',
        senderName: 'Alice',
        body:
            'By the way, the design team shared updated mockups. They look really clean.',
        timestamp: now.subtract(const Duration(minutes: 40)),
      ),
      ChatMessage(
        id: 'm9',
        senderId: 'bob',
        senderName: 'Bob',
        body: 'Oh awesome, I\'ll check those out right away.',
        timestamp: now.subtract(const Duration(minutes: 38)),
      ),
      ChatMessage(
        id: 'm10',
        senderId: currentUserId,
        senderName: currentUserName,
        body: 'Same here. Are they in the shared Figma?',
        timestamp: now.subtract(const Duration(minutes: 35)),
        isMe: true,
      ),
      ChatMessage(
        id: 'm11',
        senderId: 'alice',
        senderName: 'Alice',
        body: 'Yes, I just updated the link in the project channel.',
        timestamp: now.subtract(const Duration(minutes: 33)),
      ),
      ChatMessage(
        id: 'm12',
        senderId: 'charlie',
        senderName: 'Charlie',
        body: 'Should we schedule a sync for tomorrow morning?',
        timestamp: now.subtract(const Duration(minutes: 30)),
      ),
      ChatMessage(
        id: 'm13',
        senderId: 'charlie',
        senderName: 'Charlie',
        body: 'I think it would help to align on priorities before the sprint ends.',
        timestamp: now.subtract(const Duration(minutes: 29)),
      ),
      ChatMessage(
        id: 'm14',
        senderId: 'bob',
        senderName: 'Bob',
        body: 'Works for me! 10am?',
        timestamp: now.subtract(const Duration(minutes: 25)),
      ),
      ChatMessage(
        id: 'm15',
        senderId: currentUserId,
        senderName: currentUserName,
        body: '10am sounds good 👍',
        timestamp: now.subtract(const Duration(minutes: 20)),
        isMe: true,
      ),
      ChatMessage(
        id: 'm16',
        senderId: 'alice',
        senderName: 'Alice',
        body: 'Perfect, I\'ll send out a calendar invite.',
        timestamp: now.subtract(const Duration(minutes: 15)),
      ),
    ];
  }

  /// Mock typing users, toggled by [showTypingIndicator].
  static bool showTypingIndicator = true;

  static List<String> get typingUsers =>
      showTypingIndicator ? const ['Alice'] : const [];
}
