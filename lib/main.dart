import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:meteor/pages/login_page.dart';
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

  @override
  void initState() {
    super.initState();
    _listener = AppLifecycleListener(
      onExitRequested: () async {
        finalizeRust();
        return AppExitResponse.exit;
      },
    );
  }

  @override
  void dispose() {
    _listener.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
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
