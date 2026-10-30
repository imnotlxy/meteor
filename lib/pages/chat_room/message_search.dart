import 'dart:async';

import 'package:flutter/services.dart';
import 'package:intl/intl.dart' show DateFormat, NumberFormat;
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/highlighted_item_reveal.dart';

typedef MessageSearchLoader = Future<MessageSearchPage> Function({
  required String roomId,
  required String query,
  String? anchorMessageId,
  required int limit,
  required int searchBackwardsLimit,
});

/// Provides full-screen message search for a single Matrix room. Pops the
/// chosen result.
///
/// Works from the keyboard alone: the query field takes focus on open, ↑/↓
/// move through the results, Enter opens one and Esc closes the page.
class RoomMessageSearchPage extends StatefulWidget {
  final String roomId;

  /// Replaceable so widget tests can run without Rust.
  final MessageSearchLoader searchMessages;

  const RoomMessageSearchPage({
    super.key,
    required this.roomId,
    this.searchMessages = Hub.searchMessages,
  });

  @override
  State<RoomMessageSearchPage> createState() => _RoomMessageSearchPageState();
}

class _RoomMessageSearchPageState extends State<RoomMessageSearchPage> {
  static const int _pageSize = 25;
  static const Duration _debounceDuration = Duration(milliseconds: 250);
  static const double _loadMoreExtentThreshold = 280;
  static const List<int> _searchBackwardsLimitOptions = [
    100,
    500,
    1000,
    2500,
    5000,
  ];

  final TextEditingController _searchController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  late final HighlightedItemRevealer _highlightReveal = HighlightedItemRevealer(
    _scrollController,
  );

  List<ChatMessage> _results = const [];
  int? _highlightedIndex;
  Timer? _debounce;
  String _query = '';
  String? _error;
  bool _isSearching = false;
  bool _isLoadingMore = false;
  bool _reachedStart = true;
  int _searchBackwardsLimit = 500;
  int _nextRequestId = 1;
  int? _activeRequestId;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_loadMoreIfNearBottom);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _highlightReveal.dispose();
    _cancelInFlightSearch();
    _scrollController.removeListener(_loadMoreIfNearBottom);
    _scrollController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  /// The native search keeps backfilling history until it finishes, so stop
  /// it once its result can no longer be shown.
  void _cancelInFlightSearch() {
    if (_activeRequestId != null) {
      Hub.cancelMessageSearch(widget.roomId).ignore();
    }
  }

  void _onQueryChanged(String value) {
    final query = value.trim();
    _debounce?.cancel();
    _highlightedIndex = null;
    _highlightReveal.resetToTop();
    _cancelInFlightSearch();

    if (query.isEmpty) {
      setState(() {
        _query = '';
        _error = null;
        _results = const [];
        _isSearching = false;
        _isLoadingMore = false;
        _reachedStart = true;
        _activeRequestId = null;
      });
      return;
    }

    setState(() {
      _query = query;
      _error = null;
      _results = const [];
      _isSearching = true;
      _isLoadingMore = false;
      _reachedStart = false;
      _activeRequestId = null;
    });
    _debounce = Timer(
      _debounceDuration,
      () => _sendSearch(anchorMessageId: null),
    );
  }

  void _submitSearch() {
    final query = _searchController.text.trim();
    if (query.isEmpty) {
      return;
    }

    _debounce?.cancel();
    setState(() {
      _query = query;
      _error = null;
      _results = const [];
      _isSearching = true;
      _isLoadingMore = false;
      _reachedStart = false;
    });
    _sendSearch(anchorMessageId: null);
  }

  void _clearQuery() {
    _searchController.clear();
    _debounce?.cancel();
    _cancelInFlightSearch();
    setState(() {
      _query = '';
      _error = null;
      _results = const [];
      _isSearching = false;
      _isLoadingMore = false;
      _reachedStart = true;
      _activeRequestId = null;
    });
  }

  void _setSearchBackwardsLimit(int value) {
    if (value == _searchBackwardsLimit) {
      return;
    }

    _debounce?.cancel();
    setState(() {
      _searchBackwardsLimit = value;
      _error = null;
      _results = const [];
      _isLoadingMore = false;
      _reachedStart = _query.isEmpty;
      _activeRequestId = null;
      _isSearching = _query.isNotEmpty;
    });
    if (_query.isNotEmpty) {
      _sendSearch(anchorMessageId: null);
    }
  }

  void _retry() {
    if (_query.isEmpty) {
      return;
    }

    setState(() {
      _error = null;
      if (_results.isEmpty) {
        _isSearching = true;
      } else {
        _isLoadingMore = true;
      }
    });
    _sendSearch(anchorMessageId: _results.isEmpty ? null : _results.last.id);
  }

  void _loadMoreIfNearBottom() {
    if (!_scrollController.hasClients ||
        _isSearching ||
        _isLoadingMore ||
        _reachedStart ||
        _query.isEmpty) {
      return;
    }

    final remaining =
        _scrollController.position.maxScrollExtent - _scrollController.offset;
    if (remaining > _loadMoreExtentThreshold) {
      return;
    }

    setState(() {
      _error = null;
      _isLoadingMore = true;
    });
    _sendSearch(anchorMessageId: _results.isEmpty ? null : _results.last.id);
  }

  Future<void> _sendSearch({required String? anchorMessageId}) async {
    final query = _searchController.text.trim();
    if (query.isEmpty) {
      return;
    }

    final requestId = _nextRequestId++;
    _activeRequestId = requestId;
    MessageSearchPage? page;
    HubException? error;
    try {
      page = await widget.searchMessages(
        roomId: widget.roomId,
        query: query,
        anchorMessageId: anchorMessageId,
        limit: _pageSize,
        searchBackwardsLimit: _searchBackwardsLimit,
      );
    } on HubException catch (exception) {
      error = exception;
    }
    // A newer query superseded this one while it was in flight.
    if (!mounted || requestId != _activeRequestId) {
      return;
    }

    setState(() {
      _activeRequestId = null;
      _isSearching = false;
      _isLoadingMore = false;

      if (page == null) {
        _error = error == null
            ? context.l10n.messageSearchFailed
            : hubErrorMessage(
                context.l10n,
                context.l10n.messageSearchFailed,
                error,
              );
        return;
      }

      _error = null;
      _reachedStart = page.reachedStart;
      if (anchorMessageId == null) {
        _results = page.messages;
        _highlightedIndex = null;
        return;
      }

      final existingIds = _results.map((message) => message.id).toSet();
      _results = [
        ..._results,
        ...page.messages.where((message) => !existingIds.contains(message.id)),
      ];
    });
  }

  void _moveHighlight(int delta) {
    if (_results.isEmpty) {
      return;
    }
    final previous = _highlightedIndex;
    final next = previous == null
        ? (delta > 0 ? 0 : _results.length - 1)
        : (previous + delta).clamp(0, _results.length - 1);
    setState(() => _highlightedIndex = next);
    _highlightReveal.reveal(index: next, itemCount: _results.length);
  }

  KeyEventResult _handleQueryKey(FocusNode node, KeyEvent event) {
    if (_searchController.value.isImeComposing) {
      return KeyEventResult.skipRemainingHandlers;
    }
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown) {
      _moveHighlight(1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      _moveHighlight(-1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter &&
        event is KeyDownEvent &&
        _openHighlightedResult()) {
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  bool _openHighlightedResult() {
    final highlightedIndex = _highlightedIndex;
    if (highlightedIndex == null || highlightedIndex >= _results.length) {
      return false;
    }
    Navigator.of(context).pop(_results[highlightedIndex]);
    return true;
  }

  void _onQuerySubmitted() {
    if (!_openHighlightedResult()) {
      _submitSearch();
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final chatFontScale = AppSettingsScope.of(context).chatFontScale;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).maybePop(),
      },
      child: _buildScaffold(colorScheme, chatFontScale),
    );
  }

  Widget _buildScaffold(ColorScheme colorScheme, double chatFontScale) {
    return Scaffold(
      backgroundColor: colorScheme.surface,
      appBar: AppBar(title: Text(context.l10n.messageSearchTitle)),
      body: Column(
        children: [
          Focus(
            canRequestFocus: false,
            skipTraversal: true,
            onKeyEvent: _handleQueryKey,
            child: _SearchBar(
              controller: _searchController,
              hasQuery: _query.isNotEmpty,
              chatFontScale: chatFontScale,
              onChanged: _onQueryChanged,
              onSubmitted: _onQuerySubmitted,
              onClear: _clearQuery,
            ),
          ),
          _SearchOptionsBar(
            selectedLimit: _searchBackwardsLimit,
            options: _searchBackwardsLimitOptions,
            onSelected: _setSearchBackwardsLimit,
          ),
          Expanded(
            child: _SearchBody(
              roomId: widget.roomId,
              query: _query,
              results: _results,
              error: _error,
              isSearching: _isSearching,
              isLoadingMore: _isLoadingMore,
              reachedStart: _reachedStart,
              chatFontScale: chatFontScale,
              scrollController: _scrollController,
              highlightedIndex: _highlightedIndex,
              highlightedResultKey: _highlightReveal.itemKey,
              onRetry: _retry,
              onOpenResult: (message) => Navigator.of(context).pop(message),
            ),
          ),
        ],
      ),
    );
  }
}

class _SearchBar extends StatelessWidget {
  final TextEditingController controller;
  final bool hasQuery;
  final double chatFontScale;
  final ValueChanged<String> onChanged;
  final VoidCallback onSubmitted;
  final VoidCallback onClear;

  const _SearchBar({
    required this.controller,
    required this.hasQuery,
    required this.chatFontScale,
    required this.onChanged,
    required this.onSubmitted,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    return SearchBar(
      controller: controller,
      hintText: context.l10n.messageSearchTitle,
      onChanged: onChanged,
      onSubmitted: (_) => onSubmitted(),
      autoFocus: true,
      leading: const Icon(Icons.search),
      trailing: [
        IconButton(
          icon: Icon(Icons.close),
          tooltip: context.l10n.messageSearchClear,
          onPressed: onClear,
        ),
      ],
    );
  }
}

class _SearchOptionsBar extends StatelessWidget {
  final int selectedLimit;
  final List<int> options;
  final ValueChanged<int> onSelected;

  const _SearchOptionsBar({
    required this.selectedLimit,
    required this.options,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;

    return Material(
      color: colorScheme.surface,
      child: SizedBox(
        height: 44,
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(12, 0, 8, 8),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: PopupMenuButton<int>(
              initialValue: selectedLimit,
              tooltip: l10n.messageSearchRange,
              onSelected: onSelected,
              itemBuilder: (context) => [
                for (final option in options)
                  PopupMenuItem<int>(
                    value: option,
                    child: Row(
                      children: [
                        SizedBox(
                          width: 24,
                          child: option == selectedLimit
                              ? const Icon(Icons.check, size: 18)
                              : null,
                        ),
                        const SizedBox(width: 8),
                        Text(_formatBackwardsLimit(l10n, option)),
                      ],
                    ),
                  ),
              ],
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.history,
                      size: 18,
                      color: colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      l10n.messageSearchLookBack(
                        _formatBackwardsLimit(l10n, selectedLimit),
                      ),
                      style: Theme.of(context).textTheme.labelLarge
                          ?.copyWith(color: colorScheme.onSurfaceVariant),
                    ),
                    const SizedBox(width: 2),
                    Icon(
                      Icons.arrow_drop_down,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SearchBody extends StatelessWidget {
  final String roomId;
  final String query;
  final List<ChatMessage> results;
  final String? error;
  final bool isSearching;
  final bool isLoadingMore;
  final bool reachedStart;
  final double chatFontScale;
  final ScrollController scrollController;
  final int? highlightedIndex;
  final Key highlightedResultKey;
  final VoidCallback onRetry;
  final ValueChanged<ChatMessage> onOpenResult;

  const _SearchBody({
    required this.roomId,
    required this.query,
    required this.results,
    required this.error,
    required this.isSearching,
    required this.isLoadingMore,
    required this.reachedStart,
    required this.chatFontScale,
    required this.scrollController,
    required this.highlightedIndex,
    required this.highlightedResultKey,
    required this.onRetry,
    required this.onOpenResult,
  });

  @override
  Widget build(BuildContext context) {
    if (query.isEmpty) {
      return const _InitialSearchState();
    }

    if (isSearching && results.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }

    if (error != null && results.isEmpty) {
      return _SearchErrorState(error: error!, onRetry: onRetry);
    }

    if (results.isEmpty) {
      return const _NoSearchResultsState();
    }

    return ListView.separated(
      controller: scrollController,
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: results.length + 1,
      separatorBuilder: (context, index) =>
          const Divider(height: 1, indent: 72),
      itemBuilder: (context, index) {
        if (index == results.length) {
          return _SearchFooter(
            error: error,
            isLoadingMore: isLoadingMore,
            reachedStart: reachedStart,
            onRetry: onRetry,
          );
        }

        final message = results[index];
        final isHighlighted = index == highlightedIndex;
        return _MessageSearchResultTile(
          key: isHighlighted ? highlightedResultKey : null,
          isHighlighted: isHighlighted,
          roomId: roomId,
          message: message,
          query: query,
          chatFontScale: chatFontScale,
          onTap: () => onOpenResult(message),
        );
      },
    );
  }
}

class _InitialSearchState extends StatelessWidget {
  const _InitialSearchState();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Center(
      child: Icon(
        Icons.search,
        size: 72,
        color: colorScheme.outline.withValues(alpha: 0.72),
      ),
    );
  }
}

class _NoSearchResultsState extends StatelessWidget {
  const _NoSearchResultsState();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Center(
      child: Text(
        context.l10n.messageSearchNoResults,
        style: Theme.of(context).textTheme.bodyMedium
            ?.copyWith(color: colorScheme.onSurfaceVariant),
      ),
    );
  }
}

class _SearchErrorState extends StatelessWidget {
  final String error;
  final VoidCallback onRetry;

  const _SearchErrorState({required this.error, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline, size: 40, color: colorScheme.error),
            const SizedBox(height: 12),
            Text(
              error,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: colorScheme.error),
            ),
            const SizedBox(height: 12),
            TextButton.icon(
              icon: const Icon(Icons.refresh),
              label: Text(context.l10n.retry),
              onPressed: onRetry,
            ),
          ],
        ),
      ),
    );
  }
}

class _SearchFooter extends StatelessWidget {
  final String? error;
  final bool isLoadingMore;
  final bool reachedStart;
  final VoidCallback onRetry;

  const _SearchFooter({
    required this.error,
    required this.isLoadingMore,
    required this.reachedStart,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    if (isLoadingMore) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 18),
        child: Center(
          child: SizedBox.square(
            dimension: 22,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }

    if (error != null) {
      final colorScheme = Theme.of(context).colorScheme;
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          children: [
            Icon(Icons.error_outline, size: 18, color: colorScheme.error),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                error!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: colorScheme.error),
              ),
            ),
            TextButton(onPressed: onRetry, child: Text(context.l10n.retry)),
          ],
        ),
      );
    }

    return SizedBox(height: reachedStart ? 8 : 32);
  }
}

class _MessageSearchResultTile extends StatelessWidget {
  final String roomId;
  final ChatMessage message;
  final String query;
  final double chatFontScale;
  final bool isHighlighted;
  final VoidCallback onTap;

  const _MessageSearchResultTile({
    super.key,
    required this.isHighlighted,
    required this.roomId,
    required this.message,
    required this.query,
    required this.chatFontScale,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return ListTile(
      selected: isHighlighted,
      selectedTileColor: colorScheme.secondaryContainer,
      contentPadding: const EdgeInsetsDirectional.fromSTEB(16, 8, 16, 8),
      leading: Avatar(
        name: message.senderName,
        avatarUrl: message.senderAvatarUrl,
        roomId: roomId,
        radius: 20,
      ),
      title: Row(
        children: [
          Expanded(
            child: Text(
              message.senderName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: _scaledTextStyleOrNull(
                textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
                chatFontScale,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Text(
            _formatSearchTimestamp(context.l10n, message.timestamp),
            style: _scaledTextStyleOrNull(
              textTheme.labelSmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
              chatFontScale,
            ),
          ),
        ],
      ),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 4),
        child: RichText(
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          text: _highlightedSnippet(
            context: context,
            text: _searchSnippet(context.l10n, message),
            query: query,
            chatFontScale: chatFontScale,
          ),
        ),
      ),
      onTap: onTap,
    );
  }
}

TextStyle? _scaledTextStyleOrNull(TextStyle? style, double fontScale) {
  if (style == null || (fontScale - 1).abs() < 0.005) {
    return style;
  }

  final fontSize = style.fontSize;
  if (fontSize == null) {
    return style;
  }

  return style.copyWith(fontSize: fontSize * fontScale);
}

TextSpan _highlightedSnippet({
  required BuildContext context,
  required String text,
  required String query,
  required double chatFontScale,
}) {
  final colorScheme = Theme.of(context).colorScheme;
  final baseStyle = _scaledTextStyleOrNull(
    Theme.of(context).textTheme.bodyMedium
        ?.copyWith(color: colorScheme.onSurfaceVariant),
    chatFontScale,
  );
  final highlightStyle = baseStyle?.copyWith(
    color: colorScheme.onSecondaryContainer,
    backgroundColor: colorScheme.secondaryContainer,
    fontWeight: FontWeight.w600,
  );
  final ranges = _highlightRanges(text, query);
  if (ranges.isEmpty) {
    return TextSpan(text: text, style: baseStyle);
  }

  final spans = <TextSpan>[];
  var cursor = 0;
  for (final range in ranges) {
    if (cursor < range.start) {
      spans.add(TextSpan(text: text.substring(cursor, range.start)));
    }
    spans.add(
      TextSpan(
        text: text.substring(range.start, range.end),
        style: highlightStyle,
      ),
    );
    cursor = range.end;
  }
  if (cursor < text.length) {
    spans.add(TextSpan(text: text.substring(cursor)));
  }

  return TextSpan(style: baseStyle, children: spans);
}

List<_TextRange> _highlightRanges(String text, String query) {
  final normalizedText = text.toLowerCase();
  final terms = _searchTerms(query.toLowerCase());
  final ranges = <_TextRange>[];

  for (final term in terms) {
    var start = 0;
    while (start < normalizedText.length) {
      final index = normalizedText.indexOf(term, start);
      if (index < 0) {
        break;
      }
      ranges.add(_TextRange(index, index + term.length));
      start = index + term.length;
    }
  }

  ranges.sort((a, b) {
    final startComparison = a.start.compareTo(b.start);
    if (startComparison != 0) {
      return startComparison;
    }
    return b.end.compareTo(a.end);
  });

  final merged = <_TextRange>[];
  for (final range in ranges) {
    if (merged.isEmpty || range.start > merged.last.end) {
      merged.add(range);
      continue;
    }
    if (range.end > merged.last.end) {
      merged[merged.length - 1] = _TextRange(merged.last.start, range.end);
    }
  }

  return merged;
}

List<String> _searchTerms(String query) {
  final terms = query
      .split(RegExp(r'\s+'))
      .map((term) => term.trim())
      .where((term) => term.isNotEmpty)
      .toList(growable: false);
  return terms.isEmpty && query.trim().isNotEmpty ? [query.trim()] : terms;
}

class _TextRange {
  final int start;
  final int end;

  const _TextRange(this.start, this.end);
}

String _searchSnippet(AppLocalizations l10n, ChatMessage message) {
  final body = message.body.trim().replaceAll(RegExp(r'\s+'), ' ');
  return body.isEmpty ? message.previewText(l10n) : body;
}

String _formatBackwardsLimit(AppLocalizations l10n, int value) {
  return l10n.messageSearchMessageCount(
    NumberFormat.compact(locale: l10n.localeName).format(value),
  );
}

String _formatSearchTimestamp(AppLocalizations l10n, DateTime timestamp) {
  final now = DateTime.now();
  final isToday =
      timestamp.year == now.year &&
      timestamp.month == now.month &&
      timestamp.day == now.day;
  final time = '${_twoDigit(timestamp.hour)}:${_twoDigit(timestamp.minute)}';
  if (isToday) {
    return time;
  }

  return '${DateFormat.Md(l10n.localeName).format(timestamp)} $time';
}

String _twoDigit(int value) => value.toString().padLeft(2, '0');
