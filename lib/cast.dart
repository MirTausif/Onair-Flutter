import 'dart:async';
import 'dart:convert';

import 'i18n.dart';
import 'package:flutter/material.dart';
import 'bridge.dart' show browse, getPref, setPref;
import 'show.dart' show ShowDetail;
import 'show_fetch.dart' show ShowCatalogue, showCleanKey, tmdbViaWorker;
import 'theme.dart';

/// Cast section (old app nf-cast): popular people + people search via
/// the Worker /tmdb route (no key in the app). Tap a person for
/// biography and their known titles.
///
/// Worker allowlist (verified live 2026-12-23): search/*,
/// discover/movie|tv and movie|tv/{id} answer; person/* and
/// movie/popular answer 400 "bad tmdb path". So person/popular can
/// never load through the current Worker — that was the "Could not
/// load cast" screenshot. Popular cast is therefore built from
/// allowlisted routes: discover popular titles, then
/// movie|tv/{id}?append_to_response=credits, aggregating their cast.
/// person/popular is still tried first, so a future Worker that
/// allowlists it takes over with no app change. Page 1 is cached in
/// a pref and shown instantly / when refresh fails.
class CastScreen extends StatefulWidget {
  const CastScreen({super.key, this.showBack = false});

  /// Pushed from the Show Cast chip (old page had a back arrow);
  /// as a shell tab there is nothing to go back to.
  final bool showBack;
  @override
  State<CastScreen> createState() => _CastScreenState();
}

class _CastScreenState extends State<CastScreen> {
  final _q = TextEditingController();
  final _scroll = ScrollController();
  List<Map> _people = const [];
  bool _loading = true;
  bool _loadingMore = false;
  bool _failed = false;
  String _note = '';
  int _seq = 0;
  int _page = 1;
  int _totalPages = 1;
  String _activeQuery = '';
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
    _scroll.dispose();
    _q.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scroll.hasClients || _loading || _loadingMore) return;
    if (_page >= _totalPages) return;
    // Near the end: fetch the next page before the user hits it.
    if (_scroll.position.pixels >=
        _scroll.position.maxScrollExtent - 600) {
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

  /// Popular people from allowlisted Worker routes only (see header):
  /// discover popular movies+TV for [page], append credits to the
  /// top titles, aggregate cast by popularity. Returns null when
  /// the Worker did not answer at all.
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
      // Billing order: leads first; a person in two titles keeps
      // the first (most popular title) known-for entry.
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
    // Cap paging: deeper discover pages mostly repeat the same cast.
    return (people.take(60).toList(), total.clamp(1, 10));
  }

  static bool _personPopularDead = false;

  Future<(List<Map>, int)?> _fetchPage(String query, int page) async {
    if (query.isNotEmpty) {
      final data =
          await tmdbViaWorker('search/person', {'query': query, 'page': '$page'});
      final people = _resultsOf(data);
      // An answered-but-empty search is a real empty, not a failure.
      if (data is Map && data['results'] is List) {
        return (people, _totalPagesOf(data, page));
      }
      return null;
    }
    // Future Worker may allowlist person/popular; current one 400s.
    // After one empty answer, stop paying for it every page.
    if (!_personPopularDead) {
      final direct =
          await tmdbViaWorker('person/popular', {'page': '$page'});
      final directPeople = _resultsOf(direct);
      if (directPeople.isNotEmpty) {
        return (directPeople, _totalPagesOf(direct, page));
      }
      _personPopularDead = true;
    }
    return _popularViaDiscover(page);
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
    // Minimal fields only; known_for keeps one title for the grid.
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
    // Saved popular cast paints instantly instead of a spinner,
    // and stays if the refresh cannot reach the Worker.
    List<Map> cached = const [];
    if (_activeQuery.isEmpty) {
      cached = await _readCache();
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
        _note = 'Showing saved cast — could not refresh. '
            'Check your internet and try again.';
      } else {
        _people = const [];
        _failed = true;
      }
    });
  }

  Future<void> _loadMore() async {
    if (_loadingMore || _page >= _totalPages) return;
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
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final p = MediaQuery.paddingOf(context);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: EdgeInsets.fromLTRB(14, p.top + 16, 14, 12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            if (widget.showBack)
              IconButton(
                icon: const Icon(Icons.arrow_back),
                onPressed: () => Navigator.of(context).maybePop(),
              ),
            Text(tr('Cast'),
                style: const TextStyle(
                    fontSize: 28, fontWeight: FontWeight.w800)),
          ]),
          const SizedBox(height: 12),
          TextField(
            controller: _q,
            textInputAction: TextInputAction.search,
            // Instant: typing searches (debounced 300 ms), Enter
            // is no longer required to see people.
            onChanged: (v) {
              setState(() {}); // clear button visibility
              _debounce?.cancel();
              _debounce = Timer(const Duration(milliseconds: 300), () {
                if (mounted) _load(v);
              });
            },
            onSubmitted: (v) {
              _debounce?.cancel();
              _load(v);
            },
            style: TextStyle(color: c.onSurface),
            decoration: InputDecoration(
              hintText: tr('Search actors'),
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _q.text.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () {
                        _debounce?.cancel();
                        _q.clear();
                        _load('');
                      }),
              filled: true,
              fillColor: c.surfaceContainerHighest.withValues(alpha: .5),
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(24),
                  borderSide: BorderSide.none),
            ),
          ),
        ]),
      ),
      if (_note.isNotEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
          child: Row(children: [
            Expanded(child: Text(_note)),
            TextButton(
                onPressed: () => _load(_q.text),
                child: Text(tr('Retry'))),
          ]),
        ),
      Expanded(
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _failed
                ? Center(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Text(tr('Could not load cast. The cast service '
                          'did not answer — check your internet and '
                          'try again.'),
                          textAlign: TextAlign.center),
                      const SizedBox(height: 12),
                      FilledButton(
                          onPressed: () => _load(_q.text),
                          child: Text(tr('Retry'))),
                    ]),
                  )
                : _people.isEmpty
                    ? Center(child: Text(tr('No people found.')))
                    : GridView.builder(
                        controller: _scroll,
                        physics: const BouncingScrollPhysics(),
                        cacheExtent: 400,
                        padding:
                            EdgeInsets.fromLTRB(14, 0, 14, p.bottom + 96),
                        gridDelegate:
                            SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: gridCols(context, target: 120),
                          mainAxisSpacing: 14,
                          crossAxisSpacing: 14,
                          childAspectRatio: 0.72 / fontGrow(context),
                        ),
                        itemCount: _people.length + (_loadingMore ? 1 : 0),
                        itemBuilder: (_, i) {
                          if (i >= _people.length) {
                            return const Center(
                                child: CircularProgressIndicator());
                          }
                          final person = _people[i];
                          final name = '${person['name'] ?? ''}';
                          final photo = person['profile_path'];
                          final known = person['known_for'];
                          final knownTitle = known is List &&
                                  known.isNotEmpty &&
                                  known.first is Map
                              ? '${known.first['title'] ?? known.first['name'] ?? ''}'
                              : '';
                          // Old Cast grid: circular photo, name and
                          // known-for title under it, no card box.
                          return RepaintBoundary(
                            child: GestureDetector(
                              onTap: () => pushOnce(
                                  context,
                                  MaterialPageRoute(
                                      builder: (_) =>
                                          _PersonPage(person: person))),
                              child: Column(children: [
                                Expanded(
                                  child: AspectRatio(
                                    aspectRatio: 1,
                                    child: ClipOval(
                                      child: photo is String &&
                                              photo.isNotEmpty
                                          ? Image.network(
                                              'https://image.tmdb.org/t/p/w342$photo',
                                              fit: BoxFit.cover,
                                              errorBuilder: (_, __, ___) =>
                                                  _initial(name, c),
                                            )
                                          : _initial(name, c),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(name,
                                    maxLines: 1,
                                    textAlign: TextAlign.center,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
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
    ]);
  }

  Widget _initial(String name, ColorScheme c) => Container(
        color: c.surfaceContainerHighest,
        alignment: Alignment.center,
        child: Text(name.isEmpty ? '?' : name[0].toUpperCase(),
            style: const TextStyle(fontSize: 36, fontWeight: FontWeight.w800)),
      );
}

class _PersonPage extends StatefulWidget {
  const _PersonPage({required this.person});
  final Map person;
  @override
  State<_PersonPage> createState() => _PersonPageState();
}

class _PersonPageState extends State<_PersonPage> {
  Map? _detail;
  Map? _external;
  List<Map> _credits = const [];
  List<Map> _crew = const [];
  List<String> _photos = const [];
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final id = widget.person['id'];
    // Known-for titles from the grid/search answer paint at once;
    // person/* detail routes are not allowlisted on the current
    // Worker (400), so they must never blank this page.
    final known = widget.person['known_for'];
    if (known is List && known.isNotEmpty) {
      // Direct assign: _load runs from initState, before first build.
      _credits = [for (final r in known) if (r is Map) r];
    }
    if (id == null) {
      if (mounted) setState(() => _loaded = true);
      return;
    }
    final fetched = await Future.wait([
      tmdbViaWorker('person/$id'),
      tmdbViaWorker('person/$id/combined_credits'),
      tmdbViaWorker('person/$id/external_ids'),
      tmdbViaWorker('person/$id/images'),
    ]);
    if (!mounted) return;
    // Error shapes ({error: ...}) are not detail/credits.
    final detailRaw = fetched[0];
    final detail =
        detailRaw is Map && detailRaw['id'] != null ? detailRaw : null;
    final credits = fetched[1];
    final cast = credits is Map ? credits['cast'] : null;
    var list = cast is List
        ? [for (final r in cast) if (r is Map) r]
        : <Map>[];
    list.sort((a, b) => ('${b['release_date'] ?? b['first_air_date'] ?? ''}')
        .compareTo('${a['release_date'] ?? a['first_air_date'] ?? ''}'));
    final crewRaw = credits is Map ? credits['crew'] : null;
    final crew = crewRaw is List
        ? [for (final r in crewRaw) if (r is Map) r]
        : <Map>[];
    final profiles =
        fetched[3] is Map ? (fetched[3] as Map)['profiles'] : null;
    if (list.isEmpty) {
      // Allowlisted fallback: search/person carries known_for.
      final name = '${widget.person['name'] ?? ''}'.trim();
      if (name.isNotEmpty) {
        final search =
            await tmdbViaWorker('search/person', {'query': name});
        if (!mounted) return;
        for (final r in _CastScreenState._resultsOf(search)) {
          if ('${r['id']}' != '$id') continue;
          final kf = r['known_for'];
          if (kf is List) {
            list = [for (final k in kf) if (k is Map) k];
          }
          break;
        }
      }
    }
    if (!mounted) return;
    setState(() {
      _loaded = true;
      _detail = detail;
      final ext = fetched[2];
      _external =
          ext is Map && ext['id'] != null ? ext : null;
      if (list.isNotEmpty) _credits = list.take(40).toList();
      _crew = crew.take(40).toList();
      _photos = profiles is List
          ? [
              for (final r in profiles)
                if (r is Map && r['file_path'] is String)
                  r['file_path'] as String
            ].take(20).toList()
          : const [];
    });
  }

  Widget _infoBox(String label, String value) => Glass(
        radius: 14,
        padding: const EdgeInsets.all(10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label, style: const TextStyle(fontSize: 11)),
          const SizedBox(height: 2),
          Text(value,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w700)),
        ]),
      );

  bool _openingCredit = false;

  /// Credit tap opens that title in Onair: catalogue search by the
  /// exact title (year-checked when the credit carries a date),
  /// honest note when the catalogue does not hold it yet.
  Future<void> _openCredit(Map r) async {
    if (_openingCredit) return;
    final title = '${r['title'] ?? r['name'] ?? ''}'.trim();
    if (title.isEmpty) return;
    _openingCredit = true;
    try {
      final cat = await ShowCatalogue.load();
      if (!mounted) return;
      final year =
          '${r['release_date'] ?? r['first_air_date'] ?? ''}'
              .split('-')
              .first;
      final found = cat.search(title, limit: 20);
      var match = found.isEmpty ? null : found.first;
      for (final f in found) {
        if (showCleanKey(f.title) != showCleanKey(title)) continue;
        if (year.isEmpty || f.year == year) {
          match = f;
          break;
        }
        match = f;
      }
      if (match == null ||
          showCleanKey(match.title) != showCleanKey(title)) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text('"$title" is not in the catalogue yet')));
        return;
      }
      final item = match;
      pushOnce(context,
          MaterialPageRoute<void>(builder: (_) => ShowDetail(item)));
    } finally {
      _openingCredit = false;
    }
  }

  Widget _posterRow(List<Map> rows) => SizedBox(
        height: 190,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: rows.length,
          separatorBuilder: (_, __) => const SizedBox(width: 10),
          itemBuilder: (_, i) {
            final r = rows[i];
            final poster = r['poster_path'];
            final year =
                '${r['release_date'] ?? r['first_air_date'] ?? ''}'
                    .split('-')
                    .first;
            return SizedBox(
              width: 104,
              child: InkWell(
                onTap: () => _openCredit(r),
                borderRadius: BorderRadius.circular(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(14),
                      child: poster is String && poster.isNotEmpty
                          ? Image.network(
                              'https://image.tmdb.org/t/p/w342$poster',
                              width: 104,
                              height: 140,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => const SizedBox(
                                  width: 104,
                                  height: 140,
                                  child: Icon(Icons.movie_outlined)))
                          : const SizedBox(
                              width: 104,
                              height: 140,
                              child: Icon(Icons.movie_outlined)),
                    ),
                    const SizedBox(height: 6),
                    Text('${r['title'] ?? r['name'] ?? ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 12, fontWeight: FontWeight.w600)),
                    Text(
                        '${r['character'] ?? r['job'] ?? ''}'
                        '${year.isEmpty ? '' : ' · $year'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 11)),
                  ]),
              ),
            );
          },
        ),
      );

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final name = '${widget.person['name'] ?? ''}';
    final photo = widget.person['profile_path'];
    final bio = '${_detail?['biography'] ?? ''}';
    final also = _detail?['also_known_as'];
    final alsoText = also is List && also.isNotEmpty
        ? 'Also known as: ${also.take(3).join(', ')}'
        : '';
    final dept = '${_detail?['known_for_department'] ?? ''}';
    final gender = switch (_detail?['gender']) {
      1 => 'Female',
      2 => 'Male',
      _ => '',
    };
    final birthday = '${_detail?['birthday'] ?? ''}';
    final birthYear = int.tryParse(birthday.split('-').first) ?? 0;
    final age = birthYear > 0 ? DateTime.now().year - birthYear : 0;
    final place = '${_detail?['place_of_birth'] ?? ''}';
    final socials = <(IconData, String)>[
      if ('${_external?['instagram_id'] ?? ''}'.isNotEmpty)
        (Icons.camera_alt_outlined,
            'https://instagram.com/${_external!['instagram_id']}'),
      if ('${_external?['twitter_id'] ?? ''}'.isNotEmpty)
        (Icons.alternate_email, 'https://x.com/${_external!['twitter_id']}'),
      if ('${_external?['facebook_id'] ?? ''}'.isNotEmpty)
        (Icons.facebook,
            'https://facebook.com/${_external!['facebook_id']}'),
      if ('${_detail?['homepage'] ?? ''}'.startsWith('http'))
        (Icons.language, '${_detail!['homepage']}'),
    ];
    final crewByDept = <String, List<Map>>{};
    for (final r in _crew) {
      crewByDept.putIfAbsent('${r['department'] ?? 'Crew'}', () => []).add(r);
    }
    return Scaffold(
      appBar: AppBar(title: Text(name)),
      body: ListView(
        physics: const BouncingScrollPhysics(),
        padding: const EdgeInsets.all(16),
        children: [
          // Old person header: round photo left, name + also-known right.
          Row(children: [
            CircleAvatar(
              radius: 42,
              backgroundImage: photo is String && photo.isNotEmpty
                  ? NetworkImage('https://image.tmdb.org/t/p/w342$photo')
                  : null,
              child: photo is String && photo.isNotEmpty
                  ? null
                  : Text(name.isEmpty ? '?' : name[0].toUpperCase(),
                      style: const TextStyle(
                          fontSize: 30, fontWeight: FontWeight.w800)),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(name,
                        style: const TextStyle(
                            fontSize: 24, fontWeight: FontWeight.w800)),
                    if (alsoText.isNotEmpty)
                      Text(alsoText,
                          style: TextStyle(color: c.onSurfaceVariant)),
                  ]),
            ),
          ]),
          if (socials.isNotEmpty) ...[
            const SizedBox(height: 14),
            Row(children: [
              for (final (icon, url) in socials)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Glass(
                    radius: 12,
                    padding: const EdgeInsets.all(10),
                    onTap: () => browse(url),
                    child: Icon(icon, size: 20),
                  ),
                ),
            ]),
          ],
          const SizedBox(height: 16),
          // Old info boxes: department/credits, gender, birthday, place.
          GridView.count(
            crossAxisCount: 2,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
            childAspectRatio: 2.6,
            children: [
              if (dept.isNotEmpty) _infoBox('Known for', dept),
              if (_credits.isNotEmpty)
                _infoBox('Credits', '${_credits.length}'),
              if (gender.isNotEmpty) _infoBox('Gender', gender),
              if (birthday.isNotEmpty)
                _infoBox('Birthday',
                    age > 0 ? '$birthday ($age)' : birthday),
              if (place.isNotEmpty) _infoBox('Place of birth', place),
            ],
          ),
          if (bio.isEmpty && _loaded) ...[
            const SizedBox(height: 20),
            Text(
                'Biography is not available from the cast service yet. '
                'Known titles are shown below.',
                style: TextStyle(color: c.onSurfaceVariant)),
          ],
          if (bio.isNotEmpty) ...[
            const SizedBox(height: 20),
            Text(tr('Biography'),
                style: const TextStyle(
                    fontSize: 18, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            Text(bio, style: TextStyle(color: c.onSurfaceVariant)),
          ],
          if (_credits.isNotEmpty) ...[
            const SizedBox(height: 20),
            Text(tr('Known for'),
                style: const TextStyle(
                    fontSize: 18, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            _posterRow(_credits),
          ],
          if (_photos.isNotEmpty) ...[
            const SizedBox(height: 20),
            Text(tr('Photos'),
                style: const TextStyle(
                    fontSize: 18, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            SizedBox(
              height: 150,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: _photos.length,
                separatorBuilder: (_, __) => const SizedBox(width: 10),
                itemBuilder: (_, i) => ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: Image.network(
                      'https://image.tmdb.org/t/p/w342${_photos[i]}',
                      width: 104,
                      height: 150,
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) =>
                          const SizedBox(width: 104, height: 150)),
                ),
              ),
            ),
          ],
          for (final entry in crewByDept.entries) ...[
            const SizedBox(height: 20),
            Text(entry.key,
                style: const TextStyle(
                    fontSize: 18, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            _posterRow(entry.value),
          ],
        ],
      ),
    );
  }
}
