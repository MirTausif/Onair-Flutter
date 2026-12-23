import 'i18n.dart';
import 'package:flutter/material.dart';
import 'show_fetch.dart' show tmdbViaWorker;
import 'theme.dart';

/// Cast section (old app nf-cast): popular people + people search via
/// the Worker /tmdb route (no key in the app). Tap a person for
/// biography and their known titles.
class CastScreen extends StatefulWidget {
  const CastScreen({super.key});
  @override
  State<CastScreen> createState() => _CastScreenState();
}

class _CastScreenState extends State<CastScreen> {
  final _q = TextEditingController();
  List<Map> _people = const [];
  bool _loading = true;
  bool _failed = false;
  int _seq = 0;

  @override
  void initState() {
    super.initState();
    _load('');
  }

  @override
  void dispose() {
    _q.dispose();
    super.dispose();
  }

  Future<void> _load(String query) async {
    final seq = ++_seq;
    setState(() {
      _loading = true;
      _failed = false;
    });
    final data = query.trim().isEmpty
        ? await tmdbViaWorker('person/popular')
        : await tmdbViaWorker('search/person', {'query': query.trim()});
    if (!mounted || seq != _seq) return;
    final results = data is Map ? data['results'] : null;
    setState(() {
      _loading = false;
      _failed = results is! List;
      _people = results is List
          ? [for (final r in results) if (r is Map) r]
          : const [];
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
          Text(tr('Cast'),
              style: const TextStyle(
                  fontSize: 28, fontWeight: FontWeight.w800)),
          const SizedBox(height: 12),
          TextField(
            controller: _q,
            textInputAction: TextInputAction.search,
            onSubmitted: _load,
            style: TextStyle(color: c.onSurface),
            decoration: InputDecoration(
              hintText: tr('Search actors…'),
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _q.text.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () {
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
                        physics: const BouncingScrollPhysics(),
                        cacheExtent: 400,
                        padding:
                            EdgeInsets.fromLTRB(14, 0, 14, p.bottom + 96),
                        gridDelegate:
                            SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: gridCols(context, target: 120),
                          mainAxisSpacing: 14,
                          crossAxisSpacing: 14,
                          childAspectRatio: 0.62 / fontGrow(context),
                        ),
                        itemCount: _people.length,
                        itemBuilder: (_, i) {
                          final person = _people[i];
                          final name = '${person['name'] ?? ''}';
                          final photo = person['profile_path'];
                          final known = person['known_for'];
                          final knownTitle = known is List &&
                                  known.isNotEmpty &&
                                  known.first is Map
                              ? '${known.first['title'] ?? known.first['name'] ?? ''}'
                              : '';
                          return RepaintBoundary(
                            child: Glass(
                              radius: 20,
                              padding: EdgeInsets.zero,
                              onTap: () => pushOnce(
                                  context,
                                  MaterialPageRoute(
                                      builder: (_) =>
                                          _PersonPage(person: person))),
                              child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    Expanded(
                                      child: ClipRRect(
                                        borderRadius:
                                            const BorderRadius.vertical(
                                                top: Radius.circular(20)),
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
                                    Padding(
                                      padding: const EdgeInsets.all(8),
                                      child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(name,
                                                maxLines: 1,
                                                overflow:
                                                    TextOverflow.ellipsis,
                                                style: const TextStyle(
                                                    fontWeight:
                                                        FontWeight.w700)),
                                            if (knownTitle.isNotEmpty)
                                              Text(knownTitle,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                      fontSize: 12,
                                                      color:
                                                          c.onSurfaceVariant)),
                                          ]),
                                    ),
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
  List<Map> _credits = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final id = widget.person['id'];
    if (id == null) return;
    final detail = await tmdbViaWorker('person/$id');
    final credits = await tmdbViaWorker('person/$id/combined_credits');
    if (!mounted) return;
    final cast = credits is Map ? credits['cast'] : null;
    final list = cast is List
        ? [for (final r in cast) if (r is Map) r]
        : <Map>[];
    list.sort((a, b) => ('${b['release_date'] ?? b['first_air_date'] ?? ''}')
        .compareTo('${a['release_date'] ?? a['first_air_date'] ?? ''}'));
    setState(() {
      _detail = detail is Map ? detail : null;
      _credits = list.take(40).toList();
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final name = '${widget.person['name'] ?? ''}';
    final photo = widget.person['profile_path'];
    final bio = '${_detail?['biography'] ?? ''}';
    return Scaffold(
      appBar: AppBar(title: Text(name)),
      body: ListView(
        physics: const BouncingScrollPhysics(),
        padding: const EdgeInsets.all(16),
        children: [
          if (photo is String && photo.isNotEmpty)
            ClipRRect(
              borderRadius: BorderRadius.circular(20),
              child: Image.network('https://image.tmdb.org/t/p/w500$photo',
                  height: 320, fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => const SizedBox()),
            ),
          const SizedBox(height: 16),
          Text(name,
              style:
                  const TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
          if (bio.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(bio, style: TextStyle(color: c.onSurfaceVariant)),
          ],
          if (_credits.isNotEmpty) ...[
            const SizedBox(height: 20),
            Text(tr('Known for'),
                style: const TextStyle(
                    fontSize: 18, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            for (final r in _credits)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('${r['title'] ?? r['name'] ?? ''}',
                    maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(
                    '${r['character'] ?? ''}  ${('${r['release_date'] ?? r['first_air_date'] ?? ''}').split('-').first}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis),
              ),
          ],
        ],
      ),
    );
  }
}
