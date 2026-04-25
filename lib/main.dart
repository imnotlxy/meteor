import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/pages/room_list_page.dart';
import 'package:rinf/rinf.dart';

import 'src/bindings/bindings.dart';

const Color colorSchemeSeed = Colors.blue;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initializeRust(assignRustSignal);
  runApp(const MainApp());
}

class MainApp extends StatefulWidget {
  const MainApp({super.key});

  @override
  State<MainApp> createState() => _MainAppState();
}

class _MainAppState extends State<MainApp> {
  late final AppLifecycleListener _listener;
  late final StreamSubscription _loginSubscription;
  late final StreamSubscription _logoutSubscription;
  final _navigatorKey = GlobalKey<NavigatorState>();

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
        _navigatorKey.currentState?.pushAndRemoveUntil(
          MaterialPageRoute(builder: (_) => const RoomListPage()),
          (route) => false,
        );
      }
    });
    _logoutSubscription = LogoutResponse.rustSignalStream.listen((signalPack) {
      if (signalPack.message.success) {
        _navigatorKey.currentState?.pushAndRemoveUntil(
          MaterialPageRoute(builder: (_) => const LoginPage()),
          (route) => false,
        );
      }
    });
  }

  @override
  void dispose() {
    _listener.dispose();
    _loginSubscription.cancel();
    _logoutSubscription.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: _navigatorKey,
      home: const LoginPage(),
      theme: ThemeData(colorSchemeSeed: colorSchemeSeed),
      darkTheme: ThemeData(
        brightness: Brightness.dark,
        colorSchemeSeed: colorSchemeSeed,
      ),
      debugShowCheckedModeBanner: false,
    );
  }
}
