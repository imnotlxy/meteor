import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/pages/room_list_page.dart';
import 'package:path_provider/path_provider.dart';
import 'package:rinf/rinf.dart';

import 'src/bindings/bindings.dart';

const Color colorSchemeSeed = Colors.blue;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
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
  final _navigatorKey = GlobalKey<NavigatorState>();
  AppAuthState _authState = AppAuthState.checking;

  @override
  void initState() {
    super.initState();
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
    return MaterialApp(
      navigatorKey: _navigatorKey,
      home: _AppRoot(authState: _authState),
      theme: ThemeData(colorSchemeSeed: colorSchemeSeed),
      darkTheme: ThemeData(
        brightness: Brightness.dark,
        colorSchemeSeed: colorSchemeSeed,
      ),
      debugShowCheckedModeBanner: false,
    );
  }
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
