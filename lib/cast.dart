import 'dart:async';
import 'net_image.dart';
import 'dart:convert';
import 'dart:ui' as ui;

import 'i18n.dart';
import 'package:flutter/material.dart';
import 'adult.dart' show ActressProfileScreen, studioMorphHeader;
import 'adult_fetch.dart' show StarItem, fetchStars;
import 'bridge.dart'
    show adminVerified, getPref, openSocialApp, setPref;
import 'show.dart' show ShowDetail;
import 'show_fetch.dart' show ShowCatalogue, ShowItem, showCleanKey, tmdbViaWorker;
import 'theme.dart';
import 'voice_input.dart';

/// Cast section — old app nf-cast / nf-person, same to same:
/// popular grid (person/popular, photo required), search
/// (search/person, include_adult from the 18+ setting), profile
/// (person/{id} + combined_credits,external_ids,images), social
/// buttons opening DIRECTLY outside the app with brand icons,
/// Stars crossover, adult gate, exact age, Known Credits,
/// Known-for posters (catalogue poster first, DUB + source label),
/// Photos, Acting/department work grids (deduped, merged roles),
/// credit tap opens the TMDB title detail. All TMDB data through
/// the Worker /tmdb route — no key in the app. Worker allowlist
/// includes person/* (fixed 2026-12-23). Discover aggregation and
/// the page-1 cache stay only as fallbacks if the Worker stops
/// answering person/popular.

final RegExp _adx = RegExp(
    r'\b(gangbang|gang bang|blowjob|bukkake|threesome|foursome|orgy|hardcore|porn|pornstar|xxx|creampie|squirt|cumshot|handjob|anal|dap|nympho|slut|fetish|bdsm|hentai|erotica)\b',
    caseSensitive: false);

/// Old adSafe: adult-flagged or explicit-titled rows are hidden
/// while 18+ is off.
bool _adSafe(Map? e, bool adultOn) {
  if (adultOn || e == null) return true;
  if (e['adult'] == true) return false;
  final t = '${e['title'] ?? e['name'] ?? e['original_title'] ?? e['original_name'] ?? ''}';
  return !_adx.hasMatch(t);
}

/// Old srcNorm (Stars matching): lowercase, strip accents and
/// season/part words, keep only letters/digits.
String _srcNorm(String s) {
  var out = s.toLowerCase();
  const accents = {
    'à': 'a', 'á': 'a', 'â': 'a', 'ã': 'a', 'ä': 'a', 'å': 'a',
    'è': 'e', 'é': 'e', 'ê': 'e', 'ë': 'e', 'ì': 'i', 'í': 'i',
    'î': 'i', 'ï': 'i', 'ò': 'o', 'ó': 'o', 'ô': 'o', 'õ': 'o',
    'ö': 'o', 'ù': 'u', 'ú': 'u', 'û': 'u', 'ü': 'u', 'ý': 'y',
    'ÿ': 'y', 'ñ': 'n', 'ç': 'c',
  };
  accents.forEach((k, v) => out = out.replaceAll(k, v));
  out = out
      .replaceAll(RegExp(r'\b(the\s+)?final\s+season\b'), ' ')
      .replaceAll(RegExp(r'\b(season|part|cour)\s*\d+\b'), ' ')
      .replaceAll(RegExp(r'\b\d+(st|nd|rd|th)\s+season\b'), ' ');
  return out.replaceAll(RegExp(r'[^a-z0-9\u0080-\uFFFF]+'), '');
}

Future<bool> _adultOn() async => (await getPref('adult18')) == '1';

/// Stars crossover lookup (old castOpen): exact srcNorm match on
/// the star name or any alias. Only when 18+ is on.
Future<StarItem?> _findStar(String name) async {
  final key = _srcNorm(name.trim());
  if (key.isEmpty) return null;
  try {
    final stars = await fetchStars();
    for (final st in stars) {
      if (_srcNorm(st.name) == key) return st;
      for (final a in st.aliases) {
        if (_srcNorm(a) == key) return st;
      }
    }
  } catch (_) {}
  return null;
}

/// Header (old .nc-h): 20px title, optional full-width search
/// pill below (no back arrow — phone navigation). Transparent
/// layer over the app theme — and not sticky: on the Cast page it
/// is a sliver, so title+search scroll up with the grid.
class _CastHeader extends StatelessWidget {
  const _CastHeader({required this.title, this.search});
  final String title;
  final Widget? search;
  @override
  Widget build(BuildContext context) {
    final p = MediaQuery.paddingOf(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(14, p.top + 12, 14, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(
            child: Text(title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -.2)),
          ),
        ]),
        if (search != null) ...[const SizedBox(height: 12), search!],
      ]),
    );
  }
}

class CastScreen extends StatefulWidget {
  const CastScreen({super.key, this.showBack = false});
  final bool showBack; // ignored: no back arrow (phone nav)
  @override
  State<CastScreen> createState() => _CastScreenState();
}

class _CastScreenState extends State<CastScreen> {
  final _q = TextEditingController();
  final _scroll = ScrollController();
  final ValueNotifier<double> _collapse = ValueNotifier<double>(0);
  List<Map> _people = const [];
  bool _loading = true;
  bool _loadingMore = false;
  bool _failed = false;
  bool _adult = false;
  String _note = '';
  int _seq = 0;
  int _page = 1;
  int _totalPages = 1;
  String _activeQuery = '';
  DateTime? _moreFailedAt;
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _load('');
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _collapse.dispose();
    _scroll.dispose();
    _q.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (_scroll.hasClients) {
      _collapse.value = (_scroll.offset / 90).clamp(0.0, 1.0);
    }
    if (!_scroll.hasClients || _loading || _loadingMore) return;
    if (_page >= _totalPages) return;
    // Old IntersectionObserver rootMargin 900px.
    if (_scroll.position.pixels >=
        _scroll.position.maxScrollExtent - 900) {
      _loadMore();
    }
  }

  static List<Map> _resultsOf(dynamic data) {
    final results = data is Map ? data['results'] : null;
    if (results is! List) return const [];
    return [for (final r in results) if (r is Map && r['id'] != null) r];
  }

  static int _totalPagesOf(dynamic data, int fallback) {
    final v = data is Map ? data['total_pages'] : null;
    if (v is num && v.isFinite) return v.toInt().clamp(1, 500);
    return int.tryParse('${v ?? ''}')?.clamp(1, 500) ?? fallback;
  }

  /// Fallback only (Worker person/popular down): aggregate cast
  /// from popular discover titles. Returns null on no answer.
  Future<(List<Map>, int)?> _popularViaDiscover(int page) async {
    final lists = await Future.wait([
      tmdbViaWorker('discover/movie',
          {'page': '$page', 'sort_by': 'popularity.desc'}),
      tmdbViaWorker(
          'discover/tv', {'page': '$page', 'sort_by': 'popularity.desc'}),
    ]);
    final movies = _resultsOf(lists[0]);
    final shows = _resultsOf(lists[1]);
    if (movies.isEmpty && shows.isEmpty) return null;
    final titles = <(String, Map)>[
      for (final m in movies.take(6)) ('movie', m),
      for (final t in shows.take(4)) ('tv', t),
    ];
    final details = await Future.wait([
      for (final (kind, t) in titles)
        tmdbViaWorker('$kind/${t['id']}',
            {'append_to_response': 'credits'}),
    ]);
    final byId = <Object, Map>{};
    for (int i = 0; i < titles.length; i++) {
      final detail = details[i];
      final credits = detail is Map ? detail['credits'] : null;
      final cast = credits is Map ? credits['cast'] : null;
      if (cast is! List) continue;
      final title = titles[i].$2;
      for (final r in cast.take(12)) {
        if (r is! Map || r['id'] == null) continue;
        byId.putIfAbsent(
            r['id'] as Object,
            () => <String, dynamic>{
                  'id': r['id'],
                  'name': r['name'] ?? r['original_name'] ?? '',
                  'profile_path': r['profile_path'],
                  'popularity': r['popularity'] ?? 0,
                  'known_for_department': r['known_for_department'] ?? '',
                  'known_for': <Map>[title],
                });
      }
    }
    if (byId.isEmpty) return null;
    final people = byId.values.toList()
      ..sort((a, b) => ((b['popularity'] as num?) ?? 0)
          .compareTo((a['popularity'] as num?) ?? 0));
    final totalMovie = _totalPagesOf(lists[0], page);
    final totalTv = _totalPagesOf(lists[1], page);
    final total = totalMovie > totalTv ? totalMovie : totalTv;
    return (people.take(60).toList(), total);
  }

  static bool _personPopularDead = false;

  Future<(List<Map>, int)?> _fetchPage(String query, int page) async {
    _adult = await _adultOn();
    List<Map> clean(List<Map> rows, {required bool photoRequired}) => [
          for (final r in rows)
            if ('${r['name'] ?? ''}'.isNotEmpty &&
                (!photoRequired ||
                    '${r['profile_path'] ?? ''}'.isNotEmpty) &&
                _adSafe(r, _adult))
              r
        ];
    if (query.isNotEmpty) {
      final data = await tmdbViaWorker('search/person', {
        'query': query,
        'page': '$page',
        'include_adult': _adult ? 'true' : 'false',
        'language': 'en-US',
      });
      if (data is Map && data['results'] is List) {
        return (
          clean(_resultsOf(data), photoRequired: false),
          _totalPagesOf(data, page)
        );
      }
      return null;
    }
    if (!_personPopularDead) {
      final direct = await tmdbViaWorker(
          'person/popular', {'page': '$page', 'language': 'en-US'});
      final people = clean(_resultsOf(direct), photoRequired: true);
      if (people.isNotEmpty) {
        return (people, _totalPagesOf(direct, page));
      }
      _personPopularDead = true;
    }
    final fb = await _popularViaDiscover(page);
    if (fb == null) return null;
    return (clean(fb.$1, photoRequired: true), fb.$2);
  }

  static const String _cacheKey = 'castPopularCacheV1';

  Future<List<Map>> _readCache() async {
    try {
      final raw = await getPref(_cacheKey);
      if (raw == null || raw.isEmpty) return const [];
      final j = jsonDecode(raw);
      if (j is! List) return const [];
      return [for (final r in j) if (r is Map && r['id'] != null) r];
    } catch (_) {
      return const [];
    }
  }

  void _writeCache(List<Map> people) {
    final slim = [
      for (final r in people.take(60))
        <String, dynamic>{
          'id': r['id'],
          'name': r['name'] ?? '',
          'profile_path': r['profile_path'],
          'popularity': r['popularity'] ?? 0,
          'known_for_department': r['known_for_department'] ?? '',
          'known_for': [
            if (r['known_for'] is List &&
                (r['known_for'] as List).isNotEmpty &&
                (r['known_for'] as List).first is Map)
              <String, dynamic>{
                for (final k in const [
                  'id', 'title', 'name', 'poster_path',
                  'release_date', 'first_air_date', 'media_type',
                ])
                  k: ((r['known_for'] as List).first as Map)[k],
              },
          ],
        },
    ];
    setPref(_cacheKey, jsonEncode(slim));
  }

  Future<void> _load(String query) async {
    final seq = ++_seq;
    _activeQuery = query.trim();
    _page = 1;
    _totalPages = 1;
    List<Map> cached = const [];
    if (_activeQuery.isEmpty) {
      _adult = await _adultOn();
      cached = [
        for (final r in await _readCache())
          if (_adSafe(r, _adult)) r
      ];
      if (!mounted || seq != _seq) return;
    }
    setState(() {
      _loading = cached.isEmpty;
      _failed = false;
      _note = '';
      if (cached.isNotEmpty) _people = cached;
    });
    (List<Map>, int)? fetched;
    try {
      fetched = await _fetchPage(_activeQuery, 1);
    } catch (_) {
      fetched = null;
    }
    if (!mounted || seq != _seq) return;
    setState(() {
      _loading = false;
      if (fetched != null) {
        _people = fetched.$1;
        _totalPages = fetched.$2;
        _failed = false;
        if (_activeQuery.isEmpty && fetched.$1.isNotEmpty) {
          _writeCache(fetched.$1);
        }
      } else if (cached.isNotEmpty) {
        _people = cached;
        _failed = false;
        _note = tr('Showing saved cast — could not refresh. '
            'Check your internet and try again.');
      } else {
        _people = const [];
        _failed = true;
      }
    });
  }

  Future<void> _loadMore() async {
    if (_loadingMore || _page >= _totalPages) return;
    final failedAt = _moreFailedAt;
    if (failedAt != null &&
        DateTime.now().difference(failedAt) <
            const Duration(seconds: 5)) {
      return;
    }
    final seq = _seq;
    final next = _page + 1;
    setState(() => _loadingMore = true);
    (List<Map>, int)? fetched;
    try {
      fetched = await _fetchPage(_activeQuery, next);
    } catch (_) {
      fetched = null;
    }
    if (!mounted || seq != _seq) return;
    if (fetched == null) _moreFailedAt = DateTime.now();
    setState(() {
      _loadingMore = false;
      if (fetched != null) {
        _page = next;
        _totalPages = fetched.$2;
        final seen = {for (final r in _people) r['id']};
        _people = [
          ..._people,
          for (final r in fetched.$1)
            if (seen.add(r['id'])) r,
        ];
        if (fetched.$1.isEmpty) _totalPages = _page;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final p = MediaQuery.paddingOf(context);
    final wide = MediaQuery.sizeOf(context).width >= 560;
    // Search morph overlay (Ruposh 2026-12-29, same as Studios/
    // Stars): at rest title + big search bar; scrolling morphs it
    // into a minimal liquid-glass pill overlay, title slides/fades
    // away, grid scrolls behind the glass. Bottom padding keeps
    // the last row clear of the shell nav, as before.
    final double rest =
        p.top + 126 + (_note.isNotEmpty ? 70 : 0);
    final Widget scroll = CustomScrollView(
      controller: _scroll,
      physics: const BouncingScrollPhysics(),
      cacheExtent: 400,
      slivers: [
        if (_loading)
          SliverFillRemaining(
            hasScrollBody: false,
            child: Padding(
              padding: EdgeInsets.only(top: rest),
              child: Center(child: Text(tr('Loading…'))),
            ),
          )
        else if (_failed)
          SliverFillRemaining(
            hasScrollBody: false,
            child: Padding(
              padding: EdgeInsets.only(top: rest),
              child: Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Text(tr('Could not load.')),
                const SizedBox(height: 12),
                FilledButton(
                    onPressed: () => _load(_q.text),
                    child: Text(tr('Try again'))),
              ]),
              ),
            ),
          )
        else if (_people.isEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: Padding(
              padding: EdgeInsets.only(top: rest),
              child: Center(child: Text(tr('No people found.'))),
            ),
          )
        else
          SliverPadding(
            padding: EdgeInsets.fromLTRB(14, rest + 8, 14, p.bottom + 96),
            sliver: SliverGrid.builder(
              addAutomaticKeepAlives: false,
              gridDelegate:
                  SliverGridDelegateWithFixedCrossAxisCount(
                // Old grid: 3 columns, 4 from 560px.
                crossAxisCount: wide ? 4 : 3,
                mainAxisSpacing: 18,
                crossAxisSpacing: 10,
                childAspectRatio: 0.72 / fontGrow(context),
              ),
              itemCount: _people.length + (_loadingMore ? 1 : 0),
              itemBuilder: (_, i) {
                if (i >= _people.length) {
                  return Center(child: Text(tr('Loading…')));
                }
                final person = _people[i];
                final name = '${person['name'] ?? ''}';
                final photo = person['profile_path'];
                final known = person['known_for'];
                var knownTitle = '';
                if (known is List) {
                  for (final k in known) {
                    if (k is Map && _adSafe(k, _adult)) {
                      knownTitle =
                          '${k['title'] ?? k['name'] ?? ''}';
                      if (knownTitle.isNotEmpty) break;
                    }
                  }
                }
                return RepaintBoundary(
                  child: GestureDetector(
                    // Grid tap = full profile (Stars section
                    // inside), old {full:true}.
                    onTap: () => pushOnce(
                        context,
                        MaterialPageRoute(
                            builder: (_) => _PersonPage(
                                person: person, full: true))),
                    child: Column(children: [
                      Expanded(
                        child: Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(
                                maxWidth: 120, maxHeight: 120),
                            child: AspectRatio(
                              aspectRatio: 1,
                              child: ClipOval(
                                child: photo is String &&
                                        photo.isNotEmpty
                                    ? CachedImage(
                                        'https://image.tmdb.org/t/p/w185$photo',
                                        cacheWidth: 185,
                                        fit: BoxFit.cover,
                                        errorBuilder:
                                            (_, __, ___) =>
                                                _initial(name, c),
                                      )
                                    : _initial(name, c),
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(name,
                          maxLines: 1,
                          textAlign: TextAlign.center,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700)),
                      if (knownTitle.isNotEmpty)
                        Text(knownTitle,
                            maxLines: 1,
                            textAlign: TextAlign.center,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 11,
                                color: c.onSurfaceVariant)),
                    ]),
                  ),
                );
              },
            ),
          ),
      ],
    );
    return Stack(children: [
      Positioned.fill(child: scroll),
      studioMorphHeader(
        context,
        collapse: _collapse,
        title: tr('Cast'),
        busy: _loading && _people.isNotEmpty,
        extra: _note.isEmpty
            ? null
            : Material(
                color: Colors.black.withValues(alpha: .55),
                borderRadius: BorderRadius.circular(16),
                child: Padding(
                  padding:
                      const EdgeInsets.fromLTRB(14, 4, 6, 4),
                  child: Row(children: [
                    Expanded(child: Text(_note)),
                    TextButton(
                        onPressed: () => _load(_q.text),
                        child: Text(tr('Retry'))),
                  ]),
                ),
              ),
        field: (double t) => TextField(
          key: const ValueKey<String>('cast-search'),
          controller: _q,
          textInputAction: TextInputAction.search,
          onChanged: (v) {
            setState(() {});
            _debounce?.cancel();
            // Old debounce: 350 ms.
            _debounce = Timer(const Duration(milliseconds: 350), () {
              if (mounted && v.trim() != _activeQuery) _load(v);
            });
          },
          onSubmitted: (v) {
            _debounce?.cancel();
            _load(v);
          },
          style: TextStyle(
              color: c.onSurface,
              fontSize: ui.lerpDouble(16, 14, t)),
          decoration: InputDecoration(
            hintText: tr('Search actors'),
            hintStyle: TextStyle(
                color: c.onSurface.withValues(alpha: .55)),
            prefixIcon: Icon(Icons.search,
                color: c.onSurface.withValues(alpha: .7),
                size: ui.lerpDouble(24, 20, t)),
            isDense: true,
            contentPadding:
                const EdgeInsets.symmetric(vertical: 10),
            suffixIcon: Row(mainAxisSize: MainAxisSize.min, children: [
              VoiceMicButton(
                  controller: _q,
                  mode: VoiceMode.search,
                  size: 34,
                  iconSize: 19,
                  onSearch: (v) {
                    _debounce?.cancel();
                    _load(v);
                  }),
              if (_q.text.isNotEmpty)
                IconButton(
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () {
                      _debounce?.cancel();
                      _q.clear();
                      _load('');
                    }),
            ]),
            border: InputBorder.none,
          ),
        ),
      ),
    ]);
  }

  Widget _initial(String name, ColorScheme c) => Container(
        color: c.surfaceContainerHighest,
        alignment: Alignment.center,
        child: Text(name.isEmpty ? '?' : name[0].toUpperCase(),
            style: const TextStyle(fontSize: 36, fontWeight: FontWeight.w800)),
      );
}

/// One merged work row (old cpGroup): same title once, roles
/// merged, max episode count kept.
class _Work {
  _Work(this.m);
  final Map m;
  final List<String> roles = [];
  int episodes = 0;
}

/// Open a TMDB person profile from a title's cast row (old
/// castOpen {full:false}: a Stars match goes straight to Stars).
void openCastPerson(BuildContext context, Map person) => pushOnce(
    context,
    MaterialPageRoute<void>(
        builder: (_) => _PersonPage(person: person, full: false)));

class _PersonPage extends StatefulWidget {
  const _PersonPage({required this.person, this.full = true});
  final Map person;

  /// true from the Cast grid: full profile with Stars section.
  /// false from a title's cast row: a Stars match goes straight
  /// to the Stars page (old castOpen {full:false}).
  final bool full;
  @override
  State<_PersonPage> createState() => _PersonPageState();
}

class _PersonPageState extends State<_PersonPage> {
  Map? _detail;
  Map? _external;
  List<Map> _cast = const [];
  List<Map> _crew = const [];
  List<String> _photos = const [];
  bool _loaded = false;
  bool _adult = false;
  StarItem? _star;
  int _knownCredits = 0;
  // title-key -> catalogue item (poster first, DUB, source label)
  Map<String, ShowItem> _catHits = const {};
  final Map<String, int> _shown = {};

  String get _name =>
      '${_detail?['name'] ?? widget.person['name'] ?? ''}';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    _adult = await _adultOn();
    final name = '${widget.person['name'] ?? ''}'.trim();
    // Adult gate (old): adult person + 18+ off = locked toast.
    if (!_adult && widget.person['adult'] == true) {
      _locked();
      return;
    }
    // Stars crossover before TMDB detail (old order).
    StarItem? star;
    if (_adult && name.isNotEmpty) {
      star = await _findStar(name);
      if (!mounted) return;
      if (star != null && !widget.full) {
        Navigator.of(context).pushReplacement(MaterialPageRoute<void>(
            builder: (_) =>
                ActressProfileScreen(name: star!.name, star: star)));
        return;
      }
    }
    var id = widget.person['id'];
    if (id == null && name.isNotEmpty) {
      final search = await tmdbViaWorker('search/person', {
        'query': name,
        'page': '1',
        'include_adult': _adult ? 'true' : 'false',
        'language': 'en-US',
      });
      if (!mounted) return;
      final rows = _CastScreenState._resultsOf(search);
      Map? hit;
      for (final r in rows) {
        if (_srcNorm('${r['name'] ?? ''}') == _srcNorm(name)) {
          hit = r;
          break;
        }
      }
      id = (hit ?? (rows.isEmpty ? null : rows.first))?['id'];
    }
    if (id == null) {
      if (mounted) setState(() => _loaded = true);
      return;
    }
    final one = await tmdbViaWorker('person/$id', {
      'language': 'en-US',
      'append_to_response': 'combined_credits,external_ids,images',
    });
    if (!mounted) return;
    final detail = one is Map && one['id'] != null ? one : null;
    if (detail != null && detail['adult'] == true && !_adult) {
      _locked();
      return;
    }
    // Full profile: re-check Stars with the TMDB name (old).
    if (_adult && star == null && detail != null) {
      star = await _findStar('${detail['name'] ?? ''}');
      if (!mounted) return;
    }
    final credits = detail?['combined_credits'];
    bool okWork(dynamic r) =>
        r is Map &&
        (r['media_type'] == 'movie' || r['media_type'] == 'tv') &&
        _adSafe(r, _adult);
    final cast = credits is Map && credits['cast'] is List
        ? [for (final r in credits['cast'] as List) if (okWork(r)) r as Map]
        : <Map>[];
    final crew = credits is Map && credits['crew'] is List
        ? [for (final r in credits['crew'] as List) if (okWork(r)) r as Map]
        : <Map>[];
    final profiles = (detail?['images'] as Map?)?['profiles'];
    setState(() {
      _loaded = true;
      _detail = detail;
      _star = star;
      final ext = detail?['external_ids'];
      _external = ext is Map ? ext : null;
      _cast = cast;
      _crew = crew;
      // Old Known Credits: unique adult-safe movie/tv titles.
      _knownCredits = {
        for (final r in [...cast, ...crew]) '${r['media_type']}${r['id']}'
      }.length;
      _photos = profiles is List
          ? [
              for (final r in profiles)
                if (r is Map && r['file_path'] is String)
                  r['file_path'] as String
            ].toList()
          : const [];
    });
    _fillCatalogue();
  }

  void _locked() {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(tr(
            'Adult is locked. Turn on “I am above 18” in Settings.'))));
    Navigator.of(context).maybePop();
  }

  Future<void> _fillCatalogue() async {
    try {
      final cat = await ShowCatalogue.load();
      final out = <String, ShowItem>{};
      for (final r in _knownFor()) {
        final title = '${r['title'] ?? r['name'] ?? ''}'.trim();
        if (title.isEmpty) continue;
        final year =
            '${r['release_date'] ?? r['first_air_date'] ?? ''}'
                .split('-')
                .first;
        for (final f in cat.search(title, limit: 10)) {
          if (showCleanKey(f.title) != showCleanKey(title)) continue;
          if (year.isNotEmpty && f.year.isNotEmpty && f.year != year) {
            continue;
          }
          out[showCleanKey(title)] = f;
          break;
        }
      }
      if (mounted && out.isNotEmpty) setState(() => _catHits = out);
    } catch (_) {}
  }

  // Memoized: _knownFor/_groups merge+sort all credits; they ran
  // on every build and per horizontal item (profile opener hitch).
  List<Map>? _knownForCache;
  List<(String, bool, List<_Work>)>? _groupsCache;
  int _memoKey = -1;
  void _memoCheck() {
    final int k = Object.hash(_cast.length, _crew.length,
        _cast.isEmpty ? 0 : identityHashCode(_cast.first),
        _crew.isEmpty ? 0 : identityHashCode(_crew.first));
    if (k != _memoKey) {
      _memoKey = k;
      _knownForCache = null;
      _groupsCache = null;
    }
  }

  /// Old Known-for: poster required, deduped, top 14 popularity.
  List<Map> _knownFor() {
    _memoCheck();
    if (_knownForCache != null) return _knownForCache!;
    final seen = <String>{};
    final rows = [
      for (final r in [..._cast, ..._crew])
        if ('${r['poster_path'] ?? ''}'.isNotEmpty &&
            seen.add('${r['media_type']}${r['id']}'))
          r
    ]..sort((a, b) => ((b['popularity'] as num?) ?? 0)
        .compareTo((a['popularity'] as num?) ?? 0));
    return _knownForCache = rows.take(14).toList();
  }

  /// Old work grouping: Acting first, crew departments by size,
  /// rows deduped with merged roles, date desc then popularity.
  List<(String, bool, List<_Work>)> _groups() {
    _memoCheck();
    if (_groupsCache != null) return _groupsCache!;
    List<_Work> merge(List<Map> rows, bool acting) {
      final byKey = <String, _Work>{};
      for (final r in rows) {
        final w = byKey.putIfAbsent(
            '${r['media_type']}${r['id']}', () => _Work(r));
        final role = '${acting ? r['character'] ?? '' : r['job'] ?? ''}';
        if (role.isNotEmpty && !w.roles.contains(role)) {
          w.roles.add(role);
        }
        final ep = (r['episode_count'] as num?)?.toInt() ?? 0;
        if (ep > w.episodes) w.episodes = ep;
      }
      String date(Map r) =>
          '${r['release_date'] ?? r['first_air_date'] ?? ''}';
      return byKey.values.toList()
        ..sort((a, b) {
          final da = date(a.m), db = date(b.m);
          if (da == db) {
            return ((b.m['popularity'] as num?) ?? 0)
                .compareTo((a.m['popularity'] as num?) ?? 0);
          }
          if (da.isEmpty) return 1;
          if (db.isEmpty) return -1;
          return db.compareTo(da);
        });
    }

    final out = <(String, bool, List<_Work>)>[];
    final acting = merge(_cast, true);
    if (acting.isNotEmpty) out.add(('Acting', true, acting));
    final byDept = <String, List<Map>>{};
    for (final r in _crew) {
      byDept.putIfAbsent('${r['department'] ?? 'Crew'}', () => []).add(r);
    }
    final depts = byDept.keys.toList()
      ..sort((a, b) => byDept[b]!.length.compareTo(byDept[a]!.length));
    for (final d in depts) {
      out.add((d, false, merge(byDept[d]!, false)));
    }
    return _groupsCache = out;
  }

  /// Exact age (old): birthday not yet reached this year = -1;
  /// for Died, age at death. Null when unknown/out of range.
  int? _ageAt(String birthday, String? on) {
    final b = DateTime.tryParse(birthday);
    if (b == null) return null;
    final t = on == null ? DateTime.now() : DateTime.tryParse(on);
    if (t == null) return null;
    var age = t.year - b.year;
    if (t.isBefore(DateTime(t.year, b.month, b.day))) age--;
    return age >= 0 && age < 130 ? age : null;
  }

  void _openCredit(Map r) {
    // Old: credit tap opens the TMDB title detail.
    pushOnce(
        context,
        MaterialPageRoute<void>(
            builder: (_) => _TmdbTitlePage(
                kind: '${r['media_type'] ?? 'movie'}',
                id: r['id'],
                title: '${r['title'] ?? r['name'] ?? ''}')));
  }

  Widget _chip(String t) => Container(
        margin: const EdgeInsets.only(top: 3),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: .65),
            borderRadius: BorderRadius.circular(6)),
        child: Text(t,
            style: const TextStyle(
                color: Colors.white,
                fontSize: 10,
                fontWeight: FontWeight.w700)),
      );

  Widget _posterCard(Map r, {double width = 104}) {
    final title = '${r['title'] ?? r['name'] ?? ''}';
    final hit = _catHits[showCleanKey(title)];
    final tmdbPoster = '${r['poster_path'] ?? ''}'.isNotEmpty
        ? 'https://image.tmdb.org/t/p/w342${r['poster_path']}'
        : '';
    // Catalogue poster first (old nfCard), TMDB as fallback.
    final poster = (hit != null && hit.poster.isNotEmpty)
        ? hit.poster
        : tmdbPoster;
    return SizedBox(
      width: width,
      child: InkWell(
        onTap: () => _openCredit(r),
        borderRadius: BorderRadius.circular(14),
        child: Stack(children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: poster.isNotEmpty
                ? CachedImage(poster,
                    width: width,
                    height: width * 1.5,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => tmdbPoster.isNotEmpty &&
                            poster != tmdbPoster
                        ? CachedImage(tmdbPoster,
                            width: width,
                            height: width * 1.5,
                            fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) => _posterPh(width))
                        : _posterPh(width))
                : _posterPh(width),
          ),
          Positioned(
            left: 6,
            bottom: 6,
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (hit != null && hit.dub) _chip('DUB'),
                  // Source label is admin-only (old app srcNameOk).
                  if (adminVerified.value)
                    _chip(hit?.primarySite.isNotEmpty == true
                        ? hit!.primarySite
                        : 'TMDB'),
                ]),
          ),
        ]),
      ),
    );
  }

  Widget _posterPh(double width) => Container(
        width: width,
        height: width * 1.5,
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        alignment: Alignment.center,
        child: const Icon(Icons.movie_outlined),
      );

  /// Old work grid (cp-gg): 3 cols (4 wide), poster, title 2
  /// lines, year · role · episodes; 40 at a time, Show more.
  /// Slivers, not a shrinkWrap GridView inside a ListView: the
  /// shrinkWrap grid built + laid out + image-loaded ALL 40
  /// cards of EVERY department group before the profile's first
  /// frame, however far below the fold. As a SliverGrid only
  /// the visible rows (plus cacheExtent) build; same delegate,
  /// spacing and card body, so layout is unchanged.
  List<Widget> _workSlivers(String group, bool acting, List<_Work> rows) {
    final shown = _shown[group] ?? 40;
    final c = Theme.of(context).colorScheme;
    final wide = MediaQuery.sizeOf(context).width >= 560;
    return [
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        sliver: SliverGrid.builder(
        addAutomaticKeepAlives: false,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: wide ? 4 : 3,
          mainAxisSpacing: 16,
          crossAxisSpacing: 10,
          childAspectRatio: 0.58 / fontGrow(context),
        ),
        itemCount: shown.clamp(0, rows.length),
        itemBuilder: (_, i) {
          final w = rows[i];
          final r = w.m;
          final title = '${r['title'] ?? r['name'] ?? ''}';
          final year =
              '${r['release_date'] ?? r['first_air_date'] ?? ''}'
                  .split('-')
                  .first;
          final role = acting
              ? (w.roles.isEmpty
                  ? ''
                  : '${tr('as')} ${w.roles.take(2).join(' / ')}')
              : w.roles.take(3).join(', ');
          final sub = [
            year,
            role,
            if (w.episodes > 1) '${w.episodes} ${tr('episodes')}',
          ].where((e) => e.isNotEmpty).join(' · ');
          return InkWell(
            onTap: () => _openCredit(r),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: '${r['poster_path'] ?? ''}'.isNotEmpty
                          ? CachedImage(
                              'https://image.tmdb.org/t/p/w342${r['poster_path']}',
                              cacheWidth: 342,
                              width: double.infinity,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => Container(
                                  color: c.surfaceContainerHighest,
                                  alignment: Alignment.center,
                                  child: Padding(
                                      padding: const EdgeInsets.all(8),
                                      child: Text(title,
                                          textAlign: TextAlign.center,
                                          style: const TextStyle(
                                              fontSize: 12)))))
                          : Container(
                              color: c.surfaceContainerHighest,
                              alignment: Alignment.center,
                              child: Padding(
                                  padding: const EdgeInsets.all(8),
                                  child: Text(title,
                                      textAlign: TextAlign.center,
                                      style:
                                          const TextStyle(fontSize: 12)))),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 12, fontWeight: FontWeight.w600)),
                  if (sub.isNotEmpty)
                    Text(sub,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 11, color: c.onSurfaceVariant)),
                ]),
          );
        },
        ),
      ),
      if (rows.length > shown)
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(14, 8, 14, 0),
          sliver: SliverToBoxAdapter(
            // Centred like the old Column child (crossAxis center).
            child: Align(
              child: Glass(
                radius: 14,
                padding: const EdgeInsets.symmetric(
                    horizontal: 18, vertical: 10),
                onTap: () => setState(() => _shown[group] = shown + 40),
                child: Text(tr('Show more')),
              ),
            ),
          ),
        ),
    ];
  }

  /// Old spInfo rows for the Stars crossover section.
  List<(String, String, bool)> _starInfo(StarItem st) {
    final r = st.raw;
    final out = <(String, String, bool)>[];
    void add(String label, Object? v, [bool wide = false]) {
      final s = '${v ?? ''}'.trim();
      if (s.isNotEmpty && s != 'null') out.add((tr(label), s, wide));
    }

    String cap(Object? v) {
      final s = '${v ?? ''}';
      return s.isEmpty ? '' : s[0].toUpperCase() + s.substring(1);
    }

    String yn(Object? v) => v == 1 ? tr('Yes') : v == 0 ? tr('No') : '';
    var age = 0;
    final bd = '${r['bd'] ?? ''}';
    if (RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(bd)) {
      age = _ageAt(bd, null) ?? 0;
    } else {
      final ag = int.tryParse('${r['ag'] ?? ''}') ?? 0;
      if (ag >= 18 && ag <= 80) {
        age = ag + (DateTime.now().year - 2026).clamp(0, 99);
      }
    }
    final uv = num.tryParse('${r['uv'] ?? ''}');
    final v = num.tryParse('${r['v'] ?? ''}') ?? 0;
    if (uv != null && uv >= 0) {
      add('Unique videos', uv.toInt().toString());
    } else if (v > 0) {
      add('Videos on source', v.toInt().toString());
    }
    if (age >= 18 && age <= 90) add('Age', age);
    add('Born', bd);
    add('Birthplace', r['p']);
    add('Eyes', '${r['e'] ?? ''}'.isEmpty ? '' : tr('${r['e']}'));
    add('Ethnicity', '${r['r'] ?? ''}'.isEmpty ? '' : tr('${r['r']}'));
    final w = num.tryParse('${r['w'] ?? ''}') ?? 0;
    add('Weight', w > 0 ? '${w.toInt()} kg' : '');
    add('Hair length', '${r['hl'] ?? ''}'.isEmpty ? '' : tr('${r['hl']}'));
    add('Body type', '${r['bt'] ?? ''}'.isEmpty ? '' : tr('${r['bt']}'));
    add('Breasts', '${r['b'] ?? ''}'.isEmpty ? '' : tr(cap(r['b'])));
    add('Butt', '${r['y'] ?? ''}'.isEmpty ? '' : tr(cap(r['y'])));
    add('Tattoos', yn(r['o']));
    add('Piercings', yn(r['x']));
    add('Star sign', '${r['zs'] ?? ''}'.isEmpty ? '' : tr('${r['zs']}'));
    add('Blood type', r['bl']);
    add('Shoe size', '${r['sh'] ?? ''}'.isEmpty ? '' : '${r['sh']} cm');
    add('Orientation', '${r['so'] ?? ''}'.isEmpty ? '' : tr('${r['so']}'));
    final cy = int.tryParse('${r['cy'] ?? ''}') ?? 0;
    add('Career started', cy >= 1960 ? cy : '');
    add('Studios', r['st'] is List ? (r['st'] as List).join(', ') : '', true);
    add('Hobbies', r['hb'], true);
    add('Instagram followers', r['ig']);
    return out;
  }

  Widget _infoGrid(List<(String, String, bool)> rows) {
    final c = Theme.of(context).colorScheme;
    // Old .sp-g: soft filled cards (rgba white .07, radius 12,
    // padding 8x11, label 10.5 muted, value 13 semibold), not
    // plain text and not heavy glass.
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Wrap(spacing: 8, runSpacing: 8, children: [
        for (final (label, value, wide) in rows)
          SizedBox(
            width: wide
                ? double.infinity
                : (MediaQuery.sizeOf(context).width - 16 * 2 - 4 - 8) / 2,
            child: Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
              decoration: BoxDecoration(
                color: c.onSurface.withValues(alpha: .07),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label,
                        style: TextStyle(
                            fontSize: 10.5,
                            color:
                                c.onSurface.withValues(alpha: .6))),
                    const SizedBox(height: 2),
                    Text(value,
                        style: const TextStyle(
                            fontSize: 13, fontWeight: FontWeight.w600)),
                  ]),
            ),
          ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final name = _name;
    final photo =
        _detail?['profile_path'] ?? widget.person['profile_path'];
    final bio = '${_detail?['biography'] ?? ''}';
    final also = _detail?['also_known_as'];
    final alsoText = also is List && also.isNotEmpty
        ? '${tr('Also known as')}: ${also.take(6).join(', ')}'
        : '';
    final dept = '${_detail?['known_for_department'] ?? ''}';
    final gender = switch (_detail?['gender']) {
      1 => tr('Female'),
      2 => tr('Male'),
      3 => tr('Non-binary'),
      _ => '',
    };
    final birthday = '${_detail?['birthday'] ?? ''}';
    final deathday = '${_detail?['deathday'] ?? ''}';
    final age = birthday.isEmpty ? null : _ageAt(birthday, null);
    final deathAge =
        (birthday.isEmpty || deathday.isEmpty)
            ? null
            : _ageAt(birthday, deathday);
    final place = '${_detail?['place_of_birth'] ?? ''}';
    final info = <(String, String, bool)>[
      if (dept.isNotEmpty) (tr('Known for'), tr(dept), false),
      if (_knownCredits > 0)
        (tr('Known Credits'), '$_knownCredits', false),
      if (gender.isNotEmpty) (tr('Gender'), gender, false),
      if (birthday.isNotEmpty)
        (
          tr('Born'),
          deathday.isEmpty && age != null ? '$birthday ($age)' : birthday,
          false
        ),
      if (deathday.isNotEmpty)
        (
          tr('Died'),
          deathAge != null ? '$deathday ($deathAge)' : deathday,
          false
        ),
      if (place.isNotEmpty) (tr('Birthplace'), place, false),
    ];
    final socials = <(String, String, String)>[
      if ('${_external?['instagram_id'] ?? ''}'.isNotEmpty)
        ('instagram', 'Instagram',
            'https://www.instagram.com/${_external!['instagram_id']}'),
      if ('${_external?['twitter_id'] ?? ''}'.isNotEmpty)
        ('x', 'X / Twitter',
            'https://twitter.com/${_external!['twitter_id']}'),
      if ('${_external?['facebook_id'] ?? ''}'.isNotEmpty)
        ('facebook', 'Facebook',
            'https://www.facebook.com/${_external!['facebook_id']}'),
      if ('${_external?['tiktok_id'] ?? ''}'.isNotEmpty)
        ('tiktok', 'TikTok',
            'https://www.tiktok.com/@${_external!['tiktok_id']}'),
      if ('${_external?['youtube_id'] ?? ''}'.isNotEmpty)
        ('youtube', 'YouTube',
            'https://www.youtube.com/@${_external!['youtube_id']}'),
      if ('${_external?['imdb_id'] ?? ''}'.isNotEmpty)
        ('imdb', 'IMDb',
            'https://www.imdb.com/name/${_external!['imdb_id']}'),
      if ('${_detail?['homepage'] ?? ''}'.startsWith('http'))
        ('web', tr('Website'), '${_detail!['homepage']}'),
    ];
    final groups = _groups();
    return Scaffold(
      body: Column(children: [
        _CastHeader(title: name),
        Expanded(
          child: !_loaded
              ? Center(child: Text(tr('Loading…')))
              // Slivers: the old ListView(children:) built the
              // whole profile eagerly, including every shrinkWrap
              // work grid below the fold (40 cards x each group,
              // with poster loads) before the first frame. Header
              // blocks stay one box adapter; work grids are lazy
              // slivers. Same paddings/spacings/order as before.
              : NotificationListener<ScrollNotification>(
                  onNotification: (n) {
                    if (n.metrics.axis == Axis.vertical &&
                        n.metrics.pixels >=
                            n.metrics.maxScrollExtent - 900) {
                      var grew = false;
                      for (final (group, _, rows) in groups) {
                        final shown = _shown[group] ?? 40;
                        if (rows.length > shown) {
                          _shown[group] = shown + 40;
                          grew = true;
                        }
                      }
                      if (grew) setState(() {});
                    }
                    return false;
                  },
                  child: CustomScrollView(
                  physics: const BouncingScrollPhysics(),
                  cacheExtent: 400,
                  slivers: [
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(14, 6, 14, 0),
                      sliver: SliverToBoxAdapter(
                        child: Column(
                          crossAxisAlignment:
                              CrossAxisAlignment.stretch,
                          children: [
                    Row(children: [
                      CircleAvatar(
                        radius: 48,
                        backgroundImage:
                            photo is String && photo.isNotEmpty
                                ? DiskImage(
                                    'https://image.tmdb.org/t/p/w185$photo')
                                : null,
                        child: photo is String && photo.isNotEmpty
                            ? null
                            : Text(
                                name.isEmpty
                                    ? '?'
                                    : name[0].toUpperCase(),
                                style: const TextStyle(
                                    fontSize: 30,
                                    fontWeight: FontWeight.w800)),
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(name,
                                  style: const TextStyle(
                                      fontSize: 20,
                                      fontWeight: FontWeight.w800)),
                              if (alsoText.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(top: 8),
                                  child: Text(alsoText,
                                      style: TextStyle(
                                          fontSize: 12,
                                          height: 1.4,
                                          color: c.onSurfaceVariant)),
                                ),
                            ]),
                      ),
                    ]),
                    if (socials.isNotEmpty) ...[
                      const SizedBox(height: 14),
                      Wrap(spacing: 10, runSpacing: 10, children: [
                        for (final (kind, label, url) in socials)
                          Glass(
                            radius: 14,
                            padding: EdgeInsets.zero,
                            semanticLabel: label,
                            // Direct in the phone's own social app
                            // (old openApp, package-pinned): never
                            // Chrome-first, never the in-app WebView.
                            onTap: () async {
                              final ok = await openSocialApp(url);
                              if (!ok && context.mounted) {
                                ScaffoldMessenger.of(context)
                                    .showSnackBar(SnackBar(
                                        content: Text(tr(
                                            'Could not open the link'))));
                              }
                            },
                            child: SizedBox(
                                width: 44,
                                height: 44,
                                child: _BrandIcon(kind)),
                          ),
                      ]),
                    ],
                    if (_star != null) ...[
                      const SizedBox(height: 20),
                      Text(tr('Stars'),
                          style: const TextStyle(
                              fontSize: 18, fontWeight: FontWeight.w800)),
                      const SizedBox(height: 8),
                      _infoGrid(_starInfo(_star!)),
                      const SizedBox(height: 10),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Glass(
                          radius: 14,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 16, vertical: 10),
                          onTap: () => Navigator.of(context)
                              .pushReplacement(MaterialPageRoute<void>(
                                  builder: (_) => ActressProfileScreen(
                                      name: _star!.name, star: _star))),
                          child: Text(tr('Open Stars page and videos')),
                        ),
                      ),
                      const SizedBox(height: 20),
                      const Text('TMDB',
                          style: TextStyle(
                              fontSize: 18, fontWeight: FontWeight.w800)),
                    ],
                    if (info.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      _infoGrid(info),
                    ],
                    if (bio.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      // Collapsible, open by default (old <details open>).
                      // Old <details open><summary>: the triangle
                      // sits LEFT of "Biography" (▼ open / ▶ closed),
                      // 16px semibold, bio 13px/1.55 below.
                      _BioDetails(bio: bio),
                    ],
                    if (_knownFor().isNotEmpty) ...[
                      const SizedBox(height: 20),
                      Text(tr('Known for'),
                          style: const TextStyle(
                              fontSize: 18, fontWeight: FontWeight.w800)),
                      const SizedBox(height: 8),
                      SizedBox(
                        height: 156,
                        child: ListView.separated(
                          addAutomaticKeepAlives: false,
                          scrollDirection: Axis.horizontal,
                          clipBehavior: Clip.none,
                          // ~3 posters ahead: built+decoded before
                          // they slide in, not on the arrival frame.
                          cacheExtent: 360,
                          itemCount: _knownFor().length,
                          separatorBuilder: (_, __) =>
                              const SizedBox(width: 10),
                          itemBuilder: (_, i) =>
                              _posterCard(_knownFor()[i]),
                        ),
                      ),
                    ],
                    if (_photos.isNotEmpty) ...[
                      const SizedBox(height: 20),
                      Text(tr('Photos'),
                          style: const TextStyle(
                              fontSize: 18, fontWeight: FontWeight.w800)),
                      const SizedBox(height: 8),
                      SizedBox(
                        height: 170,
                        child: ListView.separated(
                          addAutomaticKeepAlives: false,
                          scrollDirection: Axis.horizontal,
                          clipBehavior: Clip.none,
                          cacheExtent: 360,
                          itemCount: _photos.length,
                          separatorBuilder: (_, __) =>
                              const SizedBox(width: 10),
                          itemBuilder: (_, i) => ClipRRect(
                            borderRadius: BorderRadius.circular(12),
                            child: CachedImage(
                                'https://image.tmdb.org/t/p/w342${_photos[i]}',
                                cacheWidth: 342,
                                height: 170,
                                fit: BoxFit.cover,
                                errorBuilder: (_, __, ___) =>
                                    const SizedBox(height: 170)),
                          ),
                        ),
                      ),
                    ],
                    if (groups.isEmpty && _loaded) ...[
                      const SizedBox(height: 20),
                      Text(tr('No works found.'),
                          style: TextStyle(color: c.onSurfaceVariant)),
                    ],
                          ],
                        ),
                      ),
                    ),
                    for (final (group, acting, rows) in groups) ...[
                      SliverPadding(
                        padding:
                            const EdgeInsets.fromLTRB(14, 20, 14, 8),
                        sliver: SliverToBoxAdapter(
                          child: Row(children: [
                            Text(tr(group),
                                style: const TextStyle(
                                    fontSize: 18,
                                    fontWeight: FontWeight.w800)),
                            const SizedBox(width: 6),
                            Text('${rows.length}',
                                style: TextStyle(
                                    fontSize: 12,
                                    color: c.onSurfaceVariant)),
                          ]),
                        ),
                      ),
                      ..._workSlivers(group, acting, rows),
                    ],
                    const SliverToBoxAdapter(
                        child: SizedBox(height: 40)),
                  ],
                  ),
                ),
        ),
      ]),
    );
  }
}

/// Old <details open> biography: ▼/▶ marker left of the title.
class _BioDetails extends StatefulWidget {
  const _BioDetails({required this.bio});
  final String bio;
  @override
  State<_BioDetails> createState() => _BioDetailsState();
}

class _BioDetailsState extends State<_BioDetails> {
  bool _open = true;
  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 0, 2, 14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        InkWell(
          onTap: () => setState(() => _open = !_open),
          child: Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(children: [
              Text(_open ? '▼' : '▶',
                  style: const TextStyle(fontSize: 12)),
              const SizedBox(width: 6),
              Text(tr('Biography'),
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w600)),
            ]),
          ),
        ),
        if (_open)
          Text(widget.bio,
              style: const TextStyle(fontSize: 13, height: 1.55)),
      ]),
    );
  }
}

/// Brand icons drawn like the old SO_SVG set (44px glass square,
/// 22px glyph), not generic Material icons.
class _BrandIcon extends StatelessWidget {
  const _BrandIcon(this.kind);
  final String kind;
  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.onSurface;
    if (kind == 'imdb') {
      return Center(
        child: Container(
          width: 30,
          height: 20,
          alignment: Alignment.center,
          decoration: BoxDecoration(
              border: Border.all(color: color, width: 1.8),
              borderRadius: BorderRadius.circular(4)),
          child: Text('IMDb',
              style: TextStyle(
                  color: color,
                  fontSize: 8,
                  fontWeight: FontWeight.w800)),
        ),
      );
    }
    return Center(
      child: SizedBox(
        width: 22,
        height: 22,
        child: CustomPaint(painter: _BrandPainter(kind, color)),
      ),
    );
  }
}

class _BrandPainter extends CustomPainter {
  _BrandPainter(this.kind, this.color);
  final String kind;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width / 24;
    canvas.scale(s);
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.9
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint()..color = color;
    switch (kind) {
      case 'instagram':
        canvas.drawRRect(
            RRect.fromRectAndRadius(
                const Rect.fromLTWH(3.5, 3.5, 17, 17),
                const Radius.circular(5)),
            stroke);
        canvas.drawCircle(const Offset(12, 12), 4, stroke);
        canvas.drawCircle(const Offset(17.2, 6.8), 1, fill);
      case 'facebook':
        final p = Path()
          ..moveTo(13.6, 21)
          ..lineTo(13.6, 13.4)
          ..lineTo(16.2, 13.4)
          ..lineTo(16.6, 10.4)
          ..lineTo(13.6, 10.4)
          ..lineTo(13.6, 8.5)
          ..quadraticBezierTo(13.6, 7, 15.1, 7)
          ..lineTo(16.7, 7)
          ..lineTo(16.7, 4.3)
          ..lineTo(14.4, 4.2)
          ..quadraticBezierTo(11.1, 4.2, 11.1, 8.1)
          ..lineTo(11.1, 10.4)
          ..lineTo(8, 10.4)
          ..lineTo(8, 13.4)
          ..lineTo(11.1, 13.4)
          ..lineTo(11.1, 21)
          ..close();
        canvas.drawPath(p, fill);
      case 'x':
        final p = Path()
          ..moveTo(5, 4.5)
          ..lineTo(8.6, 4.5)
          ..lineTo(19, 19.5)
          ..lineTo(15.4, 19.5)
          ..close();
        canvas.drawPath(p, stroke);
        canvas.drawLine(const Offset(18.6, 4.5), const Offset(12.9, 11),
            stroke);
        canvas.drawLine(const Offset(5.4, 19.5), const Offset(11.1, 13),
            stroke);
      case 'tiktok':
        final p = Path()
          ..moveTo(14, 4)
          ..lineTo(14, 14.3)
          ..arcToPoint(const Offset(10.7, 17.6),
              radius: const Radius.circular(3.3), clockwise: false)
          ..arcToPoint(const Offset(7.4, 14.3),
              radius: const Radius.circular(3.3), clockwise: false)
          ..arcToPoint(const Offset(10.7, 11),
              radius: const Radius.circular(3.3), clockwise: false);
        canvas.drawPath(p, stroke);
        final q = Path()
          ..moveTo(14, 4)
          ..quadraticBezierTo(14.3, 6.3, 18.5, 8.1);
        canvas.drawPath(q, stroke);
      case 'youtube':
        canvas.drawRRect(
            RRect.fromRectAndRadius(
                const Rect.fromLTWH(2.8, 5.8, 18.4, 12.4),
                const Radius.circular(3.6)),
            stroke);
        final p = Path()
          ..moveTo(10.2, 9.4)
          ..lineTo(10.2, 14.6)
          ..lineTo(14.8, 12)
          ..close();
        canvas.drawPath(p, fill);
      default: // web
        canvas.drawCircle(const Offset(12, 12), 8.5, stroke);
        canvas.drawOval(
            Rect.fromCenter(
                center: const Offset(12, 12), width: 8, height: 17),
            stroke);
        canvas.drawLine(
            const Offset(3.5, 12), const Offset(20.5, 12), stroke);
    }
  }

  @override
  bool shouldRepaint(_BrandPainter old) =>
      old.kind != kind || old.color != color;
}

/// TMDB title detail (old tmdb-detail, reached by credit tap):
/// backdrop/poster, title, year/rating/runtime/genres, overview,
/// cast row (tap = person, Stars match goes straight to Stars),
/// and a catalogue button when Onair holds the title.
class _TmdbTitlePage extends StatefulWidget {
  const _TmdbTitlePage(
      {required this.kind, required this.id, required this.title});
  final String kind;
  final Object? id;
  final String title;
  @override
  State<_TmdbTitlePage> createState() => _TmdbTitlePageState();
}

class _TmdbTitlePageState extends State<_TmdbTitlePage> {
  Map? _d;
  bool _loaded = false;
  bool _adult = false;
  ShowItem? _catHit;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    _adult = await _adultOn();
    if (widget.id != null) {
      final data = await tmdbViaWorker('${widget.kind}/${widget.id}', {
        'language': 'en-US',
        'append_to_response': 'credits',
      });
      if (!mounted) return;
      if (data is Map && data['id'] != null) {
        if (data['adult'] == true && !_adult) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text(tr(
                  'Adult is locked. Turn on “I am above 18” in Settings.'))));
          Navigator.of(context).maybePop();
          return;
        }
        setState(() => _d = data);
      }
    }
    if (mounted) setState(() => _loaded = true);
    // Catalogue match for the Watch-in-Onair button.
    try {
      final cat = await ShowCatalogue.load();
      final title = '${_d?['title'] ?? _d?['name'] ?? widget.title}'.trim();
      final year =
          '${_d?['release_date'] ?? _d?['first_air_date'] ?? ''}'
              .split('-')
              .first;
      for (final f in cat.search(title, limit: 10)) {
        if (showCleanKey(f.title) != showCleanKey(title)) continue;
        if (year.isNotEmpty && f.year.isNotEmpty && f.year != year) {
          continue;
        }
        if (mounted) setState(() => _catHit = f);
        break;
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final d = _d;
    final title = '${d?['title'] ?? d?['name'] ?? widget.title}';
    final year =
        '${d?['release_date'] ?? d?['first_air_date'] ?? ''}'
            .split('-')
            .first;
    final rating = (d?['vote_average'] as num?)?.toDouble() ?? 0;
    final runtime = (d?['runtime'] as num?)?.toInt() ??
        ((d?['episode_run_time'] is List &&
                (d!['episode_run_time'] as List).isNotEmpty)
            ? ((d['episode_run_time'] as List).first as num).toInt()
            : 0);
    final genres = d?['genres'] is List
        ? [
            for (final g in d!['genres'] as List)
              if (g is Map) '${g['name'] ?? ''}'
          ].where((e) => e.isNotEmpty).join(', ')
        : '';
    final overview = '${d?['overview'] ?? ''}';
    final backdrop = '${d?['backdrop_path'] ?? ''}';
    final poster = '${d?['poster_path'] ?? ''}';
    final credits = d?['credits'];
    final castRows = credits is Map && credits['cast'] is List
        ? [
            for (final r in credits['cast'] as List)
              if (r is Map && _adSafe(r, _adult)) r
          ].toList()
        : <Map>[];
    return Scaffold(
      body: Column(children: [
        _CastHeader(title: title),
        Expanded(
          child: !_loaded
              ? Center(child: Text(tr('Loading…')))
              : d == null
                  ? Center(child: Text(tr('Could not load.')))
                  : ListView(
                      physics: const BouncingScrollPhysics(),
                      padding: const EdgeInsets.fromLTRB(16, 14, 16, 40),
                      children: [
                        if (backdrop.isNotEmpty)
                          ClipRRect(
                            borderRadius: BorderRadius.circular(16),
                            child: CachedImage(
                                'https://image.tmdb.org/t/p/w780$backdrop',
                                cacheWidth: 1080,
                                fit: BoxFit.cover,
                                errorBuilder: (_, __, ___) =>
                                    const SizedBox.shrink()),
                          ),
                        const SizedBox(height: 14),
                        Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (poster.isNotEmpty)
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(12),
                                  child: CachedImage(
                                      'https://image.tmdb.org/t/p/w342$poster',
                                      width: 96,
                                      height: 144,
                                      fit: BoxFit.cover,
                                      errorBuilder: (_, __, ___) =>
                                          const SizedBox(
                                              width: 96, height: 144)),
                                ),
                              const SizedBox(width: 14),
                              Expanded(
                                child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(title,
                                          style: const TextStyle(
                                              fontSize: 20,
                                              fontWeight: FontWeight.w800)),
                                      const SizedBox(height: 6),
                                      Text(
                                          [
                                            year,
                                            if (rating > 0)
                                              '★ ${rating.toStringAsFixed(1)}',
                                            if (runtime > 0)
                                              '$runtime ${tr('min')}',
                                            widget.kind == 'tv'
                                                ? tr('Series')
                                                : tr('Movie'),
                                          ]
                                              .where((e) => e.isNotEmpty)
                                              .join(' · '),
                                          style: TextStyle(
                                              color: c.onSurfaceVariant)),
                                      if (genres.isNotEmpty) ...[
                                        const SizedBox(height: 4),
                                        Text(genres,
                                            style: TextStyle(
                                                color: c.onSurfaceVariant)),
                                      ],
                                    ]),
                              ),
                            ]),
                        if (_catHit != null) ...[
                          const SizedBox(height: 16),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: Glass(
                              radius: 14,
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 18, vertical: 12),
                              onTap: () => pushOnce(
                                  context,
                                  MaterialPageRoute<void>(
                                      builder: (_) =>
                                          ShowDetail(_catHit!))),
                              child: Text(tr('Watch in Onair')),
                            ),
                          ),
                        ],
                        const SizedBox(height: 16),
                        Text(
                            overview.isEmpty
                                ? tr('No description available for this title.')
                                : overview,
                            style: TextStyle(
                                height: 1.55, color: c.onSurfaceVariant)),
                        if (castRows.isNotEmpty) ...[
                          const SizedBox(height: 20),
                          Text(tr('Cast'),
                              style: const TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w800)),
                          const SizedBox(height: 10),
                          SizedBox(
                            height: 132,
                            child: ListView.separated(
                              addAutomaticKeepAlives: false,
                              scrollDirection: Axis.horizontal,
                              clipBehavior: Clip.none,
                              cacheExtent: 300,
                              itemCount: castRows.length,
                              separatorBuilder: (_, __) =>
                                  const SizedBox(width: 12),
                              itemBuilder: (_, i) {
                                final r = castRows[i];
                                final nm = '${r['name'] ?? ''}';
                                final ph = '${r['profile_path'] ?? ''}';
                                return SizedBox(
                                  width: 76,
                                  child: GestureDetector(
                                    // Detail cast tap = not full:
                                    // Stars match goes straight there.
                                    onTap: () => pushOnce(
                                        context,
                                        MaterialPageRoute<void>(
                                            builder: (_) => _PersonPage(
                                                person: r, full: false))),
                                    child: Column(children: [
                                      CircleAvatar(
                                        radius: 34,
                                        backgroundImage: ph.isNotEmpty
                                            ? DiskImage(
                                                'https://image.tmdb.org/t/p/w185$ph')
                                            : null,
                                        child: ph.isNotEmpty
                                            ? null
                                            : Text(nm.isEmpty
                                                ? '?'
                                                : nm[0].toUpperCase()),
                                      ),
                                      const SizedBox(height: 6),
                                      Text(nm,
                                          maxLines: 2,
                                          textAlign: TextAlign.center,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600)),
                                      if ('${r['character'] ?? ''}'
                                          .isNotEmpty)
                                        Text('${r['character']}',
                                            maxLines: 1,
                                            textAlign: TextAlign.center,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                                fontSize: 10,
                                                color: c.onSurfaceVariant)),
                                    ]),
                                  ),
                                );
                              },
                            ),
                          ),
                        ],
                      ],
                    ),
        ),
      ]),
    );
  }
}
