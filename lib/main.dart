import 'dart:async';
import 'dart:math';
import 'dart:ui';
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
import 'playlists.dart' show authMode, chooseGuest, loadAuthMode;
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
  // Guest-read sharedSites/hides + anonymous appStats ping.
  // Both no-op honestly until Firebase config exists.
  startShared();
  appStatsPing();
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
  // Default theme = the loading screen's dark navy. A saved
  // light/system choice in Settings still wins on restore.
  ThemeMode mode = ThemeMode.dark;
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
        mode = ThemeMode.values.asNameMap()[m] ?? ThemeMode.dark;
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
      // tooltips, text-field/semantics chrome follow the language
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
        // One navy gradient behind the whole Navigator: splash,
        // login, tabs and pushed pages all share the loading
        // screen's colour; no page paints its own background.
        child: OnairBackground(
          dark: mode == ThemeMode.dark ||
              (mode == ThemeMode.system &&
                  MediaQuery.platformBrightnessOf(context) ==
                      Brightness.dark),
          child: child ?? const SizedBox.shrink(),
        ),
      ),
      theme: onairTheme(Brightness.light, accent, style),
      darkTheme: onairTheme(Brightness.dark, accent, style),
      themeMode: mode,
      // First launch (no saved choice) = old-app login screen;
      // guest choice is remembered, sign-out returns here.
      home: _SplashGate(
        child: ValueListenableBuilder<String>(
        valueListenable: authMode,
        builder: (_, auth, __) => auth == 'guest' || auth == 'google'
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
            : const _LoginScreen(),
        ),
      ),
      ),
      ),
    );
  }
}


/// Old-app splash: navy gradient (the app theme), white O ring
/// wordmark under it, brief fade into the app (login or Home).
/// Shown once per cold start, never on sign-out.
class _SplashGate extends StatefulWidget {
  const _SplashGate({required this.child});
  final Widget child;
  @override
  State<_SplashGate> createState() => _SplashGateState();
}

class _SplashGateState extends State<_SplashGate> {
  bool _done = false;
  Timer? _t;

  @override
  void initState() {
    super.initState();
    _t = Timer(const Duration(milliseconds: 1100), () {
      if (mounted) setState(() => _done = true);
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(children: [
        widget.child,
        IgnorePointer(
          ignoring: _done,
          child: AnimatedOpacity(
            opacity: _done ? 0 : 1,
            duration: const Duration(milliseconds: 450),
            child: const OnairBackground(
              brand: true,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CustomPaint(size: Size(104, 104), painter: _OIcon()),
                    SizedBox(height: 18),
                    // Brand wordmark: 'Onair' in every language.
                    Text('Onair',
                        style: TextStyle(
                            fontSize: 34,
                            height: 1,
                            fontWeight: FontWeight.w800,
                            color: Colors.white)),
                  ],
                ),
              ),
            ),
          ),
        ),
      ]);
}

/// White O ring with orbit swoosh (splash / BrowsOn mark).
class _OIcon extends CustomPainter {
  const _OIcon();
  @override
  void paint(Canvas canvas, Size s) {
    final c = s.center(Offset.zero);
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = s.width * .11
      ..color = Colors.white;
    canvas.drawCircle(c, s.width * .30, ring);
    canvas.save();
    canvas.translate(c.dx, c.dy);
    canvas.rotate(-.42);
    canvas.drawOval(
        Rect.fromCenter(
            center: Offset.zero, width: s.width * .98, height: s.width * .34),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = s.width * .035
          ..color = Colors.white70);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_OIcon old) => false;
}

/// Old-app login: navy gradient space, floating glass shapes,
/// Onair, WATCH LIVE ANYWHERE, glass card with white Google pill,
/// "or", dark guest pill. Google runs the real native sign-in
/// (bridge signInWithGoogle); success flips authMode to 'google'
/// and the shell replaces this screen. Only a not-configured or
/// failed result shows a dialog — never a fake login. Guest enters
/// (native session signed out) and is remembered.
class _LoginScreen extends StatefulWidget {
  const _LoginScreen();
  @override
  State<_LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<_LoginScreen> {
  bool _signingIn = false;

  Future<void> _google() async {
    if (_signingIn) return;
    setState(() => _signingIn = true);
    final String code = await signInWithGoogle();
    if (!mounted) return;
    setState(() => _signingIn = false);
    // 'ok': authMode is now 'google', the shell is already replacing
    // this screen. 'cancelled': user backed out of the picker, no
    // dialog. Only not-configured / failed say so, honestly, with
    // already-translated copy (native error text is never shown).
    if (code == 'ok' || code == 'cancelled') return;
    await showDialog<void>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(tr(code == 'not_configured'
            ? 'Google login is not available yet'
            : 'Sign in')),
        content: Text(tr(code == 'not_configured'
            ? 'Firebase is not configured in this build, so Google '
                'login is not available. Continue as a guest — favorites, '
                'playlists and '
                'My Shows will be saved on this phone. Google login will '
                'work once Firebase is configured.'
            : 'Could not load. Try again'
                '${code.startsWith('failed:') ? '\n(${code.substring(7)})' : ''}')),
        actions: [
          FilledButton(
              onPressed: () => Navigator.pop(d),
              child: Text(tr('Got it'))),
        ],
      ),
    );
  }

  Future<void> _guest() async {
    if (_signingIn) return;
    setState(() => _signingIn = true);
    await chooseGuest();
    if (mounted) setState(() => _signingIn = false);
  }

  Widget _pill({
    required String label,
    required VoidCallback onTap,
    required bool white,
    Widget? leading,
  }) =>
      Semantics(
        button: true,
        label: label,
        onTap: _signingIn ? null : onTap,
        child: GestureDetector(
          onTap: _signingIn ? null : onTap,
          child: Container(
            padding:
                const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
            decoration: BoxDecoration(
              color: white ? Colors.white : OnairGlass.deepSolid,
              borderRadius: BorderRadius.circular(30),
              border: Border.all(
                  color: white ? Colors.white : Colors.white24),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (leading != null) ...[leading, const SizedBox(width: 12)],
                Flexible(
                  child: Text(label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: white
                              ? const Color(0xFF1F1F1F)
                              : Colors.white)),
                ),
              ],
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final p = MediaQuery.paddingOf(context);
    // No scaffold colour override: brand navy gradient, the
    // same background as splash and the app behind it.
    return Scaffold(
      body: OnairBackground(
          brand: true,
          child: Stack(children: [
        const Positioned.fill(
            child: RepaintBoundary(
                child: CustomPaint(painter: _LoginSpace()))),
        SafeArea(
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            padding: EdgeInsets.fromLTRB(24, p.top + 56, 24, 32),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('Onair',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: 64,
                        height: 1,
                        fontWeight: FontWeight.w800,
                        color: Colors.white)),
                const SizedBox(height: 12),
                Text(tr('WATCH LIVE ANYWHERE'),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: 13,
                        // Wide tracking is for the Latin tagline only;
                        // it would break Bangla/Japanese glyph joining.
                        letterSpacing: language.value == 'en' ? 4 : 0.5,
                        fontWeight: FontWeight.w600,
                        color: Colors.white60)),
                const SizedBox(height: 48),
                ClipRRect(
                  borderRadius: BorderRadius.circular(30),
                  child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                    child: Container(
                      padding: const EdgeInsets.all(22),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: .07),
                        borderRadius: BorderRadius.circular(30),
                        border: Border.all(color: Colors.white24),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (_signingIn) ...[
                            const Center(
                              child: SizedBox(
                                width: 26,
                                height: 26,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2.5,
                                    color: Colors.white),
                              ),
                            ),
                            const SizedBox(height: 14),
                            Text(tr('Signing in…'),
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w600,
                                    color: Colors.white)),
                          ] else ...[
                            _pill(
                              label: tr('Continue with Google'),
                              white: true,
                              onTap: _google,
                              leading: const Text('G',
                                  style: TextStyle(
                                      fontSize: 20,
                                      fontWeight: FontWeight.w900,
                                      color: Color(0xFF4285F4))),
                            ),
                            const SizedBox(height: 18),
                            Row(children: [
                              const Expanded(
                                  child: Divider(color: Colors.white24)),
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 12),
                                child: Text(tr('or'),
                                    style: const TextStyle(
                                        color: Colors.white54)),
                              ),
                              const Expanded(
                                  child: Divider(color: Colors.white24)),
                            ]),
                            const SizedBox(height: 18),
                            _pill(
                              label: tr('Continue as guest'),
                              white: false,
                              onTap: _guest,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 22),
                Text(
                    tr('Guests can watch everything. '
                        'Community chat needs sign-in.'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        fontSize: 13, color: Colors.white54)),
              ],
            ),
          ),
        ),
          ])),
    );
  }
}

/// Stars + floating frosted-glass shapes behind the login card.
class _LoginSpace extends CustomPainter {
  const _LoginSpace();
  @override
  void paint(Canvas canvas, Size s) {
    final r = Random(11);
    final dot = Paint()..color = Colors.white38;
    for (var i = 0; i < 70; i++) {
      canvas.drawCircle(
          Offset(r.nextDouble() * s.width, r.nextDouble() * s.height),
          1.1,
          dot);
    }
    void shape(Rect rect, double radius) {
      final rr = RRect.fromRectAndRadius(rect, Radius.circular(radius));
      canvas.drawRRect(
          rr, Paint()..color = Colors.white.withValues(alpha: .05));
      canvas.drawRRect(
          rr,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.2
            ..color = Colors.white.withValues(alpha: .16));
    }

    shape(
        Rect.fromLTWH(s.width * .06, s.height * .10, 92, 92), 28);
    shape(
        Rect.fromLTWH(s.width * .74, s.height * .16, 64, 64), 32);
    shape(
        Rect.fromLTWH(s.width * .82, s.height * .62, 84, 84), 24);
    shape(
        Rect.fromLTWH(s.width * .02, s.height * .74, 58, 58), 29);
    shape(
        Rect.fromLTWH(s.width * .58, s.height * .86, 72, 72), 36);
  }

  @override
  bool shouldRepaint(_LoginSpace old) => false;
}
