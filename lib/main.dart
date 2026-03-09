import 'package:flutter/material.dart';

const Color colorSchemeSeed = Colors.blue;

void main() {
  runApp(const MainApp());
}

class MainApp extends StatelessWidget {
  const MainApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Scaffold(body: Center(child: Text('Hello World!'))),

      theme: ThemeData(colorSchemeSeed: colorSchemeSeed),
      darkTheme: ThemeData(
        brightness: Brightness.dark,
        colorSchemeSeed: colorSchemeSeed,
      ),

      debugShowCheckedModeBanner: false,
    );
  }
}
