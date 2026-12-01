import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/notification_news.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/services/app_icon_badge.dart';
import 'package:meteor/services/call/call_alerts.dart' as call_alerts;
import 'package:meteor/services/darwin_platform.dart';
import 'package:meteor/services/notification_avatar.dart';
import 'package:meteor/services/notification_locales.dart';
import 'package:meteor/services/notification_conversation.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/push/push_notification_content.dart';
import 'package:meteor/services/unread_badge.dart';

/// Tells the platform how pushes show while the app is in front.
typedef ForegroundRuleTeller = Future<void> Function({
  required bool notifies,
  required String? openRoomId,
  required String? accountId,
});

/// Shows the notifications of the account that runs while the app process is
/// alive.
///
/// Rust judges every event sync brings and says what to tell of it, words
/// and all ([HubEvents.notifications]). What it said may no longer hold by
/// the time it gets here, the room read on another device meanwhile, so
/// this asks once more right before showing ([Hub.standingNotification]).
/// Beyond that it only holds a notification back for what the app alone
/// knows at that moment (it is in front, or shows the event's room, or the
/// user just flipped a switch), leaves a ringing call to the alerts of the
/// call, and hands the rest to [NotificationService]. Room summaries are
/// followed for the badge and to take the notifications of rooms away once
/// they are read.
///
/// On Linux Rust shows what it tells of itself, from judging the event to
/// asking the notification server ([NotificationService.presentsInRust]):
/// this only tells it what the app alone knows ([_tellPresence]), and keeps
/// track of what was told of for handing calls over.
class NotificationCoordinator with WidgetsBindingObserver {
  NotificationCoordinator({
    required this._settings,
    required this._taps,
    NotificationService? notificationService,
    AppIconBadge? appIconBadge,
    bool Function(IncomingCallKind kind)? callAlertsTellOf,
    ForegroundRuleTeller? tellForegroundRule,
    String? Function()? runningAccountId,
  }) : _notifications = notificationService ?? NotificationService.instance,
       _tellForegroundRule =
           tellForegroundRule ?? DarwinPlatform.setForegroundRule,
       _runningAccountId =
           runningAccountId ??
           (() => MeteorNative.foregroundAccountIdIfRunning),
       _appIconBadge = appIconBadge ?? AppIconBadge.forPlatform(),
       _callAlertsTellOf = callAlertsTellOf ?? call_alerts.callAlertsTellOf;

  final AppSettingsController _settings;
  final NotificationTapRouter _taps;
  final NotificationService _notifications;
  final AppIconBadge _appIconBadge;
  final bool Function(IncomingCallKind kind) _callAlertsTellOf;
  final ForegroundRuleTeller _tellForegroundRule;
  final String? Function() _runningAccountId;
  late final UnreadBadge _unreadBadge = UnreadBadge(
    icon: _appIconBadge,
    localizations: () => _l10n,
  );

  /// How far each room of the room list is read, as last summed up.
  final Map<String, _RoomRead> _rooms = {};

  /// The event Rust told of last in each room, and whether a notification
  /// of it is up.
  final Map<String, _Told> _told = {};
  late bool _callsEnabled = _settings.callsEnabled;
  (bool, bool)? _toldSwitches;

  StreamSubscription<List<RoomSummary>>? _roomListSubscription;
  StreamSubscription<RoomSummary>? _roomSummarySubscription;
  StreamSubscription<SyncStatus>? _syncSubscription;
  StreamSubscription<NotificationNews>? _newsSubscription;
  StreamSubscription<NotificationTarget>? _tapSubscription;

  AppLifecycleState _lifecycle = AppLifecycleState.resumed;
  String? _activeRoomId;
  bool _isAuthenticated = false;
  bool _baselineReady = false;
  bool _started = false;

  /// Whether sync has caught up. Until then a room's state is what was cached
  /// when the app last ran, which says nothing about a notification that a
  /// push put up since.
  bool _roomsAreFresh = false;

  /// Moves on when the session ends, so a room list requested during it is
  /// not taken for the next account's: without a client the answer is empty.
  int _session = 0;

  bool get isAuthenticated => _isAuthenticated;
  String? get activeRoomId => _activeRoomId;

  /// Subscribes before awaiting anything, so a [stop] while the plugin is
  /// still initializing cancels every subscription this call made.
  Future<void> start() async {
    if (_started) {
      return;
    }
    _started = true;

    NotificationAvatarLoader.instance.fetchPath = _fetchAvatar;
    _tapSubscription = _notifications.onNotificationTapped.listen(_taps.open);
    _settings.addListener(_applyNotificationLanguage);
    _applyNotificationLanguage();
    WidgetsBinding.instance.addObserver(this);
    _settings.addListener(_tellSwitches);
    _tellSwitches();
    _callsEnabled = _settings.callsEnabled;
    _settings.addListener(_handOverRingsOnCallsSwitch);
    _settings.addListener(_applyForegroundRule);
    _applyForegroundRule();
    _settings.addListener(_tellPresence);
    _roomListSubscription = HubEvents.roomList.listen(_handleRoomList);
    _roomSummarySubscription = HubEvents.roomSummary.listen(_handleRoomSummary);
    _syncSubscription = HubEvents.syncState.listen(_handleSyncStatus);
    _newsSubscription = HubEvents.notifications.listen(_handleNews);
    _notifications.watchBackgroundReplies();
    await _notifications.init();
    _tellPresence();
  }

  Future<void> stop() async {
    _started = false;
    WidgetsBinding.instance.removeObserver(this);
    _settings.removeListener(_tellSwitches);
    _settings.removeListener(_applyNotificationLanguage);
    _settings.removeListener(_handOverRingsOnCallsSwitch);
    _settings.removeListener(_applyForegroundRule);
    _settings.removeListener(_tellPresence);
    _isAuthenticated = false;
    _tellPresence();
    _session++;
    _baselineReady = false;
    _roomsAreFresh = false;
    _activeRoomId = null;
    _rooms.clear();
    _told.clear();
    _unreadBadge.clear();
    NotificationAvatarLoader.instance
      ..fetchPath = null
      ..clear();
    // Taken synchronously so a start() during the awaits below keeps the
    // subscriptions it makes.
    final subscriptions = [
      _roomListSubscription,
      _roomSummarySubscription,
      _syncSubscription,
      _newsSubscription,
      _tapSubscription,
    ];
    _roomListSubscription = null;
    _roomSummarySubscription = null;
    _syncSubscription = null;
    _newsSubscription = null;
    _tapSubscription = null;
    await Future.wait([
      for (final subscription in subscriptions)
        if (subscription != null) subscription.cancel(),
      _notifications.cancelAll(),
    ]);
  }

  void setAuthenticated(bool authenticated) {
    if (_isAuthenticated == authenticated) {
      return;
    }
    _isAuthenticated = authenticated;
    _roomsAreFresh = false;
    _applyForegroundRule();
    _tellPresence();
    if (!authenticated) {
      _session++;
      _baselineReady = false;
      _activeRoomId = null;
      _rooms.clear();
      _told.clear();
      unawaited(_notifications.cancelAll());
      _unreadBadge.clear();
      return;
    }

    // The rooms as they were cached say nothing of what is read by now: the
    // next room list is where reading starts to count.
    _baselineReady = false;
    unawaited(_notifications.requestPermission());
  }

  AppLocalizations get _l10n => appLocalizationsFor(_settings.language);

  /// Pushes the system shows while the app is in front follow the rules of
  /// [_mayShow], or a push the notification service extension marked would
  /// alert nobody, as the app then takes it as told of.
  void _applyForegroundRule() {
    unawaited(
      _tellForegroundRule(
        notifies:
            _settings.notificationsEnabled &&
            _settings.notifyWhenAppInForeground,
        openRoomId: _activeRoomId,
        accountId: _runningAccountId(),
      ),
    );
  }

  /// What Rust shows of what it tells of on Linux goes by what only the app
  /// knows: whether it is signed in, in front and showing a room, whether
  /// the user wants notifications then, and which calls ring with alerts of
  /// their own. The words on the buttons are the app's, too.
  void _tellPresence() {
    final linux = _notifications.linuxNotifications;
    if (linux == null) return;
    unawaited(
      linux.setPresence(
        shows: _started && _isAuthenticated,
        inFront: _isAppInForeground,
        openRoomId: _activeRoomId,
        notifiesInFront: _settings.notifyWhenAppInForeground,
        alertedCalls: IncomingCallKind.values.where(_alertsTellOf),
        labels: _notifications.linuxLabels,
      ),
    );
  }

  /// Rust words the notifications, in the language the interface shows.
  void _applyNotificationLanguage([List<Locale>? systemLocales]) {
    final locale = resolveAppLocale(_settings.language, systemLocales);
    unawaited(_tellLanguage(locale));
    unawaited(
      _notifications.setLocalizations(_l10n).then((_) => _tellPresence()),
    );
    _unreadBadge.refreshDescription();
  }

  static Future<String?> _fetchAvatar(String avatarUrl) async {
    try {
      return await Hub.notificationAvatar(avatarUrl);
    } on HubException {
      return null;
    }
  }

  /// The interface follows the system's languages where the settings name
  /// none, and so do the words of the notifications.
  @override
  void didChangeLocales(List<Locale>? locales) =>
      _applyNotificationLanguage(locales);

  /// Rust goes by the switches as they are in memory: a settings file that
  /// can't be written must not keep telling of what the user turned off.
  void _tellSwitches() {
    final switches = (
      _settings.notificationsEnabled,
      _settings.notifyMentionsOnly,
    );
    if (switches == _toldSwitches) return;
    _toldSwitches = switches;
    unawaited(_sendSwitches(switches));
  }

  Future<void> _sendSwitches((bool, bool) switches) async {
    final (enabled, mentionsOnly) = switches;
    try {
      await Hub.setNotificationSwitches(
        enabled: enabled,
        mentionsOnly: mentionsOnly,
      );
    } on HubException {
      // Rust then reads the settings file, and [_show] holds back what the
      // switches as they are here leave out.
    }
  }

  Future<void> _tellLanguage(Locale locale) async {
    try {
      await Hub.setNotificationLocales(notificationLocalesOf([locale]));
    } on HubException {
      // Rust then words by the system's languages, as a push handler has it.
    }
  }

  void setLifecycle(AppLifecycleState state) {
    final cameBack =
        state == AppLifecycleState.resumed &&
        _lifecycle != AppLifecycleState.resumed;
    _lifecycle = state;
    _tellPresence();
    final openRoomId = _activeRoomId;
    if (cameBack && openRoomId != null) {
      unawaited(_notifications.cancelRoom(openRoomId));
    }
    if (cameBack && _isAuthenticated && _appIconBadge.isSetByPushes) {
      _reclaimBadge();
    }
  }

  /// Takes the icon back from the pushes that set it while the app was away.
  /// Reads the room list because sync tells nothing when nothing has changed.
  void _reclaimBadge() {
    _unreadBadge.distrustIcon();
    final rooms = Hub.roomList();
    if (rooms != null && _unreadBadge.awaitsRooms) {
      _unreadBadge.setRooms(rooms.where(_isListed));
    }
  }

  /// A room the user followed to its new version is hidden from the room
  /// list, so it neither counts towards the badge nor keeps notifications.
  bool _isListed(RoomSummary room) => !room.isOutdatedVersion;

  void setActiveRoom(String? roomId) {
    _activeRoomId = roomId;
    _applyForegroundRule();
    _tellPresence();

    if (roomId != null) {
      _told[roomId]?.shown = false;
      unawaited(_notifications.cancelRoom(roomId));
    }
  }

  void _handleRoomList(List<RoomSummary> allRooms) {
    if (!_isAuthenticated) {
      return;
    }

    final rooms = allRooms.where(_isListed).toList(growable: false);

    _unreadBadge.setRooms(rooms);

    if (!_baselineReady) {
      _rooms
        ..clear()
        ..addAll({for (final room in rooms) room.id: _RoomRead.of(room)});
      _baselineReady = true;
      if (_roomsAreFresh) {
        _clearNotificationsOfReadRooms();
      } else {
        unawaited(_catchUpWithSync());
      }
      return;
    }

    for (final room in rooms) {
      _followRoom(room);
    }

    final listed = {for (final room in rooms) room.id};
    final removedRoomIds = _rooms.keys
        .where((roomId) => !listed.contains(roomId))
        .toList(growable: false);
    for (final roomId in removedRoomIds) {
      _forgetRoom(roomId);
    }
  }

  /// Sync may have caught up before this session's first room list.
  Future<void> _catchUpWithSync() async {
    final session = _session;
    final SyncStatus status;
    try {
      status = await Hub.syncState();
    } on HubException {
      // The next sync state event says the same.
      return;
    }
    if (session == _session) {
      _handleSyncStatus(status);
    }
  }

  void _handleSyncStatus(SyncStatus status) {
    final caughtUp = status.state == SyncState.idle;
    final hadCaughtUp = _roomsAreFresh;
    _roomsAreFresh = caughtUp && _isAuthenticated;
    if (_roomsAreFresh && !hadCaughtUp && _baselineReady) {
      _clearNotificationsOfReadRooms();
    }
  }

  /// What was read while nothing here watched left its notification up.
  void _clearNotificationsOfReadRooms() {
    final readRooms = {
      for (final MapEntry(key: roomId, value: room) in _rooms.entries)
        if (room.unreadCount == 0)
          roomId: ReadRoom(
            latestEventId: room.latestEventId,
            latestTimestamp: room.latestTimestamp,
          ),
    };
    unawaited(_notifications.cancelReadRooms(readRooms));
  }

  void _forgetRoom(String roomId) {
    _rooms.remove(roomId);
    _told.remove(roomId);
    _unreadBadge.forgetRoom(roomId);
    NotificationAvatarLoader.instance.forgetRoom(roomId);
    unawaited(_notifications.cancelRoom(roomId));
  }

  void _handleRoomSummary(RoomSummary room) {
    if (!_isAuthenticated) {
      return;
    }

    if (room.isOutdatedVersion) {
      _forgetRoom(room.id);
      return;
    }

    _unreadBadge.updateRoom(room);

    if (!_baselineReady) {
      _rooms[room.id] = _RoomRead.of(room);
      return;
    }

    _followRoom(room);
  }

  /// Takes the notification of a room away once the room is read, here or
  /// on another of the user's devices, or shows in front.
  void _followRoom(RoomSummary room) {
    final known = _rooms.containsKey(room.id);
    _rooms[room.id] = _RoomRead.of(room);
    if (!known) {
      return;
    }

    if (room.unreadCount == 0) {
      _told.remove(room.id);
      if (_roomsAreFresh || !_notifications.keepsNotificationsUp) {
        unawaited(_notifications.cancelReadRoom(room.id));
      }
      return;
    }

    if (room.id == _activeRoomId && _isAppInForeground) {
      unawaited(_notifications.cancelRoom(room.id));
    }
  }

  void _handleNews(NotificationNews news) {
    if (!_isAuthenticated) {
      return;
    }
    final content = news.notification;
    if (_notifications.presentsInRust) {
      _followRustsNews(news.action, content);
      return;
    }
    switch (news.action) {
      case NotificationAction.tell:
        final told = _told[content.roomId] = _Told(content);
        if (!_alertsTellOfCall(content)) {
          unawaited(_showIfStanding(told));
        }
      case NotificationAction.replace:
        _replace(content);
      case NotificationAction.withdraw:
        if (content.status == PushNotificationStatus.redacted) {
          _takeBackRedacted(content);
          return;
        }
        final told = _told[content.roomId];
        if (told == null || told.content.eventId != content.eventId) {
          return;
        }
        _told.remove(content.roomId);
        _takeBack(told);
    }
  }

  /// Keeps track of what Rust told of and showed itself, as only handing a
  /// call over between its alerts and its notification still takes the app.
  void _followRustsNews(
    NotificationAction action,
    PushNotificationContent content,
  ) {
    final roomId = content.roomId;
    switch (action) {
      case NotificationAction.tell:
        _notifications.toldOfAnew(roomId);
        _told[roomId] = _Told(content)
          ..shown = _mayShow(content) && !_alertsTellOfCall(content);
      case NotificationAction.replace:
        final told = _told[roomId];
        if (told == null || told.content.eventId != content.eventId) return;
        told
          ..content = content
          ..shown = told.shown && !_alertsTellOfCall(content);
      case NotificationAction.withdraw:
        if (_told[roomId]?.content.eventId == content.eventId) {
          _told.remove(roomId);
        }
    }
  }

  /// A redacted message goes out of its room's notification whoever told of
  /// it: a push, or the app as it ran before, may have put it there, so
  /// what the system shows decides and not what this remembers telling of.
  void _takeBackRedacted(PushNotificationContent content) {
    final told = _told[content.roomId];
    if (told != null && told.content.eventId == content.eventId) {
      _told.remove(content.roomId);
    }
    unawaited(_notifications.withdrawRedacted(_notificationOf(content)));
  }

  /// The event of [content] reads differently than when it was told of: its
  /// key came, or the call it tells of started or stopped ringing. It came
  /// in earlier to the user, so nothing is shown that was not up before.
  void _replace(PushNotificationContent content) {
    final told = _told[content.roomId];
    if (told == null || told.content.eventId != content.eventId) {
      return;
    }
    if (_alertsTellOfCall(content)) {
      // A key, or the caller's membership, may come only after the message
      // was shown: the call's alerts tell of it now.
      _takeBack(told);
      told.content = content;
      return;
    }
    told.content = content;
    if (told.shown && content.shows) {
      unawaited(_notifications.replaceMessage(_notificationOf(content)));
    }
  }

  /// Shows [told] as it stands by now. Rust said to tell of it a moment
  /// ago, and the room may have been read, left or muted since: a summary
  /// that says so may even have got here first, with nothing to take away
  /// yet. So Rust is asked again, and whatever forgets [told] while it
  /// answers (the room read, a newer event told of, the account gone)
  /// drops the answer.
  ///
  /// [inPlaceOfWithdrawn] for a message the call alerts no longer tell of,
  /// which a notification may have told of before they took over.
  Future<void> _showIfStanding(
    _Told told, {
    bool inPlaceOfWithdrawn = false,
  }) async {
    if (!_mayShow(told.content)) {
      return;
    }
    final roomId = told.content.roomId;
    if (_notifications.linuxNotifications case final linux?) {
      // One step: Rust asks how it stands and shows it unless that changed.
      final shown = await linux.showStanding(
        roomId: roomId,
        eventId: told.content.eventId,
        alertedCalls: IncomingCallKind.values.where(_alertsTellOf),
        labels: _notifications.linuxLabels,
        inPlaceOfWithdrawn: inPlaceOfWithdrawn,
      );
      if (identical(_told[roomId], told)) {
        told
          ..content = shown.standing ?? told.content
          ..shown = shown.shown;
      }
      return;
    }
    final PushNotificationContent standing;
    try {
      standing = await Hub.standingNotification(
        roomId: roomId,
        eventId: told.content.eventId,
      );
    } on HubException {
      // Nothing can be said of the event now, the session gone or the
      // store unreadable, and nothing is shown on a guess.
      return;
    }
    if (!identical(_told[roomId], told) || !standing.shows) {
      return;
    }
    told.content = standing;
    if (_alertsTellOfCall(standing)) {
      return;
    }
    _show(told, inPlaceOfWithdrawn: inPlaceOfWithdrawn);
  }

  /// Whether the app itself has nothing against showing [content]: it does
  /// not show it already, with its room open in front or the user wanting
  /// no notifications while the app is in front, and the switches as the
  /// user has them at this moment allow it. Only the app knows these now.
  bool _mayShow(PushNotificationContent content) {
    if (!content.shows || !_settings.notificationsEnabled) {
      return false;
    }
    if (_settings.notifyMentionsOnly && !content.isMention) {
      return false;
    }
    if (_isAppInForeground) {
      if (content.roomId == _activeRoomId) {
        unawaited(_notifications.cancelRoom(content.roomId));
        return false;
      }
      if (!_settings.notifyWhenAppInForeground) {
        return false;
      }
    }
    return true;
  }

  void _show(_Told told, {bool inPlaceOfWithdrawn = false}) {
    final content = told.content;
    if (!_mayShow(content)) {
      return;
    }
    told.shown = true;
    unawaited(
      _notifications.showMessage(
        _notificationOf(content),
        inPlaceOfWithdrawn: inPlaceOfWithdrawn,
      ),
    );
  }

  void _takeBack(_Told told) {
    if (!told.shown) {
      return;
    }
    told.shown = false;
    unawaited(_notifications.withdrawMessage(_notificationOf(told.content)));
  }

  bool _alertsTellOfCall(PushNotificationContent content) =>
      switch (content.ringing?.kind) {
        final kind? => _alertsTellOf(kind),
        null => false,
      };

  bool _alertsTellOf(IncomingCallKind kind) =>
      _settings.callsEnabled && _callAlertsTellOf(kind);

  /// Turned on, calls tell of a ringing call with alerts of their own, which
  /// take over from the message told of it; turned off, those alerts are
  /// gone and the message is told of instead.
  void _handOverRingsOnCallsSwitch() {
    final enabled = _settings.callsEnabled;
    if (enabled == _callsEnabled) return;
    _callsEnabled = enabled;
    if (!_isAuthenticated) return;
    for (final told in [..._told.values]) {
      final kind = told.content.ringing?.kind;
      if (kind == null) continue;
      if (_alertsTellOf(kind)) {
        _takeBack(told);
      } else if (!told.shown) {
        // Rust said what it said of the call when it came: the room may
        // have been read, muted or narrowed to mentions since.
        unawaited(_showIfStanding(told, inPlaceOfWithdrawn: true));
      }
    }
  }

  RoomNotification _notificationOf(PushNotificationContent content) =>
      RoomNotification.of(content, accountId: null);

  bool get _isAppInForeground {
    return _lifecycle == AppLifecycleState.resumed;
  }
}

/// What a room's summary says of how far it is read.
class _RoomRead {
  const _RoomRead({
    required this.unreadCount,
    required this.latestEventId,
    required this.latestTimestamp,
  });

  factory _RoomRead.of(RoomSummary room) => _RoomRead(
    unreadCount: room.unreadCount,
    latestEventId: room.latestMessage?.eventId,
    latestTimestamp: room.latestMessage?.timestamp,
  );

  final int unreadCount;
  final String? latestEventId;
  final DateTime? latestTimestamp;
}

/// An event Rust told of.
class _Told {
  _Told(this.content);

  PushNotificationContent content;

  /// Whether a notification of it is up, as far as this put one up: the
  /// alerts of a call tell of a ringing call instead, and nothing shows for
  /// what the app shows in front.
  bool shown = false;
}

/// Exposes the app-wide [NotificationCoordinator] below the root widget.
class NotificationCoordinatorScope extends InheritedWidget {
  const NotificationCoordinatorScope({
    required this.coordinator,
    required super.child,
    super.key,
  });

  final NotificationCoordinator coordinator;

  static NotificationCoordinator of(BuildContext context) {
    final scope = context
        .dependOnInheritedWidgetOfExactType<NotificationCoordinatorScope>();
    assert(
      scope != null,
      'NotificationCoordinatorScope was not found in the widget tree.',
    );
    return scope!.coordinator;
  }

  @override
  bool updateShouldNotify(NotificationCoordinatorScope oldWidget) {
    return coordinator != oldWidget.coordinator;
  }
}
