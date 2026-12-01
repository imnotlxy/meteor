import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:meteor/models/account_info_store.dart';
import 'package:meteor/services/chat_backgrounds.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/emoji_preferences.dart';
import 'package:meteor/services/file_downloads.dart';
import 'package:meteor/services/media_preview_policy.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/services/presence_store.dart';
import 'package:meteor/services/transfers.dart';
import 'package:meteor/services/typing_store.dart';

/// Everything the user interface holds of one account for one session: its
/// commands, its events, and the stores and caches filled from them.
///
/// The app makes one when a session starts and disposes it when the session
/// ends, whether by a sign-out, a switch to another account or a restore
/// that fell through. Nothing of it is reused: the next session, also of the
/// same account, gets a new one. From then on [hub] fails every command,
/// whatever Rust answers, and [events] carries nothing, so
/// what a store or a page does with an answer needs no check of its own for
/// the session it asked in. What goes on without an answer, such as a file
/// being written, asks [isDisposed].
///
/// Only the account in front has one. The accounts that run behind it on a
/// desktop reach the user through what is not part of a scope: the unread
/// totals of the account switcher, notifications and calls.
///
/// Widgets get theirs with [AccountScope.of]; see [AccountScoped] and
/// [AccountScopeOfContext].
final class AccountScope {
  AccountScope(this.accountId);

  /// The account, `null` only under a stand-in for Rust that names none.
  final String? accountId;

  /// The commands of this account, also once another one is in front, until
  /// the session ends.
  late final AccountHub hub = SessionHub(accountId, isOver: () => _isDisposed);

  /// What this account emits until the session ends, and nothing of any
  /// other.
  late final AccountEvents events = hub.events;

  late final AccountInfoStore accountInfo = _own(
    AccountInfoStore(hub),
    (store) => store.dispose(),
  );
  late final PresenceStore presence = _own(
    PresenceStore(hub, events),
    (store) => store.dispose(),
  );
  late final TypingStore typing = _own(
    TypingStore(hub, events),
    (store) => store.dispose(),
  );
  late final EmojiPreferences emoji = _own(
    EmojiPreferences(hub, events),
    (store) => store.dispose(),
  );
  late final MediaPreviewPolicy mediaPreviews = _own(
    MediaPreviewPolicy(hub, events),
    (store) => store.end(),
  );
  late final ChatBackgroundStore chatBackgrounds = _own(
    ChatBackgroundStore(hub),
    (store) => store.end(),
  );
  late final TransferStore transfers = _own(
    TransferStore(hub, events),
    (store) => store.end(),
  );
  late FileDownloads downloads = _own(
    FileDownloads(store: transfers, startDownload: _startDownload),
    (downloads) => downloads.dispose(),
  );

  /// A download to a temporary file is for the session that exports it
  /// alone, so one that starts as the session ends is given up. One to
  /// where the user chose goes on, as the user asked for the file.
  Future<String> _startDownload({
    required String roomId,
    required String fileSource,
    required String destinationPath,
    required String fileName,
    int? declaredSize,
  }) => hub.acquire(
    (account) => account.startFileDownload(
      roomId: roomId,
      fileSource: fileSource,
      destinationPath: destinationPath,
      fileName: fileName,
      declaredSize: declaredSize,
    ),
    release: (transferId) {
      if (downloads.exportsDownloads) {
        hub.windDown((account) => account.cancelTransfer(transferId));
      }
    },
  );

  /// Saves files another way, where a test has no system to save them to.
  @visibleForTesting
  set downloadsForTesting(FileDownloads downloads) =>
      this.downloads = _own(downloads, (downloads) => downloads.dispose());
  late final ComposerDraftRegistry drafts = _own(
    ComposerDraftRegistry(HubComposerDraftBackend(hub)),
    (drafts) => unawaited(drafts.clear()),
  );

  final Map<AccountPart<Object>, Object> _parts = {};

  /// In the order they were made, which [dispose] ends them in: a store made
  /// for another one, like the downloads for the transfers, is made after it
  /// and lets go of it first.
  final List<void Function()> _disposers = [];
  bool _isDisposed = false;

  /// Whether the session this belongs to has ended.
  bool get isDisposed => _isDisposed;

  /// Starts what follows the account from the start of its session, and
  /// loads what Rust already knows of it. A stand-in for Rust in a test gets
  /// a scope that is not started, whose stores ask for nothing on their own.
  void start() {
    assert(!_isDisposed);
    presence.start();
    typing.start();
    emoji.start();
    unawaited(emoji.reload());
    mediaPreviews.start();
    unawaited(mediaPreviews.reload());
    transfers.start();
    chatBackgrounds.start();
  }

  /// [part] of this account, made when first asked for.
  T part<T extends Object>(AccountPart<T> part) =>
      (_parts[part] ??= _own<T>(part._create(this), part._dispose)) as T;

  /// A timeline of this account read from Rust. It is closed by whoever
  /// opened it, also after the session, so it asks the account as such.
  NativeTimeline timeline(
    String roomId, {
    String? threadRootEventId,
    String? focusedEventId,
  }) => NativeTimeline(
    roomId,
    threadRootEventId: threadRootEventId,
    focusedEventId: focusedEventId,
    hub: AccountHub(accountId),
  );

  /// Ends everything made here. The objects stay usable for what is still
  /// on screen for a moment, but hold and follow nothing any more.
  void dispose() {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    for (final dispose in _disposers.reversed.toList()) {
      dispose();
    }
    _disposers.clear();
    _parts.clear();
  }

  T _own<T extends Object>(T made, void Function(T)? dispose) {
    if (dispose != null) {
      if (_isDisposed) {
        // Made for an answer that came late: it never gets to hold anything.
        dispose(made);
      } else {
        _disposers.add(() => dispose(made));
      }
    }
    return made;
  }

  /// The scope of the session [context] is shown in. Throws where there is
  /// none, as outside of a session: nothing falls back to whichever account
  /// is in front.
  static AccountScope of(BuildContext context) {
    final scope = maybeOf(context);
    if (scope == null) {
      throw FlutterError.fromParts([
        ErrorSummary('No AccountScope above ${context.widget.runtimeType}.'),
        ErrorDescription(
          'Only what is shown within a signed-in session has an account. '
          'Routes get the scope from the AccountScopeProvider around the '
          "app's navigator, and the room list from the one around itself.",
        ),
      ]);
    }
    return scope;
  }

  /// As [of], or `null` outside of a session, for the few widgets that also
  /// show there, like the list of the accounts to sign in to again.
  static AccountScope? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AccountScopeProvider>()?.scope ??
      _ofStandIn();

  static (MeteorNative?, AccountScope)? _standIn;

  /// Whether a widget without a scope above it gets [forTesting] under a
  /// stand-in for Rust. A test turns it off to see what the app does.
  @visibleForTesting
  static bool lendsToTests = true;

  /// The scope tests get that pump widgets without the app around them, or
  /// use an account's stores without any widget: one for each stand-in for
  /// Rust, which is a Rust of its own. What a test sets up before it puts
  /// its stand-in in place goes on with that stand-in. Not started.
  @visibleForTesting
  static AccountScope get forTesting => _ofStandIn()!;

  /// Ends the session of [forTesting], as a sign-out would. Whoever asks
  /// next gets a new one.
  @visibleForTesting
  static void endForTesting() {
    _standIn?.$2.dispose();
    _standIn = null;
  }

  static AccountScope? _ofStandIn() {
    final native = MeteorNative.instanceIfInitialized;
    if (!lendsToTests || (native != null && !native.isStandIn)) {
      return null;
    }
    final current = _standIn;
    if (current != null) {
      if (identical(current.$1, native)) {
        return current.$2;
      }
      if (current.$1 == null) {
        _standIn = (native, current.$2);
        return current.$2;
      }
      current.$2.dispose();
    }
    final scope = AccountScope(native?.foregroundAccountId);
    _standIn = (native, scope);
    return scope;
  }
}

/// A cache a part of the user interface keeps for an account, declared next
/// to its class and found through the account's scope:
///
/// ```dart
/// static final of = AccountPart<SpoilerReveals>((_) => SpoilerReveals._());
/// ...
/// account.part(SpoilerReveals.of).isRevealed(id)
/// ```
///
/// It is made when first asked for and dropped with the scope, after
/// [dispose] if it has anything to end.
final class AccountPart<T extends Object> {
  AccountPart(this._create, {this._dispose});

  final T Function(AccountScope account) _create;
  final void Function(T part)? _dispose;
}

/// Gives the widgets below it the [scope] of the session they are shown in.
///
/// The app has two: one around its navigator with the session that runs,
/// which every route, dialog, sheet and overlay finds, and one around each
/// session's room list, so that a room list that is still fading out when
/// the next session starts keeps its own.
class AccountScopeProvider extends InheritedWidget {
  const AccountScopeProvider({
    required this.scope,
    required super.child,
    super.key,
  });

  /// `null` hides a scope further up, for what is shown outside of any
  /// session.
  final AccountScope? scope;

  @override
  bool updateShouldNotify(AccountScopeProvider oldWidget) =>
      !identical(scope, oldWidget.scope);
}

/// The account of the session a widget is built in, for widgets without a
/// state of their own. Read where it is used, never kept.
extension AccountScopeOfContext on BuildContext {
  AccountScope get account => AccountScope.of(this);
}

/// Gives a [State] the account of the session it was made in, which it
/// keeps: what it asks after its session ended goes to the account it
/// asked about before, and what it hears is only ever that account's.
mixin AccountScoped<T extends StatefulWidget> on State<T> {
  late final AccountScope account = AccountScope.of(context);

  /// The commands of [account].
  AccountHub get hub => account.hub;

  /// The events of [account].
  AccountEvents get hubEvents => account.events;

  @override
  void initState() {
    super.initState();
    // Looked up while the element is active: the first use may be in
    // `dispose`, where a look-up is no longer allowed.
    account;
  }
}
