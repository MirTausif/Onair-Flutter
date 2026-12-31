import 'dart:convert';

import 'net_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart';
import 'i18n.dart';
import 'live.dart' show LiveScreen;
import 'show.dart';
import 'show_fetch.dart';
import 'theme.dart';
import 'voice_input.dart';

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
  final _voiceCtl = TextEditingController();
  String view = 'list';
  String filter = 'all';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _voiceCtl.dispose();
    super.dispose();
  }

  int _loadGen = 0;

  static double _score(Map m) => m['r'] is num
      ? (m['r'] as num).toDouble() + (m['p'] == true ? .001 : 0)
      : -1;

  static List<Map> _sorted(List<Map> list) {
    // Rated first (highest, 10+ above 10), then the rest.
    num order(Map m) => m['o'] is num ? m['o'] as num : 0;
    return list
      ..sort((a, b) {
        final c = _score(b).compareTo(_score(a));
        return c != 0 ? c : order(a).compareTo(order(b));
      });
  }

  /// Your own drag order (list reorder / tier drag), kept only on
  /// this phone in 'myShowsOrder' so a Firestore merge can never
  /// silently undo it. Items not in the order yet (new, or rating
  /// just edited) slot in by rating among the ordered ones.
  List<String> _order = [];

  List<Map> _applyOrder(List<Map> scoreSorted) {
    if (_order.isEmpty) return scoreSorted;
    final pos = {for (var i = 0; i < _order.length; i++) _order[i]: i};
    final result = [
      for (final m in scoreSorted)
        if (pos.containsKey('${m['id']}')) m
    ]..sort((a, b) => pos['${a['id']}']!.compareTo(pos['${b['id']}']!));
    for (final m in scoreSorted) {
      if (pos.containsKey('${m['id']}')) continue;
      final i = result.indexWhere((e) => _score(e) < _score(m));
      result.insert(i < 0 ? result.length : i, m);
    }
    return result;
  }

  Future<void> _saveOrder(List<Map> list) async {
    _order = [for (final m in list) '${m['id']}'];
    try {
      await setPref('myShowsOrder', jsonEncode(_order));
    } catch (_) {}
  }

  static Map _clean(Map m) {
    final out = Map.of(m)
      ..removeWhere((k, v) => k == 'r' && v is num && (!v.isFinite || v < 0));
    // A stray 10+ flag on a lower (or cleared) rating showed '10+'
    // on an 8-rated card: the flag only means anything at 10.
    if (out['p'] == true && !(out['r'] is num && (out['r'] as num) >= 10)) {
      out.remove('p');
    }
    return out;
  }

  Future<List<Map>> _local() async {
    try {
      final raw = await getPref('myShowsLocal');
      if (raw == null) return [];
      final seen = <String>{};
      return [
        for (final m in jsonDecode(raw) as List)
          if (m is Map && m['id'] != null && seen.add('${m['id']}')) _clean(m)
      ];
    } catch (_) {
      return [];
    }
  }

  Future<Set<String>> _tombstones() async {
    try {
      return {
        for (final e
            in jsonDecode(await getPref('myShowsDeleted') ?? '[]') as List)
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
    try {
      final rawOrder = await getPref('myShowsOrder');
      final decoded = rawOrder == null ? null : jsonDecode(rawOrder);
      if (decoded is List) _order = [for (final e in decoded) '$e'];
    } catch (_) {}
    // Local first: the list renders instantly, login or not.
    final local = await _local();
    final gone = await _tombstones();
    if (mounted && gen == _loadGen && all == null) {
      setState(() => all = _applyOrder(_sorted(local)));
    }
    try {
      final r =
          await const MethodChannel('onair').invokeListMethod<Map>('shows');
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
      final list = _applyOrder(_sorted(byId.values.toList()));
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
          all = _applyOrder(_sorted(local));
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
      appBar: AppBar(automaticallyImplyLeading: false, title: Text(tr('My Shows')), actions: [
        IconButton(
            tooltip: tr('Export shows (JSON)'),
            icon: const Icon(Icons.file_download_outlined),
            onPressed: _export),
        IconButton(
            tooltip: tr('Import shows (JSON)'),
            icon: const Icon(Icons.file_upload_outlined),
            onPressed: _import),
      ]),
      body: list == null
          ? const Center(child: CircularProgressIndicator())
          : Column(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 4, 14, 10),
                child: Row(children: [
                  Expanded(
                      child: _pill(tr('Channels'), false, () {
                    // The real channel list, pushed over My Shows;
                    // back returns here (old Channels/My Shows tabs).
                    pushOnce(
                        context,
                        MaterialPageRoute<void>(
                            builder: (_) =>
                                const Scaffold(body: LiveScreen())));
                  })),
                  const SizedBox(width: 10),
                  Expanded(child: _pill(tr('My Shows'), true, null)),
                ]),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(children: [
                  Expanded(
                    child: TextField(
                      controller: _voiceCtl,
                      decoration: InputDecoration(
                          hintText: tr('Search my shows'),
                          suffixIcon: VoiceMicButton(
                              controller: _voiceCtl,
                              mode: VoiceMode.search,
                              size: 34,
                              iconSize: 19,
                              onSearch: (v) => setState(() => query = v
                                  .trim()
                                  .toLowerCase()
                                  .replaceAll(RegExp(r'\s+'), ' ')))),
                      onChanged: (v) => setState(() => query = v
                          .trim()
                          .toLowerCase()
                          .replaceAll(RegExp(r'\s+'), ' ')),
                    ),
                  ),
                  const SizedBox(width: 10),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                        backgroundColor: Colors.white,
                        foregroundColor: Colors.black),
                    onPressed: () => _edit(),
                    icon: const Icon(Icons.add, size: 18),
                    label: Text(tr('Add')),
                  ),
                ]),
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
                      TextButton(onPressed: _load, child: Text(tr('Retry'))),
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
                                  const Icon(Icons.movie_outlined, size: 44),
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
                                : ReorderableListView.builder(
                                    padding: const EdgeInsets.fromLTRB(
                                        14, 0, 14, 24),
                                    buildDefaultDragHandles: false,
                                    itemCount: shown.length,
                                    onReorderItem: (oldIndex, newIndex) =>
                                        _reorder(shown, oldIndex, newIndex),
                                    itemBuilder: (_, i) => RepaintBoundary(
                                        key: ValueKey('${shown[i]['id']}'),
                                        child: PosterSemantics(
                                            label: '${shown[i]['t'] ?? ''}',
                                            onTap: () => _openDetail(shown[i]),
                                            onLongPress: () => _edit(shown[i]),
                                            child: GestureDetector(
                                                onTap: () =>
                                                    _openDetail(shown[i]),
                                                onLongPress: () =>
                                                    _edit(shown[i]),
                                                child: _tile(shown[i],
                                                    rank[shown[i]] ?? 0,
                                                    dragIndex: i)))),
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
      await pushOnce(context,
          MaterialPageRoute<void>(builder: (_) => ShowDetail(found.first)));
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
      final gone = await _tombstones()
        ..add('${m['id']}');
      await setPref('myShowsDeleted', jsonEncode(gone.toList()));
    } else {
      final i = list.indexWhere((e) => '${e['id']}' == '${m['id']}');
      if (i < 0) {
        list.add(_clean(Map.of(m)));
      } else {
        list[i] = _clean({...list[i], ...m});
      }
    }
    final sorted = _applyOrder(_sorted(list));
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
    final rating = TextEditingController(
        text: m?['p'] == true ? '10+' : '${m?['r'] ?? ''}');
    final poster = TextEditingController(text: '${m?['pp'] ?? ''}');
    var type = m?['ty'] == 'm' ? 'm' : 's';
    final action = await showGlassDialog<String>(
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
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(hintText: tr('Rating 0-10'))),
            TextField(
                controller: poster,
                decoration:
                    InputDecoration(hintText: tr('Poster URL (optional)'))),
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
      final yes = await showGlassDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title:
              Text(tr('Delete "{t}"?').replaceAll('{t}', '${m?['t'] ?? ''}')),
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
      if (yes == true) {
        _order.remove('${m!['id']}');
        await _write('showDelete', {'id': m['id']});
        if (all != null) await _saveOrder(all!);
      }
      return;
    }
    if (action != 'save' || typedName.isEmpty) return;
    // '8,5' is how many keyboards/users write it: accept the
    // comma decimal instead of rejecting the rating.
    // '10+' is a real old-app rating (above a plain 10.00); a
    // typed value just over 10 means the same, far over is junk.
    final plus = typedRating.replaceAll(' ', '') == '10+';
    final parsed = double.tryParse(typedRating.replaceAll(',', '.'));
    final r = plus ? 10.0 : parsed;
    // 'NaN'/'Infinity' parse fine and clamp() turned them into a
    // perfect 10: junk must be rejected, not rewarded.
    if (typedRating.isNotEmpty &&
        (r == null || !r.isFinite || r < 0 || r > 11)) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Rating must be a number (0-10)'))));
      return;
    }
    final saveId = m?['id'] ?? 's${DateTime.now().millisecondsSinceEpoch}';
    // A new/changed rating re-slots by score; the rest keep the
    // order you dragged them into. A title-only edit stays put.
    if (m == null || r != m['r'] || plus != (m['p'] == true)) {
      _order.remove('$saveId');
    }
    await _write('showSave', {
      'id': saveId,
      't': typedName,
      // Clearing the field un-rates: merge-save cannot delete
      // 'r', so -1 is the stored sentinel (sanitized on load).
      // Before, the old rating silently survived the clear.
      'r': r == null ? -1 : r.clamp(0, 10),
      'ty': type,
      // Only a real URL/path is stored; clearing the field clears
      // the poster ('' reads back as no poster, initials tile).
      'pp': (typedPoster.startsWith('http') || typedPoster.startsWith('/'))
          ? typedPoster
          : '',
      // A new rating moves the show to its own tier again.
      if (r != m?['r'] || plus != (m?['p'] == true)) 'tv': -1,
      'p': plus || (r != null && r > 10),
      'u': DateTime.now().millisecondsSinceEpoch,
    });
    if (all != null) await _saveOrder(all!);
  }

  /// Export the exact JSON shape _import reads back (id/t/r/p/
  /// ty/tv/va/pp), in the order shown. Copy puts it on the
  /// clipboard; nothing is uploaded anywhere.
  Future<void> _export() async {
    final list = all ?? const <Map>[];
    if (list.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('No shows to export yet'))));
      return;
    }
    final text = const JsonEncoder.withIndent('  ').convert([
      for (final m in list)
        {
          'id': m['id'],
          't': m['t'],
          if (m['r'] is num) 'r': m['r'],
          if (m['p'] == true) 'p': true,
          if (m['ty'] != null) 'ty': m['ty'],
          if (m['tv'] is num) 'tv': m['tv'],
          if (m['va'] is num) 'va': m['va'],
          if (m['pp'] is String && (m['pp'] as String).isNotEmpty)
            'pp': m['pp'],
        }
    ]);
    if (!mounted) return;
    await showGlassDialog<void>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(tr('Export shows (JSON)')),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(child: SelectableText(text)),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d),
              child: Text(tr('Close'))),
          FilledButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: text));
                if (d.mounted) Navigator.pop(d);
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                      content: Text(tr('{n} shows copied as JSON')
                          .replaceAll('{n}', '${list.length}'))));
                }
              },
              child: Text(tr('Copy'))),
        ],
      ),
    );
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
      final ok = await showGlassDialog<bool>(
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
        final existing = (all ?? <Map>[])
            .where((x) => '${x['t']}'.toLowerCase() == title.toLowerCase());
        final importId = m['id'] ??
            (existing.isNotEmpty ? existing.first['id'] : 's$now-${added++}');
        if (m['r'] is num) _order.remove('$importId');
        await _write('showSave', {
          'id': importId,
          't': title,
          if (m['r'] is num && (m['r'] as num).isFinite)
            'r': (m['r'] as num).clamp(0, 10),
          if (m['r'] is num && (m['r'] as num).isFinite)
            'p': m['p'] == true || (m['r'] as num) > 10,
          if (m['ty'] == 'm' || m['ty'] == 's') 'ty': m['ty'],
          if (m['tv'] is num &&
              (m['tv'] as num) >= -1 &&
              (m['tv'] as num) < _tiers.length)
            'tv': (m['tv'] as num).toInt(),
          if (m['va'] is num && (m['va'] as num).isFinite) 'va': m['va'],
          if (m['pp'] is String &&
              ('${m['pp']}'.startsWith('http') || '${m['pp']}'.startsWith('/')))
            'pp': m['pp'],
          'u': now,
        });
      }
      if (all != null) await _saveOrder(all!);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(tr('Import done — {n} shows now')
                .replaceAll('{n}', '${all?.length ?? 0}'))));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(tr('Could not read that JSON — nothing changed'))));
      }
    } finally {
      _importing = false;
    }
  }

  /// Drag reorder in List: the shown slice is rearranged inside
  /// the full list (search/filter safe) and the new order is
  /// saved on this phone, so it survives restart and sync merge.
  void _reorder(List<Map> shown, int oldIndex, int newIndex) {
    final full = all;
    if (full == null || oldIndex == newIndex) return;
    // onReorderItem already adjusts newIndex for the removed item.
    final slice = List<Map>.of(shown);
    slice.insert(newIndex, slice.removeAt(oldIndex));
    final positions = [
      for (final m in shown) full.indexWhere((e) => identical(e, m))
    ];
    if (positions.contains(-1)) return;
    final next = List<Map>.of(full);
    for (var i = 0; i < positions.length; i++) {
      next[positions[i]] = slice[i];
    }
    setState(() => all = next);
    _saveOrder(next);
  }

  /// Tier drag drop. [tier] is a _tiers index, or -1 for Waiting
  /// (un-rate). [beforeId] inserts before that poster (drop on a
  /// poster = reorder inside the tier); without it the poster
  /// lands at the end of the tier band. Order is saved first so
  /// the save below cannot re-sort the drop away.
  Future<void> _dropToTier(Map dragged, int tier, {String? beforeId}) async {
    final full = all;
    if (full == null) return;
    final id = '${dragged['id']}';
    final next = [
      for (final m in full)
        if ('${m['id']}' != id) m
    ];
    var at = next.length;
    if (beforeId != null) {
      final i = next.indexWhere((m) => '${m['id']}' == beforeId);
      if (i >= 0) at = i;
    } else if (tier >= 0) {
      final last =
          next.lastIndexWhere((m) => m['r'] is num && _tierOf(m) == tier);
      if (last >= 0) {
        at = last + 1;
      } else {
        final firstLower =
            next.indexWhere((m) => m['r'] is num && _tierOf(m) > tier);
        at = firstLower >= 0 ? firstLower : next.length;
      }
    }
    final moved =
        full.firstWhere((m) => '${m['id']}' == id, orElse: () => dragged);
    next.insert(at, moved);
    await _saveOrder(next);
    await _write('showSave', {
      'id': dragged['id'],
      'tv': tier,
      // 10+ only survives inside GOAT; dragging out drops the flag,
      // dragging within GOAT must not lose it.
      'p': tier == 0 && dragged['p'] == true,
      if (tier < 0) 'r': -1,
      if (tier >= 0 && dragged['r'] is! num) 'r': _tiers[tier].$2,
      'u': DateTime.now().millisecondsSinceEpoch,
    });
  }

  // A poster drop also lands on the band behind it: the poster
  // claims the drop, the band waits a beat and stands down.
  String? _claimedDrop;
  DateTime? _claimedAt;

  void _posterDrop(Map dragged, Map target, int tier) {
    _claimedDrop = '${dragged['id']}';
    _claimedAt = DateTime.now();
    _dropToTier(dragged, tier, beforeId: '${target['id']}');
  }

  void _bandDrop(Map dragged, int tier) {
    Future<void>.delayed(const Duration(milliseconds: 80), () {
      if (_claimedDrop == '${dragged['id']}' &&
          _claimedAt != null &&
          DateTime.now().difference(_claimedAt!) <
              const Duration(milliseconds: 300)) {
        _claimedDrop = null;
        return;
      }
      _dropToTier(dragged, tier);
    });
  }

  /// Old top tabs: solid white for the page you are on, glass for
  /// the other. A null tap is the selected tab itself.
  Widget _pill(String label, bool selected, VoidCallback? onTap) => Material(
        color: selected
            ? Colors.white
            : Theme.of(context).colorScheme.surface.withValues(alpha: .45),
        borderRadius: BorderRadius.circular(999),
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 11),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                  color: Theme.of(context)
                      .colorScheme
                      .outline
                      .withValues(alpha: .35)),
            ),
            child: Text(label,
                style: TextStyle(
                    fontWeight: FontWeight.w800,
                    color: selected
                        ? Colors.black
                        : Theme.of(context).colorScheme.onSurface)),
          ),
        ),
      );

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
    final built =
        path.startsWith('/') ? 'https://image.tmdb.org/t/p/w154$path' : path;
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
          : CachedImage(posterUrl,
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

    // Poster with its rating on it, like the old tier grid.
    Widget tierPoster(Map m) {
      final r = m['r'];
      return ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Stack(children: [
          _poster(m, 48, 70),
          if (r is num)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Container(
                color: Colors.black.withValues(alpha: .62),
                padding: const EdgeInsets.symmetric(vertical: 1),
                child: Text(m['p'] == true ? '10+' : r.toStringAsFixed(2),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 9,
                        fontWeight: FontWeight.w800)),
              ),
            ),
        ]),
      );
    }

    // Long-press drag (the old video gesture); dropping on a
    // poster reorders inside that tier, on the band appends.
    Widget draggable(Map m, int tier) => DragTarget<Map>(
          onWillAcceptWithDetails: (d) => '${d.data['id']}' != '${m['id']}',
          onAcceptWithDetails: (d) => _posterDrop(d.data, m, tier),
          builder: (_, candidate, __) => LongPressDraggable<Map>(
            data: m,
            feedback: Material(
                color: Colors.transparent, elevation: 8, child: tierPoster(m)),
            childWhenDragging: Opacity(opacity: .3, child: tierPoster(m)),
            child: GestureDetector(
              onTap: () => _openDetail(m),
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  border: candidate.isEmpty
                      ? null
                      : Border.all(color: Colors.white, width: 2),
                ),
                child: tierPoster(m),
              ),
            ),
          ),
        );

    // Coloured band per tier: GOAT gold, S+ pink, S orange,
    // A+ amber, A green… with a solid label block, old style.
    Widget band(String name, Color color, List<Map> items, int tier) =>
        DragTarget<Map>(
          onAcceptWithDetails: (d) => _bandDrop(d.data, tier),
          builder: (_, candidate, __) => Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: color.withValues(alpha: candidate.isEmpty ? .13 : .30),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                    color:
                        color.withValues(alpha: candidate.isEmpty ? .45 : .95),
                    width: candidate.isEmpty ? 1 : 2),
              ),
              child:
                  Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Container(
                  width: 54,
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  decoration: BoxDecoration(
                      color: color, borderRadius: BorderRadius.circular(10)),
                  child: Column(children: [
                    Text(name,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                            color: Colors.black,
                            fontSize: 15,
                            fontWeight: FontWeight.w900)),
                    Text('${items.length}',
                        style: const TextStyle(
                            color: Colors.black87,
                            fontSize: 12,
                            fontWeight: FontWeight.w700)),
                  ]),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: items.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.only(top: 14),
                          child: Text(tr('Drop a poster here'),
                              style: TextStyle(
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant,
                                  fontSize: 12)),
                        )
                      : Wrap(spacing: 6, runSpacing: 6, children: [
                          for (final m in items) draggable(m, tier),
                        ]),
                ),
              ]),
            ),
          ),
        );

    // Builder: eager children built every tier row (and every poster
    // in it) on open, however far below the fold.
    final tierRows = filter == 'wait' ? 0 : _tiers.length;
    final showWaiting = waiting.isNotEmpty || filter == 'wait';
    return ListView.builder(
      addAutomaticKeepAlives: false,
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 24),
      itemCount: tierRows + (showWaiting ? 1 : 0) + 1,
      itemBuilder: (_, i) {
        if (i == 0) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Text(
                tr('Long-press a poster, then drag it to another tier.'),
                style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant)),
          );
        }
        final j = i - 1;
        return j < tierRows
            ? band(_tiers[j].$1, _tiers[j].$3, groups[j], j)
            : band(tr('Wait'), Colors.grey, waiting, -1);
      },
    );
  }

  Widget _statsView(List<Map> list) {
    // By rating, not list position: drag order can put a low
    // rating at #1, and Highest must still mean highest.
    final rated = list.where((m) => m['r'] is num).toList()
      ..sort((a, b) => _score(b).compareTo(_score(a)));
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
            line(
                tr('Rated %'),
                list.isEmpty
                    ? '—'
                    : '${(rated.length * 100 / list.length).round()}%'),
            line(tr('Median'), () {
              if (rated.isEmpty) return '—';
              final rs = [for (final m in rated) (m['r'] as num).toDouble()]
                ..sort();
              final mid = rs.length ~/ 2;
              final med =
                  rs.length.isOdd ? rs[mid] : (rs[mid - 1] + rs[mid]) / 2;
              return med.toStringAsFixed(2);
            }()),
            if (rated.isNotEmpty) ...[
              line(tr('Highest'), '${rated.first['t']} · ${mark(rated.first)}'),
              line(tr('Lowest'), '${rated.last['t']} · ${mark(rated.last)}'),
            ],
            line(tr('Series'), '${list.length - movies}'),
            line(tr('Movie'), '$movies'),
          ]),
        ),
        const SizedBox(height: 14),
        Glass(
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(tr('By tier'),
                  style: const TextStyle(
                      fontSize: 15, fontWeight: FontWeight.w800)),
            ),
            for (var i = 0; i < _tiers.length; i++)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(children: [
                  SizedBox(
                      width: 52,
                      child: Text(_tiers[i].$1,
                          style: TextStyle(
                              color: _tiers[i].$3,
                              fontWeight: FontWeight.w800))),
                  Expanded(
                    child: LinearProgressIndicator(
                        value: counts[i] / biggest,
                        minHeight: 8,
                        color: _tiers[i].$3,
                        backgroundColor: _tiers[i].$3.withValues(alpha: .15)),
                  ),
                  SizedBox(
                      width: 36,
                      child: Text('${counts[i]}', textAlign: TextAlign.end)),
                ]),
              ),
          ]),
        ),
      ],
    );
  }

  Widget _tile(Map m, int rank, {int? dragIndex}) {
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
          SizedBox(
              width: 40,
              child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(r is num ? '#$rank' : '–'))),
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(
              width: 48,
              height: 70,
              child: poster.isEmpty
                  ? _poster(m, 48, 70)
                  : CachedImage(poster,
                      fit: BoxFit.cover,
                      cacheWidth: 154,
                      gaplessPlayback: true,
                      errorBuilder: (_, __, ___) => _poster(m, 48, 70)),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${m['t'] ?? ''}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w700)),
              Text(tr(m['ty'] == 'm' ? 'Movie' : 'Series') +
                  '${va is num && va.isFinite && va > 0 ? ' · TMDB ${va.toStringAsFixed(1)}' : ''}'),
            ]),
          ),
          if (r is num)
            Text(m['p'] == true ? '10+' : r.toStringAsFixed(2),
                style: const TextStyle(fontWeight: FontWeight.w800)),
          if (dragIndex != null)
            ReorderableDragStartListener(
              index: dragIndex,
              child: Padding(
                padding: const EdgeInsets.only(left: 8),
                child: Icon(Icons.drag_handle,
                    size: 20,
                    color: Theme.of(context).colorScheme.onSurfaceVariant),
              ),
            ),
        ]),
      ),
    );
  }
}
