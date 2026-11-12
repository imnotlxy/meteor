import 'package:flutter/foundation.dart';
import 'package:meteor/models/chat_message.dart';

/// Selection state of the chat room's multi-select mode.
///
/// Messages are keyed by [ChatMessage.id], which survives the local echo to
/// remote echo swap, and the stored objects are refreshed on every timeline
/// update so the bulk actions see current permissions.
///
/// A range of consecutive messages is selected from an anchor: the message
/// that was last picked alone, or the one a drag over the rows began on.
/// What was selected when the anchor was set is kept, so that a range can
/// shrink again and gives back the messages it no longer covers as they were.
class MessageSelectionController extends ChangeNotifier {
  Map<String, ChatMessage> _selected = {};
  bool _isActive = false;
  _RangeAnchor? _anchor;
  String? _rangeEndId;

  /// The messages the range covers, from its anchor to its end, so that one
  /// of them can stand in for an end that leaves the timeline.
  List<String> _rangeIds = const [];
  bool _isDragging = false;

  bool get isActive => _isActive;

  int get count => _selected.length;

  Iterable<ChatMessage> get selectedMessages => _selected.values;

  bool isSelected(String messageId) => _selected.containsKey(messageId);

  /// System events and unsent local echoes have nothing to forward or delete.
  static bool isSelectable(ChatMessage message) =>
      !message.isSystem && message.eventId != null;

  bool get canForwardAll =>
      _selected.isNotEmpty && _selected.values.every((m) => m.canForward);

  bool get canDeleteAll =>
      _selected.isNotEmpty && _selected.values.every((m) => m.canDelete);

  bool get hasText => _selected.values.any((m) => m.body.trim().isNotEmpty);

  void start(ChatMessage message) {
    if (!isSelectable(message)) return;
    _isActive = true;
    _selected
      ..clear()
      ..[message.id] = message;
    _anchorAt(message, selects: true);
    notifyListeners();
  }

  /// Deselecting the last message leaves selection mode, as there would be
  /// nothing left for the contextual actions to act on.
  void toggle(ChatMessage message) {
    if (!_isActive || !isSelectable(message)) return;
    if (_selected.remove(message.id) == null) {
      _selected[message.id] = message;
    } else if (_selected.isEmpty) {
      _isActive = false;
    }
    if (_isActive) {
      _anchorAt(message, selects: true);
    } else {
      _forgetRange();
    }
    notifyListeners();
  }

  /// The message a range was last extended to, or else its anchor.
  String? get rangeEndId => _rangeEndId ?? _anchor?.messageId;

  /// Begins a drag over the rows at [message], which selects the messages it
  /// passes when that one was not selected, and deselects them when it was.
  /// Until [endDrag] the mode stays even with nothing selected, so that the
  /// drag can go on.
  void startDrag(ChatMessage message) {
    if (!_isActive || !isSelectable(message)) return;
    _isDragging = true;
    final selects = !isSelected(message.id);
    _anchorAt(message, selects: selects);
    if (selects) {
      _selected[message.id] = message;
    } else {
      _selected.remove(message.id);
    }
    notifyListeners();
  }

  bool get isDragging => _isDragging;

  void endDrag() {
    if (!_isDragging) return;
    _isDragging = false;
    if (_selected.isEmpty) {
      _isActive = false;
      _forgetRange();
      notifyListeners();
      return;
    }
    // A range picked afterwards starts where the drag ended and selects,
    // whatever the drag did.
    final endId = rangeEndId;
    if (endId != null) {
      _anchor = _RangeAnchor(
        messageId: endId,
        selects: true,
        selectedBefore: {..._selected},
      );
      _rangeEndId = null;
      _rangeIds = [endId];
    }
  }

  /// Makes the range reach from the anchor to [target], both of which are
  /// looked up in [timeline]. Returns whether that changed the selection.
  bool extendRangeTo(ChatMessage target, List<ChatMessage> timeline) {
    final anchor = _anchor;
    if (!_isActive) return false;
    final anchorIndex = timeline.indexWhere((m) => m.id == anchor?.messageId);
    final targetIndex = timeline.indexWhere((m) => m.id == target.id);
    if (targetIndex < 0) return false;
    if (anchorIndex < 0) {
      // The anchor left the timeline, so the range begins anew here, and
      // goes on doing what it did: a drag that deselects stays one.
      if (!isSelectable(target)) return false;
      final selects = anchor?.selects ?? true;
      final wasSelected = isSelected(target.id);
      if (selects) {
        _selected[target.id] = target;
      } else {
        _selected.remove(target.id);
      }
      _anchorAt(target, selects: selects);
      if (wasSelected == selects) return false;
      notifyListeners();
      return true;
    }
    _rangeEndId = target.id;
    final step = anchorIndex <= targetIndex ? 1 : -1;
    _rangeIds = [
      for (var i = anchorIndex; i != targetIndex + step; i += step)
        timeline[i].id,
    ];

    final selected = {...anchor!.selectedBefore};
    final first = anchorIndex < targetIndex ? anchorIndex : targetIndex;
    final last = anchorIndex < targetIndex ? targetIndex : anchorIndex;
    for (final message in timeline.getRange(first, last + 1)) {
      if (!isSelectable(message)) continue;
      if (anchor.selects) {
        selected[message.id] = message;
      } else {
        selected.remove(message.id);
      }
    }
    if (selected.length == _selected.length &&
        selected.keys.every(_selected.containsKey)) {
      return false;
    }
    _selected = selected;
    if (_selected.isEmpty && !_isDragging) {
      _isActive = false;
      _forgetRange();
    }
    notifyListeners();
    return true;
  }

  void _anchorAt(ChatMessage message, {required bool selects}) {
    _anchor = _RangeAnchor(
      messageId: message.id,
      selects: selects,
      selectedBefore: {..._selected}..remove(message.id),
    );
    _rangeEndId = null;
    _rangeIds = [message.id];
  }

  void _forgetRange() {
    _anchor = null;
    _rangeEndId = null;
    _rangeIds = const [];
    _isDragging = false;
  }

  void clear() {
    if (!_isActive && _selected.isEmpty) return;
    _isActive = false;
    _selected.clear();
    _forgetRange();
    notifyListeners();
  }

  /// Drops messages that left the timeline or became unselectable (e.g.
  /// redacted into a system event) and picks up their latest state.
  void syncWith(List<ChatMessage> timeline) {
    final selectedBefore = _anchor?.selectedBefore;
    if (_selected.isEmpty && (selectedBefore?.isEmpty ?? true)) return;
    final byId = {for (final message in timeline) message.id: message};
    final changed = _refresh(_selected, byId);
    _repairRange(timeline, byId);
    if (selectedBefore != null) {
      _refresh(selectedBefore, byId);
    }
    if (_selected.isEmpty && !_isDragging && _isActive) {
      _isActive = false;
      _forgetRange();
    }
    if (changed) {
      notifyListeners();
    }
  }

  /// Moves an anchor or an end that left the timeline to the message of the
  /// range that is nearest to it and still there, so that the range can go
  /// on from it. With none of them left, a range that is not being dragged
  /// is anchored at the latest selected message.
  void _repairRange(
    List<ChatMessage> timeline,
    Map<String, ChatMessage> timelineById,
  ) {
    final anchor = _anchor;
    if (anchor == null) return;
    final remaining = _rangeIds.where(timelineById.containsKey).toList();
    if (remaining.length == _rangeIds.length) return;
    if (remaining.isEmpty) {
      // A drag keeps its anchor, as [extendRangeTo] takes from it whether
      // the next range selects.
      if (_isDragging) return;
      for (final message in timeline.reversed) {
        if (isSelected(message.id)) {
          _anchorAt(message, selects: true);
          break;
        }
      }
      return;
    }
    if (remaining.first != anchor.messageId) {
      _anchor = _RangeAnchor(
        messageId: remaining.first,
        selects: anchor.selects,
        selectedBefore: anchor.selectedBefore,
      );
    }
    _rangeEndId = remaining.length > 1 && _rangeEndId != null
        ? remaining.last
        : null;
    _rangeIds = remaining;
  }

  static bool _refresh(
    Map<String, ChatMessage> messages,
    Map<String, ChatMessage> timelineById,
  ) {
    var changed = false;
    for (final id in messages.keys.toList()) {
      final current = timelineById[id];
      if (current == null || !isSelectable(current)) {
        messages.remove(id);
        changed = true;
      } else if (!identical(current, messages[id])) {
        messages[id] = current;
        changed = true;
      }
    }
    return changed;
  }

  /// The selected messages in [timeline] order, which is chronological.
  List<ChatMessage> selectedIn(List<ChatMessage> timeline) =>
      timeline.where((message) => isSelected(message.id)).toList();
}

class _RangeAnchor {
  final String messageId;

  /// Whether the range selects the messages it covers, or deselects them.
  final bool selects;

  /// The selection without the range, which the messages outside of it keep.
  final Map<String, ChatMessage> selectedBefore;

  const _RangeAnchor({
    required this.messageId,
    required this.selects,
    required this.selectedBefore,
  });
}

/// Text copied for a multi-message selection: a lone message is copied as is,
/// several are prefixed with their sender so the excerpt stays readable.
String selectionClipboardText(List<ChatMessage> messages) {
  final withText = messages.where((m) => m.body.trim().isNotEmpty).toList();
  if (withText.length == 1) {
    return withText.single.body;
  }
  return withText.map((m) => '${m.senderName}: ${m.body}').join('\n');
}

/// Runs [action] for every item with at most [concurrency] in flight and
/// returns how many of them threw.
Future<int> countFailures<T>(
  Iterable<T> items,
  Future<void> Function(T item) action, {
  int concurrency = 4,
}) async {
  final iterator = items.iterator;
  var failures = 0;

  Future<void> worker() async {
    while (iterator.moveNext()) {
      final item = iterator.current;
      try {
        await action(item);
      } catch (_) {
        failures++;
      }
    }
  }

  await Future.wait([for (var i = 0; i < concurrency; i++) worker()]);
  return failures;
}
