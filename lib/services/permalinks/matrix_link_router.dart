import 'package:flutter/foundation.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';

/// What opens a [MatrixLink]: the signed-in app shell, which knows the
/// rooms and owns navigation.
abstract interface class MatrixLinkHandler {
  void openRoomLink(MatrixRoomLink link);

  void openUserLink(MatrixUserLink link);
}

/// The single entry point for opening Matrix links, whether tapped in a
/// message or handed to the app from outside.
///
/// A link that arrives while no [MatrixLinkHandler] is attached, e.g. before
/// the session is restored, is kept and opened once one attaches; only the
/// latest such link is kept. One kept while signed out, such as a link the
/// app was launched with, waits for whichever account signs in next; once a
/// session has started, the kept link is that session's and is dropped when
/// it ends, so another account never opens it.
class MatrixLinkRouter {
  static final MatrixLinkRouter instance = MatrixLinkRouter();

  @visibleForTesting
  MatrixLinkRouter();

  MatrixLinkHandler? _handler;
  final _pendingLink = ValueNotifier<MatrixLink?>(null);
  bool _hasSession = false;

  /// The link kept until a handler attaches, if any.
  ValueListenable<MatrixLink?> get pendingLink => _pendingLink;

  /// Opens [url] in the app when it is a Matrix link, and returns whether it
  /// was one; any other URL is left to the caller.
  bool openUrl(String url) {
    final link = MatrixLink.tryParse(url);
    if (link == null) {
      return false;
    }
    open(link);
    return true;
  }

  void open(MatrixLink link) {
    final handler = _handler;
    if (handler == null) {
      _pendingLink.value = link;
      return;
    }
    _deliver(handler, link);
  }

  /// Called when an account signs in or its session is restored.
  void sessionStarted() {
    _hasSession = true;
  }

  /// Called when the session ends or could not be restored.
  void sessionEnded() {
    if (_hasSession) {
      _pendingLink.value = null;
    }
    _hasSession = false;
  }

  void attach(MatrixLinkHandler handler) {
    _handler = handler;
    final pendingLink = _pendingLink.value;
    _pendingLink.value = null;
    if (pendingLink != null) {
      _deliver(handler, pendingLink);
    }
  }

  void detach(MatrixLinkHandler handler) {
    if (identical(_handler, handler)) {
      _handler = null;
    }
  }

  static void _deliver(MatrixLinkHandler handler, MatrixLink link) {
    switch (link) {
      case final MatrixRoomLink link:
        handler.openRoomLink(link);
      case final MatrixUserLink link:
        handler.openUserLink(link);
    }
  }
}
