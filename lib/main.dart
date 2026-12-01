import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/services.dart' show SystemNavigator;
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/call/call_layer.dart';
import 'package:meteor/pages/chat_room/audio/message_audio.dart'
    show bindVoicePlaybackSettings;
import 'package:meteor/pages/app_lock/app_lock_gate.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/rust_licenses.dart';
import 'package:meteor/services/sound_licenses.dart';
import 'package:meteor/services/notification_coordinator.dart'
    show NotificationCoordinator, NotificationCoordinatorScope;
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/services/account_scope.dart';
import 'package:meteor/services/accounts.dart';
import 'package:meteor/services/app_data_directory.dart';
import 'package:meteor/services/call/call_alerts.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/call/call_session_link.dart';
import 'package:meteor/services/call/call_system.dart';
import 'package:meteor/services/call/camera_portal.dart';
import 'package:meteor/services/call/camera_question_exit.dart';
import 'package:meteor/services/call/screen_source_watcher.dart';
import 'package:meteor/services/call/system_screen_picker.dart';
import 'package:meteor/services/chat_sounds.dart';
import 'package:meteor/services/linux_window_frame.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/services/notification_activation.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/own_presence_reporter.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/services/incoming_shares.dart';
import 'package:meteor/services/push/fcm_registration.dart';
import 'package:meteor/services/push/push_manager.dart' show PushManager;
import 'package:meteor/services/sign_out.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';
import 'package:meteor/services/app_lock/app_lock_store.dart';
import 'package:meteor/services/app_lock/sign_out_everywhere.dart';
import 'package:meteor/services/android_night_mode.dart';
import 'package:meteor/services/system_links.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/widgets/linux_header_bar_sync.dart';
import 'package:meteor/widgets/page_depth_observer.dart';
import 'package:meteor/widgets/menu_row.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/share_extension/main.dart' as share_extension;
import 'package:meteor_files/meteor_files.dart' show BrowserSignIn;
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/root_page_switcher.dart';
import 'package:meteor/widgets/snapshot_boundary.dart';
import 'package:meteor/widgets/verification_flows_dialog.dart';

// Keeps the entrypoint of the debug build's DebugPushReceiver in the program,
// which nothing else refers to.
export 'package:meteor/services/push/debug_push.dart' show debugPushMain;

/// What the share extensions of iOS and macOS start instead of [main]. It is
/// here because the macOS engine only finds entrypoints of the root library.
@pragma('vm:entry-point')
void shareExtensionMain() => share_extension.runShareExtension();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  registerSoundLicenses();
  registerRustLicenses();
  // Started first so the fc-match processes overlap the rest of startup; the
  // saved language usually follows the system.
  final systemFontLanguage = _fontLanguage(AppLanguage.system);
  final systemFonts = _resolveFonts(systemFontLanguage);
  await LinuxWindowFrame.initialize();
  unawaited(SystemLinks(MatrixLinkRouter.instance).listen());
  unawaited(IncomingShares.instance.listen());
  SystemScreenPicker.attach();
  NativeScreenSourceWatcher.attach();
  final dataDir = await AppDataDirectory.prepare();
  MeteorNative.initialize();
  await NotificationService.instance.init();
  await fcmTransport?.beforeRunApp();
  // Loaded before the first frame so it already uses the saved theme and
  // language instead of flashing the defaults.
  final settings = AppSettingsController(dataDir: dataDir);
  await settings.load();
  // The system color is only awaited when it is the theme seed, so other
  // launches do not wait on a platform channel round trip.
  final systemAccentColorLoad = settings.refreshSystemAccentColor();
  if (settings.followSystemAccentColor) {
    await systemAccentColorLoad;
  }
  // Awaited so the first frame already uses the system fonts; each query
  // gives up after fontQueryTimeout.
  final fontLanguage = _fontLanguage(settings.language);
  final fonts = await (fontLanguage == systemFontLanguage
      ? systemFonts
      : _resolveFonts(fontLanguage));
  // Loaded before the first frame as well: a locked app draws nothing else.
  final appLock = AppLockController(store: AppLockStore(dataDir));
  await appLock.load();
  runApp(
    MainApp(
      dataDir: dataDir,
      settings: settings,
      initialFonts: fonts,
      appLock: appLock,
    ),
  );
}

String _fontLanguage(AppLanguage language) {
  final dispatcher = PlatformDispatcher.instance;
  return fontconfigLanguage(
    language.locale ?? dispatcher.locale,
    dispatcher.locales,
  );
}

Future<AppFonts> _resolveFonts(String fontLanguage) async {
  if (!Platform.isLinux) {
    return AppFonts.platformDefault();
  }
  return resolveLinuxFonts(fontLanguage);
}

enum AppAuthState { checking, authenticated, unauthenticated, unavailable }

class MainApp extends StatefulWidget {
  const MainApp({
    required this.dataDir,
    required this.settings,
    required this.initialFonts,
    this.appLock,
    @visibleForTesting this.notificationTaps,
    super.key,
  });

  final String dataDir;
  final AppSettingsController settings;
  final AppFonts initialFonts;

  /// Already loaded, so the first frame knows whether the app is locked.
  /// Without one the app has no lock until the user sets it up.
  final AppLockController? appLock;
  final NotificationTapRouter? notificationTaps;

  @override
  State<MainApp> createState() => _MainAppState();
}

class _MainAppState extends State<MainApp> {
  late final AppLifecycleListener _listener;
  late final StreamSubscription _loginCompletedSubscription;
  late final StreamSubscription _loggedOutSubscription;
  late final StreamSubscription _sessionRestoreSubscription;
  late final StreamSubscription _accountSwitchingSubscription;
  late final StreamSubscription _verificationStatusSubscription;
  late final AppSettingsController _settings;
  late final NotificationCoordinator _notificationCoordinator;
  late final ChatSounds _chatSounds;
  late final PushManager _pushManager;
  late final _notificationTaps =
      widget.notificationTaps ??
      NotificationTapRouter(
        runningAccountId: () async {
          await AccountsStore.instance.refresh();
          return AccountsStore.instance.active?.id;
        },
        switchToAccount: _switchToAccount,
      );
  late final SignOutController _signOut;
  late final AppLockController _appLock;
  late final _LockedBackButton _lockedBackButton;
  final _lockNavigatorKey = GlobalKey<NavigatorState>();
  late final OwnPresenceReporter _ownPresenceReporter;
  late ThemeMode _themeMode;
  final _androidNightMode = AndroidNightMode();
  late Color _themeSeedColor;
  late bool _themeUsePureBackground;
  late bool _hideUnknownEvents;
  late bool _sendReadReceipts;
  late AppLanguage _language;
  late AppFonts _fonts;
  final _navigatorKey = GlobalKey<NavigatorState>();

  /// Around the navigator, so that the root page's transition fades out all
  /// that was on screen with it.
  final _screenBoundary = GlobalKey(debugLabel: 'screen');
  final _pageDepthObserver = PageDepthObserver();

  /// A notifier of the session shown, as the room list of the session before
  /// stays in the tree until the next frame and would take a target meant
  /// for the next one.
  var _pendingNotificationTarget = ValueNotifier<NotificationTarget?>(null);
  final _verificationFlowsNotifier = ValueNotifier<List<VerificationFlow>>(
    const [],
  );
  bool _isVerificationDialogOpen = false;
  AppAuthState _authState = AppAuthState.checking;

  /// The calls of the account in front, while one is and calls are on, or
  /// were when it came in front.
  CallCenter? _callCenter;
  bool _callsEnabled = false;

  /// Set up once calls are first turned on, so that with calls off nothing
  /// of them reaches the system.
  CallSystem? _callSystem;
  StreamSubscription<TelecomAction>? _callSystemActions;
  CallAlertOutlets? _callAlertOutlets;
  final _cameraQuestionExit = CameraQuestionExit(
    portal: NativeCameraPortal.native,
  );
  HubException? _startupFailure;

  /// What the user interface holds of the session that runs, from the event
  /// that starts it to the one that ends it.
  AccountScope? _account;

  /// Counts the sessions shown, so that the next account's room list starts
  /// from scratch even when no frame showed the startup page in between.
  int _sessionCount = 0;
  bool _isSwitchingAccount = false;

  /// Whether the account switched away from signed out, so nothing of it
  /// may stay on screen while the next one starts.
  bool _isSwitchingAfterSignOut = false;

  @override
  void initState() {
    super.initState();
    _settings = widget.settings;
    _notificationTaps.onOpen = _handleNotificationOpen;
    if (Platform.isLinux) {
      unawaited(NotificationActivation(_notificationTaps).listen());
    }
    _notificationCoordinator = NotificationCoordinator(
      settings: _settings,
      taps: _notificationTaps,
    );
    _chatSounds = ChatSounds(
      settings: _settings,
      output: ChatSoundOutput.forPlatform(),
      isOccupied: () => _appLock.isLocked || _hasCall,
    );
    _pushManager = PushManager(
      settings: _settings,
      taps: _notificationTaps,
      dataDir: widget.dataDir,
    );
    _signOut = SignOutController(
      removePusher: _pushManager.removePusherBeforeLogout,
      discardPushRegistration: _pushManager.discardRegistrationAfterLogout,
      endSession: _endSession,
      switchedAway: _handleSwitchedAway,
    )..start();
    _appLock =
        widget.appLock ??
        AppLockController(store: AppLockStore(widget.dataDir));
    _appLock.attachSignOut(
      () => signOutEverywhere(
        listAccounts: Hub.listAccounts,
        signOutActive: _signOut.signOut,
        removeAccount: Hub.removeAccount,
      ),
    );
    // Added before the app's navigator adds itself, so that this one is
    // asked first about the back button.
    _lockedBackButton = _LockedBackButton(_appLock, _lockNavigatorKey);
    WidgetsBinding.instance.addObserver(_lockedBackButton);
    _ownPresenceReporter = OwnPresenceReporter(settings: _settings)..start();
    bindVoicePlaybackSettings(_settings);
    AccountsStore.instance.start();
    MediaByteCache.instance.start();
    _themeMode = _settings.themeMode;
    unawaited(_androidNightMode.follow(_themeMode));
    _themeSeedColor = _settings.themeSeedColor;
    _themeUsePureBackground = _settings.usePureBackground;
    _language = _settings.language;
    _fonts = widget.initialFonts;
    _settings.addListener(_handleAppearanceSettingsChanged);
    _hideUnknownEvents = _settings.hideUnknownEvents;
    _settings.addListener(_handleHideUnknownEventsChanged);
    _sendReadReceipts = _settings.sendReadReceipts;
    _settings.addListener(_handleSendReadReceiptsChanged);
    _callsEnabled = _settings.callsEnabled;
    if (_callsEnabled) _setUpCallSystem();
    _settings.addListener(_handleCallsEnabledChanged);
    unawaited(_pushManager.start());
    unawaited(_notificationCoordinator.start());
    _listener = AppLifecycleListener(
      onStateChange: (state) {
        _notificationCoordinator.setLifecycle(state);
        _chatSounds.setLifecycle(state);
        _cameraQuestionExit.lifecycleChanged(state);
        _ownPresenceReporter.setLifecycle(state);
        _appLock.handleLifecycle(state);
        if (state != AppLifecycleState.resumed) {
          unawaited(_account?.drafts.flushAll());
        }
      },
      onResume: () {
        unawaited(_refreshTokensAhead());
        unawaited(_reconnectSyncIfNeeded());
        unawaited(_catchUpOtherAccounts());
        unawaited(_settings.refreshSystemAccentColor());
      },
      onExitRequested: () async {
        await _account?.drafts.flushAll();
        await _leaveCalls();
        if (!await _cameraQuestionExit.mayExit()) return AppExitResponse.cancel;
        await _notificationCoordinator.stop();
        await _landRefreshesBeforeQuitting();
        return AppExitResponse.exit;
      },
    );
    _loginCompletedSubscription = HubEvents.loginCompleted.listen((result) {
      if (result.success) {
        _handleSessionStarted();
        _showRootScreen(AppAuthState.authenticated);
      }
    });
    _loggedOutSubscription = HubEvents.loggedOut.listen((_) {
      AccountsStore.instance.forgetActive();
      _showRootScreen(AppAuthState.unauthenticated);
      unawaited(AccountsStore.instance.refresh());
    });
    _accountSwitchingSubscription = HubEvents.accountSwitching.listen(
      _handleAccountSwitching,
    );
    _sessionRestoreSubscription = HubEvents.sessionRestored.listen(
      _handleSessionRestore,
    );
    _verificationStatusSubscription = HubEvents.verificationStatus.listen(
      _handleVerificationStatus,
    );
    unawaited(_configureStorage());
  }

  void _setUpCallSystem() {
    if (_callSystem != null) return;
    final system = _callSystem = TelecomCallSystem.platform(
      () => appLocalizationsFor(_language),
    );
    _callSystemActions = system.actions.listen(_handleCallSystemAction);
    _callAlertOutlets = CallAlertOutlets.forPlatform();
  }

  /// Takes effect at once. Turned off, the call this device is in goes on,
  /// with only the ways into a call and the ringing gone.
  void _handleCallsEnabledChanged() {
    final enabled = _settings.callsEnabled;
    if (_callsEnabled == enabled || !mounted) return;
    setState(() {
      _callsEnabled = enabled;
      if (enabled) {
        _setUpCallSystem();
        if (_authState == AppAuthState.authenticated) {
          _callCenter ??= _startCallCenter();
        }
      }
      _callCenter?.enabled = enabled;
    });
  }

  CallCenter _startCallCenter() => CallCenter.forAccount(
    Hub.current,
    system: _callSystem!,
    dataDir: widget.dataDir,
  )..start();

  /// An answer from a call's notification for an account not in front
  /// brings that account in front, whose call center then answers it.
  Future<void> _handleCallSystemAction(TelecomAction action) async {
    final accountId = accountToAnswerIn(
      action,
      callsEnabled: _callsEnabled,
      inFront: Hub.accountId,
    );
    if (accountId == null ||
        _authState != AppAuthState.authenticated ||
        _isSwitchingAccount) {
      return;
    }
    try {
      await _switchToAccount(accountId);
    } on HubException {
      // The notification stays, for the user to answer once more.
    }
  }

  /// A failure here is the end of startup: no `session_restored` follows it.
  Future<void> _configureStorage() async {
    try {
      if (Platform.isAndroid) {
        final scheme = await BrowserSignIn.appScheme();
        if (scheme != null) await Hub.setBrowserLoginScheme(scheme);
      }
      await Hub.configureStorage(
        widget.dataDir,
        hideUnknownEvents: _hideUnknownEvents,
        sendReadReceipts: _sendReadReceipts,
      );
    } on HubException catch (error) {
      if (!mounted || _authState != AppAuthState.checking) {
        return;
      }
      _startupFailure = error;
      _showRootScreen(AppAuthState.unavailable);
    }
  }

  @override
  void dispose() {
    _listener.dispose();
    _loginCompletedSubscription.cancel();
    _loggedOutSubscription.cancel();
    _sessionRestoreSubscription.cancel();
    _accountSwitchingSubscription.cancel();
    _verificationStatusSubscription.cancel();
    unawaited(_callSystemActions?.cancel());
    unawaited(_notificationCoordinator.stop());
    _chatSounds.dispose();
    _callCenter?.dispose();
    _signOut.dispose();
    WidgetsBinding.instance.removeObserver(_lockedBackButton);
    _appLock.dispose();
    _pushManager.dispose();
    _ownPresenceReporter.dispose();
    _pendingNotificationTarget.dispose();
    _verificationFlowsNotifier.dispose();
    _pageDepthObserver.depth.dispose();
    _settings.removeListener(_handleAppearanceSettingsChanged);
    _settings.removeListener(_handleHideUnknownEventsChanged);
    _settings.removeListener(_handleSendReadReceiptsChanged);
    _settings.removeListener(_handleCallsEnabledChanged);
    bindVoicePlaybackSettings(null);
    unawaited(AccountsStore.instance.stop());
    MediaByteCache.instance.stop();
    _account?.dispose();
    _settings.dispose();
    super.dispose();
  }

  /// The others in a call see this device go at once rather than when its
  /// delayed leave fires. Quitting goes on whatever happens here.
  Future<void> _leaveCalls() async {
    try {
      await Hub.leaveAllCalls();
    } on HubException catch (error) {
      debugPrint('Leaving calls before quitting failed: ${error.details}');
    }
  }

  /// Returning to the foreground is the likeliest moment the network is back,
  /// so skip any remaining offline polling or restart delay, like Telegram.
  Future<void> _reconnectSyncIfNeeded() async {
    try {
      final status = await Hub.syncState();
      if (status.state != SyncState.idle) {
        await Hub.retrySyncNow();
      }
    } on HubException {
      // Sync reconnects on its own; this is only a shortcut.
    }
  }

  Future<void> _refreshTokensAhead() async {
    try {
      await Hub.refreshTokensAhead();
    } on HubException {
      // A rejected token still brings the refresh on.
    }
  }

  Future<void> _landRefreshesBeforeQuitting() async {
    try {
      await Hub.landRefreshesBeforeQuitting();
    } on HubException catch (error) {
      debugPrint(
        'Waiting for token refreshes before quitting failed: ${error.details}',
      );
    }
  }

  Future<void> _catchUpOtherAccounts() async {
    try {
      await Hub.catchUpOtherAccounts();
    } on HubException {
      // The next return to the app asks again.
    }
  }

  void _setAuthState(AppAuthState state) {
    if (!mounted || _authState == state) {
      return;
    }
    if (state != AppAuthState.checking) {
      // The accounts can only be listed and signed out once storage is up.
      unawaited(_appLock.resumeSignOut());
    }
    setState(() {
      _authState = state;
      if (state != AppAuthState.checking) {
        _isSwitchingAccount = false;
        _isSwitchingAfterSignOut = false;
      }
      if (state == AppAuthState.authenticated) {
        _sessionCount++;
        final previousTarget = _pendingNotificationTarget;
        _pendingNotificationTarget = ValueNotifier(null);
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => previousTarget.dispose(),
        );
      }
    });
  }

  /// The account that ran is gone and the next one is starting, which
  /// `session_restored` or `login_completed` announces like a launch.
  void _handleAccountSwitching(bool signedOut) {
    MatrixLinkRouter.instance.sessionEnded();
    _notificationTaps.accountSwitching();
    if (mounted) {
      setState(() {
        _isSwitchingAccount = true;
        _isSwitchingAfterSignOut = signedOut;
      });
    }
    _showRootScreen(AppAuthState.checking);
  }

  void _handleHideUnknownEventsChanged() {
    final hideUnknownEvents = _settings.hideUnknownEvents;
    if (_hideUnknownEvents == hideUnknownEvents) {
      return;
    }
    _hideUnknownEvents = hideUnknownEvents;
    unawaited(Hub.setHideUnknownEvents(hideUnknownEvents));
  }

  void _handleSendReadReceiptsChanged() {
    final sendReadReceipts = _settings.sendReadReceipts;
    if (_sendReadReceipts == sendReadReceipts) {
      return;
    }
    _sendReadReceipts = sendReadReceipts;
    unawaited(Hub.setSendReadReceipts(sendReadReceipts));
  }

  void _handleAppearanceSettingsChanged() {
    final themeMode = _settings.themeMode;
    final seedColor = _settings.themeSeedColor;
    final usePureBackground = _settings.usePureBackground;
    final language = _settings.language;
    if (_themeMode == themeMode &&
        _themeSeedColor == seedColor &&
        _themeUsePureBackground == usePureBackground &&
        _language == language) {
      return;
    }

    if (!mounted) {
      return;
    }
    if (_language != language) {
      unawaited(_refreshFonts(language));
    }
    unawaited(_androidNightMode.follow(themeMode));
    setState(() {
      _themeMode = themeMode;
      _themeSeedColor = seedColor;
      _themeUsePureBackground = usePureBackground;
      _language = language;
    });
  }

  /// The system's preferred fonts depend on the language, e.g. which regional
  /// variant of Han characters comes first.
  Future<void> _refreshFonts(AppLanguage language) async {
    final fonts = await _resolveFonts(_fontLanguage(language));
    if (!mounted || _language != language || fonts == _fonts) {
      return;
    }
    setState(() {
      _fonts = fonts;
    });
  }

  /// Takes the pages and dialogs over the root page away without the
  /// animation of a pop when the root page changes: after a sign-out
  /// nothing of the account may show for a moment over the next root page,
  /// and otherwise the root page's own transition fades them out with it.
  /// A route in its pop transition shows a frozen picture of the routes
  /// below it, which would hide that transition until it is over.
  void _removePagesOverRoot() {
    final navigator = _navigatorKey.currentState;
    if (navigator == null) {
      return;
    }
    while (true) {
      late Route<Object?> top;
      navigator.popUntil((route) {
        top = route;
        return true;
      });
      if (top.isFirst) {
        return;
      }
      navigator.removeRoute(top);
    }
  }

  void _showRootScreen(AppAuthState state) {
    final hasSignedOut =
        state == AppAuthState.unauthenticated ||
        (state == AppAuthState.checking && _isSwitchingAfterSignOut);
    if (hasSignedOut || state != _authState) {
      _removePagesOverRoot();
    } else {
      _navigatorKey.currentState?.popUntil((route) => route.isFirst);
    }
    _callCenter?.dispose();
    _callCenter = state == AppAuthState.authenticated && _callsEnabled
        ? _startCallCenter()
        : null;
    if (state == AppAuthState.authenticated && !_callsEnabled) {
      unawaited(
        leaveOwnCalls(
          HubCallDirectory(Hub.current),
          HubCallSessionLink(Hub.current),
        ),
      );
    }
    _setAuthState(state);
    final authenticated = state == AppAuthState.authenticated;
    _notificationCoordinator.setAuthenticated(authenticated);
    _pushManager.setAuthenticated(authenticated);
    if (state == AppAuthState.checking || authenticated) {
      _notificationTaps.setAuthenticated(authenticated);
    } else {
      _notificationTaps.sessionEnded();
    }
    if (state == AppAuthState.authenticated) {
      unawaited(_refreshVerificationStatus());
    } else {
      _pendingNotificationTarget.value = null;
      _verificationFlowsNotifier.value = const [];
      _notificationCoordinator.setActiveRoom(null);
    }
  }

  void _handleNotificationOpen(NotificationTarget target) {
    if (_authState != AppAuthState.authenticated) {
      return;
    }
    _pendingNotificationTarget.value = target;
  }

  Future<void> _refreshVerificationStatus() async {
    try {
      _handleVerificationStatus(await Hub.verificationStatus());
    } on HubException {
      // The pushed `verification_status` stream will catch up later.
    }
  }

  void _handleVerificationStatus(VerificationStatus status) {
    if (!mounted || _authState != AppAuthState.authenticated) {
      return;
    }

    final shownFlows = <VerificationFlow>[];
    for (final flow in status.flows) {
      if (flow.cancellation?.isWorthReporting == false) {
        unawaited(_dismissVerificationFlow(flow));
      } else {
        shownFlows.add(flow);
      }
    }
    _verificationFlowsNotifier.value = shownFlows;
    if (shownFlows.isNotEmpty) {
      unawaited(_showVerificationDialog());
    }
  }

  Future<void> _dismissVerificationFlow(VerificationFlow flow) async {
    try {
      await Hub.dismissSasVerification(
        userId: flow.userId,
        flowId: flow.flowId,
      );
    } on HubException {
      // Already gone, e.g. dismissed by an earlier status of the same flow.
    }
  }

  BuildContext? get _rootOverlayContext =>
      _navigatorKey.currentState?.overlay?.context;

  Future<void> _showVerificationDialog() async {
    final dialogContext = _rootOverlayContext;
    if (dialogContext == null || _isVerificationDialogOpen) {
      return;
    }

    _isVerificationDialogOpen = true;
    try {
      await showDialog<void>(
        context: dialogContext,
        barrierDismissible: false,
        useRootNavigator: true,
        builder: (context) =>
            VerificationFlowsDialog(flows: _verificationFlowsNotifier),
      );
    } finally {
      _isVerificationDialogOpen = false;
      // A flow may have arrived while the emptied dialog was closing.
      unawaited(_refreshVerificationStatus());
    }
  }

  void _handleSessionStarted() {
    MatrixLinkRouter.instance.sessionStarted();
    _ownPresenceReporter.sessionStarted();
    unawaited(AccountsStore.instance.refresh());
    _startSession();
  }

  /// Rust says once more that the session runs which already does, as when
  /// it is asked for its state again: the pages on screen keep their scope.
  void _startSession() {
    final running = _account;
    if (running != null &&
        running.accountId == Hub.accountId &&
        _authState == AppAuthState.authenticated) {
      return;
    }
    running?.dispose();
    final account = AccountScope(Hub.accountId)..start();
    setState(() => _account = account);
  }

  /// Everything of the session goes at once, before the next root page is
  /// built: an answer on its way finds only the scope it asked in.
  void _endSession() {
    final ended = _account;
    if (ended != null && mounted) {
      setState(() => _account = null);
    }
    ended?.dispose();
    clearSessionCaches();
  }

  void _handleSwitchedAway() {
    if (_account case final left?) {
      cancelVerificationsUnderWay(left.hub);
    }
  }

  Future<void> _switchToAccount(String accountId) =>
      switchToAccount(accountId, drafts: _account?.drafts);

  void _handleSessionRestore(bool restored) {
    if (restored) {
      _handleSessionStarted();
      _showRootScreen(AppAuthState.authenticated);
      return;
    }
    MatrixLinkRouter.instance.sessionEnded();
    _showRootScreen(AppAuthState.unauthenticated);
    unawaited(AccountsStore.instance.refresh());
  }

  bool get _hasCall => switch (_callCenter) {
    final calls? => calls.active != null || calls.ringing.isNotEmpty,
    null => false,
  };

  @override
  Widget build(BuildContext context) {
    final colorSchemeSeed = _themeSeedColor;

    return AppLockScope(
      controller: _appLock,
      child: SignOutScope(
        controller: _signOut,
        child: AppSettingsScope(
          controller: _settings,
          child: NotificationCoordinatorScope(
            coordinator: _notificationCoordinator,
            child: ChatSoundsScope(
              sounds: _chatSounds,
              child: MaterialApp(
                title: 'Meteor',
                navigatorKey: _navigatorKey,
                navigatorObservers: [_pageDepthObserver],
                builder: (context, child) => LinuxHeaderBarSync(
                  isReady:
                      _settings.hasLoaded &&
                      _authState != AppAuthState.checking,
                  child: AccountScopeProvider(
                    scope: _account,
                    child: AppLockGate(
                      lockNavigatorKey: _lockNavigatorKey,
                      child: AppShortcuts(
                        child: MenuRowButtonTheme(
                          child: CallLayer(
                            center: _callCenter,
                            navigatorKey: _navigatorKey,
                            pageDepth: _pageDepthObserver.depth,
                            alertOutlets: _callsEnabled
                                ? _callAlertOutlets
                                : null,
                            openInAccount: _notificationTaps.open,
                            switchToAccount: _switchToAccount,
                            child: SnapshotBoundary(
                              key: _screenBoundary,
                              child: child!,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                home: _AppRoot(
                  authState: _authState,
                  account: _account,
                  sessionCount: _sessionCount,
                  isSwitchingAccount: _isSwitchingAccount,
                  isSwitchingAfterSignOut: _isSwitchingAfterSignOut,
                  pendingNotificationTarget: _pendingNotificationTarget,
                  startupFailure: _startupFailure,
                  screenBoundary: _screenBoundary,
                ),
                theme: _buildAppTheme(
                  colorSchemeSeed: colorSchemeSeed,
                  brightness: Brightness.light,
                  usePureBackground: _themeUsePureBackground,
                  fonts: _fonts,
                ),
                darkTheme: _buildAppTheme(
                  colorSchemeSeed: colorSchemeSeed,
                  brightness: Brightness.dark,
                  usePureBackground: _themeUsePureBackground,
                  fonts: _fonts,
                ),
                themeMode: _themeMode,
                locale: _language.locale,
                localizationsDelegates: appLocalizationsDelegates,
                supportedLocales: appSupportedLocales,
                debugShowCheckedModeBanner: false,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

ThemeData _buildAppTheme({
  required Color colorSchemeSeed,
  required Brightness brightness,
  required bool usePureBackground,
  required AppFonts fonts,
}) {
  return buildAppTheme(
    colorScheme: buildAppColorScheme(
      seedColor: colorSchemeSeed,
      brightness: brightness,
      usePureBackground: usePureBackground,
    ),
    fonts: fonts,
  );
}

class _AppRoot extends StatelessWidget {
  const _AppRoot({
    required this.authState,
    required this.account,
    required this.sessionCount,
    required this.isSwitchingAccount,
    required this.isSwitchingAfterSignOut,
    required this.pendingNotificationTarget,
    required this.startupFailure,
    required this.screenBoundary,
  });

  final AppAuthState authState;
  final AccountScope? account;
  final int sessionCount;
  final bool isSwitchingAccount;
  final bool isSwitchingAfterSignOut;
  final HubException? startupFailure;
  final ValueNotifier<NotificationTarget?> pendingNotificationTarget;
  final GlobalKey screenBoundary;

  @override
  Widget build(BuildContext context) {
    return RootPageSwitcher(
      // A launch shows the startup page only until the store is open, and a
      // cold start is not to be held up by a transition.
      leavesAtOnce: authState == AppAuthState.checking && !isSwitchingAccount,
      // An account that signed out leaves nothing of itself on screen, not
      // even fading.
      entersAtOnce:
          authState == AppAuthState.unauthenticated ||
          (authState == AppAuthState.checking && isSwitchingAfterSignOut),
      isLocked: AppLockScope.of(context).isLocked,
      screen: screenBoundary,
      child: switch (authState) {
        AppAuthState.checking => _StartupPage(
          isSwitchingAccount: isSwitchingAccount,
        ),
        // The room list of a session keeps that session's account, whatever
        // the app's navigator is given by the time it is built again.
        AppAuthState.authenticated => AccountScopeProvider(
          key: ValueKey(sessionCount),
          scope: account,
          child: RoomListPage(
            pendingNotificationTarget: pendingNotificationTarget,
          ),
        ),
        AppAuthState.unauthenticated => const LoginPage(),
        AppAuthState.unavailable => _StartupFailedPage(error: startupFailure!),
      },
    );
  }
}

/// What is left to show when the app could not open its storage.
class _StartupFailedPage extends StatelessWidget {
  const _StartupFailedPage({required this.error});

  final HubException error;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            hubErrorMessage(l10n, l10n.startupFailed, error),
            textAlign: TextAlign.center,
          ),
        ),
      ),
    );
  }
}

class _StartupPage extends StatelessWidget {
  const _StartupPage({required this.isSwitchingAccount});

  final bool isSwitchingAccount;

  // A launch only shows this while the local store is opened (tens of
  // milliseconds), so a blank surface avoids a spinner flashing before the
  // room list appears. A switch first waits for the running account to stop,
  // which can take long enough to look stuck without one.
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: isSwitchingAccount
          ? DelayedProgressIndicator(
              semanticsLabel: context.l10n.accountsSwitching,
            )
          : null,
    );
  }
}

/// Answers the system's back button while the app is locked: it closes what
/// the lock screen has open and otherwise leaves the app, instead of popping
/// the pages behind the lock.
class _LockedBackButton with WidgetsBindingObserver {
  _LockedBackButton(this._appLock, this._lockNavigatorKey);

  final AppLockController _appLock;
  final GlobalKey<NavigatorState> _lockNavigatorKey;

  @override
  Future<bool> didPopRoute() async {
    if (!_appLock.isLocked) {
      return false;
    }
    final navigator = _lockNavigatorKey.currentState;
    if (navigator == null || !await navigator.maybePop()) {
      await SystemNavigator.pop();
    }
    return true;
  }
}
