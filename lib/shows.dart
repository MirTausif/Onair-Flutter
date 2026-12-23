import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'show.dart';
import 'show_fetch.dart';
import 'theme.dart';

const _tiers = <(String, double, Color)>[
  ('GOAT', 10, Color(0xFFFFD54A)),
  ('S+', 9.9, Color(0xFFFF4D78)),
  ('S', 9.5, Color(0xFFFF7A45)),
  ('A+', 9, Color(0xFFFFB020)),
  ('A', 8.5, Color(0xFFC8E04A)),
  ('B+', 8, Color(0xFF4CD27A)),
  ('B', 7.5, Color(0xFF2DD4BF)),
  ('C', 6, Color(0xFF38BDF8)),
  ('D', 4, Color(0xFF818CF8)),
  ('Worst', 0, Color(0xFFA3A3B2)),
];

/// Read-only view of Firestore "ownerShows". Nothing is written, so saved data is safe.
class ShowsScreen extends StatefulWidget {
  const ShowsScreen({super.key});
  @override
  State<ShowsScreen> createState() => _ShowsState();
}

class _ShowsState extends State<ShowsScreen> {
  List<Map>? all;
  String? error;
  String query = '';
  String view = 'list';
  String filter = 'all';

  @override
  void initState() {
    super.initState();
    _load();
  }

  int _loadGen = 0;

  Future<void> _load() async {
    if (!mounted) return;
    // Overlapping loads (two saves in a row): only the newest may
    // publish, or the slower older list overwrites the fresh one.
    final gen = ++_loadGen;
    setState(() => error = null);
    try {
      final r = await const MethodChannel('onair').invokeListMethod<Map>('shows');
      // Copy + sanitize: a NaN/Infinity/negative rating from
      // Firestore poisoned the sort, the average and the tiers,
      // and 'r': -1 is how a cleared rating is stored (merge-save
      // cannot delete a field), so it must read back as unrated.
      final list = <Map>[
        for (final m in r ?? <Map>[])
          Map.of(m)
            ..removeWhere((k, v) =>
                k == 'r' && v is num && (!v.isFinite || v < 0)),
      ];
      // Rated first (highest, 10+ above 10), then the rest in your own order.
      double score(Map m) =>
          m['r'] is num ? (m['r'] as num) + (m['p'] == true ? .001 : 0) : -1;
      num order(Map m) => m['o'] is num ? m['o'] as num : 0;
      list.sort((a, b) {
        final c = score(b).compareTo(score(a));
        return c != 0 ? c : order(a).compareTo(order(b));
      });
      if (mounted && gen == _loadGen) setState(() => all = list);
    } catch (e) {
      if (mounted && gen == _loadGen) {
        setState(() => error = 'My Shows আনা গেল না। Owner account-এ login ও internet দেখুন।');
      }
    }
  }

  // Build caches keyed by list identity (+query/filter): rank map,
  // rated count, lowercased titles and the filtered list were all
  // rebuilt on every build, i.e. every search keystroke.
  List<Map>? _cacheList;
  int _cacheRated = 0;
  Map<Map, int> _cacheRank = const {};
  List<String> _cacheLower = const [];
  (String, String)? _shownKey;
  List<Map> _cacheShown = const [];

  @override
  Widget build(BuildContext context) {
    final list = all;
    if (!identical(_cacheList, list)) {
      _cacheList = list;
      _shownKey = null;
      _cacheRated = list?.where((m) => m['r'] is num).length ?? 0;
      // Identity rank map: indexOf per tile is O(n^2) on a long list.
      final rank = Map<Map, int>.identity();
      if (list != null) {
        for (var i = 0; i < list.length; i++) rank[list[i]] = i + 1;
      }
      _cacheRank = rank;
      _cacheLower = [
        for (final m in list ?? <Map>[])
          '${m['t'] ?? ''}'.toLowerCase().replaceAll(RegExp(r'\s+'), ' ')
      ];
    }
    final rated = _cacheRated;
    final rank = _cacheRank;
    if (_shownKey != (query, filter)) {
      _shownKey = (query, filter);
      final src = list ?? <Map>[];
      _cacheShown = [
        for (var i = 0; i < src.length; i++)
          if ((filter == 'all' ||
                  (filter == 'rated') == (src[i]['r'] is num)) &&
              _cacheLower[i].contains(query))
            src[i]
      ];
    }
    final shown = _cacheShown;
    return Scaffold(
      appBar: AppBar(title: const Text('My Shows'), actions: [
        IconButton(icon: const Icon(Icons.add), onPressed: () => _edit()),
      ]),
      body: error != null
          ? Center(
              child: TextButton(onPressed: _load, child: Text('$error\nRetry')))
          : list == null
              ? const Center(child: CircularProgressIndicator())
              : Column(children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    child: TextField(
                      decoration:
                          const InputDecoration(hintText: 'Search my shows'),
                      onChanged: (v) => setState(() => query = v
                          .trim()
                          .toLowerCase()
                          .replaceAll(RegExp(r'\s+'), ' ')),
                    ),
                  ),
                  const SizedBox(height: 8),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    child: Row(children: [
                      for (final e in const {
                        'list': 'List',
                        'tier': 'Tiers',
                        'stats': 'Stats'
                      }.entries)
                        _chip(e.value, view == e.key, () => view = e.key),
                      const SizedBox(width: 12),
                      for (final e in const {
                        'all': 'All',
                        'rated': 'Rated',
                        'wait': 'Waiting'
                      }.entries)
                        _chip(e.value, filter == e.key, () => filter = e.key),
                    ]),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(8),
                    child: Text('${list.length} shows · $rated rated'),
                  ),
                  Expanded(
                    child: view == 'tier'
                        ? _tierView(shown)
                        : view == 'stats'
                            ? _statsView(list)
                            : ListView.builder(
                                padding:
                                    const EdgeInsets.fromLTRB(14, 0, 14, 24),
                                cacheExtent: 400,
                                itemCount: shown.length,
                                itemBuilder: (_, i) => RepaintBoundary(
                                    child: PosterSemantics(
                                    label: '${shown[i]['t'] ?? ''}',
                                    onTap: () => _openDetail(shown[i]),
                                    onLongPress: () => _edit(shown[i]),
                                    child: GestureDetector(
                                        onTap: () => _openDetail(shown[i]),
                                        onLongPress: () => _edit(shown[i]),
                                        child: _tile(
                                            shown[i], rank[shown[i]] ?? 0)))),
                              ),
                  ),
                ]),
    );
  }

  bool _openingDetail = false;

  /// Tap opens the catalogue detail (Where/Source); long-press edits.
  Future<void> _openDetail(Map m) async {
    if (_openingDetail) return; // double tap stacked snackbars/loads
    _openingDetail = true;
    try {
      await _openDetailOnce(m);
    } finally {
      _openingDetail = false;
    }
  }

  Future<void> _openDetailOnce(Map m) async {
    final title = '${m['t'] ?? ''}';
    if (title.isEmpty) return;
    try {
      final cat = await ShowCatalogue.load();
      // Exact title only: search(limit: 1) opened a different show
      // whose title merely contained these words.
      final found = [
        for (final f in cat.search(title, limit: 20))
          if (showCleanKey(f.title) == showCleanKey(title)) f
      ];
      if (!mounted) return;
      if (found.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Catalogue-এ পাওয়া যায়নি')));
        return;
      }
      await pushOnce(context, MaterialPageRoute<void>(
          builder: (_) => ShowDetail(found.first)));
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Catalogue লোড হয়নি')));
      }
    }
  }

  Future<void> _write(String method, Map m) async {
    try {
      await const MethodChannel('onair').invokeMethod(method, m);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('Save হলো না')));
      }
    }
    if (mounted) await _load();
  }

  bool _editing = false;

  Future<void> _edit([Map? m]) async {
    if (_editing) return; // double tap/long-press stacked edit dialogs
    _editing = true;
    try {
      await _editOnce(m);
    } finally {
      _editing = false;
    }
  }

  Future<void> _editOnce([Map? m]) async {
    final name = TextEditingController(text: '${m?['t'] ?? ''}');
    final rating = TextEditingController(text: '${m?['r'] ?? ''}');
    final action = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(m == null ? 'Add show' : 'Edit show'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
              controller: name,
              decoration: const InputDecoration(hintText: 'Name')),
          TextField(
              controller: rating,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(hintText: 'Rating 0-10')),
        ]),
        actions: [
          if (m != null)
            TextButton(
                onPressed: () => Navigator.pop(c, 'delete'),
                child: const Text('Delete')),
          FilledButton(
              onPressed: () => Navigator.pop(c, 'save'),
              child: const Text('Save')),
        ],
      ),
    );
    final typedName = name.text.trim();
    final typedRating = rating.text.trim();
    name.dispose();
    rating.dispose();
    if (!mounted) return;
    if (action == 'delete') {
      // Destructive and synced: one stray tap must not delete.
      final yes = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text('Delete "${m?['t'] ?? ''}"?'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Cancel')),
            FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Delete')),
          ],
        ),
      );
      if (yes == true) await _write('showDelete', {'id': m!['id']});
      return;
    }
    if (action != 'save' || typedName.isEmpty) return;
    // '8,5' is how many keyboards/users write it: accept the
    // comma decimal instead of rejecting the rating.
    final r = double.tryParse(typedRating.replaceAll(',', '.'));
    // 'NaN'/'Infinity' parse fine and clamp() turned them into a
    // perfect 10: junk must be rejected, not rewarded.
    if (typedRating.isNotEmpty && (r == null || !r.isFinite)) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Rating সংখ্যা হতে হবে (0-10)')));
      return;
    }
    await _write('showSave', {
      'id': m?['id'] ?? 's${DateTime.now().millisecondsSinceEpoch}',
      't': typedName,
      // Clearing the field un-rates: merge-save cannot delete
      // 'r', so -1 is the stored sentinel (sanitized on load).
      // Before, the old rating silently survived the clear.
      'r': r == null ? -1 : r.clamp(0, 10),
      // A new rating moves the show to its own tier again, and
      // drops a stale 10+ flag that kept showing after a downgrade.
      if (r != m?['r']) ...{'tv': -1, 'p': false},
      'u': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Widget _chip(String label, bool selected, VoidCallback pick) => Padding(
        padding: const EdgeInsets.only(right: 6),
        child: ChoiceChip(
          label: Text(label),
          selected: selected,
          onSelected: (_) => setState(pick),
        ),
      );

  /// Same tier limits as the old app. A saved manual tier ("tv") wins.
  int _tierOf(Map m) {
    final saved = m['tv'];
    if (saved is num && saved >= 0 && saved < _tiers.length) {
      return saved.toInt();
    }
    final r = m['r'];
    if (r is! num) return _tiers.length - 1;
    final i = _tiers.indexWhere((t) => r >= t.$2);
    return i < 0 ? _tiers.length - 1 : i;
  }

  Widget _poster(Map m, double width, double height) {
    // pp may be a TMDB path, a full URL, or junk ('null', a Map
    // stringified): only a real path/URL reaches Image.network.
    final raw = m['pp'];
    final path = raw is String ? raw.trim() : '';
    final built = path.startsWith('/')
        ? 'https://image.tmdb.org/t/p/w154$path'
        : path;
    // pp '/null' built a w154/null URL that bypassed the guard.
    final posterUrl = badPoster(built) ? '' : built;
    final letter = Center(
        child: Text('${m['t'] ?? '?'}',
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 10)));
    return SizedBox(
      width: width,
      height: height,
      child: posterUrl.isEmpty
          ? letter
          : Image.network(
              posterUrl,
              cacheWidth: 154,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => letter),
    );
  }

  Widget _tierView(List<Map> shown) {
    final groups = List.generate(_tiers.length, (_) => <Map>[]);
    for (final m in shown) {
      if (m['r'] is num) groups[_tierOf(m)].add(m);
    }
    final waiting = shown.where((m) => m['r'] is! num).toList();
    Widget target(int i, Widget child) => DragTarget<Map>(
          onAcceptWithDetails: (d) => _write('showSave', {
            'id': d.data['id'],
            'tv': i,
            // Dragging out of GOAT must drop the 10+ flag too.
            'p': false,
            if (d.data['r'] is! num) 'r': _tiers[i].$2,
            'u': DateTime.now().millisecondsSinceEpoch,
          }),
          builder: (_, __, ___) => child,
        );
    Widget row(String name, Color color, List<Map> items) => Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Glass(
            padding: const EdgeInsets.all(10),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(
                width: 54,
                child: Column(children: [
                  Text(name,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          color: color,
                          fontSize: 16,
                          fontWeight: FontWeight.w800)),
                  Text('${items.length}'),
                ]),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Wrap(spacing: 6, runSpacing: 6, children: [
                  for (final m in items)
                    LongPressDraggable<Map>(data: m, feedback: _poster(m, 48, 70), childWhenDragging: Opacity(opacity: .3, child: _poster(m, 48, 70)), child: _poster(m, 48, 70)),
                ]),
              ),
            ]),
          ),
        );
    // Builder: eager children built every tier row (and every poster
    // in it) on open, however far below the fold.
    final tierRows = filter == 'wait' ? 0 : _tiers.length;
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 24),
      itemCount: tierRows + (waiting.isNotEmpty ? 1 : 0),
      itemBuilder: (_, i) => i < tierRows
          ? target(i, row(_tiers[i].$1, _tiers[i].$3, groups[i]))
          : row('Wait', Colors.grey, waiting),
    );
  }

  Widget _statsView(List<Map> list) {
    final rated = list.where((m) => m['r'] is num).toList();
    final counts = List.filled(_tiers.length, 0);
    var sum = 0.0;
    for (final m in rated) {
      counts[_tierOf(m)]++;
      sum += (m['r'] as num).toDouble();
    }
    final biggest = counts.fold<int>(1, (a, b) => b > a ? b : a);
    final movies = list.where((m) => m['ty'] == 'm').length;
    String mark(Map m) =>
        m['p'] == true ? '10+' : (m['r'] as num).toStringAsFixed(2);
    Widget line(String label, String value) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(children: [
            Expanded(child: Text(label)),
            Flexible(
                child: Text(value,
                    textAlign: TextAlign.end,
                    style: const TextStyle(fontWeight: FontWeight.w800))),
          ]),
        );
    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 24),
      children: [
        Glass(
          child: Column(children: [
            line('Total', '${list.length}'),
            line('Rated', '${rated.length}'),
            line('Waiting', '${list.length - rated.length}'),
            line('Average',
                rated.isEmpty ? '—' : (sum / rated.length).toStringAsFixed(2)),
            // The list is already sorted from highest to lowest.
            if (rated.isNotEmpty) ...[
              line('Highest · ${mark(rated.first)}', '${rated.first['t']}'),
              line('Lowest · ${mark(rated.last)}', '${rated.last['t']}'),
            ],
            line('Series', '${list.length - movies}'),
            line('Movie', '$movies'),
          ]),
        ),
        const SizedBox(height: 14),
        Glass(
          child: Column(children: [
            for (var i = 0; i < _tiers.length; i++)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(children: [
                  SizedBox(width: 52, child: Text(_tiers[i].$1)),
                  Expanded(
                    child: LinearProgressIndicator(
                        value: counts[i] / biggest,
                        minHeight: 8,
                        color: _tiers[i].$3),
                  ),
                  SizedBox(
                      width: 36,
                      child:
                          Text('${counts[i]}', textAlign: TextAlign.end)),
                ]),
              ),
          ]),
        ),
      ],
    );
  }

  Widget _tile(Map m, int rank) {
    final rawPoster = m['pp'];
    final posterPath = rawPoster is String ? rawPoster.trim() : '';
    final builtPoster = posterPath.startsWith('/')
        ? 'https://image.tmdb.org/t/p/w154$posterPath'
        : posterPath;
    final poster = badPoster(builtPoster) ? '' : builtPoster;
    final r = m['r'];
    final va = m['va'];
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Glass(
        child: Row(children: [
          SizedBox(width: 38, child: Text(r is num ? '#$rank' : '–')),
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(
              width: 48,
              height: 70,
              child: poster.isEmpty
                  ? const Icon(Icons.movie_outlined)
                  : Image.network(
                      poster,
                      fit: BoxFit.cover,
                      cacheWidth: 154,
                      errorBuilder: (_, __, ___) => const Icon(Icons.movie_outlined)),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${m['t'] ?? ''}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w700)),
              Text('${m['ty'] == 'm' ? 'Movie' : 'Series'}'
                  '${va is num && va > 0 ? ' · TMDB ${va.toStringAsFixed(1)}' : ''}'),
            ]),
          ),
          if (r is num)
            Text(m['p'] == true ? '10+' : r.toStringAsFixed(2),
                style: const TextStyle(fontWeight: FontWeight.w800)),
        ]),
      ),
    );
  }
}
