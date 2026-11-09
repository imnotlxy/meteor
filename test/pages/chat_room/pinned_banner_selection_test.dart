import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/chat_room/pinned/pinned_messages_page.dart';

void main() {
  group('PinnedBannerSelection', () {
    test('starts at the newest pin and labels its position', () {
      final selection = PinnedBannerSelection.initial(['c', 'b', 'a']);

      expect(selection.selectedEventId, 'c');
      expect(selection.position, 1);
      expect(selection.eventIds, hasLength(3));
    });

    test('cycles towards older pins and wraps around', () {
      var selection = PinnedBannerSelection.initial(['b', 'a']);

      selection = selection.next();
      expect(selection.selectedEventId, 'a');
      expect(selection.position, 2);
      expect(selection.eventIds, hasLength(2));

      selection = selection.next();
      expect(selection.selectedEventId, 'b');
    });

    test('selects the first pin of an initially empty selection', () {
      final selection = PinnedBannerSelection.empty.update(['b', 'a']);

      expect(selection.selectedEventId, 'b');
    });

    test('selects a newly pinned message', () {
      final selection = PinnedBannerSelection.initial(['b', 'a'])
          .next()
          .update(['c', 'b', 'a']);

      expect(selection.selectedEventId, 'c');
      expect(selection.position, 1);
      expect(selection.eventIds, hasLength(3));
    });

    test('keeps the selected pin when others are unpinned', () {
      final selection = PinnedBannerSelection.initial(['c', 'b', 'a'])
          .next()
          .update(['b', 'a']);

      expect(selection.selectedEventId, 'b');
      expect(selection.position, 1);
      expect(selection.eventIds, hasLength(2));
    });

    test('stays in place when the selected pin is unpinned', () {
      final selection = PinnedBannerSelection.initial(['c', 'b', 'a'])
          .next()
          .update(['c', 'a']);

      expect(selection.selectedEventId, 'a');
    });

    test('clamps to the last pin when the oldest selected pin goes away', () {
      final selection = PinnedBannerSelection.initial(['b', 'a'])
          .next()
          .update(['b']);

      expect(selection.selectedEventId, 'b');
      expect(selection.position, 1);
      expect(selection.eventIds, hasLength(1));
    });

    test('becomes empty when every pin is removed', () {
      final selection = PinnedBannerSelection.initial(['a']).update([]);

      expect(selection.isEmpty, isTrue);
      expect(selection.selectedEventId, isNull);
    });

    test('select clamps out-of-range indices', () {
      final selection = PinnedBannerSelection.initial(['b', 'a']).select(5);

      expect(selection.selectedEventId, 'a');
    });
  });
}
