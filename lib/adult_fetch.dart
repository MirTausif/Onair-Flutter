// Adult / JAV / western fetching for Onair Flutter.
//
// Self-contained: no API keys, no new packages. Only dart:io HttpClient,
// rootBundle assets and the existing bridge prefs (via adult.dart).
//
// Catalogue assets (coordinator: add to pubspec flutter/assets):
//   - indian-logos.js  (window.INDIAN_PLATFORM_LOGOS + window.JAVCAT_B85)
//   - newcat.js        (window.NEWCAT_B85  + window.JAVCAT2_B85)
//   - newcat2.js       (window.NEWCAT2_B85, Show catalogue, not used here)
// JAV rows: [code, site, title, poster, url, unc, siteName, sources]
//   sources: [[site, url, tier], ...] — third field is PROOF TIER
//   (1/2/3), never an uncensored flag. The U badge comes only from
//   proven uncensored markers in title/source (see below), never
//   from tier and never from the row-level unc field.
// B85 = custom base85 (alphabet below) of gzip(JSON), ported 1:1 from the
// old index.html mlCatB85() decoder. Verified by decoding both files in
// Python: JAVCAT 42974 rows, JAVCAT2 42973 rows, Indian logos 94 entries.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data' show BytesBuilder, Uint8List;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;

import 'bridge.dart'
    show
        getPref,
        isAdStreamUrl,
        isHardAdStreamUrl,
        isLoopbackOrMetadataHost,
        miniPlaybackActive,
        nativeHiddenPage,
        nativeHttpText,
        setPref;
import 'data_server.dart';
import 'i18n.dart' show tr;
import 'show_fetch.dart'
    show extractDirectStream, isDirectStreamUrl, isLandingEmbedUrl,
        probeStreamUrl, resolveDoodPassMd5;

/// Existing Onair Worker. Keys live in the Worker, never in the app.
const String adultWorkerUrl = 'https://onair-ai.tausif01729.workers.dev';

const String _ua =
    'Mozilla/5.0 (Linux; Android 13; RMX3363) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36';

/// xHamster serves its mobile UA a 35 KB shell on /search/<q>
/// (no videoThumbProps, no cards; live 2026-12-25) while the
/// desktop UA gets the full initials JSON. Only xHamster fetches
/// carry this; every other site keeps the phone UA/cookies.
const String _desktopUa =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/124.0 Safari/537.36';

// ---------------------------------------------------------------- models

/// Proven uncensored markers only. 'Mosaic' in these listings means
/// uncensored (old-app rule); -MR is the decensored suffix. A proof
/// tier, a site category, or a row flag is NOT proof for the badge.
final RegExp _uncMarkerRe = RegExp(
    r'uncensored|decensored|mosaic|\bleak(?:ed)?\b|-MR\b',
    caseSensitive: false);

bool hasUncensoredMarker(String text) => _uncMarkerRe.hasMatch(text);


// ------------------------------------------ slow page reading (meter)
/// Last time reading a website page blocked the screen for 150 ms or
/// more: shown in the FPS meter.
String slowPage = '';
final List<(int, String)> _slowLog = <(int, String)>[];

/// Adult category rows loading / queued, for the FPS meter.
String rowLoad = '';
DateTime? slowPageAt;
final Stopwatch _pageClock = Stopwatch()..start();
int _pageNotedUs = -1;

/// Clock for [noteSlow] callers outside this file.
int slowClockUs() => _pageClock.elapsedMicroseconds;

void noteSlow(String label, int startUs) {
  final int now = _pageClock.elapsedMicroseconds;
  final int ms = (now - startUs) ~/ 1000;
  // An outer block that contains an already noted one is skipped.
  if (ms < 150 || startUs <= _pageNotedUs) return;
  _pageNotedUs = now;
  // The 8 worst of the whole session (@ = seconds since the first
  // timed work), so one final screenshot shows everything.
  _slowLog.add((ms, '$label ${ms}ms @${now ~/ 1000000}s'));
  _slowLog.sort(((int, String) a, (int, String) b) => b.$1 - a.$1);
  if (_slowLog.length > 8) _slowLog.removeLast();
  slowPage = _slowLog.map(((int, String) e) => e.$2).join('\n');
  slowPageAt = DateTime.now();
}

/// Runs [body] and times every unbroken piece of work it does,
/// including the parts after each await.
R _timedPage<R>(String label, R Function() body) {
  return runZoned(body,
      zoneSpecification: ZoneSpecification(
        run: <T>(Zone self, ZoneDelegate parent, Zone zone, T Function() f) {
          final int start = _pageClock.elapsedMicroseconds;
          try {
            return parent.run(zone, f);
          } finally {
            noteSlow(label, start);
          }
        },
        runUnary: <T, A>(Zone self, ZoneDelegate parent, Zone zone,
            T Function(A) f, A a) {
          final int start = _pageClock.elapsedMicroseconds;
          try {
            return parent.runUnary(zone, f, a);
          } finally {
            noteSlow(label, start);
          }
        },
        runBinary: <T, A, B>(Zone self, ZoneDelegate parent, Zone zone,
            T Function(A, B) f, A a, B b) {
          final int start = _pageClock.elapsedMicroseconds;
          try {
            return parent.runBinary(zone, f, a, b);
          } finally {
            noteSlow(label, start);
          }
        },
      ));
}

/// Large catalogue assets are split into .partN files for GitHub push
/// size limits; joining them restores the exact original file.
Future<String> _loadParts(String name, int parts) async {
  final chunks = await Future.wait(<Future<String>>[
    for (int i = 1; i <= parts; i++) rootBundle.loadString('$name.part$i'),
  ]);
  return chunks.join();
}

/// Canonical site id: catalogue rows carry display spellings
/// ('Fullporn', 'JavMost') while live search carries ids
/// ('fullporn', 'javmost'). Without this, one website showed as
/// two Where/Source rows, adultSiteName missed, backup-domain
/// and javSites checks missed, and every dedupe key split.
Map<String, String>? _canonicalSiteCache;

String canonicalSiteId(String raw) {
  final String key =
      raw.trim().toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '');
  if (key.isEmpty) return '';
  // Built once: JavSource construction runs per catalogue
  // source (100k+), a per-call site loop would lag hub load.
  Map<String, String>? cache = _canonicalSiteCache;
  if (cache == null) {
    String flat(String v) =>
        v.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '');
    cache = <String, String>{
      for (final AdultSite s in allAdultSites) flat(s.id): s.id,
      for (final AdultSite s in allAdultSites) flat(s.name): s.id,
      '123av': 'njav', 'javdoe': 'javhd', 'javhdz': 'javhd',
      'missavws': 'missav', 'missavai': 'missav',
      'missavlive': 'missav', 'javggnet': 'javgg',
      'javggcom': 'javgg', 'javgigaicu': 'javgiga',
      'javgigacom': 'javgiga', 'bestjavporncom': 'bestjavporn',
      'bestjavpornme': 'bestjavporn', 'bestjavporntv': 'bestjavporn',
      'fullpornto': 'fullporn',
      'xmoviesite': 'xmovies', 'supjavcom': 'supjav',
      'javmostws': 'javmost',
    };
    _canonicalSiteCache = cache;
  }
  return cache[key] ?? raw.trim();
}

class JavSource {
  // [proven] overrides the site/url marker check when the listing
  // title that produced this exact source carried the marker.
  JavSource(String site, this.url, this.tier,
      {bool? proven, this.pageUrl = ''})
      : site = canonicalSiteId(site),
        uncensored = proven ?? hasUncensoredMarker('$site $url');
  final String site;
  final String url;
  // Title page this source came from when [url] is itself an embed
  // (xMovies catalogue dood/mixdrop/streamtape rows): the embed
  // fetch + player Referer must be the title page the browser
  // iframe sat on, never the embed URL referring to itself, and
  // Where/report must name the title page, not myvidplay & co.
  final String pageUrl;
  final int tier; // catalogue proof tier 1/2/3, -1/0 unknown
  // Per-source U: marker in THIS source's site/url only. A title
  // marker must not badge every source row of the card.
  final bool uncensored;
  String get name => adultSiteName(site);
}

class JavItem {
  JavItem({
    required this.code,
    required this.site,
    required this.title,
    required this.poster,
    required this.url,
    required this.siteName,
    required this.sources,
    this.durationSec = 0,
    this.views = 0,
  });
  final String code;
  final String site;
  final String title;
  String poster;
  final String url;
  final String siteName;
  final List<JavSource> sources;
  final int durationSec;
  // Real listing view count when the card itself carried one
  // ("1.2K views"); 0 = unknown, never invented for the UI.
  final int views;
  // Second real poster for the same video (duplicate catalogue row
  // or a live listing from another site). The primary poster host
  // can hotlink-block (21,941 catalogue posters sit on
  // javtiful.com and rendered as blank placeholder cards on the
  // phone); the card tries primary -> Worker proxy -> this alt
  // before any placeholder. Mutable: live merge fills it later.
  String posterAlt = '';
  // Proof this item really is JAV, set only by a constructor with
  // evidence: a JAV catalogue row, or a western listing whose own
  // title text carried a hyphenated code with a catalogue-known
  // prefix. A tube video id in the URL (XNXX video-gaxo542) is
  // NOT proof and must never become a code/studio/U identity.
  bool javProven = false;
  // Javtiful Shorts API only: direct HLS stream of the short (m3u8)
  // and the actress slug, '' for every other item.
  String shortMedia = '';
  String actSlug = '';
  // Real actress name from the Shorts API (actress.name). The reel
  // profile chip must use this, never guess from the caption:
  // "MOON-044 Hayama Sayuri Part 2" tail-guessing lost the name
  // and the whole chip vanished (Ruposh 2026-12-24).
  String actName = '';
  // Javtiful Shorts API extras for the reel UI (0/'' = unknown).
  String actAvatar = '';
  int likes = 0;
  int comments = 0;
  // Real Javtiful Shorts caption + hashtags (old reel "more..."
  // expands these). ''/empty for every non-Shorts item; the card
  // title stays the CODE Name Part N label.
  String shortCaption = '';
  List<String> shortTags = <String>[];
  // JavTrailers Shorts (random user uploads, Ruposh 2026-12-27):
  // live flag + quality label from the shorts page ("1080p"); the
  // uploader handle rides actName/actSlug and no profile opens.
  bool shortLive = false;
  String shortQuality = '';
  bool get isTrailerShort => site == 'javtrailers';
  // RedGIFs JAV niche uploads (Ruposh 2026-12-27): ONLY the
  // jav-japanese-adult-video niche, nothing else from RedGIFs.
  // Same upload-short UI as JavTrailers: @handle only, no
  // profile/Follow opens from the reel.
  bool get isRedgifsShort => site == 'redgifsjav';
  bool get isUploadShort => isTrailerShort || isRedgifsShort;
  String get shortReferer => isTrailerShort
      ? 'https://javtrailers.com/shorts'
      : isRedgifsShort
          ? 'https://www.redgifs.com/niches/jav-japanese-adult-video'
          : 'https://javtiful.com/shorts';
  void addPosterAlt(String url) {
    final String u = url.trim();
    if (u.isEmpty || u == poster || u == posterAlt) return;
    if (!isRealPosterUrl(u)) return;
    // Prefer an alt on a different host than the primary: a second
    // URL on the same blocked host does not unblock the card.
    if (posterAlt.isNotEmpty &&
        Uri.tryParse(posterAlt)?.host != Uri.tryParse(poster)?.host &&
        Uri.tryParse(u)?.host == Uri.tryParse(poster)?.host) {
      return;
    }
    posterAlt = u;
  }

  bool? _provenCache;
  int _provenKey = -1;

  /// Proven JAV identity: catalogue row / title-code proof flag, a
  /// JAV site or JAV source, an unknown host whose code is in the
  /// catalogue (Collect mirror), or a known non-JAV listing whose
  /// title itself carries that hyphenated code with a known
  /// prefix. Everything else (western tube id extracted from a
  /// URL, word-number title fragment) is not JAV: no code
  /// headline, no studio chip, no U badge. Cached like the U
  /// cache; catalogue-load in the key because exact()/hasPrefix
  /// answers change when the catalogue lands.
  bool get isProvenJav {
    final int key =
        sources.length * 2 + (JavCatalogue.instance.loaded ? 1 : 0);
    if (_provenCache != null && _provenKey == key) {
      return _provenCache!;
    }
    _provenKey = key;
    bool proven = javProven ||
        isJavSiteId(site) ||
        sources.any((JavSource s) => isJavSiteId(s.site));
    if (!proven && code.isNotEmpty) {
      if (adultSiteTag(site).isEmpty) {
        proven = JavCatalogue.instance.exact(code) != null;
      } else if (title.trim().toUpperCase() != normalizeCode(code)) {
        proven = provenWesternJavCode(title) == normalizeCode(code);
      }
    }
    return _provenCache = proven;
  }

  bool? _uncCache;
  int _uncSrcLen = -1;

  /// Card/poster U: proven JAV only, then marker in code/title or
  /// any source proven. A western title/source saying
  /// "uncensored/mosaic" is not the JAV U badge (XNXX/Sxyprn
  /// screenshot 2026-12-24). Cached (regex per card build was
  /// scroll cost); sources length in the key because catalogue
  /// merge appends sources later.
  bool get isUncensored {
    final int key =
        sources.length * 2 + (JavCatalogue.instance.loaded ? 1 : 0);
    if (_uncCache != null && _uncSrcLen == key) {
      return _uncCache!;
    }
    _uncSrcLen = key;
    return _uncCache = isProvenJav &&
        (hasUncensoredMarker('$code $title') ||
            sources.any((JavSource s) => s.uncensored));
  }
  String get prefix {
    final int i = code.indexOf('-');
    return i > 0 ? code.substring(0, i).toUpperCase() : code.toUpperCase();
  }
}

/// One playable server row under a source page.
class AdultServer {
  AdultServer({
    required String site,
    required this.pageUrl,
    required this.name,
    this.streamUrl = '',
    this.embedUrl = '',
    this.quality = 0,
    this.uncensored = false,
    this.rank = 50,
    this.referer = '',
  }) : site = canonicalSiteId(site);
  final String site;
  final String pageUrl;
  final String name;
  String streamUrl;
  String embedUrl;
  final int quality; // 2160/1080/720... 0 = unknown
  bool uncensored; // marker-proven only, never proof tier
  // Old JAV_DR / xm rank: lower plays first among embeds (SupJav
  // EVS 0 < VAS 1 < LUC 2 < ST 3 < VOE 4 < FST 5 < TV 6).
  final int rank;
  // Referer the stream/embed host demands (javhdz.today needs the
  // JavHD/JavSeen title page); '' = use pageUrl.
  String referer;
  // -1 unknown/checking, 0 proven dead (red), 1 unknown/slow (yellow),
  // 2 stream-proven playable (green). Green is ONLY set by probeStream().
  int status = -1;
  String get playUrl => streamUrl.isNotEmpty ? streamUrl : embedUrl;
}

class AdultSite {
  const AdultSite(this.id, this.name, this.base, this.searchPath, this.tag,
      {this.backups = const <List<String>>[],
      this.browsePath = '/',
      this.pagePath = '',
      this.browsePagePath = ''});
  final String id;
  final String name;
  final String base;
  // {q}=percent, {p}=plus, {d}=dash-lower, {u}=underscore-lower
  final String searchPath;
  final String tag; // jav | adult | western | exclusive | hentai | indian
  final List<List<String>> backups; // [base, searchPath] fallback only
  final String browsePath;
  // Old TB_SITES pg: search page 2+ template ({n}=page, {n0}=page-1);
  // '' = old app had no pg for this site, page 2+ is never invented.
  final String pagePath;
  // Browse page 2+ template (old jls/htUrl), same placeholders.
  final String browsePagePath;

  String searchUrl(String q, {int page = 1}) => base +
      fillPath(page > 1 && pagePath.isNotEmpty ? pagePath : searchPath, q,
          page: page);
  String browseUrl({int page = 1}) => base +
      fillPath(
          page > 1 && browsePagePath.isNotEmpty ? browsePagePath : browsePath,
          '',
          page: page);
}

String fillPath(String path, String q, {int page = 1}) {
  final String pct = Uri.encodeComponent(q.trim());
  final String plus = pct.replaceAll('%20', '+');
  final String dash = q
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  // Non-Latin queries (actress/studio names) dash to '' and would
  // search '/search//' — fall back to the percent form there.
  final String und = dash.replaceAll('-', '_');
  // JavGG backup (old FB): /search/CODE--NUM/ — upper prefix, double
  // dash; a non-code query keeps the plain dash form.
  final RegExpMatch? gm =
      RegExp(r'^([a-z]{2,8})-(\d{2,7})$').firstMatch(dash) ??
          RegExp(r'^([a-z]{2,8})(\d{2,7})$').firstMatch(dash);
  final String gg = gm == null
      ? dash
      : '${gm.group(1)!.toUpperCase()}--${gm.group(2)}';
  return path
      .replaceAll('{q}', pct)
      .replaceAll('{p}', plus)
      .replaceAll('{u}', und.isEmpty ? pct : und)
      .replaceAll('{g}', gg.isEmpty ? pct : gg)
      .replaceAll('{d}', dash.isEmpty ? pct : dash)
      .replaceAll('{n30}', '${(page - 1) * 30}')
      .replaceAll('{n0}', '${page - 1}')
      .replaceAll('{n}', '$page');
}

/// The 12 JAV live-search sites, search paths copied from old TB_SITES,
/// backup domains from the old FB fallback block (main fail only).
const List<AdultSite> javSites = <AdultSite>[
  AdultSite('supjav', 'SupJav', 'https://supjav.com', '/?s={p}', 'jav',
      pagePath: '/page/{n}/?s={p}', browsePagePath: '/page/{n}/'),
  AdultSite('missav', 'MissAV', 'https://missav.ws', '/en/search/{q}', 'jav',
      backups: <List<String>>[
        <String>['https://missav.ai', '/en/search/{q}'],
        <String>['https://missav.live', '/en/search/{q}'],
      ],
      browsePath: '/en/new', browsePagePath: '/en/new?page={n}'),
  AdultSite('javgg', 'JavGG', 'https://javgg.net', '/?s={p}', 'jav',
      backups: <List<String>>[
        <String>['https://javgg.com', '/search/{g}/'],
      ],
      pagePath: '/page/{n}/?s={p}',
      browsePagePath: '/page/{n}/'),
  AdultSite(
      'bestjavporn', 'BestJavPorn', 'https://www.bestjavporn.com',
      '/search/{q}/', 'jav',
      backups: <List<String>>[
        <String>['https://bestjavporn.me', '/?s={p}'],
      ]),
  AdultSite('javtiful', 'Javtiful', 'https://javtiful.com',
      '/en/search?q={p}', 'jav',
      browsePath: '/main'),
  AdultSite('javgiga', 'JAV GIGA', 'https://javgiga.icu', '/?s={p}', 'jav',
      backups: <List<String>>[
        <String>['https://javgiga.com', '/?s={p}'],
      ],
      pagePath: '/page/{n}/?s={p}',
      browsePagePath: '/page/{n}/'),
  AdultSite('javguru', 'Jav Guru', 'https://jav.guru', '/?s={p}', 'jav',
      pagePath: '/page/{n}/?s={p}', browsePagePath: '/page/{n}/'),
  AdultSite('javmost', 'JavMost', 'https://www.javmost.ws', '/search/{q}/',
      'jav',
      browsePath: '/category/all/page/1/',
      browsePagePath: '/category/all/page/{n}/'),
  AdultSite('kissjav', 'KissJav', 'https://kissjav.li', '/search/{d}/', 'jav',
      browsePath: '/categories/jav/',
      browsePagePath: '/categories/jav/{n}/'),
  AdultSite('javhd', 'JavHD', 'https://javhd.today', '/search/video/?s={p}',
      'jav',
      // Old jls: recent section ajax, page 2+ empty in old app.
      browsePath: '/?ajax=fp_section&s=recent',
      backups: <List<String>>[
        <String>['https://javdoe.sh', '/search/video/?s={p}'],
      ]),
  AdultSite('javseen', 'JavSeen', 'https://javseen.tv',
      '/search/video/?s={p}', 'jav',
      // Old jls: /recent/[n/]?ajax=browse_videos.
      browsePath: '/recent/?ajax=browse_videos',
      pagePath: '/search/video/?s={p}&page={n}',
      browsePagePath: '/recent/{n}/?ajax=browse_videos'),
  AdultSite('njav', 'nJAV', 'https://123av.com', '/en/search?keyword={p}',
      'jav',
      // Daily-new (verified live 2026-12-24): old /en/recent-update/
      // now 404s; /en/all?sort=today is today's list, page=N paged.
      browsePath: '/en/all?sort=today',
      browsePagePath: '/en/all?sort=today&page={n}',
      pagePath: '/en/search?keyword={p}&page={n}'),
];

/// Old TB_SITES western tube sites (build-91) + FullPorn/xMovies/
/// PissVids/AnalVids/HQPorner/Trexporn. Search paths copied from
/// old TB_SITES p:; studio search still uses its explicit order
/// list, so these never enter Studio search ahead of FullPorn.
// Daily-new browse paths live-verified 2026-12-24 (VM): XVideos
// /new/1, Pornhub /video?o=mr, Porntrex /videos/, Noodle /now,
// Sxyprn /latest.html, xHamster /newest, FullPorn/HQPorner KVS
// /latest-updates/. XNXX home is JS-built (0 static cards) and
// Eporner home is category tiles: XNXX rides the hidden-render
// fallback in genericAdultList, Eporner browse uses its API
// (order=latest). PissVids/AnalVids/xMovies/Trexporn homes are
// already newest-first. Search paths are the redirect targets
// (Porntrex /search/<q>/, xHamster /search/<q>) so no hop is wasted.
const List<AdultSite> westernSites = <AdultSite>[
  AdultSite('xvideos', 'XVideos', 'https://www.xvideos.com',
      '/?k={p}', 'adult',
      pagePath: '/?k={p}&p={n0}',
      browsePath: '/new/1',
      browsePagePath: '/new/{n}'),
  AdultSite('xnxx', 'XNXX', 'https://www.xnxx.com', '/search/{u}',
      'adult', pagePath: '/search/{u}/{n0}'),
  AdultSite('pornhub', 'Pornhub', 'https://www.pornhub.com',
      '/video/search?search={p}', 'adult',
      pagePath: '/video/search?search={p}&page={n}',
      browsePath: '/video?o=mr',
      browsePagePath: '/video?o=mr&page={n}'),
  AdultSite('eporner', 'Eporner', 'https://www.eporner.com',
      '/search/{d}/', 'adult', pagePath: '/search/{d}/{n}/'),
  AdultSite('porntrex', 'Porntrex', 'https://porntrex.porn',
      '/search/{d}/', 'adult',
      pagePath: '/search/{d}/{n}/',
      browsePath: '/videos/'),
  AdultSite('noodlemagazine', 'Noodlemagazine',
      'https://noodlemagazine.com', '/video/{q}', 'adult',
      pagePath: '/video/{q}?p={n0}',
      browsePath: '/now'),
  AdultSite('sxyprn', 'Sxyprn', 'https://sxyprn.com', '/{d}.html',
      'adult',
      // Search pages are 30-offset (live 2026-12-25: /Dap.html
      // pagination links ?page=30/60/..., page=30 hrefs disjoint
      // from page 1). {n30} = (page-1)*30 in fillPath.
      pagePath: '/{d}.html?page={n30}',
      browsePath: '/latest.html'),
  AdultSite('xhamster', 'xHamster', 'https://xhamster.com',
      '/search/{d}', 'adult',
      pagePath: '/search/{d}?page={n}',
      browsePath: '/newest'),
  AdultSite('fullporn', 'FullPorn', 'https://www.fullporn.to',
      '/search/{d}/', 'adult',
      pagePath: '/search/{d}/{n}/',
      browsePath: '/latest-updates/',
      browsePagePath: '/latest-updates/{n}/'),
  AdultSite('xmovies', 'xMovies', 'https://xmovies.site', '/search/{d}/',
      'adult', pagePath: '/search/{d}/{n}/'),
  AdultSite('pissvids', 'PissVids', 'https://pissvids.com', '/search/{q}',
      'adult', pagePath: '/search/{q}/{n}?size=99'),
  AdultSite('analvids', 'AnalVids', 'https://www.analvids.com',
      '/search/{q}', 'adult', pagePath: '/search/{q}/{n}?size=99'),
  AdultSite('hqporner', 'HQPorner', 'https://hqporner.com', '/?q={p}',
      'adult',
      pagePath: '/?q={p}&p={n}',
      browsePath: '/latest-updates/',
      browsePagePath: '/latest-updates/{n}/'),
  AdultSite('trexporn', 'Trexporn', 'https://www.trexporn.net',
      '/search/{d}', 'adult',
      // Live 2026-12-25: /search/dap/2 = next 60 hrefs, disjoint;
      // ?page=2 ignores the param and repeats page 1.
      pagePath: '/search/{d}/{n}'),
];

/// Adult web-series sites (old TB_SITES ow:1: ZMaal / Aagmaal /
/// IsitMaal). Search paths + browse from old index; IsitMaal browse
/// is its uncut category (old uc[0]), ZMaal home has no cards so
/// browse is its /latest list. Cards come from _parseArticleListing:
/// on ZMaal the poster/title sit OUTSIDE the (empty) anchor, so the
/// generic anchor parser showed blank posters / nav links.
const List<AdultSite> webSeriesSites = <AdultSite>[
  AdultSite('zmaal', 'ZMaal', 'https://zmaal.net', '/?s={p}', 'webseries',
      browsePath: '/latest',
      pagePath: '/page/{n}/?s={p}',
      browsePagePath: '/latest/page/{n}/'),
  AdultSite('aagmaal', 'Aagmaal', 'https://aagmaal.com', '/search/{p}/',
      'webseries',
      pagePath: '/search/{p}/page/{n}/',
      browsePagePath: '/page/{n}/'),
  AdultSite('isitmaal', 'IsitMaal', 'https://isitmaal.com', '/?s={p}',
      'webseries',
      browsePath: '/category/uncut-web-series/',
      pagePath: '/page/{n}/?s={p}',
      browsePagePath: '/category/uncut-web-series/page/{n}/'),
];

/// Exclusive top-4 (old ES_DATA order: LeakGallery, PimpBunny,
/// EroThots, Fapello via sport Worker /lg /pb /et /fp).
const List<AdultSite> exclusiveSites = <AdultSite>[
  AdultSite('leakgallery', 'LeakGallery', 'https://leakgallery.com',
      '/search/{d}/', 'exclusive'),
  AdultSite('pimpbunny', 'PimpBunny', 'https://pimpbunny.com',
      '/search/{d}/', 'exclusive'),
  AdultSite('erothots', 'EroThots', 'https://erothots.is', '/search/{d}/',
      'exclusive',
      backups: <List<String>>[
        <String>['https://erothots1.com', '/search/{d}/'],
      ]),
  AdultSite('fapello', 'Fapello', 'https://fapello.com', '/search/{d}/',
      'exclusive'),
];

/// Wetreel (old wr* reel: RedGIFs / TikPorn / Pornhub Shorties) +
/// Reddit reel source. Toggles only; feed is fetchWetreelReels().
const List<AdultSite> wetreelSites = <AdultSite>[
  AdultSite('wetreel', 'Wetreel', 'https://www.redgifs.com', '/gifs/{q}',
      'exclusive'),
  AdultSite('tikporn', 'TikPorn', 'https://tik.porn', '/?s={q}',
      'exclusive'),
  AdultSite('shorties', 'Pornhub Shorties', 'https://www.pornhub.com',
      '/shorties/', 'exclusive',
      browsePath: '/shorties/'),
  AdultSite('reddit', 'Reddit', 'https://www.reddit.com',
      '/search/?q={q}&type=link', 'exclusive',
      browsePath: '/r/nsfw/'),
];

/// Hentai = old HT_SITES only. Rule34Video stays paused (2026-12-21:
/// surface hidden, code kept in old app) so it is not listed here.
const List<AdultSite> hentaiSites = <AdultSite>[
  AdultSite('hanime', 'Hanime', 'https://hanime.tv',
      '/search?q={q}&order=created_at_desc', 'hentai',
      browsePath: '/search?order=created_at_desc',
      pagePath: '/search?q={q}&order=created_at_desc&page={n}',
      browsePagePath: '/search?order=created_at_desc&page={n}'),
  AdultSite('hentaihaven', 'HentaiHaven', 'https://hentaihaven.xxx',
      '/search/?q={q}', 'hentai',
      browsePath: '/watch/',
      pagePath: '/search/?q={q}&page={n}',
      browsePagePath: '/watch/page/{n}/'),
];

List<AdultSite> get allAdultSites => <AdultSite>[
      ...javSites,
      ...westernSites,
      ...webSeriesSites,
      ...exclusiveSites,
      ...wetreelSites,
      ...hentaiSites
    ];

String adultSiteName(String id) {
  final String cid = canonicalSiteId(id);
  for (final AdultSite s in allAdultSites) {
    if (s.id == cid) return s.name;
  }
  const Map<String, String> extra = <String, String>{
    'javguru': 'Jav Guru',
    'javgiga': 'JAV GIGA',
    'javmost': 'JavMost',
    'javseen': 'JavSeen',
    'njav': 'nJAV',
    'supjav': 'SupJav',
    'missav': 'MissAV',
    'javgg': 'JavGG',
    'bestjavporn': 'BestJavPorn',
    'javtiful': 'Javtiful',
    'javtrailers': 'JavTrailers',
    'redgifsjav': 'RedGIFs',
  };
  return extra[cid] ?? (cid.isEmpty ? id : cid);
}

/// Site-kind guards: JAV section/search/Where/Source is ONLY the
/// 12 javSites; western/adult (Sxyprn, XVideos, ...) is a separate
/// lane and must never merge into a JAV detail (Ruposh screenshot
/// 2026-12-24: MLMM-066 Where filled with Sxyprn rows).
bool isJavSiteId(String id) {
  final String cid = canonicalSiteId(id);
  return javSites.any((AdultSite s) => s.id == cid);
}

/// Tag of a site id/display spelling ('jav' | 'adult' |
/// 'webseries' | 'exclusive' | 'hentai'), '' when unknown.
String adultSiteTag(String id) {
  final String cid = canonicalSiteId(id);
  for (final AdultSite s in allAdultSites) {
    if (s.id == cid) return s.tag;
  }
  return '';
}

// ------------------------------------------------------------- catalogue

const String _b85Alpha =
    r'0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!#$%&()*+-;<=>?@^_`{|}~';

/// Port of old mlCatB85(): custom base85 -> bytes (gzip payload).
Uint8List b85Decode(String s) {
  final List<int> table = List<int>.filled(128, 84);
  for (int i = 0; i < 85; i++) {
    table[_b85Alpha.codeUnitAt(i)] = i;
  }
  final int n = s.length;
  final Uint8List out =
      Uint8List((n ~/ 5) * 4 + (n % 5 != 0 ? n % 5 - 1 : 0));
  int p = 0;
  for (int i = 0; i < n; i += 5) {
    final int r = (n - i) < 5 ? n - i : 5;
    int v = 0;
    for (int a = 0; a < 5; a++) {
      v = 85 * v + (a < r ? table[s.codeUnitAt(i + a) & 127] : 84);
    }
    if (r > 1) out[p++] = (v >> 24) & 255;
    if (r > 2) out[p++] = (v >> 16) & 255;
    if (r > 3) out[p++] = (v >> 8) & 255;
    if (r > 4) out[p++] = v & 255;
  }
  return out;
}

String _extractB85(String js, String name) {
  final String key = 'window.$name="';
  final int a = js.indexOf(key);
  if (a < 0) return '';
  final int start = a + key.length;
  final int end = js.indexOf('";', start);
  if (end < 0) return '';
  return js.substring(start, end);
}

/// Extract one `window.NAME=<json>;` value (balanced, string-aware).
dynamic _extractJsonWindow(String js, String name) {
  final String key = 'window.$name=';
  final int a = js.indexOf(key);
  if (a < 0) return null;
  int i = a + key.length;
  while (i < js.length && (js[i] == ' ' || js[i] == '\n')) i++;
  final int start = i;
  int depth = 0;
  bool inStr = false;
  bool esc = false;
  for (; i < js.length; i++) {
    final String c = js[i];
    if (inStr) {
      if (esc) {
        esc = false;
      } else if (c == '\\') {
        esc = true;
      } else if (c == '"') {
        inStr = false;
      }
      continue;
    }
    if (c == '"') inStr = true;
    if (c == '{' || c == '[') depth++;
    if (c == '}' || c == ']') {
      depth--;
      if (depth == 0) {
        try {
          return jsonDecode(js.substring(start, i + 1));
        } catch (e) {
          return null;
        }
      }
    }
  }
  return null;
}

Map<String, dynamic> _indianLogosOf(String indian) {
  try {
    final int brace = indian.indexOf('{');
    final int javAt = indian.indexOf('window.JAVCAT_B85');
    if (brace >= 0 && javAt > brace) {
      String seg = indian.substring(brace, javAt).trim();
      if (seg.endsWith(';')) seg = seg.substring(0, seg.length - 1);
      final dynamic d = jsonDecode(seg);
      if (d is Map) return Map<String, dynamic>.from(d);
    }
  } catch (e) {
    if (kDebugMode) debugPrint('indian logos parse failed: $e');
  }
  return <String, dynamic>{};
}

/// Logo-only parse, isolate via compute(). Input:
/// [indianLogosJs, javStudiosJs]. Output: [indianLogos,
/// javAirLogos, javAirQueues, stList, stLogos, jvhOrd, jvhLogo,
/// jvhLogoBg]. Studio logos used to publish only after the whole
/// catalogue (b85+gzip+JSON of ~96k rows, items, indexes, search
/// text) finished building, so the Adult/JAV studio strips sat on
/// "Studio logos loading…" / letter tiles for ~6s (problems
/// 16/51/89/90) even though the logo JSONs themselves parse in
/// tens of ms. This branch publishes them first; the catalogue
/// build continues in parallel, unchanged.
List<dynamic> _parseLogoAssets(List<String> assets) {
  final String indianJs = assets[0];
  final String javJs = assets.length > 1 ? assets[1] : '';
  return <dynamic>[
    _indianLogosOf(indianJs),
    _extractJsonWindow(indianJs, 'JAVAIR_LOGOS') ?? <String, dynamic>{},
    _extractJsonWindow(indianJs, 'JAVAIR_QUEUES') ?? <String, dynamic>{},
    _extractJsonWindow(indianJs, 'ST_LIST') ?? <dynamic>[],
    _extractJsonWindow(indianJs, 'ST_LOGOS') ?? <String, dynamic>{},
    _extractJsonWindow(javJs, 'JVH_STU_ORD') ?? <dynamic>[],
    _extractJsonWindow(javJs, 'JVH_LOGO') ?? <String, dynamic>{},
    _extractJsonWindow(javJs, 'JVH_LOGO_BG') ?? <String, dynamic>{},
  ];
}

/// Runs in an isolate via compute(). Input: [indianLogosJs, newcatJs].
/// Output: [rows, indianLogos, javAirLogos, javAirQueues, stList, stLogos].
List<dynamic> _parseCatalogueAssets(List<String> assets) {
  final List<dynamic> rows = <dynamic>[];
  final Map<String, dynamic> logos = _indianLogosOf(assets[0]);
  final List<String> failures = <String>[];
  for (final List<String> job in <List<String>>[
    <String>[assets[0], 'JAVCAT_B85'],
    <String>[assets[1], 'JAVCAT2_B85'],
  ]) {
    try {
      final String enc = _extractB85(job[0], job[1]);
      if (enc.isEmpty) {
        failures.add(job[1]);
        continue;
      }
      final List<int> raw = GZipCodec().decode(b85Decode(enc));
      final dynamic data = jsonDecode(utf8.decode(raw));
      if (data is List) {
        rows.addAll(data);
      } else {
        failures.add(job[1]);
      }
    } catch (e) {
      failures.add(job[1]);
      if (kDebugMode) debugPrint('catalogue ${job[1]} parse failed: $e');
    }
  }
  final String indianJs = assets[0];
  return <dynamic>[
    rows,
    logos,
    _extractJsonWindow(indianJs, 'JAVAIR_LOGOS') ?? <String, dynamic>{},
    _extractJsonWindow(indianJs, 'JAVAIR_QUEUES') ?? <String, dynamic>{},
    _extractJsonWindow(indianJs, 'ST_LIST') ?? <dynamic>[],
    _extractJsonWindow(indianJs, 'ST_LOGOS') ?? <String, dynamic>{},
    failures,
    assets.length > 2
        ? _extractJsonWindow(assets[2], 'JVH_STU_ORD') ?? <dynamic>[]
        : <dynamic>[],
    assets.length > 2
        ? _extractJsonWindow(assets[2], 'JVH_LOGO') ?? <String, dynamic>{}
        : <String, dynamic>{},
    assets.length > 2
        ? _extractJsonWindow(assets[2], 'JVH_LOGO_BG') ??
            <String, dynamic>{}
        : <String, dynamic>{},
  ];
}

/// Server/hot/cache JAV shards -> catalogue build (isolate).
/// Each shard: {"rows": [legacy JAVCAT row, ...]} or a bare list.
/// Row shape and merge rules are exactly the legacy asset build.
_Built _buildJavShards((List<String>, List<Uint8List>) arg) {
  final (List<String> names, List<Uint8List> shards) = arg;
  final List<dynamic> rows = <dynamic>[];
  for (int i = 0; i < shards.length; i++) {
    final Uint8List bytes = shards[i];
    final bool gzip = bytes.length > 2 &&
        bytes[0] == 0x1f &&
        bytes[1] == 0x8b;
    if (!gzip && (i >= names.length || names[i].isEmpty)) {
      // Bundled hot fallback jav-hot.js (original B85 format).
      final String js = utf8.decode(bytes, allowMalformed: true);
      final String enc = _extractB85(js, 'JAVCAT_B85');
      if (enc.isNotEmpty) {
        final dynamic data = jsonDecode(
            utf8.decode(GZipCodec().decode(b85Decode(enc))));
        if (data is List) rows.addAll(data);
      }
      continue;
    }
    final dynamic shard = dataDecodeJsonBytes(bytes);
    final dynamic r = shard is Map ? shard['rows'] : shard;
    if (r is List) rows.addAll(r);
  }
  return _buildFromRows(rows, <dynamic>[null]);
}

/// Server logo shards -> _assignLogos layout (isolate), keyed
/// by manifest path (data-lane logos/* packs).
List<dynamic> _parseLogoPack((List<String>, List<Uint8List>) arg) {
  final (List<String> names, List<Uint8List> shards) = arg;
  final Map<String, dynamic> indian = <String, dynamic>{};
  final Map<String, dynamic> javAir = <String, dynamic>{};
  final Map<String, dynamic> stLogos = <String, dynamic>{};
  Map<String, dynamic> queues = <String, dynamic>{};
  List<dynamic> stList = <dynamic>[];
  List<dynamic> javStudios = <dynamic>[];
  Map<String, dynamic> javLogos = <String, dynamic>{};
  Map<String, dynamic> javBg = <String, dynamic>{};
  for (int i = 0; i < shards.length; i++) {
    final String name = i < names.length ? names[i] : '';
    final dynamic shard = dataDecodeJsonBytes(shards[i]);
    if (name.startsWith('logos/indian/') && shard is Map) {
      shard.forEach((dynamic k, dynamic v) => indian['$k'] = v);
    } else if (name.startsWith('logos/adult-studios/') &&
        shard is Map) {
      shard.forEach((dynamic k, dynamic v) => stLogos['$k'] = v);
    } else if (name == 'logos/adult-studios-list.json.gz' &&
        shard is List) {
      stList = shard;
    } else if (name == 'logos/jav-studios.json.gz' && shard is Map) {
      final dynamic ord = shard['JVH_STU_ORD'];
      javStudios = ord is List && ord.isNotEmpty
          ? ord
          : (shard['JVH_STU'] is List
              ? shard['JVH_STU'] as List<dynamic>
              : <dynamic>[]);
      if (shard['JVH_LOGO'] is Map) {
        javLogos = Map<String, dynamic>.from(
            shard['JVH_LOGO'] as Map<dynamic, dynamic>);
      }
      if (shard['JVH_LOGO_BG'] is Map) {
        javBg = Map<String, dynamic>.from(
            shard['JVH_LOGO_BG'] as Map<dynamic, dynamic>);
      }
    } else if (name == 'logos/javair-queues.json.gz' &&
        shard is Map) {
      queues = Map<String, dynamic>.from(shard);
    } else if (name.startsWith('logos/javair-') && shard is Map) {
      shard.forEach((dynamic k, dynamic v) => javAir['$k'] = v);
    } else if (shard is Map && shard.containsKey('indian')) {
      // Nested-pack variant (tolerated).
      final dynamic ind = shard['indian'];
      if (ind is Map) {
        ind.forEach((dynamic k, dynamic v) => indian['$k'] = v);
      }
    }
  }
  return <dynamic>[
    indian,
    javAir,
    queues,
    stList,
    stLogos,
    javStudios,
    javLogos,
    javBg,
  ];
}

typedef _Built = ({
  List<dynamic> parsed,
  Map<String, JavItem> byCode,
  List<JavItem> items,
  Map<String, List<JavItem>> byPrefix,
  Map<String, List<JavItem>> byActress,
  List<String> hay,
});

(Map<String, List<JavItem>>, Map<String, List<JavItem>>) _indexItems(
    List<JavItem> items) {
  final Map<String, List<JavItem>> byPrefix = <String, List<JavItem>>{};
  final Map<String, List<JavItem>> byActress = <String, List<JavItem>>{};
  for (final JavItem it in items) {
    (byPrefix[it.prefix] ??= <JavItem>[]).add(it);
    final String name = actressOfTitle(it.title);
    if (name.isNotEmpty) {
      (byActress[name.toLowerCase()] ??= <JavItem>[]).add(it);
    }
  }
  return (byPrefix, byActress);
}

/// Runs in an isolate via compute().
_Built _buildCatalogue(List<String> assets) {
  final List<dynamic> parsed = _parseCatalogueAssets(assets);
  final List<dynamic> rows =
      parsed[0] is List ? parsed[0] as List<dynamic> : <dynamic>[];
  return _buildFromRows(rows, parsed);
}

/// Shared row build: legacy assets and server shards seat the
/// exact same items/indexes/search text. [parsed] carries the
/// logo tail for the legacy path; server logos arrive separately.
_Built _buildFromRows(List<dynamic> rows, List<dynamic> parsed) {
    final Map<String, JavItem> map = <String, JavItem>{};
    for (final dynamic r in rows) {
      if (r is! List || r.length < 7) continue;
      // Catalogue code stored in the same shape exact() looks up:
      // a row written "START - 255" / "start_255" was unreachable.
      final String rawCode = _str(r[0]).trim().toUpperCase();
      final String norm = normalizeCode(rawCode);
      final String code = norm.isNotEmpty ? norm : rawCode;
      if (code.isEmpty) continue;
      final List<JavSource> srcs = <JavSource>[];
      if (r.length > 7 && r[7] is List) {
        for (final dynamic s in r[7] as List<dynamic>) {
          if (s is List && s.length >= 2) {
            final String u = _str(s[1]).trim();
            // "httpjunk" is not a URL; require a real scheme.
            if (!u.toLowerCase().startsWith('http://') &&
                !u.toLowerCase().startsWith('https://')) {
              continue;
            }
            srcs.add(JavSource(_str(s[0]), u,
                s.length > 2 ? _asInt(s[2]) : -1,
                // Row unc flag r[5] proves the row's uncensored
                // version exists; with exactly one source that
                // proof belongs to this source (9,486 collected
                // unc sources carry no marker word in the URL,
                // so the badge never showed). Multi-source rows
                // keep marker-only proof: r[5] alone must not
                // badge a censored twin source.
                proven: (u == _str(r[4]) &&
                        hasUncensoredMarker('$code ${_str(r[2])} $u')) ||
                    (_asInt(r[5]) == 1 &&
                        (r[7] as List<dynamic>).length == 1 &&
                        u == _str(r[4]))
                    ? true
                    : null));
          }
        }
      }
      if (srcs.isEmpty &&
          (_str(r[4]).toLowerCase().startsWith('http://') ||
              _str(r[4]).toLowerCase().startsWith('https://'))) {
        // r[5] is the row unc flag, not a tier: tier unknown here.
        srcs.add(JavSource(_str(r[1]), _str(r[4]), 0,
            proven: _asInt(r[5]) == 1 ||
                hasUncensoredMarker('$code ${_str(r[2])} ${_str(r[4])}')));
      }
      // One catalogue row carries 612 same-site sources (10MUSUME-10):
      // keep at most 24, first source per site first, so Where/Source
      // and the resolver never build hundreds of rows for one card.
      if (srcs.length > 24) {
        final Set<String> seenSite = <String>{};
        final List<JavSource> capped = <JavSource>[
          for (final JavSource s in srcs)
            if (seenSite.add(s.site)) s,
          for (final JavSource s in srcs)
            s,
        ];
        final Set<String> seenUrl = <String>{};
        srcs
          ..clear()
          ..addAll(capped
              .where((JavSource s) => seenUrl.add(s.url))
              .take(24));
      }
      final String title = r[2] is String || r[2] is num ? _str(r[2]) : '';
      // Protocol-relative catalogue posters ('//cdn.../x.jpg') were
      // rejected by the http(s) check and the card went blank even
      // though the same URL loads fine once schemed (live parsers
      // already resolve these via _abs).
      String poster = _str(r[3]).trim();
      if (poster.startsWith('//')) poster = 'https:$poster';
      if (!poster.toLowerCase().startsWith('http://') &&
          !poster.toLowerCase().startsWith('https://')) {
        poster = '';
      }
      final JavItem? old = map[code];
      if (old != null) {
        // Same video: keep every valid source, count the video once.
        final Set<String> seen =
            old.sources.map((JavSource s) => s.url).toSet();
        for (final JavSource s in srcs) {
          if (old.sources.length >= 24) break;
          if (seen.add(s.url)) old.sources.add(s);
        }
        // First copy may be the malformed one (no poster/title/
        // url); fill its blanks from the duplicate instead of
        // showing a dead card forever. A duplicate poster on
        // another host becomes posterAlt (card fallback chain),
        // and a non-javtiful.com poster is promoted over a
        // javtiful.com primary, which hotlink-blocks Image.network
        // on the phone (blank placeholder cards, screenshot
        // 1000628773) while the same video's other-source poster
        // loads.
        final bool promote = old.poster.contains('://javtiful.com/') &&
            poster.isNotEmpty &&
            !poster.contains('://javtiful.com/');
        if (promote ||
            old.poster.isEmpty && poster.isNotEmpty ||
            old.title.isEmpty && title.isNotEmpty ||
            old.url.isEmpty && _str(r[4]).isNotEmpty) {
          final JavItem merged = JavItem(
            code: code,
            site: old.site.isNotEmpty ? old.site : _str(r[1]),
            title: old.title.isNotEmpty ? old.title : title,
            poster: promote
                ? poster
                : old.poster.isNotEmpty
                    ? old.poster
                    : poster,
            url: old.url.isNotEmpty ? old.url : _str(r[4]),
            siteName:
                old.siteName.isNotEmpty ? old.siteName : _str(r[6]),
            sources: old.sources,
            durationSec: old.durationSec,
          );
          merged.javProven = true; // JAV catalogue row
          merged.addPosterAlt(old.posterAlt);
          merged.addPosterAlt(promote ? old.poster : poster);
          map[code] = merged;
        } else {
          old.addPosterAlt(poster);
        }
        continue;
      }
      map[code] = JavItem(
        code: code,
        site: _str(r[1]),
        title: title,
        poster: poster,
        url: _str(r[4]),
        siteName: _str(r[6]),
        sources: srcs,
      )..javProven = true; // JAV catalogue row
    }
  final List<JavItem> items = map.values.toList();
  final (Map<String, List<JavItem>>, Map<String, List<JavItem>>) index =
      _indexItems(items);
  parsed[0] = null; // raw rows are not needed on the main side
  return (
    parsed: parsed,
    byCode: map,
    items: items,
    byPrefix: index.$1,
    byActress: index.$2,
    hay: <String>[
      for (final JavItem it in items)
        '${it.code} ${it.title} ${it.siteName}'.toLowerCase()
    ],
  );
}

class JavCatalogue {
  JavCatalogue._();
  static final JavCatalogue instance = JavCatalogue._();

  List<JavItem> items = <JavItem>[];
  Map<String, JavItem> byCode = <String, JavItem>{};
  Map<String, String> indianLogos = <String, String>{};
  Map<String, String> javAirLogos = <String, String>{};
  Map<String, dynamic> javAirQueues = <String, dynamic>{};
  List<List<String>> studioList = <List<String>>[]; // [name, domain]
  Map<String, Map<String, String>> studioLogos =
      <String, Map<String, String>>{}; // name -> {u,bg,ink,pad}
  // JAV studios (old JVH_STU 996 / JVH_LOGO 647 exact / JVH_LOGO_BG),
  // order = old hub order (MOODYZ, Madonna, S1 NO.1 STYLE, ...).
  List<String> javStudios = <String>[];
  Map<String, String> javStudioLogos = <String, String>{};
  Map<String, String> javStudioLogoBg = <String, String>{};
  bool loaded = false;
  int loadMs = 0;

  // Exact-logo lookup: exact key first, then a case/space/punct-
  // insensitive key ("PureTaboo" / "pure taboo" / "PURE TABOO" all
  // find the seated "Pure Taboo" logo). A name variant must never
  // fall through to the letter placeholder when the exact collected
  // logo is in the asset under a slightly different spelling.
  static String _logoKey(String name) =>
      name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
  Map<String, Map<String, String>>? _studioLogosNorm;
  Map<String, String>? _indianLogosNorm;
  Map<String, String>? _javStudioLogosNorm;

  /// Case/space/punct-insensitive index. A folded key claimed by
  /// two distinct exact names is ambiguous (e.g. JAV "Aircontrol"
  /// vs "Air Control"): drop it, so a variant spelling can never
  /// seat the wrong studio's logo — exact-name lookup above still
  /// finds each studio's own logo, letter placeholder otherwise.
  static Map<String, T> _normMap<T>(Map<String, T> src) {
    final Map<String, T> out = <String, T>{};
    final Set<String> ambiguous = <String>{};
    for (final MapEntry<String, T> e in src.entries) {
      final String k = _logoKey(e.key);
      if (k.isEmpty) continue;
      if (out.containsKey(k)) {
        ambiguous.add(k);
      } else {
        out[k] = e.value;
      }
    }
    out.removeWhere((String k, T v) => ambiguous.contains(k));
    return out;
  }

  Map<String, String>? studioLogoFor(String name) {
    final Map<String, String>? exact = studioLogos[name];
    if (exact != null) return exact;
    if (studioLogos.isEmpty) return null; // not loaded yet: caching an
    // empty norm here pinned the letter placeholder forever (V/T).
    _studioLogosNorm ??= _normMap(studioLogos);
    return _studioLogosNorm![_logoKey(name)];
  }

  String indianLogoFor(String name) {
    final String exact = indianLogos[name] ?? '';
    if (exact.isNotEmpty) return exact;
    if (indianLogos.isEmpty) return ''; // pre-load query must not cache
    _indianLogosNorm ??= _normMap(indianLogos);
    return _indianLogosNorm![_logoKey(name)] ?? '';
  }

  String javStudioLogoFor(String name) {
    final String exact = javStudioLogos[name] ?? '';
    if (exact.isNotEmpty) return exact;
    if (javStudioLogos.isEmpty) return '';
    _javStudioLogosNorm ??= _normMap(javStudioLogos);
    return _javStudioLogosNorm![_logoKey(name)] ?? '';
  }

  List<MapEntry<String, int>>? _studiosCache;
  List<MapEntry<String, int>>? _actressesCache;
  // Indexes built once at load: byActress/byPrefix used to rescan all
  // ~86k titles (lowercasing each) per call — the Actresses grid merge
  // called byActress once per actress (~2,480), freezing the UI.
  // Null = shed under memory pressure (or not built yet); both are
  // rebuilt lazily in one pass from items on next use.
  Map<String, List<JavItem>>? _byPrefix;
  Map<String, List<JavItem>>? _byActress;
  List<String>? _hay; // lazy lowercase search text, parallel to items

  void _buildIndexes() {
    final (Map<String, List<JavItem>>, Map<String, List<JavItem>>) r =
        _indexItems(items);
    _byPrefix = r.$1;
    _byActress = r.$2;
  }

  Map<String, List<JavItem>> get _prefixIndex {
    if (_byPrefix == null) _buildIndexes();
    return _byPrefix!;
  }

  Map<String, List<JavItem>> get _actressIndex {
    if (_byActress == null) _buildIndexes();
    return _byActress!;
  }

  /// Memory-pressure eviction: drop every rebuildable index/cache,
  /// keep items/byCode so exact lookup and open cards keep working.
  /// Search/studios/actresses lazily rebuild what they need.
  void shedMemory() {
    // The prefix/actress/search indexes stay: dropping them made the
    // next page or profile rebuild all 96k rows on the main thread.
    _scanned.clear();
    _studiosCache = null;
    _actressesCache = null;
    _studioLogosNorm = null;
    _indianLogosNorm = null;
    _javStudioLogosNorm = null;
  }
  bool loading = false;
  String error = '';
  Future<void>? _future;

  /// Studio/JAV/Indian logo data published (logo-first branch or
  /// the catalogue build, whichever lands first). Screens that
  /// only need logos rebuild on [logoTick] / await [loadLogos]
  /// instead of waiting for the full catalogue (16/51/89/90).
  bool logosReady = false;
  final ValueNotifier<int> logoTick = ValueNotifier<int>(0);
  Future<void>? _logoFuture;

  Future<void> load() {
    if (loaded) return Future<void>.value();
    _future ??= _load();
    return _future!;
  }

  /// Completes when logo data is published (or the load settles
  /// without it — callers then show the honest loading/unavailable
  /// state from [logosReady]/[loaded], never a fake logo).
  Future<void> loadLogos() {
    if (logosReady) return Future<void>.value();
    if (_future == null && !loaded) load();
    return _logoFuture ?? Future<void>.value();
  }

  /// Assign one logo-parse result ([_parseLogoAssets] layout).
  /// A later empty result never overwrites published logo data:
  /// the catalogue branch re-parses the same assets and must not
  /// blank the strip if its copy failed where the first succeeded.
  void _assignLogos(List<dynamic> p) {
    Map<String, String> strMap(dynamic v) => v is Map
        ? v.map((dynamic k, dynamic val) =>
            MapEntry<String, String>('$k', _str(val)))
        : <String, String>{};
    dynamic at(int i) => i < p.length ? p[i] : null;
    final Map<String, String> indian = strMap(at(0));
    if (indian.isNotEmpty || indianLogos.isEmpty) indianLogos = indian;
    final Map<String, String> airLogos = strMap(at(1));
    if (airLogos.isNotEmpty || javAirLogos.isEmpty) {
      javAirLogos = airLogos;
    }
    if (at(2) is Map && (at(2) as Map<dynamic, dynamic>).isNotEmpty) {
      javAirQueues =
          Map<String, dynamic>.from(at(2) as Map<dynamic, dynamic>);
    }
    // Legacy layout: stList/stLogos at 3/4. Server logo pack
    // carries studioList/studioLogos at 8/9 instead; either way
    // the seated studio strip is the same data.
    final dynamic rawStudios =
        (at(8) is List && (at(8) as List<dynamic>).isNotEmpty)
            ? at(8)
            : at(3);
    final List<List<String>> studios =
        (rawStudios is List ? rawStudios : <dynamic>[])
            .whereType<List<dynamic>>()
            .where((List<dynamic> e) => e.isNotEmpty)
            .map((List<dynamic> e) =>
                <String>[_str(e[0]), e.length > 1 ? _str(e[1]) : ''])
            .where((List<String> e) => e[0].isNotEmpty)
            .toList();
    if (studios.isNotEmpty || studioList.isEmpty) studioList = studios;
    final dynamic rawLogos =
        (at(9) is Map && (at(9) as Map<dynamic, dynamic>).isNotEmpty)
            ? at(9)
            : at(4);
    final Map<String, Map<String, String>> logos = rawLogos is Map
        ? (rawLogos as Map<dynamic, dynamic>).map(
            (dynamic k, dynamic v) =>
                MapEntry<String, Map<String, String>>('$k', strMap(v)))
        : <String, Map<String, String>>{};
    if (logos.isNotEmpty || studioLogos.isEmpty) studioLogos = logos;
    final List<String> jav = (at(5) is List ? at(5) as List<dynamic> : [])
        .map((dynamic e) => _str(e))
        .where((String e) => e.isNotEmpty)
        .toList();
    if (jav.isNotEmpty || javStudios.isEmpty) javStudios = jav;
    final Map<String, String> javLogos = strMap(at(6));
    if (javLogos.isNotEmpty || javStudioLogos.isEmpty) {
      javStudioLogos = javLogos;
    }
    final Map<String, String> javBg = strMap(at(7));
    if (javBg.isNotEmpty || javStudioLogoBg.isEmpty) {
      javStudioLogoBg = javBg;
    }
    _studioLogosNorm = null;
    _indianLogosNorm = null;
    _javStudioLogosNorm = null;
    if (studioList.isNotEmpty || javStudios.isNotEmpty) {
      logosReady = true;
    }
    logoTick.value++;
  }

  bool _serverFullSeated = false;

  /// Paint-first (2026-12-27): hot fallback / disk cache seats
  /// first so hub, search and the JAV AI greeting never wait on
  /// the network; the full server dataset swaps in behind the
  /// screen (logoTick rebuild). Logos paint from their own pack
  /// in parallel. Legacy bundled assets are only the transition
  /// fallback. A smaller payload never shrinks a fuller seated
  /// catalogue — local wins over a slower server. Live search
  /// stays the main JAV path exactly as before.
  Future<void> _load() async {
    loading = true;
    final Stopwatch watch = Stopwatch()..start();
    // Logo first-paint, parallel with the catalogue.
    // Keep-local (final merge 2026-12-27): bundled jav-studios.js
    // (996 studios / 647 logos, ~29 KB gz) seats first, parsed
    // off the UI isolate — any network RTT is slower. The server
    // logo pack (indian/adult-studio/javair + jav-studios refresh)
    // then merges behind it; _assignLogos never blanks seated
    // data with an empty pack. loadLogos() completes at local
    // paint, not after the network.
    _logoFuture = () async {
      try {
        final String js =
            await rootBundle.loadString('jav-studios.js');
        _assignLogos(
            await compute(_parseLogoAssets, <String>['', js]));
      } catch (e) {
        if (kDebugMode) debugPrint('jav-studios local failed: $e');
      }
      final Future<void> server = DataServer.instance.loadDataset(
        DataSets.javLogos,
        onPayload: (DataPayload p) async {
          if (p.rawShards.isEmpty) return false;
          _assignLogos(await compute(_parseLogoPack, (p.shardNames, p.rawShards)));
          return logosReady;
        },
      ).catchError((Object e) {
        if (kDebugMode) debugPrint('jav logo pack failed: $e');
      });
      if (logosReady) {
        unawaited(server);
      } else {
        await server;
      }
    }();
    try {
      bool painted = false;
      await DataServer.instance.loadDataset(
        DataSets.jav,
        onPayload: (DataPayload p) async {
          if (p.rawShards.isEmpty) return false;
          final _Built built =
              await compute(_buildJavShards, (p.shardNames, p.rawShards));
          if (built.items.isEmpty) return false;
          if (built.items.length < items.length) return false;
          _seatBuilt(built, watch);
          painted = true;
          if (p.complete) _serverFullSeated = true;
          return true;
        },
      );
      if (!painted) {
        // No hot/cache/server paint: legacy bundled assets.
        await _loadLegacyAssets(watch);
      } else if (!_serverFullSeated) {
        // Hot/partial painted; if the full server dataset fails
        // and legacy assets are still bundled, upgrade behind
        // the screen instead of staying on the hot subset.
        unawaited(DataServer.instance
            .whenFull(DataSets.jav)
            .then((_) async {
          if (_serverFullSeated) return;
          try {
            final int before = items.length;
            await _loadLegacyAssets(watch, onlyIfFuller: before);
          } catch (_) {
            // Assets removed: hot subset + retry next open.
          }
        }));
      }
      // Search index shards are per-key on demand (idx-code);
      // nothing to prefetch whole behind paint.
    } catch (e) {
      error = '$e';
      if (kDebugMode) debugPrint('JAV catalogue load failed: $e');
    } finally {
      loading = false;
      _future = null;
    }
  }

  void _seatBuilt(_Built built, Stopwatch watch) {
    byCode = built.byCode;
    items = built.items;
    _byPrefix = built.byPrefix;
    _byActress = built.byActress;
    _studiosCache = null;
    _actressesCache = null;
    _hay = built.hay;
    loadMs = watch.elapsedMilliseconds;
    loaded = items.isNotEmpty;
    if (loaded) error = '';
    logoTick.value++;
  }

  Future<void> _loadLegacyAssets(Stopwatch watch,
      {int onlyIfFuller = 0}) async {
    final Future<String> fIndian = _loadParts('indian-logos.js', 3);
    final Future<String> fNewcat = _loadParts('newcat.js', 2);
    final Future<String> fJav = rootBundle.loadString('jav-studios.js');
    if (!logosReady) {
      _logoFuture = () async {
        try {
          final List<String> logoAssets =
              await Future.wait(<Future<String>>[fIndian, fJav]);
          _assignLogos(await compute(_parseLogoAssets, logoAssets));
        } catch (e) {
          if (kDebugMode) {
            debugPrint('studio logo-first parse failed: $e');
          }
        }
      }();
    }
    final List<String> assets =
        await Future.wait(<Future<String>>[fIndian, fNewcat, fJav]);
    final _Built built = await compute(_buildCatalogue, assets);
    if (built.items.length <= onlyIfFuller && onlyIfFuller > 0) {
      return;
    }
    final List<dynamic> parsed = built.parsed;
    final List<dynamic> failures =
        parsed.length > 6 && parsed[6] is List
            ? parsed[6] as List<dynamic>
            : <dynamic>[];
    if (!logosReady) {
      _assignLogos(<dynamic>[
        if (parsed.length > 1) parsed[1],
        if (parsed.length > 2) parsed[2],
        if (parsed.length > 3) parsed[3],
        if (parsed.length > 4) parsed[4],
        if (parsed.length > 5) parsed[5],
        if (parsed.length > 7) parsed[7],
        if (parsed.length > 8) parsed[8],
        if (parsed.length > 9) parsed[9],
      ]);
    }
    _seatBuilt(built, watch);
    _serverFullSeated = true;
    error = !loaded
        ? 'Catalogue empty — assets missing in pubspec?'
        : failures.isNotEmpty
            ? 'Catalogue partial: ${failures.join(', ')} failed to decode'
            : '';
  }

  JavItem? exact(String query) {
    final String code = normalizeCode(query);
    if (code.isEmpty) return null;
    return byCode[code] ??
        byCode['$code-MR'] ??
        // No -MR code exists in the catalogue (85,690 audited), but
        // live listings / AI text write START-255-MR for START-255:
        // the base code must still match (round11 harness).
        (code.endsWith('-MR')
            ? byCode[code.substring(0, code.length - 3)]
            : null) ??
        // FC2-PPV-1234567 is how users write catalogue FC2PPV-1234567.
        byCode[code.replaceFirst('FC2-PPV-', 'FC2PPV-')];
  }

  /// True when the light server search index knows this code but
  /// the full row has not landed yet (hot subset painted). The
  /// code is catalogue-verified to exist, but no card may seat
  /// from the index alone — callers keep live search running and
  /// the full dataset swap (logoTick) re-runs exact(). Reading
  /// the index is synchronous: AI greeting/search never wait.
  bool exactKnownViaIndex(String query) {
    final String code = normalizeCode(query);
    if (code.isEmpty || exact(query) != null) return false;
    final bool known = DataServer.instance
        .indexKnownSync('jav/idx-code', code);
    if (known && !_serverFullSeated) load();
    return known;
  }

  bool hasPrefix(String prefix) =>
      _workerPrefixes?.contains(prefix.toUpperCase()) ??
      _prefixIndex.containsKey(prefix.toUpperCase());

  Set<String> get prefixes => _prefixIndex.keys.toSet();

  /// Text search over code/title/site. Exact code always first.
  List<JavItem> search(String query, {int limit = 120}) {
    if (limit <= 0) return const <JavItem>[];
    // Pasted mega-query: cap before the 86k haystack scan.
    final String capped = query.runes.length > 240
        ? String.fromCharCodes(query.runes.take(240))
        : query;
    final String q = capped.trim().toLowerCase();
    if (q.isEmpty) return items.take(limit).toList();
    final List<JavItem> out = <JavItem>[];
    final JavItem? hit = exact(capped);
    if (hit != null) out.add(hit);
    final List<String> words = <String>[];
    for (final String w in q.split(RegExp(r'\s+'))) {
      if (w.length > 1 && !words.contains(w)) words.add(w);
      if (words.length >= 16) break;
    }
    if (words.isEmpty) return out; // 1-char query matched everything before
    // Code-shaped query: exact + same-code variants only, no 86k scan
    // and no unrelated titles that merely mention the code. Spaced
    // form ("START 255") is code-shaped too: the word scan returned
    // FC2PPV-3206255 under START-255 (round11 harness).
    if (hit != null && normalizeCode(capped).isNotEmpty) {
      final String flat = hit.code.replaceAll('-', '');
      for (final JavItem it in _prefixIndex[hit.prefix] ?? const <JavItem>[]) {
        if (out.length >= limit) break;
        if (it.code == hit.code) continue;
        if (it.code.replaceAll('-', '').startsWith(flat)) out.add(it);
      }
      return out;
    }
    _hay ??= <String>[
      for (final JavItem it in items)
        '${it.code} ${it.title} ${it.siteName}'.toLowerCase()
    ];
    final List<String> hay = _hay!;
    for (int i = 0; i < items.length; i++) {
      if (out.length >= limit) break;
      final JavItem it = items[i];
      if (hit != null && it.code == hit.code) continue;
      bool ok = true;
      for (final String w in words) {
        if (!hay[i].contains(w)) {
          ok = false;
          break;
        }
      }
      if (ok) out.add(it);
    }
    return out;
  }

  /// Studios derived from code prefixes (S1, MOODYZ, IdeaPocket are
  /// studios/labels by prefix). Sorted by video count.
  List<MapEntry<String, int>> studios() {
    if (!loaded) return const <MapEntry<String, int>>[];
    if (_studiosCache != null) return _studiosCache!;
    final List<MapEntry<String, int>> list = _prefixIndex.entries
        .map((MapEntry<String, List<JavItem>> e) =>
            MapEntry<String, int>(e.key, e.value.length))
        .toList();
    // Dart sort is unstable: equal counts swapped between opens.
    list.sort((MapEntry<String, int> a, MapEntry<String, int> b) {
      final int c = b.value.compareTo(a.value);
      return c != 0 ? c : a.key.compareTo(b.key);
    });
    _studiosCache = list;
    return list;
  }

  List<JavItem> byPrefix(String prefix, {int limit = 200}) => limit <= 0
      ? const <JavItem>[]
      : (_prefixIndex[prefix.trim().toUpperCase()] ?? const <JavItem>[])
          .take(limit)
          .toList();

  /// Actresses derived from catalogue titles (titles end with the
  /// actress name). Only names with >=3 videos are listed.
  List<MapEntry<String, int>> actresses() {
    if (!loaded) return const <MapEntry<String, int>>[];
    if (_actressesCache != null) return _actressesCache!;
    // Display name keeps catalogue capitalisation from the first title.
    final List<MapEntry<String, int>> list = <MapEntry<String, int>>[
      for (final MapEntry<String, List<JavItem>> e in _actressIndex.entries)
        if (e.value.length >= 3)
          MapEntry<String, int>(
              actressOfTitle(e.value.first.title), e.value.length)
    ];
    list.sort((MapEntry<String, int> a, MapEntry<String, int> b) {
      final int c = b.value.compareTo(a.value);
      return c != 0 ? c : a.key.compareTo(b.key);
    });
    _actressesCache = list;
    return list;
  }

  // Title-substring fallback with hay prefilter: lowercasing 86k
  // titles per profile open was the actress-page freeze; hay
  // contains is allocation-free and only hits pay the title check.
  bool _titleHas(int i, String n) =>
      (_hay == null || _hay![i].contains(n)) &&
      items[i].title.toLowerCase().contains(n);

  final Map<String, List<JavItem>> _scanned = <String, List<JavItem>>{};

  /// Finds a name that is not in the index without freezing the
  /// screen: scans for 4 ms, lets a frame draw, carries on.
  Future<void> prepareActress(String name) async {
    final String n = name.trim().toLowerCase();
    if (n.isEmpty || _actressIndex[n] != null || _scanned[n] != null) return;
    final List<JavItem> all = items;
    final List<JavItem> out = <JavItem>[];
    final Stopwatch slice = Stopwatch()..start();
    for (int i = 0; i < all.length; i++) {
      if (all[i].title.toLowerCase().contains(n)) out.add(all[i]);
      if (slice.elapsedMilliseconds >= 4) {
        await Future<void>.delayed(const Duration(milliseconds: 4));
        slice.reset();
      }
    }
    if (_scanned.length > 30) _scanned.clear();
    _scanned[n] = out;
  }

  List<JavItem> byActress(String name, {int limit = 200, int offset = 0}) {
    // Empty name: title.contains('') matched the whole catalogue.
    if (name.trim().isEmpty || limit <= 0) return const <JavItem>[];
    if (offset < 0) offset = 0;
    final String key = name.trim().toLowerCase();
    final List<JavItem>? indexed = _actressIndex[key] ?? _scanned[key];
    if (indexed != null) return indexed.skip(offset).take(limit).toList();
    final String n = name.trim().toLowerCase();
    final List<JavItem> out = <JavItem>[];
    int skipped = 0;
    for (int i = 0; i < items.length && out.length < limit; i++) {
      if (!_titleHas(i, n)) continue;
      if (skipped < offset) {
        skipped++;
        continue;
      }
      out.add(items[i]);
    }
    return out;
  }

  int actressCount(String name) {
    if (name.trim().isEmpty) return 0;
    final String key = name.trim().toLowerCase();
    final List<JavItem>? indexed = _actressIndex[key] ?? _scanned[key];
    if (indexed != null) return indexed.length;
    final String n = name.trim().toLowerCase();
    int count = 0;
    for (int i = 0; i < items.length; i++) {
      if (_titleHas(i, n)) count++;
    }
    return count;
  }
}

String _str(dynamic v) => v == null ? '' : '$v';

int _asInt(dynamic v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  return int.tryParse('$v') ?? -1;
}

/// "SONE620" / "sone 620" -> "SONE-620". '' when not code-shaped.
/// Catalogue shapes (86k rows audited): 41% are NOT plain LETTERS-DIGITS
/// — FC2PPV-3988765 (26k), date codes 011021-01, CARIBBEANCOM-010920_001,
/// PACOPACOMAMA-051725_100, 300MIUM-973 — exact() missed all of them,
/// so detail live-merge ran unfiltered and JAV AI cards never matched.
final RegExp _codeFast = RegExp(
    r'^(?=[A-Z0-9]*[A-Z])[A-Z0-9]{1,15}-(?=[0-9A-Z_-]*\d)[0-9A-Z][0-9A-Z_-]*$');
final RegExp _codeDate = RegExp(r'^\d{6}-\d{2,3}$');

String normalizeCode(String q) {
  // Fast path for already-canonical codes: catalogue load now
  // normalises all 85,690 rows, and the full shape chain builds
  // several RegExps per call. FC2-PPV- still needs conversion.
  // A trailing separator is listing punctuation, never code:
  // catalogue row "AN-8-" passed the fast shape verbatim and
  // rendered as the card's code row.
  final String trimmed = q
      .trim()
      .toUpperCase()
      .replaceAll(RegExp(r'^[-_]+|[-_]+$'), '');
  if (!trimmed.startsWith('FC2-PPV-') &&
      (_codeFast.hasMatch(trimmed) || _codeDate.hasMatch(trimmed))) {
    return trimmed;
  }
  // Typed/pasted variants: full-width (Japanese keyboard), brackets
  // or trailing punctuation from a listing ("[START-255]",
  // "START-255."), spaces around the hyphen ("START - 255" used to
  // become START---255 and match nothing), and "_" / "." / "/"
  // separators ("START_255"). Underscore codes keep their real
  // underscore: the separator variant only runs when the plain
  // shape fails, and only the FIRST separator becomes a hyphen
  // (CARIBBEANCOM_010920_001 -> CARIBBEANCOM-010920_001).
  var t = trimmed;
  if (t.codeUnits.any((int c) => c > 127)) {
    t = t.replaceAllMapped(RegExp(r'[\uFF01-\uFF5E\u3000]'),
        (Match m) {
      final int c = m.group(0)!.codeUnitAt(0);
      return c == 0x3000 ? ' ' : String.fromCharCode(c - 0xFEE0);
    });
  }
  t = t
      .replaceAll(RegExp(r'^[^A-Z0-9]+'), '')
      .replaceAll(RegExp(r'[^A-Z0-9]+$'), '')
      .replaceAll(RegExp(r'\s*-\s*'), '-')
      .replaceAll(RegExp(r'-{2,}'), '-');
  final String direct = _normalizeCodeShape(t);
  if (direct.isNotEmpty) return direct;
  final String variant = t.replaceFirst(RegExp(r'[_./]'), '-');
  return variant == t ? '' : _normalizeCodeShape(variant);
}

String _normalizeCodeShape(String q) {
  final String s = q.trim().toUpperCase().replaceAll(RegExp(r'\s+'), '-');
  if (RegExp(r'^FC2-PPV-\d+$').hasMatch(s)) {
    return 'FC2PPV-${s.substring(8)}';
  }
  // Already hyphenated catalogue shape, kept verbatim. Suffix must
  // carry a digit so "SPIDER-MAN" stays a title, not a code; the
  // widened shape covers the 5 catalogue codes exact() missed
  // (C-2832, T-38022, OLM-044N, OLM-175E, 741P068-G03).
  if (RegExp(r'^[A-Z0-9]{1,15}-(?=[0-9A-Z_-]*\d)[0-9A-Z][0-9A-Z_-]*(-MR)?$')
          .hasMatch(s) &&
      RegExp(r'[A-Z]').hasMatch(s.split('-').first)) {
    return s;
  }
  if (RegExp(r'^\d{6}-\d{2,3}(-MR)?$').hasMatch(s)) return s; // date code
  // Compact date / underscore codes: 01102101, CARIBBEANCOM081025_001
  // (4,030 + 1,297 catalogue codes; compact form missed all of them).
  final RegExpMatch? dateCompact =
      RegExp(r'^(\d{6})(\d{2,3})$').firstMatch(s);
  if (dateCompact != null) {
    return '${dateCompact.group(1)}-${dateCompact.group(2)}';
  }
  final RegExpMatch? underCompact =
      RegExp(r'^([A-Z]+)(\d{6}_\d{2,3})$').firstMatch(s);
  if (underCompact != null) {
    return '${underCompact.group(1)}-${underCompact.group(2)}';
  }
  // Compact plain prefix first (SONE620), or the digit-eating mixed
  // pattern below would split it as SONE6-20.
  final RegExpMatch? m =
      RegExp(r'^([A-Z]{2,10})-?(\d{2,7})(-MR)?$').firstMatch(s);
  if (m != null) return '${m.group(1)}-${m.group(2)}${m.group(3) ?? ''}';
  final RegExpMatch? mixed =
      RegExp(r'^([A-Z]{2,}\d[A-Z]*|\d+[A-Z]+)(\d{2,7})$').firstMatch(s);
  if (mixed == null) return '';
  return '${mixed.group(1)}-${mixed.group(2)}';
}

/// Hyphenated code in listing TITLE text only (never a URL): the
/// only code evidence a non-JAV site may offer. The compact form
/// is deliberately excluded here — a western tube video id is
/// compact letters+digits (XNXX video-gaxo542 / video-ruua172),
/// and the compact pass in codeInText turned exactly those ids
/// into fake JAV codes GAXO-542 / RUUA-172 with a fake studio
/// chip (Ruposh screenshots 2026-12-24).
String javCodeInTitle(String text) {
  // Free-text extraction is stricter than normalizeCode (a typed
  // query): a 1-digit suffix is a slug fragment, not a code --
  // ".../an-8-..." extracted AN-8 and the card showed it as the
  // code row, and "part-2" / "step-1" are title words. Every
  // catalogue shape carries >= 2 suffix digits here.
  const Set<String> wordPrefixes = <String>{
    'part', 'step', 'vol', 'volume', 'episode', 'ep', 'season',
    'chapter', 'page', 'ver', 'version', 'type', 'scene', 'act',
  };
  for (final RegExpMatch m in RegExp(
          r'\b([A-Za-z][A-Za-z0-9]{0,14}-\d[0-9_-]*[A-Za-z]?|\d{6}-\d{2,3})\b')
      .allMatches(text)) {
    final String cand = normalizeCode(m.group(1) ?? '');
    if (cand.isEmpty) continue;
    final int dash = cand.indexOf('-');
    if (dash <= 0) continue;
    if (wordPrefixes.contains(cand.substring(0, dash).toLowerCase())) {
      continue;
    }
    final int digits =
        cand.substring(dash + 1).replaceAll(RegExp(r'[^0-9]'), '').length;
    if (digits < 2) continue;
    return cand;
  }
  return '';
}

/// A western/exclusive/hentai listing is proven JAV only when its
/// title text carries a hyphenated code whose prefix the JAV
/// catalogue knows (SONE-620 on XNXX). A word-number title
/// fragment (Bang-1234) or an unloaded catalogue proves nothing:
/// the card then keeps its real title and no code identity.
String provenWesternJavCode(String titleText) {
  final String cand = javCodeInTitle(titleText);
  if (cand.isEmpty) return '';
  final String prefix = cand.split('-').first;
  return JavCatalogue.instance.hasPrefix(prefix) ? cand : '';
}

/// JAV-site extraction (title + href, compact slug codes allowed):
/// only ever call this for the 12 javSites. On a western site the
/// same pass reads the tube video id / slug as a code.
String codeInText(String text) {
  final String hyphen = javCodeInTitle(text);
  if (hyphen.isNotEmpty) return hyphen;
  // Space form (KissJav titles: 'FC2PPV 5023266 ...', 'SONE 620'):
  // hyphen + compact passes both miss it, so the card's code row
  // fell back to the site name / a slug fragment (inconsistent
  // codes across sites for the same video). Catalogue-known
  // prefix only (or FC2PPV), so a word+number title fragment on a
  // JAV listing still cannot invent a code.
  for (final RegExpMatch m in RegExp(
          r'\b([A-Za-z][A-Za-z0-9]{1,14})\s+(\d{2,7})\b')
      .allMatches(text)) {
    final String prefix = (m.group(1) ?? '').toUpperCase();
    if (prefix != 'FC2PPV' &&
        !JavCatalogue.instance.hasPrefix(prefix)) {
      continue;
    }
    final String cand = normalizeCode('$prefix-${m.group(2)}');
    if (cand.isNotEmpty) return cand;
  }
  // Compact slug code (sone620, start255): no hyphen anywhere in
  // title/href left code empty and the card fell back to the site
  // name as its code row. Word+number title fragments excluded.
  const Set<String> compactWords = <String>{
    'video', 'watch', 'movie', 'movies', 'jav', 'porn', 'full',
    'part', 'episode', 'season', 'chapter', 'scene', 'room',
    'model', 'girl', 'girls', 'love', 'sex', 'xxx', 'hd',
  };
  for (final RegExpMatch m
      in RegExp(r'\b([A-Za-z]{2,10})(\d{3,7})\b').allMatches(text)) {
    if (compactWords.contains((m.group(1) ?? '').toLowerCase())) {
      continue;
    }
    final String cand = normalizeCode(m.group(0) ?? '');
    if (cand.isNotEmpty) return cand;
  }
  return '';
}

/// Words that are tags/genres/scenes, never part of a derived
/// actress name. Catalogue titles end in tag phrases as often as in
/// names ("... Adult Video", "... After School", "... Ahegao Face")
/// and the old last-two-words rule turned every repeated tag phrase
/// into a fake Star with a random video poster as her photo.
const Set<String> _hardTagWords = <String>{
  'adult', 'video', 'videos', 'school', 'shooting', 'ahegao', 'face',
  'after', 'before', 'anal', 'amateur', 'anime', 'hentai', 'cosplay',
  'creampie', 'cumshot', 'facial', 'fetish', 'hardcore', 'porn', 'xxx',
  'sex', 'teen', 'teens', 'milf', 'lesbian', 'gangbang', 'orgy',
  'bukkake', 'deepthroat', 'blowjob', 'handjob', 'footjob', 'titjob',
  'bdsm', 'bondage', 'uncensored', 'censored', 'mosaic', 'leaked',
  'compilation', 'episode', 'episodes', 'series', 'movie', 'movies',
  'scene', 'scenes', 'teacher', 'nurse', 'student', 'students',
  'mother', 'sister', 'daughter', 'wife', 'girlfriend', 'boyfriend',
  'husband', 'maid', 'secretary', 'aunt', 'cousin', 'neighbour',
  'neighbor', 'classroom', 'college', 'university', 'office',
  'massage', 'public', 'solo', 'squirt', 'threesome', 'foursome',
  'voyeur', 'incest', 'stepmom', 'stepsister', 'stepmother',
  'masturbation', 'orgasm', 'pussy', 'cock', 'dick', 'cum', 'tits',
  'breast', 'breasts', 'ass', 'boobs', 'body', 'girl', 'girls',
  'woman', 'women', 'lady', 'ladies', 'mom', 'mature', 'young',
  'old', 'big', 'small', 'huge', 'tiny', 'busty', 'curvy', 'slim',
  'blonde', 'brunette', 'ebony', 'latina', 'arab', 'asian',
  'japanese', 'indian', 'thai', 'korean', 'chinese', 'american',
  'european', 'russian', 'french', 'german', 'italian', 'spanish',
  'brazilian', 'filipina', 'indonesian', 'vietnamese', 'malaysian',
  'black', 'white', 'bbw', 'pov', 'vr', 'hd', 'full', 'premium',
  'exclusive', 'part', 'final', 'special', 'limited', 'deluxe',
  'collection', 'complete', 'version', 'edition', 'remake', 'return',
  'revenge', 'secret', 'forbidden', 'dangerous', 'sweet', 'pure',
  'innocent', 'naughty', 'dirty', 'filthy', 'lewd', 'obscene',
  'perverted', 'shameful', 'beautiful', 'cute', 'sexy', 'hot',
  'love', 'angel', 'devil', 'queen', 'princess', 'goddess', 'star',
  'stars', 'model', 'models', 'actress', 'pornstar', 'channel',
  'studio', 'studios', 'category', 'categories', 'tag', 'tags',
  'home', 'house', 'room', 'hotel', 'beach', 'pool', 'gym', 'bath',
  'shower', 'sauna', 'day', 'night', 'morning', 'summer', 'winter',
  'spring', 'autumn', 'story', 'life', 'world', 'time', 'first',
  'last', 'best', 'top', 'new', 'real', 'true', 'free', 'live',
  'uncut', 'raw', 'extreme', 'intense', 'rough', 'gentle', 'slow',
  'fast', 'deep', 'wet', 'dry', 'tight', 'loose', 'hairy', 'shaved',
  'tattoo', 'piercing', 'glasses', 'uniform', 'dress', 'skirt',
  'bikini', 'lingerie', 'stockings', 'heels', 'boots', 'mask',
  'blindfold', 'rope', 'chain', 'collar', 'leash', 'whip', 'toy',
  'toys', 'dildo', 'vibrator', 'machine', 'camera', 'phone',
  'interview', 'audition', 'casting', 'debut', 'retirement',
  'anniversary', 'birthday', 'christmas', 'valentine', 'wedding',
  'honeymoon', 'vacation', 'trip', 'travel', 'date', 'dating',
  'affair', 'cheating', 'cuckold', 'swinger', 'swapping', 'sharing',
  'watching', 'caught', 'hidden', 'spy', 'peeping', 'flashing',
  'exhibitionist', 'outdoor', 'indoor', 'car', 'train', 'bus',
  'park', 'street', 'shop', 'store', 'restaurant', 'bar', 'club',
  'party', 'festival', 'game', 'play', 'playing', 'training',
  'lesson', 'lessons', 'class', 'classes', 'exam', 'test', 'work',
  'job', 'boss', 'employee', 'customer', 'client', 'patient',
  'doctor', 'hospital', 'clinic', 'prison', 'jail', 'police',
  'soldier', 'army', 'military', 'war', 'battle', 'fight',
  'wrestling', 'boxing', 'sport', 'sports', 'yoga', 'dance',
  'dancing', 'singing', 'music', 'song', 'concert', 'show',
  'performance', 'stage', 'theatre', 'theater', 'film', 'films',
  'drama', 'comedy', 'horror', 'thriller', 'action', 'romance',
  'fantasy', 'dream', 'dreams', 'nightmare', 'magic', 'magical',
  'witch', 'vampire', 'zombie', 'monster', 'alien', 'robot',
  'butler', 'servant', 'master', 'mistress', 'slave',
  'owner', 'pet', 'dog', 'cat', 'horse', 'animal', 'animals',
  'food', 'cooking', 'kitchen', 'dinner', 'lunch', 'breakfast',
  'coffee', 'tea', 'wine', 'beer', 'drunk', 'sleep', 'sleeping',
  'wake', 'waking', 'evening', 'afternoon', 'midnight',
  'today', 'tomorrow', 'yesterday', 'week', 'month', 'year',
  'years', 'hour', 'hours', 'minute', 'minutes', 'second',
  'seconds', 'moment', 'forever', 'always', 'never', 'ever',
  'only', 'just', 'very', 'really', 'so', 'too', 'much', 'many',
  'more', 'most', 'less', 'least', 'other', 'another', 'same',
  'different', 'own', 'my', 'your', 'his', 'her', 'their', 'our',
  'this', 'that', 'these', 'those', 'what', 'when', 'where', 'why',
  'how', 'who', 'whom', 'which', 'with', 'without', 'from', 'into',
  'onto', 'upon', 'over', 'under', 'above', 'below', 'between',
  'among', 'through', 'during', 'while', 'until', 'since', 'per',
  'via', 'etc', 'unknown', 'anonymous', 'various', 'multiple',
  'single', 'double', 'triple', 'twin', 'twins', 'pair', 'group',
  'crowd', 'everyone', 'everybody', 'someone', 'somebody', 'anyone',
  'nobody', 'people', 'person', 'man', 'men', 'boy', 'boys',
  'guy', 'guys', 'male', 'female', 'human', 'humans', 'creature',
};

/// Is [name] plausibly a real person, not a tag/category phrase?
/// [derived] (catalogue title tail) is strict: any tag word kills
/// it. Worker stars are a curated feed, so only hard tag phrases
/// and obvious non-names are rejected there (stage names may use
/// words like Love/Angel).
bool isLikelyActressName(String name, {bool derived = false}) {
  final String n = name.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (n.length < 2 || n.length > 42) return false;
  if (n.contains('http') || n.contains('/') || n.contains('@')) {
    return false;
  }
  // Letters, spaces, hyphen, apostrophe, dot only; no digits.
  if (!RegExp(r"^[\p{L}][\p{L} .'-]*$", unicode: true).hasMatch(n)) {
    return false;
  }
  final List<String> words =
      n.toLowerCase().split(RegExp(r"[\s.'-]+"))
        ..removeWhere((String w) => w.isEmpty);
  if (words.isEmpty || words.length > 4) return false;
  const Set<String> hardPhrases = <String>{
    'adult video', 'adult videos', 'after school', 'after shooting',
    'ahegao face', 'adult time', 'full porn', 'toggle search',
  };
  if (hardPhrases.contains(n.toLowerCase())) return false;
  if (derived) {
    if (words.length != 2) return false;
    return words.every((String w) =>
        w.length >= 2 && !_hardTagWords.contains(w));
  }
  // Curated feed: reject when every word is a tag word, or a hard
  // scene/tag word appears at all (school/shooting/ahegao/...).
  const Set<String> hardAnywhere = <String>{
    'adult', 'video', 'videos', 'school', 'shooting', 'ahegao',
    'face', 'anal', 'amateur', 'anime', 'hentai', 'cosplay',
    'creampie', 'cumshot', 'facial', 'porn', 'xxx', 'teen', 'milf',
    'lesbian', 'gangbang', 'orgy', 'bukkake', 'deepthroat',
    'blowjob', 'handjob', 'fetish', 'bdsm', 'bondage', 'hardcore',
    'uncensored', 'censored', 'mosaic', 'compilation', 'episode',
    'category', 'categories', 'toggle', 'search', 'language',
  };
  if (words.any(hardAnywhere.contains)) return false;
  if (words.every(_hardTagWords.contains)) return false;
  return true;
}

String actressOfTitle(String title) {
  String t = title
      .replaceAll(RegExp(r'\(Blu-ray Disc\)', caseSensitive: false), '')
      // Shorts captions end "… Name Part 2": strip the part tail
      // or the two-word tail is "Sayuri Part" and no name is found.
      .replaceAll(
          RegExp(r'\s+Part\s*#?\s*\d{1,3}\s*$', caseSensitive: false), '')
      .trim();
  final List<String> words = t.split(RegExp(r'\s+'));
  if (words.length < 3) return '';
  final List<String> tail = words
      .sublist(words.length - 2)
      .map((String w) =>
          w.replaceAll(RegExp(r'^[^A-Za-z]+|[^A-Za-z]+$'), ''))
      .toList();
  final RegExp cap = RegExp(r'^[A-Z][a-z]+$');
  if (cap.hasMatch(tail[0]) && cap.hasMatch(tail[1])) {
    final String name = '${tail[0]} ${tail[1]}';
    // Tag phrase at the title tail is not an actress.
    return isLikelyActressName(name, derived: true) ? name : '';
  }
  return '';
}

// ------------------------------------------------------------------ http

class AdultFetchResult {
  AdultFetchResult(this.status, this.body, this.url);
  final int status;
  final String body;
  final String url;
  bool get ok => status >= 200 && status < 400 && body.isNotEmpty;
  bool get blocked =>
      status == 403 ||
      status == 503 ||
      body.contains('Just a moment') ||
      body.contains('cf-chl') ||
      body.contains('Attention Required') ||
      body.contains('Verify you are human');
}

Future<AdultFetchResult> adultGet(String url,
    {int timeoutSec = 12,
    String referer = '',
    Map<String, String> headers = const <String, String>{}}) async {
  // Native fetch first (old AN.tubeText): WebView UA + CookieManager
  // cookies. Dart-only fetching lost every Cloudflare/age-gated site
  // (SupJav/MissAV/BestJavPorn/Fapello/HentaiHaven/TikPorn answer
  // 403/challenge to a cookieless HTTP/1.1 client) and made the
  // Verify browser useless — its clearance cookie was never read.
  // A native HTTP answer is authoritative; transport failure or a
  // 5xx falls through to the Dart client below.
  // One shared deadline: native first, Dart fallback only with
  // whatever budget remains. Sequential full budgets (22 s native
  // + 12 s Dart) blew every search/race cap and the abandoned
  // fetches kept saturating the line behind the playing video.
  final Stopwatch budget = Stopwatch()..start();
  final Map<dynamic, dynamic>? native = await nativeHttpText(url,
      referer: referer, headers: headers, timeoutSec: timeoutSec)
      .timeout(Duration(seconds: timeoutSec),
          onTimeout: () => null);
  if (native != null) {
    final int status = (native['status'] as num).toInt();
    final String body = '${native['body'] ?? ''}';
    if (status < 500 && (body.isNotEmpty || status >= 400)) {
      // A native answer landing at the budget edge is still the
      // answer: discarding it turned slow 200s into empty results
      // and slow 403s into no-Verify silent drops.
      return AdultFetchResult(status, body, '${native['url'] ?? url}');
    }
  }
  if (budget.elapsed.inSeconds >= timeoutSec) {
    return AdultFetchResult(0, '', url);
  }
  // No badCertificateCallback: accepting every cert let any network
  // MITM read/alter adult browsing; a bad-cert site now fails closed
  // and surfaces Verify instead.
  final int leftSec =
      (timeoutSec - budget.elapsed.inSeconds).clamp(2, timeoutSec);
  final HttpClient client = HttpClient()
    ..connectionTimeout = Duration(seconds: leftSec)
    ..userAgent = _ua;
  try {
    // Manual redirects (max 5): dart:io's automatic following copies
    // Authorization/Cookie/Referer to the redirect target, so a
    // cross-host redirect leaked the RedGIFs bearer token and the
    // source page URL. Sensitive headers are stripped when the host
    // changes or https downgrades to http.
    Uri current = Uri.parse(url);
    int redirectsLeft = 5;
    String currentReferer = referer;
    Map<String, String> currentHeaders = headers;
    HttpClientResponse res;
    while (true) {
      if ((current.scheme != 'http' && current.scheme != 'https') ||
          current.host.isEmpty ||
          isLoopbackOrMetadataHost(current.host)) {
        return AdultFetchResult(0, '', url);
      }
      final HttpClientRequest req = await client
          .getUrl(current)
          .timeout(Duration(seconds: leftSec));
      req.followRedirects = false;
      req.headers.set(HttpHeaders.acceptHeader,
          'text/html,application/xhtml+xml,application/json,*/*');
      req.headers.set(HttpHeaders.acceptLanguageHeader, 'en-US,en;q=0.9');
      if (currentReferer.isNotEmpty) {
        req.headers.set(HttpHeaders.refererHeader, currentReferer);
      }
      currentHeaders.forEach(req.headers.set);
      res = await req.close().timeout(Duration(seconds: leftSec));
      final String? location = res.headers.value(HttpHeaders.locationHeader);
      final bool redirect = res.statusCode == 301 ||
          res.statusCode == 302 ||
          res.statusCode == 303 ||
          res.statusCode == 307 ||
          res.statusCode == 308;
      if (!redirect || location == null || location.isEmpty) break;
      final Uri next = current.resolve(location);
      // Drain only a little: a huge redirect body must not be
      // downloaded just to follow the Location header.
      try {
        int drained = 0;
        await for (final List<int> chunk
            in res.timeout(Duration(seconds: leftSec))) {
          drained += chunk.length;
          if (drained > 256 * 1024) break;
        }
      } catch (_) {
        // Idle timeout while draining: still follow the redirect.
      }
      if (next == current || --redirectsLeft < 0) {
        return AdultFetchResult(0, '', url);
      }
      if (next.host != current.host ||
          (current.scheme == 'https' && next.scheme == 'http')) {
        currentReferer = '';
        currentHeaders = <String, String>{
          for (final MapEntry<String, String> e in currentHeaders.entries)
            if (!const <String>{'authorization', 'cookie', 'referer'}
                .contains(e.key.toLowerCase()))
              e.key: e.value
        };
      }
      current = next;
    }
    // Capped body + whole-body deadline: the idle timeout alone let
    // a slow-drip body run forever under the cap, and List.addAll
    // copied every chunk. Partial body still parses as a listing.
    final BytesBuilder bytes = BytesBuilder(copy: false);
    final Stopwatch watch = Stopwatch()..start();
    await for (final List<int> chunk
        in res.timeout(Duration(seconds: leftSec))) {
      bytes.add(chunk);
      if (bytes.length > 6 * 1024 * 1024 ||
          watch.elapsed.inSeconds > leftSec) {
        break;
      }
    }
    final String body =
        const Utf8Decoder(allowMalformed: true).convert(bytes.takeBytes());
    // Final URL after redirects: relative links in the body belong
    // to this host, not necessarily the original one.
    return AdultFetchResult(res.statusCode, body, current.toString());
  } catch (e) {
    return AdultFetchResult(0, '', url);
  } finally {
    client.close(force: true);
  }
}

// ------------------------------------------------ JAV trailer (hub only)

/// One proven trailer stream for a JAV code. Trailer sources are
/// ONLY javtrailers.com + javfilms.com (Ruposh 2026-12-27) and a
/// trailer never enters Where/Source/full-video queues.
class JavTrailer {
  const JavTrailer(
      {required this.streamUrl,
      required this.pageUrl,
      required this.siteName,
      this.referer = ''});
  final String streamUrl;
  final String pageUrl;
  final String siteName;
  final String referer;
}

/// Player/probe referer for a trailer stream: DMM CDN wants a
/// dmm.co.jp referer, everything else its own detail page.
String trailerRefererFor(String stream, String pageUrl) {
  final String host = (Uri.tryParse(stream)?.host ?? '').toLowerCase();
  if (host.endsWith('dmm.co.jp') || host.endsWith('dmm.com')) {
    return 'https://www.dmm.co.jp/';
  }
  return pageUrl;
}

final Map<String, (JavTrailer, int)> _javTrailerCache =
    <String, (JavTrailer, int)>{};
final Map<String, int> _javTrailerMiss = <String, int>{};
final Map<String, Future<JavTrailer?>> _javTrailerFlight =
    <String, Future<JavTrailer?>>{};

RegExp _trailerCodeRe(String code) {
  final RegExpMatch? m =
      RegExp(r'^([A-Za-z0-9]+)-?0*(\d+)$').firstMatch(code.trim());
  if (m == null) return RegExp(RegExp.escape(code), caseSensitive: false);
  // (?![0-9A-Za-z]): PKPD-382A / PKPD-3820 never prove PKPD-382.
  return RegExp(
      '(?<![A-Za-z0-9])${m.group(1)}[-_ ]?0*${m.group(2)}(?![0-9A-Za-z])',
      caseSensitive: false);
}

String _trailerUnescape(String s) => s
    .replaceAll(r'\/', '/')
    .replaceAll('&amp;', '&')
    .replaceAll(r'\u0026', '&')
    .replaceAll(r'\u002F', '/')
    .replaceAll(r'\u002f', '/')
    .replaceAll('&quot;', '"');

/// Normalized PREFIX+number for hyphenated code-like tokens
/// (PKPD-3820 -> PKPD3820). Separator required, so content ids
/// like /video/abc123 and quality words never read as a code;
/// resolution labels (FHD-1080) are not codes either.
Set<String> _trailerCodesIn(String text) {
  final Set<String> out = <String>{};
  for (final RegExpMatch m
      in RegExp(r'\b([A-Za-z]{2,10})[-_]0*(\d{2,5})(?![0-9])')
          .allMatches(text)) {
    final String prefix = (m.group(1) ?? '').toUpperCase();
    final String digits = m.group(2) ?? '';
    if ((prefix == 'HD' ||
            prefix == 'FHD' ||
            prefix == 'UHD' ||
            prefix == 'SD') &&
        const <String>{'360', '480', '720', '1080', '1440', '2160'}
            .contains(digits)) {
      continue;
    }
    out.add('$prefix${int.tryParse(digits) ?? digits}');
  }
  return out;
}

String _trailerSelfNorm(String code) {
  final RegExpMatch? m =
      RegExp(r'^([A-Za-z0-9]+)-?0*(\d+)$').firstMatch(code.trim());
  if (m == null) return code.trim().toUpperCase();
  return '${(m.group(1) ?? '').toUpperCase()}'
      '${int.tryParse(m.group(2) ?? '') ?? m.group(2)}';
}

/// A different JAV code is named in [text] (related/wrong card,
/// wrong stream, wrong JSON object): never seat for [code].
bool _trailerHasDifferentCode(String text, String code) {
  final String self = _trailerSelfNorm(code);
  if (_trailerCodesIn(text).any((String c) => c != self)) return true;
  // Concatenated form with OUR prefix but another number
  // (pkpd3820_trailer.mp4 for PKPD-382): different code even
  // though no separator. Other prefixes stay ignored here so
  // random content ids (abc12345) never read as codes.
  final RegExpMatch? m =
      RegExp(r'^([A-Za-z0-9]+)-?0*(\d+)$').firstMatch(code.trim());
  if (m == null) return false;
  final int selfNum = int.tryParse(m.group(2) ?? '') ?? -1;
  for (final RegExpMatch hit in RegExp(
          '(?<![A-Za-z0-9])${m.group(1)}[-_ ]?0*(\d+)(?![0-9])',
          caseSensitive: false)
      .allMatches(text)) {
    if ((int.tryParse(hit.group(1) ?? '') ?? -2) != selfNum) {
      return true;
    }
  }
  return false;
}

/// Title / og:title / h1 / canonical text: what the page itself
/// says it is, as opposed to related rails and search echoes.
String _trailerPrimaryText(String body) {
  final List<String> parts = <String>[];
  void grab(RegExp re) {
    for (final RegExpMatch m in re.allMatches(body)) {
      parts.add(m.group(1) ?? '');
    }
  }

  grab(RegExp(r'<title[^>]*>(.*?)</title>',
      caseSensitive: false, dotAll: true));
  grab(RegExp(
      r'''<meta[^>]+(?:property|name)\s*=\s*["'](?:og:title|twitter:title)["'][^>]+content\s*=\s*["']([^"']*)["']''',
      caseSensitive: false));
  grab(RegExp(
      r'''<meta[^>]+content\s*=\s*["']([^"']*)["'][^>]+(?:property|name)\s*=\s*["'](?:og:title|twitter:title)["']''',
      caseSensitive: false));
  grab(RegExp(r'<h1\b[^>]*>(.*?)</h1>',
      caseSensitive: false, dotAll: true));
  grab(RegExp(
      r'''<link[^>]+rel\s*=\s*["']canonical["'][^>]+href\s*=\s*["']([^"']*)["']''',
      caseSensitive: false));
  grab(RegExp(
      r'''<link[^>]+href\s*=\s*["']([^"']*)["'][^>]+rel\s*=\s*["']canonical["']''',
      caseSensitive: false));
  return parts.join(' ').replaceAll(RegExp(r'<[^>]+>'), ' ');
}

/// The page proves it IS [code]: exact code in its slug or its
/// primary title, or (no code in primary at all) exact code
/// outside anchors — a related card's code never proves a page,
/// and a primary title naming a DIFFERENT code (PKPD-3820 page
/// reached from a PKPD-382 search) rejects outright. Every
/// trailer path (raw, hidden, iframe hop) seats only from a
/// page that passes this, or a hop off such a page.
bool _trailerPageProvesCode(String html, String pageUrl, String code) {
  final String body = _trailerUnescape(html);
  final RegExp codeRe = _trailerCodeRe(code);
  final String primary = _trailerPrimaryText(body);
  // Primary naming a different code rejects even an exact slug:
  // a rendered page may have redirected/navigated off it.
  if (_trailerHasDifferentCode(primary, code)) return false;
  final String path = Uri.tryParse(pageUrl)?.path ?? '';
  if (codeRe.hasMatch(path)) return true;
  if (codeRe.hasMatch(primary)) return true;
  // Structured identity fields only: a code/dvd_id JSON field or
  // og:description naming the exact code. Exact code loose in
  // related-rail JSON / comments / scripts proves nothing.
  for (final RegExpMatch fm in RegExp(
          r'"(?:code|dvd_id|content_id|sku|product_id)"\s*:\s*"([^"]*)"',
          caseSensitive: false)
      .allMatches(body)) {
    if (codeRe.hasMatch(fm.group(1) ?? '')) return true;
  }
  final RegExpMatch? desc = RegExp(
          r'''<meta[^>]+(?:property|name)\s*=\s*["'](?:og:description|description)["'][^>]+content\s*=\s*["']([^"']*)["']''',
          caseSensitive: false)
      .firstMatch(body);
  return desc != null && codeRe.hasMatch(desc.group(1) ?? '');
}

/// Page primary names a different code and slug is not exact:
/// proven wrong card — no hidden load is wasted on it.
bool _trailerPageWrongCode(String html, String code) {
  return _trailerHasDifferentCode(
      _trailerPrimaryText(_trailerUnescape(html)), code);
}

/// Real media file only: a trailer/sample JSON field carrying a
/// .jpg thumb, a page URL or an extensionless landing link is
/// not a stream and never seats (probe would call HTML usable
/// for non-direct URLs, so seating is gated here, and every
/// seated URL is direct-extension so HTML probes dead).
bool _trailerIsMediaUrl(String u) {
  final Uri? uri = Uri.tryParse(u);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty) {
    return false;
  }
  if (!RegExp(r'\.(?:mp4|m3u8|webm|m4v|mov|mpd)$')
      .hasMatch(uri.path.toLowerCase())) {
    return false;
  }
  final String low = u.toLowerCase();
  return !low.contains('thumb') &&
      !low.contains('poster') &&
      !low.contains('sprite') &&
      !low.contains('storyboard') &&
      !low.contains('banner');
}

/// Ranked proven trailer streams in [html] (best first), or
/// empty when none is proven. Caller must have exact-code
/// proven the page (or, for an iframe hop, its parent page).
/// [trailerOnlySite] (javtrailers) accepts its own stream as
/// the trailer; javfilms is a full-length site, so there a
/// generic stream seats ONLY with a trailer/sample/preview
/// marker in the stream/embed URL or in a class/id/data/text
/// marker beside it — the full video must never seat as a
/// "trailer". A named trailer/sample/preview JSON field is a
/// marker by name on either site, but its value must be a
/// real media URL and its object must not name another code.
List<String> _trailerStreamsIn(String html, String pageUrl, String code,
    {required bool trailerOnlySite}) {
  final String body = _trailerUnescape(html);
  final RegExp codeRe = _trailerCodeRe(code);
  final Map<String, (int, int)> scored = <String, (int, int)>{};
  int seq = 0;
  void add(String url, int score) {
    final (int, int)? old = scored[url];
    if (old == null) {
      scored[url] = (score, seq++);
    } else if (score > old.$1) {
      scored[url] = (score, old.$2);
    }
  }

  String resolve(String u) {
    String s = u.trim();
    if (s.startsWith('//')) s = 'https:$s';
    if (s.startsWith('/')) s = Uri.parse(pageUrl).resolve(s).toString();
    return s;
  }

  int qualityBonus(String low) =>
      (low.contains('1080') || low.contains('720') ? 1 : 0) +
      (low.contains('.m3u8') ? 1 : 0);

  final Set<String> jsonRejected = <String>{};
  // JavTrailers API/page JSON names the stream trailerG (also
  // trailer/sample/preview fields). Media-extension, ad,
  // wrong-code-URL and wrong-code-object values are rejected;
  // the first field no longer wins blindly.
  for (final RegExpMatch fm in RegExp(
          r'"(?:trailerG|trailer_url|trailerUrl|trailer|sample_url|sampleUrl|preview_url|previewUrl)"\s*:\s*"([^"]+)"',
          caseSensitive: false)
      .allMatches(body)) {
    final String u = resolve(fm.group(1) ?? '');
    if (!_trailerIsMediaUrl(u) ||
        isAdStreamUrl(u, allowPreview: true) ||
        _trailerHasDifferentCode(u, code)) {
      continue;
    }
    int from = body.lastIndexOf('{', fm.start);
    if (from < 0 || fm.start - from > 900) {
      from = fm.start - 900 < 0 ? 0 : fm.start - 900;
    }
    int to = body.indexOf('}', fm.end);
    if (to < 0 || to - fm.end > 900) {
      to = fm.end + 900 > body.length ? body.length : fm.end + 900;
    }
    final String obj = body.substring(from, to);
    bool wrongObject = false;
    for (final RegExpMatch tm in RegExp(
            r'"(?:title|name|code|dvd_id|content_id|slug|url|href)"\s*:\s*"([^"]*)"',
            caseSensitive: false)
        .allMatches(obj)) {
      if (_trailerHasDifferentCode(tm.group(1) ?? '', code)) {
        wrongObject = true;
        break;
      }
    }
    if (wrongObject) {
      jsonRejected.add(u);
      continue;
    }
    int score = 20;
    if (codeRe.hasMatch(u)) score += 3;
    if (codeRe.hasMatch(obj)) score += 2;
    score += qualityBonus(u.toLowerCase());
    add(u, score);
  }

  // Page URL containing "trailer" marks nothing by itself:
  // every stream on such a page (full video included) used to
  // count as marked on javfilms.
  final RegExp streamRe = RegExp(
      r'''(?:https?:)?//[^\s"'<>\\]+?\.(?:mp4|m3u8|webm|m4v|mov|mpd)(?:\?[^\s"'<>\\]*)?|/[^\s"'<>\\]+?\.(?:mp4|m3u8|webm|m4v|mov|mpd)(?:\?[^\s"'<>\\]*)?''',
      caseSensitive: false);
  for (final RegExpMatch m in streamRe.allMatches(body)) {
    final String url = resolve(m.group(0) ?? '');
    final String low = url.toLowerCase();
    if (!_trailerIsMediaUrl(url) ||
        isAdStreamUrl(url, allowPreview: true) ||
        _trailerHasDifferentCode(url, code) ||
        jsonRejected.contains(url)) {
      continue;
    }
    // A stream inside a JSON object naming a different code
    // (related item on a proven page) never seats via the
    // generic scan either: last title/name/code field before
    // it wins, unless the exact code appears after that field.
    final int backFrom = m.start - 400 < 0 ? 0 : m.start - 400;
    final String before = body.substring(backFrom, m.start);
    RegExpMatch? lastTitle;
    for (final RegExpMatch tm in RegExp(
            r'"(?:title|name|code|dvd_id|content_id)"\s*:\s*"([^"]*)"',
            caseSensitive: false)
        .allMatches(before)) {
      lastTitle = tm;
    }
    if (lastTitle != null &&
        _trailerHasDifferentCode(lastTitle.group(1) ?? '', code) &&
        !codeRe.hasMatch(before.substring(lastTitle.end))) {
      continue;
    }
    final int from = m.start - 350 < 0 ? 0 : m.start - 350;
    final int to = m.end + 350 > body.length ? body.length : m.end + 350;
    final String ctx = body.substring(from, to).toLowerCase();
    // Marker beside the stream must be a real marker (class/id/
    // data attribute or a Trailer/Preview label), not the word
    // in nav/footer text — and never our own stamp: the stamp
    // id is onaStamp, which contains no marker word.
    if (RegExp(r'related|hover|recommend|upnext|next[-_]video')
        .hasMatch(low)) {
      continue; // related/hover preview of another video
    }
    final bool urlMarker =
        RegExp(r'trailer|sample|preview|teaser|freepv|litevideo')
            .hasMatch(low);
    final bool ctxMarker = RegExp(
            r'''(?:class|id|data-[a-z-]+)\s*=\s*"[^"]*(?:trailer|sample|preview|teaser)[^"]*"|>\s*(?:trailer|sample|preview|teaser)\b''')
        .hasMatch(ctx);
    // onaStamp srcs are stamped only after the hidden page
    // clicks a Trailer/Preview button and the video duration
    // is <=900s (see stampJs); that stamp IS the marker.
    // Without this, javfilms' generic CDN trailer URL (no
    // marker word, no code) was always rejected.
    final bool stampMarker = ctx.contains('onastamp');
    final bool marker = urlMarker || ctxMarker || stampMarker;
    // javfilms (full-length site): generic stream seats with
    // a URL marker, a stamp marker, or a beside-marker; the
    // proven-long check in tryCandidates still rejects any
    // full-length stream before seating.
    if (!trailerOnlySite &&
        !urlMarker &&
        !stampMarker &&
        !(ctxMarker && codeRe.hasMatch(url))) {
      continue;
    }
    int score = urlMarker ? 6 : stampMarker ? 5 : marker ? 3 : 0;
    if (codeRe.hasMatch(url)) score += 3;
    if (low.contains('litevideo') || low.contains('dmm')) score += 2;
    score += qualityBonus(low);
    add(url, score);
  }
  final List<MapEntry<String, (int, int)>> entries = scored.entries.toList()
    ..sort((a, b) {
      final int byScore = b.value.$1.compareTo(a.value.$1);
      return byScore != 0 ? byScore : a.value.$2.compareTo(b.value.$2);
    });
  return entries.take(6).map((e) => e.key).toList();
}

/// Exact-code detail-page URLs on one trailer site, from its own
/// search pages, exact-code cards first. A card naming another
/// code (PKPD-3820 beside PKPD-382) is rejected, never counted
/// against the cap; scanning collects well past the old cap-3
/// so the real card is not excluded by related cards ahead of
/// it. The /video/<id> card shape is JavTrailers-only (its
/// detail anchor need not carry the code) and seats only from
/// the exact-code search page; javfilms cards must name the
/// exact code. Returns (urls, hidden loads used): at most ONE
/// hidden search load, only when raw search found nothing and
/// [hiddenBudget] allows — its wait token is stamped by initJs
/// only when real result anchors exist in the DOM, so a JS
/// bundle string can never satisfy it.
Future<(List<String>, int)> _trailerDetailUrls(
    String host, String code, int hiddenBudget) async {
  final String q = Uri.encodeQueryComponent(code);
  // Real shapes (userscript + site, 2026-12-27): JavTrailers
  // search is /search/<CODE> and detail is /video/<contentId>;
  // the old /search?q= + /?s= guesses hit a JS shell with no
  // anchors at all, so every trailer read "not available".
  final List<String> searchUrls = <String>[
    'https://$host/search/$q',
    'https://$host/search?q=$q',
    'https://$host/?s=$q',
  ];
  final RegExp codeRe = _trailerCodeRe(code);
  final RegExp anchorRe = RegExp(
      r'''<a\b[^>]*href\s*=\s*["']([^"']+)["'][^>]*>(.*?)</a>''',
      caseSensitive: false, dotAll: true);
  final List<String> exact = <String>[];
  final List<String> videoCards = <String>[];
  void scan(String bodyHtml, String base, bool exactSearch) {
    final String body = _trailerUnescape(bodyHtml);
    for (final RegExpMatch m in anchorRe.allMatches(body)) {
      final String href = (m.group(1) ?? '').trim();
      final String text =
          (m.group(2) ?? '').replaceAll(RegExp(r'<[^>]+>'), ' ');
      final Uri? uri =
          Uri.tryParse(Uri.parse(base).resolve(href).toString());
      if (uri == null) continue;
      final String h = uri.host.toLowerCase().replaceFirst('www.', '');
      if (h != host) continue;
      final String path = uri.path.toLowerCase();
      if (path.contains('/search') ||
          path.contains('/category') ||
          path.contains('/tag/') ||
          path.contains('/actress') ||
          path.contains('/studio') ||
          path == '/' ||
          path.isEmpty) {
        continue;
      }
      final bool isExact = codeRe.hasMatch(href) || codeRe.hasMatch(text);
      if (!isExact && _trailerHasDifferentCode('$href $text', code)) {
        continue; // related/wrong-code card
      }
      final bool videoCard = exactSearch &&
          host == 'javtrailers.com' &&
          RegExp(r'^/video/[^/]+').hasMatch(path);
      if (!isExact && !videoCard) continue;
      final String url = uri.toString();
      if (isExact) {
        videoCards.remove(url);
        if (!exact.contains(url) && exact.length < 6) exact.add(url);
      } else if (!exact.contains(url) &&
          !videoCards.contains(url) &&
          videoCards.length < 24) {
        videoCards.add(url);
      }
    }
  }

  final List<AdultFetchResult> pages =
      await Future.wait(<Future<AdultFetchResult>>[
    for (final String u in searchUrls) adultGet(u, timeoutSec: 8),
  ]);
  for (int i = 0; i < pages.length; i++) {
    if (!pages[i].ok) continue;
    // Exact search only when the FINAL url is still that search:
    // a redirect to home/latest turned latest /video/ cards
    // into candidates for any code.
    final String finalPath =
        (Uri.tryParse(pages[i].url)?.path ?? '').toLowerCase();
    final bool exactSearch = i == 0 &&
        finalPath.contains('/search') &&
        (codeRe.hasMatch(pages[i].url) ||
            finalPath.contains(code.replaceAll('-', '').toLowerCase()));
    scan(pages[i].body, pages[i].url, exactSearch);
  }
  int hiddenUsed = 0;
  if (exact.isEmpty && videoCards.isEmpty && hiddenBudget > 0) {
    hiddenUsed = 1;
    final String bare = code.replaceAll('-', '');
    final String readyWhen = host == 'javtrailers.com'
        ? 'h.indexOf("/video/")>=0'
        : 'false';
    final String stampJs = '(function(){try{'
        'var as=document.querySelectorAll("a");var n=0;var ok=false;'
        'for(var i=0;i<as.length;i++){var h=as[i].href||"";'
        'var t=(h+" "+(as[i].textContent||"")).toUpperCase();'
        'if(t.indexOf("$code")>=0||t.indexOf("$bare")>=0){ok=true;break;}'
        'if($readyWhen){n++;if(n>=1&&(document.body.innerText||"").toUpperCase().indexOf("$code")>=0){ok=true;break;}}}'
        'if(ok){var box=document.getElementById("onaStamp");'
        'if(!box){box=document.createElement("div");box.id="onaStamp";'
        'document.body.appendChild(box);}'
        'box.textContent="ona"+"Stamp"+"Ready";}'
        '}catch(e){}})()';
    final String? rendered = await nativeHiddenPage(searchUrls.first,
            waitFor: 'onaStampReady', timeoutSec: 12, initJs: stampJs)
        // Dart cap: nativeHiddenPage alone would wait
        // timeoutSec+40 with initJs, holding the slot (M4).
        .timeout(const Duration(seconds: 12), onTimeout: () => null);
    if (rendered != null) scan(rendered, searchUrls.first, true);
  }
  return (
    <String>[...exact, ...videoCards].take(6).toList(),
    hiddenUsed,
  );
}

/// Proven-long stream = full video, never a trailer: HLS VOD
/// over 15 min, MP4 mvhd over 15 min, or a file over 350 MB.
/// Unknown duration stays allowed (timeout/unknown != dead);
/// only positive evidence of full length rejects.
Future<bool> _trailerTooLong(String url, String referer) async {
  const int maxSec = 900;
  try {
    final String low = url.toLowerCase();
    if (low.contains('.m3u8')) {
      String text = '';
      String cur = url;
      for (int hop = 0; hop < 2; hop++) {
        final AdultFetchResult r =
            await adultGet(cur, timeoutSec: 6, referer: referer);
        if (!r.ok || !r.body.contains('#EXTM3U')) return false;
        text = r.body;
        if (!text.contains('#EXT-X-STREAM-INF')) break;
        String? variant;
        for (final String line in text.split('\n')) {
          final String s = line.trim();
          if (s.isNotEmpty && !s.startsWith('#')) {
            variant = s;
            break;
          }
        }
        if (variant == null) return false;
        cur = Uri.parse(r.url).resolve(variant).toString();
      }
      if (!text.contains('#EXT-X-ENDLIST')) return false;
      double total = 0;
      for (final RegExpMatch m
          in RegExp(r'#EXTINF:([0-9.]+)').allMatches(text)) {
        total += double.tryParse(m.group(1) ?? '') ?? 0;
      }
      return total > maxSec;
    }
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6)
      ..userAgent = _ua;
    try {
      final HttpClientRequest req = await client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 6));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-262143');
      if (referer.isNotEmpty) {
        req.headers.set(HttpHeaders.refererHeader, referer);
      }
      final HttpClientResponse res =
          await req.close().timeout(const Duration(seconds: 8));
      final String range =
          res.headers.value(HttpHeaders.contentRangeHeader) ?? '';
      final RegExpMatch? totalM = RegExp(r'/(\d+)\s*$').firstMatch(range);
      final int totalBytes = int.tryParse(totalM?.group(1) ?? '') ??
          res.contentLength;
      if (totalBytes > 350 * 1024 * 1024) {
        await res.drain<void>().catchError((Object _) {});
        return true;
      }
      final BytesBuilder bytes = BytesBuilder(copy: false);
      await for (final List<int> chunk
          in res.timeout(const Duration(seconds: 8))) {
        bytes.add(chunk);
        if (bytes.length > 262144) break;
      }
      final Uint8List b = bytes.takeBytes();
      // mvhd: version 0 timescale@+12 duration@+16 (u32),
      // version 1 timescale@+20 duration@+24 (u64).
      for (int i = 0; i + 32 < b.length; i++) {
        if (b[i] == 0x6d && b[i + 1] == 0x76 && b[i + 2] == 0x68 &&
            b[i + 3] == 0x64) {
          int u32(int o) =>
              (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];
          final int version = b[i + 4];
          final int timescale = version == 1 ? u32(i + 24) : u32(i + 16);
          final int duration = version == 1
              ? u32(i + 28) * 4294967296 + u32(i + 32)
              : u32(i + 20);
          if (timescale > 0) return duration / timescale > maxSec;
          return false;
        }
      }
      return false;
    } finally {
      client.close(force: true);
    }
  } catch (_) {
    return false;
  }
}

Future<JavTrailer?> _trailerFromSite(
    String host, String siteName, String code,
    {required bool trailerOnlySite, int hiddenBudget = 2}) async {
  try {
    // Bounded hidden cost per code across BOTH sites (caller
    // splits it): never starve the Where/Verify queue.
    final (List<String> details, int hiddenUsed) =
        await _trailerDetailUrls(host, code, hiddenBudget);
    hiddenBudget -= hiddenUsed;
    if (details.isEmpty) return null;
    // Raw detail pages in parallel (bounded 12 x 8 s): wrong-code
    // cards are proof-rejected without serial timeouts, and a
    // real card behind related ones is still reached.
    final List<AdultFetchResult> pages =
        await Future.wait(<Future<AdultFetchResult>>[
      for (final String d in details) adultGet(d, timeoutSec: 8),
    ]);
    int probeBudget = 8;
    for (int i = 0; i < details.length; i++) {
      final String detail = details[i];
      final AdultFetchResult page = pages[i];
      // Probe candidates best-first; proven-dead/HTML (probe 0 —
      // every seated URL is direct-extension, so HTML answers
      // probe dead) falls to the next candidate, timeout stays
      // usable (timeout != dead, standing rule).
      Future<JavTrailer?> tryCandidates(List<String> candidates) async {
        int tried = 0;
        JavTrailer? fallback;
        for (final String stream in candidates) {
          if (tried >= 3 || probeBudget <= 0) break;
          tried++;
          probeBudget--;
          if (await _trailerTooLong(stream, detail)) {
            continue; // proven full-length: never a trailer
          }
          final String tRef = trailerRefererFor(stream, detail);
          final int probe = await probeStreamUrl(stream,
              referer: tRef, allowPreview: true);
          if (probe == 2) {
            return JavTrailer(
                streamUrl: stream,
                pageUrl: detail,
                siteName: siteName,
                referer: tRef);
          }
          // DMM CDN geo-blocks outside Japan (live 2026-12-28:
          // cc3001.dmm.co.jp 403 with no/dmm/javtrailers referer
          // alike, player BAD_HTTP_STATUS). An unproven DMM
          // stream is a dead trailer button, never a fallback:
          // reject it so the other site (javfilms) can seat.
          final String sHost =
              (Uri.tryParse(stream)?.host ?? '').toLowerCase();
          if (sHost.endsWith('dmm.co.jp') || sHost.endsWith('dmm.com')) {
            continue;
          }
          // probe 1 = unknown/gated/timeout: keep as fallback
          // and still try the next candidate for a proven one.
          if (probe == 1) {
            fallback ??= JavTrailer(
                streamUrl: stream,
                pageUrl: detail,
                siteName: siteName,
                referer: tRef);
          }
        }
        return fallback;
      }

      final String finalHost = (Uri.tryParse(page.url)?.host ?? '')
          .toLowerCase()
          .replaceFirst('www.', '');
      bool proven = page.ok &&
          finalHost == host &&
          _trailerPageProvesCode(page.body, page.url, code);
      if (proven) {
        final JavTrailer? hit = await tryCandidates(_trailerStreamsIn(
            page.body, page.url, code,
            trailerOnlySite: trailerOnlySite));
        if (hit != null) return hit;
      }
      final bool wrong = page.ok &&
          (finalHost != host || _trailerPageWrongCode(page.body, code));
      String? rendered;
      if (!wrong && hiddenBudget > 0) {
        // JS detail page (JavTrailers /video/<id> mounts its
        // player in JS): ONE rendered load. initJs clicks a
        // Trailer/Preview BUTTON at most once — never an <a>
        // (nav link navigated away), never a submit/form
        // button — and stamps video currentSrc into onaStamp
        // (no marker word in the id, so the stamp can never
        // satisfy the javfilms trailer-marker gate for the
        // full video). Wait token is stamped only when a real
        // video src exists, so JS bundle strings (.mp4 /
        // trailerG in code) cannot satisfy the wait; on
        // timeout the rendered page is still parsed below.
        hiddenBudget--;
        const String stampJs = '(function(){try{'
            'var d=document.documentElement;'
            'if(!d.dataset.onaStampClicked){d.dataset.onaStampClicked="1";'
            'var bs=document.querySelectorAll('
            '"button,[role=\\"button\\"],input[type=\\"button\\"]");'
            'for(var i=0;i<bs.length;i++){var b=bs[i];'
            'if(b.type==="submit"||b.closest("form"))continue;'
            'var t=((b.textContent||b.value||"")+"").toLowerCase().trim();'
            'if(t.length<=40&&(t.indexOf("trailer")>=0||'
            't.indexOf("preview")>=0)){b.click();break;}}}'
            'var vs=document.querySelectorAll("video");var srcs="";'
            'for(var j=0;j<vs.length;j++){var v=vs[j];'
            'if(isFinite(v.duration)&&v.duration>900)continue;'
            'var src=v.currentSrc||v.src||"";'
            'var so=v.querySelector("source");'
            'if(!src&&so)src=so.src||"";'
            'if(src&&src.indexOf("blob:")!==0){srcs+=src+" ";'
            'try{v.muted=true;var pr=v.play();'
            'if(pr&&pr.catch)pr.catch(function(){});}catch(e){}break;}}'
            'if(srcs){var box=document.getElementById("onaStamp");'
            'if(!box){box=document.createElement("div");'
            'box.id="onaStamp";document.body.appendChild(box);}'
            'box.textContent=srcs+"ona"+"Stamp"+"Ready";}'
            '}catch(e){}})()';
        rendered = await nativeHiddenPage(detail,
                waitFor: 'onaStampReady', timeoutSec: 12, initJs: stampJs)
            .timeout(const Duration(seconds: 12),
                onTimeout: () => null);
        if (rendered != null &&
            _trailerPageProvesCode(rendered, detail, code)) {
          proven = true;
          final JavTrailer? hit = await tryCandidates(_trailerStreamsIn(
              rendered, detail, code,
              trailerOnlySite: trailerOnlySite));
          if (hit != null) return hit;
        } else if (rendered != null &&
            _trailerPageWrongCode(rendered, code)) {
          continue; // wrong card: no iframe hop off it
        }
      }
      if (!proven) continue;
      // One iframe hop (trailer player embed) off a proven page
      // only: embed URL must carry the trailer marker, hop page
      // must not name a different code, and trailerOnlySite is
      // NOT forced — on javfilms the marker must still hold
      // (the embed URL marker counts in _trailerStreamsIn).
      final String hopSource =
          _trailerUnescape('${page.body}\n${rendered ?? ''}');
      int hops = 0;
      for (final RegExpMatch m in RegExp(
              r'''<iframe\b[^>]*src\s*=\s*["']([^"']+)["']''',
              caseSensitive: false)
          .allMatches(hopSource)) {
        if (hops >= 2) break;
        final String src = (m.group(1) ?? '').trim();
        if (!RegExp(r'trailer|sample|preview|litevideo|dmm',
                caseSensitive: false)
            .hasMatch(src)) {
          continue;
        }
        hops++;
        final String hop = Uri.parse(detail).resolve(src).toString();
        final AdultFetchResult hopPage =
            await adultGet(hop, timeoutSec: 8, referer: detail);
        if (!hopPage.ok ||
            _trailerPageWrongCode(hopPage.body, code)) {
          continue;
        }
        final JavTrailer? hit = await tryCandidates(_trailerStreamsIn(
            hopPage.body, hopPage.url, code,
            trailerOnlySite: false));
        if (hit != null) return hit;
      }
    }
  } catch (_) {
    return null;
  }
  return null;
}

/// Trailer for [code] from javtrailers.com / javfilms.com only,
/// both checked in parallel; javtrailers wins when both answer.
/// Null = no trailer found on either (honest not-available).
Future<JavTrailer?> fetchJavTrailer(String code) {
  final String c = code.trim().toUpperCase();
  // Plain, digit-leading (300MIUM-973) and FC2PPV shapes all
  // get a real search; only unsearchable shapes read null.
  if (!RegExp(r'^[A-Z0-9]+-\d+$').hasMatch(c)) {
    return Future<JavTrailer?>.value(null);
  }
  final int now = DateTime.now().millisecondsSinceEpoch;
  final (JavTrailer, int)? hit = _javTrailerCache[c];
  if (hit != null && now - hit.$2 < 30 * 60 * 1000) {
    return Future<JavTrailer?>.value(hit.$1);
  }
  final int? miss = _javTrailerMiss[c];
  if (miss != null && now - miss < 10 * 60 * 1000) {
    return Future<JavTrailer?>.value(null);
  }
  return _javTrailerFlight[c] ??= _fetchJavTrailerNow(c).whenComplete(() {
    _javTrailerFlight.remove(c);
  });
}

Future<JavTrailer?> _fetchJavTrailerNow(String c) async {
  JavTrailer? first;
  JavTrailer? second;
  bool firstDone = false;
  bool secondDone = false;
  Timer? grace;
  final Completer<JavTrailer?> done = Completer<JavTrailer?>();
  void finish(JavTrailer? v) {
    grace?.cancel();
    if (!done.isCompleted) done.complete(v);
  }

  void settle() {
    if (done.isCompleted) return;
    if (first != null) {
      finish(first);
    } else if (firstDone && secondDone) {
      finish(second);
    } else if (second != null && grace == null) {
      // javfilms hit first: give javtrailers a short grace
      // to win, never hold the hit for the full 40s (M4).
      grace = Timer(const Duration(seconds: 5), () => finish(second));
    }
  }

  // A leg landing after the deadline/grace still seats its
  // hit in cache (javtrailers outranks javfilms), so the
  // next open plays instead of reading a poisoned miss.
  void cacheHit(JavTrailer? v, {required bool isFirst}) {
    if (v == null) return;
    final int now = DateTime.now().millisecondsSinceEpoch;
    final (JavTrailer, int)? existing = _javTrailerCache[c];
    // Fresh javtrailers hit already cached wins; an expired
    // entry never blocks a late javfilms hit seating.
    if (!isFirst &&
        existing != null &&
        now - existing.$2 < 30 * 60 * 1000) {
      return;
    }
    _javTrailerCache[c] = (v, now);
    _javTrailerMiss.remove(c);
  }

  // Both sites parallel, hidden budget split 2+2 across them,
  // javtrailers wins; a fast hit is never held hostage to the
  // slow leg, and the whole check has a 40 s deadline so the
  // Checking spinner cannot run for minutes.
  _trailerFromSite('javtrailers.com', 'JavTrailers', c,
          trailerOnlySite: true, hiddenBudget: 2)
      .then((JavTrailer? v) {
    first = v;
    firstDone = true;
    cacheHit(v, isFirst: true);
    settle();
  }).catchError((Object _) {
    firstDone = true;
    settle();
  });
  _trailerFromSite('javfilms.com', 'JAVFilms', c,
          trailerOnlySite: false, hiddenBudget: 2)
      .then((JavTrailer? v) {
    second = v;
    secondDone = true;
    cacheHit(v, isFirst: false);
    settle();
  }).catchError((Object _) {
    secondDone = true;
    settle();
  });
  bool timedOut = false;
  final JavTrailer? found = await done.future.timeout(
      const Duration(seconds: 40), onTimeout: () {
    timedOut = true;
    grace?.cancel();
    return first ?? second;
  });
  final int now = DateTime.now().millisecondsSinceEpoch;
  if (found != null) {
    _javTrailerCache[c] = (found, now);
    _javTrailerMiss.remove(c);
  } else if (!timedOut) {
    // Miss cache only when BOTH legs really finished null:
    // a deadline timeout with legs still running must not
    // hide a trailer they find seconds later (M4).
    _javTrailerMiss[c] = now;
  }
  return found;
}

/// POST JSON with the same body cap; returns (status, body), (0,'') on
/// any failure. Worker routes only — no key ever leaves the Worker.
Future<(int, String)> _postJson(String url, Object payload,
    {int timeoutSec = 45}) async {
  final HttpClient client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..userAgent = _ua;
  try {
    final HttpClientRequest req = await client
        .postUrl(Uri.parse(url))
        .timeout(const Duration(seconds: 15));
    // Worker JSON payload must never be re-sent to a redirect target.
    req.followRedirects = false;
    req.headers.contentType = ContentType.json;
    req.add(utf8.encode(jsonEncode(payload)));
    final HttpClientResponse res =
        await req.close().timeout(Duration(seconds: timeoutSec));
    final BytesBuilder bytes = BytesBuilder(copy: false);
    await for (final List<int> chunk
        in res.timeout(const Duration(seconds: 8))) {
      bytes.add(chunk);
      if (bytes.length > 2 * 1024 * 1024) break;
    }
    return (
      res.statusCode,
      utf8.decode(bytes.takeBytes(), allowMalformed: true)
    );
  } catch (e) {
    if (kDebugMode) debugPrint('POST $url failed: $e');
    return (0, '');
  } finally {
    client.close(force: true);
  }
}

const Map<String, String> _namedEntities = <String, String>{
  'amp': '&', 'lt': '<', 'gt': '>', 'quot': '"', 'apos': "'",
  'nbsp': ' ', 'tab': ' ', 'newline': ' ', 'ndash': '\u2013',
  'mdash': '\u2014', 'hellip': '\u2026', 'rsquo': '\u2019',
  'lsquo': '\u2018', 'rdquo': '\u201d', 'ldquo': '\u201c',
  'sbquo': '\u201a', 'bdquo': '\u201e', 'copy': '\u00a9',
  'reg': '\u00ae', 'trade': '\u2122', 'deg': '\u00b0',
  'middot': '\u00b7', 'bull': '\u2022', 'laquo': '\u00ab',
  'raquo': '\u00bb', 'eacute': '\u00e9', 'egrave': '\u00e8',
  'agrave': '\u00e0', 'ccedil': '\u00e7', 'ouml': '\u00f6',
  'uuml': '\u00fc', 'auml': '\u00e4', 'szlig': '\u00df',
  'ntilde': '\u00f1', 'iexcl': '\u00a1', 'iquest': '\u00bf',
  'cent': '\u00a2', 'pound': '\u00a3', 'yen': '\u00a5',
  'euro': '\u20ac',
};

/// Decode HTML entities and JSON unicode escapes in listing text.
/// The old fixed list missed &#039; (zero-padded, rendered raw on
/// cards: "She&#039;s") and every \uXXXX but two ("\u2013" shown
/// literally). Two passes for double-encoded payloads
/// (&amp;#039;, \\u2013); unknown named entities stay verbatim.
String _unescape(String s) {
  if (!s.contains('&') && !s.contains(r'\')) return s;
  String charOf(int cp) =>
      (cp <= 0 || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF))
          ? ' '
          : String.fromCharCode(cp);
  String out = s;
  for (int pass = 0; pass < 2; pass++) {
    final String before = out;
    out = out
        .replaceAllMapped(RegExp(r'\\+u([0-9a-fA-F]{4})'),
            (Match m) => charOf(int.parse(m.group(1)!, radix: 16)))
        .replaceAllMapped(RegExp(r'&#(\d{1,7});'),
            (Match m) => charOf(int.parse(m.group(1)!)))
        .replaceAllMapped(RegExp(r'&#[xX]([0-9a-fA-F]{1,6});'),
            (Match m) => charOf(int.parse(m.group(1)!, radix: 16)))
        .replaceAllMapped(
            RegExp(r'&([a-zA-Z][a-zA-Z0-9]{1,10});'),
            (Match m) =>
                _namedEntities[m.group(1)!.toLowerCase()] ??
                m.group(0)!)
        .replaceAll(r'\/', '/')
        .replaceAll(r'\n', ' ')
        .replaceAll(r'\r', ' ')
        .replaceAll(r'\t', ' ');
    if (out == before) break;
  }
  return out;
}

String _stripTags(String s) =>
    _unescape(s.replaceAll(RegExp(r'<[^>]*>'), ' '))
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();

String _abs(String base, String href) {
  if (href.isEmpty) return '';
  try {
    final Uri u = Uri.parse(base).resolve(_unescape(href.trim()));
    // javascript:/data:/file: hrefs from listing HTML must never reach
    // browse(), the player, or Image.network.
    if ((u.scheme != 'http' && u.scheme != 'https') ||
        u.host.isEmpty ||
        isLoopbackOrMetadataHost(u.host)) {
      return '';
    }
    return u.toString();
  } catch (e) {
    return '';
  }
}

int _durationOf(String text) {
  final RegExpMatch? m =
      RegExp(r'\b(?:(\d{1,2}):)?([0-5]?\d):([0-5]\d)\b').firstMatch(text);
  if (m != null) {
    return (int.tryParse(m.group(1) ?? '0') ?? 0) * 3600 +
        (int.tryParse(m.group(2) ?? '0') ?? 0) * 60 +
        (int.tryParse(m.group(3) ?? '0') ?? 0);
  }
  // Listings that publish no h:mm:ss badge (GIGA's duration span is
  // empty, JavGuru prints none) sometimes carry the length as a
  // data attribute, ISO-8601, or a labelled minute count on the
  // card/detail markup. Labelled only: a bare '5 Mins Prior' /
  // '4 Full Hours' title phrase must never become a duration.
  final RegExpMatch? attr = RegExp(
          r'data-(?:duration|length|runtime)["\x27]?\s*[:=]\s*["\x27]?(\d{2,6})\b',
          caseSensitive: false)
      .firstMatch(text);
  if (attr != null) {
    final int v = int.tryParse(attr.group(1) ?? '') ?? 0;
    if (v >= 30 && v <= 36000) return v;
  }
  final RegExpMatch? iso =
      RegExp(r'\bPT(?:(\d{1,2})H)?(?:(\d{1,3})M)?(?:(\d{1,2})S)?\b')
          .firstMatch(text);
  if (iso != null &&
      (iso.group(1) != null || iso.group(2) != null)) {
    return (int.tryParse(iso.group(1) ?? '0') ?? 0) * 3600 +
        (int.tryParse(iso.group(2) ?? '0') ?? 0) * 60 +
        (int.tryParse(iso.group(3) ?? '0') ?? 0);
  }
  final RegExpMatch? labelled = RegExp(
          r'(?:duration|runtime|length)\s*[:\-]?\s*(\d{1,4})\s*(?:min|mins|minutes)\b',
          caseSensitive: false)
      .firstMatch(text);
  if (labelled != null) {
    return (int.tryParse(labelled.group(1) ?? '0') ?? 0) * 60;
  }
  return 0;
}


/// A poster/photo URL that is really a thumbnail, not site chrome:
/// logos, language flags, icons, avatars, sprites and placeholders
/// were being shown as huge/blank/broken card posters.
bool isRealPosterUrl(String url) {
  final String u = url.trim();
  if (!u.startsWith('http://') && !u.startsWith('https://')) return false;
  final Uri? uri = Uri.tryParse(u);
  if (uri == null || uri.host.isEmpty) return false;
  final String path = uri.path.toLowerCase();
  if (path.endsWith('.svg') || path.endsWith('.ico')) return false;
  const List<String> junk = <String>[
    // NOT bare 'avatar': real actress DPs live under /avatars/…
    // (javtiful) and were rejected into letter circles. Only
    // default/blank avatar chrome is junk.
    'logo', 'flag', 'icon', 'default-avatar', 'avatar-default',
    'no-avatar', 'blank-avatar', 'sprite', 'placeholder',
    'blank', 'favicon', 'watermark', 'banner', 'advert', 'spacer',
    'pixel', '1x1', 'no-thumb', 'nothumb', 'noimage', 'no-image',
    'default-thumb', 'default_thumb', 'default-avatar', '/lang/',
    '/language/', '/flags/', 'toggle', 'loading', 'spinner',
  ];
  return !junk.any(path.contains);
}

/// Browser headers for poster/photo loads. Image.network alone
/// sends the Dart UA and no Referer; hotlink-guarded poster hosts
/// (javtiful.com above all) answer 403 and the card went blank.
/// Old app <img> sent the page Referer automatically — restore it:
/// the owning site's origin when known, else the image origin.
Map<String, String> imageHeadersFor(String url, {String siteId = ''}) {
  String referer = '';
  for (final AdultSite s in allAdultSites) {
    if (s.id == siteId) referer = '${s.base}/';
  }
  if (referer.isEmpty) {
    final Uri? u = Uri.tryParse(url);
    if (u != null && u.host.isNotEmpty) referer = '${u.origin}/';
  }
  return <String, String>{
    'User-Agent': _ua,
    // No image/avif: Flutter cannot decode it here and
    // DiskImage rejects the mime, so advertising avif made
    // avif-serving CDNs answer an undecodable body — the card
    // burned a full download, then waited for the proxy
    // (Part2/16,18,57,61,86,89 thumbnail lateness).
    'Accept': 'image/webp,image/png,image/jpeg,image/*,*/*;q=0.8',
    if (referer.isNotEmpty) 'Referer': referer,
  };
}

/// Worker image proxy (keys stay in the Worker): second chance
/// when the poster host blocks the phone directly.
String workerImgProxy(String url) =>
    '$adultWorkerUrl/img?u=${Uri.encodeComponent(url)}';

const Set<String> _junkTitles = <String>{
  'toggle search', 'toggle menu', 'toggle navigation', 'menu',
  'search', 'home', 'login', 'log in', 'sign up', 'signup',
  'register', 'categories', 'category', 'tags', 'tag', 'pornstars',
  'pornstar', 'models', 'model', 'channels', 'channel', 'studios',
  'studio', 'videos', 'video', 'latest videos', 'popular videos',
  'most viewed', 'top rated', 'trending', 'view all', 'see all',
  'show more', 'load more', 'next', 'previous', 'prev', 'back',
  'language', 'languages', 'english', 'deutsch', 'german',
  'français', 'french', 'español', 'spanish', 'italiano', 'italian',
  'português', 'portuguese', 'русский', 'russian', '日本語',
  'japanese', '中文', 'chinese', '한국어', 'korean', 'हिन्दी',
  'hindi', 'العربية', 'arabic', 'türkçe', 'turkish', 'nederlands',
  'dutch', 'polski', 'polish', 'čeština', 'czech', 'română',
  'romanian', 'magyar', 'hungarian', 'svenska', 'swedish', 'dansk',
  'danish', 'norsk', 'norwegian', 'suomi', 'finnish', 'ελληνικά',
  'greek', 'українська', 'ukrainian', 'български', 'bulgarian',
  'hrvatski', 'croatian', 'srpski', 'serbian', 'slovenčina',
  'slovak', 'slovenščina', 'slovenian', 'lietuvių', 'lithuanian',
  'latviešu', 'latvian', 'eesti', 'estonian', 'tiếng việt',
  'vietnamese', 'ภาษาไทย', 'thai', 'bahasa indonesia',
  'indonesian', 'bahasa melayu', 'malay', 'filipino', 'tagalog',
  'বাংলা', 'bengali', 'اردو', 'urdu', 'فارسی', 'persian', 'עברית',
  'hebrew',
  // Single-word category labels are nav, not video titles.
  'amateur', 'anal', 'anime', 'arab', 'asian', 'bbw', 'bdsm',
  'beach', 'blonde', 'blowjob', 'bondage', 'brunette', 'bukkake',
  'chubby', 'cosplay', 'creampie', 'cumshot', 'deepthroat',
  'ebony', 'facial', 'fetish', 'fisting', 'gangbang', 'gym',
  'handjob', 'hardcore', 'hentai', 'indian', 'interracial',
  'latina', 'lesbian', 'massage', 'mature', 'milf', 'mom',
  'nurse', 'office', 'orgy', 'outdoor', 'pov', 'pregnant',
  'public', 'rough', 'solo', 'squirt', 'teacher', 'threesome',
  'trans', 'wife',
};

/// Clean a listing title, or '' when it is not a real title at all:
/// a URL/domain, nav/language/category label, or only a duration /
/// view-count / quality badge. Cards must never show a URL subtitle.
final Map<String, String> _cleanTitleCache = <String, String>{};

String cleanListingTitle(String raw,
    {String siteName = '', String code = ''}) {
  // Card builds call this per frame; memoise by raw+site+code.
  final String key = '$siteName\u0000$code\u0000$raw';
  final String? hit = _cleanTitleCache[key];
  if (hit != null) return hit;
  final String out =
      _cleanListingTitle(raw, siteName: siteName, code: code);
  if (_cleanTitleCache.length > 4000) _cleanTitleCache.clear();
  _cleanTitleCache[key] = out;
  return out;
}

/// Strip the listing meta that tube anchors glue onto the title
/// text. Phone evidence (JAV hub subtitles): "0 0% YMLW-039 ..."
/// (views + rating), "1 week ago mosaic Mosaic SVBGR-005
/// She&#039;s ..." (date-ago + tag twice + entity), a literal
/// "\u2013", and the code repeated under its own code row.
/// Part6/21,71,72: a Sxyprn title can BE an embedded doodstream
/// URL + hashtags (not only a URL at the very start, the only
/// shape rejected before), and western search anchors glue an
/// absolute date / uploader username onto the title in either
/// order. Embedded URL/hashtag/@handle tokens and explicit
/// date/username meta are display junk wherever they sit; a
/// bare year, "Part #1" or "By The Sea" is a real title.
/// [code] is the card's known code: that exact prefix (hyphen,
/// space, underscore or compact form) is a duplicate, never title.
/// Without [code] (parsers) a code-only title returns the code so
/// the card/source is not lost; with [code] it returns '' and the
/// code row stands alone.
/// Western listing junk glued into the title text itself
/// (Part6/21,54,63,64,71,72,83): a raw doodstream/host URL,
/// hashtag spam, an @handle / uploader name and a full calendar
/// date are meta, never title — wherever they sit in the string,
/// not only as the whole title. Handle-like means digit /
/// underscore / dot / @: a plain word ("by John", "Agent 47")
/// is title text and stays. A JAV code is never touched here.
String _stripWesternJunk(String t) {
  const String months =
      r'(?:jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?';
  const String date =
      r'(?:\d{4}[-/.]\d{1,2}[-/.]\d{1,2}|\d{1,2}[-/.]\d{1,2}[-/.]\d{2,4}'
      r'|' +
          months +
          r'\s+\d{1,2}(?:st|nd|rd|th)?,?\s+\d{4}'
      r'|\d{1,2}(?:st|nd|rd|th)?\s+' +
          months +
          r',?\s+\d{4})'
      r'(?:\s+(?:at\s+)?\d{1,2}:\d{2}(?::\d{2})?\s*(?:am|pm)?)?';
  for (int i = 0; i < 3; i++) {
    final String before = t;
    t = t
        // Percent-encoded / filename-shaped titles.
        .replaceAll(RegExp(r'\.(?:mp4|mkv|avi|mov|webm|wmv|flv)\b',
            caseSensitive: false), ' ')
        // URLs and bare hostnames, embedded or whole-string:
        // "https://doodstream.com/e/x", "www.fullporn.to/...",
        // "doodstream.com/e/x", a lone "xmovies.site".
        .replaceAll(
            RegExp(r'\b(?:https?://|www\.)\S+', caseSensitive: false), ' ')
        .replaceAll(
            RegExp(
                r'\b[a-z0-9-]+(?:\.[a-z0-9-]+)*\.(?:com|net|org|io|co|to|site|live|tv|me|cc|xyz|club|vip|pro|info|biz|stream|watch|online|tube|porn|xxx|adult|cam)(?:/\S*)?',
                caseSensitive: false),
            ' ')
        // Orphan embed path left when the host was spaced out.
        .replaceAll(
            RegExp(r'(?:^|\s)/(?:e|d|v|video|videos|watch)/[A-Za-z0-9_-]+'),
            ' ')
        // Hashtag spam and @handles, anywhere ("#1" ranking is
        // title text, not a hashtag, and stays).
        .replaceAll(
            RegExp(r'#(?=[^\s#]*[\p{L}_])[^\s#]+', unicode: true), ' ')
        .replaceAll(RegExp(r'@[A-Za-z0-9_.]+'), ' ')
        // Full calendar dates, with their upload label / clock.
        .replaceAll(
            RegExp(
                r'\b(?:uploaded|posted|added|published|shared)?\s*(?:on\s+)?' +
                    date +
                    r'\b',
                caseSensitive: false),
            ' ')
        // Uploader labels: "uploaded by x", "uploader: x",
        // "channel - x", handle-like "by john_doe99".
        .replaceAll(
            RegExp(
                r'\b(?:uploaded|posted|added|published|shared)\s+by\s+\S+',
                caseSensitive: false),
            ' ')
        .replaceAll(
            RegExp(r'\b(?:uploader|channel|user|author)\s*[:\-]\s*\S+',
                caseSensitive: false),
            ' ')
        // "by: john_doe99" is a label; "Stand By - Me" is a
        // title, so a bare "by" label needs a handle-like name.
        .replaceAll(
            RegExp(
                r'\bby\s*[:\-]\s*(?:[A-Za-z0-9]*_[A-Za-z0-9_.]*|[A-Za-z]+[0-9]{2,}[A-Za-z0-9_.]*)\b',
                caseSensitive: false),
            ' ')
        .replaceAll(
            RegExp(
                r'\bby\s+(?:[A-Za-z0-9]*_[A-Za-z0-9_.]*|[A-Za-z]+[0-9]{2,}[A-Za-z0-9_.]*)\b',
                caseSensitive: false),
            ' ')
        // Handle glued on with a separator, either end:
        // "john_doe99 - Title", "Title | john99". Letters are
        // required and a digit suffix needs 2+ digits, so a JAV
        // code tail ("SONE-620") and "Title - Part2" survive.
        .replaceAll(
            RegExp(
                r'^(?![A-Za-z0-9]+(?:_[0-9]+)+(?:\s|$|[-|·:–—]))(?:(?=[A-Za-z0-9_.]*\d)[A-Za-z0-9]*_[A-Za-z0-9_.]{2,29}|[A-Za-z]+[0-9]{2,}[A-Za-z0-9_.]*)\s*[-|·:–—]\s*'),
            '')
        .replaceAll(
            RegExp(
                r'\s*[-|·:–—]\s*(?![A-Za-z0-9]+(?:_[0-9]+)+$)(?:(?=[A-Za-z0-9_.]*\d)[A-Za-z0-9]*_[A-Za-z0-9_.]{2,29}|[A-Za-z]+[0-9]{2,}[A-Za-z0-9_.]*)$'),
            '')
        // Bare underscore handle glued on with only a space.
        // A digit is required: "Real_Title Here" is a filename
        // title segment, "john_doe99 Title" is a handle.
        .replaceAll(RegExp(r'^(?![A-Za-z0-9]+(?:_[0-9]+)+\s)(?=[A-Za-z0-9_.]*\d)[A-Za-z0-9]*_[A-Za-z0-9_.]+\s+(?=\S)'), '')
        .replaceAll(RegExp(r'\s+(?![A-Za-z0-9]+(?:_[0-9]+)+$)(?=[A-Za-z0-9_.]*\d)[A-Za-z0-9]*_[A-Za-z0-9_.]+$'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim()
        .replaceAll(RegExp(r'^[-|·:–—_,]+|[-|·:–—_,]+$'), '')
        .trim();
    if (t == before) break;
  }
  return t;
}

String _cleanListingTitle(String raw,
    {String siteName = '', String code = ''}) {
  // An <img onerror="$(this).append(' No image ')"> attribute leaked
  // into some titles: page script, never a title.
  if (raw.contains(r'$(this)')) return '';
  String t = _stripTags(raw);
  if (t.isEmpty) return '';
  // FC2-PPV-1234567 is the written form of catalogue code
  // FC2PPV-1234567: normalise the prefix so the code strips
  // below recognise it instead of leaving it in the title.
  t = t.replaceFirst(
      RegExp(r'^FC2[-_ ]?PPV[-_ ]?(?=\d)', caseSensitive: false),
      'FC2PPV-');
  // Filename/percent-encoded western titles ("Real_Title%20Here"):
  // decode first so the junk passes see real separators.
  if (t.contains('%20')) {
    try {
      t = Uri.decodeComponent(t);
    } catch (_) {}
  }
  final String monthPat =
      r'(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|'
      r'jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|'
      r'oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?';
  final String datePat =
      r'(?:(?:19|20)\d{2}[-/.](?:0?[1-9]|1[0-2])[-/.]'
      r'(?:0?[1-9]|[12]\d|3[01])'
      r'|(?:0?[1-9]|[12]\d|3[01])[-/.](?:0?[1-9]|1[0-2])[-/.]'
      r'(?:19|20)\d{2}'
      r'|(?:0?[1-9]|1[0-2])[-/.](?:0?[1-9]|[12]\d|3[01])[-/.]'
      r'(?:19|20)\d{2}|' +
      monthPat +
      r'\s+(?:0?[1-9]|[12]\d|3[01])(?:st|nd|rd|th)?,?\s+'
      r'(?:19|20)\d{2}'
      r'|(?:0?[1-9]|[12]\d|3[01])(?:st|nd|rd|th)?\s+' +
      monthPat +
      r'\s+(?:19|20)\d{2}'
      r'|(?:19|20)\d{2}年(?:0?[1-9]|1[0-2])月'
      r'(?:0?[1-9]|[12]\d|3[01])日)';
  final String handlePat = r'[\p{L}\p{N}_.-]{2,32}';
  // Embedded junk tokens anywhere in the title, not only at the
  // start: scheme/www/bare-domain URL (doodstream.com/d/...),
  // e-mail, #hashtag (never "#1") and @handle. A real title
  // after the URL survives; URL+hashtags alone becomes ''.
  t = t
      .replaceAll(
          RegExp(r'https?://[^\s)\]}]+|www\.[^\s)\]}]+',
              caseSensitive: false),
          ' ')
      .replaceAll(
          RegExp(
              r'\b[\w-]+(?:\.[\w-]+)*\.(?:com|net|org|to|la|sh|io|'
              r'me|tv|cc|xyz|site|online|info|biz|co|in|bd)/[^\s)\]}]*',
              caseSensitive: false),
          ' ')
      .replaceAll(RegExp(r'\b[\w.+-]+@[\w-]+(?:\.[\w-]+)+\b'), ' ')
      .replaceAll(
          RegExp(r'#[\p{L}_][\p{L}\p{N}_]*', unicode: true), ' ')
      .replaceAll(
          RegExp(r'@[\p{L}\p{N}_.-]+', unicode: true), ' ')
      // Labelled meta glued mid-title: "Added 2025-12-20",
      // "Views: 1.2M", "Duration: 12:34", "Rating: 98%".
      .replaceAll(
          RegExp(
              r'\b(?:added|uploaded|posted)(?:\s+on)?\s*:?\s*' +
                  datePat +
                  // Not \b: Dart \b is ASCII-only, so a JP date
                  // (…日 + space) has no word boundary there.
                  r'(?=\s|$|[-|·:–—])',
              caseSensitive: false),
          ' ')
      .replaceAll(
          RegExp(
              r'\b(?:views?|duration|rating)\s*:\s*'
              // Duration/rating before the bare number, or
              // "Duration: 12:34" leaves ":34" behind.
              r'(?:(?:\d{1,2}:)?[0-5]?\d:[0-5]\d|'
              r'\d+(?:\.\d+)?\s*%|[\d.,]+\s*[km]?)',
              caseSensitive: false),
          ' ')
      .replaceAll(RegExp(r'\[\s*\]|\(\s*\)|\{\s*\}'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  // Filename shape with no spaces ("Hot_Wife_At_Home"): space
  // the underscores, so a real underscored word inside a spaced
  // title stays. A code shape (CARIBBEANCOM_010920_001) is
  // never respaced.
  if (!t.contains(' ') &&
      t.contains('_') &&
      !RegExp(r'^[A-Za-z0-9]+(_[0-9]+)+$').hasMatch(t)) {
    t = t.replaceAll('_', ' ');
  }
  t = _stripWesternJunk(t);
  // Filename shape surviving junk removal ("Hot_Wife_At_Home"
  // after its hashtag/ext were stripped): space underscores
  // token by token, never inside a code-shaped token glued to
  // a real title ("CARIBBEANCOM_010920_001 Real Title").
  if (t.contains('_') && '_'.allMatches(t).length >= 2) {
    t = t
        .split(' ')
        .map((String w) =>
            RegExp(r'^[A-Za-z0-9]+(_[0-9]+)+$').hasMatch(w)
                ? w
                : w.replaceAll('_', ' '))
        .join(' ');
  }
  if (t.isEmpty) return '';
  final String low = t.toLowerCase();
  if (RegExp(r'^[\w-]+(\.[\w-]+)+(/\S*)?$').hasMatch(low)) {
    return '';
  }
  if (low.contains('toggle')) return '';
  final String wantCode = normalizeCode(code);
  String codeOnly = '';
  const String sep = r'\s*[-|·:–—]?\s*';
  // Prefix junk stacks ("1 week ago mosaic Mosaic CODE ..."), so
  // strip one layer at a time until nothing changes.
  for (int i = 0; i < 8 && t.isNotEmpty; i++) {
    final String before = t;
    t = t.trim().replaceAll(RegExp(r'^[-|·:–—_]+'), '').trim();
    // Site name glued on ("JavSeen - Title"): never title, and
    // never the code row either (adult.dart code fallback).
    if (siteName.isNotEmpty &&
        t.toLowerCase().startsWith(siteName.toLowerCase())) {
      final String rest = t.substring(siteName.length);
      if (rest.trim().isEmpty) return '';
      if (RegExp(r'^\s*[-|·:–—]').hasMatch(rest)) {
        t = rest.replaceFirst(RegExp(r'^\s*[-|·:–—]\s*'), '');
      }
    }
    // Bracketed tag/code/year only: "[English Sub]", "[SONE-620]",
    // "[2024]". A bracketed real phrase stays.
    t = t.replaceFirst(
        RegExp(
            r'^\[(?:[^\]]*(?:mosaic|uncensored|censored|decensored|leaked|english|eng[-\s]?sub|subbed|hd|4k|1080p|720p|480p|vr|premium|vip)[^\]]*'
            r'|[A-Za-z][A-Za-z0-9]{0,14}-\d[^\]]*|\d{4})\]' +
                sep,
            caseSensitive: false),
        '');
    t = t.replaceFirst(
        RegExp(
            r'^\((?:[^)]*(?:mosaic|uncensored|censored|decensored|leaked|english|sub|hd|4k|1080p|720p)[^)]*)\)' +
                sep,
            caseSensitive: false),
        '');
    // Date-ago meta: "1 week ago", "Added 3 days ago".
    t = t.replaceFirst(
        RegExp(
            r'^(?:added|uploaded|posted)?\s*(?:\d+|a|an)\s+(?:seconds?|minutes?|hours?|days?|weeks?|months?|years?)\s+ago\b' +
                sep,
            caseSensitive: false),
        '');
    // Absolute-date meta: "2025-12-20 Title", "20 Dec 2025 - ...",
    // "Added on Dec 20, 2025 ...". A bare year stays (real title).
    t = t.replaceFirst(
        RegExp(
            r'^(?:added|uploaded|posted)?\s*(?:on\s+)?' +
                datePat +
                r'(?:\s+\d{1,2}:\d{2}(?::\d{2})?)?' +
                r'(?:\s*[-|·:–—]\s*|\s+|$)',
            caseSensitive: false),
        '');
    t = t.replaceFirst(
        RegExp(r'^(?:yesterday|today)\s*[-|·:–—]\s*',
            caseSensitive: false),
        '');
    // Uploader meta, explicit shapes only: "Uploader: name",
    // "Uploaded by name Title", "by @name - ..." (@name already
    // removed above, leaving the bare "by"). "By The Sea" has no
    // separator/label and stays whole.
    t = t.replaceFirst(
        RegExp(
            r'^(?:uploader|user|channel|author)\s*[-|·:]\s*@?' +
                handlePat +
                sep,
            caseSensitive: false,
            unicode: true),
        '');
    t = t.replaceFirst(
        RegExp(
            r'^(?:uploaded|posted|added)\s+by\s+@?' +
                handlePat +
                r'(?:\s*[-|·:–—]\s*|\s+|$)',
            caseSensitive: false,
            unicode: true),
        '');
    t = t.replaceFirst(
        RegExp(r'^by\s*(?:[-|·:–—]\s*|$)', caseSensitive: false), '');
    // Username glued BEFORE the meta it belongs to blocked every
    // strip above: "someuser 2 days ago Real Title", "someuser ·
    // 1.2M views Real Title". One handle token, only when real
    // meta AND a multi-word title follow it, so a one-word real
    // title with trailing meta ("Love 1.2M views") is kept and
    // the trailing loop below removes only the meta.
    t = t.replaceFirst(
        RegExp(
            r'^' +
                handlePat +
                r'(?:\s+|\s*[·|•]\s*)(?=(?:(?:\d+|a|an)\s+'
                r'(?:seconds?|minutes?|hours?|days?|weeks?|months?|'
                r'years?)\s+ago\b|' +
                datePat +
                r'(?=\s|$|[-|·:–—])|[\d.,]+\s*[km]?\s+(?:views?|likes?)\b)'
                r'\s*[-|·:–—]?\s*\S+\s+\S)',
            caseSensitive: false,
            unicode: true),
        '');
    // "user123 · Title": a separator-led single token carrying a
    // digit/underscore is a handle, not a title word.
    t = t.replaceFirst(
        RegExp(
            r'^(?!(?:part|ep|episode|vol|chapter|season)\d+\b)'
            r'(?=[\p{L}\p{N}_.-]*[\d_])' +
                handlePat +
                r'\s*[·|•]\s*',
            caseSensitive: false,
            unicode: true),
        '');
    // Views / rating meta: "1.2K views", "0 0%", "98%".
    t = t.replaceFirst(
        RegExp(r'^[\d.,]+\s*[km]?\s+(?:views?|likes?|watching)\b' + sep,
            caseSensitive: false),
        '');
    t = t.replaceFirst(RegExp(r'^\d[\d.,]*\s+(?=\d+(?:\.\d+)?\s*%)'), '');
    t = t.replaceFirst(RegExp(r'^\d+(?:\.\d+)?\s*%' + sep), '');
    // Bare view count glued before the code: "0 YMLW-039 ...".
    // (A bare number before words stays: "3 Sisters" is a title.)
    t = t.replaceFirst(
        RegExp(r'^[\d.,]+\s*[km]?\s+(?=[A-Za-z]{2,}[0-9]*-\d)'), '');
    // Leading duration badge.
    t = t.replaceFirst(
        RegExp(r'^(?:\d{1,2}:)?[0-5]?\d:[0-5]\d\b' + sep), '');
    // Tag words, any case, repeated: mosaic / English Sub / HD.
    t = t.replaceFirst(
        RegExp(
            r'^(?:no[-\s]?mosaic|mosaic|uncensored|censored|decensored|leaked|english[-\s]?sub(?:title)?s?|eng[-\s]?sub|subbed|full[-\s]?hd|hd|4k|1080p|720p|480p)\b' +
                sep,
            caseSensitive: false),
        '');
    // The card's own code in any separator/compact form.
    if (wantCode.isNotEmpty) {
      // The code's own separators are the optional part:
      // SONE-620 / sone 620 / SONE620 / SONE_620 are one code.
      final String pat = wantCode
          .split('')
          .map((String c) => c == '-'
              ? r'[-_ ]*'
              : c == '_'
                  ? r'[-_ ]?'
                  : RegExp.escape(c))
          .join();
      final RegExpMatch? wm = RegExp(
              '^' + pat + r'(?:\s*[-|·:–—]\s*|\s+|$)',
              caseSensitive: false)
          .firstMatch(t);
      if (wm != null) {
        final String rest = t.substring(wm.end).trim();
        if (rest.isEmpty) codeOnly = wantCode;
        t = rest;
      }
    }
    // Any other leading code duplicating the code row. Suffix is
    // constrained so "ABC-123-Title" keeps Title, and a short
    // remainder ("ABC-123 Hi") keeps the whole string unless it
    // was the known code handled above.
    final RegExpMatch? cm = RegExp(
            r'^((?:[A-Za-z][A-Za-z0-9]{0,14}|[0-9]{1,4}[A-Za-z][A-Za-z0-9]{0,10})-\d{1,7}[A-Za-z]?(?:_\d{2,3})?(?:-[A-Za-z]{1,3})?|\d{6}-\d{2,3})'
            // A real separator/space/end must follow, or
            // "ABC-123-Real" loses "-Rea" to the suffix group.
            r'(?:\s*[-|·:–—]\s*|\s+|$)')
        .firstMatch(t);
    if (cm != null) {
      final String found = normalizeCode(cm.group(1) ?? '');
      final String rest = t.substring(cm.end).trim();
      if (found.isNotEmpty && (rest.isEmpty || rest.length >= 4)) {
        if (rest.isEmpty) codeOnly = found;
        t = rest;
      }
    }
    if (t == before) break;
  }
  t = t.replaceAll(RegExp(r'\s+'), ' ').trim();
  // Trailing meta glued the same way: duration, views, rating,
  // date-ago, bracketed tag, site name, plus Part6 absolute
  // date / uploader username in either order ("... views
  // someuser 2 days ago" needs date, then meta+handle, then
  // the title stands alone).
  for (int i = 0; i < 6 && t.isNotEmpty; i++) {
    final String before = t;
    t = t
        .replaceAll(
            RegExp(r'\s*[-|·:–—]?\s*(?:\d{1,2}:)?[0-5]?\d:[0-5]\d\s*$'),
            '')
        .replaceAll(
            RegExp(r'\s*[-|·:–—]?\s*[\d.,]+\s*[km]?\s*(?:views?|likes?)\s*$',
                caseSensitive: false),
            '')
        .replaceAll(RegExp(r'\s*[-|·:–—]?\s*\d+(?:\.\d+)?\s*%\s*$'), '')
        .replaceAll(
            RegExp(
                r'\s*[-|·:–—]?\s*(?:\d+|a|an)\s+(?:seconds?|minutes?|hours?|days?|weeks?|months?|years?)\s+ago\s*$',
                caseSensitive: false),
            '')
        .replaceAll(
            RegExp(
                r'\s*\[(?:[^\]]*(?:mosaic|uncensored|censored|decensored|leaked|english|eng[-\s]?sub|subbed|hd|4k|1080p|720p|480p)[^\]]*)\]\s*$',
                caseSensitive: false),
            '')
        .replaceAll(
            RegExp(
                r'\s*[-|·:–—]?\s*(?:added|uploaded|posted)?\s*'
                r'(?:on\s+)?' +
                    datePat +
                    r'(?:\s+\d{1,2}:\d{2}(?::\d{2})?)?\s*$',
                caseSensitive: false),
            '')
        .replaceAll(
            RegExp(r'\s*[-|·:–—]\s*(?:yesterday|today)\s*$',
                caseSensitive: false),
            '')
        .replaceAll(
            RegExp(
                r'\s*[-|·:–—]?\s*(?:uploader|user|channel|author)'
                r'\s*[-|·:]\s*@?' +
                    handlePat +
                    r'\s*$',
                caseSensitive: false,
                unicode: true),
            '')
        .replaceAll(
            RegExp(
                r'\s*[-|·:–—]?\s*(?:uploaded|posted|added)\s+by\s+@?' +
                    handlePat +
                    r'\s*$',
                caseSensitive: false,
                unicode: true),
            '')
        // Meta then its username at the very end: the date-ago
        // strip above leaves "... 1.2M views someuser".
        .replaceAll(
            RegExp(
                r'\s*[-|·:–—]?\s*(?:[\d.,]+\s*[km]?\s*'
                r'(?:views?|likes?)|\d+(?:\.\d+)?\s*%|'
                r'(?:\d{1,2}:)?[0-5]?\d:[0-5]\d)\s+' +
                    handlePat +
                    r'\s*$',
                caseSensitive: false,
                unicode: true),
            '')
        .replaceAll(
            RegExp(
                r'\s*[·|•]\s*(?!(?:part|ep|episode|vol|chapter|season)'
                    r'\d+\b)(?=[\p{L}\p{N}_.-]*[\d_])' +
                    handlePat +
                    r'\s*$',
                caseSensitive: false,
                unicode: true),
            '')
        .trim()
        .replaceAll(RegExp(r'^[-|·:–—]+|[-|·:–—]+$'), '')
        .trim();
    if (siteName.isNotEmpty &&
        t.toLowerCase().endsWith(siteName.toLowerCase()) &&
        t.length > siteName.length) {
      final String head = t.substring(0, t.length - siteName.length);
      if (RegExp(r'[-|·:–—]\s*$').hasMatch(head)) {
        t = head.replaceAll(RegExp(r'\s*[-|·:–—]\s*$'), '').trim();
      }
    }
    if (t == before) break;
  }
  // Prefix/trailing stripping can expose date/username/URL junk
  // that was shielded behind a code or tag word; one more pass.
  t = _stripWesternJunk(t);
  final String l2 = t.toLowerCase();
  if (t.isEmpty) return wantCode.isEmpty ? codeOnly : '';
  if (_junkTitles.contains(l2)) return '';
  if (siteName.isNotEmpty && l2 == siteName.toLowerCase()) return '';
  if (wantCode.isNotEmpty && normalizeCode(t) == wantCode) return '';
  // Only badges/numbers left after cleaning is not a title.
  if (!RegExp(r'[\p{L}]', unicode: true).hasMatch(t)) {
    return wantCode.isEmpty ? codeOnly : '';
  }
  // A short real remainder after the known code ("SONE-620 Hi")
  // is still the title; without a known code, <4 chars is junk.
  if (t.length < 4 && wantCode.isEmpty) return codeOnly;
  // Keyword-stuffed western titles ran to 12 lines on the detail
  // page (Part6/83): cap at a word boundary. Cards already
  // ellipsise at 2 lines; this bounds every other surface.
  if (t.length > 140) {
    final int cut = t.lastIndexOf(' ', 140);
    t = '${t.substring(0, cut >= 100 ? cut : 140).trim()}…';
  }
  return t;
}

/// Sensible fallback title from a western title-page URL slug
/// when the fetched title was only URL/hashtag/date junk:
/// "…/real-title-here-xhAb12" -> "Real title here". Never a
/// JAV code: a code-only slug returns '' (the caller then
/// shows the site name, not an invented code headline).
String slugTitleFromUrl(String url, {String siteName = ''}) {
  final List<String> segs = (Uri.tryParse(url)?.pathSegments ??
          const <String>[])
      .where((String e) => e.isNotEmpty)
      .toList();
  if (segs.isEmpty) return '';
  String slug = segs.last;
  if (RegExp(r'^\d+$').hasMatch(slug) && segs.length > 1) {
    slug = segs[segs.length - 2];
  }
  slug = slug
      .replaceAll(RegExp(r'\.html?$'), '')
      .replaceAll(RegExp(r'[-_]xh[0-9A-Za-z]{4,}$'), '')
      .replaceAll(RegExp(r'^video[-.]'), '')
      .replaceAll(RegExp(r'^\d{4,}[-_]'), '');
  final String title = cleanListingTitle(
      slug.replaceAll(RegExp(r'[-_]+'), ' '),
      siteName: siteName);
  if (title.length < 8) return '';
  // Code-only slug ("sone 620", "fc2ppv 1234567") is not a
  // western title fallback.
  if (RegExp(r'^[A-Za-z]{2,}[0-9]*\s?\d+$').hasMatch(title)) return '';
  return title[0].toUpperCase() + title.substring(1);
}

const Set<String> _junkSegments = <String>{
  'search', 'category', 'categories', 'cat', 'cats', 'tag', 'tags',
  'genre',
  'genres', 'page', 'login', 'signup', 'sign-up', 'register',
  'logout', 'account', 'profile', 'settings', 'language', 'lang',
  'country', 'models', 'model', 'pornstars', 'pornstar', 'stars',
  'channels', 'channel', 'studios', 'studio', 'playlists',
  'playlist', 'users', 'user', 'members', 'member',
  'dmca', 'privacy', 'terms', 'about',
  'contact', 'help', 'faq', 'toggle',
};

const Set<String> _langSegments = <String>{
  'en', 'de', 'fr', 'es', 'it', 'pt', 'ru', 'ja', 'zh', 'ko', 'hi',
  'ar', 'tr', 'nl', 'pl', 'cs', 'ro', 'hu', 'sv', 'da', 'no', 'fi',
  'el', 'uk', 'bg', 'hr', 'sr', 'sk', 'sl', 'lt', 'lv', 'et', 'vi',
  'th', 'id', 'ms', 'tl', 'bn', 'ur', 'fa', 'he',
};

/// Nav/language/search/category/ad hrefs are not videos, however
/// pretty their flag/logo thumbnail looks.
bool _isJunkHref(String href, String pageUrl) {
  final Uri? u = Uri.tryParse(href);
  final Uri? page = Uri.tryParse(pageUrl);
  if (u == null || u.host.isEmpty) return true;
  String bare(String h) => h.toLowerCase().replaceFirst('www.', '');
  if (page != null && page.host.isNotEmpty) {
    final String uh = bare(u.host);
    final String ph = bare(page.host);
    // Off-site anchors in a listing are ads/redirects, not videos.
    if (uh != ph && !uh.endsWith('.$ph') && !ph.endsWith('.$uh')) {
      return true;
    }
    // Toggle/fragment/sort links resolve back onto the listing page
    // itself; a video page is never the search/browse page.
    if (u.path == page.path) return true;
  }
  final List<String> segs = u.pathSegments
      .map((String e) => e.toLowerCase())
      .where((String e) => e.isNotEmpty)
      .toList();
  if (segs.isEmpty) return true; // site root / language home
  if (segs.length == 1 && _langSegments.contains(segs[0])) return true;
  if (segs.length >= 2 &&
      _langSegments.contains(segs[0]) &&
      _junkSegments.contains(segs[1])) {
    return true;
  }
  if (segs.any(_junkSegments.contains)) return true;
  // Bare listing roots (/videos/, /watch/, /latest/) with no slug.
  const Set<String> listingRoots = <String>{
    'videos', 'video', 'watch', 'movie', 'movies', 'latest',
    'popular', 'trending', 'top', 'top-rated', 'most-viewed',
    'newest', 'random', 'all', 'home', 'index', 'premium',
    'vip', 'upload', 'download', 'downloads',
  };
  if (segs.length == 1 && listingRoots.contains(segs[0])) return true;
  final String q = u.query.toLowerCase();
  if (q.contains('toggle') || q.contains('language=') ||
      q.contains('lang=')) {
    return true;
  }
  return false;
}

/// FullPorn listing thumbs are medium@2x (744x420, ~19KB live
/// 2026-12-25) for a ~190dp card decoded at cacheWidth 320-360;
/// the same path's medium is 372x210 at ~9KB, still wider than
/// the decode size. Halving every FullPorn thumb's bytes is
/// half the queue time on a grid of them (Part2/61: 8 FullPorn
/// placeholders late). Proven host/path only, nothing guessed.
String _rightSizeThumb(String poster) {
  final Uri? u = Uri.tryParse(poster);
  if (u != null &&
      u.host == 'img.fullporn.to' &&
      u.path.contains('/medium@2x/')) {
    return poster.replaceFirst('/medium@2x/', '/medium/');
  }
  return poster;
}

/// First real thumbnail in an anchor/block: skip flag/logo/avatar
/// imgs (often first in the tag) instead of taking img[0] blindly.
String _posterFromHtml(String inner, String pageUrl) {
  for (final RegExpMatch imgTag
      in RegExp(r'<img\b[^>]*>', caseSensitive: false).allMatches(inner)) {
    final String tag = imgTag.group(0) ?? '';
    String attr(String name) {
      final RegExpMatch? m = RegExp('$name\\s*=\\s*["\']([^"\']+)["\']',
              caseSensitive: false)
          .firstMatch(tag);
      return m?.group(1)?.trim() ?? '';
    }

    final String alt = attr('alt').toLowerCase();
    if (alt.contains('logo') ||
        alt.contains('flag') ||
        _junkTitles.contains(alt)) {
      continue;
    }
    // Tiny declared size = flag/icon/avatar, not a video poster.
    final int w = int.tryParse(attr('width')) ?? 0;
    final int h = int.tryParse(attr('height')) ?? 0;
    if (w > 0 && w <= 100 && h > 0 && h <= 100) continue;
    String cand = attr('data-src');
    if (cand.isEmpty) cand = attr('data-original');
    if (cand.isEmpty) cand = attr('data-lazy-src');
    if (cand.isEmpty) cand = attr('data-webp');
    if (cand.isEmpty) cand = attr('data-thumb');
    if (cand.isEmpty) cand = attr('data-poster');
    if (cand.isEmpty) {
      // xhcdn signed transforms contain commas
      // (s(w:1280,h:720),webp): the srcset comma-split below
      // truncated them into dead URLs and every xHamster card
      // went blank (phone 2026-12-25). The plain src carries
      // the same signed URL whole — take it for that host only.
      final String src = attr('src');
      if (src.contains('xhcdn.com')) cand = src;
    }
    if (cand.isEmpty) {
      final String ss = attr('srcset');
      if (ss.isNotEmpty) cand = ss.split(',').first.trim().split(' ').first;
    }
    if (cand.isEmpty || cand.startsWith('data:')) cand = attr('src');
    if (cand.startsWith('data:')) continue;
    final String poster = _abs(pageUrl, cand);
    if (isRealPosterUrl(poster)) return _rightSizeThumb(poster);
  }
  // No usable <img>: card poster may sit in a <picture><source>
  // (JavMost data-srcset), a data-main-thumb/data-thumb attribute
  // on the card element (GIGA article), a <video poster>, or a
  // background-image. Same junk filter applies to every form.
  for (final RegExp re in <RegExp>[
    RegExp(r'''<source\b[^>]*(?:data-srcset|srcset)=["']([^"']+)["']''',
        caseSensitive: false),
    RegExp(
        r'''(?:data-main-thumb|data-thumb|data-poster|data-preview)=["']([^"']+)["']''',
        caseSensitive: false),
    RegExp(r'''<video\b[^>]*poster=["']([^"']+)["']''',
        caseSensitive: false),
    RegExp(r'''background(?:-image)?\s*:[^;}]*url\(["']?([^"')]+)["']?\)''',
        caseSensitive: false),
  ]) {
    for (final RegExpMatch m in re.allMatches(inner)) {
      String cand = (m.group(1) ?? '').trim();
      // data-thumbs style comma lists / srcset candidate lists:
      // first candidate wins, descriptor dropped.
      cand = cand.split(',').first.trim().split(RegExp(r'\s+')).first;
      if (cand.isEmpty || cand.startsWith('data:')) continue;
      final String poster = _abs(pageUrl, cand);
      if (isRealPosterUrl(poster)) return _rightSizeThumb(poster);
    }
  }
  return '';
}

/// Best real title among anchor text / img alt / title attribute.
/// A heading / title-class element inside the anchor IS the title;
/// the whole anchor text glues views/date/tag meta onto it
/// ("0 0% CODE ...", "1 week ago mosaic ..."), so structured
/// text wins over the longer glued string. Code-only structured
/// text does not win: the real title may sit elsewhere.
String _titleFromHtml(String inner, String anchorTag, String siteName) {
  final RegExp codeOnlyRe =
      RegExp(r'^[A-Z0-9]+-\d[0-9A-Z_-]*$');
  for (final RegExp re in <RegExp>[
    RegExp(
        r'''<([a-z][a-z0-9]*)\b[^>]*(?:class|id)=["'][^"']*(?:title|video-name|movie-name)[^"']*["'][^>]*>(.*?)</\1>''',
        caseSensitive: false,
        dotAll: true),
    RegExp(r'<h[2-4]\b[^>]*>(.*?)</h[2-4]>',
        caseSensitive: false, dotAll: true),
  ]) {
    for (final RegExpMatch m in re.allMatches(inner)) {
      final String clean = cleanListingTitle(
          m.group(m.groupCount) ?? '',
          siteName: siteName);
      if (clean.length >= 8 && !codeOnlyRe.hasMatch(clean)) {
        return clean;
      }
    }
  }
  String best = cleanListingTitle(inner, siteName: siteName);
  if (best.length >= 12) return best;
  final List<String> cands = <String>[];
  for (final RegExpMatch m
      in RegExp(r'''alt=["']([^"']+)["']''', caseSensitive: false)
          .allMatches(inner)) {
    cands.add(m.group(1) ?? '');
  }
  final RegExpMatch? t =
      RegExp(r'''title=["']([^"']+)["']''', caseSensitive: false)
          .firstMatch(anchorTag);
  if (t != null) cands.add(t.group(1) ?? '');
  for (final String c in cands) {
    final String clean = cleanListingTitle(c, siteName: siteName);
    if (clean.length > best.length) best = clean;
  }
  return best;
}


/// Article-block listing parser for the web-series sites (old
/// selectors article.video / article.vp-card / article.thumb-block):
/// one card per <article>, title-page href must stay on the site
/// host with a single-segment slug (old re:), poster/title may sit
/// outside the anchor. Nav/ad/external links never become cards,
/// and a card needs a real title AND a real poster — never a URL
/// subtitle or a blank/logo poster.
List<JavItem> _parseArticleListing(
    String html, AdultSite site, String pageUrl, int limit) {
  final List<JavItem> out = <JavItem>[];
  final Set<String> seen = <String>{};
  final String host =
      (Uri.tryParse(site.base)?.host ?? '').replaceAll('www.', '');
  final RegExp slugRe = RegExp(r'^/[a-z0-9][a-z0-9%-]*/$');
  for (final RegExpMatch block in RegExp(r'<article\b[^>]*>(.*?)</article>',
          caseSensitive: false, dotAll: true)
      .allMatches(html)) {
    if (out.length >= limit) break;
    final String inner = block.group(1) ?? '';
    String href = '';
    for (final RegExpMatch a
        in RegExp(r'''href=["']([^"']+)["']''', caseSensitive: false)
            .allMatches(inner)) {
      final String cand = _abs(pageUrl, a.group(1) ?? '');
      final Uri? u = Uri.tryParse(cand);
      if (u != null &&
          u.host.replaceAll('www.', '') == host &&
          slugRe.hasMatch(u.path) &&
          !_isJunkHref(cand, pageUrl)) {
        href = cand;
        break;
      }
    }
    if (href.isEmpty || !seen.add(href)) continue;
    final String poster = _posterFromHtml(inner, pageUrl);
    String title = '';
    final RegExpMatch? rt = RegExp(r'class="rtitle"[^>]*>([^<]+)<',
            caseSensitive: false)
        .firstMatch(inner);
    if (rt != null) {
      title = cleanListingTitle(rt.group(1) ?? '', siteName: site.name);
    }
    if (title.isEmpty) title = _titleFromHtml(inner, inner, site.name);
    if (title.isEmpty || poster.isEmpty) continue;
    out.add(JavItem(
      code: '',
      site: site.id,
      title: title,
      poster: poster,
      url: href,
      siteName: site.name,
      sources: <JavSource>[JavSource(site.id, href, 0)],
      durationSec: _durationOf(inner),
    ));
  }
  return out;
}

/// Generic listing parser. A card is evidence of a video, not of
/// page chrome: junk href (nav/language/search/category/ad), junk
/// title (Toggle search, a language, a category, a URL) and junk
/// poster (logo/flag/icon/placeholder) are all rejected. Browse /
/// category / studio cards need a real title AND a real poster;
/// exact-code JAV search keeps a poster-less hit (title falls back
/// to the code, never to the URL) so sources are not lost.
/// Thumb-anchor and title-anchor for the same video are merged:
/// taking the first anchor alone gave poster + URL-as-title cards.
/// View count printed on the listing card itself ("1.2K views",
/// "3,456 views"); 0 when the card carries none.
int _viewsOf(String inner) {
  final String text = inner.replaceAll(RegExp(r'<[^>]+>'), ' ');
  final RegExpMatch? m = RegExp(
          r'([0-9][0-9.,]*)\s*([km])?\s*(?:views?|watching)\b',
          caseSensitive: false)
      .firstMatch(text);
  if (m == null) return 0;
  final double n =
      double.tryParse((m.group(1) ?? '').replaceAll(',', '')) ?? 0;
  final String suf = (m.group(2) ?? '').toLowerCase();
  return (n * (suf == 'k' ? 1000 : suf == 'm' ? 1000000 : 1)).round();
}


/// xHamster initials JSON (window.initials={...}; in
/// #initials-script). Browse/search cards and the player sources
/// live ONLY there — the rendered anchors are few and their
/// region poster scrape picked avatar/sprite chrome, so cards
/// showed broken thumbnails and detail resolved no real server
/// (Part2, live 2026-12-25). Null when absent/unparseable; the
/// generic parser/render stays the fallback, never a fake card.
Map<String, dynamic>? _xhamsterInitials(String html) {
  final int at = html.indexOf('window.initials=');
  if (at < 0) return null;
  final int start = html.indexOf('{', at);
  if (start < 0) return null;
  // Brace-match, string-aware: initials is one JSON object and
  // the script tag / trailing JS must not enter the decode.
  int depth = 0;
  bool inStr = false;
  bool esc = false;
  for (int i = start; i < html.length; i++) {
    final String c = html[i];
    if (inStr) {
      if (esc) {
        esc = false;
      } else if (c == r'\') {
        esc = true;
      } else if (c == '"') {
        inStr = false;
      }
      continue;
    }
    if (c == '"') {
      inStr = true;
    } else if (c == '{') {
      depth++;
    } else if (c == '}') {
      depth--;
      if (depth == 0) {
        try {
          final dynamic v = jsonDecode(html.substring(start, i + 1));
          return v is Map<String, dynamic> ? v : null;
        } catch (e) {
          return null;
        }
      }
    }
  }
  return null;
}

/// Every videoThumbProps list in initials (browse layoutPage,
/// search searchResult, related rails), flattened in page order.
List<Map<String, dynamic>> _xhamsterThumbProps(Object? node) {
  final List<Map<String, dynamic>> out = <Map<String, dynamic>>[];
  void walk(Object? n) {
    if (n is Map) {
      final Object? props = n['videoThumbProps'];
      if (props is List) {
        for (final Object? it in props) {
          if (it is Map<String, dynamic>) out.add(it);
        }
      }
      for (final Object? v in n.values) {
        walk(v);
      }
    } else if (n is List) {
      for (final Object? v in n) {
        walk(v);
      }
    }
  }

  walk(node);
  return out;
}

/// xHamster initials duration/views are numbers today, but a
/// string-shaped value ("1234", "1,234") must not throw a cast
/// and kill the whole listing (deep recheck 2026-12-25).
/// Anything unparseable is 0, never a fake count.
int _xhInt(Object? v) {
  if (v is num) return v.toInt();
  if (v is String) {
    final String s = v.trim().replaceAll(',', '');
    return int.tryParse(s) ?? double.tryParse(s)?.toInt() ?? 0;
  }
  return 0;
}

/// xHamster cards from initials: real title, thumbURL poster
/// (526x298 webp, fetch-proven 200), real duration/views.
/// spriteURL/trailerURL/avatar landing logos are never posters.
/// Exact-code search keeps only title-proven code hits, same
/// lane rule as the generic western parser.
List<JavItem> _xhamsterListing(
    String html, AdultSite site, int limit, String exactCode) {
  final Map<String, dynamic>? init = _xhamsterInitials(html);
  if (init == null) return <JavItem>[];
  final List<JavItem> out = <JavItem>[];
  final Set<String> seen = <String>{};
  for (final Map<String, dynamic> it in _xhamsterThumbProps(init)) {
    if (out.length >= limit) break;
    final String url = '${it['pageURL'] ?? ''}'.trim();
    final String rawTitle = '${it['title'] ?? ''}'.trim();
    if (url.isEmpty || rawTitle.isEmpty || !seen.add(url)) continue;
    if (!url.contains('/videos/')) continue;
    // Largest real variant first: browse initials carry
    // imageURL s(w:1280,h:720) beside thumbURL s(w:526,h:298),
    // while search initials can carry only a 16x9-pixel
    // preview (live 2026-12-25: 810-byte webp, detail hero
    // blank). The /a/<hash>/ transform is signed, so the
    // size cannot be rewritten — pick among the given URLs,
    // never invent one. Tiny stays only as last resort.
    final List<String> posters = <String>[
      for (final String k in <String>[
        'imageURL',
        'thumbURL',
        'previewThumbURL'
      ])
        if (isRealPosterUrl('${it[k] ?? ''}'.trim()))
          '${it[k]}'.trim(),
    ]..sort((String a, String b) =>
        _xhPosterWidth(b).compareTo(_xhPosterWidth(a)));
    if (posters.isEmpty) continue;
    // Card poster = the ~526w thumb when given (live: ~34 KB
    // vs ~144 KB for the 1280w imageURL): a grid of 1280w
    // posters queues behind the image concurrency cap and
    // cards sit blank. The largest variant rides as
    // posterAlt for the detail hero. Only-1280 / only-tiny
    // cards keep what they have.
    final String poster = posters.firstWhere(
        (String u) =>
            _xhPosterWidth(u) >= 320 && _xhPosterWidth(u) <= 640,
        orElse: () => posters.first);
    final String code = provenWesternJavCode(rawTitle);
    if (exactCode.isNotEmpty &&
        code.replaceAll('-MR', '') != exactCode.replaceAll('-MR', '')) {
      continue;
    }
    final String title =
        cleanListingTitle(rawTitle, siteName: site.name, code: code);
    if (title.isEmpty) continue;
    final JavItem item = JavItem(
      code: code,
      site: site.id,
      title: title,
      poster: poster,
      url: url,
      siteName: site.name,
      sources: <JavSource>[
        JavSource(site.id, url, 0,
            proven: code.isNotEmpty &&
                hasUncensoredMarker('$rawTitle $url'))
      ],
      durationSec: _xhInt(it['duration']),
      views: _xhInt(it['views']),
    )..javProven = code.isNotEmpty;
    if (posters.first != poster) item.addPosterAlt(posters.first);
    out.add(item);
  }
  return out;
}

/// Signed-transform width in an xhcdn poster URL
/// (s(w:1280,h:720)); 0 when the URL carries no transform.
int _xhPosterWidth(String url) =>
    int.tryParse(
        RegExp(r's\(w:(\d+),').firstMatch(url)?.group(1) ?? '') ??
    0;

/// Real detail poster for an xHamster card whose listing
/// poster is empty or the 16x9-pixel blurred preview.
/// Phone proof 2026-12-25 (hero blank, 2160p verified):
/// the mobile title page answers a ~35 KB shell with no
/// videoEntity/og:image at all, so the old single mobile
/// fetch rescued nothing; the DESKTOP title page carries
/// thumbBig s(w:526,h:298) + thumbURL s(w:1280,h:720)
/// (live: xhfi6ng). Desktop also A/B-serves the shell
/// sometimes, so retry up to 3 fetches, alternating
/// desktop/mobile UA. Largest given URL wins; '' when
/// none is a real size — never a rewritten transform
/// (signed, 403), never the b(2) blurred preview, never
/// a sprite/avatar.
Future<String> xhamsterDetailPoster(String pageUrl) async {
  for (int attempt = 0; attempt < 3; attempt++) {
    final AdultFetchResult r = await adultGet(pageUrl,
        timeoutSec: 8,
        headers: attempt == 1
            ? const <String, String>{}
            : const <String, String>{'User-Agent': _desktopUa});
    if (!r.ok) continue;
    final List<String> cands = <String>[];
    final Map<String, dynamic>? init = _xhamsterInitials(r.body);
    final Object? entity = init?['videoEntity'];
    if (entity is Map) {
      cands.add('${entity['thumbBig'] ?? ''}'.trim());
      cands.add('${entity['thumbURL'] ?? ''}'.trim());
      final Object? thumbs = entity['thumbs'];
      if (thumbs is Map) {
        for (final Object? v in thumbs.values) {
          cands.add('$v'.trim());
        }
      }
    }
    final String? og = RegExp(
            r'''<meta[^>]*property=["']og:image["'][^>]*content=["']([^"']+)["']''',
            caseSensitive: false)
        .firstMatch(r.body)
        ?.group(1);
    if (og != null) cands.add(og.trim());
    final List<String> real = cands
        .where((String u) =>
            isRealPosterUrl(u) &&
            _xhPosterWidth(u) >= 320 &&
            !u.contains('b(2)'))
        .toList()
      ..sort((String a, String b) =>
          _xhPosterWidth(b).compareTo(_xhPosterWidth(a)));
    if (real.isNotEmpty) return real.first;
    // Shell page / blurred-only answer: retry, the next
    // fetch may land the full page (A/B observed live).
  }
  return '';
}

/// xHamster player URL decipher (xplayerSettings.sources):
/// site-alphabet base64 of ciphertext + 4-byte seed tail; the
/// seed picks one of six seeded byte generators XORed onto the
/// URL, last plaintext byte is a check byte and drops. Live-
/// verified 2026-12-25: every h264 rung deciphers to a
/// video-nss-h.xhcdn.com .h264.mp4.m3u8 answering 200.
/// '' when the value is not that form / not a URL — the caller
/// seats nothing rather than a guessed stream. Alphabet/key/
/// order are the site's and may rotate; a rotation yields ''
/// and the hidden-render route stays as fallback.
String _xhamsterDecipher(String value) {
  const String table =
      'mK5kEwoGMevnTQcqLdYz-jt394J6xy_10hSIPAROBW8lCUrZiHVDp2gNufsbX7aF';
  const int key = 1237489019;
  const List<int> order = <int>[4, 5, 1, 0, 2, 3];
  const int mask = 0xffffffff;
  final List<int> data = <int>[];
  for (int i = 0; i < value.length; i += 4) {
    final int len = (value.length - i).clamp(0, 4);
    int n = 0;
    for (int j = 0; j < 4; j++) {
      final int digit =
          j < len ? table.indexOf(value[i + j]) : 0;
      if (digit < 0) return '';
      n = (n << 6) | digit;
    }
    for (int j = 1; j < len; j++) {
      data.add((n >> (8 * (3 - j))) & 0xff);
    }
  }
  if (data.length <= 5) return '';
  final int tail = data.length - 4;
  final int seed = (data[tail] |
          (data[tail + 1] << 8) |
          (data[tail + 2] << 16) |
          (data[tail + 3] << 24)) ^
      key;
  final int algo = order[(((seed * 0xe8980ba3) & mask) >> 16) % 6];
  int state = (seed + key) & mask;
  int nextByte() {
    int s = state;
    int out;
    switch (algo) {
      case 0:
        s = (s + 0x8164d35d) & mask;
        state = s;
        int e = ((s ^ (s >> 15)) * 0x37c82373) & mask;
        e = ((e ^ (e >> 13)) * 0x0a4955d1) & mask;
        out = e ^ (e >> 16);
        break;
      case 1:
        s = (s * 0xc2569a5d + 0x0299b133) & mask;
        state = s;
        out = (s ^ (s >> 17)) >> (((s >> 28) + 8) % 32);
        break;
      case 2:
        s = (s + 0x697d0bb7) & mask;
        state = s;
        final int e = (s ^ ((s << 7) & mask)) & mask;
        out = (((e ^ (e >> 11)) * 0xfb43a483) & mask) >> 19;
        break;
      case 3:
        s = (s + 0xe5939839) & mask;
        state = s;
        int e = ((((s << 11) & mask) | (s >> 21)) ^ s) & mask;
        e = (e + 0x2965c351) & mask;
        out = (((e ^ (e >> 12)) * 0x0228ce65) & mask) >> 21;
        break;
      case 4:
        s = (s * 0xaadad1e9 + 0xec5e86a1) & mask;
        state = s;
        final int y = s ^ (s >> 13);
        final int r = (32 - (s >> 27)) % 32;
        out = r == 0 ? y : (((y << r) & mask) | (y >> (32 - r)));
        break;
      default:
        s = (s + 0xa645b893) & mask;
        state = s;
        int e = (s * 0x6a077c9d) & mask;
        e = ((e ^ (e >> 16)) * 0xd6ea4269) & mask;
        out = (((e ^ (e >> 12)) + (s >> 7)) & mask) >> 8;
    }
    return out & 0xff;
  }

  final List<int> plain = <int>[
    for (int i = 0; i < tail; i++) data[i] ^ nextByte(),
  ];
  plain.removeLast(); // check byte
  try {
    final String url = utf8.decode(plain).trim();
    return url.startsWith('http') ? url : '';
  } catch (e) {
    return '';
  }
}

List<JavItem> parseListing(String html, AdultSite site, String pageUrl,
        {String exactCode = '', int limit = 60}) {
  final int t0 = slowClockUs();
  final List<JavItem> out = _parseListing(html, site, pageUrl,
      exactCode: exactCode, limit: limit);
  noteSlow('parse ${site.id} ${html.length >> 10}KB', t0);
  return out;
}

/// Set only inside a parsing worker: the catalogue is not loaded
/// there, so the known code prefixes travel with the page.
Set<String>? _workerPrefixes;
int _parsing = 0;
final List<Completer<void>> _parseQueue = <Completer<void>>[];

List<JavItem> _parseInWorker(
    (String, AdultSite, String, String, int, Set<String>) m) {
  _workerPrefixes = m.$6;
  return _parseListing(m.$1, m.$2, m.$3, exactCode: m.$4, limit: m.$5);
}

/// [parseListing] off the main thread, so a heavy page never freezes
/// the screen. At most two pages are read at once.
Future<List<JavItem>> parseListingBg(
    String html, AdultSite site, String pageUrl,
    {String exactCode = '', int limit = 60}) async {
  if (_parsing >= 2) {
    final Completer<void> turn = Completer<void>();
    _parseQueue.add(turn);
    await turn.future;
  } else {
    _parsing++;
  }
  try {
    return await compute(_parseInWorker, (
      html,
      site,
      pageUrl,
      exactCode,
      limit,
      JavCatalogue.instance.prefixes,
    ));
  } finally {
    if (_parseQueue.isNotEmpty) {
      _parseQueue.removeAt(0).complete();
    } else {
      _parsing--;
    }
  }
}

List<JavItem> _parseListing(String html, AdultSite site, String pageUrl,
    {required String exactCode, required int limit}) {
  // xHamster initials FIRST, on the RAW page: a full listing page
  // always contains \" inside initials JSON strings, so the ajax
  // unescape below turned them into real quotes, jsonDecode died,
  // and every card fell to the generic parser — whose srcset
  // comma-split then truncated the signed xhcdn poster URL
  // (s(w:1280,h:720),webp) into a dead link. All xHamster cards
  // blank on phone 2026-12-25 (Big Tits) while titles/durations
  // seated fine. Raw initials carry the real poster URLs.
  if (site.id == 'xhamster') {
    final List<JavItem> xh = _xhamsterListing(html, site, limit, exactCode);
    if (xh.isNotEmpty) return xh;
  }
  // Ajax browse payloads (JavHD/JavSeen ?ajax=...) wrap the listing
  // as JSON-escaped HTML: \" and \/ everywhere. Unescape first or
  // no anchor ever matches and the site contributes 0 live cards.
  if (html.contains(r'\"')) {
    html = html
        .replaceAll(r'\"', '"')
        .replaceAll(r"\'", "'")
        .replaceAll(r'\/', '/')
        .replaceAll(r'\r', ' ')
        .replaceAll(r'\n', ' ');
  }
  if (site.tag == 'webseries') {
    return _parseArticleListing(html, site, pageUrl, limit);
  }
  if (site.id == 'xhamster') {
    final List<JavItem> xh = _xhamsterListing(html, site, limit, exactCode);
    if (xh.isNotEmpty) return xh;
    // Shell page (mobile search): fall through to the generic
    // parser / hidden render, never invent cards.
  }
  final Map<String, JavItem> byHref = <String, JavItem>{};
  final List<String> order = <String>[];
  // Code identity is lane-bound: the 12 javSites keep title+href
  // extraction (compact slug codes are real there). Every other
  // site (western/exclusive/hentai) may only claim a code its own
  // title text proves — its URL carries a tube video id/slug,
  // and reading that as a code invented GAXO-542 / RUUA-172 from
  // XNXX video ids. U proof follows the same gate: a western
  // "uncensored/mosaic" marker badges nothing unless the listing
  // is proven JAV by that title code.
  final bool javSite = site.tag == 'jav';
  String codeOf(String inner, String href) => javSite
      ? codeInText('$inner $href')
      : provenWesternJavCode(_stripTags(inner));
  bool uncOf(String inner, String href, String code) =>
      (javSite || code.isNotEmpty) &&
      hasUncensoredMarker('$inner $href');
  final RegExp anchor = RegExp(
      r'''<a\b[^>]*href=["']([^"']+)["'][^>]*>(.*?)</a>''',
      caseSensitive: false,
      dotAll: true);
  final List<RegExpMatch> anchorMatches = anchor.allMatches(html).toList();
  for (int ai = 0; ai < anchorMatches.length; ai++) {
    final RegExpMatch m = anchorMatches[ai];
    final String href = _abs(pageUrl, m.group(1) ?? '');
    if (href.isEmpty || _isJunkHref(href, pageUrl)) continue;
    if (!byHref.containsKey(href) && order.length >= limit * 2) break;
    final String inner = m.group(2) ?? '';
    String poster = _posterFromHtml(inner, pageUrl);
    final String title = _titleFromHtml(inner, m.group(0) ?? '', site.name);
    int duration = _durationOf(inner);
    if (poster.isEmpty || duration == 0) {
      // Poster/duration badge may sit OUTSIDE the anchor, in the
      // card block between this anchor and the next card's anchor
      // (thumb-anchor + sibling meta layout). Bounded region, and
      // only fills blanks: a neighbour's fields are never stolen
      // over this card's own, and the region stops at the next
      // anchor with a different href.
      int to = m.end + 2500;
      if (to > html.length) to = html.length;
      for (int aj = ai + 1; aj < anchorMatches.length; aj++) {
        if (_abs(pageUrl, anchorMatches[aj].group(1) ?? '') != href) {
          if (anchorMatches[aj].start < to) to = anchorMatches[aj].start;
          break;
        }
      }
      if (to > m.end) {
        final String region = html.substring(m.end, to);
        if (poster.isEmpty) poster = _posterFromHtml(region, pageUrl);
        if (duration == 0) duration = _durationOf(region);
      }
    }
    final int views = _viewsOf(inner);
    final JavItem? old = byHref[href];
    if (old == null) {
      order.add(href);
      // Raw inner, not cleaned title: cleaning strips the code
      // prefix, and the mosaic tag is this source's U evidence.
      final String code = codeOf(inner, href);
      byHref[href] = JavItem(
        code: code,
        site: site.id,
        title: title,
        poster: poster,
        url: href,
        siteName: site.name,
        sources: <JavSource>[
          JavSource(site.id, href, 0, proven: uncOf(inner, href, code))
        ],
        durationSec: duration,
        views: views,
      )..javProven = !javSite && code.isNotEmpty;
    } else {
      final String mergedTitle =
          title.length > old.title.length ? title : old.title;
      final String code =
          old.code.isNotEmpty ? old.code : codeOf(inner, href);
      byHref[href] = JavItem(
        code: code,
        site: site.id,
        title: mergedTitle,
        poster: old.poster.isNotEmpty ? old.poster : poster,
        url: href,
        siteName: site.name,
        sources: <JavSource>[
          JavSource(site.id, href, 0,
              proven: (old.sources.isNotEmpty &&
                      old.sources.first.uncensored) ||
                  uncOf(inner, href, code))
        ],
        durationSec: duration > old.durationSec ? duration : old.durationSec,
        views: views > old.views ? views : old.views,
      )..javProven = old.javProven || (!javSite && code.isNotEmpty);
    }
  }
  final List<JavItem> out = <JavItem>[];
  for (final String href in order) {
    final JavItem it = byHref[href]!;
    String title = it.title;
    if (exactCode.isNotEmpty) {
      // Exact means exact: flat.contains() let SONE-620 match
      // SONE-6200 (and any longer code with the wanted prefix).
      final String want = exactCode.replaceAll('-MR', '');
      final String flatWant = want.replaceAll(RegExp(r'[^A-Z0-9]'), '');
      final String upper = '$title $href'.toUpperCase();
      // Leading-zero pad variants are the same code (SSIS-001 on
      // one site, ssis00001 / SSIS-0001 on another): allow extra
      // zeros before the number, never a longer number after it.
      final RegExpMatch? pad =
          RegExp(r'^([A-Z]+)(0*)([0-9]+)$').firstMatch(flatWant);
      final RegExp codeRe = pad == null
          ? RegExp('${flatWant.split('').join(r'[-_ ]?')}(?![0-9])')
          : RegExp('${pad.group(1)!.split('').join(r'[-_ ]?')}'
              '[-_ ]?0*${pad.group(3)}(?![0-9])');
      bool flatHit = false;
      for (final RegExpMatch mm in codeRe.allMatches(upper)) {
        if (mm.start == 0 ||
            !RegExp(r'[A-Z0-9]').hasMatch(upper[mm.start - 1])) {
          flatHit = true;
          break;
        }
      }
      // JavGG/KissJav only (phone 2026-12-26, other videos'
      // sources inside one card): a card whose own extracted
      // code is a different code is another video even when
      // the wanted code appears somewhere in its title/href
      // (fuzzy KVS look-alike / compilation mention). Code-less
      // cards keep the flat exact hit.
      final bool wrongCode = (site.id == 'javgg' ||
              site.id == 'kissjav') &&
          it.code.isNotEmpty &&
          it.code.replaceAll('-MR', '') != want;
      final bool exactHit = !wrongCode &&
          (it.code.replaceAll('-MR', '') == want || flatHit);
      if (!exactHit) continue;
      if (title.isEmpty) title = want;
    } else {
      // Western tubes (xHamster/PissVids/AnalVids/Trexporn) put the
      // title in a sibling block: the thumb anchor carries only
      // duration/views, so title+poster in one anchor gave 0 cards
      // while the page was full. The slug IS the title there; use
      // it (id/viewkey segments dropped), never a URL subtitle.
      if (title.isEmpty && it.poster.isNotEmpty && site.tag == 'adult') {
        title = slugTitleFromUrl(href, siteName: site.name);
      }
      // No fake cards: real title + real poster, or no card.
      if (title.isEmpty || it.poster.isEmpty) continue;
    }
    out.add(JavItem(
      code: it.code,
      site: site.id,
      title: title,
      poster: it.poster,
      url: href,
      siteName: site.name,
      // Live listing: no proof tier; U from title/source markers,
      // JAV lane or title-proven JAV only (western marker alone
      // never badges).
      sources: <JavSource>[
        JavSource(site.id, href, 0,
            proven: (it.sources.isNotEmpty &&
                    it.sources.first.uncensored) ||
                ((javSite || it.code.isNotEmpty) &&
                    hasUncensoredMarker('${it.code} $title $href')))
      ],
      durationSec: it.durationSec,
      views: it.views,
    )..javProven = it.javProven);
  }
  // One poster repeated across many different videos is site chrome
  // (logo/placeholder that slipped the name checks), not thumbnails:
  // drop those cards in browse mode, clear only the poster for an
  // exact-code hit so the source survives.
  final Map<String, int> posterCount = <String, int>{};
  for (final JavItem it in out) {
    if (it.poster.isNotEmpty) {
      posterCount[it.poster] = (posterCount[it.poster] ?? 0) + 1;
    }
  }
  final List<JavItem> cleaned = <JavItem>[];
  for (final JavItem it in out) {
    if (cleaned.length >= limit) break;
    if (it.poster.isNotEmpty && (posterCount[it.poster] ?? 0) > 2) {
      if (exactCode.isEmpty) continue;
      cleaned.add(JavItem(
        code: it.code,
        site: it.site,
        title: it.title,
        poster: '',
        url: it.url,
        siteName: it.siteName,
        sources: it.sources,
        durationSec: it.durationSec,
        views: it.views,
      )..javProven = it.javProven);
    } else {
      cleaned.add(it);
    }
  }
  return cleaned;
}


// ------------------------------------------------------------ live search

class LiveSiteResult {
  LiveSiteResult(this.site, this.items, this.verify, this.usedBackup,
      {this.reachable = false, this.genuineEmpty = false});
  final AdultSite site;
  final List<JavItem> items;
  final bool verify; // blocked -> surface Verify, never silently drop
  final bool usedBackup;
  // Proven reachable: a domain answered non-blocked (items or a
  // plain empty answer). Timeout/unreachable is NOT reachable and
  // NOT verify either — a Verify recheck must not clear a chip on
  // a timeout, nor call a slow site still-blocked (59).
  final bool reachable;
  // SupJav only: the site itself proved this exact code is not
  // carried (real search page, explicit empty state, zero video
  // cards). A reachable-but-unparsed shell is NOT this, and a
  // Verify recheck must never clear on it (phone 2026-12-26:
  // button vanished, SupJav source never arrived).
  final bool genuineEmpty;
}

/// One site: main domain first; backup domains ONLY on fail/blocked/empty.
/// Hard 25 s cap (old spLoad raced each site at 9 s): main (6) +
/// backup (6) + zero-card hidden render (10) must fit, or the
/// render that rescues JavHD/JavSeen search is discarded.
/// Results land progressively per site, so the cap only bounds
/// the slowest site's tail, never first paint.
Future<LiveSiteResult> liveSearchSite(AdultSite site, String query,
    {int page = 1}) {
  // Timeout is NOT a block: a slow site used to surface a Verify
  // chip in every row and the chip never cleared on recheck.
  // Verify only when the site truly answered with a block wall.
  // SupJav/MissAV excepted (phone 2026-12-26, KATU-136-1 Where
  // had no SupJav/MissAV chip at all): both are legit Cloudflare
  // Verify sites, and a 45 s timeout proves neither a result nor
  // a genuine empty, so page 1 surfaces Verify instead of the
  // site silently vanishing. Recheck still clears only on seated
  // items / proven genuine-empty, never on this chip alone.
  return _timedPage(
      '${site.id} search',
      () => _liveSearchSiteInner(site, query, page: page).timeout(
          // SupJav/MissAV only: plain main+mirrors, then the
          // hidden-browser search render below (Verify jar)
          // needs the longer tail; other sites keep 25 s.
          Duration(
              seconds: (site.id == 'supjav' || site.id == 'missav')
                  ? 45
                  // JavGG: main wall 6 + fuzzy backup 6 + hidden
                  // render 14 = 26 s stack; the flat 25 s cap
                  // discarded it whole (verify=false, site
                  // silently vanished, phone STAR-687/FC2).
                  : site.id == 'javgg'
                      ? 35
                      : 25),
          onTimeout: () => LiveSiteResult(
              site,
              <JavItem>[],
              page <= 1 &&
                  (site.id == 'supjav' ||
                      site.id == 'missav' ||
                      site.id == 'javgg'),
              false))).then(
      (LiveSiteResult r) {
    return LiveSiteResult(
        r.site,
        r.items,
        r.verify,
        r.usedBackup,
        reachable: r.reachable,
        genuineEmpty: r.genuineEmpty);
  });
}

/// Eporner official API search. The HTML search page's category
/// chrome (/cat/japanese/, /cat/anal/ tiles titled "Japanese Porn",
/// "Anal Porn") was parsed as video cards, so every Adult hub
/// category row showed the same two Eporner category tiles. The API
/// returns this query's real videos only; HTML stays the fallback.
Future<List<JavItem>> _epornerApiSearch(String query, int page) async {
  final String url = 'https://www.eporner.com/api/v2/video/search/'
      '?query=${Uri.encodeQueryComponent(query)}&per_page=30'
      '&page=$page&thumbsize=big&order=latest&gay=0&lq=0&format=json';
  final AdultFetchResult r = await adultGet(url);
  if (!r.ok) return <JavItem>[];
  try {
    final dynamic data = jsonDecode(r.body);
    if (data is! Map || data['videos'] is! List) return <JavItem>[];
    final List<JavItem> out = <JavItem>[];
    for (final dynamic v in data['videos'] as List<dynamic>) {
      if (v is! Map) continue;
      final String vurl = '${v['url'] ?? ''}'.trim();
      // API titles bypassed the listing cleaner: URL/hashtag/
      // date/username junk reached the card raw (Part6/64).
      final String rawTitle = '${v['title'] ?? ''}';
      String title =
          cleanListingTitle(rawTitle, siteName: 'Eporner');
      if (title.isEmpty) {
        title = slugTitleFromUrl(vurl, siteName: 'Eporner');
      }
      String poster = '';
      final dynamic thumb = v['default_thumb'];
      if (thumb is Map) poster = '${thumb['src'] ?? ''}'.trim();
      if (title.isEmpty || vurl.isEmpty || !isRealPosterUrl(poster)) {
        continue;
      }
      final int dur = (v['length_sec'] as num?)?.toInt() ??
          ((v['length_min'] as num?)?.toInt() ?? 0) * 60;
      // Western API title: only a title-proven JAV code counts,
      // never a compact word+number fragment of the title. Raw
      // title: cleaning strips a leading code from the display.
      final String code = provenWesternJavCode(rawTitle);
      out.add(JavItem(
        code: code,
        site: 'eporner',
        title: title,
        poster: poster,
        url: vurl,
        siteName: 'Eporner',
        sources: <JavSource>[
          JavSource('eporner', vurl, 0,
              proven: code.isNotEmpty &&
                  hasUncensoredMarker('$rawTitle $vurl'))
        ],
        durationSec: dur,
        views: (v['views'] as num?)?.toInt() ?? 0,
      )..javProven = code.isNotEmpty);
    }
    return out;
  } catch (e) {
    if (kDebugMode) debugPrint('eporner api search failed: $e');
    return <JavItem>[];
  }
}

/// Bounded body read: size cap (stop once [limit] bytes are held)
/// AND an overall deadline. Stream.timeout alone is only a gap
/// timer — a server that sends headers then drips or stalls kept
/// the read alive. On deadline this throws TimeoutException, which
/// every caller already treats as its normal "no answer" path.
Future<Uint8List> _readBodyBounded(Stream<List<int>> stream,
    {required int limit, required Duration overall}) {
  final BytesBuilder buf = BytesBuilder(copy: false);
  return (() async {
    await for (final List<int> chunk in stream) {
      buf.add(chunk);
      if (buf.length >= limit) break;
    }
    return buf.takeBytes();
  })()
      .timeout(overall);
}

/// Pornhub only: is this zero-card answer a real wall (Verify)
/// or a genuine empty result? Wall = page 1 only, and either no
/// usable answer at all, or a body with no video cards that
/// shows a block/age wall. A real empty search, or an empty
/// last page (page 2+), is "no result", never a Verify chip.
bool _pornhubIsWall(AdultFetchResult r, int page) {
  if (page > 1) return false;
  if (!r.ok) return true;
  if (r.body.contains('viewkey=')) return false;
  if (r.blocked) return true;
  // Wall pages are small (~19 KB live); a real results page is
  // far larger, so the phrase test only applies to small bodies.
  if (r.body.length > 60000) return false;
  final String low = r.body.toLowerCase();
  return low.contains('service unavailable') ||
      low.contains('access denied') ||
      low.contains('verify your age') ||
      low.contains('age verification') ||
      low.contains('are you 18') ||
      low.contains('you must be 18');
}

/// Pornhub-only search/browse fetch. Phone proof 2026-12-25:
/// every other western site seated search cards, Pornhub never
/// did. Live VM probe same day: the phone UA intermittently
/// answers 403 'Service Unavailable' (19 KB, 0 viewkeys) while
/// the DESKTOP UA answers 200 with ~30 parseable cards every
/// time (search + page 2 + browse). Worse, adultGet's native
/// WebView answer is authoritative — a native 403 returns at
/// once and the Dart client never retries, so one walled
/// native answer silently ended Pornhub for that search.
/// So Pornhub listing fetches go Dart-first with the desktop
/// UA + the site's own age-disclaimer cookie (the app's 18+
/// gate is already open when this runs); only if that yields
/// no video cards does the native route (Verify clearance
/// cookies) get its turn, and the caller's hidden-render /
/// Verify surface stays behind both. No other site changes.
// Seconds left of a Pornhub-only shared budget ending
// deadlineSec after clock started (floor; callers keep a
// parse/return reserve under the outer cap).
int _pornhubLeftSec(Stopwatch clock, int deadlineSec) =>
    (deadlineSec * 1000 - clock.elapsedMilliseconds) ~/ 1000;

// One keep-alive client for every Pornhub Dart leg: each
// _pornhubGet used to build + force-close its own HttpClient,
// so API -> HTML and embed -> ladder each paid a fresh TLS
// handshake on the phone VPN line on top of Pornhub's ~4 s
// per-request server floor (live 2026-12-25: API/embed/HTML
// all 3.7-4.3 s from the VM before any VPN hop).
HttpClient? _pornhubClient;

Future<AdultFetchResult> _pornhubGet(String url,
    {int timeoutSec = 6,
    int nativeReserveSec = -1,
    bool Function(AdultFetchResult)? usableWhen}) async {
  // timeoutSec is the TOTAL budget, Dart leg + native leg
  // together. It used to be the Dart leg alone with a further
  // 5 s native leg stacked on top, so search (API 11+5, then
  // HTML 8+5 = 29 s) overran liveSearchSite's 25 s cap and
  // resolve (embed 10+5, then ladder 8+5 = 28 s) overran
  // raceResolve's 26 s western cap — a slow success was
  // discarded whole by the cap (deep check 2026-12-25).
  // Reserve the tail of the budget for the native leg so a
  // Dart wall/timeout still gets its Verify-jar turn.
  // Callers whose Dart leg is the proven route (API/embed/
  // ladder) pass a small reserve: the old 4 s reserve cut the
  // API Dart leg to 6 s of its 10 s budget, under the ~4 s
  // server floor + VPN + parallel-site contention on the
  // phone, so it timed out, the native phone-UA leg walled,
  // and no card/poster seated (phone bf179cf, VPN on). A fast
  // Dart wall still leaves the native leg its turn below.
  final int nativeReserve = nativeReserveSec >= 0
      ? nativeReserveSec
      : (timeoutSec >= 8 ? 4 : 3);
  final int dartSec =
      timeoutSec - nativeReserve < 2 ? 2 : timeoutSec - nativeReserve;
  final HttpClient client = _pornhubClient ??= HttpClient()
    ..idleTimeout = const Duration(seconds: 30)
    ..userAgent = _desktopUa;
  client.connectionTimeout = Duration(seconds: dartSec);
  final Stopwatch deadline = Stopwatch()..start();
  Duration left() {
    final int ms = dartSec * 1000 - deadline.elapsedMilliseconds;
    return Duration(milliseconds: ms < 1 ? 1 : ms);
  }

  AdultFetchResult dart = AdultFetchResult(0, '', url);
  try {
    Uri current = Uri.parse(url);
    for (int hop = 0; hop <= 5; hop++) {
      if ((current.scheme != 'http' && current.scheme != 'https') ||
          current.host.isEmpty ||
          isLoopbackOrMetadataHost(current.host)) {
        break;
      }
      final HttpClientRequest req =
          await client.getUrl(current).timeout(left());
      req.followRedirects = false;
      req.headers.set(HttpHeaders.acceptHeader,
          'text/html,application/xhtml+xml,application/json,*/*');
      req.headers.set(HttpHeaders.acceptLanguageHeader, 'en-US,en;q=0.9');
      req.headers.set(HttpHeaders.cookieHeader,
          'accessAgeDisclaimerPH=1; platform=pc');
      req.headers.set(
          HttpHeaders.refererHeader, 'https://www.pornhub.com/');
      final HttpClientResponse res =
          await req.close().timeout(left());
      final String? location =
          res.headers.value(HttpHeaders.locationHeader);
      final bool redirect = res.statusCode == 301 ||
          res.statusCode == 302 ||
          res.statusCode == 303 ||
          res.statusCode == 307 ||
          res.statusCode == 308;
      if (redirect && location != null && location.isNotEmpty && hop < 5) {
        try {
          await res.drain<void>().timeout(left());
        } catch (_) {}
        current = current.resolve(location);
        continue;
      }
      final Uint8List bodyBytes = await _readBodyBounded(
          res.timeout(left()),
          limit: 6 * 1024 * 1024 + 1,
          overall: left());
      dart = AdultFetchResult(res.statusCode,
          utf8.decode(bodyBytes, allowMalformed: true),
          current.toString());
      break;
    }
  } catch (_) {
    dart = AdultFetchResult(0, '', url);
  }
  // No force-close: the shared client keeps the TLS session
  // warm for the next Pornhub leg (idleTimeout reaps it).
  // Real listing = video cards in the body. A 200 age wall /
  // region page carries none and must not count as reachable.
  // API/embed/ladder answers carry no listing cards, but a
  // bare non-blocked 200 is NOT proof there either: an age/
  // service wall answers 200 HTML, was counted usable, the
  // native leg never tried, and the caller seated 0 rows
  // (deep check Bug 5). Callers pass a content proof
  // (API JSON / mediaDefinitions / ladder JSON); only a
  // proven answer skips the native leg, so a genuine API
  // "no videos" is still never replaced by a walled native
  // page, and a wall still gets its native/Verify turn.
  bool usable(AdultFetchResult r) => usableWhen != null
      ? usableWhen(r)
      : r.ok && r.body.contains('viewkey=');
  if (usable(dart)) return dart;
  final int nativeMs =
      timeoutSec * 1000 - deadline.elapsedMilliseconds;
  if (nativeMs <= 0) return dart;
  // Hard-bound the native leg at the budget edge too:
  // adultGet's own Dart fallback can overshoot its timeout
  // by up to ~2 s (leftSec clamp), which stacked across
  // legs would eat the caller's reserve.
  final AdultFetchResult native = await adultGet(url,
          timeoutSec: (nativeMs / 1000).ceil().clamp(1, 5))
      .timeout(Duration(milliseconds: nativeMs),
          onTimeout: () => dart);
  if (usable(native)) return native;
  // Neither seated cards: hand back the proven wall if there
  // is one so the caller renders / surfaces Verify honestly.
  if (dart.blocked) return dart;
  // A genuine empty result (no wall) from the Dart leg must not be
  // replaced by a walled native answer: that showed Verify on a
  // real "no result" search.
  if (dart.ok && !_pornhubIsWall(dart, 1)) return dart;
  if (native.blocked) return native;
  return dart.ok ? dart : native;
}

/// Pornhub's own webmasters search API (live 2026-12-25):
/// 30 videos with title/url/default_thumb/duration/views in
/// ~140 KB, where the HTML search page is ~1.37 MB and took
/// 7.3-7.7 s to download from the VM — past _pornhubGet's old
/// 6 s whole-fetch deadline before the phone's VPN line even
/// counted, so the Dart leg aborted, the native leg walled or
/// timed out, and no Pornhub card/poster ever seated (phone
/// 2026-12-25, after 0f4b060). API first, HTML listing stays
/// the fallback behind it. Returns (items, reachable, blocked):
/// a genuine API "No Videos found" is reachable-empty (never
/// a Verify chip); a wall/failure is neither, and the caller
/// falls through to the HTML route exactly as before.
// Content proof for a Pornhub API answer: a videos list, or
// the API's own proven-empty code/message. Any other JSON
// (rate-limit / error code) or a 200 HTML wall is not an
// answer — treating every non-list `videos` as proven empty
// closed the HTML fallback and Verify on a mere error
// (deep check Bug 4).
bool _pornhubApiAnswer(AdultFetchResult r) {
  if (!r.ok || r.blocked) return false;
  try {
    final dynamic data = jsonDecode(r.body);
    if (data is! Map) return false;
    if (data['videos'] is List) return true;
    return '${data['code'] ?? ''}' == '2001' ||
        '${data['message'] ?? ''}'
            .toLowerCase()
            .contains('no videos found');
  } catch (_) {
    return false;
  }
}

Future<(List<JavItem>, bool, bool)> _pornhubApiSearch(
    String query, int page,
    {String exactCode = '',
    int budgetSec = 10,
    String host = 'www.pornhub.com'}) async {
  final bool browse = query.trim().isEmpty;
  final String url = 'https://$host/webmasters/search'
      '?search=${Uri.encodeQueryComponent(query.trim())}'
      '&thumbsize=large_hd&page=$page'
      '${browse ? '&ordering=newest' : ''}';
  // The API wall is intermittent (live 2026-12-25: one 403,
  // then 200s seconds later, same headers/IP): one retry
  // inside the same budget before the heavy HTML leg, only
  // when the first answer was a fast wall/failure and at
  // least 6 s of budget remains for a real second try.
  final Stopwatch apiClock = Stopwatch()..start();
  AdultFetchResult r = await _pornhubGet(url,
      timeoutSec: budgetSec,
      nativeReserveSec: 2,
      usableWhen: _pornhubApiAnswer);
  if (!_pornhubApiAnswer(r)) {
    final int leftSec =
        budgetSec - (apiClock.elapsedMilliseconds ~/ 1000);
    if (leftSec >= 6) {
      final AdultFetchResult retry = await _pornhubGet(url,
          timeoutSec: leftSec,
          nativeReserveSec: 2,
          usableWhen: _pornhubApiAnswer);
      if (_pornhubApiAnswer(retry) || !r.ok) r = retry;
    }
  }
  if (!r.ok) return (<JavItem>[], false, r.blocked);
  try {
    final dynamic data = jsonDecode(r.body);
    if (data is! Map) return (<JavItem>[], false, r.blocked);
    final dynamic videos = data['videos'];
    if (videos is! List) {
      // Only {"code":"2001","message":"No Videos found!"} is
      // proven empty. Any other non-list answer (error code,
      // rate limit) is unreachable, never reachable-empty:
      // the caller falls through to HTML + render + Verify.
      if (_pornhubApiAnswer(r)) return (<JavItem>[], true, false);
      return (<JavItem>[], false, r.blocked || _pornhubIsWall(r, page));
    }
    final List<JavItem> out = <JavItem>[];
    for (final dynamic v in videos) {
      if (v is! Map) continue;
      // Browse = the straight newest list (old /video?o=mr);
      // the API's empty-search newest mixes segments in.
      if (browse && '${v['segment'] ?? ''}' == 'gay') continue;
      final String vurl = '${v['url'] ?? ''}'.trim();
      final String rawTitle = '${v['title'] ?? ''}';
      final String title =
          cleanListingTitle(rawTitle, siteName: 'Pornhub');
      final String poster = '${v['default_thumb'] ?? ''}'.trim();
      if (title.isEmpty ||
          !vurl.contains('viewkey=') ||
          !isRealPosterUrl(poster)) {
        continue;
      }
      final String code = provenWesternJavCode(rawTitle);
      if (exactCode.isNotEmpty &&
          code != exactCode &&
          !rawTitle.toUpperCase().contains(exactCode)) {
        continue;
      }
      final JavItem item = JavItem(
        code: code,
        site: 'pornhub',
        title: title,
        poster: poster,
        url: vurl,
        siteName: 'Pornhub',
        sources: <JavSource>[
          JavSource('pornhub', vurl, 0,
              proven: code.isNotEmpty &&
                  hasUncensoredMarker('$rawTitle $vurl'))
        ],
        durationSec: _durationOf('${v['duration'] ?? ''}'),
        views: int.tryParse('${v['views'] ?? ''}') ?? 0,
      )..javProven = code.isNotEmpty;
      item.addPosterAlt('${v['thumb'] ?? ''}');
      out.add(item);
    }
    // Cards dropped only by the exact-code/segment filter are
    // still proof the site answered: reachable, never Verify.
    return (out, true, false);
  } catch (e) {
    if (kDebugMode) debugPrint('pornhub api search failed: $e');
    return (<JavItem>[], false, r.blocked);
  }
}


/// Pornhub only: listing legs in PARALLEL, first proven cards
/// win. The serial API -> HTML -> render chain still seated
/// nothing on the phone (e2441cb): a slow/walled API leg ate
/// up to 15 s of the shared 23 s budget, leaving HTML a 2 s
/// Dart leg and render ~4 s — every fallback starved behind
/// the leg that was already failing. Now API (www, with a
/// de.pornhub.com hedge at 5 s — live 2026-12-26 both answer
/// the same webmasters JSON), the HTML listing and a delayed
/// hidden render (Verify jar) race inside one 22 s deadline;
/// no leg can starve another. Genuine API empty (no exact
/// code) still returns reachable-empty, never Verify.
Future<(List<JavItem>, bool, bool)> _pornhubListingRace(
    AdultSite site, String query, int page,
    {String exactCode = '', required String htmlUrl}) {
  final Completer<(List<JavItem>, bool, bool)> done =
      Completer<(List<JavItem>, bool, bool)>();
  int pending = 0;
  bool reachable = false;
  bool blocked = false;
  bool apiEmpty = false;
  bool htmlEmpty = false;
  final List<Timer> timers = <Timer>[];
  void finish(List<JavItem> items) {
    if (done.isCompleted) return;
    for (final Timer t in timers) {
      t.cancel();
    }
    done.complete((items, reachable || items.isNotEmpty, blocked));
  }

  void legDone() {
    pending--;
    if (pending <= 0) finish(<JavItem>[]);
  }

  void apiLeg(String host) {
    pending++;
    _pornhubApiSearch(query, page,
            exactCode: exactCode, budgetSec: 18, host: host)
        .then(((List<JavItem>, bool, bool) r) {
      if (r.$1.isNotEmpty) {
        reachable = true;
        finish(r.$1);
        return;
      }
      if (r.$2) reachable = true;
      if (r.$3) blocked = true;
      // Proven empty is authoritative only without an exact
      // code (the code filter can empty a real answer).
      if (r.$2 && exactCode.isEmpty) {
        finish(<JavItem>[]);
        return;
      }
      if (r.$2) {
        apiEmpty = true;
        if (htmlEmpty) { finish(<JavItem>[]); return; }
      }
      legDone();
    }, onError: (Object _) => legDone());
  }

  apiLeg('www.pornhub.com');
  // Hedge: www slow/walled on this VPN exit, de answers the
  // same API (live-proven). Only if nothing seated by 5 s.
  pending++;
  timers.add(Timer(const Duration(seconds: 5), () {
    if (done.isCompleted) {
      legDone();
      return;
    }
    pending--; // hedge slot becomes the de leg itself
    apiLeg('de.pornhub.com');
  }));
  pending++;
  _pornhubGet(htmlUrl, timeoutSec: 18, nativeReserveSec: 3)
      .then((AdultFetchResult r) async {
    if (r.ok && !done.isCompleted) {
      final List<JavItem> items =
          await parseListingBg(r.body, site, r.url, exactCode: exactCode);
      if (items.isNotEmpty) {
        reachable = true;
        finish(items);
        return;
      }
    }
    if (r.blocked || _pornhubIsWall(r, page)) {
      blocked = true;
    } else if (r.ok) {
      reachable = true;
      htmlEmpty = true;
      if (apiEmpty) { finish(<JavItem>[]); return; }
    }
    legDone();
  }, onError: (Object _) => legDone());
  // Hidden render (Verify clearance jar), delayed so a fast
  // API/HTML answer never pays for a WebView; still a full
  // 13 s of its own instead of the serial chain's leftovers.
  pending++;
  timers.add(Timer(const Duration(seconds: 7), () {
    if (done.isCompleted) {
      legDone();
      return;
    }
    nativeHiddenPage(htmlUrl, waitFor: 'video', timeoutSec: 13)
        .then((String? hp) async {
      if (hp != null && hp.isNotEmpty && !done.isCompleted) {
        final List<JavItem> items =
            await parseListingBg(hp, site, htmlUrl, exactCode: exactCode);
        if (items.isNotEmpty) {
          reachable = true;
          blocked = false;
          finish(items);
          return;
        }
      }
      legDone();
    }, onError: (Object _) => legDone());
  }));
  timers.add(Timer(const Duration(seconds: 22), () {
    finish(<JavItem>[]);
  }));
  return done.future;
}


/// SupJav only dedicated search lane (Ruposh: most important
/// source, best effort). Phone 2026-12-26: Verify succeeded and
/// the button vanished, yet SupJav never appeared in Where.
/// Root chain: the plain search can answer 200 with a JS shell
/// whose sidebar/footer anchors parse as generic "cards", so
/// the zero-card render rescue never fired, exact-code items
/// stayed empty, and reachable=true cleared Verify on an
/// unparsed shell. Old app (build-115) parsed SupJav with
/// sel ".posts a" + href re ^/\d+\.html$ only. This lane does
/// the same, always renders when plain seats no exact card
/// (Verify jar), tries the no-dash code variant, and caches a
/// proven result so the Verify recheck and the detail reload
/// that follows it fold the SAME items instead of re-racing
/// the hidden-render queue and losing them.
final Map<String, (int, List<JavItem>, bool)> _supjavCache =
    <String, (int, List<JavItem>, bool)>{};

bool _supjavWall(String body) =>
    body.contains('Just a moment') ||
    body.contains('cf-chl') ||
    body.contains('Verify you are human') ||
    body.contains('Attention Required') ||
    body.contains('challenges.cloudflare.com');

bool _supjavGenuineEmpty(String body) {
  if (_supjavWall(body)) return false;
  final String low = body.toLowerCase();
  final bool emptyText = low.contains('no posts') ||
      low.contains('nothing found') ||
      low.contains('no results') ||
      low.contains('not found');
  if (!emptyText) return false;
  // Explicit empty state AND zero video-card hrefs anywhere.
  return !RegExp('href=["\']/(\\d+)\\.html["\']').hasMatch(body);
}

/// Old ".posts a" + ^/\d+\.html$ cards only: segment each card
/// from its anchor to the next distinct video anchor, so a
/// sibling title/poster block is read with its own card and a
/// neighbour's code can never leak in.
List<JavItem> _supjavCards(String html, AdultSite site,
    {String exactCode = '', int limit = 60}) {
  String body = html;
  if (body.contains(r'\"')) {
    body = body
        .replaceAll(r'\"', '"')
        .replaceAll(r"\'", "'")
        .replaceAll(r'\/', '/')
        .replaceAll(r'\r', ' ')
        .replaceAll(r'\n', ' ');
  }
  final RegExp anchor = RegExp(
      '<a\\b[^>]*href=["\']([^"\']+)["\'][^>]*>(.*?)</a>',
      caseSensitive: false,
      dotAll: true);
  final List<(String, int, int)> hits = <(String, int, int)>[];
  for (final RegExpMatch m in anchor.allMatches(body)) {
    final String href = _abs(site.base, m.group(1) ?? '');
    final Uri? u = Uri.tryParse(href);
    if (u == null || !u.host.endsWith('supjav.com')) continue;
    if (!RegExp(r'^/\d+\.html$').hasMatch(u.path)) continue;
    hits.add((href, m.start, m.end));
  }
  final Map<String, JavItem> byHref = <String, JavItem>{};
  final List<String> order = <String>[];
  for (int i = 0; i < hits.length; i++) {
    final (String href, int start, int _) = hits[i];
    int end = start + 3500;
    for (int j = i + 1; j < hits.length; j++) {
      if (hits[j].$1 != href) {
        if (hits[j].$2 < end) end = hits[j].$2;
        break;
      }
    }
    if (end > body.length) end = body.length;
    final String seg = body.substring(start, end);
    String poster = _posterFromHtml(seg, site.base);
    if (poster.isEmpty) {
      final String? wpsrc = RegExp(
              'data-wpsrc=["\']([^"\']+)["\']',
              caseSensitive: false)
          .firstMatch(seg)
          ?.group(1);
      if (wpsrc != null) poster = _abs(site.base, wpsrc);
    }
    String title = _titleFromHtml(seg, seg, site.name);
    final String code = codeInText(_stripTags(seg));
    final JavItem? old = byHref[href];
    if (old == null) {
      order.add(href);
      byHref[href] = JavItem(
        code: code,
        site: site.id,
        title: title,
        poster: poster,
        url: href,
        siteName: site.name,
        sources: <JavSource>[
          JavSource(site.id, href, 0,
              proven: hasUncensoredMarker(_stripTags(seg)))
        ],
        durationSec: _durationOf(seg),
      );
    } else {
      if (title.length <= old.title.length) title = old.title;
      byHref[href] = JavItem(
        code: old.code.isNotEmpty ? old.code : code,
        site: site.id,
        title: title,
        poster: old.poster.isNotEmpty ? old.poster : poster,
        url: href,
        siteName: site.name,
        sources: <JavSource>[
          JavSource(site.id, href, 0,
              proven: (old.sources.isNotEmpty &&
                      old.sources.first.uncensored) ||
                  hasUncensoredMarker(_stripTags(seg)))
        ],
        durationSec: old.durationSec > 0
            ? old.durationSec
            : _durationOf(seg),
      );
    }
  }
  final List<JavItem> out = <JavItem>[];
  for (final String href in order) {
    if (out.length >= limit) break;
    final JavItem it = byHref[href]!;
    if (exactCode.isNotEmpty) {
      final String want = exactCode.replaceAll('-MR', '');
      final String flatWant = want.replaceAll(RegExp(r'[^A-Z0-9]'), '');
      final RegExpMatch? pad =
          RegExp(r'^([A-Z]+)(0*)([0-9]+)$').firstMatch(flatWant);
      final RegExp codeRe = pad == null
          ? RegExp('${flatWant.split('').join(r'[-_ ]?')}(?![0-9])')
          : RegExp('${pad.group(1)!.split('').join(r'[-_ ]?')}'
              '[-_ ]?0*${pad.group(3)}(?![0-9])');
      final String upper = '${it.code} ${it.title}'.toUpperCase();
      bool hit = it.code.replaceAll('-MR', '') == want;
      if (!hit) {
        for (final RegExpMatch mm in codeRe.allMatches(upper)) {
          if (mm.start == 0 ||
              !RegExp(r'[A-Z0-9]').hasMatch(upper[mm.start - 1])) {
            hit = true;
            break;
          }
        }
      }
      if (!hit) continue;
      out.add(JavItem(
        code: it.code.isEmpty ? want : it.code,
        site: it.site,
        title: it.title.isEmpty ? want : it.title,
        poster: it.poster,
        url: it.url,
        siteName: it.siteName,
        sources: it.sources,
        durationSec: it.durationSec,
      ));
    } else {
      if (it.title.isEmpty || it.poster.isEmpty) continue;
      out.add(it);
    }
  }
  return out;
}

Future<LiveSiteResult> _supjavSearch(
    AdultSite site, String query, int page) async {
  final String code = normalizeCode(query);
  final String key = '$page|${query.trim().toLowerCase()}';
  final (int, List<JavItem>, bool)? cached = _supjavCache[key];
  if (cached != null &&
      cached.$1 > DateTime.now().millisecondsSinceEpoch) {
    return LiveSiteResult(site, cached.$2, false, false,
        reachable: true, genuineEmpty: cached.$3);
  }
  final List<String> urls = <String>[site.searchUrl(query, page: page)];
  if (page <= 1 && code.contains('-')) {
    final String noDash = site.searchUrl(code.replaceAll('-', ''));
    if (noDash != urls.first) urls.add(noDash);
  }
  bool genuine = false;
  List<JavItem> items = <JavItem>[];
  void absorb(String body) {
    if (items.isNotEmpty || body.isEmpty) return;
    items = _supjavCards(body, site, exactCode: code);
    if (items.isEmpty && code.isNotEmpty) {
      // Generic exact parse as union fallback, numeric video
      // hrefs only, so sidebar junk can never seat a source.
      items = parseListing(body, site, site.base, exactCode: code)
          .where((JavItem it) =>
              RegExp(r'^/\d+\.html$')
                  .hasMatch(Uri.tryParse(it.url)?.path ?? ''))
          .toList();
    }
  }

  // Plain dash + no-dash in parallel (native jar first inside
  // adultGet): neither variant starves behind the other.
  final List<AdultFetchResult> plains = await Future.wait(
      urls.map((String u) => adultGet(u, timeoutSec: 7)));
  for (final AdultFetchResult r in plains) {
    if (r.ok && !r.blocked) {
      absorb(r.body);
      if (_supjavGenuineEmpty(r.body)) genuine = true;
    }
    if (items.isNotEmpty) break;
  }
  // No exact card plain: ALWAYS render in the hidden browser
  // (Verify jar), even on a 200 shell — that shell is exactly
  // how SupJav vanished. First render full 15 s, variant 12 s;
  // 7 + 15 + 12 stays inside the 45 s SupJav cap.
  if (items.isEmpty) {
    for (int i = 0; i < urls.length; i++) {
      final String? rendered = await nativeHiddenPage(urls[i],
          waitFor: 'img.supjav.com', timeoutSec: i == 0 ? 15 : 12);
      if (rendered == null || rendered.isEmpty) continue;
      if (_supjavWall(rendered)) continue;
      absorb(rendered);
      if (items.isNotEmpty) break;
      if (_supjavGenuineEmpty(rendered)) genuine = true;
    }
  }
  if (items.isNotEmpty || genuine) {
    _supjavCache[key] = (
      DateTime.now().millisecondsSinceEpoch +
          (items.isNotEmpty ? 600000 : 120000),
      items,
      genuine && items.isEmpty,
    );
    return LiveSiteResult(site, items, false, false,
        reachable: true, genuineEmpty: genuine && items.isEmpty);
  }
  // Nothing proven (wall, 200 shell, null/empty render, or a
  // plain timeout all land here with no exact card and no
  // proven genuine-empty): surface Verify on page 1, never a
  // silent drop and never a reachable-empty false clear. The
  // old wall-evidence-only gate dropped SupJav from Where with
  // no chip at all when no wall text was seen (2026-12-26).
  // Page 2+ empty stays silent: end of results, not a wall.
  return LiveSiteResult(site, <JavItem>[], page <= 1, false);
}

/// MissAV only (phone 2026-12-26: Verify hoy, button jay, kintu
/// MissAV result Where/Source-e nai; majhe ashleo play na).
/// Same root chain as SupJav: a plain 200 JS shell's nav /
/// category / actress anchors parse as generic "cards", so the
/// zero-card render rescue never fired, exact items stayed
/// empty, reachable=true cleared Verify on an unparsed shell,
/// and the detail reload repeated it. Old app (build-115)
/// parsed MissAV with sel ".thumbnail a,a.thumbnail",
/// tt "a.text-secondary", href ^/(dm\d+/)?en/<slug>/?$ only,
/// kept the uncensored twin over the plain one, and fell back
/// to d.surrit.com/<code>/cover-t.jpg posters. This lane does
/// the same, always renders the mirrors when plain seats no
/// exact card (Verify jar), and caches a proven result so the
/// Verify recheck and the detail reload fold the SAME items.
final Map<String, (int, List<JavItem>, bool)> _missavCache =
    <String, (int, List<JavItem>, bool)>{};

bool _missavWall(String body) =>
    body.contains('Just a moment') ||
    body.contains('cf-chl') ||
    body.contains('Verify you are human') ||
    body.contains('Attention Required') ||
    body.contains('challenges.cloudflare.com');

const Set<String> _missavReserved = <String>{
  'search', 'new', 'genres', 'genre', 'actresses', 'actress',
  'makers', 'maker', 'labels', 'label', 'series', 'directors',
  'director', 'uncensored', 'censored', 'popular', 'trending',
  'random', 'login', 'register', 'dmca', 'contact', 'about',
  'terms', 'privacy', 'sitemap', 'rss', 'api', 'cdn-cgi',
};

bool _missavVideoPath(String path) {
  final RegExpMatch? m =
      RegExp(r'^/(?:dm\d+/)?en/([a-z0-9_-]+)/?$', caseSensitive: false)
          .firstMatch(path);
  if (m == null) return false;
  final String slug = (m.group(1) ?? '').toLowerCase();
  return slug.isNotEmpty && !_missavReserved.contains(slug);
}

/// Old ".thumbnail a,a.thumbnail" + tt "a.text-secondary"
/// cards only: a video-shaped href whose segment carries the
/// thumbnail/title chrome (or a surrit poster), segmented to
/// the next distinct video anchor so a neighbour's code/title
/// can never leak in. Nav/category/actress anchors on a shell
/// seat nothing.
List<JavItem> _missavCards(String html, AdultSite site,
    {String exactCode = '', int limit = 60}) {
  String body = html;
  if (body.contains(r'\"')) {
    body = body
        .replaceAll(r'\"', '"')
        .replaceAll(r"\'", "'")
        .replaceAll(r'\/', '/')
        .replaceAll(r'\r', ' ')
        .replaceAll(r'\n', ' ');
  }
  final RegExp anchor = RegExp(
      '<a\\b[^>]*href=["\']([^"\']+)["\'][^>]*>(.*?)</a>',
      caseSensitive: false,
      dotAll: true);
  final List<(String, int, int, String)> hits =
      <(String, int, int, String)>[];
  for (final RegExpMatch m in anchor.allMatches(body)) {
    final String href = _abs(site.base, m.group(1) ?? '');
    final Uri? u = Uri.tryParse(href);
    if (u == null ||
        !RegExp(r'(^|\.)missav\.(ws|ai|live)$').hasMatch(u.host)) {
      continue;
    }
    if (!_missavVideoPath(u.path)) continue;
    hits.add((href, m.start, m.end, m.group(0) ?? ''));
  }
  final Map<String, JavItem> byHref = <String, JavItem>{};
  final List<String> order = <String>[];
  for (int i = 0; i < hits.length; i++) {
    final (String href, int start, int _, String _) = hits[i];
    int end = start + 3500;
    for (int j = i + 1; j < hits.length; j++) {
      if (hits[j].$1 != href) {
        if (hits[j].$2 < end) end = hits[j].$2;
        break;
      }
    }
    if (end > body.length) end = body.length;
    final String seg = body.substring(start, end);
    // Real card chrome only: thumbnail/title class or a
    // surrit poster in this card's own segment. A bare nav
    // anchor to a video-shaped path is shell chrome.
    final String lowSeg = seg.toLowerCase();
    if (!lowSeg.contains('thumbnail') &&
        !lowSeg.contains('text-secondary') &&
        !lowSeg.contains('surrit')) {
      continue;
    }
    String poster = _posterFromHtml(seg, site.base);
    String title = _titleFromHtml(seg, seg, site.name);
    final String code = codeInText('${_stripTags(seg)} $href');
    if (poster.isEmpty && code.isNotEmpty) {
      // Old tbAlts MissAV poster fallback.
      poster =
          'https://d.surrit.com/${code.toLowerCase()}/cover-t.jpg';
    }
    final bool unc = hasUncensoredMarker('${_stripTags(seg)} $href');
    final JavItem? old = byHref[href];
    if (old == null) {
      order.add(href);
      byHref[href] = JavItem(
        code: code,
        site: site.id,
        title: title,
        poster: poster,
        url: href,
        siteName: site.name,
        sources: <JavSource>[JavSource(site.id, href, 0, proven: unc)],
        durationSec: _durationOf(seg),
      );
    } else {
      if (title.length <= old.title.length) title = old.title;
      byHref[href] = JavItem(
        code: old.code.isNotEmpty ? old.code : code,
        site: site.id,
        title: title,
        poster: old.poster.isNotEmpty ? old.poster : poster,
        url: href,
        siteName: site.name,
        sources: <JavSource>[
          JavSource(site.id, href, 0,
              proven: (old.sources.isNotEmpty &&
                      old.sources.first.uncensored) ||
                  unc)
        ],
        durationSec:
            old.durationSec > 0 ? old.durationSec : _durationOf(seg),
      );
    }
  }
  final List<JavItem> out = <JavItem>[];
  for (final String href in order) {
    if (out.length >= limit) break;
    final JavItem it = byHref[href]!;
    if (exactCode.isNotEmpty) {
      final String want = exactCode.replaceAll('-MR', '');
      final String flatWant = want.replaceAll(RegExp(r'[^A-Z0-9]'), '');
      final RegExpMatch? pad =
          RegExp(r'^([A-Z]+)(0*)([0-9]+)$').firstMatch(flatWant);
      final RegExp codeRe = pad == null
          ? RegExp('${flatWant.split('').join(r'[-_ ]?')}(?![0-9])')
          : RegExp('${pad.group(1)!.split('').join(r'[-_ ]?')}'
              '[-_ ]?0*${pad.group(3)}(?![0-9])');
      final String upper = '${it.code} ${it.title} $href'.toUpperCase();
      bool hit = it.code.replaceAll('-MR', '') == want;
      if (!hit) {
        for (final RegExpMatch mm in codeRe.allMatches(upper)) {
          if (mm.start == 0 ||
              !RegExp(r'[A-Z0-9]').hasMatch(upper[mm.start - 1])) {
            hit = true;
            break;
          }
        }
      }
      if (!hit) continue;
      out.add(JavItem(
        code: it.code.isEmpty ? want : it.code,
        site: it.site,
        title: it.title.isEmpty ? want : it.title,
        poster: it.poster,
        url: it.url,
        siteName: it.siteName,
        sources: it.sources,
        durationSec: it.durationSec,
      ));
    } else {
      if (it.title.isEmpty || it.poster.isEmpty) continue;
      out.add(it);
    }
  }
  if (exactCode.isNotEmpty && out.length > 1) {
    // Old jvFilterCards MissAV: one source per code, the
    // uncensored twin wins over the plain one.
    final JavItem keep = out.firstWhere(
        (JavItem it) =>
            it.sources.isNotEmpty && it.sources.first.uncensored,
        orElse: () => out.first);
    return <JavItem>[keep];
  }
  return out;
}

bool _missavGenuineEmpty(String body, AdultSite site) {
  if (_missavWall(body)) return false;
  final String low = body.toLowerCase();
  final bool emptyText = low.contains('no videos') ||
      low.contains('no results') ||
      low.contains('nothing found') ||
      low.contains('not found');
  if (!emptyText) return false;
  return _missavCards(body, site).isEmpty;
}

Future<LiveSiteResult> _missavSearch(
    AdultSite site, String query, int page) async {
  final String code = normalizeCode(query);
  final String key = '$page|${query.trim().toLowerCase()}';
  final (int, List<JavItem>, bool)? cached = _missavCache[key];
  if (cached != null &&
      cached.$1 > DateTime.now().millisecondsSinceEpoch) {
    return LiveSiteResult(site, cached.$2, false, false,
        reachable: true, genuineEmpty: cached.$3);
  }
  // Mirrors in order: ws (the Verify chip's own domain, so
  // its clearance jar is the cleared one), then ai, then live.
  final List<String> urls = <String>[
    site.searchUrl(query, page: page),
    if (page <= 1)
      for (final List<String> b in site.backups)
        if (b.length >= 2) b[0] + fillPath(b[1], query),
  ];
  bool genuine = false;
  bool sawCards = false;
  List<JavItem> items = <JavItem>[];
  void absorb(String body) {
    if (body.isEmpty) return;
    if (_missavCards(body, site, limit: 80).isNotEmpty) {
      sawCards = true;
    }
    if (items.isNotEmpty) return;
    items = _missavCards(body, site, exactCode: code);
    if (items.isEmpty && code.isNotEmpty) {
      // Generic exact parse as union fallback, MissAV
      // video-shaped hrefs only, so shell chrome can never
      // seat a source.
      items = parseListing(body, site, site.base, exactCode: code)
          .where((JavItem it) =>
              _missavVideoPath(Uri.tryParse(it.url)?.path ?? ''))
          .toList();
    }
  }

  // Plain mirrors in parallel (native jar first inside
  // adultGet): a walled mirror answers fast, a cleared one
  // is never starved behind two serial walls.
  final List<AdultFetchResult> plains = await Future.wait(
      urls.map((String u) => adultGet(u, timeoutSec: 7)));
  for (final AdultFetchResult r in plains) {
    if (r.ok && !r.blocked) {
      absorb(r.body);
      if (_missavGenuineEmpty(r.body, site)) genuine = true;
    }
    if (items.isNotEmpty) break;
  }
  // No exact card plain: ALWAYS render the mirrors in the
  // hidden browser (Verify jar), even on a 200 shell — that
  // shell is exactly how MissAV vanished. waitFor the card
  // poster host, never 'video' (a search page may carry no
  // <video> at all, so the render returned the shell early).
  // 7 plain + 13 + 10 + 8 renders stays inside the 45 s cap.
  if (items.isEmpty && !genuine) {
    const List<int> renderSecs = <int>[13, 10, 8];
    for (int i = 0; i < urls.length; i++) {
      final String? rendered = await nativeHiddenPage(urls[i],
          waitFor: 'surrit',
          timeoutSec: i < renderSecs.length ? renderSecs[i] : 9);
      if (rendered == null || rendered.isEmpty) continue;
      if (_missavWall(rendered)) continue;
      absorb(rendered);
      if (items.isNotEmpty) break;
      if (_missavGenuineEmpty(rendered, site)) {
        genuine = true;
        break;
      }
    }
  }
  // A real listing page full of MissAV cards with no exact
  // hit proves the search itself worked: genuine absence,
  // Verify may clear. Zero cards anywhere proves nothing.
  if (items.isEmpty && sawCards) genuine = true;
  if (items.isNotEmpty || genuine) {
    _missavCache[key] = (
      DateTime.now().millisecondsSinceEpoch +
          (items.isNotEmpty ? 600000 : 120000),
      items,
      genuine && items.isEmpty,
    );
    return LiveSiteResult(site, items, false, false,
        reachable: true, genuineEmpty: genuine && items.isEmpty);
  }
  // Nothing proven (wall, 200 shell, null/empty render, or a
  // plain timeout all land here with no exact card, no explicit
  // genuine-empty and no listing cards): surface Verify on
  // page 1, same as SupJav. The old wall-evidence-only gate
  // dropped MissAV from Where with no chip at all when no wall
  // text was seen (phone 2026-12-26). Page 2+ empty stays
  // silent: end of results, not a wall.
  return LiveSiteResult(site, <JavItem>[], page <= 1, false);
}

Future<LiveSiteResult> _liveSearchSiteInner(AdultSite site, String query,
    {int page = 1}) async {
  // MissAV only: whole-search budget clock. Plain main+mirrors
  // plus three hidden renders must finish inside
  // liveSearchSite's 45 s cap, or a third-mirror success is
  // discarded by the cap and Verify never clears (deep check
  // 2026-12-25: 3x6 plain + 3x10 render = 48 s+).
  final Stopwatch missavClock = Stopwatch()..start();
  // Pornhub only: API + HTML + hidden render share one budget
  // ending at 23 s (2 s parse/return reserve under the 25 s
  // cap), so no leg's success is discarded by the cap.
  final Stopwatch pornhubClock = Stopwatch()..start();
  final String code = normalizeCode(query);
  // Page 2+ only where old TB_SITES had a pg pattern; a site without
  // one returns empty (never refetch page 1 as fake page 2).
  if (page > 1 && site.pagePath.isEmpty) {
    return LiveSiteResult(site, <JavItem>[], false, false);
  }
  if (site.id == 'supjav') {
    return _supjavSearch(site, query, page);
  }
  if (site.id == 'missav') {
    return _missavSearch(site, query, page);
  }
  if (site.id == 'eporner') {
    final List<JavItem> api = await _epornerApiSearch(query, page);
    if (api.isNotEmpty) {
      return LiveSiteResult(site, api, false, false, reachable: true);
    }
  }
  if (site.id == 'pornhub') {
    final (List<JavItem> items, bool reach, bool block) =
        await _pornhubListingRace(site, query, page,
            exactCode: code,
            htmlUrl: site.searchUrl(query, page: page));
    return LiveSiteResult(site, items, block && !reach, false,
        reachable: reach);
  }
  // JavHD only: its search page changed (live 2026-12-26) to a
  // skeleton shell — plain HTML carries zero cards plus a hidden
  // "No videos found" div, and the real results are injected by
  // JS from the same URL with &ajax=1, which answers JSON
  // {total, html}. The zero-card hidden render raced that JS
  // fetch (waitFor 'video' matches the shell itself, stable-length
  // poll returns before results inject), so JavHD vanished from
  // every Where/Source on the phone while the site itself was
  // fine. Fetch the ajax JSON directly and parse its html with
  // the same listing parser; total==0 is a genuine absence
  // (reachable, no Verify). Any ajax failure falls through to
  // the old main + backup + render path unchanged.
  if (site.id == 'javhd' && page <= 1) {
    final String ajaxUrl = '${site.searchUrl(query, page: page)}&ajax=1';
    final AdultFetchResult ar = await adultGet(ajaxUrl, timeoutSec: 6);
    if (ar.ok && !ar.blocked) {
      try {
        final dynamic data = jsonDecode(ar.body);
        if (data is Map && data['html'] is String) {
          final int total = (data['total'] as num?)?.toInt() ?? -1;
          final List<JavItem> ai = await parseListingBg(
              data['html'] as String, site, site.searchUrl(query),
              exactCode: code);
          if (ai.isNotEmpty) {
            return LiveSiteResult(site, ai, false, false,
                reachable: true);
          }
          if (total == 0) {
            return LiveSiteResult(site, <JavItem>[], false, false,
                reachable: true);
          }
        }
      } catch (_) {
        // Not JSON (wall/changed shape): old path below decides.
      }
    }
  }
  // 6 s per domain: main + two mirrors (MissAV ws/ai/live) must
  // fit inside liveSearchSite's 25 s cap — at 12 s each the cap
  // fired before the first backup was even tried.
  AdultFetchResult r = site.id == 'pornhub'
      ? await _pornhubGet(site.searchUrl(query, page: page),
          // Leave the render its share of the shared budget:
          // a fast API wall leaves HTML up to 11 s, a slow API
          // failure leaves HTML less, render keeps the rest.
          timeoutSec: (_pornhubLeftSec(pornhubClock, 23) - 4)
              .clamp(4, 12),
          nativeReserveSec: 3)
      : await adultGet(site.searchUrl(query, page: page),
          timeoutSec: 6,
          headers: site.id == 'xhamster'
              ? const <String, String>{'User-Agent': _desktopUa}
              : const <String, String>{});
  // A search that redirected to the site/language home did not
  // search: its homepage cards are not results for this query.
  bool landedHome(String url) {
    final List<String> segs = (Uri.tryParse(url)?.pathSegments ??
            const <String>[])
        .where((String e) => e.isNotEmpty)
        .toList();
    return segs.isEmpty ||
        (segs.length == 1 && _langSegments.contains(segs[0].toLowerCase()));
  }

  List<JavItem> items = r.ok && !landedHome(r.url)
      ? await parseListingBg(r.body, site, r.url, exactCode: code)
      : <JavItem>[];
  bool backup = false;
  // Verify only when NO domain was reachable: main blocked + backup
  // reachable-but-empty used to keep showing Verify forever.
  bool reachable = r.ok && !r.blocked;
  bool blocked = r.blocked;
  // Pornhub only: a 200 age/region wall with zero cards is a
  // wall, not a reachable empty search — without this it
  // neither rendered nor surfaced Verify, it just vanished.
  if (site.id == 'pornhub' && items.isEmpty && _pornhubIsWall(r, page)) {
    reachable = false;
    blocked = true;
  }
  // Backup domains are page-1 only (old FB block: listing/page>1
  // patterns were never verified on the fallback domains).
  if (items.isEmpty && page <= 1) {
    for (final List<String> b in site.backups) {
      if (b.length < 2) continue;
      final String url = b[0] + fillPath(b[1], query);
      // MissAV mirrors: 3 s plain each (main keeps 6 s). A wall
      // answers fast; the saved 6 s is the render budget below.
      // Every other site keeps 6 s.
      final AdultFetchResult br = await adultGet(url,
          timeoutSec: site.id == 'missav' ? 3 : 6);
      if (br.blocked) blocked = true;
      // JAV GIGA only: .com backup catalogue differs from
      // .icu (live HOMA-147: .com embed dead, .icu alive);
      // a reachable-but-empty .com search proves nothing
      // about the .icu title, same discipline as JavGG.
      // JavGG only (phone 2026-12-26, STAR-687: Where had no
      // JavGG row and no Verify chip at all): javgg.net answers
      // a 403 'Checking Browser' wall (live VM same day), and
      // the javgg.com KVS backup search is fuzzy — STAR--687
      // answers 200 with unrelated SPSE-043/BLK-687/JUR-687
      // cards and no exact hit. That reachable-but-empty backup
      // cleared the wall verdict, so no hidden render ran and
      // no Verify surfaced: the site silently vanished. A
      // backup with no exact card proves nothing about the
      // .net title; exact backup cards still seat below and
      // reachable follows from items at return.
      if (br.ok && !br.blocked && site.id != 'javgg' && site.id != 'javgiga')
        reachable = true;
      if (!br.ok) continue;
      final List<JavItem> bi = landedHome(br.url)
          ? <JavItem>[]
          : await parseListingBg(br.body, site, br.url, exactCode: code);
      if (bi.isNotEmpty) {
        items = bi;
        r = br;
        backup = true;
        break;
      }
    }
  }
  // JAV search page that answers 200 with ZERO video cards at
  // all is not "code absent": JavHD/JavSeen search returned
  // "No videos" for every query incl. their own browse codes
  // (live 2026-12-24: START-270/HUNTB-705), so both sites
  // silently vanished from every Where/search. A page WITH
  // cards but no exact hit (KissJav/JavGG unrelated rows) is a
  // genuine absence and stays silent. Zero-card: render the
  // search page in the hidden browser (cookies/JS the plain
  // fetch lacks) and re-parse; still zero = surface Verify,
  // never silently drop an ON JAV site.
  bool zeroCard = false;
  bool javggGenuine = false;
  // JavGG plain-fetch genuine absence (Claude recheck
  // 2026-12-26): after a successful Verify the plain .net
  // search can answer a normal 200 page with no exact card;
  // genuineEmpty was only set inside the hidden-render
  // branch, which never runs when nothing is blocked, so
  // recheck returned false forever and the chip stuck.
  // A real unwalled .net search page (unrelated listing
  // cards or an explicit empty state, no wall markers, not
  // the home page) proves the code is simply absent. A
  // zero-card shell with no empty-state text proves
  // nothing and keeps the render/Verify path below. The
  // fuzzy .com backup never proves this (r is still the
  // main .net answer whenever items is empty).
  if (site.id == 'javgg' &&
      items.isEmpty &&
      page <= 1 &&
      r.ok &&
      !r.blocked &&
      !landedHome(r.url) &&
      !r.body.contains('Just a moment') &&
      !r.body.contains('cf-chl') &&
      !r.body.contains('Verify you are human') &&
      !r.body.contains('Checking Browser') &&
      !r.body.contains('Attention Required') &&
      (r.body.toLowerCase().contains('no videos') ||
          r.body.toLowerCase().contains('no results') ||
          (await parseListingBg(r.body, site, r.url)).isNotEmpty)) {
    javggGenuine = true;
    reachable = true;
    blocked = false;
  }
  // Javtiful only: its search answers 200 with an explicit
  // "No videos found." empty-state for a code it simply does
  // not carry (live 2026-12-25: MBRAA-364/PPV-5028207 empty,
  // SSIS-816/TENN-056 cards; no wall markers). That is a
  // genuine absence, not a block: the zero-card rule below
  // turned it into a Verify Javtiful chip, and Verify could
  // never clear it because the code stays absent. Other JAV
  // sites keep the zero-card rule unchanged (JavHD untouched).
  bool javtifulGenuineEmpty(String body) =>
      site.id == 'javtiful' &&
      body.contains('No videos found') &&
      !body.contains('Just a moment') &&
      !body.contains('cf-chl');
  if (items.isEmpty && javtifulGenuineEmpty(r.body)) {
    reachable = true;
    blocked = false;
  }
  if (items.isEmpty &&
      page <= 1 &&
      site.tag == 'jav' &&
      code.isNotEmpty &&
      r.ok &&
      !r.blocked &&
      !javtifulGenuineEmpty(r.body) &&
      !landedHome(r.url) &&
      (await parseListingBg(r.body, site, r.url)).isEmpty) {
    zeroCard = true;
    final String? rendered = await nativeHiddenPage(
        site.searchUrl(query, page: page),
        waitFor: 'video',
        timeoutSec: 10);
    if (rendered != null && rendered.isNotEmpty) {
      items = await parseListingBg(rendered, site, r.url, exactCode: code);
      if (items.isNotEmpty || javtifulGenuineEmpty(rendered)) {
        zeroCard = false;
        reachable = true;
        blocked = false;
      }
    }
  }
  // Western search had NO hidden-render rescue (browse did):
  // Trexporn plain fetch answers a Cloudflare wall on the phone
  // even after a successful Verify — the clearance lives in the
  // WebView cookie jar/UA, the plain fetch never sees it — so
  // recheck kept proving "Still blocked", the chip never
  // cleared and no Trexporn card/poster ever landed (Part3,
  // phone 2026-12-25; VM plain fetch is 200 with 60 SSR cards,
  // posters c.trexporn.net/ip/*.jpg 200 no-referer). Render the
  // search page in the hidden browser (same jar/UA as Verify)
  // when the plain answer was a proven wall; cards from the
  // render are real reachability and clear Verify. Adult tag
  // only, page 1, proven wall only — a legit empty/slow search
  // never pays a render, JAV lane unchanged.
  if (items.isEmpty &&
      page <= 1 &&
      site.tag == 'adult' &&
      blocked &&
      !reachable) {
    final String? rendered = await nativeHiddenPage(
        site.searchUrl(query, page: page),
        waitFor: 'video',
        // Pornhub render spends only what the shared budget
        // has left; every other western site keeps 12 s.
        timeoutSec: site.id == 'pornhub'
            ? _pornhubLeftSec(pornhubClock, 23).clamp(1, 12)
            : 12);
    if (rendered != null && rendered.isNotEmpty) {
      items = await parseListingBg(rendered, site, site.searchUrl(query),
          exactCode: code);
      if (items.isNotEmpty) {
        reachable = true;
        blocked = false;
      }
    }
  }
  // SupJav/MissAV only: a proven Cloudflare wall on the plain
  // fetch had NO hidden-browser rescue in JAV search (western
  // search and JAV browse both render). The Verify clearance
  // lives in the WebView jar/UA; the plain native fetch can
  // stay walled after a successful Verify, so no card/poster
  // ever seated and the chip never cleared (MBRAA-364, phone
  // 2026-12-25; VM: supjav/missav.ws search+home 403 Just a
  // moment). Render the search page in the hidden browser
  // (same jar as Verify); MissAV mirrors ws -> ai -> live in
  // order, first with exact-code cards wins. Rendered cards
  // are real reachability and clear Verify; still walled
  // renders nothing and Verify surfaces honestly below.
  // Javtiful joins this rescue: a plain-fetch wall on the
  // phone (VPN IP) is not proof the user must Verify — the
  // hidden browser usually reads the search normally, and
  // only a still-walled render surfaces Verify.
  if (items.isEmpty &&
      page <= 1 &&
      (site.id == 'supjav' ||
          site.id == 'missav' ||
          site.id == 'javtiful' ||
          site.id == 'javgg' ||
          site.id == 'javgiga') &&
      blocked &&
      !reachable) {
    // JavGG: render ONLY the .net search (the Verify jar's
    // clearance lives there); rendering the fuzzy .com backup
    // would 'prove' reachability with unrelated cards and
    // clear Verify while the .net title never seats.
    final List<String> urls = <String>[
      site.searchUrl(query, page: page),
      if (site.id != 'javgg' && site.id != 'javgiga')
        for (final List<String> b in site.backups)
          if (b.length >= 2) b[0] + fillPath(b[1], query),
    ];
    for (final String u in urls) {
      // MissAV renders share one budget ending at 42 s from
      // search start (3 s reserve under the 45 s cap for
      // parsing/return): each mirror gets up to 10 s, less
      // only if earlier legs already ate the clock, so a
      // third-mirror success always seats and clears Verify
      // instead of being discarded by the cap. SupJav keeps
      // its plain 10 s render unchanged.
      // JavGG challenge ('JAVGG | Checking Browser') needs
      // the longer tail to clear and inject cards.
      int renderSec = site.id == 'javgg' ? 14 : 10;
      if (site.id == 'missav') {
        renderSec = 42 - missavClock.elapsed.inSeconds;
        if (renderSec > 10) renderSec = 10;
        if (renderSec < 3) break;
      }
      final String? rendered = await nativeHiddenPage(u,
          // JavGG: 'video' is a substring of the wall shell
          // itself, so the render returned the challenge page
          // stable before cards injected; wait for a title
          // href instead (genuine-empty returns lastHtml at
          // timeout and still proves absence below).
          waitFor: site.id == 'javgg' ? '/jav/' : 'video',
          timeoutSec: renderSec);
      if (rendered == null || rendered.isEmpty) continue;
      final List<JavItem> ri =
          await parseListingBg(rendered, site, u, exactCode: code);
      if (ri.isNotEmpty) {
        items = ri;
        reachable = true;
        blocked = false;
        zeroCard = false;
        break;
      }
      // Exact code absent is not still-blocked: a rendered
      // real site page (no challenge markers, site search /
      // empty-state / any listing cards) proves Verify took,
      // so the button clears even when this title is not on
      // the site. A challenge render proves nothing.
      final bool renderedWall = rendered.contains('Just a moment') ||
          rendered.contains('cf-chl') ||
          rendered.contains('Verify you are human') ||
          rendered.contains('Checking Browser') ||
          rendered.contains('Attention Required');
      if (!renderedWall &&
          (javtifulGenuineEmpty(rendered) ||
              rendered.toLowerCase().contains('no videos') ||
              rendered.toLowerCase().contains('no results') ||
              (await parseListingBg(rendered, site, u)).isNotEmpty)) {
        reachable = true;
        blocked = false;
        zeroCard = false;
        // JavGG: a rendered real .net search page with no
        // exact card is proven genuine absence — recheck may
        // clear on it, never on the fuzzy .com backup.
        if (site.id == 'javgg') javggGenuine = true;
        break;
      }
    }
  }
  // Verify ONLY on a proven block wall (403/503/challenge body on
  // main or a backup, nothing reachable, no items), or the
  // zero-card JAV search above. Slow, timed out or unreachable
  // sites are not "blocked" — chipping them put Verify
  // HQPorner/Trexporn in every category row forever, and a
  // successful Verify could never clear a timeout chip.
  // HQPorner only: removed videos never seat as cards
  // (search/studio/category all ride this path).
  if (site.id == 'hqporner') items = await _hqFilterDead(items);
  return LiveSiteResult(
      site,
      items,
      // JavMost/Porntrex only (phone 2026-12-26): neither
      // site ever asks Verify; a wall/zero-card answer
      // painted a fake Verify button (Porntrex search showed
      // Checking Porntrex beside other sites' cards).
      site.id != 'javmost' &&
          site.id != 'porntrex' &&
          items.isEmpty &&
          ((!reachable && blocked) || zeroCard),
      backup,
      reachable: reachable || items.isNotEmpty,
      genuineEmpty: javggGenuine);
}

/// Enabled JAV sites in priority waves, never all 12 at once:
/// SupJav, MissAV, JavHD and JavGuru start first (the necessary
/// live sources Ruposh named), the rest follow in site order
/// through the same 4 lanes browse/category already use. All 12
/// parallel saturated the VPN pipe + hidden-render cap, most
/// legs timed out with nothing, and Where showed catalogue
/// links only (phone 2026-12-26). onSite fires as each site
/// lands so Where/Source grows progressively; return order
/// stays priority-then-site order. Scheduling only — every
/// site's own search path (JavHD included) is untouched.
Future<List<LiveSiteResult>> liveSearchJav(String query,
    {Set<String>? enabled,
    int page = 1,
    void Function(LiveSiteResult)? onSite}) async {
  const List<String> priority = <String>[
    'supjav',
    'missav',
    'javhd',
    'javguru',
  ];
  final List<AdultSite> enabledSites = javSites
      .where((AdultSite s) => enabled == null || enabled.contains(s.id))
      .toList();
  final List<AdultSite> sites = <AdultSite>[
    for (final String id in priority)
      ...enabledSites.where((AdultSite s) => s.id == id),
    ...enabledSites.where((AdultSite s) => !priority.contains(s.id)),
  ];
  final List<LiveSiteResult?> out =
      List<LiveSiteResult?>.filled(sites.length, null);
  int next = 0;
  Future<void> worker() async {
    while (next < sites.length) {
      final int k = next++;
      final LiveSiteResult r =
          await liveSearchSite(sites[k], query, page: page);
      out[k] = r;
      if (onSite != null) onSite(r);
    }
  }

  await Future.wait(<Future<void>>[
    for (int w = 0; w < 4 && w < sites.length; w++) worker()
  ]);
  return out.cast<LiveSiteResult>();
}

const Map<String, String> _jvtSupjav = <String, String>{
  "30％off": "30%ef%bc%85off",
  "3p&4p": "3p4p",
  "4hr+": "4hr",
  "4k": "4k",
  "50％offキャンペーン第16弾": "50%ef%bc%85off%e3%82%ad%e3%83%a3%e3%83%b3%e3%83%9a%e3%83%bc%e3%83%b3%e7%ac%ac16%e5%bc%be",
  "69": "69",
  "acme&orgasm": "acmeorgasm",
  "action": "action",
  "adopted daughter": "adopted-daughter",
  "affair": "affair",
  "ai-generated works": "ai-generated-works",
  "amateur": "amateur",
  "anal": "anal",
  "anal sex (ts)": "anal-sex-ts",
  "anchorwoman": "anchorwoman",
  "anime characters": "anime-characters",
  "athlete": "athlete",
  "aunt": "aunt",
  "av actress": "av-actress",
  "av open 2014 heavyweight": "av-open-2014-heavyweight",
  "av open 2014 middleweight": "av-open-2014-middleweight",
  "av open 2014 super heavyweight": "av-open-2014-super-heavyweight",
  "av open 2015 actress dept.": "av-open-2015-actress-dept",
  "av open 2015 amateur dept.": "av-open-2015-amateur-dept",
  "av open 2015 maiden dept.": "av-open-2015-maiden-dept",
  "av open 2015 mania / fetish dept.": "av-open-2015-mania-fetish-dept",
  "av open 2015 milf dept.": "av-open-2015-milf-dept",
  "av open 2015 planning dept.": "av-open-2015-planning-dept",
  "av open 2015 sm / hard dept.": "av-open-2015-sm-hard-dept",
  "av open 2016 amateur dept.": "av-open-2016-amateur-dept",
  "av open 2016 drama/documentary dept.": "av-open-2016-drama-documentary-dept",
  "av open 2016 hardcore dept.": "av-open-2016-hardcore-dept",
  "av open 2016 maiden dept.": "av-open-2016-maiden-dept",
  "av open 2016 mania/fetish dept.": "av-open-2016-mania-fetish-dept",
  "av open 2016 milf/housewife dept.": "av-open-2016-milf-housewife-dept",
  "av open 2016 planning dept.": "av-open-2016-planning-dept",
  "av open 2016 variety dept.": "av-open-2016-variety-dept",
  "av open 2018 actress dept": "av-open-2018-actress-dept",
  "av open 2018 amateur dept": "av-open-2018-amateur-dept",
  "av open 2018 hard dept": "av-open-2018-hard-dept",
  "av open 2018 housewife/milf dept": "av-open-2018-housewife-milf-dept",
  "av open 2018 maiden dept": "av-open-2018-maiden-dept",
  "av open 2018 mania/fetish dept": "av-open-2018-mania-fetish-dept",
  "av open 2018 planning dept": "av-open-2018-planning-dept",
  "avopen 2017 actress dept": "avopen-2017-actress-dept",
  "avopen 2017 amatuer dept": "avopen-2017-amatuer-dept",
  "avopen 2017 documentary dept": "avopen-2017-documentary-dept",
  "avopen 2017 drama dept": "avopen-2017-drama-dept",
  "avopen 2017 fetish dept": "avopen-2017-fetish-dept",
  "avopen 2017 girl dept": "avopen-2017-girl-dept",
  "avopen 2017 hardcore dept": "avopen-2017-hardcore-dept",
  "avopen 2017 maniac dept": "avopen-2017-maniac-dept",
  "avopen 2017 mature dept": "avopen-2017-mature-dept",
  "avopen 2017 planning dept": "avopen-2017-planning-dept",
  "back": "back",
  "bareback": "bareback",
  "bath": "bath",
  "bbw": "bbw",
  "beautiful girl": "beautiful-girl",
  "beauty shop": "beauty-shop",
  "best&omnibus": "bestomnibus",
  "big tits": "big-tits",
  "bitch": "bitch",
  "black actor": "black-actor",
  "blazer": "blazer",
  "bloomers": "bloomers",
  "blowjob": "blowjob",
  "body conscious": "body-conscious",
  "bondage": "bondage",
  "booth girl": "booth-girl",
  "breast milk": "breast-milk",
  "breast peeker": "breast-peeker",
  "breasts": "breasts",
  "bride": "bride",
  "bride&young wife": "brideyoung-wife",
  "bukkake": "bukkake",
  "bunny girl": "bunny-girl",
  "bus guide": "bus-guide",
  "business attire": "business-attire",
  "busty fetish": "busty-fetish",
  "butt": "butt",
  "candle": "candle",
  "car sex": "car-sex",
  "catgirl": "catgirl",
  "cervix": "cervix",
  "cheerleader": "cheerleader",
  "cheongsam": "cheongsam",
  "close up": "close-up",
  "club activities&manager": "club-activities-manager",
  "companion": "companion",
  "conceived": "conceived",
  "confinement": "confinement",
  "cosplay": "cosplay",
  "cosplay costumes": "cosplay-costumes",
  "couple": "couple",
  "cowgirl": "cowgirl",
  "creampie": "creampie",
  "cross dressing": "cross-dressing",
  "cuckold": "cuckold",
  "cumshot": "cumshot",
  "cunnilingus": "cunnilingus",
  "dance": "dance",
  "date": "date",
  "daughter": "daughter",
  "debut": "debut",
  "debut production": "debut-production",
  "deep throating": "deep-throating",
  "delusion": "delusion",
  "digital mosaic": "digital-mosaic",
  "dildo": "dildo",
  "dirty words": "dirty-words",
  "documentary": "documentary",
  "doll": "doll",
  "drama": "drama",
  "egg vibrator": "egg-vibrator",
  "elder male": "elder-male",
  "electric massager": "electric-massager",
  "entertainer": "entertainer",
  "erotic wear": "erotic-wear",
  "evil": "evil",
  "experience confession": "experience-confession",
  "exposure": "exposure",
  "facesitting": "facesitting",
  "facials": "facials",
  "fan appreciation": "fan-appreciation",
  "fantasy": "fantasy",
  "fc2ppv": "fc2ppv",
  "female boss": "female-boss",
  "female college student": "female-college-student",
  "female doctor": "female-doctor",
  "female investigator": "female-investigator",
  "female ninja": "female-ninja",
  "female teacher": "female-teacher",
  "female warrior": "female-warrior",
  "fetish": "fetish",
  "fighters": "fighters",
  "fighting action": "fighting-action",
  "finger fuck": "finger-fuck",
  "fisting": "fisting",
  "flexible": "flexible",
  "footjob": "footjob",
  "for women": "for-women",
  "foreign objects": "foreign-objects",
  "futanari": "futanari",
  "g cup": "g-cup",
  "gal": "gal",
  "gangbang": "gangbang",
  "girl": "girl",
  "glasses": "glasses",
  "granny": "granny",
  "handjob": "handjob",
  "historical play": "historical-play",
  "horror": "horror",
  "hospital&clinic": "hospital-clinic",
  "hot spring": "hot-spring",
  "hotel": "hotel",
  "how to": "how-to",
  "huge butt": "huge-butt",
  "huge cock": "huge-cock",
  "humiliation": "humiliation",
  "idol": "idol",
  "image video": "image-video",
  "impromptu sex": "impromptu-sex",
  "instructor": "instructor",
  "insult": "insult",
  "interview": "interview",
  "javplayer decensored": "javplayer-decensored",
  "jet映像他30％off": "jet%e6%98%a0%e5%83%8f%e4%bb%9630%ef%bc%85off",
  "kimono&mourning": "kimonomourning",
  "kiss": "kiss",
  "knee socks": "knee-socks",
  "landlady&hostess": "landladyhostess",
  "leg fetish": "leg-fetish",
  "leotard": "leotard",
  "lesbian": "lesbian",
  "lesbian kiss": "lesbian-kiss",
  "lingerie": "lingerie",
  "long boots": "long-boots",
  "look-alike": "look-alike",
  "loose socks": "loose-socks",
  "lotion": "lotion",
  "love": "love",
  "maid": "maid",
  "male squirting": "male-squirting",
  "married woman": "married-woman",
  "masked": "masked",
  "massage": "massage",
  "masturbation": "masturbation",
  "masturbation support": "masturbation-support",
  "mature woman": "mature-woman",
  "mini": "mini",
  "mini skirt": "mini-skirt",
  "miss": "miss",
  "mistress": "mistress",
  "model": "model",
  "molester": "molester",
  "mother": "mother",
  "multiple story": "multiple-story",
  "muscle": "muscle",
  "naked apron": "naked-apron",
  "nampa": "nampa",
  "nasty&hardcore": "nastyhardcore",
  "nice ass": "nice-ass",
  "no bra": "no-bra",
  "no undies": "no-undies",
  "nose hook": "nose-hook",
  "nude": "nude",
  "nurse": "nurse",
  "ol": "ol",
  "older sister": "older-sister",
  "original collaboration": "original-collaboration",
  "otaku": "otaku",
  "other asian": "other-asian",
  "other fetish": "other-fetish",
  "outdoors": "outdoors",
  "oversea import": "oversea-import",
  "pantyhose": "pantyhose",
  "planning": "planning",
  "pov": "pov",
  "prank": "prank",
  "pregnant woman": "pregnant-woman",
  "premature ejaculation": "premature-ejaculation",
  "promiscuity": "promiscuity",
  "prostitutes": "prostitutes",
  "race queen": "race-queen",
  "receptionist": "receptionist",
  "reserved role": "reserved-role",
  "restraint": "restraint",
  "restraints": "restraints",
  "reversed role": "reversed-role",
  "riding facesitting": "riding-facesitting",
  "risky mosaic": "risky-mosaic",
  "rolling back eyes&fainting": "rolling-back-eyesfainting",
  "sailor suit": "sailor-suit",
  "school girls": "school-girls",
  "school stuff": "school-stuff",
  "school swimsuit": "school-swimsuit",
  "school uniform": "school-uniform",
  "secretary": "secretary",
  "sex conversion&feminized": "sex-conversionfeminized",
  "sexy": "sexy",
  "sexy legs": "sexy-legs",
  "sf": "sf",
  "shaved": "shaved",
  "sister": "sister",
  "slave": "slave",
  "slender": "slender",
  "slut": "slut",
  "sm": "sm",
  "soapland": "soapland",
  "solowork": "solowork",
  "special effects": "special-effects",
  "sport": "sport",
  "squirting": "squirting",
  "stepmother": "stepmother",
  "stewardess": "stewardess",
  "subjectivity": "subjectivity",
  "submissive men": "submissive-men",
  "submissive woman": "submissive-woman",
  "subordinates&colleagues": "subordinatescolleagues",
  "sun tan": "sun-tan",
  "sweat": "sweat",
  "swimsuit": "swimsuit",
  "swingers": "swingers",
  "taiwan model": "taiwan-model",
  "tall": "tall",
  "tentacle": "tentacle",
  "tickling": "tickling",
  "time stop": "time-stop",
  "tits": "tits",
  "titty fuck": "titty-fuck",
  "toy": "toy",
  "training": "training",
  "transformed heroine": "transformed-heroine",
  "transsexual": "transsexual",
  "travel": "travel",
  "tsundere": "tsundere",
  "tutor": "tutor",
  "ultra-huge tits": "ultra-huge-tits",
  "underwear": "underwear",
  "uniform": "uniform",
  "user submission": "user-submission",
  "various professions": "various-professions",
  "vibe": "vibe",
  "virgin": "virgin",
  "virgin man": "virgin-man",
  "voyeur": "voyeur",
  "waitress": "waitress",
  "white actress": "white-actress",
  "widow": "widow",
  "yoga": "yoga",
  "yukata": "yukata",
  "ハーレム": "%e3%83%8f%e3%83%bc%e3%83%ac%e3%83%a0",
  "ミクロ": "%e3%83%9f%e3%82%af%e3%83%ad",
};

const Map<String, String> _jvtJavgg = <String, String>{
  "*****-kei": "kei",
  "クンニ": "%e3%82%af%e3%83%b3%e3%83%8b",
  "スレンダー": "%e3%82%b9%e3%83%ac%e3%83%b3%e3%83%80%e3%83%bc",
  "パイズリ": "%e3%83%91%e3%82%a4%e3%82%ba%e3%83%aa",
  "パイパン": "%e3%83%91%e3%82%a4%e3%83%91%e3%83%b3",
  "ハイビジョン": "%e3%83%8f%e3%82%a4%e3%83%93%e3%82%b8%e3%83%a7%e3%83%b3",
  "フェラ": "%e3%83%95%e3%82%a7%e3%83%a9",
  "中出し": "%e4%b8%ad%e5%87%ba%e3%81%97",
  "偷窥": "%e5%81%b7%e7%aa%a5",
  "口内発射": "%e5%8f%a3%e5%86%85%e7%99%ba%e5%b0%84",
  "巨乳": "%e5%b7%a8%e4%b9%b3",
  "手コキ": "%e6%89%8b%e3%82%b3%e3%82%ad",
  "獵豔": "%e7%8d%b5%e8%b1%94",
  "生ハメ・生姦": "%e7%94%9f%e3%83%8f%e3%83%a1%e3%83%bb%e7%94%9f%e5%a7%a6",
  "痴女": "%e7%97%b4%e5%a5%b3",
  "纺录片": "%e7%ba%ba%e5%bd%95%e7%89%87",
  "美乳": "%e7%be%8e%e4%b9%b3",
  "美尻": "%e7%be%8e%e5%b0%bb",
  "美脚": "%e7%be%8e%e8%84%9a",
  "야동": "%ec%95%bc%eb%8f%99",
  "0930": "0930",
  "10's": "10s",
  "1080p": "1080p",
  "10mu": "10mu",
  "18 years old": "18-years-old",
  "18-year-old": "18-year-old",
  "19 years old": "19-years-old",
  "1pon": "1pon",
  "2 ejaculations": "2-ejaculations",
  "20 years old": "20-years-old",
  "20-year-old": "20-year-old",
  "3p": "3p",
  "3p / 4p": "3p-4p",
  "3p・4p": "3p%e3%83%bb4p",
  "4 hours or more": "4-hours-or-more",
  "40% off sale for delusional people": "40-off-sale-for-delusional-people",
  "4hr+": "4hr",
  "4k": "4k",
  "4p": "4p",
  "5p": "5p",
  "60fps": "60fps",
  "69": "69",
  "69 style": "69-style",
  "8kvr": "8kvr",
  "a companion": "a-companion",
  "a drama": "a-drama",
  "a great variety of occupations": "a-great-variety-of-occupations",
  "a little charming": "a-little-charming",
  "a pair of sashes": "a-pair-of-sashes",
  "a photo": "a-photo",
  "a rare mosquito": "a-rare-mosquito",
  "a salmon": "a-salmon",
  "a single work": "a-single-work",
  "a***e": "ae",
  "abroad": "abroad",
  "absolute": "absolute",
  "absolutely fantasia": "absolutely-fantasia",
  "absolutely fantasy": "absolutely-fantasy",
  "abundance": "abundance",
  "abuse": "abuse",
  "academy uniform": "academy-uniform",
  "acme": "acme",
  "acme · orgasm": "acme-%c2%b7-orgasm",
  "acme orgasm": "acme-orgasm",
  "action": "action",
  "action & fighting": "action-fighting",
  "actress": "actress",
  "actress best": "actress-best",
  "actress best / omnibus": "actress-best-omnibus",
  "actress best compilation": "actress-best-compilation",
  "actress massage bar": "actress-massage-bar",
  "actress massage stick": "actress-massage-stick",
  "actress masturbation stick": "actress-masturbation-stick",
  "actress vibrator": "actress-vibrator",
  "adopted daughter": "adopted-daughter",
  "adult": "adult",
  "adult summer campaign": "adult-summer-campaign",
  "adultery": "adultery",
  "aerial lady": "aerial-lady",
  "aesthetic massage": "aesthetic-massage",
  "affair": "affair",
  "age fifty": "age-fifty",
  "ahegao": "ahegao",
  "ai-generated works": "ai-generated-works",
  "akuma drama": "akuma-drama",
  "ali pagoda": "ali-pagoda",
  "alien": "alien",
  "amateur": "amateur",
  "amateur porn": "amateur-porn",
  "amount of work": "amount-of-work",
  "anal": "anal",
  "anal creampie": "anal-creampie",
  "anal cumshot": "anal-cumshot",
  "anal fetish": "anal-fetish",
  "anal intercourse": "anal-intercourse",
  "anal licking": "anal-licking",
  "anal penetration atm": "anal-penetration-atm",
  "anal play": "anal-play",
  "anal sex": "anal-sex",
  "anal sex (cross-dressing man)": "anal-sex-cross-dressing-man",
  "anchorwoman": "anchorwoman",
  "anime character": "anime-character",
  "anime characters": "anime-characters",
  "anime cosplay": "anime-cosplay",
  "appearance": "appearance",
  "approaching a woman": "approaching-a-woman",
  "approaching women": "approaching-women",
  "ashley": "ashley",
  "asian actress": "asian-actress",
  "asmr": "asmr",
  "ass": "ass",
  "ass fetish": "ass-fetish",
  "ass lover": "ass-lover",
  "assembly": "assembly",
  "athlete": "athlete",
  "attractive mature lady": "attractive-mature-lady",
  "aunt": "aunt",
  "auntie": "auntie",
  "av actress": "av-actress",
  "av idol": "av-idol",
  "av loves campaign": "av-loves-campaign",
  "av open 2014 heavyweight": "av-open-2014-heavyweight",
  "av open 2014 middleweight": "av-open-2014-middleweight",
  "av女優": "av%e5%a5%b3%e5%84%aa",
  "baby face": "baby-face",
  "back": "back",
  "back option": "back-option",
  "bald": "bald",
  "bareback": "bareback",
  "bath": "bath",
  "batter spear": "batter-spear",
  "bbw": "bbw",
  "bdsm": "bdsm",
  "bearish trader": "bearish-trader",
  "beautiful (well-shaped) breasts": "beautiful-well-shaped-breasts",
  "beautiful big breasts": "beautiful-big-breasts",
  "beautiful breasts": "beautiful-breasts",
  "beautiful butt": "beautiful-butt",
  "beautiful buttocks": "beautiful-buttocks",
  "beautiful feet": "beautiful-feet",
  "beautiful girl": "beautiful-girl",
  "beautiful girl movie": "beautiful-girl-movie",
  "beautiful legs": "beautiful-legs",
  "beautiful mature woman": "beautiful-mature-woman",
  "beautiful pussy": "beautiful-pussy",
  "beautiful skin": "beautiful-skin",
  "beautiful tits": "beautiful-tits",
  "beautiful woman": "beautiful-woman",
  "beauty": "beauty",
  "beauty and massage": "beauty-and-massage",
  "beauty big tits": "beauty-big-tits",
  "beauty salon": "beauty-salon",
  "beauty salons and massages": "beauty-salons-and-massages",
  "beauty shop": "beauty-shop",
  "beauty treatment": "beauty-treatment",
  "beauty venus campaign": "beauty-venus-campaign",
  "being cuckolded": "being-cuckolded",
  "best": "best",
  "best / omnibus": "best-omnibus",
  "best of / compilation": "best-of-compilation",
  "best of actresses - compilation": "best-of-actresses-compilation",
  "best/compilation": "best-compilation",
  "big ass": "big-ass",
  "big asses": "big-asses",
  "big breast fetish": "big-breast-fetish",
  "big breasts": "big-breasts",
  "big butt": "big-butt",
  "big chestnut": "big-chestnut",
  "big cock": "big-cock",
  "big cock / big cock": "big-cock-big-cock",
  "big dick": "big-dick",
  "big dick / big dick": "big-dick-big-dick",
  "big dick / cock": "big-dick-cock",
  "big dick / huge penis": "big-dick-huge-penis",
  "big dick and big cock": "big-dick-and-big-cock",
  "big dick/huge cock": "big-dick-huge-cock",
  "big dick/huge dick": "big-dick-huge-dick",
  "big sale": "big-sale",
  "big sale part 2": "big-sale-part-2",
  "big sister": "big-sister",
  "big tits": "big-tits",
  "big tits lover": "big-tits-lover",
  "big vibrator": "big-vibrator",
  "bikini": "bikini",
  "binaural": "binaural",
  "binding and bondage": "binding-and-bondage",
  "bitch": "bitch",
  "bizarre": "bizarre",
  "black actor": "black-actor",
  "black hair": "black-hair",
  "black man": "black-man",
  "black people": "black-people",
  "black performer": "black-performer",
  "blindfold": "blindfold",
  "blond hair": "blond-hair",
  "blonde": "blonde",
  "bloomers": "bloomers",
  "blow": "blow",
  "blow job": "blow-job",
  "blowjob": "blowjob",
  "blowjob without": "blowjob-without",
  "blu-ray": "blu-ray",
  "body conscious": "body-conscious",
  "body education clothes": "body-education-clothes",
  "bodycon": "bodycon",
  "bondage": "bondage",
  "bondage / bondage": "bondage-bondage",
  "boob job": "boob-job",
  "booth girl": "booth-girl",
  "boyish": "boyish",
  "breast": "breast",
  "breast fetish": "breast-fetish",
  "breast love habit": "breast-love-habit",
  "breast milk": "breast-milk",
  "breast peeker": "breast-peeker",
  "breast sex": "breast-sex",
  "breasts": "breasts",
  "breeding": "breeding",
  "bride": "bride",
  "bride, young wife": "bride-young-wife",
  "bristle": "bristle",
  "bristles": "bristles",
  "brush down": "brush-down",
  "brutal": "brutal",
  "brutality": "brutality",
  "bukkake": "bukkake",
  "bunny girl": "bunny-girl",
  "bus guide": "bus-guide",
  "bus tour guide": "bus-tour-guide",
  "business": "business",
  "business attire": "business-attire",
  "business suit": "business-suit",
  "busty fetish": "busty-fetish",
  "butt": "butt",
  "butt fetish": "butt-fetish",
  "cabaret and sex industry workers": "cabaret-and-sex-industry-workers",
  "cabaret girls and prostitutes": "cabaret-girls-and-prostitutes",
  "campaign girl": "campaign-girl",
  "candle": "candle",
  "candle drippings": "candle-drippings",
  "car sex": "car-sex",
  "carib": "carib",
  "casanova / glory quest / prestige sale": "casanova-glory-quest-prestige-sale",
  "cat cosplay": "cat-cosplay",
  "cat ears / animal type": "cat-ears-animal-type",
  "catgirl": "catgirl",
  "caucasian": "caucasian",
  "caucasian actress": "caucasian-actress",
  "celeb": "celeb",
  "celebrity": "celebrity",
  "cervix": "cervix",
  "ch*ldhoodfriend": "chldhoodfriend",
  "ch*ldminder": "chldminder",
  "changer": "changer",
  "character": "character",
  "cheating": "cheating",
  "cheating wife": "cheating-wife",
  "cheating wife, cheating wife, ntr": "cheating-wife-cheating-wife-ntr",
  "cheating/being cheated on/ntr": "cheating-being-cheated-on-ntr",
  "cheerleader": "cheerleader",
  "cheon man": "cheon-man",
  "cheongsam": "cheongsam",
  "cherry boy": "cherry-boy",
  "china": "china",
  "china av": "china-av",
  "chinese av": "chinese-av",
  "chinese dress": "chinese-dress",
  "chinese porn": "chinese-porn",
  "chinese uncensored": "chinese-uncensored",
  "chubby": "chubby",
  "cleaning blowjob": "cleaning-blowjob",
  "cleaning fellatio": "cleaning-fellatio",
  "cleavage": "cleavage",
  "climax": "climax",
  "close up": "close-up",
  "close-up of a specific area": "close-up-of-a-specific-area",
  "close-up photography": "close-up-photography",
  "clothes": "clothes",
  "clothing": "clothing",
  "club activities / manager": "club-activities-manager",
  "club activities/managers": "club-activities-managers",
  "club hostess & sex worker": "club-hostess-sex-worker",
  "club manager": "club-manager",
  "coarse hair": "coarse-hair",
  "collaboration with the original work": "collaboration-with-the-original-work",
  "collaborative work": "collaborative-work",
  "collection": "collection",
  "collection of stories": "collection-of-stories",
  "college girl": "college-girl",
  "college student": "college-student",
  "college students": "college-students",
  "comedy": "comedy",
  "commencement": "commencement",
  "companion": "companion",
  "competitive swimming/school swimsuit": "competitive-swimming-school-swimsuit",
  "competitive swimming/school swimsuits": "competitive-swimming-school-swimsuits",
  "competitive swimming/school swimwear": "competitive-swimming-school-swimwear",
  "compilation": "compilation",
  "complete appearance": "complete-appearance",
  "completely original": "completely-original",
  "conceived": "conceived",
  "conception": "conception",
  "confessional": "confessional",
  "confinement": "confinement",
  "confuse": "confuse",
  "constraints": "constraints",
  "constriction": "constriction",
  "continuous lie": "continuous-lie",
  "convulsions": "convulsions",
  "coprophagy": "coprophagy",
  "cosplay": "cosplay",
  "cosplay (dressing in costume": "cosplay-dressing-in-costume",
  "cosplay costumes": "cosplay-costumes",
  "cosplayers": "cosplayers",
  "couple": "couple",
  "couple swapping": "couple-swapping",
  "cowgirl": "cowgirl",
  "cowgirl position": "cowgirl-position",
  "creampie": "creampie",
  "cross dresser": "cross-dresser",
  "cross dressing": "cross-dressing",
  "cross-dressing / male cross-dressers": "cross-dressing-male-cross-dressers",
  "cross-dressing/male girl": "cross-dressing-male-girl",
  "crossdresser": "crossdresser",
  "crossdressing/male-to-female transvestite": "crossdressing-male-to-female-transvestite",
  "cruel": "cruel",
  "cruel expression": "cruel-expression",
  "csk campaign": "csk-campaign",
  "cuckold": "cuckold",
  "cuckold / cuckold": "cuckold-cuckold",
  "cuckold / cuckold / ntr": "cuckold-cuckold-ntr",
  "cuckolding": "cuckolding",
  "cuckolding/being cuckolded": "cuckolding-being-cuckolded",
  "cuckolding/cuckolding": "cuckolding-cuckolding",
  "cuckoldry": "cuckoldry",
  "cum": "cum",
  "cum swallowing": "cum-swallowing",
  "cum-in-mouth": "cum-in-mouth",
  "cumshot": "cumshot",
  "cunnilingus": "cunnilingus",
  "cusco": "cusco",
  "customs": "customs",
  "cute": "cute",
  "hood friend": "childhood-friend",
  "h cup": "h-cup",
  "h*******m": "hm",
  "hair salon": "hair-salon",
  "hairless": "hairless",
  "half": "half",
  "hand job": "hand-job",
  "hand man": "hand-man",
  "hand massage": "hand-massage",
  "hand-striped spear": "hand-striped-spear",
  "handjob": "handjob",
  "hands in": "hands-in",
  "hard sex": "hard-sex",
  "hardcore": "hardcore",
  "harem": "harem",
  "harlem": "harlem",
  "hd uncensored": "hd-uncensored",
  "hdtv": "hdtv",
  "health soap": "health-soap",
  "hermaphrodite": "hermaphrodite",
  "heyzo": "heyzo",
  "hi-def": "hi-def",
  "hi-vision": "hi-vision",
  "high": "high",
  "high definition": "high-definition",
  "high quality": "high-quality",
  "high quality vr": "high-quality-vr",
  "high resolution": "high-resolution",
  "high school girl": "high-school-girl",
  "high school girls": "high-school-girls",
  "high vision": "high-vision",
  "historical play": "historical-play",
  "hitting spear": "hitting-spear",
  "homemade": "homemade",
  "horror": "horror",
  "horse race": "horse-race",
  "hospital / clinic": "hospital-clinic",
  "hospitals and clinics": "hospitals-and-clinics",
  "hostess": "hostess",
  "hostess / sex worker": "hostess-sex-worker",
  "hostess/prostitute": "hostess-prostitute",
  "hostesses": "hostesses",
  "hostesses and prostitutes": "hostesses-and-prostitutes",
  "hot spring": "hot-spring",
  "hot springs": "hot-springs",
  "hotel": "hotel",
  "housewife": "housewife",
  "housewife / housewife": "housewife-housewife",
  "how to": "how-to",
  "huge breasts": "huge-breasts",
  "huge butt": "huge-butt",
  "huge cock": "huge-cock",
  "huge dick - large dick": "huge-dick-large-dick",
  "huge penis": "huge-penis",
  "huge tits": "huge-tits",
  "humiliation": "humiliation",
  "hunting": "hunting",
  "hypnosis": "hypnosis",
  "ish face": "childish-face",
  "i cup": "i-cup",
  "idol": "idol",
  "idol / celebrity": "idol-celebrity",
  "idol / entertainer": "idol-entertainer",
  "idol artist": "idol-artist",
  "idol video": "idol-video",
  "idols & entertainers": "idols-entertainers",
  "idols and celebrities": "idols-and-celebrities",
  "idols and entertainers": "idols-and-entertainers",
  "illicit": "illicit",
  "image video": "image-video",
  "immediate oral": "immediate-oral",
  "immediate oral intercourse": "immediate-oral-intercourse",
  "immediate oral sex": "immediate-oral-sex",
  "immediate saddle": "immediate-saddle",
  "immediate sex": "immediate-sex",
  "immediately fuck": "immediately-fuck",
  "immediately saddle": "immediately-saddle",
  "impregnate": "impregnate",
  "impregnation": "impregnation",
  "impromptu sex": "impromptu-sex",
  "indecent language": "indecent-language",
  "individual photography": "individual-photography",
  "individual shooting": "individual-shooting",
  "infidelity": "infidelity",
  "inner clothing": "inner-clothing",
  "innocent": "innocent",
  "inserted foreign object": "inserted-foreign-object",
  "inside the car": "inside-the-car",
  "instant sex": "instant-sex",
  "instructor": "instructor",
  "insult": "insult",
  "insults": "insults",
  "intercourse": "intercourse",
  "intermission during a performance (e.g. variety show": "intermission-during-a-performance-e-g-variety-show",
  "internal ejaculation": "internal-ejaculation",
  "interview": "interview",
  "intestinal irrigation": "intestinal-irrigation",
  "intravaginal (anal": "intravaginal-anal",
  "intravaginal (anal, etc.) ejaculation": "intravaginal-anal-etc-ejaculation",
  "introduction video": "introduction-video",
  "introduction video piece": "introduction-video-piece",
  "irama": "irama",
  "irrumatio": "irrumatio",
  "irrumatio (fellatio wherein the majority of movement is performed by the felatee)": "irrumatio-fellatio-wherein-the-majority-of-movement-is-performed-by-the-felatee",
  "d cup": "d-cup",
  "d***k girl": "dk-girl",
  "dance": "dance",
  "dark": "dark",
  "dark system": "dark-system",
  "date": "date",
  "dating": "dating",
  "daughter gacha": "daughter-gacha",
  "daughter/adopted daughter": "daughter-adopted-daughter",
  "daydream": "daydream",
  "daydreamers": "daydreamers",
  "de m": "de-m",
  "dead drunk": "dead-drunk",
  "debt": "debt",
  "debut": "debut",
  "debut production": "debut-production",
  "debut work": "debut-work",
  "decatin": "decatin",
  "deep throat": "deep-throat",
  "deep throating": "deep-throating",
  "deepthroat": "deepthroat",
  "defecation": "defecation",
  "delicate": "delicate",
  "delivery only": "delivery-only",
  "delusion": "delusion",
  "delusion group": "delusion-group",
  "delusional": "delusional",
  "delusional tribe": "delusional-tribe-emmanuelle-serre",
  "delusional tribe, emmanuelle 40% off sale": "delusional-tribe-emmanuelle-40-off-sale",
  "delusional tribe's top 100 hits of the second half of 2022": "delusional-tribes-top-100-hits-of-the-second-half-of-2022",
  "demon": "demon",
  "demon squid": "demon-squid",
  "departure": "departure",
  "deputy life": "deputy-life",
  "deputy prime minister": "deputy-prime-minister",
  "detention": "detention",
  "devil": "devil",
  "digimo": "digimo",
  "digital modelling": "digital-modelling",
  "digital mosaic": "digital-mosaic",
  "dildo": "dildo",
  "dirty": "dirty",
  "dirty talk": "dirty-talk",
  "dirty words": "dirty-words",
  "distribution only": "distribution-only",
  "dmm": "dmm",
  "dmm division": "dmm-division",
  "dmm exclusive": "dmm-exclusive",
  "dmm independent": "dmm-independent",
  "dmm single": "dmm-single",
  "do m": "do-m",
  "documentary": "documentary",
  "documentary piece": "documentary-piece",
  "dod genre sale (mature woman/married woman)": "dod-genre-sale-mature-woman-married-woman",
  "doggystyle": "doggystyle",
  "doll": "doll",
  "domination": "domination",
  "drag": "drag",
  "drama": "drama",
  "drinking parties / group dates": "drinking-parties-group-dates",
  "drinking party": "drinking-party",
  "drinking party/mixer": "drinking-party-mixer",
  "drinking urine": "drinking-urine",
  "drug": "drug",
  "drugs": "drugs",
  "drugs and aphrodisiacs": "drugs-and-aphrodisiacs",
  "drunkenly": "drunkenly",
  "during life": "during-life",
  "dvd tashiki": "dvd-tashiki",
  "dvd tashiro": "dvd-tashiro",
  "dvd torrent": "dvd-torrent",
  "e cup": "e-cup",
  "egg vibrator": "egg-vibrator",
  "eighteen years old": "eighteen-years-old",
  "ejaculate twice": "ejaculate-twice",
  "ejaculation": "ejaculation",
  "ejaculation onto partner's face": "ejaculation-onto-partners-face",
  "elder male": "elder-male",
  "elder sister": "elder-sister",
  "electric machine": "electric-machine",
  "electric massager": "electric-massager",
  "emanuel": "emanuel",
  "embarrassment": "embarrassment",
  "emmaniel": "emmaniel",
  "emmanuel": "emmanuel",
  "emmanuelle 40% off sale": "emmanuelle-40-off-sale",
  "emmanuelle serre": "emmanuelle-serre",
  "employee/coworker": "employee-coworker",
  "emulsion": "emulsion",
  "enema": "enema",
  "entertainer": "entertainer",
  "entertainment": "entertainment",
  "erotic": "erotic",
  "erotic clothing": "erotic-clothing",
  "erotic massage": "erotic-massage",
  "erotic videos": "erotic-videos",
  "erotic wear": "erotic-wear",
  "erotic/hardcore": "erotic-hardcore",
  "esp. as a manga character": "esp-as-a-manga-character",
  "esthetic": "esthetic",
  "esthetic massage": "esthetic-massage",
  "esthetician": "esthetician",
  "esthetics": "esthetics",
  "esthetics and massage": "esthetics-and-massage",
  "esthetics/massage": "esthetics-massage",
  "etc.)": "etc",
  "etc.) ejaculation": "etc-ejaculation",
  "evil": "evil",
  "evil drama": "evil-drama",
  "exclusive": "exclusive",
  "exclusive distribution": "exclusive-distribution",
  "exclusive release": "exclusive-release",
  "exclusive streaming": "exclusive-streaming",
  "experience confession": "experience-confession",
  "exposed face": "exposed-face",
  "exposure": "exposure",
  "eyes-roll-back": "eyes-roll-back",
  "eyes-roll-back, fainting": "eyes-roll-back-fainting",
  "f cup": "f-cup",
  "face riding": "face-riding",
  "face shot": "face-shot",
  "face sitting": "face-sitting",
  "face-faced": "face-faced",
  "facesitting": "facesitting",
  "facial": "facial",
  "facial cumshot": "facial-cumshot",
  "facial ejaculation": "facial-ejaculation",
  "facial expression": "facial-expression",
  "facials": "facials",
  "fainting": "fainting",
  "fair skin": "fair-skin",
  "fair-skinned": "fair-skinned",
  "fall big sale": "fall-big-sale",
  "fan appreciation": "fan-appreciation",
  "fan appreciation and visit": "fan-appreciation-and-visit",
  "fan appreciation/ home visit": "fan-appreciation-home-visit",
  "fan appreciation/visit": "fan-appreciation-visit",
  "fantasy": "fantasy",
  "fanza exclusive": "fanza-exclusive",
  "fanza exclusive distribution": "fanza-exclusive-distribution",
  "fart": "fart",
  "fat woman": "fat-woman",
  "fc2 uncensored/censored": "fc2-uncensored-censored",
  "fc2ppv": "fc2ppv",
  "featured actress": "featured-actress",
  "fellatio": "fellatio",
  "female": "female",
  "female anchor": "female-anchor",
  "female announcer": "female-announcer",
  "female boss": "female-boss",
  "female college student": "female-college-student",
  "female detective": "female-detective",
  "female disguise": "female-disguise",
  "female doctor": "female-doctor",
  "female dominance": "female-dominance",
  "female ejaculation": "female-ejaculation",
  "female employee": "female-employee",
  "female inspector": "female-inspector",
  "female investigator": "female-investigator",
  "female kiss": "female-kiss",
  "female medical student": "female-medical-student",
  "female mercenary": "female-mercenary",
  "female ninja": "female-ninja",
  "female pervert": "female-pervert",
  "female porn star": "female-porn-star",
  "female same-sex love": "female-same-sex-love",
  "female same-sex relationship": "female-same-sex-relationship",
  "female soldier": "female-soldier",
  "female student": "female-student",
  "female superior": "female-superior",
  "female teacher": "female-teacher",
  "female top": "female-top",
  "female university student": "female-university-student",
  "female warrior": "female-warrior",
  "feramono": "feramono",
  "ferramono": "ferramono",
  "fetish": "fetish",
  "fifty": "fifty",
  "fighters": "fighters",
  "fighting action": "fighting-action",
  "fill your crotch 40% off sale": "fill-your-crotch-40-off-sale",
  "finger fuck": "finger-fuck",
  "finger insertion": "finger-insertion",
  "finger man": "finger-man",
  "fingering": "fingering",
  "first creampie": "first-creampie",
  "first experience": "first-experience",
  "first name": "first-name",
  "first name photo": "first-name-photo",
  "first person name": "first-person-name",
  "first person photography": "first-person-photography",
  "first shoot": "first-shoot",
  "first shot": "first-shot",
  "first time filming": "first-time-filming",
  "first-person perspective": "first-person-perspective",
  "first-time photograph": "first-time-photograph",
  "fist": "fist",
  "fisting": "fisting",
  "flexible": "flexible",
  "flexible body": "flexible-body",
  "flirting": "flirting",
  "flower": "flower",
  "flower blister": "flower-blister",
  "flower nymphomaniac": "flower-nymphomaniac",
  "flowers": "flowers",
  "foot crossing": "foot-crossing",
  "foot fetish": "foot-fetish",
  "foot job": "foot-job",
  "football": "football",
  "footjob": "footjob",
  "for distribution only": "for-distribution-only",
  "for streaming only": "for-streaming-only",
  "for vr only": "for-vr-only",
  "for women": "for-women",
  "foreign imports": "foreign-imports",
  "foreign object insertion": "foreign-object-insertion",
  "foreign objects": "foreign-objects",
  "foreigner": "foreigner",
  "forties": "forties",
  "forty years old": "forty-years-old",
  "friends with benefits": "friends-with-benefits",
  "fucking": "fucking",
  "full hd (fhd)": "full-hd-fhd",
  "full high definition (fhd)": "full-high-definition-fhd",
  "futanari": "futanari",
  "g cup": "g-cup",
  "g-spot": "g-spot",
  "g*******g": "gg",
  "gag comedy": "gag-comedy",
  "gal": "gal",
  "gangbang": "gangbang",
  "gathering": "gathering",
  "gender reassignment/female transformation": "gender-reassignment-female-transformation",
  "genital close-up": "genital-close-up",
  "get her pregnant": "get-her-pregnant",
  "girimoza": "girimoza",
  "girl": "girl",
  "glasses": "glasses",
  "glory quest 40% off sale": "glory-quest-40-off-sale",
  "god milk": "god-milk",
  "gokkun": "gokkun",
  "golden shower": "golden-shower",
  "gonzo": "gonzo",
  "grandma": "grandma",
  "grandmother": "grandmother",
  "grandpa": "grandpa",
  "granny": "granny",
  "graphic violence": "graphic-violence",
  "gravure": "gravure",
  "gravure idol": "gravure-idol",
  "great style": "great-style",
  "grimosa": "grimosa",
  "groping": "groping",
  "group sex": "group-sex",
  "gulp": "gulp",
  "gw great thanksgiving festival": "gw-great-thanksgiving-festival",
  "gym clothes": "gym-clothes",
  "gym clothes / bloomers": "gym-clothes-bloomers",
  "gym wear / bloomers": "gym-wear-bloomers",
  "gymnastics uniform/bloomers": "gymnastics-uniform-bloomers",
  "gyno exam": "gyno-exam",
  "j": "j",
  "j◯": "j%e2%97%af",
  "japanese": "japanese",
  "japanese clothes and mourning clothes": "japanese-clothes-and-mourning-clothes",
  "japanese clothes/mourning clothes": "japanese-clothes-mourning-clothes",
  "japanese clothes/yukata": "japanese-clothes-yukata",
  "japanese clothing and yukata": "japanese-clothing-and-yukata",
  "japanese clothing/yukata": "japanese-clothing-yukata",
  "jd": "jd",
  "jet video 40% off sale": "jet-video-40-off-sale",
  "joint 40% off sale": "joint-40-off-sale",
  "joint 40% off sale of 7 manufacturers": "joint-40-off-sale-of-7-manufacturers",
  "joint party": "joint-party",
  "jumping": "jumping",
  "kakuiro role": "kakuiro-role",
  "kakuro performance": "kakuro-performance",
  "karen": "karen",
  "kazuiro performance": "kazuiro-performance",
  "kichiku": "kichiku",
  "kimono": "kimono",
  "kimono / yukata": "kimono-yukata",
  "kimono and yukata": "kimono-and-yukata",
  "kimono/mourning clothes": "kimono-mourning-clothes",
  "kin8": "kin8",
  "kiss": "kiss",
  "kiss / kiss": "kiss-kiss",
  "kissing": "kissing",
  "kissing and kissing": "kissing-and-kissing",
  "kmp group super deals 40% off sale": "kmp-group-super-deals-40-off-sale",
  "knee socks": "knee-socks",
  "knee-high socks": "knee-high-socks",
  "kupaa": "kupaa",
  "lady": "lady",
  "lady / daughter": "lady-daughter",
  "landlady": "landlady",
  "landlady / hostess": "landlady-hostess",
  "latex": "latex",
  "launch": "launch",
  "layer": "layer",
  "lecturer": "lecturer",
  "leeks": "leeks",
  "leg fetish": "leg-fetish",
  "leotard": "leotard",
  "leotards": "leotards",
  "lesbian": "lesbian",
  "lesbian kiss": "lesbian-kiss",
  "lesbian kissing": "lesbian-kissing",
  "lesbians": "lesbians",
  "lewd and hard-core": "lewd-and-hard-core",
  "lewd habit": "lewd-habit",
  "lewd/hard": "lewd-hard",
  "lewd/hardcore": "lewd-hardcore",
  "licking": "licking",
  "light skin": "light-skin",
  "limited time sale": "limited-time-sale",
  "lingerie": "lingerie",
  "lizard": "lizard",
  "local close-up": "local-close-up",
  "local special photo": "local-special-photo",
  "local up": "local-up",
  "long boots": "long-boots",
  "long hair": "long-hair",
  "look-alike": "look-alike",
  "lookalike": "lookalike",
  "loose socks": "loose-socks",
  "lori": "lori",
  "lost clothes": "lost-clothes",
  "lost people in line": "lost-people-in-line",
  "lotion": "lotion",
  "lotion and oil": "lotion-and-oil",
  "lotion oil": "lotion-oil",
  "lotions and oils": "lotions-and-oils",
  "love": "love",
  "love affair": "love-affair",
  "love for breasts": "love-for-breasts",
  "love habit": "love-habit",
  "lovely breast habit": "lovely-breast-habit",
  "lover": "lover",
  "m man": "m-man",
  "m woman": "m-woman",
  "m-jo": "m-jo",
  "m-type guy": "m-type-guy",
  "magic gal": "magic-gal",
  "magical girl": "magical-girl",
  "maid": "maid",
  "main viewing angle": "main-viewing-angle",
  "male ejaculation": "male-ejaculation",
  "male squirting": "male-squirting",
  "male virgin": "male-virgin",
  "man squirting": "man-squirting",
  "manners and customs": "manners-and-customs",
  "many p": "many-p",
  "married woman": "married-woman",
  "married woman/housewife": "married-woman-housewife",
  "married women/housewives": "married-women-housewives",
  "martial arts": "martial-arts",
  "masculine male (homosexual or transexual)": "masculine-male-homosexual-or-transexual",
  "mask": "mask",
  "masked": "masked",
  "masks": "masks",
  "masochist": "masochist",
  "masochist man": "masochist-man",
  "massage": "massage",
  "massage & reflexology": "massage-reflexology",
  "massage and reflexology": "massage-and-reflexology",
  "massage girl": "massage-girl",
  "massage parlor": "massage-parlor",
  "massage reflex": "massage-reflex",
  "massage refre": "massage-refre",
  "massage stick": "massage-stick",
  "massage/refreshment": "massage-refreshment",
  "master": "master",
  "master magnum": "master-magnum",
  "masterbation": "masterbation",
  "masturbation": "masturbation",
  "masturbation stick": "masturbation-stick",
  "masturbation support": "masturbation-support",
  "mature and married woman campaign": "mature-and-married-woman-campaign",
  "mature woman": "mature-woman",
  "men's esthetic": "mens-esthetic",
  "men's esthetics": "mens-esthetics",
  "menes": "menes",
  "mercenary": "mercenary",
  "mercury & firststar 50% off sale": "mercury-firststar-50-off-sale",
  "mercury firststar 40% off sale": "mercury-firststar-40-off-sale",
  "milf": "milf",
  "milk": "milk",
  "milk habit": "milk-habit",
  "milk intercourse": "milk-intercourse",
  "milky lotion": "milky-lotion",
  "mini": "mini",
  "mini series": "mini-series",
  "mini skirt": "mini-skirt",
  "mini system": "mini-system",
  "mini-style": "mini-style",
  "mini-type": "mini-type",
  "minimal mosaic": "minimal-mosaic",
  "minimalist train": "minimalist-train",
  "minimum": "minimum",
  "miniskirt": "miniskirt",
  "mischief": "mischief",
  "miss": "miss",
  "miss hippopotamus": "miss-hippopotamus",
  "miss kyaba / miss customs": "miss-kyaba-miss-customs",
  "missing": "missing",
  "missionary position": "missionary-position",
  "mistress": "mistress",
  "model": "model",
  "modest": "modest",
  "molester": "molester",
  "mom": "mom",
  "mom friends": "mom-friends",
  "monomer work": "monomer-work",
  "moodyz campaign": "moodyz-campaign",
  "more than 16 hours of footage": "more-than-16-hours-of-footage",
  "mother": "mother",
  "mother-in-law": "mother-in-law",
  "motion": "motion",
  "mourning": "mourning",
  "mousozoku": "mousozoku",
  "ms. m": "ms-m",
  "muchimuchi": "muchimuchi",
  "multi-p": "multi-p",
  "multiple": "multiple",
  "multiple episodes": "multiple-episodes",
  "multiple story": "multiple-story",
  "multiply": "multiply",
  "muscle": "muscle",
  "muscular": "muscular",
  "my favorite amateur": "my-favorite-amateur",
  "naejo": "naejo",
  "naive": "naive",
  "naked apron": "naked-apron",
  "name": "name",
  "nampa": "nampa",
  "nasty": "nasty",
  "nasty / hard": "nasty-hard",
  "nasty / hard system": "nasty-hard-system",
  "neat": "neat",
  "neat and clean": "neat-and-clean",
  "neat system": "neat-system",
  "neglect": "neglect",
  "new daughter": "new-daughter",
  "new year's eve sale": "new-years-eve-sale",
  "newcomer": "newcomer",
  "newcomers debut one after another!": "newcomers-debut-one-after-another",
  "newly shot photos": "newly-shot-photos",
  "next group thanks festival": "next-group-thanks-festival",
  "nice ass": "nice-ass",
  "nice butt": "nice-butt",
  "nipple": "nipple",
  "nipple licking": "nipple-licking",
  "no bra": "no-bra",
  "no moza": "no-moza",
  "no panties": "no-panties",
  "no underwear": "no-underwear",
  "no undies": "no-undies",
  "non-nude erotica": "non-nude-erotica",
  "nose fuck": "nose-fuck",
  "nose hook": "nose-hook",
  "nothing": "nothing",
  "ntr": "ntr",
  "nude": "nude",
  "number of horse races": "number-of-horse-races",
  "nurse": "nurse",
  "nurse / nurse": "nurse-nurse",
  "nymphomaniac": "nymphomaniac",
  "object insertion": "object-insertion",
  "obscene clothing": "obscene-clothing",
  "obscene language": "obscene-language",
  "obscenity writing": "obscenity-writing",
  "off paco": "off-paco",
  "office lady": "office-lady",
  "officer": "officer",
  "oil": "oil",
  "ol": "ol",
  "old lady": "old-lady",
  "old latin": "old-latin",
  "old man": "old-man",
  "old playmates": "old-playmates",
  "old wife": "old-wife",
  "old wife and *****": "old-wife-and",
  "old woman": "old-woman",
  "older sister": "older-sister",
  "older sister/younger sister": "older-sister-younger-sister",
  "omnibus": "omnibus",
  "onasapo": "onasapo",
  "oral ejaculation": "oral-ejaculation",
  "oral firing": "oral-firing",
  "oral intercourse": "oral-intercourse",
  "oral sex": "oral-sex",
  "orgasm": "orgasm",
  "orgy": "orgy",
  "original": "original",
  "original collaboration": "original-collaboration",
  "original work collaboration": "original-work-collaboration",
  "orima": "orima",
  "otaku": "otaku",
  "other asian": "other-asian",
  "other fetish": "other-fetish",
  "other fetishes": "other-fetishes",
  "other love affairs": "other-love-affairs",
  "other love interests": "other-love-interests",
  "other traits": "other-traits",
  "out of the": "out-of-the",
  "outdoor": "outdoor",
  "outdoor / exposure": "outdoor-exposure",
  "outdoor and exposure": "outdoor-and-exposure",
  "outdoor/exposed": "outdoor-exposed",
  "outdoors": "outdoors",
  "outdoors・exposure": "outdoors%e3%83%bbexposure",
  "outdoors/exposed": "outdoors-exposed",
  "outflow": "outflow",
  "outstanding sensitivity": "outstanding-sensitivity",
  "over 16 hours": "over-16-hours",
  "over 4 hours": "over-4-hours",
  "oversea import": "oversea-import",
  "overthrow": "overthrow",
  "p activity": "p-activity",
  "paco": "paco",
  "paipan": "paipan",
  "paisley": "paisley",
  "paizuri": "paizuri",
  "pajamas": "pajamas",
  "panties": "panties",
  "panty hose and tights": "panty-hose-and-tights",
  "panty shot": "panty-shot",
  "panty shots": "panty-shots",
  "pantyhose": "pantyhose",
  "pantyhose and tights": "pantyhose-and-tights",
  "pantyhose mono": "pantyhose-mono",
  "pantyhose tights": "pantyhose-tights",
  "paranoid (person)": "paranoid-person",
  "peach butt": "peach-butt",
  "pee": "pee",
  "peeping": "peeping",
  "peeping and peeping": "peeping-and-peeping",
  "personal experience confession": "personal-experience-confession",
  "personal photo shoot": "personal-photo-shoot",
  "personal photoshoot": "personal-photoshoot",
  "pervert": "pervert",
  "petite": "petite",
  "photographing or filming of sex": "photographing-or-filming-of-sex",
  "physical education clothes": "physical-education-clothes",
  "physical works": "physical-works",
  "pick up": "pick-up",
  "picking up girls": "picking-up-girls",
  "pickup": "pickup",
  "piece of music": "piece-of-music",
  "piss drinking": "piss-drinking",
  "pissing": "pissing",
  "pissing / leakage": "pissing-leakage",
  "plan": "plan",
  "planning": "planning",
  "play": "play",
  "plump": "plump",
  "pooping": "pooping",
  "porchio": "porchio",
  "porn video": "porn-video",
  "portio": "portio",
  "post": "post",
  "posts": "posts",
  "pov": "pov",
  "prank": "prank",
  "pranks": "pranks",
  "pregnancy": "pregnancy",
  "pregnant": "pregnant",
  "pregnant woman": "pregnant-woman",
  "premature ejaculation": "premature-ejaculation",
  "premium spring campaign coupon eligibility": "premium-spring-campaign-coupon-eligibility",
  "prestige group autumn planning festival": "prestige-group-autumn-planning-festival",
  "prestige up to 40% off sale": "prestige-up-to-40-off-sale",
  "prestige up to 50% off sale": "prestige-up-to-50-off-sale",
  "pretty": "pretty",
  "pretty clean": "pretty-clean",
  "pretty girl": "pretty-girl",
  "pretty tits": "pretty-tits",
  "priestess": "priestess",
  "princess": "princess",
  "princess & mademoiselle": "princess-mademoiselle",
  "private tutor": "private-tutor",
  "private window": "private-window",
  "prodigy": "prodigy",
  "professional student": "professional-student",
  "profit": "profit",
  "promiscuity": "promiscuity",
  "promiscuous": "promiscuous",
  "prostitute": "prostitute",
  "prostitutes": "prostitutes",
  "pubic hair": "pubic-hair",
  "pubic hairless": "pubic-hairless",
  "pure": "pure",
  "purity": "purity",
  "queen": "queen",
  "quickie": "quickie",
  "rabbit girl": "rabbit-girl",
  "race queen": "race-queen",
  "raw": "raw",
  "raw insertion": "raw-insertion",
  "raw saddle": "raw-saddle",
  "raw sex": "raw-sex",
  "raw vaginal cum shot": "raw-vaginal-cum-shot",
  "real": "real",
  "rebecca and bagus 40% off sale": "rebecca-and-bagus-40-off-sale",
  "receptionist": "receptionist",
  "relationship sex": "relationship-sex",
  "reluctant": "reluctant",
  "reprint": "reprint",
  "reserved": "reserved",
  "reserved role": "reserved-role",
  "restraint": "restraint",
  "restraints": "restraints",
  "reverse naan": "reverse-naan",
  "reverse number": "reverse-number",
  "reverse pick-up": "reverse-pick-up",
  "reversed role": "reversed-role",
  "review bonus": "review-bonus",
  "ringtone": "ringtone",
  "risky mosaic": "risky-mosaic",
  "rolling back eyes / fainting": "rolling-back-eyes-fainting",
  "ropes & ties": "ropes-ties",
  "rotor": "rotor",
  "rough": "rough",
  "ruby 40% off sale": "ruby-40-off-sale",
  "ryoso shuji": "ryoso-shuji",
  "s********l": "sl",
  "s******n": "sn",
  "s1 campaign": "s1-campaign",
  "sadism": "sadism",
  "sailor suit": "sailor-suit",
  "sailor uniform": "sailor-uniform",
  "sailor's suit": "sailors-suit",
  "sale (limited time)": "sale-limited-time",
  "sale items": "sale-items",
  "same-sex love": "same-sex-love",
  "sample video": "sample-video",
  "santa": "santa",
  "school": "school",
  "school girls": "school-girls",
  "school story": "school-story",
  "school stuff": "school-stuff",
  "school swimming": "school-swimming",
  "school swimsuit": "school-swimsuit",
  "school swimsuits": "school-swimsuits",
  "school uniform": "school-uniform",
  "school uniforms": "school-uniforms",
  "school work": "school-work",
  "school works": "school-works",
  "schoolgirl": "schoolgirl",
  "sci-fi": "sci-fi",
  "science fiction": "science-fiction",
  "scum's wish": "scums-wish",
  "secretary": "secretary",
  "seeding": "seeding",
  "selfie": "selfie",
  "semen": "semen",
  "sensitive": "sensitive",
  "series": "series",
  "serious": "serious",
  "sex change/female transformation": "sex-change-female-transformation",
  "sex conversion / feminized": "sex-conversion-feminized",
  "sex education": "sex-education",
  "sex slave": "sex-slave",
  "sex toys": "sex-toys",
  "sexual disturbance": "sexual-disturbance",
  "sexual harassment": "sexual-harassment",
  "sexual harassment training": "sexual-harassment-training",
  "sexual intercourse": "sexual-intercourse",
  "sexy": "sexy",
  "sexy legs": "sexy-legs",
  "sf": "sf",
  "sh*ta": "shta",
  "sh*tacon": "shtacon",
  "shame": "shame",
  "shame and humiliation": "shame-and-humiliation",
  "shaved": "shaved",
  "shaved bread": "shaved-bread",
  "shaved panties": "shaved-panties",
  "shaved pubic area": "shaved-pubic-area",
  "shaved pussy": "shaved-pussy",
  "shayin": "shayin",
  "shemale": "shemale",
  "shibari": "shibari",
  "shokushu": "shokushu",
  "short hair": "short-hair",
  "short stature": "short-stature",
  "shortcut": "shortcut",
  "show your face": "show-your-face",
  "shower": "shower",
  "shrimp": "shrimp",
  "shyness": "shyness",
  "silk": "silk",
  "single body work": "single-body-work",
  "single piece": "single-piece",
  "single work": "single-work",
  "sister": "sister",
  "sister / sister": "sister-sister",
  "six nine": "six-nine",
  "skirt mono": "skirt-mono",
  "slave": "slave",
  "slender": "slender",
  "slender body": "slender-body",
  "slut": "slut",
  "slutty and hard": "slutty-and-hard",
  "sm": "sm",
  "small": "small",
  "small and small breasts": "small-and-small-breasts",
  "small boobs": "small-boobs",
  "small breasts": "small-breasts",
  "small breasts / small breasts": "small-breasts-small-breasts",
  "small breasts and small breasts": "small-breasts-and-small-breasts",
  "small breasts/tiny breasts": "small-breasts-tiny-breasts",
  "small milk": "small-milk",
  "small molecule": "small-molecule",
  "small tits": "small-tits",
  "soaked in sweat": "soaked-in-sweat",
  "soapland": "soapland",
  "soapland girl": "soapland-girl",
  "sod / big tits / fetishes sale": "sod-big-tits-fetishes-sale",
  "sod group 40% off sale": "sod-group-40-off-sale",
  "soft body": "soft-body",
  "soft on demand 40% off sale": "soft-on-demand-40-off-sale",
  "solo work": "solo-work",
  "solowork": "solowork",
  "sound paco": "sound-paco",
  "spanking": "spanking",
  "special effects": "special-effects",
  "special local": "special-local",
  "special offer available": "special-offer-available",
  "special offers and set products": "special-offers-and-set-products",
  "speculum": "speculum",
  "sport": "sport",
  "sports": "sports",
  "sportswear": "sportswear",
  "spring big sale": "spring-big-sale",
  "squid game": "squid-game",
  "squirting": "squirting",
  "squirting game": "squirting-game",
  "staffpicks01": "staffpicks01",
  "staffpicks03": "staffpicks03",
  "stand-alone work": "stand-alone-work",
  "standalone work": "standalone-work",
  "standing back": "standing-back",
  "stepfamily": "stepfamily",
  "stepmom": "stepmom",
  "stepmother": "stepmother",
  "stewardess": "stewardess",
  "stewardess ca": "stewardess-ca",
  "streaming only": "streaming-only",
  "student": "student",
  "subject": "subject",
  "subjective": "subjective",
  "subjective viewing angle": "subjective-viewing-angle",
  "subjectivity": "subjectivity",
  "submissive men": "submissive-men",
  "submissive woman": "submissive-woman",
  "subordinates / colleagues": "subordinates-colleagues",
  "subordinates and colleagues": "subordinates-and-colleagues",
  "substance use": "substance-use",
  "succubus woman": "succubus-woman",
  "suit": "suit",
  "sujiman": "sujiman",
  "sumo": "sumo",
  "sun tan": "sun-tan",
  "sunburn": "sunburn",
  "suntan": "suntan",
  "super breasts": "super-breasts",
  "super heroine": "super-heroine",
  "super milk": "super-milk",
  "swallow": "swallow",
  "swallowing": "swallowing",
  "swallowing semen": "swallowing-semen",
  "swapping/wife swapping": "swapping-wife-swapping",
  "sweat": "sweat",
  "sweating": "sweating",
  "sweaty": "sweaty",
  "sweet": "sweet",
  "sweet ass": "sweet-ass",
  "swimming": "swimming",
  "swimming / school swimwear": "swimming-school-swimwear",
  "swimming costume": "swimming-costume",
  "swimming race / school swimsuit": "swimming-race-school-swimsuit",
  "swimsuit": "swimsuit",
  "swimsuits": "swimsuits",
  "swimwear": "swimwear",
  "swingers": "swingers",
  "syncope": "syncope",
  "taiwanese model": "taiwanese-model",
  "takara video 40% off sale": "takara-video-40-off-sale",
  "taken down": "taken-down",
  "taking pictures secretly": "taking-pictures-secretly",
  "tall": "tall",
  "tall girl": "tall-girl",
  "teacher": "teacher",
  "teen": "teen",
  "tentacle": "tentacle",
  "tentacles": "tentacles",
  "the actual performance": "the-actual-performance",
  "the delusional": "the-delusional",
  "the delusionals": "the-delusionals",
  "the man": "the-man",
  "the sergeant": "the-sergeant",
  "the sin": "the-sin",
  "the white of the eye": "the-white-of-the-eye",
  "thin horse race": "thin-horse-race",
  "thin masik": "thin-masik",
  "thin mosquito": "thin-mosquito",
  "thirty": "thirty",
  "thirty years": "thirty-years",
  "thirty years old": "thirty-years-old",
  "threesome": "threesome",
  "threesome / foursome": "threesome-foursome",
  "tickling": "tickling",
  "tight dress": "tight-dress",
  "time stop": "time-stop",
  "time warp": "time-warp",
  "tiny": "tiny",
  "titjob": "titjob",
  "tits": "tits",
  "titty fuck": "titty-fuck",
  "titty shots": "titty-shots",
  "top 100 hits in the first half of 2021": "top-100-hits-in-the-first-half-of-2021",
  "tort*re": "tortre",
  "toy": "toy",
  "toys": "toys",
  "training": "training",
  "transformation": "transformation",
  "transformed heroine": "transformed-heroine",
  "transgender": "transgender",
  "transgender woman": "transgender-woman",
  "transsexual": "transsexual",
  "transvestite / men's daughter": "transvestite-mens-daughter",
  "travel": "travel",
  "trip": "trip",
  "triple happy campaign": "triple-happy-campaign",
  "tsundere": "tsundere",
  "tutor": "tutor",
  "twin tail": "twin-tail",
  "ultra-huge tits": "ultra-huge-tits",
  "unauthorized": "unauthorized",
  "uncensored": "uncensored",
  "uncensored jav": "uncensored-jav",
  "underwear": "underwear",
  "uniform": "uniform",
  "university student": "university-student",
  "up skirt": "up-skirt",
  "upside down": "upside-down",
  "upskirt": "upskirt",
  "urinating": "urinating",
  "urination": "urination",
  "urination and peeing": "urination-and-peeing",
  "urination/accidental urination": "urination-accidental-urination",
  "urination/incontinence": "urination-incontinence",
  "urination/wetting": "urination-wetting",
  "user submission": "user-submission",
  "vacuum blowjob": "vacuum-blowjob",
  "variety": "variety",
  "various occupations": "various-occupations",
  "various professions": "various-professions",
  "various worker": "various-worker",
  "venus / prestige / dogma sale": "venus-prestige-dogma-sale",
  "vibe": "vibe",
  "vibrator": "vibrator",
  "virgin": "virgin",
  "virgin man": "virgin-man",
  "virginity": "virginity",
  "vomit": "vomit",
  "vomiting": "vomiting",
  "voyeur": "voyeur",
  "voyeur/peeping": "voyeur-peeping",
  "voyeurism": "voyeurism",
  "voyeurism / peeping": "voyeurism-peeping",
  "voyeurism and peep": "voyeurism-and-peep",
  "voyeurism and peeping": "voyeurism-and-peeping",
  "vr": "vr",
  "vr exclusive": "vr-exclusive",
  "vr only": "vr-only",
  "waap group dod sale": "waap-group-dod-sale",
  "waitress": "waitress",
  "water hand clothes": "water-hand-clothes",
  "wearing erotic": "wearing-erotic",
  "western pins/overseas imports": "western-pins-overseas-imports",
  "white actress": "white-actress",
  "white eyes/fainting": "white-eyes-fainting",
  "white people": "white-people",
  "whitening": "whitening",
  "widow": "widow",
  "wife": "wife",
  "with bonus video only for mgs": "with-bonus-video-only-for-mgs",
  "without blow job": "without-blow-job",
  "woman on top": "woman-on-top",
  "women on top": "women-on-top",
  "women's top": "womens-top",
  "work": "work",
  "works lasting 4 hours or more": "works-lasting-4-hours-or-more",
  "works over 4 hours": "works-over-4-hours",
  "works over 4 hours long": "works-over-4-hours-long",
  "yoga": "yoga",
  "young": "young",
  "young lady": "young-lady",
  "young wife": "young-wife",
  "young wife / ***** wife": "young-wife-wife",
  "young wife/young wife": "young-wife-young-wife",
  "younger wife": "younger-wife",
  "youthful": "youthful",
  "yukata": "yukata",
};

const Map<String, String> _jvtNjav = <String, String>{
  "fc2": "Fc2",
  "prestige": "prestige",
  "sod made": "Sod made",
  "moody's": "Moody's",
  "km produce": "Km produce",
  "madonna": "Madonna",
  "s1 number one style": "S1 number one style",
  "caribbeancom": "caribbeancom",
  "attacker": "attacker",
  "idea pocket": "idea pocket",
  "prestige premium": "prestige premium",
  "heyzo": "Heyzo",
  "one way": "One way",
  "amateur tv": "amateur tv",
  "s-cute": "S-Cute",
  "10 daughters": "10 daughters",
  "center village": "center village",
  "glory quest": "glory quest",
  "pacopacomama": "Pacopacomama",
  "hunter": "hunter",
  "nampa tv": "Nampa TV",
  "vention": "vention",
  "venus": "Venus",
  "ones factory": "Ones Factory",
  "natural high": "natural high",
  "deeps": "deeps",
  "oppai": "Oppai",
  "e-body": "E-Body",
  "luxury tv": "luxury tv",
  "goro tameike": "Goro Tameike",
  "takara video": "takara video",
  "celebrity friends": "celebrity friends",
  "max-a": "Max-A",
  "planet plus": "planet plus",
  "big mokal": "big mokal",
  "fitch": "Fitch",
  "ienergy": "Ienergy",
  "premium": "premium",
  "s class amateur": "S class amateur",
  "das!": "Das!",
  "tokyo hot": "Tokyo Hot",
  "crystal images": "crystal images",
  "cute": "cute",
  "switch": "switch",
  "star paradise": "star paradise",
  "h.m.p": "H.m.p",
  "alice japan": "Alice Japan",
  "aurora project annex": "Aurora Project Annex",
  "mercury": "Mercury",
  "ruby": "Ruby",
  "maxing": "Maxing",
  "faleno": "Faleno",
  "rocket": "rocket",
  "avs collector": "Avs collector",
  "pink": "pink",
  "paradise tv": "paradise tv",
  "long style": "long style",
  "k family": "K family",
  "sadistic village": "Sadistic Village",
  "first star": "first star",
  "warp entertainment": "Warp Entertainment",
  "aroma planning": "aroma planning",
  "dogma": "dogma",
  "jet video": "Jet video",
  "momotaro video publishing": "Momotaro Video Publishing",
  "hot entertainment": "hot entertainment",
  "akinori": "Akinori",
  "father's personal shooting": "father's personal shooting",
  "rebecca": "rebecca",
  "office k’s": "Office K’s",
  "slut heaven": "Slut Heaven",
  "dream ticket": "Dream ticket",
  "innocence": "Innocence",
  "cracked": "Cracked",
  "apache": "Apache",
  "go go's": "go go's",
  "fa pro": "Fa Pro",
  "kitchix / mousouzoku": "Kitchix / Mousouzoku",
  "mountains and sky/delusion group": "Mountains and Sky/Delusion Group",
  "vivian": "vivian",
  "kira☆kira": "Kira☆Kira",
  "glaze": "glaze",
  "pervert gentlemen's club": "Pervert gentlemen's club",
  "we buy": "We buy",
  "nampa japan": "Nampa Japan",
  "v&r products": "V&R products",
  "marion": "marion",
  "h4610": "H4610",
  "baby entertainment": "Baby entertainment",
  "dandy": "dandy",
  "c0930": "C0930",
  "h0930": "H0930",
  "no": "No",
  "sosoru×garcon": "Sosoru×Garcon",
  "be free": "be free",
  "alien baltan": "Alien Baltan",
  "abc/delusion": "Abc/delusion",
  "kaguyahime pt/the tale of the bamboo cutter": "Kaguyahime Pt/The Tale of the Bamboo Cutter",
  "erotic time": "erotic time",
  "chichiki kamere/musozoku": "Chichiki Kamere/Musozoku",
  "chobitch": "Chobitch",
  "doc": "Doc",
  "global media entertainment": "global media entertainment",
  "m's video group": "M's video group",
  "my amateur-z-": "my amateur-Z-",
  "tma": "Tma",
  "blush girl": "blush girl",
  "red": "red",
  "married flower garden theater": "married flower garden theater",
  "first plan": "first plan",
  "mature women japan": "Mature Women Japan",
  "digital arc": "digital arc",
  "michiru-san": "Michiru-san",
  "u.k.": "U.K.",
  "dinner company": "dinner company",
  "leo": "leo",
  "pakopakodan and happy friends/delusional group": "Pakopakodan and happy friends/delusional group",
  "mother": "Mother",
  "shark": "shark",
  "mccolabo": "Mccolabo",
  "prime time": "prime time",
  "sex agent/delusional family": "Sex agent/delusional family",
  "iron plate": "iron plate",
  "ladyx": "Ladyx",
  "i.b. works": "I.b. Works",
  "peters": "peters",
  "mature labo": "Mature Labo",
  "cinemagic": "Cinemagic",
  "lotus": "lotus",
  "cosmos video": "cosmos video",
  "light night butterfly": "light night butterfly",
  "ksb planning/emanuel": "Ksb Planning/Emanuel",
  "karma": "karma",
  "plum": "plum",
  "giga": "giga",
  "toyohiko": "Toyohiko",
  "lunatics": "Lunatics",
  "chick": "Chick",
  "gone crazy": "gone crazy",
  "jackson": "jackson",
  "lesbian!": "Lesbian!",
  "undone": "undone",
  "rookie": "rookie",
  "zukkon/bakkon": "Zukkon/Bakkon",
  "beautiful witch/emanuel": "Beautiful Witch/Emanuel",
  "milk": "milk",
  "brit": "brit",
  "moon force": "moon force",
  "amateur hoi hoi": "amateur hoi hoi",
  "instagram": "Instagram",
  "shirotomanman": "Shirotomanman",
  "athena video": "athena video",
  "smallest": "smallest",
  "air control": "air control",
  "kambi": "Kambi",
  "married women support association/emanuel": "Married Women Support Association/Emanuel",
  "mrs. real face/emmanuel": "Mrs. Real Face/Emmanuel",
  "primo": "Primo",
  "cherry's revo/musozo": "Cherry's Revo/Musozo",
  "broccoli/musozo": "Broccoli/Musozo",
  "graffiti japan": "graffiti japan",
  "f＆a": "F＆A",
  "mellow moon": "mellow moon",
  "gigolo": "gigolo",
  "atom": "atom",
  "factory": "factory",
  "yellow moon": "yellow moon",
  "bermuda/budozo": "Bermuda/Budozo",
  "geneki": "Geneki",
  "hame-chan.": "Hame-chan.",
  "megami": "Megami",
  "amateur clover": "amateur clover",
  "mature women are difficult/mature women's swastika": "Mature women are difficult/Mature women's swastika",
  "spice visual": "spice visual",
  "teacher/musozo": "Teacher/Musozo",
  "hamedori network 2nd edition": "Hamedori Network 2nd edition",
  "hamedori network 2nd place": "Hamedori Network 2nd place",
  "girl’s ch": "Girl’s Ch",
  "gain corporation": "gain corporation",
  "royal": "royal",
  "aqua mall/emanuel": "Aqua Mall/Emanuel",
  "50": "50",
  "lower body tigers/musozo": "Lower body Tigers/Musozo",
  "hmmm": "Hmmm",
  "silk lab": "silk lab",
  "tits": "tits",
  "z-men": "Z-Men",
  "jump": "jump",
  "collar/musouzo": "Collar/Musouzo",
  "peters max": "Peters Max",
  "thinking about spring.com": "Thinking about Spring.com",
  "h.m.p dorama": "H.m.p Dorama",
  "firststar": "Firststar",
  "ebisu-san/musozo": "Ebisu-san/Musozo",
  "sadie bill now!": "Sadie Bill Now!",
  "m man paradise": "M Man Paradise",
  "dahlia": "dahlia",
  "d☆collection": "D☆Collection",
  "penipeni world/musozo": "Penipeni World/Musozo",
  "my amateur": "my amateur",
  "mako bank": "Mako Bank",
  "crane": "crane",
  "i love you": "I love you",
  "document de saddle": "Document De Saddle",
  "apricot/musozo": "Apricot/Musozo",
  "gets!!": "Gets!!",
  "reiwashi": "Reiwashi",
  "muteki": "Muteki",
  "mugenentertainment": "MugenEntertainment",
  "maizuma": "Maizuma",
  "perongelion": "Perongelion",
  "orstuck software sales": "Orstuck software sales",
  "sojisha/musozo": "Sojisha/Musozo",
  "triple h": "triple h",
  "i would have": "I would have",
  "tokyo special": "tokyo special",
  "less than": "less than",
  "takeaway/mature swastika": "Takeaway/Mature Swastika",
  "dog/delusion": "dog/delusion",
  "fine pictures": "fine pictures",
  "media station": "media station",
  "real works": "real works",
  "black ship": "black ship",
  "fetish eyes": "fetish eyes",
  "lahaina tokai": "Lahaina Tokai",
  "muchaburi tv": "Muchaburi TV",
  "skip jack products/delusion group": "Skip Jack Products/Delusion Group",
  "juku castle juku/emanuel": "Juku Castle Juku/Emanuel",
  "llanes": "Llanes",
  "gogo!off": "Gogo!Off",
  "nakajima kogyo": "Nakajima Kogyo",
  "document tv": "document tv",
  "i love my girlfriend": "i love my girlfriend",
  "ranmaru": "Ranmaru",
  "media brand": "media brand",
  "olstak photo": "olstak photo",
  "vi": "Vi",
  "babylon/musozo": "Babylon/Musozo",
  "lycopene/musouzoku": "Lycopene/Musouzoku",
  "studio teriyaki": "studio teriyaki",
  "cinema unit gas": "cinema unit gas",
  "another 1": "Another 1",
  "trance club": "trance club",
  "diy": "Diy",
  "director": "director",
  "mirage": "mirage",
  "queen road": "queen road",
  "sun": "sun",
  "weekender": "weekender",
  "spark vision": "spark vision",
  "eiten": "Eiten",
  "emperor musouzo": "Emperor Musouzo",
  "art mode": "art mode",
  "indy": "indy",
  "mature banks/mature swastika": "Mature Banks/Mature Swastika",
  "apollo/musouzo": "Apollo/Musouzo",
  "around it": "around it",
  "hipgnosis lab / mousouzoku": "Hipgnosis Lab / Mousouzoku",
  "gallop": "gallop",
  "erotica": "erotica",
  "green apple": "green apple",
  "cinema": "Cinema",
  "rabbit/musou zoku": "Rabbit/Musou Zoku",
  "dispatched labor.com": "Dispatched Labor.com",
  "hardman/delusion group table": "Hardman/Delusion Group Table",
  "mrs. leisure/emmanuel": "Mrs. Leisure/Emmanuel",
  "man man land": "Man Man Land",
  "sanwa publishing": "Sanwa Publishing",
  "marx": "Marx",
  "catwalk": "catwalk",
  "post market amateur itte q": "Post Market Amateur Itte Q",
  "village ch": "Village Ch",
  "amateur hoihoi/musouzoku": "Amateur Hoihoi/Musouzoku",
  "amateur hoi hoi z": "Amateur Hoi Hoi Z",
  "soft blue sky": "soft blue sky",
  "opera": "opera",
  "traitor/delusion": "traitor/delusion",
  "ntr.net": "Ntr.net",
  "it's thursday! - -everyone gathered! - -!!": "It's Thursday! - -Everyone gathered! - -!!",
  "mbm": "Mbm",
  "bungee entertainment": "bungee entertainment",
  "olga": "olga",
  "go go's black/musozo": "Go Go's Black/Musozo",
  "white perfect amateur": "white perfect amateur",
  "tokiwa video": "tokiwa video",
  "big the meat road/musouzo": "Big the Meat Road/Musouzo",
  "cross": "cross",
  "youth fiction": "youth fiction",
  "one time": "one time",
  "scotch": "scotch",
  "sagawa express": "Sagawa Express",
  "of": "of",
  "mature private/mature swastika": "Mature Private/Mature Swastika",
  "annex (speechless)/paranoia family": "Annex (Speechless)/Paranoia Family",
  "this is it! - -amateur": "This is it! - -Amateur",
  "red hot collection": "red hot collection",
  "kalimantan": "kalimantan",
  "diego": "Diego",
  "ama tv": "Ama TV",
  "ancestral spirit label": "ancestral spirit label",
  "sky high entertainment": "sky high entertainment",
  "boston club": "boston club",
  "garden": "garden",
  "onion/musouzoku": "Onion/Musouzoku",
  "spartan/musozo": "Spartan/Musozo",
  "infinite entertainment": "infinite entertainment",
  "hhh": "Hhh",
  "unusual company": "unusual company",
  "innocent/musozo": "Innocent/Musozo",
  "flowers and honey": "flowers and honey",
  "shipping oysters": "Shipping oysters",
  "olstuck software": "Olstuck software",
  "gem": "gem",
  "hime.style": "Hime.style",
  "goonies": "goonies",
  "one load": "one load",
  "gentleman/musozo": "Gentleman/Musozo",
  "micaela": "Micaela",
  "nishi-shinjuku massage motoura": "Nishi-Shinjuku Massage Motoura",
  "responsible for": "Responsible for",
  "chilling girl/musouzoku": "Chilling girl/Musouzoku",
  "hypnosis rash": "hypnosis rash",
  "sexual circumstances of doki girls now": "Sexual circumstances of Doki Girls now",
  "malay international": "malay international",
  "global media annex": "Global Media Annex",
  "luna shunkasha": "Luna Shunkasha",
  "super rare amateur": "super rare amateur",
  "1113 workshop/delusion family": "1113 Workshop/Delusion Family",
  "mature college/mature women swastika": "mature college/mature women swastika",
  "#only amateurs won": "#Only amateurs won",
  "supermodel media": "supermodel media",
  "1059.tokyo": "1059.Tokyo",
  "amateur 39": "amateur 39",
  "studioi's/delusional family": "Studioi's/delusional family",
  "superlative": "superlative",
  "yellow/musouzoku": "Yellow/Musouzoku",
  "koala vr": "Koala Vr",
  "natural girl": "natural girl",
  "bermuda": "bermuda",
  "nagoya or enko": "Nagoya or Enko",
  "fareno tube": "Fareno tube",
  "criminal": "criminal",
  "new century literary arts association": "New Century Literary Arts Association",
  "all japan kameko cooperative association/musozo": "All Japan Kameko Cooperative Association/Musozo",
  "three top publishing": "three top publishing",
  "tuna products": "tuna products",
  "teamzero": "Teamzero",
  "chunfengyuan": "Chunfengyuan",
  "e★married woman dx": "E★Married woman Dx",
  "shibuya promotion": "Shibuya promotion",
  "forbidden fruit/delusion group": "Forbidden Fruit/Delusion Group",
  "ion i want to sleep with a good woman": "Ion I want to sleep with a good woman",
  "wet pot/delusional family": "Wet pot/delusional family",
  "material": "material",
  "kaguyahime": "Kaguyahime",
  "dynamite enterprise": "dynamite enterprise",
  "ed": "Ed",
  "good": "good",
  "space planning": "space planning",
  "ministry activities": "Ministry activities",
  "warm/musousezoku": "Warm/Musousezoku",
  "e★nampa dx": "E★Nampa Dx",
  "halentino/delusional family": "Halentino/delusional family",
  "sparkling wife": "sparkling wife",
  "oriental dream": "oriental dream",
  "zetton": "Zetton",
  "imagine": "imagine",
  "premium milf/emanuel": "Premium MILF/Emanuel",
  "fetish box/paranoia": "fetish box/paranoia",
  "scoop": "scoop",
  "ripe warehouse/emanuel": "Ripe Warehouse/Emanuel",
  "future": "future",
  "invisibility": "Invisibility",
  "brill (jade)": "Brill (jade)",
  "&ribbon": "&ribbon",
  "kamata video": "Kamata Video",
  "samurai porn": "samurai porn",
  "beautiful young publisher": "beautiful young publisher",
  "amateur participation variety": "Amateur participation variety",
  "amateur box/delusion family": "Amateur Box/Delusion Family",
  "kunka": "Kunka",
  "play entertainment": "play entertainment",
  "vuwan vr": "Vuwan Vr",
  "ash spider": "ash spider",
  "influence": "Influence",
  "suddenly erotic": "Suddenly erotic",
  "new sekai / mousouzoku": "New Sekai / Mousouzoku",
  "dream room": "dream room",
  "soooo": "Soooo",
  "dolphin/emanuel": "Dolphin/Emanuel",
  "amateur hoi hoi power": "amateur hoi hoi power",
  "masterpiece porn": "masterpiece porn",
  "with you who have big breasts.": "With you who have big breasts.",
  "goodbye - cherry boy": "Goodbye - Cherry Boy",
  "starparadise": "Starparadise",
  "paco pacomama": "Paco Pacomama",
  "candy": "candy",
  "catcheye": "Catcheye",
  "sasuke": "Sasuke",
  "oguma/musozo": "Oguma/Musozo",
  "colorful": "Colorful",
  "milk and mother/emanuel": "Milk and Mother/Emanuel",
  "bimbo legend": "bimbo legend",
  "black＆black": "Black＆Black",
  "gachinko": "Gachinko",
  "laforet girl": "laforet girl",
  "women's company/emanuel": "Women's Company/Emanuel",
  "despair eros/musozo": "Despair Eros/Musozo",
  "amateur shibata rokukan": "Amateur Shibata Rokukan",
  "sex machine": "sex machine",
  "sun and salt": "sun and salt",
  "throbbing time": "throbbing time",
  "pinkyrush": "Pinkyrush",
  "cyber ​​rasputin": "Cyber ​​Rasputin",
  "bazooka": "bazooka",
  "koreko/musou zoku": "Koreko/Musou Zoku",
  "precious beauty": "precious beauty",
  "illegal/musozo": "Illegal/Musozo",
  "nctr": "Nctr",
  "hybrid image/delusional family": "Hybrid image/delusional family",
  "homemade": "homemade",
  "face": "face",
  "cp idyllic/delusional family": "Cp idyllic/delusional family",
  "shiroto yahoo!": "Shiroto Yahoo!",
  "shiroto echichi.ch": "Shiroto Echichi.ch",
  "operation doba doba/emanuel": "Operation Doba Doba/Emanuel",
  "sky-high": "Sky-high",
  "mature woman painting company": "mature woman painting company",
  "iceman": "iceman",
  "cube": "Cube",
  "memoir publication": "memoir publication",
  "sister channel": "sister channel",
  "come come!": "Come come!",
  "rapone/musozo": "Rapone/Musozo",
  "rubbing paco saddle shooting uncle": "Rubbing paco saddle shooting uncle",
  "moderate": "moderate",
  "maiko pictures": "Maiko Pictures",
  "kowloon": "Kowloon",
  "asian eyes": "asian eyes",
  "vlog diary": "Vlog diary",
  "yuri ecchi/musozo": "Yuri Ecchi/Musozo",
  "cosdeluxe": "Cosdeluxe",
  "get up": "Get up",
  "lady hunter": "lady hunter",
  "izakaya monitoring": "Izakaya monitoring",
  "sanji's side dish": "Sanji's side dish",
  "new generation girls": "new generation girls",
  "funny amateur": "funny amateur",
  "sid": "Sid",
  "rare/musouzo": "Rare/Musouzo",
  "thick diner/delusion family": "Thick Diner/Delusion Family",
  "dirty soil -edo-": "Dirty soil -Edo-",
  "casanova": "Casanova",
  "pubic hair/delusion group": "Pubic hair/delusion group",
  "traitor": "traitor",
  "kmpvr-color-": "Kmpvr-Color-",
  "pistil": "pistil",
  "shadowwood ch": "Shadowwood Ch",
  "ulzzang amateur": "ulzzang amateur",
  "ion date now！ - -!!": "Ion Date Now！  - -!!",
  "arena entertainment": "arena entertainment",
  "tight": "tight",
  "amateur training": "Amateur training",
  "married woman skybridge": "married woman skybridge",
  "strongest attribute": "strongest attribute",
  "thank you so much": "Thank you so much",
  "upscale": "upscale",
  "bonita/musozo": "Bonita/Musozo",
  "amateur professional": "amateur professional",
  "today with that girl in the spear room": "Today with that girl in the spear room",
  "ups": "Ups",
  "patsukin amateur": "Patsukin amateur",
  "ziz": "Ziz",
  "and": "and",
  "boing": "Boing",
  "nanase": "Nanase",
  "s&m sniper": "S&M Sniper",
  "friday": "Friday",
  "oh, lewd/delusional group": "Oh, lewd/delusional group",
  "crystal vr": "crystal vr",
  "familiar/delusion": "familiar/delusion",
  "officek’s": "Officek’s",
  "otsuka floppy": "Otsuka Floppy",
  "made by tm": "Made by Tm",
  "kuroinu/delusion group": "Kuroinu/Delusion Group",
  "kuniyoshi": "Kuniyoshi",
  "crazy walker": "crazy walker",
  "auders japan": "Auders Japan",
  "g trip": "G trip",
  "beautiful glasses": "beautiful glasses",
  "amateur hoi hoi sweet!": "Amateur Hoi Hoi Sweet!",
  "avvr": "Avvr",
  "leverage amateur": "Leverage amateur",
  "pet shop/delusional family": "Pet shop/delusional family",
  "first appearance av": "First appearance Av",
  "freedom": "freedom",
  "gos": "Gos",
  "love ma * ko / mousouzoku": "Love Ma * Ko / Mousouzoku",
  "p-man": "P-Man",
  "teen’s candy": "Teen’s Candy",
  "breasts big beauty/musozo": "Breasts Big Beauty/Musozo",
  "backdrop": "backdrop",
  "shiroto channel": "Shiroto Channel",
  "i love amateurs and specialize in gonzo": "I love amateurs and specialize in gonzo",
  "ramakos/musozo": "Ramakos/Musozo",
  "soft faction/delusional family": "Soft faction/delusional family",
  "avscollector": "Avscollector",
  "chest heat amateur": "chest heat amateur",
  "rainy/delusional family": "Rainy/delusional family",
  "mountains and sky": "mountains and sky",
  "full sail": "full sail",
  "darumax/delusional family": "Darumax/delusional family",
  "kita ikebukuro boyer club": "Kita Ikebukuro Boyer Club",
  "soggy flix": "soggy flix",
  "j model": "J model",
  "ochano hydrogen research institute": "Ochano Hydrogen Research Institute",
  "gravity": "gravity",
  "you are planning": "you are planning",
  "sengo/emanuel": "Sengo/Emanuel",
  "amateur diary": "amateur diary",
  "barikawa": "Barikawa",
  "vega factory": "vega factory",
  "media art": "media art",
  "happiness holic": "happiness holic",
  "rainbow/musozo": "Rainbow/Musozo",
  "art video sm/musozoku": "Art Video Sm/Musozoku",
  "etiquette": "etiquette",
  "ladyboy/paranoia": "ladyboy/paranoia",
  "e○ko○1000 people": "E○ko○1000 people",
  "lavenus": "Lavenus",
  "kuki": "Kuki",
  "pacifier food": "Pacifier food",
  "intec co., ltd.": "INTEC Co., Ltd.",
  "erotic time pop!": "Erotic Time Pop!",
  "colored glasses/delusion group": "Colored Glasses/Delusion Group",
  "girl’sch": "Girl’sch",
  "goddess": "Goddess",
  "laurie's style": "laurie's style",
  "#amateur back account i like it a little intense": "#Amateur Back Account I like it a little intense",
  "thank you very much": "thank you very much",
  "tokanhamengers": "tokanhamengers",
  "over there": "Over there",
  "ticking livestock": "ticking livestock",
  "cow cow paradise/musouzo": "Cow Cow Paradise/Musouzo",
  "toramaru fetch": "Toramaru fetch",
  "olga black": "olga black",
  "amateur hoi hoi sh": "Amateur Hoi Hoi Sh",
  "doujin akiba circle": "Doujin Akiba Circle",
  "f-factory/delusional family": "F-Factory/delusional family",
  "juicy honey": "juicy honey",
  "llama": "llama",
  "japanese content distribution": "Japanese content distribution",
  "yokohama kamacho": "Yokohama Kamacho",
  "nihonbashi video": "nihonbashi video",
  "fresh gordon/musozo": "Fresh Gordon/Musozo",
  "lana entertainment": "Lana Entertainment",
  "enema": "enema",
  "niihao saikou / mousouzoku": "Niihao Saikou / Mousouzoku",
  "yellowmoon": "Yellowmoon",
  "tokyo247": "Tokyo247",
  "encourage research institute": "encourage research institute",
  "seven eight": "seven eight",
  "oh, lewd/hero": "Oh, lewd/hero",
  "adam shobo": "Adam Shobo",
  "task visual": "task visual",
  "enthusiastic planning": "enthusiastic planning",
  "kleshas / mousouzoku": "Kleshas / Mousouzoku",
  "dying army": "dying army",
  "moonshine/emanuel": "Moonshine/Emanuel",
  "spicy vr": "Spicy Vr",
  "amateur time/delusion group": "Amateur time/delusion group",
  "spyeye": "Spyeye",
  "shy plan": "shy plan",
  "chipii pechako/musozo": "Chipii Pechako/Musozo",
  "dandelion/musozo": "Dandelion/Musozo",
  "amateur maching ex/musou zoku": "Amateur Maching Ex/Musou Zoku",
  "salt and pepper": "salt and pepper",
  "voyeur team": "voyeur team",
  "the secret of ripe honey": "The secret of ripe honey",
  "p-project/delusional family": "P-Project/Delusional Family",
  "model diet": "model diet",
  "lover in tokyo": "lover in tokyo",
  "cream soda/delusional family": "Cream soda/delusional family",
  "hallyuch": "HallyuCh",
  "asia/delusion": "Asia/Delusion",
  "naughty amateur": "naughty amateur",
  "sideby": "sideby",
  "chen feilong": "Chen Feilong",
  "galdqn/paranoia": "Galdqn/Paranoia",
  "10 days of feelings": "10 days of feelings",
  "what": "what",
  "pick up saddle": "pick up saddle",
  "milky pudding♪": "Milky pudding♪",
  "saddle land": "saddle land",
  "somebody": "Somebody",
  "chinkos": "Chinkos",
  "raw shellfish": "raw shellfish",
  "pita bread girl": "pita bread girl",
  "s.p.c": "S.p.c",
  "kecharapachara/musouzoku": "Kecharapachara/Musouzoku",
  "silopaco": "Silopaco",
  "bamboo research": "Bamboo research",
  "aqua": "Aqua <Aqua>",
  "e-net frontier": "e-net frontier",
  "hideyoshi/emanuel": "Hideyoshi/Emanuel",
  "ripe/emanuel": "Ripe/Emanuel",
  "yariman★complaint": "Yariman★complaint",
  "commute faster": "commute faster",
  "men's lab": "men's lab",
  "next group": "next group",
  "ring tree": "ring tree",
  "personality director": "personality director",
  "uno": "Uno",
  "street corner shiko interview": "Street Corner Shiko Interview",
  "shark black": "shark black",
  "v＆rproduce": "V＆Rproduce",
  "mature women are difficult": "mature women are difficult",
  "bibid": "Bibid",
  "k * west": "K * West",
  "takiyama polyester/musozo": "Takiyama Polyester/Musozo",
  "buddha": "Buddha",
  "pien-chan": "Pien-chan",
  "catch": "catch",
  "ichigo ichigai/musozoku": "Ichigo Ichigai/Musozoku",
  "himegoto": "Himegoto",
  "slut lomon/musozo": "Slut Lomon/Musozo",
  "magic": "magic",
  "jam": "jam",
  "cream pie": "cream pie",
  "lower body tigers/fe underground": "Lower body Tigers/Fe underground",
  "nakamura family": "Nakamura family",
  "go! - - go! - - allowance": "go! - - go! - - Allowance",
  "brilliant jizz": "Brilliant Jizz",
  "prestige, prestige": "prestige, prestige",
  "mellowmoon": "Mellowmoon",
  "boy": "boy",
  "pacoed beautiful girl": "Pacoed beautiful girl",
  "slut heaven (beauty)": "Slut Heaven (Beauty)",
  "nile/musozo": "Nile/Musozo",
  "nobunaga/emanuel": "Nobunaga/Emanuel",
  "valkyria": "Valkyria",
  "saddle soko/delusion group": "Saddle Soko/Delusion Group",
  "gold bug/musozo": "Gold Bug/Musozo",
  "saddle log": "saddle log",
  "high scene": "high scene",
  "nukisashi league": "Nukisashi League",
  "exaltation": "Exaltation",
  "suddenly shiroto": "Suddenly Shiroto",
  "jukurić": "Jukurić",
  "ion/paranoia": "Ion/Paranoia",
  "sartre video publishing": "sartre video publishing",
  "four heavenly kings of ringe": "Four Heavenly Kings of Ringe",
  "diva/delusional family": "Diva/delusional family",
  "onanism club": "onanism club",
  "arousing": "Arousing",
  "pasta fruit": "pasta fruit",
  "s digital": "S digital",
  "yellowtail products": "yellowtail products",
  "new nakano theater": "New Nakano Theater",
  "muzzle": "muzzle",
  "perfect communication": "perfect communication",
  "child": "child",
  "private mask/delusional family": "Private mask/delusional family",
  "b hall/emanuel": "B Hall/Emanuel",
  "vr institute section 9": "Vr Institute Section 9",
  "genesis": "Genesis",
  "smart media production/paranoia": "Smart media production/paranoia",
  "mysterious/musozo": "Mysterious/Musozo",
  "p-box vr": "P-Box Vr",
  "climaxzipang": "Climaxzipang",
  "futube": "Futube",
  "tuna motoura": "Tuna Motoura",
  "amateur saddle jiro": "amateur saddle jiro",
  "cupid/paranoia": "Cupid/Paranoia",
  "highlight": "highlight",
  "afro film": "afro film",
  "cherries": "cherries",
  "daily payment": "daily payment",
  "what is an amateur?": "What is an amateur?",
  "poison banquet": "Poison banquet",
  "secret taxi driver": "secret taxi driver",
  "meat": "meat",
  "jumping emerald": "jumping emerald",
  "chest kyun cafe": "Chest Kyun Cafe",
  "emo girl.": "Emo girl.",
  "sparky/paranoia": "Sparky/Paranoia",
  "meatkyun paradise vr": "Meatkyun Paradise Vr",
  "passion 4c": "Passion 4C",
  "stage2media": "Stage2Media",
  "v.o.c": "V.o.c",
  "milky club": "milky club",
  "amateur natural water": "amateur natural water",
  "my feminine beauty": "my feminine beauty",
  "studio mfk": "Studio Mfk",
  "futabasha": "Futabasha",
  "i'll show you how to etch that amateur girl.": "I'll show you how to etch that amateur girl.",
  "maxing.vr": "Maxing.vr",
  "mugen 30": "Mugen 30",
  "ordinary woman": "ordinary woman",
  "h.m.pdorama": "H.m.pdorama",
  "ikeike sister": "Ikeike sister",
  "nakameguro black wife men's beauty salon": "Nakameguro black wife men's beauty salon",
  "wansko/musozoku": "Wansko/Musozoku",
  "call, amateur": "call, amateur",
  "fetishbox / paranoia": "Fetishbox / Paranoia",
  "guild": "guild",
  "underground fe": "Underground Fe",
  "gotanda mongoose": "Gotanda mongoose",
  "van associates": "van associates",
  "amateur tokyo h.s./busozou": "Amateur Tokyo H.s./Busozou",
  "s1no.1 style": "S1No.1 style",
  "tokyo love affair": "Tokyo love affair",
  "cupid": "cupid",
  "button": "button",
  "northkins/marygold": "Northkins/Marygold",
  "gross/emanuel": "Gross/Emanuel",
  "moodyz": "Moodyz",
  "gem box/delusion family": "Gem Box/Delusion Family",
  "amateur nandez!": "Amateur nandez!",
  "i'm going to qingkyo": "I'm going to Qingkyo",
  "wild one": "wild one",
  "open": "open",
  "amateur shy girl.": "Amateur shy girl.",
  "media market": "media market",
  "fs.knightsvisual": "Fs.knightsvisual",
  "sexual emperor souther": "Sexual Emperor Souther",
  "black sheep": "black sheep",
  "hot cream": "hot cream",
  "wife in heat at 14:00 on weekdays": "Wife in heat at 14:00 on weekdays",
  "first love": "first love",
  "mother's": "mother's",
  "devil's": "Devil's",
  "lucha libre": "lucha libre",
  "ice cream": "ice cream",
  "naked rhapsody": "naked rhapsody",
  "yellow": "yellow",
  "self-publishing/delusion group": "Self-publishing/delusion group",
  "spot": "spot",
  "highway star": "Highway Star",
  "blow special": "blow special",
  "shiroto pakkuncho!!": "Shiroto Pakkuncho!!",
  "#professionalwomen": "#Professionalwomen",
  "4d/emanuel": "4D/Emanuel",
  "i worship": "I worship",
  "wet tissue/delusion group": "Wet tissue/delusion group",
  "chichiki julie/musozoku": "Chichiki Julie/Musozoku",
  "kt factory": "Kt factory",
  "fa pro platinum": "Fa Pro Platinum",
  "amateur hoi hoi sweet": "Amateur Hoi Hoi Sweet",
  "silk club": "Silk club",
  "real vision/paranoia": "Real Vision/Paranoia",
  "e-dora!": "E-dora!",
  "black shadow": "Black Shadow",
  "chin chin vr": "Chin Chin Vr",
  "half-chan": "Half-chan",
  "shiroto orgy circle blade": "Shiroto orgy circle blade",
  "cardinality": "Cardinality",
  "pink puncher": "pink puncher",
  "mdma": "Mdma",
  "macaroni": "macaroni",
  "two bases": "two bases",
  "cmp": "Cmp",
  "kmpvr-aunt-": "Kmpvr-Aunt-",
  "geneisha": "Geneisha",
  "direct delivery from production area": "Direct delivery from production area",
  "bitch girl": "bitch girl",
  "strong stimulation": "strong stimulation",
  "seishunsha": "Seishunsha",
  "kobayashi industry": "kobayashi industry",
  "g-area": "G-Area",
  "school building": "school building",
  "shirotoguru/musouzoku": "Shirotoguru/Musouzoku",
  "tora tora tora": "Tora Tora Tora",
  "glay’z impact": "Glay’z Impact",
  "one generation": "one generation",
  "wonderful (one da full)": "Wonderful (One Da Full)",
  "shemale a la carte": "Shemale a la carte",
  "21st century fax": "21st century fax",
  "ambush hunter": "ambush hunter",
  "style art/delusion group": "Style art/delusion group",
  "magic mirror hard boiled": "magic mirror hard boiled",
  "sanji's side dish!": "Sanji's side dish!",
  "old man in meguro": "Old man in Meguro",
  "bonbon cherry/musozo": "Bonbon Cherry/Musozo",
  "crossing the married bridge. - -/emanuel": "Crossing the married bridge. - -/Emanuel",
  "core": "core",
  "pandeluxe": "pandeluxe",
  "office k's": "Office K's",
  "asmr japan": "Asmr Japan",
  "anna and hanako": "Anna and Hanako",
  "uganda": "uganda",
  "annan": "Annan",
  "minato women": "Minato women",
  "pacotter": "Pacotter",
  "our boy's daughter": "our boy's daughter",
  "freya": "Freya",
  "created by ixa": "Created by Ixa",
  "sixty-nine": "Sixty-nine",
  "spanky communication/delusion group": "Spanky Communication/Delusion Group",
  "delusion photo lab": "Delusion photo lab",
  "nampa heaven": "Nampa Heaven",
  "sparkling glitter": "Sparkling glitter",
  "bekkaku": "Bekkaku",
  "avs": "Avs",
  "mania zero": "Mania Zero",
  "cool entertainment": "cool entertainment",
  "jesus": "Jesus",
  "dream room animation": "dream room animation",
  "free": "free",
  "kamikaze": "Kamikaze",
  "okubo yankees": "Okubo Yankees",
  "dirty uniform": "dirty uniform",
  "tamaya (j)": "Tamaya (J)",
  "green and water": "green and water",
  "memoir publishingevolution": "Memoir Publishingevolution",
  "massa go go! - -!! - -/musousozoku": "Massa go go! - -!! - -/Musousozoku",
  "new gene": "new gene",
  "unbranded": "unbranded",
  "amateurs of the world": "amateurs of the world",
  "h-one": "H-One",
  "cameron g": "Cameron G",
  "robbery group b/delusion family": "Robbery Group B/Delusion Family",
  "#offpaco sns": "#Offpaco SNS",
  "style art": "style art",
  "vond/delusional family": "Vond/delusional family",
  "something": "something",
  "raki/delusional family": "Raki/delusional family",
  "gang": "gang",
  "brain trust company": "brain trust company",
  "blood of fe": "Blood of Fe",
  "drama porn": "drama porn",
  "beauty of flowers": "beauty of flowers",
  "dad activity pick up": "Dad activity pick up",
  "gravision": "Gravision",
  "j●research team teamk": "J●Research Team Teamk",
  "high heels": "high heels",
  "japanese art love library": "Japanese Art Love Library",
  "meat girl is excited♪": "Meat girl is excited♪",
  "hunts": "hunts",
  "platinum": "platinum",
  "hypnosis institute": "Hypnosis Institute",
  "doraero": "Doraero",
  "galdqn / hero": "Galdqn / Hero",
  "techno break": "Techno break",
  "aegean/musozo": "Aegean/Musozo",
  "dirty factory": "dirty factory",
  "niihao": "Niihao",
  "amateur knowledge": "Amateur knowledge",
  "piledriverz": "Piledriverz",
  "marygold": "Marygold",
  "turntable": "Turntable",
  "brill": "Brill",
  "spearaffi~♪": "Spearaffi~♪",
  "tokyo ol": "Tokyo Ol",
  "atlantis-h": "Atlantis-H",
  "v&r planning (maniac)": "V&R Planning (Maniac)",
  "infant lite/delusion family": "Infant Lite/Delusion Family",
  "bad star/musozo": "Bad Star/Musozo",
  "scream! vr": "Scream! Vr",
  "ao oni": "Ao Oni",
  "i got a star!": "I got a star!",
  "tipsy angel": "tipsy angel",
  "natalie bunko": "Natalie Bunko",
  "fit channel": "fit channel",
  "prompt red": "Prompt Red",
  "zucchini/zucchini": "Zucchini/Zucchini",
  "takeout/musozo": "Takeout/Musozo",
  "maizuma/musozo": "Maizuma/Musozo",
  "nitengo": "Nitengo",
  "world pg": "World Pg",
  "aqua wave": "aqua wave",
  "become addicted to! - - lewd sex friend dx/musozo": "Become addicted to! - - Lewd sex friend Dx/Musozo",
  "wap": "Wap",
  "amateur club": "amateur club",
  "vr fantasist": "VR Fantasist",
  "hypnosis research institute annex": "Hypnosis Research Institute Annex",
  "pandora/emanuel": "Pandora/Emanuel",
  "beauty ing": "Beauty Ing",
  "beauty of nature": "beauty of nature",
  "paco-chan.": "Paco-chan.",
  "molestic": "Molestic",
  "shiratoya": "Shiratoya",
  "set thinking": "set thinking",
  "support": "support",
  "sea ​​turtle": "sea ​​turtle",
  "old lady": "old lady",
  "michiru": "Michiru",
  "tomato": "tomato",
  "nangongfang": "Nangongfang",
  "projectdiamond": "Projectdiamond",
  "persuasion king": "persuasion king",
  "immediately saddle-chan": "Immediately Saddle-chan",
  "henry tsukamoto": "henry tsukamoto",
  "amateur doggy": "amateur doggy",
  "pakopakodan and happy friends": "Pakopakodan and happy friends",
  "irodori/musozoku": "Irodori/Musozoku",
  "ecstasy works": "ecstasy works",
  "namanama.net": "Namanama.net",
  "reiwa amateur legend": "Reiwa amateur legend",
  "others": "others",
  "peachy": "Peachy",
  "s-cubic": "S-Cubic",
  "redbabe": "Redbabe",
  "ion yoasobi": "Ion Yoasobi",
  "falcon": "falcon",
  "max-legend": "Max-Legend",
  "amedia/paranoia": "Amedia/Paranoia",
  "cutie": "cutie",
  "shikonuki x himrock": "Shikonuki x Himrock",
  "amateur": "Amateur",
  "tokio": "Tokio",
  "mania 9": "mania 9",
  "translation amateur": "Translation amateur",
  "buzz amateur": "buzz amateur",
  "whip": "whip",
  "mysticangellabel": "Mysticangellabel",
  "guerrilla": "guerrilla",
  "operation doba doba/hero": "Operation Doba Doba/Hero",
  "binihonpo": "Binihonpo",
  "glovefetish": "Glovefetish",
  "psychedelic puppet": "psychedelic puppet",
  "gaijin": "Gaijin",
  "# excavation survey ~ yarimoku-chan ssr on the way home": "# Excavation survey ~ Yarimoku-chan SSR on the way home",
  "my amateur z-plus": "My amateur Z-Plus",
  "bride in love": "bride in love",
  "ahegao-chan": "Ahegao-chan",
  "men’slab": "Men’slab",
  "amateur girl sexy liberation institute/delusion family": "Amateur Girl Sexy Liberation Institute/Delusion Family",
  "my girlfriend is a woman in heat anytime and anywhere": "My girlfriend is a woman in heat anytime and anywhere",
  "japan and miyabi bondage hall": "Japan and Miyabi bondage hall",
  "but": "but",
  "rash": "rash",
  "top secret files of private accommodation facility owners": "Top secret files of private accommodation facility owners",
  "ichiman onegai/musousozoku": "Ichiman Onegai/Musousozoku",
  "jps/paranoia": "Jps/paranoia",
  "tiger hall": "tiger hall",
  "more": "more",
  "empire": "empire",
  "rainbow/hero": "rainbow/hero",
  "slut complains": "Slut complains",
  "annex (speechless) / hero": "Annex (Speechless) / Hero",
  "whip pro": "whip pro",
  "jackpot system": "jackpot system",
  "got used to seeing": "got used to seeing",
  "vip": "Vip",
  "this is a little.": "This is a little.",
  "t-shirt": "T-shirt",
  "seven": "Seven",
  "down": "Down",
  "u・me soft": "U・Me Soft",
  "intecinc": "Intecinc",
  "redcat": "Redcat",
  "dream stage": "dream stage",
  "northkins": "Northkins",
  "gonzo net": "Gonzo Net",
};

const Map<String, String> _jvtNjavTags = <String, String>{
  "siro": "SIRO",
  "luxu": "LUXU",
  "200gana": "200GANA",
  "aczd": "ACZD",
  "ara": "ARA",
  "s-cute": "S-CUTE",
  "prestige premium": "PRESTIGE PREMIUM",
  "mrhp": "MRHP",
  "docp": "DOCP",
  "nnpj": "NNPJ",
  "fc2": "FC2",
  "heyzo": "HEYZO",
  "caribbeancom": "CARIBBEANCOM",
  "10musume": "10MUSUME",
  "pacopacomama": "PACOPACOMAMA",
  "c0930": "C0930",
  "h0930": "H0930",
  "h4610": "H4610",
};

const Map<String, String> _jvtBestJavPorn = <String, String>{
  "censored": "censored",
  "uncensored": "uncensored",
  "amateur": "amateur",
  "decensored": "decensored",
  "english sub": "censored/english-subtitle",
  "chinese sub": "chinese-subtitle",
  "sub indo": "subtitle-indonesia",
  "10musume": "uncensored/10musume",
  "1pondo": "uncensored/1pondo",
  "caribbeancom": "uncensored/caribbeancom",
  "chinese subtitle": "chinese-subtitle",
  "english subtitle": "censored/english-subtitle",
  "fc2 ppv": "uncensored/fc2-ppv",
  "heyzo": "uncensored/heyzo",
  "hitozuma": "hitozuma",
  "pacopacomama": "uncensored/pacopacomama",
  "subthai": "subthai",
  "subtitle indonesia": "subtitle-indonesia",
  "tokyo hot": "uncensored/tokyo-hot",
  "uncensored leaked": "decensored/uncensored-leaked",
};

const Map<String, String> _jvgCat = <String, String>{
  "subs": "english-subbed",
  "mr": "decensored",
  "amateur": "amateur",
  "iv": "idol",
  "4k": "4k",
  "fc2": "FC2",
  "uncensored": "jav-uncensored",
  "decensored": "decensored",
};

const Map<String, String> _jvgTag = <String, String>{
  "solowork": "solowork",
  "creampie": "creampie",
  "big tits": "big-tits",
  "amateur": "amateur",
  "married": "married",
  "beautiful girl": "beautiful-girl",
  "blowjob": "blowjob",
  "mature woman": "mature-woman",
  "slender": "slender",
  "slut": "slut",
  "pov": "pov",
  "3p": "3p",
  "boobs fetish": "boobs",
  "cuckold": "cuckold",
  "squirting": "squirting",
  "digital mosaic": "digital-mosaic",
  "schoolgirls": "schoolgirls",
  "cowgirl": "cowgirl",
  "drama": "drama",
  "titty fuck": "titty-fuck",
  "4hr": "4hr",
  "nasty": "nasty",
  "uncensored": "uncensored",
  "shaved": "shaved",
  "facials": "facials",
  "cosplay": "cosplay",
  "affair": "affair",
  "planning": "planning",
  "incest": "incest",
  "hardcore": "hardcore",
  "handjob": "handjob",
  "image video": "image-video",
  "older sister": "older-sister",
  "uniform": "uniform",
  "documentary": "documentary",
  "abuse": "abuse",
  "ol": "ol",
  "deep throat": "deep-throat",
  "huge butt": "huge-butt",
  "masturbation": "masturbation",
  "debut production": "debut-production",
  "humiliation": "humiliation",
  "omnibus": "omnibus",
  "kiss": "kiss",
  "other fetish": "other-fetish",
  "female college student": "female-college-student",
  "anal": "anal",
  "gal": "gal",
  "nampa": "nampa",
  "entertainer": "entertainer",
  "orgasm": "orgasm",
  "promiscuity": "promiscuity",
  "idol": "idol",
  "toy": "toy",
  "butt": "butt",
  "restraint": "restraint",
  "voyeur": "voyeur",
  "lesbian": "lesbian",
  "dirty words": "dirty-words",
  "massage": "massage",
  "sexy": "sexy",
  "original": "original",
  "erotic wear": "erotic-wear",
  "pantyhose": "pantyhose",
  "sister": "sister",
  "cum": "cum",
  "prostitutes": "prostitutes",
  "mature": "mature",
  "bukkake": "bukkake",
  "lotion": "lotion",
  "school uniform": "school-uniform",
  "cunnilingus": "cunnilingus",
  "mini": "mini",
  "rape": "rape",
  "female teacher": "female-teacher",
  "small tits": "tits",
  "teen": "girl",
  "risky mosaic": "risky-mosaic",
  "various professions": "various-professions",
  "outdoors": "outdoors",
  "training": "training",
  "beauty shop": "beauty-shop",
  "huge cocks": "huge-cock",
  "busty fetish": "busty-fetish",
  "mother": "mother",
  "urination": "urination",
  "bbw": "bbw",
  "nurse": "nurse",
  "hot spring": "hot-spring",
  "sweat": "sweat",
  "tall": "tall",
  "sm": "sm",
  "swimsuit": "swimsuit",
  "evil": "evil",
  "big butt": "big-butt",
  "submissive men": "submissive-men",
  "virgin man": "virgin-man",
  "electric massager": "electric-massager",
  "lingerie": "lingerie",
  "leg fetish": "leg-fetish",
  "glasses": "glasses",
  "cum in mouth": "cum-in-mouth",
  "young wife": "young-wife",
  "bride": "bride",
  "beautiful legs": "beautiful-legs",
  "lesbian kiss": "lesbian-kiss",
  "stepmother": "stepmother",
  "back": "back",
  "maid": "maid",
  "school swimsuit": "school-swimsuit",
  "raw": "raw",
  "drug": "drug",
  "gonzo": "gonzo",
  "finger fuck": "finger-fuck",
  "kimono": "kimono",
  "cute": "cute",
  "gangbang": "gangbang",
  "close up": "close-up",
  "facial": "facial",
  "transsexual": "transsexual",
  "footjob": "footjob",
  "underwear": "underwear",
  "vibe": "vibe",
  "facesitting": "facesitting",
  "submissive woman": "submissive-woman",
  "prank": "prank",
  "original collaboration": "original-collaboration",
  "cross dressing": "cross-dressing",
  "restraints": "restraints",
  "shibari": "shibari",
  "69": "69",
  "orgy": "orgy",
  "sailor suit": "sailor-suit",
  "confinement": "confinement",
  "molester": "molester",
  "big ass": "big-ass",
  "cum eating": "cum-eating",
  "bloomers": "bloomers",
  "female boss": "female-boss",
  "high definition": "high-definition",
  "bitch": "bitch",
  "av actress": "av-actress",
  "couple": "couple",
  "black actor": "black-actor",
  "mourning": "mourning",
  "impromptu sex": "impromptu-sex",
  "fetish": "fetish",
  "fair skin": "fair-skin",
  "ntr": "ntr",
  "beautiful butt": "beautiful-butt",
  "nice tits": "nice-tits",
  "white actress": "white-actress",
  "shotacon": "shotacon",
  "female investigator": "female-investigator",
  "mini skirt": "mini-skirt",
  "multiple story": "multiple-story",
  "bath": "bath",
  "soapland": "soapland",
  "vibrator": "vibrator",
  "enema": "enema",
  "sun tan": "sun-tan",
  "love": "love",
  "personal shooting": "personal-shooting",
  "tutor": "tutor",
  "dirty talk": "dirty-talk",
  "pornography": "pornography",
  "date": "date",
  "bondage": "bondage",
  "stewardess": "stewardess",
  "user submission": "user-submission",
  "fan appreciation": "fan-appreciation",
  "sport": "sport",
  "piss drinking": "piss-drinking",
  "delusion": "delusion",
  "elder male": "elder-male",
  "virgin": "virgin",
  "male squirting": "male-squirting",
  "bunny girl": "bunny-girl",
  "old friend": "childhood-friend",
  "special effects": "special-effects",
  "secretary": "secretary",
  "first person": "first-person",
  "widow": "widow",
  "hypnosis": "hypnosis",
  "have boyfriend": "have-boyfriend",
  "leotard": "leotard",
  "anchorwoman": "anchorwoman",
  "m-girl": "m-girl",
  "conceived": "conceived",
  "m-man": "m-man",
  "adultery": "adultery",
  "no": "no",
  "shaved pussy": "shaved-pussy",
  "cheating": "cheating",
  "subordinates / colleagues": "subordinates-colleagues",
  "exclusive distribution": "exclusive-distribution",
  "female dominant": "female-dominant",
  "female doctor": "female-doctor",
  "dildo": "dildo",
  "shame": "shame",
  "exposure": "exposure",
  "long boots": "long-boots",
  "pickup": "pickup",
  "ass": "ass",
  "jd": "jd",
  "miss": "miss",
  "no bra": "no-bra",
  "athlete": "athlete",
  "breast milk": "breast-milk",
  "for women": "for-women",
  "cervix": "cervix",
  "muscle": "muscle",
  "bareback": "bareback",
  "nipples": "nipples",
  "instructor": "instructor",
  "fingering": "fingering",
  "masturbation support": "masturbation-support",
  "dead drunk": "dead-drunk",
  "travel": "travel",
  "action": "action",
  "model": "model",
  "race queen": "race-queen",
  "business attire": "business-attire",
  "hotel": "hotel",
  "tsundere": "tsundere",
  "drinking party": "drinking-party",
  "landlady": "landlady",
  "car sex": "car-sex",
  "foreign objects": "foreign-objects",
  "rolling back eyes / fainting": "rolling-back-eyes-fainting",
  "internal ejaculation": "internal-ejaculation",
  "immediate oral": "immediate-oral",
  "masturbator": "masturbator",
  "edgeplay": "edgeplay",
  "fellatio": "fellatio",
  "adopted daughter": "adopted-daughter",
  "kissing": "kissing",
  "time stop": "time-stop",
  "fantasy": "fantasy",
  "innocent": "innocent",
  "lotion oil": "lotion-oil",
  "fighting action": "fighting-action",
  "cumshots": "cumshots",
  "aunt": "aunt",
  "t*rture": "trture",
  "dance": "dance",
  "spanking": "spanking",
  "egg vibrator": "egg-vibrator",
  "lubricant": "lubricant",
  "av open": "av-open",
  "female warrior": "female-warrior",
  "hospital / clinic": "hospital-clinic",
  "petite": "petite",
  "club activities / manager": "club-activities-manager",
  "f cup": "f-cup",
  "toys": "toys",
  "hostess": "hostess",
  "knee socks": "knee-socks",
  "raw sex": "raw-sex",
  "voyeurism": "voyeurism",
  "chubby": "chubby",
  "big cock": "big-cock",
  "married woman": "married-woman",
  "unshaved": "unshaved",
  "fisting": "fisting",
  "school-themed": "school-themed",
  "doggy style": "doggy-style",
  "reversed role": "reversed-role",
  "premature ejaculation": "premature-ejaculation",
  "paipan": "paipan",
  "reserved role": "reserved-role",
  "panty flash": "panty-flash",
  "body conscious": "body-conscious",
  "yukata": "yukata",
  "doll": "doll",
  "oversea import": "oversea-import",
  "how to": "how-to",
  "delusion tribe": "delusion-tribe",
  "sailor uniform": "sailor-uniform",
  "naked apron": "naked-apron",
  "vomit": "vomit",
  "sex toys": "sex-toys",
  "pubic hair": "pubic-hair",
  "shower": "shower",
  "swingers": "swingers",
  "tit fuck": "tit-fuck",
  "insult": "insult",
  "real": "real",
  "catgirl": "catgirl",
  "vr": "vr",
  "other asian": "other-asian",
  "flexible": "flexible",
  "swallowing": "swallowing",
  "delivery table": "delivery-table",
  "no undies": "no-undies",
  "breast peeker": "breast-peeker",
  "transformed heroine": "transformed-heroine",
  "hot girl": "hot-girl",
  "eatpussy": "eatpussy",
  "full service": "full-service",
  "cruel expression": "cruel-expression",
  "waitress": "waitress",
  "tickling": "tickling",
  "gym clothes": "gym-clothes",
  "nose hook": "nose-hook",
  "beautiful woman": "beautiful-woman",
  "pure": "pure",
  "deepthroat": "deepthroat",
  "beautiful skin": "beautiful-skin",
  "ai-generated works": "ai-generated-works",
  "vacuum": "vacuum",
  "booth girl": "booth-girl",
  "mistress": "mistress",
  "fellatio q": "fellatio-q",
  "huge dick - large dick": "huge-dick-large-dick",
  "other fetishes": "other-fetishes",
  "futanari": "futanari",
  "pregnant woman": "pregnant-woman",
  "school stuff": "school-stuff",
  "oil": "oil",
  "plump": "plump",
  "pervert": "pervert",
  "sex conversion / feminized": "sex-conversion-feminized",
  "idol & celebrity": "idol-celebrity",
  "speculum": "speculum",
  "mom friends": "mom-friends",
  "celebrity": "celebrity",
  "slave": "slave",
  "cheongsam": "cheongsam",
  "masochist": "masochist",
  "masked": "masked",
  "receptionist": "receptionist",
  "foot fetish": "foot-fetish",
  "gokkun": "gokkun",
  "look-alike": "look-alike",
  "otaku": "otaku",
  "loose socks": "loose-socks",
  "nude": "nude",
  "anime characters": "anime-characters",
  "pregnant": "pregnant",
  "small boobs": "small-boobs",
  "plural": "plural",
  "pajama": "pajama",
  "yoga": "yoga",
  "blazer": "blazer",
  "others": "others",
  "erotic massage": "erotic-massage",
  "cheerleader": "cheerleader",
  "girl gacha": "girl-gacha",
  "waist": "waist",
  "japanese bondage": "japanese-bondage",
  "aphrodisiac": "aphrodisiac",
  "fighters": "fighters",
  "d cup": "d-cup",
  "no mosaic": "no-mosaic",
  "cram school teacher": "cram-school-teacher",
  "threesome / foursome": "threesome-foursome",
  "candle": "candle",
  "suit": "suit",
  "missionary": "missionary",
  "tentacle": "tentacle",
  "delivery health": "delivery-health",
  "panty voyeur": "panty-voyeur",
  "other students": "other-students",
  "rare": "rare",
  "granny": "granny",
  "onahole": "onahole",
  "clothed sex": "clothed-sex",
  "voluptuous": "voluptuous",
  "works over four hours": "works-over-four-hours",
  "harem": "harem",
  "older woman": "older-woman",
  "mom on top": "mom-on-top",
  "flirting": "flirting",
  "netori": "netori",
  "best of 2025": "best-of-2025",
  "college student": "college-student",
  "toy t*rture": "toy-trture",
  "bus guide": "bus-guide",
  "interview": "interview",
  "dark system": "dark-system",
  "ponytail": "ponytail",
  "same-sex kissing": "same-sex-kissing",
  "ptm": "ptm",
  "fake penis": "fake-penis",
  "pregnancy": "pregnancy",
  "picking up girls": "picking-up-girls",
  "historical play": "historical-play",
  "gymnastics uniform": "gymnastics-uniform",
  "companion": "companion",
  "best of 2024": "best-of-2024",
  "female ninja": "female-ninja",
  "fat": "fat",
  "oil massage": "oil-massage",
  "priestess": "priestess",
  "impregnation": "impregnation",
  "3d": "3d",
  "breeding": "breeding",
  "best of 2023": "best-of-2023",
  "missionary position": "missionary-position",
  "gay": "gay",
  "sf": "sf",
  "round girl": "round-girl",
  "no moss": "no-moss",
  "experience confession": "experience-confession",
  "kiss kiss": "kiss-kiss",
  "bikini": "bikini",
  "outdoor": "outdoor",
  "best of 2021": "best-of-2021",
  "improve premature ejaculation": "improve-premature-ejaculation",
  "sensitive": "sensitive",
  "best of 2019": "best-of-2019",
  "lady": "lady",
  "horror": "horror",
  "best of 2020": "best-of-2020",
  "j": "j",
  "vtuber": "vtuber",
  "young lady": "young-lady",
  "best of 2018": "best-of-2018",
  "best of 2017": "best-of-2017",
  "c student": "c-student",
  "cfnm": "cfnm",
  "neglect": "neglect",
  "men's esthetic girl": "mens-esthetic-girl",
  "best of 2022": "best-of-2022",
  "men's esthetic": "mens-esthetic",
  "2 ejaculations": "2-ejaculations",
  "therapist": "therapist",
  "av open 2014 middleweight": "av-open-2014-middleweight",
  "asmr": "asmr",
  "reprinted edition": "reprinted-edition",
  "fetish clan": "fetish-clan",
  "rayya": "rayya",
  "sold out": "sold-out",
  "bathroom": "bathroom",
  "romance": "romance",
  "best of 2016": "best-of-2016",
  "beautiful pussy": "beautiful-pussy",
  "hostesses": "hostesses",
  "home": "home",
  "physical education": "physical-education",
  "female streamer": "female-streamer",
  "office lady": "office-lady",
  "teacher": "teacher",
  "super short skirt": "super-short-skirt",
  "wife": "wife",
  "schoolgirl": "schoolgirl",
  "housewife": "housewife",
  "anal penetration": "anal-penetration",
  "young": "young",
  "taiwan": "taiwan",
  "coarse hair": "coarse-hair",
  "g-cup": "g-cup",
  "boob job": "boob-job",
  "only a few left": "only-a-few-left",
  "around 40": "around-40",
  "tanned beauty": "tanned-beauty",
  "nun": "nun",
  "faux-skinned": "faux-skinned",
  "eyeness": "eyeness",
  "clit t*rture": "clit-trture",
  "daughter": "daughter",
  "serious cosplay": "serious-cosplay",
  "school": "school",
  "photo taken with smartphone": "photo-taken-with-smartphone",
  "other": "other",
  "first time": "first-time",
  "slutty": "slutty",
  "milf": "milf",
  "facial ejaculation": "facial-ejaculation",
  "while stocks last": "while-stocks-last",
  "nymphomaniac": "nymphomaniac",
  "bodysuit": "bodysuit",
  "penis caretaker": "penis-caretaker",
  "huge tits": "huge-tits",
  "private": "private",
  "girl cosplay": "girl-cosplay",
  "female university student": "female-university-student",
  "princess": "princess",
  "pussy": "pussy",
  "cusco": "cusco",
  "internet cafe": "internet-cafe",
  "blonde": "blonde",
  "realistic": "realistic",
  "sexy lingerie": "sexy-lingerie",
  "nude apron": "nude-apron",
  "40 years old": "40-years-old",
  "resale": "resale",
  "magic gal": "magic-gal",
  "pet walk": "pet-walk",
  "taiwan model": "taiwan-model",
  "us/eu porn": "us-eu-porn",
  "gag · comedy": "gag-%c2%b7-comedy",
  "anal fuck": "anal-fuck",
  "30 years old": "30-years-old",
  "blog": "blog",
  "beauty salon": "beauty-salon",
  "man squirting": "man-squirting",
  "blow": "blow",
  "pick up": "pick-up",
  "age difference": "age-difference",
  "falling for pleasure": "falling-for-pleasure",
  "titfuck ejaculation": "titfuck-ejaculation",
  "intimate": "intimate",
  "misfire": "misfire",
  "younger man": "younger-man",
  "showgirl": "showgirl",
  "double blowjob": "double-blowjob",
  "charm": "charm",
  "has boyfriend": "has-boyfriend",
  "featured creampie": "featured-creampie",
  "first shoot": "first-shoot",
  "early ejaculation": "early-ejaculation",
  "original one-shot uncut individual shooting": "original-one-shot-uncut-individual-shooting",
  "raw change of clothes": "raw-change-of-clothes",
  "semen": "semen",
  "featured actress": "featured-actress",
  "variety": "variety",
  "av open 2018 maniac fetish category": "av-open-2018-maniac-fetish-category",
  "hyper-girimoza": "hyper-girimoza",
  "virginity": "virginity",
  "bubble socks": "bubble-socks",
  "over 16 hours": "over-16-hours",
  "testicle licking": "testicle-licking",
  "censored": "censored",
  "double penetration": "double-penetration",
  "face sitting": "face-sitting",
  "av open 2016 milf/housewife dept.": "av-open-2016-milf-housewife-dept",
  "vacuum blowjob": "vacuum-blowjob",
  "serious": "serious",
  "pantyhose/tights": "pantyhose-tights",
  "panty shot": "panty-shot",
  "cum between tits": "cum-between-tits",
  "miniskirt": "miniskirt",
  "shemale": "shemale",
  "av open 2016 housewife & mature women category": "av-open-2016-housewife-mature-women-category",
  "nursing": "nursing",
  "heroine": "heroine",
  "l**i": "li",
  "drenched in sweat": "drenched-in-sweat",
  "newhalf": "newhalf",
  "french kiss": "french-kiss",
  "indies": "indies",
  "beautiful witch": "beautiful-witch",
  "armpits": "armpits",
  "ejaculation": "ejaculation",
  "4p": "4p",
  "bonus": "bonus",
  "close contact": "close-contact",
  "fc2 pay per view": "fc2-pay-per-view",
  "cheating wife": "cheating-wife",
  "loli": "girl",
  "hentai collab": "original-collaboration",
  "butt fetish": "butt",
  "debuts": "debut-production",
  "asia/delusion": "delusion",
  "familiar/delusion": "delusion",
  "r.a.p.e": "rape",
};


/// JAV category lane (old app jvhLoad/jvtPage/jvgFetch): a picked
/// category/tag loads each website's OWN tag/category/genre page
/// (SupJav /tag/, JavGG /genre/, nJAV /en/genre|tags/,
/// BestJavPorn /category/, JavGuru /category|tag/), never a
/// text search for the tag word — search returned title-substring
/// junk (SUBS -> every title containing "Subs", phone
/// 2026-12-26). Slug dictionaries are the old build-115 JVT_D /
/// JVG_CAT / JVG_TG verbatim. Sites with no old tag route
/// (MissAV/Javtiful/JavMost/KissJav/JavHD/JavSeen, and JAV GIGA
/// whose /categories/<slug>/ now 404s on javgiga.icu) do not
/// search in category mode; their videos still come from the
/// catalogue alias list in the hub. Multi-pick = intersection
/// (old jvtMulti/jvgFetchTags): only videos on every picked
/// tag page of that site seat.
String _jvtNk(String s) => s.trim().toLowerCase();

String? _jvtFind(Map<String, String> dict, String name) {
  final String a = _jvtNk(name);
  if (a.isEmpty) return null;
  for (final String k in <String>[
    a,
    a.replaceAll('-', ' '),
    a.replaceAll(' ', '-'),
    a.replaceAll('&', 'and'),
    if (a.endsWith('s')) a.substring(0, a.length - 1),
    '${a}s',
  ]) {
    final String? v = dict[k];
    if (v != null) return v;
  }
  return null;
}

/// Old jvtUrl/jvgPath for one tag name; '' = this site has no
/// tag page for it (never fall back to search in category mode).
String _categoryUrl(AdultSite site, String name, int page) {
  final String p = page > 1 ? 'page/$page/' : '';
  switch (site.id) {
    case 'supjav':
      final String? s = _jvtFind(_jvtSupjav, name);
      return s == null
          ? ''
          : '${site.base}/tag/$s${page > 1 ? '/page/$page' : ''}';
    case 'javgg':
      final String? s = _jvtFind(_jvtJavgg, name);
      return s == null ? '' : '${site.base}/genre/$s/$p';
    case 'njav':
      final String? g = _jvtFind(_jvtNjav, name);
      if (g != null) {
        return '${site.base}/en/genre/${Uri.encodeComponent(g)}'
            '${page > 1 ? '?page=$page' : ''}';
      }
      final String? t = _jvtFind(_jvtNjavTags, name);
      return t == null
          ? ''
          : '${site.base}/en/tags/${Uri.encodeComponent(t)}'
              '${page > 1 ? '?page=$page' : ''}';
    case 'bestjavporn':
      final String? s = _jvtFind(_jvtBestJavPorn, name);
      return s == null ? '' : '${site.base}/category/$s/$p';
    case 'javguru':
      final String a = _jvtNk(name);
      if (a == 'jav') return '${site.base}/category/jav/$p';
      final String? c = _jvgCat[a];
      if (c != null) return '${site.base}/category/$c/$p';
      final String? t = _jvgTag[a] ??
          (a.replaceAll(RegExp(r'[^a-z0-9]+'), '-')
              .replaceAll(RegExp(r'^-+|-+$'), ''));
      return (t == null || t.isEmpty) ? '' : '${site.base}/tag/$t/$p';
    default:
      return '';
  }
}

Future<(List<JavItem>, bool, bool)> _categoryPage(
    AdultSite site, String url) async {
  AdultFetchResult r = await adultGet(url, timeoutSec: 8);
  List<JavItem> items = r.ok && !r.blocked
      ? await parseListingBg(r.body, site, r.url, limit: 80)
      : <JavItem>[];
  bool reachable = r.ok && !r.blocked;
  bool blocked = r.blocked;
  // SupJav only: numeric ".posts" cards or nothing, and render
  // on any empty answer (200 shell included), same as search.
  if (site.id == 'supjav') {
    items = r.ok && !r.blocked
        ? _supjavCards(r.body, site, limit: 80)
        : <JavItem>[];
    if (items.isEmpty) reachable = false;
    if (_supjavWall(r.body)) blocked = true;
  }
  // Proven wall only: hidden browser (Verify jar), same rescue
  // as JAV browse/search. Cards prove reachability.
  if (items.isEmpty &&
      (site.id == 'supjav' || (blocked && !reachable))) {
    final String? hp = await nativeHiddenPage(url,
        waitFor: site.id == 'supjav' ? 'img.supjav.com' : 'video',
        timeoutSec: site.id == 'supjav' ? 15 : 10);
    if (hp != null && hp.isNotEmpty) {
      items = site.id == 'supjav'
          ? _supjavCards(hp, site, limit: 80)
          : await parseListingBg(hp, site, url, limit: 80);
      if (items.isNotEmpty) {
        reachable = true;
        blocked = false;
      }
    }
  }
  return (items, reachable, blocked);
}

/// Category/tag pages from the JAV sites that have them, in
/// parallel; onSite fires as each lands. [names] are the picked
/// canonical tags, [aliases] their merged variants (single-pick
/// slug lookup tries every variant, e.g. Uncensored -> MR).
Future<List<LiveSiteResult>> liveCategoryJav(List<String> names,
    {List<String> aliases = const <String>[],
    Set<String>? enabled,
    int page = 1,
    void Function(LiveSiteResult)? onSite}) async {
  final List<AdultSite> sites = javSites
      .where((AdultSite s) => enabled == null || enabled.contains(s.id))
      .toList();
  // SUBS is the hub chip name; the websites call it English
  // sub/subtitle (old njav dict) / english-subbed (JavGuru).
  final List<String> single = <String>[
    ...names,
    if (names.length == 1 && _jvtNk(names.first) == 'subs')
      ...<String>['english sub', 'english subtitle'],
    ...aliases,
  ];
  Future<LiveSiteResult> runSite(AdultSite site) async {
    List<JavItem> items = <JavItem>[];
    bool reachable = false;
    bool blocked = false;
    if (names.length <= 1) {
      // First variant with a real tag page on this site wins.
      String url = '';
      for (final String n in single) {
        url = _categoryUrl(site, n, page);
        if (url.isNotEmpty) break;
      }
      if (url.isNotEmpty) {
        final (List<JavItem> it, bool re, bool bl) =
            await _categoryPage(site, url);
        items = it;
        reachable = re;
        blocked = bl;
      }
    } else if (site.id == 'javguru') {
      // Old jvgUrlsTags: /tag/a+b/ (+ category_name filter).
      final List<String> tg = <String>[];
      final List<String> cat = <String>[];
      for (final String n in names) {
        final String a = _jvtNk(n);
        if (_jvgCat[a] != null) {
          cat.add(_jvgCat[a]!);
        } else {
          tg.add(_jvgTag[a] ??
              a.replaceAll(RegExp(r'[^a-z0-9]+'), '-')
                  .replaceAll(RegExp(r'^-+|-+$'), ''));
        }
      }
      final String p = page > 1 ? 'page/$page/' : '';
      final String url = tg.isNotEmpty
          ? '${site.base}/tag/${tg.join('+')}/$p'
              '${cat.isNotEmpty ? '?category_name=${cat.first}' : ''}'
          : '${site.base}/category/${cat.first}/$p';
      final (List<JavItem> it, bool re, bool bl) =
          await _categoryPage(site, url);
      items = it;
      reachable = re;
      blocked = bl;
    } else {
      // Old jvtMulti: fetch every picked tag page, keep only
      // videos present on all of them.
      final List<String> urls = <String>[
        for (final String n in names) _categoryUrl(site, n, page)
      ];
      if (urls.every((String u) => u.isNotEmpty)) {
        final List<(List<JavItem>, bool, bool)> pages =
            await Future.wait(<Future<(List<JavItem>, bool, bool)>>[
          for (final String u in urls) _categoryPage(site, u)
        ]);
        reachable = pages.any(((List<JavItem>, bool, bool) e) => e.$2);
        blocked = pages.every(((List<JavItem>, bool, bool) e) => e.$3);
        final List<Set<String>> urlSets = <Set<String>>[
          for (final (List<JavItem>, bool, bool) e in pages)
            e.$1.map((JavItem i) => i.url).toSet()
        ];
        items = pages.first.$1
            .where((JavItem i) =>
                urlSets.every((Set<String> s) => s.contains(i.url)))
            .toList();
      }
    }
    final LiveSiteResult r = LiveSiteResult(
        site, items, items.isEmpty && blocked && !reachable, false,
        reachable: reachable || items.isNotEmpty);
    if (onSite != null) onSite(r);
    return r;
  }

  // 4 lanes like live browse: category pages are heavy listings.
  final List<LiveSiteResult?> out =
      List<LiveSiteResult?>.filled(sites.length, null);
  int next = 0;
  Future<void> worker() async {
    while (next < sites.length) {
      final int k = next++;
      out[k] = await runSite(sites[k])
          .timeout(const Duration(seconds: 25),
              onTimeout: () =>
                  LiveSiteResult(sites[k], <JavItem>[], false, false));
    }
  }

  await Future.wait(<Future<void>>[for (int w = 0; w < 4; w++) worker()]);
  return out.cast<LiveSiteResult>();
}

/// Live browse (hub Latest, no query): every enabled JAV site's
/// latest listing (old jls paths) fetched in parallel, page by
/// page. The hub used to show catalogue only until a search was
/// typed, so no website was ever contacted on hub open and the
/// grid ended after the first catalogue slice. Blocked sites
/// surface Verify via LiveSiteResult.verify, never silently drop;
/// backup domains ride genericAdultList (main fail/empty only).
Future<List<LiveSiteResult>> liveBrowseJav(
    {Set<String>? enabled,
    int page = 1,
    void Function(LiveSiteResult)? onSite}) async {
  final List<AdultSite> sites = javSites
      .where((AdultSite s) => enabled == null || enabled.contains(s.id))
      .toList();
  // 4 at a time: all 12 at once piled network + parsing work onto the
  // hub while it was opening or scrolling.
  final List<LiveSiteResult?> out =
      List<LiveSiteResult?>.filled(sites.length, null);
  int next = 0;
  Future<void> worker() async {
    while (next < sites.length) {
      final int k = next++;
      final AdultSite s = sites[k];
      bool verify = false;
      // Hard cap per site like live search: one hung site held
      // _browseRunning (and hub refresh) hostage for minutes.
      final List<JavItem> items = await genericAdultList(s, '',
              page: page, onVerify: (AdultSite _) => verify = true)
          .timeout(
              // SupJav/MissAV: plain 8 s + render 11-15 s (+ mirror
              // legs) does not fit 20 s; others keep 20 s.
              Duration(
                  seconds:
                      (s.id == 'supjav' || s.id == 'missav') ? 32 : 20),
              onTimeout: () => <JavItem>[]);
      final LiveSiteResult r = LiveSiteResult(s, items, verify, false,
          reachable: items.isNotEmpty);
      out[k] = r;
      if (onSite != null) onSite(r);
    }
  }

  await Future.wait(<Future<void>>[for (int w = 0; w < 4; w++) worker()]);
  return out.cast<LiveSiteResult>();
}

/// Western search with the trailer filter: 0-3 min items are dropped,
/// EXCEPT PissVids/AnalVids where everything is kept.
Future<List<JavItem>> westernSearch(String query,
    {Set<String>? enabled,
    bool keepTrailers = false,
    int page = 1,
    void Function(AdultSite)? onVerify,
    void Function(List<JavItem>)? onItems}) async {
  final List<AdultSite> sites = westernSites
      .where((AdultSite s) => enabled == null || enabled.contains(s.id))
      .toList();
  final bool xmOn = enabled == null || enabled.contains('xmovies');
  // Bounded lanes, not all 14 at once: on Ruposh's VPN line the
  // 14 parallel search fetches saturated the pipe, most sites
  // hit their 6 s domain budget with nothing, and only the
  // fastest two (Eporner API + HQPorner) seated cards — the
  // rest looked missing (Show search DAP, 2026-12-25). Five
  // lanes keep every site's fetch fed; cards still land
  // progressively per site, return order stays site order.
  final List<List<JavItem>> all =
      List<List<JavItem>>.filled(sites.length, <JavItem>[]);
  final List<int> _westernRetry = <int>[];
  Future<void> runSite(int k, {bool retry = false}) async {
    final AdultSite s = sites[k];
    // xMovies catalogue rows (3677, proven embeds) ride in the
    // xMovies slot ahead of its live cards; live dup urls dedupe out.
    final Future<List<JavItem>> xm = s.id == 'xmovies' && xmOn && !retry
        ? xmSearch(query, page: page)
        : Future<List<JavItem>>.value(<JavItem>[]);
    final LiveSiteResult r = await liveSearchSite(s, query, page: page);
    // A site that timed out / never answered (not reachable, no
    // proven block wall, no cards) gets ONE more try after the
    // first pass, when the pipe is free — timeout is not absence
    // and must not silently drop an ON site. A proven block
    // (verify) and a reachable empty answer are final.
    if (!retry &&
        r.items.isEmpty &&
        !r.reachable &&
        !r.verify &&
        (await xm).isEmpty) {
      _westernRetry.add(k);
      return;
    }
    // Blocked western sites surface Verify, never vanish —
    // except HQPorner/Porntrex: no Verify chip for either
    // (Ruposh; Porntrex never asks Verify, a slow/empty
    // answer is not a wall to solve). Its retry above and
    // the render rescue in liveSearchSite still run.
    // A site still empty+unreachable after its retry also
    // surfaces (timeout is not absence): the chip's recheck
    // is its second chance, not a silent drop.
    if (onVerify != null &&
        page <= 1 &&
        s.id != 'hqporner' &&
        s.id != 'porntrex' &&
        (r.verify ||
            (retry && r.items.isEmpty && !r.reachable))) {
      onVerify(s);
    }
    final List<JavItem> mine = <JavItem>[...await xm, ...r.items];
    all[k] = mine;
    // Progressive: each site's cards land as it answers (old spLoad
    // inserted per site); waiting for the slowest of 14 sites left
    // star profiles at 0 videos while results already existed.
    if (onItems != null && mine.isNotEmpty) {
      onItems(mine
          .where((JavItem it) =>
              keepTrailers ||
              it.site == 'pissvids' ||
              it.site == 'analvids' ||
              it.durationSec <= 0 ||
              it.durationSec > 180)
          .toList());
    }
  }

  int next = 0;
  Future<void> worker() async {
    while (next < sites.length) {
      await runSite(next++);
    }
  }

  await Future.wait(<Future<void>>[
    for (int w = 0; w < 5 && w < sites.length; w++) worker()
  ]);
  if (_westernRetry.isNotEmpty) {
    int rNext = 0;
    Future<void> retryWorker() async {
      while (rNext < _westernRetry.length) {
        await runSite(_westernRetry[rNext++], retry: true);
      }
    }

    await Future.wait(<Future<void>>[
      for (int w = 0; w < 3 && w < _westernRetry.length; w++)
        retryWorker()
    ]);
  }
  final List<JavItem> out = <JavItem>[];
  final Set<String> seenUrl = <String>{};
  for (final List<JavItem> list in all) {
    for (final JavItem it in list) {
      if (!seenUrl.add(it.url)) continue;
      final bool exempt = it.site == 'pissvids' || it.site == 'analvids';
      if (!keepTrailers &&
          !exempt &&
          it.durationSec > 0 &&
          it.durationSec <= 180) {
        continue; // trailer
      }
      out.add(it);
    }
  }
  return out;
}

/// Studio search rule order (FullPorn > xMovies > other adult).
/// Screens rebuild their progressive list in this order as each
/// site lands, so the rule holds at every moment, not only at
/// the end.
const List<String> studioSearchOrder = <String>[
  'fullporn',
  'xmovies',
  'pissvids',
  'analvids',
  'hqporner',
  'trexporn',
];

/// Studio search rule: adult-tag sites only (FullPorn > xMovies > other
/// adult), JAV-tag sites excluded. Source thumbnail only (parseListing).
/// Progressive (Part2/61): [onItems] fires per site as it lands —
/// Blacked sat on a blank spinner until the slowest of 6 sites
/// answered, then 8 FullPorn placeholder cards appeared at once
/// and their thumbnails only started then. The returned list is
/// unchanged: rule order, matched studio rows first.
Future<List<JavItem>> studioSearch(String studio,
    {Set<String>? enabled,
    int page = 1,
    void Function(AdultSite)? onVerify,
    void Function(String siteId, List<JavItem> items)? onItems}) async {
  String flat(String v) =>
      v.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();
  final String want = flat(studio);
  final List<String> tokens = want
      .split(' ')
      .where((String w) => w.length >= 3)
      .toList();
  bool matches(JavItem it) {
    final String hay = flat('${it.title} ${it.url}');
    if (want.isNotEmpty && hay.contains(want)) return true;
    if (tokens.isEmpty) return false;
    final int hit = tokens.where(hay.contains).length;
    return hit * 2 >= tokens.length;
  }

  // Dedupe + real title/poster only + matched studio rows first,
  // the rest behind them (xMovies catalogue rows carry the
  // studio in a field the card title/url may not repeat, so
  // dropping the tail lost real studio videos, while returning
  // it unsorted put wrong-studio rows first). Applied per site
  // for the progressive emit and once globally for the return.
  List<JavItem> shape(List<JavItem> raw) {
    final Set<String> seenUrl = <String>{};
    final List<JavItem> filtered = <JavItem>[
      for (final JavItem it in raw)
        if (seenUrl.add(it.url) &&
            cleanListingTitle(it.title, siteName: it.siteName)
                .isNotEmpty &&
            isRealPosterUrl(it.poster))
          it
    ];
    final List<JavItem> matched = filtered.where(matches).toList();
    if (matched.isEmpty) return filtered;
    final Set<String> matchedUrls =
        matched.map((JavItem e) => e.url).toSet();
    return <JavItem>[
      ...matched,
      for (final JavItem it in filtered)
        if (!matchedUrls.contains(it.url)) it,
    ];
  }

  // Parallel, results kept in rule order (FullPorn > xMovies > others):
  // sequential was up to 6 sites x backup domains of waiting.
  final List<AdultSite> sites = <AdultSite>[
    for (final String id in studioSearchOrder)
      if (enabled == null || enabled.contains(id))
        westernSites.firstWhere((AdultSite s) => s.id == id)
  ];
  // xMovies catalogue in its rule slot (FullPorn > xMovies > others):
  // studio-exact rows first inside xmSearch, proven embed servers.
  // Started now, not after the live sites: it is a local asset
  // read and its cards can paint while the sites are fetching.
  final Future<List<JavItem>> xmFuture =
      (enabled == null || enabled.contains('xmovies'))
          ? xmSearch(studio, page: page)
          : Future<List<JavItem>>.value(<JavItem>[]);
  if (onItems != null) {
    unawaited(xmFuture.then((List<JavItem> xm) {
      final List<JavItem> shaped = shape(xm);
      if (shaped.isNotEmpty) onItems('xmovies', shaped);
    }).catchError((Object _) {}));
  }
  final List<LiveSiteResult> results =
      await Future.wait(sites.map((AdultSite s) async {
    final LiveSiteResult r =
        await liveSearchSite(s, studio, page: page);
    if (r.verify && onVerify != null && page <= 1 && s.id != 'hqporner') {
      onVerify(s);
    }
    if (onItems != null) {
      final List<JavItem> shaped = shape(r.items);
      if (shaped.isNotEmpty) onItems(s.id, shaped);
    }
    return r;
  }));
  final List<JavItem> xm = await xmFuture;
  final List<JavItem> all = <JavItem>[
    for (int i = 0; i < results.length; i++) ...<JavItem>[
      if (results[i].site.id == 'xmovies') ...xm,
      ...results[i].items,
    ],
  ];
  return shape(all);
}

/// Adult Web Series search: ZMaal / Aagmaal / IsitMaal actually
/// fetched (old TB_SITES ow:1), parallel, Verify surfaced, page 2+
/// via each site's old pg pattern. Browse goes through
/// genericAdultList with webSeriesSites (GenericAdultScreen).
Future<List<JavItem>> webSeriesSearch(String query,
    {Set<String>? enabled,
    int page = 1,
    void Function(AdultSite)? onVerify,
    void Function(List<JavItem>)? onItems}) async {
  final List<AdultSite> sites = webSeriesSites
      .where((AdultSite s) => enabled == null || enabled.contains(s.id))
      .toList();
  final List<List<JavItem>> all = await Future.wait(
      sites.map((AdultSite s) async {
    List<JavItem> items;
    if (query.trim().isEmpty) {
      items = await genericAdultList(s, '',
          page: page, onVerify: page <= 1 ? onVerify : null);
    } else {
      final LiveSiteResult r = await liveSearchSite(s, query, page: page);
      items = r.items;
      // IsitMaal search answers 404 for every query and ZMaal search
      // can answer an empty template: a silent 0 from one of the 3
      // sites is not "not found". Scan its daily-new browse pages
      // and keep only title matches, so the site still contributes
      // real, current cards for this query.
      if (items.isEmpty && page <= 1) {
        final List<String> tokens = query
            .toLowerCase()
            .split(RegExp(r'[^a-z0-9]+'))
            .where((String w) => w.length >= 3)
            .toList();
        if (tokens.isNotEmpty) {
          final List<List<JavItem>> browse = await Future.wait(
              <Future<List<JavItem>>>[
            genericAdultList(s, '', page: 1),
            genericAdultList(s, '', page: 2),
          ]);
          final Set<String> seenB = <String>{};
          items = <JavItem>[
            for (final List<JavItem> l in browse)
              for (final JavItem it in l)
                if (seenB.add(it.url) &&
                    tokens.every(
                        '${it.title} ${it.url}'.toLowerCase().contains))
                  it,
          ];
        }
      }
      if (items.isEmpty && page <= 1 && onVerify != null) {
        // Blocked OR broken-search OR empty: surface Verify, never
        // silently drop one of only 3 web-series sites.
        onVerify(s);
      }
    }
    if (onItems != null && items.isNotEmpty) onItems(items);
    return items;
  }));
  final Set<String> seen = <String>{};
  return <JavItem>[
    for (final List<JavItem> l in all)
      for (final JavItem it in l)
        if (seen.add(it.url)) it,
  ];
}

// ----------------------------------------------------- xMovies catalogue
// Old xmLoad/xmCard/xmSearch: sitecat.js window.XMOVIES_B85 =
// B85+gzip JSON {v:[[slug,title,studio,cat,posterPath,embeds,date]],
// l:{studio logos}} — 3677 rows verified by decoding the asset.
// Embeds are proven servers (dood/mixdrop/... ranked old xm order);
// the title page stays the card url for Where-to-watch.
const Map<String, List<String>> _xmEmbed = <String, List<String>>{
  'turbo': <String>['https://turbovidhls.com/t/', 'TurboVid'],
  'vidhide': <String>['https://morencius.com/v/', 'VidHide'],
  'filemoon': <String>['https://filemoon.sx/e/', 'FileMoon'],
  'streamup': <String>['https://strmup.cc/', 'StreamUp'],
  'vidara': <String>['https://vidara.to/e/', 'Vidara'],
  'luluvid': <String>['https://luluvid.com/e/', 'LuluVid'],
  'firestream': <String>['https://firestream.to/e/', 'FireStream'],
  'vidstream': <String>['https://listeamed.net/e/', 'Vidstream'],
  'mixdrop': <String>['https://m1xdrop.bz/e/', 'Mixdrop'],
  'streamtape': <String>['https://streamtape.com/e/', 'Streamtape'],
  'dood': <String>['https://myvidplay.com/e/', 'Doodstream'],
};
// Website server order (live 2026-12-25 title pages): SR3
// Streamtape, SR4 Mixdrop, SR5 Dood. Streamtape only heads the
// queue with the REAL JS-built token (_xmStreamtapeReal); the
// static-div decoy token was why it never played. Dood last:
// myvidplay answers Cloudflare 'Just a moment' 403 to plain
// fetches, so it is the fallback, never the single kept source.
const Map<String, int> _xmRank = <String, int>{
  'streamtape': 0, 'mixdrop': 1, 'dood': 2, 'filemoon': 3,
  'vidhide': 4, 'vidara': 5, 'luluvid': 6, 'firestream': 7,
  'vidstream': 8, 'streamup': 9, 'turbo': 10,
};

List<dynamic> _parseXmAsset(String js) {
  try {
    final String enc = _extractB85(js, 'XMOVIES_B85');
    if (enc.isEmpty) return <dynamic>[];
    final List<int> raw = GZipCodec().decode(b85Decode(enc));
    final dynamic data = jsonDecode(utf8.decode(raw));
    if (data is Map && data['v'] is List) return data['v'] as List<dynamic>;
  } catch (e) {
    if (kDebugMode) debugPrint('xmovies catalogue parse failed: $e');
  }
  return <dynamic>[];
}

List<dynamic> _parseXmShards(List<Uint8List> shards) {
  final List<dynamic> out = <dynamic>[];
  for (final Uint8List bytes in shards) {
    final dynamic shard = dataDecodeJsonBytes(bytes);
    final dynamic v = shard is Map ? shard['v'] : shard;
    if (v is List) out.addAll(v);
  }
  return out;
}

class XmCatalogue {
  XmCatalogue._();
  static final XmCatalogue instance = XmCatalogue._();
  List<List<dynamic>> rows = <List<dynamic>>[];
  bool loaded = false;
  Future<void>? _future;

  Future<void> load() {
    if (loaded) return Future<void>.value();
    return _future ??= () async {
      try {
        // Paint-first: hot/cache rows seat, server pack swaps in
        // behind; legacy sitecat.js XMOVIES_B85 is the fallback.
        bool painted = false;
        await DataServer.instance.loadDataset(
          DataSets.xmovies,
          onPayload: (DataPayload p) async {
            if (p.rawShards.isEmpty) return false;
            final List<dynamic> parsed =
                await compute(_parseXmShards, p.rawShards);
            final List<List<dynamic>> next =
                parsed.whereType<List<dynamic>>().toList();
            if (next.isEmpty || next.length < rows.length) {
              return false;
            }
            rows = next;
            loaded = true;
            painted = true;
            return true;
          },
        );
        if (!painted) {
          final String js = await rootBundle.loadString('sitecat.js');
          final List<dynamic> parsed =
              await compute(_parseXmAsset, js);
          rows = parsed.whereType<List<dynamic>>().toList();
          loaded = rows.isNotEmpty;
        }
      } catch (e) {
        if (kDebugMode) debugPrint('xmovies catalogue load failed: $e');
      } finally {
        _future = null;
      }
    }();
  }
}

String _xmNorm(String v) =>
    v.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();

/// Old xmSearch: every query word must hit title+studio+slug+cat;
/// studio-exact first, then title-contains, then date desc; 30/page.
Future<List<JavItem>> xmSearch(String query, {int page = 1}) async {
  final List<String> words =
      _xmNorm(query).split(' ').where((String w) => w.isNotEmpty).toList();
  if (words.isEmpty || page < 1) return <JavItem>[];
  await XmCatalogue.instance.load();
  final String want = _xmNorm(query);
  final List<(int, List<dynamic>)> hits = <(int, List<dynamic>)>[];
  for (final List<dynamic> r in XmCatalogue.instance.rows) {
    if (r.length < 6) continue;
    final String hay = _xmNorm(
        '${_str(r[1])} ${_str(r[2])} ${_str(r[0]).replaceAll('-', ' ')} '
        '${_str(r[3])}');
    if (!words.every(hay.contains)) continue;
    final int rank = _xmNorm(_str(r[2])) == want
        ? 0
        : _xmNorm(_str(r[1])).contains(want)
            ? 1
            : 2;
    hits.add((rank, r));
  }
  hits.sort(((int, List<dynamic>) a, (int, List<dynamic>) b) {
    final int c = a.$1.compareTo(b.$1);
    if (c != 0) return c;
    final String da = a.$2.length > 6 ? _str(a.$2[6]) : '';
    final String db = b.$2.length > 6 ? _str(b.$2[6]) : '';
    return db.compareTo(da);
  });
  final List<JavItem> out = <JavItem>[];
  for (final (int, List<dynamic>) h
      in hits.skip(30 * (page - 1)).take(30)) {
    final List<dynamic> r = h.$2;
    final String slug = _str(r[0]).trim();
    if (slug.isEmpty) continue;
    // Catalogue titles bypassed the cleaner and a raw URL /
    // hashtag / date title reached detail verbatim (Part6/63);
    // fall back to the slug, never to the raw row title.
    String title = cleanListingTitle(
        _str(r[1]).replaceFirst(RegExp(r'^\[[^\]]*\]\s*'), ''),
        siteName: 'xMovies');
    if (title.isEmpty) {
      title = slugTitleFromUrl('https://xmovies.site/$slug',
          siteName: 'xMovies');
    }
    if (title.isEmpty) continue;
    final List<(int, JavSource)> srcs = <(int, JavSource)>[];
    for (final String part in _str(r[5]).split(';')) {
      final int i = part.indexOf(':');
      if (i <= 0) continue;
      final List<String>? emb = _xmEmbed[part.substring(0, i)];
      if (emb == null) continue;
      // Vidara/LuluVid/FireStream values are comma-joined part ids:
      // one URL with commas in it is a dead embed, each part is its
      // own server row (91 catalogue rows).
      for (final String id in part.substring(i + 1).split(',')) {
        final String pid = id.trim();
        if (pid.isEmpty) continue;
        srcs.add((_xmRank[part.substring(0, i)] ?? 7,
            JavSource('xmovies', emb[0] + pid, 2,
                pageUrl: 'https://xmovies.site/$slug')));
      }
    }
    srcs.sort(((int, JavSource) a, (int, JavSource) b) =>
        a.$1.compareTo(b.$1));
    out.add(JavItem(
      code: '',
      site: 'xmovies',
      title: title,
      poster: _str(r[4]).isEmpty
          ? ''
          : 'https://cdn.sanity.io/images/otsg02vl/xporn/${_str(r[4])}',
      url: 'https://xmovies.site/$slug',
      siteName: 'xMovies',
      sources: srcs.isEmpty
          ? <JavSource>[JavSource('xmovies', 'https://xmovies.site/$slug', 0)]
          : srcs.map(((int, JavSource) e) => e.$2).toList(),
    ));
  }
  return out;
}


/// Short per-site note about the last Hentai list load (shown on the
/// empty screen so a blocked / changed site can be seen, not guessed).
final Map<String, String> adultDiag = <String, String>{};

/// Sites whose plain HTTP page is useless (Cloudflare / JS shell) but
/// whose hidden-browser page worked: later loads go there directly.
final Set<String> _needsBrowser = <String>{};

class _HAnchor {
  _HAnchor(this.href, this.start, this.end, this.tag, this.inner);
  final String href;
  final int start;
  final int end;
  final String tag;
  final String inner;
}

/// Hanime / HentaiHaven list parser (old HT_SITES rule): a link is a
/// video only when its path has the site's video-page shape. The card
/// area is the HTML between the neighbouring cards, so the poster and
/// title may sit outside the anchor. Title falls back to the address.
List<JavItem> parseHentaiListing(String html, AdultSite site, String pageUrl,
    {int limit = 80}) {
  final RegExp pathRe = site.id == 'hanime'
      ? RegExp(r'^/videos/hentai/[^/?#]+/?$')
      : RegExp(r'^/watch/[^/?#]+(?:/episode-\d+)?/?$');
  final String host =
      (Uri.tryParse(site.base)?.host ?? '').replaceAll('www.', '');
  final List<_HAnchor> occ = <_HAnchor>[];
  for (final RegExpMatch m in RegExp(
          r"""<a\b([^>]*)href=["']([^"']+)["']([^>]*)>(.*?)</a>""",
          caseSensitive: false,
          dotAll: true)
      .allMatches(html)) {
    final String abs = _abs(pageUrl, m.group(2) ?? '');
    final Uri? u = Uri.tryParse(abs);
    if (u == null || u.host.replaceAll('www.', '') != host) continue;
    if (!pathRe.hasMatch(u.path)) continue;
    final String key = '${u.scheme}://${u.host}${u.path}';
    occ.add(_HAnchor(key, m.start, m.end,
        '${m.group(1) ?? ''} ${m.group(3) ?? ''}', m.group(4) ?? ''));
  }
  final List<JavItem> out = <JavItem>[];
  final Set<String> seen = <String>{};
  for (int i = 0; i < occ.length && out.length < limit; i++) {
    final _HAnchor a = occ[i];
    if (!seen.add(a.href)) continue;
    int last = i;
    while (last + 1 < occ.length && occ[last + 1].href == a.href) {
      last++;
    }
    int from = a.start - 2500;
    if (from < 0) from = 0;
    if (i > 0 && occ[i - 1].end > from) from = occ[i - 1].end;
    int to = occ[last].end + 2500;
    if (to > html.length) to = html.length;
    if (last + 1 < occ.length && occ[last + 1].start < to) {
      to = occ[last + 1].start;
    }
    if (to < from) to = from;
    final String region = html.substring(from, to);
    final List<String> cands = <String>[];
    for (int k = i; k <= last; k++) {
      final RegExpMatch? t = RegExp(r"""title=["']([^"']+)["']""",
              caseSensitive: false)
          .firstMatch(occ[k].tag);
      if (t != null) cands.add(t.group(1) ?? '');
      cands.add(occ[k].inner);
    }
    final RegExpMatch? h = RegExp(r'<h[1-4][^>]*>(.*?)</h[1-4]>',
            caseSensitive: false, dotAll: true)
        .firstMatch(region);
    if (h != null) cands.add(h.group(1) ?? '');
    for (final RegExpMatch im in RegExp(r"""alt=["']([^"']+)["']""",
            caseSensitive: false)
        .allMatches(region)) {
      cands.add(im.group(1) ?? '');
    }
    String title = '';
    for (final String c in cands) {
      final String t = cleanListingTitle(c, siteName: site.name);
      if (t.length > title.length && t.length <= 160) title = t;
    }
    if (title.isEmpty) {
      final List<String> segs = Uri.parse(a.href)
          .pathSegments
          .where((String e) => e.isNotEmpty)
          .toList();
      final String slug = segs.isEmpty ? '' : segs.last;
      title = slug
          .replaceAll(RegExp(r'[-_]+'), ' ')
          .trim()
          .split(' ')
          .map((String w) =>
              w.isEmpty ? w : w[0].toUpperCase() + w.substring(1))
          .join(' ');
    }
    if (title.isEmpty) continue;
    final String poster = _posterFromHtml(region, pageUrl);
    out.add(JavItem(
      code: '',
      site: site.id,
      title: title,
      poster: poster,
      url: a.href,
      siteName: site.name,
      sources: <JavSource>[JavSource(site.id, a.href, 0)],
      durationSec: _durationOf(region),
      views: _viewsOf(region),
    ));
  }
  return out;
}

// ------------------------------------------------- HQPorner dead videos
// HQPorner-only (Ruposh 2026-12-25): its listing/search index
// keeps suggesting videos the site has removed — the card opens
// to "Stream not found" and Where lands on the site's 404 page
// ("WHY DO I SEE IT? ... doesn't exist anymore"). Proven-dead
// detail paths are remembered in prefs and filtered from every
// HQPorner listing/search before the cards seat; unknown cards
// get a bounded HEAD existence check first. Timeout / 403 /
// Cloudflare is UNKNOWN, never dead — only a real 404/410 or the
// site's own removed-page text (with no player/get_file on it)
// marks a video dead. No other site reads or writes this set.
Set<String>? _hqDeadPaths;
Future<void>? _hqDeadLoading;
final Set<String> _hqAlivePaths = <String>{};

String _hqKey(String url) {
  final Uri? uri = Uri.tryParse(url.trim());
  if (uri == null || !uri.host.toLowerCase().contains('hqporner')) {
    return '';
  }
  String path = uri.path.toLowerCase().replaceAll(RegExp(r'/+'), '/');
  while (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  return path;
}

Future<Set<String>> _hqLoadDead() async {
  if (_hqDeadPaths != null) return _hqDeadPaths!;
  _hqDeadLoading ??= () async {
    String raw = '';
    try {
      raw = (await getPref('hqpornerDeadV1')) ?? '';
    } catch (e) {
      // Prefs unreadable: dead memory is best-effort, listing
      // must never fail over it.
    }
    // Merge, never overwrite: a detail proven dead while this
    // load was in flight already marked + persisted itself.
    _hqDeadPaths = <String>{
      ...?_hqDeadPaths,
      ...raw
          .split('\n')
          .map((String e) => e.trim())
          .where((String e) => e.isNotEmpty),
    };
  }();
  await _hqDeadLoading;
  return _hqDeadPaths!;
}

/// Sync check for the detail screen's removed-video note; the
/// set is in memory by then (resolve marked it, or the listing
/// filter loaded it before the card ever seated).
bool hqpornerDeadKnown(String url) {
  final String key = _hqKey(url);
  return key.isNotEmpty && (_hqDeadPaths?.contains(key) ?? false);
}

void _hqMarkDead(String url) {
  final String key = _hqKey(url);
  if (key.isEmpty) return;
  // Load first: marking during the in-flight load persisted a
  // one-path snapshot over the stored set, resurrecting older
  // remembered-dead cards next launch.
  if (_hqDeadPaths == null) {
    unawaited(_hqLoadDead().then((_) => _hqMarkDead(url)));
    return;
  }
  _hqAlivePaths.remove(key);
  final Set<String> dead = _hqDeadPaths ??= <String>{};
  if (!dead.add(key)) return;
  // Cap the pref: oldest paths fall off (a re-listed ancient
  // dead card would simply be re-proven and re-marked).
  final List<String> kept = dead.toList();
  final List<String> capped =
      kept.length > 2000 ? kept.sublist(kept.length - 2000) : kept;
  _hqDeadPaths = capped.toSet();
  unawaited(setPref('hqpornerDeadV1', capped.join('\n')));
}

/// Proven removed page: the site's own removed text with no
/// player file on it (the 404 page carries a Popular list
/// whose streams must never seat as this video). A bare
/// 404/410 is NOT proof (geo/WAF edge can 404 a live page,
/// and a persisted false-dead hides it forever) — callers
/// treat bare 404 as session-drop only. A page carrying
/// get_file (escaped or not) is alive whatever else it says.
bool _hqDeadPage(int status, String body, String requestedUrl,
    String finalUrl) {
  if (body.contains('get_file')) return false;
  // Removed text only on a page answer, never a block wall:
  // 403/503/5xx bodies quoting the phrase are not proof.
  if (status != 200 && status != 404 && status != 410) {
    return false;
  }
  final String low = body.toLowerCase();
  if (low.contains('why do i see it') ||
      low.contains("doesn't exist anymore") ||
      low.contains('doesn’t exist anymore') ||
      low.contains('page you where trying to reach') ||
      low.contains('page you were trying to reach')) {
    return true;
  }
  // Detail request redirected to home/latest: moved/removed,
  // not this video. Only when a detail path was requested.
  final String want = _hqKey(requestedUrl);
  final String got = _hqKey(finalUrl);
  // Empty/off-host final URL is unknown, never dead (native
  // empty-url on 403/timeout, mirror/age-gate redirect).
  if (want.contains('/hdporn/') &&
      finalUrl.isNotEmpty &&
      _hqKey(finalUrl).isNotEmpty &&
      (got == '/' || got == '/latest-updates')) {
    return true;
  }
  return false;
}

/// HQPorner listing/search gate: drop remembered-dead cards,
/// HEAD-check the rest (bounded: 80 cards, 8 at a time, 7 s
/// overall; session-alive paths skip the check). A HEAD
/// 404/410 is confirmed with a GET of the detail page: only
/// the site's own removed-page proof (_hqDeadPage) persists
/// dead in prefs; an inconclusive confirm drops this listing
/// only and is re-checked next time, a live confirm keeps the
/// card. 200/403/timeout on HEAD keeps the card, unremembered.
Future<List<JavItem>> _hqFilterDead(List<JavItem> items) async {
  if (items.isEmpty) return items;
  final Set<String> dead = await _hqLoadDead();
  final List<JavItem> kept = <JavItem>[
    for (final JavItem it in items)
      if (!dead.contains(_hqKey(it.url))) it,
  ];
  final List<JavItem> check = <JavItem>[
    for (final JavItem it in kept)
      if (_hqKey(it.url).contains('/hdporn/') &&
          !_hqAlivePaths.contains(_hqKey(it.url)))
        it,
  ].take(80).toList();
  if (check.isEmpty) return kept;
  final Stopwatch budget = Stopwatch()..start();
  final Set<String> headDead = <String>{};
  int next = 0;
  Future<void> worker() async {
    while (next < check.length) {
      // Real 7 s budget: a worker starting at 6.9 s used to run
      // a full 5 s HEAD past it (~12 s inside the 25 s cap).
      final int leftMs = 7000 - budget.elapsedMilliseconds;
      if (leftMs <= 0) return;
      final JavItem it = check[next++];
      try {
        final Map<dynamic, dynamic>? r = await nativeHttpText(it.url,
                method: 'HEAD', referer: 'https://hqporner.com/',
                timeoutSec: (leftMs / 1000).ceil().clamp(1, 4))
            .timeout(Duration(milliseconds: leftMs),
                onTimeout: () => null);
        final int status = (r?['status'] as num?)?.toInt() ?? 0;
        if (status == 404 || status == 410) {
          // Confirm before remembering: HEAD alone was never
          // live-proven, and a false HEAD 404 persisted forever
          // would hide a live video. GET the detail page inside
          // the same budget; persist only on _hqDeadPage proof
          // (removed text / real 404 body / redirect home, no
          // get_file). Live confirm = card stays + alive cache.
          // Inconclusive (403/timeout/empty) = drop this listing
          // only, re-check next listing, nothing persisted.
          final int left2 = 7000 - budget.elapsedMilliseconds;
          bool confirmedDead = false;
          bool confirmedAlive = false;
          if (left2 > 300) {
            try {
              final Map<dynamic, dynamic>? g =
                  await nativeHttpText(it.url,
                          referer: 'https://hqporner.com/',
                          timeoutSec:
                              (left2 / 1000).ceil().clamp(1, 4))
                      .timeout(Duration(milliseconds: left2),
                          onTimeout: () => null);
              if (g != null) {
                final int gs = (g['status'] as num?)?.toInt() ?? 0;
                final String gb = '${g['body'] ?? ''}';
                if (_hqDeadPage(
                    gs, gb, it.url, '${g['url'] ?? it.url}')) {
                  confirmedDead = true;
                } else if (_hqKey('${g['url'] ?? ''}') ==
                        _hqKey(it.url) &&
                    (gb.contains('get_file') ||
                        (gs >= 200 &&
                            gs < 300 &&
                            gb.isNotEmpty))) {
                  // Alive only on its own page: get_file on a
                  // redirected home/Popular body, or a 200 with
                  // missing final URL, is inconclusive.
                  confirmedAlive = true;
                }
              }
            } catch (e) {
              // Inconclusive, never persisted.
            }
          }
          if (confirmedDead) {
            _hqMarkDead(it.url);
            headDead.add(_hqKey(it.url));
          } else if (confirmedAlive) {
            _hqAlivePaths.add(_hqKey(it.url));
          } else {
            headDead.add(_hqKey(it.url));
          }
        } else if (status >= 200 && status < 300) {
          // Alive-cache only if HEAD stayed on this path (a
          // redirect-home 200 is unknown, card still kept).
          final String fin = _hqKey('${r?['url'] ?? ''}');
          if (fin == _hqKey(it.url)) {
            _hqAlivePaths.add(_hqKey(it.url));
          }
        }
        // 403/timeout/0: unknown, card stays, nothing remembered.
      } catch (e) {
        // Unknown, never dead.
      }
    }
  }

  await Future.wait(<Future<void>>[for (int w = 0; w < 8; w++) worker()]);
  final Set<String> deadNow = _hqDeadPaths ?? dead;
  return <JavItem>[
    for (final JavItem it in kept)
      if (!deadNow.contains(_hqKey(it.url)) &&
          !headDead.contains(_hqKey(it.url)))
        it,
  ];
}

/// Exclusive / Wetreel / Reddit / hentai browse-or-search list.
Future<List<JavItem>> genericAdultList(AdultSite site, String query,
        {void Function(AdultSite)? onVerify, int page = 1}) =>
    _timedPage(
        '${site.id} list',
        () => _genericAdultList(site, query, onVerify: onVerify, page: page));

Future<List<JavItem>> _genericAdultList(AdultSite site, String query,
    {void Function(AdultSite)? onVerify, int page = 1}) async {
  // Eporner browse: home HTML is category tiles, the official API
  // order=latest is the daily-new list (same route as its search).
  if (site.id == 'eporner' && query.trim().isEmpty) {
    return _epornerApiSearch('all', page);
  }
  // Pornhub browse/category/studio: same API first (see
  // _pornhubApiSearch); genuine empty returns empty, a wall
  // falls through to the HTML listing + render + Verify below.
  // API + HTML + render share one 23 s budget (see search).
  final Stopwatch pornhubClock = Stopwatch()..start();
  if (site.id == 'pornhub') {
    final String phUrl = query.trim().isEmpty
        ? site.browseUrl(page: page)
        : site.searchUrl(query, page: page);
    final (List<JavItem> items, bool reach, bool block) =
        await _pornhubListingRace(site, query, page, htmlUrl: phUrl);
    if (items.isEmpty && block && !reach && onVerify != null && page <= 1) {
      onVerify(site);
    }
    return items;
  }
  // Page 2+ only with an old pg/jls pattern for that mode.
  if (page > 1 &&
      (query.trim().isEmpty
          ? site.browsePagePath.isEmpty
          : site.pagePath.isEmpty)) {
    return <JavItem>[];
  }
  final String url = query.trim().isEmpty
      ? site.browseUrl(page: page)
      : site.searchUrl(query, page: page);
  final bool hentai = site.tag == 'hentai';
  final String waitFor = site.id == 'hanime' ? '/videos/hentai/' : '/watch/';
  AdultFetchResult r = (hentai && _needsBrowser.contains(site.id))
      ? AdultFetchResult(0, '', url)
      : site.id == 'pornhub'
          ? await _pornhubGet(url,
              timeoutSec: (_pornhubLeftSec(pornhubClock, 23) - 4)
                  .clamp(4, 12),
              nativeReserveSec: 3)
          : await adultGet(url,
              timeoutSec: 8,
              // Desktop UA for xHamster LISTING (search + browse):
              // mobile browse is the same 35 KB shell as mobile
              // search (0 videoThumbProps, live 2026-12-25), so
              // browse cards came from the hidden render with
              // blank/junk posters. Desktop browse initials carry
              // 51 cards with real 526/1280 posters. Detail keeps
              // mobile — desktop detail serves
              // xplayerSettings:null (live 2026-12-25).
              headers: site.id == 'xhamster'
                  ? const <String, String>{'User-Agent': _desktopUa}
                  : const <String, String>{});
  List<JavItem> items =
      r.ok ? await parseListingBg(r.body, site, r.url, limit: 80) : <JavItem>[];
  // SupJav only: old ".posts a" numeric cards or nothing.
  // Generic sidebar/footer anchors on a 200 shell seated junk
  // and blocked the render rescue, so SupJav browse/category
  // vanished the same way search did (phone 2026-12-26).
  if (site.id == 'supjav') {
    items = r.ok && !r.blocked
        ? _supjavCards(r.body, site, limit: 80)
        : <JavItem>[];
  }
  // MissAV only: old ".thumbnail" cards or nothing, same
  // shell-junk reason as SupJav above.
  if (site.id == 'missav') {
    items = r.ok && !r.blocked
        ? _missavCards(r.body, site, limit: 80)
        : <JavItem>[];
  }
  // Hanime / HentaiHaven: their own list shape when the generic
  // parser finds no card in a page that did load.
  if (hentai && items.isEmpty && r.ok && !r.blocked) {
    items = parseHentaiListing(r.body, site, r.url);
  }
  bool reachable = r.ok && !r.blocked;
  bool blocked = r.blocked;
  // Pornhub only: zero-card 200 wall = blocked (see search).
  if (site.id == 'pornhub' && items.isEmpty && _pornhubIsWall(r, page)) {
    reachable = false;
    blocked = true;
  }
  String diag = '${site.name}: '
      '${r.status == 0 ? 'no direct answer' : 'HTTP ${r.status}'}, '
      '${r.body.length} bytes, ${items.length} cards';
  // Plain request gave nothing (Cloudflare check / JS-built list):
  // open the page in a hidden browser and read the rendered HTML
  // (old hiddenPageText fallback).
  // Western JS-built lists (XNXX home: 0 static cards; xHamster
  // sometimes serves a 35 KB shell) render in the hidden browser
  // exactly like hentai; a truly blocked site renders nothing and
  // still surfaces Verify below, never a fake card.
  // Blocked western SEARCH also renders (Part3 Trexporn): the
  // Verify clearance is in the WebView jar, plain fetch stays
  // walled, so without this the site never contributed a card
  // even after Verify succeeded. Proven wall only.
  final bool western = site.tag == 'adult' &&
      (query.trim().isEmpty ||
          site.id == 'xnxx' ||
          site.id == 'xhamster' ||
          blocked);
  // JAV Latest browse had NO hidden-browser rescue (search did):
  // a blocked/JS-shell browse page contributed 0 live cards, so
  // Latest fell back to catalogue rows whose poster/duration the
  // live listing would have supplied. Same rescue, bounded so
  // liveBrowseJav's 20 s per-site cap still holds (8 s plain +
  // 10 s render).
  final bool javBrowse =
      site.tag == 'jav' && query.trim().isEmpty && page <= 1;
  // SupJav/MissAV search here too (studio/category lane): same
  // proven-wall hidden-browser rescue as live search, page 1
  // only. Other JAV sites unchanged.
  final bool supMissSearch = (site.id == 'supjav' || site.id == 'missav') &&
      query.trim().isNotEmpty &&
      page <= 1;
  // MissAV browse/search: render on ANY empty answer (200
  // shell included), like SupJav — reachable-empty shell
  // cards are chrome, not proof.
  if (site.id == 'missav' && items.isEmpty) {
    reachable = false;
    if (_missavWall(r.body)) blocked = true;
  }
  if ((hentai || western || javBrowse || supMissSearch) && items.isEmpty) {
    final String? hp = await nativeHiddenPage(url,
        waitFor: hentai
            ? waitFor
            : site.id == 'supjav'
                ? 'img.supjav.com'
                : site.id == 'missav'
                    ? 'surrit'
                    : 'video',
        timeoutSec: site.id == 'pornhub'
            ? _pornhubLeftSec(pornhubClock, 23).clamp(1, 20)
            : site.id == 'supjav'
                ? 15
                : site.id == 'missav'
                    ? (query.trim().isEmpty ? 11 : 14)
                    : (javBrowse || supMissSearch)
                        ? 10
                        : 20);
    if (hp != null) {
      items = site.id == 'supjav'
          ? _supjavCards(hp, site, limit: 80)
          : site.id == 'missav'
              ? _missavCards(hp, site, limit: 80)
              : hentai
                  ? parseHentaiListing(hp, site, url)
                  : await parseListingBg(hp, site, url, limit: 80);
      if (items.isEmpty && site.id != 'supjav' && site.id != 'missav') {
        items = hentai
            ? await parseListingBg(hp, site, url, limit: 80)
            : parseHentaiListing(hp, site, url);
      }
      diag += ' · browser: ${hp.length} bytes, ${items.length} cards';
      if (items.isNotEmpty) {
        reachable = true;
        blocked = false;
        if (hentai) _needsBrowser.add(site.id);
      } else if (javBrowse && r.blocked) {
        blocked = true;
      }
    } else {
      diag += ' · browser: no page';
    }
  }
  if (hentai) adultDiag[site.id] = diag;
  // SupJav/MissAV: the site itself proved an empty page (explicit
  // empty state, zero video cards) = no Verify chip.
  final bool provenEmptyPage = items.isEmpty &&
      r.ok &&
      !r.blocked &&
      ((site.id == 'supjav' && _supjavGenuineEmpty(r.body)) ||
          (site.id == 'missav' && _missavGenuineEmpty(r.body, site)));
  if (items.isEmpty && page <= 1) {
    for (final List<String> b in site.backups) {
      if (b.length < 2) continue;
      final String bu = query.trim().isEmpty
          ? b[0] + site.browsePath
          : b[0] + fillPath(b[1], query);
      r = await adultGet(bu, timeoutSec: 8);
      if (r.blocked) blocked = true;
      if (r.ok && !r.blocked) reachable = true;
      if (!r.ok) continue;
      items = site.id == 'missav'
          ? (r.ok && !r.blocked
              ? _missavCards(r.body, site, limit: 80)
              : <JavItem>[])
          : await parseListingBg(r.body, site, r.url, limit: 80);
      if (items.isNotEmpty) break;
    }
  }
  // Empty is never silent: blocked, 404 (IsitMaal search), a JS
  // shell with 0 cards (Hanime) and a timeout all surface Verify
  // so the user can open the site and recheck, instead of the
  // site quietly vanishing from the section.
  if (items.isEmpty &&
      onVerify != null &&
      page <= 1 &&
      site.id != 'hqporner' &&
      site.id != 'javmost' &&
      site.id != 'porntrex' &&
      (site.tag != 'jav' ||
          ((site.id == 'supjav' || site.id == 'missav') &&
              !provenEmptyPage) ||
          (!reachable && blocked))) {
    onVerify(site);
  }
  // HQPorner only: removed videos never seat as cards.
  if (site.id == 'hqporner') items = await _hqFilterDead(items);
  return items;
}

// ------------------------------------------------------- server resolving

final RegExp _streamRe = RegExp(
    r'''(?:https?:)?//[^\s"'<>\\]+?\.(?:m3u8|mp4|webm|mkv|mpd)(?:\?[^\s"'<>\\]*)?''',
    caseSensitive: false);
final RegExp _embedRe = RegExp(
    r'''(?:iframe|embed)[^>]*(?:src|data-src)=["']([^"']+)["']''',
    caseSensitive: false);

int _qualityOf(String s) {
  // [pm]: KVS files are _720m.mp4 / _480m.mp4, not 720p. A bare
  // number inside an id/hash segment is NOT a quality (a 720 in a
  // file id painted a fake 720p row): require the p/m suffix or a
  // separator-delimited token (_720. / -720- / /720/). 576/144 are
  // real PissVids/xHamster rungs.
  // [_/-.] was an invalid range (/ to .): Dart RegExp threw
  // FormatException on EVERY _qualityOf call, killing the whole
  // resolve (XNXX High row, generic scrape, PissVids <source>)
  // before any server seated — Finding, then Stream not found
  // (Part7/24; Noodlemagazine survived only because its generic
  // URLs were all already-seen/junk and never reached this call).
  // Hyphen first/last in the class is literal.
  final RegExpMatch? m = RegExp(
          r'(2160|1440|1080|720|576|540|480|360|240|144)[pm]\b|[_/-](2160|1440|1080|720|576|540|480|360|240|144)[-_/.]')
      .firstMatch(s.toLowerCase());
  if (m == null) return 0;
  return int.parse(m.group(1) ?? m.group(2)!);
}

/// "FullPorn 720p" when quality is proven, plain site name when it
/// is not — KVS get_file hashes carry no quality token, so every
/// FullPorn row used to read "FullPorn 0p" (duplicate-looking rows).
String _qualityLabel(String name, int quality) =>
    quality > 0 ? '$name ${quality}p' : name;

String _serverLabel(String url, int index) {
  try {
    final String host = Uri.parse(url).host.replaceAll('www.', '');
    final String first = host.split('.').first;
    // img./thumb./static. hosts are poster/chrome CDNs: labelling
    // their scrape 'Img' seated a junk Source row (START-255).
    const Set<String> junk = <String>{
      'img', 'image', 'images', 'thumb', 'thumbs', 'thumbnail',
      'poster', 'static', 'favicon', 'logo', 'icon', 'banner',
    };
    if (first.isNotEmpty && !junk.contains(first)) {
      return first[0].toUpperCase() + first.substring(1);
    }
  } catch (e) {
    // fall through
  }
  return 'Server ${index + 1}';
}

/// JavGG twin-mirror identity (must-fix 5): the .co twin page was
/// scraped whole-page with no code check, so a redirect/related
/// page could seat another video's servers and probe them green.
/// Identity zones ONLY (title / h1 / og:title / canonical / og:url)
/// — the wanted code sitting in a Related list proves nothing.
String _javggSlugCode(String slug) {
  final String t = slug.trim().toLowerCase();
  final RegExpMatch? fc2 =
      RegExp(r'^fc2-?ppv-(\d+)(?:-|$)').firstMatch(t);
  if (fc2 != null) return 'FC2PPV-${fc2.group(1)}';
  final RegExpMatch? date =
      RegExp(r'^(\d{6})-(\d{2,3})(?:-|$)').firstMatch(t);
  if (date != null) return '${date.group(1)}-${date.group(2)}';
  final RegExpMatch? m = RegExp(
          r'^(?=[a-z0-9]*[a-z])([a-z0-9]{2,15})-(\d[0-9_]*(?:[a-z]\d*)?)(?:-|$)')
      .firstMatch(t);
  if (m != null) return normalizeCode('${m.group(1)}-${m.group(2)}');
  return '';
}

bool _javggSameCode(String a, String b) {
  final String x = a.toUpperCase().replaceAll('-MR', '');
  final String y = b.toUpperCase().replaceAll('-MR', '');
  if (x.isEmpty || y.isEmpty) return false;
  if (x == y) return true;
  // Leading-zero pad variants are the same code (SSIS-001/0001).
  final RegExp pad = RegExp(r'^([A-Z][A-Z0-9]*?)-0*(\d+)$');
  final RegExpMatch? mx = pad.firstMatch(x);
  final RegExpMatch? my = pad.firstMatch(y);
  return mx != null &&
      my != null &&
      mx.group(1) == my.group(1) &&
      int.tryParse(mx.group(2) ?? '') ==
          int.tryParse(my.group(2) ?? '');
}

/// Every code in one identity zone, whole-token only: the
/// digit run is taken entire (SSIS-1234 never yields SSIS-123)
/// and a code glued to more letters/digits (SSIS-123abc,
/// FC2-PPV-123x) yields nothing. All codes, not just the
/// first: a title carrying the wanted code after another
/// code must still verify, and WrongCode must see them all.
List<String> _javggZoneCodes(String zone) {
  final List<String> codes = <String>[];
  for (final RegExpMatch m in RegExp(
          r'(?<![A-Za-z0-9])fc2[-\s]?ppv[-\s]?(\d+)(?![A-Za-z0-9])',
          caseSensitive: false)
      .allMatches(zone)) {
    codes.add('FC2PPV-${m.group(1)}');
  }
  const Set<String> wordPrefixes = <String>{
    'part', 'step', 'vol', 'volume', 'episode', 'ep', 'season',
    'chapter', 'page', 'ver', 'version', 'type', 'scene', 'act',
  };
  for (final RegExpMatch m in RegExp(
          r'\b([A-Za-z][A-Za-z0-9]{0,14}-\d[0-9_-]*[A-Za-z]?|\d{6}-\d{2,3})\b')
      .allMatches(zone)) {
    final String cand = normalizeCode(m.group(1) ?? '');
    if (cand.isEmpty) continue;
    final int dash = cand.indexOf('-');
    if (dash <= 0) continue;
    if (wordPrefixes.contains(cand.substring(0, dash).toLowerCase())) {
      continue;
    }
    final int digits =
        cand.substring(dash + 1).replaceAll(RegExp(r'[^0-9]'), '').length;
    if (digits < 2) continue;
    codes.add(cand);
  }
  return codes;
}

/// Boundary slug identity (must-fix 1): a plain substring
/// check let slug ssis-123 verify a SSIS-1234 twin page (and
/// ssis-123-foo verify ssis-123-foobar). A URL zone
/// (canonical / og:url) verifies only when the slug is a
/// whole path segment — a query/fragment mention proves
/// nothing. A text zone (title / h1 / og:title) verifies
/// only on a whole-token occurrence: no letter/digit/'-'/'_'
/// glued to either side, so a longer code/slug containing
/// the wanted one as a prefix/suffix never matches. The
/// same-code twin whose slug merely adds a suffix
/// (ssis-123-english) still verifies via _javggZoneCodes.
bool _javggSlugInZone(String zone, String slug) {
  final String want = slug.trim().toLowerCase();
  if (want.isEmpty) return false;
  final String z = zone.trim();
  final Uri? uri = Uri.tryParse(z);
  if (uri != null &&
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.host.isNotEmpty) {
    return uri.pathSegments
        .any((String seg) => seg.toLowerCase() == want);
  }
  final String hay = z.toLowerCase();
  bool glued(String ch) =>
      ch == '-' ||
      ch == '_' ||
      (ch.codeUnitAt(0) >= 97 && ch.codeUnitAt(0) <= 122) ||
      (ch.codeUnitAt(0) >= 48 && ch.codeUnitAt(0) <= 57);
  int from = 0;
  while (true) {
    final int at = hay.indexOf(want, from);
    if (at < 0) return false;
    final int end = at + want.length;
    final bool beforeOk = at == 0 || !glued(hay[at - 1]);
    final bool afterOk = end >= hay.length || !glued(hay[end]);
    if (beforeOk && afterOk) return true;
    from = at + 1;
  }
}

List<String> _javggIdentityZones(String html) {
  final List<String> zones = <String>[];
  for (final RegExpMatch m in RegExp(r'<title[^>]*>(.*?)</title>',
          caseSensitive: false, dotAll: true)
      .allMatches(html)) {
    zones.add(_stripTags(m.group(1) ?? ''));
  }
  for (final RegExpMatch m in RegExp(r'<h1[^>]*>(.*?)</h1>',
          caseSensitive: false, dotAll: true)
      .allMatches(html)) {
    zones.add(_stripTags(m.group(1) ?? ''));
  }
  String? attr(String tag, String name) => RegExp(
          '$name\\s*=\\s*["\']([^"\']*)["\']',
          caseSensitive: false)
      .firstMatch(tag)
      ?.group(1);
  for (final RegExpMatch m
      in RegExp(r'<meta[^>]+>', caseSensitive: false).allMatches(html)) {
    final String tag = m.group(0) ?? '';
    final String kind =
        (attr(tag, 'property') ?? attr(tag, 'name') ?? '')
            .toLowerCase();
    if (kind == 'og:title' ||
        kind == 'twitter:title' ||
        kind == 'og:url') {
      final String? v = attr(tag, 'content');
      if (v != null && v.isNotEmpty) zones.add(_unescape(v));
    }
  }
  for (final RegExpMatch m
      in RegExp(r'<link[^>]+>', caseSensitive: false).allMatches(html)) {
    final String tag = m.group(0) ?? '';
    if ((attr(tag, 'rel') ?? '').toLowerCase().contains('canonical')) {
      final String? v = attr(tag, 'href');
      if (v != null && v.isNotEmpty) zones.add(_unescape(v));
    }
  }
  return zones;
}

bool _javggPageVerified(String html, String slug) {
  if (slug.trim().isEmpty) return false;
  final String want = _javggSlugCode(slug);
  for (final String z in _javggIdentityZones(html)) {
    if (_javggSlugInZone(z, slug)) return true;
    if (want.isNotEmpty &&
        _javggZoneCodes(z)
            .any((String c) => _javggSameCode(c, want))) {
      return true;
    }
  }
  return false;
}

/// Proven OTHER video: identity zones carry a code, none of them
/// is the wanted one, and the wanted slug is nowhere in identity.
bool _javggPageWrongCode(String html, String slug) {
  final String want = _javggSlugCode(slug);
  if (want.isEmpty) return false;
  bool sawCode = false;
  for (final String z in _javggIdentityZones(html)) {
    if (_javggSlugInZone(z, slug)) return false;
    for (final String code in _javggZoneCodes(z)) {
      if (_javggSameCode(code, want)) return false;
      sawCode = true;
    }
  }
  return sawCode;
}

/// Extract every server from a title page: direct m3u8/mp4 streams first
/// (highest quality first — PissVids/AnalVids primary rule), then embeds.
/// Landing HTML is never returned as a stream. A blocked/dead main
/// domain falls back to the site's backup domains (same title path)
/// only when the main page yielded no server at all.
Future<List<AdultServer>> resolveServers(JavSource source) async {
  // HQPorner card proven removed earlier: no fetch, no junk
  // Popular-list streams from its 404 page, honest empty.
  if (source.site == 'hqporner') {
    await _hqLoadDead();
    if (hqpornerDeadKnown(source.url)) return <AdultServer>[];
  }
  List<AdultServer> clean(List<AdultServer> rows) => rows
      .where((AdultServer s) =>
          s.name.trim().length > 1 &&
          !_isJunkStreamUrl(s.streamUrl) &&
          !isAdStreamUrl(s.embedUrl, label: s.name) &&
          // Sxyprn belt: a thumbnail image row (related-post
          // small.jpg) must never reach Source/queue from any
          // scrape path, not only the button loop fixed below.
          !(s.site == 'sxyprn' &&
              RegExp(r'\.(?:png|jpe?g|gif|webp|svg|ico)(?:[/?#]|$)',
                      caseSensitive: false)
                  .hasMatch(s.playUrl)) &&
          // BestJavPorn/mirrors (phone 2026-12-25, SNIS-281):
          // title pages carry an obfuscated fake-player ad
          // script ("Inside video player advertising",
          // .fakeplayer) and data-server-urls=[] on titles
          // with no real server; the hidden render's ad
          // stream seated as a generic rank-6/60 row named
          // BestJavPorn and probed green as Best match
          // (240P, 0:09). Real BestJavPorn servers are the
          // named datalink/embed rows (rank < 60, server
          // label); generic scrape rows from this site are
          // the ad, never a server.
          !(s.site == 'bestjavporn' &&
              ((s.rank >= 60 &&
                      // Phone d54ba31 BJP play na: the real
                      // server can arrive ONLY as a generic
                      // rank-60 embed row (rendered iframe:
                      // api.videplay.us / javplayers). Dropping
                      // it emptied Source. Known-host EMBED
                      // rows survive; the fake-player ad was a
                      // rank-60 STREAM row and still drops.
                      !(s.streamUrl.isEmpty &&
                          s.embedUrl.isNotEmpty &&
                          _serverHostRe.hasMatch(_hostOf(s.embedUrl)))) ||
                  (s.rank >= 6 && s.name == 'BestJavPorn') ||
                  // Poster-host image row ('Pic' yellow, phone
                  // MISM-193): pic.bestjavporn.me/image/*.jpg
                  // seated via a data-src button scrape is the
                  // cover, never a server.
                  RegExp(r'\.(?:png|jpe?g|gif|webp|svg|ico)(?:[/?#]|$)',
                          caseSensitive: false)
                      .hasMatch(s.playUrl))) &&
          // JavMost only: parked playersb / image / generic
          // scrape rows are fake servers, never Source rows.
          !(s.site == 'javmost' &&
              ((s.rank >= 60 &&
                      // Phone d54ba31 JavMost play na (played
                      // before fix2): when the ajax POSTs fail
                      // on the phone line, the generic scrape's
                      // known-host embed row is the only real
                      // server left; clean() dropping every
                      // rank>=60 row emptied Source. Known-host
                      // EMBED rows survive; related/ad/image/
                      // playersb rows below still drop.
                      !(s.streamUrl.isEmpty &&
                          s.embedUrl.isNotEmpty &&
                          _serverHostRe.hasMatch(_hostOf(s.embedUrl)))) ||
                  _hostOf(s.playUrl).contains('playersb') ||
                  RegExp(r'\.(?:png|jpe?g|gif|webp|svg|ico)(?:[/?#]|$)',
                          caseSensitive: false)
                      .hasMatch(s.playUrl))) &&
          // JAV GIGA only (phone HOMA-147 Source absent
          // 2026-12-26): the two mirrors carry DIFFERENT slug
          // shapes (.icu long slug, .com /<code>/), so a
          // same-path transplant lands on a 404 page or the
          // .icu home page, whose generic rank-60 preview
          // streams seated as fake GIGA rows and won the
          // first-wins race over the real javplayers embed.
          // Real GIGA servers are named rows / known-host
          // embeds; generic stream scrape is preview junk.
          !(s.site == 'javgiga' &&
              s.rank >= 60 &&
              !(s.streamUrl.isEmpty &&
                  s.embedUrl.isNotEmpty &&
                  _serverHostRe.hasMatch(_hostOf(s.embedUrl)))))
      .toList();
  // BestJavPorn + JAV GIGA (phone MIZD-428 / GIGA still
  // Failed 2026-12-26): .com is
  // Cloudflare-walled (7 s fetch + 10 s render, empty) and
  // the .me backup then repeated 7+10 s serially, past
  // raceResolve's 30 s cap, discarding every row either
  // mirror found. Race main + backup in parallel, main
  // preferred; other sites keep the serial backup below.
  if (source.site == 'bestjavporn' || source.site == 'javgiga') {
    final Uri? buri = Uri.tryParse(source.url);
    final List<String> burls = <String>[source.url];
    if (buri != null) {
      // Phone JUR-905 Failed while the website played: the
      // catalogue URL is .com-shaped (/video/jur-905-.../)
      // and the mirror race transplanted that path onto
      // .me, which answers 404 (live 2026-12-26) — .me
      // titles live at /<code> (uncensored twin /<code>-rm),
      // where the raw page carries the SP/VH datalink
      // buttons this file already decodes. Race the
      // translated .me title page too; the same-path
      // transplant stays for .me-shaped sources.
      final String? bjpCode = RegExp(
              r'/(?:video/)?([a-z]{2,10}-\d{2,5})(?:-|/|$)')
          .firstMatch(buri.path.toLowerCase())
          ?.group(1);
      if (source.site == 'bestjavporn' &&
          bjpCode != null &&
          !buri.host.contains('bestjavporn.me')) {
        // Phone HOMA-147 Failed 2026-12-26, live proof:
        // uncensored source raced ONLY /homa-147-rm, which
        // 404s; the real SP/VH/SW/DO datalink buttons sit
        // on plain /homa-147 (200). Race BOTH twins always
        // (preferred first), merge dedupes.
        final List<String> meLegs = source.uncensored
            ? <String>[
                'https://bestjavporn.me/$bjpCode-rm',
                'https://bestjavporn.me/$bjpCode',
              ]
            : <String>[
                'https://bestjavporn.me/$bjpCode',
                'https://bestjavporn.me/$bjpCode-rm',
              ];
        for (final String me in meLegs) {
          if (!burls.contains(me)) burls.add(me);
        }
      }
      // JAV GIGA only (phone HOMA-147, live 2026-12-26):
      // .icu title = /homa-147-<long slug>/ (javplayers
      // embed, getVideo hls:true alive); .com title =
      // /homa-147/ (javhdz.site embed, live 'File is no
      // longer available'). Same-path transplant either
      // 404s (.com/long) or redirects home (.icu/short),
      // so the real .icu server was never reached from a
      // .com-shaped source and a dead .com row could head
      // the queue from an .icu source. Race the translated
      // .com /<code>/ leg always, plus an .icu search leg
      // (exact card -> its long-slug title) when the source
      // itself is not already the .icu title.
      if (source.site == 'javgiga' && bjpCode != null) {
        final String comLeg = 'https://javgiga.com/$bjpCode/';
        if (!burls.contains(comLeg)) burls.add(comLeg);
        if (!buri.host.contains('javgiga.icu')) {
          final String icuLeg =
              'https://javgiga.icu/?s=${bjpCode.toUpperCase()}';
          if (!burls.contains(icuLeg)) burls.add(icuLeg);
        }
      }
      for (final AdultSite bs in allAdultSites) {
        if (bs.id != source.site) continue;
        for (final List<String> b in bs.backups) {
          if (b.isEmpty) continue;
          final String u = '${b[0]}${buri.path}'
              '${buri.hasQuery ? '?${buri.query}' : ''}';
          if (!burls.contains(u)) burls.add(u);
        }
      }
    }
    // Real race: the first mirror with rows wins at once (a slow
    // walled mirror no longer holds a fast one's rows back).
    // BestJavPorn only (phone still Failed 2026-12-26): first-wins
    // let a fast .com wall/generic row complete the race and the
    // translated .me page's real SP/VH datalink rows, still in
    // flight, were discarded whole. BJP waits for the .me leg
    // (bounded 22 s; mirrors run parallel, page 10 + render 10)
    // and merges every finished mirror, .me rows first, deduped
    // by playUrl. GIGA gets the same merge-wait (phone
    // HOMA-147): first-wins let a fast dead .com javhdz row /
    // home-page junk complete the race while the .icu
    // javplayers leg was still in flight, discarding the
    // only playable server whole. Preferred legs (.me for
    // BJP, .icu for GIGA) merge first.
    final Map<String, List<AdultServer>> mirrorRows =
        <String, List<AdultServer>>{};
    // Must-fix 6: one total deadline for every mirror leg. Each
    // leg's page resolve is budget-capped to end by 28 s (fetch /
    // render shrink to fit, never stack past it), and the wait
    // below runs to 29 s — inside raceResolve's 30 s cap.
    final Stopwatch mirrorClock = Stopwatch()..start();
    final List<Future<void>> mirrorJobs = <Future<void>>[
      for (final String u in burls)
        () async {
          try {
            String legUrl = u;
            // GIGA .icu search leg: resolve the exact card's
            // long-slug title, never scrape the search page
            // itself (related-article previews are not this
            // title's servers).
            if (source.site == 'javgiga' &&
                u.contains('javgiga.icu/?s=')) {
              legUrl = '';
              AdultSite? gigaSite;
              for (final AdultSite x in allAdultSites) {
                if (x.id == 'javgiga') gigaSite = x;
              }
              final AdultFetchResult sr =
                  await adultGet(u, timeoutSec: 6);
              if (gigaSite != null && sr.ok && !sr.blocked) {
                final List<JavItem> cards = await parseListingBg(
                    sr.body, gigaSite, sr.url,
                    exactCode: normalizeCode(
                        Uri.tryParse(u)?.queryParameters['s'] ?? ''));
                for (final JavItem c in cards) {
                  if (_hostOf(c.url).contains('javgiga.icu') &&
                      !c.url.contains('?s=')) {
                    legUrl = c.url;
                    break;
                  }
                }
              }
              if (legUrl.isEmpty) {
                mirrorRows[u] = <AdultServer>[];
                return;
              }
            }
            mirrorRows[u] = clean(await _resolveServersPage(
                JavSource(source.site, legUrl, source.tier,
                    proven: source.uncensored),
                legUrl,
                // Clamp >= 1: budgetSec 0 means unbounded in
                // _resolveServersPage, a late leg must shrink,
                // never fall back to the old stacking.
                budgetSec: max(
                    1, 28 - mirrorClock.elapsed.inSeconds)));
          } catch (_) {
            mirrorRows[u] = <AdultServer>[];
          }
        }(),
    ];
    final List<int> meIdxs = <int>[
      for (int i = 0; i < burls.length; i++)
        if ((source.site == 'bestjavporn' &&
                burls[i].contains('bestjavporn.me/') &&
                !burls[i].contains('/video/')) ||
            (source.site == 'javgiga' &&
                burls[i].contains('javgiga.icu')))
          i,
    ];
    final int meIdx = meIdxs.isEmpty ? -1 : meIdxs.first;
    if (meIdx >= 0) {
      // Must-fix 6 (BJP JQJ-013 / GIGA PETS-046): the old wait
      // was preferred-leg (26 s) + a flat 2 s grace, so a
      // preferred leg that finished EMPTY fast (2 s wall/404)
      // ended the wait at 4 s and the other mirror's real rows,
      // still in flight, were dropped whole. Total deadline
      // instead: return early only when every leg is done, or
      // the preferred legs are done AND some leg has rows AND
      // 2 s grace passed since both facts were true; otherwise
      // wait to 29 s total. A fast-empty preferred leg can no
      // longer kill a slow real mirror, and a fast real
      // preferred leg still returns at +2 s, not at 29 s.
      final List<bool> mirrorDone =
          List<bool>.filled(burls.length, false);
      for (int i = 0; i < mirrorJobs.length; i++) {
        final int idx = i;
        unawaited(mirrorJobs[idx]
            .then((_) => mirrorDone[idx] = true));
      }
      int prefDoneAtMs = -1;
      int firstRowsAtMs = -1;
      while (true) {
        final int elMs = mirrorClock.elapsedMilliseconds;
        final bool prefDone =
            meIdxs.every((int i) => mirrorDone[i]);
        final bool anyRows = mirrorRows.values
            .any((List<AdultServer> r) => r.isNotEmpty);
        if (prefDone && prefDoneAtMs < 0) prefDoneAtMs = elMs;
        if (anyRows && firstRowsAtMs < 0) firstRowsAtMs = elMs;
        if (mirrorDone.every((bool d) => d) || elMs >= 29000) {
          break;
        }
        if (prefDone &&
            anyRows &&
            elMs >=
                (prefDoneAtMs > firstRowsAtMs
                        ? prefDoneAtMs
                        : firstRowsAtMs) +
                    2000) {
          break;
        }
        await Future<void>.delayed(
            const Duration(milliseconds: 250));
      }
    } else {
      await Future.wait(mirrorJobs)
          .timeout(const Duration(seconds: 26), onTimeout: () => <void>[]);
    }
    final List<AdultServer> merged = <AdultServer>[];
    final Set<String> mergedSeen = <String>{};
    final List<String> order = <String>[
      for (final int i in meIdxs) burls[i],
      for (final String u in burls)
        if (!meIdxs.any((int i) => burls[i] == u)) u,
    ];
    for (final String u in order) {
      for (final AdultServer r in mirrorRows[u] ?? <AdultServer>[]) {
        if (r.playUrl.isEmpty || mergedSeen.add(r.playUrl)) {
          merged.add(r);
        }
      }
    }
    return merged;
  }
  // JavGG WP title only (phone PPV-5028158 Failed 2026-12-26,
  // website Video Sources = Part 1/2 x f4scom/vidhide/vidara/
  // dood): javgg.net answers the Checking Browser wall, and
  // the only backup lane was javgg.com, whose KVS search has
  // no exact FC2 card (live 2026-12-26) and whose /jav/ path
  // transplant is skipped below — so one walled .net render
  // meant Failed beside a working website. javgg.co is the
  // same WP catalogue at the same /jav/<slug>/ path (search
  // crawl: javgg.co/jav/fc2-ppv-5015048/ with the same Video
  // Sources list). Race the twin mirror beside the source
  // host, source leg first, merged deduped by playUrl. The
  // twin starts only if the source leg has not seated rows
  // in 6 s, so a cleared fast page never burns a second
  // hidden-render slot; a walled source leg (403 + 14 s
  // challenge render) overlaps the twin instead of stacking
  // past raceResolve's 30 s cap. javgg.com KVS sources keep
  // the serial path below untouched.
  if (source.site == 'javgg') {
    final Uri? guri = Uri.tryParse(source.url);
    final String ghost = (guri?.host ?? '').toLowerCase();
    if (guri != null &&
        (ghost.contains('javgg.net') || ghost.contains('javgg.co')) &&
        guri.path.startsWith('/jav/')) {
      final String twinHost =
          ghost.contains('javgg.net') ? 'javgg.co' : 'javgg.net';
      final String twinUrl = 'https://$twinHost${guri.path}'
          '${guri.hasQuery ? '?${guri.query}' : ''}';
      final Map<String, List<AdultServer>> ggRows =
          <String, List<AdultServer>>{};
      // Must-fix 5 timing: twin worst case was 6 s delay + 6 s
      // fetch + 14 s render + 7 s queue = 33 s, but the wait
      // ended at 6+22 = 28 s, dropping exactly the queued twin
      // the lane exists for (FC2-PPV-5028158, 8 website
      // servers). One total deadline now: the twin leg is
      // budget-capped to end by 28 s from here (its fetch/render
      // shrink to fit; a fast wall answer still leaves the full
      // 14 s challenge render), and the wait runs to 29 s total,
      // inside raceResolve's 30 s cap. The twin leg also carries
      // the slug identity check (verifyJavggSlug): its rows seat
      // only when the twin page's title/canonical proves the
      // exact code, never from a redirect/related page. The main
      // leg (catalogue/search URL) is unchanged.
      final Stopwatch ggClock = Stopwatch()..start();
      final String ggSlug = guri.pathSegments.length >= 2
          ? guri.pathSegments[1]
          : '';
      Future<void> ggLeg(String legUrl, {bool twin = false}) async {
        // Empty slug = no identity to verify a twin against:
        // verifyJavggSlug '' means "main leg, no check" inside
        // _resolveServersPage, so a twin leg started with an
        // empty slug would scrape and seat wholly unverified
        // rows. No twin scrape, no twin rows (must-fix 1).
        if (twin && ggSlug.trim().isEmpty) {
          ggRows[legUrl] = <AdultServer>[];
          return;
        }
        try {
          ggRows[legUrl] = clean(await _resolveServersPage(
              JavSource(source.site, legUrl, source.tier,
                  proven: source.uncensored),
              legUrl,
              verifyJavggSlug: twin ? ggSlug : '',
              budgetSec: twin
                  ? max(1, 28 - ggClock.elapsed.inSeconds)
                  : 0));
        } catch (_) {
          ggRows[legUrl] = <AdultServer>[];
        }
      }

      final Future<void> mainLeg = ggLeg(source.url);
      await mainLeg.timeout(const Duration(seconds: 6),
          onTimeout: () {});
      if (ggSlug.trim().isNotEmpty &&
          (ggRows[source.url] ?? <AdultServer>[]).isEmpty) {
        final int ggLeftSec = 29 - ggClock.elapsed.inSeconds;
        if (ggLeftSec > 0) {
          await Future.wait(
                  <Future<void>>[mainLeg, ggLeg(twinUrl, twin: true)])
              .timeout(Duration(seconds: ggLeftSec),
                  onTimeout: () => <void>[]);
        }
      }
      final List<AdultServer> ggMerged = <AdultServer>[];
      final Set<String> ggSeen = <String>{};
      for (final String legUrl in <String>[source.url, twinUrl]) {
        for (final AdultServer r
            in ggRows[legUrl] ?? <AdultServer>[]) {
          if (r.playUrl.isEmpty || ggSeen.add(r.playUrl)) {
            ggMerged.add(r);
          }
        }
      }
      return ggMerged;
    }
  }
  final List<AdultServer> main =
      clean(await _resolveServersPage(source, source.url));
  if (main.isNotEmpty) return main;
  // MissAV only: _missavServers already walked ws -> ai ->
  // live inside one shared budget; the generic backup loop
  // below would re-run that whole walk per mirror and blow
  // raceResolve's 30 s cap, discarding every row.
  if (source.site == 'missav') return main;
  AdultSite? site;
  for (final AdultSite s in allAdultSites) {
    if (s.id == source.site) site = s;
  }
  if (site == null || site.backups.isEmpty) return main;
  final Uri? uri = Uri.tryParse(source.url);
  if (uri == null) return main;
  for (final List<String> b in site.backups) {
    if (b.isEmpty) continue;
    // JavGG only: javgg.net title paths (/jav/<slug>/) do not
    // exist on the javgg.com KVS backup (live 2026-12-26:
    // javgg.com/jav/star-687-.../ = 404; its titles are
    // /video/<id>/<slug>). Transplanting the path burned a
    // serial 7 s fetch + 10 s render after the main page's
    // own 7 + 10 s, past raceResolve's 30 s cap, which
    // discarded the whole source instead of returning empty
    // at ~17 s. Other mirrors keep the same-path fallback.
    if (source.site == 'javgg' &&
        b[0].contains('javgg.com') &&
        uri.path.startsWith('/jav/')) {
      continue;
    }
    final String url = '${b[0]}${uri.path}'
        '${uri.hasQuery ? '?${uri.query}' : ''}';
    if (url == source.url) continue;
    final List<AdultServer> got = clean(await _resolveServersPage(
        JavSource(source.site, url, source.tier,
            proven: source.uncensored),
        url));
    if (got.isNotEmpty) return got;
  }
  return main;
}

/// Preview/trailer/sample streams are never the full video: the
/// old javStreamIn junk list, plus DMM freepv sample hosts/paths
/// (_sm_w/_dmb_w sample mp4s carry no junk word) and FullPorn's
/// cast preview CDN. A 9 s trailer probing green used to outrank
/// the real (yellow) embed servers and Play Now played only it.
final RegExp _junkStreamUrlRe = RegExp(
    r'preview|trailer|teaser|sample|promo|thumb|poster|banner|'
    r'freepv|/pv/|_pv[._]|_sm_w|_dmb|dmm\.co\.jp|cast\.fullporn|favicon|'
    r'/ads?/|adserver|doubleclick|googlesyndication|exoclick|popads|'
    r'_fb\.mp4|/original_\d+\.mp4|video-preview|cdn77-image|'
    // Noodle meta contentUrl /videofile/ 404s and /tr_240p.mp4 rows
    // are RELATED videos; Trexporn c./vp/ rows are related previews
    // (main file is the <source data-src> cloudinary row); Eporner
    // gvideo unsigned mp4 403s (signed ladder via /xhr/video/).
    r'videofile/|/tr_\d+p\.mp4|c\.trexporn\.net/vp/|'
    r'gvideo\.eporner\.com',
    caseSensitive: false);

/// Old junk list OR the central ad filter (bridge.dart): ad-network
/// hosts (juicyads/trafficjunky/…), /ads/, preroll, MLBD guide and
/// preview-token shapes the substring list missed.
bool _isJunkStreamUrl(String u) =>
    _junkStreamUrlRe.hasMatch(u) || isAdStreamUrl(u);

/// Ad CDN hosts scraped from adult title pages: a one-letter first
/// label ("C" rows, Trexporn) or a click/track/banner/pop host is
/// an ad, never the video's server. Real tube CDNs carry a real
/// name (lp224519…, cdn…, stream…), so they survive.
bool _isJunkServerHost(String u) {
  final String h = _hostOf(u);
  if (h.isEmpty) return true;
  final String first = h.split('.').first;
  if (first.length < 2) return true;
  const Set<String> junk = <String>{
    'ad', 'ads', 'banner', 'click', 'track', 'go', 'pop', 'promo',
    'redirect', 'popunder', 'campaign', 'affiliate',
    // Image/asset CDNs scraped as servers ("Img" rows): a poster
    // host is never the video's server.
    'img', 'image', 'images', 'assets', 'static', 'thumb', 'thumbs',
    'poster', 'posters', 'favicon',
  };
  return junk.contains(first) ||
      first.startsWith('ads-') ||
      first.startsWith('click-') ||
      first.startsWith('track-') ||
      first.startsWith('banner-');
}

/// KVS get_file (FullPorn/HQPorner): the page's
/// /get_file/0/<token>.mp4/?v-acctoken=... URL (live shape
/// 2026-12-25; older /get_file/<id>/<hash>/.../<id>_720m.mp4/
/// too) only plays with the trailing slash AND the session
/// cookies the page fetch set (cookieless = 403, slash-less =
/// 404, both verified live); it then 302s to a signed, IP-bound
/// fpvcdn mp4 (206 + ftyp with cookies; the bare fpvcdn.com
/// shape answers 403 Wrong IP when the egress IP differs from
/// the one the redirect signed for). Resolve the redirect here
/// through the native fetch (CookieManager jar) and seat the
/// signed CDN file itself. 1 KB Range is enough for the final
/// URL + ftyp; 64 KB x 3 qualities at the CDN's speed=1.5
/// throttle burned the whole race budget (live: 7-10 s per row,
/// page fetch + resolve overran raceResolve's 20 s western cap
/// and EVERY row was discarded = Finding then Stream not
/// found, Problem 25). Hard 9 s bound here: page (<=7 s) +
/// resolve (<=9 s) stays inside that cap. '' = not proven; the
/// caller keeps the get_file row itself as the fallback (the
/// player presents jar cookies and the redirect re-signs for
/// the play-time IP), never a fake CDN URL.
Future<String> _resolveKvsGetFile(String url, String pageUrl) async {
  try {
    final Map<dynamic, dynamic>? native = await nativeHttpText(url,
            referer: pageUrl,
            headers: const <String, String>{'Range': 'bytes=0-1023'},
            timeoutSec: 8)
        .timeout(const Duration(seconds: 9), onTimeout: () => null);
    final String fin = '${native?['url'] ?? ''}';
    final int status = (native?['status'] as num?)?.toInt() ?? 0;
    if ((status == 200 || status == 206) &&
        fin.startsWith('http') &&
        !_isJunkStreamUrl(fin) &&
        !fin.contains('/get_file/')) {
      return fin;
    }
  } catch (e) {
    if (kDebugMode) debugPrint('kvs get_file resolve failed: $e');
  }
  return '';
}

/// KVS get_file rows (FullPorn/HQPorner) from a title page,
/// slash + ?v-acctoken= query preserved (dropping the token was
/// a proven 403, live 2026-12-24), download=true dup skipped,
/// redirect resolved to the signed CDN file (see
/// _resolveKvsGetFile). Candidates are play-ordered BEFORE the
/// cap (<=1080 highest first, >1080 last): page order is
/// 2160/720/480, so the old first-3 cap resolved the slowest
/// 2160 row and could drop a playable rung when 4 rungs exist.
/// A >1080 row is not resolved/seated when a <=1080 row exists
/// (1080p primary rule; resolving 2160 only burned budget).
/// Shared by the raw-page path and the hidden-render re-parse:
/// the render branch used to skip KVS entirely, so a JS-built
/// FullPorn page whose get_file rows only exist after render
/// resolved 0 servers.
Future<List<AdultServer>> _kvsServers(
    JavSource source, String html, String pageUrl, Set<String> seen) async {
  final List<AdultServer> kvs = <AdultServer>[];
  final Set<String> kvsSeen = <String>{};
  // KVS <source label="720p"> is the proven quality; the get_file
  // token and resolved CDN name often carry none, so rows used to
  // collapse to one quality-0 row and highest-first never held.
  final Map<String, int> kvsLabel = <String, int>{};
  for (final RegExpMatch m in RegExp(
          r'''<source[^>]*src=["']([^"']+/get_file/[^"']+)["'][^>]*label=["'](\d{3,4})p?["']''',
          caseSensitive: false)
      .allMatches(html)) {
    kvsLabel[(m.group(1) ?? '').split('?').first] =
        int.tryParse(m.group(2) ?? '0') ?? 0;
  }
  // Same tag, label before src (attr order is not guaranteed).
  for (final RegExpMatch m in RegExp(
          r'''<source[^>]*label=["'](\d{3,4})p?["'][^>]*src=["']([^"']+/get_file/[^"']+)["']''',
          caseSensitive: false)
      .allMatches(html)) {
    kvsLabel[(m.group(2) ?? '').split('?').first] =
        int.tryParse(m.group(1) ?? '0') ?? 0;
  }
  // JavGG (live 2026-12-26, PARATHD-4425): the page carries 17+
  // get_file URLs — related-video *_preview.mp4 rows and the
  // event_reporting2 beacon (<id>.mp4, answers a 37-byte GIF =
  // player PARSING_CONTAINER_UNSUPPORTED on phone). Page-order
  // cap + quality dedupe seated the beacon and dropped the real
  // file. Only the flashvars video_url* fields are the video
  // (7513_720p.mp4/?v-acctoken=... 302s to the CDN, cookie/
  // referer-free). Other KVS sites keep the generic scan.
  final bool javgg = source.site == 'javgg';
  final Set<String> javggFiles = <String>{
    if (javgg)
      for (final RegExpMatch m in RegExp(
              r'''video_url(?:_\w+)?:\s*["'](https?://[^"']+/get_file/[^"']+)["']''',
              caseSensitive: false)
          .allMatches(html))
        (m.group(1) ?? '').split('?').first,
  };
  // JavGG splits one code into part pages (slug ...-amemiya,
  // ...-amemiya-2 .. -7, each ~15 min): label the part and rank
  // part 1 first instead of 7 identical 'JavGG 720p' rows with
  // part 5 as best. No suffix = part 1 / single video.
  final int javggPart = javgg
      ? (int.tryParse(RegExp(r'-(\d{1,2})/?$')
                  .firstMatch(Uri.tryParse(source.url)?.path ?? '')
                  ?.group(1) ??
              '') ??
          1)
      : 1;
  for (final RegExpMatch m in RegExp(
          r'''https?://[^\s"'<>\\]+?/get_file/[^\s"'<>\\]+?\.(?:mp4|m3u8)/?(?:\?[^\s"'<>\\]*)?''',
          caseSensitive: false)
      .allMatches(html)) {
    String u = m.group(0) ?? '';
    if (u.contains('download=true') || _isJunkStreamUrl(u)) continue;
    if (javgg && javggFiles.isNotEmpty &&
        !javggFiles.contains(u.split('?').first)) {
      continue;
    }
    // Flashvars shape changed: still never seat a preview or the
    // event beacon (bare <video-id>.mp4, no quality suffix).
    if (javgg &&
        javggFiles.isEmpty &&
        (u.contains('_preview.') ||
            RegExp(r'/(\d+)\.mp4(?:[/?]|$)').hasMatch(u))) {
      continue;
    }
    // KVS needs the trailing slash (slash-less = 404): restore it
    // before the query when the page omitted it.
    if (!u.contains('.mp4/') && !u.contains('.m3u8/')) {
      final int qi = u.indexOf('?');
      u = qi < 0 ? '$u/' : '${u.substring(0, qi)}/${u.substring(qi)}';
    }
    // Same get_file under a query variant is one row, not two.
    if (!kvsSeen.add(u.split('?').first)) continue;
    final int q = kvsLabel[u.split('?').first] ?? _qualityOf(u);
    kvs.add(AdultServer(
        site: source.site,
        pageUrl: source.url,
        // Unknown quality is no label, never 'FullPorn 0p'.
        name: _qualityLabel(
            javgg && javggPart > 1
                ? '${source.name} Part $javggPart'
                : source.name,
            q),
        streamUrl: u,
        quality: q,
        uncensored: source.uncensored,
        // JavGG part-major rank, shared with the javgg.net
        // embed rows (6 + (part-1)*10 + host order): every
        // Part 1 server (KVS direct file first) queues before
        // any Part 2 server when catalogue part pages and the
        // live .net source merge on one card. The old 5+part
        // seated catalogue Part 2 (7) ahead of live Part 1
        // f4scom (10), so a Part 1 failure auto-nexted into
        // Part 2. Other KVS sites keep their rank.
        // Step 6 per part, capped under the rank-60 junk line, so
        // Part 7+ is never dropped; direct file stays ahead of the
        // same part's embeds (no +2 for 1080p+ here).
        rank: javgg
            ? min(59, 5 + (javggPart - 1) * 6)
            : (q > 1080 ? 7 : 5)));
    if (kvs.length >= 6) break;
  }
  if (kvs.isEmpty) return kvs;
  kvs.sort((AdultServer a, AdultServer b) {
    if (a.rank != b.rank) return a.rank.compareTo(b.rank);
    return b.quality.compareTo(a.quality);
  });
  final bool hasPlayableRung =
      kvs.any((AdultServer s) => s.quality <= 1080);
  final List<AdultServer> picked = <AdultServer>[
    for (final AdultServer s in kvs)
      if (!hasPlayableRung || s.quality <= 1080) s,
  ].take(3).toList();
  await Future.wait(picked.map((AdultServer s) async {
    final String fin = await _resolveKvsGetFile(s.streamUrl, pageUrl);
    // Proven CDN file replaces the get_file row; unproven keeps
    // the get_file URL (player jar-cookie redirect fallback).
    if (fin.isNotEmpty) s.streamUrl = fin;
    seen.add(s.streamUrl);
    seen.add(s.streamUrl.split('?').first);
  }));
  // One row per quality (best first), no "0p" label ever. Quality
  // can also live in the resolved CDN name (_720.mp4).
  final Set<int> kvsQualities = <int>{};
  final List<AdultServer> kvsRows = <AdultServer>[];
  for (final AdultServer s in picked) {
    if (_isJunkStreamUrl(s.streamUrl)) continue;
    final int q = s.quality > 0 ? s.quality : _qualityOf(s.streamUrl);
    if (q > 0 && !kvsQualities.add(q)) continue;
    kvsRows.add(AdultServer(
        site: s.site,
        pageUrl: s.pageUrl,
        name: _qualityLabel(
            javgg && javggPart > 1
                ? '${source.name} Part $javggPart'
                : source.name,
            q),
        streamUrl: s.streamUrl,
        quality: q,
        uncensored: s.uncensored,
        rank: s.rank));
  }
  kvsRows.sort((AdultServer a, AdultServer b) {
    if (a.rank != b.rank) return a.rank.compareTo(b.rank);
    return b.quality.compareTo(a.quality);
  });
  return kvsRows;
}


/// Western title-page server parsers (live-verified 2026-12-24).
/// The generic scrape seated preview/related/ad rows and missed
/// every JS/XHR player: XVideos/XNXX html5player HLS+High (Low is
/// 240p, dropped), Pornhub embed mediaDefinitions (detail page
/// 403s in VM, public embed answers; its mp4 entry is a JSON
/// ladder endpoint), Eporner /xhr/video/ signed ladder (page
/// vid+hash, hash re-encoded base36 chunks like its player JS;
/// unsigned gvideo mp4 403s), Noodlemagazine JW "sources" ladder
/// (meta videofile 404s, tr_ rows are related), Sxyprn vidsnfo
/// decode (its own main2.js getvsrc transform). Rows are
/// highest-first, at most 3 (highest + fallbacks) so probing
/// stays inside the 1-2 s click-to-play budget. Empty = caller
/// falls through to generic scrape / hidden render / Verify.
Future<List<AdultServer>> _westernServers(
    JavSource source, String html, String pageUrl,
    {Stopwatch? pornhubClock}) async {
  final List<AdultServer> rows = <AdultServer>[];
  void add(String url, int quality, int rank, {String label = ''}) {
    String u = _unescape(url.trim());
    if (u.startsWith('//')) u = 'https:$u';
    if (!u.startsWith('http') || _isJunkStreamUrl(u)) return;
    if (rows.any((AdultServer r) => r.streamUrl == u)) return;
    rows.add(AdultServer(
        site: source.site,
        pageUrl: source.url,
        name: label.isEmpty
            ? _qualityLabel(source.name, quality)
            : '${source.name} $label',
        streamUrl: u,
        quality: quality,
        uncensored: source.uncensored,
        rank: rank,
        referer: pageUrl));
  }

  // Ladder rows: 1080p primary (Ruposh rule), then lower rungs,
  // >1080 last as an extra, never the first tap on a 50 Mbps line
  // (FullPorn/Eporner 2160p rows used to win Play Now and buffer).
  // Keep 4 so the >1080 extra survives beside 1080/720/480.
  void ladder(List<(int, String)> rungs) {
    rungs.sort(((int, String) a, (int, String) b) {
      final bool ah = a.$1 > 1080;
      final bool bh = b.$1 > 1080;
      if (ah != bh) return ah ? 1 : -1;
      return b.$1.compareTo(a.$1);
    });
    for (final (int, String) r in rungs.take(4)) {
      add(r.$2, r.$1, r.$1 > 1080 ? 7 : 5);
    }
  }

  switch (source.site) {
    case 'xnxx':
      // XNXX only (Ruposh 2026-12-25: highest quality first,
      // 360p was starting). Live shape: setVideoHLS is a master
      // playlist whose variants are the real ladder (1080/480/
      // 360, RESOLUTION + hls-<q>p-*.m3u8 lines, master 200
      // mpegurl); setVideoUrlHigh/Low are the SAME mp4_sd file
      // (the 360p that headed the queue). Seating only the
      // quality-0 master + mp4_sd let the green mp4 win Best
      // match while HLS probed. Seat every master variant as
      // its own fixed-rung row, highest first, so Play Now
      // starts at the real highest rung (no ABR ramp from
      // 360/480) and auto-next descends; master stays as the
      // adaptive fallback, mp4_sd last. Master fetch/parse
      // miss = old rows exactly (master rank 4, High rank 5).
      String? grabXn(String fn) => RegExp(
              "setVideo$fn\\s*\\(\\s*['\"]([^'\"]+)['\"]\\s*\\)")
          .firstMatch(html)
          ?.group(1);
      final String? xnHls = grabXn('HLS');
      final String? xnHigh = grabXn('UrlHigh');
      final List<(int, String)> xnRungs = <(int, String)>[];
      if (xnHls != null) {
        try {
          final AdultFetchResult master = await adultGet(
                  _unescape(xnHls.trim()),
                  timeoutSec: 6,
                  referer: pageUrl)
              .timeout(const Duration(seconds: 7),
                  onTimeout: () => AdultFetchResult(0, '', ''));
          if (master.ok && master.body.contains('#EXT-X-STREAM-INF')) {
            final List<String> lines = master.body.split('\n');
            final Set<int> xnQ = <int>{};
            for (int i = 0; i < lines.length; i++) {
              final RegExpMatch? res = RegExp(
                      r'#EXT-X-STREAM-INF:[^\n]*RESOLUTION=(\d+)x(\d+)')
                  .firstMatch(lines[i]);
              if (res == null) continue;
              String variant = '';
              for (int j = i + 1; j < lines.length; j++) {
                final String t = lines[j].trim();
                if (t.isEmpty || t.startsWith('#')) continue;
                variant = t;
                break;
              }
              if (variant.isEmpty) continue;
              // Rung label is the variant filename's own quality
              // (hls-1080p-*.m3u8; portrait 1080x1920 is 1080p),
              // else the smaller RESOLUTION side. Never invented.
              int q = _qualityOf(variant);
              if (q == 0) {
                final int w = int.tryParse(res.group(1) ?? '0') ?? 0;
                final int h = int.tryParse(res.group(2) ?? '0') ?? 0;
                q = w < h ? w : h;
              }
              if (q <= 0 || !xnQ.add(q)) continue;
              xnRungs.add((
                q,
                Uri.parse(_unescape(xnHls.trim()))
                    .resolve(variant)
                    .toString()
              ));
            }
          }
        } catch (e) {
          if (kDebugMode) debugPrint('xnxx hls master parse failed: $e');
        }
      }
      if (xnRungs.isNotEmpty) {
        xnRungs.sort(((int, String) a, (int, String) b) =>
            b.$1.compareTo(a.$1));
        for (final (int, String) r in xnRungs) {
          add(r.$2, r.$1, 5);
        }
        // Adaptive master behind the fixed rungs, quality = its
        // real top rung (honest: it can reach that height).
        add(xnHls!, xnRungs.first.$1, 6, label: 'HLS');
        if (xnHigh != null) add(xnHigh, _qualityOf(xnHigh), 8, label: 'MP4');
      } else {
        if (xnHls != null) add(xnHls, 0, 4, label: 'HLS');
        if (xnHigh != null) add(xnHigh, _qualityOf(xnHigh), 5);
        if (rows.isEmpty) {
          final String? low = grabXn('UrlLow');
          if (low != null) add(low, 240, 8, label: '240p');
        }
      }
      break;
    case 'xvideos':
      // Old TubeDirect.xvideos shape: setVideo<Name>( '...' ) with
      // either quote and optional spaces, no html5player. prefix
      // required. The narrowed exact-single-quote regex missed
      // every spacing/quote variant the rendered page can carry
      // (Part7/24: Finding, then Stream not found).
      String? grab(String fn) => RegExp(
              "setVideo$fn\\s*\\(\\s*['\"]([^'\"]+)['\"]\\s*\\)")
          .firstMatch(html)
          ?.group(1);
      final String? hls = grab('HLS');
      final String? high = grab('UrlHigh');
      // HLS is adaptive up to the real max; High mp4 is the fast
      // progressive fallback. Low (240p) seats only when it is
      // the ONLY row (old TubeDirect kept it last): a playable
      // 240p beats Stream not found, and it never outranks HLS/
      // High. The HLS label matters: HLS + High (mp4_sd) are
      // both quality-0 rows and the detail dedupe dropped the
      // mp4 fallback.
      if (hls != null) add(hls, 0, 4, label: 'HLS');
      if (high != null) add(high, _qualityOf(high), 5);
      if (rows.isEmpty) {
        final String? low = grab('UrlLow');
        if (low != null) add(low, 240, 8, label: '240p');
      }
      break;
    case 'pornhub':
      // mediaDefinitions shape (captured Shorties JSON, same
      // generator): only ONE entry carries height/width
      // ({"group":1,"height":1080,...,"format":"hls",
      // "videoUrl":...,"quality":"1080"}); every other rung is
      // {"format":"hls","quality":"720","videoUrl":...} and the
      // mp4 entry is {"format":"mp4","quality":[240,...],
      // "videoUrl":".../video/get_media?..."}. The old regex
      // required height before format,videoUrl in that exact
      // order/spacing, so it seated at most that one HLS rung,
      // never the mp4 ladder, and 0 rows whenever that entry
      // was absent/empty/reordered (Stream not found, Beta 138).
      // Parse each definition object on its own fields instead.
      final List<(int, String)> mp4 = <(int, String)>[];
      final Set<int> hlsQ = <int>{};
      String ladderUrl = '';
      void parseDefs(String body) {
        if (body.isEmpty) return;
        String scope = _unescape(body).replaceAll(r'\"', '"');
        // Scope to the first mediaDefinitions array (flashvars =
        // the main video): a whole-page scan can seat a related
        // video's definitions. Balanced scan, string-aware
        // (quality arrays nest brackets inside the array).
        final int mi = scope.indexOf('"mediaDefinitions"');
        if (mi >= 0) {
          final int open = scope.indexOf('[', mi);
          if (open >= 0) {
            int depth = 0;
            bool inStr = false;
            bool esc = false;
            int end = -1;
            for (int i = open; i < scope.length; i++) {
              final String c = scope[i];
              if (inStr) {
                if (esc) {
                  esc = false;
                } else if (c == r'\') {
                  esc = true;
                } else if (c == '"') {
                  inStr = false;
                }
              } else if (c == '"') {
                inStr = true;
              } else if (c == '[') {
                depth++;
              } else if (c == ']' && --depth == 0) {
                end = i;
                break;
              }
            }
            if (end > open) scope = scope.substring(open, end + 1);
          }
        }
        int field(String obj, String name) =>
            int.tryParse(RegExp('"$name"\\s*:\\s*"?(\\d{2,4})')
                    .firstMatch(obj)
                    ?.group(1) ??
                '') ??
            0;
        for (final RegExpMatch m
            in RegExp(r'\{[^{}]*\}').allMatches(scope)) {
          final String obj = m.group(0) ?? '';
          final String fmt = (RegExp(r'"format"\s*:\s*"(\w+)"')
                      .firstMatch(obj)
                      ?.group(1) ??
                  '')
              .toLowerCase();
          final String u = _unescape(
              RegExp(r'"videoUrl"\s*:\s*"([^"]+)"')
                      .firstMatch(obj)
                      ?.group(1) ??
                  '');
          if (fmt.isEmpty || !u.startsWith('http')) continue;
          // quality is the rung ("720"/720); "quality":[240,...]
          // is the mp4 ladder entry, not a rung. height alone
          // mislabels vertical (1920x1080 = 1080 quality), so it
          // only backs up via the smaller frame side, then the
          // 1080P_ token _qualityOf cannot see (no \b before _).
          int q = field(obj, 'quality');
          if (q == 0) {
            final int h = field(obj, 'height');
            final int w = field(obj, 'width');
            q = (h > 0 && w > 0) ? (h < w ? h : w) : h;
          }
          if (q < 144 || q > 2160) {
            q = int.tryParse(RegExp(r'(\d{3,4})[Pp]_')
                        .firstMatch(u)
                        ?.group(1) ??
                    '') ??
                _qualityOf(u);
          }
          if (fmt == 'hls') {
            // HLS primary: mp4 ladder endpoint is one-shot
            // signed and its file can 474; HLS probed 200 live
            // 2026-12-24. Every rung seats, so a dead/slow top
            // rung auto-nexts instead of Stream not found. One
            // row per quality (height entry + quality entry can
            // both be 1080) and >1080 demoted here, because the
            // embed-first return in _resolveServersPage bypasses
            // the western one-per-quality clean at its end.
            if (u.contains('.m3u8') && (q == 0 || hlsQ.add(q))) {
              add(u, q, q > 1080 ? 7 : 4);
            }
          } else if (fmt == 'mp4') {
            if (u.contains('.mp4') && !u.contains('/get_media')) {
              mp4.add((q, u));
            } else {
              // get_media returns the JSON quality ladder itself
              // (or []); freshest token wins, fetched below only
              // when no HLS rung exists.
              ladderUrl = u;
            }
          }
        }
      }

      parseDefs(html);
      if (rows.isEmpty) {
        // No HLS from the detail/rendered page (403/age-gate
        // body can still contain the word mediaDefinitions, so
        // gating the embed fetch on that word seated 0 rows):
        // the public embed answers where the detail 403s.
        // viewkey is not hex-only: ph5c56aa1268005-style keys
        // never matched [0-9a-fA-F]+, so those cards never even
        // fetched the embed. /embed/ and /shorties/ source
        // shapes carry the same key in the path.
        final String? key = RegExp(
                r'(?:viewkey=|/embed/|/shorties/)([0-9a-zA-Z]+)')
            .firstMatch(source.url)
            ?.group(1) ??
            RegExp(r'viewkey=([0-9a-zA-Z]+)')
                .firstMatch(html)
                ?.group(1);
        if (key != null) {
          // Dart-first desktop + age cookie, like the listing:
          // adultGet's native-first answer could be the phone-UA
          // wall, authoritative, and the embed never retried.
          // Shared resolve budget ending at 23 s (3 s reserve
          // under raceResolve's 26 s western cap): embed keeps
          // a ladder share, a repeat embed call on the detail/
          // render path spends only what is left. Content
          // proof = mediaDefinitions, so a 200 age wall gets
          // the native leg instead of seating 0 rows.
          final int embBudget = pornhubClock == null
              ? 12
              : (_pornhubLeftSec(pornhubClock, 23) - 6).clamp(0, 13);
          if (embBudget >= 3) {
            final AdultFetchResult emb = await _pornhubGet(
                'https://www.pornhub.com/embed/$key',
                timeoutSec: embBudget,
                nativeReserveSec: 2,
                usableWhen: (AdultFetchResult r) =>
                    r.ok &&
                    !r.blocked &&
                    r.body.contains('mediaDefinitions'));
            if (emb.ok) parseDefs(emb.body);
            if (rows.isEmpty) {
              // Alternate-host embed hedge: www walled/slow on
              // this VPN exit, de serves the same embed page
              // (live 2026-12-26). Only what the shared budget
              // still holds, never past it.
              final int altBudget = pornhubClock == null
                  ? 8
                  : _pornhubLeftSec(pornhubClock, 23).clamp(0, 8);
              if (altBudget >= 3) {
                final AdultFetchResult alt = await _pornhubGet(
                    'https://de.pornhub.com/embed/$key',
                    timeoutSec: altBudget,
                    nativeReserveSec: 2,
                    usableWhen: (AdultFetchResult r) =>
                        r.ok &&
                        !r.blocked &&
                        r.body.contains('mediaDefinitions'));
                if (alt.ok) parseDefs(alt.body);
              }
            }
          }
        }
      }
      if (rows.isEmpty && ladderUrl.isNotEmpty) {
        // Ladder fetch is sequential budget (raceResolve caps a
        // western source at 26 s and discards late rows): with
        // HLS rungs seated it only delayed first play for a
        // fallback that can answer [] / 474. No HLS = fetch it,
        // inside the same shared 23 s budget. Content proof =
        // ladder JSON, so a 200 wall gets the native leg.
        // Ladder entries carry quality, not height.
        final int ladBudget = pornhubClock == null
            ? 9
            : _pornhubLeftSec(pornhubClock, 23).clamp(0, 9);
        final AdultFetchResult lad = ladBudget >= 3
            ? await _pornhubGet(ladderUrl,
                timeoutSec: ladBudget,
                nativeReserveSec: 2,
                usableWhen: (AdultFetchResult r) =>
                    r.ok &&
                    !r.blocked &&
                    (r.body.trimLeft().startsWith('[') ||
                        r.body.contains('"videoUrl"')))
            : AdultFetchResult(0, '', ladderUrl);
        if (lad.ok) {
          for (final RegExpMatch lm
              in RegExp(r'\{[^{}]*\}').allMatches(_unescape(lad.body))) {
            final String obj = lm.group(0) ?? '';
            final String u = _unescape(
                RegExp(r'"videoUrl"\s*:\s*"([^"]+)"')
                        .firstMatch(obj)
                        ?.group(1) ??
                    '');
            if (!u.startsWith('http') || !u.contains('.mp4')) continue;
            int q = int.tryParse(
                    RegExp(r'"(?:quality|height)"\s*:\s*"?(\d{2,4})')
                            .firstMatch(obj)
                            ?.group(1) ??
                        '') ??
                0;
            if (q < 144 || q > 2160) q = _qualityOf(u);
            mp4.add((q, u));
          }
        }
      }
      // mp4 twin of a seated HLS quality is a duplicate row
      // (western clean dropped it; embed-first bypasses that).
      ladder(mp4
          .where(((int, String) r) => r.$1 == 0 || !hlsQ.contains(r.$1))
          .toList());
      break;
    case 'eporner':
      // Single-point failure was the whole bug (Part7/23,70): one
      // regex pair on the detail page + one xhr try, and any miss
      // (truncated/consent detail HTML, xhr timeout/403, detail
      // fetch itself dead) seated 0 rows — the only generic-scrape
      // stream is the unsigned gvideo mp4, junk-filtered, and
      // western detail has no Verify row, so Play Now read
      // "Stream not found". Live 2026-12-25: detail+embed carry
      // the same vid/hash, xhr embed=true/false both answer the
      // signed ladder (vid-*-cdn mp4 206 ftyp, dash HLS segment
      // 206 TS), gvideo unsigned 403s.
      final String? Function(String, String, String) epField =
          (String body, String field, String value) => RegExp(
                  "EP\\.video\\.player\\.$field\\s*=\\s*['\"]($value)['\"]")
              .firstMatch(body)
              ?.group(1);
      // The vid is in the title URL itself (/video-<id>/slug/):
      // never depend on the detail HTML for it.
      String? vid = epField(html, 'vid', r'[A-Za-z0-9_-]+') ??
          RegExp(r'/video-([A-Za-z0-9_-]+)(?:/|$)')
              .firstMatch(source.url)
              ?.group(1) ??
          RegExp(r'/embed/([A-Za-z0-9_-]+)(?:/|$)')
              .firstMatch(source.url)
              ?.group(1);
      String? hash = epField(html, 'hash', r'[0-9a-fA-F]{32}');
      if (vid != null && hash == null) {
        // Embed page is ~12 KB (detail ~138 KB, hash at ~90 KB):
        // a truncated/blocked detail still yields the same hash
        // here, and this is the only route when the detail fetch
        // itself failed (caller passes empty html, like Pornhub).
        final AdultFetchResult emb = await adultGet(
            'https://www.eporner.com/embed/$vid/',
            timeoutSec: 6,
            referer: pageUrl);
        if (emb.ok) {
          final String ehtml = _unescape(emb.body);
          vid = epField(ehtml, 'vid', r'[A-Za-z0-9_-]+') ?? vid;
          hash = epField(ehtml, 'hash', r'[0-9a-fA-F]{32}');
        }
      }
      if (vid != null && hash != null) {
        // Player JS: each 8-hex chunk -> base36, concatenated.
        final StringBuffer enc = StringBuffer();
        for (int i = 0; i < 32; i += 8) {
          enc.write(int.parse(hash.substring(i, i + 8), radix: 16)
              .toRadixString(36));
        }
        // Two tries, 7 s each (page 7 + xhr 12 + render 10 used
        // to blow raceResolve's western cap and discard found
        // rows): embed=true first, then embed=false with the
        // XHR header its own player sends. A code!=0 /
        // available:false body carries an 'auto' mp4 row that is
        // not a playable ladder — never seat it, retry instead.
        for (final bool embed in const <bool>[true, false]) {
          if (rows.isNotEmpty) break;
          final AdultFetchResult xhr = await adultGet(
              'https://www.eporner.com/xhr/video/$vid?hash=$enc'
              '&domain=www.eporner.com&pixelRatio=1&playerWidth=640'
              '&playerHeight=360&fallback=false&embed=$embed'
              '&supportedFormats=mp4,hls',
              timeoutSec: 7,
              referer: pageUrl,
              headers: const <String, String>{
                'X-Requested-With': 'XMLHttpRequest',
              });
          if (!xhr.ok) continue;
          try {
            final dynamic data = jsonDecode(xhr.body);
            if (data is! Map || data['available'] == false) continue;
            final dynamic sources = data['sources'];
            if (sources is Map) {
              final List<(int, String)> mp4 = <(int, String)>[];
              final dynamic mp4Map = sources['mp4'];
              if (mp4Map is Map) {
                mp4Map.forEach((dynamic k, dynamic v) {
                  if (v is Map) {
                    // Quality from labelShort, else the rung key
                    // ('1080p HD'): a missing labelShort made
                    // every row quality-0 and broke best-first.
                    int q = _qualityOf('${v['labelShort'] ?? ''}');
                    if (q == 0) q = _qualityOf('$k');
                    mp4.add((q, '${v['src'] ?? ''}'));
                  }
                });
              }
              ladder(mp4);
              final dynamic hlsMap = sources['hls'];
              if (hlsMap is Map && hlsMap['auto'] is Map) {
                add('${(hlsMap['auto'] as Map)['src'] ?? ''}', 0, 6);
              }
            }
          } catch (e) {
            if (kDebugMode) debugPrint('eporner xhr parse failed: $e');
          }
        }
      }
      break;
    case 'noodlemagazine':
      final List<(int, String)> rungs = <(int, String)>[];
      // JW sources shape varies: label "720"/"720p", either key
      // order, single or double quotes, spaces. The exact-shape
      // regex found 0 rows on the phone title (Stream not found).
      for (final RegExpMatch m in RegExp(
              r'''["']file["']\s*:\s*["']([^"']+)["'][^}]{0,120}?["']label["']\s*:\s*["']?(\d{3,4})''')
          .allMatches(html)) {
        rungs.add((
          int.tryParse(m.group(2) ?? '0') ?? 0,
          _unescape(m.group(1) ?? '')
        ));
      }
      for (final RegExpMatch m in RegExp(
              r'''["']label["']\s*:\s*["']?(\d{3,4})p?["']?[^}]{0,120}?["']file["']\s*:\s*["']([^"']+)["']''')
          .allMatches(html)) {
        rungs.add((
          int.tryParse(m.group(1) ?? '0') ?? 0,
          _unescape(m.group(2) ?? '')
        ));
      }
      // Noodle ladder (Part8/29, live shape 2026-12-25:
      // vid_720p/480p/360p/240p.mp4?rs=<token> on
      // cdn.pvvstream.pro): dedupe by quality (both regex
      // orders + a related-video sources block seated twin
      // rungs), 1080-capped highest first, and rank the low
      // rungs last (240p rank 8 like XNXX Low) so a status
      // tie can never head the queue with 240p. 240p stays as
      // the last fallback, never dropped, never Best match
      // while a higher rung is usable (see _ladderFirst).
      rungs.sort(((int, String) a, (int, String) b) {
        final int aq = a.$1 > 1080 ? 1080 : a.$1;
        final int bq = b.$1 > 1080 ? 1080 : b.$1;
        if (aq != bq) return bq.compareTo(aq);
        return a.$1.compareTo(b.$1);
      });
      final Set<int> noodleQ = <int>{};
      for (final (int, String) r in rungs) {
        if (r.$1 <= 0 || !noodleQ.add(r.$1)) continue;
        add(r.$2, r.$1,
            r.$1 >= 720
                ? 5
                : r.$1 >= 480
                    ? 6
                    : r.$1 >= 360
                        ? 7
                        : 8);
        if (noodleQ.length >= 4) break;
      }
      break;
    case 'pissvids':
      // Dedicated ladder parser (Part9/74-76). Live 2026-12-25
      // (GIO911 /watch/35370, Veronica Leal /watch/62406,
      // Alicia Trece /watch/653107): the detail page carries
      // <video><source src="https://cdn77-video.gtflixtv.com/
      // <token>,<expiry>/<hash>/5/<a>/<b>/<rung>/1.mp4"
      // size="1080"> x4 (360/576/720/1080, page order varies),
      // plus related-video previews on cdn77-video-preview.*
      // (junk, add() drops them). Quality is ONLY the size=
      // attr; the CDN path carries no quality token. This site
      // had no western case, so resolve relied on the generic
      // scrape + <source> upgrade on the raw page — and the
      // hidden-render re-parse (slow/blocked detail fetch)
      // never re-runs that scrape, so it seated at most
      // extractDirectStream's single page-order rung (576/360,
      // quality 0) or nothing: Stream not found, retry loop.
      // Parse the ladder here so raw AND rendered pages seat
      // highest-first (ladder(): 1080 primary, >1080 last);
      // the final western cut keeps highest + one fallback.
      final List<(int, String)> pvRungs = <(int, String)>[];
      for (final RegExpMatch m in RegExp(
              r'''<source\b[^>]*>''', caseSensitive: false)
          .allMatches(html)) {
        final String tag = m.group(0) ?? '';
        final String u = RegExp(r'''(?:src|data-src)=["']([^"']+)["']''',
                    caseSensitive: false)
                .firstMatch(tag)
                ?.group(1) ??
            '';
        // Related-video preview <source> must not claim its
        // quality slot in the dedupe below before add() drops
        // it as junk, or the real rung of that quality is lost.
        if (u.isEmpty || _isJunkStreamUrl(u)) continue;
        int q = int.tryParse(RegExp(r'''size=["'](\d{3,4})["']''')
                    .firstMatch(tag)
                    ?.group(1) ??
                '') ??
            0;
        if (q < 144 || q > 2160) q = _qualityOf(u);
        pvRungs.add((q, u));
      }
      // One row per quality, best first; a quality-0 twin of a
      // sized rung is the same file under no label, never a
      // second row. Unknown-quality rows keep only when no
      // sized rung exists (honest label, still playable).
      final bool pvSized = pvRungs.any(((int, String) r) => r.$1 > 0);
      final Set<int> pvQ = <int>{};
      ladder(<(int, String)>[
        for (final (int, String) r in pvRungs)
          if ((!pvSized || r.$1 > 0) && pvQ.add(r.$1)) r,
      ]);
      if (rows.isEmpty) {
        // Rendered DOM can collapse the player to a bare
        // <video src=".../1.mp4"> (current rung only, no
        // <source> children): seat that file, never 0 rows.
        final String v = RegExp(
                    r'''<video\b[^>]*(?:src|data-src)=["']([^"']+)["']''',
                    caseSensitive: false)
                .firstMatch(html)
                ?.group(1) ??
            '';
        if (v.isNotEmpty) add(v, _qualityOf(v), 5);
      }
      break;
    case 'sxyprn':
      // main2.js getvsrc: $('.vidsnfo').data('vnfo') is a
      // {postid: '/cdn/xx/<a>/<b>/<expiry>/<hash>/<file>.vid'}
      // map; each pid's player gets its own decoded src (combo
      // posts carry several pids). The old parse required the
      // raw single-quoted attribute data-vnfo='{...}' and took
      // values.first: (1) the hidden-render rescue serialises
      // the attribute double-quoted with &quot; entities, which
      // _unescape turns into data-vnfo="{"id":"/cdn/..."}" —
      // the single-quote regex matched nothing there, exactly
      // on the 403 posts that need the render (live 2026-12-25:
      // ~half of plain post fetches answer 403, referer or not);
      // (2) values.first can seat a combo sibling's video, not
      // this post's; (3) boo() signs with window.location.host,
      // so a www./mirror page host must sign as itself, not a
      // hardcoded sxyprn.com. Parse the JSON entries in every
      // quoting, prefer this post's pid, validate the shape
      // before seating (a shifted segment list used to seat a
      // silently dead URL as the only row).
      final String postId = RegExp(r'/post/([a-z0-9]+)\.html',
                  caseSensitive: false)
              .firstMatch(pageUrl)
              ?.group(1) ??
          RegExp(r'''data-postid=["']([a-z0-9]+)''')
              .firstMatch(html)
              ?.group(1) ??
          '';
      final Map<String, String> vnfo = <String, String>{};
      for (final RegExpMatch m in RegExp(
              r'''(?:&quot;|")([a-z0-9]{6,})(?:&quot;|")\s*:\s*(?:&quot;|")((?:https?://[^"/]+)?/cdn/(?:[^/"'\s<>]+/){5}[^/"'\s<>]+\.vid)(?:&quot;|")''')
          .allMatches(html)) {
        vnfo[m.group(1)!] = m.group(2)!;
      }
      if (vnfo.isEmpty) {
        // Bare encoded path (attribute stripped by a render /
        // sanitiser): the /cdn/.../*.vid shape is the vnfo
        // value itself; first one only, never related rows.
        final String? bare = RegExp(
                r'''/cdn/(?:[^/"'\s<>]+/){5}[^/"'\s<>]+\.vid''')
            .firstMatch(html)
            ?.group(0);
        if (bare != null) vnfo[''] = bare;
      }
      final String? encoded = vnfo[postId] ??
          (postId.isEmpty && vnfo.isNotEmpty ? vnfo.values.first : null);
      if (encoded != null) {
        final String path = encoded.replaceFirst(
            RegExp(r'^https?://[^/]+'), '');
        final List<String> tmp = path.split('/');
        int digitSum(String v) => v
            .replaceAll(RegExp(r'[^0-9]'), '')
            .split('')
            .fold(0, (int a, String c) => a + int.parse(c));
        final int? expiry =
            tmp.length == 8 ? int.tryParse(tmp[5]) : null;
        if (tmp.length == 8 &&
            tmp[0].isEmpty &&
            tmp[1].startsWith('cdn') &&
            expiry != null &&
            tmp[7].endsWith('.vid')) {
          final String pageHost =
              Uri.tryParse(pageUrl)?.host.toLowerCase() ?? '';
          final String host = pageHost.endsWith('sxyprn.com')
              ? pageHost
              : 'sxyprn.com';
          final String boo = base64Encode(utf8.encode(
                  '${digitSum(tmp[6])}-$host-${digitSum(tmp[7])}'))
              .replaceAll('+', '-')
              .replaceAll('/', '_')
              .replaceAll('=', '.');
          tmp[1] = '${tmp[1]}8/$boo';
          tmp[5] = '${expiry - digitSum(tmp[6]) - digitSum(tmp[7])}';
          add('https://$host${tmp.join('/')}', 0, 5);
        }
      }
      // Title Vidara fallback (live 2026-12-25): many posts carry
      // their own vidara.so/v/<id> in the post title (PostEditTA /
      // h1 anchor) — that IS this video on a second host, while
      // every vidara link further down is a related post's. Seat
      // the embed form behind the native .vid (rank 6) so a
      // trafficdeposit refusal auto-nexts to a real server
      // instead of the related-thumbnail rows below. Only the
      // title block is read; no title link = no row, never a
      // related post's video.
      // Both title blocks: PostEditTA present without a vidara
      // link must not hide the h1's own link.
      final String titleBlock = <String>[
        RegExp(r"PostEditTA'>(.*?)</textarea>", dotAll: true)
                .firstMatch(html)
                ?.group(1) ??
            '',
        RegExp(r'<h1[^>]*>(.*?)</h1>', dotAll: true)
                .firstMatch(html)
                ?.group(1) ??
            '',
      ].join(' ');
      final String? vidaraId =
          RegExp(r'vidara\.[a-z]+/[ve]/([A-Za-z0-9]+)')
              .firstMatch(titleBlock)
              ?.group(1);
      if (vidaraId != null && vidaraId.isNotEmpty) {
        rows.add(AdultServer(
            site: source.site,
            pageUrl: source.url,
            name: 'VIDARA',
            embedUrl: 'https://vidara.so/e/$vidaraId',
            uncensored: source.uncensored,
            rank: 6,
            referer: pageUrl));
      }
      break;

    case 'xhamster':
      // initials xplayerSettings.sources: ciphered h264 HLS
      // rungs only. AV1/VP9 groups (when present) are skipped —
      // the phone decoder rendered them black while time ran
      // (Part2). EVERY real rung seats, highest first incl.
      // 2160p (Ruposh 2026-12-25: highest quality up to 4K
      // must come; ladder()'s take(4) + >1080-last dropped
      // the 2160 rung entirely). 'auto' is the master
      // playlist: fallback behind the fixed rungs.
      final Map<String, dynamic>? init = _xhamsterInitials(html);
      final Object? srcs =
          (init?['xplayerSettings'] as Map?)?['sources'];
      if (srcs is Map) {
        final List<(int, String)> rungs = <(int, String)>[];
        String auto = '';
        void take(Object? node) {
          if (node is Map) {
            final String q = '${node['quality'] ?? ''}'.trim();
            for (final String field in <String>['url', 'fallback']) {
              final String raw = '${node[field] ?? ''}'.trim();
              if (raw.isEmpty) continue;
              final String u =
                  raw.startsWith('http') ? raw : _xhamsterDecipher(raw);
              if (u.isEmpty || _isJunkStreamUrl(u)) continue;
              if (q == 'auto') {
                if (auto.isEmpty) auto = u;
              } else {
                final int h = int.tryParse(
                        RegExp(r'^(\d+)').firstMatch(q)?.group(1) ??
                            '') ??
                    0;
                if (h > 0 && !rungs.any(((int, String) r) => r.$1 == h)) {
                  rungs.add((h, u));
                }
              }
              break; // url proven; fallback is its twin
            }
          } else if (node is List) {
            for (final Object? v in node) {
              take(v);
            }
          }
        }

        for (final MapEntry<dynamic, dynamic> kind in srcs.entries) {
          final Object? groups = kind.value;
          if (groups is Map) {
            // h264 only, by codec key; other codecs black on phone.
            take(groups['h264']);
          }
        }
        rungs.sort(((int, String) a, (int, String) b) =>
            b.$1.compareTo(a.$1));
        for (final (int, String) r in rungs) {
          add(r.$2, r.$1, 5);
        }
        if (auto.isNotEmpty) add(auto, 0, 6, label: 'HLS');
      }
      break;
    case 'analvids':
      // Live shape 2026-12-25: the watch page server-renders one
      // <video> whose <source src="https://cdn77-video.gtflixtv
      // .com/<token>,<expiry>/.../1.mp4" size="1080"> rungs are
      // the whole ladder (576/1080/720/360 in page order, size=
      // is the only quality token; related previews sit in
      // data-preview= anchors on cdn77-video-preview, junk in
      // add()). AnalVids had NO named parser: the raw page only
      // worked via the generic stream scrape + <source> upgrade,
      // and the hidden-render rescue (slow/blocked plain fetch)
      // never re-runs that scrape — it seated extractDirectStream's
      // first mp4, i.e. the page-order 576p/720p rung, quality 0,
      // single row, no fallback, never highest-first (Problems
      // 77-79). Parse the size= ladder here so raw AND rendered
      // pages seat highest (<=1080) first; the western clean
      // below keeps highest + one fallback (cap 2).
      final List<(int, String)> rungs = <(int, String)>[];
      final Set<int> rungQ = <int>{};
      for (final RegExpMatch m
          in RegExp(r'<source\b[^>]*>', caseSensitive: false)
              .allMatches(html)) {
        final String tag = m.group(0) ?? '';
        final String raw = RegExp(r'''(?:src|data-src)=["']([^"']+)["']''',
                    caseSensitive: false)
                .firstMatch(tag)
                ?.group(1) ??
            '';
        final int q = int.tryParse(
                RegExp(r'''size=["'](\d{3,4})["']''').firstMatch(tag)?.group(1) ??
                    '') ??
            0;
        if (raw.isEmpty || q < 144 || q > 2160) continue;
        String u = _unescape(raw.trim());
        if (u.startsWith('//')) u = 'https:$u';
        // A size= tag pointing at a landing/embed page is not a
        // stream; only a real media file seats (preview-host
        // files are junk-filtered inside add()).
        if (!_streamRe.hasMatch(u) || _isJunkStreamUrl(u)) continue;
        if (!rungQ.add(q)) continue;
        rungs.add((q, u));
      }
      ladder(rungs);
      break;
  }
  rows.sort((AdultServer a, AdultServer b) {
    if (a.rank != b.rank) return a.rank.compareTo(b.rank);
    return b.quality.compareTo(a.quality);
  });
  // 5: a 4-rung mp4 ladder must not cut the HLS fallback row.
  // xHamster/XNXX seat the full ladder (6 rungs + auto/master
  // + mp4): take(5) cut the lowest rung AND the adaptive
  // fallback, so the report's every-rung claim was false.
  final int cap = source.site == 'xnxx'
      ? 12
      : source.site == 'xhamster'
          ? 9
          : 5;
  return rows.take(cap).toList();
}

/// XNXX embed-player rescue (Part7/24): /video-<id>/<slug> ->
/// /embedframe/<id>, the site's own player page carrying the
/// same html5player HLS/High config without the detail page's
/// consent/JS shell. Only on a detail miss, never ahead of a
/// working detail parse. Empty = caller keeps its other routes
/// (hidden render / honest Stream not found).
Future<List<AdultServer>> _xnxxEmbedServers(
    JavSource source, String pageUrl,
    {required Set<String> seen}) async {
  final String? id = RegExp(r'/video-([a-z0-9]+)(?:/|$)',
          caseSensitive: false)
      .firstMatch(source.url)
      ?.group(1);
  if (id == null || id.isEmpty) return const <AdultServer>[];
  final AdultFetchResult emb = await adultGet(
      'https://www.xnxx.com/embedframe/$id',
      timeoutSec: 6,
      referer: pageUrl,
      headers: const <String, String>{'Cookie': 'html5=1'});
  if (!emb.ok) return const <AdultServer>[];
  final List<AdultServer> rows = <AdultServer>[];
  for (final AdultServer w
      in await _westernServers(source, _unescape(emb.body), pageUrl)) {
    if (seen.add(w.streamUrl)) rows.add(w);
  }
  return rows;
}

Future<List<AdultServer>> _resolveServersPage(
    JavSource source, String pageUrl,
    {String verifyJavggSlug = '', int budgetSec = 0}) async {
  // Must-fix 5/6 budget: only the JavGG twin leg and the
  // BestJavPorn/GIGA mirror legs pass budgetSec; every other
  // caller passes 0 and keeps its exact old timing. When set,
  // fetch/render caps shrink so this leg ends inside the
  // caller's total deadline instead of stacking past it and
  // being dropped whole by the wait / raceResolve cap.
  final Stopwatch? budgetClock =
      budgetSec > 0 ? (Stopwatch()..start()) : null;
  int budgetLeftSec() => budgetClock == null
      ? 1 << 30
      : budgetSec - budgetClock.elapsed.inSeconds;
  // Pornhub only: embed + ladder + detail + render share one
  // budget ending at 23 s (3 s reserve under raceResolve's
  // 26 s western cap), repeat western-parser calls included.
  final Stopwatch? pornhubClock =
      source.site == 'pornhub' ? (Stopwatch()..start()) : null;
  final List<AdultServer> out = <AdultServer>[];
  if (_streamRe.hasMatch(source.url) &&
      !_isJunkStreamUrl(source.url) &&
      (source.url.contains('.m3u8') || source.url.contains('.mp4'))) {
    out.add(AdultServer(
        site: source.site,
        pageUrl: source.url,
        name: source.name,
        streamUrl: source.url,
        quality: _qualityOf(source.url),
        uncensored: source.uncensored));
    return out;
  }
  // Pornhub embed first: the detail page 403s / age-gates (VM
  // proof 2026-12-24; VPN-only on the phone line) while the
  // public embed answers with mediaDefinitions. Fetching the
  // detail first burned up to 7 s of raceResolve's 20 s western
  // cap before the embed fetch (12 s) and mp4 ladder (10 s)
  // even started, so slow-but-good rows were discarded whole
  // (Stream not found). Embed rows are the site's real ladder;
  // the generic detail scrape only found preview junk beside
  // them. Embed empty = fall through to detail + hidden render
  // below, never a fake server.
  if (source.site == 'pornhub') {
    final List<AdultServer> emb = await _westernServers(
        source, '', pageUrl,
        pornhubClock: pornhubClock);
    if (emb.isNotEmpty) return emb;
  }
  // nJAV (123av) detail first on the plain Dart client
  // (phone 2026-12-25, MBRAA-364 / PPV-5026093 Failed while
  // the website played): every 123av/sadie-shop/CDN answer
  // carries a ~3.5 s fixed delay live, so the generic stack
  // (adultGet 7 s native-authoritative detail, then an 8 s
  // adultGet stream API under parallel race contention on
  // the phone VPN line) timed out before any stream seated
  // and the landing-only row painted Failed. Plain fetch
  // with a real budget + old njav.com catalogue URLs
  // rewritten to 123av.com (the old host serves a shell with
  // no player blob) seats the episode embeds directly;
  // empty falls through to the generic path unchanged.
  if (source.site == 'njav') {
    final List<AdultServer> emb = await _njavServers(source, pageUrl);
    if (emb.isNotEmpty) return emb;
  }
  // MissAV only (phone 2026-12-25, played before, now does
  // not): the generic stack gave the detail page 7 s (every
  // MissAV hop answers in ~3.5 s even for a wall, VM live
  // ws/ai/live search+detail 403 in 3.5-3.7 s; a cleared
  // page on the phone VPN line is heavier), then a 10 s
  // hidden render, and on empty resolveServers repeated
  // 7+10 s on missav.ai and again on missav.live — past
  // raceResolve's 30 s cap, which discarded ALL rows even
  // when a mirror had answered. Dedicated walk below:
  // source mirror first (Verify clearance is domain-bound,
  // the card's own mirror is the cleared one), then
  // ws -> ai -> live, one shared 28 s budget, stream seated
  // here with the detail page as Referer (surrit playlist).
  if (source.site == 'missav') {
    return _missavServers(source, pageUrl);
  }
  // 7 s: raceResolve caps each source at 9 s, a 14 s page fetch
  // was always abandoned mid-flight and its mirror never tried.
  // XNXX/XVideos: old TubeDirect.cookieFor sent html5=1 on the
  // plain request to skip the non-HTML5/age page; the Dart port
  // sent no cookie, so a phone jar without it got a shell with
  // no html5player config (Part7/24 Stream not found, while the
  // VM plain fetch probed HLS 206 on 2026-12-24).
  final bool html5Cookie =
      source.site == 'xnxx' || source.site == 'xvideos';
  // Embed-host source (xMovies catalogue row): referer is the
  // title page, and the budget is 12 s — mxdrop.st answered in
  // 7.2-7.6 s and myvidplay's Cloudflare 403 in 7.7 s live
  // 2026-12-25, so the flat 7 s cap discarded both mid-flight
  // (Finding ~7 s, then Stream not found, Problems 28/65).
  final bool embedHost = _serverHostRe.hasMatch(_hostOf(source.url));
  // PissVids detail pages are slow, not blocked (Part9/74-76):
  // 200 in 4.1-4.5 s from the VM plain fetch, 2026-12-25, so
  // the flat 7 s cap left almost no headroom on the phone
  // line and a slow-but-good page fell into the hidden render
  // (whose re-parse seated no ladder before the dedicated
  // parser above). 12 s like embed hosts; 12 + 10 render
  // stays inside raceResolve's 26 s western cap.
  // SupJav detail rides the Verify clearance in the native
  // jar; the plain leg + hidden render stack must fit the
  // 30 s JAV race cap (12 + 10), the flat 7 s cut slow
  // cleared pages before btn-server ever parsed.
  final bool slowDetail = embedHost || source.site == 'pissvids' || source.site == 'analvids' || source.site == 'supjav';
  // Pornhub: no min-clamp on the shared 23 s budget. Embed +
  // ladder can spend it all, and the old clamp(3, 7) detail
  // plus clamp(1, 10) render then ran to ~27 s, past
  // raceResolve's 26 s cap, discarding a slow success whole
  // (deep recheck 2026-12-25). Detail runs only with >=3 s
  // after reserving 6 s for render, hard-bounded at its
  // share; otherwise skip straight to the render below with
  // whatever is left. Other sites unchanged.
  final int phDetailSec = pornhubClock == null
      ? 0
      : (_pornhubLeftSec(pornhubClock, 23) - 4).clamp(0, 9);
  final int baseFetchSec = slowDetail
      ? 12
      : (source.site == 'javgiga' ||
              source.site == 'bestjavporn' ||
              source.site == 'javmost')
          ? 10
          : source.site == 'javgg'
              ? 6
              : 7;
  final int fetchSec = budgetClock == null
      ? baseFetchSec
      : min(baseFetchSec, max(2, budgetLeftSec() - 2));
  AdultFetchResult r = pornhubClock != null
      ? (phDetailSec < 3
          ? AdultFetchResult(0, '', pageUrl)
          // Dart-first desktop + age cookie like every other
          // Pornhub leg: adultGet's native-first phone-UA
          // answer is the intermittent 403 wall, authoritative,
          // so the detail never retried (phone bf179cf).
          : await _pornhubGet(pageUrl,
                  timeoutSec: phDetailSec, nativeReserveSec: 3)
              .timeout(Duration(seconds: phDetailSec),
                  onTimeout: () => AdultFetchResult(0, '', pageUrl)))
      : await adultGet(pageUrl,
          // GIGA/BestJavPorn/JavMost detail pages answer in
          // 2.8-4.6 s from the VM (live 2026-12-26) and slower
          // on the phone VPN line under the 24-source race;
          // the flat 7 s cap cut them into the 10 s render
          // (or nothing). 10 s + render/ajax stays inside
          // raceResolve's 30 s cap. Other sites unchanged.
          // JavGG WP title: the wall answers 403 fast and a
          // cleared page is server-rendered; 6 s here leaves
          // the 14 s challenge render + hidden-page queue
          // margin inside raceResolve's 30 s cap (below).
          timeoutSec: fetchSec,
          referer: source.pageUrl.isNotEmpty ? source.pageUrl : pageUrl,
          headers: html5Cookie
              ? const <String, String>{'Cookie': 'html5=1'}
              : const <String, String>{});
  // Sxyprn plain post fetches answer 403 intermittently (~half,
  // live 2026-12-25, any Referer): one plain retry usually lands
  // the raw vnfo page and skips the 10 s hidden render entirely.
  // Stack stays inside raceResolve's 26 s western cap
  // (7 + 6 + 10 render worst case).
  if (!r.ok && source.site == 'sxyprn') {
    final AdultFetchResult retry =
        await adultGet(pageUrl, timeoutSec: 6, referer: pageUrl);
    if (retry.ok) r = retry;
  }
  // HQPorner removed video: proven 404/removed page ends here
  // (no 10 s hidden render, no Popular-list junk servers) and
  // the path is remembered so the card never re-suggests.
  if (source.site == 'hqporner' &&
      _hqDeadPage(r.status, r.body, pageUrl, r.url)) {
    _hqMarkDead(source.url);
    return out;
  }
  bool renderedOnce = false;
  if (!r.ok) {
    // Eporner: vid from URL, hash from small embed page, so a
    // dead detail fetch is not 0 servers (Pornhub embed-first above).
    if (source.site == 'eporner') {
      return _westernServers(source, '', pageUrl);
    }
    // Blocked/slow detail (Sxyprn region 403, HQPorner Cloudflare,
    // Porntrex page >7 s, Dood playmogo 403): the old early return
    // seated 0 servers and no Verify, even though the hidden
    // browser (Verify cookies/JS) can read the same page. Render
    // once and parse that; a truly blocked page renders nothing
    // and still returns empty honestly.
    if (javSites.any((AdultSite x) => x.id == source.site) ||
        westernSites.any((AdultSite x) => x.id == source.site) ||
        _serverHostRe.hasMatch(_hostOf(source.url))) {
      // Pornhub render spends only what the shared budget
      // still holds (no clamp(1, 10) min past the deadline),
      // hard-bounded; <2 s left = no render, return inside
      // the cap instead of seating rows the cap discards.
      final int queueMarginSec = source.site == 'javgg'
          ? 7
          : (source.site == 'bestjavporn' ||
                  source.site == 'javgiga')
              ? 5
              : 0;
      int phRenderSec = pornhubClock == null
          ? (source.site == 'javgg' ? 14 : 10)
          : _pornhubLeftSec(pornhubClock, 23).clamp(0, 10);
      if (budgetClock != null) {
        // Render + queue margin + 1 s reserve must fit the leg
        // budget; a fast fetch/wall keeps the full render cap.
        phRenderSec = min(
            phRenderSec, budgetLeftSec() - queueMarginSec - 1);
      }
      if ((pornhubClock == null || phRenderSec >= 2) &&
          phRenderSec >= 2) {
        renderedOnce = true;
        final String? rendered = await nativeHiddenPage(pageUrl,
                // JavGG: 'video' returns on the player shell
                // before the Video Sources buttons exist.
                // BestJavPorn: 'box-server' is in the raw
            // shell before any button builds (same
            // false-fire as videplay's #sp-player), so
            // the render returned the empty shell and
            // no datalink row ever seated (JQJ-013).
            // Wait for the buttons themselves; a page
            // with none returns lastHtml at the cap.
                // GIGA: 'video' matches shell text before the
                // javplayers iframe exists; wait for it.
                waitFor: source.site == 'javgg' ? 'Video Sources' : source.site == 'bestjavporn' ? 'datalink' : source.site == 'javgiga' ? 'javplayers' : 'video',
                timeoutSec: phRenderSec)
            // JavGG only: the native limit starts when the
            // job runs, but this Dart timeout starts at the
            // call — queued behind SupJav/MissAV/search
            // renders (3 hidden slots), the job was abandoned
            // mid-challenge and its rows discarded = Failed
            // beside a working website. +7 s queue margin;
            // stack 6 + 7 + 14 = 27 s < 30 s race cap.
            .timeout(
                Duration(seconds: phRenderSec + queueMarginSec),
                onTimeout: () => null);
        if (rendered != null && rendered.isNotEmpty) {
          r = AdultFetchResult(200, rendered, pageUrl);
        }
      }
    }
    if (!r.ok) {
      // XNXX detail blocked/slow: its own embed player page is
      // the lighter second route (same html5player config, no
      // consent shell) before giving up with 0 servers.
      if (source.site == 'xnxx') {
        final List<AdultServer> emb =
            await _xnxxEmbedServers(source, pageUrl, seen: <String>{});
        if (emb.isNotEmpty) return emb;
      }
      return out;
    }
  }
  String html = _unescape(r.body);
  // SupJav only: a cleared plain page can still be a JS shell
  // with zero btn-server buttons; render once (Verify jar,
  // wait for the buttons themselves) instead of seating no
  // server beside a Where row that finally arrived.
  if (source.site == 'supjav' &&
      !renderedOnce &&
      !html.contains('btn-server')) {
    final String? rendered = await nativeHiddenPage(pageUrl,
        waitFor: 'btn-server', timeoutSec: 12);
    renderedOnce = true;
    if (rendered != null && rendered.contains('btn-server')) {
      html = _unescape(rendered);
    }
  }
  // HQPorner soft-404 (200 + removed text, incl. hidden-render
  // body): same dead proof, same memory, no generic scrape of
  // the 404 page's Popular list.
  if (source.site == 'hqporner' &&
      _hqDeadPage(r.status, html, pageUrl, r.url)) {
    _hqMarkDead(source.url);
    return out;
  }
  // Must-fix 5: JavGG twin leg only (verifyJavggSlug set).
  // Proven other video (identity code differs) ends here with
  // no rows and no render burn. No identity evidence yet is
  // not proof either way: parsing may proceed, the second
  // render can still verify, and the final gate below drops
  // every row if identity never proves — twin rows never seat
  // unverified. Main leg / all other sites: slug empty, no-op.
  bool ggVerified = verifyJavggSlug.isEmpty ||
      _javggPageVerified(html, verifyJavggSlug);
  if (verifyJavggSlug.isNotEmpty &&
      !ggVerified &&
      _javggPageWrongCode(html, verifyJavggSlug)) {
    return out;
  }
  final Set<String> seen = <String>{};

  // Catalogue embed source (xMovies dood/mixdrop/streamtape rows):
  // the source URL IS the embed page, so the generic scrape below
  // found 0 rows on packed MDCore / pass_md5 / get_video pages and
  // the mini player showed poster-only, no controls (phone proof
  // 2026-12-24, mxdrop.st played in browser). Extract the real file
  // here, named + ranked old xm order; on a miss seat ONE embed row
  // so _resolveEmbedServer (incl. hidden-browser) still gets its
  // turn and auto-next has a row — never generic junk from the
  // embed page, never landing HTML as a stream.
  if (_serverHostRe.hasMatch(_hostOf(source.url)) ||
      _serverHostRe.hasMatch(_hostOf(r.url))) {
    // xMovies SR3 Streamtape: the generic extractor seats the
    // static-div DECOY token (JSON error in the player); only
    // the JS-built /get_video token is real (_xmStreamtapeReal).
    // No real token = seat the embed row below, never the decoy.
    String? direct = source.site == 'xmovies' &&
            _hostOf(source.url).contains('streamtape')
        ? _xmStreamtapeReal(r.body)
        : extractDirectStream(r.body, r.url);
    direct ??= await resolveDoodPassMd5(r.body, r.url);
    if (direct != null &&
        (isLandingEmbedUrl(direct) || _isJunkStreamUrl(direct))) {
      direct = null;
    }
    final String host = _hostOf(r.url.isNotEmpty ? r.url : source.url);
    final String label = _jvmLabel(source.url, '');
    final int rank =
        source.site == 'xmovies' ? _xmServerRank(label) : _jvmRank(label);
    final String titlePage =
        source.pageUrl.isNotEmpty ? source.pageUrl : source.url;
    final String origin = Uri.tryParse(r.url)?.origin ?? '';
    if (direct != null && direct.isNotEmpty) {
      out.add(AdultServer(
          site: source.site,
          pageUrl: titlePage,
          name: _qualityLabel(label, _qualityOf(direct)),
          streamUrl: direct,
          quality: _qualityOf(direct),
          uncensored: source.uncensored,
          rank: rank,
          referer: host.contains('javhdz')
              ? source.url
              : (origin.isEmpty ? '' : '$origin/')));
    } else {
      out.add(AdultServer(
          site: source.site,
          pageUrl: titlePage,
          name: label,
          embedUrl: source.url,
          uncensored: source.uncensored,
          rank: rank));
    }
    return out;
  }

  // JavMost only (phone 2026-12-25, MVSD-337 yellow Found,
  // 0:00/0:00, website plays): its SERVER 1/2 + part buttons
  // carry no URL at all, only encrypted select_part codes the
  // page POSTs to its own ajax endpoint for the embed URL.
  // The generic scrape seated one streamless row and the
  // hidden render never pressed a server button. Replay the
  // site's own ajax per part button so every server/part is
  // its own Source row; failure seats nothing and the generic
  // path below runs exactly as before. No other site (JavHD
  // included) enters this branch.
  if (source.site == 'javmost') {
    final List<AdultServer> jm =
        await _javmostServers(source, html, seen);
    // Ajax-returned embeds are JavMost's only real servers.
    // Generic scrape after them seated related/ad/sample
    // rows as fake servers (phone 2026-12-26); when ajax
    // answered, return exactly its rows. Empty ajax keeps
    // the generic fallback below unchanged.
    if (jm.isNotEmpty) return jm;
  }
  // Site server parsers first (old jvmParse/javServers): these rows
  // are the site's own named servers, ranked old order, ahead of the
  // generic stream/embed scrape below.
  if (javSites.any((AdultSite s) => s.id == source.site)) {
    _siteServers(source, html, seen, out);
  }
  // Western named parsers first: their rows are the real ladder;
  // generic scrape below only fills when they found nothing
  // (hasReal drops rank-60 generic twins when a named row exists).
  if (westernSites.any((AdultSite s) => s.id == source.site)) {
    // xHamster initials must reach its parser RAW: _unescape
    // turns the &quot; inside JSON strings into real quotes
    // and jsonDecode dies, so xplayerSettings was unreadable
    // and only the hidden render's ABR-picked 480p variant
    // seated (phone 2026-12-25, website 720p). Other western
    // parsers keep the unescaped page exactly as before.
    final String westernHtml = source.site == 'xhamster' ? r.body : html;
    for (final AdultServer w in await _westernServers(
        source, westernHtml, pageUrl,
        pornhubClock: pornhubClock)) {
      if (seen.add(w.streamUrl)) out.add(w);
    }
  }
  // xMovies title page: servers live in escaped RSC JSON
  // ("servers":[{"key":"mixdrop","url":"https://m1xdrop.bz/e/…"}])
  // and only the first (Streamtape) is a raw iframe, so a live
  // xMovies card resolved to that one embed and never played when
  // it failed, while Mixdrop/Dood sat unread in the page (live
  // 2026-12-24). Seat every known-host /e/ embed URL in the page
  // as its own named row; download (/f/) and view (/v/) twins of
  // the same id are not servers.
  if (source.site == 'xmovies') {
    for (final RegExpMatch m in RegExp(
            r'https?://[^\s"<>\\]+',
            caseSensitive: false)
        .allMatches(html)) {
      String u = (m.group(0) ?? '').replaceAll(RegExp(r'[),.;]+$'), '');
      final Uri? uri = Uri.tryParse(u);
      if (uri == null || !_serverHostRe.hasMatch(_hostOf(u))) continue;
      if (!uri.path.startsWith('/e/') && !uri.path.startsWith('/t/') &&
          !uri.path.startsWith('/v/') &&
          _hostOf(u) != 'strmup.cc') {
        continue;
      }
      // Streamtape /v/<id> is the watch page twin of /e/<id>.
      if (_hostOf(u).contains('streamtape') && uri.path.startsWith('/v/')) {
        continue;
      }
      // Keep a query when the embed carries one (tokenised embed
      // URLs die without it); path-only embeds stay path-only.
      u = '${uri.scheme}://${uri.host}${uri.path}'
          '${uri.hasQuery ? '?${uri.query}' : ''}';
      if (!seen.add(u)) continue;
      final String label = _jvmLabel(u, '');
      out.add(AdultServer(
          site: source.site,
          pageUrl: source.url,
          name: label,
          embedUrl: u,
          uncensored: source.uncensored,
          rank: _xmServerRank(label),
          referer: source.url));
    }
  }

  // KVS get_file rows (FullPorn/HQPorner) before the generic
  // scrape (see _kvsServers).
  // Budget legs: a 9 s get_file resolve starting with <10 s
  // left would overrun the leg deadline and get every row
  // dropped by the wait; skip only that resolve, rows already
  // seated stay. Unbudgeted callers unchanged.
  if (budgetClock == null || budgetLeftSec() >= 10) {
    out.addAll(await _kvsServers(source, html, pageUrl, seen));
  }

  // JSON quality ladders first: {"quality":"1080p","url":"..."} etc.
  final RegExp ladder = RegExp(
      r'"(?:quality|label|res)"\s*:\s*"?(\d{3,4})p?"?[^}]{0,200}?"(?:url|file|src)"\s*:\s*"([^"]+)"',
      caseSensitive: false);
  for (final RegExpMatch m in ladder.allMatches(html)) {
    final String u = _abs(source.url, m.group(2) ?? '');
    if (u.isEmpty || _isJunkStreamUrl(u) || u.contains('/get_file/') ||
        !seen.add(u)) {
      continue;
    }
    // A ladder entry pointing at an embed page is not a stream: feeding
    // it to the player as streamUrl was a dead green/yellow row.
    final bool stream = _streamRe.hasMatch(u);
    out.add(AdultServer(
        site: source.site,
        pageUrl: source.url,
        name: _qualityLabel(
            source.name, int.tryParse(m.group(1) ?? '0') ?? 0),
        streamUrl: stream ? u : '',
        embedUrl: stream ? '' : u,
        quality: int.tryParse(m.group(1) ?? '0') ?? 0,
        uncensored: source.uncensored));
  }
  for (final RegExpMatch m in _streamRe.allMatches(html)) {
    String u = m.group(0) ?? '';
    if (u.startsWith('//')) u = 'https:$u';
    // KVS get_file is seated above with its slash + redirect
    // resolved; the slash-less regex twin here is a 404 duplicate.
    if (u.isEmpty || _isJunkStreamUrl(u) || _isJunkServerHost(u) ||
        u.contains('/get_file/')) {
      continue;
    }
    // preview_480m.mp4.jpg: the regex matched the .mp4 inside an
    // image name; a media extension right after means not a stream.
    final String after =
        html.substring(m.end, (m.end + 5).clamp(0, html.length));
    if (RegExp(r'^\.(?:jpg|jpeg|png|webp|gif)', caseSensitive: false)
        .hasMatch(after)) {
      continue;
    }
    // Same-tag context: data-preview="...mp4" / class="trailer"
    // marks a sample even when the URL itself looks clean.
    final int tagStart = html.lastIndexOf('<', m.start);
    if (tagStart >= 0 && m.start - tagStart < 400) {
      final String ctx = html.substring(tagStart, m.start).toLowerCase();
      if (ctx.contains('preview') ||
          ctx.contains('trailer') ||
          ctx.contains('sample') ||
          ctx.contains('teaser')) {
        continue;
      }
    }
    if (!seen.add(u)) continue;
    out.add(AdultServer(
        site: source.site,
        pageUrl: source.url,
        // Western rows read "PissVids 1080p", never a CDN host
        // label (Ip224519/Cdn77-video/Img junk rows).
        name: westernSites.any((AdultSite w) => w.id == source.site)
            ? _qualityLabel(source.name, _qualityOf(u))
            : _serverLabel(u, out.length),
        streamUrl: u,
        quality: _qualityOf(u),
        uncensored: source.uncensored,
        // Generic scrape ranks below every named server: a title
        // page's own mp4 is usually the sample, the named embeds
        // are the full video (old javServers-first rule).
        rank: 60));
  }
  for (final RegExpMatch m in _embedRe.allMatches(html)) {
    final String u = _abs(source.url, m.group(1) ?? '');
    if (u.isEmpty || !seen.add(u)) continue;
    // Ad/preview iframe (exoclick/juicyads/trafficjunky/… or a
    // preview-shaped embed) is not a server row.
    if (!u.startsWith('http') ||
        isAdStreamUrl(u) ||
        _isJunkServerHost(u) ||
        RegExp(
                r'ads|doubleclick|googlesyndication|googletagmanager|'
                r'google-analytics|facebook|twitter|smartpop|'
                // Ad-widget iframes (GIGA creative.sexjavhd.site
                // /widgets/Universal, live 2026-12-24) seated as
                // a Source row and, at default rank 50, counted
                // as the "real" server that dropped every rank-60
                // stream row beside the actual embed.
                r'creative\.|/widgets/|popunder|pemsrv|mayzaent|'
                r'\.(?:png|jpe?g|gif|webp|svg|ico|js|css)(?:\?|$)',
                caseSensitive: false)
            .hasMatch(u)) {
      continue;
    }
    out.add(AdultServer(
        site: source.site,
        pageUrl: source.url,
        name: _serverLabel(u, out.length),
        embedUrl: u,
        quality: _qualityOf(u),
        uncensored: source.uncensored,
        // Generic scrape, like the stream rows: dropped when a
        // named server exists, kept only as the last resort
        // (own-site /embed/ player page).
        rank: 60));
  }
  // <video src> / <source src> players (western/hentai pages): the
  // stream regex only catches .m3u8/.mp4, tokenised CDN URLs with
  // no extension were missed entirely.
  for (final RegExpMatch m in RegExp(
          r'''<(?:video|source)\b[^>]*>''', caseSensitive: false)
      .allMatches(html)) {
    final String tag = m.group(0) ?? '';
    final String raw = RegExp(r'''(?:src|data-src)=["']([^"']+)["']''',
                caseSensitive: false)
            .firstMatch(tag)
            ?.group(1) ??
        '';
    final String u = _abs(source.url, raw);
    // KVS get_file twins (query variant of a seated row), image /
    // logo <source> chrome and non-http schemes are not servers.
    if (u.isEmpty ||
        !u.startsWith('http') ||
        _isJunkStreamUrl(u) ||
        _isJunkServerHost(u) ||
        u.contains('/get_file/') ||
        RegExp(r'\.(?:png|jpe?g|gif|webp|svg|ico)(?:\?|$)',
                caseSensitive: false)
            .hasMatch(u)) {
      continue;
    }
    // Sxyprn rendered <video src="/cdn8/.../*.vid">: .vid is
    // not in _streamRe, so the real file seated as an embed
    // row and _resolveEmbedServer fetched it as an HTML page.
    final bool stream = _streamRe.hasMatch(u) ||
        (isDirectStreamUrl(u) &&
            u.toLowerCase().split('?').first.endsWith('.vid'));
    // PissVids/AnalVids: quality is the <source size="720"> attr,
    // the CDN path carries only a code — without it every row was
    // an identical quality-0 label and highest-first never held.
    int q = _qualityOf(u);
    final String labelAttr =
        RegExp(r'''label=["'](\d{3,4})p?["']''').firstMatch(tag)?.group(1) ??
            '';
    if (q == 0) q = int.tryParse(labelAttr) ?? 0;
    final bool bestQuality =
        RegExp(r'''title=["']Best Quality["']''', caseSensitive: false)
            .hasMatch(tag);
    final String sizeAttr =
        RegExp(r'''size=["'](\d{3,4})["']''').firstMatch(tag)?.group(1) ??
            '';
    final int sizeQ = int.tryParse(sizeAttr) ?? 0;
    if (q == 0 && sizeQ >= 144 && sizeQ <= 2160) q = sizeQ;
    // The generic stream scrape above already seated this exact
    // URL as a rank-60 quality-0 row, so the old seen check skipped
    // the <source> tag entirely: PissVids/AnalVids size= quality
    // and Porntrex Best Quality rank never applied, and the cap-2
    // western cut dropped the 1080p row by sort luck. Upgrade that
    // twin in place instead of skipping it.
    if (!seen.add(u)) {
      if (q > 0 || bestQuality) {
        final int idx = out.indexWhere(
            (AdultServer x) => x.streamUrl == u || x.embedUrl == u);
        if (idx >= 0 && out[idx].rank >= 60) {
          final AdultServer old = out[idx];
          out[idx] = AdultServer(
              site: old.site,
              pageUrl: old.pageUrl,
              name: q > 0 ? _qualityLabel(source.name, q) : old.name,
              streamUrl: old.streamUrl,
              embedUrl: old.embedUrl,
              quality: q,
              uncensored: old.uncensored,
              rank: 5,
              referer: old.referer);
        }
      }
      continue;
    }
    out.add(AdultServer(
        site: source.site,
        pageUrl: source.url,
        name: q > 0
            ? _qualityLabel(source.name, q)
            : _serverLabel(u, out.length),
        streamUrl: stream ? u : '',
        embedUrl: stream ? '' : u,
        quality: q,
        uncensored: source.uncensored,
        // Porntrex <source title='Best Quality'> is the main file:
        // rank 60 let its own embed row outrank it.
        rank: q > 0 || bestQuality ? 5 : 60));
  }
  // data-server / server button links (SupJav EVS/VAS/ST..., JavGG hosts)
  final RegExp btn = RegExp(
      r'''data-(?:server|embed|link|src)=["']([^"']+)["'][^>]*>([^<]{0,40})''',
      caseSensitive: false);
  for (final RegExpMatch m in btn.allMatches(html)) {
    final String rawBtn = (m.group(1) ?? '').trim();
    // data-server="1" is a server id, not a URL: resolving it against
    // the page invented a bogus embed row that could never play.
    if (!rawBtn.contains('/') && !rawBtn.contains('.')) continue;
    final String u = _abs(source.url, rawBtn);
    // Sxyprn related thumbs are <img data-src='//b1/b2/b3.
    // trafficdeposit.com/pivi/.../small.jpg'>: this loop read
    // data-src as a server button and seated 12-24 thumbnail
    // JPGs as B1/B2/B3 embed rows (phone report 2026-12-25:
    // B1 'best', player PARSING_CONTAINER_UNSUPPORTED on a
    // JPG, real .vid never reached). An image is never a
    // server on Sxyprn; other sites' button shapes untouched.
    if ((source.site == 'sxyprn' || source.site == 'bestjavporn') &&
        RegExp(r'\.(?:png|jpe?g|gif|webp|svg|ico)(?:[/?#]|$)',
                caseSensitive: false)
            .hasMatch(u)) {
      continue;
    }
    if (u.isEmpty || _isJunkStreamUrl(u) || _isJunkServerHost(u) ||
        !seen.add(u)) {
      continue;
    }
    final String label = _stripTags(m.group(2) ?? '');
    if (label.trim().length == 1) continue; // "C" ad row
    final bool stream = u.contains('.m3u8') || u.contains('.mp4');
    out.add(AdultServer(
        site: source.site,
        pageUrl: source.url,
        name: label.isEmpty ? _serverLabel(u, out.length) : label,
        streamUrl: stream ? u : '',
        embedUrl: stream ? '' : u,
        quality: _qualityOf(u),
        uncensored: source.uncensored));
  }
  // JAV title pages: the full video is HLS or a named embed; a
  // generic-scraped mp4 beside either is the sample/trailer
  // (9 s green row beating the real servers). Drop it; keep it
  // only when nothing else exists. Western tubes keep their mp4
  // (that IS the full file there).
  // Generic scrape rows (rank 60: any .mp4/<video> on the page,
  // incl. related/ad/poster-host files) duplicate the named/KVS/
  // ladder servers above under other labels ('Img', re-signed
  // CDN twins). When a real named server exists they are junk
  // rows and queue-freeze fodder on EVERY site, not only JAV;
  // keep them only when nothing else exists.
  final bool hasReal = out.any((AdultServer s) =>
      s.rank < 60 && (s.embedUrl.isNotEmpty || s.streamUrl.isNotEmpty));
  if (hasReal) {
    // Sxyprn Vidara embed alone is not a proven stream: keep
    // generic stream files behind it, else a Vidara resolve
    // failure empties the queue where a file existed.
    final bool vidaraOnly = source.site == 'sxyprn' &&
        !out.any((AdultServer s) =>
            s.rank < 60 && s.streamUrl.isNotEmpty);
    out.removeWhere((AdultServer s) =>
        s.rank >= 60 &&
        !(vidaraOnly && s.streamUrl.isNotEmpty) &&
        // GIGA/BestJavPorn/JavMost: a generic rank-60
        // known-host EMBED (javplayers iframe, videplay,
        // mostplayer/dood) is the site's real server, not
        // sample junk; dropping it beside a named row left
        // Source with only the unplayable row (d54ba31).
        !((source.site == 'javgiga' ||
                source.site == 'bestjavporn' ||
                source.site == 'javmost') &&
            s.streamUrl.isEmpty &&
            s.embedUrl.isNotEmpty &&
            _serverHostRe.hasMatch(_hostOf(s.embedUrl))));
  }
  // Title-page direct stream (KissJav/JavGG KVS flashvars video_url
  // base64/atob, packed JS): extractDirectStream already knew these
  // shapes but was only run on embed pages, never the title page,
  // so KissJav resolved 0 servers from its own page.
  // Gate on a REAL stream, not any stream: a rank-60 generic
  // sample mp4 beside the flashvars player blocked extraction
  // and the sample was the only "stream" row (KissJav/JavGG).
  if (!out.any(
      (AdultServer s) => s.streamUrl.isNotEmpty && s.rank < 60)) {
    final String? direct = extractDirectStream(html, source.url);
    if (direct != null &&
        !_isJunkStreamUrl(direct) &&
        !isLandingEmbedUrl(direct) &&
        seen.add(direct)) {
      out.add(AdultServer(
          site: source.site,
          pageUrl: source.url,
          name: source.name,
          streamUrl: direct,
          quality: _qualityOf(direct),
          uncensored: source.uncensored,
          rank: 6));
      // The extracted file is the real server; generic rank-60
      // sample/embed rows beside it are junk again.
      out.removeWhere((AdultServer s) => s.rank >= 60);
    }
  }
  // Javtiful full video: ticket POST (old javtifulStream, verified
  // START-255 720p ftyp). It only ran for Shorts, never in detail
  // raceResolve, so Javtiful detail had 0 servers / black player.
  if (source.site == 'javtiful' || _hostOf(source.url) == 'javtiful.com') {
    final AdultServer? jt = await _javtifulStream(
        JavItem(
            code: '',
            site: 'javtiful',
            title: '',
            poster: '',
            url: source.url,
            siteName: 'Javtiful',
            sources: <JavSource>[source]),
        pageHtml: html);
    if (jt != null && seen.add(jt.streamUrl)) {
      jt.uncensored = source.uncensored;
      out.insert(0, jt);
    }
  }
  // JS-built server lists (JavMost select_part CryptoJS, BestJavPorn
  // obfuscated box-server, JavGuru): raw HTML carries no playable
  // row. Old app pressed the server button in a hidden browser;
  // render the title page the same way and re-parse once. Blocked
  // sites (SupJav/MissAV Cloudflare) render nothing -> Verify row
  // upstream, never a fake server.
  // Also when the raw page yielded only generic embed rows and
  // no stream (JavGuru wp-btn-iframe buttons are JS-built; one
  // scraped ad iframe used to block the rendered route forever).
  // Western sites included: xHamster cipher / XNXX JS player set
  // the real src only in a rendered page.
  // XNXX first: a detail shell (consent/JS, no html5player) gets
  // the embed-player route before the 10 s hidden render; a
  // proven embed row also drops generic rank-60 scrape twins.
  if (source.site == 'xnxx' &&
      !out.any((AdultServer s) =>
          s.streamUrl.isNotEmpty && s.rank < 60)) {
    final List<AdultServer> emb =
        await _xnxxEmbedServers(source, pageUrl, seen: seen);
    if (emb.isNotEmpty) {
      out.removeWhere((AdultServer s) => s.rank >= 60);
      out.addAll(emb);
    }
  }
  final bool needsRender = out.isEmpty ||
      (!out.any((AdultServer s) => s.streamUrl.isNotEmpty) &&
          !out.any((AdultServer s) =>
              _serverHostRe.hasMatch(_hostOf(s.embedUrl)))) ||
      // JavGG WP page (javgg.net/.co): one seated embed used
      // to block the render, so the JS-built Part 1/2 x
      // f4scom/vidhide/vidara/dood list never arrived whole
      // (phone STAR-687). Render once for the full list;
      // javgg.com KVS pages keep their single-file path.
      // Two raw rows also blocked it: a page mentioning a
      // Part with no seated row for that part (raw HTML held
      // Part 1 only, Part 2 buttons JS-built) never rendered
      // and Part 2 silently vanished. Stack stays inside
      // raceResolve's 30 s JAV cap (7 s page + 10 s render).
      (source.site == 'javgg' &&
          (_hostOf(source.url).contains('javgg.net') ||
              _hostOf(source.url).contains('javgg.co')) &&
          (out.where((AdultServer s) => s.site == 'javgg').length < 2 ||
              RegExp(r'''\bpart["']?\s*[:=]?\s*(\d{1,2})''', caseSensitive: false)
                  .allMatches(html)
                  .any((RegExpMatch m) {
                final int p = int.tryParse(m.group(1) ?? '') ?? 0;
                return p >= 1 &&
                    p <= 20 &&
                    !out.any((AdultServer s) =>
                        s.site == 'javgg' &&
                        RegExp('part\\s*$p\\b', caseSensitive: false)
                            .hasMatch(s.name));
              }))) ||
      // BestJavPorn: box-server buttons are JS-built; one
      // scraped row used to block the render that builds
      // the full SERVER list (phone MIZD-428 Failed).
      (source.site == 'bestjavporn' &&
          // One seated row (datalink/defaultUrl) is a real
          // server: rendering for the full list held it (and
          // the parallel-mirror race) hostage for 10 s, so
          // Play Now snapshot saw nothing (phone d54ba31).
          // Render only when raw seated no BJP row at all.
          out.where((AdultServer s) => s.site == 'bestjavporn').isEmpty);
  // renderedOnce: the fetch-fail branch above already rendered
  // this exact page; rendering it again identically burned
  // another 10 s and blew raceResolve's western cap, discarding
  // every row the first render had found (Part7/24).
  // Pornhub: same no-min-clamp rule as the first render —
  // <2 s of shared budget left means rows already found
  // return inside the cap, no late render past it.
  final int queueMargin2Sec = source.site == 'javgg'
      ? 7
      : (source.site == 'bestjavporn' ||
              source.site == 'javgiga')
          ? 5
          : 0;
  int phRender2Sec = pornhubClock == null
      ? (source.site == 'javgg' ? 14 : 10)
      : _pornhubLeftSec(pornhubClock, 23).clamp(0, 10);
  if (budgetClock != null) {
    phRender2Sec = min(
        phRender2Sec, budgetLeftSec() - queueMargin2Sec - 1);
  }
  if (needsRender &&
      !renderedOnce &&
      phRender2Sec >= 2 &&
      (pornhubClock == null || phRender2Sec >= 2) &&
      (javSites.any((AdultSite s) => s.id == source.site) ||
          westernSites.any((AdultSite s) => s.id == source.site))) {
    final String? rendered = await nativeHiddenPage(pageUrl,
            // BestJavPorn: 'box-server' is in the raw
            // shell before any button builds (same
            // false-fire as videplay's #sp-player), so
            // the render returned the empty shell and
            // no datalink row ever seated (JQJ-013).
            // Wait for the buttons themselves; a page
            // with none returns lastHtml at the cap.
            // Must-fix 7 (GIGA PETS-046 red): this second
            // render kept waitFor 'video', which matches the
            // shell text before the javplayers iframe exists,
            // and had no queue margin — the fetch-fail render
            // above already waits 'javplayers' + 5 s. Same
            // wait + margin here, GIGA only; JavGG/BJP keep
            // theirs, every other site keeps 'video' + 0.
            waitFor: source.site == 'javgg' ? 'Video Sources' : source.site == 'bestjavporn' ? 'datalink' : source.site == 'javgiga' ? 'javplayers' : 'video',
            timeoutSec: phRender2Sec)
        // JavGG/BJP/GIGA queue margin, same as the fetch-fail
        // render above: Dart timeout starts at the call, the
        // native limit only when the hidden job runs.
        .timeout(
            Duration(seconds: phRender2Sec + queueMargin2Sec),
            onTimeout: () => null);
    if (rendered != null && rendered.isNotEmpty) {
      final String rhtml = _unescape(rendered);
      // Must-fix 5: rendered twin page must prove identity too.
      // A render that redirected to another video never parses,
      // even when the raw page verified; a verifying render
      // rescues a raw page that carried no identity evidence.
      bool parseRendered = true;
      if (verifyJavggSlug.isNotEmpty) {
        if (_javggPageVerified(rhtml, verifyJavggSlug)) {
          ggVerified = true;
        } else if (!ggVerified ||
            _javggPageWrongCode(rhtml, verifyJavggSlug)) {
          parseRendered = false;
        }
      }
      if (parseRendered) {
      _siteServers(source, rhtml, seen, out);
      // Western named parsers on the rendered page too: XNXX JS
      // player / Sxyprn vnfo / Noodle JW only exist after render,
      // and this branch used to skip _westernServers entirely.
      if (westernSites.any((AdultSite s) => s.id == source.site)) {
        // Same raw-initials rule as the raw-page path above.
        final String westernHtml =
            source.site == 'xhamster' ? rendered : rhtml;
        for (final AdultServer w in await _westernServers(
            source, westernHtml, pageUrl,
            pornhubClock: pornhubClock)) {
          if (seen.add(w.streamUrl)) out.add(w);
        }
      }
      // KVS rows that only exist after render (FullPorn/HQPorner
      // JS player): this branch used to skip _kvsServers, so a
      // rendered page full of get_file rows resolved 0 servers.
      // _kvsServers already seats its URLs in [seen].
      if (budgetClock == null || budgetLeftSec() >= 10) {
        out.addAll(await _kvsServers(source, rhtml, pageUrl, seen));
      }
      final String? direct = extractDirectStream(rhtml, source.url);
      if (direct != null &&
          !_isJunkStreamUrl(direct) &&
          !isLandingEmbedUrl(direct) &&
          seen.add(direct)) {
        out.add(AdultServer(
            site: source.site,
            pageUrl: source.url,
            name: source.name,
            streamUrl: direct,
            quality: _qualityOf(direct),
            uncensored: source.uncensored,
            rank: 6));
      }
      for (final RegExpMatch m in _embedRe.allMatches(rhtml)) {
        final String u = _abs(source.url, m.group(1) ?? '');
        if (u.isEmpty || !seen.add(u) || isAdStreamUrl(u)) continue;
        if (!_serverHostRe.hasMatch(_hostOf(u))) continue;
        out.add(AdultServer(
            site: source.site,
            pageUrl: source.url,
            name: _jvmLabel(u, ''),
            embedUrl: u,
            uncensored: source.uncensored,
            rank: _jvmRank(_jvmLabel(u, '')),
            referer: _hostOf(u).contains('javhdz') ? source.url : ''));
      }
      }
    }
  }
  // Must-fix 5 final gate: twin rows seat only on proven
  // identity (raw or rendered). Unverified = no rows, honest
  // empty; green still comes only from probeStream downstream.
  if (!ggVerified) return <AdultServer>[];
  out.sort((AdultServer a, AdultServer b) {
    final int sa = a.streamUrl.isNotEmpty ? 1 : 0;
    final int sb = b.streamUrl.isNotEmpty ? 1 : 0;
    if (sa != sb) return sb.compareTo(sa);
    if (a.uncensored != b.uncensored) return a.uncensored ? -1 : 1;
    if (a.rank != b.rank) return a.rank.compareTo(b.rank);
    return b.quality.compareTo(a.quality);
  });
  // JAV keeps every named server (multi-server rule); a western
  // title page scraping 100+ related rows floods Source with
  // other videos, so western rows cap at 12 best-first.
  final bool isJav = javSites.any((AdultSite s) => s.id == source.site);
  if (!isJav) {
    // Clean western rows: one row per quality (best first), max 6.
    // PissVids/AnalVids keep highest + one fallback only — probing
    // a 4-rung ladder broke the 1-2 s click-to-play budget, and
    // highest quality is their primary rule.
    // >1080 rows from any western path (source-tag upgrade, JSON
    // ladder) demote below the <=1080 rungs: 1080p is primary,
    // 2160p first tap buffers on the phone line.
    for (int i = 0; i < out.length; i++) {
      final AdultServer s = out[i];
      // xHamster + XNXX exempt (Ruposh 2026-12-25): real
      // highest rung (up to 2160p) is primary, never demoted
      // behind 1080p/master. Every other western site unchanged.
      if (source.site != 'xhamster' &&
          source.site != 'xnxx' &&
          s.quality > 1080 &&
          s.rank < 7) {
        out[i] = AdultServer(
            site: s.site,
            pageUrl: s.pageUrl,
            name: s.name,
            streamUrl: s.streamUrl,
            embedUrl: s.embedUrl,
            quality: s.quality,
            uncensored: s.uncensored,
            rank: 7,
            referer: s.referer);
      }
    }
    out.sort((AdultServer a, AdultServer b) {
      final int sa = a.streamUrl.isNotEmpty ? 1 : 0;
      final int sb = b.streamUrl.isNotEmpty ? 1 : 0;
      if (sa != sb) return sb.compareTo(sa);
      if (a.rank != b.rank) return a.rank.compareTo(b.rank);
      return b.quality.compareTo(a.quality);
    });
    final Set<int> seenQ = <int>{};
    out.removeWhere((AdultServer s) =>
        s.quality > 0 &&
        // XNXX adaptive master shares its top rung's quality;
        // it is the fallback if that fixed rung dies, not a
        // duplicate row. Every other site unchanged.
        !(source.site == 'xnxx' && s.name.endsWith(' HLS')) &&
        !seenQ.add(s.quality));
    // Ladder sites cap 9-12: fixed rungs + adaptive + mp4 /
    // Vidara / SR embeds must not be cap-dropped behind
    // generic stream rows (stream-first sort, embeds last).
    final int cap = (source.site == 'pissvids' ||
            source.site == 'analvids')
        ? 2
        : source.site == 'xnxx'
            ? 12
            : (source.site == 'xhamster' ||
                    source.site == 'sxyprn' ||
                    source.site == 'xmovies')
                ? 9
                : 6;
    return out.take(cap).toList();
  }
  return out.take(24).toList();
}

/// Old JVM_HOST_RX: known server/embed hosts only — a base64 blob or
/// button pointing anywhere else is not seated as a server row.
final RegExp _serverHostRe = RegExp(
    r'(^|\.)(javhdz\.today|sexjavhd\.online|cloudwish\.[a-z]+|mycloudz\.cc|'
    r'playmogo\.com|streamtape\.[a-z]+|streambeast\.upn\.one|'
    r'lulustream\.[a-z]+|luluvid\.[a-z]+|firestream\.[a-z]+|videplay\.us|api\.videplay\.us|supremejav\.com|'
    r'evsishere\.xyz|vidhide[a-z]*\.[a-z]+|earnvid[a-z]*\.[a-z]+|'
    r'morencius\.com|streamwish\.[a-z]+|dood[a-z]*\.[a-z]+|dooood\.[a-z]+|'
    r'myvidplay\.com|ds2play\.[a-z]+|voe\.[a-z]+|f4s[a-z0-9-]*\.[a-z]+|'
    r'f4jav\.xyz|vidara\.to|playmate\.to|mxdrop\.[a-z]+|streamhgjav\.xyz|'
    r'turbocloud\.[a-z]+|surrit\.[a-z]+|mostplayer\.com|dooplayer\.com|'
    r'javplayers\.com|filemoon\.[a-z]+|mixdrop\.[a-z]+|m1xdrop\.bz|'
    r'mixdroop\.[a-z]+|listeamed\.net|strmup\.cc|turbovidhls\.com|'
    r'emturbovid\.[a-z]+|emturbovip\.com|fc2stream\.tv|savedvids\.com|'
    r'vide0\.net|streamhihi\.com|javclan\.com|javship\.tv|maxstream\.org|'
    r'vidcloudz\.[a-z]+|vsembed\.[a-z]+|findjav\.com|missav\.guide|'
    r'javside\.[a-z]+|vidmoly\.[a-z]+|abyss\.[a-z]+|zumivids\.com|'
    r'sadie-shop\.site|javhdz\.site|javlesbians\.com|sexjavhd\.online)$',
    caseSensitive: false);

String _hostOf(String url) {
  try {
    return Uri.parse(url).host.toLowerCase().replaceFirst('www.', '');
  } catch (e) {
    return '';
  }
}

/// Old jvmLabel: named server from element text, else host mapping.
String _jvmLabel(String url, String text) {
  final String up = _stripTags(text).toUpperCase();
  const List<String> known = <String>[
    'MYFAST', 'DDSERVER', 'STSERVER', 'SLSERVER', 'MAXSERVER', 'VIDHIDE',
    'STREAMWISH', 'STREAMBEAST', 'STREAMTAPE', 'PLAYMOGO', 'MYSERVER',
    'TOPSERVER', 'BPSERVER', 'LIMECLOUD', 'MANGOCLOUD', 'MYCLOUDZ',
    'LULUSTREAM', 'CLOUDWISH', 'DOOD', 'F4SCOM', 'VIDARA', 'FILEMOON',
    'MIXDROP', 'MAXSTREAM', 'EVS', 'VAS', 'VOE', 'LUC', 'FST', 'TV', 'ST',
  ];
  for (final String k in known) {
    if (RegExp('(^|[^A-Z])$k([^A-Z]|\$)').hasMatch(up)) return k;
  }
  final String h = _hostOf(url);
  if (h.contains('javhdz')) {
    final RegExpMatch? m =
        RegExp(r'embed_server(\d+)\.php', caseSensitive: false)
            .firstMatch(url);
    return m == null ? 'MYFAST' : 'SERVER ${m.group(1)}';
  }
  if (h.contains('cloudwish') || h.contains('streamwish')) {
    return 'STREAMWISH';
  }
  if (h.contains('mycloudz') || h.contains('vidhide') ||
      h.contains('earnvid') || h.contains('morencius')) {
    return 'VIDHIDE';
  }
  if (h.contains('playmogo')) return 'PLAYMOGO';
  if (h.contains('streamtape')) return 'STREAMTAPE';
  if (h.contains('streambeast')) return 'STREAMBEAST';
  if (h.contains('lulustream')) return 'LULUSTREAM';
  if (h.contains('f4s') || h.contains('f4jav')) return 'F4SCOM';
  if (h.contains('vidara')) return 'VIDARA';
  if (h.contains('dood') || h.contains('myvidplay') ||
      h.contains('ds2play')) {
    return 'DOOD';
  }
  if (h.contains('filemoon')) return 'FILEMOON';
  if (h.contains('mixdrop') || h.contains('m1xdrop') ||
      h.contains('mxdrop')) {
    return 'MIXDROP';
  }
  if (h.contains('maxstream')) return 'MAXSTREAM';
  if (h.contains('turbovid') || h.contains('emturbo')) return 'TV';
  if (h.contains('fc2stream')) return 'FST';
  if (h.contains('evsishere')) return 'EVS';
  if (h.contains('supremejav')) return 'SUPJAV';
  if (h.startsWith('voe.')) return 'VOE';
  final String t = _stripTags(text).trim();
  return t.isNotEmpty && t.length <= 24 ? t.toUpperCase() : 'SERVER';
}

/// xMovies server order (same rotation as _xmRank): website
/// order SR3 Streamtape > SR4 Mixdrop > SR5 Dood, then the rest
/// of the catalogue order. The JAV _jvmRank put MIXDROP (12)
/// behind DOOD (10), so an all-yellow xMovies queue tried the
/// Cloudflare-blocked dood row before the Mixdrop file.
int _xmServerRank(String label) {
  const Map<String, int> dr = <String, int>{
    'STREAMTAPE': 0, 'MIXDROP': 1, 'DOOD': 2, 'FILEMOON': 3,
    'VIDHIDE': 4, 'VIDARA': 5, 'LULUSTREAM': 6, 'TV': 10,
  };
  return dr[label] ?? 20;
}

int _jvmRank(String label) {
  const Map<String, int> dr = <String, int>{
    'EVS': 0, 'VAS': 1, 'LUC': 2, 'ST': 3, 'STREAMTAPE': 3, 'VOE': 4,
    'FST': 5, 'TV': 6, 'MYFAST': 7, 'VIDHIDE': 8, 'STREAMWISH': 9,
    'DOOD': 10, 'FILEMOON': 11, 'MIXDROP': 12, 'VIDARA': 13,
  };
  return dr[label] ?? 20;
}

/// Old jvmParse + javServers, ported: SupJav btn-server data-link
/// (hex reversed into lk1.supremejav.com/supjav.php?c=), JavSeen/
/// JavHD/BestJavPorn button_choice_server data-embeds/data-embed
/// base64, generic data-embeds anywhere, known-host button/iframe
/// links. javhdz.today rows carry the title page as Referer (old
/// rule: javhdz links need site Referer/iframe).
void _siteServers(JavSource source, String html, Set<String> seen,
    List<AdultServer> out) {
  void add(String raw, String text) {
    String u = raw.replaceAll('&amp;', '&').trim();
    if (u.startsWith('//')) u = 'https:$u';
    if (u.startsWith('/')) u = _abs(source.url, u);
    if (!u.startsWith('http://') && !u.startsWith('https://')) return;
    if (isAdStreamUrl(u, label: text)) return;
    if (!_serverHostRe.hasMatch(_hostOf(u))) return;
    if (!seen.add(u)) return;
    final String label = _jvmLabel(u, text);
    final bool stream = u.contains('.m3u8') || u.contains('.mp4');
    out.add(AdultServer(
      site: source.site,
      pageUrl: source.url,
      name: label,
      streamUrl: stream ? u : '',
      embedUrl: stream ? '' : u,
      quality: _qualityOf(u),
      uncensored: source.uncensored,
      rank: _jvmRank(label),
      // javhdz.today refuses without the JavHD/JavSeen page Referer.
      referer: _hostOf(u).contains('javhdz') ? source.url : '',
    ));
  }

  // JavGG only (phone fccadaf STAR-687, javgg.net/jav/<slug>):
  // Video Sources = Part 1/2 x f4scom/vidhide/vidara/dood, but
  // the generic anchor scan seated none/one: buttons carry the
  // embed in onclick/data-* (not a plain href), vidara may be
  // vidara.so (known-host list only had vidara.to), and the
  // Part label was lost so rows collided. Scan the whole page
  // (raw + rendered DOM) for known-host embed URLs anywhere,
  // seat EVERY part/host as its own row in website part order,
  // download twins (rapidgator, /d/ paths) never seat. The
  // javgg.com KVS get_file rows are seated by _kvsServers and
  // are untouched here (no get_file URL matches these hosts).
  if (source.site == 'javgg' || _hostOf(source.url).contains('javgg')) {
    final RegExp ggHost = RegExp(
        r'(^|\.)(f4s[a-z0-9-]*\.[a-z]+|f4jav\.xyz|vidhide[a-z]*\.[a-z]+|'
        r'earnvid[a-z]*\.[a-z]+|morencius\.com|vidara\.[a-z]+|'
        r'dood[a-z]*\.[a-z]+|dooood\.[a-z]+|myvidplay\.com|'
        r'ds2play\.[a-z]+|playmogo\.com|javside\.[a-z]+|voe\.[a-z]+|'
        r'streamwish\.[a-z]+|cloudwish\.[a-z]+|filemoon\.[a-z]+|'
        r'mixdrop\.[a-z]+|m1xdrop\.bz|streamtape\.[a-z]+|'
        r'lulustream\.[a-z]+|maxstream\.org)$',
        caseSensitive: false);
    int ggHostOrder(String label) {
      const Map<String, int> o = <String, int>{
        'F4SCOM': 0, 'VIDHIDE': 1, 'VIDARA': 2, 'DOOD': 3,
      };
      return o[label] ?? 4;
    }

    // Host-true label: the old _jvmLabel(u, context) read a
    // 300-char forward slice holding the NEXT buttons too,
    // and its known-list order (VIDHIDE before F4SCOM, DOOD
    // before VIDARA) renamed Part 1 f4scom to VIDHIDE and
    // Part 1 vidara to DOOD, colliding names and host order.
    // The embed host itself names the server; mirrors map to
    // their website label (earnvid=vidhide, myvidplay=dood).
    String ggLabel(String host, String u) {
      if (host.contains('f4s') || host.contains('f4jav')) {
        return 'F4SCOM';
      }
      if (host.contains('vidhide') ||
          host.contains('earnvid') ||
          host.contains('morencius') ||
          host.contains('mycloudz')) {
        return 'VIDHIDE';
      }
      if (host.contains('vidara')) return 'VIDARA';
      if (host.contains('dood') ||
          host.contains('dooood') ||
          host.contains('myvidplay') ||
          host.contains('ds2play') ||
          host.contains('playmogo')) {
        return 'DOOD';
      }
      return _jvmLabel(u, '');
    }

    void addGg(String raw, int part) {
      String u = raw.replaceAll('&amp;', '&').trim()
          .replaceAll(RegExp(r'[),.;]+$'), '');
      if (u.startsWith('//')) u = 'https:$u';
      final Uri? uri = Uri.tryParse(u);
      if (uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty ||
          isLoopbackOrMetadataHost(uri.host)) {
        return;
      }
      final String host = _hostOf(u);
      if (!ggHost.hasMatch(host) && !_serverHostRe.hasMatch(host)) return;
      // Download section twins: /d/<id> file pages and file
      // hosts are not stream servers (STAR-687 page lists
      // Rapidgator/Vidhide download buttons below the player).
      if (RegExp(r'^/d(/|$)', caseSensitive: false).hasMatch(uri.path) ||
          host.contains('rapidgator') ||
          uri.path.toLowerCase().contains('download')) {
        return;
      }
      if (isAdStreamUrl(u) || _isJunkStreamUrl(u) || _isJunkServerHost(u)) {
        return;
      }
      if (!seen.add(u)) return;
      final String label = ggLabel(host, u);
      final bool stream = u.contains('.m3u8') || u.contains('.mp4');
      out.add(AdultServer(
        site: source.site,
        pageUrl: source.url,
        name: part > 0 ? 'Part $part $label' : label,
        streamUrl: stream ? u : '',
        embedUrl: stream ? '' : u,
        quality: _qualityOf(u),
        uncensored: source.uncensored,
        // Part-major, shared with the _kvsServers JavGG rank
        // (5 + (part-1)*10, direct file first): every Part 1
        // host queues before any Part 2 host, website host
        // order inside a part; unparted rows after.
        rank: part > 0
            ? min(59, 6 + (part - 1) * 6 + ggHostOrder(label))
            : 55 + ggHostOrder(label),
        referer: source.url,
      ));
    }

    final String flatGg = html
        .replaceAll(r'\/', '/')
        .replaceAll(r'\u0026', '&')
        .replaceAll('&amp;', '&');
    // Part for one embed occurrence: own element text first
    // (forward slice cut at the closing tag / next URL / JSON
    // object end, so the next button's Part never labels this
    // row), else the nearest preceding Part mention (grouped
    // "Part 1" heading over its host buttons, label-before-
    // link, JSON {"part":n,"url":...}), never crossing back
    // past the Video Sources heading into title/description.
    // The old forward-300 first-match labelled every grouped
    // Part 1 host after the first heading as Part 2.
    int ggPartAt(int start, int end) {
      final int to =
          end + 300 > flatGg.length ? flatGg.length : end + 300;
      String own = flatGg.substring(end, to);
      final RegExpMatch? cut = RegExp(
              r'</(?:a|button|li|div)\b|https?://|\}',
              caseSensitive: false)
          .firstMatch(own);
      if (cut != null) own = own.substring(0, cut.start);
      final RegExp partRe =
          RegExp(r'''\bpart["']?\s*[:=]?\s*(\d{1,2})''', caseSensitive: false);
      final String? fwdPart = partRe.firstMatch(own)?.group(1);
      if (fwdPart != null) return int.tryParse(fwdPart) ?? 0;
      final int from = start > 800 ? start - 800 : 0;
      String back = flatGg.substring(from, start);
      final int vs = back.toLowerCase().lastIndexOf('video sources');
      if (vs >= 0) {
        back = back.substring(vs);
      } else if (back.length > 150) {
        // No Video Sources heading (rendered DOM): only a Part right
        // next to the link counts, never description text.
        back = back.substring(back.length - 150);
      }
      final List<RegExpMatch> parts = partRe.allMatches(back).toList();
      if (parts.isEmpty) return 0;
      return int.tryParse(parts.last.group(1) ?? '') ?? 0;
    }

    for (final RegExpMatch m in RegExp(
            r'''(?:https?:)?//[^\s"'<>\\]+''', caseSensitive: false)
        .allMatches(flatGg)) {
      addGg(m.group(0) ?? '', ggPartAt(m.start, m.end));
    }
    // Base64-carried embeds (data-* blobs): decode only when
    // the result is itself a known-host URL, never guessed.
    for (final RegExpMatch m in RegExp(r'[A-Za-z0-9+/=_-]{28,}')
        .allMatches(flatGg)) {
      final String blob = m.group(0) ?? '';
      if (!blob.contains('aHR0')) continue; // http(s) b64 head
      try {
        String b = blob.replaceAll('-', '+').replaceAll('_', '/');
        while (b.length % 4 != 0) {
          b += '=';
        }
        final String dec = utf8.decode(base64Decode(b)).trim();
        if (dec.startsWith('http')) {
          addGg(dec, ggPartAt(m.start, m.end));
        }
      } catch (_) {
        // Not a URL blob: no row.
      }
    }
  }

  // SupJav: btn-server data-link hex, reversed (old javServers).
  if (source.site == 'supjav' || _hostOf(source.url).contains('supjav')) {
    final RegExp btn = RegExp(
        r'''<[^>]*class=["'][^"']*btn-server[^"']*["'][^>]*>''',
        caseSensitive: false);
    for (final RegExpMatch m in btn.allMatches(html)) {
      final String tag = m.group(0) ?? '';
      final String? dl =
          RegExp(r'''data-link=["']([0-9a-fA-F]{16,})["']''')
              .firstMatch(tag)
              ?.group(1);
      if (dl == null) continue;
      String tail = html.substring(
          m.end, (m.end + 300).clamp(0, html.length));
      final int cut = tail.indexOf(RegExp(r'btn-server|</a>|</button>',
          caseSensitive: false));
      if (cut >= 0) tail = tail.substring(0, cut);
      final String labelText =
          '${RegExp(r'''(?:title|aria-label)=["']([^"']*)["']''', caseSensitive: false).firstMatch(tag)?.group(1) ?? ''} $tail';
      final List<String> words = labelText
          .toUpperCase()
          .split(RegExp(r'[^A-Z]+'))
          .where((String w) => w.isNotEmpty)
          .toList();
      // Icon-only button (no text/title): still a real
      // server, seat it unnamed instead of dropping it.
      if (words.isEmpty) {
        final String rev0 = dl.split('').reversed.join();
        add('https://lk1.supremejav.com/supjav.php?c=$rev0', 'SERVER');
        continue;
      }
      const Map<String, int> dr = <String, int>{
        'EVS': 0, 'VAS': 1, 'LUC': 2, 'ST': 3, 'VOE': 4, 'FST': 5, 'TV': 6,
      };
      String lab = words.firstWhere(
          (String w) =>
              dr.containsKey(w) ||
              w == 'RG' ||
              w == 'SUBY' ||
              w == 'KS' ||
              w.startsWith('DOWNLOAD') ||
              w.startsWith('STREAMTAPE') ||
              w.startsWith('KEEP'),
          orElse: () => words.first);
      if (lab == 'RG' || lab == 'SUBY' || lab == 'KS' ||
          lab.startsWith('DOWNLOAD') || lab.startsWith('KEEP')) {
        continue;
      }
      if (lab.startsWith('STREAMTAPE') || lab == 'STAPE') lab = 'ST';
      final String rev = dl.split('').reversed.join();
      add('https://lk1.supremejav.com/supjav.php?c=$rev', lab);
    }
  }

  // button_choice_server data-embeds (base64 JSON) / data-embed
  // (base64 url): JavSeen / JavHD / BestJavPorn.
  void addB64(String b64, String text) {
    try {
      final String dec = utf8.decode(base64Decode(b64));
      if (dec.trimLeft().startsWith('[')) {
        final dynamic arr = jsonDecode(dec);
        if (arr is List) {
          for (final dynamic e in arr) {
            add(e is Map ? '${e['url'] ?? ''}' : '$e', text);
          }
          return;
        }
      }
      add(dec.trim(), text);
    } catch (e) {
      // Not valid base64/JSON: no row, never a guessed server.
    }
  }

  for (final RegExpMatch m in RegExp(
          r'<button[^>]*button_choice_server[^>]*>[\s\S]*?</button>',
          caseSensitive: false)
      .allMatches(html)) {
    final String tag = m.group(0) ?? '';
    final String name =
        RegExp(r'''data-name=["']([^"']+)["']''', caseSensitive: false)
                .firstMatch(tag)
                ?.group(1) ??
            '';
    final String text = '$name $tag';
    final String? de =
        RegExp(r'''data-embeds\s*=\s*["']([A-Za-z0-9+/=]{20,})["']''',
                caseSensitive: false)
            .firstMatch(tag)
            ?.group(1);
    final String? d1 =
        RegExp(r'''data-embed\s*=\s*["']([A-Za-z0-9+/=]{20,})["']''',
                caseSensitive: false)
            .firstMatch(tag)
            ?.group(1);
    if (de != null) {
      addB64(de, text);
    } else if (d1 != null) {
      addB64(d1, text);
    }
    for (final RegExpMatch u
        in RegExp(r'''https?://[^"'\s<>]+''').allMatches(tag)) {
      add(u.group(0) ?? '', text);
    }
  }
  // Generic data-embeds/data-embed anywhere (BestJavPorn etc.).
  for (final RegExpMatch m in RegExp(
          r'''data-embeds\s*=\s*["']([A-Za-z0-9+/=]{20,})["']''',
          caseSensitive: false)
      .allMatches(html)) {
    addB64(m.group(1) ?? '', '');
  }
  for (final RegExpMatch m in RegExp(
          r'''data-embed\s*=\s*["']([A-Za-z0-9+/=]{20,})["']''',
          caseSensitive: false)
      .allMatches(html)) {
    addB64(m.group(1) ?? '', '');
  }
  // nJAV (123av): servers live in an Alpine player(JSON.parse(
  // '[{\"url\":\"https:\\/\\/sadie-shop.site\\/e\\/...\"}]'))
  // blob - no iframe/button in raw HTML, so nJAV resolved 0 servers.
  // BestJavPorn/GIGA: <meta itemprop="embedURL"> + data-server-urls.
  final String flat = html
      .replaceAll(r'\u0022', '"')
      .replaceAll(r'\u0026', '&')
      .replaceAll(r'\/', '/');
  for (final RegExpMatch m in RegExp(
          r'player\(JSON\.parse\(\x27\[(.*?)\]\x27\)',
          caseSensitive: false, dotAll: true)
      .allMatches(flat)) {
    for (final RegExpMatch u in RegExp(r'"url"\s*:\s*"([^"]+)"')
        .allMatches(m.group(1) ?? '')) {
      add(u.group(1) ?? '', 'SERVER');
    }
  }
  for (final RegExpMatch m in RegExp(
          r'''itemprop=["']embedURL["'][^>]*content=["']([^"']+)["']''',
          caseSensitive: false)
      .allMatches(html)) {
    add(m.group(1) ?? '', 'SERVER');
  }
  for (final RegExpMatch m in RegExp(
          r'''data-server-urls=["'](\[[^"']*\])["']''',
          caseSensitive: false)
      .allMatches(html)) {
    try {
      final dynamic arr = jsonDecode(m.group(1) ?? '[]');
      if (arr is List) {
        for (final dynamic e in arr) {
          add(e is Map ? '${e['url'] ?? e['src'] ?? ''}' : '$e', 'SERVER');
        }
      }
    } catch (_) {
      // Empty/malformed list: no row, never a guessed server.
    }
  }
  // BestJavPorn only (phone MISM-193, 'Pic' yellow, no play;
  // live .me page 2026-12-26): the site's own server buttons
  // are <a datalink="..."><input value="SERVER n"></a> and
  // .box-server data-server-urls is a JSON list of the same
  // values, but neither is a plain URL — each value is the
  // embed URL XORed with a fixed key, base64url-encoded and
  // reversed (the page's obfuscated click handler decodes
  // exactly that, key read from the live script). The generic
  // data-server-urls add() above fed the obfuscated string to
  // the known-host check and dropped every real server; the
  // only row left was the poster image ('Pic'). Decode here
  // and seat each button as its own row with its website
  // label. Empty list (live MISM-193 .me: data-server-urls=[]
  // and no datalink buttons) seats nothing honestly.
  if (source.site == 'bestjavporn' ||
      _hostOf(source.url).contains('bestjavporn')) {
    String bjpDecode(String raw) {
      try {
        String s = raw.trim().split('').reversed.join()
            .replaceAll('-', '+').replaceAll('_', '/');
        while (s.length % 4 != 0) {
          s += '=';
        }
        final List<int> bytes = base64Decode(s);
        const String key = 'KmzWa8awaallakclnu';
        return String.fromCharCodes(<int>[
          for (int i = 0; i < bytes.length; i++)
            bytes[i] ^ key.codeUnitAt(i % key.length),
        ]);
      } catch (_) {
        return '';
      }
    }

    void addBjp(String raw, String text) {
      String u = raw.trim();
      if (!u.startsWith('http')) u = bjpDecode(u);
      u = u.replaceAll('&amp;', '&').trim();
      if (u.startsWith('//')) u = 'https:$u';
      if (!u.startsWith('http://') && !u.startsWith('https://')) return;
      if (isAdStreamUrl(u, label: text) || _isJunkStreamUrl(u)) return;
      if (RegExp(r'\.(?:png|jpe?g|gif|webp|svg|ico)(?:[/?#]|$)',
              caseSensitive: false)
          .hasMatch(u)) {
        return;
      }
      if (!seen.add(u)) return;
      // Website labels SP/VH/SW/DO: _jvmLabel's known list has
      // none of them, so every row fell back to 'SERVER n' /
      // host text and the SP>VH>SW>DO rank below never matched.
      final String bjpLab = RegExp(r'(^|[^A-Za-z])(SP|VH|SW|DO1|DO2|DO)([^A-Za-z]|$)')
              .firstMatch(text.toUpperCase())
              ?.group(2) ??
          '';
      final String label =
          bjpLab.isNotEmpty ? bjpLab : _jvmLabel(u, text);
      final bool stream = u.contains('.m3u8') || u.contains('.mp4');
      // Website server order SP > VH > SW > DO (live .me
      // MIZD-428/MISM-193 buttons): equal rank 20 let sort
      // luck head the queue with a dead server.
      const Map<String, int> bjpOrder = <String, int>{
        'SP': 0, 'VH': 1, 'SW': 2, 'DO': 3, 'DO1': 3, 'DO2': 4,
      };
      out.add(AdultServer(
        site: source.site,
        pageUrl: source.url,
        name: label,
        streamUrl: stream ? u : '',
        embedUrl: stream ? '' : u,
        quality: _qualityOf(u),
        uncensored: source.uncensored,
        rank: 20 + (bjpOrder[label.toUpperCase()] ?? 5),
        referer: source.url,
      ));
    }

    for (final RegExpMatch m in RegExp(
            r"""<a[^>]*datalink\s*=\s*["']([^"']+)["'][^>]*>([\s\S]{0,300}?)</a>""",
            caseSensitive: false)
        .allMatches(html)) {
      final String inner = m.group(2) ?? '';
      final String label =
          RegExp(r"""value\s*=\s*["']([^"']+)["']""", caseSensitive: false)
                  .firstMatch(inner)
                  ?.group(1) ??
              _stripTags(inner);
      addBjp(m.group(1) ?? '', label);
    }
    for (final RegExpMatch m in RegExp(
            r"""data-server-urls=["'](\[[^"']*\])["']""",
            caseSensitive: false)
        .allMatches(html)) {
      try {
        final dynamic arr = jsonDecode(m.group(1) ?? '[]');
        if (arr is List) {
          for (final dynamic e in arr) {
            addBjp(
                e is Map ? '${e['url'] ?? e['src'] ?? ''}' : '$e',
                e is Map
                    ? '${e['name'] ?? e['label'] ?? 'SERVER'}'
                    : 'SERVER');
          }
        }
      } catch (_) {
        // Empty/malformed list: no row, never a guessed server.
      }
    }
    // Same list after _unescape: &quot; became real quotes,
    // so data-server-urls="[\"..\",\"..\"]" no longer
    // matches the [^"'] regex above and seated nothing when
    // datalink buttons were absent (rendered DOM shape).
    for (final RegExpMatch m in RegExp(
            r'data-server-urls="\[([^\]]*)\]"', caseSensitive: false)
        .allMatches(html)) {
      for (final RegExpMatch q
          in RegExp(r'"([^"]{20,})"').allMatches(m.group(1) ?? '')) {
        addBjp(q.group(1) ?? '', 'SERVER');
      }
    }
    // The player script itself (WP Rocket lazyload base64,
    // live .me MISM-193 page saved 2026-12-26) carries
    // var defaultUrl = "<first embed>" and appends that
    // iframe on play-button click; titles with no server
    // carry placeholder text instead (not http, never
    // seated). The generic scan never decoded the base64
    // script, so a title whose only readable server was
    // defaultUrl resolved empty = Failed (phone
    // MIZD-428). Decode those scripts + plain defaultUrl.
    void seatDefault(String script) {
      for (final RegExpMatch m in RegExp(
              r'''defaultUrl\s*=\s*["'](https?://[^"']+)["']''')
          .allMatches(script)) {
        addBjp(m.group(1) ?? '', 'SERVER 1');
      }
    }

    seatDefault(html);
    for (final RegExpMatch m in RegExp(
            r'data-rocketlazyloadscript=.data:text/javascript;base64,([A-Za-z0-9+/=]+).')
        .allMatches(html)) {
      try {
        seatDefault(utf8.decode(base64Decode(m.group(1) ?? '')));
      } catch (_) {
        // Not a decodable script: no row, never guessed.
      }
    }
  }
  // JavGuru wp-btn-iframe: server buttons carry only a random
  // data-localize key; the real player URL is base64 in the
  // localized JSON ("iframe_url":"aHR0...") pointing at
  // jav.guru/searcho/?xd=... (live 2026-12-25, MBRAA-364:
  // SIX servers STREAM SB/VO/LU/VI/DD/JK - the old cap of 4
  // silently dropped DD/JK, Ruposh: all servers, none
  // dropped). Seat EVERY button as its own row with its real
  // website label, website order kept by rank; download
  // buttons (k2s/Rapidgator) carry no iframe_url and never
  // seat as stream. _javguruResolveEmbed replicates the
  // searcho click-token and extracts the file.
  if (source.site == 'javguru' || _hostOf(source.url) == 'jav.guru') {
    // Labels in website order + by localize key. The button tag
    // carries a long title attr, so allow anything up to '>'.
    final Map<String, String> guruLabels = <String, String>{};
    final List<String> guruOrder = <String>[];
    for (final RegExpMatch m in RegExp(
            r'data-localize="([A-Za-z0-9_]+)"[^>]*>\s*(STREAM\s+[A-Za-z0-9]+)\s*<',
            caseSensitive: false)
        .allMatches(html)) {
      final String label = (m.group(2) ?? '').trim().toUpperCase();
      guruLabels[m.group(1) ?? ''] = label;
      guruOrder.add(label);
    }
    int guruN = 0;
    void seatGuru(String dec, String name) {
      if (!dec.startsWith('https://jav.guru/searcho/') ||
          !seen.add(dec)) {
        return;
      }
      guruN++;
      out.add(AdultServer(
        site: source.site,
        pageUrl: source.url,
        name: name.isNotEmpty
            ? name
            : (guruN - 1 < guruOrder.length
                ? guruOrder[guruN - 1]
                : 'SERVER $guruN'),
        embedUrl: dec,
        uncensored: source.uncensored,
        rank: 20 + guruN,
        referer: source.url,
      ));
    }

    String decodeGuru(String b64) {
      try {
        return utf8.decode(base64Decode(b64)).trim();
      } catch (_) {
        return '';
      }
    }

    // Var slice, not [^}]*: a nested object or a '}' inside a
    // title string before iframe_url made the old regex skip
    // that server silently (deep-check bug 6). Slice each var
    // assignment to the next var / 6000 chars and read its
    // iframe_url; key order in the JSON does not matter.
    final List<RegExpMatch> vars = RegExp(
            r'var\s+([A-Za-z0-9_]+)\s*=\s*\{')
        .allMatches(html)
        .toList();
    for (int i = 0; i < vars.length; i++) {
      final int from = vars[i].start;
      int to = i + 1 < vars.length ? vars[i + 1].start : html.length;
      if (to - from > 6000) to = from + 6000;
      final String? b64 = RegExp(
              r'"iframe_url"\s*:\s*"([A-Za-z0-9+/=]{20,})"')
          .firstMatch(html.substring(from, to))
          ?.group(1);
      if (b64 == null) continue;
      seatGuru(decodeGuru(b64), guruLabels[vars[i].group(1) ?? ''] ?? '');
    }
    // Always sweep every iframe_url still unseen (not only
    // guruN == 0): a partial var-shape change must never drop
    // the remaining servers. Website order label by position.
    for (final RegExpMatch m in RegExp(
            r'"iframe_url"\s*:\s*"([A-Za-z0-9+/=]{20,})"')
        .allMatches(html)) {
      seatGuru(decodeGuru(m.group(1) ?? ''), '');
    }
  }
  // GIGA/BestJavPorn only: the javplayers embed can sit in
  // escaped-slash JSON (https:\\/\\/javplayers.com\\/video\\/..)
  // where no iframe/button regex sees it; scan the flattened
  // page for the embed URL itself (live GIGA KATU-136 page
  // carries exactly one such embed, iframe or JSON).
  if (source.site == 'javgiga' || source.site == 'bestjavporn') {
    for (final RegExpMatch m in RegExp(
            r'(?:https:)?//javplayers\.com/video/[A-Za-z0-9_-]+(?:\?captions=[A-Za-z]+)?',
            caseSensitive: false)
        .allMatches(flat)) {
      add(m.group(0) ?? '', 'SERVER 1');
    }
  }
  // Known-host anchors/buttons/iframes with element text as label.
  for (final RegExpMatch m in RegExp(
          r'''<(?:a|button|div|span|li)[^>]*(?:href|data-src|data-url|data-link-url|data-video|data-server|data-link|data-embed-url|data-player|data-fl-source|data-id-url)\s*=\s*["']([^"']+)["'][^>]*>([\s\S]{0,300}?)</(?:a|button|div|span|li)>''',
          caseSensitive: false)
      .allMatches(html)) {
    add(m.group(1) ?? '', m.group(2) ?? '');
  }
  for (final RegExpMatch m in RegExp(
          r'''<iframe[^>]+(?:src|data-src|data-lazy-src)\s*=\s*["']([^"'\s<>]+)["'][^>]*>''',
          caseSensitive: false)
      .allMatches(html)) {
    add(m.group(1) ?? '', '');
  }
}

/// Resolve one embed-only server to its actual file (old
/// cgResolveLanding / javStreamIn, which the adult lane never
/// ported): most JAV/western servers ARE embed pages, so playUrl
/// handed landing HTML to the bridge gate (dropped = nothing
/// plays) or to ExoPlayer (parse error). Fetch the embed page with
/// the title page as Referer, extract the direct stream (packed
/// JS / VOE / Streamtape included via show_fetch), hop one nested
/// iframe if needed. On success streamUrl is set and referer
/// becomes the embed origin (CDN referer check), except javhdz
/// rows which keep the title-page Referer rule. Failure leaves the
/// server embed-only/yellow — never a guessed stream.
/// (xMovies helpers first, then the generic resolver.)

/// xMovies SR3 Streamtape REAL get_video URL (live 2026-12-25,
/// 5 title pages): the embed page carries decoy static divs
/// (ideoolink/botlink/robotlink text = /streamtape.com/get_video
/// with a token that answers {"status":500} JSON) and JS that
/// rebuilds innerHTML as pre + tail.substring(n)... Only the
/// constructions landing exactly on /get_video (botlink/
/// robotlink: '//streamtape.com/ge' + 'xyzat_video?...'
/// .substring(4)) carry the real token (302 video/mp4); the
/// ideoolink constructions land on /geb_video /getb_video
/// decoys. The generic extractor took the static decoy, so
/// ExoPlayer got JSON = ERROR_CODE_PARSING_CONTAINER_
/// UNSUPPORTED while the website played SR3. xMovies-only:
/// no other site's streamtape path changes.
String? _xmStreamtapeReal(String html) {
  final RegExp re = RegExp(
      r"""(?:ideoolink|norobotlink|botlink|robotlink)'\)\.innerHTML\s*=\s*(['"])((?:https?:)?//[^'"]+|/[^'"]+)\1\s*\+\s*(?:''\s*\+\s*)?\(\s*(['"])([^'"]+)\3\s*\)((?:\s*\.substring\(\s*\d+\s*\))*)""");
  for (final RegExpMatch m in re.allMatches(html)) {
    String tail = m.group(4) ?? '';
    bool ok = true;
    for (final RegExpMatch sub
        in RegExp(r'substring\(\s*(\d+)\s*\)').allMatches(m.group(5) ?? '')) {
      final int cut = int.tryParse(sub.group(1) ?? '') ?? 0;
      if (cut > tail.length) {
        ok = false;
        break;
      }
      tail = tail.substring(cut);
    }
    if (!ok) continue;
    String u = '${m.group(2) ?? ''}$tail';
    if (u.startsWith('//')) u = 'https:$u';
    if (u.startsWith('/')) u = 'https:/$u';
    final Uri? uri = Uri.tryParse(u);
    if (uri == null ||
        uri.path != '/get_video' ||
        !_hostOf(u).contains('streamtape')) {
      continue; // geb_video/getb_video decoy construction
    }
    return u.contains('stream=') ? u : '$u&stream=1';
  }
  return null;
}

/// xMovies embed fetch on the plain Dart client (phone UA,
/// title-page Referer, redirects followed): the native-first
/// adultGet answer is authoritative, so a Cloudflare 403 to the
/// WebView UA on mxdrop.st/myvidplay ended the resolve with no
/// Dart retry and SR4/SR5 never reached the queue. Plain fetch
/// answered 200 for streamtape/mixdrop live 2026-12-25.
/// Returns (status, finalUrl, body); status 0 = transport fail.
Future<(int, String, String)> _xmDartGet(String url, String referer,
    {int deadlineSec = 12}) async {
  final HttpClient client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 8)
    ..userAgent = _ua;
  // Whole-fetch deadline: per-hop/idle timeouts alone let a
  // slow-drip body run indefinitely in the background.
  final Stopwatch deadline = Stopwatch()..start();
  Duration left() {
    final int ms = deadlineSec * 1000 - deadline.elapsedMilliseconds;
    return Duration(milliseconds: ms < 1 ? 1 : ms);
  }
  try {
    Uri current = Uri.parse(url);
    String ref = referer;
    for (int hop = 0; hop <= 5; hop++) {
      if ((current.scheme != 'http' && current.scheme != 'https') ||
          current.host.isEmpty ||
          isLoopbackOrMetadataHost(current.host)) {
        return (0, url, '');
      }
      final HttpClientRequest req =
          await client.getUrl(current).timeout(left());
      req.followRedirects = false;
      req.headers.set(HttpHeaders.acceptHeader,
          'text/html,application/xhtml+xml,application/json,*/*');
      req.headers.set(HttpHeaders.acceptLanguageHeader, 'en-US,en;q=0.9');
      if (ref.isNotEmpty) req.headers.set(HttpHeaders.refererHeader, ref);
      final HttpClientResponse res =
          await req.close().timeout(left());
      final String? location = res.headers.value(HttpHeaders.locationHeader);
      final bool redirect = res.statusCode == 301 ||
          res.statusCode == 302 ||
          res.statusCode == 303 ||
          res.statusCode == 307 ||
          res.statusCode == 308;
      if (redirect && location != null && location.isNotEmpty && hop < 5) {
        try {
          await res.drain<void>().timeout(const Duration(seconds: 3));
        } catch (_) {}
        ref = current.toString();
        current = current.resolve(location);
        continue;
      }
      final BytesBuilder buf = BytesBuilder();
      await for (final List<int> chunk in res.timeout(left())) {
        buf.add(chunk);
        if (buf.length > 6 * 1024 * 1024) break;
      }
      return (
        res.statusCode,
        current.toString(),
        utf8.decode(buf.takeBytes(), allowMalformed: true)
      );
    }
    return (0, url, '');
  } catch (_) {
    return (0, url, '');
  } finally {
    client.close(force: true);
  }
}

/// xMovies-only embed resolve (SR3/SR4/SR5): plain Dart fetch +
/// host-true extraction. True = streamUrl seated. False falls
/// through to the generic native/hidden-render route unchanged.
Future<bool> _xmResolveEmbed(AdultServer server) async {
  final String embed = server.embedUrl;
  final String host = _hostOf(embed);
  final bool known = host.contains('streamtape') ||
      host.contains('mixdrop') ||
      host.contains('m1xdrop') ||
      host.contains('mxdrop') ||
      host.contains('myvidplay') ||
      host.contains('playmogo') ||
      host.contains('dood');
  if (!known) return false;
  final String ref =
      server.referer.isNotEmpty ? server.referer : server.pageUrl;
  final (int status, String finalUrl, String body) =
      await _xmDartGet(embed, ref);
  if (status != 200 || body.isEmpty) return false;
  String? direct;
  if (host.contains('streamtape')) {
    direct = _xmStreamtapeReal(body);
  } else if (host.contains('myvidplay') ||
      host.contains('playmogo') ||
      host.contains('dood')) {
    direct = await resolveDoodPassMd5(body, finalUrl);
    direct ??= extractDirectStream(body, finalUrl);
  } else {
    direct = extractDirectStream(body, finalUrl);
  }
  if (direct == null ||
      direct.isEmpty ||
      isLandingEmbedUrl(direct) ||
      _isJunkStreamUrl(direct)) {
    return false;
  }
  server.streamUrl = direct;
  final String origin = Uri.tryParse(embed)?.origin ?? '';
  if (origin.isNotEmpty) server.referer = '$origin/';
  return true;
}

/// nJAV (123av.com) detail + stream seat, plain Dart first
/// (phone 2026-12-25 bf179cf, PPV-5028207 Server 1 'not
/// tried' / Stream not found, Where nJAV Failed x2, website
/// plays; live VM: detail 200 blob 1 episode
/// sadie-shop.site/e/XKZN9J?poster=..., API 200 in ~3.6 s,
/// master 200 with sadie Referer, 403 without): every
/// 123av/sadie/CDN hop carries a ~3.5 s fixed delay, and
/// the embed row used to wait for a probe slot behind the
/// other sites' servers before its API leg even started;
/// on the phone VPN line that stack (slot wait + API +
/// generic adultGet/render fallback on a JS shell that can
/// never yield a file) settled with streamUrl empty, so
/// the landing embed never entered the play queue.
/// Seat the stream HERE, in parallel per episode, before
/// the probe queue: detail (plain, native-jar retry on a
/// Cloudflare/VPN wall) -> blob episodes in website number
/// order (part 1/2 separate rows, rank 20+n so order can
/// never flip) -> sadie /stream API with one retry.
/// Poster query stripped from the embed (clean /e/<id> is
/// the referer the CDN proved). Empty = generic path.
Future<List<AdultServer>> _njavServers(
    JavSource source, String pageUrl) async {
  final Stopwatch clock = Stopwatch()..start();
  int leftSec(int cap) {
    final int s = cap - clock.elapsed.inSeconds;
    return s < 1 ? 1 : s;
  }

  List<AdultServer> parseBlob(String body, String finalUrl) {
    final String flat = _unescape(body)
        .replaceAll(r'\u0022', '"')
        .replaceAll(r'\u0026', '&')
        .replaceAll(r'\/', '/');
    final List<(int, AdultServer)> numbered =
        <(int, AdultServer)>[];
    final Set<String> seen = <String>{};
    for (final RegExpMatch blob in RegExp(
            r'player\(JSON\.parse\(\x27\[(.*?)\]\x27\)',
            caseSensitive: false, dotAll: true)
        .allMatches(flat)) {
      final String inner = blob.group(1) ?? '';
      // Episode objects carry number/name/url (live
      // PPV-5028207: {"number":1,"name":"1","url":...});
      // number is the website part order, never blob order
      // alone and never a poster/preview "url" elsewhere.
      final List<RegExpMatch> entries = RegExp(
              r'\{[^{}]*?"url"\s*:\s*"([^"]+)"[^{}]*?\}')
          .allMatches(inner)
          .toList();
      for (int i = 0; i < entries.length; i++) {
        final String obj = entries[i].group(0) ?? '';
        String u = (entries[i].group(1) ?? '').trim();
        final Uri? eu = Uri.tryParse(u);
        if (eu == null ||
            eu.scheme != 'https' ||
            eu.host.isEmpty ||
            isLoopbackOrMetadataHost(eu.host) ||
            _isJunkStreamUrl(u) ||
            isAdStreamUrl(u)) {
          continue;
        }
        // Clean sadie embed: drop ?poster=... (identity is
        // /e/<id>; the clean URL is the proven CDN referer).
        if (eu.host == 'sadie-shop.site' &&
            RegExp(r'^/e/[A-Za-z0-9_-]+$').hasMatch(eu.path)) {
          u = '${eu.origin}${eu.path}';
        }
        if (!seen.add(u)) continue;
        final RegExpMatch? nm =
            RegExp(r'"number"\s*:\s*(\d+)').firstMatch(obj);
        final int number =
            int.tryParse(nm?.group(1) ?? '') ?? (i + 1);
        numbered.add((number, AdultServer(
          site: source.site,
          pageUrl: finalUrl,
          name: 'SERVER $number',
          embedUrl: u,
          uncensored: source.uncensored,
          rank: 20 + number,
          referer: finalUrl,
        )));
      }
    }
    if (numbered.isEmpty) {
      // Rendered DOM / reshaped blob (phone e2441cb,
      // PPV-5028207: dedicated seat empty, only the generic
      // SERVER row survived and its API leg failed): the
      // sadie embed URL itself is the server identity, in
      // document order. Scan the whole page for it; the
      // clean /e/<id> form dedupes poster-query twins.
      // Scan only the player region, never related titles
      // below it (wrong-video seat); no marker = first only.
      int pIdx = flat.indexOf('player(');
      if (pIdx < 0) pIdx = flat.indexOf('<video');
      final String region = pIdx >= 0
          ? flat.substring(pIdx,
              pIdx + 20000 > flat.length ? flat.length : pIdx + 20000)
          : flat;
      int scanned = 0;
      for (final RegExpMatch m in RegExp(
              r'https://sadie-shop\.site/e/([A-Za-z0-9_-]+)')
          .allMatches(region)) {
        if (pIdx < 0 && scanned >= 1) break;
        scanned++;
        final String u = 'https://sadie-shop.site/e/${m.group(1)}';
        if (!seen.add(u)) continue;
        final int number = numbered.length + 1;
        numbered.add((number, AdultServer(
          site: source.site,
          pageUrl: finalUrl,
          name: 'SERVER $number',
          embedUrl: u,
          uncensored: source.uncensored,
          rank: 20 + number,
          referer: finalUrl,
        )));
      }
    }
    numbered.sort(((int, AdultServer) a, (int, AdultServer) b) =>
        a.$1.compareTo(b.$1));
    return <AdultServer>[for (final e in numbered) e.$2];
  }

  final List<String> candidates = <String>[];
  final Uri? uri = Uri.tryParse(pageUrl);
  if (uri != null &&
      (uri.host == 'njav.com' || uri.host == 'www.njav.com')) {
    candidates.add('https://123av.com${uri.path}'
        '${uri.hasQuery ? '?${uri.query}' : ''}');
  }
  if (!candidates.contains(pageUrl)) candidates.add(pageUrl);
  for (final String url in candidates) {
    // Second candidate must not restart a 10 s detail fetch
    // past the shared clock and discard seated rows (bug 5).
    if (clock.elapsed.inSeconds >= 18) break;
    List<AdultServer> rows = const <AdultServer>[];
    final int detailSec = 20 - clock.elapsed.inSeconds;
    final (int status, String finalUrl, String body) =
        await _xmDartGet(url, url,
            deadlineSec: detailSec > 10 ? 10 : detailSec);
    if (status == 200 && body.isNotEmpty) {
      rows = parseBlob(body, finalUrl);
    }
    if (rows.isEmpty && clock.elapsed.inSeconds < 12) {
      // Plain leg walled/slow on the phone VPN line: the
      // native jar (Verify cookies, WebView UA) reads the
      // same page the website plays from.
      final AdultFetchResult r = await adultGet(url,
          timeoutSec: leftSec(16), referer: url);
      if (r.ok && r.body.isNotEmpty) {
        rows = parseBlob(r.body, r.url.isNotEmpty ? r.url : url);
      }
    }
    if (rows.isEmpty && clock.elapsed.inSeconds < 14) {
      // Both HTTP legs walled on the phone line while the
      // website itself plays (e2441cb PPV-5028207: dedicated
      // seat empty, generic SERVER row 'not tried'): render
      // the detail in the hidden browser (same jar/UA as
      // Verify) and parse the DOM it actually built. Bounded
      // so detail + render + API stays inside the 28 s clock.
      final int renderSec = leftSec(20);
      final String? rendered = await nativeHiddenPage(url,
              waitFor: 'video', timeoutSec: renderSec)
          .timeout(Duration(seconds: renderSec),
              onTimeout: () => null);
      if (rendered != null && rendered.isNotEmpty) {
        rows = parseBlob(rendered, url);
      }
    }
    if (rows.isEmpty) continue;
    // Seat every episode's stream now, parallel, inside
    // raceResolve's 30 s per-source cap (detail + API
    // retry share the clock; a row that still fails keeps
    // its embed for the probe-time retry, never dropped).
    await Future.wait(rows.map((AdultServer s) async {
      if (_hostOf(s.embedUrl) == 'sadie-shop.site') {
        await _njavResolveEmbed(s,
            budgetSec: leftSec(28));
      }
    }));
    return rows;
  }
  return const <AdultServer>[];
}

/// nJAV (123av.com) only, live 2026-12-25 (PPV-5028207 +
/// MBRAA-364): the sadie-shop.site/e/<id> embed is a JS
/// shell (no stream in HTML); its player fetches
/// GET <embed-origin>/stream?id=<id> and plays
/// media.stream (HLS master, one variant, ~3.6 s answer).
/// CDN playlist/segments 403 without a sadie-shop Referer,
/// 200 with the clean embed URL. One retry on a failed/
/// walled first answer (intermittent on VPN lines), both
/// legs plain Dart inside the caller's budget; never a
/// guessed stream, green only from probeStream proof.
Future<bool> _njavResolveEmbed(AdultServer server,
    {int budgetSec = 20}) async {
  final Uri? embedUri = Uri.tryParse(server.embedUrl);
  if (embedUri == null || _hostOf(server.embedUrl) != 'sadie-shop.site') {
    return false;
  }
  final RegExpMatch? m =
      RegExp(r'^/e/([A-Za-z0-9_-]+)$').firstMatch(embedUri.path);
  if (m == null) return false;
  final String cleanEmbed = '${embedUri.origin}${embedUri.path}';
  final Stopwatch clock = Stopwatch()..start();
  final String api = '${embedUri.origin}/stream?id=${m.group(1)}';
  int leftSec() => budgetSec - clock.elapsed.inSeconds;

  String? streamOf(String body) {
    try {
      final dynamic decoded = jsonDecode(body);
      if (decoded is Map && decoded['media'] is Map) {
        final String stream =
            '${(decoded['media'] as Map)['stream'] ?? ''}'.trim();
        final Uri? u = Uri.tryParse(stream);
        if (u != null &&
            u.scheme == 'https' &&
            u.host.isNotEmpty &&
            !isLoopbackOrMetadataHost(u.host) &&
            stream.toLowerCase().contains('.m3u8') &&
            !_isJunkStreamUrl(stream) &&
            !isAdStreamUrl(stream)) {
          return stream;
        }
      }
    } catch (_) {}
    return null;
  }

  // The API rotates CDN hosts and some answer the master 403
  // even with the sadie Referer (live 2026-12-26 PPV-5028207:
  // jzxz.strongtrueheart.site 403 x3 in a row, then
  // jzxz.paisley-store.site 200, same token path) — seating
  // that host is the phone Failed/'not tried', and serial
  // re-calls (API ~3.5 s + master ~3.5 s each) blow the race
  // cap. Race parallel API calls, master-check every stream
  // in parallel, first proven 200 #EXTM3U wins. Round 2 rides
  // the native jar (Verify cookies / WebView UA) for lines
  // that wall the cookieless plain leg while the website
  // plays (e2441cb). Last unproven stream still seats yellow
  // (may answer on the phone line), never fake green.
  String lastStream = '';
  for (int round = 0; round < 2; round++) {
    if (leftSec() < 4) break;
    final bool native = round == 1;
    final int legSec = leftSec() > 9 ? 9 : leftSec();
    final List<String> streams = <String>[];
    await Future.wait(List<Future<void>>.generate(native ? 2 : 4,
        (int i) async {
      final (int status, String _, String body) = native
          ? await adultGet(api, timeoutSec: legSec, referer: cleanEmbed)
              .then((AdultFetchResult r) => (r.status, r.url, r.body))
          : await _xmDartGet(api, cleanEmbed, deadlineSec: legSec);
      if (status != 200 || body.isEmpty) return;
      final String? s = streamOf(body);
      if (s != null && !streams.contains(s)) streams.add(s);
    })).timeout(Duration(seconds: legSec), onTimeout: () => <void>[]);
    if (streams.isEmpty) continue;
    lastStream = streams.first;
    if (leftSec() < 3) break;
    final int mSec = leftSec() > 9 ? 9 : leftSec();
    String proven = '';
    await Future.wait<void>(streams.map((String stream) async {
      final (int status, String _, String body) = native
          ? await adultGet(stream,
                  timeoutSec: mSec, referer: cleanEmbed)
              .then((AdultFetchResult r) => (r.status, r.url, r.body))
          : await _xmDartGet(stream, cleanEmbed, deadlineSec: mSec);
      if (status == 200 && body.contains('#EXTM3U') && proven.isEmpty) {
        proven = stream;
      }
    })).timeout(Duration(seconds: mSec), onTimeout: () => <void>[]);
    if (proven.isNotEmpty) {
      server.streamUrl = proven;
      server.referer = cleanEmbed;
      return true;
    }
  }
  if (lastStream.isNotEmpty) {
    server.streamUrl = lastStream;
    server.referer = cleanEmbed;
    return true;
  }
  return false;
}

/// MissAV only (phone 2026-12-25, played before, now does
/// not; VM live: missav.ws/.ai/.live search+detail all
/// Cloudflare-walled, answering in 3.5-3.7 s): one inline
/// stream per title (surrit playlist in the page script,
/// packed or plain). Walk the mirrors inside ONE shared
/// 28 s budget (raceResolve caps the source at 30 s):
/// the card's own mirror first — Verify clearance cookies
/// are domain-bound, so that mirror is the cleared one —
/// then ws -> ai -> live in order. Plain leg is adultGet
/// (native jar first: WebView UA + Verify clearance, the
/// same jar the Verify browser cleared); only the first
/// mirror also gets the hidden-browser render (same jar),
/// later mirrors plain only, because a render on an
/// uncleared mirror just burns budget on the challenge
/// while a cleared mirror answers the plain leg. Stream
/// seats here with the detail page as Referer; green only
/// from probeStream proof, never a guessed stream. No
/// stream anywhere = known-host embed fallback rows if the
/// page carried any, else honest empty (Verify upstream).
Future<List<AdultServer>> _missavServers(
    JavSource source, String pageUrl) async {
  final Stopwatch clock = Stopwatch()..start();
  int leftSec() => 28 - clock.elapsed.inSeconds;

  bool isWall(String body) =>
      body.contains('Just a moment') ||
      body.contains('cf-chl') ||
      body.contains('Attention Required') ||
      body.contains('Verify you are human');

  // A redirect to the site/language home is not this title:
  // its cards/streams belong to other videos.
  bool landedHome(String url) {
    final List<String> segs = (Uri.tryParse(url)?.pathSegments ??
            const <String>[])
        .where((String e) => e.isNotEmpty)
        .toList();
    return segs.isEmpty ||
        (segs.length == 1 &&
            const <String>{'en', 'ja', 'zh', 'ko', 'th', 'ms', 'id', 'vi'}
                .contains(segs[0].toLowerCase()));
  }

  List<AdultServer> parse(String body, String finalUrl) {
    if (body.isEmpty || isWall(body) || landedHome(finalUrl)) {
      return const <AdultServer>[];
    }
    final String html = _unescape(body);
    final Set<String> seen = <String>{};
    final List<String> streams = <String>[];
    void addStream(String raw) {
      String u = raw.trim();
      if (u.startsWith('//')) u = 'https:$u';
      if (!u.startsWith('http') ||
          _isJunkStreamUrl(u) ||
          _isJunkServerHost(u) ||
          isAdStreamUrl(u) ||
          !seen.add(u)) {
        return;
      }
      streams.add(u);
    }

    for (final RegExpMatch m in _streamRe.allMatches(html)) {
      addStream(m.group(0) ?? '');
    }
    // Packed/obfuscated player script: extractDirectStream
    // unpacks it (the plain scrape above only sees a plain
    // surrit playlist URL).
    final String? direct = extractDirectStream(html, finalUrl);
    if (direct != null) addStream(direct);
    // Old app MissAV stream: the player script carries only a
    // surrit/nineyu/fourhoi host + uuid (packed or plain), no
    // playlist URL anywhere — the generic scrape seated a
    // related preview or nothing, so a seated MissAV row
    // still did not play (phone 2026-12-26). Most frequent
    // uuid is the main player; construct its playlist.
    String missavMain = '';
    final Map<String, (String, int)> uuidHits =
        <String, (String, int)>{};
    for (final RegExpMatch m in RegExp(
            r'((?:[a-z0-9-]+\.)?(?:surrit|nineyu|fourhoi)\.[a-z]+)/([0-9a-f]{8}-[0-9a-f-]{20,})',
            caseSensitive: false)
        .allMatches(html)) {
      final String host = (m.group(1) ?? '').toLowerCase();
      final String uuid = (m.group(2) ?? '').toLowerCase();
      if (host.isEmpty || uuid.isEmpty) continue;
      final (String, int) prev = uuidHits[uuid] ?? (host, 0);
      uuidHits[uuid] = (prev.$1, prev.$2 + 1);
    }
    if (uuidHits.isNotEmpty) {
      final List<MapEntry<String, (String, int)>> ranked =
          uuidHits.entries.toList()
            ..sort((MapEntry<String, (String, int)> a,
                    MapEntry<String, (String, int)> b) =>
                b.value.$2.compareTo(a.value.$2));
      final MapEntry<String, (String, int)> best = ranked.first;
      // Main playlist first: it outranks any related preview
      // the generic scrape found beside it.
      missavMain = 'https://${best.value.$1}/${best.key}/playlist.m3u8';
      streams.insert(0, missavMain);
    }
    if (streams.isNotEmpty) {
      int score(String u) {
        final String l = u.toLowerCase();
        int s = 0;
        if (l.contains('.m3u8')) s -= 4;
        if (l.contains('surrit')) s -= 2;
        if (l.contains('playlist') || l.contains('master')) s -= 1;
        return s;
      }

      streams.sort((String a, String b) => score(a).compareTo(score(b)));
      // The constructed main playlist always wins (sort is not
      // stable and nineyu/fourhoi hosts score lower than surrit).
      if (missavMain.isNotEmpty && streams.contains(missavMain)) {
        streams
          ..remove(missavMain)
          ..insert(0, missavMain);
      }
      final String stream = streams.first;
      return <AdultServer>[
        AdultServer(
            site: source.site,
            pageUrl: finalUrl,
            name: 'MissAV',
            streamUrl: stream,
            quality: _qualityOf(stream),
            uncensored: source.uncensored,
            rank: 6,
            referer: finalUrl),
      ];
    }
    // No stream in the page: known-host embed rows only, so
    // the probe-time embed resolver still gets its turn
    // (never landing HTML as a stream).
    final List<AdultServer> embeds = <AdultServer>[];
    _siteServers(source, html, <String>{}, embeds);
    return embeds
        .where((AdultServer e) => e.embedUrl.isNotEmpty)
        .toList();
  }

  final List<String> candidates = <String>[pageUrl];
  final Uri? uri = Uri.tryParse(pageUrl);
  if (uri != null) {
    for (final String host in const <String>[
      'missav.ws',
      'missav.ai',
      'missav.live',
    ]) {
      final String u = 'https://$host${uri.path}'
          '${uri.hasQuery ? '?${uri.query}' : ''}';
      if (!candidates.contains(u)) candidates.add(u);
    }
  }
  // Uncensored/plain twin slug on the source mirror: the
  // kept twin's page can be streamless while its sibling
  // plays (old exact filter kept one, uncensored first).
  if (uri != null && uri.pathSegments.isNotEmpty) {
    final String slug = uri.pathSegments.last;
    final String twin = slug.isEmpty
        ? ''
        : slug.endsWith('-uncensored')
        ? slug.substring(0, slug.length - '-uncensored'.length)
        : '$slug-uncensored';
    if (twin.isNotEmpty && twin != slug) {
      final List<String> segs = List<String>.of(uri.pathSegments);
      segs[segs.length - 1] = twin;
      final String u = uri.replace(pathSegments: segs).toString();
      if (!candidates.contains(u)) candidates.add(u);
    }
  }
  List<AdultServer> fallback = const <AdultServer>[];
  // Plain legs in parallel: a walled mirror answers in
  // ~3.5 s, serial legs ate the render's budget and the
  // 28 s cap discarded a late mirror's stream whole.
  final List<AdultFetchResult> plains = await Future.wait(candidates
      .map((String u) => adultGet(u, timeoutSec: 8, referer: u)));
  for (int i = 0; i < candidates.length; i++) {
    final AdultFetchResult r = plains[i];
    if (!r.ok || r.blocked) continue;
    final List<AdultServer> rows =
        parse(r.body, r.url.isNotEmpty ? r.url : candidates[i]);
    if (rows.any((AdultServer e) => e.streamUrl.isNotEmpty)) {
      return rows;
    }
    if (fallback.isEmpty && rows.isNotEmpty) fallback = rows;
  }
  // Hidden browser (same Verify jar/UA), source mirror
  // first, then the next mirror while budget remains: a
  // render on the cleared mirror is the rescue, and one
  // walled render must not end the walk. waitFor the player
  // CDN host, never 'video' (the shell's own <video> tag
  // returned the page before the player script landed).
  for (int i = 0; i < candidates.length && i < 2; i++) {
    final int left = leftSec();
    if (left < 6) break;
    final int renderSec = left > 12 ? 12 : left;
    final String? rendered = await nativeHiddenPage(candidates[i],
            waitFor: 'surrit', timeoutSec: renderSec)
        .timeout(Duration(seconds: renderSec),
            onTimeout: () => null);
    if (rendered == null || rendered.isEmpty) continue;
    final List<AdultServer> rows = parse(rendered, candidates[i]);
    if (rows.any((AdultServer e) => e.streamUrl.isNotEmpty)) {
      return rows;
    }
    if (fallback.isEmpty && rows.isNotEmpty) fallback = rows;
  }
  return fallback;
}

/// JavMost only, live 2026-12-25 (MVSD-337 + uncensored twin +
/// SONE-620): title-page server buttons are
/// select_part(part, group, this, 'parent'|'child', code, code2,
/// code3) with encrypted codes and no URL anywhere in the HTML.
/// The page POSTs {group, part, code, code2, code3, value,
/// sound:'av'} form-encoded to url_source (YREdIr base +
/// 'ri3123o235r/') and gets {status:'success', data:[embedUrl]}
/// (mostplayer / dooplayer / emturbovid / playersb embeds).
/// Parent buttons carry the SERVER n label per group; child
/// buttons are the part rows (one group can carry two part-1
/// children with different codes = two real embeds, SONE-620).
/// Replay that ajax per child (parallel, capped) and seat every
/// returned embed as its own row, website order first. The
/// endpoint/value var names are read from the page itself, so a
/// rotation does not silently seat a guessed URL; any failure
/// seats nothing and the generic path runs as before.
Future<List<AdultServer>> _javmostServers(
    JavSource source, String html, Set<String> seen) async {
  final RegExp btnRe = RegExp(
      r'''select_part\('(\d+)','(\d+)',this,'(parent|child)','([^']+)','([^']+)','([^']+)'\)"[^>]*>([\s\S]*?)</button>''',
      caseSensitive: false);
  final Map<String, String> labels = <String, String>{};
  final List<List<String>> children = <List<String>>[];
  for (final RegExpMatch m in btnRe.allMatches(html)) {
    final String part = m.group(1) ?? '1';
    final String group = m.group(2) ?? '';
    final String kind = m.group(3) ?? '';
    if (kind == 'parent') {
      final String lab = _stripTags(m.group(7) ?? '').toUpperCase();
      if (lab.isNotEmpty) labels[group] = lab;
    } else if (children.length < 12) {
      children.add(<String>[
        part,
        group,
        m.group(4) ?? '',
        m.group(5) ?? '',
        m.group(6) ?? '',
      ]);
    }
  }
  if (children.isEmpty) return const <AdultServer>[];
  // Page-carried ajax endpoint + value token (names rotate):
  // var YREdIr='https://www.javmost.ws/'; url_source=YREdIr+'x/';
  // data:{...'value':YWRzMQo,...}; var YWRzMQo='...';
  String endpoint = '';
  final RegExpMatch? srcM =
      RegExp(r"url_source\s*=\s*([A-Za-z0-9_$]+)\s*\+\s*'([^']+)'")
          .firstMatch(html);
  if (srcM != null) {
    final String baseVar = srcM.group(1) ?? '';
    final String? base = RegExp(
            'var\\s+${RegExp.escape(baseVar)}\\s*=\\s*\'([^\']+)\'')
        .firstMatch(html)
        ?.group(1);
    if (base != null && base.startsWith('http')) {
      endpoint = '$base${srcM.group(2) ?? ''}';
    }
  }
  if (endpoint.isEmpty) {
    final Uri? u = Uri.tryParse(source.url);
    if (u == null || u.host.isEmpty) return const <AdultServer>[];
    endpoint = '${u.origin}/ri3123o235r/';
  }
  String value = '';
  final String? valueVar =
      RegExp(r"'value'\s*:\s*([A-Za-z0-9_$]+)").firstMatch(html)?.group(1);
  if (valueVar != null) {
    value = RegExp(
            'var\\s+${RegExp.escape(valueVar)}\\s*=\\s*\'([^\']+)\'')
        .firstMatch(html)
            ?.group(1) ??
        '';
  }
  if (value.isEmpty) return const <AdultServer>[];
  final List<AdultServer> rows = <AdultServer>[];
  final Map<String, int> groupSeen = <String, int>{};
  final Set<String> embedKeys = <String>{};
  await Future.wait(children.map((List<String> c) async {
    final String part = c[0];
    final String group = c[1];
    final String body = <String, String>{
      'group': group,
      'part': part,
      'code': c[2],
      'code2': c[3],
      'code3': c[4],
      'value': value,
      'sound': 'av',
    }
        .entries
        .map((MapEntry<String, String> e) =>
            '${Uri.encodeQueryComponent(e.key)}='
            '${Uri.encodeQueryComponent(e.value)}')
        .join('&');
    // Phone d54ba31 JavMost play na: one plain-Dart POST per
    // child, 10 s, no redirect follow — a single transport
    // hiccup / www->apex 301 on the phone line emptied the
    // ajax and (with clean() dropping generic rows) Source.
    // Bounded retry: 7 s + 7 s, redirect followed once;
    // children run parallel so the stack stays in the 30 s
    // race cap beside the 10 s detail fetch.
    (int, String) answer = await _javmostPost(
        endpoint, body, 'application/x-www-form-urlencoded',
        referer: source.url,
        headers: const <String, String>{
          'X-Requested-With': 'XMLHttpRequest',
        },
        timeoutSec: 7,
        followRedirectOnce: true);
    if (answer.$1 != 200 || answer.$2.isEmpty) {
      answer = await _javmostPost(
          endpoint, body, 'application/x-www-form-urlencoded',
          referer: source.url,
          headers: const <String, String>{
            'X-Requested-With': 'XMLHttpRequest',
          },
          timeoutSec: 7,
          followRedirectOnce: true);
    }
    final (int status, String text) = answer;
    if (status != 200 || text.isEmpty) return;
    List<dynamic> data = const <dynamic>[];
    try {
      final dynamic decoded = jsonDecode(text);
      if (decoded is Map && decoded['data'] is List) {
        data = decoded['data'] as List<dynamic>;
      }
    } catch (e) {
      return; // Not the ajax JSON: no row, never a guessed embed.
    }
    for (final dynamic e in data) {
      String u = '$e'.replaceAll(r'\/', '/').trim();
      if (u.startsWith('//')) u = 'https:$u';
      // http embed twin of a known host: upgrade, never drop
      // the site's real server for its scheme spelling.
      if (u.startsWith('http://')) u = 'https://${u.substring(7)}';
      final Uri? uri = Uri.tryParse(u);
      // Only known embed hosts seat: ajax can carry a parked
      // playersb lander / ad URL as a fake server (live
      // MISM-193 SERVER 3). Same embed under a re-signed
      // query is one server, not two rows.
      final String embedKey =
          '${uri?.host.toLowerCase() ?? ''}${uri?.path ?? ''}';
      if (uri == null ||
          uri.scheme != 'https' ||
          uri.host.isEmpty ||
          isLoopbackOrMetadataHost(uri.host) ||
          uri.host.toLowerCase().contains('playersb') ||
          // Known embed families incl. videplay (BJP's
          // current host, JavMost may rotate to it): a host
          // spelling outside _serverHostRe must not drop
          // the ajax-returned real server. Ad/lander hosts
          // match none of these and still drop.
          !(_serverHostRe.hasMatch(_hostOf(u)) ||
              _hostOf(u).contains('videplay') ||
              _hostOf(u).contains('mostplayer') ||
              _hostOf(u).contains('dooplayer') ||
              _hostOf(u).contains('emturbo') ||
              _hostOf(u).contains('javplayers')) ||
          _isJunkStreamUrl(u) ||
          isAdStreamUrl(u) ||
          !embedKeys.add(embedKey) ||
          !seen.add(u)) {
        continue;
      }
      final String serverLab = labels[group] ?? 'SERVER';
      final int serverNo =
          int.tryParse(serverLab.replaceAll(RegExp(r'[^0-9]'), '')) ?? 9;
      final int nth = (groupSeen[group] = (groupSeen[group] ?? 0) + 1);
      final bool multiPart = part != '1' || nth > 1;
      rows.add(AdultServer(
        site: source.site,
        pageUrl: source.url,
        name: multiPart ? '$serverLab part $part' : serverLab,
        embedUrl: u,
        uncensored: source.uncensored,
        // Website order inside JavMost (SERVER 1 first); 20+
        // keeps proven fast servers of other sites ahead.
        rank: 20 + serverNo,
        // The embed sat in an iframe on the title page; that
        // Referer is what its player checks (frame-ancestors).
        referer: source.url,
      ));
    }
  }));
  rows.sort((AdultServer a, AdultServer b) {
    if (a.rank != b.rank) return a.rank.compareTo(b.rank);
    return a.name.compareTo(b.name);
  });
  return rows;
}

/// JavMost mostplayer/dooplayer embed, live 2026-12-25: a plain
/// fetch answers 204 empty; with Sec-Fetch-Dest: iframe (the
/// request the website's iframe makes) it answers the player
/// page carrying x-embed-token/api/et/sig meta. Its player JS
/// POSTs {ref: embed-origin} to <api>/<token> with X-Embed-*
/// headers and plays the returned HLS url; the CDN playlist
/// answers 403 without the embed Referer and 200 with it, so
/// referer is seated to the embed URL (probe and player fetch
/// exactly as the website does). The embed page's ad script is
/// never read; only the API stream seats. Failure falls through
/// to the generic path; never a guessed stream.
Future<bool> _javmostResolveEmbed(AdultServer server) async {
  final String host = _hostOf(server.embedUrl);
  if (!host.contains('mostplayer') && !host.contains('dooplayer')) {
    return false;
  }
  final String ref =
      server.referer.isNotEmpty ? server.referer : server.pageUrl;
  (int, String) embedAnswer = await _javmostGet(server.embedUrl,
      referer: ref,
      headers: const <String, String>{
        'Sec-Fetch-Dest': 'iframe',
        'Sec-Fetch-Mode': 'navigate',
        'Sec-Fetch-Site': 'cross-site',
      },
      timeoutSec: 7,
      followRedirectOnce: true);
  if (embedAnswer.$1 == 0 || embedAnswer.$2.isEmpty) {
    embedAnswer = await _javmostGet(server.embedUrl,
        referer: ref,
        headers: const <String, String>{
          'Sec-Fetch-Dest': 'iframe',
          'Sec-Fetch-Mode': 'navigate',
          'Sec-Fetch-Site': 'cross-site',
        },
        timeoutSec: 7,
        followRedirectOnce: true);
  }
  final (int status, String page) = embedAnswer;
  if (status != 200 || page.isEmpty) return false;
  String meta(String name) {
    final RegExpMatch? m = RegExp(
            'content="([^"]*)"\\s*name="?${RegExp.escape(name)}"?',
            caseSensitive: false)
        .firstMatch(page);
    if (m != null) return m.group(1) ?? '';
    return RegExp(
                'name="?${RegExp.escape(name)}"?\\s*content="([^"]*)"',
                caseSensitive: false)
            .firstMatch(page)
            ?.group(1) ??
        '';
  }

  final String api = meta('x-embed-api').replaceAll(RegExp(r'/+$'), '');
  final String token = meta('x-embed-token');
  final Uri? apiUri = Uri.tryParse(api);
  if (api.isEmpty ||
      token.isEmpty ||
      apiUri == null ||
      apiUri.scheme != 'https' ||
      apiUri.host.isEmpty ||
      isLoopbackOrMetadataHost(apiUri.host)) {
    return false;
  }
  final Uri? embedUri = Uri.tryParse(server.embedUrl);
  if (embedUri == null) return false;
  final (int apiStatus, String apiText) = await _javmostPost(
      '$api/${Uri.encodeComponent(token)}',
      jsonEncode(<String, String>{'ref': embedUri.origin}),
      'application/json',
      referer: server.embedUrl,
      headers: <String, String>{
        'X-Embed-Auth': '1',
        'X-Embed-ET': meta('x-embed-et'),
        'X-Embed-SIG': meta('x-embed-sig'),
      },
      timeoutSec: 7,
      followRedirectOnce: true);
  if (apiStatus != 200 || apiText.isEmpty) return false;
  String stream = '';
  try {
    final dynamic decoded = jsonDecode(apiText);
    if (decoded is Map && decoded['ok'] == true) {
      stream = '${decoded['url'] ?? ''}'.trim();
    }
  } catch (e) {
    return false;
  }
  final Uri? streamUri = Uri.tryParse(stream);
  final String lower = stream.toLowerCase();
  // Phone START-695 (2026-12-26) JavMost Failed while the
  // website's SERVER 1 played: its only server is dooplayer,
  // whose x-embed API answers an extensionless direct MP4
  // (cdn.mostplayer.com/stream?t=..., ftypisom live VM same
  // day) — no .m3u8/.mp4 spelling, so this guard rejected
  // the real file and the row settled Failed. The API answer
  // itself is the provenance: accept its extensionless CDN
  // file on the embed family's own CDN hosts only, proven
  // by ftyp below before seating. Any other extensionless
  // host still rejects exactly as before.
  final String streamHost = streamUri?.host.toLowerCase() ?? '';
  final bool apiCdnFile = (streamHost == 'mostplayer.com' ||
          streamHost.endsWith('.mostplayer.com') ||
          streamHost == 'dooplayer.com' ||
          streamHost.endsWith('.dooplayer.com')) &&
      streamUri != null &&
      streamUri.path.contains('/stream');
  if (streamUri == null ||
      streamUri.scheme != 'https' ||
      streamUri.host.isEmpty ||
      isLoopbackOrMetadataHost(streamUri.host) ||
      !(lower.contains('.m3u8') || lower.contains('.mp4') || apiCdnFile) ||
      _isJunkStreamUrl(stream) ||
      isAdStreamUrl(stream)) {
    return false;
  }
  // Phone MISM-193 (2026-12-26) SERVER 1 yellow 0:00: the
  // API answered ok:true but its CDN playlist answered 502
  // 'Check upstream response' with the embed Referer (403
  // without), live VM same day. Seating that stream painted
  // yellow and Play Now sat on a dead file. Prove the
  // playlist itself before seating: #EXTM3U seats, a
  // definitive non-playlist answer marks the row red (no
  // stream seated, generic render skipped by returning
  // true) so auto-next reaches SERVER 2/4; a timeout stays
  // honest yellow via the generic path.
  if (lower.contains('.m3u8')) {
    final (int plStatus, String pl) =
        await _javmostGet(stream, referer: server.embedUrl);
    if (plStatus == 200 && pl.contains('#EXTM3U')) {
      // Phone AVSA-287 (2026-12-26) JavMost low quality: a
      // master playlist seated as-is lets the player start
      // on its lowest adaptive rung. Seat the highest
      // RESOLUTION variant playlist directly (proven
      // #EXTM3U first); a media playlist (AVSA-287 live:
      // single encode, no variants) seats unchanged.
      String bestVariant = '';
      int bestHeight = 0;
      final List<String> lines = pl.split('\n');
      for (int i = 0; i < lines.length; i++) {
        if (!lines[i].contains('#EXT-X-STREAM-INF')) continue;
        final int h = int.tryParse(RegExp(r'RESOLUTION=\d+x(\d+)')
                    .firstMatch(lines[i])
                    ?.group(1) ??
                '') ??
            0;
        for (int j = i + 1; j < lines.length; j++) {
          final String cand = lines[j].trim();
          if (cand.isEmpty || cand.startsWith('#')) continue;
          if (h > bestHeight) {
            bestHeight = h;
            bestVariant = streamUri.resolve(cand).toString();
          }
          break;
        }
      }
      if (bestVariant.isNotEmpty && bestVariant != stream) {
        final (int vStatus, String vPl) =
            await _javmostGet(bestVariant, referer: server.embedUrl);
        if (vStatus == 200 && vPl.contains('#EXTM3U')) {
          server.streamUrl = bestVariant;
          server.referer = server.embedUrl;
          return true;
        }
      }
      server.streamUrl = stream;
      server.referer = server.embedUrl;
      return true;
    }
    if (plStatus == 403 ||
        plStatus == 404 ||
        plStatus == 410 ||
        plStatus == 502 ||
        plStatus == 503) {
      server.status = 0;
      return true;
    }
    return false;
  }
  if (apiCdnFile && !lower.contains('.mp4')) {
    // Extensionless API file: prove MP4 (ftyp at byte 4,
    // 1 KB Range) before seating; definitive death marks
    // red so auto-next reaches the next server, a timeout
    // stays honest yellow via the generic path.
    final (int fStatus, String fBody) = await _javmostGet(stream,
        referer: server.embedUrl,
        headers: const <String, String>{'Range': 'bytes=0-1023'},
        timeoutSec: 7,
        followRedirectOnce: true);
    if ((fStatus == 200 || fStatus == 206) &&
        fBody.length >= 8 &&
        fBody.substring(4, 8) == 'ftyp') {
      server.streamUrl = stream;
      server.referer = server.embedUrl;
      return true;
    }
    if (fStatus == 403 ||
        fStatus == 404 ||
        fStatus == 410 ||
        fStatus == 502 ||
        fStatus == 503) {
      server.status = 0;
      return true;
    }
    return false;
  }
  server.streamUrl = stream;
  server.referer = server.embedUrl;
  return true;
}

/// JavMost-lane plain Dart GET/POST (phone UA, whole-fetch
/// deadline, capped body, no redirect following: a redirect
/// target is never re-POSTed the ajax codes). Cookieless by
/// design: the site ajax + embed API answered cookieless live
/// 2026-12-25, and the native jar answer is authoritative in
/// adultGet, which cannot POST or send Sec-Fetch-Dest.
Future<(int, String)> _javmostGet(String url,
        {String referer = '',
        Map<String, String> headers = const <String, String>{},
        int timeoutSec = 10,
        bool followRedirectOnce = false}) =>
    _javmostRequest('GET', url, '',
        referer: referer,
        headers: headers,
        timeoutSec: timeoutSec,
        followRedirectOnce: followRedirectOnce);

Future<(int, String)> _javmostPost(String url, String body,
        String contentType,
        {String referer = '',
        Map<String, String> headers = const <String, String>{},
        int timeoutSec = 10,
        bool followRedirectOnce = false}) =>
    _javmostRequest('POST', url, body,
        contentType: contentType,
        referer: referer,
        headers: headers,
        timeoutSec: timeoutSec,
        followRedirectOnce: followRedirectOnce);

Future<(int, String)> _javmostRequest(String method, String url,
    String body,
    {String contentType = '',
    String referer = '',
    Map<String, String> headers = const <String, String>{},
    int timeoutSec = 10,
    bool followRedirectOnce = false}) async {
  Uri? uri = Uri.tryParse(url);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty ||
      isLoopbackOrMetadataHost(uri.host)) {
    return (0, '');
  }
  final HttpClient client = HttpClient()
    ..connectionTimeout = Duration(seconds: timeoutSec < 8 ? timeoutSec : 8)
    ..userAgent = _ua;
  final Stopwatch deadline = Stopwatch()..start();
  Duration left() {
    final int ms = timeoutSec * 1000 - deadline.elapsedMilliseconds;
    return Duration(milliseconds: ms < 1 ? 1 : ms);
  }

  try {
    // One redirect hop, opt-in (GIGA/BestJavPorn/JavMost
    // callers): a www->apex / http->https 301 on the phone
    // line answered the ajax/getVideo POST with an empty
    // redirect body and the row settled streamless, while
    // the website's own fetch follows it. Re-POST the same
    // body once, https target only, same deadline.
    for (int hop = 0; hop < 2; hop++) {
      final Uri cur = uri!;
      final HttpClientRequest req = method == 'POST'
          ? await client.postUrl(cur).timeout(left())
          : await client.getUrl(cur).timeout(left());
      req.followRedirects = false;
      req.headers.set(HttpHeaders.acceptHeader,
          'text/html,application/xhtml+xml,application/json,*/*');
      req.headers.set(HttpHeaders.acceptLanguageHeader, 'en-US,en;q=0.9');
      if (referer.isNotEmpty) {
        req.headers.set(HttpHeaders.refererHeader, referer);
      }
      headers.forEach(req.headers.set);
      if (method == 'POST') {
        req.headers.set(HttpHeaders.contentTypeHeader, contentType);
        req.add(utf8.encode(body));
      }
      final HttpClientResponse res = await req.close().timeout(left());
      final String? location =
          res.headers.value(HttpHeaders.locationHeader);
      final bool redirect = res.statusCode == 301 ||
          res.statusCode == 302 ||
          res.statusCode == 307 ||
          res.statusCode == 308;
      if (followRedirectOnce &&
          hop == 0 &&
          redirect &&
          location != null &&
          location.isNotEmpty) {
        final Uri next = cur.resolve(location);
        if (next.scheme == 'https' &&
            next.host.isNotEmpty &&
            !isLoopbackOrMetadataHost(next.host)) {
          try {
            await res.drain<void>().timeout(left());
          } catch (_) {
            // Redirect body is not the answer; follow anyway.
          }
          uri = next;
          continue;
        }
      }
      final Uint8List bodyBytes = await _readBodyBounded(
          res.timeout(left()),
          limit: 2 * 1024 * 1024 + 1,
          overall: left());
      return (
        res.statusCode,
        utf8.decode(bodyBytes, allowMalformed: true)
      );
    }
    return (0, '');
  } catch (e) {
    return (0, '');
  } finally {
    client.close(force: true);
  }
}

/// JavGuru searcho resolve (live 2026-12-25, MBRAA-364 all
/// six servers): the searcho page is a click-to-activate
/// shell - iframe src=about:blank, stream only loads after
/// start_player() builds base + '?' + rtype + 'r=' +
/// reverse(token), token split across three data-* attrs
/// named in window.cfg.keys. The hidden render waited for
/// <video> without clicking, so every row stayed Failed
/// while the website played. Replicate the click in plain
/// Dart: fetch shell, parse cfg + token parts, fetch the
/// real player URL (302 to the server embed: SB javclan,
/// VO voe mirror, LU lulustream, VI vidara, DD dood-family),
/// extract the file (packed JS / dood pass_md5 included),
/// one nested iframe hop. False = generic path unchanged.
/// Never a guessed stream; green only via probe proof.
Future<bool> _javguruResolveEmbed(AdultServer server) async {
  final Stopwatch clock = Stopwatch()..start();
  final String ref =
      server.referer.isNotEmpty ? server.referer : server.pageUrl;
  // Phone HRSM-173 (2026-12-26): only SB/LU seated of six.
  // Shell ~2.5 s + real embed 5-8.7 s live on VM, slower on
  // phone VPN: the old shell 8 s / embed 8 s deadlines killed
  // VO (8.7 s) and JK (7.8 s) mid-fetch, VI (vidara) never
  // extracts without its POST /api/stream, and DD (vide0)
  // answers plain Dart 403 Cloudflare while the generic
  // fallback rendered the searcho shell (no click) instead
  // of the real embed. Wider deadlines inside the 25 s
  // probe cap, vidara POST, and a hidden render of the REAL
  // embed on wall/extract-fail seat all six; green stays
  // probe-only.
  final (int shellStatus, String shellUrl, String shell) =
      await _xmDartGet(server.embedUrl, ref, deadlineSec: 10);
  if (shellStatus != 200 || shell.isEmpty) return false;
  String cfgVal(String key) =>
      RegExp("$key:\\s*'([^']+)'").firstMatch(shell)?.group(1) ?? '';
  final String cid = cfgVal('cid');
  final String base = cfgVal('base');
  final String rtype = cfgVal('rtype');
  final String keysRaw =
      RegExp(r'keys:\s*\[([^\]]+)\]').firstMatch(shell)?.group(1) ?? '';
  final List<String> keys = RegExp(r"'(data-[^']+)'")
      .allMatches(keysRaw)
      .map((RegExpMatch m) => m.group(1) ?? '')
      .where((String k) => k.isNotEmpty)
      .toList();
  if (cid.isEmpty ||
      base != 'https://jav.guru/searcho/' ||
      !RegExp(r'^[a-z]$').hasMatch(rtype) ||
      keys.length != 3) {
    return false;
  }
  final String div = RegExp('id="${RegExp.escape(cid)}"([^>]*)>')
          .firstMatch(shell)
          ?.group(1) ??
      '';
  if (div.isEmpty) return false;
  final StringBuffer token = StringBuffer();
  for (final String k in keys) {
    final String v =
        RegExp('${RegExp.escape(k)}="([^"]*)"').firstMatch(div)?.group(1) ??
            '';
    if (v.isEmpty) return false;
    token.write(v);
  }
  final String tok = token.toString();
  if (!RegExp(r'^[A-Za-z0-9]+$').hasMatch(tok)) return false;
  final String real = '$base?${rtype}r=${tok.split('').reversed.join()}';
  int guruHops = 0;
  // VOE (STREAM VO, live HRSM-173 2026-12-26): the
  // application/json payload is now a one-item LIST holding
  // the encoded string, not a map with 'source'. The shared
  // extractor only handled the map shape, so VO fell through
  // to the page's BigBuckBunny decoy (junk-filtered) and a
  // render that extracts the same decoy - VO never seated.
  // Decode the list shape here, JavGuru-only: ROT13, strip
  // markers, base64, shift -3 reversed, base64 JSON, source.
  String? guruVoe(String body) {
    for (final RegExpMatch m in RegExp(
            r'''<script[^>]*type=["']application/json["'][^>]*>([\s\S]*?)</script>''',
            caseSensitive: false)
        .allMatches(body)) {
      try {
        dynamic data = jsonDecode(m.group(1) ?? '');
        if (data is List && data.isNotEmpty) data = data.first;
        final String raw = data is String
            ? data
            : data is Map
                ? '${data['source'] ?? data['direct_access_url'] ?? ''}'
                : '';
        if (raw.length < 40) continue;
        String t = raw.replaceAllMapped(RegExp(r'[a-zA-Z]'), (Match c) {
          final String ch = c.group(0) ?? '';
          final int b = ch.codeUnitAt(0) <= 90 ? 65 : 97;
          return String.fromCharCode(
              (ch.codeUnitAt(0) - b + 13) % 26 + b);
        });
        for (final String marker in const <String>[
          '@\$', '^^', '~@', '%?', '*~', '!!', '#&'
        ]) {
          t = t.split(marker).join('');
        }
        while (t.length % 4 != 0) {
          t += '=';
        }
        String decoded = latin1.decode(base64Decode(t));
        decoded = String.fromCharCodes(
            decoded.codeUnits.map((int c) => c - 3).toList().reversed);
        while (decoded.length % 4 != 0) {
          decoded += '=';
        }
        final dynamic inner =
            jsonDecode(latin1.decode(base64Decode(decoded)));
        if (inner is! Map) continue;
        final String stream =
            '${inner['source'] ?? inner['direct_access_url'] ?? ''}'
                .trim();
        if (stream.startsWith('https://') &&
            isDirectStreamUrl(stream) &&
            !isLandingEmbedUrl(stream) &&
            !_isJunkStreamUrl(stream) &&
            !isAdStreamUrl(stream)) {
          return stream;
        }
      } catch (_) {
        // Not a VOE payload; generic extraction already ran.
      }
    }
    return null;
  }

  // Hidden render of the REAL embed (Verify jar): DD vide0
  // 403s plain Dart (Cloudflare) and a JS-shell embed yields
  // no file in raw HTML. Never renders the searcho shell.
  Future<String?> guruRender(String url) async {
    // Phone fccadaf: SB+VI play, DD still dead. vide0 (and
    // every dood mirror, live 2026-12-26) 403s plain Dart
    // Cloudflare; the hidden WebView is the only route and
    // one 10 s render can end inside the CF challenge. A
    // second render reuses the jar the challenge just set,
    // so retry once inside the same 24 s clock instead of
    // settling yellow after a single attempt.
    String? direct;
    for (int attempt = 0; attempt < 2 && direct == null; attempt++) {
      final int leftR = 24 - clock.elapsed.inSeconds;
      if (leftR < 4) return null;
      final int budget = attempt == 0 && leftR > 12 ? 9 : leftR;
      final String? rendered = await nativeHiddenPage(url,
          waitFor: 'video', timeoutSec: budget > 12 ? 12 : budget);
      if (rendered == null || rendered.isEmpty) continue;
      direct = extractDirectStream(rendered, url);
      direct ??= guruVoe(rendered);
      direct ??= await resolveDoodPassMd5(rendered, url);
      if (direct != null &&
          (isLandingEmbedUrl(direct) ||
              _isJunkStreamUrl(direct) ||
              isAdStreamUrl(direct))) {
        direct = null;
      }
    }
    if (direct == null ||
        isLandingEmbedUrl(direct) ||
        _isJunkStreamUrl(direct) ||
        isAdStreamUrl(direct)) {
      return null;
    }
    final String origin = Uri.tryParse(url)?.origin ?? '';
    if (origin.isNotEmpty) server.referer = '$origin/';
    return direct;
  }

  // Vidara (STREAM VI): file only from POST /api/stream
  // {filecode} -> streaming_url (live HRSM-173); raw embed
  // HTML carries no stream, so extraction always missed it.
  Future<String?> guruVidara(String finalUrl) async {
    final Uri? u = Uri.tryParse(finalUrl);
    if (u == null || !u.host.contains('vidara')) return null;
    final String code = RegExp(r'/e/([A-Za-z0-9]+)')
            .firstMatch(u.path)
            ?.group(1) ??
        '';
    if (code.isEmpty || 24 - clock.elapsed.inSeconds < 5) return null;
    final (int status, String text) = await _javmostPost(
        '${u.origin}/api/stream',
        jsonEncode(<String, String>{'filecode': code}),
        'application/json',
        referer: finalUrl);
    if (status != 200 || text.isEmpty) return null;
    try {
      final dynamic j = jsonDecode(text);
      final String stream =
          j is Map ? '${j['streaming_url'] ?? ''}'.trim() : '';
      if (stream.startsWith('https://') &&
          isDirectStreamUrl(stream) &&
          !_isJunkStreamUrl(stream) &&
          !isAdStreamUrl(stream)) {
        server.referer = '${u.origin}/';
        return stream;
      }
    } catch (_) {
      // Malformed API answer: honest yellow, never guessed.
    }
    return null;
  }

  Future<String?> fromEmbed(String url, String pageRef, int depth) async {
    final int leftG = 24 - clock.elapsed.inSeconds;
    if (leftG < 3) return null;
    // JK maxstream embed took 19.1 s live (2026-12-26) and
    // LU/VO 5-8.4 s on VM, slower on phone VPN: the 13 s
    // embed deadline killed JK mid-fetch and starved LU.
    // 20 s inside the 24 s clock / 25 s probe cap; a walled
    // embed still returns fast (403) and renders after.
    final int wantG = depth == 0 ? 20 : 7;
    final (int status, String finalUrl, String body) =
        await _xmDartGet(url, pageRef,
            deadlineSec: wantG > leftG ? leftG : wantG);
    if (status != 200 || body.isEmpty) {
      // Walled/slow real embed (DD vide0 403): render it in
      // the hidden browser instead of dropping the server.
      return depth == 0 ? guruRender(finalUrl) : null;
    }
    if (isDirectStreamUrl(finalUrl) && !_isJunkStreamUrl(finalUrl)) {
      server.referer = pageRef;
      return finalUrl;
    }
    String? direct = extractDirectStream(body, finalUrl);
    direct ??= guruVoe(body);
    direct ??= await resolveDoodPassMd5(body, finalUrl);
    if (direct != null &&
        direct.isNotEmpty &&
        !isLandingEmbedUrl(direct) &&
        !_isJunkStreamUrl(direct) &&
        !isAdStreamUrl(direct)) {
      final String origin = Uri.tryParse(finalUrl)?.origin ?? '';
      if (origin.isNotEmpty) server.referer = '$origin/';
      return direct;
    }
    if (depth == 0) {
      final String? vidara = await guruVidara(finalUrl);
      if (vidara != null) return vidara;
    }
    if (depth >= 1) return null;
    for (final RegExpMatch m in RegExp(
            r'''<iframe[^>]+(?:src|data-src|data-lazy-src)\s*=\s*["']([^"'\s<>]+)["']''',
            caseSensitive: false)
        .allMatches(body.replaceAll(r'\/', '/'))) {
      String hop = (m.group(1) ?? '').trim();
      if (hop.startsWith('//')) hop = 'https:$hop';
      if (hop.startsWith('/')) hop = _abs(finalUrl, hop);
      final Uri? hu = Uri.tryParse(hop);
      if (hu == null ||
          hu.scheme != 'https' ||
          hu.host.isEmpty ||
          isLoopbackOrMetadataHost(hu.host) ||
          isAdStreamUrl(hop) ||
          RegExp(r'google|doubleclick|exoclick|popads|captcha|disqus',
                  caseSensitive: false)
              .hasMatch(hop)) {
        continue;
      }
      // Bounded: at most 3 nested iframe attempts total, so a
      // page full of iframes cannot stack 12 s fetches past
      // the 25 s probe cap and settle yellow/Failed.
      if (++guruHops > 3) return null;
      final String? got = await fromEmbed(hop, finalUrl, depth + 1);
      if (got != null) return got;
    }
    // Raw HTML + hops yielded no file (JS-shell embed):
    // render the real embed, never drop the server silently.
    return guruRender(finalUrl);
  }

  final String? direct = await fromEmbed(real, shellUrl, 0);
  if (direct == null) return false;
  server.streamUrl = direct;
  return true;
}


/// SupJav embed resolve (live 2026-12-25): lk1.supremejav.com/
/// supjav.php?c=<reversed hex> 302s to the real hoster
/// (TV/FST/ST/VOE...) ONLY with a supjav.com Referer — no
/// Referer answers a PHP warning page, no redirect. The
/// generic path fetched lk1 with the detail Referer, but its
/// hidden-render fallback rendered lk1 itself with no
/// Referer (nativeHiddenPage sends none), so a JS-shell
/// hoster never yielded a file and the row settled streamless.
/// Here: plain fetch with the detail Referer, strip lk1's
/// #supjav.com@<code> fragment, extract from the hoster page,
/// else hidden-render the FINAL hoster URL (never lk1).
/// A final answer still on lk1 / an ad host is no hoster:
/// honest yellow, Refresh re-resolves. Bounded inside the
/// 25 s probe budget.
Future<void> _supjavResolveEmbed(AdultServer server) async {
  final String ref =
      server.referer.isNotEmpty ? server.referer : server.pageUrl;
  final Stopwatch clock = Stopwatch()..start();
  AdultFetchResult r =
      await adultGet(server.embedUrl, timeoutSec: 9, referer: ref);
  if (!r.ok && clock.elapsed.inSeconds < 6) {
    // One retry on a fast fail only: lk1/hosters answer
    // slow intermittently, but a slow first leg + retry +
    // render would blow the 25 s probe budget and the
    // seated stream would land after the row settled.
    r = await adultGet(server.embedUrl, timeoutSec: 7, referer: ref);
  }
  if (!r.ok) return;
  String fin = r.url.split('#').first;
  if (fin.isEmpty) fin = server.embedUrl;
  final String finHost = _hostOf(fin);
  if (finHost.endsWith('supremejav.com') || isAdStreamUrl(fin)) return;
  String? direct = extractDirectStream(r.body, fin);
  direct ??= await resolveDoodPassMd5(r.body, fin);
  if (direct == null || isLandingEmbedUrl(direct) || _isJunkStreamUrl(direct)) {
    direct = null;
    // One nested iframe hop on the hoster page.
    for (final RegExpMatch m in RegExp(
            r'''<iframe[^>]+(?:src|data-src|data-lazy-src)\s*=\s*["']([^"'\s<>]+)["']''',
            caseSensitive: false)
        .allMatches(r.body.replaceAll(r'\/', '/'))) {
      String hop = (m.group(1) ?? '').trim();
      if (hop.startsWith('//')) hop = 'https:$hop';
      if (hop.startsWith('/')) hop = _abs(fin, hop);
      if (!hop.startsWith('http') || isAdStreamUrl(hop)) continue;
      if (!_serverHostRe.hasMatch(_hostOf(hop))) continue;
      final int leftS = 22 - clock.elapsed.inSeconds;
      if (leftS < 4) break;
      final AdultFetchResult hr = await adultGet(hop,
          timeoutSec: leftS > 8 ? 8 : leftS, referer: fin);
      if (!hr.ok) continue;
      direct = extractDirectStream(hr.body, hr.url.split('#').first);
      direct ??= await resolveDoodPassMd5(hr.body, hr.url);
      if (direct != null &&
          !isLandingEmbedUrl(direct) &&
          !_isJunkStreamUrl(direct)) {
        fin = hr.url.split('#').first;
        break;
      }
      direct = null;
    }
  }
  if (direct == null) {
    // JS-shell hoster: render the final hoster page in the
    // hidden browser (Verify jar), never lk1 without Referer.
    final int leftR = 24 - clock.elapsed.inSeconds;
    final String? rendered = leftR < 4
        ? null
        : await nativeHiddenPage(fin,
            waitFor: 'video', timeoutSec: leftR > 10 ? 10 : leftR);
    if (rendered != null && rendered.isNotEmpty) {
      direct = extractDirectStream(rendered, fin);
      direct ??= await resolveDoodPassMd5(rendered, fin);
      if (direct != null &&
          (isLandingEmbedUrl(direct) || _isJunkStreamUrl(direct))) {
        direct = null;
      }
    }
  }
  if (direct == null) return;
  server.streamUrl = direct.split('#').first;
  final String origin = Uri.tryParse(fin)?.origin ?? '';
  if (origin.isNotEmpty) server.referer = '$origin/';
}

/// Must-fix 8: BestJavPorn hidden-render gate. The native
/// hidden queue has 3 slots; SP/VH/SW/DO rows resolve in
/// parallel probe slots and each used to render the videplay
/// shell (18 s) then up to 3 hop renders (12 s each, sequential)
/// — one title could hold every slot far past the 25 s probe
/// slot while SupJav/MissAV/JavGG renders died in queue. BJP
/// renders (videplay + hop, combined) now hold at most 2 slots,
/// always leaving one for neighbours; a row that cannot get a
/// slot inside its own 24 s deadline stays honest yellow
/// (never fake green), Refresh/tap re-resolves it.
int _bjpRenderActive = 0;
final List<_BjpRenderWaiter> _bjpRenderWaiters =
    <_BjpRenderWaiter>[];

/// One gate slot as a lease (must-fix 2). Release is
/// idempotent: a second release (outer timeout + native
/// settle both firing, an early return after the job was
/// already handed the lease) is a no-op and can never
/// complete another waiter or decrement a neighbour's slot.
class _BjpRenderLease {
  bool _released = false;

  void release() {
    if (_released) return;
    _released = true;
    _bjpRenderReleaseSlot();
  }
}

class _BjpRenderWaiter {
  final Completer<_BjpRenderLease?> done =
      Completer<_BjpRenderLease?>();
  Timer? timer;
  // waiting -> granted | timedOut, exactly once, always in a
  // synchronous section (timer callback / release), so a
  // release can never hand a slot to a waiter whose timeout
  // already fired but whose catch had not run yet — the old
  // Future.timeout shape leaked that slot permanently and
  // every later BJP row waited out its deadline yellow.
  bool settled = false;
}

/// Null = no slot inside [waitSec]; the waiter is removed
/// synchronously by its own timer, never left queued.
Future<_BjpRenderLease?> _bjpRenderAcquire(int waitSec) {
  // Fair queue: a fresh arrival never jumps queued waiters
  // even if a slot looks free (that free slot belongs to
  // the head waiter being granted / just timed out).
  if (_bjpRenderActive < 2 && _bjpRenderWaiters.isEmpty) {
    _bjpRenderActive++;
    return Future<_BjpRenderLease?>.value(_BjpRenderLease());
  }
  if (waitSec <= 0) return Future<_BjpRenderLease?>.value(null);
  final _BjpRenderWaiter w = _BjpRenderWaiter();
  _bjpRenderWaiters.add(w);
  w.timer = Timer(Duration(seconds: waitSec), () {
    if (w.settled) return;
    w.settled = true;
    _bjpRenderWaiters.remove(w);
    if (!w.done.isCompleted) w.done.complete(null);
  });
  return w.done.future;
}

void _bjpRenderReleaseSlot() {
  while (_bjpRenderWaiters.isNotEmpty) {
    final _BjpRenderWaiter w = _bjpRenderWaiters.removeAt(0);
    if (w.settled) continue; // timed out: never grant it
    w.settled = true;
    w.timer?.cancel();
    // Slot transfers: _bjpRenderActive unchanged, still
    // exactly the number of leases outstanding.
    if (!w.done.isCompleted) w.done.complete(_BjpRenderLease());
    return;
  }
  if (_bjpRenderActive > 0) _bjpRenderActive--;
}

Future<void> _resolveEmbedServer(AdultServer server) async {
  if (server.streamUrl.isNotEmpty || server.embedUrl.isEmpty) return;
  final String embed = server.embedUrl;
  // Must-fix 8: BJP rows share one 24 s total deadline (inside
  // raceResolve's 25 s probe slot). Other sites: no clock.
  final Stopwatch? bjpClock = server.site == 'bestjavporn'
      ? (Stopwatch()..start())
      : null;
  int bjpLeftSec() => bjpClock == null
      ? 1 << 30
      : 24 - bjpClock.elapsed.inSeconds;
  if (_isJunkStreamUrl(embed)) return; // ad/preview embed: no stream
  if (isDirectStreamUrl(embed)) {
    server.streamUrl = embed;
    return;
  }
  // xMovies SR3/SR4/SR5 first (real streamtape token, plain
  // Dart embed fetch); every other site skips this untouched.
  if (server.site == 'xmovies' && await _xmResolveEmbed(server)) return;
  // nJAV (123av) sadie-shop embed: /stream?id= API only;
  // every other site (JavHD included) skips this untouched.
  // The embed is a JS shell, so the generic adultGet +
  // hidden-render fallback below can never yield a file —
  // it only burned the 25 s probe budget and settled the
  // row streamless ('not tried', phone PPV-5028207). API
  // retry here, then honest yellow; Refresh re-resolves.
  if (_hostOf(server.embedUrl) == 'sadie-shop.site') {
    await _njavResolveEmbed(server);
    return;
  }
  // JavMost mostplayer/dooplayer embed: x-embed API first;
  // every other site (JavHD included) skips this untouched.
  // JavMost SERVER 3 (MISM-193 live 2026-12-26): playersb.com
  // is parked/for-sale - the embed answers a lander script to
  // a for-sale page, never a player. Mark red at once instead
  // of burning the generic fetch/render budget on a yellow
  // row that can never play; auto-next reaches live servers.
  if (server.site == 'javmost' &&
      _hostOf(server.embedUrl).contains('playersb')) {
    server.status = 0;
    return;
  }
  // JavGG vidara embed: file only from POST /api/stream
  // {filecode} (same proven shape as JavGuru STREAM VI);
  // raw HTML carries no stream, generic extraction always
  // missed it. Failure falls through to generic unchanged.
  // Watch-form /v/<code> buttons (the vidara.so/v/ shape
  // proven on Sxyprn title links) never matched the old
  // /e/-only code regex, so the POST never ran for them.
  bool ggVidaraSlowFail = false;
  if (server.site == 'javgg' && _hostOf(embed).contains('vidara')) {
    final Uri? vu = Uri.tryParse(embed);
    final String vcode = vu == null
        ? ''
        : (RegExp(r'/[ve]/([A-Za-z0-9_-]+)')
                .firstMatch(vu.path)
                ?.group(1) ??
            '');
    if (vu != null && vcode.isNotEmpty) {
      final Stopwatch vClock = Stopwatch()..start();
      final (int vStatus, String vText) = await _javmostPost(
          '${vu.origin}/api/stream',
          jsonEncode(<String, String>{'filecode': vcode}),
          'application/json',
          referer: embed);
      if (vStatus == 200 && vText.isNotEmpty) {
        try {
          final dynamic vj = jsonDecode(vText);
          final String vStream =
              vj is Map ? '${vj['streaming_url'] ?? ''}'.trim() : '';
          if (vStream.startsWith('https://') &&
              isDirectStreamUrl(vStream) &&
              !_isJunkStreamUrl(vStream) &&
              !isAdStreamUrl(vStream)) {
            server.streamUrl = vStream;
            server.referer = '${vu.origin}/';
            return;
          }
        } catch (_) {
          // Malformed API answer: generic path below.
        }
      }
      // Slow POST failure (10 s deadline) + generic embed
      // fetch (12 s) + hidden render (10 s) stacked to 32 s,
      // past raceResolve's 25 s embed-resolve cap, which
      // discarded the result and held the probe slot. A slow
      // failure skips the generic fetch (raw vidara HTML
      // carries no stream anyway) and goes straight to the
      // render: 10 + 10 s fits the cap. Fast failure keeps
      // the full generic route exactly as before.
      ggVidaraSlowFail = vClock.elapsed.inSeconds > 3;
    }
  }
  // JAV GIGA javplayers embed (phone MIZD-428 Failed while
  // the website played 4:00:56 1080p, live 2026-12-26):
  // the embed page is a packed-JS FirePlayer shell with no
  // stream in raw HTML, so generic extraction + hidden
  // render never seated a file. The player itself POSTs
  // /player/index.php?data=<id>&do=getVideo {hash, r} and
  // plays jData.videoSource — a master.txt HLS playlist
  // (360/480/720/1080 variants, TS segments; the sibling
  // securedLink master.m3u8 answers 403 live, never seat
  // it). Replicate that POST for GIGA only; the player
  // forces HLS mime on the /cdn/hls/ path and probeStream
  // greens only on playlist+segment evidence. Failure or
  // a non-HLS answer falls through to generic unchanged.
  if ((server.site == 'javgiga' || server.site == 'bestjavporn') &&
      _hostOf(embed) == 'javplayers.com') {
    final Uri? gu = Uri.tryParse(embed);
    final String gid = gu == null
        ? ''
        : (RegExp(r'/video/([A-Za-z0-9_-]+)').firstMatch(gu.path)?.group(1) ??
            '');
    if (gu != null && gid.isNotEmpty) {
      final String gRef =
          server.referer.isNotEmpty ? server.referer : server.pageUrl;
      // Phone d54ba31 GIGA KATU-136 'not tried'/Stream not
      // found while VM getVideo answers hls:true in ~3 s:
      // ONE plain-Dart POST, 10 s, no redirect follow, was
      // the whole route; a phone-line hiccup fell into the
      // generic fetch+render stack, which seats no file
      // from the packed shell. Two bounded routes (7 s
      // each, redirect followed once): r=<title page>, then
      // r='' (live VM: both answer the same master.txt).
      final Stopwatch gClock = Stopwatch()..start();
      // GIGA only (phone still Failed 2026-12-26): the plain
      // Dart POST carries no CookieManager jar / WebView UA,
      // the exact stack javplayers' wall answers differently
      // (detail page already rides native-first adultGet for
      // this reason; getVideo never did). Route 1 = native
      // POST (jar + WebView UA, r=<title page>), route 2 =
      // plain Dart (r=''). 7 + 7 + 10 render fits the 25 s
      // probe slot. BestJavPorn javplayers rows get the same
      // native-first route (phone still Failed 2026-12-26).
      for (final int route in <int>[0, 1]) {
        final String rVal = route == 0 ? gRef : '';
        final String gBody = 'hash=${Uri.encodeQueryComponent(gid)}'
            '&r=${Uri.encodeQueryComponent(rVal)}';
        final String gUrl =
            '${gu.origin}/player/index.php?data=$gid&do=getVideo';
        int gStatus = 0;
        String gText = '';
        if (route == 0) {
          final Map<dynamic, dynamic>? nat = await nativeHttpText(gUrl,
                  referer: embed,
                  method: 'POST',
                  body: gBody,
                  headers: const <String, String>{
                    'Content-Type': 'application/x-www-form-urlencoded',
                    'X-Requested-With': 'XMLHttpRequest',
                  },
                  timeoutSec: 7)
              .timeout(const Duration(seconds: 8),
                  onTimeout: () => null);
          gStatus = (nat?['status'] as num?)?.toInt() ?? 0;
          gText = '${nat?['body'] ?? ''}';
        } else {
          (gStatus, gText) = await _javmostPost(gUrl, gBody,
              'application/x-www-form-urlencoded',
              referer: embed,
              headers: const <String, String>{
                'X-Requested-With': 'XMLHttpRequest',
              },
              timeoutSec: 7,
              followRedirectOnce: true);
        }
        if (gStatus != 200 || gText.isEmpty) continue;
        try {
          final dynamic gj = jsonDecode(gText);
          final String gStream =
              gj is Map ? '${gj['videoSource'] ?? ''}'.trim() : '';
          final Uri? gs = Uri.tryParse(gStream);
          final bool hlsMaster = gj is Map &&
              gj['hls'] == true &&
              gs != null &&
              gs.scheme == 'https' &&
              (gs.host == 'javplayers.com' ||
                  gs.host.endsWith('.akmicdn.com')) &&
              gs.path.contains('/cdn/hls/');
          // Non-HLS answer carrying a direct file: seat the
          // file itself (never securedLink, 403 live; never
          // the encrypted videoSources blob).
          final bool directFile = gs != null &&
              gs.scheme == 'https' &&
              gs.host.isNotEmpty &&
              !isLoopbackOrMetadataHost(gs.host) &&
              isDirectStreamUrl(gStream);
          if ((hlsMaster || directFile) &&
              !_isJunkStreamUrl(gStream) &&
              !isAdStreamUrl(gStream)) {
            server.streamUrl = gStream;
            server.referer = '${gu.origin}/';
            return;
          }
        } catch (_) {
          // Malformed API answer: next route / generic below.
        }
      }
      // Both routes failed slowly: skip the generic fetch (packed
      // shell, no file) so render fits the 25 s embed cap.
      ggVidaraSlowFail = gClock.elapsed.inSeconds > 3;
    }
  }
  if (server.site == 'javmost' && await _javmostResolveEmbed(server)) {
    return;
  }
  // SupJav lk1 route first; every other site (JavHD
  // included) skips this untouched.
  if ((server.site == 'supjav' ||
          _hostOf(server.embedUrl).endsWith('supremejav.com')) &&
      server.embedUrl.contains('supjav.php')) {
    await _supjavResolveEmbed(server);
    return;
  }
  // JavGuru searcho click-token first; every other site
  // (JavHD included) skips this untouched.
  if ((server.site == 'javguru' ||
          _hostOf(server.embedUrl) == 'jav.guru') &&
      server.embedUrl.contains('/searcho/') &&
      await _javguruResolveEmbed(server)) {
    return;
  }
  final String ref =
      server.referer.isNotEmpty ? server.referer : server.pageUrl;
  final Set<String> seen = <String>{embed};
  // Definitive embed death (Streamtape /e/ 404 live 2026-12-25,
  // xMovies Part1): the hidden render below then burned 10 s of
  // native WebView + line on a page already proven gone, while
  // the playable Mixdrop row waited behind it. 404/410 skips it.
  bool embedDead = false;
  Future<String?> fromPage(String pageUrl, String pageRef, int depth,
      {int capSec = 0}) async {
    // Known embed hosts get 12 s: mxdrop.st took 7.2-7.6 s live
    // (2026-12-25) and the flat 7 s cap killed the fetch just
    // before the packed MDCore file arrived. capSec (BJP hop
    // fetches only) bounds the fetch inside the row deadline.
    final int pageFetchSec = isLandingEmbedUrl(pageUrl) ? 12 : 7;
    final AdultFetchResult r = await adultGet(pageUrl,
        timeoutSec:
            capSec > 0 ? min(pageFetchSec, capSec) : pageFetchSec,
        referer: pageRef);
    if (depth == 0 && (r.status == 404 || r.status == 410)) {
      embedDead = true;
    }
    if (!r.ok) return null;
    // Redirect landed on the file itself (never an ad/preview file).
    if (isDirectStreamUrl(r.url) && !_isJunkStreamUrl(r.url)) return r.url;
    if (_isJunkStreamUrl(r.url)) return null;
    // xMovies Streamtape: generic extraction seats the static
    // decoy token; only the JS-built real token may seat, in
    // the fallback too (never the decoy, Ruposh 2026-12-25).
    String? direct = server.site == 'xmovies' &&
            _hostOf(pageUrl).contains('streamtape')
        ? _xmStreamtapeReal(r.body)
        : extractDirectStream(r.body, r.url);
    // Doodstream family (xMovies dood rows): pass_md5 second call.
    direct ??= await resolveDoodPassMd5(r.body, r.url);
    if (direct != null &&
        !isLandingEmbedUrl(direct) &&
        !_isJunkStreamUrl(direct)) {
      return direct;
    }
    if (depth >= 1) return null;
    // One nested iframe hop (embed-in-embed players).
    for (final RegExpMatch m in RegExp(
            r'''<iframe[^>]+(?:src|data-src|data-lazy-src)\s*=\s*["']([^"'\s<>]+)["']''',
            caseSensitive: false)
        .allMatches(r.body.replaceAll(r'\/', '/'))) {
      String hop = (m.group(1) ?? '').trim();
      if (hop.startsWith('//')) hop = 'https:$hop';
      if (hop.startsWith('/')) hop = _abs(r.url, hop);
      if (!hop.startsWith('http') || !seen.add(hop)) continue;
      if (isAdStreamUrl(hop) ||
          RegExp(r'google|doubleclick|exoclick|popads|captcha|disqus',
                  caseSensitive: false)
              .hasMatch(hop)) {
        continue;
      }
      final String? got = await fromPage(hop, r.url, depth + 1);
      if (got != null) return got;
    }
    return null;
  }

  // BestJavPorn videplay embed only (phone JUR-905 Failed,
  // website played): api.videplay.us raw HTML is a JS
  // shell with no file and no iframe src (live JUR-905/
  // MIZD-428 pages 2026-12-26; the player iframe is built
  // by script behind a consent cover). The generic fetch
  // burned up to 12 s of the 25 s probe slot proving that,
  // leaving the render 10 s to build the player — not
  // enough on the phone VPN line. Skip the fetch for this
  // shell and give the render the slot instead.
  final bool bjpVideplay = server.site == 'bestjavporn' &&
      _hostOf(embed).contains('videplay');
  String? direct = (ggVidaraSlowFail || bjpVideplay)
      ? null
      : await fromPage(embed, ref, 0);
  // JS-built embed players (xMovies dood/mixdrop/streamtape played
  // in the browser, raw HTML carried no file): rendered page via
  // the hidden browser (old hiddenPageText), then extract again.
  // JavGuru searcho is a JS player shell on the site's own host:
  // isLandingEmbedUrl does not know it, so without this the row
  // stayed yellow forever and the queue seated its HTML.
  if (direct == null &&
      !embedDead &&
      (isLandingEmbedUrl(embed) || embed.contains('/searcho/'))) {
    // BJP videplay (live HOMA-147 embed 2026-12-26): raw
    // HTML already contains #sp-player (empty, display:none)
    // and every server name, so waitFor 'sp-player' matched
    // the shell instantly and no player ever built. The real
    // iframe is built only after consent + jfun_show_<SP|VH|
    // SW|DO>() (packed AES script; cannot replicate). Drive
    // the page like a website click: grant consent, call the
    // row's own server function, and stamp a bjpReady marker
    // with the built iframe src — that marker exists only
    // after the player builds, so waitFor cannot false-fire.
    final String bjpLab =
        RegExp(r'^(SP|VH|SW|DO1|DO2|DO)$')
                .firstMatch(server.name.trim().toUpperCase())
                ?.group(1) ??
            'SP';
    final String bjpFn = bjpLab.startsWith('DO') ? 'DO' : bjpLab;
    // Must-fix 8 gated BJP render: at most 2 BJP hidden renders
    // at once (one native slot always free for SupJav/MissAV/
    // JavGG), native cap + outer Dart timeout both inside the
    // row's 24 s deadline minus the hop reserve. The old stack
    // was 18 s videplay + 3 x (12 s fetch + 12 s hop render)
    // sequential, with bridge.dart adding +40 s Dart margin on
    // initJs calls — far past the 25 s probe slot.
    Future<String?> bjpGatedRender(String url, String waitFor,
        int maxSec, int reserveSec, int minSec,
        {String initJs = ''}) async {
      final int waitSec = bjpLeftSec() - reserveSec - minSec;
      final _BjpRenderLease? lease =
          await _bjpRenderAcquire(waitSec > 0 ? waitSec : 0);
      if (lease == null) return null;
      final int outerSec = bjpLeftSec() - reserveSec;
      final int sec = min(maxSec, outerSec);
      if (sec < 3 || outerSec < 3) {
        lease.release(); // no native job submitted yet
        return null;
      }
      // Must-fix 2: the Dart outer timeout only stops THIS
      // row waiting; the native job may still be queued in
      // the 3-slot hidden queue and will hold a native slot
      // when it runs. Releasing the gate on that timeout let
      // BJP submit unbounded native jobs (every row timed
      // out, released, next row submitted) and starve
      // SupJav/MissAV/JavGG neighbours. The lease is now
      // released only when the native future itself settles
      // (bridge.dart bounds that at timeoutSec + margin, so
      // the gate always recovers — no permanent yellow),
      // keeping at most 2 BJP native jobs outstanding and
      // one native slot for neighbours at all times. The
      // late result is discarded, never seated.
      final Future<String?> job = nativeHiddenPage(url,
          waitFor: waitFor, timeoutSec: sec, initJs: initJs);
      job.then((_) => lease.release(),
          onError: (_) => lease.release());
      return job.timeout(Duration(seconds: outerSec),
          onTimeout: () => null);
    }

    final String bjpInitJs = bjpVideplay
        ? "(function(){try{"
            "var t=document.getElementById('mvspan_2_top');"
            "if(t)t.classList.remove('awaiting-consent');"
            "document.querySelectorAll('.player-cover,.player-overlay')"
            ".forEach(function(e){e.style.display='none'});"
            "var f=document.querySelector('#mvspan_2 iframe');"
            "if(!f||!f.src||f.src.indexOf('http')!==0){"
            "var all=document.querySelectorAll('iframe');"
            "for(var i=0;i<all.length;i++){var u=all[i].src||'';"
            "if(/7tv030|mmsi|mmvh|playmogo|videplay|play\\.php/"
            ".test(u)){f=all[i];break;}}}"
            "if(f&&f.src&&f.src.indexOf('http')===0){"
            "if(!document.getElementById('bjpReady')){"
            "var d=document.createElement('div');d.id='bjpReady';"
            "d.textContent='bjpReady:'+f.src;"
            "document.body.appendChild(d);}}"
            "else if(!window.__bjpClicked&&"
            "typeof jfun_show_$bjpFn==='function'){"
            "window.__bjpClicked=1;jfun_show_$bjpFn();}"
            "}catch(e){}})()"
        : '';
    final String? rendered = server.site == 'bestjavporn'
        ? await bjpGatedRender(
            embed,
            bjpVideplay ? 'bjpReady:' : 'video',
            bjpVideplay ? 14 : 10,
            bjpVideplay ? 8 : 4,
            6,
            initJs: bjpInitJs)
        : await nativeHiddenPage(embed,
        // GIGA javplayers shell contains 'video' text before
        // the player builds; wait for the playlist itself.
        // Non-BJP only here (BJP went through bjpGatedRender
        // above with the same waitFor/initJs): GIGA/JavMost/
        // western timing unchanged, 10 s, no initJs.
        waitFor: (server.site == 'javgiga' &&
                _hostOf(embed) == 'javplayers.com')
            ? 'master.txt'
            : 'video',
        timeoutSec: 10);
    if (rendered != null && rendered.isNotEmpty) {
      direct = server.site == 'xmovies' &&
              _hostOf(embed).contains('streamtape')
          ? _xmStreamtapeReal(rendered)
          : extractDirectStream(rendered, embed);
      direct ??= await resolveDoodPassMd5(rendered, embed);
      if (direct != null &&
          (isLandingEmbedUrl(direct) || _isJunkStreamUrl(direct))) {
        direct = null;
      }
      // GIGA only: rendered javplayers DOM carries the HLS
      // playlist as <video src=".../cdn/hls/.../master.txt">
      // (or a JS string); extractDirectStream knows .txt only
      // via hls3:/file: keys, so the render rescue seated
      // nothing when both getVideo routes failed on the phone
      // line. Narrow: https .txt with hls/playlist in path,
      // junk/ad filtered, green still probe-only.
      if (direct == null && server.site == 'javgiga') {
        for (final RegExpMatch m in RegExp(
                r'''https://[^"'\s<>]+\.txt(?:\?[^"'\s<>]*)?''',
                caseSensitive: false)
            .allMatches(rendered.replaceAll(r'\/', '/'))) {
          final String u = m.group(0) ?? '';
          if (isDirectStreamUrl(u) &&
              !_isJunkStreamUrl(u) &&
              !isAdStreamUrl(u)) {
            direct = u;
            break;
          }
        }
      }
      // GIGA/BestJavPorn/JavMost only (phone d54ba31): the
      // JS-built player iframe exists ONLY in the rendered
      // DOM — BJP api.videplay.us builds #sp-player ->
      // videplay.us/ps|e|t/<id> (live MIZD-428 page shape),
      // javplayers/mostplayer shells likewise. The render
      // branch extracted from the shell DOM and stopped, so
      // no file ever seated. Hop ONE rendered iframe (known
      // host, sp-player first) through fromPage, which
      // extracts the file / dood pass_md5 there.
      if (direct == null &&
          (server.site == 'javgiga' ||
              server.site == 'bestjavporn' ||
              server.site == 'javmost')) {
        final List<String> hops = <String>[];
        for (final RegExpMatch m in RegExp(
                r'''<iframe[^>]+(?:src|data-src|data-lazy-src)=["']([^"'\s<>]+)["']''',
                caseSensitive: false)
            .allMatches(rendered.replaceAll(r'\/', '/'))) {
          String hop = (m.group(1) ?? '').trim();
          if (hop.startsWith('//')) hop = 'https:$hop';
          if (hop.startsWith('/')) hop = _abs(embed, hop);
          if (!hop.startsWith('http') || !seen.add(hop)) continue;
          if (isAdStreamUrl(hop) ||
              RegExp(r'google|doubleclick|exoclick|popads|captcha|disqus',
                      caseSensitive: false)
                  .hasMatch(hop)) {
            continue;
          }
          if (_serverHostRe.hasMatch(_hostOf(hop)) ||
              _hostOf(hop).contains('videplay') ||
              _hostOf(hop).contains('javplayers') ||
              // BJP videplay built iframe hosts (live
              // HOMA-147): SP=7tv030 play.php, SW=mmsi02
              // (streamhide), VH=mmvh02 (vidhide), DO=
              // playmogo. None were known-host, so the built
              // player hop was filtered out whole.
              (server.site == 'bestjavporn' &&
                  (_hostOf(hop).contains('7tv030') ||
                      _hostOf(hop).contains('mmsi') ||
                      _hostOf(hop).contains('mmvh') ||
                      hop.contains('/assets/js/play/play.php')))) {
            hops.add(hop);
          }
        }
        // Marker hop first: initJs stamped the exact built
        // iframe src; trust it over DOM order.
        final String? marker = RegExp(r'bjpReady:(https?://[^\s<>"]+)')
            .firstMatch(rendered)
            ?.group(1);
        if (marker != null && seen.add(marker)) hops.insert(0, marker);
        // The videplay player hop first: DOM order can put
        // a consent/ad iframe ahead of it and take(2) then
        // never reached the real player.
        hops.sort((String a, String b) {
          int pri(String u) => u == marker
              ? -1
              : _hostOf(u).contains('videplay')
                  ? 0
                  : _hostOf(u).contains('javplayers')
                      ? 1
                      : 2;
          return pri(a).compareTo(pri(b));
        });
        if (server.site == 'bestjavporn') {
          // Must-fix 8 (JQJ-013): was 3 hops x (fetch up to
          // 12 s + hop render 12 s) sequential per row, times
          // SP/VH/SW/DO rows in parallel = every hidden slot
          // held past the probe slot. Now: plain hop fetches
          // in PARALLEL (no hidden slot), capped 4 s, priority
          // order kept for the pick; then ONE hop render only
          // (marker/best player hop — the other servers are
          // their own rows resolving beside this one), gated
          // to 2 BJP renders total, 8 s cap, all inside the
          // row's 24 s deadline.
          final List<String> bjpHops = hops.take(3).toList();
          if (bjpHops.isNotEmpty && bjpLeftSec() >= 10) {
            // Bounded wait: a dood pass_md5 second call inside
            // fromPage can outlive the 4 s fetch cap; the hop
            // render reserve (6 s) is not spent waiting on it.
            final List<String?> fetched =
                await Future.wait(<Future<String?>>[
              for (final String hop in bjpHops)
                fromPage(hop, embed, 1, capSec: 4),
            ]).timeout(
                    Duration(
                        seconds: max(1, bjpLeftSec() - 6)),
                    onTimeout: () =>
                        List<String?>.filled(bjpHops.length, null));
            for (final String? f in fetched) {
              if (f != null) {
                direct = f;
                break;
              }
            }
          }
          if (direct == null && bjpHops.isNotEmpty) {
            String target = bjpHops.first;
            for (final String hop in bjpHops) {
              if (_hostOf(hop).contains('videplay') ||
                  _hostOf(hop).contains('7tv030') ||
                  _hostOf(hop).contains('mmsi') ||
                  _hostOf(hop).contains('mmvh') ||
                  _hostOf(hop).contains('playmogo') ||
                  _hostOf(hop).contains('streamhide') ||
                  _hostOf(hop).contains('vidhide') ||
                  hop.contains('/assets/js/play/play.php')) {
                target = hop;
                break;
              }
            }
            final String? hopHtml = await bjpGatedRender(
                target, '.m3u8', 8, 1, 4);
            if (hopHtml != null && hopHtml.isNotEmpty) {
              direct = extractDirectStream(hopHtml, target);
              direct ??= await resolveDoodPassMd5(hopHtml, target);
              if (direct != null &&
                  (isLandingEmbedUrl(direct) ||
                      _isJunkStreamUrl(direct))) {
                direct = null;
              }
            }
          }
        } else {
          // GIGA/JavMost: sequential 2-hop fetch exactly as
          // before; no BJP render ever ran for them here.
          for (final String hop in hops.take(2)) {
            direct = await fromPage(hop, embed, 1);
            if (direct != null) break;
          }
        }
      }
    }
  }
  if (direct == null) {
    // xMovies' three servers were all really tried by here
    // (plain fetch + hidden render): a row that still has no
    // file is tried-and-failed, not 'not tried' yellow forever
    // (phone report 2026-12-25: MIXDROP/DOOD 'not tried', queue
    // held one dead row). Red keeps it out of the play queue
    // and the report honest; Refresh re-resolves fresh.
    if (server.site == 'xmovies') server.status = 0;
    return;
  }
  server.streamUrl = direct;
  if (!_hostOf(embed).contains('javhdz')) {
    final String origin = Uri.tryParse(embed)?.origin ?? '';
    if (origin.isNotEmpty) server.referer = '$origin/';
  }
}

/// BestJavPorn/mirror ad proof by duration: the fake-player
/// preroll is a seconds-long clip (phone SNIS-281: 0:09,
/// 240P) while a catalogue JAV title is a full video.
/// Proven short only: HLS VOD total < 120 s, MP4 mvhd
/// duration < 120 s, or a whole MP4 file under 8 MB.
/// Unknown (timeout, moov at end with no size, master
/// playlist) is NOT proof and never blocks a real stream.
Future<bool> _bjpProvenShortAd(AdultServer server) async {
  final HttpClient client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 6);
  try {
    final HttpClientRequest req =
        await client.getUrl(Uri.parse(server.streamUrl));
    req.headers.set(HttpHeaders.userAgentHeader, _ua);
    final String ref =
        server.referer.isNotEmpty ? server.referer : server.pageUrl;
    if (ref.isNotEmpty) req.headers.set(HttpHeaders.refererHeader, ref);
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-262143');
    final HttpClientResponse resp =
        await req.close().timeout(const Duration(seconds: 8));
    if (resp.statusCode != 200 && resp.statusCode != 206) {
      try {
        await resp.drain<void>().timeout(const Duration(seconds: 3));
      } catch (_) {}
      return false;
    }
    // Whole-file size from Content-Range (206) or length (200).
    int total = resp.contentLength;
    final String range =
        resp.headers.value(HttpHeaders.contentRangeHeader) ?? '';
    final RegExpMatch? rm = RegExp(r'/(\d+)\s*$').firstMatch(range);
    if (rm != null) total = int.tryParse(rm.group(1) ?? '') ?? total;
    // Bounded: size cap kept, plus a 6 s overall deadline (a
    // stall = unknown = false, same as every other failure).
    final Uint8List bytes = await _readBodyBounded(resp,
        limit: 262144, overall: const Duration(seconds: 6));
    final String text = String.fromCharCodes(bytes.take(65536));
    if (text.contains('#EXTM3U')) {
      if (!text.contains('#EXT-X-ENDLIST')) return false;
      double vod = 0;
      for (final RegExpMatch m
          in RegExp(r'#EXTINF:([0-9.]+)').allMatches(text)) {
        vod += double.tryParse(m.group(1) ?? '') ?? 0;
      }
      return vod > 0 && vod < 120;
    }
    // MP4 mvhd: version 0 timescale/duration at +12/+16,
    // version 1 at +20/+24 (64-bit duration).
    for (int i = 0; i + 36 < bytes.length; i++) {
      if (bytes[i] == 0x6d && bytes[i + 1] == 0x76 &&
          bytes[i + 2] == 0x68 && bytes[i + 3] == 0x64) {
        int u32(int o) =>
            (bytes[o] << 24) | (bytes[o + 1] << 16) |
            (bytes[o + 2] << 8) | bytes[o + 3];
        final int version = bytes[i + 4];
        final int timescale = u32(i + (version == 1 ? 24 : 16));
        final int duration = version == 1
            ? (u32(i + 28) << 32) | u32(i + 32)
            : u32(i + 20);
        if (timescale > 0 && duration > 0) {
          return duration / timescale < 120;
        }
        break;
      }
    }
    return total > 0 && total < 8 * 1024 * 1024 &&
        server.streamUrl.toLowerCase().contains('.mp4');
  } catch (e) {
    return false;
  } finally {
    client.close(force: true);
  }
}

/// Probe a stream URL. Green (2) ONLY on real media evidence
/// (show_fetch probeStreamUrl: HLS playlist + its first segment,
/// ftyp, TS sync, non-HTML video type). 404/410 = red (0).
/// Anything else (timeout, embed-only, cookie-gated, unknown
/// type) = yellow (1), never green.
Future<int> probeStream(AdultServer server,
    {bool allowPreview = false}) async {
  if (server.streamUrl.isEmpty) {
    // A row already proven dead (xMovies embed tried + failed)
    // stays red; the old unconditional yellow resurrected it.
    if (server.status != 0) server.status = 1;
    return server.status;
  }
  // A preview/sample/ad file is real media and probes green, but it
  // is not the full video: red (never green, never queued), not the
  // old yellow demote that still let Play Now auto-next onto it.
  // Shorts pass allowPreview (the short IS the clip); hard ads and
  // the old junk list still go red there too.
  if (_isJunkStreamUrl(server.streamUrl) &&
      !(allowPreview &&
          !isHardAdStreamUrl(server.streamUrl) &&
          !_junkStreamUrlRe.hasMatch(server.streamUrl))) {
    server.status = 0;
    return 0;
  }
  // BestJavPorn/mirrors: a named embed can still resolve to
  // the fake-player preroll file; proven-short = ad, red,
  // never green/Best match, queue auto-nexts to a real
  // source. Other sites keep their probe exactly.
  if (server.site == 'bestjavporn' && !allowPreview) {
    if (await _bjpProvenShortAd(server)) {
      server.status = 0;
      return 0;
    }
  }
  // Streamtape get_video answers a dead file with HTTP 200 and a
  // JSON error body ({"status":500,...}, live 2026-12-24 x3): the
  // generic probe painted that yellow and Play Now queued it ahead
  // of a proven Mixdrop row. That body is evidence against: red.
  // xMovies SR3: the real-token get_video redirects to a
  // tapecontent CDN that answers the cookieless native probe
  // 403 JSON (IP/cookie-bound) while the player, fetching with
  // the embed Referer on the same line, is the real test. That
  // body must not paint the row red and drop it from the queue
  // (phone report 2026-12-25: only Streamtape tried, Mixdrop/
  // Dood 'not tried'); the generic probe below leaves it honest
  // yellow and auto-next still reaches SR4/SR5 on a real error.
  if (server.site != 'xmovies' &&
      _hostOf(server.streamUrl).contains('streamtape') &&
      server.streamUrl.contains('/get_video')) {
    try {
      final Map<dynamic, dynamic>? native = await nativeHttpText(
          server.streamUrl,
          referer:
              server.referer.isNotEmpty ? server.referer : server.pageUrl,
          headers: const <String, String>{'Range': 'bytes=0-65535'},
          timeoutSec: 6);
      final String body = '${native?['body'] ?? ''}'.trimLeft();
      if (body.startsWith('{') && body.contains('"status"')) {
        server.status = 0;
        return 0;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('streamtape probe failed: $e');
    }
  }
  // Unresolved KVS get_file row (FullPorn/HQPorner resolve timed
  // out / IP-bound CDN 403): the Dart probe is cookieless and
  // get_file answers it 403, so a playable row could only ever
  // paint yellow. Probe through the native jar instead, exactly
  // as the player will fetch it: 200/206 + ftyp body = green
  // proven, 404/410 = red, anything else stays yellow.
  if (server.streamUrl.contains('/get_file/')) {
    try {
      final Map<dynamic, dynamic>? native = await nativeHttpText(
              server.streamUrl,
              referer: server.referer.isNotEmpty
                  ? server.referer
                  : server.pageUrl,
              headers: const <String, String>{'Range': 'bytes=0-1023'},
              timeoutSec: 8)
          .timeout(const Duration(seconds: 9), onTimeout: () => null);
      final int status = (native?['status'] as num?)?.toInt() ?? 0;
      final String body = '${native?['body'] ?? ''}';
      final String fin = '${native?['url'] ?? ''}';
      if ((status == 200 || status == 206) &&
          body.length >= 8 &&
          body.substring(4, 8) == 'ftyp' &&
          !fin.contains('/get_file/')) {
        // Seat the proven CDN file the probe just signed, so the
        // queue plays the probed URL, not a second redirect.
        if (fin.startsWith('http') && !_isJunkStreamUrl(fin)) {
          server.streamUrl = fin;
        }
        server.status = 2;
        return 2;
      }
      if (status == 404 || status == 410) {
        server.status = 0;
        return 0;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('kvs get_file probe failed: $e');
    }
    server.status = 1;
    return 1;
  }
  // Noodlemagazine CDN (Part8/29): the Dart probe is cookieless
  // and cdn.pvvstream.pro answers it a slow 403 (~4 s a rung,
  // live VM 2026-12-25, with/without Referer/Origin/Range),
  // while the native player (WebView cookie jar + rs token)
  // plays the same file on the phone. Every rung painted
  // yellow except whichever small rung slipped through green,
  // and status-first ordering then headed the queue with
  // 240p 'Best match' under a green higher rung. Probe through
  // the native jar exactly as the player fetches (KVS get_file
  // precedent above), 1 KB Range so 4 parallel rung probes stop
  // competing with the player's first frame: 200/206 + ftyp =
  // green proven, 404/410 = red, anything else honest yellow
  // (no second cookieless Dart probe burning another ~4 s).
  if (server.site == 'noodlemagazine' ||
      _hostOf(server.streamUrl).contains('pvvstream')) {
    try {
      final Map<dynamic, dynamic>? native = await nativeHttpText(
              server.streamUrl,
              referer: server.referer.isNotEmpty
                  ? server.referer
                  : server.pageUrl,
              headers: const <String, String>{'Range': 'bytes=0-1023'},
              timeoutSec: 8)
          .timeout(const Duration(seconds: 9), onTimeout: () => null);
      final int status = (native?['status'] as num?)?.toInt() ?? 0;
      final String body = '${native?['body'] ?? ''}';
      if ((status == 200 || status == 206) &&
          body.length >= 8 &&
          body.substring(4, 8) == 'ftyp') {
        server.status = 2;
        return 2;
      }
      if (status == 404 || status == 410) {
        server.status = 0;
        return 0;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('noodle native probe failed: $e');
    }
    server.status = 1;
    return 1;
  }
  // PissVids CDN (Part9/74-76): cdn77-video.gtflixtv.com
  // answers 206 + ftyp with or without Referer (live VM
  // 2026-12-25, all 12 rungs of GIO911/Veronica Leal/Alicia
  // Trece), but first byte took 3.5-4.6 s there. The Dart
  // probe's 64 KB Range against its 8 s close timeout paints
  // the 1080p rung yellow on a slower phone line while a
  // lower rung greens, and status-first ordering then heads
  // the queue below highest quality. Probe through the
  // native jar exactly as the player fetches (Noodle/KVS
  // precedent above), 1 KB Range: 200/206 + ftyp = green
  // proven, 404/410 = red, anything else honest yellow (no
  // second Dart probe burning the click-to-play budget).
  if (server.site == 'pissvids') {
    try {
      final Map<dynamic, dynamic>? native = await nativeHttpText(
              server.streamUrl,
              referer: server.referer.isNotEmpty
                  ? server.referer
                  : server.pageUrl,
              headers: const <String, String>{'Range': 'bytes=0-1023'},
              timeoutSec: 8)
          .timeout(const Duration(seconds: 9), onTimeout: () => null);
      final int status = (native?['status'] as num?)?.toInt() ?? 0;
      final String body = '${native?['body'] ?? ''}';
      if ((status == 200 || status == 206) &&
          body.length >= 8 &&
          body.substring(4, 8) == 'ftyp') {
        server.status = 2;
        return 2;
      }
      if (status == 404 || status == 410) {
        server.status = 0;
        return 0;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('pissvids native probe failed: $e');
    }
    server.status = 1;
    return 1;
  }
  // Sxyprn .vid (live 2026-12-25, failing post + 5 samples):
  // sxyprn.com/cdn8/.../*.vid 302s to *.trafficdeposit.com/
  // vidi/.../*.vid answering 206 video/mp4 ftyp. The plain
  // Dart probe is cookieless against a Cloudflare-fronted
  // host that 403s ~half of plain post fetches, so a playable
  // .vid could paint yellow/red while related-thumbnail rows
  // headed the queue. Probe through the native jar exactly
  // as the player fetches (Noodle/PissVids precedent), 1 KB
  // Range: 200/206 + ftyp = green proven, 404/410 = red,
  // anything else honest yellow (no second cookieless probe).
  if (server.site == 'sxyprn' && server.streamUrl.contains('.vid')) {
    try {
      final Map<dynamic, dynamic>? native = await nativeHttpText(
              server.streamUrl,
              referer: server.referer.isNotEmpty
                  ? server.referer
                  : server.pageUrl,
              headers: const <String, String>{'Range': 'bytes=0-1023'},
              timeoutSec: 8)
          .timeout(const Duration(seconds: 9), onTimeout: () => null);
      final int status = (native?['status'] as num?)?.toInt() ?? 0;
      final String body = '${native?['body'] ?? ''}';
      if ((status == 200 || status == 206) &&
          body.length >= 8 &&
          body.substring(4, 8) == 'ftyp') {
        server.status = 2;
        return 2;
      }
      if (status == 404 || status == 410) {
        server.status = 0;
        return 0;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('sxyprn native probe failed: $e');
    }
    server.status = 1;
    return 1;
  }
  server.status = await probeStreamUrl(server.streamUrl,
      referer: server.referer.isNotEmpty ? server.referer : server.pageUrl,
      allowPreview: allowPreview);
  // GIGA master.txt only (phone PETS-046 red while website
  // plays): generic probe follows the FIRST variant's first
  // segment; that rung can 404 while other rungs play, and
  // red drops the row from the queue whole. Native-check
  // the playlist itself: alive #EXTM3U = honest yellow
  // (player picks a live rung; never fake green), dead
  // playlist stays red.
  if (server.status == 0 &&
      server.site == 'javgiga' &&
      server.streamUrl.contains('/cdn/hls/') &&
      server.streamUrl.contains('master.txt')) {
    try {
      final Map<dynamic, dynamic>? nat = await nativeHttpText(
              server.streamUrl,
              referer: server.referer.isNotEmpty
                  ? server.referer
                  : server.pageUrl,
              timeoutSec: 6)
          .timeout(const Duration(seconds: 7), onTimeout: () => null);
      final int st = (nat?['status'] as num?)?.toInt() ?? 0;
      if ((st == 200 || st == 206) &&
          '${nat?['body'] ?? ''}'.contains('#EXTM3U')) {
        server.status = 1;
      }
    } catch (_) {}
  }
  if (server.status == 2 && _isJunkStreamUrl(server.streamUrl)) {
    server.status = allowPreview ? 1 : 0;
  }
  return server.status;
}

/// Parallel race: resolve+probe up to 24 sources at once, first
/// stream-proven (green) server wins. onServer reports every server as
/// it is found/probed so dots can paint spinner -> green/yellow/red.
/// Returns servers best-first (green, then yellow; red last).
Future<List<AdultServer>> raceResolve(List<JavSource> sources,
    {void Function(AdultServer)? onServer}) async {
  final List<AdultServer> all = <AdultServer>[];
  final Set<String> seenSource = <String>{};
  final List<JavSource> unique = sources
      .where((JavSource s) => s.url.startsWith('http') && seenSource.add(s.url))
      .toList();
  // Site-first within the 24 cap: catalogue rows can carry many
  // same-site sources, and plain take(24) pushed live-merged sites
  // (SupJav/MissAV, absent from the catalogue) out of Source while
  // Where still listed them. Every site gets its first source in,
  // then the rest fill the cap.
  final Set<String> seenSite = <String>{};
  final List<JavSource> jobs = <JavSource>[
    for (final JavSource s in unique)
      if (seenSite.add(s.site)) s,
    for (final JavSource s in unique) s,
  ].where((JavSource s) => seenSource.remove(s.url)).take(24).toList();
  final Set<String> seenPlay = <String>{};
  // Same file re-signed (token query) or via get_file->CDN twin
  // is one row: key on host+path, identity query params only.
  String playKey(String url) {
    final Uri? uri = Uri.tryParse(url.trim());
    if (uri == null || uri.host.isEmpty) return url.trim().toLowerCase();
    String host = uri.host.toLowerCase();
    if (host.startsWith('www.')) host = host.substring(4);
    String path = uri.path.toLowerCase().replaceAll(RegExp(r'/+'), '/');
    while (path.length > 1 && path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    // JavGuru searcho: server identity IS the query (?xd=/?td=/
    // ?ed=... per STREAM button, live SKMJ-82/MBRAA-364 six
    // servers). Dropping it keyed all six as jav.guru/searcho/
    // and dedupe kept only STREAM SB (phone bf179cf).
    final bool guruSearcho =
        host == 'jav.guru' && path.startsWith('/searcho');
    // SupJav lk1: server identity IS the ?c= hex (one per
    // btn-server, EVS/VAS/ST/VOE/FST/TV). Dropping it keyed
    // every SupJav server as lk1.supremejav.com/supjav.php
    // and dedupe kept only the first — when that one hoster
    // failed, SupJav had no other server to play (phone
    // 2026-12-25, played before). Same shape as searcho.
    final bool supjavLk =
        host.endsWith('supremejav.com') && path.endsWith('supjav.php');
    final List<String> keep = <String>[
      for (final MapEntry<String, String> e in uri.queryParameters.entries)
        if (guruSearcho ||
            supjavLk ||
            const <String>{
              'v', 'id', 'video', 'file', 'url', 'src', 'c',
              'link', 'embed', 'stream', 'server', 'ep',
              'episode', 'part', 'key', 'code', 'viewkey',
              'video_id', 'vid', 'post_id', 'p',
            }.contains(e.key.toLowerCase()) ||
            ((path.endsWith('.php') ||
                    path.endsWith('.aspx') ||
                    path.contains('/embed') ||
                    path.contains('/player') ||
                    path.contains('/watch')) &&
                !const <String>{
                  'utm_source', 'utm_medium', 'utm_campaign',
                  'token', 'expires', 'signature', 'sig',
                  'auth', 'session', 't',
                }.contains(e.key.toLowerCase())))
          '${e.key}=${e.value}',
    ]..sort();
    return '$host$path${keep.isEmpty ? '' : '?${keep.join('&')}'}';
  }
  // True parallel race (superfast rule): all 24 sources resolve at
  // once and each server probes the moment its page lands — the old
  // 6-at-a-time batches made a green server in batch 4 wait behind
  // three dead batches. Probes share a semaphore so 24 sources x
  // 24 servers cannot storm sockets; rows capped at 64, same
  // stream/embed URL from several sites shown once. 24-wide probes
  // froze the playing video (bandwidth + CPU on 50 Mbps): 8 wide
  // normally, 3 while the mini player is buffering/playing — the
  // playing stream always wins, dots still paint green/yellow/red.
  int probeSlots = miniPlaybackActive ? 3 : 8;
  final List<Completer<void>> probeWaiters = <Completer<void>>[];
  Future<void> probeGated(AdultServer s) async {
    if (probeSlots <= 0) {
      final Completer<void> c = Completer<void>();
      probeWaiters.add(c);
      await c.future;
    } else {
      probeSlots--;
    }
    try {
      // Embed-only row: resolve to the actual file first, then
      // probe that file — green must mean the stream plays, and
      // the play queue must never carry landing HTML.
      // Bounded: embed fetch (7) + nested hop (7) + hidden
      // render (10) + probe stacked unbounded and held a probe
      // slot (and the whole race) hostage. Timeout = yellow,
      // never green, slot released for the next server.
      final Future<void> resolving = _resolveEmbedServer(s);
      await resolving
          .timeout(const Duration(seconds: 25), onTimeout: () => <void>[]);
      // GIGA/BestJavPorn/JavMost/JavGG: a resolve finishing
      // AFTER the 25 s slot timeout seated its stream
      // silently — no onServer emit, so the mini queue never
      // received it and the row read 'not tried' (phone
      // d54ba31; JavGG Part/host embeds stack fetch 12 s +
      // render 10 s + queue, PPV-5028158 Failed beside a
      // working website). Emit on late completion (yellow
      // until probe proves green; probe then re-emits the
      // honest dot).
      if (s.streamUrl.isEmpty &&
          (s.site == 'javgiga' ||
              s.site == 'bestjavporn' ||
              s.site == 'javmost' ||
              s.site == 'javgg')) {
        unawaited(resolving.then((_) async {
          if (s.streamUrl.isEmpty || onServer == null) return;
          if (s.status < 0) s.status = 1;
          onServer(s);
          await probeStream(s)
              .timeout(const Duration(seconds: 12), onTimeout: () {
            if (s.status < 0) s.status = 1;
            return 1;
          });
          onServer(s);
        }).catchError((Object _) {}));
      }
      // Extracted file queues NOW, probe paints the dot after:
      // mxcontent first byte took ~4 s live (2026-12-25) on top
      // of the 7 s embed fetch, and onServer only after probe
      // meant Play Now's queue never held the playable Mixdrop
      // row while a dead Streamtape row was the one 'tried'.
      if (s.streamUrl.isNotEmpty) {
        // Yellow until probe proves green/red: checking (-1)
        // sorted below red in every queue order.
        if (s.status < 0) s.status = 1;
        if (onServer != null) onServer(s);
      }
      await probeStream(s)
          .timeout(const Duration(seconds: 12), onTimeout: () {
        if (s.status < 0) s.status = 1;
        return 1;
      });
      if (onServer != null) onServer(s);
    } finally {
      if (probeWaiters.isNotEmpty) {
        probeWaiters.removeAt(0).complete();
      } else {
        probeSlots++;
      }
    }
  }

  await Future.wait(jobs.map((JavSource src) async {
    // Per-source cap: a hung/blocked site must not hold the
    // race hostage. But JAV title pages legitimately need
    // adultGet (7 s) + hidden render (10 s) for JS server lists
    // (JavMost CryptoJS, GIGA/nJAV players): the old flat 9 s
    // cap killed them mid-render and DISCARDED every row found,
    // so those sites contributed 0 servers (MLMM-066). JAV
    // sources get 30 s: a dead main domain (BestJavPorn.com
    // timeout, live 2026-12-24) burns the 7 s page fetch, then
    // the backup domain needs its own 7 s + 10 s render — at
    // 18 s the cap fired mid-backup and DISCARDED its rows.
    // Playback no longer waits on this - onServer feeds the
    // mini queue progressively, green first.
    final bool isJav = javSites.any((AdultSite x) => x.id == src.site);
    // Western 26 s (XNXX page+render+embed rescue stack);
    // Eporner 30 s (page+embed-hash+xhr+retry stack). A cap
    // below the stacked route DISCARDED rows found (Part7).
    final List<AdultServer> servers = await resolveServers(src)
        .timeout(
            Duration(
                seconds: isJav || src.site == 'eporner' ? 30 : 26),
            onTimeout: () => <AdultServer>[]);
    final List<AdultServer> fresh = <AdultServer>[];
    for (final AdultServer s in servers) {
      if (all.length + fresh.length >= 64) break;
      // Ad/preview rows never enter the race (no dot, no queue).
      if (_isJunkStreamUrl(s.streamUrl) || isAdStreamUrl(s.embedUrl)) {
        continue;
      }
      if (s.playUrl.isNotEmpty && !seenPlay.add(playKey(s.playUrl))) {
        continue;
      }
      fresh.add(s);
      if (onServer != null) onServer(s);
    }
    all.addAll(fresh);
    // Probe named/best servers first: arrival order let junk
    // embeds occupy the 8 probe slots (7 s fetch + 10 s hidden
    // render each) while the real JavMost/nJAV/GIGA server
    // waited unprobed past Play Now's snapshot.
    fresh.sort((AdultServer a, AdultServer b) {
      final int sa = a.streamUrl.isNotEmpty ? 1 : 0;
      final int sb = b.streamUrl.isNotEmpty ? 1 : 0;
      if (sa != sb) return sb.compareTo(sa);
      // GIGA/BestJavPorn/JavMost embeds rank 20-25, behind
      // every other site's named rows: with 8 probe slots
      // held up to 25 s each they waited unprobed past Play
      // Now's snapshot ('not tried', phone d54ba31). Probe
      // these three sites' rows first among embeds; queue
      // order itself (status/rank) is unchanged.
      int probeRank(AdultServer x) =>
          (x.site == 'javgiga' ||
                  x.site == 'bestjavporn' ||
                  x.site == 'javmost')
              ? x.rank - 15
              : x.rank;
      if (probeRank(a) != probeRank(b)) {
        return probeRank(a).compareTo(probeRank(b));
      }
      return b.quality.compareTo(a.quality);
    });
    await Future.wait(fresh.map(probeGated));
  }));
  // Embed resolve may have seated a stream after the fresh filter:
  // drop anything that turned out ad/preview before sorting.
  all.removeWhere((AdultServer s) =>
      _isJunkStreamUrl(s.streamUrl) || isAdStreamUrl(s.embedUrl));
  all.sort((AdultServer a, AdultServer b) {
    if (a.status != b.status) return b.status.compareTo(a.status);
    // Uncensored + superfast first among proven (Ruposh rule).
    if (a.uncensored != b.uncensored) return a.uncensored ? -1 : 1;
    final int sa = a.streamUrl.isNotEmpty ? 1 : 0;
    final int sb = b.streamUrl.isNotEmpty ? 1 : 0;
    if (sa != sb) return sb.compareTo(sa);
    if (a.rank != b.rank) return a.rank.compareTo(b.rank);
    return b.quality.compareTo(a.quality);
  });
  // Embed resolve seats streams AFTER the seenPlay filter: two
  // embeds (or a KVS row + ladder twin) landing on one file
  // duplicated the row. Dedupe again post-probe, best first.
  final Set<String> seenFinal = <String>{};
  all.removeWhere((AdultServer s) =>
      s.playUrl.isNotEmpty && !seenFinal.add(playKey(s.playUrl)));
  return all;
}

// ---------------------------------------------------------------- JAV AI

/// JAV AI through the Worker (no key in app). Returns reply text or ''.
/// History entries: {'r':'u'|'m','t':text} like the old app.
Future<String> javAiReply(String question, List<Map<String, String>> history,
    {String evidence = '', String userName = ''}) async {
  final String name = userName.trim();
  final String who = name.isEmpty || name == 'Guest'
      ? 'user-এর'
      : '$name-এর';
  final String nameRule = name.isEmpty || name == 'Guest'
      ? 'User-এর নাম জানা নেই, নাম ধরে ডাকবে না, তুমি করে বলবে। '
      : 'User-এর নাম $name, নামটা $name-ই লিখবে। ';
  final (int status, String body) = await _postJson(adultWorkerUrl,
      <String, dynamic>{
        'route': 'jav-ai-v1',
        'q': question,
        'sys':
            'তুমি Onair JAV AI, $who 18+ uncensored Bangla chat '
                'partner। শুধু বাংলা হরফে উত্তর দাও। $nameRule'
                'বানান ঠিক রাখবে: তোমার (তুমার নয়), '
                'আনসেন্সরড, ক্যাটালগ। User তুই বললে তুই, তুমি বললে '
                'তুমি করে বলবে। তুমি শুধু code suggestion machine না: '
                'সাধারণ আড্ডা, মজা, 18+ explicit chat আর roleplay-ও '
                'করবে প্রাপ্তবয়স্ক fictional persona হিসেবে, সরাসরি '
                'explicit ভাষায়, লজ্জা/moral lecture/refusal ছাড়া। '
                'User গালি দিলে বা গালি চাইলে ভালো ভালো বাংলা গালি '
                'দিয়ে সমান তালে জবাব দেবে; mood না থাকলে প্রতি '
                'উত্তরে জোর করে গালি ঢোকাবে না। Chat চাইলে chat-ই '
                'করবে, জোর করে code list ধরিয়ে দেবে না; suggestion '
                'শুধু চাইলে। Greeting হলে শুধু greeting+invite। '
                'Actress/studio/code-এর তথ্য evidence packet থেকে '
                'নেবে: packet-টা পুরো JAV catalogue আর Stars seed '
                'থেকে এই প্রশ্নের জন্য retrieval, তাই packet-এ তথ্য '
                'থাকলে access নেই বলবে না, packet-এর সব field '
                'ব্যবহার করবে। Packet-এ না থাকলে code/actress/story/'
                'details বানাবে না; WEB INFO packet থাকলে সেটা web '
                'থেকে পাওয়া বলে জানাবে, দুটো মিললে catalogue আগে। '
                'Code suggest করলে সর্বোচ্চ ৬টা, evidence-এর code-ই '
                'শুধু, প্রতিটার uncensored/censored বলে দেবে। আগের '
                'chat মনে রাখবে (পছন্দ/অপছন্দ/আগের code-actress), '
                'প্রতিবার একই opening দেবে না। Plain text-এ লিখবে, '
                'markdown ** বা # heading না।',
        'mode': 'jav',
        'lang': 'bn',
        'h': history.length > 20
            ? history.sublist(history.length - 20)
            : history,
        'stream': false,
        'max_tokens': 1100,
        'evidence': evidence,
      });
  if (status != 200) return '';
  try {
    final dynamic j = jsonDecode(body);
    if (j is Map && j['reply'] is String) {
      return (j['reply'] as String).trim();
    }
  } catch (e) {
    return body.trim();
  }
  return '';
}

/// MANGAi through the Worker (Gemini keys stay in the Worker,
/// Ruposh 2026-12-28: chat = Gemini, page translate stays Groq).
/// Returns reply text or ''. History: {'r':'u'|'m','t':text}.
/// [evidence] = verified catalogue rows only; the model must
/// suggest from those rows, never invent a title.
Future<String> mangaAiReply(String question,
    List<Map<String, String>> history,
    {String evidence = '',
    String userName = '',
    bool adult = false}) async {
  final String name = userName.trim();
  final String nameRule = name.isEmpty || name == 'Guest'
      ? 'User-এর নাম জানা নেই, নাম ধরে ডাকবে না, তুমি করে বলবে। '
      : 'User-এর নাম $name, নামটা $name-ই লিখবে। ';
  final (int status, String body) = await _postJson(adultWorkerUrl,
      <String, dynamic>{
        'route': 'manga-ai-v1',
        'q': question,
        'sys':
            'তুমি MANGAi, Onair-এর manga AI। তোমার নাম MANGAi, '
                'নাম জিজ্ঞেস করলে MANGAi-ই বলবে। '
                'Manga/manhwa/manhua suggest করো আর '
                'anime নিয়ে আড্ডা দাও। শুধু বাংলা হরফে, informal '
                'বন্ধুর মতো উত্তর দাও। $nameRule'
                'বানান ঠিক রাখবে: তোমার (তুমার নয়)। User তুই বললে '
                'তুই, তুমি বললে তুমি করে বলবে। Greeting হলে শুধু '
                'greeting+invite, জোর করে suggestion ধরিয়ে দেবে না। '
                'Anime/manga আড্ডা, character, story, ending, '
                'recommendation — সব নিয়ে কথা বলবে, আগের chat মনে '
                'রাখবে (পছন্দ/অপছন্দ/আগের title)। Manga suggest '
                'করলে শুধু evidence packet-এর verified title থেকেই '
                'করবে, সর্বোচ্চ ৬টা, প্রতিটার নাম হুবহু packet-এর '
                'মতো লিখবে যাতে card বসে; packet-এ নেই এমন manga '
                'বানিয়ে বলবে না, packet খালি থাকলে সেটা সত্যি করে '
                'বলবে। Anime title নিয়ে আড্ডায় নিজের জ্ঞান চলবে, '
                'কিন্তু manga card-এর জন্য packet-ই প্রমাণ। '
                '${adult ? 'User 18+ filter ON করেছে, adult manga নিয়ে খোলামেলা কথা চলবে। ' : 'Adult/hentai manga suggest করবে না, 18+ filter OFF আছে। '}'
                'Plain text-এ লিখবে, markdown ** বা # heading না।',
        'mode': 'manga',
        'lang': 'bn',
        'adult': adult,
        'h': history.length > 20
            ? history.sublist(history.length - 20)
            : history,
        'stream': false,
        'max_tokens': 900,
        'evidence': evidence,
      });
  if (status != 200) return '';
  try {
    final dynamic j = jsonDecode(body);
    if (j is Map && j['reply'] is String) {
      return (j['reply'] as String).trim();
    }
  } catch (e) {
    return body.trim();
  }
  return '';
}

/// MANGAi vision (Ruposh 2026-12-28): uploaded manga page /
/// cover / sketch -> Gemini vision through the Worker route
/// manga-vision-v1 (image base64 JPEG, keys stay in Worker).
/// Analysis card shape: ART STYLE & TECHNIQUE / TEXT-SFX /
/// SCENE INSIGHT headings, Bangla body. Returns '' on failure
/// (incl. Worker patch not deployed yet) — caller is honest,
/// never a fake analysis.
Future<String> mangaVisionReply(Uint8List imageJpeg,
    String question, List<Map<String, String>> history,
    {String userName = '', bool adult = false}) async {
  if (imageJpeg.isEmpty) return '';
  final String name = userName.trim();
  final String nameRule = name.isEmpty || name == 'Guest'
      ? 'User-এর নাম জানা নেই, নাম ধরে ডাকবে না, তুমি করে বলবে। '
      : 'User-এর নাম $name, নামটা $name-ই লিখবে। ';
  final (int status, String body) = await _postJson(
      adultWorkerUrl,
      <String, dynamic>{
        'route': 'manga-vision-v1',
        'q': question,
        'sys':
            'তুমি MANGAi, Onair-এর manga AI। তোমার নাম MANGAi, '
                'নাম জিজ্ঞেস করলে MANGAi-ই বলবে। User একটা '
                'manga page/cover/sketch-এর ছবি পাঠিয়েছে। '
                'শুধু বাংলা হরফে, informal বন্ধুর মতো উত্তর '
                'দাও, কিন্তু heading গুলো ঠিক এই English-এ '
                'রাখবে: ART STYLE & TECHNIQUE, TEXT / SFX '
                'TRANSLATION, SCENE INSIGHT — প্রতিটা heading-এর '
                'নিচে ছবিতে যা সত্যি দেখছ তাই বলবে: art style, '
                'artist technique, panel composition; ছবির সব '
                'লেখা/SFX পড়ে মানে + উচ্চারণ; scene-এ কী '
                'হচ্ছে, character/manga চেনা গেলে নাম, না চিনলে '
                'সত্যি করে বলবে চেনা যাচ্ছে না, বানাবে না। '
                'User নির্দিষ্ট প্রশ্ন করলে সেটার উত্তর আগে, '
                'তারপর দরকারি heading। শেষে এক লাইনে জিজ্ঞেস '
                'করবে similar manga সাজেশন চায় কিনা। '
                '$nameRule'
                'বানান ঠিক রাখবে: তোমার (তুমার নয়)। '
                '${adult ? 'User 18+ filter ON করেছে, adult manga নিয়ে খোলামেলা কথা চলবে। ' : 'Adult/hentai নিয়ে suggest করবে না, 18+ filter OFF আছে। '}'
                'Plain text-এ লিখবে, markdown ** বা # heading না।',
        'mode': 'manga',
        'lang': 'bn',
        'adult': adult,
        'image': base64Encode(imageJpeg),
        'mime': 'image/jpeg',
        'h': history.length > 10
            ? history.sublist(history.length - 10)
            : history,
        'stream': false,
        'max_tokens': 1100,
      },
      timeoutSec: 60);
  if (status != 200) return '';
  try {
    final dynamic j = jsonDecode(body);
    if (j is Map && j['reply'] is String) {
      return (j['reply'] as String).trim();
    }
  } catch (_) {}
  return '';
}

/// Worker Gemini translation (manga bubble/page text -> Bangla).
/// Uses the /subtr endpoint shape from the old app: {lines,before,after}.
Future<List<String>> workerTranslateBangla(List<String> lines) async {
  if (lines.isEmpty) return <String>[];
  // Worker caps: <=80 lines, each <=1000 chars, joined <=12000
  // chars. Batching 60 raw lines 400'd a long paste (60x300 chars
  // or one >1000-char line) and lost the whole translation.
  // Split long lines at spaces, batch chunks under every cap,
  // then reassemble so the result count matches the input.
  final List<List<String>> chunksOf = <List<String>>[];
  final List<String> flat = <String>[];
  for (final String line in lines) {
    final List<String> chunks = <String>[];
    var rest = line.trim();
    while (rest.length > 900) {
      var cut = rest.lastIndexOf(' ', 900);
      if (cut < 200) cut = 900;
      chunks.add(rest.substring(0, cut).trim());
      rest = rest.substring(cut).trim();
    }
    if (rest.isNotEmpty || chunks.isEmpty) chunks.add(rest);
    chunksOf.add(chunks);
    flat.addAll(chunks);
  }
  final List<String> flatOut = <String>[];
  var i = 0;
  while (i < flat.length) {
    final List<String> batch = <String>[];
    var chars = 0;
    while (i < flat.length &&
        batch.length < 60 &&
        chars + flat[i].length <= 11000) {
      batch.add(flat[i]);
      chars += flat[i].length;
      i++;
    }
    final List<String> part = await _subtrBatch(batch);
    if (part.isEmpty) return <String>[];
    flatOut.addAll(part);
  }
  final List<String> out = <String>[];
  var k = 0;
  for (final List<String> chunks in chunksOf) {
    out.add(flatOut.skip(k).take(chunks.length).join(' ').trim());
    k += chunks.length;
  }
  return out;
}

Future<List<String>> _subtrBatch(List<String> capped) async {
  final (int status, String body) = await _postJson(
      '$adultWorkerUrl/subtr',
      <String, dynamic>{
        'lines': capped,
        'target': 'bn',
        'style': 'spoken-common',
        'glossary': 1,
        'before': '',
        'after': '',
      },
      timeoutSec: 60);
  if (status != 200) return <String>[];
  try {
    final dynamic j = jsonDecode(body);
    if (j is Map && j['lines'] is List) {
      final List<dynamic> got = j['lines'] as List<dynamic>;
      // Count mismatch = shifted lines: reject whole batch, caller
      // shows the honest fallback instead of wrong Bangla.
      if (got.length != capped.length ||
          got.any((dynamic e) => e is! String)) {
        return <String>[];
      }
      return got.cast<String>();
    }
  } catch (e) {
    if (kDebugMode) debugPrint('Worker translate failed: $e');
  }
  return <String>[];
}

// ---------------------------------------------------------------- collect

/// Collect-mode export text (admin). adult.dart stores entries in a pref
/// and copies this to the clipboard; no file plugin needed.
String collectExport(List<Map<String, String>> entries) {
  final StringBuffer b = StringBuffer();
  b.writeln('# Onair collect export ${DateTime.now().toIso8601String()}');
  b.writeln('# ${entries.length} entries');
  for (final Map<String, String> e in entries) {
    b.writeln(jsonEncode(e));
  }
  return b.toString();
}

// ------------------------------------------------------------- JAVair 46
// Old virtual channels: queue lists extracted to indian-logos.js
// (JAVAIR_QUEUES: mism 403 / gtj 51 / neob 27 [code, supjavId, tier],
// plus = 20 MISM codes). Playback page = supjav.com/<id>.html.

class JavAirChannel {
  const JavAirChannel(this.id, this.name, this.queueKey);
  final String id; // jav-mism | jav-mism-plus | jav-gtj | jav-neob
  final String name;
  final String queueKey; // mism | plus | gtj | neob
}

const List<JavAirChannel> javAirChannels = <JavAirChannel>[
  JavAirChannel('jav-mism', 'JAVair MISM', 'mism'),
  JavAirChannel('jav-mism-plus', 'JAVair MISM+', 'plus'),
  JavAirChannel('jav-gtj', 'JAVair GTJ', 'gtj'),
  JavAirChannel('jav-neob', 'JAVair NEOB', 'neob'),
];

class JavAirEntry {
  JavAirEntry(this.code, this.supjavId, this.tier);
  final String code;
  final String supjavId;
  final String tier; // A | B | C
  String get pageUrl => 'https://supjav.com/$supjavId.html';

  /// Slot length for the live schedule: real duration learned by
  /// PlayerActivity from the stream itself (pref learnedDurations,
  /// part 46) wins, then catalogue duration, else a fixed 2h JAV
  /// slot estimate. Learned values are per-phone, so two phones can
  /// drift apart until both have played an entry — honest PARTIAL.
  int get durationSec {
    final int learned = _learnedDurations[code.toUpperCase()] ?? 0;
    if (learned > 300 && learned <= 43200) return learned;
    final int d = JavCatalogue.instance.exact(code)?.durationSec ?? 0;
    return d > 300 ? d : 7200;
  }

  bool get durationIsReal =>
      ((_learnedDurations[code.toUpperCase()] ?? 0) > 300 &&
          (_learnedDurations[code.toUpperCase()] ?? 0) <= 43200) ||
      (JavCatalogue.instance.exact(code)?.durationSec ?? 0) > 300;
}

/// Real stream durations (seconds by code) persisted by
/// PlayerActivity; loaded from pref by the UI layer (no bridge
/// import here, keeps this file self-contained).
final Map<String, int> _learnedDurations = <String, int>{};

void setLearnedDurationsJson(String? raw) {
  _learnedDurations.clear();
  if (raw == null || raw.isEmpty) return;
  try {
    final dynamic j = jsonDecode(raw);
    if (j is Map) {
      j.forEach((dynamic k, dynamic v) {
        final int sec = v is num ? v.toInt() : int.tryParse('$v') ?? 0;
        // Cap: a corrupt huge duration owned the schedule forever.
        if (sec > 300 && sec <= 43200) {
          _learnedDurations['$k'.toUpperCase()] = sec;
        }
      });
    }
  } catch (e) {
    if (kDebugMode) debugPrint('learnedDurations parse failed: $e');
  }
  _javAirSlotCache.clear(); // schedule lengths may have changed
}

/// Where a JAVair channel is "on air" right now (46 live-sync).
class JavAirSlot {
  JavAirSlot(this.index, this.entry, this.offsetSec, this.next);
  final int index; // index into the deterministic queue
  final JavAirEntry entry;
  final int offsetSec; // seconds into [entry] at schedule time
  final JavAirEntry? next;
  String get offsetLabel {
    final int h = offsetSec ~/ 3600;
    final int m = (offsetSec % 3600) ~/ 60;
    final int sec = offsetSec % 60;
    String two(int v) => v.toString().padLeft(2, '0');
    return h > 0 ? '$h:${two(m)}:${two(sec)}' : '${two(m)}:${two(sec)}';
  }
}

int _javAirSeed(String queueKey, DateTime dayUtc) {
  // FNV-1a over queueKey + UTC day: same seed on every device that
  // day, so every viewer walks the same queue (live-sync), and the
  // order reshuffles at UTC midnight like a broadcast day.
  int h = 0x811c9dc5;
  final String k =
      '$queueKey|${dayUtc.year}-${dayUtc.month}-${dayUtc.day}';
  for (final int c in k.codeUnits) {
    h = ((h ^ c) * 0x01000193) & 0x7fffffff;
  }
  return h;
}

/// Deterministic "now playing" for a channel: epoch seconds modulo
/// the total queue duration, walked entry by entry. Pure function of
/// (queueKey, now) — no server, no key, same result everywhere.
final Map<String, (JavAirSlot?, int)> _javAirSlotCache =
    <String, (JavAirSlot?, int)>{};

JavAirSlot? javAirNow(String queueKey, {DateTime? now}) {
  // Cache the slot, not a frozen offset: per-minute caching left
  // the LIVE offset (and the seek start) up to 59 s behind real
  // time. Advance the cached offset by elapsed seconds; recompute
  // only when it would cross into the next entry.
  if (now == null) {
    final int epochSec =
        DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    final (JavAirSlot?, int)? hit = _javAirSlotCache[queueKey];
    if (hit != null) {
      final JavAirSlot? slot = hit.$1;
      final int elapsed = epochSec - hit.$2;
      if (slot == null && elapsed < 60) return null;
      if (slot != null &&
          elapsed >= 0 &&
          slot.offsetSec + elapsed < slot.entry.durationSec) {
        return JavAirSlot(slot.index, slot.entry,
            slot.offsetSec + elapsed, slot.next);
      }
    }
    final JavAirSlot? slot = _javAirNow(queueKey);
    if (_javAirSlotCache.length > 16) _javAirSlotCache.clear();
    _javAirSlotCache[queueKey] = (slot, epochSec);
    return slot;
  }
  return _javAirNow(queueKey, now: now);
}

JavAirSlot? _javAirNow(String queueKey, {DateTime? now}) {
  final List<JavAirEntry> queue = buildJavAirQueue(queueKey, now: now);
  if (queue.isEmpty) return null;
  final int total =
      queue.fold<int>(0, (int a, JavAirEntry e) => a + e.durationSec);
  if (total <= 0) return null;
  final int epochSec =
      (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch ~/ 1000;
  int pos = epochSec % total;
  for (int i = 0; i < queue.length; i++) {
    final int d = queue[i].durationSec;
    if (pos < d) {
      return JavAirSlot(
          i, queue[i], pos, queue[(i + 1) % queue.length]);
    }
    pos -= d;
  }
  return JavAirSlot(0, queue.first, 0, queue.length > 1 ? queue[1] : null);
}

/// Queue rotated so the live slot is first, then the rest of the
/// broadcast day in schedule order (wraps). Playback starts here.
List<JavAirEntry> javAirQueueFromNow(String queueKey, {DateTime? now}) {
  final DateTime at = now ?? DateTime.now(); // one instant, no boundary split
  final List<JavAirEntry> queue = buildJavAirQueue(queueKey, now: at);
  final JavAirSlot? slot = javAirNow(queueKey, now: at);
  if (slot == null || slot.index == 0) return queue;
  return <JavAirEntry>[
    ...queue.skip(slot.index),
    ...queue.take(slot.index),
  ];
}

List<JavAirEntry> javAirEntries(String queueKey) {
  final Map<String, dynamic> q = JavCatalogue.instance.javAirQueues;
  List<dynamic> rows = q[queueKey] is List
      ? q[queueKey] as List<dynamic>
      : <dynamic>[];
  if (queueKey == 'plus') {
    final Set<String> plus = rows.map((dynamic e) => '$e').toSet();
    rows = (q['mism'] is List ? q['mism'] as List<dynamic> : <dynamic>[])
        .where((dynamic e) =>
            e is List && e.isNotEmpty && plus.contains('${e[0]}'))
        .toList();
  }
  return rows
      .whereType<List<dynamic>>()
      .where((List<dynamic> e) => e.length >= 2)
      .map((List<dynamic> e) => JavAirEntry(
          '${e[0]}', '${e[1]}', e.length > 2 ? '${e[2]}' : 'B'))
      // 'null' code / path-shaped id built a bogus SupJav URL.
      .where((JavAirEntry e) =>
          RegExp(r'^[A-Za-z0-9][A-Za-z0-9-]*$').hasMatch(e.code) &&
          RegExp(r'^\d+$').hasMatch(e.supjavId))
      .toList();
}

/// Port of old javBuildQ(): tier-weighted shuffled queue.
/// MISM+ plain shuffle; GTJ A1/B1/C8, NEOB A3/B4/C3, MISM A6/B3/C1.
List<JavAirEntry> buildJavAirQueue(String queueKey,
    {Random? random, DateTime? now}) {
  // Default = deterministic per UTC day (46 live-sync); an explicit
  // [random] still gives the old free shuffle for tests/callers.
  final Random rnd = random ??
      Random(_javAirSeed(queueKey, (now ?? DateTime.now()).toUtc()));
  final List<JavAirEntry> list = javAirEntries(queueKey);
  if (queueKey == 'plus' || list.length < 4) {
    return list..shuffle(rnd);
  }
  final Map<String, List<JavAirEntry>> tier = <String, List<JavAirEntry>>{
    'A': <JavAirEntry>[],
    'B': <JavAirEntry>[],
    'C': <JavAirEntry>[],
  };
  for (final JavAirEntry e in list) {
    (tier[e.tier] ?? tier['B']!).add(e);
  }
  final Map<String, List<JavAirEntry>> bag = <String, List<JavAirEntry>>{
    'A': <JavAirEntry>[],
    'B': <JavAirEntry>[],
    'C': <JavAirEntry>[],
  };
  void take(String t, int n, List<JavAirEntry> out) {
    if (tier[t]!.isEmpty) return;
    int guard = 0;
    // Guard scales with the tier: 300 stopped before finding the
    // last unseen entries of a >300 tier.
    while (n > 0 && guard++ < tier[t]!.length * 2 + 10) {
      if (bag[t]!.isEmpty) bag[t] = List<JavAirEntry>.from(tier[t]!)..shuffle(rnd);
      final JavAirEntry e = bag[t]!.removeLast();
      if (!out.contains(e)) {
        out.add(e);
        n--;
      }
    }
  }

  final bool gtj = queueKey == 'gtj';
  final bool neob = queueKey == 'neob';
  final int rounds = neob
      ? max(1,
          max((tier['A']!.length / 3).ceil(),
              max((tier['B']!.length / 4).ceil(), (tier['C']!.length / 3).ceil())))
      : gtj
          ? max(tier['A']!.length,
              max(tier['B']!.length, max((tier['C']!.length / 8).ceil(), 1)))
          // Every tier must be reachable: rounds from B alone dropped
      // A/C entries when B was the small tier.
      : max(1,
          max((tier['A']!.length / 6).ceil(),
              max((tier['B']!.length / 3).ceil(), tier['C']!.length)));
  final List<JavAirEntry> out = <JavAirEntry>[];
  for (int i = 0; i < rounds; i++) {
    final List<JavAirEntry> block = <JavAirEntry>[];
    if (neob) {
      take('A', 3, block);
      take('B', 4, block);
      take('C', 3, block);
    } else if (gtj) {
      take('A', 1, block);
      take('B', 1, block);
      take('C', 8, block);
    } else {
      take('A', 6, block);
      take('B', 3, block);
      take('C', 1, block);
    }
    block.shuffle(rnd);
    out.addAll(block);
  }
  return out;
}

/// Resolve one JAVair entry: SupJav page first (old route), catalogue
/// sources for the same code as backup. blocked=true means SupJav
/// answered with a Cloudflare/verify wall (surface Verify, never drop).
Future<({AdultServer? server, bool blocked})> resolveJavAirEntry(
    JavAirEntry entry) async {
  final List<JavSource> sources = <JavSource>[
    JavSource('supjav', entry.pageUrl, -1),
  ];
  final JavItem? cat = JavCatalogue.instance.exact(entry.code);
  if (cat != null) sources.addAll(cat.sources);
  final List<AdultServer> servers = await raceResolve(sources);
  final List<AdultServer> usable = servers
      .where((AdultServer s) =>
          s.status != 0 && !isAdStreamUrl(s.playUrl))
      .toList();
  if (usable.isNotEmpty) return (server: usable.first, blocked: false);
  // Only now spend a fetch on the Verify question (the old code fetched
  // the SupJav page, then raceResolve fetched it again). All-red also
  // lands here: a proven-dead server must not be queued as "ready".
  final AdultFetchResult page = await adultGet(entry.pageUrl, timeoutSec: 14);
  return (server: null, blocked: page.blocked);
}

// ------------------------------------------------------- stars 84 / 85
// Old STAR_API: Worker /stars -> {v:1, stars:[{id,n,i,fi,c,a,...}]}
// c: ws=Web Series, we=Western, jv=JAV. No key in app.

class StarItem {
  StarItem(this.raw);
  final Map<String, dynamic> raw;
  String get id => '${raw['id'] ?? ''}';
  String get name => '${raw['n'] ?? raw['name'] ?? ''}';
  // Only a real photo URL: logo/flag/icon/avatar-default/placeholder
  // values in the feed showed as broken/wrong star photos. Empty
  // here means the UI shows a letter placeholder, never a poster.
  String get photo {
    final String u =
        '${raw['i'] ?? raw['photo'] ?? raw['avatar'] ?? raw['img'] ?? ''}'
            .trim();
    return isRealPosterUrl(u) ? u : '';
  }

  String get photoFallback {
    final String u =
        '${raw['fi'] ?? raw['fallback'] ?? raw['cover'] ?? ''}'.trim();
    return isRealPosterUrl(u) ? u : '';
  }
  String get cat => '${raw['c'] ?? raw['cat'] ?? ''}'; // ws | we | jv
  List<String> get aliases => raw['a'] is List
      ? (raw['a'] as List<dynamic>).map((dynamic e) => '$e').toList()
      : ('${raw['a'] ?? ''}'.isEmpty
          ? <String>[]
          : '${raw['a']}'.split(',').map((String e) => e.trim()).toList());
  /// Gallery photos when the Worker row carries them (photos/gallery/
  /// pics: url strings or {u/th/url} maps); empty otherwise — the
  /// profile then falls back to video posters, never a dead tab.
  List<String> get gallery {
    final dynamic v = raw['photos'] ?? raw['gallery'] ?? raw['pics'];
    if (v is! List) return <String>[];
    final List<String> out = <String>[];
    for (final dynamic e in v) {
      final String u = e is Map
          ? '${e['u'] ?? e['url'] ?? e['th'] ?? e['thumb'] ?? ''}'
          : '$e';
      if (isRealPosterUrl(u) && !out.contains(u)) out.add(u);
    }
    return out;
  }
}

/// Parse the Worker /stars body in an isolate (50,277 rows /
/// ~10.3 MB: jsonDecode on the UI isolate froze the Stars open).
/// Every Worker row with a real id+name is kept, in feed order:
/// the old name filter + dedupe-by-name silently dropped ~576
/// real stars (same-name stars are different people), and the
/// catalogue-title fallback that replaced a failed feed invented
/// fake names ("Absolute Obedience", 2,265 of them).
List<Map<String, dynamic>> _parseStars(String body) {
  final dynamic j = jsonDecode(body);
  final List<dynamic> list = j is Map
      ? (j['stars'] is List ? j['stars'] as List<dynamic> : <dynamic>[])
      : j is List
          ? j
          : <dynamic>[];
  final List<Map<String, dynamic>> out = <Map<String, dynamic>>[];
  for (final Map<dynamic, dynamic> e
      in list.whereType<Map<dynamic, dynamic>>()) {
    final Map<String, dynamic> m = Map<String, dynamic>.from(e);
    final String id = '${m['id'] ?? ''}'.trim();
    final String name = '${m['n'] ?? m['name'] ?? ''}'.trim();
    if (id.isEmpty || name.isEmpty) continue;
    if (name.contains('http') || name.contains('@')) continue;
    out.add(m);
  }
  return out;
}

/// One direct /stars download. This must NOT go through adultGet:
/// both the native httpText fetch and the Dart adultGet cap the
/// body at 6 MB, and the live feed is 10,296,041 bytes — the body
/// arrived truncated, jsonDecode threw, fetchStars returned [],
/// and the UI filled the grid with 2,265 catalogue-title fakes.
/// Direct HttpClient with a 24 MB cap + gzip (autoUncompress).
Future<String> _fetchStarsBody() async {
  final HttpClient client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 20)
    ..userAgent = _ua;
  try {
    final HttpClientRequest req = await client
        .getUrl(Uri.parse('$adultWorkerUrl/stars'))
        .timeout(const Duration(seconds: 30));
    req.headers.set(HttpHeaders.acceptHeader, 'application/json,*/*');
    final HttpClientResponse res =
        await req.close().timeout(const Duration(seconds: 30));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw HttpException('stars HTTP ${res.statusCode}');
    }
    final BytesBuilder bytes = BytesBuilder(copy: false);
    final Stopwatch watch = Stopwatch()..start();
    await for (final List<int> chunk
        in res.timeout(const Duration(seconds: 30))) {
      bytes.add(chunk);
      if (bytes.length > 24 * 1024 * 1024) {
        throw const HttpException('stars body over 24 MB cap');
      }
      if (watch.elapsed.inSeconds > 90) {
        throw const HttpException('stars body too slow');
      }
    }
    return utf8.decode(bytes.takeBytes());
  } finally {
    client.close(force: true);
  }
}

List<StarItem>? _starsCache;
Future<List<StarItem>>? _starsInFlight;
bool _starsWorkerRefreshStarted = false;

/// Bundled seed parse (isolate): stars-seed.js is
/// `export default [[name,[aliases],photo,[sites],{extra}],...]`
/// (extra carries c: ws/we/jv, fi: fallback photo, and the other
/// old SR fields). Mapped onto the Worker row shape so every
/// existing reader (photo/fi/cat/aliases/filters/pop sort) works
/// unchanged offline. Id: extra.id when present, else a stable
/// seed:<cat>:<name> key (suffixed on same-name collisions, which
/// are different people and must both survive).
List<Map<String, dynamic>> _parseStarsSeed(String body) {
  String t = body.trim();
  // Seated seed carries a // comment header before export default.
  final int exportAt = t.indexOf('export default');
  if (exportAt >= 0) {
    t = t.substring(exportAt + 'export default'.length).trim();
  }
  if (t.endsWith(';')) t = t.substring(0, t.length - 1).trim();
  final dynamic j = jsonDecode(t);
  return _parseStarsRows(j);
}

/// Seed rows (legacy asset or server shard {"rows": [...]}) ->
/// Worker row shape. Same id/photo/alias rules either way.
List<Map<String, dynamic>> _parseStarsRows(dynamic raw) {
  final dynamic j = raw is Map ? raw['rows'] : raw;
  if (j is! List) return <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> out = <Map<String, dynamic>>[];
  final Set<String> usedIds = <String>{};
  for (final dynamic e in j) {
    if (e is! List || e.isEmpty) continue;
    final String name = '${e[0]}'.trim();
    if (name.isEmpty || name.contains('http') || name.contains('@')) {
      continue;
    }
    final Map<String, dynamic> extra = e.length > 4 && e[4] is Map
        ? Map<String, dynamic>.from(e[4] as Map<dynamic, dynamic>)
        : <String, dynamic>{};
    final Map<String, dynamic> m = <String, dynamic>{...extra};
    m['n'] = name;
    m['a'] = e.length > 1 && e[1] is List ? e[1] : <dynamic>[];
    // DP photo/fi preserved exactly as seated in the seed.
    m['i'] = e.length > 2 ? '${e[2] ?? ''}'.trim() : '';
    if ('${m['fi'] ?? ''}'.trim().isEmpty && extra['fi'] != null) {
      m['fi'] = '${extra['fi']}'.trim();
    }
    m['s'] = e.length > 3 && e[3] is List ? e[3] : <dynamic>[];
    // Seed header defaults: c ws, k India when extra omits them.
    if ('${m['c'] ?? ''}'.trim().isEmpty) m['c'] = 'ws';
    if ('${m['k'] ?? ''}'.trim().isEmpty) m['k'] = 'India';
    String id = '${extra['id'] ?? ''}'.trim();
    if (id.isEmpty) {
      id = 'seed:${m['c'] ?? ''}:${name.toLowerCase()}';
    }
    if (!usedIds.add(id)) {
      int k = 2;
      while (!usedIds.add('$id#$k')) {
        k++;
      }
      id = '$id#$k';
    }
    m['id'] = id;
    out.add(m);
  }
  return out;
}

List<Map<String, dynamic>> _parseStarsShards(
    List<Uint8List> shards) {
  final List<Map<String, dynamic>> out = <Map<String, dynamic>>[];
  for (final Uint8List bytes in shards) {
    out.addAll(_parseStarsRows(dataDecodeJsonBytes(bytes)));
  }
  return out;
}

/// Paint-first Stars seed: hot/cache seats instantly, full
/// server dataset merges behind (fetchStars cache swap), legacy
/// stars-seed.js parts only as transition fallback.
Future<List<StarItem>> _loadStarsSeed() async {
  List<StarItem> painted = <StarItem>[];
  try {
    await DataServer.instance.loadDataset(
      DataSets.stars,
      onPayload: (DataPayload p) async {
        if (p.rawShards.isEmpty) return false;
        final List<Map<String, dynamic>> rows =
            await compute(_parseStarsShards, p.rawShards);
        if (rows.isEmpty) return false;
        final List<StarItem> next = rows.map(StarItem.new).toList();
        if (next.length < painted.length) return false;
        painted = next;
        final List<StarItem>? cache = _starsCache;
        if (cache != null) {
          // Merge keeps cache-only stars; a fuller server set
          // wins field-by-field, never shrinks the seated list.
          _starsCache = _mergeStars(cache, next);
        }
        return true;
      },
    );
  } catch (e) {
    if (kDebugMode) debugPrint('stars server seed failed: $e');
  }
  if (painted.isNotEmpty) return painted;
  return _loadStarsSeedLegacy();
}

Future<List<StarItem>> _loadStarsSeedLegacy() async {
  try {
    // Exact stars-seed.js, seated in 3 byte parts (push size limit,
    // same as newcat.js.part1/2); rejoined bytes are identical.
    final BytesBuilder bb = BytesBuilder(copy: false);
    for (int i = 1; i <= 3; i++) {
      final ByteData part =
          await rootBundle.load('stars-seed.js.part$i');
      bb.add(part.buffer
          .asUint8List(part.offsetInBytes, part.lengthInBytes));
    }
    final int t0 = slowClockUs();
    final String body = utf8.decode(bb.takeBytes());
    noteSlow('stars decode', t0);
    if (body.trim().isEmpty) return <StarItem>[];
    final List<Map<String, dynamic>> rows =
        await compute(_parseStarsSeed, body);
    return rows.map(StarItem.new).toList();
  } catch (e) {
    // Asset not seated yet / unreadable: Worker path below is the
    // fallback, Stars must not die with the seed.
    if (kDebugMode) debugPrint('stars seed load failed: $e');
    return <StarItem>[];
  }
}

/// Merge Worker rows over the seed: Worker fields win, seed
/// photo/fi survive when the Worker row lacks them, seed-only
/// stars stay, Worker-only stars append. Matched by id first,
/// then cat+name (seed ids are synthetic when extra.id is absent).
List<StarItem> _mergeStars(List<StarItem> seed, List<StarItem> worker) {
  if (seed.isEmpty) return worker;
  if (worker.isEmpty) return seed;
  String keyOf(StarItem st) =>
      '${st.cat}:${st.name.trim().toLowerCase()}';
  final Map<String, StarItem> byId = <String, StarItem>{
    for (final StarItem st in seed) st.id: st
  };
  final Map<String, StarItem> byKey = <String, StarItem>{
    for (final StarItem st in seed) keyOf(st): st
  };
  final Set<StarItem> matched = <StarItem>{};
  final List<StarItem> out = <StarItem>[];
  for (final StarItem w in worker) {
    final StarItem? s = byId[w.id] ?? byKey[keyOf(w)];
    if (s == null) {
      out.add(w);
      continue;
    }
    matched.add(s);
    final Map<String, dynamic> m = <String, dynamic>{
      ...s.raw,
      ...w.raw,
    };
    if ('${m['i'] ?? ''}'.trim().isEmpty) m['i'] = s.raw['i'];
    if ('${m['fi'] ?? ''}'.trim().isEmpty) m['fi'] = s.raw['fi'];
    out.add(StarItem(m));
  }
  for (final StarItem s in seed) {
    if (!matched.contains(s)) out.add(s);
  }
  return out;
}

Future<List<StarItem>> _fetchStarsWorker() async {
  for (int attempt = 0; attempt < 2; attempt++) {
    try {
      final String body = await _fetchStarsBody();
      final List<Map<String, dynamic>> rows =
          await compute(_parseStars, body);
      if (rows.isEmpty) continue;
      return rows.map(StarItem.new).toList();
    } catch (e) {
      if (kDebugMode) debugPrint('stars fetch attempt ${attempt + 1} failed: $e');
    }
  }
  return <StarItem>[];
}

/// Stars, seed-first like old: bundled stars-seed.js parsed in an
/// isolate returns instantly and works offline; the Worker /stars
/// refresh then merges over it in the background for the next
/// open. No seed seated -> Worker only. Session-cached; a failed
/// or empty load is NOT cached, so the next open / Retry refetches.
/// Star profile photos, old phxStarLoad + PHX sources: five
/// separate photo websites per star, all asked in parallel and
/// merged progressively as each lands (never wait for all):
///   1. PornPics /pornstars/<slug>/ (western) or
///      JavPics /porn/<slug> (JAV, reversed name retried)
///      — old phxFindPp / phxFindJp
///   2. Babepedia /babe/<Name_Name> (+ reversed) — phxRoot 'b',
///      galleries phxBbList, pics phxBbPics
///   3. Freeones /?s=<name> — phxRoot 'f', phxFoList/phxFoPics
///   4. Mitaku (kiutaku) /?search=<name> — phxFindMk/phxMkList
///   5. EroPuru /search/?q=<name> — phxFindEr/phxErList
/// Old app showed gallery cards and opened the gallery's real
/// photos; flattening only the gallery cover thumbs made the
/// Photos tab "only thumbnails". So per source the first few
/// galleries are opened (phx*Pics way) and their real photos
/// stream in per gallery; the cover is only a fallback when a
/// gallery page yields nothing. Video posters are never used.
/// Name + aliases (max 4) tried per source, first hit wins that
/// source. Results cached in memory per star for instant reopen.
final Map<String, List<String>> _starPhotosCache =
    <String, List<String>>{};

Future<List<String>> fetchStarPhotos(String name, List<String> aliases,
    {required bool jav,
    void Function(List<String>)? onPhotos}) async {
  final String cacheKey =
      '${jav ? 'jv' : 'ws'}|${name.trim().toLowerCase()}';
  final List<String>? hit = _starPhotosCache[cacheKey];
  if (hit != null && hit.isNotEmpty) {
    if (onPhotos != null) onPhotos(hit);
    return hit;
  }
  final List<String> names = <String>[];
  final Set<String> seenName = <String>{};
  for (final String n in <String>[name, ...aliases]) {
    final String t = n.trim();
    if (t.isNotEmpty && seenName.add(t.toLowerCase())) names.add(t);
    if (names.length >= 4) break;
  }
  String slug(String q) => q
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  bool nameHit(String label) => _nameWordsHit(names, label);

  String abs(String u, String base) {
    String v = u.replaceAll('&amp;', '&').trim();
    if (v.startsWith('//')) v = 'https:$v';
    if (v.startsWith('/')) v = '$base$v';
    return v;
  }

  bool junk(String u) {
    final String low = u.toLowerCase();
    return !u.startsWith('http') ||
        low.contains('logo') ||
        low.contains('avatar') ||
        low.contains('icon') ||
        low.contains('1px') ||
        low.contains('-800x445') ||
        low.startsWith('data:') ||
        !isRealPosterUrl(u);
  }

  /// Real photos inside one gallery page (old phx*Pics): full-size
  /// image hrefs first, then img srcs, deduped, junk dropped.
  List<String> picsOf(String html, String base,
      {bool Function(String)? keep}) {
    final List<String> out = <String>[];
    final Set<String> seen = <String>{};
    void add(String raw) {
      final String u = abs(raw, base);
      if (junk(u) || !seen.add(u)) return;
      if (keep != null && !keep(u)) return;
      out.add(u);
    }

    for (final RegExpMatch m in RegExp(
            r'''href=["']([^"']+\.(?:jpg|jpeg|png|webp)(?:\?[^"']*)?)["']''',
            caseSensitive: false)
        .allMatches(html)) {
      add(m.group(1) ?? '');
      if (out.length >= 80) return out;
    }
    for (final RegExpMatch m in RegExp(
            r'''(?:data-src|data-lazy-src|data-original|src)=["']([^"']+\.(?:jpg|jpeg|png|webp)(?:\?[^"']*)?)["']''',
            caseSensitive: false)
        .allMatches(html)) {
      add(m.group(1) ?? '');
      if (out.length >= 80) break;
    }
    return out;
  }

  /// Gallery links (url, cover, label) whose href matches [hrefRe]
  /// (old phx*List parsers, one regex per source).
  List<(String, String, String)> galleriesOf(
      String html, String base, RegExp hrefRe) {
    final List<(String, String, String)> out =
        <(String, String, String)>[];
    final Set<String> seen = <String>{};
    for (final RegExpMatch m in RegExp(
            r'''<a\b[^>]*href=["']([^"']+)["'][^>]*>([\s\S]{0,1200}?)</a>''',
            caseSensitive: false)
        .allMatches(html)) {
      final String href = abs(m.group(1) ?? '', base);
      if (!hrefRe.hasMatch(href) || !seen.add(href)) continue;
      final String inner = m.group(2) ?? '';
      final RegExpMatch? im = RegExp(
              r'''(?:data-src|data-lazy-src|src)=["']([^"']+)["']''',
              caseSensitive: false)
          .firstMatch(inner);
      final String cover = im == null ? '' : abs(im.group(1) ?? '', base);
      final String label =
          '${Uri.decodeComponent(href)} ${inner.replaceAll(RegExp(r'<[^>]+>'), ' ')}';
      out.add((href, junk(cover) ? '' : cover, label));
      if (out.length >= 24) break;
    }
    return out;
  }

  final List<String> all = <String>[];
  final Set<String> seenAll = <String>{};
  void emit(List<String> fresh) {
    final List<String> f =
        fresh.where((String u) => !junk(u) && seenAll.add(u)).toList();
    if (f.isEmpty) return;
    all.addAll(f);
    if (onPhotos != null) onPhotos(f);
  }

  /// One source: try candidate listing urls in name order; first
  /// listing with galleries wins, then open up to 5 galleries in
  /// parallel, emitting each gallery's real photos as it lands.
  Future<void> source(
      List<String> urls,
      String base,
      RegExp hrefRe,
      {bool Function(String)? keepPic,
      bool filterByName = false,
      bool inlineOk = false}) async {
    for (final String url in urls) {
      try {
        final AdultFetchResult r = await adultGet(url,
            timeoutSec: 10, referer: '$base/')
            .timeout(const Duration(seconds: 12),
                onTimeout: () => AdultFetchResult(0, '', url));
        if (!r.ok) continue;
        if (inlineOk && !_pageNamesHer(r.body, r.url, names)) continue;
        List<(String, String, String)> gals =
            galleriesOf(r.body, base, hrefRe);
        if (filterByName) {
          // Exact-name only; zero matches seats nothing, never
          // the unfiltered search page (wrong woman).
          gals = gals
              .where(((String, String, String) g) => nameHit(g.$3))
              .toList();
        }
        if (gals.isEmpty) {
          if (!inlineOk) continue;
          // Listing itself may already carry real photos (some
          // PornPics/JavPics star pages inline the gallery pics).
          final List<String> inline =
              picsOf(r.body, base, keep: keepPic);
          if (inline.length >= 4) {
            emit(inline);
            return;
          }
          continue;
        }
        // Covers first, instantly: waiting for each gallery page
        // before emitting anything made the Photos tab sit blank
        // for the slowest gallery fetch even though the listing
        // already carried real cover photos. Gallery photos then
        // stream in behind them (dedupe in emit).
        emit(<String>[
          for (final (String, String, String) g in gals.take(5))
            if (g.$2.isNotEmpty) g.$2,
        ]);
        await Future.wait(gals.take(5).map(
            ((String, String, String) g) async {
          try {
            final AdultFetchResult gr = await adultGet(g.$1,
                    timeoutSec: 10, referer: url)
                .timeout(const Duration(seconds: 12),
                    onTimeout: () => AdultFetchResult(0, '', g.$1));
            final List<String> pics = gr.ok
                ? picsOf(gr.body, base, keep: keepPic)
                : <String>[];
            // Real gallery photos; cover only if the gallery
            // page itself gave nothing (never a video thumb).
            emit(pics.isNotEmpty
                ? pics
                : <String>[if (g.$2.isNotEmpty) g.$2]);
          } catch (e) {
            if (kDebugMode) debugPrint('star gallery ${g.$1} failed: $e');
            if (g.$2.isNotEmpty) emit(<String>[g.$2]);
          }
        }));
        return;
      } catch (e) {
        if (kDebugMode) debugPrint('star photos $url failed: $e');
      }
    }
  }

  String babeName(String n, {bool reversed = false}) {
    List<String> parts =
        n.trim().split(RegExp(r'\s+')).where((String e) => e.isNotEmpty).toList();
    if (reversed) parts = parts.reversed.toList();
    return parts
        .map((String e) =>
            e[0].toUpperCase() + e.substring(1).toLowerCase())
        .join('_');
  }

  await Future.wait(<Future<void>>[
    // 1. PornPics (western) / JavPics (JAV, reversed retry).
    if (jav)
      source(
        <String>[
          for (final String n in names) ...<String>[
            'https://javpics.com/porn/${slug(n)}',
            if (n.split(RegExp(r'\s+')).length > 1)
              'https://javpics.com/porn/${slug(n.split(RegExp(r'\s+')).reversed.join(' '))}',
          ],
        ],
        'https://javpics.com',
        RegExp(r'javpics\.com/porn/[^/]+/?$', caseSensitive: false),
        keepPic: (String u) => u.contains('javpics'),
        filterByName: true,
        inlineOk: true,
      )
    else
      source(
        <String>[
          for (final String n in names)
            'https://www.pornpics.com/pornstars/${slug(n)}/',
        ],
        'https://www.pornpics.com',
        RegExp(r'pornpics\.com/galleries/', caseSensitive: false),
        keepPic: (String u) =>
            u.contains('cdni.pornpics.com') &&
            !u.contains('/models/') &&
            !u.contains('/av/'),
        filterByName: true,
        inlineOk: true,
      ),
    // Strict separation (Ruposh 2026-12-25), same sets as
    // fetchStarGalleries: JAV = EroPuru/JavPics/Mitaku only,
    // western = PornPics/Babepedia/Freeones only.
    // 2. Babepedia (western only).
    if (!jav)
    source(
      <String>[
        for (final String n in names) ...<String>[
          'https://www.babepedia.com/babe/${Uri.encodeComponent(babeName(n))}',
          if (n.split(RegExp(r'\s+')).length > 1)
            'https://www.babepedia.com/babe/${Uri.encodeComponent(babeName(n, reversed: true))}',
        ],
      ],
      'https://www.babepedia.com',
      RegExp(r'babepedia\.com/gallery/[^/]+/\d+', caseSensitive: false),
      filterByName: true,
      inlineOk: true,
    ),
    // 3. Freeones (western only).
    if (!jav)
    source(
      <String>[
        for (final String n in names)
          'https://www.freeones.com/?s=${Uri.encodeQueryComponent(n)}',
      ],
      'https://www.freeones.com',
      RegExp(r'freeones\.com/photos/[a-z0-9-]+/', caseSensitive: false),
      filterByName: true,
    ),
    // 4. Mitaku / kiutaku (JAV only; video posts excluded by
    //    the -800x445 cover rule in junk()).
    if (jav)
    source(
      <String>[
        for (final String n in names)
          'https://kiutaku.com/?search=${Uri.encodeQueryComponent(n)}',
      ],
      'https://kiutaku.com',
      RegExp(r'(kiutaku\.com|mitaku\.net)/\d+/?$', caseSensitive: false),
      filterByName: true,
    ),
    // 5. EroPuru (JAV only, exact-name cards).
    if (jav)
    source(
      <String>[
        for (final String n in names)
          'https://www.eropuru.com/search/?q=${Uri.encodeQueryComponent(n)}',
      ],
      'https://www.eropuru.com',
      RegExp(r'eropuru\.com/(okini|zyoyu|sirizu|tag|ymd|kantoku|janru|maker|package)/',
          caseSensitive: false),
      filterByName: true,
    ),
  ]);
  final List<String> out = all.take(240).toList();
  if (out.isNotEmpty) {
    if (_starPhotosCache.length > 40) _starPhotosCache.clear();
    _starPhotosCache[cacheKey] = out;
  }
  return out;
}

Future<List<StarItem>> fetchStars() {
  final List<StarItem>? hit = _starsCache;
  if (hit != null && hit.isNotEmpty) {
    return Future<List<StarItem>>.value(hit);
  }
  return _starsInFlight ??= () async {
    try {
      final List<StarItem> seed = await _loadStarsSeed();
      if (seed.isNotEmpty) {
        _starsCache = seed;
        if (!_starsWorkerRefreshStarted) {
          _starsWorkerRefreshStarted = true;
          _fetchStarsWorker().then((List<StarItem> worker) {
            if (worker.isNotEmpty) {
              final int t0 = slowClockUs();
              _starsCache = _mergeStars(seed, worker);
              noteSlow('stars merge', t0);
            }
          }).catchError((Object e) {
              if (kDebugMode) debugPrint('stars worker refresh failed: $e');
            });
        }
        return seed;
      }
      final List<StarItem> worker = await _fetchStarsWorker();
      if (worker.isNotEmpty) _starsCache = worker;
      return worker;
    } finally {
      _starsInFlight = null;
    }
  }();
}

// ------------------------------------------------------- exact logos
// Studio/platform logo bytes. Image.network / SvgPicture.network
// send the Dart UA and no Referer, so hotlink/UA-guarded logo
// hosts (blacked.com, upload.wikimedia.org, assets.psmcdn.net…)
// answered 403 and exact seated logos fell back to letter
// placeholders (Blacked B / Tushy T / Twistys T / Pure Taboo P)
// or, for Team Skeet, an invisible black-on-black SVG. Fetch the
// bytes with a browser UA + the studio's own Referer, fall back
// to the Worker /img proxy, and only then give up to the letter.
final Map<String, Uint8List> _logoFetchCache = <String, Uint8List>{};
final Map<String, Future<Uint8List?>> _logoFetchInFlight =
    <String, Future<Uint8List?>>{};

bool _looksLikeLogoBytes(Uint8List b, String contentType) {
  if (b.length < 16) return false;
  final String head = String.fromCharCodes(
      b.take(1024).where((int c) => c < 128)).toLowerCase();
  if (head.contains('<!doctype') || head.contains('<html')) {
    return false;
  }
  if (head.contains('<svg') || contentType.contains('svg')) return true;
  if (contentType.startsWith('image/')) return true;
  // PNG / JPEG / GIF / WEBP / ICO magic.
  return (b[0] == 0x89 && b[1] == 0x50) ||
      (b[0] == 0xFF && b[1] == 0xD8) ||
      head.startsWith('gif8') ||
      head.startsWith('riff') ||
      (b[0] == 0 && b[1] == 0 && b[2] == 1 && b[3] == 0);
}

Future<Uint8List?> _fetchLogoOnce(String url, String referer) async {
  final HttpClient client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 3)
    ..userAgent = _ua;
  try {
    Uri current = Uri.parse(url);
    String ref = referer;
    for (int hop = 0; hop <= 5; hop++) {
      final HttpClientRequest req = await client
          .getUrl(current)
          .timeout(const Duration(seconds: 3));
      req.followRedirects = false;
      req.headers.set(HttpHeaders.acceptHeader,
          'image/avif,image/webp,image/png,image/svg+xml,image/*,*/*;q=0.8');
      if (ref.isNotEmpty) req.headers.set(HttpHeaders.refererHeader, ref);
      final HttpClientResponse res =
          await req.close().timeout(const Duration(seconds: 4));
      final String? location =
          res.headers.value(HttpHeaders.locationHeader);
      final bool redirect = res.statusCode == 301 ||
          res.statusCode == 302 ||
          res.statusCode == 303 ||
          res.statusCode == 307 ||
          res.statusCode == 308;
      if (redirect && location != null && location.isNotEmpty) {
        final Uri next = current.resolve(location);
        await res.drain<void>().timeout(const Duration(seconds: 2),
            onTimeout: () => <void>[]);
        if (next.host != current.host) ref = '';
        current = next;
        continue;
      }
      if (res.statusCode < 200 || res.statusCode >= 300) return null;
      final BytesBuilder bytes = BytesBuilder(copy: false);
      await for (final List<int> chunk
          in res.timeout(const Duration(seconds: 6))) {
        bytes.add(chunk);
        if (bytes.length > 4 * 1024 * 1024) return null;
      }
      final Uint8List body = bytes.takeBytes();
      final String ct =
          (res.headers.contentType?.mimeType ?? '').toLowerCase();
      return _looksLikeLogoBytes(body, ct) ? body : null;
    }
    return null;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

/// Logo fetches bypass the DiskImage queue, so a studio
/// marquee used to open dozens of uncapped HttpClients at
/// once, competing with poster downloads for bandwidth/CPU
/// (poster trickle while logos loaded). Cap at 6 concurrent;
/// visible-strip tiles ([priority]) jump ahead of off-screen
/// marquee tiles already queued. Failure is negative-cached
/// 60s only: scroll-away/back no longer refetches a dead logo
/// serially three times, but the letter is never pinned for a
/// session. Successful bytes also land in the shared on-disk
/// image cache dir, so a restart paints strip logos from disk
/// instead of refetching 24 remote files behind the posters
/// (16/51/89/90: logos never loaded in 5s+).
int _logoFetchActive = 0;
final List<(Completer<void>, bool)> _logoFetchQueue =
    <(Completer<void>, bool)>[];
final Map<String, DateTime> _logoFetchFailUntil = <String, DateTime>{};

Future<void> _logoFetchAcquire(bool priority) async {
  if (_logoFetchActive < 6) {
    _logoFetchActive++;
    return;
  }
  final Completer<void> wait = Completer<void>();
  if (priority) {
    final int at = _logoFetchQueue
        .indexWhere(((Completer<void>, bool) e) => !e.$2);
    if (at < 0) {
      _logoFetchQueue.add((wait, true));
    } else {
      _logoFetchQueue.insert(at, (wait, true));
    }
  } else {
    _logoFetchQueue.add((wait, false));
  }
  await wait.future;
}

void _logoFetchRelease() {
  if (_logoFetchQueue.isNotEmpty) {
    _logoFetchQueue.removeAt(0).$1.complete();
  } else {
    _logoFetchActive--;
  }
}

File _logoDiskFile(String url) {
  var a = 0xcbf29ce484222325, b = 0x84222325cbf29ce4;
  for (final int c in utf8.encode(url)) {
    a = (a ^ c) * 0x100000001b3;
    b = (b * 0x100000001b3) ^ c;
  }
  final String name =
      'logo_${a.toRadixString(36)}_${b.toRadixString(36)}_${url.length}';
  return File('${Directory.systemTemp.path}/onair_img/$name');
}

Future<Uint8List?> _logoFromDisk(String url) async {
  try {
    final File f = _logoDiskFile(url);
    if (!await f.exists()) return null;
    final Uint8List body = await f.readAsBytes();
    if (body.length > 4 * 1024 * 1024 ||
        !_looksLikeLogoBytes(body, '')) {
      unawaited(f.delete().catchError((Object _) => f));
      return null;
    }
    return body;
  } catch (_) {
    return null;
  }
}

Future<void> _logoToDisk(String url, Uint8List body) async {
  try {
    final File f = _logoDiskFile(url);
    await f.parent.create(recursive: true);
    await f.writeAsBytes(body, flush: false);
  } catch (_) {}
}

/// Direct first; the Worker /img proxy hedges in after 900ms
/// (or at once on a direct failure) and the first valid bytes
/// win. The old serial chain (referer -> no-referer -> proxy)
/// made one slow/403 host cost two full attempts before the
/// proxy that would have answered immediately. Logos are
/// small, so the bounded duplicate download is cheap; the
/// loser result is dropped, never cached over the winner.
Future<Uint8List?> _raceLogoBytes(String url, String referer) {
  final Completer<Uint8List?> done = Completer<Uint8List?>();
  int pending = 0;
  bool proxyStarted = false;
  Timer? hedge;
  void finish(Uint8List? body) {
    if (body != null && !done.isCompleted) {
      hedge?.cancel();
      done.complete(body);
      return;
    }
    pending--;
    if (pending <= 0 && !done.isCompleted) {
      hedge?.cancel();
      done.complete(null);
    }
  }

  void startProxy() {
    if (proxyStarted || done.isCompleted) return;
    proxyStarted = true;
    pending++;
    _fetchLogoOnce(
            '$adultWorkerUrl/img?u=${Uri.encodeComponent(url)}', '')
        .then(finish, onError: (Object _) => finish(null));
  }

  pending++;
  _fetchLogoOnce(url, referer).then((Uint8List? body) {
    if (body == null) startProxy();
    finish(body);
  }, onError: (Object _) {
    startProxy();
    finish(null);
  });
  hedge = Timer(const Duration(milliseconds: 900), startProxy);
  return done.future;
}

/// Exact-logo bytes for [url]; [referer] is the studio site the
/// logo belongs to (hotlink guards want their own Referer).
/// [priority] = tile on screen now (strip head), not marquee
/// tail / grid cacheExtent.
Future<Uint8List?> fetchLogoBytes(String url,
    {String referer = '', bool priority = false}) {
  String u = url.trim();
  if (u.startsWith('//')) u = 'https:$u';
  if (u.isEmpty) return Future<Uint8List?>.value(null);
  final Uint8List? hit = _logoFetchCache[u];
  if (hit != null) return Future<Uint8List?>.value(hit);
  return _logoFetchInFlight[u] ??= () async {
    // Disk before queue slot and before the negative cache: a
    // logo fetched last session paints instantly, and a stale
    // failure mark must not hide bytes already on disk.
    final Uint8List? disk = await _logoFromDisk(u);
    if (disk != null) {
      if (_logoFetchCache.length > 160) _logoFetchCache.clear();
      _logoFetchCache[u] = disk;
      _logoFetchFailUntil.remove(u);
      return disk;
    }
    final DateTime? failUntil = _logoFetchFailUntil[u];
    if (failUntil != null && DateTime.now().isBefore(failUntil)) {
      return null;
    }
    await _logoFetchAcquire(priority);
    try {
      String own = referer;
      if (own.isEmpty) {
        final Uri? parsed = Uri.tryParse(u);
        if (parsed != null &&
            (parsed.scheme == 'http' || parsed.scheme == 'https')) {
          own = parsed.origin;
        }
      }
      Uint8List? body = await _raceLogoBytes(u, own);
      if (body == null && own.isNotEmpty) {
        body = await _fetchLogoOnce(u, '');
      }
      if (body != null) {
        if (_logoFetchCache.length > 160) _logoFetchCache.clear();
        _logoFetchCache[u] = body;
        _logoFetchFailUntil.remove(u);
        unawaited(_logoToDisk(u, body));
      } else {
        if (_logoFetchFailUntil.length > 256) _logoFetchFailUntil.clear();
        _logoFetchFailUntil[u] =
            DateTime.now().add(const Duration(seconds: 60));
      }
      return body;
    } finally {
      _logoFetchRelease();
      _logoFetchInFlight.remove(u);
    }
  }();
}

// ---------------------------------------------------------- shorts 86
// Javtiful reel: browse/search listing, stream via old ticket POST
// (javtiful.com/video/<id>/playback), fallback = generic raceResolve.

/// Javtiful Shorts from the site's own Shorts JSON API (same as the
/// old Onair 2.0 hub): /shorts/feed (shuffled feed, cursor paging) and
/// /shorts/api/actresses/<slug>?page=N (actress profile). The old
/// version scraped the normal video listing, so full-length videos
/// showed up as "shorts". Failure returns [] (honest Retry), never
/// catalogue posters.
String _shCursor = '';
String _shFeed = '';

Future<Map<String, dynamic>?> _shortsJson(String url, int sec) async {
  try {
    // Hard cap: adultGet runs native (timeoutSec+10) THEN a Dart
    // fallback, so one profile page could hang >60s and the
    // caller retry doubled it — the infinite profile spinner.
    // Bound the whole call; a timeout is an honest null (retry /
    // Retry button), never a forever spinner.
    final AdultFetchResult r = await adultGet(url,
        timeoutSec: sec > 8 ? 8 : sec,
        referer: 'https://javtiful.com/shorts',
        headers: const <String, String>{
          'Accept': 'application/json, text/plain, */*',
          'X-Requested-With': 'XMLHttpRequest',
        }).timeout(Duration(seconds: sec < 14 ? sec : 14),
            onTimeout: () => AdultFetchResult(0, '', ''));
    if (!r.ok) return null;
    String t = r.body.trim();
    final int a = t.indexOf('{');
    final int b = t.lastIndexOf('}');
    if (a < 0 || b <= a) return null;
    t = t.substring(a, b + 1);
    final dynamic d = jsonDecode(t);
    return d is Map<String, dynamic> ? d : null;
  } catch (e) {
    if (kDebugMode) debugPrint('shorts json failed: $e');
    return null;
  }
}

String _shAbs(dynamic v) => _abs('https://javtiful.com/', '${v ?? ''}');

int _shInt(dynamic v) {
  if (v == null) return 0;
  if (v is num) return v.round();
  final RegExpMatch? m =
      RegExp(r'([\d.,]+)\s*([KMB])?', caseSensitive: false)
          .firstMatch('$v');
  if (m == null) return 0;
  final double n = double.tryParse(m.group(1)!.replaceAll(',', '')) ?? 0;
  final String u = (m.group(2) ?? '').toUpperCase();
  final double mul = u == 'K' ? 1e3 : u == 'M' ? 1e6 : u == 'B' ? 1e9 : 1;
  return (n * mul).round();
}

String _shSlugName(String slug) => Uri.decodeComponent(slug)
    .replaceAll(RegExp(r'[-_]+'), ' ')
    .trim()
    .split(' ')
    .map((String w) =>
        w.isEmpty ? w : w[0].toUpperCase() + w.substring(1))
    .join(' ');

JavItem? _shortFromApi(dynamic raw, String actressSlug) {
  if (raw is! Map) return null;
  final Map<dynamic, dynamic> it = raw;
  final String uid = '${it['uid'] ?? it['id'] ?? ''}';
  String media = _shAbs(it['media']);
  if (media.isEmpty && RegExp(r'^[0-9a-f]{32}$').hasMatch(uid)) {
    media = 'https://shorts.avtik.com/shorts/playback/$uid/v1/v720.m3u8';
  }
  String slug = actressSlug;
  String name = '';
  String avatar = '';
  final dynamic act = it['actress'];
  if (act is Map) {
    final RegExpMatch? m = RegExp(r'actress/(?:shorts/)?([^/?#]+)')
        .firstMatch('${act['url'] ?? ''}');
    final String fromUrl = m == null ? '' : m.group(1)!;
    final String handle = '${act['handle'] ?? ''}'.replaceFirst('@', '');
    if (fromUrl.isNotEmpty) {
      slug = Uri.decodeComponent(fromUrl);
    } else if (handle.isNotEmpty) {
      slug = handle;
    }
    name = '${act['name'] ?? ''}'.trim();
    final dynamic av = act['avatar'] ?? act['avatar_url'] ?? act['image'];
    avatar = av is Map
        ? _shAbs(av['url'] ?? av['src'] ?? av['href'])
        : _shAbs(av);
  }
  if (name.isEmpty && slug.isNotEmpty) name = _shSlugName(slug);
  String shUrl(dynamic v) {
    if (v is Map) {
      return _shAbs(v['url'] ?? v['src'] ?? v['href'] ?? v['image']);
    }
    return _shAbs(v);
  }

  String poster = shUrl(it['poster'] ??
      it['thumbnail'] ??
      it['thumb'] ??
      it['cover'] ??
      it['preview'] ??
      it['image'] ??
      it['thumbnail_url'] ??
      it['poster_url'] ??
      it['cover_url']);
  if (poster.isEmpty) poster = avatar;
  // shorts.avtik.com cover.jpg answers 403 direct (verified live
  // 2026-12-25, browser UA + Referer too, ~3.5 s to fail) while
  // the Worker /img proxy returns the same cover 200: seat the
  // proxy URL so the thumb paints first-try instead of after a
  // dead direct attempt. Avatar (javtiful.com) loads direct.
  if (poster.contains('://shorts.avtik.com/')) {
    poster = workerImgProxy(poster);
  }
  // Posterless seats with poster:'' (placeholder UI exists):
  // a poster-field shape change must not zero the source
  // while its streams are real (recheck M3).
  if (media.isEmpty) return null;
  final String capRaw = '${it['caption'] ?? it['title'] ?? ''}'.trim();
  final String cap = capRaw.isEmpty ? 'Short' : capRaw;
  String code = normalizeCode(
      '${it['code'] ?? it['product_code'] ?? it['productCode'] ?? ''}');
  if (code.isEmpty) {
    // Caption code in any separator form (MOON-044 / FC2PPV 123),
    // normalised to the catalogue shape so Shorts, Latest and
    // search show one consistent code for the same video.
    code = codeInText(cap);
  }
  int part = _shInt(it['part'] ?? it['part_number'] ?? it['partNumber']);
  if (part == 0) {
    final RegExpMatch? pm =
        RegExp(r'\bPart\s*#?\s*(\d{1,3})\b', caseSensitive: false)
            .firstMatch(cap);
    if (pm != null) part = int.tryParse(pm.group(1)!) ?? 0;
  }
  // One label everywhere: "CODE Name Part N" (old hub). Ends with a
  // two-word name when there is no part, so actressOfTitle() finds it.
  final String label = <String>[
    if (code.isNotEmpty) code,
    if (name.isNotEmpty) name,
    if (part > 0) 'Part $part',
  ].join(' ');
  final String title = label.isNotEmpty
      ? label
      : cap.replaceAll(RegExp(r'#\S+'), '').replaceAll(RegExp(r'\s+'), ' ').trim();
  final String key = uid.isNotEmpty ? uid : media;
  final String url = 'https://javtiful.com/shorts/$key';
  final JavItem out = JavItem(
    code: code,
    site: 'javtiful',
    title: title.isEmpty ? 'Short' : title,
    poster: poster,
    url: url,
    siteName: 'Javtiful',
    sources: <JavSource>[JavSource('javtiful', url, 1)],
    durationSec: _shInt(it['duration'] ?? it['duration_seconds']) != 0
        ? _shInt(it['duration'] ?? it['duration_seconds'])
        : _durationOf('${it['duration'] ?? ''}'),
    views: _shInt(it['views'] ?? it['view_count'] ?? it['views_count']),
  );
  out.shortMedia = media;
  out.actSlug = slug;
  out.actName = name;
  out.actAvatar = avatar;
  // Keep the real caption + hashtags through fetch (old reel
  // expand); tags come from the API field and/or #tags in caption.
  out.shortCaption =
      capRaw.replaceAll(RegExp(r'\s+'), ' ').trim();
  final Set<String> tagSeen = <String>{};
  void addTag(String t) {
    final String clean = t
        .replaceFirst(RegExp(r'^#+'), '')
        .replaceAll(RegExp(r'[^\p{L}\p{N}_-]+$', unicode: true), '')
        .trim();
    if (clean.isNotEmpty && tagSeen.add(clean.toLowerCase())) {
      out.shortTags.add(clean);
    }
  }

  final dynamic rawTags = it['tags'] ?? it['hashtags'] ?? it['tag'];
  if (rawTags is List) {
    for (final dynamic t in rawTags) {
      if (t is Map) {
        addTag('${t['name'] ?? t['slug'] ?? t['tag'] ?? ''}');
      } else {
        addTag('$t');
      }
    }
  } else if (rawTags is String) {
    for (final String t in rawTags.split(RegExp(r'[\s,]+'))) {
      addTag(t);
    }
  }
  for (final RegExpMatch m
      in RegExp(r'#([^\s#]+)').allMatches(capRaw)) {
    addTag(m.group(1)!);
  }
  if (out.shortTags.length > 12) {
    out.shortTags = out.shortTags.sublist(0, 12);
  }
  out.likes = _shInt(
      it['likes'] ?? it['like_count'] ?? it['likes_count'] ?? it['likeCount']);
  final dynamic cm = it['comments'] ?? it['comment_count'] ?? it['comments_count'];
  out.comments = cm is List ? cm.length : _shInt(cm);
  return out;
}

String _shActressSlug(String name) => name
    .trim()
    .toLowerCase()
    .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
    .replaceAll(RegExp(r'^-+|-+$'), '');

/// [sort] is the actress-profile order (latest|popular) sent to
/// the API — Popular refetches `sort=popular`, never a local
/// re-sort of loaded pages. [onTotal] receives her real API total
/// when the payload carries one (0/absent = unknown, caller shows
/// the honest loaded count instead of a fake growing N+).
Future<List<JavItem>> fetchJavShorts(
        {String actress = '',
        int page = 1,
        String sort = 'latest',
        void Function(int total)? onTotal,
        void Function(String name, String avatar)? onActress}) =>
    _timedPage(
        'shorts',
        () => _fetchJavShorts(
            actress: actress,
            page: page,
            sort: sort,
            onTotal: onTotal,
            onActress: onActress));

Future<List<JavItem>> _fetchJavShorts(
    {required String actress,
    required int page,
    required String sort,
    void Function(int total)? onTotal,
    void Function(String name, String avatar)? onActress}) async {
  final List<dynamic> raw = <dynamic>[];
  String slug = '';
  String profileName = '';
  String profileAvatar = '';
  final String sortQ = sort == 'popular' ? 'popular' : 'latest';
  if (actress.trim().isNotEmpty) {
    slug = _shActressSlug(actress);
    if (slug.isEmpty) return <JavItem>[];
    Future<Map<String, dynamic>?> actressPage(String s) => _shortsJson(
        'https://javtiful.com/shorts/api/actresses/'
        '${Uri.encodeComponent(slug)}?page=$page&sort=$s',
        page == 1 ? 25 : 18);
    Map<String, dynamic>? d = await actressPage(sortQ);
    dynamic data = d == null ? null : d['data'];
    dynamic listing = data is Map ? data['listing'] : null;
    dynamic items = listing is Map ? listing['items'] : null;
    // One bounded retry on transport failure (null), not on a
    // real empty listing — profile must resolve or fail honestly.
    if (d == null) {
      d = await actressPage(sortQ);
      data = d == null ? null : d['data'];
      listing = data is Map ? data['listing'] : null;
      items = listing is Map ? listing['items'] : null;
    }
    // Old fallback: a rejected sort retries latest, then the
    // no-query actress URL shape is left to the caller's retry.
    if (page == 1 && (items is! List || items.isEmpty) && sortQ != 'latest') {
      d = await actressPage('latest');
      data = d == null ? null : d['data'];
      listing = data is Map ? data['listing'] : null;
      items = listing is Map ? listing['items'] : null;
    }
    if (items is List) raw.addAll(items);
    // Profile payload carries her real avatar/name at
    // data.actress (items themselves have NO actress/media):
    // surface it so the profile header + grid-tap reel chip show
    // her photo, not a letter. Items are stamped below.
    final dynamic act0 = data is Map ? data['actress'] : null;
    if (act0 is Map) {
      final String aName = '${act0['name'] ?? ''}'.trim();
      final String aAvatar =
          _shAbs(act0['avatar'] ?? act0['avatar_url'] ?? act0['image']);
      if (aName.isNotEmpty) profileName = aName;
      if (aAvatar.isNotEmpty) profileAvatar = aAvatar;
      if (onActress != null && (aName.isNotEmpty || aAvatar.isNotEmpty)) {
        onActress(aName, aAvatar);
      }
    }
    if (onTotal != null) {
      final dynamic act = data is Map ? data['actress'] : null;
      int total = 0;
      for (final dynamic src in <dynamic>[listing, data, act, d]) {
        if (src is! Map) continue;
        total = _shInt(src['total'] ??
            src['total_items'] ??
            src['totalItems'] ??
            src['total_count'] ??
            src['count'] ??
            src['shorts_count'] ??
            src['shortsCount'] ??
            src['total_shorts'] ??
            src['shorts_total']);
        if (total > 0) break;
      }
      if (total > 0) onTotal(total);
    }
  } else {
    Map<String, dynamic>? f;
    if (page > 1 && _shCursor.isNotEmpty) {
      f = await _shortsJson(
          'https://javtiful.com/shorts/feed?cursor='
          '${Uri.encodeComponent(_shCursor)}&feed='
          '${Uri.encodeComponent(_shFeed)}',
          9);
    }
    bool ok(Map<String, dynamic>? m) =>
        m != null && m['items'] is List && (m['items'] as List).isNotEmpty;
    // The cursor is cookie-bound and often answers 409 in the app:
    // restart the shuffled feed instead (callers dedupe by URL).
    if (!ok(f)) f = await _shortsJson('https://javtiful.com/shorts/feed', 25);
    if (!ok(f)) f = await _shortsJson('https://javtiful.com/shorts/feed/', 20);
    if (ok(f)) {
      _shCursor = '${f!['cursor'] ?? ''}';
      _shFeed = '${f['feed'] ?? ''}';
      raw.addAll(f['items'] as List);
    }
  }
  final Set<String> seen = <String>{};
  final List<JavItem> out = <JavItem>[];
  for (final dynamic r in raw) {
    final JavItem? it = _shortFromApi(r, slug);
    if (it == null) continue;
    // Actress-profile items have no per-item actress: stamp the
    // profile name/avatar so the reel chip/profile show her photo.
    if (slug.isNotEmpty) {
      if (it.actName.isEmpty && profileName.isNotEmpty) {
        it.actName = profileName;
      }
      if (it.actAvatar.isEmpty && profileAvatar.isNotEmpty) {
        it.actAvatar = profileAvatar;
      }
      if (it.actSlug.isEmpty) it.actSlug = slug;
    }
    if (seen.add(it.url)) out.add(it);
  }
  return out;
}


/// JavTrailers Shorts (javtrailers.com/shorts, Ruposh
/// 2026-12-27): random user uploads mixed into JAV Shorts.
/// Live evidence 2026-12-27 (VM, app UA): plain fetch of
/// /shorts, www/shorts, / and /shorts/feed all answer
/// Cloudflare 403 "Just a moment..." (Cf-Mitigated:
/// challenge), so the raw page can never seat a short from
/// a cookieless client and the feed markup stays UNVERIFIED
/// live. The only honest route is the phone's hidden
/// WebView (same jar/UA as Verify): it stamps every mounted
/// upload (stream + poster + @handle + avatar + LIVE +
/// quality) and hooks fetch/XHR + resource timing, because
/// an MSE player exposes only a blob: currentSrc and the
/// real manifest/mp4 then exists solely in the feed API
/// response / network entries — the old stamp script read
/// <video> src only, skipped blob:, scrolled every
/// scrollable element (snap feed snaps back), gave up
/// after 1 stamped short, and every caller (hub, reel,
/// grow, search) spawned its own hidden job into the
/// max-3 queue with an 11 s cap, so the jobs starved each
/// other and zero JavTrailers shorts landed (Ruposh phone
/// 2026-12-27 17:16). Now: one shared in-flight job per
/// page, a short success/failure cache, a background-lane
/// budget the queue can actually serve (per-source repaint
/// in adult.dart means nothing else waits on it), raw
/// /shorts + /api/shorts legs in parallel as a fast path
/// when the jar already holds clearance, and one
/// alternate-host hidden retry when the first render
/// fails fast (first pass can mint the clearance cookie).
/// No stream = no card, never a fake short.
final Map<int, Future<List<JavItem>>> _trailerShortsFlight =
    <int, Future<List<JavItem>>>{};
final Map<int, (List<JavItem>, int)> _trailerShortsCache =
    <int, (List<JavItem>, int)>{};

Future<List<JavItem>> fetchTrailerShorts(
    {int page = 1, int timeoutSec = 12, bool hidden = true}) {
  if (!hidden) {
    return _fetchTrailerShortsNow(page, timeoutSec, false);
  }
  final int now = DateTime.now().millisecondsSinceEpoch;
  final (List<JavItem>, int)? cached = _trailerShortsCache[page];
  if (cached != null) {
    final int age = now - cached.$2;
    // Success stays fresh 90 s (hub + reel + search share
    // one render); failure only 10 s so a Verify / network
    // recovery is retried promptly, not hammered per build.
    if (cached.$1.isNotEmpty ? age < 90000 : age < 10000) {
      return Future<List<JavItem>>.value(cached.$1);
    }
  }
  return _trailerShortsFlight[page] ??=
      _fetchTrailerShortsNow(page, timeoutSec, true).then(
    (List<JavItem> items) {
      // Page>1 (reel grow) is never cached: the feed is
      // random, and a cached page would dedupe to an
      // empty segment and end the grow early.
      if (page <= 1) {
        _trailerShortsCache[page] =
            (items, DateTime.now().millisecondsSinceEpoch);
      }
      return items;
    },
  ).whenComplete(() {
    _trailerShortsFlight.remove(page);
  });
}

Future<List<JavItem>> _fetchTrailerShortsNow(
    int page, int timeoutSec, bool hidden) async {
  // Background lane budget: per-source repaint means the
  // hub/reel never wait on this, so give the hidden queue
  // + Cloudflare + Nuxt feed time to actually mount. The
  // old 14 s total (3 s raw + ~11 s hidden, queue wait
  // included) expired in the max-3 hidden queue.
  final int total = hidden
      ? (timeoutSec < 24 ? 24 : timeoutSec)
      : (timeoutSec < 3 ? 3 : timeoutSec);
  final Stopwatch clock = Stopwatch()..start();
  int left() => total - clock.elapsed.inSeconds;
  final List<JavItem> merged = <JavItem>[];
  final Set<String> seenUrls = <String>{};
  void merge(List<JavItem> items) {
    for (final JavItem it in items) {
      if (seenUrls.add(it.url)) merged.add(it);
    }
  }

  try {
    // Raw fast path, both shapes in parallel: the page
    // (SSR/payload streams when clearance is in the jar)
    // and the site's own /api/ lane (known /api/video/<id>
    // shape; /api/shorts seats only if it answers real
    // stream JSON — a 403/404 seats nothing). Parallel so
    // a slow shape never eats the hidden lane's budget.
    final List<String> rawUrls = page <= 1
        ? <String>[
            'https://javtrailers.com/shorts',
            'https://javtrailers.com/api/shorts',
          ]
        : <String>[
            'https://javtrailers.com/shorts?page=$page',
            'https://javtrailers.com/api/shorts?page=$page',
          ];
    final int rawBudget = hidden ? 3 : total;
    final List<AdultFetchResult> raw = await Future.wait(
      rawUrls.map((String u) => adultGet(u,
              timeoutSec: rawBudget,
              referer: 'https://javtrailers.com/shorts',
              headers: const <String, String>{
                'Accept': 'text/html,application/json,*/*',
              })
          .timeout(Duration(seconds: rawBudget + 1),
              onTimeout: () => AdultFetchResult(0, '', u))),
    );
    for (final AdultFetchResult r in raw) {
      if (r.ok && !r.blocked) {
        merge(_trailerShortsIn(r.body, r.url.isEmpty ? rawUrls.first : r.url));
      }
    }
    if (merged.length >= 4 || !hidden) return merged;
    // Hidden lane: stamp script (<4000 chars — the native
    // bridge truncates initJs at 4000, a longer script is
    // a syntax error and stamps nothing). It hooks
    // fetch/XHR (feed API JSON), reads resource timing
    // (MSE manifest), rescues blob: players via card
    // data-* stream attrs, forces muted play so lazy
    // players load their manifest, stamps @handle/avatar/
    // LIVE/quality from the one-video card ancestor, and
    // scrolls only the full-screen snap container.
    const String scrollJs = r'''(function(){try{var D=document,W=window;
function box(){var b=D.getElementById("onaShorts");if(!b&&D.body){b=D.createElement("div");b.id="onaShorts";D.body.appendChild(b);}return b;}
function stamp(s,p,h,a,l,q){if(!s||s.indexOf("blob:")===0||s.indexOf("data:")===0)return;s=s.replace(/[),.;]+$/,"");var seen=W.__onaSeen||" ";if(seen.indexOf(" "+s+" ")>=0)return;W.__onaSeen=seen+s+" ";W.__onaN=(W.__onaN||0)+1;var b=box();if(!b)return;var d=D.createElement("div");d.textContent="ONA|"+s+"|"+(p||"")+"|"+(h||"")+"|"+(a||"")+"|"+(l?1:0)+"|"+(q||"");b.appendChild(d);}
function scan(t){if(!t||t.length>2000000)return;var m=t.match(/https?:\/\/[^\s"'<>\\]+?\.(?:mp4|m3u8|webm|m4v)(?:\?[^\s"'<>]*)?/gi)||[];for(var i=0;i<m.length;i++)stamp(m[i]);var j=t.match(/https?:\/\/media\.javtrailers\.com\/[^\s"'<>\\]+/gi)||[];for(var k=0;k<j.length;k++)stamp(j[k]);}
if(!W.__onaHook){W.__onaHook=1;
try{var of=W.fetch;if(of)W.fetch=function(){var r=of.apply(this,arguments);try{r.then(function(res){try{res.clone().text().then(scan).catch(function(){});}catch(e){}}).catch(function(){});}catch(e){}return r;};}catch(e){}
try{var os=XMLHttpRequest.prototype.send;XMLHttpRequest.prototype.send=function(){var x=this;x.addEventListener("load",function(){try{scan(x.responseText);}catch(e){}});return os.apply(this,arguments);};}catch(e){}}
var btns=D.querySelectorAll("button,a");
for(var bi=0;bi<btns.length;bi++){var bt=(btns[bi].textContent||"").trim();if(bt.length<40&&/^(enter|agree|accept|continue|i am 18\+?|i'm 18\+?|yes,? i am.*)$/i.test(bt)){btns[bi].click();break;}}
var vs=D.querySelectorAll("video");
for(var i=0;i<vs.length;i++){var v=vs[i];
try{v.muted=true;v.preload="auto";}catch(e){}
var s=v.currentSrc||v.src||"";
if(!s||s.indexOf("blob:")===0){var so=v.querySelector("source");s=(so&&(so.src||so.getAttribute("src")))||"";}
var attrs=["data-src","data-video","data-hls","data-stream"];
for(var ai=0;(!s||s.indexOf("blob:")===0)&&ai<attrs.length;ai++)s=v.getAttribute(attrs[ai])||"";
var card=v,p=v;
for(var d=0;d<8;d++){p=p.parentElement;if(!p)break;if(p.querySelectorAll("video").length>1)break;card=p;}
if(!s||s.indexOf("blob:")===0){for(var aj=0;aj<attrs.length;aj++){s=card.getAttribute&&card.getAttribute(attrs[aj])||"";if(s)break;}}
var poster=v.poster||"",handle="",avatar="",live=0,q="";
var ct=(card.textContent||"").slice(0,2000);
var hm=ct.match(/@[A-Za-z0-9][A-Za-z0-9_.\-]{1,39}/);if(hm)handle=hm[0].slice(1);
if(/\bLIVE\b/.test(ct)||card.querySelector("[class*=live i]"))live=1;
var qm=ct.match(/\b(2160|1440|1080|720|576|480|360)p\b/);if(qm)q=qm[1]+"p";
var imgs=card.querySelectorAll("img");
for(var k=0;k<imgs.length;k++){var iu=imgs[k].currentSrc||imgs[k].src||imgs[k].getAttribute("data-src")||"";if(!iu||iu.indexOf("data:")===0)continue;var il=iu.toLowerCase();if(il.indexOf("avatar")>=0||il.indexOf("profile")>=0||il.indexOf("/users/")>=0||il.indexOf("/user/")>=0){if(!avatar)avatar=iu;}else if(!poster)poster=iu;}
if(s&&s.indexOf("blob:")!==0)stamp(s,poster,handle,avatar,live,q);
else{try{var pr=v.play();if(pr&&pr.catch)pr.catch(function(){});}catch(e){}}}
try{var rs=performance.getEntriesByType("resource");for(var ri=0;ri<rs.length;ri++){var rn=rs[ri].name||"";if(/\.(mp4|m3u8)(\?|$)/i.test(rn)||rn.indexOf("media.javtrailers.com")>=0)stamp(rn);}}catch(e){}
var n=W.__onaN||0,prev=W.__onaPrev;
if(prev===n)W.__onaStable=(W.__onaStable||0)+1;else W.__onaStable=0;
W.__onaPrev=n;
var b2=box();
if(b2&&(n>=8||(n>=3&&W.__onaStable>=3)||(n>=1&&W.__onaStable>=6)||(n===0&&vs.length>=3&&W.__onaStable>=8)))b2.setAttribute("data-ready","onaShortsReady");
var best=null,bh=0,all=D.querySelectorAll("*");
for(var j=0;j<all.length;j++){var e=all[j];if(e.scrollHeight>e.clientHeight+200&&e.clientHeight>W.innerHeight*0.7&&e.clientHeight>bh){bh=e.clientHeight;best=e;}}
if(best)best.scrollTop+=best.clientHeight;else W.scrollBy(0,W.innerHeight);
}catch(e){}})()''';
    // Page>1 is a random feed, not a stable page shape:
    // the plain /shorts render is the grow fallback, and
    // caller-side url dedupe keeps the reel fresh-only.
    final List<String> hiddenUrls = page <= 1
        ? <String>[
            'https://javtrailers.com/shorts',
            'https://www.javtrailers.com/shorts',
          ]
        : <String>[
            'https://javtrailers.com/shorts?page=$page',
            'https://javtrailers.com/shorts',
          ];
    for (final String url in hiddenUrls) {
      if (merged.length >= 4 || left() < 6) break;
      final int attemptStart = clock.elapsed.inSeconds;
      final int cap = left();
      // Native run limit 16 s + queue allowance: the job
      // must not expire in the hidden queue while Dart
      // still waits, and Dart's cap covers queue + run.
      final String? rendered = await nativeHiddenPage(url,
              waitFor: 'onaShortsReady',
              timeoutSec: cap - 5 > 16 ? 16 : cap - 5,
              queueSec: 10,
              initJs: scrollJs)
          .timeout(Duration(seconds: cap), onTimeout: () => null);
      if (rendered != null) merge(_trailerShortsIn(rendered, url));
      // A slow first render already spent the budget on
      // queue/Cloudflare/feed-mount; only a fast failure
      // earns the alternate-host retry (clearance cookie
      // from pass one can let pass two straight in).
      if (clock.elapsed.inSeconds - attemptStart > 10) break;
    }
  } catch (e) {
    if (kDebugMode) debugPrint('trailer shorts failed: $e');
  }
  return merged.take(30).toList();
}

List<JavItem> _trailerShortsIn(String html, String pageUrl) {
  if (html.isEmpty) return <JavItem>[];
  final String body = _trailerUnescape(html);
  String absUrl(String u) {
    final String t = u.trim();
    if (t.startsWith('//')) return 'https:$t';
    if (t.startsWith('/')) return Uri.parse(pageUrl).resolve(t).toString();
    return t;
  }

  // Same file at several qualities / extensions = one
  // short, highest wins: identity strips the quality
  // token and media extension, never the file id.
  String ident(String u) => u
      .toLowerCase()
      .split('?')
      .first
      .replaceAllMapped(
          RegExp(
              r'([_\-/])(?:2160|1440|1080|720|576|480|360|240)p?(?=[_\-./])'),
          (Match m) => m.group(1)!)
      .replaceAll(RegExp(r'\.(mp4|m3u8|webm|m4v)$'), '');

  final Map<String, JavItem> byIdent = <String, JavItem>{};
  final List<String> order = <String>[];
  // Idents seated from an exact stamp: a generic-context
  // sighting must not flip their LIVE flag or quality
  // label with a neighbour card's badge (compact payloads
  // put another upload's isLive within the tight window).
  final Set<String> stampedIds = <String>{};
  void seat(String rawUrl,
      {String poster = '',
      String handle = '',
      String avatar = '',
      bool live = false,
      int quality = 0,
      String title = '',
      bool stamped = false}) {
    if (order.length >= 30 && !byIdent.containsKey(ident(absUrl(rawUrl)))) {
      return;
    }
    final String url = absUrl(rawUrl);
    final String low = url.toLowerCase();
    if (!low.startsWith('http') ||
        low.contains('blob:') ||
        RegExp(r'\.(jpg|jpeg|png|webp|avif|gif|svg|ico)(\?|$)')
            .hasMatch(low) ||
        low.contains('thumb') ||
        low.contains('poster') ||
        low.contains('sprite') ||
        low.contains('storyboard') ||
        low.contains('banner') ||
        isAdStreamUrl(url, allowPreview: true)) {
      return;
    }
    String cleanImg(String u) {
      if (u.isEmpty) return '';
      final String a = absUrl(u);
      final String l = a.toLowerCase();
      if (l.contains('logo') ||
          l.contains('icon') ||
          l.contains('sprite') ||
          l.contains('banner') ||
          isAdStreamUrl(a, allowPreview: true)) {
        return '';
      }
      return a;
    }

    poster = cleanImg(poster);
    avatar = cleanImg(avatar);
    if (poster.isEmpty) poster = avatar;
    handle = handle.replaceFirst('@', '').trim();
    if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.\-]{1,39}$').hasMatch(handle) ||
        RegExp(r'^(javtrailers|support|admin)$', caseSensitive: false)
            .hasMatch(handle)) {
      handle = '';
    }
    final int q = quality > 0 ? quality : _qualityOf(url);
    final String id = ident(url);
    final JavItem? prev = byIdent[id];
    if (prev != null) {
      // Quality variant / second sighting of a seated
      // short: keep the highest stream, fill missing
      // poster/handle/avatar/title, LIVE is sticky.
      if (q > _qualityOf(prev.shortMedia)) {
        prev.shortMedia = url;
        if (q > 0 && (stamped || !stampedIds.contains(id))) {
          prev.shortQuality = '${q}p';
        }
      }
      if (prev.poster.isEmpty && poster.isNotEmpty) prev.poster = poster;
      if (prev.actAvatar.isEmpty && avatar.isNotEmpty) {
        prev.actAvatar = avatar;
      }
      if (prev.actSlug.isEmpty && handle.isNotEmpty) {
        prev.actSlug = handle;
        prev.actName = handle;
      }
      // JavItem.title/code are final: a later caption
      // fills shortCaption only, never rewrites the card.
      if (title.isNotEmpty && prev.shortCaption.isEmpty) {
        prev.shortCaption = title;
      }
      if (live && (stamped || !stampedIds.contains(id))) {
        prev.shortLive = true;
      }
      if (stamped) stampedIds.add(id);
      return;
    }
    final String slug =
        '${id.split('/').last}-${id.hashCode.abs()}';
    final String shownTitle = title.isNotEmpty
        ? title
        : handle.isNotEmpty
            ? '@$handle'
            : 'JavTrailers Short';
    final JavItem out = JavItem(
      code: codeInText(shownTitle),
      site: 'javtrailers',
      title: shownTitle,
      poster: poster,
      url: 'https://javtrailers.com/shorts#$slug',
      siteName: 'JavTrailers',
      sources: <JavSource>[
        JavSource('javtrailers', 'https://javtrailers.com/shorts', 1)
      ],
    );
    out.shortMedia = url;
    out.actSlug = handle;
    out.actName = handle;
    out.actAvatar = avatar;
    out.shortLive = live;
    if (q > 0) out.shortQuality = '${q}p';
    out.shortCaption = shownTitle.startsWith('@') ||
            shownTitle == 'JavTrailers Short'
        ? ''
        : shownTitle;
    byIdent[id] = out;
    order.add(id);
    if (stamped) stampedIds.add(id);
  }

  // 1) Structured stamps from the hidden render: exact
  // stream|poster|handle|avatar|LIVE|quality per card,
  // no nearest-context guessing.
  for (final RegExpMatch m in RegExp(
          r'ONA\|([^|\s<>"]+)\|([^|\s<>"]*)\|([^|\s<>"]*)\|([^|\s<>"]*)\|([01])\|(\d{3,4}p)?')
      .allMatches(body)) {
    seat(m.group(1) ?? '',
        poster: m.group(2) ?? '',
        handle: m.group(3) ?? '',
        avatar: m.group(4) ?? '',
        live: m.group(5) == '1',
        quality:
            int.tryParse((m.group(6) ?? '').replaceAll('p', '')) ?? 0,
        stamped: true);
  }

  // Generic scans run on the body with stamped lines
  // blanked (offsets preserved): the stream regex would
  // otherwise swallow "stream|poster|handle|..." whole
  // and seat a bogus duplicate card per stamp.
  final String scanBody = body.replaceAllMapped(
      RegExp(r'ONA\|[^\s<>"]+'),
      (Match m) => ' ' * (m.end - m.start));
  // Nearest-context fields for a stream at [centre] in
  // [ctx]: uploader handle, avatar, poster, LIVE,
  // quality label, caption title (raw SSR / payload /
  // API JSON shapes).
  final RegExp imgRe = RegExp(
      r'''(?:https?:)?//[^\s"'<>\\]+?\.(?:jpg|jpeg|png|webp|avif)(?:\?[^\s"'<>\\]*)?|/[^\s"'<>\\]+?\.(?:jpg|jpeg|png|webp|avif)(?:\?[^\s"'<>\\]*)?''',
      caseSensitive: false);
  void seatCtx(String url, int start, int end) {
    final int from = start - 1400 < 0 ? 0 : start - 1400;
    final int to =
        end + 1400 > scanBody.length ? scanBody.length : end + 1400;
    final String ctx = scanBody.substring(from, to);
    final int centre = start - from;
    String handle = '';
    int handleDist = 1 << 30;
    for (final RegExp re in <RegExp>[
      RegExp(r'@([A-Za-z0-9][A-Za-z0-9_.\-]{1,39})'),
      RegExp(
          r'''"(?:username|user_name|handle|uploader|uploaderName|creator|author)"\s*:\s*"@?([A-Za-z0-9][A-Za-z0-9_.\-]{1,39})"''',
          caseSensitive: false),
    ]) {
      for (final RegExpMatch hm in re.allMatches(ctx)) {
        final int dist = (hm.start - centre).abs();
        if (dist < handleDist) {
          handleDist = dist;
          handle = hm.group(1) ?? '';
        }
      }
    }
    String nearestImg(bool wantAvatar) {
      String best = '';
      int bestDist = 1 << 30;
      for (final RegExpMatch m in imgRe.allMatches(ctx)) {
        final String u = absUrl(m.group(0) ?? '');
        final String low = u.toLowerCase();
        final bool isAvatar = low.contains('avatar') ||
            low.contains('profile') ||
            low.contains('/users/') ||
            low.contains('/user/');
        if (wantAvatar != isAvatar) continue;
        final int dist = (m.start - centre).abs();
        if (dist > 700) continue;
        if (dist < bestDist) {
          bestDist = dist;
          best = u;
        }
      }
      return best;
    }

    final String tight = ctx.substring(
        centre - 400 < 0 ? 0 : centre - 400,
        centre + 400 > ctx.length ? ctx.length : centre + 400);
    int quality = _qualityOf(url);
    if (quality == 0) {
      final RegExpMatch? qm =
          RegExp(r'\b(2160|1440|1080|720|576|480|360)p\b')
              .firstMatch(tight);
      if (qm != null) quality = int.tryParse(qm.group(1)!) ?? 0;
    }
    final bool live = RegExp(
            r'''>\s*LIVE\s*<|"is_live"\s*:\s*true|"isLive"\s*:\s*true|"live"\s*:\s*true|"liveStatus"\s*:\s*"live"|live[-_ ]?badge|badge[-_ ]?live''',
            caseSensitive: false)
        .hasMatch(tight);
    String title = '';
    final RegExpMatch? tm = RegExp(
            r'''"(?:title|caption)"\s*:\s*"([^"]{3,140})"''',
            caseSensitive: false)
        .firstMatch(ctx);
    if (tm != null) title = _stripTags(tm.group(1) ?? '');
    seat(url,
        poster: nearestImg(false),
        handle: handle,
        avatar: nearestImg(true),
        live: live,
        quality: quality,
        title: title);
  }

  // 2) Every real stream URL in the page/payload/API
  // answer (absolute, protocol-relative, root-relative).
  final RegExp streamRe = RegExp(
      r'''(?:https?:)?//[^\s"'<>|\\]+?\.(?:mp4|m3u8|webm|m4v)(?:\?[^\s"'<>|\\]*)?|/[^\s"'<>|\\]+?\.(?:mp4|m3u8|webm|m4v)(?:\?[^\s"'<>|\\]*)?''',
      caseSensitive: false);
  for (final RegExpMatch m in streamRe.allMatches(body)) {
    seatCtx(m.group(0) ?? '', m.start, m.end);
  }

  // 3) Extensionless streams: JSON media fields and the
  // site's media host (media.javtrailers.com, known from
  // public userscripts). Apex page URLs (/video/<id>,
  // /shorts) never seat — only a media host or a
  // /shorts/ /media/ path is a stream, never a guess.
  for (final RegExpMatch m in RegExp(
          r'''"(?:videoUrl|video_url|streamUrl|stream_url|playbackUrl|mediaUrl|hls|trailerG|file|src|stream|video)"\s*:\s*"((?:https?:)?//[^"]+|/[^"]+)"''',
          caseSensitive: false)
      .allMatches(scanBody)) {
    final String u = absUrl(m.group(1) ?? '');
    final Uri? uri = Uri.tryParse(u);
    if (uri == null) continue;
    final String host = uri.host.toLowerCase();
    final String path = uri.path.toLowerCase();
    if (!(host.contains('javtrailers') && host != 'javtrailers.com' ||
        path.contains('/shorts/') ||
        path.contains('/media/'))) {
      continue;
    }
    seatCtx(u, m.start, m.end);
  }
  for (final RegExpMatch m in RegExp(
          r'''(?:https?:)?//media\.javtrailers\.com/[^\s"'<>|\\]+''',
          caseSensitive: false)
      .allMatches(scanBody)) {
    seatCtx((m.group(0) ?? '').replaceAll(RegExp(r'[),.;]+$'), ''),
        m.start, m.end);
  }
  return <JavItem>[for (final String id in order) byIdent[id]!];
}


/// RedGIFs JAV niche shorts (Ruposh 2026-12-27): ONLY
/// redgifs.com/niches/jav-japanese-adult-video, nothing else
/// from RedGIFs — no trending/search/other niche ever enters
/// JAV Shorts. Official niche API shape
/// (/v2/niches/{id}/gifs, temporary token like Wetreel);
/// highest rendition (hd) seats, sd only when hd is absent,
/// no poster/id/stream = no card.
Future<List<JavItem>> fetchRedgifsJavShorts(
    {int page = 1, int timeoutSec = 12, String order = 'hot'}) async {
  const String niche = 'jav-japanese-adult-video';
  // Niche order is hot|new|best|top|latest — NOT 'trending'
  // (that is the search order; phone 2026-12-27: niche came
  // back empty every time, so zero RedGIFs shorts landed).
  // Hot first, one 'new' retry on any empty/failed answer.
  final String url = 'https://api.redgifs.com/v2/niches/$niche/gifs'
      '?order=$order&count=30&page=${page < 1 ? 1 : page}';
  // timeoutSec is the TOTAL budget (token + api + 'new'
  // retry): each leg only gets what remains, so this lane
  // can never hold the other shorts sources hostage.
  final Stopwatch clock = Stopwatch()..start();
  final int total = timeoutSec < 3 ? 3 : timeoutSec;
  int left() => total - clock.elapsed.inSeconds;
  int leg(int cap) {
    final int l = left();
    return l < 1 ? 1 : (cap < l ? cap : l);
  }

  Future<List<JavItem>> retryNew() async => order == 'hot' && left() >= 3
      ? fetchRedgifsJavShorts(page: page, timeoutSec: left(), order: 'new')
      : <JavItem>[];
  try {
    AdultFetchResult r = AdultFetchResult(0, '', url);
    for (int attempt = 0; attempt < 2; attempt++) {
      final AdultFetchResult tok = await adultGet(
          'https://api.redgifs.com/v2/auth/temporary',
          timeoutSec: leg(3),
          referer: 'https://www.redgifs.com/');
      String token = '';
      try {
        final dynamic j = jsonDecode(tok.body);
        if (j is Map && j['token'] is String) {
          token = j['token'] as String;
          if (token.contains(RegExp(r'\s'))) token = '';
        }
      } catch (_) {
        token = '';
      }
      r = await adultGet(url,
          timeoutSec: leg(total),
          referer: 'https://www.redgifs.com/niches/$niche',
          headers: <String, String>{
            HttpHeaders.acceptHeader: 'application/json',
            if (token.isNotEmpty)
              HttpHeaders.authorizationHeader: 'Bearer $token',
          });
      if (r.status != 401) break;
    }
    if (r.status != 200) return retryNew();
    final dynamic j = jsonDecode(r.body);
    if (j is! Map) return retryNew();
    // Creator avatars when the reply carries a users list.
    final Map<String, String> avatars = <String, String>{};
    final dynamic users = j['users'];
    if (users is List) {
      for (final dynamic u in users) {
        if (u is! Map) continue;
        final String name = '${u['username'] ?? u['name'] ?? ''}'
            .trim()
            .toLowerCase();
        final String img =
            '${u['profileImageUrl'] ?? u['profileUrl'] ?? u['avatar'] ?? ''}';
        if (name.isNotEmpty && img.startsWith('https://')) {
          avatars[name] = img;
        }
      }
    }
    final dynamic gifs = j['gifs'];
    if (gifs is! List) return retryNew();
    final List<JavItem> out = <JavItem>[];
    final Set<String> seen = <String>{};
    for (final dynamic g in gifs) {
      if (g is! Map) continue;
      // type 2 = still image, never a short.
      if ('${g['type'] ?? ''}' == '2') continue;
      final String id = '${g['id'] ?? ''}'.trim();
      final Map<dynamic, dynamic> urls = g['urls'] is Map
          ? g['urls'] as Map<dynamic, dynamic>
          : <dynamic, dynamic>{};
      final String hd = '${urls['hd'] ?? ''}';
      final String sd = '${urls['sd'] ?? ''}';
      final String stream = hd.startsWith('https://') ? hd : sd;
      final String rawPoster = <Object?>[
          urls['poster'],
          urls['thumbnail'],
          urls['vthumbnail'],
          urls['thumb']
        ].firstWhere((Object? v) => v is String && v.isNotEmpty,
            orElse: () => '') as String;
      // Empty/non-https poster seats as '' (placeholder UI),
      // never drops a real stream (recheck M3).
      final String poster =
          rawPoster.startsWith('https://') ? rawPoster : '';
      if (id.isEmpty ||
          !seen.add(id.toLowerCase()) ||
          !stream.startsWith('https://') ||
          isHardAdStreamUrl(stream)) {
        continue;
      }
      String handle = '${g['userName'] ?? g['username'] ?? ''}'.trim();
      if (handle.startsWith('@')) handle = handle.substring(1);
      String title = '${g['title'] ?? ''}'.trim();
      if (title.isEmpty) title = '${g['description'] ?? ''}'.trim();
      if (title.isEmpty) {
        title = handle.isNotEmpty ? '@$handle' : 'RedGIFs Short';
      }
      final JavItem item = JavItem(
        code: codeInText(title),
        site: 'redgifsjav',
        title: title,
        poster: poster,
        url: 'https://www.redgifs.com/watch/${Uri.encodeComponent(id)}',
        siteName: 'RedGIFs',
        sources: <JavSource>[
          JavSource('redgifsjav',
              'https://www.redgifs.com/niches/$niche', 1)
        ],
        durationSec: _shInt(g['duration']),
        views: _shInt(g['views']),
      );
      item.shortMedia = stream;
      item.actSlug = handle;
      item.actName = handle;
      item.actAvatar = avatars[handle.toLowerCase()] ?? '';
      item.likes = _shInt(g['likes']);
      // Rendition label only: source height can exceed the hd
      // rendition actually seated, never overclaim a p-number.
      item.shortQuality = stream == hd ? 'HD' : 'SD';
      item.shortCaption = title.startsWith('@') ? '' : title;
      final dynamic tags = g['tags'];
      if (tags is List) {
        item.shortTags = <String>[
          for (final dynamic t in tags)
            if (t is Map)
              '${t['name'] ?? ''}'
            else
              '$t',
        ].where((String t) => t.isNotEmpty).take(12).toList();
      }
      out.add(item);
      if (out.length >= 30) break;
    }
    if (out.isEmpty) return retryNew();
    return out;
  } catch (e) {
    if (kDebugMode) debugPrint('redgifs jav shorts failed: $e');
    // Exception paths (token/api throw, bad JSON) get the
    // same one 'new' retry as empty/failed answers.
    return retryNew();
  }
}

Future<AdultServer?> resolveShortStream(JavItem item) async {
  // Real short (Shorts API): the stream is already known, no page
  // scraping and no full-length video fallback.
  if (item.shortMedia.isNotEmpty) {
    // Unprobed v720 was seated yellow and the reel buffered black
    // with no fallback. Probe it; a proven-dead top rung falls to
    // the same uid's v480/v360 playlist (green only on evidence).
    final List<String> rungs = <String>[
      item.shortMedia,
      if (item.shortMedia.contains('v720'))
        item.shortMedia.replaceFirst('v720', 'v480'),
      if (item.shortMedia.contains('v720'))
        item.shortMedia.replaceFirst('v720', 'v360'),
      // JavTrailers highest first: a proven-dead top quality
      // falls to the same file's lower rung, never seats dead.
      if (item.isTrailerShort && item.shortMedia.contains('1080'))
        item.shortMedia.replaceFirst('1080', '720'),
      if (item.isTrailerShort && item.shortMedia.contains('1080'))
        item.shortMedia.replaceFirst('1080', '480'),
      // RedGIFs hd proven dead: same file's sd rung.
      if (item.isRedgifsShort && item.shortMedia.contains('-hd.'))
        item.shortMedia.replaceFirst('-hd.', '-sd.'),
    ];
    for (final String u in rungs) {
      final AdultServer srv = AdultServer(
        site: item.site,
        pageUrl: item.isRedgifsShort ? item.url : item.shortReferer,
        name: '${item.siteName} Short',
        streamUrl: u,
        quality: _qualityOf(u),
        referer: item.shortReferer,
      );
      await probeStream(srv, allowPreview: true);
      if (srv.status == 2) return srv;
      // Unknown (yellow) top rung: seat it now instead of probing
      // every lower rung first and delaying the reel; only a
      // proven-dead rung falls through to v480/v360.
      if (srv.status != 0) return srv;
    }
    return null; // every rung proven dead: honest retry, no black reel
  }
  if (!item.url.contains('/video/')) return null;
  if (item.site == 'javtiful' || item.url.contains('javtiful.com')) {
    final AdultServer? s = await _javtifulStream(item);
    if (s != null) return s;
  }
  final List<AdultServer> servers = await raceResolve(item.sources);
  final List<AdultServer> usable = servers
      .where((AdultServer s) =>
          s.status != 0 && !isHardAdStreamUrl(s.playUrl))
      .toList();
  return usable.isNotEmpty ? usable.first : null;
}

Future<AdultServer?> _javtifulStream(JavItem item,
    {String pageHtml = ''}) async {
  // Detail resolve already fetched this page: refetching it (14 s)
  // + ticket POST (10 s) blew raceResolve's per-source cap and
  // the proven Javtiful row was discarded whole. Reuse the page
  // when the caller has it; Shorts/direct callers still fetch.
  String body = pageHtml;
  if (body.isEmpty) {
    final AdultFetchResult page = await adultGet(item.url, timeoutSec: 14);
    if (!page.ok) return null;
    body = page.body;
  }
  String videoId =
      RegExp(r'''videoId["']?\s*:\s*"?(\d+)''').firstMatch(body)?.group(1) ??
          '';
  if (videoId.isEmpty) {
    videoId =
        RegExp(r'javtiful\.com/(?:[a-z]{2}/)?video/(\d+)')
                .firstMatch(item.url)
                ?.group(1) ??
            '';
  }
  String ticket =
      RegExp(r'''ticket["']?\s*:\s*["']([^"']+)["']''')
              .firstMatch(body)
              ?.group(1) ??
          '';
  if (videoId.isEmpty || ticket.isEmpty) return null;
  for (int attempt = 0; attempt < 2; attempt++) {
    try {
      // Native POST first: ticket is bound to the page session
      // cookie/UA that adultGet (native) just used; a cookieless
      // Dart POST was answered 403/409-forever.
      int statusCode = 0;
      String body = '';
      final Map<dynamic, dynamic>? native = await nativeHttpText(
          'https://javtiful.com/video/$videoId/playback',
          referer: item.url,
          method: 'POST',
          body: 'ticket=${Uri.encodeComponent(ticket)}',
          headers: const <String, String>{
            'Content-Type': 'application/x-www-form-urlencoded',
            'X-Requested-With': 'XMLHttpRequest',
          },
          timeoutSec: 10);
      if (native != null) {
        statusCode = (native['status'] as num).toInt();
        body = '${native['body'] ?? ''}';
      } else {
        final HttpClient client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 10)
          ..userAgent = _ua;
        try {
          final HttpClientRequest req = await client.postUrl(
              Uri.parse('https://javtiful.com/video/$videoId/playback'));
          req.followRedirects = false;
          req.headers.contentType =
              ContentType('application', 'x-www-form-urlencoded');
          req.headers.set(HttpHeaders.refererHeader, item.url);
          req.add(utf8.encode('ticket=${Uri.encodeComponent(ticket)}'));
          final HttpClientResponse res =
              await req.close().timeout(const Duration(seconds: 10));
          statusCode = res.statusCode;
          final List<int> raw = <int>[];
          await for (final List<int> chunk
              in res.timeout(const Duration(seconds: 10))) {
            raw.addAll(chunk);
            if (raw.length > 1024 * 1024) break;
          }
          body = utf8.decode(raw, allowMalformed: true);
        } finally {
          client.close(force: true);
        }
      }
      final dynamic j = jsonDecode(body);
      if (statusCode == 409 && j is Map && j['renewTicket'] != null) {
        ticket = '${j['renewTicket']}';
        continue;
      }
      final List<dynamic> sources =
          (j is Map ? j['sources'] as List<dynamic>? : null) ?? <dynamic>[];
      final List<AdultServer> out = <AdultServer>[];
      for (final dynamic e in sources) {
        if (e is! Map || '${e['src'] ?? ''}'.isEmpty) continue;
        final int h = _asInt(e['size']) > 0
            ? _asInt(e['size'])
            : _qualityOf('${e['label'] ?? ''}');
        final String stream = _abs('https://javtiful.com', '${e['src']}');
        if (!stream.startsWith('https://') || isHardAdStreamUrl(stream)) {
          continue;
        }
        out.add(AdultServer(
          site: 'javtiful',
          pageUrl: item.url,
          name: h > 0 ? 'Javtiful ${h}p' : 'Javtiful',
          streamUrl: stream,
          quality: h,
          uncensored: hasUncensoredMarker('${item.code} ${item.title} ${item.url}'),
        ));
      }
      if (out.isEmpty) return null;
      out.sort((AdultServer a, AdultServer b) =>
          b.quality.compareTo(a.quality));
      // Highest quality stream available first (Ruposh 2026-12-24);
      // probe in that order so a dead top quality falls through to
      // the next server instead of playing dead.
      for (final AdultServer s in out.take(4)) {
        await probeStream(s, allowPreview: true);
        if (s.status != 0) return s;
      }
      return null;
    } catch (e) {
      if (kDebugMode) debugPrint('javtiful playback failed: $e');
      return null;
    }
  }
  return null;
}

// ------------------------------------------------------- exclusive 91
// Old ES_DATA: sport Worker /lg /pb /et /fp (top-4), dedupe by handle.

const String sportWorkerUrl =
    'https://onair-sport-live.tausif01729.workers.dev';

class CreatorItem {
  CreatorItem(this.raw, this.source);
  final Map<String, dynamic> raw;
  final String source; // LeakGallery | PimpBunny | EroThots | Fapello
  String get id => '${raw['id'] ?? ''}';
  String get name => '${raw['name'] ?? raw['handle'] ?? ''}';
  String get handle => '${raw['handle'] ?? ''}';
  String get avatar => '${raw['avatar'] ?? ''}';
  String get cover => '${raw['cover'] ?? ''}';
  String get bio => '${raw['bio'] ?? ''}';
  List<String> get sources => raw['sources'] is List
      ? (raw['sources'] as List<dynamic>).map((dynamic e) => '$e').toList()
      : <String>[source];
  // Cached: the getter rebuilt (copied) every map on every access,
  // and grids read .length + [i] per card — O(n^2) copies per build.
  List<Map<String, dynamic>>? _photosCache;
  List<Map<String, dynamic>>? _videosCache;
  Object? _photosSrc;
  Object? _videosSrc;
  List<Map<String, dynamic>> get photos {
    if (!identical(_photosSrc, raw['photos'])) {
      _photosSrc = raw['photos'];
      _photosCache = _maps(raw['photos']);
    }
    return _photosCache!;
  }

  List<Map<String, dynamic>> get videos {
    if (!identical(_videosSrc, raw['videos'])) {
      _videosSrc = raw['videos'];
      _videosCache = _maps(raw['videos']);
    }
    return _videosCache!;
  }
  static List<Map<String, dynamic>> _maps(dynamic v) => v is List
      ? v
          .whereType<Map<dynamic, dynamic>>()
          .map((Map<dynamic, dynamic> e) => Map<String, dynamic>.from(e))
          .toList()
      : <Map<String, dynamic>>[];
}

/// Direct Exclusive fallback. The sport Worker /lg /pb /et /fp
/// routes answer 404 live (2026-12-24 probe: both Workers), so a
/// Worker-only feed left Exclusive Sluts permanently empty. The
/// Worker is still tried first per source; a source it does not
/// answer is fetched from the website itself (old direct parsers,
/// compact form): discovery page -> creator pages -> photo/video
/// cards. Video rows carry the post/video page URL and resolve
/// in-app on tap (raceResolve), except Fapello whose canonical
/// CDN MP4 is derivable from its thumb. Blocked discovery falls
/// back to the hidden browser (Verify cookies ride along), never
/// to fake creators.
const Set<String> _lgSkip = <String>{
  'trending-medias', 'most-liked', 'random', 'discover', 'search',
  'login', 'register', 'settings', 'upload', 'contact', 'about',
  'terms', 'privacy', 'dmca', 'help', 'blog', 'api', 'models',
  'creators', 'categories', 'tags', 'trending', 'popular',
  'latest', 'videos', 'photos', 'all', 'home', 'index',
  'www.w3.org', 'w3.org', 'schema.org', 'gmpg.org',
};

String _prettyHandle(String h) => h
    .split(RegExp(r'[-_.]+'))
    .where((String w) => w.isNotEmpty)
    .map((String w) => '${w[0].toUpperCase()}${w.substring(1)}')
    .join(' ');

CreatorItem _creator(String source, String handle, String avatar,
        List<Map<String, dynamic>> photos,
        List<Map<String, dynamic>> videos,
        {String name = '', String cover = ''}) =>
    CreatorItem(<String, dynamic>{
      'id': '${source.toLowerCase()}:$handle',
      'name': name.isEmpty ? _prettyHandle(handle) : name,
      'handle': handle,
      'avatar': avatar,
      'cover': cover,
      'photos': photos,
      'videos': videos,
      'sources': <String>[source],
    }, source);

Map<String, dynamic> _media(String t, String u, String th) =>
    <String, dynamic>{'t': t, 'u': u, 'th': th};

/// Discovery HTML: direct, then hidden browser when blocked/empty.
Future<String> _exclusivePage(String url, String waitFor) async {
  final AdultFetchResult r = await adultGet(url, timeoutSec: 18);
  if (r.ok && !r.blocked) return r.body;
  final String? hp =
      await nativeHiddenPage(url, waitFor: waitFor, timeoutSec: 20);
  return hp ?? '';
}

Future<List<CreatorItem>> _lgDirect(String query) async {
  final String slug = query
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  final String disc = slug.isEmpty
      ? 'https://leakgallery.com/most-liked'
      : 'https://leakgallery.com/search/$slug/';
  final String html = await _exclusivePage(disc, 'leakgallery.com/');
  if (html.isEmpty) return <CreatorItem>[];
  final String s =
      html.replaceAll(RegExp(r'https?://(?:www\.)?leakgallery\.com'), '');
  final List<String> handles = <String>[];
  final Set<String> seen = <String>{};
  for (final RegExpMatch m in RegExp(
          r'/([A-Za-z0-9][A-Za-z0-9._-]*)/([A-Za-z0-9][A-Za-z0-9._-]*)(?=[/?#"'
          r"'\s<>]|$)")
      .allMatches(s)) {
    final String un = (m.group(1) ?? '').toLowerCase();
    final String seg = m.group(2) ?? '';
    if (!RegExp(r'[a-z]').hasMatch(un) ||
        _lgSkip.contains(un) ||
        un.contains('.org') ||
        un.contains('.com') ||
        !seen.add(un)) {
      continue;
    }
    if (!RegExp(r'^\d{3,}$').hasMatch(seg) &&
        !RegExp(r'[A-Za-z0-9_-]-\d{3,}$').hasMatch(seg)) {
      continue;
    }
    handles.add(un);
    if (handles.length >= 8) break;
  }
  if (handles.isEmpty && slug.isNotEmpty) handles.add(slug);
  final List<CreatorItem> out = <CreatorItem>[];
  await Future.wait(handles.map((String un) async {
    final List<AdultFetchResult> pages = await Future.wait(
        <Future<AdultFetchResult>>[
      adultGet('https://leakgallery.com/$un/Photos', timeoutSec: 18),
      adultGet('https://leakgallery.com/$un/Videos', timeoutSec: 18),
    ]);
    final String pHtml = pages[0].ok ? pages[0].body : '';
    final String vHtml = pages[1].ok ? pages[1].body : '';
    final List<Map<String, dynamic>> photos = <Map<String, dynamic>>[];
    final Set<String> seenP = <String>{};
    for (final RegExpMatch m in RegExp(
            r'https://cdn\.leakgallery\.com/[^\s"'
            r"'<>]+\.(?:jpg|jpeg|png|webp)",
            caseSensitive: false)
        .allMatches(pHtml)) {
      final String u = m.group(0) ?? '';
      if (u.contains('/profile_pic/') || !seenP.add(u)) continue;
      photos.add(_media(un, u, u));
      if (photos.length >= 30) break;
    }
    String avatar = '';
    final RegExpMatch? aj = RegExp(
            '"username"\\s*:\\s*"${RegExp.escape(un)}"[^}]{0,400}?'
            '"profile_pic"\\s*:\\s*"((?:[^"\\\\]|\\\\.)*)"',
            caseSensitive: false)
        .firstMatch(pHtml);
    if (aj != null) {
      avatar = (aj.group(1) ?? '')
          .replaceAll(r'\u002F', '/')
          .replaceAll(r'\/', '/');
      if (!avatar.startsWith('http')) avatar = '';
    }
    if (avatar.isEmpty) {
      avatar = RegExp(
                  'https://cdn\\.leakgallery\\.com/content/profile_pic/'
                  '${RegExp.escape(un)}_profile_pic\\.webp',
                  caseSensitive: false)
              .firstMatch(pHtml)
              ?.group(0) ??
          '';
    }
    final List<Map<String, dynamic>> videos = <Map<String, dynamic>>[];
    final Set<String> seenV = <String>{};
    for (final RegExpMatch m in RegExp(
            '/${RegExp.escape(un)}/([A-Za-z0-9][A-Za-z0-9._-]*)'
            r'''(?=[/?#"'<>\s]|$)''')
        .allMatches(vHtml)) {
      final String seg = m.group(1) ?? '';
      if (!RegExp(r'\d{3,}$').hasMatch(seg) || !seenV.add(seg)) continue;
      if (seg == 'Photos' || seg == 'Videos') continue;
      videos.add(_media(
          un, 'https://leakgallery.com/$un/$seg', ''));
      if (videos.length >= 12) break;
    }
    // Pair thumbs whose CDN path carries this creator only.
    if (videos.isNotEmpty && vHtml.isNotEmpty) {
      final List<String> thumbs = RegExp(
              r'https://cdn\.leakgallery\.com/[^\s"'
              r"'<>]+_580px\.(?:jpg|jpeg|png|webp)",
              caseSensitive: false)
          .allMatches(vHtml)
          .map((RegExpMatch m) => m.group(0) ?? '')
          .where((String u) => u.toLowerCase().contains('/$un/'))
          .toList();
      for (int i = 0; i < videos.length && i < thumbs.length; i++) {
        videos[i]['th'] = thumbs[i];
      }
    }
    if (photos.isNotEmpty || videos.isNotEmpty) {
      out.add(_creator('LeakGallery', un, avatar, photos, videos,
          cover: photos.isNotEmpty
              ? '${photos.first['th']}'
              : (videos.isNotEmpty ? '${videos.first['th']}' : '')));
    }
  }));
  return out;
}

Future<List<CreatorItem>> _pbDirect(String query) async {
  final String slug = query
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  final String disc = slug.isEmpty
      ? 'https://pimpbunny.com/'
      : 'https://pimpbunny.com/search/$slug/';
  String html = await _exclusivePage(disc, '/onlyfans-creators/');
  if (html.isEmpty && slug.isNotEmpty) {
    html = await _exclusivePage(
        'https://pimpbunny.com/onlyfans-creators/$slug/',
        '/onlyfans-creators/');
  }
  if (html.isEmpty) return <CreatorItem>[];
  final List<String> handles = <String>[];
  final Set<String> seen = <String>{};
  for (final RegExpMatch m in RegExp(
          r'pimpbunny\.com/onlyfans-creators/([a-z0-9][a-z0-9._-]*)/',
          caseSensitive: false)
      .allMatches(html)) {
    final String h = (m.group(1) ?? '').toLowerCase();
    if (seen.add(h)) handles.add(h);
    if (handles.length >= 8) break;
  }
  if (handles.isEmpty && slug.isNotEmpty) handles.add(slug);
  final List<CreatorItem> out = <CreatorItem>[];
  await Future.wait(handles.map((String h) async {
    final AdultFetchResult r = await adultGet(
        'https://pimpbunny.com/onlyfans-creators/$h/',
        timeoutSec: 18,
        referer: 'https://pimpbunny.com/');
    String page = r.ok && !r.blocked ? r.body : '';
    if (page.isEmpty) {
      page = await nativeHiddenPage(
              'https://pimpbunny.com/onlyfans-creators/$h/',
              waitFor: '/videos/',
              timeoutSec: 20) ??
          '';
    }
    if (page.isEmpty) return;
    final String name = _unescape(RegExp(r'<h1[^>]*>([^<]+)</h1>',
                caseSensitive: false)
            .firstMatch(page)
            ?.group(1) ??
        '');
    final String avatar = RegExp(
                r'data-original\s*=\s*"([^"]*/contents/models/[^"]+)"',
                caseSensitive: false)
            .firstMatch(page)
            ?.group(1) ??
        '';
    final List<Map<String, dynamic>> videos = <Map<String, dynamic>>[];
    final Set<String> seenV = <String>{};
    for (final RegExpMatch m in RegExp(
            r'href="https?://(?:www\.)?pimpbunny\.com/videos/([^"/]+)/?"',
            caseSensitive: false)
        .allMatches(page)) {
      final String vslug = m.group(1) ?? '';
      if (!seenV.add(vslug)) continue;
      final int from = m.start;
      final String chunk = page.substring(
          from, from + 2500 > page.length ? page.length : from + 2500);
      final String th = RegExp(
                  r'data-original\s*=\s*"([^"]*videos_screenshots[^"]*)"',
                  caseSensitive: false)
              .firstMatch(chunk)
              ?.group(1) ??
          '';
      final String title = _unescape(
          RegExp(r'alt\s*=\s*"([^"]+)"', caseSensitive: false)
                  .firstMatch(chunk)
                  ?.group(1) ??
              _prettyHandle(vslug));
      videos.add(_media(
          title, 'https://pimpbunny.com/videos/$vslug/', th));
      if (videos.length >= 12) break;
    }
    final List<Map<String, dynamic>> photos = <Map<String, dynamic>>[];
    final Set<String> seenP = <String>{};
    for (final RegExpMatch m in RegExp(
            r'https?://ab\d+\.pimpbunny\.com/albums/(?:preview|main)/[^"'
            r"'\s<>]+",
            caseSensitive: false)
        .allMatches(page)) {
      final String u = m.group(0) ?? '';
      if (seenP.add(u)) photos.add(_media(h, u, u));
      if (photos.length >= 30) break;
    }
    if (photos.isNotEmpty || videos.isNotEmpty) {
      out.add(_creator('PimpBunny', h, avatar, photos, videos,
          name: name,
          cover: videos.isNotEmpty ? '${videos.first['th']}' : ''));
    }
  }));
  return out;
}

Future<List<CreatorItem>> _etDirect(String query) async {
  final String slug = query
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  List<String> handles = <String>[];
  String base = 'https://erothots.is';
  if (slug.isEmpty) {
    for (final String b in <String>[
      'https://erothots.is',
      'https://erothots1.com'
    ]) {
      final String html =
          await _exclusivePage('$b/onlyfans-leaks', '-onlyfans-leaks');
      if (html.contains('UK Restriction')) continue;
      final Set<String> seen = <String>{};
      for (final RegExpMatch m in RegExp(
              r'/([a-z0-9][a-z0-9._-]*)-onlyfans-leaks(?=["'
              r"'#?/\s<>]|$)",
              caseSensitive: false)
          .allMatches(html)) {
        String h = (m.group(1) ?? '').toLowerCase();
        if (h.endsWith('-videos') || h.endsWith('-photos')) continue;
        if (seen.add(h)) handles.add(h);
        if (handles.length >= 8) break;
      }
      if (handles.isNotEmpty) {
        base = b;
        break;
      }
    }
  } else {
    handles = <String>[slug];
  }
  final List<CreatorItem> out = <CreatorItem>[];
  await Future.wait(handles.map((String h) async {
    String page = await _exclusivePage('$base/videos/$h', '/video/');
    if (page.contains('UK Restriction')) {
      page = await _exclusivePage(
          'https://erothots1.com/videos/$h', '/video/');
    }
    if (page.isEmpty || page.contains('UK Restriction')) return;
    final List<Map<String, dynamic>> videos = <Map<String, dynamic>>[];
    final Set<String> seenV = <String>{};
    for (final RegExpMatch m in RegExp(
            r'href="(?:https?://[^"]*?)?/video/([a-z0-9]+)/([^"/]+)/?"',
            caseSensitive: false)
        .allMatches(page)) {
      final String id = m.group(1) ?? '';
      if (!seenV.add(id)) continue;
      final int from = m.start;
      final String chunk = page.substring(
          from, from + 2500 > page.length ? page.length : from + 2500);
      final String th = RegExp(
                  r'data-src="([^"]*thumb\.webp[^"]*)"',
                  caseSensitive: false)
              .firstMatch(chunk)
              ?.group(1) ??
          '';
      final String title = _unescape(RegExp(
                  r'<h3[^>]*class="[^"]*title[^"]*"[^>]*>([^<]+)</h3>',
                  caseSensitive: false)
              .firstMatch(chunk)
              ?.group(1) ??
          _prettyHandle(h));
      videos.add(
          _media(title, '$base/video/$id/${m.group(2)}/', th));
      if (videos.length >= 12) break;
    }
    if (videos.isNotEmpty) {
      out.add(_creator(
          'EroThots',
          h,
          'https://img.coomer.st/icons/onlyfans/$h',
          <Map<String, dynamic>>[],
          videos,
          cover: '${videos.first['th']}'));
    }
  }));
  return out;
}

Future<List<CreatorItem>> _fpDirect(String query) async {
  final String slug = query
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  // Fapello is Cloudflare-walled to plain clients; the hidden
  // browser (with Verify cookies) first, Jina Reader mirror as
  // the old Worker used it when that still fails.
  Future<String> page(String path, String waitFor) async {
    String html =
        await _exclusivePage('https://fapello.com$path', waitFor);
    if (html.isNotEmpty && html.contains('fapello.com/content/')) {
      return html;
    }
    final AdultFetchResult r = await adultGet(
        'https://r.jina.ai/https://fapello.com$path',
        timeoutSec: 25);
    return r.ok ? r.body : html;
  }

  List<String> handles = <String>[];
  final Map<String, String> names = <String, String>{};
  if (slug.isEmpty) {
    final String html = await page('/videos/', 'fapello.com/content/');
    final Set<String> seen = <String>{};
    for (final RegExpMatch m in RegExp(
            r'fapello\.com/content/[a-z0-9]/[a-z0-9]/([a-z0-9][a-z0-9-]*)/1000/',
            caseSensitive: false)
        .allMatches(html)) {
      final String h = (m.group(1) ?? '').toLowerCase();
      if (seen.add(h)) handles.add(h);
      if (handles.length >= 6) break;
    }
  } else {
    handles = <String>[slug];
  }
  final List<CreatorItem> out = <CreatorItem>[];
  for (final String h in handles) {
    final String html = await page('/$h/', 'fapello.com/content/');
    if (html.isEmpty) continue;
    final List<Map<String, dynamic>> photos = <Map<String, dynamic>>[];
    final List<Map<String, dynamic>> videos = <Map<String, dynamic>>[];
    final Set<String> seenM = <String>{};
    String avatar = '';
    for (final RegExpMatch m in RegExp(
            'https?://(?:cdn\\.)?fapello\\.com/content/([a-z0-9])/([a-z0-9])/'
            '${RegExp.escape(h)}/1000/${RegExp.escape(h)}_(\\d+)(_300px)?'
            r'\.(jpg|jpeg|png|webp|mp4)',
            caseSensitive: false)
        .allMatches(html)) {
      final String num = m.group(3) ?? '';
      if (!seenM.add(num)) continue;
      final String a = m.group(1) ?? h[0];
      final String b = m.group(2) ?? (h.length > 1 ? h[1] : h[0]);
      final String photo =
          'https://fapello.com/content/$a/$b/$h/1000/${h}_$num.jpg';
      if (avatar.isEmpty) avatar = photo;
      photos.add(_media(_prettyHandle(h), photo, photo));
      // Canonical CDN MP4 derivable from the same item number;
      // the player follows its signed redirect at play time.
      videos.add(_media(_prettyHandle(h),
          'https://cdn.fapello.com/content/$a/$b/$h/1000/${h}_$num.mp4',
          photo));
      if (photos.length >= 30) break;
    }
    if (photos.isNotEmpty) {
      out.add(_creator('Fapello', h, avatar, photos, videos,
          name: names[h] ?? '', cover: avatar));
    }
  }
  return out;
}

Future<List<CreatorItem>> _exclusiveDirect(
    String source, String query) async {
  try {
    return switch (source) {
      'LeakGallery' => await _lgDirect(query),
      'PimpBunny' => await _pbDirect(query),
      'EroThots' => await _etDirect(query),
      _ => await _fpDirect(query),
    };
  } catch (e) {
    if (kDebugMode) debugPrint('exclusive direct $source failed: $e');
    return <CreatorItem>[];
  }
}

/// Why each Exclusive source is empty ('' = it answered): the UI
/// shows this with Retry/Verify instead of one dead empty grid.
final Map<String, String> exclusiveSourceError = <String, String>{};

Future<List<CreatorItem>> fetchExclusiveCreators(
    {String query = '',
    void Function(List<CreatorItem>)? onSource}) async {
  const List<List<String>> routes = <List<String>>[
    <String>['/lg', 'LeakGallery'],
    <String>['/pb', 'PimpBunny'],
    <String>['/et', 'EroThots'],
    <String>['/fp', 'Fapello'],
  ];
  final List<List<CreatorItem>> all =
      await Future.wait(routes.map((List<String> route) async {
    List<CreatorItem> creators = <CreatorItem>[];
    // Worker first only for the daily feed; a typed search goes
    // straight to the websites (the Worker feed is not a search).
    if (query.trim().isEmpty) {
      final AdultFetchResult r =
          await adultGet('$sportWorkerUrl${route[0]}', timeoutSec: 15);
      if (r.ok) {
        try {
          final dynamic j = jsonDecode(r.body);
          final List<dynamic> list = j is List
              ? j
              : ((j is Map ? j['creators'] as List<dynamic>? : null) ??
                  <dynamic>[]);
          creators = list
              .whereType<Map<dynamic, dynamic>>()
              .map((Map<dynamic, dynamic> e) =>
                  CreatorItem(Map<String, dynamic>.from(e), route[1]))
              .where((CreatorItem c) => c.name.isNotEmpty)
              .toList();
        } catch (e) {
          creators = <CreatorItem>[];
        }
      }
    }
    if (creators.isEmpty) {
      creators = await _exclusiveDirect(route[1], query);
    }
    exclusiveSourceError[route[1]] =
        creators.isEmpty ? '${route[1]} could not be loaded' : '';
    if (onSource != null && creators.isNotEmpty) onSource(creators);
    return creators;
  }));
  final Map<String, CreatorItem> byHandle = <String, CreatorItem>{};
  for (final CreatorItem c in all.expand((List<CreatorItem> l) => l)) {
    String key = (c.handle.isEmpty ? c.name : c.handle)
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '');
    // Non-Latin names strip to '' and every such creator merged into one.
    if (key.isEmpty) key = (c.handle.isEmpty ? c.name : c.handle).toLowerCase();
    final CreatorItem? old = byHandle[key];
    if (old == null) {
      c.raw['sources'] = <String>[c.source];
      byHandle[key] = c;
    } else {
      // Same creator on several top-4 sites: keep every photo/video
      // AND every source, so each source chip still finds her
      // (keeping only the first source hid her from the others).
      old.raw['photos'] = <dynamic>[...old.photos, ...c.photos];
      old.raw['videos'] = <dynamic>[...old.videos, ...c.videos];
      final List<dynamic> srcs =
          (old.raw['sources'] as List<dynamic>?) ?? <dynamic>[old.source];
      if (!srcs.contains(c.source)) srcs.add(c.source);
      old.raw['sources'] = srcs;
      if (old.avatar.isEmpty) old.raw['avatar'] = c.avatar;
      if (old.cover.isEmpty) old.raw['cover'] = c.cover;
    }
  }
  return byHandle.values.toList();
}

// --------------------------------------------------- wetreel/reddit 92
// Old Wetreel feed = RedGIFs (temporary token) + TikPorn + Shorties.
// Reddit added as its own reel source (public JSON, may 403 -> empty).

/// Why the last reel fetch came back empty ('' = it did not):
/// the UI must tell "Reddit blocked us (403)" from "no reels",
/// instead of one dead "load failed" for both (92 graceful).
String lastReelFetchError = '';

class ReelItem {
  ReelItem({
    required this.id,
    required this.title,
    required this.poster,
    required this.streamUrl,
    required this.pageUrl,
    required this.source,
    this.creator = '',
  });
  final String id;
  final String title;
  final String poster;
  final String streamUrl;
  final String pageUrl;
  final String source; // RedGIF | Reddit | TikPorn | Shorties
  final String creator;
}

Future<List<ReelItem>> fetchWetreelReels(
    {String query = '', int page = 1}) async {
  final String url = query.trim().isEmpty
      ? 'https://api.redgifs.com/v2/gifs/search?order=trending&count=40&page=$page'
      : 'https://api.redgifs.com/v2/gifs/search?search_text='
          '${Uri.encodeComponent(query.trim())}&count=40&page=$page';
  // Temporary tokens are device-bound: a 401 WrongSender gets
  // exactly one fresh-token retry instead of a dead feed.
  AdultFetchResult r = AdultFetchResult(0, '', url);
  for (int attempt = 0; attempt < 2; attempt++) {
    final AdultFetchResult tok = await adultGet(
        'https://api.redgifs.com/v2/auth/temporary',
        timeoutSec: 12,
        referer: 'https://www.redgifs.com/');
    String token = '';
    try {
      final dynamic j = jsonDecode(tok.body);
      if (j is Map && j['token'] is String) {
        token = j['token'] as String;
        if (token.contains(RegExp(r'\s'))) token = '';
      }
    } catch (e) {
      token = '';
    }
    r = await adultGet(url,
        timeoutSec: 15,
        referer: 'https://www.redgifs.com/',
        headers: <String, String>{
          HttpHeaders.acceptHeader: 'application/json',
          if (token.isNotEmpty)
            HttpHeaders.authorizationHeader: 'Bearer $token',
        });
    if (r.status != 401) break;
  }
  if (r.status != 200) {
    lastReelFetchError = 'RedGIF HTTP ${r.status}';
    return <ReelItem>[];
  }
  try {
    final dynamic j = jsonDecode(r.body);
    final List<dynamic> gifs =
        (j is Map && j['gifs'] is List) ? j['gifs'] as List<dynamic> : <dynamic>[];
    final List<ReelItem> out = <ReelItem>[];
    for (final dynamic g in gifs) {
      if (g is! Map) continue;
      final Map<dynamic, dynamic> urls = g['urls'] is Map
          ? g['urls'] as Map<dynamic, dynamic>
          : <dynamic, dynamic>{};
      final String stream = '${urls['hd'] ?? urls['sd'] ?? ''}';
      // Empty id -> every such reel shares one pageUrl, so dedupe
      // and the saved/liked key collapse distinct reels into one.
      if (!stream.startsWith('https://') ||
          isHardAdStreamUrl(stream) ||
          '${g['id'] ?? ''}'.isEmpty) {
        continue;
      }
      final String poster = '${urls['poster'] ?? urls['thumbnail'] ?? ''}';
      out.add(ReelItem(
        id: '${g['id'] ?? ''}',
        title: '${g['title'] ?? g['description'] ?? ''}',
        poster: poster.startsWith('https://') ? poster : '',
        streamUrl: stream,
        pageUrl:
            'https://www.redgifs.com/watch/${Uri.encodeComponent('${g['id'] ?? ''}')}',
        source: 'RedGIF',
        creator: '${g['userName'] ?? ''}',
      ));
    }
    lastReelFetchError = out.isEmpty ? 'RedGIF: no playable reels' : '';
    return out;
  } catch (e) {
    if (kDebugMode) debugPrint('wetreel redgifs failed: $e');
    lastReelFetchError = tr('Could not read RedGIF reply');
    return <ReelItem>[];
  }
}

final Map<String, String> _redditAfter = <String, String>{};

Future<List<ReelItem>> fetchRedditReels(
    {String query = '', int page = 1}) async {
  if (page <= 1) _redditAfter.remove(query.trim());
  final String after =
      page <= 1 ? '' : (_redditAfter[query.trim()] ?? '');
  // Page >1 with no cursor would refetch page 1 forever (the UI then
  // dedupes to nothing and retries on every swipe near the end).
  if (page > 1 && after.isEmpty) return <ReelItem>[];
  final String tail =
      after.isEmpty ? '' : '&after=${Uri.encodeQueryComponent(after)}';
  final String url = query.trim().isEmpty
      ? 'https://www.reddit.com/r/nsfw/hot.json?limit=40&raw_json=1$tail'
      : 'https://www.reddit.com/search.json?q='
          '${Uri.encodeComponent(query.trim())}&type=link&limit=40&raw_json=1$tail';
  final AdultFetchResult r = await adultGet(url, timeoutSec: 15);
  if (!r.ok) {
    lastReelFetchError = r.status == 403
        ? tr('Reddit blocked (403) — Verify from Open site')
        : 'Reddit HTTP ${r.status}';
    return <ReelItem>[];
  }
  try {
    final dynamic j = jsonDecode(r.body);
    if (j is! Map || j['data'] is! Map) return <ReelItem>[];
    final Map<dynamic, dynamic> data =
        j['data'] as Map<dynamic, dynamic>;
    _redditAfter[query.trim()] = '${data['after'] ?? ''}';
    final List<dynamic> children =
        data['children'] is List ? data['children'] as List<dynamic> : <dynamic>[];
    final List<ReelItem> out = <ReelItem>[];
    for (final dynamic ch in children) {
      if (ch is! Map || ch['data'] is! Map) continue;
      final Map<dynamic, dynamic> d =
          ch['data'] as Map<dynamic, dynamic>;
      String stream = '';
      // media / secure_media / crosspost parent all carry the video.
      for (final dynamic holder in <dynamic>[
        d['media'],
        d['secure_media'],
        if (d['crosspost_parent_list'] is List &&
            (d['crosspost_parent_list'] as List).isNotEmpty &&
            (d['crosspost_parent_list'] as List).first is Map)
          ((d['crosspost_parent_list'] as List).first as Map)['media'],
      ]) {
        if (stream.isNotEmpty) break;
        if (holder is Map && holder['reddit_video'] is Map) {
          final Map<dynamic, dynamic> rv =
              holder['reddit_video'] as Map<dynamic, dynamic>;
          // hls_url carries audio; fallback_url is video-only DASH
          // (silent reels). Prefer HLS, keep fallback as backup.
          stream = '${rv['hls_url'] ?? ''}';
          if (!stream.startsWith('https://')) {
            stream = '${rv['fallback_url'] ?? ''}';
          }
        }
      }
      if (stream.isEmpty) {
        final String u = '${d['url_overridden_by_dest'] ?? d['url'] ?? ''}';
        if (u.contains('.mp4')) stream = u;
        // Imgur .gifv is an mp4 under the same name.
        if (u.endsWith('.gifv')) {
          stream = '${u.substring(0, u.length - 5)}.mp4';
        }
      }
      // No permalink -> pageUrl is the bare domain for every such
      // post: dedupe/saved keys collide across distinct reels.
      final String permalink = '${d['permalink'] ?? ''}';
      if (!stream.startsWith('https://') ||
          isHardAdStreamUrl(stream) ||
          !permalink.startsWith('/')) {
        continue;
      }
      String poster = '${d['thumbnail'] ?? ''}';
      if (!poster.startsWith('https://')) poster = '';
      out.add(ReelItem(
        id: '${d['id'] ?? ''}',
        title: '${d['title'] ?? ''}',
        poster: poster,
        streamUrl: stream,
        pageUrl: 'https://www.reddit.com$permalink',
        source: 'Reddit',
        creator: '${d['author'] ?? ''}',
      ));
    }
    lastReelFetchError = out.isEmpty ? 'Reddit: no video posts' : '';
    return out;
  } catch (e) {
    if (kDebugMode) debugPrint('reddit reels failed: $e');
    lastReelFetchError = tr('Could not read Reddit reply');
    return <ReelItem>[];
  }
}

// ------------------------------------------------- TikPorn / Shorties
// Old wrTik*/wrShorties*: TikPorn home __NEXT_DATA__
// props.pageProps.videos.data (+initialRelatedVideos), titles from
// anchor title= / ld+json VideoObject; page 2+ walks seed video
// pages collected from home hrefs (old WR.tkSeeds). Pornhub
// Shorties: JSON_SHORTIES balanced array, hls mediaDefinitions,
// seed vkeys + queue of seen vkeys for page 2+ (old WR.shQ).
final List<String> _tikSeeds = <String>[];
final Set<String> _tikSeedSeen = <String>{};
final List<String> _shQueue = <String>[];
final Set<String> _shFetched = <String>{};
const List<String> _shSeeds = <String>['6a00b5fb227ce', '6a63cf69e8cd1'];

String _tikPoster(String id) {
  final String d = id.replaceAll(RegExp(r'\D'), '');
  return d.length <= 3
      ? ''
      : 'https://image-cdn.tik.porn/video/${d.substring(0, d.length - 3)}/$d/poster.jpg';
}

Map<String, String> _tikCaps(String html) {
  final Map<String, String> caps = <String, String>{};
  for (final RegExpMatch m in RegExp(
          r'<a[^>]+href="/video/(\d+)"[^>]+title="([^"]*)"')
      .allMatches(html)) {
    caps[m.group(1)!] = _unescape(m.group(2) ?? '');
  }
  return caps;
}

ReelItem? _tikReel(dynamic e, Map<String, String> caps) {
  if (e is! Map) return null;
  final dynamic src = e['source'];
  if (src is! Map || '${src['src'] ?? ''}'.isEmpty) return null;
  final String id = '${e['id'] ?? ''}';
  if (id.isEmpty) return null;
  final String stream = '${src['src']}';
  if (!stream.startsWith('https://') || isHardAdStreamUrl(stream)) {
    return null;
  }
  dynamic creator;
  if (e['creator'] is List && (e['creator'] as List).isNotEmpty) {
    creator = (e['creator'] as List).first;
  } else if (e['pornstars'] is List &&
      (e['pornstars'] as List).isNotEmpty) {
    creator = (e['pornstars'] as List).first;
  } else {
    creator = e['user'];
  }
  final String poster = '${e['poster'] ?? ''}';
  return ReelItem(
    id: 'tk:$id',
    title: caps[id] ?? '',
    poster: poster.startsWith('https://') ? poster : _tikPoster(id),
    streamUrl: stream,
    pageUrl: 'https://tik.porn/video/$id',
    source: 'TikPorn',
    creator: creator is Map ? '${creator['name'] ?? ''}' : '',
  );
}

List<ReelItem> _tikParse(String html) {
  final RegExpMatch? m = RegExp(
          r'<script id="__NEXT_DATA__" type="application/json">([\s\S]*?)</script>')
      .firstMatch(html);
  if (m == null) return <ReelItem>[];
  try {
    final dynamic j = jsonDecode(m.group(1)!);
    final dynamic pp =
        j is Map && j['props'] is Map ? j['props']['pageProps'] : null;
    if (pp is! Map) return <ReelItem>[];
    final Map<String, String> caps = _tikCaps(html);
    final Set<String> seen = <String>{};
    final List<ReelItem> out = <ReelItem>[];
    for (final String key in <String>['videos', 'initialRelatedVideos']) {
      final dynamic holder = pp[key];
      final List<dynamic> data =
          holder is Map && holder['data'] is List
              ? holder['data'] as List<dynamic>
              : <dynamic>[];
      for (final dynamic e in data) {
        final ReelItem? r = _tikReel(e, caps);
        if (r != null && seen.add(r.id)) out.add(r);
      }
    }
    // Seed ids for page 2+ (old tkSeeds, cap 40).
    for (final RegExpMatch a
        in RegExp(r'href="/video/(\d+)"').allMatches(html)) {
      final String id = a.group(1)!;
      if (_tikSeedSeen.add(id) && _tikSeeds.length < 40) {
        _tikSeeds.add(id);
      }
    }
    return out;
  } catch (e) {
    if (kDebugMode) debugPrint('tikporn parse failed: $e');
    return <ReelItem>[];
  }
}

Future<List<ReelItem>> fetchTikPornReels(
    {String query = '', int page = 1}) async {
  if (query.trim().isNotEmpty) {
    final AdultFetchResult r = await adultGet(
        'https://tik.porn/?s=${Uri.encodeComponent(query.trim())}',
        timeoutSec: 15,
        referer: 'https://tik.porn/');
    if (!r.ok) {
      lastReelFetchError = 'TikPorn HTTP ${r.status}';
      return <ReelItem>[];
    }
    final List<ReelItem> out = _tikParse(r.body);
    lastReelFetchError = out.isEmpty ? 'TikPorn: no playable reels' : '';
    return out;
  }
  if (page <= 1) {
    final AdultFetchResult r = await adultGet('https://tik.porn/',
        timeoutSec: 15, referer: 'https://tik.porn/');
    if (!r.ok) {
      lastReelFetchError = 'TikPorn HTTP ${r.status}';
      return <ReelItem>[];
    }
    final List<ReelItem> out = _tikParse(r.body);
    lastReelFetchError = out.isEmpty ? 'TikPorn: no playable reels' : '';
    return out;
  }
  // Page 2+: seed video pages (related reels ride along in parse).
  final List<String> seeds = <String>[];
  while (seeds.length < 4 && _tikSeeds.isNotEmpty) {
    seeds.add(_tikSeeds.removeAt(0));
  }
  if (seeds.isEmpty) return <ReelItem>[];
  final List<List<ReelItem>> all = await Future.wait(seeds.map(
      (String id) async {
    final AdultFetchResult r = await adultGet('https://tik.porn/video/$id',
        timeoutSec: 15, referer: 'https://tik.porn/');
    return r.ok ? _tikParse(r.body) : <ReelItem>[];
  }));
  final Set<String> seen = <String>{};
  return <ReelItem>[
    for (final List<ReelItem> l in all)
      for (final ReelItem r in l)
        if (seen.add(r.id)) r,
  ];
}

String? _balancedJsonArray(String html, String marker) {
  final int at = html.indexOf(marker);
  if (at < 0) return null;
  final int start = html.indexOf('[', at);
  if (start < 0) return null;
  int depth = 0;
  bool inStr = false;
  bool esc = false;
  for (int i = start; i < html.length; i++) {
    final String c = html[i];
    if (inStr) {
      if (esc) {
        esc = false;
      } else if (c == '\\') {
        esc = true;
      } else if (c == '"') {
        inStr = false;
      }
      continue;
    }
    if (c == '"') inStr = true;
    if (c == '[') depth++;
    if (c == ']' && --depth == 0) return html.substring(start, i + 1);
  }
  return null;
}

List<ReelItem> _shortiesParse(String html, Set<String> seen) {
  final String? raw =
      _balancedJsonArray(html, 'JSON_SHORTIES = insertAfterNthPosition([');
  if (raw == null) return <ReelItem>[];
  final List<ReelItem> out = <ReelItem>[];
  try {
    final dynamic arr = jsonDecode(raw);
    if (arr is! List) return out;
    for (final dynamic e in arr) {
      if (e is! Map) continue;
      final String vkey = '${e['vkey'] ?? ''}';
      if (vkey.isEmpty || !seen.add(vkey)) continue;
      if (!_shFetched.contains(vkey) &&
          !_shQueue.contains(vkey) &&
          _shQueue.length < 60) {
        _shQueue.add(vkey);
      }
      final List<dynamic> defs = e['mediaDefinitions'] is List
          ? (e['mediaDefinitions'] as List<dynamic>)
              .where((dynamic d) =>
                  d is Map &&
                  d['format'] == 'hls' &&
                  '${d['videoUrl'] ?? ''}'.startsWith('https://') &&
                  !isHardAdStreamUrl('${d['videoUrl']}'))
              .toList()
          : <dynamic>[];
      if (defs.isEmpty) continue;
      dynamic pick = defs.firstWhere(
          (dynamic d) => '${d['quality']}' == '720',
          orElse: () => defs.firstWhere(
              (dynamic d) => d['defaultQuality'] == true,
              orElse: () => defs.first));
      final String poster = '${e['imageUrl'] ?? ''}';
      out.add(ReelItem(
        id: 'sh:$vkey',
        title: '${e['videoTitle'] ?? ''}',
        poster: poster.startsWith('https://') ? poster : '',
        streamUrl: '${pick['videoUrl']}',
        pageUrl: '${e['shortieUrl'] ?? ''}'.startsWith('https://')
            ? '${e['shortieUrl']}'
            : 'https://www.pornhub.com/shorties/$vkey',
        source: 'Shorties',
        creator: '${e['name'] ?? ''}',
      ));
    }
  } catch (e) {
    if (kDebugMode) debugPrint('shorties parse failed: $e');
  }
  return out;
}

Future<List<ReelItem>> fetchShortiesReels({int page = 1}) async {
  final Set<String> seen = <String>{};
  Future<List<ReelItem>> one(String url) async {
    final AdultFetchResult r = await adultGet(url,
        timeoutSec: 15, referer: 'https://www.pornhub.com/');
    return r.ok ? _shortiesParse(r.body, seen) : <ReelItem>[];
  }

  List<String> urls;
  if (page <= 1) {
    urls = <String>[
      'https://www.pornhub.com/shorties/',
      for (final String v in _shSeeds)
        'https://www.pornhub.com/shorties/$v',
    ];
    _shFetched.addAll(_shSeeds);
  } else {
    if (_shQueue.isEmpty) {
      await one('https://www.pornhub.com/shorties/');
    }
    urls = <String>[];
    while (urls.length < 2 && _shQueue.isNotEmpty) {
      final String v = _shQueue.removeAt(0);
      if (_shFetched.add(v)) {
        urls.add('https://www.pornhub.com/shorties/$v');
      }
    }
    if (urls.isEmpty) return <ReelItem>[];
  }
  final List<List<ReelItem>> all =
      await Future.wait(urls.map(one));
  final List<ReelItem> out = <ReelItem>[
    for (final List<ReelItem> l in all) ...l,
  ];
  if (page <= 1) {
    lastReelFetchError = out.isEmpty ? 'Shorties: no playable reels' : '';
  }
  return out;
}

// ------------------------------------------------------------ manga 95
// Worker prep spec (NO API key in app; Gemini keys stay in Worker):
//   POST $adultWorkerUrl/manga-ocr
//   body {route:'manga-ocr-v1', imageUrl, lang:'bn', manga, chapter, page}
//   200  {ok:true, lines:[{text,bangla,x,y,w,h}], bangla:'...'}
// Worker side to add: fetch imageUrl, Gemini vision OCR + Bangla
// translation (common spoken Bangla), cache by imageUrl hash, return
// lines in reading order. Until that route exists this returns empty
// and the reader falls back to paste-text -> /subtr translation.

class MangaOcrLine {
  MangaOcrLine(this.text, this.bangla);
  final String text;
  final String bangla;
}

Future<List<MangaOcrLine>> workerMangaOcrBangla(String imageUrl,
    {String manga = '', String chapter = '', int page = 0}) async {
  // Worker only fetches public https; anything else is a certain
  // 400 after a round trip.
  if (!imageUrl.startsWith('https://') || imageUrl.length > 2048) {
    return <MangaOcrLine>[];
  }
  final (int status, String body) = await _postJson(
      '$adultWorkerUrl/manga-ocr',
      <String, dynamic>{
        'route': 'manga-ocr-v1',
        'imageUrl': imageUrl,
        'lang': 'bn',
        'manga': String.fromCharCodes(manga.runes.take(120)),
        'chapter': String.fromCharCodes(chapter.runes.take(60)),
        'page': page < 0 ? 0 : page,
      },
      timeoutSec: 60);
  if (status != 200) return <MangaOcrLine>[];
  try {
    final dynamic j = jsonDecode(body);
    if (j is Map && j['lines'] is List) {
      final List<MangaOcrLine> out = <MangaOcrLine>[];
      for (final Map<dynamic, dynamic> e
          in (j['lines'] as List<dynamic>)
              .whereType<Map<dynamic, dynamic>>()
              .take(60)) {
        final String bangla = e['bangla'] is String
            ? String.fromCharCodes(
                (e['bangla'] as String).trim().runes.take(1000))
            : '';
        // Whitespace-only and consecutive duplicates painted blank
        // / repeated lines over the page.
        if (bangla.isEmpty ||
            (out.isNotEmpty && out.last.bangla == bangla)) {
          continue;
        }
        out.add(MangaOcrLine(
            e['text'] is String
                ? String.fromCharCodes(
                    (e['text'] as String).runes.take(1000))
                : '',
            bangla));
      }
      if (out.isNotEmpty) return out;
    }
    if (j is Map && j['bangla'] is String &&
        (j['bangla'] as String).trim().isNotEmpty) {
      return <MangaOcrLine>[
        MangaOcrLine(
            '',
            String.fromCharCodes(
                (j['bangla'] as String).trim().runes.take(6000)))
      ];
    }
  } catch (e) {
    if (kDebugMode) debugPrint('manga OCR worker failed: $e');
  }
  return <MangaOcrLine>[];
}

// ---------------------------------------------------------------
// Star photo GALLERIES (old phxStarLoad way): the Photos tab lists
// gallery folders (cover + title); a gallery's real photos are
// fetched only when it is opened, never all 876 at once.
class StarGallery {
  const StarGallery(
      {required this.url,
      required this.cover,
      required this.title,
      required this.source,
      required this.base,
      this.kind = '',
      this.preloaded = const <String>[]});
  final String url;
  final String cover;
  final String title;
  final String source;
  final String base;
  final String kind;
  // Photos already known (listing page carried them inline).
  final List<String> preloaded;
}

final Map<String, List<StarGallery>> _starGalCache =
    <String, List<StarGallery>>{};

String _sgAbs(String u, String base) {
  String v = u.replaceAll('&amp;', '&').trim();
  if (v.startsWith('//')) v = 'https:$v';
  if (v.startsWith('/')) v = '$base$v';
  return v;
}

String _sgSlug(String q) => q
    .toLowerCase()
    .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
    .replaceAll(RegExp(r'^-+|-+$'), '');

/// Word-boundary name match: her full name (either order) as a
/// contiguous word sequence in the label, or a single-word
/// alias as a whole word. Flat substring matched "Ann Lee"
/// inside "Joann Leech" and any longer name containing a
/// 5+ letter alias (wrong woman, Ruposh 2026-12-25).
bool _nameWordsHit(List<String> names, String label) {
  List<String> words(String s) => s
      .toLowerCase()
      .split(RegExp(r'[^a-z0-9]+'))
      .where((String e) => e.isNotEmpty)
      .toList();
  final List<String> lw = words(label);
  if (lw.isEmpty) {
    // Non-latin alias (Japanese): flat contains is the only
    // signal; require a real length so it cannot match noise.
    final String f = label.replaceAll(RegExp(r'\s+'), '');
    return names.any((String n) {
      final String w = n.replaceAll(RegExp(r'\s+'), '');
      return w.length >= 3 && f.contains(w);
    });
  }
  for (final String n in names) {
    final List<String> nw = words(n);
    for (final List<String> want in <List<String>>[
      nw,
      nw.reversed.toList()
    ]) {
      if (want.isEmpty) continue;
      if (want.length == 1) {
        if (want.first.length >= 5 && lw.contains(want.first)) {
          return true;
        }
        continue;
      }
      for (int i = 0; i + want.length <= lw.length; i++) {
        bool ok = true;
        for (int j = 0; j < want.length; j++) {
          if (lw[i + j] != want[j]) {
            ok = false;
            break;
          }
        }
        if (ok) return true;
      }
    }
  }
  return false;
}

/// Direct-profile proof for inline photo folders: her name in
/// the page <title>/<h1>, or the final URL still carrying her
/// slug. Name anywhere in the body (related-models list,
/// search echo) seated another woman's pics as her folder.
bool _pageNamesHer(
    String body, String finalUrl, List<String> names) {
  // A search page echoes the query in its title: never her profile.
  final String fu = finalUrl.toLowerCase();
  if (fu.contains('?s=') || fu.contains('?q=') || fu.contains('/search')) {
    return false;
  }
  final String head = <String>[
    RegExp(r'<title[^>]*>([^<]*)</title>', caseSensitive: false)
            .firstMatch(body)
            ?.group(1) ??
        '',
    RegExp(r'<h1[^>]*>([\s\S]{0,300}?)</h1>', caseSensitive: false)
            .firstMatch(body)
            ?.group(1)
            ?.replaceAll(RegExp(r'<[^>]+>'), ' ') ??
        '',
  ].join(' ');
  if (_nameWordsHit(names, head)) return true;
  final String slug = finalUrl.toLowerCase();
  return names.any((String n) {
    final String s = n
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    final String rev = n
        .trim()
        .split(RegExp(r'\s+'))
        .reversed
        .join(' ')
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-');
    return s.length >= 5 && (slug.contains(s) || slug.contains(rev));
  });
}

bool _sgJunk(String u) {
  final String low = u.toLowerCase();
  return !u.startsWith('http') ||
      low.contains('logo') ||
      low.contains('avatar') ||
      low.contains('icon') ||
      low.contains('1px') ||
      low.contains('-800x445') ||
      // Video thumbnails are not photos (Ruposh 2026-12-24:
      // Photos tab showed video covers): Shorts/Javtiful covers
      // and generic poster/cover art never enter a gallery.
      low.contains('avtik.com') ||
      low.contains('shorts/playback') ||
      low.contains('/cover.') ||
      low.contains('cover.jpg') ||
      low.contains('/poster') ||
      low.startsWith('data:') ||
      !isRealPosterUrl(u);
}

bool Function(String)? _sgKeep(String kind) {
  if (kind == 'pp') {
    return (String u) =>
        u.contains('cdni.pornpics.com') &&
        !u.contains('/models/') &&
        !u.contains('/av/');
  }
  if (kind == 'jp') return (String u) => u.contains('javpics');
  return null;
}

/// Photos inside one gallery page: old build-115 exact per-source
/// parse (phxPpPics/phxJpPics/phxBbPics/phxFoPics/phxMkPics/
/// phxErPics) — only the album's own pictures. Generic scan only
/// for an unknown kind.
List<String> _sgPicsOf(String html, String base,
    {bool Function(String)? keep, int max = 300, String kind = ''}) {
  final List<String> out = <String>[];
  final Set<String> seen = <String>{};
  void add(String u) {
    final String f = _sgAbs(u.replaceAll('&amp;', '&'), base);
    if (!_sgJunk(f) && seen.add(f)) out.add(f);
  }

  switch (kind) {
    case 'jp':
      for (final RegExpMatch m in RegExp(
              r'''<a\b[^>]*href="(/images/[^"]+\.(?:jpe?g|png|webp))"''',
              caseSensitive: false)
          .allMatches(html)) {
        add(m.group(1) ?? '');
      }
      return out.take(max).toList();
    case 'bp':
      for (final RegExpMatch m in RegExp(
              r"""<a\b[^>]*href=['"](/galleries/[^'"]+\.(?:jpe?g|png|webp))['"]""",
              caseSensitive: false)
          .allMatches(html)) {
        add(m.group(1) ?? '');
      }
      return out.take(max).toList();
    case 'fo':
      for (final RegExpMatch m in RegExp(
              r'''<a\b([^>]*\blightgallery-item\b[^>]*)>\s*<img\b''',
              caseSensitive: false)
          .allMatches(html)) {
        final String at = m.group(1) ?? '';
        if (at.contains('data-gallery-sponsor')) continue;
        final RegExpMatch? hr =
            RegExp(r'''(?:^|\s)href=["']([^"']+)["']''').firstMatch(at);
        if (hr != null) add(hr.group(1) ?? '');
      }
      return out.take(max).toList();
    case 'mk':
      final RegExpMatch? a = RegExp(
              r'<div class="article-fulltext">([\s\S]*?)</div>\s*<hr>')
          .firstMatch(html);
      if (a == null) return out;
      for (final RegExpMatch m in RegExp(
              r"""https?://mitaku\.net/wp-content/uploads/[^"'\s<>]+\.(?:jpe?g|png|webp)""",
              caseSensitive: false)
          .allMatches(a.group(1) ?? '')) {
        final String f = m.group(0) ?? '';
        if (RegExp(r'-Cover(?:-\d+x\d+)?\.').hasMatch(f)) continue;
        add(f);
      }
      return out.take(max).toList();
    case 'ep':
      for (final RegExpMatch m in RegExp(
              r'''<li[^>]*class=["'][^"']*photo-grid__item[^"']*["'][^>]*>([\s\S]*?)</li>''')
          .allMatches(html)) {
        final RegExpMatch? im =
            RegExp(r'''<img\b[^>]*\bsrc=["']([^"']+)["']''')
                .firstMatch(m.group(1) ?? '');
        if (im != null) add(im.group(1) ?? '');
      }
      return out.take(max).toList();
    case 'pp':
      for (final RegExpMatch m
          in RegExp(r'<li[^>]*thumbwook[^>]*>([\s\S]*?)</li>')
              .allMatches(html)) {
        final RegExpMatch? a = RegExp(
                r"""<a\b[^>]*href=['"]([^'"]+\.(?:jpe?g|png|webp)(?:\?[^'"]*)?)['"][^>]*>""",
                caseSensitive: false)
            .firstMatch(m.group(1) ?? '');
        if (a != null) add(a.group(1) ?? '');
      }
      return out.take(max).toList();
  }
  List<String> collect(RegExp re) {
    final List<String> o = <String>[];
    final Set<String> sn = <String>{};
    for (final RegExpMatch m in re.allMatches(html)) {
      final String u = _sgAbs(m.group(1) ?? '', base);
      if (_sgJunk(u) || !sn.add(u)) continue;
      if (keep != null && !keep(u)) continue;
      o.add(u);
      if (o.length >= max) break;
    }
    return o;
  }

  final List<String> full = collect(RegExp(
      r'''href=["']([^"']+\.(?:jpg|jpeg|png|webp)(?:\?[^"']*)?)["']''',
      caseSensitive: false));
  if (full.length >= 4) return full;
  final List<String> srcs = collect(RegExp(
      r'''(?:data-src|data-lazy-src|data-original|src)=["']([^"']+\.(?:jpg|jpeg|png|webp)(?:\?[^"']*)?)["']''',
      caseSensitive: false));
  return full.length >= srcs.length ? full : srcs;
}

List<StarGallery> _sgParse(String html, String base, RegExp hrefRe,
    String kind, String source, bool Function(String label)? nameOk) {
  final List<StarGallery> out = <StarGallery>[];
  final Set<String> seen = <String>{};
  for (final RegExpMatch m in RegExp(
          r'''<a\b[^>]*href=["']([^"']+)["'][^>]*>([\s\S]{0,1200}?)</a>''',
          caseSensitive: false)
      .allMatches(html)) {
    final String href = _sgAbs(m.group(1) ?? '', base);
    if (!hrefRe.hasMatch(href) || !seen.add(href)) continue;
    final String inner = m.group(2) ?? '';
    final RegExpMatch? im = RegExp(
            r'''(?:data-src|data-lazy-src|src)=["']([^"']+)["']''',
            caseSensitive: false)
        .firstMatch(inner);
    String cover = im == null ? '' : _sgAbs(im.group(1) ?? '', base);
    if (_sgJunk(cover)) cover = '';
    final RegExpMatch? am = RegExp(
            r'''(?:alt|title)=["']([^"']{3,120})["']''',
            caseSensitive: false)
        .firstMatch(m.group(0) ?? '');
    final String text = inner
        .replaceAll(RegExp(r'<[^>]+>'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    String title = (am?.group(1) ?? '').trim();
    if (title.isEmpty || RegExp(r'^(image|photo|thumb)', caseSensitive: false).hasMatch(title)) {
      title = text;
    }
    if (title.isEmpty) {
      final List<String> segs = Uri.parse(href)
          .pathSegments
          .where((String s) => s.isNotEmpty && !RegExp(r'^\d+$').hasMatch(s))
          .toList();
      title = segs.isEmpty
          ? source
          : segs.last.replaceAll(RegExp(r'[-_]+'), ' ').trim();
    }
    if (title.length > 90) title = '${title.substring(0, 90)}…';
    String label = href;
    try {
      label = Uri.decodeComponent(href);
    } catch (_) {}
    if (nameOk != null && !nameOk('$label $text ${am?.group(1) ?? ''}')) {
      continue;
    }
    // A folder with no real cover is a blank card (Freeones
    // wrong-woman row, Ruposh 2026-12-25) — never seat it.
    if (cover.isEmpty) continue;
    out.add(StarGallery(
        url: href,
        cover: cover,
        title: title,
        source: source,
        base: base,
        kind: kind));
    if (out.length >= 24) break;
  }
  return out;
}

Future<List<StarGallery>> fetchStarGalleries(String name, List<String> aliases,
        {required bool jav,
        void Function(List<StarGallery>)? onGalleries}) =>
    _timedPage(
        'photos',
        () => _fetchStarGalleries(name, aliases,
            jav: jav, onGalleries: onGalleries));

Future<List<StarGallery>> _fetchStarGalleries(
    String name, List<String> aliases,
    {required bool jav,
    void Function(List<StarGallery>)? onGalleries}) async {
  final String cacheKey =
      '${jav ? 'jv' : 'ws'}|${name.trim().toLowerCase()}';
  final List<StarGallery>? hit = _starGalCache[cacheKey];
  if (hit != null && hit.isNotEmpty) {
    if (onGalleries != null) onGalleries(hit);
    return hit;
  }
  final List<String> names = <String>[];
  final Set<String> seenName = <String>{};
  for (final String n in <String>[name, ...aliases]) {
    final String t = n.trim();
    if (t.isNotEmpty && seenName.add(t.toLowerCase())) names.add(t);
    if (names.length >= 4) break;
  }
  // Exact name/alias only, both name orders (JavPics/Babepedia
  // reversed slugs): a gallery seats only when its own label
  // carries her full name — "Mary Bambola" never seats for
  // "Mary Tachibana" (Ruposh 2026-12-25).
  bool nameHit(String label) => _nameWordsHit(names, label);

  final List<StarGallery> all = <StarGallery>[];
  final Set<String> seenUrl = <String>{};
  void emit(List<StarGallery> fresh) {
    final List<StarGallery> f =
        fresh.where((StarGallery g) => seenUrl.add(g.url)).toList();
    if (f.isEmpty) return;
    all.addAll(f);
    if (onGalleries != null) onGalleries(f);
  }

  // filterByName: only exact-name galleries seat; zero matches
  // means this source has nothing for her, never the unfiltered
  // search page (that seated wrong women). inlineOk: the page
  // itself is her direct profile (name-proven in the page), so
  // inline photos may seat as one folder; search pages never
  // qualify (the query echoes her name over other women's pics).
  Future<void> source(List<String> urls, String base, RegExp hrefRe,
      String kind, String label,
      {bool filterByName = false, bool inlineOk = false}) async {
    for (final String url in urls) {
      try {
        final AdultFetchResult r = await adultGet(url,
                timeoutSec: 10, referer: '$base/')
            .timeout(const Duration(seconds: 12),
                onTimeout: () => AdultFetchResult(0, '', url));
        if (!r.ok) continue;
        // Direct-profile sources: a 404/redirect listing page
        // that never names her seats nothing.
        if (inlineOk && !_pageNamesHer(r.body, r.url, names)) continue;
        final List<StarGallery> gals = _sgParse(r.body, base, hrefRe,
            kind, label, filterByName ? nameHit : null);
        if (gals.isEmpty) {
          if (!inlineOk) continue;
          // Listing page itself carries the photos (no folders).
          final List<String> inline =
              _sgPicsOf(r.body, base, keep: _sgKeep(kind), max: 120, kind: kind);
          if (inline.length >= 4) {
            emit(<StarGallery>[
              StarGallery(
                  url: url,
                  cover: inline.first,
                  title: '$label photos',
                  source: label,
                  base: base,
                  kind: kind,
                  preloaded: inline)
            ]);
            return;
          }
          continue;
        }
        emit(gals);
        return;
      } catch (e) {
        if (kDebugMode) debugPrint('star galleries $url failed: $e');
      }
    }
  }

  String babeName(String n, {bool reversed = false}) {
    List<String> parts = n
        .trim()
        .split(RegExp(r'\s+'))
        .where((String e) => e.isNotEmpty)
        .toList();
    if (reversed) parts = parts.reversed.toList();
    return parts
        .map((String e) => e[0].toUpperCase() + e.substring(1).toLowerCase())
        .join('_');
  }

  // Strict source separation (Ruposh 2026-12-25): a JAV actress
  // takes photos ONLY from EroPuru / JAV (JavPics) / Mitaku; a
  // western/other actress ONLY from Western (PornPics) /
  // Babepedia / Freeones. The two sets never mix in one profile
  // (Babepedia+Freeones leaked into JAV profiles, Mitaku into
  // western ones, because only JavPics/PornPics switched).
  await Future.wait(<Future<void>>[
    if (jav) ...<Future<void>>[
      source(
        <String>[
          for (final String n in names) ...<String>[
            'https://javpics.com/porn/${_sgSlug(n)}',
            if (n.split(RegExp(r'\s+')).length > 1)
              'https://javpics.com/porn/${_sgSlug(n.split(RegExp(r'\s+')).reversed.join(' '))}',
          ],
        ],
        'https://javpics.com',
        RegExp(r'javpics\.com/porn/[^/]+/?$', caseSensitive: false),
        'jp',
        'JavPics',
        filterByName: true,
        inlineOk: true,
      ),
      source(
        <String>[
          for (final String n in names)
            'https://kiutaku.com/?search=${Uri.encodeQueryComponent(n)}',
        ],
        'https://kiutaku.com',
        RegExp(r'(kiutaku\.com|mitaku\.net)/\d+/?$', caseSensitive: false),
        'mk',
        'Mitaku',
        filterByName: true,
      ),
      // EroPuru is a JAV photo source again per Ruposh's source
      // map (2026-12-25), exact-name cards only; cover-junk
      // (video package covers) is dropped in _sgParse/_sgJunk.
      source(
        <String>[
          for (final String n in names)
            'https://www.eropuru.com/search/?q=${Uri.encodeQueryComponent(n)}&p=1',
        ],
        'https://www.eropuru.com',
        RegExp(r'eropuru\.com/(zyoyu|okini)/',
            caseSensitive: false),
        'ep',
        'EroPuru',
        filterByName: true,
      ),
    ] else ...<Future<void>>[
      source(
        <String>[
          for (final String n in names)
            'https://www.pornpics.com/pornstars/${_sgSlug(n)}/',
        ],
        'https://www.pornpics.com',
        RegExp(r'pornpics\.com/galleries/', caseSensitive: false),
        'pp',
        'PornPics',
        filterByName: true,
        inlineOk: true,
      ),
      source(
        <String>[
          for (final String n in names) ...<String>[
            'https://www.babepedia.com/babe/${Uri.encodeComponent(babeName(n))}',
            if (n.split(RegExp(r'\s+')).length > 1)
              'https://www.babepedia.com/babe/${Uri.encodeComponent(babeName(n, reversed: true))}',
          ],
        ],
        'https://www.babepedia.com',
        RegExp(r'babepedia\.com/gallery/[^/]+/\d+', caseSensitive: false),
        'bp',
        'Babepedia',
        filterByName: true,
        inlineOk: true,
      ),
      source(
        <String>[
          for (final String n in names)
            'https://www.freeones.com/?s=${Uri.encodeQueryComponent(n)}',
        ],
        'https://www.freeones.com',
        RegExp(r'freeones\.com/photos/[a-z0-9-]+/', caseSensitive: false),
        'fo',
        'Freeones',
        filterByName: true,
      ),
    ],
  ]);
  if (all.isNotEmpty) {
    if (_starGalCache.length > 40) _starGalCache.clear();
    _starGalCache[cacheKey] = all;
  }
  return all;
}

/// Real photos of ONE gallery, fetched when the folder is opened.
Future<List<String>> fetchGalleryPics(StarGallery g) async {
  if (g.preloaded.isNotEmpty) return g.preloaded;
  try {
    final AdultFetchResult r = await adultGet(g.url,
            timeoutSec: 12, referer: '${g.base}/')
        .timeout(const Duration(seconds: 15),
            onTimeout: () => AdultFetchResult(0, '', g.url));
    final List<String> pics = r.ok
        ? _sgPicsOf(r.body, g.base, keep: _sgKeep(g.kind), kind: g.kind)
        : <String>[];
    if (pics.isNotEmpty) return pics;
  } catch (e) {
    if (kDebugMode) debugPrint('gallery ${g.url} failed: $e');
  }
  return g.cover.isNotEmpty ? <String>[g.cover] : <String>[];
}

// ---------------------------------------------------------------- Pordax
// Indian OTT (55 Pordax platforms), Vivamax/TBONX and adult Anime
// (Ecchi/Harem/Erotica/Hentai) live-fetch through the Onair Worker
// /pordax/* routes. Signing keys/passwords live in the Worker only;
// nothing secret is in the app. Every caller checks AdultGate.open
// before calling (18+ ON + PIN); this client never fetches on its own.

class PordaxPlatform {
  const PordaxPlatform(this.name, this.slug, this.logo);
  final String name;
  final String slug;
  final String logo; // exact logo URL, '' = letter placeholder only
}

/// The ONLY Indian Platforms list (Ruposh 2026-12-24): the 55 Pordax
/// Indian OTT platforms, exact Pordax order/names/logos
/// (providers_webseries.json). The old 113 OTT_AG list is deleted.
const List<PordaxPlatform> pordaxIndianPlatforms = <PordaxPlatform>[
  PordaxPlatform('Ullu', 'ullu-web-series-download', 'https://pordax.pages.dev/adult-logos/ullu.webp'),
  PordaxPlatform('MoodX', 'moodx-web-series', 'https://pordax.pages.dev/adult-logos/moodx.webp'),
  PordaxPlatform('ALTT', 'altt', 'https://pordax.pages.dev/adult-logos/altt.webp'),
  PordaxPlatform('Atrangii', 'atrangii', 'https://pordax.pages.dev/adult-logos/atrangii.webp'),
  PordaxPlatform('Chill', 'chill-originals', 'https://pordax.pages.dev/adult-logos/chill.webp'),
  PordaxPlatform('BoomEx', 'boomex', 'https://pordax.pages.dev/adult-logos/boomex.webp'),
  PordaxPlatform('Bulbul', 'bulbul-play', 'https://pordax.pages.dev/adult-logos/bulbul.webp'),
  PordaxPlatform('Feneo', 'feneomovies', 'https://pordax.pages.dev/adult-logos/feneo.webp'),
  PordaxPlatform('Fliz Movies', 'filz-movies', 'https://pordax.pages.dev/adult-logos/filz-movies.webp'),
  PordaxPlatform('Fugi', 'fugi', 'https://pordax.pages.dev/adult-logos/fugi.webp'),
  PordaxPlatform('GupChup', 'gupchup', 'https://pordax.pages.dev/adult-logos/gupchup.webp'),
  PordaxPlatform('Hindi Hot', 'hindi-hot-web-series', 'https://pordax.pages.dev/adult-logos/hindi-hot-web-series.webp'),
  PordaxPlatform('HoopDigital', 'hoopdigital', 'https://pordax.pages.dev/adult-logos/hoopdigital.webp'),
  PordaxPlatform('Hot', 'hot-web-series', 'https://pordax.pages.dev/adult-logos/hot-web-series.webp'),
  PordaxPlatform('HitPrime', 'hitprime', 'https://pordax.pages.dev/adult-logos/hitprime.webp'),
  PordaxPlatform('HotHit', 'hothit', 'https://pordax.pages.dev/adult-logos/hothit.webp'),
  PordaxPlatform('HotShots', 'hotshots', 'https://pordax.pages.dev/adult-logos/hotshots.webp'),
  PordaxPlatform('HotX', 'hotx', 'https://pordax.pages.dev/adult-logos/hotx.webp'),
  PordaxPlatform('Hulchul', 'hulchul', 'https://pordax.pages.dev/adult-logos/hulchul.webp'),
  PordaxPlatform('Hunters', 'hunters', 'https://pordax.pages.dev/adult-logos/hunters.webp'),
  PordaxPlatform('IBA Movies', 'iba-movies', 'https://pordax.pages.dev/adult-logos/iba-movies.webp'),
  PordaxPlatform('Indhriya', 'indhriya', 'https://pordax.pages.dev/adult-logos/indhriya.webp'),
  PordaxPlatform('Indian Uncut', 'indian-uncut-web-series', 'https://pordax.pages.dev/adult-logos/indian-uncut-web-series.webp'),
  PordaxPlatform('Jugnu', 'jugnu', 'https://pordax.pages.dev/adult-logos/jugnu.webp'),
  PordaxPlatform('KahaniPlay', 'kahaniplay', 'https://pordax.pages.dev/adult-logos/kahaniplay.webp'),
  PordaxPlatform('Jalva', 'jalva', 'https://pordax.pages.dev/adult-logos/jalva.webp'),
  PordaxPlatform('KooKu', 'kooku', 'https://pordax.pages.dev/adult-logos/kooku.webp'),
  PordaxPlatform('Mirchi', 'mirchi-ott', 'https://pordax.pages.dev/adult-logos/mirchi.webp'),
  PordaxPlatform('MooviPlay', 'mooviplay', 'https://pordax.pages.dev/adult-logos/mooviplay.webp'),
  PordaxPlatform('NeonX VIP', 'neonx-vip', 'https://pordax.pages.dev/adult-logos/neonx-vip.webp'),
  PordaxPlatform('Nude Indian', 'nude-indian-girls', 'https://pordax.pages.dev/adult-logos/nude-indian-girls.webp'),
  PordaxPlatform('PrimePlay', 'prime-play', 'https://pordax.pages.dev/adult-logos/primeplay.webp'),
  PordaxPlatform('PrimeShots', 'prime-shorts', 'https://pordax.pages.dev/adult-logos/prime-shorts.webp'),
  PordaxPlatform('PulsePrime', 'pulseprime', 'https://pordax.pages.dev/adult-logos/pulseprime.webp'),
  PordaxPlatform('Reshmi Nair', 'reshmi-nair-nude', 'https://pordax.pages.dev/adult-logos/reshmi-nair.webp'),
  PordaxPlatform('Sigma Series', 'sigma-series', 'https://pordax.pages.dev/adult-logos/sigma-series.webp'),
  PordaxPlatform('Triflicks', 'triflicks', 'https://pordax.pages.dev/adult-logos/triflicks.webp'),
  PordaxPlatform('UncutAdda', 'uncutadda', 'https://pordax.pages.dev/adult-logos/uncutadda.webp'),
  PordaxPlatform('Yessma', 'yessma-web-series', 'https://pordax.pages.dev/adult-logos/yessma-web-series.webp'),
  PordaxPlatform('Rabbit', 'rabbit', 'https://pordax.pages.dev/adult-logos/rabbit.webp'),
  PordaxPlatform('VOOVI', 'voovi', 'https://pordax.pages.dev/adult-logos/voovi.webp'),
  PordaxPlatform('Besharams', 'besharams', 'https://pordax.pages.dev/adult-logos/besharams.webp'),
  PordaxPlatform('AKKU', 'akku', 'https://pordax.pages.dev/adult-logos/akku.webp'),
  PordaxPlatform('Makhan', 'makhan', 'https://pordax.pages.dev/adult-logos/makhan.webp'),
  PordaxPlatform('WOOW', 'woow', 'https://pordax.pages.dev/adult-logos/woow.webp'),
  PordaxPlatform('BigShots', 'bigshots', 'https://pordax.pages.dev/adult-logos/bigshots.webp'),
  PordaxPlatform('BULL', 'bull', 'https://pordax.pages.dev/adult-logos/bull.webp'),
  PordaxPlatform('9Red', '9-red-movies', 'https://pordax.pages.dev/adult-logos/9-red-movies.webp'),
  PordaxPlatform('BigMovieZoo', 'big-movie-zoo', 'https://pordax.pages.dev/adult-logos/big-movie-zoo.webp'),
  PordaxPlatform('BigPlay', 'bigplay', 'https://pordax.pages.dev/adult-logos/bigplay.webp'),
  PordaxPlatform('Uncut', 'uncut', 'https://pordax.pages.dev/adult-logos/uncut.webp'),
  PordaxPlatform('Funtyy', 'funtyy', ''),
  PordaxPlatform('Xtreme', 'xtreme', ''),
  PordaxPlatform('Nuefliks', 'nuefliks', ''),
  PordaxPlatform('MojFlix', 'mojflix', ''),
];

class PordaxPost {
  const PordaxPost({
    required this.title,
    required this.link,
    required this.image,
    required this.language,
    required this.pill,
    required this.provider,
    required this.platform,
    required this.section,
  });
  final String title;
  final String link;
  final String image;
  final String language;
  final String pill;
  final String provider;
  final String platform;
  final String section; // webseries | vivamax | tbonx | anime
}

class PordaxDirectLink {
  const PordaxDirectLink(this.title, this.link, {this.playUrl = ''});
  final String title;
  final String link;
  // Worker media-proxy twin of [link]; app used to drop it, so a
  // dead direct host (Lady Conductor) had no second route.
  final String playUrl;
}

class PordaxLinkGroup {
  const PordaxLinkGroup({
    required this.title,
    required this.quality,
    required this.episodesLink,
    required this.directLinks,
  });
  final String title;
  final String quality;
  final String episodesLink;
  final List<PordaxDirectLink> directLinks;
}

class PordaxMeta {
  const PordaxMeta({
    required this.title,
    required this.synopsis,
    required this.image,
    required this.type,
    required this.linkList,
  });
  final String title;
  final String synopsis;
  final String image;
  final String type; // movie | series
  final List<PordaxLinkGroup> linkList;
}

class PordaxEpisode {
  const PordaxEpisode(this.title, this.link);
  final String title;
  final String link;
}

class PordaxSub {
  const PordaxSub(this.label, this.url);
  final String label;
  final String url;
}

class PordaxStream {
  const PordaxStream({
    required this.server,
    required this.link,
    required this.type,
    required this.quality,
    required this.subs,
    this.directUrl = '',
  });
  final String server;
  final String link; // Worker media-proxy playUrl
  final String type; // hls | mp4
  final String quality;
  final List<PordaxSub> subs;
  // Raw upstream file: queued as its own auto-next row beside the
  // proxy, never merged into it (proxy dead != file dead).
  final String directUrl;
}

/// Bounded JSON GET against the Worker /pordax/* contract. Returns
/// null on any failure (caller shows empty/retry, never a fake row).
Future<dynamic> _pordaxGet(String path, Map<String, String> query) async {
  // One retry: a cold Worker isolate / challenge refresh answered
  // slow or 502 once and the grid/detail sat empty with no second
  // chance (posts/meta are idempotent GETs; stream links re-sign).
  final dynamic first = await _pordaxGetOnce(path, query);
  if (first != null) return first;
  await Future<void>.delayed(const Duration(milliseconds: 600));
  return _pordaxGetOnce(path, query);
}

Future<dynamic> _pordaxGetOnce(String path, Map<String, String> query) async {
  final Uri url = Uri.parse('$adultWorkerUrl$path')
      .replace(queryParameters: query.isEmpty ? null : query);
  final HttpClient client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 12);
  try {
    final HttpClientRequest req = await client.getUrl(url);
    req.headers.set(HttpHeaders.acceptHeader, 'application/json');
    final HttpClientResponse res =
        await req.close().timeout(const Duration(seconds: 30));
    if (res.statusCode != 200) return null;
    final StringBuffer buf = StringBuffer();
    int bytes = 0;
    await for (final String chunk
        in res.transform(utf8.decoder).timeout(const Duration(seconds: 30))) {
      bytes += chunk.length;
      if (bytes > 4 * 1024 * 1024) return null;
      buf.write(chunk);
    }
    return jsonDecode(buf.toString());
  } catch (e) {
    if (kDebugMode) debugPrint('pordax $path failed: $e');
    return null;
  } finally {
    client.close(force: true);
  }
}

/// Worker replies are a bare list or {posts|items|results|data: [...]}.
List<dynamic> _pordaxRows(dynamic j) {
  if (j is List) return j;
  if (j is Map) {
    for (final String k in <String>['posts', 'items', 'results', 'data']) {
      final dynamic v = j[k];
      if (v is List) return v;
    }
  }
  return const <dynamic>[];
}

Map<String, dynamic> _pordaxMap(dynamic v) => v is Map
    ? v.map((dynamic k, dynamic val) => MapEntry<String, dynamic>('$k', val))
    : <String, dynamic>{};

/// Display platform for a Pordax section. Vivamax/TBONX posts carry
/// no platform field, so the provider slug (moviekhhd) leaked into
/// Source as the site name — the platform is the section itself.
String pordaxSectionName(String section) => switch (section) {
      'vivamax' => 'Vivamax',
      'tbonx' => 'TBONX',
      'anime' => 'Anime',
      _ => '',
    };

PordaxPost _pordaxPost(dynamic v, String section) {
  final Map<String, dynamic> m = _pordaxMap(v);
  final String sec =
      _str(m['section']).isEmpty ? section : _str(m['section']);
  return PordaxPost(
    title: _str(m['title']),
    link: _str(m['link']),
    image: _str(m['image'] ?? m['poster']),
    language: _str(m['language']),
    pill: _str(m['pill']),
    provider: _str(m['provider']),
    platform: _str(m['platform']).isNotEmpty
        ? _str(m['platform'])
        : pordaxSectionName(sec),
    section: sec,
  );
}

/// GET /pordax/platforms — logo refresh only; the grid stays the
/// exact 55 above even if the Worker list differs/fails.
Future<Map<String, String>> pordaxPlatformLogos() async {
  final dynamic j = await _pordaxGet('/pordax/platforms', const {});
  final Map<String, String> out = <String, String>{};
  for (final dynamic v in _pordaxRows(j)) {
    final Map<String, dynamic> m = _pordaxMap(v);
    final String slug = _str(m['slug']);
    String logo = _str(m['logo'] ?? m['image']);
    if (slug.isEmpty || logo.isEmpty) continue;
    if (logo.startsWith('/')) logo = 'https://pordax.pages.dev$logo';
    out[slug] = logo;
  }
  return out;
}

/// GET /pordax/posts?section=&platform=&filter=&page=
Future<List<PordaxPost>> pordaxPosts({
  required String section,
  String platform = '',
  String filter = '',
  int page = 1,
}) async {
  final dynamic j = await _pordaxGet('/pordax/posts', <String, String>{
    'section': section,
    if (platform.isNotEmpty) 'platform': platform,
    if (filter.isNotEmpty) 'filter': filter,
    'page': '$page',
  });
  final List<PordaxPost> posts = _cleanPordaxPosts(j, section);
  if (platform.isEmpty) return posts;
  // Worker posts carry no platform field (title/link/image/
  // provider only): stamp the requested platform so cards/detail
  // name it instead of showing a bare provider slug.
  String name = platform;
  for (final PordaxPlatform e in pordaxIndianPlatforms) {
    if (e.slug == platform) name = e.name;
  }
  return <PordaxPost>[
    for (final PordaxPost e in posts)
      if (e.platform.isNotEmpty)
        e
      else
        PordaxPost(
          title: e.title,
          link: e.link,
          image: e.image,
          language: e.language,
          pill: e.pill,
          provider: e.provider,
          platform: name,
          section: e.section,
        ),
  ];
}

/// One clean card per title: duplicate provider|link rows and
/// title-less rows never render (blank/junk cards), order kept.
List<PordaxPost> _cleanPordaxPosts(dynamic j, String section) {
  final Set<String> seen = <String>{};
  return <PordaxPost>[
    for (final dynamic v in _pordaxRows(j))
      if (_str(_pordaxMap(v)['link']).isNotEmpty &&
          // No provider = meta/stream can never resolve: a card
          // that opens to a dead detail is a fake row.
          _str(_pordaxMap(v)['provider']).isNotEmpty &&
          _str(_pordaxMap(v)['title']).trim().isNotEmpty &&
          seen.add(
              '${_str(_pordaxMap(v)['provider'])}|${_str(_pordaxMap(v)['link'])}'))
        _pordaxPost(v, section),
  ];
}

/// GET /pordax/search?q=&section=
Future<List<PordaxPost>> pordaxSearch(String q, {String section = ''}) async {
  if (q.trim().isEmpty) return const <PordaxPost>[];
  final dynamic j = await _pordaxGet('/pordax/search', <String, String>{
    'q': q.trim(),
    if (section.isNotEmpty) 'section': section,
  });
  return _cleanPordaxPosts(j, section);
}

/// Scraped SEO boilerplate is not a description: "Explore <title>
/// in Adult Web Series, All XXX Web Series with topics including
/// aagmaal...", "<title>: episode 6 information and cast details",
/// "Watch <title> online in HD on .... Explore episode N...".
/// Showing it as the storyline was the generic-description bug;
/// honest empty beats fake text.
String _cleanPordaxSynopsis(String raw) {
  final String t = raw.trim();
  if (t.isEmpty) return '';
  final String low = t.toLowerCase();
  if (low.startsWith('explore ') ||
      low.contains('information and cast details') ||
      low.contains('all xxx web series with topics') ||
      RegExp(r'^watch .+ online in hd on ').hasMatch(low) ||
      low.contains('explore episode')) {
    return '';
  }
  return t;
}

/// GET /pordax/meta?provider=&link=
Future<PordaxMeta?> pordaxMeta(String provider, String link) async {
  final dynamic j = await _pordaxGet('/pordax/meta', <String, String>{
    'provider': provider,
    'link': link,
  });
  final Map<String, dynamic> m =
      _pordaxMap(j is Map && j['meta'] is Map ? j['meta'] : j);
  if (m.isEmpty) return null;
  return PordaxMeta(
    title: _str(m['title']),
    synopsis: _cleanPordaxSynopsis(_str(m['synopsis'] ?? m['description'])),
    image: _str(m['image'] ?? m['poster']),
    type: _str(m['type']).isEmpty ? 'series' : _str(m['type']),
    linkList: <PordaxLinkGroup>[
      for (final dynamic v in _pordaxRows(m['linkList']))
        PordaxLinkGroup(
          title: _str(_pordaxMap(v)['title']),
          quality: _str(_pordaxMap(v)['quality']),
          episodesLink: _str(_pordaxMap(v)['episodesLink']),
          directLinks: <PordaxDirectLink>[
            for (final dynamic d in _pordaxRows(_pordaxMap(v)['directLinks']))
              if (_str(_pordaxMap(d)['link']).isNotEmpty)
                PordaxDirectLink(
                    _str(_pordaxMap(d)['title']),
                    _str(_pordaxMap(d)['link']),
                    playUrl: _str(_pordaxMap(d)['playUrl'])),
          ],
        ),
    ],
  );
}

/// GET /pordax/episodes?provider=&url=
Future<List<PordaxEpisode>> pordaxEpisodes(String provider, String url) async {
  final dynamic j = await _pordaxGet('/pordax/episodes', <String, String>{
    'provider': provider,
    'url': url,
  });
  return <PordaxEpisode>[
    for (final dynamic v in _pordaxRows(j))
      if (_str(_pordaxMap(v)['link']).isNotEmpty)
        PordaxEpisode(_str(_pordaxMap(v)['title']), _str(_pordaxMap(v)['link'])),
  ];
}

/// One sub per label (English first): the Worker ladder repeats
/// English as "[iv] eng" beside "English", and label-less rows are
/// unusable in the gear menu.
List<PordaxSub> _cleanPordaxSubs(dynamic raw) {
  final Set<String> seen = <String>{};
  final List<PordaxSub> out = <PordaxSub>[];
  for (final dynamic s in _pordaxRows(raw)) {
    // playUrl is the Worker media-proxy twin; url may be the raw
    // subtitle host (403 without the Pordax referer).
    final String url = _str(_pordaxMap(s)['playUrl']).isNotEmpty
        ? _str(_pordaxMap(s)['playUrl'])
        : _str(_pordaxMap(s)['url']);
    String label = _str(_pordaxMap(s)['label']).trim();
    if (url.isEmpty || label.isEmpty) continue;
    if (label.toLowerCase().contains('eng')) label = 'English';
    if (!seen.add(label.toLowerCase())) continue;
    out.add(PordaxSub(label, url));
  }
  out.sort((PordaxSub a, PordaxSub b) =>
      (a.label == 'English' ? 0 : 1).compareTo(b.label == 'English' ? 0 : 1));
  return out;
}

/// GET /pordax/stream?provider=&link=&type=
Future<List<PordaxStream>> pordaxStream(
    String provider, String link, String type) async {
  final dynamic j = await _pordaxGet('/pordax/stream', <String, String>{
    'provider': provider,
    'link': link,
    'type': type,
  });
  final Set<String> seenS = <String>{};
  final List<PordaxStream> out = <PordaxStream>[
    for (final dynamic v in _pordaxRows(j))
      if (_str(_pordaxMap(v)['link']).isNotEmpty &&
          !isAdStreamUrl(_str(_pordaxMap(v)['link'])) &&
          seenS.add(_str(_pordaxMap(v)['link'])))
        PordaxStream(
          server: _str(_pordaxMap(v)['server']),
          link: _str(_pordaxMap(v)['playUrl']).isNotEmpty
              ? _str(_pordaxMap(v)['playUrl'])
              : _str(_pordaxMap(v)['link']),
          type: _str(_pordaxMap(v)['type']),
          quality: _str(_pordaxMap(v)['quality']),
          directUrl: _str(_pordaxMap(v)['directLink']),
          subs: _cleanPordaxSubs(_pordaxMap(v)['subs']),
        ),
  ];
  // Best first, but a claimed 1440/2160 (upscale label, huge file)
  // must not be the first tap: it buffered black while the 1080
  // sibling plays. Effective rank caps at 1080; inside the cap the
  // lower claim wins the tie, higher claims stay as later options.
  int q(PordaxStream e) {
    final int raw =
        int.tryParse(e.quality.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
    return raw > 1080 ? 1080 : raw;
  }

  int rawQ(PordaxStream e) =>
      int.tryParse(e.quality.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
  final List<(int, PordaxStream)> ranked = <(int, PordaxStream)>[
    for (int i = 0; i < out.length; i++) (i, out[i])
  ]..sort(((int, PordaxStream) a, (int, PordaxStream) b) {
      final int c = q(b.$2).compareTo(q(a.$2));
      if (c != 0) return c;
      final int d = rawQ(a.$2).compareTo(rawQ(b.$2));
      return d != 0 ? d : a.$1.compareTo(b.$1);
    });
  return ranked.map(((int, PordaxStream) e) => e.$2).toList();
}
