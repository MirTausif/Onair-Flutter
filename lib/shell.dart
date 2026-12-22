import 'i18n.dart';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'gaming.dart';
import 'home.dart';
import 'icons.dart';
import 'live.dart';
import 'settings.dart';
import 'show.dart';
import 'sports.dart';
import 'theme.dart';

class Shell extends StatefulWidget {
  const Shell({
    super.key,
    required this.mode,
    required this.accent,
    required this.style,
    required this.onStyle,
    required this.onMode,
    required this.onAccent,
  });
  final ThemeMode mode;
  final String accent;
  final String style;
  final ValueChanged<String> onStyle;
  final ValueChanged<ThemeMode> onMode;
  final ValueChanged<String> onAccent;

  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> {
  int tab = 0;
  final visited = <int>{0};

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final dark = c.brightness == Brightness.dark;
    final pages = [
      HomeScreen(onOpenTab: (i) => setState(() => tab = i)),
      const LiveScreen(),
      const ShowScreen(),
      const SportsScreen(),
      const GamingScreen(),
      SettingsScreen(
          mode: widget.mode,
          accent: widget.accent,
          style: widget.style,
          onStyle: widget.onStyle,
          onMode: widget.onMode,
          onAccent: widget.onAccent),
    ];
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: (dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark)
          .copyWith(statusBarColor: Colors.transparent),
      // Back button goes to Home first, then leaves the app.
      child: PopScope(
        canPop: tab == 0,
        onPopInvokedWithResult: (didPop, result) {
          if (!didPop) setState(() => tab = 0);
        },
        child: Scaffold(
          extendBody: true,
          body: _Background(
            child: Stack(children: [
              // Content is cut at the status bar, the background is not.
              ClipRect(
                clipper: _BelowStatus(MediaQuery.paddingOf(context).top),
                child: IndexedStack(index: tab, children: [
                // A tab is built (and loads data) only after it is first opened.
                for (var i = 0; i < pages.length; i++)
                  (visited..add(tab)).contains(i) ? pages[i] : const SizedBox(),
                ]),
              ),
            ]),
          ),
          bottomNavigationBar:
              _NavBar(index: tab, onTap: (i) => setState(() => tab = i)),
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
    Widget glow(Alignment at, Color color, Widget child) => DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
                center: at,
                radius: 1.1,
                colors: [color, color.withValues(alpha: 0)]),
          ),
          child: child,
        );
    return ColoredBox(
      color: c.surface,
      child: glow(
        const Alignment(-1, -1),
        mono
            ? const Color(0xFF5A73C8).withValues(alpha: dark ? .24 : .16)
            : c.primary.withValues(alpha: dark ? .22 : .16),
        glow(
          const Alignment(1, .9),
          const Color(0xFF8A5AC8).withValues(alpha: dark ? .09 : .06),
          styleOf(context) == 'liquid'
              ? glow(
                  const Alignment(.56, -.28),
                  (mono ? const Color(0xFF62DCD3) : c.primary)
                      .withValues(alpha: dark ? .13 : .10),
                  SizedBox.expand(child: child),
                )
              : SizedBox.expand(child: child),
        ),
      ),
    );
  }
}

/// Room for the status bar on top and the floating bar at the bottom.
EdgeInsets _pagePadding(BuildContext context) {
  final p = MediaQuery.paddingOf(context);
  return EdgeInsets.fromLTRB(14, p.top + 16, 14, p.bottom + 16);
}

class _Title extends StatelessWidget {
  const _Title(this.text);
  final String text;
  @override
  Widget build(BuildContext context) => Text(text,
      style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w800));
}

const _labels = ['Home', 'Live TV', 'Show', 'Sports', 'Gaming Arena', 'Settings'];
final _paths = [
  homeIcon(),
  liveIcon(),
  showIcon(),
  sportIcon(),
  gameIcon(),
  settingsIcon(),
];

/// Floating liquid glass bar with a capsule that slides to the active tab.
class _NavBar extends StatelessWidget {
  const _NavBar({required this.index, required this.onTap});
  final int index;
  final ValueChanged<int> onTap;

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final dark = c.brightness == Brightness.dark;
    final r = BorderRadius.circular(31);
    final Widget items = LayoutBuilder(builder: (context, box) {
                    final w = box.maxWidth / _labels.length;
                    return Stack(children: [
                      AnimatedPositioned(
                        duration: Duration(
                            milliseconds: gfxOf(context) == 'lite' ? 0 : 320),
                        curve: Curves.easeOutCubic,
                        left: w * index,
                        top: 0,
                        bottom: 0,
                        width: w,
                        child: _Capsule(dark: dark),
                      ),
                      Row(children: [
                        for (var i = 0; i < _labels.length; i++)
                          Expanded(
                            child: _NavButton(
                              label: tr(_labels[i]),
                              path: _paths[i],
                              filled: i == 4,
                              active: i == index,
                              onTap: () => onTap(i),
                            ),
                          ),
                      ]),
                    ]);
                  });
    final gfx = gfxOf(context);
    if (styleOf(context) == 'liquid' && gfx == 'lite') {
      return SafeArea(
        top: false,
        minimum: const EdgeInsets.only(bottom: 12),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Container(
            height: 62,
            padding: const EdgeInsets.all(5),
            decoration: BoxDecoration(
              borderRadius: r,
              color: c.surface,
              border: Border.all(color: c.outline),
            ),
            child: items,
          ),
        ),
      );
    }
    if (styleOf(context) != 'liquid') {
      return SafeArea(
        top: false,
        minimum: const EdgeInsets.only(bottom: 12),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          // See-through styles need a solid base, or page text shows through.
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: r,
              color: const ['glass', 'spat'].contains(styleOf(context))
                  ? c.surface.withValues(alpha: .92)
                  : null,
            ),
            child: Container(
              height: 62,
              padding: const EdgeInsets.all(5),
              decoration: styleBox(context, 31),
              child: items,
            ),
          ),
        ),
      );
    }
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
          ]),
          child: ClipRRect(
            borderRadius: r,
            child: BackdropFilter(
              filter: ImageFilter.blur(
                  sigmaX: gfx == 'balanced' ? 8 : 16,
                  sigmaY: gfx == 'balanced' ? 8 : 16),
              child: CustomPaint(
                foregroundPainter: const GlassEdge(31),
                child: Container(
                  height: 62,
                  color: dark
                      ? Colors.white.withValues(alpha: .08)
                      : Colors.white.withValues(alpha: .55),
                  padding: const EdgeInsets.all(5),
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
              borderRadius: BorderRadius.circular(28),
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
                'clay' => 22,
                'neo' => 18,
                _ => 26,
              }),
              border: style == 'skeu'
                  ? Border.all(color: black.withValues(alpha: .35))
                  : null),
        },
      );
    }
    return CustomPaint(
      foregroundPainter: const GlassEdge(26),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(26),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: dark
                ? [
                    Colors.white.withValues(alpha: .24),
                    Colors.white.withValues(alpha: .07),
                  ]
                : [
                    Colors.black.withValues(alpha: .05),
                    Colors.black.withValues(alpha: .09),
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
    required this.onTap,
  });
  final String label;
  final Path path;
  final bool filled;
  final bool active;
  final VoidCallback onTap;

  @override
  State<_NavButton> createState() => _NavButtonState();
}

class _NavButtonState extends State<_NavButton> {
  bool _down = false;
  Alignment _at = Alignment.center;

  void _press(TapDownDetails d) {
    final s = context.size!;
    setState(() {
      _down = true;
      _at = Alignment(d.localPosition.dx / s.width * 2 - 1,
          d.localPosition.dy / s.height * 2 - 1);
    });
  }

  void _release() => setState(() => _down = false);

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
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: _press,
        onTapUp: (_) => _release(),
        onTapCancel: _release,
        onTap: widget.onTap,
        child: AnimatedScale(
          scale: _down ? .92 : 1,
          duration: const Duration(milliseconds: 120),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(26),
              // Light starts at the touched point.
              gradient: RadialGradient(center: _at, radius: .9, colors: [
                c.primary.withValues(alpha: _down ? .30 : 0),
                c.primary.withValues(alpha: 0),
              ]),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                NavIcon(widget.path, color: color, filled: widget.filled),
                const SizedBox(height: 2),
                Text(widget.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textScaler: TextScaler.noScaling,
                    style: TextStyle(fontSize: 11, color: color)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
