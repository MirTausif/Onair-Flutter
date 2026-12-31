import 'dart:ui' show FragmentProgram, FragmentShader, ImageFilter;

import 'package:flutter/material.dart';

/// Old app accent colors: [dark mode, light mode]
const accents = <String, List<Color>>{
  'mono': [Color(0xFFF3F1EA), Color(0xFF131313)],
  'blue': [Color(0xFF7DB4FF), Color(0xFF2A66D9)],
  'violet': [Color(0xFFB79BFF), Color(0xFF6C3FD8)],
  'rose': [Color(0xFFFF94AB), Color(0xFFD5365C)],
  'amber': [Color(0xFFFFC872), Color(0xFFC26F00)],
  'green': [Color(0xFF74E0A0), Color(0xFF14833F)],
  'teal': [Color(0xFF62DCD3), Color(0xFF0B807A)],
};

const styles = <String, String>{
  'liquid': 'Liquid Glass',
  'glass': 'Glassmorphism',
  'mini': 'Minimalism',
  'brut': 'Brutalism',
  'clay': 'Clay',
  'neo': 'Neomorphism',
  'maxi': 'Maximalism',
  'skeu': 'Skeuomorphism',
  'spat': 'Spatial UI',
};


/// Old-app Liquid Glass tokens: deep indigo base, violet -> blue
/// light, bright rim, soft coloured glow. One place for every card,
/// hero and placeholder so screens stop inventing flat black/green
/// fills. Perf rule: gradients + one outer shadow only — never a
/// per-card BackdropFilter (dozens of live blurs was the scroll lag).
/// The monochrome accent is preserved: primary/buttons stay
/// black/off-white; only the ambient glass light keeps the old
/// purple-blue tint, exactly like the old app's mono look.
class OnairGlass {
  static const violet = Color(0xFF8B5CF6);
  static const indigo = Color(0xFF5A73C8);
  static const blue = Color(0xFF38BDF8);
  // THE app background, everywhere: the loading screen's navy
  // gradient. One navy family for splash, login, every tab and
  // every pushed page — no page invents its own background colour
  // (pages used to jump black / flat grey / purple per screen).
  // deepBase is the gradient's middle tone, so a plain Scaffold
  // (solid scaffoldBackgroundColor) sits invisibly on the same
  // navy as a page showing the full gradient. Light mode is the
  // same navy washed pale, never a different hue.
  static const navyTop = Color(0xFF111111);
  static const deepBase = Color(0xFF080808);
  static const navyBottom = Color(0xFF050505);
  static const deepSolid = Color(0xFF111111);
  static const paleTop = Color(0xFFFAF9F6);
  static const paleBase = Color(0xFFF2F0EB);
  static const paleBottom = Color(0xFFE4E1D9);

  /// The one background gradient (loading screen = app theme).
  static LinearGradient appGradient({required bool dark}) =>
      LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: dark
            ? const [navyTop, deepBase, navyBottom]
            : const [paleTop, paleBase, paleBottom],
        stops: const [0, .55, 1],
      );

  static bool _isMono(ColorScheme c) =>
      c.primary == accents['mono']![c.brightness == Brightness.dark ? 0 : 1];

  static bool isMono(BuildContext context) =>
      _isMono(Theme.of(context).colorScheme);

  static Color _hueOf(ColorScheme c) => c.primary;

  /// Ambient hue: purple-blue for mono, the chosen accent otherwise.
  static Color hue(BuildContext context) =>
      _hueOf(Theme.of(context).colorScheme);

  // Gradients/borders/shadows are immutable but were rebuilt (with
  // fresh Color allocations) for every card on every scroll build.
  // Memoized on their exact inputs, so the painted result is
  // identical and repeat builds allocate nothing. Maps stay tiny:
  // inputs are (dark, accent hue) / (style, gfx, scheme, radius).
  static final _cardGradients = <(bool, Color), LinearGradient>{};
  static final _heroGradients = <(bool, Color), LinearGradient>{};
  static final _glowShadows = <(bool, Color, String, bool), List<BoxShadow>>{};

  static LinearGradient cardGradient(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = scheme.brightness == Brightness.dark;
    final h = _hueOf(scheme);
    return _cardGradients.putIfAbsent(
        (dark, h), () => _cardGradient(dark, h));
  }

  static LinearGradient _cardGradient(bool dark, Color h) {
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: dark
          ? [
              // Old liquid fill verbatim: white .09 -> .022 over a
              // faint blue wash (.12) at the top-left only. Cards
              // stay near-black and transparent; the opaque
              // hue-over-white blend read as flat grey-teal.
              Color.alphaBlend(h.withValues(alpha: .08),
                  Colors.white.withValues(alpha: .09)),
              Colors.white.withValues(alpha: .045),
              Colors.white.withValues(alpha: .022),
            ]
          : [
              Colors.white.withValues(alpha: .88),
              Color.alphaBlend(h.withValues(alpha: .10), Colors.white.withValues(alpha: .62)),
              h.withValues(alpha: .10),
            ],
      stops: const [0, .48, 1],
    );
  }

  static LinearGradient heroGradient(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = scheme.brightness == Brightness.dark;
    final h = _hueOf(scheme);
    return _heroGradients.putIfAbsent(
      (dark, h),
      () => LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: dark
            ? [h.withValues(alpha: .16), h.withValues(alpha: .09), h.withValues(alpha: .04)]
            : [h.withValues(alpha: .18), h.withValues(alpha: .10), h.withValues(alpha: .06)],
      ),
    );
  }

  // Old --lg-edge: white .15 dark / .75 light.
  static final _borderDark =
      Border.all(color: Colors.white.withValues(alpha: .15));
  static final _borderLight =
      Border.all(color: Colors.white.withValues(alpha: .75));

  static Border border(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark
          ? _borderDark
          : _borderLight;

  /// Coloured depth shadow. Lite graphics: none. Balanced: half blur.
  static List<BoxShadow> glowShadow(BuildContext context, {bool strong = false}) {
    final gfx = gfxOf(context);
    if (gfx == 'lite') return const [];
    final scheme = Theme.of(context).colorScheme;
    final dark = scheme.brightness == Brightness.dark;
    final h = _hueOf(scheme);
    return _glowShadows.putIfAbsent((dark, h, gfx, strong), () {
      final blur = (strong ? 34.0 : 22.0) / (gfx == 'balanced' ? 2 : 1);
      return [
        // No black outer shadow: it read as a black line/streak
        // under every glass surface (Ruposh 2026-12-31).
        BoxShadow(
            color: h.withValues(alpha: dark ? (strong ? .16 : .09) : .10),
            blurRadius: blur + 8,
            offset: const Offset(0, 6),
            blurStyle: BlurStyle.outer),
      ];
    });
  }

  static BoxDecoration card(BuildContext context,
          {double radius = 24, bool glow = false, bool hero = false}) =>
      BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        gradient: hero ? heroGradient(context) : cardGradient(context),
        border: border(context),
        boxShadow: glow ? glowShadow(context, strong: hero) : const [],
      );
}

/// The single app background: navy gradient + faint blue/violet
/// light, painted once at the app root (main.dart builder) so
/// every page — tab, pushed route, dialog backdrop — sits on the
/// exact same colour. Pages must NOT set their own scaffold
/// background; the theme scaffold colour is the gradient's
/// middle tone for pages that paint solid. [brand] forces the
/// dark navy (splash/login, whose white brand text must read in
/// light mode too); [dark] overrides the theme lookup for the
/// root builder, which sits above the Navigator.
class OnairBackground extends StatelessWidget {
  const OnairBackground(
      {super.key, required this.child, this.brand = false, this.dark});
  final Widget child;
  final bool brand;
  final bool? dark;

  @override
  Widget build(BuildContext context) {
    final isDark =
        brand || (dark ?? Theme.of(context).brightness == Brightness.dark);
    final accent = Theme.of(context).colorScheme.primary;
    final mono = accent == accents['mono']![0] || accent == accents['mono']![1];
    return Stack(fit: StackFit.expand, children: [
      // One repaint-boundary painter for gradient + glows: it
      // never repaints while content scrolls over it.
      RepaintBoundary(
          child: CustomPaint(
              painter: _AppBackgroundPainter(isDark,
                  brand || mono ? null : accent,
                  brand ? 'liquid' : styleOf(context)))),
      child,
    ]);
  }
}

/// Old app body backgrounds (index.html), per style and color.
class _AppBackgroundPainter extends CustomPainter {
  const _AppBackgroundPainter(this.dark, this.accent, this.style);
  final bool dark;
  final Color? accent; // null = mono
  final String style;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final base = dark ? const Color(0xFF080808) : const Color(0xFFF2F0EB);
    canvas.drawRect(rect, Paint()..color = base);
    if (style == 'neo') {
      canvas.drawRect(rect,
          Paint()..color = Color(dark ? 0xFF1C1C1C : 0xFFE6E3DC));
      return;
    }
    if (style == 'skeu') {
      canvas.drawRect(
          rect,
          Paint()
            ..shader = LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: dark
                        ? const [Color(0xFF171717), Color(0xFF0B0B0B)]
                        : const [Color(0xFFE9E6DF), Color(0xFFD3D0C8)])
                .createShader(rect));
      return;
    }
    if (style == 'mini' || style == 'brut' || style == 'clay') return;
    if (style == 'maxi') {
      final dot = Paint()
        ..color = (dark ? Colors.white : Colors.black)
            .withValues(alpha: dark ? .10 : .14);
      for (var y = 7.0; y < size.height; y += 14) {
        for (var x = 7.0; x < size.width; x += 14) {
          canvas.drawCircle(Offset(x, y), 1.2, dot);
        }
      }
      return;
    }
    final top = accent?.withValues(alpha: .16) ??
        (dark ? const Color(0xFF272727) : Colors.white);
    final bottom = accent?.withValues(alpha: .09) ??
        Color(dark ? 0xFF1B1B1B : 0xFFE4E1D9);
    final radius = 1.1 * size.width;
    for (final (center, color) in [
      (Offset(size.width * .1, -size.height * .05), top),
      (Offset(size.width, size.height), bottom),
    ]) {
      canvas.drawRect(
        rect,
        Paint()
          ..shader = RadialGradient(
                  colors: [color, color.withValues(alpha: 0)])
              .createShader(Rect.fromCircle(center: center, radius: radius)),
      );
    }
  }

  @override
  bool shouldRepaint(_AppBackgroundPainter old) =>
      old.dark != dark || old.accent != accent || old.style != style;
}

/// 'high', 'balanced' or 'lite'.
final graphics = ValueNotifier<String>('high');

/// True while any vertical list is being scrolled (drag or fling).
/// Fed by the root NotificationListener in main.dart (vertical
/// axis only, so marquee/hero horizontal motion never trips it).
/// Ambient animation — logo marquees, the OnairTV glass wave, the
/// Show hero auto-advance — pauses while this is true: on the
/// 120Hz phone those tickers repainted/jumpTo-ed every frame
/// UNDER the user's scroll, stealing the 8.3ms frame budget from
/// the list actually moving (scroll frames visibly stuck).
/// Counter, not a bool: a sheet list can scroll over a page list.
/// Any ScrollEnd when the count would go negative resets it, so a
/// list disposed mid-fling cannot wedge it on.
final verticalScrolling = ValueNotifier<bool>(false);
int _verticalScrolls = 0;
DateTime _verticalScrollAt = DateTime.fromMillisecondsSinceEpoch(0);

void noteVerticalScrollStart() {
  _verticalScrolls++;
  _verticalScrollAt = DateTime.now();
  if (!verticalScrolling.value) verticalScrolling.value = true;
}

void noteVerticalScrollUpdate() {
  _verticalScrollAt = DateTime.now();
}

void noteVerticalScrollEnd() {
  _verticalScrolls--;
  if (_verticalScrolls <= 0) {
    _verticalScrolls = 0;
    if (verticalScrolling.value) verticalScrolling.value = false;
  }
}

/// Tick-time check with a stale guard: if no scroll activity was
/// seen for 2.5s the count is treated as wedged (disposed list)
/// and ambient animation resumes instead of freezing forever.
bool get verticalScrollingNow =>
    verticalScrolling.value &&
    DateTime.now().difference(_verticalScrollAt).inMilliseconds < 2500;

/// Settings "FPS meter" toggle; the shell shows the overlay when on.
/// (It previously only wrote a pref nothing read: a dead control.)
final fpsMeterOn = ValueNotifier<bool>(false);

/// How much fixed-height rows must grow for the user's font size,
/// clamped to the same 1.3 cap main.dart applies to text scaling.
/// 1.0 at normal size, so layouts are unchanged there.
double fontGrow(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 1.3);

/// Column count for poster/category grids from the actual width.
/// Fixed 3-col (poster) / 2-col (category) delegates matched the
/// portrait screenshots but made landscape cells ~250dp wide
/// (one giant row per screen, posters decoded far larger than
/// needed). target = the portrait cell width from the screenshots,
/// so 320-390dp portrait is unchanged (3 poster / 2 category cols)
/// while 800dp landscape gets 7 / 5.
int gridCols(BuildContext context,
    {required double target, int min = 2, int max = 8}) {
  final w = MediaQuery.sizeOf(context).width;
  return (w / target).round().clamp(min, max);
}

/// Double-push guard: a fast double-tap on a card used to push the
/// same detail page twice (back landed on the same page again).
/// Every page push goes through [pushOnce]/[replaceOnce]: a second
/// push from the SAME context (same card/screen element) within
/// 800ms is dropped. Pushes from a different context are never
/// blocked, so actress->actress, detail->detail with a different
/// title and fast season-chip switches (new screen, new context)
/// all work; popping the guarded route also clears the window at
/// once, so back-then-tap-the-same-card-again always works.
/// Dialogs and sheets (showDialog/showModalBottomSheet) do not use
/// this and are never blocked; they also do not reset the window.
DateTime? _lastPushAt;
Object? _lastPushContext;
Route<dynamic>? _lastPushRoute;

bool _pushAllowed(BuildContext context, Route<dynamic> route) {
  final now = DateTime.now();
  final last = _lastPushAt;
  if (last != null &&
      identical(context, _lastPushContext) &&
      now.difference(last).inMilliseconds < 800) {
    return false;
  }
  _lastPushAt = now;
  _lastPushContext = context;
  _lastPushRoute = route;
  return true;
}

Future<T?> pushOnce<T>(BuildContext context, Route<T> route) {
  // Async tap handlers can land here after their card was torn
  // down: Navigator.of on a dead context throws, and recording
  // the window first would also eat the retry for 800ms.
  if (!context.mounted) return Future<T?>.value(null);
  if (!_pushAllowed(context, route)) return Future<T?>.value(null);
  return Navigator.of(context).push<T>(route);
}

Future<T?> replaceOnce<T, TO>(BuildContext context, Route<T> route) {
  if (!context.mounted) return Future<T?>.value(null);
  if (!_pushAllowed(context, route)) return Future<T?>.value(null);
  return Navigator.of(context).pushReplacement<T, TO>(route);
}

/// Registered in main.dart. Clears the double-push window as soon as
/// the guarded route leaves the stack (pop, replacement, removal),
/// so a deliberate re-tap right after going back is never eaten.
class PushOnceObserver extends NavigatorObserver {
  void _clear(Route<dynamic> route) {
    if (identical(route, _lastPushRoute)) {
      _lastPushAt = null;
      _lastPushContext = null;
      _lastPushRoute = null;
    }
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _clear(route);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _clear(route);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (oldRoute != null) _clear(oldRoute);
  }
}

class StyleX extends ThemeExtension<StyleX> {
  const StyleX(this.id, [this.gfx = 'high']);
  final String id, gfx;
  @override
  StyleX copyWith({String? id, String? gfx}) =>
      StyleX(id ?? this.id, gfx ?? this.gfx);
  @override
  StyleX lerp(StyleX? other, double t) => t < .5 ? this : (other ?? this);
}

String styleOf(BuildContext context) =>
    Theme.of(context).extension<StyleX>()?.id ?? 'liquid';

String gfxOf(BuildContext context) =>
    Theme.of(context).extension<StyleX>()?.gfx ?? 'high';

/// Card look for every style except Liquid Glass. Memoized on its
/// exact inputs (immutable decoration, identical paint): every
/// scrolling card in glass/clay/neo/... rebuilt the decoration,
/// gradient and shadow list on every build. Capped; radius varies
/// per call site, so a full cache just resets.
final _styleBoxes =
    <(String, String, Brightness, Color, Color, Color, double), BoxDecoration>{};

BoxDecoration styleBox(BuildContext context, double radius) {
  final c = Theme.of(context).colorScheme;
  final key = (
    styleOf(context),
    gfxOf(context),
    c.brightness,
    c.primary,
    c.onSurface,
    c.surface,
    radius,
  );
  final hit = _styleBoxes[key];
  if (hit != null) return hit;
  final built = _styleBox(context, radius);
  if (_styleBoxes.length >= 64) _styleBoxes.clear();
  return _styleBoxes[key] = built;
}

BoxDecoration _styleBox(BuildContext context, double radius) {
  final c = Theme.of(context).colorScheme;
  final dark = c.brightness == Brightness.dark;
  final mono =
      c.primary == accents['mono']![dark ? 0 : 1];
  Color w(double a) => Colors.white.withValues(alpha: a);
  Color k(double a) => Colors.black.withValues(alpha: a);
  Color pick(int d, int l) => Color(dark ? d : l);
  Color line(double a) => mono
      ? (dark ? w(a) : k(a))
      : c.primary.withValues(alpha: a + .12);
  // Graphics setting must actually cut paint cost in every style:
  // Lite drops blurred shadows entirely (hard offset shadows with
  // blur 0 are cheap and stay), Balanced halves the blur. Before,
  // styleBox ignored gfx, so Lite still paid 28-30px shadow blurs
  // on every scrolling card in glass/spat/clay/neo.
  final gfx = gfxOf(context);
  BoxShadow sh(Color color, double x, double y, double blur,
          [double spread = 0]) =>
      BoxShadow(
          color: blur > 0 && gfx == 'lite' ? Colors.transparent : color,
          offset: Offset(x, y),
          blurRadius:
              gfx == 'lite' ? 0 : (gfx == 'balanced' ? blur / 2 : blur),
          spreadRadius: spread);
  LinearGradient grad(List<Color> colors) => LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: colors);
  final r = BorderRadius.circular(radius);

  switch (styleOf(context)) {
    case 'glass':
      return BoxDecoration(
          borderRadius: r,
          color: w(dark ? .10 : .60),
          border: Border.all(color: w(dark ? .16 : .75)),
          boxShadow: [sh(k(dark ? .5 : .2), 0, 8, 28, -10)]);
    case 'mini':
      return BoxDecoration(
          borderRadius: r,
          color: pick(0xFF111111, 0xFFFAF9F6),
          border: Border.all(color: line(.13)));
    case 'brut':
      return BoxDecoration(
          color: pick(0xFF101010, 0xFFFBFAF6),
          border: Border.all(color: c.onSurface, width: 2),
          boxShadow: [sh(c.onSurface, 6, 6, 0)]);
    case 'clay':
      return BoxDecoration(
          borderRadius: BorderRadius.circular(22),
          gradient: grad(dark
              ? const [Color(0xFF303030), Color(0xFF1C1C1C)]
              : const [Color(0xFFF7F5F0), Color(0xFFDFDCD5)]),
          boxShadow: [sh(k(dark ? .65 : .28), 5, 7, 14, -4)]);
    case 'neo':
      return BoxDecoration(
          borderRadius: r,
          color: pick(0xFF1C1C1C, 0xFFE6E3DC),
          border: Border.all(color: line(.08)),
          boxShadow: [
            sh(w(dark ? .05 : .9), -5, -5, 10),
            sh(k(dark ? .7 : .18), 5, 5, 12),
          ]);
    case 'maxi':
      return BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          color: pick(0xFF141414, 0xFFF7F5F0),
          border: Border.all(color: c.onSurface, width: 2),
          boxShadow: [
            sh(
                mono
                    ? (dark ? w(.28) : k(.32))
                    : c.primary.withValues(alpha: .45),
                5,
                5,
                0,
                3),
            sh(c.onSurface, 0, 0, 0, 3),
            sh(c.surface, 0, 0, 0, 2),
          ]);
    case 'skeu':
      return BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          gradient: grad(dark
              ? const [Color(0xFF3B3B3B), Color(0xFF252525), Color(0xFF1B1B1B)]
              : const [Color(0xFFFCFBF8), Color(0xFFE6E3DC), Color(0xFFD6D3CB)]),
          border: Border.all(color: dark ? Colors.black : k(.35)),
          boxShadow: [sh(k(dark ? .6 : .25), 0, 4, 8)]);
    default: // spat
      return BoxDecoration(
          borderRadius: BorderRadius.circular(radius > 30 ? 36 : 24),
          gradient: grad(dark ? [w(.20), w(.07)] : [w(.88), w(.52)]),
          border: Border.all(color: w(dark ? .16 : .95)),
          boxShadow: [sh(k(dark ? .6 : .22), 0, 18, 30, -12)]);
  }
}

/// Memoized: main.dart builds BOTH light+dark ThemeData on every
/// rebuild (language/graphics toggle, accent tap), and a fresh
/// ThemeData instance notifies every Theme dependent even when
/// nothing visual changed. ThemeData is immutable, so returning
/// the identical instance for the same inputs is safe and lets
/// dependents skip. Key includes graphics (read below for StyleX).
/// Last-4 only: cycling every accent/style must not retain 378 themes.
final _themeCache = <String, ThemeData>{};

ThemeData onairTheme(Brightness b, String accent, String style) {
  final key = '${b.name}|$accent|$style|${graphics.value}';
  final hit = _themeCache.remove(key);
  if (hit != null) {
    _themeCache[key] = hit; // LRU touch
    return hit;
  }
  final built = _buildOnairTheme(b, accent, style);
  _themeCache[key] = built;
  if (_themeCache.length > 4) _themeCache.remove(_themeCache.keys.first);
  return built;
}

ThemeData _buildOnairTheme(Brightness b, String accent, String style) {
  final dark = b == Brightness.dark;
  final tx = dark ? const Color(0xFFF3F1EA) : const Color(0xFF131313);
  // Scaffold/surface = middle tone of the navy app gradient
  // (OnairBackground), so solid pages and gradient pages match.
  final bg = dark ? OnairGlass.deepBase : OnairGlass.paleBase;
  final ac = (accents[accent] ?? accents['mono']!)[dark ? 0 : 1];
  final ink = tx.withValues(alpha: dark ? .07 : .05);
  final rim = tx.withValues(alpha: .18);
  // White on light amber (#C26F00) is only 3.77:1 — button/chip
  // labels failed AA. Luminance crossover (~0.19) picks #111 there
  // (5.0:1) and keeps white on every other light accent (>=4.65:1).
  final on = dark || ac.computeLuminance() > .19
      ? const Color(0xFF111111)
      : Colors.white;
  final solid = dark ? const Color(0xFF111111) : const Color(0xFFF7F5F0);
  // Frosted tint for sheets/dialogs/menus: content glows through
  // faintly like the old app instead of a flat solid slab. Kept
  // >=.90 alpha so text stays readable even where no real
  // BackdropFilter wraps the surface (Pick/login/PIN add one).
  final frost = dark
      ? OnairGlass.deepSolid.withValues(alpha: .92)
      : const Color(0xFFF7F5F0).withValues(alpha: .90);
  // Every container colour is set here, so no olive seed tint is left.
  final scheme = ColorScheme.fromSeed(seedColor: ac, brightness: b).copyWith(
    primary: ac,
    onPrimary: on,
    primaryContainer: ac,
    onPrimaryContainer: on,
    secondary: ac,
    onSecondary: on,
    secondaryContainer: ac,
    onSecondaryContainer: on,
    tertiary: ac,
    surface: bg,
    surfaceTint: Colors.transparent,
    surfaceContainerLowest: bg,
    surfaceContainerLow: solid,
    surfaceContainer: solid,
    surfaceContainerHigh: solid,
    surfaceContainerHighest: solid,
    onSurface: tx,
    onSurfaceVariant: dark ? const Color(0xFFA29F97) : const Color(0xFF6B6860),
    outline: rim,
    outlineVariant: rim,
  );
  Color sel(Set<WidgetState> s, Color yes, Color no) =>
      s.contains(WidgetState.selected) ? yes : no;
  final fill = WidgetStateProperty.resolveWith((s) => sel(s, ac, ink));
  final label = WidgetStateColor.resolveWith((s) => sel(s, on, tx));
  final radius = switch (style) {
    'brut' => 0.0,
    'mini' => 10.0,
    'skeu' => 12.0,
    'maxi' => 14.0,
    'neo' => 18.0,
    'clay' => 22.0,
    _ => 30.0,
  };
  final thick = style == 'brut' || style == 'maxi';
  final edge = thick ? tx : rim;
  final width = thick ? 2.0 : 1.0;
  final raised = switch (style) {
    'clay' || 'neo' || 'skeu' => 4.0,
    'brut' || 'maxi' => 2.0,
    _ => 0.0,
  };
  final OutlinedBorder pill = radius == 30
      ? const StadiumBorder()
      : RoundedRectangleBorder(borderRadius: BorderRadius.circular(radius));
  OutlineInputBorder field(Color color) => OutlineInputBorder(
      borderRadius: BorderRadius.circular(radius),
      borderSide: BorderSide(color: color, width: width));
  final button = ButtonStyle(
    shape: WidgetStatePropertyAll(pill),
    side: WidgetStatePropertyAll(BorderSide(color: edge, width: width)),
    elevation: WidgetStatePropertyAll(raised),
  );
  return ThemeData(
    useMaterial3: true,
    brightness: b,
    scaffoldBackgroundColor: bg,
    extensions: [StyleX(style, graphics.value)],
    colorScheme: scheme,
    // Explicit text colours everywhere: dialogs/search must never render
    // white-on-white (or black-on-black) from an inherited default.
    textTheme: TextTheme(
      bodyLarge: TextStyle(color: tx),
      bodyMedium: TextStyle(color: tx),
      bodySmall: TextStyle(color: tx),
      titleLarge: TextStyle(color: tx, fontWeight: FontWeight.w700),
      titleMedium: TextStyle(color: tx, fontWeight: FontWeight.w600),
      titleSmall: TextStyle(color: tx),
      labelLarge: TextStyle(color: tx),
      labelMedium: TextStyle(color: tx),
      labelSmall: TextStyle(color: tx),
    ),
    iconTheme: IconThemeData(color: tx),
    listTileTheme: ListTileThemeData(
        textColor: tx, iconColor: tx, tileColor: Colors.transparent),
    popupMenuTheme: PopupMenuThemeData(
        // Inset rows: the selected/hover highlight is a square
        // full-bleed rect and spilled past the rounded menu
        // edge (Show dropdown, Ruposh 2026-12-29). 6px menu
        // padding keeps it inside the box on every popup menu
        // (Show kind, Manga mode, JAV three-dot, enhancer).
        menuPadding: const EdgeInsets.all(6),
        // Light black glass tint (Ruposh 2026-12-29): dropdowns
        // are liquid glass now (GlassMenuButton); any stock
        // popup left in other files at least stays translucent
        // instead of a flat black slab.
        color: dark
            ? Colors.black.withValues(alpha: .55)
            : Colors.white.withValues(alpha: .72),
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(radius.clamp(0, 22).toDouble()),
            side: BorderSide(color: edge, width: width)), textStyle: TextStyle(color: tx)),
    dropdownMenuTheme: DropdownMenuThemeData(
        textStyle: TextStyle(color: tx),
        menuStyle: MenuStyle(
            padding: const WidgetStatePropertyAll(EdgeInsets.all(6)),
            backgroundColor: WidgetStatePropertyAll(dark
                ? Colors.black.withValues(alpha: .55)
                : Colors.white.withValues(alpha: .72)))),
    searchBarTheme: SearchBarThemeData(
        backgroundColor: WidgetStatePropertyAll(frost),
        textStyle: WidgetStatePropertyAll(TextStyle(color: tx)),
        hintStyle: WidgetStatePropertyAll(
            TextStyle(color: tx.withValues(alpha: .65)))),
    searchViewTheme: SearchViewThemeData(
        backgroundColor: frost,
        headerTextStyle: TextStyle(color: tx, fontSize: 17),
        headerHintStyle:
            TextStyle(color: tx.withValues(alpha: .65), fontSize: 17)),
    dialogTheme: DialogThemeData(
        backgroundColor: frost,
        surfaceTintColor: Colors.transparent,
        titleTextStyle:
            TextStyle(color: tx, fontSize: 20, fontWeight: FontWeight.w700),
        contentTextStyle: TextStyle(color: tx, fontSize: 15),
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(radius),
            side: BorderSide(color: edge, width: width))),
    appBarTheme: AppBarTheme(
        foregroundColor: tx,
        titleTextStyle:
            TextStyle(color: tx, fontSize: 20, fontWeight: FontWeight.w700),
        // Transparent: the navy app gradient shows through, no
        // solid band of a different shade above the page.
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0),
    chipTheme: ChipThemeData(
      color: fill,
      shape: pill,
      side: BorderSide(color: edge, width: width),
      showCheckmark: false,
      labelStyle: TextStyle(color: label, fontWeight: FontWeight.w600),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
        style: button.copyWith(
            backgroundColor: fill, foregroundColor: label)),
    filledButtonTheme: FilledButtonThemeData(
        style: ButtonStyle(
            shape: WidgetStatePropertyAll(pill),
            elevation: WidgetStatePropertyAll(raised))),
    outlinedButtonTheme: OutlinedButtonThemeData(
        style: button.copyWith(
            backgroundColor: WidgetStatePropertyAll(ink))),
    textButtonTheme: TextButtonThemeData(style: button),
    switchTheme: SwitchThemeData(
      trackColor: fill,
      thumbColor:
          WidgetStateProperty.resolveWith((s) => sel(s, on, tx)),
      trackOutlineColor: WidgetStatePropertyAll(rim),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: ink,
      hintStyle: TextStyle(color: tx.withValues(alpha: .65)),
      labelStyle: TextStyle(color: tx),
      floatingLabelStyle: TextStyle(color: tx),
      contentPadding:
          const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      border: field(edge),
      enabledBorder: field(edge),
      focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radius),
          borderSide: BorderSide(color: ac, width: 1.4)),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: frost,
      contentTextStyle: TextStyle(color: tx),
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radius.clamp(0, 22).toDouble()),
          side: BorderSide(color: edge, width: width)),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: frost,
      surfaceTintColor: Colors.transparent,
      showDragHandle: true,
      dragHandleColor: tx.withValues(alpha: .35),
      shape: RoundedRectangleBorder(
          borderRadius:
              BorderRadius.vertical(top: Radius.circular(radius)),
          side: BorderSide(color: edge, width: width)),
    ),
  );
}


/// Real liquid glass (Ruposh reference videos 2026-12-28/29):
/// sharp centre, rim refraction sampled INWARD — the bezel
/// compresses the backdrop directly behind this surface,
/// straight, at its own position (Ruposh phone proof
/// 2026-12-29 17:38: outward sampling + a GLES y-flip showed
/// the opposite side of the screen upside down) +
/// dispersion + one directional specular rim, via the Impeller
/// fragment shader in shaders/liquid_glass.frag. This is THE
/// glass for every surface (nav, bubble, search pills, JAV
/// Trailer/Play Now, AI/AiSlop pills, Hentai float, Manga
/// search + reader chrome, login, sheets/dialogs, player bars,
/// DramaRush buttons): fix it here, every place follows.
/// Light frost blur under the shader (Ruposh 2026-12-31):
/// nav bar + every overlapping liquid-glass search bar gets a
/// light backdrop blur so text underneath is unreadable, rim
/// bend kept on top. Fallback where
/// the shader cannot run (Skia / load failure / Lite): a small
/// blur only (never the old full fog) + the directional rim,
/// so no surface goes blank or turns to fog. Perf: ONE shader
/// pass, 3 taps, only on surfaces that already paid for a
/// backdrop filter — never per scrolling card.
class LiquidGlass extends StatefulWidget {
  const LiquidGlass({
    super.key,
    required this.child,
    this.radius = 24,
    this.sigma = 14,
    this.saturate = false,
    this.thickness,
    this.blur = 0,
  });
  final Widget child;

  /// Corner radius of the glass body (999 = pill / oval).
  final double radius;

  /// Old blur sigma for this surface; drives frost + fallback.
  final double sigma;

  /// Extra colour saturation (search pills over posters).
  /// Kept near-natural now: the old 1.22/1.45 read as neon.
  final bool saturate;

  /// Glass thickness (bezel band) in logical px. Null = sized
  /// from the surface: a nav bar is thicker glass than a small
  /// pill, a sheet thicker still — one bezel for all was wrong.
  final double? thickness;

  /// Extra backdrop blur under the glass. 0 = light default
  /// frost (nav/search overlap, Ruposh 2026-12-31); sheets and
  /// popups pass their stronger value explicitly.
  final double blur;

  static FragmentProgram? _program;
  static Future<FragmentProgram?>? _loading;

  static Future<FragmentProgram?> _load() {
    if (_program != null) return Future.value(_program);
    return _loading ??= () async {
      try {
        _program =
            await FragmentProgram.fromAsset('shaders/liquid_glass.frag');
      } catch (_) {
        _program = null; // fallback blur forever, never crash
      }
      return _program;
    }();
  }

  @override
  State<LiquidGlass> createState() => _LiquidGlassState();
}

class _LiquidGlassState extends State<LiquidGlass> {
  final _key = GlobalKey();
  FragmentShader? _shader;
  Rect? _rect; // global logical rect of the glass body
  Animation<double>? _route; // sheet/dialog slide-in

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final a = ModalRoute.of(context)?.animation;
    if (a != _route) {
      _route?.removeListener(_follow);
      _route = a?..addListener(_follow);
    }
  }

  // The glass moves with the route: re-read its position per tick.
  void _follow() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _measure();
    });
  }

  @override
  void dispose() {
    _route?.removeListener(_follow);
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    if (ImageFilter.isShaderFilterSupported) {
      LiquidGlass._load().then((program) {
        if (mounted && program != null) {
          setState(() => _shader = program.fragmentShader());
        }
      });
    }
  }

  bool _following = false;

  void _measure() {
    final box = _key.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final rect = box.localToGlobal(Offset.zero) & box.size;
    if (_rect == null ||
        (rect.left - _rect!.left).abs() > .5 ||
        (rect.top - _rect!.top).abs() > .5 ||
        (rect.width - _rect!.width).abs() > .5 ||
        (rect.height - _rect!.height).abs() > .5) {
      if (mounted) setState(() => _rect = rect);
      // The surface is moving (bubble slide, manga chrome
      // slide, search morph, sheet rise): keep measuring every
      // frame until it settles, so the refraction rides WITH
      // the glass instead of lagging at the old position. The
      // chain stops by itself once the rect is stable.
      if (!_following) {
        _following = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _following = false;
          if (mounted) _measure();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // Measure once until the rect is known; movement is followed
    // via the route animation listener. Scheduling a callback on
    // every build of every glass surface was frame churn (lag).
    if (_rect == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
    }
    final r = BorderRadius.circular(widget.radius);
    final shader = _shader;
    final rect = _rect;
    final gfx = gfxOf(context);
    final lite = gfx == 'lite';
    // Light frost, perf-scaled: High 7, Balanced 5, Lite 4 —
    // enough that underlying text cannot be read through the
    // nav/search glass, one compose pass, no per-card cost.
    // Blur at 50% of previous (Ruposh 2026-12-31: too much).
    final double frost =
        (widget.blur > 0 ? widget.blur : (lite ? 4 : (gfx == 'balanced' ? 5 : 7))) * 0.5;
    if (shader == null || rect == null || lite) {
      // Fallback is NOT the old full fog: a small blur only, so
      // the backdrop still reads through, plus the directional
      // rim light — closest glass feel without the shader.
      final soft = frost;
      return ClipRRect(
        borderRadius: r,
        child: BackdropFilter(
          key: _key,
          filter: ImageFilter.blur(sigmaX: soft, sigmaY: soft),
          child: CustomPaint(
            foregroundPainter: GlassEdge(
                widget.radius > 60 ? 999 : widget.radius,
                dark: Theme.of(context).brightness == Brightness.dark),
            child: widget.child,
          ),
        ),
      );
    }
    final dpr = MediaQuery.devicePixelRatioOf(context);
    // Thickness per surface: ~36% of the short side, bounded —
    // nav (62dp) ~22, pill (42dp) ~15, sheet ~30, bubble ~18.
    final shortSide =
        rect.width < rect.height ? rect.width : rect.height;
    // Thin bezel only: the thick band + strong bend compressed
    // the backdrop into a sharp black/blue line along the
    // bottom rim of search/Filter/Category/nav (Ruposh phone
    // proof 2026-12-31, still there after the first soften).
    final bezel = widget.thickness ??
        (shortSide * 0.22).clamp(6.0, 14.0).toDouble();
    shader
      ..setFloat(2, rect.left * dpr)
      ..setFloat(3, rect.top * dpr)
      ..setFloat(4, rect.width * dpr)
      ..setFloat(5, rect.height * dpr)
      ..setFloat(6, widget.radius * dpr)
      ..setFloat(7, bezel * dpr)
      // Displacement: strong lens bend at the rim, scaled with
      // thickness (shader caps it under the fold limit).
      ..setFloat(8, bezel * 0.05 * dpr) // near-zero bend: any real displacement + dispersion drew the black/blue bottom-rim line; frost + specular rim carry the glass now
      ..setFloat(9, 1.0); // no saturation lift: it neon-ed the rim fringe
    // Light frost underneath, shader rim bend on top: centre
    // softly blurred (underlying text unreadable), not fog.
    return ClipRRect(
      borderRadius: r,
      child: BackdropFilter(
        key: _key,
        filter: ImageFilter.compose(
            outer: ImageFilter.shader(shader),
            inner: ImageFilter.blur(sigmaX: frost, sigmaY: frost)),
        child: widget.child,
      ),
    );
  }
}

/// Frosted wrapper for ONE sheet/dialog surface: the only places
/// (with the nav bar) that pay for a real BackdropFilter, per the
/// perf rule — scrolling cards never blur. High + Liquid Glass
/// only; Balanced/Lite/other styles pass through to the theme's
/// translucent frost colour. Wrap the sheet/dialog content; the
/// clip keeps the blur inside the rounded rim.
class GlassSheet extends StatelessWidget {
  const GlassSheet(
      {super.key,
      required this.child,
      this.radius = 30,
      this.topOnly = false,
      this.blur = 28});
  final Widget child;
  final double radius;

  /// Bottom sheet: round/clip the top corners only, so no gap
  /// opens at the screen's bottom edge.
  final bool topOnly;
  final double blur;

  @override
  Widget build(BuildContext context) {
    // User style choice respected; graphics tier is NOT a gate
    // any more — LiquidGlass itself falls back to a light blur
    // + rim on Lite, instead of the sheet losing glass entirely.
    if (styleOf(context) != 'liquid') {
      return child;
    }
    // A Dialog fills the screen: clipping/rim on it drew lines at the
    // screen edges. showGlassDialog blurs the background instead.
    if (child is Dialog || child is AlertDialog) return child;
    final r = topOnly
        ? BorderRadius.vertical(top: Radius.circular(radius))
        : BorderRadius.circular(radius);
    return ClipRRect(
      borderRadius: r,
      child: LiquidGlass(
        radius: radius,
        sigma: 18,
        blur: blur,
        child: CustomPaint(
          foregroundPainter: GlassEdge(radius,
              dark: Theme.of(context).brightness == Brightness.dark),
          child: child,
        ),
      ),
    );
  }
}

/// showDialog with a glass-blurred background (no rim, no clip).
Future<T?> showGlassDialog<T>(
        {required BuildContext context, required WidgetBuilder builder}) =>
    showDialog<T>(
      context: context,
      barrierColor: Colors.black38,
      builder: (d) {
        if (styleOf(d) != 'liquid') return builder(d);
        // Light backdrop softening only — the old sigma-14 fog
        // behind every dialog is gone.
        return BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
          child: Builder(builder: builder),
        );
      },
    );

/// One row of a [GlassMenuButton] dropdown.
class GlassMenuItem<T> {
  const GlassMenuItem({required this.value, required this.child, this.enabled = true});
  final T value;
  final Widget child;
  final bool enabled;
}

/// THE dropdown button (Ruposh 2026-12-29): every dropdown in
/// the app opens THIS menu — liquid glass with a light black
/// tint kept (never a flat black slab), backdrop bending at
/// the rim, selected row highlighted INSIDE the box (inset
/// 6px, rounded, never spilling past the menu edge — the
/// Manga ALL/COLORFUL/SKETCH + Show kind bug), smooth
/// fade+scale from the button, outside tap / Back closes.
/// PopupMenuButton could not do this: its route paints an
/// opaque Material with no backdrop, so no glass was possible.
class GlassMenuButton<T> extends StatefulWidget {
  const GlassMenuButton({
    super.key,
    required this.items,
    required this.onSelected,
    this.initialValue,
    this.child,
    this.icon,
    this.tooltip,
    this.padding,
    this.onOpened,
    this.onCanceled,
  });
  final List<GlassMenuItem<T>> items;
  final ValueChanged<T> onSelected;
  final T? initialValue;
  final Widget? child;
  final Widget? icon;
  final String? tooltip;
  final EdgeInsetsGeometry? padding;
  final VoidCallback? onOpened;
  final VoidCallback? onCanceled;

  @override
  State<GlassMenuButton<T>> createState() => _GlassMenuButtonState<T>();
}

class _GlassMenuButtonState<T> extends State<GlassMenuButton<T>> {
  final _anchor = GlobalKey();
  bool _opening = false;

  Future<void> _open() async {
    if (_opening || widget.items.isEmpty) return;
    final box = _anchor.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final rect = box.localToGlobal(Offset.zero) & box.size;
    final screen = MediaQuery.sizeOf(context);
    final pad = MediaQuery.paddingOf(context);
    final rightAligned = rect.center.dx > screen.width / 2;
    // Menu width: at least the button, at most a readable card.
    final maxW = screen.width - 24;
    final width = (rect.width < 208 ? 208.0 : rect.width)
        .clamp(160.0, maxW < 160 ? 160.0 : maxW)
        .toDouble();
    final estH = widget.items.length * 48.0 + 12;
    final below = screen.height - pad.bottom - rect.bottom - 8;
    final above = rect.top - pad.top - 8;
    final dropDown = below >= estH || below >= above;
    final maxH = (dropDown ? below : above).clamp(120.0, screen.height * .7);
    var left = rightAligned ? rect.right - width : rect.left;
    left = left.clamp(12.0, screen.width - width - 12).toDouble();
    final top = dropDown ? rect.bottom + 6 : null;
    final bottom = dropDown ? null : screen.height - rect.top + 6;
    _opening = true;
    widget.onOpened?.call();
    T? picked;
    try {
      picked = await showGeneralDialog<T>(
        context: context,
        barrierDismissible: true,
        barrierLabel: 'Close menu',
        barrierColor: Colors.transparent,
        transitionDuration: const Duration(milliseconds: 190),
        pageBuilder: (dialog, _, __) {
          final dark = Theme.of(dialog).brightness == Brightness.dark;
          final tx = Theme.of(dialog).colorScheme.onSurface;
          return Stack(children: [
            Positioned(
              left: left,
              top: top,
              bottom: bottom,
              width: width,
              child: Material(
                type: MaterialType.transparency,
                child: LiquidGlass(
                  radius: 20,
                  sigma: 14,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      // Light black tint kept on black buttons
                      // (Ruposh): glass, not a black slab, and
                      // labels stay readable over bright art.
                      color: dark
                          ? Colors.black.withValues(alpha: .42)
                          : Colors.white.withValues(alpha: .55),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                          color: tx.withValues(alpha: .16)),
                    ),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxHeight: maxH),
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(6),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (final item in widget.items)
                              _row(dialog, item, tx),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ]);
        },
        transitionBuilder: (_, anim, __, child) {
          final curved = CurvedAnimation(
              parent: anim,
              curve: Curves.easeOutCubic,
              reverseCurve: Curves.easeInCubic);
          return FadeTransition(
            opacity: curved,
            child: ScaleTransition(
              scale: Tween<double>(begin: .92, end: 1).animate(curved),
              alignment: Alignment(
                  rightAligned ? 1 : -1, dropDown ? -1 : 1),
              child: child,
            ),
          );
        },
      );
    } finally {
      _opening = false;
    }
    if (!mounted) return;
    if (picked == null) {
      widget.onCanceled?.call();
    } else {
      widget.onSelected(picked);
    }
  }

  Widget _row(BuildContext dialog, GlassMenuItem<T> item, Color tx) {
    final selected =
        widget.initialValue != null && item.value == widget.initialValue;
    final row = Container(
      constraints: const BoxConstraints(minHeight: 48),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      alignment: Alignment.centerLeft,
      decoration: selected
          ? BoxDecoration(
              // Inset + rounded: the highlight lives inside the
              // menu box, it can never cross the outer edge.
              color: tx.withValues(alpha: .16),
              borderRadius: BorderRadius.circular(13),
            )
          : null,
      child: DefaultTextStyle.merge(
        style: TextStyle(
            color: tx,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w400),
        child: IconTheme.merge(
            data: IconThemeData(color: tx), child: item.child),
      ),
    );
    if (!item.enabled) return Opacity(opacity: .55, child: row);
    return InkWell(
      borderRadius: BorderRadius.circular(13),
      onTap: () => Navigator.of(dialog).pop(item.value),
      child: row,
    );
  }

  @override
  Widget build(BuildContext context) {
    Widget button;
    if (widget.child != null) {
      button = InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: _open,
        child: widget.child,
      );
    } else {
      button = IconButton(
        tooltip: widget.tooltip,
        padding: widget.padding ?? const EdgeInsets.all(8),
        constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
        icon: widget.icon ?? const Icon(Icons.more_vert),
        onPressed: _open,
      );
    }
    if (widget.tooltip != null && widget.child != null) {
      button = Tooltip(message: widget.tooltip!, child: button);
    }
    return KeyedSubtree(key: _anchor, child: button);
  }
}

/// Bottom-sheet form of the same dropdown glass (filter / sort
/// / category / source pickers): liquid glass + light black
/// tint kept, top corners rounded, drag handle drawn inside
/// the glass. Wrap the sheet content; open the sheet with
/// backgroundColor: transparent, showDragHandle: false.
class GlassMenuSheet extends StatelessWidget {
  const GlassMenuSheet(
      {super.key, required this.child, this.radius = 26, this.blur = 28});
  final Widget child;
  final double radius;
  final double blur;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final tx = Theme.of(context).colorScheme.onSurface;
    return GlassSheet(
      radius: radius,
      topOnly: true,
      blur: blur,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: dark
              ? Colors.black.withValues(alpha: .68)
              : Colors.white.withValues(alpha: .80),
          borderRadius:
              BorderRadius.vertical(top: Radius.circular(radius)),
          border: Border.all(color: tx.withValues(alpha: .14)),
        ),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const SizedBox(height: 8),
          Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: tx.withValues(alpha: .35),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          Flexible(child: child),
        ]),
      ),
    );
  }
}

/// Open a filter / sort / category / source picker as a
/// liquid-glass dropdown sheet (light black tint kept).
Future<T?> showGlassMenuSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool isScrollControlled = false,
  double blur = 28,
}) =>
    showModalBottomSheet<T>(
      context: context,
      isScrollControlled: isScrollControlled,
      backgroundColor: Colors.transparent,
      showDragHandle: false,
      builder: (c) => GlassMenuSheet(blur: blur, child: builder(c)),
    );

/// Pill button that opens a menu from the bottom, like the old app.
class Pick<T> extends StatefulWidget {
  const Pick(
      {super.key,
      required this.value,
      required this.items,
      required this.onChanged,
      this.title = ''});
  final T value;
  final Map<T, String> items;
  final ValueChanged<T> onChanged;
  final String title;

  @override
  State<Pick<T>> createState() => _PickState<T>();
}

class _PickState<T> extends State<Pick<T>> {
  bool _opening = false;

  Future<void> _open(BuildContext context) async {
    if (_opening) return; // double tap stacked two sheets
    _opening = true;
    try {
      await _openOnce(context);
    } finally {
      _opening = false;
    }
  }

  Future<void> _openOnce(BuildContext context) async {
    final value = widget.value;
    final items = widget.items;
    final title = widget.title;
    final picked = await showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      // Theme frost is translucent: without a clear sheet bg the
      // blur wrapper would double-tint. GlassSheet supplies blur+rim.
      backgroundColor: Colors.transparent,
      showDragHandle: false, // custom frost surface below
      builder: (sheet) => GlassSheet(
        radius: 30,
        topOnly: true,
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: const BorderRadius.vertical(top: Radius.circular(30)),
            color: Theme.of(sheet).brightness == Brightness.dark
                  ? Colors.black.withValues(alpha: .68)
                  : Colors.white.withValues(alpha: .80),
          ),
          child: Builder(builder: (sheet) {
        final entries = items.entries.toList(growable: false);
        // Hoisted: itemBuilder re-ran Theme.of per row per build.
        final scheme = Theme.of(sheet).colorScheme;
        return SafeArea(
          // Cap the sheet: shrinkWrap alone overflowed short/landscape
          // screens with the 9-item Style list.
          child: ConstrainedBox(
            constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(sheet).height * .7),
            child: ListView.builder(
            addAutomaticKeepAlives: false,
            shrinkWrap: true,
            physics: const BouncingScrollPhysics(),
            padding: const EdgeInsets.all(14),
            itemCount: entries.length + (title.isEmpty ? 0 : 1),
            itemBuilder: (_, i) {
              if (title.isNotEmpty && i == 0) {
                return Padding(
                    padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                    child: Text(title,
                        style: TextStyle(
                            color: scheme.onSurface,
                            fontWeight: FontWeight.w700)));
              }
              final e = entries[i - (title.isEmpty ? 0 : 1)];
              return ListTile(
                shape: const StadiumBorder(),
                selected: e.key == value,
                selectedTileColor:
                    scheme.onSurface.withValues(alpha: .09),
                title: Text(e.value),
                trailing: e.key == value ? const Icon(Icons.check) : null,
                onTap: () => Navigator.pop(sheet, e.key),
              );
            },
            ),
          ),
        );
          }),
        ),
      ),
    );
    // Sheet can outlive this Pick (route/tab torn down under it):
    // onChanged into a disposed parent setStates a dead State.
    if (mounted && picked != null && picked != value) {
      widget.onChanged(picked);
    }
  }

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: OutlinedButton(
          // No items = no sheet: an empty Pick opened a dead
          // title-only sheet that looked tappable.
          onPressed: widget.items.isEmpty ? null : () => _open(context),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Flexible(
                child: Text(widget.items[widget.value] ?? '${widget.value}',
                    maxLines: 1, overflow: TextOverflow.ellipsis)),
            const SizedBox(width: 6),
            const Icon(Icons.expand_more, size: 18),
          ]),
        ),
      );
}

/// One clean TalkBack node for a tappable poster/card: button role,
/// explicit title label, and a semantics onTap (a bare
/// GestureDetector creates none, so double-tap did nothing).
/// Child semantics are excluded so the title is announced once;
/// pass excludeChild:false only when the card contains a real
/// inner button that must stay reachable (Show hero Details).
class PosterSemantics extends StatelessWidget {
  const PosterSemantics({
    super.key,
    required this.label,
    required this.onTap,
    this.onLongPress,
    this.selected,
    this.excludeChild = true,
    required this.child,
  });
  final String label;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final bool? selected;
  final bool excludeChild;
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
        container: true,
        button: true,
        label: label.trim().isEmpty ? 'Open' : label,
        selected: selected,
        onTap: onTap,
        onLongPress: onLongPress,
        child: excludeChild ? ExcludeSemantics(child: child) : child,
      );
}

/// Liquid glass card. The light starts exactly where you touch.
/// No backdrop blur here: on a smooth background it is invisible but slow.
class Glass extends StatefulWidget {
  const Glass({
    super.key,
    required this.child,
    this.onTap,
    this.radius = 24,
    this.padding = const EdgeInsets.all(18),
    this.semanticLabel,
    this.glow = false,
  });
  final Widget child;
  final VoidCallback? onTap;

  /// Explicit TalkBack label for tappable cards whose title would
  /// otherwise merge with badges/meta text. When set, child
  /// semantics are excluded so it is announced once — do not set
  /// it on cards containing real inner buttons.
  final String? semanticLabel;

  /// Coloured depth shadow. Opt-in for hero/key surfaces only:
  /// every card paying two blurred outer shadows was scroll cost
  /// and a muddy halo the old app does not have.
  final bool glow;
  final double radius;
  final EdgeInsetsGeometry padding;

  @override
  State<Glass> createState() => _GlassState();
}

class _GlassState extends State<Glass> {
  // Press state in a notifier, not setState: setState rebuilt the
  // whole card subtree (poster, texts, badges) on every tap down/up
  // when only the scale + touch-glow change. The builder below
  // receives widget.child untouched, so it is never rebuilt by a
  // press. Same scale, glow, timing and semantics as before.
  final _pressState =
      ValueNotifier<(bool, Alignment)>((false, Alignment.center));

  void _press(TapDownDetails d) {
    final s = context.size;
    if (s == null || s.isEmpty) return;
    _pressState.value = (
      true,
      Alignment(d.localPosition.dx / s.width * 2 - 1,
          d.localPosition.dy / s.height * 2 - 1)
    );
  }

  void _release() {
    final (down, at) = _pressState.value;
    if (down) _pressState.value = (false, at);
  }

  @override
  void dispose() {
    _pressState.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final dark = c.brightness == Brightness.dark;
    final r = BorderRadius.circular(widget.radius);
    final tappable = widget.onTap != null;
    // One style lookup per build (was up to 4 Theme.of walks).
    final style = styleOf(context);
    if (style != 'liquid') {
      final card = RepaintBoundary(child: _frost(
          Container(
            decoration: styleBox(context, widget.radius),
            padding: widget.padding,
            child: widget.child,
          ),
          BorderRadius.circular(style == 'spat' ? 24 : widget.radius),
          dark,
          on: widget.glow && const ['glass', 'spat'].contains(style)));
      // Static card: no gesture arena, no AnimatedScale ticker.
      if (!tappable) return card;
      return _button((_, child) => child, card);
    }
    final gfx = gfxOf(context);
    // Static liquid card (most settings/home cards): gradient + rim
    // only. The AnimatedContainer touch-glow and AnimatedScale were
    // built for every card even when nothing could ever press it.
    if (!tappable) {
      return RepaintBoundary(
        child: _frost(
          CustomPaint(
            // Shine BEHIND the content (it used to paint over text
            // and posters); only the rim is a foreground painter.
            painter: gfx == 'high' ? GlassShine(widget.radius) : null,
            foregroundPainter: gfx == 'lite'
                ? null
                : GlassEdge(widget.radius,
                    simple: gfx == 'balanced', dark: dark),
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: r,
                gradient: OnairGlass.cardGradient(context),
              ),
              child: Padding(padding: widget.padding, child: widget.child),
            ),
          ),
          r,
          dark,
        ),
      );
    }
    // Captured before the press builder so it needs no Theme
    // lookup of its own; identical decoration to _frost's.
    final shadow = widget.glow && gfx != 'lite'
        ? OnairGlass.glowShadow(context)
        : null;
    final gradient = OnairGlass.cardGradient(context);
    return _button((press, child) {
      final (down, at) = press;
      final body = CustomPaint(
        painter: gfx == 'high' ? GlassShine(widget.radius) : null,
        // Lite draws no rim or shine; Balanced keeps the rim only.
        foregroundPainter: gfx == 'lite'
            ? null
            : GlassEdge(widget.radius,
                simple: gfx == 'balanced', dark: dark),
        child: DecoratedBox(
          decoration: BoxDecoration(borderRadius: r, gradient: gradient),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 220),
            padding: widget.padding,
            decoration: BoxDecoration(
              borderRadius: r,
              gradient: RadialGradient(center: at, radius: 1.2, colors: [
                c.primary.withValues(alpha: down ? .28 : 0),
                c.primary.withValues(alpha: 0),
              ]),
            ),
            // Inner boundary: the 220ms glow tween repaints only
            // the gradient, not the poster/text inside.
            child: RepaintBoundary(child: child),
          ),
        ),
      );
      return shadow == null
          ? body
          : DecoratedBox(
              decoration: BoxDecoration(borderRadius: r, boxShadow: shadow),
              child: body);
    }, widget.child);
  }

  /// Central TalkBack fix: every tappable Glass is a real button
  /// semantics node. Without semanticLabel the label merges from
  /// the card's text; with one, child semantics are excluded so
  /// the title is announced exactly once.
  Widget _button(
      Widget Function((bool, Alignment) press, Widget child) build,
      Widget child) {
    final Widget gesture = GestureDetector(
      onTapDown: _press,
      onTapUp: (_) => _release(),
      onTapCancel: _release,
      onTap: widget.onTap,
      child: ValueListenableBuilder<(bool, Alignment)>(
        valueListenable: _pressState,
        // Passed through untouched: a press never rebuilds it.
        child: child,
        builder: (_, press, child) => AnimatedScale(
          scale: press.$1 ? 0.97 : 1,
          duration: const Duration(milliseconds: 140),
          curve: Curves.easeOut,
          // Raster-cache the card: the press scale then transforms a
          // cached layer instead of repainting gradient+rim+child
          // (incl. poster) on every animation frame.
          child: RepaintBoundary(child: build(press, child!)),
        ),
      ),
    );
    // An empty label must not exclude the child text and announce
    // nothing: treat it like no label (merge from the card).
    final String? label =
        (widget.semanticLabel?.trim().isEmpty ?? true)
            ? null
            : widget.semanticLabel;
    return Semantics(
      button: true,
      label: label,
      onTap: widget.onTap,
      child: label == null ? gesture : ExcludeSemantics(child: gesture),
    );
  }

  /// No BackdropFilter per card: dozens of live blurs while scrolling was
  /// the lag. The gradient + GlassEdge rim already read as liquid glass on
  /// the smooth background. Only the floating nav bar keeps a real blur,
  /// and only on High graphics. Balanced/Lite get a flat card.
  Widget _frost(Widget body, BorderRadius r, bool dark, {bool? on}) {
    // Shadow only where the caller asked for glow (hero surfaces);
    // Balanced keeps it at half blur via glowShadow, Lite none.
    if (!(on ?? widget.glow) || gfxOf(context) == 'lite') return body;
    return DecoratedBox(
      decoration: BoxDecoration(
          borderRadius: r, boxShadow: OnairGlass.glowShadow(context)),
      child: body,
    );
  }
}

/// Diagonal light streak across the glass body. Painted BEHIND
/// the card content so it never washes over text or posters.
class GlassShine extends CustomPainter {
  const GlassShine(this.radius);
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(radius)),
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color(0x0DFFFFFF),
            Color(0x00FFFFFF),
            Color(0x0AFFFFFF),
            Color(0x00FFFFFF),
          ],
          stops: [0, .38, .55, .72],
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(GlassShine old) => old.radius != radius;
}

/// Bright rim + bottom refraction, like the old app: white-hot top
/// edge, violet/blue light pooling at the bottom. Light mode gets
/// a darker rim (the white rim vanished on the pale background).
class GlassEdge extends CustomPainter {
  const GlassEdge(this.radius, {this.simple = false, this.dark = true});
  final double radius;
  final bool simple; // Balanced: main rim only, no inner stroke
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final r = Radius.circular(radius > 60 ? size.shortestSide / 2 : radius);
    // Directional rim light: bright at the top-left where the
    // light hits, fading to almost nothing bottom-right — the
    // asymmetry is what reads as round glass. The old even
    // grey border + painted cyan/magenta hairlines are gone;
    // colour split now comes only from real dispersion in the
    // shader, so this painter is just light, never fake fringe.
    canvas.drawRRect(
        RRect.fromRectAndRadius(rect.deflate(.7), r),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.1
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: dark
                ? const [
                    Color(0xCCFFFFFF),
                    Color(0x33FFFFFF),
                    Color(0x0DFFFFFF),
                    Color(0x26FFFFFF),
                  ]
                : const [
                    Color(0xFFFFFFFF),
                    Color(0x66FFFFFF),
                    Color(0x1AFFFFFF),
                    Color(0x40FFFFFF),
                  ],
            stops: const [0, .35, .75, 1],
          ).createShader(rect));
    if (simple) return;
    // Soft inner glow just inside the lit (top-left) rim,
    // fading out toward the bottom — no colour, just light.
    canvas.drawRRect(
        RRect.fromRectAndRadius(rect.deflate(2.0), r),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: dark
                ? const [Color(0x40FFFFFF), Color(0x00FFFFFF)]
                : const [Color(0x59FFFFFF), Color(0x00FFFFFF)],
            stops: const [0, .55],
          ).createShader(rect));
  }

  bool shouldRepaint(GlassEdge old) =>
      old.radius != radius || old.simple != simple || old.dark != dark;
}

/// Old-app logo marquee (.st-mq / adStrip): an endlessly looping
/// horizontal row. [direction] 1 = content moves right-to-left
/// (scroll offset grows), -1 = left-to-right, exactly like the old
/// data-d values. [speed] is px/second (old data-v: 22/24/26).
/// Items are duplicated once and the offset wraps by one set width,
/// so the loop never jumps. Touching the row pauses it briefly
/// (old hold), then it resumes; manual scroll still works.
class MarqueeRow extends StatefulWidget {
  const MarqueeRow({
    super.key,
    required this.itemCount,
    required this.itemWidth,
    required this.height,
    required this.itemBuilder,
    this.direction = 1,
    this.speed = 24,
    this.padding = const EdgeInsets.symmetric(horizontal: 10),
  });

  final int itemCount;

  /// Full slot width per item, including its trailing gap.
  final double itemWidth;
  final double height;
  final Widget Function(BuildContext context, int index) itemBuilder;
  final int direction;
  final double speed;
  final EdgeInsets padding;

  @override
  State<MarqueeRow> createState() => _MarqueeRowState();
}

class _MarqueeRowState extends State<MarqueeRow>
    with SingleTickerProviderStateMixin {
  final ScrollController _ctl = ScrollController();
  late final AnimationController _anim;
  Duration _last = Duration.zero;
  DateTime _holdUntil = DateTime.fromMillisecondsSinceEpoch(0);
  bool _seeded = false;
  // Covered by a pushed page/dialog: the row is still "onscreen"
  // geometrically, so the dy check below never paused it and it
  // kept jumpTo-ing (layout+paint) under every detail page.
  // Read in build (proper dependency), checked in _tick.
  bool _covered = false;
  bool _onscreen = true;
  int _frame = 0;

  double get _setWidth => widget.itemCount * widget.itemWidth;

  @override
  void initState() {
    super.initState();
    _anim = AnimationController(
        vsync: this, duration: const Duration(days: 1))
      ..addListener(_tick);
    if (widget.itemCount > 0) _anim.forward();
  }

  @override
  void didUpdateWidget(MarqueeRow old) {
    super.didUpdateWidget(old);
    // Empty row: no ticker at all (it ticked forever doing
    // nothing). Filled again: resume from the same offset.
    if (widget.itemCount == 0) {
      _anim.stop();
    } else if (!_anim.isAnimating) {
      _last = _anim.lastElapsedDuration ?? Duration.zero;
      _anim.forward();
    }
  }

  void _tick() {
    if (!_ctl.hasClients || widget.itemCount == 0) return;
    if (_covered) {
      // Covered, or the user is scrolling a vertical list: stand
      // still instead of jumpTo-ing under their scroll.
      _last = _anim.lastElapsedDuration ?? _last;
      return;
    }
    // Offscreen marquee (scrolled past / below the fold) must not
    // jumpTo every frame: two Show platform rows plus studio rows
    // elsewhere kept layout+paint scheduling alive while the user
    // was reading rows far below. Position resumes on return
    // because _last still advances below. The geometry check
    // (localToGlobal walk + MediaQuery) runs every 12th tick, not
    // every frame: at 120Hz that is a 100ms pause/resume lag at
    // the fold edge, invisible at marquee speed.
    if (++_frame % 12 == 1) {
      final box = context.findRenderObject();
      if (box is RenderBox && box.hasSize) {
        final dy = box.localToGlobal(Offset.zero).dy;
        final screenH = MediaQuery.sizeOf(context).height;
        _onscreen = dy <= screenH && dy + box.size.height >= 0;
      }
    }
    if (!_onscreen) {
      _last = _anim.lastElapsedDuration ?? _last;
      return;
    }
    final Duration now = _anim.lastElapsedDuration ?? Duration.zero;
    // 30Hz cap: at 120Hz the row moved 0.2px/frame but paid a
    // layout+paint every vsync. Skipping without advancing _last
    // accumulates dt, so speed is identical in ~0.8px steps.
    if ((now - _last).inMilliseconds < 33 && _seeded) return;
    final double dt =
        (now - _last).inMicroseconds / Duration.microsecondsPerSecond;
    _last = now;
    if (dt <= 0 || dt > 0.25) return;
    if (DateTime.now().isBefore(_holdUntil)) return;
    final double set = _setWidth;
    if (set <= 0) return;
    double pos = _ctl.offset;
    if (!_seeded) {
      // Start mid-set like old adStrip so both directions have
      // duplicated content on either side from the first frame.
      pos = set / 2;
      _seeded = true;
    }
    pos += widget.direction * widget.speed * dt;
    if (pos >= set) pos -= set;
    if (pos < 0) pos += set;
    _ctl.jumpTo(pos);
  }

  @override
  void dispose() {
    _anim.dispose();
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _covered = !(ModalRoute.of(context)?.isCurrent ?? true);
    if (widget.itemCount == 0) return SizedBox(height: widget.height);
    // Own repaint layer: the row moves every frame; without this the
    // whole page behind it (banner, rows, cards) repainted each frame.
    return RepaintBoundary(
        child: SizedBox(
      height: widget.height,
      child: NotificationListener<ScrollNotification>(
        onNotification: (ScrollNotification n) {
          // User drag pauses the marquee, old-app hold behaviour.
          if (n is ScrollStartNotification && n.dragDetails != null) {
            _holdUntil =
                DateTime.now().add(const Duration(milliseconds: 2500));
          }
          return false;
        },
        child: ListView.builder(
          controller: _ctl,
          scrollDirection: Axis.horizontal,
          padding: widget.padding,
          itemCount: widget.itemCount * 2,
          // Every slot is exactly itemWidth (SizedBox below):
          // fixed extent makes the per-frame jumpTo layout O(1)
          // instead of measuring children to find the offset.
          itemExtent: widget.itemWidth,
          // Pre-build a few slots ahead of the per-frame jumpTo so
          // logo tiles are not built+decoded on the frame they
          // slide in; manual RepaintBoundary below, so the list's
          // own boundaries/keep-alives are pure overhead.
          cacheExtent: widget.itemWidth * 4,
          addAutomaticKeepAlives: false,
          addRepaintBoundaries: false,
          itemBuilder: (BuildContext c, int i) => RepaintBoundary(
            child: SizedBox(
              width: widget.itemWidth,
              child: widget.itemBuilder(c, i % widget.itemCount),
            ),
          ),
        ),
      ),
    ));
  }
}
