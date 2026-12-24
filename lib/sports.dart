import 'dart:convert';
import 'net_image.dart';
import 'package:flutter/material.dart';
import 'bridge.dart';
import 'show.dart' show getJson;
import 'theme.dart';
import 'i18n.dart' show tr;

/// Sports. Screenshot 25: "Onair Live Sports", LIVE Football hero card
/// with Watch Live, chips All TV / Football, filters All/Live/Today/Saved,
/// Live Now cards.
///
/// Matches come from the Onair Sport Worker (`/sport/joined?d=YYYY-MM-DD`:
/// ESPN + TheSportsDB events joined to StreamEast page links), falling
/// back to ESPN scoreboards directly. A link that is already a stream
/// (.m3u8/.mp4) plays in the native player; a match page link opens in
/// the in-app browser resolver. 24/7 channels: Worker `/sport/channels`.
const _worker = 'https://onair-sport-live.tausif01729.workers.dev';

const _leagues = {
  'eng.1': 'Premier League',
  'esp.1': 'La Liga',
  'ita.1': 'Serie A',
  'ger.1': 'Bundesliga',
  'fra.1': 'Ligue 1',
  'uefa.champions': 'Champions League',
};

String _s(dynamic v) => v == null ? '' : '$v';

class _Match {
  _Match(this.id, this.home, this.away, this.league, this.kickoff,
      this.status, this.scoreText, this.links);
  final String id, home, away, league, status, scoreText;
  final int kickoff; // ms epoch, 0 = unknown
  final List<Map> links; // {n, u, q, site}
  bool get live => status == 'in' || status == 'live';
}

class SportsScreen extends StatefulWidget {
  const SportsScreen({super.key});
  @override
  State<SportsScreen> createState() => _SportsScreenState();
}

class _SportsScreenState extends State<SportsScreen> {
  String mode = 'Football'; // Football | All TV
  String filter = 'All'; // All | Live | Today | Saved
  int day = 0; // -1 yesterday, 0 today, 1 tomorrow
  List<_Match> matches = [];
  List<Map> tvChannels = [];
  Set<String> saved = {};
  bool loading = true, failed = false, tvFailed = false;
  String source = '';

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    try {
      saved = Set<String>.from(
          jsonDecode(await getPref('sportSaved') ?? '[]'));
    } catch (_) {}
    await _load();
  }

  String _ymd(DateTime d, {bool dash = false}) {
    final m = '${d.month}'.padLeft(2, '0');
    final dd = '${d.day}'.padLeft(2, '0');
    return dash ? '${d.year}-$m-$dd' : '${d.year}$m$dd';
  }

  int _loadGen = 0;

  Future<void> _load() async {
    if (!mounted) return;
    // Day/filter taps race: only the newest load may publish, or a
    // slow Yesterday response overwrites Tomorrow's matches.
    final gen = ++_loadGen;
    setState(() {
      loading = true;
      failed = false;
    });
    final date = DateTime.now().add(Duration(days: day));
    var list = <_Match>[];
    var src = '';
    // 1) Worker joined feed (matches + watch links).
    try {
      final j = await getJson(
          Uri.parse('$_worker/sport/joined?d=${_ymd(date, dash: true)}'));
      final ms = j is Map ? j['matches'] : null;
      if (ms is List) {
        list = [
          for (final m in ms)
            if (m is Map)
              _Match(
                _s(m['id']).isEmpty
                    ? '${m['home']}-${m['away']}-${m['kickoff']}'
                    : _s(m['id']),
                _s(m['home']),
                _s(m['away']),
                _s(m['league_name']).isEmpty
                    ? _s(m['league'])
                    : _s(m['league_name']),
                m['kickoff'] is num ? (m['kickoff'] as num).toInt() : 0,
                _s(m['status']),
                _s(m['score_text']),
                [
                  for (final l in (m['links'] is List ? m['links'] : []))
                    if (l is Map) l
                ],
              )
        ];
        src = 'Onair Sport Worker';
      }
    } catch (_) {}
    // 2) ESPN fallback (scores/fixtures, no watch links).
    if (list.isEmpty) {
      var errors = 0;
      final all = await Future.wait(_leagues.entries.map((l) async {
        try {
          final j = await getJson(Uri.https('site.api.espn.com',
              '/apis/site/v2/sports/soccer/${l.key}/scoreboard',
              {'dates': _ymd(date)}));
          return (l.value, j['events'] as List);
        } catch (_) {
          errors++;
          return (l.value, const []);
        }
      }));
      for (final (league, events) in all) {
        for (final e in events) {
          if (e is! Map) continue;
          try {
            final comp = (e['competitions'] as List).first as Map;
            Map side(String s) => (comp['competitors'] as List)
                .firstWhere((c) => c['homeAway'] == s) as Map;
            final home = side('home'), away = side('away');
            final state = _s(e['status']?['type']?['state']);
            list.add(_Match(
              _s(e['id']),
              _s(home['team']?['displayName']),
              _s(away['team']?['displayName']),
              league,
              DateTime.tryParse(_s(e['date']))
                      ?.millisecondsSinceEpoch ??
                  0,
              state,
              state == 'pre'
                  ? ''
                  : '${home['score']} - ${away['score']} · ${_s(e['status']?['type']?['shortDetail'])}',
              const [],
            ));
          } catch (_) {}
        }
      }
      if (list.isNotEmpty) src = 'ESPN';
      if (errors == _leagues.length && list.isEmpty) {
        if (mounted && gen == _loadGen) {
          setState(() {
            loading = false;
            failed = true;
          });
        }
        return;
      }
    }
    list.sort((a, b) {
      if (a.live != b.live) return a.live ? -1 : 1;
      return a.kickoff.compareTo(b.kickoff);
    });
    if (!mounted || gen != _loadGen) return;
    setState(() {
      matches = list;
      source = src;
      loading = false;
    });
    _loadTv();
  }

  Future<void> _loadTv() async {
    if (tvChannels.isNotEmpty) return;
    try {
      final j = await getJson(Uri.parse('$_worker/sport/channels'));
      final list = j is Map ? j['channels'] : null;
      if (list is List && mounted) {
        setState(() {
          tvChannels = [for (final c in list) if (c is Map) c];
          tvFailed = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => tvFailed = true);
    }
  }

  Future<void> _toggleSaved(_Match m) async {
    setState(() {
      if (!saved.remove(m.id)) saved.add(m.id);
    });
    await setPref('sportSaved', jsonEncode(saved.toList()));
  }

  bool _isStream(String url) =>
      url.contains('.m3u8') || url.contains('.mp4') || url.contains('.ts?');

  /// Play resolver: direct stream -> native player; match page -> browser.
  Future<void> _watch(_Match m) async {
    if (m.links.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(tr('No watch link for this match yet'))));
      return;
    }
    if (m.links.length == 1) {
      await _openLink(m, m.links.first);
      return;
    }
    final picked = await showModalBottomSheet<Map>(
      context: context,
      builder: (sheet) => ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.all(14),
        children: [
          Text(tr('Watch Live — choose a source'),
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
          for (final l in m.links)
            ListTile(
              leading: Icon(_isStream(_s(l['u']))
                  ? Icons.play_circle_fill
                  : Icons.open_in_browser),
              title: Text(_s(l['n']).isEmpty ? _s(l['site']) : _s(l['n'])),
              subtitle: Text(_s(l['q'])),
              onTap: () => Navigator.pop(sheet, l),
            ),
        ],
      ),
    );
    // The sheet row already shows a browser icon for non-streams:
    // picking it is the explicit browser choice.
    if (picked != null && mounted) {
      await _openLink(m, picked, explicitBrowser: true);
    }
  }

  Future<void> _openLink(_Match m, Map l,
      {bool explicitBrowser = false}) async {
    final url = _s(l['u']);
    if (!url.startsWith('http')) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(tr('No watch link for this match yet'))));
      }
      return;
    }
    if (_isStream(url)) {
      await play([url], ['${m.home} vs ${m.away}'], 0);
    } else if (explicitBrowser) {
      await browse(url);
    } else if (mounted) {
      // Match tap must not silently land in the browser.
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(tr('No direct stream, only a watch page')),
        action: SnackBarAction(
          label: tr('Open in browser'),
          onPressed: () => browse(url),
        ),
      ));
    }
  }

  String _timeText(_Match m) {
    if (m.live) return 'LIVE';
    if (m.status == 'post' || m.status == 'ft') return 'Full time';
    if (m.kickoff <= 0) return '';
    final t = DateTime.fromMillisecondsSinceEpoch(m.kickoff).toLocal();
    return TimeOfDay.fromDateTime(t).format(context);
  }

  Widget _matchCard(_Match m, {bool hero = false}) => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Glass(
          radius: 22,
          padding: const EdgeInsets.all(14),
          onTap: () => _watch(m),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              if (m.live)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                      color: Colors.red,
                      borderRadius: BorderRadius.circular(6)),
                  child: const Text('LIVE',
                      style: TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.w800)),
                ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                    'Football${m.league.isEmpty ? '' : ' · ${m.league}'}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12)),
              ),
              IconButton(
                tooltip: 'Save',
                icon: Icon(saved.contains(m.id)
                    ? Icons.bookmark
                    : Icons.bookmark_border),
                onPressed: () => _toggleSaved(m),
              ),
            ]),
            Text('${m.home}  ${m.scoreText.isEmpty ? 'vs' : m.scoreText}  ${m.away}',
                style: TextStyle(
                    fontSize: hero ? 20 : 16, fontWeight: FontWeight.w800)),
            const SizedBox(height: 4),
            Text(
                '${_timeText(m)}'
                '${m.links.isEmpty ? '' : ' · ${m.links.length} watch link'}',
                style: const TextStyle(fontSize: 12)),
            if (hero || m.live) ...[
              const SizedBox(height: 10),
              FilledButton.icon(
                onPressed: () => _watch(m),
                icon: const Icon(Icons.play_arrow),
                label: const Text('Watch Live'),
              ),
            ],
          ]),
        ),
      );

  List<_Match> get _shown {
    switch (filter) {
      case 'Live':
        return [for (final m in matches) if (m.live) m];
      case 'Saved':
        return [for (final m in matches) if (saved.contains(m.id)) m];
      default:
        return matches;
    }
  }

  Widget _footballBody() {
    if (loading) return const Center(child: CircularProgressIndicator());
    if (failed) {
      return Center(
          child: TextButton(
              onPressed: _load,
              child: Text(tr('Could not load. Try again'))));
    }
    final shown = _shown;
    final live = [for (final m in shown) if (m.live) m];
    final rest = [for (final m in shown) if (!m.live) m];
    // Item 0 = hero (first live match) / empty note, then lazy cards.
    final items = <Widget Function()>[
      () => live.isNotEmpty
          ? _matchCard(live.first, hero: true)
          : Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(shown.isEmpty
                  ? tr('No matches on this day.')
                  : tr('No live match right now — today matches are below')),
            ),
      if (live.length > 1)
        () => const Padding(
              padding: EdgeInsets.only(bottom: 8),
              child: Text('Live Now',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
            ),
      for (final m in live.skip(1)) () => _matchCard(m),
      if (rest.isNotEmpty)
        () => Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                  filter == 'Saved' ? 'Saved' : 'Matches',
                  style: const TextStyle(
                      fontSize: 17, fontWeight: FontWeight.w800)),
            ),
      for (final m in rest) () => _matchCard(m),
    ];
    return ListView.builder(
      addAutomaticKeepAlives: false,
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
      itemCount: items.length,
      itemBuilder: (_, i) => items[i](),
    );
  }

  Widget _tvBody() {
    if (tvFailed && tvChannels.isEmpty) {
      return Center(
          child: TextButton(
              onPressed: () {
                tvChannels = [];
                _loadTv();
              },
              child: Text(tr('Could not load Sports TV. Try again'))));
    }
    if (tvChannels.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    return ListView.builder(
      addAutomaticKeepAlives: false,
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
      itemCount: tvChannels.length,
      itemBuilder: (_, i) {
        final c = tvChannels[i];
        final url = _s(c['u']).isEmpty ? _s(c['url']) : _s(c['u']);
        final name = _s(c['n']).isEmpty ? _s(c['name']) : _s(c['n']);
        final logo = _s(c['l']).isEmpty ? _s(c['logo']) : _s(c['l']);
        return ListTile(
          leading: logo.startsWith('http')
              ? CachedImage(logo,
                  width: 44,
                  height: 44,
                  cacheWidth: 140,
                  errorBuilder: (_, __, ___) => const Icon(Icons.live_tv))
              : const Icon(Icons.live_tv),
          title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(_s(c['g']).isEmpty ? 'Sports TV' : _s(c['g'])),
          trailing: const Icon(Icons.play_arrow),
          onTap: () async {
            if (!url.startsWith('http')) return;
            if (_isStream(url)) {
              await play([url], [name], 0);
            } else if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                content: Text(tr('No direct stream, only a watch page')),
                action: SnackBarAction(
                  label: tr('Open in browser'),
                  onPressed: () => browse(url),
                ),
              ));
            }
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: EdgeInsets.fromLTRB(14, pad.top + 12, 14, 0),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Onair Live Sports',
              style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
          if (source.isNotEmpty)
            Text(source, style: const TextStyle(fontSize: 11)),
          const SizedBox(height: 8),
          Wrap(spacing: 8, children: [
            for (final t in const ['All TV', 'Football'])
              ChoiceChip(
                label: Text(t),
                selected: mode == t,
                onSelected: (_) {
                  setState(() => mode = t);
                  if (t == 'All TV') _loadTv();
                },
              ),
          ]),
          const SizedBox(height: 6),
          Wrap(spacing: 8, children: [
            for (final f in const ['All', 'Live', 'Today', 'Saved'])
              ChoiceChip(
                label: Text(f),
                selected: filter == f,
                onSelected: (_) => setState(() {
                  filter = f;
                  if (f == 'Today' && day != 0) {
                    day = 0;
                    _load();
                  }
                }),
              ),
            for (final d in const {-1: 'Yesterday', 1: 'Tomorrow'}.entries)
              ChoiceChip(
                label: Text(d.value),
                selected: day == d.key,
                onSelected: (_) {
                  setState(() => day = d.key);
                  _load();
                },
              ),
          ]),
          const SizedBox(height: 10),
        ]),
      ),
      Expanded(
        child: RefreshIndicator(
          onRefresh: _load,
          child: mode == 'All TV' ? _tvBody() : _footballBody(),
        ),
      ),
    ]);
  }
}
