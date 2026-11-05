import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';

/// A connection to the session bus for desktop integration, made when there
/// is something to send and replaced when it turns out to be gone.
///
/// Desktop integration is a convenience, so nothing here throws when the bus
/// is missing: the work at hand is dropped, and the next work tries again.
/// That is also how a bus that starts late or a lost connection gets noticed,
/// which takes no polling. GTK's own connection ends the app along with the
/// bus, so a lost connection here is one that went on its own.
///
/// A [DBusClient] is only good for one connection: after a failed one, every
/// later call on it hangs. So each attempt gets a new client, and no failed
/// one is kept.
class LinuxSessionBus {
  /// [probedName] is what the first call of a connection asks the bus about,
  /// and has to be one a Flatpak bus proxy lets through. [onConnected] sets up
  /// a new connection, taking [listen] for its signals; [onLost] follows the
  /// end of one, or a failed attempt at one.
  LinuxSessionBus({
    required this._probedName,
    required this._onConnected,
    this._onLost,
    DBusClient Function()? connect,
  }) : _connect = connect ?? DBusClient.session;

  final String _probedName;
  final Future<void> Function(DBusClient client) _onConnected;
  final void Function()? _onLost;
  final DBusClient Function() _connect;

  DBusClient? _client;
  bool _isOpening = false;
  final List<StreamSubscription<void>> _subscriptions = [];

  /// Completes the calls left unanswered once this connection turns out to be
  /// gone, which the dbus client only reveals to the next call.
  Completer<void> _lost = Completer();

  bool get isConnected => _client != null;

  /// Makes a connection unless there is one.
  ///
  /// Returns at once while another attempt is under way: a peer that accepts
  /// the socket and then says nothing would hold everyone waiting for it
  /// forever. The attempt's own future has that risk, so nothing that has to
  /// finish, like the app's launch, may wait for it.
  Future<void> open() async {
    if (_client != null || _isOpening) {
      return;
    }
    _isOpening = true;
    final DBusClient? client;
    try {
      client = await _handshake();
    } finally {
      _isOpening = false;
    }
    if (client == null) {
      _onLost?.call();
      return;
    }
    _client = client;
    _lost = Completer();
    try {
      await _onConnected(client);
    } on Object catch (error) {
      if (!_isBusFailure(error)) {
        rethrow;
      }
      _discard(client);
    }
  }

  /// Connects with a plain call, as a signal subscription would connect in
  /// the background, where a failure could not be caught.
  Future<DBusClient?> _handshake() async {
    DBusClient? client;
    try {
      client = _connect();
      await client.nameHasOwner(_probedName);
      return client;
    } on Object catch (error) {
      if (!_isBusFailure(error)) {
        rethrow;
      }
      if (client != null) {
        unawaited(_closeQuietly(client));
      }
      return null;
    }
  }

  static bool _isBusFailure(Object error) =>
      _isConnectionGone(error) ||
      error is DBusMethodResponseException ||
      error is FormatException ||
      // How the dbus package reports an address it cannot connect to.
      error is String;

  static bool _isConnectionGone(Object error) =>
      error is DBusClosedException ||
      error is IOException ||
      // What a socket connection refused halfway through can end in.
      error is OSError;

  /// Keeps a subscription for as long as the connection it belongs to lasts.
  void listen<T>(Stream<T> stream, void Function(T event) onData) {
    _subscriptions.add(stream.listen(onData));
  }

  /// Runs [action] on the connection, making one if there is none, and
  /// returns its result. Null when it could not finish: there is no bus, the
  /// connection is still being made, or it went away with the call on it.
  ///
  /// An [action] that finds the connection gone runs once more on a new one,
  /// so whatever reveals a lost connection is not itself lost with it.
  Future<T?> run<T>(Future<T> Function(DBusClient client) action) async {
    await open();
    final attempt = await _attempt(action);
    if (!attempt.foundConnectionGone) {
      return attempt.result;
    }
    await open();
    return (await _attempt(action)).result;
  }

  /// Like [run] for what only makes sense on the present connection.
  Future<T?> runIfConnected<T>(
    Future<T> Function(DBusClient client) action,
  ) async => (await _attempt(action)).result;

  Future<({T? result, bool foundConnectionGone})> _attempt<T>(
    Future<T> Function(DBusClient client) action,
  ) async {
    final client = _client;
    if (client == null) {
      return (result: null, foundConnectionGone: false);
    }
    final lost = _lost.future.then<T?>((_) => null);
    try {
      final result = await Future.any([action(client), lost]);
      return (result: result, foundConnectionGone: false);
    } on Object catch (error) {
      if (!_isConnectionGone(error)) {
        rethrow;
      }
      _discard(client);
      return (result: null, foundConnectionGone: true);
    }
  }

  void _discard(DBusClient client) {
    if (!identical(_client, client)) {
      return;
    }
    _client = null;
    _lost.complete();
    final subscriptions = _subscriptions.toList(growable: false);
    _subscriptions.clear();
    unawaited(_closeQuietly(client, subscriptions));
    _onLost?.call();
  }

  /// Not awaited by anyone, as a call on a dying connection may never end.
  static Future<void> _closeQuietly(
    DBusClient client, [
    List<StreamSubscription<void>> subscriptions = const [],
  ]) async {
    try {
      await Future.wait(subscriptions.map((s) => s.cancel()));
      await client.close();
    } on Object catch (error) {
      if (!_isBusFailure(error)) {
        rethrow;
      }
    }
  }
}
