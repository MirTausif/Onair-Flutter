import 'dart:ui';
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

ThemeData onairTheme(Brightness b, String accent) {
  final dark = b == Brightness.dark;
  final tx = dark ? const Color(0xFFF3F1EA) : const Color(0xFF131313);
  final bg = dark ? const Color(0xFF080808) : const Color(0xFFF2F0EB);
  final ac = accents[accent]![dark ? 0 : 1];
  return ThemeData(
    useMaterial3: true,
    brightness: b,
    scaffoldBackgroundColor: bg,
    colorScheme: ColorScheme.fromSeed(seedColor: ac, brightness: b).copyWith(
      primary: ac,
      surface: bg,
      onSurface: tx,
      onSurfaceVariant: dark ? const Color(0xFFA29F97) : const Color(0xFF6B6860),
      outline: dark ? const Color(0x21FFFFFF) : const Color(0x1F000000),
    ),
  );
}

/// Liquid glass card. The light starts exactly where you touch.
class Glass extends StatefulWidget {
  const Glass({super.key, required this.child, this.onTap, this.radius = 24});
  final Widget child;
  final VoidCallback? onTap;
  final double radius;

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
    return GestureDetector(
      onTapDown: tappable ? _press : null,
      onTapUp: tappable ? (_) => _release() : null,
      onTapCancel: tappable ? _release : null,
      onTap: widget.onTap,
      child: AnimatedScale(
        scale: _down ? 0.97 : 1,
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOut,
        child: DecoratedBox(
          decoration: BoxDecoration(borderRadius: r, boxShadow: [
            BoxShadow(
                color: Colors.black.withValues(alpha: dark ? .45 : .10),
                blurRadius: 20,
                offset: const Offset(0, 10),
                blurStyle: BlurStyle.outer),
          ]),
          child: ClipRRect(
            borderRadius: r,
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: r,
                  border: Border.all(color: c.outline),
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      Colors.white.withValues(alpha: dark ? .12 : .75),
                      Colors.white.withValues(alpha: dark ? .04 : .45),
                    ],
                  ),
                ),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 220),
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    gradient: RadialGradient(center: _at, radius: 1.2, colors: [
                      c.primary.withValues(alpha: _down ? .28 : 0),
                      c.primary.withValues(alpha: 0),
                    ]),
                  ),
                  child: widget.child,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
