import 'dart:async';
import 'net_image.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;
import 'package:flutter/material.dart';
import 'adult.dart' show AdultGate;
import 'bridge.dart';
import 'channel.dart';
import 'theme.dart';
import 'i18n.dart' show tr;
import 'voice_input.dart';

const _base = 'https://onair-sport-live.tausif01729.workers.dev/kick';

Future<Map> _get(String path) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
  try {
    final req = await client
        .getUrl(Uri.parse('$_base$path'))
        .timeout(const Duration(seconds: 12));
    final res = await req.close().timeout(const Duration(seconds: 15));
    final bytes = BytesBuilder(copy: false);
    final watch = Stopwatch()..start();
    await for (final chunk in res.timeout(const Duration(seconds: 15))) {
      bytes.add(chunk);
      if (bytes.length > 4 * 1024 * 1024 || watch.elapsed.inSeconds > 30) {
        break;
      }
    }
    if (res.statusCode != 200) throw HttpException('${res.statusCode}');
    final decoded =
        jsonDecode(utf8.decode(bytes.takeBytes(), allowMalformed: true));
    if (decoded is! Map) throw const FormatException('not a map');
    return decoded;
  } finally {
    client.close(force: true);
  }
}

String _str(dynamic v) => v == null ? '' : '$v';
// 1e400 / "Infinity" / "NaN" reached kickCount().toInt() /
// toStringAsFixed and threw in build; clamp like youtube _n.
num _num(dynamic v) {
  final n = v is num ? v : num.tryParse(_str(v)) ?? 0;
  return n.isFinite ? n.clamp(0, 9007199254740991) : 0;
}

// Truthy, not only bool true: a Worker/Kick shape sending
// "true"/1 for mature bypassed the 18+ filter entirely.
bool _truthy(dynamic v) =>
    v == true || v == 1 || (v is String && v.toLowerCase() == 'true');
bool _mature(Map s) => _truthy(s['mature']) || _truthy(s['is_mature']);
String _catName(Map s) =>
    s['category'] is Map ? _str((s['category'] as Map)['name']) : _str(s['category']);

const _langNames = {
  'en': 'English', 'ar': 'Arabic', 'ru': 'Russian', 'es': 'Spanish',
  'pt': 'Portuguese', 'ja': 'Japanese', 'th': 'Thai', 'tr': 'Turkish',
  'hi': 'Hindi', 'bn': 'Bangla', 'de': 'German', 'fr': 'French',
  'ko': 'Korean', 'id': 'Indonesian', 'vi': 'Vietnamese', 'pl': 'Polish',
};

/// Gaming Arena (Kick), old-app layout: Home / Browse / Following /
/// Clips / Leaderboards / Events chips, search with recent + trending,
/// Featured hero, Continue/Recently watched (local prefs), Recommended
/// live, Popular Categories, Popular Clips. Stream tap opens the
/// native channel page. Mature streams/clips only with 18+ ON.
class GamingScreen extends StatefulWidget {
  const GamingScreen({super.key});
  @override
  State<GamingScreen> createState() => _GamingState();
}

class _GamingState extends State<GamingScreen> {
  List<Map> streams = [], categories = [], clips = [], foundCats = [];
  // api/search channel results + all-categories pagination
  // (api/v1/subcategories) + per-category clips cache.
  List<Map> foundChannels = [], allCats = [];
  int _allCatsPage = 0, _allCatsLast = 0;
  bool _allCatsBusy = false, _allCatsFailed = false;
  String _allCatsParent = '';
  final Map<String, List<Map>> _catClips = {};
  final Map<String, String> _catClipCursor = {};
  final Set<String> _catClipsBusy = {}, _catClipsFailed = {};
  List<Map> recentWatched = [];
  List<String> recentSearches = [];
  String tab = 'Home'; // Home|Browse|Following|Clips|Leaderboards|Events|Category
  String browseTab = 'Categories'; // Categories|Live channels|Clips
  String catTab = 'Live channels'; // category detail: Live channels|Clips
  String sort = 'viewers'; // viewers | new
  String language = ''; // '' = all languages (Worker &language=)
  bool matureOnly = false, ok18 = false;
  final _find = ValueNotifier<String>('');
  final _searchCtl = TextEditingController();
  String searchTab = 'All'; // All|Channels|Live Now|Categories
  String clipSort = 'view'; // view|new|long
  String clipTime = 'all'; // all|24h|7d|30d
  String catSort = 'viewers'; // viewers|name
  String catParent = 'All categories';
  String lbTab = 'Top live channels';
  Map? category;
  int? liveTotal;
  bool loading = true, failed = false, clipsFailed = false, catsFailed = false;
  bool clipsLoaded = false, _clipsStarted = false;
  String _clipsCursor = '';
  bool _clipsBusy = false, _clipsEnd = false;
  bool _moreLoading = false, _noMore = false;
  int request = 0, catRequest = 0, _offset = 0;
  Timer? _catDebounce;

  @override
  void initState() {
    super.initState();
    loadFollows();
    ok18 = AdultGate.open;
    AdultGate.enabled.addListener(_gateChanged);
    AdultGate.unlockTick.addListener(_gateChanged);
    _load();
    _loadCategories();
    _loadStats();
    _loadLocal();
    _loadClips(); // Home Popular Clips rail needs them too
  }

  void _gateChanged() {
    if (!mounted || ok18 == AdultGate.open) return;
    setState(() {
      ok18 = AdultGate.open;
      if (!ok18) {
        matureOnly = false;
        streams = [for (final s in streams) if (!_mature(s)) s];
        clips = [for (final c in clips) if (!_mature(c)) c];
        recentWatched = [
          for (final r in recentWatched)
            if (!_truthy(r['mature'])) r
        ];
      }
    });
    _load();
  }

  @override
  void dispose() {
    _find.dispose();
    _searchCtl.dispose();
    _catDebounce?.cancel();
    AdultGate.enabled.removeListener(_gateChanged);
    AdultGate.unlockTick.removeListener(_gateChanged);
    super.dispose();
  }

  static List<Map> _maps(dynamic v) =>
      v is List ? [for (final e in v) if (e is Map) e] : [];

  Future<void> _loadLocal() async {
    try {
      final r = jsonDecode(await getPref('gamingRecent') ?? '[]');
      final s = jsonDecode(await getPref('gamingSearches') ?? '[]');
      if (!mounted) return;
      setState(() {
        if (r is List) {
          recentWatched = [
            for (final e in r)
              if (e is Map && (ok18 || !_truthy(e['mature']))) e
          ];
        }
        if (s is List) {
          recentSearches = [for (final e in s) if (e is String) e];
        }
      });
    } catch (_) {}
  }

  Future<void> _loadCategories() async {
    try {
      final j = await _get('/popular');
      if (!mounted) return;
      setState(() {
        categories = _maps(j['categories']);
        catsFailed = categories.isEmpty;
      });
    } catch (_) {
      if (mounted) setState(() => catsFailed = true);
    }
  }

  /// Kick category shape (top/subcategories/search) -> the map
  /// the cards already read. Never invents viewers/thumb.
  static Map _normCat(Map c) {
    final banner = c['banner'] is Map ? c['banner'] as Map : const {};
    final resp = banner['responsive'] is Map
        ? banner['responsive'] as Map
        : const {};
    return {
      'id': c['id'],
      'name': _str(c['name']),
      'slug': _str(c['slug']),
      'thumb': _str(c['thumb'] ?? c['thumbnail'] ?? resp['src'] ??
          banner['src'] ?? c['image']),
      'viewers': _num(c['viewers'] ?? c['viewers_count'] ??
          c['viewer_count']),
      if (c['parent'] != null) 'parent': c['parent'],
      if (_truthy(c['is_mature']) || _truthy(c['mature']))
        'mature': true,
    };
  }

  /// All categories, paginated (old arenaBrowseCatsLoad:
  /// api/v1/subcategories?limit=32&page=N[&category=parent]).
  /// Popular/top stays the Home rail; Browse uses this list.
  Future<void> _loadAllCats({bool more = false, bool force = false}) async {
    if (_allCatsBusy) return;
    final parent = catParent == 'All categories'
        ? ''
        : catParent.toLowerCase();
    if (!more && !force && allCats.isNotEmpty && _allCatsParent == parent) return;
    if (more && _allCatsLast > 0 && _allCatsPage >= _allCatsLast) return;
    if (mounted) setState(() => _allCatsBusy = true);
    final page = more ? _allCatsPage + 1 : 1;
    try {
      final j = await kickJson('https://kick.com/api/v1/subcategories'
          '?limit=32&page=$page'
          '${parent.isEmpty ? '' : '&category=${Uri.encodeQueryComponent(parent)}'}');
      final data = j is Map ? j['data'] : null;
      if (data is! List) throw const FormatException('bad');
      final fresh = [for (final c in data) if (c is Map) _normCat(c)];
      if (!mounted) return;
      setState(() {
        final base = more && _allCatsParent == parent ? allCats : <Map>[];
        final seen = {for (final c in base) '${c['id']}'};
        allCats = [
          ...base,
          for (final c in fresh)
            if (seen.add('${c['id']}')) c
        ];
        _allCatsPage =
            j is Map ? _num(j['current_page']).toInt() : page;
        if (_allCatsPage <= 0) _allCatsPage = page;
        _allCatsLast = j is Map ? _num(j['last_page']).toInt() : page;
        if (_allCatsLast <= 0) _allCatsLast = page;
        _allCatsParent = parent;
        _allCatsFailed = false;
        if (categories.isEmpty) categories = allCats.take(20).toList();
      });
    } catch (_) {
      if (mounted) setState(() => _allCatsFailed = true);
    } finally {
      if (mounted) {
        setState(() => _allCatsBusy = false);
      } else {
        _allCatsBusy = false;
      }
    }
  }

  /// Per-category clips (old arenaCatClipsLoad:
  /// api/v2/categories/{slug}/clips?cursor=..&sort=view[&time=..]).
  Future<void> _loadCatClips(Map cat, {bool more = false}) async {
    final slug = _str(cat['slug']).isNotEmpty
        ? _str(cat['slug'])
        : _str(cat['name']).toLowerCase().replaceAll(' ', '-');
    if (slug.isEmpty || _catClipsBusy.contains(slug)) return;
    if (!more && _catClips.containsKey(slug)) return;
    final cursor = more ? (_catClipCursor[slug] ?? '') : '0';
    if (more && cursor.isEmpty) return;
    _catClipsBusy.add(slug);
    try {
      final time = switch (clipTime) {
        '24h' => '&time=day',
        '7d' => '&time=week',
        '30d' => '&time=month',
        _ => '',
      };
      final j = await kickJson('https://kick.com/api/v2/categories/'
          '${Uri.encodeComponent(slug)}/clips'
          '?cursor=${Uri.encodeQueryComponent(cursor)}&sort=view$time');
      final list = j is Map ? j['clips'] : null;
      if (list is! List) throw const FormatException('bad');
      if (!mounted) return;
      setState(() {
        final base = more ? (_catClips[slug] ?? <Map>[]) : <Map>[];
        final seen = {for (final c in base) '${c['id']}'};
        _catClips[slug] = [
          ...base,
          for (final c in list)
            if (c is Map && seen.add('${c['id']}')) c
        ];
        _catClipCursor[slug] =
            j is Map ? _str(j['nextCursor'] ?? j['next_cursor']) : '';
        _catClipsFailed.remove(slug);
      });
    } catch (_) {
      if (mounted) setState(() => _catClipsFailed.add(slug));
    } finally {
      _catClipsBusy.remove(slug);
    }
  }

  String _catSlug(Map c) => _str(c['slug']).isNotEmpty
      ? _str(c['slug'])
      : _str(c['name']).toLowerCase().replaceAll(' ', '-');

  Future<void> _loadStats() async {
    try {
      final j = await _get('/stats');
      if (mounted && j['live_total'] != null) {
        setState(() => liveTotal = _num(j['live_total']).toInt());
      }
    } catch (_) {}
  }

  Future<void> _loadClips({bool more = false}) async {
    if (_clipsBusy) return;
    if (more && (_clipsEnd || _clipsCursor.isEmpty)) return;
    _clipsStarted = true;
    _clipsBusy = true;
    final cursor = more ? _clipsCursor : '0';
    try {
      final j = await kickJson('https://kick.com/api/v2/clips'
          '?cursor=${Uri.encodeQueryComponent(cursor)}&sort=view');
      final list = j is Map ? j['clips'] : null;
      if (!mounted) return;
      setState(() {
        clipsLoaded = true;
        if (list is List) {
          final base = more ? clips : <Map>[];
          final seen = {for (final c in base) '${c['id']}'};
          clips = [
            ...base,
            for (final c in list)
              if (c is Map && seen.add('${c['id']}')) c
          ];
          _clipsCursor =
              j is Map ? _str(j['nextCursor'] ?? j['next_cursor']) : '';
          // Empty page or no cursor = truly ended; a page of
          // pure duplicates still advances via its new cursor.
          _clipsEnd = list.isEmpty || _clipsCursor.isEmpty;
          clipsFailed = false;
        } else if (!more) {
          clipsFailed = true;
        }
      });
    } catch (_) {
      if (mounted && !more) {
        setState(() {
          clipsLoaded = true;
          clipsFailed = true;
        });
      }
    } finally {
      _clipsBusy = false;
    }
  }

  bool _visible(Map s) {
    if (_mature(s) && !ok18) return false;
    if (matureOnly && !_mature(s)) return false;
    return true;
  }

  String _livePath(int offset) {
    final id = category == null
        ? ''
        : '&category=${Uri.encodeQueryComponent(_str(category!['id']))}';
    final lang = language.isEmpty
        ? ''
        : '&language=${Uri.encodeQueryComponent(language)}';
    return '/live?limit=100&sort=$sort$id$lang'
        '${offset > 0 ? '&offset=$offset' : ''}';
  }

  Future<void> _load() async {
    final mine = ++request;
    if (!mounted) return;
    setState(() {
      loading = true;
      failed = false;
      _offset = 0;
      _noMore = false;
      _moreLoading = false;
    });
    try {
      final j = await _get(_livePath(0));
      if (!mounted || mine != request) return;
      setState(() {
        streams = [for (final s in _maps(j['streams'])) if (_visible(s)) s];
        loading = false;
      });
    } catch (_) {
      if (!mounted || mine != request) return;
      setState(() {
        loading = false;
        failed = true;
      });
    }
  }

  /// Beyond the first 100: the Worker may ignore offset (its /live
  /// caps limit at 100) — then the same page comes back, dedupe
  /// finds nothing new and we say so honestly instead of looping.
  Future<void> _loadMore({bool quiet = false}) async {
    if (_moreLoading || _noMore || loading) return;
    final mine = request;
    setState(() => _moreLoading = true);
    _offset += 100;
    try {
      final j = await _get(_livePath(_offset));
      // A fresh _load (tab/category/filter) superseded this page:
      // appending it would mix another list into the new one.
      if (!mounted || mine != request) return;
      final seen = {for (final s in streams) '${s['slug']}|${s['title']}'};
      final fresh = [
        for (final s in _maps(j['streams']))
          if (_visible(s) && !seen.contains('${s['slug']}|${s['title']}')) s
      ];
      setState(() {
        streams = [...streams, ...fresh];
        _moreLoading = false;
        if (fresh.isEmpty) _noMore = true;
      });
      if (fresh.isEmpty && mounted && !quiet) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(tr(
                'Could not load more live streams — the API is not giving the next page'))));
      }
    } catch (_) {
      if (!mounted || mine != request) return;
      setState(() {
        _moreLoading = false;
        _noMore = true;
      });
      if (!quiet) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(tr('Could not load more live streams'))));
      }
    }
  }

  Future<void> _refresh() async {
    loadFollows();
    await Future.wait(
        [_load(), _loadCategories(), _loadStats(), _loadAllCats(force: true)]);
    if (_clipsStarted) await _loadClips();
  }

  /// Channel + category search (old arenaSearch:
  /// kick.com/api/search?searched_word=.. -> {channels,
  /// categories, livestreams}); Worker /categories is the
  /// fallback for categories only, never a fake channel list.
  Future<void> _searchCategories(String q) async {
    final mine = ++catRequest;
    if (q.trim().length < 2) {
      if (mounted) {
        setState(() {
          foundCats = [];
          foundChannels = [];
        });
      }
      return;
    }
    try {
      final j = await kickJson('https://kick.com/api/search'
          '?searched_word=${Uri.encodeQueryComponent(q.trim())}');
      if (!mounted || mine != catRequest) return;
      if (j is Map &&
          (j['channels'] is List || j['categories'] is List)) {
        final chans = <Map>[];
        final seen = <String>{};
        for (final e in [
          ..._maps(j['channels']),
          ..._maps(j['livestreams']),
        ]) {
          final user = e['user'] is Map ? e['user'] as Map : const {};
          final slug = _str(e['slug'] ?? user['username']);
          if (slug.isEmpty || !seen.add(slug.toLowerCase())) continue;
          final live = e['livestream'] is Map
              ? e['livestream'] as Map
              : (e['is_live'] == true ? e : null);
          if ((_truthy(e['is_mature']) ||
                  _truthy(live?['is_mature'])) &&
              !ok18) {
            continue;
          }
          chans.add({
            'slug': slug,
            'name': _str(user['username'] ?? e['username'] ?? slug),
            'thumb': _str(user['profile_pic'] ?? e['profile_pic']),
            'live': live != null,
            'viewers': _num(live?['viewer_count'] ?? e['viewers']),
            'category': _catName(e),
          });
        }
        setState(() {
          foundChannels = chans;
          foundCats = [for (final c in _maps(j['categories'])) _normCat(c)];
        });
        return;
      }
      throw const FormatException('bad');
    } catch (_) {
      try {
        final j = await _get(
            '/categories?q=${Uri.encodeQueryComponent(q.trim())}');
        if (mounted && mine == catRequest) {
          setState(() => foundCats = _maps(j['categories']));
        }
      } catch (_) {}
    }
  }

  Future<void> _recordRecent(Map s) async {
    final slug = _str(s['slug']);
    if (slug.isEmpty) return;
    final entry = {
      'slug': slug,
      'title': _str(s['title']),
      'thumb': _str(s['thumb']),
      'category': _catName(s),
      'mature': _mature(s),
      'at': DateTime.now().millisecondsSinceEpoch,
    };
    final next = [
      entry,
      for (final r in recentWatched)
        if (_str(r['slug']) != slug) r
    ].take(20).toList();
    if (mounted) setState(() => recentWatched = next);
    await setPref('gamingRecent', jsonEncode(next));
  }

  Future<void> _saveSearch(String q) async {
    final v = q.trim();
    if (v.length < 3) return;
    final next = [
      v,
      for (final s in recentSearches)
        if (s.toLowerCase() != v.toLowerCase()) s
    ].take(10).toList();
    if (mounted) setState(() => recentSearches = next);
    await setPref('gamingSearches', jsonEncode(next));
  }

  void _channel(String slug, [Map? stream]) {
    if (slug.isEmpty || slug == 'null') return;
    final s = stream ??
        streams.cast<Map?>().firstWhere((e) => _str(e?['slug']) == slug,
            orElse: () => null);
    if (s != null) _recordRecent(s);
    pushOnce(
        context,
        MaterialPageRoute(
            builder: (_) => ChannelPage(slug: slug, fetch: _get)));
  }

  void _openCategory(Map c) {
    if (_mature(c) && !ok18) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text(
              'This category is 18+. Turn on the 18+ option in Settings to see it.')));
      return;
    }
    setState(() {
      category = c;
      tab = 'Category';
      catTab = 'Live channels';
    });
    _load();
    _loadCatClips(c);
  }

  Widget _picture(String url, IconData fallback, {int cacheWidth = 500}) =>
      url.startsWith('https://')
          ? CachedImage(url,
              fit: BoxFit.cover,
              cacheWidth: cacheWidth,
              errorBuilder: (_, __, ___) => Icon(fallback))
          : Icon(fallback);

  Widget _stream(Map s, {double? width}) {
    final card = Glass(
      radius: 22,
      padding: const EdgeInsets.all(10),
      semanticLabel: _str(s['title']).isEmpty
          ? _str(s['slug'])
          : '${_str(s['title'])}'
              '${_str(s['slug']).isEmpty ? '' : ', ${_str(s['slug'])}'}',
      onTap: () => _channel(_str(s['slug']), s),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(14),
          child: AspectRatio(
            aspectRatio: 16 / 9,
            child: Stack(fit: StackFit.expand, children: [
              _picture(_str(s['thumb']), Icons.live_tv),
              Positioned(
                left: 8,
                top: 8,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                      color: Colors.red,
                      borderRadius: BorderRadius.circular(6)),
                  child: Text('LIVE · ${kickCount(_num(s['viewers']))}',
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.w800)),
                ),
              ),
              if (_mature(s))
                const Positioned(
                  right: 8,
                  top: 8,
                  child: Chip(
                      label: Text('18+', style: TextStyle(fontSize: 11)),
                      visualDensity: VisualDensity.compact),
                ),
            ]),
          ),
        ),
        const SizedBox(height: 8),
        Text(_str(s['title']),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w700)),
        Text(
            '${_str(s['slug'])} · ${_catName(s)}'
            '${_str(s['language']).isEmpty ? '' : ' · ${_langNames[_str(s['language'])] ?? _str(s['language'])}'}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12)),
      ]),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: width == null ? card : SizedBox(width: width, child: card),
    );
  }

  Widget _categoryCard(Map c, {double width = 96}) {
    final on = category?['id'] == c['id'] && c['id'] != null;
    return SizedBox(
      width: width,
      child: PosterSemantics(
        label: _str(c['name']),
        selected: on,
        onTap: () => _openCategory(c),
        child: GestureDetector(
          onTap: () => _openCategory(c),
          child: Column(children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: SizedBox.expand(
                    child: _picture(_str(c['thumb']), Icons.sports_esports,
                        cacheWidth: 300)),
              ),
            ),
            Text('${on ? '✓ ' : ''}${_str(c['name'])}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12)),
            if (c['viewers'] is num)
              Text('${kickCount(_num(c['viewers']))} watching',
                  maxLines: 1, style: const TextStyle(fontSize: 11)),
          ]),
        ),
      ),
    );
  }

  String _clipSlug(Map c) =>
      c['channel'] is Map ? _str((c['channel'] as Map)['slug']) : '';

  Future<void> _playClip(Map c) async {
    if (_mature(c) && !AdultGate.open) return;
    final slug = _clipSlug(c);
    final url = _str(c['clip_url'] ?? c['video_url']);
    if (url.startsWith('http')) {
      if (slug.isNotEmpty) {
        _recordRecent({
          'slug': slug,
          'title': _str(c['title']),
          'thumb': _str(c['thumbnail_url']),
          'category': _catName(c),
          'mature': _mature(c),
        });
      }
      await play([url], [_str(c['title'])], 0,
          referer: slug.isEmpty
              ? null
              : 'https://kick.com/${Uri.encodeComponent(slug)}');
    } else if (slug.isNotEmpty) {
      _channel(slug);
    } else if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(tr('Direct clip link not found'))));
    }
  }

  Widget _clipCard(Map c, {double? width}) {
    final slug = _clipSlug(c);
    final card = Glass(
      radius: 18,
      padding: const EdgeInsets.all(10),
      semanticLabel: _str(c['title']),
      onTap: () => _playClip(c),
      child: width == null
          ? Row(children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: SizedBox(
                  width: 128,
                  height: 72,
                  child: _picture(_str(c['thumbnail_url']), Icons.play_arrow,
                      cacheWidth: 360),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(child: _clipText(c, slug)),
            ])
          : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: AspectRatio(
                  aspectRatio: 16 / 9,
                  child: _picture(_str(c['thumbnail_url']), Icons.play_arrow,
                      cacheWidth: 360),
                ),
              ),
              const SizedBox(height: 6),
              _clipText(c, slug),
            ]),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: width == null ? card : SizedBox(width: width, child: card),
    );
  }

  Widget _clipText(Map c, String slug) =>
      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(_str(c['title']),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w700)),
        Text(
            '$slug · ${kickCount(_num(c['views'] ?? c['view_count']))} views'
            '${_mature(c) ? ' · 18+' : ''}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12)),
      ]);

  Widget _section(String title, {String? action, VoidCallback? onAction}) =>
      Padding(
        padding: const EdgeInsets.only(top: 14, bottom: 8),
        child: Row(children: [
          Expanded(
              child: Text(title,
                  style: const TextStyle(
                      fontSize: 17, fontWeight: FontWeight.w800))),
          if (action != null)
            TextButton(onPressed: onAction, child: Text(action)),
        ]),
      );

  Widget _retry(String text, VoidCallback onTap) => Center(
        child: TextButton(onPressed: onTap, child: Text(text)),
      );

  Widget _scrollRetry(String text, VoidCallback onTap) => LayoutBuilder(
      builder: (_, box) => SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            child: SizedBox(height: box.maxHeight, child: _retry(text, onTap)),
          ));

  /// Old filter bar: Most viewers / Newest / 18+ only (gate-aware),
  /// language chips from the loaded streams, active category chip.
  Widget _filterBar() {
    final langs = <String>{
      if (language.isNotEmpty) language,
      for (final s in streams)
        if (_str(s['language']).isNotEmpty) _str(s['language']),
    }.toList()
      ..sort();
    return Wrap(spacing: 8, runSpacing: 4, children: [
      ChoiceChip(
        label: const Text('Most viewers'),
        selected: sort == 'viewers' && !matureOnly,
        onSelected: (_) {
          sort = 'viewers';
          matureOnly = false;
          _load();
        },
      ),
      ChoiceChip(
        label: const Text('Newest'),
        selected: sort == 'new' && !matureOnly,
        onSelected: (_) {
          sort = 'new';
          matureOnly = false;
          _load();
        },
      ),
      ChoiceChip(
        label: const Text('18+ only'),
        selected: matureOnly,
        onSelected: (_) {
          if (!ok18) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                content: Text(tr('Turn ON "I am above 18" in Settings'))));
            return;
          }
          matureOnly = !matureOnly;
          _load();
        },
      ),
      ChoiceChip(
        label: const Text('All languages'),
        selected: language.isEmpty,
        onSelected: (_) {
          if (language.isEmpty) return;
          language = '';
          _load();
        },
      ),
      for (final l in langs.take(10))
        ChoiceChip(
          label: Text(_langNames[l] ?? l),
          selected: language == l,
          onSelected: (_) {
            language = language == l ? '' : l;
            _load();
          },
        ),
      if (category != null)
        ActionChip(
          label: Text('${_str(category!['name'])} ✕'),
          onPressed: () {
            setState(() => category = null);
            _load();
          },
        ),
    ]);
  }

  Widget _clipBar() => Wrap(spacing: 8, runSpacing: 4, children: [
        for (final (v, label) in const [
          ('view', 'Most viewed'),
          ('new', 'Newest'),
          ('long', 'Longest'),
        ])
          ChoiceChip(
            label: Text(label),
            selected: clipSort == v,
            onSelected: (_) => setState(() => clipSort = v),
          ),
        for (final (v, label) in const [
          ('all', 'All time'),
          ('24h', '24h'),
          ('7d', '7d'),
          ('30d', '30d'),
        ])
          ChoiceChip(
            label: Text(label),
            selected: clipTime == v,
            onSelected: (_) {
              setState(() => clipTime = v);
              final c = category;
              if (c != null) {
                _catClips.remove(_catSlug(c));
                _loadCatClips(c);
              }
            },
          ),
      ]);

  List<Map> _shownClips(String find,
      {String? categoryName, List<Map>? source}) {
    final now = DateTime.now();
    final span = switch (clipTime) {
      '24h' => const Duration(hours: 24),
      '7d' => const Duration(days: 7),
      '30d' => const Duration(days: 30),
      _ => null,
    };
    final list = [
      for (final c in source ?? clips)
        if ((ok18 || !_mature(c)) &&
            (find.isEmpty ||
                '${_str(c['title'])} ${_clipSlug(c)}'
                    .toLowerCase()
                    .contains(find)) &&
            (categoryName == null ||
                _catName(c).toLowerCase() == categoryName.toLowerCase() ||
                _str(c['category'] is Map
                        ? (c['category'] as Map)['slug']
                        : '')
                    .toLowerCase()
                    .contains(categoryName.toLowerCase().replaceAll(' ', '-'))))
          c
    ];
    final dated = span == null
        ? list
        : [
            for (final c in list)
              if (DateTime.tryParse(_str(c['created_at'])) != null &&
                  now.difference(DateTime.parse(_str(c['created_at']))) <=
                      span)
                c
          ];
    dated.sort((a, b) => switch (clipSort) {
          'new' => _str(b['created_at']).compareTo(_str(a['created_at'])),
          'long' =>
            _num(b['duration']).compareTo(_num(a['duration'])),
          _ => _num(b['views'] ?? b['view_count'])
              .compareTo(_num(a['views'] ?? a['view_count'])),
        });
    return dated;
  }

  Widget _header(EdgeInsets pad) => Padding(
        padding: EdgeInsets.fromLTRB(14, pad.top + 12, 14, 0),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(
              child: TextField(
                controller: _searchCtl,
                onChanged: (v) {
                  _find.value = v.trim().toLowerCase();
                  _catDebounce?.cancel();
                  _catDebounce = Timer(const Duration(milliseconds: 300),
                      () => _searchCategories(v));
                },
                textInputAction: TextInputAction.search,
                onSubmitted: (v) {
                  _saveSearch(v);
                  final slug = v.trim().toLowerCase();
                  if (slug.isEmpty) return;
                  if ((tab == 'Home' ||
                          tab == 'Leaderboards' ||
                          tab == 'Events') &&
                      RegExp(r'^[a-z0-9_-]+$').hasMatch(slug) &&
                      !streams.any((s) => _str(s['slug']) == slug)) {
                    // Exact channel name with no loaded match: open it.
                    // (Loaded matches stay on the search page.)
                    if (slug.length >= 3) _channel(slug);
                  }
                },
                decoration: InputDecoration(
                    hintText: 'Search Gaming Arena',
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: ValueListenableBuilder<String>(
                      valueListenable: _find,
                      builder: (_, find, __) => Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            VoiceMicButton(
                                controller: _searchCtl,
                                mode: VoiceMode.search,
                                size: 34,
                                iconSize: 19,
                                onSearch: (v) {
                                  _saveSearch(v);
                                  _find.value = v.trim().toLowerCase();
                                  _catDebounce?.cancel();
                                  _searchCategories(v);
                                }),
                            if (find.isNotEmpty)
                              IconButton(
                              tooltip: 'Clear search',
                              icon: const Icon(Icons.close),
                              onPressed: () {
                                _searchCtl.clear();
                                _find.value = '';
                                // Pending debounce repopulated the
                                // cleared category results.
                                _catDebounce?.cancel();
                                catRequest++;
                                setState(() {
                                  foundCats = [];
                                  foundChannels = [];
                                });
                              }),
                          ]),
                    ),
                    isDense: true),
              ),
            ),
            IconButton(
              tooltip: 'Following',
              icon: const Icon(Icons.favorite_border),
              onPressed: () => setState(() => tab = 'Following'),
            ),
            IconButton(
              tooltip: 'Refresh',
              icon: const Icon(Icons.refresh),
              onPressed: _refresh,
            ),
          ]),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            clipBehavior: Clip.none,
            child: Row(children: [
              for (final t in const [
                'Home',
                'Browse',
                'Following',
                'Clips',
                'Leaderboards',
                'Events'
              ])
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(t),
                    selected: tab == t,
                    onSelected: (_) {
                      setState(() => tab = t);
                      if (t == 'Clips' && !_clipsStarted) _loadClips();
                      if (t == 'Browse') {
                        if (categories.isEmpty) _loadCategories();
                        _loadAllCats();
                      }
                    },
                  ),
                ),
            ]),
          ),
          if (liveTotal != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                  '🔴 ${kickCount(liveTotal!)} live now on Kick · '
                  '${kickCount(streams.fold<num>(0, (a, s) => a + _num(s['viewers'])))} watching (loaded)',
                  style: const TextStyle(fontSize: 12)),
            ),
          const SizedBox(height: 8),
        ]),
      );

  Widget _homeBody() {
    if (loading && streams.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (failed && streams.isEmpty) {
      return _scrollRetry(tr('Could not load. Try again.'), _refresh);
    }
    final shown = [for (final s in streams) if (_visible(s)) s];
    final featured = shown.take(8).toList();
    final builders = <Widget Function()>[
      if (featured.isNotEmpty) ...[
        () => _section('Featured'),
        () => _stream(featured.first),
        if (featured.length > 1)
          () => SizedBox(
                height: 240,
                child: ListView.separated(
                  addAutomaticKeepAlives: false,
                  scrollDirection: Axis.horizontal,
                  clipBehavior: Clip.none,
                  itemCount: featured.length - 1,
                  separatorBuilder: (_, __) => const SizedBox(width: 10),
                  itemBuilder: (_, j) =>
                      _stream(featured[j + 1], width: 280),
                ),
              ),
      ],
      if (recentWatched.isNotEmpty) ...[
        () => _section('Continue watching'),
        () {
          final r = recentWatched.first;
          final live = streams.cast<Map?>().firstWhere(
              (s) => _str(s?['slug']) == _str(r['slug']),
              orElse: () => null);
          return Glass(
            radius: 18,
            padding: const EdgeInsets.all(10),
            onTap: () => _channel(_str(r['slug']), live),
            child: Row(children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: SizedBox(
                    width: 128,
                    height: 72,
                    child: _picture(
                        _str(live?['thumb'] ?? r['thumb']), Icons.live_tv,
                        cacheWidth: 360)),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(_str(r['slug']),
                          style: const TextStyle(fontWeight: FontWeight.w800)),
                      Text(
                          live != null
                              ? '🔴 LIVE · ${kickCount(_num(live['viewers']))} watching'
                              : _str(r['category']),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12)),
                    ]),
              ),
              const Icon(Icons.play_circle_fill, size: 34),
            ]),
          );
        },
      ],
      if (recentWatched.length > 1) ...[
        () => _section('Recently watched', action: 'Clear', onAction: () {
              setState(() => recentWatched = []);
              setPref('gamingRecent', '[]');
            }),
        () => SizedBox(
              height: 104,
              child: ListView.separated(
                addAutomaticKeepAlives: false,
                scrollDirection: Axis.horizontal,
                clipBehavior: Clip.none,
                itemCount: recentWatched.length - 1,
                separatorBuilder: (_, __) => const SizedBox(width: 12),
                itemBuilder: (_, j) {
                  final r = recentWatched[j + 1];
                  return GestureDetector(
                    onTap: () => _channel(_str(r['slug'])),
                    child: SizedBox(
                      width: 76,
                      child: Column(children: [
                        CircleAvatar(
                          radius: 28,
                          child: Text(_str(r['slug']).isEmpty
                              ? '?'
                              : _str(r['slug'])[0].toUpperCase()),
                        ),
                        const SizedBox(height: 4),
                        Text(_str(r['slug']),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 12)),
                        Text(_str(r['category']),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11)),
                      ]),
                    ),
                  );
                },
              ),
            ),
      ],
      () => _section(category == null
          ? 'Recommended live channels'
          : '${_str(category!['name'])} — live now'),
      () => Padding(
          padding: const EdgeInsets.only(bottom: 10), child: _filterBar()),
      if (shown.isEmpty)
        () => Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(tr('Nothing found'))),
      for (final s in shown) () => _stream(s),
      () => _showMore(),
      if (categories.isNotEmpty) ...[
        () => _section('Popular Categories', action: 'View all ›',
            onAction: () => setState(() {
                  tab = 'Browse';
                  browseTab = 'Categories';
                })),
        () => SizedBox(
              height: 150,
              child: ListView.separated(
                addAutomaticKeepAlives: false,
                scrollDirection: Axis.horizontal,
                clipBehavior: Clip.none,
                itemCount: categories.length,
                separatorBuilder: (_, __) => const SizedBox(width: 10),
                itemBuilder: (_, j) => _categoryCard(categories[j]),
              ),
            ),
      ] else if (catsFailed)
        () => _retry(tr('Could not load categories. Try again'), _loadCategories),
      () => _section('Popular Clips', action: 'View all ›',
          onAction: () => setState(() => tab = 'Clips')),
      () {
        final list = _shownClips('');
        if (list.isEmpty) {
          return clipsFailed
              ? _retry(tr('Could not load clips. Try again'), _loadClips)
              : Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(tr('Loading clips…')));
        }
        return SizedBox(
          height: 210,
          child: ListView.separated(
            addAutomaticKeepAlives: false,
            scrollDirection: Axis.horizontal,
            clipBehavior: Clip.none,
            itemCount: list.take(10).length,
            separatorBuilder: (_, __) => const SizedBox(width: 10),
            itemBuilder: (_, j) => _clipCard(list[j], width: 240),
          ),
        );
      },
    ];
    return ListView.builder(
      addAutomaticKeepAlives: false,
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
      itemCount: builders.length,
      itemBuilder: (_, i) => builders[i](),
    );
  }

  Widget _showMore() => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Center(
          child: _moreLoading
              ? const CircularProgressIndicator()
              : _noMore
                  ? Text(tr('No more live streams / could not load'),
                      style: const TextStyle(fontSize: 12))
                  : OutlinedButton(
                      onPressed: () => _loadMore(),
                      child: const Text('Show more live channels')),
        ),
      );

  // Parent groups: Worker categories carry no parent field, so known
  // non-game slugs are matched by name and the rest counts as Games.
  String _parentOf(Map c) {
    final p = _str(c['parent'] ?? c['type'] ?? c['group']).toLowerCase();
    if (p.isNotEmpty) return p;
    final slug = _str(c['slug']).toLowerCase();
    final name = _str(c['name']).toLowerCase();
    bool has(List<String> keys) =>
        keys.any((k) => slug.contains(k) || name.contains(k));
    if (has(['just-chatting', 'irl', 'pools', 'hot-tubs', 'travel', 'cooking', 'fitness', 'talk-shows', 'podcasts', 'asmr', 'beauty'])) return 'irl';
    if (has(['music', 'dj', 'singing', 'karaoke'])) return 'music';
    if (has(['gambling', 'slots', 'poker', 'casino', 'sports-betting', 'roulette', 'blackjack'])) return 'gambling';
    if (has(['creative', 'art', 'drawing', 'design', 'crafting', 'makers'])) return 'creative';
    if (has(['alternative', 'crypto', 'trading', 'stocks', 'politics', 'news', 'science', 'technology'])) return 'alternative';
    return 'games';
  }

  Widget _browseBody(String find) {
    return Column(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
        child: Wrap(spacing: 8, children: [
          for (final t in const ['Categories', 'Live channels', 'Clips'])
            ChoiceChip(
              label: Text(t),
              selected: browseTab == t,
              onSelected: (_) => setState(() => browseTab = t),
            ),
        ]),
      ),
      Expanded(
        child: browseTab == 'Live channels'
            ? _liveList(find)
            : browseTab == 'Clips'
                ? _clipsBody(find)
                : _browseCategories(find),
      ),
    ]);
  }

  Widget _browseCategories(String find) {
    // All-categories list once it loads; popular is the fallback
    // while page 1 is in flight / if subcategories fails.
    final source = allCats.isNotEmpty ? allCats : categories;
    var list = find.length >= 2 && foundCats.isNotEmpty
        ? [...foundCats]
        : [
            for (final c in source)
              if (find.isEmpty ||
                  _str(c['name']).toLowerCase().contains(find))
                c
          ];
    if (catParent != 'All categories') {
      list = [
        for (final c in list)
          if (_parentOf(c) == catParent.toLowerCase()) c
      ];
    }
    list.sort((a, b) => catSort == 'name'
        ? _str(a['name']).compareTo(_str(b['name']))
        : _num(b['viewers']).compareTo(_num(a['viewers'])));
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Wrap(spacing: 8, runSpacing: 4, children: [
          for (final p in const [
            'All categories',
            'Games',
            'IRL',
            'Music',
            'Gambling',
            'Creative',
            'Alternative'
          ])
            ChoiceChip(
              label: Text(p),
              selected: catParent == p,
              onSelected: (_) {
                setState(() => catParent = p);
                _loadAllCats();
              },
            ),
          ChoiceChip(
            label: const Text('Most viewers'),
            selected: catSort == 'viewers',
            onSelected: (_) => setState(() => catSort = 'viewers'),
          ),
          ChoiceChip(
            label: const Text('Name'),
            selected: catSort == 'name',
            onSelected: (_) => setState(() => catSort = 'name'),
          ),
        ]),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
        child: Text('Categories · ${list.length}',
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
      ),
      Expanded(
        child: list.isEmpty
            ? _scrollRetry(
                catsFailed || _allCatsFailed
                    ? tr('Could not load categories. Try again')
                    : tr('No category matches this filter. Try again'),
                () {
                  _loadCategories();
                  _loadAllCats();
                })
            : Column(children: [
                Expanded(
                    child: GridView.builder(
                addAutomaticKeepAlives: false,
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: gridCols(context, target: 115),
                  mainAxisSpacing: 12,
                  crossAxisSpacing: 10,
                  childAspectRatio: 0.72,
                ),
                itemCount: list.length,
                itemBuilder: (_, i) =>
                    _categoryCard(list[i], width: double.infinity),
                    )),
                if (find.isEmpty &&
                    _allCatsLast > _allCatsPage)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: OutlinedButton(
                      onPressed:
                          _allCatsBusy ? null : () => _loadAllCats(more: true),
                      child: Text(_allCatsBusy
                          ? tr('Loading…')
                          : tr('Show more categories')),
                    ),
                  ),
              ]),
      ),
    ]);
  }

  Widget _liveList(String find) {
    if (loading && streams.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (failed && streams.isEmpty) {
      return _scrollRetry(tr('Could not load. Try again.'), _refresh);
    }
    final shown = [
      for (final s in streams)
        if (_visible(s) &&
            (find.isEmpty ||
                '${_str(s['title'])} ${_str(s['slug'])} ${_catName(s)} ${_str(s['language'])}'
                    .toLowerCase()
                    .contains(find)))
          s
    ];
    return ListView.builder(
      addAutomaticKeepAlives: false,
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
      itemCount: shown.length + 2,
      itemBuilder: (_, i) {
        if (i == 0) {
          return Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: _filterBar());
        }
        if (i == shown.length + 1) {
          return shown.isEmpty
              ? Text(tr('Nothing found'))
              : _showMore();
        }
        return _stream(shown[i - 1]);
      },
    );
  }

  Widget _categoryBody(String find) {
    final c = category;
    if (c == null) return _browseBody(find);
    final name = _str(c['name']);
    final shown = [for (final s in streams) if (_visible(s)) s];
    final watching =
        shown.fold<num>(0, (a, s) => a + _num(s['viewers']));
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
      children: [
        // No Back button (Ruposh 2026-12-29): phone navigation
        // goes back; the header Browse chip leaves the category.
        Row(children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: SizedBox(
                width: 72,
                height: 96,
                child: _picture(_str(c['thumb']), Icons.sports_esports,
                    cacheWidth: 300)),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(name,
                  style: const TextStyle(
                      fontSize: 22, fontWeight: FontWeight.w800)),
              Text(
                  '${shown.length} live streams · ${kickCount(watching)} watching'),
              if (_parentOf(c).isNotEmpty)
                Chip(
                    label: Text(_parentOf(c).toUpperCase()),
                    visualDensity: VisualDensity.compact),
            ]),
          ),
        ]),
        const SizedBox(height: 10),
        Wrap(spacing: 8, children: [
          for (final t in const ['Live channels', 'Clips'])
            ChoiceChip(
              label: Text(t),
              selected: catTab == t,
              onSelected: (_) => setState(() => catTab = t),
            ),
        ]),
        const SizedBox(height: 8),
        if (catTab == 'Clips') ...[
          _clipBar(),
          const SizedBox(height: 8),
          ...() {
            final slug = _catSlug(c);
            final own = _catClips[slug];
            final list = own != null
                ? _shownClips(find, source: own)
                : _shownClips(find, categoryName: name);
            if (list.isEmpty) {
              return [
                Text(_catClipsBusy.contains(slug)
                    ? tr('Loading clips…')
                    : tr('No clips in this category')),
                TextButton(
                    onPressed: () => _loadCatClips(c),
                    child: Text(tr('Try again'))),
                TextButton(
                    onPressed: () => setState(() => tab = 'Clips'),
                    child: Text(tr('See all Popular Clips'))),
              ];
            }
            return [
              for (final clip in list) _clipCard(clip),
              if ((_catClipCursor[slug] ?? '').isNotEmpty)
                Center(
                  child: OutlinedButton(
                    onPressed: _catClipsBusy.contains(slug)
                        ? null
                        : () => _loadCatClips(c, more: true),
                    child: Text(tr('Show more clips')),
                  ),
                ),
            ];
          }(),
        ] else ...[
          _filterBar(),
          const SizedBox(height: 8),
          Text('Live channels · ${shown.length}',
              style:
                  const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
          const SizedBox(height: 8),
          if (loading && shown.isEmpty)
            const Center(child: CircularProgressIndicator())
          else if (failed && shown.isEmpty)
            _retry(tr('Could not load. Try again.'), _load)
          else if (shown.isEmpty)
            Text(tr('No one is live in this category right now'))
          else ...[
            for (final s in shown) _stream(s),
            _showMore(),
          ],
        ],
      ],
    );
  }

  Widget _followingBody(String find) => ValueListenableBuilder<List<String>>(
        valueListenable: follows,
        builder: (_, f, __) {
          final mine = [
            for (final slug in f)
              if (find.isEmpty || slug.toLowerCase().contains(find)) slug
          ];
          if (f.isEmpty) {
            return ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.all(14),
              children: [
                const Text('No favorite streamers yet. '
                    'Follow a channel and it will show here.'),
                const SizedBox(height: 10),
                FilledButton(
                    onPressed: () => setState(() => tab = 'Browse'),
                    child: const Text('Browse channels')),
              ],
            );
          }
          final live = [
            for (final s in streams)
              if (_visible(s) && mine.contains(_str(s['slug']))) s
          ];
          final liveSlugs = {for (final s in live) _str(s['slug'])};
          final offline = [
            for (final slug in mine)
              if (!liveSlugs.contains(slug)) slug
          ];
          return ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
            children: [
              if (mine.isEmpty) Text(tr('Nothing found')),
              if (live.isNotEmpty) ...[
                _section('Live Now'),
                for (final s in live) _stream(s),
              ],
              _section('Upcoming'),
              Text(
                  tr('The upcoming schedule cannot be loaded from here — open the channel and see the Schedule tab.'),
                  style: const TextStyle(fontSize: 12)),
              if (offline.isNotEmpty) ...[
                _section('Offline'),
                for (final slug in offline)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: CircleAvatar(
                        child: Text(slug.isEmpty
                            ? '?'
                            : slug[0].toUpperCase())),
                    title: Text(slug),
                    subtitle: const Text('Offline'),
                    trailing: TextButton(
                      onPressed: () => toggleFollow(slug),
                      child: const Text('Unfollow'),
                    ),
                    onTap: () => _channel(slug),
                  ),
              ],
              if (live.isNotEmpty)
                for (final s in live)
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton(
                      onPressed: () => toggleFollow(_str(s['slug'])),
                      child: Text('Unfollow ${_str(s['slug'])}'),
                    ),
                  ),
            ],
          );
        },
      );

  Widget _clipsBody(String find) {
    final shown = _shownClips(find);
    if (clipsFailed && shown.isEmpty) {
      return _scrollRetry(tr('Could not load clips. Try again'), _loadClips);
    }
    return ListView.builder(
      addAutomaticKeepAlives: false,
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
      itemCount: shown.isEmpty ? 3 : shown.length + 2,
      itemBuilder: (_, i) {
        if (i == 0) return _section('Popular Clips');
        if (i == 1) {
          return Padding(
              padding: const EdgeInsets.only(bottom: 10), child: _clipBar());
        }
        if (shown.isEmpty) {
          return clipsLoaded
              ? _retry(tr('No clips yet. Try again'), _loadClips)
              : const Center(child: CircularProgressIndicator());
        }
        return _clipCard(shown[i - 2]);
      },
    );
  }

  Widget _leaderboardsBody() {
    final live = [for (final s in streams) if (_visible(s)) s]
      ..sort((a, b) => _num(b['viewers']).compareTo(_num(a['viewers'])));
    final cats = [...categories]
      ..sort((a, b) => _num(b['viewers']).compareTo(_num(a['viewers'])));
    final watching = live.fold<num>(0, (a, s) => a + _num(s['viewers']));
    Widget stat(String label, String value) => Expanded(
          child: Glass(
            radius: 16,
            padding: const EdgeInsets.all(12),
            child: Column(children: [
              Text(value,
                  style: const TextStyle(
                      fontSize: 18, fontWeight: FontWeight.w800)),
              Text(label,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 11)),
            ]),
          ),
        );
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
      children: [
        _section('Leaderboards'),
        Row(children: [
          stat('Live streams now',
              liveTotal == null ? '${live.length} loaded' : kickCount(liveTotal!)),
          const SizedBox(width: 8),
          stat('Watching (loaded)', kickCount(watching)),
          const SizedBox(width: 8),
          stat('Top categories', '${cats.length}'),
        ]),
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 10),
          child: Text(
              'Gift leaderboards are per channel — open a channel and check About. '
              'A global gifted ranking needs a Kick login.',
              style: TextStyle(fontSize: 12)),
        ),
        Wrap(spacing: 8, children: [
          for (final t in const ['Top live channels', 'Top categories'])
            ChoiceChip(
              label: Text(t),
              selected: lbTab == t,
              onSelected: (_) => setState(() => lbTab = t),
            ),
        ]),
        const SizedBox(height: 8),
        if (loading && live.isEmpty)
          const Center(child: CircularProgressIndicator())
        else if (lbTab == 'Top categories')
          for (var i = 0; i < cats.length; i++)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: CircleAvatar(child: Text('${i + 1}')),
              title: Text(_str(cats[i]['name'])),
              subtitle:
                  Text('${kickCount(_num(cats[i]['viewers']))} watching'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => _openCategory(cats[i]),
            )
        else
          for (var i = 0; i < live.length; i++)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: CircleAvatar(child: Text('${i + 1}')),
              title: Text(_str(live[i]['slug'])),
              subtitle: Text(
                  '${_catName(live[i])} · ${kickCount(_num(live[i]['viewers']))} viewers',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => _channel(_str(live[i]['slug']), live[i]),
            ),
        if (lbTab == 'Top categories' && cats.isEmpty && !loading)
          _retry(tr('Could not load categories. Try again'), _loadCategories),
        if (live.isEmpty && !loading)
          _retry(tr('Could not load leaderboard. Try again'), _refresh),
      ],
    );
  }

  Widget _eventsBody() => ValueListenableBuilder<List<String>>(
        valueListenable: follows,
        builder: (_, f, __) {
          final live = [
            for (final s in streams)
              if (_visible(s) && f.contains(_str(s['slug']))) s
          ];
          return ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
            children: [
              _section('Events'),
              const Text('From channels you follow',
                  style: TextStyle(fontSize: 12)),
              const SizedBox(height: 8),
              if (f.isEmpty) ...[
                Text(tr(
                    'You follow no one, so there is no source to show upcoming events from.')),
                const SizedBox(height: 10),
                FilledButton(
                    onPressed: () => setState(() => tab = 'Following'),
                    child: Text(tr('Go to Following'))),
              ] else ...[
                if (live.isNotEmpty) ...[
                  _section('Live Now'),
                  for (final s in live) _stream(s),
                ],
                _section('Upcoming streams'),
                Text(tr(
                    'The source for upcoming events is not available right now — open a channel and see the Schedule tab. Nothing is being made up.')),
                const SizedBox(height: 10),
                OutlinedButton(
                    onPressed: _refresh, child: Text(tr('Try again'))),
              ],
            ],
          );
        },
      );

  Widget _searchBody(String find) {
    if (find.length < 3) {
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
        children: [
          const Text('Type at least 3 letters to search Gaming Arena.'),
          if (recentSearches.isNotEmpty) ...[
            _section('Recent searches', action: 'Clear', onAction: () {
              setState(() => recentSearches = []);
              setPref('gamingSearches', '[]');
            }),
            Wrap(spacing: 8, runSpacing: 4, children: [
              for (final q in recentSearches)
                ActionChip(
                  label: Text(q),
                  onPressed: () {
                    _searchCtl.text = q;
                    _find.value = q.toLowerCase();
                    _searchCategories(q);
                  },
                ),
            ]),
          ],
          if (categories.isNotEmpty) ...[
            _section('Trending'),
            SizedBox(
              height: 150,
              child: ListView.separated(
                addAutomaticKeepAlives: false,
                scrollDirection: Axis.horizontal,
                clipBehavior: Clip.none,
                itemCount: categories.length,
                separatorBuilder: (_, __) => const SizedBox(width: 10),
                itemBuilder: (_, j) => _categoryCard(categories[j]),
              ),
            ),
          ],
        ],
      );
    }
    final live = [
      for (final s in streams)
        if (_visible(s) &&
            '${_str(s['title'])} ${_str(s['slug'])} ${_catName(s)}'
                .toLowerCase()
                .contains(find))
          s
    ];
    final channelSlugs = <String>{
      for (final s in live) _str(s['slug']),
      for (final s in foundChannels) _str(s['slug']),
      if (RegExp(r'^[a-z0-9_-]+$').hasMatch(find)) find,
    }.where((e) => e.isNotEmpty).toList();
    final foundBySlug = {
      for (final s in foundChannels) _str(s['slug']).toLowerCase(): s
    };
    final catSeen = <String>{};
    final cats = <Map>[];
    for (final c in [
      ...foundCats,
      for (final c in categories)
        if (_str(c['name']).toLowerCase().contains(find)) c
    ]) {
      if (catSeen.add('${c['id']}|${_str(c['name']).toLowerCase()}')) {
        cats.add(c);
      }
    }
    final empty = live.isEmpty && cats.isEmpty && channelSlugs.isEmpty;
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
      children: [
        Wrap(spacing: 8, children: [
          for (final t in const ['All', 'Channels', 'Live Now', 'Categories'])
            ChoiceChip(
              label: Text(t),
              selected: searchTab == t,
              onSelected: (_) => setState(() => searchTab = t),
            ),
        ]),
        if (empty) ...[
          const SizedBox(height: 16),
          Text('No results for "$find"'),
          TextButton(
              onPressed: () {
                _searchCategories(find);
                _refresh();
              },
              child: Text(tr('Try again'))),
        ],
        if (searchTab == 'All' || searchTab == 'Channels') ...[
          if (channelSlugs.isNotEmpty) _section('Channels'),
          for (final slug in channelSlugs)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: CircleAvatar(
                  child: Text(slug[0].toUpperCase())),
              title: Text(slug),
              subtitle: Text(
                  live.any((s) => _str(s['slug']) == slug) ||
                          foundBySlug[slug.toLowerCase()]?['live'] == true
                      ? '🔴 Live now'
                      : _str(foundBySlug[slug.toLowerCase()]?['category'])
                              .isNotEmpty
                          ? _str(
                              foundBySlug[slug.toLowerCase()]?['category'])
                          : 'Channel'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () {
                _saveSearch(find);
                _channel(slug);
              },
            ),
        ],
        if (searchTab == 'All' || searchTab == 'Live Now') ...[
          if (live.isNotEmpty) _section('Live Now'),
          for (final s in live) _stream(s),
        ],
        if (searchTab == 'All' || searchTab == 'Categories') ...[
          if (cats.isNotEmpty) _section('Categories'),
          for (final c in cats)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: SizedBox(
                    width: 44,
                    height: 56,
                    child: _picture(_str(c['thumb']), Icons.sports_esports,
                        cacheWidth: 200)),
              ),
              title: Text(_str(c['name'])),
              subtitle: c['viewers'] is num
                  ? Text('${kickCount(_num(c['viewers']))} watching')
                  : null,
              trailing: const Icon(Icons.chevron_right),
              onTap: () => _openCategory(c),
            ),
        ],
      ],
    );
  }

  /// Infinite scroll (2026-12-31): near the bottom of the
  /// vertical list, load the next page of whatever surface is
  /// showing. Every loader keeps its own busy/end guard and
  /// dedupe; finite surfaces (search results, Following list
  /// itself) simply stop when their source ends.
  bool _onScrollEnd(ScrollNotification n, String find) {
    if (n.metrics.axis != Axis.vertical) return false;
    if (n.metrics.pixels < n.metrics.maxScrollExtent - 900) {
      return false;
    }
    final searching = find.isNotEmpty &&
        (tab == 'Home' || tab == 'Leaderboards' || tab == 'Events');
    if (searching) {
      _loadMore(quiet: true);
    } else if (tab == 'Browse' && browseTab == 'Categories') {
      if (find.isEmpty) _loadAllCats(more: true);
    } else if (tab == 'Browse' && browseTab == 'Clips') {
      _loadClips(more: true);
    } else if (tab == 'Clips') {
      _loadClips(more: true);
    } else if (tab == 'Category' && catTab == 'Clips') {
      final c = category;
      if (c != null) _loadCatClips(c, more: true);
    } else if (tab == 'Leaderboards' &&
        lbTab == 'Top categories') {
      // Popular categories are one finite list; nothing to page.
    } else {
      // Home / Browse live / Category live / Following / Events /
      // Leaderboards live: next page of live streams.
      _loadMore(quiet: true);
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    return Column(children: [
      _header(pad),
      Expanded(
        child: RefreshIndicator(
          onRefresh: _refresh,
          child: ValueListenableBuilder<String>(
            valueListenable: _find,
            builder: (_, find, __) {
              final searching = find.isNotEmpty &&
                  (tab == 'Home' || tab == 'Leaderboards' || tab == 'Events');
              final body = searching
                  ? _searchBody(find)
                  : switch (tab) {
                      'Browse' => _browseBody(find),
                      'Following' => _followingBody(find),
                      'Clips' => _clipsBody(find),
                      'Leaderboards' => _leaderboardsBody(),
                      'Events' => _eventsBody(),
                      'Category' => _categoryBody(find),
                      _ => _homeBody(),
                    };
              return NotificationListener<ScrollNotification>(
                onNotification: (n) => _onScrollEnd(n, find),
                child: body,
              );
            },
          ),
        ),
      ),
    ]);
  }
}
