import 'dart:async';
import 'dart:typed_data';

import 'package:meteor/models/account_summary.dart';
import 'package:meteor/models/generated/error.g.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/media_file.dart';
import 'package:meteor/models/shared_content.dart';
import 'package:meteor/models/timeline_lifecycle.dart';
import 'package:meteor/services/native/generated/event_names.g.dart';
import 'package:meteor/services/native/generated/models.g.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/room_list_reader.dart';

export 'package:meteor/models/generated/error.g.dart' show HubErrorCode;
export 'package:meteor/models/generated/events.g.dart'
    show LoginCompleted, TimelineChanged;
export 'package:meteor/models/generated/verification.g.dart'
    show RoomKeyDownload, RoomKeyDownloadStatus;

part 'generated/account.g.dart';
part 'generated/app.g.dart';
part 'generated/calls.g.dart';
part 'generated/desktop.g.dart';
part 'generated/encryption.g.dart';
part 'generated/events.g.dart';
part 'generated/media.g.dart';
part 'generated/messages.g.dart';
part 'generated/push.g.dart';
part 'generated/rooms.g.dart';
part 'generated/search.g.dart';
part 'generated/session.g.dart';
part 'generated/share.g.dart';
part 'generated/timeline.g.dart';

/// Ends a command once its answer no longer matters. A search that the server
/// keeps failing goes on until then, so whoever starts one has to cancel it.
class CommandCancellation {
  /// Hears of every failure the command goes on from, which [cancel] or its
  /// answer ends.
  final void Function(HubException failure)? onTrouble;

  CommandCancellation({this.onTrouble});

  MeteorNative? _native;
  int? _requestId;
  bool _isCancelled = false;

  bool get isCancelled => _isCancelled;

  void cancel() {
    _isCancelled = true;
    final requestId = _requestId;
    if (requestId != null) {
      _native?.cancelCommand(requestId);
    }
  }

  /// Ends the command's wait for its next attempt, unless the server asked
  /// for that wait.
  void retryNow() {
    final requestId = _requestId;
    if (requestId != null) {
      _native?.retryCommand(requestId);
    }
  }

  void _attach(MeteorNative native, int requestId) {
    _native = native;
    _requestId = requestId;
    if (_isCancelled) {
      native.cancelCommand(requestId);
    }
  }
}

/// The commands a page leaves running, to give up on them when it goes.
class PageCommands {
  final Set<CommandCancellation> _running = {};

  Future<T> run<T>(Future<T> Function(CommandCancellation) command) async {
    final cancellation = CommandCancellation();
    _running.add(cancellation);
    try {
      return await command(cancellation);
    } finally {
      _running.remove(cancellation);
    }
  }

  void cancelAll() {
    for (final cancellation in _running) {
      cancellation.cancel();
    }
  }
}

/// Sends commands to the Rust hub on behalf of [accountId], for the methods
/// of the generated parts to go through. Failures surface as [HubException].
abstract base class CommandRunner {
  const CommandRunner();

  /// The account the commands run on. Rust answers commands without one as
  /// it does while signed out, so that they can't reach an account their
  /// caller has not heard of yet.
  String? get accountId;

  /// Whether whoever asks through this still takes answers; see
  /// [SessionHub].
  bool get _isOpen => true;

  Future<NativeCommandResult> _run(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    CommandCancellation? cancellation,
  ]) async {
    final native = MeteorNative.instance;
    final (answer, requestId) = native.reachableCommand(
      name,
      args,
      payload,
      accountId,
    );
    cancellation?._attach(native, requestId);
    final onTrouble = cancellation?.onTrouble;
    final troubles = onTrouble == null
        ? null
        : native.events
              .where((event) => event.name == HubEventNames.commandTrouble)
              .map((event) => event.payload as JsonMap)
              .where((trouble) => trouble['requestId'] == requestId)
              .listen(
                (trouble) => onTrouble(
                  HubException(
                    trouble['message'] as String,
                    code: HubErrorCode.fromJson(trouble['errorCode'] as String),
                  ),
                ),
              );
    final result = await answer;
    unawaited(troubles?.cancel());
    if (!_isOpen) {
      throw const HubException._sessionOver();
    }
    if (!result.ok) {
      throw HubException.fromResult(name, result);
    }
    return result;
  }

  Future<void> _call(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    CommandCancellation? cancellation,
  ]) async {
    await _run(name, args, payload, cancellation);
  }

  /// Media commands answer with raw bytes; an empty buffer means "no media".
  Future<Uint8List?> _bytes(String name, Map<String, Object?> args) async {
    final result = await _run(name, args);
    final bytes = result.bytes;
    return bytes == null || bytes.isEmpty ? null : bytes;
  }
}

/// The typed commands of an account, over the Rust hub.
///
/// Every command of `native/hub/src/ffi/commands/table.rs` has a method in
/// the mixin of its domain, written by `just ffi-gen`. What is here gives a
/// few of them the shape the user interface asks in. The message list itself
/// is read synchronously through `NativeTimeline`.
abstract base class AccountCommands extends CommandRunner
    with
        SessionCommandsOfRust,
        RoomsCommandsOfRust,
        MessagesCommandsOfRust,
        TimelineCommandsOfRust,
        EncryptionCommandsOfRust,
        MediaCommandsOfRust,
        AccountCommandsOfRust,
        SearchCommandsOfRust,
        CallsCommandsOfRust,
        PushCommandsOfRust,
        DesktopCommandsOfRust {
  const AccountCommands();

  /// The room list as it is now, read without waiting; `null` while there
  /// is no account to read it of.
  List<RoomSummary>? roomList() => RoomListReader.of(accountId).read();

  /// Writes each room's place among the favourites, [orders] mapping room
  /// IDs to their new `m.favourite` tag order.
  Future<void> setRoomFavouriteOrders(
    Map<String, double> orders, {
    CommandCancellation? cancellation,
  }) => setRoomFavouriteOrderList(
    orders: [
      for (final MapEntry(key: roomId, value: order) in orders.entries)
        FavouriteOrder(roomId: roomId, order: order),
    ],
    cancellation: cancellation,
  );

  Future<JoinSpaceRoomOutcome> joinSpaceRoom(SpaceRoom room) =>
      joinSpaceRoomById(
        roomId: room.roomId,
        via: room.via,
        joinAction: room.joinAction,
      );

  /// Sets our presence on the server and announces it with every sync.
  Future<void> setOwnPresence(PresenceState presence) {
    assert(presence != PresenceState.unknown);
    return setOwnPresenceByName(presence: presence.name);
  }

  Future<AccountProfile> updateAccountProfile({
    String? displayName,
    AvatarChange avatar = const KeepAvatar(),
  }) => updateAccountProfileWith(
    displayName: displayName,
    avatar: avatar,
    bytes: switch (avatar) {
      ReplaceAvatar(:final bytes) => bytes,
      KeepAvatar() || RemoveAvatar() => null,
    },
  );

  /// Returns a local, decrypted copy of a message's media for playing it,
  /// fetching it first unless it is cached. The cache keeps the copy until
  /// the lease is released, which the caller does once its player is done
  /// with it. Progress arrives on [HubEvents.mediaFileProgress]. [fileName]
  /// and [mimeType] give the copy the extension some players go by. A file
  /// turning out larger than [maxBytes], whatever [declaredSize] said, is
  /// not fetched further and throws [HubErrorCode.tooLarge].
  Future<MediaFileLease> mediaFile({
    required String roomId,
    required String mediaSource,
    String? fileName,
    String? mimeType,
    int? declaredSize,
    int? maxBytes,
  }) async {
    // The lease outlives the switch that ends the player holding it, and it
    // is only the account that gave it out that can take it back.
    final account = AccountHub(accountId);
    // Whether the cache still knows the lease is nothing its holder can
    // do anything about.
    void release(MediaFileGrant granted) => unawaited(
      account
          .messageMediaFileRelease(lease: granted.lease)
          .then<void>((_) {}, onError: (_) {}),
    );
    final granted = await acquire(
      (account) => account.messageMediaFile(
        roomId: roomId,
        mediaSource: mediaSource,
        fileName: fileName,
        mimeType: mimeType,
        declaredSize: declaredSize,
        maxBytes: maxBytes,
      ),
      release: release,
    );
    return MediaFileLease(granted.path, () => release(granted));
  }

  /// Asks [open] for something that stays held until it is given back, like
  /// a lease or an attempt that goes on until cancelled, and gives it to
  /// [release] at once when the session ended meanwhile, before failing as
  /// every command does then: the answer names what only its caller can let
  /// go of, so it is never dropped unread. Both ask the account as such.
  Future<T> acquire<T>(
    Future<T> Function(AccountHub account) open, {
    required void Function(T held) release,
  }) async {
    final held = await open(AccountHub(accountId));
    if (!_isOpen) {
      release(held);
      throw const HubException._sessionOver();
    }
    return held;
  }

  /// Sends what nobody waits for the answer of, as a page does when it
  /// goes: closing, cancelling, giving back. It reaches the account also
  /// after the session ended, and that the account has no session any more
  /// is no failure of it. Any other failure is as unhandled as that of a
  /// command nobody awaits.
  void windDown(Future<void> Function(AccountHub account) command) {
    unawaited(
      command(
        AccountHub(accountId),
      ).onError<HubException>((_, _) {}, test: (error) => error.isSessionEnd),
    );
  }
}

/// One account's commands, whichever account is in front. A caller that must
/// stay with its account across a switch holds on to one of these.
final class AccountHub extends AccountCommands {
  const AccountHub(this.accountId);

  @override
  final String? accountId;

  /// Everything this account emits.
  AccountEvents get events => AccountEvents(accountId);
}

/// One account's commands for one session of the user interface, which
/// [isOver] tells the end of.
///
/// From then on every command fails with [HubErrorCode.sessionEnded], as
/// Rust fails those sent to an account without a session, whatever Rust
/// answered: nothing that waits for an answer goes on as if the session
/// still ran, in whichever store or page it is. The command is still sent,
/// to this account and never to the one in front by then, as what a page
/// asks while it goes, like closing what it had open, is to reach an
/// account that runs on behind the next one.
///
/// What follows from that for whoever asks:
///
/// 1. An answer dropped is no failure. [HubException.isSessionEnd] is told
///    to nobody: no snackbar, no error in the page, nothing to retry. The
///    error snackbars and the page models (`PageModel`) see to that
///    themselves; a page that shows a failure in its own way asks first.
/// 2. A command nobody waits for goes through [windDown], so that the
///    failure every command ends in by then has someone to take it.
/// 3. A command whose answer is something to give back, such as a lease, an
///    attempt or a flow that runs until cancelled, goes through [acquire],
///    which gives it back when the session ended before failing.
/// 4. What is closed by whoever opened it, whenever that is, asks the
///    account as such ([AccountHub]) from the start, as timelines do.
final class SessionHub extends AccountHub {
  const SessionHub(super.accountId, {required this.isOver});

  final bool Function() isOver;

  @override
  bool get _isOpen => !isOver();

  @override
  AccountEvents get events => AccountEvents._until(accountId, isOver);
}

const _noAccount = AccountHub(null);

/// What the share extension asks, in its own process beside the app with no
/// account running: each command names the app's data directory, and the
/// account it is about.
final class ShareHub extends AccountCommands with ShareCommandsOfRust {
  const ShareHub(this.dataDir);

  final String dataDir;

  @override
  String? get accountId => null;

  /// The signed-in accounts, the one the app shows first.
  Future<List<AccountSummary>> accounts() async =>
      (await shareAccounts(dataDir: dataDir)).accounts;

  /// The rooms of [account] as they were last stored, without asking the
  /// server.
  Future<ShareRooms> rooms(String account) =>
      shareRooms(dataDir: dataDir, account: account);

  /// The rooms of [account] as the server has them now. Fails without the
  /// server, which leaves what [rooms] gives as it was.
  Future<ShareRooms> refreshRooms(String account) =>
      shareRefreshRooms(dataDir: dataDir, account: account);

  /// The file of an avatar's thumbnail, `null` if it can't be had.
  Future<String?> avatar(String account, String url) =>
      shareAvatar(dataDir: dataDir, account: account, url: url);

  /// Sends [text] and [files] to [roomId] and completes once all of it is
  /// through; [HubEvents.shareProgress] tells how far it is. After a failure
  /// the same [shareId] sends only what is still missing. [cancel] ends it
  /// with [HubErrorCode.cancelled].
  Future<void> send({
    required String shareId,
    required String account,
    required String roomId,
    String? text,
    List<SharedFile> files = const [],
  }) => shareSend(
    dataDir: dataDir,
    shareId: shareId,
    account: account,
    roomId: roomId,
    text: text,
    files: [
      for (final file in files)
        ShareFileArgs(
          path: file.path,
          fileName: file.name,
          mimeType: file.mimeType ?? 'application/octet-stream',
          width: file.width,
          height: file.height,
          durationMillis: file.durationMillis,
          isAnimated: file.isAnimated,
          thumbnail: switch (file.thumbnail) {
            final thumbnail? => ShareThumbnailArgs(
              path: thumbnail.path,
              mimeType: thumbnail.mimeType,
              width: thumbnail.width,
              height: thumbnail.height,
            ),
            null => null,
          },
        ),
    ],
  );

  Future<void> cancel(String shareId) => shareCancel(shareId: shareId);

  /// Lets go of every account once no share is under way, so that the
  /// process can end.
  Future<void> close() => shareClose();
}

/// The commands of whichever account is in front when they are called, and
/// those of the app as a whole, which belong to no account.
final class ForegroundHub extends AccountCommands with AppCommandsOfRust {
  const ForegroundHub._();

  @override
  String? get accountId => MeteorNative.instance.foregroundAccountId;

  /// The account in front now, also after it stopped being in front.
  AccountHub get current => AccountHub(accountId);

  /// Every account signed in on this device, in the order they were added.
  Future<List<AccountSummary>> listAccounts() async =>
      (await accountList())?.accounts ?? const [];
}

/// The entry point for the user interface, which shows one account at a time.
///
/// An instance rather than a class of static methods, so that [AccountHub]
/// shares every command with it.
// ignore: constant_identifier_names
const Hub = ForegroundHub._();

/// Where the streams of the generated parts get their events from: those
/// [_carries] lets through, each decoded once however many listen.
abstract base class HubEventSource {
  const HubEventSource();

  /// Each event's model, decoded by its first subscriber and shared with the
  /// others: the room list alone has several at once, which would otherwise
  /// each decode every room again.
  static final _decodedByName = <String, Expando<Object>>{};

  bool _carries(NativeEvent event);

  Stream<T> _on<T>(String name, T Function(Object? payload) decode) =>
      _onEvent(name, (event) => decode(event.payload));

  Stream<T> _onEvent<T>(String name, T Function(NativeEvent event) decode) {
    final decoded = _decodedByName[name] ??= Expando<Object>(name);
    return MeteorNative.instance.events
        .where((event) => event.name == name && _carries(event))
        .map((event) {
          final cached = decoded[event];
          if (cached != null) {
            return cached as T;
          }
          final value = decode(event);
          if (value != null) {
            decoded[event] = value;
          }
          return value;
        });
  }
}

/// Rust-initiated notifications of an account, decoded into models. The
/// stream of every event of `AccountEvent` in
/// `native/meteor-matrix/src/accounts/events.rs` is written by
/// `just ffi-gen`; what is here reads them another way.
abstract base class AccountEventStreams extends HubEventSource
    with AccountEventsOfRust {
  const AccountEventStreams();

  Stream<({String roomId, SearchIndexCoverage coverage})>
  get searchIndexCoverage => searchIndexCoverageEvent.map(
    (event) => (roomId: event.roomId, coverage: event.coverage),
  );

  /// Each new revision of the room list, read from its snapshot once for
  /// every listener.
  Stream<RoomListChange> get _roomListChanges => _onEvent(
    HubEventNames.roomListChanged,
    (event) => RoomListReader.of(event.accountId)
        .announce(wholeList: (event.payload as JsonMap).boolean('wholeList')),
  );

  /// Every room, whenever a room comes or goes, or a listener may have
  /// missed what came before; [roomSummary] tells of the other changes.
  Stream<List<RoomSummary>> get roomList => _roomListChanges
      .where((change) => change.isWholeList)
      .map((change) => change.rooms);

  /// A room that reads differently, in a list that kept its rooms.
  Stream<RoomSummary> get roomSummary => _roomListChanges
      .where((change) => !change.isWholeList)
      .expand((change) => change.changed);

  /// [roomId]'s summary each time the hub re-emits it, alone or within the
  /// whole room list.
  Stream<RoomSummary> roomUpdates(String roomId) {
    final subscriptions = <StreamSubscription<RoomSummary>>[];
    late final StreamController<RoomSummary> controller;
    controller = StreamController(
      onListen: () => subscriptions
        ..add(
          roomSummary.where((room) => room.id == roomId).listen(controller.add),
        )
        ..add(
          roomList
              .expand((rooms) => rooms.where((room) => room.id == roomId))
              .listen(controller.add),
        ),
      onCancel: () => Future.wait(
        subscriptions.map((subscription) => subscription.cancel()),
      ),
    );
    return controller.stream;
  }

  /// In the order Rust emitted them, across their kinds.
  Stream<TimelineLifecycle> get timelineLifecycle => MeteorNative
      .instance
      .events
      .where(
        (event) =>
            _carries(event) &&
            TimelineLifecycle.eventNames.contains(event.name),
      )
      .map(
        (event) =>
            TimelineLifecycle.fromEvent(event.name, event.payload as JsonMap),
      );

  /// The call log reads differently, or a call may have started or ended;
  /// carries the missed calls the user has not seen.
  Stream<int> get callLogChanged =>
      callLogChangedEvent.map((changed) => changed.unseenMissed);
}

/// Everything one account emits, whether it is in front or not.
final class AccountEvents extends AccountEventStreams {
  const AccountEvents(this.accountId) : _isOver = null;

  const AccountEvents._until(this.accountId, this._isOver);

  final String? accountId;

  /// Once true, nothing comes through any more; see [SessionHub].
  final bool Function()? _isOver;

  @override
  bool _carries(NativeEvent event) =>
      event.accountId == accountId && !(_isOver?.call() ?? false);
}

/// What the user interface shows: the events of the account in front, whose
/// streams go on with the next account after a switch, and those of the app
/// as a whole. Events of other accounts never come through here.
final class ForegroundEvents extends AccountEventStreams with AppEventsOfRust {
  const ForegroundEvents._();

  @override
  bool _carries(NativeEvent event) => event.isInForeground;

  /// The running account's session ended and another signed-in account's
  /// starts next. Carries whether the one that ended was signed out, rather
  /// than switched away from.
  Stream<bool> get accountSwitching =>
      accountSwitchingEvent.map((switching) => switching.signedOut);

  /// The totals of every account, unlike the other events here: the account
  /// switcher shows those that are not in front.
  Stream<AccountUnreadChange> get accountUnread => MeteorNative.instance.events
      .where((event) => event.name == HubEventNames.accountUnread)
      .map(
        (event) => AccountUnreadChange(
          accountId: event.accountId!,
          unread: AccountUnread.fromJson(event.payload as JsonMap),
        ),
      );
}

/// The events for the user interface, see [ForegroundEvents].
// ignore: constant_identifier_names
const HubEvents = ForegroundEvents._();

/// What the user interface asks of a [RoomKeyDownload].
extension RoomKeyDownloadOutcome on RoomKeyDownload {
  bool get isComplete => status == RoomKeyDownloadStatus.complete;
}

/// A failed hub command. [details] is the raw English error from Rust: never
/// show it on its own, use `describeHubError` and pass [details] as the
/// snackbar details instead.
class HubException implements Exception {
  final HubErrorCode code;
  final String details;

  const HubException(this.details, {this.code = HubErrorCode.unknown});

  const HubException._sessionOver()
    : this(
        'The session this was asked in is over',
        code: HubErrorCode.sessionEnded,
      );

  factory HubException.fromResult(String command, NativeCommandResult result) {
    return HubException(
      result.error ?? 'Command $command failed',
      code: HubErrorCode.fromJson(result.errorCode),
    );
  }

  /// Whether this only says that the session it was asked in is over, be it
  /// Rust's or the user interface's ([SessionHub]). That is no failure to
  /// tell the user of: the answer went to nobody, and what the user sees by
  /// then is another account or the sign-in page.
  bool get isSessionEnd => code == HubErrorCode.sessionEnded;

  @override
  String toString() => 'HubException(${code.name}): $details';
}
