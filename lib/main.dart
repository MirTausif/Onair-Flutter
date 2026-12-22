import 'i18n.dart';
import 'package:flutter/material.dart';
import 'bridge.dart';
import 'data.dart';
import 'scanner.dart';
import 'shell.dart';
import 'theme.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  loadLibrary();
  loadScan();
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
  String style = 'liquid';

  @override
  void initState() {
    super.initState();
    _restore();
  }

  Future<void> _restore() async {
    final m = await getPref('theme');
    final a = await getPref('accent');
    final s = await getPref('style');
    final g = await getPref('gfx');
    await loadLanguage();
    graphics.value = g == 'balanced' || g == 'lite' ? g! : 'high';
    if (!mounted) return;
    setState(() {
      mode = ThemeMode.values.asNameMap()[m] ?? ThemeMode.system;
      accent = accents.containsKey(a) ? a! : 'mono';
      style = styles.containsKey(s) ? s! : 'liquid';
    });
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: language,
      builder: (_, __, ___) => ValueListenableBuilder(
      valueListenable: graphics,
      builder: (_, __, ___) => MaterialApp(
      title: 'Onair',
      debugShowCheckedModeBanner: false,
      theme: onairTheme(Brightness.light, accent, style),
      darkTheme: onairTheme(Brightness.dark, accent, style),
      themeMode: mode,
      home: Shell(
        mode: mode,
        accent: accent,
        style: style,
        onStyle: (s) {
          setState(() => style = s);
          setPref('style', s);
        },
        onMode: (m) {
          setState(() => mode = m);
          setPref('theme', m.name);
        },
        onAccent: (a) {
          setState(() => accent = a);
          setPref('accent', a);
        },
      ),
      ),
      ),
    );
  }
}
