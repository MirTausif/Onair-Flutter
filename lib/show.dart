import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import 'adult.dart';
import 'ai.dart';
import 'cast.dart';
import 'bridge.dart';
import 'show_fetch.dart';
import 'theme.dart';

/// Plain JSON GET (sports.dart uses this). No token parameter: none
/// was ever attached, and API keys live in the Worker, not in the
/// app (part 97) — a dead auth-looking parameter only misleads.
Future<dynamic> getJson(Uri url) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
  try {
    final req = await client.getUrl(url);
    final res = await req.close().timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) throw HttpException('${res.statusCode}');
    // Bounded body (youtube.dart pattern): 4 MB cap + whole-body
    // deadline, so a hostile/slow-drip reply cannot OOM or hang.
    final buf = StringBuffer();
    var bytes = 0;
    final watch = Stopwatch()..start();
    await for (final chunk
        in res.transform(utf8.decoder).timeout(const Duration(seconds: 15))) {
      bytes += chunk.length;
      if (bytes > 4 * 1024 * 1024) throw const HttpException('too large');
      if (watch.elapsed > const Duration(seconds: 30)) {
        throw const HttpException('too slow');
      }
      buf.write(chunk);
    }
    return jsonDecode(buf.toString());
  } finally {
    client.close(force: true);
  }
}

// Platforms (part 26, old OTT_LIST) and Indian platforms (part 27)
// live in show_fetch.dart: platformNames / indianPlatformNames.

/// Old Show chip rail, in old order (phone videos 2026-12-23):
/// Trending / Movies / Series / Anime / Asian / Drama Rush / Deshi /
/// Genres / 18+ Adult / Cast. Each chip swaps the rows below it.
const _chips = [
  'Trending', 'Movies', 'Series', 'Anime', 'Asian', 'Drama Rush',
  'Deshi', 'Genres', '18+ Adult', 'Cast',
];

/// Poster with guard (parts 9/25): a bad/empty poster URL never goes
/// to Image.network (it throws on ''), the card shows a plain box.
/// A poster that 404s at load time falls through to the next source's
/// poster ([fallbacks]) instead of a dead box while another catalogue
/// site has a working one; only when every candidate fails is the
/// plain box shown, never a broken image.
Widget _posterImage(BuildContext context, String url,
    {double? width,
    double? height,
    int cacheWidth = 342,
    List<String> fallbacks = const []}) {
  return _PosterWithFallback(url,
      width: width, height: height, cacheWidth: cacheWidth,
      fallbacks: fallbacks);
}

/// Same guarded poster for other screens (global search showed a
/// dead icon when the card poster 404'd even though a source
/// poster worked — never blindly drop a poster).
Widget showPosterImage(BuildContext context, String url,
        {double? width,
        double? height,
        int cacheWidth = 342,
        List<String> fallbacks = const []}) =>
    _posterImage(context, url,
        width: width, height: height, cacheWidth: cacheWidth,
        fallbacks: fallbacks);

class _PosterWithFallback extends StatefulWidget {
  const _PosterWithFallback(this.url,
      {this.width, this.height, this.cacheWidth = 342,
      this.fallbacks = const []});
  final String url;
  final double? width;
  final double? height;
  final int cacheWidth;
  final List<String> fallbacks;
  @override
  State<_PosterWithFallback> createState() => _PosterWithFallbackState();
}

class _PosterWithFallbackState extends State<_PosterWithFallback> {
  int _index = 0;
  bool _advancing = false;
  // Cached: the getter rebuilt a Set+list on every build of every
  // poster card (scroll rebuilds included).
  late List<String> _candidates = _compute();

  List<String> _compute() {
    final seen = <String>{};
    return [
      for (final u in [widget.url, ...widget.fallbacks])
        if (!badPoster(u) && seen.add(u)) u,
    ];
  }

  @override
  void didUpdateWidget(_PosterWithFallback old) {
    super.didUpdateWidget(old);
    // New fallbacks (detail sources arriving) also reset: a state
    // that had exhausted the old candidate list stayed a dead box
    // even though a working poster had just been supplied.
    // Full compare: same length + same first but a changed later
    // fallback kept the stale candidate list (dead box while a
    // working poster had been supplied).
    var sameFallbacks = old.fallbacks.length == widget.fallbacks.length;
    if (sameFallbacks) {
      for (var i = 0; i < old.fallbacks.length; i++) {
        if (old.fallbacks[i] != widget.fallbacks[i]) {
          sameFallbacks = false;
          break;
        }
      }
    }
    if (old.url != widget.url || !sameFallbacks) {
      _index = 0;
      _candidates = _compute();
    }
  }

  @override
  Widget build(BuildContext context) {
    final candidates = _candidates; // cached, see field
    Widget box() => Container(
          width: widget.width,
          height: widget.height,
          alignment: Alignment.center,
          color:
              Theme.of(context).colorScheme.onSurface.withValues(alpha: .07),
          child: const Icon(Icons.movie_outlined, size: 36),
        );
    if (_index >= candidates.length) return box();
    return Image.network(candidates[_index],
        width: widget.width,
        height: widget.height,
        cacheWidth: widget.cacheWidth,
        fit: BoxFit.cover,
        // Keep the last good frame while the next candidate loads
        // (fallback advance / TMDB swap flashed a blank box), and
        // show the plain box instead of empty space while the
        // first poster is still downloading on a recycled card.
        gaplessPlayback: true,
        frameBuilder: (_, child, frame, __) =>
            frame == null ? box() : child,
        errorBuilder: (_, __, ___) {
          // Advance after this frame: setState inside errorBuilder
          // (called during build) would throw.
          if (!_advancing) {
            _advancing = true;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              _advancing = false;
              if (mounted) setState(() => _index++);
            });
          }
          return box();
        });
  }
}

class ShowScreen extends StatefulWidget {
  const ShowScreen({super.key});
  @override
  State<ShowScreen> createState() => _ShowScreenState();
}

class _ShowScreenState extends State<ShowScreen> {
  ShowCatalogue? cat;
  String? error;
  String chip = 'Trending';
  String dramaSub = 'All';
  bool searchOpen = false;
  String searchKind = 'Movie / Series';
  String query = '';
  List<ContinueEntry> cont = [];
  final searchBox = TextEditingController();
  Timer? _searchDebounce;
  // build() caches: search() scans every catalogue source and the
  // continue row searched per entry — both reran on every rebuild
  // (chip tap, gate toggle, each keystroke's setState).
  String _searchKey = '';
  List<ShowItem> _searchCache = const [];
  final Map<String, ShowItem?> _contCache = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    searchBox.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => error = null);
    try {
      final c = await ShowCatalogue.load();
      final cw = await loadContinue();
      if (mounted) {
        setState(() {
          cat = c;
          cont = cw;
        });
      }
    } catch (e) {
      debugPrint('Show catalogue failed: $e');
      if (mounted) setState(() => error = 'Catalogue লোড হয়নি');
    }
  }

  void _note(String text) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
        SnackBar(content: Text(text), behavior: SnackBarBehavior.floating));

  void _open(ShowItem item,
      {String preferredSite = '', bool deepto = false, int episode = 1}) {
    // Deepto exception however opened: a Deepto source in the card means
    // Deepto-first + MLBD/MLSBD backup only (part 14).
    final isDeepto =
        deepto || item.sources.any((s) => s.site == 'deeptoplay');
    Navigator.of(context)
        .push(MaterialPageRoute<void>(
            builder: (_) => ShowDetail(item,
                preferredSite: preferredSite,
                deeptoPlay: isDeepto,
                initialEpisode: episode)))
        .then((_) => loadContinue().then((cw) {
              if (mounted) setState(() => cont = cw);
            }));
  }

  List<ShowItem> _b(
          {String type = '', String site = '', String word = '', int skip = 0}) =>
      cat?.browse(type: type, site: site, word: word, skip: skip, limit: 24) ??
      const [];

  /// Rows under the selected chip, old headings in old order.
  /// Empty rows are hidden instead of old empty placeholder boxes.
  List<(String, List<ShowItem>)> get _sections {
    final all = switch (chip) {
      'Movies' => [
          ('Popular Movies', _b(type: 'movie')),
          ('Top Rated Movies', _b(type: 'movie', skip: 24)),
          ('Hollywood Blockbusters', _b(type: 'movie', skip: 48)),
          ('Bangla Movies', _b(type: 'movie', word: 'bangla')),
          ('Tamil Movies', _b(type: 'movie', word: 'tamil')),
          ('Telugu Movies', _b(type: 'movie', word: 'telugu')),
        ],
      'Series' => [
          ('Popular Series', _b(type: 'tv')),
          ('Top Rated Series', _b(type: 'tv', skip: 24)),
        ],
      'Anime' => [
          ('Trending', _b(site: 'anix')),
          ('This Season', _b(site: 'anix', skip: 24)),
          ('Popular', _b(site: 'anix', skip: 48)),
          ('Top Rated', _b(site: 'anix', skip: 72)),
          ('Upcoming', _b(site: 'anix', skip: 96)),
          ('Movies', _b(site: 'anix', type: 'movie')),
        ],
      'Asian' => [
          ('K-Drama', _b(word: 'korean')),
          ('C-Drama', _b(word: 'chinese')),
          ('Japanese Dramas', _b(word: 'japanese')),
          ('Malaysian Entertainment', _b(word: 'malaysian')),
          ('Korean Cinema', _b(type: 'movie', word: 'korean')),
          ('Taiwanese Dramas', _b(word: 'taiwan')),
        ],
      'Drama Rush' => [
          (
            'Drama Rush',
            _b(word: dramaSub == 'All' ? 'drama' : dramaSub.toLowerCase())
          ),
        ],
      'Deshi' => [
          ('Bangla Movies', _b(word: 'bangla')),
        ],
      'Genres' => [
          for (final g in const [
            'Action', 'Comedy', 'Adventure', 'Animation', 'Crime',
            'Horror', 'Romance', 'Sci-Fi', 'Thriller', 'Drama',
          ])
            (g, _b(word: g.toLowerCase())),
        ],
      _ => [
          ('Trending Now', _b()),
          ('Airing Now', _b(type: 'tv')),
          ('Upcoming Movies', _b(type: 'movie', skip: 24)),
        ],
    };
    return [for (final r in all) if (r.$2.isNotEmpty) r];
  }

  /// Old row heading: title + chevron, tap opens the full grid page
  /// (with its own in-row search) like old Airing Now / Platforms.
  Widget _heading(String text, {VoidCallback? onTap}) => Padding(
        padding: const EdgeInsets.fromLTRB(0, 22, 0, 10),
        child: GestureDetector(
          onTap: onTap,
          behavior: HitTestBehavior.opaque,
          child: Row(children: [
            Expanded(
              child: Text(text,
                  style: const TextStyle(
                      fontSize: 18, fontWeight: FontWeight.w700)),
            ),
            if (onTap != null) const Icon(Icons.chevron_right, size: 20),
          ]),
        ),
      );

  void _openRowPage(String title, List<ShowItem> items) {
    pushOnce(
        context,
        MaterialPageRoute<void>(
            builder: (_) => _RowPage(title, items,
                onOpen: (item) => _open(item,
                    preferredSite:
                        item.sources.isEmpty ? '' : item.sources.first.site))));
  }

  Widget _posterCard(ShowItem item,
      {double width = 120, VoidCallback? onTap}) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final VoidCallback tap = onTap ??
        () => _open(item,
            preferredSite:
                item.sources.isEmpty ? '' : item.sources.first.site);
    return PosterSemantics(
      label: '${item.title}'
          '${item.year.isEmpty ? '' : ', ${item.year}'}'
          '${item.season > 0 ? ', Season ${item.season}' : ''}',
      onTap: tap,
      child: GestureDetector(
      onTap: tap,
      child: SizedBox(
        width: width,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: Stack(children: [
              _posterImage(context, item.poster,
                  width: width,
                  height: width * 1.5,
                  fallbacks: [for (final s in item.sources) s.poster]),
              if (item.dub)
                Positioned(
                  left: 6,
                  top: 6,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                        color: Colors.black87,
                        borderRadius: BorderRadius.circular(6)),
                    child: const Text('DUB',
                        style: TextStyle(
                            color: Colors.white,
                            fontSize: 10,
                            fontWeight: FontWeight.w800)),
                  ),
                ),
              Positioned(
                left: 6,
                bottom: 6,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                      color: Colors.black54,
                      borderRadius: BorderRadius.circular(6)),
                  child: Text(item.primarySite,
                      style:
                          const TextStyle(color: Colors.white, fontSize: 10)),
                ),
              ),
            ]),
          ),
          const SizedBox(height: 6),
          Text(item.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style:
                  const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
          Text(
              '${item.year}${item.season > 0 ? ' · Season ${item.season}' : ''} · ${item.sources.length} sources',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: muted)),
        ]),
      ),
      ),
    );
  }

  /// Row height for a 120dp poster card: 180 poster + 6 gap +
  /// 2-line title + 1-line meta, text part growing with font size.
  /// Fixed 232 clipped the meta at textScale 1.3 (needs ~243).
  double _rowHeight(BuildContext context) =>
      186 + 46 * fontGrow(context);

  /// Grid aspect from the real cell width: poster is width*1.5
  /// tall, so a fixed 0.52 aspect overflowed whenever the cell was
  /// narrower than the card's fixed 110 width (320/360dp portrait:
  /// cell ~92-104dp, card needed ~215dp, cell gave ~177-200dp).
  double _posterAspect(BuildContext context, int cols, double pad) {
    final cell =
        (MediaQuery.sizeOf(context).width - pad - (cols - 1) * 10) / cols;
    return cell / (cell * 1.5 + 6 + 44 * fontGrow(context));
  }

  double _posterCellWidth(BuildContext context, int cols, double pad) =>
      (MediaQuery.sizeOf(context).width - pad - (cols - 1) * 10) / cols;

  Widget _posterRow(List<ShowItem> items) {
    if (items.isEmpty) return const Text('কিছু পাওয়া যায়নি');
    return SizedBox(
      height: _rowHeight(context),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        cacheExtent: 400,
        itemCount: items.length,
        separatorBuilder: (_, __) => const SizedBox(width: 10),
        itemBuilder: (_, i) =>
            RepaintBoundary(child: _posterCard(items[i])),
      ),
    );
  }

  Widget _hero() {
    final items = _b();
    if (items.isEmpty) return const SizedBox(height: 8);
    final m = items.first;
    // excludeChild:false — the inner Details button stays reachable.
    return PosterSemantics(
      label: m.title,
      onTap: () => _open(m),
      excludeChild: false,
      child: GestureDetector(
      onTap: () => _open(m),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(22),
        child: SizedBox(
          // Landscape: 220 hero + header left almost no row visible.
          height: MediaQuery.sizeOf(context).width > 600 ? 180 : 220,
          child: Stack(fit: StackFit.expand, children: [
            _posterImage(context, m.poster,
                cacheWidth: 780,
                fallbacks: [for (final s in m.sources) s.poster]),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                    begin: Alignment.center,
                    end: Alignment.bottomCenter,
                    colors: [Colors.transparent, Colors.black87]),
              ),
            ),
            Positioned(
              left: 16,
              right: 16,
              bottom: 14,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (m.primarySite.isNotEmpty)
                    Text(m.primarySite,
                        style: const TextStyle(
                            color: Colors.white70, fontSize: 12)),
                  Text(m.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 22,
                          fontWeight: FontWeight.w800)),
                  const SizedBox(height: 8),
                  FilledButton(
                      style: FilledButton.styleFrom(
                          backgroundColor: Colors.white,
                          foregroundColor: Colors.black),
                      onPressed: () => _open(m),
                      child: const Text('Details')),
                ],
              ),
            ),
          ]),
        ),
      ),
      ),
    );
  }

  Future<void> _openPlatform(String name) async {
    final c = cat;
    if (c == null) return;
    // Ullu/ALTT/Kooku/PrimeShots: adult platforms, 18+ gate first
    // (part 27); their titles come from the gated adult lane.
    // Gate state is read for every platform: with 18+ on,
    // adult-flagged titles also belong on their own platform
    // page (Hoichoi/Netflix/Prime), not nowhere.
    // Gate truly open (18+ ON + PIN entered), not the raw pref:
    // reading adult18 alone let a PIN-locked user straight into
    // Ullu/ALTT titles and adult-flagged rows on other platforms.
    final adult = AdultGate.open;
    if (adultPlatforms.contains(name) && !adult) {
      _note(AdultGate.enabled.value
          ? '$name 18+ platform — Adult tab-এ PIN দিন'
          : '$name 18+ platform — Settings থেকে Adult 18+ চালু করুন');
      return;
    }
    final items = c.platformItems(name, adult: adult);
    if (!mounted) return;
    pushOnce(context, MaterialPageRoute<void>(
        builder: (_) => _PlatformPage(name, items, c,
            deepto: name == 'Deepto Play')));
  }

  /// Old platform tile: square logo box with the name under it.
  /// Exact platform logo assets are not in the Flutter bundle yet
  /// (only indian-logos.js), so the box holds a letter placeholder,
  /// never a poster/photo as a logo.
  Widget _platformChip(String name) => SizedBox(
        width: 84,
        child: GestureDetector(
          onTap: () => _openPlatform(name),
          child: Column(children: [
            Glass(
              radius: 18,
              padding: const EdgeInsets.all(6),
              child: SizedBox(
                height: 52,
                child: Center(
                  child: Text(name[0].toUpperCase(),
                      style: const TextStyle(
                          fontSize: 24, fontWeight: FontWeight.w800)),
                ),
              ),
            ),
            const SizedBox(height: 4),
            Text(name,
                maxLines: 1,
                textAlign: TextAlign.center,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11)),
          ]),
        ),
      );

  void _openPlatformsPage() {
    final names = <String>{
      ...platformNames,
      ...indianPlatformNames,
    }.toList();
    pushOnce(
        context,
        MaterialPageRoute<void>(
            builder: (_) => Scaffold(
                  appBar: AppBar(title: const Text('Platforms')),
                  body: GridView.builder(
                    padding: const EdgeInsets.all(14),
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 3,
                      mainAxisSpacing: 14,
                      crossAxisSpacing: 14,
                      childAspectRatio: 0.92,
                    ),
                    itemCount: names.length,
                    itemBuilder: (_, i) =>
                        Align(child: _platformChip(names[i])),
                  ),
                )));
  }

  /// Old coloured chip pill (flame Trending, pink 18+ Adult, ...).
  Widget _chipPill(String name) {
    final (icon, color) = switch (name) {
      'Trending' => (Icons.local_fire_department, Colors.deepOrange),
      'Movies' => (Icons.movie_outlined, Colors.amber),
      'Series' => (Icons.tv_outlined, Colors.deepPurple),
      'Anime' => (Icons.animation, Colors.pink),
      'Asian' => (Icons.language, Colors.orange),
      'Drama Rush' => (Icons.bolt, Colors.deepOrange),
      'Deshi' => (Icons.flag_outlined, Colors.green),
      'Genres' => (Icons.grid_view_outlined, Colors.blue),
      '18+ Adult' => (Icons.lock_outline, Colors.pink),
      _ => (Icons.person_outline, Colors.teal),
    };
    final selected = chip == name;
    return GestureDetector(
      onTap: () {
        if (name == 'Cast') {
          // Old Cast chip opened the Cast page; it used to only
          // show a snackbar here (dead control).
          pushOnce(
              context,
              MaterialPageRoute<void>(
                  builder: (_) =>
                      const Scaffold(body: CastScreen(showBack: true))));
        } else {
          setState(() => chip = name);
        }
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        decoration: BoxDecoration(
          color: selected
              ? color
              : Theme.of(context)
                  .colorScheme
                  .onSurface
                  .withValues(alpha: .08),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon,
              size: 16,
              color: selected ? Colors.white : color),
          const SizedBox(width: 6),
          Text(name,
              style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: selected ? Colors.white : null)),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    if (error != null) {
      return Center(
          child: TextButton(onPressed: _load, child: Text('$error\nRetry')));
    }
    if (cat == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final String sKey = '${identityHashCode(cat)}|${query.trim()}|$searchKind';
    if (_searchKey != sKey) {
      _searchKey = sKey;
      final found =
          query.trim().isEmpty ? const <ShowItem>[] : cat!.search(query);
      // Old search-kind dropdown: Anime keeps only anime-source
      // cards; adult kinds never search the Show catalogue here,
      // they route through the gated Adult hub (see dropdown).
      _searchCache = switch (searchKind) {
        'Anime' => [
            for (final i in found)
              if (i.sources.any((x) => x.isAnime)) i
          ],
        // Adult web series live in the catalogue on Ullu/ALTT/…:
        // search the typed query, keep only adult-platform sources.
        'Adult Web Series' => [
            for (final i in found)
              if (i.sources.any((x) =>
                  x.adult || adultPlatforms.contains(x.siteName)))
                i
          ],
        'JAV' || 'Adult Content' => const <ShowItem>[],
        _ => found,
      };
    }
    final results = _searchCache;
    final sections = chip == '18+ Adult' ? const [] : _sections;
    // Adult-platform continue entries stay hidden while the gate is
    // OFF or PIN-locked (title + poster would leak on the Show tab).
    final visibleCont = AdultGate.open
        ? cont
        : [
            for (final e in cont)
              if (!adultPlatforms
                  .any((p) => p.toLowerCase() == e.site.toLowerCase()))
                e
          ];
    // CustomScrollView + SliverGrid: the search GridView was
    // shrinkWrap inside a ListView, building all 60 poster cards
    // (and decoding 60 posters) on every keystroke.
    return CustomScrollView(
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(14, pad.top + 14, 14, 0),
          sliver: SliverList.list(children: [
        Row(children: [
          const Expanded(
            child: Text('Show',
                style: TextStyle(fontSize: 30, fontWeight: FontWeight.w800)),
          ),
          IconButton(
            tooltip: 'Downloads',
            icon: const Icon(Icons.download_outlined),
            onPressed: () => pushOnce(context,
                MaterialPageRoute<void>(
                    builder: (_) => const DownloadsScreen())),
          ),
          IconButton(
            tooltip: 'Search',
            icon: Icon(searchOpen ? Icons.close : Icons.search),
            onPressed: () => setState(() {
              searchOpen = !searchOpen;
              if (!searchOpen) {
                query = '';
                searchBox.clear();
              }
            }),
          ),
        ]),
        if (searchOpen || query.trim().isNotEmpty) ...[
          const SizedBox(height: 10),
          Row(children: [
            Expanded(
              child: TextField(
                controller: searchBox,
                autofocus: searchOpen,
                textInputAction: TextInputAction.search,
                onSubmitted: (v) {
                  final q = v.trim();
                  if (q.isEmpty || !AdultGate.open) return;
                  if (searchKind == 'JAV') {
                    pushOnce(context, MaterialPageRoute<void>(
                        builder: (_) => JavHubScreen(initialQuery: q)));
                  } else if (searchKind == 'Adult Content') {
                    pushOnce(context, MaterialPageRoute<void>(
                        builder: (_) => WesternScreen(initialQuery: q)));
                  }
                },
                // Debounced: cat.search scans every catalogue source
                // synchronously in build, so each keystroke paid a full
                // scan for a query the next keystroke replaced (typing
                // lag). 180 ms still feels instant; clear is immediate.
                onChanged: (v) {
                  _searchDebounce?.cancel();
                  if (v.trim().isEmpty) {
                    if (query.isNotEmpty || v.isEmpty) {
                      setState(() => query = '');
                    }
                    return;
                  }
                  if (query.isEmpty && v.length == 1) setState(() {});
                  _searchDebounce =
                      Timer(const Duration(milliseconds: 180), () {
                    if (mounted && query != v) setState(() => query = v);
                  });
                },
                decoration: InputDecoration(
                  hintText: switch (searchKind) {
                    'JAV' => 'Search JAV code, actress, studio…',
                    'Adult Content' => 'Search adult content…',
                    'Adult Web Series' => 'Search adult web series…',
                    'Anime' => 'Search anime…',
                    _ => 'Search movies, series…',
                  },
                  prefixIcon: const Icon(Icons.search),
                  suffixIcon: searchBox.text.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () {
                            _searchDebounce?.cancel();
                            setState(() {
                              query = '';
                              searchBox.clear();
                            });
                          }),
                ),
              ),
            ),
            const SizedBox(width: 8),
            // Old kind dropdown next to the search box.
            PopupMenuButton<String>(
              initialValue: searchKind,
              onSelected: (kind) {
                if (kind == 'Movie / Series' || kind == 'Anime') {
                  setState(() => searchKind = kind);
                  return;
                }
                if (!AdultGate.open) {
                  _note(AdultGate.enabled.value
                      ? 'Adult tab-এ PIN দিন'
                      : 'Adult 18+ Settings থেকে চালু করুন');
                  return;
                }
                // JAV / Adult scopes search the typed query itself,
                // not just open a bare hub to retype into.
                final q = searchBox.text.trim();
                setState(() {
                  searchKind = kind;
                  query = q;
                });
                if (kind == 'JAV') {
                  pushOnce(context, MaterialPageRoute<void>(
                      builder: (_) => JavHubScreen(initialQuery: q)));
                } else if (kind == 'Adult Content') {
                  pushOnce(context, MaterialPageRoute<void>(
                      builder: (_) => WesternScreen(initialQuery: q)));
                }
                // Adult Web Series stays here: the grid below is
                // the catalogue filtered to adult platforms.
              },
              itemBuilder: (_) => [
                for (final k in const [
                  'Movie / Series', 'Anime', 'JAV', 'Adult Content',
                  'Adult Web Series',
                ])
                  PopupMenuItem(value: k, child: Text(k)),
              ],
              child: Chip(
                label: Text(searchKind, style: const TextStyle(fontSize: 12)),
                avatar: const Icon(Icons.arrow_drop_down, size: 18),
              ),
            ),
          ]),
        ],
          ]),
        ),
        if (query.trim().isNotEmpty) ...[
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            sliver: SliverToBoxAdapter(
                child: _heading('Results: ${query.trim()}')),
          ),
          if (results.isEmpty)
            SliverPadding(
              padding: EdgeInsets.fromLTRB(14, 0, 14, pad.bottom + 16),
              sliver: SliverToBoxAdapter(
                  child: (searchKind == 'JAV' ||
                          searchKind == 'Adult Content')
                      ? FilledButton.icon(
                          onPressed: () {
                            if (!AdultGate.open) return;
                            final q = query.trim();
                            pushOnce(
                                context,
                                MaterialPageRoute<void>(
                                    builder: (_) => searchKind == 'JAV'
                                        ? JavHubScreen(initialQuery: q)
                                        : WesternScreen(
                                            initialQuery: q)));
                          },
                          icon: const Icon(Icons.search),
                          label: Text(
                              '$searchKind-এ "${query.trim()}" search করুন'),
                        )
                      : const Text('কিছু পাওয়া যায়নি')),
            )
          else
            SliverPadding(
              padding: EdgeInsets.fromLTRB(14, 0, 14, pad.bottom + 16),
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: gridCols(context, target: 115),
                    mainAxisSpacing: 12,
                    crossAxisSpacing: 10,
                    childAspectRatio: _posterAspect(
                        context, gridCols(context, target: 115), 28)),
                delegate: SliverChildBuilderDelegate(
                  (_, i) => RepaintBoundary(
                      child: _posterCard(results[i],
                          width: _posterCellWidth(
                              context, gridCols(context, target: 115), 28))),
                  childCount: results.length,
                ),
              ),
            ),
        ] else
          SliverPadding(
            padding: EdgeInsets.fromLTRB(14, 0, 14, pad.bottom + 16),
            sliver: SliverList.list(children: [
          const SizedBox(height: 12),
          _hero(),
          if (visibleCont.isNotEmpty) ...[
            _heading('Continue watching'),
            SizedBox(
              height: _rowHeight(context),
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                cacheExtent: 400,
                itemCount: visibleCont.length,
                separatorBuilder: (_, __) => const SizedBox(width: 10),
                itemBuilder: (_, i) {
                  final entry = visibleCont[i];
                  final String cKey =
                      '${identityHashCode(cat)}|${entry.title}|'
                      '${entry.type}|${entry.season}';
                  if (_contCache.containsKey(cKey)) {
                    final cached = _contCache[cKey];
                    if (cached == null) return const SizedBox(width: 10);
                    return _posterCard(cached,
                        onTap: () => _open(cached,
                            preferredSite: entry.site,
                            episode: entry.episode));
                  }
                  final found = cat!.search(entry.title, limit: 12);
                  // Resume the saved title/season/episode/site, not
                  // whatever search ranks first at Ep 1: the entry
                  // stored all four and none of them were used.
                  ShowItem? match;
                  for (final f in found) {
                    if (showCleanKey(f.title) !=
                        showCleanKey(entry.title)) {
                      continue;
                    }
                    if (f.type == entry.type &&
                        (entry.season == 0 || f.season == entry.season)) {
                      match = f;
                      break;
                    }
                    match ??= f;
                  }
                  _contCache[cKey] = match;
                  if (match == null) return const SizedBox(width: 10);
                  final item = match;
                  return _posterCard(item,
                      onTap: () => _open(item,
                          preferredSite: entry.site,
                          episode: entry.episode));
                },
              ),
            ),
          ],
          _heading('Platforms', onTap: _openPlatformsPage),
          SizedBox(
            height: 176,
            // Builder, not GridView.count(children:): all 49 Glass
            // platform chips were built on every Show build even
            // though ~8 are visible in the horizontal rail.
            child: GridView.builder(
              scrollDirection: Axis.horizontal,
              gridDelegate:
                  const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                mainAxisSpacing: 8,
                crossAxisSpacing: 8,
                childAspectRatio: 84 / 84,
              ),
              padding: EdgeInsets.zero,
              itemCount: platformNames.length,
              itemBuilder: (_, i) => _platformChip(platformNames[i]),
            ),
          ),
          _heading('Indian Platforms', onTap: _openPlatformsPage),
          SizedBox(
            height: 88,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: indianPlatformNames.length,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (_, i) => _platformChip(indianPlatformNames[i]),
            ),
          ),
          const SizedBox(height: 14),
          Glass(
            onTap: () => pushOnce(context, 
                MaterialPageRoute<void>(builder: (_) => const AiScreen())),
            child: const Row(children: [
              Icon(Icons.auto_awesome),
              SizedBox(width: 12),
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text("Let's ask AI!",
                          style: TextStyle(fontWeight: FontWeight.w700)),
                      Text(
                          'Not sure which movie, series or anime to watch?',
                          style: TextStyle(fontSize: 12)),
                    ]),
              ),
              Icon(Icons.chevron_right),
            ]),
          ),
          const SizedBox(height: 14),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(children: [
              for (final name in _chips)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: _chipPill(name),
                ),
            ]),
          ),
          if (chip == 'Drama Rush') ...[
            const SizedBox(height: 12),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(children: [
                for (final sub in const ['All', 'CEO', 'Romance', 'Family'])
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(sub),
                      selected: dramaSub == sub,
                      onSelected: (_) => setState(() => dramaSub = sub),
                    ),
                  ),
              ]),
            ),
          ],
          if (chip == '18+ Adult') ...[
            const SizedBox(height: 16),
            Glass(
              onTap: () {
                if (AdultGate.open) {
                  pushOnce(context, MaterialPageRoute<void>(
                      builder: (_) => const AdultHubScreen()));
                } else {
                  _note(AdultGate.enabled.value
                      ? 'Adult tab-এ PIN দিন'
                      : 'Adult 18+ Settings থেকে চালু করুন');
                }
              },
              child: Row(children: [
                const Chip(
                    label: Text('18+',
                        style: TextStyle(fontWeight: FontWeight.w800))),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Adult',
                            style: TextStyle(
                                fontSize: 17, fontWeight: FontWeight.w800)),
                        Text('$adultCategoryCount categories',
                            style: const TextStyle(fontSize: 12)),
                      ]),
                ),
                const Icon(Icons.chevron_right),
              ]),
            ),
          ] else if (sections.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 24),
              child: Text('কিছু পাওয়া যায়নি'),
            )
          else
            for (final section in sections) ...[
              _heading(section.$1,
                  onTap: () => _openRowPage(section.$1, section.$2)),
              _posterRow(section.$2),
            ],
            ]),
          ),
      ],
    );
  }
}

/// Full grid page for one Show row (old heading-chevron page):
/// title, "Search in <row>" filter, poster grid.
class _RowPage extends StatefulWidget {
  const _RowPage(this.title, this.items, {required this.onOpen});
  final String title;
  final List<ShowItem> items;
  final void Function(ShowItem) onOpen;
  @override
  State<_RowPage> createState() => _RowPageState();
}

class _RowPageState extends State<_RowPage> {
  String filter = '';
  @override
  Widget build(BuildContext context) {
    final q = showNorm(filter);
    final shown = q.isEmpty
        ? widget.items
        : [
            for (final i in widget.items)
              if (showNorm(i.title).contains(q)) i
          ];
    final cols = gridCols(context, target: 115);
    final cell =
        (MediaQuery.sizeOf(context).width - 28 - (cols - 1) * 10) / cols;
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
          child: TextField(
            onChanged: (v) => setState(() => filter = v.trim()),
            decoration: InputDecoration(
              hintText: 'Search in ${widget.title}',
              prefixIcon: const Icon(Icons.search),
              isDense: true,
            ),
          ),
        ),
        Expanded(
          child: shown.isEmpty
              ? const Center(child: Text('কিছু পাওয়া যায়নি'))
              : GridView.builder(
                  cacheExtent: 600,
                  padding: const EdgeInsets.all(14),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: cols,
                    mainAxisSpacing: 12,
                    crossAxisSpacing: 10,
                    childAspectRatio:
                        cell / (cell * 1.5 + 6 + 44 * fontGrow(context)),
                  ),
                  itemCount: shown.length,
                  itemBuilder: (_, i) {
                    final item = shown[i];
                    return RepaintBoundary(
                      child: PosterSemantics(
                        label: item.title,
                        onTap: () => widget.onOpen(item),
                        child: GestureDetector(
                          onTap: () => widget.onOpen(item),
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(14),
                                  child: _posterImage(context, item.poster,
                                      width: cell,
                                      height: cell * 1.5,
                                      fallbacks: [
                                        for (final x in item.sources) x.poster
                                      ]),
                                ),
                                const SizedBox(height: 6),
                                Text(item.title,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600)),
                                Text(
                                    '${item.year} · ${item.sources.length} sources',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 11)),
                              ]),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ]),
    );
  }
}

/// Platform page (parts 25-27). Catalogue/static items show at once;
/// Deepto Play then appends its live API catalogue, and a 0-row
/// platform (Disney+, Max, Hulu, iScreen, ~30 listed) falls back to
/// the TMDB provider list through the Worker instead of a dead empty
/// page. Provider-only items carry no source: tapping one searches
/// the catalogue and says honestly when no source exists. Adult
/// platforms (Ullu/ALTT/Kooku/PrimeShots) never use the provider
/// fallback; Kooku has 0 catalogue rows and says so.
class _PlatformPage extends StatefulWidget {
  const _PlatformPage(this.name, this.items, this.cat,
      {this.deepto = false});
  final String name;
  final List<ShowItem> items;
  final ShowCatalogue cat;
  final bool deepto;
  @override
  State<_PlatformPage> createState() => _PlatformPageState();
}

class _PlatformPageState extends State<_PlatformPage> {
  late List<ShowItem> items;
  bool loadingMore = false;
  String note = '';
  String filter = '';

  @override
  void initState() {
    super.initState();
    items = List.of(widget.items);
    loadingMore = widget.deepto ||
        (items.isEmpty && !adultPlatforms.contains(widget.name));
    _loadMore();
  }

  Future<void> _loadMore() async {
    try {
      await _loadMoreInner();
    } catch (e) {
      // A thrown fetch used to leave loadingMore true forever: spinner
      // stuck, retry button hidden, page dead until re-opened.
      debugPrint('Platform load failed: $e');
      if (mounted) {
        setState(() {
          loadingMore = false;
          note = 'আনা গেল না। আবার চেষ্টা করুন।';
        });
      }
    }
  }

  Future<void> _loadMoreInner() async {
    if (widget.deepto) {
      if (!loadingMore) setState(() => loadingMore = true);
      final live = await fetchDeeptoLiveSources();
      if (!mounted) return;
      final have = {
        for (final i in items) '${showCleanKey(i.title)}|${i.type}|${i.season}',
      };
      // Live exact route must also UPGRADE a static card already on
      // the page (14 static rows are search-page only): skipping
      // known titles left those cards search-only forever, with no
      // episode total, even though Deepto's API had the exact page.
      // First live row wins per key: a map literal kept the LAST
      // same-key route (remake/duplicate) as the upgrade source.
      final liveByKey = <String, ShowSource>{};
      for (final s in live) {
        liveByKey.putIfAbsent('${s.key}|${s.type}|${s.season}', () => s);
      }
      items = [
        for (final i in items)
          if (liveByKey['${showCleanKey(i.title)}|${i.type}|${i.season}']
              case final liveSource?)
            ShowItem(
              title: i.title,
              year: i.year.isNotEmpty ? i.year : liveSource.year,
              type: i.type,
              poster: liveSource.poster, // Deepto's own, fresher
              season: i.season,
              sources: [
                liveSource,
                for (final x in i.sources)
                  if (x.site == 'movielinkbd' || x.site == 'mlsbd') x,
              ],
            )
          else
            i,
      ];
      final extra = <ShowItem>[];
      for (final s in live) {
        final k = '${s.key}|${s.type}|${s.season}';
        if (!have.add(k)) continue;
        // Deepto-first + MLBD/MLSBD backup only (part 14).
        final merged = widget.cat.sourcesFor(s.title,
            year: s.year, type: s.type, season: s.season, deeptoPlay: true);
        extra.add(ShowItem(
          title: s.title,
          year: s.year,
          type: s.type,
          poster: s.poster,
          season: s.season,
          // Live exact route replaces any static/search-only Deepto
          // row for the same title; backup stays MLBD/MLSBD.
          sources: [
            s,
            for (final x in merged)
              if (x.site != 'deeptoplay') x,
          ],
        ));
      }
      setState(() {
        items = [...items, ...extra];
        loadingMore = false;
        note = live.isEmpty
            ? 'Deepto live catalogue আসেনি, static list দেখাচ্ছে।'
            : '';
      });
      return;
    }
    if (items.isEmpty && !adultPlatforms.contains(widget.name)) {
      if (!loadingMore) setState(() => loadingMore = true);
      final provider = await providerItems(widget.name);
      if (!mounted) return;
      setState(() {
        items = provider;
        loadingMore = false;
        note = provider.isEmpty
            ? ''
            : 'Catalogue-এ tagged title নেই — TMDB provider list দেখাচ্ছে। '
                'Title-এ tap করলে catalogue source খোঁজা হবে।';
      });
    }
  }

  List<ShowItem>? _shownCache;
  String _shownKey = '';
  List<ShowItem>? _normSrc;
  List<String> _normTitles = const [];
  List<ShowItem> get _shown {
    // Cached: build + every grid row read this, an uncached filter
    // over 1500 platform titles ran per row.
    final key = '$filter|${identityHashCode(items)}|${items.length}';
    if (_shownKey == key && _shownCache != null) return _shownCache!;
    _shownKey = key;
    // showNorm both sides: 'amelie' finds Amélie, punctuation and
    // Bangla titles filter like Show search does. Norm titles are
    // cached per items list: every keystroke re-normalised all
    // ~1500 titles (regexes) before filtering.
    final q = showNorm(filter);
    if (q.isEmpty) return _shownCache = items;
    if (!identical(_normSrc, items) || _normTitles.length != items.length) {
      _normSrc = items;
      _normTitles = [for (final i in items) showNorm(i.title)];
    }
    return _shownCache = [
      for (var i = 0; i < items.length; i++)
        if (_normTitles[i].contains(q)) items[i]
    ];
  }

  void _openItem(ShowItem item) {
    var open = item;
    if (item.sources.isEmpty) {
      // Provider/static-only title: only a real catalogue source may
      // open detail; otherwise say so instead of a dead Play button.
      final found = widget.cat.search(item.title, limit: 12);
      ShowItem? match;
      // Exact title alone opened a same-name film for a series card
      // (or a remake from another year): type must agree (tv/anime
      // are one family), year must agree within ±1 when both known.
      bool typeOk(ShowItem f) => item.type == 'movie'
          ? f.type == 'movie'
          : f.type != 'movie';
      bool yearOk(ShowItem f) {
        final a = int.tryParse(item.year) ?? 0;
        final b = int.tryParse(f.year) ?? 0;
        return a == 0 || b == 0 || (a - b).abs() <= 1;
      }

      // Season must agree too: clean-key strips it, so a static
      // Season 2 card opened the Season 1 catalogue card.
      bool seasonOk(ShowItem f) =>
          item.season == 0 || f.season == 0 || f.season == item.season;
      bool exactSeason(ShowItem f) =>
          item.season == 0 || f.season == item.season;

      for (final f in found) {
        if (showCleanKey(f.title) == showCleanKey(item.title) &&
            typeOk(f) &&
            yearOk(f) &&
            exactSeason(f)) {
          match = f;
          break;
        }
      }
      if (match == null) {
        for (final f in found) {
          if (showCleanKey(f.title) == showCleanKey(item.title) &&
              typeOk(f) &&
              yearOk(f) &&
              seasonOk(f)) {
            match = f;
            break;
          }
        }
      }
      if (match == null) {
        for (final f in found) {
          if (showCleanKey(f.title) == showCleanKey(item.title) &&
              typeOk(f) &&
              seasonOk(f)) {
            // Year disagrees but type/season agree: only accept
            // when no same-type/season alternative exists at all.
            if (found
                    .where((x) =>
                        showCleanKey(x.title) ==
                            showCleanKey(item.title) &&
                        typeOk(x) &&
                        seasonOk(x))
                    .length ==
                1) {
              match = f;
            }
            break;
          }
        }
      }
      if (match == null) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(
              content: Text(
                  '"${item.title}" catalogue-এ এখনো নেই, source পাওয়া যায়নি।'),
              behavior: SnackBarBehavior.floating));
        return;
      }
      // Keep the platform's own poster (part 25), sources from match.
      open = ShowItem(
          title: match.title,
          year: match.year.isNotEmpty ? match.year : item.year,
          type: match.type,
          poster: item.poster,
          season: match.season,
          sources: match.sources);
    }
    pushOnce(context, MaterialPageRoute<void>(
        builder: (_) => ShowDetail(open,
            deeptoPlay: !adultPlatforms.contains(widget.name) &&
                (widget.deepto ||
                    open.sources.any((s) => s.site == 'deeptoplay')),
            ownPoster: bangladeshiPlatforms.contains(widget.name))));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
            title: Text(widget.name,
                maxLines: 1, overflow: TextOverflow.ellipsis)),
        body: Column(children: [
          if (loadingMore) const LinearProgressIndicator(),
          // Local filter (26/27): a 1000+ title platform page (Ullu,
          // Deepto live) had no way to find a title inside it.
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
            child: TextField(
              onChanged: (v) => setState(() => filter = v.trim()),
              decoration: InputDecoration(
                hintText: '${widget.name}-এ খুঁজুন (${items.length})',
                prefixIcon: const Icon(Icons.search),
                isDense: true,
              ),
            ),
          ),
          if (note.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
              child: Text(note, style: const TextStyle(fontSize: 12)),
            ),
          Expanded(
            child: _shown.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        Text(
                            filter.isNotEmpty
                                ? '"$filter" ${widget.name}-এ পাওয়া যায়নি।'
                                : widget.deepto
                                ? 'Deepto Play-এর title পাওয়া যায়নি।'
                                : adultPlatforms.contains(widget.name)
                                    ? '${widget.name}-এর title catalogue-এ এখনো নেই।'
                                    : '${widget.name}-এর tagged title catalogue-এ নেই, '
                                        'TMDB provider list-ও পাওয়া যায়নি।',
                            textAlign: TextAlign.center),
                        if (!loadingMore && filter.isEmpty)
                          TextButton(
                              onPressed: _loadMore,
                              child: const Text('আবার চেষ্টা করুন')),
                      ]),
                    ),
                  )
                : GridView.builder(
                    cacheExtent: 600,
                    padding: const EdgeInsets.all(14),
                    // Aspect from real cell width (fixed 0.52 +
                    // 150dp poster overflowed 320dp cells).
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: gridCols(context, target: 115),
                            mainAxisSpacing: 12,
                            crossAxisSpacing: 10,
                            childAspectRatio: () {
                              final cols = gridCols(context, target: 115);
                              final cell = (MediaQuery.sizeOf(context).width -
                                      28 -
                                      (cols - 1) * 10) /
                                  cols;
                              return cell /
                                  (cell * 1.5 + 6 + 44 * fontGrow(context));
                            }()),
                    itemCount: _shown.length,
                    itemBuilder: (_, i) {
                      final item = _shown[i];
                      return RepaintBoundary(
                          child: PosterSemantics(
                        label: '${item.title}'
                            '${item.year.isEmpty ? '' : ', ${item.year}'}',
                        onTap: () => _openItem(item),
                        child: GestureDetector(
                        onTap: () => _openItem(item),
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(14),
                                child: _posterImage(context, item.poster,
                                    height: (MediaQuery.sizeOf(context).width -
                                            28 -
                                            (gridCols(context, target: 115) -
                                                    1) *
                                                10) /
                                        gridCols(context, target: 115) *
                                        1.5,
                                    width: double.infinity,
                                    fallbacks: [
                                      for (final s in item.sources) s.poster
                                    ]),
                              ),
                              const SizedBox(height: 6),
                              // Cell reserves 44*fontGrow under the
                              // poster: 2 title lines + the source
                              // hint overflowed provider-only cells.
                              Text(item.title,
                                  maxLines: item.sources.isEmpty ? 1 : 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 12)),
                              if (item.sources.isEmpty)
                                const Text('source খুঁজতে tap করুন',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 10)),
                            ]),
                        ),
                      ));
                    },
                  ),
          ),
        ]),
      );
}

/// Detail: Where to watch (website title pages) + Source (every catalogue
/// site, priority ordered) + server/quality/episode options (parts 10-23).
class ShowDetail extends StatefulWidget {
  const ShowDetail(this.item,
      {super.key,
      this.preferredSite = '',
      this.deeptoPlay = false,
      this.ownPoster = false,
      this.initialEpisode = 1});
  final ShowItem item;
  final String preferredSite;
  final bool deeptoPlay;
  final int initialEpisode;

  /// Bangladeshi-platform own poster (part 25): TMDB must not
  /// overwrite it even when the playable source is a backup site.
  final bool ownPoster;
  @override
  State<ShowDetail> createState() => _ShowDetailState();
}

class _ShowDetailState extends State<ShowDetail> {
  List<ShowSource> sources = [];
  ShowSource? selected;
  List<StreamOption> options = [];
  bool resolving = false;
  int _resolveGen = 0;
  int episode = 1;
  String poster = '';
  String overview = '';
  String resolveNote = '';
  int discoveredEps = 0;
  bool _manualSource = false;
  bool _playing = false; // double-tap Play Now queued play() twice

  @override
  void initState() {
    super.initState();
    poster = widget.item.poster;
    episode = widget.initialEpisode < 1 ? 1 : widget.initialEpisode;
    _init();
  }

  Future<void> _init() async {
    final ShowCatalogue cat;
    try {
      cat = await ShowCatalogue.load();
    } catch (e) {
      debugPrint('Detail catalogue failed: $e');
      if (mounted) {
        setState(() => resolveNote =
            'Catalogue লোড হয়নি। ফিরে গিয়ে আবার খুলুন।');
      }
      return;
    }
    if (!mounted) return;
    var list = cat.sourcesFor(widget.item.title,
        year: widget.item.year,
        type: widget.item.type,
        season: widget.item.season,
        preferredSite: widget.preferredSite,
        deeptoPlay: widget.deeptoPlay);
    if (list.isEmpty) list = widget.item.sources;
    // Defence in depth: however this detail was opened (search, My
    // Shows, a stale route), adult-flagged sources never show or play
    // while the gate is OFF or PIN-locked.
    if (!AdultGate.open) {
      list = [for (final s in list) if (!s.adult) s];
    }
    // Adult-lane sources (Ullu platform page) are not in the catalogue
    // index, so sourcesFor cannot return them; keep the card's own.
    // Prepend as one block in card order: one-by-one prepend
    // reversed Ullu/ALTT front order, and pageUrl-only identity
    // dropped an adult source whose pageUrl was empty.
    final adultFront = [
      for (final s in widget.item.sources)
        if (AdultGate.open &&
            s.adult &&
            !list.any((x) =>
                identical(x, s) ||
                (s.pageUrl.isNotEmpty &&
                    x.site == s.site &&
                    x.pageUrl == s.pageUrl)))
          s,
    ];
    if (adultFront.isNotEmpty) list = [...adultFront, ...list];
    // Adult-platform title (Ullu/ALTT): a same-name DeeptoPlay row in
    // the catalogue merge must not become a backup/auto-next target
    // ahead of the platform's own source.
    if (list.any((s) => s.adult)) {
      list = [for (final s in list) if (s.site != 'deeptoplay') s];
    }
    // Live Deepto exact route (platform page) is not in the static
    // catalogue index: keep it primary over a search-only static row.
    if (widget.deeptoPlay) {
      for (final s in widget.item.sources) {
        if (s.site == 'deeptoplay' &&
            s.hasVideo &&
            !list.any((x) => x.pageUrl == s.pageUrl)) {
          list = [
            s,
            for (final x in list)
              if (x.site != 'deeptoplay') x,
          ];
          break;
        }
      }
    }
    if (widget.deeptoPlay &&
        !list.any((s) => s.site == 'deeptoplay')) {
      list = [
        ShowSource(
            site: 'deeptoplay',
            title: widget.item.title,
            year: widget.item.year,
            type: widget.item.type,
            hasVideo: false, // search page only, no video proof claimed
            pageUrl:
                'https://www.deeptoplay.com/search?q=${Uri.encodeQueryComponent(widget.item.title)}',
            poster: widget.item.poster,
            dub: false,
            season: widget.item.season,
            spec: '',
            meta: '',
            langs: ''),
        ...list,
      ];
    }
    setState(() {
      sources = list;
      selected = list.isEmpty ? null : list.first;
      // Continue entry past the catalogue total (title shrank):
      // clamp so the selector shows a real selected episode.
      final total = _episodeTotal;
      if (total > 0 && episode > total) episode = total;
      // Deepto own thumbnail + overview, never TMDB/MLBD (parts 14/25).
      for (final s in list) {
        if (s.site == 'deeptoplay') {
          if (!badPoster(s.poster)) poster = s.poster;
          if (s.meta.isNotEmpty) overview = s.meta;
          break;
        }
      }
    });
    _resolve();
    _tmdbPoster();
  }

  /// TMDB-first poster via Worker, year-match guard; anime / Deepto Play /
  /// Bangladeshi-platform titles keep their own poster (parts 24-25).
  /// Any miss keeps the catalogue poster, never blank.
  Future<void> _tmdbPoster() async {
    if (widget.deeptoPlay || widget.ownPoster) return;
    if (sources.any((s) => s.site == 'deeptoplay' || s.isAnime)) return;
    if (isBangladeshiPlatformTitle(sources)) return;
    final hit = await tmdbPosterFor(
        widget.item.title, widget.item.year, widget.item.type);
    if (!mounted || hit == null) return;
    setState(() {
      poster = hit['poster']!;
      if ((hit['overview'] ?? '').isNotEmpty) overview = hit['overview']!;
    });
  }

  Future<void> _resolve() async {
    final s = selected;
    if (s == null) return;
    // Generation guard: switching episode/source mid-fetch must not let
    // the older fetch overwrite the newer episode's servers (part 20).
    final gen = ++_resolveGen;
    final ep = episode;
    setState(() {
      resolving = true;
      resolveNote = '';
      options = specOptions(s, episode: ep, season: widget.item.season);
    });
    ResolveOutcome outcome;
    try {
      outcome = await resolveSourceDetailed(s,
          episode: ep, season: widget.item.season);
    } catch (e) {
      debugPrint('Resolve failed: $e');
      if (mounted && gen == _resolveGen) {
        setState(() {
          resolving = false;
          resolveNote = 'Stream খোঁজা গেল না। Source বদলে দেখুন।';
        });
      }
      return;
    }
    if (!mounted || gen != _resolveGen || selected != s) return;
    var chosen = s;
    // Auto-next working source (bounded: next 3 in priority order, in
    // parallel): a primary with no stream (KatDrama pack-only, Deepto
    // VIP wall, Ullu page with no link) must not strand Play Now when
    // a backup source plays. A manual Source pick is never overridden.
    // Deepto list is already Deepto+MLBD/MLSBD only, so the exception
    // holds; the note says which site actually plays.
    if (!outcome.hasStream && !_manualSource) {
      final idx = sources.indexOf(s);
      // Next 3 distinct sites: three same-site rows (MLBD variants)
      // must not crowd MLSBD/the next real backup out of the tries.
      final next = <ShowSource>[];
      final triedSites = {s.site};
      for (final candidate in sources.skip(idx + 1)) {
        if (triedSites.add(candidate.site)) next.add(candidate);
        if (next.length >= 3) break;
      }
      if (next.isNotEmpty) {
        // Priority race, not Future.wait: waiting for the slowest
        // of 3 backups delayed Play even when the best backup had
        // already resolved. Complete as soon as the highest-
        // priority success is known (every source ahead of it has
        // finished without a stream), or when all have finished.
        final tries = List<ResolveOutcome?>.filled(next.length, null);
        final raceDone = Completer<void>();
        var finished = 0;
        void checkRace() {
          if (raceDone.isCompleted) return;
          for (var i = 0; i < tries.length; i++) {
            final t = tries[i];
            if (t == null) return; // higher priority still running
            if (t.hasStream) {
              raceDone.complete();
              return;
            }
          }
          if (finished >= next.length) raceDone.complete();
        }

        for (var i = 0; i < next.length; i++) {
          final idx = i;
          resolveSourceDetailed(next[idx],
                  episode: ep,
                  season: widget.item.season,
                  allowSearchFallback: false)
              .catchError((Object e) => const ResolveOutcome([], note: ''))
              .then((o) {
            tries[idx] = o;
            finished++;
            checkRace();
          });
        }
        await raceDone.future;
        if (!mounted || gen != _resolveGen || selected != s) return;
        for (var i = 0; i < next.length; i++) {
          if (tries[i]?.hasStream ?? false) {
            chosen = next[i];
            outcome = ResolveOutcome(tries[i]!.options,
                note: '${s.siteName}-এ সরাসরি stream পাওয়া যায়নি, '
                    '${chosen.siteName} থেকে চলবে।',
                episodeTotal: tries[i]!.episodeTotal);
            break;
          }
        }
      }
    }
    if (!mounted || gen != _resolveGen) return;
    setState(() {
      selected = chosen;
      options = outcome.options;
      resolveNote = outcome.note;
      if (outcome.episodeTotal > discoveredEps) {
        discoveredEps = outcome.episodeTotal;
      }
      resolving = false;
    });
  }

  // Cached: build() reads this every frame, and episodeCount
  // re-parses each source's spec (regexes + episode set) per read.
  List<ShowSource>? _epTotalSrc;
  int _epTotalDiscovered = -1;
  int _epTotalCache = 0;

  int get _episodeTotal {
    if (identical(_epTotalSrc, sources) &&
        _epTotalDiscovered == discoveredEps) {
      return _epTotalCache;
    }
    var best = discoveredEps;
    for (final s in sources) {
      if (s.type == 'movie') continue; // movie rows carry no episodes
      final n = episodeCount(s, season: widget.item.season);
      if (n > best) best = n;
    }
    _epTotalSrc = sources;
    _epTotalDiscovered = discoveredEps;
    return _epTotalCache = best;
  }

  Future<void> _playOption(StreamOption o) async {
    final s = selected;
    if (s == null || _playing) return;
    _playing = true;
    try {
      await _playOptionInner(o, s);
    } finally {
      _playing = false;
    }
  }

  Future<void> _playOptionInner(StreamOption o, ShowSource s) async {
    await saveContinue(ContinueEntry(
        title: widget.item.title,
        year: widget.item.year,
        type: widget.item.type,
        poster: poster,
        site: s.site,
        pageUrl: s.pageUrl,
        episode: episode,
        season: widget.item.season,
        updated: DateTime.now().millisecondsSinceEpoch));
    if (o.isDownload) {
      await addDownload(DownloadEntry(
          title: widget.item.title,
          label: o.label,
          url: o.url,
          site: s.siteName,
          ref: s.pageUrl,
          added: DateTime.now().millisecondsSinceEpoch));
      // Native only: a download tap queues in Downloads, it never
      // opens the website (browse is Where to watch only).
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(const SnackBar(
              content: Text('Downloads-এ রাখা হলো — Downloads থেকে শুরু করুন।'),
              behavior: SnackBarBehavior.floating));
      }
      return;
    }
    final streams = options.where((x) => !x.isDownload).toList();
    // Chosen server first, then the rest in order (like Adult):
    // the player fallback only moves forward, so a manually picked
    // later server that failed never tried the earlier ones.
    // Duplicate URLs dropped: fallback wasted its cap retrying
    // the same dead link under another quality label.
    final ordered = [o, ...streams.where((x) => x != o)];
    final seenUrl = <String>{};
    final deduped = [
      for (final x in ordered)
        if (seenUrl.add(x.url)) x
    ];
    // Never hand landing HTML to the player: while _resolve() is
    // still running, options are raw catalogue spec rows (Rtally
    // Vidara/LuluVid/FileMoon embed pages), and Play Now / a server
    // tap in that window fed the embed page to ExoPlayer
    // (ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED). Resolve each
    // embed to its actual file here too; one that will not resolve
    // drops out and the next server in the queue plays instead.
    final ready = await resolveLandingOptions(deduped);
    if (!mounted) return;
    if (ready.isEmpty) {
      // No server resolved to a file: no player, no error dialog —
      // re-resolve, which auto-nexts to the next working source.
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(
            content: Text('এই server চলল না, অন্য source দেখছি।'),
            behavior: SnackBarBehavior.floating));
      await _resolve();
      return;
    }
    // Per-server referers: a resolved embed's CDN checks its own
    // embed origin, and auto-next must not carry the previous
    // server's page URL to a different host.
    await play([for (final x in ready) x.url],
        [for (final x in ready) '${widget.item.title} · ${x.label}'], 0,
        referer: ready.first.referer.isNotEmpty
            ? ready.first.referer
            : s.pageUrl,
        referers: [
          for (final x in ready) x.referer.isNotEmpty ? x.referer : s.pageUrl
        ]);
  }

  Future<void> _playNow() async {
    if (_playing) return;
    // A resolve is already in flight: starting a second one bumped
    // the generation and threw away the first fetch's servers.
    if (options.isEmpty && !resolving) await _resolve();
    if (!mounted) return;
    final stream = options.where((o) => !o.isDownload).toList();
    if (stream.isNotEmpty) {
      await _playOption(stream.first);
    } else if (options.isNotEmpty) {
      await _playOption(options.first);
    } else if (selected != null) {
      // Play Now is native-player only: no stream means no player
      // and no website either. The website lives in Where to watch
      // below; Source switching stays in-app.
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(
            content: Text('সরাসরি stream পাওয়া যায়নি। Source বদলান, '
                'বা নিচে Where to watch থেকে website খুলুন।'),
            behavior: SnackBarBehavior.floating));
    }
  }

  Future<void> _pickSource() async {
    final picked = await showModalBottomSheet<ShowSource>(
      context: context,
      builder: (sheet) => ConstrainedBox(
        constraints:
            BoxConstraints(maxHeight: MediaQuery.sizeOf(sheet).height * .7),
        child: ListView(shrinkWrap: true, children: [
        const ListTile(title: Text('Source')),
        for (final s in sources)
          ListTile(
            leading: Icon(s == selected
                ? Icons.radio_button_checked
                : Icons.radio_button_unchecked),
            title: Text(s.siteName),
            subtitle: Text(
                '${s.title}${s.dub ? ' · DUB' : ''}${s.hasVideo ? '' : ' · no video proof'}'),
            onTap: () => Navigator.pop(sheet, s),
          ),
        ]),
      ),
    );
    if (picked != null && mounted) {
      setState(() {
        selected = picked;
        _manualSource = true; // manual pick is never auto-overridden
      });
      _resolve();
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final eps = _episodeTotal;
    final seasons =
        ShowCatalogue.loaded?.seasonCards(item.title, type: item.type) ??
        const <ShowItem>[];
    return Scaffold(
      appBar: AppBar(
          title: Text(item.title,
              maxLines: 1, overflow: TextOverflow.ellipsis)),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: _posterImage(context, poster,
                width: 120,
                height: 180,
                cacheWidth: 500,
                // Catalogue poster first among fallbacks: a TMDB
                // poster that 404s at load must fall back to it,
                // not straight to another site's poster (part 24).
                fallbacks: [
                  item.poster,
                  for (final s in sources) s.poster
                ]),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(item.title,
                      style: const TextStyle(
                          fontSize: 22, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 6),
                  Text('${item.year} · ${item.type == 'movie' ? 'Movie' : 'Series'}'
                      '${item.season > 0 ? ' · Season ${item.season}' : ''}'
                      '${item.dub ? ' · DUB' : ''}'),
                  Text('${sources.length} sources'),
                  if (overview.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    const Text('Storyline',
                        style: TextStyle(fontWeight: FontWeight.w700)),
                    Text(overview, maxLines: 6, overflow: TextOverflow.ellipsis),
                  ],
                ]),
          ),
        ]),
        const SizedBox(height: 16),
        Row(children: [
          Expanded(
            child: FilledButton.icon(
              onPressed: resolving ? null : _playNow,
              icon: const Icon(Icons.play_arrow),
              label: Text(resolving ? 'Finding…' : 'Play Now'),
            ),
          ),
          const SizedBox(width: 10),
          OutlinedButton.icon(
            onPressed: sources.isEmpty ? null : _pickSource,
            icon: const Icon(Icons.layers_outlined),
            label: Text(selected?.siteName ?? 'Source'),
          ),
        ]),
        if (seasons.length > 1) ...[
          const SizedBox(height: 18),
          const Text('Seasons',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Wrap(spacing: 8, children: [
            for (final sn in seasons)
              ChoiceChip(
                label: Text('Season ${sn.season}'),
                selected: sn.season == item.season,
                onSelected: (_) {
                  if (sn.season != item.season) {
                    replaceOnce(context, 
                        MaterialPageRoute<void>(
                            builder: (_) => ShowDetail(sn,
                                preferredSite: widget.preferredSite,
                                deeptoPlay: widget.deeptoPlay,
                                ownPoster: widget.ownPoster)));
                  }
                },
              ),
          ]),
        ],
        if (item.type != 'movie' && eps > 1) ...[
          const SizedBox(height: 18),
          Row(children: [
            Expanded(
              child: Text('Episodes ($eps) · Ep $episode',
                  style: const TextStyle(
                      fontSize: 17, fontWeight: FontWeight.w700)),
            ),
            IconButton(
              tooltip: 'আগের episode',
              icon: const Icon(Icons.skip_previous),
              onPressed: episode > 1
                  ? () {
                      setState(() => episode--);
                      _resolve();
                    }
                  : null,
            ),
            IconButton(
              tooltip: 'পরের episode',
              icon: const Icon(Icons.skip_next),
              onPressed: episode < eps
                  ? () {
                      setState(() => episode++);
                      _resolve();
                    }
                  : null,
            ),
          ]),
          const SizedBox(height: 8),
          // All episodes, horizontally scrollable (long anime > 200 eps
          // must not be truncated, part 20).
          SizedBox(
            height: 40 * fontGrow(context),
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: eps,
              separatorBuilder: (_, __) => const SizedBox(width: 6),
              itemBuilder: (_, i) {
                final e = i + 1;
                return ChoiceChip(
                  label: Text('$e'),
                  selected: episode == e,
                  onSelected: (_) {
                    setState(() => episode = e);
                    _resolve();
                  },
                );
              },
            ),
          ),
        ],
        const SizedBox(height: 18),
        const Text('Servers / Quality',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        if (resolving) const LinearProgressIndicator(),
        if (!resolving && resolveNote.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(resolveNote),
          ),
        if (!resolving && options.isEmpty && resolveNote.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Text('এই source-এ সরাসরি server পাওয়া যায়নি। '
                'নিচে Where to watch থেকে website খুলুন, বা Source বদলান।'),
          ),
        for (final o in options)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(o.isDownload
                ? Icons.download_outlined
                : Icons.play_circle_outline),
            title: Text(o.label),
            subtitle: Text(o.server),
            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
              if (o.quality > 0) Text('${o.quality}p'),
              // Save any direct/download option to Downloads (part 33).
              IconButton(
                tooltip: 'Downloads-এ রাখুন',
                icon: const Icon(Icons.download_outlined),
                onPressed: () async {
                  await addDownload(DownloadEntry(
                      title: widget.item.title,
                      label: o.label,
                      url: o.url,
                      site: selected?.siteName ?? o.server,
                      ref: selected?.pageUrl ?? '',
                      added: DateTime.now().millisecondsSinceEpoch));
                  if (mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Downloads-এ রাখা হলো')));
                  }
                },
              ),
            ]),
            onTap: () => _playOption(o),
          ),
        const SizedBox(height: 18),
        Text('Where to watch · ${sources.length} websites',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        for (var si = 0; si < sources.length; si++)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.open_in_browser),
            title: Text(sources[si].siteName),
            subtitle: Text(
                sources[si].site == 'deeptoplay'
                    ? (sources[si].hasVideo
                        ? '${sources[si].title} · Deepto Play-তেই চলবে (VIP সহ)'
                        : '${sources[si].title} · Deepto Play search page (exact page catalogue-এ নেই)')
                    : (sources[si].site == 'mlsbd' &&
                            !sources[si].hasVideo
                        ? '${sources[si].title} · MLSBD search page (backup, exact page catalogue-এ নেই)'
                        : (sources[si].hasVideo
                            ? sources[si].title
                            : '${sources[si].title} · no video proof')),
                maxLines: 1,
                overflow: TextOverflow.ellipsis),
            trailing: Text(
                '${sources[si].dub ? 'DUB · ' : ''}'
                '${si == 0 ? 'Best match' : 'Found'}',
                style: const TextStyle(fontSize: 11)),
            // Empty pageUrl row was a dead tap (browse('')).
            onTap: sources[si].pageUrl.isEmpty ? null : () => browse(sources[si].pageUrl),
          ),
      ]),
    );
  }
}

/// Downloads (part 33): native engine rows with live progress first,
/// then saved links not started yet. Polls dlList once a second while
/// open (the community screen owns the channel handler, so no push).
/// Finished files land in Download/Onair; tap one to play it.
class DownloadsScreen extends StatefulWidget {
  const DownloadsScreen({super.key});
  @override
  State<DownloadsScreen> createState() => _DownloadsState();
}

class _DownloadsState extends State<DownloadsScreen> {
  List<DownloadEntry> items = [];
  List<Map> native = [];
  bool loading = true;
  bool _refreshing = false;
  final Set<String> _starting = {}; // urls with dlAdd in flight
  final Set<String> _acting = {}; // native ids with an action in flight
  String _lastSig = '';
  bool _startingAll = false;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    _refresh();
    _ensurePoll();
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_refreshing) return; // 1 s poll must not stack slow bridge calls
    _refreshing = true;
    try {
      final saved = await loadDownloads();
      final rows = await dlList();
      if (!mounted) return;
      // Identical poll tick (QUEUED/WAITING_WIFI/PAUSED rows do not
      // change): skip setState so the whole list does not rebuild
      // every second. Signature covers every rendered field.
      final sig = [
        for (final m in rows)
          '${m['id']}|${m['url']}|${m['name']}.${m['ext']}|${m['state']}|'
              '${m['done']}|${m['total']}|'
              '${m['speed']}|${m['progress']}|${m['error']}|${m['out']}',
        for (final d in saved) 'saved|${d.url}|${d.status}',
      ].join(';');
      if (sig != _lastSig || loading) {
        _lastSig = sig;
        setState(() {
          items = saved;
          native = rows;
          loading = false;
        });
      }
      // Nothing live: stop the 1 s poll (it rebuilt the whole list
      // every second forever). Actions below call _refresh directly
      // and restart it via _ensurePoll when a download goes live.
      final live = rows.any((m) =>
          m['state'] == 'RUNNING' ||
          m['state'] == 'SAVING' ||
          m['state'] == 'QUEUED' ||
          m['state'] == 'WAITING_WIFI');
      if (live) {
        _ensurePoll();
      } else {
        _poll?.cancel();
        _poll = null;
      }
    } catch (e) {
      // A bridge failure used to leave the spinner up forever.
      debugPrint('Downloads refresh failed: $e');
      if (mounted) setState(() => loading = false);
    } finally {
      _refreshing = false;
    }
  }

  void _ensurePoll() {
    _poll ??= Timer.periodic(const Duration(seconds: 1), (_) => _refresh());
  }

  static String _size(num b) {
    if (b < 0) return '?';
    const u = ['B', 'KB', 'MB', 'GB', 'TB'];
    var v = b.toDouble();
    var i = 0;
    while (v >= 1024 && i < 4) {
      v /= 1024;
      i++;
    }
    return i == 0 ? '$b B' : '${v.toStringAsFixed(2)}${u[i]}';
  }

  static String _stateLabel(String s) => switch (s) {
        'QUEUED' => 'অপেক্ষায়',
        'RUNNING' => 'Download হচ্ছে',
        'SAVING' => 'Save হচ্ছে',
        'WAITING_WIFI' => 'Wi-Fi-এর অপেক্ষায়',
        'PAUSED' => 'থামানো',
        'DONE' => 'হয়ে গেছে',
        'FAILED' => 'হয়নি',
        _ => s,
      };

  Future<bool> _start(DownloadEntry d, {bool quiet = false}) async {
    // Double-tap queued the same file twice in the native engine.
    if (!_starting.add(d.url)) return false;
    if (mounted) setState(() {});
    try {
      return await _startInner(d, quiet: quiet);
    } finally {
      _starting.remove(d.url);
      if (mounted) setState(() {});
    }
  }

  Future<bool> _startInner(DownloadEntry d, {bool quiet = false}) async {
    final fn = d.displayFileName;
    final dot = fn.lastIndexOf('.');
    final name = dot > 0 ? fn.substring(0, dot) : fn;
    final ext = dot > 0 ? fn.substring(dot + 1) : 'mp4';
    final r = await dlAdd(d.url, name, ext, referer: d.ref);
    final ok = r['ok'] == true;
    if (!mounted) return ok;
    // Queue start-all: one summary at the end, not a snackbar per file.
    if (!quiet) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(ok
            ? (r['error'] ?? 'Download শুরু হলো')
            : '${r['error'] ?? 'Download শুরু হলো না'}')));
    }
    await _refresh();
    return ok;
  }

  /// Start every saved link in order (queue): each dlAdd probes then
  /// enqueues natively, so this stays sequential and stoppable by
  /// leaving the screen between items.
  Future<void> _startAllSaved(List<DownloadEntry> saved) async {
    if (_startingAll) return;
    _startingAll = true;
    if (mounted) setState(() {});
    try {
      var started = 0;
      for (final d in saved) {
        if (!mounted) return;
        if (await _start(d, quiet: true)) started++;
      }
      if (mounted) {
        // Honest count: dlAdd refuses landing pages, so claiming
        // every saved link queued was false when some were refused.
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(started == saved.length
                ? '$startedটা download queue-তে দেওয়া হলো'
                : '$started/${saved.length}টা download queue-তে দেওয়া হলো, '
                    'বাকিগুলো শুরু হয়নি')));
      }
    } finally {
      _startingAll = false;
      if (mounted) setState(() {});
    }
  }

  static String _eta(num total, num done, num speed) {
    if (total <= 0 || speed <= 0 || done >= total) return '';
    final sec = ((total - done) / speed).ceil();
    if (sec < 60) return '~${sec}s বাকি';
    if (sec < 3600) return '~${(sec / 60).ceil()}m বাকি';
    return '~${(sec / 3600).toStringAsFixed(1)}h বাকি';
  }

  Future<void> _nativeAction(String action, Map m) async {
    // Double-tap pause/resume/remove fired the bridge call twice
    // (remove-then-remove, resume racing pause).
    final key = '$action:${m['id']}';
    if (!_acting.add(key)) return;
    try {
      await dlAction(action, (m['id'] as num?)?.toInt() ?? 0);
      await _refresh();
    } finally {
      _acting.remove(key);
    }
  }

  Widget _nativeRow(Map m) {
    final state = '${m['state']}';
    final total = (m['total'] as num?) ?? -1;
    final done = (m['done'] as num?) ?? 0;
    final speed = (m['speed'] as num?) ?? 0;
    final prog = (m['progress'] as num?)?.toDouble() ?? -1;
    final live = state == 'RUNNING' || state == 'SAVING' ||
        state == 'QUEUED' || state == 'WAITING_WIFI';
    final detail = [
      _stateLabel(state),
      if (total > 0) '${_size(done)} / ${_size(total)}' else _size(done),
      if (state == 'RUNNING' && speed > 0) '${_size(speed)}/s',
      if (state == 'RUNNING' && _eta(total, done, speed).isNotEmpty)
        _eta(total, done, speed),
      if (state == 'FAILED' && m['error'] != null && '${m['error']}'.isNotEmpty)
        '${m['error']}',
    ].join(' · ');
    return ListTile(
      key: ValueKey('dl:${m['id']}:${m['url']}'),
      leading: Icon(state == 'DONE'
          ? Icons.download_done
          : state == 'FAILED'
              ? Icons.error_outline
              : Icons.downloading),
      title: Text('${m['name']}.${m['ext']}', maxLines: 2),
      subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(detail),
        if (live || state == 'PAUSED')
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: LinearProgressIndicator(
                // Native prog outside 0..1 asserts in debug / misdraws.
                value: prog >= 0 ? prog.clamp(0.0, 1.0) : (live ? null : 0)),
          ),
      ]),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        // Pause only where the engine honours it: SAVING is publishing
        // the finished file, a pause tap there did nothing (part 33).
        if (state == 'RUNNING' || state == 'QUEUED' ||
            state == 'WAITING_WIFI')
          IconButton(
            tooltip: 'থামান',
            icon: const Icon(Icons.pause),
            onPressed: () async {
              await _nativeAction('pause', m);
            },
          )
        else if (state == 'PAUSED' || state == 'FAILED')
          IconButton(
            tooltip: state == 'FAILED' ? 'আবার চেষ্টা' : 'আবার শুরু',
            icon: const Icon(Icons.play_arrow),
            onPressed: () async {
              await _nativeAction('resume', m);
            },
          ),
        // No delete while SAVING: removing mid-publish races the file
        // landing in Download/Onair with its row already gone.
        if (state != 'SAVING')
          IconButton(
            tooltip: 'মুছুন',
            icon: const Icon(Icons.delete_outline),
            onPressed: () async {
              await _nativeAction('remove', m);
            },
          ),
      ]),
      onTap: state == 'DONE' && '${m['out']}'.isNotEmpty
          ? () => play(['${m['out']}'], ['${m['name']}'], 0)
          : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final nativeUrls = {for (final m in native) '${m['url']}'};
    final saved = items.where((d) => !nativeUrls.contains(d.url)).toList();
    return Scaffold(
      appBar: AppBar(title: const Text('Downloads'), actions: [
        if (native.any((m) =>
            m['state'] == 'RUNNING' || m['state'] == 'QUEUED'))
          IconButton(
            tooltip: 'সব থামান',
            icon: const Icon(Icons.pause_circle_outline),
            onPressed: () async {
              await dlAction('pauseAll');
              await _refresh();
            },
          ),
        if (native.any(
            (m) => m['state'] == 'PAUSED' || m['state'] == 'FAILED'))
          IconButton(
            tooltip: 'সব আবার শুরু',
            icon: const Icon(Icons.play_circle_outline),
            onPressed: () async {
              await dlAction('startAll');
              await _refresh();
            },
          ),
        if (native.isNotEmpty || items.isNotEmpty)
          IconButton(
            tooltip: 'Finished + saved links মুছুন',
            icon: const Icon(Icons.delete_sweep_outlined),
            onPressed: () async {
              final yes = await showDialog<bool>(
                context: context,
                builder: (d) => AlertDialog(
                  title: const Text('Finished + saved links মুছবেন?'),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(d, false),
                        child: const Text('না')),
                    FilledButton(
                        onPressed: () => Navigator.pop(d, true),
                        child: const Text('মুছুন')),
                  ],
                ),
              );
              if (yes != true) return;
              await dlAction('clearFinished');
              await clearDownloads();
              await _refresh();
            },
          ),
      ]),
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : native.isEmpty && saved.isEmpty
              ? const Center(
                  child: Text('কোনো download নেই\n'
                      'Title page-এর server-এর পাশে download বোতামে রাখুন'))
              // Builder, not children: the 1 s progress poll rebuilt
              // every native+saved row each tick, however long the list.
              : ListView.builder(
                  itemCount: native.length +
                      (saved.isEmpty ? 0 : saved.length + 1),
                  itemBuilder: (_, i) {
                    if (i < native.length) return _nativeRow(native[i]);
                    final j = i - native.length;
                    if (j == 0) {
                      return Padding(
                        padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
                        child: Row(children: [
                          Expanded(
                            child: Text('Saved links (${saved.length})',
                                style: const TextStyle(
                                    fontWeight: FontWeight.w700)),
                          ),
                          TextButton.icon(
                            onPressed: _startingAll
                                ? null
                                : () => _startAllSaved(saved),
                            icon: const Icon(Icons.playlist_play),
                            label: Text(
                                _startingAll ? 'শুরু হচ্ছে…' : 'সব শুরু করুন'),
                          ),
                        ]),
                      );
                    }
                    final d = saved[j - 1];
                    return ListTile(
                      key: ValueKey('saved:${d.url}'),
                      leading: const Icon(Icons.download_outlined),
                      title: Text(d.title, maxLines: 2),
                      subtitle: Text('${d.label} · ${d.site}\n'
                          '${d.displayFileName} · ${d.status}'),
                      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                        IconButton(
                          tooltip: 'Download শুরু করুন',
                          icon: _starting.contains(d.url)
                              ? const SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2))
                              : const Icon(Icons.download),
                          onPressed: _starting.contains(d.url)
                              ? null
                              : () => _start(d),
                        ),
                        IconButton(
                          tooltip: 'মুছুন',
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () async {
                            await removeDownload(d.url);
                            await _refresh();
                          },
                        ),
                      ]),
                      // Native player only; website is Where to watch.
                      onTap: () => play([d.url], [d.title], 0,
                          referer: d.ref.isEmpty ? null : d.ref),
                    );
                  },
                ),
    );
  }
}
