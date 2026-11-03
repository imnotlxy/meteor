import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/chat_room/history_slots.dart';

void main() {
  group('HistorySlots', () {
    test('lay out the rows from the newest end upwards', () {
      const slots = HistorySlots(3);

      expect(
        [for (var slot = 0; slot < slots.count; slot++) slots.kindOf(slot)],
        [
          HistorySlotKind.bottomPadding,
          HistorySlotKind.typing,
          HistorySlotKind.message,
          HistorySlotKind.message,
          HistorySlotKind.message,
          HistorySlotKind.pagination,
          HistorySlotKind.topPadding,
        ],
      );
      expect(slots.pagination, 5);
      expect(slots.topPadding, 6);
      expect(slots.count, 7);
    });

    test('put the newest message right above the typing indicator', () {
      const slots = HistorySlots(3);

      expect(slots.slotOfMessage(2), HistorySlots.newestMessage);
      expect(slots.slotOfMessage(0), slots.pagination - 1);
    });

    test('map message slots back to the messages they hold', () {
      const slots = HistorySlots(3);

      for (var messageIndex = 0; messageIndex < 3; messageIndex++) {
        expect(
          slots.messageIndexAt(slots.slotOfMessage(messageIndex)),
          messageIndex,
        );
      }
      expect(slots.messageIndexAt(HistorySlots.bottomPadding), isNull);
      expect(slots.messageIndexAt(HistorySlots.typing), isNull);
      expect(slots.messageIndexAt(slots.pagination), isNull);
      expect(slots.messageIndexAt(slots.topPadding), isNull);
    });

    test('keep the status and padding rows of an empty history', () {
      const slots = HistorySlots(0);

      expect(slots.count, 4);
      expect(slots.kindOf(2), HistorySlotKind.pagination);
      expect(slots.kindOf(3), HistorySlotKind.topPadding);
      expect(slots.messageIndexAt(HistorySlots.newestMessage), isNull);
    });
  });
}
