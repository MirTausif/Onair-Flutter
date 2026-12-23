// Manga section for Onair Flutter (parts 94-95).
// Sources: MangaDex public API (no key) + Madara-style sites list.
// Reader: PageView + zoom + saved progress. Bangla translation goes
// through the Onair Worker only (no API key in app): page image ->
// POST /manga-ocr (Gemini vision OCR+Bangla, spec in adult_fetch.dart
// workerMangaOcrBangla); until that Worker route answers, paste-text
// -> /subtr fallback. Results cached per chapter+page in a pref.
import 'dart:convert';

import 'package:flutter/material.dart';

import 'adult.dart' show AdultGate;
import 'adult_fetch.dart';
import 'bridge.dart';
import 'theme.dart' show PosterSemantics, fontGrow, gridCols, pushOnce;

/// Hentai manga is allowed only while the 18+ gate is ON and any
/// Adult PIN has been entered this session. Checked at the data
/// layer too, so a caller passing adult:true can never leak it.
bool mangaAdultAllowed() => AdultGate.open;

// ---- mangaPage:/mangaOcr: pref pruning -------------------------------
// Those dynamic keys grew one per chapter/page forever and the pref
// bridge cannot enumerate or delete keys. So every write/touch also
// maintains an LRU index pref (mangaPageIndex / mangaOcrIndex, JSON
// list oldest->newest, cached in memory after first read) capped at
// 200 entries each; evicted values are blanked ('' reads back as
// page 0 / OCR miss, exactly like a missing key), so recent progress
// and translations are never lost. Keys written before this index
// existed cannot be enumerated: they join the index when next read
// (touch) or rewritten, and are pruned from then on.
const int _mangaPrefCap = 200;
final Map<String, List<String>> _mangaIndexCache = <String, List<String>>{};
Future<void> _mangaIndexChain = Future<void>.value();

Future<void> _mangaPrefRegister(String key) {
  final String prefix = key.split(':').first; // mangaPage | mangaOcr
  _mangaIndexChain = _mangaIndexChain.then((_) async {
    List<String>? index = _mangaIndexCache[prefix];
    if (index == null) {
      index = <String>[];
      try {
        final dynamic raw = jsonDecode(await getPref('${prefix}Index') ?? '');
        if (raw is List) {
          index = <String>[
            for (final dynamic e in raw)
              if (e is String && e.startsWith('$prefix:')) e,
          ];
        }
      } catch (_) {
        index = <String>[]; // corrupt index: restart it, values stay
      }
      _mangaIndexCache[prefix] = index;
    }
    // Already most-recent and within cap: a page swipe inside one
    // chapter (or a repeat OCR hit) must not rewrite the whole
    // index pref through the bridge every time.
    if (index.isNotEmpty &&
        index.last == key &&
        index.length <= _mangaPrefCap) {
      return;
    }
    index.remove(key);
    index.add(key); // most recent last
    while (index.length > _mangaPrefCap) {
      final String old = index.removeAt(0);
      if (old != key) await setPref(old, ''); // blank = pruned
    }
    await setPref('${prefix}Index', jsonEncode(index));
  }).catchError((Object _) {});
  return _mangaIndexChain;
}

/// Write a mangaPage:/mangaOcr: value and register it for pruning.
/// The value write itself is not queued behind index updates, so
/// rapid page swipes still land in call order.
Future<void> _mangaPrefWrite(String key, String value) async {
  await setPref(key, value);
  // Not awaited: the OCR result must paint without waiting behind
  // queued index writes. The chain swallows its own errors; a kill
  // before it lands just means the key joins the index on next touch.
  _mangaPrefRegister(key);
}

/// Mark an existing (possibly pre-index) entry as recently used.
void _mangaPrefTouch(String key) {
  _mangaPrefRegister(key);
}

class MangaItem {
  MangaItem({
    required this.id,
    required this.title,
    required this.cover,
    required this.description,
    this.source = 'MangaDex',
    this.url = '',
  });
  final String id;
  final String title;
  final String cover;
  final String description;
  final String source;
  final String url;
}

class MangaChapter {
  MangaChapter(this.id, this.label);
  final String id;
  final String label;
}

/// Madara / Themesia-style manga sites (browse + search in-app list,
/// tap a site to open it, search parses its listing page).
const List<AdultSite> mangaSites = <AdultSite>[
  AdultSite('mangadex', 'MangaDex', 'https://mangadex.org',
      '/search?q={q}', 'manga'),
  AdultSite('mangabuddy', 'MangaBuddy', 'https://mangabuddy.com',
      '/search?q={p}', 'manga'),
  AdultSite('manhuaplus', 'ManhuaPlus', 'https://manhuaplus.com',
      '/?s={p}&post_type=wp-manga', 'manga'),
  AdultSite('mangareader', 'MangaReader', 'https://mangareader.to',
      '/search?keyword={q}', 'manga'),
  AdultSite('asurascans', 'Asura Scans', 'https://asuracomic.net',
      '/series?search={q}', 'manga'),
  AdultSite('flamecomics', 'Flame Comics', 'https://flamecomics.xyz',
      '/series?search={q}', 'manga'),
];

Future<List<MangaItem>> mangaDexSearch(String query,
    {bool adult = false}) async {
  final String ratings = adult && mangaAdultAllowed()
      ? 'contentRating[]=erotica&contentRating[]=pornographic'
      : 'contentRating[]=safe&contentRating[]=suggestive';
  final String url = 'https://api.mangadex.org/manga?limit=24'
      '&includes[]=cover_art&$ratings'
      '${query.trim().isEmpty ? '&order[followedCount]=desc' : '&title=${Uri.encodeComponent(query.trim())}'}';
  final AdultFetchResult r = await adultGet(url, timeoutSec: 15);
  if (!r.ok) return <MangaItem>[];
  try {
    final dynamic j = jsonDecode(r.body);
    final List<dynamic> data =
        (j is Map && j['data'] is List) ? j['data'] as List<dynamic> : <dynamic>[];
    final List<MangaItem> out = <MangaItem>[];
    for (final dynamic m in data) {
      if (m is! Map || m['id'] == null) continue;
      final Map<dynamic, dynamic> attrs = m['attributes'] is Map
          ? m['attributes'] as Map<dynamic, dynamic>
          : <dynamic, dynamic>{};
      final Map<dynamic, dynamic> titleMap = attrs['title'] is Map
          ? attrs['title'] as Map<dynamic, dynamic>
          : <dynamic, dynamic>{};
      final Map<dynamic, dynamic> descMap = attrs['description'] is Map
          ? attrs['description'] as Map<dynamic, dynamic>
          : <dynamic, dynamic>{};
      String cover = '';
      for (final dynamic rel
          in (m['relationships'] is List ? m['relationships'] as List : <dynamic>[])) {
        if (rel is Map && rel['type'] == 'cover_art') {
          final String file =
              '${(rel['attributes'] is Map ? (rel['attributes'] as Map)['fileName'] : null) ?? ''}';
          if (file.isNotEmpty) {
            cover = 'https://uploads.mangadex.org/covers/'
                '${Uri.encodeComponent('${m['id']}')}/'
                '${Uri.encodeComponent(file)}.256.jpg';
          }
        }
      }
      out.add(MangaItem(
        id: '${m['id']}',
        title: '${titleMap['en'] ?? (titleMap.isEmpty ? 'Untitled' : titleMap.values.first)}',
        cover: cover,
        description: '${descMap['en'] ?? ''}',
        url: 'https://mangadex.org/title/${m['id']}',
      ));
    }
    return out;
  } catch (e) {
    debugPrint('MangaDex search failed: $e');
    return <MangaItem>[];
  }
}

Future<List<MangaChapter>> mangaDexChapters(String mangaId,
    {bool adult = false}) async {
  // Never request erotica/pornographic chapters unless this is the
  // gated adult screen and the gate is actually open right now.
  final String ratings = adult && mangaAdultAllowed()
      ? 'contentRating[]=safe&contentRating[]=suggestive'
          '&contentRating[]=erotica&contentRating[]=pornographic'
      : 'contentRating[]=safe&contentRating[]=suggestive';
  // Paginate the feed (100/page) until MangaDex `total` is reached,
  // so series with >100 chapters are not cut off at chapter 100.
  final List<MangaChapter> out = <MangaChapter>[];
  final Set<String> seen = <String>{};
  int offset = 0;
  int total = -1;
  // Hard cap: a bogus/huge `total` must not page forever (100/page).
  while ((total < 0 || offset < total) && offset < 20000) {
    // Gate closed mid-load: never keep fetching adult chapters.
    if (adult && !mangaAdultAllowed()) return <MangaChapter>[];
    final String url =
        'https://api.mangadex.org/manga/${Uri.encodeComponent(mangaId)}/feed'
        '?limit=100&offset=$offset&translatedLanguage[]=en'
        '&order[chapter]=asc&$ratings';
    final AdultFetchResult r = await adultGet(url, timeoutSec: 15);
    // A later page failing keeps what already arrived instead of
    // emptying the whole list; first page failing = empty (as before).
    if (!r.ok) break;
    try {
      final dynamic j = jsonDecode(r.body);
      if (j is! Map) break;
      final List<dynamic> data =
          j['data'] is List ? j['data'] as List<dynamic> : <dynamic>[];
      // total as a string threw the cast and emptied page 1.
      total = j['total'] is num && (j['total'] as num).isFinite
          ? (j['total'] as num).clamp(0, 1000000).toInt()
          : int.tryParse('${j['total'] ?? ''}') ?? (offset + data.length);
      if (data.isEmpty) break;
      for (final dynamic c in data) {
        if (c is! Map || c['id'] == null) continue;
        final String id = '${c['id']}';
        if (!seen.add(id)) continue; // same chapter id never twice
        final Map<dynamic, dynamic> a = c['attributes'] is Map
            ? c['attributes'] as Map<dynamic, dynamic>
            : <dynamic, dynamic>{};
        final String vol = '${a['volume'] ?? ''}';
        final String ch = '${a['chapter'] ?? ''}';
        final String title = '${a['title'] ?? ''}';
        out.add(MangaChapter(
          id,
          '${vol.isNotEmpty ? 'Vol $vol · ' : ''}Chapter $ch'
          '${title.isNotEmpty ? ' — $title' : ''}',
        ));
      }
      offset += data.length;
      if (data.length < 100) break; // short page = last page
    } catch (e) {
      debugPrint('MangaDex chapters page failed: $e');
      break;
    }
  }
  return out;
}

Future<List<String>> mangaDexPages(String chapterId) async {
  final AdultFetchResult r = await adultGet(
      'https://api.mangadex.org/at-home/server/${Uri.encodeComponent(chapterId)}',
      timeoutSec: 15);
  if (!r.ok) return <String>[];
  try {
    final dynamic j = jsonDecode(r.body);
    if (j is! Map || j['chapter'] is! Map) return <String>[];
    final String base = '${j['baseUrl'] ?? ''}';
    final Map<dynamic, dynamic> chapter =
        j['chapter'] as Map<dynamic, dynamic>;
    final String hash = '${chapter['hash'] ?? ''}';
    if (!base.startsWith('https://') ||
        hash.isEmpty ||
        chapter['data'] is! List) {
      return <String>[];
    }
    // Null/empty page entries became a literal 'null' page URL
    // (broken image mid-chapter); base must be a real https host
    // with no userinfo before page URLs are built on it.
    final Uri? baseUri = Uri.tryParse(base);
    if (baseUri == null ||
        baseUri.host.isEmpty ||
        baseUri.userInfo.isNotEmpty) {
      return <String>[];
    }
    return (chapter['data'] as List<dynamic>)
        .where((dynamic f) => f is String && f.isNotEmpty)
        .map((dynamic f) =>
            '$base/data/${Uri.encodeComponent(hash)}/${Uri.encodeComponent(f as String)}')
        .toList();
  } catch (e) {
    return <String>[];
  }
}

class MangaScreen extends StatefulWidget {
  const MangaScreen({super.key, this.adult = false});
  final bool adult; // coordinator/hub only opens this when 18+ is ON
  @override
  State<MangaScreen> createState() => _MangaState();
}

class _MangaState extends State<MangaScreen> {
  final TextEditingController _box = TextEditingController();
  List<MangaItem> _items = <MangaItem>[];
  bool _busy = true;
  int _req = 0;

  @override
  void initState() {
    super.initState();
    AdultGate.enabled.addListener(_gateChanged);
    AdultGate.unlockTick.addListener(_gateChanged);
    _load('');
  }

  void _gateChanged() {
    if (!mounted || !widget.adult) return;
    // Gate turned OFF under an open adult screen: drop hentai items
    // at once instead of leaving them tappable.
    if (!mangaAdultAllowed()) {
      _req++;
      setState(() {
        _items = <MangaItem>[];
        _busy = false;
      });
    } else if (_items.isEmpty && !_busy) {
      // Unlocked again: items were dropped on lock, so reload —
      // before, this sat on 'No manga found' until a manual search.
      _load(_box.text.trim());
    } else {
      setState(() {});
    }
  }

  Future<void> _load(String q) async {
    final int mine = ++_req;
    setState(() => _busy = true);
    final List<MangaItem> r =
        await mangaDexSearch(q, adult: widget.adult);
    if (!mounted || mine != _req) return; // stale search never wins
    setState(() {
      _items = r;
      _busy = false;
    });
  }

  @override
  void dispose() {
    AdultGate.enabled.removeListener(_gateChanged);
    AdultGate.unlockTick.removeListener(_gateChanged);
    _box.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.adult && !mangaAdultAllowed()) {
      return const Scaffold(body: Center(child: Text('18+ is OFF')));
    }
    return Scaffold(
      appBar: AppBar(
          title: Text(widget.adult ? 'Manga 18+' : 'Manga')),
      body: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: _box,
              decoration: const InputDecoration(
                hintText: 'Search manga (MangaDex)…',
                prefixIcon: Icon(Icons.search),
                border: OutlineInputBorder(),
              ),
              onSubmitted: _load,
            ),
          ),
          SizedBox(
            height: 52 * fontGrow(context),
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              children: mangaSites.map((AdultSite s) {
                return Padding(
                  padding:
                      const EdgeInsets.only(right: 8, top: 8, bottom: 8),
                  child: ActionChip(
                    avatar: const Icon(Icons.open_in_browser, size: 16),
                    label: Text(s.name),
                    onPressed: () {
                      if (widget.adult && !mangaAdultAllowed()) return;
                      browse(_box.text.trim().isEmpty
                          ? s.browseUrl()
                          : s.searchUrl(_box.text.trim()));
                    },
                  ),
                );
              }).toList(),
            ),
          ),
          if (_busy) const LinearProgressIndicator(),
          Expanded(
            child: _items.isEmpty && !_busy
                // Failure and empty looked identical with no way
                // back except re-submitting the search field.
                ? Center(
                    child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                        const Text('No manga found'),
                        TextButton(
                            onPressed: () => _load(_box.text.trim()),
                            child: const Text('আবার চেষ্টা করুন')),
                      ]))
                : GridView.builder(
                    padding: const EdgeInsets.all(10),
                    gridDelegate:
                        SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: gridCols(context, target: 115),
                      crossAxisSpacing: 10,
                      mainAxisSpacing: 12,
                      childAspectRatio: 0.6,
                    ),
                    itemCount: _items.length,
                    itemBuilder: (BuildContext context, int i) {
                      final MangaItem m = _items[i];
                      return PosterSemantics(
                        label: m.title,
                        onTap: () => pushOnce(
                            context,
                            MaterialPageRoute<void>(
                                builder: (_) =>
                                    MangaDetailScreen(item: m, adult: widget.adult))),
                        child: InkWell(
                        onTap: () => pushOnce(
                            context,
                            MaterialPageRoute<void>(
                                builder: (_) =>
                                    MangaDetailScreen(item: m, adult: widget.adult))),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Expanded(
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(10),
                                child: m.cover.isEmpty
                                    ? const Center(
                                        child: Icon(Icons.menu_book))
                                    : Image.network(m.cover,
                                        fit: BoxFit.cover,
                                        width: double.infinity,
                                        cacheWidth: 360,
                                        errorBuilder: (BuildContext c,
                                                Object e, StackTrace? s) =>
                                            const Center(
                                                child:
                                                    Icon(Icons.broken_image))),
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(m.title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700)),
                          ],
                        ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class MangaDetailScreen extends StatefulWidget {
  const MangaDetailScreen({super.key, required this.item, this.adult = false});
  final MangaItem item;
  final bool adult;
  @override
  State<MangaDetailScreen> createState() => _MangaDetailState();
}

class _MangaDetailState extends State<MangaDetailScreen> {
  List<MangaChapter> _chapters = <MangaChapter>[];
  bool _busy = true;
  String _bangla = '';

  @override
  void initState() {
    super.initState();
    AdultGate.enabled.addListener(_gateChanged);
    AdultGate.unlockTick.addListener(_gateChanged);
    if (widget.adult && !mangaAdultAllowed()) {
      _busy = false;
      _gateLocked = true;
      return;
    }
    _loadChapters();
  }

  bool _chaptersStarted = false;

  void _loadChapters() {
    if (_chaptersStarted) return;
    _chaptersStarted = true;
    mangaDexChapters(widget.item.id, adult: widget.adult)
        .then((List<MangaChapter> c) {
      if (!mounted) return;
      setState(() {
        _chapters = c;
        _busy = false;
      });
    }).catchError((Object e) {
      debugPrint('manga chapters failed: $e');
      if (mounted) setState(() => _busy = false);
    });
  }

  bool _gateLocked = false;

  void _gateChanged() {
    if (!mounted || !widget.adult) return;
    final bool locked = !mangaAdultAllowed();
    if (locked == _gateLocked && _chaptersStarted) return;
    _gateLocked = locked;
    // PIN entered while this screen sat locked: load now, not never.
    if (!locked && !_chaptersStarted) {
      setState(() => _busy = true);
      _loadChapters();
    } else {
      setState(() {});
    }
  }

  @override
  void dispose() {
    AdultGate.enabled.removeListener(_gateChanged);
    AdultGate.unlockTick.removeListener(_gateChanged);
    super.dispose();
  }

  bool _translating = false;

  Future<void> _translate() async {
    if (_translating) return;
    setState(() => _translating = true);
    try {
      await _translateInner();
    } finally {
      if (mounted) setState(() => _translating = false);
    }
  }

  Future<void> _translateInner() async {
    final List<String> lines = <String>[
      widget.item.title,
      if (widget.item.description.isNotEmpty)
        // runes, not substring: 900 could split a surrogate pair.
        String.fromCharCodes(widget.item.description.runes.take(900)),
    ];
    final List<String> out = await workerTranslateBangla(lines);
    if (!mounted) return;
    // Gate closed during translation: do not keep adult Bangla
    // ready to paint when the gate reopens.
    if (widget.adult && !mangaAdultAllowed()) return;
    final clean = out.where((String l) => l.trim().isNotEmpty).toList();
    setState(() {
      _bangla = clean.isEmpty
          ? 'Worker থেকে অনুবাদ এলো না।'
          : clean.join('\n\n');
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.adult && !mangaAdultAllowed()) {
      return const Scaffold(body: Center(child: Text('18+ is OFF')));
    }
    return Scaffold(
      appBar: AppBar(
          title: Text(widget.item.title,
              maxLines: 1, overflow: TextOverflow.ellipsis)),
      // Lazy chapter list: a 1000+ chapter series must not build every
      // ListTile up front (SliverList.builder builds only visible rows).
      body: CustomScrollView(
        slivers: <Widget>[
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(14, 14, 14, 0),
            sliver: SliverList.list(children: <Widget>[
          if (widget.item.cover.isNotEmpty)
            ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: Image.network(widget.item.cover,
                  height: 260,
                  width: double.infinity,
                  fit: BoxFit.cover,
                  cacheWidth: 720,
                  errorBuilder: (BuildContext c, Object e, StackTrace? s) =>
                      const SizedBox.shrink()),
            ),
          const SizedBox(height: 10),
          Text(widget.item.title,
              style:
                  const TextStyle(fontSize: 19, fontWeight: FontWeight.w800)),
          if (widget.item.description.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(widget.item.description,
                  maxLines: 6, overflow: TextOverflow.ellipsis),
            ),
          const SizedBox(height: 10),
          OutlinedButton.icon(
            onPressed: _translating ? null : _translate,
            icon: _translating
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.translate),
            label: Text(_translating
                ? 'অনুবাদ হচ্ছে…'
                : 'বাংলা অনুবাদ (Worker Gemini)'),
          ),
          if (_bangla.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: SelectableText(_bangla),
            ),
          const SizedBox(height: 16),
          Text(
              _chapters.isEmpty
                  ? 'Chapters'
                  : 'Chapters (${_chapters.length})',
              style: const TextStyle(
                  fontSize: 16, fontWeight: FontWeight.w800)),
          if (_busy) const LinearProgressIndicator(),
          if (!_busy && _chapters.isEmpty)
            const ListTile(title: Text('No English chapters on MangaDex')),
            ]),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
            sliver: SliverList.builder(
              itemCount: _chapters.length,
              itemBuilder: (BuildContext context, int i) {
                final MangaChapter c = _chapters[i];
                return ListTile(
                  dense: true,
                  leading: const Icon(Icons.menu_book),
                  title: Text(c.label),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => pushOnce(
                      context,
                      MaterialPageRoute<void>(
                          builder: (_) => MangaReaderScreen(
                              manga: widget.item,
                              chapter: c,
                              adult: widget.adult))),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class MangaReaderScreen extends StatefulWidget {
  const MangaReaderScreen(
      {super.key,
      required this.manga,
      required this.chapter,
      this.adult = false});
  final MangaItem manga;
  final MangaChapter chapter;
  final bool adult;
  @override
  State<MangaReaderScreen> createState() => _MangaReaderState();
}

class _MangaReaderState extends State<MangaReaderScreen> {
  List<String> _pages = <String>[];
  bool _busy = true;
  int _page = 0;
  PageController? _controller;
  String _translation = '';
  bool _translating = false;

  @override
  void initState() {
    super.initState();
    AdultGate.enabled.addListener(_gateChanged);
    AdultGate.unlockTick.addListener(_gateChanged);
    _load();
  }

  bool _loadStarted = false;

  bool _gateLocked = false;

  void _gateChanged() {
    if (!mounted || !widget.adult) return;
    final bool locked = !mangaAdultAllowed();
    if (locked == _gateLocked && _loadStarted) return;
    _gateLocked = locked;
    if (!locked && !_loadStarted) {
      setState(() => _busy = true);
      _load();
    } else {
      setState(() {});
    }
  }

  bool _loading = false;

  Future<void> _load() async {
    if (_loading) return; // retry + gate-unlock raced two loads
    _loading = true;
    try {
      await _loadInner();
    } finally {
      _loading = false;
    }
  }

  Future<void> _loadInner() async {
    if (widget.adult && !mangaAdultAllowed()) {
      _gateLocked = true;
      if (mounted) setState(() => _busy = false);
      return;
    }
    _loadStarted = true;
    final List<String> pages = await mangaDexPages(widget.chapter.id);
    final String? saved =
        await getPref('mangaPage:${widget.chapter.id}');
    if (saved != null && saved.isNotEmpty) {
      _mangaPrefTouch('mangaPage:${widget.chapter.id}');
    }
    if (!mounted) return;
    setState(() {
      _pages = pages;
      _busy = false;
      _page = int.tryParse(saved ?? '0') ?? 0;
      // Negative saved page crashed PageController(initialPage:).
      if (_page < 0 || _page >= _pages.length) _page = 0;
      _controller?.dispose(); // retry leaked the previous controller
      _controller = PageController(initialPage: _page);
    });
  }

  @override
  void dispose() {
    AdultGate.enabled.removeListener(_gateChanged);
    AdultGate.unlockTick.removeListener(_gateChanged);
    _controller?.dispose();
    super.dispose();
  }

  Future<void> _translateBubble() async {
    if (_translating) return; // double-tap must not double-OCR
    setState(() => _translating = true);
    try {
      await _translateBubbleInner();
    } finally {
      if (mounted) setState(() => _translating = false);
    }
  }

  Future<void> _translateBubbleInner() async {
    // Capture page+image now: swiping during OCR must not paint this
    // page's Bangla over another page (part 95 overlay honesty).
    final int page = _page;
    // 1) Worker OCR on the current page image (cached by image URL, so
    // a reordered page list never serves another page's translation).
    if (_pages.isNotEmpty && page >= 0 && page < _pages.length) {
      final String imageUrl = _pages[page];
      // Stable FNV hash: String.hashCode is not a persistent key and
      // a collision would serve another page's translation.
      // Two independent 31-bit hashes + length: a single 31-bit
      // hash collision served another page's translation.
      int h1 = 0x811c9dc5;
      int h2 = 5381;
      for (final int c in imageUrl.codeUnits) {
        h1 = ((h1 ^ c) * 0x01000193) & 0x7fffffff;
        h2 = ((h2 * 33) ^ c) & 0x7fffffff;
      }
      final String cacheKey =
          'mangaOcr:${widget.chapter.id}:$h1-$h2-${imageUrl.length}';
      final String? cached = await getPref(cacheKey);
      // Gate closed while the cache read was in flight: cached
      // adult Bangla must not paint (worker path already checked).
      if (widget.adult && !mangaAdultAllowed()) return;
      if (cached != null && cached.trim().isNotEmpty) {
        _mangaPrefTouch(cacheKey);
        if (mounted && _page == page) {
          setState(() => _translation = cached);
        }
        return;
      }
      if (mounted && _page == page) {
        setState(() => _translation = 'Worker Gemini OCR চলছে…');
      }
      final List<MangaOcrLine> lines = await workerMangaOcrBangla(
        imageUrl,
        manga: widget.manga.title,
        chapter: widget.chapter.label,
        page: page,
      );
      final List<String> clean = lines
          .map((MangaOcrLine l) => l.bangla.trim())
          .where((String l) => l.isNotEmpty)
          .toList();
      // Gate closed during OCR: do not cache/paint adult Bangla.
      if (widget.adult && !mangaAdultAllowed()) return;
      if (clean.isNotEmpty) {
        final String out = clean.join('\n');
        await _mangaPrefWrite(cacheKey, out); // cache even if swiped away
        if (mounted && _page == page) {
          setState(() => _translation = out);
        }
        return;
      }
      if (mounted && _page == page) setState(() => _translation = '');
      if (_page != page) return; // fallback dialog belongs to its page
    }
    // 2) Fallback: paste bubble text -> Worker /subtr Bangla.
    if (!mounted) return;
    final TextEditingController c = TextEditingController();
    final String? text = await showDialog<String>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: const Text('Bubble text → বাংলা'),
        content: TextField(
          controller: c,
          // Unbounded paste went whole to the Worker per line.
          maxLength: 4000,
          maxLines: 4,
          decoration: const InputDecoration(
              counterText: '',
              hintText: 'Worker OCR এলো না — bubble text paste করুন'),
        ),
        actions: <Widget>[
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, c.text.trim()),
              child: const Text('Translate')),
        ],
      ),
    );
    Future<void>.delayed(const Duration(milliseconds: 400), c.dispose);
    if (text == null || text.isEmpty) return;
    final List<String> lines = text
        .split('\n')
        .where((String l) => l.trim().isNotEmpty)
        .take(200)
        .toList();
    final List<String> out = await workerTranslateBangla(lines);
    // Swiped during the dialog/translate: don't paint this page's
    // Bangla over the page now showing. Gate closed meanwhile:
    // don't keep adult Bangla ready to paint on reopen (the OCR
    // path above already refuses this).
    if (!mounted || _page != page) return;
    if (widget.adult && !mangaAdultAllowed()) return;
    final cleanOut =
        out.where((String l) => l.trim().isNotEmpty).toList();
    setState(() {
      _translation = cleanOut.isEmpty
          ? 'Worker থেকে অনুবাদ এলো না।'
          : cleanOut.join('\n');
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.adult && !mangaAdultAllowed()) {
      return const Scaffold(body: Center(child: Text('18+ is OFF')));
    }
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: Text('${widget.manga.title} · ${widget.chapter.label}',
            maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: <Widget>[
          IconButton(
            tooltip: 'বাংলা অনুবাদ',
            icon: _translating
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.translate),
            onPressed: _translating ? null : _translateBubble,
          ),
        ],
      ),
      body: _busy
          ? const Center(child: CircularProgressIndicator())
          : _pages.isEmpty
              // Dead end before: back was the only way out.
              ? Center(
                  child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                      const Text('Pages could not be loaded',
                          style: TextStyle(color: Colors.white)),
                      TextButton(
                          onPressed: _load,
                          child: const Text('আবার চেষ্টা করুন')),
                    ]))
              : Column(
                  children: <Widget>[
                    Expanded(
                      child: PageView.builder(
                        controller: _controller,
                        itemCount: _pages.length,
                        onPageChanged: (int i) {
                          // Previous page's Bangla never overlays this one.
                          setState(() {
                            _page = i;
                            _translation = '';
                          });
                          _mangaPrefWrite(
                              'mangaPage:${widget.chapter.id}', '$i');
                        },
                        itemBuilder: (BuildContext context, int i) {
                          // Decode near screen width, not always 1080:
                          // tall pages at 1080 wide are huge bitmaps.
                          final int cacheW = (MediaQuery.sizeOf(context)
                                      .width *
                                  MediaQuery.devicePixelRatioOf(context))
                              .round()
                              .clamp(720, 1080);
                          return InteractiveViewer(
                            minScale: 1,
                            maxScale: 4,
                            child: Image.network(_pages[i],
                                fit: BoxFit.contain,
                                cacheWidth: cacheW,
                                loadingBuilder: (BuildContext c, Widget child,
                                    ImageChunkEvent? p) {
                                  return p == null
                                      ? child
                                      : const Center(
                                          child:
                                              CircularProgressIndicator());
                                },
                                errorBuilder: (BuildContext c, Object e,
                                        StackTrace? s) =>
                                    const Center(
                                        child: Icon(Icons.broken_image,
                                            color: Colors.white))),
                          );
                        },
                      ),
                    ),
                    if (_translation.isNotEmpty)
                      Container(
                        width: double.infinity,
                        color: Colors.black87,
                        constraints: const BoxConstraints(maxHeight: 180),
                        padding: const EdgeInsets.all(12),
                        child: SingleChildScrollView(
                          child: SelectableText(_translation,
                              style: const TextStyle(color: Colors.white)),
                        ),
                      ),
                    Padding(
                      padding: const EdgeInsets.all(10),
                      child: Text('${_page + 1} / ${_pages.length}',
                          style: const TextStyle(color: Colors.white)),
                    ),
                  ],
                ),
    );
  }
}
