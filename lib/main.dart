import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:path_provider/path_provider.dart';
import 'package:rinf/rinf.dart';

import 'src/bindings/bindings.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  JustAudioMediaKit.ensureInitialized();
  final appSupportDirectory = await getApplicationSupportDirectory();
  final dataDir = '${appSupportDirectory.path}${Platform.pathSeparator}meteor';
  await initializeRust(assignRustSignal);
  runApp(MainApp(dataDir: dataDir));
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
  late final AppSettingsController _settings;
  late AppAccentColor _themeAccentColor;
  late bool _themeUsePureBackground;
  final _navigatorKey = GlobalKey<NavigatorState>();
  AppAuthState _authState = AppAuthState.checking;

  @override
  void initState() {
    super.initState();
    _settings = AppSettingsController(dataDir: widget.dataDir);
    _themeAccentColor = _settings.accentColor;
    _themeUsePureBackground = _settings.usePureBackground;
    _settings.addListener(_handleThemeSettingsChanged);
    unawaited(_settings.load());
    _listener = AppLifecycleListener(
      onExitRequested: () async {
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
      child: MaterialApp(
        navigatorKey: _navigatorKey,
        home: _AppRoot(authState: _authState),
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
  const _AppRoot({required this.authState});

  final AppAuthState authState;

  @override
  Widget build(BuildContext context) {
    return switch (authState) {
      AppAuthState.checking => const _StartupPage(),
      AppAuthState.authenticated => const RoomListPage(),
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
