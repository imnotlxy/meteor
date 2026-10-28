import 'package:flutter/foundation.dart';
import 'package:meteor/models/chat_message.dart';

/// Selection state of the chat room's multi-select mode.
///
/// Messages are keyed by [ChatMessage.id], which survives the local echo to
/// remote echo swap, and the stored objects are refreshed on every timeline
/// update so the bulk actions see current permissions.
class MessageSelectionController extends ChangeNotifier {
  final Map<String, ChatMessage> _selected = {};
  bool _isActive = false;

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
    notifyListeners();
  }

  void clear() {
    if (!_isActive && _selected.isEmpty) return;
    _isActive = false;
    _selected.clear();
    notifyListeners();
  }

  /// Drops messages that left the timeline or became unselectable (e.g.
  /// redacted into a system event) and picks up their latest state.
  void syncWith(List<ChatMessage> timeline) {
    if (_selected.isEmpty) return;
    var changed = false;
    final byId = {for (final message in timeline) message.id: message};
    for (final id in _selected.keys.toList()) {
      final current = byId[id];
      if (current == null || !isSelectable(current)) {
        _selected.remove(id);
        changed = true;
      } else if (!identical(current, _selected[id])) {
        _selected[id] = current;
        changed = true;
      }
    }
    if (_selected.isEmpty) {
      _isActive = false;
    }
    if (changed) {
      notifyListeners();
    }
  }

  /// The selected messages in [timeline] order, which is chronological.
  List<ChatMessage> selectedIn(List<ChatMessage> timeline) =>
      timeline.where((message) => isSelected(message.id)).toList();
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
