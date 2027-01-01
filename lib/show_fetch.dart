import 'dart:async';
import 'bridge.dart' show appCheckHeaders;
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'api_sources.dart' show apiResolveSource, isApiSite;
import 'bridge.dart';
import 'data_server.dart';
import 'i18n.dart' show tr;

/// Show catalogue + website fetching (parts 7-33).
///
/// No API key lives in the app. TMDB / AI calls go through the owner's
/// Cloudflare Worker, whose keys stay in Worker secrets. Worker contract
/// (deploy is Ruposh's; app side is ready, parts 24/28/97):
///   GET  $kShowWorkerBase/tmdb?path=search/movie&query=..&year=..
///        -> Worker adds its TMDB key, forwards to
///           api.themoviedb.org/3/<path>?<params>, returns TMDB JSON as-is.
///           Only allowlisted read paths (search/*, discover/*,
///           watch/providers/*, movie/*, tv/*); never echo the key.
///   POST $kShowWorkerBase/ai  {messages:[{role,text}], language,
///        verifiedTitles:[..], system:".."} -> {text:".."}
///        (app also accepts OpenAI choices[] / Gemini candidates[] shapes).
/// Empty base means "not wired yet": UI falls back to catalogue only.
const String kShowWorkerBase = 'https://onair-ai.tausif01729.workers.dev';
const String kShowAiPath = '/ai';
const String kShowTmdbPath = '/tmdb';

class ShowSite {
  const ShowSite(this.key, this.name, this.origin);
  final String key;
  final String name;
  final String origin;
}

/// Catalogue sites (old index.html TB_SITES / NC_BASE origins).
const Map<String, ShowSite> showSites = {
  'movielinkbd': ShowSite(
      'movielinkbd', 'MovieLinkBD', 'https://gajmj5.movielinkbd.cx'),
  'mlsbd': ShowSite('mlsbd', 'MLSBD', 'https://mlsbd.co'),
  'deeptoplay': ShowSite('deeptoplay', 'Deepto Play', 'https://www.deeptoplay.com'),
  'katdrama': ShowSite('katdrama', 'KatDrama', 'https://katdrama.org'),
  'kaidrama': ShowSite('kaidrama', 'Kaidrama', 'https://kaidrama.com'),
  'kissasian': ShowSite('kissasian', 'Kissasian', 'https://kissasian.cam'),
  'dramacool': ShowSite('dramacool', 'Dramacool', 'https://dramacool2.live'),
  'movibd': ShowSite('movibd', 'MoviBD', 'https://movibd.top'),
  'moviekhhd': ShowSite('moviekhhd', 'Moviekhhd', 'https://moviekhhd.net'),
  'koddo': ShowSite('koddo', 'Koddo', 'https://koddo.to'),
  'rtally': ShowSite('rtally', 'Rtally', 'https://rtally.site'),
  'cinedoze': ShowSite('cinedoze', 'Cinedoze', 'https://cinedoze.me'),
  'toonworld': ShowSite('toonworld', 'ToonWorld', 'https://toonworld.xyz'),
  'anix': ShowSite('anix', 'Anix', 'https://anix.com.co'),
  'aniwatch': ShowSite('aniwatch', 'Aniwatch', 'https://aniwatch.co.at'),
  'animesuge': ShowSite('animesuge', 'AnimeSuge', 'https://animesuge.cz'),
  'animedekho': ShowSite('animedekho', 'AnimeDekho', 'https://animedekho.tv'),
  'animelok': ShowSite('animelok', 'AnimeLok', 'https://animelok.cc'),
  'hdplay4u': ShowSite('hdplay4u', 'HDPlay4u', 'https://hdplay4u.net'),
  // API sources (2026-12-28): Worker-only lanes. Origin is the
  // Worker origin, NEVER a provider origin (Ruposh rule:
  // provider URL/key app theke ber kora jabe na). Display name
  // only; resolve/search/play all go through api_sources.dart.
  'apikaa': ShowSite('apikaa', 'KickAssAnime', kShowWorkerBase),
  'apisalt': ShowSite('apisalt', 'AnimeSalt', kShowWorkerBase),
  'apizoko': ShowSite('apizoko', 'ZokoAnime', kShowWorkerBase),
  'apimegaplay': ShowSite('apimegaplay', 'MegaPlay', kShowWorkerBase),
  'apistreamos': ShowSite('apistreamos', 'StreamOS', kShowWorkerBase),
  'apividlink': ShowSite('apividlink', 'VidLink', kShowWorkerBase),
  'apiparadise': ShowSite('apiparadise', 'AnimeParadise', kShowWorkerBase),
  'apidesidub': ShowSite('apidesidub', 'DesiDubAnime', kShowWorkerBase),
};

const Set<String> animeSites = {
  'anix', 'aniwatch', 'animesuge', 'animedekho', 'animelok', 'toonworld',
  // Worker API anime lanes: isAnime/loading-row/pre-resolve
  // behaviour follows the catalogue anime sites. StreamOS and
  // VidLink are movie/series here, so they stay out.
  'apikaa', 'apisalt', 'apizoko', 'apimegaplay',
  'apiparadise', 'apidesidub',
};

/// One catalogue row: a title on one website.
class ShowSource {
  ShowSource({
    required this.site,
    required this.title,
    required this.year,
    required this.type,
    required this.hasVideo,
    required this.pageUrl,
    required this.poster,
    required this.dub,
    required this.season,
    required this.spec,
    required this.meta,
    required this.langs,
    this.adult = false,
    String? normTitle,
    String? key,
  })  : normTitle = normTitle ?? showNorm(title),
        key = key ?? showCleanKey(title);
  final String site;
  final String title;
  final String year;
  final String type; // movie | tv | anime
  final bool hasVideo;
  final String pageUrl;
  final String poster;
  final bool dub; // only when the catalogue itself proves a dub
  final int season;
  final String spec; // site-specific server/episode spec (col 8)
  final String meta; // pipe meta (col 9)
  final String langs;
  final bool adult; // catalogue adult flag; gated lane only, never Show grid

  final String normTitle;
  final String key;

  /// Cached normalised meta for platform token matching (part 26):
  /// platformItems scans every source, re-normalising meta per tap
  /// over ~86k rows was the chip-tap lag.
  late final String normMeta = showNorm(meta);

  /// Poster verdict cached once: browse() re-ran badPoster (Uri
  /// parse + regex) for every one of ~87k rows on every chip scan.
  late final bool posterOk = !badPoster(poster);

  /// Lowercase browse haystack cached once: browse(word:) rebuilt
  /// and lowercased this string per row per scan (Genres chip =
  /// 10 word scans, ~285k row visits, in one build frame).
  late final String browseHay = '$meta $langs $title'.toLowerCase();

  String get siteName => showSites[site]?.name ?? site;
  String get origin => showSites[site]?.origin ?? '';
  bool get isAnime => type == 'anime' || animeSites.contains(site);
}

/// A title merged across every catalogue site that has it.
class ShowItem {
  const ShowItem({
    required this.title,
    required this.year,
    required this.type,
    required this.poster,
    required this.season,
    required this.sources,
    this.backdrop = '',
    this.seasons = const <int>[],
    this.foldOnly = false,
  });
  final String title;
  final String year;
  final String type;
  final String poster;
  final int season;
  final List<ShowSource> sources;

  /// TMDB backdrop (w780) for TMDB row/hero cards; '' for catalogue
  /// cards. Hero prefers this, then [poster] (old nfHeroSet used
  /// backdrop_path w780, poster_path w500 fallback).
  final String backdrop;

  /// Every season of this work (anime one-card completeness,
  /// Ruposh 2026-12-27): duplicate/site/season cards may remain
  /// in search/browse, but EVERY card for the anime opens the
  /// full all-seasons view. [season] stays the entry/initial
  /// season of this card; [seasons] is the whole work's season
  /// list for the mini selector + 'N Seasons' card label.
  /// Empty = unknown / movie / single-season not yet resolved.
  final List<int> seasons;

  /// API search item whose hit proves no playable episode on
  /// its provider (AniList-id lanes ZokoAnime/MegaPlay and the
  /// movie/series StreamOS lane, 2027-01-02):
  /// mergeApiSearchResults may fold it into an
  /// existing catalogue card only; with no catalogue card it is
  /// dropped, never shown as a standalone poster without a
  /// proven playable source (Ruposh: every poster working).
  final bool foldOnly;

  /// Season detail/mini opens on: the card's own season, else
  /// (season-0 pack/unknown card) the work's first season, so a
  /// pack card never opens season-less with no chip selected.
  int get entrySeason =>
      season > 0 ? season : (seasons.isEmpty ? 0 : seasons.first);

  /// Movie-family card incl. MLBD anime films (type 'anime',
  /// season 0, Movie/Film in the title): no season selector,
  /// the film itself plays. Series seasons stay on series cards.
  bool get isMovieFamily =>
      type == 'movie' ||
      (type == 'anime' &&
          season == 0 &&
          RegExp(r'\b(movie|film)\b').hasMatch(showNorm(title)));

  // DUB badge = what Play Now (the primary source) actually is:
  // an actual dub flag on that source, or proven multiple audio
  // (2+ language codes). Any-source made almost every card DUB
  // because one backup edition was dubbed (problem 39); backup
  // rows still carry their own DUB label in Source.
  bool get dub =>
      sources.isNotEmpty &&
      (sources.first.dub || _multiAudioLangs(sources.first.langs));
  String get primarySite =>
      sources.isEmpty ? '' : sources.first.siteName;
  // Family (movie vs series) + era year, not raw type: an
  // anime title filed 'anime' on MLBD and 'tv' on Anix is ONE
  // card, while a same-title remake/film from another era
  // (King Kong 1933/2005, Taxi Driver 1976/2021) is not.
  String get id =>
      '${showCleanKey(title)}|${type == 'movie' ? 'movie' : 'series'}'
      '|s$season|y$year';
}

/// Proven multiple audio from catalogue language codes only
/// (e.g. 'hi,en'); a single/unknown code proves nothing.
bool _multiAudioLangs(String langs) =>
    langs
        .toLowerCase()
        .split(RegExp(r'[,+/ ]+'))
        .where((c) => c.length == 2)
        .toSet()
        .length >=
    2;

/// Symmetric type-family guard (merge lane root fix): a movie
/// card keeps only movie rows; a tv/anime card keeps only
/// non-movie rows. The old sourcesFor guard was one-way, so a
/// series card absorbed the same-title film (Taxi Driver 1976
/// seated as Series Ep 1). Untyped callers keep everything.
bool showFamilyMatches(String cardType, String sourceType) {
  if (cardType == 'movie') return sourceType == 'movie';
  if (cardType == 'tv' || cardType == 'anime') {
    return sourceType != 'movie';
  }
  return true;
}

/// Row-aware family guard (anime merge): MLBD anime films are
/// type 'anime', season 0, Movie/Film in the title
/// ([showIsMovieRow]) — the type-only guard seated them on a
/// series card and dropped them from the film card. A movie
/// card keeps movie rows only (anime films included); a tv or
/// season-known anime card keeps series rows only; an anime
/// season-0 card is a film only when its title says so, else
/// it is a pack/series card and film rows stay out (the
/// Taxi Driver leak must not return through season 0).
bool showFamilyMatchesRow(String cardType, int cardSeason, ShowSource s,
    {String cardTitle = ''}) {
  if (cardType == 'movie') return showIsMovieRow(s);
  if (cardType == 'tv') return !showIsMovieRow(s);
  if (cardType == 'anime') {
    if (cardSeason == 0 &&
        RegExp(r'\b(movie|film)\b').hasMatch(showNorm(cardTitle))) {
      return showIsMovieRow(s);
    }
    return !showIsMovieRow(s);
  }
  return true;
}

/// Plausible catalogue year, else 0 (undated/junk).
int showYearOf(String year) {
  final v = int.tryParse(year.trim()) ?? 0;
  return (v >= 1900 && v <= DateTime.now().year + 5) ? v : 0;
}

/// Later season of the same series legitimately carries a later
/// year (Wednesday S1 2022 -> S2 2025, Taxi Driver S1 2021 ->
/// S3 2025): a season-continuation row is the same work, not a
/// rival era. Bounded by season distance so a remake's S2 a
/// decade later stays a rival.
bool showSeasonContinuation(
    {required int cardYear, required int cardSeason, required ShowSource s}) {
  final sy = showYearOf(s.year);
  if (cardYear <= 0 || sy == cardYear || s.type == 'movie') return false;
  final fromSeason = cardSeason > 0 ? cardSeason : 1;
  if (sy > cardYear) {
    // Forward: later season, later year (Wednesday S1 -> S2).
    if (s.season <= fromSeason) return false;
    return sy - cardYear <= 3 * (s.season - fromSeason) + 2;
  }
  // Backward (audit 2026-12-27: 71/452 multi-season titles lost
  // early seasons from a late-season card): earlier season,
  // earlier year within the same season-distance bound
  // (Gintama S5 2017 -> S2, Fairy Tail S8 -> S2-7). A remake's
  // early season a decade before the card season stays out:
  // the bound is per season of distance, not open-ended.
  if (s.season < 1 || s.season >= fromSeason) return false;
  return cardYear - sy <= 3 * (fromSeason - s.season) + 2;
}

/// Full identity check for merge-back / auto-next candidates:
/// family must match, and a dated row must be near the card
/// year or a season continuation. Undated rows pass here (they
/// are the card's own shape); sourcesFor applies the stricter
/// rival-era exclusion when re-expanding from the catalogue.
bool showIdentityMatches(
    {required String cardType,
    required String cardYear,
    required int cardSeason,
    required ShowSource s,
    String cardTitle = ''}) {
  if (!showFamilyMatchesRow(cardType, cardSeason, s,
      cardTitle: cardTitle)) {
    return false;
  }
  final y = showYearOf(cardYear);
  final sy = showYearOf(s.year);
  if (y == 0 || sy == 0) return true;
  final tol = (cardType == 'anime' || s.isAnime) ? 3 : 1;
  if ((sy - y).abs() <= tol ||
      showSeasonContinuation(cardYear: y, cardSeason: cardSeason, s: s)) {
    return true;
  }
  // Card year may belong to an EARLIER season than the card
  // season (continue entry saved S5 with the S1 card year, a
  // title card labelled by its first year opening S5): a later
  // row year within season-distance reach is this work's row,
  // not a rival era. Bounded by card season so a remake's
  // same-season row a decade on still stays out.
  if (sy > y &&
      cardSeason > 1 &&
      s.type != 'movie' &&
      sy - y <= tol + 3 * (cardSeason - 1) + 2) {
    return true;
  }
  // Same-season row, card year junk/other-season (MLBD Fairy
  // Tail S8 filed 2026 vs ToonWorld S8 2018; MHA S7 filed
  // 2016 vs S7 2024): bounded by card season so a remake's
  // same-season row a decade on still stays out at S1/S2.
  return s.season == cardSeason &&
      cardSeason > 1 &&
      s.type != 'movie' &&
      (sy - y).abs() <= tol + 3 * cardSeason + 2;
}

/// Season guard for playback candidates: a season-known card
/// (or a season-0 series card, which plays Season 1 by
/// default) must never auto-play another season's row as Ep 1
/// (Wednesday S2 row on an undated card). Season-0 all-season
/// pack rows stay legal; anime keeps its exact-episode gate.
bool showSeasonMatches(int cardSeason, String cardType, ShowSource s) {
  if (cardType == 'movie') return showIsMovieRow(s);
  // Anime season-0 pack rows stay legal on every season, but a
  // season-KNOWN row of another season is that season's page,
  // never this season's Ep 1 (merge-back/auto-next guard).
  if (cardType == 'anime' || s.isAnime) {
    return s.season == 0 || cardSeason <= 0 || s.season == cardSeason;
  }
  final eff = cardSeason > 0 ? cardSeason : 1;
  return s.season == 0 || s.season == eff;
}

/// WWE/wrestling event title (problem 40): catalogue rows type
/// these 'movie', so they landed in movie rows/grids. Title
/// evidence only — a WWE Studios film without an event title
/// is untouched, and search still finds every event.
bool isWrestlingEventTitle(String title) => RegExp(
        r'^\s*wwe\b|\bwrestlemania\b|\bsmackdown\b|'
        r'\bwwe\s+(raw|nxt|main event|superstars)\b|'
        r'\b(royal rumble|survivor series|summer ?slam)\b',
        caseSensitive: false)
    .hasMatch(title);

/// Show AI must NEVER suggest adult (Ruposh 2026-12-23 23:09): the two
/// AIs are separate. Catalogue search does not filter the adult lane,
/// so adult rows leaked into Show AI verified titles/cards.
bool showItemAdult(ShowItem item) =>
    item.sources.any((s) => s.adult) ||
    RegExp(r'\b18\+').hasMatch(item.title) ||
    showAiAdultText(item.title);

/// Adult markers in free text (answer/history/title): JAV codes,
/// adult sites/platforms, explicit adult words. Used to keep Show AI
/// clean even if the model or old history tries to suggest adult.
bool showAiAdultText(String text) => RegExp(
      r'\b[A-Za-z]{2,6}-\d{3,5}\b|\b\d{6}-\d{2,3}\b|'
      r'\bjav\b|porn|uncensored|hentai|xvideos|xnxx|pornhub|'
      r'\bullu\b|\baltt\b|kooku|primeshots|erotic web|'
      r'পর্ন|আনসেন্সরড|হেনতাই',
      caseSensitive: false,
    ).hasMatch(text);

/// One playable / downloadable option resolved from a source.
class StreamOption {
  StreamOption({
    required this.label,
    required this.url,
    this.quality = 0,
    this.server = '',
    this.referer = '',
    this.isDownload = false,
    this.episode = 0,
    this.season = 0,
    this.audio = '',
    this.subs = const <String>[],
  });
  // Mutable: HDPlay4u family collapse strips ' · Reserve' from
  // the proven winner's label in place (status/reserves below
  // are likewise mutated after construction).
  String label;
  final String url;
  final int quality;
  final String server;
  final String referer;
  final bool isDownload;
  final int episode;
  final int season;
  // Evidence-only audio label for THIS stream (API sources:
  // every proven dub language, e.g. 'Hindi + Bangla + Tamil').
  // Empty = derive from source/label as before, never invented.
  final String audio;
  // External subtitle tracks as 'label\turl' (Worker proxy URLs
  // for API sources), threaded to MiniVariant.subs in show.dart.
  final List<String> subs;
  // Probe dot, same language as adult: -1 checking, 0 proven
  // dead, 1 unverified (may play), 2 stream-proven. Green is
  // ONLY set from probeStreamUrl evidence.
  int status = -1;
  // Reserve-host URLs of the same stream family (HDPlay4u
  // rv[] hosts): kept internal, emitted only if this row
  // probes proven-dead, instead of seating 4 duplicate rows
  // the player must fail one by one.
  List<String> reserves = const <String>[];
  // Master+variant playlist answered (seatHighest evidence):
  // quality may be labelled, but green still needs the
  // segment probe — this flag never paints green by itself.
  bool playlistProven = false;
  // Probe attempts so far: a yellow (unknown) row may be
  // re-probed once by the tail, never forced yellow forever.
  int probeAttempts = 0;
  bool get isDirect => isDirectStreamUrl(url);

  /// Playable in the mini/fullscreen player: a watch stream, or a
  /// download row whose URL is itself the direct file (MLBD FSL
  /// CDN, pixeldrain api, mp4/mkv). hasStream/note/auto-next used
  /// !isDownload alone, so an FSL-only MLBD title read "download
  /// pack only" and Play Now auto-nexted away from a file that
  /// would have streamed (screenshot 23:5x).
  // An ad/preview/guide row is never playable, whatever flag it
  // arrived with (MLBD 1DM guide was a direct mp4 and Play Now
  // played it as the movie).
  bool get isPlayable =>
      (!isDownload || isDirect) && !isAdStreamUrl(url);

  /// Not a direct file: an embed/landing page (Vidara/LuluVid/
  /// FileMoon /e/…), an episode/watch page, or an unknown-shape
  /// server URL. It must be resolved to its actual stream first
  /// (resolveLandingOptions: redirect/media-sniff keeps a real file
  /// behind such a URL) — feeding landing HTML to ExoPlayer was the
  /// ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED screenshot (Hope,
  /// Rtally Vidara/LuluVid). Old build-91 cgIsLanding rule, plus
  /// luluvid.com which the old host list missed.
  bool get isLanding => !isDownload && !isDirect;

  /// Ready to hand to the player NOW: playable and not a landing
  /// page. A landing-only outcome (raw catalogue embeds after a
  /// resolve timeout) used to count as hasStream, so auto-next
  /// never tried the next website while Play Now held HTML.
  bool get isReadyStream => isPlayable && !isLanding;
}

/// Duplicate-family identity for one stream: HDPlay4u reserve
/// hosts share the /range/<token> path, MLBD pool hosts share
/// the /(m|hly)/<token> path, re-signed twins share host+path.
/// Host is ignored for the token shapes so reserves collapse
/// to one queue row; quality+label keep real variants apart.
String streamFamilyKey(String site, StreamOption o) {
  final uri = Uri.tryParse(o.url.trim());
  final path = uri?.path.toLowerCase() ?? '';
  final label = o.label.toLowerCase().replaceAll('· reserve', '').trim();
  String token;
  if (RegExp(r'^/range/[a-z0-9_-]{40,}').hasMatch(path)) {
    token = path.split('.').first;
  } else if (RegExp(r'^/(m|hly)/[a-z0-9_-]{40,}$').hasMatch(path)) {
    token = path;
  } else {
    token = '${uri?.host.toLowerCase() ?? ''}$path';
  }
  return '$site|$token|${o.quality}|$label';
}

/// Slow-HLS shapes (MLBD mlbd-hls master, HDPlay4u /range/
/// master): each playlist hop measured 3.6-4.2s live, so
/// probe/seat budgets sized for ordinary CDNs can never
/// prove them. Shared shape test for probe caps + native
/// MIME/landing gates (keep in sync).
bool isSlowHlsShape(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return false;
  final path = uri.path.toLowerCase();
  if (RegExp(r'^/range/[a-z0-9_-]{40,}(\.[a-z0-9]{2,5})?$')
      .hasMatch(path)) {
    return true;
  }
  return RegExp(r'^mlbd-hls(-[a-z0-9]+)?\.[a-z0-9-]+\.workers\.dev$')
          .hasMatch(uri.host.toLowerCase()) &&
      RegExp(r'^/(m|hly)/[a-z0-9_-]{40,}$').hasMatch(path);
}

/// A URL ExoPlayer can open as media: media extension in the PATH
/// (a ".mp4" only in the query of an embed page is not a file),
/// Streamtape get_video, googlevideo videoplayback, or an HLS .txt
/// playlist (old cgIsDirect).
bool isDirectStreamUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty) {
    return false;
  }
  final path = uri.path.toLowerCase();
  if (RegExp(r'\.(m3u8|mp4|mkv|webm|mpd|m4v|mov|ts)$').hasMatch(path)) {
    return true;
  }
  // KVS get_file (FullPorn/HQPorner): /get_file/0/<token>.mp4/ —
  // the trailing slash is required (slash-less = 404 live), so
  // the extension never ends the path and the row read as a
  // landing page instead of the direct file it redirects to.
  if (path.contains('/get_file/') &&
      RegExp(r'\.(mp4|m3u8)/$').hasMatch(path)) {
    return true;
  }
  if (path.endsWith('/get_video') &&
      RegExp(r'(^|\.)streamtape\.[a-z]+$').hasMatch(uri.host.toLowerCase())) {
    return true;
  }
  if (path.contains('/videoplayback')) return true;
  // Google Drive direct download (Kissasian/Dramacool server):
  // the file itself, not a landing page.
  if (uri.host.toLowerCase() == 'drive.usercontent.google.com' &&
      path == '/download') {
    return true;
  }
  if (path.endsWith('.txt') &&
      RegExp(r'hls|playlist|index|stream').hasMatch(path)) {
    return true;
  }
  // JavMost extensionless CDN MP4: (cdn.)mostplayer/
  // dooplayer.com/stream?t=… is the ftyp-proven file itself
  // (adult_fetch seats it only after that proof); both hosts
  // are in _embedHostRe, so without this the seated row read
  // as landing and dropped. Embed pages stay landing.
  final String streamHost = uri.host.toLowerCase();
  if ((streamHost == 'mostplayer.com' ||
          streamHost.endsWith('.mostplayer.com') ||
          streamHost == 'dooplayer.com' ||
          streamHost.endsWith('.dooplayer.com')) &&
      path.contains('/stream')) {
    return true;
  }
  // Extension-less direct files (old build-91 dlIsDirect + MLBD FSL):
  // MovieLinkBD's playable file lives on cdn.fnckcdn.com/d/<id> or
  // fsl-cdn.movielinkbdcdn*.workers.dev/<id> with no media extension.
  // Treating it as a landing page sent the resolver fetching a
  // multi-GB file as HTML and the row stayed "download pack only".
  final host = uri.host.toLowerCase();
  // Sxyprn's decoded file is /cdn8/<token>/.../<file>.vid on
  // sxyprn.com, redirecting to *.trafficdeposit.com/*.vid
  // (live 2026-12-25: 206 video/mp4). .vid was in no direct
  // list, so the row read as a landing/embed page: embed
  // resolve fetched the file as HTML and the bridge/player
  // landing gate could drop the only queue row. Scoped to
  // those hosts so a stray .vid page elsewhere stays landing.
  if (path.endsWith('.vid') &&
      (host == 'sxyprn.com' ||
          host.endsWith('.sxyprn.com') ||
          host == 'trafficdeposit.com' ||
          host.endsWith('.trafficdeposit.com'))) {
    return true;
  }
  // Drivecloud R2 file (MoviBD Watch Online api/r2.php answer):
  // extensionless signed file on the drivecloud host itself.
  // The embed page is /embed/<id> and stays landing; any other
  // drivecloud path returned by that API is the file, and
  // without this the resolved Watch row read as landing and
  // dropped (MoviBD phone FAIL 2026-12-26).
  if (RegExp(r'(^|\.)drivecloud\.[a-z]+$').hasMatch(host) &&
      !path.startsWith('/embed/') &&
      path.length > 1) {
    return true;
  }
  // HDPlay4u proven stream: HLS master playlist at
  // /range/<long token> on rotating .vip/.top hosts (862/862
  // catalogue titles playlist-verified 2026-12-26). The token
  // now carries a disguised extension (.js master, .html 1080
  // variant, .css audio, .jpg subs — live 2026-12-27): the
  // extensionless-only shape dropped every seated row and the
  // site read failed. Scoped to the long-token shape only.
  if (RegExp(r'^/range/[A-Za-z0-9_-]{40,}(\.[a-z0-9]{2,5})?$')
      .hasMatch(path)) {
    return true;
  }
  // MovieLinkBD Watch HLS (live 2026-12-27): extensionless
  // master/variant on mlbd-hls*.edge-*.workers.dev /m|hly/<token>
  // (image/jpeg content-type disguise, #EXTM3U body). Without
  // this the __PD2 master read as landing and only the FSL
  // download file (403 FILE DELETED) ever reached the player.
  if (RegExp(r'^mlbd-hls(-[a-z0-9]+)?\.[a-z0-9-]+\.workers\.dev$')
          .hasMatch(host) &&
      RegExp(r'^/(m|hly)/[A-Za-z0-9_-]{40,}$').hasMatch(path)) {
    return true;
  }
  if ((host == 'cdn.fnckcdn.com' && path.startsWith('/d/')) ||
      (RegExp(r'^fsl-cdn\.movielinkbdcdn\d*\.workers\.dev$')
              .hasMatch(host) &&
          path.length > 1) ||
      (RegExp(r'(^|\.)pixeldrain\.[a-z]+$').hasMatch(host) &&
          path.startsWith('/api/file/')) ||
      RegExp(r'(^|\.)multi2download\.(store|online)$').hasMatch(host) ||
      (host == 'dlinstant.xyz' && path.endsWith('/dl.php')) ||
      (RegExp(r'(^|\.)gdxfiles\.[a-z]+$').hasMatch(host) &&
          path.startsWith('/file/r2/'))) {
    return true;
  }
  return false;
}

final RegExp _embedHostRe = RegExp(
    r'(^|\.)(vidara\.[a-z]+|luluvid\.[a-z]+|firestream\.[a-z]+|lulustream\.[a-z]+|'
    r'filemoon\.[a-z]+|morencius\.com|vidhide[a-z]*\.[a-z]+|'
    r'streamwish\.[a-z]+|cloudwish\.[a-z]+|turbovidhls\.com|'
    r'turbocloud\.[a-z]+|vidmoly\.[a-z]+|abyss\.[a-z]+|strmup\.cc|'
    r'listeamed\.net|mixdrop\.[a-z]+|m1xdrop\.bz|dood[a-z]*\.[a-z]+|'
    r'dooood\.[a-z]+|myvidplay\.com|streamtape\.[a-z]+|voe\.[a-z]+|'
    r'earnvid\.[a-z]+|surrit\.[a-z]+|fc2stream\.tv|mostplayer\.com|'
    r'vidcloudz\.[a-z]+|mycloudz\.cc|savedvids\.com|vide0\.net|'
    r'streamhihi\.com|maxstream\.org|zumivids\.com|javhdz\.today|'
    r'supremejav\.com|evsishere\.xyz|playmogo\.com|ds2play\.[a-z]+|'
    r'f4s[a-z0-9-]*\.[a-z]+|f4jav\.xyz|sexjavhd\.online|'
    r'videplay\.us|streambeast\.upn\.one|javplayers\.com|'
    r'dooplayer\.com|vsembed\.[a-z]+|findjav\.com|javside\.[a-z]+|'
    r'emturbovid\.[a-z]+|emturbovip\.com|playmate\.to|mxdrop\.[a-z]+|'
    r'mixdroop\.[a-z]+|asianembed\.[a-z]+|streamsb\.[a-z]+|'
    r'sbplay\.[a-z]+|goload\.[a-z]+|fembed\.[a-z]+|'
    r'streamlare\.com|upstream\.to|vidoza\.net|waaw\.to|'
    r'megaplay\.buzz|rabbitstream\.net|dokicloud\.one|'
    r'vidcloud\.[a-z]+|javclan\.com|javship\.tv|1anime\.site|'
    r'vidup\.site|vidtube\.site|flixcloud\.[a-z]+|bysewihe\.com|framestream\.[a-z]+|'
    r'embedorigin\.[a-z]+|turbonewvid\.com|hglink\.to|seekstream\.[a-z]+|'
    r'drivecloud\.[a-z]+)$');

/// Landing/embed HTML, not media: a known embed host (Vidara,
/// LuluVid, FileMoon, VidHide, StreamWish, TurboVid, Vidmoly,
/// Abyss, StreamUp, Mixdrop, Dood, Streamtape, VOE…), an
/// /e|embed|player|watch/ page, or an .html/.php page — unless the
/// URL itself is a direct stream (isDirectStreamUrl wins, so a
/// vidara CDN .m3u8 still plays). Keep in sync with the bridge.dart
/// and PlayerActivity.kt landing gates.
bool isLandingEmbedUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty) {
    return false;
  }
  if (isDirectStreamUrl(url)) return false;
  final host = uri.host.toLowerCase();
  if (_embedHostRe.hasMatch(host)) return true;
  final path = uri.path.toLowerCase();
  // Anime episode/watch pages are landing pages, never files: the
  // per-site resolvers below turn them into embed options, and when
  // those fail the hidden-browser fallback must still trigger for
  // them (AnimeSuge/Aniwatch/AnimeDekho/AnimeLok were missing here,
  // so their episode HTML was dropped with no fallback at all).
  if ((host == 'anix.com.co' || host == 'animesuge.cz') &&
      (path.contains('/ep-') || path.startsWith('/watch/') ||
          path.startsWith('/anime/'))) {
    return true;
  }
  if (host == 'aniwatch.co.at' && path.contains('-episode-')) return true;
  if ((host == 'animedekho.tv' || host.endsWith('.animedekho.tv')) &&
      (path.startsWith('/episode/') || path.startsWith('/series/') ||
          path.startsWith('/movie/'))) {
    return true;
  }
  if (host == 'animelok.cc' && path.startsWith('/watch/')) return true;
  if (RegExp(r'/(e|embed|player|watch)/[a-z0-9._~%/-]+$').hasMatch(path) ||
      path.contains('/embed-')) {
    return true;
  }
  return RegExp(r'\.(html?|php|aspx|jsp)$').hasMatch(path);
}

/// Stream probe shared by Show and adult/JAV (adult_fetch
/// probeStream delegates here, so green means the same thing on
/// every surface): 2 = stream-proven, 1 = unknown/slow/gated
/// (yellow, may still play), 0 = proven dead (404/410).
/// Green needs real media evidence, never a bare 200:
///  - HLS: #EXTM3U playlist AND its first variant/segment answers
///    with media bytes (a master playlist pointing at dead
///    segments used to paint green and then never play);
///  - MP4-family: ftyp box; TS: 0x47 sync byte;
///  - a video/* content type whose body is not HTML.
/// Cookie-gated streams probe yellow (Dart has no CookieManager);
/// the native player sends the jar cookie and may still play
/// them — yellow is the honest claim, never a fake green.
/// Total seconds of a finished VOD playlist (#EXT-X-ENDLIST), or
/// null for live/master playlists. A <45 s VOD manifest on a
/// full-video surface is a preview/ad clip: it may stay yellow
/// (a kept western trailer can be that short) but never green.
/// Live windows carry no ENDLIST and are untouched.
double? _hlsVodSeconds(String text) {
  if (!text.contains('#EXT-X-ENDLIST')) return null;
  var total = 0.0;
  var seen = false;
  for (final m in RegExp(r'#EXTINF:([0-9.]+)').allMatches(text)) {
    total += double.tryParse(m.group(1) ?? '') ?? 0;
    seen = true;
  }
  return seen ? total : null;
}

/// Verified probe with a hard overall deadline: green (2)
/// only on playlist+segment / media-magic evidence, yellow
/// (1) unknown/gated/timeout, red (0) proven dead. The old
/// probe had no deadline (3 sequential heads, ~51s worst),
/// so dots sat checking forever. Slow-HLS shapes get a
/// longer deadline (master+variant+segment hops measured
/// 3.6-4.2s each live); callers race first-green and never
/// wait the whole deadline before playing.

// Global concurrency pools (anime crash guard, Ruposh
// 2027-01-01): every lane was individually capped but all
// ran at once on Play — dozens of hidden renders/probes
// hung then crashed the phone. One shared bound each.
class _Pool {
  _Pool(this.max);
  final int max;
  int _running = 0;
  final List<Completer<void>> _waiters = [];
  Future<T> run<T>(Future<T> Function() job) async {
    if (_running >= max) {
      final c = Completer<void>();
      _waiters.add(c);
      await c.future;
    }
    _running++;
    try {
      return await job();
    } finally {
      // Hand the slot straight to the next waiter so a new
      // caller cannot sneak in and exceed the bound.
      if (_waiters.isNotEmpty) {
        _waiters.removeAt(0).complete();
      } else {
        _running--;
      }
    }
  }
}

final _probePool = _Pool(4);
final _landingPool = _Pool(3);

Future<int> probeStreamUrl(String url,
    {String referer = '',
    bool allowPreview = false,
    Map<String, String> headers = const <String, String>{},
    Duration? deadline}) async {
  final cap = deadline ??
      Duration(seconds: isSlowHlsShape(url) ? 14 : 6);
  try {
    return await _probePool
        .run(() => _probeStreamUrlInner(url,
            referer: referer,
            allowPreview: allowPreview,
            headers: headers))
        .timeout(cap, onTimeout: () => 1);
  } catch (_) {
    return 1;
  }
}

Future<int> _probeStreamUrlInner(String url,
    {String referer = '',
    bool allowPreview = false,
    Map<String, String> headers = const <String, String>{}}) async {
  // Probe with the same UA/headers + referer the player will
  // send: a UA/cookie-bound signed stream probed under a
  // different UA painted green and 403'd in the player (and the
  // reverse demoted playable rows to yellow).
  Map<String, String> scoped(String target) {
    final String th = Uri.tryParse(target)?.host.toLowerCase() ?? '';
    final String uh = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    if (th == uh) return headers;
    // Credentials never cross hosts (variant/segment CDN hop).
    return <String, String>{
      for (final MapEntry<String, String> e in headers.entries)
        if (!const <String>{'cookie', 'authorization'}
            .contains(e.key.toLowerCase()))
          e.key: e.value
    };
  }
  if (!url.startsWith('http')) return 1;
  // Ad/preview media is real media and probes green, but it is not
  // the full video: red, so it never paints green or wins Play Now.
  // Shorts pass allowPreview (the short IS the clip).
  if (isAdStreamUrl(url, allowPreview: allowPreview)) return 0;
  // No Range on playlist-shaped URLs: some hosts 403 a ranged
  // playlist fetch although the player (no Range on
  // playlists) plays it; segments keep Range below.
  final playlistShaped = isSlowHlsShape(url) ||
      url.toLowerCase().contains('.m3u8') ||
      url.toLowerCase().contains('.txt');
  final head = await _probeHead(url, referer, 65536,
      headers: headers, range: !playlistShaped);
  if (head == null) return 1; // timeout/transport != dead
  if (head.$1 == 404 || head.$1 == 410) return 0;
  if (head.$1 != 200 && head.$1 != 206) {
    // A host that answers in words (MLBD FSL 403 "FILE
    // DELETED!", live 2026-12-27) is proven dead, not yellow:
    // yellow seated it as Play head and the player spun on a
    // deleted file instead of advancing. Challenge/block
    // bodies carry none of these words and stay yellow.
    final bodyText =
        String.fromCharCodes(head.$3.take(4096)).toLowerCase();
    if (RegExp(r'file deleted|file not found|link expired|'
            r'this file (was|has been) (deleted|removed)|'
            r'download quota|quota for this file|'
            r'file is no longer available|'
            r'expired or has been deleted')
        .hasMatch(bodyText)) {
      return 0;
    }
    return 1;
  }
  // Redirect final landed on an ad/preview file: same red.
  if (isAdStreamUrl(head.$4, allowPreview: allowPreview)) return 0;
  final bytes = head.$3;
  // A direct-extension URL answering HTML (landing/error/JS shell)
  // or a ZIP (PK) is proven not-the-file: red, not yellow. Yellow
  // is only for unknown/gated, never for evidence against.
  if (_htmlOrArchiveBytes(head.$2, bytes) &&
      (isDirectStreamUrl(url) || isDirectStreamUrl(head.$4))) {
    return 0;
  }
  final text = String.fromCharCodes(bytes.take(65536));
  if (text.contains('#EXTM3U')) {
    final vodSec = _hlsVodSeconds(text);
    if (vodSec != null && vodSec < 45) return 1; // preview/ad clip
    // First media line: variant playlist (master) or segment.
    String? media;
    for (final line in text.split('\n')) {
      final t = line.trim();
      if (t.isEmpty || t.startsWith('#')) continue;
      media = t;
      break;
    }
    if (media == null) return 1;
    var target = _absProbe(head.$4, media);
    if (target == null) return 1;
    // Master -> variant playlist -> segment (one extra hop).
    if (text.contains('#EXT-X-STREAM-INF')) {
      // No Range on the variant playlist: the Pordax media proxy
      // (and its upstream) answers a ranged variant fetch 403,
      // so every anikoto HLS row probed yellow although the
      // player (no Range on playlists) plays it. Segments keep
      // Range; playlists are small and capped by [cap] anyway.
      final variant = await _probeHead(target, referer, 65536,
          headers: scoped(target), range: false);
      if (variant == null ||
          (variant.$1 != 200 && variant.$1 != 206)) {
        return 1;
      }
      final vtext = String.fromCharCodes(variant.$3);
      if (!vtext.contains('#EXTM3U')) return 1;
      final vVodSec = _hlsVodSeconds(vtext);
      if (vVodSec != null && vVodSec < 45) return 1; // preview/ad
      if (isAdStreamUrl(variant.$4, allowPreview: allowPreview)) return 0;
      String? seg;
      for (final line in vtext.split('\n')) {
        final t = line.trim();
        if (t.isEmpty || t.startsWith('#')) continue;
        seg = t;
        break;
      }
      if (seg == null) return 1;
      target = _absProbe(variant.$4, seg);
      if (target == null) return 1;
    }
    if (isHardAdStreamUrl(target)) return 0;
    final segHead =
        await _probeHead(target, referer, 2048, headers: scoped(target));
    if (segHead == null) return 1;
    if (segHead.$1 == 404 || segHead.$1 == 410) return 0;
    if (segHead.$1 != 200 && segHead.$1 != 206) return 1;
    if (_htmlOrArchiveBytes(segHead.$2, segHead.$3)) return 0;
    return _mediaEvidence(segHead.$2, segHead.$3) ? 2 : 1;
  }
  return _mediaEvidence(head.$2, bytes) ? 2 : 1;
}

/// HTML page / JS shell / ZIP archive bytes: evidence AGAINST a
/// stream, whatever the URL extension or content type claims.
bool _htmlOrArchiveBytes(String type, List<int> bytes) {
  if (bytes.length > 2 && bytes[0] == 0x50 && bytes[1] == 0x4B) {
    return true; // PK zip
  }
  // Media magic beats a lying content-type: HDPlay4u/MLBD HLS
  // segments ship as text/html / image/jpeg (live 2026-12-27)
  // and the type alone painted proven streams red. Only an
  // actual HTML body is evidence against, below.
  if (bytes.isNotEmpty && bytes.first == 0x47) return false; // TS
  if (bytes.length > 8 &&
      String.fromCharCodes(bytes.sublist(4, 8)) == 'ftyp') {
    return false;
  }
  if (bytes.length > 4 &&
      bytes[0] == 0x1A &&
      bytes[1] == 0x45 &&
      bytes[2] == 0xDF &&
      bytes[3] == 0xA3) {
    return false; // EBML
  }
  final headText =
      String.fromCharCodes(bytes.take(256)).trimLeft().toLowerCase();
  if (headText.startsWith('<')) {
    // A video/* type with an HTML body is a landing page lying.
    // A text/html TYPE with a non-HTML body (disguised HLS
    // playlist/segment) is not evidence against.
    return !headText.contains('#extm3u');
  }
  return false;
}

bool _mediaEvidence(String type, List<int> bytes) {
  if (_htmlOrArchiveBytes(type, bytes)) return false;
  if (bytes.length > 4 &&
      bytes[0] == 0x1A &&
      bytes[1] == 0x45 &&
      bytes[2] == 0xDF &&
      bytes[3] == 0xA3) {
    return true; // EBML (mkv/webm)
  }
  if (bytes.length > 8 &&
      String.fromCharCodes(bytes.sublist(4, 8)) == 'ftyp') {
    return true;
  }
  if (bytes.isNotEmpty && bytes.first == 0x47) return true; // TS sync
  if (bytes.length > 4 &&
      String.fromCharCodes(bytes.take(4)) == 'OggS') {
    return true;
  }
  if (bytes.length > 3 &&
      String.fromCharCodes(bytes.take(3)) == 'FLV') {
    return true;
  }
  if (bytes.length > 12 &&
      String.fromCharCodes(bytes.take(4)) == 'RIFF') {
    return true; // AVI/WAV container
  }
  // A bare video/* content type is NOT evidence: disguised
  // landing/error bodies ship with video types, and green
  // must mean playlist+segment or media magic only. Unknown
  // bytes stay yellow (may still play), never fake green.
  return false;
}

String? _absProbe(String base, String rel) {
  try {
    final u = Uri.parse(base).resolve(rel);
    return ((u.scheme == 'http' || u.scheme == 'https') &&
            u.host.isNotEmpty &&
            !isLoopbackOrMetadataHost(u.host))
        ? '$u'
        : null;
  } catch (_) {
    return null;
  }
}

/// Range GET capped at [cap] bytes with a whole-probe deadline
/// (drip-feed servers kept dots on Checking forever).
/// Returns (status, contentType, bytes, finalUrl) or null on
/// transport fail. finalUrl is post-redirect: relative HLS
/// segment lines resolve against it, not the requested URL.
Future<(int, String, List<int>, String)?> _probeHead(
    String url, String referer, int cap,
    {Map<String, String> headers = const <String, String>{},
    bool range = true}) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 8)
    ..userAgent = _ua;
  try {
    final req = await client
        .getUrl(Uri.parse(url))
        .timeout(const Duration(seconds: 8));
    req.headers.set(HttpHeaders.acceptHeader, '*/*');
    headers.forEach((String k, String v) {
      final String lk = k.toLowerCase();
      if (lk != 'range' && lk != 'referer' && lk != 'host') {
        req.headers.set(k, v);
      }
    });
    if (range) {
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${cap - 1}');
    }
    if (referer.startsWith('http')) {
      req.headers.set(HttpHeaders.refererHeader, referer);
    }
    final res = await req.close().timeout(const Duration(seconds: 8));
    final bytes = <int>[];
    final watch = Stopwatch()..start();
    await for (final chunk in res.timeout(const Duration(seconds: 8))) {
      bytes.addAll(chunk.take(cap - bytes.length));
      if (bytes.length >= cap || watch.elapsed.inSeconds >= 10) break;
    }
    return (
      res.statusCode,
      (res.headers.contentType?.mimeType ?? '').toLowerCase(),
      bytes,
      res.redirects.isEmpty
          ? url
          : '${Uri.parse(url).resolveUri(res.redirects.last.location)}'
    );
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

// ---------------------------------------------------------------------------
// Title normalisation (ports of scNorm / scCleanKey / mlCatClean)
// ---------------------------------------------------------------------------

final RegExp _normKeep = RegExp(r'[^\p{L}\p{N}\p{M}]+', unicode: true);
final RegExp _fullWidth = RegExp(r'[\uFF01-\uFF5E\u3000]');
final RegExp _accentFold = RegExp(
    r'[àáâãäåāăąçćčďđðèéêëēĕėęěğìíîïĩīĭįıłñńòóôõöøōŏőŕřśşšșťţțùúûüũūŭůűųýÿźżžßæœþ]');
const Map<String, String> _accentMap = {
  'à': 'a', 'á': 'a', 'â': 'a', 'ã': 'a', 'ä': 'a', 'å': 'a', 'ā': 'a',
  'ă': 'a', 'ą': 'a', 'ç': 'c', 'ć': 'c', 'č': 'c', 'ď': 'd', 'đ': 'd',
  'ð': 'd', 'è': 'e', 'é': 'e', 'ê': 'e', 'ë': 'e', 'ē': 'e', 'ĕ': 'e',
  'ė': 'e', 'ę': 'e', 'ě': 'e', 'ğ': 'g', 'ì': 'i', 'í': 'i', 'î': 'i',
  'ï': 'i', 'ĩ': 'i', 'ī': 'i', 'ĭ': 'i', 'į': 'i', 'ı': 'i', 'ł': 'l',
  'ñ': 'n', 'ń': 'n', 'ò': 'o', 'ó': 'o', 'ô': 'o', 'õ': 'o', 'ö': 'o',
  'ø': 'o', 'ō': 'o', 'ŏ': 'o', 'ő': 'o', 'ŕ': 'r', 'ř': 'r', 'ś': 's',
  'ş': 's', 'š': 's', 'ș': 's', 'ť': 't', 'ţ': 't', 'ț': 't', 'ù': 'u',
  'ú': 'u', 'û': 'u', 'ü': 'u', 'ũ': 'u', 'ū': 'u', 'ŭ': 'u', 'ů': 'u',
  'ű': 'u', 'ų': 'u', 'ý': 'y', 'ÿ': 'y', 'ź': 'z', 'ż': 'z', 'ž': 'z',
  'ß': 'ss', 'æ': 'ae', 'œ': 'oe', 'þ': 'th',
};

/// Normalised search/key text. Non-Latin titles (Bangla/Japanese/
/// Chinese) used to clean to '' — unsearchable, and every empty-key
/// row risked merging into one wrong card; accented titles split
/// mid-word ("Amélie" -> "am lie", so "amelie" found nothing).
/// Letters/marks/numbers of any script stay, accents and full-width
/// forms fold to plain ASCII (round12 harness: 360 accented titles).
String showNorm(String s) {
  var t = s.toLowerCase();
  if (t.codeUnits.any((c) => c > 127)) {
    t = t
        .replaceAllMapped(_fullWidth, (m) {
          final c = m.group(0)!.codeUnitAt(0);
          return c == 0x3000 ? ' ' : String.fromCharCode(c - 0xFEE0);
        })
        .replaceAllMapped(
            _accentFold, (m) => _accentMap[m.group(0)] ?? m.group(0)!);
  }
  return t.replaceAll(_normKeep, ' ').trim();
}

final RegExp _cleanTail = RegExp(
    r'\s+(19|20)\d{2}$|\s+(hindi|bangla|bengali|english|tamil|telugu|malayalam|kannada|korean|chinese|japanese|thai|turkish|dual audio|multi audio|dubbed|dubb|dub|org|original|download|with english subtitles|english subtitles|full episodes online with english subtitles|full episodes|kissasian|dramacool|watch online|online|hq|4k|2160p|1080p|720p|480p|web dl|bluray|hdrip|complete|completed|ongoing)$');

/// Anime season/title aliases proven from catalogue + MAL/AniList
/// synonyms (2026-12-27 Gintama audit): a season sold under its
/// own name (Enchousen = Gintama Season 3, MAL synonym, AniList/
/// MAL 15417) must key with the main series or Season 3 simply
/// vanishes between Season 2 and 4; same-film alternate titles
/// (The Very Final = The Final, 114129) must key together or
/// search shows the same film twice. Norm title -> (key, season);
/// season 0 = keep the row's own season.
const Map<String, (String, int)> _animeTitleAliases = {
  'gintama enchousen': ('gintama', 3),
  'gintama the final chapter':
      ('gintama movie 2 the final chapter be forever yorozuya', 0),
  'gintama the very final': ('gintama the final', 0),
  'yorinuke gintama': ('gintama yorinuki gintama san on theater 2d', 0),
  'gintama mr ginpachi s zany class': ('gintama 3 z ginpachi sensei', 0),
  // 'Final Season' carries no season number in the title, so
  // only titles proven against the catalogue base seasons are
  // aliased (audit 2026-12-27 §4: 12 keys; MF Ghost / Oshi no
  // Ko / Jade Dynasty final numbering unproven, left apart).
  'attack on titan final season': ('attack on titan', 4),
  'attack on titan the final season': ('attack on titan', 4),
  'attack on titan final season part 1': ('attack on titan', 4),
  'attack on titan final season part 2': ('attack on titan', 4),
  'attack on titan the final season part 3': ('attack on titan', 4),
  'attack on titan final season final chapters':
      ('attack on titan', 4),
  'beastars final season': ('beastars', 3),
  'beastars final season part 2': ('beastars', 3),
  'fruits basket the final': ('fruits basket', 3),
  'fruits basket the final season': ('fruits basket', 3),
  'golden kamuy final season': ('golden kamuy', 5),
  'my hero academia final season': ('my hero academia', 8),
  'magia record puella magi madoka magica side story final season': (
    'magia record puella magi madoka magica side story',
    3
  ),
};

/// Season an alias title really is (0 = not a season alias).
int animeAliasSeason(String title) =>
    _animeTitleAliases[showNorm(title)]?.$2 ?? 0;

final RegExp _seasonTail = RegExp(
    r'\s+(?:\d{1,2}(?:st|nd|rd|th)\s+season|season\s*(?:\d{1,2}|ii|iii|iv|v|vi|vii|viii|ix|x)|s\d{1,2}(?:e\d{1,4}(?:-e?\d{1,4})?)?)$');

/// Named-season sequel suffix (audit 2026-12-27 §4: roman 56
/// keys, bare-number 224 keys beside their base title):
/// 'Overlord II' / 'Bungo Stray Dogs 4' is Season 2/4 of the
/// base work, sold under its own name with meta season 1, so
/// it keyed apart and the season vanished from the base
/// title's selector. Returns (season, baseKey) or null.
/// ANIME-SCOPED by the callers (row parsers / catalogue title
/// resolution): globally stripping would merge film sequels
/// ('Rocky II'). 'Part/Cour 2' is deliberately NOT a rule:
/// it is usually a cour of the same season (Spy x Family
/// Part 2 = S1 cour 2, real S2 exists separately), so seating
/// it as a season collides with the real next season.
(int, String)? animeNamedSeason(String title) {
  final norm = showNorm(title);
  // Real titles whose roman tail is a name, not a season:
  // Lupin III is the character (S1 1971), Duel Masters
  // Victory V is a named follow-up, not Season 5.
  const exceptions = {'lupin iii', 'duel masters victory v'};
  if (exceptions.contains(norm)) return null;
  if (RegExp(r'\b(movie|film)\b').hasMatch(norm)) return null;
  final m = RegExp(r'^(.+?)\s+(ii|iii|iv|v|vi|[2-9])$').firstMatch(norm);
  if (m == null) return null;
  final base = m.group(1)!;
  final tail = m.group(2)!;
  // Guards: a real base title (letters, not a bare number like
  // '86 2'), and the tail must not complete a non-season
  // phrase ('Episode II', 'Part 2' handled above by shape,
  // 'Chapter 2', 'Volume 2', 'Act II').
  if (base.length < 3 || !RegExp(r'[a-z]').hasMatch(base)) return null;
  final lastWord = base.split(' ').last;
  const blocked = {
    'episode', 'part', 'cour', 'chapter', 'volume', 'act',
    'book', 'movie', 'film', 'ova', 'special', 'season',
  };
  if (blocked.contains(lastWord)) return null;
  const roman = {'ii': 2, 'iii': 3, 'iv': 4, 'v': 5, 'vi': 6};
  final season = roman[tail] ?? int.parse(tail);
  // Base key through the normal cleaner (season tails, double
  // letters) so it matches the base title's own key exactly.
  return (season, showCleanKey(base));
}

/// Title -> catalogue key with named-season/alias resolution:
/// 'Overlord II' resolves to the 'overlord' work key. Movie
/// callers must not use this for film sequels; catalogue
/// methods guard by type before resolving.
String showTitleKey(String title) =>
    animeNamedSeason(title)?.$2 ?? showCleanKey(title);

String showCleanKey(String title) {
  final alias = _animeTitleAliases[showNorm(title)];
  if (alias != null) return alias.$1;
  var t = showNorm(title).replaceAllMapped(
      RegExp(r'([aeo])\1+'), (m) => m.group(1)!);
  // Season is a card dimension, not part of the title key (part 19):
  // "X Season 2" / "X S02" must key with "X" so seasonCards() and
  // sourcesFor(season:) see every season. "Part 2" stays distinct.
  // Ordinal/roman seasons too: 740 anime rows are titled
  // "X 2nd Season" and keyed apart from "X" (and from the same
  // season on sites that write "X Season 2").
  t = t.replaceAll(_seasonTail, '').trim();
  var prev = '';
  while (t.isNotEmpty && t != prev) {
    prev = t;
    t = t.replaceAll(_cleanTail, '').replaceAll(_seasonTail, '').trim();
  }
  return t;
}

String cleanMlTitle(String raw) {
  var t = raw
      .replaceAll('&amp;', '&')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&apos;', "'")
      .replaceAll('&nbsp;', ' ');
  t = t.replaceAll(RegExp(r'\s+Alert\s+18\+', caseSensitive: false), '');
  t = t.replaceAll(
      RegExp(
          r'\s*\((?:19|20)\d{2}\)\s*(?:S\d{1,2}\s*)?(?:(?:Hindi|Bangla|Bengali|English|Tamil|Telugu|Malayalam|Kannada|Marathi|Punjabi|Korean|Chinese|Japanese|Thai|Turkish|Indonesian|Vietnamese|Malaysian|Spanish|French|Russian|German|Arabic|Italian|Dual Audio|Multi|N/A|Others)(?:\s+(?:Dubbed|HQ Dubbed|With Subtitle|ORG|Original))?\s*)?(?:Download)?\s*$',
          caseSensitive: false),
      '');
  t = t.replaceAll(
      RegExp(
          r'\s+(?:Hindi|Bangla|Bengali|English|Tamil|Telugu|Malayalam|Korean|Chinese|Japanese|Thai|Turkish)\s+(?:ORG|Dubbed|Dual Audio)\s*$',
          caseSensitive: false),
      '');
  t = t.replaceAll(
      RegExp(r'\s+(?:Full HD|Completed|With English Subtitle|Download)\s*$',
          caseSensitive: false),
      '');
  return t.replaceAll(RegExp(r'\s+'), ' ').trim();
}

final RegExp _badPosterRe = RegExp(
    r'(^|[/.])(imgbox|imgbb)\.com/|thumbnail[-_ ]?(temporarily[-_ ]?)?unavailable|image[-_ ]?not[-_ ]?found|no[-_ ]?(image|poster)|poster[-_ ]?none|default[-_ ]?(poster|image|thumb)|placeholder|placehold|blank\.(gif|png|jpg)|spacer\.(gif|png)|/404\.(png|jpg|webp)|/(null|undefined)([./?#]|$)|img/movielinkbd\.webp|kaidrama-site-image',
    caseSensitive: false);

/// Poster guard (parts 9/25): empty, data:/blob: (Image.network cannot
/// load them and throws), known placeholder art, and non-http(s) junk
/// never reach a card; the card falls back to the next source's poster
/// or a plain placeholder box, never a broken image.
bool badPoster(String url) {
  final u = url.trim();
  if (u.isEmpty) return true;
  final lower = u.toLowerCase();
  if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
    return true;
  }
  // Host-only / hostless / spaced URLs are site roots or junk, not a
  // poster: Image.network fails on them and the card must fall
  // through to the next source instead (TMDB pp '/null' likewise).
  if (u.contains(' ') || u.contains(r'\')) return true;
  final uri = Uri.tryParse(u);
  if (uri == null || uri.host.isEmpty || uri.path.isEmpty || uri.path == '/') {
    return true;
  }
  return _badPosterRe.hasMatch(u);
}

int seasonOfTitle(String title) {
  // SxxExx included: 169 movibd rows are titled "... S01E65" and
  // the bare sN pattern needs a word boundary after the digits, so
  // those rows landed season 0 and merged every season. Ordinal
  // ("X 2nd Season", 740 anime rows whose meta season is 1
  // because the site lists it as its own entry) and roman
  // ("Season II") seasons count too, before any meta fallback.
  final m = RegExp(
          r'\bs(\d{1,2})e\d{1,4}\b|\b(\d{1,2})(?:st|nd|rd|th)\s+season\b|\bseason\s*(\d{1,2})\b|\bseason\s+(ii|iii|iv|v|vi|vii|viii|ix|x)\b|\bs(\d{1,2})\b',
          caseSensitive: false)
      .firstMatch(title);
  if (m == null) return 0;
  const roman = {
    'ii': 2, 'iii': 3, 'iv': 4, 'v': 5, 'vi': 6, 'vii': 7,
    'viii': 8, 'ix': 9, 'x': 10,
  };
  final g = m.group(1) ?? m.group(2) ?? m.group(3) ?? m.group(5);
  if (g != null) return int.tryParse(g) ?? 0;
  return roman[m.group(4)?.toLowerCase()] ?? 0;
}

/// Card family of a row: movie vs series. Raw type splits one
/// anime title into duplicate cards (MLBD files it 'anime',
/// Anix/AnimeSuge 'tv', AnimeDekho a season-0 pack), while a
/// same-title film must never merge into the series card
/// (Taxi Driver lesson). MLBD anime films carry no season and
/// say Movie/Film in the title; MLBD anime packs stay series.
bool showIsMovieRow(ShowSource s) =>
    s.type == 'movie' ||
    (s.type == 'anime' &&
        s.season == 0 &&
        RegExp(r'\b(movie|film)\b').hasMatch(s.normTitle));

String showGroupKey(ShowSource s, {int? season}) =>
    '${s.key}|${showIsMovieRow(s) ? 'movie' : 'series'}'
    '|${season ?? s.season}';

// ---------------------------------------------------------------------------
// B85 + gzip catalogue decoding (port of mlCatB85 in old index.html)
// ---------------------------------------------------------------------------

const String _b85Alphabet =
    r'0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!#$%&()*+-;<=>?@^_`{|}~';

Uint8List b85Decode(String s) {
  final table = List<int>.filled(128, 84);
  for (var i = 0; i < _b85Alphabet.length; i++) {
    table[_b85Alphabet.codeUnitAt(i)] = i;
  }
  final out = BytesBuilder(copy: false);
  for (var i = 0; i < s.length; i += 5) {
    final r = (s.length - i) < 5 ? s.length - i : 5;
    var v = 0;
    for (var a = 0; a < 5; a++) {
      v = 85 * v + (a < r ? table[s.codeUnitAt(i + a) & 127] : 84);
    }
    // Same bytes as JS (s>>>24)&255 etc: Dart &255 after shift keeps the
    // same low byte of each 32-bit lane.
    if (r > 1) out.addByte((v >> 24) & 255);
    if (r > 2) out.addByte((v >> 16) & 255);
    if (r > 3) out.addByte((v >> 8) & 255);
    if (r > 4) out.addByte(v & 255);
  }
  return out.takeBytes();
}

/// Extracts window.NAME="..." (B85 alphabet has no quote/backslash, so the
/// first '";' ends it; catalogue files carry extra vars after it).
String? extractB85Var(String js, String name) {
  final marker = 'window.$name="';
  final start = js.indexOf(marker);
  if (start < 0) return null;
  final from = start + marker.length;
  final end = js.indexOf('";', from);
  if (end < 0) return null;
  return js.substring(from, end);
}

dynamic decodeCatalogueJson(String js, String varName) {
  final b85 = extractB85Var(js, varName);
  if (b85 == null) throw FormatException('$varName missing');
  return jsonDecode(utf8.decode(gzip.decode(b85Decode(b85))));
}

// ---------------------------------------------------------------------------
// Row parsing. Runs in an isolate via compute(); returns plain lists:
// [site,title,year,type,hasVideo,pageUrl,poster,dub,season,spec,meta,langs]
// ---------------------------------------------------------------------------

String _s(dynamic v) => v == null ? '' : '$v';
int _i(dynamic v) => v is num ? v.toInt() : int.tryParse(_s(v)) ?? 0;

/// A Map/List title stringified to "{...}"/"[...]" junk that then
/// showed as a card; only real text (or a bare number title) counts.
String _titleOf(dynamic v) =>
    v is String ? v : (v is num ? '$v' : '');

/// Catalogue year, sanitised: 0 / null / "2021.0" / "2021-05-01" /
/// junk 2099 must not reach the card or the ±1 year filter (a "0"
/// year made sourcesFor keep only unknown-year rows). Upcoming
/// years a few years out stay; far-future junk blanks.
String _yearOf(dynamic v) {
  final m = RegExp(r'\b(19|20)\d{2}\b').firstMatch(_s(v));
  if (m == null) return '';
  final y = int.parse(m.group(0)!);
  return y <= DateTime.now().year + 5 ? '$y' : '';
}

int _seasonOf(int v) => (v < 0 || v > 99) ? 0 : v;

/// Page path -> absolute URL. A bare "movie/x" path used to glue
/// straight onto the origin ("https://site.cxmovie/x", dead host);
/// an empty path stays empty instead of the site homepage, which
/// deduped distinct titles into one homepage source.
String _pageUrl(String origin, dynamic raw) {
  final path = _s(raw).trim();
  if (path.isEmpty) return '';
  final lower = path.toLowerCase();
  if (lower.startsWith('http://') || lower.startsWith('https://')) {
    return Uri.encodeFull(path);
  }
  if (path.startsWith('//')) return Uri.encodeFull('https:$path');
  return Uri.encodeFull(
      path.startsWith('/') ? '$origin$path' : '$origin/$path');
}

String _posterFor(String site, String raw) {
  var p = raw.trim().replaceAll('&amp;', '&');
  if (p.isEmpty) return '';
  if (p.startsWith('//')) p = 'https:$p';
  final lower = p.toLowerCase();
  final isHttp = lower.startsWith('http://') || lower.startsWith('https://');
  if (site == 'movielinkbd' && !isHttp) {
    p = 'https://img.movielinkapp.com/poster_$p';
  } else if (p.startsWith('cd:')) {
    p = 'https://cinedoze.me/wp-content/uploads/${p.substring(3)}';
  } else if (!isHttp) {
    if (site == 'rtally' && !p.startsWith('/')) {
      // Rtally bare filename on its Sanity CDN (old ncPoster); this is
      // the only bare-filename form in the real catalogues (11,571
      // rows, all rtally — harness-counted).
      p = 'https://cdn.sanity.io/images/o38ds5mw/rtally/$p?w=342&h=513&fit=crop';
    } else {
      // Any other relative poster belongs to its own site, never to
      // Rtally's CDN (a KatDrama relative path would 404 there).
      final origin = showSites[site]?.origin ?? '';
      if (origin.isEmpty) return '';
      p = p.startsWith('/') ? '$origin$p' : '$origin/$p';
    }
  }
  p = Uri.encodeFull(p);
  return badPoster(p) ? '' : p;
}

bool _dubFrom(String title, String meta, dynamic flag, [String spec = '']) {
  if (_i(flag) == 1) return true;
  // AnimeLok proven multi-audio rows (465) carry the proof only
  // in spec/meta ("a=hi+ja", "a~Multi-1") with dub flag 0 and no
  // langs, so the DUB badge never showed for a real Hindi dub.
  if (meta.contains('a~Multi')) return true;
  final audio = RegExp(r'a=([a-z]{2}(?:\+[a-z]{2})+)').firstMatch(spec);
  if (audio != null && audio.group(1)!.contains('+')) return true;
  final metaHead = meta.split('|').first;
  // "Hindi Dub + Japanese (verified)" is dub proof even when a
  // collection run lost the flag; plain "English Sub" is not.
  if (RegExp(r'\bdub\b', caseSensitive: false).hasMatch(metaHead)) {
    return true;
  }
  final hay = '$title $metaHead';
  return RegExp(r'\b(dubbed|dual[- ]?audio|multi[- ]?audio|dual-aud)\b',
          caseSensitive: false)
      .hasMatch(hay);
}

/// mlcat.js: columnar JSON, 10 columns x 19695 rows (decoded + counted).
List<List<Object?>> parseMlcat(String js) =>
    parseMlcatData(decodeCatalogueJson(js, 'MLCAT_B85'));

/// Columnar MLCAT data (legacy asset decode or server shard
/// {"cols": [...]} / bare column list) -> catalogue rows.
List<List<Object?>> parseMlcatData(dynamic rawData) {
  final data = rawData is Map ? rawData['cols'] : rawData;
  if (data is! List || data.isEmpty || data.first is! List) return [];
  // A non-List column (malformed asset) used to throw on cast and
  // kill the whole catalogue load; it now reads as empty cells.
  final cols = [for (final c in data) c is List ? c : const <dynamic>[]];
  final n = cols.first.length;
  dynamic at(int c, int r) => c < cols.length && r < cols[c].length
      ? cols[c][r]
      : null;
  final out = <List<Object?>>[];
  for (var r = 0; r < n; r++) {
    final rawTitle = _titleOf(at(0, r));
    // 18+ rows stay in the gated adult lane (col 12), never Show grid,
    // instead of being dropped from the catalogue entirely.
    final adultRow = RegExp(r'\b18\+').hasMatch(rawTitle);
    final title = cleanMlTitle(rawTitle);
    if (title.isEmpty) continue;
    final ty = _s(at(2, r)).trim().toLowerCase();
    var season = _seasonOf(_i(at(3, r)));
    final aliasSeason = animeAliasSeason(title);
    if (aliasSeason > 0) season = aliasSeason;
    // Named-season anime sequel ('Overlord II' filed season 1):
    // seat as its real season under the base key. Anime rows
    // only — a film sequel ('Rocky II') keeps its own key.
    final named =
        ty == 'anime' && aliasSeason == 0 ? animeNamedSeason(title) : null;
    if (named != null && season <= 1) season = named.$1;
    out.add([
      'movielinkbd',
      title,
      _yearOf(at(1, r)),
      // MLBD 'drama' with no season is a film filed under Drama
      // (413 rows: Evil Hunter, The Handmaiden...); drama with a
      // season is a series. Typing the films 'tv' showed Series
      // + Ep 1 + a fake episode selector (phone 2026-12-26).
      ty == 'anime'
          ? 'anime'
          : ((ty == 'movie' || ty == 'drama') && season == 0
              ? 'movie'
              : 'tv'),
      _i(at(7, r)),
      _pageUrl(showSites['movielinkbd']!.origin, at(6, r)),
      _posterFor('movielinkbd', _s(at(5, r))),
      _dubFrom(rawTitle, '', at(4, r)) ? 1 : 0,
      season,
      '',
      '',
      _s(at(9, r)),
      adultRow ? 1 : 0, // adult flag (col 12)
      // Cols 13/14: norm/key here in the isolate, not 87k regex
      // runs on the UI thread in _sourceFromRow after load.
      showNorm(title),
      named?.$2 ?? showCleanKey(title),
    ]);
  }
  return out;
}

/// sitecat/newcat/newcat2: {"rows":[[site,title,year,type,hasVideo,path,
/// poster,dub,spec?,meta?], ...]}. Adult-flagged rows (meta col 7 == '1'
/// for newcat sites) are kept ONLY in the gated adult lane (col 12 = 1,
/// e.g. Ullu titles for part 27); ShowCatalogue separates them so they
/// never reach Show search/browse.
List<List<Object?>> parseSiteCat(List<String> args) =>
    parseSiteCatData(decodeCatalogueJson(args[0], args[1]));

/// Decoded sitecat/newcat/newcat2/hdcat data (legacy asset or
/// server shard {"rows": [...]}) -> catalogue rows. Same row
/// rules either way: Show Source stays catalogue-only.
List<List<Object?>> parseSiteCatData(dynamic data) {
  final rows = (data is Map ? data['rows'] : data);
  if (rows is! List) return [];
  final out = <List<Object?>>[];
  for (final row in rows) {
    if (row is! List || row.length < 8) continue;
    final site = _s(row[0]).trim().toLowerCase();
    if (!showSites.containsKey(site)) continue;
    var title = _titleOf(row[1])
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll(
            RegExp(
                r'\s+Full Episodes Online with English Subtitles - KissAsian$|\s+English Subtitles$|\s*\|\s*Full Episodes$|\s*[–-]\s*KatDrama$',
                caseSensitive: false),
            '')
        .trim();
    if (title.isEmpty) continue;
    // Junk collection rows whose "title" is the site name itself
    // (122 AnimeLok rows, no poster, no video proof) merged into one
    // 98-source fake card in search (round11 harness). No other site
    // has such rows; a real title equal to its site with video proof
    // would still be kept.
    if (showNorm(title) == site && _i(row[4]) != 1) continue;
    final meta = row.length > 9 ? _s(row[9]) : '';
    final metaParts = meta.split('|');
    // newcat meta: lang|genres|rating|dur|s1|s2|eps|adult|langs|srv|sub
    // Adult-platform tags force the gated lane even when the adult
    // flag is 0 (real catalogue: 1 ALT Balaji row, Dhimaner Dinkaal,
    // was leaking into ungated Show search; Ullu 124/124 flagged).
    final normMeta = ' ${showNorm(meta)} ';
    final adultFlag = (metaParts.length > 7 && metaParts[7] == '1') ||
        normMeta.contains(' ullu ') ||
        normMeta.contains(' altt ') ||
        normMeta.contains(' prime shots ') ||
        normMeta.contains(' alt balaji ') ||
        normMeta.contains(' primeshots ') ||
        normMeta.contains(' kooku ') ||
        RegExp(r'\b18\+').hasMatch(title);
    var season = seasonOfTitle(title);
    final aliasSeason = animeAliasSeason(title);
    if (aliasSeason > 0) season = aliasSeason;
    if (season == 0 && metaParts.length > 4) {
      season = _seasonOf(int.tryParse(metaParts[4]) ?? 0);
    }
    // Kaidrama meta is country|lang|genres|eps|status|season: its
    // season lives in meta[5], not meta[4] (status text).
    if (site == 'kaidrama' && season == 0 && metaParts.length > 5) {
      season = _seasonOf(int.tryParse(metaParts[5]) ?? 0);
    }
    // Multi-season pack rows (meta[4]=first season, meta[5]=last,
    // 233 animedekho + 189 rtally rows, e.g. "Season 1-4"): the
    // source holds every season in the range, so it is an
    // all-season (0) source. Seating it as Season 1 dropped it
    // from the Season 2+ cards' Source lists entirely.
    var isPack = false;
    if (metaParts.length > 5) {
      final from = int.tryParse(metaParts[4]) ?? 0;
      final to = int.tryParse(metaParts[5]) ?? 0;
      if (from > 0 && to > from) {
        season = 0;
        isPack = true;
      }
    }
    if (site == 'katdrama' && metaParts.length > 2) {
      // meta[2] 0/junk means "unknown", not Season 0: it must not
      // erase a real title season ("X Season 2" card became s0 and
      // merged with Season 1 sources).
      final katSeason = int.tryParse(metaParts[2]) ?? 0;
      if (katSeason >= 1 && katSeason <= 99) season = katSeason;
    }
    final origin = showSites[site]!.origin;
    // Type kept as collected (anime rows used to flatten to tv);
    // unknown/empty type (346 real rows) falls back by season/site.
    final rawType = _s(row[3]).trim().toLowerCase();
    var type = rawType == 'movie'
        ? 'movie'
        : rawType == 'anime' || animeSites.contains(site)
            ? (rawType == 'tv' || rawType == 'series' ? 'tv' : 'anime')
            : 'tv';
    // AnimeLok rows are keyed by AniList id in the page path;
    // a few Gintama rows carry the OTHER numbering scheme's
    // season (97889 = 2017 12-ep = Season 5 here, not 4;
    // 101925 = Silver Soul second half, not Season 4) or a
    // bare series title for the 2010 film (7472, 95 min), and
    // slug titles glue the season on (gintama3 = 15417
    // Enchousen/Season 3, gintama4 = 20996/Season 4). Correct
    // identity here so every site merges into one season card;
    // display titles of the other sites are untouched.
    if (site == 'animelok') {
      final idm = RegExp(r'/anime/(\d+)').firstMatch(_s(row[5]));
      switch (idm?.group(1)) {
        case '15417':
          title = 'Gintama Season 3';
          season = 3;
        case '20996':
          title = 'Gintama Season 4';
          season = 4;
        case '97889':
          title = 'Gintama Season 5';
          season = 5;
        case '101925':
          title = 'Gintama.: Silver Soul Arc - Second Half War';
          season = 1;
        case '7472':
          title = 'Gintama: The Movie 1 - Crimson Sakura Chapter';
          type = 'movie';
          season = 0;
        default:
          // Lowercase slug + glued season, no year/genre meta:
          // ajin2, jewelpet2..7, major2..4. Titlecase real
          // titles (Sacred7, DNA2, Tsugumomo2) never match.
          final glued = RegExp(r'^([a-z]{2,})(\d{1,2})$').firstMatch(title);
          if (glued != null &&
              type != 'movie' &&
              _yearOf(row[2]).isEmpty &&
              (metaParts.length < 2 || metaParts[1].isEmpty)) {
            season = int.parse(glued.group(2)!);
            title = '${glued.group(1)} Season $season';
          }
      }
    }
    // Named-season anime sequel ('Overlord II' / 'Bungo Stray
    // Dogs 4', meta season 1): real season + base key, so the
    // base title's selector lists it. Anime series rows only;
    // a multi-season pack keeps season 0 (all-season source)
    // under the base key.
    final named = type != 'movie' &&
            aliasSeason == 0 &&
            (animeSites.contains(site) || rawType == 'anime')
        ? animeNamedSeason(title)
        : null;
    if (named != null && !isPack && season <= 1) season = named.$1;
    out.add([
      site,
      title,
      _yearOf(row[2]),
      type,
      _i(row[4]),
      _pageUrl(origin, row[5]),
      _posterFor(site, _s(row[6])),
      _dubFrom(title, meta, row[7], row.length > 8 ? _s(row[8]) : '') ? 1 : 0,
      season,
      row.length > 8 ? _s(row[8]) : '',
      meta,
      metaParts.length > 8 ? metaParts[8] : '',
      adultFlag ? 1 : 0,
      showNorm(title), // col 13, see parseMlcat
      named?.$2 ?? showCleanKey(title), // col 14
    ]);
  }
  return out;
}

ShowSource _sourceFromRow(List<Object?> r) => ShowSource(
      site: _s(r[0]),
      title: _s(r[1]),
      year: _s(r[2]),
      type: _s(r[3]),
      hasVideo: _i(r[4]) == 1,
      pageUrl: _s(r[5]),
      poster: _s(r[6]),
      dub: _i(r[7]) == 1,
      season: _i(r[8]),
      spec: _s(r[9]),
      meta: _s(r[10]),
      langs: _s(r[11]),
      adult: r.length > 12 && _i(r[12]) == 1,
      normTitle: r.length > 13 ? _s(r[13]) : null,
      key: r.length > 14 ? _s(r[14]) : null,
    );

/// Deepto Play titles from old build-91 OTT_CAT (121 rows:
/// [title, own poster, m|s, year, overview, deeptoplay path]).
/// No Deepto rows exist in mlcat/sitecat/newcat/newcat2, so this list is
/// the only Deepto catalogue; posters stay Deepto's own (parts 14/25).
const List<List<String>> _deeptoRows = [
  ["Ananta Bhalobasha","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/08/16/posters_62e34929bef175d12dd7764624d6e6bb_goplay_ononto_valobasha_2jpg.jpeg","s","2026","","/series/ananta-bhalobasha"],
  ["Bokulpur Season 3","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/09/23/posters_b8df4e4038741acac584a5b31d33ed11_goplay_bokulpur_3_2_clean_newjpg.jpeg","s","2026","","/series/bokulpur"],
  ["Dukkhotake Dilam Chuti","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/08/30/posters_8d6165767c3861bc4760ac5fb4674002_goplay_duukho_ta_ke_dilam_chuti_2jpg.jpeg","s","2026","",""],
  ["Achena Atithi","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/07/30/posters_1e450bbd4e4a0c796e3b715fbc30c4ad_goplay_achena_atithi_2jpg_1.jpeg","s","2026","",""],
  ["Shoubhagger Chotto Tara","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/06/29/posters_6bb520c13755eb02f7bad1db94692b86_goplay_shouvagger_chotto_tara_2jpg.jpeg","s","2026","",""],
  ["Sultan Suleiman","https://jcwsw2vt33.gpcdn.net/uploads/images/2022/12/06/posters_8a1ec69ecb53bedc08c8fdd34b50d8a5_goplay_sultan_suleiman_2.png","s","2022","",""],
  ["Gopon Shomrat","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/05/23/posters_14a86ec91450bd473b4c3887644aef99_goplay_gopon_shomrat_2jpg.jpeg","s","2026","",""],
  ["Choddobeshi Bhalobasa","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/04/13/posters_3f34409e25589ff96fdc6062f88fcfa6_goplay_choddobeshi_valobasha_2jpg.jpeg","s","2026","",""],
  ["Ashamapto Shomporko","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/03/19/posters_44a097ffc615dcb0a1b5b83b725361ee_goplay_oshomapto_shomporko_2jpg.jpeg","s","2026","",""],
  ["Rajprashader Lu Zhen","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/11/24/posters_79493f013e1f311a768b9cd6d8906b13_goplay_rajprashader_lu_zhen_vod_2.jpg","s","2025","","/series/rajprashader-lu-zhen"],
  ["Parampara","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/01/04/posters_5bc0b98eedd4c1b9c9525eaf038cb6b4_goplay_porompora_common_thumb_vod_2.jpg","s","2025","","/series/parampara"],
  ["Khusbu","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/09/15/posters_667e0f3093b91a78bd8fb8ea6aa6be98_goplay_khushbu_vod_2_ep_1c.jpg","s","2025","","/series/khusbu"],
  ["Rupnagar","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/09/07/posters_7a2ad4fb9899c91d7cfdf6757f6b7351_goplay_rupnogor_common_thumbnail_vod_2.jpg","s","2025","","/series/rupnagar"],
  ["Amor Prem","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/03/01/posters_63e06223cb94c1428cc5fa7e964dc137_goplay_omor_prem_vod_2.jpg","m","2025","","/films/amor-prem"],
  ["Good Doctor","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/12/31/posters_1a3492f5b6bf431af89f218db6a9e256_goplay_good_doctor_2.jpg","s","2024","","/series/good-doctor"],
  ["Tumi Acho Sobkhane","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/03/19/posters_04807badc821793129badd0dfca36285_goplay_tumi_acho_shobkhane_2.jpg","s","2024","","/series/tumi-acho-sobkhane"],
  ["Gaibo Tomar Jonno","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/06/16/posters_0670f54dc8547307fb3e7518be41f668_goplay_gaibo_tomar_jonno_vod_2_1.jpg","s","2024","","/series/gaibo-tomar-jonno"],
  ["Bhalobasha Firey Elo","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/07/01/posters_e73203a550ab79203431e0607703993f_goplay_valobasha_fire_elo_new_vod_2.jpg","s","2024","","/series/bhalobasha-firey-elo"],
  ["Bhalobashi Tomai","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/03/01/posters_ccf45c39f92a20f07fa4ec8f230e52ef_goplay_valobashi_tomay_vod_2.jpg","m","2025","",""],
  ["Ai Ghor Ai Songsar","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/06/02/posters_e109f34dbe76a808f65d2b637e650351_goplay_ei_ghor_ei_shongshar_vod_2.jpg","m","2025","","/films/ai-ghor-ai-songsar"],
  ["Kothin Protisodh","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/12/14/posters_127ac304ae26893719b264dd69950fe9_goplay_kothin_protishodh_vod_2.jpg","m","2024","",""],
  ["Talash","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/12/11/posters_500366bb7f7c89a186a333600226035a_goplay_talash_2.jpg","m","2024","","/films/talash"],
  ["Raat Jaga Phool","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/04/10/posters_e9caa46b2d9babbafb619abebffd0c26_goplay_raat_jaga_ful_2.jpg","m","2024","","/films/raat-jaga-phool"],
  ["Mukhosh","https://jcwsw2vt33.gpcdn.net/uploads/images/2023/12/13/posters_c12df628a381fba7c798143209e432b4_goplay_mukhosh_vod_2.jpg","m","2023","","/films/mukhosh"],
  ["Jersey Number 16","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/02/13/posters_fdcb069f6300124328bb2ea2a0d44bf5_goplay_jersey_no_16_2.png","m","2025","",""],
  ["Bhaia","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/05/10/posters_e304ba1254a82d8abecc0e166a4ee982_goplay_bhaiya_vod_2.jpg","m","2025","","/films/bhaia"],
  ["Hrid Majhare","https://jcwsw2vt33.gpcdn.net/uploads/images/2023/12/31/posters_57065593d17de70e70acf8e71f082c17_goplay_hridmajhare_vod_2_1.jpg","s","2023","","/series/hrid-majhare"],
  ["Maya","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/04/13/posters_81cd75cf2ec00cd48bb42d31ff50f763_goplay_maya_2.jpg","m","","","/films/maya"],
  ["Amar Bhai","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/03/01/posters_c613697d81612b8e2742c382a165bab0_goplay_amar_bhai_vod_2.jpg","m","","","/films/amar-bhai"],
  ["Taandob","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/08/13/posters_5357101352723e0a50514035c40dd4e8_goplay_tandon_main_thumbnail_2.png","m","","","/films/taandob"],
  ["Mastaner Upor Mastan","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/05/10/posters_c3e18e49406528ce2209e4ad643468e4_goplay_mastaner_upor_mastan_vod_2.jpg","m","","","/films/mastaner-upor-mastan"],
  ["Meghna Konnya","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/09/21/posters_3673afe606c44670cd6cf41511f409d0_goplay_meghna_konna_movie_vod_2.jpg","m","","",""],
  ["Bokader Kando","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/03/01/posters_b126ae4fac04f74cb264c7fa301f08d4_goplay_bokader_kando_vod_2jpg.jpeg","m","2025","","/films/bokader-kando"],
  ["Bokulpur","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/09/23/posters_b8df4e4038741acac584a5b31d33ed11_goplay_bokulpur_3_2_clean_newjpg.jpeg","s","2022","",""],
  ["Abotar","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/06/17/posters_d0211428f3a161d3155f8813d8056727_goplay_abotar_vod_2.jpg","s","2024","",""],
  ["Money Machine","https://jcwsw2vt33.gpcdn.net/uploads/images/2023/06/08/posters_2b5c1916f10bf626fa1e883908a6bfa4_goplay_money_machine_2.jpg","s","2022","",""],
  ["\u0986\u09b0\u09cd\u099c\u09c7\u09a8\u09cd\u099f\u09bf\u09a8\u09be- \u09b0\u09cb\u09a1\u09c7\u09a8\u09cd\u099f \u09ac\u09a8\u09be\u09ae \u09a7\u09a8\u09c0 \u09ae\u09be\u09a8\u09c1\u09b7 | DW Documentary","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/10/27/posters_1924652aff82f24948c9631b399c62fb_goplay_9.png","m","","","/documentary/arjentina-rodent-bnam-dhnee-manush-dw-documentary"],
  ["Biporjoykor and Birol Pongopal | DW Documentary","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/09/04/posters_875b325de111d943b0b24d51fb7d4e46_goplay_dw_template_vod_2_biprzykr_ebng_birl_pngopal.jpg","m","","","/documentary/biporjoykor-and-birol-pongopal-dw-documentary"],
  ["Cameroon e Jibon Jibika Chorom Jhukite | DW Documentary","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/09/04/posters_3072ef1af5ecb5e73c8fc9b41cd0f33f_goplay_dw_template_vod_2_kzamerune_jeebn_jeebika_crm_jhunnkite.jpg","m","","","/documentary/cameroon-e-jibon-jibika-chorom-jhukite-dw-documentary"],
  ["Chinar Notun Jatra | Episode 1","https://jcwsw2vt33.gpcdn.net/uploads/images/2023/10/08/posters_868d7941b4fcddee01db4e4d1788ca48_goplay_ceener_ntun_zatra_vod_2_prw_1.jpg","m","","","/documentary/chinar-notun-jatra-episode-1"],
  ["Chinar Notun Jatra | Episode 2","https://jcwsw2vt33.gpcdn.net/uploads/images/2023/10/10/posters_6e7a9533379c81bd91e1386722fa52f1_goplay_ceener_ntun_zatra_vod_2_prw_2.jpg","m","","","/documentary/chinar-notun-jatra-episode-2"],
  ["Chinar Notun Jatra | Episode 3","https://jcwsw2vt33.gpcdn.net/uploads/images/2023/10/10/posters_e8194d3d8a43783ec5b1e9838e89cfca_goplay_ceener_ntun_zatra_vod_2_prw_3.jpg","m","","","/documentary/chinar-notun-jatra-episode-3"],
  ["Chinar Notun Jatra | Episode 4","https://jcwsw2vt33.gpcdn.net/uploads/images/2023/10/10/posters_3dbdc67abaa322d7ac2b9795ee2470ea_goplay_ceener_ntun_zatra_prw_04_vod_2.jpg","m","","","/documentary/chinar-notun-jatra-episode-4"],
  ["Chinar Notun Jatra | Episode 5","https://jcwsw2vt33.gpcdn.net/uploads/images/2023/10/12/posters_ff1c2d24afcb6b66ec5da60493822634_goplay_ceener_ntun_zatra_prw_05_vod_2.jpg","m","","","/documentary/chinar-notun-jatra-episode-5"],
  ["Chinar Notun Jatra | Episode 6","https://jcwsw2vt33.gpcdn.net/uploads/images/2023/12/11/posters_03a1f4988b12e527db4bd4eb9deb5119_goplay_ceener_ntun_zatra_episode_6_vod_2_1.jpg","m","","","/documentary/chinar-notun-jatra-episode-6"],
  ["Chinar Notun Jatra | Episode 7","https://jcwsw2vt33.gpcdn.net/uploads/images/2023/12/11/posters_347bf74609346241b1980c4fc87c2267_goplay_ceener_ntun_zatra_episode_7_1.jpg","m","","","/documentary/chinar-notun-jatra-episode-7"],
  ["Chingri Utpadon Ebar AI Niyontrito Shoyonkriyo Poddhoti | DW Documentary","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/09/04/posters_784bcc1fa641104ae00402e768605c5a_goplay_dw_template_vod_2_cingri_uttpadne_ebar_eai_niyntrit_swyngkriy_pddhti.jpg","m","","","/documentary/chingri-utpadon-ebar-ai-niyontrito-shoyonkriyo-poddhoti-dw-documentary"],
  ["Deepfake Video Shonakto Kora Aro Kothin Hocche | DW Documentary","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/09/02/posters_6e6fbd53e2e18d78025bc9a3856c0152_goplay_dw_template_vod_2_dipfek_vidioo_snakt_kra_aroo_kthin_hcche.jpg","m","","","/documentary/deepfake-video-shonakto-kora-aro-kothin-hocche-dw-documentary"],
  ["Hong Kong e Rajnoitik Bondira Kormojibone Chorom Badhar Mukhe | DW Documentary","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/09/04/posters_8747411bd31e5ddcdbeafe3257a216af_goplay_dw_template_vod_2_hngkngye_rajnoitik_bndeera_krmjeebne_crm_badhar_mukhe.jpg","m","","","/documentary/hong-kong-e-rajnoitik-bondira-kormojibone-chorom-badhar-mukhe-dw-documentary"],
  ["Javan Gondar Rokkhar Karjokrom | DW Documentary","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/09/04/posters_8ca8a3de518984ccbd743b6d04e82d1a_goplay_dw_template_vod_2_javan_gndar_rkshar_karzkrm.jpg","m","","","/documentary/javan-gondar-rokkhar-karjokrom-dw-documentary"],
  ["Juktorastre Sobar Jonno Souroshokti | DW Documentary","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/09/04/posters_31dd9e9ced062ac6bb8e6120c576b2a5_goplay_dw_template_vod_2_zuktrashtre_sbar_jnz_serskti.jpg","m","","","/documentary/juktorastre-sobar-jonno-souroshokti-dw-documentary"],
  ["Lithium Niye Chiler Bajimat | DW Documentary","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/09/01/posters_324226334d9189f28d40fc2083d030a1_goplay_dw_template_vod_2_lithiyam_niye_cilir_bajimat.jpg","m","","","/documentary/lithium-niye-chiler-bajimat-editors-choice-documentary-dw"],
  ["Rush Samorik Bahinite Atke Pora Bharotiyoder Deshe Ferar Asha | DW Documentary","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/09/04/posters_5048992ce28e9bdef9b1edc05b3aa6fd_goplay_dw_template_vod_2_rus_samrik_bahineete_atke_pra_varteeyder_dese_ferar_asa.jpg","m","","","/documentary/rush-samorik-bahinite-atke-pora-bharotiyoder-deshe-ferar-asha-dw-documentary"],
  ["Agnipurush","https://jcwsw2vt33.gpcdn.net/uploads/images/2023/05/04/posters_8d025a141dcdb132d022446d4883bc43_goplay_agneepurush_main_2.jpg","m","","","/films/agnipurush"],
  ["Amar Shontan","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/01/06/posters_78280522b8b5a96fe3261b698defd6fe_goplay_amar_shontan_vod_2.jpg","m","","","/films/amar-shontan"],
  ["Apolap","https://jcwsw2vt33.gpcdn.net/uploads/images/2023/08/28/posters_f760212d8aa23d3454abe6765566731d_goplay_f_apolap_2_1.jpg","m","","","/films/apolap"],
  ["Bhondo Baba","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/04/24/posters_374e27f35b78371e55f90be0d3c772e0_goplay_vondo_baba_vod_2.jpg","m","","","/films/bhondo-baba"],
  ["Bibhabori","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/10/31/posters_979fb50b2c162c44efcf667abf82b4e1_goplay_bivabori_2_1.jpg","m","","","/films/bibhabori"],
  ["Criminals","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/03/08/posters_075267379cf08cc107191b834d2c5387_goplay_criminal_vod_2.jpg","m","","","/films/criminals"],
  ["Dunia","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/06/26/posters_ab73da07cb9de9685998079c8b2ddad7_goplay_duniya_vod_2.jpg","m","","","/films/dunia"],
  ["Durdorsho Premik","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/05/10/posters_533c69bf375b39e28b147dbb81a1f884_goplay_durdhorsho_premik_vod_2.jpg","m","","","/films/durdorsho-premik"],
  ["Ekaler Haate Shekaler Shathe l Amader Arek Poribar","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/03/26/posters_b70b07ba7ae3443b7bb0e51d4c0e8315_goplay_ekaler_hate_sekaler_sathe_ep_2_2.jpg","m","","","/films/ekaler-haate-shekaler-shathe-l-amader-arek-poribar"],
  ["Ekaler Haate Shekaler Shathe l Dostorkhaner Ifter Aitijjhay","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/03/29/posters_f2e35b154646294e09026676273d6372_goplay_ekaler_hate_shekaler_sathe_ep_3_vod_2.jpg","m","","","/films/ekaler-haate-shekaler-shathe-l-dostorkhaner-ifter-aitijjhay"],
  ["Ekaler Haate Shekaler Shathe l Smritir Bazar","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/04/04/posters_9cd5e7dc46611aa3d845010f02f31906_goplay_ekaler_hate_shekaler_sathe_ep_4_vod_2.jpg","m","","","/films/ekaler-haate-shekaler-shathe-l-smritir-bazar"],
  ["Eti Chittra","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/02/15/posters_e796e059ec764eabe666e69e03f5eb52_goplay_eitichitra_vod_2.jpg","m","","","/films/eti-chittra"],
  ["Hide 'N Seek","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/06/24/posters_f258768d6c01d398bd7c6c621e7afcd7_goplay_hide_n_seek_thumbnail_up2.jpg","m","","","/films/hide-n-seek"],
  ["Hottya Rahassyo","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/03/01/posters_a748afb51531f9a618f3cfa233610db0_goplay_hotta_rohossho_vod_2.jpg","m","","","/films/hottya-rahassyo"],
  ["ICON MAN","https://jcwsw2vt33.gpcdn.net/uploads/images/2022/11/29/posters_f12a1498f9541ef7f3963c1efdf5650a_goplay_iconman_2.jpg","m","","","/films/icon-man"],
  ["Jiner Abhishap","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/03/01/posters_3dfc1b0018c1426ec3fa950e6313c1b2_goplay_jiner_ovishap_vod_2.jpg","m","","","/films/jiner-abhishap"],
  ["Jonmobhumi","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/03/01/posters_761c47ee2e246b64acf68407001078b7_goplay_jonmobhumi_vod_2.jpg","m","","","/films/jonmobhumi"],
  ["Kagoj","https://jcwsw2vt33.gpcdn.net/uploads/images/2023/09/28/posters_7c95c876e6460efb58f178c1a0acae6d_goplay_kagoj_vod_2.jpg","m","","","/films/kagoj"],
  ["Khuni Poribar","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/03/01/posters_3a6f7ece7c11646aeef76206850d1681_goplay_khuni_poribar_vod_2.jpg","m","","","/films/khuni-poribar"],
  ["Mission Extreme","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/12/10/posters_061ac4cf56b67b2bfc7d8eb61da48948_goplay_mission_extreme_2.jpg","m","","","/films/mission-extreme"],
  ["Nadide Hayat","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/03/01/posters_38e21a0c22bc0fdc4e07b5beafe4a9be_goplay_nadide_hayat_vod_2_1.jpg","m","","","/films/nadide-hayat"],
  ["Nari Keno Dakat","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/03/01/posters_acc281f20146c6479c745496a447cd1f_goplay_nari_dakat_vod_2.jpg","m","","","/films/nari-keno-dakat"],
  ["Neyoti","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/03/01/posters_6740beb75869b67b016f94d80a2b0a45_goplay_niyoti_vod_2.jpg","m","","","/films/neyoti"],
  ["Nikosh","https://jcwsw2vt33.gpcdn.net/uploads/images/2023/06/26/posters_981be29260e1bb6fae6940489f4bd314_goplay_nikosh_21.jpg","m","","","/films/nikosh"],
  ["Poison","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/06/09/posters_d2125f670e25d75a10e9fd27e1404c57_goplay_poison_vod_2.jpg","m","","","/films/poison"],
  ["Pori","https://jcwsw2vt33.gpcdn.net/uploads/images/2023/05/17/posters_f073df2e399916829c2ed0e64e722b36_goplay_pori_first_look_puja_800_1200.jpg","m","","","/films/pori"],
  ["SHAAN","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/02/01/posters_a6ff646bf3014b01e41b3c8886bd6143_goplay_shaan_vod_2.jpg","m","","","/films/shaan"],
  ["Shohore Onek Rod","https://jcwsw2vt33.gpcdn.net/uploads/images/2023/04/21/posters_7d518a1b12aef59a2e19ef8932ea14bf_goplay_shohore_onek_rodh_shandow_2.jpg","m","","","/films/shohore-onek-rod"],
  ["Sobaito Shukhi Hote Chay","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/04/28/posters_289f03d6e1d1f17b1219672f969f03bd_goplay_sobai_to_sukhi_hote_chay_vod_2.jpg","m","","","/films/sobaito-shukhi-hote-chay"],
  ["Thekao Mastan","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/05/10/posters_373e8b90654736cc5a46698e06db6214_goplay_thekao_mastan_vod_2.jpg","m","","","/films/thekao-mastan"],
  ["Tomake Bou Banabo","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/04/24/posters_bdd40bcd48b673a3bad6dbaeb267e926_goplay_tomake_bou_banabo_vod_2.jpg","m","","","/films/tomake-bou-banabo"],
  ["Tomorrow (Arabic version)","https://jcwsw2vt33.gpcdn.net/uploads/images/2022/12/18/posters_a54f2f0f98efcaf6fe3911f49816857a_goplay_tomorrow_arabic_2.jpg","m","","","/films/tomorrow-arabic-version"],
  ["Tomorrow (Bangla version)","https://jcwsw2vt33.gpcdn.net/uploads/images/2022/11/05/posters_ebd05f856500180e1ae9672ba71fd6ae_goplay_tomorrow_bangla_version_2.jpg","m","","","/films/tomorrow-bangla-version"],
  ["Tomorrow (Chinese version)","https://jcwsw2vt33.gpcdn.net/uploads/images/2022/12/18/posters_215012e5975616fefd2e849fa27fdd98_goplay_tomorrow_hindi_2.jpg","m","","","/films/tomorrow-chinese-version1"],
  ["Tomorrow (English version)","https://jcwsw2vt33.gpcdn.net/uploads/images/2022/12/18/posters_4b82a085c2041d13b49db6d08d1271ca_goplay_tomorrow_english_2.jpg","m","","","/films/tomorrow-english-version"],
  ["Tomorrow (French version)","https://jcwsw2vt33.gpcdn.net/uploads/images/2022/12/18/posters_5b379030b77cff3e4694457727c34524_goplay_tomorrow_french_2.jpg","m","","","/films/tomorrow-french-version"],
  ["Tomorrow (German version)","https://jcwsw2vt33.gpcdn.net/uploads/images/2022/12/20/posters_2b89fcdda645a0d1677b8f6546ec0a40_goplay_tomorrow_germen_2.jpg","m","","","/films/tomorrow-german-version"],
  ["Tomorrow (Hindi/Urdu version)","https://jcwsw2vt33.gpcdn.net/uploads/images/2022/12/18/posters_3e88c7911ed2823aa31a11d3ed240fbd_goplay_tomorrow_hindi_2.jpg","m","","","/films/tomorrow-hindiurdu-version"],
  ["Tomorrow (Indonesian version)","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/04/02/posters_bfcabfa48e29a165f72cefc174afad2f_goplay_tomorrow_indonesian_version_2.jpg","m","","","/films/tomorrow-indonesian-version"],
  ["Tomorrow (Japanese version)","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/04/02/posters_7befbe2601cb7e842bf69735939b5b10_goplay_tomorrow_japanese_version_2.jpg","m","","","/films/tomorrow-japanese-version"],
  ["Tomorrow (Portuguese version)","https://jcwsw2vt33.gpcdn.net/uploads/images/2022/12/20/posters_78d04af74203ceac63cc95da50f735b1_goplay_tomorrow_portuguese_2.jpg","m","","","/films/tomorrow-portuguese-version"],
  ["Tomorrow (Russian version)","https://jcwsw2vt33.gpcdn.net/uploads/images/2022/12/20/posters_444b10e7466645450a0b41946d4fc37d_goplay_tomorrow_russian_2.jpg","m","","","/films/tomorrow-russian-version"],
  ["Tomorrow (Spanish version)","https://jcwsw2vt33.gpcdn.net/uploads/images/2022/12/18/posters_e771e89a6a4026dfff3fd19bd2b5903b_goplay_tomorrow_spanish_2.jpg","m","","","/films/tomorrow-spanish-version"],
  ["Tribhuj","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/10/10/posters_a71c559ebdae6e85cb61f04cc604ec80_goplay_trivuj_vod_2.jpg","m","","","/films/tribhuj"],
  ["UNO Sir","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/02/24/posters_1e90cd2e3c0d4dfc50d2d5529e0d8d31_goplay_vod_2_uno_sir_1.jpg","m","","","/films/uno-sir"],
  ["Ekaler Haate Shekaler Shathe I Projonmer Joutho Shomoy","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/03/22/posters_b5dc8dda9a461d7d14c4500f7b09f651_goplay_ekaler_hate_sekaler_sathe_new_2.jpg","m","","","/movies/ekaler-hate-shekaler-shathe-i-projonmer-joutho-somoy"],
  ["Shuvo Shokal","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/02/21/posters_23e90d2ba2e8602a7f0166fac4a4fcd1_goplay_vod_2.jpg","m","","","/movies/shuvo-shokal"],
  ["The First Love","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/02/12/posters_614aa1346217cb9bcbedf4b74cf507a3_goplay_new_project_1.png","m","","","/movies/the-first-love"],
  ["Bhalobashar Alo Adhar","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/11/02/tv_covers_8d90715392b08ce6bd7db48fc757cc63_goplay_valobashar_alo_adhar_vod_1.jpg","s","","","/series/bhalobashar-alo-adhar"],
  ["Dena Pawna","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/11/02/tv_covers_d4ccd75f695ad9fb8ecfbedd2a69cc4c_goplay_dena_pawna_vod_1.jpg","s","","","/series/dena-pawna"],
  ["Joba","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/11/02/tv_covers_56207e10a9202942851b30626057d909_goplay_joba_1.jpg","s","","","/series/joba"],
  ["Sheuli Mala","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/11/02/tv_covers_1a796aad6083a746cfeb9016849aeae0_goplay_shiuly_mala_1.jpg","s","","","/series/sheuli-mala"],
  ["Bachelors Kitchen","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/12/18/images_f24e08f44886666b8389c4072c8be9b6_goplay_bachelor_kitchen_epi_1_vod_3.jpg","s","","","/tv-shows/bachelors-kitchen"],
  ["Berger Luxury Silk Wedding Glamshoot","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/09/11/images_bafe1a20b18a4fb42b1c1ca9b96b39ff_goplay_berzer_1280_720.jpg","s","","","/tv-shows/berger-luxury-silk-wedding-glamshoot"],
  ["Binodon Ei Somoy","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/11/20/thumbnail_backgrounds_4edb8121c4a4d0f2d477d25f44a60d56_goplay_binodon_ei_shomoy_epi_1_vod_3.jpg","s","","","/tv-shows/binodon-ei-somoy"],
  ["China Prodorshon","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/12/09/images_cafc50ee95909907d276b8c0638bc343_goplay_ceen_prdrsn_1.jpg","s","","","/tv-shows/china-prodorshon"],
  ["Chular Par","https://jcwsw2vt33.gpcdn.net/uploads/images/2026/04/18/thumbnail_backgrounds_3cb225bda5e4aff3349d0ee3d9869c2b_goplay_chular_part_vod_3jpg.jpeg","s","","","/tv-shows/chular-par"],
  ["Deepto Provati","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/09/22/thumbnail_backgrounds_cdd4ac61a0342dcb218b809760f74bb7_goplay_deepto_provati_bijn_mistree_vod_3.jpg","s","","","/tv-shows/deepto-provati"],
  ["Deepto Star Hunt","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/05/09/images_039719567faf0cfb1c52440e47f75311_goplay_star_hunt_grand_finale_vod_3.jpg","s","","","/tv-shows/deepto-star-hunt"],
  ["Dekhao Tomar Magic","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/08/08/thumbnail_backgrounds_3798560c50cab7959d99070a0ff6aff9_goplay_magic_1280_x_720_without_typo.jpg","s","","","/tv-shows/dekhao-tomar-magic"],
  ["Fashion Canvas","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/05/19/thumbnail_backgrounds_cbb0c6558642235b97dc88288a635fac_goplay_fashion_canvas_vod_3.jpg","s","","","/tv-shows/fashion-canvas"],
  ["Hajar Takar Proshno","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/04/26/images_9c2e9d4014d20d44e8fe84faf9435100_goplay_hjar_takar_proshno_epi_12_vod_3.jpg","s","","","/tv-shows/hajar-takar-proshno"],
  ["Know Your Rights","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/09/11/thumbnail_backgrounds_59256d59d333842c13f2c8112f9d9bd2_goplay_know_your_rights_vod_3.jpg","s","","","/tv-shows/know-your-rights"],
  ["Kothopokothon","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/06/25/thumbnail_backgrounds_20ebd7bc8e7d9ecc129c58dca0c049ee_goplay_kothopokothon_vod_3.jpg","s","","","/tv-shows/kothopokothon"],
  ["My Story","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/11/17/thumbnail_backgrounds_0a8fdc1af60e88bc6f65d77466c2f9ee_goplay_my_story_1.jpg","s","","","/tv-shows/my-story"],
  ["Shwapner Bazar","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/12/21/thumbnail_backgrounds_7e67703692d2b7be668cdadc8daf27df_goplay_shopner_bazar_epi_1_vod_3.jpg","s","","","/tv-shows/shwapner-bazar"],
  ["Social Celebs","https://jcwsw2vt33.gpcdn.net/uploads/images/2025/04/27/images_337b59aec1671375903c4cdca4343871_goplay_social_celebs_dighi_vod_3.jpg","s","","","/tv-shows/social-celebs"],
  ["The Talk Room","https://jcwsw2vt33.gpcdn.net/uploads/images/2024/11/02/tv_covers_b60cda8125f405d74417e0c21b39832d_goplay_the_talk_room_1.jpg","s","","","/tv-shows/the-talk-room"],
];

List<ShowSource> deeptoSources() => [
      for (final r in _deeptoRows)
        ShowSource(
          site: 'deeptoplay',
          title: r[0],
          year: r[3],
          type: r[2] == 'm' ? 'movie' : 'tv',
          // 14 rows have no exact path in old OTT_CAT: search page only,
          // so no video proof is claimed for those.
          hasVideo: r[5].isNotEmpty,
          pageUrl: r[5].isNotEmpty
              ? 'https://www.deeptoplay.com${r[5]}'
              : 'https://www.deeptoplay.com/search?q=${Uri.encodeQueryComponent(r[0])}',
          poster: r[1], // Deepto's own thumbnail, never TMDB/MLBD
          dub: false,
          season: seasonOfTitle(r[0]),
          spec: '',
          meta: r[4],
          langs: 'bn',
        ),
    ];


/// Bangladeshi-platform static catalogue from old build-91 OTT_CAT
/// (parts 25/26): [platform, title, own poster, m|s, year, overview].
/// 510 rows — Klikk 276, Bioscope 101, Toffee 86, Chorki 34, Bongo 13.
/// These titles/posters never reached Flutter before (only Deepto was
/// ported), so Toffee showed 0 rows and Bioscope/Klikk only their
/// meta-tagged subset. Binge OTT_CAT rows are poster-only with empty
/// titles (49) and are deliberately NOT seated as titles. No page URL
/// exists in OTT_CAT for these, so they carry no fake source: playback
/// comes from the merged catalogue sources, poster stays the
/// platform's own (never TMDB/MLBD).
const List<List<String>> _bdStaticRows = [
  ["Bioscope", "Kistimaat", "https://asset.bioscopelive.com/uploads/images/2025/09/22/posters_e801e936f8c668fcc19948c7dc2bf147_goplay_kistimaat.png", "m", "", ""],
  ["Bioscope", "Kufa Motin", "https://asset.bioscopelive.com/uploads/images/2026/02/19/posters_320b8cd1e07a1b31e309614a0a7e6d78_goplay_kufa_motin.png", "s", "", ""],
  ["Bioscope", "Nabab LLB", "https://asset.bioscopelive.com/uploads/images/2025/09/22/posters_349d0f6eb82903463dca8ca945a4329a_goplay_nabab_llb.png", "m", "", ""],
  ["Bioscope", "Eye Wash", "https://asset.bioscopelive.com/uploads/images/2025/09/18/posters_437c7a2acd3343f1026d3f1ce67c3826_goplay_eye_wash.png", "s", "", ""],
  ["Bioscope", "Ke?", "https://asset.bioscopelive.com/uploads/images/2025/03/11/posters_2990da7f0c7890106d045278546b0790_goplay_s_p.jpg", "s", "", ""],
  ["Bioscope", "Borbaad", "https://asset.bioscopelive.com/uploads/images/2025/08/26/posters_90857c7876f8384aa9d125c25b5d4502_goplay_borbaad.png", "m", "2025", ""],
  ["Bioscope", "Shaan", "https://asset.bioscopelive.com/uploads/images/2025/03/10/images_28ed9b4f25cc5997e4184732983592ab_goplay_shaan_port.jpg", "m", "2022", ""],
  ["Bioscope", "Bhaiya Number One", "https://asset.bioscopelive.com/uploads/images/2025/08/03/posters_ef4101836230bc50f91fd43982ee8485_goplay_whatsapp_image_2025_08_03_at_11129_pm.jpeg", "m", "", ""],
  ["Bioscope", "Bhangon", "https://asset.bioscopelive.com/uploads/images/2025/03/10/posters_b4a17bfcec946347f62593ba0b4d4b4d_goplay_bhangon_port.jpg", "m", "", ""],
  ["Bioscope", "Agun", "https://asset.bioscopelive.com/uploads/images/2025/08/26/posters_af8f254ea56027ff565fe2a8c1e4f099_goplay_agun.jpg", "m", "", ""],
  ["Bioscope", "Alibaba Chollish Chor", "https://asset.bioscopelive.com/uploads/images/2026/02/08/posters_7db83e85ebac67d093a916877df62969_goplay_alibaba_chollish_chor.png", "m", "", ""],
  ["Bioscope", "Kokhono Ajante", "https://asset.bioscopelive.com/uploads/images/2025/09/10/posters_736d806c13ff47b5ec41643264cefe67_goplay_kokhono_ojante.png", "s", "", ""],
  ["Bioscope", "Local", "https://asset.bioscopelive.com/uploads/images/2025/03/10/images_311ec53db1cb49dadcd4ff44428c5451_goplay_local_port.jpg", "m", "2023", ""],
  ["Bioscope", "Kistir Sir", "https://asset.bioscopelive.com/uploads/images/2025/07/27/posters_8faf9363f0113c3f16dc521b71ac6e4d_goplay_whatsapp_image_2025_07_27_at_51639_pm.jpeg", "s", "", ""],
  ["Bioscope", "Game Fighter", "https://asset.bioscopelive.com/uploads/images/2025/08/26/posters_926bb7fb4a34ebd8b16ea1385778746b_goplay_game_fighter.png", "m", "", ""],
  ["Bioscope", "Biprotip", "https://asset.bioscopelive.com/uploads/images/2026/01/28/posters_4b4fd49267280cc6b48d6d5b1a05c401_goplay_biprotip.png", "s", "", ""],
  ["Bioscope", "Tiger", "https://asset.bioscopelive.com/uploads/images/2025/08/28/posters_4dd157ed6fd4ae846c805d1f986b208e_goplay_tiger.png", "m", "", ""],
  ["Bioscope", "Biye Korbo", "https://asset.bioscopelive.com/uploads/images/2025/09/10/posters_cbbf42adff555dab74e6b7391bfa98de_goplay_biye_korbo.png", "s", "", ""],
  ["Bioscope", "Bikram Singha", "https://asset.bioscopelive.com/uploads/images/2025/08/26/posters_e872e63642c2059a3beca2d4c7dddb67_goplay_bikram_singha.png", "m", "", ""],
  ["Bioscope", "Bir", "https://asset.bioscopelive.com/uploads/images/2026/02/05/posters_fb1d8df99be34d0a36a1c2341de5c20c_goplay_bir_prot.png", "m", "", ""],
  ["Bioscope", "Toofan", "https://image.tmdb.org/t/p/w500/5TS3piPf3ZqISbRSrJ8lYeGQvfQ.jpg", "m", "2024", ""],
  ["Bioscope", "Neel Dorja", "https://asset.bioscopelive.com/uploads/images/2025/03/11/posters_acc9523182ce672b943b822113896490_goplay_s_p.jpg", "s", "", ""],
  ["Bioscope", "Super Khiladi", "https://asset.bioscopelive.com/uploads/images/2025/08/28/posters_0f09590fdfa26083672fa0b269626d78_goplay_super_khiladi.png", "m", "", ""],
  ["Bioscope", "Golui", "https://asset.bioscopelive.com/uploads/images/2025/03/10/images_df790b42b08683de99afb3997cef592e_goplay_golui_port.jpg", "m", "", ""],
  ["Bioscope", "Bagher Bachcha", "https://asset.bioscopelive.com/uploads/images/2025/08/26/posters_7dd418e39e36bcdfda724b8749599ce9_goplay_bagher_bachcha.png", "m", "", ""],
  ["Bioscope", "Pagol Premi", "https://asset.bioscopelive.com/uploads/images/2025/08/26/posters_0005efa839cddfe48621d45ab4843b1d_goplay_pagol_premi.png", "m", "", ""],
  ["Bioscope", "Power", "https://asset.bioscopelive.com/uploads/images/2025/08/04/posters_f20520dda7b606f6722bf059d57484e1_goplay_whatsapp_image_2025_08_04_at_10350_pm.jpeg", "m", "", ""],
  ["Bioscope", "Tin Bodhu Ek Shami", "https://asset.bioscopelive.com/uploads/images/2025/07/31/posters_a15364779a497c90a62b4cfd1ce187c7_goplay_whatsapp_image_2025_07_31_at_52916_pm.jpeg", "s", "", ""],
  ["Bioscope", "Kabadi", "https://asset.bioscopelive.com/uploads/images/2025/03/11/posters_4a7d80950182c86b4a8846d6ca2ca091_goplay_s_p.jpg", "s", "2023", ""],
  ["Bioscope", "Bad Patient", "https://asset.bioscopelive.com/uploads/images/2025/12/01/posters_1be58c0f2f1b1465986370daf6c53782_goplay_bad_patient.png", "s", "", ""],
  ["Bioscope", "Bhai Bhai 3", "https://asset.bioscopelive.com/uploads/images/2026/01/04/posters_1af84adcbd05e732193ffd81525fce88_goplay_bhai_bhai_3.png", "s", "", ""],
  ["Bioscope", "Made In Barishal", "https://asset.bioscopelive.com/uploads/images/2025/07/29/posters_ed94c8cfdf054745f9439a834e19b1c7_goplay_whatsapp_image_2025_07_29_at_105309_am.jpeg", "s", "", ""],
  ["Bioscope", "Bou Sasuri Boyra", "https://asset.bioscopelive.com/uploads/images/2025/09/10/posters_141cae9c483ced45a5370fdb78c82c40_goplay_bou_sasuri_boyra_jamai.png", "s", "", ""],
  ["Bioscope", "Girl Friend Jokhon Boss", "https://asset.bioscopelive.com/uploads/images/2025/09/21/posters_1b7e9e01a669807bbe1d20a4c13fdf0c_goplay_gf_jookon_boss.png", "s", "", ""],
  ["Bioscope", "Bepar na", "https://asset.bioscopelive.com/uploads/images/2025/11/09/posters_c29fce045fc88bf9a09c3307946f0262_goplay_bepar_na.png", "s", "", ""],
  ["Bioscope", "Beshi Beshi", "https://asset.bioscopelive.com/uploads/images/2025/09/18/posters_3fecc71523ab07b20dfcccaafe3837d5_goplay_beshi_beshi.png", "s", "", ""],
  ["Bioscope", "Ghotok Boy Friend", "https://asset.bioscopelive.com/uploads/images/2025/09/18/posters_9cccff1e1d1e0c0823f8d9a8f2037e5d_goplay_ghotok_bf.png", "s", "", ""],
  ["Bioscope", "Dulavai Jindabad", "https://asset.bioscopelive.com/uploads/images/2025/07/30/posters_9646466e9f2d85c5f23519475fcf3f8b_goplay_whatsapp_image_2025_07_30_at_65501_pm.jpeg", "s", "", ""],
  ["Bioscope", "Half Bariwala", "https://asset.bioscopelive.com/uploads/images/2025/07/30/posters_f6746274973b2722f7a52651033f3afc_goplay_whatsapp_image_2025_07_30_at_55543_pm.jpeg", "s", "", ""],
  ["Bioscope", "Hujurer Modern Bou", "https://asset.bioscopelive.com/uploads/images/2025/07/30/posters_8627404665067be99f2f8569e3183d53_goplay_hujurer_mordan_bou.png", "s", "", ""],
  ["Bioscope", "Kobi Jamai", "https://asset.bioscopelive.com/uploads/images/2025/07/31/posters_c60dc4b0c910775f9473816fa94fbd68_goplay_whatsapp_image_2025_07_31_at_45627_pm.jpeg", "s", "", ""],
  ["Bioscope", "Noakhailla Pola Unlimited Tola", "https://asset.bioscopelive.com/uploads/images/2025/08/03/posters_cdb32ef28cd81ce074be482328c90687_goplay_whatsapp_image_2025_08_03_at_33049_pm.jpeg", "s", "", ""],
  ["Bioscope", "Honeymoon A Hannan", "https://asset.bioscopelive.com/uploads/images/2025/09/18/posters_de6c335809279256e1e64ff6ffc91aae_goplay_honeymoone_hannan.png", "s", "", ""],
  ["Bioscope", "Klikbaz", "https://asset.bioscopelive.com/uploads/images/2025/09/18/posters_b3ca54996dee9f94ce7bc0a2e045b8fc_goplay_klikkbuz.png", "s", "", ""],
  ["Bioscope", "Home Politics", "https://asset.bioscopelive.com/uploads/images/2025/09/17/posters_34a7f021eeefbbe2589bf76ffccc546e_goplay_home_politics.png", "s", "", ""],
  ["Bioscope", "Jamai Ador", "https://asset.bioscopelive.com/uploads/images/2025/07/27/posters_3c036f2e4267535ccfa85e6f271451fb_goplay_whatsapp_image_2025_07_27_at_33818_pm.jpeg", "s", "", ""],
  ["Bioscope", "Jamai Keno Chor", "https://asset.bioscopelive.com/uploads/images/2025/07/27/posters_4fb801a1381c7128a1bcae980896f820_goplay_whatsapp_image_2025_07_27_at_34441_pm.jpeg", "s", "", ""],
  ["Bioscope", "Shob Janta Samsurnahar", "https://asset.bioscopelive.com/uploads/images/2025/09/18/posters_01feece32b6acc45d7ce912c6fcb7c9a_goplay_sob_jaanta_samsul.png", "s", "", ""],
  ["Bioscope", "Jemon Jamai Temon Shoshur", "https://asset.bioscopelive.com/uploads/images/2025/08/03/posters_388df6c3c2239102a88de550a8bed4b2_goplay_whatsapp_image_2025_08_03_at_103414_am.jpeg", "s", "", ""],
  ["Bioscope", "Ore Baba Girlfriend", "https://asset.bioscopelive.com/uploads/images/2025/07/31/posters_079ab64f809ac09691dee212546c0786_goplay_whatsapp_image_2025_07_31_at_32309_pm.jpeg", "s", "", ""],
  ["Bioscope", "Mayer Dafon", "https://asset.bioscopelive.com/uploads/images/2025/07/30/posters_542ee584cb045dda19b4765315df3b6a_goplay_mayer_dafon.png", "s", "", ""],
  ["Bioscope", "Asha Amar Asha", "https://asset.bioscopelive.com/uploads/images/2026/02/08/posters_cefd083b3a48ba8de3650f1dddef8b3f_goplay_asha_amar_asha.png", "m", "", ""],
  ["Bioscope", "Friendship Goal", "https://asset.bioscopelive.com/uploads/images/2025/09/18/posters_70cc1c1a8c58b89475b899b58bf31fb3_goplay_friendship_goal.png", "s", "", ""],
  ["Bioscope", "Saatao", "https://asset.bioscopelive.com/uploads/images/2025/03/10/images_94e00089fb01f364acca6d74e01f6256_goplay_saatao_port.jpg", "m", "", ""],
  ["Bioscope", "Obosheshe Bhalobeshe", "https://asset.bioscopelive.com/uploads/images/2025/08/17/posters_58ef4e6bc0ea89b266ac06a9fdf508d0_goplay_obosese_valobasa.png", "s", "", ""],
  ["Bioscope", "Allah Sob Dekhen", "https://asset.bioscopelive.com/uploads/images/2025/09/17/posters_eee6ac0f225ebfe72decf94ece48b078_goplay_allah_sob_deken.jpg", "s", "", ""],
  ["Bioscope", "Eid Upohar", "https://asset.bioscopelive.com/uploads/images/2025/07/31/posters_d10a72fb140f6dbe2b8fabd8b88536af_goplay_eid_upohar.png", "s", "", ""],
  ["Bioscope", "Abegi mon", "https://asset.bioscopelive.com/uploads/images/2025/07/27/posters_9e1738a9ed072de4e2750421eb3ccce9_goplay_abegi_mon.jpg", "s", "", ""],
  ["Bioscope", "Laal Shari", "https://asset.bioscopelive.com/uploads/images/2025/03/10/images_9d641ce6e7302ed9ded9515990c2aee8_goplay_laal_shari_port.jpg", "m", "", ""],
  ["Bioscope", "Hridoy Shudhu Tomar Jonno", "https://asset.bioscopelive.com/uploads/images/2025/03/12/posters_5056b17b33e3b933210766c97af5bd4b_goplay_800x1200.jpg", "m", "", ""],
  ["Bioscope", "Jontrona", "https://asset.bioscopelive.com/uploads/images/2025/08/26/posters_78eabbc87f3a954af6e8380398f3213f_goplay_jontrona.png", "m", "", ""],
  ["Bioscope", "Jao Pakhi Bolo Tare", "https://asset.bioscopelive.com/uploads/images/2025/03/13/posters_a931f0fc301d935e55ab9c2ea322f6bc_goplay_800x1200.jpg", "m", "", ""],
  ["Bioscope", "Beimani", "https://asset.bioscopelive.com/uploads/images/2025/08/26/posters_b8d5fc3ff480440339109db78c42f17e_goplay_beiman.jpg", "m", "", ""],
  ["Bioscope", "Etim Jamai", "https://asset.bioscopelive.com/uploads/images/2025/07/31/posters_de7135c76d48ef69979dfa94eba24ef9_goplay_whatsapp_image_2025_07_31_at_40900_pm.jpeg", "s", "", ""],
  ["Bioscope", "Amar Ma", "https://asset.bioscopelive.com/uploads/images/2025/09/17/posters_dc495ca7114af973520123de6ac4e53d_goplay_amar_ma.jpg", "s", "", ""],
  ["Bioscope", "Fighter", "https://asset.bioscopelive.com/uploads/images/2025/08/26/posters_64a1b90e08971a75b98773ab937e89e9_goplay_fighter.png", "m", "", ""],
  ["Bioscope", "Eksathe", "https://asset.bioscopelive.com/uploads/images/2025/09/18/posters_5635cc0bc6cb9fba2bba34599cefc2dd_goplay_ekshate.png", "s", "", ""],
  ["Bioscope", "Mayer Kidney", "https://asset.bioscopelive.com/uploads/images/2025/07/31/posters_8c97da312bfc834ae3c184b57dab88b3_goplay_whatsapp_image_2025_07_31_at_50505_pm.jpeg", "s", "", ""],
  ["Bioscope", "Oporadhi Maa", "https://asset.bioscopelive.com/uploads/images/2025/09/17/posters_7181b909fa7041a4a91ed1971fc230b9_goplay_oporadi_ma.jpg", "s", "", ""],
  ["Bioscope", "Probashir Artonad", "https://asset.bioscopelive.com/uploads/images/2025/07/30/posters_ed01a44c7f527174e67b9cb2a98d8d10_goplay_probashir_arthonat.png", "s", "", ""],
  ["Bioscope", "Riskawalar Songshar", "https://asset.bioscopelive.com/uploads/images/2025/07/31/posters_187b626ab1d12bdb0bc19648270ad7f0_goplay_whatsapp_image_2025_07_31_at_52324_pm.jpeg", "s", "", ""],
  ["Bioscope", "Shot Maa", "https://asset.bioscopelive.com/uploads/images/2025/09/18/posters_b7201f15d43abbad4870a34b895e5b3f_goplay_soth_maa.png", "s", "", ""],
  ["Bioscope", "Na Bola Kotha", "https://asset.bioscopelive.com/uploads/images/2025/10/28/posters_a227617005a0c0714d671ac03086e85e_goplay_na_bola_kotha.png", "m", "", ""],
  ["Bioscope", "Guru", "https://asset.bioscopelive.com/uploads/images/2025/08/26/posters_6c0ca3cdc80e12d4af7d990dcad6fa1d_goplay_guru.png", "m", "", ""],
  ["Bioscope", "Priyotoma", "https://asset.bioscopelive.com/uploads/images/2025/03/10/images_70003a375f5ca7ad7e9eb6de07c4ad7d_goplay_priyotoma_port.jpg", "m", "2023", ""],
  ["Bioscope", "Adorer Jamai", "https://asset.bioscopelive.com/uploads/images/2026/05/05/posters_4b50e977ad3532ba594126ad1532792a_goplay_adorer_jamai_prot.png", "m", "", ""],
  ["Bioscope", "Tumi Amar Prem", "https://asset.bioscopelive.com/uploads/images/2026/05/05/posters_fca0547acb9f4164fa1d543fdd5174ab_goplay_tumi_amar_prem_prot.png", "m", "", ""],
  ["Bioscope", "Black War - Mission Extreme 2", "https://asset.bioscopelive.com/uploads/images/2025/03/13/posters_ccee93048d527f504ed938ae2c4cc390_goplay_800x1200.jpg", "m", "2023", ""],
  ["Bioscope", "Operation Sundarban", "https://asset.bioscopelive.com/uploads/images/2025/08/19/posters_647dc94607740230a8df4b202becd027_goplay_operation_sundarban_poster.jpg", "m", "", ""],
  ["Bioscope", "Driver", "https://asset.bioscopelive.com/uploads/images/2025/03/13/posters_c21d2314d706130f173cf8804c822fcd_goplay_driver_800x1200.jpg", "s", "", ""],
  ["Bioscope", "Goblin : The Lonely And Great God", "https://asset.bioscopelive.com/uploads/images/2025/08/19/posters_0c1f3f04fadccb288dc2d14440e15298_goplay_gobline.png", "s", "", ""],
  ["Bioscope", "Chokro 2", "https://asset.bioscopelive.com/uploads/images/2026/03/26/posters_a9c08c0c771420f84f36e03f5b301188_goplay_chokro_2_p.jpg", "s", "", ""],
  ["Bioscope", "I Am Not A Robot", "https://asset.bioscopelive.com/uploads/images/2026/04/27/posters_22b686ab269cf8af29b5cc0f4a34755c_goplay_i_am_not_a_robot.png", "s", "", ""],
  ["Bioscope", "Bhalobashar Rong-Charlie", "https://i.imageflix.cam/images/2025/12/28/a09a15f2a5e8925576ab306db0647d22.jpg", "m", "2025", ""],
  ["Bioscope", "Noor", "https://i.ibb.co/nqCsTXgd/Noor-2025-Bengali-Bioscope-Plus-WEB-DL-H264-AAC-1080p-720p-480p-Download.webp", "m", "2025", ""],
  ["Bioscope", "Plan B", "https://i.ibb.co.com/67N8C4yY/Plan-B-2025-Bengali-Bioscope-WEB-DL-H264-AAC-1080p-720p-480p-Download.webp", "m", "2025", ""],
  ["Bioscope", "OK Jaanu-O Kadhal Kanmani", "https://i.ibb.co.com/Sj4JCbV/OK-Jaanu-O-Kadhal-Kanmani-2023-Bengali-Dubbed-ORG-Bongo-BD-WEB-DL-H264-AAC-1080p-720p-480p-Downloa.webp", "m", "2023", ""],
  ["Bioscope", "Aura", "https://i.ibb.co.com/gbCM0QrS/Aura-2021-S01-Bengali-Bioscope-WEB-DL-H264-AAC-1080p-720p-480p-Downloa.webp", "s", "2021", ""],
  ["Bioscope", "Teerondaj", "https://i.ibb.co.com/tBk9Qzk/Teerondaj-2022-S01-Bengali-Bioscope-WEB-DL-H264-AAC-1080p-720p-480p-Download.webp", "s", "2022", ""],
  ["Bioscope", "Reply 1988", "https://i.ibb.co/tQJ5wbP/ad9b044e-f104-4e9d-b4d5-cd6d7373f2fb.jpg", "s", "2015", ""],
  ["Bioscope", "Shei Meyeta", "https://cdn1.bioscopelive.com/c3c98d1b-c581-452d-a385-941ca69401e9/content/5e7f8609-ca8d-4688-998a-b77f9e81fff0/563a626a-630a-49c0-9365-7f4460288f33.jpg", "m", "2016", ""],
  ["Bioscope", "The Amazing Spider-Man", "https://cdn1.bioscopelive.com/c3c98d1b-c581-452d-a385-941ca69401e9/content/2c55c059-2a3d-4d85-915d-2dc12daf416a/c0affb1d-1ff5-40c1-9252-333d9acc47f9.jpg", "m", "2024", ""],
  ["Bioscope", "Spider Man Homecoming", "https://cdn1.bioscopelive.com/c3c98d1b-c581-452d-a385-941ca69401e9/content/9f9164c4-a595-4539-8489-54d262a02017/1ce39000-8cd5-4621-a846-62278b93b963.jpg", "m", "2024", ""],
  ["Bioscope", "Spider-Man 3", "https://cdn1.bioscopelive.com/c3c98d1b-c581-452d-a385-941ca69401e9/content/e75d57ad-21dd-43ac-b5d4-25834da76709/f437a83b-6b72-4874-a088-30b9b70a20d6.jpg", "m", "2024", ""],
  ["Bioscope", "Spider-Man 2", "https://cdn1.bioscopelive.com/c3c98d1b-c581-452d-a385-941ca69401e9/content/92c67742-021e-44fa-9919-0735779c52ee/3787f8a3-a690-4bfd-89bd-a7e1e5f77ab4.jpg", "m", "2024", ""],
  ["Bioscope", "Spider-Man 1", "https://cdn1.bioscopelive.com/c3c98d1b-c581-452d-a385-941ca69401e9/content/a6e9575f-f901-4212-8610-45caa78ba64e/7ed5c30e-a880-42e4-8d99-00fca1d9e35a.jpg", "m", "2024", ""],
  ["Bioscope", "Terminator Salvation", "https://cdn1.bioscopelive.com/c3c98d1b-c581-452d-a385-941ca69401e9/content/e7dd3a17-74b8-4fe4-9622-360f2f020583/33a3c35a-6e1a-44dc-b542-75edb21856c7.jpg", "m", "2024", ""],
  ["Bioscope", "Ghost Rider", "https://cdn1.bioscopelive.com/c3c98d1b-c581-452d-a385-941ca69401e9/content/35945e18-4a2a-4bad-b126-7a1a133a2104/fd757bd6-5af0-4d75-8c8b-2504a1d10296.jpg", "m", "2023", ""],
  ["Bioscope", "Jalaluddin", "https://i.ibb.co/tJ2TL3n/Jalaluddin-2023-S02-E01-22-Bengali-Dubbed-ORG-WEB-DL-H264-AAC-1080p-720p-480p-Downloa.jpg", "s", "2023", ""],
  ["Bioscope", "Resident Evil 6", "https://cdn1.bioscopelive.com/c3c98d1b-c581-452d-a385-941ca69401e9/content/3ca42ce6-9359-4a00-a5ef-684db28b8cbb/ba0daada-8f86-429e-a313-51ae494a91c3.jpg", "m", "2023", ""],
  ["Bioscope", "Resident Evil 5", "https://cdn1.bioscopelive.com/c3c98d1b-c581-452d-a385-941ca69401e9/content/8f8e195b-4082-4dfc-992b-6578e97a01f2/8c526d6f-94c4-48a5-8222-cf0a47226a39.jpg", "m", "2023", ""],
  ["Chorki", "Feu Complete Saga", "https://image.chorkicdn.com/uploads/images/2026/11/12/posters_5f603fa749b909936dd9c1e28d3a7401_goplay_800x1200_wn.jpg", "s", "2026", ""],
  ["Chorki", "IceCream", "https://image.chorkicdn.com/uploads/images/2026/10/19/posters_15a4991336fdecc5b84d0df210ccb83f_goplay_800x1200_wn_1.jpg", "m", "2026", ""],
  ["Chorki", "Happily Married", "https://image.chorkicdn.com/uploads/images/2026/10/07/posters_4d8d909527265d26f1b35ce156b932c3_goplay_800x120002.jpg", "m", "2026", ""],
  ["Chorki", "Mayar Jonjal (Debris Of Desire)", "https://image.chorkicdn.com/uploads/images/2026/09/23/posters_d79e3a752d5cfe867132bdaee4fd9a72_goplay_800x1200.jpg", "m", "2026", ""],
  ["Chorki", "2nd Chorki Carnival", "https://image.chorkicdn.com/uploads/images/2026/09/10/posters_466d698964a210f92c3c15f4e46564ee_goplay_800x1200_5.jpg", "s", "2026", ""],
  ["Chorki", "The University of Chankharpul", "https://image.chorkicdn.com/uploads/images/2026/08/25/posters_7e6c09ffb491c3148dc65e7c5480c878_goplay_800x1200_3.jpg", "m", "2026", ""],
  ["Chorki", "Faisha Gesi", "https://image.chorkicdn.com/uploads/images/2026/08/19/posters_24cbbdb4a25d73b28eb4f12c7292628f_goplay_800x1200_wn_1.jpg", "m", "2026", ""],
  ["Chorki", "Rongin Shurma", "https://image.chorkicdn.com/uploads/images/2026/08/06/posters_7196a588507347ffecc1fc249fe63974_goplay_roing_shurma_2_optimized_3000.png", "m", "2026", ""],
  ["Chorki", "Paint on Dry Leaf", "https://image.chorkicdn.com/uploads/images/2026/08/04/posters_c70d72542a21e40f5772d98eb07902eb_goplay_800x1200_wn.jpg", "m", "2026", ""],
  ["Chorki", "Rockstar", "https://image.chorkicdn.com/uploads/images/2026/07/22/posters_910647eb6bc29d153bcba713003d92b4_goplay_800x1200jpg.jpeg", "m", "2026", ""],
  ["Chorki", "Lifeline", "https://image.chorkicdn.com/uploads/images/2026/06/20/posters_b9779a31bc2de03175100604883100af_goplay_wn.jpg", "m", "2026", ""],
  ["Chorki", "Domm", "https://image.chorkicdn.com/uploads/images/2026/05/20/posters_c82d86a83546c4b7a80d182cf293cea4_goplay_800x1200_wn.jpg", "m", "2026", ""],
  ["Chorki", "Cha Gorom", "https://image.chorkicdn.com/uploads/images/2026/04/13/posters_5383702cd1c0acdf5bcc554032d265be_goplay_800x1200_wn.jpg", "m", "2026", ""],
  ["Chorki", "Cactus", "https://image.chorkicdn.com/uploads/images/2026/03/17/posters_1923d4beb0a591380998bd3eaf12f6b4_goplay_800x1200_wn.jpg", "s", "2026", ""],
  ["Chorki", "Meu", "https://image.chorkicdn.com/uploads/images/2026/03/04/posters_c542edf9ec9e3d4f161bca1eb02ce7f7_goplay_800x1200_wnjpg.jpeg", "m", "2026", ""],
  ["Chorki", "Dimlight", "https://image.chorkicdn.com/uploads/images/2025/12/10/posters_128385f7e0ed33cfa3cd8e7c1314b41a_goplay_800_1200.jpg", "m", "2025", ""],
  ["Chorki", "Tomar Jonno Mon", "https://image.chorkicdn.com/uploads/images/2026/01/20/posters_33e2c70db74d17f8b6ebb11b69818d19_goplay_800_1200.jpg", "m", "2025", ""],
  ["Chorki", "Utshob", "https://image.chorkicdn.com/uploads/images/2025/08/06/posters_597d9936fa3a7063c5fb1b0420b85696_goplay_800x1200.jpg", "m", "2025", ""],
  ["Chorki", "Deyaler Desh", "https://image.chorkicdn.com/uploads/images/2025/07/16/posters_396e3485111b508f541ba03b9d3eb716_goplay_800_1200.jpg", "m", "2025", ""],
  ["Chorki", "Daagi", "https://image.chorkicdn.com/uploads/images/2025/06/05/posters_819d5cec8a66473df474b876c45b094f_goplay_800_1200.jpg", "m", "2025", ""],
  ["Chorki", "Borbaad", "https://image.chorkicdn.com/uploads/images/2025/06/05/posters_86b05b95ad43e9ba098937a6838ca213_goplay_800_1200.jpg", "m", "2025", ""],
  ["Chorki", "Chokkor 302", "https://image.chorkicdn.com/uploads/images/2025/06/05/posters_9a5f77a44b0f7e9eb00c22a93fecddea_goplay_800_1200.jpg", "m", "2025", ""],
  ["Chorki", "Insaaf", "https://image.chorkicdn.com/uploads/images/2025/09/03/posters_02c79d1367f3123ef9c6c8ee0a600315_goplay_800_1200.jpg", "m", "2025", ""],
  ["Chorki", "Dui Shaw", "https://image.chorkicdn.com/uploads/images/2024/12/18/posters_9ab2b61b048a1952d3197bddc7dca64c_goplay_800x1200_wn.jpg", "s", "2024", ""],
  ["Chorki", "Little Miss Chaos", "https://image.chorkicdn.com/uploads/images/2025/10/08/posters_d15c434b34ea701e9699cd84dd7e423a_goplay_800_1200.jpg", "m", "", ""],
  ["Chorki", "Taandob", "https://image.chorkicdn.com/uploads/images/2025/08/06/posters_31215d9e60cd7028d29591387e6c45a7_goplay_800_1200.jpg", "m", "", ""],
  ["Chorki", "Jongli", "https://image.chorkicdn.com/uploads/images/2025/06/05/posters_74ea14e6bc994031584d00f841b785ba_goplay_800_1200.jpg", "m", "", ""],
  ["Chorki", "Unish20", "https://image.chorkicdn.com/uploads/images/2024/06/27/posters_9d13a55368bae8e8adfba39381ccd782_goplay_unish20_poster_portrait_vertical_with_mnemonic_800x1200.jpg", "m", "", ""],
  ["Chorki", "Gulmohor", "https://image.chorkicdn.com/uploads/images/2025/05/14/posters_64be523e34bf6ca18ed4698f73195278_goplay_800_1200.jpg", "s", "2025", ""],
  ["Chorki", "Kaalpurush", "https://image.chorkicdn.com/uploads/images/2024/07/09/posters_b098e503153dad15df47a8e5e7883878_goplay_kalpurush_poster_portrait_vertical_with_mnemonic_800x1200.jpg", "s", "2024", ""],
  ["Chorki", "Syndicate", "https://image.chorkicdn.com/uploads/images/2024/06/26/posters_6b34808dd340a2f0d971677034f62b63_goplay_syndicate_poster_portrait_vertical_with_mnemonic_800x1200.jpg", "s", "2022", ""],
  ["Chorki", "Guti", "https://image.chorkicdn.com/uploads/images/2024/07/09/posters_98ec11579775efd639f4d81f5664cbbb_goplay_guti_poster_portrait_vertical_with_mnemonic_800x1200.jpg", "s", "2023", ""],
  ["Chorki", "MERCULES", "https://image.chorkicdn.com/uploads/images/2024/07/09/posters_348717b0c32f3ed7ca2864f387e533e8_goplay_mercules_poster_portrait_vertical_with_mnemonic_800x1200.jpg", "s", "2023", ""],
  ["Chorki", "Adhunik Bangla Hotel", "https://image.chorkicdn.com/uploads/images/2024/10/30/posters_8b2b82ec6a2b3c3673dacc7000db0086_goplay_800x1200.jpg", "s", "2024", ""],
  ["Bongo", "Bachelor Point", "https://cdn.bongo-solutions.com/919f93a7-400e-4149-a70d-204beb589074/content/f30942b3-7bcd-43b6-b713-fa4c12e66f61/c4356148-75d9-425f-835e-9411130cdd2c.jpg", "s", "", ""],
  ["Bongo", "Shot Boot Three - Char Bicchu ar Max", "https://cdn.bongo-solutions.com/919f93a7-400e-4149-a70d-204beb589074/content/eab627f3-1598-41f7-b18f-fa0e3b3817f8/e5bb60c4-5541-4c0a-89a4-0aff3f809d13.jpg", "s", "", ""],
  ["Bongo", "Khunsuti", "https://cdn.bongo-solutions.com/919f93a7-400e-4149-a70d-204beb589074/content/6d7211df-2720-45d2-94bd-cde8e6170cac/5e399d54-0bf2-42a3-b39a-41f884ba3b91.jpg", "s", "", ""],
  ["Bongo", "Look A Like", "https://cdn.bongo-solutions.com/919f93a7-400e-4149-a70d-204beb589074/content/b41fcef1-a8fd-4037-8bdd-3b4853282096/6bea9ba3-ec02-469f-8d6a-5a7a7e70251d.jpg", "s", "", ""],
  ["Bongo", "Sultan Salahuddin Ayyubi", "https://cdn.bongo-solutions.com/919f93a7-400e-4149-a70d-204beb589074/content/78909e07-c19a-417a-82e1-9514dca6744f/6b27759a-5c4b-41ef-b4ec-3409d151a2c2.jpg", "s", "", ""],
  ["Bongo", "Jackpot", "https://cdn.bongo-solutions.com/abfea462-f64d-491e-9cd9-75ee001f45b0/content/55265887-e154-45f1-9329-37f6b7242cb8/82e98b09-413e-4daf-b12c-604cfef1f03e.jpg", "s", "", ""],
  ["Bongo", "Nextdoor Neighbor", "https://cdn.bongo-solutions.com/919f93a7-400e-4149-a70d-204beb589074/content/28a8a4a8-bd46-4a71-9984-4f8bd19bf913/a46b15d3-d3c1-44c9-94da-de2b2e2a7997.jpg", "s", "", ""],
  ["Bongo", "Girls Squad", "https://cdn.bongo-solutions.com/abfea462-f64d-491e-9cd9-75ee001f45b0/content/c068675f-e03d-42e8-aff1-cbee12ba3554/430eb920-de16-4962-a9d2-20a70d0d9d9f.jpg", "s", "", ""],
  ["Bongo", "Family Feud", "https://cdn.bongo-solutions.com/919f93a7-400e-4149-a70d-204beb589074/content/d1f40df6-28ca-4e63-a6b7-3ed83d64f270/697ed36e-0996-4fdd-a6dd-53329cba664b.png", "s", "", ""],
  ["Bongo", "Deiva Thirumagal - Nilar Baba", "https://cdn.bongo-solutions.com/919f93a7-400e-4149-a70d-204beb589074/content/ec83a305-d2ee-427d-81bb-54d068bda589/04b5df7c-0111-4024-abaa-a09c0e07ebb9.jpg", "s", "", ""],
  ["Bongo", "Master", "https://cdn.bongo-solutions.com/919f93a7-400e-4149-a70d-204beb589074/content/4bb2c0ec-9a32-4096-bc37-e86e1792484c/beef56a6-be58-40e4-8939-3e4d68970ea5.jpg", "s", "", ""],
  ["Bongo", "Antarjal", "https://cdn.bongo-solutions.com/abfea462-f64d-491e-9cd9-75ee001f45b0/content/0128b895-82df-404d-9902-20dfd5628bca/d7c4607d-3d79-4167-a81b-1d950e56d5ca.jpg", "s", "", ""],
  ["Bongo", "Puff Daddy", "https://cdn.bongo-solutions.com/abfea462-f64d-491e-9cd9-75ee001f45b0/content/e663e8c4-a946-409e-8602-76d92ed24568/2d7e4d11-468d-4ef1-9120-5128b3901701.jpg", "s", "", ""],
  ["Toffee", "Survivor", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/gDCW_6EBmgCY3StDhU9t/posters/2da1acea-c3a4-4913-b9e6-181792e1eb60.png", "m", "2015", "Framed for a terrorist bombing in London, a US embassy officer goes on the run from a ruthless assassin while racing to clear her name and prevent a devastating attack on New York."],
  ["Toffee", "The Raid", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/gzCW_6EBmgCY3StDsk9h/posters/5ef3879d-0747-40a8-80cf-6cfb4e8612ed.png", "m", "2026", "After a drug raid goes wrong and her undercover partner dies, an anti-narcotics officer follows crucial evidence to dismantle a dangerous drug trafficking network and bring criminals to justice.."],
  ["Toffee", "Alag", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/doYbP6EBJIOHmUel_kXr/posters/04d47c68-1a95-4946-8aa0-c336e000aa67.jpeg", "m", "2006", "A boy named Tejas has some superpowers who lives in a bolthole all his life. He has to come out of it and face the world after his father's death. The only contact with another human he had was his fa"],
  ["Toffee", "Deewaar", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/qNYIP6EBalKyvLQI3bwO/posters/7be9ea7b-bcad-4956-ab34-70537ed8edb8.png", "m", "1975", "Deewaar' presents the story of a mother and her two sons, who make different choices in life. While the elder son Vijay joins the underworld, the younger brother Ravi becomes a police officer. As fate"],
  ["Toffee", "Maine Pyar Kiya", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/99ZiP6EBalKyvLQIEd2z/posters/90b19eb7-f31a-45a4-b6ed-ce35a30680ce.jpeg", "m", "1989", "Kishan Kumar Choudhary and Karan were best friends. Kishen Kumar becomes a rich businessman whereas, Karan remains a humble diesel mechanic. Karan leaves his young daughter Suman at Kishan Kumar's hou"],
  ["Toffee", "Paisa Paisa", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/TtZGP6EBalKyvLQIVtQt/posters/6d8701bd-5ebd-41d6-9bef-b6646d5232aa.jpeg", "m", "2016", "Rajiv falls into a trap and urgently needs some money. He calls his friend Ajay for some help but Ajay himself is dealing with a lot of issues. Will Ajay be able to help Rajiv get out of this trap?"],
  ["Toffee", "Auzaar", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/PtZaP6EBalKyvLQIjNvJ/posters/11cf7b92-f929-4f0d-a5b5-5edcd0b7a356.png", "m", "1997", "Two inseparable friends, Yash Thakur (Sanjay Kapoor) and Suraj Prakash (Salman Khan) go their separate ways after completing their education. While Yash takes over his father’s business that discreetl"],
  ["Toffee", "Bemisal", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/_9bxPqEBalKyvLQIIrWf/posters/ebf4abab-70d7-43bf-9f49-ede47bebaaf4.jpeg", "m", "1982", "Sudhir (Amitabh Bachchan) is an orphan who resorts to petty thieving when he loses his family. A magistrate then adopts him and raises him alongside his own son, Prashant (Vinod Mehra). The boys grow "],
  ["Toffee", "The Dark Heaven", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/82878/posters/21ac144c-412e-40bb-8c8d-ab6acb05de9e.png", "m", "2026", "A new police inspector investigates mysterious deaths that strike the hill village of Mekkarai every seven years in June, uncovering secrets hidden beneath its deep-rooted beliefs."],
  ["Toffee", "SP Chauhan: A Struggling Man", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/UNYbP6EBalKyvLQIEcQM/posters/7a9d9336-2dc2-4d1f-9db2-4be18581188d.jpeg", "m", "2019", "SP Chauhan is a biopic that traces the remarkable journey from poverty to the prosperity of a heroic social worker of Haryana, Thakur Satpal Chauhan, who braved adverse social conditions to promote wo"],
  ["Toffee", "Saroj Ka Rishta", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/l9YwP6EBalKyvLQIqsqK/posters/34d3074f-ac65-4e5c-8d12-49f17dd5a2ae.jpeg", "m", "2022", "To win the love of her childhood sweetheart Vikram and to get rid of her obesity, Saroj decides to undergo a body transformation. However, things take a turn when Vikram lands up in Ghaziabad from Can"],
  ["Toffee", "Revolver Rani", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/NNY6P6EBalKyvLQIwM8i/posters/f7c32ab3-742e-4f77-8aaf-68afbfc4b815.jpeg", "m", "2014", "Alka Singh, a formidable political leader, confronts her enemies after they kidnap her lover, Rohan Mehra. However, she fights back to rescue him and challenge those who dare to threaten her."],
  ["Toffee", "Pyaar Ishq Aur Possession", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/KNY0P6EBalKyvLQIQMy_/posters/e32095a0-33dd-4891-9903-94713ae2d19e.jpeg", "m", "2024", "A gifted painter Lakshya's married life with Palak has lost its spark. Palak's ever increasing desire for a luxurious lifestyle constantly contradicts Lakshya's simple way of living. It is at this roc"],
  ["Toffee", "One Day: Justice Delivered", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/GIYmP6EBJIOHmUeljUZ_/posters/cbecb15e-489d-43da-8436-1e766e52e301.jpeg", "m", "2019", "After Judge Tyagi retires, certain people go missing mysteriously. Things get complicated when crime branch officer Rathi investigates the cases and makes shocking revelations."],
  ["Toffee", "Pepper Chicken", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/j4YrP6EBJIOHmUeliEdY/posters/ed595a4f-fa49-4be5-8c1d-542691fb20f5.jpeg", "m", "2020", "The night before her wedding, RJ Vaidehi leaves her office late and befriends her cab driver. It's the last day of her job and she's on her way to a different city to get married. Veidehi and her driv"],
  ["Toffee", "Housefull 2", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/5NYzP6EBalKyvLQIp8tk/posters/e5c56c4a-88b5-4bdd-bc3c-f0cbfa37ec8a.png", "m", "2012", "Four fathers who are all sworn enemies, try to marry their daughter the son of a tycoon called Jolly. But when the real Jolly appears, there's a house full of confusion."],
  ["Toffee", "Zila Ghaziabad", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/qNYzP6EBalKyvLQIasuP/posters/0985da0b-6849-4ee6-aac5-cf0cd49a9c4d.jpeg", "m", "2013", "'Action film based on true events in Ghaziabad. Story of gang war between two rivals Fauji (Arshad Warsi) and Satbir Singh (Vivek Oberoi). A corrupt cop, Pritam Singh (Sanjay Dutt), is sent to restore"],
  ["Toffee", "Welcome", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/ZoYoP6EBJIOHmUelw0aH/posters/b97f1f07-7969-43fa-9a00-90a26bfbb397.jpeg", "m", "2007", "Uday and Majnu want to get their beautiful sister Sanjana to get married. Nobody is ready to marry her, as no one wants ro be associated with a family of dons. On the other hand Dr Ghungroo is on a hu"],
  ["Toffee", "Welcome Wedding", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/NdY0P6EBalKyvLQIWMz1/posters/5f5d00c8-e27a-4b1c-a611-203fb65f0375.jpeg", "m", "2024", "Daljit Khurana (Darshan Jariwala), a wealthy but stingy widower wants his son, Prem (Sahil Kohli), to join him in his business in order to reduce the work pressure on him. However, Prem has his own se"],
  ["Toffee", "Tedhi Medhi Kahaniyaan", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/8dYxP6EBalKyvLQIWMqx/posters/4649f4c5-89b5-4cf5-a830-f94f14861020.jpeg", "m", "2023", "Two woke millennials, pressured by their family, agree to give a chance to arrange marriage. Things start moving fast but a twist reveals the hypocrisy of the woke millennials"],
  ["Toffee", "Shakeela", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/uIYzP6EBJIOHmUelx0h4/posters/f4dccda4-69fb-4c9d-92ff-98b04d270218.png", "m", "2020", "Inspired by a true story, ‘Shakeela’ is a biopic of the adult south Indian actress, chronicling her life - from her humble beginnings at a small town in south India to the highs and lows of her eventf"],
  ["Toffee", "Ankhon Dekhi", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/4tYOP6EBalKyvLQIqb-7/posters/0c0927e8-9a14-4bbf-b049-42009e54b189.jpeg", "m", "2014", "‘Ankhon Dekhi’ is a story of Bauji (Sanjay Mishra), a 55-year-old man who lives with his joint family crammed in a small house. When an apparent well-wisher complains about Bauji's daughter having an "],
  ["Toffee", "Chameli", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/wNY5P6EBalKyvLQIpc6M/posters/00615b55-2b21-49a6-bb52-fd315a7de610.png", "m", "2003", "Aman Kapoor, an investment banker, and Chameli, a prostitute, form a bond while finding shelter during the monsoon. He decides to free her from her pimp as his outlook to life changes after he meets h"],
  ["Toffee", "Mumbai Matinee", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/PtY6P6EBalKyvLQI1s8_/posters/412761dd-36b5-4a37-ba74-393617d59085.jpeg", "m", "2003", "Debu, a 32-year-old advertising agent, enlists Baba Hindustani to help him lose his virginity. However, things take a turn when he meets Nitin Kapoor, a sleazy filmmaker."],
  ["Toffee", "Mother", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/hdZqP6EBalKyvLQI9eD2/posters/ad5e2649-17ad-4645-ae49-b073fd89f692.jpeg", "m", "1999", "Asha is impregnated by one of the three men she has an affair with. She moves to Mauritius with her daughter Jiya to start a new life but her past soon catches up with her, leaving her in a hilarious "],
  ["Toffee", "Bow Barracks Forever", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/btY7P6EBalKyvLQIW8_U/posters/890efb06-0f82-4a37-8274-8f40a6f51489.jpeg", "m", "2004", "A structure formerly used as military barracks becomes home to many families, the majority of which are Anglo Indians. Their crumbling lives are aptly reflected in the state of their ramshackle homes."],
  ["Toffee", "Naatak", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/vIZjP6EBJIOHmUelN1Dt/posters/99e18462-6865-4466-9ef9-c2c42773c351.jpeg", "m", "1975", "Asha requests her best friend to impersonate her in front of a man she was bethroted when she was young. Asha wants her prospective groom Suresh to cancel their marriage because she already loves anot"],
  ["Toffee", "Project Marathwada", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/IoYmP6EBJIOHmUelyUZ8/posters/3fbf3ffd-b5a8-42f8-b207-358dfc92a04d.jpeg", "m", "2016", "A poor old indebted farmer from Maharashtra named Tukaram is grief-stricken when his son commits suicide due to the failing crops and their worsening financial situation. The dumb-founded villagers, a"],
  ["Toffee", "Firaaq", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/0tYZP6EBalKyvLQIT8NV/posters/0e1bbaf7-75ff-42b9-9932-8667d02d5704.jpeg", "m", "2009", "Inspired from the 2002 violence in Gujarat, this drama follows the lives of different people directly or indirectly affected by the riots, from a compassionate woman in an orthodox Gujarati family liv"],
  ["Toffee", "Bollywood Calling", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/ZdY7P6EBalKyvLQIRc9A/posters/f402c674-6b5a-4202-b5e3-a2027b731fc5.jpeg", "m", "2001", "Patrick Stormaire, an ill, alcoholic American film director sets out to make a Bollywood movie. However, when he arrives in India, he learns that the script is yet to be written."],
  ["Toffee", "Adrishya", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/74YtP6EBJIOHmUellUcD/posters/befc6332-732b-4eb9-8fee-82a5175d6124.jpeg", "m", "2018", "Adrishya is an emotional thriller which explores the intricacies of parenting a child. An outing of a family at their palatial summer home turns into a nightmare, as they battle supernatural forces an"],
  ["Toffee", "John Day", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/ktYQP6EBalKyvLQIDsBB/posters/0fd22be1-3024-446d-8213-9e10a30ef79b.jpeg", "m", "2013", "A righteous mild-mannered bank manager John Day (Naseeruddin Shah) is devastated when his daughter is found dead, after getting caught in a forest fire while on a camping trip with her boyfriend at a "],
  ["Toffee", "Bheja Fry -2", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/vYYXP6EBJIOHmUelZ0QK/posters/3c0d2012-f106-41a0-a4e0-a1923de0af52.jpeg", "m", "", ""],
  ["Toffee", "Dirilis Ertugrul", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/ftPuMJUBm1RY_In7z1KK/posters/9002f5e2-334e-4536-925b-cab4f4695655.png", "s", "", ""],
  ["Toffee", "The Spanish Princess", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/LdNURpUBm1RY_In7VmTO/posters/bef1899a-30f7-4c6b-9b45-04039c54ac2c.png", "s", "", ""],
  ["Toffee", "Black Mafia Family", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/CtNlRpUBm1RY_In79WjS/posters/5f041878-c785-4df7-9068-891961abf62e.png", "s", "", ""],
  ["Toffee", "Minus One : New Chapter", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/toffee/posters/d7d1a5a8-bdab-49a3-a0da-6494af776a9e.jpeg", "s", "", ""],
  ["Toffee", "Django", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/e9NeRpUBm1RY_In7vGZA/posters/9ab078e9-84e9-42ca-8bfa-383d64d01b0e.png", "s", "", ""],
  ["Toffee", "Jugaadistan", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/77930-S1/posters/d09dd38a-e4ac-4629-ba78-5116b54da8b2.jpg", "s", "", ""],
  ["Toffee", "Sherlock", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/6VbA_p4Bpp_5Ae2CIQAN/posters/cf710591-9b89-46fd-81b5-5be4f0b77a31.png", "s", "", ""],
  ["Toffee", "Deal or No Deal Island", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/77507-S1/posters/210f11bf-f94f-4394-a516-a48d0de4585f.jpg", "s", "", ""],
  ["Toffee", "Shining Vale", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/FtNhRpUBm1RY_In7xWcb/posters/6eac9e61-cec2-47d2-a480-8c9e5a6457d0.png", "s", "", ""],
  ["Toffee", "This Is Not a Murder Mystery", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/78080-S1/posters/efdc4f8f-1a53-4f2a-b7b8-965bfa807afd.jpg", "s", "", ""],
  ["Toffee", "Rematch", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/toffee/posters/a0b999c9-f3a2-4315-8ccf-c398a5af7a39.jpg", "s", "", ""],
  ["Toffee", "Paris Has Fallen", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/aFbe_p4Bpp_5Ae2CKgK3/posters/28744602-6f9d-4d39-9a03-fb4036b617e1.png", "s", "", ""],
  ["Toffee", "Kurulus Osman", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/SSADy5gBEef-9-uV3MUk/posters/ac5f45b8-3b44-43c1-a01e-43b94eefe2ca.png", "s", "", ""],
  ["Toffee", "Power Book II: Ghost", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/toffee/posters/1a70daa7-28c5-44d2-a3df-874faf8998e3.jpeg", "s", "", ""],
  ["Toffee", "Vigil", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/77673-S1/posters/87eb0170-58fc-4f8d-9ad9-08fcf99aeedb.jpg", "s", "", ""],
  ["Toffee", "The Brave", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/77663-S1/posters/f8cae1b7-76c5-4941-87ab-9efc467609d7.jpg", "s", "", ""],
  ["Toffee", "Schitt's Creek", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/7z8ZRp8BI4iScXx9butw/posters/a9389175-9ed4-4c56-aef7-bc60ef950c5d.png", "s", "", ""],
  ["Toffee", "A Beautiful Obsession", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/79475-S1/posters/ffb27fc2-b7ac-4a4d-bf55-2ed3b0cbaf48.jpg", "s", "", ""],
  ["Toffee", "The Suspect", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/77669-S1/posters/e2f09239-40bb-4400-a03b-7c332516f44d.jpg", "s", "", ""],
  ["Toffee", "Curfew", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/77567-S1/posters/7aee3d4b-962e-4326-9132-f2a0a1ad39d4.jpg", "s", "", ""],
  ["Toffee", "No Man's Land", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/77648-S1/posters/7cfac9ec-512f-4f1d-8b56-51c15d0066ec.jpg", "s", "", ""],
  ["Toffee", "The Hack", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/77667-S1/posters/394cf5b2-b5ea-41fd-88b5-647905c43f10.jpg", "s", "", ""],
  ["Toffee", "Code of Silence", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/77796-S1/posters/bc71cc9a-263a-43ea-9c3d-473ac5088a67.jpg", "s", "", ""],
  ["Toffee", "Conflict", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/zuU5AZ8Bz8aXWM5igZLC/posters/1f698ed9-3135-4a08-890f-c0141769d1a7.png", "s", "", ""],
  ["Toffee", "Spartacus", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/78124-S1/posters/06791cea-ca01-42f1-9294-865e017cec18.jpg", "s", "", ""],
  ["Toffee", "Next of Kin", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/77675-S1/posters/a811e3ae-bdf2-452b-b470-a3bf913b6b38.jpg", "s", "", ""],
  ["Toffee", "Half Man", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/YeMjRp8BwGRsZ_KACdY5/posters/f28c17d5-0af1-4540-8b30-ff04d44d956f.png", "s", "", ""],
  ["Toffee", "The Serpent Queen", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/v61YRpUBrjBfS2_RH6Wm/posters/2cdc51f3-c14c-494a-97d2-5d4588693425.png", "s", "", ""],
  ["Toffee", "The Sentinels", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/MeMiRp8BwGRsZ_KAZtYi/posters/6d8fdd2d-3d73-4e97-a0f7-1f8bade0fb4f.png", "s", "", ""],
  ["Toffee", "The Guest", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/77666-S1/posters/25764c3f-4763-4afb-9e78-2618d9e6b733.jpg", "s", "", ""],
  ["Toffee", "Descendants of the Sun", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/Tq8RgJYBrjBfS2_RVIKz/posters/273262da-e87a-4ab3-95cf-f467710fe7e6.png", "s", "", ""],
  ["Toffee", "Heated Rivalry", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/77574-S1/posters/6b59aada-f712-4abd-85da-4e278685804e.jpg", "s", "", ""],
  ["Toffee", "Late Bloomer", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/77580-S1/posters/95932919-289a-41d1-b339-1fa362bca952.jpg", "s", "", ""],
  ["Toffee", "Wipeout USA", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/yVhFAZ8B__R-EhRPufo9/posters/f9605052-05cd-424a-bc0c-ee19342a0e4d.png", "s", "", ""],
  ["Toffee", "Dr. Death", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/77702-S1/posters/602f7911-ad24-4053-9b47-f55374227abe.jpg", "s", "", ""],
  ["Toffee", "P.O.W. Bandi Yuddh Ke", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/77650-S1/posters/abb37a23-bbbf-4850-8d78-c5b02becb019.jpg", "s", "", ""],
  ["Toffee", "Love Island UK 10", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/Ga1WRpUBrjBfS2_RCaSf/posters/8231823f-802b-465e-8c61-4c665f69a257.png", "s", "", ""],
  ["Toffee", "House Full", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/GNJv9JQBm1RY_In7k8i2/posters/7928456c-cde9-4808-8de7-a67a4040eb24.png", "s", "", ""],
  ["Toffee", "Graduate", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/E9Jv9JQBm1RY_In7k8i2/posters/5321405f-7ded-4e9c-b960-2069a461c36b.png", "s", "", ""],
  ["Toffee", "Badmaish Polapan", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/99I19pQBm1RY_In7GMy3/posters/0fe3e08a-0a18-4ed0-ba34-a7ab8c891f27.png", "s", "", ""],
  ["Toffee", "Shonkho Bash", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/FtJv9JQBm1RY_In7k8i2/posters/fe220eb0-49c1-41b5-95da-16f543e1847f.png", "s", "", ""],
  ["Toffee", "Kacher Jibon", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/UM05HpYBtpl-Sbt7B593/posters/0485ee82-b510-4ba2-a3cb-166d2502c261.png", "s", "", ""],
  ["Toffee", "Gulshan Avenue", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/G9Jv9JQBm1RY_In7k8i2/posters/ab671132-de52-4df4-826e-c810e8a10bff.png", "s", "", ""],
  ["Toffee", "Roilo Baki Dosh", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/1tIg9ZQBm1RY_In7z8qy/posters/b53f5dc7-96d6-4940-8059-b08504fb5fe3.png", "s", "", ""],
  ["Toffee", "Bibaho Ovijan", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/LdJv9JQBm1RY_In7k8i2/posters/44d55cec-dbf9-4bb0-9aca-0795acba6999.png", "s", "", ""],
  ["Toffee", "Bad Ass", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/9tI19pQBm1RY_In7GMy3/posters/7f5a629e-6eeb-4684-b438-05a9dbb9c4dd.png", "s", "", ""],
  ["Toffee", "Kokhono Ajante", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/DiT99JwBEef-9-uVMUSz/posters/b064d23e-873a-4154-ac6d-cbe391166898.png", "s", "", ""],
  ["Toffee", "Ghugur Basa", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/HtJv9JQBm1RY_In7k8i2/posters/5db44f8e-b464-455c-811a-c415d6cedbae.png", "s", "", ""],
  ["Toffee", "Kabul", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/HB_vIJgBEef-9-uVaPwc/posters/83b38f5c-3400-46a7-aa23-7daa685bae84.png", "s", "", ""],
  ["Toffee", "Four Years Later", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/77703-S1/posters/37bb155f-b693-4b8a-ac67-a8b8a155f147.jpg", "s", "", ""],
  ["Toffee", "Minus One", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/WK3gKJUBrjBfS2_RMYgE/posters/4484a9bf-70a9-4ac6-92cc-2f08e89c367e.png", "s", "", ""],
  ["Toffee", "I Am Not a Robot", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/toffee/posters/b071a142-af8c-418c-a65d-5db2ba5e730f.jpg", "s", "", ""],
  ["Toffee", "Yaga", "https://assets-prod.services.toffeelive.com/w_480,q_75,f_webp/tC-Bt6EBmgCY3StD88jw/posters/094cd346-f9f2-4e1f-b11f-d858f8a757ce.png", "s", "", ""],
  ["Klikk", "21.4", "https://www.klikk.tv/uploads/sh/IMG1795002091.jpg", "s", "", ""],
  ["Klikk", "Amanush", "https://www.klikk.tv/uploads/sh/IMG1792063522.jpg", "s", "", ""],
  ["Klikk", "Cafe House 2.0", "https://www.klikk.tv/uploads/sh/IMG1787910648.jpg", "s", "", ""],
  ["Klikk", "Virginpur", "https://www.klikk.tv/uploads/sh/IMG1791029088.jpg", "s", "", ""],
  ["Klikk", "Detective Charulata", "https://www.klikk.tv/uploads/sh/IMG1794990536.jpg", "s", "", ""],
  ["Klikk", "Katakuti 2", "https://www.klikk.tv/uploads/sh/IMG1787988234.jpg", "s", "", ""],
  ["Klikk", "Debi", "https://www.klikk.tv/uploads/sh/IMG1787120631.jpg", "s", "", ""],
  ["Klikk", "Tilottoma", "https://www.klikk.tv/uploads/mv/IMG1787039364.webp", "m", "", ""],
  ["Klikk", "Mahanayak Uttam Kumar (The Metro Station)", "https://www.klikk.tv/uploads/mv/IMG1790664011.jpg", "m", "", ""],
  ["Klikk", "Shaktirupenn...", "https://www.klikk.tv/uploads/sh/IMG1782281205.jpg", "s", "", ""],
  ["Klikk", "Bishakto Manush", "https://www.klikk.tv/uploads/mv/IMG1787641791.jpg", "m", "", ""],
  ["Klikk", "Professor Sengupta", "https://www.klikk.tv/uploads/sh/IMG1785927537.jpg", "s", "", ""],
  ["Klikk", "Ulto Rajar Desh", "https://www.klikk.tv/uploads/mv/IMG1782393272.jpg", "m", "", ""],
  ["Klikk", "Aarshikathan", "https://www.klikk.tv/uploads/mv/IMG1784891837.jpg", "m", "", ""],
  ["Klikk", "@Followers", "https://www.klikk.tv/uploads/sh/IMG1782720035.jpg", "s", "", ""],
  ["Klikk", "Bini Sutar Taan", "https://www.klikk.tv/uploads/mv/IMG1786624813.jpg", "m", "", ""],
  ["Klikk", "An Unfinished Story (Chapter-2)", "https://www.klikk.tv/uploads/mv/IMG1785474515.jpg", "m", "", ""],
  ["Klikk", "Milkshake Murders", "https://www.klikk.tv/uploads/sh/IMG1786519850.jpg", "s", "", ""],
  ["Klikk", "Love Prem Reloaded", "https://www.klikk.tv/uploads/mv/IMG1761722850.jpg", "m", "", ""],
  ["Klikk", "Honeymoon", "https://www.klikk.tv/uploads/sh/IMG1782732052.jpg", "s", "", ""],
  ["Klikk", "Bear Lagna", "https://www.klikk.tv/uploads/mv/IMG1783582785.jpg", "m", "", ""],
  ["Klikk", "Antaranga", "https://www.klikk.tv/uploads/mv/IMG1783581864.jpg", "m", "", ""],
  ["Klikk", "Baba Taraknath", "https://www.klikk.tv/uploads/mv/IMG1603434054.jpg", "m", "", ""],
  ["Klikk", "Abak Prithibi", "https://www.klikk.tv/uploads/mv/IMG1787207155.jpg", "m", "", ""],
  ["Klikk", "Byabodhan", "https://www.klikk.tv/uploads/mv/IMG1710486355.jpg", "m", "", ""],
  ["Klikk", "Chowringhee", "https://www.klikk.tv/uploads/mv/IMG1786944712.jpg", "m", "", ""],
  ["Klikk", "Ekai Eksho", "https://www.klikk.tv/uploads/mv/IMG1603702980.jpg", "m", "", ""],
  ["Klikk", "Bidhilipi", "https://www.klikk.tv/uploads/mv/IMG1783582846.jpg", "m", "", ""],
  ["Klikk", "Aakrosh", "https://www.klikk.tv/uploads/mv/IMG1789026622.jpg", "m", "", ""],
  ["Klikk", "Hirak Jayanti", "https://www.klikk.tv/uploads/mv/IMG1772273538.jpg", "m", "", ""],
  ["Klikk", "Badla", "https://www.klikk.tv/uploads/mv/IMG1783582739.jpg", "m", "", ""],
  ["Klikk", "Sesh Pratiksha", "https://www.klikk.tv/uploads/mv/IMG1785153704.jpg", "m", "", ""],
  ["Klikk", "Puja", "https://www.klikk.tv/uploads/mv/IMG1773469537.jpg", "m", "", ""],
  ["Klikk", "Sindur Khela", "https://www.klikk.tv/uploads/mv/IMG1736315075.jpg", "m", "", ""],
  ["Klikk", "Abhiman", "https://www.klikk.tv/uploads/mv/IMG1690182035.jpg", "m", "", ""],
  ["Klikk", "Asol Nakol", "https://www.klikk.tv/uploads/mv/IMG1777705622.jpg", "m", "", ""],
  ["Klikk", "Aparajitaa - An Unspoken Relationship", "https://www.klikk.tv/uploads/mv/IMG1781938603.jpg", "m", "", ""],
  ["Klikk", "Bohomaan", "https://www.klikk.tv/uploads/mv/IMG1784540940.jpg", "m", "", ""],
  ["Klikk", "Simul Parul", "https://www.klikk.tv/uploads/mv/IMG1708426533.jpg", "m", "", ""],
  ["Klikk", "Sonar Pathar Bati", "https://www.klikk.tv/uploads/mv/IMG1604398229.jpg", "m", "", ""],
  ["Klikk", "Raatporir Rupkatha", "https://www.klikk.tv/uploads/mv/IMG1779194893.jpg", "m", "", ""],
  ["Klikk", "Sonar Kella", "https://www.klikk.tv/uploads/mv/IMG1783150988.jpg", "m", "", ""],
  ["Klikk", "Turuper Tass", "https://www.klikk.tv/uploads/mv/IMG1786535452.jpg", "m", "", ""],
  ["Klikk", "Padma Nadir Majhi", "https://www.klikk.tv/uploads/mv/IMG1795592149.jpg", "m", "", ""],
  ["Klikk", "Sheser Golpo", "https://www.klikk.tv/uploads/mv/IMG1787663425.jpg", "m", "", ""],
  ["Klikk", "Kadambari Aajo", "https://www.klikk.tv/uploads/mv/IMG1787811027.jpg", "m", "", ""],
  ["Klikk", "Olpo Holeo Sotti", "https://www.klikk.tv/uploads/mv/IMG1787034008.webp", "m", "", ""],
  ["Klikk", "Bijoya Dashami", "https://www.klikk.tv/uploads/mv/IMG1782452410.jpg", "m", "", ""],
  ["Klikk", "Bhoy Peo Na", "https://www.klikk.tv/uploads/mv/IMG1788767223.jpg", "m", "", ""],
  ["Klikk", "Nana Hee", "https://www.klikk.tv/uploads/mv/IMG1786947778.jpg", "m", "", ""],
  ["Klikk", "Subho Muharat", "https://www.klikk.tv/uploads/mv/IMG1773469305.jpg", "m", "", ""],
  ["Klikk", "Dosar", "https://www.klikk.tv/uploads/mv/IMG1785914251.jpg", "m", "", ""],
  ["Klikk", "Sleelatahanir Pore", "https://www.klikk.tv/uploads/mv/IMG1784533936.jpg", "m", "", ""],
  ["Klikk", "Tritiyo", "https://www.klikk.tv/uploads/mv/IMG1782455033.jpg", "m", "", ""],
  ["Klikk", "Bhalobasar Galpo", "https://www.klikk.tv/uploads/mv/IMG1790144649.jpg", "m", "", ""],
  ["Klikk", "Unishe April", "https://www.klikk.tv/uploads/mv/IMG1790668980.jpg", "m", "", ""],
  ["Klikk", "Borfi", "https://www.klikk.tv/uploads/mv/IMG1782458911.jpg", "m", "", ""],
  ["Klikk", "NH6", "https://www.klikk.tv/uploads/sh/IMG_L1778333288.jpg", "s", "", ""],
  ["Klikk", "Chick Flick", "https://www.klikk.tv/uploads/sh/IMG_L1769839835.jpg", "s", "", ""],
  ["Klikk", "#BHAGAR", "https://www.klikk.tv/uploads/sh/IMG_L1747991058.jpg", "s", "", ""],
  ["Klikk", "Prankenstein", "https://www.klikk.tv/uploads/sh/IMG_L1769780556.jpg", "s", "", ""],
  ["Klikk", "Benudar Tension", "https://www.klikk.tv/uploads/sh/IMG_L1683538184.jpg", "s", "", ""],
  ["Klikk", "Cafe House", "https://www.klikk.tv/uploads/sh/IMG_L1780991817.jpg", "s", "", ""],
  ["Klikk", "Inspector Nalinikanta 2", "https://www.klikk.tv/uploads/sh/IMG1761657428.jpg", "s", "", ""],
  ["Klikk", "Picasso", "https://www.klikk.tv/uploads/sh/IMG1764410228.jpg", "s", "", ""],
  ["Klikk", "Inspector Nalinikanta", "https://www.klikk.tv/uploads/sh/IMG1786354761.jpg", "s", "", ""],
  ["Klikk", "Katakuti", "https://www.klikk.tv/uploads/sh/IMG1780900305.jpg", "s", "", ""],
  ["Klikk", "Wrong Milanti", "https://www.klikk.tv/uploads/sh/IMG1787737502.jpg", "s", "", ""],
  ["Klikk", "Encrypted", "https://www.klikk.tv/uploads/sh/IMG1782817730.jpg", "s", "", ""],
  ["Klikk", "Olokkhis In Goa", "https://www.klikk.tv/uploads/sh/IMG1776154039.jpg", "s", "", ""],
  ["Klikk", "Raja Rani Romeo", "https://www.klikk.tv/uploads/sh/IMG1789364352.jpg", "s", "", ""],
  ["Klikk", "Jaisalmer Jomjomat", "https://www.klikk.tv/uploads/sh/IMG1787809497.jpg", "s", "", ""],
  ["Klikk", "Roktopolash", "https://www.klikk.tv/uploads/sh/IMG1781680026.jpg", "s", "", ""],
  ["Klikk", "Ashite Ashiona", "https://www.klikk.tv/uploads/mv/IMG1789456387.jpg", "m", "", ""],
  ["Klikk", "Hirak Rajar Deshe", "https://www.klikk.tv/uploads/mv/IMG1781010019.jpg", "m", "", ""],
  ["Klikk", "Chiriakhana", "https://www.klikk.tv/uploads/mv/IMG1786166106.jpg", "m", "", ""],
  ["Klikk", "Apan Jan", "https://www.klikk.tv/uploads/mv/IMG1680509311.jpg", "m", "", ""],
  ["Klikk", "Rater Rajani Gandha", "https://www.klikk.tv/uploads/mv/IMG1787116904.jpg", "m", "", ""],
  ["Klikk", "Saheb", "https://www.klikk.tv/uploads/mv/IMG1781938674.jpg", "m", "", ""],
  ["Klikk", "Har Mana Har", "https://www.klikk.tv/uploads/mv/IMG1715075256.jpg", "m", "", ""],
  ["Klikk", "Sapath Nilam", "https://www.klikk.tv/uploads/mv/IMG1615622029.jpg", "m", "", ""],
  ["Klikk", "Ganadevata", "https://www.klikk.tv/uploads/mv/IMG1689945428.jpg", "m", "", ""],
  ["Klikk", "Bhagya Chakra", "https://www.klikk.tv/uploads/mv/IMG1789981687.jpg", "m", "", ""],
  ["Klikk", "Dabar Chal", "https://www.klikk.tv/uploads/mv/IMG1625466836.jpg", "m", "", ""],
  ["Klikk", "Bandhabi", "https://www.klikk.tv/uploads/mv/IMG1659681882.jpg", "m", "", ""],
  ["Klikk", "Guru Dakshina", "https://www.klikk.tv/uploads/mv/IMG_L1698649778.jpg", "m", "", ""],
  ["Klikk", "Chhoto Bou", "https://www.klikk.tv/uploads/mv/IMG_L1736147986.jpg", "m", "", ""],
  ["Klikk", "Anjali", "https://www.klikk.tv/uploads/mv/IMG_L1736147683.jpg", "m", "", ""],
  ["Klikk", "Maya Mamata", "https://www.klikk.tv/uploads/mv/IMG_L1663307323.jpg", "m", "", ""],
  ["Klikk", "Abbajaan", "https://www.klikk.tv/uploads/mv/IMG_L1697612319.jpg", "m", "", ""],
  ["Klikk", "Indrajit", "https://www.klikk.tv/uploads/mv/IMG_L1758374906.jpg", "m", "", ""],
  ["Klikk", "Mukhyamantri", "https://www.klikk.tv/uploads/mv/IMG_L1693830655.jpg", "m", "", ""],
  ["Klikk", "Bidrohi", "https://www.klikk.tv/uploads/mv/IMG_L1707205314.jpg", "m", "", ""],
  ["Klikk", "Naach Nagini Naach Re", "https://www.klikk.tv/uploads/mv/IMG_L1661428218.jpg", "m", "", ""],
  ["Klikk", "Goopy Bagha Phiray Elo", "https://www.klikk.tv/uploads/mv/IMG1786001589.jpg", "m", "", ""],
  ["Klikk", "Ghatkali", "https://www.klikk.tv/uploads/mv/IMG1790231068.jpg", "m", "", ""],
  ["Klikk", "Arogya Niketan", "https://www.klikk.tv/uploads/mv/IMG1689945131.jpg", "m", "", ""],
  ["Klikk", "Baghini", "https://www.klikk.tv/uploads/mv/IMG1788161502.jpg", "m", "", ""],
  ["Klikk", "Basanta Bilap", "https://www.klikk.tv/uploads/mv/IMG1777706202.jpg", "m", "", ""],
  ["Klikk", "Mauchaak", "https://www.klikk.tv/uploads/mv/IMG1790577340.jpg", "m", "", ""],
  ["Klikk", "Charmurti", "https://www.klikk.tv/uploads/mv/IMG1679562219.jpg", "m", "", ""],
  ["Klikk", "Kuheli", "https://www.klikk.tv/uploads/mv/IMG1721974925.jpg", "m", "", ""],
  ["Klikk", "Lalpathore", "https://www.klikk.tv/uploads/mv/IMG1694081265.jpg", "m", "", ""],
  ["Klikk", "Eai Korechho Bhalo", "https://www.klikk.tv/uploads/mv/IMG1789456367.jpg", "m", "", ""],
  ["Klikk", "Paka Dekha", "https://www.klikk.tv/uploads/mv/IMG1787051083.jpg", "m", "", ""],
  ["Klikk", "Palatak", "https://www.klikk.tv/uploads/mv/IMG1785307699.jpg", "m", "", ""],
  ["Klikk", "Mantramugdha", "https://www.klikk.tv/uploads/mv/IMG1664013008.jpg", "m", "", ""],
  ["Klikk", "Ek Je Chhilo Desh", "https://www.klikk.tv/uploads/mv/IMG1612335219.jpg", "m", "", ""],
  ["Klikk", "Agni Sanket", "https://www.klikk.tv/uploads/mv/IMG1789026658.jpg", "m", "", ""],
  ["Klikk", "Marjiana Abdullah", "https://www.klikk.tv/uploads/mv/IMG1789981600.jpg", "m", "", ""],
  ["Klikk", "Danny Detective Inc.", "https://www.klikk.tv/uploads/sh/IMG1783070254.jpg", "s", "", ""],
  ["Klikk", "Pilkunj", "https://www.klikk.tv/uploads/sh/IMG1748866410.jpg", "s", "", ""],
  ["Klikk", "Johny Bonny", "https://www.klikk.tv/uploads/sh/IMG1787994242.jpg", "s", "", ""],
  ["Klikk", "Taki Tells", "https://www.klikk.tv/uploads/sh/IMG1785502103.jpg", "s", "", ""],
  ["Klikk", "Chick Flick 2", "https://www.klikk.tv/uploads/sh/IMG1776154069.jpg", "s", "", ""],
  ["Klikk", "Amader Samparka", "https://www.klikk.tv/uploads/mv/IMG1787641923.jpg", "m", "", ""],
  ["Klikk", "Wrong Number", "https://www.klikk.tv/uploads/mv/IMG1787569107.jpg", "m", "", ""],
  ["Klikk", "Protibimbo", "https://www.klikk.tv/uploads/sh/IMG1787038656.webp", "s", "", ""],
  ["Klikk", "Gangulys Wed Guhas", "https://www.klikk.tv/uploads/sh/IMG1785928702.jpg", "s", "", ""],
  ["Klikk", "Kalimpong Krimes", "https://www.klikk.tv/uploads/sh/IMG1788862169.jpg", "s", "", ""],
  ["Klikk", "Neel Akasher Chandni", "https://www.klikk.tv/uploads/mv/IMG1789205169.jpg", "m", "", ""],
  ["Klikk", "Sohorer Upokatha", "https://www.klikk.tv/uploads/mv/IMG1778234568.jpg", "m", "", ""],
  ["Klikk", "Premer Phande Kakatua", "https://www.klikk.tv/uploads/mv/IMG1711701877.jpg", "m", "", ""],
  ["Klikk", "Varanasi Junction", "https://www.klikk.tv/uploads/sh/IMG1773467916.jpg", "s", "", ""],
  ["Klikk", "36 Ghanta", "https://www.klikk.tv/uploads/sh/IMG1771570765.jpg", "s", "", ""],
  ["Klikk", "Amar Prem", "https://www.klikk.tv/uploads/mv/IMG1790750981.jpg", "m", "", ""],
  ["Klikk", "Asha O Bhalobasha", "https://www.klikk.tv/uploads/mv/IMG1714980185.jpg", "m", "", ""],
  ["Klikk", "Madhur Milan", "https://www.klikk.tv/uploads/mv/IMG1772273615.jpg", "m", "", ""],
  ["Klikk", "Sud Asal", "https://www.klikk.tv/uploads/mv/IMG1781675546.jpg", "m", "", ""],
  ["Klikk", "Palataka", "https://www.klikk.tv/uploads/mv/IMG1708755029.jpg", "m", "", ""],
  ["Klikk", "Jhinuk Mala", "https://www.klikk.tv/uploads/mv/IMG1602931147.jpg", "m", "", ""],
  ["Klikk", "Pujarini", "https://www.klikk.tv/uploads/mv/IMG1663225357.jpg", "m", "", ""],
  ["Klikk", "Gharer Laxmi", "https://www.klikk.tv/uploads/mv/IMG1701329095.jpg", "m", "", ""],
  ["Klikk", "Baba Keno Chakar", "https://www.klikk.tv/uploads/mv/IMG1783582701.jpg", "m", "", ""],
  ["Klikk", "Sundari", "https://www.klikk.tv/uploads/mv/IMG1781675579.jpg", "m", "", ""],
  ["Klikk", "Apon Par", "https://www.klikk.tv/uploads/mv/IMG1699603604.jpg", "m", "", ""],
  ["Klikk", "Tomake Chai", "https://www.klikk.tv/uploads/mv/IMG1662379610.jpg", "m", "", ""],
  ["Klikk", "Till Theke Tal", "https://www.klikk.tv/uploads/mv/IMG1614069849.jpg", "m", "", ""],
  ["Klikk", "Streer Maryada", "https://www.klikk.tv/uploads/mv/IMG1662117919.jpg", "m", "", ""],
  ["Klikk", "Shatru Pakhha", "https://www.klikk.tv/uploads/mv/IMG1665047838.jpg", "m", "", ""],
  ["Klikk", "Adarer Bon", "https://www.klikk.tv/uploads/mv/IMG1700213531.jpg", "m", "", ""],
  ["Klikk", "Baje Chobi", "https://www.klikk.tv/uploads/mv/IMG1787651599.jpg", "m", "", ""],
  ["Klikk", "Michhil", "https://www.klikk.tv/uploads/mv/IMG1772873974.jpg", "m", "", ""],
  ["Klikk", "Kandahar", "https://www.klikk.tv/uploads/mv/IMG1764740749.jpg", "m", "", ""],
  ["Klikk", "Rudraa", "https://www.klikk.tv/uploads/mv/IMG1749711357.jpg", "m", "", ""],
  ["Klikk", "Cafe Wall", "https://www.klikk.tv/uploads/mv/IMG1787641571.jpg", "m", "", ""],
  ["Klikk", "Jumeli", "https://www.klikk.tv/uploads/mv/IMG1741242358.jpg", "m", "", ""],
  ["Klikk", "Antare Bahire", "https://www.klikk.tv/uploads/mv/IMG1740030770.jpg", "m", "", ""],
  ["Klikk", "Bhagat Singh The Real Hero", "https://www.klikk.tv/uploads/mv/IMG1786527795.jpg", "m", "", ""],
  ["Klikk", "Amar Challenge", "https://www.klikk.tv/uploads/mv/IMG1736417866.jpg", "m", "", ""],
  ["Klikk", "Pather Panchali", "https://www.klikk.tv/uploads/mv/IMG1786011370.jpg", "m", "", ""],
  ["Klikk", "Aparajito", "https://www.klikk.tv/uploads/mv/IMG1781010290.jpg", "m", "", ""],
  ["Klikk", "Abhijan", "https://www.klikk.tv/uploads/mv/IMG1781010315.jpg", "m", "", ""],
  ["Klikk", "Simabaddha", "https://www.klikk.tv/uploads/mv/IMG1781010089.jpg", "m", "", ""],
  ["Klikk", "Ashani Sanket", "https://www.klikk.tv/uploads/mv/IMG1781010164.jpg", "m", "", ""],
  ["Klikk", "Sikkim", "https://www.klikk.tv/uploads/mv/IMG1781010627.jpg", "m", "", ""],
  ["Klikk", "Jalsaghar", "https://www.klikk.tv/uploads/mv/IMG1785749646.jpg", "m", "", ""],
  ["Klikk", "Remembering Satyajit Ray", "https://www.klikk.tv/uploads/mv/IMG1745327378.jpg", "m", "", ""],
  ["Klikk", "Life of Satyajit Ray Through His Films (English)", "https://www.klikk.tv/uploads/mv/IMG1776851570.jpg", "m", "", ""],
  ["Klikk", "Ramayan", "https://www.klikk.tv/uploads/sh/IMG1726307477.jpg", "s", "", ""],
  ["Klikk", "Chhoto Ganesh", "https://www.klikk.tv/uploads/sh/IMG1794483093.jpg", "s", "", ""],
  ["Klikk", "Panchatantrer Golpo", "https://www.klikk.tv/uploads/sh/IMG1794474148.jpg", "s", "", ""],
  ["Klikk", "Akbar Birbal", "https://www.klikk.tv/uploads/sh/IMG1710509626.jpg", "s", "", ""],
  ["Klikk", "Krishna Gopal", "https://www.klikk.tv/uploads/sh/IMG1794478499.jpg", "s", "", ""],
  ["Klikk", "Handa Bhonda", "https://www.klikk.tv/uploads/sh/IMG1710509751.jpg", "s", "", ""],
  ["Klikk", "Bantul The Great", "https://www.klikk.tv/uploads/sh/IMG1794552199.jpg", "s", "", ""],
  ["Klikk", "Vikram Betal", "https://www.klikk.tv/uploads/sh/IMG1710509708.jpg", "s", "", ""],
  ["Klikk", "Gopal Bhar", "https://www.klikk.tv/uploads/sh/IMG1710509730.jpg", "s", "", ""],
  ["Klikk", "Kana Mamar Gapper Jhuli", "https://www.klikk.tv/uploads/sh/IMG1710509769.jpg", "s", "", ""],
  ["Klikk", "Tabbu Gabbu", "https://www.klikk.tv/uploads/sh/IMG1726307507.jpg", "s", "", ""],
  ["Klikk", "Chintu Goyenda", "https://www.klikk.tv/uploads/sh/IMG1711034437.jpg", "s", "", ""],
  ["Klikk", "Nani Gopaler Biye", "https://www.klikk.tv/uploads/mv/IMG1776149746.jpg", "m", "", ""],
  ["Klikk", "Jamalaye Jibanta Manush", "https://www.klikk.tv/uploads/mv/IMG1789456406.jpg", "m", "", ""],
  ["Klikk", "Ora Thakey Odhare", "https://www.klikk.tv/uploads/mv/IMG1787985088.jpg", "m", "", ""],
  ["Klikk", "Swayansiddha", "https://www.klikk.tv/uploads/mv/IMG1773469735.jpg", "m", "", ""],
  ["Klikk", "Braja Buli", "https://www.klikk.tv/uploads/mv/IMG1721642844.jpg", "m", "", ""],
  ["Klikk", "Mriter Marte Agaman", "https://www.klikk.tv/uploads/mv/IMG1784792763.jpg", "m", "", ""],
  ["Klikk", "Swarga Martya", "https://www.klikk.tv/uploads/mv/IMG1692861576.jpg", "m", "", ""],
  ["Klikk", "Agni Pariksha", "https://www.klikk.tv/uploads/mv/IMG1786603404.jpg", "m", "", ""],
  ["Klikk", "Pennam Kolkata", "https://www.klikk.tv/uploads/mv/IMG1622443395.jpg", "m", "", ""],
  ["Klikk", "Sare Chuattar", "https://www.klikk.tv/uploads/mv/IMG1789456446.jpg", "m", "", ""],
  ["Klikk", "Personal Assistant", "https://www.klikk.tv/uploads/mv/IMG1790064397.jpg", "m", "", ""],
  ["Klikk", "Shyamali", "https://www.klikk.tv/uploads/mv/IMG1694082041.jpg", "m", "", ""],
  ["Klikk", "Keranir Jibon", "https://www.klikk.tv/uploads/mv/IMG1691733732.jpg", "m", "", ""],
  ["Klikk", "Hashi Sudhu Hashi Noy", "https://www.klikk.tv/uploads/mv/IMG1786023460.jpg", "m", "", ""],
  ["Klikk", "Ekti Raat", "https://www.klikk.tv/uploads/mv/IMG1786688717.jpg", "m", "", ""],
  ["Klikk", "Pathey Holo Deri", "https://www.klikk.tv/uploads/mv/IMG1760610700.jpg", "m", "", ""],
  ["Klikk", "Bipasha", "https://www.klikk.tv/uploads/mv/IMG1782196629.jpg", "m", "", ""],
  ["Klikk", "Sabar Oparey", "https://www.klikk.tv/uploads/mv/IMG1782196803.jpg", "m", "", ""],
  ["Klikk", "Deep Jele Jai", "https://www.klikk.tv/uploads/mv/IMG1714978996.jpg", "m", "", ""],
  ["Klikk", "Silpi", "https://www.klikk.tv/uploads/mv/IMG1760610618.jpg", "m", "", ""],
  ["Klikk", "Indrani", "https://www.klikk.tv/uploads/mv/IMG1786944801.jpg", "m", "", ""],
  ["Klikk", "Sagarika", "https://www.klikk.tv/uploads/mv/IMG1760610597.jpg", "m", "", ""],
  ["Klikk", "Naba Rag", "https://www.klikk.tv/uploads/mv/IMG1784900019.jpg", "m", "", ""],
  ["Klikk", "Sadanander Mela", "https://www.klikk.tv/uploads/mv/IMG1788242815.jpg", "m", "", ""],
  ["Klikk", "Jiban Trishna", "https://www.klikk.tv/uploads/mv/IMG1760610674.jpg", "m", "", ""],
  ["Klikk", "Trijama", "https://www.klikk.tv/uploads/mv/IMG1760610647.jpg", "m", "", ""],
  ["Klikk", "Megh Kalo", "https://www.klikk.tv/uploads/mv/IMG1722496089.jpg", "m", "", ""],
  ["Klikk", "Dhooli", "https://www.klikk.tv/uploads/mv/IMG1714977860.jpg", "m", "", ""],
  ["Klikk", "Devi Chowdhurani", "https://www.klikk.tv/uploads/mv/IMG1710422605.jpg", "m", "", ""],
  ["Klikk", "Shwet Pathorer Thala", "https://www.klikk.tv/uploads/mv/IMG1781690079.jpg", "m", "", ""],
  ["Klikk", "Dui Bon", "https://www.klikk.tv/uploads/mv/IMG1604651097.jpg", "m", "", ""],
  ["Klikk", "Mayer Adhikar", "https://www.klikk.tv/uploads/mv/IMG1602675928.jpg", "m", "", ""],
  ["Klikk", "Bandini", "https://www.klikk.tv/uploads/mv/IMG1777705260.jpg", "m", "", ""],
  ["Klikk", "Abhagini", "https://www.klikk.tv/uploads/mv/IMG1781527765.jpg", "m", "", ""],
  ["Klikk", "Maa O Meye", "https://www.klikk.tv/uploads/mv/IMG1694761438.jpg", "m", "", ""],
  ["Klikk", "Antorshotta", "https://www.klikk.tv/uploads/mv/IMG1609236903.jpg", "m", "", ""],
  ["Klikk", "Baluchari", "https://www.klikk.tv/uploads/mv/IMG1670219390.jpg", "m", "", ""],
  ["Klikk", "Barujjye Family", "https://www.klikk.tv/uploads/sh/IMG1777705103.jpg", "s", "", ""],
  ["Klikk", "Natok Korish Na Toh", "https://www.klikk.tv/uploads/sh/IMG1731488948.jpg", "s", "", ""],
  ["Klikk", "Iti Memories", "https://www.klikk.tv/uploads/sh/IMG1787577888.jpg", "s", "", ""],
  ["Klikk", "Kencho Khoondte Keute", "https://www.klikk.tv/uploads/mv/IMG1785910552.jpg", "m", "", ""],
  ["Klikk", "Nawab", "https://www.klikk.tv/uploads/mv/IMG1782466300.jpg", "m", "", ""],
  ["Klikk", "Mangal Deep", "https://www.klikk.tv/uploads/mv/IMG1789027235.jpg", "m", "", ""],
  ["Klikk", "Maan Maryada", "https://www.klikk.tv/uploads/mv/IMG1691995186.jpg", "m", "", ""],
  ["Klikk", "Debota", "https://www.klikk.tv/uploads/mv/IMG1691822258.jpg", "m", "", ""],
  ["Klikk", "Bourani", "https://www.klikk.tv/uploads/mv/IMG1729250446.jpg", "m", "", ""],
  ["Klikk", "Chowdhury Paribar", "https://www.klikk.tv/uploads/mv/IMG1777706171.jpg", "m", "", ""],
  ["Klikk", "Anutap", "https://www.klikk.tv/uploads/mv/IMG1696922460.jpg", "m", "", ""],
  ["Klikk", "Neoti", "https://www.klikk.tv/uploads/mv/IMG1603196591.jpg", "m", "", ""],
  ["Klikk", "Dabidar", "https://www.klikk.tv/uploads/mv/IMG1613643244.jpg", "m", "", ""],
  ["Klikk", "Ekanta Apan", "https://www.klikk.tv/uploads/mv/IMG1789026636.jpg", "m", "", ""],
  ["Klikk", "Mejo Bou", "https://www.klikk.tv/uploads/mv/IMG1729250540.jpg", "m", "", ""],
  ["Klikk", "Ekla Mon", "https://www.klikk.tv/uploads/mv/IMG_L1739778839.jpg", "m", "", ""],
  ["Klikk", "Ebhabei Golpo Hok", "https://www.klikk.tv/uploads/mv/IMG_L1739778242.jpg", "m", "", ""],
  ["Klikk", "Arokhoniya", "https://www.klikk.tv/uploads/mv/IMG_L1739779190.jpg", "m", "", ""],
  ["Klikk", "Jighansha", "https://www.klikk.tv/uploads/sh/IMG_L1743503218.jpg", "s", "", ""],
  ["Klikk", "Next", "https://www.klikk.tv/uploads/sh/IMG_L1628855393.jpg", "s", "", ""],
  ["Klikk", "Goyenda Tatar", "https://www.klikk.tv/uploads/mv/IMG1699947915.jpg", "m", "", ""],
  ["Klikk", "Sunderbaner Goppo", "https://www.klikk.tv/uploads/mv/IMG1745216919.jpg", "m", "", ""],
  ["Klikk", "Chotto Goyenda", "https://www.klikk.tv/uploads/mv/IMG1650434844.jpg", "m", "", ""],
  ["Klikk", "Mejdidi", "https://www.klikk.tv/uploads/mv/IMG1693044418.jpg", "m", "", ""],
  ["Klikk", "Kony", "https://www.klikk.tv/uploads/mv/IMG1781157337.jpg", "m", "", ""],
  ["Klikk", "Bandook Baaj", "https://www.klikk.tv/uploads/mv/IMG1680874501.jpg", "m", "", ""],
  ["Klikk", "Golper Mayajaal", "https://www.klikk.tv/uploads/mv/IMG1778848557.jpg", "m", "", ""],
  ["Klikk", "Ghoon", "https://www.klikk.tv/uploads/mv/IMG1782218325.jpg", "m", "", ""],
  ["Klikk", "Charachar", "https://www.klikk.tv/uploads/mv/IMG1603106331.jpg", "m", "", ""],
  ["Klikk", "Agni Kanya", "https://www.klikk.tv/uploads/mv/IMG1647326143.jpg", "m", "", ""],
  ["Klikk", "Phirie Dao", "https://www.klikk.tv/uploads/mv/IMG1692700811.jpg", "m", "", ""],
  ["Klikk", "Bhoy", "https://www.klikk.tv/uploads/mv/IMG1603017044.jpg", "m", "", ""],
  ["Klikk", "Path O Prasad", "https://www.klikk.tv/uploads/mv/IMG1787052647.jpg", "m", "", ""],
  ["Klikk", "Dan Protidan", "https://www.klikk.tv/uploads/mv/IMG1695214209.jpg", "m", "", ""],
  ["Klikk", "Geet Sangeet", "https://www.klikk.tv/uploads/mv/IMG1772272997.jpg", "m", "", ""],
  ["Klikk", "Kaal Ratri", "https://www.klikk.tv/uploads/mv/IMG1675075023.jpg", "m", "", ""],
  ["Klikk", "Aagaman", "https://www.klikk.tv/uploads/mv/IMG1789026654.jpg", "m", "", ""],
  ["Klikk", "Aggradani", "https://www.klikk.tv/uploads/mv/IMG1696849513.jpg", "m", "", ""],
  ["Klikk", "Bhalobasa Bhalobasa", "https://www.klikk.tv/uploads/mv/IMG1777707717.jpg", "m", "", ""],
  ["Klikk", "Aagoon", "https://www.klikk.tv/uploads/mv/IMG1698473596.jpg", "m", "", ""],
  ["Klikk", "Arpita", "https://www.klikk.tv/uploads/mv/IMG1622792571.jpg", "m", "", ""],
  ["Klikk", "Baikunther Will", "https://www.klikk.tv/uploads/mv/IMG1789366007.jpg", "m", "", ""],
  ["Klikk", "Baishakhi Megh", "https://www.klikk.tv/uploads/mv/IMG1786439954.jpg", "m", "", ""],
  ["Klikk", "Chokh", "https://www.klikk.tv/uploads/mv/IMG1677663899.jpg", "m", "", ""],
  ["Klikk", "Dui Prithibi", "https://www.klikk.tv/uploads/mv/IMG1727677797.jpg", "m", "", ""],
  ["Klikk", "Ekdin Pratidin", "https://www.klikk.tv/uploads/mv/IMG1715425789.jpg", "m", "", ""],
  ["Klikk", "Grihayuddha", "https://www.klikk.tv/uploads/mv/IMG1787380223.jpg", "m", "", ""],
  ["Klikk", "Jaj Saheb", "https://www.klikk.tv/uploads/mv/IMG1619081132.jpg", "m", "", ""],
  ["Klikk", "Kalankini Kankabati", "https://www.klikk.tv/uploads/mv/IMG1787547654.jpg", "m", "", ""],
  ["Klikk", "Bansari", "https://www.klikk.tv/uploads/mv/IMG1680958285.jpg", "m", "", ""],
  ["Klikk", "Samadhan", "https://www.klikk.tv/uploads/mv/IMG1732536346.jpg", "m", "", ""],
  ["Klikk", "Dak Diye Jai", "https://www.klikk.tv/uploads/mv/IMG1686894281.jpg", "m", "", ""],
  ["Klikk", "Dhanaraj Tamang", "https://www.klikk.tv/uploads/mv/IMG1617876458.jpg", "m", "", ""],
  ["Klikk", "Dui Purush", "https://www.klikk.tv/uploads/mv/IMG1689945384.jpg", "m", "", ""],
  ["Klikk", "Saat Bhai Champa", "https://www.klikk.tv/uploads/mv/IMG1620993272.jpg", "m", "", ""],
  ["Klikk", "Asadharan", "https://www.klikk.tv/uploads/mv/IMG1693985619.jpg", "m", "", ""],
  ["Klikk", "Kabita", "https://www.klikk.tv/uploads/mv/IMG1611572291.jpg", "m", "", ""],
  ["Klikk", "Kal Tumi Aleya", "https://www.klikk.tv/uploads/mv/IMG1604572549.jpg", "m", "", ""],
  ["Klikk", "Laal Kuthi", "https://www.klikk.tv/uploads/mv/IMG1666951108.jpg", "m", "", ""],
  ["Klikk", "Sabyasachi", "https://www.klikk.tv/uploads/mv/IMG1786759614.jpg", "m", "", ""],
  ["Klikk", "Hangsharaj", "https://www.klikk.tv/uploads/mv/IMG1702464425.jpg", "m", "", ""],
  ["Klikk", "Harmonium", "https://www.klikk.tv/uploads/mv/IMG1786359956.jpg", "m", "", ""],
  ["Klikk", "Bhalo Theko", "https://www.klikk.tv/uploads/mv/IMG1786348747.jpg", "m", "", ""],
  ["Klikk", "Mahaan", "https://www.klikk.tv/uploads/mv/IMG1692350365.jpg", "m", "", ""],
  ["Klikk", "Jukti Takka Aar Gappo", "https://www.klikk.tv/uploads/mv/IMG1699105069.jpg", "m", "", ""],
  ["Klikk", "Baishey Sravan", "https://www.klikk.tv/uploads/mv/IMG1715425726.jpg", "m", "", ""],
  ["Klikk", "Adwitiya", "https://www.klikk.tv/uploads/mv/IMG1789369528.jpg", "m", "", ""],
  ["Klikk", "Barnali", "https://www.klikk.tv/uploads/mv/IMG1613975224.jpg", "m", "", ""],
];

/// Clean keys of BD static titles, for the part-25 TMDB guard.
final Set<String> _bdStaticKeys = {
  for (final r in _bdStaticRows)
    if (showCleanKey(r[1]).isNotEmpty) showCleanKey(r[1]),
};

// ---------------------------------------------------------------------------
// Source priority (parts 13-16)
// ---------------------------------------------------------------------------

/// Lower is earlier. DeeptoPlay exception first (part 14), then KatDrama
/// primary for its titles (part 16, old order katdrama:0, movielinkbd:1),
/// then MovieLinkBD favourite; anime sites lead anime. A manual Source
/// pick in detail does not go through this rank, so it is never overridden.
int sourceRank(ShowSource s,
    {required bool anime, String preferredSite = ''}) {
  if (s.site == 'deeptoplay') return -20;
  // KatDrama primary (part 16) beats a browse-row preferredSite on the
  // card too, not only in detail sourcesFor: a search/browse card
  // labelled MovieLinkBD that opens KatDrama-first is a mismatch.
  // An incidental anime-site row (animelok/anix also collected the
  // drama) must not demote KatDrama either: 23 tv/movie groups lost
  // KatDrama-primary that way (round11 harness). A KatDrama row that
  // is itself typed anime still yields to the anime sites.
  if (s.site == 'katdrama' && (!anime || s.type != 'anime')) return -15;
  // A non-anime preferredSite (usually the card's first catalogue row)
  // must not demote the anime sites that lead an anime title.
  if (preferredSite.isNotEmpty &&
      s.site == preferredSite &&
      !(anime && !animeSites.contains(s.site))) {
    return -10;
  }
  if (anime) {
    const order = [
      'anix', 'aniwatch', 'animesuge', 'apikaa', 'apisalt',
      'apizoko', 'apimegaplay',
      'animedekho', 'animelok', 'toonworld', 'movielinkbd',
      'apiparadise', 'apidesidub',
    ];
    final i = order.indexOf(s.site);
    return i >= 0 ? i : 20;
  }
  const order = [
    'katdrama', 'movielinkbd', 'hdplay4u', 'mlsbd', 'rtally',
    'apistreamos', 'apividlink',
    'cinedoze', 'kaidrama',
    'kissasian', 'dramacool', 'koddo', 'movibd', 'moviekhhd',
    'anix', 'aniwatch', 'animesuge', 'animedekho', 'animelok', 'toonworld',
  ];
  final i = order.indexOf(s.site);
  return i >= 0 ? i : 30;
}

/// Exact duplicate rows (same site + same title page, e.g. a title
/// collected into two catalogue files) are one source, not two Source
/// rows; the copy with video proof / a poster wins. Different pages on
/// the same site stay separate sources.
List<ShowSource> dedupeSources(List<ShowSource> list) {
  final byPage = <String, ShowSource>{};
  for (final s in list) {
    // Empty pageUrl: key by title too, or distinct titles on one
    // site collapse into a single source row.
    final k = s.pageUrl.isEmpty
        ? '${s.site}||${s.key}|${s.season}'
        : '${s.site}|${s.pageUrl}';
    final old = byPage[k];
    if (old == null) {
      byPage[k] = s;
      continue;
    }
    // Keep the best of both copies: the video-proven copy may have
    // no poster while its duplicate does (blank card otherwise),
    // and dub/langs/spec proof must not be lost either.
    final keep = (s.hasVideo && !old.hasVideo) ? s : old;
    final other = identical(keep, s) ? old : s;
    byPage[k] = ShowSource(
      site: keep.site,
      title: keep.title,
      year: keep.year.isNotEmpty ? keep.year : other.year,
      type: keep.type,
      hasVideo: keep.hasVideo || other.hasVideo,
      pageUrl: keep.pageUrl,
      poster: badPoster(keep.poster) && !badPoster(other.poster)
          ? other.poster
          : keep.poster,
      dub: keep.dub || other.dub,
      season: keep.season,
      spec: keep.spec.isNotEmpty ? keep.spec : other.spec,
      meta: keep.meta.isNotEmpty ? keep.meta : other.meta,
      langs: keep.langs.isNotEmpty ? keep.langs : other.langs,
      adult: keep.adult || other.adult,
    );
  }
  return byPage.values.toList();
}

/// Audio language of one playable variant, evidence only: catalogue
/// langs codes, meta, title, page slug or the server label itself.
/// Unknown stays empty — a language is never invented for the menu.
String showAudioLabel(ShowSource s, StreamOption o) {
  // Per-stream proven audio wins (API multi-audio rows: one
  // stream really carries Hindi + Bangla + Tamil + ..., and a
  // KAA dub row must not inherit the sub row's Japanese).
  if (o.audio.isNotEmpty) return o.audio;
  // HDPlay4u: each stream carries its OWN audio set (one title can
  // seat an English-only stream beside a Hindi+English one); the
  // resolver writes that stream's languages into its label after
  // the quality, so the label wins over the title-wide catalogue
  // langs (which would mislabel the English-only row as dual).
  if (s.site == 'hdplay4u') {
    final m = RegExp(r'·\s*([A-Za-z]+(?: \+ [A-Za-z]+)*)\s*·')
        .firstMatch(o.label);
    if (m != null) return m.group(1)!;
  }
  // Anime: one stream carries ONE audio. Catalogue langs
  // "ja,en" means sub AND dub servers exist on the site, not
  // a dual-audio file; joining them showed "Japanese +
  // English" for a single Anix server (phone 2026-12-26).
  // The server label itself says which: Sub = Japanese audio
  // with English subtitles, Dub = English dub. An explicit
  // language in the label (AnimeLok/Dekho Hindi/Tamil rows)
  // wins over both.
  if (animeSites.contains(s.site)) {
    final lab = '${o.label} ${o.server}'.toLowerCase();
    for (final n in const [
      'Hindi', 'Bangla', 'Tamil', 'Telugu', 'Malayalam',
      'Kannada', 'Korean', 'Chinese', 'Thai', 'Urdu',
    ]) {
      if (lab.contains(n.toLowerCase())) return n;
    }
    if (RegExp(r'\bdub\b|/dub([/?#]|$)').hasMatch(lab) ||
        o.url.toLowerCase().contains('/dub')) {
      return 'English';
    }
    if (RegExp(r'\bsub\b|/sub([/?#]|$)').hasMatch(lab) ||
        o.url.toLowerCase().contains('/sub')) {
      return 'Japanese';
    }
    // No per-server proof: fall through to catalogue langs,
    // but never join ja+en into a fake dual-audio claim.
    final codes = s.langs
        .toLowerCase()
        .split(RegExp(r'[,+/ ]+'))
        .where((c) => c.length == 2)
        .toSet();
    if (codes.contains('ja') && codes.contains('en')) {
      return s.dub ? 'English' : 'Japanese';
    }
  }
  const names = <String, String>{
    'hi': 'Hindi', 'bn': 'Bangla', 'en': 'English', 'ta': 'Tamil',
    'te': 'Telugu', 'ml': 'Malayalam', 'kn': 'Kannada', 'ko': 'Korean',
    'ja': 'Japanese', 'zh': 'Chinese', 'th': 'Thai', 'ur': 'Urdu',
    'mr': 'Marathi', 'pa': 'Punjabi', 'tr': 'Turkish',
  };
  final codes = s.langs
      .toLowerCase()
      .split(RegExp(r'[,+/ ]+'))
      .where((c) => names.containsKey(c))
      .toList();
  if (codes.isNotEmpty) {
    return codes.map((c) => names[c]!).toSet().join(' + ');
  }
  final hay =
      '${o.label} ${o.server} ${s.meta} ${s.title} ${s.pageUrl}'
          .toLowerCase();
  final found = <String>[
    for (final n in const [
      'Hindi', 'Bangla', 'Bengali', 'English', 'Tamil', 'Telugu',
      'Malayalam', 'Kannada', 'Korean', 'Japanese', 'Chinese',
      'Thai', 'Urdu', 'Marathi', 'Punjabi', 'Turkish',
    ])
      if (hay.contains(n.toLowerCase()))
        n == 'Bengali' ? 'Bangla' : n,
  ].toSet().toList();
  if (found.isNotEmpty) {
    if (found.length == 1 &&
        (hay.contains('dual') || hay.contains('multi audio'))) {
      return '${found.first} (Dual Audio)';
    }
    return found.join(' + ');
  }
  if (hay.contains('dual') || hay.contains('multi audio')) {
    return 'Dual Audio';
  }
  return s.dub ? 'Dubbed' : '';
}

List<ShowSource> sortSources(List<ShowSource> list,
    {bool anime = false, String preferredSite = ''}) {
  final out = dedupeSources(list);
  out.sort((a, b) {
    final r = sourceRank(a, anime: anime, preferredSite: preferredSite)
        .compareTo(sourceRank(b, anime: anime, preferredSite: preferredSite));
    if (r != 0) return r;
    // Proven video and a poster first inside the same site.
    if (a.hasVideo != b.hasVideo) return a.hasVideo ? -1 : 1;
    final t = a.title.compareTo(b.title);
    if (t != 0) return t;
    // Deterministic identity tie-break (Dart sort is not
    // stable): equal-rank rows must not shuffle card
    // year/season between builds.
    final y = showYearOf(a.year).compareTo(showYearOf(b.year));
    if (y != 0) return y;
    // Season-exact row before a season-0 pack/unknown row of
    // the same site: the pack sorted first (season 0 < 3) and
    // _miniEpisode's one-job-per-site pick then resolved the
    // unknown-season page instead of this season's own page.
    if ((a.season == 0) != (b.season == 0)) {
      return a.season == 0 ? 1 : -1;
    }
    final sn = a.season.compareTo(b.season);
    if (sn != 0) return sn;
    return a.pageUrl.compareTo(b.pageUrl);
  });
  return out;
}


/// Platforms row (part 26): old build-91 OTT_LIST, in old order.
const List<String> platformNames = [
  'Netflix', 'Amazon Prime Video', 'Disney+', 'Max', 'Apple TV+', 'Bongo',
  'Paramount+', 'Peacock', 'Hulu', 'Tencent Video', 'iQIYI', 'Chorki',
  'Youku', 'Mango TV', 'Bilibili', 'JioHotstar', 'ZEE5', 'Hoichoi',
  'SonyLIV', 'Viu', 'WeTV', 'Crunchyroll', 'Rakuten Viki', 'Toffee',
  'U-NEXT', 'Disney+ Hotstar', 'Canal+', 'Stan', 'Tubi', 'Binge',
  'Pluto TV', 'Shudder', 'MUBI', 'Wavve', 'Bioscope', 'Deepto Play',
  'Klikk', 'iScreen', 'Amazon MX Player', 'Sun NXT', 'Aha', 'JioTV',
  'Airtel Xstream', 'Eros Now', 'ShemarooMe', 'Ullu', 'ALTT', 'Kooku',
  'PrimeShots',
];

/// Indian platforms (part 27). Ullu/ALTT/Kooku/PrimeShots are adult
/// platforms: gated behind adult18, titles from the adult lane only.
const List<String> indianPlatformNames = [
  'Ullu', 'ALTT', 'Amazon MX Player', 'ZEE5', 'SonyLIV', 'Aha',
  'Eros Now', 'Hungama', 'Voot', 'Discovery+', 'Lionsgate Play',
  'ShemarooMe', 'JioHotstar', 'Sun NXT', 'Hoichoi',
];

const Set<String> adultPlatforms = {'Ullu', 'ALTT', 'Kooku', 'PrimeShots'};

/// Exact old OTT_LIST platform logos (49/49, data URIs in
/// platform-logos.js extracted from old build-91 index).
Map<String, String> platformLogos = <String, String>{};

/// Bumped when a fuller server logo pack lands behind the
/// hot/cache paint; Show rebuilds its platform chips on it.
final ValueNotifier<int> platformLogosTick = ValueNotifier<int>(0);
Future<void>? _platformLogosFuture;
Map<String, String> _parsePlatformLogos(String js) {
  final int a = js.indexOf('{');
  final int b = js.lastIndexOf('}');
  if (a < 0 || b <= a) return const {};
  final dynamic j = jsonDecode(js.substring(a, b + 1));
  if (j is! Map) return const {};
  return j.map((dynamic k, dynamic v) =>
      MapEntry<String, String>('$k', '$v'));
}

Future<void> loadPlatformLogos() {
  // Keep-local paint-first (final merge 2026-12-27): bundled
  // platform-logos.js (49 logos, ~0.12 MB gz) seats first, parsed
  // off the UI isolate — any network RTT is slower than local.
  // The server pack then merges behind it (idle refresh /
  // update-without-build) and never shrinks the seated set.
  return _platformLogosFuture ??= () async {
    try {
      final String js =
          await rootBundle.loadString('platform-logos.js');
      final Map<String, String> local =
          await compute(_parsePlatformLogos, js);
      if (local.isNotEmpty) {
        platformLogos = local;
        platformLogosTick.value++;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('platform logos local failed: $e');
    }
    unawaited(DataServer.instance.loadDataset(
      DataSets.platformLogos,
      onPayload: (DataPayload p) async {
        final Map<String, String> next = <String, String>{};
        for (final dynamic shard in p.shards) {
          if (shard is Map) {
            shard.forEach((dynamic k, dynamic v) {
              next['$k'] = '$v';
            });
          }
        }
        if (next.isEmpty) return false;
        // Merge, never shrink: a partial/older server pack cannot
        // blank a logo the bundled file already seated.
        final Map<String, String> merged = <String, String>{
          ...platformLogos,
          ...next,
        };
        if (merged.length < platformLogos.length) return false;
        platformLogos = merged;
        platformLogosTick.value++;
        return true;
      },
    ).catchError((Object e) {
      if (kDebugMode) debugPrint('platform logos server failed: $e');
    }));
  }();
}

/// Bangladeshi platforms: posters separately sourced, TMDB must never
/// overwrite/blank them (part 25).
const Set<String> bangladeshiPlatforms = {
  'Bongo', 'Chorki', 'Hoichoi', 'Toffee', 'Binge', 'Bioscope',
  'Deepto Play', 'Klikk', 'iScreen',
};

/// Old OTT_ALIAS + catalogue meta spellings ("Hoichoi Originals",
/// "Bongo BD", "KLiKK Originals", "NetFlix", "Prime Video").
const Map<String, List<String>> _platformAliases = {
  // Catalogue token is "ALT Balaji" (94 rows); 'altbalaji' matched 0.
  'altt': ['alt balaji', 'altbalaji', 'altt'],
  // Old OTT_ALIAS spellings kept too (airtelxstreamplay, iscreenbd,
  // tubitv, amazonminitv/minitv, disneyplushotstar): catalogue meta
  // has 0 of them today, but a future collection using the old
  // spelling must not silently empty the platform page.
  'airtel xstream': ['airtelxstream', 'airtel xstream', 'airtelxstreamplay'],
  'shemaroome': ['shemaroo', 'shemaroome'],
  'amazon mx player': [
    'mx player', 'amazon mx player', 'mxplayer', 'amazon minitv', 'minitv'
  ],
  'deepto play': ['deepto'],
  'iscreen': ['iscreen', 'iscreenbd'],
  'max': ['hbomax', 'max'],
  'rakuten viki': ['viki', 'rakuten viki'],
  'tubi': ['tubi', 'tubitv'],
  'jiohotstar': ['hotstar', 'jiohotstar', 'disney hotstar'],
  // Key must match platformNames spelling 'Disney+ Hotstar'
  // lowercased; 'disney hotstar' never matched, page was empty.
  'disney+ hotstar': ['hotstar', 'jiohotstar', 'disneyplushotstar'],
  'tencent video': ['wetv', 'tencent'],
  'wetv': ['wetv', 'tencent'],
  'amazon prime video': ['prime video', 'amazon prime'],
  'bongo': ['bongo'],
  'klikk': ['klikk'],
  'sonyliv': ['sony liv', 'sonyliv'],
  'zee5': ['zee5', 'zee 5'],
  'ullu': ['ullu'],
  'kooku': ['kooku'],
  'primeshots': ['prime shots', 'primeshots'],
  'discovery+': ['discovery plus', 'discovery'],
  'lionsgate play': ['lionsgate'],
  'eros now': ['eros now', 'erosnow'],
  'netflix': ['netflix'],
  'chorki': ['chorki'],
};

/// Aliases normalised once. _platformTagged runs per catalogue row
/// (platformItems scans the whole pool) and per card (_isBdTagged in
/// _item): showNorm(alias) inside that loop re-ran its regexes
/// ~150k x aliases on every platform tap.
List<String> _normAliases(List<String> aliases) =>
    [for (final a in aliases) showNorm(a)];

final List<List<String>> _bdAliasesNorm = [
  for (final p in bangladeshiPlatforms)
    _normAliases(_platformAliases[p.toLowerCase()] ?? [p.toLowerCase()]),
];

/// [aliases] must already be showNorm-ed (see _normAliases).
bool _platformTagged(ShowSource s, List<String> aliases) {
  // Token match on meta (genre/platform tags) only: substring matching
  // made "Aha" hit hundreds of unrelated titles, and title matching made
  // "Hoichoi Unlimited" a Hoichoi title. Deepto rows are the platform.
  if (s.site == 'deeptoplay') return aliases.contains('deepto');
  final hay = ' ${s.normMeta} ';
  for (final a in aliases) {
    if (hay.contains(' $a ')) return true;
  }
  return false;
}

/// True when any source is a Bangladeshi-platform title (part 25 guard):
/// Deepto source, BD meta tag, or a title in the BD static catalogue
/// (its own poster must not be overwritten by TMDB even when the only
/// playable source merged in is MovieLinkBD).
bool isBangladeshiPlatformTitle(List<ShowSource> sources) => sources.any(
    (s) =>
        s.site == 'deeptoplay' ||
        _bdStaticKeys.contains(s.key) ||
        _bdAliasesNorm.any((a) => _platformTagged(s, a)));

/// True when [source] itself is tagged with a Bangladeshi platform.
bool _isBdTagged(ShowSource s) =>
    s.site == 'deeptoplay' ||
    _bdAliasesNorm.any((a) => _platformTagged(s, a));

// ---------------------------------------------------------------------------
// Catalogue
// ---------------------------------------------------------------------------

/// hay.replaceAll(' ', '').contains(word) without allocating the
/// flattened string per row. A word containing a space can never
/// match the flattened haystack, exactly as before.
bool _containsFlat(String hay, String word) {
  if (word.isEmpty || word.contains(' ')) return false;
  var from = 0;
  while (true) {
    final i = hay.indexOf(word[0], from);
    if (i < 0) return false;
    from = i + 1;
    var h = i, w = 0;
    while (w < word.length && h < hay.length) {
      final c = hay.codeUnitAt(h);
      if (c == 0x20) {
        h++;
        continue;
      }
      if (c != word.codeUnitAt(w)) break;
      h++;
      w++;
    }
    if (w == word.length) return true;
  }
}

/// One server/hot/cache shard -> catalogue rows (isolate).
/// {"rows": [...]} sitecat shape, {"cols": [...]} mlcat shape;
/// a hot payload may carry both.
List<List<Object?>> _parseShowShard((String, Uint8List) arg) {
  final (String name, Uint8List bytes) = arg;
  final bool gzip = bytes.length > 2 &&
      bytes[0] == 0x1f &&
      bytes[1] == 0x8b;
  if (!gzip && name.isEmpty) {
    // Bundled hot fallback show-hot.js (original B85 format):
    // MLBD columnar subset + site rows subset, same parsers.
    final String js = utf8.decode(bytes, allowMalformed: true);
    return <List<Object?>>[
      ...parseMlcat(js),
      ...parseSiteCat(<String>[js, 'NEWCAT_B85']),
    ];
  }
  final dynamic shard = dataDecodeJsonBytes(bytes);
  if (name.contains('mlcat-')) {
    // Bare columnar list (MLCAT shape).
    return parseMlcatData(shard);
  }
  if (shard is Map && shard['cols'] is List) {
    return parseMlcatData(shard);
  }
  return parseSiteCatData(shard);
}

class ShowCatalogue {
  ShowCatalogue(List<ShowSource> all, this.counts)
      : sources = [for (final s in all) if (!s.adult) s],
        adultSources = [for (final s in all) if (s.adult) s];
  // Key index is NOT built eagerly: building it over ~87k rows
  // on the UI isolate was part of every cold-start Show skeleton.
  // load() warms it in frame-budget slices after first paint;
  // a sourcesFor() before that builds it synchronously (correct,
  // just the old cost, only on a very fast detail tap).
  final List<ShowSource> sources;

  /// Adult-flagged catalogue rows (Ullu/ALTT-type platform titles).
  /// Only platformItems(adult: true) may read these, behind the 18+ gate.
  final List<ShowSource> adultSources;
  final Map<String, int> counts;
  // Null = shed under memory pressure; rebuilt lazily from sources.
  Map<String, List<ShowSource>>? _byKey;
  final Map<String, String> _groupKeyCache = {};

  Map<String, List<ShowSource>> get _keyIndex {
    var m = _byKey;
    if (m != null) return m;
    m = <String, List<ShowSource>>{};
    for (final s in sources) {
      final k = s.key;
      if (k.isEmpty) continue;
      (m[k] ??= []).add(s);
    }
    return _byKey = m;
  }

  Future<void> _warmKeyIndex() async {
    if (_byKey != null) return;
    final m = <String, List<ShowSource>>{};
    for (var at = 0; at < sources.length; at += 8000) {
      if (_byKey != null) return; // demanded meanwhile, already built
      final end =
          at + 8000 > sources.length ? sources.length : at + 8000;
      for (var r = at; r < end; r++) {
        final k = sources[r].key;
        if (k.isEmpty) continue;
        (m[k] ??= []).add(sources[r]);
      }
      if (end < sources.length) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    _byKey ??= m;
  }

  /// Memory-pressure eviction: drop the rebuildable key index, keep
  /// the sources themselves so browse/search keep working and the
  /// next sourcesFor/seasonCards lazily rebuilds the index.
  void shedMemory() {
    _byKey = null;
    _groupKeyCache.clear();
    // Browse/platform caches hold up to 1500-item lists referencing
    // sources; keeping them through memory pressure defeated the shed.
    _browseCache.clear();
    _platformCache.clear();
    _searchCache.clear();
    _animePerSite = null;
  }

  static Future<ShowCatalogue>? _loading;
  static ShowCatalogue? loaded;

  /// Bumped when a fuller (server) catalogue replaces the painted
  /// hot/cache one behind the screen; Show rebuilds on it.
  static final ValueNotifier<int> tick = ValueNotifier<int>(0);
  static bool _serverFullSeated = false;

  /// Lazy: nothing is decoded until Show/search first asks. Each file is
  /// B85+gzip+JSON decoded in its own isolate (compute).
  static Future<ShowCatalogue> load() {
    if (loaded != null) return Future.value(loaded);
    return _loading ??= _load().then((c) {
      loaded = c;
      unawaited(c._warmKeyIndex());
      return c;
    }).catchError((Object e) {
      _loading = null;
      throw e;
    });
  }

  /// Paint-first (2026-12-27): complete disk cache, else the
  /// bundled hot subset, seats first so Show paints at once; the
  /// full server dataset then swaps in behind the screen (tick).
  /// Legacy bundled assets are only the transition fallback when
  /// neither cache, hot nor server can paint. A server payload
  /// smaller than what already painted is never seated — the
  /// fuller local catalogue wins over a slower server. Source
  /// stays catalogue-only either way; only the transport changed.
  static Future<ShowCatalogue> _load() async {
    ShowCatalogue? painted;
    await DataServer.instance.loadDataset(
      DataSets.show,
      onPayload: (DataPayload p) async {
        final ShowCatalogue? next = await _fromPayload(p);
        if (next == null || next.sources.isEmpty) return false;
        final ShowCatalogue? current = loaded ?? painted;
        if (current != null &&
            next.sources.length < current.sources.length) {
          return false;
        }
        painted = next;
        if (loaded != null) {
          loaded = next;
          unawaited(next._warmKeyIndex());
          tick.value++;
        }
        if (p.complete) _serverFullSeated = true;
        return true;
      },
      legacy: () async => <String, dynamic>{'legacy': true},
    );
    if (painted != null) {
      if (!_serverFullSeated) {
        // Keep-local hdcat.js (862 HDPlay4u rows, ~44 KB gz) is
        // bundled: merge it behind the hot paint so HDPlay4u is
        // present offline / before the full server dataset lands.
        // The complete server/cache catalogue already contains
        // these rows, so the merge guards on _serverFullSeated
        // and on hdplay4u rows already being seated.
        unawaited(_mergeHdcatLocal());
        // Hot/partial painted but the full server dataset has not
        // landed: if it fails and the legacy big assets are still
        // bundled (transition build), upgrade from them behind
        // the screen instead of staying on the hot subset.
        unawaited(DataServer.instance.whenFull(DataSets.show).then(
            (_) async {
          if (_serverFullSeated || loaded == null) return;
          try {
            final ShowCatalogue legacyCat =
                await _loadLegacyAssets();
            if (legacyCat.sources.length >
                (loaded?.sources.length ?? 0)) {
              loaded = legacyCat;
              _serverFullSeated = true;
              unawaited(legacyCat._warmKeyIndex());
              tick.value++;
            }
          } catch (_) {
            // Assets removed from pubspec: hot subset + live
            // retry on next open is the honest state.
          }
        }));
      }
      return painted!;
    }
    // No cache/hot/server paint: legacy bundled assets, exactly
    // as before (also the offline first-install safety net while
    // the big assets are still seated in the APK).
    final ShowCatalogue legacyCat = await _loadLegacyAssets();
    _serverFullSeated = true;
    return legacyCat;
  }

  /// Bundled hdcat.js -> merge into the painted catalogue.
  /// No-op once the full server/cache dataset (which contains
  /// the same HDPlay4u rows) has seated; check-and-assign after
  /// the parse await is synchronous, so a server swap landing
  /// mid-parse cannot be overwritten by this smaller merge.
  static Future<void> _mergeHdcatLocal() async {
    try {
      final String js = await rootBundle.loadString('hdcat.js');
      final List<List<Object?>> rows =
          await compute(parseSiteCat, <String>[js, 'HDCAT_B85']);
      if (rows.isEmpty || _serverFullSeated) return;
      final ShowCatalogue? current = loaded;
      if (current == null) return;
      if (current.sources.any((ShowSource s) => s.site == 'hdplay4u')) {
        return;
      }
      final List<ShowSource> hd = <ShowSource>[
        for (final List<Object?> r in rows) _sourceFromRow(r),
      ];
      final ShowCatalogue merged = ShowCatalogue(
        <ShowSource>[
          ...current.sources,
          ...current.adultSources,
          ...hd,
        ],
        <String, int>{...current.counts, 'hdcat-local': hd.length},
      );
      loaded = merged;
      unawaited(merged._warmKeyIndex());
      tick.value++;
    } catch (e) {
      if (kDebugMode) debugPrint('hdcat local merge failed: $e');
    }
  }

  /// Server/hot/cache payload -> catalogue. Shards: {"rows": [...]}
  /// sitecat shape, {"cols": [...]} mlcat shape; a hot payload may
  /// carry both. Parsed in isolates, chunked row conversion.
  static Future<ShowCatalogue?> _fromPayload(DataPayload p) async {
    if (p.rawShards.isEmpty) return null;
    // Decode + parse each shard in an isolate, 4 at a time:
    // JSON of ~87k rows never touches the UI isolate.
    final List<List<List<Object?>>> parsed =
        <List<List<Object?>>>[];
    for (var at = 0; at < p.rawShards.length; at += 4) {
      final int end = at + 4 > p.rawShards.length
          ? p.rawShards.length
          : at + 4;
      parsed.addAll(await Future.wait(<Future<List<List<Object?>>>>[
        for (var i = at; i < end; i++)
          compute(_parseShowShard, (
            i < p.shardNames.length ? p.shardNames[i] : '',
            p.rawShards[i],
          )),
      ]));
    }
    final Map<String, int> counts = <String, int>{
      'server-${p.origin.name}': 0,
    };
    final List<ShowSource> sources = <ShowSource>[];
    for (final List<List<Object?>> rows in parsed) {
      counts['server-${p.origin.name}'] =
          counts['server-${p.origin.name}']! + rows.length;
      for (var at = 0; at < rows.length; at += 8000) {
        final end = at + 8000 > rows.length ? rows.length : at + 8000;
        for (var r = at; r < end; r++) {
          sources.add(_sourceFromRow(rows[r]));
        }
        if (end < rows.length) {
          await Future<void>.delayed(Duration.zero);
        }
      }
    }
    final deepto = deeptoSources();
    counts['deeptoplay'] = deepto.length;
    sources.addAll(deepto);
    if (kDebugMode) {
      debugPrint('Show catalogue ${p.origin.name}: $counts '
          'total=${sources.length}');
    }
    return ShowCatalogue(sources, counts);
  }

  static Future<ShowCatalogue> _loadLegacyAssets() async {
    Future<String> asset(String name) => rootBundle.loadString(name);
    Future<String> assetParts(String name, int parts) async {
      final chunks = await Future.wait(<Future<String>>[
        for (int i = 1; i <= parts; i++) rootBundle.loadString('$name.part$i'),
      ]);
      return chunks.join();
    }
    // Each legacy asset is optional: the big catalogues moved to
    // the server (removed from pubspec), keep-local hdcat.js
    // stays bundled and must seat even when the others are gone.
    Future<List<List<Object?>>> opt(
            Future<List<List<Object?>>> job) =>
        job.catchError((Object _) => <List<Object?>>[]);
    final jobs = await Future.wait([
      opt(asset('mlcat.js').then((js) => compute(parseMlcat, js))),
      opt(asset('sitecat.js')
          .then((js) => compute(parseSiteCat, [js, 'SITECAT_B85']))),
      opt(assetParts('newcat.js', 2)
          .then((js) => compute(parseSiteCat, [js, 'NEWCAT_B85']))),
      opt(asset('newcat2.js')
          .then((js) => compute(parseSiteCat, [js, 'NEWCAT2_B85']))),
      opt(asset('hdcat.js')
          .then((js) => compute(parseSiteCat, [js, 'HDCAT_B85']))),
    ]);
    const names = ['mlcat', 'sitecat', 'newcat', 'newcat2', 'hdcat'];
    final counts = <String, int>{};
    final sources = <ShowSource>[];
    for (var i = 0; i < jobs.length; i++) {
      counts[names[i]] = jobs[i].length;
      // Chunked: converting ~87k rows in one synchronous loop
      // froze the UI right as the catalogue landed. Yield a frame
      // between slices; order is unchanged.
      final rows = jobs[i];
      for (var at = 0; at < rows.length; at += 8000) {
        final end = at + 8000 > rows.length ? rows.length : at + 8000;
        for (var r = at; r < end; r++) {
          sources.add(_sourceFromRow(rows[r]));
        }
        if (end < rows.length) {
          await Future<void>.delayed(Duration.zero);
        }
      }
    }
    final deepto = deeptoSources();
    counts['deeptoplay'] = deepto.length;
    sources.addAll(deepto);
    if (kDebugMode) debugPrint('Show catalogue: $counts total=${sources.length}');
    return ShowCatalogue(sources, counts);
  }

  /// Every catalogue source for a title, priority ordered (parts 11-16).
  /// Card group identity = key|family|effective-season|era
  /// (merge + anime lanes): family is movie vs series
  /// ([showIsMovieRow]), so MLBD 'anime' merges with Anix 'tv'
  /// into one card per title+season and an anime season-0
  /// pack seats as Season 1 ([_effectiveSeason]), while the
  /// same-title film stays its own card. Era is the
  /// dated-year cluster (chain gap <=3) of same-family,
  /// same-effective-season rows: King Kong 1933/1976/2005,
  /// Hunter x Hunter 1999/2011 and Psycho eras become
  /// separate cards instead of one mixed card. Undated rows
  /// join the single dated cluster when exactly one exists,
  /// else their own era-0 card (ambiguous rows never merge
  /// into every era). Cached: browse scans call this per row
  /// over ~87k sources.
  String _groupKey(ShowSource s) {
    final ck = '${s.site}|${s.pageUrl}|${s.key}|${s.type}|'
        '${s.season}|${s.year}|${s.normTitle}';
    final cached = _groupKeyCache[ck];
    if (cached != null) return cached;
    final effSeason = _effectiveSeason(s);
    final pool = _keyIndex[s.key] ?? <ShowSource>[s];
    final years = <int>{
      for (final x in pool)
        if (showIsMovieRow(x) == showIsMovieRow(s) &&
            _effectiveSeason(x) == effSeason &&
            showYearOf(x.year) > 0)
          showYearOf(x.year),
    }.toList()
      ..sort();
    final clusters = <List<int>>[];
    for (final y in years) {
      if (clusters.isEmpty || y - clusters.last.last > 3) {
        clusters.add([y]);
      } else {
        clusters.last.add(y);
      }
    }
    final sy = showYearOf(s.year);
    var era = 0;
    if (sy > 0) {
      for (final c in clusters) {
        if (c.contains(sy)) {
          era = c.first;
          break;
        }
      }
    } else if (clusters.length == 1) {
      era = clusters.first.first;
    }
    return _groupKeyCache[ck] =
        '${showGroupKey(s, season: effSeason)}|y$era';
  }

  /// Rival eras under one key+family: same season bucket
  /// (0/1 together) dated >3 years apart = different works
  /// (remakes), while a long series' later seasons are not
  /// rivals of its Season 1.
  bool _hasRivalEra(List<ShowSource> hits) {
    final byBucket = <int, List<int>>{};
    for (final x in hits) {
      final sy = showYearOf(x.year);
      if (sy == 0) continue;
      (byBucket[x.season <= 1 ? 1 : x.season] ??= []).add(sy);
    }
    for (final ys in byBucket.values) {
      ys.sort();
      if (ys.last - ys.first > 3) return true;
    }
    return false;
  }


  /// Work-era season rows (anime one-card completeness, Ruposh
  /// 2026-12-27 + audit §5): every card of a work — S1, late
  /// season, season-0 pack, MLBD-only, alias/named-season —
  /// must reach EVERY season, so identity is the work's era
  /// cluster, not the entry card's year ±tol. The old guard
  /// was forward-only: Gintama S4/S5 cards lost S2, Fairy Tail
  /// S8 lost S2-7, MHA S7 (card year 2016) lost S8.
  ///
  /// Returns season -> rows for the work anchored by
  /// ([anchorYear], [anchorSeason]), plus season 0 = the
  /// work's pack/unknown rows; null when rival eras exist and
  /// the anchor matches none (caller keeps the old guards).
  /// A single-work title always resolves, whatever junk year
  /// the entry card carries — there is no rival to confuse.
  ///
  /// Rival eras (remakes) anchor at Season 1 only: a remake
  /// starts at S1 (Hunter x Hunter 1999/2011, Doraemon
  /// 1979/2005), while a late-season year split is junk year
  /// evidence (MLBD Fairy Tail S8 2026, Tokyo Ghoul S2 2026,
  /// MHA S7 filed 2016) and must not split the work. Each
  /// later season's era clusters (chain gap >3) are assigned
  /// to works order-matched when counts agree, else by
  /// closest year progression — so the 2011 work's seasons
  /// never seat on the 1999 work and vice versa. A thin
  /// single-site S1 cluster with no later seasons is a junk
  /// year on the real work, not a remake, and merges back.
  Map<int, List<ShowSource>>? _workSeasonRows(
      String key, String type, int anchorSeason, int anchorYear) {
    if (type == 'movie' || key.isEmpty) return null;
    final pool = <ShowSource>[
      for (final s in _keyIndex[key] ?? const <ShowSource>[])
        if (!showIsMovieRow(s)) s,
    ];
    if (pool.isEmpty) return null;
    final dated = <int, List<ShowSource>>{};
    final undated = <int, List<ShowSource>>{};
    final packs = <ShowSource>[];
    for (final s in pool) {
      if (s.season <= 0) {
        packs.add(s);
      } else if (showYearOf(s.year) > 0) {
        (dated[s.season] ??= []).add(s);
      } else {
        (undated[s.season] ??= []).add(s);
      }
    }
    final seasons = <int>{...dated.keys, ...undated.keys}.toList()
      ..sort();
    if (seasons.isEmpty) {
      // Pack/unknown only: the pack is the whole work.
      return {0: packs};
    }
    // Era clusters per season: chain gap <=3 (same rule as
    // _groupKey), each cluster = (loYear, hiYear, years).
    final clusters = <int, List<(int, int, Set<int>)>>{};
    for (final sn in seasons) {
      final years = <int>{
        for (final s in dated[sn] ?? const <ShowSource>[])
          showYearOf(s.year),
      }.toList()
        ..sort();
      final list = <(int, int, Set<int>)>[];
      for (final y in years) {
        if (list.isEmpty || y - list.last.$2 > 3) {
          list.add((y, y, {y}));
        } else {
          final last = list.removeLast();
          list.add((last.$1, y, {...last.$3, y}));
        }
      }
      clusters[sn] = list;
    }
    // Works: season -> assigned cluster indices, plus the last
    // assigned (season, hiYear) for progression scoring.
    final works = <Map<int, Set<int>>>[];
    final lastAt = <(int, int)>[]; // (season, hiYear)
    final s1Clusters = clusters[1] ?? const <(int, int, Set<int>)>[];
    // Era groups of S1 clusters: only a >=10-year gap splits
    // works (remake: HxH 2001->2011, Berserk 1997->2016).
    // A closer S1 cluster is a sequel/special filed as S1
    // (Dog Days'' 2015 = S3, Devil Part-Timer!! 2022 = S2,
    // Re:Zero S1 rows 2020/2026) — same work, all seasons.
    final eraGroups = <List<int>>[];
    for (var i = 0; i < s1Clusters.length; i++) {
      if (eraGroups.isEmpty ||
          s1Clusters[i].$1 - s1Clusters[eraGroups.last.last].$2 >=
              10) {
        eraGroups.add([i]);
      } else {
        eraGroups.last.add(i);
      }
    }
    if (eraGroups.length <= 1) {
      // Single work: every cluster of every season is its own
      // (late-season junk years included as sources).
      works.add({
        for (final sn in seasons)
          if ((clusters[sn]?.isNotEmpty ?? false))
            sn: {for (var i = 0; i < clusters[sn]!.length; i++) i},
      });
      lastAt.add((seasons.last, 0));
    } else {
      for (final group in eraGroups) {
        works.add({1: {...group}});
        lastAt.add((1, s1Clusters[group.last].$2));
      }
      for (final sn in seasons.where((x) => x > 1)) {
        final list = clusters[sn]!;
        if (list.isEmpty) continue;
        if (list.length == works.length) {
          // Order match: k-th era cluster -> k-th work
          // (remake eras stay in year order every season).
          for (var i = 0; i < list.length; i++) {
            works[i][sn] = {i};
            lastAt[i] = (sn, list[i].$2);
          }
          continue;
        }
        for (var ci = 0; ci < list.length; ci++) {
          final c = list[ci];
          var bestGap = 1 << 30;
          final gaps = <int>[];
          for (var wi = 0; wi < works.length; wi++) {
            final anchorC = s1Clusters[
                works[wi][1]!.reduce((a, b) => a < b ? a : b)];
            // Cluster much earlier than the work's anchor era
            // cannot be that work's later season.
            if (anchorC.$1 > c.$2 + 3) {
              gaps.add(1 << 30);
              continue;
            }
            final gap = c.$1 - lastAt[wi].$2;
            gaps.add(gap < -3 ? 1 << 30 : gap);
            if (gaps.last < bestGap) bestGap = gaps.last;
          }
          if (bestGap >= (1 << 30)) {
            // Before every anchor: earliest work only.
            (works.first[sn] ??= {}).add(ci);
            continue;
          }
          // Closest progression wins; near-ties seat on both
          // (ambiguous year evidence — completeness over a
          // guessed era, same-season rival clusters still
          // never merge into one Source list).
          for (var wi = 0; wi < works.length; wi++) {
            if (gaps[wi] <= bestGap + 2) {
              (works[wi][sn] ??= {}).add(ci);
              if (sn > lastAt[wi].$1) lastAt[wi] = (sn, c.$2);
            }
          }
        }
      }
      // Thin junk-year S1 work: only S1, single site, while
      // another work carries the seasons — a misdated row of
      // the real work (MLBD year = latest season year), not a
      // remake. Merge its cluster into the fullest work so
      // that card opens every season too.
      for (var wi = works.length - 1; wi >= 0; wi--) {
        if (works.length <= 1 || works[wi].length > 1) continue;
        final years = <int>{
          for (final ci in works[wi][1]!) ...s1Clusters[ci].$3,
        };
        final sites = <String>{
          for (final s in dated[1] ?? const <ShowSource>[])
            if (years.contains(showYearOf(s.year))) s.site,
        };
        if (sites.length >= 2) continue;
        var fullest = -1;
        for (var oi = 0; oi < works.length; oi++) {
          if (oi != wi &&
              (fullest < 0 ||
                  works[oi].length > works[fullest].length)) {
            fullest = oi;
          }
        }
        if (fullest < 0 || works[fullest].length <= 1) continue;
        (works[fullest][1] ??= {}).addAll(works[wi][1]!);
        works.removeAt(wi);
        lastAt.removeAt(wi);
      }
    }
    // Choose the anchored work.
    var chosen = -1;
    if (works.length == 1) {
      chosen = 0;
    } else if (anchorYear > 0) {
      final anime = pool.any((s) => s.isAnime);
      final tol = anime ? 3 : 1;
      var bestScore = 1 << 30;
      for (var wi = 0; wi < works.length; wi++) {
        for (final e in works[wi].entries) {
          for (final ci in e.value) {
            for (final y in clusters[e.key]![ci].$3) {
              final dy = (y - anchorYear).abs();
              if (dy > tol) continue;
              // Prefer the work whose matching season sits
              // closest to the anchor season (entry S5 2011
              // of the remake vs original S4 2011).
              final score = dy * 10 +
                  (anchorSeason > 0
                      ? (e.key - anchorSeason).abs()
                      : 0);
              if (score < bestScore) {
                bestScore = score;
                chosen = wi;
              }
            }
          }
        }
      }
    }
    if (chosen < 0) return null;
    final work = works[chosen];
    final out = <int, List<ShowSource>>{};
    var workLo = 1 << 30;
    var workHi = 0;
    for (final sn in seasons) {
      final cis = work[sn];
      final rows = <ShowSource>[];
      if (cis != null && cis.isNotEmpty) {
        final years = <int>{
          for (final ci in cis) ...clusters[sn]![ci].$3,
        };
        for (final ci in cis) {
          if (clusters[sn]![ci].$1 < workLo) {
            workLo = clusters[sn]![ci].$1;
          }
          if (clusters[sn]![ci].$2 > workHi) {
            workHi = clusters[sn]![ci].$2;
          }
        }
        rows.addAll([
          for (final s in dated[sn] ?? const <ShowSource>[])
            if (years.contains(showYearOf(s.year))) s,
        ]);
      }
      // Undated rows seat only when unambiguous: no rival
      // cluster that season, or no dated cluster at all (the
      // undated row is the season's only evidence). House
      // rule: ambiguous undated rows never guess an era when
      // dated rival rows exist.
      if ((clusters[sn]?.isEmpty ?? true) ||
          (cis != null &&
              cis.isNotEmpty &&
              (clusters[sn]?.length ?? 0) <= 1)) {
        rows.addAll(undated[sn] ?? const <ShowSource>[]);
      }
      if (rows.isNotEmpty) out[sn] = rows;
    }
    // Pack/unknown rows: undated always; dated only inside
    // the work's year span (+tol) when rival works exist, so
    // a remake pack never seats on the original. Single work:
    // every pack is this work's.
    final packRows = <ShowSource>[
      for (final s in packs)
        if (works.length == 1 ||
            showYearOf(s.year) == 0 ||
            (showYearOf(s.year) >= workLo - 3 &&
                showYearOf(s.year) <= workHi + 3))
          s,
    ];
    if (packRows.isNotEmpty) out[0] = packRows;
    return out;
  }

  /// Seasons proven only by a season-0 pack spec
  /// (AnimeDekho/HDPlay4u "1:1-26;3:1-13"); other sites'
  /// specs are not season maps, so they prove nothing here.
  List<int> _packSpecSeasons(ShowSource s) {
    if (s.season != 0 ||
        (s.site != 'animedekho' && s.site != 'hdplay4u')) {
      return const [];
    }
    final out = <int>[];
    for (final part in s.spec.split(';')) {
      final sn = int.tryParse(part.split(':').first.trim()) ?? 0;
      if (sn > 0 && sn <= 99 && !out.contains(sn)) out.add(sn);
    }
    return out;
  }

  /// Every season number of the work anchored by
  /// ([year], [season]) — for the card 'N Seasons' label and
  /// the mini selector union. Falls back to the union of
  /// catalogued seasons when rival eras make the anchor
  /// ambiguous (season numbers only, never merged sources).
  List<int> seasonNumbers(String title,
      {String type = 'tv', String year = '', int season = 0}) {
    final key = type == 'movie' ? showCleanKey(title) : showTitleKey(title);
    if (key.isEmpty) return const [];
    final work =
        _workSeasonRows(key, type, season, showYearOf(year));
    if (work != null) {
      return <int>{
        for (final sn in work.keys)
          if (sn > 0) sn,
        for (final p in work[0] ?? const <ShowSource>[])
          ..._packSpecSeasons(p),
      }.toList()
        ..sort();
    }
    final out = <int>{
      for (final s in _keyIndex[key] ?? const <ShowSource>[])
        if (!showIsMovieRow(s) && s.season > 0) s.season,
      for (final s in _keyIndex[key] ?? const <ShowSource>[])
        if (!showIsMovieRow(s)) ..._packSpecSeasons(s),
    }.toList()
      ..sort();
    return out;
  }

  /// DeeptoPlay exception: a Deepto Play title plays from Deepto Play,
  /// backup only MovieLinkBD + MLSBD.
  List<ShowSource> sourcesFor(String title,
      {String year = '',
      String type = '',
      int season = 0,
      int cardSeason = 0,
      String preferredSite = '',
      bool deeptoPlay = false}) {
    // (season reassigned for alias titles below)
    final key = type == 'movie' ? showCleanKey(title) : showTitleKey(title);
    // An alias title opened from old history/continue ("Gintama:
    // Enchousen", stored season 1) is really Season 3: its own
    // season wins or the season filter below seats Season 1
    // sources on the Season 3 detail. Same for a named-season
    // title ('Overlord II' stored season 1); an explicit
    // selector target season (>1) always wins over the name.
    final aliasSeason = animeAliasSeason(title);
    if (aliasSeason > 0 && season <= 1) season = aliasSeason;
    if (aliasSeason == 0 && season <= 1) {
      final named = animeNamedSeason(title);
      if (named != null) season = named.$1;
    }
    // Non-Latin titles clean to an empty key; matching '' would merge
    // every empty-key row into one wrong card. Caller falls back to
    // the card's own sources.
    if (key.isEmpty) return const [];
    var hits = List<ShowSource>.of(_keyIndex[key] ?? const []);
    // DeeptoPlay exception is decided BEFORE year/type filters: Deepto
    // years are often the platform year (90/121 rows have none, some
    // are future-dated), so the ±1 year filter could drop the Deepto
    // row itself or its MLBD backup and silently break part 14.
    // A same-name Deepto row of the OTHER type (Deepto film vs MLBD
    // series, or vice versa) must not hijack this card: the exception
    // only applies when a Deepto row can be this title, or the caller
    // explicitly opened a Deepto title (platform page / card tap).
    final deeptoApplies = deeptoPlay ||
        preferredSite == 'deeptoplay' ||
        hits.any((s) =>
            s.site == 'deeptoplay' &&
            ((type != 'movie' && type != 'tv') ||
                s.type == type ||
                s.type.isEmpty ||
                !hits.any((x) => x.site != 'deeptoplay' && x.type == type)) &&
            // Same guard for season: a Deepto Season 3 row must not
            // hijack the Season 2 card (and drop its real backups)
            // when a same-season backup exists.
            (season <= 0 ||
                s.season == 0 ||
                s.season == season ||
                !hits.any((x) =>
                    x.site != 'deeptoplay' &&
                    (x.season == 0 || x.season == season))));
    if (deeptoApplies) {
      hits = hits
          .where((s) =>
              s.site == 'deeptoplay' ||
              s.site == 'movielinkbd' ||
              s.site == 'mlsbd')
          .toList();
      if (season > 0) {
        final m =
            hits.where((s) => s.season == 0 || s.season == season).toList();
        if (m.any((s) => s.site == 'deeptoplay')) hits = m;
      }
      // Symmetric type guard inside the exception: a Deepto
      // film must not merge a same-name series backup, and a
      // Deepto series must not merge the same-name film, even
      // when no same-type backup exists (the old anti-empty
      // condition re-seated the other work). The Deepto row
      // itself is never dropped here.
      if (type == 'movie' || type == 'tv' || type == 'anime') {
        hits = hits
            .where((s) =>
                s.site == 'deeptoplay' ||
                showFamilyMatchesRow(type, season, s, cardTitle: title))
            .toList();
      }
      // MLSBD has zero rows in mlcat/sitecat/newcat/newcat2
      // (harness-counted), so the part-14 backup "MLBD + MLSBD"
      // was unreachable: MLSBD never appeared in Where/Source and
      // auto-next never tried it. Seat it as an honest search-only
      // backup (hasVideo false, no poster claimed): resolving it
      // fetches the MLSBD search page and follows only an
      // exact-title link (old TB_SITES pattern /?s=), never a
      // fuzzy first result. Deepto branch only — movie/series
      // Source otherwise stays catalogue-only.
      if (!hits.any((s) => s.site == 'mlsbd')) {
        hits = [
          ...hits,
          ShowSource(
            site: 'mlsbd',
            title: title,
            year: year,
            type: type == 'movie' ? 'movie' : 'tv',
            hasVideo: false,
            pageUrl:
                '${showSites['mlsbd']!.origin}/?s=${Uri.encodeQueryComponent(title)}',
            poster: '',
            dub: false,
            season: season,
            spec: '',
            meta: '',
            langs: '',
          ),
        ];
      }
      return sortSources(
          [for (final s in hits) if (!isHiddenUrl(s.pageUrl)) s],
          preferredSite: 'deeptoplay');
    }
    final y = showYearOf(year);
    // Symmetric family guard FIRST, no anti-empty fallback
    // when the caller stated a type: a series card must
    // never seat the same-title film (Taxi Driver 1976 as
    // Series Ep 1), a movie card never the series. An empty
    // result is honest; detail falls back to the card's own
    // identity-guarded sources.
    if (type == 'movie' || type == 'tv' || type == 'anime') {
      hits = hits
          .where((s) =>
              showFamilyMatchesRow(type, season, s, cardTitle: title))
          .toList();
    }
    // Work-era seating (one-card completeness): when the work
    // resolves, this season's sources are exactly its era
    // cluster rows + its pack rows, whichever card/season/year
    // the user entered from. The year guard below is only the
    // fallback for rival eras with an unmatched anchor (and
    // movie/untyped non-anime calls).
    var workSeated = false;
    if (season > 0 &&
        (type == 'tv' ||
            type == 'anime' ||
            (type.isEmpty && hits.any((s) => s.isAnime)))) {
      final work = _workSeasonRows(
          key, type.isEmpty ? 'tv' : type, season, y);
      if (work != null) {
        final allowed = <ShowSource>{
          ...?work[season],
          ...?work[0],
        };
        hits = [for (final s in hits) if (allowed.contains(s)) s];
        workSeated = true;
      }
    }
    // Anime sites year a title by its season/airing year, not the
    // series year (Demon Slayer S1: Anix/AnimeSuge 2019, ToonWorld
    // Season 1 row 2021), so the ±1 guard dropped real anime-site
    // rows from Where/Source (problem 9: only 2 sites shown).
    // Exact clean-key already matched; anime-site rows get ±3,
    // every other row keeps ±1 (remake safety: same-title anime
    // remakes are a decade apart, e.g. Hunter x Hunter 1999/2011).
    final animeTitle = type == 'anime' || hits.any((s) => s.isAnime);
    if (!workSeated && y > 0) {
      bool nearRow(ShowSource s) {
        final sy = showYearOf(s.year);
        if (sy == 0) return false;
        var tol = animeTitle && animeSites.contains(s.site) ? 3 : 1;
        // Cross-season pick from a season card: [year] is the
        // ENTRY season's year (Gintama S3 card = 2012) while
        // [season] is the target (S1 = 2006). The flat ±3/±1
        // guard dropped every dated target-season source, so
        // chips showed but nothing played. Allow the same
        // 3-years-per-season drift showSeasonContinuation
        // already trusts, in both directions; same-season
        // remake eras (cardSeason == season) keep the flat tol.
        if (cardSeason > 0 && season > 0 && cardSeason != season) {
          final drift = 3 * (season - cardSeason).abs() + 2;
          if (drift > tol) tol = drift;
        }
        return (sy - y).abs() <= tol ||
            showSeasonContinuation(
                cardYear: y, cardSeason: season, s: s);
      }

      final hasNear = hits.any(nearRow);
      // Rival = dated row of another era, not an earlier
      // season of this same series (Wednesday S1 2022 rows
      // must not make the undated HDPlay4u pack ambiguous
      // on the S2 2025 card).
      bool rivalRow(ShowSource s) {
        final sy = showYearOf(s.year);
        if (sy == 0 || nearRow(s)) return false;
        // Another season's dated row is not a rival ERA of the
        // target season (the season filter removes it below);
        // counting it as rival dropped the undated pack /
        // AnimeLok rows from cross-season Source lists.
        if (season > 0 && s.season > 0 && s.season != season) {
          return false;
        }
        final effSeason = s.season == 0 ? 1 : s.season;
        if (s.type != 'movie' &&
            season > 1 &&
            effSeason < season &&
            sy < y &&
            y - sy <= 3 * (season - effSeason) + 2) {
          return false;
        }
        return true;
      }

      final hasRival = hits.any(rivalRow);
      // Dated rival-era rows always leave. Undated rows are
      // ambiguous only when a rival era exists AND near dated
      // rows remain to carry the detail; otherwise they are
      // this work's own rows (KatDrama/KissAsian Taxi Driver,
      // HDPlay4u Wednesday pack) and stay.
      hits = hits.where((s) {
        if (showYearOf(s.year) > 0) return nearRow(s);
        return !(hasRival && hasNear);
      }).toList();
    } else if (!workSeated &&
        (type == 'movie' || type == 'tv' || type == 'anime')) {
      // Undated card over rival eras: dated rows of every era
      // would merge into one detail. Keep the undated rows
      // (the card's own shape) when they exist; a purely
      // dated pool keeps the old behaviour rather than
      // emptying Where. (Type identity both ways — film card
      // film rows only incl. MLBD anime films, series card
      // series rows only — is the row-aware family guard
      // above, applied before the year guard with no
      // anti-empty fallback.)
      if (_hasRivalEra(hits) &&
          hits.any((s) => showYearOf(s.year) == 0)) {
        hits = hits.where((s) => showYearOf(s.year) == 0).toList();
      }
    }
    if (!workSeated && season > 0) {
      // No anti-empty fallback: another season's rows are
      // not this season's sources (Wednesday S2 as Ep 1).
      hits =
          hits.where((s) => s.season == 0 || s.season == season).toList();
    }
    final anime = type == 'anime' || hits.any((s) => s.isAnime);
    // KatDrama primary (part 16): a browse-row preferredSite (usually
    // MLBD, first catalogue hit) must not demote KatDrama. Every other
    // catalogue source stays in Source, manually changeable in detail.
    final preferred = hits.any((s) => s.site == 'katdrama') &&
            preferredSite != 'katdrama'
        ? ''
        : preferredSite;
    // deeptoApplies was false (same-name Deepto row of another
    // type/season): sourceRank still ranks deeptoplay -20, so
    // leaving it here hijacked a MovieLinkBD title into
    // Deepto-first playback with unrestricted backups — neither
    // the MLBD-favourite rule nor the Deepto backup-only rule.
    // Drop the mismatched row when real sources remain; a
    // Deepto-only title keeps its only source.
    final nonDeepto = [
      for (final s in hits)
        if (s.site != 'deeptoplay' && !isHiddenUrl(s.pageUrl)) s
    ];
    return sortSources(
        nonDeepto.isNotEmpty
            ? nonDeepto
            : [for (final s in hits) if (!isHiddenUrl(s.pageUrl)) s],
        anime: anime, preferredSite: preferred);
  }

  ShowItem _item(List<ShowSource> group,
      {bool anime = false,
      String preferredSite = '',
      String posterOverride = ''}) {
    final sorted =
        sortSources(group, anime: anime, preferredSite: preferredSite);
    final first = sorted.first;
    var poster = badPoster(posterOverride) ? '' : posterOverride;
    if (poster.isEmpty) {
      // Deepto titles keep Deepto's own thumbnail (part 14/25), even if a
      // backup source sorted first for another reason.
      for (final s in sorted) {
        if (s.site == 'deeptoplay' && !badPoster(s.poster)) {
          poster = s.poster;
          break;
        }
      }
    }
    if (poster.isEmpty) {
      // Bangladeshi-platform titles keep the BD-tagged source's own
      // poster on the card too (part 25), not whichever backup site
      // sorted first.
      for (final s in sorted) {
        if (_isBdTagged(s) && !badPoster(s.poster)) {
          poster = s.poster;
          break;
        }
      }
    }
    if (poster.isEmpty) {
      for (final s in sorted) {
        // Poster only from the same family: the film's poster
        // on a series card is the same identity leak as its
        // year (Taxi Driver).
        if (!badPoster(s.poster) &&
            showIsMovieRow(s) == showIsMovieRow(first)) {
          poster = s.poster;
          break;
        }
      }
    }
    var year = first.year;
    if (year.isEmpty) {
      // Borrow only within identity: same family, preferring
      // this season's rows (S2 card = S2 year), else the
      // season-<=1 start year (undated Taxi Driver series
      // card = 2021, never the film's 1976), else the
      // earliest same-family year. Rank order alone borrowed
      // whichever MLBD row the unstable sort left first.
      ShowSource? best;
      var bestYear = 0;
      for (final s in sorted) {
        if (showIsMovieRow(s) != showIsMovieRow(first)) continue;
        final sy = showYearOf(s.year);
        if (sy == 0) continue;
        // A future year borrowed from a backup with no video
        // proof labelled an old/undated card as an unreleased
        // title (problem 39); proven future rows keep theirs.
        if (sy > DateTime.now().year && !s.hasVideo) continue;
        final seasonFit = first.type == 'movie'
            ? 0
            : first.season > 1
                ? (s.season == first.season ? 0 : 1)
                : (s.season <= 1 ? 0 : 1);
        final bestFit = best == null
            ? 9
            : first.type == 'movie'
                ? 0
                : first.season > 1
                    ? (best.season == first.season ? 0 : 1)
                    : (best.season <= 1 ? 0 : 1);
        if (best == null ||
            seasonFit < bestFit ||
            (seasonFit == bestFit && sy < bestYear)) {
          best = s;
          bestYear = sy;
        }
      }
      if (best != null) year = best.year;
    }
    // Card shows "Season N" separately; don't repeat it in the title.
    // A title that IS only "Season 2" must not strip to an empty card.
    var cardTitle = first.title;
    if (first.season > 0) {
      final stripped = first.title
          .replaceAll(
              RegExp(r'\s*[-–:]?\s*(season\s*\d{1,2}|s\d{1,2})\s*$',
                  caseSensitive: false),
              '')
          .trim();
      if (stripped.isNotEmpty) cardTitle = stripped;
      // Named-season title ('Overlord II', 'Bungo Stray Dogs
      // 4') / proven Final Season alias: card title is the
      // base work, season shows separately like 'Season N'.
      if (animeNamedSeason(cardTitle) != null) {
        final base = cardTitle
            .replaceAll(
                RegExp(r'\s*[-–:]?\s*(ii|iii|iv|v|vi|[2-9])\s*$',
                    caseSensitive: false),
                '')
            .trim();
        if (base.isNotEmpty) cardTitle = base;
      } else if (animeAliasSeason(first.title) > 0) {
        final base = cardTitle
            .replaceAll(
                RegExp(
                    r'\s*[-–:,]?\s*(the\s+)?final(\s+season)?'
                    r'(\s*,?\s*part\s*\d)?\s*$',
                    caseSensitive: false),
                '')
            .trim();
        if (base.isNotEmpty) cardTitle = base;
      }
    }
    // A merged group can seat a season-0 pack source first
    // (AnimeDekho ahead of MLBD): the card is still Season 1.
    var cardSeason = first.season;
    if (cardSeason == 0) {
      for (final s in sorted) {
        if (s.season > 0) {
          cardSeason = s.season;
          break;
        }
      }
    }
    // Pack seated first carries the pack/latest year; the
    // card is this season, so its year is this season's
    // earliest dated row year when one exists.
    if (first.season == 0 && cardSeason > 0) {
      var seasonYear = 0;
      for (final s in sorted) {
        if (s.season != cardSeason) continue;
        final sy = showYearOf(s.year);
        if (sy > 0 && (seasonYear == 0 || sy < seasonYear)) {
          seasonYear = sy;
        }
      }
      if (seasonYear > 0) year = '$seasonYear';
    }
    // Whole-work season list for anime cards (label + mini
    // selector): every duplicate/site/season card carries it,
    // entry season stays this card's season.
    final seasons = first.type != 'movie' &&
            sorted.any((s) => s.isAnime) &&
            !showIsMovieRow(first)
        ? seasonNumbers(cardTitle,
            type: first.type, year: year, season: cardSeason)
        : const <int>[];
    return ShowItem(
      title: cardTitle,
      year: year,
      type: first.type,
      poster: poster,
      season: cardSeason,
      sources: sorted,
      seasons: seasons,
    );
  }

  /// Season a card seats as: an anime season-0 pack/unknown row
  /// (AnimeDekho multi-season pack, AnimeLok undated row) joins
  /// the Season 1 card when one exists instead of showing as a
  /// duplicate season-less card beside it. Its sources still
  /// reach later seasons through sourcesFor (season 0 matches
  /// every season there).
  int _effectiveSeason(ShowSource s) {
    if (s.season != 0 || showIsMovieRow(s) || !s.isAnime) return s.season;
    final sib = _keyIndex[s.key] ?? const <ShowSource>[];
    return sib.any((x) => x.season == 1 && !showIsMovieRow(x)) ? 1 : 0;
  }

  /// Repeat-query cache (24-entry LRU): search() scans all ~87k
  /// sources synchronously on the UI thread, and the same query
  /// recurs (backspace, continue row, detail similar row).
  final Map<String, List<ShowItem>> _searchCache = {};

  /// Instant catalogue search: every word must match, exact/starts-with
  /// first, duplicate cards from different sources merged into one item
  /// whose Source list keeps every site.

  List<ShowItem> search(String query, {int limit = 60}) {
    if (limit <= 0) return const []; // take(-1) throws RangeError
    final cacheKey = '$limit|$query';
    final hit = _searchCache.remove(cacheKey);
    if (hit != null) {
      _searchCache[cacheKey] = hit; // LRU refresh
      return List.of(hit); // caller may hold/mutate its own list
    }
    final out = _searchUncached(query, limit: limit);
    _searchCache[cacheKey] = out;
    if (_searchCache.length > 24) {
      _searchCache.remove(_searchCache.keys.first);
    }
    return List.of(out);
  }

  List<ShowItem> _searchUncached(String query, {int limit = 60}) {
    // A pasted mega-query made every-word matching scan 86k titles
    // once per word; cap length/words and dedupe repeated words.
    final capped = query.runes.length > 240
        ? String.fromCharCodes(query.runes.take(240))
        : query;
    final q = showNorm(capped);
    if (q.isEmpty) return const [];
    var words = <String>[];
    for (final w in q.split(' ')) {
      if (!words.contains(w)) words.add(w);
      if (words.length >= 16) break;
    }
    // "Squid Game season 2": the season is a card dimension, not
    // title text — word "2" substring-matched the year 2023 and
    // Season 1 cards ranked in. Parse it out, rank that season
    // first, never filter the rest away. Same for "S02" form.
    var querySeason = 0;
    final seasonAt = words.indexWhere(
        (w) => w == 'season' || RegExp(r'^s\d{1,2}$').hasMatch(w));
    if (seasonAt >= 0 && words.length > 1) {
      if (words[seasonAt] == 'season' &&
          seasonAt + 1 < words.length &&
          RegExp(r'^\d{1,2}$').hasMatch(words[seasonAt + 1])) {
        querySeason = int.parse(words[seasonAt + 1]);
        words = [
          for (var i = 0; i < words.length; i++)
            if (i != seasonAt && i != seasonAt + 1) words[i]
        ];
      } else if (words[seasonAt] != 'season') {
        querySeason = int.parse(words[seasonAt].substring(1));
        words = [
          for (var i = 0; i < words.length; i++)
            if (i != seasonAt) words[i]
        ];
      }
      if (words.isEmpty) {
        words = q.split(' ');
        querySeason = 0;
      }
    }
    // "Dune 2021" / "Squid Game 2021" returned NOTHING: the year is
    // not in normTitle, so every-word matching failed (round11
    // harness). A year word beside title words is a disambiguator:
    // match on the title words, rank year-matching groups first,
    // never filter the rest out. A lone year ("1917") stays a title,
    // and with two year words ("1917 2019", "Blade Runner 2049
    // 2017") only the last is the disambiguator — the first is the
    // title itself. "1917 movie" keeps 1917 as the title too.
    var queryYear = 0;
    if (words.length > 1) {
      final yearIdx = [
        for (var i = 0; i < words.length; i++)
          if (RegExp(r'^(19|20)\d{2}$').hasMatch(words[i])) i
      ];
      if (yearIdx.isNotEmpty) {
        final drop = yearIdx.last;
        final rest = [
          for (var i = 0; i < words.length; i++)
            if (i != drop) words[i]
        ];
        const filler = {'movie', 'film', 'series', 'show', 'full', 'hd'};
        final titleWords =
            rest.where((w) => !filler.contains(w)).toList();
        if (titleWords.isNotEmpty) {
          queryYear = int.parse(words[drop]);
          // Two years: keep the title year, drop only the last.
          // One year: filler words go with it.
          words = yearIdx.length >= 2 ? rest : titleWords;
        } else if (rest.isNotEmpty) {
          // "1917 movie": only filler beside the year, so the year
          // IS the title and the filler goes.
          words = [words[drop]];
        }
      }
    }
    final titleQ = words.join(' ');
    final cleanQ = showTitleKey(capped);
    // Alias/named-season query ("gintama enchousen",
    // "overlord ii") ranks its real season first, same as an
    // explicit "season 3" query; the card still opens with
    // every season in the selector.
    if (querySeason == 0) querySeason = animeAliasSeason(capped);
    if (querySeason == 0) {
      querySeason = animeNamedSeason(capped)?.$1 ?? 0;
    }
    final groups = <String, List<ShowSource>>{};
    final score = <String, int>{};
    final yearHit = <String, bool>{};
    // Year clusters ride in the group key era (see _groupKey):
    // same title+family+season from a far-apart year is a
    // remake/reboot, not the same card (Hunter x Hunter
    // 1999 vs 2011, Dune 1984 vs 2021). Known years within 3
    // merge (anime sites year by season/airing); an undated
    // row joins the single dated cluster, else its own
    // era-0 card rather than guessing an era.
    for (final s in sources) {
      final norm = s.normTitle;
      if (!words.every(norm.contains)) continue;
      // One card per title+season for anime (duplicate
      // exception): the family+era group key merges MLBD
      // 'anime' with Anix 'tv' and seats the season-0 pack
      // as Season 1, without merging a remake era or film.
      final sy = int.tryParse(s.year) ?? 0;
      final gk = _groupKey(s);
      (groups[gk] ??= []).add(s);
      if (queryYear > 0 && sy == queryYear) yearHit[gk] = true;
      final sc = norm == titleQ
          ? 0
          : norm.startsWith(titleQ)
              ? 1
              : s.key == cleanQ
                  ? 2
                  : 3;
      if (sc < (score[gk] ?? 9)) score[gk] = sc;
    }
    // Anime season-0 pack/unknown groups join Season 1 (see
    // _effectiveSeason; _groupKey already seats anime packs
    // there, this catches a mixed group it could not); only
    // when a Season 1 card exists, so a lone pack keeps its
    // own honest season-less card. The Season 1 target is
    // era-suffixed, so match its key|series|1 prefix.
    for (final gk in groups.keys.toList()) {
      final parts = gk.split('|');
      if (parts.length < 3 || parts[1] != 'series' || parts[2] != '0') {
        continue;
      }
      final prefix = '${parts[0]}|series|1|';
      final targets =
          groups.keys.where((k) => k.startsWith(prefix)).toList();
      final group = groups[gk]!;
      if (targets.isEmpty || !group.any((s) => s.isAnime)) {
        continue;
      }
      final target = targets.first;
      groups[target]!.addAll(group);
      groups.remove(gk);
      final sc = score.remove(gk) ?? 9;
      if (sc < (score[target] ?? 9)) score[target] = sc;
      if (yearHit.remove(gk) ?? false) yearHit[target] = true;
    }
    int seasonOfKey(String k) {
      final parts = k.split('|');
      return parts.length >= 3 ? int.tryParse(parts[2]) ?? 0 : 0;
    }
    // Franchise order (Gintama screenshots 2026-12-27): when the
    // query is the exact title of an anime series, its seasons
    // come first ascending, then the exact-title film, then
    // spin-offs/movies chronologically — not এলোমেলো by group
    // size with spin-offs mixed between seasons. Other searches
    // keep the old exact/starts-with ranking.
    final franchise = cleanQ.isNotEmpty &&
        groups.entries.any((e) =>
            e.key.split('|').first == cleanQ &&
            e.value.any((s) => s.isAnime));
    (int, int, int) tierOf(String k) {
      if (!franchise) return (9, 0, 0);
      final parts = k.split('|');
      final key = parts.first;
      final fam = parts.length > 1 ? parts[1] : '';
      final yrs = [
        for (final s in groups[k]!)
          if ((int.tryParse(s.year) ?? 0) > 0) int.parse(s.year),
      ];
      final yr = yrs.isEmpty ? 9999 : yrs.reduce((a, b) => a < b ? a : b);
      if (key == cleanQ && fam == 'series' && seasonOfKey(k) > 0) {
        return (0, seasonOfKey(k), yr);
      }
      if (key == cleanQ && fam == 'series') return (1, 0, yr);
      if (key == cleanQ && fam == 'movie') return (2, 0, yr);
      if (key.startsWith('$cleanQ ')) {
        return (3, yr, fam == 'series' ? 0 : 1);
      }
      return (4, yr, 0);
    }

    final tiers = {for (final k in groups.keys) k: tierOf(k)};
    final keys = groups.keys.toList()
      ..sort((a, b) {
        if (querySeason > 0) {
          final sa = seasonOfKey(a) == querySeason &&
              a.split('|').first == cleanQ;
          final sb = seasonOfKey(b) == querySeason &&
              b.split('|').first == cleanQ;
          if (sa != sb) return sa ? -1 : 1;
        }
        if (queryYear > 0) {
          final ya = yearHit[a] ?? false;
          final yb = yearHit[b] ?? false;
          if (ya != yb) return ya ? -1 : 1;
        }
        if (franchise) {
          final ta = tiers[a]!;
          final tb = tiers[b]!;
          var c = ta.$1.compareTo(tb.$1);
          if (c != 0) return c;
          c = ta.$2.compareTo(tb.$2);
          if (c != 0) return c;
          c = ta.$3.compareTo(tb.$3);
          if (c != 0) return c;
          // Same year spin-offs alphabetical (Silver Soul Arc
          // before its Second Half War), then bigger group.
          c = a.compareTo(b);
          if (c != 0 && ta.$1 == 3) return c;
        }
        final c = (score[a] ?? 9).compareTo(score[b] ?? 9);
        if (c != 0) return c;
        final n = groups[b]!.length.compareTo(groups[a]!.length);
        if (n != 0) return n;
        // Dart sort is not stable: deterministic tie-break so equal
        // cards do not swap places between keystrokes.
        return a.compareTo(b);
      });
    return [
      for (final k in keys.take(limit))
        _item(groups[k]!,
            anime: groups[k]!.any((s) => s.isAnime)),
    ];
  }

  /// Browse rows without TMDB: deduped poster cards from the catalogue.
  /// [filter] matches type, site, or a meta genre/lang word.
  final Map<String, List<ShowItem>> _browseCache = {};

  /// Cached per-site anime lists for browseAnime (see there);
  /// dropped by shedMemory.
  Map<String, List<ShowSource>>? _animePerSite;

  int _warmAt = 0;

  /// Build posterOk/browseHay for the next [slice] rows; returns
  /// true when every row is warm. First word-browse otherwise
  /// builds both for up to ~86k rows in one synchronous scan
  /// (measured 2.8 s for a full scan in a desktop debug harness;
  /// the old code paid that on EVERY scan). Callers drive this
  /// from idle slices so no single frame pays it all.
  bool warmRowCaches([int slice = 2000]) {
    final end =
        _warmAt + slice > sources.length ? sources.length : _warmAt + slice;
    for (var i = _warmAt; i < end; i++) {
      sources[i].posterOk;
      sources[i].browseHay;
    }
    _warmAt = end;
    return _warmAt >= sources.length;
  }

  /// platformItems results (key name|adult|limit), 8-entry LRU:
  /// every platform tap re-scanned the whole pool + sourcesFor per
  /// tagged group on the UI thread, including back-and-forth taps.
  /// Sources are immutable for the catalogue's life, so a hit is
  /// exact; bounded because one entry can hold 1500 items.
  final Map<String, List<ShowItem>> _platformCache = {};

  List<ShowItem> browse(
      {String type = '', String site = '', String word = '',
      int skip = 0, int limit = 24}) {
    if (limit <= 0) return const [];
    if (skip < 0) skip = 0;
    final cacheKey = '$type|$site|$word|$skip|$limit';
    final cached = _browseCache[cacheKey];
    if (cached != null) return cached;
    final seen = <String>{};
    final out = <ShowItem>[];
    var skipped = 0;
    for (final s in sources) {
      if (!s.posterOk || !s.hasVideo) continue;
      if (type.isNotEmpty && s.type != type) continue;
      if (isWrestlingEventTitle(s.title)) continue;
      if (site.isNotEmpty && s.site != site) continue;
      if (word.isNotEmpty) {
        final hay = s.browseHay;
        if (!hay.contains(word) && !_containsFlat(hay, word)) {
          continue;
        }
      }
      final effSeason = _effectiveSeason(s);
      final gk = _groupKey(s);
      if (!seen.add(gk)) continue;
      if (skipped < skip) {
        skipped++;
        continue;
      }
      final group = sourcesFor(s.title,
          year: s.year,
          type: s.type,
          season: effSeason,
          preferredSite: s.site);
      // Empty clean-key (non-Latin title): sourcesFor is [], and
      // _item([]) crashed on sorted.first. The row itself is the card.
      out.add(_item(group.isEmpty ? [s] : group,
          anime: group.any((x) => x.isAnime)));
      if (out.length >= limit) break;
    }
    _browseCache[cacheKey] = out;
    return out;
  }

  /// Anime rows from EVERY anime site in the catalogue, round-robin
  /// in old priority order (Anix, Aniwatch, AnimeSuge lead), not
  /// Anix alone: AnimeSuge 10,345 + AnimeLok 8,836 + AnimeDekho
  /// 1,250 + ToonWorld 769 + Aniwatch 509 rows were seated but no
  /// Anime row ever surfaced them. Cards still merge all sources.
  List<ShowItem> browseAnime(
      {String type = '',
      String word = '',
      int skip = 0,
      int limit = 24,
      Set<String> exclude = const {}}) {
    if (limit <= 0) return const [];
    if (skip < 0) skip = 0;
    // [exclude] carries the cards already seated in earlier Anime
    // rows on the same page (group keys `key|type|season` and item
    // ids): a multi-genre title legitimately belongs to Comedy AND
    // Fantasy, but showing the same card at the head of every row
    // read as repetition (problem 8), so later rows fill with the
    // next matching titles instead. Search/detail are untouched and
    // a different season is a different card, never excluded. The
    // result depends on [exclude], so it bypasses the browse cache.
    final cacheKey = 'anime|$type|$word|$skip|$limit';
    if (exclude.isEmpty) {
      final cached = _browseCache[cacheKey];
      if (cached != null) return cached;
    }
    const order = [
      'anix', 'aniwatch', 'animesuge', 'animelok', 'animedekho',
      'toonworld', 'movielinkbd',
    ];
    // Per-site anime lists built once, not per call: the Anime
    // chip calls browseAnime 6x (skip/type variants) and each call
    // re-scanned all ~87k sources and re-allocated ~22k-entry
    // lists in the same build frame. Type filter applies while
    // walking the cached lists below.
    var perSite = _animePerSite;
    if (perSite == null) {
      perSite = <String, List<ShowSource>>{
        for (final site in order) site: <ShowSource>[],
      };
      for (final s in sources) {
        // Cheap field checks first, poster verdict NOT here: the
        // old order ran badPoster (Uri parse + regex) over all
        // ~87k rows to build this index, most of them non-anime,
        // inside the first Anime row's frame (problem 5). The
        // walk below checks posterOk only for candidates it
        // actually visits; the seated rows are identical.
        if (!s.isAnime || !s.hasVideo) continue;
        perSite[s.site]?.add(s);
      }
      _animePerSite = perSite;
    }
    final seen = <String>{};
    final out = <ShowItem>[];
    final at = <String, int>{for (final site in order) site: 0};
    var skipped = 0;
    var progressed = true;
    while (out.length < limit && progressed) {
      progressed = false;
      for (final site in order) {
        final list = perSite[site]!;
        while (at[site]! < list.length) {
          final s = list[at[site]!];
          at[site] = at[site]! + 1;
          progressed = true;
          if (!s.posterOk) continue;
          if (type.isNotEmpty && s.type != type) continue;
          // Website genre division (old AN_G rows): genre word in
          // the catalogue meta haystack, same match rule as browse.
          if (word.isNotEmpty) {
            final hay = s.browseHay;
            if (!hay.contains(word) && !_containsFlat(hay, word)) {
              continue;
            }
          }
          final effSeason = _effectiveSeason(s);
          final gk = _groupKey(s);
          if (!seen.add(gk)) continue;
          if (skipped < skip) {
            skipped++;
            break;
          }
          // Already seated in an earlier row: keep scanning this
          // site for the replacement instead of ending its
          // round-robin turn short (problem 8 fill).
          final gkParts = gk.split('|');
          if (exclude.contains(gk) ||
              (gkParts.length >= 3 &&
                  exclude.contains(
                      '${gkParts[0]}|${gkParts[1]}|${gkParts[2]}'))) {
            continue;
          }
          final group = sourcesFor(s.title,
              year: s.year,
              type: s.type,
              season: effSeason,
              preferredSite: s.site);
          final item = _item(group.isEmpty ? [s] : group, anime: true);
          // Card type/season come from the sorted group, which can
          // differ from this row's: the id check catches the repeat
          // the group-key check above could not see.
          if (exclude.contains(item.id)) continue;
          out.add(item);
          break;
        }
        if (out.length >= limit) break;
      }
    }
    if (exclude.isEmpty) _browseCache[cacheKey] = out;
    return out;
  }

  /// Platform page titles (parts 26-27): catalogue rows actually tagged
  /// with the platform (cinedoze meta "Hoichoi Originals" etc., Deepto
  /// rows), merged across sites like search. Adult platforms read the
  /// gated adult lane and only when [adult] is true (18+ gate checked by
  /// caller). Poster prefers the tagged source's own poster (part 25).
  List<ShowItem> platformItems(String name,
      {bool adult = false, int limit = 1500}) {
    if (limit <= 0) return const [];
    // Defence in depth (part 27): an adult platform without the
    // verified 18+ gate returns nothing, whoever calls this — the
    // chip gate is not the only line of defence.
    if (adultPlatforms.contains(name) && !adult) return const [];
    final cacheKey = '$name|$adult|$limit';
    final hit = _platformCache.remove(cacheKey);
    if (hit != null) {
      _platformCache[cacheKey] = hit; // LRU refresh
      return List.of(hit); // caller may hold/mutate its own list
    }
    final aliases = _normAliases(
        _platformAliases[name.toLowerCase()] ?? [name.toLowerCase()]);
    final pool = adult ? [...sources, ...adultSources] : sources;
    final groups = <String, List<ShowSource>>{};
    final taggedPoster = <String, String>{};
    final taggedFirst = <String, ShowSource>{};
    final taggedAll = <String, List<ShowSource>>{};
    for (final s in pool) {
      if (!_platformTagged(s, aliases)) continue;
      // [adult] means the caller verified the 18+ gate: adult-flagged
      // rows then surface on their own platform too (17 Hoichoi, 17
      // Netflix, 20 Prime rows were unreachable on every page).
      // With the gate off the pool already excludes adultSources.
      final gk = _groupKey(s);
      if (!groups.containsKey(gk)) {
        // Tagged source itself first (adult-lane rows are not in _byKey,
        // so sourcesFor alone would lose the Ullu source), then every
        // non-adult catalogue source for the same title.
        final merged = sourcesFor(s.title,
            year: s.year, type: s.type, season: s.season);
        groups[gk] = [
          s,
          for (final m in merged)
            // Empty pageUrl is not an identity: two distinct
            // empty-page sources must both stay (pageUrl equality
            // alone dropped every empty-page backup).
            if ((s.pageUrl.isEmpty || m.pageUrl != s.pageUrl) &&
                // An adult-platform title must not be hijacked by the
                // DeeptoPlay exception via a same-name Deepto backup:
                // Ullu/ALTT stays primary on its own page (part 27).
                !(adultPlatforms.contains(name) &&
                    m.site == 'deeptoplay'))
              m,
        ];
      }
      taggedFirst.putIfAbsent(gk, () => s);
      final tagged = taggedAll[gk] ??= <ShowSource>[];
      if (!tagged.any((x) =>
          x.site == s.site &&
          x.pageUrl == s.pageUrl &&
          (s.pageUrl.isNotEmpty || x.title == s.title))) {
        tagged.add(s);
      }
      if (!badPoster(s.poster)) {
        taggedPoster.putIfAbsent(gk, () => s.poster);
      }
    }
    // Bangladeshi static catalogue (part 25/26): Toffee had 0 tagged
    // rows, Bioscope/Klikk/Chorki/Bongo only a tagged subset. Static
    // own poster wins over the tagged poster; a static-only title
    // still shows (sources merged from the catalogue, possibly none —
    // the platform page then says so honestly instead of a dead Play).
    final staticExtra = <ShowItem>[];
    if (bangladeshiPlatforms.contains(name)) {
      final staticSeen = <String>{};
      for (final r in _bdStaticRows) {
        if (r[0] != name || badPoster(r[2])) continue;
        final clean = showCleanKey(r[1]);
        if (clean.isEmpty) continue;
        final type = r[3] == 'm' ? 'movie' : 'tv';
        final season = seasonOfTitle(r[1]);
        // A static film must not be suppressed by (or overwrite the
        // poster of) a same-name series group, and vice versa: the
        // old any-type prefix match did both. Season 0 static rows
        // may poster any season group of the right type.
        final existing = groups.keys.where((k) {
          final parts = k.split('|');
          if (parts.length < 3 || parts[0] != clean) return false;
          final typeOk = type == 'movie'
              ? parts[1] == 'movie'
              : parts[1] == 'series';
          final seasonOk =
              season == 0 || parts[2] == '$season' || parts[2] == '0';
          return typeOk && seasonOk;
        }).toList();
        if (existing.isNotEmpty) {
          taggedPoster[existing.first] = r[2];
          continue;
        }
        if (!staticSeen.add('$clean|$type|$season')) continue;
        staticExtra.add(ShowItem(
          title: r[1],
          year: _yearOf(r[4]),
          type: type,
          poster: r[2],
          season: season,
          sources: sourcesFor(r[1],
              year: r[4], type: type, season: season),
        ));
      }
    }
    final keys = groups.keys.toList()
      ..sort((a, b) {
        final n = groups[b]!.length.compareTo(groups[a]!.length);
        // Dart sort is not stable: equal-size groups swapped places
        // between platform-page opens without a tie-break.
        return n != 0 ? n : a.compareTo(b);
      });
    final taggedLimit =
        limit > staticExtra.length ? limit - staticExtra.length : 0;
    final result = <ShowItem>[
      ...staticExtra.take(limit),
      for (final k in keys.take(taggedLimit))
        () {
          final item = _item(groups[k]!,
              anime: groups[k]!.any((s) => s.isAnime),
              posterOverride: taggedPoster[k] ?? '');
          final first = taggedFirst[k];
          // _item re-sorts by site rank, which demotes the tagged
          // platform source (Ullu/ALTT lane, unknown rank) below backup
          // sites: the platform's own source stays primary (part 27).
          // Only adult-platform lane rows need this: a Netflix/Hoichoi
          // tag must not demote MovieLinkBD playback on its own page.
          if (first == null || !adultPlatforms.contains(name)) {
            return item;
          }
          // Every tagged adult-platform source stays ahead of backups,
          // not only the first (Ullu + ALTT rows for one title).
          final front = taggedAll[k] ?? [first];
          // Empty pageUrl in front must not evict every empty-page
          // backup from Source (identity is site+page, or the exact
          // object when the page is unknown).
          bool isFront(ShowSource s) => front.any((x) =>
              identical(x, s) ||
              (x.pageUrl.isNotEmpty &&
                  x.site == s.site &&
                  x.pageUrl == s.pageUrl));
          return ShowItem(
              title: item.title,
              year: item.year,
              type: item.type,
              poster: item.poster,
              season: item.season,
              seasons: item.seasons,
              sources: [
                ...front,
                for (final s in item.sources)
                  if (!isFront(s)) s,
              ]);
        }(),
    ];
    if (_platformCache.length >= 8) {
      _platformCache.remove(_platformCache.keys.first);
    }
    _platformCache[cacheKey] = result;
    return List.of(result);
  }

  /// Separate season cards for a multi-season title (part 19).
  /// Work-era identity (one-card completeness): whichever card
  /// opened the detail — late season, pack, MLBD-only, alias/
  /// named-season title — the selector lists EVERY season of
  /// that work, each card carrying that season's merged
  /// sources (+ pack rows). [season] is the entry card's
  /// season, anchoring rival-era choice with [year].
  List<ShowItem> seasonCards(String title,
      {String type = 'tv', String year = '', int season = 0}) {
    if (type == 'movie') return const [];
    final key = showTitleKey(title);
    if (key.isEmpty) return const [];
    final entrySeason = season > 0
        ? season
        : (animeAliasSeason(title) > 0
            ? animeAliasSeason(title)
            : (animeNamedSeason(title)?.$1 ?? 0));
    final work =
        _workSeasonRows(key, type, entrySeason, showYearOf(year));
    final bySeason = <int, List<ShowSource>>{};
    if (work != null) {
      final packs = work[0] ?? const <ShowSource>[];
      for (final e in work.entries) {
        if (e.key <= 0) continue;
        bySeason[e.key] = [...e.value, ...packs];
      }
    } else {
      // Rival eras + unmatched anchor: old identity guard,
      // now both directions (cardSeason = entry season, not
      // the row's own — that made continuation unreachable).
      for (final s in _keyIndex[key] ?? const <ShowSource>[]) {
        if (!showFamilyMatchesRow(type, s.season, s,
            cardTitle: title)) {
          continue;
        }
        if (showYearOf(year) > 0 &&
            !showIdentityMatches(
                cardType: type,
                cardYear: year,
                cardSeason: entrySeason > 0 ? entrySeason : s.season,
                s: s,
                cardTitle: title)) {
          continue;
        }
        (bySeason[s.season] ??= []).add(s);
      }
      if (bySeason.containsKey(1) && bySeason.containsKey(0)) {
        bySeason[1] = [...bySeason[1]!, ...bySeason[0]!];
      }
    }
    // Pack-spec season chips (playback lane): a season that
    // exists ONLY inside a season-0 pack spec (AnimeDekho/
    // HDPlay4u "1:1-26;3:1-13") still gets its chip, in the
    // work branch and the rival-era fallback alike; the pack
    // row already passed the era/family guards above.
    final packRows = <ShowSource>{
      ...(bySeason[0] ?? const <ShowSource>[]),
      if (work != null) ...(work[0] ?? const <ShowSource>[]),
    };
    for (final p in packRows) {
      for (final sn in _packSpecSeasons(p)) {
        final rows = bySeason[sn] ??= <ShowSource>[];
        if (!rows.contains(p)) rows.add(p);
      }
    }
    if (bySeason.keys.every((sn) => sn <= 0) && packRows.isNotEmpty) {
      // Pack-only work with no spec seasons: one season-less
      // card, honestly.
      final packs = packRows.toList();
      return [_item(packs, anime: packs.any((s) => s.isAnime))];
    }
    final seasons = bySeason.keys.where((s) => s > 0).toList()..sort();
    return [
      for (final sn in seasons)
        _item(bySeason[sn]!, anime: bySeason[sn]!.any((s) => s.isAnime)),
    ];
  }
}

// ---------------------------------------------------------------------------
// Server / quality options from catalogue spec (parts 17-22)
// ---------------------------------------------------------------------------

const Map<String, List<String>> _embedHosts = {
  // Current hosts from the live rtally player chunk (2026-12-25):
  // filemoon.sx/abyss.to/vidmoly.to catalogue hosts are dead/404.
  'vh': ['https://vidhideplus.com/v/', 'VidHide'],
  'fm': ['https://bysewihe.com/e/', 'FileMoon'],
  'sw': ['https://hglink.to/e/', 'StreamWish'],
  'lu': ['https://lulustream.com/e/', 'LuluVid'],
  'va': ['https://vidara.to/e/', 'Vidara'],
  'tu': ['https://turbonewvid.com/t/', 'TurboVid'],
  'vm': ['https://vidmoly.org/embed-', 'Vidmoly'],
  'ab': ['https://abyss.rtally.xyz/?v=', 'Abyss'],
  'su': ['https://strmup.cc/', 'StreamUp'],
  'so': ['https://embedorigin.cc/e/', 'StreamOrigin'],
  'xf': ['https://framestream.cv/e/', 'FrameStream'],
};

/// 1080p is the primary quality; higher/lower stay available after it.
int qualityRank(int q) {
  const order = [1080, 2160, 1440, 720, 480, 0, 360, 240];
  final i = order.indexOf(q);
  return i < 0 ? 9 : i;
}

List<StreamOption> sortOptions(List<StreamOption> list) {
  // Central ad gate for every Show list (spec / extract / download
  // resolve / MLBD worker / merged): hard ads always go, playable
  // preview/guide rows go; a non-direct download pack keeps its
  // row for Downloads even if its name carries a preview word.
  final out = list
      .where((o) =>
          !isHardAdStreamUrl(o.url) &&
          (o.isDownload && !o.isDirect || !isAdStreamUrl(o.url)))
      .toList();
  out.sort((a, b) {
    if (a.isPlayable != b.isPlayable) return a.isPlayable ? -1 : 1;
    if (a.isDirect != b.isDirect) return a.isDirect ? -1 : 1;
    final q = qualityRank(a.quality).compareTo(qualityRank(b.quality));
    if (q != 0) return q;
    return a.label.compareTo(b.label);
  });
  return out;
}

/// Rtally only: highest PROVEN quality first, and the player must
/// actually RECEIVE that quality (Ruposh phone FAIL 2026-12-26
/// twice: Rtally played low). Fix2 seated the HLS master first,
/// but ExoPlayer adaptive selection starts on a low variant and
/// on the phone VPN often stays there, so a proven-1080 master
/// still decoded 480p. Now each Rtally master is rewritten to
/// its best variant playlist (1080 class first, then 720, then
/// the highest below; a lone >1080 variant is used as-is), the
/// variant is probe-verified as a real playlist before seating,
/// and the row quality is that variant's real RESOLUTION class
/// (1920x920 crop = 1080). Non-HLS rows take quality only from
/// an explicit 1080p/720p/... token in label/URL. Unknown stays
/// unlabelled, ranks below proven 720p+, above proven 480p.
/// MoviBD/MovieLinkBD reach here too (same seating, tighter
/// probe budget): their Watch HLS master decoded 720P while
/// its 1080P variant / download row sat unplayed (d54ba31).
Future<List<StreamOption>> _rtallySeatHighest(List<StreamOption> list,
    {int probeSec = 3, int variantSec = 2, int maxProbe = 12}) async {
  int qClass(int w, int h) => w >= 3840 || h >= 2000
      ? 2160
      : w >= 2560 || h >= 1400
          ? 1440
          : w >= 1920 || h >= 1000
              ? 1080
              : w >= 1280 || h >= 700
                  ? 720
                  : w >= 854 || h >= 460
                      ? 480
                      : w >= 640 || h >= 340
                          ? 360
                          : 0;
  StreamOption seat(StreamOption o, String url, int q,
      {bool playlistProven = false}) {
    final seated = StreamOption(
        label: o.label,
        url: url,
        quality: q,
        server: o.server,
        referer: o.referer,
        isDownload: o.isDownload,
        episode: o.episode,
        season: o.season);
    seated.status = o.status;
    seated.reserves = o.reserves;
    seated.playlistProven = playlistProven || o.playlistProven;
    return seated;
  }

  var probed = 0;
  final jobs = <Future<StreamOption>>[
    for (final o in list)
      () async {
        if (!o.isReadyStream) return o;
        final lower = o.url.toLowerCase();
        final isHls = lower.contains('.m3u8') ||
            // HDPlay4u /range/<token>[.js] master, MLBD
            // mlbd-hls /m/<token> master (live 2026-12-27).
            RegExp(r'/range/[a-z0-9_-]{40,}(\.[a-z0-9]{2,5})?$')
                .hasMatch(Uri.tryParse(lower)?.path ?? '') ||
            (RegExp(r'^mlbd-hls(-[a-z0-9]+)?\.[a-z0-9-]+\.workers\.dev$')
                    .hasMatch(Uri.tryParse(lower)?.host ?? '') &&
                RegExp(r'^/(m|hly)/[a-z0-9_-]{40,}$')
                    .hasMatch(Uri.tryParse(lower)?.path ?? '')) ||
            (lower.contains('.txt') &&
                RegExp(r'hls|playlist|index|stream').hasMatch(lower));
        if (!isHls) {
          if (o.quality > 0) return o;
          final m = RegExp(r'(2160|1440|1080|720|480|360)p\b')
              .firstMatch('${o.label} ${o.url}'.toLowerCase());
          final q = m == null ? 0 : int.parse(m.group(1)!);
          return q > 0 ? seat(o, o.url, q) : o;
        }
        if (probeSec <= 0 || probed >= maxProbe) return o;
        probed++;
        // MLBD/HDPlay playlist hops measured 3.6-4.2s each:
        // a 2s seat probe can never label their quality.
        final slow = isSlowHlsShape(o.url);
        final head = await _probeHead(o.url, o.referer, 65536,
                range: false)
            .timeout(Duration(seconds: slow && probeSec < 6 ? 6 : probeSec),
                onTimeout: () => null);
        if (head == null || (head.$1 != 200 && head.$1 != 206)) return o;
        final text = String.fromCharCodes(head.$3);
        if (!text.contains('#EXTM3U')) return o;
        // Parse variants: EXT-X-STREAM-INF attrs + next URI line.
        final variants = <(int, int, String)>[]; // quality, bw, uri
        final lines = text.split('\n');
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i].trim();
          if (!line.startsWith('#EXT-X-STREAM-INF')) continue;
          final res =
              RegExp(r'RESOLUTION=(\d+)x(\d+)').firstMatch(line);
          final bw = int.tryParse(
                  RegExp(r'BANDWIDTH=(\d+)').firstMatch(line)?.group(1) ??
                      '') ??
              0;
          final q = res == null
              ? 0
              : qClass(int.parse(res.group(1)!),
                  int.parse(res.group(2)!));
          for (var j = i + 1; j < lines.length; j++) {
            final uri = lines[j].trim();
            if (uri.isEmpty || uri.startsWith('#')) continue;
            variants.add((q, bw, uri));
            break;
          }
        }
        if (variants.isEmpty) {
          // Media playlist already (single quality): label it only
          // from an explicit token, never guess.
          if (o.quality > 0) return o;
          final m = RegExp(r'(2160|1440|1080|720|480|360)p\b')
              .firstMatch('${o.label} ${o.url}'.toLowerCase());
          return m == null ? o : seat(o, o.url, int.parse(m.group(1)!));
        }
        // Master carrying separate AUDIO/SUBTITLES renditions
        // (HDPlay4u Hindi 5.1 + subs, MLBD Hindi/English +
        // subs, live 2026-12-27): seating the bare variant
        // playlist loses every audio/sub track (silent video).
        // Keep the master, labelled with its best proven rung.
        if (RegExp(r'#EXT-X-MEDIA:TYPE=(AUDIO|SUBTITLES)')
            .hasMatch(text)) {
          var bestQ = 0;
          for (final v in variants) {
            final q = v.$1;
            if (q == 1080) {
              bestQ = 1080;
              break;
            }
            if (q > 0 && q < 1080 && q > bestQ) bestQ = q;
          }
          if (bestQ == 0) {
            for (final v in variants) {
              if (v.$1 > 0 && (bestQ == 0 || v.$1 < bestQ)) {
                bestQ = v.$1;
              }
            }
          }
          return seat(o, o.url, bestQ > 0 ? bestQ : o.quality,
              playlistProven: true);
        }
        // 1080 best, then 720, then highest below 1080; only if
        // nothing <=1080 exists take the smallest above it.
        variants.sort((a, b) {
          int rank(int q) => q == 1080
              ? 0
              : q == 720
                  ? 1
                  : q > 0 && q < 1080
                      ? 2 + (1080 - q) ~/ 120
                      : q > 1080
                          ? 20 + q ~/ 720
                          : 30;
          final r = rank(a.$1).compareTo(rank(b.$1));
          return r != 0 ? r : b.$2.compareTo(a.$2);
        });
        final best = variants.first;
        final target = _absProbe(head.$4, best.$3);
        if (target == null || isAdStreamUrl(target)) return o;
        // Variant must prove itself a playlist; a dead variant
        // keeps the master (adaptive) instead of seating a corpse.
        final vHead = await _probeHead(target, o.referer, 65536,
                range: false)
            .timeout(
                Duration(
                    seconds: slow && variantSec < 5 ? 5 : variantSec),
                onTimeout: () => null);
        if (vHead == null ||
            (vHead.$1 != 200 && vHead.$1 != 206) ||
            !String.fromCharCodes(vHead.$3).contains('#EXTM3U')) {
          // Unverified variant: never label the adaptive master with
          // a quality it was not proven to play.
          return o;
        }
        return seat(o, target, best.$1 > 0 ? best.$1 : o.quality,
            playlistProven: true);
      }(),
  ];
  final out = await Future.wait(jobs);
  int eff(StreamOption o) => o.quality > 0 ? o.quality : 600;
  out.sort((a, b) {
    if (a.isPlayable != b.isPlayable) return a.isPlayable ? -1 : 1;
    // Quality before direct-ness: a proven 1080 embed variant must
    // not sit behind a proven 480 direct file (fix2 sorted direct
    // first, so the low file won Play Now).
    final q = eff(b).compareTo(eff(a));
    if (q != 0) return q;
    if (a.isDirect != b.isDirect) return a.isDirect ? -1 : 1;
    if (a.status != b.status) return b.status.compareTo(a.status);
    return a.label.compareTo(b.label);
  });
  return out;
}

/// Episode total for the selector (part 20). Site-aware: the old
/// generic spec regex read quality numbers as episodes (rtally
/// "dlq:1080:" -> 1080 episodes on 7,674 movie rows, and any series
/// merged with such a row showed an Episodes (1080) selector), and
/// cinedoze meta[6] is the pack link count, not the last episode
/// (690 tv rows undercounted, e.g. eps 20-47 with meta[6]=28).

/// Exact episode set proven by the catalogue spec, or null when the
/// spec carries no per-episode proof (part 20). Constructed episode
/// URLs are only offered for episodes in this set: before, Anix /
/// AnimeSuge / Aniwatch / AnimeDekho / AnimeLok URLs were built for
/// ANY episode number, so Ep 50 on a 12-episode row showed a dead
/// source. Old index.html ncAnimeEps/ncDekhoEps/ncLokProof did the
/// same gating; this ports it.
Set<int>? specEpisodeSet(ShowSource s, {int season = 0}) {
  // [season] is the card's season: an all-season pack source
  // (season 0, meta range) must answer for the season being opened,
  // not default to Season 1 and lose its Season 4/5 spec entries.
  final effSeason = season > 0 ? season : s.season;
  if (s.type == 'movie' || s.spec.isEmpty) return null;
  final out = <int>{};
  void addEp(int e) {
    // A junk spec number (9999) built a 9999-chip episode selector;
    // 2000 is the cap every other episode path already uses.
    if (e >= 1 && e <= 2000) out.add(e);
  }

  void range(int a, int b) {
    if (a < 1 || b < a || b - a > 2000) return;
    for (var e = a; e <= b; e++) {
      addEp(e);
    }
  }

  if (s.site == 'deeptoplay') {
    final m = RegExp(r'^eps:(\d{1,4})$').firstMatch(s.spec);
    if (m != null) range(1, (int.tryParse(m.group(1)!) ?? 0));
  } else if (s.site == 'kaidrama' ||
      s.site == 'toonworld' ||
      s.site == 'cinedoze') {
    for (final part in s.spec.split(';')) {
      final n = int.tryParse(part.split(':').first) ?? 0;
      addEp(n);
    }
  } else if (s.site == 'rtally') {
    for (final part in s.spec.split(';')) {
      final star = part.indexOf('*:');
      if (star > 0) {
        // Positions are episode numbers: an empty id is a missing
        // episode, not a shift of every later episode down by one
        // (specOptions indexes ids[ep-1] the same way).
        final ids = part.substring(star + 2).split(',');
        for (var i = 0; i < ids.length; i++) {
          if (ids[i].isNotEmpty) addEp(i + 1);
        }
      }
    }
  } else if (s.site == 'hdplay4u') {
    // Spec = exact per-season episode proof from the collected
    // episode links: "1:1-24;2:1-13", gaps exact ("1:1,3-6" —
    // Below has no Ep 2 on the site, never invent it).
    final sn = effSeason > 0 ? effSeason : 1;
    for (final part in s.spec.split(';')) {
      final c = part.indexOf(':');
      if (c < 0) continue;
      if ((int.tryParse(part.substring(0, c)) ?? 0) != sn) continue;
      for (final seg in part.substring(c + 1).split(',')) {
        final m = RegExp(r'^(\d+)(?:-(\d+))?$').firstMatch(seg.trim());
        if (m == null) continue;
        range((int.tryParse(m.group(1)!) ?? 0),
            (int.tryParse(m.group(2) ?? m.group(1)!) ?? 0));
      }
    }
  } else if (s.site == 'animedekho') {
    final sn = effSeason > 0 ? effSeason : 1;
    for (final part in s.spec.split(';')) {
      var m = RegExp(r'^(\d+):(\d+):(/.*)$').firstMatch(part);
      if (m != null) {
        if ((int.tryParse(m.group(1)!) ?? 0) == sn) {
          addEp(int.tryParse(m.group(2)!) ?? 0);
        }
        continue;
      }
      m = RegExp(r'^(\d+):(\d+)(?:-(\d+))?$').firstMatch(part);
      if (m != null && (int.tryParse(m.group(1)!) ?? 0) == sn) {
        range((int.tryParse(m.group(2)!) ?? 0),
            (int.tryParse(m.group(3) ?? m.group(2)!) ?? 0));
      }
    }
  } else if (s.site == 'animelok') {
    // "P1;1:1@a=hi+en!" = proof for exactly S1E1 (465 rows); "W"
    // (8,371 rows) is watch-page proof with no episode number.
    if (s.spec.startsWith('P1;')) {
      final sn = effSeason > 0 ? effSeason : 1;
      for (final part in s.spec.substring(3).split(';')) {
        final m = RegExp(r'^(\d+):(\d+)@').firstMatch(part);
        if (m != null && (int.tryParse(m.group(1)!) ?? 0) == sn) {
          addEp(int.tryParse(m.group(2)!) ?? 0);
        }
      }
    }
  } else if (s.site == 'anix' ||
      s.site == 'aniwatch' ||
      s.site == 'animesuge') {
    for (final part in s.spec.split(';')) {
      var m = RegExp(r'^(\d+):(/.*)$').firstMatch(part);
      if (m != null) {
        addEp(int.tryParse(m.group(1)!) ?? 0);
        continue;
      }
      m = RegExp(r'^(\d+)(?:-(\d+))?[bsduv]$').firstMatch(part);
      if (m != null) {
        range((int.tryParse(m.group(1)!) ?? 0),
            (int.tryParse(m.group(2) ?? m.group(1)!) ?? 0));
      }
    }
  }
  return out.isEmpty ? null : out;
}

int episodeCount(ShowSource s, {int season = 0}) {
  if (s.type == 'movie') return 0;
  final parts = s.meta.split('|');
  int metaAt(int i) =>
      parts.length > i ? int.tryParse(parts[i]) ?? 0 : 0;
  // Declared total: KatDrama meta[3] (old katCard eps:+t[3]);
  // anime/toonworld/rtally meta[6] (verified: rtally star counts
  // match meta[6] on 1,974/1,974 rows). Cinedoze meta[6] is NOT
  // (pack count), so it is excluded here. Kaidrama meta[3] is not
  // a reliable total either (327 rows match its spec max, others
  // say 1-2 for a 12-16 episode spec), so it is not used.
  var declared = 0;
  if (s.site == 'katdrama') {
    declared = metaAt(3);
  } else if (s.site != 'cinedoze') {
    declared = metaAt(6);
  }
  if (declared > 2000) declared = 2000;
  // Exact per-episode spec set (kaidrama/toonworld/cinedoze
  // "ep:quality:...", rtally star ids, anime ranges/paths, AnimeDekho
  // season ranges, AnimeLok P1 proof, Deepto live total_episodes).
  // The selector total is the LARGER of exact proof and declared
  // total: AnimeLok "P1;1:1@" proves only Ep 1 exists, and taking
  // it as the total hid the selector on 139 rows whose meta[6]
  // says 8-26 episodes. Exact-gating of constructed URLs is
  // specOptions' job, not the selector's.
  final exact = specEpisodeSet(s, season: season);
  // Anime ranged specs are per-season proof (AnimeDekho
  // "1:1-26;2:1-18;3:1-11;4:1-8", Anix "1-26b") while meta[6]
  // is the ALL-season total (Demon Slayer 64, Grand Blue 36):
  // max(declared, exact) showed Episodes (64) under Season 1
  // and (36) under Grand Blue Season 3 (phone 2026-12-26).
  // Exact proof wins for these sites; AnimeLok P1 proof (Ep 1
  // only) and ToonWorld keep the declared total below.
  if (exact != null &&
      const {'anix', 'aniwatch', 'animesuge', 'animedekho', 'hdplay4u'}
          .contains(s.site)) {
    var top = 0;
    for (final e in exact) {
      if (e > top) top = e;
    }
    return top;
  }
  // AnimeDekho season-ranged spec with no range for the asked
  // season proves that season is absent there; the all-season
  // declared total must not invent it.
  if ((s.site == 'animedekho' || s.site == 'hdplay4u') &&
      exact == null &&
      RegExp(r'^\d+:\d+').hasMatch(s.spec)) {
    return 0;
  }
  var best = declared;
  if (exact != null) {
    for (final e in exact) {
      if (e > best) best = e;
    }
  }
  if (best > 0) return best;
  // Anime range spec like "1-12s" / "2u;4-12u" / animedekho "1:1-12".
  best = 0;
  for (final m in RegExp(r'(\d{1,4})-(\d{1,4})[a-z]').allMatches(s.spec)) {
    final v = int.tryParse(m.group(2) ?? '') ?? 0;
    if (v > best) best = v;
  }
  if (s.site == 'animedekho') {
    for (final m in RegExp(r':(\d{1,4})-(\d{1,4})').allMatches(s.spec)) {
      final v = int.tryParse(m.group(2) ?? '') ?? 0;
      if (v > best) best = v;
    }
  }
  return best > 2000 ? 2000 : best;
}

/// Options already proven by the catalogue spec; no network needed.
List<StreamOption> specOptions(ShowSource s,
    {int episode = 1, int season = 0}) {
  final effSeason = season > 0 ? season : s.season;
  final out = <StreamOption>[];
  final ep = episode < 1 ? 1 : episode;
  void add(String label, String url,
      {int quality = 0, String server = '', bool download = false,
      int epNo = 0}) {
    // 'httpjunk...' passed the old startsWith('http') check and
    // reached the player as a dead server (adult lane fixed this
    // in round12; Show spec options had the same hole). Trim first:
    // a leading-space URL was dropped before the scheme check.
    final trimmed = url.trim();
    final lower = trimmed.toLowerCase();
    if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
      return;
    }
    final cleanUrl = Uri.encodeFull(trimmed);
    if ((Uri.tryParse(cleanUrl)?.host ?? '').isEmpty) return;
    // Guide/ad/preview media is never a catalogue server row
    // either (download packs keep preview-named rows, hard ads go).
    if (isHardAdStreamUrl(cleanUrl) ||
        (!download && isAdStreamUrl(cleanUrl, label: label))) {
      return;
    }
    if (out.any((o) => o.url == cleanUrl)) return;
    out.add(StreamOption(
        label: label,
        url: cleanUrl,
        quality: quality,
        server: server.isEmpty ? s.siteName : server,
        referer: s.pageUrl,
        isDownload: download,
        episode: epNo,
        season: effSeason));
  }

  if (s.site == 'katdrama') {
    for (final part in s.spec.split(';')) {
      final eq = part.indexOf('=');
      if (eq < 0) continue;
      final head = part.substring(0, eq);
      final m = RegExp(r'^(?:s(\d{1,2}):)?(\d{3,4})$', caseSensitive: false)
          .firstMatch(head);
      if (m == null) continue;
      final sn = int.tryParse(m.group(1) ?? '') ?? 0;
      if (sn > 0 && effSeason > 0 && sn != effSeason) continue;
      final q = int.tryParse(m.group(2) ?? '') ?? 0;
      final url = part.substring(eq + 1);
      // Old katSpec dropped /pack/ landing URLs (not a file link);
      // harness: 0 of 1,214 current spec URLs match, guard stays.
      if (RegExp(r'/packs?/').hasMatch(url)) continue;
      // KatDrama spec is a quality pack link (kdlinks), NOT a per-episode
      // stream: label it as a pack, never as Ep N (parts 16/20). Season
      // packs keep their season in the label (12 rows) so two 720p
      // packs for different seasons are not identical rows.
      add('${sn > 0 ? 'S$sn ' : ''}${q}p pack · KatDrama', url,
          quality: q, download: true, epNo: s.type == 'movie' ? 0 : ep);
    }
    return sortOptions(out);
  }
  if (s.site == 'kaidrama') {
    for (final part in s.spec.split(';')) {
      final c = part.indexOf(':');
      if (c < 0) continue;
      final n = int.tryParse(part.substring(0, c)) ?? 0;
      if (s.type != 'movie' && n != ep) continue;
      // Movie rows use ep 0 in spec (132 rows): never label "Ep 0".
      add(s.type == 'movie' || n == 0 ? 'Kaidrama' : 'Kaidrama · Ep $n',
          part.substring(c + 1),
          epNo: n);
    }
    return sortOptions(out);
  }
  if (s.site == 'toonworld') {
    for (final part in s.spec.split(';')) {
      final f = part.split(':');
      if (f.length < 4) continue;
      final n = int.tryParse(f[0]) ?? 0;
      final q = int.tryParse(f[1]) ?? 0;
      if (s.type != 'movie' && n != ep) continue;
      add('${q}p · ToonWorld', f.sublist(3).join(':'),
          quality: q, download: true, epNo: n);
    }
    return sortOptions(out);
  }
  if (s.site == 'cinedoze') {
    for (final part in s.spec.split(';')) {
      final f = part.split(':');
      if (f.length < 4) continue;
      final n = int.tryParse(f[0]) ?? 0;
      final q = int.tryParse(f[1]) ?? 0;
      if (s.type != 'movie' && n != 0 && n != ep) continue;
      if (!RegExp(r'^[A-Za-z0-9]+$').hasMatch(f[3])) continue;
      // Ep 0 on a series row is a whole-season pack (494 cinedoze tv
      // rows; Ullu/ALTT packs land here too): label it a pack, never
      // as the selected episode's own link.
      final pack = s.type != 'movie' && n == 0;
      add(
          '${q == 2160 ? '4K ' : ''}${q}p${pack ? ' pack' : ''} · Cinedoze',
          'https://cinedoze.me/links/${f[3]}/',
          quality: q, download: true, epNo: n);
    }
    return sortOptions(out);
  }
  if (s.site == 'rtally') {
    for (final part in s.spec.split(';')) {
      if (part.isEmpty) continue;
      if (part.startsWith('dlq:')) {
        final f = part.split(':');
        if (f.length < 3) continue;
        final q = int.tryParse(f[1]) ?? 0;
        add('${q}p Download · Rtally',
            rtallyMirrorRewrite(f.sublist(2).join(':')),
            quality: q, download: true);
        continue;
      }
      if (part.startsWith('dl:')) {
        final url = rtallyMirrorRewrite(part.substring(3));
        final stream = RegExp(r'^https?://[^/]+/(e|v|embed)/',
                caseSensitive: false)
            .hasMatch(url);
        add(stream ? 'Stream · Rtally' : 'Download · Rtally', url,
            download: !stream);
        continue;
      }
      final star = part.length > 2 && part[2] == '*';
      final code = part.length >= 2 ? part.substring(0, 2) : '';
      final host = _embedHosts[code];
      if (host == null) continue;
      var id = part.substring(star ? 4 : 3);
      if (star) {
        final ids = id.split(',');
        if (ep > ids.length) continue;
        id = ids[ep - 1];
      }
      if (id.isEmpty) continue;
      add('${host[1]} · Rtally', '${host[0]}$id${code == 'vm' ? '.html' : ''}',
          server: host[1], epNo: star ? ep : 0);
    }
    return sortOptions(out);
  }
  if (animeSites.contains(s.site)) {
    final page = s.pageUrl.replaceAll(RegExp(r'/$'), '');
    // Exact-episode gate (part 20): a constructed episode URL is only
    // offered when the catalogue spec proves that episode exists on
    // this site. Spec-empty rows (anix 25 / aniwatch 16 / animesuge 8
    // tv, all hasVideo=0) offer nothing here; resolve falls back to
    // the title page / next source instead of a dead Ep N link.
    final exact = specEpisodeSet(s, season: effSeason);
    if (s.type != 'movie' && exact != null && !exact.contains(ep)) {
      return out;
    }
    if (s.site == 'animedekho') {
      if (s.type == 'movie') {
        if (s.spec == 'M' || s.hasVideo) add('AnimeDekho', '$page?watch=1');
      } else if (exact != null) {
        // Exact path entry "season:ep:/path" wins over construction.
        final sn = effSeason > 0 ? effSeason : 1;
        String? exactPath;
        for (final part in s.spec.split(';')) {
          final m = RegExp(r'^(\d+):(\d+):(/.*)$').firstMatch(part);
          if (m != null &&
              (int.tryParse(m.group(1)!) ?? 0) == sn &&
              (int.tryParse(m.group(2)!) ?? 0) == ep) {
            exactPath = m.group(3);
          }
        }
        final slug = page.split('/').last;
        add('AnimeDekho · Ep $ep',
            exactPath != null
                ? '${s.origin}$exactPath'
                : '${s.origin}/episode/$slug-${sn}x$ep/',
            epNo: ep);
      }
    } else if (s.site == 'animelok') {
      if (s.type == 'movie') {
        if (s.hasVideo) {
          add('AnimeLok', page.replaceFirst('/anime/', '/watch/'));
        }
      } else if (exact != null) {
        add('AnimeLok · Ep $ep', page.replaceFirst('/anime/', '/watch/'),
            epNo: ep);
      } else if (ep == 1 && s.spec == 'W' && s.hasVideo) {
        // "W" proves a watch page, not an episode number: only the
        // default Ep 1 entry is offered; Ep 2+ must come from the
        // live page or another source, never a guessed same URL
        // labelled as that episode.
        add('AnimeLok · Ep 1', page.replaceFirst('/anime/', '/watch/'),
            epNo: 1);
      }
    } else if (s.site == 'aniwatch') {
      if (exact != null) {
        String? exactPath;
        var letter = 's';
        for (final part in s.spec.split(';')) {
          final pm = RegExp(r'^(\d+):(/.*)$').firstMatch(part);
          if (pm != null && (int.tryParse(pm.group(1)!) ?? 0) == ep) {
            exactPath = pm.group(2);
          }
          final rm = RegExp(r'^(\d+)(?:-(\d+))?([bsduv])$').firstMatch(part);
          if (rm != null &&
              ep >= (int.tryParse(rm.group(1)!) ?? 0) &&
              ep <= (int.tryParse(rm.group(2) ?? rm.group(1)!) ?? 0)) {
            letter = rm.group(3)!;
          }
        }
        final slug = page.split('/').last;
        // Old pattern: subbed/sub/dubbed/dub by spec letter.
        final suffix = {
          's': 'english-subbed',
          'u': 'english-sub',
          'd': 'english-dubbed',
          'v': 'english-dub',
          'b': 'english-subbed',
        }[letter];
        add('Aniwatch · Ep $ep',
            exactPath != null
                ? '${s.origin}$exactPath'
                : '${s.origin}/$slug-episode-$ep-$suffix/',
            epNo: ep);
      }
    } else {
      // Anix / AnimeSuge episode pages, exact-gated as above.
      if (s.type == 'movie') {
        if (s.hasVideo) add(s.siteName, page);
      } else if (exact != null) {
        add('${s.siteName} · Ep $ep', '$page/ep-$ep', epNo: ep);
      }
    }
    return sortOptions(out);
  }
  return sortOptions(out);
}

// ---------------------------------------------------------------------------
// Live title-page fetching + stream extraction (Show website-fetching)
// ---------------------------------------------------------------------------

const String _ua =
    'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36';

/// One fetch attempt's outcome. [error] is a short machine kind the UI
/// turns into an honest note (timeout / blocked / notFound / httpNNN /
/// network / tooLarge / challenge) instead of a silent empty list.
class FetchOutcome {
  const FetchOutcome(this.text, this.error, this.status);
  final String? text;
  final String error;
  final int status;
  bool get ok => text != null;
}

final RegExp _challengeRe = RegExp(
    r'just a moment|attention required|performing security verification|verify you are human|verifying you are human|verify you are not a robot|human verification|checking (?:your )?browser|cf-challenge|cf_chl|__cf_chl|challenges\.cloudflare\.com|cf-mitigated|enable javascript and cookies to continue',
    caseSensitive: false);

/// Bounded fetch: at most 2 attempts (one retry, transient failures
/// only — timeout/socket/5xx), 8s connect + 15s whole-attempt cap,
/// 6MB body cap so a hostile/huge page cannot hang or OOM the detail
/// screen. 401/403/404/410 and Cloudflare challenges are NOT retried
/// (retrying a block only burns time); the caller falls back to the
/// site search pattern or the next source and says why.
Future<FetchOutcome> fetchTextDetailed(String url,
    {String referer = '', int attempts = 2}) {
  // Hard whole-fetch cap (Bungaku Shoujo screenshot): native 15s +
  // bridge grace + two Dart attempts stacked to over a minute for
  // ONE page, and resolve chained several such fetches, so
  // "Checking servers..." never ended. 20s worst, honest timeout.
  return _fetchTextDetailedInner(url, referer: referer, attempts: attempts)
      .timeout(const Duration(seconds: 20),
          onTimeout: () => const FetchOutcome(null, 'timeout', 0));
}

Future<FetchOutcome> _fetchTextDetailedInner(String url,
    {String referer = '', int attempts = 2}) async {
  // Native fetch first (old AN.tubeText): WebView cookies/UA pass
  // Cloudflare/age gates Dart HttpClient cannot, and Verify in the
  // browser finally feeds the resolver. Dart loop below is the
  // fallback when native is absent or transport-fails; a native
  // HTTP answer (even 403/challenge) is authoritative, no re-ask.
  final native = await nativeHttpText(url, referer: referer, timeoutSec: 8);
  if (native != null) {
    final status = (native['status'] as num).toInt();
    final text = '${native['body'] ?? ''}';
    if (status == 404 || status == 410) {
      return FetchOutcome(null, 'notFound', status);
    }
    if (status == 401 || status == 403) {
      return FetchOutcome(null, 'blocked', status);
    }
    if (status >= 400 && status < 500) {
      return FetchOutcome(null, 'http$status', status);
    }
    if (status >= 200 && status < 400) {
      if (_challengeRe.hasMatch(
          text.length > 65536 ? text.substring(0, 65536) : text)) {
        return FetchOutcome(null, 'challenge', status);
      }
      if (text.isNotEmpty) return FetchOutcome(text, '', status);
    }
    // 5xx / empty 200: transient — fall through to the Dart retry.
  }
  var last = const FetchOutcome(null, 'network', 0);
  final tries = attempts.clamp(1, 3);
  for (var attempt = 0; attempt < tries; attempt++) {
    if (attempt > 0) {
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final uri = Uri.parse(url);
      if ((uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty ||
          isLoopbackOrMetadataHost(uri.host)) {
        return const FetchOutcome(null, 'badUrl', 0);
      }
      final req = await client.getUrl(uri)
          .timeout(const Duration(seconds: 6));
      req.headers.set(HttpHeaders.userAgentHeader, _ua);
      req.headers.set(HttpHeaders.acceptHeader,
          'text/html,application/xhtml+xml,application/json');
      if (referer.isNotEmpty) {
        req.headers.set(HttpHeaders.refererHeader, referer);
      }
      final res = await req.close().timeout(const Duration(seconds: 8));
      final status = res.statusCode;
      if (status == 404 || status == 410) {
        await res.drain<void>().timeout(const Duration(seconds: 3),
            onTimeout: () {});
        return FetchOutcome(null, 'notFound', status);
      }
      if (status == 401 || status == 403) {
        await res.drain<void>().timeout(const Duration(seconds: 3),
            onTimeout: () {});
        return FetchOutcome(null, 'blocked', status);
      }
      if (status < 200 || status >= 400) {
        await res.drain<void>().timeout(const Duration(seconds: 3),
            onTimeout: () {});
        last = FetchOutcome(null, 'http$status', status);
        if (status >= 500) continue; // transient: one bounded retry
        return last;
      }
      final buf = StringBuffer();
      final bodyWatch = Stopwatch()..start();
      var bytes = 0;
      var tooLarge = false;
      // Idle timeout alone let a slow-drip body run forever under the
      // byte cap; the whole body must land inside 10 s.
      await for (final chunk in res
          .transform(const Utf8Decoder(allowMalformed: true))
          .timeout(const Duration(seconds: 8))) {
        if (bodyWatch.elapsed > const Duration(seconds: 10)) {
          throw TimeoutException('body deadline');
        }
        bytes += chunk.length;
        if (bytes > 6 * 1024 * 1024) {
          tooLarge = true;
          break;
        }
        buf.write(chunk);
      }
      if (tooLarge) return FetchOutcome(null, 'tooLarge', status);
      final text = buf.toString();
      // A 200 Cloudflare challenge page is not a title page: treating
      // it as one produced empty/garbage servers with no explanation.
      if (_challengeRe.hasMatch(
          text.length > 65536 ? text.substring(0, 65536) : text)) {
        return FetchOutcome(null, 'challenge', status);
      }
      return FetchOutcome(text, '', status);
    } on TimeoutException {
      last = const FetchOutcome(null, 'timeout', 0);
    } on SocketException {
      last = const FetchOutcome(null, 'network', 0);
    } catch (e) {
      if (kDebugMode) debugPrint('fetchText $url failed: $e');
      last = const FetchOutcome(null, 'network', 0);
    } finally {
      client.close(force: true);
    }
  }
  return last;
}

Future<String?> fetchText(String url, {String referer = ''}) async =>
    (await fetchTextDetailed(url, referer: referer)).text;

/// Short honest Bangla note for a fetch error kind.
String fetchErrorNote(String error, String siteName) {
  switch (error) {
    case 'timeout':
      return tr('{name} is not responding (timeout).').replaceAll('{name}', siteName);
    case 'blocked':
    case 'challenge':
      return tr('{name} wants block/verify, no direct server found.').replaceAll('{name}', siteName);
    case 'notFound':
      return tr('This page no longer exists on {name} (404).').replaceAll('{name}', siteName);
    case 'tooLarge':
      return tr('{name} page is too large, could not be read.').replaceAll('{name}', siteName);
    case '':
      return '';
    default:
      return tr('No server found from {name} ({err}).').replaceAll('{name}', siteName).replaceAll('{err}', '$error');
  }
}

int _qualityIn(String s) {
  final m = RegExp(r'\b(2160|1440|1080|720|480|360|240)p?\b').firstMatch(s);
  if (m != null) return int.tryParse(m.group(1)!) ?? 0;
  if (RegExp(r'\b4k\b', caseSensitive: false).hasMatch(s)) return 2160;
  return 0;
}

/// Rtally mirror hosts move; catalogue/RSC rows carry stale domains
/// (live trace 2026-12-24). Rewrite to the current host, keep the
/// path/id: vcloud.lol/.zip -> vcloud.fit, *.xcloud.asia ->
/// xcloud1.space, hubcloud.mov/.foo -> hubcloud.one, gdflix.vip ->
/// gdflix.net, filebee.xyz -> filebee.live (FilePress). Labels lie;
/// ranking is by host in the download resolver, never by label.
String rtallyMirrorRewrite(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.host.isEmpty) return url;
  final host = uri.host.toLowerCase();
  String? next;
  if (host == 'vcloud.lol' || host == 'vcloud.zip' ||
      host.endsWith('.vcloud.lol') || host.endsWith('.vcloud.zip')) {
    next = 'vcloud.fit';
  } else if (host == 'xcloud.asia' || host.endsWith('.xcloud.asia')) {
    next = 'xcloud1.space';
  } else if (host == 'hubcloud.one' || host == 'hubcloud.foo' ||
      host.endsWith('.hubcloud.one') || host.endsWith('.hubcloud.foo')) {
    // Live 2026-12-25: hubcloud.mov serves, .one redirects to it,
    // .foo is dead — rewrite TO .mov, never away from it.
    next = 'hubcloud.mov';
  } else if (host == 'gdflix.vip' || host.endsWith('.gdflix.vip')) {
    next = 'gdflix.net';
  } else if (host == 'filebee.xyz' || host.endsWith('.filebee.xyz')) {
    next = 'filebee.live';
  }
  if (next == null) return url;
  return uri.replace(host: next).toString();
}

/// Download-host display name by host (labels on the page lie).
String downloadHostName(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  if (host.contains('multicloudlinks') ||
      host.contains('multi2download')) {
    return 'MultiCloud';
  }
  if (host.contains('hubcloud') || host.contains('gamerxyt')) {
    return 'HubCloud';
  }
  if (host.contains('xcloud')) return 'Xcloud';
  if (host.contains('vcloud')) return 'VCloud';
  if (host.contains('gdflix') || host.contains('gdxfiles')) return 'GDFlix';
  if (host.contains('filebee') || host.contains('filepress')) {
    return 'FilePress';
  }
  if (host.contains('pixeldrain') || host.contains('pixeldra')) {
    return 'Pixeldrain';
  }
  if (host.contains('vikingfile')) return 'VikingFile';
  if (host.contains('gdtot')) return 'GDToT';
  return '';
}

/// ------------------------------------------------------------------
/// Landing/embed -> actual file resolution (Lane A, Hope screenshot).
///
/// Catalogue spec / extracted server rows for Rtally (Vidara, LuluVid,
/// FileMoon, VidHide, StreamWish, TurboVid, Vidmoly, Abyss,
/// StreamUp) and iframe/watch rows from title pages are EMBED PAGES,
/// not files. Old build-91 never sent them to the player: cgIsLanding
/// blocked them, cgResolveLanding fetched the embed page and
/// javStreamIn/javEmbedHop extracted the direct m3u8/mp4 (packed-JS
/// unpack included), and only that file reached ppBr; a landing that
/// would not resolve fell through to the next source. This is that
/// port. An option that still will not resolve is DROPPED here, so
/// resolveSourceDetailed/UI auto-next moves to the next source
/// instead of ExoPlayer showing ERROR_CODE_PARSING_CONTAINER_*.
/// ------------------------------------------------------------------

final RegExp _junkStreamRe = RegExp(
    r'thumb|preview|trailer|teaser|paywall|vip[-_]?only|poster|banner|'
    r'promo|sample|audio[-_]?only|/ads?/|adserver|doubleclick|'
    r'googlesyndication|exoclick|popads|'
    // MovieLinkBD 1DM download-guide ad video on every title page
    // (img.movielinkapp.com/vid/mlbd-1dm-guide.mp4): page scans
    // offered it as the movie stream and Play Now played the guide.
    r'movielinkapp\.com/vid/|1dm[-_]?guide|mlbd[-_]?1dm',
    caseSensitive: false);

/// Old junk list OR the central ad filter (bridge.dart): every
/// extractor below asks this one question.
bool _junkStream(String u) => _junkStreamRe.hasMatch(u) || isAdStreamUrl(u);

String _unescapeEmbed(String html) => html
    .replaceAll(r'\/', '/')
    .replaceAll(r'\"', '"')
    .replaceAll(r'\u0026', '&')
    .replaceAll(r'\u002f', '/')
    .replaceAll(r'\u002F', '/')
    .replaceAll('&amp;', '&')
    .replaceAllMapped(
        RegExp(r'''(["'(])//(?=[a-z0-9.-]+\.[a-z]{2,})''',
            caseSensitive: false),
        (m) => '${m.group(1)}https://');

/// Dean Edwards packed-JS unpack (old javUnpacks): FileMoon/LuluVid/
/// VidHide-family embed pages hide the JWPlayer sources inside
/// eval(function(p,a,c,k,e,d){...}('...',radix,count,'words'.split('|'))).
List<String> _unpackPacked(String html) {
  final out = <String>[];
  final re = RegExp(
      r"""eval\(function\(p,a,c,k,e,[dr]\)\{[\s\S]*?\}\('([\s\S]*?)',(\d+),(\d+),'([^']*)'\.split\('\|'\)""");
  for (final m in re.allMatches(html)) {
    if (out.length >= 4) break;
    try {
      var body = m.group(1)!;
      if (body.length > 400000) continue;
      body = body.replaceAll(r"\'", "'").replaceAll(r'\\', r'\');
      final radix = int.tryParse(m.group(2)!) ?? 0;
      final count = int.tryParse(m.group(3)!) ?? 0;
      final words = m.group(4)!.split('|');
      if (radix < 2 || radix > 62 || count < 0 || count > 10000) continue;
      if (words.length > 10000) continue;
      String enc(int n) {
        final r = n % radix;
        final ch =
            r > 35 ? String.fromCharCode(r + 29) : r.toRadixString(36);
        return (n < radix ? '' : enc(n ~/ radix)) + ch;
      }

      final dict = <String, String>{};
      final n = count < words.length ? count : words.length;
      for (var i = 0; i < n; i++) {
        if (words[i].isNotEmpty) dict[enc(i)] = words[i];
      }
      out.add(body.replaceAllMapped(RegExp(r'\b[A-Za-z0-9]+\b'),
          (t) => dict[t.group(0)] ?? t.group(0)!));
    } catch (_) {
      // One malformed pack must not lose the plain-text stream.
    }
  }
  return out;
}

/// Streamtape get_video construction (old javStIn, widened
/// 2026-12-24 xMovies phone proof: Play Now stuck Finding while the
/// same embed played in the browser). Page shapes across streamtape
/// mirrors: botlink/ideoolink/norobotlink innerHTML =
/// '//host/get_' + ('xxvideo?id=...').substring(n) chains, the same
/// without parentheses, a plain get_video URL in the rendered page,
/// and tapecontent CDN hosts. All build .../get_video?...&stream=1.
String? _streamtapeIn(String text) {
  for (final m in RegExp(
          r'(?:https?:)?//[^\s"<>]+/get_video\?[^\s"<>]+',
          caseSensitive: false)
      .allMatches(text)) {
    var u = m.group(0)!.replaceAll(RegExp(r'[),.;]+$'), '');
    if (u.startsWith('//')) u = 'https:$u';
    if (!_junkStream(u)) {
      return u.contains('stream=') ? u : '$u&stream=1';
    }
  }
  final re = RegExp(
      r"""['"]((?:https?:)?//[^'"\s]+?/get_)['"]\s*\+\s*\(?\s*['"]([^'"]+)['"]\s*\)?((?:\s*\.substring\(\s*\d+\s*\))*)""");
  for (final m in re.allMatches(text)) {
    final host = RegExp(r'//([^/]+)/').firstMatch(m.group(1)!)?.group(1) ?? '';
    if (!RegExp(r'(^|\.)(streamtape|tapecontent)\.[a-z]+$',
            caseSensitive: false)
        .hasMatch(host)) {
      continue;
    }
    var tail = m.group(2)!;
    var ok = true;
    for (final sub
        in RegExp(r'substring\(\s*(\d+)\s*\)').allMatches(m.group(3) ?? '')) {
      final cut = int.tryParse(sub.group(1)!) ?? 0;
      if (cut > tail.length) {
        ok = false;
        break;
      }
      tail = tail.substring(cut);
    }
    if (ok && tail.startsWith('video?id=')) {
      return 'https://$host/get_$tail&stream=1';
    }
  }
  final div = RegExp(
          r"""id=["'](?:ideoolink|norobotlink|botlink)["'][^>]*>\s*([^<\s]+)""",
          caseSensitive: false)
      .firstMatch(text);
  if (div != null) {
    final tail = div.group(1)!.trim();
    final gi = tail.indexOf('get_video?');
    if (gi >= 0) {
      final u = tail.substring(gi);
      if (!_junkStream(u)) return 'https://streamtape.com/$u&stream=1';
    }
    if (tail.startsWith('video?id=')) {
      return 'https://streamtape.com/get_$tail&stream=1';
    }
  }
  return null;
}

/// Mixdrop/Mxdrop (m1xdrop.bz -> mxdrop.st): the file hides in
/// packed JS as MDCore.wurl / MDCore.vsrc, protocol-relative, so
/// the https-only _pickStream missed it and xMovies Mixdrop rows
/// never resolved in-app (browser played them fine).
String? _mixdropIn(String text) {
  String? accept(String? raw) {
    if (raw == null) return null;
    var u = raw.trim();
    if (u.startsWith('//')) u = 'https:$u';
    if (!u.startsWith('http') || _junkStream(u)) return null;
    return isDirectStreamUrl(u) ? u : null;
  }

  for (final src in <String>[text, ..._unpackPacked(text)]) {
    final t = _unescapeEmbed(src);
    for (final m in RegExp(r"""MDCore\.(?:wurl|vsrc)\s*=\s*["']([^"']+)["']""",
            caseSensitive: false)
        .allMatches(t)) {
      final hit = accept(m.group(1));
      if (hit != null) return hit;
    }
    for (final m in RegExp(
            r"""["'](//[^\s"'<>]+?\.(?:mp4|m3u8)(?:\?[^\s"'<>]*)?)["']""",
            caseSensitive: false)
        .allMatches(t)) {
      final hit = accept(m.group(1));
      if (hit != null) return hit;
    }
  }
  return null;
}

/// Doodstream family (myvidplay/playmogo/ds2play/dood*): the embed
/// page carries no file, only $.get('/pass_md5/<id>/<exp>', ...)
/// plus ?token=..&expiry=.. in the success handler. Fetching
/// pass_md5 with the embed as Referer returns the CDN base; the
/// playable file is base + 10 random chars + ?token=..&expiry=...
/// Null on any miss, never guessed.
Future<String?> resolveDoodPassMd5(String html, String pageUrl) async {
  final host = Uri.tryParse(pageUrl)?.host.toLowerCase() ?? '';
  if (!RegExp(r'(^|\.)(dood[a-z]*|myvidplay|playmogo|ds2play)\.[a-z]+$')
      .hasMatch(host)) {
    return null;
  }
  final text = _unescapeEmbed(html);
  final pass = RegExp(r'/pass_md5/([A-Za-z0-9/_-]+)').firstMatch(text);
  // Token charset/order vary by dood mirror (url-safe -_ tokens,
  // expiry before token); the old [A-Za-z0-9]+ token-then-expiry
  // shape missed those pages and the row stayed embed-only.
  final tok =
      RegExp(r'[?&]token=([A-Za-z0-9_-]+)&expiry=(\d+)').firstMatch(text) ??
          RegExp(r'[?&]expiry=(\d+)&token=([A-Za-z0-9_-]+)')
              .firstMatch(text);
  if (pass == null || tok == null) return null;
  final bool expiryFirst = tok.group(0)!.contains('expiry=') &&
      tok.group(0)!.indexOf('expiry=') < tok.group(0)!.indexOf('token=');
  final String token = expiryFirst ? tok.group(2)! : tok.group(1)!;
  final String expiry = expiryFirst ? tok.group(1)! : tok.group(2)!;
  final origin = Uri.tryParse(pageUrl)?.origin ?? '';
  if (origin.isEmpty) return null;
  final page =
      await _fetchEmbedPage('$origin/pass_md5/${pass.group(1)}', pageUrl);
  String base = page.html.trim();
  // Some mirrors answer the CDN base protocol-relative.
  if (base.startsWith('//')) base = 'https:$base';
  if (!base.startsWith('http') || base.length > 2048) return null;
  if (_junkStream(base)) return null;
  const chars =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
  final rnd = DateTime.now().microsecondsSinceEpoch;
  final suffix = String.fromCharCodes(List<int>.generate(
      10, (int i) => chars.codeUnitAt((rnd >> (i % 6 * 5)) % chars.length)));
  final sep = base.contains('?') ? '&' : '?';
  final u = '$base$suffix${sep}token=$token&expiry=$expiry';
  return _junkStream(u) ? null : u;
}

/// VOE application/json source decode (old javVoeIn/javVoeOne).
String? _voeIn(String text) {
  String? accept(String? v) {
    if (v == null) return null;
    var u = v.replaceAll(r'\u0026', '&').replaceAll(r'\u002f', '/');
    if (u.startsWith('//')) u = 'https:$u';
    if (!u.startsWith('http')) return null;
    return isDirectStreamUrl(u) && !_junkStream(u) ? u : null;
  }

  for (final m in RegExp(
          r'''<script[^>]*type=["']application/json["'][^>]*>([\s\S]*?)</script>''',
          caseSensitive: false)
      .allMatches(text)) {
    try {
      dynamic data = jsonDecode(m.group(1)!);
      if (data is List && data.isNotEmpty) data = data.first;
      if (data is! Map) continue;
      final raw = data['source'] ?? data['direct_access_url'];
      if (raw is! String) continue;
      final direct = accept(raw);
      if (direct != null) return direct;
      var t = raw.replaceAllMapped(RegExp(r'[a-zA-Z]'), (c) {
        final ch = c.group(0)!;
        final base = ch.codeUnitAt(0) <= 90 ? 65 : 97;
        return String.fromCharCode(
            (ch.codeUnitAt(0) - base + 13) % 26 + base);
      });
      for (final marker in const ['@\$', '^^', '~@', '%?', '*~', '!!', '#&']) {
        t = t.split(marker).join('');
      }
      while (t.length % 4 != 0) {
        t += '=';
      }
      var decoded = latin1.decode(base64Decode(t));
      decoded = String.fromCharCodes(
          decoded.codeUnits.map((c) => c - 3).toList().reversed);
      while (decoded.length % 4 != 0) {
        decoded += '=';
      }
      final inner = jsonDecode(latin1.decode(base64Decode(decoded)));
      if (inner is Map) {
        final hit = accept(
            (inner['source'] ?? inner['direct_access_url'])?.toString());
        if (hit != null) return hit;
      }
    } catch (_) {
      // Not a VOE payload; the generic extraction still runs.
    }
  }
  return null;
}

/// Best direct URL of one extension in [text]: master/playlist/index
/// manifest first, then primary quality (1080p first, qualityRank),
/// then page order. Trailer/preview/ad streams never win.
String? _pickStream(String text, String ext) {
  final re = RegExp(
      'https?://[^\\s"\'<>\\\\]+?\\.$ext(?:\\?[^\\s"\'<>\\\\]*)?',
      caseSensitive: false);
  final seen = <String>{};
  final hits = <(int, String)>[];
  for (final m in re.allMatches(text)) {
    final u = m.group(0)!.replaceAll(RegExp(r'[),.;]+$'), '');
    if (_junkStream(u) || !seen.add(u)) continue;
    if (!isDirectStreamUrl(u)) continue;
    hits.add((m.start, u));
  }
  if (hits.isEmpty) return null;
  int master(String u) =>
      RegExp(r'master|playlist|index', caseSensitive: false).hasMatch(u)
          ? 0
          : 1;
  hits.sort((a, b) {
    final m = master(a.$2).compareTo(master(b.$2));
    if (m != 0) return m;
    final q = qualityRank(_qualityIn(a.$2))
        .compareTo(qualityRank(_qualityIn(b.$2)));
    if (q != 0) return q;
    return a.$1.compareTo(b.$1);
  });
  return hits.first.$2;
}

/// Direct stream inside an embed page (old javStreamIn): hls .txt,
/// m3u8, VOE JSON, packed-JS sources, Streamtape get_video,
/// base64 video_url, JWPlayer file/src, mp4/webm/mpd, relative
/// stream paths. Null when the page carries no actual file — the
/// caller then hops to a nested embed or drops the option; the
/// landing HTML itself is never returned.
/// Base64 as pages actually ship it: url-safe alphabet, missing
/// padding, stray whitespace. Normalise before decoding or a real
/// video_url/data-embed payload is silently dropped.
String _b64Norm(String s) {
  var t = s.replaceAll(RegExp(r'\s+'), '')
      .replaceAll('-', '+')
      .replaceAll('_', '/');
  while (t.length % 4 != 0) {
    t += '=';
  }
  return t;
}

String? extractDirectStream(String html, String pageUrl,
    {int episode = 0}) {
  if (html.isEmpty) return null;
  final text = _unescapeEmbed(html);
  // MovieLinkBD Watch embed (__PD2): top-level master is
  // always Ep1; episodes[] carries each episode's master.
  // Seating the top master for Ep2+ played Ep1 labelled
  // Ep N. Seat episodes[episode-1] (or the entry whose own
  // episode number matches); absent episode = no Watch row,
  // never the Ep1 master.
  if (episode >= 1 && text.contains('__PD2')) {
    final at = text.indexOf(RegExp(r'"episodes"\s*:\s*\['));
    if (at >= 0) {
      final tail = text.substring(at);
      final masters = <(int, String)>[]; // (episodeNo or 0, url)
      var prevEnd = 0;
      for (final m in RegExp(r'"master"\s*:\s*"([^"]+)"')
          .allMatches(tail)) {
        final chunk = tail.substring(prevEnd, m.start);
        final noM = RegExp(
                r'"(?:episode|episode_number|episodeNumber|ep|number)"\s*:\s*(\d+)')
            .allMatches(chunk)
            .lastOrNull;
        masters.add(
            (noM == null ? 0 : int.tryParse(noM.group(1)!) ?? 0,
                m.group(1)!));
        prevEnd = m.end;
        if (masters.length >= 200) break;
      }
      if (masters.isNotEmpty) {
        String? pick;
        for (final e in masters) {
          if (e.$1 == episode) pick = e.$2;
        }
        if (pick == null &&
            masters.every((e) => e.$1 == 0) &&
            episode <= masters.length) {
          pick = masters[episode - 1].$2;
        }
        if (pick == null) return null;
        var u = pick.replaceAll(r'\/', '/');
        if (u.startsWith('//')) u = 'https:$u';
        return isDirectStreamUrl(u) && !isAdStreamUrl(u) ? u : null;
      }
    }
  }
  String? hit;
  final hlsTxt = RegExp(
          r'''hls3["']?\s*[:=]\s*["']((?:https?:)?//[^"'\s]+?\.txt(?:\?[^"'\s]*)?)["']''',
          caseSensitive: false)
      .firstMatch(text);
  if (hlsTxt != null && !_junkStream(hlsTxt.group(1)!)) {
    var u = hlsTxt.group(1)!;
    if (u.startsWith('//')) u = 'https:$u';
    if (isDirectStreamUrl(u)) return u;
  }
  hit = _pickStream(text, 'm3u8');
  if (hit != null) return hit;
  hit = _voeIn(text);
  if (hit != null) return hit;
  for (final unpacked in _unpackPacked(text)) {
    final inner = _unescapeEmbed(unpacked);
    hit = _pickStream(inner, 'm3u8') ?? _pickStream(inner, 'mp4');
    if (hit != null) return hit;
    for (final again in _unpackPacked(inner)) {
      final deep = _unescapeEmbed(again);
      hit = _pickStream(deep, 'm3u8') ?? _pickStream(deep, 'mp4');
      if (hit != null) return hit;
    }
  }
  hit = _streamtapeIn(text);
  if (hit != null) return hit;
  hit = _mixdropIn(text);
  if (hit != null) return hit;
  final b64 = RegExp(
          r'''video_url["']?\s*[:=]\s*["']([A-Za-z0-9+/_=-]{20,})["']''')
      .firstMatch(text);
  if (b64 != null) {
    try {
      final decoded = latin1.decode(base64Decode(_b64Norm(b64.group(1)!)));
      hit = _pickStream(decoded, 'mp4') ?? _pickStream(decoded, 'm3u8');
      if (hit != null) return hit;
    } catch (_) {
      // Not base64 after all.
    }
  }
  // JWPlayer-style file/src, double- OR single-quoted (single-quote
  // JW configs were missed entirely). Extension-less values are
  // NOT accepted on shape alone (…/hls/…, …/playlist… answered
  // HTML and played as a container error): only a proven direct
  // shape (media extension / known direct host) returns here; an
  // unproven extension-less candidate falls to the hop/hidden
  // page instead of the player.
  for (final m in RegExp(
          r'''["']?(?:file|src|url|source|stream|master|hls|playlist)["']?\s*:\s*["']([^"']+)["']''',
          caseSensitive: false)
      .allMatches(text)) {
    var u = m.group(1)!.trim();
    if (u.startsWith('//')) u = 'https:$u';
    final base = Uri.tryParse(pageUrl);
    if (base != null && !u.startsWith('http')) {
      u = base.resolve(u).toString();
    }
    if (_junkStream(u) || isLandingEmbedUrl(u)) continue;
    if (isDirectStreamUrl(u)) return u;
  }
  hit = _pickStream(text, 'mp4') ??
      _pickStream(text, 'webm') ??
      _pickStream(text, 'mpd');
  if (hit != null) return hit;
  // Relative stream path quoted in the page, resolved on the embed.
  final base = Uri.tryParse(pageUrl);
  if (base != null) {
    for (final m in RegExp(
            r'''["']((?:/(?!/))?[A-Za-z0-9._~%-]+(?:/[A-Za-z0-9._~%-]+)+\.(?:m3u8|mp4)(?:\?[^"']*)?)["']''',
            caseSensitive: false)
        .allMatches(text)) {
      final rel = m.group(1)!;
      if (_junkStream(rel)) continue;
      final u = RegExp(r'^[^/]+\.[a-z]{2,}/', caseSensitive: false)
              .hasMatch(rel)
          ? 'https://$rel'
          : base.resolve(rel).toString();
      if (isDirectStreamUrl(u)) return u;
    }
  }
  // Last resort (old javStreamIn): a base64 blob that decodes to a
  // stream URL. Bounded so a page full of tokens cannot hang resolve.
  var tried = 0;
  for (final m in RegExp(r'[A-Za-z0-9+/_=-]{60,4000}').allMatches(text)) {
    if (++tried > 20) break;
    try {
      final decoded = latin1.decode(base64Decode(_b64Norm(m.group(0)!)));
      hit = _pickStream(decoded, 'm3u8') ?? _pickStream(decoded, 'mp4');
      if (hit != null) return hit;
    } catch (_) {
      // Not base64 / not a stream.
    }
  }
  return null;
}

/// player.php?url=<embed> (and nested) unwrap; null when [url] is
/// not such a wrapper. The inner embed keeps its own origin as the
/// player referer, so the wrapper must never reach the player.
String? _playerPhpUnwrap(String url) {
  var current = url.trim();
  var unwrapped = false;
  for (var i = 0; i < 3; i++) {
    final uri = Uri.tryParse(current);
    if (uri == null || !uri.path.toLowerCase().endsWith('/player.php')) {
      break;
    }
    final inner = uri.queryParameters['url'] ?? '';
    if (!inner.startsWith('http')) break;
    current = inner;
    unwrapped = true;
  }
  return unwrapped ? current : null;
}

/// Anime landing/embed URL (episode page or its embed hosts): gets
/// the longer resolve cap + hidden fallback at any hop depth,
/// because MegaPlay's stream only exists after JS (getSources enc)
/// and 1anime -> megaplay is already hop depth 1.
bool _isAnimeLandingUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return false;
  final host = uri.host.toLowerCase();
  return host == 'anix.com.co' ||
      host == 'animesuge.cz' ||
      host == 'aniwatch.co.at' ||
      host == 'animedekho.tv' ||
      host.endsWith('.animedekho.tv') ||
      host == 'animelok.cc' ||
      host == 'megaplay.buzz' ||
      host.endsWith('.megaplay.buzz') ||
      host == '1anime.site' ||
      host.endsWith('.1anime.site') ||
      host == 'vidup.site' ||
      host == 'vidtube.site' ||
      host.endsWith('.vidtube.site') ||
      host.startsWith('flixcloud.') ||
      uri.path.toLowerCase().endsWith('/gogo-player.php') ||
      uri.path.toLowerCase().endsWith('/play2.php');
}

/// Nested embed pages inside an embed page (old javEmbedHop, bounded):
/// iframe src, data-embed(s) base64, quoted known-embed URLs.
List<String> _embedHopCandidates(String html, String pageUrl) {
  final text = _unescapeEmbed(html);
  final out = <String>[];
  final seen = <String>{pageUrl};
  void add(String raw, {bool iframe = false}) {
    var u = raw.trim();
    // player.php?url=<embed> wrapper (AnimeDekho sources): the real
    // embed is the inner URL, never the wrapper page.
    final wrapped = _playerPhpUnwrap(u);
    if (wrapped != null) u = wrapped;
    if (u.startsWith('//')) u = 'https:$u';
    final base = Uri.tryParse(pageUrl);
    if (base != null && u.startsWith('/')) u = base.resolve(u).toString();
    if (!u.startsWith('http') || !seen.add(u)) return;
    if (isAdStreamUrl(u)) return; // ad/preview iframe is not a server
    if (RegExp(
            r'google|doubleclick|googlesyndication|exoclick|popads|'
            r'adserver|/ads?/|disqus|facebook|twitter|login|signin|register|'
            r'captcha|recaptcha|histats|analytics|sharethis|addthis',
            caseSensitive: false)
        .hasMatch(u)) {
      return;
    }
    // An iframe src IS an embed by construction (anime megaplay/
    // vidnest-style hosts match no known-host pattern); the known-
    // host gate stays only for bare quoted URLs, where any link in
    // the page would otherwise be fetched as a "server".
    if (!iframe && !isLandingEmbedUrl(u)) return;
    if (isDirectStreamUrl(u)) return;
    if (out.length < 3) out.add(u);
  }

  for (final m in RegExp(
          r'''data-embeds\s*=\s*["']([A-Za-z0-9+/=]{20,})["']''',
          caseSensitive: false)
      .allMatches(text)) {
    try {
      final data = jsonDecode(latin1.decode(base64Decode(_b64Norm(m.group(1)!))));
      if (data is List) {
        for (final e in data) {
          add(e is Map ? '${e['url'] ?? ''}' : '$e');
        }
      }
    } catch (_) {
      // Ignore a malformed data-embeds payload.
    }
  }
  for (final m in RegExp(r'''data-embed\s*=\s*["']([A-Za-z0-9+/=]{20,})["']''',
          caseSensitive: false)
      .allMatches(text)) {
    try {
      add(latin1.decode(base64Decode(_b64Norm(m.group(1)!))));
    } catch (_) {
      // Ignore a malformed data-embed payload.
    }
  }
  // Aniwatch episode posts: embeds are base64 in data-hash
  // (1anime.site/megaplay, megaplay.buzz, vidup.site). Only
  // data-embed was decoded before, so Aniwatch never resolved.
  for (final m in RegExp(r'''data-hash\s*=\s*["']([A-Za-z0-9+/=_-]{20,})["']''',
          caseSensitive: false)
      .allMatches(text)) {
    try {
      final decoded =
          latin1.decode(base64Decode(_b64Norm(m.group(1)!))).trim();
      if (decoded.startsWith('http')) add(decoded, iframe: true);
    } catch (_) {
      // Ignore a malformed data-hash payload.
    }
  }
  for (final m in RegExp(
          r'''<iframe[^>]+(?:src|data-src|data-lazy-src)\s*=\s*["']([^"'\s<>]+)["']''',
          caseSensitive: false)
      .allMatches(text)) {
    add(m.group(1)!, iframe: true);
  }
  for (final m in RegExp(r'''["'](https?://[^"'\s<>]+)["']''')
      .allMatches(text)) {
    if (out.length >= 3) break;
    add(m.group(1)!);
  }
  return out;
}

/// Fetch one embed page. A redirect to a direct file, a media
/// content-type, or media magic bytes (#EXTM3U / ftyp / EBML / FLV /
/// TS sync) means the URL already IS the file behind a landing-shaped
/// path — returned as [direct], never dropped. Otherwise [html] is
/// the page body for extractDirectStream. Bounded: 5 redirects, 8 s
/// per hop, 3 MB body.
Future<({String html, String direct})> _fetchEmbedPage(
    String url, String referer) async {
  // Native first (cookies/UA/referer like the old tubeTextFastRef):
  // embed hosts gate on all three, Dart alone got 403/challenge.
  final native =
      await nativeHttpText(url, referer: referer, timeoutSec: 8);
  if (native != null) {
    final status = (native['status'] as num).toInt();
    final body = '${native['body'] ?? ''}';
    final finalUrl = '${native['url'] ?? url}';
    final type = '${native['contentType'] ?? ''}'.toLowerCase();
    if (status >= 200 && status < 400) {
      if (isAdStreamUrl(finalUrl)) {
        return (html: '', direct: ''); // redirect landed on ad media
      }
      // A direct-extension final URL whose body is HTML is a
      // landing/error page, not the file (extension-less/direct
      // hole): read it as a page, never hand it to the player.
      final htmlBody = body.trimLeft().startsWith('<') ||
          type.contains('text/html');
      if (!htmlBody &&
          (isDirectStreamUrl(finalUrl) ||
              type.startsWith('video/') ||
              type.contains('mpegurl') ||
              type.contains('mp2t') ||
              body.trimLeft().startsWith('#EXTM3U'))) {
        return (html: '', direct: finalUrl);
      }
      if (body.isNotEmpty && !_challengeRe.hasMatch(body.length > 65536
          ? body.substring(0, 65536)
          : body)) {
        return (html: body, direct: '');
      }
      // Challenge/empty native answer: Dart would only re-ask the
      // same gate with a weaker fingerprint; report no page.
      if (body.isNotEmpty) return (html: '', direct: '');
    } else if (status >= 400 && status < 500) {
      return (html: '', direct: '');
    }
  }
  var current = url;
  var ref = referer;
  for (var hop = 0; hop <= 5; hop++) {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final uri = Uri.tryParse(current);
      if (uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty) {
        return (html: '', direct: '');
      }
      final req =
          await client.getUrl(uri).timeout(const Duration(seconds: 8));
      req.followRedirects = false;
      req.headers.set(HttpHeaders.userAgentHeader, _ua);
      req.headers.set(HttpHeaders.acceptHeader,
          'text/html,application/xhtml+xml,application/json');
      if (ref.isNotEmpty) req.headers.set(HttpHeaders.refererHeader, ref);
      final res = await req.close().timeout(const Duration(seconds: 8));
      final location = res.headers.value(HttpHeaders.locationHeader);
      if (res.statusCode >= 300 && res.statusCode < 400 && location != null) {
        await res.drain<void>().timeout(const Duration(seconds: 3),
            onTimeout: () {});
        final next = uri.resolve(location).toString();
        if (isAdStreamUrl(next)) return (html: '', direct: '');
        if (isDirectStreamUrl(next)) return (html: '', direct: next);
        ref = current;
        current = next;
        continue;
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        await res.drain<void>().timeout(const Duration(seconds: 3),
            onTimeout: () {});
        return (html: '', direct: '');
      }
      final type = (res.headers.contentType?.mimeType ?? '').toLowerCase();
      final bytes = <int>[];
      await for (final chunk
          in res.timeout(const Duration(seconds: 8))) {
        bytes.addAll(chunk.take(3 * 1024 * 1024 - bytes.length));
        if (bytes.length >= 3 * 1024 * 1024) break;
      }
      final head = latin1.decode(bytes.take(64).toList(), allowInvalid: true);
      final mediaMagic = head.contains('#EXTM3U') ||
          (bytes.length > 8 && latin1.decode(bytes.sublist(4, 8)) == 'ftyp') ||
          (bytes.length > 4 &&
              bytes[0] == 0x1A &&
              bytes[1] == 0x45 &&
              bytes[2] == 0xDF &&
              bytes[3] == 0xA3) ||
          head.startsWith('FLV') ||
          (bytes.length > 376 &&
              bytes[0] == 0x47 &&
              bytes[188] == 0x47 &&
              bytes[376] == 0x47);
      if (mediaMagic ||
          type.startsWith('video/') ||
          type.contains('mpegurl') ||
          type.contains('mp2t')) {
        return isAdStreamUrl(current)
            ? (html: '', direct: '')
            : (html: '', direct: current);
      }
      if (_challengeRe.hasMatch(head)) return (html: '', direct: '');
      return (
        html: utf8.decode(bytes, allowMalformed: true),
        direct: ''
      );
    } catch (_) {
      return (html: '', direct: '');
    } finally {
      client.close(force: true);
    }
  }
  return (html: '', direct: '');
}

/// Positive-only embed resolution cache (10 min, old CG_PRE): a
/// verified file is reused; a failure is never cached, so a retry
/// after Verify / a transient timeout resolves fresh.
final Map<String, (DateTime, String, String, int)> _embedCache = {};

/// Resolves one embed/landing URL to (direct file, embed URL the
/// file was found on). The embed URL matters: the player referer
/// must be the EMBED origin (MegaPlay master m3u8 403s without
/// Referer https://megaplay.buzz/), not the episode-page origin
/// the option started from.
/// Vidara embed -> master m3u8 via its own /api/stream POST.
/// Gated to vidara hosts; any failure returns null and the
/// generic hop/hidden-render path continues unchanged.
Future<String?> _vidaraApiStream(String url, String referer) async {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      !RegExp(r'(^|\.)vidara\.[a-z]+$').hasMatch(uri.host.toLowerCase())) {
    return null;
  }
  final code = uri.pathSegments.where((e) => e.isNotEmpty).lastOrNull ?? '';
  if (code.isEmpty) return null;
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 8);
  try {
    final req = await client
        .postUrl(Uri.parse('${uri.origin}/api/stream'))
        .timeout(const Duration(seconds: 10));
    req.headers.set(HttpHeaders.userAgentHeader, _ua);
    req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
    req.headers.set(HttpHeaders.refererHeader, url);
    req.write(jsonEncode(
        {'filecode': code, 'device': 'mobile', 'codecs': <String>[]}));
    final res = await req.close().timeout(const Duration(seconds: 10));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      await res.drain<void>().timeout(const Duration(seconds: 3),
          onTimeout: () {});
      return null;
    }
    final body = await res
        .transform(utf8.decoder)
        .join()
        .timeout(const Duration(seconds: 10));
    final m = RegExp(r'"streaming_url"\s*:\s*"([^"]+)"').firstMatch(body);
    var u = (m?.group(1) ?? '').replaceAll(r'\/', '/');
    if (u.startsWith('//')) u = 'https:$u';
    return u.startsWith('http') && !_junkStream(u) ? u : null;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

/// Bounded multipart POST (Drivecloud / MoviBD-link plugin flow):
/// returns the body text, null on any non-2xx/timeout. The site's
/// own public button flow only — no login, no gate bypass.
Future<String?> _postMultipart(
    String url, Map<String, String> fields, String referer) async {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) return null;
  final boundary =
      '----onair${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';
  final body = StringBuffer();
  fields.forEach((k, v) {
    body.write('--$boundary\r\n'
        'Content-Disposition: form-data; name="$k"\r\n\r\n$v\r\n');
  });
  body.write('--$boundary--\r\n');
  // Native first (MoviBD phone FAIL 2026-12-26): every caller is
  // the MoviBD/Drivecloud plugin flow, and plain Dart POSTs carry
  // no CookieManager cookies and a non-browser TLS fingerprint —
  // the token/worker flow that passed from the VM never seated a
  // file on the phone. Native httpText sends the WebView UA +
  // jar cookies like the title-page fetch. Dart stays as the
  // fallback when native is unavailable or fails fast; a slow
  // native failure does not stack a second full POST chain.
  final nativeWatch = Stopwatch()..start();
  final native = await nativeHttpText(url,
      referer: referer,
      method: 'POST',
      body: body.toString(),
      headers: {
        'Content-Type': 'multipart/form-data; boundary=$boundary',
        'X-Requested-With': 'XMLHttpRequest',
      },
      timeoutSec: 7);
  if (native != null) {
    final status = (native['status'] as num).toInt();
    final text = '${native['body'] ?? ''}';
    if (status >= 200 && status < 300 && text.isNotEmpty) return text;
    if (nativeWatch.elapsed > const Duration(seconds: 5)) return null;
  } else if (nativeWatch.elapsed > const Duration(seconds: 5)) {
    return null;
  }
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 8);
  try {
    final req = await client.postUrl(uri).timeout(const Duration(seconds: 8));
    req.headers.set(HttpHeaders.userAgentHeader, _ua);
    req.headers.set(HttpHeaders.contentTypeHeader,
        'multipart/form-data; boundary=$boundary');
    if (referer.isNotEmpty) {
      req.headers.set(HttpHeaders.refererHeader, referer);
    }
    req.write(body.toString());
    final res = await req.close().timeout(const Duration(seconds: 12));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      await res.drain<void>().timeout(const Duration(seconds: 3),
          onTimeout: () {});
      return null;
    }
    return await res
        .transform(const Utf8Decoder(allowMalformed: true))
        .join()
        .timeout(const Duration(seconds: 12));
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

/// Drivecloud embed (MoviBD Watch Online, live 2026-12-25): the
/// player is click-to-start, so the static page and the hidden
/// render hold no stream at all — the file only exists after
/// POST /api/r2.php {drive_id} (DRIVE_ID in the page), which
/// answers the R2 file URL or {status:processing} while it
/// prepares. Replay that exact call, poll bounded, validate the
/// file shape. Gated to drivecloud hosts; failure returns null
/// and the generic hop/hidden path continues unchanged.
Future<String?> _drivecloudApiStream(
    String url, String html, String referer) async {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      !RegExp(r'(^|\.)drivecloud\.[a-z]+$')
          .hasMatch(uri.host.toLowerCase())) {
    return null;
  }
  final driveId = RegExp(r"DRIVE_ID\s*=\s*'([^']+)'").firstMatch(html)?.group(1) ??
      RegExp(r'DRIVE_ID\s*=\s*"([^"]+)"').firstMatch(html)?.group(1) ??
      '';
  if (driveId.isEmpty) return null;
  for (var poll = 0; poll < 3; poll++) {
    if (poll > 0) {
      await Future<void>.delayed(const Duration(seconds: 3));
    }
    final text = await _postMultipart(
        '${uri.origin}/api/r2.php', {'drive_id': driveId}, url);
    if (text == null) return null;
    dynamic data;
    try {
      data = jsonDecode(text);
    } catch (_) {
      return null;
    }
    if (data is Map && data['status'] == 'processing') continue;
    var u = data is String
        ? data
        : data is Map
            ? '${data['url'] ?? data['download_url'] ?? ''}'
            : '';
    u = u.replaceAll(r'\/', '/').trim();
    if (u.startsWith('//')) u = 'https:$u';
    // The r2.php answer is the file itself; it may be an
    // extensionless signed R2 URL isDirectStreamUrl cannot
    // shape-prove. Junk/ad shapes still never seat.
    return u.startsWith('http') && !_junkStream(u) && !isAdStreamUrl(u)
        ? u
        : null;
  }
  return null;
}


/// MegaPlay direct API (Anix/AnimeSuge/Aniwatch embeds, live
/// 2026-12-26): the embed page carries data-id + type; its own
/// player calls /stream/getSources?id=&type= and AES-CBC-decrypts
/// `enc` with key/IV constants in its public e1-player JS. The
/// hidden render of that player failed/timed out on the phone
/// (Anix failed, AnimeSuge checking at 13s) while the chain was
/// healthy, and adaptive playback stuck at 720p although the
/// master carries 1080p. Replay the player's own call: key/IV
/// are read from the player JS at runtime (never baked in, so a
/// rotation self-heals), decrypt, then seat the highest proven
/// variant playlist. Any failure returns null and the generic
/// hop/hidden-render path continues unchanged.
List<int> _aesInvSbox() {
  int gfMul(int a, int b) {
    var r = 0;
    while (b != 0) {
      if (b & 1 != 0) r ^= a;
      a = ((a << 1) ^ ((a & 0x80) != 0 ? 0x11b : 0)) & 0xff;
      b >>= 1;
    }
    return r & 0xff;
  }

  final sbox = List<int>.filled(256, 0);
  for (var i = 0; i < 256; i++) {
    var inv = 0;
    if (i != 0) {
      for (var j = 1; j < 256; j++) {
        if (gfMul(i, j) == 1) {
          inv = j;
          break;
        }
      }
    }
    var x = inv;
    for (var k = 0; k < 4; k++) {
      x = ((x << 1) | (x >> 7)) & 0xff;
      inv ^= x;
    }
    sbox[i] = (inv ^ 0x63) & 0xff;
  }
  final invSbox = List<int>.filled(256, 0);
  for (var i = 0; i < 256; i++) {
    invSbox[sbox[i]] = i;
  }
  return invSbox;
}

final List<int> _invSbox = _aesInvSbox();
const List<int> _rcon = [1, 2, 4, 8, 16, 32, 64];

/// AES-256-CBC decrypt (PKCS7 unpad), null on any bad shape.
List<int>? _aes256CbcDecrypt(List<int> ct, List<int> key, List<int> iv) {
  if (ct.isEmpty || ct.length % 16 != 0 || key.length != 32 || iv.length != 16) {
    return null;
  }
  int gfMul(int a, int b) {
    var r = 0;
    while (b != 0) {
      if (b & 1 != 0) r ^= a;
      a = ((a << 1) ^ ((a & 0x80) != 0 ? 0x11b : 0)) & 0xff;
      b >>= 1;
    }
    return r & 0xff;
  }

  // Forward S-box from the inverse table, for key expansion.
  final sbox = List<int>.filled(256, 0);
  for (var i = 0; i < 256; i++) {
    sbox[_invSbox[i]] = i;
  }
  final w = List<int>.from(key);
  for (var i = 8; i < 60; i++) {
    var t = w.sublist((i - 1) * 4, i * 4);
    if (i % 8 == 0) {
      t = [sbox[t[1]] ^ _rcon[i ~/ 8 - 1], sbox[t[2]], sbox[t[3]], sbox[t[0]]];
    } else if (i % 8 == 4) {
      t = [sbox[t[0]], sbox[t[1]], sbox[t[2]], sbox[t[3]]];
    }
    for (var j = 0; j < 4; j++) {
      w.add(w[(i - 8) * 4 + j] ^ t[j]);
    }
  }
  List<int> decryptBlock(List<int> block) {
    final st = List<int>.generate(16, (i) => block[i] ^ w[224 + i]);
    for (var round = 13; round >= 1; round--) {
      // InvShiftRows + InvSubBytes
      final t = List<int>.filled(16, 0);
      for (var r = 0; r < 4; r++) {
        for (var c = 0; c < 4; c++) {
          t[c * 4 + r] = _invSbox[st[((c - r) % 4) * 4 + r]];
        }
      }
      for (var i = 0; i < 16; i++) {
        st[i] = t[i] ^ w[round * 16 + i];
      }
      // InvMixColumns
      for (var c = 0; c < 4; c++) {
        final a = st.sublist(c * 4, c * 4 + 4);
        st[c * 4] = gfMul(a[0], 14) ^ gfMul(a[1], 11) ^ gfMul(a[2], 13) ^ gfMul(a[3], 9);
        st[c * 4 + 1] = gfMul(a[0], 9) ^ gfMul(a[1], 14) ^ gfMul(a[2], 11) ^ gfMul(a[3], 13);
        st[c * 4 + 2] = gfMul(a[0], 13) ^ gfMul(a[1], 9) ^ gfMul(a[2], 14) ^ gfMul(a[3], 11);
        st[c * 4 + 3] = gfMul(a[0], 11) ^ gfMul(a[1], 13) ^ gfMul(a[2], 9) ^ gfMul(a[3], 14);
      }
    }
    final out = List<int>.filled(16, 0);
    for (var r = 0; r < 4; r++) {
      for (var c = 0; c < 4; c++) {
        out[c * 4 + r] = _invSbox[st[((c - r) % 4) * 4 + r]] ^ w[c * 4 + r];
      }
    }
    return out;
  }

  final pt = <int>[];
  var prev = iv;
  for (var off = 0; off < ct.length; off += 16) {
    final block = ct.sublist(off, off + 16);
    final dec = decryptBlock(block);
    for (var i = 0; i < 16; i++) {
      pt.add(dec[i] ^ prev[i]);
    }
    prev = block;
  }
  final pad = pt.last;
  if (pad < 1 || pad > 16 || pad > pt.length) return null;
  for (var i = pt.length - pad; i < pt.length; i++) {
    if (pt[i] != pad) return null;
  }
  return pt.sublist(0, pt.length - pad);
}

(String, String)? _megaKeyIv;
DateTime? _megaKeyIvAt;

Future<(String, String)?> _megaplayKeyIv(String origin) async {
  if (_megaKeyIv != null &&
      _megaKeyIvAt != null &&
      DateTime.now().difference(_megaKeyIvAt!) <
          const Duration(hours: 6)) {
    return _megaKeyIv;
  }
  final js = await _animeFetch('$origin/lib/e1-player.min.js', '$origin/');
  if (js == null) return null;
  final k = RegExp(r'SOURCE_ENC_KEY="([^"]*)"').firstMatch(js)?.group(1);
  final v = RegExp(r'SOURCE_ENC_IV="([^"]*)"').firstMatch(js)?.group(1);
  if (k == null || v == null || k.isEmpty || v.isEmpty) return null;
  _megaKeyIv = (k, v);
  _megaKeyIvAt = DateTime.now();
  return _megaKeyIv;
}

/// Highest variant of an HLS master, probe-proven; master itself
/// when it is already a media playlist or the variant is dead.
int _heightClass(int h) => h >= 2000
    ? 2160
    : h >= 1400
        ? 1440
        : h >= 1000
            ? 1080
            : h >= 700
                ? 720
                : h >= 460
                    ? 480
                    : h >= 340
                        ? 360
                        : h;

Future<(String, int)> _seatHighestVariant(String master, String referer) async {
  final body = await _animeFetch(master, referer);
  if (body == null || !body.contains('#EXT-X-STREAM-INF')) {
    return (master, _qualityIn(master));
  }
  var bestQ = 0;
  var bestUrl = '';
  final lines = body.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final m = RegExp(r'RESOLUTION=\d+x(\d+)').firstMatch(lines[i]);
    if (m == null) continue;
    final q = int.tryParse(m.group(1)!) ?? 0;
    for (var j = i + 1; j < lines.length; j++) {
      final u = lines[j].trim();
      if (u.isEmpty || u.startsWith('#')) continue;
      if (q > bestQ) {
        try {
          bestUrl = Uri.parse(master).resolve(u).toString();
          bestQ = q;
        } catch (_) {
          // Bad variant line: skip it, never abort the resolve.
        }
      }
      break;
    }
  }
  if (bestUrl.isEmpty || bestQ <= 0) return (master, _qualityIn(master));
  final probe = await _animeFetch(bestUrl, referer);
  if (probe == null || !probe.contains('#EXTM3U')) {
    return (master, _heightClass(bestQ));
  }
  return (bestUrl, _heightClass(bestQ));
}

Future<(String, int)?> _megaplayApiStream(
    String url, String html, String referer) async {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      !RegExp(r'(^|\.)megaplay\.buzz$').hasMatch(uri.host.toLowerCase())) {
    return null;
  }
  final id = RegExp(r'data-id="(\d+)"').firstMatch(html)?.group(1) ?? '';
  if (id.isEmpty) return null;
  final type = RegExp(r"type:\s*'(sub|dub|hsub)'").firstMatch(html)?.group(1) ??
      (uri.path.contains('/dub') ? 'dub' : 'sub');
  final sParam = uri.queryParameters['s'] ?? '';
  final api = '${uri.origin}/stream/getSources?id=$id&type=$type'
      '${sParam.isEmpty ? '' : '&s=${Uri.encodeQueryComponent(sParam)}'}';
  final body = await _animeFetch(api, url, headers: _ajaxHeaders);
  if (body == null) return null;
  String file = '';
  try {
    final j = jsonDecode(body);
    if (j is! Map) return null;
    final src = j['sources'];
    if (src is Map) file = '${src['file'] ?? ''}';
    if (file.isEmpty && src is List && src.isNotEmpty && src.first is Map) {
      file = '${(src.first as Map)['file'] ?? ''}';
    }
    final enc = '${j['enc'] ?? ''}';
    if (file.isEmpty && enc.isNotEmpty) {
      final kv = await _megaplayKeyIv(uri.origin);
      if (kv == null) return null;
      List<int> pad(String s, int n) {
        final b = utf8.encode(s);
        return List<int>.generate(n, (i) => i < b.length ? b[i] : 0);
      }

      final ct = base64Decode(_b64Norm(enc));
      final pt = _aes256CbcDecrypt(ct, pad(kv.$1, 32), pad(kv.$2, 16));
      if (pt == null) return null;
      final payload = jsonDecode(utf8.decode(pt));
      if (payload is Map) file = '${payload['file'] ?? ''}';
    }
  } catch (_) {
    return null;
  }
  file = file.replaceAll(r'\/', '/').trim();
  if (!file.startsWith('http') || _junkStream(file) || isAdStreamUrl(file)) {
    return null;
  }
  if (file.contains('.m3u8')) {
    try {
      return await _seatHighestVariant(file, '${uri.origin}/');
    } catch (_) {
      return (file, _qualityIn(file));
    }
  }
  return (file, _qualityIn(file));
}

Future<(String, String, int)?> _resolveEmbedUrl(String url, String referer,
    {int depth = 0, Set<String>? seen, int episode = 0}) async {
  if (isAdStreamUrl(url)) return null;
  final unwrapped = _playerPhpUnwrap(url);
  if (unwrapped != null) {
    final origin = Uri.tryParse(url)?.origin ?? '';
    return _resolveEmbedUrl(unwrapped, origin.isEmpty ? referer : '$origin/',
        depth: depth, seen: seen, episode: episode);
  }
  // Episode in the cache key: an MLBD __PD2 embed resolves
  // to a different master per episode; the URL-only cache
  // replayed Ep1's master for every episode.
  final cacheKey = episode > 0 ? '$url|ep$episode' : url;
  final hit = _embedCache[cacheKey];
  if (hit != null &&
      DateTime.now().difference(hit.$1) < const Duration(minutes: 10)) {
    return isAdStreamUrl(hit.$2) ? null : (hit.$2, hit.$3, hit.$4);
  }
  final visited = seen ?? <String>{};
  if (!visited.add(url) || visited.length > 8) return null;
  final page = await _fetchEmbedPage(url, referer);
  String? direct = page.direct.isNotEmpty ? page.direct : null;
  var embedUrl = url;
  var directQuality = 0;
  if (direct == null && page.html.isNotEmpty) {
    direct = extractDirectStream(page.html, url, episode: episode);
    // Vidara (Rtally SR 9): stream only exists after POST
    // /api/stream {filecode} (live-proven 2026-12-25, returns
    // streaming_url master m3u8); the static page has none and
    // hidden render was the only, slow, route.
    // Drivecloud (MoviBD Watch Online): click-to-start player,
    // stream only after POST /api/r2.php {drive_id}.
    if (direct == null) {
      final mega = await _megaplayApiStream(url, page.html, referer);
      if (mega != null) {
        direct = mega.$1;
        directQuality = mega.$2;
      }
    }
    direct ??= await _drivecloudApiStream(url, page.html, referer);
    direct ??= await _vidaraApiStream(url, referer);
    // Doodstream family: file only exists after the pass_md5 call.
    direct ??= await resolveDoodPassMd5(page.html, url);
    if (direct == null && depth < 2) {
      final hops = _embedHopCandidates(page.html, url);
      if (hops.isNotEmpty) {
        final origin = Uri.tryParse(url)?.origin ?? '';
        final tries = await Future.wait([
          for (final hop in hops)
            _resolveEmbedUrl(hop, origin.isEmpty ? url : '$origin/',
                depth: depth + 1, seen: {...visited}, episode: episode)
        ]);
        for (final t in tries) {
          if (t != null) {
            direct = t.$1;
            embedUrl = t.$2;
            directQuality = t.$3;
            break;
          }
        }
      }
    }
  }
  // JS-built embed players (xMovies dood/mixdrop/streamtape rows,
  // MegaPlay getSources-enc, FlixCloud): read the rendered page in
  // the hidden browser (old hiddenPageText) and extract from that.
  // Anime embeds reach here at hop depth 1+ (Aniwatch data-hash ->
  // 1anime -> megaplay), so the old depth-0-only gate meant the
  // fallback never fired for them; anime landing URLs fire at any
  // depth, other known embed hosts stay depth 0.
  if (direct == null &&
      isLandingEmbedUrl(url) &&
      (depth == 0 || _isAnimeLandingUrl(url))) {
    final String? rendered =
        await nativeHiddenPage(url,
        // Anime embeds: wait for the actual manifest in the DOM,
        // not the word 'video' (present in scripts before
        // getSources returns); timeout still returns last HTML.
        waitFor: _isAnimeLandingUrl(url) ? '.m3u8' : 'video',
        timeoutSec: 12);
    if (rendered != null && rendered.isNotEmpty) {
      direct = extractDirectStream(rendered, url, episode: episode);
      direct ??= await resolveDoodPassMd5(rendered, url);
      if (direct == null && depth < 2) {
        // Rendered page may only reveal the nested embed iframe
        // (1anime shell -> megaplay): hop once from the render.
        for (final hop in _embedHopCandidates(rendered, url)) {
          final t = await _resolveEmbedUrl(hop, url,
              depth: depth + 1, seen: {...visited}, episode: episode);
          if (t != null) {
            direct = t.$1;
            embedUrl = t.$2;
            directQuality = t.$3;
            break;
          }
        }
      }
    }
  }
  if (direct != null && !isLandingEmbedUrl(direct) && !isAdStreamUrl(direct)) {
    if (_embedCache.length >= 60) {
      _embedCache.remove(_embedCache.keys.first);
    }
    _embedCache[cacheKey] =
        (DateTime.now(), direct, embedUrl, directQuality);
    return (direct, embedUrl, directQuality);
  }
  return null;
}

/// Resolve every landing/embed stream option to its actual file, in
/// parallel (cap 8), preserving order. Direct and download options
/// pass through untouched. An embed that will not resolve is dropped
/// — never handed to the player as HTML — so the caller auto-nexts
/// to the next server/source silently. The resolved option carries
/// the embed origin as referer (CDN referer checks, old
/// cgResolveLanding).
Future<List<StreamOption>> resolveLandingOptions(
    List<StreamOption> options,
    {int deadlineSec = 0,
    bool keepLanding = false,
    int episode = 0}) async {
  if (!options.any((o) => o.isLanding)) return options;
  var landingSeen = 0;
  final jobs = <Future<(String, String, int)?>>[
    for (final o in options)
      if (o.isLanding && ++landingSeen <= 16) // Rtally seats 10 servers; 8 dropped SR10/SR12 (bug 5)
        // One hung embed host must not hold every other server.
        // Anime embeds need fetch + hop + hidden render (12s):
        // live Demon Slayer hops measured ~2.5-3.7s each, so
        // fetch+hop+render fits 20s; the old 28s cap alone
        // exceeded the whole filmed Finding. Others 16s.
        _landingPool
            .run(() => _resolveEmbedUrl(o.url, o.referer,
                episode: o.episode > 0 ? o.episode : episode))
            .timeout(
            Duration(seconds: _isAnimeLandingUrl(o.url) ? 20 : 16),
            onTimeout: () => null)
      else
        Future<(String, String, int)?>.value(null)
  ];
  // Rtally partial deadline (phone 2026-12-26, Evil Hunter: 5
  // catalogue servers SR6/SR1/SR7/SR9/SR12 + 1080/720/480 packs,
  // Source showed ONE 720p row): Future.wait was all-or-nothing,
  // so the slowest embed (fetch + 12s hidden render, native cap
  // 3) held every resolved server until the caller's 10s timeout
  // discarded the whole landing list. With a deadline, servers
  // resolved so far seat at once; unresolved embeds stay as
  // honest yellow landing rows (keepLanding) for the mini
  // player's background resolve instead of vanishing. Default
  // (deadlineSec 0) is the old behaviour for every other site.
  final resolved =
      List<(String, String, int)?>.filled(options.length, null);
  final tracked = <Future<void>>[
    for (var i = 0; i < jobs.length; i++)
      jobs[i].then((v) {
        resolved[i] = v;
      }, onError: (_) {}),
  ];
  // Mandatory deadline (state lane): await-all let the
  // slowest embed hold every seated server. Default bound
  // matches the per-embed cap; resolved-so-far rows seat,
  // unresolved stay landing rows only when keepLanding.
  final effectiveDeadline = deadlineSec > 0
      ? deadlineSec
      : (options.any((o) => o.isLanding && _isAnimeLandingUrl(o.url))
          ? 20
          : 16);
  await Future.wait(tracked)
      .timeout(Duration(seconds: effectiveDeadline),
          onTimeout: () => const <void>[]);
  final out = <StreamOption>[];
  final seenUrls = <String>{};
  for (var i = 0; i < options.length; i++) {
    final o = options[i];
    if (!o.isLanding) {
      if (isHardAdStreamUrl(o.url) ||
          ((!o.isDownload || o.isDirect) && isAdStreamUrl(o.url))) {
        continue;
      }
      if (seenUrls.add(o.url)) out.add(o);
      continue;
    }
    final hit = resolved[i];
    if (hit == null || isAdStreamUrl(hit.$1)) {
      // Keep the unresolved embed as a yellow landing row: it is
      // a real website server, Source must list it, and the mini
      // player resolves landing rows in the background / on tap
      // (never handed to ExoPlayer as HTML).
      if (keepLanding && o.isPlayable && seenUrls.add(o.url)) {
        out.add(o);
      }
      continue;
    }
    if (!seenUrls.add(hit.$1)) continue;
    final direct = hit.$1;
    // Embed origin, not episode origin: MegaPlay's master m3u8
    // answers 403 without Referer https://megaplay.buzz/.
    final origin = Uri.tryParse(hit.$2)?.origin ?? '';
    final seated = StreamOption(
        label: o.label,
        url: direct,
        quality: hit.$3 > 0 ? hit.$3 : (o.quality > 0 ? o.quality : _qualityIn(direct)),
        server: o.server,
        referer: origin.isEmpty ? o.referer : '$origin/',
        episode: o.episode,
        season: o.season);
    seated.reserves = o.reserves;
    out.add(seated);
  }
  // Order preserved: a manually chosen server stays first in the
  // player queue; resolveSourceDetailed sorts its merged list itself.
  return out;
}

/// MovieLinkBD download-anchor decode (old build-91 mlDec): the real
/// /file/<id> path is XOR-obfuscated in data-dl (base64) with an LCG
/// seeded by data-ds (hex) advanced data-dr rounds. Flutter never
/// decoded it, so MLBD rows showed only a generic "download pack"
/// (or nothing) and Play Now had no file to stream.
String mlDec(String data, String seedHex, String rounds) {
  try {
    var n = int.parse(seedHex, radix: 16) & 0xFFFFFFFF;
    final r = int.tryParse(rounds) ?? 0;
    for (var i = 0; i < r; i++) {
      n = (n * 1103515245 + 12345) & 0xFFFFFFFF;
    }
    final bytes = base64Decode(data);
    final out = StringBuffer();
    for (final b in bytes) {
      n = (n * 1103515245 + 12345) & 0xFFFFFFFF;
      out.writeCharCode(b ^ ((n >> 16) & 255));
    }
    return out.toString();
  } catch (_) {
    return '';
  }
}

/// One HTML attribute value from a tag's attribute string.
String _attrOf(String attrs, String name) {
  final m = RegExp('$name\\s*=\\s*["\']([^"\']*)["\']',
          caseSensitive: false)
      .firstMatch(attrs);
  return m?.group(1)?.trim() ?? '';
}

/// Extracts direct streams, embeds and download links from a title page.
/// Landing HTML itself is never returned as a stream (Rtally rule).
/// For series, links that name a different episode are dropped and links
/// naming [episode] are labelled Ep N (part 20 exact episode links);
/// unnumbered streams stay as generic servers.
List<StreamOption> extractOptions(String html, ShowSource s,
    {int episode = 1, int season = 0}) {
  final effSeason = season > 0 ? season : s.season;
  // Embedded-JSON pages (Deepto Play) escape slashes/quotes; unescape
  // first or manifest URLs are cut at the first backslash.
  final text = html
      .replaceAll(r'\/', '/')
      .replaceAll(r'\"', '"')
      .replaceAll('&amp;', '&');
  final out = <StreamOption>[];
  // 'ep12'/'episode 12' count, and 'e-12' with a separator; a bare
  // 'e123' inside a URL path is a file id, not an episode marker --
  // matching it dropped valid streams for every other episode.
  // SxxExx included: "s01e05" has no word boundary before the e, so
  // the ep/e- patterns alone let other episodes' links through.
  // Range packs ("s01e01-02", "Ep 1-8", Ullu/ALTT style) cover every
  // episode inside the range and are labelled as a range, not Ep 1.
  final epRangeRe = RegExp(
      r'\b(?:s(\d{1,2})e(\d{1,4})|ep(?:isode)?[\s._-]?(\d{1,4}))\s*[-–]\s*(?:e)?(\d{1,4})\b',
      caseSensitive: false);
  final epRe = RegExp(
      r'\b(?:s(\d{1,2})e(\d{1,4})|ep(?:isode)?[\s._-]?(\d{1,4})|e[\s._-](\d{1,4}))\b',
      caseSensitive: false);
  // Non-video iframes/embeds that used to show as dead "servers".
  final junkHostRe = RegExp(
      r'(google\.com/recaptcha|recaptcha|facebook\.com|twitter\.com|x\.com/widgets|disqus\.com|googletagmanager|google-analytics|doubleclick|adsystem|youtube\.com/embed|youtu\.be|vimeo\.com/video)',
      caseSensitive: false);
  final trailerRe =
      RegExp(r'trailer|teaser|preview|promo', caseSensitive: false);
  void add(String label, String url,
      {bool download = false, String server = ''}) {
    var u = url.trim().replaceAll(RegExp(r'[),.;]+$'), '');
    if (u.startsWith('//')) u = 'https:$u';
    if (u.startsWith('/')) u = '${s.origin}$u';
    if (!RegExp(r'^https?://', caseSensitive: false).hasMatch(u)) {
      // Bare relative href ("links/abc", "ep-2"): resolve against the
      // title page instead of dropping a real server link.
      // 'httpjunk://x' is not relative and not http: it used to pass
      // the startsWith('http') check as a dead server row.
      if (RegExp(r'^[a-z][a-z0-9+.-]*:', caseSensitive: false).hasMatch(u)) {
        return;
      }
      final base = Uri.tryParse(s.pageUrl);
      if (base == null || u.startsWith('#')) return;
      u = base.resolve(u).toString();
    }
    final parsed = Uri.tryParse(u);
    if (parsed == null ||
        (parsed.scheme != 'http' && parsed.scheme != 'https') ||
        parsed.host.isEmpty) {
      return;
    }
    u = parsed.toString();
    if (s.site == 'rtally') {
      // Series single-episode download buttons go through an
      // interstitial /download/{q}/redirect?link={mirror}&episode=n:
      // take the mirror directly, never the interstitial page.
      final link = parsed.queryParameters['link'];
      if (parsed.path.contains('/download/') &&
          link != null &&
          link.startsWith('http')) {
        u = link;
      }
      u = rtallyMirrorRewrite(u);
    }
    if (u == s.pageUrl) return;
    if (junkHostRe.hasMatch(u)) return;
    // Trailer/preview/guide-ad media on the title page is never
    // this title's stream (MLBD 1DM guide mp4 played as the movie).
    // A direct file keeps no download-flag bypass: isPlayable would
    // stream it. Non-direct download packs keep their row.
    if (isHardAdStreamUrl(u) ||
        ((!download || isDirectStreamUrl(u)) &&
            (trailerRe.hasMatch(u) ||
                _junkStream(u) ||
                isAdStreamUrl(u, label: label)))) {
      return;
    }
    if (out.any((o) => o.url == u)) return;
    if (out.length >= 40) return;
    var epNo = 0;
    var rangeLabel = '';
    if (s.type != 'movie') {
      final hay = '$label $u';
      // Every episode marker must agree, not only the first: a label
      // "Episode 5" over an s01e06 URL is Ep 6's link, and checking
      // the first match alone let it play as Ep 5.
      var sawMarker = false;
      final rangeSpans = <(int, int)>[];
      for (final rm in epRangeRe.allMatches(hay)) {
        final snNo = int.tryParse(rm.group(1) ?? '') ?? 0;
        final from =
            int.tryParse(rm.group(2) ?? rm.group(3) ?? '') ?? 0;
        final to = int.tryParse(rm.group(4) ?? '') ?? 0;
        // "S01E01-1080p" is Ep 1 at 1080p, not an Ep 1-1080 pack.
        const qualities = {240, 360, 480, 720, 1080, 1440, 2160};
        if (from <= 0 ||
            to < from ||
            to - from > 500 ||
            (qualities.contains(to) && to - from > 100)) {
          continue;
        }
        sawMarker = true;
        rangeSpans.add((rm.start, rm.end));
        if (snNo > 0 && effSeason > 0 && snNo != effSeason) return;
        if (episode < from || episode > to) return;
        epNo = episode;
        rangeLabel = 'Ep $from-$to pack';
      }
      {
        // Single markers outside a valid range must also agree:
        // "Ep 1-8 pack" label over an ep9 URL is not Ep 5's link.
        // Range spans are blanked first so their own "ep1" start
        // does not reject every other episode in the pack.
        var rest = hay;
        for (final span in rangeSpans.reversed) {
          rest = rest.replaceRange(
              span.$1, span.$2, ' ' * (span.$2 - span.$1));
        }
        for (final m in epRe.allMatches(rest)) {
          final snNo = int.tryParse(m.group(1) ?? '') ?? 0;
          final n =
              int.tryParse(m.group(2) ?? m.group(3) ?? m.group(4) ?? '') ??
                  0;
          if (snNo > 0 && effSeason > 0 && snNo != effSeason) {
            return; // other season's link
          }
          if (n > 0 && n != episode) return; // other episode's link
          if (n > 0 && !sawMarker) epNo = n;
        }
      }
    }
    out.add(StreamOption(
        label: rangeLabel.isNotEmpty
            ? '$label · $rangeLabel'
            : (epNo > 0 ? '$label · Ep $epNo' : label),
        url: u,
        quality: _qualityIn('$label $u'),
        server: server.isEmpty ? s.siteName : server,
        referer: s.pageUrl,
        isDownload: download,
        episode: epNo,
        season: effSeason));
  }

  // Deepto Play manifest mapping (old dpDlGroups): a route_uri and its
  // nearby m3u8 belong together; the episode route decides which
  // manifest is Ep N, a series/film route is the complete title.
  if (s.site == 'deeptoplay') {
    final routeRe = RegExp(r'"route_uri":"([^"]+)"');
    final manifestRe = RegExp(
        r'"(?:url|manifest_url|manifest|stream_url)":"(https?://[^"]*?\.m3u8(?:\?[^"]*)?)"');
    final routes = routeRe.allMatches(text).toList();
    // Embedded JSON also carries related/recommended titles: their
    // route+manifest pairs used to be offered as THIS title's stream.
    // Only this title's own route (exact page path, its episode
    // sub-routes, or — on a search page — a slug matching the title)
    // may contribute a manifest.
    final ownPath = Uri.tryParse(s.pageUrl)?.path ?? '';
    // On a search page the last path segment is 'search' itself: a
    // related title slugged 'search' must not count as this title.
    final ownSlug = ownPath.startsWith('/search') ||
            ownPath.split('/').where((x) => x.isNotEmpty).isEmpty
        ? ''
        : ownPath.split('/').where((x) => x.isNotEmpty).last;
    // "Bokulpur Season 3" routes as /series/bokulpur: season is a
    // card dimension, not part of the route slug.
    final titleSlug = showNorm(s.title)
        .replaceAll(' ', '-')
        .replaceAll(RegExp(r'-(season-\d{1,2}|s\d{1,2})$'), '');
    bool ownRoute(String route) {
      final path = route.split('?').first.split('#').first;
      if (ownPath.isNotEmpty &&
          !ownPath.startsWith('/search') &&
          (path == ownPath ||
              path == '$ownPath/' ||
              // Episode/season sub-routes of this exact page are
              // this title's own: Deepto slugs them with extra
              // suffixes (ananta-bhalobasha-l-episode-1,
              // bokulpur-season-2-eid-special-ep-01), so slug
              // equality alone rejected every episode manifest
              // and Deepto series never played (2026-12-24).
              path.startsWith('$ownPath/'))) {
        return true;
      }
      final slug = path.split('/').where((x) => x.isNotEmpty).isEmpty
          ? ''
          : path.split('/').where((x) => x.isNotEmpty).last;
      // A route that explicitly names another season is that
      // season's stream, however close the slug.
      final routeSeason = RegExp(r'-(?:season-(\d{1,2})|s(\d{1,2}))$')
          .firstMatch(slug.replaceAll(RegExp(r'-episode-\d+$'), ''));
      if (routeSeason != null && effSeason > 0) {
        final rs =
            int.tryParse(routeSeason.group(1) ?? routeSeason.group(2) ?? '') ??
                0;
        if (rs > 0 && rs != effSeason) return false;
      }
      final epSlug = slug
          .replaceAll(RegExp(r'-episode-\d+$'), '')
          .replaceAll(RegExp(r'-(season-\d{1,2}|s\d{1,2})$'), '');
      return epSlug.isNotEmpty &&
          (epSlug == ownSlug || epSlug == titleSlug);
    }

    for (var i = 0; i < routes.length; i++) {
      final route = routes[i].group(1)!;
      if (route.contains('/clips/')) continue;
      if (!ownRoute(route)) continue;
      final end = i + 1 < routes.length
          ? routes[i + 1].start
          : (routes[i].end + 1200 < text.length
              ? routes[i].end + 1200
              : text.length);
      final window = text.substring(routes[i].end, end);
      final mm = manifestRe.firstMatch(window);
      if (mm == null) continue;
      final epM = RegExp(r'-(?:episode|ep)-0*(\d+)/?(?:\?[^\"]*)?$')
          .firstMatch(route);
      // Season guard: Bokulpur Ep 1 exists in every season
      // (season-01-episode-01, s2-ep-01, eid-special-ep-01);
      // without this the first Ep N route on the page played
      // whatever season it belonged to.
      if (effSeason > 0 && route.contains('/episode/')) {
        final rsM = RegExp(r'-(?:season-0*(\d{1,2})|s(\d{1,2}))-')
            .firstMatch(route);
        final rs = rsM == null
            ? 0
            : int.tryParse(rsM.group(1) ?? rsM.group(2) ?? '') ?? 0;
        if (rs > 0 && rs != effSeason) continue;
        if (rs == 0 &&
            (route.contains('eid-special') ||
                route.contains('digital-'))) {
          continue; // specials are not the season's Ep N
        }
      }
      if (s.type != 'movie' && epM != null) {
        final n = int.tryParse(epM.group(1)!) ?? -1;
        if (n != episode) continue;
        add('Deepto Play stream', mm.group(1)!);
      } else if (s.type == 'movie' ||
          !route.contains('/episode/')) {
        add('Deepto Play stream', mm.group(1)!);
      }
    }
    if (out.isNotEmpty) return sortOptions(out);
    // Route/manifest shape was present but no own manifest (VIP /
    // login wall): generic extraction below would offer a related
    // title's m3u8 as this title's stream. Only a page with no
    // route_uri at all falls through to generic extraction.
    if (routes.isNotEmpty) return out;
  }

  // MoviBD (live 2026-12-25): Watch Online is a Drivecloud embed
  // (videoServers/iframe) and every quality card carries its own
  // movibdlink /file/<id> behind BOTH Download and Watch Online
  // anchors. Generic extraction seated the iframe unlabelled and
  // the download anchors quality-less (label is just "Download"),
  // so resolveDownloadOptions spent its cap on two unknown rows
  // and no quality ever reached the player. Seat the embed named,
  // and each download card with the quality/language/episode
  // range its own card proves (last such marker before the
  // anchor; the card header sits right above its buttons).
  // Language is only claimed from that card text (Hindi+English
  // dual / Hindi Dubbed), never guessed.
  if (s.site == 'movibd') {
    for (final m in RegExp(
            r'https?://(?:[a-z0-9-]+\.)*drivecloud\.[a-z]+/embed/[A-Za-z0-9_-]+',
            caseSensitive: false)
        .allMatches(text)) {
      add('Watch Online · Drivecloud', m.group(0)!,
          server: 'Drivecloud');
    }
    const langPatterns = [
      'Hindi+English',
      'Hindi Dubbed',
      'Bengali Dubbed',
      'Bangla Dubbed',
      // Selfie card proves plain "Bangla" (no Dubbed suffix).
      'Bangla',
      'Dual Audio',
      'Multi Audio',
    ];
    for (final m in RegExp(
            r'''<a[^>]+href=["'](https?://(?:[a-z0-9-]+\.)*movibdlink\.[a-z]+/file/[A-Za-z0-9_-]+)["'][^>]*>(.*?)</a>''',
            caseSensitive: false, dotAll: true)
        .allMatches(text)) {
      final label = m
          .group(2)!
          .replaceAll(RegExp(r'<[^>]+>'), ' ')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim()
          .toLowerCase();
      // The Download anchor seats the card; its Watch Online twin
      // is the same file page (dedupe in add() would drop it, but
      // its lookback context is the Download button, not the card).
      if (!label.contains('download')) continue;
      final from = m.start > 900 ? m.start - 900 : 0;
      final ctx = text
          .substring(from, m.start)
          .replaceAll(RegExp(r'<[^>]+>'), ' ')
          .replaceAll(RegExp(r'\s+'), ' ');
      var q = 0;
      for (final qm in RegExp(r'\b(480|720|1080|1440|2160)p\b',
              caseSensitive: false)
          .allMatches(ctx)) {
        q = int.tryParse(qm.group(1)!) ?? q;
      }
      var lang = '';
      var langAt = -1;
      for (final p in langPatterns) {
        final at = ctx.toLowerCase().lastIndexOf(p.toLowerCase());
        if (at > langAt) {
          langAt = at;
          lang = p;
        }
      }
      // Episode range on the card ("E65-68", "Epi 1-04"): label it
      // Ep N-M so add()'s range guard seats only its own episodes.
      var range = '';
      for (final rm in RegExp(r'\b(?:episode|epi|ep|e)\s*(\d{1,4})\s*[-–]\s*(\d{1,4})\b',
              caseSensitive: false)
          .allMatches(ctx)) {
        range = ' Ep ${rm.group(1)}-${rm.group(2)}';
      }
      add(
          '${q > 0 ? '${q}p ' : ''}Download$range · MoviBD'
          '${lang.isNotEmpty ? ' · $lang' : ''}',
          m.group(1)!,
          download: true);
    }
  }

  // Rtally RSC payload mirrors (live trace 2026-12-24): the title
  // page embeds small/medium/large/extraLarge backtick mirror
  // lists (stale domains, rewritten in add()) and *_single comma
  // episode lists for series. A non-single series mirror is the
  // whole-season ZIP batch: labelled pack, never an episode
  // stream. Greyed-out quality spans carry no anchor/RSC entry,
  // so unavailable qualities never appear here.
  if (s.site == 'rtally') {
    // Playback servers live in RSC post fields as bare ids
    // (abyssUrl/filemoonUrl/vidaraUrl/...), never as anchors:
    // generic extraction seated only the download mirrors, so
    // SR 6/X/SR 1/SR 9/SR 12 never reached the player
    // (Dune Part Three phone proof). Field->host/name/audio
    // mapping is the site's own player chunk (2026-12-25).
    // Single-Audio set = SR 5/SR 6 (+ quality MR/XR download
    // players); every other SR/X server is Multi-Audio, labelled
    // so DUB is only claimed where the site proves it.
    const rtServers = <(String, String, String, bool)>[
      ('abyssUrl', 'SR 6', 'https://abyss.rtally.xyz/?v=', false),
      ('xUrl', 'X', 'https://framestream.cv/e/', true),
      ('turboUrl', 'SR 5', 'https://turbonewvid.com/t/', false),
      ('filemoonUrl', 'SR 1', 'https://bysewihe.com/e/', true),
      ('vidhideUrl', 'SR 2', 'https://vidhideplus.com/v/', true),
      ('streamwishUrl', 'SR 3', 'https://hglink.to/e/', true),
      ('lulustreamUrl', 'SR 7', 'https://lulustream.com/e/', true),
      ('vidaraUrl', 'SR 9', 'https://vidara.to/e/', true),
      ('vidmolyUrl', 'SR 10', 'https://vidmoly.org/embed-', true),
      ('streamoriginUrl', 'SR 12', 'https://embedorigin.cc/e/', true),
    ];
    // Related-title blocks can carry the same field earlier in
    // the page: prefer the match whose context names this
    // title (slug words), else first (deep recheck bug 6).
    String? rtField(String key) {
      final List<RegExpMatch> ms =
          RegExp('"$key"\\s*:\\s*"([^"]+)"').allMatches(text).toList();
      if (ms.isEmpty) return null;
      if (ms.length == 1) return ms.first.group(1)?.trim();
      final List<String> words = s.title
          .toLowerCase()
          .split(RegExp(r'[^a-z0-9]+'))
          .where((String w) => w.length > 2)
          .toList();
      RegExpMatch best = ms.first;
      int bestScore = -1;
      for (final RegExpMatch m in ms) {
        final int from = m.start > 3000 ? m.start - 3000 : 0;
        final String ctx = text.substring(from, m.start).toLowerCase();
        int score = 0;
        for (final String w in words) {
          if (ctx.contains(w)) score++;
        }
        if (score > bestScore) {
          bestScore = score;
          best = m;
        }
      }
      return best.group(1)?.trim();
    }
    for (final (field, name, base, multi) in rtServers) {
      var id = rtField(field) ?? '';
      if (s.type != 'movie') {
        // Series: <field>MultiUrl comma list, index = episode-1;
        // the bare field is the movie/first-episode id only.
        final multiKey = field.replaceAll('Url', 'MultiUrl');
        final list = (rtField(multiKey) ?? '')
            .split(',')
            .map((e) => e.trim())
            .toList();
        // Short/empty MultiUrl: bare field is episode 1's id,
        // never discard it for ep 1 (deep recheck bug 6).
        id = episode >= 1 && episode <= list.length &&
                list[episode - 1].isNotEmpty
            ? list[episode - 1]
            : (episode == 1 ? id : '');
      }
      if (id.isEmpty || id == 'null') continue;
      final url = id.startsWith('http')
          ? id
          : '$base${id.replaceFirst(RegExp(r'^e/'), '')}'
              '${field == 'vidmolyUrl' ? '.html' : ''}';
      // Multi-Audio only with per-title proof on the page
      // (dual/multi-audio wording or 2+ named languages);
      // the server family alone does not prove this title
      // carries multiple audio (deep recheck bug 9).
      final bool multiProof = multi &&
          RegExp(r'dual[\s-]?audio|multi[\s-]?audio|hindi\s*\+\s*english|english\s*\+\s*hindi',
                  caseSensitive: false)
              .hasMatch(text);
      add('$name${multiProof ? ' Multi-Audio' : multi ? '' : ' Single-Audio'} · Rtally',
          url,
          server: name);
    }
    const rscQuality = {
      'small': 480,
      'medium': 720,
      'large': 1080,
      'extraLarge': 2160,
    };
    rscQuality.forEach((field, q) {
      for (final single in const [false, true]) {
        final key = single ? '${field}_single' : field;
        final m = RegExp('"$key"\s*:\s*"([^"]+)"').firstMatch(text);
        if (m == null) continue;
        final raw = m.group(1)!;
        if (single) {
          if (s.type == 'movie') continue;
          final eps = raw.split(',');
          if (episode < 1 || episode > eps.length) continue;
          for (final mirror in eps[episode - 1].split('`')) {
            final u = mirror.trim();
            if (u.startsWith('http')) {
              add('${q}p Download · Rtally', u, download: true);
            }
          }
        } else {
          final pack = s.type != 'movie';
          for (final mirror in raw.split('`')) {
            final u = mirror.trim();
            if (u.startsWith('http')) {
              add('${q}p${pack ? ' pack' : ''} Download · Rtally', u,
                  download: true);
            }
          }
        }
      }
    });
  }
  for (final m in RegExp(
          r'''(?:https?:)?//[^\s"'<>\\]+\.(?:m3u8|mp4|mkv|webm|mpd)(?:\?[^\s"'<>\\]*)?''',
          caseSensitive: false)
      .allMatches(text)) {
    add('${s.siteName} stream', m.group(0)!);
  }
  for (final m in RegExp(
          r'''<iframe[^>]+(?:src|data-src|data-lazy-src)=["']([^"']+)["']''',
          caseSensitive: false)
      .allMatches(text)) {
    add('${s.siteName} server', m.group(1)!);
  }
  for (final m in RegExp(
          r'''https?://[^\s"'<>\\]+/(?:e|v|embed|watch)/[A-Za-z0-9._~%/-]+''',
          caseSensitive: false)
      .allMatches(text)) {
    add('${s.siteName} server', m.group(0)!);
  }
  // Extension-less direct files named in the page (MLBD FSL CDN,
  // pixeldrain api): playable streams, not download packs.
  for (final m in RegExp(
          r'''https?://(?:cdn\.fnckcdn\.com/d/[A-Za-z0-9_.\-]+|fsl-cdn\.movielinkbdcdn\d*\.workers\.dev/[^\s"'<>]+|pixeldrain\.[a-z]+/api/file/[A-Za-z0-9_-]+)''',
          caseSensitive: false)
      .allMatches(text)) {
    add('${s.siteName} stream', m.group(0)!);
  }
  // Anchors: download-section links (MoviBD rule: no Watch Online ->
  // these; Cinedoze/Ullu/KatDrama quality links live behind /links/
  // anchors whose label is often just "1080p"), MovieLinkBD encoded
  // data-dl /file/ links + FSL buttons, and Watch/Server buttons
  // pointing at an embed/host page (landing-resolved later). A
  // download-host anchor stays a download row for Downloads, and
  // resolveDownloadOptions additionally extracts its direct file
  // as a stream (hubcloud/FSL/etc.), so Play Now plays it.
  final dlHostRe = RegExp(
      r'download|hubcloud|vcloud|xcloud|vegacloud|vegadrive|hubdrive|fastdl|filebee|gdtot|vikingfile|gdflix|gdxfiles|filepress|kdlinks|savelinks|gamerxyt|multicloudlinks|multi2download|dlinstant|drive\.google|mega\.nz|mediafire|pixeldrain|gofile|1fichier|rapidgator|nitroflare|uploady|usersdrive|indishare|/links/',
      caseSensitive: false);
  final watchLabelRe = RegExp(
      r'watch\s*(online|now)|play\s*now|stream\s*now|server\s*\d',
      caseSensitive: false);
  for (final m in RegExp(r'<a([^>]*)>(.*?)</a>',
          caseSensitive: false, dotAll: true)
      .allMatches(text)) {
    final attrs = m.group(1)!;
    final href = _attrOf(attrs, 'href');
    final label = m
        .group(2)!
        .replaceAll(RegExp(r'<[^>]+>'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    // MLBD download-card episode guard: the episode lives
    // in the card container (data-episode-number /
    // data-range-start/end or the Episode N heading), not in
    // the anchor label/URL, so every episode's cards + the
    // season pack passed for any episode and the download
    // race could seat Ep1/pack for Ep2. Read the nearest
    // marker before the anchor; wrong-episode cards drop,
    // pack cards are labelled pack (excluded from stream
    // racing), unmarked cards keep the old behaviour.
    var mlbdEpLabel = '';
    var mlbdDrop = false;
    if (s.site == 'movielinkbd' && s.type != 'movie') {
      int? cardEp;
      (int, int)? cardRange;
      final epAttr = int.tryParse(_attrOf(attrs, 'data-episode-number'));
      final rangeStart =
          int.tryParse(_attrOf(attrs, 'data-range-start'));
      final rangeEnd = int.tryParse(_attrOf(attrs, 'data-range-end'));
      if (epAttr != null && epAttr > 0) cardEp = epAttr;
      if (rangeStart != null &&
          rangeEnd != null &&
          rangeEnd >= rangeStart) {
        cardRange = (rangeStart, rangeEnd);
      }
      if (cardEp == null && cardRange == null) {
        final from = m.start > 900 ? m.start - 900 : 0;
        final ctx = text.substring(from, m.start);
        var bestAt = -1;
        for (final cm in RegExp(
                r'data-episode-number=["' "'" r'](\d+)["' "'" r']')
            .allMatches(ctx)) {
          if (cm.start >= bestAt) {
            bestAt = cm.start;
            cardEp = int.tryParse(cm.group(1)!);
            cardRange = null;
          }
        }
        for (final cm in RegExp(
                r'data-range-start=["' "'" r'](\d+)["' "'" r'][^>]{0,120}?data-range-end=["' "'" r'](\d+)["' "'" r']')
            .allMatches(ctx)) {
          if (cm.start >= bestAt) {
            bestAt = cm.start;
            cardRange = (
              int.tryParse(cm.group(1)!) ?? 0,
              int.tryParse(cm.group(2)!) ?? 0
            );
            cardEp = null;
          }
        }
        if (bestAt < 0) {
          final plain = ctx
              .replaceAll(RegExp(r'<[^>]+>'), ' ')
              .replaceAll(RegExp(r'\s+'), ' ');
          for (final hm in RegExp(
                  r'(?:S\d{1,2}\s*[•·-]\s*)?Episode\s*(\d{1,4})\b',
                  caseSensitive: false)
              .allMatches(plain)) {
            cardEp = int.tryParse(hm.group(1)!);
          }
        }
      }
      if (cardRange != null && cardRange.$2 > cardRange.$1) {
        mlbdEpLabel = ' Ep ${cardRange.$1}-${cardRange.$2} pack';
        if (episode < cardRange.$1 || episode > cardRange.$2) {
          mlbdDrop = true;
        }
      } else if (cardEp != null && cardEp > 0) {
        mlbdEpLabel = ' Ep $cardEp';
        if (cardEp != episode) mlbdDrop = true;
      }
    }
    // MovieLinkBD encoded download anchor: decode to /file/<id>.
    final dataDl = _attrOf(attrs, 'data-dl');
    if (dataDl.isNotEmpty && s.site == 'movielinkbd') {
      if (mlbdDrop) continue;
      final file =
          mlDec(dataDl, _attrOf(attrs, 'data-ds'), _attrOf(attrs, 'data-dr'));
      if (file.startsWith('/file/')) {
        final q = _qualityIn(label);
        add(
            '${label.isNotEmpty ? label : '${q > 0 ? '${q}p ' : ''}Download · ${s.siteName}'}$mlbdEpLabel',
            '${s.origin}$file',
            download: true);
        continue;
      }
    }
    if (href.isEmpty || href.startsWith('#')) continue;
    final dataHost = _attrOf(attrs, 'data-host').toLowerCase();
    final dataBtn = _attrOf(attrs, 'data-btn').toLowerCase();
    final hay = '$href $label'.toLowerCase();
    // MLBD FSL button: href is the direct CDN file (stream it) or
    // another /file/ hop (download row the resolver follows).
    if (dataHost == 'fsl' || dataBtn.contains('fsl')) {
      final q = _qualityIn(label);
      // Direct CDN file streams now; any other FSL href (/file/
      // hop, hubcloud page) is a download row whose host chain
      // resolveDownloadOptions follows to the file.
      final absHref = href.startsWith('/') ? '${s.origin}$href' : href;
      add('${q > 0 ? '${q}p ' : ''}${s.siteName} FSL', href,
          download: !isDirectStreamUrl(absHref));
      continue;
    }
    // MLBD /file/<id> anchor (plain-href form of the encoded one).
    final filePath = RegExp(
            r'^(?:(?:https?:)?//[^/]*movielinkbd\.(?:cx|de|com|one|tv|work|shop))?(/file/[A-Za-z0-9_-]+(?:/[A-Za-z0-9_-]+)*)',
            caseSensitive: false)
        .firstMatch(href);
    if (filePath != null && s.site == 'movielinkbd') {
      if (mlbdDrop) continue;
      final q = _qualityIn(label);
      add(
          '${label.isNotEmpty && _qualityIn(label) > 0 ? label : '${q > 0 ? '${q}p ' : ''}Download · ${s.siteName}'}$mlbdEpLabel',
          '${s.origin}${filePath.group(1)}',
          download: true);
      continue;
    }
    if (dlHostRe.hasMatch(hay)) {
      final q = _qualityIn(hay);
      add('${q > 0 ? '${q}p ' : ''}Download · ${s.siteName}', href,
          download: true);
      continue;
    }
    // Watch Online / Server N button to an embed or host page:
    // a real server row (landing resolution extracts its file).
    // Same-site navigation labelled "watch" is not a server.
    if (watchLabelRe.hasMatch(label)) {
      final abs = href.startsWith('//')
          ? 'https:$href'
          : href.startsWith('/')
              ? '${s.origin}$href'
              : href;
      final host = Uri.tryParse(abs)?.host ?? '';
      final ownHost = Uri.tryParse(s.origin)?.host ?? '';
      final path = Uri.tryParse(abs)?.path ?? '';
      if (abs.startsWith('http') &&
          (host != ownHost ||
              RegExp(r'^/(p|e|embed|player|watch)/').hasMatch(path))) {
        add(label, abs);
      }
    }
  }
  return sortOptions(out);
}

/// Episode total discoverable from a fetched page: Deepto
/// total_episodes, else the highest Ep N named in links (Ullu/
/// Cinedoze/KatDrama pages where the catalogue has no episode count,
/// so no selector existed and only Ep 1 links could ever show).
int discoveredEpisodeTotal(String html, ShowSource s, {int season = 0}) {
  final effSeason = season > 0 ? season : s.season;
  if (s.type == 'movie') return 0;
  // Anime title pages embed the all-season episode total
  // (64/36) and related arcs; the catalogue per-season spec
  // is authoritative (episodeCount), a page total only
  // re-inflated the selector past the season's real count.
  if (animeSites.contains(s.site)) return 0;
  var text = html.replaceAll(r'\/', '/').replaceAll(r'\"', '"');
  // MLBD title pages end with an 'Also Download' related rail:
  // its cards carry other titles' episode ranges (Naruto
  // 'Ep 394-404' on the Evil Hunter movie page built an
  // Episodes (394) selector, phone 2026-12-26). Only the
  // title's own page above the rail may declare episodes;
  // own series pages keep their Ep links there (verified on
  // saved MLBD series/movie pages: rail cut leaves epmax 7/0).
  if (s.site == 'movielinkbd') {
    final rail = text.indexOf('Also Download');
    if (rail > 0) text = text.substring(0, rail);
  }
  // Deepto: only THIS title's own total. The page embeds related
  // titles and every season: largest-total wins gave Bokulpur
  // Season 3 a 1148-episode selector (series total; season is 82).
  if (s.site == 'deeptoplay') {
    final ownPath = Uri.tryParse(s.pageUrl)?.path ?? '';
    if (ownPath.isNotEmpty && !ownPath.startsWith('/search')) {
      if (effSeason > 0) {
        final seasonRe = RegExp(r'"total_episodes":\s*(\d{1,4}),"route_uri":"' +
            RegExp.escape(ownPath) +
            r'/season/season-0?' +
            '$effSeason' +
            r'"');
        final sm = seasonRe.firstMatch(text);
        if (sm != null) return int.tryParse(sm.group(1)!) ?? 0;
      }
      final ownRe = RegExp(r'"route_uri":"' +
          RegExp.escape(ownPath) +
          r'"[^}]{0,300}?"total_episodes":\s*(\d{1,4})');
      final om = ownRe.firstMatch(text);
      if (om != null) return int.tryParse(om.group(1)!) ?? 0;
    }
    var ownBest = 0;
    for (final m in RegExp(r'/episode/[^"\s<>]*?-(?:episode|ep)-0*(\d+)')
        .allMatches(text)) {
      final n = int.tryParse(m.group(1)!) ?? 0;
      if (n > ownBest && n <= 2000) ownBest = n;
    }
    return ownBest;
  }
  // Embedded JSON carries related titles too: the first
  // total_episodes may be a neighbour's smaller count, truncating
  // this title's selector. The largest plausible total wins; an
  // episode the page has no link for still resolves honestly.
  var declared = 0;
  for (final total in RegExp(
          r'"(?:total_episodes|totalEpisodes|episode_count)":\s*"?(\d{1,4})"?')
      .allMatches(text)) {
    final n = int.tryParse(total.group(1)!) ?? 0;
    if (n > declared && n <= 2000) declared = n;
  }
  if (declared > 0) return declared;
  var best = 0;
  // A quality number is not an episode count ("ep-720" file names
  // built a 720-episode selector on a short series).
  const qualities = {240, 360, 480, 720, 1080, 1440, 2160};
  for (final m in RegExp(
          r'(?:s(\d{1,2})e(\d{1,4})|ep(?:isode)?[\s._-]?(\d{1,4})|-episode-(\d{1,4}))\b',
          caseSensitive: false)
      .allMatches(text)) {
    // Another season's SxxExx markers must not inflate this
    // season's selector (related-season links on the same page).
    final snNo = int.tryParse(m.group(1) ?? '') ?? 0;
    if (snNo > 0 && effSeason > 0 && snNo != effSeason) continue;
    final n =
        int.tryParse(m.group(2) ?? m.group(3) ?? m.group(4) ?? '') ?? 0;
    if (n > best && n <= 2000 && !qualities.contains(n)) best = n;
  }
  return best;
}


/// ------------------------------------------------------------------
/// Download-pack / download-host -> direct playable file.
///
/// Old build-91 never left a MovieLinkBD title on "download pack":
/// mlResolve followed /file/<id> (racing MLBD mirrors) to the FSL
/// button and streamed cdn.fnckcdn.com/d/<id>; hubResolve followed
/// hubcloud -> gamerxyt "generate direct" -> FSL/10Gbps/pixeldrain
/// server buttons to the actual file. Flutter only listed the pack
/// anchor as a download row, so Play Now had nothing to play
/// (Tamilselvanum screenshot). This is that port, bounded: depth 3,
/// parallel mirror/server races, per-chain timeout in the caller,
/// archive (.zip/.rar/.7z) never streamed, positive-only cache.
/// ------------------------------------------------------------------

final Map<String, (DateTime, _DlHit)> _dlResolveCache = {};

final RegExp _archiveRe =
    RegExp(r'\.(zip|rar|7z|apk|iso)([?#]|$)', caseSensitive: false);

final RegExp _dlHostUrlRe = RegExp(
    r'(hubcloud|vcloud|xcloud|vegacloud|vegadrive|hubdrive|fastdl|filebee|'
    r'gdtot|gdflix|gdxfiles|filepress|kdlinks|savelinks|gamerxyt|'
    r'multicloudlinks|multi2download|dlinstant|pixeldrain|gofile|'
    r'mediafire|movibdlink|reqinstant|gdlink|messycloud|vikingfile)\.',
    caseSensitive: false);

/// One resolved download file: [quality] from the actual filename
/// when known (Rtally quality labels lie: 1080p button = 720p
/// file), [verified] only from the Range verify gate below.
typedef _DlHit = ({String url, int quality, bool verified});

/// Verify gate for a download-host file (Range bytes=0-1023,
/// Android UA + referer chain): 2 = media-proven (206/200 +
/// EBML/ftyp/#EXTM3U/video type), 0 = proven not-the-file
/// (404/410, HTML/JS shell, ZIP/PK), 1 = unknown/gated (403,
/// timeout — demoted behind verified, shown yellow, never green
/// from a failed fetch; Cloudflare hosts vcloud/xcloud/gdflix/
/// filepress land here from a plain fetch and may still play via
/// the WebView-cookie player).
Future<int> _verifyDirectFile(String url, String referer) async {
  if (isAdStreamUrl(url) || _archiveRe.hasMatch(url)) return 0;
  // Delegate to the verified probe: green needs playlist +
  // segment (HLS) or media magic (file), never a bare
  // #EXTM3U head. Quota/deleted words are proven-dead red
  // there (KatDrama Drive-quota 403 seated yellow before).
  return probeStreamUrl(url,
      referer: referer, deadline: const Duration(seconds: 6));
}

/// Signed/expiring file URLs are never cached or stored: the next
/// play must re-resolve a fresh token.
bool _signedUrl(String url) =>
    RegExp(r'[?&](token|exp|expiry|expires|signature|sig|eid)=',
            caseSensitive: false)
        .hasMatch(url);

/// Direct playable form of a download URL, or null: media/FSL-CDN/
/// pixeldrain-api files stream as-is; pixeldrain /u/<id> maps to
/// its api/file form (old dlFinalUrl).
String? _dlDirectUrl(String url) {
  final u = url.trim();
  if (_archiveRe.hasMatch(u)) return null;
  final pixel =
      RegExp(r'pixeldrain\.[a-z]+/(?:u|api/file)/([A-Za-z0-9_-]+)',
              caseSensitive: false)
          .firstMatch(u);
  if (pixel != null) {
    return 'https://pixeldrain.com/api/file/${pixel.group(1)}';
  }
  if (isAdStreamUrl(u)) return null;
  return isDirectStreamUrl(u) ? u : null;
}

typedef _Anchor = ({String href, String label, String attrs});

List<_Anchor> _anchorsIn(String html, String baseUrl) {
  final out = <_Anchor>[];
  // MultiCloud/HubCloud buttons ship as JS-escaped anchors inside
  // a script string (href=\'...\' Turbo Download): unescape or
  // the real file button is invisible to the anchor scan.
  final text = html
      .replaceAll(r'\/', '/')
      .replaceAll(r"\'", "'")
      .replaceAll(r'\"', '"')
      .replaceAll('&amp;', '&');
  for (final m in RegExp(r'<a([^>]*)>(.*?)</a>',
          caseSensitive: false, dotAll: true)
      .allMatches(text)) {
    final attrs = m.group(1)!;
    var href = _attrOf(attrs, 'href');
    // MLBD encoded anchor inside a host/file page too.
    final dataDl = _attrOf(attrs, 'data-dl');
    if (dataDl.isNotEmpty) {
      final file =
          mlDec(dataDl, _attrOf(attrs, 'data-ds'), _attrOf(attrs, 'data-dr'));
      if (file.startsWith('/file/')) href = file;
    }
    if (href.isEmpty || href.startsWith('#')) continue;
    if (href.startsWith('//')) href = 'https:$href';
    if (!href.startsWith('http')) {
      final base = Uri.tryParse(baseUrl);
      if (base == null) continue;
      href = base.resolve(href).toString();
    }
    if (!href.startsWith('http')) continue;
    final label = m
        .group(2)!
        .replaceAll(RegExp(r'<[^>]+>'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    out.add((href: href, label: label, attrs: attrs));
    if (out.length >= 120) break;
  }
  return out;
}

/// MoviBD download host (movibdlink, live 2026-12-25): the file
/// page's server buttons are JS POSTs, not anchors — generic
/// anchor following found no file at all. Replay the page's own
/// public flow: POST /generate_token.php {unique_id} ->
/// {token, fingerprint}, then POST /plugins/worker.php
/// (Instant Download) -> {url} direct file (Range-proven mkv).
/// Fallback /plugins/drivecloud_top_link.php -> Drivecloud file
/// page -> the same r2.php stream call as Watch Online. Every
/// candidate passes the verify gate; signed worker URLs are
/// never cached (caller cache check below is bypassed here).
Future<_DlHit?> _movibdLinkHit(String url, String referer) async {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      !RegExp(r'(^|\.)movibdlink\.[a-z]+$')
          .hasMatch(uri.host.toLowerCase())) {
    return null;
  }
  var uniqueId = uri.queryParameters['id'] ?? '';
  if (uniqueId.isEmpty) {
    final seg = uri.pathSegments.where((e) => e.isNotEmpty).toList();
    if (seg.length >= 2 && seg.first == 'file') uniqueId = seg[1];
  }
  if (uniqueId.isEmpty) return null;
  final tokenText = await _postMultipart(
      '${uri.origin}/generate_token.php', {'unique_id': uniqueId}, url);
  if (tokenText == null) return null;
  dynamic tokenData;
  try {
    tokenData = jsonDecode(tokenText);
  } catch (_) {
    return null;
  }
  if (tokenData is! Map || tokenData['success'] != true) return null;
  final fields = {
    'unique_id': uniqueId,
    'token': '${tokenData['token'] ?? ''}',
    'fingerprint': '${tokenData['fingerprint'] ?? ''}',
  };
  Future<_DlHit?> gate(String candidate, String ref) async {
    if (candidate.isEmpty ||
        isAdStreamUrl(candidate) ||
        _archiveRe.hasMatch(candidate)) {
      return null;
    }
    // Live 2026-12-26: token+worker POSTs each take ~3.3s and
    // the Range verify another ~4s; the full chain outran the
    // download leg cap, the 1080p card was discarded, and the
    // low Watch Online file played (phone FAIL). Bound verify
    // to 1s: a fast proven-dead still drops, slow proof seats
    // yellow (player probe/auto-next still guards playback).
    // Selfie (2026) phone 2026-12-26: only 480+1080 cards, the
    // single 1080 chain (token+worker ~6.6s + 2s verify) outran
    // the leg budget after a slow page fetch and MoviBD vanished
    // from Source entirely.
    final v = await _verifyDirectFile(candidate, ref)
        .timeout(const Duration(seconds: 1), onTimeout: () => 1);
    if (v == 0) return null;
    return (
      url: candidate,
      quality: _qualityIn(candidate),
      verified: v == 2
    );
  }

  String urlOf(String? text) {
    if (text == null) return '';
    try {
      final d = jsonDecode(text);
      final u = d is String
          ? d
          : d is Map
              ? '${d['url'] ?? d['download_url'] ?? ''}'
              : '';
      return u.replaceAll(r'\/', '/').trim();
    } catch (_) {
      return '';
    }
  }

  // Worker and Drivecloud-top POSTs race in parallel: serial
  // worker-then-fallback meant a dead/slow worker answer ate
  // the whole chain cap before the fallback even started
  // (MoviBD phone FAIL 2026-12-26). Worker still wins when it
  // proves a file; the fallback is already in flight.
  final workerFuture =
      _postMultipart('${uri.origin}/plugins/worker.php', fields, url);
  final dcFuture = _postMultipart(
      '${uri.origin}/plugins/drivecloud_top_link.php', fields, url);
  final worker = urlOf(await workerFuture);
  if (worker.startsWith('http')) {
    final hit = await gate(worker, url);
    if (hit != null) return hit;
  }
  final dcPage = urlOf(await dcFuture);
  if (dcPage.startsWith('http') &&
      RegExp(r'(^|\.)drivecloud\.[a-z]+$')
          .hasMatch(Uri.tryParse(dcPage)?.host.toLowerCase() ?? '')) {
    final page = await _fetchEmbedPage(dcPage, url);
    if (page.html.isNotEmpty) {
      final stream = await _drivecloudApiStream(dcPage, page.html, url);
      if (stream != null) return gate(stream, dcPage);
    }
  }
  return null;
}

/// Follow one download-pack/host URL to its direct playable file.
/// MLBD /file/ pages race the known mirrors (page origin, catalogue
/// origin, f8vqrr.movielinkbd.de — old mlResolve0) and take the
/// first page carrying an FSL button / CDN file; hubcloud-style
/// pages follow gamerxyt/FSL/10Gbps/pixeldrain/direct buttons and
/// known download-host mirrors, depth-bounded and loop-guarded.
/// Rtally (live trace 2026-12-24): download page Mirror anchors ->
/// MultiCloud Turbo (R2) direct file first, HubCloud -> gamerxyt
/// server list next, Cloudflare hosts (vcloud/xcloud/gdflix/
/// filepress) demoted unverified, Instant/pixeldra/TBOX/MGT/
/// PixelServer demoted, vikingfile/gdtot dead. Every candidate
/// file passes the Range verify gate; proven-bad never returns,
/// verified beats unknown whatever the label claimed.
/// KatDrama kdlinks quality archive (old katResolve0, Study Group
/// phone proof 2026-12-15): the archive page lists EVERY episode's
/// file links grouped per episode (HubCloud first in each group).
/// Generic anchor racing picked the first groups whatever episode
/// was asked, so Ep 5 played Ep 1's file. Pick only the wanted
/// episode's group: episode number from the archive text before
/// each file link, else group order. Wanted episode absent = null,
/// never clamp to another episode.
Future<_DlHit?> _katArchiveHit(String url, String referer, int episode,
    int depth, Set<String> visited) async {
  final out = await fetchTextDetailed(url, referer: referer, attempts: 1)
      .timeout(const Duration(seconds: 11),
          onTimeout: () => const FetchOutcome(null, 'timeout', 0));
  if (!out.ok) return null;
  final html = out.text!;
  final labelEp = <String, int>{};
  var lastEp = 0;
  for (final m in RegExp(
          r'''<a[^>]+href=["']([^"']+)["'][^>]*>.*?</a>|(?:episode|ep)\.?\s*0*(\d{1,4})\b''',
          caseSensitive: false, dotAll: true)
      .allMatches(html)) {
    final epMark = m.group(2);
    if (epMark != null) {
      lastEp = int.tryParse(epMark) ?? lastEp;
    } else if (m.group(1) != null && lastEp > 0) {
      var href = m.group(1)!.replaceAll('&amp;', '&');
      if (href.startsWith('//')) href = 'https:$href';
      if (!href.startsWith('http')) {
        final base = Uri.tryParse(url);
        if (base != null) href = base.resolve(href).toString();
      }
      labelEp.putIfAbsent(href, () => lastEp);
    }
  }
  final files = _anchorsIn(html, url).where((a) {
    final host = Uri.tryParse(a.href)?.host.toLowerCase() ?? '';
    final path = Uri.tryParse(a.href)?.path ?? '';
    return RegExp(r'hubcloud|gdflix|gdxfiles|gdtot|filepress|vcloud|fastdl|hubdrive')
            .hasMatch(host) &&
        !RegExp(r'/packs?/', caseSensitive: false).hasMatch(path) &&
        !RegExp(r'\b(zip|pack|batch|complete)\b', caseSensitive: false)
            .hasMatch(a.label);
  }).toList();
  if (files.isEmpty) return null;
  final groups = <List<_Anchor>>[];
  for (final a in files) {
    final host = Uri.tryParse(a.href)?.host.toLowerCase() ?? '';
    if (host.contains('hubcloud') || groups.isEmpty) {
      groups.add([]);
    }
    groups.last.add(a);
  }
  int groupEp(List<_Anchor> g) {
    for (final a in g) {
      final e = labelEp[a.href] ?? 0;
      if (e > 0) return e;
    }
    return 0;
  }

  final want = episode < 1 ? 1 : episode;
  List<_Anchor>? group;
  if (groups.any((g) => groupEp(g) > 0)) {
    for (final g in groups) {
      if (groupEp(g) == want) group = g;
    }
  } else if (want >= 1 && want <= groups.length) {
    group = groups[want - 1];
  }
  if (group == null) return null;
  // HubCloud first (its gamerxyt FSL chain is the proven route);
  // other hosts in the group only if HubCloud is absent/dead.
  final ordered = [
    ...group.where(
        (a) => (Uri.tryParse(a.href)?.host ?? '').contains('hubcloud')),
    ...group.where(
        (a) => !(Uri.tryParse(a.href)?.host ?? '').contains('hubcloud')),
  ];
  for (final a in ordered.take(3)) {
    final hit = await _resolveDownloadUrl(a.href, url,
        depth: depth + 1, seen: {...visited}, episode: episode);
    if (hit != null) return hit;
  }
  return null;
}

/// Download-host Cloudflare wall (GDFlix, live 2026-12-27:
/// every KatDrama quality chain ends at gdflix, plain fetch
/// gets "Just a moment" and the site read failed/red). One
/// hidden-browser render at a time (native cap is shared with
/// embed/HDPlay renders); a host whose render still walls is
/// cooled down 10 min so the other qualities fail fast and
/// auto-next advances instead of queueing four renders.
final Map<String, DateTime> _dlWallUntil = {};
Future<void> _dlHiddenTurn = Future<void>.value();

Future<String?> _hiddenDownloadPage(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  final until = _dlWallUntil[host];
  if (until != null && DateTime.now().isBefore(until)) {
    return Future<String?>.value(null);
  }
  final mine = Completer<String?>();
  _dlHiddenTurn = _dlHiddenTurn.then((_) async {
    try {
      final again = _dlWallUntil[host];
      if (again != null && DateTime.now().isBefore(again)) {
        mine.complete(null);
        return;
      }
      final html = await nativeHiddenPage(url,
              waitFor: 'ownload', timeoutSec: 10)
          .timeout(const Duration(seconds: 14),
              onTimeout: () => null)
          .catchError((Object _) => null);
      if (html == null ||
          html.isEmpty ||
          _challengeRe.hasMatch(
              html.length > 65536 ? html.substring(0, 65536) : html)) {
        _dlWallUntil[host] =
            DateTime.now().add(const Duration(minutes: 10));
        mine.complete(null);
        return;
      }
      mine.complete(html);
    } catch (_) {
      if (!mine.isCompleted) mine.complete(null);
    }
  });
  return mine.future;
}

Future<_DlHit?> _resolveDownloadUrl(String rawUrl, String referer,
    {int depth = 0, Set<String>? seen, int episode = 0}) async {
  var url = rtallyMirrorRewrite(rawUrl.trim());
  if (isAdStreamUrl(url) || _archiveRe.hasMatch(url)) return null;
  // Rtally series interstitial: /download/{q}/redirect?link={mirror}
  // &episode=n — parse link=, skip the interstitial; a link for a
  // different episode is not this episode's file.
  final uri0 = Uri.tryParse(url);
  final linkParam = uri0?.queryParameters['link'];
  if (uri0 != null &&
      uri0.path.contains('/download/') &&
      linkParam != null &&
      linkParam.startsWith('http')) {
    final epParam = int.tryParse(uri0.queryParameters['episode'] ?? '') ?? 0;
    if (episode > 0 && epParam > 0 && epParam != episode) return null;
    url = rtallyMirrorRewrite(linkParam);
  }
  final direct = _dlDirectUrl(url);
  if (direct != null) {
    final v = await _verifyDirectFile(direct, referer);
    if (v == 0) return null;
    return (url: direct, quality: _qualityIn(direct), verified: v == 2);
  }
  if (depth > 3) return null;
  final visited = seen ?? <String>{};
  if (!visited.add(url) || visited.length > 12) return null;
  // KatDrama kdlinks archive: episode-group pick, never generic
  // first-anchor racing (wrong episode's file).
  if ((Uri.tryParse(url)?.host.toLowerCase() ?? '').contains('kdlinks')) {
    return _katArchiveHit(url, referer, episode, depth, visited);
  }
  // MoviBD-link JS-button host: token + plugin POST flow, never
  // the anchor scan (its buttons are onclick, not anchors).
  if (RegExp(r'(^|\.)movibdlink\.[a-z]+$')
      .hasMatch(Uri.tryParse(url)?.host.toLowerCase() ?? '')) {
    return _movibdLinkHit(url, referer);
  }
  final hit = _dlResolveCache[url];
  if (hit != null &&
      DateTime.now().difference(hit.$1) < const Duration(minutes: 10)) {
    return hit.$2;
  }

  Future<_DlHit?> fromHtml(String html, String pageUrl) async {
    final title =
        RegExp(r'<title>([^<]*)</title>', caseSensitive: false)
                .firstMatch(html)
                ?.group(1) ??
            '';
    if (RegExp(r'\.(zip|rar|7z)\b', caseSensitive: false).hasMatch(title)) {
      return null; // archive pack, never a stream
    }
    // Filename quality on the host page (MultiCloud title attr /
    // file name) relabels a lying quality button.
    final fileQ = _qualityIn(
        RegExp(r'[^"<>\s]+\.(?:mkv|mp4|webm)\b', caseSensitive: false)
                .firstMatch(html)
                ?.group(0) ??
            '');
    Future<_DlHit?> gate(String candidate) async {
      final v = await _verifyDirectFile(candidate, pageUrl);
      if (v == 0) return null;
      final q = _qualityIn(candidate);
      return (
        url: candidate,
        quality: q > 0 ? q : fileQ,
        verified: v == 2
      );
    }

    final inPage = extractDirectStream(html, pageUrl);
    if (inPage != null && _dlDirectUrl(inPage) != null) {
      final g = await gate(inPage);
      if (g != null && g.verified) return g;
      if (g != null) {
        // Unverified in-page file: keep as fallback, anchors may
        // still hold a verified Turbo/FSL file.
        final rest = await _dlAnchors(html, pageUrl, depth, visited, episode);
        return rest ?? g;
      }
    }
    // Bare FSL-CDN / pixeldrain-api URLs in the page text.
    final bare = RegExp(
            r"https?://(?:cdn\.fnckcdn\.com/d/[A-Za-z0-9_.\-]+|fsl-cdn\.movielinkbdcdn\d*\.workers\.dev/[^\s<>]+|pixeldrain\.[a-z]+/api/file/[A-Za-z0-9_-]+)",
            caseSensitive: false)
        .firstMatch(html.replaceAll(r'\/', '/'));
    if (bare != null) {
      final bareUrl =
          bare.group(0)!.replaceAll('"', '').replaceAll("'", '');
      if (!isAdStreamUrl(bareUrl)) {
        final g = await gate(bareUrl);
        if (g != null) return g;
      }
    }
    final anchorsHit =
        await _dlAnchors(html, pageUrl, depth, visited, episode);
    if (anchorsHit != null && anchorsHit.quality == 0 && fileQ > 0) {
      return (
        url: anchorsHit.url,
        quality: fileQ,
        verified: anchorsHit.verified
      );
    }
    return anchorsHit;
  }

  _DlHit? result;
  final uri = Uri.tryParse(url);
  final isMlbdFile = uri != null &&
      uri.path.startsWith('/file/') &&
      RegExp(r'(^|\.)movielinkbd\.(cx|de|com|one|tv|work|shop)$')
          .hasMatch(uri.host.toLowerCase());
  if (isMlbdFile) {
    // Race mirrors: one MLBD host being blocked/slow must not kill
    // a title the other mirror serves (old mlResolve0 + mlSearch).
    final origins = <String>{
      uri.origin,
      showSites['movielinkbd']!.origin,
      'https://f8vqrr.movielinkbd.de',
    };
    // MLBD quality fix (phone 480p, 2026-12-26): racing all
    // three mirrors for EACH quality (1080+720 batch = 6 file
    // pages, then 6 FSL hops + verifies) collapsed the phone
    // VPN; the high chains timed out and only 480p seated.
    // The page's own origin first, mirrors only on failure.
    Future<_DlHit?> tryOrigin(String origin) async {
      final pageUrl = '$origin${uri.path}';
      final out = await fetchTextDetailed(pageUrl,
              referer: referer, attempts: 1)
          .timeout(const Duration(seconds: 8),
              onTimeout: () => const FetchOutcome(null, 'timeout', 0));
      if (!out.ok) return null;
      return fromHtml(out.text!, pageUrl);
    }

    result = await tryOrigin(uri.origin);
    if (result == null) {
      result = await _firstDlHit([
        for (final origin in origins)
          if (origin != uri.origin) tryOrigin(origin),
      ]);
    }
  } else {
    final out = await fetchTextDetailed(url, referer: referer, attempts: 1)
        .timeout(const Duration(seconds: 11),
            onTimeout: () => const FetchOutcome(null, 'timeout', 0));
    if (out.ok) {
      result = await fromHtml(out.text!, url);
    } else if ((out.error == 'challenge' || out.error == 'blocked') &&
        _dlHostUrlRe.hasMatch(Uri.tryParse(url)?.host ?? '')) {
      // Cloudflare-walled download host (GDFlix): the rendered
      // page in the hidden browser is the same route the
      // website itself serves; extract its file anchors.
      final rendered = await _hiddenDownloadPage(url);
      if (rendered != null) result = await fromHtml(rendered, url);
    }
  }
  if (result != null && _dlDirectUrl(result.url) != null) {
    // Signed URLs never cache/store.
    if (!_signedUrl(result.url)) {
      if (_dlResolveCache.length >= 60) {
        _dlResolveCache.remove(_dlResolveCache.keys.first);
      }
      _dlResolveCache[url] = (DateTime.now(), result);
    }
    return result;
  }
  return null;
}

/// First VERIFIED hit wins the race; if none verifies, the
/// best-ranked unknown (job order = rank order) is the fallback.
Future<_DlHit?> _firstDlHit(List<Future<_DlHit?>> jobs) {
  if (jobs.isEmpty) return Future<_DlHit?>.value(null);
  final done = Completer<_DlHit?>();
  final results = List<_DlHit?>.filled(jobs.length, null);
  var left = jobs.length;
  Timer? grace;
  void finish() {
    grace?.cancel();
    if (!done.isCompleted) {
      done.complete(results.whereType<_DlHit>().firstOrNull);
    }
  }

  for (var i = 0; i < jobs.length; i++) {
    final idx = i;
    jobs[idx].then((v) {
      results[idx] = v;
      if (v != null && v.verified) {
        grace?.cancel();
        if (!done.isCompleted) done.complete(v);
        return;
      }
      // First unknown starts a short grace for a verified rival;
      // a hung Cloudflare mirror must not strand a playable file
      // behind the caller's timeout (Qodrat live test).
      if (v != null) {
        grace ??= Timer(const Duration(seconds: 2), finish);
      }
      if (--left == 0) finish();
    }, onError: (_) {
      if (--left == 0) finish();
    });
  }
  return done.future;
}

/// Ranked download anchors of one host page, raced. Ranking is by
/// host/button kind, never by the page's own quality label.
Future<_DlHit?> _dlAnchors(String html, String pageUrl, int depth,
    Set<String> visited, int episode) async {
  final anchors = _anchorsIn(html, pageUrl);
  int hostRank(String host) {
    if (host.contains('multicloudlinks') ||
        host.contains('multi2download')) {
      return 0;
    }
    if (host.contains('hubcloud') || host.contains('gamerxyt')) return 1;
    if (host.contains('xcloud') ||
        host.contains('vcloud') ||
        host.contains('gdflix') ||
        host.contains('filebee') ||
        host.contains('filepress')) {
      return 3; // Cloudflare-gated: demoted, unverified
    }
    return 2;
  }

  int score(_Anchor a) {
    final label = a.label.toLowerCase();
    final host = Uri.tryParse(a.href)?.host.toLowerCase() ?? '';
    if (_archiveRe.hasMatch(a.href) ||
        isAdStreamUrl(a.href, label: a.label) ||
        RegExp(r'\b(zip|rar|7z)\b').hasMatch(label) ||
        label.contains('watch online') ||
        host.contains('vikingfile') ||
        host.contains('gdtot')) {
      return 99; // archive / ad / dead host, never a stream
    }
    if (label.contains('turbo')) return 0; // MultiCloud Turbo R2
    if (_attrOf(a.attrs, 'data-host').toLowerCase() == 'fsl' ||
        _attrOf(a.attrs, 'data-btn').toLowerCase().contains('fsl') ||
        label.contains('fsl')) { // FSLv2 label: \bfsl\b never matched
      return 1;
    }
    if ((label.contains('generate') && label.contains('direct')) ||
        host.contains('gamerxyt')) {
      return 2; // HubCloud -> gamerxyt server list
    }
    // Demoted servers (live trace): Instant/pixeldra HTML/403,
    // HubCloud PixelServer 404 / TBOX zip-HTML / MGT JS shell.
    if (label.contains('instant') ||
        RegExp(r'10\s*gbps').hasMatch(label) ||
        host.contains('reqinstant') ||
        host.contains('pixeldra') ||
        label.contains('pixelserver') ||
        host.contains('pixeldrain') ||
        label.contains('tbox') ||
        RegExp(r'\bmgt\b').hasMatch(label)) {
      return 9;
    }
    if (label.contains('buzz')) return 5; // unverified, verify gate
    if (_dlDirectUrl(a.href) != null) return 4;
    if (_dlHostUrlRe.hasMatch(host)) return 6;
    if (RegExp(r'^/file/').hasMatch(Uri.tryParse(a.href)?.path ?? '')) {
      return 7;
    }
    if (label.contains('download') &&
        !RegExp(r'login|signin|register|vip|apk|telegram|winexch|tinyurl')
            .hasMatch('${a.href} $label')) {
      return 8;
    }
    return 99;
  }

  final ranked = anchors.where((a) => score(a) < 99).toList()
    ..sort((a, b) {
      final s = score(a).compareTo(score(b));
      if (s != 0) return s;
      final ha = Uri.tryParse(a.href)?.host.toLowerCase() ?? '';
      final hb = Uri.tryParse(b.href)?.host.toLowerCase() ?? '';
      return hostRank(ha).compareTo(hostRank(hb));
    });
  final tries = <_Anchor>[];
  final triedUrls = <String>{};
  // A Turbo/FSL/generate-direct button is the file route; racing
  // five host pages in parallel only collapses slow egress and
  // every chain times out together (Qodrat live test).
  // MLBD file page: FSL is the proven direct route; racing the
  // High-Speed/Telegram /file hops beside it only burns the
  // quality budget (phone 480p). FSL present = FSL only.
  final mlbdFslOnly =
      RegExp(r'(^|\.)movielinkbd\.(cx|de|com|one|tv|work|shop)$')
              .hasMatch(Uri.tryParse(pageUrl)?.host.toLowerCase() ?? '') &&
          ranked.any((a) => score(a) == 1);
  final tryCap = mlbdFslOnly
      ? 1
      : ranked.isNotEmpty && score(ranked.first) <= 2
          ? 3
          : 5;
  for (final a in ranked) {
    if (triedUrls.add(a.href)) tries.add(a);
    if (tries.length >= tryCap) break;
  }
  if (tries.isEmpty) return null;
  return _firstDlHit([
    for (final a in tries)
      _resolveDownloadUrl(a.href, pageUrl,
          depth: depth + 1, seen: {...visited}, episode: episode),
  ]);
}

/// Extract playable streams from download-pack/host options (top
/// distinct qualities, parallel, each chain capped). The download
/// rows themselves stay for Downloads; these stream rows are what
/// Play Now / the mini player play, queued for auto-next. Quality
/// is relabelled from the actual filename when the host page
/// proves it (Rtally 1080p button = 720p file); the pack label is
/// only the fallback. A series batch pack (ZIP) never streams.
Future<List<StreamOption>> resolveDownloadOptions(
    List<StreamOption> options, ShowSource s,
    {int budgetSec = 0, int episode = 0}) async {
  // budgetSec > 0: caller's hard budget. Every chain gets a timeout
  // inside it, so a hung chain can never push the batch past the
  // caller's cap and get proven results discarded whole.
  final clock = Stopwatch()..start();
  int chainSec() {
    // MoviBD chain floor is token+worker+verify ~7.6s; a 9s
    // cap stops batch 1 eating the whole budget so batch 2
    // (remaining cards) still races inside it.
    final capSec = s.site == 'movibd' ? 12 : 16;
    if (budgetSec <= 0) return capSec;
    final left = budgetSec - 1 - clock.elapsed.inSeconds;
    return left < 2 ? 2 : (left > capSec ? capSec : left);
  }

  final packs = <StreamOption>[];
  final perQuality = <int, int>{};
  // Rtally all-links (phone 2026-12-26: kichu kichu ashe, shob
  // na): cap 6 / 2-per-quality / break-after-2-hits meant most
  // mirrors never even raced, so Source listed a subset of the
  // site's links. Rtally races up to 12 packs, 4 per quality,
  // and keeps going through batches inside the caller's budget
  // (partial return at the budget edge below). Other sites keep
  // their exact caps.
  // MoviBD all-links (phone 2026-12-26: kichu kichu ashe, shob
  // na): cap 3 / 2-per-quality / break-after-2-hits / 480-never
  // meant a 2160+1080x2+720+480 card page seated only a subset.
  // MoviBD races up to 8 cards, 4 per quality, low card last
  // (quality sort), batches continue inside the budget with
  // partial return. MLBD keeps cap 3 / low-fallback exactly.
  final cap = s.site == 'rtally'
      ? 12
      : s.site == 'movibd'
          ? 8
          : s.site == 'movielinkbd'
              ? 3
              : 4;
  final perCap = (s.site == 'rtally' || s.site == 'movibd') ? 4 : 2;
  // Best hosts first per quality (MultiCloud/HubCloud before
  // Cloudflare-gated mirrors and the Rtally download page itself,
  // which only repeats the same mirrors): the cap must not spend
  // its slots on demoted hosts while Turbo waits outside.
  int packRank(StreamOption o) {
    final host = Uri.tryParse(o.url)?.host.toLowerCase() ?? '';
    if (host.contains('rtally.')) return 4;
    return switch (downloadHostName(o.url)) {
      'MultiCloud' => 0,
      'HubCloud' => 1,
      'Xcloud' || 'VCloud' || 'GDFlix' || 'FilePress' => 3,
      _ => 2,
    };
  }

  final candidates = sortOptions(options)
    ..sort((a, b) {
      // Rtally: highest quality pack first (extraLarge/HQ before
      // large before medium), host rank only inside one quality;
      // packRank-first spent the batch slots on demoted hosts
      // and the low file won (phone FAIL 2026-12-26).
      if (s.site == 'rtally' ||
          s.site == 'movibd' ||
          s.site == 'movielinkbd' ||
          // KatDrama: pack-rank-first raced kdlinks 720/480
          // before the gdflix 1080 and the batch break could
          // seat low quality only (1080-first rule).
          s.site == 'katdrama') {
        // MoviBD: 1080p cards first, then 720p (Ruposh rule:
        // always 1080/720, 1080 best). Pack-rank-first raced
        // the 480p card too and contention starved 1080p.
        final q = b.quality.compareTo(a.quality);
        if (q != 0) return q;
        return packRank(a).compareTo(packRank(b));
      }
      final r = packRank(a).compareTo(packRank(b));
      if (r != 0) return r;
      return qualityRank(a.quality).compareTo(qualityRank(b.quality));
    });
  // MLBD: when a 720p+ card exists, a 480p card is fallback
  // only. MoviBD all-links: the 480p card races too, sorted
  // last, so it seats in Source without ever beating 1080p
  // in the quality-first queue (phone 2026-12-26).
  final movibdHasHi = s.site == 'movielinkbd' &&
      candidates.any((o) => o.isDownload && o.quality >= 720);
  final mlbdLow = <StreamOption>[];
  for (final o in candidates) {
    if (!o.isDownload || o.isDirect) continue;
    if (movibdHasHi && o.quality > 0 && o.quality < 720) {
      // MLBD low is fallback only if every 720p+ chain dies.
      if ((s.site == 'movielinkbd' || s.site == 'movibd') &&
          mlbdLow.length < 2) {
        mlbdLow.add(o);
      }
      continue;
    }
    // KatDrama's "pack" is a quality archive page (kdlinks) holding
    // per-episode file links, not a ZIP batch: skipping it discarded
    // every KatDrama row and the site never played (phone 2026-12-26).
    if (s.site != 'katdrama' &&
        o.label.toLowerCase().contains(' pack')) {
      continue;
    }
    if (isAdStreamUrl(o.url)) continue;
    // Up to [perCap] servers per quality: a dead 1080p host must
    // not crowd out its same-quality backup.
    if ((perQuality[o.quality] ?? 0) >= perCap) continue;
    perQuality[o.quality] = (perQuality[o.quality] ?? 0) + 1;
    packs.add(o);
    if (packs.length >= cap) break;
  }
  if (packs.isEmpty) return const [];
  // Rank-ordered batches of 2: six parallel host chains (each
  // racing its own anchors) collapse slow egress and ALL time
  // out; the best two packs usually carry the file.
  final resolved = <_DlHit?>[];
  // Rtally top qualities race in one parallel batch of 4: two
  // sequential batches of 2 outran the caller's merge wait, so
  // the proven file never seated and a low embed played.
  // MoviBD cards (480/720/1080/1080) race in one batch of 4 too:
  // batches of 2 sequential outran the UI's 16s source cap and
  // the whole outcome was discarded (phone FAIL 2026-12-26).
  // MoviBD batches of 2: four parallel token+worker chains on
  // the phone VPN contend and all time out together; two at a
  // time with the longer chain cap seats the top cards, and
  // later batches still race inside the budget below.
  final batchSize = s.site == 'movibd'
      ? 2
      : (s.site == 'rtally' || s.site == 'movielinkbd')
          ? 4
          : 2;
  if (s.site == 'movibd' && budgetSec > 0) {
    // MoviBD concurrency queue (phone FAIL 2026-12-26): batch
    // barriers meant one slow chain held its whole batch and
    // cards 5-8 never started inside the budget. Two workers
    // pull the next card as soon as one finishes; hits proven
    // by the budget edge seat (partial return), the rest are
    // abandoned in flight, never discarding proven rows.
    final hits = List<_DlHit?>.filled(packs.length, null);
    var nextPack = 0;
    Future<void> worker() async {
      while (nextPack < packs.length &&
          clock.elapsed.inSeconds < budgetSec - 2) {
        final j = nextPack++;
        hits[j] = await _resolveDownloadUrl(packs[j].url,
                packs[j].referer.isNotEmpty
                    ? packs[j].referer
                    : s.pageUrl,
                episode: packs[j].episode > 0 ? packs[j].episode : episode)
            .timeout(Duration(seconds: chainSec()),
                onTimeout: () => null)
            .catchError((Object _) => null);
      }
    }

    final leftMs = budgetSec * 1000 - clock.elapsedMilliseconds - 500;
    await Future.wait([worker(), worker()]).timeout(
        Duration(milliseconds: leftMs < 500 ? 500 : leftMs),
        onTimeout: () => const <void>[]);
    resolved.addAll(hits);
  }
  for (var i = s.site == 'movibd' && budgetSec > 0 ? packs.length : 0;
      i < packs.length;
      i += batchSize) {
    if (budgetSec > 0 && i > 0 && clock.elapsed.inSeconds >= budgetSec - 2) {
      break;
    }
    final batch = packs.skip(i).take(batchSize).toList();
    // Rtally partial batch (Evil Hunter phone: HubCloud/GDFlix
    // 1080+720 chains, none seated): Future.wait held a proven
    // file behind the slowest chain until the caller's 11s wait
    // discarded the whole download leg. Track each chain and, at
    // the budget edge, return the hits already proven. Other
    // sites keep the old all-or-nothing wait exactly.
    final batchHits = List<_DlHit?>.filled(batch.length, null);
    final tracked = <Future<void>>[
      for (var j = 0; j < batch.length; j++)
        _resolveDownloadUrl(batch[j].url,
                batch[j].referer.isNotEmpty ? batch[j].referer : s.pageUrl,
                episode: batch[j].episode > 0 ? batch[j].episode : episode)
            .timeout(Duration(seconds: chainSec()), onTimeout: () => null)
            .catchError((Object _) => null)
            .then((v) {
          batchHits[j] = v;
        }),
    ];
    if ((s.site == 'rtally' || s.site == 'movibd') && budgetSec > 0) {
      final leftMs = budgetSec * 1000 - clock.elapsedMilliseconds - 500;
      await Future.wait(tracked).timeout(
          Duration(milliseconds: leftMs < 500 ? 500 : leftMs),
          onTimeout: () => const <void>[]);
    } else {
      await Future.wait(tracked);
    }
    resolved.addAll(batchHits);
    // Two files (best quality + backup) are enough queue; more
    // batches only burn the resolve budget on demoted hosts.
    if (s.site != 'rtally' &&
        s.site != 'movibd' &&
        resolved.whereType<_DlHit>().length >= 2) {
      break;
    }
    if ((s.site == 'rtally' || s.site == 'movibd') &&
        budgetSec > 0 &&
        clock.elapsed.inSeconds >= budgetSec - 1) {
      break;
    }
  }
  // MoviBD low fallback runs even at the budget edge: Selfie
  // has only 480+1080 cards, so when the single 1080 chain
  // timed out at the edge the old elapsed<budget-3 gate also
  // killed the 480 fallback and no MoviBD row seated at all
  // (phone 2026-12-26). The caller gives MoviBD the extra
  // bounded seconds; MLBD keeps its old gate exactly.
  if ((s.site == 'movielinkbd' || s.site == 'movibd') &&
      resolved.whereType<_DlHit>().isEmpty &&
      mlbdLow.isNotEmpty &&
      (s.site == 'movibd' ||
          budgetSec <= 0 ||
          clock.elapsed.inSeconds < budgetSec - 3)) {
    final lowResolved = await Future.wait([
      for (final o in mlbdLow)
        _resolveDownloadUrl(
                o.url, o.referer.isNotEmpty ? o.referer : s.pageUrl,
                episode: o.episode > 0 ? o.episode : episode)
            .timeout(
                Duration(
                    seconds: s.site == 'movibd'
                        ? 9
                        : chainSec() > 8
                            ? 8
                            : chainSec()),
                onTimeout: () => null)
            .catchError((Object _) => null),
    ]);
    packs
      ..clear()
      ..addAll(mlbdLow);
    resolved
      ..clear()
      ..addAll(lowResolved);
  }
  final out = <StreamOption>[];
  final seenUrls = <String>{};
  for (var i = 0; i < resolved.length; i++) {
    final hit = resolved[i];
    if (hit == null || isAdStreamUrl(hit.url) || !seenUrls.add(hit.url)) {
      continue;
    }
    final q = hit.quality > 0 ? hit.quality : packs[i].quality;
    final host = downloadHostName(hit.url);
    // MoviBD card language (Hindi+English dual / Hindi Dubbed)
    // proven on the download card stays on its stream row.
    final lang = s.site == 'movibd'
        ? RegExp(r'·\s*(Hindi\+English|Hindi Dubbed|Bengali Dubbed|Bangla Dubbed|Bangla|Dual Audio|Multi Audio)\s*$')
                .firstMatch(packs[i].label)
                ?.group(1) ??
            ''
        : '';
    final opt = StreamOption(
        label:
            '${q > 0 ? '${q}p ' : ''}${s.siteName} stream${host.isNotEmpty ? ' · $host' : ''}${lang.isNotEmpty ? ' · $lang' : ''}',
        url: hit.url,
        quality: q,
        server: host.isNotEmpty ? host : s.siteName,
        referer: packs[i].referer.isNotEmpty ? packs[i].referer : s.pageUrl,
        episode: packs[i].episode,
        season: packs[i].season);
    // Green only from the verify gate; unknown stays yellow.
    opt.status = hit.verified ? 2 : 1;
    out.add(opt);
  }
  return sortOptions(out);
}


/// Resolve outcome with an honest note (parts 14/16/20/27): the UI
/// shows [note] when no stream was found or a fallback was used,
/// instead of a silent empty server list. [episodeTotal] is the
/// page-discovered total (0 = unknown) for the episode selector.
class ResolveOutcome {
  const ResolveOutcome(this.options, {this.note = '', this.episodeTotal = 0});
  final List<StreamOption> options;
  final String note;
  final int episodeTotal;
  /// A stream ready for the player (direct file). Landing-only
  /// options (raw embeds after a timeout) do NOT count: auto-next
  /// must still try the next website instead of holding HTML.
  bool get hasReadyStream => options.any((o) => o.isReadyStream);
  bool get hasStream => hasReadyStream;
}

/// Site search patterns from old index.html TB_SITES, used only when
/// the catalogue title page is gone/blocked: fetch the search page,
/// take the exact-title link, fetch that (bounded: 2 extra fetches).
const Map<String, String> _siteSearchPath = {
  'movielinkbd': '/search?q=',
  'mlsbd': '/?s=',
  'katdrama': '/?s=',
  'kaidrama': '/?s=',
  'kissasian': '/?s=',
  'dramacool': '/search?q=',
  'movibd': '/search?q=',
  'moviekhhd': '/search?ft=0&vt=',
  'rtally': '/?s=',
  'cinedoze': '/?s=',
  'toonworld': '/search/',
  'anix': '/filter?keyword=',
  'aniwatch': '/?s=',
  'animesuge': '/filter?keyword=',
  'animedekho': '/browse/?q=',
  'animelok': '/search?q=',
  'deeptoplay': '/search?q=',
};

/// Exact-title link from a site search page: anchor text clean-key
/// must equal the title clean-key (season suffix tolerated), href
/// must stay on the site origin. No fuzzy first-result guessing.
String? exactTitleLink(String html, ShowSource s) {
  final want = showCleanKey(s.title);
  if (want.isEmpty) return null;
  final text = html.replaceAll(r'\/', '/').replaceAll('&amp;', '&');
  for (final m in RegExp(r'''<a[^>]+href=["']([^"']+)["'][^>]*>(.*?)</a>''',
          caseSensitive: false, dotAll: true)
      .allMatches(text)) {
    var href = m.group(1)!.trim();
    if (href.startsWith('//')) href = 'https:$href';
    if (href.startsWith('/')) href = '${s.origin}$href';
    if (!href.startsWith('http')) {
      final base = Uri.tryParse(s.pageUrl);
      if (base == null) continue;
      href = base.resolve(href).toString();
    }
    final hrefUri = Uri.tryParse(href);
    final originUri = Uri.tryParse(s.origin);
    if (hrefUri == null ||
        originUri == null ||
        (hrefUri.host != originUri.host &&
            // Dramacool search lives on .live, title/episode pages
            // redirect to .online (live 2026-12-26): rejecting that
            // host dead-ended every search-fallback link.
            !(s.site == 'dramacool' &&
                hrefUri.host == 'dramacool2.online'))) {
      continue;
    }
    if (href == s.pageUrl) continue;
    final label = m
        .group(2)!
        .replaceAll(RegExp(r'<[^>]+>'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (label.isEmpty) continue;
    // Clean-key strips season and year, so "X Season 1" / "Dune
    // (1984)" matched a Season 2 / 2021 card and its unnumbered
    // stream played the wrong season/remake. Explicit season or
    // year in the label must agree when the card knows its own.
    final labelSeason = seasonOfTitle(label);
    if (labelSeason > 0 && s.season > 0 && labelSeason != s.season) {
      continue;
    }
    // Last year in the label, and never when the year IS the
    // title ("1917" the film, released 2019).
    final labelYears =
        RegExp(r'\b(19|20)\d{2}\b').allMatches(label).toList();
    final labelYear = labelYears.isEmpty ? null : labelYears.last.group(0);
    final wantYear = int.tryParse(s.year) ?? 0;
    if (labelYear != null &&
        !want.split(' ').contains(labelYear) &&
        wantYear > 0 &&
        (int.parse(labelYear) - wantYear).abs() > 1) {
      continue;
    }
    if (showCleanKey(label) == want) return href;
    // Deepto episode/series routes carry the slug, not anchor text.
    if (s.site == 'deeptoplay' &&
        RegExp(r'/(series|films|movies|tv-shows)/').hasMatch(href)) {
      final slug = href.split('/').where((x) => x.isNotEmpty).last;
      if (showCleanKey(slug.replaceAll('-', ' ')) == want) return href;
    }
  }
  return null;
}

/// Title-page cache (10 min, 20 pages): switching episodes must not
/// refetch the same page every tap (Ullu/KatDrama episode picking).
final Map<String, (DateTime, String)> _pageCache = {};

Future<FetchOutcome> _fetchPage(String url, String referer,
    {int attempts = 2}) async {
  final hit = _pageCache[url];
  if (hit != null &&
      DateTime.now().difference(hit.$1) < const Duration(minutes: 10)) {
    return FetchOutcome(hit.$2, '', 200);
  }
  final out = await fetchTextDetailed(url, referer: referer, attempts: attempts);
  if (out.ok) {
    // Bound by count AND total chars: 20 pages x 6MB was ~120MB held.
    var total = _pageCache.values.fold<int>(0, (a, e) => a + e.$2.length);
    while (_pageCache.isNotEmpty &&
        (_pageCache.length >= 12 || total + out.text!.length > 8000000)) {
      total -= _pageCache.remove(_pageCache.keys.first)!.$2.length;
    }
    _pageCache[url] = (DateTime.now(), out.text!);
  }
  return out;
}

/// Resolves one source to playable options: catalogue spec first, then
/// a real fetch of its title page, then (only on failure/empty) the
/// old site search pattern for an exact-title page. MoviBD prefers
/// download-section links. No dead source is invented: every option
/// is a catalogue spec link or a link extracted from a fetched page.
/// Old mlCatDownloads Worker route: catalogue download list for a
/// MovieLinkBD title ({downloads:[{file,label/quality,episode,
/// season}]}), file = /file/<id> or a direct FSL CDN URL. Bounded
/// 5s, exact episode/season filter like the old code; empty on any
/// failure (the page/mirror/search chain already ran).
Future<List<StreamOption>> _mlbdWorkerDownloads(ShowSource s,
    {int episode = 1, int season = 0}) async {
  try {
    final url = 'https://onair-sport-live.tausif01729.workers.dev/mlbd'
        '?q=${Uri.encodeQueryComponent(s.title)}'
        '&year=${Uri.encodeQueryComponent(s.year)}'
        '&season=${season > 0 ? season : s.season}';
    final out = await fetchTextDetailed(url, attempts: 1)
        .timeout(const Duration(seconds: 5),
            onTimeout: () => const FetchOutcome(null, 'timeout', 0));
    if (!out.ok) return const [];
    final j = jsonDecode(out.text!);
    if (j is! Map || j['downloads'] is! List) return const [];
    final rows = (j['downloads'] as List).whereType<Map>().toList();
    final anyEpisode =
        rows.any((e) => RegExp(r'\d').hasMatch('${e['episode'] ?? ''}'));
    final result = <StreamOption>[];
    for (final e in rows) {
      final file = '${e['file'] ?? ''}'.trim();
      if (isAdStreamUrl(file)) continue;
      final isFile = file.startsWith('/file/');
      if (!isFile && _dlDirectUrl(file) == null) continue;
      final rowSeason = int.tryParse('${e['season'] ?? ''}') ?? 0;
      final wantSeason = season > 0 ? season : s.season;
      if (rowSeason > 0 && wantSeason > 0 && rowSeason != wantSeason) {
        continue;
      }
      if (s.type != 'movie') {
        final m = RegExp(r'^(\d+)\s*(?:[-\u2013]\s*(\d+))?$')
            .firstMatch('${e['episode'] ?? ''}'.trim());
        if (m != null) {
          final from = int.tryParse(m.group(1)!) ?? 0;
          final to = int.tryParse(m.group(2) ?? '') ??
              (int.tryParse('${e['episodeTo'] ?? ''}') ?? from);
          if (episode < from || episode > to) continue;
        } else if (anyEpisode) {
          continue;
        }
      }
      final label = '${e['quality'] ?? e['label'] ?? ''}'.trim();
      final q = _qualityIn(label);
      result.add(StreamOption(
          label:
              '${q > 0 ? '${q}p ' : ''}Download \u00b7 MovieLinkBD',
          url: isFile ? '${s.origin}$file' : file,
          quality: q,
          server: 'MovieLinkBD',
          referer: s.pageUrl,
          isDownload: true,
          episode: s.type == 'movie' ? 0 : episode,
          season: wantSeason));
      if (result.length >= 8) break;
    }
    return sortOptions(result);
  } catch (_) {
    return const [];
  }
}

/// ------------------------------------------------------------------
/// Anime per-site playback resolvers (2026-12-24).
///
/// specOptions only builds the episode-page URL for anime sites and
/// the generic landing regex finds no stream on those pages (AJAX /
/// API / base64 / gated-watch shapes), so every anime source dropped
/// and auto-next starved. These are the old app / collector routes:
///  - Anix / AnimeSuge: title data-id -> /ajax/episode/list/{id}
///    (data-ids) -> /ajax/server/list?servers= -> /ajax/server?get=
///    (megaplay.buzz/stream/s-2/{id}/{sub|dub}, gogo-player.php…)
///  - AnimeLok: /api/servers?id={anilistId}&ep={n} (the watch page
///    itself is a Cloudflare SPA shell); Hindi/Multi audio first.
///  - Aniwatch: episode post data-hash base64 embeds
///    (1anime.site/megaplay -> megaplay.buzz, vidup.site).
///  - AnimeDekho: episode data-title/data-term + nonce ->
///    POST wp-json/dgt/v1/watch -> embed sources by rank, Hindi
///    first; NeoCDN play2.php -> fetch.php JSON, Ravok/VidStream
///    getVideo, player.php?url= unwrap. A gated watch answer is
///    honoured (no gate bypass): empty here, caller falls through.
/// Returned rows are embed options (referer = episode page) or, for
/// Dekho Neo/Ravok, direct files (referer = embed). The caller runs
/// resolveLandingOptions, which stamps the EMBED origin as referer.
/// ------------------------------------------------------------------

/// Bounded anime API/AJAX fetch: native first (WebView cookies/UA,
/// method/body/headers for Dekho watch + AJAX header), Dart fallback
/// only when native is unavailable. Null on any non-2xx/3xx.
/// Anix only passes [dartFirst]: its four AJAX hops each carry a
/// ~3s server floor (live 2026-12-25), and the native leg on the
/// phone VPN burned the whole 14s chain cap before the embed was
/// even seated; the site answers a plain Dart GET fine (no wall),
/// so Dart leads and native is the fallback, never the reverse.
Future<String?> _animeFetch(String url, String referer,
    {String method = 'GET',
    String body = '',
    Map<String, String> headers = const <String, String>{},
    bool dartFirst = false}) async {
  if (dartFirst) {
    final dart = await _animeFetchDart(url, referer,
        method: method, body: body, headers: headers);
    if (dart != null) return dart;
  }
  final watch = Stopwatch()..start();
  final native = await nativeHttpText(url,
      referer: referer,
      method: method,
      body: body,
      headers: headers,
      timeoutSec: 8);
  if (native != null) {
    final status = (native['status'] as num).toInt();
    final text = '${native['body'] ?? ''}';
    if (status >= 200 && status < 400 && text.isNotEmpty) return text;
    if (status >= 400 && status < 500) return null;
    // 5xx / empty: Dart retry below — only if native answered
    // fast. Native-then-Dart sequential retries made ONE hop
    // cost up to ~22s (8 native + 6 connect + 8 read), and the
    // Anix/AnimeSuge chain has four such hops.
    if (watch.elapsed > const Duration(seconds: 6)) return null;
  }
  if (dartFirst) return null; // Dart already tried above.
  return _animeFetchDart(url, referer,
      method: method, body: body, headers: headers);
}

/// Plain Dart leg of [_animeFetch], split out for Anix Dart-first.
Future<String?> _animeFetchDart(String url, String referer,
    {String method = 'GET',
    String body = '',
    Map<String, String> headers = const <String, String>{}}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
  try {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return null;
    final req = await client
        .openUrl(method, uri)
        .timeout(const Duration(seconds: 6));
    req.headers.set(HttpHeaders.userAgentHeader, _ua);
    req.headers.set(HttpHeaders.acceptHeader,
        'text/html,application/xhtml+xml,application/json');
    if (referer.isNotEmpty) {
      req.headers.set(HttpHeaders.refererHeader, referer);
    }
    headers.forEach((k, v) => req.headers.set(k, v));
    if (body.isNotEmpty) req.write(body);
    final res = await req.close().timeout(const Duration(seconds: 8));
    if (res.statusCode < 200 || res.statusCode >= 400) {
      await res.drain<void>().timeout(const Duration(seconds: 3),
          onTimeout: () {});
      return null;
    }
    final buf = StringBuffer();
    var bytes = 0;
    await for (final chunk in res
        .transform(const Utf8Decoder(allowMalformed: true))
        .timeout(const Duration(seconds: 8))) {
      bytes += chunk.length;
      if (bytes > 4 * 1024 * 1024) return null;
      buf.write(chunk);
    }
    final text = buf.toString();
    return text.isEmpty ? null : text;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

const Map<String, String> _ajaxHeaders = {
  'X-Requested-With': 'XMLHttpRequest',
};

/// Anix/AnimeSuge title data-id by page URL: stable per title,
/// and the title page fetch is one of four ~3s AJAX hops.
/// Pre-resolve + Play race + Retry re-ran it every time.
final Map<String, String> _animeTitleIdCache = <String, String>{};

/// Anix seated embed rows by page|episode (30 min): the embed ep id
/// is stable per episode, and re-running the four ~3s AJAX hops on
/// every Retry / source re-tap is what starved playback. Positive
/// only — a failure is never cached. Anix only; AnimeSuge keeps
/// its exact old path.
final Map<String, (DateTime, List<StreamOption>)> _anixEmbedCache =
    <String, (DateTime, List<StreamOption>)>{};

/// AnimeSuge seated embed rows, same positive-only 30-min rule as
/// Anix above: its AJAX hops carry the same ~2.5s server floor
/// (live 2026-12-25), so Retry/re-tap must not re-run the chain.
final Map<String, (DateTime, List<StreamOption>)> _sugeEmbedCache =
    <String, (DateTime, List<StreamOption>)>{};

String _animeAttr(String tag, String name) {
  final m = RegExp('$name\\s*=\\s*["\']([^"\']*)["\']', caseSensitive: false)
      .firstMatch(tag);
  return (m?.group(1) ?? '').replaceAll('&amp;', '&').trim();
}

/// Anix / AnimeSuge AJAX chain -> embed options, sub servers first
/// then dub (both kept; a dub-only episode still plays).
Future<List<StreamOption>> _anixSugeOptions(
    ShowSource s, int episode, int season) async {
  final page = s.pageUrl.replaceAll(RegExp(r'/$'), '');
  final epUrl = '$page/ep-$episode';
  final isAnix = s.site == 'anix';
  final isSuge = s.site == 'animesuge';
  final cacheKey = '$page|$episode';
  if (isAnix || isSuge) {
    final hit =
        (isAnix ? _anixEmbedCache : _sugeEmbedCache)[cacheKey];
    if (hit != null &&
        DateTime.now().difference(hit.$1) < const Duration(minutes: 30)) {
      // Season is the caller's; the seated rows are episode truth.
      return [
        for (final o in hit.$2)
          StreamOption(
              label: o.label,
              url: o.url,
              server: o.server,
              referer: o.referer,
              episode: episode,
              season: season)
      ];
    }
  }
  var titleId = _animeTitleIdCache[page] ?? '';
  if (titleId.isEmpty) {
    // Anix/AnimeSuge episode page carries the same data-id as
    // the title page (live 2026-12-25, AnimeSuge Bungaku 3034 /
    // One Piece 1642); movies keep the title page (no /ep-1).
    // AnimeSuge hops are Dart-first like Anix: plain GET answers
    // with no wall, each hop ~2.5s floor, and the native-first
    // leg on the phone VPN burned the 14s chain cap mid-chain
    // (zero rows, AnimeSuge failed) exactly as Anix did.
    final titleHtml = await _animeFetch(
        (isAnix || isSuge) && s.type != 'movie' ? epUrl : s.pageUrl,
        '${s.origin}/',
        dartFirst: isAnix || isSuge);
    if (titleHtml == null) return const [];
    final mid =
        RegExp(r'data-(?:manga-)?id="(\d+)"').firstMatch(titleHtml);
    if (mid == null) return const [];
    titleId = mid.group(1)!;
    if (_animeTitleIdCache.length >= 200) {
      _animeTitleIdCache.remove(_animeTitleIdCache.keys.first);
    }
    _animeTitleIdCache[page] = titleId;
  }
  final epList = await _animeFetch(
      '${s.origin}/ajax/episode/list/$titleId', epUrl,
      headers: _ajaxHeaders, dartFirst: isAnix || isSuge);
  if (epList == null) {
    // A cached id the site no longer honours must not poison
    // every later try: evict, next resolve re-reads the page.
    _animeTitleIdCache.remove(page);
    return const [];
  }
  String epHtml = epList;
  try {
    final j = jsonDecode(epList);
    if (j is Map && j['result'] is String) epHtml = j['result'] as String;
  } catch (_) {
    // Raw HTML answer: parse it as-is.
  }
  String? ids;
  for (final m
      in RegExp(r'<a [^>]*>', caseSensitive: false).allMatches(epHtml)) {
    final tag = m.group(0)!;
    if (_animeAttr(tag, 'data-slug') == '$episode') {
      ids = _animeAttr(tag, 'data-ids');
      break;
    }
  }
  if (ids == null || ids.isEmpty) return const [];
  final srvList = await _animeFetch(
      '${s.origin}/ajax/server/list?servers=${Uri.encodeQueryComponent(ids)}',
      epUrl,
      headers: _ajaxHeaders, dartFirst: isAnix || isSuge);
  if (srvList == null) return const [];
  String srvHtml = srvList;
  try {
    final j = jsonDecode(srvList);
    if (j is Map && j['result'] is String) srvHtml = j['result'] as String;
  } catch (_) {
    // Raw HTML answer: parse it as-is.
  }
  // (type, name, linkId) in page order; Anix ani-server-type,
  // AnimeSuge server-type (collector-proven shapes).
  final servers = <(String, String, String)>[];
  for (final block
      in srvHtml.split(RegExp(r'(?:ani-)?server-type type')).skip(1)) {
    final type = _animeAttr(block, 'data-type').toLowerCase();
    for (final m in RegExp(
            r'class="server"[^>]*data-link-id="([^"]+)"[^>]*>\s*<div><span>([^<]*)</span>',
            caseSensitive: false)
        .allMatches(block)) {
      servers.add((type, m.group(2)!.trim(), m.group(1)!));
    }
  }
  if (servers.isEmpty) return const [];
  int rank(String t) => t == 'sub' ? 0 : (t == 'dub' ? 1 : 2);
  final ordered = [...servers]
    ..sort((a, b) => rank(a.$1).compareTo(rank(b.$1)));
  // Fair Sub/Dub pick (phone 2026-12-26, Akame ga Kill:
  // AnimeSuge Source held Sub only): sub-first take(6) cut
  // every dub server when a site listed 6+ sub servers, so
  // the Dub the Where DUB badge promised never seated.
  // Interleave type buckets inside the same cap of 6; the
  // first wave of 2 then holds one Sub + one Dub too.
  final buckets = <int, List<(String, String, String)>>{};
  for (final sv in ordered) {
    buckets.putIfAbsent(rank(sv.$1), () => []).add(sv);
  }
  final picked = <(String, String, String)>[];
  while (picked.length < 6) {
    var added = false;
    for (final r in const [0, 1, 2]) {
      final b = buckets[r];
      if (b == null || b.isEmpty || picked.length >= 6) continue;
      picked.add(b.removeAt(0));
      added = true;
    }
    if (!added) break;
  }
  final embeds = await Future.wait([
    for (final sv in picked)
      _animeFetch(
          '${s.origin}/ajax/server?get=${Uri.encodeQueryComponent(sv.$3)}',
          epUrl,
          headers: _ajaxHeaders, dartFirst: isAnix || isSuge)
  ]);
  final out = <StreamOption>[];
  for (var i = 0; i < picked.length; i++) {
    final body = embeds[i];
    if (body == null) continue;
    var url = '';
    try {
      final j = jsonDecode(body);
      if (j is Map && j['result'] is Map) {
        url = '${(j['result'] as Map)['url'] ?? ''}'.trim();
      }
    } catch (_) {
      // Non-JSON answer: no embed to trust.
    }
    if (url.startsWith('//')) url = 'https:$url';
    if (url.startsWith('/')) url = '${s.origin}$url';
    url = _playerPhpUnwrap(url) ?? url;
    if (isAnix) {
      // Anix gogo-player.php is a deterministic shell whose only
      // iframe is megaplay.buzz/stream/s-2/{ep}/{sub|dub} (live
      // 2026-12-25, Bungaku + One Piece): seat the embed directly
      // and save a whole ~3.4s landing hop + render depth.
      final gogo = RegExp(
              r'/gogo-player\.php\?ep=(\d+)&type=(sub|dub)(?:[&#]|$)')
          .firstMatch(url);
      if (gogo != null) {
        url =
            'https://megaplay.buzz/stream/s-2/${gogo.group(1)}/${gogo.group(2)}';
      }
    }
    if (!url.startsWith('http') || isAdStreamUrl(url)) continue;
    if (out.any((o) => o.url == url)) continue;
    final type = picked[i].$1;
    final name = picked[i].$2.isEmpty ? 'Server' : picked[i].$2;
    out.add(StreamOption(
        label:
            '$name${type.isEmpty ? '' : ' · ${type[0].toUpperCase()}${type.substring(1)}'} · ${s.siteName}',
        url: url,
        server: name,
        referer: epUrl,
        episode: episode,
        season: season));
  }
  if ((isAnix || isSuge) && out.isNotEmpty) {
    final cache = isAnix ? _anixEmbedCache : _sugeEmbedCache;
    if (cache.length >= 120) {
      cache.remove(cache.keys.first);
    }
    cache[cacheKey] = (DateTime.now(), out);
  }
  return out;
}

/// AnimeLok /api/servers -> embed options. Hindi/Multi audio rows
/// first (catalogue preference), then dub, then sub; MegaPlay
/// before FlixCloud inside one audio tier (MegaPlay extraction is
/// proven, FlixCloud relies on the hidden fallback).
Future<List<StreamOption>> _animeLokOptions(
    ShowSource s, int episode, int season) async {
  final parts =
      Uri.tryParse(s.pageUrl)?.path.split('/').where((e) => e.isNotEmpty);
  final id = (parts == null || parts.isEmpty) ? '' : parts.last;
  if (!RegExp(r'^\d+$').hasMatch(id)) return const [];
  final watchUrl = '${s.origin}/watch/$id?ep=$episode';
  final body = await _animeFetch(
      '${s.origin}/api/servers?id=$id&ep=$episode', watchUrl);
  if (body == null) return const [];
  List<dynamic> rows = const [];
  try {
    final j = jsonDecode(body);
    if (j is Map && j['servers'] is List) rows = j['servers'] as List;
  } catch (_) {
    return const [];
  }
  int score(Map r) {
    final langs = <String>[
      '${r['language'] ?? ''}',
      if (r['languages'] is List)
        for (final l in r['languages'] as List) '$l',
      if (r['tracks'] is List)
        for (final t in r['tracks'] as List)
          if (t is Map) '${t['language'] ?? t['lang'] ?? ''}',
    ].join(' ').toLowerCase();
    final type = '${r['type'] ?? ''}'.toLowerCase();
    if (langs.contains('hindi')) return 0;
    if (langs.contains('multi')) return 1;
    if (type == 'dub') return 2;
    return 3;
  }

  String langLabel(Map r) {
    final langs = <String>[
      '${r['language'] ?? ''}',
      if (r['languages'] is List)
        for (final l in r['languages'] as List) '$l',
    ].where((e) => e.trim().isNotEmpty).toList();
    if (langs.isEmpty) return '';
    final l = langs.first.trim();
    return '${l[0].toUpperCase()}${l.substring(1)} ';
  }

  final maps = rows.whereType<Map>().toList();
  final indexed = [for (var i = 0; i < maps.length; i++) (i, maps[i])]
    ..sort((a, b) {
      final byScore = score(a.$2).compareTo(score(b.$2));
      if (byScore != 0) return byScore;
      final aMega = '${a.$2['url'] ?? ''}'.contains('megaplay') ? 0 : 1;
      final bMega = '${b.$2['url'] ?? ''}'.contains('megaplay') ? 0 : 1;
      if (aMega != bMega) return aMega.compareTo(bMega);
      return a.$1.compareTo(b.$1);
    });
  // Fair audio pick (phone 2026-12-26): tier order alone let
  // Hindi/dub rows eat the whole cap of 8 and the sub rows
  // never seated. Round-robin the score tiers (Hindi still
  // first pick), cap unchanged.
  final tierBuckets = <int, List<(int, Map)>>{};
  for (final e in indexed) {
    tierBuckets.putIfAbsent(score(e.$2), () => []).add(e);
  }
  final fair = <(int, Map)>[];
  while (fair.length < indexed.length) {
    var added = false;
    for (final t in const [0, 1, 2, 3]) {
      final b = tierBuckets[t];
      if (b == null || b.isEmpty) continue;
      fair.add(b.removeAt(0));
      added = true;
    }
    if (!added) break;
  }
  final out = <StreamOption>[];
  for (final (_, r) in fair) {
    var url = '${r['url'] ?? ''}'.trim();
    url = _playerPhpUnwrap(url) ?? url;
    if (!url.startsWith('http') || isAdStreamUrl(url)) continue;
    if (out.any((o) => o.url == url)) continue;
    final name = '${r['server'] ?? 'Server'}'.trim();
    final type = '${r['type'] ?? ''}'.trim().toLowerCase();
    out.add(StreamOption(
        label:
            '$name · ${langLabel(r)}${type.isEmpty ? '' : '${type[0].toUpperCase()}${type.substring(1)} · '}AnimeLok',
        url: url,
        server: name.isEmpty ? 'AnimeLok' : name,
        referer: watchUrl,
        episode: episode,
        season: season));
    if (out.length >= 8) break;
  }
  return out;
}

/// Aniwatch episode post -> data-hash embed options. The audio the
/// catalogue spec proves (sub/dub letter) goes first, the other
/// kept after it.
Future<List<StreamOption>> _aniwatchOptions(
    ShowSource s, int episode, int season) async {
  final spec = specOptions(s, episode: episode, season: season);
  final epUrl = spec.isNotEmpty
      ? spec.first.url
      : '${s.origin}/${s.pageUrl.replaceAll(RegExp(r'/$'), '').split('/').last}-episode-$episode-english-subbed/';
  final html = await _animeFetch(epUrl, s.pageUrl);
  if (html == null) return const [];
  var wantDub = epUrl.contains('dub');
  for (final part in s.spec.split(';')) {
    final m = RegExp(r'^(\d+)(?:-(\d+))?([bsduv])$').firstMatch(part);
    if (m != null &&
        episode >= (int.tryParse(m.group(1)!) ?? 0) &&
        episode <= (int.tryParse(m.group(2) ?? m.group(1)!) ?? 0)) {
      wantDub = m.group(3) == 'd' || m.group(3) == 'v';
    }
  }
  final embeds = <String>[];
  for (final m
      in RegExp(r'''data-hash\s*=\s*["']([A-Za-z0-9+/=_-]{20,})["']''')
          .allMatches(html)) {
    try {
      final decoded =
          latin1.decode(base64Decode(_b64Norm(m.group(1)!))).trim();
      if (decoded.startsWith('http') &&
          !isAdStreamUrl(decoded) &&
          !embeds.contains(decoded)) {
        embeds.add(decoded);
      }
    } catch (_) {
      // Malformed data-hash: skip that server only.
    }
  }
  if (embeds.isEmpty) {
    embeds.addAll(_embedHopCandidates(html, epUrl));
  }
  int rank(String u) {
    final dub = RegExp(r'/dub([/?#]|$)').hasMatch(u);
    final sub = RegExp(r'/sub([/?#]|$)').hasMatch(u);
    if (wantDub) return dub ? 0 : (sub ? 1 : 2);
    return sub ? 0 : (dub ? 1 : 2);
  }

  embeds.sort((a, b) => rank(a).compareTo(rank(b)));
  // Fair Sub/Dub pick (phone 2026-12-26, Akame ga Kill:
  // Aniwatch Source held Dub only): preferred-audio-first
  // take(4) cut every sub embed when 4+ dub embeds existed.
  // Interleave sub/dub/other inside a cap of 6, matching the
  // per-website landing pick in the mini queue.
  final buckets = <int, List<String>>{};
  for (final u in embeds) {
    final kind = RegExp(r'/dub([/?#]|$)').hasMatch(u)
        ? 1
        : RegExp(r'/sub([/?#]|$)').hasMatch(u)
            ? 0
            : 2;
    buckets.putIfAbsent(kind, () => []).add(u);
  }
  final fairEmbeds = <String>[];
  while (fairEmbeds.length < 6) {
    var added = false;
    for (final k in wantDub ? const [1, 0, 2] : const [0, 1, 2]) {
      final b = buckets[k];
      if (b == null || b.isEmpty || fairEmbeds.length >= 6) continue;
      fairEmbeds.add(b.removeAt(0));
      added = true;
    }
    if (!added) break;
  }
  return [
    for (final u in fairEmbeds)
      StreamOption(
          label:
              'Aniwatch${RegExp(r'/dub([/?#]|$)').hasMatch(u) ? ' · Dub' : (RegExp(r'/sub([/?#]|$)').hasMatch(u) ? ' · Sub' : '')}',
          url: _playerPhpUnwrap(u) ?? u,
          server: 'Aniwatch',
          referer: epUrl,
          episode: episode,
          season: season)
  ];
}

/// NeoCDN play2.php -> fetch.php JSON -> direct files by quality
/// (old adkNeo). Empty when the shape does not answer.
Future<List<StreamOption>> _dekhoNeoOptions(
    String embed, String epUrl, int episode, int season) async {
  final uri = Uri.tryParse(embed);
  if (uri == null || !uri.path.toLowerCase().endsWith('/play2.php')) {
    return const [];
  }
  var fetchUrl =
      '${uri.origin}${uri.path.replaceAll(RegExp(r'play2\.php$', caseSensitive: false), 'fetch.php')}${uri.hasQuery ? '?${uri.query}' : ''}';
  var worker = '';
  final page = await _animeFetch(embed, epUrl);
  if (page != null) {
    final fm = RegExp(r'''fetch\(\s*["']([^"']*fetch\.php[^"']*)["']\s*\)''')
        .firstMatch(page);
    if (fm != null) {
      fetchUrl = uri.resolve(fm.group(1)!.replaceAll('&amp;', '&')).toString();
    }
    final wm = RegExp(r'''(?:const|let|var)\s+worker\s*=\s*["'`]([^"'`]+)["'`]''')
        .firstMatch(page);
    if (wm != null && wm.group(1)!.startsWith('http')) worker = wm.group(1)!;
  }
  final body = await _animeFetch(fetchUrl, embed);
  if (body == null) return const [];
  dynamic decoded;
  try {
    decoded = jsonDecode(body);
  } catch (_) {
    return const [];
  }
  final found = <(int, String)>[];
  final seen = <String>{};
  void addUrl(String raw, String hint, bool qualityTyped) {
    var u = raw.replaceAll(r'\/', '/').replaceAll('&amp;', '&').trim();
    if (u.startsWith('//')) u = 'https:$u';
    if (!u.startsWith('http')) return;
    final isFile =
        RegExp(r'\.(mp4|m3u8|mkv|webm)(\?|#|$)', caseSensitive: false)
            .hasMatch(u);
    if (!isFile && !qualityTyped) return;
    if (!isFile && worker.isEmpty) return;
    if (worker.isNotEmpty &&
        qualityTyped &&
        !u.startsWith(worker) &&
        !RegExp(r'\.m3u8(\?|#|$)', caseSensitive: false).hasMatch(u)) {
      u = '$worker${Uri.encodeComponent(u)}';
    }
    if (_junkStream(u) || !seen.add(u)) return;
    found.add((_qualityIn('$hint $u'), u));
  }

  void walk(dynamic node, String hint, int depth) {
    if (node == null || depth > 6) return;
    if (node is List) {
      for (final e in node.take(60)) {
        walk(e, hint, depth + 1);
      }
      return;
    }
    if (node is! Map) return;
    final label =
        '${node['quality'] ?? node['label'] ?? node['name'] ?? node['height'] ?? node['resolution'] ?? node['type'] ?? hint}';
    final qualityTyped = RegExp(r'(2160|1440|1080|720|480|360)p',
            caseSensitive: false)
        .hasMatch('${node['type'] ?? node['quality'] ?? ''}');
    for (final key in const ['url', 'file', 'src', 'stream_url', 'mp4', 'hls']) {
      final v = node[key];
      if (v is String) addUrl(v, label, qualityTyped);
    }
    for (final e in node.entries.take(60)) {
      final v = e.value;
      if (v is Map || v is List) {
        walk(v, _qualityIn('${e.key}') > 0 ? '${e.key}' : label, depth + 1);
      } else if (v is String && _qualityIn('${e.key}') > 0) {
        addUrl(v, '${e.key}', false);
      }
    }
  }

  walk(decoded, '', 0);
  found.sort((a, b) => b.$1.compareTo(a.$1));
  final qualities = <int>{};
  final out = <StreamOption>[];
  for (final (q, u) in found) {
    if (q > 0 && !qualities.add(q)) continue;
    out.add(StreamOption(
        label: '${q > 0 ? '${q}p · ' : ''}NeoCDN · AnimeDekho',
        url: u,
        quality: q,
        server: 'NeoCDN',
        referer: embed,
        episode: episode,
        season: season));
    if (out.length >= 4) break;
  }
  return out;
}

/// Ravok / VidStream embed -> getVideo direct file (old adkRavok).
Future<List<StreamOption>> _dekhoRavokOptions(
    String embed, String epUrl, int episode, int season) async {
  final page = await _animeFetch(embed, epUrl);
  if (page == null) return const [];
  var direct = extractDirectStream(page, embed);
  var hopUrl = embed;
  if (direct == null) {
    final iframes = [
      for (final m in RegExp(
              r'''<iframe[^>]+(?:src|data-src)\s*=\s*["']([^"']+)["']''',
              caseSensitive: false)
          .allMatches(page))
        m.group(1)!.replaceAll('&amp;', '&')
    ];
    final pick = iframes.firstWhere(
        (u) => RegExp(r'ravok|as-cdn|/video/', caseSensitive: false)
            .hasMatch(u),
        orElse: () => iframes.isEmpty ? '' : iframes.first);
    if (pick.isNotEmpty) {
      final resolved = Uri.tryParse(embed)?.resolve(pick).toString() ?? '';
      if (resolved.startsWith('https://')) hopUrl = resolved;
    }
    final hop = Uri.tryParse(hopUrl);
    final id = hop == null || hop.pathSegments.isEmpty
        ? ''
        : hop.pathSegments.last.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '');
    if (hop != null &&
        id.length >= 8 &&
        (RegExp(r'ravok|as-cdn', caseSensitive: false).hasMatch(hop.host) ||
            hop.path.contains('/video/'))) {
      final body = await _animeFetch(
          '${hop.origin}/player/index.php?data=${Uri.encodeQueryComponent(id)}&do=getVideo',
          hopUrl,
          method: 'POST',
          body: 'hash=${Uri.encodeQueryComponent(id)}',
          headers: const {
            'Content-Type': 'application/x-www-form-urlencoded',
            'X-Requested-With': 'XMLHttpRequest',
          });
      if (body != null) {
        try {
          final j = jsonDecode(body);
          if (j is Map) {
            for (final key in const [
              'securedLink',
              'videoSource',
              'file',
              'url',
              'stream_url'
            ]) {
              final v = '${j[key] ?? ''}'.replaceAll(r'\/', '/').trim();
              if (v.startsWith('http') && isDirectStreamUrl(v)) {
                direct = v;
                break;
              }
            }
          }
        } catch (_) {
          // Fall through to raw extraction below.
        }
        direct ??= extractDirectStream(body, hopUrl);
      }
    }
  }
  if (direct == null || _junkStream(direct)) return const [];
  return [
    StreamOption(
        label: 'VidStream · AnimeDekho',
        url: direct,
        quality: _qualityIn(direct),
        server: 'VidStream',
        referer: hopUrl,
        episode: episode,
        season: season)
  ];
}

/// AnimeDekho wp-json watch -> sources (Hindi first, then NeoCDN,
/// then Ravok/VidStream, rank_embed inside a tier). Gated/unreleased
/// answers return empty — the guest gate is never bypassed here.
Future<List<StreamOption>> _animeDekhoOptions(
    ShowSource s, int episode, int season) async {
  final sn = season > 0 ? season : 1;
  final spec = specOptions(s, episode: episode, season: sn);
  var epUrl = spec.isNotEmpty ? spec.first.url : '';
  String? epHtml;
  if (epUrl.isNotEmpty) epHtml = await _animeFetch(epUrl, s.pageUrl);
  if (epHtml == null ||
      !epHtml.contains('data-title')) {
    // Constructed episode URL missed: ask the site episode API for
    // the exact episode URL (old adkEpisodeUrl), once.
    final titleHtml = await _animeFetch(s.pageUrl, '${s.origin}/');
    final sid = titleHtml == null
        ? null
        : RegExp(r'data-series="(\d+)"').firstMatch(titleHtml);
    if (sid != null) {
      final body = await _animeFetch(
          '${s.origin}/wp-json/dgt/v1/episodes?series=${sid.group(1)}&season=$sn',
          s.pageUrl);
      if (body != null) {
        try {
          final j = jsonDecode(body);
          final eps = j is Map && j['episodes'] is List
              ? j['episodes'] as List
              : const [];
          for (final e in eps.whereType<Map>()) {
            if ((int.tryParse('${e['episode'] ?? ''}') ?? 0) == episode &&
                '${e['url'] ?? ''}'.startsWith('http')) {
              epUrl = '${e['url']}';
              break;
            }
          }
        } catch (_) {
          // Keep the constructed URL.
        }
      }
    }
    if (epUrl.isEmpty) return const [];
    epHtml = await _animeFetch(epUrl, s.pageUrl);
    if (epHtml == null) return const [];
  }
  final postId =
      int.tryParse(RegExp(r'data-title="(\d+)"').firstMatch(epHtml)?.group(1) ?? '') ??
          0;
  final termId =
      int.tryParse(RegExp(r'data-term="(\d+)"').firstMatch(epHtml)?.group(1) ?? '') ??
          0;
  final nonce =
      RegExp(r'"nonce":"([^"]+)"').firstMatch(epHtml)?.group(1) ?? '';
  if (postId == 0) return const [];
  Future<Map?> watch(String n) async {
    final body = await _animeFetch(
        '${s.origin}/wp-json/dgt/v1/watch', epUrl,
        method: 'POST',
        body: jsonEncode({'post_id': postId, 'episode_id': termId}),
        headers: {
          'Content-Type': 'application/json',
          if (n.isNotEmpty) 'X-WP-Nonce': n,
        });
    if (body == null) return null;
    try {
      final j = jsonDecode(body);
      return j is Map ? j : null;
    } catch (_) {
      return null;
    }
  }

  var answer = await watch(nonce);
  if (answer != null && answer['code'] == 'rest_cookie_invalid_nonce') {
    answer = await watch('');
  }
  if (answer == null || answer['gated'] == true || answer['unreleased'] == true) {
    return const [];
  }
  final sources = (answer['sources'] is List ? answer['sources'] as List : const [])
      .whereType<Map>()
      .where((e) =>
          e['kind'] == 'embed' &&
          e['show_embed'] != false &&
          '${e['embed'] ?? ''}'.startsWith('https://'))
      .toList();
  int tier(Map e) {
    final text =
        '${e['server'] ?? ''} ${e['language'] ?? ''} ${e['lang'] ?? ''} ${e['audio'] ?? ''} ${e['embed'] ?? ''}'
            .toLowerCase();
    if (text.contains('hindi')) return 0;
    if (text.contains('neocdn') || text.contains('/play2.php')) return 1;
    if (text.contains('vidstream') || text.contains('ravok')) return 2;
    return 3;
  }

  final indexed = [for (var i = 0; i < sources.length; i++) (i, sources[i])]
    ..sort((a, b) {
      final byTier = tier(a.$2).compareTo(tier(b.$2));
      if (byTier != 0) return byTier;
      final ra = (a.$2['rank_embed'] as num?)?.toInt() ?? 9999;
      final rb = (b.$2['rank_embed'] as num?)?.toInt() ?? 9999;
      if (ra != rb) return ra.compareTo(rb);
      return a.$1.compareTo(b.$1);
    });
  final out = <StreamOption>[];
  for (final (_, src) in indexed.take(4)) {
    var embed = '${src['embed']}'.trim();
    embed = _playerPhpUnwrap(embed) ?? embed;
    if (isAdStreamUrl(embed) || out.any((o) => o.url == embed)) continue;
    final serverName = '${src['server'] ?? 'AnimeDekho'}'.trim();
    var direct = await _dekhoNeoOptions(embed, epUrl, episode, sn);
    if (direct.isEmpty) {
      direct = await _dekhoRavokOptions(embed, epUrl, episode, sn);
    }
    if (direct.isNotEmpty) {
      for (final o in direct) {
        if (!out.any((x) => x.url == o.url)) out.add(o);
      }
    } else {
      // Keep the embed row: generic landing + hidden fallback may
      // still resolve it; dropping it would lose the server.
      out.add(StreamOption(
          label: '$serverName · AnimeDekho',
          url: embed,
          server: serverName.isEmpty ? 'AnimeDekho' : serverName,
          referer: epUrl,
          episode: episode,
          season: sn));
    }
    if (out.length >= 6) break;
  }
  return out.take(6).toList();
}

/// Anime source -> embed/direct options via its site route above.
/// Empty = route failed/gated; caller falls through to the generic
/// spec/page flow (hidden fallback included), never a dead row.
Future<List<StreamOption>> _resolveAnimeOptions(
    ShowSource s, int episode, int season) async {
  try {
    switch (s.site) {
      case 'anix':
      case 'animesuge':
        return await _anixSugeOptions(s, episode, season);
      case 'animelok':
        return await _animeLokOptions(s, episode, season);
      case 'aniwatch':
        return await _aniwatchOptions(s, episode, season);
      case 'animedekho':
        return await _animeDekhoOptions(s, episode, season);
      default:
        return const [];
    }
  } catch (_) {
    return const [];
  }
}

/// In-flight resolve share (anime mini crash guard, 2026-12-25):
/// detail pre-resolve, auto-next race and the mini-player race
/// all resolved the SAME anime source at once — each copy ran
/// the 4-hop AJAX chain plus hidden-WebView embed renders, so
/// opening the mini player stacked duplicate WebViews/ExoPlayer
/// work on a phone already holding both catalogues and the
/// image cache, and the app died. One shared future per
/// site+page+episode+season; every caller keeps its own
/// timeout below, the shared work itself runs once.
final Map<String, Future<ResolveOutcome>> _resolveInFlight =
    <String, Future<ResolveOutcome>>{};

/// Anime resolve gate (same crash): at most 3 anime site
/// resolves run at once (primary + 2 backups); the rest queue
/// instead of each spawning embed fetches + hidden WebViews.
/// Non-anime sites are untouched. A job that queued too long
/// returns the honest timeout note instead of starting stale
/// work nobody is waiting for any more.
const Set<String> _animeResolveSites = <String>{
  'anix',
  'animesuge',
  'aniwatch',
  'animedekho',
  'animelok',
};
int _animeResolveActive = 0;
final List<Completer<bool>> _animeResolveQueue = <Completer<bool>>[];

Future<ResolveOutcome> _animeGatedResolve(ShowSource s,
    {required int episode,
    required int season,
    required bool allowSearchFallback}) async {
  if (!_animeResolveSites.contains(s.site)) {
    return _resolveSourceDetailedInner(s,
        episode: episode,
        season: season,
        allowSearchFallback: allowSearchFallback);
  }
  final Stopwatch queued = Stopwatch()..start();
  bool transferred = false;
  if (_animeResolveActive >= 3) {
    final Completer<bool> turn = Completer<bool>();
    _animeResolveQueue.add(turn);
    // Queue wait is capped: queue + chain + landing must fit
    // the caller's 55 s backstop, else the seated stream is
    // discarded by the caller timeout (deep recheck bug 5).
    // 8s queue cap killed the 4th/5th anime site every time:
    // chains run ~13s, so queued Aniwatch/Dekho/Lok timed out
    // before starting and never joined Source (phone
    // 2026-12-26, only Anix+MLBD shown). Wait out one chain;
    // caller caps (40-48s) still bound the whole resolve.
    transferred = await turn.future
        .timeout(const Duration(seconds: 24), onTimeout: () {
      _animeResolveQueue.remove(turn);
      return false;
    });
    if (!transferred &&
        queued.elapsed > const Duration(seconds: 24)) {
      return ResolveOutcome(const [],
          note: fetchErrorNote('timeout', s.siteName),
          episodeTotal: episodeCount(s, season: season));
    }
  }
  // Slot transfer: a released slot goes straight to the next
  // queued job (no decrement+increment race admitting a 4th).
  if (!transferred) _animeResolveActive++;
  try {
    return await _resolveSourceDetailedInner(s,
        episode: episode,
        season: season,
        allowSearchFallback: allowSearchFallback);
  } finally {
    if (_animeResolveQueue.isNotEmpty) {
      _animeResolveQueue.removeAt(0).complete(true);
    } else {
      _animeResolveActive--;
    }
  }
}

/// Retry must retry: evict the shared in-flight resolve for
/// this source/episode/season so a fresh resolve starts
/// instead of joining a still-running (or corpse) future.
/// The old future may finish into the void; generation
/// guards in detail keep it from writing state.
void evictResolveInFlight(ShowSource s,
    {int episode = 1, int season = 0}) {
  _resolveInFlight.remove('${s.site}|${s.pageUrl}|$episode|$season');
}

/// Drop cached embed resolutions (signed URLs may be dead);
/// Refresh calls this so Retry re-resolves fresh.
void clearEmbedResolveCache() => _embedCache.clear();

Future<ResolveOutcome> resolveSourceDetailed(ShowSource s,
    {int episode = 1, int season = 0, bool allowSearchFallback = true}) {
  final String flightKey =
      '${s.site}|${s.pageUrl}|$episode|$season';
  Future<ResolveOutcome>? shared = _resolveInFlight[flightKey];
  if (shared == null) {
    shared = _animeGatedResolve(s,
        episode: episode,
        season: season,
        allowSearchFallback: allowSearchFallback);
    _resolveInFlight[flightKey] = shared;
    // Evict only this exact future; a caller timeout must not
    // cancel the shared work other callers still wait on.
    shared.then((_) {
      if (identical(_resolveInFlight[flightKey], shared)) {
        _resolveInFlight.remove(flightKey);
      }
    }, onError: (Object _) {
      if (identical(_resolveInFlight[flightKey], shared)) {
        _resolveInFlight.remove(flightKey);
      }
    });
  }
  // Backstop cap: internal stage deadlines below normally finish
  // far sooner with whatever was found; this only stops a chain
  // of slow fetches stranding "Checking servers..." forever
  // (Bungaku Shoujo screenshot). Honest timeout, UI auto-nexts.
  return shared
      // Anime chain + embed hop + hidden render legitimately runs
      // longer than a catalogue embed resolve; 35s cut it mid-chain
      // and returned empty. Other sites keep the 35s backstop.
      .timeout(
          Duration(
              // Anix: four ~3s-floor AJAX hops + MegaPlay hidden
              // render legitimately exceed 40s on a phone VPN;
              // cutting there discarded a stream about to seat.
              // Queue wait (24s) + chain (26s) + landing wave
              // (20s) legitimately exceeds the old 55/40 caps
              // for the 4th/5th anime site: the backstop returned
              // empty and that Where website never joined mini
              // Source (phone 2026-12-26). Background pre-resolve
              // + tail emit seat it late; Play never waits on it.
              seconds: (s.site == 'anix' || s.site == 'animesuge')
                  ? 80
                  : const {
                        'aniwatch',
                        'animedekho',
                        'animelok'
                      }.contains(s.site)
                      ? 70
                      : 35),
          onTimeout: () => ResolveOutcome(const [],
              note: fetchErrorNote('timeout', s.siteName),
              episodeTotal: episodeCount(s, season: season)));
}

/// Kissasian / Dramacool / Kaidrama episode route (old kdResolve,
/// phone-proven 2026-12-13/15; Flutter port lost it, so these sites
/// never played: generic flow fetched the SERIES page, found no
/// stream, and never followed the episode link). Direct episode
/// URL first, series-page exact-slug episode anchor as fallback,
/// every server embed seated, resolved in waves of 2 like anime.
String _dramaSlug(ShowSource s) {
  final parts = (Uri.tryParse(s.pageUrl)?.pathSegments ?? const <String>[])
      .where((e) => e.isNotEmpty)
      .toList();
  if (parts.isEmpty) return '';
  return parts.last.replaceAll(RegExp(r'-episode-\d+$'), '');
}

String? _dramaEpLink(String html, ShowSource s, String slug, int episode) {
  final esc = RegExp.escape(slug);
  final re = RegExp(
      '/$esc(?:-episode-$episode(?:-with-english-subtitle)?|/episode-$episode)/?\$');
  for (final a in _anchorsIn(html, s.pageUrl)) {
    final path = Uri.tryParse(a.href)?.path ?? '';
    if (re.hasMatch(path)) return a.href;
  }
  return null;
}

/// Dramacool episode page SSR JSON holds EVERY episode's
/// streamUrls; parse only the wanted episode (Ep1 must not match
/// Ep10), rank like the site, drop watchasian/embasic.
List<StreamOption> _dcServers(
    String html, String epUrl, ShowSource s, int episode, int season) {
  final text = html.replaceAll(r'\u0026', '&').replaceAll(r'\/', '/');
  final m = RegExp(
          '"number":\\s*$episode(?![0-9])(?:(?!"number":\\s*\\d)[\\s\\S])*?"streamUrls":(\\[[^\\]]*\\])')
      .firstMatch(text);
  if (m == null) return const [];
  Object? arr;
  try {
    arr = jsonDecode(m.group(1)!);
  } catch (_) {
    return const [];
  }
  if (arr is! List) return const [];
  const order = [
    'vidmoly', 'streamwish', 'vidhide', 'mixdrop', 'streamtape',
    'vidbasic', 'asianctv', 'dood', 'mp4upload', 'hydrax'
  ];
  int rank(String n) {
    final i = order.indexWhere((x) => n.contains(x));
    return i < 0 ? 9 : i;
  }

  final rows = <(int, StreamOption)>[];
  final seen = <String>{};
  for (final e in arr) {
    var url = '';
    var prov = '';
    if (e is String) {
      url = e;
    } else if (e is Map) {
      url = '${e['url'] ?? e['link'] ?? e['embed'] ?? e['src'] ?? ''}';
      prov = '${e['server'] ?? e['provider'] ?? e['name'] ?? e['source'] ?? ''}'
          .toLowerCase();
    }
    url = url.trim().replaceAll('&amp;', '&');
    if (url.startsWith('//')) url = 'https:$url';
    if (!url.startsWith('http')) {
      final base = Uri.tryParse(epUrl);
      if (base == null || url.isEmpty) continue;
      url = base.resolve(url).toString();
    }
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    if (host.isEmpty ||
        prov.contains('watchasian') ||
        prov.contains('embasic') ||
        host.contains('watchasian') ||
        host.contains('embasic') ||
        !seen.add(url)) {
      continue;
    }
    rows.add((
      rank(prov.isEmpty ? host : prov),
      StreamOption(
          label:
              '${prov.isEmpty ? 'Server ${rows.length + 1}' : prov.replaceAll(RegExp(r'[-_]'), ' ')} · Dramacool',
          url: url,
          server: prov.isEmpty ? 'Dramacool' : prov,
          referer: epUrl,
          episode: episode,
          season: season)
    ));
  }
  rows.sort((a, b) => a.$1.compareTo(b.$1));
  return rows.take(8).map((r) => r.$2).toList();
}

/// Kissasian/Kaidrama episode page servers (old kdServers): server
/// <select> options, iframes, data-* embeds, Server N anchors, raw
/// embed scan, Google Drive file -> direct download address.
List<StreamOption> _kdServers(
    String html, String epUrl, ShowSource s, int episode, int season) {
  final text = html
      .replaceAll(r'\/', '/')
      .replaceAll(r'\"', '"')
      .replaceAll('&amp;', '&');
  final out = <StreamOption>[];
  final seen = <String>{};
  void add(String label, String raw) {
    var u = raw.trim();
    if (u.isEmpty || RegExp(r'^(javascript|data|blob|#)').hasMatch(u)) {
      // Base64-hidden server value (old kdServers).
      if (RegExp(r'^[A-Za-z0-9+/=]{24,}$').hasMatch(u)) {
        try {
          u = utf8.decode(base64Decode(u));
        } catch (_) {
          return;
        }
      } else {
        return;
      }
    }
    if (u.startsWith('//')) u = 'https:$u';
    if (!u.startsWith('http')) {
      final base = Uri.tryParse(epUrl);
      if (base == null) return;
      u = base.resolve(u).toString();
    }
    final uri = Uri.tryParse(u);
    if (uri == null || uri.host.isEmpty) return;
    final host = uri.host.toLowerCase();
    if (host == 'ouo.io' ||
        RegExp(r'youtube|facebook|telegram|twitter|instagram|doubleclick|googlesyndication')
        .hasMatch(host)) {
      return;
    }
    if (u == epUrl) return;
    if ((host.contains('kissasian.cam') ||
            host.contains('kaidrama.com') ||
            host.contains('dramacool')) &&
        (RegExp(r'-episode-\d+/?$').hasMatch(uri.path) ||
            uri.path.contains('/embed/'))) {
      return;
    }
    // Google Drive player page is not a video; its direct
    // download address is (public files, confirm=t).
    final drive = RegExp(r'drive\.google\.com/file/d/([\w-]{10,})')
        .firstMatch(u);
    if (drive != null) {
      u = 'https://drive.usercontent.google.com/download?id=${drive.group(1)}&export=download&confirm=t';
      if (label.trim().isEmpty || RegExp(r'^server\s*\d+$', caseSensitive: false).hasMatch(label.trim())) {
        label = 'Google Drive';
      }
    }
    if (!seen.add(u) || out.length >= 8) return;
    final clean = label.replaceAll(RegExp(r'\s+'), ' ').trim();
    out.add(StreamOption(
        label:
            '${clean.isEmpty ? 'Server ${out.length + 1}' : clean} · ${s.siteName}',
        url: u,
        server: s.siteName,
        referer: epUrl,
        episode: episode,
        season: season));
  }

  for (final m in RegExp(r'<option([^>]*)>(.*?)</option>',
          caseSensitive: false, dotAll: true)
      .allMatches(text)) {
    final attrs = m.group(1)!;
    final v = _attrOf(attrs, 'value').isNotEmpty
        ? _attrOf(attrs, 'value')
        : _attrOf(attrs, 'data-src').isNotEmpty
            ? _attrOf(attrs, 'data-src')
            : _attrOf(attrs, 'data-video');
    add(m.group(2)!.replaceAll(RegExp(r'<[^>]+>'), ' '), v);
  }
  for (final m in RegExp(
          r'''<iframe[^>]+(?:src|data-src|data-lazy-src)=["']([^"']+)["']''',
          caseSensitive: false)
      .allMatches(text)) {
    add('Server ${out.length + 1}', m.group(1)!);
  }
  for (final m in RegExp(
          r'''<[^>]+data-(?:video|embed|src|link|server|url)=["']([^"']+)["'][^>]*>([^<]*)''',
          caseSensitive: false)
      .allMatches(text)) {
    final label = m.group(2)!.trim();
    if (RegExp(r'server|play|watch', caseSensitive: false).hasMatch(label)) {
      add(label, m.group(1)!);
    }
  }
  for (final a in _anchorsIn(text, epUrl)) {
    if (RegExp(r'^server\s*\d+$', caseSensitive: false)
        .hasMatch(a.label.trim())) {
      add(a.label, a.href);
    }
  }
  for (final m in RegExp(
          r'''https?://[A-Za-z0-9.-]+/(?:e|v|embed|watch|player|video)/[A-Za-z0-9._~!$&'()*+,;=:@%/-]+''')
      .allMatches(text)) {
    add('Server ${out.length + 1}',
        m.group(0)!.replaceAll(RegExp(r'''["'<>].*$'''), ''));
  }
  for (final m in RegExp(r'https?://drive\.google\.com/file/d/[\w-]{10,}')
      .allMatches(text)) {
    add('Google Drive', m.group(0)!);
  }
  return out;
}

Future<ResolveOutcome?> _resolveDramaEpisode(
    ShowSource s, int episode, int effSeason) async {
  final slug = _dramaSlug(s);
  if (slug.isEmpty) return null;
  // Wrong season page = fail to next source, never play S1 as S2
  // (old kdResolve guard).
  final slugSeason =
      RegExp(r'season[-_ ]?(\d{1,2})', caseSensitive: false)
          .firstMatch(slug);
  if (slugSeason != null &&
      effSeason > 0 &&
      (int.tryParse(slugSeason.group(1)!) ?? 0) != effSeason) {
    return ResolveOutcome(const [],
        note: tr('Season {sn} is not on {name} per the catalogue.')
            .replaceAll('{sn}', '$effSeason')
            .replaceAll('{name}', s.siteName),
        episodeTotal: episodeCount(s, season: effSeason));
  }
  if (effSeason > 1 &&
      slugSeason == null &&
      !RegExp(r'[-_]s\d{1,2}([-_]|$)').hasMatch(slug)) {
    return ResolveOutcome(const [],
        note: tr('Season {sn} is not on {name} per the catalogue.')
            .replaceAll('{sn}', '$effSeason')
            .replaceAll('{name}', s.siteName),
        episodeTotal: episodeCount(s, season: effSeason));
  }
  // Kissasian series slug may carry the year, episode slug strips it.
  final slugBase = s.site == 'kissasian'
      ? slug.replaceAll(RegExp(r'-(19|20)\d{2}$'), '')
      : slug;
  var epUrl = switch (s.site) {
    'dramacool' => '${s.origin}/drama/$slug/episode-$episode',
    'kaidrama' => '${s.origin}/$slug-episode-$episode-with-english-subtitle/',
    _ => '${s.origin}/$slugBase-episode-$episode/',
  };
  bool validPage(String html) {
    if (RegExp(r'just a moment|cf-chl|attention required',
            caseSensitive: false)
        .hasMatch(html.length > 4000 ? html.substring(0, 4000) : html)) {
      return false;
    }
    return switch (s.site) {
      'dramacool' => html.contains('"streamUrls"'),
      'kissasian' =>
        RegExp(r'select video server', caseSensitive: false).hasMatch(html) ||
            _kdServers(html, epUrl, s, episode, effSeason).isNotEmpty,
      _ => _kdServers(html, epUrl, s, episode, effSeason).isNotEmpty,
    };
  }

  Future<FetchOutcome> fetchEp(String url, String ref) =>
      _fetchPage(url, ref, attempts: 1).timeout(
          const Duration(seconds: 10),
          onTimeout: () => const FetchOutcome(null, 'timeout', 0));

  var page = await fetchEp(epUrl, s.pageUrl);
  if (!page.ok || !validPage(page.text!)) {
    // Direct guess wrong: series page -> exact-slug episode anchor.
    final series = await fetchEp(s.pageUrl, '${s.origin}/');
    if (!series.ok) return null;
    final link = _dramaEpLink(series.text!, s, slugBase, episode) ??
        (slugBase != slug
            ? _dramaEpLink(series.text!, s, slug, episode)
            : null);
    if (link == null) return null;
    if (link != epUrl) {
      epUrl = link;
      page = await fetchEp(epUrl, s.pageUrl);
    } else {
      page = series;
    }
    if (!page.ok) return null;
  }
  final html = page.text!;
  var servers = s.site == 'dramacool'
      ? _dcServers(html, epUrl, s, episode, effSeason)
      : _kdServers(html, epUrl, s, episode, effSeason);
  if (servers.isEmpty) {
    // Dramacool SSR present but wanted episode absent: honest
    // empty, never generic-scan other episodes' embeds.
    if (s.site == 'dramacool' && html.contains('"streamUrls"')) {
      return ResolveOutcome(const [],
          note: tr('Ep {ep} is not on {name} per the catalogue.')
              .replaceAll('{ep}', '$episode')
              .replaceAll('{name}', s.siteName),
          episodeTotal: episodeCount(s, season: effSeason));
    }
    return null;
  }
  final resolved = <StreamOption>[];
  var waveAt = 0;
  while (waveAt < servers.length) {
    final wave = servers.skip(waveAt).take(2).toList();
    waveAt += wave.length;
    resolved.addAll(
        await resolveLandingOptions(wave, deadlineSec: 14, keepLanding: true));
    if (resolved.any((o) => o.isReadyStream)) break;
  }
  return ResolveOutcome([...resolved, ...servers.skip(waveAt)],
      episodeTotal: episodeCount(s, season: effSeason));
}

/// HDPlay4u route (new site, catalogue hdcat.js, 862 titles
/// playlist-verified 2026-12-26): the title/episode page carries
/// window.__PA_PLAY__ with streams[] whose m3u8_url is sealed
/// (empty in static HTML); the site's own player script unseals
/// it in-page to an extensionless /range/<token> HLS master on a
/// rotating host, plus reserve hosts rv[] (same /range/ path on a
/// reserve host plays when the primary 403s — the player swaps
/// itself, so the resolver seats the swaps as backup rows).
/// A plain fetch can never read the sealed URL, so the page runs
/// in the hidden browser and initJs copies the unsealed streams
/// into a marker div the rendered HTML carries back. Exact
/// episode proof is the catalogue spec (collected episode
/// links): an episode/season the site does not have is an honest
/// empty, never a neighbouring episode.
Future<ResolveOutcome?> _resolveHdplay(
    ShowSource s, int episode, int effSeason) async {
  final tt =
      RegExp(r'/(?:watch|series)/(tt\d+)').firstMatch(s.pageUrl)?.group(1);
  if (tt == null) return null;
  final sn = effSeason > 0 ? effSeason : 1;
  if (s.type != 'movie') {
    final exact = specEpisodeSet(s, season: sn);
    if (exact == null) {
      // Spec carries season ranges but none for this season:
      // proven absent on HDPlay4u, do not invent it.
      if (RegExp(r'^\d+:\d+').hasMatch(s.spec)) {
        return ResolveOutcome(const [],
            note: tr('Season {sn} is not on {name} per the catalogue.')
                .replaceAll('{sn}', '$sn')
                .replaceAll('{name}', s.siteName),
            episodeTotal: episodeCount(s, season: sn));
      }
    } else if (!exact.contains(episode)) {
      return ResolveOutcome(const [],
          note: tr('Ep {ep} is not on {name} per the catalogue.')
              .replaceAll('{ep}', '$episode')
              .replaceAll('{name}', s.siteName),
          episodeTotal: episodeCount(s, season: sn));
    }
  }
  String two(int n) => n.toString().padLeft(2, '0');
  final epUrl = s.type == 'movie'
      ? '${s.origin}/watch/$tt'
      : '${s.origin}/series/$tt/s-${two(sn)}/ep-${two(episode)}';
  const initJs = r'''(function(){try{var p=window.__PA_PLAY__;if(!p||!p.streams)return;var out=[];for(var i=0;i<p.streams.length;i++){var x=p.streams[i];if(x&&x.m3u8_url)out.push({id:x.id,url:x.m3u8_url,langs:(x.languages||[]).map(function(l){return l.name||l.code||''}),quals:(x.qualities||[]).map(function(q){return q.slug||q.label||''})});}if(!out.length)return;var d=document.getElementById('hdplayOut');if(!d){d=document.createElement('div');d.id='hdplayOut';(document.body||document.documentElement).appendChild(d);}d.textContent='hdplayReady:'+JSON.stringify({rv:p.rv||[],streams:out});}catch(e){}})()''';
  final html = await nativeHiddenPage(epUrl,
          waitFor: 'hdplayReady:', timeoutSec: 16, initJs: initJs)
      .timeout(const Duration(seconds: 24), onTimeout: () => null)
      .catchError((Object _) => null);
  if (html == null || html.isEmpty) return null;
  // Primary hosts that 403'd every VM probe in collection; the
  // reserve swap of the same /range/ path played. Demote, never
  // drop: the phone line may differ and auto-next still has it.
  const blockedHosts = {'gothamnet.vip', 'furiosamedia.vip', 'neopulse.vip'};
  final options = <StreamOption>[];
  void seat(String url, String label, int quality, bool reserve) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty || !isDirectStreamUrl(url)) return;
    if (options.any((o) => o.url == url)) return;
    options.add(StreamOption(
        label: reserve ? '$label · Reserve' : label,
        url: url,
        quality: quality,
        server: 'HDPlay4u',
        referer: epUrl,
        episode: s.type == 'movie' ? 0 : episode,
        season: s.type == 'movie' ? 0 : sn));
  }

  var parsed = false;
  final marker = html.indexOf('hdplayReady:');
  if (marker >= 0) {
    final from = html.indexOf('{', marker);
    final to = from < 0 ? -1 : html.indexOf('</div>', from);
    if (from >= 0 && to > from) {
      try {
        final data = jsonDecode(
            html.substring(from, to).replaceAll('&amp;', '&'));
        if (data is Map) {
          final rvHosts = <String>[
            for (final r in (data['rv'] is List ? data['rv'] as List : const []))
              if (Uri.tryParse('$r')?.host.isNotEmpty ?? false)
                Uri.parse('$r').host,
          ];
          for (final raw in (data['streams'] is List
              ? data['streams'] as List
              : const [])) {
            if (raw is! Map) continue;
            final url = '${raw['url'] ?? ''}';
            final uri = Uri.tryParse(url);
            if (uri == null || uri.host.isEmpty) continue;
            final langs = <String>[
              for (final l in (raw['langs'] is List ? raw['langs'] as List : const []))
                if ('$l'.trim().isNotEmpty) '$l'.trim(),
            ];
            final quals = <int>[
              for (final q
                  in (raw['quals'] is List ? raw['quals'] as List : const []))
                int.tryParse('${q}'.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0,
            ]..removeWhere((q) => q <= 0);
            // 1080p primary, then 720p, then the highest offered:
            // the label must name what will actually play after
            // _rtallySeatHighest rewrites the master to that rung.
            final quality = quals.contains(1080)
                ? 1080
                : quals.contains(720)
                    ? 720
                    : (quals.isEmpty
                        ? 0
                        : (quals..sort()).last);
            final label = [
              if (quality > 0) '${quality}p',
              if (langs.isNotEmpty) langs.join(' + '),
              'HDPlay4u',
            ].join(' · ');
            final candidates = <String>[
              url,
              for (final h in rvHosts)
                if (h != uri.host)
                  'https://$h${uri.path}'
                      '${uri.hasQuery ? '?${uri.query}' : ''}',
            ];
            // Non-blocked hosts first (primary order kept), the
            // known-403 primaries last as honest backups.
            candidates.sort((a, b) {
              final ba = blockedHosts.contains(Uri.parse(a).host) ? 1 : 0;
              final bb = blockedHosts.contains(Uri.parse(b).host) ? 1 : 0;
              return ba.compareTo(bb);
            });
            for (var i = 0; i < candidates.length; i++) {
              seat(candidates[i], label, quality, i > 0);
            }
            parsed = options.isNotEmpty;
          }
        }
      } catch (_) {
        // Marker JSON unreadable: range-token fallback below.
      }
    }
  }
  if (!parsed) {
    // Player DOM may carry the unsealed /range/ URL directly even
    // when the marker div did not survive serialization.
    for (final m in RegExp(
        r'https://[A-Za-z0-9.-]+/range/[A-Za-z0-9_-]{40,}(\.[a-z0-9]{2,5})?')
        .allMatches(html)) {
      seat(m.group(0)!, 'HDPlay4u', 0, options.isNotEmpty);
      if (options.length >= 4) break;
    }
  }
  if (options.isEmpty) return null;
  // Collapse reserve hosts to ONE row per stream family:
  // primary + rv[] hosts share the /range/<token> path, and
  // seating all 4 made Source show HDPlay4u x4 and the
  // player fail each corpse separately (~72s of black).
  // Probe the family in parallel (bounded), seat the best
  // (green > yellow > checking > red, non-blocked order
  // kept), keep the rest as internal reserves emitted only
  // if the seated row later probes proven-dead.
  final families = <String, List<StreamOption>>{};
  for (final o in options) {
    (families[streamFamilyKey('hdplay4u', o)] ??= []).add(o);
  }
  final collapsed = <StreamOption>[];
  await Future.wait([
    for (final family in families.values)
      () async {
        if (family.length == 1) {
          collapsed.add(family.first);
          return;
        }
        final statuses = await Future.wait([
          for (final o in family)
            probeStreamUrl(o.url,
                referer: o.referer,
                deadline: const Duration(seconds: 6)),
        ]);
        var bestAt = 0;
        for (var i = 0; i < family.length; i++) {
          family[i].status = statuses[i];
          family[i].probeAttempts++;
          int rank(int st) => st == 2
              ? 0
              : st == 1
                  ? 1
                  : st == -1
                      ? 2
                      : 3;
          if (rank(statuses[i]) < rank(statuses[bestAt])) bestAt = i;
        }
        final best = family[bestAt];
        best.label = best.label.replaceAll(' · Reserve', '');
        best.reserves = [
          for (var i = 0; i < family.length; i++)
            if (i != bestAt) family[i].url,
        ];
        collapsed.add(best);
      }(),
  ]);
  options
    ..clear()
    ..addAll(collapsed);
  // Seat the proven 1080/720 variant playlist, not the adaptive
  // master that starts/stays low on the phone line (same seating
  // as Rtally/MoviBD/MovieLinkBD; /range/ masters included).
  final seated = await _rtallySeatHighest(options,
      probeSec: 2, variantSec: 2, maxProbe: 6);
  return ResolveOutcome(seated,
      episodeTotal: episodeCount(s, season: sn));
}

Future<ResolveOutcome> _resolveSourceDetailedInner(ShowSource s,
    {int episode = 1, int season = 0, bool allowSearchFallback = true}) async {
  final watch = Stopwatch()..start();
  bool within(int sec) => watch.elapsed < Duration(seconds: sec);
  final effSeason = season > 0 ? season : s.season;
  var spec = specOptions(s, episode: episode, season: effSeason);
  // API sources: one Worker call resolves + segment-verifies
  // server-side and returns Worker proxy options only. No
  // provider page is ever fetched by the app, no landing row
  // can seat, and an honest empty outcome auto-nexts exactly
  // like a failed website.
  if (isApiSite(s.site)) {
    return apiResolveSource(s, episode: episode, season: effSeason);
  }
  // Anime sites first through their real route (AJAX/API/data-hash/
  // wp-json watch): specOptions only builds the episode-page URL
  // and the generic landing regex finds no stream on it. Exact-spec
  // gate still applies; a failed/gated route falls through to the
  // generic spec/page flow below, hidden fallback included.
  if (const {'anix', 'animesuge', 'aniwatch', 'animedekho', 'animelok'}
      .contains(s.site)) {
    final exactGate = specEpisodeSet(s, season: effSeason);
    final gatedOut = s.type != 'movie' &&
        exactGate != null &&
        !exactGate.contains(episode);
    if (!gatedOut) {
      final anime = await _resolveAnimeOptions(s, episode, effSeason)
          // Anix chain alone measured 12.7-14.4s live and
          // AnimeSuge ~10s VM (four ~2.5s server-floor hops,
          // server-get parallel) before any landing resolve, so
          // the shared 14s cap killed both mid-chain on the
          // phone VPN and they always showed failed. Anix and
          // AnimeSuge get 26s; other anime sites keep 14s.
          .timeout(
              Duration(
                  seconds: (s.site == 'anix' || s.site == 'animesuge')
                      ? 26
                      : 14),
              onTimeout: () => const <StreamOption>[]);
      if (anime.isNotEmpty) {
        // Resolve embeds in waves of 2, stop at the first ready
        // wave: AnimeSuge/AnimeLok seat 6 embeds and resolving
        // all 6 at once spawned 6 hidden renders against the
        // native cap of 3 — the queued renders timed out at
        // 20 s and every server dropped (phone FAIL 2026-12-26,
        // .hack//Legend Of The Twilight: Anix failed, AnimeSuge
        // checking, AnimeLok failed, chain itself live-healthy
        // ~13 s VM). Remaining embeds stay as landing rows
        // behind the ready ones; Source/mini resolve them on
        // demand instead of competing with the first frame.
        final resolvedAnime = <StreamOption>[];
        var waveAt = 0;
        while (waveAt < anime.length) {
          final wave = anime.skip(waveAt).take(2).toList();
          waveAt += wave.length;
          resolvedAnime.addAll(await resolveLandingOptions(wave));
          if (resolvedAnime.any((o) => o.isReadyStream)) break;
        }
        if (resolvedAnime.any((o) => o.isReadyStream)) {
          // Order is the resolver's (Hindi/sub preference first);
          // sortOptions would bury it under quality/label order.
          return ResolveOutcome(
              [...resolvedAnime, ...anime.skip(waveAt)],
              episodeTotal: episodeCount(s, season: effSeason));
        }
        // Embeds seated but none resolved to a file yet: return
        // them as landing rows instead of falling through to
        // the generic spec/title-page flow, which re-fetched
        // the episode page and re-ran the same hidden renders
        // a second time inside the same budget. hasStream stays
        // false (landing is not ready), so auto-next still
        // races the other websites and the mini landing race
        // can still resolve these rows.
        return ResolveOutcome(anime,
            episodeTotal: episodeCount(s, season: effSeason));
      }
    }
  }
  // Kissasian/Dramacool/Kaidrama episode route (old kdResolve):
  // Kaidrama catalogue spec only carries collected episodes
  // (Running Man 790-832), so Ep 1 spec-empty must still try the
  // website episode page instead of the exact-spec gate below.
  if (const {'kissasian', 'dramacool', 'kaidrama'}.contains(s.site) &&
      s.type != 'movie' &&
      !(s.site == 'kaidrama' && spec.any((o) => o.isPlayable))) {
    final drama = await _resolveDramaEpisode(s, episode, effSeason)
        .timeout(const Duration(seconds: 26), onTimeout: () => null)
        .catchError((Object _) => null);
    if (drama != null) return drama;
  }
  // HDPlay4u sealed-stream route: hidden-page unseal of the
  // exact movie/episode page. A null outcome (page unreachable /
  // marker absent) falls through to the generic flow below.
  if (s.site == 'hdplay4u') {
    final hd = await _resolveHdplay(s, episode, effSeason)
        .timeout(const Duration(seconds: 28), onTimeout: () => null)
        .catchError((Object _) => null);
    if (hd != null) return hd;
  }
  // Catalogue spec servers are often embed pages, not files (Rtally
  // Vidara/LuluVid/FileMoon…): resolve each to its actual stream
  // before anything reaches the player. One that will not resolve
  // is dropped and resolution falls through to the title page /
  // search fallback / UI auto-next source — landing HTML never
  // plays (Hope ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED).
  var droppedLanding = false;
  // Rtally both-rows (embed + download, 10,137 titles): the
  // download file is extracted in parallel with the embed resolve
  // and merged into the queue for auto-next/best quality, instead
  // of the embed early-return skipping it forever. Title-page
  // download buttons/RSC mirrors join the catalogue dlq rows.
  final rtallyDl = s.site == 'rtally' &&
      spec.any((o) => o.isDownload && !o.isDirect);
  Future<List<StreamOption>>? rtallyDlFuture;
  // Partial seating: proven download files + title-page SR
  // landing rows update this as they arrive, so a caller
  // timeout returns what already seated instead of discarding
  // the whole leg (all-links phone FAIL: slow page/chain ate
  // every extra server).
  var rtallyPartial = <StreamOption>[];
  if (rtallyDl) {
    rtallyDlFuture = () async {
      // Catalogue packs resolve IMMEDIATELY, in parallel with the
      // title-page fetch: page-first serialised up to 10s before
      // the 1080p chain even started, so the caller's merge wait
      // expired and only a low embed played (phone FAIL again).
      final sw = Stopwatch()..start();
      final specDl = resolveDownloadOptions(spec, s, budgetSec: 10, episode: episode)
          .catchError((Object _) => const <StreamOption>[]);
      var extras = const <StreamOption>[];
      try {
        final page = await _fetchPage(s.pageUrl, '${s.origin}/',
                attempts: 1)
            .timeout(const Duration(seconds: 6),
                onTimeout: () => const FetchOutcome(null, 'timeout', 0));
        if (page.ok) {
          final seen = spec.map((o) => o.url).toSet();
          extras = [
            for (final o in extractOptions(page.text!, s,
                episode: episode, season: effSeason))
              if (seen.add(o.url)) o
          ];
        }
      } catch (_) {
        // Catalogue dlq rows still resolve without the page.
      }
      // Title-page SR servers not in the catalogue spec (RSC
      // abyss/filemoon/lulu/vidara/streamorigin ids) join as
      // yellow landing rows: extras used to feed ONLY the
      // download resolver, so a spec subset early-returned and
      // the site's other servers never reached Source. Seat
      // them BEFORE awaiting the download chains: the page is
      // already here, a hung chain must not hold them hostage
      // past the caller's wait.
      final landingExtras = extras.where((o) => o.isLanding).toList();
      List<StreamOption> withLanding(List<StreamOption> rows) {
        final seen = rows.map((o) => o.url).toSet();
        final out = [
          ...rows,
          for (final o in landingExtras) if (seen.add(o.url)) o
        ];
        rtallyPartial = out;
        return out;
      }

      if (landingExtras.isNotEmpty) withLanding(rtallyPartial);
      final base = await specDl;
      withLanding(base);

      if (!extras.any((o) => o.isDownload && !o.isDirect)) {
        return withLanding(base);
      }
      final leftX = 10 - sw.elapsed.inSeconds;
      if (leftX < 3) return withLanding(base);
      final extra = await resolveDownloadOptions(extras, s,
              budgetSec: leftX)
          .timeout(Duration(seconds: leftX),
              onTimeout: () => const <StreamOption>[])
          .catchError((Object _) => const <StreamOption>[]);
      final seen = base.map((o) => o.url).toSet();
      return withLanding(
          [...base, for (final o in extra) if (seen.add(o.url)) o]);
    }()
        .timeout(const Duration(seconds: 30),
            onTimeout: () => rtallyPartial)
        .catchError((Object _) => rtallyPartial);
  }
  // MLBD excluded: its spec file may be the 720p FSL while the
  // pack chain holds 1080p — the page/host resolve below is the
  // primary-quality route and must still run in the background.
  if (spec.any((o) => o.isPlayable) &&
      s.site != 'movibd' &&
      s.site != 'movielinkbd') {
    final before = spec.length;
    if (s.site == 'rtally' && rtallyDlFuture != null) {
      // Embed resolve and download-file resolve in PARALLEL with
      // one bounded wait: sequential embed (up to 16s) + file
      // (14s) outran the UI's 16s source cap, the whole outcome
      // was discarded, and only a low embed ever played.
      final both = await Future.wait([
        // Partial deadline + keepLanding: resolved servers seat,
        // unresolved SR rows stay yellow for background resolve,
        // instead of the old 10s timeout discarding every embed.
        resolveLandingOptions(spec, deadlineSec: 9, keepLanding: true),
        rtallyDlFuture.timeout(const Duration(seconds: 11),
            onTimeout: () => rtallyPartial),
      ]);
      spec = both[0];
      droppedLanding = spec.length < before ||
          (!spec.any((o) => o.isReadyStream) &&
              spec.any((o) => o.isLanding));
      final byUrl = <String, StreamOption>{
        for (final o in spec) o.url: o,
      };
      for (final o in both[1]) {
        byUrl[o.url] = o;
      }
      if (byUrl.values.any((o) => o.isReadyStream)) {
        return ResolveOutcome(
            await _rtallySeatHighest(byUrl.values.toList(),
                probeSec: 2, variantSec: 2, maxProbe: 6),
            episodeTotal: episodeCount(s, season: effSeason));
      }
    } else {
      spec = s.site == 'rtally'
          ? await resolveLandingOptions(spec,
              deadlineSec: 10, keepLanding: true)
          : await resolveLandingOptions(spec);
      droppedLanding = spec.length < before ||
          (s.site == 'rtally' &&
              !spec.any((o) => o.isReadyStream) &&
              spec.any((o) => o.isLanding));
      if (spec.any((o) => o.isReadyStream)) {
        return ResolveOutcome(
            s.site == 'rtally'
                ? await _rtallySeatHighest(spec,
                    probeSec: 2, variantSec: 2, maxProbe: 6)
                : spec,
            episodeTotal: episodeCount(s, season: effSeason));
      }
    }
  }
  // Exact-spec gate: the catalogue proves which episodes this site
  // has; asking for one it does not have must not fetch the page and
  // surface an unnumbered (wrong-episode) stream.
  final exact = specEpisodeSet(s, season: effSeason);
  if (s.type != 'movie' &&
      exact != null &&
      !exact.contains(episode) &&
      spec.isEmpty) {
    return ResolveOutcome(const [],
        note: tr('Ep {ep} is not on {name} per the catalogue.').replaceAll('{ep}', '$episode').replaceAll('{name}', s.siteName),
        episodeTotal: episodeCount(s, season: effSeason));
  }
  // Catalogue pack rows (KatDrama kdlinks, Cinedoze /links/,
  // ToonWorld): start extracting their direct file now, in
  // parallel with the title-page fetch, instead of after it.
  final specDlFuture = spec.any((o) => o.isDownload && !o.isDirect) &&
          (!spec.any((o) => o.isReadyStream) || s.site == 'rtally')
      ? (rtallyDlFuture ??
          resolveDownloadOptions(spec, s, episode: episode)
              .catchError((Object _) => const <StreamOption>[]))
      : null;
  var pageUrl = s.pageUrl;
  var outcome = await _fetchPage(pageUrl, '${s.origin}/');
  var usedSearchFallback = false;
  List<StreamOption> found = const [];
  var discovered = 0;
  // A search-only source (Deepto static row / MLSBD backup) carries
  // the site search URL as its pageUrl. Extracting servers from
  // that page could surface a DIFFERENT title's embed; a search
  // page may only yield an exact-title link (fallback below reuses
  // this fetch instead of refetching the same search).
  final searchPath = _siteSearchPath[s.site];
  final isSearchPage = searchPath != null &&
      s.origin.isNotEmpty &&
      pageUrl.startsWith('${s.origin}$searchPath');
  if (outcome.ok && !isSearchPage) {
    discovered = discoveredEpisodeTotal(outcome.text!, s, season: effSeason);
    found =
        extractOptions(outcome.text!, s, episode: episode, season: effSeason);
    // Deepto series page without a direct manifest: follow the exact
    // Ep N route once (old dpDlGroups episode routes) and extract
    // from that page. The episode page itself is never a "stream".
    if (found.isEmpty && s.site == 'deeptoplay' && s.type != 'movie') {
      final text = outcome.text!.replaceAll(r'\/', '/');
      RegExpMatch? epRoute;
      // Only this title's own episode route: the first Ep N route
      // on the page may be a related title's, and following it
      // offered that title's stream here.
      final ownPath = Uri.tryParse(s.pageUrl)?.path ?? '';
      final ownParts =
          ownPath.split('/').where((x) => x.isNotEmpty).toList();
      final ownSlug =
          ownPath.startsWith('/search') || ownParts.isEmpty ? '' : ownParts.last;
      final titleSlug = showNorm(s.title)
          .replaceAll(' ', '-')
          .replaceAll(RegExp(r'-(season-\d{1,2}|s\d{1,2})$'), '');
      for (final m in RegExp(
              r'(/[^"\s<>]*?/episode/([^/"\s<>]+)-episode-(\d+)/?)')
          .allMatches(text)) {
        if ((int.tryParse(m.group(3)!) ?? -1) != episode) continue;
        final base = (m.group(2) ?? '')
            .replaceAll(RegExp(r'-(season-\d{1,2}|s\d{1,2})$'), '');
        if ((ownPath.isNotEmpty &&
                (m.group(1) ?? '').startsWith('$ownPath/episode/')) ||
            (base.isNotEmpty && (base == ownSlug || base == titleSlug))) {
          epRoute = m;
          break;
        }
      }
      if (epRoute != null) {
        final epUrl = '${s.origin}${epRoute.group(1)}';
        final epOutcome = await _fetchPage(epUrl, pageUrl, attempts: 1)
            .timeout(const Duration(seconds: 10),
                onTimeout: () => const FetchOutcome(null, 'timeout', 0));
        if (epOutcome.ok) {
          found = extractOptions(epOutcome.text!, s,
              episode: episode, season: effSeason);
          if (found.isEmpty) outcome = epOutcome;
        }
      }
    }
  }
  // MovieLinkBD mirror + Worker downloads (old mlSearch mirror
  // f8vqrr.movielinkbd.de, mlCatDownloads Worker route): the
  // catalogue host being blocked/empty must not dead-end a title
  // the mirror or the Worker's download list serves.
  if (s.site == 'movielinkbd' && found.isEmpty && within(14)) {
    final pageUri = Uri.tryParse(pageUrl);
    if (pageUri != null && pageUri.host != 'f8vqrr.movielinkbd.de') {
      final mirrorUrl =
          'https://f8vqrr.movielinkbd.de${pageUri.path}${pageUri.hasQuery ? '?${pageUri.query}' : ''}';
      final mirror = await _fetchPage(mirrorUrl, '${s.origin}/', attempts: 1)
          .timeout(const Duration(seconds: 10),
              onTimeout: () => const FetchOutcome(null, 'timeout', 0));
      if (mirror.ok) {
        final mirrorFound = extractOptions(mirror.text!, s,
            episode: episode, season: effSeason);
        if (mirrorFound.isNotEmpty) {
          found = mirrorFound;
          outcome = mirror;
          pageUrl = mirrorUrl;
          discovered =
              discoveredEpisodeTotal(mirror.text!, s, season: effSeason);
        }
      }
    }
  }
  if (s.site == 'movielinkbd' && found.isEmpty && within(14)) {
    final workerFound = await _mlbdWorkerDownloads(s,
        episode: episode, season: effSeason);
    if (workerFound.isNotEmpty) found = workerFound;
  }
  if (found.isEmpty &&
      // Search detour only inside the time budget; a search-only
      // source's exact-title follow is essential and always runs.
      (within(14) || isSearchPage) &&
      // A search-only source's exact-title follow is the source
      // itself, not an optional detour: auto-next passes
      // allowSearchFallback:false and must still reach MLSBD/Deepto
      // search rows, or that backup could never play.
      (allowSearchFallback || isSearchPage) &&
      (spec.isEmpty || droppedLanding) &&
      !spec.any((o) => o.isReadyStream)) {
    // Title page gone/blocked/empty, or every catalogue embed failed
    // to resolve to a file: old search pattern, exact title only.
    // Skipped when a spec pack already exists and nothing was
    // dropped (KatDrama pack stays primary; a search detour must
    // not delay it).
    final path = _siteSearchPath[s.site];
    if (path != null && s.origin.isNotEmpty) {
      final searchUrl =
          '${s.origin}$path${Uri.encodeQueryComponent(s.title)}';
      // Search-only source: pageUrl IS the search page and outcome
      // already holds it; follow its exact-title link directly.
      if (isSearchPage && outcome.ok) {
        final link = exactTitleLink(outcome.text!, s);
        if (link != null) {
          final retry = await _fetchPage(link, pageUrl, attempts: 1)
              .timeout(const Duration(seconds: 12),
                  onTimeout: () => const FetchOutcome(null, 'timeout', 0));
          if (retry.ok) {
            final retryFound = extractOptions(retry.text!, s,
                episode: episode, season: effSeason);
            if (retryFound.isNotEmpty) {
              found = retryFound;
              pageUrl = link;
              usedSearchFallback = true;
              discovered =
                  discoveredEpisodeTotal(retry.text!, s, season: effSeason);
            }
          }
        }
      } else if (searchUrl != pageUrl) {
        final searchOutcome =
            await _fetchPage(searchUrl, '${s.origin}/', attempts: 1)
                .timeout(const Duration(seconds: 8),
                    onTimeout: () =>
                        const FetchOutcome(null, 'timeout', 0));
        if (searchOutcome.ok) {
          final link = exactTitleLink(searchOutcome.text!, s);
          if (link != null) {
            final retry = await _fetchPage(link, searchUrl, attempts: 1)
                .timeout(const Duration(seconds: 8),
                    onTimeout: () =>
                        const FetchOutcome(null, 'timeout', 0));
            if (retry.ok) {
              final retryFound = extractOptions(retry.text!, s,
                  episode: episode, season: effSeason);
              if (retryFound.isNotEmpty) {
                found = retryFound;
                pageUrl = link;
                usedSearchFallback = true;
                discovered =
                    discoveredEpisodeTotal(retry.text!, s, season: effSeason);
              }
            }
          }
        }
      }
    }
  }
  // Title-page iframe/watch rows are landing pages too: resolve to
  // the actual file or drop, same as catalogue embeds above. Past
  // the budget, direct rows still show; landing rows drop rather
  // than holding the whole server list hostage.
  // MoviBD: Watch Online (Drivecloud landing) and the download
  // cards resolve in PARALLEL with one bounded wait. Sequential
  // landing (up to 16s) + download batches (28/30s budget) outran
  // the UI's 16s source cap, the outcome was discarded, and only
  // spec download packs remained — no play (phone FAIL
  // 2026-12-26, live chain itself PASS). Whichever leg proves a
  // file seats; a timed-out leg never discards the other.
  List<StreamOption>? movibdDlStreams;
  List<StreamOption> foundResolved;
  if ((s.site == 'movibd' || s.site == 'movielinkbd') && found.isNotEmpty) {
    // Watch Online is the low fallback (live 720p file); the
    // download cards hold 1080p, so they get the budget up to
    // 15s of the UI's 16s cap, Watch only 8s.
    // Inside the UI 16s cap with slack: the old 8s floor let a
    // slow title page push the leg past the cap, the whole
    // outcome was discarded and only the low Watch file (or a
    // spec row) played. Partial rows return, never discarded.
    // MoviBD (Selfie phone 2026-12-26, only 480+1080 cards):
    // a slow title page shrank dlSec below the single 1080
    // chain's token+worker floor (~6.6s), the chain timed out,
    // the 480 fallback was budget-gated off, the Watch row
    // dropped on its 8s cap — MoviBD was in Where but never
    // in Source. MoviBD gets a 9s floor and budget to 15s
    // elapsed (pre-resolve cap is 26s; a primary 16s timeout
    // still leaves the shared resolve to seat via pre-resolve),
    // plus 9s caller slack for the low fallback leg. The
    // unresolved Watch embed stays a yellow landing row
    // (keepLanding, like Rtally) for background/on-tap resolve
    // instead of vanishing. MLBD keeps the old numbers exactly.
    final isMovibd = s.site == 'movibd';
    // MLBD chain measured title 7.6-10.4s + /file/ 3.1s +
    // FSL 3.0s + verify 3-4s: a 13s-elapsed budget after a
    // slow title page left 3-5s and the healthy FSL file
    // never seated. MLBD gets the MoviBD-style floor and a
    // 20s-elapsed bound (pre-resolve cap 26s seats it via
    // the shared resolve + tail even past the primary cap).
    final dlBudget = (isMovibd ? 15 : 20) - watch.elapsed.inSeconds;
    final dlFloor = 9;
    var dlSec = dlBudget < dlFloor ? dlFloor : dlBudget;
    // MoviBD all-links budget (phone FAIL 2026-12-26): dlSec was
    // capped at 15s elapsed, so batch 1 (8s chains) ate the
    // whole budget and cards 5-8 never raced — the batch loop
    // breaks at budget-2. The legs already end by 22s elapsed
    // (legLeft below); give the download leg that full bound
    // minus the 2s tail reserve instead of the 15s cap.
    if (isMovibd) {
      final full = 22 - watch.elapsed.inSeconds - 2;
      if (full > dlSec) dlSec = full;
    }
    // MoviBD total bound (Part 2 recheck 2026-12-26): the 9s
    // floor + 9s fallback slack let a slow title page push
    // the legs past the 26s pre-resolve cap, and Future.wait
    // discarded the whole outcome — Watch row included.
    // Both legs now end by 22s elapsed (tail reserve for
    // spec/seatHighest), whichever leg proved a file seats,
    // and dlSec shrinks so batch+fallback fits the bound
    // instead of being cut mid-fallback. MLBD unchanged.
    final legLeft = 22 - watch.elapsed.inSeconds;
    // All-links: every card (480 included) races inside this
    // one resolver with partial return at the budget edge, so
    // the old 9s low-fallback reserve only starved the chains
    // (dlSec 7 on a 6s page). Reserve 2s tail instead; both
    // legs still end by 22s elapsed. MLBD unchanged.
    if (isMovibd && dlSec > legLeft - 2) {
      dlSec = legLeft - 2 < 2 ? 2 : legLeft - 2;
    }
    final watchSec = legLeft < 1 ? 1 : (legLeft > 8 ? 8 : legLeft);
    final dlWait = isMovibd ? (legLeft < 1 ? 1 : legLeft) : dlSec;
    final both = await Future.wait([
      isMovibd
          ? resolveLandingOptions(found,
              deadlineSec: watchSec, keepLanding: true, episode: episode)
          : resolveLandingOptions(found, episode: episode)
              .timeout(const Duration(seconds: 8),
              onTimeout: () =>
                  found.where((o) => o.isDownload || o.isDirect).toList()),
      resolveDownloadOptions(found, s, budgetSec: dlSec)
          .timeout(Duration(seconds: dlWait),
              onTimeout: () => const <StreamOption>[])
          .catchError((Object _) => const <StreamOption>[]),
    ]);
    foundResolved = both[0];
    movibdDlStreams = both[1];
  } else {
    // Rtally title-page servers: partial deadline inside the
    // UI 16s cap (seatHighest still needs its probe slice) and
    // unresolved SR rows kept yellow, same as the spec path.
    final rtallyLeft = 13 - watch.elapsed.inSeconds;
    foundResolved = s.site == 'rtally'
        ? await resolveLandingOptions(found,
            deadlineSec: rtallyLeft < 2 ? 2 : rtallyLeft,
            keepLanding: true,
            episode: episode)
        : within(animeSites.contains(s.site) ? 40 : 20)
            ? await resolveLandingOptions(found, episode: episode)
            : found.where((o) => o.isDownload || o.isDirect).toList();
  }
  if (foundResolved.length < found.length) droppedLanding = true;
  final seenUrls = <String>{};
  var merged = sortOptions([
    for (final o in [...spec, ...foundResolved])
      if (seenUrls.add(o.url)) o,
  ]);
  // Download pack/host -> direct stream (MLBD FSL, hubcloud, ...):
  // always for MovieLinkBD (its file IS the primary stream, old
  // mlRace), and for any site left with no watch stream. Site up
  // => video must come; "download pack only" is the last resort,
  // not the answer while a host page holds a playable file.
  final hadStream = merged.any((o) => o.isReadyStream);
  var usedDownloadHost = false;
  if ((movibdDlStreams != null ||
          within(s.site == 'movibd' ? 28 : s.site == 'movielinkbd' ? 15 : 24)) &&
      merged.any((o) => o.isDownload) &&
      // Rtally extraction already runs as specDlFuture (catalogue
      // + title-page rows); re-resolving merged here only repeats
      // signed-URL chains that cannot cache.
      !(s.site == 'rtally' && specDlFuture != null) &&
      // MoviBD Watch Online is one Drivecloud quality; its
      // download cards hold the other qualities (1080p etc.), so
      // extract them even when the watch stream already plays.
      (!hadStream ||
          s.site == 'movielinkbd' ||
          s.site == 'rtally' ||
          s.site == 'movibd')) {
    // MLBD: finish inside the UI's 16s primary cap; a 22s
    // budget let the UI discard the outcome and play low.
    // MoviBD bound 22s elapsed like the parallel legs above:
    // 30s outran the 26s pre-resolve cap and discarded the
    // outcome whole. Other sites keep their numbers exactly.
    final remaining = (s.site == 'movibd'
            ? 22
            : s.site == 'movielinkbd'
                ? 22
                : 22) -
        watch.elapsed.inSeconds;
    final hostSec = s.site == 'movibd'
        ? (remaining < 1 ? 1 : remaining)
        : (remaining < 4 ? 4 : remaining);
    // MoviBD download cards already resolved in parallel above;
    // re-resolving merged would repeat the signed-URL chains.
    final dlStreams = movibdDlStreams ??
        await resolveDownloadOptions(merged, s, budgetSec: hostSec, episode: episode)
            .timeout(Duration(seconds: hostSec),
                onTimeout: () => const <StreamOption>[])
            .catchError((Object _) => const <StreamOption>[]);
    if (dlStreams.isNotEmpty) {
      usedDownloadHost = true;
      merged = sortOptions([
        for (final o in [...dlStreams, ...merged])
          if (seenUrls.add(o.url) || dlStreams.contains(o)) o,
      ]);
      // Dedupe by URL keeping the stream row over a same-URL pack.
      final byUrl = <String, StreamOption>{};
      for (final o in merged) {
        final prev = byUrl[o.url];
        if (prev == null || (!prev.isPlayable && o.isPlayable)) {
          byUrl[o.url] = o;
        }
      }
      merged = sortOptions(byUrl.values.toList());
    }
  }
  if (specDlFuture != null &&
      (!merged.any((o) => o.isReadyStream) || s.site == 'rtally')) {
    // MoviBD tail inside the 26s pre-resolve cap too.
    final specLeft = 25 - watch.elapsed.inSeconds;
    final specStreams = await specDlFuture.timeout(
        Duration(
            seconds: s.site == 'rtally'
                ? 16
                : s.site == 'movibd'
                    ? (specLeft < 0 ? 0 : (specLeft > 6 ? 6 : specLeft))
                    : 6),
        onTimeout: () =>
            s.site == 'rtally' ? rtallyPartial : const <StreamOption>[]);
    if (specStreams.isNotEmpty) {
      usedDownloadHost = true;
      final byUrl = <String, StreamOption>{
        for (final o in merged) o.url: o,
      };
      for (final o in specStreams) {
        byUrl[o.url] = o;
      }
      merged = sortOptions(byUrl.values.toList());
    }
  }
  final catalogueTotal = episodeCount(s, season: effSeason);
  final total = discovered > catalogueTotal ? discovered : catalogueTotal;
  if (s.site == 'movibd' && merged.isEmpty) {
    // No Watch Online and no extracted link: the title page itself is
    // the download-section entry (opened in browser, never player).
    return ResolveOutcome(
        [
          StreamOption(
              label: 'Download page · MoviBD',
              url: s.pageUrl,
              server: 'MoviBD',
              referer: s.origin,
              isDownload: true,
              season: s.season),
        ],
        note: fetchErrorNote(outcome.error, s.siteName),
        episodeTotal: total);
  }
  if ((s.site == 'rtally' ||
          s.site == 'movibd' ||
          s.site == 'movielinkbd') &&
      merged.any((o) => o.isReadyStream)) {
    // Seat the best HLS variant (not the adaptive master that
    // starts/stays at 720P) and sort quality-first, inside the
    // UI 16s cap: probe budget shrinks with elapsed time and
    // at zero the rows still return quality-sorted, unprobed
    // and honestly yellow, instead of being discarded whole.
    final left = 15 - watch.elapsed.inSeconds;
    merged = await _rtallySeatHighest(merged,
        probeSec: left >= 4 ? 2 : left >= 2 ? 1 : 0,
        variantSec: left >= 4 ? 2 : left >= 2 ? 1 : 0,
        maxProbe: 6);
  }
  var note = '';
  if (merged.isEmpty) {
    note = droppedLanding
        ? tr('No direct stream could be extracted from the {name} server page. See another source.').replaceAll('{name}', s.siteName)
        : outcome.ok
            ? (s.site == 'deeptoplay'
                ? tr('No direct stream found on Deepto Play (may be VIP/login). Open it from Where to watch.')
                : tr('No server for Ep {ep} on the {name} page.').replaceAll('{ep}', '$episode').replaceAll('{name}', s.siteName))
            : fetchErrorNote(outcome.error, s.siteName);
  } else if (!merged.any((o) => o.isReadyStream)) {
    note = outcome.ok
        ? tr('Only a download pack was found on {name}, no direct stream.').replaceAll('{name}', s.siteName)
        : tr('{note} A download pack is available.').replaceAll('{note}', fetchErrorNote(outcome.error, s.siteName));
  } else if (usedDownloadHost && !hadStream) {
    note = tr('No watch server on {name}, will play the direct file.')
        .replaceAll('{name}', s.siteName);
  } else if (usedSearchFallback) {
    note = tr('The old {name} page did not work, the exact title page was taken from search.').replaceAll('{name}', s.siteName);
  }
  return ResolveOutcome(merged, note: note, episodeTotal: total);
}

Future<List<StreamOption>> resolveSource(ShowSource s,
        {int episode = 1}) async =>
    (await resolveSourceDetailed(s, episode: episode)).options;

// ---------------------------------------------------------------------------
// Deepto Play live catalogue (part 14) + TMDB provider fallback (part 26)
// ---------------------------------------------------------------------------

/// Old build-91 DP_ARCH / DP_LISTS endpoints on api.deeptoplay.com.
/// Bounded port: first page of each archive/list in parallel, then at
/// most 2 `next` pages per endpoint (old code allowed 40 pages x 6
/// archives = 255 requests; that is not repeated on a phone tap).
const List<String> _deeptoArchives = [
  'series', 'films', 'drama', 'micro-drama', 'originals', 'movies',
];
const List<String> _deeptoLists = [
  'deeptoplay-top-10', 'deeptoplay-dubbed-series', 'deepto-originals',
];

List<ShowSource>? _deeptoLiveCache;
DateTime? _deeptoLiveAt;
DateTime? _deeptoLiveNegativeAt;
Future<List<ShowSource>>? _deeptoLiveInFlight;

/// Live Deepto titles as sources (exact route, own poster,
/// total_episodes in spec). Empty on failure — the static 121 stay.
/// Session cache 1h, negative cache 10 min (old DP_CAT_NEG rule).
Future<List<ShowSource>> fetchDeeptoLiveSources() async {
  final now = DateTime.now();
  if (_deeptoLiveCache != null &&
      _deeptoLiveAt != null &&
      now.difference(_deeptoLiveAt!) < const Duration(hours: 1)) {
    return _deeptoLiveCache!;
  }
  if (_deeptoLiveNegativeAt != null &&
      now.difference(_deeptoLiveNegativeAt!) <
          const Duration(minutes: 10)) {
    return const [];
  }
  // One in-flight load shared by every caller: re-entering the
  // platform page used to fire a second 9-endpoint fan-out.
  final inFlight = _deeptoLiveInFlight;
  if (inFlight != null) return inFlight;
  final job = _fetchDeeptoLiveSourcesInner(now);
  _deeptoLiveInFlight = job;
  try {
    return await job;
  } finally {
    if (identical(_deeptoLiveInFlight, job)) _deeptoLiveInFlight = null;
  }
}

Future<List<ShowSource>> _fetchDeeptoLiveSourcesInner(DateTime now) async {
  Future<List<dynamic>> page(String firstUrl) async {
    final items = <dynamic>[];
    String? url = firstUrl;
    for (var i = 0; i < 3 && url != null; i++) {
      final out = await fetchTextDetailed(url,
          referer: 'https://www.deeptoplay.com/');
      if (!out.ok) break;
      dynamic data;
      try {
        data = jsonDecode(out.text!);
      } catch (_) {
        break;
      }
      final result = data is Map ? data['result'] : null;
      final inner = result is Map ? result['data'] : null;
      if (inner is! Map) break;
      final list = inner['data'];
      if (list is List) items.addAll(list);
      final links = inner['links'];
      final next = links is Map ? links['next'] : null;
      url = next is String && next.startsWith('https://api.deeptoplay.com/')
          ? next
          : null;
    }
    return items;
  }

  final jobs = await Future.wait([
    for (final a in _deeptoArchives)
      page('https://api.deeptoplay.com/v1/archive/$a'),
    for (final l in _deeptoLists)
      page('https://api.deeptoplay.com/v1/lists/$l'),
  ]).timeout(const Duration(seconds: 25), onTimeout: () => []);
  final seenRoutes = <String>{};
  final out = <ShowSource>[];
  for (final job in jobs) {
    for (final raw in job) {
      if (raw is! Map) continue;
      // Map/List title/route stringified to "{...}" junk cards.
      final title = _titleOf(raw['title'])
          .replaceAll('&amp;', '&')
          .replaceAll('&#39;', "'")
          .replaceAll('&quot;', '"')
          .trim();
      var route = _titleOf(raw['route_uri']).trim();
      // route_uri is a path in the known shape; a full Deepto URL for
      // the same route must not drop the title.
      final routeUri = Uri.tryParse(route);
      if (routeUri != null &&
          (routeUri.host == 'www.deeptoplay.com' ||
              routeUri.host == 'deeptoplay.com')) {
        route = routeUri.path;
      }
      // '//host/x' or a backslash route is not a Deepto path.
      if (title.isEmpty ||
          !route.startsWith('/') ||
          route.startsWith('//') ||
          route.contains('\\')) {
        continue;
      }
      // Query/fragment are not part of the route identity: the
      // same title with ?ref=... was a second card.
      route = route.split('#').first.split('?').first;
      // Trailing-slash twins are one title, not two cards.
      final routeKey =
          route.length > 1 && route.endsWith('/') ? route.substring(0, route.length - 1) : route;
      if (!seenRoutes.add(routeKey)) continue;
      final posterRaw =
          raw['poster'] ?? raw['thumbnail'] ?? raw['tv_cover'];
      // Poster may arrive as {url|src|path: ...} instead of a string;
      // dropping the whole title over that shape loses a playable
      // Deepto source. Own poster only, never a substitute site's.
      var poster = posterRaw is String
          ? posterRaw.trim()
          : posterRaw is Map
              ? _titleOf(posterRaw['url'] ??
                      posterRaw['src'] ??
                      posterRaw['path'] ??
                      '')
                  .trim()
              : '';
      // Own poster may be protocol-relative or site-relative; that
      // is still Deepto's own thumbnail, not a reason to drop the
      // whole title (badPoster alone rejected both shapes).
      if (poster.startsWith('//')) poster = 'https:$poster';
      if (poster.startsWith('/') && !poster.startsWith('//')) {
        poster = 'https://www.deeptoplay.com$poster';
      }
      poster = Uri.encodeFull(poster);
      if (badPoster(poster)) continue; // old dpSectionList poster rule
      final epsRaw = _i(raw['total_episodes']);
      final eps = (epsRaw >= 1 && epsRaw <= 2000) ? epsRaw : 0;
      final yearRaw = raw['year'] ?? raw['release_year'] ?? '';
      out.add(ShowSource(
        site: 'deeptoplay',
        title: title,
        // Junk/future years (2099) blank like catalogue years.
        year: _yearOf(yearRaw),
        // Static rows prove /documentary/ is a film-type row; live
        // documentary routes used to get an episode selector.
        type: RegExp(r'/(films?|movies?|documentary)/').hasMatch(route)
            ? 'movie'
            : 'tv',
        hasVideo: true, // exact route from Deepto's own API
        pageUrl: 'https://www.deeptoplay.com$route',
        poster: poster,
        dub: false,
        season: seasonOfTitle(title),
        spec: eps > 0 ? 'eps:$eps' : '',
        meta: '',
        langs: 'bn',
      ));
      if (out.length >= 600) break;
    }
    if (out.length >= 600) break;
  }
  if (out.isEmpty) {
    _deeptoLiveNegativeAt = now;
    return const [];
  }
  _deeptoLiveCache = out;
  _deeptoLiveAt = now;
  return out;
}

/// TMDB provider fallback for 0-row platforms (part 26, old
/// ottProviders/ottResolve/ottQuery): resolve the platform to a TMDB
/// watch-provider (exact normalised name or old OTT_ALIAS spelling)
/// or an exact-name company, then discover movie+tv by popularity.
/// Items carry NO sources — they are a provider list, not a playable
/// claim; tapping one searches the catalogue for a real source.
/// Adult platforms never come here (caller gates them out).
const Map<String, List<String>> _providerAliases = {
  'altt': ['altbalaji'],
  'airtelxstream': ['airtelxstreamplay'],
  'shemaroome': ['shemaroo'],
  'amazonmxplayer': ['mxplayer', 'amazonminitv', 'minitv'],
  'deeptoplay': ['deepto'],
  'iscreen': ['iscreenbd'],
  'max': ['hbomax'],
  'rakutenviki': ['viki'],
  'tubi': ['tubitv'],
  'jiohotstar': ['hotstar', 'disneyplushotstar'],
  'disneyplushotstar': ['hotstar', 'jiohotstar'],
  'tencentvideo': ['wetv'],
  'wetv': ['tencentvideo'],
};

String _providerNorm(String s) =>
    s.toLowerCase().replaceAll('+', 'plus').replaceAll(RegExp(r'[^a-z0-9]'), '');

final Map<String, List<ShowItem>> _providerCache = {};

Future<List<ShowItem>> providerItems(String name) async {
  // Adult platforms never use the TMDB provider fallback (part 27),
  // whoever calls this.
  if (adultPlatforms.contains(name)) return const [];
  final cached = _providerCache[name];
  if (cached != null) return cached;
  final want = _providerNorm(name);
  final names = [want, ...?_providerAliases[want]];
  // Provider directory (movie + tv) through the Worker, no app key.
  final dirs = await Future.wait([
    tmdbViaWorker('watch/providers/movie'),
    tmdbViaWorker('watch/providers/tv'),
  ]);
  int? providerId;
  var region = 'US';
  const regionOrder = [
    'US', 'GB', 'IN', 'KR', 'JP', 'CN', 'BD', 'AU', 'CA', 'FR', 'DE',
    'TH', 'ID',
  ];
  for (final dir in dirs) {
    if (dir is! Map || dir['results'] is! List) continue;
    for (final r in dir['results'] as List) {
      if (r is! Map) continue;
      if (!names.contains(_providerNorm(_s(r['provider_name'])))) continue;
      // An invalid id must not stop the search: the other directory
      // may carry the same provider with a real id.
      if (_i(r['provider_id']) <= 0) continue;
      providerId = _i(r['provider_id']);
      final prio = r['display_priorities'];
      if (prio is Map) {
        for (final reg in regionOrder) {
          if (prio.containsKey(reg)) {
            region = reg;
            break;
          }
        }
      }
      break;
    }
    if (providerId != null) break;
  }
  Map<String, String> params;
  if (providerId != null && providerId > 0) {
    params = {
      'with_watch_providers': '$providerId',
      'watch_region': region,
      'sort_by': 'popularity.desc',
      'page': '1',
    };
  } else {
    // Company fallback, exact normalised name only (old code took the
    // first search result blindly; a wrong company is a wrong list).
    final found = await tmdbViaWorker('search/company', {'query': name});
    int? companyId;
    if (found is Map && found['results'] is List) {
      for (final r in found['results'] as List) {
        if (r is Map && names.contains(_providerNorm(_s(r['name'])))) {
          companyId = _i(r['id']);
          break;
        }
      }
    }
    if (companyId == null || companyId <= 0) return const [];
    params = {
      'with_companies': '$companyId',
      'sort_by': 'popularity.desc',
      'page': '1',
    };
  }
  final pages = await Future.wait([
    tmdbViaWorker('discover/movie', params),
    tmdbViaWorker('discover/tv', params),
  ]);
  final out = <ShowItem>[];
  final seen = <String>{};
  for (var i = 0; i < pages.length; i++) {
    final data = pages[i];
    if (data is! Map || data['results'] is! List) continue;
    for (final r in data['results'] as List) {
      if (out.length >= 60) break;
      if (r is! Map) continue;
      // title may be a non-string shape while name is real text:
      // ?? alone kept the junk and dropped the title.
      var title = _titleOf(r['title']).trim();
      if (title.isEmpty) title = _titleOf(r['name']).trim();
      final pp = r['poster_path'];
      if (title.isEmpty || pp is! String || !pp.startsWith('/')) continue;
      final poster = 'https://image.tmdb.org/t/p/w500$pp';
      if (badPoster(poster)) continue;
      final date = _titleOf(r['release_date']).isNotEmpty
          ? _titleOf(r['release_date'])
          : _titleOf(r['first_air_date']);
      final type = i == 0 ? 'movie' : 'tv';
      final year = _yearOf(date);
      // Same title, different year = a remake, not a duplicate.
      // Empty clean-key (non-Latin title) must not dedupe every
      // such title into one: fall back to the normalised title.
      final dedupeKey = showCleanKey(title).isNotEmpty
          ? showCleanKey(title)
          : showNorm(title);
      if (!seen.add('$dedupeKey|$type|$year')) continue;
      out.add(ShowItem(
        title: title,
        year: year,
        type: type,
        poster: poster,
        season: 0,
        sources: const [],
      ));
    }
  }
  if (out.isNotEmpty) {
    if (_providerCache.length >= 60) {
      _providerCache.remove(_providerCache.keys.first);
    }
    _providerCache[name] = out;
  }
  return out;
}

// ---------------------------------------------------------------------------
// Continue watching (part 29) + Downloads list (part 33), pref-backed
// ---------------------------------------------------------------------------

class ContinueEntry {
  const ContinueEntry({
    required this.title,
    required this.year,
    required this.type,
    required this.poster,
    required this.site,
    required this.pageUrl,
    required this.episode,
    required this.season,
    required this.updated,
  });
  final String title, year, type, poster, site, pageUrl;
  final int episode, season, updated;
  String get id => '${showCleanKey(title)}|$type|s$season';
  Map<String, Object?> toJson() => {
        't': title, 'y': year, 'ty': type, 'p': poster, 's': site,
        'u': pageUrl, 'e': episode, 'sn': season, 'at': updated,
      };
  static ContinueEntry fromJson(Map m) => ContinueEntry(
        title: _s(m['t']), year: _s(m['y']), type: _s(m['ty']),
        poster: _s(m['p']), site: _s(m['s']), pageUrl: _s(m['u']),
        episode: _i(m['e']), season: _i(m['sn']), updated: _i(m['at']),
      );
}

// Continue/downloads writes are read-modify-write on one pref each:
// two overlapping saves (double-tap Play, save racing a remove) both
// read the old list and the later write silently dropped the other
// change. Serialize every mutation through one chain.
Future<void> _prefWriteChain = Future<void>.value();
Future<void> _serializedPrefWrite(Future<void> Function() op) {
  final Future<void> run = _prefWriteChain.then((_) => op());
  _prefWriteChain = run.catchError((Object _) {});
  return run;
}

Future<List<ContinueEntry>> loadContinue() async {
  try {
    final raw = await getPref('continueWatching');
    if (raw == null || raw.isEmpty) return [];
    final entries = [
      for (final m in jsonDecode(raw) as List)
        if (m is Map) ContinueEntry.fromJson(m),
    ];
    // Stable order (problem 7): newest first by the saved
    // timestamp, stored order as the tie-break (Dart sort is not
    // stable, so equal/zero timestamps swapped between visits),
    // and one card per title/season — an old stored duplicate
    // showed the same Continue card twice. Save/remove rewrite
    // through this same order, so it cannot drift back.
    final order = [for (var i = 0; i < entries.length; i++) i]
      ..sort((a, b) {
        final c = entries[b].updated.compareTo(entries[a].updated);
        return c != 0 ? c : a.compareTo(b);
      });
    final seen = <String>{};
    return [
      for (final i in order)
        if (seen.add(entries[i].id)) entries[i],
    ];
  } catch (_) {
    return [];
  }
}

Future<void> saveContinue(ContinueEntry entry) =>
    _serializedPrefWrite(() async {
      final list = await loadContinue();
      final next = [entry, ...list.where((e) => e.id != entry.id)].take(30);
      await setPref(
          'continueWatching', jsonEncode([for (final e in next) e.toJson()]));
    });

Future<void> removeContinue(String id) => _serializedPrefWrite(() async {
      final list = await loadContinue();
      await setPref('continueWatching',
          jsonEncode([for (final e in list.where((e) => e.id != id)) e.toJson()]));
    });

/// Saved download link (part 33). [status] stays 'link' for the saved
/// row; live progress comes from the native engine (bridge dlList).
/// [fileName] is precomputed so the engine (and the list UI) never has
/// to guess; [ref] is the title page, sent as Referer when starting.
/// Old saved entries without these fields still load.
class DownloadEntry {
  const DownloadEntry({
    required this.title,
    required this.label,
    required this.url,
    required this.site,
    required this.added,
    this.status = 'link',
    this.fileName = '',
    this.ref = '',
  });
  final String title, label, url, site, status, fileName, ref;
  final int added;
  String get displayFileName =>
      fileName.isNotEmpty ? fileName : downloadFileName(title, label, url);
  Map<String, Object?> toJson() => {
        't': title, 'l': label, 'u': url, 's': site, 'at': added,
        'st': status, 'fn': displayFileName, 'r': ref,
      };
  static DownloadEntry fromJson(Map m) => DownloadEntry(
      title: _s(m['t']), label: _s(m['l']), url: _s(m['u']),
      site: _s(m['s']), added: _i(m['at']),
      status: _s(m['st']).isEmpty ? 'link' : _s(m['st']),
      fileName: _s(m['fn']), ref: _s(m['r']));
}

String downloadFileName(String title, String label, String url) {
  // Extension from the path only: ".mp4" inside a query string is not
  // the file type. Base capped: catalogue titles reach 153 chars and
  // an uncapped name + label can exceed filesystem name limits.
  final path = url.split('?').first.split('#').first;
  final ext = RegExp(r'\.(mp4|mkv|m3u8|zip|rar|webm|ts|mov|m4v)$', caseSensitive: false)
      .firstMatch(path)
      ?.group(1)
      ?.toLowerCase();
  var base = '$title $label'
      .replaceAll(RegExp(r'[^\w\- ]+'), '')
      .replaceAll(RegExp(r'\s+'), '_')
      .trim();
  if (base.length > 80) base = base.substring(0, 80).trim();
  base = base.replaceAll(RegExp(r'[_\-.]+$'), '');
  final saveExt = (ext == null || ext == 'm3u8') ? 'mp4' : ext;
  return '${base.isEmpty ? 'onair_download' : base}.$saveExt';
}

Future<List<DownloadEntry>> loadDownloads() async {
  try {
    final raw = await getPref('downloads');
    if (raw == null || raw.isEmpty) return [];
    return [
      for (final m in jsonDecode(raw) as List)
        if (m is Map) DownloadEntry.fromJson(m),
    ];
  } catch (_) {
    return [];
  }
}

Future<void> addDownload(DownloadEntry entry) =>
    _serializedPrefWrite(() async {
      final list = await loadDownloads();
      final next = [entry, ...list.where((e) => e.url != entry.url)].take(100);
      await setPref('downloads', jsonEncode([for (final e in next) e.toJson()]));
    });

Future<void> removeDownload(String url) => _serializedPrefWrite(() async {
      final list = await loadDownloads();
      await setPref('downloads',
          jsonEncode([for (final e in list.where((e) => e.url != url)) e.toJson()]));
    });

Future<void> clearDownloads() =>
    _serializedPrefWrite(() => setPref('downloads', '[]'));

// ---------------------------------------------------------------------------
// Worker-backed TMDB + Show AI (parts 24, 28, 97). No keys in the app.
// ---------------------------------------------------------------------------

bool get workerReady => kShowWorkerBase.isNotEmpty;

/// TMDB through the Worker; null when the Worker base is not set yet, so
/// callers use catalogue posters/details instead of a baked-in token.
Future<dynamic> tmdbViaWorker(String path,
    [Map<String, String> params = const {}]) async {
  if (!workerReady) return null;
  final uri = Uri.parse('$kShowWorkerBase$kShowTmdbPath').replace(
      queryParameters: {'path': path, ...params});
  final text = await fetchText(uri.toString());
  if (text == null) return null;
  try {
    return jsonDecode(text);
  } catch (_) {
    return null;
  }
}

/// One old Show row (build-91 NF_ROWS): [oldPath] is the exact old
/// TMDB path, e.g. '/trending/all/day' or
/// '/discover/tv?with_original_language=ko&sort_by=popularity.desc'.
/// Fetched through the Worker (no key in app), old nfPath rule:
/// language=en-US always, include_adult only on /discover/ and only
/// when the 18+ gate is open. Cards carry no sources (TMDB list,
/// not a playable claim); tapping searches the catalogue, exactly
/// like the provider list. Poster w342 (fast row thumbs), backdrop
/// w780 for the hero. Empty result is NOT cached, so a Worker
/// outage retries on the next visit instead of sticking empty.
final Map<String, List<ShowItem>> _tmdbRowCache = {};
final Map<String, int> _tmdbRowCacheAt = {};
Future<void>? _tmdbRowCacheLoad;
final Set<String> _tmdbRowRefreshing = {};

/// Persistent row cache (stale-while-revalidate): rows used to
/// live only in memory, so every cold start re-fetched Trending/
/// hero through the Worker and Show painted skeletons until both
/// the catalogue decode AND the row fetch landed. Now last
/// session's rows paint instantly; a row older than 6h refreshes
/// silently in the background for the next entry.
Future<void> _loadTmdbRowCache() {
  return _tmdbRowCacheLoad ??= () async {
    try {
      final raw = await getPref('showRowCacheV1');
      if (raw == null) return;
      final j = jsonDecode(raw);
      if (j is! Map) return;
      for (final e in j.entries) {
        final v = e.value;
        if (v is! Map || v['items'] is! List) continue;
        final items = <ShowItem>[
          for (final r in v['items'] as List)
            if (r is List && r.length >= 5)
              ShowItem(
                title: '${r[0]}',
                year: '${r[1]}',
                type: '${r[2]}',
                poster: '${r[3]}',
                season: 0,
                sources: const [],
                backdrop: '${r[4]}',
              ),
        ];
        if (items.isEmpty) continue;
        _tmdbRowCache['${e.key}'] = items;
        _tmdbRowCacheAt['${e.key}'] =
            v['at'] is num ? (v['at'] as num).toInt() : 0;
      }
    } catch (_) {}
  }();
}

Future<void> _persistTmdbRowCache() async {
  try {
    await setPref(
        'showRowCacheV1',
        jsonEncode({
          for (final e in _tmdbRowCache.entries)
            e.key: {
              'at': _tmdbRowCacheAt[e.key] ?? 0,
              'items': [
                for (final m in e.value)
                  [m.title, m.year, m.type, m.poster, m.backdrop]
              ],
            }
        }));
  } catch (_) {}
}

Future<List<ShowItem>> tmdbRowItems(String oldPath, String type,
    {bool adult = false}) async {
  final cacheKey = '$oldPath|$type|$adult';
  await _loadTmdbRowCache();
  final hit = _tmdbRowCache[cacheKey];
  if (hit != null) {
    final age = DateTime.now().millisecondsSinceEpoch -
        (_tmdbRowCacheAt[cacheKey] ?? 0);
    if (age > const Duration(hours: 6).inMilliseconds &&
        _tmdbRowRefreshing.add(cacheKey)) {
      unawaited(_fetchTmdbRow(oldPath, type, adult, cacheKey)
          .whenComplete(() => _tmdbRowRefreshing.remove(cacheKey)));
    }
    return hit;
  }
  return _fetchTmdbRow(oldPath, type, adult, cacheKey);
}

Future<List<ShowItem>> _fetchTmdbRow(
    String oldPath, String type, bool adult, String cacheKey) async {
  final uri = Uri.parse(oldPath);
  final path = uri.path.replaceFirst(RegExp(r'^/'), '');
  final params = <String, String>{
    ...uri.queryParameters,
    'language': 'en-US',
    if (path.startsWith('discover/')) 'include_adult': adult ? 'true' : 'false',
  };
  final data = await tmdbViaWorker(path, params);
  if (data is! Map || data['results'] is! List) return const [];
  final out = <ShowItem>[];
  final seen = <String>{};
  for (final r in data['results'] as List) {
    if (out.length >= 24) break;
    if (r is! Map) continue;
    final media = _s(r['media_type']);
    if (media == 'person') continue;
    var title = _titleOf(r['title']).trim();
    if (title.isEmpty) title = _titleOf(r['name']).trim();
    final pp = r['poster_path'];
    if (title.isEmpty || pp is! String || !pp.startsWith('/')) continue;
    final poster = 'https://image.tmdb.org/t/p/w342$pp';
    if (badPoster(poster)) continue;
    final bp = r['backdrop_path'];
    final backdrop = bp is String && bp.startsWith('/')
        ? 'https://image.tmdb.org/t/p/w780$bp'
        : 'https://image.tmdb.org/t/p/w780$pp';
    final date = _titleOf(r['release_date']).isNotEmpty
        ? _titleOf(r['release_date'])
        : _titleOf(r['first_air_date']);
    final itemType = media == 'movie' || media == 'tv'
        ? media
        : (type == 'tv' ? 'tv' : 'movie');
    final year = _yearOf(date);
    final dedupeKey =
        showCleanKey(title).isNotEmpty ? showCleanKey(title) : showNorm(title);
    if (!seen.add('$dedupeKey|$itemType|$year')) continue;
    out.add(ShowItem(
      title: title,
      year: year,
      type: itemType,
      poster: poster,
      season: 0,
      sources: const [],
      backdrop: badPoster(backdrop) ? '' : backdrop,
    ));
  }
  if (out.isNotEmpty) {
    if (_tmdbRowCache.length >= 80 &&
        !_tmdbRowCache.containsKey(cacheKey)) {
      final old = _tmdbRowCache.keys.first;
      _tmdbRowCache.remove(old);
      _tmdbRowCacheAt.remove(old);
    }
    _tmdbRowCache[cacheKey] = out;
    _tmdbRowCacheAt[cacheKey] =
        DateTime.now().millisecondsSinceEpoch;
    unawaited(_persistTmdbRowCache());
  }
  return out;
}

/// Warm Show before first entry (called idle after app start):
/// catalogue decode, platform logos and the first Trending rows
/// overlap Home instead of all starting on the Show tap, which
/// was the every-time skeleton. Errors are swallowed: Show's own
/// load retries honestly on entry.
Future<void> warmShowHome({bool adult = false}) async {
  unawaited(loadPlatformLogos());
  unawaited(ShowCatalogue.load()
      .then<void>((_) {}, onError: (Object _) {}));
  for (final (path, type) in const [
    ('/trending/all/day', ''),
    ('/movie/now_playing', 'movie'),
    ('/tv/on_the_air', 'tv'),
    ('/movie/upcoming', 'movie'),
  ]) {
    unawaited(tmdbRowItems(path, type, adult: adult)
        .catchError((Object _) => const <ShowItem>[]));
  }
}

final Map<String, Map<String, String>?> _tmdbCache = {};

/// TMDB-first poster/overview via Worker (part 24): exact-title match
/// preferred, year-match guard (±1), season suffix stripped from the
/// query, result cached per title. Returns null on any miss so the
/// catalogue/website poster stays — never blank. Caller must skip
/// Deepto/Bangladeshi-platform/anime titles (parts 14/25, anime rule).
Future<Map<String, String>?> tmdbPosterFor(
    String title, String year, String type) async {
  if (!workerReady) return null;
  var clean = title
      .replaceAll(
          RegExp(r'\s*[-–:]?\s*(season\s*\d{1,2}|s\d{1,2})\s*$',
              caseSensitive: false),
          '')
      .trim();
  if (clean.isEmpty) clean = title.trim();
  if (clean.isEmpty) return null;
  // Junk year (0 / 2099 from a static/live row) sent as
  // primary_release_year returned nothing and the definitive-miss
  // cache then poisoned the title for the session.
  final safeYear = _yearOf(year);
  final kind = type == 'movie' ? 'movie' : 'tv';
  final cacheKey = '$kind|${showNorm(clean)}|$safeYear';
  if (_tmdbCache.containsKey(cacheKey)) return _tmdbCache[cacheKey];
  final data = await tmdbViaWorker('search/$kind', {
    'query': clean,
    'include_adult': 'false',
    if (safeYear.isNotEmpty)
      (kind == 'movie' ? 'primary_release_year' : 'first_air_date_year'):
          safeYear,
  });
  Map<String, String>? best;
  var ambiguous = false;
  if (data is Map && data['results'] is List) {
    final wantYear = int.tryParse(safeYear) ?? 0;
    final want = showNorm(clean);
    final exact = <Map<String, String>>[];
    final near = <Map<String, String>>[];
    for (final r in data['results'] as List) {
      final pp = r is Map ? r['poster_path'] : null;
      if (r is! Map || pp is! String || !pp.startsWith('/')) continue;
      if (badPoster('https://image.tmdb.org/t/p/w500$pp')) continue;
      final date = _titleOf(r['release_date']).isNotEmpty
          ? _titleOf(r['release_date'])
          : _titleOf(r['first_air_date']);
      final gotYear =
          date.length >= 4 ? int.tryParse(date.substring(0, 4)) ?? 0 : 0;
      if (wantYear > 0 && gotYear > 0 && (gotYear - wantYear).abs() > 1) {
        continue;
      }
      // Original-language title counts as exact too (KatDrama/Korean
      // titles often match original_name, not the English name).
      final names = [
        _titleOf(r['title']),
        _titleOf(r['name']),
        _titleOf(r['original_title']),
        _titleOf(r['original_name']),
      ].map(showNorm).where((n) => n.isNotEmpty).toList();
      final hit = {
        'poster': 'https://image.tmdb.org/t/p/w500$pp',
        'overview': _titleOf(r['overview']),
        'year': gotYear > 0 ? '$gotYear' : '',
      };
      if (names.contains(want)) {
        exact.add(hit);
        continue;
      }
      // Near match only (subtitle/edition suffix) AND only with a
      // year to guard it: a same-name stranger must never replace
      // the catalogue poster with a wrong film's (723/724 KatDrama
      // rows have no year).
      if (wantYear > 0 &&
          gotYear > 0 &&
          names.any((got) =>
              got.startsWith('$want ') || want.startsWith('$got '))) {
        near.add(hit);
      }
    }
    if (exact.isEmpty && near.isNotEmpty) {
      // Several near matches with different posters = ambiguous,
      // same rule as exact remakes: keep the catalogue poster.
      if (near.map((h) => h['poster']).toSet().length == 1) {
        best = near.first;
      } else {
        ambiguous = true;
      }
    }
    if (exact.isNotEmpty) {
      // Several exact-title films with different posters and none
      // matching the catalogue year exactly = ambiguous (remakes,
      // undated results): keep the catalogue poster rather than
      // guessing the first result. An exact-year hit wins outright.
      final posters = exact.map((h) => h['poster']).toSet();
      final yearHit = wantYear > 0
          ? exact.where((h) => h['year'] == '$wantYear').toList()
          : const <Map<String, String>>[];
      if (yearHit.isNotEmpty &&
          yearHit.map((h) => h['poster']).toSet().length == 1) {
        best = yearHit.first;
      } else if (posters.length > 1) {
        ambiguous = true;
        best = null;
      } else {
        best = exact.first;
      }
    }
  }
  // Cache hits, definitive ambiguity, and a definitive no-match
  // (data arrived, nothing matched): without the last, every card
  // rebuild re-asked the Worker for the same miss. A Worker outage
  // (data == null) is still not cached.
  // A Worker error body ({error: ...}, no results list) is not a
  // definitive miss and must not poison the cache for the session.
  if (best != null ||
      ambiguous ||
      (data is Map && data['results'] is List)) {
    if (_tmdbCache.length >= 300) _tmdbCache.remove(_tmdbCache.keys.first);
    _tmdbCache[cacheKey] = best;
  }
  return best;
}

final Map<String, String?> _tmdbOverviewCache = {};

/// TMDB storyline only via Worker (problem 9): anime detail was
/// excluded from BOTH TMDB paths (poster rule: anime posters stay
/// the website's), and catalogue meta carries no description, so
/// every anime showed "No storyline available yet." This returns
/// the overview WITHOUT touching the poster. Same guards as
/// [tmdbPosterFor]: exact title (incl. original-language name),
/// year ±1, ambiguous exact/near matches with different
/// storylines return null rather than another title's plot.
/// No API key in app: Worker only, like every TMDB call here.
Future<String?> tmdbOverviewFor(
    String title, String year, String type) async {
  if (!workerReady) return null;
  var clean = title
      .replaceAll(
          RegExp(r'\s*[-–:]?\s*(season\s*\d{1,2}|s\d{1,2})\s*$',
              caseSensitive: false),
          '')
      .trim();
  if (clean.isEmpty) clean = title.trim();
  if (clean.isEmpty) return null;
  final safeYear = _yearOf(year);
  final kind = type == 'movie' ? 'movie' : 'tv';
  final cacheKey = '$kind|${showNorm(clean)}|$safeYear';
  if (_tmdbOverviewCache.containsKey(cacheKey)) {
    return _tmdbOverviewCache[cacheKey];
  }
  final data = await tmdbViaWorker('search/$kind', {
    'query': clean,
    'include_adult': 'false',
    if (safeYear.isNotEmpty)
      (kind == 'movie' ? 'primary_release_year' : 'first_air_date_year'):
          safeYear,
  });
  String? best;
  var ambiguous = false;
  if (data is Map && data['results'] is List) {
    final wantYear = int.tryParse(safeYear) ?? 0;
    final want = showNorm(clean);
    final exact = <(String, int)>[]; // (overview, year)
    final near = <String>[];
    for (final r in data['results'] as List) {
      if (r is! Map || r['adult'] == true) continue;
      final overview = _titleOf(r['overview']).trim();
      if (overview.isEmpty) continue;
      final date = _titleOf(r['release_date']).isNotEmpty
          ? _titleOf(r['release_date'])
          : _titleOf(r['first_air_date']);
      final gotYear =
          date.length >= 4 ? int.tryParse(date.substring(0, 4)) ?? 0 : 0;
      if (wantYear > 0 && gotYear > 0 && (gotYear - wantYear).abs() > 1) {
        continue;
      }
      final names = [
        _titleOf(r['title']),
        _titleOf(r['name']),
        _titleOf(r['original_title']),
        _titleOf(r['original_name']),
      ].map(showNorm).where((n) => n.isNotEmpty).toList();
      if (names.contains(want)) {
        exact.add((overview, gotYear));
      } else if (wantYear > 0 &&
          gotYear > 0 &&
          names.any(
              (got) => got.startsWith('$want ') || want.startsWith('$got '))) {
        // Subtitle variant ("Demon Slayer" card, TMDB
        // "Demon Slayer: Kimetsu no Yaiba") only with a year guard
        // and only when every near match tells the same story.
        near.add(overview);
      }
    }
    if (exact.isNotEmpty) {
      final yearHits = wantYear > 0
          ? exact.where((e) => e.$2 == wantYear).map((e) => e.$1).toSet()
          : const <String>{};
      final all = exact.map((e) => e.$1).toSet();
      if (yearHits.length == 1) {
        best = yearHits.first;
      } else if (all.length == 1) {
        best = all.first;
      } else {
        ambiguous = true;
      }
    } else if (near.isNotEmpty) {
      if (near.toSet().length == 1) {
        best = near.first;
      } else {
        ambiguous = true;
      }
    }
  }
  if (best != null ||
      ambiguous ||
      (data is Map && data['results'] is List)) {
    if (_tmdbOverviewCache.length >= 300) {
      _tmdbOverviewCache.remove(_tmdbOverviewCache.keys.first);
    }
    _tmdbOverviewCache[cacheKey] = best;
  }
  return best;
}

final Map<String, String?> _websiteOverviewCache = {};

String _cleanOverviewText(String raw) {
  var t = raw
      .replaceAll(RegExp(r'<[^>]*>'), ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&apos;', "'")
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>');
  t = t.replaceAll(RegExp(r'\s+'), ' ').trim();
  return t;
}

/// Real storyline text from a website title page (problem 9
/// fallback when TMDB has no guarded match): og/twitter/meta
/// description or a synopsis block, never invented. Generic
/// "Watch X online free..." boilerplate and short junk are
/// rejected, so the honest placeholder stays instead of a fake
/// storyline. Pure parser, fixture-tested.
String? parseWebsiteOverview(String html) {
  String? pick(String? raw) {
    if (raw == null) return null;
    final t = _cleanOverviewText(raw);
    if (t.length < 60) return null;
    final low = t.toLowerCase();
    if (low.startsWith('watch ') &&
        (low.contains(' online') || low.contains('free'))) {
      return null;
    }
    if (low.contains('watch online') && low.contains('free') &&
        t.length < 160) {
      return null;
    }
    return t;
  }

  for (final pattern in [
    RegExp(
        r'''<meta[^>]+(?:property|name)\s*=\s*["'](?:og:description|twitter:description|description)["'][^>]+content\s*=\s*["']([^"']+)["']''',
        caseSensitive: false),
    RegExp(
        r'''<meta[^>]+content\s*=\s*["']([^"']+)["'][^>]+(?:property|name)\s*=\s*["'](?:og:description|twitter:description|description)["']''',
        caseSensitive: false),
    RegExp(r'"description"\s*:\s*"((?:[^"\\]|\\.)*)"'),
    RegExp(
        r'''<[^>]+class\s*=\s*["'][^"']*(?:synopsis|description|overview)[^"']*["'][^>]*>(.*?)</(?:div|p|section)>''',
        caseSensitive: false, dotAll: true),
  ]) {
    for (final m in pattern.allMatches(html)) {
      var raw = m.group(1) ?? '';
      raw = raw.replaceAll(r'\"', '"').replaceAll(r'\n', ' ');
      final hit = pick(raw);
      if (hit != null) return hit;
    }
  }
  return null;
}

/// Website storyline for one catalogue source, cached per page.
/// Any fetch failure returns null (honest placeholder), never a
/// guessed plot.
Future<String?> websiteOverviewFor(ShowSource s) async {
  if (s.pageUrl.isEmpty) return null;
  if (_websiteOverviewCache.containsKey(s.pageUrl)) {
    return _websiteOverviewCache[s.pageUrl];
  }
  final html = await fetchText(s.pageUrl, referer: s.origin);
  final hit = html == null ? null : parseWebsiteOverview(html);
  if (_websiteOverviewCache.length >= 200) {
    _websiteOverviewCache.remove(_websiteOverviewCache.keys.first);
  }
  // Only cache a real hit or a page that actually arrived; a
  // network miss must retry next visit, not stick empty.
  if (hit != null || html != null) {
    _websiteOverviewCache[s.pageUrl] = hit;
  }
  return hit;
}

/// Last line of defence: an answer carrying adult markers never
/// reaches the user; it becomes a short redirect to the separate
/// 18+ JAV AI section plus an offer of normal titles.
String _showAiSafe(String answer, String language) {
  if (!showAiAdultText(answer)) return answer;
  final l = language.toLowerCase();
  if (l.contains('বাংলা') || l.contains('bangla') || l == 'bn') {
    return 'এটা normal Show AI, এখানে adult/JAV সাজেস্ট করি না — ওটা '
        'আলাদা 18+ JAV AI section-এর কাজ। এখানে movie, series বা '
        'anime চাইলে বলো, verified title দিচ্ছি।';
  }
  if (l.contains('日本') || l.contains('japanese') || l == 'ja') {
    return 'こちらは通常のShow AIです。adult/JAVは別の18+ JAV AIで'
        'どうぞ。映画・シリーズ・アニメならおすすめします。';
  }
  return 'This is the normal Show AI — I never suggest adult/JAV '
      'here; that belongs to the separate 18+ JAV AI section. Ask me '
      'for a movie, series or anime instead.';
}

/// ------------------------------------------------------------------
/// Show AI catalogue knowledge (Ruposh 2026-12-28): the AI must know
/// EVERYTHING in the Show catalogue (~89k rows). 89k rows cannot ride
/// in one prompt, so this is retrieval over the whole catalogue the
/// app already holds: a token index + filter scan + aggregate stats,
/// built once per catalogue instance, then a compact evidence pack
/// (exact/fuzzy title hits, filtered recommendations, counts) goes
/// to the Worker. The model may only claim what the pack proves:
/// title/year/type/season/episodes/sources/quality/dub/langs/rating.
/// Adult rows never enter (cat.sources already excludes the adult
/// lane; showItemAdult double-checks every card).
class ShowAiCatalogueEvidence {
  const ShowAiCatalogueEvidence(
      {required this.cards, required this.facts, required this.totalRows});
  final List<ShowItem> cards;

  /// Compact fact lines for the Worker prompt (bounded, see builder).
  final String facts;
  final int totalRows;
}

ShowCatalogue? _aiCatRef;
Map<String, List<int>>? _aiTokenIndex;
String _aiStatsLine = '';
int _aiYearMax = 0;

const Set<String> _aiStop = {
  'the', 'a', 'an', 'of', 'and', 'or', 'to', 'in', 'on', 'for', 'me',
  'i', 'you', 'please', 'suggest', 'recommend', 'recommendation',
  'show', 'give', 'tell', 'want', 'watch', 'watching', 'any', 'some',
  'good', 'best', 'top', 'new', 'latest', 'old', 'classic', 'movie',
  'movies', 'film', 'films', 'series', 'anime', 'drama', 'season',
  'episode', 'episodes', 'dub', 'dubbed', 'quality', 'available',
  'ache', 'ase', 'ki', 'ko', 'ka', 'ke', 'mein', 'hai', 'hain', 'dao',
  'daw', 'bolo', 'chai', 'chao', 'dekhao', 'dekhabo', 'dekhbo', 'kisu',
  'kichu', 'ekta', 'akta', 'valo', 'bhalo', 'moto', 'motur', 'like',
  'similar', 'type', 'genre', 'year', 'koyta', 'koto', 'kotogulo',
  'how', 'many', 'much', 'is', 'are', 'there', 'with', 'without',
  'koy', 'kon', 'website', 'site', 'mot', 'total', 'count', 'list',
  'সাজেস্ট', 'দাও', 'বলো', 'চাই', 'আছে', 'কি', 'কী', 'একটা', 'ভালো',
  'মতো', 'দেখাও', 'কয়টা', 'কত', 'সিনেমা', 'মুভি',
};

const Map<String, String> _aiGenres = {
  'action': 'action', 'comedy': 'comedy', 'romance': 'romance',
  'thriller': 'thriller', 'horror': 'horror', 'fantasy': 'fantasy',
  'crime': 'crime', 'mystery': 'mystery', 'adventure': 'adventure',
  'animation': 'animation', 'family': 'family', 'war': 'war',
  'western': 'western', 'history': 'history', 'historical': 'history',
  'music': 'music', 'documentary': 'documentary', 'isekai': 'isekai',
  'shounen': 'shounen', 'shonen': 'shounen', 'seinen': 'seinen',
  'shoujo': 'shoujo', 'school': 'school', 'sports': 'sports',
  'mecha': 'mecha', 'supernatural': 'supernatural',
  'psychological': 'psychological', 'cultivation': 'cultivation',
  'murim': 'murim', 'wuxia': 'wuxia', 'xianxia': 'xianxia',
  'sci fi': 'sci-fi', 'science fiction': 'sci-fi',
  'slice of life': 'slice of life', 'martial arts': 'martial arts',
  'kdrama': 'korean', 'k drama': 'korean', 'bollywood': 'hindi',
};

const Map<String, String> _aiLangs = {
  'hindi': 'hi', 'bangla': 'bn', 'bengali': 'bn', 'english': 'en',
  'tamil': 'ta', 'telugu': 'te', 'malayalam': 'ml', 'kannada': 'kn',
  'korean': 'ko', 'japanese': 'ja', 'chinese': 'zh', 'thai': 'th',
  'turkish': 'tr', 'urdu': 'ur', 'punjabi': 'pa', 'marathi': 'mr',
  'হিন্দি': 'hi', 'বাংলা': 'bn', 'ইংরেজি': 'en',
};

int _aiQualityOf(ShowSource s) {
  final hay = '${s.spec} ${s.meta} ${s.title}';
  var best = 0;
  for (final m
      in RegExp(r'\b(2160|1440|1080|720|480|360)p\b|dlq:(2160|1440|1080|720|480)')
          .allMatches(hay)) {
    final q = int.tryParse(m.group(1) ?? m.group(2) ?? '') ?? 0;
    if (q > best) best = q;
  }
  if (best == 0 && RegExp(r'\b4k\b', caseSensitive: false).hasMatch(hay)) {
    best = 2160;
  }
  return best;
}

double _aiRatingOf(ShowSource s) {
  // newcat meta: lang|genres|rating|dur|s1|s2|eps|adult|langs|srv|sub
  final p = s.meta.split('|');
  if (p.length < 11) return 0;
  final r = double.tryParse(p[2]) ?? 0;
  return (r > 0 && r < 10) ? r : 0;
}

List<String> _aiGenresOf(ShowSource s) {
  final p = s.meta.split('|');
  final raw = s.site == 'kaidrama'
      ? (p.length > 2 ? p[2] : '')
      : (p.length > 1 ? p[1] : '');
  return [
    for (final g in raw.split(RegExp(r'[,/]')))
      if (g.trim().isNotEmpty && g.trim().length <= 24) g.trim(),
  ].take(6).toList();
}

void _aiBuildIndex(ShowCatalogue cat) {
  if (identical(_aiCatRef, cat) && _aiTokenIndex != null) return;
  _aiCatRef = cat;
  final index = <String, List<int>>{};
  final byType = <String, int>{};
  final bySite = <String, int>{};
  final byGenre = <String, int>{};
  final byLang = <String, int>{};
  final groups = <String>{};
  var dub = 0, q1080 = 0, yMin = 9999, yMax = 0, animeRows = 0;
  for (var i = 0; i < cat.sources.length; i++) {
    final s = cat.sources[i];
    byType[s.type] = (byType[s.type] ?? 0) + 1;
    bySite[s.siteName] = (bySite[s.siteName] ?? 0) + 1;
    // Cheap merged-card approximation; _groupKey over 89k rows was
    // seconds of regex work for one stats line.
    groups.add('${s.key}|${showIsMovieRow(s) ? 'm' : 's'}|${s.season}');
    if (s.isAnime) animeRows++;
    if (s.dub) dub++;
    if ((s.spec.contains('1080') || s.meta.contains('1080') ||
            s.spec.contains('2160') || s.title.contains('1080')) &&
        _aiQualityOf(s) >= 1080) {
      q1080++;
    }
    final y = showYearOf(s.year);
    if (y > 0) {
      if (y < yMin) yMin = y;
      if (y > yMax) yMax = y;
    }
    for (final g in _aiGenresOf(s)) {
      byGenre[g] = (byGenre[g] ?? 0) + 1;
    }
    for (final c in s.langs.toLowerCase().split(RegExp(r'[,+/ ]+'))) {
      if (c.length == 2) byLang[c] = (byLang[c] ?? 0) + 1;
    }
    final seen = <String>{};
    for (final t in s.normTitle.split(' ')) {
      if (t.length < 2 || _aiStop.contains(t) || !seen.add(t)) continue;
      (index[t] ??= []).add(i);
    }
  }
  _aiTokenIndex = index;
  _aiYearMax = yMax;
  String top(Map<String, int> m, int n) {
    final e = m.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return e.take(n).map((x) => '${x.key}=${x.value}').join(', ');
  }

  _aiStatsLine = 'CATALOGUE TOTALS (rows = title-on-one-website; '
      'cards = merged titles): rows=${cat.sources.length}, '
      'cards~${groups.length}, animeRows=$animeRows, byType{${top(byType, 5)}}, '
      'bySite{${top(bySite, 19)}}, dubRows=$dub, '
      'quality1080plusRows=$q1080, years=$yMin-$yMax, '
      'topGenres{${top(byGenre, 15)}}, topLangs{${top(byLang, 10)}}';
}

int _aiEdit(String a, String b, int cap) {
  if ((a.length - b.length).abs() > cap) return cap + 1;
  var prev = List<int>.generate(b.length + 1, (i) => i);
  for (var i = 1; i <= a.length; i++) {
    final cur = <int>[i];
    var rowMin = i;
    for (var j = 1; j <= b.length; j++) {
      final v = [
        prev[j] + 1,
        cur[j - 1] + 1,
        prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1),
      ].reduce((x, y) => x < y ? x : y);
      cur.add(v);
      if (v < rowMin) rowMin = v;
    }
    if (rowMin > cap) return cap + 1;
    prev = cur;
  }
  return prev[b.length];
}

class _AiFilter {
  String type = '';
  String genre = '';
  String lang = '';
  String site = '';
  int year = 0, yearFrom = 0, yearTo = 0, season = 0, quality = 0;
  bool dub = false, latest = false, best = false, random = false;
  bool get active =>
      type.isNotEmpty ||
      genre.isNotEmpty ||
      lang.isNotEmpty ||
      site.isNotEmpty ||
      year > 0 ||
      yearFrom > 0 ||
      season > 0 ||
      quality > 0 ||
      dub;
}

_AiFilter _aiParseFilter(String norm, int yMax) {
  final f = _AiFilter();
  final padded = ' $norm ';
  bool has(String w) => padded.contains(' $w ');
  if (has('anime')) {
    f.type = 'anime';
  } else if (has('movie') || has('movies') || has('film') ||
      has('films') || has('সিনেমা') || has('মুভি')) {
    f.type = 'movie';
  } else if (has('series') || has('সিরিজ')) {
    f.type = 'tv';
  }
  for (final e in _aiGenres.entries) {
    if (has(e.key)) {
      f.genre = e.value;
      break;
    }
  }
  for (final e in _aiLangs.entries) {
    if (has(e.key)) {
      f.lang = e.value;
      break;
    }
  }
  for (final site in showSites.values) {
    // API lanes have no catalogue rows: naming one in Show AI
    // must not filter the catalogue to an empty site.
    if (isApiSite(site.key)) continue;
    if (has(showNorm(site.name)) || has(site.key)) {
      f.site = site.key;
      break;
    }
  }
  final ym = RegExp(r'\b(19|20)\d{2}\b').firstMatch(norm);
  if (ym != null) f.year = int.parse(ym.group(0)!);
  final dec = RegExp(r'\b(19|20)(\d)0s\b').firstMatch(norm);
  if (dec != null) {
    f.yearFrom = int.parse('${dec.group(1)}${dec.group(2)}0');
    f.yearTo = f.yearFrom + 9;
    f.year = 0;
  }
  if (has('latest') || has('new') || has('নতুন')) {
    f.latest = true;
    if (f.year == 0 && f.yearFrom == 0 && yMax > 0) {
      f.yearFrom = yMax - 1;
      f.yearTo = yMax;
    }
  }
  if (has('old') || has('classic') || has('পুরনো')) {
    f.yearFrom = 1900;
    f.yearTo = 2000;
  }
  final sm = RegExp(r'\bseason\s*(\d{1,2})\b|\bs(\d{1,2})\b')
      .firstMatch(norm);
  if (sm != null) {
    f.season = int.tryParse(sm.group(1) ?? sm.group(2) ?? '') ?? 0;
  }
  final qm = RegExp(r'\b(2160|1440|1080|720|480)p?\b').firstMatch(norm);
  if (qm != null) f.quality = int.parse(qm.group(1)!);
  if (has('4k')) f.quality = 2160;
  f.dub = has('dub') || has('dubbed') || has('ডাব');
  f.best = has('best') || has('top') || has('rating') || has('সেরা');
  f.random = has('random') || has('যেকোনো');
  return f;
}

bool _aiMatches(ShowSource s, _AiFilter f) {
  if (f.type == 'movie' && !showIsMovieRow(s)) return false;
  if (f.type == 'anime' && !s.isAnime) return false;
  if (f.type == 'tv' && (showIsMovieRow(s) || s.isAnime)) return false;
  if (f.site.isNotEmpty && s.site != f.site) return false;
  if (f.season > 0 && s.season != 0 && s.season != f.season) return false;
  final y = showYearOf(s.year);
  if (f.year > 0 && y != f.year) return false;
  if (f.yearFrom > 0 && (y < f.yearFrom || y > f.yearTo)) return false;
  if (f.dub && !s.dub) return false;
  if (f.quality > 0 && _aiQualityOf(s) < f.quality) return false;
  if (f.lang.isNotEmpty) {
    final codes = s.langs.toLowerCase().split(RegExp(r'[,+/ ]+')).toSet();
    final name = _aiLangs.entries
        .firstWhere((e) => e.value == f.lang,
            orElse: () => const MapEntry('', ''))
        .key;
    if (!codes.contains(f.lang) &&
        !' ${s.normMeta} '.contains(' $name ') &&
        !s.spec.contains('a=${f.lang}') &&
        !s.spec.contains('+${f.lang}')) {
      return false;
    }
  }
  if (f.genre.isNotEmpty) {
    final hay = ' ${s.normMeta} ${s.normTitle} ';
    if (!hay.contains(' ${f.genre} ') &&
        !hay.contains(' ${f.genre.replaceAll('-', ' ')} ') &&
        !hay.replaceAll(' ', '').contains(f.genre.replaceAll('-', ''))) {
      return false;
    }
  }
  return true;
}

String _aiCardFact(ShowItem item, {int askedSeason = 0}) {
  final sites = <String>{};
  final quals = <int>{};
  final langs = <String>{};
  var dub = false, eps = 0;
  var rating = 0.0;
  final genres = <String>{};
  for (final s in item.sources) {
    sites.add(s.siteName);
    final q = _aiQualityOf(s);
    if (q > 0) quals.add(q);
    if (s.dub) dub = true;
    for (final c in s.langs.toLowerCase().split(RegExp(r'[,+/ ]+'))) {
      if (c.length == 2) langs.add(c);
    }
    final e = episodeCount(s,
        season: askedSeason > 0 ? askedSeason : item.season);
    if (e > eps) eps = e;
    final r = _aiRatingOf(s);
    if (r > rating) rating = r;
    genres.addAll(_aiGenresOf(s));
  }
  final seasons = item.seasons.isNotEmpty
      ? item.seasons.join(',')
      : (item.season > 0 ? '${item.season}' : '');
  return '- "${item.title}" (${item.year.isEmpty ? 'year?' : item.year}) '
      '${item.type}'
      '${seasons.isEmpty ? '' : ' seasons[$seasons]'}'
      '${eps > 0 ? ' episodes=$eps' : ''} '
      'sources=${item.sources.length}[${sites.take(6).join(', ')}] '
      'quality=${quals.isEmpty ? 'unknown' : (quals.toList()..sort((a, b) => b.compareTo(a))).map((q) => '${q}p').join('/')} '
      'dub=${dub ? 'yes' : 'no'}'
      '${langs.isEmpty ? '' : ' langs=${langs.join('+')}'}'
      '${rating > 0 ? ' rating=$rating' : ''}'
      '${genres.isEmpty ? '' : ' genres=${genres.take(5).join(',')}'}'
      ' poster=${item.poster.isEmpty ? 'no' : 'yes'}';
}

/// Whole-catalogue evidence for one Show AI question. [messages] is
/// the chat (role/text); the last user turn is the question, earlier
/// user turns give follow-up context ("season 2 ache?", "dub ache?").
Future<ShowAiCatalogueEvidence> showAiCatalogueEvidence(
    List<Map<String, String>> messages) async {
  final cat = await ShowCatalogue.load();
  _aiBuildIndex(cat);
  final index = _aiTokenIndex!;
  final userTurns = [
    for (final m in messages)
      if (m['role'] != 'model' && (m['text'] ?? '').trim().isNotEmpty)
        m['text']!.trim(),
  ];
  final question = userTurns.isEmpty ? '' : userTurns.last;
  final context = userTurns.length > 1
      ? userTurns.sublist(0, userTurns.length - 1).reversed.take(3).join(' ')
      : '';
  final qNorm = showNorm(question);
  final filter = _aiParseFilter(qNorm, _aiYearMax == 0 ? 2026 : _aiYearMax);
  final similarAsk = RegExp(r'\b(like|similar|moto|motur)\b|মতো')
      .hasMatch(qNorm);
  final countAsk = RegExp(
          r'\b(koyta|koto|kotogulo|how many|how much|total|count)\b|কয়টা|কত')
      .hasMatch(qNorm);

  // --- Title retrieval: exact/prefix/fuzzy over the token index ---
  List<String> tokensOf(String text) => [
        for (final t in showNorm(text).split(' '))
          if (t.length >= 2 && !_aiStop.contains(t)) t,
      ].take(12).toList();
  var qTokens = tokensOf(question)
      .where((tok) =>
          !_aiGenres.containsKey(tok) &&
          !_aiLangs.containsKey(tok) &&
          !RegExp(r'^(2160|1440|1080|720|480)p?$').hasMatch(tok) &&
          !RegExp(r'^(19|20)\d{2}$').hasMatch(tok))
      .toList();
  if (countAsk) qTokens = const [];
  // Follow-up with no title words of its own: borrow context tokens.
  if (qTokens.length < 2 && context.isNotEmpty) {
    qTokens = [...qTokens, ...tokensOf(context)].take(12).toList();
  }
  final srcScore = <int, double>{};
  final srcMask = <int, int>{};
  void hit(int idx, double pts, int bit) {
    srcScore[idx] = (srcScore[idx] ?? 0) + pts;
    srcMask[idx] = (srcMask[idx] ?? 0) | bit;
  }

  for (var ti = 0; ti < qTokens.length; ti++) {
    final t = qTokens[ti];
    final bit = 1 << ti;
    final exact = index[t];
    if (exact != null) {
      for (final i in exact) {
        hit(i, 3, bit);
      }
      continue;
    }
    var expanded = 0;
    if (t.length >= 3) {
      for (final key in index.keys) {
        if (key.length > t.length && key.startsWith(t)) {
          for (final i in index[key]!) {
            hit(i, 2, bit);
          }
          if (++expanded >= 40) break;
        }
      }
    }
    if (expanded == 0 && t.length >= 5) {
      final cap = t.length >= 8 ? 2 : 1;
      for (final key in index.keys) {
        if (_aiEdit(t, key, cap) <= cap) {
          for (final i in index[key]!) {
            hit(i, 1.5, bit);
          }
          if (++expanded >= 40) break;
        }
      }
    }
  }
  // Group source hits into merged cards, coverage first.
  final groupScore = <String, double>{};
  final groupRows = <String, List<ShowSource>>{};
  final fullMask = qTokens.isEmpty ? 0 : (1 << qTokens.length) - 1;
  srcScore.forEach((i, pts) {
    final s = cat.sources[i];
    if (showAiAdultText(s.title)) return;
    var covered = 0;
    var mask = srcMask[i]! & fullMask;
    while (mask != 0) {
      covered += mask & 1;
      mask >>= 1;
    }
    final gk = '${s.key}|${showIsMovieRow(s) ? 'm' : 's'}|${s.season}';
    final total = pts + covered * 4 + (s.hasVideo ? 0.5 : 0);
    if (total > (groupScore[gk] ?? -1)) groupScore[gk] = total;
    (groupRows[gk] ??= []).add(s);
  });
  final titleKeys = groupScore.keys.toList()
    ..sort((a, b) => groupScore[b]!.compareTo(groupScore[a]!));
  // Only trust title hits covering most query tokens (a one-word
  // overlap on a long question is not the title asked about).
  final trustedTitleKeys = [
    for (final k in titleKeys)
      if (qTokens.length <= 2 ||
          groupScore[k]! >= qTokens.length * 5) k,
  ];

  // --- Filter / recommendation scan over every row ---
  // A season alone is a title dimension, not a recommendation
  // filter; a count question needs stats, not cards. Both used to
  // scan/group the whole catalogue and seat unrelated cards.
  final recFilter = filter.active &&
      !(filter.season > 0 &&
          filter.type.isEmpty &&
          filter.genre.isEmpty &&
          filter.lang.isEmpty &&
          filter.site.isEmpty &&
          filter.year == 0 &&
          filter.yearFrom == 0 &&
          filter.quality == 0 &&
          !filter.dub);
  final filterGroups = <String, List<ShowSource>>{};
  var filterRows = 0;
  var filterCardCount = 0;
  if (recFilter && !countAsk && !similarAsk) {
    final scored = <(double, ShowSource)>[];
    final cardKeys = <String>{};
    for (final s in cat.sources) {
      if (!s.hasVideo || showAiAdultText(s.title)) continue;
      if (!_aiMatches(s, filter)) continue;
      filterRows++;
      cardKeys.add('${s.key}|${showIsMovieRow(s) ? 'm' : 's'}|${s.season}');
      final rating = _aiRatingOf(s);
      final year = showYearOf(s.year);
      var v = (s.poster.isNotEmpty ? 2.0 : 0.0) + rating * 3;
      if (filter.best) v += rating * 7;
      if (filter.latest) v += (year - 2000) * 2;
      if (!filter.best && !filter.latest) v += (year - 2000) * 0.2;
      if (filter.random) v += (s.key.hashCode % 1000) / 10;
      scored.add((v, s));
    }
    filterCardCount = cardKeys.length;
    scored.sort((a, b) => b.$1.compareTo(a.$1));
    for (final e in scored.take(400)) {
      final s = e.$2;
      (filterGroups['${s.key}|${showIsMovieRow(s) ? 'm' : 's'}|${s.season}'] ??=
              [])
          .add(s);
    }
  }
  final filterKeys = filterGroups.keys.toList();

  // --- Merge: exact title first, then filtered recommendations ---
  final cards = <ShowItem>[];
  final seenCard = <String>{};
  void addCard(List<ShowSource> rows) {
    if (rows.isEmpty || cards.length >= 12) return;
    final group = cat.sourcesFor(rows.first.title,
        year: rows.first.year,
        type: rows.first.type,
        season: filter.season > 0 ? filter.season : rows.first.season,
        preferredSite: rows.first.site);
    final item = cat._item(group.isEmpty ? rows : group,
        anime: rows.any((s) => s.isAnime));
    if (showItemAdult(item)) return;
    if (seenCard.add(item.id)) cards.add(item);
  }

  for (final k in trustedTitleKeys.take(6)) {
    addCard(groupRows[k]!);
  }
  if (similarAsk && cards.isNotEmpty) {
    // Similar = same-genre anime/series, never the title itself.
    final seed = cards.first;
    final seedGenres = <String>{
      for (final s in seed.sources)
        for (final g in _aiGenresOf(s)) showNorm(g),
    };
    final scored = <(double, ShowSource)>[];
    for (final s in cat.sources) {
      if (!s.hasVideo || s.key == seed.sources.first.key) continue;
      if (seed.sources.any((x) => x.isAnime) && !s.isAnime) continue;
      var overlap = 0;
      for (final g in _aiGenresOf(s)) {
        if (seedGenres.contains(showNorm(g))) overlap++;
      }
      if (overlap < 2) continue;
      scored.add((overlap * 10 + _aiRatingOf(s) * 3, s));
    }
    scored.sort((a, b) => b.$1.compareTo(a.$1));
    final seenKey = <String>{};
    for (final e in scored) {
      if (cards.length >= 12) break;
      if (seenKey.add(e.$2.key)) addCard([e.$2]);
    }
    // The seed title/franchise itself is not a recommendation.
    final seedKey = seed.sources.first.key;
    cards.removeWhere((c) =>
        c.sources.any((s) => s.key == seedKey) ||
        showNorm(c.title).startsWith(showNorm(seed.title)));
  } else if (trustedTitleKeys.isEmpty) {
    for (final k in filterKeys) {
      if (cards.length >= 12) break;
      addCard(filterGroups[k]!);
    }
  }
  // No trusted title + no filter = honestly no cards. Weak
  // one-word overlaps used to seat unrelated titles as 'verified'.

  final facts = StringBuffer()
    ..writeln(_aiStatsLine)
    ..writeln('QUESTION FILTER: type=${filter.type.isEmpty ? 'any' : filter.type} '
        'genre=${filter.genre.isEmpty ? 'any' : filter.genre} '
        'lang=${filter.lang.isEmpty ? 'any' : filter.lang} '
        'site=${filter.site.isEmpty ? 'any' : filter.site} '
        'year=${filter.year > 0 ? filter.year : (filter.yearFrom > 0 ? '${filter.yearFrom}-${filter.yearTo}' : 'any')} '
        'season=${filter.season > 0 ? filter.season : 'any'} '
        'quality>=${filter.quality > 0 ? filter.quality : 'any'} '
        'dub=${filter.dub ? 'yes' : 'any'}')
    ..writeln(recFilter && !countAsk
        ? 'FILTER MATCHES: $filterRows rows / $filterCardCount cards '
            'in the whole catalogue match the filter above.'
        : 'FILTER MATCHES: no recommendation filter asked.')
    ..writeln(trustedTitleKeys.isEmpty
        ? 'TITLE MATCH: no exact catalogue title matched the question words.'
        : 'TITLE MATCH: ${trustedTitleKeys.length} catalogue card(s) matched '
            'the title words (exact/fuzzy).')
    ..writeln(trustedTitleKeys.isNotEmpty && filter.active
        ? 'TITLE+FILTER: ${cards.expand((c) => c.sources).where((s) => _aiMatches(s, filter)).length} '
            'of the matched title sources satisfy the asked filter '
            '(quality/dub/lang/season); if 0, say that exact '
            'combination is not proven in the catalogue.'
        : 'TITLE+FILTER: n/a')
    ..writeln('VERIFIED CARDS (only these may be recommended as '
        'available in Onair):');
  for (final c in cards) {
    facts.writeln(_aiCardFact(c, askedSeason: filter.season));
  }
  if (cards.isEmpty) {
    facts.writeln('- none matched. Say honestly it was not found in '
        'the catalogue; do not invent availability.');
  }
  var text = facts.toString();
  if (text.length > 6000) text = text.substring(0, 6000);
  return ShowAiCatalogueEvidence(
      cards: cards, facts: text, totalRows: cat.sources.length);
}


/// Show AI through the Worker. [verifiedTitles] are catalogue titles the
/// answer may recommend; the Worker/model must not invent others. When
/// the caller passes none, verified titles are derived here from the
/// last user message against the catalogue (part 28).
Future<String> askShowAi(List<Map<String, String>> messages,
    {List<String> verifiedTitles = const [],
    String language = 'English'}) async {
  final r = await askShowAiWithCards(messages,
      verifiedTitles: verifiedTitles, language: language);
  return r.$1;
}

/// Same as [askShowAi] plus the verified catalogue cards behind the
/// answer, so the chat UI can seat exactly the titles the model was
/// allowed to recommend (poster/year/type/sources ride on the card).
Future<(String, List<ShowItem>)> askShowAiWithCards(
    List<Map<String, String>> messages,
    {List<String> verifiedTitles = const [],
    String language = 'English'}) async {
  if (!workerReady) {
    throw StateError('Show AI Worker endpoint is not set yet');
  }
  // Whole-catalogue evidence (~89k rows): exact/fuzzy title hits,
  // filter scan, aggregate counts. Caller titles are only a hint;
  // the evidence pack is what the model may claim from.
  ShowAiCatalogueEvidence? evidence;
  try {
    evidence = await showAiCatalogueEvidence(messages);
  } catch (_) {
    evidence = null;
  }
  final seenTitle = <String>{};
  var verified = <String>[
    for (final c in evidence?.cards ?? const <ShowItem>[])
      if (seenTitle.add(c.title)) c.title,
    for (final v in verifiedTitles)
      if (seenTitle.add(v)) v,
  ];
  // Worker contract: <=12 turns, each sliced at 2000 chars, last
  // turn must be the user, body <=64 KB. Blank/junk turns and a
  // trailing model turn 400'd the whole question.
  final turns = <Map<String, String>>[
    for (final m in messages)
      if ((m['text'] ?? '').trim().isNotEmpty)
        {
          'role': m['role'] == 'model' ? 'model' : 'user',
          'text': String.fromCharCodes((m['text'] ?? '').runes.take(2000)),
        }
  ];
  final tail = turns.length > 12 ? turns.sublist(turns.length - 12) : turns;
  if (tail.isEmpty || tail.last['role'] != 'user') {
    throw const FormatException('No user question for Show AI');
  }
  verified = [
    for (final t in verified.take(12))
      if (t.trim().isNotEmpty && !showAiAdultText(t))
        String.fromCharCodes(t.runes.take(160))
  ];
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
  // Primary Worker AI lane, then Workers AI backup route
  // (/ai-backup, env.AI binding server-side) when the primary
  // lane errors/empties. Same body + same safe-answer filter.
  Object? lastAiError;
  for (final aiPath in const <String>[kShowAiPath, '/ai-backup']) {
    try {
    final req =
        await client.postUrl(Uri.parse('$kShowWorkerBase$aiPath'));
    req.headers.contentType = ContentType.json;
    (await appCheckHeaders('$kShowWorkerBase$aiPath')).forEach(req.headers.set);
    req.add(utf8.encode(jsonEncode({
      'messages': tail,
      'language': language,
      'verifiedTitles': verified,
      'catalogue': evidence?.facts ?? '',
      'system':
          'You are Onair Show AI, completely separate from JAV AI. '
              'Help with movies, series and anime only. NEVER suggest '
              'adult, JAV, porn, hentai or erotic/adult web series '
              '(Ullu/ALTT type), even if the user asks or history '
              'mentions them; briefly say that belongs to the separate '
              '18+ JAV AI section and offer a normal movie/series/'
              'anime instead. Recommend only titles from verifiedTitles '
              'when suggesting something to watch in Onair; never '
              'invent a title. Personality: sleep-deprived best friend, '
              'dark/dry Instagram-comment humour, one-two line punchline '
              'then the helpful answer, never repeat a joke, jokes OFF '
              'when user is upset or has an app problem. Answer in '
              '$language only. CATALOGUE KNOWLEDGE: the facts below '
              'come from searching the WHOLE Onair Show catalogue '
              '(about 89k rows) for this question. For availability, '
              'counts, year, type, seasons, episodes, source '
              'websites, quality, dub, languages and rating, claim '
              'ONLY what the facts prove; if a detail is not in the '
              'facts, say it is not in the catalogue info you have '
              'instead of guessing. Rows are title-on-one-website, '
              'cards are merged titles - do not mix the two counts. '
              'When recommending, name the source website, quality '
              'and dub from the facts when present.\n'
              '${evidence?.facts ?? 'Catalogue facts unavailable this turn; do not claim availability.'}',
    })));
    final res = await req.close().timeout(const Duration(seconds: 35));
    final buf = StringBuffer();
    var bodyBytes = 0;
    await for (final chunk
        in res.transform(utf8.decoder).timeout(const Duration(seconds: 10))) {
      bodyBytes += utf8.encode(chunk).length; // bytes, not UTF-16 units
      if (bodyBytes > 1024 * 1024) throw const HttpException('too large');
      buf.write(chunk);
    }
    final body = buf.toString();
    if (res.statusCode != 200) {
      throw HttpException('Worker HTTP ${res.statusCode}');
    }
    final data = jsonDecode(body);
    if (data is Map) {
      final text = data['text'] ?? data['answer'] ?? data['reply'];
      if (text is String && text.trim().isNotEmpty) {
        client.close(force: true);
        return (_showAiSafe(text.trim(), language),
            evidence?.cards ?? const <ShowItem>[]);
      }
      // Tolerate a Worker that proxies the provider shape unchanged:
      // OpenAI choices[0].message.content / Gemini candidates parts.
      final choices = data['choices'];
      if (choices is List && choices.isNotEmpty && choices.first is Map) {
        final msg = (choices.first as Map)['message'];
        if (msg is Map && msg['content'] is String) {
          client.close(force: true);
          return (_showAiSafe(msg['content'] as String, language), evidence?.cards ?? const <ShowItem>[]);
        }
      }
      final candidates = data['candidates'];
      if (candidates is List &&
          candidates.isNotEmpty &&
          candidates.first is Map) {
        final content = (candidates.first as Map)['content'];
        final parts = content is Map ? content['parts'] : null;
        if (parts is List) {
          final joined = [
            for (final p in parts)
              if (p is Map && p['text'] is String) p['text'] as String,
          ].join();
          if (joined.trim().isNotEmpty) {
            client.close(force: true);
        return (_showAiSafe(joined.trim(), language),
                evidence?.cards ?? const <ShowItem>[]);
          }
        }
      }
    }
    throw const FormatException('Empty AI answer');
    } catch (e) {
      lastAiError = e;
    }
  }
  client.close(force: true);
  throw lastAiError ?? const FormatException('Empty AI answer');
}
