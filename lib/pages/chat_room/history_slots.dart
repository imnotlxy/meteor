/// What occupies a slot of the chat history viewport.
enum HistorySlotKind { bottomPadding, typing, message, pagination, topPadding }

/// Where each row of the chat history sits in its viewport, which lays the
/// rows out from the newest end upwards: the bottom padding, the typing
/// indicator, the messages from the newest to the oldest, the pagination
/// status and the top padding.
///
/// Message indices count in timeline order, oldest first, like the list of
/// messages the history shows.
class HistorySlots {
  static const int bottomPadding = 0;
  static const int typing = 1;

  /// The slot of the newest message, and the number of slots before it,
  /// which stay where they are when older history loads.
  static const int newestMessage = 2;

  final int messageCount;

  const HistorySlots(this.messageCount);

  int get pagination => newestMessage + messageCount;

  int get topPadding => pagination + 1;

  int get count => topPadding + 1;

  HistorySlotKind kindOf(int slot) => switch (slot) {
    bottomPadding => HistorySlotKind.bottomPadding,
    typing => HistorySlotKind.typing,
    _ when slot == pagination => HistorySlotKind.pagination,
    _ when slot == topPadding => HistorySlotKind.topPadding,
    _ => HistorySlotKind.message,
  };

  int slotOfMessage(int messageIndex) =>
      newestMessage + messageCount - 1 - messageIndex;

  /// The index of the message in [slot], or null when it holds none.
  int? messageIndexAt(int slot) {
    final messageIndex = newestMessage + messageCount - 1 - slot;
    return messageIndex >= 0 && messageIndex < messageCount
        ? messageIndex
        : null;
  }
}
