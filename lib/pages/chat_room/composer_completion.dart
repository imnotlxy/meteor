import 'package:flutter/foundation.dart';

/// The state of one kind of suggestion list above the composer, such as the
/// members of an @mention, the emoji of a `:shortcode` or the slash
/// commands: what is being typed ([query]), what it suggests, which
/// suggestion the keyboard highlights, and the query Esc closed the list
/// for, which keeps it closed until the query changes.
///
/// It holds no widget state; the composer calls `setState` around the
/// methods that return true.
class ComposerCompletion<Q extends Object, S> {
  ComposerCompletion(this._suggest);

  final List<S> Function(Q query) _suggest;

  Q? _query;
  List<S> _suggestions = const [];
  int _highlightedIndex = 0;
  Q? _dismissed;

  Q? get query => _query;
  List<S> get suggestions => _suggestions;
  int get highlightedIndex => _highlightedIndex;
  bool get isShown => _suggestions.isNotEmpty;

  /// Follows the text to [query], unless Esc closed the list for it; any
  /// other query ends that. Returns whether the list changed.
  bool update(Q? query) {
    if (query != null && query == _dismissed) {
      return false;
    }
    _dismissed = null;
    return _show(query);
  }

  /// Hides the list without ending an Esc, as while an IME still composes
  /// the query. Returns whether the list changed.
  bool hide() => _show(null);

  /// Suggests again for the same query, as when what it draws from changed.
  /// Returns whether the list changed.
  bool refresh() {
    final query = _query;
    if (query == null) {
      return false;
    }
    final suggestions = _suggest(query);
    if (listEquals(suggestions, _suggestions)) {
      return false;
    }
    _suggestions = suggestions;
    _highlightedIndex = 0;
    return true;
  }

  /// Closes the list until the query changes. Returns whether it was open.
  bool dismiss() {
    final query = _query;
    if (query == null) {
      return false;
    }
    _show(null);
    _dismissed = query;
    return true;
  }

  /// Moves the highlight by [delta], wrapping around. Returns whether there
  /// was anything to highlight.
  bool moveHighlight(int delta) {
    final count = _suggestions.length;
    if (count == 0) {
      return false;
    }
    _highlightedIndex = (_highlightedIndex + delta) % count;
    return true;
  }

  S? get highlighted => _suggestions.isEmpty
      ? null
      : _suggestions[_highlightedIndex.clamp(0, _suggestions.length - 1)];

  bool _show(Q? query) {
    if (query == _query) {
      return false;
    }
    _query = query;
    _suggestions = query == null ? const [] : _suggest(query);
    _highlightedIndex = 0;
    return true;
  }
}
