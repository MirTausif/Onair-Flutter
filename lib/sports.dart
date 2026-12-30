import 'dart:async';

import 'package:flutter/material.dart';

import 'bridge.dart' show browse, play;
import 'i18n.dart' show tr;
import 'show.dart' show getJson;
import 'theme.dart' show showGlassMenuSheet;

/// Sports, rebuilt from scratch (Ruposh 2026-12-28): the old
/// "Onair Live Sports" UI is gone. Everything comes live from the
/// DAMITV API via Onair Worker /sports (provider not in app):
/// categories, Trending Today, Live Now, Upcoming Matches,
/// Upcoming Fights, Browse by League, 24/7 Streams. No catalogue.
/// Tapping a live card plays in Onair's own player: a Worker-
/// verified playlist plays directly, otherwise the embed opens
/// hidden (autoPlay) and the browser's stream detection hands
/// the signed playlist it finds to the native player — the
/// website itself is never the player (Ruposh 2026-12-29).
/// Multiple sources get a source picker. Upcoming cards show
/// the start time.
// Worker proxies, provider API not in app. Two Workers carry the
// same /sports route; whichever is deployed answers (2026-12-28:
// onair-ai deploy was pending, so Sports loaded nothing).
const _apis = [
  'https://onair-ai.tausif01729.workers.dev/sports',
  'https://onair-sport-live.tausif01729.workers.dev/sports',
];

String _s(dynamic v) => v == null ? '' : '$v';
int _n(dynamic v) => v is num ? v.toInt() : int.tryParse(_s(v)) ?? 0;

class _Ev {
  _Ev(this.raw, this.category);
  final Map raw;
  final String category;
  String get name => _s(raw['name']);
  String get poster => _s(raw['poster']);
  String get league => _s(raw['league']);
  String get status => _s(raw['status']);
  int get starts => _n(raw['starts_at']);
  int get viewers => _n(raw['viewers']);
  bool get live => status == 'live';
  bool get always => _n(raw['always_live']) == 1;
  List<Map> get sources {
    final out = <Map>[
      for (final x in (raw['sources'] as List? ?? const []))
        if (x is Map &&
            (_s(x['embed']).startsWith('http') ||
                (_s(x['play']) == 'native' &&
                    _s(x['m3u8']).startsWith('http'))))
          x
    ];
    // Native verified first, then HD (Ruposh: best first).
    out.sort((a, b) {
      int rank(Map x) =>
          (_s(x['play']) == 'native' ? 0 : 2) + (_n(x['hd']) == 1 ? 0 : 1);
      return rank(a).compareTo(rank(b));
    });
    return out;
  }
  // Team crests (Worker-proxied like posters): ~50 basketball
  // events ship no poster, site draws a crest card instead.
  String teamName(String side) {
    final t = raw['teams'];
    final m = t is Map ? t[side] : null;
    return m is Map ? _s(m['name']) : '';
  }
  String badge(String side) {
    final t = raw['teams'];
    final m = t is Map ? t[side] : null;
    return m is Map ? _s(m['badge']) : '';
  }
}

const _catLabel = {
  'football': 'Football',
  'cricket': 'Cricket',
  'basketball': 'Basketball',
  'american-football': 'American Football',
  'rugby': 'Rugby',
  'hockey': 'Ice Hockey',
  'fight': 'Combat Sports',
  '24/7-streams': '24/7 Streams',
};

class SportsScreen extends StatefulWidget {
  const SportsScreen({super.key});
  @override
  State<SportsScreen> createState() => _SportsScreenState();
}

class _SportsScreenState extends State<SportsScreen> {
  List<_Ev> _all = const [];
  String _cat = '';
  String _q = '';
  String _league = '';
  bool _loading = true;
  bool _error = false;
  Timer? _poll;
  final _searchCtl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load();
    // API docs: poll every 1-2 minutes.
    _poll = Timer.periodic(const Duration(seconds: 60), (_) => _load(quiet: true));
  }

  @override
  void dispose() {
    _poll?.cancel();
    _searchCtl.dispose();
    super.dispose();
  }

  Future<void> _load({bool quiet = false}) async {
    if (!quiet && mounted) setState(() => _loading = true);
    try {
      var out = <_Ev>[];
      for (final api in _apis) {
        try {
          final j = await getJson(Uri.parse(api));
          final cats = j is Map ? j['streams'] : null;
          if (cats is List) {
            for (final c in cats) {
              if (c is! Map) continue;
              final cat = _s(c['category']);
              for (final x in (c['streams'] as List? ?? const [])) {
                if (x is Map) out.add(_Ev(x, cat));
              }
            }
          }
        } catch (_) {}
        if (out.isNotEmpty) break;
        out = <_Ev>[];
      }
      if (!mounted) return;
      // Auto-sync: a failed/empty poll keeps the last good data
      // (site cache 45s); only first load may show the error.
      if (out.isEmpty && _all.isNotEmpty) return;
      setState(() {
        _all = out;
        _loading = false;
        _error = out.isEmpty;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _all.isEmpty;
      });
    }
  }

  bool _matches(_Ev e, String q) {
    // Search covers match, league, both teams and the sport
    // itself, so "cricket"/"UFC"/a team name all find rows
    // instead of the black blank Ruposh saw (2026-12-29).
    const alias = {'ufc': 'fight', 'mma': 'fight', 'nba': 'basketball', 'soccer': 'football'};
    final hay = '${e.name} ${e.league} ${e.category} '
        '${_catLabel[e.category] ?? ''} ${e.teamName('home')} ${e.teamName('away')}'
        .toLowerCase();
    return hay.contains(q) || (alias[q] != null && e.category == alias[q]);
  }

  List<_Ev> get _pool {
    var pool = _cat.isEmpty ? _all : _all.where((e) => e.category == _cat).toList();
    if (_league.isNotEmpty) {
      final q = _league == 'UFC / MMA' ? 'ufc' : _league.toLowerCase();
      pool = pool.where((e) => _matches(e, q)).toList();
    }
    if (_q.trim().isNotEmpty) {
      final q = _q.trim().toLowerCase();
      pool = pool.where((e) => _matches(e, q)).toList();
    }
    return pool;
  }

  void _open(_Ev e, Map s) {
    // Native only when the Worker verified this playlist just
    // now (play:"native"): unverified DAMITV m3u8 403s in our
    // player (phone-proven), embed page itself loads.
    final m = _s(s['play']) == 'native' ? _s(s['m3u8']) : '';
    if (m.isNotEmpty) {
      play([m], ['${e.name} · ${_s(s['name'])}'], 0,
          referer: 'https://ondemand.st/');
    } else {
      // In-app play (Ruposh 2026-12-29): the DAMITV playlist is
      // handshake-bound (bare m3u8 403; the embed page fetches a
      // ch/hls token and plays m3u8?ct=/tk=&e=), so the embed
      // opens hidden with autoPlay: the browser runs the page,
      // its stream detection catches the signed playlist on the
      // phone's own IP, and Onair's native player plays it.
      // Back returns here if detection finds nothing.
      browse(_s(s['embed']),
          hideBar: true,
          returnToCaller: true,
          autoPlay: true,
          title: '${e.name} · ${_s(s['name'])}');
    }
  }

  void _play(_Ev e) {
    final src = e.sources;
    if (src.isEmpty) return;
    if (src.length == 1) {
      _open(e, src.first);
      return;
    }
    showGlassMenuSheet<void>(
      context: context,
      blur: 3,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(e.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    color: Colors.white, fontWeight: FontWeight.w700)),
          ),
          for (final s in src)
            ListTile(
              leading: const Icon(Icons.play_circle_fill,
                  color: Color(0xFFFF5A1F)),
              title: Text(
                  '${_s(s['name'])}${_n(s['hd']) == 1 ? '  HD' : ''}',
                  style: const TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.pop(ctx);
                _open(e, s);
              },
            ),
          const SizedBox(height: 8),
        ]),
      ),
    );
  }

  String _when(_Ev e) {
    if (e.live) return tr('LIVE');
    final t = DateTime.fromMillisecondsSinceEpoch(e.starts * 1000);
    final now = DateTime.now();
    final diff = t.difference(now);
    final hh = t.hour % 12 == 0 ? 12 : t.hour % 12;
    final mm = t.minute.toString().padLeft(2, '0');
    final ap = t.hour < 12 ? 'AM' : 'PM';
    if (diff.inHours < 24 && t.day == now.day) {
      return '${diff.inHours}H ${diff.inMinutes % 60}M · $hh:$mm $ap';
    }
    const mon = ['JAN','FEB','MAR','APR','MAY','JUN','JUL','AUG','SEP','OCT','NOV','DEC'];
    return '${mon[t.month - 1]} ${t.day} · $hh:$mm $ap';
  }

  // Exact site poster (Worker-proxied; bare ondemand.st/img
  // 403s the app). No poster / load fail -> site-style crest
  // card: teal gradient, both badges, league name.
  Widget _poster(_Ev e) {
    Widget crest() => Container(
          decoration: const BoxDecoration(
              gradient: LinearGradient(colors: [
            Color(0xFF0B3B4F),
            Color(0xFF0E5A4A),
          ])),
          child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                for (final side in const ['home', 'away'])
                  if (e.badge(side).isNotEmpty)
                    Image.network(e.badge(side),
                        width: 64,
                        height: 64,
                        fit: BoxFit.contain,
                        errorBuilder: (_, __, ___) =>
                            const Icon(Icons.shield,
                                color: Colors.white38, size: 48))
                  else
                    const Icon(Icons.shield,
                        color: Colors.white38, size: 48),
              ]),
        );
    if (e.poster.isEmpty) return crest();
    return Image.network(e.poster,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => crest());
  }

  Widget _card(_Ev e, double w) {
    return GestureDetector(
      onTap: () => _play(e),
      child: SizedBox(
        width: w,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: AspectRatio(
              aspectRatio: 16 / 10,
              child: Stack(fit: StackFit.expand, children: [
                _poster(e),
                Positioned(
                  left: 8,
                  top: 8,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                        color: e.live
                            ? const Color(0xFFE50914)
                            : Colors.black54,
                        borderRadius: BorderRadius.circular(6)),
                    child: Text(e.live ? '● LIVE' : _when(e),
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11,
                            fontWeight: FontWeight.w800)),
                  ),
                ),
                if (e.viewers > 0)
                  Positioned(
                    right: 8,
                    top: 8,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                          color: const Color(0xFFFF5A1F),
                          borderRadius: BorderRadius.circular(6)),
                      child: Text('👁 ${e.viewers}',
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 11,
                              fontWeight: FontWeight.w800)),
                    ),
                  ),
                if (e.league.isNotEmpty)
                  Positioned(
                    left: 8,
                    right: 8,
                    bottom: 8,
                    child: Text(e.league.toUpperCase(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.w900,
                            shadows: [Shadow(blurRadius: 6)])),
                  ),
              ]),
            ),
          ),
          const SizedBox(height: 8),
          Text(e.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                  color: Color(0xFFBDBDBD),
                  fontSize: 14,
                  fontWeight: FontWeight.w600)),
        ]),
      ),
    );
  }

  Widget _rail(String title, List<_Ev> items, {String accent = ''}) {
    final ctl = ScrollController();
    if (items.isEmpty) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 22, 16, 12),
        child: Row(children: [
          if (accent.isNotEmpty) ...[
            Text(accent,
                style: const TextStyle(
                    color: Color(0xFFFF5A1F),
                    fontSize: 17,
                    fontWeight: FontWeight.w800)),
            const SizedBox(width: 10),
            Container(width: 3, height: 22, color: const Color(0xFFFF5A1F)),
            const SizedBox(width: 10),
          ] else ...[
            Container(width: 4, height: 24, color: const Color(0xFFFF5A1F)),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: Text(tr(title),
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 22,
                    fontWeight: FontWeight.w800)),
          ),
          _arrow(Icons.chevron_left, () => ctl.animateTo((ctl.offset - 280).clamp(0, ctl.position.maxScrollExtent), duration: const Duration(milliseconds: 300), curve: Curves.easeOut)),
          const SizedBox(width: 8),
          _arrow(Icons.chevron_right, () => ctl.animateTo((ctl.offset + 280).clamp(0, ctl.position.maxScrollExtent), duration: const Duration(milliseconds: 300), curve: Curves.easeOut)),
        ]),
      ),
      SizedBox(
        height: 196,
        child: ListView.separated(
          controller: ctl,
          scrollDirection: Axis.horizontal,
          clipBehavior: Clip.none,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          itemCount: items.length,
          separatorBuilder: (_, __) => const SizedBox(width: 14),
          itemBuilder: (_, i) => _card(items[i], 250),
        ),
      ),
    ]);
  }

  Widget _arrow(IconData icon, VoidCallback tap) => GestureDetector(
        onTap: tap,
        child: Container(
          width: 44, height: 44,
          decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: const Color(0xFF444444))),
          child: Icon(icon, color: Colors.white),
        ),
      );

  Widget _leagues(List<_Ev> pool) {
    final byLeague = <String, List<_Ev>>{};
    for (final e in pool) {
      if (e.league.isNotEmpty) byLeague.putIfAbsent(e.league, () => []).add(e);
    }
    final leagues = byLeague.entries.toList()
      ..sort((a, b) => b.value.length.compareTo(a.value.length));
    if (leagues.isEmpty) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 22, 16, 12),
        child: Row(children: [
          Container(width: 4, height: 24, color: const Color(0xFFFF5A1F)),
          const SizedBox(width: 10),
          Text(tr('Browse by League'),
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 22,
                  fontWeight: FontWeight.w800)),
        ]),
      ),
      SizedBox(
        height: 300,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          clipBehavior: Clip.none,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          itemCount: leagues.length,
          separatorBuilder: (_, __) => const SizedBox(width: 14),
          itemBuilder: (_, i) {
            final l = leagues[i];
            final first = l.value.firstWhere((e) => e.poster.isNotEmpty,
                orElse: () => l.value.first);
            return GestureDetector(
              onTap: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => _LeaguePage(
                      league: l.key, items: l.value, play: _play, when: _when))),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: SizedBox(
                  width: 200,
                  child: Stack(fit: StackFit.expand, children: [
                    _poster(first),
                    const DecoratedBox(
                        decoration: BoxDecoration(
                            gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [Colors.transparent, Colors.black87]))),
                    Positioned(
                      left: 12,
                      right: 12,
                      bottom: 14,
                      child: Text(l.key.toUpperCase(),
                          maxLines: 2,
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 19,
                              fontWeight: FontWeight.w900)),
                    ),
                  ]),
                ),
              ),
            );
          },
        ),
      ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final pool = _pool;
    final live = pool.where((e) => e.live && !e.always).toList()
      ..sort((a, b) => b.viewers.compareTo(a.viewers));
    final trending = [...pool]
      ..sort((a, b) => b.viewers.compareTo(a.viewers));
    final upcoming = pool.where((e) => !e.live).toList()
      ..sort((a, b) => a.starts.compareTo(b.starts));
    final fights = _all.where((e) => e.category == 'fight').toList()
      ..sort((a, b) => a.starts.compareTo(b.starts));
    final always = _all.where((e) => e.always).toList();
    // Categories exactly as the site lists them right now
    // (baseball/tennis/motor appear and vanish upstream).
    final cats = <String>{
      for (final e in _all)
        if (e.category.isNotEmpty) e.category
    }.toList();

    return Scaffold(
      backgroundColor: Colors.black,
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(children: [
          // Search only (Ruposh 2026-12-29: hamburger, DM logo
          // and the DAMITV hero card removed; chips/Trending move up).
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
            child: SizedBox(
              height: 44,
              child: TextField(
                controller: _searchCtl,
                onChanged: (v) => setState(() => _q = v),
                style: const TextStyle(color: Colors.white, fontSize: 14),
                decoration: InputDecoration(
                  hintText: tr('Search'),
                  hintStyle: const TextStyle(color: Colors.white54),
                  prefixIcon: const Icon(Icons.search, color: Colors.white70, size: 20),
                  suffixIcon: _q.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.close, color: Colors.white70, size: 20),
                          onPressed: () => setState(() {
                            _q = '';
                            _searchCtl.clear();
                          }),
                        ),
                  filled: true, fillColor: const Color(0xFF161616),
                  contentPadding: EdgeInsets.zero,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(22), borderSide: const BorderSide(color: Color(0xFF333333))),
                ),
              ),
            ),
          ),
          SizedBox(
            height: 34,
            child: ListView(
              scrollDirection: Axis.horizontal,
              clipBehavior: Clip.none,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              children: [
                _chip(tr('All'), _cat.isEmpty, () => setState(() => _cat = '')),
                for (final c in cats)
                  _chip(
                      tr(_catLabel[c] ??
                          c
                              .split('-')
                              .map((w) => w.isEmpty
                                  ? w
                                  : '${w[0].toUpperCase()}${w.substring(1)}')
                              .join(' ')),
                      _cat == c,
                      () => setState(() => _cat = c)),
              ],
            ),
          ),
          if (_loading)
            const Padding(
              padding: EdgeInsets.only(top: 80),
              child: Center(
                  child: CircularProgressIndicator(color: Color(0xFFFF5A1F))),
            )
          else if (_error)
            Padding(
              padding: const EdgeInsets.only(top: 80),
              child: Center(
                child: Column(children: [
                  Text(tr('Sports could not load. Check internet.'),
                      style: const TextStyle(color: Colors.white70)),
                  const SizedBox(height: 12),
                  FilledButton(
                      onPressed: _load, child: Text(tr('Retry'))),
                ]),
              ),
            )
          else if (_q.trim().isNotEmpty) ...[
            // Search results (Ruposh 2026-12-29): live rows right
            // under the bar, never a black blank. No match says
            // so and offers popular live rows instead.
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 18, 16, 8),
              child: Text(
                  pool.isEmpty
                      ? tr('No matches found')
                      : '${tr('Results')} · ${pool.length}',
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 20,
                      fontWeight: FontWeight.w800)),
            ),
            if (pool.isEmpty) ...[
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(
                    tr('Try a team, league or sport name.'),
                    style: const TextStyle(color: Colors.white54)),
              ),
              _rail('Popular Now',
                  ([..._all]..sort((a, b) => b.viewers.compareTo(a.viewers)))
                      .take(12)
                      .toList()),
            ] else
              for (final e in ([...pool]
                    ..sort((a, b) {
                      if (a.live != b.live) return a.live ? -1 : 1;
                      return b.viewers.compareTo(a.viewers);
                    }))
                  .take(60))
                ListTile(
                  leading: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: SizedBox(
                          width: 64, height: 44, child: _poster(e))),
                  title: Text(e.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white)),
                  subtitle: Text(
                      '${e.league.isEmpty ? (_catLabel[e.category] ?? e.category) : e.league} · ${_when(e)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white54)),
                  trailing: const Icon(Icons.play_circle_fill,
                      color: Color(0xFFFF5A1F)),
                  onTap: () => _play(e),
                ),
          ] else ...[
            // League chip row, small gap under the category row
            // (Ruposh 2026-12-29: rows were stuck together).
            const SizedBox(height: 8),
            SizedBox(height: 34, child: ListView(scrollDirection: Axis.horizontal, padding: const EdgeInsets.symmetric(horizontal: 16), children: [
              for (final l in const ['Premier League','La Liga','NFL','UFC / MMA','NBA','Motorsports'])
                _chip(l, _league == l, () => setState(() => _league = _league == l ? '' : l)),
            ])),
            _rail('Trending Today', trending.take(20).toList(),
                accent: tr('Popular')),
            _rail('Live Now', live, accent: 'LIVE'),
            _rail('Upcoming Matches', upcoming.take(30).toList()),
            if (_cat.isEmpty || _cat == 'fight')
              _rail('Upcoming Fights', fights),
            _leagues(pool),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 22, 16, 0),
              child: GestureDetector(
                onTap: live.isEmpty ? null : () => _play(live.first),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: Container(
                    padding: const EdgeInsets.all(18),
                    decoration: const BoxDecoration(gradient: LinearGradient(colors: [Color(0xFF0B4F6C), Color(0xFF123)])),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(color: const Color(0xFFFF5A1F), borderRadius: BorderRadius.circular(6)),
                        child: Text(tr('HIGHLIGHTS'), style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w900, letterSpacing: 1)),
                      ),
                      const SizedBox(height: 10),
                      Text(tr('Catch Up on the Action'), style: const TextStyle(color: Colors.white, fontSize: 24, fontWeight: FontWeight.w900)),
                      const SizedBox(height: 4),
                      Text(tr('Watch the best moments from recent matches across all leagues.'), style: const TextStyle(color: Colors.white70, fontSize: 13)),
                    ]),
                  ),
                ),
              ),
            ),
            if (_cat.isEmpty || _cat == '24/7-streams')
              _rail('24/7 Streams', always),
            _rail('Popular Channels', always),
            // Schedule: today + tomorrow kick-off order.
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 22, 16, 12),
              child: Row(children: [
                Container(width: 4, height: 24, color: const Color(0xFFFF5A1F)),
                const SizedBox(width: 10),
                Text(tr("Today's Live Sports Schedule"), style: const TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.w800)),
              ]),
            ),
            for (final e in upcoming.take(30))
              ListTile(
                leading: (e.poster.isEmpty && e.badge('home').isEmpty) ? const Icon(Icons.sports, color: Colors.white54) : ClipRRect(borderRadius: BorderRadius.circular(8), child: Image.network(e.poster.isEmpty ? e.badge('home') : e.poster, width: 64, height: 44, fit: BoxFit.cover, errorBuilder: (_, __, ___) => const SizedBox(width: 64, child: Icon(Icons.sports, color: Colors.white54)))),
                title: Text(e.name, style: const TextStyle(color: Colors.white)),
                subtitle: Text('${e.league} · ${_when(e)}', style: const TextStyle(color: Colors.white54)),
                trailing: const Icon(Icons.play_circle_fill, color: Color(0xFFFF5A1F)),
                onTap: () => _play(e),
              ),
          ],
          const SizedBox(height: 110),
        ]),
      ),
    );
  }

  Widget _chip(String label, bool sel, VoidCallback tap) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: GestureDetector(
        onTap: tap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
          decoration: BoxDecoration(
              color: sel ? const Color(0xFFFF5A1F) : const Color(0xFF161616),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                  color: sel ? const Color(0xFFFF5A1F) : const Color(0xFF333333))),
          child: Text(label.toUpperCase(),
              style: TextStyle(
                  color: sel ? Colors.white : const Color(0xFFDDDDDD),
                  fontSize: 12,
                  fontWeight: FontWeight.w800)),
        ),
      ),
    );
  }
}

class _LeaguePage extends StatelessWidget {
  const _LeaguePage(
      {required this.league,
      required this.items,
      required this.play,
      required this.when});
  final String league;
  final List<_Ev> items;
  final void Function(_Ev) play;
  final String Function(_Ev) when;

  @override
  Widget build(BuildContext context) {
    final sorted = [...items]..sort((a, b) => a.starts.compareTo(b.starts));
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
          automaticallyImplyLeading: false,
          backgroundColor: Colors.black,
          foregroundColor: Colors.white,
          title: Text(league)),
      body: ListView.builder(
        padding: const EdgeInsets.all(16),
        itemCount: sorted.length,
        itemBuilder: (_, i) {
          final e = sorted[i];
          return Card(
            color: const Color(0xFF161616),
            child: ListTile(
              leading: (e.poster.isEmpty && e.badge('home').isEmpty)
                  ? const Icon(Icons.sports, color: Colors.white54)
                  : ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Image.network(
                          e.poster.isEmpty ? e.badge('home') : e.poster,
                          width: 64,
                          height: 44,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => const SizedBox(
                              width: 64,
                              child: Icon(Icons.sports,
                                  color: Colors.white54)))),
              title: Text(e.name, style: const TextStyle(color: Colors.white)),
              subtitle: Text(e.live ? '● LIVE' : when(e),
                  style: TextStyle(
                      color: e.live
                          ? const Color(0xFFE50914)
                          : Colors.white54)),
              trailing: const Icon(Icons.play_circle_fill,
                  color: Color(0xFFFF5A1F)),
              onTap: () => play(e),
            ),
          );
        },
      ),
    );
  }
}
