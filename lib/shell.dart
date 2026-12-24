import 'i18n.dart';
import 'dart:async';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'adult.dart' show AdultGate, adultSettingsBuilder;
import 'bridge.dart';
import 'cast.dart';
import 'community.dart';
import 'gaming.dart';
import 'home.dart';
import 'icons.dart';
import 'live.dart';
import 'playlists.dart' show chooseGuest, onairAccentGradient, onairAccentInk;
import 'settings.dart';
import 'show.dart';
import 'sports.dart';
import 'theme.dart';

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
    await showDialog<void>(
      context: context,
      builder: (d) => GlassSheet(
          child: AlertDialog(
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
          )),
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
                    painter: _LoginBrand(onairAccentGradient(context)),
                  ),
                ),
                const SizedBox(height: 16),
                Text(tr('Welcome to Onair'),
                    style: TextStyle(
                        fontSize: 26,
                        fontWeight: FontWeight.w800,
                        color: c.onSurface)),
                const SizedBox(height: 8),
                Text(
                    tr('Live TV, movies, series and much more — '
                        'all in one app.'),
                    style: TextStyle(color: c.onSurfaceVariant)),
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
                            colors: [Colors.white, Color(0xFFE9E7E0)]),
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
                          const Text('G',
                              style: TextStyle(
                                  fontSize: 20,
                                  fontWeight: FontWeight.w900,
                                  color: Color(0xFF4285F4))),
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
                        gradient: onairAccentGradient(context),
                        borderRadius: BorderRadius.circular(28),
                        border: Border.all(color: Colors.white38),
                        boxShadow: OnairGlass.glowShadow(context),
                      ),
                      child: Text(tr('Continue as guest'),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w800,
                              color: onairAccentInk(context))),
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                Text(
                    tr('Guests can watch everything. '
                        'Community chat needs sign-in.'),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: 13, color: c.onSurfaceVariant)),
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
/// 3 Sports, 4 Gaming Arena, then 5 Settings, 6 Community,
/// 7 Cast, 8 Adult, 9 Manga.
class _ShellState extends State<Shell> {
  int tab = 0;
  final visited = <int>{0};
  bool _userMoved = false;

  @override
  void initState() {
    super.initState();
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
    // before the pref lands wins over the restore. Adult/Manga (8/9)
    // are never restored: with the gate ON and no PIN, _GatedPage
    // would open straight into Adult on a cold start — those tabs
    // are entered by tap only, gate/PIN asked as usual.
    // Saved format '2:<tab>' is current. A bare number is from
    // before Categories left the nav (7 Categories, 8 Cast,
    // 9 Adult, 10 Manga): map Cast 8->7, drop Categories 7 to
    // Home, never restore the gated 9/10 — a stale 8 must not
    // land on Adult now that 8 means Adult.
    getPref('shellTab').then((v) {
      final String raw = v ?? '';
      final bool current = raw.startsWith('2:');
      int? saved = int.tryParse(current ? raw.substring(2) : raw);
      if (!current && saved != null) {
        saved = saved <= 6 ? saved : (saved == 8 ? 7 : null);
      }
      if (!mounted || _userMoved || saved == null) return;
      if (saved < 0 || saved > 7 || saved == tab) return; // 8/9 gated, never restored
      final int target = saved;
      setState(() {
        tab = target;
        visited.add(target);
      });
    }).catchError((Object e) { debugPrint('Tab pref: $e'); return null; });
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
        .catchError((Object e) { debugPrint('FPS pref: $e'); });
  }

  void _go(int i) {
    if (i < 0 || i > 9) return; // stale index from a removed tab
    _userMoved = true;
    // Tapping the current tab rebuilt the whole shell (IndexedStack
    // + nav) and rewrote the pref for no change.
    if (i == tab) return;
    setPref('shellTab', '2:$i');
    setState(() {
      tab = i;
      visited.add(i);
    });
  }

  // Built once: recreating every page on each shell rebuild was a rebuild
  // storm for all visited tabs. Settings is rebuilt only for its props.
  late final _fixedPages = <int, Widget>{
    0: HomeScreen(onOpenTab: _go),
    1: const LiveScreen(),
    2: const ShowScreen(),
    3: const SportsScreen(),
    4: const GamingScreen(),
    6: const CommunityScreen(),
    7: const CastScreen(),
    8: _GatedPage(
        title: 'Adult', icon: adultIcon(), page: widget.adultPage),
    9: _GatedPage(
        title: 'Manga', icon: mangaIcon(), page: widget.mangaPage),
  };

  // Settings was the only page rebuilt as a NEW widget on every
  // shell build (every tab tap rebuilt the whole Settings tree,
  // incl. its section closures, even while hidden). Cache the
  // instance like _fixedPages; recreate only when its props change.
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
    final pages = <Widget>[
      for (var i = 0; i < 5; i++) _fixedPages[i]!,
      _settings(),
      for (var i = 6; i <= 9; i++) _fixedPages[i]!,
    ];
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: (dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark)
          .copyWith(statusBarColor: Colors.transparent),
      // Back button goes to Home first, then leaves the app.
      child: PopScope(
        canPop: tab == 0,
        onPopInvokedWithResult: (didPop, result) {
          if (!didPop) _go(0);
        },
        child: Scaffold(
          extendBody: true,
          // Transparent: the root navy gradient (main.dart) is
          // the background for every tab, same as every page.
          backgroundColor: Colors.transparent,
          body: Stack(children: [
              // Content is cut at the status bar, the background is not.
              ClipRect(
                clipper: _BelowStatus(MediaQuery.paddingOf(context).top),
                child: IndexedStack(index: tab, children: [
                // A tab is built (and loads data) only after first opened,
                // and each page repaints independently of its neighbours.
                for (var i = 0; i < pages.length; i++)
                  visited.contains(i)
                      // TickerMode off for hidden tabs: a spinner or
                      // animation in a visited-but-hidden tab kept
                      // scheduling frames (and repainting) forever
                      // under IndexedStack. It resumes on return.
                      ? RepaintBoundary(
                          child: TickerMode(
                              enabled: i == tab, child: pages[i]))
                      : const SizedBox(),
                ]),
              ),
              ValueListenableBuilder<bool>(
                valueListenable: fpsMeterOn,
                builder: (_, on, __) => on
                    ? Positioned(
                        top: MediaQuery.paddingOf(context).top + 6,
                        right: 12,
                        child: const _FpsMeter())
                    : const SizedBox(),
              ),
            ]),
          bottomNavigationBar: _NavBar(index: tab, onTap: _go),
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
  'Sports',
  'Gaming Arena',
  'Settings',
  'Community',
  'Cast',
  'Adult',
  'Manga',
];
final _paths = [
  homeIcon(),
  liveIcon(),
  showIcon(),
  sportIcon(),
  gameIcon(),
  settingsIcon(),
  chatIcon(),
  castIcon(),
  adultIcon(),
  mangaIcon(),
];

/// 18+ gate for Adult/Manga. Listens to AdultGate.enabled live, so
/// toggling "I am above 18" in Settings re-gates (or unlocks) this
/// already-visited tab immediately. The Adult page additionally needs
/// the PIN when one is set: opening the tab directly used to bypass
/// the PIN asked for elsewhere.
class _GatedPage extends StatefulWidget {
  const _GatedPage({required this.title, required this.icon, this.page});
  final String title;
  final Path icon;
  final WidgetBuilder? page;
  @override
  State<_GatedPage> createState() => _GatedPageState();
}

class _GatedPageState extends State<_GatedPage> {
  bool _askingPin = false;
  // Manga is PIN-gated too (mangaAdultAllowed == AdultGate.open):
  // without this the Manga tab showed a dead '18+ is OFF' page with
  // no PIN entry anywhere on it.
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
    final input = TextEditingController();
    var wrong = false;
    final ok = await showDialog<bool>(
      context: context,
      // Wrong PIN used to close the dialog silently, forcing a
      // reopen for every typo. Stay open and say so.
      builder: (d) => StatefulBuilder(
        builder: (d, setLocal) {
          void submit() {
            if (AdultGate.checkPin(input.text.trim())) {
              Navigator.pop(d, true);
            } else {
              setLocal(() => wrong = true);
            }
          }

          return GlassSheet(
              child: AlertDialog(
            title: const Text('Adult PIN'),
            content: TextField(
              controller: input,
              autofocus: true,
              obscureText: true,
              keyboardType: TextInputType.number,
              maxLength: 8,
              onSubmitted: (_) => submit(),
              style: TextStyle(color: Theme.of(d).colorScheme.onSurface),
              decoration: InputDecoration(
                  labelText: 'PIN',
                  errorText: wrong ? 'Wrong PIN' : null),
            ),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(d, false),
                  child: const Text('Cancel')),
              FilledButton(onPressed: submit, child: const Text('Unlock')),
            ],
              ));
        },
      ),
    );
    // Dialog exit animation still rebuilds the TextField after
    // the future completes; disposing now crashed it (adult.dart
    // _askPin pattern).
    Future<void>.delayed(const Duration(milliseconds: 400), input.dispose);
    if (ok == true && mounted) setState(() {});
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
              style:
                  const TextStyle(fontSize: 30, fontWeight: FontWeight.w800)),
          const SizedBox(height: 16),
          RepaintBoundary(
            child: Glass(
              glow: true,
              radius: 26,
              padding: const EdgeInsets.all(22),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  NavIcon(widget.icon, color: c.onSurface),
                  const SizedBox(height: 14),
                  Text(
                      adult && _needsPin
                          ? 'Enter your Adult PIN to continue.'
                          : adult
                              ? '${tr(widget.title)} is on. This section opens here.'
                              : 'This section is for adults only.',
                      style: const TextStyle(
                          fontSize: 17, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 8),
                  Text(
                      adult
                          ? 'Turn it off any time in Settings.'
                          : 'Confirm you are above 18 to continue. You can turn this off any time in Settings.',
                      style: TextStyle(color: c.onSurfaceVariant)),
                  const SizedBox(height: 18),
                  if (!adult)
                    FilledButton(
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
                        onPressed: _askPin, child: const Text('Enter PIN')),
                ],
              ),
            ),
          ),
        ];
        return ListView.builder(
          physics: const BouncingScrollPhysics(),
          padding: EdgeInsets.fromLTRB(14, p.top + 16, 14, p.bottom + 96),
          itemCount: items.length,
          itemBuilder: (_, i) => items[i],
        );
      },
    );
  }
}

/// Small FPS readout (Settings toggle). Updates twice a second from
/// frame timings; removed entirely when the toggle is off.
class _FpsMeter extends StatefulWidget {
  const _FpsMeter();
  @override
  State<_FpsMeter> createState() => _FpsMeterState();
}

class _FpsMeterState extends State<_FpsMeter> {
  double _fps = 0;
  int _frames = 0;
  final _watch = Stopwatch()..start();
  Timer? _idle;

  void _timings(List<FrameTiming> timings) {
    // Wall-clock rate: summing totalSpan reported ~60 even when frames
    // were sparse, hiding the very jank the meter exists to show.
    _frames += timings.length;
    final ms = _watch.elapsedMilliseconds;
    if (ms >= 500) {
      final fps = _frames * 1000 / ms;
      _frames = 0;
      _watch.reset();
      if (mounted && (fps - _fps).abs() > 0.5) setState(() => _fps = fps);
    }
  }

  @override
  void initState() {
    super.initState();
    SchedulerBinding.instance.addTimingsCallback(_timings);
    // Timings only arrive with frames: on an idle screen the last
    // value (e.g. 60) stayed up forever, hiding that nothing was
    // rendering. Drop to 0 when no frame lands for a second.
    _idle = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_watch.elapsedMilliseconds >= 1000) {
        _frames = 0;
        _watch.reset();
        if (mounted && _fps != 0) setState(() => _fps = 0);
      }
    });
  }

  @override
  void dispose() {
    _idle?.cancel();
    SchedulerBinding.instance.removeTimingsCallback(_timings);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: .55),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: Colors.white24),
          ),
          child: Text('${_fps.toStringAsFixed(0)} FPS',
              style: const TextStyle(color: Colors.white, fontSize: 11)),
        ),
      );
}

/// Floating liquid glass bar: scrolls sideways, exactly 5 tabs visible
/// capsule slides to the active tab and the bar auto-scrolls to reveal it.
class _NavBar extends StatefulWidget {
  const _NavBar({required this.index, required this.onTap});
  final int index;
  final ValueChanged<int> onTap;
  @override
  State<_NavBar> createState() => _NavBarState();
}

class _NavBarState extends State<_NavBar> {
  final _scroll = ScrollController();
  double _itemW = 0;
  bool _revealQueued = false;

  // Button widgets cached per tab: every shell rebuild (each tab
  // tap) recreated all 10 buttons, so the ListView rebuilt every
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
      filled: i == 4,
      active: active,
      dark: dark,
      onTap: () => widget.onTap(i),
    );
    _btnCache[i] = (active, dark, lang, w);
    return w;
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(_NavBar old) {
    super.didUpdateWidget(old);
    if (old.index != widget.index) _reveal();
  }

  void _reveal() {
    if (!_scroll.hasClients || _itemW <= 0) return;
    // Already fully visible: leave the bar where it is. Centring
    // on every tap made tapping the visible edge tab (Gaming
    // Arena, 5th of 5) scroll Home/Live TV away for no reason.
    final offset = _scroll.offset;
    final start = widget.index * _itemW;
    if (start >= offset - 0.5 && start + _itemW <= offset + _itemW * 5 + 0.5) {
      return;
    }
    final target = (widget.index - 2) * _itemW;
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
    final r = BorderRadius.circular(26);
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
      return ListView.builder(
        controller: _scroll,
        scrollDirection: Axis.horizontal,
        // Clamping, not bouncing: overscroll at the first/last
        // tab opened a visible gap between the selected capsule
        // and the bar edge (Manga screenshot, Ruposh 2026-12-23).
        physics: const ClampingScrollPhysics(),
        itemCount: _labels.length,
        itemExtent: w,
        // All 10 buttons built once: the default 250px cacheExtent
        // rebuilt nav buttons mid-scroll as they entered it.
        cacheExtent: w * _labels.length,
        addAutomaticKeepAlives: false,
        // Old frames: the active highlight is a CIRCLE around the
        // icon only, label below it outside the circle (Gaming
        // frame). The old 60x50 capsule around icon+label read as
        // a rounded rectangle and crowded the neighbour label.
        itemBuilder: (_, i) => _button(i, dark),
      );
    });
    // Lite/Balanced: no backdrop blur at all, just a solid/translucent bar.
    if (gfx != 'high' || style != 'liquid') {
      return SafeArea(
        top: false,
        minimum: const EdgeInsets.only(bottom: 12),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: r,
              color: style == 'liquid'
                  ? c.surface.withValues(alpha: .94)
                  : (const ['glass', 'spat'].contains(style)
                      ? c.surface.withValues(alpha: .92)
                      : null),
            ),
            // Clip to the bar radius: without it the press light
            // and first/last item painted square corners past
            // the rounded edge (the high branch already clips).
            child: ClipRRect(
              borderRadius: r,
              child: CustomPaint(
                foregroundPainter:
                    style == 'liquid' && gfx != 'lite'
                        ? GlassEdge(26, simple: true, dark: dark)
                        : null,
                child: Container(
              height: 62,
              // Vertical only: horizontal padding stacked with the
              // capsule's 6dp inset into an 11dp edge gap at the
              // first/last tab. Now the edge gap is 6dp, same as
              // top/bottom, and the capsule stays fully inside.
              padding: const EdgeInsets.all(6),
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
                  : styleBox(context, 26),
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
      minimum: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: DecoratedBox(
          decoration: BoxDecoration(borderRadius: r, boxShadow: [
            BoxShadow(
                color: Colors.black.withValues(alpha: dark ? .5 : .14),
                blurRadius: 18,
                blurStyle: BlurStyle.outer),
            BoxShadow(
                color: const Color(0xFFFFFFFF).withValues(alpha: dark ? .14 : .10),
                blurRadius: 26,
                offset: const Offset(0, 6),
                blurStyle: BlurStyle.outer),
          ]),
          child: ClipRRect(
            borderRadius: r,
            child: BackdropFilter(
              // Sigma 12, not 18: this blur re-runs over scrolling
              // content every frame; 12 keeps the frosted look at
              // roughly half the GPU cost on a 120Hz panel.
              filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
              child: CustomPaint(
                foregroundPainter: GlassEdge(26, dark: dark),
                child: Container(
                  height: 62,
                  decoration: BoxDecoration(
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
                  padding: const EdgeInsets.all(6),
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
      final tint = c.primary.withValues(alpha: dark ? .16 : .14);
      return DecoratedBox(
        decoration: switch (style) {
          'brut' => BoxDecoration(color: c.primary),
          'maxi' => BoxDecoration(
              color: c.primary, borderRadius: BorderRadius.circular(12)),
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
    return CustomPaint(
      foregroundPainter: GlassEdge(20, dark: dark),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: dark
                ? [
                    Colors.white.withValues(alpha: .16),
                    Colors.white.withValues(alpha: .10),
                  ]
                : [
                    Colors.white.withValues(alpha: .85),
                    Colors.white.withValues(alpha: .55),
                  ],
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
    required this.filled,
    required this.active,
    required this.dark,
    required this.onTap,
  });
  final String label;
  final Path path;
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
    final solidTab = const ['brut', 'maxi'].contains(styleOf(context));
    final color = widget.active
        ? (solidTab ? c.onPrimary : c.onSurface)
        : c.onSurfaceVariant;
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
          child: Stack(alignment: Alignment.center, children: [
            if (widget.active)
              Positioned.fill(
                  left: 2, right: 2, child: _Capsule(dark: widget.dark)),
            Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                NavIcon(widget.path, color: color, filled: widget.filled),
                const SizedBox(height: 2),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: FittedBox(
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
                                    ? 10
                                    : 11,
                            color: color)),
                  ),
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
