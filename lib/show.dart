import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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

const _rows = {
  'Trending Now': ('trending/all/week', <String, String>{}),
  'Now Playing': ('movie/now_playing', <String, String>{}),
  'Airing Now': ('tv/on_the_air', <String, String>{}),
  'Anime': ('discover/tv', {'with_genres': '16', 'with_original_language': 'ja'}),
};

class ShowScreen extends StatefulWidget {
  const ShowScreen({super.key});
  @override
  State<ShowScreen> createState() => _ShowScreenState();
}

class _ShowScreenState extends State<ShowScreen> {
  String? token;
  bool ready = false;
  final input = TextEditingController();
  Map<String, Future<List<Map>>> rows = {};

  @override
  void initState() {
    super.initState();
    _ch.invokeMethod<String>('get', {'key': 'tmdb'}).then((t) {
      if (mounted) _use(t);
    });
  }

  @override
  void dispose() {
    input.dispose();
    super.dispose();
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
            'kind': m['media_type'] ??
                (path.contains('tv') ? 'tv' : 'movie'),
          }
    ];
  }

  void _use(String? t) {
    setState(() {
      ready = true;
      token = (t == null || t.isEmpty) ? null : t;
      rows = token == null
          ? {}
          : {for (final e in _rows.entries) e.key: _list(e.value.$1, e.value.$2)};
    });
  }

  Future<void> _save() async {
    final t = input.text.trim();
    await _ch.invokeMethod('set', {'key': 'tmdb', 'value': t});
    _use(t);
  }

  void _search(String q) {
    if (q.trim().isEmpty) return;
    setState(() => rows = {
          'Results: $q': _list('search/multi', {'query': q.trim()}),
          ...{for (final e in rows.entries) if (!e.key.startsWith('Results')) e.key: e.value},
        });
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final padding = EdgeInsets.fromLTRB(14, pad.top + 14, 14, pad.bottom + 16);
    if (!ready) return const SizedBox();
    if (token == null) {
      return ListView(padding: padding, children: [
        const Text('Show', style: TextStyle(fontSize: 28, fontWeight: FontWeight.w800)),
        const SizedBox(height: 16),
        const Text('পুরোনো অ্যাপের মতো আপনার TMDB API Read Access Token দিন।'),
        TextField(controller: input, obscureText: true),
        const SizedBox(height: 12),
        FilledButton(onPressed: _save, child: const Text('Save')),
      ]);
    }
    return ListView(padding: padding, children: [
      TextField(
        textInputAction: TextInputAction.search,
        onSubmitted: _search,
        decoration: InputDecoration(
          hintText: 'Search movies and series',
          prefixIcon: const Icon(Icons.search),
          suffixIcon: IconButton(
              tooltip: 'API token',
              icon: const Icon(Icons.key),
              onPressed: () => _use(null)),
        ),
      ),
      for (final e in rows.entries) ...[
        Padding(
          padding: const EdgeInsets.fromLTRB(0, 20, 0, 10),
          child: Text(e.key,
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
        ),
        SizedBox(
          height: 180,
          child: FutureBuilder<List<Map>>(
            future: e.value,
            builder: (context, s) {
              if (s.hasError) {
                return TextButton(
                    onPressed: () => _use(token),
                    child: const Text('লোড হয়নি। Token ও ইন্টারনেট দেখে আবার চাপুন।'));
              }
              if (!s.hasData) {
                return const Center(child: CircularProgressIndicator());
              }
              if (s.data!.isEmpty) return const Text('কিছু পাওয়া যায়নি');
              return ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: s.data!.length,
                separatorBuilder: (_, __) => const SizedBox(width: 10),
                itemBuilder: (_, i) => GestureDetector(
                  onTap: () => Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => _Details(s.data![i], token!))),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    child: Image.network(
                        'https://image.tmdb.org/t/p/w342${s.data![i]['poster_path']}',
                        width: 120, cacheWidth: 342, fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) =>
                            const SizedBox(width: 120, child: Icon(Icons.movie))),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    ]);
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
          '/3/${widget.item['kind']}/${widget.item['id']}'),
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
            return Column(children: [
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
