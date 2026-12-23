import 'i18n.dart';
import 'dart:async';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'adult.dart' show AdultGate;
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
/// Google (white pill), Continue as guest, guest note. Firebase
/// config is missing in this build, so Google cannot really sign in — the
/// tap says that honestly instead of faking a login. Guest enters
/// and the choice is remembered (authMode pref, playlists.dart);
/// Settings > Profile can sign out / switch back to this screen.
class LoginScreen extends StatelessWidget {
  const LoginScreen({super.key});

  Future<void> _google(BuildContext context) => showDialog<void>(
        context: context,
        builder: (d) => GlassSheet(
            child: AlertDialog(
          title: Text(tr('Google login is not available yet')),
          content: Text(tr(
              'Firebase is not configured in this build, so Google '
              'login is not available. Continue as a guest — favorites, '
              'playlists and '
              'My Shows will be saved on this phone. Google login will '
              'work once Firebase is configured.')),
          actions: [
            FilledButton(
                onPressed: () => Navigator.pop(d),
                child: Text(tr('Got it'))),
          ],
            )),
      );

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final p = MediaQuery.paddingOf(context);
    return Scaffold(
      body: _Background(
        child: SafeArea(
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
                  onTap: () => _google(context),
                  child: GestureDetector(
                    onTap: () => _google(context),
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
                            child: Text(tr('Continue with Google'),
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
                  onTap: chooseGuest,
                  child: GestureDetector(
                    onTap: chooseGuest,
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
                    tr('As a guest, everything works without login. '
                        'Favorites, playlists and My Shows are saved on '
                        'this phone only — they will not sync to another '
                        'phone, because Firebase is not configured yet.'),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: 13, color: c.onSurfaceVariant)),
              ],
            ),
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

/// Tab order (home.dart relies on these). Old app nav was Home,
/// Live TV, Show, Sports, Gaming Arena, Settings — YouTube was
/// never in the nav (Ruposh 2026-12-23, it opens from Home/
/// Categories). 5 visible, then scroll: 0 Home, 1 Live TV, 2 Show,
/// 3 Sports, 4 Gaming Arena, then 5 Settings, 6 Community,
/// 7 Categories, 8 Cast, 9 Adult, 10 Manga.
class _ShellState extends State<Shell> {
  int tab = 0;
  final visited = <int>{0};
  bool _userMoved = false;

  @override
  void initState() {
    super.initState();
    // Process-death restore: reopen on the tab the user left. A tap
    // before the pref lands wins over the restore. Adult/Manga (9/10)
    // are never restored: with the gate ON and no PIN, _GatedPage
    // would open straight into Adult on a cold start — those tabs
    // are entered by tap only, gate/PIN asked as usual.
    getPref('shellTab').then((v) {
      final int? saved = int.tryParse(v ?? '');
      if (!mounted || _userMoved || saved == null) return;
      if (saved < 0 || saved > 8 || saved == tab) return; // 9/10 gated, never restored
      setState(() {
        tab = saved;
        visited.add(saved);
      });
    }).catchError((Object e) { debugPrint('Tab pref: $e'); return null; });
    // FPS meter pref must apply at startup, not only after Settings
    // has been opened once.
    // A toggle flipped in Settings before this read lands wins
    // over the restore (it used to snap back).
    final fpsBefore = fpsMeterOn.value;
    getPref('fpsMeter')
        .then((v) {
          if (fpsMeterOn.value == fpsBefore) fpsMeterOn.value = v == '1';
        })
        .catchError((Object e) { debugPrint('FPS pref: $e'); });
  }

  void _go(int i) {
    _userMoved = true;
    // Tapping the current tab rebuilt the whole shell (IndexedStack
    // + nav) and rewrote the pref for no change.
    if (i == tab) return;
    setPref('shellTab', '$i');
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
    7: CategoriesScreen(onOpenTab: _go),
    8: const CastScreen(),
    9: _GatedPage(
        title: 'Adult', icon: adultIcon(), page: widget.adultPage),
    10: _GatedPage(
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
      for (var i = 6; i <= 10; i++) _fixedPages[i]!,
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
          body: _Background(
            child: Stack(children: [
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
          ),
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

/// Near-black base with faint blue and violet light, like the old app.
class _Background extends StatelessWidget {
  const _Background({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final dark = c.brightness == Brightness.dark;
    // Mono keeps the old navy tint; other colors tint with their accent.
    final mono = c.primary == c.onSurface;
    // One RepaintBoundary painter for base + all glows. Before, three
    // nested full-screen DecoratedBox gradients sat in the same layer
    // tree as the scrolling content and repainted with it.
    return Stack(fit: StackFit.expand, children: [
      RepaintBoundary(
        child: CustomPaint(
          painter: _GlowPainter(
            base: c.surface,
            glows: [
              (
                const Alignment(-1, -1),
                mono
                    ? const Color(0xFF5A73C8)
                        .withValues(alpha: dark ? .24 : .16)
                    : c.primary.withValues(alpha: dark ? .22 : .16)
              ),
              (
                const Alignment(1, .9),
                const Color(0xFF8A5AC8).withValues(alpha: dark ? .09 : .06)
              ),
              if (styleOf(context) == 'liquid') ...[
                (
                  const Alignment(.56, -.28),
                  (mono ? OnairGlass.blue : c.primary)
                      .withValues(alpha: dark ? .12 : .09)
                ),
                // Violet pool behind the floating nav, like old app.
                (
                  const Alignment(0, 1.05),
                  OnairGlass.violet.withValues(alpha: dark ? .14 : .08)
                ),
              ],
            ],
          ),
        ),
      ),
      child,
    ]);
  }
}

class _GlowPainter extends CustomPainter {
  const _GlowPainter({required this.base, required this.glows});
  final Color base;
  final List<(Alignment, Color)> glows;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = base);
    final radius = 1.1 * (size.width < size.height ? size.width : size.height);
    for (final (at, color) in glows) {
      final center = Offset(
          (at.x + 1) / 2 * size.width, (at.y + 1) / 2 * size.height);
      canvas.drawRect(
        Offset.zero & size,
        Paint()
          ..shader = RadialGradient(
                  colors: [color, color.withValues(alpha: 0)])
              .createShader(Rect.fromCircle(center: center, radius: radius)),
      );
    }
  }

  @override
  bool shouldRepaint(_GlowPainter old) {
    if (old.base != base || old.glows.length != glows.length) return true;
    for (var i = 0; i < glows.length; i++) {
      if (old.glows[i] != glows[i]) return true;
    }
    return false;
  }
}

const _labels = [
  'Home',
  'Live TV',
  'Show',
  'Sports',
  'Gaming Arena',
  'Settings',
  'Community',
  'Categories',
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
  categoriesIcon(),
  castIcon(),
  adultIcon(),
  mangaIcon(),
];

/// 18+ gate for Adult/Manga. Listens to AdultGate.enabled live, so
/// toggling "I am above 18" in Settings re-gates (or unlocks) this
/// already-visited tab immediately. The Adult page additionally needs
/// the PIN when one is set: opening the tab directly used to bypass
/// the PIN that only the Categories entry tile asked for.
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
    input.dispose();
    if (ok == true && mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    // unlockTick too: entering the PIN elsewhere (Settings/Categories)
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
    final r = BorderRadius.circular(31);
    final gfx = gfxOf(context);
    final Widget items = LayoutBuilder(builder: (context, box) {
      // 5 visible (Ruposh 2026-12-23); the rest scroll sideways.
      final w = box.maxWidth / 5;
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
        // Old frames: the active highlight is a CIRCLE around the
        // icon only, label below it outside the circle (Gaming
        // frame). The old 60x50 capsule around icon+label read as
        // a rounded rectangle and crowded the neighbour label.
        itemBuilder: (_, i) => _NavButton(
          label: tr(_labels[i]),
          path: _paths[i],
          filled: i == 4,
          active: i == widget.index,
          dark: dark,
          onTap: () => widget.onTap(i),
        ),
      );
    });
    // Lite/Balanced: no backdrop blur at all, just a solid/translucent bar.
    if (gfx != 'high' || styleOf(context) != 'liquid') {
      return SafeArea(
        top: false,
        minimum: const EdgeInsets.only(bottom: 12),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: r,
              color: styleOf(context) == 'liquid'
                  ? c.surface.withValues(alpha: .94)
                  : (const ['glass', 'spat'].contains(styleOf(context))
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
                    styleOf(context) == 'liquid' && gfx != 'lite'
                        ? GlassEdge(31, simple: true, dark: dark)
                        : null,
                child: Container(
              height: 62,
              // Vertical only: horizontal padding stacked with the
              // capsule's 6dp inset into an 11dp edge gap at the
              // first/last tab. Now the edge gap is 6dp, same as
              // top/bottom, and the capsule stays fully inside.
              padding: const EdgeInsets.symmetric(vertical: 5),
              decoration: styleOf(context) == 'liquid'
                  ? BoxDecoration(
                      borderRadius: r,
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: dark
                            ? [
                                OnairGlass.violet.withValues(alpha: .20),
                                OnairGlass.blue.withValues(alpha: .08),
                              ]
                            : [
                                Colors.white.withValues(alpha: .75),
                                OnairGlass.blue.withValues(alpha: .18),
                              ],
                      ))
                  : styleBox(context, 31),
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
                color: OnairGlass.violet.withValues(alpha: dark ? .22 : .12),
                blurRadius: 26,
                offset: const Offset(0, 6),
                blurStyle: BlurStyle.outer),
          ]),
          child: ClipRRect(
            borderRadius: r,
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
              child: CustomPaint(
                foregroundPainter: GlassEdge(31, dark: dark),
                child: Container(
                  height: 62,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: dark
                          ? [
                              OnairGlass.violet.withValues(alpha: .18),
                              Colors.white.withValues(alpha: .06),
                              OnairGlass.blue.withValues(alpha: .10),
                            ]
                          : [
                              Colors.white.withValues(alpha: .62),
                              OnairGlass.violet.withValues(alpha: .12),
                              OnairGlass.blue.withValues(alpha: .16),
                            ],
                    ),
                  ),
                  // Vertical only: horizontal padding stacked with the
                  // capsule's 6dp inset into an 11dp edge gap at the
                  // first/last tab. Now the edge gap is 6dp, same as
                  // top/bottom, and the capsule stays fully inside.
                  padding: const EdgeInsets.symmetric(vertical: 5),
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
    return CustomPaint(
      foregroundPainter: GlassEdge(18, dark: dark),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(18),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: dark
                ? [
                    Colors.white.withValues(alpha: .30),
                    OnairGlass.violet.withValues(alpha: .16),
                    Colors.white.withValues(alpha: .07),
                  ]
                : [
                    Colors.white.withValues(alpha: .85),
                    OnairGlass.violet.withValues(alpha: .14),
                  ],
          ),
          boxShadow: gfxOf(context) == 'lite'
              ? const []
              : [
                  BoxShadow(
                      color: OnairGlass.violet
                          .withValues(alpha: dark ? .28 : .16),
                      blurRadius: 14,
                      blurStyle: BlurStyle.outer),
                ],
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
  bool _down = false;
  

  void _press(TapDownDetails d) {
    final s = context.size;
    if (s == null || s.isEmpty) return;
    setState(() => _down = true);
  }

  void _release() {
    if (_down) setState(() => _down = false);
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
        child: AnimatedScale(
          scale: _down ? .92 : 1,
          duration: const Duration(milliseconds: 120),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              // 36dp circle around the icon only (old frames);
              // press light stays inside the same circle instead
              // of spilling over the whole item rectangle.
              AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(18),
                  gradient: RadialGradient(
                      center: Alignment.center,
                      radius: .9,
                      colors: [
                        c.primary.withValues(alpha: _down ? .30 : 0),
                        c.primary.withValues(alpha: 0),
                      ]),
                ),
                child: Stack(alignment: Alignment.center, children: [
                  if (widget.active)
                    Positioned.fill(child: _Capsule(dark: widget.dark)),
                  NavIcon(widget.path,
                      color: color, filled: widget.filled),
                ]),
              ),
              const SizedBox(height: 2),
              // 5 tabs visible: each item is ~65dp on a 360dp
              // phone, so 'Categories'/'Community' (and 'Gaming
              // Arena') ellipsized to 'Categori…'/'Communit…'.
              // Fit the WHOLE label instead: FittedBox scales the
              // text down just enough to fit the item width, so
              // no label is ever cut; short labels stay full size.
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
                          // 36 circle + 2 + label must fit the 52dp
                          // inner bar height without overflow.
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
        ),
      ),
    );
  }
}
