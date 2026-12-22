import 'package:flutter/material.dart';
import 'bridge.dart';
import 'community.dart';
import 'browser_home.dart';
import 'data.dart';
import 'icons.dart';
import 'search.dart';
import 'theme.dart';

/// Home screen. Playlist, history and favorites are empty until data loading
/// (Part 6) is built, so only real empty states are shown.
class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key, required this.onOpenTab});
  final ValueChanged<int> onOpenTab;

  void _later(BuildContext context, String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(text),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 2),
      ));
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final p = MediaQuery.paddingOf(context);
    final muted = TextStyle(color: c.onSurfaceVariant, fontSize: 14);
    return ListView(
      padding: EdgeInsets.fromLTRB(14, p.top + 14, 14, p.bottom + 16),
      children: [
        Row(children: [
          Semantics(
            label: 'Onair',
            child: CustomPaint(
                size: const Size(114, 32), painter: _Brand(c.onSurface)),
          ),
          const Spacer(),
          IconButton(
              tooltip: 'Search',
              icon: const Icon(Icons.search),
              onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const SearchScreen()))),
          const SizedBox(width: 6),
          _RoundButton(globeIcon(),
              label: 'Web',
              onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const BrowserHome()))),
          const SizedBox(width: 10),
          _RoundButton(chatIcon(),
              label: 'Community chat',
              onTap: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => const CommunityScreen()))),
        ]),
        const SizedBox(height: 20),
        Glass(
          radius: 26,
          padding: const EdgeInsets.all(22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ListenableBuilder(
                listenable: Listenable.merge([library, libraryError]),
                builder: (_, __) {
                  if (libraryError.value) {
                    return GestureDetector(
                      onTap: loadLibrary,
                      child: Text('Playlist load failed. Tap to retry.',
                          style: muted),
                    );
                  }
                  final n = library.value?.channels.length;
                  return Text(
                      n == null
                          ? 'Loading playlist…'
                          : 'Onair Playlist: $n channels',
                      style: muted);
                },
              ),
              const SizedBox(height: 8),
              const Text('Start watching',
                  style: TextStyle(
                      fontSize: 26, height: 1.2, fontWeight: FontWeight.w800)),
              const SizedBox(height: 18),
              _Pill('Import playlist',
                  primary: true,
                  onTap: () => onOpenTab(5)),
              const SizedBox(height: 10),
              _Pill('Play a stream link',
                  onTap: () => _later(context, 'Player আসবে Part 9-এ')),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Glass(
          onTap: () => browse('https://m.youtube.com'),
          padding: const EdgeInsets.all(16),
          child: Row(children: [
            const _YouTubeLogo(),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('YouTube',
                      style: TextStyle(
                          fontSize: 17, fontWeight: FontWeight.w700)),
                  Text('Watch, search & subscribe',
                      style: muted.copyWith(fontSize: 12.5)),
                ],
              ),
            ),
            Text('›', style: TextStyle(fontSize: 26, color: c.onSurface)),
          ]),
        ),
        const _Section('Recently watched'),
        Glass(child: Text('Nothing watched yet.', style: muted)),
        const _Section('My TV Wrapped'),
        Glass(
          onTap: () => _later(context, 'Wrapped আসবে Part 18-এ'),
          padding: const EdgeInsets.all(16),
          child: const Row(children: [
            _Stat('0 min', 'watched this week'),
            _Stat('0 KB', 'data this week'),
            _Stat('—', 'top channel'),
          ]),
        ),
        ValueListenableBuilder(
            valueListenable: favorites,
            builder: (_, f, __) => _Section('Favorites  ${f.length}')),
        Glass(
          child: Text('Live TV-তে ★ চেপে favorite যোগ করুন।',
              style: muted.copyWith(fontSize: 16)),
        ),
        const SizedBox(height: 10),
        Wrap(spacing: 10, runSpacing: 10, children: [
          ValueListenableBuilder(
              valueListenable: favorites,
              builder: (_, f, __) => _Pill('Channels (${f.length})',
                  onTap: () => onOpenTab(1))),
          _Pill('My Shows (0)',
              onTap: () => _later(context, 'My Shows আসবে Part 17-এ')),
        ]),
      ],
    );
  }
}

class _Section extends StatelessWidget {
  const _Section(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 26, bottom: 12),
        child: Text(text,
            style: TextStyle(
                fontSize: 15,
                letterSpacing: 1,
                fontWeight: FontWeight.w700,
                color: Theme.of(context).colorScheme.onSurfaceVariant)),
      );
}

class _Stat extends StatelessWidget {
  const _Stat(this.value, this.label);
  final String value;
  final String label;

  @override
  Widget build(BuildContext context) => Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(value,
                style:
                    const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
            Text(label,
                style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant)),
          ],
        ),
      );
}

/// Pill button: solid when primary, glass otherwise.
class _Pill extends StatefulWidget {
  const _Pill(this.text, {required this.onTap, this.primary = false});
  final String text;
  final VoidCallback onTap;
  final bool primary;

  @override
  State<_Pill> createState() => _PillState();
}

class _PillState extends State<_Pill> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    if (!widget.primary) {
      return Glass(
        onTap: widget.onTap,
        radius: 24,
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
        child: Text(widget.text, style: const TextStyle(fontSize: 16)),
      );
    }
    final c = Theme.of(context).colorScheme;
    final ink = c.primary.computeLuminance() > .35
        ? const Color(0xFF111111)
        : Colors.white;
    return GestureDetector(
      onTapDown: (_) => setState(() => _down = true),
      onTapUp: (_) => setState(() => _down = false),
      onTapCancel: () => setState(() => _down = false),
      onTap: widget.onTap,
      child: AnimatedScale(
        scale: _down ? .96 : 1,
        duration: const Duration(milliseconds: 120),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 13),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(26),
            border: Border.all(color: Colors.white70, width: 1.2),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [c.primary, Color.lerp(c.primary, Colors.black, .17)!],
            ),
          ),
          child: Text(widget.text,
              style: TextStyle(
                  color: ink, fontSize: 16, fontWeight: FontWeight.w700)),
        ),
      ),
    );
  }
}

class _RoundButton extends StatelessWidget {
  const _RoundButton(this.icon, {required this.label, required this.onTap});
  final Path icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: label,
        child: Glass(
          onTap: onTap,
          radius: 22,
          padding: const EdgeInsets.all(10.5),
          child:
              NavIcon(icon, color: Theme.of(context).colorScheme.onSurface),
        ),
      );
}

class _YouTubeLogo extends StatelessWidget {
  const _YouTubeLogo();

  @override
  Widget build(BuildContext context) => Container(
        width: 44,
        height: 32,
        decoration: BoxDecoration(
          color: const Color(0xFFFF0033),
          borderRadius: BorderRadius.circular(9),
        ),
        child: const Icon(Icons.play_arrow_rounded,
            color: Colors.white, size: 24),
      );
}

final _brand = brandPath();

class _Brand extends CustomPainter {
  const _Brand(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 464.1);
    canvas.drawPath(_brand, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_Brand old) => old.color != color;
}
