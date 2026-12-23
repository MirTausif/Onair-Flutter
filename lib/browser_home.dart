import 'dart:convert';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart';
import 'theme.dart';
import 'youtube.dart';

const _ch = MethodChannel('onair');
// Screenshot 47-50 shortcuts. YouTube opens the native screen, not web.
const _fixed = [
  ['DuckDuckGo', 'https://duckduckgo.com'],
  ['MovieLinkBD', 'https://movielinkbd.cx/'],
  ['YouTube', 'onair://youtube'],
  ['Internet Archive', 'https://archive.org'],
  ['Wikipedia', 'https://wikipedia.org'],
];

String _toUrl(String t) {
  if (t.startsWith('http://') || t.startsWith('https://')) return t;
  // Bare domain only when it looks like one: a Bengali/Japanese
  // query containing '.' became https://<query>, a dead host,
  // instead of a search.
  if (RegExp(r'^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+([/?#]\S*)?$')
      .hasMatch(t)) {
    return 'https://$t';
  }
  return 'https://www.google.com/search?q=${Uri.encodeQueryComponent(t)}';
}

class BrowserHome extends StatefulWidget {
  const BrowserHome({super.key, this.onSettings});
  final VoidCallback? onSettings;
  @override
  State<BrowserHome> createState() => _BrowserHomeState();
}

class _BrowserHomeState extends State<BrowserHome> {
  List<List<String>> mine = [];
  final top = TextEditingController(), smart = TextEditingController();

  @override
  void initState() {
    super.initState();
    _ch.invokeMethod<String>('get', {'key': 'links'}).then((s) {
      if (s == null || !mounted) return;
      try {
        setState(() => mine = [
              for (final l in jsonDecode(s) as List)
                if (l is List && l.length >= 2)
                  ['${l[0]}', '${l[1]}']
            ]);
      } catch (e) {
        debugPrint('Shortcuts load failed: $e');
      }
    }).catchError((Object e) => debugPrint('Shortcuts failed: $e'));
  }

  @override
  void dispose() {
    top.dispose();
    smart.dispose();
    super.dispose();
  }

  void _go(String text) {
    if (text.trim().isNotEmpty) browse(_toUrl(text.trim()));
  }

  void _open(String url) {
    if (url == 'onair://youtube') {
      pushOnce(context,
          MaterialPageRoute(builder: (_) => const YouTubeScreen()));
    } else {
      browse(url);
    }
  }

  void _save(List<List<String>> next) {
    setState(() => mine = next);
    _ch
        .invokeMethod('set', {'key': 'links', 'value': jsonEncode(next)})
        .catchError((Object e) => debugPrint('Shortcut save failed: $e'));
  }

  Future<void> _add(BuildContext context) async {
    var text = '';
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Add shortcut'),
        content: TextField(
            autofocus: true,
            keyboardType: TextInputType.url,
            onChanged: (v) => text = v,
            decoration: const InputDecoration(hintText: 'example.com')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(d, true), child: const Text('Add')),
        ],
      ),
    );
    if (ok != true || !mounted || !text.contains('.')) return;
    final url = _toUrl(text.trim());
    final host = Uri.tryParse(url)?.host ?? '';
    if (host.isNotEmpty) _save([...mine, [host.replaceFirst('www.', ''), url]]);
  }

  Widget _field(TextEditingController c, String hint) => Glass(
        radius: 30,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: TextField(
          controller: c,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.go,
          onSubmitted: _go,
          decoration: InputDecoration(
              hintText: hint,
              icon: const Icon(Icons.search, size: 20),
              border: InputBorder.none),
        ),
      );

  /// Real site icon; the first letter is shown if it cannot be loaded.
  Widget _favicon(String name, String url) {
    final letter = Text(name.isEmpty ? '?' : name[0].toUpperCase(),
        style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800));
    final host = Uri.tryParse(url)?.host ?? '';
    if (host.isEmpty) return letter;
    return ClipOval(
      child: Image.network(
          'https://www.google.com/s2/favicons?sz=64&domain=$host',
          width: 28,
          height: 28,
          cacheWidth: 96,
          errorBuilder: (_, __, ___) => letter),
    );
  }

  Widget _round(Widget child, VoidCallback onTap, String label) => Semantics(
        button: true,
        label: label,
        onTap: onTap,
        child: Glass(
            radius: 30,
            padding: const EdgeInsets.all(12),
            onTap: onTap,
            child: child),
      );

  Widget _rail(IconData icon, String label, VoidCallback onTap) => Column(children: [
        _round(Icon(icon), onTap, label),
        const SizedBox(height: 4),
        Text(label, style: const TextStyle(fontSize: 11)),
      ]);

  Widget _link(String name, Widget icon, VoidCallback onTap, [VoidCallback? onLong]) =>
      GestureDetector(
        onLongPress: onLong,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          _round(SizedBox(width: 28, height: 28, child: Center(child: icon)), onTap, name),
          const SizedBox(height: 6),
          Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12)),
        ]),
      );

  // Built once: onairTheme() allocates a full ThemeData and was
  // rebuilt on every setState (shortcut load/add/remove).
  static ThemeData? _themeCache;
  static String _themeGfx = '';
  static ThemeData get _theme {
    if (_themeCache == null || _themeGfx != graphics.value) {
      _themeGfx = graphics.value;
      _themeCache = onairTheme(Brightness.dark, 'mono', 'liquid');
    }
    return _themeCache!;
  }

  @override
  Widget build(BuildContext context) => Theme(
        data: _theme,
        child: Builder(builder: (context) {
          final all = [..._fixed, ...mine];
          return Scaffold(
            backgroundColor: const Color(0xFF080808),
            // Starfield in its own raster layer: as a CustomPaint
            // background of the scrolling list it repainted
            // (40 circles + 3 blurred streaks) on every scroll frame.
            body: Stack(children: [
              const Positioned.fill(
                  child: RepaintBoundary(
                      child: CustomPaint(painter: _Space()))),
              Positioned.fill(
                  child: SafeArea(
                child: ListView(padding: const EdgeInsets.all(16), children: [
                  Row(children: [
                    _round(const Icon(Icons.close), () => Navigator.pop(context), 'Close'),
                    const SizedBox(width: 8),
                    Expanded(child: _field(top, 'Search or enter address')),
                  ]),
                  const SizedBox(height: 26),
                  const Text('BrowsOn', style: TextStyle(fontSize: 40, fontWeight: FontWeight.w800)),
                  const Text('Browse. Discover. Play.',
                      style: TextStyle(letterSpacing: 1.5, color: Colors.white54)),
                  Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    Expanded(
                      child: Column(children: [
                        SizedBox(height: 220, width: double.infinity, child: CustomPaint(painter: _Orb())),
                        _field(smart, 'Smart search'),
                      ]),
                    ),
                    const SizedBox(width: 12),
                    Glass(
                      radius: 40,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 18),
                      child: Column(children: [
                        _rail(Icons.visibility_off, 'Undercover',
                            () => browse('https://duckduckgo.com',
                                undercover: true)),
                        const SizedBox(height: 20),
                        _rail(Icons.speed, 'Speed test', () => browse('https://fast.com')),
                        const SizedBox(height: 20),
                        _rail(Icons.settings, 'Settings', () {
                          // Was a dead pop to Home; go to Settings tab.
                          Navigator.pop(context);
                          widget.onSettings?.call();
                        }),
                        const SizedBox(height: 20),
                        _rail(Icons.download, 'Downloads', () => _ch.invokeMethod('downloads').catchError(
                            (Object e) => debugPrint('Downloads: $e'))),
                      ]),
                    ),
                  ]),
                  const SizedBox(height: 16),
                  Glass(
                    radius: 34,
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: GridView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      gridDelegate:
                          SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: gridCols(context, target: 115),
                        childAspectRatio: 1.15,
                      ),
                      itemCount: all.length + 1,
                      itemBuilder: (_, i) {
                        if (i == all.length) {
                          return _link(
                              'Add', const Icon(Icons.add), () => _add(context));
                        }
                        final l = all[i];
                        return _link(
                            l[0],
                            _favicon(l[0], l[1]),
                            () => _open(l[1]),
                            mine.contains(l)
                                ? () => _save([...mine]..remove(l))
                                : null);
                      },
                    ),
                  ),
                ]),
              )),
            ]),
          );
        }),
      );
}

/// Stars and soft light streaks behind the page.
class _Space extends CustomPainter {
  const _Space();
  @override
  void paint(Canvas canvas, Size s) {
    final r = Random(7);
    final dot = Paint()..color = Colors.white38;
    for (var i = 0; i < 40; i++) {
      canvas.drawCircle(Offset(r.nextDouble() * s.width, r.nextDouble() * s.height), 1.2, dot);
    }
    final streak = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 14
      ..color = Colors.white12
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 10);
    for (final y in [.38, .72, .86]) {
      canvas.drawPath(
          Path()
            ..moveTo(0, s.height * y)
            ..quadraticBezierTo(s.width * .5, s.height * (y + .02), s.width, s.height * (y - .1)),
          streak);
    }
  }

  @override
  bool shouldRepaint(_Space old) => false;
}

class _Orb extends CustomPainter {
  @override
  void paint(Canvas canvas, Size s) {
    final c = s.center(Offset.zero);
    const R = 74.0;
    canvas.drawCircle(
        c,
        R,
        Paint()
          ..shader = const RadialGradient(colors: [Color(0x66FFFFFF), Color(0x18FFFFFF), Color(0x55FFFFFF)])
              .createShader(Rect.fromCircle(center: c, radius: R)));
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..color = Colors.white70;
    canvas.drawCircle(c, R, line..strokeWidth = 1.5);
    canvas.drawCircle(c, 28, line..strokeWidth = 12);
    canvas.drawOval(
        Rect.fromCenter(center: c.translate(-4, -30), width: 46, height: 28),
        Paint()..color = Colors.white30);
    canvas.save();
    canvas.translate(c.dx, c.dy);
    canvas.rotate(-.4);
    canvas.drawOval(Rect.fromCenter(center: Offset.zero, width: R * 3.2, height: R * .9), line..strokeWidth = 2);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_Orb old) => false;
}
