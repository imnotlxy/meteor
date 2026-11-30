import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/transfer.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/counted_listeners.dart';
import 'package:meteor/services/native/hub.dart';

/// Every attachment upload and download of the signed-in account.
///
/// Transfers run in Rust whatever room is open, so they are kept here for the
/// whole app rather than in a room's widgets: coming back to a room shows the
/// progress again. Each upload is watched by the local echo it belongs to,
/// each download by its room and media source, so a progress event only
/// rebuilds the message it is about; the store itself notifies for views that
/// list every transfer.
class TransferStore extends ChangeNotifier {
  TransferStore._();

  @visibleForTesting
  TransferStore.forTesting();

  static final TransferStore instance = TransferStore._();

  final Map<String, Transfer> _transfers = {};

  /// Mobile downloads whose file is being, or failed to be, handed to the
  /// system to save, by transfer id.
  final Map<String, _Export> _exports = {};

  /// Only watchers that someone listens to, so that browsing many messages
  /// does not leave one behind for each.
  final Map<String, Set<_TransferWatcher>> _watched = {};
  StreamSubscription<Transfer>? _updates;
  StreamSubscription<String>? _removals;
  StreamSubscription<bool>? _sessionStarts;

  /// For each listing on its way, the transfers heard of since it was asked
  /// for: what it says of them may be older.
  final List<Set<String>> _heardDuringListing = [];

  void start() {
    _updates ??= HubEvents.transferUpdated.listen(apply);
    _removals ??= HubEvents.transferRemoved.listen(remove);
    _sessionStarts ??= HubEvents.sessionRestored.listen((started) {
      if (started) {
        unawaited(reload());
      }
    });
    unawaited(reload());
  }

  void stop() {
    unawaited(_updates?.cancel());
    unawaited(_removals?.cancel());
    unawaited(_sessionStarts?.cancel());
    _updates = null;
    _removals = null;
    _sessionStarts = null;
  }

  @override
  void dispose() {
    stop();
    super.dispose();
  }

  /// Picks up the transfers of the account in front, which ran on without
  /// this store while another one was in front or before a hot restart. Rust
  /// can answer just before a logout and Dart hear of the logout first, so an
  /// answer for an account that has signed out since is dropped.
  Future<void> reload() async {
    final session = AccountSession.current;
    final heard = <String>{};
    _heardDuringListing.add(heard);
    final List<Transfer> transfers;
    try {
      transfers = await Hub.transfers();
    } on HubException {
      // Signed out: there is nothing to list.
      return;
    } finally {
      _heardDuringListing.remove(heard);
    }
    if (session.isCurrent) {
      transfers
          .where((transfer) => !heard.contains(transfer.id))
          .forEach(apply);
    }
  }

  void _noteHeard(String id) {
    for (final heard in _heardDuringListing) {
      heard.add(id);
    }
  }

  /// Oldest first. Rust keeps a bounded number of finished ones and reports
  /// those it drops, so this list is bounded too.
  List<Transfer> get transfers =>
      List.unmodifiable(_transfers.values.map(_present));

  int get activeCount =>
      transfers.where((transfer) => transfer.isPending).length;

  Transfer? byId(String id) => switch (_transfers[id]) {
    final transfer? => _present(transfer),
    null => null,
  };

  ValueListenable<Transfer?> watchUpload(String transactionId) =>
      _watch(_uploadKey(transactionId));

  ValueListenable<Transfer?> watchDownload(String roomId, String mediaSource) =>
      _watch(_downloadKey(roomId, mediaSource));

  ValueListenable<Transfer?> _watch(String key) =>
      _watched[key]?.firstOrNull ?? _TransferWatcher(this, key);

  @visibleForTesting
  int get watchedCount => _watched.length;

  Transfer? _latest(String key) => _transfers.values
      .where((transfer) => _keyOf(transfer) == key)
      .map(_present)
      .lastOrNull;

  void apply(Transfer transfer) {
    _noteHeard(transfer.id);
    _transfers[transfer.id] = transfer;
    _publish(_keyOf(transfer), _present(transfer));
    notifyListeners();
  }

  void remove(String id) {
    _noteHeard(id);
    final removed = _transfers.remove(id);
    _exports.remove(id);
    if (removed == null) {
      return;
    }
    for (final watcher in [...?_watched[_keyOf(removed)]]) {
      if (watcher.value?.id == id) {
        watcher.value = null;
      }
    }
    notifyListeners();
  }

  /// Forgets everything of the account that signed out.
  void clear() {
    _transfers.clear();
    _exports.clear();
    for (final watchers in _watched.values) {
      for (final watcher in watchers) {
        watcher.value = null;
      }
    }
    notifyListeners();
  }

  void _publish(String key, Transfer? transfer) {
    for (final watcher in [...?_watched[key]]) {
      watcher.value = transfer;
    }
  }

  /// A completed mobile download is only saved once the system took the
  /// file; until then it is shown as still saving.
  void exportStarted(String id) => _setExport(id, const _Export(null));

  void exportSucceeded(String id) => _setExport(id, null);

  /// Shows the download as failed, with [retry] to save it again.
  void exportFailed(String id, Future<void> Function() retry) =>
      _setExport(id, _Export(retry));

  /// The user closed the system's sheet: nothing was saved, and the file can
  /// be saved again from its message.
  Future<void> exportCancelled(String id) async {
    _exports.remove(id);
    try {
      await dismiss(id);
    } on HubException {
      remove(id);
    }
  }

  void _setExport(String id, _Export? export) {
    if (export == null) {
      _exports.remove(id);
    } else {
      _exports[id] = export;
    }
    final transfer = _transfers[id];
    if (transfer != null) {
      _publish(_keyOf(transfer), _present(transfer));
      notifyListeners();
    }
  }

  Transfer _present(Transfer transfer) {
    final export = _exports[transfer.id];
    if (export == null || transfer.phase != TransferPhase.completed) {
      return transfer;
    }
    final failed = export.retry != null;
    return Transfer(
      id: transfer.id,
      direction: transfer.direction,
      roomId: transfer.roomId,
      mediaSource: transfer.mediaSource,
      fileName: transfer.fileName,
      phase: failed ? TransferPhase.failed : TransferPhase.saving,
      failure: failed ? TransferFailure.saveDenied : null,
      canRetry: failed,
    );
  }

  /// Returns `false` when it finished before it could be stopped.
  Future<bool> cancel(String id) => Hub.cancelTransfer(id);

  Future<void> retry(String id) =>
      _exports[id]?.retry?.call() ?? Hub.retryTransfer(id);

  Future<void> dismiss(String id) async {
    await Hub.dismissTransfer(id);
    remove(id);
  }

  /// Dismisses every transfer that is over for good.
  Future<void> dismissFinished() async {
    final finished = transfers
        .where((transfer) => transfer.isFinished)
        .map((transfer) => transfer.id)
        .toList();
    for (final id in finished) {
      try {
        await dismiss(id);
      } on HubException {
        // Already gone, e.g. pruned by Rust in the meantime.
        remove(id);
      }
    }
  }

  static String _uploadKey(String transactionId) => 'upload\n$transactionId';

  static String _downloadKey(String roomId, String mediaSource) =>
      'download\n$roomId\n$mediaSource';

  static String _keyOf(Transfer transfer) => switch (transfer.direction) {
    TransferDirection.upload => _uploadKey(transfer.transactionId ?? ''),
    TransferDirection.download => _downloadKey(
      transfer.roomId,
      transfer.mediaSource ?? '',
    ),
  };
}

/// An export under way when [retry] is `null`, otherwise one that failed.
class _Export {
  const _Export(this.retry);

  final Future<void> Function()? retry;
}

/// Registers with its store while it has listeners, and catches up with the
/// transfer it missed in between when it gets one again.
class _TransferWatcher extends ValueNotifier<Transfer?> with CountedListeners {
  _TransferWatcher(this._store, this._key) : super(_store._latest(_key));

  final TransferStore _store;
  final String _key;

  @override
  void onFirstListener() {
    _store._watched.putIfAbsent(_key, () => {}).add(this);
    value = _store._latest(_key);
  }

  @override
  void onNoListeners() {
    final watchers = _store._watched[_key];
    watchers?.remove(this);
    if (watchers != null && watchers.isEmpty) {
      _store._watched.remove(_key);
    }
  }
}
