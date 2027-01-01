import 'dart:async';
import 'net_image.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show Uint8List;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;

import 'adult.dart';
import 'adult_fetch.dart'
    show
        AdultSite,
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
import 'api_sources.dart';
import 'cast.dart';
import 'bridge.dart';
import 'mini_player.dart';
import 'show_fetch.dart';
import 'theme.dart';
import 'i18n.dart' show tr;
import 'voice_input.dart';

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

/// Show chip rail, in old order minus Anime and Drama Rush
/// (both are bottom-nav tabs since 2026-12-28, Ruposh; 18+ Adult
/// and Cast likewise). Each chip swaps the rows below it. The
/// 'Anime' rows stay in _oldRows for the standalone Anime tab;
/// Show search still finds anime titles (catalogue search is
/// unchanged) — only the section chips left.
const _chips = [
  'Trending', 'Movies', 'Series', 'Asian', 'Deshi', 'Genres',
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
          // .13, not .07: on the black theme a .07 box read as a
          // blank rectangle, not a loading poster (problems
          // 4/36) — the placeholder must be visible as one.
          color:
              Theme.of(context).colorScheme.onSurface.withValues(alpha: .13),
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
  static const double _itemWidth = 74;
  static const double _height = 106;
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
    if (_covered) {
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
      // Item-aligned seed: set/2 landed half a slot in when the
      // row count was odd, so the first logo sat offset/half-cut
      // at the edge (problem 38).
      pos = (widget.itemCount ~/ 2) * _itemWidth;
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
                clipBehavior: Clip.none,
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
  const ShowScreen({super.key, this.animeOnly = false});
  // Standalone Anime tab (2026-12-28): chip fixed to 'Anime',
  // header 'Anime', search scoped to Anime, and no Show hero /
  // Continue / Platforms / AI card / chip rail duplication.
  // Rows (incl. the 18+ Hentai tile at the end), search, detail
  // and playback are the exact same code as the Show tab.
  final bool animeOnly;
  @override
  State<ShowScreen> createState() => _ShowScreenState();
}

class _ShowScreenState extends State<ShowScreen> {
  // Instant paint when another tab/search already warmed the
  // catalogue: first Show tap must not replay the loading
  // skeleton for a catalogue that is already in memory.
  ShowCatalogue? cat = ShowCatalogue.loaded;
  String? error;
  late String chip = widget.animeOnly ? 'Anime' : 'Trending';
  bool searchOpen = false;
  late String searchKind =
      widget.animeOnly ? 'Anime' : 'Movie / Series';
  String query = '';
  List<ContinueEntry> cont = [];
  final searchBox = TextEditingController();
  Timer? _searchDebounce;
  // Problem 68: box text ahead of the debounced [query]. While
  // they differ the results below are for the OLD text, so the
  // heading must follow the box and 'Nothing found' must never
  // flash for a query that has not run yet (box DA, results
  // 'D Nothing found').
  String _pendingQuery = '';
  // Typing lag (Ruposh 2026-12-29): every keystroke setState()d
  // the whole Show page (results grid + poster cards rebuilt
  // per letter). The heading/spinner now follow this notifier
  // alone; the page rebuilds once, when the debounced query
  // actually lands.
  final ValueNotifier<int> _pendingTick = ValueNotifier<int>(0);
  bool get _searchPending =>
      _pendingQuery.trim() != query.trim();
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
  // Seated hero slides (problem 7): once a hero list is showing it
  // is kept until a real Trending list replaces it — a gate flip
  // (row key changes), a catalogue reload clearing _rowItems, or
  // an empty TMDB answer used to drop the hero back to the
  // catalogue-browse fallback and then swap again seconds later,
  // so the hero changed between visits seconds apart.
  List<ShowItem> _heroItems = const [];
  String _heroKey = '';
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
    for (var i = from; i < items.length && urls.length < 4; i++) {
      final p = items[i].poster;
      if (badPoster(p)) continue;
      // Same sized URL the card loads, else the disk-cache file
      // name differs and the prefetch warms nothing.
      final u = _sizedPoster(p, 240);
      if (_prefetched.add(u)) urls.add(u);
    }
    if (urls.isEmpty) return;
    if (_prefetched.length > 3000) _prefetched.clear();
    // Same headers the card race loads with: headerless prefetch
    // was a different flight key, so a card scrolling into a
    // warming poster started a second download of the same URL
    // instead of joining (and promoting) the queued prefetch
    // flight (Part 2 net_image promotion).
    DiskImage.prefetchEntries(<(String, Map<String, String>)>[
      for (final String u in urls) (u, imageHeadersFor(u)),
    ]);
  }

  /// Warm the next hero slides' exact race URL (backdrop/poster
  /// sized w780, same headers) before the 4s auto-advance lands
  /// on them: PageView built a slide only as it slid in, so
  /// every next hero started as a blank clapper box and filled
  /// seconds late (problem 36). Prefetch class only uses spare
  /// capacity; a slide becoming visible joins and promotes its
  /// queued flight instead of starting over.
  void _prefetchHero(List<ShowItem> items, int from) {
    if (verticalScrollingNow) return;
    final entries = <(String, Map<String, String>)>[];
    for (var i = from; i < items.length && entries.length < 2; i++) {
      final m = items[i];
      final primary = !badPoster(m.backdrop) ? m.backdrop : m.poster;
      if (badPoster(primary)) continue;
      final u = _sizedPoster(primary, 780);
      if (_prefetched.add(u)) entries.add((u, imageHeadersFor(u)));
    }
    if (entries.isEmpty) return;
    if (_prefetched.length > 3000) _prefetched.clear();
    DiskImage.prefetchEntries(entries);
  }

  /// Warm Continue posters from the saved entries themselves
  /// (the poster saved at play time, usually already disk-cached
  /// from detail/hero) as soon as the pref lands — before the
  /// catalogue decode finishes, so the row paints with posters
  /// instead of blank boxes filling late (problem 36).
  /// Adult-platform entries are not warmed while the gate is
  /// closed, matching the row's own visibility rule.
  void _prefetchContinue(List<ContinueEntry> entries) {
    final warm = <(String, Map<String, String>)>[];
    for (final e in entries) {
      if (warm.length >= 8) break;
      if (!AdultGate.open &&
          adultPlatforms
              .any((x) => x.toLowerCase() == e.site.toLowerCase())) {
        continue;
      }
      if (badPoster(e.poster)) continue;
      final u = _sizedPoster(e.poster, 240);
      if (_prefetched.add(u)) warm.add((u, imageHeadersFor(u)));
    }
    if (warm.isEmpty) return;
    if (_prefetched.length > 3000) _prefetched.clear();
    DiskImage.prefetchEntries(warm);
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
  // Rows painted instantly from the catalogue while their TMDB
  // Worker row is still in flight (problem 4: Now Playing sat as
  // blank skeleton rectangles for the whole round-trip even
  // though the catalogue was already loaded and _catalogueRow
  // fills from it anyway). Seeded keys still count as pending
  // for the TMDB fetch; landing removes the mark.
  final Set<String> _rowSeeded = {};
  // In-flight/completed TMDB row fetches by path|type|adult.
  // Started in initState for the first Trending rows so the
  // Worker round-trip overlaps the catalogue decode instead of
  // starting only after it (problems 2/4: decode ~5s, then row
  // skeletons for another full fetch). tmdbRowItems caches only
  // completed rows, so without this map _loadRows would issue a
  // duplicate request for a fetch already in flight.
  final Map<String, Future<List<ShowItem>>> _rowFetch = {};
  Future<List<ShowItem>> _fetchRow(_ShowRow row, bool adult) =>
      _rowFetch.putIfAbsent('${row.path}|${row.type}|$adult',
          () => tmdbRowItems(row.path, row.type, adult: adult));
  String _searchKey = '';
  List<ShowItem> _searchCache = const [];
  // Infinite scroll (Ruposh 2026-12-31): catalogue search was
  // capped at its default limit 60 and the grid simply ended.
  // The limit grows by 60 at the scroll bottom (and while the
  // shown grid is too short to scroll); a page shorter than
  // the limit is the real end.
  String _searchBaseKey = '';
  int _searchLimit = 60;
  int _searchFound = 0;
  bool _searchMoreBusy = false;
  // Row continuation: every chip row seats 24, but thousands
  // sit behind it in the catalogue. _rowSkip is the next
  // catalogue offset per row key, shared by the horizontal
  // row end, the main-page bottom feed and (as a starting
  // point) the row grid page, so no poster repeats across
  // them; _rowEnd marks rows whose catalogue rule ran out.
  final Map<String, int> _rowSkip = {};
  final Set<String> _rowEnd = {};
  final Set<String> _rowMoreBusy = {};
  // Main-page bottom feed: next pages of the chip's own rows,
  // cycled in row order under the seated rows, same heading +
  // poster row, until every row's catalogue rule ends.
  final Map<String, List<(_ShowRow, List<ShowItem>)>> _moreRows = {};
  final Map<String, int> _moreAt = {};
  bool _moreBusy = false;
  // mergeApiSearchResults ran on EVERY build (dedupe/sort over
  // catalogue+API rows); memoised on the exact inputs.
  String _mergedKey = '';
  List<ShowItem> _mergedCache = const [];
  // Inline JAV / Adult Content results: the kind dropdown only
  // sets the scope and the search stays on this Show page (it
  // used to push the JAV hub / Western page the moment a kind
  // was picked, even with an empty query).
  List<JavItem> _adultResults = const [];
  // API sources search lane (2026-12-28): catalogue paints
  // first, Worker API results merge in beside it. Generation
  // guarded like the adult lane; a dead/blocked provider is an
  // empty lane, never a fake card or a blocked catalogue.
  List<ShowItem> _apiResults = const [];
  String _apiKey = '';
  int _apiGen = 0;
  bool _apiBusy = false;
  void _runApiSearch(String kind, String q) {
    final key = '$kind|${q.trim().toLowerCase()}';
    if (_apiKey == key) return;
    _apiKey = key;
    final gen = ++_apiGen;
    _apiResults = const [];
    _apiBusy = true;
    apiSearchItems(q, anime: kind == 'Anime').then((items) {
      if (!mounted || gen != _apiGen) return;
      setState(() {
        _apiResults = items;
        _apiBusy = false;
      });
    }).catchError((Object _) {
      if (!mounted || gen != _apiGen) return;
      setState(() => _apiBusy = false);
    });
  }
  // 'Adult Web Series' kind: Pordax live search results (the old
  // catalogue adult-lane surfacing for Indian OTT is removed).
  List<PordaxPost> _pordaxResults = const [];
  bool _adultBusy = false;
  String _adultKey = '';
  int _adultGen = 0;
  // Adult Content bottom-scroll pagination (Ruposh 2026-12-25):
  // page 2,3,4... from every adult website, fetched ONLY when
  // the results scroll reaches the very bottom. Blocked sites
  // surface Verify chips here too (they used to vanish).
  int _adultPage = 1;
  bool _adultMoreBusy = false;
  bool _adultMoreEnd = false;
  int _adultMoreFails = 0;
  List<AdultSite> _adultVerify = const [];
  // JAV / Adult Web Series bottom pagination (2026-12-31):
  // both seated page 1 only (JAV catalogue also capped at
  // its default 120) and ended there. JAV keeps its merge
  // state so catalogue slices + live pages fold into the
  // same cards; Web Series pages its 3 websites (Pordax
  // search has no page parameter and stays finite).
  int _javPage = 1;
  int _javCatLimit = 120;
  bool _javMoreEnd = false;
  int _javMoreFails = 0;
  Set<String>? _javSeen;
  Map<String, JavItem>? _javByCode;
  List<JavItem>? _javMerged;
  int _webPage = 1;
  bool _webMoreEnd = false;
  int _webMoreFails = 0;
  final Set<String> _adultVerifyOpened = <String>{};
  // Old-app adult filter (nf-dur): Adult Content scope only,
  // never JAV/Movie. Persisted, applied client-side over every
  // seated page; pagination stays bottom-only.
  final AdultSearchFilter _adultFilter = AdultSearchFilter();
  bool _adultSavedOnly = false;

  List<JavItem> get _adultShown {
    if (searchKind != 'Adult Content') return _adultResults;
    List<JavItem> out = adultFilterApply(_adultResults, _adultFilter);
    if (_adultSavedOnly) {
      out = <JavItem>[
        for (final JavItem i in out)
          if (javSaved.has(i.url) ||
              (i.code.isNotEmpty && javSaved.has(i.code)))
            i,
      ];
    }
    return out;
  }

  // Problem 69: warm the next adult-search posters (exact URL +
  // headers the card race loads) so scrolling does not meet a
  // fresh placeholder row every screen. Prefetch class uses
  // spare capacity only; visible cards promote their flight.
  void _prefetchAdultPosters(List<JavItem> items, int from) {
    if (verticalScrollingNow) return;
    final entries = <(String, Map<String, String>)>[];
    for (var i = from; i < items.length && entries.length < 6; i++) {
      final u = items[i].poster;
      if (badPoster(u)) continue;
      if (_prefetched.add(u)) entries.add((u, imageHeadersFor(u)));
    }
    if (entries.isEmpty) return;
    if (_prefetched.length > 3000) _prefetched.clear();
    DiskImage.prefetchEntries(entries);
  }

  static String _searchDurLabel(int sec) {
    if (sec <= 0) return '';
    final h = sec ~/ 3600, m = (sec % 3600) ~/ 60, ss = sec % 60;
    final mm = h > 0 ? m.toString().padLeft(2, '0') : '$m';
    return '${h > 0 ? '$h:' : ''}$mm:${ss.toString().padLeft(2, '0')}';
  }

  void _runAdultSearch(String kind, String q) {
    final key = '$kind|${q.trim().toLowerCase()}';
    if (_adultKey == key) return;
    _adultKey = key;
    final gen = ++_adultGen;
    _adultResults = const [];
    _pordaxResults = const [];
    _adultPage = 1;
    _adultMoreBusy = false;
    _adultMoreEnd = false;
    _adultMoreFails = 0;
    _javPage = 1;
    _javCatLimit = 120;
    _javMoreEnd = false;
    _javMoreFails = 0;
    _javSeen = null;
    _javByCode = null;
    _javMerged = null;
    _webPage = 1;
    _webMoreEnd = false;
    _webMoreFails = 0;
    _adultVerify = const [];
    _adultBusy = true;
    Future<void>(() async {
      try {
        if (kind == 'JAV') {
          await JavCatalogue.instance.load();
          if (!mounted || gen != _adultGen) return;
          final seen = _javSeen = <String>{};
          final merged = _javMerged = <JavItem>[];
          final byCode = _javByCode = <String, JavItem>{};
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
          await liveSearchJav(q,
              enabled: AdultGate.enabledSiteIds, onSite: (r) {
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
            webSeriesSearch(q,
                enabled: AdultGate.enabledSiteIds,
                onItems: (List<JavItem> items) {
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
          // Persisted filter first: searching before it loads
          // fetched without keepTrailers, then the trailer
          // filter emptied that pool until toggled.
          if (!_adultFilter.loaded) await _adultFilter.load();
          if (!mounted || gen != _adultGen) return;
          final seen = <String>{};
          final merged = <JavItem>[];
          await westernSearch(q,
              enabled: AdultGate.enabledSiteIds,
              keepTrailers: _adultFilter.trailerOnly, onItems: (items) {
            if (!mounted || gen != _adultGen) return;
            for (final it in items) {
              if (seen.add(it.url)) merged.add(it);
            }
            _adultResults = List.of(merged);
            _scheduleRebuild();
          }, onVerify: (AdultSite s) {
            // Blocked site surfaces Verify, never silently drops.
            if (!mounted || gen != _adultGen) return;
            if (!_adultVerify.any((AdultSite e) => e.id == s.id)) {
              _adultVerify = <AdultSite>[..._adultVerify, s];
              _scheduleRebuild();
            }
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
  /// Next Adult Content page (2,3,4... from every adult
  /// website). Called ONLY from the bottom-scroll listener
  /// below — no prefetch, no chaining while reading, so it
  /// cannot lag the scroll (Ruposh 2026-12-25). Single-flight;
  /// a page that adds nothing twice (or answers empty 3x) is
  /// the end, a transient empty retries on the next bottom hit.
  Future<void> _loadMoreAdult() async {
    if (_adultBusy ||
        _adultMoreBusy ||
        _adultMoreEnd ||
        searchKind != 'Adult Content' ||
        query.trim().isEmpty ||
        _adultResults.isEmpty ||
        !AdultGate.open) {
      return;
    }
    final int gen = _adultGen;
    final String q = query.trim();
    _adultMoreBusy = true;
    _scheduleRebuild();
    final int before = _adultResults.length;
    try {
      final List<JavItem> r = await westernSearch(q,
              enabled: AdultGate.enabledSiteIds,
              keepTrailers: _adultFilter.trailerOnly,
          page: _adultPage + 1, onItems: (items) {
        if (!mounted || gen != _adultGen) return;
        final Set<String> seen =
            _adultResults.map((JavItem e) => e.url).toSet();
        final List<JavItem> add =
            items.where((JavItem e) => seen.add(e.url)).toList();
        if (add.isNotEmpty) {
          _adultResults = <JavItem>[..._adultResults, ...add];
          _scheduleRebuild();
        }
      });
      if (!mounted || gen != _adultGen) return;
      final Set<String> seen =
          _adultResults.map((JavItem e) => e.url).toSet();
      final List<JavItem> fresh =
          r.where((JavItem e) => seen.add(e.url)).toList();
      setState(() {
        _adultResults = <JavItem>[..._adultResults, ...fresh];
        if (_adultResults.length > before) {
          _adultMoreFails = 0;
          _adultPage++;
        } else if (r.isEmpty) {
          if (++_adultMoreFails >= 3) _adultMoreEnd = true;
        } else {
          // Answered but all duplicates (site ignoring page):
          // advance, end after 2 stale pages.
          _adultPage++;
          if (++_adultMoreFails >= 2) _adultMoreEnd = true;
        }
      });
    } catch (_) {
      if (mounted && gen == _adultGen && ++_adultMoreFails >= 3) {
        _adultMoreEnd = true;
      }
    } finally {
      // Stale-gen completion must not clear a newer search's
      // busy flag (double page fetch).
      if (gen == _adultGen) _adultMoreBusy = false;
      if (mounted && gen == _adultGen) setState(() {});
    }
  }

  /// Next Movie/Series/Anime catalogue page: grow the search
  /// limit; build re-runs the (cached-by-limit) search and
  /// _searchFound < _searchLimit there is the real end.
  void _loadMoreCatalogueSearch() {
    if (_searchMoreBusy ||
        _searchPending ||
        query.trim().isEmpty ||
        (searchKind != 'Movie / Series' && searchKind != 'Anime') ||
        _searchFound < _searchLimit) {
      return;
    }
    _searchMoreBusy = true;
    if (mounted) setState(() => _searchLimit += 60);
  }

  /// Next JAV page: next catalogue slice (limit grows past
  /// the old 120 cap; search() returns a stable prefix, so
  /// the new slice is the tail) plus live page 2,3,4... from
  /// every JAV website, folded into the seated cards with
  /// the same merge as page 1. End: catalogue exhausted and
  /// two live pages in a row add nothing.
  Future<void> _loadMoreJav() async {
    final merged = _javMerged;
    final seen = _javSeen;
    final byCode = _javByCode;
    if (_adultBusy ||
        _adultMoreBusy ||
        _javMoreEnd ||
        searchKind != 'JAV' ||
        query.trim().isEmpty ||
        merged == null ||
        seen == null ||
        byCode == null ||
        !AdultGate.open) {
      return;
    }
    final int gen = _adultGen;
    final String q = query.trim();
    _adultMoreBusy = true;
    _scheduleRebuild();
    final int before = merged.length;
    void addAll(List<JavItem> items) {
      for (final it in items) {
        final k = it.code.isNotEmpty ? it.code.toUpperCase() : it.url;
        if (seen.add(k)) {
          merged.add(it);
          if (it.code.isNotEmpty) byCode[k] = it;
        } else if (it.code.isNotEmpty && byCode[k] != null) {
          final JavItem card = byCode[k]!;
          final have = card.sources
              .map((x) => '${x.site.toLowerCase()}|${x.url}')
              .toSet();
          for (final x in it.sources) {
            if (card.sources.length < 40 &&
                have.add('${x.site.toLowerCase()}|${x.url}')) {
              card.sources.add(x);
            }
          }
          card.addPosterAlt(it.poster);
        }
      }
    }

    try {
      final int want = _javCatLimit + 120;
      final List<JavItem> catHits =
          JavCatalogue.instance.search(q, limit: want);
      final bool catEnd = catHits.length < want;
      if (catHits.length > _javCatLimit) {
        addAll(catHits.sublist(_javCatLimit));
      }
      _javCatLimit = want;
      if (mounted && gen == _adultGen) {
        _adultResults = List.of(merged);
        _scheduleRebuild();
      }
      await liveSearchJav(q,
          enabled: AdultGate.enabledSiteIds,
          page: _javPage + 1, onSite: (r) {
        if (!mounted || gen != _adultGen) return;
        addAll(r.items);
        _adultResults = List.of(merged);
        _scheduleRebuild();
      });
      if (!mounted || gen != _adultGen) return;
      _javPage++;
      if (merged.length > before) {
        _javMoreFails = 0;
      } else if (catEnd && ++_javMoreFails >= 2) {
        _javMoreEnd = true;
      }
      setState(() => _adultResults = List.of(merged));
    } catch (_) {
      if (mounted && gen == _adultGen && ++_javMoreFails >= 3) {
        _javMoreEnd = true;
      }
    } finally {
      if (gen == _adultGen) _adultMoreBusy = false;
      if (mounted && gen == _adultGen) setState(() {});
    }
  }

  /// Next Adult Web Series page (2,3,4... from the 3 web
  /// series websites; Pordax search has no page and stays
  /// as seated). Same end rule as Adult Content.
  Future<void> _loadMoreWebSeries() async {
    if (_adultBusy ||
        _adultMoreBusy ||
        _webMoreEnd ||
        searchKind != 'Adult Web Series' ||
        query.trim().isEmpty ||
        !AdultGate.open) {
      return;
    }
    final int gen = _adultGen;
    final String q = query.trim();
    _adultMoreBusy = true;
    _scheduleRebuild();
    final int before = _adultResults.length;
    try {
      final List<JavItem> r = await webSeriesSearch(q,
          enabled: AdultGate.enabledSiteIds,
          page: _webPage + 1, onItems: (items) {
        if (!mounted || gen != _adultGen) return;
        final Set<String> seenUrls =
            _adultResults.map((JavItem e) => e.url).toSet();
        final List<JavItem> add =
            items.where((JavItem e) => seenUrls.add(e.url)).toList();
        if (add.isNotEmpty) {
          _adultResults = <JavItem>[..._adultResults, ...add];
          _scheduleRebuild();
        }
      });
      if (!mounted || gen != _adultGen) return;
      final Set<String> seenUrls =
          _adultResults.map((JavItem e) => e.url).toSet();
      final List<JavItem> fresh =
          r.where((JavItem e) => seenUrls.add(e.url)).toList();
      setState(() {
        _adultResults = <JavItem>[..._adultResults, ...fresh];
        if (_adultResults.length > before) {
          _webMoreFails = 0;
          _webPage++;
        } else if (r.isEmpty) {
          if (++_webMoreFails >= 3) _webMoreEnd = true;
        } else {
          _webPage++;
          if (++_webMoreFails >= 2) _webMoreEnd = true;
        }
      });
    } catch (_) {
      if (mounted && gen == _adultGen && ++_webMoreFails >= 3) {
        _webMoreEnd = true;
      }
    } finally {
      if (gen == _adultGen) _adultMoreBusy = false;
      if (mounted && gen == _adultGen) setState(() {});
    }
  }

  /// Verify recheck: retry only the blocked sites for this
  /// query and append what lands; cleared sites leave the chip
  /// row, still-blocked sites stay.
  bool _adultVerifyBusy = false;
  Future<void> _retryAdultVerify() async {
    if (_adultVerifyBusy ||
        _adultVerify.isEmpty ||
        query.trim().isEmpty) {
      return;
    }
    _adultVerifyBusy = true;
    final int gen = _adultGen;
    final Set<String> ids =
        _adultVerify.map((AdultSite s) => s.id).toSet();
    final Set<String> still = <String>{};
    try {
      await westernSearch(query.trim(),
        keepTrailers: _adultFilter.trailerOnly,
        enabled: ids, onItems: (items) {
      if (!mounted || gen != _adultGen) return;
      final Set<String> seen =
          _adultResults.map((JavItem e) => e.url).toSet();
      final List<JavItem> add =
          items.where((JavItem e) => seen.add(e.url)).toList();
      if (add.isNotEmpty) {
        _adultResults = <JavItem>[..._adultResults, ...add];
        _scheduleRebuild();
      }
      }, onVerify: (AdultSite s) => still.add(s.id));
    } catch (_) {
      // Recheck failed: chips stay for another tap.
      still.addAll(ids);
    } finally {
      _adultVerifyBusy = false;
    }
    if (!mounted || gen != _adultGen) return;
    setState(() => _adultVerify = _adultVerify
        .where((AdultSite s) => still.contains(s.id))
        .toList());
  }

  bool get _adultKind =>
      searchKind == 'JAV' ||
      searchKind == 'Adult Content' ||
      searchKind == 'Adult Web Series';

  /// Close the search layer whole (problem 66): query, box, adult
  /// scope and its results all go, so an adult search never lingers
  /// on Show after Back / the close icon / the gate closing — adult
  /// scope stays adult scope, Show returns to Movie / Series.
  void _closeSearch() {
    _searchDebounce?.cancel();
    _pendingQuery = '';
    _adultGen++;
    _adultKey = '';
    _adultBusy = false;
    _adultPage = 1;
    _adultMoreBusy = false;
    _adultMoreEnd = false;
    _adultMoreFails = 0;
    _javPage = 1;
    _javCatLimit = 120;
    _javMoreEnd = false;
    _javMoreFails = 0;
    _javSeen = null;
    _javByCode = null;
    _javMerged = null;
    _webPage = 1;
    _webMoreEnd = false;
    _webMoreFails = 0;
    _adultVerify = const [];
    _adultResults = const [];
    _pordaxResults = const [];
    if (!mounted) return;
    setState(() {
      searchOpen = false;
      query = '';
      searchBox.clear();
      if (_adultKind) {
        searchKind = widget.animeOnly ? 'Anime' : 'Movie / Series';
      }
    });
  }

  /// System Back while Show is the visible tab and its search layer
  /// is open closes that layer and stays on Show (the shell offers
  /// the press here before walking tab history). Detail pages above
  /// Show pop normally first, back to this exact list/query/scroll.
  bool _layerBack() {
    if (!_tabVisible || (!searchOpen && query.trim().isEmpty)) {
      return false;
    }
    _closeSearch();
    return true;
  }

  // Two instances live side by side since the Anime tab split
  // (2026-12-28): the single global handler/armed flag must
  // speak for whichever instance is visible, not whichever
  // happened to init/build last.
  static final Set<_ShowScreenState> _live = <_ShowScreenState>{};

  static bool _dispatchLayerBack() {
    for (final state in _live) {
      if (state._layerBack()) return true;
    }
    return false;
  }

  static void _syncLayerArmed() {
    final bool armed = _live.any((state) =>
        state._tabVisible &&
        (state.searchOpen || state.query.trim().isNotEmpty));
    if (layerBackArmed.value != armed) layerBackArmed.value = armed;
  }

  void _gateChanged() {
    // Gate closed/locked under an adult scope: drop it at once,
    // query text included, instead of hiding results while the
    // adult kind + query wait on Show for the gate to reopen.
    if (!AdultGate.open && _adultKind) _closeSearch();
    // Continuation rows/skips were seated under the old gate
    // state (row keys carry it); they re-seat from page 1.
    _moreRows.clear();
    _moreAt.clear();
    _rowSkip.clear();
    _rowEnd.clear();
  }

  final Map<String, ShowItem?> _contCache = {};

  @override
  void initState() {
    super.initState();
    _live.add(this);
    layerBackHandler = _dispatchLayerBack;
    AdultGate.enabled.addListener(_gateChanged);
    AdultGate.unlockTick.addListener(_gateChanged);
    if (!widget.animeOnly) {
      loadPlatformLogos().then((_) { if (mounted) setState(() {}); });
    }
    // Fuller server catalogue landed behind the hot paint:
    // re-seat and rebuild rows from it (Source stays
    // catalogue-only; only the transport changed).
    ShowCatalogue.tick.addListener(_catalogueUpgraded);
    platformLogosTick.addListener(_logosUpgraded);
    _adultFilter.load().then((_) { if (mounted) setState(() {}); });
    javSaved.load();
    if (!widget.animeOnly) {
      _heroTimer =
          Timer.periodic(const Duration(seconds: 4), (_) {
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
    }
    // Overlap the first Trending TMDB rows with the catalogue
    // decode (see _rowFetch). Errors are handled again by
    // _loadRows when it attaches to the same future.
    if (!widget.animeOnly) {
      for (final row in _oldRows['Trending']!.take(3)) {
        unawaited(_fetchRow(row, AdultGate.open)
            .catchError((Object _) => const <ShowItem>[]));
      }
    }
    _load();
  }

  void _logosUpgraded() {
    if (mounted) setState(() {});
  }

  void _catalogueUpgraded() {
    final ShowCatalogue? next = ShowCatalogue.loaded;
    if (!mounted || next == null || identical(cat, next)) return;
    setState(() {
      cat = next;
      _rowItems.clear();
      _rowSeeded.clear();
      _moreRows.clear();
      _moreAt.clear();
      _rowSkip.clear();
      _rowEnd.clear();
      _searchKey = '';
      _searchBaseKey = '';
      _contCache.clear();
    });
    _loadRows(chip);
    if (!widget.animeOnly && chip != 'Trending') _loadRows('Trending');
  }

  @override
  void dispose() {
    ShowCatalogue.tick.removeListener(_catalogueUpgraded);
    platformLogosTick.removeListener(_logosUpgraded);
    _live.remove(this);
    if (_live.isEmpty && layerBackHandler == _dispatchLayerBack) {
      layerBackHandler = null;
    }
    AdultGate.enabled.removeListener(_gateChanged);
    AdultGate.unlockTick.removeListener(_gateChanged);
    _searchDebounce?.cancel();
    _rebuildTimer?.cancel();
    _heroTimer?.cancel();
    _heroTick.dispose();
    _pendingTick.dispose();
    _heroPage.dispose();
    searchBox.dispose();
    super.dispose();
  }

  /// Seat Continue entries without churn (problem 7): an
  /// unchanged list keeps its identity, so a reload/revisit does
  /// not remount the row and restart every poster; a real change
  /// (new watch, new episode) replaces it whole.
  void _setCont(List<ContinueEntry> cw) {
    bool same = cw.length == cont.length;
    if (same) {
      for (var i = 0; i < cw.length; i++) {
        final a = cw[i], b = cont[i];
        if (a.id != b.id ||
            a.episode != b.episode ||
            a.site != b.site ||
            a.poster != b.poster) {
          same = false;
          break;
        }
      }
    }
    if (!same) cont = cw;
  }

  Future<void> _load() async {
    setState(() => error = null);
    // Continue entries are a fast pref read; they used to wait
    // behind the full catalogue decode (~87k sources, seconds),
    // so the whole page was a bare black spinner and even the
    // saved Continue posters could not paint (problems 2/35/36).
    // Land them in parallel and paint them on the skeleton.
    loadContinue().then((cw) {
      if (!mounted) return;
      setState(() => cont = cw);
      _prefetchContinue(cw);
    });
    try {
      final c = await ShowCatalogue.load();
      if (mounted) {
        // Same catalogue instance (the load() singleton): rows,
        // hero and Continue caches are still exact — clearing
        // them made every reload flash skeletons and swap the
        // hero back to the fallback set (problem 7).
        final bool sameCat = identical(cat, c);
        setState(() {
          cat = c;
          _setCont(cont);
          if (!sameCat) {
            _rowItems.clear();
            _rowBusy.clear();
            _rowSeeded.clear();
            _moreRows.clear();
            _moreAt.clear();
            _rowSkip.clear();
            _rowEnd.clear();
            _searchKey = '';
            _searchBaseKey = '';
            _contCache.clear();
            _heroItems = const [];
            _heroKey = '';
          }
        });
        _loadRows(chip);
        if (!widget.animeOnly && chip != 'Trending') {
          _loadRows('Trending');
        }
        // Anime rows are catalogue-only and load with the Anime
        // tab's own chip above (frame-budget slices, _loadRows);
        // the Show tab no longer prewarms a chip it does not
        // have (2026-12-28 split).
      }
    } catch (e) {
      if (kDebugMode) debugPrint('Show catalogue failed: $e');
      if (mounted) setState(() => error = tr('Catalogue not loaded'));
    }
  }

  String _rowKey(String chipName, _ShowRow row) =>
      '$chipName|${row.name}|${row.anime ? '' : AdultGate.open}';

  /// Load one chip's old rows progressively, never blocking the
  /// page: TMDB rows fetch 3-at-a-time through the Worker and
  /// land one by one; anime rows compute from the catalogue in
  /// frame-budget slices (below). A TMDB row that comes back
  /// empty falls back to its catalogue rule so the row is never
  /// dead while the catalogue has titles.
  void _loadRows(String chipName) {
    final c = cat;
    final rows = _oldRows[chipName];
    if (c == null || rows == null) return;
    final pending = [
      for (final r in rows)
        if ((!_rowItems.containsKey(_rowKey(chipName, r)) ||
                _rowSeeded.contains(_rowKey(chipName, r))) &&
            !_rowBusy.contains(_rowKey(chipName, r)))
          r,
    ];
    if (pending.isEmpty) return;
    // Instant catalogue paint for the first visible rows while
    // TMDB is in flight (problem 4). Only wordless fallback
    // rules: browse(word:) can scan the whole catalogue for a
    // rare word, browse(type:) stops at 24+skip matches. Anime
    // rows are catalogue-computed already (idle slices, other
    // lane) and are not seeded. The TMDB landing below replaces
    // the seed with the catalogue-backed TMDB row; seeded cards
    // are real playable catalogue cards, never fake/dead.
    if (chipName == chip || chipName == 'Trending') {
      var seededNow = 0;
      for (final r in pending) {
        if (seededNow >= 3) break;
        if (r.anime || r.fbWord.isNotEmpty) continue;
        final key = _rowKey(chipName, r);
        if (_rowItems.containsKey(key)) continue;
        final seed = _b(type: r.fbType, skip: r.fbSkip);
        if (seed.isEmpty) continue;
        _rowItems[key] = seed;
        _rowSeeded.add(key);
        seededNow++;
      }
      if (seededNow > 0) _scheduleRebuild();
    }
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
        _fetchRow(row, adult).then((items) {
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
          _rowSeeded.remove(key);
          _scheduleRebuild();
          pump();
        }).catchError((Object e) {
          flying--;
          _rowBusy.remove(key);
          if (!mounted || !identical(cat, c)) return;
          _rowItems[key] =
              _b(type: row.fbType, word: row.fbWord, skip: row.fbSkip);
          _rowSeeded.remove(key);
          _scheduleRebuild();
          pump();
        });
      }
    }

    pump();
    if (anime.isNotEmpty) {
      // Cross-row dedupe (problem 8): seed with every card
      // already seated in this chip's earlier anime rows, then
      // add each row as it lands, in display order — a title
      // shown in Trending/Comedy is not repeated in Fantasy/
      // Historical; the later row fills with its next matches.
      final exclude = <String>{};
      void noteSeated(List<ShowItem> items) {
        for (final item in items) {
          exclude.add(item.id);
          exclude.add(
              '${showCleanKey(item.title)}|${item.type}|${item.season}');
          // Family format of the unified group key
          // (key|series|season|yEra): browseAnime matches
          // this prefix, so MLBD 'anime' and Anix 'tv' cards
          // of one season dedupe across Anime rows.
          exclude.add('${showCleanKey(item.title)}|'
              '${item.type == 'movie' ? 'movie' : 'series'}'
              '|${item.season}');
        }
      }

      for (final r in rows) {
        if (!r.anime) continue;
        final seated = _rowItems[_rowKey(chipName, r)];
        if (seated != null) noteSeated(seated);
      }
      var ai = 0;
      // First landed row paints at once, not after the 90ms
      // rebuild coalesce — that delay was part of the blank
      // Anime page (problem 5).
      var painted = rows.any((r) =>
          r.anime && (_rowItems[_rowKey(chipName, r)] ?? const []).isNotEmpty);
      void step() {
        if (!mounted || !identical(cat, c)) return;
        // Frame-budget slices, NEVER Priority.idle (problem 5
        // root cause): the Platforms marquee AnimationController
        // and the hero zoom keep frames scheduled continuously,
        // so idle tasks starved — Trending/This Season/Popular
        // sat blank 18-20s. One slice per painted frame with a
        // 6ms compute budget: first rows land in the first
        // frames, genre rows fill in behind them, and no frame
        // pays for all 30 rows at once.
        final watch = Stopwatch()..start();
        var landedAny = false;
        while (ai < anime.length) {
          final row = anime[ai++];
          final key = _rowKey(chipName, row);
          _rowBusy.remove(key);
          final items = c.browseAnime(
              type: row.animeType,
              word: row.animeWord,
              skip: row.animeSkip,
              limit: 24,
              exclude: exclude);
          _rowItems[key] = items;
          noteSeated(items);
          landedAny = true;
          // Warm the first rows' posters (spare capacity only,
          // header-correct) so the Anime tap / first paint hits
          // disk or a promoted flight, not a cold queue
          // (problem 6). Genre rows below the fold do not
          // prefetch: their cards load when scrolled to.
          if (ai <= 3) _prefetchPosters(items, 0);
          if (watch.elapsedMilliseconds >= 6) break;
        }
        if (landedAny && chip == chipName) {
          if (!painted) {
            painted = true;
            setState(() {});
          } else {
            _scheduleRebuild();
          }
        }
        if (ai < anime.length) {
          WidgetsBinding.instance.addPostFrameCallback((_) => step());
          // The chain must not wait for some other rebuild to
          // schedule the frame it runs after.
          WidgetsBinding.instance.scheduleFrame();
        }
      }

      WidgetsBinding.instance.addPostFrameCallback((_) => step());
      WidgetsBinding.instance.scheduleFrame();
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
      if (item.type == 'movie' && isWrestlingEventTitle(item.title)) {
        return;
      }
      if (!item.sources.any((s) => s.hasVideo)) return;
      final posterOk = !badPoster(item.poster) ||
          item.sources.any((s) => !badPoster(s.poster));
      if (!posterOk) return;
      if (seen.add(item.id)) out.add(item);
    }

    for (final t in tmdb) {
      if (out.length >= 24) break;
      // WWE event in a movie row (problem 40): catalogue types
      // wrestling events 'movie'; they are not movies. Search
      // still finds them; only movie rows/grids exclude them.
      if ((row.type == 'movie' || t.type == 'movie') &&
          isWrestlingEventTitle(t.title)) {
        continue;
      }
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
      // Future-year title (problem 39, Upcoming row): an undated
      // or last-year same-name catalogue row is not proof this
      // unreleased title is playable. Show it only when a
      // catalogue source of that exact year has video proof.
      if (ty > DateTime.now().year &&
          !hits.any((s) =>
              s.hasVideo && (int.tryParse(s.year) ?? 0) == ty)) {
        continue;
      }
      final first = hits.first;
      final animeHits = hits.any((s) => s.isAnime);
      final workSeasons = animeHits && first.type != 'movie'
          ? c.seasonNumbers(first.title,
              type: first.type, year: first.year, season: first.season)
          : const <int>[];
      add(ShowItem(
        title: first.title,
        year: first.year.isNotEmpty ? first.year :
            (ty > DateTime.now().year ? '' : t.year),
        type: first.type,
        // TMDB-first poster; card fallbacks carry every website
        // poster, so a dead/slow TMDB image never blanks the card.
        poster: t.poster,
        // Anime title card opens on the work's first season;
        // every season is in the mini selector from there.
        season: workSeasons.isEmpty ? first.season : workSeasons.first,
        sources: hits,
        backdrop: t.backdrop,
        seasons: workSeasons,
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
        for (final f in c.search(item.title, limit: 24)) {
          if (showTitleKey(f.title) != showTitleKey(item.title)) {
            continue;
          }
          final typeOk =
              item.type == 'movie' ? f.type == 'movie' : f.type != 'movie';
          final a = int.tryParse(item.year) ?? 0;
          final b = int.tryParse(f.year) ?? 0;
          if (!typeOk || !(a == 0 || b == 0 || (a - b).abs() <= 1)) {
            continue;
          }
          // Prefer the card's own season card; any season card
          // still opens the full all-seasons view.
          if (item.season > 0 && f.entrySeason == item.season) {
            match = f;
            break;
          }
          match ??= f;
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
          season: item.season > 0 ? item.season : match.entrySeason,
          sources: match.sources,
          backdrop: item.backdrop,
          seasons: match.seasons);
    }
    // Deepto exception however opened: a Deepto source in the card means
    // Deepto-first + MLBD/MLSBD backup only (part 14).
    final isDeepto =
        deepto || item.sources.any((s) => s.site == 'deeptoplay');
    Navigator.of(context)
        .push(opaqueRoute<void>((_) => ShowDetail(item,
                preferredSite: preferredSite,
                deeptoPlay: isDeepto,
                initialEpisode: episode)))
        .then((_) => loadContinue().then((cw) {
              if (mounted) setState(() => _setCont(cw));
            }));
  }

  List<ShowItem> _b(
          {String type = '', String site = '', String word = '', int skip = 0}) =>
      cat?.browse(type: type, site: site, word: word, skip: skip, limit: 24) ??
      const [];

  /// Old row heading: title + chevron, tap opens the full grid page
  /// (with its own in-row search) like old Airing Now / Platforms.
  Widget _heading(String text, {VoidCallback? onTap, bool inset = false}) => Padding(
        padding: EdgeInsets.fromLTRB(inset ? 14 : 0, 22, inset ? 14 : 0, 10),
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

  /// One continuation page of a chip row from the catalogue:
  /// anime rows page their website-genre rule, other rows
  /// page the same catalogue rule that fills the row when
  /// TMDB is short (fbType/fbWord), so the category keeps
  /// loading posters while thousands exist behind page 1.
  List<ShowItem> _rowPageFetch(_ShowRow row, int skip, int limit) {
    final c = cat;
    if (c == null) return const [];
    if (row.anime) {
      return c.browseAnime(
          type: row.animeType, word: row.animeWord,
          skip: skip, limit: limit);
    }
    return c.browse(
        type: row.fbType, word: row.fbWord, skip: skip, limit: limit);
  }

  int _rowBaseSkip(_ShowRow row) =>
      (row.anime ? row.animeSkip : row.fbSkip) + 24;

  /// Next fresh posters of [row] on [chipName]: advances the
  /// shared skip, marks the row ended on a short page, and
  /// dedupes against every card already seated on the chip
  /// (seated rows + bottom feed), so continuation never
  /// repeats a poster the page already shows.
  List<ShowItem> _nextRowFresh(String chipName, _ShowRow row) {
    final key = _rowKey(chipName, row);
    if (_rowEnd.contains(key) || cat == null) return const [];
    final skip = _rowSkip[key] ?? _rowBaseSkip(row);
    final fetched = _rowPageFetch(row, skip, 24);
    _rowSkip[key] = skip + fetched.length;
    if (fetched.length < 24) _rowEnd.add(key);
    final seen = <String>{
      for (final r in _oldRows[chipName] ?? const <_ShowRow>[])
        for (final i in _rowItems[_rowKey(chipName, r)] ?? const <ShowItem>[])
          i.id,
      for (final e in _moreRows[chipName] ?? const [])
        for (final i in e.$2) i.id,
    };
    return [for (final i in fetched) if (seen.add(i.id)) i];
  }

  /// Horizontal row end: append the row's next page in place.
  /// A page of pure duplicates advances the skip and retries
  /// at once (the user is already at the end; no new scroll
  /// event would come). Post-frame: the catalogue scan must
  /// not run inside the scroll notification.
  void _loadMoreRow(String chipName, _ShowRow row) {
    final key = _rowKey(chipName, row);
    if (_rowMoreBusy.contains(key) || _rowEnd.contains(key)) return;
    if ((_rowItems[key] ?? const []).isEmpty) return;
    _rowMoreBusy.add(key);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _rowMoreBusy.remove(key);
      if (!mounted) return;
      final fresh = _nextRowFresh(chipName, row);
      if (fresh.isNotEmpty) {
        _rowItems[key] = [...?_rowItems[key], ...fresh];
        _scheduleRebuild();
      } else if (!_rowEnd.contains(key)) {
        _loadMoreRow(chipName, row);
      }
    });
  }

  /// Extend one bottom-feed row in place (its horizontal end).
  void _loadMoreMoreRow(String chipName, int index) {
    final list = _moreRows[chipName];
    if (list == null || index >= list.length) return;
    final row = list[index].$1;
    final key = _rowKey(chipName, row);
    if (_rowMoreBusy.contains(key) || _rowEnd.contains(key)) return;
    _rowMoreBusy.add(key);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _rowMoreBusy.remove(key);
      if (!mounted) return;
      final fresh = _nextRowFresh(chipName, row);
      if (fresh.isNotEmpty) {
        final cur = _moreRows[chipName];
        if (cur != null && index < cur.length) {
          cur[index] = (row, [...cur[index].$2, ...fresh]);
          _scheduleRebuild();
        }
      } else if (!_rowEnd.contains(key)) {
        _loadMoreMoreRow(chipName, index);
      }
    });
  }

  /// Main-page bottom: seat the next continuation row of the
  /// chip (its own rows cycled in order, next catalogue page
  /// each) so scrolling the main page keeps loading posters
  /// while thousands exist; ends only when every row's
  /// catalogue rule is exhausted. Waits for the seated rows
  /// so the feed never interleaves with skeletons.
  void _loadMoreMain() {
    if (_moreBusy ||
        searchOpen ||
        query.trim().isNotEmpty ||
        cat == null) {
      return;
    }
    final chipName = chip;
    final rows = _oldRows[chipName];
    if (rows == null || rows.isEmpty) return;
    if (rows.any((r) => !_rowItems.containsKey(_rowKey(chipName, r)))) {
      return;
    }
    if (!rows.any(
        (r) => (_rowItems[_rowKey(chipName, r)] ?? const []).isNotEmpty)) {
      return;
    }
    if (rows.every((r) => _rowEnd.contains(_rowKey(chipName, r)))) {
      return;
    }
    _moreBusy = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _moreBusy = false;
      if (!mounted || chip != chipName || query.trim().isNotEmpty) {
        return;
      }
      // At most 3 catalogue scans per frame: a duplicate-only
      // or ended row moves to the next row, and a frame that
      // seats nothing re-arms for the next frame instead of
      // scanning every row at once.
      for (var attempt = 0; attempt < 3; attempt++) {
        final at = _moreAt[chipName] ?? 0;
        _moreAt[chipName] = at + 1;
        final row = rows[at % rows.length];
        if (_rowEnd.contains(_rowKey(chipName, row))) continue;
        final fresh = _nextRowFresh(chipName, row);
        if (fresh.isEmpty) continue;
        if (chipName == 'Anime') {
          // Ruposh 2027-01-01: repeated categories merged into
          // ONE category. The bottom feed used to cycle the
          // Anime rows again (Upcoming/Drama/Action... a second
          // and third time, one block per website pass). Now
          // continuation cards append into that category's own
          // single row — cards from every website in one pool,
          // deduped by _nextRowFresh against everything seated,
          // no card lost, heading shown exactly once. No
          // self re-arm: the next page loads on the next
          // bottom scroll, never a runaway scan loop.
          final key = _rowKey(chipName, row);
          _rowItems[key] = [...?_rowItems[key], ...fresh];
          if (mounted) setState(() {});
          return;
        }
        (_moreRows[chipName] ??= []).add((row, fresh));
        if (mounted) setState(() {});
        return;
      }
      if (chipName != 'Anime' &&
          rows.any((r) => !_rowEnd.contains(_rowKey(chipName, r)))) {
        _loadMoreMain();
      }
    });
  }

  void _openRowPage(String chipName, _ShowRow row, List<ShowItem> items) {
    // The grid page pages the same catalogue rule on its own
    // skip (starting past the seated cards; overlap dedupes
    // inside the page), so the category never ends at 24.
    var skip = _rowBaseSkip(row) +
        (items.length > 24 ? items.length - 24 : 0);
    pushOnce(
        context,
        opaqueRoute<void>((_) => _RowPage(row.name, items,
                initialSkip: skip,
                initialPageSize: 24,
                loadMore: (int at, int limit) =>
                    _rowPageFetch(row, at, limit),
                onOpen: (item) => _open(item,
                    preferredSite:
                        item.sources.isEmpty ? '' : item.sources.first.site))));
  }

  Widget _posterCard(ShowItem item,
      {double width = 128,
      VoidCallback? onTap,
      List<String> extraFallbacks = const []}) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final VoidCallback tap = onTap ??
        () => _open(item,
            preferredSite:
                item.sources.isEmpty ? '' : item.sources.first.site);
    return PosterSemantics(
      label: '${item.title}'
          '${item.year.isEmpty ? '' : ', ${item.year}'}'
          '${item.season > 0 ? ', Season ${item.season}' : ''}'
          '${item.seasons.length > 1 ? ', ${item.seasons.length} Seasons' : ''}',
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
                  fallbacks: [
                    ...extraFallbacks,
                    for (final s in item.sources) s.poster
                  ]),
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
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style:
                  const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
          Text(
              // TMDB row card has no catalogue sources yet:
              // never print a fake '0 sources'.
              // Multi-season anime card: the count says every
              // season is inside whichever card is tapped;
              // entry season still opens first in detail.
              '${item.year}${item.seasons.length > 1 ? ' · ${item.seasons.length} ${tr('Seasons')}' : item.season > 0 ? ' · Season ${item.season}' : ''}'
              '${item.sources.isEmpty ? '' : ' · ${_sourceCountLabel(item.sources.length)}'}',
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
      198 + 64 * fontGrow(context);

  /// Grid aspect from the real cell width: poster is width*1.5
  /// tall, so a fixed 0.52 aspect overflowed whenever the cell was
  /// narrower than the card's fixed 110 width (320/360dp portrait:
  /// cell ~92-104dp, card needed ~215dp, cell gave ~177-200dp).
  double _posterAspect(BuildContext context, int cols, double pad) {
    final cell =
        (MediaQuery.sizeOf(context).width - pad - (cols - 1) * 6) / cols;
    return cell / (cell * 1.5 + 6 + 60 * fontGrow(context));
  }

  double _posterCellWidth(BuildContext context, int cols, double pad) =>
      (MediaQuery.sizeOf(context).width - pad - (cols - 1) * 6) / cols;

  /// Loading row at the exact poster-row height (old skeleton
  /// cards), so a landing row replaces it without page jump.
  Widget _rowSkeleton() {
    // .13, not .07: at .07 on black the skeleton was invisible
    // blank rectangles (problem 4), not a loading row.
    final fill =
        Theme.of(context).colorScheme.onSurface.withValues(alpha: .13);
    return SizedBox(
      height: _rowHeight(context),
      child: ListView.separated(
        addAutomaticKeepAlives: false,
        scrollDirection: Axis.horizontal,
        clipBehavior: Clip.none,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        physics: const NeverScrollableScrollPhysics(),
        itemCount: 6,
        separatorBuilder: (_, __) => const SizedBox(width: 6),
        itemBuilder: (_, __) => SizedBox(
          width: 128,
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Container(
              width: 128,
              height: 192,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                  color: fill, borderRadius: BorderRadius.circular(16)),
              child: Icon(Icons.movie_outlined,
                  size: 36,
                  color: Theme.of(context)
                      .colorScheme
                      .onSurface
                      .withValues(alpha: .25)),
            ),
            const SizedBox(height: 6),
            Container(
                width: 96,
                height: 12,
                decoration: BoxDecoration(
                    color: fill, borderRadius: BorderRadius.circular(6))),
            const SizedBox(height: 6),
            Container(
                width: 64,
                height: 10,
                decoration: BoxDecoration(
                    color: fill, borderRadius: BorderRadius.circular(5))),
          ]),
        ),
      ),
    );
  }

  Widget _posterRow(List<ShowItem> items,
      [String? storeKey, VoidCallback? onNearEnd]) {
    if (items.isEmpty) return Text(tr('Nothing found'));
    return SizedBox(
      height: _rowHeight(context),
      child: NotificationListener<ScrollNotification>(
        onNotification: (ScrollNotification n) {
          if (onNearEnd != null &&
              n.depth == 0 &&
              n.metrics.axis == Axis.horizontal &&
              n.metrics.extentAfter <= 400) {
            onNearEnd();
          }
          return false;
        },
        child: ListView.separated(
        addAutomaticKeepAlives: false,
        key: storeKey == null ? null : PageStorageKey<String>(storeKey),
        scrollDirection: Axis.horizontal,
        clipBehavior: Clip.none,
        // Full-bleed rail (Ruposh 2026-12-30): viewport spans the
        // whole screen width, cards slide off the screen edge
        // instead of being cut 14px early by parent padding.
        // Inset lives inside the list so first/last card align.
        padding: const EdgeInsets.symmetric(horizontal: 14),
        cacheExtent: 200,
        itemCount: items.length,
        separatorBuilder: (_, __) => const SizedBox(width: 6),
        itemBuilder: (_, i) {
          // Warm the next posters' disk cache while these show,
          // so a row swipe hits disk instead of the network.
          _prefetchPosters(items, i + 4);
          return RepaintBoundary(child: _posterCard(items[i]));
        },
        ),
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
    // Stable seating (problem 7): a landed Trending list seats
    // the hero once; while it is missing/empty (gate flip changed
    // the row key, reload, Worker hiccup) the seated slides stay
    // instead of dropping to the catalogue-browse fallback and
    // swapping back seconds later. The fallback only seats when
    // nothing has ever seated, and the one real upgrade
    // (fallback -> Trending) keeps the current title's slide
    // when it is in the new list and pauses auto-advance, so
    // the visible hero does not jump under the user.
    if (trending != null && trending.isNotEmpty) {
      final candidate = [
        for (final m in trending)
          if (!badPoster(m.backdrop) || !badPoster(m.poster)) m,
      ].take(10).toList();
      final key = candidate.map((m) => m.id).join('|');
      if (candidate.isNotEmpty && key != _heroKey) {
        final currentId = _heroItems.isNotEmpty &&
                _heroIndex < _heroItems.length
            ? _heroItems[_heroIndex].id
            : '';
        final at = candidate.indexWhere((m) => m.id == currentId);
        _heroItems = candidate;
        _heroKey = key;
        _heroIndex = at >= 0 ? at : 0;
        _heroTouched = DateTime.now();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _heroPage.hasClients) {
            _heroPage.jumpToPage(_heroIndex);
            _heroTick.value = _heroIndex;
          }
        });
      }
    } else if (_heroItems.isEmpty) {
      _heroItems = [
        for (final m in _b())
          if (!badPoster(m.backdrop) || !badPoster(m.poster)) m,
      ].take(10).toList();
      _heroKey = _heroItems.map((m) => m.id).join('|');
    }
    final items = _heroItems;
    _heroCount = items.length;
    if (items.isEmpty) return const SizedBox(height: 8);
    if (_heroIndex >= items.length) _heroIndex = 0;
    _prefetchHero(items, _heroIndex);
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
              // Build the adjacent slide before it is shown, so
              // its backdrop load starts as a visible load ahead
              // of the auto-advance instead of blanking on entry
              // (problem 36).
              allowImplicitScrolling: true,
              itemCount: items.length,
              onPageChanged: (i) {
                _heroIndex = i;
                _heroTick.value = i;
                _prefetchHero(items, i + 1);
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
          opaqueRoute<void>((_) => PordaxTitlesScreen(
                    title: name,
                    section: pordax.$1,
                    platform: pordax.$2,
                  )));
      return;
    }
    final items = c.platformItems(name, adult: adult);
    if (!mounted) return;
    pushOnce(context, opaqueRoute<void>((_) => _PlatformPage(name, items, c,
            deepto: name == 'Deepto Play', adult: adult)));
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
            // 2-line reserve: 'Amazon Prime Video' / 'Disney+
            // Hotstar' truncated to one 80dp line (problem 38).
            SizedBox(
              height: 34,
              child: Text(name,
                  maxLines: 2,
                  textAlign: TextAlign.center,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11, height: 1.15)),
            ),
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
          padding: const EdgeInsets.all(12),
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 4,
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
            childAspectRatio: 0.66,
          ),
          itemCount: names.length,
          itemBuilder: (_, i) => Align(child: _platformChip(names[i])),
        );
    pushOnce(
        context,
        opaqueRoute<void>((pageContext) => Scaffold(
                  appBar: AppBar(automaticallyImplyLeading: false, title: Text(tr('Platforms'))),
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
                            padding: const EdgeInsets.fromLTRB(12, 0, 12, 20),
                            child: Glass(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 14, vertical: 10),
                              onTap: () => pushOnce(
                                  pageContext,
                                  opaqueRoute<void>((_) =>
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
      'Asian' => (Icons.language, Colors.orange),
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

  /// One Continue card. The saved entry's own poster paints
  /// first (saved at play time, usually disk-cached from
  /// detail/hero): the row used to ignore entry.poster and wait
  /// on a catalogue website poster, so Continue sat blank and
  /// filled late (problem 36), and an entry with no catalogue
  /// match rendered as a 10px gap — title and poster dropped.
  /// Now the entry card always shows; catalogue sources (when
  /// matched) ride along for tap/resume and poster fallbacks.
  /// Before the catalogue lands (skeleton paint) the card is
  /// entry-only and tap is inert until sources can resolve.
  Widget _continueCard(ContinueEntry entry) {
    ShowItem? match;
    final c = cat;
    if (c != null) {
      final String cKey = '${identityHashCode(c)}|${entry.title}|'
          '${entry.type}|${entry.season}';
      if (_contCache.containsKey(cKey)) {
        match = _contCache[cKey];
      } else {
        final found = c.search(entry.title, limit: 24);
        // Resume the saved title/season/episode/site, not
        // whatever search ranks first at Ep 1: the entry
        // stored all four and none of them were used.
        for (final f in found) {
          if (showTitleKey(f.title) != showTitleKey(entry.title)) {
            continue;
          }
          // Family agreement required: the old any-type
          // fallback resumed a poisoned Series-1976 entry
          // onto the film (and vice versa) forever.
          if (!showFamilyMatches(entry.type, f.type)) continue;
          // Saved season first (any site/type filing of that
          // season), then exact type; any card still opens
          // every season, initial = saved season below.
          if (entry.season > 0 && f.entrySeason == entry.season) {
            match = f;
            break;
          }
          if (f.type == entry.type && entry.season == 0) {
            match = f;
            break;
          }
          match ??= f;
        }
        _contCache[cKey] = match;
      }
    }
    final String poster =
        !badPoster(entry.poster) ? entry.poster : (match?.poster ?? '');
    // Poisoned stored year (Series 1976): when the entry
    // year disagrees with the same-family catalogue match
    // by >1 and is not a season continuation, trust the
    // catalogue year, not the entry.
    final entryYear = showYearOf(entry.year);
    final matchYear = showYearOf(match?.year ?? '');
    final trustMatchYear = match != null &&
        entryYear > 0 &&
        matchYear > 0 &&
        (entryYear - matchYear).abs() > 1;
    final namedEntry = animeNamedSeason(entry.title) != null ||
        animeAliasSeason(entry.title) > 0;
    final item = ShowItem(
      title: namedEntry && match != null
          ? match.title
          : entry.title.isNotEmpty
              ? entry.title
              : (match?.title ?? ''),
      year: trustMatchYear
          ? match.year
          : entry.year.isNotEmpty
              ? entry.year
              : (match?.year ?? ''),
      type: entry.type.isNotEmpty ? entry.type : (match?.type ?? 'movie'),
      poster: poster,
      // Alias/named-season entry ("Gintama: Enchousen" or
      // "Overlord II", stored season 1) is really that season
      // everywhere, not only inside sourcesFor: detail total/
      // mini/saveContinue all read item.season and re-saved
      // the wrong season forever (playback lane guard).
      season: animeAliasSeason(entry.title) > 0
          ? animeAliasSeason(entry.title)
          : (animeNamedSeason(entry.title)?.$1 ??
              (entry.season != 0
                  ? entry.season
                  : (match?.entrySeason ?? 0))),
      sources: match?.sources ?? const [],
      backdrop: match?.backdrop ?? '',
      seasons: match?.seasons ?? const <int>[],
    );
    return _posterCard(item,
        extraFallbacks: [
          if (match != null && match.poster != poster) match.poster,
        ],
        onTap: c == null
            ? () {}
            : () => _open(item,
                preferredSite: entry.site, episode: entry.episode));
  }

  Widget _continueRow(List<ContinueEntry> entries) => SizedBox(
        height: _rowHeight(context),
        child: ListView.separated(
          addAutomaticKeepAlives: false,
          scrollDirection: Axis.horizontal,
          clipBehavior: Clip.none,
          cacheExtent: 280,
          itemCount: entries.length,
          separatorBuilder: (_, __) => const SizedBox(width: 10),
          itemBuilder: (_, i) => _continueCard(entries[i]),
        ),
      );

  /// First-paint skeleton while the catalogue decodes
  /// (problems 2/35: Show tap was a bare black screen with one
  /// spinner for ~5s). Same layout/heights as the real page —
  /// header, hero box, Continue (real entry cards as soon as
  /// the pref lands), Platforms, tappable chips, first rows —
  /// so landing content replaces it without a page jump.
  /// Chips are live: picking one during load sets the chip the
  /// catalogue landing then loads rows for.
  Widget _loadingSkeleton(List<ContinueEntry> visibleCont) {
    final pad = MediaQuery.paddingOf(context);
    final width = MediaQuery.sizeOf(context).width;
    final fill =
        Theme.of(context).colorScheme.onSurface.withValues(alpha: .13);
    final heroH = width > 600 ? 220.0 : (width - 28) * 10 / 16;
    Widget bar(double w, double h, double r) => Container(
        width: w,
        height: h,
        decoration:
            BoxDecoration(color: fill, borderRadius: BorderRadius.circular(r)));
    final rows = _oldRows[chip] ?? const <_ShowRow>[];
    return ListView(
      padding: EdgeInsets.fromLTRB(14, pad.top + 14, 14, pad.bottom + 16),
      children: [
        Row(children: [
          Expanded(
            child: Text(widget.animeOnly ? 'Anime' : 'Show',
                style: const TextStyle(
                    fontSize: 30, fontWeight: FontWeight.w800)),
          ),
          bar(40, 40, 999),
          const SizedBox(width: 8),
          bar(40, 40, 999),
        ]),
        const SizedBox(height: 10),
        const LinearProgressIndicator(minHeight: 2),
        const SizedBox(height: 12),
        if (!widget.animeOnly) ...[
        Container(
          height: heroH,
          alignment: Alignment.center,
          decoration: BoxDecoration(
              color: fill, borderRadius: BorderRadius.circular(24)),
          child: Icon(Icons.movie_outlined,
              size: 48,
              color: Theme.of(context)
                  .colorScheme
                  .onSurface
                  .withValues(alpha: .25)),
        ),
        if (visibleCont.isNotEmpty) ...[
          _heading('Continue watching'),
          _continueRow(visibleCont),
        ],
        _heading('Platforms'),
        // Real platform chips even while the catalogue decodes:
        // names/logos are static data (logos warmed at app
        // start), grey skeleton boxes here were pure waiting.
        // Tap is inert until the catalogue lands (_openPlatform
        // guards cat == null), then the same chips go live.
        for (var r = 0; r < 2; r++)
          SizedBox(
            height: 118,
            child: ListView.separated(
              addAutomaticKeepAlives: false,
              scrollDirection: Axis.horizontal,
              clipBehavior: Clip.none,
              itemCount: 8,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (_, i) {
                final names = [
                  for (final n in platformNames)
                    if (!adultPlatforms.contains(n)) n,
                ];
                final half = (names.length + 1) ~/ 2;
                final idx = r == 0 ? i : half + i;
                return idx < names.length
                    ? _platformChip(names[idx])
                    : const SizedBox(width: 80);
              },
            ),
          ),
        const SizedBox(height: 14),
        bar(double.infinity, 66, 18),
        const SizedBox(height: 14),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          clipBehavior: Clip.none,
          child: Row(children: [
            for (final name in _chips)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: _chipPill(name),
              ),
          ]),
        ),
        ],
        for (final row in rows.take(3)) ...[
            _heading(row.name, inset: true),
            _rowSkeleton(),
          ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    _tabVisible = TickerMode.valuesOf(context).enabled;
    // Mirror the open search layer to the shell PopScope (post-frame:
    // notifying during build would rebuild the shell mid-build).
    // Synced from the live-instance registry: with Show + Anime
    // both built under IndexedStack, the hidden instance must
    // not overwrite the visible one's armed state.
    WidgetsBinding.instance
        .addPostFrameCallback((_) => _syncLayerArmed());
    final pad = MediaQuery.paddingOf(context);
    // Problem 67/69: results must clear the keyboard while
    // typing and the floating nav after it closes — bottom
    // padding used to be pad.bottom+16 only, so the last rows
    // sat under both.
    final double searchBottomPad =
        pad.bottom + MediaQuery.viewInsetsOf(context).bottom + 96;
    if (error != null) {
      return Center(
          child: TextButton(onPressed: _load, child: Text('$error\nRetry')));
    }
    // Adult-platform continue entries stay hidden while the gate is
    // OFF or PIN-locked (title + poster would leak on the Show tab).
    // Computed before the loading branch: the skeleton paints
    // Continue cards too and must obey the same rule.
    final visibleCont = AdultGate.open
        ? cont
        : [
            for (final e in cont)
              if (!adultPlatforms
                  .any((p) => p.toLowerCase() == e.site.toLowerCase()))
                e
          ];
    if (cat == null) {
      return _loadingSkeleton(visibleCont);
    }
    final String baseKey =
        '${identityHashCode(cat)}|${query.trim()}|$searchKind';
    if (_searchBaseKey != baseKey) {
      _searchBaseKey = baseKey;
      _searchLimit = 60;
      _searchFound = 0;
      _searchMoreBusy = false;
    }
    final String sKey = '$baseKey|$_searchLimit';
    if (_searchKey != sKey) {
      _searchKey = sKey;
      final found = query.trim().isEmpty
          ? const <ShowItem>[]
          : cat!.search(query, limit: _searchLimit);
      _searchFound = found.length;
      _searchMoreBusy = false;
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
    // Kick the API lane once per kind+query (post-frame, like
    // the adult lane); catalogue results above paint first and
    // never wait on the Worker.
    final String apiKey = '$searchKind|${query.trim().toLowerCase()}';
    if ((searchKind == 'Movie / Series' || searchKind == 'Anime') &&
        query.trim().length >= 2 &&
        _apiKey != apiKey) {
      WidgetsBinding.instance.addPostFrameCallback(
          (_) => _runApiSearch(searchKind, query.trim()));
    }
    final String mergedKey =
        '$sKey|${_apiKey == apiKey ? identityHashCode(_apiResults) : 0}';
    if (_mergedKey != mergedKey) {
      _mergedKey = mergedKey;
      _mergedCache = mergeApiSearchResults(_searchCache,
          _apiKey == apiKey ? _apiResults : const <ShowItem>[]);
    }
    final results = _mergedCache;
    final List<JavItem> adultShown = _adultShown;
    // A grid too short to scroll fires no bottom notification:
    // keep paging while fewer than a screenful shows and more
    // exists (filtered-empty Adult Content already had its
    // spacer; this covers every search kind the same way).
    if (query.trim().isNotEmpty && !_searchPending) {
      if ((searchKind == 'Movie / Series' || searchKind == 'Anime') &&
          results.length < 12 &&
          _searchFound >= _searchLimit) {
        WidgetsBinding.instance
            .addPostFrameCallback((_) => _loadMoreCatalogueSearch());
      } else if (AdultGate.open &&
          !_adultBusy &&
          !_adultMoreBusy &&
          adultShown.length < 6 &&
          _adultResults.isNotEmpty &&
          ((searchKind == 'Adult Content' && !_adultMoreEnd) ||
              (searchKind == 'JAV' && !_javMoreEnd) ||
              (searchKind == 'Adult Web Series' && !_webMoreEnd))) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (searchKind == 'Adult Content') {
            _loadMoreAdult();
          } else if (searchKind == 'JAV') {
            _loadMoreJav();
          } else {
            _loadMoreWebSeries();
          }
        });
      }
    }
    // CustomScrollView + SliverGrid: the search GridView was
    // shrinkWrap inside a ListView, building all 60 poster cards
    // (and decoding 60 posters) on every keystroke.
    // Bottom-scroll pagination (Ruposh 2026-12-25): the next
    // Adult Content page loads ONLY when this scroll reaches
    // the very bottom (extentAfter ~0) — never prefetched while
    // reading, so it cannot lag. _loadMoreAdult guards kind,
    // query, busy and end state; every other scroll is ignored.
    return NotificationListener<ScrollNotification>(
      onNotification: (ScrollNotification n) {
        if (n.depth == 0 && n.metrics.axis == Axis.vertical) {
          // Adult kinds keep their bottom-only rule (extentAfter
          // ~0, Ruposh 2026-12-25); catalogue search and the
          // main-page feed page a little ahead of the bottom
          // so the next posters are seated before the end.
          if (n.metrics.extentAfter <= 64) {
            _loadMoreAdult();
            _loadMoreJav();
            _loadMoreWebSeries();
          }
          if (n.metrics.extentAfter <= 600) {
            _loadMoreCatalogueSearch();
          }
          if (n.metrics.extentAfter <= 900) {
            _loadMoreMain();
          }
        }
        return false;
      },
      child: CustomScrollView(
      // Dragging results dismisses the keyboard instead of it
      // covering them (problem 67); wider cache while searching
      // so scroll-back does not rebuild placeholder cards (69).
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      // 1400 built/decoded far-offscreen poster cards on every
      // search rebuild; 800 still covers scroll-back.
      cacheExtent: query.trim().isNotEmpty ? 800 : 600,
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(14, pad.top + 14, 14, 0),
          sliver: SliverList.list(children: [
        Row(children: [
          Expanded(
            child: Text(widget.animeOnly ? 'Anime' : 'Show',
                style: const TextStyle(
                    fontSize: 30, fontWeight: FontWeight.w800)),
          ),
          IconButton(
            tooltip: 'Downloads',
            icon: const Icon(Icons.download_outlined),
            onPressed: () => pushOnce(context,
                opaqueRoute<void>((_) => const DownloadsScreen())),
          ),
          IconButton(
            tooltip: 'Search',
            icon: Icon(searchOpen || query.trim().isNotEmpty
                ? Icons.close
                : Icons.search),
            onPressed: () {
              if (searchOpen || query.trim().isNotEmpty) {
                _closeSearch();
              } else {
                setState(() => searchOpen = true);
              }
            },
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
                  setState(() {
                    _pendingQuery = v.trim();
                    query = v.trim();
                  });
                },
                // Debounced: cat.search scans every catalogue source
                // synchronously in build, so each keystroke paid a full
                // scan for a query the next keystroke replaced (typing
                // lag). 180 ms still feels instant; clear is immediate.
                onChanged: (v) {
                  _searchDebounce?.cancel();
                  if (v.trim().isEmpty) {
                    setState(() {
                      _pendingQuery = '';
                      query = '';
                    });
                    return;
                  }
                  // Heading follows the box at once (problem 68)
                  // via _pendingTick only — no whole-page
                  // setState per keystroke (typing lag,
                  // 2026-12-29). 280ms debounce: cat.search is a
                  // synchronous ~88k catalogue scan in build, so
                  // at 120ms fast typing still paid it mid-word.
                  if (_pendingQuery != v) {
                    _pendingQuery = v;
                    _pendingTick.value++;
                  }
                  _searchDebounce =
                      Timer(const Duration(milliseconds: 280), () {
                    if (mounted && query != v.trim()) {
                      setState(() => query = v.trim());
                    }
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
                  suffixIcon: Row(mainAxisSize: MainAxisSize.min, children: [
                    VoiceMicButton(
                        controller: searchBox,
                        mode: VoiceMode.search,
                        size: 34,
                        iconSize: 19,
                        onSearch: (v) {
                          _searchDebounce?.cancel();
                          setState(() {
                            _pendingQuery = v.trim();
                            query = v.trim();
                          });
                        }),
                    if (searchBox.text.isNotEmpty)
                      IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () {
                            _searchDebounce?.cancel();
                            setState(() {
                              query = '';
                              _pendingQuery = '';
                              searchBox.clear();
                            });
                          }),
                  ]),
                ),
              ),
            ),
            if (!widget.animeOnly) ...[
            const SizedBox(width: 8),
            // Old kind dropdown next to the search box. Hidden on
            // the Anime tab: its search scope is fixed to Anime.
            GlassMenuButton<String>(
              // Liquid-glass dropdown (Ruposh 2026-12-29): menu
              // drops under the chip, selected highlight stays
              // INSIDE the glass box, light black tint kept.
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
                _searchDebounce?.cancel();
                setState(() {
                  searchKind = kind;
                  _pendingQuery = searchBox.text.trim();
                  query = searchBox.text.trim();
                });
              },
              items: [
                for (final k in const [
                  'Movie / Series', 'Anime', 'JAV', 'Adult Content',
                  'Adult Web Series',
                ])
                  GlassMenuItem(
                      value: k,
                      child: Row(children: [
                        SizedBox(
                            width: 22,
                            child: k == searchKind
                                ? const Icon(Icons.check, size: 16)
                                : null),
                        Text(k,
                            style: TextStyle(
                                fontWeight: k == searchKind
                                    ? FontWeight.w700
                                    : FontWeight.w400)),
                      ])),
              ],
              // Compact chip label: 'Adult Web Series' at full
              // width squeezed the field until its placeholder
              // truncated (problem 67). Menu keeps full names.
              child: Chip(
                visualDensity: VisualDensity.compact,
                label: Text(
                    switch (searchKind) {
                      'Movie / Series' => 'Movie',
                      'Adult Content' => 'Adult',
                      'Adult Web Series' => 'Web Series',
                      _ => searchKind,
                    },
                    style: const TextStyle(fontSize: 12)),
                avatar: const Icon(Icons.arrow_drop_down, size: 18),
              ),
            ),
            ],
          ]),
        ],
          ]),
        ),
        if (searchKind == 'Adult Content' &&
            AdultGate.open &&
            (searchOpen || query.trim().isNotEmpty))
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
            sliver: SliverToBoxAdapter(
                child: AdultFilterBar(
              filter: _adultFilter,
              savedOnly: _adultSavedOnly,
              onChanged: (bool trailerChanged) {
                setState(() {});
                // Trailer cards are only fetched in trailer
                // mode: toggling it re-runs this search.
                if (trailerChanged && query.trim().isNotEmpty) {
                  _adultKey = '';
                  _runAdultSearch('Adult Content', query.trim());
                }
              },
              onSavedOnly: (bool v) =>
                  setState(() => _adultSavedOnly = v),
              onCategory: () async {
                final String? name = await adultCategorySheet(context);
                if (name == null || !mounted) return;
                _searchDebounce?.cancel();
                final String cq = adultCategoryQuery(name);
                setState(() {
                  searchBox.text = cq;
                  _pendingQuery = cq;
                  query = cq;
                });
              },
            )),
          ),
        if (query.trim().isNotEmpty) ...[
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            sliver: SliverToBoxAdapter(
                child: ValueListenableBuilder<int>(
              valueListenable: _pendingTick,
              builder: (_, __, ___) => Row(children: [
                Expanded(
                    child: _heading(
                        'Results: ${_searchPending ? _pendingQuery.trim() : query.trim()}')),
                if (_searchPending ||
                    _adultBusy ||
                    _adultMoreBusy ||
                    _apiBusy)
                  const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2)),
              ]))),
          ),
          if (searchKind == 'Adult Content' &&
              AdultGate.open &&
              _adultVerify.isNotEmpty)
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              sliver: SliverToBoxAdapter(
                  child: adultVerifyChips(_adultVerify,
                      _adultVerifyOpened, query.trim(),
                      _retryAdultVerify)),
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
                    : adultShown.isEmpty))
              SliverPadding(
                padding: EdgeInsets.fromLTRB(14, 0, 14, searchBottomPad),
                sliver: SliverToBoxAdapter(
                    // Pending typing / not-yet-kicked search is
                    // 'searching', never 'Nothing found' (68).
                    child: (_adultBusy ||
                            _searchPending ||
                            _adultKey !=
                                '$searchKind|${query.trim().toLowerCase()}')
                        ? const Center(
                            child: Padding(
                                padding: EdgeInsets.all(24),
                                child: CircularProgressIndicator()))
                        : Column(
                            crossAxisAlignment:
                                CrossAxisAlignment.start,
                            children: <Widget>[
                              Text(_adultResults.isNotEmpty &&
                                      searchKind == 'Adult Content'
                                  ? tr('Nothing matches the filter — widen the duration')
                                  : tr('Nothing found')),
                              // Filtered-empty must stay scrollable
                              // to the bottom or page 2+ can never
                              // trigger (short page = no scroll).
                              if (_adultResults.isNotEmpty &&
                                  searchKind == 'Adult Content' &&
                                  !_adultMoreEnd)
                                SizedBox(
                                    height:
                                        MediaQuery.sizeOf(context)
                                                .height *
                                            0.6),
                            ],
                          )),
              )
            else
              SliverPadding(
                padding: EdgeInsets.fromLTRB(8, 0, 8, searchBottomPad),
                sliver: SliverGrid(
                  gridDelegate:
                      const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 2,
                          mainAxisSpacing: 8,
                          crossAxisSpacing: 6,
                          childAspectRatio: 1.18),
                  delegate: SliverChildBuilderDelegate(
                    (_, i) {
                      if (searchKind == 'Adult Web Series' &&
                          i >= _adultResults.length) {
                        return PordaxCard(
                            post: _pordaxResults[i - _adultResults.length]);
                      }
                      final it = adultShown[i];
                      if (!_searchPending)
                        _prefetchAdultPosters(adultShown, i + 4);
                      final String dur = _searchDurLabel(it.durationSec);
                      final String src = it.siteName.isNotEmpty
                          ? it.siteName
                          : it.site;
                      return GestureDetector(
                        // Stable identity per result: scrolling
                        // back reuses the loaded card instead of
                        // a fresh placeholder (problem 69).
                        key: ValueKey<String>('adult-search|${it.url}'),
                        onTap: () => pushOnce(
                            context,
                            opaqueRoute<void>((_) =>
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
                                  child: Stack(
                                      fit: StackFit.expand,
                                      children: [
                                        _posterImage(context, it.poster,
                                            fallbacks: [
                                              if (it.posterAlt.isNotEmpty)
                                                it.posterAlt
                                            ]),
                                        // Source + real duration on
                                        // the card (problem 69);
                                        // unknown duration shows
                                        // nothing, never invented.
                                        if (src.isNotEmpty)
                                          Positioned(
                                            left: 6,
                                            bottom: 6,
                                            child: Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                      horizontal: 6,
                                                      vertical: 2),
                                              decoration: BoxDecoration(
                                                  color: Colors.black54,
                                                  borderRadius:
                                                      BorderRadius.circular(6)),
                                              child: Text(src,
                                                  style: const TextStyle(
                                                      color: Colors.white,
                                                      fontSize: 10)),
                                            ),
                                          ),
                                        if (dur.isNotEmpty)
                                          Positioned(
                                            right: 6,
                                            bottom: 6,
                                            child: Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                      horizontal: 6,
                                                      vertical: 2),
                                              decoration: BoxDecoration(
                                                  color: Colors.black54,
                                                  borderRadius:
                                                      BorderRadius.circular(6)),
                                              child: Text(dur,
                                                  style: const TextStyle(
                                                      color: Colors.white,
                                                      fontSize: 10)),
                                            ),
                                          ),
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
                        : adultShown.length,
                    addAutomaticKeepAlives: false,
                  ),
                ),
              ),
          ] else if (results.isEmpty)
            SliverPadding(
              padding: EdgeInsets.fromLTRB(14, 0, 14, searchBottomPad),
              sliver: SliverToBoxAdapter(
                  child: Text(_searchPending
                      ? tr('Searching…')
                      : tr('Nothing found'))),
            )
          else
            SliverPadding(
              padding: EdgeInsets.fromLTRB(8, 0, 8, searchBottomPad),
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: gridCols(context, target: 115),
                    mainAxisSpacing: 8,
                    crossAxisSpacing: 6,
                    childAspectRatio: _posterAspect(
                        context, gridCols(context, target: 115), 16)),
                delegate: SliverChildBuilderDelegate(
                  (_, i) {
                    if (!_searchPending) _prefetchPosters(results, i + 9);
                    return RepaintBoundary(
                        child: _posterCard(results[i],
                            width: _posterCellWidth(
                                context, gridCols(context, target: 115), 16)));
                  },
                  childCount: results.length,
                  addAutomaticKeepAlives: false,
                ),
              ),
            ),
        ] else if (searchOpen) ...[
          // Search mode with no query yet: hero/Platforms/Trending
          // rows sat half-hidden under the search box + keyboard
          // (problem 40). Browse returns when search closes;
          // typing swaps in results above, as before.
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(14, 24, 14, 0),
            sliver: SliverToBoxAdapter(
                child: Text(tr(widget.animeOnly
                    ? 'Search anime…'
                    : 'Search movies, series…'))),
          ),
        ] else ...[
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 0),
            sliver: SliverList.list(children: [
          const SizedBox(height: 12),
          if (!widget.animeOnly) ...[
          _hero(),
          if (visibleCont.isNotEmpty) ...[
            _heading('Continue watching'),
            _continueRow(visibleCont),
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
                ]);
              },
            ),
          ),
          const SizedBox(height: 10),
          Glass(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            onTap: () => pushOnce(context, 
                opaqueRoute<void>((_) => const AiScreen())),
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
            clipBehavior: Clip.none,
            child: Row(children: [
              for (final name in _chips)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: _chipPill(name),
                ),
            ]),
          ),
          ],
            ]),
          ),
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
                // Anime: one row per normalized category name,
                // whatever order/alias a website used — a
                // repeated category can never render twice.
                final seenCats = <String>{};
                final List<_ShowRow> visibleRows = <_ShowRow>[
                  for (final row in rows)
                    if ((_rowItems[_rowKey(chip, row)] == null ||
                            _rowItems[_rowKey(chip, row)]!.isNotEmpty) &&
                        (chip != 'Anime' ||
                            seenCats.add(row.name
                                .toLowerCase()
                                .replaceAll(RegExp(r'[^a-z0-9]'), ''))))
                      row,
                ];
                Widget rowWidget(_ShowRow row) {
                  final List<ShowItem>? items =
                      _rowItems[_rowKey(chip, row)];
                  if (items == null) {
                    return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _heading(row.name, inset: true),
                          _rowSkeleton(),
                        ]);
                  }
                  return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _heading(row.name,
                            inset: true,
                            onTap: () =>
                                _openRowPage(chip, row, items)),
                        _posterRow(items, 'showrow:$chip:${row.name}',
                            () => _loadMoreRow(chip, row)),
                      ]);
                }

                final List<Widget> tail = <Widget>[
                  if (allLoaded && !anyLoaded)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(14, 24, 14, 0),
                      child: Text(tr('Nothing found')),
                    ),
                  // Old Anime end: Hentai tile, 18+ only,
                  // after every anime row (nf-hentai).
                  if (chip == 'Anime' && AdultGate.open)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SizedBox(height: 22),
                          Glass(
                            onTap: () => pushOnce(
                                context,
                                opaqueRoute<void>((_) =>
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
                        ])),
                ];
                // Bottom feed (2026-12-31): continuation rows
                // under the seated rows, before the tail so the
                // Anime-end Hentai tile stays last. Building the
                // last feed row (or the tail when the feed is
                // still empty) arms the next page, so a short
                // chip page (Trending: 4 rows) fills and keeps
                // loading instead of ending at the first bottom.
                // Anime: never render bottom-feed rows — they
                // were the repeated categories (Ruposh
                // 2027-01-01). Continuation cards merge into
                // the one category row above instead.
                final more = chip == 'Anime'
                    ? const <(_ShowRow, List<ShowItem>)>[]
                    : _moreRows[chip] ??
                        const <(_ShowRow, List<ShowItem>)>[];
                Widget moreWidget(int index) {
                  final (row, items) = more[index];
                  return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _heading(row.name,
                            inset: true,
                            onTap: () =>
                                _openRowPage(chip, row, items)),
                        _posterRow(
                            items,
                            'showmore:$chip:${row.name}:$index',
                            () => _loadMoreMoreRow(chip, index)),
                      ]);
                }

                return SliverPadding(
                  padding: EdgeInsets.fromLTRB(0, 0, 0, pad.bottom + 16),
                  sliver: SliverList.builder(
                    addAutomaticKeepAlives: false,
                    itemCount:
                        visibleRows.length + more.length + tail.length,
                    // Keyed by row identity: a row that loads
                    // empty leaves the list and must not hand its
                    // horizontal scroll state to the next row.
                    itemBuilder: (_, i) {
                      // Anime excluded: its list never grows
                      // (continuation merges into the category
                      // row), so this re-arm would loop every
                      // frame and drain the whole catalogue.
                      // Anime pages on bottom scroll only.
                      if (chip != 'Anime' &&
                          i >= visibleRows.length + more.length - 1) {
                        WidgetsBinding.instance.addPostFrameCallback(
                            (_) => _loadMoreMain());
                      }
                      return i < visibleRows.length
                          ? KeyedSubtree(
                              key: ValueKey<String>(
                                  'showrow:$chip:${visibleRows[i].name}'),
                              child: rowWidget(visibleRows[i]))
                          : i < visibleRows.length + more.length
                              ? KeyedSubtree(
                                  key: ValueKey<String>(
                                      'showmore:$chip:${i - visibleRows.length}'),
                                  child:
                                      moreWidget(i - visibleRows.length))
                              : tail[i - visibleRows.length - more.length];
                    },
                  ),
                );
              },
            ),
        ],
      ],
      ),
    );
  }
}

/// Full grid page for one Show row (old heading-chevron page):
/// title, "Search in <row>" filter, poster grid.
class _RowPage extends StatefulWidget {
  const _RowPage(this.title, this.items,
      {required this.onOpen,
      this.loadMore,
      this.initialSkip = 0,
      this.initialPageSize = 24});
  final String title;
  final List<ShowItem> items;
  final void Function(ShowItem) onOpen;
  // Category continuation (2026-12-31): next catalogue page
  // at (skip, limit); null = finite page. The grid used to
  // end at the seated 24/60 while thousands sat behind it.
  final List<ShowItem> Function(int skip, int limit)? loadMore;
  final int initialSkip;
  final int initialPageSize;
  @override
  State<_RowPage> createState() => _RowPageState();
}

class _RowPageState extends State<_RowPage> {
  String filter = '';
  final _voiceCtl = TextEditingController();

  @override
  void dispose() {
    _voiceCtl.dispose();
    super.dispose();
  }
  late List<ShowItem> items = List.of(widget.items);
  late int _skip = widget.initialSkip;
  // Even a short first page tries one continuation fetch
  // (a TMDB row can seat <24 while its catalogue rule has
  // thousands); a short continuation page is the real end.
  late bool _end = widget.loadMore == null;
  bool _busy = false;

  void _loadMore() {
    if (_busy || _end || widget.loadMore == null) return;
    _busy = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _busy = false;
      if (!mounted || _end) return;
      final fetched = widget.loadMore!(_skip, 60);
      _skip += fetched.length;
      if (fetched.length < 60) _end = true;
      final seen = {for (final i in items) i.id};
      final fresh = [
        for (final i in fetched)
          if (seen.add(i.id)) i
      ];
      if (fresh.isNotEmpty) {
        setState(() => items = [...items, ...fresh]);
      }
      // Duplicate-only page: skip already advanced, retry at
      // once. Filtered grid still under a screenful: keep
      // paging so search-in-category reaches past page 1
      // (2+ chars only; 1 char would scan the whole rule).
      final q = showNorm(filter);
      final shownCount = q.isEmpty
          ? items.length
          : items.where((i) => showNorm(i.title).contains(q)).length;
      if (!_end &&
          (fresh.isEmpty || (q.length >= 2 && shownCount < 12))) {
        _loadMore();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final q = showNorm(filter);
    final shown = q.isEmpty
        ? items
        : [
            for (final i in items)
              if (showNorm(i.title).contains(q)) i
          ];
    // Too short to scroll (or filtered empty): no bottom
    // notification can fire, so arm the next page directly.
    if (!_end &&
        !_busy &&
        (shown.length < 12 && (q.isEmpty || q.length >= 2))) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _loadMore());
    }
    final cols = gridCols(context, target: 115);
    final cell =
        (MediaQuery.sizeOf(context).width - 16 - (cols - 1) * 6) / cols;
    return Scaffold(
      appBar: AppBar(automaticallyImplyLeading: false, title: Text(widget.title)),
      body: Stack(children: [
        // Content scrolls under the search overlay; no black
        // band around the bar (Ruposh 2026-12-31). Clearance
        // is top padding inside the grid.
        Positioned.fill(
          child: shown.isEmpty
              ? Padding(
                  padding: const EdgeInsets.only(top: 54),
                  child: Center(child: Text(tr('Nothing found'))))
              : NotificationListener<ScrollNotification>(
                  onNotification: (ScrollNotification n) {
                    if (n.depth == 0 &&
                        n.metrics.axis == Axis.vertical &&
                        n.metrics.extentAfter <= 600) {
                      _loadMore();
                    }
                    return false;
                  },
                  child: GridView.builder(
                  addAutomaticKeepAlives: false,
                  cacheExtent: 600,
                  padding: const EdgeInsets.fromLTRB(8, 62, 8, 8),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: cols,
                    mainAxisSpacing: 8,
                    crossAxisSpacing: 6,
                    childAspectRatio:
                        cell / (cell * 1.5 + 6 + 60 * fontGrow(context)),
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
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600)),
                                Text(
                                    '${item.year}'
                                    '${item.sources.isEmpty ? '' : ' · ${_sourceCountLabel(item.sources.length)}'}',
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
        ),
        // Single minimal search overlay (Ruposh 2026-12-31):
        // transparent surroundings, light blur inside pill.
        Positioned(
          left: 14,
          right: 14,
          top: 8,
          child: LiquidGlass(
            radius: 999,
            sigma: 14,
            blur: 8,
            child: Container(
              height: 38,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(999),
                color: Colors.white.withValues(alpha: 0.06),
                border: Border.all(
                    color: Colors.white.withValues(alpha: 0.25)),
              ),
              child: Row(children: [
                const SizedBox(width: 14),
                const Icon(Icons.search, size: 19),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _voiceCtl,
                    onChanged: (v) => setState(() => filter = v.trim()),
                    decoration: InputDecoration(
                      hintText: 'Search in ${widget.title}',
                      filled: false,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      contentPadding: EdgeInsets.zero,
                      isDense: true,
                    ),
                  ),
                ),
                VoiceMicButton(
                    controller: _voiceCtl,
                    mode: VoiceMode.search,
                    size: 34,
                    iconSize: 19,
                    onSearch: (v) =>
                        setState(() => filter = v.trim())),
              ]),
            ),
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
      {this.deepto = false, this.adult = false});
  final String name;
  final List<ShowItem> items;
  final ShowCatalogue cat;
  final bool deepto;
  final bool adult;
  @override
  State<_PlatformPage> createState() => _PlatformPageState();
}

class _PlatformPageState extends State<_PlatformPage> {
  final _voiceCtl = TextEditingController();
  late List<ShowItem> items;
  bool loadingMore = false;
  // Catalogue continuation (2026-12-31): platformItems seats
  // at most its default limit 1500 and the grid ended there
  // even when the platform has more tagged titles. The limit
  // grows by 1500 at the scroll bottom (larger limit returns
  // the same prefix plus the next titles); a short return is
  // the real end. Deepto (whole live list) and the TMDB
  // provider fallback are finite and never page this way.
  int _catLimit = 1500;
  bool _catEnd = false;
  bool _catBusy = false;
  bool _providerMode = false;

  void _loadMoreCatalogue() {
    if (_catBusy ||
        _catEnd ||
        _providerMode ||
        widget.deepto ||
        loadingMore) {
      return;
    }
    if (items.length < _catLimit) {
      _catEnd = true;
      return;
    }
    _catBusy = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _catBusy = false;
      if (!mounted || _catEnd) return;
      final fetched = widget.cat.platformItems(widget.name,
          adult: widget.adult, limit: _catLimit + 1500);
      _catLimit += 1500;
      if (fetched.length < _catLimit) _catEnd = true;
      if (fetched.length > items.length) {
        setState(() => items = fetched);
      } else {
        _catEnd = true;
      }
    });
  }
  String note = '';
  String filter = '';
  // Scroll restore (62 back resets): offset saved per platform
  // in-session and handed back on re-enter; the live controller
  // also keeps position across filter/empty-grid remounts. A
  // plain controller starts at 0 and defeats PageStorageKey.
  static final Map<String, double> _offsets = <String, double>{};
  late final ScrollController _scroll = ScrollController(
      initialScrollOffset: _offsets[widget.name] ?? 0);

  void _saveOffset() {
    if (_scroll.hasClients) _offsets[widget.name] = _scroll.offset;
    if (_scroll.hasClients &&
        _scroll.position.hasContentDimensions &&
        _scroll.position.extentAfter <= 600) {
      _loadMoreCatalogue();
    }
  }

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_saveOffset);
    items = List.of(widget.items);
    loadingMore = widget.deepto ||
        (items.isEmpty && !adultPlatforms.contains(widget.name));
    _loadMore();
  }

  @override
  void dispose() {
    _voiceCtl.dispose();
    _scroll.removeListener(_saveOffset);
    _scroll.dispose();
    super.dispose();
  }

  // Not a paging Load more (62): this fetches the whole live/
  // provider list once; the only button is empty-state Try again.
  Future<void> _loadMore() async {
    try {
      await _loadMoreInner();
    } catch (e) {
      // A thrown fetch used to leave loadingMore true forever: spinner
      // stuck, retry button hidden, page dead until re-opened.
      if (kDebugMode) debugPrint('Platform load failed: $e');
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
        _providerMode = true;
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
          item.season == 0 || f.entrySeason == item.season;

      for (final f in found) {
        if (showTitleKey(f.title) == showTitleKey(item.title) &&
            typeOk(f) &&
            yearOk(f) &&
            exactSeason(f)) {
          match = f;
          break;
        }
      }
      if (match == null) {
        for (final f in found) {
          if (showTitleKey(f.title) == showTitleKey(item.title) &&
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
          if (showTitleKey(f.title) == showTitleKey(item.title) &&
              typeOk(f) &&
              seasonOk(f)) {
            // Year disagrees but type/season agree: only accept
            // when no same-type/season alternative exists at all.
            if (found
                    .where((x) =>
                        showTitleKey(x.title) ==
                            showTitleKey(item.title) &&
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
          season: item.season > 0 ? item.season : match.entrySeason,
          sources: match.sources,
          seasons: match.seasons);
    }
    pushOnce(context, opaqueRoute<void>((_) => ShowDetail(open,
            deeptoPlay: !adultPlatforms.contains(widget.name) &&
                (widget.deepto ||
                    open.sources.any((s) => s.site == 'deeptoplay')),
            ownPoster: bangladeshiPlatforms.contains(widget.name))));
  }

  @override
  Widget build(BuildContext context) {
    final shown = _shown;
    // Filtered grid too short to scroll: keep paging the
    // catalogue so search-in-platform reaches past 1500.
    if (!_catEnd &&
        !_catBusy &&
        shown.length < 12 &&
        filter.trim().length >= 2 &&
        items.length >= _catLimit) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _loadMoreCatalogue());
    }
    return Scaffold(
        appBar: AppBar(
            automaticallyImplyLeading: false,
            title: Text(widget.name,
                maxLines: 1, overflow: TextOverflow.ellipsis)),
        body: Stack(children: [
          // Content scrolls under the search overlay; no black
          // band around the bar (Ruposh 2026-12-31).
          Positioned.fill(
            child: shown.isEmpty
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
                    controller: _scroll,
                    addAutomaticKeepAlives: false,
                    cacheExtent: 600,
                    padding: EdgeInsets.fromLTRB(
                        8, note.isNotEmpty ? 110 : 62, 8, 8),
                    // Aspect from real cell width (fixed 0.52 +
                    // 150dp poster overflowed 320dp cells).
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: gridCols(context, target: 115),
                            mainAxisSpacing: 8,
                            crossAxisSpacing: 6,
                            childAspectRatio: () {
                              final cols = gridCols(context, target: 115);
                              final cell = (MediaQuery.sizeOf(context).width -
                                      16 -
                                      (cols - 1) * 6) /
                                  cols;
                              return cell /
                                  (cell * 1.5 + 6 + 60 * fontGrow(context));
                            }()),
                    itemCount: shown.length,
                    itemBuilder: (_, i) {
                      final item = shown[i];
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
                                            16 -
                                            (gridCols(context, target: 115) -
                                                    1) *
                                                6) /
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
                                  maxLines: item.sources.isEmpty ? 2 : 3,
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
          if (loadingMore)
            const Positioned(
              left: 0,
              right: 0,
              top: 0,
              child: LinearProgressIndicator(),
            ),
          if (note.isNotEmpty)
            Positioned(
              left: 14,
              right: 14,
              top: 56,
              child:
                  Text(note, style: const TextStyle(fontSize: 12)),
            ),
          // Single minimal search overlay (Ruposh 2026-12-31):
          // transparent surroundings, light blur inside pill.
          Positioned(
            left: 14,
            right: 14,
            top: 8,
            child: LiquidGlass(
              radius: 999,
              sigma: 14,
              blur: 8,
              child: Container(
                height: 38,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(999),
                  color: Colors.white.withValues(alpha: 0.06),
                  border: Border.all(
                      color: Colors.white.withValues(alpha: 0.25)),
                ),
                child: Row(children: [
                  const SizedBox(width: 14),
                  const Icon(Icons.search, size: 19),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _voiceCtl,
                      onChanged: (v) =>
                          setState(() => filter = v.trim()),
                      decoration: InputDecoration(
                        hintText: tr('Search in {name} ({n})')
                            .replaceAll('{name}', widget.name)
                            .replaceAll('{n}', '${items.length}'),
                        filled: false,
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        contentPadding: EdgeInsets.zero,
                        isDense: true,
                      ),
                    ),
                  ),
                  VoiceMicButton(
                      controller: _voiceCtl,
                      mode: VoiceMode.search,
                      size: 34,
                      iconSize: 19,
                      onSearch: (v) =>
                          setState(() => filter = v.trim())),
                ]),
              ),
            ),
          ),
        ]),
    );
  }
}

/// '1 source' / '1 website', never '1 sources'/'1 websites'
/// (Problems 30/42/54/84 grammar, Show side).
String _sourceCountLabel(int n) => n == 1
    ? tr('{n} source').replaceAll('{n}', '1')
    : tr('{n} sources').replaceAll('{n}', '$n');

String _websiteCountLabel(int n) =>
    '$n ${n == 1 ? tr('website') : tr('websites')}';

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

/// Quality-first queue order for Rtally/MoviBD/MovieLinkBD
/// (Ruposh rule, phone FAIL d54ba31: Dune Part Three decoded
/// 720P while a seated 1080P row sat in the Quality menu).
/// Those sites' download rows seat preset-yellow when the
/// verify gate is slow (status 1, never re-probed), so the old
/// status-first sort let a green 720P Watch file beat a yellow
/// 1080P file every time. Now a gated 720P+ row ranks by its
/// proven quality label before probe status; it stays honestly
/// yellow (no fake green) and auto-next falls to the green
/// lower row if it fails. Proven-dead (0) keeps the old order,
/// Deepto still leads its own titles, and anime rows keep the
/// old status-then-order behaviour exactly (bucket 0), so the
/// phone-PASS anime queue is unchanged among anime rows.
int _qualityBucket((ShowSource, StreamOption) v) {
  final o = v.$2;
  // Unprobed (checking) gated rows must not beat a verified
  // green row merely by quality label; yellow after a real
  // probe attempt keeps the 1080-first rule.
  if (o.status == 0 || o.status == -1 || o.quality < 720) return 0;
  final gated = v.$1.site == 'rtally' ||
      v.$1.site == 'movibd' ||
      v.$1.site == 'movielinkbd';
  if (!gated) return 0;
  return o.quality > 1080 ? 1080 : o.quality;
}

int _queueCompare((ShowSource, StreamOption) a,
    (ShowSource, StreamOption) b, Map<(ShowSource, StreamOption), int> order) {
  // API embed rows are selectable in Source but never the
  // auto-play head: every ready stream ranks ahead of them.
  final aEmbed = isApiEmbedOption(a.$2);
  final bEmbed = isApiEmbedOption(b.$2);
  if (aEmbed != bEmbed) return aEmbed ? 1 : -1;
  final aDeepto = a.$1.site == 'deeptoplay' && a.$2.status != 0;
  final bDeepto = b.$1.site == 'deeptoplay' && b.$2.status != 0;
  if (aDeepto != bDeepto) return aDeepto ? -1 : 1;
  final q = _qualityBucket(b).compareTo(_qualityBucket(a));
  if (q != 0) return q;
  if (a.$2.status != b.$2.status) {
    return b.$2.status.compareTo(a.$2.status);
  }
  return (order[a] ?? 0).compareTo(order[b] ?? 0);
}

List<StreamOption> _dedupeOptions(List<StreamOption> list) {
  // Family dedupe: HDPlay4u reserve hosts / MLBD pool hosts /
  // re-signed twins are ONE server row. Best probe status
  // wins the seat (green > yellow > checking > red); the
  // other hosts stay as internal reserves, emitted only if
  // the seated row probes proven-dead.
  final Map<String, StreamOption> byFamily = <String, StreamOption>{};
  final List<String> order = <String>[];
  int rank(int st) => st == 2
      ? 0
      : st == 1
          ? 1
          : st == -1
              ? 2
              : 3;
  for (final StreamOption o in list) {
    if (!o.url.startsWith('http') ||
        o.label.trim().startsWith('http') ||
        isHardAdStreamUrl(o.url) ||
        !(o.isDownload && !o.isDirect || !isAdStreamUrl(o.url))) {
      continue;
    }
    final String key = streamFamilyKey(o.server, o);
    final StreamOption? prev = byFamily[key];
    if (prev == null) {
      byFamily[key] = o;
      order.add(key);
      continue;
    }
    final StreamOption best =
        rank(o.status) < rank(prev.status) ? o : prev;
    final StreamOption other = identical(best, o) ? prev : o;
    best.reserves = <String>{
      ...best.reserves,
      ...other.reserves,
      if (other.url != best.url) other.url,
    }.toList();
    byFamily[key] = best;
  }
  return <StreamOption>[for (final String k in order) byFamily[k]!];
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
  // Problem 41: detail opened mid-page and late TMDB metadata
  // (genres/tagline/cast/overview/meta) inserted above the
  // viewport, shifting everything already on screen. Own scroll
  // controller (never the route PrimaryScrollController, whose
  // offset this page does not own), pinned to the top until the
  // user actually drags; pending flags reserve skeleton space
  // of the same height the metadata will occupy.
  final ScrollController _scroll = ScrollController();
  bool _userScrolled = false;
  bool _extraPending = true;
  bool _storyPending = true;
  // Cross-source playable variants, resolved in the background while
  // the user reads the detail: Play then hands the player every
  // website's servers (old Source/Audio/Quality menus), not only
  // the selected site's. Key: site|pageUrl|episode.
  final Map<String, List<StreamOption>> _optsCache = {};
  // Live per-website resolve state for the mini player's
  // Finding list (Part 11 problem 12): _optKey ->
  // 'checking' | 'found' | 'ready' | 'failed'. Absent = not
  // tried yet. 'found' is VERIFIED only (a ready row probed
  // green: playlist+segment / media magic); 'ready' is a
  // terminal yellow (ready stream, probe unknown/gated, may
  // play); 'failed' is terminal no-stream / all-red /
  // budget timeout. Every 'checking' arms a per-source
  // timer (queue wait counts) so no row can display
  // checking past its budget, ever.
  final Map<String, String> _sourceState = {};
  final Map<String, Timer> _sourceTimers = {};

  Duration _sourceBudget(ShowSource src) {
    if (src.site == 'anix' || src.site == 'animesuge') {
      return const Duration(seconds: 82);
    }
    if (animeSites.contains(src.site)) {
      return const Duration(seconds: 72);
    }
    return const Duration(seconds: 26);
  }

  void _markSource(ShowSource src, String state,
      {String? key, Duration? budget}) {
    final String k = key ?? _optKey(src);
    _sourceState[k] = state;
    _sourceTimers.remove(k)?.cancel();
    if (state == 'checking') {
      _sourceTimers[k] = Timer(budget ?? _sourceBudget(src), () {
        _sourceTimers.remove(k);
        if (_sourceState[k] != 'checking') return;
        // Terminal transition on timeout: settle from
        // whatever seated, else failed. A late real
        // completion may still flip failed -> found/ready
        // on evidence; checking-forever cannot.
        _settleSourceKey(k, _optsCache[k] ?? const <StreamOption>[]);
      });
    }
    _scheduleStatePaint();
  }

  void _scheduleStatePaint() {
    if (!mounted) return;
    // Covered by the player page: repaint far less often.
    final bool covered = ModalRoute.of(context)?.isCurrent == false;
    _probePaint ??= Timer(Duration(milliseconds: covered ? 1500 : 250), () {
      _probePaint = null;
      if (mounted) setState(() {});
    });
  }

  /// Terminal settle from seated options (no probing here):
  /// green ready = found, yellow/checking ready = ready
  /// (unknown, may play), no ready or all-red = failed.
  void _settleSourceKey(String key, List<StreamOption> options) {
    final ready = options.where((o) => o.isReadyStream).toList();
    final String state;
    if (options.any(isApiEmbedOption)) {
      state = 'ready'; // embed player opens in-app, yellow honest
    } else if (ready.any((o) => o.status == 2)) {
      state = 'found';
    } else if (ready.any((o) => o.status != 0)) {
      state = 'ready';
    } else {
      state = 'failed';
    }
    _sourceState[key] = state;
    _sourceTimers.remove(key)?.cancel();
    _scheduleStatePaint();
    _emitQueueSnapshot();
  }

  /// Probe seated ready rows (family-deduped, bounded) then
  /// settle. While a stream is playing, probing competes
  /// with playback: settle yellow-ready without new probe
  /// traffic (green only from evidence already held).
  Future<void> _probeAndSettle(
      ShowSource src, String key, List<StreamOption> options) async {
    final ready = <StreamOption>[];
    final seenFamily = <String>{};
    for (final o in options) {
      if (!o.isReadyStream || o.status == 0) continue;
      if (!seenFamily.add(streamFamilyKey(src.site, o))) continue;
      ready.add(o);
      if (ready.length >= (_isAnimeTitle ? 2 : 8)) break;
    }
    if (ready.isEmpty || miniPlaybackActive) {
      _settleSourceKey(key, options);
      return;
    }
    await Future.wait([
      for (final o in ready)
        if (o.status == -1 || (o.status == 1 && o.probeAttempts < 2))
          () async {
            o.probeAttempts++;
            o.status = await probeStreamUrl(o.url,
                referer: o.referer.isNotEmpty ? o.referer : src.pageUrl);
          }(),
    ]);
    _settleSourceKey(key, options);
  }

  /// Identity/season guard for playback candidates: family
  /// and era must match the card, and another season's row
  /// must never auto-play as this season's Ep 1. Manual
  /// Source taps are exempt at their call sites.
  // Sources list is already work-era seated by sourcesFor
  // (or identity-filtered card fallback at init); rechecking
  // the entry card's year here dropped real sources when
  // that year was junk or belonged to another season (MLBD
  // S8 2026 card vs ToonWorld S8 2018). Family + season
  // guards stay: a film row / other season never auto-plays.
  bool _candidateOk(ShowSource s) =>
      showFamilyMatchesRow(
          widget.item.type, widget.item.entrySeason, s,
          cardTitle: widget.item.title) &&
      showSeasonMatches(widget.item.entrySeason, widget.item.type, s);

  /// Emit the current ready queue to the mini player on a
  /// state transition: this is the repaint/rescue clock the
  /// frozen mini player lacks (late servers join Source,
  /// probe colours update, without re-enter). Empty queues
  /// never emit (they would clear a playing queue).
  void _emitQueueSnapshot() {
    if (!mounted || _variantFeed.isClosed || sources.isEmpty) return;
    final pairs = <(ShowSource, StreamOption)>[];
    final seenFamily = <String>{};
    void addPair(ShowSource src, StreamOption o) {
      // API embed fallback (VidLink/AnimeSalt) is not a ready
      // stream, but it IS a selectable Source row: excluding
      // it here was why VidLink showed in Where yet never in
      // mini Source (King, phone 2026-12-29). It ranks last
      // (_queueCompare) and mini opens it in-app on tap only.
      if ((!o.isReadyStream && !isApiEmbedOption(o)) ||
          isAdStreamUrl(o.url)) {
        return;
      }
      if (!seenFamily.add(streamFamilyKey(src.site, o))) return;
      pairs.add((src, o));
    }

    for (final src in sources) {
      if (!_candidateOk(src)) continue;
      for (final o
          in _optsCache[_optKey(src)] ?? const <StreamOption>[]) {
        addPair(src, o);
      }
    }
    if (selected != null) {
      for (final o in options) {
        addPair(selected!, o);
      }
    }
    if (pairs.isEmpty) return;
    final order = <(ShowSource, StreamOption), int>{
      for (var i = 0; i < pairs.length; i++) pairs[i]: i
    };
    pairs.sort((a, b) => _queueCompare(a, b, order));
    _variantFeed.add(_toMiniVariants(pairs.take(60).toList()));
  }

  bool get _isAnimeTitle =>
      widget.item.type == 'anime' || sources.any((x) => x.isAnime);
  Future<void>? _preResolve;
  int _preGen = 0;
  // Live queue feed into the mini player (problems 43/45): Play
  // used to hand over a one-shot snapshot, so a website whose
  // pre-resolve / landing resolve finished after Play (Rtally)
  // never joined Source, and Play itself waited on every landing
  // resolve + probe before the first frame. Now the ready queue
  // plays at once and late servers merge in behind it.
  final StreamController<List<MiniVariant>> _variantFeed =
      StreamController<List<MiniVariant>>.broadcast();
  int _queueGen = 0; // stale background completion must not emit
  int _animeTailGen = -1; // one anime auto-Source tail per load
  // Generation whose anime tail already sent finalClear: a
  // late completion / the initial return for that same load
  // must not resurrect spinners after they were cleared
  // (must-fix 16). A new load allocates a new generation.
  int _animeFinalClearGen = -1;
  bool _runtimeFromFile = false; // actual file length beats TMDB

  final Set<int> _mlsbdMissEps = {};
  Timer? _probePaint; // coalesced probe-dot repaint (lag fix)
  List<ShowSource>? _qualitySrc;
  int _qualityEp = -1;
  int _qualityOptLen = -1;
  List<int> _qualityCache = const [];

  String _optKey(ShowSource s) => '${s.site}|${s.pageUrl}|$episode';

  @override
  void initState() {
    super.initState();
    poster = widget.item.poster;
    // TMDB cards already carry the backdrop: use it from the
    // first frame instead of swapping poster->backdrop late
    // (problem 41 metadata change). Deepto/Bangladeshi own
    // poster titles keep their own hero, never TMDB's.
    if (!widget.deeptoPlay && !widget.ownPoster) {
      _backdrop = widget.item.backdrop;
    }
    episode = widget.initialEpisode < 1 ? 1 : widget.initialEpisode;
    // Known-ineligible from the card itself: never reserve a
    // skeleton for anime/Deepto/Bangladeshi titles while the
    // catalogue loads (problem 41 neighbour guard). _init
    // re-checks against the merged source list.
    final cardSrcs = widget.item.sources;
    final cardAnime = cardSrcs.any((x) => x.isAnime);
    final cardDeepto = cardSrcs.any((x) => x.site == 'deeptoplay');
    final cardBd =
        cardSrcs.isNotEmpty && isBangladeshiPlatformTitle(cardSrcs);
    if (widget.deeptoPlay ||
        widget.ownPoster ||
        widget.item.type == 'anime' ||
        cardDeepto ||
        cardAnime ||
        cardBd) {
      _extraPending = false;
    }
    if (widget.deeptoPlay ||
        widget.ownPoster ||
        cardDeepto ||
        (!cardAnime && widget.item.type != 'anime' && cardBd)) {
      _storyPending = false;
    }
    _scroll.addListener(_pinTop);
    _init();
  }

  /// Opens at the top (problem 41): an offset that arrived
  /// without a user drag (route/primary-controller restore,
  /// late metadata) is undone; a real drag (scroll direction
  /// non-idle, then _userScrolled) is never fought.
  void _pinTop() {
    if (_userScrolled || !_scroll.hasClients) return;
    final pos = _scroll.position;
    if (pos.pixels <= 0.5 ||
        pos.userScrollDirection != ScrollDirection.idle) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          !_userScrolled &&
          _scroll.hasClients &&
          _scroll.offset > 0.5 &&
          _scroll.position.userScrollDirection ==
              ScrollDirection.idle) {
        _scroll.jumpTo(0);
      }
    });
  }

  @override
  void dispose() {
    _probePaint?.cancel();
    for (final t in _sourceTimers.values) {
      t.cancel();
    }
    _sourceTimers.clear();
    _variantFeed.close();
    _scroll.removeListener(_pinTop);
    _scroll.dispose();
    super.dispose();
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
      if (kDebugMode) debugPrint('Detail catalogue failed: $e');
      cat = null;
    }
    if (!mounted) return;
    var list = cat == null
        ? widget.item.sources
        : cat.sourcesFor(widget.item.title,
        year: widget.item.year,
        type: widget.item.type,
        season: widget.item.entrySeason,
            preferredSite: widget.preferredSite,
            deeptoPlay: widget.deeptoPlay);
    if (list.isEmpty) {
      // Card fallback is identity-guarded too: a polluted
      // card (film row on a series card) must not re-seat
      // the other work when sourcesFor honestly empties.
      list = [
        for (final s in widget.item.sources)
          if (showIdentityMatches(
              cardType: widget.item.type,
              cardYear: widget.item.year,
              cardSeason: widget.item.entrySeason,
              s: s,
              cardTitle: widget.item.title))
            s,
      ];
      // No polluted fallback: an all-rival card stays
      // honestly empty rather than seating the other work.
    }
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
            season: widget.item.entrySeason,
            spec: '',
            meta: '',
            langs: ''),
        ...list,
      ];
    }
    // Where = every catalogue site for this title (42: only
    // MovieLinkBD+Rtally showed). sourcesFor's year/type/season
    // narrowing can drop sites that were already grouped onto
    // this very card; the card's own sources are same-title by
    // construction, so merge back any missing site+page. The
    // Deepto exception (backup only MLBD+MLSBD) and the adult
    // gate are NOT widened by this merge.
    if (!widget.deeptoPlay &&
        !(list.isNotEmpty && list.first.site == 'deeptoplay')) {
      final Set<String> have = <String>{
        for (final ShowSource x in list) '${x.site}|${x.pageUrl}',
      };
      list = <ShowSource>[
        ...list,
        for (final ShowSource x in widget.item.sources)
          if (!x.adult &&
              x.site != 'deeptoplay' &&
              // Identity guard: merge-back must not re-inject
              // rows sourcesFor removed (film on a series
              // card, rival era, wrong season).
              showIdentityMatches(
                  cardType: widget.item.type,
                  cardYear: widget.item.year,
                  cardSeason: widget.item.entrySeason,
                  s: x,
                  cardTitle: widget.item.title) &&
              showSeasonMatches(
                  widget.item.entrySeason, widget.item.type, x) &&
              have.add('${x.site}|${x.pageUrl}'))
            x,
      ];
    }
    // API Source rows (Worker-only, selectable): proven anime
    // lanes / VidLink seat beside the catalogue; Deepto and
    // adult titles are never widened. Search-merged API rows
    // already in the list are repositioned by seatApiSources.
    if (!widget.deeptoPlay &&
        !list.any((s) => s.adult || s.site == 'deeptoplay')) {
      final animeTitle = widget.item.type == 'anime' ||
          list.any((s) => animeSites.contains(s.site) && s.type == 'anime');
      list = seatApiSources(
          list,
          apiDetailSources(
            title: widget.item.title,
            year: widget.item.year,
            type: widget.item.type,
            season: widget.item.entrySeason,
            poster: widget.item.poster,
            anime: animeTitle,
            existingSites: list.map((s) => s.site).toSet(),
          ));
    }
    list = _dedupeShowSources(list);
    // Identity (King 2026, phone 2026-12-29): a dated movie
    // card with NO catalogue row dated near its year, only
    // undated rows, is ambiguous — MLBD's undated 'King' is
    // the old King No.1, not the 2026 film, yet it seated as
    // Best match and auto-played. When an API row (exact
    // title+year match server-side) exists, undated catalogue
    // rows demote behind it: still in Where/Source, manually
    // selectable, never the auto-play head. No API row = the
    // undated row is the only evidence and stays (legit
    // undated-only titles keep playing).
    final cardYear = showYearOf(widget.item.year);
    if (widget.item.type == 'movie' &&
        cardYear > 0 &&
        list.any((x) => isApiSite(x.site)) &&
        !list.any((x) =>
            !isApiSite(x.site) &&
            showYearOf(x.year) > 0 &&
            (showYearOf(x.year) - cardYear).abs() <= 1)) {
      list = <ShowSource>[
        for (final x in list)
          if (isApiSite(x.site) || showYearOf(x.year) > 0) x,
        for (final x in list)
          if (!isApiSite(x.site) && showYearOf(x.year) == 0) x,
      ];
    }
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
      // Problem 41: no skeleton reserved for metadata that can
      // never arrive (same skip rules as _tmdbExtra/_tmdbPoster).
      final anyDeepto = list.any((s) => s.site == 'deeptoplay');
      final anyAnime = list.any((s) => s.isAnime);
      if (widget.deeptoPlay ||
          widget.ownPoster ||
          widget.item.type == 'anime' ||
          anyDeepto ||
          anyAnime ||
          isBangladeshiPlatformTitle(list)) {
        _extraPending = false;
      }
      if (overview.isNotEmpty ||
          widget.deeptoPlay ||
          widget.ownPoster ||
          anyDeepto ||
          (!anyAnime &&
              widget.item.type != 'anime' &&
              isBangladeshiPlatformTitle(list))) {
        _storyPending = false;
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
    try {
      await _tmdbPosterInner();
    } finally {
      // Storyline settled (hit or honest miss): skeleton ends.
      if (mounted && _storyPending) {
        setState(() => _storyPending = false);
      }
    }
  }

  Future<void> _tmdbPosterInner() async {
    if (widget.deeptoPlay || widget.ownPoster) return;
    if (sources.any((s) => s.site == 'deeptoplay')) return;
    // Anime keeps its website poster, but the old early return
    // also blocked the storyline: catalogue meta has no
    // description, so every anime detail (Demon Slayer,
    // problem 9) showed "No storyline available yet."
    if (widget.item.type == 'anime' || sources.any((s) => s.isAnime)) {
      await _animeStoryline();
      return;
    }
    if (isBangladeshiPlatformTitle(sources)) return;
    final hit = await tmdbPosterFor(
        widget.item.title, widget.item.year, widget.item.type);
    if (!mounted || hit == null) return;
    setState(() {
      poster = hit['poster']!;
      if ((hit['overview'] ?? '').isNotEmpty) overview = hit['overview']!;
    });
  }

  /// Anime storyline (problem 9): TMDB overview first (exact /
  /// year-guarded, poster untouched), trying the card title then
  /// each anime site's own title spelling (plain "Demon Slayer"
  /// card vs Anix "Demon Slayer: Kimetsu no Yaiba"); then the
  /// website title page's real description. Nothing is invented:
  /// a total miss keeps the honest placeholder.
  Future<void> _animeStoryline() async {
    if (overview.isNotEmpty) return;
    final kind = widget.item.type == 'movie' ? 'movie' : 'tv';
    final tried = <String>{};
    final titles = <(String, String)>[
      (widget.item.title, widget.item.year),
      for (final s in sources)
        if (s.isAnime) (s.title, s.year.isNotEmpty ? s.year : widget.item.year),
    ];
    for (final (title, year) in titles) {
      if (tried.length >= 4) break;
      if (!tried.add(showNorm(title))) continue;
      final hit = await tmdbOverviewFor(title, year, kind);
      if (!mounted) return;
      if (hit != null && hit.isNotEmpty) {
        if (overview.isEmpty) setState(() => overview = hit);
        return;
      }
    }
    var pages = 0;
    for (final s in sources) {
      if (pages >= 3) break;
      if (!s.isAnime || s.pageUrl.isEmpty) continue;
      pages++;
      final hit = await websiteOverviewFor(s);
      if (!mounted) return;
      if (hit != null && hit.isNotEmpty) {
        if (overview.isEmpty) setState(() => overview = hit);
        return;
      }
    }
  }

  /// TMDB detail extras via Worker (backdrop, genres, tagline,
  /// runtime, rating, cast, similar): same skip rules and strict
  /// exact-title + year guard as the poster — an ambiguous remake
  /// match shows nothing extra rather than another film's cast.
  /// Similar titles only surface when the catalogue actually has
  /// them, so every card tap lands on real sources.
  Future<void> _tmdbExtra() async {
    try {
      await _tmdbExtraInner();
    } finally {
      if (mounted && _extraPending) {
        setState(() => _extraPending = false);
      }
    }
  }

  Future<void> _tmdbExtraInner() async {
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
    ].take(20).toList();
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
          if (showTitleKey(hit.title) != showTitleKey(t)) continue;
          if (!showFamilyMatches(widget.item.type, hit.type)) continue;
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
      if (!_runtimeFromFile) _runtimeMin = runtime;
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
      _extraPending = false;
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
    // Starters, not futures: creating the resolve future
    // starts it, so all 6-8 websites fetched/regexed their
    // 100-360KB pages on the UI isolate at once and detail
    // scroll dropped frames (Ruposh 2026-12-27). Pool of 3
    // below; primary resolve already runs in parallel, late
    // websites still merge into Source via the tail feed.
    final jobs = <Future<void> Function()>[];
    final perSite = <String, int>{};
    for (final src in sources) {
      // Identity/season guard: a wrong-family/era/season row
      // must never pre-resolve into this card's queue.
      if (!_candidateOk(src)) continue;
      // The selected source is the main resolve's job; resolving it
      // here too doubled the same website fetches and raced itself.
      if (identical(src, selected)) continue;
      // API rows pre-resolve like any website (King, phone
      // 2026-12-29: VidLink was skipped here, so it never
      // resolved, never entered _optsCache, and mini Source
      // never showed it while Where did). One Worker call per
      // provider, bounded by apiResolveSource's own timeout.
      if ((perSite[src.site] ?? 0) >= 2) continue;
      // Anime titles span 7 websites (5 anime + ToonWorld +
      // MLBD); the 6-site cap silently dropped the last one
      // from Source (phone 2026-12-26).
      final siteCap = _isAnimeTitle ? 8 : 6;
      // API providers never count against the website cap:
      // seated after the 3rd group, VidLink fell past the cap
      // on many-site titles and vanished from Source again.
      if (!isApiSite(src.site) &&
          perSite.length >= siteCap &&
          !perSite.containsKey(src.site)) {
        continue;
      }
      perSite[src.site] = (perSite[src.site] ?? 0) + 1;
      if (_optsCache.containsKey(_optKey(src))) {
        _settleSourceKey(
            _optKey(src), _optsCache[_optKey(src)] ?? const []);
        continue;
      }
      _markSource(src, 'checking');
      // Capture the episode key now: _optKey reads the live
      // episode field, so a job finishing after an episode
      // switch would otherwise write its servers/state under
      // the new episode (the old gen guard prevented this).
      final key = '${src.site}|${src.pageUrl}|$ep';
      jobs.add(() => resolveSourceDetailed(src,
              episode: ep,
              season: widget.item.entrySeason,
              allowSearchFallback: false)
          // Anime chain alone is ~13 s VM (4 AJAX hops, live
          // 2026-12-26 .hack/Bungaku/One Piece) + embed fetch +
          // hidden render; 26 s discarded it on the phone VPN
          // and the site read failed. Anime sites 48 s.
          .timeout(
              // Match the resolve backstop: a shorter caller cap
              // discarded the seated outcome and the site read
              // failed forever (queue+chain+landing > 48s for
              // late anime sites, phone 2026-12-26).
              Duration(
                  seconds: (src.site == 'anix' ||
                          src.site == 'animesuge')
                      ? 82
                      : animeSites.contains(src.site)
                          ? 72
                          // MLBD favourite: its HLS master alone
                          // measured 15.3s; 26s in the pool queue
                          // discarded it and Source lost MLBD
                          // (Ruposh Beta 201 Hunger Games).
                          : src.site == 'movielinkbd'
                              ? 60
                              : 26),
              onTimeout: () => const ResolveOutcome([]))
          .then((o) {
        if (o.options.isNotEmpty) {
          _optsCache[key] = o.options;
        }
        // Gen guard: a superseded pre-resolve (Refresh /
        // episode switch) must not write state over the
        // fresh round; its cache seat is episode-keyed and
        // harmless. Probe-then-settle: found = green only.
        if (gen != _preGen) return;
        _probeAndSettle(src, key, o.options);
      }).catchError((Object e) {
        if (gen == _preGen) _settleSourceKey(key, const []);
        if (kDebugMode) debugPrint('Pre-resolve ${src.site} failed: $e');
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
          season: widget.item.entrySeason,
          spec: '',
          meta: '',
          langs: '');
      jobs.add(() => resolveSourceDetailed(mlsbd,
              episode: ep, season: widget.item.entrySeason)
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
            season: widget.item.entrySeason,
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
        if (kDebugMode) debugPrint('MLSBD live check failed: $e');
      }));
    }
    _preResolve = jobs.isEmpty
        ? null
        : () async {
            var next = 0;
            Future<void> worker() async {
              while (next < jobs.length) {
                final job = jobs[next++];
                try {
                  await job();
                } catch (_) {
                  // Each job already records its own failure.
                }
              }
            }

            // Anime crash guard (Ruposh 2027-01-01): anime
            // pages are 100-360KB and regexed on the UI
            // isolate; 3 pool workers + primary + probes
            // hung/crashed the phone on Play. Anime runs
            // one background resolve at a time; Show keeps 3.
            await Future.wait(_isAnimeTitle
                ? [worker()]
                : [worker(), worker(), worker()]);
          }();
  }

  Future<void> _resolve() => _resolveFuture = _resolveInner();

  Future<void> _resolveInner() async {
    final s = selected;
    if (s == null) return;
    // Generation guard: switching episode/source mid-fetch must not let
    // the older fetch overwrite the newer episode's servers (part 20).
    final gen = ++_resolveGen;
    final ep = episode;
    _markSource(s, 'checking',
        budget: Duration(seconds: _isAnimeTitle ? 40 : 26));
    _preResolveOthers();
    setState(() {
      resolving = true;
      resolveNote = '';
      options =
          _dedupeOptions(specOptions(s, episode: ep, season: widget.item.entrySeason));
    });
    ResolveOutcome outcome;
    // Anime primary finishing after the 40s UI cap below: the
    // shared resolve keeps running, but nobody wrote its servers
    // into the cache, so the selected website itself could be
    // missing from mini Source while Where listed it (phone
    // 2026-12-26). Cache on completion under the captured
    // episode key; the tail emit merges it behind playback.
    final primaryFut = resolveSourceDetailed(s,
        episode: ep, season: widget.item.entrySeason);
    if (_isAnimeTitle) {
      final key = '${s.site}|${s.pageUrl}|$ep';
      primaryFut.then((o) {
        if (o.options.isNotEmpty) _optsCache[key] = o.options;
        if (o.hasStream) _probeAndSettle(s, key, o.options);
      }, onError: (Object _) {});
    }
    try {
      // Bounded (Bungaku Shoujo: Finding/Checking forever): a slow
      // primary ends in an honest timeout outcome and auto-next
      // below tries the other websites instead of spinning.
      outcome = await primaryFut
          // Anime chain alone measured ~13 s VM (4 AJAX hops
          // ~3 s floor each, live 2026-12-26) before embed
          // fetch + hidden render, so the old 12 s anime cap
          // expired mid-chain on the phone VPN every time and
          // Anix/AnimeSuge/AnimeLok read failed/checking with
          // no stream (phone FAIL .hack//Legend Of The
          // Twilight). The other websites already race in
          // parallel via pre-resolve/auto-next on the shared
          // in-flight resolve, so a 40 s primary cap does not
          // stack serially — it only stops discarding a
          // stream about to seat.
          .timeout(Duration(seconds: _isAnimeTitle ? 40 : 16),
              onTimeout: () => ResolveOutcome(
                  specOptions(s, episode: ep, season: widget.item.entrySeason),
                  note: tr('{name} is not responding (timeout).')
                      .replaceAll('{name}', s.siteName)));
    } catch (e) {
      if (kDebugMode) debugPrint('Resolve failed: $e');
      if (mounted && gen == _resolveGen) {
        setState(() {
          resolving = false;
          resolveNote = tr('Could not find a stream. Try another source.');
        });
      }
      return;
    }
    if (!mounted || gen != _resolveGen || selected != s) return;
    // API embed fallback (VidLink relay down / AnimeSalt segment
    // 403 from server egress): a manual Source/Where
    // pick opens the Worker embed page in the in-app browser;
    // back returns here. Auto/detail-open never jumps to browser,
    // and the embed row never enters ExoPlayer/auto-next.
    final embed = outcome.options.where(isApiEmbedOption).firstOrNull;
    if (_manualSource &&
        (s.site == 'apividlink' || s.site == 'apisalt') &&
        embed != null &&
        !outcome.hasStream) {
      setState(() {
        options = _dedupeOptions(outcome.options);
        resolveNote = outcome.note;
        resolving = false;
      });
      _settleSourceKey(_optKey(s), outcome.options);
      await browse(embed.url, returnToCaller: true);
      return;
    }
    if (!outcome.hasStream) {
      _settleSourceKey(_optKey(s), outcome.options);
    }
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
      // Verified (green) backup first, then yellow-ready,
      // then checking-ready; identity/season guard always.
      for (final wantStatus in const [2, 1, -1]) {
        if (outcome.hasStream) break;
        for (final candidate in sources) {
          if (identical(candidate, s) || !_candidateOk(candidate)) {
            continue;
          }
          final cached = _optsCache[_optKey(candidate)] ?? const [];
          if (cached.any(
              (o) => o.isReadyStream && o.status == wantStatus)) {
            outcome = ResolveOutcome(cached,
                note: tr('No direct stream on {a}, will play from {b}.')
                    .replaceAll('{a}', s.siteName)
                    .replaceAll('{b}', candidate.siteName));
            chosen = candidate;
            _settleSourceKey(_optKey(candidate), cached);
            break;
          }
        }
      }
    }
    if (!outcome.hasStream && !_manualSource) {
      // Every other distinct site in priority order, not only
      // the rows after the selected one: when AnimeSuge was
      // selected (or auto-chosen) Anix/Aniwatch ahead of it
      // were never tried at all. Sites already proven failed
      // this episode are skipped here (the mini Retry race
      // still re-tries them visibly); three same-site rows
      // (MLBD variants) must not crowd the next real backup.
      final next = <ShowSource>[];
      final triedSites = {s.site};
      for (final candidate in sources) {
        if (!_candidateOk(candidate)) continue;
        if (_sourceState[_optKey(candidate)] == 'failed') continue;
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
          _markSource(next[idx], 'checking',
              budget: Duration(seconds: _isAnimeTitle ? 32 : 12));
          final key = '${next[idx].site}|${next[idx].pageUrl}|$ep';
          resolveSourceDetailed(next[idx],
                  episode: ep,
                  season: widget.item.entrySeason,
                  allowSearchFallback: false)
              // Per-job timeout: the race cap alone left jobs
              // (and their checking state) running to the
              // 35-80s backstop.
              .timeout(Duration(seconds: _isAnimeTitle ? 32 : 12),
                  onTimeout: () => const ResolveOutcome([]))
              .catchError((Object e) => const ResolveOutcome([], note: ''))
              .then((o) {
            tries[idx] = o;
            finished++;
            if (o.options.isNotEmpty) {
              _optsCache[key] = o.options;
            }
            _probeAndSettle(next[idx], key, o.options);
            checkRace();
          });
        }
        // Bounded race: the slowest backup must not hold Play Now
        // hostage; whoever finished with a stream by then wins,
        // the rest keep resolving into the pre-resolve cache.
        await raceDone.future.timeout(
            Duration(seconds: _isAnimeTitle ? 32 : 12),
            onTimeout: () {});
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
    // No probe traffic competing with a playing stream (problem
    // 46 stall): unprobed rows stay honestly checking and
    // probe on the next detail resolve. Adult probes already
    // throttle on the same flag; Show ignored it.
    if (miniPlaybackActive) {
      _settleSourceKey(_optKey(src), opts);
      return;
    }
    final int ep = episode;
    final String key = _optKey(src);
    final seenFamily = <String>{};
    var pending = 0;
    void done() {
      if (--pending > 0) return;
      // Repaint guard is generation/episode based: the old
      // identical(options, opts) was always false (caller
      // seated a deduped copy), so probe dots never repainted.
      if (mounted && episode == ep) _scheduleStatePaint();
      _settleSourceKey(key, opts);
    }

    for (final o in opts.take(_isAnimeTitle ? 4 : 16)) {
      if (isAdStreamUrl(o.url)) {
        o.status = 0; // ad/preview: red, never green
        continue;
      }
      if ((o.isDownload && !o.isDirect) || o.status == 0 || o.status == 2) {
        continue;
      }
      // Yellow may be re-probed once; landing rows stay
      // checking (-1), never preset yellow.
      if (o.status == 1 && o.probeAttempts >= 2) continue;
      if (o.isLanding) continue;
      if (!seenFamily.add(streamFamilyKey(src.site, o))) continue;
      pending++;
      o.probeAttempts++;
      probeStreamUrl(o.url,
              referer: o.referer.isNotEmpty ? o.referer : src.pageUrl)
          .then((int st) {
        o.status = st;
        done();
      }).catchError((Object _) {
        o.status = 1; // probe attempted, unknown: yellow
        done();
      });
    }
    if (pending == 0) _settleSourceKey(key, opts);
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
      final n = episodeCount(s, season: widget.item.entrySeason);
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
  void _playNow() {
    final embed = options.where(isApiEmbedOption).firstOrNull;
    if ((selected?.site == 'apividlink' || selected?.site == 'apisalt') &&
        embed != null &&
        !options.any((o) => o.isReadyStream)) {
      browse(embed.url, returnToCaller: true);
      return;
    }
    _openMini();
  }

  String _miniMeta(int season, int ep, int websiteCount) => <String>[
        tr(widget.item.isMovieFamily ? 'Movie' : 'Series'),
        if (widget.item.year.isNotEmpty) widget.item.year,
        if (season > 0) tr('Season {n}').replaceAll('{n}', '$season'),
        if (!widget.item.isMovieFamily)
          tr('Ep {n}').replaceAll('{n}', '$ep'),
        if (websiteCount > 0) _websiteCountLabel(websiteCount),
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
    if (season != widget.item.entrySeason) {
      final ShowCatalogue cat =
          ShowCatalogue.loaded ?? await ShowCatalogue.load();
      list = cat.sourcesFor(widget.item.title,
          year: widget.item.year,
          type: widget.item.type,
          season: season,
          cardSeason: widget.item.entrySeason,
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
    // Every card opens the full all-seasons view (Ruposh
    // 2026-12-27): union of the card's own work season list,
    // the entry season, and the catalogue season cards for
    // this work era — whichever duplicate/site/season card
    // was tapped. Initial season stays the entry season.
    final seasonNos = <int>{
      if (widget.item.entrySeason > 0) widget.item.entrySeason,
      ...widget.item.seasons,
      for (final sn in ShowCatalogue.loaded?.seasonCards(
              widget.item.title,
              type: widget.item.type,
              year: widget.item.year,
              season: widget.item.entrySeason) ??
          const <ShowItem>[])
        if (sn.season > 0) sn.season,
    }.toList()
      ..sort();
    // Season-0 pack/unknown card opens on its first real
    // season chip, not season 0 (playback lane guard; entry
    // season already does this when the card knows its work).
    final openSeason = widget.item.entrySeason > 0
        ? widget.item.entrySeason
        : (seasonNos.isEmpty ? 0 : seasonNos.first);
    // pushOnce drops a double-tap; the guard clears when the
    // watch page pops so back-then-Play works again.
    pushOnce(
        context,
        // Opaque slide, never the default fade/zoom (Part 11
        // problem 11): the fade blended detail and player into
        // one ghosted frame. Both pages stay fully opaque; the
        // player simply covers the detail. Mini Scaffold is
        // opaque too (mini_player.dart).
        PageRouteBuilder<void>(
            opaque: true,
            transitionDuration: const Duration(milliseconds: 180),
            reverseTransitionDuration:
                const Duration(milliseconds: 150),
            transitionsBuilder: (_, anim, __, child) =>
                SlideTransition(
              position: Tween<Offset>(
                      begin: const Offset(1, 0), end: Offset.zero)
                  .animate(CurvedAnimation(
                      parent: anim, curve: Curves.easeOutCubic)),
              child: child,
            ),
            pageBuilder: (_, __, ___) => MiniWatchScreen(
                  title: widget.item.title,
                  poster: poster.isNotEmpty ? poster : widget.item.poster,
                  about: overview,
                  meta: _miniMeta(openSeason, episode,
                      sources.map((x) => x.site).toSet().length),
                  seasons: widget.item.isMovieFamily
                      ? const <int>[]
                      : seasonNos,
                  season: openSeason,
                  episode: episode,
                  episodeTotal: _episodeTotal,
                  loadEpisode: widget.item.isMovieFamily
                      ? null
                      : (sn, ep) => _miniEpisode(sn, ep),
                  // Neighbour prefetch (Ruposh 2026-12-29):
                  // pure resolve only — never moves this
                  // detail's episode state, feed, or continue
                  // progress for an unwatched episode.
                  // Anime crash guard: neighbour prefetch
                  // launched a second full 8-site resolve
                  // during playback+tail and crashed the
                  // phone. Anime resolves next ep on demand;
                  // Show series prefetch unchanged.
                  prefetchEpisode:
                      widget.item.isMovieFamily || _isAnimeTitle
                          ? null
                          : (sn, ep) => _resolveEpisodePure(sn, ep,
                              saveProgress: false),
                  // Cached seat syncs detail episode + continue
                  // exactly as the loader path would have.
                  onEpisodeSeated: (sn, ep, headSite) {
                    if (sn == widget.item.entrySeason || sn <= 0) {
                      episode = ep;
                    }
                    final src = sources
                        .where((s) => s.siteName == headSite)
                        .firstOrNull;
                    saveContinue(ContinueEntry(
                        title: widget.item.title,
                        year: widget.item.year,
                        type: widget.item.type,
                        poster: poster,
                        site: src?.site ?? '',
                        pageUrl: src?.pageUrl ?? '',
                        episode: ep,
                        season: sn,
                        updated:
                            DateTime.now().millisecondsSinceEpoch));
                  },
                  loadVariants: () =>
                      _miniVariants(first: first, firstSource: selected),
                  variantUpdates: () => _variantFeed.stream,
                  claimedRuntimeMin: _runtimeMin,
                  onDurationKnown: (int minutes) {
                    // File truth over TMDB claim (problem 43).
                    if (!mounted || minutes <= 0) return;
                    if ((minutes - _runtimeMin).abs() > 3) {
                      setState(() {
                        _runtimeMin = minutes;
                        _runtimeFromFile = true;
                      });
                    }
                  },
                  // Refresh re-resolves fresh (expired signed URLs
                  // must not replay from cache); report lists
                  // every Where website, not only queued rows.
                  refreshVariants: () async {
                    // Kill the previous queue's background tail
                    // now, not after the re-resolve below: it
                    // must not emit the old Source list over
                    // the refresh (anime tail, recheck
                    // 2026-12-26).
                    ++_queueGen;
                    // Retry must retry: evict shared in-flight
                    // resolves + embed cache so fresh signed
                    // URLs resolve instead of joining a corpse.
                    for (final src in sources) {
                      evictResolveInFlight(src,
                          episode: episode,
                          season: widget.item.entrySeason);
                    }
                    clearEmbedResolveCache();
                    for (final t in _sourceTimers.values) {
                      t.cancel();
                    }
                    _sourceTimers.clear();
                    _optsCache.clear();
                    _sourceState.clear();
                    await _resolve()
                        .timeout(
                            Duration(seconds: _isAnimeTitle ? 40 : 18),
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
                                    .where((o) => o.isReadyStream)
                                    .firstOrNull
                                    ?.url ??
                                '',
                        // Real tried state (Part 11 problem 12):
                        // was hard-coded failed:false, so every
                        // website read 'not tried' for the whole
                        // Finding and after the failure alike.
                        failed: _sourceState[_optKey(s)] == 'failed',
                        state: _sourceState[_optKey(s)] ?? '',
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
    // Any season/episode pick (or Refresh through here)
    // supersedes the previous queue: its background tail
    // must not emit into this episode — same episode number
    // in another season included (recheck 2026-12-26). The
    // same-season path bumps again in _miniVariants.
    ++_queueGen;
    // ep <= 0 = last episode of that season (mini Prev across
    // a season boundary; the previous season's total is only
    // known here, from its merged sources).
    if (season == widget.item.entrySeason || season <= 0) {
      if (ep <= 0) ep = _episodeTotal > 0 ? _episodeTotal : 1;
      if (ep == episode) {
        // Same-season + same-episode is only reachable via
        // Retry / current-episode chip: refresh intent.
        // Re-resolve fresh instead of replaying the same
        // dead signed URLs from cache.
        for (final src in sources) {
          evictResolveInFlight(src,
              episode: episode, season: widget.item.entrySeason);
        }
        clearEmbedResolveCache();
        for (final t in _sourceTimers.values) {
          t.cancel();
        }
        _sourceTimers.clear();
        _optsCache.clear();
        _sourceState.clear();
        options = const [];
        await _resolve()
            .timeout(Duration(seconds: _isAnimeTitle ? 40 : 18),
                onTimeout: () {});
      } else {
        episode = ep;
        options = const [];
        await _resolve()
            .timeout(Duration(seconds: _isAnimeTitle ? 40 : 18),
                onTimeout: () {});
      }
      final variants = await _miniVariants();
      return MiniEpisodeData(
        variants: variants,
        episode: ep,
        episodeTotal: _episodeTotal,
        meta: _miniMeta(widget.item.entrySeason, ep,
            sources.map((x) => x.site).toSet().length),
      );
    }
    return _resolveEpisodePure(season, ep, saveProgress: true);
  }

  /// Side-effect-free episode resolve (the old cross-season
  /// lane, now also the neighbour-prefetch lane, Ruposh
  /// 2026-12-29): catalogue sources for that season in
  /// priority order, API rows seated, landing embeds resolved
  /// to files, proven servers first. Touches no detail
  /// episode state and emits nothing into the variant feed;
  /// continue-progress saves only on a real pick
  /// ([saveProgress]), never for a prefetched neighbour.
  Future<MiniEpisodeData> _resolveEpisodePure(int season, int ep,
      {required bool saveProgress}) async {
    final cat = ShowCatalogue.loaded ?? await ShowCatalogue.load();
    var list = cat.sourcesFor(widget.item.title,
        year: widget.item.year,
        type: widget.item.type,
        season: season,
        cardSeason: widget.item.entrySeason,
        preferredSite: widget.preferredSite,
        deeptoPlay: widget.deeptoPlay);
    if (!AdultGate.open) {
      list = [for (final s in list) if (!s.adult) s];
    }
    // API rows seat on cross-season picks too, or they would
    // vanish from Source the moment another season is chosen.
    if (!widget.deeptoPlay &&
        !list.any((s) => s.adult || s.site == 'deeptoplay')) {
      final animeTitle = widget.item.type == 'anime' ||
          list.any((s) => animeSites.contains(s.site) && s.type == 'anime');
      list = seatApiSources(
          list,
          apiDetailSources(
            title: widget.item.title,
            year: widget.item.year,
            type: widget.item.type,
            season: season,
            poster: widget.item.poster,
            anime: animeTitle,
            existingSites: list.map((s) => s.site).toSet(),
          ));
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
    // Prev across a season boundary asks for ep 0 = that
    // season's LAST episode (mini cannot know its total).
    if (ep <= 0) ep = total > 0 ? total : 1;
    if (_episodeHidden(list, season, ep)) {
      return MiniEpisodeData(
        variants: const <MiniVariant>[],
        episode: ep,
        episodeTotal: total,
        meta: _miniMeta(season, ep, list.map((x) => x.site).toSet().length),
      );
    }
    // First 6 distinct websites in priority order, parallel
    // (anime spans 7-8: the 6 cap dropped Where sites).
    final jobs = <(ShowSource, Future<ResolveOutcome>)>[];
    final seenSites = <String>{};
    for (final s in list) {
      if (!seenSites.add(s.site)) continue;
      jobs.add((
        s,
        resolveSourceDetailed(s, episode: ep, season: season)
            .timeout(
                Duration(seconds: s.isAnime ? 72 : 16),
                onTimeout: () => ResolveOutcome(
                    specOptions(s, episode: ep, season: season)))
            .catchError((Object e) => const ResolveOutcome([])),
      ));
      if (jobs.length >= (_isAnimeTitle ? 8 : 6)) break;
    }
    // First-seat race with overall deadline: the old three
    // serial wait-alls (sites -> landings -> probes) could
    // stack to ~96s past the mini episode cap, which then
    // discarded the landed queue. First ready stream plays;
    // late sites enrich via the next pick/refresh.
    final overall = Stopwatch()..start();
    final overallCap = Duration(seconds: _isAnimeTitle ? 45 : 20);
    final outcomes =
        List<ResolveOutcome?>.filled(jobs.length, null);
    var sitesDone = 0;
    final sitesReady = Completer<void>();
    for (var i = 0; i < jobs.length; i++) {
      final idx = i;
      jobs[idx].$2.then((o) {
        outcomes[idx] = o;
        sitesDone++;
        final anyReady = outcomes.any(
            (x) => x != null && x.options.any((y) => y.isReadyStream));
        if ((anyReady || sitesDone >= jobs.length) &&
            !sitesReady.isCompleted) {
          // Short grace for a higher-priority site still
          // resolving when a backup seats first.
          Timer(const Duration(milliseconds: 1500), () {
            if (!sitesReady.isCompleted) sitesReady.complete();
          });
          if (sitesDone >= jobs.length) sitesReady.complete();
        }
      });
    }
    if (jobs.isNotEmpty) {
      await sitesReady.future.timeout(overallCap, onTimeout: () {});
    }
    for (var i = 0; i < jobs.length; i++) {
      if (deeptoTitle && jobs[i].$1.site != 'deeptoplay') continue;
      final o = outcomes[i];
      if (o != null && o.episodeTotal > total) total = o.episodeTotal;
    }
    var pairs = <(ShowSource, StreamOption)>[
      for (var i = 0; i < jobs.length; i++)
        if (outcomes[i] != null)
          for (final o in outcomes[i]!.options)
            if ((o.isPlayable || isApiEmbedOption(o)) &&
                !isAdStreamUrl(o.url))
              (jobs[i].$1, o),
    ];
    // Landing embeds resolve to their file or drop out,
    // partial at the remaining overall budget.
    final capped = pairs.take(24).toList();
    final readyLists =
        List<List<StreamOption>>.filled(capped.length, const []);
    final landingTracked = <Future<void>>[
      for (var i = 0; i < capped.length; i++)
        (capped[i].$2.isLanding
                ? resolveLandingOptions([capped[i].$2], episode: ep)
                    .timeout(
                        Duration(
                            seconds: capped[i].$1.isAnime ? 20 : 14),
                        onTimeout: () => const <StreamOption>[])
                : Future<List<StreamOption>>.value([capped[i].$2]))
            .then((v) {
          readyLists[i] = v;
        }, onError: (_) {}),
    ];
    final landingLeft = overallCap - overall.elapsed;
    if (landingLeft > Duration.zero) {
      await Future.wait(landingTracked).timeout(landingLeft,
          onTimeout: () => const <void>[]);
    }
    pairs = <(ShowSource, StreamOption)>[];
    final readyFamily = <String>{};
    for (var i = 0; i < readyLists.length; i++) {
      for (final x in readyLists[i]) {
        if (!isAdStreamUrl(x.url) &&
            readyFamily.add(streamFamilyKey(capped[i].$1.site, x))) {
          pairs.add((capped[i].$1, x));
        }
      }
    }
    // Probe race: first green returns at once, probe cap
    // bounds the wait, unprobed rows stay checking (-1) —
    // never forced yellow.
    final probeDone = Completer<void>();
    var probesLeft = 0;
    for (final v in pairs.take(12)) {
      if (isApiEmbedOption(v.$2)) continue; // embed: no probe
      if (v.$2.status != -1 &&
          !(v.$2.status == 1 && v.$2.probeAttempts < 2)) {
        continue;
      }
      probesLeft++;
      v.$2.probeAttempts++;
      probeStreamUrl(v.$2.url,
              referer:
                  v.$2.referer.isNotEmpty ? v.$2.referer : v.$1.pageUrl)
          .then((int st) {
        v.$2.status = st;
        if ((st == 2 || --probesLeft <= 0) && !probeDone.isCompleted) {
          probeDone.complete();
        }
      }).catchError((Object _) {
        v.$2.status = 1;
        if (--probesLeft <= 0 && !probeDone.isCompleted) {
          probeDone.complete();
        }
      });
    }
    if (probesLeft > 0) {
      await probeDone.future.timeout(const Duration(seconds: 4),
          onTimeout: () {});
    }
    final order = <(ShowSource, StreamOption), int>{
      for (var i = 0; i < pairs.length; i++) pairs[i]: i
    };
    pairs.sort((a, b) => _queueCompare(a, b, order));
    if (pairs.isNotEmpty && saveProgress) {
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
      episode: ep,
      variants: <MiniVariant>[
        for (final v in pairs)
          MiniVariant(
            url: v.$2.url,
            label: v.$2.label,
            siteName: v.$1.siteName,
            audio: showAudioLabel(v.$1, v.$2),
            quality: v.$2.quality,
            referer: v.$2.referer.isNotEmpty ? v.$2.referer : v.$1.pageUrl,
            // Embed rows: yellow honest (unprobed landing),
            // never green; mini tap opens the embed in-app.
            status: isApiEmbedOption(v.$2) ? 1 : v.$2.status,
            embed: isApiEmbedOption(v.$2),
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
      ShowSource? exclude,
      {Duration budget = const Duration(seconds: 14)}) async {
    for (final wantStatus in const [2, 1, -1]) {
      for (final candidate in sources) {
        if (identical(candidate, exclude) || !_candidateOk(candidate)) {
          continue;
        }
        // Ready only: a landing-only cache row must not block the
        // auto-next race to a website with an actual file.
        final hit = (_optsCache[_optKey(candidate)] ??
                const <StreamOption>[])
            .where((o) => o.isReadyStream && o.status == wantStatus)
            .firstOrNull;
        if (hit != null) return (candidate, hit);
      }
    }
    final next = <ShowSource>[];
    // Distinct sites, plus one same-site sibling row (another
    // MLBD pack/quality row may hold the playable file).
    final triedSites = <String>{};
    for (final candidate in sources) {
      if (identical(candidate, exclude) || !_candidateOk(candidate)) {
        continue;
      }
      if (candidate.site == exclude?.site && next.isNotEmpty) continue;
      if (triedSites.add(candidate.site)) next.add(candidate);
      if (next.length >= 4) break;
    }
    if (next.isEmpty) return null;
    final ep = episode;
    final tries = List<ResolveOutcome?>.filled(next.length, null);
    final done = Completer<void>();
    var finished = 0;
    Timer? grace;
    void check() {
      if (done.isCompleted) return;
      for (var i = 0; i < tries.length; i++) {
        final o = tries[i];
        if (o == null) {
          // A lower-priority site already has a stream while a
          // higher one still runs: give the lead site (Anix /
          // Aniwatch / AnimeSuge order) a short grace, then
          // play what works — waiting out the slowest lead
          // site was the silent no-fallback stall.
          if (tries.any((t) => t?.hasStream ?? false)) {
            grace ??= Timer(const Duration(milliseconds: 2500), () {
              if (!done.isCompleted) done.complete();
            });
          }
          return;
        }
        if (o.hasStream) {
          done.complete();
          return;
        }
      }
      if (finished >= next.length) done.complete();
    }

    for (var i = 0; i < next.length; i++) {
      final idx = i;
      _markSource(next[idx], 'checking', budget: budget);
      final key = '${next[idx].site}|${next[idx].pageUrl}|$ep';
      resolveSourceDetailed(next[idx],
              episode: ep,
              season: widget.item.entrySeason,
              allowSearchFallback: false)
          .timeout(budget, onTimeout: () => const ResolveOutcome([]))
          .catchError((Object e) => const ResolveOutcome([]))
          .then((o) {
        tries[idx] = o;
        finished++;
        if (o.options.isNotEmpty) _optsCache[key] = o.options;
        _probeAndSettle(next[idx], key, o.options);
        check();
      });
    }
    await done.future.timeout(budget, onTimeout: () {});
    grace?.cancel();
    for (final wantStatus in const [2, 1, -1]) {
      for (var i = 0; i < next.length; i++) {
        final hit = tries[i]
            ?.options
            .where((o) => o.isReadyStream && o.status == wantStatus)
            .firstOrNull;
        if (hit != null) return (next[i], hit);
      }
      // Late finishers may have landed in cache during the timeout.
      for (final candidate in next) {
        final hit = (_optsCache[_optKey(candidate)] ??
                const <StreamOption>[])
            .where((o) => o.isReadyStream && o.status == wantStatus)
            .firstOrNull;
        if (hit != null) return (candidate, hit);
      }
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
    // One queue generation per Play/Refresh/episode load,
    // shared by every _readyVariants race peer below: the
    // peer's gen bump used to kill the winner's tail, and
    // exempting anime from the gen check let a superseded
    // tail emit over a later manual tap/Refresh/season pick
    // (recheck 2026-12-26). Allocating here, before any
    // await, also stops the previous tail at once.
    final int queueGen = ++_queueGen;
    // Overall Play deadline: 'No direct stream' may only
    // appear after every source is terminal or this cap
    // expires — never while rows are still checking inside
    // their budget.
    final overallWatch = Stopwatch()..start();
    // Detail opened before the catalogue finished loading: wait
    // for its sources instead of declaring no stream.
    for (var i = 0; i < 40 && sources.isEmpty && mounted; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    final anime = _isAnimeTitle;
    // A READY stream (direct file) already on the detail plays
    // NOW. A landing-only row (anime episode page / embed) is
    // not ready: treating it as playable was Part 11 problem
    // 14 — Anix's episode page counted as 'chosen', so the
    // AnimeSuge race never started until its landing resolve
    // had burned the whole budget, then the elapsed gate
    // skipped the fallback entirely ('No direct stream').
    bool readyRow(StreamOption o) => o.isReadyStream;
    // Current episode only: a previous episode's cached ready
    // row counted here, so an episode switch skipped awaiting
    // the new resolve and raced with no chosen server (phone
    // 2026-12-26).
    final haveReady = (first != null && readyRow(first)) ||
        options.any(readyRow) ||
        sources.any((src) =>
            _candidateOk(src) &&
            (_optsCache[_optKey(src)] ?? const <StreamOption>[])
                .any(readyRow));
    if (!haveReady && resolving) {
      // Await the same fetch (bounded); on timeout the parallel
      // race below takes over, visibly, per website.
      await _resolveFuture?.timeout(
          Duration(seconds: anime ? 36 : 10),
          onTimeout: () {});
    } else if (!haveReady && options.isEmpty && selected != null) {
      await _resolve().timeout(Duration(seconds: anime ? 36 : 10),
          onTimeout: () {});
    }
    if (!mounted) return const <MiniVariant>[];
    final s = selected;
    if (s == null) return const <MiniVariant>[];
    if (widget.item.type != 'movie' &&
        _episodeHidden(sources, widget.item.entrySeason, episode)) {
      return const <MiniVariant>[];
    }
    // Chosen, best first: manual tap, then a ready stream on
    // the selected site, then a ready stream any other website
    // already proved (priority order — Anix/Aniwatch/AnimeSuge
    // lead for anime), only then a landing row to resolve.
    StreamOption? chosen;
    var chosenSource = s;
    if (first != null && first.isPlayable) {
      chosen = first;
      chosenSource = firstSource ?? s;
    } else {
      // Verified first, then yellow, then checking; inside
      // one status the selected site / source priority
      // order (KatDrama > MovieLinkBD > HDPlay4u) decides.
      for (final wantStatus in const [2, 1, -1]) {
        chosen = options
            .where((o) => readyRow(o) && o.status == wantStatus)
            .firstOrNull;
        if (chosen != null) break;
        for (final candidate in sources) {
          if (!_candidateOk(candidate)) continue;
          final hit = (_optsCache[_optKey(candidate)] ??
                  const <StreamOption>[])
              .where((o) => readyRow(o) && o.status == wantStatus)
              .firstOrNull;
          if (hit != null) {
            chosen = hit;
            chosenSource = candidate;
            break;
          }
        }
        if (chosen != null) break;
      }
      chosen ??= options.where((o) => o.isPlayable).firstOrNull;
    }
    final landingCap =
        Duration(seconds: anime ? 20 : 14);
    List<(ShowSource, StreamOption)> ready;
    if (chosen != null && chosen.isReadyStream) {
      ready = await _readyVariants(chosen, chosenSource,
          queueGen: queueGen,
          optionsSource: s,
          keepFirst: first != null,
          landingCap: landingCap,
          probeCap: Duration(seconds: anime ? 3 : 4));
    } else {
      // No ready stream yet: the selected site's landing rows
      // and EVERY other website resolve IN PARALLEL, first
      // ready queue wins. Sequential primary-then-fallback
      // (12 s + 9 s + landing 14 s) was the filmed ~21 s
      // Finding with no visible AnimeSuge try. Bounded whole:
      // anime 12 s, other 16 s, then honest empty + Retry /
      // Report with every website's state listed.
      final jobs = <Future<List<(ShowSource, StreamOption)>>>[
        if (chosen != null)
          _readyVariants(chosen, chosenSource,
              queueGen: queueGen,
              optionsSource: s,
              keepFirst: first != null,
              landingCap: landingCap,
              probeCap: const Duration(seconds: 2)),
        // A manual server tap is never raced away: only the
        // auto Play Now path races the other websites.
        if (first == null)
          _tryOtherSources(chosenSource,
                budget: Duration(seconds: anime ? 32 : 14))
            .then((other) async {
          if (other == null || !mounted) {
            return const <(ShowSource, StreamOption)>[];
          }
          return _readyVariants(other.$2, other.$1,
              queueGen: queueGen,
              landingCap: landingCap,
              probeCap: const Duration(seconds: 2));
        }),
      ];
      ready = const <(ShowSource, StreamOption)>[];
      final raceDone = Completer<void>();
      var finished = 0;
      for (final job in jobs) {
        job.then((list) {
          finished++;
          if (list.isNotEmpty && ready.isEmpty) ready = list;
          if ((ready.isNotEmpty || finished >= jobs.length) &&
              !raceDone.isCompleted) {
            raceDone.complete();
          }
        }).catchError((Object _) {
          finished++;
          if (finished >= jobs.length && !raceDone.isCompleted) {
            raceDone.complete();
          }
        });
      }
      await raceDone.future.timeout(
          Duration(seconds: anime ? 36 : 16),
          onTimeout: () {});
      // Overall deadline: while any source is still
      // checking inside its budget and the overall cap has
      // not expired, keep awaiting first-seat instead of
      // returning empty under a 'No direct stream' error.
      final overallCap = Duration(seconds: anime ? 45 : 20);
      while (ready.isEmpty &&
          mounted &&
          overallWatch.elapsed < overallCap &&
          sources.any(
              (src) => _sourceState[_optKey(src)] == 'checking')) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        for (final candidate in sources) {
          if (!_candidateOk(candidate)) continue;
          final hit = (_optsCache[_optKey(candidate)] ??
                  const <StreamOption>[])
              .where(readyRow)
              .firstOrNull;
          if (hit != null) {
            ready = [(candidate, hit)];
            break;
          }
        }
      }
      // A job that landed in cache just past the race cap still
      // counts: never declare no-stream over a ready row.
      if (ready.isEmpty && mounted) {
        for (final candidate in sources) {
          if (!_candidateOk(candidate)) continue;
          final hit = (_optsCache[_optKey(candidate)] ??
                  const <StreamOption>[])
              .where(readyRow)
              .firstOrNull;
          if (hit != null) {
            ready = [(candidate, hit)];
            break;
          }
        }
      }
    }
    if (ready.isEmpty) {
      // Terminal settle every checking row before the
      // error can show: error never coexists with checking.
      for (final src in sources) {
        final key = _optKey(src);
        if (_sourceState[key] == 'checking') {
          _settleSourceKey(key, _optsCache[key] ?? const []);
        }
      }
      return const <MiniVariant>[];
    }
    _settleSourceKey(
        _optKey(ready.first.$1),
        _optsCache[_optKey(ready.first.$1)] ??
            [ready.first.$2]);
    await saveContinue(ContinueEntry(
        title: widget.item.title,
        year: widget.item.year,
        type: widget.item.type,
        poster: poster,
        site: ready.first.$1.site,
        pageUrl: ready.first.$1.pageUrl,
        episode: episode,
        season: widget.item.entrySeason,
        updated: DateTime.now().millisecondsSinceEpoch));
    return _toMiniVariants(ready,
        withLoading: _animeFinalClearGen != queueGen);
  }

  // Source loading rows (anime, phone 2026-12-26, Akame ga
  // Kill: Where listed 4 websites, Source held 2, and Sub/Dub
  // arrived one without the other; leaving and re-entering
  // showed all). Every Where website with no seated row yet,
  // and every catalogue-proven Sub/Dub audio still missing
  // for a seated website, shows a spinner row in Source; the
  // tail emit replaces it with the real row the moment it
  // seats, no re-enter needed. Proven only, separately: a ja
  // lang proves a Japanese Sub exists, an en lang proves an
  // English Dub exists; nothing else does. A dub flag alone
  // (e.g. a Hindi dub) proves neither and must not invent
  // Sub+Dub spinners (must-fix 17).
  List<MiniVariant> _animeLoadingRows(
      List<(ShowSource, StreamOption)> pairs) {
    if (!_isAnimeTitle) return const <MiniVariant>[];
    final seatedAudio = <String, Set<String>>{};
    final seatedSites = <String>{};
    for (final v in pairs) {
      if (v.$2.isLanding) continue;
      seatedSites.add(v.$1.site);
      // Tokenise dual labels: a seated 'Japanese + Hindi' (or
      // 'Hindi (Dual Audio)') row IS the seated Sub, so its
      // spinner must retire instead of spinning beside it.
      final seated = seatedAudio.putIfAbsent(v.$1.site, () => <String>{});
      for (final part in showAudioLabel(v.$1, v.$2).split('+')) {
        final token =
            part.replaceAll('(Dual Audio)', '').trim();
        if (token.isNotEmpty) seated.add(token);
      }
    }
    final out = <MiniVariant>[];
    final seenSite = <String>{};
    for (final src in sources) {
      if (!seenSite.add(src.site)) continue;
      if (!animeSites.contains(src.site)) continue;
      if (_sourceState[_optKey(src)] == 'failed' &&
          !seatedAudio.containsKey(src.site)) {
        continue; // tried, honest empty: no spinner forever
      }
      final codes = src.langs
          .toLowerCase()
          .split(RegExp(r'[,+/ ]+'))
          .where((c) => c.isNotEmpty)
          .toSet();
      final subProven =
          codes.contains('ja') || codes.contains('japanese');
      final dubProven =
          codes.contains('en') || codes.contains('english');
      final seated = seatedAudio[src.site] ?? const <String>{};
      MiniVariant row(String label, String audio) => MiniVariant(
            url: 'loading://${src.site}/${audio.toLowerCase()}',
            label: label,
            siteName: src.siteName,
            audio: audio,
            status: -1,
            loading: true,
          );
      if (!seatedSites.contains(src.site) &&
          !subProven &&
          !dubProven) {
        // No proven audio: one honest site spinner only.
        out.add(row('Loading', ''));
      } else {
        if (subProven && !seated.contains('Japanese')) {
          out.add(row('Sub', 'Japanese'));
        }
        if (dubProven && !seated.contains('English')) {
          out.add(row('Dub', 'English'));
        }
      }
    }
    return out;
  }

  List<MiniVariant> _toMiniVariants(
          List<(ShowSource, StreamOption)> pairs,
          {bool withLoading = true}) =>
      <MiniVariant>[
        for (final v in pairs)
          MiniVariant(
            url: v.$2.url,
            label: v.$2.label,
            siteName: v.$1.siteName,
            audio: showAudioLabel(v.$1, v.$2),
            quality: v.$2.quality,
            // Per-server referer: a resolved embed's CDN checks
            // its own embed origin, and auto-next must not carry
            // the previous server's page URL to a different host.
            referer:
                v.$2.referer.isNotEmpty ? v.$2.referer : v.$1.pageUrl,
            status: isApiEmbedOption(v.$2) ? 1 : v.$2.status,
            embed: isApiEmbedOption(v.$2),
            // Proven subtitle tracks (API Worker VTT proxy):
            // gear menu + overlay read MiniVariant.subs.
            subs: <MiniSub>[
              for (final sub in v.$2.subs)
                if (sub.contains('\t'))
                  MiniSub(sub.split('\t').first, sub.split('\t').last),
            ],
          ),
        if (withLoading) ..._animeLoadingRows(pairs),
      ];

  /// The ready cross-source queue for [o] on [s] (landing embeds
  /// resolved to files, downloads and duplicates dropped).
  ///
  /// Fast path (problems 43/45): when the chosen server is already
  /// a ready direct file, Play must not wait on the pre-resolve
  /// grace (2 s) + EVERY landing resolve (cap 14 s) + probe wait
  /// (cap 4 s) stacked in series — that was the filmed 6-7 s
  /// Finding/black before the first frame, and any website still
  /// resolving at snapshot time (Rtally) never joined Source.
  /// The ready rows return at once; landing resolves, probes and
  /// the pre-resolve tail complete in the background and merge
  /// into the playing queue through [_variantFeed] (playing
  /// stream pinned by the mini player, position untouched).
  Future<List<(ShowSource, StreamOption)>> _readyVariants(
      StreamOption o, ShowSource s,
      {required int queueGen,
      ShowSource? optionsSource,
      bool keepFirst = false,
      Duration landingCap = const Duration(seconds: 14),
      Duration probeCap = const Duration(seconds: 4)}) async {
    // Shared with the race peer (see _miniVariants): neither
    // peer's tail is stale to the other, both go stale
    // together when the next load allocates a new generation.
    final int gen = queueGen;
    final int ep = episode;
    // Cross-source queue (old watch page): chosen server first,
    // then the selected site's other servers, then every other
    // catalogue website's resolved servers in priority order.
    List<(ShowSource, StreamOption)> buildVariants() {
      final variants = <(ShowSource, StreamOption)>[];
      final seenFamily = <String>{};
      void addVariant(ShowSource src, StreamOption x,
          {bool manual = false}) {
        // API embed fallback seats as a selectable Source row
        // (mini opens it in-app on tap, never auto-next/head);
        // other download/landing rows stay out as before.
        if (((x.isDownload && !x.isDirect) && !isApiEmbedOption(x)) ||
            variants.length >= 60) {
          return;
        }
        if (isAdStreamUrl(x.url)) return; // ad/preview never queued
        // Identity/season guard (manual tap exempt): a
        // wrong-family/era/season row never queues.
        if (!manual && !_candidateOk(src)) return;
        if (!seenFamily.add(streamFamilyKey(src.site, x))) return;
        variants.add((src, x));
        // Reserve hosts: emitted only as last-resort tail
        // (status 0, hidden in Source) when the seated row
        // is not verified green, or as checking rows when
        // the seated row is proven dead. One visible row
        // per family, never HDPlay4u x4.
        if (x.reserves.isNotEmpty && x.status != 2) {
          for (final reserveUrl in x.reserves) {
            if (variants.length >= 60) break;
            final reserve = StreamOption(
                label: x.label,
                url: reserveUrl,
                quality: x.quality,
                server: x.server,
                referer: x.referer,
                episode: x.episode,
                season: x.season);
            reserve.status = x.status == 0 ? -1 : 0;
            if (seenFamily
                .add('${streamFamilyKey(src.site, x)}|reserve|$reserveUrl')) {
              variants.add((src, reserve));
            }
          }
        }
      }

      addVariant(s, o, manual: keepFirst);
      // options belong to the currently selected source, which an
      // auto-next may have changed since the tapped server's row.
      for (final x in options) {
        addVariant(optionsSource ?? s, x);
      }
      for (final src in sources) {
        if (identical(src, s) || identical(src, optionsSource)) {
          continue;
        }
        for (final x
            in _optsCache[_optKey(src)] ?? const <StreamOption>[]) {
          addVariant(src, x);
        }
      }
      return variants;
    }

    // Full completion: landing embeds -> files, probe, best
    // first. Never hand landing HTML to the player: raw catalogue
    // spec rows (Rtally Vidara/LuluVid/FileMoon embed pages) fed
    // to ExoPlayer were ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED.
    Future<List<(ShowSource, StreamOption)>> complete(
        List<(ShowSource, StreamOption)> variants) async {
      // Fair landing selection (anime): the global first-12 cap
      // let the first websites' embeds eat every slot, so later
      // Where websites never resolved into Source (phone
      // 2026-12-26). Anime: up to 6 embeds per website, 24
      // total, round-robin by website. Others unchanged.
      final animeQ = _isAnimeTitle;
      final landingPick = <int>{};
      final landingRank = <int, int>{};
      if (animeQ) {
        final perSite = <String, int>{};
        var round = 0;
        // Crash guard: 24 hidden-render landing resolves
        // behind anime playback hung the phone; 8 total,
        // 2 per website, late rows still seat via tail.
        while (landingPick.length < 8 && round < 2) {
          var added = false;
          for (var i = 0; i < variants.length; i++) {
            if (landingPick.length >= 8) break;
            final v = variants[i];
            if (!v.$2.isLanding || landingPick.contains(i)) continue;
            if ((perSite[v.$1.site] ?? 0) > round) continue;
            landingRank[i] = perSite[v.$1.site] ?? 0;
            perSite[v.$1.site] = (perSite[v.$1.site] ?? 0) + 1;
            landingPick.add(i);
            added = true;
          }
          if (!added) break;
          round++;
        }
      }
      // Rtally all-links (phone 2026-12-26: kichu kichu ashe):
      // the global first-12 landing cap dropped every Rtally
      // SR server past the first 12 embeds in the cross-site
      // queue, and the 14s cap cut slow SR resolves to [].
      // Every Rtally landing row (up to 20) is picked on top
      // of the other sites' 12, staggered in waves of 4, with
      // a 22s resolve slice. Other sites unchanged.
      final rtallyRank = <int, int>{};
      var rtSeen = 0;
      for (var i = 0; i < variants.length; i++) {
        if (!animeQ &&
            (variants[i].$1.site == 'rtally' ||
                variants[i].$1.site == 'movibd') &&
            variants[i].$2.isLanding &&
            rtSeen < 20) {
          rtallyRank[i] = rtSeen++;
        }
      }
      var landingSeen = 0;
      // Tracked partial completion (Rtally): emit what resolved
      // by 16s instead of holding every server behind the
      // slowest SR embed; the tail re-runs complete() and the
      // embed cache seats the rest. Non-Rtally queues keep the
      // old all-or-nothing wait exactly.
      final readyLists = List<List<StreamOption>>.filled(
          variants.length, const <StreamOption>[]);
      final landingJobs = <Future<List<StreamOption>>>[
        for (var vi = 0; vi < variants.length; vi++)
          if (variants[vi].$2.isLanding &&
              (animeQ
                  ? landingPick.contains(vi)
                  : rtallyRank.containsKey(vi) ||
                      ++landingSeen <= 12))
            // Stagger by per-website rank: starting all 24 at
            // once queues hidden renders past their cap and the
            // late websites die again. First embed per website
            // starts now, siblings follow in waves.
            (animeQ && (landingRank[vi] ?? 0) > 0
                    ? Future<void>.delayed(Duration(
                        seconds: (landingRank[vi] ?? 0) * 4))
                    : (rtallyRank[vi] ?? 0) >= 4
                        ? Future<void>.delayed(Duration(
                            seconds: ((rtallyRank[vi] ?? 0) ~/ 4) * 3))
                        : Future<void>.value())
                .then((_) => resolveLandingOptions([variants[vi].$2],
                    episode: ep)
                    .timeout(
                        rtallyRank.containsKey(vi)
                            ? const Duration(seconds: 22)
                            : landingCap,
                        onTimeout: () => const <StreamOption>[]))
          else if (variants[vi].$2.isLanding)
            // Past the resolve cap (anime 24 / other 12 /
            // Rtally+MoviBD 20 on top): the row itself stays
            // in Source, exactly as base 09f916e's else
            // branch seated it — the cap bounds landing
            // resolves, it must not delete servers from
            // Source (all-links, recheck 2026-12-26). The
            // mini player's landing gate still drops known
            // embed hosts from the playing queue.
            Future<List<StreamOption>>.value([variants[vi].$2])
          else
            Future<List<StreamOption>>.value([variants[vi].$2]),
      ];
      final trackedJobs = <Future<void>>[
        for (var vi = 0; vi < landingJobs.length; vi++)
          landingJobs[vi].then((v) {
            readyLists[vi] = v;
          }, onError: (_) {}),
      ];
      // First-seat partial completion for every queue (the
      // rtally pattern generalised): once a ready stream
      // has seated and a short grace for higher-priority
      // siblings passed, return what resolved; the tail
      // re-runs complete() and enriches behind playback.
      // Await-all held first frame behind the slowest embed.
      final landingWatch = Stopwatch()..start();
      final landingSlice = rtallyRank.isNotEmpty
          ? const Duration(seconds: 16)
          : landingCap;
      var landingDone = false;
      Future.wait(trackedJobs).then((_) => landingDone = true);
      while (!landingDone && landingWatch.elapsed < landingSlice) {
        final anyReady = readyLists.any(
            (list) => list.any((x) => x.isReadyStream));
        if (anyReady &&
            landingWatch.elapsed >=
                const Duration(milliseconds: 2500)) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      final ready = <(ShowSource, StreamOption)>[];
      final readyFamily = <String>{};
      for (var i = 0; i < variants.length; i++) {
        for (final x in readyLists[i]) {
          if (!isAdStreamUrl(x.url) &&
              readyFamily.add(x.status == 0
                  ? '${streamFamilyKey(variants[i].$1.site, x)}|tail|${x.url}'
                  : streamFamilyKey(variants[i].$1.site, x))) {
            ready.add((variants[i].$1, x));
          }
        }
      }
      // Probe race: first green returns at once (not
      // await-all to probeCap), yellow rows re-probe once,
      // unprobed rows stay checking — never forced yellow.
      final probeDone = Completer<void>();
      var probesLeft = 0;
      for (final v in ready.take(animeQ ? 4 : 12)) {
        if ((!v.$2.isDownload || v.$2.isDirect) &&
            (v.$2.status == -1 ||
                (v.$2.status == 1 && v.$2.probeAttempts < 2))) {
          probesLeft++;
          v.$2.probeAttempts++;
          probeStreamUrl(v.$2.url,
                  referer: v.$2.referer.isNotEmpty
                      ? v.$2.referer
                      : v.$1.pageUrl)
              .then((int st) {
            v.$2.status = st;
            if ((st == 2 || --probesLeft <= 0) &&
                !probeDone.isCompleted) {
              probeDone.complete();
            }
          }).catchError((Object _) {
            v.$2.status = 1;
            if (--probesLeft <= 0 && !probeDone.isCompleted) {
              probeDone.complete();
            }
          });
        }
      }
      if (probesLeft > 0) {
        await probeDone.future.timeout(probeCap, onTimeout: () {});
      }
      final order = <(ShowSource, StreamOption), int>{
        for (var i = 0; i < ready.length; i++) ready[i]: i
      };
      // Deepto still leads its own titles (inside the
      // comparator); gated 1080P yellow now beats green 720P.
      ready.sort((a, b) => _queueCompare(a, b, order));
      if (keepFirst && o.status != 0) {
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

    // Race peers share one generation (allocated in
    // _miniVariants), so the winner's tail survives the peer
    // call and late Where websites still merge into Source;
    // the next Play/Refresh/episode/season load allocates a
    // new generation and every older tail goes stale, anime
    // included (recheck 2026-12-26).
    bool stale() =>
        !mounted || episode != ep || gen != _queueGen;
    void emit(List<(ShowSource, StreamOption)> pairs,
        {bool finalClear = false}) {
      if (stale() || _variantFeed.isClosed) return;
      if (finalClear) _animeFinalClearGen = gen;
      // Once this generation final-cleared, a late completion
      // emit stays cleared: spinners never resurrect (16).
      final bool cleared =
          finalClear || _animeFinalClearGen == gen;
      // finalClear with empty pairs still emits (empty list =
      // clear every spinner in the mini player); the old
      // empty-pairs no-op left a missing Dub/site spinner
      // spinning forever (must-fix 14). Non-final empty
      // emits stay a no-op, neighbours unchanged.
      if (pairs.isEmpty && !cleared) return;
      _variantFeed
          .add(_toMiniVariants(pairs, withLoading: !cleared));
    }

    // Background completion behind playback + pre-resolve tail:
    // emit as websites seat, playing stream pinned by mini.
    void scheduleTail() {
      if (_isAnimeTitle) {
        // Race peers share the generation; only one tail polls.
        if (_animeTailGen == gen) return;
        _animeTailGen = gen;
        // Anime auto Source (phone 2026-12-26): Play pressed
        // right after entering the card showed only the first
        // 2 websites; leaving and re-entering showed all,
        // because the cache had warmed meanwhile. The old tail
        // emitted only after complete() — which waits every
        // landing resolve (stagger + 20s cap) on a snapshot
        // taken at its start — so websites seating in the
        // cache during that wait missed the emit, slice after
        // slice. Now: poll the fresh cache every 2s and emit
        // the moment a new ready row seats (playing stream
        // pinned by mini), run landing completion alongside
        // instead of in front, and once pre-resolve ends,
        // retry each still-empty anime website once in place —
        // the re-enter the user had to do by hand. Bounded
        // 150s, stale gen/episode stops everything.
        () async {
          final watch = Stopwatch()..start();
          final seenUrls = <String>{};
          var lastGrowthSec = 0;
          var growth = 0;
          var preDone = _preResolve == null;
          _preResolve?.then((_) => preDone = true);
          var completeRunning = false;
          var completeAfterPre = false;
          var retried = false;
          var retryDone = false;
          void kickComplete() {
            if (completeRunning || stale()) return;
            completeRunning = true;
            final atGrowth = growth;
            complete(buildVariants()).then((pairs) {
              completeRunning = false;
              if (preDone && retried) completeAfterPre = true;
              emit(pairs);
              // Cache grew while this snapshot resolved: its
              // landing rows still need a completion pass.
              if (growth != atGrowth) kickComplete();
            }).catchError((Object _) {
              completeRunning = false;
            });
          }

          void retryEmptySites() {
            retried = true;
            final jobs = <Future<void> Function()>[];
            final perSite = <String, int>{};
            for (final src in sources) {
              if (!_candidateOk(src)) continue;
              if ((perSite[src.site] ?? 0) >= 2) continue;
              if (perSite.length >= 8 &&
                  !perSite.containsKey(src.site)) {
                continue;
              }
              final cached =
                  _optsCache[_optKey(src)] ??
                      const <StreamOption>[];
              if (cached.any((x) => x.isReadyStream)) continue;
              // Selected site with ready options already plays;
              // its landing siblings ride complete(), no retry.
              if (identical(src, s) &&
                  options.any((x) => x.isReadyStream)) {
                continue;
              }
              perSite[src.site] =
                  (perSite[src.site] ?? 0) + 1;
              final key = '${src.site}|${src.pageUrl}|$ep';
              jobs.add(() => resolveSourceDetailed(src,
                      episode: ep,
                      season: widget.item.entrySeason,
                      allowSearchFallback: false)
                  .timeout(
                      Duration(
                          seconds: (src.site == 'anix' ||
                                  src.site == 'animesuge')
                              ? 82
                              : animeSites.contains(src.site)
                                  ? 72
                                  : 26),
                      onTimeout: () =>
                          const ResolveOutcome([]))
                  .then((o) {
                if (o.options.isNotEmpty) {
                  _optsCache[key] = o.options;
                }
                _probeAndSettle(src, key, o.options);
              }).catchError((Object _) {
                _settleSourceKey(key, const []);
              }));
            }
            if (jobs.isEmpty) {
              retryDone = true;
              return;
            }
            // Sequential retry: Future.wait fired every
            // empty anime website at once behind playback.
            () async {
              for (final j in jobs) {
                await j();
              }
              retryDone = true;
            }();
          }

          kickComplete();
          while (watch.elapsed < const Duration(seconds: 150)) {
            await Future<void>.delayed(
                const Duration(seconds: 2));
            if (stale()) return;
            final readyNow = <(ShowSource, StreamOption)>[
              for (final v in buildVariants())
                if (!v.$2.isLanding) v,
            ];
            final fresh = readyNow
                .where((v) => !seenUrls.contains(v.$2.url))
                .toList();
            if (fresh.isNotEmpty) {
              seenUrls.addAll(
                  readyNow.map((v) => v.$2.url));
              growth++;
              lastGrowthSec = watch.elapsed.inSeconds;
              emit(readyNow);
              kickComplete();
            }
            if (preDone && !retried) retryEmptySites();
            if (preDone &&
                retryDone &&
                !completeRunning &&
                !completeAfterPre) {
              kickComplete();
            }
            if (preDone &&
                retryDone &&
                completeAfterPre &&
                !completeRunning &&
                watch.elapsed.inSeconds - lastGrowthSec >= 6) {
              // Tail done: whatever never seated is honestly
              // absent; clear its spinner instead of leaving
              // a loading row spinning forever.
              emit(
                  <(ShowSource, StreamOption)>[
                    for (final v in buildVariants())
                      if (!v.$2.isLanding) v,
                  ],
                  finalClear: true);
              return;
            }
          }
          if (!stale()) {
            emit(
                <(ShowSource, StreamOption)>[
                  for (final v in buildVariants())
                    if (!v.$2.isLanding) v,
                ],
                finalClear: true);
          }
        }();
        return;
      }
      () async {
        await Future<void>.delayed(
            const Duration(milliseconds: 2500));
        if (stale()) return;
        emit(await complete(buildVariants()));
        final pre = _preResolve;
        if (pre != null) {
          // Anime queue+chain+landing can seat the last website
          // ~70s in; a 52s tail still lost it. Ready rows emit
          // at once each slice, before the landing completion.
          final tailSec = _isAnimeTitle ? 110 : 20;
          final tailWatch = Stopwatch()..start();
          var preDone = false;
          pre.then((_) => preDone = true);
          while (!preDone &&
              tailWatch.elapsed < Duration(seconds: tailSec)) {
            await pre.timeout(const Duration(seconds: 8),
                onTimeout: () {});
            if (stale()) return;
            if (_isAnimeTitle) {
              final readyNow = <(ShowSource, StreamOption)>[
                for (final v in buildVariants())
                  if (!v.$2.isLanding) v,
              ];
              if (readyNow.isNotEmpty) emit(readyNow);
            }
            emit(await complete(buildVariants()));
          }
        }
        if (stale()) return;
        emit(await complete(buildVariants()));
        // Tail end is terminal: no source stays checking
        // after the enrichment window closes.
        for (final src in sources) {
          final key = _optKey(src);
          if (_sourceState[key] == 'checking') {
            _settleSourceKey(key, _optsCache[key] ?? const []);
          }
        }
      }();
    }

    if (o.isReadyStream) {
      final variants = buildVariants();
      final readyNow = <(ShowSource, StreamOption)>[
        for (final v in variants)
          if (!v.$2.isLanding) v,
      ];
      if (readyNow.isNotEmpty) {
        // First verified plays immediately: when every ready
        // row is still checking, race probes for a short
        // grace and play the first green; a yellow row
        // (probe attempted, unknown) plays at once after
        // that grace, never await-all. Manual tap exempt.
        if (!keepFirst &&
            !readyNow.any((v) => v.$2.status == 2 || v.$2.status == 1)) {
          final probeDone = Completer<void>();
          var probesLeft = 0;
          for (final v in readyNow.take(8)) {
            if (v.$2.status != -1) continue;
            probesLeft++;
            v.$2.probeAttempts++;
            probeStreamUrl(v.$2.url,
                    referer: v.$2.referer.isNotEmpty
                        ? v.$2.referer
                        : v.$1.pageUrl)
                .then((int st) {
              v.$2.status = st;
              if ((st == 2 || --probesLeft <= 0) &&
                  !probeDone.isCompleted) {
                probeDone.complete();
              }
            }).catchError((Object _) {
              v.$2.status = 1;
              if (--probesLeft <= 0 && !probeDone.isCompleted) {
                probeDone.complete();
              }
            });
          }
          if (probesLeft > 0) {
            await probeDone.future.timeout(
                const Duration(milliseconds: 2500),
                onTimeout: () {});
          }
        }
        // Chosen head unless proven dead with a usable backup;
        // proven-dead tail rows stay for Source honesty/auto-next
        // last resort, never ahead of a usable server.
        final order = <(ShowSource, StreamOption), int>{
          for (var i = 0; i < readyNow.length; i++) readyNow[i]: i
        };
        var headAt = 0;
        var head = readyNow.first;
        // First green head (source priority order preserved
        // in readyNow: KatDrama > MovieLinkBD > HDPlay4u);
        // manual/Deepto/anime heads never overridden.
        if (!keepFirst &&
            head.$1.site != 'deeptoplay' &&
            !head.$1.isAnime &&
            head.$2.status != 2) {
          for (var i = 1; i < readyNow.length; i++) {
            if (readyNow[i].$2.status == 2) {
              head = readyNow[i];
              headAt = i;
              break;
            }
          }
        }
        // Highest proven quality plays first: a seated gated
        // 1080P/720P row (yellow = slow verify, not dead) must
        // not sit behind a lower-quality green head just
        // because Play Now chose the first ready row before it
        // seated. Manual tap (keepFirst), Deepto heads and
        // anime heads are never overridden.
        if (!keepFirst &&
            head.$1.site != 'deeptoplay' &&
            !head.$1.isAnime) {
          for (var i = 1; i < readyNow.length; i++) {
            final v = readyNow[i];
            if (_qualityBucket(v) > 0 &&
                v.$2.quality >= head.$2.quality &&
                (v.$2.quality > head.$2.quality ||
                    v.$2.status > head.$2.status) &&
                (head.$2.status == 0 ||
                    _queueCompare(v, head, order) < 0)) {
              head = v;
              headAt = i;
            }
          }
        }
        final tail = <(ShowSource, StreamOption)>[
          for (var i = 0; i < readyNow.length; i++)
            if (i != headAt) readyNow[i],
        ]
          ..sort((a, b) => _queueCompare(a, b, order));
        final bool headDead = head.$2.status == 0 &&
            tail.any((v) => v.$2.status != 0);
        final fast = headDead
            ? <(ShowSource, StreamOption)>[
                ...tail.where((v) => v.$2.status != 0),
                head,
                ...tail.where((v) => v.$2.status == 0),
              ]
            : <(ShowSource, StreamOption)>[head, ...tail];
        scheduleTail();
        return fast;
      }
    }
    // No ready chosen server (landing race path): pre-resolve
    // grace, then full completion as before. Anime also gets
    // the background tail: this one-shot snapshot was why
    // Where websites seating after Play never joined Source.
    final pre = _preResolve;
    if (pre != null) {
      await pre.timeout(const Duration(seconds: 2), onTimeout: () {});
      if (!mounted) return const <(ShowSource, StreamOption)>[];
    }
    final done = await complete(buildVariants());
    // Background tail always: complete() now returns
    // first-seat partial, so late landing/pre-resolve
    // servers must enrich Source behind playback for every
    // site, not only anime/Rtally.
    scheduleTail();
    return done;
  }

  Future<void> _pickSource() async {
    final picked = await showGlassMenuSheet<ShowSource>(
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
            subtitle: Text(isApiSite(sources[i].site)
                ? '${sources[i].dub ? 'DUB · ' : ''}${tr('API source')}'
                : '${sources[i].dub ? 'DUB · ' : ''}${i == 0 ? tr('Best match') : tr('Found')}${sources[i].hasVideo ? '' : ' · ${tr('no video proof')}'}'),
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
    var used = variants.first;
    for (final v in variants) {
      items = cat.browse(word: v, limit: 60);
      used = v;
      if (items.isNotEmpty) break;
    }
    pushOnce(
        context,
        opaqueRoute<void>((_) => _RowPage(genre, items,
                initialSkip: items.length,
                initialPageSize: 60,
                loadMore: (int at, int limit) =>
                    cat.browse(word: used, skip: at, limit: limit),
                onOpen: (it) => pushOnce(
                    context,
                    opaqueRoute<void>((_) => ShowDetail(it,
                            preferredSite: it.sources.isEmpty
                                ? ''
                                : it.sources.first.site))))));
  }

  Widget _siteIcon(ShowSource s) {
    // API lanes have no website to icon: letter tile only, so
    // no provider (or Worker) favicon is ever fetched/shown.
    if (isApiSite(s.site)) {
      return Container(
        width: 38,
        height: 38,
        alignment: Alignment.center,
        decoration: BoxDecoration(
            color: Theme.of(context)
                .colorScheme
                .onSurface
                .withValues(alpha: .08),
            borderRadius: BorderRadius.circular(10)),
        child: Text(s.siteName.isEmpty ? '?' : s.siteName[0].toUpperCase(),
            style: const TextStyle(fontWeight: FontWeight.w800)),
      );
    }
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
        // Instant letter tile in the exact 38x38 slot until the
        // favicon's first frame decodes (problem 10: Anix icon
        // popped in late over a blank box). Cached favicons
        // decode synchronously and show immediately; the letter
        // is never a layout shift, same size either way.
        frameBuilder: (_, child, frame, wasSynchronouslyLoaded) =>
            (wasSynchronouslyLoaded || frame != null) ? child : letter(),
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
              episode: episode, season: item.entrySeason))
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
    // Cast row height: avatar 68 + gap 6 + name 2 lines +
    // character 2 lines (problem 41: 140 clipped/ellipsised
    // both). Skeleton below reserves exactly this height.
    final castRowH = 156 * fontGrow(context);
    final meta = <String>[
      tr(item.type == 'movie' ? 'Movie' : 'Series'),
      if (item.dub) 'DUB',
      if (dualAudio) tr('Dual Audio'),
      if (_runtimeMin > 0) _runtimeLabel(_runtimeMin),
      if (_rating > 0) '★ ${_rating.toStringAsFixed(1)}',
      if (qualities.isNotEmpty)
        qualities.map((q) => '${q}p').join(' | '),
      if (item.entrySeason > 0)
        tr('Season {n}').replaceAll('{n}', '${item.entrySeason}'),
      if (item.seasons.length > 1)
        '${item.seasons.length} ${tr('Seasons')}',
      if (dateLabel.isNotEmpty) dateLabel,
    ].join(' · ');
    return Scaffold(
      body: NotificationListener<ScrollNotification>(
        onNotification: (n) {
          // Vertical drag only: swiping the cast/similar rails
          // sideways must not unpin the page top.
          if (n is ScrollStartNotification &&
              n.dragDetails != null &&
              n.metrics.axis == Axis.vertical) {
            _userScrolled = true;
          }
          return false;
        },
        child: ListView(
            controller: _scroll,
            primary: false,
            padding: EdgeInsets.zero,
            children: [
        // Old hero: 16/11 backdrop fading into the page, glass X
        // top-left, poster overlapping the hero's bottom edge.
        // Own layer: the sigma-14 backdrop blur + hero image
        // repainted with every detail rebuild/scroll frame.
        RepaintBoundary(
            child: Stack(clipBehavior: Clip.none, children: [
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
              child: LiquidGlass(radius: 999, sigma: 14,
                child: Material(
                  color: Colors.black.withValues(alpha: .26),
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
        ])),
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
                  // Reserve 2 meta lines from the first frame:
                  // runtime/rating/full date/country/qualities
                  // arrive late and used to wrap the meta onto a
                  // new line, pushing the page down (problem 41).
                  ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 35),
                    child: Text(meta,
                        style: TextStyle(
                            fontSize: 12.5, color: c.onSurfaceVariant)),
                  ),
                ]),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Problem 41: while TMDB extras are pending,
                // reserve their typical height (genre chips +
                // tagline + cast) as a skeleton, so arrival
                // replaces space instead of inserting it above
                // Storyline/Play/Where and shifting the page.
                // AnimatedSize smooths the residual difference
                // (wrapped chips/tagline, absent tagline/cast).
                AnimatedSize(
                  duration: const Duration(milliseconds: 250),
                  curve: Curves.easeOut,
                  alignment: Alignment.topCenter,
                  child: (_extraPending &&
                          _genres.isEmpty &&
                          _tagline.isEmpty &&
                          _cast.isEmpty)
                      ? _extraSkeleton(c, castRowH)
                      : Column(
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
                  // Quoted: a bare tagline ("Choose your weapon")
                  // read as stray UI text (problem 41); quotes
                  // mark it as the film's own tagline.
                  Text('“$_tagline”',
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
                    height: castRowH,
                    child: ListView.separated(
                      addAutomaticKeepAlives: false,
                      scrollDirection: Axis.horizontal,
                      clipBehavior: Clip.none,
                      padding: const EdgeInsets.only(right: 2),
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
                            width: 88,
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
                                    maxLines: 2,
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
                          ],
                        ),
                ),
                Text(tr('Storyline'),
                    style: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.w700)),
                const SizedBox(height: 6),
                // Full width, untruncated; honest placeholder only
                // after the storyline fetch settles with a miss.
                // While pending, skeleton lines reserve the space
                // so the real overview does not push Play/Where
                // down on arrival (problem 41).
                AnimatedSize(
                  duration: const Duration(milliseconds: 250),
                  curve: Curves.easeOut,
                  alignment: Alignment.topCenter,
                  child: (overview.isEmpty && _storyPending)
                      ? _storySkeleton(c)
                      : Text(overview.isNotEmpty
                          ? overview
                          : tr('No storyline available yet.')),
                ),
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
                        '${tr('Where to watch')} · ${_websiteCountLabel(websiteCount)}',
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
                                onTap: isApiSite(sources[sj].site)
                                    ? () {
                                        setState(() {
                                          selected = sources[sj];
                                          _manualSource = true;
                                        });
                                        _resolve();
                                      }
                                    : sources[sj].pageUrl.isEmpty
                                        ? null
                                        : () => browse(sources[sj].pageUrl,
                                            returnToCaller: true),
                                child: Padding(
                                  padding: const EdgeInsets.only(
                                      left: 50, top: 8, bottom: 2),
                                  child: Row(children: [
                                    Expanded(
                                      child: Text(
                                          isApiSite(sources[sj].site)
                                              ? '${sources[sj].title} · ${tr('API source')}'
                                              : sources[sj].site ==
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
                                    Icon(
                                        isApiSite(sources[sj].site)
                                            ? Icons.play_circle_outline
                                            : Icons.open_in_browser,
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
                      clipBehavior: Clip.none,
                      itemCount: _similar.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 12),
                      itemBuilder: (_, i) {
                        final it = _similar[i];
                        return GestureDetector(
                          onTap: () => pushOnce(
                              context,
                              opaqueRoute<void>((_) => ShowDetail(it,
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
                                      '${it.year} · ${_sourceCountLabel(it.sources.length)}',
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
        ),
    );
  }

  Widget _skeletonBar(ColorScheme c, double width, double height) =>
      Container(
        width: width,
        height: height,
        decoration: BoxDecoration(
          color: c.surfaceContainerHighest.withValues(alpha: .55),
          borderRadius: BorderRadius.circular(height / 2),
        ),
      );

  /// Reserved genres+tagline+cast height while TMDB extras load
  /// (problem 41): chip row 32+12, tagline line ~20+10, cast
  /// header block 18+21+10, cast row, trailing 18.
  Widget _extraSkeleton(ColorScheme c, double castRowH) => ExcludeSemantics(
        key: const ValueKey('detail-extra-skeleton'),
        child: SizedBox(
          height: 44 + 30 + 18 + 24 + 10 + castRowH + 18,
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  _skeletonBar(c, 72, 32),
                  const SizedBox(width: 8),
                  _skeletonBar(c, 88, 32),
                  const SizedBox(width: 8),
                  _skeletonBar(c, 64, 32),
                ]),
                const SizedBox(height: 12),
                _skeletonBar(c, 180, 20),
                const SizedBox(height: 10),
                const SizedBox(height: 18),
                _skeletonBar(c, 56, 24),
                const SizedBox(height: 10),
                SizedBox(
                  height: castRowH,
                  child: Row(children: [
                    for (var i = 0; i < 3; i++) ...[
                      SizedBox(
                        width: 88,
                        child: Column(children: [
                          Container(
                            width: 68,
                            height: 68,
                            decoration: BoxDecoration(
                              color: c.surfaceContainerHighest
                                  .withValues(alpha: .55),
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(height: 8),
                          _skeletonBar(c, 64, 12),
                          const SizedBox(height: 6),
                          _skeletonBar(c, 48, 11),
                        ]),
                      ),
                      const SizedBox(width: 12),
                    ],
                  ]),
                ),
                const SizedBox(height: 18),
              ]),
        ),
      );

  /// Reserved storyline height (4 lines) while it loads.
  Widget _storySkeleton(ColorScheme c) => ExcludeSemantics(
        key: const ValueKey('detail-story-skeleton'),
        child: SizedBox(
          height: 88,
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _skeletonBar(c, double.infinity, 14),
                const SizedBox(height: 8),
                _skeletonBar(c, double.infinity, 14),
                const SizedBox(height: 8),
                _skeletonBar(c, 260, 14),
                const SizedBox(height: 8),
                _skeletonBar(c, 180, 14),
              ]),
        ),
      );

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
      if (kDebugMode) debugPrint('Downloads refresh failed: $e');
      if (mounted) setState(() => loading = false);
    } finally {
      _refreshing = false;
    }
  }

  void _ensurePoll() {
    _poll ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (ModalRoute.of(context)?.isCurrent != true) return;
      _refresh();
    });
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
      appBar: AppBar(automaticallyImplyLeading: false, title: const Text('Downloads'), actions: [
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
              final yes = await showGlassDialog<bool>(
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
