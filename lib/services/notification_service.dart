import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/darwin_platform.dart';
import 'package:meteor/services/linux_notifications.dart';
import 'package:meteor/services/notification_avatar.dart';

/// Thin wrapper around [FlutterLocalNotificationsPlugin], or on Linux
/// [LinuxNotifications], for Meteor.
///
/// Handles platform initialization, permission prompts, and room-scoped
/// notification show/cancel. Higher-level filtering belongs in
/// [NotificationCoordinator].
class NotificationService {
  NotificationService._({
    FlutterLocalNotificationsPlugin? plugin,
    NotificationAvatarLoader? avatars,
    this._linux,
    Future<void> Function()? raiseWindow,
  }) : _plugin = plugin ?? FlutterLocalNotificationsPlugin(),
       _avatars = avatars ?? NotificationAvatarLoader.instance,
       _raiseWindow = raiseWindow ?? _raiseWindowsWindow;

  @visibleForTesting
  NotificationService.forTesting({
    required FlutterLocalNotificationsPlugin plugin,
    required NotificationAvatarLoader avatars,
    LinuxNotifications? linux,
    Future<void> Function()? raiseWindow,
  }) : this._(
         plugin: plugin,
         avatars: avatars,
         linux: linux,
         raiseWindow: raiseWindow,
       );

  static final NotificationService instance = NotificationService._(
    linux: !kIsWeb && Platform.isLinux ? LinuxNotifications() : null,
  );

  static const _windowChannel = MethodChannel('cc.lxy.meteor/window');
  static const _androidChannelId = 'messages';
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
  final Future<void> Function() _raiseWindow;
  late final StreamController<String> _tappedRoomIds =
      StreamController<String>.broadcast(onListen: _deliverUnclaimedTap);

  /// `main()` initializes the service, which reports the launch tap, before
  /// the app subscribes; a broadcast stream would drop that tap.
  String? _unclaimedTapRoomId;

  /// Advanced by every show and cancel. A show still awaiting its avatar
  /// compares them before presenting, so it neither revives a cancelled
  /// notification nor replaces a newer one for the same room.
  final Map<String, int> _roomGenerations = {};
  int _cancelAllGeneration = 0;

  /// Plugin shows and cancels run one at a time, so a cancel cannot overtake
  /// the show before it. [LinuxNotifications] orders its own calls, without
  /// making cancels wait for a server that may never answer.
  Future<void> _pluginCalls = Future.value();

  bool _initialized = false;
  Completer<void>? _initCompleter;

  /// Starts in the system language, as notifications may initialize before
  /// the app settings are loaded.
  AppLocalizations _l10n = appLocalizationsFor(AppLanguage.system);

  Stream<String> get onNotificationTapped => _tappedRoomIds.stream;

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
        unawaited(linux.start(onOpened: _openRoom));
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

  Future<bool> requestPermission() async {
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

  Future<void> showMessage({
    required String roomId,
    required String roomName,
    required String body,
    required bool isMention,
    String? avatarUrl,
    String? senderAvatarUrl,
  }) async {
    final roomGeneration = _advanceRoomGeneration(roomId);
    final cancelAllGeneration = _cancelAllGeneration;
    bool superseded() =>
        _roomGenerations[roomId] != roomGeneration ||
        _cancelAllGeneration != cancelAllGeneration;

    await init();

    final linux = _linux;
    if (linux != null) {
      final image =
          await _avatars.prepareLoaded(
            roomId: roomId,
            avatarUrl: senderAvatarUrl,
          ) ??
          await _avatars.prepare(roomId: roomId, avatarUrl: avatarUrl);
      if (!superseded()) {
        await linux.show(
          roomId: roomId,
          title: roomName,
          body: body,
          openActionLabel: _l10n.notificationOpenAction,
          image: image,
        );
      }
      return;
    }

    final avatar = await _avatars.prepare(roomId: roomId, avatarUrl: avatarUrl);
    final avatarPath = avatar == null
        ? null
        : await _avatars.writeTempPng(avatarUrl: avatarUrl!, avatar: avatar);

    final details = NotificationDetails(
      android: AndroidNotificationDetails(
        _androidChannelId,
        _l10n.notificationChannelName,
        channelDescription: _l10n.notificationChannelDescription,
        importance: Importance.high,
        priority: Priority.high,
        category: AndroidNotificationCategory.message,
        styleInformation: BigTextStyleInformation(body),
        largeIcon: avatar == null
            ? null
            : ByteArrayAndroidBitmap(avatar.pngBytes),
      ),
      iOS: DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: true,
        presentSound: true,
        interruptionLevel: isMention
            ? InterruptionLevel.timeSensitive
            : InterruptionLevel.active,
        attachments: _darwinAttachments(avatarPath),
      ),
      macOS: DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: true,
        presentSound: true,
        interruptionLevel: isMention
            ? InterruptionLevel.timeSensitive
            : InterruptionLevel.active,
        attachments: _darwinAttachments(avatarPath),
      ),
      windows: WindowsNotificationDetails(
        images: avatarPath == null
            ? const <WindowsImage>[]
            : <WindowsImage>[
                WindowsImage(
                  Uri.file(avatarPath),
                  altText: roomName,
                  placement: WindowsImagePlacement.appLogoOverride,
                  crop: WindowsImageCrop.circle,
                ),
              ],
      ),
    );

    await _serializePluginCall(() async {
      if (superseded()) {
        return;
      }
      await _plugin.show(
        id: notificationIdForRoom(roomId),
        title: roomName,
        body: body,
        notificationDetails: details,
        payload: roomId,
      );
    });
  }

  Future<void> cancelRoom(String roomId) async {
    _advanceRoomGeneration(roomId);
    if (!_initialized) {
      return;
    }
    final linux = _linux;
    if (linux != null) {
      unawaited(linux.close(roomId));
      return;
    }
    await _serializePluginCall(
      () => Future.wait([
        _plugin.cancel(id: notificationIdForRoom(roomId)),
        DarwinPlatform.removeDeliveredNotifications(roomId),
      ]),
    );
  }

  Future<void> cancelAll() async {
    _cancelAllGeneration++;
    _roomGenerations.clear();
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

  Future<void> _serializePluginCall(Future<void> Function() call) {
    final result = _pluginCalls.then((_) => call());
    _pluginCalls = result.catchError((Object _) {});
    return result;
  }

  int _advanceRoomGeneration(String roomId) {
    final generation = (_roomGenerations[roomId] ?? 0) + 1;
    _roomGenerations[roomId] = generation;
    return generation;
  }

  static int notificationIdForRoom(String roomId) {
    // Keep IDs positive and stable across process restarts so room
    // notifications replace each other instead of stacking endlessly.
    return roomId.hashCode & 0x7fffffff;
  }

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
    final roomId = response.payload;
    if (roomId != null && roomId.isNotEmpty) {
      _openRoom(roomId);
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

  void _openRoom(String roomId) {
    if (_tappedRoomIds.hasListener) {
      _tappedRoomIds.add(roomId);
    } else {
      _unclaimedTapRoomId = roomId;
    }
  }

  void _deliverUnclaimedTap() {
    final roomId = _unclaimedTapRoomId;
    _unclaimedTapRoomId = null;
    if (roomId != null) {
      _tappedRoomIds.add(roomId);
    }
  }
}
