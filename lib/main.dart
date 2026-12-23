import 'i18n.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'adult_fetch.dart';
import 'bridge.dart';
import 'data.dart';
import 'scanner.dart';
import 'shell.dart';
import 'show_fetch.dart';
import 'adult.dart';
import 'manga.dart';
import 'playlists.dart' show authMode, loadAuthMode;
import 'theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Bounded image cache: enough posters to scroll back without re-decoding,
  // small enough not to pressure a mid-range phone.
  PaintingBinding.instance.imageCache
    ..maximumSize = 300
    ..maximumSizeBytes = 80 << 20;
  loadLibrary();
  loadScan();
  loadFavorites();
  // Awaited: until the PIN is loaded hasPin reads false, so a fast tap
  // on Adult could bypass the PIN (and the gate flashed OFF for users
  // who left it ON). load() catches its own errors.
  await AdultGate.load();
  // Awaited like the PIN: until the saved choice lands authMode is
  // '' and a returning guest would flash the login screen.
  await loadAuthMode();
  runApp(const OnairApp());
}

/// Bouncing physics everywhere, no overscroll glow repaint.
class _OnairScroll extends MaterialScrollBehavior {
  const _OnairScroll();
  @override
  ScrollPhysics getScrollPhysics(BuildContext context) =>
      const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics());
  @override
  Widget buildOverscrollIndicator(
          BuildContext context, Widget child, ScrollableDetails details) =>
      child;
}

class OnairApp extends StatefulWidget {
  const OnairApp({super.key});
  @override
  State<OnairApp> createState() => _OnairAppState();
}

class _OnairAppState extends State<OnairApp> with WidgetsBindingObserver {
  ThemeMode mode = ThemeMode.system;
  String accent = 'mono';
  String style = 'liquid';
  // A change made before the pref restore lands wins over it (the
  // restore used to revert a fast Settings tap on cold start).
  bool _modeTouched = false, _accentTouched = false, _styleTouched = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _restore();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// Android is about to kill us for memory: shed everything that can
  /// be rebuilt (catalogue indexes/haystacks, decoded posters) and
  /// keep the catalogue rows themselves, so search/detail keep
  /// working and lazily rebuild only what is next asked for.
  @override
  void didHaveMemoryPressure() {
    JavCatalogue.instance.shedMemory();
    ShowCatalogue.loaded?.shedMemory();
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();
  }

  Future<void> _restore() async {
    try {
      await _restoreInner();
    } catch (e) {
      debugPrint('Theme restore failed: $e');
    }
  }

  Future<void> _restoreInner() async {
    // Graphics has no touched flag (Settings writes the notifier
    // directly): remember the value at restore start and only
    // apply the saved one if nobody changed it meanwhile.
    final gfxBefore = graphics.value;
    // Parallel: five sequential pref reads delayed the first
    // correctly-themed frame (theme flash on cold start).
    final prefs = await Future.wait<String?>([
      getPref('theme'),
      getPref('accent'),
      getPref('style'),
      getPref('gfx'),
      loadLanguage().then((_) => null),
    ]);
    final m = prefs[0], a = prefs[1], s = prefs[2], g = prefs[3];
    if (graphics.value == gfxBefore) {
      graphics.value = g == 'balanced' || g == 'lite' ? g! : 'high';
    }
    if (!mounted) return;
    setState(() {
      if (!_modeTouched) {
        mode = ThemeMode.values.asNameMap()[m] ?? ThemeMode.system;
      }
      if (!_accentTouched) accent = accents.containsKey(a) ? a! : 'mono';
      if (!_styleTouched) style = styles.containsKey(s) ? s! : 'liquid';
    });
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: language,
      builder: (_, lang, ___) => ValueListenableBuilder(
      valueListenable: graphics,
      builder: (_, __, ___) => MaterialApp(
      title: 'Onair',
      // The in-app language now reaches MaterialApp too: dates,
      // tooltips, text-field/semantics chrome follow বাংলা/日本語
      // instead of staying English (bn/ja are LTR; RTL layout is a
      // separate sweep). Rebuilds live via the language listener.
      locale: Locale(
          const ['en', 'bn', 'ja'].contains(lang) ? lang : 'en'),
      supportedLocales: const [Locale('en'), Locale('bn'), Locale('ja')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      debugShowCheckedModeBanner: false,
      scrollBehavior: const _OnairScroll(),
      // Clears the pushOnce double-tap window when its route pops.
      navigatorObservers: [PushOnceObserver()],
      // Cap system font scaling at 1.3: the dense poster grids and
      // fixed-height rows are laid out for ~1.0 (old HTML app used
      // fixed px), and beyond 1.3 they overflow/clip instead of
      // helping. Users still get up to +30% larger text everywhere;
      // fixed rows additionally grow via fontGrow (theme.dart).
      builder: (context, child) => MediaQuery.withClampedTextScaling(
        maxScaleFactor: 1.3,
        child: child ?? const SizedBox.shrink(),
      ),
      theme: onairTheme(Brightness.light, accent, style),
      darkTheme: onairTheme(Brightness.dark, accent, style),
      themeMode: mode,
      // First launch (no saved choice) = old-app login screen;
      // guest choice is remembered, sign-out returns here.
      home: ValueListenableBuilder<String>(
        valueListenable: authMode,
        builder: (_, auth, __) => auth == 'guest'
            ? Shell(
        adultPage: (_) => const AdultHubScreen(),
        mangaPage: (_) => const MangaScreen(),
        mode: mode,
        accent: accent,
        style: style,
        onStyle: (s) {
          _styleTouched = true;
          setState(() => style = s);
          setPref('style', s);
        },
        onMode: (m) {
          _modeTouched = true;
          setState(() => mode = m);
          setPref('theme', m.name);
        },
        onAccent: (a) {
          _accentTouched = true;
          setState(() => accent = a);
          setPref('accent', a);
        },
              )
            : const LoginScreen(),
      ),
      ),
      ),
    );
  }
}
