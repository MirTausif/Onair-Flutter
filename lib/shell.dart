import 'i18n.dart';
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart'
    show SpringDescription, SpringSimulation, Tolerance;
import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:flutter/services.dart';
import 'adult.dart' show AdultGate, adultSettingsBuilder, showAdultPinDialog;
import 'ai_slop.dart';
import 'bridge.dart';
import 'cast.dart';
import 'community.dart';
import 'data.dart' show library, loadLibrary;
import 'drama_rush.dart' show DramaRushSection;
import 'gaming.dart';
import 'home.dart';
import 'icons.dart';
import 'live.dart';
import 'manga.dart' show MangaScreen;
import 'music.dart' show MusicScreen, registerMusicMenuHooks;
import 'music_player.dart' show MusicMiniPlayer;
import 'nav_logos.dart' show animeNavLogoPng, dramaRushLogoPng;
import 'playlists.dart' show chooseGuest;
import 'settings.dart';
import 'net_image.dart' show DiskImage;
import 'show.dart';
import 'show_fetch.dart' show ShowCatalogue;
import 'sports.dart';
import 'theme.dart';

// ── Mono ink (Ruposh: black/white/grey only, no beige) ──
// The theme's onSurface/onSurfaceVariant/surface are warm beige in
// mono (F3F1EA / A29F97 / 6B6860). Shell text/icons/nav base paint
// through these instead: mono = pure white / #131313 + pure greys,
// colour themes keep the theme tokens unchanged.
bool _shellMono(ColorScheme c) =>
    c.primary == accents['mono']![c.brightness == Brightness.dark ? 0 : 1];

Color _shellFg(ColorScheme c) => _shellMono(c)
    ? (c.brightness == Brightness.dark
        ? Colors.white
        : const Color(0xFF131313))
    : c.onSurface;

Color _shellFgDim(ColorScheme c) => _shellMono(c)
    ? (c.brightness == Brightness.dark
        ? const Color(0xFFABABAB)
        : const Color(0xFF5F5F5F))
    : c.onSurfaceVariant;

/// Nav-bar base surface, neutral in mono.
Color _shellSurface(ColorScheme c) => _shellMono(c)
    ? (c.brightness == Brightness.dark
        ? const Color(0xFF161616)
        : Colors.white)
    : c.surface;

/// Ink on a solid accent tab, neutral in mono.
Color _shellOnAccent(ColorScheme c) => _shellMono(c)
    ? (c.brightness == Brightness.dark
        ? const Color(0xFF131313)
        : Colors.white)
    : _shellViolet(c)
        ? Colors.white
        : c.onPrimary;

/// Theme accent readable on the white Google pill: the accent's
/// light-mode (darker) variant, whichever brightness is active —
/// dark-mode primaries are pastel and wash out on white. Mono
/// resolves to #131313 (B/W) in both modes; no brand blue.
Color _shellAccentOnWhite(ColorScheme c) {
  for (final pair in accents.values) {
    if (c.primary == pair[0] || c.primary == pair[1]) return pair[1];
  }
  return c.primary;
}

bool _shellViolet(ColorScheme c) =>
    c.primary == accents['violet']![c.brightness == Brightness.dark ? 0 : 1];

/// The one accent Shell paints with (Ruposh theme rule): vivid
/// purple in the violet theme, the theme primary in other colour
/// themes, neutral black/white in mono. The shared
/// onairAccentGradient was violet-to-blue in EVERY theme, so
/// Shell gradients/glows derive locally from this hue only.
Color _shellAccent(ColorScheme c) => _shellMono(c)
    ? _shellFg(c)
    : _shellViolet(c)
        ? const Color(0xFF7C3AED)
        : c.primary;

Color _shellShade(ColorScheme c, double lightness, [double? saturation]) {
  final hsl = HSLColor.fromColor(_shellAccent(c));
  return hsl
      .withSaturation(_shellMono(c) ? 0 : (saturation ?? hsl.saturation))
      .withLightness(lightness.clamp(0.0, 1.0))
      .toColor();
}

/// Dialog/card base: accent hue near-black/near-white, pure
/// neutral grey in mono (never the warm beige surface tokens).
Color _shellBase(ColorScheme c, double lightness) =>
    _shellShade(c, lightness, _shellMono(c) ? 0 : .32);

/// Theme gradient: mono B/W, violet purple family, other themes
/// their own accent hue at varied lightness (never hue-shifted).
LinearGradient _shellGradient(ColorScheme c) {
  final dark = c.brightness == Brightness.dark;
  if (_shellMono(c)) {
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: dark
          ? const [Color(0xFFF5F5F5), Color(0xFFCFCFCF)]
          : const [Color(0xFF2A2A2A), Color(0xFF131313)],
    );
  }
  if (_shellViolet(c)) {
    return const LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [Color(0xFF8B5CF6), Color(0xFF6D28D9)],
    );
  }
  final hsl = HSLColor.fromColor(c.primary);
  return LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [
      _shellShade(c, hsl.lightness + .06),
      _shellShade(c, hsl.lightness - .10),
    ],
  );
}

/// Ink on the theme gradient / solid accent. Violet's vivid
/// purple takes white (the pastel primary's onPrimary is
/// near-black); mono inverts B/W; other themes keep onPrimary.
Color _shellOnGradient(ColorScheme c) => _shellViolet(c)
    ? Colors.white
    : _shellMono(c)
        ? (c.brightness == Brightness.dark
            ? const Color(0xFF131313)
            : Colors.white)
        : c.onPrimary;

/// Local replacement for OnairGlass.glowShadow, whose colour
/// came from the raw primary (beige in mono).
List<BoxShadow> _shellGlowShadow(ColorScheme c) => [
      BoxShadow(
          color: _shellAccent(c)
              .withValues(alpha: c.brightness == Brightness.dark ? .38 : .26),
          blurRadius: 24,
          offset: const Offset(0, 8),
          blurStyle: BlurStyle.outer),
    ];

/// Full theme override for dialogs / external glass surfaces:
/// every inherited token (primary, surface family, selection,
/// buttons, spinner, tooltip, splash) resolves to the accent
/// hue or neutral B/W in mono, so nothing beige leaks in.
ThemeData _shellThemeData(BuildContext context) {
  final theme = Theme.of(context);
  final c = theme.colorScheme;
  final dark = c.brightness == Brightness.dark;
  final accent = _shellAccent(c);
  final onAccent = _shellOnGradient(c);
  final base = _shellBase(c, dark ? .10 : .99);
  final fg = _shellFg(c);
  final fgDim = _shellFgDim(c);
  return theme.copyWith(
    colorScheme: c.copyWith(
      primary: accent,
      onPrimary: onAccent,
      primaryContainer: _shellBase(c, dark ? .18 : .92),
      onPrimaryContainer: fg,
      secondary: accent,
      onSecondary: onAccent,
      secondaryContainer: _shellBase(c, dark ? .18 : .92),
      onSecondaryContainer: fg,
      tertiary: accent,
      onTertiary: onAccent,
      tertiaryContainer: _shellBase(c, dark ? .18 : .92),
      onTertiaryContainer: fg,
      error: accent,
      onError: onAccent,
      errorContainer: _shellBase(c, dark ? .18 : .92),
      onErrorContainer: fg,
      surface: base,
      onSurface: fg,
      onSurfaceVariant: fgDim,
      surfaceDim: _shellBase(c, dark ? .06 : .94),
      surfaceBright: _shellBase(c, dark ? .14 : 1),
      surfaceContainerLowest: _shellBase(c, dark ? .05 : 1),
      surfaceContainerLow: _shellBase(c, dark ? .08 : .97),
      surfaceContainer: base,
      surfaceContainerHigh: _shellBase(c, dark ? .13 : .95),
      surfaceContainerHighest: _shellBase(c, dark ? .16 : .92),
      outline: fg.withValues(alpha: .28),
      outlineVariant: fg.withValues(alpha: .16),
      inverseSurface: fg,
      onInverseSurface: base,
      inversePrimary: onAccent,
      shadow: Colors.black,
      scrim: Colors.black,
      surfaceTint: Colors.transparent,
    ),
    splashColor: accent.withValues(alpha: .14),
    highlightColor: accent.withValues(alpha: .08),
    hoverColor: accent.withValues(alpha: .06),
    focusColor: accent.withValues(alpha: .10),
    dividerColor: fg.withValues(alpha: .12),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: accent),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: accent,
      selectionColor: accent.withValues(alpha: .35),
      selectionHandleColor: accent,
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
          color: _shellBase(c, dark ? .16 : .92),
          borderRadius: BorderRadius.circular(8)),
      textStyle: TextStyle(color: fg, fontSize: 12),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: accent,
      contentTextStyle: TextStyle(color: onAccent),
      actionTextColor: onAccent,
      closeIconColor: onAccent,
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
          foregroundColor: accent,
          overlayColor: accent.withValues(alpha: .12)),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
          backgroundColor: accent, foregroundColor: onAccent),
    ),
    iconTheme: IconThemeData(color: fg),
    inputDecorationTheme: InputDecorationTheme(
      hintStyle: TextStyle(color: fgDim),
      labelStyle: TextStyle(color: fgDim),
      counterStyle: TextStyle(color: fgDim),
      helperStyle: TextStyle(color: fgDim),
      errorStyle: TextStyle(color: accent),
      prefixIconColor: fgDim,
      suffixIconColor: fgDim,
    ),
  );
}

/// Inherited-token guard that keeps the colour scheme itself
/// (mono/violet detection reads c.primary): selection, splash,
/// tooltip, spinner and snackbar tokens only.
ThemeData _shellInheritedTheme(BuildContext context) {
  final theme = Theme.of(context);
  final c = theme.colorScheme;
  final dark = c.brightness == Brightness.dark;
  final accent = _shellAccent(c);
  return theme.copyWith(
    splashColor: accent.withValues(alpha: .14),
    highlightColor: accent.withValues(alpha: .08),
    hoverColor: accent.withValues(alpha: .06),
    focusColor: accent.withValues(alpha: .10),
    dividerColor: _shellFg(c).withValues(alpha: .12),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: accent),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: accent,
      selectionColor: accent.withValues(alpha: .35),
      selectionHandleColor: accent,
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
          color: _shellBase(c, dark ? .16 : .92),
          borderRadius: BorderRadius.circular(8)),
      textStyle: TextStyle(color: _shellFg(c), fontSize: 12),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: accent,
      contentTextStyle: TextStyle(color: _shellOnGradient(c)),
      actionTextColor: _shellOnGradient(c),
      closeIconColor: _shellOnGradient(c),
    ),
  );
}

/// AlertDialog with explicit themed bg/fg/buttons: the stock
/// dialog inherited warm beige surface/onSurface/primary in
/// mono. Buttons resolve inside the override theme.
Widget _shellAlertDialog(
  BuildContext context, {
  Widget? title,
  Widget? content,
  List<Widget> actions = const [],
}) {
  final c = Theme.of(context).colorScheme;
  final dark = c.brightness == Brightness.dark;
  return Theme(
    data: _shellThemeData(context),
    child: AlertDialog(
      backgroundColor: _shellBase(c, dark ? .10 : .99),
      surfaceTintColor: Colors.transparent,
      shadowColor: Colors.black.withValues(alpha: .35),
      iconColor: _shellAccent(c),
      titleTextStyle: TextStyle(
          color: _shellFg(c), fontSize: 20, fontWeight: FontWeight.w700),
      contentTextStyle:
          TextStyle(color: _shellFg(c), fontSize: 15, height: 1.4),
      title: title,
      content: content,
      actions: actions,
    ),
  );
}

/// First-launch login, like the old app: big Onair, Continue with
/// Google (white pill), Continue as guest, guest note. Google runs
/// the real native sign-in (bridge signInWithGoogle); success flips
/// authMode to 'google'. Only not-configured / failed shows a
/// dialog, cancelled shows nothing — never a fake login. Guest
/// enters (native session signed out) and the choice is remembered
/// (authMode pref, playlists.dart); Settings > Profile can sign
/// out / switch back to this screen.
class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});
  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  bool _signingIn = false;

  Future<void> _google() async {
    if (_signingIn) return;
    setState(() => _signingIn = true);
    final String code = await signInWithGoogle();
    if (!mounted) return;
    setState(() => _signingIn = false);
    if (code == 'ok' || code == 'cancelled') return;
    await showGlassDialog<void>(
      context: context,
      builder: (d) => Theme(
          data: _shellThemeData(d),
          child: GlassSheet(
              child: _shellAlertDialog(d,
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
              ))),
    );
  }

  Future<void> _guest() async {
    if (_signingIn) return;
    setState(() => _signingIn = true);
    await chooseGuest();
    if (mounted) setState(() => _signingIn = false);
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final p = MediaQuery.paddingOf(context);
    // No background of its own: the root navy gradient shows.
    return Scaffold(
      body: SafeArea(
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            padding: EdgeInsets.fromLTRB(24, p.top + 48, 24, 32),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 24),
                Semantics(
                  label: 'Onair',
                  child: CustomPaint(
                    size: const Size(220, 62),
                    painter: _LoginBrand(_shellGradient(c)),
                  ),
                ),
                const SizedBox(height: 16),
                Text(tr('Welcome to Onair'),
                    style: TextStyle(
                        fontSize: 26,
                        fontWeight: FontWeight.w800,
                        color: _shellFg(c))),
                const SizedBox(height: 8),
                Text(
                    tr('Live TV, movies, series and much more — '
                        'all in one app.'),
                    style: TextStyle(color: _shellFgDim(c))),
                const SizedBox(height: 40),
                // Continue with Google: white pill like the old app.
                Semantics(
                  button: true,
                  label: tr('Continue with Google'),
                  onTap: _signingIn ? null : _google,
                  child: GestureDetector(
                    onTap: _signingIn ? null : _google,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 20, vertical: 16),
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [Colors.white, Color(0xFFF2F2F2)]),
                        borderRadius: BorderRadius.circular(28),
                        border: Border.all(color: Colors.white70, width: 1.2),
                        boxShadow: gfxOf(context) == 'lite'
                            ? const []
                            : [
                                BoxShadow(
                                    color: Colors.white.withValues(alpha: .16),
                                    blurRadius: 22,
                                    offset: const Offset(0, 4),
                                    blurStyle: BlurStyle.outer),
                              ],
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text('G',
                              style: TextStyle(
                                  fontSize: 20,
                                  fontWeight: FontWeight.w900,
                                  // Theme accent only (Ruposh strict
                                  // rule, no brand-blue exception);
                                  // mono = #131313 on the white pill.
                                  color: _shellAccentOnWhite(c))),
                          const SizedBox(width: 12),
                          Flexible(
                            child: Text(tr(_signingIn ? 'Signing in…' : 'Continue with Google'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                    color: Color(0xFF1F1F1F))),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                Semantics(
                  button: true,
                  label: tr('Continue as guest'),
                  onTap: _signingIn ? null : _guest,
                  child: GestureDetector(
                    onTap: _signingIn ? null : _guest,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 20, vertical: 16),
                      decoration: BoxDecoration(
                        gradient: _shellGradient(c),
                        borderRadius: BorderRadius.circular(28),
                        border: Border.all(color: Colors.white38),
                        boxShadow: _shellGlowShadow(c),
                      ),
                      child: Text(tr('Continue as guest'),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w800,
                              color: _shellOnGradient(c))),
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                Text(
                    tr('Guests can watch everything. '
                        'Community chat needs sign-in.'),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: 13, color: _shellFgDim(c))),
              ],
            ),
          ),
        ),
    );
  }
}

final _loginBrand = brandPath();

class _LoginBrand extends CustomPainter {
  const _LoginBrand(this.gradient);
  final LinearGradient gradient;
  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 464.1);
    final paint = Paint()
      ..shader = gradient.createShader(
          Rect.fromLTWH(0, 0, 464.1, size.height * 464.1 / size.width));
    canvas.drawPath(_loginBrand, paint);
  }

  @override
  bool shouldRepaint(_LoginBrand old) => old.gradient != gradient;
}

class Shell extends StatefulWidget {
  const Shell({
    super.key,
    required this.mode,
    required this.accent,
    required this.style,
    required this.onStyle,
    required this.onMode,
    required this.onAccent,
    this.adultPage,
    this.mangaPage,
  });
  final ThemeMode mode;
  // Coordinator may inject the real Adult/Manga pages; until then the
  // built-in 18+ gate + placeholder below is shown. No import needed here.
  final WidgetBuilder? adultPage;
  final WidgetBuilder? mangaPage;
  final String accent;
  final String style;
  final ValueChanged<String> onStyle;
  final ValueChanged<ThemeMode> onMode;
  final ValueChanged<String> onAccent;

  @override
  State<Shell> createState() => _ShellState();
}

/// Tab order (home.dart relies on these). Categories is NOT in
/// the bottom nav (its sections are already reachable from the
/// other buttons); YouTube was never in the nav either (opens
/// from Home). 5 visible, then scroll: 0 Home, 1 Live TV, 2 Show,
/// 3 Anime, 4 DramaRush, 5 Sports, 6 Gaming Arena, then
/// 7 Settings, 8 Community, 9 Cast, 10 Adult, 11 Manga,
/// 12 Ai Slop (last). Anime + DramaRush left the Show chips for
/// their own tabs (Ruposh 2026-12-28); layout pass comes later.

/// Floating nav footprint above the system bottom inset:
/// 54 bar + 8 bottom margin (see _NavBar). extendBody lets
/// pages scroll under the bar, so the shell adds this to the
/// body's bottom MediaQuery padding: every page that pads by
/// MediaQuery.padding.bottom (Show pad.bottom + 16) can then
/// scroll its last row fully clear of the bar. Before this,
/// Show's last section (Platforms logos) sat under the nav
/// with no way to scroll it out (problems 3/37/87).
const _navClearance = 62.0;

/// Community (tab 8) is a full-screen chat (Ruposh): tapping it
/// slides/fades the bottom nav away and the body's bottom
/// clearance animates 62 -> 0, so the composer sits on the
/// system inset alone. System Back returns to the previous tab
/// (existing _backStep / tab history) and the nav slides back.
/// The tween target follows _navIndex (the tap target, set at
/// transition start), not `tab` (which swaps at the slide
/// midpoint): the nav is already leaving as Community slides
/// in, and already returning as it slides out, so neither page
/// jumps. Only Community's own MediaQuery padding animates;
/// every other tab keeps the constant _navClearance, so no
/// heavy hidden page rebuilds per animation frame.
const _communityTab = 8;

/// Music mini-player clearance on Community: it must float
/// above the composer (~68 tall) once the nav is gone, so its
/// target is 76 (composer + 8 gap), not 0. Derived from the
/// same clearance tween (62 -> 76 as clearance goes 62 -> 0),
/// so nav, composer and mini-player move in sync.
const _communityMiniClearance = 76.0;

const _navHideDuration = Duration(milliseconds: 280);

class _ShellState extends State<Shell>
    with SingleTickerProviderStateMixin {
  int tab = 0;
  // Nav highlight target: moves at transition start so the liquid
  // bubble springs in sync; the page itself swaps at the fade
  // midpoint. Equals tab whenever no transition is running.
  int _navIndex = 0;
  int? _pendingTab;
  // How the in-flight transition started: a tap (recorded in
  // history) vs Back itself (record: false). Back DURING the
  // ~220ms transition must never be swallowed: tap-initiated =
  // cancel back to the source tab; back-initiated = land on the
  // previous tab at once. (Entering Community from Home used to
  // eat the press: history top == still-current tab was
  // discarded, then tab == 0 returned false while Community
  // landed anyway with the nav hidden.)
  bool _pendingRecorded = false;
  int _tabDir = 1; // +1 = moving right in display order
  late final AnimationController _tabAnim = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 220))
    ..addListener(_tabAnimTick);
  // Left/right swipe tab switching OFF (Ruposh 2026-12-31:
  // disturbing; rebuild later only if he asks). Bottom-nav tap,
  // bubble animation, vertical scroll, carousels and player
  // gestures are untouched. Flip to true to restore the swipe.
  static const bool _tabSwipeEnabled = false;
  // Raw-pointer swipe tracking (Listener, not a GestureDetector,
  // so it never enters the gesture arena against inner
  // scrollables/carousels — they keep working untouched).
  int? _swipePointer;
  Offset _swipeStart = Offset.zero;
  DateTime? _swipeAt;
  bool _innerHScroll = false;
  double _innerHDelta = 0;
  final visited = <int>{0};
  // Initializing (Ruposh 2026-12-30): first install / cache-version
  // bump only. Bump _initCacheVersion when a release needs the
  // essential cache rebuilt; never shown again once it matches.
  static const _initCacheVersion = '1';
  bool _initializing = false;
  bool _initChecked = false;
  double _initProgress = 0;
  String _initLine = 'Initializing\u2026';
  bool _userMoved = false;
  // Tab back stack (problem 66): Back at the shell root returns to
  // the exact previous tab (its IndexedStack state — Adult/JAV hub
  // scroll, Show query — untouched), not always Home. Home was the
  // old hardcoded target, so Adult list -> Back -> Home lost the
  // user's place and forced an adult search from Show instead.
  final List<int> _tabHistory = <int>[];

  @override
  void initState() {
    super.initState();
    // Tab-root back arrows (Adult hub as the Adult tab) share the
    // system-Back step instead of a dead maybePop (problem 66).
    shellBackRequest = _backStep;
    registerMusicMenuHooks(); // Part 7 song-menu navigation
    _maybeInitialize();
    // JAV hub gear exits to main Settings (old jvsetGo); adult.dart
    // cannot import settings.dart (circular), so inject the builder.
    // Closure reads current widget.* at tap time, always live props.
    adultSettingsBuilder = (_) => SettingsScreen(
        mode: widget.mode,
        accent: widget.accent,
        style: widget.style,
        onStyle: widget.onStyle,
        onMode: widget.onMode,
        onAccent: widget.onAccent);
    // Process-death restore: reopen on the tab the user left. A tap
    // before the pref lands wins over the restore. Adult/Manga
    // (10/11) and Ai Slop (12) are never restored: with the gate ON
    // and no PIN, _GatedPage would open straight into Adult on a
    // cold start — those tabs are entered by tap only, gate/PIN
    // asked as usual (Ai Slop keeps its old never-restore rule).
    // Saved format '3:<tab>' is current (Anime/DramaRush tabs,
    // 2026-12-28). '2:<tab>' is the previous numbering (3 Sports,
    // 4 Gaming, 5 Settings, 6 Community, 7 Cast, 8 Adult, 9 Manga,
    // 10 Ai Slop): shift 3..7 up by two, drop gated 8/9 and
    // Ai Slop 10. A bare number is older still (7 Categories,
    // 8 Cast, 9 Adult, 10 Manga): first apply that era's mapping
    // (Cast 8->7, Categories 7 dropped, gated 9/10 dropped), then
    // the same shift — a stale value must never land on a gated
    // tab under its new meaning.
    getPref('shellTab').then((v) {
      final String raw = v ?? '';
      final bool current = raw.startsWith('3:');
      final bool prev = raw.startsWith('2:');
      int? saved;
      if (current) {
        saved = int.tryParse(raw.substring(2));
      } else {
        int? old = int.tryParse(prev ? raw.substring(2) : raw);
        if (!prev && old != null) {
          old = old <= 6 ? old : (old == 8 ? 7 : null);
        }
        saved = switch (old) {
          0 || 1 || 2 => old,
          3 => 5,
          4 => 6,
          5 => 7,
          6 => 8,
          7 => 9,
          _ => null, // gated / Ai Slop / unknown: never restored
        };
      }
      if (!mounted || _userMoved || saved == null) return;
      if (saved < 0 || saved > 9 || saved == tab) return; // 10/11 gated, 12 Ai Slop
      final int target = saved;
      setState(() {
        tab = target;
        _navIndex = target;
        _keepAlive(target);
      });
    }).catchError((Object e) { if (kDebugMode) debugPrint('Tab pref: $e'); return null; });
    // FPS meter pref must apply at startup, not only after Settings
    // has been opened once.
    // A toggle flipped in Settings before this read lands wins
    // over the restore (it used to snap back).
    final fpsBefore = fpsMeterOn.value;
    refreshAdminVerified().then((_) {
      if (!adminVerified.value) {
        fpsMeterOn.value = false;
        return;
      }
      getPref('fpsMeter').then((v) {
        if (fpsMeterOn.value == fpsBefore) fpsMeterOn.value = v == '1';
      });
    })
        .catchError((Object e) { if (kDebugMode) debugPrint('FPS pref: $e'); });
  }

  Future<void> _maybeInitialize() async {
    try {
      final v = await getPref('initCacheVersion');
      if (v == _initCacheVersion) {
        if (mounted) setState(() => _initChecked = true);
        return;
      }
    } catch (_) {
      if (mounted) setState(() => _initChecked = true);
      return; // pref unreadable: never trap the user on this page
    }
    if (!mounted) return;
    setState(() {
      _initializing = true;
      _initChecked = true;
    });
    // Real units only: settings batch, catalogue, library,
    // first posters, first logos, favourites/shared metadata.
    // Progress = finished units / total units, never a timer.
    var done = 0;
    const total = 6;
    void step(String line) {
      done++;
      if (mounted) {
        setState(() {
          _initProgress = done / total;
          _initLine = line;
        });
      }
    }

    var catalogueOk = false;
    Future<void> work() async {
      // 1. Settings/source metadata the first pages read.
      try {
        await Future.wait([
          getPref('adult18'), getPref('familyMode'), getPref('lang'),
          getPref('theme'), getPref('accent'), getPref('style'),
          getPref('adultSitesOff'), getPref('shellTab'),
        ]).timeout(const Duration(seconds: 5));
      } catch (_) {}
      step('Preparing your library\u2026');
      // 2. Catalogue index (decode runs in compute() inside).
      ShowCatalogue? cat;
      try {
        cat = await ShowCatalogue.load()
            .timeout(const Duration(seconds: 25));
        catalogueOk = true;
      } catch (_) {}
      step('Preparing your library\u2026');
      // 3. Live TV library / channel metadata.
      try {
        await loadLibrary().timeout(const Duration(seconds: 15));
      } catch (_) {}
      step('Loading posters\u2026');
      // 4. First-page posters only (24), resized decode, through
      // the same prioritised DiskImage queue the cards use.
      try {
        final items = cat?.browse(limit: 24) ?? const [];
        final posters = <String>{
          for (final it in items)
            if (it.poster.startsWith('http')) it.poster,
        }.take(24).toList();
        for (var i = 0; i < posters.length; i += 4) {
          if (!mounted) return;
          await Future.wait([
            for (final u in posters.skip(i).take(4))
              precacheImage(
                      ResizeImage(DiskImage(u), width: 342), context)
                  .timeout(const Duration(seconds: 6),
                      onTimeout: () {}),
          ]).catchError((Object _) => <void>[]);
        }
      } catch (_) {}
      step('Loading posters\u2026');
      // 5. First channel logos only (12), same disk cache.
      try {
        final logos = <String>{
          for (final ch in library.value?.channels ?? const [])
            if (ch.logo.startsWith('http')) ch.logo,
        }.take(12).toList();
        for (var i = 0; i < logos.length; i += 4) {
          if (!mounted) return;
          await Future.wait([
            for (final u in logos.skip(i).take(4))
              precacheImage(
                      ResizeImage(DiskImage(u), width: 160), context)
                  .timeout(const Duration(seconds: 6),
                      onTimeout: () {}),
          ]).catchError((Object _) => <void>[]);
        }
      } catch (_) {}
      step('Almost ready\u2026');
      // 6. Favourites + shared-site metadata.
      try {
        await Future.wait([loadFavorites(), startShared()])
            .timeout(const Duration(seconds: 8));
      } catch (_) {}
      step('Almost ready\u2026');
    }

    // 10-30s target: early finish enters at once (no forced
    // wait); a slow network enters at 30s instead of trapping.
    try {
      await work().timeout(const Duration(seconds: 30));
    } catch (_) {}
    if (catalogueOk) {
      // Only a real catalogue landing marks the cache ready;
      // otherwise the next launch retries the rebuild.
      try {
        await setPref('initCacheVersion', _initCacheVersion);
      } catch (_) {}
    }
    if (mounted) {
      setState(() {
        _initializing = false;
        _initProgress = 1;
      });
    }
  }

  List<int> _visibleOrder() =>
      (AdultGate.enabled.value && !AdultGate.familyMode.value)
          ? _navOrder
          : [for (final i in _navOrder) if (i != 10) i];

  void _tabAnimTick() {
    final int? pending = _pendingTab;
    if (pending != null && _tabAnim.value >= 0.5) {
      _pendingTab = null;
      // 18+ turned off / Family Mode on mid-transition: never
      // land on the now-hidden Adult tab.
      final int land = (pending == 10 &&
              (!AdultGate.enabled.value || AdultGate.familyMode.value))
          ? 0
          : pending;
      _pendingRecorded = false;
      if (mounted) {
        setState(() {
          tab = land;
          _navIndex = land;
          _keepAlive(land);
        });
      }
    }
  }

  // Only the few most recently used tabs stay in memory (Claude lag
  // fix 2026-12-30). Keeping all 13 alive grew the app past 1 GB
  // (lag, hangs, crashes). Current/pending tabs are never evicted.
  static const int _maxAliveTabs = 4;
  void _keepAlive(int i) {
    visited.remove(i); // re-add so the set is ordered oldest -> newest
    visited.add(i);
    while (visited.length > _maxAliveTabs) {
      final int? oldest = visited
          .where((int t) => t != tab && t != _navIndex && t != _pendingTab)
          .firstOrNull;
      if (oldest == null) break;
      visited.remove(oldest);
    }
  }

  void _go(int i, {bool record = true}) {
    if (i < 0 || i > 13) return; // stale index from a removed tab
    // Adult unreachable while 18+ OFF / Family Mode ON (nav hides
    // it; back-history / stale taps must not reopen it either).
    if (i == 10 && (!AdultGate.enabled.value || AdultGate.familyMode.value)) {
      return;
    }
    _userMoved = true;
    // Tapping the current (or already-targeted) tab rebuilt the
    // whole shell and rewrote the pref for no change.
    if (i == _navIndex) return;
    // A tap mid-transition lands the in-flight page first, then
    // transitions on from there — never a stuck half-faded page.
    if (_pendingTab != null) {
      tab = _pendingTab!;
      _keepAlive(tab);
      _pendingTab = null;
      _pendingRecorded = false;
      _tabAnim.stop();
      _tabAnim.value = 0;
    }
    if (record && (_tabHistory.isEmpty || _tabHistory.last != tab)) {
      _tabHistory.add(tab);
      if (_tabHistory.length > 20) _tabHistory.removeAt(0);
    }
    setPref('shellTab', '3:$i');
    final order = _visibleOrder();
    final int from = order.indexOf(tab);
    final int to = order.indexOf(i);
    _tabDir = (to >= 0 && from >= 0 && to < from) ? -1 : 1;
    _pendingTab = i;
    _pendingRecorded = record;
    setState(() {
      _navIndex = i;
      _keepAlive(i); // build target during fade-out, no pop-in
    });
    _tabAnim.forward(from: 0);
  }

  /// Left/right swipe between main tabs (Ruposh 2026-12-30).
  /// Raw Listener observation only: inner horizontal carousels
  /// report through ScrollNotification and suppress the tab
  /// swipe, vertical scrolls fail the direction test, pushed
  /// routes (manga/gallery/detail) never reach this Listener,
  /// and the bottom mini-player/nav zone is excluded.
  void _swipeDown(PointerDownEvent e) {
    if (!_tabSwipeEnabled) return;
    if (_swipePointer != null) {
      _innerHScroll = true; // second finger: pinch, not a swipe
      return;
    }
    _swipePointer = e.pointer;
    _swipeStart = e.localPosition;
    _swipeAt = DateTime.now();
    _innerHScroll = false;
    _innerHDelta = 0;
  }

  void _swipeUp(PointerUpEvent e) {
    if (e.pointer != _swipePointer) return;
    _swipePointer = null;
    final at = _swipeAt;
    _swipeAt = null;
    if (at == null || _innerHScroll || layerBackArmed.value ||
        layerBackHandler != null) return;
    final Offset d = e.localPosition - _swipeStart;
    final int ms = DateTime.now().difference(at).inMilliseconds;
    final double h = MediaQuery.sizeOf(context).height;
    if (_swipeStart.dy > h - 120) return; // mini-player / nav zone
    if (ms > 900 || d.dx.abs() < 48 || d.dx.abs() < d.dy.abs() * 1.2) {
      return;
    }
    final order = _visibleOrder();
    final int pos = order.indexOf(_navIndex);
    if (pos < 0) return;
    // Swipe left = next tab, swipe right = previous; no wrap.
    final int next = pos + (d.dx < 0 ? 1 : -1);
    if (next < 0 || next >= order.length) return;
    _go(order[next]);
  }

  void _swipeMove(PointerMoveEvent e) {
    if (e.pointer != _swipePointer || _innerHScroll ||
        layerBackArmed.value || layerBackHandler != null) {
      return;
    }
    final Offset d = e.localPosition - _swipeStart;
    final double h = MediaQuery.sizeOf(context).height;
    if (_swipeStart.dy > h - 120) return;
    // Early trigger once clearly horizontal: waiting for finger-up
    // felt like the swipe did nothing, then jumped (Ruposh).
    if (d.dx.abs() >= 72 && d.dx.abs() > d.dy.abs() * 1.4) {
      _swipePointer = null;
      _swipeAt = null;
      final order = _visibleOrder();
      final int pos = order.indexOf(_navIndex);
      if (pos < 0) return;
      final int next = pos + (d.dx < 0 ? 1 : -1);
      if (next < 0 || next >= order.length) return;
      _go(order[next]);
    }
  }

  void _swipeCancel(PointerCancelEvent e) {
    if (e.pointer == _swipePointer) {
      _swipePointer = null;
      _swipeAt = null;
    }
  }

  /// One Back step at the shell root: an open in-tab layer (Show
  /// search, voice card) consumes it FIRST — a registered
  /// layerBackHandler always wins over tab history/Home, and tab
  /// swipe is likewise blocked while one is registered/armed.
  /// Registrants must also set layerBackArmed so PopScope rebuilds
  /// with canPop=false; the handler alone cannot rebuild it.
  /// Else the previous tab; else Home.
  /// False = nothing left, the press may leave the app. Pushed
  /// routes (detail/list/hub pages) never reach here — the
  /// Navigator pops those first, back to their exact parent.
  bool _backStep() {
    final bool Function()? layer = layerBackHandler;
    if (layer != null && layer()) return true;
    final int? pending = _pendingTab;
    if (pending != null) {
      _tabAnim.stop();
      _tabAnim.value = 0;
      _pendingTab = null;
      if (_pendingRecorded) {
        // Cancel the tap transition: stay on the source tab,
        // drop the history entry that tap added, nav restored
        // (_navIndex back to the visible tab).
        _pendingRecorded = false;
        if (_tabHistory.isNotEmpty && _tabHistory.last == tab) {
          _tabHistory.removeLast();
        }
        setState(() => _navIndex = tab);
        setPref('shellTab', '3:$tab');
      } else {
        // This transition IS a Back return: land on the previous
        // tab now instead of swallowing the press.
        final int land = (pending == 10 &&
                (!AdultGate.enabled.value || AdultGate.familyMode.value))
            ? 0
            : pending;
        setState(() {
          tab = land;
          _navIndex = land;
          _keepAlive(land);
        });
        setPref('shellTab', '3:$land');
      }
      return true;
    }
    while (_tabHistory.isNotEmpty) {
      final int prev = _tabHistory.removeLast();
      if (prev != tab) {
        _go(prev, record: false);
        return true;
      }
    }
    if (tab != 0) {
      _go(0, record: false);
      return true;
    }
    return false;
  }

  @override
  void dispose() {
    _tabAnim.dispose();
    if (shellBackRequest == _backStep) shellBackRequest = null;
    super.dispose();
  }

  // Built once: recreating every page on each shell rebuild was a rebuild
  // storm for all visited tabs. Settings is rebuilt only for its props.
  late final _fixedPages = <int, Widget>{
    0: HomeScreen(onOpenTab: _go),
    1: const LiveScreen(),
    2: const ShowScreen(),
    // Anime standalone: same rows/search/detail/playback as the
    // old Show Anime chip, no Show hero/platforms/chip rail.
    3: const ShowScreen(animeOnly: true),
    4: const _DramaRushPage(),
    5: const SportsScreen(),
    6: const GamingScreen(),
    8: const CommunityScreen(),
    9: const CastScreen(),
    13: const MusicScreen(),
    12: ValueListenableBuilder<bool>(
      valueListenable: AdultGate.familyMode,
      builder: (ctx, family, __) => family
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                    tr('Family Mode is ON. Turn it off in Settings to use Ai Slop.'),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        color:
                            _shellFg(Theme.of(ctx).colorScheme))),
              ),
            )
          : const AiSlopScreen(),
    ),
  };

  // Settings was the only page rebuilt as a NEW widget on every
  // shell build (every tab tap rebuilt the whole Settings tree,
  // incl. its section closures, even while hidden). Cache the
  // instance like _fixedPages; recreate only when its props change.
  // Gated pages cached per active flag: a fresh widget every build
  // re-ran the Adult/Manga builder on every tab tap.
  // ONE instance per gated tab (Ruposh 2026-12-30): keying by
  // active flag swapped the widget on every tab switch, which
  // could recreate the Adult hub State and re-run its feed
  // search on return. Active is read from TickerMode instead.
  final _gatedCache = <int, Widget>{};
  Widget _gated(int i, String title, WidgetBuilder? page) {
    return _gatedCache.putIfAbsent(
        i,
        () => _GatedPage(
            title: title,
            icon: i == 10 ? adultIcon() : mangaIcon(),
            page: page));
  }

  Widget? _settingsPage;
  (ThemeMode, String, String, Object, Object, Object)? _settingsKey;

  Widget _settings() {
    final key = (
      widget.mode,
      widget.accent,
      widget.style,
      widget.onStyle as Object,
      widget.onMode as Object,
      widget.onAccent as Object,
    );
    if (_settingsPage == null || _settingsKey != key) {
      _settingsKey = key;
      _settingsPage = SettingsScreen(
          mode: widget.mode,
          accent: widget.accent,
          style: widget.style,
          onStyle: widget.onStyle,
          onMode: widget.onMode,
          onAccent: widget.onAccent);
    }
    return _settingsPage!;
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final dark = c.brightness == Brightness.dark;
    // Tabs are not built behind the Initializing page, so their
    // loaders cannot compete with the cache warm-up.
    if (!_initChecked) return const SizedBox.expand();
    if (_initializing) {
      return _InitializingPage(progress: _initProgress, line: _initLine);
    }
    final pages = <Widget>[
      for (var i = 0; i < 7; i++) _fixedPages[i]!,
      _settings(),
      for (var i = 8; i <= 9; i++) _fixedPages[i]!,
      // Gated page is rebuilt with the active flag (state is kept):
      // opening Adult while PIN-locked asks for the PIN at once
      // instead of costing an extra 'Enter PIN' tap (problem 50).
      _gated(10, 'Adult', widget.adultPage),
      // Manga: no Adult PIN / 18+ gate to enter (Ruposh
      // 2026-12-26: 'Manga te dhukte adult pin lagche eta
      // remove korbe'). This tab is the normal MangaScreen
      // (adult:false); hentai/adult manga stays behind
      // mangaAdultAllowed() == AdultGate.open at the data
      // layer in manga.dart, so removing the entry gate does
      // not open adult manga.
      widget.mangaPage?.call(context) ?? const MangaScreen(),
      // Ai Slop: no 18+ gate, always unblocked (Ruposh 2026-12-26).
      _fixedPages[12]!,
      _fixedPages[13]!,
    ];
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: (dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark)
          .copyWith(statusBarColor: Colors.transparent),
      // Back: open in-tab layer, then previous tab, then Home,
      // then leave the app (problem 66). canPop only when none of
      // those can consume the press.
      child: ValueListenableBuilder<bool>(
        valueListenable: layerBackArmed,
        builder: (BuildContext context, bool armed, Widget? child) =>
            PopScope(
          canPop: tab == 0 &&
              _tabHistory.isEmpty &&
              !armed &&
              layerBackHandler == null &&
              _pendingTab == null,
          onPopInvokedWithResult: (didPop, result) {
            if (!didPop) _backStep();
          },
          child: child!,
        ),
        child: TweenAnimationBuilder<double>(
          // One tween drives nav slide/fade, Community composer
          // clearance and mini-player height together. Re-tapping
          // / Back mid-flight reverses from the current value,
          // never a jump. Keyboard open/close does not touch the
          // target (tab only), so the nav cannot reappear over
          // the Community composer.
          tween: Tween<double>(
              end: _navIndex == _communityTab ? 0 : _navClearance),
          duration: _navHideDuration,
          curve: Curves.easeOutCubic,
          // Mini-player passed through: not rebuilt per frame.
          child: const MusicMiniPlayer(),
          builder: (context, clearance, miniPlayer) {
            final mq = MediaQuery.of(context);
            final systemBottom = mq.padding.bottom;
            final double navVis =
                (clearance / _navClearance).clamp(0.0, 1.0);
            final double miniClearance = _navClearance +
                (_communityMiniClearance - _navClearance) * (1 - navVis);
            final bool communityTarget = _navIndex == _communityTab;
            return Scaffold(
              extendBody: true,
              // Transparent: the root navy gradient (main.dart) is
              // the background for every tab, same as every page.
              backgroundColor: Colors.transparent,
              body: NotificationListener<ScrollNotification>(
                onNotification: (n) {
                  // An inner horizontal carousel moved during this
                  // pointer: that gesture belongs to the carousel,
                  // never to the tab swipe.
                  if (_swipePointer != null &&
                      n is ScrollUpdateNotification &&
                      n.metrics.axis == Axis.horizontal) {
                    // Only a real carousel drag suppresses the tab
                    // swipe; tiny/auto horizontal movement (marquee
                    // rows) used to kill every swipe.
                    _innerHDelta += (n.scrollDelta ?? 0).abs();
                    if (_innerHDelta > 28) _innerHScroll = true;
                  }
                  return false;
                },
                child: Listener(
                  behavior: HitTestBehavior.translucent,
                  onPointerDown: _swipeDown,
                  onPointerMove: _swipeMove,
                  onPointerUp: _swipeUp,
                  onPointerCancel: _swipeCancel,
                  child: Stack(children: [
                    // Content is cut at the status bar, the background is not.
                    ClipRect(
                      clipper: _BelowStatus(mq.padding.top),
                      // Slide + slight fade (Ruposh 2026-12-30): the
                      // old page drifts out fading, the new page
                      // drifts in at the midpoint, then rests fully
                      // normal. Transform/Opacity only — the page
                      // child is not rebuilt per frame, and
                      // IndexedStack keeps only visited tabs alive
                      // (hidden tickers off), so no lag/memory cost
                      // of keeping all 13 heavy tabs in a PageView.
                      child: AnimatedBuilder(
                        animation: _tabAnim,
                        builder: (context, child) {
                          final double t = _tabAnim.value;
                          if (t == 0 || t == 1) return child!;
                          final double w = MediaQuery.sizeOf(context).width;
                          final double p =
                              Curves.easeOutCubic.transform(
                                  t < 0.5 ? t * 2 : (t - 0.5) * 2);
                          final double dx = t < 0.5
                              ? -_tabDir * w * 0.12 * p
                              : _tabDir * w * 0.12 * (1 - p);
                          // Transform only: Opacity over the whole
                          // page forced a saveLayer every frame and
                          // dropped frames on heavy tabs.
                          return Transform.translate(
                            offset: Offset(dx, 0),
                            child: child,
                          );
                        },
                        child: IndexedStack(index: tab, children: [
                          // A tab is built (and loads data) only after
                          // first opened, and each page repaints
                          // independently of its neighbours.
                          // Per-page bottom padding: Community gets
                          // the animated clearance (its composer
                          // SafeArea glides to the system inset),
                          // every other tab keeps the constant
                          // _navClearance. Their MediaQuery data is
                          // unchanged per frame, so hidden heavy
                          // pages are not rebuilt by the tween;
                          // only Community dependents rebuild.
                          for (var i = 0; i < pages.length; i++)
                            visited.contains(i)
                                // TickerMode off for hidden tabs.
                                ? RepaintBoundary(
                                    child: TickerMode(
                                        enabled: i == tab,
                                        child: MediaQuery(
                                          data: mq.copyWith(
                                              padding: mq.padding.copyWith(
                                                  bottom: systemBottom +
                                                      (i == _communityTab
                                                          ? clearance
                                                          : _navClearance))),
                                          child: pages[i],
                                        )))
                                : const SizedBox(),
                        ]),
                      ),
                    ),
                    // Music mini player (Part 6): floats above the
                    // nav on every tab, hidden when nothing plays.
                    // On Community it rises to sit above the
                    // composer instead (see _communityMiniClearance).
                    // Its own MediaQuery keeps the old constant
                    // clearance, so nothing inside it shifts.
                    Positioned(
                      left: 0, right: 0,
                      bottom: systemBottom + miniClearance,
                      child: MediaQuery(
                        data: mq.copyWith(
                            padding: mq.padding.copyWith(
                                bottom: systemBottom + _navClearance)),
                        child: miniPlayer!,
                      ),
                    ),
                  ]),
                ),
              ),
              // Nav stays mounted while hidden (scroll position and
              // liquid bubble state survive the Community visit);
              // it slides below the screen edge and fades out.
              // IgnorePointer from the tap itself, so the leaving
              // bar never steals a composer tap; ExcludeSemantics
              // keeps it out of the a11y tree while hidden.
              bottomNavigationBar: IgnorePointer(
                ignoring: communityTarget,
                child: ExcludeSemantics(
                  excluding: communityTarget,
                  child: Transform.translate(
                    offset: Offset(
                        0, (1 - navVis) * (_navClearance + systemBottom)),
                    child: Opacity(
                      opacity: navVis,
                      child: ListenableBuilder(
                        listenable: Listenable.merge(
                            [AdultGate.enabled, AdultGate.familyMode]),
                        builder: (_, __) {
                          final bool adultVisible =
                              AdultGate.enabled.value &&
                                  !AdultGate.familyMode.value;
                          if (!adultVisible && tab == 10) {
                            WidgetsBinding.instance
                                .addPostFrameCallback((_) {
                              if (mounted && tab == 10) {
                                _go(0, record: false);
                              }
                            });
                          }
                          return _NavBar(
                            index: _navIndex,
                            onTap: _go,
                            order: adultVisible
                                ? _navOrder
                                : [
                                    for (final i in _navOrder)
                                      if (i != 10) i
                                  ],
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _BelowStatus extends CustomClipper<Rect> {
  const _BelowStatus(this.top);
  final double top;
  @override
  Rect getClip(Size size) => Rect.fromLTRB(0, top, size.width, size.height);
  @override
  bool shouldReclip(_BelowStatus old) => old.top != top;
}

const _labels = [
  'Home',
  'Live TV',
  'Show',
  'Anime',
  'DramaRush',
  'Sports',
  'Gaming Arena',
  'Settings',
  'Community',
  'Cast',
  'Adult',
  'Manga',
  'Ai Slop',
  'Music',
];
/// Display order (Ruposh 2026-12-30): Home > Live TV > Show >
/// Anime > Sports > DramaRush > Manga > Gaming Arena > Cast >
/// Ai Slop > Community > Adult > Settings. Values are the
/// internal tab indices above (pages/history unchanged).
/// Adult (10) is dropped from this list while 18+ is OFF or
/// Family Mode is ON, so it never shows in the nav then.
const _navOrder = [0, 1, 2, 3, 5, 4, 11, 13, 6, 9, 12, 8, 10, 7];
// Path icons per tab; null where the tab uses a logo image
// instead (_logoBytes, same index). Anime = white torii logo,
// DramaRush = old-app logo; both are white glyphs on a
// transparent background, so _NavButton tints them with the
// nav colour (srcIn) — as-is they would vanish on light themes.
final _paths = <Path?>[
  homeIcon(),
  liveIcon(),
  showIcon(),
  null,
  null,
  sportIcon(),
  gameIcon(),
  settingsIcon(),
  chatIcon(),
  castIcon(),
  adultIcon(),
  mangaIcon(),
  aiSlopIcon(),
  _musicIcon(),
];
// Logo PNG bytes embedded base64 in nav_logos.dart (push path is
// UTF-8 only; the PNG files are excluded from the push).
final _logoBytes = <Uint8List?>[
  null,
  null,
  null,
  animeNavLogoPng,
  dramaRushLogoPng,
  null,
  null,
  null,
  null,
  null,
  null,
  null,
  null,
  null,
];

Path _musicIcon() {
  // Simple music note, same stroke style as other nav paths.
  return Path()
    ..moveTo(9, 18)
    ..lineTo(9, 5)
    ..lineTo(19, 3)
    ..lineTo(19, 16)
    ..addOval(const Rect.fromLTWH(4, 15, 6, 5))
    ..addOval(const Rect.fromLTWH(14, 13, 6, 5));
}

/// DramaRush tab: the section that used to sit under the Show
/// 'Drama Rush' chip, in its own scroll page (Ruposh 2026-12-28).
/// Layout pass comes later; header + section exactly as before.
class _DramaRushPage extends StatelessWidget {
  const _DramaRushPage();
  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final c = Theme.of(context).colorScheme;
    // Slivers: only the posters on screen are built (lazy).
    return CustomScrollView(
      physics: const BouncingScrollPhysics(),
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(14, pad.top + 14, 14, pad.bottom + 16),
          sliver: SliverMainAxisGroup(slivers: [
            SliverToBoxAdapter(
              child: Text(tr('DramaRush'),
                  style: TextStyle(
                      fontSize: 30,
                      fontWeight: FontWeight.w800,
                      color: _shellFg(c))),
            ),
            const DramaRushSection(),
          ]),
        ),
      ],
    );
  }
}

/// 18+ gate for Adult. Listens to AdultGate.enabled live, so
/// toggling "I am above 18" in Settings re-gates (or unlocks) this
/// already-visited tab immediately. The Adult page additionally needs
/// the PIN when one is set: opening the tab directly used to bypass
/// the PIN asked for elsewhere.
class _GatedPage extends StatefulWidget {
  const _GatedPage(
      {required this.title, required this.icon, this.page});
  final String title;
  final Path icon;
  final WidgetBuilder? page;
  @override
  State<_GatedPage> createState() => _GatedPageState();
}

class _GatedPageState extends State<_GatedPage> {
  bool _askingPin = false;
  bool _autoAsked = false;

  bool _wasActive = false;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // TickerMode is enabled only for the visible tab.
    final bool active = TickerMode.of(context);
    if (active && !_wasActive) {
      _autoAsked = false;
      _scheduleAutoAsk();
    }
    _wasActive = active;
  }

  // Ask once per arrival on the tab; cancelling leaves the card's
  // Enter PIN button, it must not reopen by itself.
  void _scheduleAutoAsk() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_wasActive || _autoAsked) return;
      if (!AdultGate.enabled.value || !_needsPin) return;
      _autoAsked = true;
      _askPin();
    });
  }
  bool get _needsPin => AdultGate.hasPin && !AdultGate.unlocked;

  Future<void> _askPin() async {
    if (_askingPin) return; // double tap stacked two PIN dialogs
    _askingPin = true;
    try {
      await _askPinOnce();
    } finally {
      _askingPin = false;
    }
  }

  Future<void> _askPinOnce() async {
    final ok = await showAdultPinDialog(context, tr('Adult PIN'));
    if (ok && mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    // unlockTick too: entering the PIN elsewhere (Settings)
    // changed AdultGate.open without enabled changing, and this page
    // stayed on the PIN prompt until the tab was rebuilt.
    return ListenableBuilder(
      listenable:
          Listenable.merge([AdultGate.enabled, AdultGate.unlockTick]),
      builder: (context, _) {
        final adult = AdultGate.enabled.value;
        if (adult && !_needsPin && widget.page != null) {
          return widget.page!(context);
        }
        final p = MediaQuery.paddingOf(context);
        final items = <Widget>[
          Text(tr(widget.title),
              style: TextStyle(
                  fontSize: 30,
                  fontWeight: FontWeight.w800,
                  color: _shellFg(c))),
          const SizedBox(height: 16),
          RepaintBoundary(
            // Glass paints from c.primary (beige in mono): run it
            // under the override theme so its glow/tint resolve
            // to the accent hue / neutral B/W.
            child: Theme(
              data: _shellThemeData(context),
              child: Glass(
              glow: true,
              radius: 26,
              padding: const EdgeInsets.all(22),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  NavIcon(widget.icon, color: _shellFg(c)),
                  const SizedBox(height: 14),
                  Text(
                      adult && _needsPin
                          ? tr('Enter your Adult PIN to continue.')
                          : adult
                              ? tr('{title} is on. This section opens here.')
                                  .replaceAll('{title}', tr(widget.title))
                              : tr('This section is for adults only.'),
                      style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          color: _shellFg(c))),
                  const SizedBox(height: 8),
                  Text(
                      adult
                          ? tr('Turn it off any time in Settings.')
                          : tr('Confirm you are above 18 to continue. You can turn this off any time in Settings.'),
                      style: TextStyle(color: _shellFgDim(c))),
                  const SizedBox(height: 18),
                  if (!adult)
                    FilledButton(
                        style: FilledButton.styleFrom(
                            backgroundColor: _shellAccent(c),
                            foregroundColor: _shellOnGradient(c)),
                        onPressed: () async {
                          // Same PIN rule as Settings when turning ON.
                          if (AdultGate.hasPin && !AdultGate.unlocked) {
                            await _askPin();
                            if (!AdultGate.unlocked) return;
                          }
                          await AdultGate.setEnabled(true);
                        },
                        child: Text(tr('I am above 18')))
                  else if (_needsPin)
                    FilledButton(
                        style: FilledButton.styleFrom(
                            backgroundColor: _shellAccent(c),
                            foregroundColor: _shellOnGradient(c)),
                        onPressed: _askPin, child: Text(tr('Enter PIN'))),
                ],
              ),
              ),
            ),
          ),
        ];
        // Centred, not stuck to the top with the rest empty (88);
        // still scrolls on short screens / large fonts.
        return LayoutBuilder(
          builder: (context, box) => SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: box.maxHeight),
              child: Padding(
                padding:
                    EdgeInsets.fromLTRB(14, p.top + 16, 14, p.bottom + 22),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: items,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Floating liquid glass bar: scrolls sideways, exactly 5 tabs visible
/// capsule slides to the active tab and the bar auto-scrolls to reveal it.
class _NavBar extends StatefulWidget {
  const _NavBar({required this.index, required this.onTap, required this.order});
  final int index;
  final ValueChanged<int> onTap;
  final List<int> order; // display order of internal tab indices
  @override
  State<_NavBar> createState() => _NavBarState();
}

class _NavBarState extends State<_NavBar>
    with SingleTickerProviderStateMixin {
  final _scroll = ScrollController();
  double _itemW = 0;
  bool _revealQueued = false;

  // Liquid bubble (Ruposh 2026-12-29): the selected capsule is
  // NOT inside the active button any more (that teleported it).
  // It is one overlay in scroll-content coordinates whose
  // position, in tab units, springs to the tapped tab —
  // butter-smooth slide, never appear/disappear. Mid-flight it
  // stretches along the travel direction and thins vertically
  // like a liquid droplet, then settles back to the full
  // capsule. Stretch follows the spring velocity, so a far
  // tab stretches more than a neighbour, and a fast re-tap
  // re-aims the spring from wherever the bubble currently is
  // (position + velocity carried over, no jump, no stuck).
  // Only the capsule transform animates; the existing bar
  // LiquidGlass blur/shader is untouched (no per-frame blur).
  late final AnimationController _bubble =
      AnimationController.unbounded(
          vsync: this, value: _displayIndex(widget.index) * 1.0)
        ..addListener(_trackBubble)
        ..addStatusListener(_bubbleStatus);
  double _bubbleVel = 0; // tabs/sec, smoothed
  double _stretch = 0; // 0 = resting capsule shape
  double _lastBubble = 0;
  Duration? _lastTick;

  void _trackBubble() {
    final now = SchedulerBinding.instance.currentFrameTimeStamp;
    final last = _lastTick;
    _lastTick = now;
    if (last == null) {
      _lastBubble = _bubble.value;
      return;
    }
    final dt = (now - last).inMicroseconds / 1e6;
    if (dt <= 0 || dt > 0.1) {
      _lastBubble = _bubble.value;
      return;
    }
    final v = (_bubble.value - _lastBubble) / dt;
    _lastBubble = _bubble.value;
    // Frame-rate independent smoothing (60/120Hz same feel).
    final a = 1 - math.exp(-dt * 22);
    _bubbleVel += (v - _bubbleVel) * a;
    final speed = (_bubbleVel.abs() / 24).clamp(0.0, 1.0);
    final target = 0.42 * math.sqrt(speed);
    _stretch += (target - _stretch) * a;
  }

  void _bubbleStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed ||
        status == AnimationStatus.dismissed) {
      // Settle exactly on the resting capsule: no leftover
      // stretch, no fractional position.
      _bubbleVel = 0;
      _stretch = 0;
      _lastTick = null;
      if (mounted) setState(() {});
    }
  }

  int _displayIndex(int tabIndex) {
    final int d = widget.order.indexOf(tabIndex);
    return d < 0 ? 0 : d;
  }

  void _slideBubble() {
    // Damping ratio ~0.84: quick liquid settle with the
    // faintest overshoot, ~0.4-0.5s for a neighbour tab.
    _bubble.animateWith(SpringSimulation(
      const SpringDescription(mass: 1, stiffness: 170, damping: 22),
      _bubble.value,
      _displayIndex(widget.index) * 1.0,
      _bubbleVel,
      tolerance: const Tolerance(distance: 0.001, velocity: 0.01),
    ));
  }

  // Button widgets cached per tab: every shell rebuild (each tab
  // tap) recreated all 13 buttons, so the ListView rebuilt every
  // icon/label/capsule even though only two buttons change their
  // active state. Returning the identical widget lets the element
  // skip the rebuild. The cache key carries everything the button
  // reads that is NOT an InheritedWidget: active, dark, and the
  // UI language (tr() reads a global notifier, not the tree).
  // Theme/MediaQuery reads inside _NavButton still rebuild via
  // their inherited dependencies when those change. The onTap
  // closure reads widget.onTap at tap time, so a cached button
  // never calls a stale callback.
  final _btnCache = <int, (bool, bool, String, Widget)>{};

  Widget _button(int i, bool dark) {
    final active = i == widget.index;
    final lang = language.value;
    final hit = _btnCache[i];
    if (hit != null && hit.$1 == active && hit.$2 == dark && hit.$3 == lang) {
      return hit.$4;
    }
    final w = _NavButton(
      label: tr(_labels[i]),
      path: _paths[i],
      imageBytes: _logoBytes[i],
      filled: i == 6 || i == 12,
      active: active,
      dark: dark,
      onTap: () => widget.onTap(i),
    );
    _btnCache[i] = (active, dark, lang, w);
    return w;
  }

  @override
  void dispose() {
    _bubble.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(_NavBar old) {
    super.didUpdateWidget(old);
    if (old.index != widget.index || old.order.length != widget.order.length) {
      _slideBubble();
      _reveal();
    }
  }

  void _reveal() {
    if (!_scroll.hasClients || _itemW <= 0) return;
    // Already fully visible: leave the bar where it is. Centring
    // on every tap made tapping the visible edge tab (5th of 5)
    // scroll Home/Live TV away for no reason.
    final offset = _scroll.offset;
    final start = _displayIndex(widget.index) * _itemW;
    if (start >= offset - 0.5 && start + _itemW <= offset + _itemW * 5 + 0.5) {
      return;
    }
    final target = (_displayIndex(widget.index) - 2) * _itemW;
    final clamped = target.clamp(0.0, _scroll.position.maxScrollExtent);
    if (gfxOf(context) == 'lite') {
      _scroll.jumpTo(clamped); // zero-duration animateTo is not a jump
    } else {
      _scroll.animateTo(clamped,
          duration: const Duration(milliseconds: 320),
          curve: Curves.easeOutCubic);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final dark = c.brightness == Brightness.dark;
    final r = BorderRadius.circular(22);
    final gfx = gfxOf(context);
    // Hoisted: styleOf was re-run 5x per nav build.
    final style = styleOf(context);
    final Widget items = LayoutBuilder(builder: (context, box) {
      // 5 visible (Ruposh 2026-12-23); the rest scroll sideways.
      final w = box.maxWidth / 5; // box is inside the 6dp padding: 5 fill exactly, capsule centred (the old -12 left a 12px right gap)
      // First layout (process-death restore can land on Settings/
      // Cast with the bar still scrolled to Home) and rotation/
      // resize: the px scroll offset points at other tabs and the
      // active one could sit off-screen until the next tap.
      // Re-reveal once after this layout lands.
      if ((_itemW == 0 || (w - _itemW).abs() > 0.5) && !_revealQueued) {
        _revealQueued = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _revealQueued = false;
          if (mounted) _reveal();
        });
      }
      _itemW = w;
      // Bubble behind the buttons (icons/labels paint over it,
      // exactly as when the capsule lived inside the button),
      // positioned in scroll-content coordinates minus the
      // scroll offset, so it rides the sideways scroll and
      // slides between tabs at the same time without breaking.
      final bubble = AnimatedBuilder(
        animation: Listenable.merge([_bubble, _scroll]),
        builder: (context, _) {
          final offset = _scroll.hasClients ? _scroll.offset : 0.0;
          final centre = (_bubble.value + 0.5) * w - offset;
          final bw = (w - 4) * (1 + _stretch);
          final bh = box.maxHeight * (1 - 0.55 * _stretch);
          return Positioned(
            left: centre - bw / 2,
            top: (box.maxHeight - bh) / 2,
            width: bw,
            height: bh,
            child: IgnorePointer(child: _Capsule(dark: dark)),
          );
        },
      );
      return Stack(children: [
        bubble,
        Positioned.fill(
          child: ListView.builder(
        controller: _scroll,
        scrollDirection: Axis.horizontal,
        // Clamping, not bouncing: overscroll at the first/last
        // tab opened a visible gap between the selected capsule
        // and the bar edge (Manga screenshot, Ruposh 2026-12-23).
        physics: _NavSnapPhysics(w, parent: const ClampingScrollPhysics()),
        itemCount: widget.order.length,
        itemExtent: w,
        // All 13 buttons built once: the default 250px cacheExtent
        // rebuilt nav buttons mid-scroll as they entered it.
        cacheExtent: w * widget.order.length,
        addAutomaticKeepAlives: false,
        // Old frames: the active highlight is a CIRCLE around the
        // icon only, label below it outside the circle (Gaming
        // frame). The old 60x50 capsule around icon+label read as
        // a rounded rectangle and crowded the neighbour label.
            itemBuilder: (_, i) => _button(widget.order[i], dark),
          ),
        ),
      ]);
    });
    // Lite/Balanced: no backdrop blur at all, just a solid/translucent bar.
    if (gfx != 'high' || style != 'liquid') {
      return SafeArea(
        top: false,
        minimum: const EdgeInsets.only(bottom: 8),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: r,
              color: style == 'liquid'
                  ? _shellSurface(c).withValues(alpha: .94)
                  // Every style gets a near-opaque base: other
                  // styles had null here and poster art showed
                  // straight through the bar, labels unreadable
                  // (problem 37). A solid styleBox paints over
                  // this, so solid styles look unchanged.
                  : _shellSurface(c).withValues(alpha: .92),
            ),
            // Clip to the bar radius: without it the press light
            // and first/last item painted square corners past
            // the rounded edge (the high branch already clips).
            child: ClipRRect(
              borderRadius: r,
              child: CustomPaint(
                foregroundPainter:
                    style == 'liquid' && gfx != 'lite'
                        ? GlassEdge(22, simple: true, dark: dark)
                        : null,
                child: Container(
              height: 54,
              // Vertical only: horizontal padding stacked with the
              // capsule's 6dp inset into an 11dp edge gap at the
              // first/last tab. Now the edge gap is 6dp, same as
              // top/bottom, and the capsule stays fully inside.
              padding: const EdgeInsets.all(4),
              decoration: style == 'liquid'
                  ? BoxDecoration(
                      borderRadius: r,
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: dark
                            ? [
                                Colors.white.withValues(alpha: .10),
                                const Color(0xFFFFFFFF).withValues(alpha: .05),
                              ]
                            : [
                                Colors.white.withValues(alpha: .75),
                                Colors.white.withValues(alpha: .18),
                              ],
                      ))
                  : styleBox(context, 22),
                  child: items,
                ),
              ),
            ),
          ),
        ),
      );
    }
    // High + Liquid Glass only: one real blur for the whole bar.
    return SafeArea(
      top: false,
      minimum: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: DecoratedBox(
          // No outer shadow: black/white streak line under nav (Ruposh 2026-12-31).
          decoration: BoxDecoration(borderRadius: r),
          child: ClipRRect(
            borderRadius: r,
            child: LiquidGlass(radius: 22, sigma: 12,
              child: CustomPaint(
                foregroundPainter: GlassEdge(22, dark: dark),
                child: Container(
                  height: 54,
                  decoration: BoxDecoration(
                    // Surface tint under the gloss: white .11/.05
                    // alone over bright posters was unreadable
                    // (problem 37). Blur sigma stays 12 (perf);
                    // opacity does the readability work, glass
                    // look kept.
                    color: _shellSurface(c).withValues(alpha: dark ? .27 : .45), // glass fix2: tint down, centre sharp; icon shadow keeps bright-poster readability
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: dark
                          ? [
                              Colors.white.withValues(alpha: .11),
                              Colors.white.withValues(alpha: .05),
                              const Color(0xFFFFFFFF).withValues(alpha: .06),
                            ]
                          : [
                              Colors.white.withValues(alpha: .62),
                              Colors.white.withValues(alpha: .12),
                              Colors.white.withValues(alpha: .16),
                            ],
                    ),
                  ),
                  // Vertical only: horizontal padding stacked with the
                  // capsule's 6dp inset into an 11dp edge gap at the
                  // first/last tab. Now the edge gap is 6dp, same as
                  // top/bottom, and the capsule stays fully inside.
                  padding: const EdgeInsets.all(4),
                  child: items,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Sideways nav scroll settles on a whole tab: a free fling
/// used to rest mid-item with edge labels half-cut by the bar
/// radius (problem 49). Clamping parent keeps the no-overscroll
/// edge behaviour; snap only picks the resting offset, which
/// is always a multiple of itemW (max extent = 8 x itemW), so
/// exactly 5 full labels show and the capsule stays centred
/// in its item.
///
/// Fast slide (Ruposh 2026-12-25): the old snap sent every
/// fling to the NEXT tab only (ceil/floor), however hard the
/// swipe, and the default spring (stiffness 100, damping 10)
/// settled slowly — a light slide barely moved. Now the
/// resting tab is projected from fling velocity (momentum:
/// ~0.42s of travel), so a light flick carries several tabs
/// and a hard one reaches the end, still landing on a whole
/// tab. The spring is near-critically damped and stiffer, so
/// the glide is quick with no bounce/wobble past the target.
class _NavSnapPhysics extends ScrollPhysics {
  const _NavSnapPhysics(this.itemW, {super.parent});
  final double itemW;

  @override
  _NavSnapPhysics applyTo(ScrollPhysics? ancestor) =>
      _NavSnapPhysics(itemW, parent: buildParent(ancestor));

  // Stiffer + near-critical damping (2*sqrt(240) ~= 31): fast
  // settle, no overshoot bounce. Default was 100/10 (slow,
  // underdamped wobble).
  @override
  SpringDescription get spring =>
      const SpringDescription(mass: 1, stiffness: 240, damping: 32);

  // Start sliding after a shorter finger move than the
  // default touch slop, so a light slide responds at once.
  // Taps are unaffected: a stationary press never crosses it.
  @override
  double get dragStartDistanceMotionThreshold => 6;

  @override
  Simulation? createBallisticSimulation(
      ScrollMetrics position, double velocity) {
    if (itemW <= 0) return super.createBallisticSimulation(position, velocity);
    // Momentum projection: where the fling would coast to,
    // snapped to the nearest whole tab. Slow release (<120)
    // just settles to the nearest tab, as before.
    final projected = velocity.abs() > 120
        ? position.pixels + velocity * 0.42
        : position.pixels;
    var page = (projected / itemW).roundToDouble();
    // A real fling always moves at least one tab its way.
    final here = position.pixels / itemW;
    if (velocity > 120 && page <= here.floorToDouble()) {
      page = here.floorToDouble() + 1;
    } else if (velocity < -120 && page >= here.ceilToDouble()) {
      page = here.ceilToDouble() - 1;
    }
    final target =
        (page * itemW).clamp(position.minScrollExtent, position.maxScrollExtent);
    if ((target - position.pixels).abs() < 0.5) return null;
    return ScrollSpringSimulation(spring, position.pixels, target, velocity,
        tolerance: toleranceFor(position));
  }
}

class _Capsule extends StatelessWidget {
  const _Capsule({required this.dark});
  final bool dark;

  @override
  Widget build(BuildContext context) {
    final style = styleOf(context);
    final c = Theme.of(context).colorScheme;
    if (style != 'liquid') {
      final white = Colors.white;
      final black = Colors.black;
      final tint = _shellAccent(c).withValues(alpha: dark ? .16 : .14);
      return DecoratedBox(
        decoration: switch (style) {
          'brut' => BoxDecoration(color: _shellAccent(c)),
          'maxi' => BoxDecoration(
              color: _shellAccent(c),
              borderRadius: BorderRadius.circular(12)),
          'spat' => BoxDecoration(
              color: dark
                  ? white.withValues(alpha: .2)
                  : black.withValues(alpha: .07),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: white.withValues(alpha: .45)),
              boxShadow: [
                BoxShadow(
                    color: black.withValues(alpha: dark ? .6 : .3),
                    blurRadius: 18,
                    offset: const Offset(0, 8),
                    spreadRadius: -8)
              ]),
          _ => BoxDecoration(
              color: tint,
              borderRadius: BorderRadius.circular(switch (style) {
                'mini' => 10,
                'skeu' => 12,
                'clay' => 18,
                'neo' => 18,
                _ => 18,
              }),
              border: style == 'skeu'
                  ? Border.all(color: black.withValues(alpha: .35))
                  : null),
        },
      );
    }
    // Old #nav [aria-current]: white .12 fill, radius 20,
    // inset top gloss .3 — a capsule around icon+label.
    // Bright-poster proof (Ruposh 2026-12-29): over a yellow
    // poster the white fill washed out and the selected tab
    // vanished into the glass. A hairline rim + soft dark
    // shadow under the capsule keeps its edge readable on
    // bright art without making the glass itself opaque.
    // Real glass bubble (fix2): the capsule refracts the
    // backdrop through the same LiquidGlass shader as the bar
    // instead of a flat white gradient wash. It rides the
    // existing spring slide; LiquidGlass re-measures while it
    // moves, so the bend travels with the bubble.
    return LiquidGlass(
      radius: 17,
      sigma: 8,
      thickness: 14,
      child: CustomPaint(
      foregroundPainter: GlassEdge(17, dark: dark),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(17),
          border: Border.all(
              color: dark
                  ? Colors.white.withValues(alpha: .38)
                  : Colors.black.withValues(alpha: .10)),
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: dark
                ? [
                    Colors.white.withValues(alpha: .16),
                    Colors.white.withValues(alpha: .07),
                  ]
                : [
                    Colors.white.withValues(alpha: .55),
                    Colors.white.withValues(alpha: .30),
                  ],
          ),
        ),
      ),
      ),
    );
  }
}

class _NavButton extends StatefulWidget {
  const _NavButton({
    required this.label,
    required this.path,
    this.imageBytes,
    required this.filled,
    required this.active,
    required this.dark,
    required this.onTap,
  });
  final String label;
  // Exactly one of [path] / [imageBytes] is set (Anime and
  // DramaRush use their logo images, the rest Path icons).
  final Path? path;
  final Uint8List? imageBytes;
  final bool filled;
  final bool active;
  final bool dark;
  final VoidCallback onTap;

  @override
  State<_NavButton> createState() => _NavButtonState();
}

class _NavButtonState extends State<_NavButton> {
  // Notifier, not setState: a press only changes the scale, but
  // setState rebuilt capsule + icon + label on every tap down/up.
  final _down = ValueNotifier<bool>(false);

  void _press(TapDownDetails d) {
    final s = context.size;
    if (s == null || s.isEmpty) return;
    _down.value = true;
  }

  void _release() => _down.value = false;

  @override
  void dispose() {
    _down.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    // Brutalism and Maximalism use a solid tab, so its icon is inverted.
    final style = styleOf(context);
    final solidTab = const ['brut', 'maxi'].contains(style);
    // Liquid glass over bright posters (Ruposh 2026-12-29):
    // the grey inactive colour (#A29F97) and off-white active
    // washed out through the glass. Brighter ink alone is
    // not enough — pure white on a yellow poster still
    // vanishes — so liquid icons/labels also get a soft
    // dark shadow (light theme: darker ink + pale shadow,
    // the mirror image). The glass stays transparent; only
    // the ink contrast rises. Other styles sit on a solid
    // bar and keep their colours untouched.
    final liquid = style == 'liquid';
    final color = widget.active
        ? (solidTab
            ? _shellOnAccent(c)
            : liquid && widget.dark
                ? Colors.white
                : _shellFg(c))
        : liquid
            ? (widget.dark
                ? const Color(0xFFDCDCDC)
                : const Color(0xFF383838))
            : _shellFgDim(c);
    final inkShadow = !liquid
        ? null
        : widget.dark
            ? Colors.black.withValues(alpha: .55)
            : Colors.white.withValues(alpha: .65);
    return Semantics(
      button: true,
      selected: widget.active,
      // TalkBack double-tap needs the semantics action; the
      // GestureDetector alone creates none.
      onTap: widget.onTap,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: _press,
        onTapUp: (_) => _release(),
        onTapCancel: _release,
        onTap: widget.onTap,
        child: ValueListenableBuilder<bool>(
          valueListenable: _down,
          // Passed through untouched: a press never rebuilds it.
          // No capsule here: the selected bubble is the
          // animated overlay in _NavBarState (liquid slide).
          child: Stack(alignment: Alignment.center, children: [
            Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                // Icon with its shadow copy 1dp below (liquid
                // only): the offset dark copy reads as a soft
                // shadow on bright art and thickens the stroke
                // a touch — Ruposh asked for whiter and/or
                // slightly bolder; both, kept subtle.
                Stack(alignment: Alignment.center, children: [
                  if (inkShadow != null)
                    Transform.translate(
                      offset: const Offset(0, 1),
                      child: widget.imageBytes != null
                          ? Image.memory(widget.imageBytes!,
                              width: 20,
                              height: 20,
                              fit: BoxFit.contain,
                              color: inkShadow,
                              colorBlendMode: BlendMode.srcIn)
                          : SizedBox.square(
                              dimension: 20,
                              child: FittedBox(
                                  child: NavIcon(widget.path!,
                                      color: inkShadow,
                                      filled: widget.filled))),
                    ),
                  if (widget.imageBytes != null)
                    // Same 20dp box as the scaled NavIcon. White-on-transparent
                    // logo tinted to the nav colour so it follows
                    // active/inactive and light/dark like the
                    // Path icons around it.
                    Image.memory(widget.imageBytes!,
                        width: 20,
                        height: 20,
                        fit: BoxFit.contain,
                        color: color,
                        colorBlendMode: BlendMode.srcIn)
                  else
                    SizedBox.square(
                        dimension: 20,
                        child: FittedBox(
                            child: NavIcon(widget.path!,
                                color: color, filled: widget.filled))),
                ]),
                const SizedBox(height: 1),
                // No horizontal padding: it stole 4dp from the
                // label, so 'Gaming Arena'/'Community' scaled
                // down harder / read as cut at the bar edge
                // (problems 49/87). FittedBox still guarantees
                // the full label, never ellipsis.
                FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(widget.label,
                        maxLines: 1,
                        softWrap: false,
                        textAlign: TextAlign.center,
                        textScaler: TextScaler.noScaling,
                        style: TextStyle(
                            height: 1,
                            fontSize:
                                MediaQuery.sizeOf(context).width < 340
                                    ? 9.5
                                    : 10.5,
                            letterSpacing: -0.2,
                            // Slightly bolder in liquid glass so
                            // the label survives bright posters;
                            // solid styles keep regular weight.
                            fontWeight: !liquid
                                ? null
                                : widget.active
                                    ? FontWeight.w700
                                    : FontWeight.w600,
                            shadows: inkShadow == null
                                ? null
                                : [
                                    Shadow(
                                        color: inkShadow,
                                        offset: const Offset(0, 1),
                                        blurRadius: 3),
                                  ],
                            color: color)),
                ),
              ],
            ),
          ]),
          builder: (_, down, child) => AnimatedScale(
            scale: down ? .92 : 1,
            duration: const Duration(milliseconds: 120),
            child: child,
          ),
        ),
      ),
    );
  }
}


/// Premium Initializing page (Ruposh 2026-12-30): smooth
/// motion-graphics feel from ONE lightweight controller —
/// transform/opacity/paint only, no blur, no image decode, so
/// the page itself cannot lag the warm-up behind it. English
/// status lines only; progress is the real finished-unit ratio
/// passed in, never animated toward a fake number.
class _InitializingPage extends StatefulWidget {
  const _InitializingPage({required this.progress, required this.line});
  final double progress;
  final String line;
  @override
  State<_InitializingPage> createState() => _InitializingPageState();
}

class _InitializingPageState extends State<_InitializingPage>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 2600))
    ..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 36),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                RepaintBoundary(
                  child: AnimatedBuilder(
                    animation: _c,
                    builder: (context, _) => CustomPaint(
                      size: const Size(190, 190),
                      painter: _InitOrb(_c.value,
                          _shellGradient(c), _shellFg(c)),
                    ),
                  ),
                ),
                const SizedBox(height: 28),
                Semantics(
                  label: 'Onair',
                  child: CustomPaint(
                    size: const Size(180, 51),
                    painter: _LoginBrand(_shellGradient(c)),
                  ),
                ),
                const SizedBox(height: 22),
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 450),
                  switchInCurve: Curves.easeOutCubic,
                  switchOutCurve: Curves.easeInCubic,
                  transitionBuilder: (child, anim) => FadeTransition(
                    opacity: anim,
                    child: SlideTransition(
                      position: Tween<Offset>(
                              begin: const Offset(0, 0.35),
                              end: Offset.zero)
                          .animate(anim),
                      child: child,
                    ),
                  ),
                  child: Text(
                    widget.line,
                    key: ValueKey<String>(widget.line),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: _shellFg(c)),
                  ),
                ),
                const SizedBox(height: 26),
                // Real progress only: width follows finished units.
                ClipRRect(
                  borderRadius: BorderRadius.circular(99),
                  child: SizedBox(
                    height: 6,
                    child: Stack(children: [
                      Positioned.fill(
                        child: ColoredBox(
                            color: _shellFg(c).withValues(alpha: .12)),
                      ),
                      FractionallySizedBox(
                        alignment: Alignment.centerLeft,
                        widthFactor: widget.progress.clamp(0.0, 1.0),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                              gradient: _shellGradient(c)),
                        ),
                      ),
                    ]),
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  '${(widget.progress.clamp(0.0, 1.0) * 100).round()}%',
                  style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: _shellFgDim(c)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Orbiting glass-orb motion graphic: three counter-rotating
/// arcs + breathing core + drifting particles, all from the
/// single controller value. Paint-only, ~40 primitives.
class _InitOrb extends CustomPainter {
  _InitOrb(this.t, this.gradient, this.ink);
  final double t; // 0..1 loop
  final Gradient gradient;
  final Color ink;

  @override
  void paint(Canvas canvas, Size size) {
    final centre = Offset(size.width / 2, size.height / 2);
    final base = size.width / 2;
    final breathe = 1 + 0.045 * math.sin(t * math.pi * 2);
    // Soft core glow (radial gradient, no blur filter).
    final coreR = base * 0.34 * breathe;
    canvas.drawCircle(
      centre,
      coreR * 1.9,
      Paint()
        ..shader = RadialGradient(colors: [
          ink.withValues(alpha: .16),
          ink.withValues(alpha: 0),
        ]).createShader(
            Rect.fromCircle(center: centre, radius: coreR * 1.9)),
    );
    canvas.drawCircle(
      centre,
      coreR,
      Paint()
        ..shader = gradient.createShader(
            Rect.fromCircle(center: centre, radius: coreR)),
    );
    // Counter-rotating arcs at three radii.
    const rings = <(double, double, double, double)>[
      // radius factor, sweep, speed, stroke
      (0.62, 4.2, 1.0, 5.0),
      (0.80, 3.1, -0.65, 3.5),
      (0.97, 1.9, 0.42, 2.5),
    ];
    for (var i = 0; i < rings.length; i++) {
      final (rf, sweep, speed, stroke) = rings[i];
      final r = base * rf * breathe;
      final rect = Rect.fromCircle(center: centre, radius: r);
      canvas.drawArc(
        rect,
        t * math.pi * 2 * speed + i * 1.7,
        sweep,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke
          ..strokeCap = StrokeCap.round
          ..shader = gradient.createShader(rect),
      );
      // Travelling bead on each ring.
      final a = t * math.pi * 2 * speed + i * 1.7 + sweep;
      canvas.drawCircle(
        centre + Offset(math.cos(a) * r, math.sin(a) * r),
        stroke * 1.15,
        Paint()..color = ink.withValues(alpha: .85),
      );
    }
    // Drifting particles, deterministic from index + t.
    for (var i = 0; i < 14; i++) {
      final seed = i * 2.399963; // golden angle spread
      final rr = base * (0.45 + 0.5 * ((i * 37) % 10) / 10);
      final a = seed + t * math.pi * 2 * (i.isEven ? 0.18 : -0.12);
      final tw = 0.35 + 0.65 * (0.5 + 0.5 * math.sin(t * math.pi * 2 + i));
      canvas.drawCircle(
        centre + Offset(math.cos(a) * rr, math.sin(a) * rr),
        1.6,
        Paint()..color = ink.withValues(alpha: .5 * tw),
      );
    }
  }

  @override
  bool shouldRepaint(_InitOrb old) =>
      old.t != t || old.gradient != gradient || old.ink != ink;
}
