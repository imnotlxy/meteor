import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:material_ui/material_ui.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/notification_coordinator.dart'
    show NotificationCoordinator, NotificationCoordinatorScope;
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/services/app_data_directory.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/linux_window_frame.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/services/own_presence_reporter.dart';
import 'package:meteor/services/presence_store.dart';
import 'package:meteor/services/transfers.dart';
import 'package:meteor/services/push/fcm_push_provider.dart';
import 'package:meteor/services/push/push_manager.dart' show PushManager;
import 'package:meteor/services/sign_out.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/widgets/linux_header_bar_sync.dart';
import 'package:meteor/widgets/pending_verification_requests_dialog.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/widgets/sas_verification_dialog_content.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Started first so the fc-match processes overlap the rest of startup; the
  // saved language usually follows the system.
  final systemFontLanguage = _fontLanguage(AppLanguage.system);
  final systemFonts = _resolveFonts(systemFontLanguage);
  JustAudioMediaKit.ensureInitialized();
  await LinuxWindowFrame.initialize();
  final dataDir = await AppDataDirectory.resolve();
  MeteorNative.initialize();
  await NotificationService.instance.init();
  await FcmPushProvider.registerBackgroundHandler();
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
  runApp(MainApp(dataDir: dataDir, settings: settings, initialFonts: fonts));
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

enum AppAuthState { checking, authenticated, unauthenticated }

class MainApp extends StatefulWidget {
  const MainApp({
    required this.dataDir,
    required this.settings,
    required this.initialFonts,
    super.key,
  });

  final String dataDir;
  final AppSettingsController settings;
  final AppFonts initialFonts;

  @override
  State<MainApp> createState() => _MainAppState();
}

class _MainAppState extends State<MainApp> {
  late final AppLifecycleListener _listener;
  late final StreamSubscription _loginCompletedSubscription;
  late final StreamSubscription _loggedOutSubscription;
  late final StreamSubscription _sessionRestoreSubscription;
  late final StreamSubscription _verificationStatusSubscription;
  late final StreamSubscription _verificationCancelledSubscription;
  late final AppSettingsController _settings;
  late final NotificationCoordinator _notificationCoordinator;
  late final PushManager _pushManager;
  late final SignOutController _signOut;
  late final OwnPresenceReporter _ownPresenceReporter;
  late ThemeMode _themeMode;
  late Color _themeSeedColor;
  late bool _themeUsePureBackground;
  late AppLanguage _language;
  late AppFonts _fonts;
  final _navigatorKey = GlobalKey<NavigatorState>();
  final _pageDepthObserver = PageDepthObserver();
  final _pendingOpenRoomIdNotifier = ValueNotifier<String?>(null);
  final _pendingSasRequestsNotifier =
      ValueNotifier<List<PendingSasVerificationRequest>>(const []);
  final _incomingSasNotifier = ValueNotifier<SasVerification?>(null);
  bool _isIncomingSasRequestDialogOpen = false;
  bool _isIncomingSasDialogOpen = false;
  int _openCancellationDialogCount = 0;
  AppAuthState _authState = AppAuthState.checking;

  @override
  void initState() {
    super.initState();
    _settings = widget.settings;
    _notificationCoordinator = NotificationCoordinator(settings: _settings);
    _notificationCoordinator.onOpenRoom = _handleNotificationOpenRoom;
    _pushManager = PushManager(settings: _settings, dataDir: widget.dataDir);
    _pushManager.onOpenRoom = _handleNotificationOpenRoom;
    _signOut = SignOutController(
      removePusher: _pushManager.removePusherBeforeLogout,
      discardPushRegistration: _pushManager.discardRegistrationAfterLogout,
    )..start();
    _ownPresenceReporter = OwnPresenceReporter(settings: _settings)..start();
    PresenceStore.instance.start();
    TransferStore.instance.start();
    _themeMode = _settings.themeMode;
    _themeSeedColor = _settings.themeSeedColor;
    _themeUsePureBackground = _settings.usePureBackground;
    _language = _settings.language;
    _fonts = widget.initialFonts;
    _settings.addListener(_handleAppearanceSettingsChanged);
    unawaited(_pushManager.start());
    unawaited(_notificationCoordinator.start());
    _listener = AppLifecycleListener(
      onStateChange: (state) {
        _notificationCoordinator.setLifecycle(state);
        _ownPresenceReporter.setLifecycle(state);
        if (state != AppLifecycleState.resumed) {
          unawaited(ComposerDraftRegistry.instance.flushAll());
        }
      },
      onResume: () {
        unawaited(_reconnectSyncIfNeeded());
        unawaited(_settings.refreshSystemAccentColor());
      },
      onExitRequested: () async {
        await ComposerDraftRegistry.instance.flushAll();
        await _notificationCoordinator.stop();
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
      _showRootScreen(AppAuthState.unauthenticated);
    });
    _sessionRestoreSubscription = HubEvents.sessionRestored.listen(
      _handleSessionRestore,
    );
    _verificationStatusSubscription = HubEvents.verificationStatus.listen(
      _handleVerificationStatus,
    );
    _verificationCancelledSubscription = HubEvents.verificationCancelled.listen(
      _handleVerificationCancelled,
    );
    unawaited(Hub.configureStorage(widget.dataDir));
  }

  @override
  void dispose() {
    _listener.dispose();
    _loginCompletedSubscription.cancel();
    _loggedOutSubscription.cancel();
    _sessionRestoreSubscription.cancel();
    _verificationStatusSubscription.cancel();
    _verificationCancelledSubscription.cancel();
    unawaited(_notificationCoordinator.stop());
    _signOut.dispose();
    _pushManager.dispose();
    _ownPresenceReporter.dispose();
    _pendingOpenRoomIdNotifier.dispose();
    _pendingSasRequestsNotifier.dispose();
    _incomingSasNotifier.dispose();
    _pageDepthObserver.depth.dispose();
    _settings.removeListener(_handleAppearanceSettingsChanged);
    _settings.dispose();
    super.dispose();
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

  void _setAuthState(AppAuthState state) {
    if (!mounted || _authState == state) {
      return;
    }
    setState(() {
      _authState = state;
    });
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

  void _showRootScreen(AppAuthState state) {
    _navigatorKey.currentState?.popUntil((route) => route.isFirst);
    _setAuthState(state);
    _notificationCoordinator.setAuthenticated(
      state == AppAuthState.authenticated,
    );
    _pushManager.setAuthenticated(state == AppAuthState.authenticated);
    if (state == AppAuthState.authenticated) {
      unawaited(_refreshVerificationStatus());
    } else {
      _pendingOpenRoomIdNotifier.value = null;
      _pendingSasRequestsNotifier.value = const [];
      _incomingSasNotifier.value = null;
      _notificationCoordinator.setActiveRoom(null);
    }
  }

  void _handleNotificationOpenRoom(String roomId) {
    if (_authState != AppAuthState.authenticated) {
      return;
    }
    _pendingOpenRoomIdNotifier.value = roomId;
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

    _pendingSasRequestsNotifier.value = status.pendingSasRequests;
    final activeSas = status.activeSas;
    final visibleSas =
        activeSas != null &&
            (!activeSas.isSelfVerification || !activeSas.weStarted)
        ? activeSas
        : null;
    _incomingSasNotifier.value = visibleSas;

    // The emoji comparison takes over; the requests dialog closes itself and
    // comes back for the remaining requests once the comparison is over.
    if (visibleSas != null) {
      if (!_isIncomingSasDialogOpen) {
        unawaited(_showIncomingSasVerificationDialog());
      }
      return;
    }

    // Requests wait until the reason of a just-ended flow has been read.
    if (status.pendingSasRequests.isNotEmpty &&
        !_isIncomingSasRequestDialogOpen &&
        !_isIncomingSasDialogOpen &&
        _openCancellationDialogCount == 0) {
      unawaited(_showIncomingSasRequestDialog());
    }
  }

  Future<void> _handleVerificationCancelled(
    VerificationCancellation cancellation,
  ) async {
    final dialogContext = _rootOverlayContext;
    if (!mounted ||
        _authState != AppAuthState.authenticated ||
        dialogContext == null ||
        !cancellation.isWorthReporting) {
      return;
    }

    _openCancellationDialogCount++;
    try {
      await showDialog<void>(
        context: dialogContext,
        useRootNavigator: true,
        builder: (context) => AlertDialog(
          title: Text(cancellation.title(context.l10n)),
          content: Text(cancellation.description(context.l10n)),
          actions: [
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(context.l10n.ok),
            ),
          ],
        ),
      );
    } finally {
      _openCancellationDialogCount--;
      unawaited(_refreshVerificationStatus());
    }
  }

  BuildContext? get _rootOverlayContext =>
      _navigatorKey.currentState?.overlay?.context;

  Future<void> _showIncomingSasRequestDialog() async {
    final dialogContext = _rootOverlayContext;
    if (dialogContext == null || _isIncomingSasRequestDialogOpen) {
      return;
    }

    _isIncomingSasRequestDialogOpen = true;

    try {
      await showDialog<void>(
        context: dialogContext,
        barrierDismissible: false,
        useRootNavigator: true,
        builder: (context) => PendingVerificationRequestsDialog(
          requests: _pendingSasRequestsNotifier,
          activeSas: _incomingSasNotifier,
        ),
      );
    } finally {
      _isIncomingSasRequestDialogOpen = false;
      unawaited(_refreshVerificationStatus());
    }
  }

  Future<void> _showIncomingSasVerificationDialog() async {
    final dialogContext = _rootOverlayContext;
    if (dialogContext == null || _isIncomingSasDialogOpen) {
      return;
    }

    _isIncomingSasDialogOpen = true;
    unawaited(Hub.pollSasVerification());
    final pollTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      unawaited(Hub.pollSasVerification());
    });

    try {
      await showDialog<void>(
        context: dialogContext,
        barrierDismissible: false,
        useRootNavigator: true,
        builder: (context) {
          var isConfirming = false;
          var isWaitingForOtherDevice = false;
          var didFinishVerification = false;
          var didSeeActiveSas = false;
          String? error;

          return StatefulBuilder(
            builder: (context, setDialogState) => ValueListenableBuilder(
              valueListenable: _incomingSasNotifier,
              builder: (context, sas, child) {
                if (sas != null) {
                  didSeeActiveSas = true;
                }
                // The reason of a cancellation is shown by
                // `_handleVerificationCancelled`.
                if ((sas == null && didSeeActiveSas ||
                        sas?.state == SasVerificationState.cancelled) &&
                    !didFinishVerification) {
                  didFinishVerification = true;
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (!context.mounted) return;
                    closeDialogRoute(context);
                  });
                }
                if (sas?.state == SasVerificationState.done &&
                    !didFinishVerification) {
                  didFinishVerification = true;
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (!context.mounted) return;
                    final message = context.l10n.sasVerificationConfirmed;
                    closeDialogRoute(context);
                    _showRootSnackBar(message);
                  });
                }

                final canCompare =
                    sas?.state == SasVerificationState.readyToCompare &&
                    sas?.emojis.isNotEmpty == true &&
                    !isWaitingForOtherDevice &&
                    !isConfirming;

                return AlertDialog(
                  title: Text(context.l10n.sasCompareEmojis),
                  content: SasVerificationDialogContent(
                    sas: sas,
                    error: error,
                    isStarting: false,
                    isWaitingForOtherDevice: isWaitingForOtherDevice,
                  ),
                  actions: [
                    TextButton(
                      onPressed: () {
                        unawaited(Hub.cancelSasVerification());
                        closeDialogRoute(context);
                      },
                      child: Text(context.l10n.cancel),
                    ),
                    TextButton(
                      onPressed: canCompare
                          ? () async {
                              final mismatchError = await _reportSasMismatch();
                              if (!context.mounted || mismatchError == null) {
                                return;
                              }
                              setDialogState(
                                () => error = describeHubError(
                                  context.l10n,
                                  mismatchError,
                                ),
                              );
                            }
                          : null,
                      child: Text(context.l10n.sasTheyDontMatch),
                    ),
                    FilledButton(
                      onPressed: canCompare
                          ? () async {
                              setDialogState(() {
                                isConfirming = true;
                                error = null;
                              });

                              final confirmError = await _confirmIncomingSas();

                              if (!context.mounted) return;
                              if (confirmError == null) {
                                unawaited(Hub.pollSasVerification());
                                setDialogState(() {
                                  isConfirming = false;
                                  isWaitingForOtherDevice = true;
                                });
                                return;
                              }
                              setDialogState(() {
                                isConfirming = false;
                                error = describeHubError(
                                  context.l10n,
                                  confirmError,
                                );
                              });
                            }
                          : null,
                      child: isConfirming
                          ? const SizedBox(
                              height: 18,
                              width: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Text(
                              isWaitingForOtherDevice
                                  ? context.l10n.sasWaiting
                                  : context.l10n.sasTheyMatch,
                            ),
                    ),
                  ],
                );
              },
            ),
          );
        },
      );
    } finally {
      pollTimer.cancel();
      _isIncomingSasDialogOpen = false;
      unawaited(_refreshVerificationStatus());
    }
  }

  /// Returns the failure, or `null` on success.
  Future<HubException?> _reportSasMismatch() async {
    try {
      await Hub.mismatchSasVerification();
      return null;
    } on HubException catch (error) {
      return error;
    }
  }

  /// Returns the failure, or `null` on success.
  Future<HubException?> _confirmIncomingSas() async {
    try {
      await Hub.confirmSasVerification();
      return null;
    } on HubException catch (error) {
      return error;
    }
  }

  void _showRootSnackBar(String message) {
    final context = _navigatorKey.currentContext;
    if (context == null) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  void _handleSessionStarted() {
    _ownPresenceReporter.sessionStarted();
    PresenceStore.instance.reload();
  }

  void _handleSessionRestore(bool restored) {
    if (restored) {
      _handleSessionStarted();
      _showRootScreen(AppAuthState.authenticated);
      return;
    }
    _showRootScreen(AppAuthState.unauthenticated);
  }

  @override
  Widget build(BuildContext context) {
    final colorSchemeSeed = _themeSeedColor;

    return SignOutScope(
      controller: _signOut,
      child: AppSettingsScope(
        controller: _settings,
        child: NotificationCoordinatorScope(
          coordinator: _notificationCoordinator,
          child: MaterialApp(
            navigatorKey: _navigatorKey,
            navigatorObservers: [_pageDepthObserver],
            builder: (context, child) => LinuxHeaderBarSync(
              isReady:
                  _settings.hasLoaded && _authState != AppAuthState.checking,
              isRoomListRoot: _authState == AppAuthState.authenticated,
              pageDepth: _pageDepthObserver.depth,
              child: AppShortcuts(child: child!),
            ),
            home: _AppRoot(
              authState: _authState,
              pendingOpenRoomIdListenable: _pendingOpenRoomIdNotifier,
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
    required this.pendingOpenRoomIdListenable,
  });

  final AppAuthState authState;
  final ValueNotifier<String?> pendingOpenRoomIdListenable;

  @override
  Widget build(BuildContext context) {
    return switch (authState) {
      AppAuthState.checking => const _StartupPage(),
      AppAuthState.authenticated => RoomListPage(
        pendingOpenRoomIdListenable: pendingOpenRoomIdListenable,
      ),
      AppAuthState.unauthenticated => const LoginPage(),
    };
  }
}

class _StartupPage extends StatelessWidget {
  const _StartupPage();

  // Only visible while the local store is opened (tens of milliseconds), so a
  // blank surface avoids a spinner flashing before the room list appears.
  @override
  Widget build(BuildContext context) => const Scaffold();
}
