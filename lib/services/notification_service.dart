import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/app_data_directory.dart';
import 'package:meteor/services/darwin_call_notifications.dart';
import 'package:meteor/services/darwin_platform.dart';
import 'package:meteor/services/linux_notifications.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_actions.dart';
import 'package:meteor/services/notification_avatar.dart';
import 'package:meteor/services/notification_conversation.dart';
import 'package:meteor/services/notification_marks.dart';
import 'package:meteor/services/notification_record.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/windows_call_notifications.dart';

/// Whether nothing told of the event of the notification for the account
/// yet, which from then on is the caller.
typedef _FirstToTell = FutureOr<bool> Function(
  RoomNotification notification,
  String? accountId,
);

typedef _DeliveredPushRemover = Future<void> Function(
  String roomId, {
  required String? accountId,
});

/// Thin wrapper around [FlutterLocalNotificationsPlugin], or on Linux
/// [LinuxNotifications], for Meteor.
///
/// Handles platform initialization, permission prompts, and room-scoped
/// notification show/cancel. Higher-level filtering belongs in
/// [NotificationCoordinator].
///
/// On Android and Linux a room's notification is a conversation: new messages
/// join the ones it shows, and it offers to reply and to mark the room as
/// read. What an Android notification shows is read back from the system,
/// which also covers notifications of an earlier process or of the background
/// isolate, and ones the user swiped away, which start over. Elsewhere the
/// latest message replaces the one before.
class NotificationService {
  NotificationService._({
    FlutterLocalNotificationsPlugin? plugin,
    NotificationAvatarLoader? avatars,
    this._linux,
    Future<void> Function()? raiseWindow,
    bool? isAndroid,
    Future<MessagingStyleInformation?> Function(int id)? activeStyle,
    String? Function()? runningAccountId,
    _ActionRunner? runAction,
    bool? isMacOS,
    WindowsCallNotifications Function(WindowsToasts toasts)? windowsCalls,
    _DeliveredPushRemover? removeDeliveredPushes,
    Future<void> Function(String eventId)? removeDeliveredEventPushes,
    _FirstToTell? isFirstToTell,
  }) : _plugin = plugin ?? FlutterLocalNotificationsPlugin(),
       _removeDeliveredEventPushes =
           removeDeliveredEventPushes ??
           DarwinPlatform.removeDeliveredEventNotifications,
       _isFirstToTell = isFirstToTell ?? _markToldInHub,
       _removeDeliveredPushes =
           removeDeliveredPushes ?? DarwinPlatform.removeDeliveredNotifications,
       _avatars = avatars ?? NotificationAvatarLoader.instance,
       _raiseWindow = raiseWindow ?? _raiseWindowsWindow,
       _isAndroid = isAndroid ?? (!kIsWeb && Platform.isAndroid),
       _runningAccountId = runningAccountId ?? _accountRunningNow,
       _runAction = runAction ?? _runActionInHub {
    _activeStyle = activeStyle ?? _activeAndroidStyle;
    darwinCallNotifications = isMacOS ?? (!kIsWeb && Platform.isMacOS)
        ? DarwinCallNotifications(plugin: _plugin, ready: init)
        : null;
    _windowsCalls = windowsCalls?.call(_PluginToasts(this));
  }

  @visibleForTesting
  NotificationService.forTesting({
    required FlutterLocalNotificationsPlugin plugin,
    required NotificationAvatarLoader avatars,
    LinuxNotifications? linux,
    Future<void> Function()? raiseWindow,
    bool? isAndroid,
    Future<MessagingStyleInformation?> Function(int id)? activeStyle,
    String? Function()? runningAccountId,
    Future<NotificationActionOutcome> Function(
      NotificationTarget target,
      String? reply,
    )?
    runAction,
    bool? isMacOS,
    WindowsCallNotifications Function(WindowsToasts toasts)? windowsCalls,
    Future<void> Function(String roomId, {required String? accountId})?
    removeDeliveredPushes,
    Future<void> Function(String eventId)? removeDeliveredEventPushes,
    FutureOr<bool> Function(RoomNotification notification, String? accountId)?
    isFirstToTell,
  }) : this._(
         plugin: plugin,
         avatars: avatars,
         linux: linux,
         raiseWindow: raiseWindow,
         isAndroid: isAndroid,
         activeStyle: activeStyle,
         runningAccountId: runningAccountId,
         runAction: runAction,
         isMacOS: isMacOS,
         windowsCalls: windowsCalls,
         removeDeliveredPushes: removeDeliveredPushes,
         removeDeliveredEventPushes: removeDeliveredEventPushes ?? (_) async {},
         isFirstToTell: isFirstToTell ?? (_, _) => true,
       );

  static final NotificationService instance = NotificationService._(
    linux: !kIsWeb && Platform.isLinux
        ? LinuxNotifications(
            callRecord: FileNotificationRecord('call_notifications.json'),
          )
        : null,
    windowsCalls: !kIsWeb && Platform.isWindows
        ? (toasts) => WindowsCallNotifications(
            toasts: toasts,
            // As `CallCenter.forAccount(Hub.current)` takes it.
            accountInFront: () => Hub.accountId,
          )
        : null,
  );

  static const _windowChannel = MethodChannel('cc.lxy.meteor/window');
  static const _androidChannelId = 'messages';
  static const _replyActionId = 'reply';
  static const _markReadActionId = 'mark_read';
  static const _ownPersonKey = 'me';

  static const _replyReportsPortName = 'meteor_notification_replies';
  static const _windowsAppUserModelId = 'cc.lxy.meteor';
  // Stable GUID used by Windows toast activation callbacks.
  static const _windowsGuid = 'a7f3c2e1-9b4d-4e8a-b2c6-1d5f8a9e0b3c';

  /// Toasts of an unpackaged app show no app icon unless its registration
  /// names an image file; the Windows build installs one next to the data.
  static String? get _windowsIconPath => Platform.isWindows
      ? '${File(Platform.resolvedExecutable).parent.path}\\data\\app_icon.ico'
      : null;

  final FlutterLocalNotificationsPlugin _plugin;
  final NotificationAvatarLoader _avatars;

  /// Set on Linux, where it stands in for [_plugin].
  final LinuxNotifications? _linux;

  /// The notification server messages go to on Linux, which ringing calls
  /// share.
  LinuxNotifications? get linuxNotifications => _linux;

  /// The notifications of ringing calls on macOS, which go through the
  /// plugin as the messages' do.
  late final DarwinCallNotifications? darwinCallNotifications;

  /// Set on Windows, where the toasts of ringing calls share the plugin and
  /// its activator with those of messages.
  late final WindowsCallNotifications? _windowsCalls;
  WindowsCallNotifications? get windowsCallNotifications => _windowsCalls;
  final Future<void> Function() _raiseWindow;
  final bool _isAndroid;

  /// Takes away the pushes the system shows on Apple platforms.
  final _DeliveredPushRemover _removeDeliveredPushes;
  late final Future<MessagingStyleInformation?> Function(int id) _activeStyle;
  final String? Function() _runningAccountId;
  final _ActionRunner _runAction;
  final _FirstToTell _isFirstToTell;
  final Future<void> Function(String eventId) _removeDeliveredEventPushes;
  late final StreamController<NotificationTarget> _tappedTargets =
      StreamController<NotificationTarget>.broadcast(
        onListen: _deliverUnclaimedTap,
      );

  /// `main()` initializes the service, which reports the launch tap, before
  /// the app subscribes; a broadcast stream would drop that tap.
  NotificationTarget? _unclaimedTap;

  /// The latest show of each notification ID that is yet to end.
  final Map<int, Future<void>> _showsUnderWay = {};

  /// Advanced by every show and cancel. A show still awaiting its avatar
  /// compares them before presenting, so it neither revives a cancelled
  /// notification nor replaces a newer one for the same room.
  final Map<int, int> _roomGenerations = {};

  /// The conversations this process added to, by notification ID.
  final Map<int, _Conversation> _conversations = {};
  int _cancelAllGeneration = 0;

  /// What the notification of each ID is of, where it shows a single message.
  final Map<int, String?> _shownEvents = {};

  /// Plugin shows and cancels run one at a time, so a cancel cannot overtake
  /// the show before it. [LinuxNotifications] orders its own calls, without
  /// making cancels wait for a server that may never answer.
  Future<void> _pluginCalls = Future.value();

  bool _initialized = false;
  Completer<void>? _initCompleter;

  /// Starts in the system language, as notifications may initialize before
  /// the app settings are loaded.
  AppLocalizations _l10n = appLocalizationsFor(AppLanguage.system);

  Stream<NotificationTarget> get onNotificationTapped => _tappedTargets.stream;

  bool get _keepsConversations => _linux != null || _isAndroid;

  /// What is known about replies is kept in the [IsolateNameServer], the one
  /// thing the isolates of a process share: the button of an Android
  /// notification runs on its own isolate, which may well have started before
  /// the app's, so a message to the app could arrive before anyone listens.
  /// The name being taken is what counts, whichever port it maps to.
  static final SendPort _replyMark = (ReceivePort()..close()).sendPort;

  static void _setReplyMark(String name) {
    IsolateNameServer.removePortNameMapping(name);
    IsolateNameServer.registerPortWithName(_replyMark, name);
  }

  static bool _hasReplyMark(String name) =>
      IsolateNameServer.lookupPortByName(name) != null;

  static String _replyUnderwayMark(int id) => 'meteor_reply_underway_$id';
  static String _repliedMark(int id) => 'meteor_replied_$id';

  /// Android keeps a notification on screen for good when it is cancelled
  /// while its inline reply spins, and the reply may yet fail, which the
  /// notification has to tell.
  static bool _isReplyUnderway(int id) => _hasReplyMark(_replyUnderwayMark(id));

  /// A sent reply stays on show, and sending it read the room, which must not
  /// take it away. Whatever comes next does, like the room being opened.
  static bool _staysThoughRead(int id) =>
      _isReplyUnderway(id) || _hasReplyMark(_repliedMark(id));

  @visibleForTesting
  static void forgetRepliesForTesting(int id) {
    IsolateNameServer.removePortNameMapping(_replyUnderwayMark(id));
    IsolateNameServer.removePortNameMapping(_repliedMark(id));
  }

  ReceivePort? _replyReports;

  /// Has the app's isolate check on the replies of the background isolate.
  /// Called once more than needed does no harm.
  void watchBackgroundReplies() {
    if (!_isAndroid || _replyReports != null) {
      return;
    }
    final reports = _replyReports = ReceivePort()
      ..listen((id) => unawaited(_restoreNewerMessage(id as int)));
    IsolateNameServer.removePortNameMapping(_replyReportsPortName);
    IsolateNameServer.registerPortWithName(
      reports.sendPort,
      _replyReportsPortName,
    );
  }

  /// Puts back the message this isolate showed while the background isolate
  /// was about to add a reply to what it had just read from the system.
  Future<void> _restoreNewerMessage(int id) => _serializePluginCall(() async {
    final conversation = _conversations[id];
    final latestLine = conversation?.latestLine;
    if (conversation == null || latestLine == null) {
      return;
    }
    final shown = await _shownTarget(id, ifUnknown: conversation.target);
    if (shown != null && conversation.target.isNewerThan(shown)) {
      conversation.addLine(latestLine);
      await _postConversation(id, conversation, silently: true);
    }
  });

  /// What the notification [id] leads to right now, which any isolate may
  /// have changed. `null` once it is gone.
  Future<NotificationTarget?> _shownTarget(
    int id, {
    required NotificationTarget ifUnknown,
  }) async {
    final List<ActiveNotification> active;
    try {
      active = await _plugin.getActiveNotifications();
    } on PlatformException {
      return ifUnknown;
    }
    for (final notification in active) {
      if (notification.id == id) {
        return NotificationTarget.decode(notification.payload) ?? ifUnknown;
      }
    }
    return null;
  }

  Future<void> init() async {
    if (_initialized) {
      return;
    }
    if (_initCompleter != null) {
      return _initCompleter!.future;
    }

    final completer = Completer<void>();
    _initCompleter = completer;

    try {
      final linux = _linux;
      if (linux != null) {
        // A bus that never answers must not hold up the launch.
        unawaited(
          linux.start(
            LinuxNotificationHandlers(
              onOpened: (roomId) => _open(_linuxTarget(roomId)),
              onMarkedRead: (roomId) =>
                  unawaited(performAction(_linuxTarget(roomId))),
              onReplied: (roomId, text) =>
                  unawaited(performAction(_linuxTarget(roomId), reply: text)),
              onDismissed: _forgetLinuxConversation,
            ),
          ),
        );
      } else {
        await _initializePlugin();
      }

      _initialized = true;
      completer.complete();
    } catch (error, stackTrace) {
      completer.completeError(error, stackTrace);
      rethrow;
    } finally {
      if (identical(_initCompleter, completer)) {
        _initCompleter = null;
      }
    }
  }

  Future<void> _initializePlugin() async {
    const androidSettings = AndroidInitializationSettings(
      '@drawable/ic_notification',
    );
    const darwinSettings = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );
    final windowsSettings = WindowsInitializationSettings(
      appName: 'Meteor',
      appUserModelId: _windowsAppUserModelId,
      guid: _windowsGuid,
      iconPath: _windowsIconPath,
    );

    final settings = InitializationSettings(
      android: androidSettings,
      iOS: darwinSettings,
      macOS: darwinSettings,
      windows: windowsSettings,
    );

    await _plugin.initialize(
      settings: settings,
      onDidReceiveNotificationResponse: _handleNotificationResponse,
      onDidReceiveBackgroundNotificationResponse: _isAndroid
          ? handleNotificationActionInBackground
          : null,
    );

    await _createAndroidChannel();

    if (_supportsLaunchDetails) {
      final launchDetails = await _plugin.getNotificationAppLaunchDetails();
      final launchResponse = launchDetails?.notificationResponse;
      if (launchDetails?.didNotificationLaunchApp == true &&
          launchResponse != null) {
        _handleNotificationResponse(launchResponse);
      }
    }
  }

  /// Switches notification texts owned by the app, such as the Android
  /// channel name, to the language of [l10n].
  Future<void> setLocalizations(AppLocalizations l10n) async {
    if (_l10n.localeName == l10n.localeName) {
      return;
    }
    _l10n = l10n;
    if (_initialized) {
      // Re-creating an existing channel only renames it.
      await _createAndroidChannel();
    }
  }

  Future<void> _createAndroidChannel() async {
    if (kIsWeb || !Platform.isAndroid) {
      return;
    }
    final androidPlugin = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    await androidPlugin?.createNotificationChannel(
      AndroidNotificationChannel(
        _androidChannelId,
        _l10n.notificationChannelName,
        description: _l10n.notificationChannelDescription,
        importance: Importance.high,
      ),
    );
  }

  /// Answers the request for permission in place of the system, as
  /// scenarios do where the permission cannot be granted beforehand.
  @visibleForTesting
  static Future<bool> Function()? debugPermissionRequest;

  Future<bool> requestPermission() async {
    if (debugPermissionRequest case final request?) {
      return request();
    }
    await init();

    if (kIsWeb) {
      return false;
    }

    if (Platform.isAndroid) {
      final androidPlugin = _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      final granted = await androidPlugin?.requestNotificationsPermission();
      return granted ?? false;
    }

    if (Platform.isIOS) {
      final iosPlugin = _plugin
          .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin
          >();
      final granted = await iosPlugin?.requestPermissions(
        alert: true,
        badge: true,
        sound: true,
      );
      return granted ?? false;
    }

    if (Platform.isMacOS) {
      final macPlugin = _plugin
          .resolvePlatformSpecificImplementation<
            MacOSFlutterLocalNotificationsPlugin
          >();
      final granted = await macPlugin?.requestPermissions(
        alert: true,
        badge: true,
        sound: true,
      );
      return granted ?? false;
    }

    // Linux and Windows do not use a runtime permission prompt here.
    return true;
  }

  /// Tells of the message of [notification], unless something told of it
  /// before: this isolate or another one, such as the one pushes come on,
  /// a notification service extension, or the same push delivered again. A
  /// message that reads better now than when it was told of is then shown as
  /// [replaceMessage] does.
  ///
  /// [inPlaceOfWithdrawn] tells of a message again that [withdrawMessage]
  /// took back, which still marks it for the ways that come after.
  Future<void> showMessage(
    RoomNotification notification, {
    bool inPlaceOfWithdrawn = false,
  }) async {
    final id = notificationIdFor(
      notification.accountId ?? _runningAccountId(),
      notification.roomId,
    );
    final showing = _show(
      notification,
      before: _showsUnderWay[id],
      inPlaceOfWithdrawn: inPlaceOfWithdrawn,
    );
    _showsUnderWay[id] = showing;
    try {
      await showing;
    } finally {
      if (identical(_showsUnderWay[id], showing)) {
        _showsUnderWay.remove(id);
      }
    }
  }

  /// Marks the message as told of, right before the system is asked to show
  /// it: iOS may suspend the app at any time, and a mark of a message the
  /// system never got keeps the notification service extension from telling
  /// of it. One that can't be marked is told of.
  Future<bool> _isFirst(
    RoomNotification notification,
    String? accountId,
  ) async {
    if (notification.eventId == null) {
      return true;
    }
    try {
      return await _isFirstToTell(notification, accountId);
    } on Object catch (error) {
      debugPrint('NotificationService: marking a message failed: $error');
      return true;
    }
  }

  /// Shows the message as [replaceMessage] does, as something else told of it
  /// already. [before] is the show of the room that was on its way, which may
  /// be the one that did.
  Future<void> _showAgain(
    RoomNotification notification,
    Future<void>? before,
  ) async {
    if (notification.isUnreadable) {
      return;
    }
    await before?.catchError((Object _) {});
    await _replace(notification);
  }

  Future<void> _show(
    RoomNotification notification, {
    required Future<void>? before,
    required bool inPlaceOfWithdrawn,
  }) async {
    final roomId = notification.roomId;
    final target = NotificationTarget(
      accountId: notification.accountId ?? _runningAccountId(),
      roomId: roomId,
      eventId: notification.eventId,
      timestamp: notification.line.timestamp,
    );
    final id = notificationIdFor(target.accountId, roomId);
    IsolateNameServer.removePortNameMapping(_repliedMark(id));
    final roomGeneration = _advanceRoomGeneration(id);
    final cancelAllGeneration = _cancelAllGeneration;
    bool superseded() =>
        _roomGenerations[id] != roomGeneration ||
        _cancelAllGeneration != cancelAllGeneration;

    Future<bool> toldNow() async =>
        await _isFirst(notification, target.accountId) || inPlaceOfWithdrawn;

    // Right away: the next message may overtake this one, and then shows it.
    final conversation = _keepsConversations
        ? (_conversations[id] ??= _Conversation()).add(notification, target)
        : null;

    await init();

    final linux = _linux;
    if (linux != null) {
      final image =
          await _avatars.prepareLoaded(
            roomId: roomId,
            avatarUrl: notification.senderAvatarUrl,
            path: notification.senderAvatarPath,
          ) ??
          await _avatars.prepare(
            roomId: roomId,
            avatarUrl: notification.avatarUrl,
            path: notification.avatarPath,
          );
      if (!await toldNow()) {
        conversation!.removeLine(notification.line);
        await _showAgain(notification, before);
        return;
      }
      if (!superseded()) {
        conversation!.image = image;
        await _showOnLinux(linux, conversation);
      }
      return;
    }

    final avatar = await _avatars.prepare(
      roomId: roomId,
      avatarUrl: notification.avatarUrl,
      path: notification.avatarPath,
    );

    if (conversation != null) {
      final senderAvatar =
          await _avatars.prepareLoaded(
            roomId: roomId,
            avatarUrl: notification.senderAvatarUrl,
            path: notification.senderAvatarPath,
          ) ??
          (notification.isDirect ? avatar : null);
      if (senderAvatar != null) {
        conversation.senderIcons[notification.line.senderId!] =
            senderAvatar.pngBytes;
      }
      // Before it may turn out superseded: the show that superseded it shows
      // its line too.
      if (!await toldNow()) {
        conversation.removeLine(notification.line);
        await _showAgain(notification, before);
        return;
      }
      await _serializePluginCall(() async {
        if (superseded()) {
          return;
        }
        await _postConversation(id, conversation, largeIcon: avatar?.pngBytes);
      });
      return;
    }

    final (details, avatarFile) = await _plainDetails(notification, avatar);
    try {
      if (!await toldNow()) {
        await _showAgain(notification, before);
        return;
      }
      await _serializePluginCall(() async {
        if (superseded()) {
          return;
        }
        _shownEvents[id] = notification.eventId;
        await _plugin.show(
          id: id,
          title: notification.roomName,
          body: notification.line.body,
          notificationDetails: details,
          payload: target.encode(),
        );
      });
    } finally {
      _releaseAvatarFile(avatarFile);
    }
  }

  void _releaseAvatarFile(String? path) {
    if (path != null) {
      _avatars.releaseTempPng(path);
    }
  }

  /// What a platform without conversations shows [notification] with, and
  /// the avatar file it shows, which stays until [_releaseAvatarFile] once
  /// the show is through. [silently] for a change to what the user was
  /// already alerted to.
  Future<(NotificationDetails, String?)> _plainDetails(
    RoomNotification notification,
    PreparedNotificationAvatar? avatar, {
    bool silently = false,
  }) async {
    final avatarPath = avatar == null
        ? null
        : await _avatars.holdTempPng(
            avatarUrl: notification.avatarUrl ?? notification.avatarPath!,
            avatar: avatar,
          );
    final interruptionLevel = notification.isMention
        ? InterruptionLevel.timeSensitive
        : InterruptionLevel.active;
    DarwinNotificationDetails darwin() => DarwinNotificationDetails(
      presentAlert: !silently,
      presentBadge: !silently,
      presentSound: !silently,
      presentBanner: silently ? false : null,
      presentList: silently ? true : null,
      interruptionLevel: interruptionLevel,
      attachments: _darwinAttachments(avatarPath),
    );
    final details = NotificationDetails(
      iOS: darwin(),
      macOS: darwin(),
      windows: WindowsNotificationDetails(
        audio: silently ? WindowsNotificationAudio.silent() : null,
        images: avatarPath == null
            ? const <WindowsImage>[]
            : <WindowsImage>[
                WindowsImage(
                  Uri.file(avatarPath),
                  altText: notification.roomName,
                  placement: WindowsImagePlacement.appLogoOverride,
                  crop: WindowsImageCrop.circle,
                ),
              ],
      ),
    );
    return (details, avatarPath);
  }

  /// Has the line of [notification], shown before as encrypted and of the same
  /// sender and moment, say what it turned out to say. It came in earlier to
  /// the user, so nothing alerts them, and a notification they took away stays
  /// away. Messages shown since stay as they are, and tapping still leads to
  /// the latest of them.
  Future<void> replaceMessage(RoomNotification notification) async {
    final id = notificationIdFor(
      notification.accountId ?? _runningAccountId(),
      notification.roomId,
    );
    // The key may overtake the notification it opens, which has yet to show
    // and would then look taken away.
    await _showsUnderWay[id]?.catchError((Object _) {});
    await _replace(notification);
  }

  Future<void> _replace(RoomNotification notification) async {
    await init();
    final target = NotificationTarget(
      accountId: notification.accountId ?? _runningAccountId(),
      roomId: notification.roomId,
      eventId: notification.eventId,
      timestamp: notification.line.timestamp,
    );
    final id = notificationIdFor(target.accountId, notification.roomId);

    final linux = _linux;
    if (linux != null) {
      final conversation = _conversations[id];
      if (conversation != null &&
          linux.shows(notification.roomId) &&
          conversation.replaceLine(notification.line)) {
        await _showOnLinux(linux, conversation, silently: true);
      }
      return;
    }

    final avatar = await _avatars.prepare(
      roomId: notification.roomId,
      avatarUrl: notification.avatarUrl,
      path: notification.avatarPath,
    );
    if (_isAndroid) {
      await _serializePluginCall(() async {
        final shown = await _activeStyle(id);
        final lines = [
          for (final message in shown?.messages ?? const <Message>[])
            _lineOf(message),
        ];
        var same = lines.where(notification.line.isSameMessageAs).firstOrNull;
        NotificationLine? without;
        // A push that could not read its message told of it without its
        // sender or moment, but the notification still leads to its event.
        if (same == null &&
            lines.isNotEmpty &&
            notification.eventId != null &&
            (await _shownTarget(
                  id,
                  ifUnknown: NotificationTarget(roomId: notification.roomId),
                ))?.eventId ==
                notification.eventId) {
          same = without = lines.last;
        }
        if (same == null ||
            (without == null && same.text == notification.line.text)) {
          return;
        }
        // A push may have shown it without this process knowing, in which
        // case what the system leads to stays.
        final conversation = _conversations[id] ??= _Conversation()
          ..add(
            notification,
            await _shownTarget(id, ifUnknown: target) ?? target,
          );
        await _postConversation(
          id,
          conversation..addLine(notification.line),
          largeIcon: avatar?.pngBytes,
          silently: true,
          without: without,
        );
      });
      return;
    }

    final (details, avatarFile) = await _plainDetails(
      notification,
      avatar,
      silently: true,
    );
    try {
      await _serializePluginCall(() async {
        if (_shownEvents[id] != notification.eventId) {
          return;
        }
        final shown = await _plugin.getActiveNotifications();
        if (shown.every((active) => active.id != id)) {
          return;
        }
        await _plugin.show(
          id: id,
          title: notification.roomName,
          body: notification.line.body,
          notificationDetails: details,
          payload: target.encode(),
        );
      });
    } finally {
      _releaseAvatarFile(avatarFile);
    }
  }

  /// Takes the line of [notification] out of its room's notification, for a
  /// message that turned out to be told of otherwise, as a call is by its
  /// own alerts. The notification goes once nothing else is left in it;
  /// messages shown since stay, without alerting anyone again, and one on its
  /// way still comes as it would have.
  Future<void> withdrawMessage(RoomNotification notification) async {
    await init();
    final roomId = notification.roomId;
    final line = notification.line;
    final id = notificationIdFor(
      notification.accountId ?? _runningAccountId(),
      roomId,
    );
    await _showsUnderWay[id]?.catchError((Object _) {});

    final linux = _linux;
    if (linux != null) {
      final conversation = _conversations[id];
      if (conversation == null ||
          !linux.shows(roomId) ||
          !conversation.removeLine(line)) {
        return;
      }
      if (conversation.lines.isEmpty) {
        _dropShown(id);
        await linux.close(roomId);
      } else {
        await _showOnLinux(linux, conversation, silently: true);
      }
      return;
    }

    if (_isAndroid) {
      await _serializePluginCall(() async {
        final shown = await _activeStyle(id);
        final lines = [
          for (final message in shown?.messages ?? const <Message>[])
            _lineOf(message),
        ];
        final kept = lines.where((shown) => !line.isSameMessageAs(shown));
        if (kept.length == lines.length) {
          return;
        }
        final pending = _conversations[id];
        if (kept.isEmpty) {
          pending?.removeLine(line);
          if (!(pending?.hasUnshownLines ?? false)) {
            _dropShown(id);
          }
          await _plugin.cancel(id: id);
          return;
        }
        final conversation = _conversations[id] ??= _Conversation();
        // A message on its way has set where the notification leads.
        if (!conversation.hasUnshownLines) {
          final target = NotificationTarget(
            accountId: notification.accountId ?? _runningAccountId(),
            roomId: roomId,
            eventId: notification.eventId,
            timestamp: line.timestamp,
          );
          conversation
            ..target = await _shownTarget(id, ifUnknown: target) ?? target
            ..roomName = shown?.conversationTitle ?? notification.roomName
            ..isDirect = !(shown?.groupConversation ?? !notification.isDirect);
        }
        conversation.removeLine(line);
        await _postConversation(
          id,
          conversation,
          silently: true,
          without: line,
          leavesUnshown: true,
        );
      });
      return;
    }

    await _serializePluginCall(() async {
      if (!await _showsEvent(id, notification.eventId)) {
        return;
      }
      _dropShown(id);
      await _plugin.cancel(id: id);
    });
  }

  /// Whether the notification [id], which shows a single message, is of
  /// [eventId]: as this process showed it, or else as the system has it,
  /// for one that a push handler or the app as it ran before put up.
  Future<bool> _showsEvent(int id, String? eventId) async {
    if (_shownEvents.containsKey(id)) {
      return _shownEvents[id] == eventId;
    }
    if (eventId == null) {
      return false;
    }
    const unknown = NotificationTarget(roomId: '');
    final shown = await _shownTarget(id, ifUnknown: unknown);
    return shown?.eventId == eventId;
  }

  /// [withdrawMessage] for a message that was redacted, whose words nothing
  /// may keep showing: also the push of it that the system showed by itself
  /// on iOS and macOS goes.
  Future<void> withdrawRedacted(RoomNotification notification) async {
    await withdrawMessage(notification);
    final eventId = notification.eventId;
    if (eventId != null) {
      await _removeDeliveredEventPushes(eventId);
    }
  }

  Future<void> _showOnLinux(
    LinuxNotifications linux,
    _Conversation conversation, {
    bool silently = false,
  }) => linux.show(
    roomId: conversation.target.roomId,
    title: conversation.roomName,
    body: conversation.lines.map((line) => line.body).join('\n'),
    labels: LinuxNotificationLabels(
      open: _l10n.notificationOpenAction,
      markRead: _l10n.notificationMarkReadAction,
      reply: _l10n.notificationReplyAction,
      replyPlaceholder: _l10n.notificationReplyHint,
    ),
    image: conversation.image,
    silently: silently,
  );

  /// Adds what [conversation] has not shown yet to what the system shows.
  /// Must run as a plugin call, for a show not to read what another one is
  /// about to replace.
  /// [without] is a line the system shows that is to go.
  Future<void> _postConversation(
    int id,
    _Conversation conversation, {
    Uint8List? largeIcon,
    bool silently = false,
    NotificationLine? without,
    bool leavesUnshown = false,
  }) async {
    final shown = await _activeStyle(id);
    final lines = mergeConversation([
      for (final message in shown?.messages ?? const <Message>[])
        if (without == null || !without.isSameMessageAs(_lineOf(message)))
          _lineOf(message),
    ], leavesUnshown ? const [] : conversation.takeUnshown());
    final me = Person(key: _ownPersonKey, name: _l10n.notificationYou);
    await _plugin.show(
      id: id,
      title: conversation.roomName,
      body: lines.last.text,
      payload: conversation.target.encode(),
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          _androidChannelId,
          _l10n.notificationChannelName,
          channelDescription: _l10n.notificationChannelDescription,
          importance: Importance.high,
          priority: Priority.high,
          category: AndroidNotificationCategory.message,
          onlyAlertOnce: silently,
          largeIcon: largeIcon == null
              ? null
              : ByteArrayAndroidBitmap(largeIcon),
          styleInformation: MessagingStyleInformation(
            me,
            conversationTitle: conversation.roomName,
            groupConversation: !conversation.isDirect,
            messages: [
              for (final line in lines) _messageOf(line, conversation),
            ],
          ),
          actions: [
            AndroidNotificationAction(
              _replyActionId,
              _l10n.notificationReplyAction,
              cancelNotification: false,
              allowGeneratedReplies: true,
              semanticAction: SemanticAction.reply,
              inputs: [
                AndroidNotificationActionInput(
                  label: _l10n.notificationReplyHint,
                ),
              ],
            ),
            AndroidNotificationAction(
              _markReadActionId,
              _l10n.notificationMarkReadAction,
              semanticAction: SemanticAction.markAsRead,
            ),
          ],
        ),
      ),
    );
  }

  NotificationLine _lineOf(Message message) {
    final person = message.person;
    return NotificationLine(
      senderId: person?.key,
      senderName: person?.name,
      text: message.text,
      body: message.text,
      timestamp: message.timestamp,
    );
  }

  /// The system hands back no pictures of the people it shows, so whoever
  /// this process has none of goes without.
  Message _messageOf(NotificationLine line, _Conversation conversation) {
    final senderId = line.senderId;
    if (senderId == null) {
      return Message(line.text, line.timestamp, null);
    }
    final icon = conversation.senderIcons[senderId];
    return Message(
      line.text,
      line.timestamp,
      Person(
        key: senderId,
        name: line.senderName,
        icon: icon == null ? null : ByteArrayAndroidIcon(icon),
      ),
    );
  }

  Future<MessagingStyleInformation?> _activeAndroidStyle(int id) async {
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    try {
      return await android?.getActiveNotificationMessagingStyle(id: id);
    } on PlatformException {
      return null;
    }
  }

  /// Carries out a button of the notification of [target]: replying with
  /// [reply] if given, and marking the room as read either way. Marking it
  /// read takes the notification away; replying adds the reply to it, or that
  /// it is not sent, and leaves it up.
  Future<void> performAction(NotificationTarget target, {String? reply}) async {
    await init();
    if (reply == null) {
      await _cancelTarget(target);
      await _runAction(target, null);
      return;
    }
    if (reply.trim().isEmpty) {
      return;
    }
    final id = notificationIdFor(target.accountId, target.roomId);
    _setReplyMark(_replyUnderwayMark(id));
    var outcome = NotificationActionOutcome.replyNotSent;
    try {
      outcome = await _runAction(target, reply);
      if (outcome != NotificationActionOutcome.replyNotSent) {
        _setReplyMark(_repliedMark(id));
        await _showOwnLine(target, reply, evenIfGone: false);
      } else {
        await _showOwnLine(
          target,
          _l10n.notificationReplyNotSent(reply),
          evenIfGone: true,
        );
      }
    } finally {
      IsolateNameServer.removePortNameMapping(_replyUnderwayMark(id));
      IsolateNameServer.lookupPortByName(_replyReportsPortName)?.send(id);
    }
  }

  /// Adds [text] to what the notification of [target] shows by now, which may
  /// be a message that came in during the reply: that one stays what the
  /// notification leads to. Only [evenIfGone] brings back a notification that
  /// was taken away in the meantime.
  Future<void> _showOwnLine(
    NotificationTarget target,
    String text, {
    required bool evenIfGone,
  }) async {
    final id = notificationIdFor(target.accountId, target.roomId);
    final line = NotificationLine.own(text, timestamp: DateTime.now());
    final linux = _linux;
    if (linux != null) {
      final conversation = _conversations[id];
      if (conversation != null) {
        await _showOnLinux(linux, conversation.addLine(line));
      }
      return;
    }
    await _serializePluginCall(() async {
      final latest = await _shownTarget(id, ifUnknown: target);
      if (latest == null && !evenIfGone) {
        return;
      }
      final conversation = _conversations[id] ??= _Conversation();
      final shown = await _activeStyle(id);
      conversation
        ..target = latest ?? target
        ..roomName = shown?.conversationTitle ?? conversation.roomName
        ..isDirect = !(shown?.groupConversation ?? !conversation.isDirect)
        ..addLine(line);
      await _postConversation(id, conversation, silently: true);
    });
  }

  NotificationTarget _linuxTarget(String roomId) {
    for (final conversation in _conversations.values) {
      if (conversation.target.roomId == roomId) {
        return conversation.target;
      }
    }
    return NotificationTarget(roomId: roomId);
  }

  void _forgetLinuxConversation(String roomId) {
    _conversations.removeWhere(
      (_, conversation) => conversation.target.roomId == roomId,
    );
  }

  Future<void> _cancelTarget(NotificationTarget target) => _cancelIds(
    target.roomId,
    target.accountId,
    [notificationIdFor(target.accountId, target.roomId)],
  );

  /// The IDs the notification of [roomId] of the running account may have:
  /// also the one from before that account was known.
  Set<int> _idsOfRunningAccount(String roomId) => {
    notificationIdFor(_runningAccountId(), roomId),
    notificationIdFor(null, roomId),
  };

  /// Takes the notification of [roomId] of the running account away, unless
  /// the reply it carries is still on its way.
  Future<void> cancelRoom(String roomId) => _cancelIds(
    roomId,
    _runningAccountId(),
    _idsOfRunningAccount(roomId),
    unless: _isReplyUnderway,
  );

  /// As [cancelRoom], for having seen the room read: not a reason to take
  /// away a reply the user just sent, which is what read the room.
  Future<void> cancelReadRoom(String roomId) => _cancelIds(
    roomId,
    _runningAccountId(),
    _idsOfRunningAccount(roomId),
    unless: _staysThoughRead,
  );

  /// [unless] is asked again right before cancelling, as a reply may have
  /// started while the calls before this one ran.
  Future<void> _cancelIds(
    String roomId,
    String? accountId,
    Iterable<int> ids, {
    bool Function(int id)? unless,
  }) async {
    bool cancels(int id) => !(unless?.call(id) ?? false);
    final cancelled = ids.where(cancels).toList(growable: false);
    if (cancelled.isEmpty) {
      return;
    }
    cancelled.forEach(_forgetNotification);
    if (!_initialized) {
      return;
    }
    final linux = _linux;
    if (linux != null) {
      // Goes by room, which would take the kept IDs along.
      if (cancelled.length == ids.length) {
        unawaited(linux.close(roomId));
      }
      return;
    }
    await _serializePluginCall(
      () => Future.wait([
        for (final id in cancelled)
          if (cancels(id)) _plugin.cancel(id: id),
        _removeDeliveredPushes(roomId, accountId: accountId),
      ]),
    );
  }

  void _forgetNotification(int id) {
    _advanceRoomGeneration(id);
    _dropShown(id);
  }

  /// Forgets what the notification [id] shows, but not a show on its way to
  /// it, which brings what it needs itself.
  void _dropShown(int id) {
    _conversations.remove(id);
    _shownEvents.remove(id);
    IsolateNameServer.removePortNameMapping(_repliedMark(id));
  }

  /// Whether the system outlives this process with what it shows, leaving
  /// notifications up that only a look at the rooms can clear.
  bool get keepsNotificationsUp => _isAndroid;

  /// Takes the notifications of the running account's [readRooms] away that
  /// are still up from when the app did not run. A notification of a message
  /// these rooms have not caught up with stays, as does one that a show is
  /// about to update.
  Future<void> cancelReadRooms(Map<String, ReadRoom> readRooms) async {
    if (!_isAndroid) {
      return;
    }
    await init();
    await _serializePluginCall(() async {
      final List<ActiveNotification> active;
      try {
        active = await _plugin.getActiveNotifications();
      } on PlatformException {
        return;
      }
      final runningAccountId = _runningAccountId();
      for (final notification in active) {
        final id = notification.id;
        final target = NotificationTarget.decode(notification.payload);
        final room = readRooms[target?.roomId];
        if (id != null &&
            target != null &&
            room != null &&
            (target.accountId == null ||
                target.accountId == runningAccountId) &&
            target.isCoveredBy(room) &&
            !_staysThoughRead(id) &&
            !(_conversations[id]?.hasUnshownLines ?? false)) {
          _forgetNotification(id);
          await _plugin.cancel(id: id);
        }
      }
    });
  }

  Future<void> cancelAll() async {
    _cancelAllGeneration++;
    _roomGenerations.clear();
    _conversations.clear();
    _shownEvents.clear();
    if (!_initialized) {
      return;
    }
    final linux = _linux;
    if (linux != null) {
      unawaited(linux.closeAll());
      return;
    }
    await _serializePluginCall(_plugin.cancelAll);
  }

  Future<T> _serializePluginCall<T>(Future<T> Function() call) {
    final result = _pluginCalls.then((_) => call());
    _pluginCalls = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  int _advanceRoomGeneration(int id) {
    final generation = (_roomGenerations[id] ?? 0) + 1;
    _roomGenerations[id] = generation;
    return generation;
  }

  /// Keeps IDs positive and stable across process restarts, so a room's
  /// notification is found again. Includes the account, as two accounts in
  /// one room must not share a conversation that replies through either.
  static int notificationIdFor(String? accountId, String roomId) {
    final key = accountId == null ? roomId : '$accountId|$roomId';
    return key.hashCode & 0x7fffffff;
  }

  /// Changes with the events, so it is the account whose room state is being
  /// handled, unlike the list of accounts, which refreshes after a switch.
  static String? _accountRunningNow() =>
      MeteorNative.foregroundAccountIdIfRunning;

  static Future<bool> _markToldInHub(
    RoomNotification notification,
    String? accountId,
  ) async {
    final told = await markTold(
      dataDir: await AppDataDirectory.resolve(),
      accountId: accountId,
      roomId: notification.roomId,
      eventId: notification.eventId!,
    );
    // Told of as before there were marks.
    return told ?? true;
  }

  static Future<NotificationActionOutcome> _runActionInHub(
    NotificationTarget target,
    String? reply,
  ) async => runNotificationAction(
    dataDir: await AppDataDirectory.resolve(),
    target: target,
    reply: reply,
  );

  static bool get _supportsLaunchDetails {
    if (kIsWeb) {
      return false;
    }
    return Platform.isAndroid ||
        Platform.isIOS ||
        Platform.isMacOS ||
        Platform.isWindows;
  }

  static List<DarwinNotificationAttachment>? _darwinAttachments(
    String? avatarPath,
  ) {
    if (avatarPath == null) {
      return null;
    }
    return <DarwinNotificationAttachment>[
      DarwinNotificationAttachment(avatarPath),
    ];
  }

  void _handleNotificationResponse(NotificationResponse response) {
    if (darwinCallNotifications?.handleResponse(response) ?? false) {
      return;
    }
    if (_windowsCalls?.handleActivation(response.payload) ?? false) {
      return;
    }
    final target = NotificationTarget.decode(response.payload);
    if (target != null) {
      _open(target);
      unawaited(_raiseWindow());
    }
  }

  /// Windows only hands a toast click to the app, which stays minimized or
  /// behind other windows unless it comes forward itself.
  static Future<void> _raiseWindowsWindow() async {
    if (!kIsWeb && Platform.isWindows) {
      await _windowChannel.invokeMethod<void>('raise');
    }
  }

  void _open(NotificationTarget target) {
    if (_tappedTargets.hasListener) {
      _tappedTargets.add(target);
    } else {
      _unclaimedTap = target;
    }
  }

  void _deliverUnclaimedTap() {
    final target = _unclaimedTap;
    _unclaimedTap = null;
    if (target != null) {
      _tappedTargets.add(target);
    }
  }
}

typedef _ActionRunner = Future<NotificationActionOutcome> Function(
  NotificationTarget target,
  String? reply,
);

/// A room's notification as this process knows it.
class _Conversation {
  NotificationTarget target = const NotificationTarget(roomId: '');
  String roomName = 'Meteor';
  bool isDirect = false;
  PreparedNotificationAvatar? image;

  /// The conversation so far on Linux, which keeps it here. On Android, the
  /// lines the system does not show yet.
  List<NotificationLine> lines = [];
  final Map<String, Uint8List> senderIcons = {};

  /// The last line handed to the system, for when it has to be shown again.
  NotificationLine? latestLine;

  _Conversation add(RoomNotification notification, NotificationTarget target) {
    this.target = target;
    roomName = notification.roomName;
    isDirect = notification.isDirect;
    return addLine(notification.line);
  }

  _Conversation addLine(NotificationLine line) {
    lines = mergeConversation(lines, [line]);
    return this;
  }

  /// Whether a line of the same message was there to take the place of.
  bool replaceLine(NotificationLine line) {
    if (!lines.any(line.isSameMessageAs)) {
      return false;
    }
    addLine(line);
    return true;
  }

  /// Whether a line of the same message was there to take out.
  bool removeLine(NotificationLine line) {
    final before = lines.length;
    lines = [
      for (final kept in lines)
        if (!line.isSameMessageAs(kept)) kept,
    ];
    if (latestLine?.isSameMessageAs(line) ?? false) {
      latestLine = null;
    }
    return lines.length != before;
  }

  List<NotificationLine> takeUnshown() {
    final unshown = lines;
    final latest = latestLine;
    if (unshown.isNotEmpty &&
        (latest == null || !latest.timestamp.isAfter(unshown.last.timestamp))) {
      latestLine = unshown.last;
    }
    lines = [];
    return unshown;
  }

  bool get hasUnshownLines => lines.isNotEmpty;
}

/// Runs a button of an Android notification, on the background isolate the
/// plugin starts for them: the app may not be running at all.
@pragma('vm:entry-point')
Future<void> handleNotificationActionInBackground(
  NotificationResponse response,
) async {
  final target = NotificationTarget.decode(response.payload);
  if (target == null) {
    return;
  }
  final dataDir = await AppDataDirectory.resolve();
  final settings = AppSettingsController(dataDir: dataDir);
  await settings.load();
  final service = NotificationService.instance;
  await service.setLocalizations(appLocalizationsFor(settings.language));
  await service.performAction(
    target,
    reply: response.actionId == NotificationService._replyActionId
        ? response.input ?? ''
        : null,
  );
}

/// The plugin's toasts, for [WindowsCallNotifications].
class _PluginToasts implements WindowsToasts {
  _PluginToasts(this._service);

  final NotificationService _service;

  FlutterLocalNotificationsWindows? get _windows => _service._plugin
      .resolvePlatformSpecificImplementation<
        FlutterLocalNotificationsWindows
      >();

  @override
  Future<bool> show(int id, String xml) => _run(() async {
    final windows = _windows;
    if (windows == null) return false;
    await windows.showRawXml(id: id, xml: xml);
    return true;
  });

  @override
  Future<void> cancel(int id) => _run(() async {
    await _windows?.cancel(id: id);
    return true;
  });

  /// From the runner, as the plugin tells only the IDs of delivered toasts.
  static const _history = MethodChannel('cc.lxy.meteor/toast_history');

  @override
  Future<List<DeliveredToast>> delivered() async {
    final List<Object?>? toasts;
    try {
      toasts = await _history.invokeListMethod<Object?>('delivered');
    } on PlatformException {
      return const [];
    } on MissingPluginException {
      return const [];
    }
    return [
      for (final toast in toasts ?? const <Object?>[])
        if (toast case {'tag': final String tag, 'launch': final String? launch}
            when int.tryParse(tag) != null)
          (id: int.parse(tag), launch: launch),
    ];
  }

  /// Like other desktop integration, a toast that cannot be shown or taken
  /// back is not an error: the app's own incoming call view tells of it.
  Future<bool> _run(Future<bool> Function() call) async {
    try {
      await _service.init();
      return await _service._serializePluginCall(call);
    } on Exception {
      // As thrown when Windows refuses the toast.
    } on ArgumentError {
      // As thrown for XML Windows cannot read.
    } on StateError {
      // As thrown when the plugin could not start.
    }
    return false;
  }
}
