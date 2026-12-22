import 'ai.dart';
import 'youtube.dart';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'bridge.dart';
import 'community.dart';
import 'browser_home.dart';
import 'data.dart';
import 'icons.dart';
import 'search.dart';
import 'shows.dart';
import 'wrapped.dart';
import 'theme.dart';

/// Home screen.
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

  Future<void> _watch(
      BuildContext context, List<Channel> list, int i) async {
    if (!await playChannel(list, i) && context.mounted) {
      _later(context, 'ইন্টারনেট সংযোগ নেই');
    }
  }

  Future<void> _streamLink(BuildContext context) async {
    var text = '';
    final url = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Play a stream link'),
        content: TextField(
          autofocus: true,
          keyboardType: TextInputType.url,
          decoration: const InputDecoration(hintText: 'https://…'),
          onChanged: (v) => text = v.trim(),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d), child: const Text('Cancel')),
          TextButton(
              onPressed: () => Navigator.pop(d, text),
              child: const Text('Play')),
        ],
      ),
    );
    if (url == null || !context.mounted) return;
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      _later(context, 'সঠিক link দিন');
      return;
    }
    await _watch(
        context, [Channel('Direct stream', url, '', 'Direct', '')], 0);
  }

  Widget _cards(BuildContext context, List<Channel> list) => SizedBox(
        height: 120,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: list.length,
          separatorBuilder: (_, __) => const SizedBox(width: 10),
          itemBuilder: (context, i) => SizedBox(
            width: 170,
            child: Glass(
              onTap: () => _watch(context, list, i),
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  Text(list[i].name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                  Text(list[i].category,
                      maxLines: 1,
                      style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context)
                              .colorScheme
                              .onSurfaceVariant)),
                ],
              ),
            ),
          ),
        ),
      );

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
              ValueListenableBuilder(
                valueListenable: recent,
                builder: (context, r, _) => Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(r.isEmpty ? 'Start watching' : r.first.name,
                        maxLines: 4,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 26,
                            height: 1.2,
                            fontWeight: FontWeight.w800)),
                    const SizedBox(height: 18),
                    if (r.isNotEmpty) ...[
                      _Pill('▶  Continue watching',
                          primary: true, onTap: () => _watch(context, r, 0)),
                      const SizedBox(height: 10),
                    ],
                  ],
                ),
              ),
              _Pill('Import playlist', onTap: () => onOpenTab(5)),
              const SizedBox(height: 10),
              _Pill('Play a stream link',
                  onTap: () => _streamLink(context)),
            ],
          ),
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: () => Navigator.push(
              context, MaterialPageRoute(builder: (_) => const AiScreen())),
          icon: const Icon(Icons.auto_awesome),
          label: const Text('Onair AI'),
        ),
        Glass(
          onTap: () => Navigator.push(context,
              MaterialPageRoute(builder: (_) => const YouTubeScreen())),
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
        ValueListenableBuilder(
          valueListenable: recent,
          builder: (context, r, _) => r.isEmpty
              ? Glass(child: Text('Nothing watched yet.', style: muted))
              : _cards(context, r),
        ),
        const _Section('My TV Wrapped'),
        const _WrappedCard(),
        ValueListenableBuilder(
            valueListenable: favorites,
            builder: (_, f, __) => _Section('Favorites  ${f.length}')),
        ListenableBuilder(
          listenable: Listenable.merge([favorites, library]),
          builder: (context, _) {
            final list = [
              for (final ch in library.value?.channels ?? <Channel>[])
                if (favorites.value.contains(ch.url)) ch
            ];
            return list.isEmpty
                ? Glass(
                    child: Text(
                        'No favorites yet. Tap the star on any channel to add it here.',
                        style: muted.copyWith(fontSize: 16)))
                : _cards(context, list);
          },
        ),
        const SizedBox(height: 10),
        Wrap(spacing: 10, runSpacing: 10, children: [
          ValueListenableBuilder(
              valueListenable: favorites,
              builder: (_, f, __) => _Pill('Channels (${f.length})',
                  onTap: () => onOpenTab(1))),
          _Pill('My Shows',
              onTap: () => Navigator.push(context,
                  MaterialPageRoute<void>(builder: (_) => const ShowsScreen()))),
        ]),
      ],
    );
  }
}

/// This week's numbers, from the same data as the Wrapped screen.
class _WrappedCard extends StatefulWidget {
  const _WrappedCard();

  @override
  State<_WrappedCard> createState() => _WrappedCardState();
}

class _WrappedCardState extends State<_WrappedCard>
    with WidgetsBindingObserver {
  String time = '0 min', data = '0 KB', top = '—';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // Reload when the user comes back from the player.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _load();
  }

  Future<void> _load() async {
    try {
      final raw = await getPref('wrapped');
      final days = raw == null || raw.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(raw) as Map<String, dynamic>;
      final now = DateTime.now();
      final from = DateTime(now.year, now.month, now.day - 6)
          .toIso8601String()
          .substring(0, 10);
      final channels = <String, num>{};
      num secs = 0, bytes = 0;
      for (final d in days.entries) {
        if (d.key.compareTo(from) < 0) continue;
        for (final c in (d.value as Map).entries) {
          final v = c.value as List;
          secs += v[0] as num;
          bytes += v[1] as num;
          final name = c.key as String;
          channels[name] = (channels[name] ?? 0) + (v[0] as num);
        }
      }
      var best = '—';
      num most = -1;
      channels.forEach((name, s) {
        if (s > most) {
          best = name;
          most = s;
        }
      });
      if (!mounted) return;
      setState(() {
        time = secs < 3600
            ? '${secs ~/ 60} min'
            : '${secs ~/ 3600} h ${(secs % 3600) ~/ 60} min';
        data = bytes >= 1 << 30
            ? '${(bytes / (1 << 30)).toStringAsFixed(2)} GB'
            : bytes >= 1 << 20
                ? '${(bytes / (1 << 20)).toStringAsFixed(1)} MB'
                : '${bytes ~/ 1024} KB';
        top = best;
      });
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) => Glass(
        onTap: () async {
          await Navigator.push(context,
              MaterialPageRoute<void>(builder: (_) => const WrappedScreen()));
          _load();
        },
        padding: const EdgeInsets.all(16),
        child: Row(children: [
          _Stat(time, 'watched this week'),
          _Stat(data, 'data this week'),
          _Stat(top, 'top channel'),
        ]),
      );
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
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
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
