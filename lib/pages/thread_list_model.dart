import 'dart:async';

import 'package:meteor/models/room_thread.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/page_model.dart';

/// The threads of a room, newest first, loaded a page at a time.
///
/// Reloading and loading more share one pagination cursor in Rust, which
/// answers each with every thread loaded so far, so a reload makes any page
/// still on its way stale.
class ThreadListModel extends PageModel<Never> {
  ThreadListModel(this._hub, this.roomId) {
    unawaited(reload());
  }

  final AccountCommands _hub;
  final String roomId;
  bool _isLatestForMore = false;

  late final Loaded<RoomThreadsPage> _page = loaded(
    () => _hub.roomThreads(roomId, loadMore: false),
  );

  List<RoomThread> get threads => _page.value?.threads ?? const [];

  /// Whether the threads are loaded for the first time, with none to show.
  bool get isLoading => _isReloading && threads.isEmpty;

  bool get isLoadingMore => _page.isLoading && _isLatestForMore;

  /// Why the latest load failed.
  HubException? get error => _page.error;

  bool get _isReloading => _page.isLoading && !_isLatestForMore;

  Future<void> reload() {
    _isLatestForMore = false;
    return _page.load();
  }

  /// Loads the next page, unless something is loading, the last load failed
  /// or the oldest thread is there.
  Future<void> loadMore() async {
    if (_page.isLoading ||
        (_page.value?.endReached ?? false) ||
        _page.error != null) {
      return;
    }
    _isLatestForMore = true;
    await _page.load(() => _hub.roomThreads(roomId, loadMore: true));
  }
}
