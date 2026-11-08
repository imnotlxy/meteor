import 'dart:async';

import 'package:flutter/services.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_search_filter.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/pages/chat_room/history_pagination_backoff.dart';
import 'package:meteor/pages/chat_room/message_search_filters.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/highlighted_item_reveal.dart';
import 'package:meteor/widgets/media_preview_gate.dart';
import 'package:meteor/widgets/message_image_preview.dart';
import 'package:meteor/widgets/video_thumbnail.dart';
import 'package:meteor/widgets/route_on_top.dart';

typedef MessageSearchLoader = Future<MessageSearchPage> Function({
  required String roomId,
  required String query,
  required MessageSearchFilter filter,
  String? anchorMessageId,
  required int limit,
  required int searchBackwardsLimit,
  required bool useServerSearch,
  required bool useLocalIndex,
  String? serverNextBatch,
});

/// Provides full-screen message search for a single Matrix room, by keyword
/// and/or sender, date and message type. Pops the chosen result.
///
/// Works from the keyboard alone: the query field takes focus on open, ↑/↓
/// move through the results, Enter opens one and Esc closes the page.
class RoomMessageSearchPage extends StatefulWidget {
  final String roomId;

  /// Replaceable so widget tests can run without Rust.
  final MessageSearchLoader searchMessages;
  final Future<void> Function(String roomId) cancelSearch;
  final RoomMembersLoader loadMembers;

  /// Tells before the first search whether the room's index will answer it,
  /// so that the page does not start out offering what only applies to other
  /// rooms.
  final Future<bool> Function(String roomId)? isRoomEncrypted;

  /// What the index of an encrypted room covers so far, and how that changes
  /// while its history is being fetched.
  final Future<SearchIndexCoverage> Function(String roomId)? loadIndexCoverage;
  final Stream<({String roomId, SearchIndexCoverage coverage})>?
  indexCoverageChanges;

  /// Makes sure a chosen result can still be shown before the page closes
  /// with it. A result that cannot is marked as unavailable right in the
  /// list, where the user is looking, and the page stays open.
  final Future<bool> Function(ChatMessage message)? prepareResult;

  /// Releases whatever [prepareResult] holds for a result the page ended up
  /// not closing with.
  final VoidCallback? discardPreparedResult;

  RoomMessageSearchPage({
    super.key,
    required this.roomId,
    MessageSearchLoader? searchMessages,
    Future<void> Function(String roomId)? cancelSearch,
    this.loadMembers = _loadRoomMembers,
    this.isRoomEncrypted,
    this.loadIndexCoverage,
    this.indexCoverageChanges,
    this.prepareResult,
    this.discardPreparedResult,
  }) : searchMessages = searchMessages ?? Hub.searchMessages,
       cancelSearch = cancelSearch ?? Hub.cancelMessageSearch;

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

  /// What a homeserver without a working `/search` answers with: unknown or
  /// refused endpoints, and a search backend that is off or broken.
  static const Set<HubErrorCode> _serverSearchUnavailableCodes = {
    HubErrorCode.unsupported,
    HubErrorCode.notFound,
    HubErrorCode.invalid,
    HubErrorCode.server,
  };

  final TextEditingController _searchController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  late final HighlightedItemRevealer _highlightReveal = HighlightedItemRevealer(
    _scrollController,
  );

  List<ChatMessage> _results = const [];
  int? _highlightedIndex;
  Timer? _debounce;
  String _query = '';
  MessageSearchFilter _filter = MessageSearchFilter.none;
  String? _error;
  bool _isSearching = false;
  bool _isLoadingMore = false;
  bool _reachedStart = true;

  /// Whether the homeserver ran the latest search, whose pages then continue
  /// from [_serverNextBatch] and whose scope is all history. Kept while the
  /// next search runs, so the filter bar does not flicker.
  bool _searchedOnServer = false;

  /// Whether the index of this encrypted room answered the latest search.
  /// Its pages continue from a cursor the way the server's do, and it only
  /// knows what this device decrypted. Kept like [_searchedOnServer].
  bool _searchedIndex = false;

  /// Set for as long as the server or the index has more to search, even
  /// after a page that failed or that the filters left empty.
  String? _serverNextBatch;

  /// Not every server ends a search by handing back no cursor: continuwuity
  /// stops at an offset of 500 and keeps repeating its last cursor. A cursor
  /// seen before can only lead to results seen before, so it ends the search.
  final Set<String> _usedServerCursors = {};

  /// Overrides the server search setting and the index of an encrypted room
  /// while this page is open, for history neither can reach.
  bool _searchesOnDevice = false;

  /// Whether the latest failure means the server cannot run this search, so
  /// that retrying is not the only way forward.
  bool _serverSearchUnavailable = false;

  /// Scrolling near the end asks for the next page on every tick, so a
  /// failed page would otherwise be requested again right away.
  final HistoryPaginationBackoff _loadMoreBackoff = HistoryPaginationBackoff();
  late final StreamSubscription<SyncStatus> _syncRecovery;
  StreamSubscription<void>? _indexCoverageChanges;
  SearchIndexCoverage? _indexCoverage;
  int _searchBackwardsLimit = 500;
  int _nextRequestId = 1;
  int? _activeRequestId;
  String? _preparingResultId;
  int _resultPreparation = 0;
  final Set<String> _unavailableResultIds = {};

  bool get _hasCriteria => _query.isNotEmpty || !_filter.isEmpty;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_loadMoreIfNearBottom);
    _syncRecovery = resetBackoffsOnSyncRecovery([_loadMoreBackoff]);
    unawaited(_expectIndexInEncryptedRoom());
    _indexCoverageChanges = widget.indexCoverageChanges?.listen((change) {
      if (change.roomId == widget.roomId) {
        setState(() => _indexCoverage = change.coverage);
      }
    });
    unawaited(_loadIndexCoverage());
  }

  Future<void> _loadIndexCoverage() async {
    final SearchIndexCoverage? coverage;
    try {
      coverage = await widget.loadIndexCoverage?.call(widget.roomId);
    } on HubException {
      return;
    }
    if (mounted && coverage != null) {
      setState(() => _indexCoverage ??= coverage);
    }
  }

  Future<void> _expectIndexInEncryptedRoom() async {
    final bool isEncrypted;
    try {
      isEncrypted = await widget.isRoomEncrypted?.call(widget.roomId) ?? false;
    } on HubException {
      return;
    }
    if (mounted && isEncrypted && _nextRequestId == 1) {
      setState(() => _searchedIndex = true);
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    unawaited(_syncRecovery.cancel());
    unawaited(_indexCoverageChanges?.cancel());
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
      widget.cancelSearch(widget.roomId).ignore();
    }
  }

  /// Drops the shown results and any request in flight, and searches anew
  /// for the current query and filter, if there is anything to search for.
  void _restartSearch({required bool debounce}) {
    _debounce?.cancel();
    _highlightedIndex = null;
    _highlightReveal.resetToTop();
    _cancelInFlightSearch();
    _abandonResultPreparation();
    _loadMoreBackoff.reset();
    final hasCriteria = _hasCriteria;
    setState(() {
      _error = null;
      _serverSearchUnavailable = false;
      _results = const [];
      _isSearching = hasCriteria;
      _isLoadingMore = false;
      _reachedStart = !hasCriteria;
      _serverNextBatch = null;
      _usedServerCursors.clear();
      _activeRequestId = null;
    });
    if (!hasCriteria) {
      return;
    }
    if (debounce) {
      _debounce = Timer(
        _debounceDuration,
        () => _sendSearch(anchorMessageId: null),
      );
    } else {
      _sendSearch(anchorMessageId: null);
    }
  }

  /// A result chosen under the previous query or filter is no longer what
  /// the page shows, so it must not close the page once it is ready.
  void _abandonResultPreparation() {
    if (_preparingResultId == null) {
      return;
    }
    _resultPreparation++;
    _preparingResultId = null;
    widget.discardPreparedResult?.call();
  }

  void _onQueryChanged(String value) {
    _query = value.trim();
    _restartSearch(debounce: true);
  }

  void _submitSearch() {
    _query = _searchController.text.trim();
    if (_hasCriteria) {
      _restartSearch(debounce: false);
    }
  }

  void _clearQuery() {
    _searchController.clear();
    _query = '';
    _restartSearch(debounce: false);
  }

  void _setSearchBackwardsLimit(int value) {
    if (value == _searchBackwardsLimit) {
      return;
    }
    _searchBackwardsLimit = value;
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

  /// Retries what failed, or goes on with a search that has not ended.
  void _searchFurther() {
    if (!_hasCriteria) {
      return;
    }

    setState(() {
      _error = null;
      _serverSearchUnavailable = false;
      _showProgress();
    });
    _sendNextPage();
  }

  void _showProgress() {
    if (_results.isEmpty) {
      _isSearching = true;
    } else {
      _isLoadingMore = true;
    }
  }

  void _loadMoreIfNearBottom() {
    if (!_scrollController.hasClients ||
        _isSearching ||
        _isLoadingMore ||
        _reachedStart ||
        !_hasCriteria ||
        !_loadMoreBackoff.allowsAutomaticLoad) {
      return;
    }

    final remaining =
        _scrollController.position.maxScrollExtent - _scrollController.offset;
    if (remaining > _loadMoreExtentThreshold) {
      return;
    }

    setState(() {
      _error = null;
      _serverSearchUnavailable = false;
      _isLoadingMore = true;
    });
    _sendNextPage();
  }

  /// Without results or a server cursor, the first page is what is still
  /// missing.
  void _sendNextPage() {
    final serverNextBatch = _serverNextBatch;
    if (serverNextBatch != null) {
      _sendSearch(anchorMessageId: null, serverNextBatch: serverNextBatch);
    } else if (_results.isEmpty) {
      _sendSearch(anchorMessageId: null);
    } else {
      _sendSearch(anchorMessageId: _results.last.id);
    }
  }

  Future<void> _sendSearch({
    required String? anchorMessageId,
    String? serverNextBatch,
  }) async {
    if (!_hasCriteria) {
      return;
    }
    final useServerSearch =
        !_searchesOnDevice &&
        AppSettingsScope.of(context).useServerMessageSearch;

    final requestId = _nextRequestId++;
    _activeRequestId = requestId;
    if (serverNextBatch != null) {
      _usedServerCursors.add(serverNextBatch);
    }
    MessageSearchPage? page;
    HubException? error;
    try {
      page = await widget.searchMessages(
        roomId: widget.roomId,
        query: _query,
        filter: _filter,
        anchorMessageId: anchorMessageId,
        limit: _pageSize,
        searchBackwardsLimit: _searchBackwardsLimit,
        useServerSearch: useServerSearch,
        useLocalIndex: !_searchesOnDevice,
        serverNextBatch: serverNextBatch,
      );
    } on HubException catch (exception) {
      error = exception;
    }
    // A newer query or filter superseded this one while it was in flight.
    if (!mounted || requestId != _activeRequestId) {
      return;
    }

    var looksFurther = false;
    setState(() {
      _activeRequestId = null;
      _isSearching = false;
      _isLoadingMore = false;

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
      _error = null;
      _serverSearchUnavailable = false;
      final continuesCursorSearch =
          serverNextBatch != null &&
          page.searchedOnServer == _searchedOnServer &&
          page.searchedIndex == _searchedIndex &&
          (page.searchedOnServer || page.searchedIndex);
      _searchedOnServer = page.searchedOnServer;
      _searchedIndex = page.searchedIndex;
      _serverNextBatch = _usedServerCursors.contains(page.serverNextBatch)
          ? null
          : page.serverNextBatch;
      _reachedStart = page.searchedOnServer || page.searchedIndex
          ? _serverNextBatch == null
          : page.reachedStart;
      // A room that turned encrypted answers a server cursor with the first
      // page of a local search, which replaces the server's results.
      if (anchorMessageId == null && !continuesCursorSearch) {
        _results = page.messages;
        _highlightedIndex = null;
        if (serverNextBatch != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              _highlightReveal.resetToTop();
            }
          });
        }
        return;
      }

      final existingIds = _results.map((message) => message.id).toSet();
      final newResults = page.messages.where(
        (message) => !existingIds.contains(message.id),
      );
      // Only for a search the user asked to continue: the first page of each
      // query the user types must not set off a walk through all history.
      looksFurther =
          continuesCursorSearch &&
          newResults.isEmpty &&
          _serverNextBatch != null;
      _results = [..._results, ...newResults];
      if (looksFurther) {
        _showProgress();
      }
    });
    if (looksFurther) {
      _sendNextPage();
    }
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
    unawaited(_openResult(_results[highlightedIndex]));
    return true;
  }

  Future<void> _openResult(ChatMessage message) async {
    final prepareResult = widget.prepareResult;
    if (prepareResult == null) {
      Navigator.of(context).pop(message);
      return;
    }
    if (_preparingResultId != null) {
      return;
    }

    final preparation = ++_resultPreparation;
    setState(() => _preparingResultId = message.id);
    final isAvailable = await prepareResult(message);
    if (!mounted || preparation != _resultPreparation) {
      return;
    }
    setState(() {
      _preparingResultId = null;
      if (!isAvailable) {
        _unavailableResultIds.add(message.id);
      }
    });
    if (!isAvailable) {
      return;
    }
    // A sender or date picker opened meanwhile is on top, and popping would
    // close it instead of the search page.
    if (ModalRoute.of(context) == null || !isRouteOnTop(context)) {
      widget.discardPreparedResult?.call();
      return;
    }
    Navigator.of(context).pop(message);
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
              chatFontScale: chatFontScale,
              onChanged: _onQueryChanged,
              onSubmitted: _onQuerySubmitted,
              onClear: _clearQuery,
            ),
          ),
          MessageSearchFilterBar(
            roomId: widget.roomId,
            filter: _filter,
            searchBackwardsLimit: _searchBackwardsLimit,
            searchBackwardsLimitOptions: _searchBackwardsLimitOptions,
            showsSearchBackwardsLimit: !_searchedOnServer && !_searchedIndex,
            onSearchBackwardsLimitSelected: _setSearchBackwardsLimit,
            onFilterChanged: _setFilter,
            loadMembers: widget.loadMembers,
          ),
          if (_searchedIndex && _hasCriteria)
            _IndexScopeNote(coverage: _indexCoverage),
          Expanded(
            child: _SearchBody(
              roomId: widget.roomId,
              hasCriteria: _hasCriteria,
              query: _query,
              results: _results,
              error: _error,
              isSearching: _isSearching,
              isLoadingMore: _isLoadingMore,
              reachedStart: _reachedStart,
              searchedOnServer: _searchedOnServer,
              searchedIndex: _searchedIndex,
              indexMissesHistory: _indexCoverage?.historyComplete != true,
              hasMoreOnServer: _serverNextBatch != null,
              serverSearchUnavailable: _serverSearchUnavailable,
              onSearchOnDevice: _searchOnDevice,
              chatFontScale: chatFontScale,
              scrollController: _scrollController,
              highlightedIndex: _highlightedIndex,
              highlightedResultKey: _highlightReveal.itemKey,
              preparingResultId: _preparingResultId,
              unavailableResultIds: _unavailableResultIds,
              onSearchFurther: _searchFurther,
              onOpenResult: (message) => unawaited(_openResult(message)),
            ),
          ),
        ],
      ),
    );
  }
}

class _SearchBar extends StatelessWidget {
  final TextEditingController controller;
  final double chatFontScale;
  final ValueChanged<String> onChanged;
  final VoidCallback onSubmitted;
  final VoidCallback onClear;

  const _SearchBar({
    required this.controller,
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

class _SearchBody extends StatelessWidget {
  final String roomId;
  final bool hasCriteria;
  final String query;
  final List<ChatMessage> results;
  final String? error;
  final bool isSearching;
  final bool isLoadingMore;
  final bool reachedStart;
  final bool searchedOnServer;
  final bool searchedIndex;
  final bool indexMissesHistory;
  final bool hasMoreOnServer;
  final bool serverSearchUnavailable;
  final VoidCallback onSearchOnDevice;
  final double chatFontScale;
  final ScrollController scrollController;
  final int? highlightedIndex;
  final Key highlightedResultKey;
  final String? preparingResultId;
  final Set<String> unavailableResultIds;
  final VoidCallback onSearchFurther;
  final ValueChanged<ChatMessage> onOpenResult;

  const _SearchBody({
    required this.roomId,
    required this.hasCriteria,
    required this.query,
    required this.results,
    required this.error,
    required this.isSearching,
    required this.isLoadingMore,
    required this.reachedStart,
    required this.searchedOnServer,
    required this.searchedIndex,
    required this.indexMissesHistory,
    required this.hasMoreOnServer,
    required this.serverSearchUnavailable,
    required this.onSearchOnDevice,
    required this.chatFontScale,
    required this.scrollController,
    required this.highlightedIndex,
    required this.highlightedResultKey,
    required this.preparingResultId,
    required this.unavailableResultIds,
    required this.onSearchFurther,
    required this.onOpenResult,
  });

  @override
  Widget build(BuildContext context) {
    if (!hasCriteria) {
      return const _InitialSearchState();
    }

    if (isSearching && results.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }

    final onSearchInstead = serverSearchUnavailable ? onSearchOnDevice : null;
    if (error != null && results.isEmpty) {
      return _SearchErrorState(
        error: error!,
        onRetry: onSearchFurther,
        onSearchOnDevice: onSearchInstead,
      );
    }

    if (results.isEmpty && hasMoreOnServer) {
      return _SearchUnfinishedState(onContinue: onSearchFurther);
    }

    if (results.isEmpty) {
      return _NoSearchResultsState(
        searchedIndex: searchedIndex,
        onSearchOnDevice:
            searchedOnServer || (searchedIndex && indexMissesHistory)
            ? onSearchOnDevice
            : null,
      );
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
            hasMoreOnServer: hasMoreOnServer,
            onSearchFurther: onSearchFurther,
            onSearchOnDevice: onSearchInstead,
            onSearchOlderHistory: searchedIndex && indexMissesHistory
                ? onSearchOnDevice
                : null,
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
          isPreparing: message.id == preparingResultId,
          isUnavailable: unavailableResultIds.contains(message.id),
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
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.search, size: 72, color: colorScheme.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(
              context.l10n.messageSearchHint,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: colorScheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

/// Says what the index of an encrypted room can answer from, which is less
/// than the room's history until all of that has been fetched.
class _IndexScopeNote extends StatelessWidget {
  final SearchIndexCoverage? coverage;

  const _IndexScopeNote({required this.coverage});

  String _text(AppLocalizations l10n) {
    final coverage = this.coverage;
    final oldestIndexed = coverage?.oldestIndexed;
    if (coverage == null || coverage.historyComplete || oldestIndexed == null) {
      return l10n.messageSearchIndexScope;
    }
    final date = DateFormat.yMMMd(l10n.localeName).format(oldestIndexed);
    return coverage.backfilling
        ? l10n.messageSearchIndexBackfilling(date)
        : l10n.messageSearchIndexedBackTo(date);
  }

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 800),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: Text(
              _text(context.l10n),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// After a server search, also offers the local one: some homeservers
/// cannot find words in CJK text, which then only the local search finds.
/// After a search of the index it offers the same search for what the index
/// cannot have: history this device has not loaded yet.
class _NoSearchResultsState extends StatelessWidget {
  final bool searchedIndex;
  final VoidCallback? onSearchOnDevice;

  const _NoSearchResultsState({
    required this.searchedIndex,
    required this.onSearchOnDevice,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final style = Theme.of(context).textTheme.bodyMedium
        ?.copyWith(color: colorScheme.onSurfaceVariant);
    final onSearchOnDevice = this.onSearchOnDevice;
    if (onSearchOnDevice == null) {
      return Center(
        child: Text(context.l10n.messageSearchNoResults, style: style),
      );
    }

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              searchedIndex
                  ? context.l10n.messageSearchNoResults
                  : context.l10n.messageSearchServerNoResultsHint,
              textAlign: TextAlign.center,
              style: style,
            ),
            const SizedBox(height: 12),
            TextButton.icon(
              icon: const Icon(Icons.manage_search_outlined),
              label: Text(
                searchedIndex
                    ? context.l10n.messageSearchOlderHistory
                    : context.l10n.messageSearchOnDevice,
              ),
              onPressed: onSearchOnDevice,
            ),
          ],
        ),
      ),
    );
  }
}

/// The filters the server cannot apply dropped every result so far, but the
/// search has not reached the end of the room's history.
class _SearchUnfinishedState extends StatelessWidget {
  final VoidCallback onContinue;

  const _SearchUnfinishedState({required this.onContinue});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              context.l10n.messageSearchNothingYet,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            TextButton.icon(
              icon: const Icon(Icons.manage_search_outlined),
              label: Text(context.l10n.messageSearchContinue),
              onPressed: onContinue,
            ),
          ],
        ),
      ),
    );
  }
}

class _SearchErrorState extends StatelessWidget {
  final String error;
  final VoidCallback onRetry;
  final VoidCallback? onSearchOnDevice;

  const _SearchErrorState({
    required this.error,
    required this.onRetry,
    required this.onSearchOnDevice,
  });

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
            if (onSearchOnDevice case final onSearchOnDevice?)
              TextButton.icon(
                icon: const Icon(Icons.manage_search_outlined),
                label: Text(context.l10n.messageSearchOnDevice),
                onPressed: onSearchOnDevice,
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
  final bool hasMoreOnServer;
  final VoidCallback onSearchFurther;
  final VoidCallback? onSearchOnDevice;
  final VoidCallback? onSearchOlderHistory;

  const _SearchFooter({
    required this.error,
    required this.isLoadingMore,
    required this.reachedStart,
    required this.hasMoreOnServer,
    required this.onSearchFurther,
    required this.onSearchOnDevice,
    required this.onSearchOlderHistory,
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
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Row(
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

    // Scrolling loads more, but not in a list too short to scroll, nor once
    // a page the filters emptied left the list as it was.
    if (hasMoreOnServer) {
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

    if (onSearchOlderHistory case final onSearchOlderHistory?) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Center(
          child: TextButton(
            onPressed: onSearchOlderHistory,
            child: Text(context.l10n.messageSearchOlderHistory),
          ),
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
  final bool isPreparing;
  final bool isUnavailable;
  final VoidCallback onTap;

  const _MessageSearchResultTile({
    super.key,
    required this.isHighlighted,
    required this.roomId,
    required this.message,
    required this.query,
    required this.chatFontScale,
    required this.isPreparing,
    required this.isUnavailable,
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
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            RichText(
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              text: _highlightedSnippet(
                context: context,
                text: _searchSnippet(context.l10n, message),
                query: query,
                chatFontScale: chatFontScale,
              ),
            ),
            if (isUnavailable) const _UnavailableResultNote(),
          ],
        ),
      ),
      trailing: isPreparing
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : _ResultThumbnail.of(roomId, message),
      onTap: onTap,
    );
  }
}

/// Most images and videos have no caption, so their picture is what tells
/// them apart. Spoilers get none: a search result would reveal them.
class _ResultThumbnail extends StatelessWidget {
  static const double _extent = 48;
  static const _borderRadius = BorderRadius.all(Radius.circular(4));

  final String roomId;
  final ChatMessage message;

  const _ResultThumbnail._(this.roomId, this.message);

  /// Spoiler images show no thumbnail; spoiler videos show a hidden one.
  static Widget? of(String roomId, ChatMessage message) {
    return switch (message.content) {
      ImageContent(spoiler: null) ||
      VideoContent() => _ResultThumbnail._(roomId, message),
      _ => null,
    };
  }

  @override
  Widget build(BuildContext context) {
    return MediaPreviewGate(
      roomId: roomId,
      messageId: message.id,
      isOwn: message.isMe,
      kind: message.content is VideoContent
          ? HiddenMediaKind.video
          : HiddenMediaKind.image,
      width: _extent,
      height: _extent,
      revealsOnTap: false,
      builder: _thumbnail,
    );
  }

  Widget _thumbnail(BuildContext context) {
    return switch (message.content) {
      ImageContent(:final image) => MessageImagePreview(
        roomId: roomId,
        imageSource: image.source,
        imageThumbnailSource: image.thumbnailSource,
        blurhash: image.blurhash,
        width: _extent,
        height: _extent,
        borderRadius: _borderRadius,
        fit: BoxFit.cover,
      ),
      VideoContent(:final video, :final spoiler) => _videoThumbnail(
        video,
        isSpoiler: spoiler != null,
      ),
      _ => const SizedBox.shrink(),
    };
  }

  Widget _videoThumbnail(ChatMessageVideo video, {required bool isSpoiler}) {
    final showsStill = _showsVideoStill(message);
    return SizedBox.square(
      dimension: _extent,
      child: Stack(
        children: [
          VideoThumbnail(
            roomId: roomId,
            thumbnailSource: showsStill ? video.thumbnailSource : null,
            blurhash: isSpoiler ? null : video.blurhash,
            width: _extent,
            height: _extent,
            borderRadius: _borderRadius,
          ),
          if (showsStill)
            const PositionedDirectional(
              end: 2,
              bottom: 2,
              child: VideoBadge(duration: null),
            ),
        ],
      ),
    );
  }
}

/// Spoiler videos keep their still frame, and even its blurhash, hidden.
Future<List<RoomMember>> _loadRoomMembers(String roomId) async =>
    (await Hub.roomMembers(roomId)).members;

bool _showsVideoStill(ChatMessage message) => switch (message.content) {
  VideoContent(:final video, spoiler: null) => video.thumbnailSource != null,
  _ => false,
};

class _UnavailableResultNote extends StatelessWidget {
  const _UnavailableResultNote();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        children: [
          Icon(Icons.error_outline, size: 16, color: colorScheme.error),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              context.l10n.messageSearchResultUnavailable,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: colorScheme.error),
            ),
          ),
        ],
      ),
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
  if (body.isNotEmpty) {
    return body;
  }
  if (message.content case VideoContent(:final file, :final video)) {
    // Without its still frame, the file name is what tells a video apart.
    if (!_showsVideoStill(message)) {
      return l10n.messageSearchVideoWithName(file.name);
    }
    if (video.duration case final duration?) {
      return l10n.messageSearchVideoWithDuration(formatMediaDuration(duration));
    }
    return l10n.messagePreviewVideo;
  }
  return message.previewText(l10n);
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
