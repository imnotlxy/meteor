import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:meteor/models/account_info_store.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/media_preview_policy.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/chat_backgrounds.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/file_downloads.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/services/notification_avatar.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/services/emoji_preferences.dart';
import 'package:meteor/services/presence_store.dart';
import 'package:meteor/services/typing_store.dart';
import 'package:meteor/services/transfers.dart';

/// The one sign-out flow every "log out" action in the app goes through, and
/// the reset of account-scoped state that follows every `logged_out` event.
///
/// The reset is tied to the event rather than to [signOut] because Rust also
/// ends sessions on its own, when the server revokes the token or the account
/// is deactivated, and those must leave nothing behind either. Rust always
/// emits `logged_out` once the local session is gone, even if the homeserver
/// could not be told, so the UI never stays signed in to a dead session.
///
/// Signing out of one of several accounts, or switching accounts, ends the
/// running session with `account_switching` instead, after which the next
/// account starts like a launch. The account state is reset then as well; the
/// push registration stays, as the next account registers the same endpoint.
///
/// A restored session that fails to start falls back to the login page with
/// `session_restored(false)` after its `session_restored(true)`. The account
/// state is reset then too, but the push registration is kept: the session
/// stays on disk and is restored again on the next launch.
class SignOutController {
  SignOutController({
    required this._removePusher,
    required this._discardPushRegistration,
    Future<void> Function()? logout,
    Stream<void>? loggedOut,
    Stream<bool>? sessionRestored,
    Stream<bool>? accountSwitching,
    void Function()? resetAccountState,
    this._pusherRemovalBudget = const Duration(seconds: 5),
  }) : _logout = logout ?? Hub.logout,
       _loggedOut = loggedOut ?? HubEvents.loggedOut,
       _sessionRestored = sessionRestored ?? HubEvents.sessionRestored,
       _accountSwitching = accountSwitching ?? HubEvents.accountSwitching,
       _resetAccountState = resetAccountState ?? resetAccountScopedCaches;

  final Future<void> Function() _removePusher;
  final Future<void> Function() _discardPushRegistration;
  final Future<void> Function() _logout;
  final Stream<void> _loggedOut;
  final Stream<bool> _sessionRestored;
  final Stream<bool> _accountSwitching;
  final void Function() _resetAccountState;

  /// Removing the pusher is a courtesy (the homeserver drops a device's
  /// pushers on logout anyway) and a rate limited request waits for as long
  /// as the server asks, so it must never hold up leaving the account.
  final Duration _pusherRemovalBudget;
  StreamSubscription<void>? _subscription;
  StreamSubscription<bool>? _restoreSubscription;
  StreamSubscription<bool>? _switchSubscription;
  Future<void>? _signingOut;
  bool _hasRestoredSession = false;

  void start() {
    _subscription ??= _loggedOut.listen((_) => _handleLoggedOut());
    _restoreSubscription ??= _sessionRestored.listen(_handleSessionRestored);
    _switchSubscription ??= _accountSwitching.listen(
      (_) => _handleAccountSwitching(),
    );
  }

  void dispose() {
    _switchSubscription?.cancel();
    _switchSubscription = null;
    _subscription?.cancel();
    _subscription = null;
    _restoreSubscription?.cancel();
    _restoreSubscription = null;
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
    _hasRestoredSession = false;
    _resetAccountState();
    unawaited(_discardPushRegistration());
  }

  void _handleAccountSwitching() {
    _hasRestoredSession = false;
    _resetAccountState();
  }

  void _handleSessionRestored(bool restored) {
    final fellBack = _hasRestoredSession && !restored;
    _hasRestoredSession = restored;
    if (fellBack) {
      _resetAccountState();
    }
  }
}

/// Clears every in-memory cache that holds data of the signed-out account.
void resetAccountScopedCaches() {
  AccountSession.end();
  AccountInfoStore.instance.clear();
  PresenceStore.instance.clear();
  TypingStore.instance.clear();
  EmojiPreferences.instance.clear();
  MediaPreviewPolicy.instance.clear();
  ChatBackgroundStore.instance.clear();
  MediaByteCache.instance.clear();
  clearChatRoomCaches();
  NativeTimeline.clearSessionState();
  unawaited(ComposerDraftRegistry.instance.clear());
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
