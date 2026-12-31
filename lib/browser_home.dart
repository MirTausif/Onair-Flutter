import 'dart:async';
import 'net_image.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart';
import 'theme.dart';
import 'youtube.dart';
import 'voice_input.dart';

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

/// One BrowsOn tab (old PageTab): only the open tab has a live
/// native page; the rest keep url/title/undercover here and reopen
/// through the existing native browser route when picked.
class _Tab {
  _Tab({this.url = '', this.title = '', this.undercover = false});
  String url;
  String title;
  bool undercover;
  String get label => title.isNotEmpty
      ? title
      : url.isEmpty
          ? (undercover ? 'Undercover home' : 'BrowsOn home')
          : (Uri.tryParse(url)?.host ?? url);
}

/// Shared plain fetch (Smart search engines + detected-video scan):
/// old desktop UA, capped body, null on any failure — never faked.
const _ua =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';
Future<String?> _fetchText(String url,
    {Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 8),
    int cap = 1500000}) async {
  final client = HttpClient()..connectionTimeout = timeout;
  try {
    final req = await client.getUrl(Uri.parse(url)).timeout(timeout);
    req.headers.set(HttpHeaders.userAgentHeader, _ua);
    req.headers.set(HttpHeaders.acceptLanguageHeader, 'en-US,en;q=0.9');
    headers?.forEach(req.headers.set);
    final res = await req.close().timeout(timeout);
    if (res.statusCode < 200 || res.statusCode > 299) {
      await res.drain<void>().catchError((_) {});
      return null;
    }
    final buf = StringBuffer();
    await for (final chunk in res.transform(utf8.decoder)) {
      buf.write(chunk);
      if (buf.length > cap) break;
    }
    return buf.toString();
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

String _cleanHtml(String h) => h
    .replaceAll(RegExp(r'<[^>]*>'), ' ')
    .replaceAll('&amp;', '&')
    .replaceAll('&quot;', '"')
    .replaceAll('&#39;', "'")
    .replaceAll('&apos;', "'")
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&nbsp;', ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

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
  // Real multi-tab state (old tab wheel data): switcher sheet,
  // badge count and reopen all read this list.
  List<_Tab> tabs = [_Tab()];
  int cur = 0;
  _Tab get tab => tabs[cur.clamp(0, tabs.length - 1)];
  // Detected videos for the current tab page (Dart-side scan;
  // native BrowserActivity exposes no sniff API).
  List<String> detected = [];
  String _detectedFor = '';
  bool _scanning = false;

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
    _loadTabs();
  }

  void _loadTabs() {
    _ch.invokeMethod<String>('get', {'key': 'browserTabs'}).then((s) {
      if (s == null || !mounted) return;
      try {
        final o = jsonDecode(s) as Map;
        final list = [
          for (final t in o['tabs'] as List)
            if (t is Map)
              _Tab(url: '${t['u'] ?? ''}', title: '${t['t'] ?? ''}')
        ];
        if (list.isEmpty) return;
        setState(() {
          tabs = list;
          cur = ((o['cur'] as num?)?.toInt() ?? 0)
              .clamp(0, tabs.length - 1);
        });
        _scanDetected();
      } catch (e) {
        debugPrint('Tabs load failed: $e');
      }
    }).catchError((Object e) => debugPrint('Tabs failed: $e'));
  }

  /// Normal tabs persist; Undercover tabs never do (old wipe rule).
  void _saveTabs() {
    final normal = tabs.where((t) => !t.undercover).toList();
    if (normal.isEmpty) return;
    _ch.invokeMethod('set', {
      'key': 'browserTabs',
      'value': jsonEncode({
        'cur': normal.indexOf(tab).clamp(0, normal.length - 1),
        'tabs': [
          for (final t in normal) {'u': t.url, 't': t.title}
        ]
      })
    }).catchError((Object e) => debugPrint('Tabs save: $e'));
  }

  /// Open a page in the current tab (or a fresh Undercover tab when
  /// the mode differs), recording url/title for the switcher.
  void _browse(String url, {bool undercover = false}) {
    if (url.startsWith('http')) {
      setState(() {
        if (tab.undercover != undercover) {
          tabs.add(_Tab(undercover: undercover));
          cur = tabs.length - 1;
        }
        tab.url = url;
        tab.title = Uri.tryParse(url)?.host ?? url;
        if (_detectedFor != url) detected = [];
      });
      _saveTabs();
    }
    browse(url, undercover: undercover);
  }

  void _newTab({bool undercover = false}) {
    setState(() {
      tabs.add(_Tab(undercover: undercover));
      cur = tabs.length - 1;
      bottom.clear();
      smart.clear();
      findQuery = '';
      detected = [];
      _detectedFor = '';
    });
    _saveTabs();
    if (undercover) _browse('https://duckduckgo.com', undercover: true);
  }

  void _pickTab(int i) {
    setState(() {
      cur = i;
      bottom.text = tab.url;
      detected = [];
      _detectedFor = '';
    });
    _saveTabs();
    if (tab.url.startsWith('http')) {
      browse(tab.url, undercover: tab.undercover);
    } else {
      _scanDetected();
    }
  }

  void _closeTab(int i) {
    setState(() {
      tabs.removeAt(i);
      if (tabs.isEmpty) tabs = [_Tab()];
      if (i < cur) cur--;
      if (cur >= tabs.length) cur = tabs.length - 1;
      detected = [];
      _detectedFor = '';
    });
    _saveTabs();
    _scanDetected();
  }

  /// Real page titles from the native history mirror, so the
  /// switcher shows page names, not just hosts.
  void _refreshTabTitles() {
    _ch.invokeMethod<String>('get', {'key': 'browserHistory'}).then((s) {
      if (s == null || !mounted) return;
      try {
        final byUrl = <String, String>{
          for (final l in jsonDecode(s) as List)
            if (l is Map && '${l['t'] ?? ''}'.isNotEmpty)
              '${l['u'] ?? ''}': '${l['t']}'
        };
        var changed = false;
        for (final t in tabs) {
          final title = byUrl[t.url];
          if (title != null && title != t.title) {
            t.title = title;
            changed = true;
          }
        }
        if (changed) {
          setState(() {});
          _saveTabs();
        }
      } catch (_) {}
    }).catchError((Object e) => debugPrint('Tab titles: $e'));
  }

  /// Detected-videos scan of the current tab page: stream/file
  /// links in the page HTML (m3u8/mpd first), ad streams dropped
  /// by the bridge filter. JS-only players expose nothing here —
  /// then no pill shows, honestly.
  Future<void> _scanDetected({bool force = false}) async {
    final url = tab.url;
    if (!url.startsWith('http') || _scanning) return;
    if (!force && _detectedFor == url) return;
    _scanning = true;
    final html = await _fetchText(url,
        timeout: const Duration(seconds: 10), cap: 2000000);
    _scanning = false;
    if (!mounted || tab.url != url) return;
    final found = <String>[];
    if (html != null) {
      final text = html.replaceAll(r'\/', '/').replaceAll('&amp;', '&');
      final re = RegExp(
          r'''https?://[^\s"'<>\\]+?\.(?:m3u8|mpd|mp4|webm|mkv|m4v)(?:\?[^\s"'<>\\]*)?''',
          caseSensitive: false);
      for (final m in re.allMatches(text)) {
        var u = m.group(0)!;
        while (u.endsWith(')') || u.endsWith(']') || u.endsWith(',')) {
          u = u.substring(0, u.length - 1);
        }
        final host = Uri.tryParse(u)?.host ?? '';
        if (!host.contains('.') || isHardAdStreamUrl(u)) continue;
        if (!found.contains(u)) found.add(u);
        if (found.length >= 80) break;
      }
      found.sort((a, b) {
        int rank(String u) =>
            u.contains('.m3u8') || u.contains('.mpd') ? 0 : 1;
        return rank(a).compareTo(rank(b));
      });
    }
    setState(() {
      _detectedFor = url;
      detected = found;
    });
  }

  void _detectedSheet() {
    final page = tab.url;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: OnairGlass.deepSolid,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28))),
      builder: (sheet) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const SizedBox(height: 10),
          ListTile(
            leading:
                const Icon(Icons.play_circle_fill, color: Colors.white),
            title: Text('${detected.length} videos found',
                style: const TextStyle(
                    color: Colors.white, fontWeight: FontWeight.w800)),
            subtitle: Text(page,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white54)),
            trailing: IconButton(
              icon: const Icon(Icons.refresh, color: Colors.white),
              tooltip: 'Scan again',
              onPressed: () async {
                Navigator.pop(sheet);
                await _scanDetected(force: true);
                if (mounted && detected.isNotEmpty) _detectedSheet();
                if (mounted && detected.isEmpty) {
                  _snack('No video found on this page');
                }
              },
            ),
          ),
          Flexible(
            child: ListView.builder(
              addAutomaticKeepAlives: false,
              shrinkWrap: true,
              itemCount: detected.length,
              itemBuilder: (_, i) {
                final u = detected[i];
                final kind = u.contains('.m3u8')
                    ? 'HLS'
                    : u.contains('.mpd')
                        ? 'DASH'
                        : 'Video';
                return ListTile(
                  leading: const Icon(Icons.play_arrow,
                      color: Colors.white),
                  title: Text('$kind · ${Uri.tryParse(u)?.host ?? u}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white)),
                  subtitle: Text(u,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white54)),
                  onTap: () {
                    Navigator.pop(sheet);
                    play(detected,
                        List.filled(detected.length, tab.label), i,
                        referer: page);
                  },
                );
              },
            ),
          ),
          const SizedBox(height: 10),
        ]),
      ),
    );
  }

  // Coming back from a BrowsOn tab: its menu may have flipped
  // Block ads / Dark / Desktop, so re-read instead of showing the
  // stale switch state.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _touched.clear();
      _loadToggles();
      _refreshTabTitles();
      _scanDetected(force: true);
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
      backgroundColor: OnairGlass.deepSolid,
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
                  _newTab(undercover: true);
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
                  _downloadsSheet();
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
      backgroundColor: OnairGlass.deepSolid,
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
                addAutomaticKeepAlives: false,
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
                      _browse(l[1]);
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
    final ok = await showGlassDialog<bool>(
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
    final q = await showGlassDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Find in page'),
        content: TextField(
          autofocus: true,
          controller: ctl,
          onChanged: (v) => text = v,
          onSubmitted: (v) => Navigator.pop(d, v),
          decoration: InputDecoration(
              hintText: 'Find shortcut…',
              suffixIcon: VoiceMicButton(
                  controller: ctl,
                  mode: VoiceMode.search,
                  size: 34,
                  iconSize: 19,
                  onSearch: (v) => text = v)),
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

  /// Old tab switcher sheet: every tab (normal + Undercover),
  /// tap to open it, x to close, new / undercover / close-all.
  void _tabs() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: OnairGlass.deepSolid,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28))),
      builder: (sheet) => StatefulBuilder(
        builder: (sheet, setSheet) => SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const SizedBox(height: 10),
            ListTile(
              leading: const Icon(Icons.tab, color: Colors.white),
              title: Text(
                  '${tabs.length} tab${tabs.length == 1 ? '' : 's'}',
                  style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w800)),
              trailing: tabs.length > 1
                  ? TextButton(
                      onPressed: () {
                        setState(() {
                          tabs = [_Tab()];
                          cur = 0;
                          detected = [];
                          _detectedFor = '';
                        });
                        _saveTabs();
                        Navigator.pop(sheet);
                      },
                      child: const Text('Close all tabs'))
                  : null,
            ),
            Flexible(
              child: ListView.builder(
                addAutomaticKeepAlives: false,
                shrinkWrap: true,
                itemCount: tabs.length,
                itemBuilder: (_, i) {
                  final t = tabs[i];
                  return ListTile(
                    leading: t.undercover
                        ? const Icon(Icons.visibility_off,
                            color: Colors.white)
                        : _favicon(t.label,
                            t.url.isEmpty ? 'https://duckduckgo.com' : t.url),
                    title: Text(t.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            color: Colors.white,
                            fontWeight: i == cur
                                ? FontWeight.w800
                                : FontWeight.normal)),
                    subtitle: Text(
                        t.url.isEmpty
                            ? (t.undercover
                                ? 'Undercover tab'
                                : 'BrowsOn home')
                            : t.url,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style:
                            const TextStyle(color: Colors.white54)),
                    trailing: IconButton(
                      icon: const Icon(Icons.close,
                          color: Colors.white54),
                      tooltip: 'Close tab',
                      onPressed: () {
                        _closeTab(i);
                        setSheet(() {});
                      },
                    ),
                    onTap: () {
                      Navigator.pop(sheet);
                      _pickTab(i);
                    },
                  );
                },
              ),
            ),
            ListTile(
              leading: const Icon(Icons.add, color: Colors.white),
              title: const Text('New tab',
                  style: TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.pop(sheet);
                _newTab();
              },
            ),
            ListTile(
              leading: const Icon(Icons.visibility_off,
                  color: Colors.white),
              title: const Text('New undercover tab',
                  style: TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.pop(sheet);
                _newTab(undercover: true);
              },
            ),
            const SizedBox(height: 10),
          ]),
        ),
      ),
    );
  }

  /// In-app Downloads sheet (old SM_DOWNLOADS) over the native
  /// download engine via bridge dlList/dlAction; polls while open.
  void _downloadsSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: OnairGlass.deepSolid,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28))),
      builder: (_) => _DownloadsSheet(
        onSystem: () => _ch.invokeMethod('downloads').catchError(
            (Object e) => debugPrint('Downloads: $e')),
      ),
    );
  }

  /// Smart search page (old onair.search): multi-engine merged.
  void _smartGo(String text) {
    final q = text.trim();
    if (q.isEmpty) return;
    if (RegExp(r'^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+([/?#]\S*)?$')
        .hasMatch(q)) {
      _browse('https://$q');
      return;
    }
    pushOnce(
        context,
        MaterialPageRoute(
            builder: (_) => _SmartSearch(
                query: q, onOpen: (u) => _browse(u))));
  }

  void _speedTest() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: OnairGlass.deepSolid,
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
    if (text.trim().isNotEmpty) _browse(_toUrl(text.trim()));
  }

  void _open(String url) {
    if (url == 'onair://youtube') {
      pushOnce(context,
          MaterialPageRoute(builder: (_) => const YouTubeScreen()));
    } else {
      _browse(url);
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
    final ok = await showGlassDialog<bool>(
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
          {ValueChanged<String>? onSubmit}) =>
      Glass(
        radius: 30,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: TextField(
          controller: c,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.go,
          onSubmitted: onSubmit ?? _go,
          decoration: InputDecoration(
              hintText: hint,
              icon: const Icon(Icons.search, size: 20),
              // Voice search: TinyASR on-device dictation fills the
              // field, then the same submit path as typing runs.
              suffixIcon: VoiceMicButton(
                  controller: c,
                  mode: VoiceMode.search,
                  size: 34,
                  iconSize: 19,
                  onSearch: (v) => (onSubmit ?? _go)(v)),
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
      child: CachedImage(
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
            // Starfield in its own raster layer: as a CustomPaint
            // background of the scrolling list it repainted
            // (40 circles + 3 blurred streaks) on every scroll frame.
            bottomNavigationBar: SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                child: Row(children: [
                  _round(
                      Stack(clipBehavior: Clip.none, children: [
                        const Icon(Icons.tab),
                        Positioned(
                          right: -6,
                          top: -6,
                          child: Text('${tabs.length}',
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
                      _newTab();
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
                            () => _newTab(undercover: true)),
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
                        _field(smart, 'Smart search',
                            onSubmit: _smartGo),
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
                      addAutomaticKeepAlives: false,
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
              if (detected.isNotEmpty)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 14,
                  child: Center(
                    child: Glass(
                      radius: 30,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 18, vertical: 12),
                      onTap: _detectedSheet,
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        const Icon(Icons.play_circle_fill, size: 20),
                        const SizedBox(width: 8),
                        Text('${detected.length} videos found',
                            style: const TextStyle(
                                fontWeight: FontWeight.w800)),
                      ]),
                    ),
                  ),
                ),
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

/// In-app Downloads sheet: native engine rows (dlList), live poll,
/// pause/resume/remove per row, pause-all/start-all/clear-finished,
/// tap a finished file to play it. System Downloads stays as a
/// fallback row (browser's own DownloadManager files live there).
class _DownloadsSheet extends StatefulWidget {
  const _DownloadsSheet({required this.onSystem});
  final VoidCallback onSystem;
  @override
  State<_DownloadsSheet> createState() => _DownloadsSheetState();
}

class _DownloadsSheetState extends State<_DownloadsSheet> {
  List<Map> rows = [];
  bool loaded = false;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    _load();
    _poll = Timer.periodic(const Duration(seconds: 1), (_) => _load());
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final r = await dlList();
    if (mounted) {
      setState(() {
        rows = r;
        loaded = true;
      });
    }
  }

  String _size(num b) {
    if (b <= 0) return '';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(0)} KB';
    if (b < 1024 * 1024 * 1024) {
      return '${(b / 1048576).toStringAsFixed(1)} MB';
    }
    return '${(b / 1073741824).toStringAsFixed(2)} GB';
  }

  String _state(Map m) {
    final st = '${m['state']}';
    final done = (m['done'] as num?) ?? 0;
    final total = (m['total'] as num?) ?? 0;
    final speed = (m['speed'] as num?) ?? 0;
    final pct = total > 0 ? ' ${(done * 100 / total).floor()}%' : '';
    final size = total > 0
        ? ' · ${_size(done)} / ${_size(total)}'
        : done > 0
            ? ' · ${_size(done)}'
            : '';
    return switch (st) {
      'RUNNING' =>
        'Downloading$pct$size${speed > 0 ? ' · ${_size(speed)}/s' : ''}',
      'QUEUED' => 'Waiting$pct$size',
      'SAVING' => 'Saving$size',
      'WAITING_WIFI' => 'Waiting for Wi-Fi$pct$size',
      'PAUSED' => 'Paused$pct$size',
      'DONE' => 'Done$size',
      'FAILED' => 'Failed${'${m['error']}'.isNotEmpty ? ' · ${m['error']}' : ''}',
      _ => st,
    };
  }

  @override
  Widget build(BuildContext context) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const SizedBox(height: 10),
          ListTile(
            leading: const Icon(Icons.download, color: Colors.white),
            title: const Text('Downloads',
                style: TextStyle(
                    color: Colors.white, fontWeight: FontWeight.w800)),
            trailing: rows.isEmpty
                ? null
                : PopupMenuButton<String>(
                    icon: const Icon(Icons.more_vert, color: Colors.white),
                    onSelected: (a) async {
                      await dlAction(a);
                      _load();
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(
                          value: 'pauseAll', child: Text('Pause all')),
                      PopupMenuItem(
                          value: 'startAll', child: Text('Start all')),
                      PopupMenuItem(
                          value: 'clearFinished',
                          child: Text('Clear finished')),
                    ],
                  ),
          ),
          if (!loaded)
            const Padding(
                padding: EdgeInsets.all(24),
                child: CircularProgressIndicator())
          else if (rows.isEmpty)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Text('No downloads yet.',
                  style: TextStyle(color: Colors.white54)),
            )
          else
            Flexible(
              child: ListView.builder(
                addAutomaticKeepAlives: false,
                shrinkWrap: true,
                itemCount: rows.length,
                itemBuilder: (_, i) {
                  final m = rows[i];
                  final id = (m['id'] as num?)?.toInt() ?? 0;
                  final st = '${m['state']}';
                  final prog = (m['progress'] as num?)?.toDouble() ?? -1;
                  final out = '${m['out'] ?? ''}';
                  final active = st == 'RUNNING' ||
                      st == 'QUEUED' ||
                      st == 'SAVING';
                  return ListTile(
                    leading: Icon(
                        st == 'DONE'
                            ? Icons.play_circle_fill
                            : Icons.download,
                        color: Colors.white),
                    title: Text('${m['name'] ?? m['url'] ?? ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white)),
                    subtitle: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(_state(m),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  color: Colors.white54)),
                          if (active && prog >= 0)
                            Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: LinearProgressIndicator(
                                  value: prog.clamp(0, 1),
                                  minHeight: 3),
                            ),
                        ]),
                    trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                      if (active)
                        IconButton(
                          icon: const Icon(Icons.pause,
                              color: Colors.white54),
                          tooltip: 'Pause',
                          onPressed: () async {
                            await dlAction('pause', id);
                            _load();
                          },
                        )
                      else if (st == 'PAUSED' ||
                          st == 'FAILED' ||
                          st == 'WAITING_WIFI')
                        IconButton(
                          icon: const Icon(Icons.play_arrow,
                              color: Colors.white54),
                          tooltip: 'Resume',
                          onPressed: () async {
                            await dlAction('resume', id);
                            _load();
                          },
                        ),
                      IconButton(
                        icon: const Icon(Icons.delete_outline,
                            color: Colors.white54),
                        tooltip: 'Remove',
                        onPressed: () async {
                          await dlAction('remove', id);
                          _load();
                        },
                      ),
                    ]),
                    onTap: st == 'DONE' && out.isNotEmpty
                        ? () {
                            Navigator.pop(context);
                            play([out], ['${m['name'] ?? 'Download'}'], 0);
                          }
                        : null,
                  );
                },
              ),
            ),
          ListTile(
            leading: const Icon(Icons.folder_open, color: Colors.white),
            title: const Text('System Downloads',
                style: TextStyle(color: Colors.white)),
            onTap: () {
              Navigator.pop(context);
              widget.onSystem();
            },
          ),
          const SizedBox(height: 10),
        ]),
      );
}

/// Onair Smart Search (old onair.search): asks the same six engines
/// in the same order — DuckDuckGo, Bing, Brave, Marginalia, Google,
/// Startpage — no safe search, merges answers: links found by more
/// than one engine first, single-engine links after (old merge()).
/// Engine chips say honestly which engines worked. Old Google/
/// Startpage/Bing ran in a hidden WebView; here they are fetched
/// directly, so a blocked engine shows as failed, never faked.
class _SmartSearch extends StatefulWidget {
  const _SmartSearch({required this.query, required this.onOpen});
  final String query;
  final ValueChanged<String> onOpen;
  @override
  State<_SmartSearch> createState() => _SmartSearchState();
}

class _Hit {
  _Hit(this.title, this.url, this.snip, this.rank);
  final String title, url, snip;
  final int rank;
}

class _EngOut {
  _EngOut(this.name, this.ok, this.err, this.hits);
  final String name, err;
  final bool ok;
  final List<_Hit> hits;
}

class _Group {
  _Group(this.title, this.url, this.snip, this.rankSum, this.engIdx);
  String title, snip;
  final String url;
  int rankSum, count = 1;
  final int engIdx;
  final engines = <String>{};
}

class _SmartSearchState extends State<_SmartSearch> {
  late final ctl = TextEditingController(text: widget.query);
  List<_EngOut> outs = [];
  List<_EngOut> _allOuts = [];
  List<_Group> common = [], single = [];
  bool loading = true;
  int page = 1;
  int _runId = 0;

  static const _names = [
    'DuckDuckGo',
    'Bing',
    'Brave',
    'Marginalia',
    'Google',
    'Startpage'
  ];

  @override
  void initState() {
    super.initState();
    _run(widget.query, 1);
  }

  @override
  void dispose() {
    ctl.dispose();
    super.dispose();
  }

  String _url(String name, String q, int p) {
    final e = Uri.encodeQueryComponent(q);
    return switch (name) {
      'DuckDuckGo' =>
        'https://html.duckduckgo.com/html/?q=$e&kl=wt-wt&kp=-2' +
            (p > 1 ? '&s=${(p - 1) * 10}&dc=${(p - 1) * 10 + 1}' : ''),
      'Bing' => 'https://www.bing.com/search?q=$e&adlt=off' +
          (p > 1 ? '&first=${(p - 1) * 10 + 1}' : ''),
      'Brave' => 'https://search.brave.com/search?q=$e&source=web' +
          (p > 1 ? '&offset=${p - 1}' : ''),
      'Marginalia' =>
        'https://api2.marginalia-search.com/search?query=$e&count=20&nsfw=0&page=$p',
      'Google' =>
        'https://www.google.com/search?q=$e&safe=off&pws=0&udm=14&start=${(p - 1) * 10}',
      _ =>
        'https://www.startpage.com/sp/search?query=$e&cat=web&qadf=none&page=$p',
    };
  }

  String? _plain(String h) {
    final u = h.replaceAll('&amp;', '&');
    return u.startsWith('http://') || u.startsWith('https://') ? u : null;
  }

  String? _ddgFix(String h) {
    final u = h.replaceAll('&amp;', '&');
    if (u.contains('y.js') ||
        u.contains('ad_provider') ||
        u.contains('ad_domain')) {
      return null;
    }
    final i = u.indexOf('uddg=');
    if (i >= 0) {
      return _plain(Uri.decodeQueryComponent(
          u.substring(i + 5).split('&').first));
    }
    return _plain(u);
  }

  String? _bingFix(String h) {
    final u = _plain(h);
    if (u == null) return null;
    if (u.contains('bing.com/ck/a')) {
      final m = RegExp(r'[?&]u=([^&]+)').firstMatch(u);
      if (m == null) return null;
      var s = Uri.decodeQueryComponent(m.group(1)!);
      if (!s.startsWith('a1')) return null;
      s = s.substring(2);
      try {
        return _plain(utf8.decode(
            base64Url.decode(base64Url.normalize(s))));
      } catch (_) {
        return null;
      }
    }
    return u;
  }

  String? _googleFix(String h) {
    var u = h.replaceAll('&amp;', '&');
    if (u.startsWith('/url?')) {
      final q = Uri.tryParse('https://www.google.com$u')
          ?.queryParameters;
      u = q?['q'] ?? q?['url'] ?? '';
    }
    return _plain(u);
  }

  List<_Hit> _parseHtml(String name, String domain, String html,
      RegExp split, RegExp link, RegExp snip,
      String? Function(String) fix) {
    final starts = [for (final m in split.allMatches(html)) m.start];
    final out = <_Hit>[];
    final seen = <String>{};
    for (var i = 0; i < starts.length; i++) {
      final end = i + 1 < starts.length
          ? starts[i + 1]
          : min(html.length, starts[i] + 8000);
      final seg = html.substring(starts[i], end);
      final m = link.firstMatch(seg);
      if (m == null) continue;
      final href = RegExp(r'\bhref\s*=\s*"([^"]*)"')
          .firstMatch(m.group(1)!)
          ?.group(1);
      if (href == null) continue;
      final url = fix(href);
      if (url == null) continue;
      final host = Uri.tryParse(url)?.host ?? '';
      if (host.isEmpty || host.endsWith(domain)) continue;
      var inner = m.group(2)!;
      final tm = RegExp(r'class="[^"]*\btitle\b[^"]*"[^>]*>(.*?)</div>',
              dotAll: true)
          .firstMatch(inner);
      if (tm != null) inner = tm.group(1)!;
      final title = _cleanHtml(inner);
      if (title.isEmpty || !seen.add(url)) continue;
      final sn = snip.firstMatch(seg.substring(m.end))?.group(1) ?? '';
      out.add(_Hit(
          title.length > 160 ? title.substring(0, 160) : title,
          url,
          _cleanHtml(sn).length > 260
              ? _cleanHtml(sn).substring(0, 260)
              : _cleanHtml(sn),
          out.length));
    }
    return out;
  }

  /// Generic heading-link parse for the old hidden-WebView engines
  /// (Bing/Google/Startpage), mirroring old EXTRACT_JS.
  List<_Hit> _parseGeneric(
      String domain, String html, String? Function(String) fix) {
    final out = <_Hit>[];
    final seen = <String>{};
    final re = RegExp(r'<a\b([^>]*)>(.*?)</a>', dotAll: true);
    for (final m in re.allMatches(html)) {
      final href = RegExp(r'\bhref\s*=\s*"([^"]*)"')
          .firstMatch(m.group(1)!)
          ?.group(1);
      if (href == null) continue;
      final url = fix(href);
      if (url == null) continue;
      final host = Uri.tryParse(url)?.host ?? '';
      if (host.isEmpty || host.endsWith(domain)) continue;
      final head = RegExp(r'<h[23]\b[^>]*>(.*?)</h[23]>', dotAll: true)
          .firstMatch(m.group(2)!);
      final title = _cleanHtml(head?.group(1) ?? m.group(2)!);
      if (head == null && title.length < 15) continue;
      if (title.isEmpty || title.length > 200 || !seen.add(url)) {
        continue;
      }
      out.add(_Hit(title, url, '', out.length));
      if (out.length >= 20) break;
    }
    return out;
  }

  Future<_EngOut> _fetchEng(String name, String q, int p) async {
    final slow = name == 'Bing' || name == 'Google' || name == 'Startpage';
    final body = await _fetchText(_url(name, q, p),
        headers: name == 'Brave'
            ? {'Cookie': 'safesearch=off; country=all; useLocation=0'}
            : name == 'Marginalia'
                ? {'API-Key': 'public'}
                : null,
        timeout: Duration(seconds: slow ? 12 : 8));
    if (body == null) return _EngOut(name, false, 'failed', const []);
    try {
      final hits = switch (name) {
        'DuckDuckGo' => _parseHtml(
            name,
            'duckduckgo.com',
            body,
            RegExp(r'class="[^"]*result__body[^"]*"'),
            RegExp(r'<a\b([^>]*result__a[^>]*)>(.*?)</a>', dotAll: true),
            RegExp(r'result__snippet[^>]*>(.*?)</(?:a|div|td)>',
                dotAll: true),
            _ddgFix),
        'Brave' => _parseHtml(
            name,
            'brave.com',
            body,
            RegExp(r'data-type="web"'),
            RegExp(r'<a\b([^>]*href="https?://[^"]*"[^>]*)>(.*?)</a>',
                dotAll: true),
            RegExp(
                r'class="[^"]*(?:snippet-description|snippet-content)[^"]*"[^>]*>(.*?)</div>',
                dotAll: true),
            _plain),
        'Marginalia' => _parseMarginalia(body),
        'Bing' => _parseGeneric('bing.com', body, _bingFix),
        'Google' => _parseGeneric('google.com', body, _googleFix),
        _ => _parseGeneric('startpage.com', body, _plain),
      };
      return hits.isEmpty
          ? _EngOut(name, false, 'no results', hits)
          : _EngOut(name, true, '', hits);
    } catch (_) {
      return _EngOut(name, false, 'failed', const []);
    }
  }

  List<_Hit> _parseMarginalia(String body) {
    final arr = (jsonDecode(body) as Map)['results'] as List? ?? [];
    final out = <_Hit>[];
    final seen = <String>{};
    for (final o in arr) {
      if (o is! Map) continue;
      final url = _plain('${o['url'] ?? ''}');
      final title = _cleanHtml('${o['title'] ?? ''}');
      if (url == null || title.isEmpty || !seen.add(url)) continue;
      out.add(_Hit(title, url, _cleanHtml('${o['description'] ?? ''}'),
          out.length));
    }
    return out;
  }

  String _norm(String u) => u
      .replaceFirst(RegExp(r'^https?://(www\.)?'), '')
      .replaceFirst(RegExp(r'/$'), '')
      .toLowerCase();

  Future<void> _run(String q, int p, {bool append = false}) async {
    final id = ++_runId;
    setState(() {
      loading = true;
      page = p;
      if (!append) {
        outs = [];
        _allOuts = [];
        common = [];
        single = [];
      }
    });
    // All six engines at once, exact old order.
    final fresh = await Future.wait(
        [for (final n in _names) _fetchEng(n, q, p)]);
    if (!mounted || id != _runId) return;
    final merged = append ? [..._allOuts, ...fresh] : fresh;
    _allOuts = merged;
    final groups = <String, _Group>{};
    for (var idx = 0; idx < merged.length; idx++) {
      final o = merged[idx];
      for (final h in o.hits) {
        final k = _norm(h.url);
        final g = groups[k];
        if (g == null) {
          groups[k] = _Group(h.title, h.url, h.snip, h.rank, idx)
            ..engines.add(o.name);
        } else if (g.engines.add(o.name)) {
          g.count++;
          g.rankSum += h.rank;
          if (h.snip.length > g.snip.length) g.snip = h.snip;
        } else if (append) {
          // Same engine, next page: keep first sighting only.
          continue;
        }
      }
    }
    final all = groups.values.toList();
    setState(() {
      outs = fresh;
      common = all.where((g) => g.engines.length >= 2).toList()
        ..sort((a, b) {
          final c = b.engines.length.compareTo(a.engines.length);
          return c != 0
              ? c
              : (a.rankSum / a.count).compareTo(b.rankSum / b.count);
        });
      single = all.where((g) => g.engines.length < 2).toList()
        ..sort((a, b) {
          final c = a.rankSum.compareTo(b.rankSum);
          return c != 0 ? c : a.engIdx.compareTo(b.engIdx);
        });
      loading = false;
    });
  }

  Widget _row(_Group g) => ListTile(
        leading: ClipOval(
          child: CachedImage(
              'https://www.google.com/s2/favicons?sz=64&domain=${Uri.tryParse(g.url)?.host ?? ''}',
              width: 28,
              height: 28,
              cacheWidth: 96,
              errorBuilder: (_, __, ___) => const Icon(Icons.public)),
        ),
        title: Text(g.title,
            maxLines: 2, overflow: TextOverflow.ellipsis),
        subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(g.url,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white54, fontSize: 12)),
          if (g.snip.isNotEmpty)
            Text(g.snip,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white70)),
          Text(g.engines.join(' · '),
              style: const TextStyle(color: Colors.white38, fontSize: 11)),
        ]),
        onTap: () => widget.onOpen(g.url),
      );

  @override
  Widget build(BuildContext context) => Theme(
        data: _BrowserHomeState._theme,
        child: Scaffold(
          appBar: AppBar(
            automaticallyImplyLeading: false,
            title: const Text('Smart search'),
            backgroundColor: Colors.transparent,
          ),
          body: Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: Glass(
                radius: 30,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: TextField(
                  controller: ctl,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (v) {
                    if (v.trim().isNotEmpty) _run(v.trim(), 1);
                  },
                  decoration: InputDecoration(
                      hintText: 'Smart search',
                      icon: const Icon(Icons.search, size: 20),
                      border: InputBorder.none,
                      suffixIcon: VoiceMicButton(
                          controller: ctl,
                          mode: VoiceMode.search,
                          size: 34,
                          iconSize: 19,
                          onSearch: (v) {
                            if (v.trim().isNotEmpty) _run(v.trim(), 1);
                          })),
                ),
              ),
            ),
            if (outs.isNotEmpty)
              SizedBox(
                height: 36,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  children: [
                    for (final o in outs)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: Chip(
                          avatar: Icon(
                              o.ok ? Icons.check : Icons.close,
                              size: 14,
                              color: o.ok ? Colors.greenAccent : Colors.redAccent),
                          label: Text(o.ok
                              ? '${o.name} ${o.hits.length}'
                              : '${o.name} · ${o.err}'),
                          visualDensity: VisualDensity.compact,
                        ),
                      ),
                  ],
                ),
              ),
            Expanded(
              child: loading && common.isEmpty && single.isEmpty
                  ? const Center(child: CircularProgressIndicator())
                  : ListView(children: [
                      if (!loading && common.isEmpty && single.isEmpty)
                        const Padding(
                          padding: EdgeInsets.all(24),
                          child: Text(
                              'No results — every engine failed or found nothing. Check your internet and try again.',
                              style: TextStyle(color: Colors.white54)),
                        ),
                      for (final g in common) _row(g),
                      for (final g in single) _row(g),
                      if (common.isNotEmpty || single.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.all(16),
                          child: OutlinedButton(
                            onPressed: loading
                                ? null
                                : () => _run(ctl.text.trim(), page + 1,
                                    append: true),
                            child: Text(loading
                                ? 'Loading…'
                                : 'More results (page ${page + 1})'),
                          ),
                        ),
                    ]),
            ),
          ]),
        ),
      );
}
