import 'dart:ui' show ImageFilter;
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

/// 'high', 'balanced' or 'lite'.
final graphics = ValueNotifier<String>('high');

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

/// Card look for every style except Liquid Glass.
BoxDecoration styleBox(BuildContext context, double radius) {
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
  BoxShadow sh(Color color, double x, double y, double blur,
          [double spread = 0]) =>
      BoxShadow(
          color: color,
          offset: Offset(x, y),
          blurRadius: blur,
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
          color: w(dark ? .07 : .55),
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
          gradient: grad(dark ? [w(.15), w(.06)] : [w(.84), w(.5)]),
          border: Border.all(color: w(dark ? .16 : .95)),
          boxShadow: [sh(k(dark ? .6 : .22), 0, 18, 30, -12)]);
  }
}

ThemeData onairTheme(Brightness b, String accent, String style) {
  final dark = b == Brightness.dark;
  final tx = dark ? const Color(0xFFF3F1EA) : const Color(0xFF131313);
  final bg = dark ? const Color(0xFF080808) : const Color(0xFFF2F0EB);
  final ac = accents[accent]![dark ? 0 : 1];
  final ink = tx.withValues(alpha: dark ? .07 : .05);
  final rim = tx.withValues(alpha: .18);
  final on = dark ? const Color(0xFF111111) : Colors.white;
  final solid = dark ? const Color(0xFF17171A) : const Color(0xFFFAF9F6);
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
    shape: const WidgetStatePropertyAll(pill),
    side: WidgetStatePropertyAll(BorderSide(color: edge, width: width)),
    elevation: WidgetStatePropertyAll(raised),
  );
  return ThemeData(
    useMaterial3: true,
    brightness: b,
    scaffoldBackgroundColor: bg,
    extensions: [StyleX(style, graphics.value)],
    colorScheme: scheme,
    dialogTheme: DialogThemeData(
        backgroundColor: solid,
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(radius),
            side: BorderSide(color: edge, width: width))),
    appBarTheme: AppBarTheme(
        backgroundColor: bg,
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
    outlinedButtonTheme: OutlinedButtonThemeData(style: button),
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
      contentPadding:
          const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      border: field(edge),
      enabledBorder: field(edge),
      focusedBorder: field(ac),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: solid,
      contentTextStyle: TextStyle(color: tx),
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radius.clamp(0, 22).toDouble()),
          side: BorderSide(color: edge, width: width)),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: solid,
      shape: RoundedRectangleBorder(
          borderRadius:
              BorderRadius.vertical(top: Radius.circular(radius)),
          side: BorderSide(color: edge, width: width)),
    ),
  );
}

/// Pill button that opens a menu from the bottom, like the old app.
class Pick<T> extends StatelessWidget {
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

  Future<void> _open(BuildContext context) async {
    final picked = await showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheet) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.all(14),
          children: [
            if (title.isNotEmpty)
              Padding(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                  child: Text(title)),
            for (final e in items.entries)
              ListTile(
                shape: const StadiumBorder(),
                selected: e.key == value,
                selectedTileColor: Theme.of(sheet)
                    .colorScheme
                    .onSurface
                    .withValues(alpha: .09),
                title: Text(e.value),
                trailing: e.key == value ? const Icon(Icons.check) : null,
                onTap: () => Navigator.pop(sheet, e.key),
              ),
          ],
        ),
      ),
    );
    if (picked != null && picked != value) onChanged(picked);
  }

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: OutlinedButton(
          onPressed: () => _open(context),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Text(items[value] ?? '$value'),
            const SizedBox(width: 6),
            const Icon(Icons.expand_more, size: 18),
          ]),
        ),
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
  });
  final Widget child;
  final VoidCallback? onTap;
  final double radius;
  final EdgeInsetsGeometry padding;

  @override
  State<Glass> createState() => _GlassState();
}

class _GlassState extends State<Glass> {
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
    final dark = c.brightness == Brightness.dark;
    final r = BorderRadius.circular(widget.radius);
    final tappable = widget.onTap != null;
    if (styleOf(context) != 'liquid') {
      return GestureDetector(
        onTapDown: tappable ? _press : null,
        onTapUp: tappable ? (_) => _release() : null,
        onTapCancel: tappable ? _release : null,
        onTap: widget.onTap,
        child: AnimatedScale(
          scale: _down ? 0.97 : 1,
          duration: const Duration(milliseconds: 140),
          child: _frost(
              Container(
                decoration: styleBox(context, widget.radius),
                padding: widget.padding,
                child: widget.child,
              ),
              BorderRadius.circular(
                  styleOf(context) == 'spat' ? 24 : widget.radius),
              dark,
              on: const ['glass', 'spat'].contains(styleOf(context))),
        ),
      );
    }
    return GestureDetector(
      onTapDown: tappable ? _press : null,
      onTapUp: tappable ? (_) => _release() : null,
      onTapCancel: tappable ? _release : null,
      onTap: widget.onTap,
      child: AnimatedScale(
        scale: _down ? 0.97 : 1,
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOut,
        child: _frost(CustomPaint(
          // Lite draws no rim or shine.
          foregroundPainter:
              gfxOf(context) == 'lite' ? null : GlassEdge(widget.radius),
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: r,
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Colors.white.withValues(alpha: dark ? .07 : .75),
                  Colors.white.withValues(alpha: dark ? .025 : .45),
                ],
              ),
            ),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 220),
              padding: widget.padding,
              decoration: BoxDecoration(
                borderRadius: r,
                gradient: RadialGradient(center: _at, radius: 1.2, colors: [
                  c.primary.withValues(alpha: _down ? .28 : 0),
                  c.primary.withValues(alpha: 0),
                ]),
              ),
              child: widget.child,
            ),
          ),
        ), r, dark),
      ),
    );
  }

  /// Real blur behind the card (High only, it costs the most).
  Widget _frost(Widget body, BorderRadius r, bool dark, {bool on = true}) {
    if (!on || gfxOf(context) != 'high') return body;
    return DecoratedBox(
      decoration: BoxDecoration(borderRadius: r, boxShadow: [
        BoxShadow(
            color: Colors.black.withValues(alpha: dark ? .45 : .18),
            blurRadius: 22,
            offset: const Offset(0, 10),
            blurStyle: BlurStyle.outer),
      ]),
      child: ClipRRect(
        borderRadius: r,
        child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16), child: body),
      ),
    );
  }
}

/// Bright rainbow-tinted rim and a soft diagonal shine, like the old app.
class GlassEdge extends CustomPainter {
  const GlassEdge(this.radius);
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final r = Radius.circular(radius);
    canvas.drawRRect(
        RRect.fromRectAndRadius(rect, r),
        Paint()
          ..shader = const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color(0x00FFFFFF),
              Color(0x00FFFFFF),
              Color(0x12FFFFFF),
              Color(0x00FFFFFF),
            ],
            stops: [0, .45, .58, .72],
          ).createShader(rect));
    canvas.drawRRect(
        RRect.fromRectAndRadius(rect.deflate(.7), r),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.3
          ..shader = const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0x99E8ECFF), Color(0x2E8A8F99), Color(0x665E86B8)],
          ).createShader(rect));
    canvas.drawRRect(
        RRect.fromRectAndRadius(rect.deflate(1.6), r),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1
          ..shader = const LinearGradient(
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
            colors: [Color(0x3362DCD3), Color(0x00000000), Color(0x44B79BFF)],
          ).createShader(rect));
  }

  @override
  bool shouldRepaint(GlassEdge old) => old.radius != radius;
}
