import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'theme.dart';

const _ch = MethodChannel('onair');

Future<dynamic> getJson(Uri url, {String? token}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
  try {
    final req = await client.getUrl(url);
    if (token != null) req.headers.set('authorization', 'Bearer $token');
    final res = await req.close().timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) throw HttpException('${res.statusCode}');
    return jsonDecode(await res.transform(utf8.decoder).join());
  } finally {
    client.close();
  }
}

/// TMDB token. It will come from the server later: change only this function.
Future<String?> fetchShowToken() => _ch.invokeMethod<String>('get', {'key': 'tmdb'});

typedef _Row = (String, String, Map<String, String>);

_Row _lang(String title, String kind, String lang) =>
    (title, 'discover/$kind', {'with_original_language': lang});

/// Chip name -> rows under it. '' is the default page.
final _pages = <String, List<_Row>>{
  '': [
    ('Trending Now', 'trending/all/week', {}),
    ('Now Playing', 'movie/now_playing', {}),
    ('Airing Now', 'tv/on_the_air', {}),
    ('Upcoming Movies', 'movie/upcoming', {}),
    ('Popular Movies', 'movie/popular', {}),
  ],
  'Series': [
    ('Popular Series', 'tv/popular', {}),
    ('Top Rated Series', 'tv/top_rated', {}),
  ],
  'Anime': [
    ('Anime', 'discover/tv',
        {'with_genres': '16', 'with_original_language': 'ja'}),
  ],
  'Asian': [
    _lang('Korean Series', 'tv', 'ko'),
    _lang('Japanese Series', 'tv', 'ja'),
    _lang('Chinese Series', 'tv', 'zh'),
  ],
  'Drama': [
    ('Drama Series', 'discover/tv', {'with_genres': '18'}),
    ('Drama Movies', 'discover/movie', {'with_genres': '18'}),
  ],
  'Deshi': [
    _lang('Bangla Movies', 'movie', 'bn'),
    _lang('Bangla Series', 'tv', 'bn'),
  ],
};

const _genres = {
  'Action': '28',
  'Comedy': '35',
  'Crime': '80',
  'Horror': '27',
  'Romance': '10749',
  'Sci-Fi': '878',
  'Thriller': '53',
};

const _platforms = [
  'Netflix', 'Prime Video', 'Disney+', 'Apple TV+', 'Hulu', 'JioHotstar',
  'Youku', 'Mango TV', 'Bilibili', 'Hoichoi', 'Chorki', 'Bioscope',
  'Deepto Play', 'Klikk', 'iScreen', 'Amazon MX Player',
];

class ShowScreen extends StatefulWidget {
  const ShowScreen({super.key});
  @override
  State<ShowScreen> createState() => _ShowScreenState();
}

class _ShowScreenState extends State<ShowScreen> {
  String? token;
  String page = '';
  String query = '';
  bool searching = false;
  final cache = <String, Future<List<Map>>>{};

  @override
  void initState() {
    super.initState();
    _loadToken();
  }

  Future<void> _loadToken() async {
    String? t;
    try {
      t = await fetchShowToken();
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      cache.clear();
      token = (t == null || t.isEmpty) ? null : t;
    });
  }

  Future<List<Map>> _list(String path, Map<String, String> query) async {
    final data = await getJson(
        Uri.https('api.themoviedb.org', '/3/$path',
            {'include_adult': 'false', ...query}),
        token: token);
    return [
      for (final m in data['results'] as List)
        if (m['adult'] != true && m['poster_path'] != null)
          {
            ...m as Map,
            'kind': m['media_type'] ?? (path.contains('tv') ? 'tv' : 'movie'),
          }
    ];
  }

  Future<List<Map>> _get(_Row r) =>
      cache.putIfAbsent('${r.$2}${r.$3}', () => _list(r.$2, r.$3));

  void _note(String text) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(
        content: Text(text), behavior: SnackBarBehavior.floating));

  void _open(Map m) {
    Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => _Details(m, token!)));
  }

  Future<void> _pickGenre() async {
    final name = await showModalBottomSheet<String>(
      context: context,
      builder: (sheet) => ListView(shrinkWrap: true, children: [
        for (final g in _genres.keys)
          ListTile(title: Text(g), onTap: () => Navigator.pop(sheet, g)),
      ]),
    );
    if (name != null && mounted) setState(() => page = name);
  }

  List<_Row> get _rows {
    final genre = _genres[page];
    return [
      if (searching && query.isNotEmpty)
        ('Results: $query', 'search/multi', {'query': query}),
      ...?_pages[page],
      if (genre != null) ...[
        ('$page Movies', 'discover/movie', {'with_genres': genre}),
      ],
    ];
  }

  Widget _box(double? width, double height, {Widget? child}) => Container(
        width: width,
        height: height,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          color: Theme.of(context).colorScheme.onSurface.withValues(alpha: .07),
        ),
        child: child,
      );

  Widget _heading(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(0, 22, 0, 10),
        child: Text(text,
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
      );

  Widget _hero() {
    final empty = _box(null, 220,
        child: Icon(Icons.movie_outlined,
            size: 44,
            color: Theme.of(context).colorScheme.onSurfaceVariant));
    if (token == null) return empty;
    return FutureBuilder<List<Map>>(
      future: _get(_pages['']!.first),
      builder: (_, s) {
        final found = (s.data ?? const <Map>[])
            .where((m) => m['backdrop_path'] != null);
        if (found.isEmpty) return empty;
        final m = found.first;
        return GestureDetector(
          onTap: () => _open(m),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(22),
            child: SizedBox(
              height: 220,
              child: Stack(fit: StackFit.expand, children: [
                Image.network(
                    'https://image.tmdb.org/t/p/w780${m['backdrop_path']}',
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => empty),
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
                      Text('${m['title'] ?? m['name'] ?? ''}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 22,
                              fontWeight: FontWeight.w800)),
                      const SizedBox(height: 8),
                      FilledButton(
                          onPressed: () => _open(m),
                          child: const Text('Details')),
                    ],
                  ),
                ),
              ]),
            ),
          ),
        );
      },
    );
  }

  Widget _posters(_Row r) {
    Widget blank() => ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: 4,
          separatorBuilder: (_, __) => const SizedBox(width: 10),
          itemBuilder: (_, __) => _box(120, 180),
        );
    if (token == null) return blank();
    return FutureBuilder<List<Map>>(
      future: _get(r),
      builder: (_, s) {
        if (s.hasError) {
          return _box(null, 180,
              child: TextButton(
                  onPressed: _loadToken, child: const Text('লোড হয়নি। আবার চাপুন')));
        }
        final list = s.data;
        if (list == null) return blank();
        if (list.isEmpty) return const Text('কিছু পাওয়া যায়নি');
        return ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: list.length,
          separatorBuilder: (_, __) => const SizedBox(width: 10),
          itemBuilder: (_, i) => GestureDetector(
            onTap: () => _open(list[i]),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: Image.network(
                  'https://image.tmdb.org/t/p/w342${list[i]['poster_path']}',
                  width: 120,
                  cacheWidth: 342,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) =>
                      _box(120, 180, child: const Icon(Icons.movie))),
            ),
          ),
        );
      },
    );
  }

  Widget _platform(String name) => SizedBox(
        width: 78,
        child: Glass(
          radius: 18,
          padding: const EdgeInsets.all(6),
          onTap: () => _note('$name পরের অংশে চালু হবে'),
          child: Center(
            child: Text(name,
                maxLines: 2,
                textAlign: TextAlign.center,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12)),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return ListView(
      padding: EdgeInsets.fromLTRB(14, pad.top + 14, 14, pad.bottom + 16),
      children: [
        Row(children: [
          Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('ONAIR',
                  style: TextStyle(
                      fontSize: 12, letterSpacing: 2, color: muted)),
              const Text('Show',
                  style: TextStyle(fontSize: 30, fontWeight: FontWeight.w800)),
            ]),
          ),
          IconButton(
            tooltip: 'Search',
            icon: Icon(searching ? Icons.close : Icons.search),
            onPressed: () => setState(() {
              searching = !searching;
              query = '';
            }),
          ),
        ]),
        if (searching)
          TextField(
            autofocus: true,
            textInputAction: TextInputAction.search,
            onSubmitted: (v) => setState(() => query = v.trim()),
            decoration:
                const InputDecoration(hintText: 'Search movies and series'),
          ),
        const SizedBox(height: 12),
        _hero(),
        _heading('Platforms'),
        SizedBox(
          height: 146,
          child: GridView.count(
            scrollDirection: Axis.horizontal,
            crossAxisCount: 2,
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
            childAspectRatio: 69 / 78,
            padding: EdgeInsets.zero,
            children: [for (final p in _platforms) _platform(p)],
          ),
        ),
        const SizedBox(height: 14),
        Glass(
          onTap: () => _note('AI suggestion পরের অংশে চালু হবে'),
          child: const Row(children: [
            Icon(Icons.auto_awesome),
            SizedBox(width: 12),
            Expanded(
                child:
                    Text('Not sure which movie, series or anime to watch?')),
            Icon(Icons.chevron_right),
          ]),
        ),
        const SizedBox(height: 14),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(children: [
            for (final name in _pages.keys)
              if (name.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(name),
                    selected: page == name,
                    // Tapping the selected chip again returns to the main page.
                    onSelected: (on) => setState(() => page = on ? name : ''),
                  ),
                ),
            ChoiceChip(
              label: Text(_genres.containsKey(page) ? page : 'Genres'),
              selected: _genres.containsKey(page),
              onSelected: (_) => _pickGenre(),
            ),
          ]),
        ),
        for (final r in _rows) ...[
          _heading(r.$1),
          SizedBox(
              key: ValueKey('${r.$2}${r.$3}'), height: 180, child: _posters(r)),
        ],
      ],
    );
  }
}

class _Details extends StatefulWidget {
  const _Details(this.item, this.token);
  final Map item;
  final String token;
  @override
  State<_Details> createState() => _DetailsState();
}

class _DetailsState extends State<_Details> {
  late final Future<dynamic> data = getJson(
      Uri.https('api.themoviedb.org',
          '/3/${widget.item['kind']}/${widget.item['id']}',
          {'append_to_response': 'credits,watch/providers'}),
      token: widget.token);

  @override
  Widget build(BuildContext context) {
    final m = widget.item;
    final title = '${m['title'] ?? m['name'] ?? ''}';
    final date = '${m['release_date'] ?? m['first_air_date'] ?? ''}';
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        if (m['backdrop_path'] != null)
          Image.network('https://image.tmdb.org/t/p/w780${m['backdrop_path']}',
              errorBuilder: (_, __, ___) => const SizedBox()),
        const SizedBox(height: 12),
        Text(title, style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w800)),
        Text('${date.split('-').first} · TMDB ${(m['vote_average'] as num? ?? 0).toStringAsFixed(1)}'),
        const SizedBox(height: 12),
        Text('${m['overview'] ?? ''}'),
        FutureBuilder<dynamic>(
          future: data,
          builder: (_, s) {
            if (!s.hasData) return const SizedBox();
            final cast = (s.data['credits']?['cast'] ?? const []) as List;
            // Legal streaming platforms in Bangladesh, from TMDB/JustWatch.
            final here = s.data['watch/providers']?['results']?['BD'];
            final apps = (here?['flatrate'] ?? const []) as List;
            return Column(children: [
              if (apps.isNotEmpty) const Text('Where to watch (JustWatch)'),
              Wrap(spacing: 8, children: [
                for (final a in apps)
                  Image.network('https://image.tmdb.org/t/p/w92${a['logo_path']}',
                      width: 44,
                      errorBuilder: (_, __, ___) => Text('${a['provider_name']}')),
              ]),
              for (final p in cast.take(10))
                ListTile(
                    title: Text('${p['name']}'),
                    subtitle: Text('${p['character'] ?? ''}')),
              for (final season in (s.data['seasons'] ?? const []) as List)
                ListTile(
                    title: Text('${season['name']}'),
                    trailing: Text('${season['episode_count']} episodes')),
            ]);
          },
        ),
      ]),
    );
  }
}
