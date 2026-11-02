import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:meteor/models/account_info_store.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/file_downloads.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/services/notification_avatar.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/services/presence_store.dart';
import 'package:meteor/services/transfers.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/mxc_image.dart';

/// The one sign-out flow every "log out" action in the app goes through, and
/// the reset of account-scoped state that follows every `logged_out` event.
///
/// The reset is tied to the event rather than to [signOut] because Rust also
/// ends sessions on its own, when the server revokes the token or the account
/// is deactivated, and those must leave nothing behind either. Rust always
/// emits `logged_out` once the local session is gone, even if the homeserver
/// could not be told, so the UI never stays signed in to a dead session.
class SignOutController {
  SignOutController({
    required this._removePusher,
    required this._discardPushRegistration,
    Future<void> Function()? logout,
    Stream<void>? loggedOut,
    void Function()? resetAccountState,
    this._pusherRemovalBudget = const Duration(seconds: 5),
  }) : _logout = logout ?? Hub.logout,
       _loggedOut = loggedOut ?? HubEvents.loggedOut,
       _resetAccountState = resetAccountState ?? resetAccountScopedCaches;

  final Future<void> Function() _removePusher;
  final Future<void> Function() _discardPushRegistration;
  final Future<void> Function() _logout;
  final Stream<void> _loggedOut;
  final void Function() _resetAccountState;

  /// Removing the pusher is a courtesy (the homeserver drops a device's
  /// pushers on logout anyway) and the SDK retries it for a long time against
  /// a failing server, so it must never hold up leaving the account.
  final Duration _pusherRemovalBudget;
  StreamSubscription<void>? _subscription;
  Future<void>? _signingOut;

  void start() {
    _subscription ??= _loggedOut.listen((_) => _handleLoggedOut());
  }

  void dispose() {
    _subscription?.cancel();
    _subscription = null;
  }

  /// Signs this device out. Only a failure to end the local session throws;
  /// an unreachable homeserver does not. A request made while one is already
  /// running joins it instead of ending the session a second time.
  Future<void> signOut() {
    return _signingOut ??= _signOut().whenComplete(() => _signingOut = null);
  }

  Future<void> _signOut() async {
    try {
      await _removePusher().timeout(_pusherRemovalBudget);
    } on Object catch (error) {
      debugPrint('SignOutController: removing the pusher failed: $error');
    }
    await _logout();
  }

  void _handleLoggedOut() {
    _resetAccountState();
    unawaited(_discardPushRegistration());
  }
}

/// Clears every in-memory cache that holds data of the signed-out account.
void resetAccountScopedCaches() {
  AccountSession.end();
  AccountInfoStore.instance.clear();
  PresenceStore.instance.clear();
  MessageImageRepository.instance.clear();
  MxcImageCache.instance.clear();
  Avatar.clearCache();
  clearChatRoomCaches();
  NativeTimeline.clearDecodedMessages();
  ComposerDraftRegistry.instance.clear();
  FileDownloads.instance.clear();
  TransferStore.instance.clear();
  NotificationAvatarLoader.instance.clear();
  MatrixLinkRouter.instance.sessionEnded();
  // Images decoded from the account's media are keyed by their byte buffers,
  // which the next session never asks for again, so they would otherwise
  // occupy the image cache, together with the native buffers they hold,
  // until enough new images push them out.
  PaintingBinding.instance.imageCache
    ..clear()
    ..clearLiveImages();
}

/// Makes the app-wide [SignOutController] available below the app root.
class SignOutScope extends InheritedWidget {
  const SignOutScope({
    required this.controller,
    required super.child,
    super.key,
  });

  final SignOutController controller;

  static SignOutController of(BuildContext context) {
    final scope = context.getInheritedWidgetOfExactType<SignOutScope>();
    assert(scope != null, 'SignOutScope was not found in the widget tree.');
    return scope!.controller;
  }

  @override
  bool updateShouldNotify(SignOutScope oldWidget) =>
      controller != oldWidget.controller;
}
