import 'dart:async';
import 'net_image.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart';
import 'i18n.dart';
import 'theme.dart';
import 'voice_input.dart';

const _ch = MethodChannel('onair');

/// Device-image upload (part 59) goes through the Worker only: no
/// Cloudinary preset or API key in the app. Contract (full spec in
/// reports/WORKER-SPECS-C.md):
///   POST /community/upload  multipart field "file" (jpg/png/webp/gif,
///        <=8 MB), Authorization: Bearer <Firebase ID token>
///        -> 200 {"url":"https://res.cloudinary.com/..."}
///   401 no/invalid token, 413 too large, 415 not an image, 429 limited.
/// The returned URL must be on a host _media() already trusts, because
/// chat messages carry it as [img]<url> / [gif]<url> like the old app.
const _uploadUrl = 'https://onair-ai.tausif01729.workers.dev/community/upload';


// ── Community visual system (2027-01-01 redesign, Ruposh refs) ──
// Everything follows the theme accent except own bubbles, which
// are always vivid purple. Mono accent = black/white/grey only.

bool _commMono(ColorScheme c) =>
    c.primary == accents['mono']![c.brightness == Brightness.dark ? 0 : 1];

bool _commViolet(ColorScheme c) =>
    c.primary == accents['violet']![c.brightness == Brightness.dark ? 0 : 1];

/// Foreground ink. The theme's onSurface/onSurfaceVariant are warm
/// beige in mono (F3F1EA / A29F97 / 6B6860) — Ruposh: mono is only
/// black/white/grey, no beige anywhere. Mono therefore paints pure
/// white / #131313 and pure greys; colour themes keep the theme
/// text colours unchanged. EVERY community text/icon/border/fill
/// that used onSurface(Variant) goes through these two helpers.
Color _commFg(ColorScheme c) => _commMono(c)
    ? (c.brightness == Brightness.dark
        ? Colors.white
        : const Color(0xFF131313))
    : c.onSurface;

Color _commFgDim(ColorScheme c) => _commMono(c)
    ? (c.brightness == Brightness.dark
        ? const Color(0xFFABABAB)
        : const Color(0xFF5F5F5F))
    : c.onSurfaceVariant;

/// The one accent colour Community paints with: vivid purple in
/// the violet theme, the theme primary in other colour themes,
/// neutral black/white in mono. EVERY non-own colour derives
/// from this hue only (lightness/saturation may vary) — no
/// complement/teal/brown/gold/blue/red leaks (Ruposh rule;
/// screenshot colours lose to it).
Color _commAccent(ColorScheme c) => _commMono(c)
    ? _commFg(c)
    : _commViolet(c)
        ? const Color(0xFF7C3AED)
        : c.primary;

/// Same-hue variant of the accent at a given lightness/saturation.
/// Mono stays pure grey (saturation forced to 0).
Color _commShade(ColorScheme c, double lightness, [double? saturation]) {
  final hsl = HSLColor.fromColor(_commAccent(c));
  return hsl
      .withSaturation(_commMono(c) ? 0 : (saturation ?? hsl.saturation))
      .withLightness(lightness.clamp(0.0, 1.0))
      .toColor();
}

/// Page/sheet base tint: accent hue at near-black / near-white,
/// pure neutral grey in mono (no blue/warm tinted bases).
Color _commBase(ColorScheme c, double lightness) =>
    _commShade(c, lightness, _commMono(c) ? 0 : .32);

/// Own-message purple, always (reference screenshots), any theme.
const _ownGradient = LinearGradient(
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
  colors: [Color(0xFF8B5CF6), Color(0xFF7C3AED)],
);

/// Theme gradient for send button / selected pills / sign-in CTA.
/// Mono: neutral off-white (dark) or black (light). Colour themes:
/// accent hue only, lightness varies (never hue-shifted).
LinearGradient _commAccentGradient(ColorScheme c) {
  final dark = c.brightness == Brightness.dark;
  if (_commMono(c)) {
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: dark
          ? const [Color(0xFFF5F5F5), Color(0xFFCFCFCF)]
          : const [Color(0xFF2A2A2A), Color(0xFF131313)],
    );
  }
  if (_commViolet(c)) {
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
      _commShade(c, hsl.lightness + .06),
      _commShade(c, hsl.lightness - .10),
    ],
  );
}

/// Ink on the accent gradient. Violet's gradient is vivid purple
/// (white plane/label, references) even though the pastel violet
/// primary's onPrimary is near-black; other themes keep onPrimary.
Color _commOnGradient(ColorScheme c) => _commViolet(c)
    ? Colors.white
    : _commMono(c)
        ? (c.brightness == Brightness.dark
            ? const Color(0xFF131313)
            : Colors.white)
        : c.onPrimary;

/// Ambient glow palette: theme hue family ONLY (Ruposh rule,
/// supersedes the screenshot teal/brown hints). Violet = purples,
/// other accents = their own hue at varied lightness/saturation,
/// mono = neutral greys.
List<Color> _commGlowColors(ColorScheme c) {
  if (_commMono(c)) {
    return c.brightness == Brightness.dark
        ? const [
            Color(0xFF9A9A9A),
            Color(0xFF6E6E6E),
            Color(0xFF4A4A4A),
            Color(0xFF2E2E2E)
          ]
        : const [
            Color(0xFFB8B8B8),
            Color(0xFF9A9A9A),
            Color(0xFFCFCFCF),
            Color(0xFF8A8A8A)
          ];
  }
  if (_commViolet(c)) {
    return const [
      Color(0xFF7C3AED),
      Color(0xFF8B5CF6),
      Color(0xFFA78BFA),
      Color(0xFF6D28D9),
    ];
  }
  final l = HSLColor.fromColor(c.primary).lightness;
  return [
    c.primary,
    _commShade(c, l + .14),
    _commShade(c, l - .14),
    _commShade(c, l, .45),
  ];
}

/// Full theme override for dialogs: every inherited token
/// (primary, surface family, selection, buttons, spinner,
/// tooltip, splash, input hints/counter) resolves to the accent
/// hue or neutral B/W in mono, so the stock beige tokens never
/// leak into a Community dialog (Ruposh theme rule).
ThemeData _commThemeData(BuildContext context) {
  final theme = Theme.of(context);
  final c = theme.colorScheme;
  final dark = c.brightness == Brightness.dark;
  final accent = _commAccent(c);
  final onAccent = _commOnGradient(c);
  final base = _commBase(c, dark ? .10 : .99);
  final fg = _commFg(c);
  final fgDim = _commFgDim(c);
  return theme.copyWith(
    colorScheme: c.copyWith(
      primary: accent,
      onPrimary: onAccent,
      primaryContainer: _commBase(c, dark ? .18 : .92),
      onPrimaryContainer: fg,
      secondary: accent,
      onSecondary: onAccent,
      secondaryContainer: _commBase(c, dark ? .18 : .92),
      onSecondaryContainer: fg,
      tertiary: accent,
      onTertiary: onAccent,
      tertiaryContainer: _commBase(c, dark ? .18 : .92),
      onTertiaryContainer: fg,
      error: accent,
      onError: onAccent,
      errorContainer: _commBase(c, dark ? .18 : .92),
      onErrorContainer: fg,
      surface: base,
      onSurface: fg,
      onSurfaceVariant: fgDim,
      surfaceDim: _commBase(c, dark ? .06 : .94),
      surfaceBright: _commBase(c, dark ? .14 : 1),
      surfaceContainerLowest: _commBase(c, dark ? .05 : 1),
      surfaceContainerLow: _commBase(c, dark ? .08 : .97),
      surfaceContainer: base,
      surfaceContainerHigh: _commBase(c, dark ? .13 : .95),
      surfaceContainerHighest: _commBase(c, dark ? .16 : .92),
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
          color: _commBase(c, dark ? .16 : .92),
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

/// Inherited-token guard for the page/sheets that keeps the
/// colour scheme itself (mono/violet detection reads c.primary):
/// selection (cursor/selection/handles), splash, tooltip,
/// spinner, divider and snackbar tokens only.
ThemeData _commInheritedTheme(BuildContext context) {
  final theme = Theme.of(context);
  final c = theme.colorScheme;
  final dark = c.brightness == Brightness.dark;
  final accent = _commAccent(c);
  return theme.copyWith(
    splashColor: accent.withValues(alpha: .14),
    highlightColor: accent.withValues(alpha: .08),
    hoverColor: accent.withValues(alpha: .06),
    focusColor: accent.withValues(alpha: .10),
    dividerColor: _commFg(c).withValues(alpha: .12),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: accent),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: accent,
      selectionColor: accent.withValues(alpha: .35),
      selectionHandleColor: accent,
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
          color: _commBase(c, dark ? .16 : .92),
          borderRadius: BorderRadius.circular(8)),
      textStyle: TextStyle(color: _commFg(c), fontSize: 12),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: accent,
      contentTextStyle: TextStyle(color: _commOnGradient(c)),
      actionTextColor: _commOnGradient(c),
      closeIconColor: _commOnGradient(c),
    ),
  );
}

/// AlertDialog with explicit themed bg/fg/buttons: the stock
/// dialog inherited warm beige surface/onSurface/primary in
/// mono. Buttons resolve inside the override theme.
Widget _commAlertDialog(
  BuildContext context, {
  Widget? title,
  Widget? content,
  List<Widget> actions = const [],
}) {
  final c = Theme.of(context).colorScheme;
  final dark = c.brightness == Brightness.dark;
  return Theme(
    data: _commThemeData(context),
    child: AlertDialog(
      backgroundColor: _commBase(c, dark ? .10 : .99),
      surfaceTintColor: Colors.transparent,
      shadowColor: Colors.black.withValues(alpha: .35),
      iconColor: _commAccent(c),
      titleTextStyle: TextStyle(
          color: _commFg(c), fontSize: 20, fontWeight: FontWeight.w700),
      contentTextStyle:
          TextStyle(color: _commFg(c), fontSize: 15, height: 1.4),
      title: title,
      content: content,
      actions: actions,
    ),
  );
}

/// Open Community sheets/dialogs covering the page: ambient
/// pauses while > 0 (it is not visible; repainting it under a
/// frosted sheet only costs frames).
final _commCoverDepth = ValueNotifier<int>(0);

/// Slow drifting blurred colour glows behind the whole page.
/// One 24s controller, radial gradients only (no blur filter),
/// RepaintBoundary, paused when the tab is hidden (TickerMode
/// off), while a sheet covers it, and static on Lite graphics.
/// Repaints are quantized to ~25fps (600 steps per 24s cycle):
/// the drift is slow, so 60-120fps full-screen repaints were
/// pure waste; quantized steps look identical and cost ~1/3.
class _CommAmbient extends StatefulWidget {
  const _CommAmbient();
  @override
  State<_CommAmbient> createState() => _CommAmbientState();
}

class _CommAmbientState extends State<_CommAmbient>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctl = AnimationController(
      vsync: this, duration: const Duration(seconds: 24))
    ..addListener(_tick);
  // Quantized phase actually painted (~25fps over the 24s cycle).
  double _q = 0;

  void _tick() {
    final q = (_ctl.value * 600).floorToDouble() / 600;
    if (q != _q && mounted) setState(() => _q = q);
  }

  @override
  void dispose() {
    _ctl.removeListener(_tick);
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final lite = gfxOf(context) == 'lite';
    // TickerMode.of registers a dependency: hiding the tab
    // rebuilds here and stops the controller; showing resumes.
    // _commCoverDepth does the same while a sheet covers us.
    final visible = TickerMode.of(context);
    return ValueListenableBuilder<int>(
      valueListenable: _commCoverDepth,
      builder: (_, covered, __) {
        if (lite || !visible || covered > 0) {
          if (_ctl.isAnimating) _ctl.stop();
        } else if (!_ctl.isAnimating) {
          _ctl.repeat();
        }
        return RepaintBoundary(
          child: CustomPaint(
            size: Size.infinite,
            painter: _CommAmbientPainter(
              t: lite ? .35 : _q,
              dark: c.brightness == Brightness.dark,
              base: [
                _commBase(c, c.brightness == Brightness.dark ? .045 : .975),
                _commBase(c, c.brightness == Brightness.dark ? .03 : .955),
                _commBase(c, c.brightness == Brightness.dark ? .055 : .93),
              ],
              glows: _commGlowColors(c),
            ),
          ),
        );
      },
    );
  }
}

class _CommAmbientPainter extends CustomPainter {
  const _CommAmbientPainter(
      {required this.t,
      required this.dark,
      required this.base,
      required this.glows});
  final double t;
  final bool dark;
  final List<Color> base;
  final List<Color> glows;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: base,
        ).createShader(rect),
    );
    // (x, y, radiusFactor, alpha, phase) per glow; positions drift
    // on slow lissajous paths so the light feels alive, never busy.
    final spots = <(double, double, double, double, double)>[
      (.18, .22, .85, dark ? .30 : .20, 0),
      (.85, .12, .70, dark ? .20 : .14, 2.1),
      (.80, .72, .80, dark ? .16 : .12, 4.2),
      (.12, .88, .75, dark ? .13 : .10, 1.3),
    ];
    final phase = t * math.pi * 2;
    for (var i = 0; i < spots.length; i++) {
      final (x, y, rf, alpha, ph) = spots[i];
      final centre = Offset(
        (x + .07 * math.sin(phase + ph)) * size.width,
        (y + .05 * math.cos(phase * .8 + ph)) * size.height,
      );
      final radius = rf * size.width;
      final glowRect = Rect.fromCircle(center: centre, radius: radius);
      canvas.drawCircle(
        centre,
        radius,
        Paint()
          ..shader = RadialGradient(colors: [
            glows[i % glows.length].withValues(alpha: alpha),
            glows[i % glows.length].withValues(alpha: 0),
          ]).createShader(glowRect),
      );
    }
  }

  @override
  bool shouldRepaint(_CommAmbientPainter old) =>
      old.t != t ||
      old.dark != dark ||
      old.base.toString() != base.toString() ||
      old.glows.toString() != glows.toString();
}

/// Frosted sheet shell for every Community bottom sheet: opaque
/// enough that text behind is never readable (Ruposh screenshots:
/// sheets were too see-through), real backdrop blur where the
/// graphics tier allows, ambient theme glow inside, drag handle.
Widget _commSheetShell(BuildContext context, Widget child) {
  final c = Theme.of(context).colorScheme;
  final dark = c.brightness == Brightness.dark;
  final lite = gfxOf(context) == 'lite';
  final glows = _commGlowColors(c);
  final body = Container(
    decoration: BoxDecoration(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: dark
            ? [
                _commBase(c, .09).withValues(alpha: .96),
                _commBase(c, .055).withValues(alpha: .98),
              ]
            : [
                _commBase(c, .985).withValues(alpha: .96),
                _commBase(c, .955).withValues(alpha: .98),
              ],
      ),
      border: Border(
        top: BorderSide(
            color: _commFg(c).withValues(alpha: dark ? .16 : .10)),
        left: BorderSide(
            color: _commFg(c).withValues(alpha: dark ? .10 : .06)),
        right: BorderSide(
            color: _commFg(c).withValues(alpha: dark ? .10 : .06)),
      ),
    ),
    child: Stack(children: [
      // Ambient glow wash inside the sheet (static, cheap).
      Positioned.fill(
        child: IgnorePointer(
          child: CustomPaint(
              painter: _CommSheetGlowPainter(glows: glows, dark: dark)),
        ),
      ),
      Column(mainAxisSize: MainAxisSize.min, children: [
        const SizedBox(height: 10),
        Container(
          width: 44,
          height: 5,
          decoration: BoxDecoration(
            color: _commFg(c).withValues(alpha: .32),
            borderRadius: BorderRadius.circular(999),
          ),
        ),
        const SizedBox(height: 8),
        Flexible(child: child),
      ]),
    ]),
  );
  // Default text/icon ink neutral in mono too: unstyled Text/Icon
  // in a sheet would otherwise inherit the warm theme colours.
  return Theme(
    data: _commInheritedTheme(context),
    child: DefaultTextStyle.merge(
    style: TextStyle(color: _commFg(c)),
    child: IconTheme.merge(
      data: IconThemeData(color: _commFg(c)),
      child: ClipRRect(
        borderRadius:
            const BorderRadius.vertical(top: Radius.circular(28)),
        child: lite
            ? body
            : BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 24, sigmaY: 24),
                child: body,
              ),
      ),
    ),
    ),
  );
}

class _CommSheetGlowPainter extends CustomPainter {
  const _CommSheetGlowPainter({required this.glows, required this.dark});
  final List<Color> glows;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final spots = <(double, double, double, double)>[
      (.85, .05, .75, dark ? .20 : .14),
      (.10, .55, .80, dark ? .13 : .09),
      (.75, 1.0, .70, dark ? .10 : .07),
    ];
    for (var i = 0; i < spots.length; i++) {
      final (x, y, rf, alpha) = spots[i];
      final centre = Offset(x * size.width, y * size.height);
      final radius = rf * size.width;
      canvas.drawCircle(
        centre,
        radius,
        Paint()
          ..shader = RadialGradient(colors: [
            glows[i % glows.length].withValues(alpha: alpha),
            glows[i % glows.length].withValues(alpha: 0),
          ]).createShader(Rect.fromCircle(center: centre, radius: radius)),
      );
    }
  }

  @override
  bool shouldRepaint(_CommSheetGlowPainter old) =>
      old.dark != dark || old.glows != glows;
}

/// Every Community sheet goes through here: transparent route
/// background (the shell paints the frost), darker barrier so the
/// page behind is dimmed + blurred, never readable through it.
/// Sheets live on the root navigator like before, so they do not
/// depend on the bottom nav being present.
Future<T?> _showCommSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  bool isScrollControlled = false,
}) {
  final dark = Theme.of(context).brightness == Brightness.dark;
  _commCoverDepth.value++;
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: isScrollControlled,
    backgroundColor: Colors.transparent,
    barrierColor: Colors.black.withValues(alpha: dark ? .55 : .35),
    showDragHandle: false,
    builder: (sheet) => _commSheetShell(sheet, builder(sheet)),
  ).whenComplete(() {
    if (_commCoverDepth.value > 0) _commCoverDepth.value--;
  });
}

/// Run a voice surface (recorder/language sheet) with the ambient
/// paused for exactly its lifetime, even on error/cancel.
Future<T?> _commCovered<T>(Future<T?> Function() run) async {
  _commCoverDepth.value++;
  try {
    return await run();
  } finally {
    if (_commCoverDepth.value > 0) _commCoverDepth.value--;
  }
}

/// Every Community dialog / image viewer goes through here:
/// ambient pauses for exactly its lifetime (cover depth), and
/// the content runs under the themed override so no inherited
/// beige token leaks in.
Future<T?> _showCommDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
}) =>
    _commCovered(() => showGlassDialog<T>(
          context: context,
          builder: (d) => Theme(data: _commThemeData(d), child: builder(d)),
        ));

/// VoiceMicButton with the Community ambient paused while its
/// voice card OR its language sheet is open, driven by the real
/// onCardOpenChanged / onSheetOpenChanged callbacks (no timers,
/// no listening-global guessing: a drag-off that never opens the
/// card never holds the ambient). Card and sheet each hold their
/// own cover-depth count — both open at once holds two, each
/// close releases exactly its own — so two mics (or card+sheet)
/// can never leak or steal each other's hold.
class _CommVoiceMic extends StatefulWidget {
  const _CommVoiceMic({
    required this.controller,
    this.mode = VoiceMode.chat,
    this.onSearch,
    this.onCardOpenChanged,
    required this.size,
    required this.iconSize,
  });
  final TextEditingController controller;
  final VoiceMode mode;
  final void Function(String text)? onSearch;
  final ValueChanged<bool>? onCardOpenChanged;
  final double size;
  final double iconSize;
  @override
  State<_CommVoiceMic> createState() => _CommVoiceMicState();
}

class _CommVoiceMicState extends State<_CommVoiceMic> {
  bool _cardOpen = false;
  bool _sheetOpen = false;
  bool _disposed = false;

  void _onCardOpenChanged(bool open) {
    // Late callback after dispose (child torn down after us):
    // holds were already released in dispose, never re-acquire.
    if (_disposed || _cardOpen == open) return; // exact, no double-count
    _cardOpen = open;
    if (open) {
      _commCoverDepth.value++;
    } else if (_commCoverDepth.value > 0) {
      _commCoverDepth.value--;
    }
    widget.onCardOpenChanged?.call(open);
  }

  void _onSheetOpenChanged(bool open) {
    if (_disposed || _sheetOpen == open) return; // exact, no double-count
    _sheetOpen = open;
    if (open) {
      _commCoverDepth.value++;
    } else if (_commCoverDepth.value > 0) {
      _commCoverDepth.value--;
    }
  }

  @override
  void dispose() {
    // Card and/or language sheet still open at dispose (parent
    // sheet torn down around them): release each hold this
    // instance still owns so the ambient cannot freeze.
    // No parent callback here — the parent may be disposing too.
    _disposed = true;
    if (_cardOpen) {
      _cardOpen = false;
      if (_commCoverDepth.value > 0) _commCoverDepth.value--;
    }
    if (_sheetOpen) {
      _sheetOpen = false;
      if (_commCoverDepth.value > 0) _commCoverDepth.value--;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => VoiceMicButton(
        controller: widget.controller,
        mode: widget.mode,
        onSearch: widget.onSearch,
        onCardOpenChanged: _onCardOpenChanged,
        onSheetOpenChanged: _onSheetOpenChanged,
        size: widget.size,
        iconSize: widget.iconSize,
      );
}

/// VoiceNotePlayer with the Community ambient paused while its
/// transcript language sheet is open, driven by the real
/// onSheetOpenChanged callback (exact pair from the transcript
/// button). This instance holds its own cover-depth count: the
/// open increments once, the close decrements exactly that hold,
/// and dispose releases a hold still open (message scrolled away
/// / page torn down under the sheet) so the ambient cannot
/// freeze; the sheet's late close after dispose is ignored, so
/// it can never steal another surface's hold.
class _CommVoiceNote extends StatefulWidget {
  const _CommVoiceNote({
    required this.audioUrl,
    required this.cacheId,
    required this.color,
    required this.own,
  });
  final String audioUrl;
  final String cacheId;
  final Color color;
  final bool own;
  @override
  State<_CommVoiceNote> createState() => _CommVoiceNoteState();
}

class _CommVoiceNoteState extends State<_CommVoiceNote> {
  bool _sheetOpen = false;
  bool _disposed = false;

  void _onSheetOpenChanged(bool open) {
    // Late callback after dispose: the hold was already
    // released there, never re-acquire or double-release.
    if (_disposed || _sheetOpen == open) return; // exact, no double-count
    _sheetOpen = open;
    if (open) {
      _commCoverDepth.value++;
    } else if (_commCoverDepth.value > 0) {
      _commCoverDepth.value--;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    if (_sheetOpen) {
      _sheetOpen = false;
      if (_commCoverDepth.value > 0) _commCoverDepth.value--;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => VoiceNotePlayer(
        audioUrl: widget.audioUrl,
        cacheId: widget.cacheId,
        color: widget.color,
        own: widget.own,
        onSheetOpenChanged: _onSheetOpenChanged,
      );
}

/// Gradient initial avatar. Same theme hue for every user
/// (Ruposh: no hue rotation); users differ only by
/// lightness/saturation steps. Mono theme = grey gradient only.
class _CommAvatar extends StatelessWidget {
  const _CommAvatar(
      {required this.name, required this.seed, this.size = 40});
  final String name;
  final String seed;
  final double size;

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final dark = c.brightness == Brightness.dark;
    var hash = 0;
    for (final unit in seed.codeUnits) {
      hash = (hash * 31 + unit) & 0x7fffffff;
    }
    final List<Color> colors;
    if (_commMono(c)) {
      final shades = dark
          ? const [
              (Color(0xFF8A8A8A), Color(0xFF555555)),
              (Color(0xFF767676), Color(0xFF3F3F3F)),
              (Color(0xFF9C9C9C), Color(0xFF626262)),
            ]
          : const [
              (Color(0xFF6E6E6E), Color(0xFF3A3A3A)),
              (Color(0xFF858585), Color(0xFF4A4A4A)),
              (Color(0xFF5C5C5C), Color(0xFF2E2E2E)),
            ];
      final pair = shades[hash % shades.length];
      colors = [pair.$1, pair.$2];
    } else {
      final hsl = HSLColor.fromColor(_commAccent(c));
      // (lightness lift, saturation) steps, hue untouched.
      const steps = [
        (0.0, .72),
        (.10, .55),
        (-.08, .85),
        (.16, .45),
        (-.14, .65),
        (.05, .95),
      ];
      final (lift, sat) = steps[hash % steps.length];
      colors = [
        hsl
            .withSaturation(sat)
            .withLightness(((dark ? .60 : .50) + lift).clamp(.0, 1.0))
            .toColor(),
        hsl
            .withSaturation(sat)
            .withLightness(((dark ? .40 : .36) + lift).clamp(.0, 1.0))
            .toColor(),
      ];
    }
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: colors,
        ),
        border: Border.all(color: _commFg(c).withValues(alpha: .14)),
      ),
      alignment: Alignment.center,
      child: Text(
        name.isEmpty ? '?' : name.characters.first,
        style: TextStyle(
          color: Colors.white,
          fontSize: size * .42,
          fontWeight: FontWeight.w600,
          height: 1,
        ),
      ),
    );
  }
}

/// Large tap row used by attach / safety / admin / blocked sheets.
Widget _commSheetRow(
  BuildContext context, {
  required IconData icon,
  required String label,
  required VoidCallback onTap,
  Widget? trailing,
  Color? iconColor,
}) {
  final c = Theme.of(context).colorScheme;
  return InkWell(
    onTap: onTap,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 15),
      child: Row(children: [
        Icon(icon,
            size: 26,
            color: iconColor ??
                (_commMono(c) ? _commFg(c) : c.primary)),
        const SizedBox(width: 20),
        Expanded(
          child: Text(label,
              style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w500,
                  color: _commFg(c))),
        ),
        if (trailing != null) trailing,
      ]),
    ),
  );
}

class CommunityScreen extends StatefulWidget {
  const CommunityScreen({super.key});
  @override
  State<CommunityScreen> createState() => _CommunityState();
}

class _CommunityState extends State<CommunityScreen> {
  final input = TextEditingController();
  final _gifCtl = TextEditingController();
  final _chatSearchCtl = TextEditingController();
  // Own messenger: the root messenger only presents snackbars on
  // the ROOT (shell) scaffold, so they landed on top of this
  // screen's composer. With a local messenger the snackbar sits
  // above this scaffold's bottomNavigationBar (the composer).
  final _messenger = GlobalKey<ScaffoldMessengerState>();

  /// Every snackbar repainted explicit themed (accent bg,
  /// on-accent ink; mono B/W): the stock bar inherited the warm
  /// inverseSurface/onInverseSurface tokens in mono.
  void _showSnack(SnackBar bar) {
    if (!mounted) return;
    final c = Theme.of(context).colorScheme;
    final accent = _commAccent(c);
    final onAccent = _commOnGradient(c);
    _messenger.currentState?.showSnackBar(SnackBar(
      content: DefaultTextStyle.merge(
        style: TextStyle(color: onAccent),
        child: IconTheme.merge(
          data: IconThemeData(color: onAccent),
          child: bar.content,
        ),
      ),
      backgroundColor: accent,
      elevation: bar.elevation,
      margin: bar.margin,
      padding: bar.padding,
      width: bar.width,
      shape: bar.shape ??
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      behavior: bar.behavior,
      action: bar.action,
      actionOverflowThreshold: bar.actionOverflowThreshold,
      showCloseIcon: bar.showCloseIcon,
      closeIconColor: onAccent,
      duration: bar.duration,
      animation: bar.animation,
      onVisible: bar.onVisible,
      dismissDirection: bar.dismissDirection,
      clipBehavior: bar.clipBehavior,
    ));
  }
  Map? user;
  List messages = [];
  Map<String, String> blocked = {}; // uid -> name, kept on this phone

  Future<void> _loadBlocked() async {
    try {
      final m = jsonDecode(await getPref('blockedUsers') ?? '{}') as Map;
      if (mounted) {
        setState(() => blocked = {for (final e in m.entries) '${e.key}': '${e.value}'});
      }
    } catch (_) {}
  }

  void _setBlocked(Map<String, String> next) {
    setState(() {
      blocked = next;
      _shownCache = null;
    });
    setPref('blockedUsers', jsonEncode(next));
  }
  String? notice; // last native chatError, shown as a card not only a toast

  /// Native chatError text can be Bangla; English/Japanese mode
  /// must not show it (screenshot: Bangla Firebase text in English
  /// mode). Bangla mode keeps the native text as-is.
  String? get _noticeShown {
    final n = notice;
    if (n == null) return null;
    if (language.value != 'bn' &&
        RegExp(r'[\u0980-\u09FF]').hasMatch(n)) {
      return tr('Community is not available yet (Firebase is not configured).');
    }
    return n;
  }
  bool fromCache = false; // feed below is the last saved snapshot
  String? query; // null = search is closed
  Map polls = {}; // pollId -> {q, opts, votes} from native chatPolls
  List pins = []; // [{id,name,text}] from native chatPins
  int banUntil = 0; // own bans/{uid} record, ms epoch
  bool banBlock = false;
  bool get _banned =>
      banBlock || banUntil > DateTime.now().millisecondsSinceEpoch;

  List? _shownCache;
  String _shownKey = '';
  List? _shownSrc;

  List get _shown {
    final q = query?.trim().toLowerCase() ?? '';
    if (q.isEmpty) {
      if (blocked.isEmpty) return messages;
      return [
        for (final m in messages.cast<Map>())
          if (!blocked.containsKey('${m['uid']}')) m
      ];
    }
    // Cached: filtering lowercased every message on every build
    // (each incoming snapshot, each keystroke in search).
    // identical(), not identityHashCode: a hash collision with the
    // same length served the previous snapshot's search results.
    final key = q;
    if (_shownKey == key &&
        identical(_shownSrc, messages) &&
        _shownCache != null) {
      return _shownCache!;
    }
    _shownKey = key;
    _shownSrc = messages;
    return _shownCache = [
      for (final m in messages.cast<Map>())
        if (m['del'] != true &&
            !blocked.containsKey('${m['uid']}') &&
            '${m['name']} ${m['text']}'.toLowerCase().contains(q))
          m
    ];
  }

  /// Fire-and-forget channel call that can never surface as an
  /// unhandled async error (missing handler, native throw).
  void _fire(String method, [Map<String, dynamic>? args]) {
    _ch.invokeMethod(method, args).catchError((Object _) => null);
  }

  bool _authBusy = false;

  /// Community sign-in is the app sign-in (bridge): success sets
  /// authMode 'google' + name/email/avatar and the admin gate
  /// follows the allowlist. The old fire-and-forget native sign-in
  /// left Dart in guest mode behind a live native session, which
  /// showed admin controls to a "guest" and lost the login on
  /// restart (guest load signs the native session out).
  Future<void> _signIn() async {
    if (_authBusy) return;
    _authBusy = true;
    final String code = await signInWithGoogle();
    _authBusy = false;
    if (!mounted || code == 'cancelled' || code == 'busy') return;
    if (code == 'ok') {
      // Re-push the native user now that authMode is google, so
      // the local admin verdict above is recomputed in-mode.
      _fire('chatStart');
      setState(() => notice = null);
      return;
    }
    final bool notConfigured = code.startsWith('not_configured');
    final String detail =
        code.contains(':') ? code.split(':').skip(1).join(':') : '';
    setState(() => notice = tr(notConfigured
            ? 'Google login is not available yet'
            : 'Could not load. Try again') +
        (detail.isEmpty ? '' : ' ($detail)'));
  }

  /// Community sign-out drops to guest (app stays open, native
  /// session out, admin off) instead of leaving a google profile
  /// with no session. Settings > Profile sign-out goes to login.
  Future<void> _signOut() async {
    if (_authBusy) return;
    _authBusy = true;
    await becomeGuest();
    _authBusy = false;
    if (mounted) {
      setState(() {
        user = null;
        banUntil = 0;
        banBlock = false;
      });
    }
  }

  static int _tsOf(Map m) {
    final v = m['ts'];
    // A string ts from another client crashed the cast in build.
    return v is num
        ? (v.isFinite ? v.clamp(0, 8640000000000000).toInt() : 0)
        : int.tryParse('${v ?? ''}') ?? 0;
  }

  /// "Active 2 days ago" / "Active Dec 7" from the last message ts.
  String _activeLabel(int last) {
    if (last == 0) return '';
    final when = DateTime.fromMillisecondsSinceEpoch(last);
    final now = DateTime.now();
    final days = DateTime(now.year, now.month, now.day)
        .difference(DateTime(when.year, when.month, when.day))
        .inDays;
    if (days <= 0) return tr('Active today');
    if (days == 1) return tr('Active yesterday');
    if (days < 7) {
      return tr('Active {n} days ago').replaceAll('{n}', '$days');
    }
    const months = {
      'bn': [
        'জানু', 'ফেব্রু', 'মার্চ', 'এপ্রিল', 'মে', 'জুন',
        'জুলাই', 'আগস্ট', 'সেপ্ট', 'অক্টো', 'নভে', 'ডিসে'
      ],
      'ja': [
        '1月', '2月', '3月', '4月', '5月', '6月',
        '7月', '8月', '9月', '10月', '11月', '12月'
      ],
    };
    const enMonths = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
    ];
    final month = (months[language.value] ?? enMonths)[when.month - 1];
    final date = '$month ${when.day}'
        '${when.year == now.year ? '' : ', ${when.year}'}';
    return tr('Active {date}').replaceAll('{date}', date);
  }

  /// Built from the loaded messages (newest first).
  void _members() {
    final people = <String, ({String name, int count, int last})>{};
    for (final m in messages.cast<Map>()) {
      if (m['del'] == true) continue;
      final id = '${m['uid']}';
      final old = people[id];
      final int ts = _tsOf(m);
      people[id] = (
        name: old?.name ?? '${m['name'] ?? 'User'}',
        count: (old?.count ?? 0) + 1,
        // Max, not first-seen: snapshot order is not guaranteed,
        // and an out-of-range ts must not reach DateTime below.
        last: ts > (old?.last ?? 0) && ts <= 8640000000000000
            ? ts
            : (old?.last ?? 0),
      );
    }
    // Newest first, as the sheet title promises: insertion order
    // is snapshot order, which is not guaranteed.
    final list = people.entries.toList(growable: false)
      ..sort((a, b) => b.value.last.compareTo(a.value.last));
    _showCommSheet<void>(
      context,
      isScrollControlled: true,
      builder: (sheet) {
        final c = Theme.of(sheet).colorScheme;
        return ConstrainedBox(
          // Cap + no shrinkWrap: shrinkWrap built every member row.
          constraints:
              BoxConstraints(maxHeight: MediaQuery.sizeOf(sheet).height * .7),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 10, 24, 6),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(tr('Recent members'),
                          style: TextStyle(
                              fontSize: 22,
                              fontWeight: FontWeight.w700,
                              color: _commFg(c))),
                      const SizedBox(height: 3),
                      Text(tr('Active from recent messages'),
                          style: TextStyle(
                              fontSize: 14, color: _commFgDim(c))),
                    ]),
              ),
            ),
            Flexible(
              child: ListView.builder(
                addAutomaticKeepAlives: false,
                physics: const BouncingScrollPhysics(),
                padding: const EdgeInsets.only(bottom: 18),
                itemCount: list.length,
                itemBuilder: (_, i) {
                  final uid = list[i].key;
                  final person = list[i].value;
                  return Column(children: [
                    if (i > 0)
                      Divider(
                          height: 1,
                          indent: 92,
                          endIndent: 24,
                          color: _commFg(c).withValues(alpha: .07)),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 24, vertical: 12),
                      child: Row(children: [
                        _CommAvatar(
                            name: person.name, seed: uid, size: 48),
                        const SizedBox(width: 16),
                        Expanded(
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(person.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.w600,
                                        color: _commFg(c))),
                                const SizedBox(height: 2),
                                Text(_activeLabel(person.last),
                                    style: TextStyle(
                                        fontSize: 13,
                                        color: _commFgDim(c))),
                              ]),
                        ),
                        const SizedBox(width: 12),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 7),
                          decoration: BoxDecoration(
                            color: _commFg(c).withValues(alpha: .07),
                            border: Border.all(
                                color: _commFg(c).withValues(alpha: .14)),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            person.count == 1
                                ? tr('1 msg')
                                : tr('{n} msgs')
                                    .replaceAll('{n}', '${person.count}'),
                            style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: _commMono(c)
                                    ? _commFgDim(c)
                                    : c.primary),
                          ),
                        ),
                      ]),
                    ),
                  ]);
                },
              ),
            ),
          ]),
        );
      },
    );
  }

  // The shell tab and the Home-pushed route can both be alive; they
  // share one channel handler and one Firestore listener. The old
  // per-state handler meant closing either copy killed the other.
  static final _live = <_CommunityState>{};
  bool uploading = false;

  static void _dispatch(MethodCall call) {
    for (final state in _live.toList()) {
      if (!state.mounted) continue;
      if (call.method == 'chatUser') {
        final a = call.arguments;
        // Never trust the native 'admin' flag alone in Dart: the
        // local user is admin only for a verified allowlist email
        // in google mode (bridge adminEmails, same two emails as
        // Chat.kt). A guest / other signed-in user gets no admin
        // menu, pin, ban or poll controls here either.
        final bool adm = a is Map &&
            a['admin'] == true &&
            a['emailVerified'] == true &&
            authMode.value == 'google' &&
            isAdminEmail('${a['email'] ?? ''}');
        state.setState(() => state.user =
            a is Map ? {...a, 'admin': adm} : null);
        // Same reconciliation as the bridge handler (this handler
        // replaces it while Community is open): profile sync,
        // downgrade on native sign-out, admin gate. The old code
        // only flipped adminVerified, so a Community sign-out left
        // a google profile with no session behind it.
        applyChatUserState(a is Map
            ? <String, dynamic>{
                'configured': true,
                'user': true,
                'admin': a['admin'] == true,
                'emailVerified': a['emailVerified'] == true,
                'name': a['name'],
                'email': a['email'],
                'photo': a['photo'],
              }
            : const <String, dynamic>{
                'configured': true,
                'user': false,
                'admin': false,
              });
      } else if (call.method == 'chatMessages') {
        final a = call.arguments;
        // Filter non-Map rows once here: _shown/_members/_item cast
        // every element to Map and one bad row crashed the screen.
        state.setState(() {
          if (a is! List) {
            state.messages = [];
            return;
          }
          // Duplicate ids crashed the keyed list (duplicate
          // ValueKey); cap a runaway snapshot.
          final seen = <String>{};
          state.messages = [
            for (final e in a.take(1000))
              if (e is Map &&
                  seen.add(
                      '${e['id'] ?? '${e['ts']}-${e['uid']}-${e['text']}'}'))
                e
          ];
          state.fromCache = false;
          state.notice = null;
          // Save the snapshot so the feed still renders signed-out
          // / offline / before Firebase config exists.
          setPref(
              'communityCache',
              jsonEncode([
                for (final e in state.messages.take(150))
                  {
                    for (final k in [
                      'id',
                      'uid',
                      'name',
                      'text',
                      'del',
                      'ts',
                      'gold',
                      'adm'
                    ])
                      if ((e as Map)[k] is num ||
                          e[k] is String ||
                          e[k] is bool)
                        k: e[k]
                  }
              ]));
        });
      } else if (call.method == 'chatPolls') {
        // Native (when Chat.kt grows it) pushes poll docs like the
        // old app's chatPolls: a Map, or a JSON string of one.
        final a = call.arguments;
        Map? decoded;
        try {
          decoded = a is Map
              ? a
              : a is String
                  ? jsonDecode(a) as Map?
                  : null;
        } catch (_) {}
        if (decoded != null) {
          state.setState(() => state.polls = decoded!);
        }
      } else if (call.method == 'chatPins') {
        final a = call.arguments;
        if (a is List) state.setState(() => state.pins = a);
      } else if (call.method == 'chatBan') {
        final a = call.arguments;
        if (a is Map) {
          state.setState(() {
            state.banUntil = a['until'] is num
                ? (a['until'] as num).toInt()
                : int.tryParse('${a['until'] ?? 0}') ?? 0;
            state.banBlock = a['block'] == true;
          });
        }
      } else if (call.method == 'sharedSitesPush') {
        applySharedSites(call.arguments);
      } else if (call.method == 'hidesPush') {
        applyHides(call.arguments);
      } else if (call.method == 'chatError') {
        // Keep it on screen as a card: a one-time toast over a
        // black page read as "Community is broken/empty".
        state.setState(() => state.notice = '${call.arguments}');
        if (state == _live.where((s) => s.mounted).firstOrNull) {
          state._showSnack(
              SnackBar(content: Text(state._noticeShown ?? '')));
        }
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _live.add(this);
    // Local composer draft (59): leaving the tab / app restart used
    // to eat a half-typed post. Restored only into an empty box, so
    // a second live copy never overwrites typing in the first.
    _loadBlocked();
    getPref('communityDraft').then((String? v) {
      if (mounted && v != null && v.isNotEmpty && input.text.isEmpty) {
        input.text = v;
        _draftEdited = false; // restore is not this copy typing
        _draftTimer?.cancel();
        setState(() {});
      }
    });
    getPref('communityCache').then((String? v) {
      if (!mounted || v == null || messages.isNotEmpty) return;
      try {
        final cached = [
          for (final e in jsonDecode(v) as List)
            if (e is Map) e
        ];
        if (cached.isNotEmpty && messages.isEmpty) {
          setState(() {
            messages = cached;
            fromCache = true;
          });
        }
      } catch (_) {}
    });
    input.addListener(_saveDraft);
    _ch.setMethodCallHandler((call) async => _dispatch(call));
    // Always: native start() re-pushes the user and a fresh snapshot,
    // so a second copy does not sit empty; it replaces its own
    // listener, and chatStop still waits for the last copy to close.
    _fire('chatStart');
  }

  Timer? _draftTimer;
  bool _draftEdited = false;
  void _saveDraft() {
    _draftEdited = true;
    // Debounced: a bridge+prefs write per keystroke is waste.
    _draftTimer?.cancel();
    _draftTimer = Timer(const Duration(milliseconds: 500),
        () => setPref('communityDraft', input.text));
  }

  @override
  void dispose() {
    _draftTimer?.cancel();
    // Only the copy that actually typed: closing the pushed copy
    // (empty box) used to overwrite the tab copy's draft.
    if (_draftEdited) setPref('communityDraft', input.text);
    input.removeListener(_saveDraft);
    _gifCtl.dispose();
    _chatSearchCtl.dispose();
    _live.remove(this);
    if (_live.isEmpty) {
      // Restore the bridge handler so sharedSites/hides pushes
      // keep landing after Community closes.
      installBridgeHandler();
      _fire('chatStop');
    }
    input.dispose();
    super.dispose();
  }

  Future<void> _sendMedia(String kind) async {
    if (_blocked()) return;
    var text = '';
    final url = await _showCommDialog<String>(
      context: context,
      builder: (d) => _commAlertDialog(d,
        title: Text(tr(kind == 'gif' ? 'Send a GIF link' : 'Send an image link')),
        content: TextField(
          autofocus: true,
          keyboardType: TextInputType.url,
          cursorColor: _commAccent(Theme.of(context).colorScheme),
          style: TextStyle(
                      color: _commFg(Theme.of(context).colorScheme)),
          decoration: InputDecoration(
            hintText: 'https://…',
            hintStyle: TextStyle(
                color: _commFgDim(Theme.of(context).colorScheme)),
            counterStyle: TextStyle(
                color: _commFgDim(Theme.of(context).colorScheme)),
            enabledBorder: UnderlineInputBorder(
                borderSide: BorderSide(
                    color: _commFg(Theme.of(context).colorScheme)
                        .withValues(alpha: .28))),
            focusedBorder: UnderlineInputBorder(
                borderSide: BorderSide(
                    color: _commAccent(Theme.of(context).colorScheme),
                    width: 1.6)),
          ),
          onChanged: (v) => text = v.trim(),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d), child: Text(tr('Cancel'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, text),
              child: Text(tr('Send'))),
        ],
      ),
    );
    if (url == null || url.isEmpty || !mounted) return;
    final uri = Uri.tryParse(url);
    final host = uri?.host ?? '';
    if (url.length > 490) {
      _showSnack(
          SnackBar(content: Text(tr('Link is too long, give a shorter link'))));
      return;
    }
    // https only: _media() renders https links, an http link would be
    // sent but shown as plain text to everyone.
    if (uri?.scheme != 'https' ||
        uri!.userInfo.isNotEmpty ||
        url.contains(RegExp(r'\s')) ||
        !(host == 'res.cloudinary.com' || host.endsWith('.giphy.com'))) {
      _showSnack(
          SnackBar(content: Text(tr('Only GIPHY / Cloudinary links work'))));
      return;
    }
    _fire('chatSend', {'value': '[$kind]$url'});
  }

  /// Pick a picture from the phone and upload it via the Worker.
  /// The existing openFile bridge copies the pick into app storage
  /// (its name/extension is lost), so the type is read from the file's
  /// magic bytes, never from a name.
  bool _picking = false;

  Future<void> _sendFromPhone() async {
    // Signed-out/banned: honest message, no picker/upload/send
    // invoke at all (same guard as every other send).
    if (_blocked()) return;
    // uploading is set only after preview: double-tap opened two
    // pickers and could upload two images.
    if (uploading || _picking) return;
    _picking = true;
    try {
      await _sendFromPhoneInner();
    } finally {
      _picking = false;
    }
  }

  Future<void> _sendFromPhoneInner() async {
    String? path;
    try {
      path = await _ch.invokeMethod<String>('openFile');
    } catch (_) {
      // No native handler / picker throw was an unhandled async
      // error out of the tap; say so instead.
      if (mounted) {
        _showSnack(
            SnackBar(content: Text(tr('Could not pick an image, try again'))));
      }
      return;
    }
    if (path == null) return;
    final file = File(path);
    // The openFile copy is ours alone: delete it on every exit
    // (reject, cancel, upload done/failed), never leak it in storage.
    Future<void> drop() async {
      try {
        await file.delete();
      } catch (_) {}
    }

    if (!mounted) {
      await drop();
      return;
    }
    final size = await file.length().catchError((_) => 0);
    if (!mounted) {
      await drop();
      return;
    }
    if (size == 0 || size > 8 * 1024 * 1024) {
      await drop();
      if (!mounted) return;
      _showSnack(
          SnackBar(content: Text(tr('Image must be within 8 MB'))));
      return;
    }
    final head = await file.openRead(0, 12).first.catchError((_) => <int>[]);
    String? type;
    if (head.length >= 3 &&
        head[0] == 0xFF &&
        head[1] == 0xD8 &&
        head[2] == 0xFF) {
      type = 'image/jpeg';
    } else if (head.length >= 8 &&
        head[0] == 0x89 &&
        head[1] == 0x50 &&
        head[2] == 0x4E &&
        head[3] == 0x47 &&
        head[4] == 0x0D &&
        head[5] == 0x0A &&
        head[6] == 0x1A &&
        head[7] == 0x0A) {
      type = 'image/png';
    } else if (head.length >= 6 &&
        (String.fromCharCodes(head.take(6)) == 'GIF87a' ||
            String.fromCharCodes(head.take(6)) == 'GIF89a')) {
      type = 'image/gif';
    } else if (head.length >= 12 &&
        String.fromCharCodes(head.take(4)) == 'RIFF' &&
        String.fromCharCodes(head.skip(8).take(4)) == 'WEBP') {
      type = 'image/webp';
    }
    if (type == null || !mounted) {
      await drop();
      if (!mounted) return;
      _showSnack(SnackBar(
          content: Text(tr('Only JPG / PNG / WebP / GIF images work'))));
      return;
    }
    // Preview + confirm (59): a wrong pick uploaded straight to the
    // public feed with no chance to cancel.
    if (!mounted) {
      await drop(); // was the one exit that leaked the picked copy
      return;
    }
    final bool? go = await _showCommDialog<bool>(
      context: context,
      builder: (d) => _commAlertDialog(d,
        title: Text(tr('Send this image?')),
        content: Image.file(file,
            height: 220,
            cacheWidth: 720,
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => Text(tr('Image preview failed'))),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: Text(tr('No'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: Text(tr('Send'))),
        ],
      ),
    );
    if (go != true || !mounted) {
      await drop();
      return;
    }
    // Signed out / banned while picking or previewing: stop
    // here with the honest message, no token/upload/send invoke.
    if (_blocked()) {
      await drop();
      return;
    }
    setState(() => uploading = true);
    try {
      // Firebase ID token from the native side when that bridge exists;
      // the Worker rejects unauthenticated uploads (see spec).
      String? token;
      try {
        token = await _ch.invokeMethod<String>('chatToken');
      } catch (_) {}
      // Worker rejects anonymous uploads (spec): say so now instead of
      // uploading 8 MB to a certain 401.
      if (token == null || token.isEmpty) {
        throw const HttpException('sign-in required for upload');
      }
      final ext = type.split('/').last.replaceAll('jpeg', 'jpg');
      for (var attempt = 0;; attempt++) {
        final boundary = 'onair-${DateTime.now().microsecondsSinceEpoch}';
        final head = utf8.encode('--$boundary\r\n'
            'Content-Disposition: form-data; name="file"; '
            'filename="image.$ext"\r\nContent-Type: $type\r\n\r\n');
        final tail = utf8.encode('\r\n--$boundary--\r\n');
        final client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 15);
        try {
          final req = await client.postUrl(Uri.parse(_uploadUrl));
          // Bearer token + image must not follow a redirect.
          req.followRedirects = false;
          req.headers
              .set('content-type', 'multipart/form-data; boundary=$boundary');
          req.headers.set('authorization', 'Bearer $token');
          (await appCheckHeaders(_uploadUrl)).forEach(req.headers.set);
          // Known length, not chunked: Workers/multipart parsers that
          // reject chunked bodies no longer fail the upload.
          req.contentLength = head.length + size + tail.length;
          req.add(head);
          await req.addStream(file.openRead());
          req.add(tail);
          final res = await req.close().timeout(const Duration(seconds: 60));
          // Bounded: the reply is one small JSON, never megabytes.
          final buf = StringBuffer();
          var replyBytes = 0;
          await for (final chunk in res
              .transform(utf8.decoder)
              .timeout(const Duration(seconds: 30))) {
            buf.write(chunk);
            replyBytes += utf8.encode(chunk).length;
            if (replyBytes > 65536) {
              throw const HttpException('upload reply too large');
            }
          }
          final body = buf.toString();
          // One retry on rate-limit / storage hiccup, never on 4xx auth.
          if ((res.statusCode == 429 || res.statusCode == 502) &&
              attempt == 0) {
            await Future<void>.delayed(const Duration(seconds: 2));
            continue;
          }
          if (res.statusCode != 200) {
            throw HttpException('upload ${res.statusCode}');
          }
          final url = '${(jsonDecode(body) as Map)['url'] ?? ''}';
          final uri = Uri.tryParse(url);
          final host = uri?.host ?? '';
          // Same checks as a pasted link: whitespace/userInfo in
          // the reply URL broke the [img] tag for everyone.
          if (!url.startsWith('https://') ||
              uri == null ||
              uri.userInfo.isNotEmpty ||
              url.contains(RegExp(r'\s')) ||
              !(host == 'res.cloudinary.com' || host.endsWith('.giphy.com')) ||
              url.length > 490) {
            throw const HttpException('upload url');
          }
          _fire('chatSend',
              {'value': '[${type == 'image/gif' ? 'gif' : 'img'}]$url'});
          break;
        } finally {
          client.close();
        }
      }
    } catch (e) {
      if (mounted) {
        final s = '$e';
        _showSnack(SnackBar(
            content: Text(tr(s.contains('upload 404')
                ? 'Image upload route is not live yet. You can send an image link instead.'
                : s.contains('sign-in required') || s.contains('upload 401')
                    ? 'Sign in to upload images.'
                    : s.contains('upload 429')
                        ? 'Upload limit reached. Try again later.'
                        : 'Image upload failed. Try again.'))));
      }
    } finally {
      await drop();
      if (mounted) setState(() => uploading = false);
    }
  }


  /// Voice message (TinyASR era): record AAC on the phone, upload
  /// through the same Worker route as images, send as [voice]<url>.
  /// The Worker must accept audio/mp4 (<=8 MB) for this to land;
  /// until then the failure is shown honestly, nothing fake-sent.
  Future<void> _sendVoiceNote() async {
    if (_blocked() || uploading) return;
    final note =
        await _commCovered(() => showVoiceNoteRecorder(context));
    if (note == null || !mounted) return;
    final file = File(note.path);
    Future<void> drop() async {
      try {
        await file.delete();
      } catch (_) {}
    }

    final size = await file.length().catchError((_) => 0);
    if (size == 0 || size > 8 * 1024 * 1024) {
      await drop();
      if (mounted) {
        _showSnack(SnackBar(
            content: Text(tr('Voice message failed. Try again.'))));
      }
      return;
    }
    setState(() => uploading = true);
    try {
      String? token;
      try {
        token = await _ch.invokeMethod<String>('chatToken');
      } catch (_) {}
      if (token == null || token.isEmpty) {
        throw const HttpException('sign-in required for upload');
      }
      final boundary = 'onair-${DateTime.now().microsecondsSinceEpoch}';
      final head = utf8.encode('--$boundary\r\n'
          'Content-Disposition: form-data; name="file"; '
          'filename="voice.m4a"\r\nContent-Type: audio/mp4\r\n\r\n');
      final tail = utf8.encode('\r\n--$boundary--\r\n');
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 15);
      try {
        final req = await client.postUrl(Uri.parse(_uploadUrl));
        req.followRedirects = false;
        req.headers
            .set('content-type', 'multipart/form-data; boundary=$boundary');
        req.headers.set('authorization', 'Bearer $token');
        (await appCheckHeaders(_uploadUrl)).forEach(req.headers.set);
        req.contentLength = head.length + size + tail.length;
        req.add(head);
        await req.addStream(file.openRead());
        req.add(tail);
        final res = await req.close().timeout(const Duration(seconds: 60));
        final buf = StringBuffer();
        var replyBytes = 0;
        await for (final chunk in res
            .transform(utf8.decoder)
            .timeout(const Duration(seconds: 30))) {
          buf.write(chunk);
          replyBytes += utf8.encode(chunk).length;
          if (replyBytes > 65536) {
            throw const HttpException('upload reply too large');
          }
        }
        if (res.statusCode != 200) {
          throw HttpException('upload ${res.statusCode}');
        }
        final url = '${(jsonDecode(buf.toString()) as Map)['url'] ?? ''}';
        final uri = Uri.tryParse(url);
        final host = uri?.host ?? '';
        if (!url.startsWith('https://') ||
            uri == null ||
            uri.userInfo.isNotEmpty ||
            url.contains(RegExp(r'\s')) ||
            host != 'res.cloudinary.com' ||
            url.length > 490) {
          throw const HttpException('upload url');
        }
        _fire('chatSend', {'value': '[voice]$url'});
      } finally {
        client.close();
      }
    } catch (e) {
      if (mounted) {
        final msg = '$e';
        _showSnack(SnackBar(
            content: Text(tr(msg.contains('upload 415') ||
                    msg.contains('upload 404')
                ? 'Voice upload is not live yet. Try again later.'
                : msg.contains('sign-in required') ||
                        msg.contains('upload 401')
                    ? 'Sign in to send voice messages.'
                    : 'Voice message failed. Try again.'))));
      }
    } finally {
      await drop();
      if (mounted) setState(() => uploading = false);
    }
  }

  void _attach() {
    _showCommSheet<void>(
      context,
      isScrollControlled: true,
      builder: (sheet) => ConstrainedBox(
        constraints:
            BoxConstraints(maxHeight: MediaQuery.sizeOf(sheet).height * .85),
        child: SingleChildScrollView(
          physics: const BouncingScrollPhysics(),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.only(top: 6, bottom: 14),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                _commSheetRow(sheet,
                    icon: Icons.mic_none_rounded,
                    label: tr('Voice message'), onTap: () {
                  Navigator.pop(sheet);
                  _sendVoiceNote();
                }),
                _commSheetRow(sheet,
                    icon: Icons.photo_library_outlined,
                    label: tr('Photo or video'), onTap: () {
                  Navigator.pop(sheet);
                  _sendFromPhone();
                }),
                _commSheetRow(sheet,
                    icon: Icons.link,
                    label: tr('Image link'), onTap: () {
                  Navigator.pop(sheet);
                  _sendMedia('img');
                }),
                _commSheetRow(sheet,
                    icon: Icons.gif_box_outlined, label: 'GIF', onTap: () {
                  Navigator.pop(sheet);
                  _gifSheet('gif');
                }),
                _commSheetRow(sheet,
                    icon: Icons.sticky_note_2_outlined,
                    label: tr('Sticker'), onTap: () {
                  Navigator.pop(sheet);
                  _gifSheet('sticker');
                }),
                _commSheetRow(sheet,
                    icon: Icons.bar_chart, label: tr('Poll'), onTap: () {
                  Navigator.pop(sheet);
                  _pollSheet();
                }),
                _commSheetRow(sheet,
                    icon: Icons.link, label: tr('GIF link'), onTap: () {
                  Navigator.pop(sheet);
                  _sendMedia('gif');
                }),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  bool _sending = false;

  /// Signed out / no Firebase config: UI stays exact and previewable,
  /// but nothing is ever shown as sent. Returns true when blocked.
  bool _blocked() {
    if (user != null && _banned) {
      _showSnack(SnackBar(
          content: Text(tr(
              'You cannot send messages right now. You may be blocked or timed out.'))));
      return true;
    }
    if (user != null) return false;
    _showSnack(SnackBar(
        content: Text(_noticeShown ??
            tr('Google sign-in is needed to send (Firebase is not configured yet). Message was not sent.'))));
    return true;
  }

  Future<void> _send() async {
    // Input clears only after native accepts, so a double-tap (or
    // Enter + tap) before that posted the same message twice.
    if (_sending || _blocked()) return;
    final text = input.text.trim();
    if (text.isEmpty) return;
    if (text.length > 500) {
      // Native chat truncates at 500; say so instead of silently cutting.
      _showSnack(
          SnackBar(content: Text(tr('Keep the message within 500 characters'))));
      return;
    }
    _sending = true;
    try {
      await _ch.invokeMethod('chatSend', {'value': text});
      // Clear only after native accepts: a failed send used to eat
      // the typed message with no error shown.
      if (input.text.trim() == text) input.clear();
    } catch (_) {
      if (mounted) {
        _showSnack(SnackBar(
            content: Text(tr('Message could not be sent, try again'))));
      }
    } finally {
      _sending = false;
    }
  }

  Future<void> _profile() async {
    if (user == null) return;
    final name = TextEditingController(
        text: user!['name'] is String ? user!['name'] as String : '');
    final action = await _showCommDialog<String>(
      context: context,
      builder: (d) => _commAlertDialog(d,
        title: Text(tr('Profile')),
        content: TextField(
          controller: name,
          maxLength: 40,
          cursorColor: _commAccent(Theme.of(context).colorScheme),
          style: TextStyle(color: _commFg(Theme.of(context).colorScheme)),
          decoration: InputDecoration(
            hintText: tr('Name'),
            hintStyle: TextStyle(
                color: _commFgDim(Theme.of(context).colorScheme)),
            counterStyle: TextStyle(
                color: _commFgDim(Theme.of(context).colorScheme)),
            enabledBorder: UnderlineInputBorder(
                borderSide: BorderSide(
                    color: _commFg(Theme.of(context).colorScheme)
                        .withValues(alpha: .28))),
            focusedBorder: UnderlineInputBorder(
                borderSide: BorderSide(
                    color: _commAccent(Theme.of(context).colorScheme),
                    width: 1.6)),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, 'blocked'),
              child: Text(tr('Blocked users'))),
          TextButton(
              onPressed: () => Navigator.pop(d, 'wipe'),
              child: Text(tr('Delete account'))),
          TextButton(
              onPressed: () => Navigator.pop(d, 'out'),
              child: Text(tr('Sign out'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, 'save'),
              child: Text(tr('Save'))),
        ],
      ),
    );
    if (action == 'out') _signOut();
    if (action == 'blocked') _blockedList();
    if (action == 'wipe') _deleteAccount();
    if (action == 'save' && name.text.trim().isNotEmpty) {
      _fire('chatRename', {'value': name.text.trim()});
    }
    // Dialog exit animation still rebuilds the TextField after the
    // future completes; disposing now crashed it.
    Future<void>.delayed(const Duration(milliseconds: 400), name.dispose);
  }

  Future<void> _delete(Map m) async {
    if (m['del'] == true) return;
    if (m['uid'] != user?['uid'] && user?['admin'] != true) return;
    final yes = await _showCommDialog<bool>(
      context: context,
      builder: (d) => _commAlertDialog(d,
        title: Text(tr('Delete this message?')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: Text(tr('No'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: Text(tr('Delete'))),
        ],
      ),
    );
    if (yes == true && m['id'] != null) {
      _fire('chatDelete', {'value': m['id']});
    }
  }

  /// Report or block someone else's message.
  Future<void> _safetyMenu(Map m) async {
    final a = await _showCommSheet<String>(
      context,
      builder: (s) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.only(top: 6, bottom: 14),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            if (user != null)
              _commSheetRow(s,
                  icon: Icons.flag_outlined,
                  label: tr('Report message'),
                  onTap: () => Navigator.pop(s, 'report')),
            _commSheetRow(s,
                icon: Icons.block,
                label: tr('Block this user'),
                onTap: () => Navigator.pop(s, 'block')),
          ]),
        ),
      ),
    );
    if (a == null || !mounted) return;
    if (a == 'block') {
      _setBlocked({...blocked, '${m['uid']}': '${m['name'] ?? ''}'});
      return;
    }
    bool ok = false;
    try {
      ok = await _ch.invokeMethod<bool>('chatReport', {'value': m['id']}) == true;
    } catch (_) {}
    if (mounted) {
      _showSnack(SnackBar(
          content: Text(ok
              ? tr('Report sent')
              : tr('Could not report (maybe already reported)'))));
    }
  }

  Future<void> _blockedList() async {
    await _showCommSheet<void>(
      context,
      isScrollControlled: true,
      builder: (s) {
        final c = Theme.of(s).colorScheme;
        return ConstrainedBox(
          constraints:
              BoxConstraints(maxHeight: MediaQuery.sizeOf(s).height * .7),
          child: ListView(
            shrinkWrap: true,
            physics: const BouncingScrollPhysics(),
            padding: const EdgeInsets.only(top: 6, bottom: 18),
            children: [
              if (blocked.isEmpty)
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
                  child: Text(tr('No blocked users'),
                      style: TextStyle(fontSize: 16, color: _commFg(c))),
                ),
              for (final e in blocked.entries)
                _commSheetRow(s,
                    icon: Icons.block,
                    label: e.value,
                    trailing: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 7),
                      decoration: BoxDecoration(
                        color: _commFg(c).withValues(alpha: .07),
                        border: Border.all(
                            color: _commFg(c).withValues(alpha: .14)),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(tr('Unblock'),
                          style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color:
                                  _commMono(c) ? _commFg(c) : c.primary)),
                    ), onTap: () {
                  Navigator.pop(s);
                  _setBlocked({...blocked}..remove(e.key));
                }),
            ],
          ),
        );
      },
    );
  }

  Future<void> _deleteAccount() async {
    final yes = await _showCommDialog<bool>(
      context: context,
      builder: (d) => _commAlertDialog(d,
        title: Text(tr('Delete account?')),
        content: Text(
            tr('Your account and chat messages will be permanently deleted.')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: Text(tr('No'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: Text(tr('Delete'))),
        ],
      ),
    );
    if (yes != true) return;
    bool ok = false;
    try {
      ok = await _ch.invokeMethod<bool>('chatDeleteAccount') == true;
    } catch (_) {}
    if (ok) await _signOut();
    if (mounted) {
      _showSnack(SnackBar(
          content: Text(ok
              ? tr('Account deleted')
              : tr('Could not delete. Try again'))));
    }
  }

  /// Long-press: admins get pin/timeout/block (old chat menu),
  /// everyone else keeps the delete-own flow.
  Future<void> _messageMenu(Map m) async {
    if (m['del'] == true) return;
    if (user?['admin'] != true) {
      if (user != null && m['uid'] == user!['uid']) return _delete(m);
      return _safetyMenu(m);
    }
    final pinned = pins.any((e) => e is Map && '${e['id']}' == '${m['id']}');
    final action = await _showCommSheet<String>(
      context,
      isScrollControlled: true,
      builder: (sheet) => ConstrainedBox(
        constraints:
            BoxConstraints(maxHeight: MediaQuery.sizeOf(sheet).height * .85),
        child: SingleChildScrollView(
          physics: const BouncingScrollPhysics(),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.only(top: 6, bottom: 14),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                _commSheetRow(sheet,
                    icon: Icons.push_pin_outlined,
                    label: tr(pinned ? 'Unpin message' : 'Pin message'),
                    onTap: () => Navigator.pop(sheet, 'pin')),
                for (final (label, mins) in const [
                  ('Timeout 10 minutes', 10),
                  ('Timeout 1 hour', 60),
                  ('Timeout 1 day', 1440),
                  ('Timeout 7 days', 10080),
                ])
                  _commSheetRow(sheet,
                      icon: Icons.timer_outlined,
                      label: tr(label),
                      onTap: () => Navigator.pop(sheet, 'ban:$mins')),
                _commSheetRow(sheet,
                    icon: Icons.block,
                    label: tr('Block user'),
                    onTap: () => Navigator.pop(sheet, 'ban:-1')),
                _commSheetRow(sheet,
                    icon: Icons.lock_open,
                    label: tr('Unblock / remove timeout'),
                    onTap: () => Navigator.pop(sheet, 'ban:0')),
                _commSheetRow(sheet,
                    icon: Icons.delete_outline,
                    label: tr('Delete message'),
                    onTap: () => Navigator.pop(sheet, 'del')),
              ]),
            ),
          ),
        ),
      ),
    );
    if (action == null || !mounted) return;
    if (action == 'del') return _delete(m);
    try {
      if (action == 'pin') {
        await _ch.invokeMethod('chatPin', {
          'id': '${m['id']}',
          'name': '${m['name'] ?? ''}',
          'text': '${m['text'] ?? ''}',
          'on': !pinned,
        });
      } else if (action.startsWith('ban:')) {
        await _ch.invokeMethod('chatBan', {
          'uid': '${m['uid'] ?? ''}',
          'name': '${m['name'] ?? ''}',
          'minutes': int.parse(action.substring(4)),
        });
      }
    } catch (_) {
      if (mounted) {
        _showSnack(SnackBar(
            content: Text(tr('Could not send the message'))));
      }
    }
  }

  /// Picture, GIF, sticker or video link, from the same hosts the old app used.
  static final _mediaRe = RegExp(r'^\[(img|gif|sticker|vid|voice)\](https://\S+)$');

  (String, String)? _media(String text) {
    final m = _mediaRe.firstMatch(text);
    final uri = Uri.tryParse(m?.group(2) ?? '');
    final host = uri?.host ?? '';
    if (m == null ||
        uri == null ||
        uri.userInfo.isNotEmpty ||
        !(host == 'res.cloudinary.com' ||
            host.endsWith('.giphy.com') ||
            host == 'media.tenor.com' ||
            host == 'c.tenor.com')) {
      return null;
    }
    return (m.group(1)!, m.group(2)!);
  }

  void _view(String url) => _showCommDialog<void>(
        context: context,
        builder: (d) => GestureDetector(
          onTap: () => Navigator.pop(d),
          child: InteractiveViewer(
              child: CachedImage(url,
                  cacheWidth: 1080,
                  errorBuilder: (_, __, ___) => Center(
                      child: Text(tr('Could not load image'),
                          style: const TextStyle(color: Colors.white))))),
        ),
      );

  static final _pollRe = RegExp(r'^\[poll\]([A-Za-z0-9]{10,40})$');

  /// Poll card with result bars (old .cpl/.cpo: bar fills --p%).
  /// [data] is the chatPolls doc {q, opts, votes:{uid:index}} (a
  /// counts list is also accepted); null = not loaded yet.
  /// [previewVote] is local-preview only: it never leaves the phone.
  Widget _pollCard(String id, Map? data, Color color,
      {int? previewVote,
      void Function(int)? onPreviewVote,
      bool own = false}) {
    final c = Theme.of(context).colorScheme;
    final dark = c.brightness == Brightness.dark;
    final mono = _commMono(c);
    // Own poll = purple always (like own bubbles), even in mono;
    // other people's polls follow the theme (mono = B/W).
    final accent = own ? const Color(0xFF7C3AED) : _commAccent(c);
    final opts = [
      for (final o in (data?['opts'] is List ? data!['opts'] as List : [])) '$o'
    ];
    final counts = List<int>.filled(opts.length, 0);
    var total = 0;
    int? myVote = previewVote;
    final votes = data?['votes'];
    if (votes is Map) {
      for (final e in votes.entries) {
        final i = e.value is num ? (e.value as num).toInt() : -1;
        if (i >= 0 && i < counts.length) {
          counts[i]++;
          total++;
          if ('${e.key}' == '${user?['uid']}') myVote = i;
        }
      }
    } else if (votes is List) {
      for (var i = 0; i < votes.length && i < counts.length; i++) {
        if (votes[i] is num) {
          counts[i] = (votes[i] as num).toInt();
          total += counts[i];
        }
      }
    }
    if (previewVote != null &&
        previewVote >= 0 &&
        previewVote < counts.length) {
      counts[previewVote]++;
      total++;
    }
    return Container(
      width: math.min(340.0, MediaQuery.sizeOf(context).width * .80),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      decoration: BoxDecoration(
        // Light-grey glass in mono (reference), accent-tinted
        // glass in colour themes; opaque enough over the ambient.
        color: dark
            ? Color.alphaBlend(accent.withValues(alpha: mono && !own ? .10 : .14),
                Colors.white.withValues(alpha: .09))
            : Color.alphaBlend(accent.withValues(alpha: mono && !own ? .06 : .10),
                Colors.white.withValues(alpha: .78)),
        border: Border.all(color: accent.withValues(alpha: .28)),
        borderRadius: BorderRadius.circular(22),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(Icons.bar_chart, size: 20, color: accent),
          const SizedBox(width: 7),
          Text(tr('Poll'),
              style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: _commFg(c))),
        ]),
        const SizedBox(height: 7),
        if (data == null || opts.isEmpty)
          Text(tr('Loading…'), style: TextStyle(color: _commFgDim(c)))
        else ...[
          Text('${data['q'] ?? ''}',
              style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: _commFg(c))),
          for (var i = 0; i < opts.length; i++)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: () =>
                    onPreviewVote != null ? onPreviewVote(i) : _vote(id, i),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                        color: myVote == i
                            ? accent.withValues(alpha: .75)
                            : _commFg(c).withValues(alpha: .16)),
                    // Result bar: filled fraction = vote share.
                    gradient: LinearGradient(
                      stops: [
                        total == 0 ? 0 : counts[i] / total,
                        total == 0 ? 0 : counts[i] / total,
                      ],
                      colors: [
                        accent.withValues(alpha: mono && !own ? .28 : .38),
                        _commFg(c).withValues(alpha: .05),
                      ],
                    ),
                  ),
                  child: Row(children: [
                    Expanded(
                        child: Text(opts[i],
                            style: TextStyle(
                                fontSize: 15, color: _commFg(c)))),
                    const SizedBox(width: 8),
                    Text(
                        '${total == 0 ? 0 : (100 * counts[i] / total).round()}%',
                        style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: _commFg(c))),
                  ]),
                ),
              ),
            ),
          const SizedBox(height: 8),
          Text(tr('{n} votes').replaceAll('{n}', '$total'),
              style:
                  TextStyle(fontSize: 12, color: _commFgDim(c))),
        ],
      ]),
    );
  }

  Future<void> _vote(String id, int index) async {
    if (_blocked()) return;
    try {
      // Native chatPollVote writes votes.{uid}; a failure is
      // honestly not counted, never faked locally.
      await _ch.invokeMethod('chatPollVote', {'id': id, 'index': index});
    } catch (_) {
      if (mounted) {
        _showSnack(SnackBar(
            content: Text(tr('Voting is not available yet, vote was not counted.'))));
      }
    }
  }

  /// Poll sheet (old plSheet): Question, Option 1, Option 2,
  /// Add option (max 6), Post (white). Posting needs native
  /// chatPoll + admin + Firebase; without it the sheet shows a
  /// local preview whose bars work (1 vote = 100% / 0%) and says
  /// plainly that nothing was posted.
  void _pollSheet() {
    final question = TextEditingController();
    final options = [TextEditingController(), TextEditingController()];
    int? previewVote;
    var preview = false;
    var posting = false; // Post in flight: double-tap posts once
    _showCommSheet<void>(
      context,
      isScrollControlled: true,
      builder: (sheet) => StatefulBuilder(
        builder: (sheet, setSheet) {
          final c = Theme.of(sheet).colorScheme;
          final opts = [
            for (final o in options)
              if (o.text.trim().isNotEmpty) o.text.trim()
          ];
          InputDecoration fieldDeco(String hint) => InputDecoration(
                hintText: hint,
                hintStyle: TextStyle(color: _commFgDim(c)),
                counterText: '',
                counterStyle: TextStyle(color: _commFgDim(c)),
                filled: true,
                fillColor: _commFg(c).withValues(alpha: .07),
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide(
                        color: _commFg(c).withValues(alpha: .14))),
                enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide(
                        color: _commFg(c).withValues(alpha: .14))),
                focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide:
                        BorderSide(color: _commAccent(c), width: 1.4)),
              );
          return SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            padding: EdgeInsets.fromLTRB(
                20, 8, 20, 20 + MediaQuery.viewInsetsOf(sheet).bottom),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Row(children: [
                Icon(Icons.bar_chart,
                    size: 24,
                    color: _commMono(c) ? _commFg(c) : c.primary),
                const SizedBox(width: 9),
                Expanded(
                    child: Text(tr('Poll'),
                        style: TextStyle(
                            fontSize: 22,
                            fontWeight: FontWeight.w700,
                            color: _commFg(c)))),
                IconButton(
                    tooltip: tr('Close'),
                    onPressed: () => Navigator.pop(sheet),
                    icon: Icon(Icons.close, color: _commFg(c))),
              ]),
              const SizedBox(height: 12),
              TextField(
                controller: question,
                maxLength: 200,
                cursorColor: _commAccent(c),
                style: TextStyle(color: _commFg(c)),
                decoration: fieldDeco(tr('Question')),
                onChanged: (_) => setSheet(() => preview = false),
              ),
              const SizedBox(height: 10),
              for (var i = 0; i < options.length; i++) ...[
                TextField(
                  controller: options[i],
                  maxLength: 80,
                  cursorColor: _commAccent(c),
                  style: TextStyle(color: _commFg(c)),
                  decoration: fieldDeco(
                      tr('Option {n}').replaceAll('{n}', '${i + 1}')),
                  onChanged: (_) => setSheet(() => preview = false),
                ),
                const SizedBox(height: 10),
              ],
              if (options.length < 6)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    style: TextButton.styleFrom(
                        foregroundColor: _commAccent(c),
                        overlayColor:
                            _commAccent(c).withValues(alpha: .12)),
                    onPressed: () =>
                        setSheet(() => options.add(TextEditingController())),
                    child: Text(tr('Add option')),
                  ),
                ),
              if (preview) ...[
                const SizedBox(height: 8),
                _pollCard(
                  'preview',
                  {'q': question.text.trim(), 'opts': opts, 'votes': {}},
                  _commFg(c),
                  previewVote: previewVote,
                  onPreviewVote: (i) => setSheet(() => previewVote = i),
                  own: true,
                ),
                const SizedBox(height: 6),
                Text(
                    tr('Preview — not posted. Posting needs sign-in/admin and Firebase configuration.'),
                    textAlign: TextAlign.center,
                    style:
                        TextStyle(fontSize: 12, color: _commFgDim(c))),
              ],
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  style: FilledButton.styleFrom(
                      // Post = own action: purple always, even mono.
                      backgroundColor: const Color(0xFF7C3AED),
                      foregroundColor: Colors.white,
                      disabledBackgroundColor:
                          const Color(0xFF7C3AED).withValues(alpha: .55),
                      disabledForegroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 15),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16))),
                  // Disabled while posting; the in-flight guard
                  // below also catches a tap queued before the
                  // disabled rebuild lands.
                  onPressed: posting
                      ? null
                      : () async {
                          if (posting) return;
                          // Signed-out/banned (banned admin
                          // included): honest message, no
                          // chatPoll invoke, sheet stays open.
                          // Signed-in non-admin still previews.
                          if (_blocked()) return;
                          if (question.text.trim().isEmpty ||
                              opts.length < 2) {
                            _showSnack(SnackBar(
                                content: Text(tr(
                                    'Add a question and at least 2 options.'))));
                            return;
                          }
                          posting = true;
                          setSheet(() {});
                          if (user?['admin'] == true) {
                            try {
                              await _ch.invokeMethod('chatPoll', {
                                'question': question.text.trim(),
                                'options': jsonEncode(opts),
                              });
                              // Posted: stay disabled through the
                              // exit animation, never re-arm.
                              if (sheet.mounted) Navigator.pop(sheet);
                              return;
                            } catch (_) {
                              // Native refused (no Firebase/admin):
                              // fall through to the preview below.
                            }
                          }
                          if (!sheet.mounted) return;
                          setSheet(() {
                            posting = false;
                            preview = true;
                            previewVote = null;
                          });
                        },
                  child: Text(tr('Post')),
                ),
              ),
            ]),
          );
        },
      ),
    ).whenComplete(() {
      // Exit animation rebuilds fields after the future completes.
      Future<void>.delayed(const Duration(milliseconds: 400), () {
        question.dispose();
        for (final o in options) {
          o.dispose();
        }
      });
    });
  }

  /// In-memory GIF/sticker cache per kind+query: reopening the
  /// sheet (or flipping tabs back) shows the last page instantly
  /// and spends no Worker/GIPHY quota. Session-only, never disk.
  final _gifCache =
      <String, ({List<({String id, String preview, String url})> items, int? next})>{};

  /// GIF/Sticker sheet: GIF|Sticker tab pills, search pill with
  /// voice mic, Trending label, 3-column rounded grid, infinite
  /// scroll. Items come ONLY from the Worker route
  ///   GET /community/giphy?kind=gif|sticker&q=&offset=&limit=24
  /// (empty q = trending; the GIPHY key lives in the Worker's
  /// GIPHY_API_KEY secret, never in the app). Response:
  /// {"items":[{"id","preview","url","sendUrl","w","h"}],
  ///  "nextOffset":n|null} — sendUrl (downsized) is preferred for
  /// the sent message when present; url stays the fallback.
  /// or non-200 {"error":"..."}. Quota/error shows a plain message
  /// + Retry and keeps any cached/feed items — never a blank sheet.
  void _gifSheet(String startTab) {
    var tab = startTab; // gif | sticker
    var queryText = '';
    _gifCtl.clear();
    List<({String id, String preview, String url})>? items;
    int? nextOffset;
    var loading = true;
    var loadingMore = false;
    String? errorText;
    Timer? debounce;
    var seq = 0;
    var moreSeq = 0; // generation of the in-flight load-more
    var failedMore = false; // last error was a later page (Retry target)
    var pendingQuery = false; // typed, debounce load not started yet
    var started = false;
    var lastAutoOffset = -1;
    var voiceCardOpen = false; // PopScope: Back closes card first
    var sendingGif = false; // double-tap sends once
    var emptyMergePages = 0; // consecutive all-duplicate pages
    final scroll = ScrollController();

    String cacheKey() => '$tab|${queryText.trim().toLowerCase()}';

    _showCommSheet<void>(
      context,
      isScrollControlled: true,
      builder: (sheet) => StatefulBuilder(
        builder: (sheet, setSheet) {
          // Local preview: real GIF/sticker urls already in feed,
          // shown when the route fails so the sheet is never blank.
          List<({String id, String preview, String url})> feedFallback() {
            final seen = <String>{};
            final found = <({String id, String preview, String url})>[];
            for (final m in messages.cast<Map>()) {
              final media = _media('${m['text'] ?? ''}');
              if (media != null && media.$1 == tab && seen.add(media.$2)) {
                found.add((id: media.$2, preview: media.$2, url: media.$2));
              }
            }
            return found;
          }

          Future<void> load({bool more = false, bool force = false}) async {
            if (!sheet.mounted) return;
            // pendingQuery: the grid still shows the OLD query's
            // items during the typing debounce; a scroll load-more
            // then would fetch the NEW query at the OLD offset and
            // cache the mix under the new query. Block it until
            // the debounced first-page load has started.
            if (more &&
                (pendingQuery ||
                    loadingMore ||
                    loading ||
                    nextOffset == null)) {
              return;
            }
            if (!more) pendingQuery = false;
            final key = cacheKey();
            if (!more && !force) {
              final hit = _gifCache[key];
              if (hit != null) {
                // Instant reopen from cache, zero quota spent.
                // loadingMore reset too: a load-more in flight for
                // the previous tab/query used to leave it stuck on
                // (spinner forever, pagination dead) after a
                // cache-hit tab switch.
                setSheet(() {
                  items = hit.items;
                  nextOffset = hit.next;
                  loading = false;
                  loadingMore = false;
                  failedMore = false;
                  errorText = null;
                });
                return;
              }
            }
            final my = more ? seq : ++seq;
            final myMore = more ? ++moreSeq : moreSeq;
            final offset = more ? (nextOffset ?? 0) : 0;
            setSheet(() {
              if (more) {
                loadingMore = true;
                errorText = null;
              } else {
                loading = true;
                loadingMore = false;
                errorText = null;
              }
            });
            final found = <({String id, String preview, String url})>[];
            int? next;
            String? error;
            try {
              final client = HttpClient()
                ..connectionTimeout = const Duration(seconds: 10);
              try {
                final uri = Uri.parse(
                        'https://onair-ai.tausif01729.workers.dev/community/giphy')
                    .replace(queryParameters: {
                  'kind': tab,
                  'q': queryText.trim(),
                  'offset': '$offset',
                  'limit': '24',
                });
                final req = await client.getUrl(uri);
                final res =
                    await req.close().timeout(const Duration(seconds: 20));
                final body = await res
                    .transform(utf8.decoder)
                    .join()
                    .timeout(const Duration(seconds: 20));
                Object? decoded;
                try {
                  decoded = jsonDecode(body);
                } catch (_) {}
                if (res.statusCode != 200) {
                  final serverError =
                      decoded is Map ? '${decoded['error'] ?? ''}' : '';
                  final quota = res.statusCode == 429 ||
                      serverError.toLowerCase().contains('quota') ||
                      serverError.toLowerCase().contains('rate');
                  error = quota
                      ? tr('GIF limit reached for now. Try again later.')
                      : tr('GIFs could not load. Try again.');
                } else if (decoded is Map) {
                  final list = decoded['items'];
                  if (list is List) {
                    for (final e in list.take(48)) {
                      if (e is Map && e['url'] is String) {
                        // Prefer the downsized sendUrl for the sent
                        // message (lighter for every reader); the
                        // full url remains the fallback.
                        final send = e['sendUrl'] is String &&
                                (e['sendUrl'] as String).isNotEmpty
                            ? e['sendUrl'] as String
                            : e['url'] as String;
                        final m = _media('[$tab]$send');
                        if (m != null) {
                          final pv = e['preview'] is String
                              ? _media('[$tab]${e['preview']}')?.$2
                              : null;
                          found.add((
                            id: '${e['id'] ?? m.$2}',
                            preview: pv ?? m.$2,
                            url: m.$2,
                          ));
                        }
                      }
                    }
                  }
                  final n = decoded['nextOffset'];
                  next = n is num ? n.toInt() : null;
                } else {
                  error = tr('GIFs could not load. Try again.');
                }
              } finally {
                client.close();
              }
            } catch (_) {
              error =
                  tr('GIFs could not load. Check your connection and retry.');
            }
            if (!sheet.mounted || my != seq || key != cacheKey()) {
              // Stale (tab/query changed mid-flight): still clear
              // OUR loadingMore, or it sticks on for the new tab.
              // moreSeq guard: never clear a newer load-more's flag.
              if (more && sheet.mounted && myMore == moreSeq && loadingMore) {
                setSheet(() => loadingMore = false);
              }
              return;
            }
            setSheet(() {
              loading = false;
              loadingMore = false;
              if (error != null) {
                errorText = error;
                failedMore = more;
                if (!more && (items == null || items!.isEmpty)) {
                  // Never blank: cached/feed items stay visible
                  // under the error + Retry.
                  final cached = _gifCache[key]?.items;
                  items = (cached != null && cached.isNotEmpty)
                      ? cached
                      : feedFallback();
                  nextOffset = _gifCache[key]?.next;
                }
                return;
              }
              errorText = null;
              failedMore = false;
              final before = more ? (items?.length ?? 0) : 0;
              final merged = <({String id, String preview, String url})>[
                if (more) ...?items,
              ];
              final seen = {for (final e in merged) e.id};
              for (final e in found) {
                if (seen.add(e.id)) merged.add(e);
              }
              items = merged;
              // All-duplicate page: do NOT end pagination while
              // the Worker still offers a next offset — advance
              // past the duplicates (a later page may be new).
              // Cap consecutive empty-merge pages at 3 so a
              // duplicate-only tail cannot loop burning quota.
              // Stop at once when the Worker says no next page or
              // nextOffset does not advance past this page.
              if (merged.length == before &&
                  next != null &&
                  next > offset) {
                emptyMergePages++;
              } else if (merged.length > before) {
                emptyMergePages = 0;
              }
              nextOffset = (next == null ||
                      next <= offset ||
                      emptyMergePages >= 3)
                  ? null
                  : next;
              if (_gifCache.length >= 24 && !_gifCache.containsKey(key)) {
                _gifCache.remove(_gifCache.keys.first);
              }
              _gifCache[key] = (items: merged, next: nextOffset);
            });
          }

          if (!started) {
            started = true;
            scroll.addListener(() {
              if (errorText == null &&
                  !pendingQuery &&
                  scroll.hasClients &&
                  scroll.position.extentAfter < 420) {
                load(more: true);
              }
            });
            WidgetsBinding.instance.addPostFrameCallback((_) => load());
          }
          final c = Theme.of(sheet).colorScheme;
          final mono = _commMono(c);
          Widget tabPill(String value, String label) {
            final selected = tab == value;
            return InkWell(
              borderRadius: BorderRadius.circular(999),
              onTap: () {
                if (tab == value) return;
                // Typing debounce belongs to the old tab: cancel
                // it or it fires a stale load over the new tab.
                debounce?.cancel();
                debounce = null;
                pendingQuery = false;
                tab = value;
                items = null;
                nextOffset = null;
                errorText = null;
                loadingMore = false;
                failedMore = false;
                lastAutoOffset = -1;
                emptyMergePages = 0;
                load();
              },
              child: Container(
                height: 46,
                padding: const EdgeInsets.symmetric(horizontal: 20),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  gradient:
                      selected ? _commAccentGradient(c) : null,
                  color: selected
                      ? null
                      : _commFg(c).withValues(alpha: .06),
                  border: Border.all(
                      color: _commFg(c)
                          .withValues(alpha: selected ? 0 : .18)),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(label,
                    style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: selected ? _commOnGradient(c) : _commFg(c))),
              ),
            );
          }

          final shownItems = items ?? const [];
          // Short first page (nothing to scroll) still paginates;
          // the offset guard + error check stop any retry loop.
          // Empty page too: no grid is built, so the scroll
          // controller has no clients and the extent check alone
          // left it stuck on "No GIFs found." while the Worker
          // still offered a next page. Empty + nextOffset
          // auto-advances; emptyMergePages caps consecutive
          // empty pages at 3 (then nextOffset is nulled in load
          // and the empty message shows). The post-frame recheck
          // repeats every load(more:) early-return condition, so
          // lastAutoOffset is only spent on a load that starts.
          if (nextOffset != null &&
              !pendingQuery &&
              !loading &&
              !loadingMore &&
              errorText == null &&
              nextOffset != lastAutoOffset) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (sheet.mounted &&
                  !pendingQuery &&
                  !loading &&
                  !loadingMore &&
                  errorText == null &&
                  nextOffset != null &&
                  nextOffset != lastAutoOffset &&
                  ((items?.isEmpty ?? true) ||
                      (scroll.hasClients &&
                          scroll.position.extentAfter < 420))) {
                lastAutoOffset = nextOffset!;
                load(more: true);
              }
            });
          }
          // Voice card open: Back/barrier closes the CARD first,
          // not the sheet. Sheet actually popping closes the
          // card too, so it never outlives its sheet.
          return PopScope(
            canPop: !voiceCardOpen,
            onPopInvokedWithResult: (didPop, result) {
              closeActiveVoiceCard();
            },
            child: SizedBox(
            height: MediaQuery.sizeOf(sheet).height * .76,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                  16, 8, 16, 14 + MediaQuery.viewInsetsOf(sheet).bottom),
              child: Column(children: [
                Row(children: [
                  tabPill('gif', 'GIF'),
                  const SizedBox(width: 8),
                  tabPill('sticker', tr('Sticker')),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Container(
                      height: 52,
                      decoration: BoxDecoration(
                        color: _commFg(c).withValues(alpha: .07),
                        border: Border.all(
                            color: _commFg(c).withValues(alpha: .16)),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: TextField(
                        controller: _gifCtl,
                        cursorColor: _commAccent(c),
                        style: TextStyle(color: _commFg(c), fontSize: 16),
                        decoration: InputDecoration(
                          hintText: tab == 'gif'
                              ? tr('Search GIF...')
                              : tr('Search sticker...'),
                          hintStyle: TextStyle(color: _commFgDim(c)),
                          filled: false,
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          contentPadding:
                              const EdgeInsets.fromLTRB(18, 14, 0, 14),
                          suffixIcon: _CommVoiceMic(
                              controller: _gifCtl,
                              mode: VoiceMode.search,
                              size: 38,
                              iconSize: 21,
                              onCardOpenChanged: (open) {
                                voiceCardOpen = open;
                                if (sheet.mounted) setSheet(() {});
                              },
                              onSearch: (v) {
                                if (!sheet.mounted) return;
                                debounce?.cancel();
                                debounce = null;
                                pendingQuery = false;
                                setSheet(() {
                                  queryText = v;
                                  nextOffset = null;
                                  errorText = null;
                                  loadingMore = false;
                                  failedMore = false;
                                  lastAutoOffset = -1;
                                  emptyMergePages = 0;
                                });
                                load();
                              }),
                        ),
                        onChanged: (v) {
                          // setSheet so the Trending/Search label
                          // follows typing at once, not only after
                          // the debounced load lands.
                          setSheet(() {
                            queryText = v;
                            // Old offset/error belong to the old
                            // query: clear them now, not when the
                            // debounced load lands, or a scroll in
                            // between paginates the new query from
                            // the old offset (see pendingQuery).
                            nextOffset = null;
                            errorText = null;
                            pendingQuery = true;
                            loadingMore = false;
                            failedMore = false;
                            lastAutoOffset = -1;
                            emptyMergePages = 0;
                          });
                          debounce?.cancel();
                          debounce =
                              Timer(const Duration(milliseconds: 500), load);
                        },
                      ),
                    ),
                  ),
                ]),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(4, 16, 4, 10),
                    child: Text(
                        tr(queryText.trim().isEmpty ? 'Trending' : 'Search'),
                        style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: _commFgDim(c))),
                  ),
                ),
                if (errorText != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Row(children: [
                      Icon(Icons.info_outline,
                          size: 18,
                          color: mono ? _commFgDim(c) : c.primary),
                      const SizedBox(width: 8),
                      Expanded(
                          child: Text(errorText!,
                              style: TextStyle(
                                  fontSize: 13, color: _commFg(c)))),
                      TextButton(
                        // Retry the failed page only; already-loaded
                        // pages stay (force reload threw them away).
                        onPressed: () => failedMore && nextOffset != null
                            ? load(more: true)
                            : load(force: true),
                        child: Text(tr('Retry'),
                            style: TextStyle(
                                fontWeight: FontWeight.w700,
                                color: mono ? _commFg(c) : c.primary)),
                      ),
                    ]),
                  ),
                Expanded(
                  // Empty with a next page still on offer is not
                  // "No GIFs found." yet: the auto-advance above
                  // is fetching it (cap 3 empty pages, then
                  // nextOffset nulls and the message shows).
                  child: (loading && items == null) ||
                          (shownItems.isEmpty &&
                              errorText == null &&
                              nextOffset != null)
                      ? Center(
                          child: CircularProgressIndicator(
                              color: mono ? _commFg(c) : c.primary))
                      : shownItems.isEmpty
                          ? Center(
                              child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                        errorText ??
                                            tr('No GIFs found.'),
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                            color: _commFgDim(c))),
                                    if (errorText != null) ...[
                                      const SizedBox(height: 12),
                                      FilledButton(
                                        style: FilledButton.styleFrom(
                                            backgroundColor: mono
                                                ? _commFg(c)
                                                : c.primary,
                                            foregroundColor:
                                                    mono
                                                        ? _commOnGradient(c)
                                                        : c.onPrimary),
                                        onPressed: () =>
                                            failedMore && nextOffset != null
                                                ? load(more: true)
                                                : load(force: true),
                                        child: Text(tr('Retry')),
                                      ),
                                    ],
                                  ]),
                            )
                          : GridView.builder(
                              controller: scroll,
                              addAutomaticKeepAlives: false,
                              physics: const BouncingScrollPhysics(),
                              gridDelegate:
                                  const SliverGridDelegateWithFixedCrossAxisCount(
                                      crossAxisCount: 3,
                                      mainAxisSpacing: 8,
                                      crossAxisSpacing: 8),
                              itemCount: shownItems.length,
                              itemBuilder: (_, i) => InkWell(
                                borderRadius: BorderRadius.circular(16),
                                onTap: () async {
                                  // In-flight guard: double-tap
                                  // sent the same GIF twice.
                                  if (sendingGif || _blocked()) return;
                                  sendingGif = true;
                                  try {
                                    await _ch.invokeMethod('chatSend',
                                        {'value': '[$tab]${shownItems[i].url}'});
                                    if (sheet.mounted) {
                                      Navigator.pop(sheet);
                                    }
                                  } catch (_) {
                                    if (mounted) {
                                      _showSnack(SnackBar(
                                              content: Text(tr(
                                                  'Could not send, try again'))));
                                    }
                                  } finally {
                                    sendingGif = false;
                                  }
                                },
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(16),
                                  child: CachedImage(shownItems[i].preview,
                                      fit: BoxFit.cover,
                                      cacheWidth: 360,
                                      errorBuilder: (_, __, ___) =>
                                          Container(
                                              color: _commFg(c)
                                                  .withValues(alpha: .07),
                                              child: Center(
                                                  child: Icon(
                                                      Icons
                                                          .broken_image_outlined,
                                                      color: _commFgDim(c))))),
                                ),
                              ),
                            ),
                ),
                // Empty grid already shows the centre spinner
                // while auto-advancing; no second one below.
                if (loadingMore && shownItems.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(
                          strokeWidth: 2.4,
                          color: mono ? _commFg(c) : c.primary),
                    ),
                  ),
              ]),
            ),
            ),
          );
        },
      ),
    ).whenComplete(() {
      // Drag/barrier pop that bypassed PopScope still closes
      // the voice card with its sheet.
      closeActiveVoiceCard();
      debounce?.cancel();
      // Exit animation still rebuilds the grid with this
      // controller after the future completes; disposing now was
      // use-after-dispose. Delay like the poll controllers.
      Future<void>.delayed(const Duration(milliseconds: 400), scroll.dispose);
    });
  }

  Widget _content(Map m, Color color, {bool own = false}) {
    final text = m['del'] == true ? tr('Message deleted') : '${m['text'] ?? ''}';
    final pollId = _pollRe.firstMatch(text)?.group(1);
    if (pollId != null) {
      final data = polls[pollId];
      return _pollCard(pollId, data is Map ? data : null, color, own: own);
    }
    if (text.startsWith('[announce]')) {
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.campaign_outlined, size: 18, color: color),
          const SizedBox(width: 6),
          Text(tr('Announcement'),
              style: TextStyle(fontWeight: FontWeight.w700, color: color)),
        ]),
        const SizedBox(height: 4),
        Text(text.substring(10).trim(),
            style: TextStyle(fontSize: 16, height: 1.35, color: color)),
      ]);
    }
    final media = _media(text);
    if (media == null) {
      return Text(text,
          style: TextStyle(fontSize: 16, height: 1.35, color: color));
    }
    final (kind, url) = media;
    if (kind == 'voice') {
      // Voice note: play on tap, transcript only when asked
      // (TinyASR on this phone, cached, original kept). The
      // wrapper holds the ambient covered while the transcript
      // language sheet is open (exact inc/dec, dispose-safe).
      return _CommVoiceNote(
        audioUrl: url,
        cacheId: '${m['id'] ?? url}',
        color: color,
        own: own,
      );
    }
    if (kind == 'vid') {
      return TextButton.icon(
          style: TextButton.styleFrom(
              foregroundColor: color,
              overlayColor: color.withValues(alpha: .12)),
          // _media only trusts direct-media hosts (Cloudinary/Giphy/
          // Tenor): play natively, never dump the tap in the browser.
          onPressed: () => play([url], const ['Video'], 0),
          icon: Icon(Icons.play_circle, color: color),
          label: Text(tr('Video'), style: TextStyle(color: color)));
    }
    // Old app: sticker sent big, min(48vw, 180px), no bubble behind it.
    final w = kind == 'sticker'
        ? math.min(180.0, MediaQuery.sizeOf(context).width * .48)
        : math.min(230.0, MediaQuery.sizeOf(context).width * .62);
    return GestureDetector(
      onTap: () => _view(url),
      onLongPress: () => _messageMenu(m),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: CachedImage(url,
            width: w,
            // Decode near display size, not full resolution: scroll stays smooth.
            cacheWidth: (w * MediaQuery.devicePixelRatioOf(context))
                .round()
                .clamp(200, 720),
            loadingBuilder: (_, child, progress) => progress == null
                ? child
                : SizedBox(
                    width: w,
                    height: w * .75,
                    child: Center(
                        child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: own
                                ? Colors.white
                                : _commAccent(
                                    Theme.of(context).colorScheme)))),
            errorBuilder: (_, __, ___) =>
                Text(tr('Could not load image'), style: TextStyle(color: color))),
      ),
    );
  }

  DateTime? _time(Map m) {
    final ts = _tsOf(m);
    // A corrupt/future-unit ts (µs/ns written by another client)
    // outside DateTime's range threw RangeError in build.
    if (ts <= 0 || ts > 8640000000000000) return null;
    return DateTime.fromMillisecondsSinceEpoch(ts);
  }

  bool _isMine(Map m) =>
      m['uid'] != null &&
      '${m['uid']}'.isNotEmpty &&
      m['uid'] == user?['uid'];

  /// Same visual group: same sender, same day, <=10 minutes apart.
  bool _sameGroup(Map a, Map b) {
    if ('${a['uid']}' != '${b['uid']}') return false;
    final ta = _time(a), tb = _time(b);
    if (ta == null || tb == null) return true;
    return DateUtils.isSameDay(ta, tb) &&
        ta.difference(tb).abs() <= const Duration(minutes: 10);
  }

  /// [firstOfGroup] = visually topmost of a consecutive same-sender
  /// run (name shows above it); [lastOfGroup] = visually bottommost
  /// (avatar sits beside it, bottom-aligned, like the references).
  /// [newest] = the very latest message in the shown list.
  Widget _bubble(Map m, ColorScheme c,
      {required bool firstOfGroup,
      required bool lastOfGroup,
      required bool newest}) {
    final mine = _isMine(m);
    final dark = c.brightness == Brightness.dark;
    final text = '${m['text'] ?? ''}';
    final mediaKind = m['del'] == true ? null : _media(text)?.$1;
    final sticker = mediaKind == 'sticker';
    final poll = m['del'] != true && _pollRe.hasMatch(text);
    final color = mine ? Colors.white : _commFg(c);
    final t = _time(m);
    final name = '${m['name'] ?? 'User'}';
    final gold = m['gold'] == true;
    // No read-receipt data exists in the message docs, so "Read"
    // is never faked: the newest own message shows its time under
    // the bubble (reference position), other bubbles carry the
    // time inside, bottom-right.
    final timeUnder = mine && newest && t != null;
    final timeText = t == null
        ? null
        : Text(TimeOfDay.fromDateTime(t).format(context),
            style: TextStyle(
                fontSize: 11,
                color: sticker || poll
                    ? _commFgDim(c)
                    : mine
                        ? Colors.white.withValues(alpha: .72)
                        : _commFgDim(c)));
    final bubble = GestureDetector(
      onLongPress: () => _messageMenu(m),
      child: Container(
        constraints:
            BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * .78),
        padding: sticker || poll
            ? EdgeInsets.zero
            : (mediaKind == 'img' || mediaKind == 'gif')
                ? const EdgeInsets.all(6)
                : const EdgeInsets.fromLTRB(14, 10, 14, 9),
        decoration: sticker || poll
            ? const BoxDecoration()
            : BoxDecoration(
                // Own = vivid purple gradient ALWAYS (references),
                // other = translucent dark/light glass.
                gradient: mine ? _ownGradient : null,
                color: mine
                    ? null
                    : dark
                        ? Colors.white.withValues(alpha: .10)
                        : Colors.white.withValues(alpha: .72),
                border: Border.all(
                    color: mine
                        ? Colors.white.withValues(alpha: .16)
                        : _commFg(c).withValues(alpha: dark ? .13 : .08)),
                boxShadow: mine && gfxOf(context) != 'lite'
                    ? [
                        BoxShadow(
                            color: const Color(0xFF7C3AED)
                                .withValues(alpha: dark ? .34 : .26),
                            blurRadius: 18,
                            offset: const Offset(0, 5),
                            blurStyle: BlurStyle.outer),
                      ]
                    : const [],
                borderRadius: BorderRadius.only(
                  topLeft: const Radius.circular(20),
                  topRight: const Radius.circular(20),
                  // Small tail corner only on the last bubble of
                  // a group; grouped bubbles stay fully round.
                  bottomLeft:
                      Radius.circular(!mine && lastOfGroup ? 6 : 20),
                  bottomRight:
                      Radius.circular(mine && lastOfGroup ? 6 : 20),
                )),
        // Plain text: time sits beside the last line, bottom-right
        // (a Column would right-align a short "hi" over its time).
        // Media/poll/voice content is wider than the time, so the
        // time simply tucks under its bottom-right corner.
        child: mediaKind == null && !poll && timeText != null && !timeUnder
            ? Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Flexible(child: _content(m, color, own: mine)),
                  const SizedBox(width: 10),
                  Padding(
                      padding: const EdgeInsets.only(bottom: 1),
                      child: timeText),
                ],
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                mainAxisSize: MainAxisSize.min,
                children: [
                  _content(m, color, own: mine),
                  if (timeText != null && !timeUnder) ...[
                    const SizedBox(height: 3),
                    timeText,
                  ],
                ]),
      ),
    );
    final nameRow = Row(mainAxisSize: MainAxisSize.min, children: [
      Flexible(
        child: Text(name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                // Verified name + tick follow the theme (violet =
                // purple, mono = B/W); no gold exception.
                color: gold ? _commAccent(c) : _commFgDim(c))),
      ),
      if (gold) ...[
        const SizedBox(width: 3),
        Icon(Icons.verified, size: 16, color: _commAccent(c)),
      ],
    ]);
    if (mine) {
      return Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
        if (gold && firstOfGroup)
          Padding(
              padding: const EdgeInsets.only(bottom: 4, right: 2),
              child: nameRow),
        bubble,
        if (timeUnder)
          Padding(
            padding: const EdgeInsets.only(top: 5, right: 2),
            child: Text(TimeOfDay.fromDateTime(t).format(context),
                style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: _commFgDim(c))),
          ),
      ]);
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (firstOfGroup)
        Padding(
          padding: const EdgeInsets.only(left: 50, bottom: 5),
          child: nameRow,
        ),
      Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
        if (lastOfGroup)
          _CommAvatar(name: name, seed: '${m['uid']}', size: 40)
        else
          const SizedBox(width: 40),
        const SizedBox(width: 10),
        Flexible(child: bubble),
      ]),
    ]);
  }

  /// A date pill is shown above the first message of each day.
  /// The list is reversed (index 0 = newest, at the bottom), so
  /// the visually-older neighbour is i+1 and the newer one i-1.
  Widget _item(List list, int i, ColorScheme c) {
    final m = list[i] as Map;
    final t = _time(m);
    final older = i + 1 < list.length ? list[i + 1] as Map : null;
    final newer = i > 0 ? list[i - 1] as Map : null;
    final olderTime = older == null ? null : _time(older);
    final newDay =
        t != null && (olderTime == null || !DateUtils.isSameDay(t, olderTime));
    final firstOfGroup = older == null || !_sameGroup(m, older);
    final lastOfGroup = newer == null || !_sameGroup(m, newer);
    return RepaintBoundary(
      // Keyed by message id: a new message shifts every index in the
      // reversed list, and unkeyed bubbles all rebuilt/re-imaged.
      key: ValueKey('m:${m['id'] ?? '$i-${m['ts']}-${m['uid']}'}'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (newDay)
          Center(
            child: Container(
              margin: const EdgeInsets.fromLTRB(0, 16, 0, 12),
              padding:
                  const EdgeInsets.symmetric(horizontal: 18, vertical: 7),
              decoration: BoxDecoration(
                color: _commFg(c).withValues(alpha: .08),
                border: Border.all(color: _commFg(c).withValues(alpha: .13)),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                  DateUtils.isSameDay(t, DateTime.now())
                      ? tr('Today')
                      : DateUtils.isSameDay(t,
                              DateTime.now().subtract(const Duration(days: 1)))
                          ? tr('Yesterday')
                          : MaterialLocalizations.of(context)
                              .formatMediumDate(t),
                  style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: _commFgDim(c))),
            ),
          )
        else if (firstOfGroup && older != null)
          // Generous gap between groups; within a group bubbles
          // sit 4px apart (2 + 2 below).
          const SizedBox(height: 14),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: _bubble(m, c,
              firstOfGroup: firstOfGroup,
              lastOfGroup: lastOfGroup,
              newest: i == 0),
        ),
      ]),
    );
  }

  /// Glass circle header/composer button (~48px, references).
  Widget _circle(IconData icon, String tip, VoidCallback onTap,
      {double size = 48, bool active = false}) {
    final c = Theme.of(context).colorScheme;
    final dark = c.brightness == Brightness.dark;
    return Tooltip(
      message: tip,
      child: InkWell(
        onTap: onTap,
        customBorder: const CircleBorder(),
        child: Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: active
                ? (_commMono(c)
                    ? _commFg(c).withValues(alpha: .16)
                    : c.primary.withValues(alpha: .22))
                : dark
                    ? Colors.white.withValues(alpha: .07)
                    : Colors.white.withValues(alpha: .55),
            border: Border.all(
                color: active && !_commMono(c)
                    ? c.primary.withValues(alpha: .55)
                    : _commFg(c).withValues(alpha: dark ? .16 : .10)),
          ),
          child: Icon(icon,
              size: size * .48,
              color: active && !_commMono(c) ? c.primary : _commFg(c)),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final dark = c.brightness == Brightness.dark;
    final mono = _commMono(c);
    final shown = _shown; // once per build, not once per row
    // Rebuild on language change: this tab can stay alive while
    // Settings switches en/bn/ja, and tr() reads language.value.
    return ValueListenableBuilder<String>(
      valueListenable: language,
      // Inherited tokens (selection/splash/tooltip/spinner/
      // snackbar) themed; colour scheme itself untouched so
      // mono/violet detection still reads the real primary.
      builder: (_, __, ___) => Theme(
        data: _commInheritedTheme(context),
        child: ScaffoldMessenger(
        key: _messenger,
        // Default text/icon ink neutral in mono: unstyled Text/Icon
        // would otherwise inherit the warm theme colours.
        child: DefaultTextStyle.merge(
          style: TextStyle(color: _commFg(c)),
          child: IconTheme.merge(
            data: IconThemeData(color: _commFg(c)),
            child: Stack(fit: StackFit.expand, children: [
          // Animated ambient glows behind everything, composer
          // included (full-screen page; shell hides the nav).
          const _CommAmbient(),
          Scaffold(
            backgroundColor: Colors.transparent,
            // Composer lives in bottomNavigationBar, not the body: a
            // floating SnackBar (e.g. the Firebase sign-in notice) then
            // sits ABOVE the composer instead of overlapping it, and the
            // bar rises with the keyboard.
            bottomNavigationBar: SafeArea(
              top: false,
              child: _composer(c),
            ),
            body: SafeArea(
              bottom: false,
              child: Column(children: [
                // Header, no pill container (references): title +
                // accent dot + subtitle left, glass circles and a
                // compact Sign in/out glass pill right. On narrow
                // phones the title/buttons step down a size so the
                // pill never squeezes the title out.
                LayoutBuilder(builder: (_, box) {
                  final narrow = box.maxWidth < 400;
                  final btn = narrow ? 44.0 : 48.0;
                  return Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                    child: Row(children: [
                      Expanded(
                        child: GestureDetector(
                          onTap: user == null ? null : _profile,
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(children: [
                                  Flexible(
                                    child: Text(tr('Community'),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                            fontSize: narrow ? 24 : 28,
                                            fontWeight: FontWeight.w700,
                                            letterSpacing: -.4,
                                            color: _commFg(c))),
                                  ),
                                  const SizedBox(width: 8),
                                  Container(
                                    width: 10,
                                    height: 10,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      // Theme colour (violet = purple,
                                      // mono = B/W), never sky-blue.
                                      color: _commAccent(c),
                                    ),
                                  ),
                                ]),
                                const SizedBox(height: 2),
                                Text(tr('Onair community'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                        fontSize: 14,
                                        color: _commFgDim(c))),
                              ]),
                        ),
                      ),
                      const SizedBox(width: 8),
                      _circle(
                          query == null
                              ? Icons.search
                              : Icons.search_off,
                          tr('Search'),
                          () => setState(() {
                                query = query == null ? '' : null;
                                _chatSearchCtl.clear();
                              }),
                          size: btn,
                          active: query != null),
                      const SizedBox(width: 8),
                      _circle(Icons.people_outline, tr('Members'),
                          _members,
                          size: btn),
                      const SizedBox(width: 8),
                      InkWell(
                        onTap: () =>
                            user == null ? _signIn() : _signOut(),
                        borderRadius: BorderRadius.circular(999),
                        child: Container(
                          height: btn,
                          padding: EdgeInsets.symmetric(
                              horizontal: narrow ? 13 : 17),
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: dark
                                ? Colors.white.withValues(alpha: .07)
                                : Colors.white.withValues(alpha: .55),
                            border: Border.all(
                                color: _commFg(c)
                                    .withValues(alpha: dark ? .16 : .10)),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                              tr(user == null ? 'Sign in' : 'Sign out'),
                              maxLines: 1,
                              style: TextStyle(
                                  fontSize: narrow ? 13.5 : 15,
                                  fontWeight: FontWeight.w600,
                                  color: _commFg(c))),
                        ),
                      ),
                    ]),
                  );
                }),
                Divider(
                    height: 1,
                    color: _commFg(c).withValues(alpha: dark ? .09 : .07)),
                if (user == null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 14, 16, 2),
                    child: Container(
                      padding: const EdgeInsets.all(18),
                      decoration: BoxDecoration(
                        color: dark
                            ? Colors.white.withValues(alpha: .07)
                            : Colors.white.withValues(alpha: .68),
                        border: Border.all(
                            color: _commFg(c)
                                .withValues(alpha: dark ? .14 : .08)),
                        borderRadius: BorderRadius.circular(24),
                      ),
                      child: Column(children: [
                        Text(tr('Onair Community'),
                            style: TextStyle(
                                fontSize: 19,
                                fontWeight: FontWeight.w700,
                                color: _commFg(c))),
                        const SizedBox(height: 7),
                        Text(
                            _noticeShown ??
                                tr('Sign in with Google to chat with other Onair users.'),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                fontSize: 14.5,
                                height: 1.4,
                                color: _commFgDim(c))),
                        if (fromCache) ...[
                          const SizedBox(height: 6),
                          Text(tr('Showing previously saved messages below.'),
                              style: TextStyle(
                                  fontSize: 12.5,
                                  color: _commFgDim(c))),
                        ],
                        const SizedBox(height: 14),
                        InkWell(
                          onTap: _signIn,
                          borderRadius: BorderRadius.circular(999),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 22, vertical: 13),
                            decoration: BoxDecoration(
                              gradient: _commAccentGradient(c),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Row(mainAxisSize: MainAxisSize.min, children: [
                              Icon(Icons.login,
                                  size: 19, color: _commOnGradient(c)),
                              const SizedBox(width: 9),
                              Text(tr('Continue with Google'),
                                  style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w700,
                                      color: _commOnGradient(c))),
                            ]),
                          ),
                        ),
                      ]),
                    ),
                  ),
                if (query != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: Container(
                      decoration: BoxDecoration(
                        color: dark
                            ? Colors.white.withValues(alpha: .08)
                            : Colors.white.withValues(alpha: .72),
                        border: Border.all(
                            color: _commFg(c)
                                .withValues(alpha: dark ? .15 : .09)),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: TextField(
                        controller: _chatSearchCtl,
                        autofocus: true,
                        cursorColor: _commAccent(c),
                        style: TextStyle(color: _commFg(c), fontSize: 16),
                        onChanged: (v) => setState(() => query = v),
                        decoration: InputDecoration(
                          hintText: tr('Search in chat'),
                          hintStyle: TextStyle(color: _commFgDim(c)),
                          filled: false,
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          prefixIcon: Icon(Icons.search,
                              size: 21, color: _commFgDim(c)),
                          contentPadding:
                              const EdgeInsets.symmetric(vertical: 15),
                          suffixIcon: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if ((query ?? '').isNotEmpty)
                                  IconButton(
                                    tooltip: tr('Close'),
                                    onPressed: () => setState(() {
                                      query = '';
                                      _chatSearchCtl.clear();
                                    }),
                                    icon: Icon(Icons.close,
                                        size: 19,
                                        color: _commFgDim(c)),
                                  ),
                                _CommVoiceMic(
                                    controller: _chatSearchCtl,
                                    mode: VoiceMode.search,
                                    size: 38,
                                    iconSize: 21,
                                    onSearch: (v) =>
                                        setState(() => query = v)),
                                const SizedBox(width: 6),
                              ]),
                        ),
                      ),
                    ),
                  ),
                if (pins.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 10),
                      decoration: BoxDecoration(
                        color: dark
                            ? Colors.white.withValues(alpha: .07)
                            : Colors.white.withValues(alpha: .68),
                        border: Border.all(
                            color: (mono ? _commFg(c) : c.primary)
                                .withValues(alpha: .30)),
                        borderRadius: BorderRadius.circular(18),
                      ),
                      child: Row(children: [
                        Icon(Icons.push_pin,
                            size: 16,
                            color: mono ? _commFg(c) : c.primary),
                        const SizedBox(width: 9),
                        Expanded(
                          child: Text(
                            pins
                                .whereType<Map>()
                                .map((e) => '${e['name']}: ${e['text']}')
                                .join('  ·  '),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 13, color: _commFg(c)),
                          ),
                        ),
                        if (pins.length > 1)
                          Text('${pins.length}',
                              style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                  color: mono ? _commFg(c) : c.primary)),
                      ]),
                    ),
                  ),
                if (_banned)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 11),
                      decoration: BoxDecoration(
                        color: _commAccent(c)
                            .withValues(alpha: dark ? .16 : .10),
                        border: Border.all(
                            color: _commAccent(c).withValues(alpha: .40)),
                        borderRadius: BorderRadius.circular(18),
                      ),
                      child: Row(children: [
                        Icon(Icons.block, size: 17, color: _commAccent(c)),
                        const SizedBox(width: 9),
                        Expanded(
                          child: Text(
                              tr('You cannot send messages right now. You may be blocked or timed out.'),
                              style: TextStyle(
                                  fontSize: 13, color: _commFg(c))),
                        ),
                      ]),
                    ),
                  ),
                Expanded(
                  child: shown.isEmpty
                      ? Center(
                          child: Column(mainAxisSize: MainAxisSize.min, children: [
                            Container(
                              width: 76,
                              height: 76,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: dark
                                    ? Colors.white.withValues(alpha: .07)
                                    : Colors.white.withValues(alpha: .65),
                                border: Border.all(
                                    color: _commFg(c).withValues(
                                        alpha: dark ? .14 : .08)),
                              ),
                              child: Icon(Icons.chat_bubble_outline_rounded,
                                  size: 32,
                                  color: mono
                                      ? _commFgDim(c)
                                      : c.primary),
                            ),
                            const SizedBox(height: 16),
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 32),
                              child: Text(
                                  tr((query ?? '').trim().isNotEmpty
                                      ? 'No messages found.'
                                      : 'No messages yet. Say hello!'),
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                      fontSize: 15.5,
                                      color: _commFgDim(c))),
                            ),
                          ]),
                        )
                      : ListView.builder(
                          addAutomaticKeepAlives: false,
                          reverse: true,
                          keyboardDismissBehavior:
                              ScrollViewKeyboardDismissBehavior.onDrag,
                          physics: const BouncingScrollPhysics(),
                          cacheExtent: 400,
                          padding:
                              const EdgeInsets.fromLTRB(14, 10, 14, 14),
                          itemCount: shown.length,
                          itemBuilder: (_, i) => _item(shown, i, c),
                        ),
                ),
              ]),
            ),
          ),
            ]),
          ),
        ),
        ),
      ),
    );
  }

  /// Floating glass pill composer (references): + circle,
  /// "Write a message...", voice mic, GIF box, gradient send.
  Widget _composer(ColorScheme c) {
    final dark = c.brightness == Brightness.dark;
    final mono = _commMono(c);
    final lite = gfxOf(context) == 'lite';
    final pill = Container(
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        color: dark
            ? _commBase(c, .09).withValues(alpha: .78)
            : Colors.white.withValues(alpha: .82),
        border: Border.all(
            color: _commFg(c).withValues(alpha: dark ? .16 : .09)),
        borderRadius: BorderRadius.circular(999),
        boxShadow: lite
            ? const []
            : [
                BoxShadow(
                    color: (mono ? Colors.black : c.primary)
                        .withValues(alpha: dark ? .30 : .16),
                    blurRadius: 24,
                    offset: const Offset(0, 8),
                    blurStyle: BlurStyle.outer),
              ],
      ),
      child: Row(children: [
        uploading
            ? Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: _commFg(c).withValues(alpha: .07),
                  border: Border.all(
                      color: _commFg(c).withValues(alpha: .14)),
                ),
                child: Center(
                  child: SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                          strokeWidth: 2.2,
                          color: mono ? _commFg(c) : c.primary)),
                ),
              )
            : _circle(Icons.add, tr('Send image'), _attach, size: 44),
        Expanded(
          child: TextField(
            controller: input,
            cursorColor: _commAccent(c),
            style: TextStyle(color: _commFg(c), fontSize: 16),
            textInputAction: TextInputAction.send,
            onSubmitted: (_) => _send(),
            decoration: InputDecoration(
              hintText: '${tr('Write a message')}...',
              hintStyle:
                  TextStyle(color: _commFgDim(c), fontSize: 16),
              filled: false,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            ),
          ),
        ),
        _CommVoiceMic(controller: input, size: 40, iconSize: 22),
        const SizedBox(width: 2),
        Tooltip(
          message: 'GIF',
          child: InkWell(
            onTap: () => _gifSheet('gif'),
            borderRadius: BorderRadius.circular(9),
            child: Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
              decoration: BoxDecoration(
                border: Border.all(
                    color: _commFg(c).withValues(alpha: .42), width: 1.4),
                borderRadius: BorderRadius.circular(9),
              ),
              child: Text('GIF',
                  style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                      letterSpacing: .4,
                      color: _commFg(c))),
            ),
          ),
        ),
        const SizedBox(width: 8),
        Tooltip(
          message: tr('Send'),
          child: InkWell(
            onTap: _send,
            customBorder: const CircleBorder(),
            child: Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: _commAccentGradient(c),
                boxShadow: lite
                    ? const []
                    : [
                        BoxShadow(
                            color: (mono
                                    ? Colors.black
                                    : _commViolet(c)
                                        ? const Color(0xFF7C3AED)
                                        : c.primary)
                                .withValues(alpha: dark ? .42 : .28),
                            blurRadius: 16,
                            offset: const Offset(0, 4),
                            blurStyle: BlurStyle.outer),
                      ],
              ),
              child: Icon(Icons.send_rounded,
                  size: 22, color: _commOnGradient(c)),
            ),
          ),
        ),
      ]),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
      // Counter is a chip ON the pill's top edge, not a row above
      // it: a row grew the composer into the music mini-player
      // floating above it (450+ chars overlapped the mini bar).
      child: Stack(clipBehavior: Clip.none, children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: lite
              ? pill
              : BackdropFilter(
                  filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                  child: pill,
                ),
        ),
        Positioned(
          top: -4,
          right: 22,
          child: ValueListenableBuilder<TextEditingValue>(
            valueListenable: input,
            builder: (_, v, __) => v.text.length <= 450
                ? const SizedBox.shrink()
                : Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: dark
                          ? _commBase(c, .14)
                          : Colors.white.withValues(alpha: .92),
                      border: Border.all(
                          color: _commFg(c)
                              .withValues(alpha: dark ? .22 : .14)),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text('${v.text.length}/500',
                        style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            // Over-limit follows the theme too
                            // (mono = B/W, never red).
                            color: v.text.length > 500
                                ? _commAccent(c)
                                : _commFgDim(c))),
                  ),
          ),
        ),
      ]),
    );
  }
}
