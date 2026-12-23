import 'dart:async';
import 'dart:convert';
import 'dart:io';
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

class _BrowserHomeState extends State<BrowserHome>
    with WidgetsBindingObserver {
  List<List<String>> mine = [];
  // Fixed shortcuts the user removed (old hidden list "qh").
  List<String> hidden = [];
  final bottom = TextEditingController(), smart = TextEditingController();
  // Adblocker ON by default (old BrowsOn); dark/desktop off.
  bool ads = true, dark = false, desktop = false;
  // Toggles tapped before the async pref load returns must not
  // be overwritten by that load.
  final _touched = <String>{};
  String findQuery = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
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
    _ch.invokeMethod<String>('get', {'key': 'linksHidden'}).then((s) {
      if (s == null || !mounted) return;
      try {
        setState(() => hidden = [
              for (final l in jsonDecode(s) as List) '$l'
            ]);
      } catch (e) {
        debugPrint('Hidden shortcuts load failed: $e');
      }
    }).catchError((Object e) => debugPrint('Hidden shortcuts: $e'));
    _loadToggles();
  }

  // Coming back from a BrowsOn tab: its menu may have flipped
  // Block ads / Dark / Desktop, so re-read instead of showing the
  // stale switch state.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _touched.clear();
      _loadToggles();
    }
  }

  void _loadToggles() {
    for (final k in ['browserAds', 'browserDark', 'browserDesktop']) {
      _ch.invokeMethod<String>('get', {'key': k}).then((v) {
        if (!mounted || _touched.contains(k)) return;
        if (v == null) {
          // First run: persist the adblocker default ON (Ruposh:
          // always on unless the user turns it off; the native
          // browser also defaults ON, this keeps both in step).
          if (k == 'browserAds') _setPref(k, true);
          return;
        }
        setState(() {
          if (k == 'browserAds') ads = v == '1';
          if (k == 'browserDark') dark = v == '1';
          if (k == 'browserDesktop') desktop = v == '1';
        });
      }).catchError((Object e) => debugPrint('Browser pref: $e'));
    }
  }

  void _setPref(String key, bool v) {
    _touched.add(key);
    _ch.invokeMethod('set', {'key': key, 'value': v ? '1' : '0'})
        .catchError((Object e) => debugPrint('Browser pref save: $e'));
  }

  void _snack(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
          content: Text(text),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 2)));
  }

  void _menu() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF141414),
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28))),
      builder: (sheet) => StatefulBuilder(
        builder: (sheet, setSheet) {
          Widget row(IconData icon, String label, VoidCallback onTap,
                  [Widget? trailing]) =>
              ListTile(
                leading: Icon(icon, color: Colors.white),
                title: Text(label,
                    style: const TextStyle(color: Colors.white)),
                trailing: trailing,
                onTap: onTap,
              );
          Widget toggle(IconData icon, String label, bool value,
                  ValueChanged<bool> onChanged) =>
              row(icon, label, () => onChanged(!value),
                  Switch(value: value, onChanged: onChanged));
          return SafeArea(
            child: SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const SizedBox(height: 10),
                Container(
                    width: 44,
                    height: 5,
                    decoration: BoxDecoration(
                        color: Colors.white24,
                        borderRadius: BorderRadius.circular(3))),
                row(Icons.visibility_off, 'New Undercover tab', () {
                  Navigator.pop(sheet);
                  browse('https://duckduckgo.com', undercover: true);
                }),
                row(Icons.star_border, 'Bookmarks', () {
                  Navigator.pop(sheet);
                  _savedList('browserBookmarks', 'Bookmarks',
                      'browserBmSync');
                }),
                row(Icons.history, 'History', () {
                  Navigator.pop(sheet);
                  _savedList('browserHistory', 'History',
                      'browserHistSync');
                }),
                row(Icons.download, 'Downloads', () {
                  Navigator.pop(sheet);
                  _ch.invokeMethod('downloads').catchError(
                      (Object e) => debugPrint('Downloads: $e'));
                }),
                row(Icons.search, 'Find in page', () async {
                  Navigator.pop(sheet);
                  await _findInPage();
                }),
                toggle(Icons.block, 'Block ads', ads, (v) {
                  setState(() => ads = v);
                  setSheet(() {});
                  _setPref('browserAds', v);
                }),
                toggle(Icons.dark_mode, 'Dark mode for websites', dark, (v) {
                  setState(() => dark = v);
                  setSheet(() {});
                  _setPref('browserDark', v);
                }),
                toggle(Icons.desktop_windows, 'Desktop site', desktop,
                    (v) {
                  setState(() => desktop = v);
                  setSheet(() {});
                  _setPref('browserDesktop', v);
                }),
                row(Icons.link, 'Copy page link', () async {
                  Navigator.pop(sheet);
                  final text = bottom.text.trim();
                  if (text.isEmpty) {
                    _snack('Type an address first, then copy it');
                    return;
                  }
                  await Clipboard.setData(
                      ClipboardData(text: _toUrl(text)));
                  if (mounted) _snack('Link copied');
                }),
                row(Icons.delete_outline,
                    'Clear history and cookies', () {
                  Navigator.pop(sheet);
                  _clearData();
                }),
                const SizedBox(height: 10),
              ]),
            ),
          );
        },
      ),
    );
  }

  /// Bookmarks / History mirrored by BrowserActivity into "onair"
  /// prefs (the only prefs Dart can reach). Tap opens the page;
  /// the bin removes one row and flags the native list to sync
  /// on next browser open, so a removed row cannot come back.
  Future<void> _savedList(
      String key, String title, String syncKey) async {
    String? raw;
    try {
      raw = await _ch.invokeMethod<String>('get', {'key': key});
    } catch (e) {
      debugPrint('$title load: $e');
    }
    if (!mounted) return;
    var items = <List<String>>[];
    try {
      items = [
        for (final l in jsonDecode(raw ?? '[]') as List)
          if (l is Map)
            ['${l['t'] ?? ''}', '${l['u'] ?? ''}']
      ].where((l) => l[1].startsWith('http')).toList();
    } catch (e) {
      debugPrint('$title parse: $e');
    }
    if (items.isEmpty) {
      _snack('$title is empty');
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF141414),
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28))),
      builder: (sheet) => StatefulBuilder(
        builder: (sheet, setSheet) => SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const SizedBox(height: 10),
            ListTile(
              title: Text(title,
                  style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w800)),
              trailing: TextButton(
                onPressed: () {
                  items = [];
                  _writeSaved(key, syncKey, items);
                  Navigator.pop(sheet);
                  _snack('$title cleared');
                },
                child: const Text('Clear all'),
              ),
            ),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: items.length,
                itemBuilder: (_, i) {
                  final l = items[i];
                  return ListTile(
                    leading: _favicon(
                        l[0].isEmpty
                            ? (Uri.tryParse(l[1])?.host ?? l[1])
                            : l[0],
                        l[1]),
                    title: Text(l[0].isEmpty ? l[1] : l[0],
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white)),
                    subtitle: Text(l[1],
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style:
                            const TextStyle(color: Colors.white54)),
                    trailing: IconButton(
                      icon: const Icon(Icons.delete_outline,
                          color: Colors.white54),
                      tooltip: 'Remove',
                      onPressed: () {
                        items.removeAt(i);
                        _writeSaved(key, syncKey, items);
                        setSheet(() {});
                        if (items.isEmpty) Navigator.pop(sheet);
                      },
                    ),
                    onTap: () {
                      Navigator.pop(sheet);
                      browse(l[1]);
                    },
                  );
                },
              ),
            ),
            const SizedBox(height: 10),
          ]),
        ),
      ),
    );
  }

  void _writeSaved(
      String key, String syncKey, List<List<String>> items) {
    _ch.invokeMethod('set', {
      'key': key,
      'value': jsonEncode([
        for (final l in items) {'t': l[0], 'u': l[1]}
      ])
    }).catchError((Object e) => debugPrint('Saved write: $e'));
    _ch.invokeMethod('set', {'key': syncKey, 'value': '1'})
        .catchError((Object e) => debugPrint('Saved sync: $e'));
  }

  /// Old clearData from the home menu: history goes now, cookies
  /// + site storage are wiped by BrowserActivity before its next
  /// page load (Dart cannot reach them) — said plainly, not faked.
  Future<void> _clearData() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Clear history and cookies?'),
        content: const Text(
            'You will be signed out of websites inside the app.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: const Text('Cancel')),
          TextButton(
              onPressed: () => Navigator.pop(d, true),
              child: const Text('Clear')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    _writeSaved('browserHistory', 'browserHistSync', []);
    _ch.invokeMethod(
            'set', {'key': 'browserClearPending', 'value': '1'})
        .catchError((Object e) => debugPrint('Clear flag: $e'));
    _snack(
        'History cleared — cookies clear when the browser next opens');
  }

  Future<void> _findInPage() async {
    var text = findQuery;
    final ctl = TextEditingController(text: text);
    final q = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Find in page'),
        content: TextField(
          autofocus: true,
          controller: ctl,
          onChanged: (v) => text = v,
          onSubmitted: (v) => Navigator.pop(d, v),
          decoration: const InputDecoration(hintText: 'Find shortcut…'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, ''),
              child: const Text('Clear')),
          TextButton(
              onPressed: () => Navigator.pop(d, text),
              child: const Text('Find')),
        ],
      ),
    );
    // Exit animation rebuilds the field; dispose after it.
    Future<void>.delayed(const Duration(milliseconds: 400), ctl.dispose);
    if (q == null || !mounted) return;
    setState(() => findQuery = q.trim().toLowerCase());
    if (findQuery.isNotEmpty) _snack('Showing matches for "$q"');
  }

  void _tabs() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF141414),
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28))),
      builder: (sheet) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const SizedBox(height: 10),
          const ListTile(
            leading: Icon(Icons.tab, color: Colors.white),
            title: Text('1 tab · BrowsOn home',
                style: TextStyle(color: Colors.white)),
          ),
          ListTile(
            leading: const Icon(Icons.add, color: Colors.white),
            title: const Text('New tab',
                style: TextStyle(color: Colors.white)),
            onTap: () {
              Navigator.pop(sheet);
              setState(() {
                bottom.clear();
                smart.clear();
                findQuery = '';
              });
            },
          ),
          ListTile(
            leading:
                const Icon(Icons.visibility_off, color: Colors.white),
            title: const Text('New undercover tab',
                style: TextStyle(color: Colors.white)),
            onTap: () {
              Navigator.pop(sheet);
              browse('https://duckduckgo.com', undercover: true);
            },
          ),
          const SizedBox(height: 10),
        ]),
      ),
    );
  }

  void _speedTest() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF141414),
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28))),
      builder: (_) => const _SpeedTest(),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    bottom.dispose();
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
    var name = '';
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Add shortcut'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
              autofocus: true,
              keyboardType: TextInputType.url,
              onChanged: (v) => text = v,
              decoration:
                  const InputDecoration(hintText: 'example.com')),
          TextField(
              textCapitalization: TextCapitalization.words,
              onChanged: (v) => name = v,
              decoration: const InputDecoration(
                  hintText: 'Name (optional)')),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(d, true), child: const Text('Add')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    if (!text.contains('.')) {
      // Silent return read as a dead Add button.
      _snack('Enter a valid website address');
      return;
    }
    final url = _toUrl(text.trim());
    final host = Uri.tryParse(url)?.host ?? '';
    if (host.isEmpty) {
      _snack('Enter a valid website address');
      return;
    }
    if (mine.any((l) => l[1] == url) ||
        _fixed.any((l) => l[1] == url)) {
      _snack('Already added');
      return;
    }
    _save([
      ...mine,
      [
        name.trim().isEmpty
            ? host.replaceFirst('www.', '')
            : name.trim(),
        url
      ]
    ]);
  }

  Widget _field(TextEditingController c, String hint,
          {bool mic = false}) =>
      Glass(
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
              // Voice search (old mic): BrowserActivity opens the
              // phone's speech screen and searches what was said.
              suffixIcon: mic
                  ? IconButton(
                      icon: const Icon(Icons.mic, size: 20),
                      tooltip: 'Voice search',
                      onPressed: () => browse('onair://voice'),
                    )
                  : null,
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
          final all = [
            for (final l in [
              for (final f in _fixed)
                if (!hidden.contains(f[1])) f,
              ...mine
            ])
              if (findQuery.isEmpty ||
                  l[0].toLowerCase().contains(findQuery))
                l
          ];
          return Scaffold(
            backgroundColor: const Color(0xFF080808),
            // Starfield in its own raster layer: as a CustomPaint
            // background of the scrolling list it repainted
            // (40 circles + 3 blurred streaks) on every scroll frame.
            bottomNavigationBar: SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                child: Row(children: [
                  _round(const Icon(Icons.arrow_back),
                      () => Navigator.pop(context), 'Back'),
                  const SizedBox(width: 8),
                  _round(
                      const Stack(clipBehavior: Clip.none, children: [
                        Icon(Icons.tab),
                        Positioned(
                          right: -6,
                          top: -6,
                          child: Text('1',
                              style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w800)),
                        ),
                      ]),
                      _tabs,
                      'Tabs'),
                  const SizedBox(width: 8),
                  Expanded(
                      child: _field(bottom, 'Search or enter address')),
                  const SizedBox(width: 8),
                  _round(const Icon(Icons.more_vert), _menu, 'Menu'),
                ]),
              ),
            ),
            body: Stack(children: [
              const Positioned.fill(
                  child: RepaintBoundary(
                      child: CustomPaint(painter: _Space()))),
              Positioned.fill(
                  child: SafeArea(
                child: ListView(padding: const EdgeInsets.all(16), children: [
                  Row(children: [
                    _round(const Icon(Icons.close), () => Navigator.pop(context), 'Close'),
                    const Spacer(),
                    // New tab pill: fresh BrowsOn home (fields and
                    // find cleared), like the old new-tab button.
                    _round(const Icon(Icons.add), () {
                      setState(() {
                        bottom.clear();
                        smart.clear();
                        findQuery = '';
                      });
                      _snack('New tab');
                    }, 'New tab'),
                  ]),
                  const SizedBox(height: 26),
                  const Text('Onair',
                      style: TextStyle(
                          fontSize: 13,
                          letterSpacing: 4,
                          color: Colors.white54,
                          fontWeight: FontWeight.w700)),
                  const Text('BrowsOn', style: TextStyle(fontSize: 40, fontWeight: FontWeight.w800)),
                  const Text('Browse. Discover. Play.',
                      style: TextStyle(letterSpacing: 1.5, color: Colors.white54)),
                  Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    Glass(
                      radius: 40,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 18),
                      child: Column(children: [
                        _rail(Icons.visibility_off, 'Undercover',
                            () => browse('https://duckduckgo.com',
                                undercover: true)),
                        const SizedBox(height: 20),
                        _rail(Icons.speed, 'Speed test', _speedTest),
                        const SizedBox(height: 20),
                        _rail(Icons.settings, 'Settings', () {
                          // Old start page: Settings opened the
                          // browser menu sheet. Keep that when no
                          // app-settings route is wired.
                          if (widget.onSettings == null) {
                            _menu();
                            return;
                          }
                          Navigator.pop(context);
                          widget.onSettings!.call();
                        }),
                      ]),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(children: [
                        SizedBox(height: 220, width: double.infinity, child: CustomPaint(painter: _Orb())),
                        _field(smart, 'Smart search', mic: true),
                      ]),
                    ),
                  ]),
                  const SizedBox(height: 16),
                  Glass(
                    radius: 34,
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: all.isEmpty
                        ? Padding(
                            padding: const EdgeInsets.all(16),
                            child: Text('No shortcut matches "$findQuery".',
                                style: const TextStyle(
                                    color: Colors.white54)),
                          )
                        : GridView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      gridDelegate:
                          SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: gridCols(context, target: 115),
                        childAspectRatio: 1.15,
                      ),
                      itemCount: all.length + (findQuery.isEmpty ? 1 : 0),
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
                            // Long-press removes a shortcut: own
                            // ones are deleted, fixed ones hidden
                            // (old removeSite / hidden list).
                            mine.contains(l)
                                ? () => _save([...mine]..remove(l))
                                : () {
                                    final next = [...hidden, l[1]];
                                    setState(() => hidden = next);
                                    _ch.invokeMethod('set', {
                                      'key': 'linksHidden',
                                      'value': jsonEncode(next)
                                    }).catchError((Object e) =>
                                        debugPrint(
                                            'Hide shortcut: $e'));
                                    _snack(
                                        '${l[0]} removed from shortcuts');
                                  });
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


/// Real speed test: timed ping + timed download from Cloudflare's
/// public speed endpoint (no key, no fake numbers). Mbps is bytes
/// actually received over elapsed time; cancel stops the transfer.
class _SpeedTest extends StatefulWidget {
  const _SpeedTest();
  @override
  State<_SpeedTest> createState() => _SpeedTestState();
}

class _SpeedTestState extends State<_SpeedTest> {
  HttpClient? _client;
  bool _running = false;
  String _status = 'Tap Start to measure your real download speed.';
  double _mbps = 0;
  int? _pingMs;

  @override
  void dispose() {
    _client?.close(force: true);
    super.dispose();
  }

  Future<void> _run() async {
    if (_running) return;
    setState(() {
      _running = true;
      _mbps = 0;
      _pingMs = null;
      _status = 'Measuring ping…';
    });
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    _client = client;
    try {
      var best = 1 << 30;
      for (var i = 0; i < 3; i++) {
        final sw = Stopwatch()..start();
        final req = await client.getUrl(
            Uri.parse('https://speed.cloudflare.com/__down?bytes=0'));
        final res = await req.close();
        await res.drain<void>();
        sw.stop();
        if (sw.elapsedMilliseconds < best) best = sw.elapsedMilliseconds;
      }
      if (!mounted) return;
      setState(() {
        _pingMs = best;
        _status = 'Downloading test data…';
      });
      final req = await client.getUrl(
          Uri.parse('https://speed.cloudflare.com/__down?bytes=25000000'));
      final res = await req.close();
      if (res.statusCode != 200) {
        throw HttpException('HTTP ${res.statusCode}');
      }
      var bytes = 0;
      var lastUi = 0;
      final sw = Stopwatch()..start();
      await for (final chunk in res) {
        bytes += chunk.length;
        final ms = sw.elapsedMilliseconds;
        if (ms - lastUi > 200 && mounted) {
          lastUi = ms;
          setState(() => _mbps = bytes * 8 / (ms / 1000) / 1e6);
        }
        if (ms > 12000) break;
      }
      sw.stop();
      if (!mounted) return;
      final secs = sw.elapsedMilliseconds / 1000;
      setState(() {
        _mbps = secs > 0 ? bytes * 8 / secs / 1e6 : 0;
        _status =
            'Downloaded ${(bytes / 1e6).toStringAsFixed(1)} MB in ${secs.toStringAsFixed(1)} s.';
      });
    } catch (e) {
      if (mounted) {
        setState(() => _status =
            'Speed test failed — check your internet connection.');
      }
      debugPrint('Speed test: $e');
    } finally {
      client.close(force: true);
      if (identical(_client, client)) _client = null;
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 18, 24, 28),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('Speed test',
                style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w800,
                    color: Colors.white)),
            const SizedBox(height: 22),
            Text(_mbps.toStringAsFixed(1),
                style: const TextStyle(
                    fontSize: 56,
                    height: 1,
                    fontWeight: FontWeight.w800,
                    color: Colors.white)),
            const Text('Mbps download',
                style: TextStyle(color: Colors.white54)),
            const SizedBox(height: 14),
            Text(
                _pingMs == null ? 'Ping —' : 'Ping $_pingMs ms',
                style: const TextStyle(color: Colors.white70)),
            const SizedBox(height: 8),
            Text(_status,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white54)),
            const SizedBox(height: 22),
            Row(children: [
              Expanded(
                child: FilledButton(
                  style: FilledButton.styleFrom(
                      backgroundColor: Colors.white,
                      foregroundColor: Colors.black,
                      padding: const EdgeInsets.symmetric(vertical: 15),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(28))),
                  onPressed: _running ? null : _run,
                  child: Text(_running ? 'Testing…' : 'Start'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      side: const BorderSide(color: Colors.white24),
                      padding: const EdgeInsets.symmetric(vertical: 15),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(28))),
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Close'),
                ),
              ),
            ]),
          ]),
        ),
      );
}
