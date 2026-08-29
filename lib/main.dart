import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/notification_coordinator.dart'
    show NotificationCoordinator, NotificationCoordinatorScope;
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/widgets/sas_verification_dialog_content.dart';
import 'package:path_provider/path_provider.dart';
import 'package:rinf/rinf.dart';

import 'src/bindings/bindings.dart';

const _notoColorEmojiFamily = 'Noto Color Emoji';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  JustAudioMediaKit.ensureInitialized();
  await _loadLinuxEmojiFont();
  final appSupportDirectory = await getApplicationSupportDirectory();
  final dataDir = '${appSupportDirectory.path}${Platform.pathSeparator}meteor';
  await initializeRust(assignRustSignal);
  await NotificationService.instance.init();
  runApp(MainApp(dataDir: dataDir));
}

Future<void> _loadLinuxEmojiFont() async {
  if (!Platform.isLinux) {
    return;
  }

  // `fonts:` in pubspec cannot be platform-filtered; the TTF is a Linux-only asset.
  final loader = FontLoader(_notoColorEmojiFamily);
  loader.addFont(rootBundle.load('assets/fonts/NotoColorEmoji.ttf'));
  await loader.load();
}

enum AppAuthState { checking, authenticated, unauthenticated }

class MainApp extends StatefulWidget {
  const MainApp({required this.dataDir, super.key});

  final String dataDir;

  @override
  State<MainApp> createState() => _MainAppState();
}

class _MainAppState extends State<MainApp> {
  late final AppLifecycleListener _listener;
  late final StreamSubscription _loginSubscription;
  late final StreamSubscription _logoutSubscription;
  late final StreamSubscription _sessionRestoreSubscription;
  late final StreamSubscription _verificationStatusSubscription;
  late final StreamSubscription _acceptSasSubscription;
  late final StreamSubscription _confirmSasSubscription;
  late final AppSettingsController _settings;
  late final NotificationCoordinator _notificationCoordinator;
  late AppAccentColor _themeAccentColor;
  late bool _themeUsePureBackground;
  final _navigatorKey = GlobalKey<NavigatorState>();
  final _pendingOpenRoomIdNotifier = ValueNotifier<String?>(null);
  final _pendingSasRequestNotifier =
      ValueNotifier<PendingSasVerificationRequestData?>(null);
  final _incomingSasNotifier = ValueNotifier<SasVerificationData?>(null);
  Completer<AcceptSasVerificationResponse>? _incomingSasAcceptCompleter;
  Completer<ConfirmSasVerificationResponse>? _incomingSasConfirmCompleter;
  bool _isIncomingSasRequestDialogOpen = false;
  bool _isIncomingSasDialogOpen = false;
  AppAuthState _authState = AppAuthState.checking;

  @override
  void initState() {
    super.initState();
    _settings = AppSettingsController(dataDir: widget.dataDir);
    _notificationCoordinator = NotificationCoordinator(settings: _settings);
    _notificationCoordinator.onOpenRoom = _handleNotificationOpenRoom;
    _themeAccentColor = _settings.accentColor;
    _themeUsePureBackground = _settings.usePureBackground;
    _settings.addListener(_handleThemeSettingsChanged);
    unawaited(_settings.load());
    unawaited(_notificationCoordinator.start());
    _listener = AppLifecycleListener(
      onStateChange: _notificationCoordinator.setLifecycle,
      onExitRequested: () async {
        await _notificationCoordinator.stop();
        finalizeRust();
        return AppExitResponse.exit;
      },
    );
    _loginSubscription = LoginResponse.rustSignalStream.listen((signalPack) {
      if (signalPack.message.success) {
        _showRootScreen(AppAuthState.authenticated);
      }
    });
    _logoutSubscription = LogoutResponse.rustSignalStream.listen((signalPack) {
      if (signalPack.message.success) {
        _showRootScreen(AppAuthState.unauthenticated);
      }
    });
    _sessionRestoreSubscription = SessionRestoreResponse.rustSignalStream
        .listen((signalPack) {
          _handleSessionRestore(signalPack.message.restored);
        });
    _verificationStatusSubscription = VerificationStatusResponse
        .rustSignalStream
        .listen((signalPack) {
          _handleVerificationStatus(signalPack.message);
        });
    _acceptSasSubscription = AcceptSasVerificationResponse.rustSignalStream
        .listen((signalPack) {
          final completer = _incomingSasAcceptCompleter;
          if (completer != null && !completer.isCompleted) {
            completer.complete(signalPack.message);
          }
        });
    _confirmSasSubscription = ConfirmSasVerificationResponse.rustSignalStream
        .listen((signalPack) {
          final completer = _incomingSasConfirmCompleter;
          if (completer != null && !completer.isCompleted) {
            completer.complete(signalPack.message);
          }
        });

    final latestRestoreSignal = SessionRestoreResponse.latestRustSignal;
    if (latestRestoreSignal != null) {
      _handleSessionRestore(latestRestoreSignal.message.restored);
    }
    StorageConfigRequest(dataDir: widget.dataDir).sendSignalToRust();
  }

  @override
  void dispose() {
    _listener.dispose();
    _loginSubscription.cancel();
    _logoutSubscription.cancel();
    _sessionRestoreSubscription.cancel();
    _verificationStatusSubscription.cancel();
    _acceptSasSubscription.cancel();
    _confirmSasSubscription.cancel();
    unawaited(_notificationCoordinator.stop());
    _pendingOpenRoomIdNotifier.dispose();
    _pendingSasRequestNotifier.dispose();
    _incomingSasNotifier.dispose();
    _settings.removeListener(_handleThemeSettingsChanged);
    _settings.dispose();
    super.dispose();
  }

  void _setAuthState(AppAuthState state) {
    if (!mounted || _authState == state) {
      return;
    }
    setState(() {
      _authState = state;
    });
  }

  void _handleThemeSettingsChanged() {
    final accentColor = _settings.accentColor;
    final usePureBackground = _settings.usePureBackground;
    if (_themeAccentColor == accentColor &&
        _themeUsePureBackground == usePureBackground) {
      return;
    }

    if (!mounted) {
      return;
    }
    setState(() {
      _themeAccentColor = accentColor;
      _themeUsePureBackground = usePureBackground;
    });
  }

  void _showRootScreen(AppAuthState state) {
    _navigatorKey.currentState?.popUntil((route) => route.isFirst);
    _setAuthState(state);
    _notificationCoordinator.setAuthenticated(
      state == AppAuthState.authenticated,
    );
    if (state == AppAuthState.authenticated) {
      RequestVerificationStatus().sendSignalToRust();
    } else {
      _pendingOpenRoomIdNotifier.value = null;
      _pendingSasRequestNotifier.value = null;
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

  void _handleVerificationStatus(VerificationStatusResponse status) {
    if (!mounted || _authState != AppAuthState.authenticated) {
      return;
    }

    _pendingSasRequestNotifier.value = status.pendingSasRequest;
    final activeSas = status.activeSas;
    final visibleSas =
        activeSas != null &&
            (!activeSas.isSelfVerification || !activeSas.weStarted)
        ? activeSas
        : null;
    _incomingSasNotifier.value = visibleSas;

    if (status.pendingSasRequest != null && !_isIncomingSasRequestDialogOpen) {
      unawaited(_showIncomingSasRequestDialog());
      return;
    }

    if (visibleSas != null &&
        !_isIncomingSasDialogOpen &&
        !_isIncomingSasRequestDialogOpen) {
      unawaited(_showIncomingSasVerificationDialog());
    }
  }

  BuildContext? get _rootOverlayContext =>
      _navigatorKey.currentState?.overlay?.context;

  void _closeRootDialog(BuildContext context) {
    final navigator = Navigator.of(context, rootNavigator: true);
    if (navigator.canPop()) {
      navigator.pop();
    }
  }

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
        builder: (context) {
          var isAccepting = false;
          String? error;

          return StatefulBuilder(
            builder: (context, setDialogState) => ValueListenableBuilder(
              valueListenable: _pendingSasRequestNotifier,
              builder: (context, pendingRequest, child) {
                if (pendingRequest == null) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (context.mounted) {
                      _closeRootDialog(context);
                    }
                  });
                }

                final isOutgoing = pendingRequest?.weStarted == true;

                return AlertDialog(
                  title: Text(
                    isOutgoing
                        ? 'Waiting for verification'
                        : 'Verify this device?',
                  ),
                  content: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        pendingRequest == null
                            ? 'The verification request is no longer active.'
                            : isOutgoing
                            ? 'Waiting for ${pendingRequest.userId} to accept the emoji verification request.'
                            : pendingRequest.userId == pendingRequest.deviceId
                            ? 'Device ${pendingRequest.deviceId} wants to verify with emojis.'
                            : '${pendingRequest.userId} wants to verify with emojis from device ${pendingRequest.deviceId}.',
                      ),
                      if (error != null) ...[
                        const SizedBox(height: 12),
                        Text(
                          error!,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      ],
                    ],
                  ),
                  actions: [
                    TextButton(
                      onPressed: isAccepting
                          ? null
                          : () {
                              CancelSasVerificationRequest().sendSignalToRust();
                              _closeRootDialog(context);
                            },
                      child: Text(isOutgoing ? 'Cancel' : 'Decline'),
                    ),
                    if (!isOutgoing)
                      FilledButton(
                        onPressed: pendingRequest != null && !isAccepting
                            ? () async {
                                setDialogState(() {
                                  isAccepting = true;
                                  error = null;
                                });
                                final result = await _acceptIncomingSas();
                                if (!context.mounted) return;
                                if (result.success) {
                                  _closeRootDialog(context);
                                  return;
                                }
                                setDialogState(() {
                                  isAccepting = false;
                                  error =
                                      result.error ??
                                      'Failed to accept verification request';
                                });
                              }
                            : null,
                        child: isAccepting
                            ? const SizedBox(
                                height: 18,
                                width: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Text('Accept'),
                      ),
                  ],
                );
              },
            ),
          );
        },
      );
    } finally {
      _isIncomingSasRequestDialogOpen = false;
      RequestVerificationStatus().sendSignalToRust();
    }
  }

  Future<void> _showIncomingSasVerificationDialog() async {
    final dialogContext = _rootOverlayContext;
    if (dialogContext == null || _isIncomingSasDialogOpen) {
      return;
    }

    _isIncomingSasDialogOpen = true;
    PollSasVerificationRequest().sendSignalToRust();
    final pollTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      PollSasVerificationRequest().sendSignalToRust();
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
                if (sas == null && didSeeActiveSas && !didFinishVerification) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (!context.mounted) return;
                    _closeRootDialog(context);
                  });
                }
                if (sas?.state == SasVerificationStateData.done &&
                    !didFinishVerification) {
                  didFinishVerification = true;
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (!context.mounted) return;
                    _closeRootDialog(context);
                    _showRootSnackBar('Emoji verification confirmed');
                  });
                }
                if (sas?.state == SasVerificationStateData.cancelled &&
                    !didFinishVerification) {
                  didFinishVerification = true;
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (!context.mounted) return;
                    _closeRootDialog(context);
                    _showRootSnackBar('Emoji verification cancelled');
                  });
                }

                final canConfirm =
                    sas?.state == SasVerificationStateData.readyToCompare &&
                    sas?.emojis.isNotEmpty == true &&
                    !isWaitingForOtherDevice;

                return AlertDialog(
                  title: const Text('Compare emojis'),
                  content: SasVerificationDialogContent(
                    sas: sas,
                    error: error,
                    isStarting: false,
                    isWaitingForOtherDevice: isWaitingForOtherDevice,
                  ),
                  actions: [
                    TextButton(
                      onPressed: () {
                        CancelSasVerificationRequest().sendSignalToRust();
                        _closeRootDialog(context);
                      },
                      child: const Text('Cancel'),
                    ),
                    FilledButton(
                      onPressed: canConfirm && !isConfirming
                          ? () async {
                              setDialogState(() {
                                isConfirming = true;
                                error = null;
                              });

                              final result = await _confirmIncomingSas();

                              if (!context.mounted) return;
                              if (result.success) {
                                PollSasVerificationRequest().sendSignalToRust();
                                setDialogState(() {
                                  isConfirming = false;
                                  isWaitingForOtherDevice = true;
                                });
                                return;
                              }
                              setDialogState(() {
                                isConfirming = false;
                                error =
                                    result.error ??
                                    'Failed to confirm verification';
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
                                  ? 'Waiting'
                                  : 'They Match',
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
      RequestVerificationStatus().sendSignalToRust();
    }
  }

  Future<AcceptSasVerificationResponse> _acceptIncomingSas() {
    final completer = Completer<AcceptSasVerificationResponse>();
    _incomingSasAcceptCompleter = completer;
    AcceptSasVerificationRequest().sendSignalToRust();
    return completer.future.whenComplete(() {
      if (_incomingSasAcceptCompleter == completer) {
        _incomingSasAcceptCompleter = null;
      }
    });
  }

  Future<ConfirmSasVerificationResponse> _confirmIncomingSas() {
    final completer = Completer<ConfirmSasVerificationResponse>();
    _incomingSasConfirmCompleter = completer;
    ConfirmSasVerificationRequest().sendSignalToRust();
    return completer.future.whenComplete(() {
      if (_incomingSasConfirmCompleter == completer) {
        _incomingSasConfirmCompleter = null;
      }
    });
  }

  void _showRootSnackBar(String message) {
    final context = _navigatorKey.currentContext;
    if (context == null) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  void _handleSessionRestore(bool restored) {
    if (restored) {
      _showRootScreen(AppAuthState.authenticated);
      return;
    }
    _showRootScreen(AppAuthState.unauthenticated);
  }

  @override
  Widget build(BuildContext context) {
    final colorSchemeSeed = _themeAccentColor.seedColor;

    return AppSettingsScope(
      controller: _settings,
      child: NotificationCoordinatorScope(
        coordinator: _notificationCoordinator,
        child: MaterialApp(
          navigatorKey: _navigatorKey,
          home: _AppRoot(
            authState: _authState,
            pendingOpenRoomIdListenable: _pendingOpenRoomIdNotifier,
          ),
          theme: _buildAppTheme(
            colorSchemeSeed: colorSchemeSeed,
            brightness: Brightness.light,
            usePureBackground: _themeUsePureBackground,
          ),
          darkTheme: _buildAppTheme(
            colorSchemeSeed: colorSchemeSeed,
            brightness: Brightness.dark,
            usePureBackground: _themeUsePureBackground,
          ),
          debugShowCheckedModeBanner: false,
        ),
      ),
    );
  }
}

ThemeData _buildAppTheme({
  required Color colorSchemeSeed,
  required Brightness brightness,
  required bool usePureBackground,
}) {
  final colorScheme = usePureBackground
      ? _neutralSurfaceColorScheme(
          colorSchemeSeed: colorSchemeSeed,
          brightness: brightness,
        )
      : ColorScheme.fromSeed(
          seedColor: colorSchemeSeed,
          brightness: brightness,
        );

  return ThemeData(
    colorScheme: colorScheme,
    fontFamilyFallback: Platform.isLinux ? const [_notoColorEmojiFamily] : null,
    scaffoldBackgroundColor: colorScheme.surface,
    canvasColor: colorScheme.surface,
    snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
    searchBarTheme: const SearchBarThemeData(
      elevation: WidgetStatePropertyAll(0),
    ),
    inputDecorationTheme: const InputDecorationTheme(
      border: OutlineInputBorder(),
    ),
  );
}

ColorScheme _neutralSurfaceColorScheme({
  required Color colorSchemeSeed,
  required Brightness brightness,
}) {
  final colorScheme = ColorScheme.fromSeed(
    seedColor: colorSchemeSeed,
    brightness: brightness,
  );

  return switch (brightness) {
    Brightness.light => colorScheme.copyWith(
      surface: Colors.white,
      onSurface: const Color(0xFF1A1A1A),
      surfaceDim: const Color(0xFFE7E7E7),
      surfaceBright: Colors.white,
      surfaceContainerLowest: Colors.white,
      surfaceContainerLow: const Color(0xFFFAFAFA),
      surfaceContainer: const Color(0xFFF5F5F5),
      surfaceContainerHigh: const Color(0xFFEFEFEF),
      surfaceContainerHighest: const Color(0xFFE9E9E9),
      onSurfaceVariant: const Color(0xFF555555),
      outline: const Color(0xFF757575),
      outlineVariant: const Color(0xFFC7C7C7),
      inverseSurface: const Color(0xFF303030),
      onInverseSurface: const Color(0xFFF5F5F5),
    ),
    Brightness.dark => colorScheme.copyWith(
      surface: Colors.black,
      onSurface: const Color(0xFFEDEDED),
      surfaceDim: Colors.black,
      surfaceBright: const Color(0xFF2A2A2A),
      surfaceContainerLowest: Colors.black,
      surfaceContainerLow: const Color(0xFF0A0A0A),
      surfaceContainer: const Color(0xFF121212),
      surfaceContainerHigh: const Color(0xFF1C1C1C),
      surfaceContainerHighest: const Color(0xFF262626),
      onSurfaceVariant: const Color(0xFFC4C4C4),
      outline: const Color(0xFF9A9A9A),
      outlineVariant: const Color(0xFF3D3D3D),
      inverseSurface: const Color(0xFFEDEDED),
      onInverseSurface: const Color(0xFF1A1A1A),
    ),
  };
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

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 28,
                height: 28,
                child: CircularProgressIndicator(color: colorScheme.primary),
              ),
              const SizedBox(height: 16),
              Text(
                'Restoring session...',
                style: Theme.of(context).textTheme.bodyLarge,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
