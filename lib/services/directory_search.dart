import 'package:flutter/foundation.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/services/native/hub.dart';

/// Runs a room or user directory search next to the lookup of an entered
/// address or ID, and publishes each answer as soon as it arrives, so a slow
/// or failing directory never hides a usable exact match, and the other way
/// around.
///
/// Every [search] and [reset] starts a new generation; answers of earlier
/// generations are dropped, even when they were for the same query, and a
/// directory search still running is cancelled: it would go on for as long as
/// the server fails. While it does, [error] says so and [retry] asks for the
/// next attempt; the answer that comes in the end replaces both.
class DirectorySearchController<T> extends ChangeNotifier {
  /// Whether two items are the same room or user. The directory entry wins
  /// over the exact lookup, which may be a bare, unpreviewed address.
  final bool Function(T a, T b) isSameItem;

  DirectorySearchController({required this.isSameItem});

  int _generation = 0;
  T? _exactMatch;
  List<T> _listed = const [];
  HubException? _error;
  bool _isDirectoryPending = false;
  bool _isLookupPending = false;
  bool _isDisposed = false;
  CommandCancellation? _directorySearch;

  /// The exact match first, then the directory entries.
  List<T> get items {
    final exactMatch = _exactMatch;
    if (exactMatch == null) {
      return _listed;
    }
    final listedIndex = _listed.indexWhere(
      (item) => isSameItem(item, exactMatch),
    );
    if (listedIndex < 0) {
      return [exactMatch, ..._listed];
    }
    return [
      _listed[listedIndex],
      for (var index = 0; index < _listed.length; index++)
        if (index != listedIndex) _listed[index],
    ];
  }

  /// The directory search failure; the exact match may still be in [items].
  HubException? get error => _error;

  bool get isLoading => _isDirectoryPending || _isLookupPending;

  /// Drops all results and invalidates pending answers. With [isLoading],
  /// the page shows progress until the next [search].
  void reset({bool isLoading = false}) {
    _generation++;
    _cancelDirectorySearch();
    _exactMatch = null;
    _listed = const [];
    _error = null;
    _isDirectoryPending = isLoading;
    _isLookupPending = false;
    notifyListeners();
  }

  void search({
    required Future<List<T>> Function(CommandCancellation) directory,
    required Future<T?> Function() lookup,
  }) {
    reset(isLoading: true);
    _isLookupPending = true;
    final generation = _generation;
    _runDirectory(generation, directory);
    _runLookup(generation, lookup);
  }

  void _cancelDirectorySearch() {
    _directorySearch?.cancel();
    _directorySearch = null;
  }

  /// Makes the search still going try again now, showing progress until that
  /// attempt fails too, or starts it over with [restart] when it has given up.
  void retry(VoidCallback restart) {
    final running = _directorySearch;
    if (running != null && _isDirectoryPending) {
      _error = null;
      notifyListeners();
      running.retryNow();
    } else {
      restart();
    }
  }

  bool _isCurrent(int generation) => !_isDisposed && generation == _generation;

  Future<void> _runDirectory(
    int generation,
    Future<List<T>> Function(CommandCancellation) directory,
  ) async {
    List<T> listed = const [];
    HubException? error;
    final cancellation = _directorySearch = CommandCancellation(
      onTrouble: (failure) {
        if (_isCurrent(generation)) {
          _error = failure;
          notifyListeners();
        }
      },
    );
    try {
      listed = await directory(cancellation);
    } on HubException catch (exception) {
      error = exception;
    }
    if (!_isCurrent(generation) || (error?.isSessionEnd ?? false)) {
      return;
    }
    _listed = listed;
    _error = error;
    _isDirectoryPending = false;
    notifyListeners();
  }

  /// The exact match is optional: a failed lookup leaves the directory
  /// results to speak for themselves.
  Future<void> _runLookup(int generation, Future<T?> Function() lookup) async {
    T? exactMatch;
    try {
      exactMatch = await lookup();
    } on HubException {
      exactMatch = null;
    }
    if (!_isCurrent(generation)) {
      return;
    }
    _exactMatch = exactMatch;
    _isLookupPending = false;
    notifyListeners();
  }

  @override
  void dispose() {
    _isDisposed = true;
    _cancelDirectorySearch();
    super.dispose();
  }
}

DirectorySearchController<DirectChatUserEntry> userSearchController() =>
    DirectorySearchController(isSameItem: (a, b) => a.mxid == b.mxid);

DirectorySearchController<DiscoverRoomEntry> roomSearchController() =>
    DirectorySearchController(
      isSameItem: (a, b) =>
          (a.roomId.isNotEmpty && a.roomId == b.roomId) || a.alias == b.alias,
    );
