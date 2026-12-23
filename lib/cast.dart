import 'dart:async';

import 'i18n.dart';
import 'package:flutter/material.dart';
import 'bridge.dart' show browse;
import 'show.dart' show ShowDetail;
import 'show_fetch.dart' show ShowCatalogue, showCleanKey, tmdbViaWorker;
import 'theme.dart';

/// Cast section (old app nf-cast): popular people + people search via
/// the Worker /tmdb route (no key in the app). Tap a person for
/// biography and their known titles.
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

  Future<void> _load(String query) async {
    final seq = ++_seq;
    _activeQuery = query.trim();
    _page = 1;
    _totalPages = 1;
    setState(() {
      _loading = true;
      _failed = false;
    });
    final data = _activeQuery.isEmpty
        ? await tmdbViaWorker('person/popular', {'page': '1'})
        : await tmdbViaWorker(
            'search/person', {'query': _activeQuery, 'page': '1'});
    if (!mounted || seq != _seq) return;
    final results = data is Map ? data['results'] : null;
    setState(() {
      _loading = false;
      _failed = results is! List;
      _totalPages =
          data is Map ? (data['total_pages'] as num?)?.toInt() ?? 1 : 1;
      _people = results is List
          ? [for (final r in results) if (r is Map) r]
          : const [];
    });
  }

  Future<void> _loadMore() async {
    if (_loadingMore || _page >= _totalPages) return;
    final seq = _seq;
    final next = _page + 1;
    setState(() => _loadingMore = true);
    dynamic data;
    try {
      data = _activeQuery.isEmpty
          ? await tmdbViaWorker('person/popular', {'page': '$next'})
          : await tmdbViaWorker(
              'search/person', {'query': _activeQuery, 'page': '$next'});
    } catch (_) {
      data = null;
    }
    if (!mounted || seq != _seq) return;
    final results = data is Map ? data['results'] : null;
    setState(() {
      _loadingMore = false;
      if (results is List) {
        _page = next;
        _totalPages =
            data is Map ? (data['total_pages'] as num?)?.toInt() ?? _page : _page;
        final seen = {for (final r in _people) r['id']};
        _people = [
          ..._people,
          for (final r in results)
            if (r is Map && seen.add(r['id'])) r,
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
      Expanded(
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _failed
                ? Center(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Text(tr('Could not load cast. Check your internet.')),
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

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final id = widget.person['id'];
    if (id == null) return;
    final fetched = await Future.wait([
      tmdbViaWorker('person/$id'),
      tmdbViaWorker('person/$id/combined_credits'),
      tmdbViaWorker('person/$id/external_ids'),
      tmdbViaWorker('person/$id/images'),
    ]);
    final detail = fetched[0];
    final credits = fetched[1];
    if (!mounted) return;
    final cast = credits is Map ? credits['cast'] : null;
    final list = cast is List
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
    if (!mounted) return;
    setState(() {
      _detail = detail is Map ? detail : null;
      _external = fetched[2] is Map ? fetched[2] as Map : null;
      _credits = list.take(40).toList();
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
            content: Text('"$title" catalogue-এ এখনো নেই')));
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
