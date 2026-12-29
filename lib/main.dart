import 'dart:async';
import 'dart:io' show HttpClient, HttpOverrides;
import 'dart:math';
import 'dart:ui';
import 'i18n.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'adult_fetch.dart';
import 'bridge.dart';
import 'data.dart';
import 'data_server.dart';
import 'fps_meter.dart';
import 'scanner.dart';
import 'shell.dart';
import 'show_fetch.dart';
import 'adult.dart';
import 'manga.dart';
import 'playlists.dart' show authMode, chooseGuest, loadAuthMode;
import 'theme.dart';
import 'update_gate.dart';

/// One HTTP policy for every Dart HttpClient in the app (the shared
/// NetworkImage client behind all Image.network thumbnails, plus the
/// per-request fetch clients in show/adult/home/...). Dart defaults
/// hurt thumbnails three ways: maxConnectionsPerHost is null =
/// UNLIMITED, so a poster grid opened dozens of simultaneous TLS
/// connections to one CDN host and they throttled each other;
/// idleTimeout 15s dropped keep-alive between poster -> detail ->
/// back, paying a fresh TLS handshake each time; connectionTimeout
/// null left a dead host hanging for the OS timeout while its queue
/// slot blocked the posters behind it. 12/host is browser-like
/// parallelism without the storm; clients that set their own
/// connectionTimeout after creation still win.
class _OnairHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(dynamic context) =>
      super.createHttpClient(context)
        ..maxConnectionsPerHost = 12
        ..idleTimeout = const Duration(seconds: 90)
        ..connectionTimeout = const Duration(seconds: 12)
        ..autoUncompress = true;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = _OnairHttp();
  // Bounded image cache: enough posters to scroll back / switch tab
  // without re-downloading + re-decoding (there is no disk cache, so
  // an evicted poster costs a full network fetch again). Posters
  // decode at cacheWidth ~240-360 (0.3-0.8 MB each), so 450 entries
  // under a 128 MB cap fits an 8 GB phone; memory pressure still
  // sheds the whole cache in didHaveMemoryPressure below.
  PaintingBinding.instance.imageCache
    ..maximumSize = 450
    ..maximumSizeBytes = 128 << 20;
  // Favorites stay pre-frame (cheap pref read, Home-visible row);
  // the playlist decode (asset read + isolate spawn for ~16k
  // channels) and the channel-scanner state are NOT needed by
  // the first frame — Home already shows its loading state
  // until the library lands — so they start after it instead
  // of competing with splash/Home for CPU and radio.
  loadFavorites();
  // Handler now (native pushes must not be missed), but the
  // Firestore listeners + appStats ping wait for the first frame:
  // they competed with Home's first thumbnails for radio/CPU on
  // cold start and nothing on the first screen needs them.
  // Both no-op honestly until Firebase config exists.
  installBridgeHandler();
  // Awaited, in parallel: until the PIN is loaded hasPin reads
  // false, so a fast tap on Adult could bypass the PIN (and the
  // gate flashed OFF for users who left it ON); until the saved
  // auth choice lands authMode is '' and a returning guest would
  // flash the login screen. Sequential awaits paid both pref
  // round-trips back to back before the first frame.
  await Future.wait([AdultGate.load(), loadAuthMode()]);
  runApp(const OnairApp());
  WidgetsBinding.instance.addPostFrameCallback((_) {
    loadLibrary();
    loadScan();
    // Warm Show (catalogue + logos + Trending rows) idle behind
    // Home so first Show entry paints instead of skeletonising.
    Future<void>.delayed(const Duration(milliseconds: 800),
        () => warmShowHome(adult: AdultGate.open));
    // Idle data-server prefetch (2026-12-27): shards land in the
    // disk cache behind Home, bounded concurrency, so first
    // Show/JAV/Stars entry paints from cache. Adult datasets
    // prefetch only with the 18+ gate open.
    unawaited(DataServer.instance.prefetchIdle(<String>[
      DataSets.show,
      DataSets.channels,
      DataSets.platformLogos,
      if (AdultGate.open) ...<String>[
        DataSets.jav,
        DataSets.javLogos,
        DataSets.stars,
        DataSets.xmovies,
      ],
    ]));
    startShared();
    appStatsPing();
  });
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

/// Ruposh 2026-12-29: a search bar stayed selected until he
/// hunted for a way out of it. Now a tap anywhere outside the
/// focused text field unfocuses it — keyboard down, cursor
/// gone, typed text and results kept — on every screen,
/// because this wraps the whole Navigator in MaterialApp's
/// builder (tabs, pushed pages, sheets and dialogs alike).
///
/// A translucent [Listener], deliberately NOT a
/// GestureDetector: it only observes the pointer-down, never
/// enters the gesture arena, so the card/button/chip under
/// the finger still gets its tap on the FIRST tap (no
/// tap-to-unfocus, tap-again-to-act). Popup menus and the
/// filter dropdown keep their own outside-tap-to-close
/// barrier behaviour; this just also drops the keyboard.
/// Tapping another field moves focus there as usual: pointer
/// events dispatch innermost-first, so the new field is
/// already focused (and the tap inside its rect) by the time
/// this listener runs. Non-text focus (buttons, scopes) is
/// never touched.
class _TapOutsideUnfocus extends StatelessWidget {
  const _TapOutsideUnfocus({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: _onPointerDown,
        child: child,
      );

  static void _onPointerDown(PointerDownEvent event) {
    final focus = FocusManager.instance.primaryFocus;
    final context = focus?.context;
    if (focus == null || context == null || focus is FocusScopeNode) {
      return;
    }
    if (!_isEditable(context)) return;
    final box = context.findRenderObject();
    if (box is RenderBox && box.hasSize) {
      final rect = box.localToGlobal(Offset.zero) & box.size;
      // Inside the field (text, clear button, suffix icon):
      // keep focus exactly as before.
      if (rect.inflate(4).contains(event.position)) return;
    }
    focus.unfocus();
  }

  /// Keyboard down for a list drag (called from the builder's
  /// scroll listener). Same editable-only guard.
  static void unfocusEditable() {
    final focus = FocusManager.instance.primaryFocus;
    final context = focus?.context;
    if (focus == null || context == null || focus is FocusScopeNode) {
      return;
    }
    if (_isEditable(context)) focus.unfocus();
  }

  /// True when the focused node's subtree holds an
  /// [EditableText] (every search/chat/comment field). The
  /// walk is depth- and count-capped: a field's own subtree
  /// is small, and this runs on pointer-downs.
  static bool _isEditable(BuildContext context) {
    if (context.widget is EditableText) return true;
    var found = false;
    var budget = 200;
    void visit(Element element, int depth) {
      if (found || depth > 14 || budget-- <= 0) return;
      if (element.widget is EditableText) {
        found = true;
        return;
      }
      element.visitChildren((child) => visit(child, depth + 1));
    }

    (context as Element).visitChildren((child) => visit(child, 1));
    return found;
  }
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
    final nextMode =
        _modeTouched ? mode : ThemeMode.values.asNameMap()[m] ?? ThemeMode.dark;
    final nextAccent =
        _accentTouched ? accent : accents.containsKey(a) ? a! : 'mono';
    final nextStyle =
        _styleTouched ? style : styles.containsKey(s) ? s! : 'liquid';
    // Saved values equal the defaults (common case): setState
    // anyway rebuilt MaterialApp + the whole Shell tree during
    // the first frames for no visual change.
    if (nextMode == mode && nextAccent == accent && nextStyle == style) {
      return;
    }
    setState(() {
      mode = nextMode;
      accent = nextAccent;
      style = nextStyle;
    });
  }

  // Stable identities: inline closures/a fresh observer list on
  // every build made Shell's props (and its Settings-page cache
  // key) miss on every language/graphics toggle, rebuilding the
  // hidden Settings tree each time.
  // The explicit element type is load-bearing: without it the
  // field infers List<PushOnceObserver>, and Navigator's
  // _updateEffectiveObservers (observers + [heroController])
  // throws a type error in initState — grey screen on launch
  // (build 98). Inline in MaterialApp it inferred correctly.
  final _observers = <NavigatorObserver>[PushOnceObserver()];

  void _onStyle(String s) {
    _styleTouched = true;
    setState(() => style = s);
    setPref('style', s);
  }

  void _onMode(ThemeMode m) {
    _modeTouched = true;
    setState(() => mode = m);
    setPref('theme', m.name);
  }

  void _onAccent(String a) {
    _accentTouched = true;
    setState(() => accent = a);
    setPref('accent', a);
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
      navigatorObservers: _observers,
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
          // Feed verticalScrolling (theme.dart): ambient marquee /
          // wave / hero animation pauses while a vertical list is
          // moving instead of repainting under the user's scroll.
          // Vertical axis only — horizontal rows, the hero PageView
          // and marquee jumpTo never trip it. Returning false keeps
          // every existing notification listener working.
          child: NotificationListener<ScrollNotification>(
            onNotification: (n) {
              if (n.metrics.axis == Axis.vertical) {
                if (n is ScrollStartNotification) {
                  noteVerticalScrollStart();
                  // Ruposh 2026-12-29: dragging a list also drops
                  // the keyboard (programmatic scrolls, dragDetails
                  // null, never do). The scroll itself is untouched.
                  if (n.dragDetails != null) {
                    _TapOutsideUnfocus.unfocusEditable();
                  }
                } else if (n is ScrollUpdateNotification) {
                  noteVerticalScrollUpdate();
                } else if (n is ScrollEndNotification) {
                  noteVerticalScrollEnd();
                }
              }
              return false;
            },
            // Ruposh 2026-12-29: tapping anywhere outside the
            // focused search/text field unfocuses it (keyboard
            // down, text kept) — every screen at once, because
            // this wraps the whole Navigator. See the class.
            child: _TapOutsideUnfocus(
              child: Stack(fit: StackFit.expand, children: [
              child ?? const SizedBox.shrink(),
              ValueListenableBuilder<bool>(
                valueListenable: fpsMeterOn,
                builder: (_, on, __) => Stack(
                    children: [if (on) const FpsMeter()]),
              ),
              const UpdateGate(),
              ]),
            ),
          ),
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
        onStyle: _onStyle,
        onMode: _onMode,
        onAccent: _onAccent,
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
  // After the fade, drop the splash from the tree entirely: at
  // opacity 0 it still composited a full-screen background layer
  // (gradient + glows + wordmark) over the app for its whole life.
  bool _gone = false;
  Timer? _t;

  @override
  void initState() {
    super.initState();
    // 600ms brand beat (was 1100): the app already builds and
    // loads behind the splash, so the extra half second was pure
    // perceived loading before Home became touchable.
    _t = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _done = true);
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _gone
      ? widget.child
      : Stack(children: [
          widget.child,
          IgnorePointer(
            ignoring: _done,
            child: AnimatedOpacity(
              opacity: _done ? 0 : 1,
              duration: const Duration(milliseconds: 300),
              onEnd: () {
                if (_done && mounted) setState(() => _gone = true);
              },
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
    await showGlassDialog<void>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(tr(code.startsWith('not_configured')
            ? 'Google login is not available yet'
            : 'Sign in')),
        content: Text(tr(code.startsWith('not_configured')
            ? 'Firebase is not configured in this build, so Google '
                'login is not available. Continue as a guest — favorites, '
                'playlists and '
                'My Shows will be saved on this phone. Google login will '
                'work once Firebase is configured.'
            : 'Could not load. Try again') +
            // Exact missing piece / native error code, e.g.
            // (missing:google_app_id), (google:10).
            (code.contains(':')
                ? '\n(${code.split(':').skip(1).join(':')})'
                : '')),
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
                  child: LiquidGlass(radius: 30, sigma: 18,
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
