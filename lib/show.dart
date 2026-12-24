import 'dart:async';
import 'net_image.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show Uint8List;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Priority, SchedulerBinding;

import 'adult.dart';
import 'adult_fetch.dart'
    show
        JavCatalogue,
        JavItem,
        PordaxPost,
        hentaiSites,
        imageHeadersFor,
        liveSearchJav,
        workerImgProxy,
        pordaxSearch,
        webSeriesSearch,
        westernSearch;
import 'ai.dart';
import 'cast.dart';
import 'drama_rush.dart' show DramaRushSection;
import 'bridge.dart';
import 'mini_player.dart';
import 'show_fetch.dart';
import 'theme.dart';
import 'i18n.dart' show tr;

/// Plain JSON GET (sports.dart uses this). No token parameter: none
/// was ever attached, and API keys live in the Worker, not in the
/// app (part 97) — a dead auth-looking parameter only misleads.
Future<dynamic> getJson(Uri url) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
  try {
    final req = await client.getUrl(url);
    final res = await req.close().timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) throw HttpException('${res.statusCode}');
    // Bounded body (youtube.dart pattern): 4 MB cap + whole-body
    // deadline, so a hostile/slow-drip reply cannot OOM or hang.
    final buf = StringBuffer();
    var bytes = 0;
    final watch = Stopwatch()..start();
    await for (final chunk
        in res.transform(utf8.decoder).timeout(const Duration(seconds: 15))) {
      bytes += chunk.length;
      if (bytes > 4 * 1024 * 1024) throw const HttpException('too large');
      if (watch.elapsed > const Duration(seconds: 30)) {
        throw const HttpException('too slow');
      }
      buf.write(chunk);
    }
    return jsonDecode(buf.toString());
  } finally {
    client.close(force: true);
  }
}

// Platforms (part 26, old OTT_LIST) and Indian platforms (part 27)
// live in show_fetch.dart: platformNames / indianPlatformNames.

/// Adult Platforms order (Ruposh 2026-12-24): Vivamax + TBONX
/// first, then Ullu / ALTT / Kooku / PrimeShots. All six are
/// Pordax live-fetch now (Worker /pordax/*), never the old Show
/// catalogue adult lane. Shown only when AdultGate.open
/// (18+ ON + PIN), at the bottom of Platforms.
const List<String> _adultPlatformOrder = <String>[
  'Vivamax', 'TBONX', 'Ullu', 'ALTT', 'Kooku', 'PrimeShots',
];

/// Pordax route per Adult Platform: (section, platform slug).
const Map<String, (String, String)> _adultPlatformPordax =
    <String, (String, String)>{
  'Vivamax': ('vivamax', ''),
  'TBONX': ('tbonx', ''),
  'Ullu': ('webseries', 'ullu-web-series-download'),
  'ALTT': ('webseries', 'altt'),
  'Kooku': ('webseries', 'kooku'),
  'PrimeShots': ('webseries', 'prime-shorts'),
};

/// Old Show chip rail, in old order (phone videos 2026-12-23):
/// Trending / Movies / Series / Anime / Asian / Drama Rush / Deshi /
/// Genres. Each chip swaps the rows below it. (18+ Adult and Cast
/// are bottom-nav tabs, so they are not repeated as chips here.)
const _chips = [
  'Trending', 'Movies', 'Series', 'Anime', 'Asian', 'Drama Rush',
  'Deshi', 'Genres',
];

/// One old Show row (build-91 NF_SEC division + NF_ROWS content
/// rule, read from old index.html 2026-12-24): [name] is the exact
/// old display name (nfDn: 'Anime · X' shows as 'X', 'Anime Movies'
/// as 'Movies'), [path] the exact old TMDB path fetched through
/// the Worker. Anime rows have no TMDB path: old app divided them
/// from the anime websites (AN_ROW new/air/pop/top/up/mov + AN_G
/// genre rows), seated here from the anime catalogue sites.
/// [fbType]/[fbWord]/[fbSkip] is only the catalogue fallback when
/// the Worker row comes back empty, so a row never sits dead.
class _ShowRow {
  const _ShowRow(this.name,
      {this.path = '',
      this.type = '',
      this.fbType = '',
      this.fbWord = '',
      this.fbSkip = 0,
      this.anime = false,
      this.animeWord = '',
      this.animeSkip = 0,
      this.animeType = ''});
  final String name;
  final String path;
  final String type;
  final String fbType;
  final String fbWord;
  final int fbSkip;
  final bool anime;
  final String animeWord;
  final int animeSkip;
  final String animeType;
}

/// Exact old division (NF_SEC order) + exact old row paths
/// (NF_ROWS). Nothing invented, nothing dropped: Trending 4,
/// Movies 7, Series 7, Anime 6 + 24 website genres, Asian 15,
/// Deshi 7, Genres 19. (Old Adult chip is the bottom-nav tab in
/// Flutter; old Hentai tile sits at the Anime end, 18+ only.)
const Map<String, List<_ShowRow>> _oldRows = {
  'Trending': [
    _ShowRow('Trending Now', path: '/trending/all/day'),
    _ShowRow('Now Playing',
        path: '/movie/now_playing', type: 'movie', fbType: 'movie'),
    _ShowRow('Airing Now', path: '/tv/on_the_air', type: 'tv', fbType: 'tv'),
    _ShowRow('Upcoming Movies',
        path: '/movie/upcoming', type: 'movie', fbType: 'movie', fbSkip: 24),
  ],
  'Movies': [
    _ShowRow('Popular Movies',
        path: '/movie/popular', type: 'movie', fbType: 'movie'),
    _ShowRow('Top Rated Movies',
        path: '/movie/top_rated', type: 'movie', fbType: 'movie', fbSkip: 24),
    _ShowRow('Hollywood Blockbusters',
        path: '/discover/movie?with_original_language=en&sort_by=revenue.desc',
        type: 'movie',
        fbType: 'movie',
        fbSkip: 48),
    _ShowRow('Bangla Movies',
        path:
            '/discover/movie?with_original_language=bn&sort_by=popularity.desc',
        type: 'movie',
        fbType: 'movie',
        fbWord: 'bangla'),
    _ShowRow('Tamil Movies',
        path:
            '/discover/movie?with_original_language=ta&sort_by=popularity.desc',
        type: 'movie',
        fbType: 'movie',
        fbWord: 'tamil'),
    _ShowRow('Telugu Movies',
        path:
            '/discover/movie?with_original_language=te&sort_by=popularity.desc',
        type: 'movie',
        fbType: 'movie',
        fbWord: 'telugu'),
    _ShowRow('Malayalam Movies',
        path:
            '/discover/movie?with_original_language=ml&sort_by=popularity.desc',
        type: 'movie',
        fbType: 'movie',
        fbWord: 'malayalam'),
  ],
  'Series': [
    _ShowRow('Popular Series', path: '/tv/popular', type: 'tv', fbType: 'tv'),
    _ShowRow('Top Rated Series',
        path: '/tv/top_rated', type: 'tv', fbType: 'tv', fbSkip: 24),
    _ShowRow('Reality & Talk Shows',
        path: '/discover/tv?with_genres=10764|10767&sort_by=popularity.desc',
        type: 'tv',
        fbType: 'tv',
        fbWord: 'reality'),
    _ShowRow('Kids & Family Series',
        path: '/discover/tv?with_genres=10762|10751&sort_by=popularity.desc',
        type: 'tv',
        fbType: 'tv',
        fbWord: 'kids'),
    _ShowRow('Documentary Series',
        path: '/discover/tv?with_genres=99&sort_by=popularity.desc',
        type: 'tv',
        fbType: 'tv',
        fbWord: 'documentary'),
    _ShowRow('Bangla Series',
        path: '/discover/tv?with_original_language=bn&sort_by=popularity.desc',
        type: 'tv',
        fbType: 'tv',
        fbWord: 'bangla'),
    _ShowRow('Indian Series',
        path: '/discover/tv?with_origin_country=IN&sort_by=popularity.desc',
        type: 'tv',
        fbType: 'tv',
        fbWord: 'hindi'),
  ],
  'Anime': [
    _ShowRow('Trending', anime: true),
    _ShowRow('This Season', anime: true, animeSkip: 24),
    _ShowRow('Popular', anime: true, animeSkip: 48),
    _ShowRow('Top Rated', anime: true, animeSkip: 72),
    _ShowRow('Upcoming', anime: true, animeSkip: 96),
    _ShowRow('Movies', anime: true, animeType: 'movie'),
    // Old AN_G website genre division, old order.
    _ShowRow('Action', anime: true, animeWord: 'action'),
    _ShowRow('Adventure', anime: true, animeWord: 'adventure'),
    _ShowRow('Comedy', anime: true, animeWord: 'comedy'),
    _ShowRow('Demons', anime: true, animeWord: 'demons'),
    _ShowRow('Drama', anime: true, animeWord: 'drama'),
    _ShowRow('Fantasy', anime: true, animeWord: 'fantasy'),
    _ShowRow('Historical', anime: true, animeWord: 'historical'),
    _ShowRow('Horror', anime: true, animeWord: 'horror'),
    _ShowRow('Isekai', anime: true, animeWord: 'isekai'),
    _ShowRow('Magic', anime: true, animeWord: 'magic'),
    _ShowRow('Martial Arts', anime: true, animeWord: 'martial arts'),
    _ShowRow('Mecha', anime: true, animeWord: 'mecha'),
    _ShowRow('Military', anime: true, animeWord: 'military'),
    _ShowRow('Music', anime: true, animeWord: 'music'),
    _ShowRow('Mystery', anime: true, animeWord: 'mystery'),
    _ShowRow('Psychological', anime: true, animeWord: 'psychological'),
    _ShowRow('Romance', anime: true, animeWord: 'romance'),
    _ShowRow('School', anime: true, animeWord: 'school'),
    _ShowRow('Sci-Fi', anime: true, animeWord: 'sci-fi'),
    _ShowRow('Slice of Life', anime: true, animeWord: 'slice of life'),
    _ShowRow('Space', anime: true, animeWord: 'space'),
    _ShowRow('Sports', anime: true, animeWord: 'sports'),
    _ShowRow('Supernatural', anime: true, animeWord: 'supernatural'),
    _ShowRow('Thriller', anime: true, animeWord: 'thriller'),
  ],
  'Asian': [
    _ShowRow('K-Drama',
        path: '/discover/tv?with_original_language=ko&sort_by=popularity.desc',
        type: 'tv',
        fbWord: 'korean'),
    _ShowRow('C-Drama',
        path: '/discover/tv?with_original_language=zh&sort_by=popularity.desc',
        type: 'tv',
        fbWord: 'chinese'),
    _ShowRow('Japanese Dramas',
        path:
            '/discover/tv?with_original_language=ja&with_genres=18&sort_by=popularity.desc',
        type: 'tv',
        fbWord: 'japanese'),
    _ShowRow('Taiwanese Dramas',
        path: '/discover/tv?with_origin_country=TW&sort_by=popularity.desc',
        type: 'tv',
        fbWord: 'taiwan'),
    _ShowRow('Thai Dramas & Series',
        path: '/discover/tv?with_original_language=th&sort_by=popularity.desc',
        type: 'tv',
        fbWord: 'thai'),
    _ShowRow('Turkish Series',
        path: '/discover/tv?with_original_language=tr&sort_by=popularity.desc',
        type: 'tv',
        fbWord: 'turkish'),
    _ShowRow('Filipino Drama & Movies',
        path: '/discover/tv?with_original_language=tl&sort_by=popularity.desc',
        type: 'tv',
        fbWord: 'filipino'),
    _ShowRow('Malaysian Entertainment',
        path: '/discover/tv?with_original_language=ms&sort_by=popularity.desc',
        type: 'tv',
        fbWord: 'malaysian'),
    _ShowRow('Korean Cinema',
        path:
            '/discover/movie?with_original_language=ko&sort_by=popularity.desc',
        type: 'movie',
        fbType: 'movie',
        fbWord: 'korean'),
    _ShowRow('Chinese Cinema',
        path:
            '/discover/movie?with_original_language=zh&sort_by=popularity.desc',
        type: 'movie',
        fbType: 'movie',
        fbWord: 'chinese'),
    _ShowRow('Hong Kong Cinema',
        path: '/discover/movie?with_origin_country=HK&sort_by=popularity.desc',
        type: 'movie',
        fbType: 'movie',
        fbWord: 'chinese'),
    _ShowRow('Thai Cinema',
        path:
            '/discover/movie?with_original_language=th&sort_by=popularity.desc',
        type: 'movie',
        fbType: 'movie',
        fbWord: 'thai'),
    _ShowRow('Turkish Cinema',
        path:
            '/discover/movie?with_original_language=tr&sort_by=popularity.desc',
        type: 'movie',
        fbType: 'movie',
        fbWord: 'turkish'),
    _ShowRow('Indonesian Cinema',
        path:
            '/discover/movie?with_original_language=id&sort_by=popularity.desc',
        type: 'movie',
        fbType: 'movie',
        fbWord: 'indonesian'),
    _ShowRow('Vietnamese Cinema',
        path:
            '/discover/movie?with_original_language=vi&sort_by=popularity.desc',
        type: 'movie',
        fbType: 'movie',
        fbWord: 'vietnamese'),
  ],
  'Deshi': [
    _ShowRow('Bangla Movies',
        path:
            '/discover/movie?with_original_language=bn&sort_by=popularity.desc',
        type: 'movie',
        fbType: 'movie',
        fbWord: 'bangla'),
    _ShowRow('Bangla Series',
        path: '/discover/tv?with_original_language=bn&sort_by=popularity.desc',
        type: 'tv',
        fbType: 'tv',
        fbWord: 'bangla'),
    _ShowRow('Bollywood',
        path:
            '/discover/movie?with_original_language=hi&sort_by=popularity.desc',
        type: 'movie',
        fbType: 'movie',
        fbWord: 'hindi'),
    _ShowRow('Indian Series',
        path: '/discover/tv?with_origin_country=IN&sort_by=popularity.desc',
        type: 'tv',
        fbType: 'tv',
        fbWord: 'hindi'),
    _ShowRow('Tamil Movies',
        path:
            '/discover/movie?with_original_language=ta&sort_by=popularity.desc',
        type: 'movie',
        fbType: 'movie',
        fbWord: 'tamil'),
    _ShowRow('Telugu Movies',
        path:
            '/discover/movie?with_original_language=te&sort_by=popularity.desc',
        type: 'movie',
        fbType: 'movie',
        fbWord: 'telugu'),
    _ShowRow('Malayalam Movies',
        path:
            '/discover/movie?with_original_language=ml&sort_by=popularity.desc',
        type: 'movie',
        fbType: 'movie',
        fbWord: 'malayalam'),
  ],
  'Genres': [
    _ShowRow('Action',
        path: '/discover/movie?with_genres=28&sort_by=popularity.desc',
        type: 'movie',
        fbWord: 'action'),
    _ShowRow('Comedy',
        path: '/discover/movie?with_genres=35&sort_by=popularity.desc',
        type: 'movie',
        fbWord: 'comedy'),
    _ShowRow('Romance',
        path: '/discover/movie?with_genres=10749&sort_by=popularity.desc',
        type: 'movie',
        fbWord: 'romance'),
    _ShowRow('Horror',
        path: '/discover/movie?with_genres=27&sort_by=popularity.desc',
        type: 'movie',
        fbWord: 'horror'),
    _ShowRow('Sci-Fi',
        path: '/discover/movie?with_genres=878&sort_by=popularity.desc',
        type: 'movie',
        fbWord: 'sci-fi'),
    _ShowRow('Thriller',
        path: '/discover/movie?with_genres=53&sort_by=popularity.desc',
        type: 'movie',
        fbWord: 'thriller'),
    _ShowRow('Crime',
        path: '/discover/movie?with_genres=80&sort_by=popularity.desc',
        type: 'movie',
        fbWord: 'crime'),
    _ShowRow('Mystery',
        path: '/discover/movie?with_genres=9648&sort_by=popularity.desc',
        type: 'movie',
        fbWord: 'mystery'),
    _ShowRow('Fantasy',
        path: '/discover/movie?with_genres=14&sort_by=popularity.desc',
        type: 'movie',
        fbWord: 'fantasy'),
    _ShowRow('Adventure',
        path: '/discover/movie?with_genres=12&sort_by=popularity.desc',
        type: 'movie',
        fbWord: 'adventure'),
    _ShowRow('Animation',
        path: '/discover/movie?with_genres=16&sort_by=popularity.desc',
        type: 'movie',
        fbWord: 'animation'),
    _ShowRow('Family',
        path: '/discover/movie?with_genres=10751&sort_by=popularity.desc',
        type: 'movie',
        fbWord: 'family'),
    _ShowRow('War & History',
        path: '/discover/movie?with_genres=10752|36&sort_by=popularity.desc',
        type: 'movie',
        fbWord: 'war'),
    _ShowRow('Music & Musical',
        path: '/discover/movie?with_genres=10402&sort_by=popularity.desc',
        type: 'movie',
        fbWord: 'music'),
    _ShowRow('Documentary',
        path: '/discover/movie?with_genres=99&sort_by=popularity.desc',
        type: 'movie',
        fbWord: 'documentary'),
    _ShowRow('Crime Series',
        path: '/discover/tv?with_genres=80&sort_by=popularity.desc',
        type: 'tv',
        fbType: 'tv',
        fbWord: 'crime'),
    _ShowRow('Sci-Fi & Fantasy Series',
        path: '/discover/tv?with_genres=10765&sort_by=popularity.desc',
        type: 'tv',
        fbType: 'tv',
        fbWord: 'sci-fi'),
    _ShowRow('Action & Adventure Series',
        path: '/discover/tv?with_genres=10759&sort_by=popularity.desc',
        type: 'tv',
        fbType: 'tv',
        fbWord: 'action'),
    _ShowRow('Mystery Series',
        path: '/discover/tv?with_genres=9648&sort_by=popularity.desc',
        type: 'tv',
        fbType: 'tv',
        fbWord: 'mystery'),
  ],
};

/// Poster with guard (parts 9/25): a bad/empty poster URL never goes
/// to Image.network (it throws on ''), the card shows a plain box.
/// A poster that 404s at load time falls through to the next source's
/// poster ([fallbacks]) instead of a dead box while another catalogue
/// site has a working one; only when every candidate fails is the
/// plain box shown, never a broken image.
/// TMDB posters are seated mostly as w500 (7,654 rows) and some
/// original: cacheWidth only caps decode, the phone still
/// downloaded every full byte on a slow line. Rewrite the known
/// TMDB size segment to the size actually displayed (w342 cards,
/// w780 hero); other hosts are untouched (no guessed variants).
String _sizedPoster(String url, int cacheWidth) {
  if (!url.contains('image.tmdb.org/t/p/')) return url;
  final want = cacheWidth > 500 ? 'w780' : 'w342';
  return url.replaceFirst(
      RegExp(r'image\.tmdb\.org/t/p/(?:w\d+|original|h\d+)/'),
      'image.tmdb.org/t/p/$want/');
}

Widget _posterImage(BuildContext context, String url,
    {double? width,
    double? height,
    int cacheWidth = 342,
    List<String> fallbacks = const []}) {
  return _PosterWithFallback(url,
      width: width, height: height, cacheWidth: cacheWidth,
      fallbacks: fallbacks);
}

/// Same guarded poster for other screens (global search showed a
/// dead icon when the card poster 404'd even though a source
/// poster worked — never blindly drop a poster).
Widget showPosterImage(BuildContext context, String url,
        {double? width,
        double? height,
        int cacheWidth = 342,
        List<String> fallbacks = const []}) =>
    _posterImage(context, url,
        width: width, height: height, cacheWidth: cacheWidth,
        fallbacks: fallbacks);

class _PosterWithFallback extends StatefulWidget {
  const _PosterWithFallback(this.url,
      {this.width, this.height, this.cacheWidth = 342,
      this.fallbacks = const []});
  final String url;
  final double? width;
  final double? height;
  final int cacheWidth;
  final List<String> fallbacks;
  @override
  State<_PosterWithFallback> createState() => _PosterWithFallbackState();
}

class _PosterWithFallbackState extends State<_PosterWithFallback> {
  // Transient failure (queue drop/timeout/5xx) retries the WHOLE
  // race with backoff instead of leaving a clapper: before, one
  // busy moment burned every fallback and the card stayed blank
  // for the whole session on screen. Bounded (3 retries) so a
  // really-dead poster still settles on the plain box.
  int _attempt = 0;
  bool _retryArmed = false;
  Timer? _retryTimer;

  @override
  void dispose() {
    _retryTimer?.cancel();
    super.dispose();
  }
  // Cached: the getter rebuilt a Set+list on every build of every
  // poster card (scroll rebuilds included).
  late List<String> _candidates = _compute();

  List<String> _compute() {
    final seen = <String>{};
    final List<String> out = [
      for (final u in [widget.url, ...widget.fallbacks])
        if (!badPoster(u) && seen.add(u)) u,
    ];
    // Last chance: Worker /img proxy of the first non-TMDB
    // poster (catalogue hosts hotlink-gate the phone; TMDB
    // never needs it). Only reached after every direct
    // candidate really failed.
    for (final String u in out) {
      if (!u.contains('image.tmdb.org')) {
        final String proxy = workerImgProxy(u);
        if (seen.add(proxy)) out.add(proxy);
        break;
      }
    }
    return out;
  }

  @override
  void didUpdateWidget(_PosterWithFallback old) {
    super.didUpdateWidget(old);
    // New fallbacks (detail sources arriving) also reset: a state
    // that had exhausted the old candidate list stayed a dead box
    // even though a working poster had just been supplied.
    // Full compare: same length + same first but a changed later
    // fallback kept the stale candidate list (dead box while a
    // working poster had been supplied).
    var sameFallbacks = old.fallbacks.length == widget.fallbacks.length;
    if (sameFallbacks) {
      for (var i = 0; i < old.fallbacks.length; i++) {
        if (old.fallbacks[i] != widget.fallbacks[i]) {
          sameFallbacks = false;
          break;
        }
      }
    }
    if (old.url != widget.url || !sameFallbacks) {
      _attempt = 0;
      _retryArmed = false;
      _retryTimer?.cancel();
      _candidates = _compute();
    }
  }

  @override
  Widget build(BuildContext context) {
    final candidates = _candidates; // cached, see field
    Widget box() => Container(
          width: widget.width,
          height: widget.height,
          alignment: Alignment.center,
          color:
              Theme.of(context).colorScheme.onSurface.withValues(alpha: .07),
          child: const Icon(Icons.movie_outlined, size: 36),
        );
    if (candidates.isEmpty) return box();
    // Race, never serial: pair 1 = primary vs first website
    // fallback (hedge 1200ms: 600 doubled most row posters'
    // downloads, loser bytes starving blank cards), pair 2 =
    // Worker proxy of primary vs
    // next fallback, then remaining fallbacks. A slow/dead TMDB
    // or hotlink-gated host no longer blanks the card for its full
    // 9s deadline while a working poster sits one step away
    // (Show rows all blank clapper, video 2026-12-24 22:36).
    // Candidates are capped at 4 so one card cannot flood the
    // shared download queue with every source poster.
    final List<DiskImage> race = <DiskImage>[];
    final Set<String> raceSeen = <String>{};
    void addRace(String u, {bool proxy = false}) {
      final String url =
          proxy ? workerImgProxy(u) : _sizedPoster(u, widget.cacheWidth);
      if (!raceSeen.add(url)) return;
      race.add(DiskImage(url,
          headers: proxy ? null : imageHeadersFor(url)));
    }

    addRace(candidates[0]);
    if (candidates.length > 1) addRace(candidates[1]);
    // TMDB never needs the Worker proxy (and _compute already
    // appended a proxy of the first non-TMDB candidate, deduped
    // by raceSeen when it is the primary).
    if (!candidates[0].contains('image.tmdb.org')) {
      addRace(candidates[0], proxy: true);
    }
    if (candidates.length > 2) addRace(candidates[2]);
    if (candidates.length > 3) addRace(candidates[3]);
    return Image(
        // Attempt in the key: a retry remounts and re-runs the
        // race instead of reusing the errored stream.
        key: ValueKey<int>(_attempt),
        image: ResizeImage(RacingDiskImage(race,
            hedge: const Duration(milliseconds: 1200)),
            width: widget.cacheWidth),
        width: widget.width,
        height: widget.height,
        fit: BoxFit.cover,
        gaplessPlayback: true,
        frameBuilder: (_, child, frame, __) =>
            frame == null ? box() : child,
        errorBuilder: (_, Object e, ___) {
          // Every candidate in the race failed. Retry the race
          // with backoff (transient queue/timeout/5xx, or a 403
          // burst whose dead-set TTL expires) instead of a
          // permanent clapper while the card is on screen.
          if (_attempt < 4 && !_retryArmed) {
            _retryArmed = true;
            final Duration delay = <Duration>[
              const Duration(seconds: 2),
              const Duration(seconds: 5),
              const Duration(seconds: 10),
              // Past the 20s 403 dead-set TTL: a hotlink burst
              // that dead-marked every candidate can still fill.
              const Duration(seconds: 20),
            ][_attempt];
            WidgetsBinding.instance.addPostFrameCallback((_) {
              _retryTimer?.cancel();
              _retryTimer = Timer(delay, () {
                _retryArmed = false;
                if (mounted) setState(() => _attempt++);
              });
            });
          }
          return box();
        });
  }
}

/// Old Platforms marquee (build-91 .st-mq + adStrip): endless
/// smooth scroll, duplicated set, opposite directions per row,
/// 22/24 px/s, pause while touched (resume just after release),
/// and the beautiful edge fade both sides (old mask:
/// transparent -> black 7% -> black 93% -> transparent),
/// full-bleed past the page padding like old margin:0 -14px.
class _FadeMarquee extends StatefulWidget {
  const _FadeMarquee({
    required this.itemCount,
    required this.direction,
    required this.speed,
    required this.itemBuilder,
  });
  final int itemCount;
  final int direction;
  final double speed;
  final Widget Function(BuildContext, int) itemBuilder;
  @override
  State<_FadeMarquee> createState() => _FadeMarqueeState();
}

class _FadeMarqueeState extends State<_FadeMarquee>
    with SingleTickerProviderStateMixin {
  static const double _itemWidth = 88;
  static const double _height = 104;
  final ScrollController _ctl = ScrollController();
  late final AnimationController _anim;
  Duration _last = Duration.zero;
  bool _held = false;
  bool _covered = false;
  bool _onscreen = true;
  int _frame = 0;
  DateTime _holdUntil = DateTime.fromMillisecondsSinceEpoch(0);
  bool _seeded = false;

  double get _setWidth => widget.itemCount * _itemWidth;

  @override
  void initState() {
    super.initState();
    _anim = AnimationController(vsync: this, duration: const Duration(days: 1))
      ..addListener(_tick)
      ..forward();
  }

  void _tick() {
    if (!_ctl.hasClients || widget.itemCount == 0) return;
    // Covered by another page, or the user is scrolling the Show
    // page vertically: stand still (it kept scrolling and
    // repainting under every opened page / under the scroll).
    if (_covered || verticalScrollingNow) {
      _last = _anim.lastElapsedDuration ?? _last;
      return;
    }
    // Geometry check every 12th frame, not every frame.
    if (++_frame % 12 == 1) {
      final box = context.findRenderObject();
      if (box is RenderBox && box.hasSize) {
        final dy = box.localToGlobal(Offset.zero).dy;
        final screenH = MediaQuery.sizeOf(context).height;
        _onscreen = !(dy > screenH || dy + box.size.height < 0);
      }
    }
    if (!_onscreen) {
      _last = _anim.lastElapsedDuration ?? _last;
      return;
    }
    final Duration now = _anim.lastElapsedDuration ?? Duration.zero;
    // 30Hz cap, same as MarqueeRow (theme.dart): this copy was
    // missed and jumpTo-ed + ShaderMask-repainted at the full
    // 120Hz, two rows at once, for a 0.2px/frame move. Skipping
    // without advancing _last accumulates dt, speed identical.
    if ((now - _last).inMilliseconds < 33 && _seeded) return;
    final double dt =
        (now - _last).inMicroseconds / Duration.microsecondsPerSecond;
    _last = now;
    if (dt <= 0 || dt > 0.25) return;
    if (_held || DateTime.now().isBefore(_holdUntil)) return;
    final double set = _setWidth;
    if (set <= 0) return;
    double pos = _ctl.offset;
    if (!_seeded) {
      pos = set / 2;
      _seeded = true;
    }
    pos += widget.direction * widget.speed * dt;
    if (pos >= set) pos -= set;
    if (pos < 0) pos += set;
    _ctl.jumpTo(pos);
  }

  @override
  void dispose() {
    _anim.dispose();
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _covered = !(ModalRoute.of(context)?.isCurrent ?? true);
    if (widget.itemCount == 0) return const SizedBox(height: _height);
    final width = MediaQuery.sizeOf(context).width;
    // Fixed height + tight width: a bare OverflowBox collapsed to 0
    // height inside the page Column, so both rows drew on top of
    // each other and the page below went blank.
    return RepaintBoundary(child: SizedBox(
      height: _height,
      child: OverflowBox(
        minWidth: width,
        maxWidth: width,
        minHeight: _height,
        maxHeight: _height,
        child: SizedBox(
        width: width,
        height: _height,
        child: ShaderMask(
          shaderCallback: (rect) => const LinearGradient(
            colors: [
              Colors.transparent,
              Colors.black,
              Colors.black,
              Colors.transparent,
            ],
            stops: [0, 0.07, 0.93, 1],
          ).createShader(rect),
          blendMode: BlendMode.dstIn,
          child: Listener(
            onPointerDown: (_) => _held = true,
            onPointerUp: (_) {
              _held = false;
              // Old adStrip: resume 60ms after touch end.
              _holdUntil = DateTime.now().add(const Duration(milliseconds: 60));
            },
            onPointerCancel: (_) => _held = false,
            child: NotificationListener<ScrollNotification>(
              onNotification: (n) {
                if (n is ScrollStartNotification && n.dragDetails != null) {
                  _holdUntil =
                      DateTime.now().add(const Duration(milliseconds: 2500));
                }
                return false;
              },
              child: ListView.builder(
                controller: _ctl,
                scrollDirection: Axis.horizontal,
                // Fixed slot width: per-jumpTo layout O(1) instead
                // of measuring children; pre-build 4 slots ahead;
                // manual RepaintBoundary below, so the list's own
                // boundaries/keep-alives are pure overhead.
                itemExtent: _itemWidth,
                cacheExtent: _itemWidth * 4,
                addAutomaticKeepAlives: false,
                addRepaintBoundaries: false,
                itemCount: widget.itemCount * 2,
                itemBuilder: (c, i) => RepaintBoundary(
                  child: SizedBox(
                    width: _itemWidth,
                    child: widget.itemBuilder(c, i % widget.itemCount),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
      ),
    ));
  }
}

class ShowScreen extends StatefulWidget {
  const ShowScreen({super.key});
  @override
  State<ShowScreen> createState() => _ShowScreenState();
}

class _ShowScreenState extends State<ShowScreen> {
  ShowCatalogue? cat;
  String? error;
  String chip = 'Trending';
  bool searchOpen = false;
  String searchKind = 'Movie / Series';
  String query = '';
  List<ContinueEntry> cont = [];
  final searchBox = TextEditingController();
  Timer? _searchDebounce;
  // Old hero slider (nfHeroSet/nfSliderStart): up to 10 slides,
  // auto-advance every 4s, dots, pause 5s after a touch.
  final PageController _heroPage = PageController();
  Timer? _heroTimer;
  int _heroIndex = 0;
  // Hero page changes rebuild ONLY the hero (dots + zoom), not the
  // whole Show page: onPageChanged used to setState the screen, so
  // every 4s auto-advance rebuilt sections, marquees and every
  // poster row underneath.
  final ValueNotifier<int> _heroTick = ValueNotifier<int>(0);
  int _heroCount = 0;
  // Shell keeps visited tabs alive under IndexedStack with
  // TickerMode off for hidden ones; the hero Timer still fired
  // there (ModalRoute is current for the whole shell), advancing
  // slides nobody saw. Captured in build, checked by the timer.
  bool _tabVisible = true;
  // Row landings / live-search sites each setState()d the whole
  // Show page; coalesce those rebuilds into one per 90ms window
  // (mutations are immediate, finally/first-paint still flush).
  Timer? _rebuildTimer;
  void _scheduleRebuild() {
    if (_rebuildTimer != null) return;
    _rebuildTimer = Timer(const Duration(milliseconds: 90), () {
      _rebuildTimer = null;
      if (mounted) setState(() {});
    });
  }

  // Poster prefetch dedupe (DiskImage.prefetch itself re-stats the
  // disk cache per call, so never ask twice for the same URL).
  static final Set<String> _prefetched = <String>{};
  void _prefetchPosters(List<ShowItem> items, int from) {
    // Prefetch must never compete with the posters on screen:
    // while the page is scrolling, visible cards own the slots.
    if (verticalScrollingNow) return;
    // Called from itemBuilder (every card built while scrolling):
    // if the first candidate is already warmed, the rest of this
    // window was warmed with it — skip the loop + allocations.
    if (from < items.length &&
        !badPoster(items[from].poster) &&
        _prefetched.contains(_sizedPoster(items[from].poster, 240))) {
      return;
    }
    final urls = <String>[];
    for (var i = from; i < items.length && urls.length < 6; i++) {
      final p = items[i].poster;
      if (badPoster(p)) continue;
      // Same sized URL the card loads, else the disk-cache file
      // name differs and the prefetch warms nothing. Show posters
      // load headerless by design, so headerless prefetch cannot
      // poison DiskImage's dead-set the way a Referer-guarded
      // JAV poster could.
      final u = _sizedPoster(p, 240);
      if (_prefetched.add(u)) urls.add(u);
    }
    if (urls.isEmpty) return;
    if (_prefetched.length > 3000) _prefetched.clear();
    DiskImage.prefetch(urls);
  }
  DateTime _heroTouched = DateTime.fromMillisecondsSinceEpoch(0);
  // build() caches: search() scans every catalogue source and the
  // continue row searched per entry — both reran on every rebuild
  // (chip tap, gate toggle, each keystroke's setState).
  // Old rows load progressively (TMDB via Worker / anime
  // catalogue), one setState per landed row; a missing key means
  // still loading (skeleton), an empty list means loaded-empty
  // (row hidden, old behaviour). Key includes the 18+ gate state
  // because old nfPath sent include_adult with discover rows.
  final Map<String, List<ShowItem>> _rowItems = {};
  final Set<String> _rowBusy = {};
  String _searchKey = '';
  List<ShowItem> _searchCache = const [];
  // Inline JAV / Adult Content results: the kind dropdown only
  // sets the scope and the search stays on this Show page (it
  // used to push the JAV hub / Western page the moment a kind
  // was picked, even with an empty query).
  List<JavItem> _adultResults = const [];
  // 'Adult Web Series' kind: Pordax live search results (the old
  // catalogue adult-lane surfacing for Indian OTT is removed).
  List<PordaxPost> _pordaxResults = const [];
  bool _adultBusy = false;
  String _adultKey = '';
  int _adultGen = 0;

  void _runAdultSearch(String kind, String q) {
    final key = '$kind|${q.trim().toLowerCase()}';
    if (_adultKey == key) return;
    _adultKey = key;
    final gen = ++_adultGen;
    _adultResults = const [];
    _pordaxResults = const [];
    _adultBusy = true;
    Future<void>(() async {
      try {
        if (kind == 'JAV') {
          await JavCatalogue.instance.load();
          if (!mounted || gen != _adultGen) return;
          final seen = <String>{};
          final merged = <JavItem>[];
          final byCode = <String, JavItem>{};
          void addAll(List<JavItem> items) {
            for (final it in items) {
              final k = it.code.isNotEmpty
                  ? it.code.toUpperCase()
                  : it.url;
              if (seen.add(k)) {
                merged.add(it);
                if (it.code.isNotEmpty) byCode[k] = it;
              } else if (it.code.isNotEmpty && byCode[k] != null) {
                // Same code from another site: fold its sources
                // into the card (hub _mergeLiveItem parity) —
                // dropping them made Show search carry fewer
                // sources than JAV search for the same code.
                final JavItem card = byCode[k]!;
                final have = card.sources
                    .map((s) => '${s.site.toLowerCase()}|${s.url}')
                    .toSet();
                for (final s in it.sources) {
                  if (card.sources.length < 40 &&
                      have.add('${s.site.toLowerCase()}|${s.url}')) {
                    card.sources.add(s);
                  }
                }
                card.addPosterAlt(it.poster);
              }
            }
          }
          addAll(JavCatalogue.instance.search(q));
          if (mounted && gen == _adultGen) {
            setState(() => _adultResults = List.of(merged));
          }
          await liveSearchJav(q, onSite: (r) {
            if (!mounted || gen != _adultGen) return;
            addAll(r.items);
            _adultResults = List.of(merged);
            _scheduleRebuild();
          });
        } else if (kind == 'Adult Web Series') {
          if (!AdultGate.open) return;
          // Pordax Indian OTT AND the 3 web-series websites
          // (ZMaal/Aagmaal/IsitMaal) in parallel, progressive:
          // Pordax-only search silently dropped all 3 sites.
          final Set<String> seen = <String>{};
          final List<JavItem> merged = <JavItem>[];
          await Future.wait(<Future<void>>[
            pordaxSearch(q, section: 'webseries').then((List<PordaxPost> r) {
              if (mounted && gen == _adultGen && AdultGate.open) {
                setState(() => _pordaxResults = r);
              }
            }),
            webSeriesSearch(q, onItems: (List<JavItem> items) {
              if (!mounted || gen != _adultGen || !AdultGate.open) return;
              for (final JavItem it in items) {
                if (seen.add(it.url)) merged.add(it);
              }
              _adultResults = List<JavItem>.of(merged);
              _scheduleRebuild();
            }).then((List<JavItem> r) {
              if (!mounted || gen != _adultGen || !AdultGate.open) return;
              for (final JavItem it in r) {
                if (seen.add(it.url)) merged.add(it);
              }
              setState(() => _adultResults = List<JavItem>.of(merged));
            }),
          ]);
        } else {
          final seen = <String>{};
          final merged = <JavItem>[];
          await westernSearch(q, onItems: (items) {
            if (!mounted || gen != _adultGen) return;
            for (final it in items) {
              if (seen.add(it.url)) merged.add(it);
            }
            _adultResults = List.of(merged);
            _scheduleRebuild();
          });
        }
      } catch (_) {
        // Results already shown stay; empty + not busy reads as
        // nothing found, never a stuck spinner.
      } finally {
        if (mounted && gen == _adultGen) {
          setState(() => _adultBusy = false);
        }
      }
    });
  }
  final Map<String, ShowItem?> _contCache = {};

  @override
  void initState() {
    super.initState();
    loadPlatformLogos().then((_) { if (mounted) setState(() {}); });
    _heroTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      if (!mounted ||
          !_tabVisible ||
          _heroCount < 2 ||
          !_heroPage.hasClients) {
        return;
      }
      if (ModalRoute.of(context)?.isCurrent != true) return;
      // Never auto-advance (650ms PageView animation + rebuild)
      // while the user is scrolling the rows below the hero.
      if (verticalScrollingNow) return;
      if (DateTime.now().difference(_heroTouched).inSeconds < 5) return;
      final next = (_heroIndex + 1) % _heroCount;
      _heroPage.animateToPage(next,
          duration: const Duration(milliseconds: 650),
          curve: Curves.easeInOutCubic);
    });
    _load();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _rebuildTimer?.cancel();
    _heroTimer?.cancel();
    _heroTick.dispose();
    _heroPage.dispose();
    searchBox.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => error = null);
    try {
      final c = await ShowCatalogue.load();
      final cw = await loadContinue();
      if (mounted) {
        setState(() {
          cat = c;
          cont = cw;
          _rowItems.clear();
          _rowBusy.clear();
          _searchKey = '';
          _contCache.clear();
        });
        _loadRows(chip);
        if (chip != 'Trending') _loadRows('Trending');
      }
    } catch (e) {
      debugPrint('Show catalogue failed: $e');
      if (mounted) setState(() => error = tr('Catalogue not loaded'));
    }
  }

  String _rowKey(String chipName, _ShowRow row) =>
      '$chipName|${row.name}|${row.anime ? '' : AdultGate.open}';

  /// Load one chip's old rows progressively, never blocking the
  /// page: TMDB rows fetch 3-at-a-time through the Worker and
  /// land one by one; anime rows compute one per idle slice
  /// (genre word scans over the anime sites). A TMDB row that
  /// comes back empty falls back to its catalogue rule so the
  /// row is never dead while the catalogue has titles.
  void _loadRows(String chipName) {
    final c = cat;
    final rows = _oldRows[chipName];
    if (c == null || rows == null) return;
    final pending = [
      for (final r in rows)
        if (!_rowItems.containsKey(_rowKey(chipName, r)) &&
            !_rowBusy.contains(_rowKey(chipName, r)))
          r,
    ];
    if (pending.isEmpty) return;
    for (final r in pending) {
      _rowBusy.add(_rowKey(chipName, r));
    }
    final tmdb = [
      for (final r in pending)
        if (!r.anime) r
    ];
    final anime = [
      for (final r in pending)
        if (r.anime) r
    ];
    var at = 0;
    var flying = 0;
    void pump() {
      while (flying < 3 && at < tmdb.length) {
        final row = tmdb[at++];
        flying++;
        final key = _rowKey(chipName, row);
        final adult = AdultGate.open;
        tmdbRowItems(row.path, row.type, adult: adult).then((items) {
          flying--;
          _rowBusy.remove(key);
          if (!mounted || !identical(cat, c)) return;
          // Never seat a TMDB-only card (Ruposh 2026-12-24 20:49:
          // Trending/Telugu/Reality/Kids/Documentary rows were all
          // blank clapper posters and tap said "not in the
          // catalogue yet, no source found" — Avengers Doomsday,
          // Fuse). A TMDB title shows only when the catalogue
          // really has it playable; the row then fills from the
          // catalogue rule so it is never fake or dead.
          final landed = _catalogueRow(row, items);
          _rowItems[key] = landed;
          _scheduleRebuild();
          pump();
        }).catchError((Object e) {
          flying--;
          _rowBusy.remove(key);
          if (!mounted || !identical(cat, c)) return;
          _rowItems[key] =
              _b(type: row.fbType, word: row.fbWord, skip: row.fbSkip);
          _scheduleRebuild();
          pump();
        });
      }
    }

    pump();
    if (anime.isNotEmpty) {
      var ai = 0;
      void step() {
        if (!mounted || !identical(cat, c) || ai >= anime.length) return;
        final row = anime[ai++];
        final key = _rowKey(chipName, row);
        _rowBusy.remove(key);
        final items = cat!.browseAnime(
            type: row.animeType,
            word: row.animeWord,
            skip: row.animeSkip,
            limit: 24);
        _rowItems[key] = items;
        _scheduleRebuild();
        if (ai < anime.length) {
          SchedulerBinding.instance.scheduleTask(step, Priority.idle);
        }
      }

      SchedulerBinding.instance.scheduleTask(step, Priority.idle);
    }
  }

  /// TMDB row -> catalogue-backed playable cards only. Exact
  /// clean-key match (sourcesFor is key-indexed), type family and
  /// year +-1 guards, at least one hasVideo source and one real
  /// poster candidate (TMDB poster first, website posters are the
  /// card fallbacks). Unmatched TMDB titles (future/no-source)
  /// never show; the row fills to 24 from its catalogue rule,
  /// then type-only catalogue, deduped — every card tap opens
  /// detail with sources.
  List<ShowItem> _catalogueRow(_ShowRow row, List<ShowItem> tmdb) {
    final c = cat;
    if (c == null) return const [];
    final out = <ShowItem>[];
    final seen = <String>{};
    void add(ShowItem item) {
      if (item.sources.isEmpty) return;
      if (!item.sources.any((s) => s.hasVideo)) return;
      final posterOk = !badPoster(item.poster) ||
          item.sources.any((s) => !badPoster(s.poster));
      if (!posterOk) return;
      if (seen.add(item.id)) out.add(item);
    }

    for (final t in tmdb) {
      if (out.length >= 24) break;
      final hits = c.sourcesFor(t.title, year: t.year, type: t.type);
      if (hits.isEmpty) continue;
      final typeOk = t.type == 'movie'
          ? hits.any((s) => s.type == 'movie')
          : hits.any((s) => s.type != 'movie');
      if (!typeOk) continue;
      final ty = int.tryParse(t.year) ?? 0;
      if (ty > 0 &&
          hits.every((s) {
            final sy = int.tryParse(s.year) ?? 0;
            return sy > 0 && (sy - ty).abs() > 1;
          })) {
        continue;
      }
      final first = hits.first;
      add(ShowItem(
        title: first.title,
        year: first.year.isNotEmpty ? first.year : t.year,
        type: first.type,
        // TMDB-first poster; card fallbacks carry every website
        // poster, so a dead/slow TMDB image never blanks the card.
        poster: t.poster,
        season: first.season,
        sources: hits,
        backdrop: t.backdrop,
      ));
    }
    if (out.length < 24) {
      for (final item
          in _b(type: row.fbType, word: row.fbWord, skip: row.fbSkip)) {
        if (out.length >= 24) break;
        add(item);
      }
    }
    if (out.length < 12) {
      final type = row.fbType.isNotEmpty ? row.fbType : row.type;
      for (final item in _b(type: type, skip: row.fbSkip + 24)) {
        if (out.length >= 24) break;
        add(item);
      }
    }
    return out;
  }

  void _note(String text) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
        SnackBar(content: Text(text), behavior: SnackBarBehavior.floating));

  void _open(ShowItem item,
      {String preferredSite = '', bool deepto = false, int episode = 1}) {
    if (item.sources.isEmpty) {
      // TMDB row card (old nfCard): only a real catalogue source
      // may open detail. Exact clean-key + type family + year
      // +-1 when both known, same guard as the platform list.
      final c = cat;
      ShowItem? match;
      if (c != null) {
        for (final f in c.search(item.title, limit: 12)) {
          if (showCleanKey(f.title) != showCleanKey(item.title)) continue;
          final typeOk =
              item.type == 'movie' ? f.type == 'movie' : f.type != 'movie';
          final a = int.tryParse(item.year) ?? 0;
          final b = int.tryParse(f.year) ?? 0;
          if (typeOk && (a == 0 || b == 0 || (a - b).abs() <= 1)) {
            match = f;
            break;
          }
        }
      }
      if (match == null) {
        _note(tr('"{t}" is not in the catalogue yet, no source found.')
            .replaceAll('{t}', item.title));
        return;
      }
      item = ShowItem(
          title: match.title,
          year: match.year.isNotEmpty ? match.year : item.year,
          type: match.type,
          poster: item.poster,
          season: match.season,
          sources: match.sources,
          backdrop: item.backdrop);
    }
    // Deepto exception however opened: a Deepto source in the card means
    // Deepto-first + MLBD/MLSBD backup only (part 14).
    final isDeepto =
        deepto || item.sources.any((s) => s.site == 'deeptoplay');
    Navigator.of(context)
        .push(MaterialPageRoute<void>(
            builder: (_) => ShowDetail(item,
                preferredSite: preferredSite,
                deeptoPlay: isDeepto,
                initialEpisode: episode)))
        .then((_) => loadContinue().then((cw) {
              if (mounted) setState(() => cont = cw);
            }));
  }

  List<ShowItem> _b(
          {String type = '', String site = '', String word = '', int skip = 0}) =>
      cat?.browse(type: type, site: site, word: word, skip: skip, limit: 24) ??
      const [];

  /// Old row heading: title + chevron, tap opens the full grid page
  /// (with its own in-row search) like old Airing Now / Platforms.
  Widget _heading(String text, {VoidCallback? onTap}) => Padding(
        padding: const EdgeInsets.fromLTRB(0, 22, 0, 10),
        child: GestureDetector(
          onTap: onTap,
          behavior: HitTestBehavior.opaque,
          child: Row(children: [
            Expanded(
              child: Text(text,
                  style: const TextStyle(
                      fontSize: 18, fontWeight: FontWeight.w700)),
            ),
            if (onTap != null) const Icon(Icons.chevron_right, size: 20),
          ]),
        ),
      );

  void _openRowPage(String title, List<ShowItem> items) {
    pushOnce(
        context,
        MaterialPageRoute<void>(
            builder: (_) => _RowPage(title, items,
                onOpen: (item) => _open(item,
                    preferredSite:
                        item.sources.isEmpty ? '' : item.sources.first.site))));
  }

  Widget _posterCard(ShowItem item,
      {double width = 120, VoidCallback? onTap}) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final VoidCallback tap = onTap ??
        () => _open(item,
            preferredSite:
                item.sources.isEmpty ? '' : item.sources.first.site);
    return PosterSemantics(
      label: '${item.title}'
          '${item.year.isEmpty ? '' : ', ${item.year}'}'
          '${item.season > 0 ? ', Season ${item.season}' : ''}',
      onTap: tap,
      child: GestureDetector(
      onTap: tap,
      child: SizedBox(
        width: width,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: Stack(children: [
              _posterImage(context, item.poster,
                  width: width,
                  height: width * 1.5,
                  // Row thumb decode cap: 120dp card needs ~240px,
                  // not 342 (faster decode + less memory per row).
                  cacheWidth: 240,
                  fallbacks: [for (final s in item.sources) s.poster]),
              if (item.dub)
                Positioned(
                  left: 6,
                  top: 6,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                        color: Colors.black87,
                        borderRadius: BorderRadius.circular(6)),
                    child: const Text('DUB',
                        style: TextStyle(
                            color: Colors.white,
                            fontSize: 10,
                            fontWeight: FontWeight.w800)),
                  ),
                ),
              // Poster source name is admin-only (old app
              // srcNameOk), live-gated: a plain .value read left
              // the pill on cards built while admin after sign-out
              // (and off after sign-in) until the row rebuilt.
              Positioned(
                left: 6,
                bottom: 6,
                child: ValueListenableBuilder<bool>(
                  valueListenable: adminVerified,
                  builder: (_, bool admin, __) =>
                      admin && item.primarySite.isNotEmpty
                          ? Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                  color: Colors.black54,
                                  borderRadius: BorderRadius.circular(6)),
                              child: Text(item.primarySite,
                                  style: const TextStyle(
                                      color: Colors.white, fontSize: 10)),
                            )
                          : const SizedBox.shrink(),
                ),
              ),
            ]),
          ),
          const SizedBox(height: 6),
          Text(item.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style:
                  const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
          Text(
              // TMDB row card has no catalogue sources yet:
              // never print a fake '0 sources'.
              '${item.year}${item.season > 0 ? ' · Season ${item.season}' : ''}'
              '${item.sources.isEmpty ? '' : ' · ${item.sources.length} sources'}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: muted)),
        ]),
      ),
      ),
    );
  }

  /// Row height for a 120dp poster card: 180 poster + 6 gap +
  /// 2-line title + 1-line meta, text part growing with font size.
  /// Fixed 232 clipped the meta at textScale 1.3 (needs ~243).
  double _rowHeight(BuildContext context) =>
      186 + 46 * fontGrow(context);

  /// Grid aspect from the real cell width: poster is width*1.5
  /// tall, so a fixed 0.52 aspect overflowed whenever the cell was
  /// narrower than the card's fixed 110 width (320/360dp portrait:
  /// cell ~92-104dp, card needed ~215dp, cell gave ~177-200dp).
  double _posterAspect(BuildContext context, int cols, double pad) {
    final cell =
        (MediaQuery.sizeOf(context).width - pad - (cols - 1) * 10) / cols;
    return cell / (cell * 1.5 + 6 + 44 * fontGrow(context));
  }

  double _posterCellWidth(BuildContext context, int cols, double pad) =>
      (MediaQuery.sizeOf(context).width - pad - (cols - 1) * 10) / cols;

  /// Loading row at the exact poster-row height (old skeleton
  /// cards), so a landing row replaces it without page jump.
  Widget _rowSkeleton() {
    final fill = Theme.of(context).colorScheme.onSurface.withValues(alpha: .07);
    return SizedBox(
      height: _rowHeight(context),
      child: ListView.separated(
        addAutomaticKeepAlives: false,
        scrollDirection: Axis.horizontal,
        physics: const NeverScrollableScrollPhysics(),
        itemCount: 6,
        separatorBuilder: (_, __) => const SizedBox(width: 10),
        itemBuilder: (_, __) => SizedBox(
          width: 120,
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Container(
              width: 120,
              height: 180,
              decoration: BoxDecoration(
                  color: fill, borderRadius: BorderRadius.circular(16)),
            ),
            const SizedBox(height: 6),
            Container(
                width: 96,
                height: 12,
                decoration: BoxDecoration(
                    color: fill, borderRadius: BorderRadius.circular(6))),
          ]),
        ),
      ),
    );
  }

  Widget _posterRow(List<ShowItem> items, [String? storeKey]) {
    if (items.isEmpty) return Text(tr('Nothing found'));
    return SizedBox(
      height: _rowHeight(context),
      child: ListView.separated(
        addAutomaticKeepAlives: false,
        key: storeKey == null ? null : PageStorageKey<String>(storeKey),
        scrollDirection: Axis.horizontal,
        cacheExtent: 200,
        itemCount: items.length,
        separatorBuilder: (_, __) => const SizedBox(width: 10),
        itemBuilder: (_, i) {
          // Warm the next posters' disk cache while these show,
          // so a row swipe hits disk instead of the network.
          _prefetchPosters(items, i + 4);
          return RepaintBoundary(child: _posterCard(items[i]));
        },
      ),
    );
  }

  Widget _hero() {
    // Old nfHeroSet: first 10 of Trending Now with an image,
    // rotating slider with dots. TMDB row items carry the w780
    // backdrop old hero used; catalogue browse is only the
    // until-it-lands / Worker-down fallback. A slide needs a
    // usable backdrop OR poster, never a black box (Avengers
    // Doomsday screenshot: poster-only hero went black).
    final trending =
        _rowItems[_rowKey('Trending', _oldRows['Trending']!.first)];
    final items = [
      for (final m
          in (trending != null && trending.isNotEmpty ? trending : _b()))
        if (!badPoster(m.backdrop) || !badPoster(m.poster)) m,
    ].take(10).toList();
    _heroCount = items.length;
    if (items.isEmpty) return const SizedBox(height: 8);
    if (_heroIndex >= items.length) _heroIndex = 0;
    final width = MediaQuery.sizeOf(context).width;
    // Old .nf-hero aspect-ratio 16/10, radius 24; cap on wide screens.
    final height = width > 600 ? 220.0 : (width - 28) * 10 / 16;
    return RepaintBoundary(child: ValueListenableBuilder<int>(
      valueListenable: _heroTick,
      builder: (_, __, ___) => ClipRRect(
      borderRadius: BorderRadius.circular(24),
      child: SizedBox(
        height: height,
        child: Stack(fit: StackFit.expand, children: [
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xFF232733), Color(0xFF0D0E12)]),
            ),
          ),
          Listener(
            onPointerDown: (_) => _heroTouched = DateTime.now(),
            child: PageView.builder(
              controller: _heroPage,
              itemCount: items.length,
              onPageChanged: (i) {
                _heroIndex = i;
                _heroTick.value = i;
              },
              itemBuilder: (_, i) {
                final m = items[i];
                return PosterSemantics(
                  label: m.title,
                  onTap: () => _open(m),
                  excludeChild: false,
                  child: GestureDetector(
                    onTap: () => _open(m),
                    child: Stack(fit: StackFit.expand, children: [
                      // Slow Ken Burns zoom on the visible slide,
                      // like the old hero animation.
                      TweenAnimationBuilder<double>(
                        // Stable key: the index in the key restarted
                        // (and rebuilt) every built slide's zoom on
                        // each auto-advance.
                        key: ValueKey('hero-zoom-$i'),
                        tween: Tween(
                            begin: 1.0, end: i == _heroIndex ? 1.08 : 1.0),
                        duration: const Duration(seconds: 4),
                        curve: Curves.easeOut,
                        // RepaintBoundary inside the transform: the
                        // 4s zoom then moves a cached layer instead
                        // of resampling the 780px backdrop every
                        // frame at 120Hz.
                        builder: (_, scale, child) => Transform.scale(
                            scale: scale,
                            child: RepaintBoundary(child: child)),
                        child: _posterImage(
                            context,
                            !badPoster(m.backdrop) ? m.backdrop : m.poster,
                            cacheWidth: 780,
                            fallbacks: [
                              m.poster,
                              for (final src in m.sources) src.poster
                            ]),
                      ),
                      const DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              stops: [0.42, 1.0],
                              colors: [Colors.transparent, Color(0xE608090C)]),
                        ),
                      ),
                      Positioned(
                        left: 16,
                        right: 16,
                        bottom: 22,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            // Old nfSlide small line: MOVIE · year.
                            // Poster source name stays admin-only.
                            ValueListenableBuilder<bool>(
                              valueListenable: adminVerified,
                              builder: (_, bool admin, __) => Text(
                                  '${m.type == 'tv' ? 'SERIES' : 'MOVIE'}'
                                  '${m.year.isEmpty ? '' : ' · ${m.year}'}'
                                  '${admin && m.primarySite.isNotEmpty ? ' · ${m.primarySite}' : ''}',
                                  style: const TextStyle(
                                      color: Colors.white70, fontSize: 12)),
                            ),
                            const SizedBox(height: 4),
                            Text(m.title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 22,
                                    height: 1.15,
                                    fontWeight: FontWeight.w800,
                                    shadows: [
                                      Shadow(
                                          color: Colors.black54,
                                          blurRadius: 8,
                                          offset: Offset(0, 2))
                                    ])),
                            const SizedBox(height: 8),
                            FilledButton(
                                style: FilledButton.styleFrom(
                                    backgroundColor: Colors.white,
                                    foregroundColor: Colors.black),
                                onPressed: () => _open(m),
                                child: Text(tr('Details'))),
                          ],
                        ),
                      ),
                    ]),
                  ),
                );
              },
            ),
          ),
          if (items.length > 1)
            Positioned(
              left: 0,
              right: 0,
              bottom: 8,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  for (var i = 0; i < items.length; i++)
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 300),
                      margin: const EdgeInsets.symmetric(horizontal: 3),
                      width: i == _heroIndex ? 18 : 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: i == _heroIndex
                            ? Colors.white
                            : Colors.white38,
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                ],
              ),
            ),
        ]),
      ),
      ),
    ));
  }

  Future<void> _openPlatform(String name) async {
    final c = cat;
    if (c == null) return;
    // Ullu/ALTT/Kooku/PrimeShots: adult platforms, 18+ gate first
    // (part 27); their titles come from the gated adult lane.
    // Gate state is read for every platform: with 18+ on,
    // adult-flagged titles also belong on their own platform
    // page (Hoichoi/Netflix/Prime), not nowhere.
    // Gate truly open (18+ ON + PIN entered), not the raw pref:
    // reading adult18 alone let a PIN-locked user straight into
    // Ullu/ALTT titles and adult-flagged rows on other platforms.
    final adult = AdultGate.open;
    if (_adultPlatformOrder.contains(name) && !adult) {
      _note(AdultGate.enabled.value
          ? tr('{name} is an 18+ platform — enter the PIN in the Adult tab')
              .replaceAll('{name}', name)
          : tr('{name} is an 18+ platform — turn on Adult 18+ in Settings')
              .replaceAll('{name}', name));
      return;
    }
    // Adult Platforms are Pordax live-fetch only; the old catalogue
    // adultSources/platformItems surfacing for Indian OTT is gone.
    final (String, String)? pordax = _adultPlatformPordax[name];
    if (pordax != null) {
      if (!mounted) return;
      pushOnce(
          context,
          MaterialPageRoute<void>(
              builder: (_) => PordaxTitlesScreen(
                    title: name,
                    section: pordax.$1,
                    platform: pordax.$2,
                  )));
      return;
    }
    final items = c.platformItems(name, adult: adult);
    if (!mounted) return;
    pushOnce(context, MaterialPageRoute<void>(
        builder: (_) => _PlatformPage(name, items, c,
            deepto: name == 'Deepto Play')));
  }

  /// Old platform tile: square logo box with the name under it.
  /// Exact OTT_LIST logos (49/49) from platform-logos.js; letter
  /// placeholder only if a logo is somehow missing, never a poster.
  // Decoded logo bytes cached by name: _platformLogo base64-decoded
  // on every build and Image.memory got a fresh Uint8List each
  // time, so the image cache missed and re-decoded all visible
  // logos on every chip tap / hero tick. Same bytes instance =
  // cache hit.
  static final Map<String, Uint8List> _logoBytes = {};

  Widget _platformLogo(String name) {
    // Vivamax/TBONX are not in platform-logos.js; their exact logo
    // is in indian-logos.js (VivaMax.net / TBONX) once loaded.
    String data = platformLogos[name] ?? '';
    if (data.isEmpty) {
      data = JavCatalogue.instance.indianLogoFor(name);
      if (data.isEmpty && name == 'Vivamax') {
        data = JavCatalogue.instance.indianLogoFor('VivaMax.net');
      }
    }
    // Exact logo seated as an http URL (not data:): the data-only
    // branch lettered Vivamax/TBONX forever even with the logo
    // present. Direct -> Worker proxy chain, letter only on fail.
    if (data.startsWith('http')) {
      return Image(
        image: ResizeImage(
          RacingDiskImage(<DiskImage>[
            DiskImage(data, headers: imageHeadersFor(data)),
            DiskImage(workerImgProxy(data)),
          ]),
          width: 240,
        ),
        width: double.infinity,
        height: double.infinity,
        fit: BoxFit.cover,
        alignment: Alignment.center,
        errorBuilder: (BuildContext c, Object e, StackTrace? st) =>
            Center(child: Text(name[0].toUpperCase(),
                style: const TextStyle(
                    fontSize: 24, fontWeight: FontWeight.w800))),
      );
    }
    final int comma = data.indexOf(',');
    if (data.startsWith('data:') && comma > 0) {
      try {
        final bytes = _logoBytes[name] ??=
            base64Decode(data.substring(comma + 1));
        return Image.memory(bytes,
            width: double.infinity,
            height: double.infinity,
            // 144px square full-bleed tile: cover fills the box
            // edge-to-edge like old app (contain+padding left
            // white/glass margins, Ruposh 2026-12-23 23:55).
            fit: BoxFit.cover,
            alignment: Alignment.center,
            cacheWidth: 240,
            errorBuilder: (BuildContext c, Object e, StackTrace? st) =>
                Center(child: Text(name[0].toUpperCase(),
                    style: const TextStyle(
                        fontSize: 24, fontWeight: FontWeight.w800))));
      } catch (_) {}
    }
    return Center(
        child: Text(name[0].toUpperCase(),
            style:
                const TextStyle(fontSize: 24, fontWeight: FontWeight.w800)));
  }

  Widget _platformChip(String name) => SizedBox(
        width: 80,
        child: GestureDetector(
          onTap: () => _openPlatform(name),
          child: Column(children: [
            // SQUARE logo box, logo fills it edge-to-edge (old
            // app): zero padding + cover + rounded clip. The 6px
            // padding was the white/empty margin Ruposh saw.
            Glass(
              radius: 18,
              padding: EdgeInsets.zero,
              child: AspectRatio(
                aspectRatio: 1,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(18),
                  child: _platformLogo(name),
                ),
              ),
            ),
            const SizedBox(height: 4),
            Text(name,
                maxLines: 1,
                textAlign: TextAlign.center,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11)),
          ]),
        ),
      );

  void _openPlatformsPage() {
    // Old otGridOpen: one Platforms grid. Adult platforms and
    // the Indian Platforms entry at the very bottom appear only
    // with 'I am above 18' truly open, live (gate listeners
    // below), hidden completely when OFF.
    final main = [
      for (final n in platformNames)
        if (!adultPlatforms.contains(n)) n,
    ];
    // Vivamax, TBONX, Ullu, ALTT, Kooku, PrimeShots (exact order).
    const adultNames = _adultPlatformOrder;
    // Exact Vivamax/TBONX logos live in indian-logos.js. The grid
    // built before the catalogue finished loading kept the V/T
    // letter tiles forever: rebuild the route when load lands.
    bool logoWait = false;
    Widget grid(List<String> names) => GridView.builder(
          addAutomaticKeepAlives: false,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          padding: const EdgeInsets.all(14),
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 3,
            mainAxisSpacing: 14,
            crossAxisSpacing: 14,
            childAspectRatio: 0.85,
          ),
          itemCount: names.length,
          itemBuilder: (_, i) => Align(child: _platformChip(names[i])),
        );
    pushOnce(
        context,
        MaterialPageRoute<void>(
            builder: (pageContext) => Scaffold(
                  appBar: AppBar(title: Text(tr('Platforms'))),
                  body: StatefulBuilder(
                      builder: (BuildContext routeCtx, StateSetter setRoute) {
                    if (!logoWait) {
                      logoWait = true;
                      JavCatalogue.instance.load().then((_) {
                        if (routeCtx.mounted) setRoute(() {});
                      });
                    }
                    return ValueListenableBuilder<int>(
                    valueListenable: AdultGate.unlockTick,
                    builder: (_, __, ___) => ValueListenableBuilder<bool>(
                      valueListenable: AdultGate.enabled,
                      builder: (_, __, ___) => ListView(children: [
                        grid(main),
                        if (AdultGate.open && adultNames.isNotEmpty) ...[
                          Padding(
                            padding: const EdgeInsets.fromLTRB(14, 8, 14, 0),
                            child: Text(tr('Adult platforms'),
                                style: const TextStyle(
                                    fontSize: 18, fontWeight: FontWeight.w700)),
                          ),
                          grid(adultNames),
                        ],
                        // Indian Platforms: bottom of Platforms,
                        // 18+ only.
                        if (AdultGate.open)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(14, 8, 14, 24),
                            child: Glass(
                              onTap: () => pushOnce(
                                  pageContext,
                                  MaterialPageRoute<void>(
                                      builder: (_) =>
                                          const IndianPlatformsScreen())),
                              child: Row(children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 7, vertical: 3),
                                  decoration: BoxDecoration(
                                      color: const Color(0xFFFF2E63),
                                      borderRadius: BorderRadius.circular(7)),
                                  child: const Text('18+',
                                      style: TextStyle(
                                          color: Colors.white,
                                          fontSize: 11,
                                          fontWeight: FontWeight.w800)),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Text(tr('Indian Platforms'),
                                      style: const TextStyle(
                                          fontWeight: FontWeight.w700)),
                                ),
                                const Icon(Icons.chevron_right),
                              ]),
                            ),
                          ),
                      ]),
                    ),
                    );
                  }),
                )));
  }

  /// Old coloured chip pill (flame Trending, amber Movies, ...).
  Widget _chipPill(String name) {
    final (icon, color) = switch (name) {
      'Trending' => (Icons.local_fire_department, Colors.deepOrange),
      'Movies' => (Icons.movie_outlined, Colors.amber),
      'Series' => (Icons.tv_outlined, Colors.deepPurple),
      'Anime' => (Icons.animation, Colors.pink),
      'Asian' => (Icons.language, Colors.orange),
      'Drama Rush' => (Icons.bolt, Colors.deepOrange),
      'Deshi' => (Icons.flag_outlined, Colors.green),
      _ => (Icons.grid_view_outlined, Colors.blue),
    };
    final selected = chip == name;
    return GestureDetector(
      onTap: () {
        if (name != chip) {
          // Tapping the selected chip rebuilt the whole page.
          setState(() => chip = name);
          _loadRows(name);
        }
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        decoration: BoxDecoration(
          color: selected
              ? color
              : Theme.of(context)
                  .colorScheme
                  .onSurface
                  .withValues(alpha: .08),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon,
              size: 16,
              color: selected ? Colors.white : color),
          const SizedBox(width: 6),
          Text(name,
              style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: selected ? Colors.white : null)),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    _tabVisible = TickerMode.valuesOf(context).enabled;
    final pad = MediaQuery.paddingOf(context);
    if (error != null) {
      return Center(
          child: TextButton(onPressed: _load, child: Text('$error\nRetry')));
    }
    if (cat == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final String sKey = '${identityHashCode(cat)}|${query.trim()}|$searchKind';
    if (_searchKey != sKey) {
      _searchKey = sKey;
      final found =
          query.trim().isEmpty ? const <ShowItem>[] : cat!.search(query);
      // Old search-kind dropdown: Anime keeps only anime-source
      // cards; adult kinds never search the Show catalogue here,
      // they route through the gated Adult hub (see dropdown).
      _searchCache = switch (searchKind) {
        'Anime' => [
            for (final i in found)
              if (i.sources.any((x) => x.isAnime)) i
          ],
        // Adult web series = Pordax live search (inline below),
        // never Show catalogue adult-lane rows.
        'Adult Web Series' ||
        'JAV' ||
        'Adult Content' =>
          const <ShowItem>[],
        _ => found,
      };
    }
    final results = _searchCache;
    // Adult-platform continue entries stay hidden while the gate is
    // OFF or PIN-locked (title + poster would leak on the Show tab).
    final visibleCont = AdultGate.open
        ? cont
        : [
            for (final e in cont)
              if (!adultPlatforms
                  .any((p) => p.toLowerCase() == e.site.toLowerCase()))
                e
          ];
    // CustomScrollView + SliverGrid: the search GridView was
    // shrinkWrap inside a ListView, building all 60 poster cards
    // (and decoding 60 posters) on every keystroke.
    return CustomScrollView(
      cacheExtent: 600,
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(14, pad.top + 14, 14, 0),
          sliver: SliverList.list(children: [
        Row(children: [
          const Expanded(
            child: Text('Show',
                style: TextStyle(fontSize: 30, fontWeight: FontWeight.w800)),
          ),
          IconButton(
            tooltip: 'Downloads',
            icon: const Icon(Icons.download_outlined),
            onPressed: () => pushOnce(context,
                MaterialPageRoute<void>(
                    builder: (_) => const DownloadsScreen())),
          ),
          IconButton(
            tooltip: 'Search',
            icon: Icon(searchOpen ? Icons.close : Icons.search),
            onPressed: () => setState(() {
              searchOpen = !searchOpen;
              if (!searchOpen) {
                query = '';
                searchBox.clear();
              }
            }),
          ),
        ]),
        if (searchOpen || query.trim().isNotEmpty) ...[
          const SizedBox(height: 10),
          Row(children: [
            Expanded(
              child: TextField(
                controller: searchBox,
                autofocus: searchOpen,
                textInputAction: TextInputAction.search,
                onSubmitted: (v) {
                  // Stay on Show: the scope search runs inline
                  // below, for every kind.
                  _searchDebounce?.cancel();
                  setState(() => query = v.trim());
                },
                // Debounced: cat.search scans every catalogue source
                // synchronously in build, so each keystroke paid a full
                // scan for a query the next keystroke replaced (typing
                // lag). 180 ms still feels instant; clear is immediate.
                onChanged: (v) {
                  _searchDebounce?.cancel();
                  if (v.trim().isEmpty) {
                    if (query.isNotEmpty || v.isEmpty) {
                      setState(() => query = '');
                    }
                    return;
                  }
                  if (query.isEmpty && v.length == 1) setState(() {});
                  _searchDebounce =
                      Timer(const Duration(milliseconds: 180), () {
                    if (mounted && query != v) setState(() => query = v);
                  });
                },
                decoration: InputDecoration(
                  hintText: switch (searchKind) {
                    'JAV' => 'Search JAV code, actress, studio…',
                    'Adult Content' => 'Search adult content…',
                    'Adult Web Series' => 'Search adult web series…',
                    'Anime' => 'Search anime…',
                    _ => 'Search movies, series…',
                  },
                  prefixIcon: const Icon(Icons.search),
                  suffixIcon: searchBox.text.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () {
                            _searchDebounce?.cancel();
                            setState(() {
                              query = '';
                              searchBox.clear();
                            });
                          }),
                ),
              ),
            ),
            const SizedBox(width: 8),
            // Old kind dropdown next to the search box.
            PopupMenuButton<String>(
              initialValue: searchKind,
              onSelected: (kind) {
                // Picking a kind only sets the scope; it never
                // leaves the Show page. Adult kinds still need
                // the gate open before their results can show.
                if ((kind == 'JAV' ||
                        kind == 'Adult Content' ||
                        kind == 'Adult Web Series') &&
                    !AdultGate.open) {
                  _note(AdultGate.enabled.value
                      ? tr('Enter the PIN in the Adult tab')
                      : tr('Turn on Adult 18+ in Settings'));
                  return;
                }
                setState(() {
                  searchKind = kind;
                  query = searchBox.text.trim();
                });
              },
              itemBuilder: (_) => [
                for (final k in const [
                  'Movie / Series', 'Anime', 'JAV', 'Adult Content',
                  'Adult Web Series',
                ])
                  PopupMenuItem(value: k, child: Text(k)),
              ],
              child: Chip(
                label: Text(searchKind, style: const TextStyle(fontSize: 12)),
                avatar: const Icon(Icons.arrow_drop_down, size: 18),
              ),
            ),
          ]),
        ],
          ]),
        ),
        if (query.trim().isNotEmpty) ...[
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            sliver: SliverToBoxAdapter(
                child: _heading('Results: ${query.trim()}')),
          ),
          if ((searchKind == 'JAV' ||
                  searchKind == 'Adult Content' ||
                  searchKind == 'Adult Web Series') &&
              AdultGate.open) ...[
            // Kick the inline search once per kind+query; results
            // land here on Show, 2 per row, 16:9 like the hub.
            if (_adultKey !=
                '$searchKind|${query.trim().toLowerCase()}')
              SliverToBoxAdapter(
                  child: Builder(builder: (_) {
                WidgetsBinding.instance.addPostFrameCallback(
                    (_) => _runAdultSearch(searchKind, query.trim()));
                return const SizedBox.shrink();
              })),
            if ((searchKind == 'Adult Web Series'
                    ? _pordaxResults.isEmpty && _adultResults.isEmpty
                    : _adultResults.isEmpty))
              SliverPadding(
                padding: EdgeInsets.fromLTRB(14, 0, 14, pad.bottom + 16),
                sliver: SliverToBoxAdapter(
                    child: _adultBusy
                        ? const Center(
                            child: Padding(
                                padding: EdgeInsets.all(24),
                                child: CircularProgressIndicator()))
                        : Text(tr('Nothing found'))),
              )
            else
              SliverPadding(
                padding: EdgeInsets.fromLTRB(14, 0, 14, pad.bottom + 16),
                sliver: SliverGrid(
                  gridDelegate:
                      const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 2,
                          mainAxisSpacing: 12,
                          crossAxisSpacing: 10,
                          childAspectRatio: 1.18),
                  delegate: SliverChildBuilderDelegate(
                    (_, i) {
                      if (searchKind == 'Adult Web Series' &&
                          i >= _adultResults.length) {
                        return PordaxCard(
                            post: _pordaxResults[i - _adultResults.length]);
                      }
                      final it = _adultResults[i];
                      return GestureDetector(
                        onTap: () => pushOnce(
                            context,
                            MaterialPageRoute<void>(
                                builder: (_) =>
                                    JavDetailScreen(item: it))),
                        child: Column(
                            crossAxisAlignment:
                                CrossAxisAlignment.start,
                            children: [
                              AspectRatio(
                                aspectRatio: 16 / 9,
                                child: ClipRRect(
                                  borderRadius:
                                      BorderRadius.circular(12),
                                  child: _posterImage(context, it.poster,
                                      fallbacks: [
                                        if (it.posterAlt.isNotEmpty)
                                          it.posterAlt
                                      ]),
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                  it.code.isNotEmpty
                                      ? '${it.code} · ${it.title}'
                                      : it.title,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600)),
                            ]),
                      );
                    },
                    childCount: searchKind == 'Adult Web Series'
                        ? _adultResults.length + _pordaxResults.length
                        : _adultResults.length,
                    addAutomaticKeepAlives: false,
                  ),
                ),
              ),
          ] else if (results.isEmpty)
            SliverPadding(
              padding: EdgeInsets.fromLTRB(14, 0, 14, pad.bottom + 16),
              sliver: SliverToBoxAdapter(child: Text(tr('Nothing found'))),
            )
          else
            SliverPadding(
              padding: EdgeInsets.fromLTRB(14, 0, 14, pad.bottom + 16),
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: gridCols(context, target: 115),
                    mainAxisSpacing: 12,
                    crossAxisSpacing: 10,
                    childAspectRatio: _posterAspect(
                        context, gridCols(context, target: 115), 28)),
                delegate: SliverChildBuilderDelegate(
                  (_, i) {
                    _prefetchPosters(results, i + 9);
                    return RepaintBoundary(
                        child: _posterCard(results[i],
                            width: _posterCellWidth(
                                context, gridCols(context, target: 115), 28)));
                  },
                  childCount: results.length,
                  addAutomaticKeepAlives: false,
                ),
              ),
            ),
        ] else ...[
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 0),
            sliver: SliverList.list(children: [
          const SizedBox(height: 12),
          _hero(),
          if (visibleCont.isNotEmpty) ...[
            _heading('Continue watching'),
            SizedBox(
              height: _rowHeight(context),
              child: ListView.separated(
                addAutomaticKeepAlives: false,
                scrollDirection: Axis.horizontal,
                cacheExtent: 280,
                itemCount: visibleCont.length,
                separatorBuilder: (_, __) => const SizedBox(width: 10),
                itemBuilder: (_, i) {
                  final entry = visibleCont[i];
                  final String cKey =
                      '${identityHashCode(cat)}|${entry.title}|'
                      '${entry.type}|${entry.season}';
                  if (_contCache.containsKey(cKey)) {
                    final cached = _contCache[cKey];
                    if (cached == null) return const SizedBox(width: 10);
                    return _posterCard(cached,
                        onTap: () => _open(cached,
                            preferredSite: entry.site,
                            episode: entry.episode));
                  }
                  final found = cat!.search(entry.title, limit: 12);
                  // Resume the saved title/season/episode/site, not
                  // whatever search ranks first at Ep 1: the entry
                  // stored all four and none of them were used.
                  ShowItem? match;
                  for (final f in found) {
                    if (showCleanKey(f.title) !=
                        showCleanKey(entry.title)) {
                      continue;
                    }
                    if (f.type == entry.type &&
                        (entry.season == 0 || f.season == entry.season)) {
                      match = f;
                      break;
                    }
                    match ??= f;
                  }
                  _contCache[cKey] = match;
                  if (match == null) return const SizedBox(width: 10);
                  final item = match;
                  return _posterCard(item,
                      onTap: () => _open(item,
                          preferredSite: entry.site,
                          episode: entry.episode));
                },
              ),
            ),
          ],
          _heading('Platforms', onTap: _openPlatformsPage),
          // One Platforms strip like old otSection: 2 rows, Indian
          // platforms inside it (no separate Indian Platforms row).
          // Adult platforms (Ullu/ALTT/Kooku/PrimeShots) join only
          // when the 18+ gate is truly open, and re-gate live.
          ValueListenableBuilder<int>(
            valueListenable: AdultGate.unlockTick,
            builder: (_, __, ___) => ValueListenableBuilder<bool>(
              valueListenable: AdultGate.enabled,
              builder: (_, __, ___) {
                final names = <String>[
                  for (final n in platformNames)
                    if (!adultPlatforms.contains(n)) n,
                  if (AdultGate.open) ..._adultPlatformOrder,
                ];
                // Old otSection marquee: split in half, row 1
                // left-to-right 22px/s, row 2 right-to-left
                // 24px/s (data-d -1/1, data-v 22/24), looping.
                final int half = (names.length + 1) ~/ 2;
                return Column(children: [
                  for (int row = 0; row < 2; row++)
                    _FadeMarquee(
                      direction: row == 0 ? -1 : 1,
                      speed: row == 0 ? 22 : 24,
                      itemCount: row == 0 ? half : names.length - half,
                      itemBuilder: (_, i) => Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child:
                            _platformChip(names[row == 0 ? i : half + i]),
                      ),
                    ),
                  // Indian Platforms at the bottom of the Show
                  // Platforms strip, ONLY with 'I am above 18'
                  // truly open; hidden completely when OFF.
                  if (AdultGate.open) ...[
                    const SizedBox(height: 10),
                    Glass(
                      onTap: () => pushOnce(
                          context,
                          MaterialPageRoute<void>(
                              builder: (_) =>
                                  const IndianPlatformsScreen())),
                      child: Row(children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 7, vertical: 3),
                          decoration: BoxDecoration(
                              color: const Color(0xFFFF2E63),
                              borderRadius: BorderRadius.circular(7)),
                          child: const Text('18+',
                              style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w800)),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(tr('Indian Platforms'),
                              style: const TextStyle(
                                  fontWeight: FontWeight.w700)),
                        ),
                        const Icon(Icons.chevron_right),
                      ]),
                    ),
                  ],
                ]);
              },
            ),
          ),
          const SizedBox(height: 14),
          Glass(
            onTap: () => pushOnce(context, 
                MaterialPageRoute<void>(builder: (_) => const AiScreen())),
            child: const Row(children: [
              Icon(Icons.auto_awesome),
              SizedBox(width: 12),
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text("Let's ask AI!",
                          style: TextStyle(fontWeight: FontWeight.w700)),
                      Text(
                          'Not sure which movie, series or anime to watch?',
                          style: TextStyle(fontSize: 12)),
                    ]),
              ),
              Icon(Icons.chevron_right),
            ]),
          ),
          const SizedBox(height: 14),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(children: [
              for (final name in _chips)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: _chipPill(name),
                ),
            ]),
          ),
            ]),
          ),
          if (chip == 'Drama Rush')
            SliverPadding(
              padding: EdgeInsets.fromLTRB(14, 0, 14, pad.bottom + 16),
              sliver: const SliverToBoxAdapter(child: DramaRushSection()),
            )
          else
            // Gate listener: Hentai tile (Anime end) and the
            // include_adult row keys follow 'I am above 18'
            // live, hidden completely while OFF/PIN-locked.
            // Rows are a lazy sliver list: the old single Column
            // built every poster row of the chip at once (slow
            // chip switch, janky scroll on long pages).
            ListenableBuilder(
              listenable: Listenable.merge(<Listenable>[
                AdultGate.unlockTick,
                AdultGate.enabled,
              ]),
              builder: (_, __) {
                // Rows for a fresh gate state load on demand.
                WidgetsBinding.instance
                    .addPostFrameCallback((_) => _loadRows(chip));
                final rows = _oldRows[chip] ?? const <_ShowRow>[];
                final anyLoaded = rows.any((r) =>
                    (_rowItems[_rowKey(chip, r)] ?? const []).isNotEmpty);
                final allLoaded = rows.every(
                    (r) => _rowItems.containsKey(_rowKey(chip, r)));
                // Visible rows only, built lazily by index: the
                // old parts list constructed EVERY row widget
                // (each with its horizontal ListView) on every
                // rebuild, so a row landing / gate tick rebuilt
                // 20+ rows and scroll frames stuck (video jank).
                final List<_ShowRow> visibleRows = <_ShowRow>[
                  for (final row in rows)
                    if (_rowItems[_rowKey(chip, row)] == null ||
                        _rowItems[_rowKey(chip, row)]!.isNotEmpty)
                      row,
                ];
                Widget rowWidget(_ShowRow row) {
                  final List<ShowItem>? items =
                      _rowItems[_rowKey(chip, row)];
                  if (items == null) {
                    return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _heading(row.name),
                          _rowSkeleton(),
                        ]);
                  }
                  return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _heading(row.name,
                            onTap: () =>
                                _openRowPage(row.name, items)),
                        _posterRow(
                            items, 'showrow:$chip:${row.name}'),
                      ]);
                }

                final List<Widget> tail = <Widget>[
                  if (allLoaded && !anyLoaded)
                    Padding(
                      padding: const EdgeInsets.only(top: 24),
                      child: Text(tr('Nothing found')),
                    ),
                  // Old Anime end: Hentai tile, 18+ only,
                  // after every anime row (nf-hentai).
                  if (chip == 'Anime' && AdultGate.open)
                    Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SizedBox(height: 22),
                          Glass(
                            onTap: () => pushOnce(
                                context,
                                MaterialPageRoute<void>(
                                    builder: (_) =>
                                        const GenericAdultScreen(
                                            title: 'Hentai',
                                            sites: hentaiSites))),
                            child: Row(children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 7, vertical: 3),
                                decoration: BoxDecoration(
                                    color: const Color(0xFFFF2E63),
                                    borderRadius: BorderRadius.circular(7)),
                                child: const Text('18+',
                                    style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 11,
                                        fontWeight: FontWeight.w800)),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(tr('Hentai'),
                                    style: const TextStyle(
                                        fontWeight: FontWeight.w700)),
                              ),
                              const Icon(Icons.chevron_right),
                            ]),
                          ),
                        ]),
                ];
                return SliverPadding(
                  padding: EdgeInsets.fromLTRB(14, 0, 14, pad.bottom + 16),
                  sliver: SliverList.builder(
                    addAutomaticKeepAlives: false,
                    itemCount: visibleRows.length + tail.length,
                    // Keyed by row identity: a row that loads
                    // empty leaves the list and must not hand its
                    // horizontal scroll state to the next row.
                    itemBuilder: (_, i) => i < visibleRows.length
                        ? KeyedSubtree(
                            key: ValueKey<String>(
                                'showrow:$chip:${visibleRows[i].name}'),
                            child: rowWidget(visibleRows[i]))
                        : tail[i - visibleRows.length],
                  ),
                );
              },
            ),
        ],
      ],
    );
  }
}

/// Full grid page for one Show row (old heading-chevron page):
/// title, "Search in <row>" filter, poster grid.
class _RowPage extends StatefulWidget {
  const _RowPage(this.title, this.items, {required this.onOpen});
  final String title;
  final List<ShowItem> items;
  final void Function(ShowItem) onOpen;
  @override
  State<_RowPage> createState() => _RowPageState();
}

class _RowPageState extends State<_RowPage> {
  String filter = '';
  @override
  Widget build(BuildContext context) {
    final q = showNorm(filter);
    final shown = q.isEmpty
        ? widget.items
        : [
            for (final i in widget.items)
              if (showNorm(i.title).contains(q)) i
          ];
    final cols = gridCols(context, target: 115);
    final cell =
        (MediaQuery.sizeOf(context).width - 28 - (cols - 1) * 10) / cols;
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
          child: TextField(
            onChanged: (v) => setState(() => filter = v.trim()),
            decoration: InputDecoration(
              hintText: 'Search in ${widget.title}',
              prefixIcon: const Icon(Icons.search),
              isDense: true,
            ),
          ),
        ),
        Expanded(
          child: shown.isEmpty
              ? Center(child: Text(tr('Nothing found')))
              : GridView.builder(
                  addAutomaticKeepAlives: false,
                  cacheExtent: 600,
                  padding: const EdgeInsets.all(14),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: cols,
                    mainAxisSpacing: 12,
                    crossAxisSpacing: 10,
                    childAspectRatio:
                        cell / (cell * 1.5 + 6 + 44 * fontGrow(context)),
                  ),
                  itemCount: shown.length,
                  itemBuilder: (_, i) {
                    final item = shown[i];
                    return RepaintBoundary(
                      child: PosterSemantics(
                        label: item.title,
                        onTap: () => widget.onOpen(item),
                        child: GestureDetector(
                          onTap: () => widget.onOpen(item),
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(14),
                                  child: _posterImage(context, item.poster,
                                      width: cell,
                                      height: cell * 1.5,
                                      cacheWidth: 240,
                                      fallbacks: [
                                        for (final x in item.sources) x.poster
                                      ]),
                                ),
                                const SizedBox(height: 6),
                                Text(item.title,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600)),
                                Text(
                                    '${item.year}'
                                    '${item.sources.isEmpty ? '' : ' · ${item.sources.length} sources'}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 11)),
                              ]),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ]),
    );
  }
}

/// Platform page (parts 25-27). Catalogue/static items show at once;
/// Deepto Play then appends its live API catalogue, and a 0-row
/// platform (Disney+, Max, Hulu, iScreen, ~30 listed) falls back to
/// the TMDB provider list through the Worker instead of a dead empty
/// page. Provider-only items carry no source: tapping one searches
/// the catalogue and says honestly when no source exists. Adult
/// platforms (Ullu/ALTT/Kooku/PrimeShots) never use the provider
/// fallback; Kooku has 0 catalogue rows and says so.
class _PlatformPage extends StatefulWidget {
  const _PlatformPage(this.name, this.items, this.cat,
      {this.deepto = false});
  final String name;
  final List<ShowItem> items;
  final ShowCatalogue cat;
  final bool deepto;
  @override
  State<_PlatformPage> createState() => _PlatformPageState();
}

class _PlatformPageState extends State<_PlatformPage> {
  late List<ShowItem> items;
  bool loadingMore = false;
  String note = '';
  String filter = '';

  @override
  void initState() {
    super.initState();
    items = List.of(widget.items);
    loadingMore = widget.deepto ||
        (items.isEmpty && !adultPlatforms.contains(widget.name));
    _loadMore();
  }

  Future<void> _loadMore() async {
    try {
      await _loadMoreInner();
    } catch (e) {
      // A thrown fetch used to leave loadingMore true forever: spinner
      // stuck, retry button hidden, page dead until re-opened.
      debugPrint('Platform load failed: $e');
      if (mounted) {
        setState(() {
          loadingMore = false;
          note = tr('Could not load. Try again.');
        });
      }
    }
  }

  Future<void> _loadMoreInner() async {
    if (widget.deepto) {
      if (!loadingMore) setState(() => loadingMore = true);
      final live = await fetchDeeptoLiveSources();
      if (!mounted) return;
      final have = {
        for (final i in items) '${showCleanKey(i.title)}|${i.type}|${i.season}',
      };
      // Live exact route must also UPGRADE a static card already on
      // the page (14 static rows are search-page only): skipping
      // known titles left those cards search-only forever, with no
      // episode total, even though Deepto's API had the exact page.
      // First live row wins per key: a map literal kept the LAST
      // same-key route (remake/duplicate) as the upgrade source.
      final liveByKey = <String, ShowSource>{};
      for (final s in live) {
        liveByKey.putIfAbsent('${s.key}|${s.type}|${s.season}', () => s);
      }
      items = [
        for (final i in items)
          if (liveByKey['${showCleanKey(i.title)}|${i.type}|${i.season}']
              case final liveSource?)
            ShowItem(
              title: i.title,
              year: i.year.isNotEmpty ? i.year : liveSource.year,
              type: i.type,
              poster: liveSource.poster, // Deepto's own, fresher
              season: i.season,
              sources: [
                liveSource,
                for (final x in i.sources)
                  if (x.site == 'movielinkbd' || x.site == 'mlsbd') x,
              ],
            )
          else
            i,
      ];
      final extra = <ShowItem>[];
      for (final s in live) {
        final k = '${s.key}|${s.type}|${s.season}';
        if (!have.add(k)) continue;
        // Deepto-first + MLBD/MLSBD backup only (part 14).
        final merged = widget.cat.sourcesFor(s.title,
            year: s.year, type: s.type, season: s.season, deeptoPlay: true);
        extra.add(ShowItem(
          title: s.title,
          year: s.year,
          type: s.type,
          poster: s.poster,
          season: s.season,
          // Live exact route replaces any static/search-only Deepto
          // row for the same title; backup stays MLBD/MLSBD.
          sources: [
            s,
            for (final x in merged)
              if (x.site != 'deeptoplay') x,
          ],
        ));
      }
      setState(() {
        items = [...items, ...extra];
        loadingMore = false;
        note = live.isEmpty
            ? tr('Deepto live catalogue did not arrive, showing the static list.')
            : '';
      });
      return;
    }
    if (items.isEmpty && !adultPlatforms.contains(widget.name)) {
      if (!loadingMore) setState(() => loadingMore = true);
      final provider = await providerItems(widget.name);
      if (!mounted) return;
      setState(() {
        items = provider;
        loadingMore = false;
        note = provider.isEmpty
            ? ''
            : tr('No tagged titles in the catalogue — showing the TMDB provider list. Tap a title to search catalogue sources.');
      });
    }
  }

  List<ShowItem>? _shownCache;
  String _shownKey = '';
  List<ShowItem>? _normSrc;
  List<String> _normTitles = const [];
  List<ShowItem> get _shown {
    // Cached: build + every grid row read this, an uncached filter
    // over 1500 platform titles ran per row.
    final key = '$filter|${identityHashCode(items)}|${items.length}';
    if (_shownKey == key && _shownCache != null) return _shownCache!;
    _shownKey = key;
    // showNorm both sides: 'amelie' finds Amélie, punctuation and
    // Bangla titles filter like Show search does. Norm titles are
    // cached per items list: every keystroke re-normalised all
    // ~1500 titles (regexes) before filtering.
    final q = showNorm(filter);
    if (q.isEmpty) return _shownCache = items;
    if (!identical(_normSrc, items) || _normTitles.length != items.length) {
      _normSrc = items;
      _normTitles = [for (final i in items) showNorm(i.title)];
    }
    return _shownCache = [
      for (var i = 0; i < items.length; i++)
        if (_normTitles[i].contains(q)) items[i]
    ];
  }

  void _openItem(ShowItem item) {
    var open = item;
    if (item.sources.isEmpty) {
      // Provider/static-only title: only a real catalogue source may
      // open detail; otherwise say so instead of a dead Play button.
      final found = widget.cat.search(item.title, limit: 12);
      ShowItem? match;
      // Exact title alone opened a same-name film for a series card
      // (or a remake from another year): type must agree (tv/anime
      // are one family), year must agree within ±1 when both known.
      bool typeOk(ShowItem f) => item.type == 'movie'
          ? f.type == 'movie'
          : f.type != 'movie';
      bool yearOk(ShowItem f) {
        final a = int.tryParse(item.year) ?? 0;
        final b = int.tryParse(f.year) ?? 0;
        return a == 0 || b == 0 || (a - b).abs() <= 1;
      }

      // Season must agree too: clean-key strips it, so a static
      // Season 2 card opened the Season 1 catalogue card.
      bool seasonOk(ShowItem f) =>
          item.season == 0 || f.season == 0 || f.season == item.season;
      bool exactSeason(ShowItem f) =>
          item.season == 0 || f.season == item.season;

      for (final f in found) {
        if (showCleanKey(f.title) == showCleanKey(item.title) &&
            typeOk(f) &&
            yearOk(f) &&
            exactSeason(f)) {
          match = f;
          break;
        }
      }
      if (match == null) {
        for (final f in found) {
          if (showCleanKey(f.title) == showCleanKey(item.title) &&
              typeOk(f) &&
              yearOk(f) &&
              seasonOk(f)) {
            match = f;
            break;
          }
        }
      }
      if (match == null) {
        for (final f in found) {
          if (showCleanKey(f.title) == showCleanKey(item.title) &&
              typeOk(f) &&
              seasonOk(f)) {
            // Year disagrees but type/season agree: only accept
            // when no same-type/season alternative exists at all.
            if (found
                    .where((x) =>
                        showCleanKey(x.title) ==
                            showCleanKey(item.title) &&
                        typeOk(x) &&
                        seasonOk(x))
                    .length ==
                1) {
              match = f;
            }
            break;
          }
        }
      }
      if (match == null) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(
              content: Text(tr(
                  '"{t}" is not in the catalogue yet, no source found.')
                  .replaceAll('{t}', item.title)),
              behavior: SnackBarBehavior.floating));
        return;
      }
      // Keep the platform's own poster (part 25), sources from match.
      open = ShowItem(
          title: match.title,
          year: match.year.isNotEmpty ? match.year : item.year,
          type: match.type,
          poster: item.poster,
          season: match.season,
          sources: match.sources);
    }
    pushOnce(context, MaterialPageRoute<void>(
        builder: (_) => ShowDetail(open,
            deeptoPlay: !adultPlatforms.contains(widget.name) &&
                (widget.deepto ||
                    open.sources.any((s) => s.site == 'deeptoplay')),
            ownPoster: bangladeshiPlatforms.contains(widget.name))));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
            title: Text(widget.name,
                maxLines: 1, overflow: TextOverflow.ellipsis)),
        body: Column(children: [
          if (loadingMore) const LinearProgressIndicator(),
          // Local filter (26/27): a 1000+ title platform page (Ullu,
          // Deepto live) had no way to find a title inside it.
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
            child: TextField(
              onChanged: (v) => setState(() => filter = v.trim()),
              decoration: InputDecoration(
                hintText: tr('Search in {name} ({n})').replaceAll('{name}', widget.name).replaceAll('{n}', '${items.length}'),
                prefixIcon: const Icon(Icons.search),
                isDense: true,
              ),
            ),
          ),
          if (note.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
              child: Text(note, style: const TextStyle(fontSize: 12)),
            ),
          Expanded(
            child: _shown.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        Text(
                            filter.isNotEmpty
                                ? tr('"{q}" not found in {name}.')
                                    .replaceAll('{q}', filter)
                                    .replaceAll('{name}', widget.name)
                                : widget.deepto
                                ? tr('No Deepto Play titles found.')
                                : adultPlatforms.contains(widget.name)
                                    ? tr('{name} titles are not in the catalogue yet.')
                                        .replaceAll('{name}', widget.name)
                                    : tr('No tagged {name} titles in the catalogue, and no TMDB provider list found.')
                                        .replaceAll('{name}', widget.name),
                            textAlign: TextAlign.center),
                        if (!loadingMore && filter.isEmpty)
                          TextButton(
                              onPressed: _loadMore,
                              child: Text(tr('Try again'))),
                      ]),
                    ),
                  )
                : GridView.builder(
                    addAutomaticKeepAlives: false,
                    cacheExtent: 600,
                    padding: const EdgeInsets.all(14),
                    // Aspect from real cell width (fixed 0.52 +
                    // 150dp poster overflowed 320dp cells).
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: gridCols(context, target: 115),
                            mainAxisSpacing: 12,
                            crossAxisSpacing: 10,
                            childAspectRatio: () {
                              final cols = gridCols(context, target: 115);
                              final cell = (MediaQuery.sizeOf(context).width -
                                      28 -
                                      (cols - 1) * 10) /
                                  cols;
                              return cell /
                                  (cell * 1.5 + 6 + 44 * fontGrow(context));
                            }()),
                    itemCount: _shown.length,
                    itemBuilder: (_, i) {
                      final item = _shown[i];
                      return RepaintBoundary(
                          child: PosterSemantics(
                        label: '${item.title}'
                            '${item.year.isEmpty ? '' : ', ${item.year}'}',
                        onTap: () => _openItem(item),
                        child: GestureDetector(
                        onTap: () => _openItem(item),
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(14),
                                child: _posterImage(context, item.poster,
                                    height: (MediaQuery.sizeOf(context).width -
                                            28 -
                                            (gridCols(context, target: 115) -
                                                    1) *
                                                10) /
                                        gridCols(context, target: 115) *
                                        1.5,
                                    width: double.infinity,
                                    fallbacks: [
                                      for (final s in item.sources) s.poster
                                    ]),
                              ),
                              const SizedBox(height: 6),
                              // Cell reserves 44*fontGrow under the
                              // poster: 2 title lines + the source
                              // hint overflowed provider-only cells.
                              Text(item.title,
                                  maxLines: item.sources.isEmpty ? 1 : 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 12)),
                              if (item.sources.isEmpty)
                                Text(tr('Tap to find sources'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 10)),
                            ]),
                        ),
                      ));
                    },
                  ),
          ),
        ]),
      );
}

/// Duplicate/junk source-row key (same rule as adult detail):
/// scheme/www/trailing-slash/tracking-query variants of one page
/// or stream are one row, not repeated Where/Source rows.
String _showRowKey(String url) {
  final Uri? uri = Uri.tryParse(url.trim());
  if (uri == null || uri.host.isEmpty) return url.trim().toLowerCase();
  String host = uri.host.toLowerCase();
  if (host.startsWith('www.')) host = host.substring(4);
  String path = uri.path.toLowerCase().replaceAll(RegExp(r'/+'), '/');
  while (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  final List<String> keep = <String>[
    for (final MapEntry<String, String> e in uri.queryParameters.entries)
      if (!e.key.toLowerCase().startsWith('utm_') &&
          !const <String>{'ref', 'referer', 'token', 'expiry', 'expires', 'sig', 'signature', 'auth', 'key'}
              .contains(e.key.toLowerCase()))
        '${e.key}=${e.value}',
  ]..sort();
  return '$host$path${keep.isEmpty ? '' : '?${keep.join('&')}'}';
}

/// One row per site+page, grouped by website in first-appearance
/// (priority) order: interleaved same-site rows repeated the
/// Where website card and the Source heading.
List<ShowSource> _dedupeShowSources(List<ShowSource> list) {
  final Set<String> seen = <String>{};
  final List<ShowSource> uniq = <ShowSource>[
    for (final ShowSource x in list)
      if (x.pageUrl.isEmpty
          ? seen.add('${x.site}|${x.title.toLowerCase()}|empty')
          : seen.add('${x.site}|${_showRowKey(x.pageUrl)}'))
        x,
  ];
  final Map<String, int> siteOrder = <String, int>{};
  for (final ShowSource x in uniq) {
    siteOrder.putIfAbsent(x.site, () => siteOrder.length);
  }
  final Map<ShowSource, int> at = <ShowSource, int>{
    for (int i = 0; i < uniq.length; i++) uniq[i]: i,
  };
  uniq.sort((ShowSource a, ShowSource b) {
    final int bySite =
        (siteOrder[a.site] ?? 0).compareTo(siteOrder[b.site] ?? 0);
    return bySite != 0 ? bySite : (at[a] ?? 0).compareTo(at[b] ?? 0);
  });
  return uniq;
}

List<StreamOption> _dedupeOptions(List<StreamOption> list) {
  final Set<String> seen = <String>{};
  return <StreamOption>[
    for (final StreamOption o in list)
      // Ad/preview/guide rows never reach the server list (hard ads
      // always; playable preview rows too, download packs stay).
      if (o.url.startsWith('http') &&
          !o.label.trim().startsWith('http') &&
          !isHardAdStreamUrl(o.url) &&
          (o.isDownload && !o.isDirect || !isAdStreamUrl(o.url)) &&
          seen.add(_showRowKey(o.url)))
        o,
  ];
}

/// Detail: Where to watch (website title pages) + Source (every catalogue
/// site, priority ordered) + server/quality/episode options (parts 10-23).
class ShowDetail extends StatefulWidget {
  const ShowDetail(this.item,
      {super.key,
      this.preferredSite = '',
      this.deeptoPlay = false,
      this.ownPoster = false,
      this.initialEpisode = 1});
  final ShowItem item;
  final String preferredSite;
  final bool deeptoPlay;
  final int initialEpisode;

  /// Bangladeshi-platform own poster (part 25): TMDB must not
  /// overwrite it even when the playable source is a backup site.
  final bool ownPoster;
  @override
  State<ShowDetail> createState() => _ShowDetailState();
}

class _ShowDetailState extends State<ShowDetail> {
  List<ShowSource> sources = [];
  ShowSource? selected;
  List<StreamOption> options = [];
  bool resolving = false;
  int _resolveGen = 0;
  // In-flight resolve, so the mini-player loader can await the
  // same fetch instead of starting a second one (which bumped the
  // generation and threw away the first fetch's servers).
  Future<void>? _resolveFuture;
  int episode = 1;
  String poster = '';
  String overview = '';
  String resolveNote = '';
  int discoveredEps = 0;
  bool _manualSource = false;
  bool _playing = false; // double-tap Play Now queued play() twice
  // Old-detail extras (TMDB via Worker; empty = not available).
  String _backdrop = '';
  String _tagline = '';
  double _rating = 0;
  int _runtimeMin = 0;
  List<String> _genres = [];
  List<Map> _cast = [];
  List<ShowItem> _similar = [];
  String _releaseDate = '';
  String _country = '';
  // Cross-source playable variants, resolved in the background while
  // the user reads the detail: Play then hands the player every
  // website's servers (old Source/Audio/Quality menus), not only
  // the selected site's. Key: site|pageUrl|episode.
  final Map<String, List<StreamOption>> _optsCache = {};
  Future<void>? _preResolve;
  int _preGen = 0;
  final Set<int> _mlsbdMissEps = {};
  List<ShowSource>? _qualitySrc;
  int _qualityEp = -1;
  int _qualityOptLen = -1;
  List<int> _qualityCache = const [];

  String _optKey(ShowSource s) => '${s.site}|${s.pageUrl}|$episode';

  @override
  void initState() {
    super.initState();
    poster = widget.item.poster;
    episode = widget.initialEpisode < 1 ? 1 : widget.initialEpisode;
    _init();
  }

  Future<void> _init() async {
    ShowCatalogue? cat;
    try {
      // Bounded: a catalogue load that never lands stranded the
      // detail on Finding/Checking with no servers at all. On
      // timeout/failure the card's own sources still resolve.
      cat = await ShowCatalogue.load()
          .timeout(const Duration(seconds: 20));
    } catch (e) {
      debugPrint('Detail catalogue failed: $e');
      cat = null;
    }
    if (!mounted) return;
    var list = cat == null
        ? widget.item.sources
        : cat.sourcesFor(widget.item.title,
        year: widget.item.year,
        type: widget.item.type,
        season: widget.item.season,
            preferredSite: widget.preferredSite,
            deeptoPlay: widget.deeptoPlay);
    if (list.isEmpty) list = widget.item.sources;
    // Defence in depth: however this detail was opened (search, My
    // Shows, a stale route), adult-flagged sources never show or play
    // while the gate is OFF or PIN-locked.
    if (!AdultGate.open) {
      list = [for (final s in list) if (!s.adult) s];
    }
    // Adult-lane sources (Ullu platform page) are not in the catalogue
    // index, so sourcesFor cannot return them; keep the card's own.
    // Prepend as one block in card order: one-by-one prepend
    // reversed Ullu/ALTT front order, and pageUrl-only identity
    // dropped an adult source whose pageUrl was empty.
    final adultFront = [
      for (final s in widget.item.sources)
        if (AdultGate.open &&
            s.adult &&
            !list.any((x) =>
                identical(x, s) ||
                (s.pageUrl.isNotEmpty &&
                    x.site == s.site &&
                    x.pageUrl == s.pageUrl)))
          s,
    ];
    if (adultFront.isNotEmpty) list = [...adultFront, ...list];
    // Adult-platform title (Ullu/ALTT): a same-name DeeptoPlay row in
    // the catalogue merge must not become a backup/auto-next target
    // ahead of the platform's own source.
    if (list.any((s) => s.adult)) {
      list = [for (final s in list) if (s.site != 'deeptoplay') s];
    }
    // Live Deepto exact route (platform page) is not in the static
    // catalogue index: keep it primary over a search-only static row.
    if (widget.deeptoPlay) {
      for (final s in widget.item.sources) {
        if (s.site == 'deeptoplay' &&
            s.hasVideo &&
            !list.any((x) => x.pageUrl == s.pageUrl)) {
          list = [
            s,
            for (final x in list)
              if (x.site != 'deeptoplay') x,
          ];
          break;
        }
      }
    }
    if (widget.deeptoPlay &&
        !list.any((s) => s.site == 'deeptoplay')) {
      list = [
        ShowSource(
            site: 'deeptoplay',
            title: widget.item.title,
            year: widget.item.year,
            type: widget.item.type,
            hasVideo: false, // search page only, no video proof claimed
            pageUrl:
                'https://www.deeptoplay.com/search?q=${Uri.encodeQueryComponent(widget.item.title)}',
            poster: widget.item.poster,
            dub: false,
            season: widget.item.season,
            spec: '',
            meta: '',
            langs: ''),
        ...list,
      ];
    }
    list = _dedupeShowSources(list);
    setState(() {
      sources = list;
      selected = list.isEmpty ? null : list.first;
      // Continue entry past the catalogue total (title shrank):
      // clamp so the selector shows a real selected episode.
      final total = _episodeTotal;
      if (total > 0 && episode > total) episode = total;
      // Deepto own thumbnail + overview, never TMDB/MLBD (parts 14/25).
      for (final s in list) {
        if (s.site == 'deeptoplay') {
          if (!badPoster(s.poster)) poster = s.poster;
          if (s.meta.isNotEmpty) overview = s.meta;
          break;
        }
      }
    });
    _resolve();
    _tmdbPoster();
    _tmdbExtra();
  }

  /// TMDB-first poster via Worker, year-match guard; anime / Deepto Play /
  /// Bangladeshi-platform titles keep their own poster (parts 24-25).
  /// Any miss keeps the catalogue poster, never blank.
  Future<void> _tmdbPoster() async {
    if (widget.deeptoPlay || widget.ownPoster) return;
    if (sources.any((s) => s.site == 'deeptoplay' || s.isAnime)) return;
    if (isBangladeshiPlatformTitle(sources)) return;
    final hit = await tmdbPosterFor(
        widget.item.title, widget.item.year, widget.item.type);
    if (!mounted || hit == null) return;
    setState(() {
      poster = hit['poster']!;
      if ((hit['overview'] ?? '').isNotEmpty) overview = hit['overview']!;
    });
  }

  /// TMDB detail extras via Worker (backdrop, genres, tagline,
  /// runtime, rating, cast, similar): same skip rules and strict
  /// exact-title + year guard as the poster — an ambiguous remake
  /// match shows nothing extra rather than another film's cast.
  /// Similar titles only surface when the catalogue actually has
  /// them, so every card tap lands on real sources.
  Future<void> _tmdbExtra() async {
    if (widget.deeptoPlay || widget.ownPoster) return;
    if (widget.item.type == 'anime') return;
    if (sources.any((s) => s.site == 'deeptoplay' || s.isAnime)) return;
    if (isBangladeshiPlatformTitle(sources)) return;
    final clean = widget.item.title
        .replaceAll(
            RegExp(r'\s*[-–:]?\s*(season\s*\d{1,2}|s\d{1,2})\s*$',
                caseSensitive: false),
            '')
        .trim();
    if (clean.isEmpty) return;
    final kind = widget.item.type == 'movie' ? 'movie' : 'tv';
    final wantYear = int.tryParse(widget.item.year) ?? 0;
    final data = await tmdbViaWorker('search/$kind', {
      'query': clean,
      'include_adult': 'false',
      if (wantYear > 0)
        (kind == 'movie' ? 'primary_release_year' : 'first_air_date_year'):
            '$wantYear',
    });
    if (!mounted || data is! Map || data['results'] is! List) return;
    final want = showNorm(clean);
    final exact = <Map>[];
    for (final r in data['results'] as List) {
      if (r is! Map || r['id'] == null || r['adult'] == true) continue;
      final date = '${r['release_date'] ?? r['first_air_date'] ?? ''}';
      final gotYear =
          date.length >= 4 ? int.tryParse(date.substring(0, 4)) ?? 0 : 0;
      if (wantYear > 0 && gotYear > 0 && (gotYear - wantYear).abs() > 1) {
        continue;
      }
      final names = [
        '${r['title'] ?? ''}',
        '${r['name'] ?? ''}',
        '${r['original_title'] ?? ''}',
        '${r['original_name'] ?? ''}',
      ].map(showNorm).where((n) => n.isNotEmpty);
      if (names.contains(want)) exact.add(r);
    }
    Map? pick;
    if (exact.length == 1) {
      pick = exact.first;
    } else if (exact.length > 1 && wantYear > 0) {
      final yearHits = exact.where((r) {
        final date = '${r['release_date'] ?? r['first_air_date'] ?? ''}';
        return date.startsWith('$wantYear');
      }).toList();
      if (yearHits.length == 1) pick = yearHits.first;
    }
    if (pick == null) return;
    final detail = await tmdbViaWorker('$kind/${pick['id']}', {
      'language': 'en-US',
      'append_to_response': 'credits,similar',
    });
    if (!mounted || detail is! Map || detail['id'] == null) return;
    if (detail['adult'] == true) return;
    final backdropPath = '${detail['backdrop_path'] ?? ''}';
    final genres = <String>[
      if (detail['genres'] is List)
        for (final g in detail['genres'] as List)
          if (g is Map && '${g['name'] ?? ''}'.isNotEmpty) '${g['name']}',
    ];
    var runtime = (detail['runtime'] as num?)?.toInt() ?? 0;
    if (runtime <= 0 &&
        detail['episode_run_time'] is List &&
        (detail['episode_run_time'] as List).isNotEmpty) {
      runtime =
          ((detail['episode_run_time'] as List).first as num?)?.toInt() ?? 0;
    }
    final castRaw = (detail['credits'] is Map)
        ? (detail['credits'] as Map)['cast']
        : null;
    final cast = <Map>[
      if (castRaw is List)
        for (final p in castRaw)
          if (p is Map && '${p['name'] ?? ''}'.isNotEmpty) p,
    ].take(12).toList();
    // Similar -> catalogue only (exact clean-key, year guard).
    final similar = <ShowItem>[];
    final simRaw = (detail['similar'] is Map)
        ? (detail['similar'] as Map)['results']
        : null;
    final cat = ShowCatalogue.loaded;
    if (cat != null && simRaw is List) {
      final seen = <String>{showCleanKey(widget.item.title)};
      for (final r in simRaw) {
        if (similar.length >= 12) break;
        if (r is! Map || r['adult'] == true) continue;
        final t = '${r['title'] ?? r['name'] ?? ''}'.trim();
        if (t.isEmpty || !seen.add(showCleanKey(t))) continue;
        final date = '${r['release_date'] ?? r['first_air_date'] ?? ''}';
        final y = date.length >= 4 ? date.substring(0, 4) : '';
        for (final hit in cat.search(t, limit: 10)) {
          if (showCleanKey(hit.title) != showCleanKey(t)) continue;
          if (y.isNotEmpty && hit.year.isNotEmpty && hit.year != y) continue;
          similar.add(hit);
          break;
        }
      }
    }
    if (!mounted) return;
    setState(() {
      if (backdropPath.startsWith('/')) {
        _backdrop = 'https://image.tmdb.org/t/p/w780$backdropPath';
      }
      _genres = genres;
      _tagline = '${detail['tagline'] ?? ''}'.trim();
      _runtimeMin = runtime;
      _rating = (detail['vote_average'] as num?)?.toDouble() ?? 0;
      _releaseDate =
          '${detail['release_date'] ?? detail['first_air_date'] ?? ''}';
      final countries = detail['production_countries'];
      final origin = detail['origin_country'];
      _country = countries is List && countries.isNotEmpty
          ? '${(countries.first as Map)['name'] ?? ''}'
          : origin is List && origin.isNotEmpty
              ? '${origin.first}'
              : '';
      _cast = cast;
      _similar = similar;
      if (overview.isEmpty && '${detail['overview'] ?? ''}'.isNotEmpty) {
        overview = '${detail['overview']}';
      }
    });
  }

  /// Background-resolve the other catalogue websites (bounded:
  /// first 6 distinct sites, 2 rows each) so the player queue,
  /// Source, Audio and Quality menus hold every website like the
  /// old watch page. MLSBD has no catalogue rows at all, so it is
  /// checked live here and only joins Where/Source when the exact
  /// title really resolves to a stream — never a fake Found row.
  void _preResolveOthers() {
    final gen = ++_preGen;
    final ep = episode;
    final jobs = <Future<void>>[];
    final perSite = <String, int>{};
    for (final src in sources) {
      // The selected source is the main resolve's job; resolving it
      // here too doubled the same website fetches and raced itself.
      if (identical(src, selected)) continue;
      if ((perSite[src.site] ?? 0) >= 2) continue;
      if (perSite.length >= 6 && !perSite.containsKey(src.site)) continue;
      perSite[src.site] = (perSite[src.site] ?? 0) + 1;
      if (_optsCache.containsKey(_optKey(src))) continue;
      jobs.add(resolveSourceDetailed(src,
              episode: ep,
              season: widget.item.season,
              allowSearchFallback: false)
          .timeout(const Duration(seconds: 26),
              onTimeout: () => const ResolveOutcome([]))
          .then((o) {
        if (gen == _preGen && o.options.isNotEmpty) {
          _optsCache[_optKey(src)] = o.options;
        }
      }).catchError((Object e) {
        debugPrint('Pre-resolve ${src.site} failed: $e');
      }));
    }
    final adultTitle = sources.any((x) => x.adult);
    if (!widget.deeptoPlay &&
        !adultTitle &&
        widget.item.type != 'anime' &&
        !_mlsbdMissEps.contains(ep) &&
        !sources.any((x) => x.site == 'mlsbd')) {
      final mlsbd = ShowSource(
          site: 'mlsbd',
          title: widget.item.title,
          year: widget.item.year,
          type: widget.item.type,
          hasVideo: false,
          pageUrl:
              'https://mlsbd.co/?s=${Uri.encodeQueryComponent(widget.item.title)}',
          poster: widget.item.poster,
          dub: widget.item.dub,
          season: widget.item.season,
          spec: '',
          meta: '',
          langs: '');
      jobs.add(resolveSourceDetailed(mlsbd,
              episode: ep, season: widget.item.season)
          .timeout(const Duration(seconds: 26),
              onTimeout: () => const ResolveOutcome([]))
          .then((o) {
        if (!o.hasStream) _mlsbdMissEps.add(ep);
        if (!mounted || gen != _preGen || !o.hasStream) return;
        final found = ShowSource(
            site: 'mlsbd',
            title: widget.item.title,
            year: widget.item.year,
            type: widget.item.type,
            hasVideo: true,
            pageUrl: mlsbd.pageUrl,
            poster: widget.item.poster,
            dub: widget.item.dub,
            season: widget.item.season,
            spec: '',
            meta: '',
            langs: '');
        _optsCache[_optKey(found)] = o.options;
        setState(() {
          final at = sources.lastIndexWhere((x) => x.site == 'movielinkbd');
          sources = _dedupeShowSources([
            ...sources.sublist(0, at + 1),
            found,
            ...sources.sublist(at + 1),
          ]);
        });
      }).catchError((Object e) {
        debugPrint('MLSBD live check failed: $e');
      }));
    }
    _preResolve = jobs.isEmpty ? null : Future.wait(jobs).then((_) {});
  }

  Future<void> _resolve() => _resolveFuture = _resolveInner();

  Future<void> _resolveInner() async {
    final s = selected;
    if (s == null) return;
    // Generation guard: switching episode/source mid-fetch must not let
    // the older fetch overwrite the newer episode's servers (part 20).
    final gen = ++_resolveGen;
    final ep = episode;
    _preResolveOthers();
    setState(() {
      resolving = true;
      resolveNote = '';
      options =
          _dedupeOptions(specOptions(s, episode: ep, season: widget.item.season));
    });
    ResolveOutcome outcome;
    try {
      // Bounded (Bungaku Shoujo: Finding/Checking forever): a slow
      // primary ends in an honest timeout outcome and auto-next
      // below tries the other websites instead of spinning.
      outcome = await resolveSourceDetailed(s,
              episode: ep, season: widget.item.season)
          .timeout(const Duration(seconds: 16),
              onTimeout: () => ResolveOutcome(
                  specOptions(s, episode: ep, season: widget.item.season),
                  note: tr('{name} is not responding (timeout).')
                      .replaceAll('{name}', s.siteName)));
    } catch (e) {
      debugPrint('Resolve failed: $e');
      if (mounted && gen == _resolveGen) {
        setState(() {
          resolving = false;
          resolveNote = tr('Could not find a stream. Try another source.');
        });
      }
      return;
    }
    if (!mounted || gen != _resolveGen || selected != s) return;
    var chosen = s;
    // Deepto episode past Deepto's own total (stale continue entry
    // numbered by a backup site, Ep 1221 vs Deepto 114): reset to
    // Ep 1 and resolve Deepto again BEFORE any backup may play.
    if (s.site == 'deeptoplay' &&
        !outcome.hasStream &&
        outcome.episodeTotal > 0 &&
        ep > outcome.episodeTotal) {
      discoveredEps = outcome.episodeTotal;
      episode = 1;
      await _resolveInner();
      return;
    }
    final primaryTotal = outcome.episodeTotal;
    // Auto-next working source (bounded: next 3 in priority order, in
    // parallel): a primary with no stream (KatDrama pack-only, Deepto
    // VIP wall, Ullu page with no link) must not strand Play Now when
    // a backup source plays. A manual Source pick is never overridden.
    // Deepto list is already Deepto+MLBD/MLSBD only, so the exception
    // holds; the note says which site actually plays.
    if (!outcome.hasStream && !_manualSource) {
      // A background pre-resolve may already hold a working backup:
      // use it instantly instead of re-fetching every website.
      for (final candidate in sources) {
        if (identical(candidate, s)) continue;
        final cached = _optsCache[_optKey(candidate)] ?? const [];
        if (cached.any((o) => o.isReadyStream)) {
          outcome = ResolveOutcome(cached,
              note: tr('No direct stream on {a}, will play from {b}.')
                  .replaceAll('{a}', s.siteName)
                  .replaceAll('{b}', candidate.siteName));
          chosen = candidate;
          break;
        }
      }
    }
    if (!outcome.hasStream && !_manualSource) {
      final idx = sources.indexOf(s);
      // Next 3 distinct sites: three same-site rows (MLBD variants)
      // must not crowd MLSBD/the next real backup out of the tries.
      final next = <ShowSource>[];
      final triedSites = {s.site};
      for (final candidate in sources.skip(idx + 1)) {
        if (triedSites.add(candidate.site)) next.add(candidate);
        if (next.length >= 3) break;
      }
      if (next.isNotEmpty) {
        // Priority race, not Future.wait: waiting for the slowest
        // of 3 backups delayed Play even when the best backup had
        // already resolved. Complete as soon as the highest-
        // priority success is known (every source ahead of it has
        // finished without a stream), or when all have finished.
        final tries = List<ResolveOutcome?>.filled(next.length, null);
        final raceDone = Completer<void>();
        var finished = 0;
        void checkRace() {
          if (raceDone.isCompleted) return;
          for (var i = 0; i < tries.length; i++) {
            final t = tries[i];
            if (t == null) return; // higher priority still running
            if (t.hasStream) {
              raceDone.complete();
              return;
            }
          }
          if (finished >= next.length) raceDone.complete();
        }

        for (var i = 0; i < next.length; i++) {
          final idx = i;
          resolveSourceDetailed(next[idx],
                  episode: ep,
                  season: widget.item.season,
                  allowSearchFallback: false)
              .catchError((Object e) => const ResolveOutcome([], note: ''))
              .then((o) {
            tries[idx] = o;
            finished++;
            checkRace();
          });
        }
        // Bounded race: the slowest backup must not hold Play Now
        // hostage; whoever finished with a stream by then wins,
        // the rest keep resolving into the pre-resolve cache.
        await raceDone.future
            .timeout(const Duration(seconds: 12), onTimeout: () {});
        if (!mounted || gen != _resolveGen || selected != s) return;
        for (var i = 0; i < next.length; i++) {
          if (tries[i]?.hasStream ?? false) {
            chosen = next[i];
            outcome = ResolveOutcome(tries[i]!.options,
                note: tr('No direct stream on {a}, will play from {b}.')
                    .replaceAll('{a}', s.siteName)
                    .replaceAll('{b}', chosen.siteName),
                episodeTotal: tries[i]!.episodeTotal);
            break;
          }
        }
      }
    }
    if (!mounted || gen != _resolveGen) return;
    if (outcome.options.isNotEmpty) {
      _optsCache[_optKey(chosen)] = outcome.options;
    }
    setState(() {
      selected = chosen;
      options = _dedupeOptions(outcome.options);
      resolveNote = outcome.note;
      // Deepto title: selector total from Deepto only, never the
      // MLBD/MLSBD backup outcome that replaced it in auto-next.
      final deeptoTitle = widget.deeptoPlay ||
          sources.any((x) => x.site == 'deeptoplay');
      final totalForSelector = deeptoTitle
          ? (s.site == 'deeptoplay' ? primaryTotal : discoveredEps)
          : outcome.episodeTotal;
      if (totalForSelector > discoveredEps) {
        discoveredEps = totalForSelector;
      }
      resolving = false;
    });
    _probeOptions(outcome.options, chosen);
  }

  /// Verify-before-showing for Show servers (same dot language
  /// as JAV): probe each resolved stream in parallel; green only
  /// on probeStreamUrl media evidence. Landing embeds stay
  /// yellow until _readyVariants resolves them to a file.
  void _probeOptions(List<StreamOption> opts, ShowSource src) {
    for (final o in opts.take(16)) {
      if (isAdStreamUrl(o.url)) {
        o.status = 0; // ad/preview: red, never green
        continue;
      }
      if ((o.isDownload && !o.isDirect) || o.status != -1) continue;
      if (o.isLanding) {
        o.status = 1;
        continue;
      }
      probeStreamUrl(o.url,
              referer: o.referer.isNotEmpty ? o.referer : src.pageUrl)
          .then((int st) {
        o.status = st;
        if (mounted && identical(options, opts)) setState(() {});
      }).catchError((Object _) {
        o.status = 1;
      });
    }
  }

  // Cached: build() reads this every frame, and episodeCount
  // re-parses each source's spec (regexes + episode set) per read.
  List<ShowSource>? _epTotalSrc;
  int _epTotalDiscovered = -1;
  int _epTotalCache = 0;

  int get _episodeTotal {
    if (identical(_epTotalSrc, sources) &&
        _epTotalDiscovered == discoveredEps) {
      return _epTotalCache;
    }
    var best = discoveredEps;
    // Deepto title: episode total is Deepto's own only. Taking the
    // max across backups gave Ananta Bhalobasha Ep 1221 (MLBD
    // numbering) while Deepto itself has 114, so Deepto resolve
    // asked for a nonexistent episode and MLBD backup played Ep 1
    // labelled 1221 (Ruposh screenshot 2026-12-24).
    final deeptoTitle = widget.deeptoPlay ||
        sources.any((s) => s.site == 'deeptoplay');
    for (final s in sources) {
      if (s.type == 'movie') continue; // movie rows carry no episodes
      if (deeptoTitle && s.site != 'deeptoplay') continue;
      final n = episodeCount(s, season: widget.item.season);
      if (n > best) best = n;
    }
    _epTotalSrc = sources;
    _epTotalDiscovered = discoveredEps;
    return _epTotalCache = best;
  }

  /// Play Now: always opens the mini-player/watch page at once,
  /// even while the background resolve is still running — the
  /// page shows its loading state and starts when a server is
  /// ready. The detail button is never disabled on "Finding…"
  /// (Avengers screenshot: a slow resolve stranded it grey).
  void _playNow() => _openMini();

  String _miniMeta(int season, int ep, int websiteCount) => <String>[
        tr(widget.item.type == 'movie' ? 'Movie' : 'Series'),
        if (widget.item.year.isNotEmpty) widget.item.year,
        if (season > 0) tr('Season {n}').replaceAll('{n}', '$season'),
        if (widget.item.type != 'movie')
          tr('Ep {n}').replaceAll('{n}', '$ep'),
        if (websiteCount > 0) '$websiteCount ${tr('websites')}',
      ].join(' · ');

  /// Episode-scoped admin hide key. Native hidesSet stores
  /// only k/m for a hide (e/sn are dropped, doc id is a hash
  /// of k), so the season/episode must live in k itself;
  /// a fragment suffix keeps it distinct from the whole-title
  /// hide (plain pageUrl) and isHiddenUrl's exact match can
  /// never hide the whole series by accident.
  static String _episodeHideKey(String pageUrl, int season, int ep) =>
      '$pageUrl#onair-ep-s${season}e$ep';

  bool _episodeHidden(List<ShowSource> list, int season, int ep) =>
      list.any((ShowSource x) =>
          x.pageUrl.startsWith('http') &&
          isHiddenUrl(_episodeHideKey(x.pageUrl, season, ep)));

  /// Admin "Remove this episode for everyone": hide this
  /// season/episode on every catalogue source page of that
  /// season (hidesSet, admin-gated in the mini UI, in
  /// hidesSet and natively). Playback guards in _miniVariants
  /// and _miniEpisode then return no servers for it, while
  /// other episodes and the whole title stay untouched.
  Future<bool> _removeEpisodeAdmin(int season, int ep) async {
    if (!adminVerified.value || ep < 1) return false;
    List<ShowSource> list = sources;
    if (season != widget.item.season) {
      final ShowCatalogue cat =
          ShowCatalogue.loaded ?? await ShowCatalogue.load();
      list = cat.sourcesFor(widget.item.title,
          year: widget.item.year,
          type: widget.item.type,
          season: season,
          preferredSite: widget.preferredSite,
          deeptoPlay: widget.deeptoPlay);
      if (!AdultGate.open) {
        list = [for (final ShowSource x in list) if (!x.adult) x];
      }
      list = _dedupeShowSources(list);
    }
    final List<Map> rows = <Map>[
      for (final ShowSource x in list)
        if (x.pageUrl.startsWith('http') &&
            _episodeHideKey(x.pageUrl, season, ep).length <= 400)
          <String, String>{
            'k': _episodeHideKey(x.pageUrl, season, ep),
            'm': 'hide',
            'sn': x.site,
          },
    ];
    if (rows.isEmpty) return false;
    return hidesSet(rows);
  }

  void _openMini({StreamOption? first}) {
    if (_playing) return;
    _playing = true;
    // Season/episode selector lives inside the mini player,
    // never on this card (Ruposh 2026-12-24).
    final seasonNos = <int>{
      if (widget.item.season > 0) widget.item.season,
      for (final sn in ShowCatalogue.loaded
              ?.seasonCards(widget.item.title, type: widget.item.type) ??
          const <ShowItem>[])
        if (sn.season > 0) sn.season,
    }.toList()
      ..sort();
    // pushOnce drops a double-tap; the guard clears when the
    // watch page pops so back-then-Play works again.
    pushOnce(
        context,
        MaterialPageRoute<void>(
            builder: (_) => MiniWatchScreen(
                  title: widget.item.title,
                  poster: poster.isNotEmpty ? poster : widget.item.poster,
                  about: overview,
                  meta: _miniMeta(widget.item.season, episode,
                      sources.map((x) => x.site).toSet().length),
                  seasons: widget.item.type == 'movie'
                      ? const <int>[]
                      : seasonNos,
                  season: widget.item.season,
                  episode: episode,
                  episodeTotal: _episodeTotal,
                  loadEpisode: widget.item.type == 'movie'
                      ? null
                      : (sn, ep) => _miniEpisode(sn, ep),
                  loadVariants: () =>
                      _miniVariants(first: first, firstSource: selected),
                  // Refresh re-resolves fresh (expired signed URLs
                  // must not replay from cache); report lists
                  // every Where website, not only queued rows.
                  refreshVariants: () async {
                    _optsCache.clear();
                    await _resolve()
                        .timeout(const Duration(seconds: 18),
                            onTimeout: () {});
                    return _miniVariants(firstSource: selected);
                  },
                  reportSources: () => <MiniReportSource>[
                    for (final s in sources)
                      MiniReportSource(
                        name: s.siteName,
                        title: s.title,
                        url: s.pageUrl,
                        streamUrl:
                            (_optsCache[_optKey(s)] ?? const <StreamOption>[])
                                    .where((o) => o.isPlayable)
                                    .firstOrNull
                                    ?.url ??
                                '',
                        failed: false,
                        best: identical(s, selected),
                      ),
                  ],
                  // Old admin Remove: hide every catalogue source
                  // page of this title for everyone (hidesSet;
                  // sourcesFor already drops hidden pageUrls).
                  onRemoveAdmin: () => hidesSet(<Map>[
                    for (final s in sources)
                      if (s.pageUrl.startsWith('http'))
                        <String, String>{
                          'k': s.pageUrl,
                          'm': 'hide',
                          'sn': s.site,
                        },
                  ]),
                  onRemoveEpisodeAdmin: widget.item.type == 'movie'
                      ? null
                      : (season, ep) => _removeEpisodeAdmin(season, ep),
                ))).whenComplete(() => _playing = false);
  }

  /// Mini-player season/episode pick. Same season reuses this
  /// detail's resolve (episode state syncs, so Back + Play Now
  /// continue that episode); another season resolves that
  /// season card's catalogue sources directly, priority order,
  /// landing embeds resolved to files, proven servers first.
  Future<MiniEpisodeData> _miniEpisode(int season, int ep) async {
    if (season == widget.item.season || season <= 0) {
      if (ep != episode) {
        episode = ep;
        options = const [];
        await _resolve()
            .timeout(const Duration(seconds: 18), onTimeout: () {});
      }
      final variants = await _miniVariants();
      return MiniEpisodeData(
        variants: variants,
        episodeTotal: _episodeTotal,
        meta: _miniMeta(widget.item.season, ep,
            sources.map((x) => x.site).toSet().length),
      );
    }
    final cat = ShowCatalogue.loaded ?? await ShowCatalogue.load();
    var list = cat.sourcesFor(widget.item.title,
        year: widget.item.year,
        type: widget.item.type,
        season: season,
        preferredSite: widget.preferredSite,
        deeptoPlay: widget.deeptoPlay);
    if (!AdultGate.open) {
      list = [for (final s in list) if (!s.adult) s];
    }
    list = _dedupeShowSources(list);
    var total = 0;
    final deeptoTitle = widget.deeptoPlay ||
        list.any((x) => x.site == 'deeptoplay');
    for (final s in list) {
      if (deeptoTitle && s.site != 'deeptoplay') continue;
      final n = episodeCount(s, season: season);
      if (n > total) total = n;
    }
    if (_episodeHidden(list, season, ep)) {
      return MiniEpisodeData(
        variants: const <MiniVariant>[],
        episodeTotal: total,
        meta: _miniMeta(season, ep, list.map((x) => x.site).toSet().length),
      );
    }
    // First 6 distinct websites in priority order, parallel.
    final jobs = <(ShowSource, Future<ResolveOutcome>)>[];
    final seenSites = <String>{};
    for (final s in list) {
      if (!seenSites.add(s.site)) continue;
      jobs.add((
        s,
        resolveSourceDetailed(s, episode: ep, season: season)
            .timeout(const Duration(seconds: 16),
                onTimeout: () => ResolveOutcome(
                    specOptions(s, episode: ep, season: season)))
            .catchError((Object e) => const ResolveOutcome([])),
      ));
      if (jobs.length >= 6) break;
    }
    final outcomes = await Future.wait([for (final j in jobs) j.$2]);
    for (var i = 0; i < jobs.length; i++) {
      if (deeptoTitle && jobs[i].$1.site != 'deeptoplay') continue;
      if (outcomes[i].episodeTotal > total) {
        total = outcomes[i].episodeTotal;
      }
    }
    var pairs = <(ShowSource, StreamOption)>[
      for (var i = 0; i < jobs.length; i++)
        for (final o in outcomes[i].options)
          if (o.isPlayable && !isAdStreamUrl(o.url)) (jobs[i].$1, o),
    ];
    // Landing embeds resolve to their file or drop out.
    final capped = pairs.take(24).toList();
    final readyLists = await Future.wait([
      for (final v in capped)
        if (v.$2.isLanding)
          resolveLandingOptions([v.$2])
              .timeout(const Duration(seconds: 14),
                  onTimeout: () => const <StreamOption>[])
        else
          Future<List<StreamOption>>.value([v.$2]),
    ]);
    pairs = <(ShowSource, StreamOption)>[];
    final readyUrls = <String>{};
    for (var i = 0; i < readyLists.length; i++) {
      for (final x in readyLists[i]) {
        if (!isAdStreamUrl(x.url) && readyUrls.add(x.url)) {
          pairs.add((capped[i].$1, x));
        }
      }
    }
    // Proven-playable first, same dot language as Play Now.
    await Future.wait([
      for (final v in pairs.take(12))
        if (v.$2.status == -1)
          probeStreamUrl(v.$2.url,
                  referer:
                      v.$2.referer.isNotEmpty ? v.$2.referer : v.$1.pageUrl)
              .then((int st) => v.$2.status = st)
              .catchError((Object _) => v.$2.status = 1),
    ]).timeout(const Duration(seconds: 4), onTimeout: () => const []);
    for (final v in pairs) {
      if (v.$2.status == -1) v.$2.status = 1;
    }
    final order = <(ShowSource, StreamOption), int>{
      for (var i = 0; i < pairs.length; i++) pairs[i]: i
    };
    pairs.sort((a, b) {
      final aDeepto = a.$1.site == 'deeptoplay' && a.$2.status != 0;
      final bDeepto = b.$1.site == 'deeptoplay' && b.$2.status != 0;
      if (aDeepto != bDeepto) return aDeepto ? -1 : 1;
      if (a.$2.status != b.$2.status) {
        return b.$2.status.compareTo(a.$2.status);
      }
      return (order[a] ?? 0).compareTo(order[b] ?? 0);
    });
    if (pairs.isNotEmpty) {
      await saveContinue(ContinueEntry(
          title: widget.item.title,
          year: widget.item.year,
          type: widget.item.type,
          poster: poster,
          site: pairs.first.$1.site,
          pageUrl: pairs.first.$1.pageUrl,
          episode: ep,
          season: season,
          updated: DateTime.now().millisecondsSinceEpoch));
    }
    return MiniEpisodeData(
      variants: <MiniVariant>[
        for (final v in pairs)
          MiniVariant(
            url: v.$2.url,
            label: v.$2.label,
            siteName: v.$1.siteName,
            audio: showAudioLabel(v.$1, v.$2),
            quality: v.$2.quality,
            referer: v.$2.referer.isNotEmpty ? v.$2.referer : v.$1.pageUrl,
            status: v.$2.status,
          ),
      ],
      episodeTotal: total,
      meta: _miniMeta(season, ep, list.map((x) => x.site).toSet().length),
    );
  }

  /// Download-pack / dead-primary escape for Play Now: race the
  /// next distinct websites (priority order, cache first) for a
  /// playable stream instead of returning empty while other
  /// catalogue sites hold the title (MLBD pack screenshot).
  /// Bounded 14 s; results join the pre-resolve cache so the
  /// mini queue keeps every server found.
  Future<(ShowSource, StreamOption)?> _tryOtherSources(
      ShowSource? exclude) async {
    for (final candidate in sources) {
      if (identical(candidate, exclude)) continue;
      // Ready only: a landing-only cache row must not block the
      // auto-next race to a website with an actual file.
      final hit = (_optsCache[_optKey(candidate)] ?? const <StreamOption>[])
          .where((o) => o.isReadyStream)
          .firstOrNull;
      if (hit != null) return (candidate, hit);
    }
    final next = <ShowSource>[];
    // Distinct sites, plus one same-site sibling row (another
    // MLBD pack/quality row may hold the playable file).
    final triedSites = <String>{};
    for (final candidate in sources) {
      if (identical(candidate, exclude)) continue;
      if (candidate.site == exclude?.site && next.isNotEmpty) continue;
      if (triedSites.add(candidate.site)) next.add(candidate);
      if (next.length >= 4) break;
    }
    if (next.isEmpty) return null;
    final ep = episode;
    final tries = List<ResolveOutcome?>.filled(next.length, null);
    final done = Completer<void>();
    var finished = 0;
    void check() {
      if (done.isCompleted) return;
      for (var i = 0; i < tries.length; i++) {
        final o = tries[i];
        if (o == null) return; // higher priority still running
        if (o.hasStream) {
          done.complete();
          return;
        }
      }
      if (finished >= next.length) done.complete();
    }

    for (var i = 0; i < next.length; i++) {
      final idx = i;
      resolveSourceDetailed(next[idx],
              episode: ep,
              season: widget.item.season,
              allowSearchFallback: false)
          .catchError((Object e) => const ResolveOutcome([]))
          .then((o) {
        tries[idx] = o;
        finished++;
        if (o.options.isNotEmpty) _optsCache[_optKey(next[idx])] = o.options;
        check();
      });
    }
    await done.future.timeout(const Duration(seconds: 14), onTimeout: () {});
    for (var i = 0; i < next.length; i++) {
      final hit =
          tries[i]?.options.where((o) => o.isReadyStream).firstOrNull;
      if (hit != null) return (next[i], hit);
    }
    // Late finishers may have landed in cache during the timeout.
    for (final candidate in next) {
      final hit = (_optsCache[_optKey(candidate)] ?? const <StreamOption>[])
          .where((o) => o.isReadyStream)
          .firstOrNull;
      if (hit != null) return (candidate, hit);
    }
    return null;
  }

  /// Background resolve for the watch page: catalogue sources are
  /// already on the detail, so this only waits for the in-flight
  /// stream resolve (bounded) and builds the ready queue. It runs
  /// behind the mini player's loading state, never in front of
  /// the Play Now button.
  Future<List<MiniVariant>> _miniVariants(
      {StreamOption? first, ShowSource? firstSource}) async {
    final watch = Stopwatch()..start();
    // Detail opened before the catalogue finished loading: wait
    // for its sources instead of declaring no stream.
    for (var i = 0; i < 40 && sources.isEmpty && mounted; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    // A playable row already on the detail (catalogue spec /
    // resolved server) plays NOW; waiting out the background
    // resolve first was the mini page spinning on Finding while
    // a stream sat ready. Only wait when nothing playable yet.
    final havePlayable = (first != null && first.isPlayable) ||
        options.any((o) => o.isPlayable) ||
        _optsCache.values.any((l) => l.any((o) => o.isPlayable));
    if (!havePlayable && resolving) {
      // Await the same fetch; on timeout fall through with the
      // catalogue spec rows, which _readyVariants landing-resolves.
      await _resolveFuture
          ?.timeout(const Duration(seconds: 10), onTimeout: () {});
    } else if (!havePlayable && options.isEmpty && selected != null) {
      await _resolve()
          .timeout(const Duration(seconds: 10), onTimeout: () {});
    }
    if (!mounted) return const <MiniVariant>[];
    final s = selected;
    if (s == null) return const <MiniVariant>[];
    if (widget.item.type != 'movie' &&
        _episodeHidden(sources, widget.item.season, episode)) {
      return const <MiniVariant>[];
    }
    // Download-only but direct-file rows stream too (MLBD FSL).
    bool playable(StreamOption o) => o.isPlayable;
    final stream = options.where(playable).toList();
    var chosen = first != null && playable(first)
        ? first
        : (stream.isNotEmpty ? stream.first : null);
    var chosenSource = s;
    if (chosen == null) {
      // Selected site gave nothing playable in time: any other
      // website the background resolve already proved plays now,
      // instead of an empty Finding page.
      for (final candidate in sources) {
        final cached = _optsCache[_optKey(candidate)] ?? const [];
        final hit = cached.where(playable).firstOrNull;
        if (hit != null) {
          chosen = hit;
          chosenSource = candidate;
          break;
        }
      }
    }
    if (chosen == null && mounted) {
      // Pack-only / dead primary: other websites get their turn
      // before the mini page may say no stream.
      final other = await _tryOtherSources(s);
      if (other != null) {
        chosen = other.$2;
        chosenSource = other.$1;
      }
    }
    if (chosen == null) return const <MiniVariant>[];
    await saveContinue(ContinueEntry(
        title: widget.item.title,
        year: widget.item.year,
        type: widget.item.type,
        poster: poster,
        site: chosenSource.site,
        pageUrl: chosenSource.pageUrl,
        episode: episode,
        season: widget.item.season,
        updated: DateTime.now().millisecondsSinceEpoch));
    var ready = await _readyVariants(
        chosen, first != null ? (firstSource ?? s) : chosenSource,
        // options rows belong to the selected source even when the
        // chosen stream came from another website's cache.
        optionsSource: s,
        keepFirst: first != null);
    if (ready.isEmpty &&
        mounted &&
        watch.elapsed < const Duration(seconds: 20)) {
      // Every queued server was landing/dead: other websites race
      // before giving up (re-resolving the same dead primary was
      // the old loop). Past the budget, honest empty + Retry.
      final other = await _tryOtherSources(chosenSource);
      if (other != null && mounted) {
        ready = await _readyVariants(other.$2, other.$1);
      }
    }
    return <MiniVariant>[
      for (final v in ready)
        MiniVariant(
          url: v.$2.url,
          label: v.$2.label,
          siteName: v.$1.siteName,
          audio: showAudioLabel(v.$1, v.$2),
          quality: v.$2.quality,
          // Per-server referer: a resolved embed's CDN checks its
          // own embed origin, and auto-next must not carry the
          // previous server's page URL to a different host.
          referer:
              v.$2.referer.isNotEmpty ? v.$2.referer : v.$1.pageUrl,
          status: v.$2.status,
        ),
    ];
  }

  /// The ready cross-source queue for [o] on [s] (landing embeds
  /// resolved to files, downloads and duplicates dropped).
  Future<List<(ShowSource, StreamOption)>> _readyVariants(
      StreamOption o, ShowSource s,
      {ShowSource? optionsSource, bool keepFirst = false}) async {
    // Cross-source queue (old watch page): chosen server first,
    // then the selected site's other servers, then every other
    // catalogue website's resolved servers in priority order.
    // Source / Audio / Quality in the player switch inside this
    // queue with the position preserved; a dead server auto-nexts
    // to the next website instead of stranding the player.
    // Background pre-resolve gets a short grace window only, so
    // Play never waits on the slowest site.
    final pre = _preResolve;
    if (pre != null) {
      await pre.timeout(const Duration(seconds: 2), onTimeout: () {});
      if (!mounted) return const <(ShowSource, StreamOption)>[];
    }
    final variants = <(ShowSource, StreamOption)>[];
    final seenUrl = <String>{};
    void addVariant(ShowSource src, StreamOption x) {
      if ((x.isDownload && !x.isDirect) || variants.length >= 60) return;
      if (isAdStreamUrl(x.url)) return; // ad/preview never queued
      if (!seenUrl.add(x.url)) return;
      variants.add((src, x));
    }

    addVariant(s, o);
    // options belong to the currently selected source, which an
    // auto-next may have changed since the tapped server's row.
    for (final x in options) {
      addVariant(optionsSource ?? s, x);
    }
    for (final src in sources) {
      if (identical(src, s) || identical(src, optionsSource)) continue;
      for (final x in _optsCache[_optKey(src)] ?? const <StreamOption>[]) {
        addVariant(src, x);
      }
    }
    // Never hand landing HTML to the player: while _resolve() is
    // still running, options are raw catalogue spec rows (Rtally
    // Vidara/LuluVid/FileMoon embed pages), and Play Now / a server
    // tap in that window fed the embed page to ExoPlayer
    // (ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED). Resolve each
    // embed to its actual file here too; one that will not resolve
    // drops out and the next server in the queue plays instead.
    var landingSeen = 0;
    final readyLists = await Future.wait([
      for (final v in variants)
        if (v.$2.isLanding && ++landingSeen <= 12)
          resolveLandingOptions([v.$2])
              .timeout(const Duration(seconds: 14),
                  onTimeout: () => const <StreamOption>[])
        else if (v.$2.isLanding)
          Future<List<StreamOption>>.value(const [])
        else
          Future<List<StreamOption>>.value([v.$2]),
    ]);
    final ready = <(ShowSource, StreamOption)>[];
    final readyUrls = <String>{};
    for (var i = 0; i < variants.length; i++) {
      for (final x in readyLists[i]) {
        if (!isAdStreamUrl(x.url) && readyUrls.add(x.url)) {
          ready.add((variants[i].$1, x));
        }
      }
    }
    // Verify before Play Now starts: probe the queue head in
    // parallel (detail probing may already have), then best
    // first — proven green, then yellow, proven-dead last. A
    // manual server tap (keepFirst) still plays that server
    // first unless it is proven dead and a usable one exists.
    await Future.wait([
      for (final v in ready.take(12))
        if (v.$2.status == -1 && (!v.$2.isDownload || v.$2.isDirect))
          probeStreamUrl(v.$2.url,
                  referer:
                      v.$2.referer.isNotEmpty ? v.$2.referer : v.$1.pageUrl)
              .then((int st) => v.$2.status = st)
              .catchError((Object _) => v.$2.status = 1),
      // Bounded grace: a slow probe must not strand Play Now;
      // unprobed rows go yellow and auto-next covers them.
    ]).timeout(const Duration(seconds: 4), onTimeout: () => const []);
    for (final v in ready) {
      if (v.$2.status == -1) v.$2.status = 1;
    }
    final order = <(ShowSource, StreamOption), int>{
      for (var i = 0; i < ready.length; i++) ready[i]: i
    };
    ready.sort((a, b) {
      // Deepto title plays from Deepto: a green MLBD backup must
      // not jump ahead of a yellow (unprobed) Deepto stream.
      // Proven-dead Deepto (status 0) still yields to backup.
      final aDeepto = a.$1.site == 'deeptoplay' && a.$2.status != 0;
      final bDeepto = b.$1.site == 'deeptoplay' && b.$2.status != 0;
      if (aDeepto != bDeepto) return aDeepto ? -1 : 1;
      if (a.$2.status != b.$2.status) {
        return b.$2.status.compareTo(a.$2.status);
      }
      return (order[a] ?? 0).compareTo(order[b] ?? 0);
    });
    if (keepFirst && o.status != 0) {
      // Manual tap first: the tapped row itself, or the file its
      // landing embed resolved to (readyLists[0]).
      final mine = <String>{
        o.url,
        if (readyLists.isNotEmpty)
          for (final x in readyLists[0]) x.url,
      };
      final at = ready.indexWhere((v) => mine.contains(v.$2.url));
      if (at > 0) ready.insert(0, ready.removeAt(at));
    }
    return ready;
  }

  Future<void> _pickSource() async {
    final picked = await showModalBottomSheet<ShowSource>(
      context: context,
      builder: (sheet) => ConstrainedBox(
        constraints:
            BoxConstraints(maxHeight: MediaQuery.sizeOf(sheet).height * .7),
        child: ListView(shrinkWrap: true, children: [
        ListTile(title: Text(tr('Source'))),
        for (var i = 0; i < sources.length; i++) ...[
          // Old Source menu: website heading, title rows under it.
          if (i == 0 || sources[i].site != sources[i - 1].site)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 2),
              child: Text(sources[i].siteName,
                  style: const TextStyle(
                      fontSize: 13, fontWeight: FontWeight.w800)),
            ),
          ListTile(
            leading: Icon(sources[i] == selected
                ? Icons.radio_button_checked
                : Icons.radio_button_unchecked),
            title: Text(sources[i].title),
            subtitle: Text(
                '${sources[i].dub ? 'DUB · ' : ''}${i == 0 ? tr('Best match') : tr('Found')}${sources[i].hasVideo ? '' : ' · ${tr('no video proof')}'}'),
            trailing: sources[i] == selected
                ? const Icon(Icons.check)
                : null,
            onTap: () => Navigator.pop(sheet, sources[i]),
          ),
        ],
        ]),
      ),
    );
    if (picked != null && mounted) {
      setState(() {
        selected = picked;
        _manualSource = true; // manual pick is never auto-overridden
      });
      _resolve();
    }
  }

  /// Genre chip tap: catalogue titles tagged with that genre
  /// (meta word match, same lane as the Genres chip rows).
  void _openGenre(String genre) {
    final cat = ShowCatalogue.loaded;
    if (cat == null) return;
    final variants = <String>[
      genre.toLowerCase(),
      if (genre == 'Science Fiction') 'sci-fi',
      if (genre == 'Sci-Fi') 'science fiction',
    ];
    var items = const <ShowItem>[];
    for (final v in variants) {
      items = cat.browse(word: v, limit: 60);
      if (items.isNotEmpty) break;
    }
    pushOnce(
        context,
        MaterialPageRoute<void>(
            builder: (_) => _RowPage(genre, items,
                onOpen: (it) => pushOnce(
                    context,
                    MaterialPageRoute<void>(
                        builder: (_) => ShowDetail(it,
                            preferredSite: it.sources.isEmpty
                                ? ''
                                : it.sources.first.site))))));
  }

  Widget _siteIcon(ShowSource s) {
    final host = Uri.tryParse(s.origin.isNotEmpty ? s.origin : s.pageUrl)
            ?.host ??
        '';
    Widget letter() => Container(
          width: 38,
          height: 38,
          alignment: Alignment.center,
          decoration: BoxDecoration(
              color: Theme.of(context)
                  .colorScheme
                  .onSurface
                  .withValues(alpha: .08),
              borderRadius: BorderRadius.circular(10)),
          child: Text(
              s.siteName.isEmpty ? '?' : s.siteName[0].toUpperCase(),
              style: const TextStyle(fontWeight: FontWeight.w800)),
        );
    if (host.isEmpty) return letter();
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: CachedImage(
        'https://www.google.com/s2/favicons?sz=64&domain=$host',
        width: 38,
        height: 38,
        cacheWidth: 76,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => letter(),
      ),
    );
  }

  String _runtimeLabel(int min) => min >= 60
      ? tr('{h}h {m}m')
          .replaceAll('{h}', '${min ~/ 60}')
          .replaceAll('{m}', '${min % 60}')
      : tr('{m}m').replaceAll('{m}', '$min');

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final c = Theme.of(context).colorScheme;
    final width = MediaQuery.sizeOf(context).width;
    final heroH = width * 11 / 16;
    // Old meta line: Movie · DUB · Dual Audio · 1080p | 720p |
    // 480p · 25 Apr 2012 (United States of America). Every part
    // evidence only: dual from catalogue langs/meta, qualities
    // from resolved/spec servers, date/country from TMDB.
    final dualAudio = sources.any((x) =>
        x.langs.split(',').where((e) => e.trim().isNotEmpty).length > 1 ||
        x.meta.toLowerCase().contains('dual') ||
        x.title.toLowerCase().contains('dual audio'));
    if (!identical(_qualitySrc, sources) ||
        _qualityEp != episode ||
        _qualityOptLen != options.length) {
      _qualitySrc = sources;
      _qualityEp = episode;
      _qualityOptLen = options.length;
      _qualityCache = <int>{
        for (final o in options)
          if (o.quality > 0) o.quality,
        for (final src in sources)
          for (final o in specOptions(src,
              episode: episode, season: item.season))
            if (o.quality > 0) o.quality,
      }.toList()
        ..sort((a, b) => b.compareTo(a));
    }
    final qualities = _qualityCache;
    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    var dateLabel = item.year;
    final dateParts = _releaseDate.split('-');
    if (dateParts.length == 3) {
      final m = int.tryParse(dateParts[1]) ?? 0;
      final d = int.tryParse(dateParts[2]) ?? 0;
      if (m >= 1 && m <= 12 && d > 0) {
        dateLabel = '$d ${months[m - 1]} ${dateParts[0]}';
      }
    }
    if (_country.isNotEmpty && dateLabel.isNotEmpty) {
      dateLabel = '$dateLabel ($_country)';
    }
    final websiteCount = sources.map((x) => x.site).toSet().length;
    final meta = <String>[
      tr(item.type == 'movie' ? 'Movie' : 'Series'),
      if (item.dub || sources.any((x) => x.dub)) 'DUB',
      if (dualAudio) tr('Dual Audio'),
      if (_runtimeMin > 0) _runtimeLabel(_runtimeMin),
      if (_rating > 0) '★ ${_rating.toStringAsFixed(1)}',
      if (qualities.isNotEmpty)
        qualities.map((q) => '${q}p').join(' | '),
      if (item.season > 0)
        tr('Season {n}').replaceAll('{n}', '${item.season}'),
      if (dateLabel.isNotEmpty) dateLabel,
    ].join(' · ');
    return Scaffold(
      body: ListView(padding: EdgeInsets.zero, children: [
        // Old hero: 16/11 backdrop fading into the page, glass X
        // top-left, poster overlapping the hero's bottom edge.
        Stack(clipBehavior: Clip.none, children: [
          SizedBox(
            width: width,
            height: heroH,
            child: Stack(fit: StackFit.expand, children: [
              _posterImage(context, _backdrop,
                  width: width,
                  height: heroH,
                  cacheWidth: 780,
                  fallbacks: [
                    poster,
                    item.poster,
                    for (final s in sources) s.poster,
                  ]),
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.black.withValues(alpha: .25),
                      Colors.transparent,
                      Theme.of(context).scaffoldBackgroundColor,
                    ],
                    stops: const [0, .55, 1],
                  ),
                ),
              ),
            ]),
          ),
          Positioned(
            left: 14,
            top: MediaQuery.paddingOf(context).top + 10,
            child: ClipOval(
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
                child: Material(
                  color: Colors.black.withValues(alpha: .38),
                  child: IconButton(
                    tooltip: tr('Close'),
                    icon: const Icon(Icons.close, color: Colors.white),
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            left: 16,
            bottom: -44,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: _posterImage(context, poster,
                  width: 104,
                  height: 156,
                  cacheWidth: 342,
                  fallbacks: [
                    item.poster,
                    for (final s in sources) s.poster
                  ]),
            ),
          ),
        ]),
        // Title + meta beside the overlapping poster.
        Padding(
          padding: const EdgeInsets.fromLTRB(136, 10, 16, 0),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 58),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(item.title,
                      style: const TextStyle(
                          fontSize: 22, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 6),
                  Text(meta,
                      style:
                          TextStyle(fontSize: 12.5, color: c.onSurfaceVariant)),
                ]),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_genres.isNotEmpty) ...[
                  Wrap(spacing: 8, runSpacing: 8, children: [
                    for (final g in _genres)
                      ActionChip(
                          label: Text(g), onPressed: () => _openGenre(g)),
                  ]),
                  const SizedBox(height: 12),
                ],
                if (_tagline.isNotEmpty) ...[
                  Text(_tagline,
                      style: TextStyle(
                          fontStyle: FontStyle.italic,
                          color: c.onSurfaceVariant)),
                  const SizedBox(height: 10),
                ],
                if (_cast.isNotEmpty) ...[
                  const SizedBox(height: 18),
                  Text(tr('Cast'),
                      style: const TextStyle(
                          fontSize: 17, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 10),
                  SizedBox(
                    height: 140 * fontGrow(context),
                    child: ListView.separated(
                      addAutomaticKeepAlives: false,
                      scrollDirection: Axis.horizontal,
                      itemCount: _cast.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 12),
                      itemBuilder: (_, i) {
                        final p = _cast[i];
                        final name = '${p['name'] ?? ''}';
                        final photo = p['profile_path'];
                        final character = '${p['character'] ?? ''}';
                        return GestureDetector(
                          onTap: () => openCastPerson(context, p),
                          child: SizedBox(
                            width: 76,
                            child: Column(children: [
                              ClipOval(
                                child: photo is String && photo.isNotEmpty
                                    ? CachedImage(
                                        'https://image.tmdb.org/t/p/w185$photo',
                                        width: 68,
                                        height: 68,
                                        cacheWidth: 185,
                                        fit: BoxFit.cover,
                                        errorBuilder: (_, __, ___) =>
                                            _castInitial(name, c),
                                      )
                                    : _castInitial(name, c),
                              ),
                              const SizedBox(height: 6),
                              Text(name,
                                  maxLines: 2,
                                  textAlign: TextAlign.center,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600)),
                              if (character.isNotEmpty)
                                Text(character,
                                    maxLines: 1,
                                    textAlign: TextAlign.center,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                        fontSize: 11,
                                        color: c.onSurfaceVariant)),
                            ]),
                          ),
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: 18),
                ],
                Text(tr('Storyline'),
                    style: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.w700)),
                const SizedBox(height: 6),
                // Full width, untruncated; honest placeholder when
                // neither TMDB nor the catalogue has a storyline.
                Text(overview.isNotEmpty
                    ? overview
                    : tr('No storyline available yet.')),
                const SizedBox(height: 20),
                // Old Play Now pill under Storyline, before Where.
                // Always visible and tappable: catalogue sources are
                // ready immediately, and the stream resolve runs in
                // the background — it must never disable this button
                // or strand it on a grey "Finding…" pill. A tap
                // while resolving opens the mini-player page, which
                // shows the loading state until a server is ready.
                SizedBox(
                  width: double.infinity,
                  height: 50,
                  child: FilledButton.icon(
                    onPressed: _playNow,
                    style: FilledButton.styleFrom(
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(999))),
                    icon: const Icon(Icons.play_arrow),
                    label: Text(tr('Play Now')),
                  ),
                ),
                const SizedBox(height: 22),
                // Where header: distinct websites count (old
                // "Where to watch · 5 websites") + Source sheet.
                // Season/episode selector is inside the mini
                // player, never on this card (Ruposh 2026-12-24).
                Row(children: [
                  Expanded(
                    child: Text(
                        '${tr('Where to watch')} · $websiteCount ${tr('websites')}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 17, fontWeight: FontWeight.w700)),
                  ),
                  IconButton(
                    tooltip: tr('Source'),
                    icon: const Icon(Icons.layers_outlined),
                    onPressed: sources.isEmpty ? null : _pickSource,
                  ),
                ]),
                const SizedBox(height: 10),
                // Grouped by website like old: site card, title
                // rows inside, Best match on the first website,
                // Found on the rest. Row tap opens that website's
                // title page (Where rule); Play/Source stay in-app.
                for (var si = 0; si < sources.length; si++)
                  if (si == 0 || sources[si].site != sources[si - 1].site) ...[
                    Glass(
                      radius: 18,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 10),
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(children: [
                              _siteIcon(sources[si]),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(sources[si].siteName,
                                    style: const TextStyle(
                                        fontWeight: FontWeight.w700)),
                              ),
                              Text(
                                  si == 0
                                      ? tr('Best match')
                                      : tr('Found'),
                                  style: const TextStyle(fontSize: 11)),
                            ]),
                            for (var sj = si;
                                sj < sources.length &&
                                    sources[sj].site == sources[si].site;
                                sj++)
                              InkWell(
                                onTap: sources[sj].pageUrl.isEmpty
                                    ? null
                                    : () => browse(sources[sj].pageUrl),
                                child: Padding(
                                  padding: const EdgeInsets.only(
                                      left: 50, top: 8, bottom: 2),
                                  child: Row(children: [
                                    Expanded(
                                      child: Text(
                                          sources[sj].site ==
                                                  'deeptoplay'
                                              ? (sources[sj].hasVideo
                                                  ? tr('{t} · will play on Deepto Play itself (incl. VIP)')
                                                      .replaceAll('{t}',
                                                          sources[sj].title)
                                                  : tr('{t} · Deepto Play search page (exact page not in catalogue)')
                                                      .replaceAll('{t}',
                                                          sources[sj].title))
                                              : (sources[sj].site ==
                                                          'mlsbd' &&
                                                      !sources[sj]
                                                          .hasVideo
                                                  ? tr('{t} · MLSBD search page (backup, exact page not in catalogue)')
                                                      .replaceAll(
                                                          '{t}',
                                                          sources[sj]
                                                              .title)
                                                  : (sources[sj]
                                                          .hasVideo
                                                      ? sources[sj].title
                                                      : '${sources[sj].title} · ${tr('no video proof')}')),
                                          maxLines: 1,
                                          overflow:
                                              TextOverflow.ellipsis,
                                          style: TextStyle(
                                              fontSize: 12.5,
                                              color:
                                                  c.onSurfaceVariant)),
                                    ),
                                    if (sources[sj].dub)
                                      const Text('DUB',
                                          style: TextStyle(
                                              fontSize: 11,
                                              fontWeight:
                                                  FontWeight.w700)),
                                    if (sources[sj] == selected) ...[
                                      const SizedBox(width: 6),
                                      Icon(Icons.check_circle,
                                          size: 18, color: c.primary),
                                    ],
                                    const SizedBox(width: 4),
                                    const Icon(Icons.open_in_browser,
                                        size: 18),
                                  ]),
                                ),
                              ),
                          ]),
                    ),
                    const SizedBox(height: 8),
                  ],
                if (_similar.isNotEmpty) ...[
                  const SizedBox(height: 18),
                  Text(tr('More like this'),
                      style: const TextStyle(
                          fontSize: 17, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 10),
                  SizedBox(
                    height: 156 + 52 * fontGrow(context),
                    child: ListView.separated(
                      addAutomaticKeepAlives: false,
                      scrollDirection: Axis.horizontal,
                      itemCount: _similar.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 12),
                      itemBuilder: (_, i) {
                        final it = _similar[i];
                        return GestureDetector(
                          onTap: () => pushOnce(
                              context,
                              MaterialPageRoute<void>(
                                  builder: (_) => ShowDetail(it,
                                      preferredSite: it.sources.isEmpty
                                          ? ''
                                          : it.sources.first.site))),
                          child: SizedBox(
                            width: 104,
                            child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(14),
                                    child: _posterImage(context, it.poster,
                                        width: 104,
                                        height: 156,
                                        fallbacks: [
                                          for (final s in it.sources) s.poster
                                        ]),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(it.title,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600)),
                                  Text(
                                      '${it.year} · ${tr('{n} sources').replaceAll('{n}', '${it.sources.length}')}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                          fontSize: 11,
                                          color: c.onSurfaceVariant)),
                                ]),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ]),
        ),
      ]),
    );
  }

  Widget _castInitial(String name, ColorScheme c) => Container(
        width: 68,
        height: 68,
        alignment: Alignment.center,
        color: c.surfaceContainerHighest,
        child: Text(name.isEmpty ? '?' : name[0].toUpperCase(),
            style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
      );

}

/// Downloads (part 33): native engine rows with live progress first,
/// then saved links not started yet. Polls dlList once a second while
/// open (the community screen owns the channel handler, so no push).
/// Finished files land in Download/Onair; tap one to play it.
class DownloadsScreen extends StatefulWidget {
  const DownloadsScreen({super.key});
  @override
  State<DownloadsScreen> createState() => _DownloadsState();
}

class _DownloadsState extends State<DownloadsScreen> {
  List<DownloadEntry> items = [];
  List<Map> native = [];
  bool loading = true;
  bool _refreshing = false;
  final Set<String> _starting = {}; // urls with dlAdd in flight
  final Set<String> _acting = {}; // native ids with an action in flight
  String _lastSig = '';
  bool _startingAll = false;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    _refresh();
    _ensurePoll();
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_refreshing) return; // 1 s poll must not stack slow bridge calls
    _refreshing = true;
    try {
      final saved = await loadDownloads();
      final rows = await dlList();
      if (!mounted) return;
      // Identical poll tick (QUEUED/WAITING_WIFI/PAUSED rows do not
      // change): skip setState so the whole list does not rebuild
      // every second. Signature covers every rendered field.
      final sig = [
        for (final m in rows)
          '${m['id']}|${m['url']}|${m['name']}.${m['ext']}|${m['state']}|'
              '${m['done']}|${m['total']}|'
              '${m['speed']}|${m['progress']}|${m['error']}|${m['out']}',
        for (final d in saved) 'saved|${d.url}|${d.status}',
      ].join(';');
      if (sig != _lastSig || loading) {
        _lastSig = sig;
        setState(() {
          items = saved;
          native = rows;
          loading = false;
        });
      }
      // Nothing live: stop the 1 s poll (it rebuilt the whole list
      // every second forever). Actions below call _refresh directly
      // and restart it via _ensurePoll when a download goes live.
      final live = rows.any((m) =>
          m['state'] == 'RUNNING' ||
          m['state'] == 'SAVING' ||
          m['state'] == 'QUEUED' ||
          m['state'] == 'WAITING_WIFI');
      if (live) {
        _ensurePoll();
      } else {
        _poll?.cancel();
        _poll = null;
      }
    } catch (e) {
      // A bridge failure used to leave the spinner up forever.
      debugPrint('Downloads refresh failed: $e');
      if (mounted) setState(() => loading = false);
    } finally {
      _refreshing = false;
    }
  }

  void _ensurePoll() {
    _poll ??= Timer.periodic(const Duration(seconds: 1), (_) => _refresh());
  }

  static String _size(num b) {
    if (b < 0) return '?';
    const u = ['B', 'KB', 'MB', 'GB', 'TB'];
    var v = b.toDouble();
    var i = 0;
    while (v >= 1024 && i < 4) {
      v /= 1024;
      i++;
    }
    return i == 0 ? '$b B' : '${v.toStringAsFixed(2)}${u[i]}';
  }

  static String _stateLabel(String s) => switch (s) {
        'QUEUED' => tr('Queued'),
        'RUNNING' => tr('Downloading'),
        'SAVING' => tr('Saving'),
        'WAITING_WIFI' => tr('Waiting for Wi-Fi'),
        'PAUSED' => tr('Paused'),
        'DONE' => tr('Done'),
        'FAILED' => tr('Failed'),
        _ => s,
      };

  Future<bool> _start(DownloadEntry d, {bool quiet = false}) async {
    // Double-tap queued the same file twice in the native engine.
    if (!_starting.add(d.url)) return false;
    if (mounted) setState(() {});
    try {
      return await _startInner(d, quiet: quiet);
    } finally {
      _starting.remove(d.url);
      if (mounted) setState(() {});
    }
  }

  Future<bool> _startInner(DownloadEntry d, {bool quiet = false}) async {
    final fn = d.displayFileName;
    final dot = fn.lastIndexOf('.');
    final name = dot > 0 ? fn.substring(0, dot) : fn;
    final ext = dot > 0 ? fn.substring(dot + 1) : 'mp4';
    final r = await dlAdd(d.url, name, ext, referer: d.ref);
    final ok = r['ok'] == true;
    if (!mounted) return ok;
    // Queue start-all: one summary at the end, not a snackbar per file.
    if (!quiet) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(ok
            ? (r['error'] ?? tr('Download started'))
            : '${r['error'] ?? tr('Download could not start')}')));
    }
    await _refresh();
    return ok;
  }

  /// Start every saved link in order (queue): each dlAdd probes then
  /// enqueues natively, so this stays sequential and stoppable by
  /// leaving the screen between items.
  Future<void> _startAllSaved(List<DownloadEntry> saved) async {
    if (_startingAll) return;
    _startingAll = true;
    if (mounted) setState(() {});
    try {
      var started = 0;
      for (final d in saved) {
        if (!mounted) return;
        if (await _start(d, quiet: true)) started++;
      }
      if (mounted) {
        // Honest count: dlAdd refuses landing pages, so claiming
        // every saved link queued was false when some were refused.
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(started == saved.length
                ? tr('{n} downloads queued').replaceAll('{n}', '$started')
                : tr('{a}/{b} downloads queued, the rest did not start')
                    .replaceAll('{a}', '$started')
                    .replaceAll('{b}', '${saved.length}'))));
      }
    } finally {
      _startingAll = false;
      if (mounted) setState(() {});
    }
  }

  static String _eta(num total, num done, num speed) {
    if (total <= 0 || speed <= 0 || done >= total) return '';
    final sec = ((total - done) / speed).ceil();
    if (sec < 60) return tr('~{n}s left').replaceAll('{n}', '$sec');
    if (sec < 3600) return tr('~{n}m left').replaceAll('{n}', '${(sec / 60).ceil()}');
    return tr('~{n}h left').replaceAll('{n}', (sec / 3600).toStringAsFixed(1));
  }

  Future<void> _nativeAction(String action, Map m) async {
    // Double-tap pause/resume/remove fired the bridge call twice
    // (remove-then-remove, resume racing pause).
    final key = '$action:${m['id']}';
    if (!_acting.add(key)) return;
    try {
      await dlAction(action, (m['id'] as num?)?.toInt() ?? 0);
      await _refresh();
    } finally {
      _acting.remove(key);
    }
  }

  Widget _nativeRow(Map m) {
    final state = '${m['state']}';
    final total = (m['total'] as num?) ?? -1;
    final done = (m['done'] as num?) ?? 0;
    final speed = (m['speed'] as num?) ?? 0;
    final prog = (m['progress'] as num?)?.toDouble() ?? -1;
    final live = state == 'RUNNING' || state == 'SAVING' ||
        state == 'QUEUED' || state == 'WAITING_WIFI';
    final detail = [
      _stateLabel(state),
      if (total > 0) '${_size(done)} / ${_size(total)}' else _size(done),
      if (state == 'RUNNING' && speed > 0) '${_size(speed)}/s',
      if (state == 'RUNNING' && _eta(total, done, speed).isNotEmpty)
        _eta(total, done, speed),
      if (state == 'FAILED' && m['error'] != null && '${m['error']}'.isNotEmpty)
        '${m['error']}',
    ].join(' · ');
    return ListTile(
      key: ValueKey('dl:${m['id']}:${m['url']}'),
      leading: Icon(state == 'DONE'
          ? Icons.download_done
          : state == 'FAILED'
              ? Icons.error_outline
              : Icons.downloading),
      title: Text('${m['name']}.${m['ext']}', maxLines: 2),
      subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(detail),
        if (live || state == 'PAUSED')
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: LinearProgressIndicator(
                // Native prog outside 0..1 asserts in debug / misdraws.
                value: prog >= 0 ? prog.clamp(0.0, 1.0) : (live ? null : 0)),
          ),
      ]),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        // Pause only where the engine honours it: SAVING is publishing
        // the finished file, a pause tap there did nothing (part 33).
        if (state == 'RUNNING' || state == 'QUEUED' ||
            state == 'WAITING_WIFI')
          IconButton(
            tooltip: tr('Pause'),
            icon: const Icon(Icons.pause),
            onPressed: () async {
              await _nativeAction('pause', m);
            },
          )
        else if (state == 'PAUSED' || state == 'FAILED')
          IconButton(
            tooltip: state == 'FAILED' ? tr('Retry download') : tr('Resume'),
            icon: const Icon(Icons.play_arrow),
            onPressed: () async {
              await _nativeAction('resume', m);
            },
          ),
        // No delete while SAVING: removing mid-publish races the file
        // landing in Download/Onair with its row already gone.
        if (state != 'SAVING')
          IconButton(
            tooltip: tr('Delete'),
            icon: const Icon(Icons.delete_outline),
            onPressed: () async {
              await _nativeAction('remove', m);
            },
          ),
      ]),
      onTap: state == 'DONE' && '${m['out']}'.isNotEmpty
          ? () => play(['${m['out']}'], ['${m['name']}'], 0)
          : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final nativeUrls = {for (final m in native) '${m['url']}'};
    final saved = items.where((d) => !nativeUrls.contains(d.url)).toList();
    return Scaffold(
      appBar: AppBar(title: const Text('Downloads'), actions: [
        if (native.any((m) =>
            m['state'] == 'RUNNING' || m['state'] == 'QUEUED'))
          IconButton(
            tooltip: tr('Pause all'),
            icon: const Icon(Icons.pause_circle_outline),
            onPressed: () async {
              await dlAction('pauseAll');
              await _refresh();
            },
          ),
        if (native.any(
            (m) => m['state'] == 'PAUSED' || m['state'] == 'FAILED'))
          IconButton(
            tooltip: tr('Resume all'),
            icon: const Icon(Icons.play_circle_outline),
            onPressed: () async {
              await dlAction('startAll');
              await _refresh();
            },
          ),
        if (native.isNotEmpty || items.isNotEmpty)
          IconButton(
            tooltip: tr('Delete finished + saved links'),
            icon: const Icon(Icons.delete_sweep_outlined),
            onPressed: () async {
              final yes = await showDialog<bool>(
                context: context,
                builder: (d) => AlertDialog(
                  title: Text(tr('Delete finished + saved links?')),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(d, false),
                        child: Text(tr('No'))),
                    FilledButton(
                        onPressed: () => Navigator.pop(d, true),
                        child: Text(tr('Delete'))),
                  ],
                ),
              );
              if (yes != true) return;
              await dlAction('clearFinished');
              await clearDownloads();
              await _refresh();
            },
          ),
      ]),
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : native.isEmpty && saved.isEmpty
              ? Center(
                  child: Text(tr('No downloads yet') +
                      '\n' +
                      tr('Add one with the download button beside a server on the title page')))
              // Builder, not children: the 1 s progress poll rebuilt
              // every native+saved row each tick, however long the list.
              : ListView.builder(
                  addAutomaticKeepAlives: false,
                  itemCount: native.length +
                      (saved.isEmpty ? 0 : saved.length + 1),
                  itemBuilder: (_, i) {
                    if (i < native.length) return _nativeRow(native[i]);
                    final j = i - native.length;
                    if (j == 0) {
                      return Padding(
                        padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
                        child: Row(children: [
                          Expanded(
                            child: Text('Saved links (${saved.length})',
                                style: const TextStyle(
                                    fontWeight: FontWeight.w700)),
                          ),
                          TextButton.icon(
                            onPressed: _startingAll
                                ? null
                                : () => _startAllSaved(saved),
                            icon: const Icon(Icons.playlist_play),
                            label: Text(
                                _startingAll ? tr('Starting…') : tr('Start all')),
                          ),
                        ]),
                      );
                    }
                    final d = saved[j - 1];
                    return ListTile(
                      key: ValueKey('saved:${d.url}'),
                      leading: const Icon(Icons.download_outlined),
                      title: Text(d.title, maxLines: 2),
                      subtitle: Text('${d.label} · ${d.site}\n'
                          '${d.displayFileName} · ${d.status}'),
                      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                        IconButton(
                          tooltip: tr('Start download'),
                          icon: _starting.contains(d.url)
                              ? const SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2))
                              : const Icon(Icons.download),
                          onPressed: _starting.contains(d.url)
                              ? null
                              : () => _start(d),
                        ),
                        IconButton(
                          tooltip: tr('Delete'),
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () async {
                            await removeDownload(d.url);
                            await _refresh();
                          },
                        ),
                      ]),
                      // Native player only; website is Where to watch.
                      onTap: () => play([d.url], [d.title], 0,
                          referer: d.ref.isEmpty ? null : d.ref),
                    );
                  },
                ),
    );
  }
}
