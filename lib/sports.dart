import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show StandardMessageCodec;

import 'bridge.dart' show browse, keepScreenOn, play;
import 'i18n.dart' show tr;
import 'show.dart' show getJson;
import 'voice_input.dart';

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
  bool _loadBusy = false;
  bool _error = false;
  Timer? _poll;
  final _searchCtl = TextEditingController();
  // Infinite scroll (2026-12-31): vertical lists reveal the
  // next batch of the already-loaded pool at the bottom instead
  // of stopping at a fixed cap. Reset when filters change.
  int _shownSearch = 60, _shownSchedule = 30;
  String _shownKey = '';

  @override
  void initState() {
    super.initState();
    _load();
    // API docs: poll every 1-2 minutes.
    // Visible-only (lag fix 2026-12-30): IndexedStack keeps this
    // tab alive, so the poll kept hitting the API every minute
    // while the user was on another tab / a pushed route.
    _poll = Timer.periodic(const Duration(seconds: 60), (_) {
      if (!mounted || !TickerMode.of(context)) return;
      if (ModalRoute.of(context)?.isCurrent != true) return;
      _load(quiet: true);
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    _searchCtl.dispose();
    super.dispose();
  }

  Future<void> _load({bool quiet = false}) async {
    if (_loadBusy) return; // polls never stack on a slow API
    _loadBusy = true;
    try {
      await _loadInner(quiet: quiet);
    } finally {
      _loadBusy = false;
    }
  }

  Future<void> _loadInner({bool quiet = false}) async {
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
      // Referer = this source's own embed page when known: the
      // bare site root 403'd signed playlists in the main
      // player (phone 2026-12-30); the embed page is the page
      // the playlist was issued for.
      final ref = _s(s['embed']).startsWith('http')
          ? _s(s['embed'])
          : 'https://ondemand.st/';
      play([m], ['${e.name} · ${_s(s['name'])}'], 0, referer: ref);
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

  // Match click opens the Sports-only mini page (Ruposh
  // 2026-12-30, inspiration screenshot): video on top, channel
  // chips under it, match list below, fullscreen from there.
  // Never straight into the main player any more.
  void _play(_Ev e) {
    if (e.sources.isEmpty && !e.live) {
      // Upcoming with no source yet still opens the page: it
      // shows the start time and the match list, no fake play.
    }
    final others = [..._all]..sort((a, b) {
        if (a.live != b.live) return a.live ? -1 : 1;
        if (a.live) return b.viewers.compareTo(a.viewers);
        return a.starts.compareTo(b.starts);
      });
    Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => _SportsMiniPage(
              event: e,
              matches: others,
              open: _open,
              poster: _poster,
              when: _when,
            )));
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
                    Image.network(e.badge(side), cacheWidth: 120,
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
    return Image.network(e.poster, cacheWidth: 360,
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
    final shownKey = '$_q|$_cat|$_league';
    if (shownKey != _shownKey) {
      _shownKey = shownKey;
      _shownSearch = 60;
      _shownSchedule = 30;
    }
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
        child: NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n.metrics.axis == Axis.vertical &&
                n.metrics.pixels >=
                    n.metrics.maxScrollExtent - 900) {
              // Reveal next batch of whichever vertical list is
              // showing; setState only when something can grow.
              if (_q.trim().isNotEmpty) {
                if (_shownSearch < pool.length) {
                  setState(() => _shownSearch += 60);
                }
              } else if (_shownSchedule < upcoming.length) {
                setState(() => _shownSchedule += 30);
              }
            }
            return false;
          },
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
                  suffixIcon: Row(mainAxisSize: MainAxisSize.min, children: [
                    VoiceMicButton(
                        controller: _searchCtl,
                        mode: VoiceMode.search,
                        size: 34,
                        iconSize: 19,
                        onSearch: (v) => setState(() => _q = v)),
                    if (_q.isNotEmpty)
                      IconButton(
                          icon: const Icon(Icons.close, color: Colors.white70, size: 20),
                          onPressed: () => setState(() {
                            _q = '';
                            _searchCtl.clear();
                          }),
                        ),
                  ]),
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
                  ([..._all]
                    ..sort((a, b) => b.viewers.compareTo(a.viewers)))),
            ] else
              for (final e in ([...pool]
                    ..sort((a, b) {
                      if (a.live != b.live) return a.live ? -1 : 1;
                      return b.viewers.compareTo(a.viewers);
                    }))
                  .take(_shownSearch))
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
            _rail('Trending Today', trending,
                accent: tr('Popular')),
            _rail('Live Now', live, accent: 'LIVE'),
            _rail('Upcoming Matches', upcoming),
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
            for (final e in upcoming.take(_shownSchedule))
              ListTile(
                leading: (e.poster.isEmpty && e.badge('home').isEmpty) ? const Icon(Icons.sports, color: Colors.white54) : ClipRRect(borderRadius: BorderRadius.circular(8), child: Image.network(e.poster.isEmpty ? e.badge('home') : e.poster, cacheWidth: 160, width: 64, height: 44, fit: BoxFit.cover, errorBuilder: (_, __, ___) => const SizedBox(width: 64, child: Icon(Icons.sports, color: Colors.white54)))),
                title: Text(e.name, style: const TextStyle(color: Colors.white)),
                subtitle: Text('${e.league} · ${_when(e)}', style: const TextStyle(color: Colors.white54)),
                trailing: const Icon(Icons.play_circle_fill, color: Color(0xFFFF5A1F)),
                onTap: () => _play(e),
              ),
          ],
          // Clearance so the last headings/cards never rest
          // behind the floating nav bar (Upcoming Fights
          // heading was hidden under it, phone 2026-12-30).
          const SizedBox(height: 190),
          ]),
        ),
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

/// Sports-only mini page (Ruposh 2026-12-30): video on top,
/// channel chips under it, match list below — Onair style
/// (black, orange accent), fullscreen from the video area.
/// A Worker-verified native playlist plays inline here; an
/// embed-only source (all of them on 2026-12-30) shows the
/// match poster with Play — tapping runs the existing hidden
/// embed detection, which hands the signed playlist to Onair's
/// main player in-app (never the website as player). Upcoming
/// matches show their start time, never a fake play button.
class _SportsMiniPage extends StatefulWidget {
  const _SportsMiniPage({
    required this.event,
    required this.matches,
    required this.open,
    required this.poster,
    required this.when,
  });
  final _Ev event;
  final List<_Ev> matches;
  final void Function(_Ev, Map) open;
  final Widget Function(_Ev) poster;
  final String Function(_Ev) when;
  @override
  State<_SportsMiniPage> createState() => _SportsMiniPageState();
}

class _SportsMiniPageState extends State<_SportsMiniPage> {
  late _Ev _e;
  int _src = 0;
  int _nonce = 0;
  int _shown = 40;
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _e = widget.event;
    keepScreenOn(true);
  }

  @override
  void dispose() {
    keepScreenOn(false);
    _scroll.dispose();
    super.dispose();
  }

  Map? get _source {
    final src = _e.sources;
    if (src.isEmpty) return null;
    return src[_src.clamp(0, src.length - 1)];
  }

  String get _nativeUrl {
    final s = _source;
    if (s == null || !_e.live) return '';
    return _s(s['play']) == 'native' ? _s(s['m3u8']) : '';
  }

  void _pick(_Ev e) {
    setState(() {
      _e = e;
      _src = 0;
      _nonce++;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _fullscreen() {
    final s = _source;
    if (s == null || !_e.live) return;
    widget.open(_e, s);
  }

  Widget _badge(String side, double size) {
    final b = _e.badge(side);
    if (b.isEmpty) {
      return Icon(Icons.shield, color: Colors.white38, size: size);
    }
    return Image.network(b,
        width: size,
        height: size,
        fit: BoxFit.contain,
        errorBuilder: (_, __, ___) =>
            Icon(Icons.shield, color: Colors.white38, size: size));
  }

  Widget _videoArea() {
    final native = _nativeUrl;
    return AspectRatio(
      aspectRatio: 16 / 9,
      child: ColoredBox(
        color: Colors.black,
        child: Stack(fit: StackFit.expand, children: [
          if (native.isNotEmpty)
            AndroidView(
              key: ValueKey('sports-$native-$_nonce'),
              viewType: 'onair/inline',
              creationParams: <String, dynamic>{
                'url': native,
                'referer': _s(_source?['embed']).startsWith('http')
                    ? _s(_source?['embed'])
                    : 'https://ondemand.st/',
                'muted': false,
                'loop': false,
                'shared': true,
              },
              creationParamsCodec: const StandardMessageCodec(),
            )
          else ...[
            widget.poster(_e),
            const DecoratedBox(
                decoration: BoxDecoration(color: Colors.black38)),
            Center(
              child: _e.live && _source != null
                  ? GestureDetector(
                      onTap: _fullscreen,
                      child: Container(
                        width: 72,
                        height: 72,
                        decoration: const BoxDecoration(
                            color: Color(0xFFFF5A1F),
                            shape: BoxShape.circle),
                        child: const Icon(Icons.play_arrow,
                            color: Colors.white, size: 42),
                      ),
                    )
                  : Column(mainAxisSize: MainAxisSize.min, children: [
                      const Icon(Icons.schedule,
                          color: Colors.white70, size: 40),
                      const SizedBox(height: 8),
                      Text(widget.when(_e),
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 18,
                              fontWeight: FontWeight.w800)),
                    ]),
            ),
          ],
          if (_e.live)
            Positioned(
              left: 12,
              top: 12,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                    color: const Color(0xFFE50914),
                    borderRadius: BorderRadius.circular(6)),
                child: const Text('● LIVE',
                    style: TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        fontWeight: FontWeight.w800)),
              ),
            ),
          if (_e.live && _source != null)
            Positioned(
              right: 8,
              bottom: 8,
              child: IconButton(
                onPressed: _fullscreen,
                icon: const Icon(Icons.fullscreen,
                    color: Colors.white, size: 28),
              ),
            ),
        ]),
      ),
    );
  }

  Widget _chips() {
    final src = _e.sources;
    return SizedBox(
      height: 48,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        children: [
          // Refresh: rebuild the inline player / re-arm the
          // selected channel (screenshot's round arrow).
          GestureDetector(
            onTap: () => setState(() => _nonce++),
            child: Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: const Color(0xFF444444))),
              child: const Icon(Icons.refresh, color: Colors.white),
            ),
          ),
          const SizedBox(width: 10),
          for (var i = 0; i < src.length; i++)
            Padding(
              padding: const EdgeInsets.only(right: 10),
              child: GestureDetector(
                onTap: () => setState(() {
                  _src = i;
                  _nonce++;
                }),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 16, vertical: 12),
                  decoration: BoxDecoration(
                      color: const Color(0xFF161616),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                          color: i == _src
                              ? const Color(0xFFFF5A1F)
                              : const Color(0xFF333333),
                          width: i == _src ? 2 : 1)),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    if (i == _src) ...[
                      const Icon(Icons.check,
                          color: Color(0xFFFF5A1F), size: 18),
                      const SizedBox(width: 6),
                    ],
                    Text(
                        '${_s(src[i]['name'])}${_n(src[i]['hd']) == 1 ? '  HD' : ''}',
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                            fontWeight: FontWeight.w700)),
                  ]),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _matchCard(_Ev e) {
    final home = e.teamName('home');
    final away = e.teamName('away');
    return GestureDetector(
      onTap: () => _pick(e),
      child: Container(
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
            color: const Color(0xFF10141C),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0xFF26303F))),
        child: Column(children: [
          Text(
              '${_catLabel[e.category] ?? e.category}${e.league.isEmpty ? '' : '  ||  ${e.league}'}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.w800)),
          const SizedBox(height: 12),
          Row(children: [
            Expanded(
              child: Column(children: [
                _miniBadge(e, 'home'),
                const SizedBox(height: 6),
                Text(home.isEmpty ? e.name : home,
                    maxLines: 2,
                    textAlign: TextAlign.center,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white)),
              ]),
            ),
            Column(children: [
              Text(e.live ? '● LIVE' : widget.when(e),
                  style: TextStyle(
                      color: e.live
                          ? const Color(0xFFE50914)
                          : Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w800)),
              if (e.viewers > 0)
                Text('👁 ${e.viewers}',
                    style: const TextStyle(color: Colors.white54)),
            ]),
            Expanded(
              child: Column(children: [
                _miniBadge(e, 'away'),
                const SizedBox(height: 6),
                Text(away.isEmpty ? '' : away,
                    maxLines: 2,
                    textAlign: TextAlign.center,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white)),
              ]),
            ),
          ]),
        ]),
      ),
    );
  }

  Widget _miniBadge(_Ev e, String side) {
    final b = e.badge(side);
    if (b.isEmpty) {
      return const Icon(Icons.shield, color: Colors.white38, size: 52);
    }
    return Image.network(b,
        width: 52,
        height: 52,
        fit: BoxFit.contain,
        errorBuilder: (_, __, ___) =>
            const Icon(Icons.shield, color: Colors.white38, size: 52));
  }

  @override
  Widget build(BuildContext context) {
    final all = [
      for (final e in widget.matches)
        if (!identical(e, _e)) e
    ];
    final others = all.take(_shown).toList();
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n.metrics.axis == Axis.vertical &&
                n.metrics.pixels >=
                    n.metrics.maxScrollExtent - 900 &&
                _shown < all.length) {
              setState(() => _shown += 40);
            }
            return false;
          },
          child: ListView(controller: _scroll, children: [
          _videoArea(),
          const SizedBox(height: 14),
          _chips(),
          const SizedBox(height: 16),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(children: [
              _badge('home', 54),
              Expanded(
                child: Column(children: [
                  Text(_e.name,
                      maxLines: 2,
                      textAlign: TextAlign.center,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 17,
                          fontWeight: FontWeight.w800)),
                  const SizedBox(height: 4),
                  Text(
                      _e.live
                          ? '● LIVE${_e.league.isEmpty ? '' : ' · ${_e.league}'}'
                          : '${widget.when(_e)}${_e.league.isEmpty ? '' : ' · ${_e.league}'}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: _e.live
                              ? const Color(0xFFE50914)
                              : Colors.white54,
                          fontWeight: FontWeight.w700)),
                ]),
              ),
              _badge('away', 54),
            ]),
          ),
          const SizedBox(height: 22),
          for (final e in others) _matchCard(e),
          const SizedBox(height: 30),
          ]),
        ),
      ),
    );
  }
}
