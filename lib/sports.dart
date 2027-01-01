import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show MethodChannel, StandardMessageCodec;

import 'bridge.dart' show keepScreenOn, play;
import 'i18n.dart' show tr;
import 'show.dart' show getJson;
import 'voice_input.dart';

/// Sports, rebuilt from scratch (Ruposh 2026-12-28): the old
/// "Onair Live Sports" UI is gone. Everything comes live from the
/// DAMITV API via Onair Worker /sports (provider not in app):
/// categories, Trending Today, Live Now, Upcoming Matches,
/// Upcoming Fights, Browse by League, 24/7 Streams. No catalogue.
/// Tapping a live card opens the Sports mini page and the
/// match autoplays there in Onair's own inline player: every
/// source plays through the Worker HLS proxy (/sports/hls),
/// which does the embed handshake server-side — the website
/// itself is never opened as the player (Ruposh 2027-01-01:
/// no website detour, a dead server silently moves to the
/// next, fullscreen hands the same stream to the main player
/// with every server in its Source menu). Upcoming cards
/// show the start time, never a fake play.
// Worker proxies, provider API not in app. Two Workers carry the
// same /sports route; whichever is deployed answers (2026-12-28:
// onair-ai deploy was pending, so Sports loaded nothing).
const _apis = [
  'https://onair-ai.tausif01729.workers.dev/sports',
  'https://onair-sport-live.tausif01729.workers.dev/sports',
];

String _s(dynamic v) => v == null ? '' : '$v';

/// The one playable URL for a source. New Worker: play:"native"
/// with m3u8 = the Worker HLS proxy. Embed-only source: build
/// that same proxy URL here from the embed, on the origin of
/// the API that actually answered this event's list (never a
/// guessed first API), so autoplay never opens the website.
/// This needs the new /sports/hls route live on that answering
/// origin — an old Worker there has no such route and the
/// proxy URL will 404; deploy the Worker before this build.
/// A bare unverified m3u8 is never used directly (403 in our
/// player, phone-proven).
String _proxyUrl(Map s, String apiOrigin) {
  final m = _s(s['m3u8']).trim();
  if (_s(s['play']) == 'native' && m.startsWith('http')) return m;
  final embed = _s(s['embed']).trim();
  if (!embed.startsWith('http')) return '';
  return '$apiOrigin/sports/hls?embed=${Uri.encodeComponent(embed)}';
}

String _srcName(Map s, int i) {
  final n = _s(s['name']).trim();
  return n.isEmpty ? '${tr('Server')} ${i + 1}' : n;
}

/// Referer = this source's own embed page when known: the bare
/// site root 403'd signed playlists (phone 2026-12-30).
String _srcReferer(Map s) => _s(s['embed']).startsWith('http')
    ? _s(s['embed'])
    : 'https://ondemand.st/';
int _n(dynamic v) => v is num ? v.toInt() : int.tryParse(_s(v)) ?? 0;

class _Ev {
  _Ev(this.raw, this.category, this.apiOrigin);
  final Map raw;
  final String category;
  // Origin of the /sports API that answered with this event:
  // embed-only proxy URLs are built on it (see _proxyUrl).
  final String apiOrigin;
  List<Map>? _sourcesCache;
  String get name => _s(raw['name']);
  String get poster => _s(raw['poster']);
  String get league => _s(raw['league']);
  String get status => _s(raw['status']);
  int get starts => _n(raw['starts_at']);
  int get viewers => _n(raw['viewers']);
  bool get live => status == 'live';
  bool get always => _n(raw['always_live']) == 1;
  /// Computed ONCE per event and cached: Dart's sort is not
  /// stable, so re-sorting on every access could order tied
  /// servers differently between build / tick / chips /
  /// fullscreen and _src would silently point at another
  /// server (shared-player URL identity broke with it). The
  /// original index breaks rank ties deterministically.
  List<Map> get sources => _sourcesCache ??= _computeSources();

  List<Map> _computeSources() {
    final out = <Map>[
      for (final x in (raw['sources'] as List? ?? const []))
        if (x is Map &&
            (_s(x['embed']).startsWith('http') ||
                (_s(x['play']) == 'native' &&
                    _s(x['m3u8']).startsWith('http'))))
          x
    ];
    // Native verified first, then HD (Ruposh: best first);
    // equal rank keeps the Worker's own order (index tiebreak).
    int rank(Map x) =>
        (_s(x['play']) == 'native' ? 0 : 2) + (_n(x['hd']) == 1 ? 0 : 1);
    final order = List<int>.generate(out.length, (i) => i);
    order.sort((a, b) {
      final r = rank(out[a]).compareTo(rank(out[b]));
      return r != 0 ? r : a.compareTo(b);
    });
    // Same playable URL twice is one server: auto-next must
    // not retry the identical stream as the "next" source.
    final seen = <String>{};
    final deduped = <Map>[];
    for (final i in order) {
      final url = _proxyUrl(out[i], apiOrigin);
      if (url.isNotEmpty && seen.add(url)) deduped.add(out[i]);
    }
    return List<Map>.unmodifiable(deduped);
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
                if (x is Map) {
                  out.add(_Ev(x, cat, Uri.parse(api).origin));
                }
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
            _rail('Live Now', live, accent: tr('LIVE')),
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

/// Sports-only mini page (Ruposh 2026-12-30 layout, playback
/// fixed 2027-01-01): video on top, channel chips under it,
/// match list below — Onair style (black, orange accent).
/// A live match autoplays inline here the moment the page
/// opens, through the Worker HLS proxy; a server that errors
/// or stalls silently moves to the next one, and the chip
/// highlight always shows the server actually playing.
/// Fullscreen hands the same shared player to Onair's main
/// player with every server in its Source menu, exactly like
/// movie/series mini -> main. The website is never opened.
/// Upcoming matches show their start time, never a fake play.
class _SportsMiniPage extends StatefulWidget {
  const _SportsMiniPage({
    required this.event,
    required this.matches,
    required this.poster,
    required this.when,
  });
  final _Ev event;
  final List<_Ev> matches;
  final Widget Function(_Ev) poster;
  final String Function(_Ev) when;
  @override
  State<_SportsMiniPage> createState() => _SportsMiniPageState();
}

class _SportsMiniPageState extends State<_SportsMiniPage>
    with WidgetsBindingObserver {
  late _Ev _e;
  int _src = 0;
  int _nonce = 0;
  int _shown = 40;
  final _scroll = ScrollController();

  // Inline playback state, polled from onair/inline_<id>.
  MethodChannel? _viewCh;
  Timer? _poll;
  bool _ticking = false;
  bool _playing = false;
  bool _buffering = false;
  // Has-frame is separate from playing: a match paused in the
  // main player returns here with a real frame but not playing,
  // and must show that frame + a play button — never the
  // loading poster forever, and never stall-failover away.
  bool _started = false; // current source reached a frame/playing
  bool _hasFrame = false; // video size seen for current source
  bool _paused = false; // deliberate pause (main or mini resume tap)
  bool _pauseOnCreate = false; // remount must honour a main pause
  DateTime _resumeGraceUntil = DateTime.fromMillisecondsSinceEpoch(0);
  bool _flipBusy = false; // upcoming -> live re-check in flight
  DateTime _lastFlipCheck = DateTime.fromMillisecondsSinceEpoch(0);
  bool _failedAll = false;
  bool _handedOff = false; // main player owns the shared player
  bool _fullscreenBusy = false;
  bool _bgPaused = false;
  final Set<int> _tried = {};
  DateTime _srcSince = DateTime.now();
  DateTime _lastProgress = DateTime.now();
  DateTime? _blackSince;
  int _lastBufferedMs = -1;
  int _lastPosMs = -1;
  // Mini-player controls overlay (Ruposh 2027-01-01): shown
  // on entry and on tap, auto-hides after 5 seconds.
  bool _controlsVisible = true;
  Timer? _controlsTimer;
  int _posMs = 0;
  int _durMs = 0;

  @override
  void initState() {
    super.initState();
    _e = widget.event;
    keepScreenOn(true);
    WidgetsBinding.instance.addObserver(this);
    _arm(0);
    _showControls();
    _poll = Timer.periodic(
        const Duration(milliseconds: 500), (_) => _tick());
  }

  @override
  void dispose() {
    _poll?.cancel();
    _controlsTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    keepScreenOn(false);
    _scroll.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Main player on top owns the shared ExoPlayer; pausing
    // here would pause the fullscreen video itself. Flutter
    // resumed = back from the main player: reattach it here.
    if (_handedOff) {
      if (state == AppLifecycleState.resumed) _returnFromMain();
      return;
    }
    // Mid-handoff the shared player is being detached for the
    // main player: a lifecycle pause here would pause the
    // fullscreen video itself.
    if (_fullscreenBusy) return;
    if (state == AppLifecycleState.resumed) {
      if (_bgPaused && _e.live && !_failedAll && !_paused) {
        _bgPaused = false;
        _srcSince = DateTime.now();
        _lastProgress = DateTime.now();
        _viewCh?.invokeMethod('play').catchError((_) => null);
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      // inactive = notification shade / shutter pulled down:
      // the stream must keep playing (Ruposh 2027-01-01).
      // Only real backgrounding pauses.
      // A deliberate pause stays paused across backgrounding:
      // no bg-pause bookkeeping, no autoplay on return.
      if (_e.live && !_failedAll && !_paused) {
        _bgPaused = true;
        _viewCh?.invokeMethod('pause').catchError((_) => null);
      }
    }
  }

  List<Map> get _sources => _e.sources;

  Map? get _source {
    final src = _sources;
    if (src.isEmpty) return null;
    return src[_src.clamp(0, src.length - 1)];
  }

  String get _url {
    final s = _source;
    if (s == null || !_e.live) return '';
    return _proxyUrl(s, _e.apiOrigin);
  }

  /// Point the inline player at source [i] (fresh AndroidView,
  /// so a fresh shared player) and restart its stall clocks.
  /// Caller wraps in setState except from initState.
  void _arm(int i) {
    _src = i;
    _nonce++;
    _viewCh = null;
    _playing = false;
    _buffering = _e.live && _sources.isNotEmpty;
    _started = false;
    _hasFrame = false;
    _paused = false;
    _pauseOnCreate = false;
    _failedAll = false;
    _tried.add(i);
    _srcSince = DateTime.now();
    _lastProgress = DateTime.now();
    _lastBufferedMs = -1;
    _lastPosMs = -1;
    _blackSince = null;
    _posMs = 0;
    _durMs = 0;
    _showControls();
  }

  /// Show overlay controls for 5 seconds, then auto-hide.
  void _showControls() {
    _controlsTimer?.cancel();
    if (!_controlsVisible && mounted) {
      setState(() => _controlsVisible = true);
    } else {
      _controlsVisible = true;
    }
    _controlsTimer = Timer(const Duration(seconds: 5), () {
      if (mounted && _controlsVisible) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _pauseToggle() {
    if (_fullscreenBusy || _handedOff || _failedAll) return;
    if (_paused) {
      _resume();
    } else {
      setState(() => _paused = true);
      _viewCh?.invokeMethod('pause').catchError((_) => null);
    }
    _showControls();
  }

  /// Previous / next server (wraps), from overlay buttons.
  void _stepSource(int delta) {
    if (_fullscreenBusy || _handedOff) return;
    final len = _sources.length;
    if (len < 2) return;
    setState(() {
      _tried.clear();
      _arm((_src + delta) % len);
    });
  }

  String _fmtDur(int ms) {
    final sec = ms ~/ 1000;
    final h = sec ~/ 3600;
    final m = (sec % 3600) ~/ 60;
    final ss = (sec % 60).toString().padLeft(2, '0');
    return h > 0
        ? '$h:${m.toString().padLeft(2, '0')}:$ss'
        : '$m:$ss';
  }

  void _pick(_Ev e) {
    // No match/chip switch while the shared player is being
    // handed to the main player: remounting the inline view
    // mid-handoff left double audio / a disposed inMain owner.
    if (_fullscreenBusy || _handedOff) return;
    setState(() {
      _e = e;
      _tried.clear();
      _arm(0);
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  /// Resume a deliberate pause from the mini page itself.
  /// Stall clocks restart, so a server that died while paused
  /// still failovers — but only after the user asks to play.
  void _resume() {
    if (_fullscreenBusy || _handedOff || _failedAll) return;
    setState(() {
      _paused = false;
      _pauseOnCreate = false;
      // Play takes a tick or two to report playing; without
      // this grace the tick would re-mark ready-not-playing
      // as paused and flash the affordance back.
      _resumeGraceUntil =
          DateTime.now().add(const Duration(seconds: 2));
      _srcSince = DateTime.now();
      _lastProgress = DateTime.now();
      _lastBufferedMs = -1;
      _lastPosMs = -1;
      _blackSince = null;
    });
    _viewCh?.invokeMethod('play').catchError((_) => null);
  }

  /// Upcoming match sitting open in the mini page flips to
  /// live on its own: re-check the answering APIs near the
  /// start time (throttled, one in flight), match the same
  /// fixture by category+league+name, and autoplay it. A
  /// user pick during the fetch wins (identity recheck).
  Future<void> _maybeFlipLive() async {
    if (_flipBusy || _fullscreenBusy || _handedOff) return;
    final now = DateTime.now();
    if (now.difference(_lastFlipCheck).inSeconds < 30) return;
    // Far from kickoff there is nothing to flip yet.
    if (_e.starts > 0 &&
        now.millisecondsSinceEpoch < (_e.starts - 120) * 1000) {
      return;
    }
    _lastFlipCheck = now;
    _flipBusy = true;
    final was = _e;
    try {
      for (final api in _apis) {
        List<_Ev> found = const [];
        try {
          final j = await getJson(Uri.parse(api));
          final cats = j is Map ? j['streams'] : null;
          if (cats is List) {
            found = [
              for (final c in cats)
                if (c is Map)
                  for (final x in (c['streams'] as List? ?? const []))
                    if (x is Map)
                      _Ev(x, _s(c['category']), Uri.parse(api).origin)
            ];
          }
        } catch (_) {}
        if (!mounted || !identical(_e, was) || _e.live) return;
        _Ev? live;
        for (final e in found) {
          if (e.live &&
              e.category == was.category &&
              e.league == was.league &&
              e.name == was.name &&
              e.sources.isNotEmpty) {
            live = e;
            break;
          }
        }
        if (live != null) {
          setState(() {
            _e = live!;
            _tried.clear();
            _arm(0);
          });
          return;
        }
        if (found.isNotEmpty) break; // answered, just not live yet
      }
      // Refresh the countdown text while waiting.
      if (mounted && identical(_e, was) && !_e.live) setState(() {});
    } finally {
      _flipBusy = false;
    }
  }

  /// Current server is dead/stalled: silently try the next
  /// untried one (wrapping), or show the plain error card.
  void _failover() {
    if (!mounted ||
        _handedOff ||
        _fullscreenBusy ||
        _paused ||
        _failedAll) {
      return;
    }
    final len = _sources.length;
    for (var k = 1; k < len; k++) {
      final next = (_src + k) % len;
      if (!_tried.contains(next)) {
        setState(() => _arm(next));
        return;
      }
    }
    setState(() {
      _failedAll = true;
      _playing = false;
      _buffering = false;
    });
  }

  Future<void> _tick() async {
    if (_ticking || !mounted || _handedOff || _fullscreenBusy) return;
    if (!_e.live) {
      _maybeFlipLive();
      return;
    }
    if (_bgPaused || _sources.isEmpty || _failedAll) return;
    _ticking = true;
    try {
      final gen = _nonce;
      final ch = _viewCh;
      final now = DateTime.now();
      if (ch == null) {
        // Platform view never came up: same first-frame budget.
        if (now.difference(_srcSince).inSeconds >= 7) _failover();
        return;
      }
      Map<dynamic, dynamic>? st;
      try {
        st = await ch.invokeMethod<Map<dynamic, dynamic>>('state');
      } catch (_) {
        return; // view disposed mid-call (switch / back)
      }
      if (!mounted ||
          gen != _nonce ||
          _handedOff ||
          _fullscreenBusy ||
          _failedAll) {
        return;
      }
      final playing = st?['playing'] == true;
      final buffering = st?['buffering'] == true;
      // Live stream ended (server closed it / match feed
      // stopped): not a deliberate pause — fail over below.
      final ended = st?['ended'] == true;
      final error = '${st?['error'] ?? ''}';
      final bufferedMs = (st?['bufferedMs'] as num?)?.toInt() ?? 0;
      final posMs = (st?['positionMs'] as num?)?.toInt() ?? 0;
      final durMs = (st?['durationMs'] as num?)?.toInt() ?? 0;
      if ((posMs ~/ 1000) != (_posMs ~/ 1000) || durMs != _durMs) {
        _posMs = posMs;
        _durMs = durMs;
        if (_controlsVisible && mounted) setState(() {});
      }
      final videoW = (st?['videoWidth'] as num?)?.toInt() ?? 0;
      if (bufferedMs > _lastBufferedMs || posMs > _lastPosMs) {
        _lastProgress = now;
      }
      _lastBufferedMs = bufferedMs;
      _lastPosMs = posMs;
      // A frame on screen counts as started even while paused
      // (pause in main -> back to mini): loading poster ends,
      // the play affordance takes over. Ready + not playing +
      // no error is a deliberate pause: mark it so no
      // stall/error failover steals the server or autoplays
      // the next one; the user resumes from the mini page.
      // Ended is NOT a pause: the live feed stopped, so the
      // next server takes over (below) instead of sticking
      // on the last frame behind a play button.
      final hasFrame = videoW > 0;
      final pausedNow = !ended &&
          !playing &&
          !buffering &&
          error.isEmpty &&
          (_started || hasFrame) &&
          now.isAfter(_resumeGraceUntil);
      if (playing != _playing ||
          buffering != _buffering ||
          hasFrame != _hasFrame ||
          (pausedNow && !_paused) ||
          (playing && _paused)) {
        setState(() {
          _playing = playing;
          _buffering = buffering;
          if (hasFrame) _hasFrame = true;
          if (playing || hasFrame) _started = true;
          if (playing) {
            _paused = false;
          } else if (pausedNow) {
            _paused = true;
          }
        });
      } else {
        if (playing || hasFrame) _started = true;
        if (hasFrame) _hasFrame = true;
        if (pausedNow) _paused = true;
      }
      if (ended) {
        // Feed ended: next server, even if a pause flag was
        // somehow set — ended wins over deliberate pause.
        if (_paused) setState(() => _paused = false);
        _failover();
        return;
      }
      if (_paused) return; // deliberate pause: hands off
      if (error.isNotEmpty && !playing) {
        _failover();
        return;
      }
      // Playing audio on a black picture (undecodable track):
      // give the video size a generous 8s, then next server.
      if (playing && videoW == 0) {
        _blackSince ??= now;
        if (now.difference(_blackSince!).inSeconds >= 8) {
          _failover();
          return;
        }
      } else {
        _blackSince = null;
      }
      if (!playing) {
        final sinceStart = now.difference(_srcSince).inSeconds;
        final sinceProgress =
            now.difference(_lastProgress).inSeconds;
        // First frame: ~7s budget, but a slow line whose
        // buffered position keeps advancing gets grace (no
        // progress for 4s is the dead signal), hard cap 20s.
        // Mid-stream stall after a frame: 12s of no progress,
        // so a brief network dip keeps a good server.
        final stalled = _started
            ? sinceProgress >= 12
            : (sinceStart >= 7 && sinceProgress >= 4) ||
                sinceStart >= 20;
        if (stalled) _failover();
      }
    } finally {
      _ticking = false;
    }
  }

  /// Fullscreen = Onair's main player, like movie/series:
  /// the shared inline player itself is handed over (same
  /// stream, no reload), and the queue carries EVERY server
  /// so the main player's Source button can switch, with
  /// auto-next across all of them on error.
  Future<void> _fullscreen() async {
    final src = _sources;
    // _viewCh null = inline view not created yet (first
    // frames / just switched server): handing off then could
    // leave a second inline player autoplaying under the
    // main one. The button arms as soon as the view exists.
    if (!_e.live ||
        src.isEmpty ||
        _failedAll ||
        _handedOff ||
        _fullscreenBusy ||
        _viewCh == null) {
      return;
    }
    // Busy from here to launch: pick/chip/back/tick/lifecycle
    // all stand down (see guards), and the flag is reset in
    // finally on EVERY path — an early return used to leak it
    // and brick fullscreen/pick for the life of the page.
    setState(() => _fullscreenBusy = true);
    final gen = _nonce;
    final ev = _e;
    final ch = _viewCh;
    try {
      final urls = [for (final s in src) _proxyUrl(s, ev.apiOrigin)];
      final index = _src.clamp(0, src.length - 1);
      if (urls[index].isEmpty) return;
      try {
        // Detach the texture surface for the main PlayerView;
        // SharedMiniPlayer.url stays urls[index] for adoption.
        await ch?.invokeMethod('handoff');
      } catch (_) {
        // View gone mid-tap: main player starts its own player
        // on the same queue item instead.
      }
      if (!mounted) return;
      // Generation recheck: anything that still managed to
      // switch match/server/view during the await aborts the
      // launch and reattaches here instead of double audio /
      // a disposed inMain owner.
      if (gen != _nonce || !identical(ev, _e) || ch != _viewCh) {
        try {
          await ch?.invokeMethod('reattach');
        } catch (_) {}
        return;
      }
      _handedOff = true;
      var launched = false;
      try {
        launched = await play(
          urls,
          [for (var i = 0; i < src.length; i++)
            '${ev.name} · ${_srcName(src[i], i)}'],
          index,
          referers: [for (final s in src) _srcReferer(s)],
          // site|audio|quality|label: server name is the Source
          // row, HD its label; no invented resolution/audio.
          metas: [
            for (var i = 0; i < src.length; i++)
              '${_srcName(src[i], i).replaceAll('|', ' ')}|||'
                  '${_n(src[i]['hd']) == 1 ? 'HD' : ''}'
          ],
          shared: true,
          maxFallbacks: src.length - 1,
        );
      } catch (_) {
        launched = false;
      }
      // Main player never opened: take the shared player back
      // instead of sitting handed-off on a frozen mini.
      if (!launched && mounted && _handedOff) {
        await _returnFromMain();
      }
    } finally {
      if (mounted) {
        setState(() => _fullscreenBusy = false);
      } else {
        _fullscreenBusy = false;
      }
    }
  }

  /// Back from the main player: reattach the same ExoPlayer
  /// here. If the main player switched server, the chip
  /// highlight follows the server actually playing.
  Future<void> _returnFromMain() async {
    _handedOff = false;
    Map<dynamic, dynamic>? st;
    try {
      st = await _viewCh
          ?.invokeMethod<Map<dynamic, dynamic>>('reattach');
    } catch (_) {
      st = null;
    }
    if (!mounted) return;
    final url = '${st?['url'] ?? ''}';
    final i = url.isEmpty
        ? -1
        : _sources
            .indexWhere((s) => _proxyUrl(s, _e.apiOrigin) == url);
    if (st == null || (i >= 0 && st['adopted'] == false)) {
      // Main played its own player elsewhere (or the view is
      // gone): remount the mini on that server, live edge.
      // A pause in the main player is honoured on remount too:
      // the fresh inline view is paused on creation instead of
      // autoplaying over the user's pause.
      final wasPaused =
          st != null && st['playing'] != true && st['buffering'] != true;
      setState(() {
        _tried.clear();
        _arm(i >= 0 ? i : _src);
        if (wasPaused) {
          _pauseOnCreate = true;
          _paused = true;
          _started = true; // play affordance, not loading poster
        }
      });
      return;
    }
    setState(() {
      final sameServer = i < 0 || i == _src;
      if (i >= 0 && i != _src) {
        _src = i;
        _tried
          ..clear()
          ..add(i);
      }
      _playing = st?['playing'] == true;
      _buffering = st?['buffering'] == true;
      // Paused in main -> back here: not playing, not
      // buffering, but a frame exists. _started/_hasFrame stay
      // true (no loading poster forever) and _paused blocks
      // stall-failover until the mini play button is tapped.
      // Buffering return keeps the frame it already had; the
      // tick's videoWidth confirms it either way.
      _paused = !_playing && !_buffering;
      if (_playing || _paused) {
        _started = true;
        _hasFrame = true;
      } else if (!sameServer) {
        _started = false;
        _hasFrame = false;
      }
      _failedAll = false;
      _srcSince = DateTime.now();
      _lastProgress = DateTime.now();
      _lastBufferedMs = -1;
      _lastPosMs = -1;
      _blackSince = null;
    });
  }

  _Ev? get _nextMatch {
    for (final e in widget.matches) {
      if (!identical(e, _e) && e.live && e.sources.isNotEmpty) {
        return e;
      }
    }
    return null;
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

  Widget _errorCard(String title, String body) {
    final next = _nextMatch;
    return Stack(fit: StackFit.expand, children: [
      widget.poster(_e),
      const DecoratedBox(
          decoration: BoxDecoration(color: Colors.black87)),
      Center(
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.live_tv_outlined,
                color: Colors.white70, size: 32),
            const SizedBox(height: 8),
            Text(title,
                textAlign: TextAlign.center,
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 17,
                    fontWeight: FontWeight.w800)),
            const SizedBox(height: 6),
            Text(body,
                textAlign: TextAlign.center,
                style: const TextStyle(
                    color: Colors.white70, fontSize: 13)),
            const SizedBox(height: 12),
            Row(mainAxisSize: MainAxisSize.min, children: [
              if (_sources.isNotEmpty)
                FilledButton(
                  onPressed: () {
                    if (_fullscreenBusy || _handedOff) return;
                    setState(() {
                      _tried.clear();
                      _arm(0);
                    });
                  },
                  child: Text(tr('Try again')),
                ),
              // No next live match: no dead disabled button.
              if (next != null) ...[
                if (_sources.isNotEmpty) const SizedBox(width: 10),
                OutlinedButton(
                  onPressed: () => _pick(next),
                  child: Text(tr('Next match')),
                ),
              ],
            ]),
          ]),
        ),
      ),
    ]);
  }

  Widget _videoArea() {
    final url = _url;
    return AspectRatio(
      aspectRatio: 16 / 9,
      child: ColoredBox(
        color: Colors.black,
        child: Stack(fit: StackFit.expand, children: [
          if (_e.live && _failedAll)
            _errorCard(
                tr('This match is not playing right now'),
                // Body matches the buttons actually shown:
                // no next live match -> no next-match text.
                _nextMatch != null
                    ? tr('All servers were tried. Try again, or watch the next match.')
                    : tr('All servers were tried. Try again.'))
          else if (_e.live && url.isEmpty)
            _errorCard(
                tr('Servers for this match have not arrived yet'),
                _nextMatch != null
                    ? tr('Check again in a little while, or watch the next match.')
                    : tr('Check again in a little while.'))
          else if (_e.live) ...[
            AndroidView(
              key: ValueKey('sports-$url-$_nonce'),
              viewType: 'onair/inline',
              creationParams: <String, dynamic>{
                'url': url,
                'referer': _srcReferer(_source!),
                'muted': false,
                'loop': false,
                'aspect': 'fit',
                'shared': true,
              },
              creationParamsCodec: const StandardMessageCodec(),
              onPlatformViewCreated: (id) {
                _viewCh = MethodChannel('onair/inline_$id');
                if (_pauseOnCreate) {
                  _pauseOnCreate = false;
                  _viewCh
                      ?.invokeMethod('pause')
                      .catchError((_) => null);
                }
              },
            ),
            // Poster + spinner only while loading; the match
            // itself starts on its own, no play button.
            if (!_started)
              Positioned.fill(
                child: Stack(fit: StackFit.expand, children: [
                  widget.poster(_e),
                  const DecoratedBox(
                      decoration:
                          BoxDecoration(color: Colors.black54)),
                  Center(
                    child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const CircularProgressIndicator(
                              color: Color(0xFFFF5A1F)),
                          const SizedBox(height: 12),
                          Text(tr('Loading live…'),
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w700)),
                        ]),
                  ),
                ]),
              )
            else if (_buffering && !_playing && !_paused)
              const Center(
                  child: CircularProgressIndicator(
                      color: Color(0xFFFF5A1F))),
          ] else ...[
            widget.poster(_e),
            const DecoratedBox(
                decoration: BoxDecoration(color: Colors.black38)),
            Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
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
          // Tap anywhere on the frame: controls back for 5s.
          // Never over the error card: its Try again / Next
          // match buttons must stay tappable.
          if (_e.live && !_failedAll && url.isNotEmpty)
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _showControls,
                child: const ColoredBox(color: Colors.transparent),
              ),
            ),
          // Mini-player controls: LIVE top-left, prev / pause /
          // next centre, duration bottom-left, fullscreen
          // bottom-right. Visible 5s on entry and on tap.
          if (_e.live && !_failedAll && url.isNotEmpty)
            Positioned.fill(
              child: IgnorePointer(
                ignoring: !_controlsVisible,
                child: AnimatedOpacity(
                  opacity: _controlsVisible ? 1 : 0,
                  duration: const Duration(milliseconds: 250),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _showControls,
                    child: Stack(fit: StackFit.expand, children: [
                    const ColoredBox(color: Colors.black26),
                    Positioned(
                      left: 12,
                      top: 12,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                            color: const Color(0xFFE50914),
                            borderRadius: BorderRadius.circular(6)),
                        child: Text('● ${tr('LIVE')}',
                            style: const TextStyle(
                                color: Colors.white,
                                fontSize: 11,
                                fontWeight: FontWeight.w800)),
                      ),
                    ),
                    if (!_failedAll)
                      Center(
                        child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                onPressed: _sources.length < 2
                                    ? null
                                    : () => _stepSource(-1),
                                icon: Icon(Icons.skip_previous,
                                    color: _sources.length < 2
                                        ? Colors.white38
                                        : Colors.white,
                                    size: 34),
                              ),
                              const SizedBox(width: 18),
                              IconButton(
                                onPressed: _pauseToggle,
                                icon: Icon(
                                    _paused
                                        ? Icons.play_arrow
                                        : Icons.pause,
                                    color: Colors.white,
                                    size: 46),
                              ),
                              const SizedBox(width: 18),
                              IconButton(
                                onPressed: _sources.length < 2
                                    ? null
                                    : () => _stepSource(1),
                                icon: Icon(Icons.skip_next,
                                    color: _sources.length < 2
                                        ? Colors.white38
                                        : Colors.white,
                                    size: 34),
                              ),
                            ]),
                      ),
                    Positioned(
                      left: 12,
                      bottom: 10,
                      child: Text(
                        _durMs > _posMs && _durMs > 0
                            ? '${_fmtDur(_posMs)} / ${_fmtDur(_durMs)}'
                            : '${_fmtDur(_posMs)}  ● ${tr('LIVE')}',
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700),
                      ),
                    ),
                    if (_source != null && !_failedAll)
                      Positioned(
                        right: 8,
                        bottom: 4,
                        child: IconButton(
                          onPressed: _fullscreen,
                          icon: const Icon(Icons.fullscreen,
                              color: Colors.white, size: 26),
                        ),
                      ),
                    ]),
                  ),
                ),
              ),
            ),
        ]),
      ),
    );
  }

  Widget _chips() {
    final src = _sources;
    // Minimal server row (Ruposh 2027-01-01): compact pills,
    // far less height than the old big chips.
    return SizedBox(
      height: 34,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        children: [
          // Refresh: retry the current server from scratch
          // (screenshot's round arrow).
          GestureDetector(
            onTap: () {
              if (_fullscreenBusy || _handedOff) return;
              setState(() {
                _tried.clear();
                _arm(_src.clamp(0, src.isEmpty ? 0 : src.length - 1));
              });
            },
            child: Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: const Color(0xFF444444))),
              child: const Icon(Icons.refresh,
                  color: Colors.white, size: 16),
            ),
          ),
          const SizedBox(width: 8),
          for (var i = 0; i < src.length; i++)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: GestureDetector(
                onTap: () {
                  if (_fullscreenBusy || _handedOff) return;
                  setState(() {
                    _tried.clear();
                    _arm(i);
                  });
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 11, vertical: 6),
                  decoration: BoxDecoration(
                      color: const Color(0xFF161616),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                          color: i == _src
                              ? const Color(0xFFFF5A1F)
                              : const Color(0xFF333333),
                          width: i == _src ? 2 : 1)),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    if (i == _src) ...[
                      const Icon(Icons.check,
                          color: Color(0xFFFF5A1F), size: 14),
                      const SizedBox(width: 4),
                    ],
                    Text(
                        '${_srcName(src[i], i)}${_n(src[i]['hd']) == 1 ? '  HD' : ''}',
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12.5,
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
    // Back is blocked only for the handoff moment: popping
    // mid-handoff disposed the inline owner under the main
    // player. Normal back (incl. after return) is untouched.
    return PopScope(
      canPop: !_fullscreenBusy,
      child: Scaffold(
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
          // Sticky mini player (Ruposh 2027-01-01): video +
          // server row stay fixed at top; only the title and
          // match list below scroll.
          child: Column(children: [
          // Landscape cap: 16/9 full width would overflow the
          // sticky column and push the server row off screen.
          Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(context).size.height * 0.55,
                  maxWidth: MediaQuery.of(context).size.height *
                      0.55 *
                      16 /
                      9),
              child: _videoArea(),
            ),
          ),
          const SizedBox(height: 8),
          _chips(),
          const SizedBox(height: 10),
          Expanded(
            child: ListView(controller: _scroll, children: [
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
          const SizedBox(height: 16),
          for (final e in others) _matchCard(e),
          const SizedBox(height: 30),
            ]),
          ),
          ]),
        ),
      ),
      ),
    );
  }
}
