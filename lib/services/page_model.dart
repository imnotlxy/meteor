import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:meteor/services/native/hub.dart';

/// What a page loads from Rust, with the outcome of its latest load.
///
/// Loads may overlap and answer out of order: only the answer of the one
/// started last is taken, and none once the value came [take]n from somewhere
/// else, such as an event, or the owner was disposed. The value stays while
/// it is loaded again and when that fails, and the failure stays until the
/// next answer; what of the three a page shows is up to the page.
///
/// A load the end of the session cut short ([HubException.isSessionEnd]) is
/// no failure: its answer is taken by nobody, and the page, which is on its
/// way out, stays as it was.
class Loaded<T> {
  Loaded._(this._owner, this._load, this._onLoaded);

  final PageModel<Object?> _owner;
  final Future<T> Function() _load;

  /// Hears each value [load] takes, before the listeners do: what a model
  /// keeps beside the value changes with the answers that count, and with
  /// no other.
  final void Function(T value)? _onLoaded;
  int _latest = 0;
  bool _isLoading = false;
  T? _value;
  bool _hasValue = false;
  HubException? _error;

  /// What was loaded last, `null` until then.
  T? get value => _value;

  /// Whether anything was loaded yet, which a `null` [value] alone cannot
  /// tell where `null` is a value.
  bool get hasValue => _hasValue;

  /// Why the latest load failed, `null` once one succeeded after it.
  HubException? get error => _error;

  /// Whether the load that counts is still on its way.
  bool get isLoading => _isLoading;

  /// Asks again, or asks [request] in its place this once, such as for the
  /// next page of a list that comes back whole. Completes with whether this
  /// load's answer was taken, be it a value or a failure.
  Future<bool> load([Future<T> Function()? request]) async {
    if (_owner.isDisposed) {
      return false;
    }
    final asked = ++_latest;
    _isLoading = true;
    _owner._changed();
    T? value;
    HubException? error;
    try {
      value = await (request ?? _load)();
    } on HubException catch (failure) {
      error = failure;
    }
    if (_owner.isDisposed ||
        asked != _latest ||
        (error?.isSessionEnd ?? false)) {
      return false;
    }
    _isLoading = false;
    if (error == null) {
      _value = value as T;
      _hasValue = true;
      _onLoaded?.call(value);
    }
    _error = error;
    _owner._changed();
    return true;
  }

  /// Takes a value that came another way than by [load], like with an event
  /// or as the result of a change. A load on its way no longer counts, as
  /// what it brings may be older.
  void take(T value) {
    if (_owner.isDisposed) {
      return;
    }
    _latest++;
    _isLoading = false;
    _value = value;
    _hasValue = true;
    _error = null;
    _owner._changed();
  }

  /// Makes the load on its way not count, without a value to take: what it
  /// would bring is known to be out of date.
  void invalidate() {
    if (_owner.isDisposed) {
      return;
    }
    _latest++;
    if (_isLoading) {
      _isLoading = false;
      _owner._changed();
    }
  }
}

/// The changes a page has under way, by what each one changes, so that the
/// same thing is not changed twice at once, as by a second tap, and the
/// page can show which ones are busy.
class PendingChanges<K> {
  PendingChanges._(this._owner);

  final PageModel<Object?> _owner;
  final Set<K> _keys = {};

  bool contains(K key) => _keys.contains(key);

  /// What is being changed now, for a widget that takes them all.
  Set<K> get keys => UnmodifiableSetView(_keys);

  bool get isEmpty => _keys.isEmpty;

  bool get isNotEmpty => _keys.isNotEmpty;

  /// Runs [change] unless one of [key] is running. With one running, with
  /// the page gone by the time it ends, or with the session over by then,
  /// the outcome [ChangeOutcome.wasDropped]: nobody is to hear of it, as a
  /// failure or otherwise.
  Future<ChangeOutcome<V>> run<V>(K key, Future<V> Function() change) async {
    if (_owner.isDisposed || !_keys.add(key)) {
      return const ChangeOutcome._dropped();
    }
    _owner._changed();
    V? value;
    HubException? error;
    try {
      value = await change();
    } on HubException catch (failure) {
      error = failure;
    } finally {
      // Also when the change threw something else, which goes on to the
      // caller: it is no longer under way.
      _keys.remove(key);
      _owner._changed();
    }
    if (_owner.isDisposed) {
      return const ChangeOutcome._dropped();
    }
    if (error == null) {
      return ChangeOutcome._done(value as V);
    }
    return error.isSessionEnd
        ? const ChangeOutcome._sessionEnded()
        : ChangeOutcome._failed(error);
  }
}

/// How a change of [PendingChanges.run] ended.
final class ChangeOutcome<V> {
  const ChangeOutcome._dropped()
    : isDone = false,
      value = null,
      error = null,
      sessionEnded = false;

  const ChangeOutcome._done(V this.value)
    : isDone = true,
      error = null,
      sessionEnded = false;

  const ChangeOutcome._failed(HubException this.error)
    : isDone = false,
      value = null,
      sessionEnded = false;

  const ChangeOutcome._sessionEnded()
    : isDone = false,
      value = null,
      error = null,
      sessionEnded = true;

  /// Whether the change went through.
  final bool isDone;

  /// What the change answered with, when [isDone].
  final V? value;

  /// Why it failed; `null` also when it did not run or nobody is left to
  /// hear of it. Never that the session ended, which is [sessionEnded].
  final HubException? error;

  /// The session ended before the answer came, which says nothing of
  /// whether the account took the change: for the few models that have
  /// something to put back or to close then. It [wasDropped] as well.
  final bool sessionEnded;

  /// Neither done nor failed: a change of the same thing was running, the
  /// page went meanwhile or the session ended.
  bool get wasDropped => !isDone && error == null;
}

/// What a page shows and does, apart from its widgets: it loads, follows
/// events and carries out the user's changes, and tells its listeners when
/// what they show may have changed.
///
/// A page makes one in `initState` from the commands and events of its
/// account, rebuilds when it notifies, and disposes it. What the user is to
/// be told beyond that, a failed change or one that went through, goes to
/// [onReport] as a [R] of the page's own, which the page words and shows
/// through the helpers for error and notice snackbars. So a model needs no
/// `BuildContext`, and its tests no widget.
///
/// Nothing reaches the listeners or [onReport] after [dispose]: an answer
/// that comes late changes nothing. Neither does one the end of the session
/// cut short, which can come while the page is still there: [Loaded] and
/// [PendingChanges] drop it rather than take it for a failure.
abstract class PageModel<R> extends ChangeNotifier {
  final List<StreamSubscription<Object?>> _subscriptions = [];
  bool _isDisposed = false;

  /// Hears what the user is to be told, with the failure when it is one.
  void Function(R report, HubException? error)? onReport;

  bool get isDisposed => _isDisposed;

  /// Something loaded with [load], which is not asked until
  /// [Loaded.load] is. [onLoaded] hears each value a load brought that was
  /// taken, which is where a load changes anything else: [load] itself only
  /// reads, as its answer may come too late to count.
  @protected
  Loaded<T> loaded<T>(
    Future<T> Function() load, {
    void Function(T value)? onLoaded,
  }) => Loaded._(this, load, onLoaded);

  /// The changes under way, by a key of the model's choice.
  @protected
  PendingChanges<K> pendingChanges<K>() => PendingChanges._(this);

  /// Hears [events] until [dispose].
  @protected
  void follow<E>(Stream<E> events, void Function(E event) onEvent) {
    _subscriptions.add(
      events.listen((event) {
        if (!_isDisposed) {
          onEvent(event);
        }
      }),
    );
  }

  /// Changes what the page shows, then tells the listeners; nothing once
  /// disposed.
  @protected
  void update(VoidCallback change) {
    if (_isDisposed) {
      return;
    }
    change();
    notifyListeners();
  }

  /// Tells the user of [what] through [onReport], unless disposed.
  @protected
  void report(R what, [HubException? error]) {
    if (!_isDisposed) {
      onReport?.call(what, error);
    }
  }

  void _changed() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    onReport = null;
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    super.dispose();
  }
}
