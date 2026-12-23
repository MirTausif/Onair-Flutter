import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart';
import 'i18n.dart';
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

/// My Shows: Firestore "ownerShows" when Firebase is configured,
/// otherwise fully local (phone prefs). The phone build has no
/// google-services config yet, so the native 'shows' call errors;
/// that must never be a black login-error page — local data shows
/// and saves on the phone, and merges up once Firebase works.
class ShowsScreen extends StatefulWidget {
  const ShowsScreen({super.key});
  @override
  State<ShowsScreen> createState() => _ShowsState();
}

class _ShowsState extends State<ShowsScreen> {
  List<Map>? all;
  bool offline = false; // native/Firebase unavailable: local mode
  String query = '';
  String view = 'list';
  String filter = 'all';

  @override
  void initState() {
    super.initState();
    _load();
  }

  int _loadGen = 0;

  static List<Map> _sorted(List<Map> list) {
    // Rated first (highest, 10+ above 10), then the rest in your own order.
    double score(Map m) =>
        m['r'] is num ? (m['r'] as num) + (m['p'] == true ? .001 : 0) : -1;
    num order(Map m) => m['o'] is num ? m['o'] as num : 0;
    return list
      ..sort((a, b) {
        final c = score(b).compareTo(score(a));
        return c != 0 ? c : order(a).compareTo(order(b));
      });
  }

  static Map _clean(Map m) => Map.of(m)
    ..removeWhere(
        (k, v) => k == 'r' && v is num && (!v.isFinite || v < 0));

  Future<List<Map>> _local() async {
    try {
      final raw = await getPref('myShowsLocal');
      if (raw == null) return [];
      return [
        for (final m in jsonDecode(raw) as List)
          if (m is Map && m['id'] != null) _clean(m)
      ];
    } catch (_) {
      return [];
    }
  }

  Future<Set<String>> _tombstones() async {
    try {
      return {
        for (final e in jsonDecode(await getPref('myShowsDeleted') ?? '[]')
            as List)
          '$e'
      };
    } catch (_) {
      return {};
    }
  }

  Future<void> _persist(List<Map> list) => setPref(
      'myShowsLocal',
      jsonEncode([
        for (final m in list)
          {
            for (final e in m.entries)
              if (e.value is num || e.value is String || e.value is bool)
                '${e.key}': e.value
          }
      ]));

  Future<void> _load() async {
    if (!mounted) return;
    // Overlapping loads (two saves in a row): only the newest may
    // publish, or the slower older list overwrites the fresh one.
    final gen = ++_loadGen;
    // Local first: the list renders instantly, login or not.
    final local = await _local();
    final gone = await _tombstones();
    if (mounted && gen == _loadGen && all == null) {
      setState(() => all = _sorted(local));
    }
    try {
      final r = await const MethodChannel('onair').invokeListMethod<Map>('shows');
      // Copy + sanitize: a NaN/Infinity/negative rating from
      // Firestore poisoned the sort, the average and the tiers,
      // and 'r': -1 is how a cleared rating is stored (merge-save
      // cannot delete a field), so it must read back as unrated.
      final remote = <Map>[
        for (final m in r ?? <Map>[])
          if (!gone.contains('${m['id']}')) _clean(m)
      ];
      // Merge: phone-only shows (added while Firebase was off)
      // survive and are pushed up; for the same id the newer
      // edit ('u') wins.
      final byId = {for (final m in remote) '${m['id']}': m};
      for (final m in local) {
        final id = '${m['id']}';
        final cur = byId[id];
        if (cur == null) {
          byId[id] = m;
          const MethodChannel('onair')
              .invokeMethod('showSave', m)
              .catchError((Object _) => null);
        } else if ((m['u'] is num ? m['u'] as num : 0) >
            (cur['u'] is num ? cur['u'] as num : 0)) {
          byId[id] = {...cur, ...m};
        }
      }
      final list = _sorted(byId.values.toList());
      if (gen == _loadGen) await _persist(list);
      if (mounted && gen == _loadGen) {
        setState(() {
          all = list;
          offline = false;
        });
      }
    } catch (e) {
      // No Firebase config / no login / no internet: keep the
      // local list (possibly empty) and say so — never a dead
      // black error page.
      if (mounted && gen == _loadGen) {
        setState(() {
          all = _sorted(local);
          offline = true;
        });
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
      appBar: AppBar(title: Text(tr('My Shows')), actions: [
        IconButton(
            tooltip: tr('Import shows (JSON)'),
            icon: const Icon(Icons.file_upload_outlined),
            onPressed: _import),
        IconButton(icon: const Icon(Icons.add), onPressed: () => _edit()),
      ]),
      body: list == null
              ? const Center(child: CircularProgressIndicator())
              : Column(children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    child: TextField(
                      decoration:
                          InputDecoration(hintText: tr('Search my shows')),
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
                        _chip(tr(e.value), view == e.key, () => view = e.key),
                      const SizedBox(width: 12),
                      for (final e in const {
                        'all': 'All',
                        'rated': 'Rated',
                        'wait': 'Waiting'
                      }.entries)
                        _chip(tr(e.value), filter == e.key, () => filter = e.key),
                    ]),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(8),
                    child: Text(tr('{n} shows · {r} rated')
                          .replaceAll('{n}', '${list.length}')
                          .replaceAll('{r}', '$rated')),
                  ),
                  if (offline)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
                      child: Glass(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 14, vertical: 10),
                        child: Row(children: [
                          const Icon(Icons.phone_android, size: 18),
                          const SizedBox(width: 8),
                          Expanded(
                              child: Text(
                                  tr('Sync off — no login needed. Your '
                                      'list, tiers and stats are saved on '
                                      'this phone; sync will start once '
                                      'Firebase is enabled.'),
                                  style: const TextStyle(fontSize: 13))),
                          TextButton(
                              onPressed: _load, child: Text(tr('Retry'))),
                        ]),
                      ),
                    ),
                  Expanded(
                    child: list.isEmpty
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(24),
                              child: Glass(
                                child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Icon(Icons.movie_outlined,
                                          size: 44),
                                      const SizedBox(height: 10),
                                      Text(tr('No shows yet'),
                                          style: const TextStyle(
                                              fontSize: 17,
                                              fontWeight: FontWeight.w700)),
                                      const SizedBox(height: 6),
                                      Text(
                                          tr('Add shows you have watched and '
                                              'rate them — List, Tiers and '
                                              'Stats will appear here.'),
                                          textAlign: TextAlign.center),
                                      const SizedBox(height: 14),
                                      FilledButton.icon(
                                          onPressed: () => _edit(),
                                          icon: const Icon(Icons.add),
                                          label: Text(tr('Add show'))),
                                    ]),
                              ),
                            ),
                          )
                        : shown.isEmpty && view != 'stats'
                            ? Center(
                                child: Text(tr('Nothing in this search/filter')))
                            : view == 'tier'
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
            SnackBar(content: Text(tr('Not found in the catalogue'))));
        return;
      }
      await pushOnce(context, MaterialPageRoute<void>(
          builder: (_) => ShowDetail(found.first)));
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(tr('Catalogue could not be loaded'))));
      }
    }
  }

  Future<void> _write(String method, Map m) async {
    // Local first: the change is visible and saved on the phone
    // even with no login/Firebase; native sync is best-effort.
    final list = [for (final e in all ?? <Map>[]) Map.of(e)];
    if (method == 'showDelete') {
      list.removeWhere((e) => '${e['id']}' == '${m['id']}');
      final gone = await _tombstones()..add('${m['id']}');
      await setPref('myShowsDeleted', jsonEncode(gone.toList()));
    } else {
      final i = list.indexWhere((e) => '${e['id']}' == '${m['id']}');
      if (i < 0) {
        list.add(_clean(Map.of(m)));
      } else {
        list[i] = _clean({...list[i], ...m});
      }
    }
    final sorted = _sorted(list);
    await _persist(sorted);
    if (mounted) setState(() => all = sorted);
    try {
      await const MethodChannel('onair').invokeMethod(method, m);
      if (offline && mounted) setState(() => offline = false);
    } catch (e) {
      if (mounted && !offline) setState(() => offline = true);
    }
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
    final poster = TextEditingController(text: '${m?['pp'] ?? ''}');
    var type = m?['ty'] == 'm' ? 'm' : 's';
    final action = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(tr(m == null ? 'Add show' : 'Edit show')),
        content: StatefulBuilder(
          builder: (c, setLocal) =>
              Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(
                controller: name,
                decoration: InputDecoration(hintText: tr('Name'))),
            TextField(
                controller: rating,
                keyboardType: const TextInputType.numberWithOptions(
                    decimal: true),
                decoration: InputDecoration(hintText: tr('Rating 0-10'))),
            TextField(
                controller: poster,
                decoration: InputDecoration(
                    hintText: tr('Poster URL (optional)'))),
            const SizedBox(height: 8),
            Row(children: [
              ChoiceChip(
                  label: Text(tr('Series')),
                  selected: type == 's',
                  onSelected: (_) => setLocal(() => type = 's')),
              const SizedBox(width: 8),
              ChoiceChip(
                  label: Text(tr('Movie')),
                  selected: type == 'm',
                  onSelected: (_) => setLocal(() => type = 'm')),
            ]),
          ]),
        ),
        actions: [
          if (m != null)
            TextButton(
                onPressed: () => Navigator.pop(c, 'delete'),
                child: Text(tr('Delete'))),
          FilledButton(
              onPressed: () => Navigator.pop(c, 'save'),
              child: Text(tr('Save'))),
        ],
      ),
    );
    final typedName = name.text.trim();
    final typedRating = rating.text.trim();
    final typedPoster = poster.text.trim();
    name.dispose();
    rating.dispose();
    poster.dispose();
    if (!mounted) return;
    if (action == 'delete') {
      // Destructive and synced: one stray tap must not delete.
      final yes = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(tr('Delete "{t}"?')
              .replaceAll('{t}', '${m?['t'] ?? ''}')),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: Text(tr('Cancel'))),
            FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: Text(tr('Delete'))),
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
          SnackBar(content: Text(tr('Rating must be a number (0-10)'))));
      return;
    }
    await _write('showSave', {
      'id': m?['id'] ?? 's${DateTime.now().millisecondsSinceEpoch}',
      't': typedName,
      // Clearing the field un-rates: merge-save cannot delete
      // 'r', so -1 is the stored sentinel (sanitized on load).
      // Before, the old rating silently survived the clear.
      'r': r == null ? -1 : r.clamp(0, 10),
      'ty': type,
      // Only a real URL/path is stored; clearing the field clears
      // the poster ('' reads back as no poster, initials tile).
      'pp': (typedPoster.startsWith('http') ||
              typedPoster.startsWith('/'))
          ? typedPoster
          : '',
      // A new rating moves the show to its own tier again, and
      // drops a stale 10+ flag that kept showing after a downgrade.
      if (r != m?['r']) ...{'tv': -1, 'p': false},
      'u': DateTime.now().millisecondsSinceEpoch,
    });
  }


  bool _importing = false;

  /// Restore shows from a pasted JSON export (list of maps with
  /// t/r/ty/pp/id, or plain title strings). Local merge only:
  /// existing ids keep the newer edit, nothing is invented, and a
  /// bad paste changes nothing.
  Future<void> _import() async {
    if (_importing) return;
    _importing = true;
    try {
      final ctrl = TextEditingController();
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(tr('Import shows')),
          content: TextField(
            controller: ctrl,
            maxLines: 6,
            decoration: InputDecoration(
                hintText: tr('Paste a JSON list — [{"t":"Name","r":9.5}]')),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: Text(tr('Cancel'))),
            FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: Text(tr('Import'))),
          ],
        ),
      );
      final text = ctrl.text.trim();
      ctrl.dispose();
      if (ok != true || text.isEmpty || !mounted) return;
      final decoded = jsonDecode(text);
      if (decoded is! List) throw const FormatException('not a list');
      var added = 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      for (final e in decoded) {
        final Map m;
        if (e is String && e.trim().isNotEmpty) {
          m = {'t': e.trim()};
        } else if (e is Map && '${e['t'] ?? ''}'.trim().isNotEmpty) {
          m = e;
        } else {
          continue;
        }
        final title = '${m['t']}'.trim();
        final existing = (all ?? <Map>[]).where(
            (x) => '${x['t']}'.toLowerCase() == title.toLowerCase());
        await _write('showSave', {
          'id': m['id'] ??
              (existing.isNotEmpty
                  ? existing.first['id']
                  : 's$now-${added++}'),
          't': title,
          if (m['r'] is num && (m['r'] as num).isFinite)
            'r': (m['r'] as num).clamp(0, 10),
          if (m['ty'] == 'm' || m['ty'] == 's') 'ty': m['ty'],
          if (m['pp'] is String &&
              ('${m['pp']}'.startsWith('http') ||
                  '${m['pp']}'.startsWith('/')))
            'pp': m['pp'],
          'u': now,
        });
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(tr('Import done — {n} shows now')
                .replaceAll('{n}', '${all?.length ?? 0}'))));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(
                tr('Could not read that JSON — nothing changed'))));
      }
    } finally {
      _importing = false;
    }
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
    final title = '${m['t'] ?? '?'}'.trim();
    final letter = Container(
        alignment: Alignment.center,
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
            gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  OnairGlass.violet.withValues(alpha: .50),
                  OnairGlass.blue.withValues(alpha: .32),
                ])),
        child: Text(title.isEmpty ? '?' : title,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: const TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w700,
                color: Colors.white)));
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
          : row(tr('Wait'), Colors.grey, waiting),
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
            line(tr('Total'), '${list.length}'),
            line(tr('Rated'), '${rated.length}'),
            line(tr('Waiting'), '${list.length - rated.length}'),
            line(tr('Average'),
                rated.isEmpty ? '—' : (sum / rated.length).toStringAsFixed(2)),
            line(tr('Rated %'),
                list.isEmpty ? '—' : '${(rated.length * 100 / list.length).round()}%'),
            line(tr('Median'), () {
              if (rated.isEmpty) return '—';
              final rs = [for (final m in rated) (m['r'] as num).toDouble()]
                ..sort();
              final mid = rs.length ~/ 2;
              final med = rs.length.isOdd
                  ? rs[mid]
                  : (rs[mid - 1] + rs[mid]) / 2;
              return med.toStringAsFixed(2);
            }()),
            // The list is already sorted from highest to lowest.
            if (rated.isNotEmpty) ...[
              line('${tr('Highest')} · ${mark(rated.first)}', '${rated.first['t']}'),
              line('${tr('Lowest')} · ${mark(rated.last)}', '${rated.last['t']}'),
            ],
            line(tr('Series'), '${list.length - movies}'),
            line(tr('Movie'), '$movies'),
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
                  ? _poster(m, 48, 70)
                  : Image.network(
                      poster,
                      fit: BoxFit.cover,
                      cacheWidth: 154,
                      gaplessPlayback: true,
                      errorBuilder: (_, __, ___) => _poster(m, 48, 70)),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${m['t'] ?? ''}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w700)),
              Text(tr(m['ty'] == 'm' ? 'Movie' : 'Series') +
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
