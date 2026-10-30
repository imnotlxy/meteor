import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

/// Keeps the keyboard-highlighted item of a scrolling list on screen.
///
/// Give the highlighted item [itemKey] and call [reveal] whenever the
/// highlight moves. Lazy lists may not have built the item yet, so this
/// jumps to its estimated offset first and lets [Scrollable.ensureVisible]
/// finish once the item exists.
class HighlightedItemRevealer {
  static const int _maxJumps = 6;

  final ScrollController controller;
  final GlobalKey itemKey = GlobalKey();
  int _generation = 0;

  HighlightedItemRevealer(this.controller);

  /// Scrolls the item at [index] of [itemCount] just far enough to be fully
  /// visible, from whichever side of the viewport it is on.
  void reveal({required int index, required int itemCount}) {
    _revealAfterLayout(
      index: index,
      itemCount: itemCount,
      generation: ++_generation,
    );
  }

  /// Scrolls back to the top, as the highlight does when the results change,
  /// and abandons any reveal still in progress.
  void resetToTop() {
    _generation++;
    if (controller.hasClients) {
      controller.jumpTo(controller.position.minScrollExtent);
    }
  }

  void dispose() => _generation++;

  Future<void> _revealAfterLayout({
    required int index,
    required int itemCount,
    required int generation,
  }) async {
    for (var jump = 0; jump <= _maxJumps; jump++) {
      await SchedulerBinding.instance.endOfFrame;
      if (generation != _generation || !controller.hasClients) {
        return;
      }
      final item = itemKey.currentContext;
      if (item != null && item.mounted) {
        await _scrollFullyIntoView(item);
        return;
      }
      // Extents of unbuilt items are extrapolated from the built ones, so
      // the estimate improves with every jump as more items get measured.
      final position = controller.position;
      final fraction = itemCount <= 1 ? 0.0 : index / (itemCount - 1);
      controller.jumpTo(
        position.minScrollExtent +
            (position.maxScrollExtent - position.minScrollExtent) * fraction,
      );
    }
  }

  // The user may have scrolled with the mouse since the last key press, so
  // the item can be on either side of the viewport whichever way the
  // highlight moved. Each policy only scrolls when the item is past its own
  // edge, so at most one of them moves the list; the start edge goes last so
  // an item taller than the viewport shows its top.
  static Future<void> _scrollFullyIntoView(BuildContext item) async {
    await Scrollable.ensureVisible(
      item,
      alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
    );
    if (!item.mounted) return;
    await Scrollable.ensureVisible(
      item,
      alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
    );
  }
}
