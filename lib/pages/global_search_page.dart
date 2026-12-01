import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_search_filter.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/pages/chat_room/history_pagination_backoff.dart';
import 'package:meteor/pages/chat_room/message_search_filters.dart';
import 'package:meteor/pages/chat_room/message_search_result_tile.dart';
import 'package:meteor/pages/room_list/rooms_by_id.dart';
import 'package:meteor/pages/chat_room/message_search_sender_picker.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/room_member_profiles.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/widgets/highlighted_item_reveal.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/status_view.dart';
import 'package:meteor/services/account_scope.dart';

typedef GlobalMessageSearchLoader = Future<GlobalMessageSearchPage> Function({
  required String query,
  required MessageSearchFilter filter,
  required int limit,
  required bool useServerSearch,
  String? cursor,
});

/// Searches the messages of every room the account is in, newest first, and
/// pops the chosen result for the room list to open.
///
/// Works from the keyboard like the search of one room: the query field
/// takes focus on open, ↑/↓ move through the results, Enter opens one and
/// Esc closes the page.
class GlobalSearchPage extends StatefulWidget {
  final String initialQuery;

  /// The rooms the results are named after, which each result follows. A
  /// room the room list does not have shows under its ID.
  final RoomsById rooms;

  /// Replaceable so widget tests can run without Rust.
  final GlobalMessageSearchLoader? searchMessages;
  final Future<void> Function()? cancelSearch;

  /// Those of every room when null.
  final MessageSearchSenders? senders;

  const GlobalSearchPage({
    super.key,
    this.initialQuery = '',
    required this.rooms,
    this.searchMessages,
    this.cancelSearch,
    this.senders,
  });

  @override
  State<GlobalSearchPage> createState() => _GlobalSearchPageState();
}

class _GlobalSearchPageState extends State<GlobalSearchPage>
    with AccountScoped {
  static const int _pageSize = 25;
  static const Duration _debounceDuration = Duration(milliseconds: 250);
  static const double _loadMoreExtentThreshold = 280;

  /// What a homeserver without a working `/search` answers with: unknown or
  /// refused endpoints, and a search backend that is off or broken.
  static const Set<HubErrorCode> _serverSearchUnavailableCodes = {
    HubErrorCode.unsupported,
    HubErrorCode.notFound,
    HubErrorCode.invalid,
    HubErrorCode.server,
  };

  late final TextEditingController _searchController = TextEditingController(
    text: widget.initialQuery,
  );
  final ScrollController _scrollController = ScrollController();
  late final HighlightedItemRevealer _highlightReveal = HighlightedItemRevealer(
    _scrollController,
  );

  List<GlobalMessageSearchResult> _results = const [];

  /// The query [_results] answer, which the query field may have left.
  String _resultsQuery = '';

  /// The results of the search before, shown with the query they answer
  /// until the search that replaces them has an answer of its own.
  ({List<GlobalMessageSearchResult> results, String query})? _earlier;
  int? _highlightedIndex;
  Timer? _debounce;
  late String _query = widget.initialQuery.trim();
  MessageSearchFilter _filter = MessageSearchFilter.none;
  String? _error;
  bool _isSearching = false;
  bool _isLoadingMore = false;

  /// Gets the next page for as long as the search has one, also after a page
  /// that failed, which the same cursor asks for again.
  String? _cursor;

  /// The scope of the latest page, kept while the next search runs so that
  /// the notes do not flicker.
  bool _searchedOnServer = false;
  bool _searchedStoredMessages = false;
  bool _skippedEncryptedRooms = false;
  bool _hasSearched = false;

  /// Overrides the server search setting while this page is open, for
  /// servers that cannot run the search.
  bool _searchesOnDevice = false;
  bool _serverSearchUnavailable = false;

  /// Scrolling near the end asks for the next page on every tick, so a
  /// failed page would otherwise be requested again right away.
  final HistoryPaginationBackoff _loadMoreBackoff = HistoryPaginationBackoff();
  late final StreamSubscription<SyncStatus> _syncRecovery;
  int _nextRequestId = 1;
  int? _activeRequestId;

  /// A search starts only once the one before it was told to stop: the two
  /// commands are not answered in order, and a late cancellation would end
  /// the new search instead.
  Future<void>? _cancellation;

  /// Kept for as long as the page, so the people looked up for the picker
  /// keep their names on the chip and in the picker opened again.
  SearchSenderProfiles? _senderProfiles;
  late final MessageSearchSenders _senders;

  @override
  void initState() {
    super.initState();
    _senders =
        widget.senders ??
        MessageSearchSenders.ofAllRooms(
          hub,
          _senderProfiles = SearchSenderProfiles(account),
        );
    _scrollController.addListener(_loadMoreIfNearBottom);
    _syncRecovery = resetBackoffsOnSyncRecovery(hubEvents, [_loadMoreBackoff]);
    if (_query.isNotEmpty) {
      _isSearching = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(_sendSearch(cursor: null));
        }
      });
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    unawaited(_syncRecovery.cancel());
    _highlightReveal.dispose();
    _cancelInFlightSearch();
    _scrollController.removeListener(_loadMoreIfNearBottom);
    _scrollController.dispose();
    _searchController.dispose();
    _senderProfiles?.dispose();
    super.dispose();
  }

  void _cancelInFlightSearch() {
    if (_activeRequestId == null) {
      return;
    }
    _activeRequestId = null;
    final cancellation =
        (widget.cancelSearch ?? hub.cancelGlobalMessageSearch)().catchError(
          (Object _) {},
        );
    _cancellation = cancellation;
    unawaited(
      cancellation.whenComplete(() {
        if (identical(_cancellation, cancellation)) {
          _cancellation = null;
        }
      }),
    );
  }

  /// Drops the shown results and any request in flight, and searches anew
  /// for the current query and filter.
  void _restartSearch({required bool debounce}) {
    _debounce?.cancel();
    _highlightedIndex = null;
    _highlightReveal.resetToTop();
    _cancelInFlightSearch();
    _loadMoreBackoff.reset();
    final hasQuery = _query.isNotEmpty;
    setState(() {
      _earlier = !hasQuery
          ? null
          : _results.isNotEmpty
          ? (results: _results, query: _resultsQuery)
          : _isSearching
          ? _earlier
          : null;
      _error = null;
      _serverSearchUnavailable = false;
      _results = const [];
      _isSearching = hasQuery;
      _isLoadingMore = false;
      _cursor = null;
      _hasSearched = _hasSearched && hasQuery;
    });
    if (!hasQuery) {
      return;
    }
    if (debounce) {
      _debounce = Timer(_debounceDuration, () => _sendSearch(cursor: null));
    } else {
      unawaited(_sendSearch(cursor: null));
    }
  }

  void _onQueryChanged(String value) {
    final query = value.trim();
    if (query == _query) {
      return;
    }
    _query = query;
    _restartSearch(debounce: true);
  }

  void _clearQuery() {
    _searchController.clear();
    _query = '';
    _restartSearch(debounce: false);
  }

  void _searchOnDevice() {
    _searchesOnDevice = true;
    _restartSearch(debounce: false);
  }

  void _setFilter(MessageSearchFilter filter) {
    _filter = filter;
    _restartSearch(debounce: false);
  }

  /// A result can only be from one of the senders searched for, so its
  /// sender replaces them rather than joining them.
  void _showOnlySender(ChatMessage message) {
    _setFilter(
      _filter.copyWith(
        senders: [
          RoomMemberProfile(
            userId: message.senderId,
            displayName: message.senderName,
            avatarUrl: message.senderAvatarUrl,
          ),
        ],
      ),
    );
  }

  bool _showsOnlySender(String userId) => switch (_filter.senders) {
    [final sender] => sender.userId == userId,
    _ => false,
  };

  /// Retries what failed, or goes on with a search that has not ended.
  void _searchFurther() {
    if (_query.isEmpty || _activeRequestId != null) {
      return;
    }
    setState(() {
      _error = null;
      _serverSearchUnavailable = false;
      if (_results.isEmpty) {
        _isSearching = true;
      } else {
        _isLoadingMore = true;
      }
    });
    unawaited(_sendSearch(cursor: _cursor));
  }

  void _loadMoreIfNearBottom() {
    if (!_scrollController.hasClients ||
        _isSearching ||
        _isLoadingMore ||
        _cursor == null ||
        !_loadMoreBackoff.allowsAutomaticLoad) {
      return;
    }
    final remaining =
        _scrollController.position.maxScrollExtent - _scrollController.offset;
    if (remaining <= _loadMoreExtentThreshold) {
      _searchFurther();
    }
  }

  Future<void> _sendSearch({required String? cursor}) async {
    final useServerSearch =
        !_searchesOnDevice &&
        AppSettingsScope.of(context).useServerMessageSearch;
    final requestId = _nextRequestId++;
    _activeRequestId = requestId;
    final query = _query;
    await _cancellation;
    if (!mounted || requestId != _activeRequestId) {
      return;
    }

    GlobalMessageSearchPage? page;
    HubException? error;
    try {
      page = await (widget.searchMessages ?? hub.searchAllMessages)(
        query: query,
        filter: _filter,
        limit: _pageSize,
        useServerSearch: useServerSearch,
        cursor: cursor,
      );
    } on HubException catch (exception) {
      error = exception;
    }
    // A newer query or filter superseded this one while it was in flight.
    if (!mounted ||
        requestId != _activeRequestId ||
        (error?.isSessionEnd ?? false)) {
      return;
    }

    setState(() {
      _activeRequestId = null;
      _isSearching = false;
      _isLoadingMore = false;
      _earlier = null;

      if (page == null) {
        _loadMoreBackoff.recordFailure();
        _serverSearchUnavailable =
            useServerSearch &&
            _serverSearchUnavailableCodes.contains(error?.code);
        _error = error == null
            ? context.l10n.messageSearchFailed
            : hubErrorMessage(
                context.l10n,
                context.l10n.messageSearchFailed,
                error,
              );
        return;
      }

      _loadMoreBackoff.reset();
      _hasSearched = true;
      _cursor = page.cursor;
      _searchedStoredMessages = page.searchedStoredMessages;
      _searchedOnServer = useServerSearch && !page.searchedStoredMessages;
      _skippedEncryptedRooms = page.skippedEncryptedRooms;
      if (cursor == null) {
        _results = page.results;
        _resultsQuery = query;
      } else if (page.restarted) {
        _results = page.results;
        _highlightedIndex = null;
        _highlightReveal.resetToTop();
      } else {
        _results = [..._results, ...page.results];
      }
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
    _openResult(_results[highlightedIndex]);
    return true;
  }

  void _openResult(GlobalMessageSearchResult result) {
    Navigator.of(context).pop(result);
  }

  void _onQuerySubmitted() {
    if (_openHighlightedResult()) {
      return;
    }
    _query = _searchController.text.trim();
    if (_query.isNotEmpty) {
      _restartSearch(debounce: false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).maybePop(),
      },
      child: Scaffold(
        backgroundColor: colorScheme.surface,
        appBar: AppBar(title: Text(l10n.globalSearchTitle)),
        body: Column(
          children: [
            Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onKeyEvent: _handleQueryKey,
              child: SearchBar(
                controller: _searchController,
                hintText: l10n.globalSearchTitle,
                onChanged: _onQueryChanged,
                onSubmitted: (_) => _onQuerySubmitted(),
                autoFocus: true,
                leading: const Icon(Icons.search),
                trailing: [
                  IconButton(
                    icon: const Icon(Icons.close),
                    tooltip: l10n.messageSearchClear,
                    onPressed: _clearQuery,
                  ),
                ],
              ),
            ),
            MessageSearchFilterBar(
              filter: _filter,
              showsSearchBackwardsLimit: false,
              onFilterChanged: _setFilter,
              senders: _senders,
            ),
            if (_hasSearched)
              _ScopeNotes(
                searchedStoredMessages: _searchedStoredMessages,
                skippedEncryptedRooms: _skippedEncryptedRooms,
              ),
            Expanded(child: LoadingTransition(child: _buildBody())),
          ],
        ),
      ),
    );
  }

  Widget _buildBody() {
    final l10n = context.l10n;
    if (_query.isEmpty) {
      return StatusView(icon: Icons.search, message: l10n.globalSearchHint);
    }
    if (_isSearching && _results.isEmpty) {
      return switch (_earlier) {
        final earlier? => ReloadingContent(
          child: _buildResults(earlier.results, earlier.query, footer: null),
        ),
        null => const DelayedProgressIndicator(),
      };
    }

    final searchOnDevice = TextButton.icon(
      icon: const Icon(Icons.manage_search_outlined),
      label: Text(l10n.messageSearchOnDevice),
      onPressed: _searchOnDevice,
    );
    final error = _error;
    if (error != null && _results.isEmpty) {
      return StatusView.error(
        message: error,
        onRetry: _searchFurther,
        secondaryAction: _serverSearchUnavailable ? searchOnDevice : null,
      );
    }
    if (_results.isEmpty && _cursor == null) {
      return StatusView(
        icon: Icons.search_off,
        title: l10n.messageSearchNoResults,
        message: _searchedOnServer
            ? l10n.messageSearchServerNoResultsHint
            : null,
        action: _searchedOnServer ? searchOnDevice : null,
      );
    }

    return _buildResults(
      _results,
      _query,
      footer: _Footer(
        error: error,
        isLoadingMore: _isLoadingMore,
        hasMore: _cursor != null,
        onSearchFurther: _searchFurther,
        onSearchOnDevice: _serverSearchUnavailable ? _searchOnDevice : null,
      ),
    );
  }

  /// [results] with the words of the [query] they answer marked.
  Widget _buildResults(
    List<GlobalMessageSearchResult> results,
    String query, {
    required Widget? footer,
  }) {
    final chatFontScale = AppSettingsScope.of(context).chatFontScale;
    return ListView.separated(
      controller: _scrollController,
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: results.length + (footer == null ? 0 : 1),
      separatorBuilder: (context, index) =>
          const Divider(height: 1, indent: 72),
      itemBuilder: (context, index) {
        if (index == results.length) {
          return footer!;
        }

        final result = results[index];
        final isHighlighted = index == _highlightedIndex;
        return RoomOf(
          key: isHighlighted ? _highlightReveal.itemKey : null,
          rooms: widget.rooms,
          roomId: result.roomId,
          builder: (context, room) => MessageSearchResultTile(
            isHighlighted: isHighlighted,
            roomId: result.roomId,
            room: (
              name: room?.name ?? result.roomId,
              avatarUrl: room?.avatarUrl,
              isSpace: room?.isSpace ?? false,
            ),
            message: result.message,
            query: query,
            chatFontScale: chatFontScale,
            onTap: () => _openResult(result),
            onShowOnlySender: _showsOnlySender(result.message.senderId)
                ? null
                : () => _showOnlySender(result.message),
          ),
        );
      },
    );
  }
}

/// Says what the search could not look at: encrypted rooms are only known
/// as far as this device decrypted them, and without the server the others
/// only as far as it loaded them.
class _ScopeNotes extends StatelessWidget {
  final bool searchedStoredMessages;
  final bool skippedEncryptedRooms;

  const _ScopeNotes({
    required this.searchedStoredMessages,
    required this.skippedEncryptedRooms,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final style = Theme.of(context).textTheme.bodySmall
        ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant);

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 800),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  skippedEncryptedRooms
                      ? l10n.globalSearchEncryptedSkipped
                      : l10n.globalSearchIndexScope,
                  style: style,
                ),
                if (searchedStoredMessages)
                  Text(l10n.globalSearchStoredScope, style: style),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Footer extends StatelessWidget {
  final String? error;
  final bool isLoadingMore;
  final bool hasMore;
  final VoidCallback onSearchFurther;
  final VoidCallback? onSearchOnDevice;

  const _Footer({
    required this.error,
    required this.isLoadingMore,
    required this.hasMore,
    required this.onSearchFurther,
    required this.onSearchOnDevice,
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

    final error = this.error;
    if (error != null) {
      final colorScheme = Theme.of(context).colorScheme;
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Row(
              children: [
                Icon(Icons.error_outline, size: 18, color: colorScheme.error),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    error,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: colorScheme.error),
                  ),
                ),
                TextButton(
                  onPressed: onSearchFurther,
                  child: Text(context.l10n.retry),
                ),
              ],
            ),
            if (onSearchOnDevice case final onSearchOnDevice?)
              TextButton(
                onPressed: onSearchOnDevice,
                child: Text(context.l10n.messageSearchOnDevice),
              ),
          ],
        ),
      );
    }

    // Scrolling loads more, but not in a list too short to scroll.
    if (hasMore) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Center(
          child: TextButton(
            onPressed: onSearchFurther,
            child: Text(context.l10n.messageSearchContinue),
          ),
        ),
      );
    }

    return const SizedBox(height: 8);
  }
}
