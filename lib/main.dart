import 'package:flutter/material.dart';
import 'bridge.dart';
import 'data.dart';
import 'shell.dart';
import 'theme.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  loadLibrary();
  loadFavorites();
  runApp(const OnairApp());
}

class OnairApp extends StatefulWidget {
  const OnairApp({super.key});
  @override
  State<OnairApp> createState() => _OnairAppState();
}

class _OnairAppState extends State<OnairApp> {
  ThemeMode mode = ThemeMode.system;
  String accent = 'mono';

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Onair',
      debugShowCheckedModeBanner: false,
      theme: onairTheme(Brightness.light, accent),
      darkTheme: onairTheme(Brightness.dark, accent),
      themeMode: mode,
      home: Shell(
        mode: mode,
        accent: accent,
        onMode: (m) => setState(() => mode = m),
        onAccent: (a) => setState(() => accent = a),
      ),
    );
  }
}
