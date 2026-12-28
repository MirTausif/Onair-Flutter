// Manga source adapters for Onair Flutter — STAGED SKELETON, not wired.
//
// Audit 2026-12-28 (lane C): neither the final-push set nor the
// nav-anime-dramarush set contains manga.dart / MangaScreen / any
// manga fetching. shell.dart only exposes an injectable `mangaPage`
// (index 11, no PIN to enter; null builder = blank SizedBox), and its
// comment promises a data-layer gate `mangaAdultAllowed()` in a
// manga.dart that does not exist in either set. This file is the
// adapter layer that manga.dart will sit on. It is deliberately
// pure Dart (no Flutter, no adult.dart import) so it cannot create an
// import cycle: the UI injects the HTTP fetcher (dart:io HttpClient /
// nativeHttpText, same as adult_fetch.dart) and an `adultAllowed`
// callback that manga.dart binds to AdultGate.open.
//
// Rules baked in here (Ruposh, standing):
//  - No catalogue: every title/chapter/page comes live from the
//    source website, like adult video already does.
//  - Manga tab entry needs NO adult PIN; adult manga is gated at
//    this data layer instead. Adult/uncertain sources are filtered
//    BEFORE any request is made, so a closed gate never even
//    touches an adult host.
//  - Dead sources are skipped, never shown as working: health is
//    probed, failures back off, search fan-out skips dead sources
//    and one source failing never fails the whole search.
//  - No API keys anywhere. MangaDex uses its public API keyless.
//
// Parsers are regex-based (the app has no html package; adult_fetch
// and show_fetch already parse this way). Madara/Themesia selectors
// below are the themes' standard markup — each registry site still
// needs a live probe before it is shown as working (see
// manga_registry.dart: engine starts `unknown` until probed).

import 'dart:async';
import 'dart:convert';

/// Theme/API family a source site runs on. One adapter serves every
/// site on that engine — that is how hundreds of VyseTV manga hosts
/// are covered without per-site code.
enum MangaEngine { madara, themesia, mangaDex, generic, nhentai, unknown }

/// Adult classification from registry evidence. `uncertain` is
/// fail-closed: treated as adult until a live check proves general,
/// so an unclassified host can never leak into the no-PIN tab.
enum MangaAdultClass { general, adult, uncertain }

enum MangaReaderMode { vertical, page }

class MangaSourceDef {
  const MangaSourceDef({
    required this.id,
    required this.name,
    required this.baseUrl,
    this.engine = MangaEngine.unknown,
    this.candidateEngine = MangaEngine.unknown,
    this.adultClass = MangaAdultClass.uncertain,
    this.language = 'en',
    this.oneSeries = false,
    this.infra = false,
  });

  /// Stable id (host slug); progress/health prefs key off this.
  final String id;
  final String name;

  /// Origin only, no trailing slash, e.g. https://mangadex.org
  final String baseUrl;
  final MangaEngine engine;

  /// Registry adapter guess (Madara/Themesia/generic). A candidate
  /// is NOT proven: it only orders probing. The source seats when
  /// probeUnknown full-chain-proves it (browse+details+pages).
  final MangaEngine candidateEngine;
  final MangaAdultClass adultClass;
  final String language;

  /// Single-title fan site (VyseTV one-series hosts): browse/search
  /// collapse to that one title's chapter list.
  final bool oneSeries;

  /// API/CDN/admin/duplicate/non-manga host from the 321-host
  /// registry (e.g. api.mangadex.org, uploads.mangadex.org,
  /// watchhentai.net video). Kept in the registry for completeness
  /// but never shown in the picker, probed, or searched as a
  /// source — the real source host (mangadex.org) covers it.
  final bool infra;

  bool get needsAdultGate => adultClass != MangaAdultClass.general;
}

class MangaTitle {
  const MangaTitle({
    required this.sourceId,
    required this.title,
    required this.url,
    this.coverUrl = '',
    this.latestChapter = '',
    this.adult = false,
  });

  final String sourceId;
  final String title;

  /// Source-site title page URL; also the stable title id.
  final String url;
  final String coverUrl;
  final String latestChapter;

  /// Per-title adult flag (e.g. MangaDex erotica/pornographic
  /// rating on a general source). Gated exactly like adult sources.
  final bool adult;
}

class MangaChapter {
  const MangaChapter({
    required this.sourceId,
    required this.titleUrl,
    required this.name,
    required this.url,
    this.number,
    this.dateLabel = '',
    this.adult = false,
  });

  final String sourceId;
  final String titleUrl;
  final String name;
  final String url;
  final double? number;
  final String dateLabel;

  /// Per-chapter adult flag (adult title on a general source, e.g.
  /// MangaDex erotica). pages() re-checks the gate with this, so
  /// closing the gate after details() cannot leak page images.
  final bool adult;
}

class MangaDetails {
  const MangaDetails({
    required this.title,
    this.description = '',
    this.genres = const <String>[],
    this.status = '',
    this.chapters = const <MangaChapter>[],
  });

  final MangaTitle title;
  final String description;
  final List<String> genres;
  final String status;

  /// Newest first, as sites list them; reader reverses for prev/next.
  final List<MangaChapter> chapters;
}

class MangaPageImage {
  const MangaPageImage(this.url, {this.headers = const <String, String>{}});

  final String url;

  /// Referer etc. some CDNs demand; reader passes these to Image.
  final Map<String, String> headers;
}

/// Reading progress for one title on one source. Persisted by the UI
/// layer (bridge getPref/setPref) via [MangaProgressStore].
class MangaProgress {
  const MangaProgress({
    required this.sourceId,
    required this.titleUrl,
    required this.chapterUrl,
    this.pageIndex = 0,
    this.scrollOffset = 0,
    this.updatedAtMs = 0,
  });

  final String sourceId;
  final String titleUrl;
  final String chapterUrl;

  /// Page mode position; vertical mode uses [scrollOffset] plus the
  /// first visible page in [pageIndex] so mode switches keep place.
  final int pageIndex;
  final double scrollOffset;
  final int updatedAtMs;

  String get key => 'mangaProg:$sourceId:$titleUrl';

  Map<String, Object?> toJson() => <String, Object?>{
        's': sourceId,
        't': titleUrl,
        'c': chapterUrl,
        'p': pageIndex,
        'o': scrollOffset,
        'u': updatedAtMs,
      };

  static MangaProgress? fromJson(Map<String, Object?> j) {
    final Object? s = j['s'];
    final Object? t = j['t'];
    final Object? c = j['c'];
    if (s is! String || t is! String || c is! String) return null;
    return MangaProgress(
      sourceId: s,
      titleUrl: t,
      chapterUrl: c,
      pageIndex: (j['p'] as num?)?.toInt() ?? 0,
      scrollOffset: (j['o'] as num?)?.toDouble() ?? 0,
      updatedAtMs: (j['u'] as num?)?.toInt() ?? 0,
    );
  }
}

abstract class MangaProgressStore {
  Future<MangaProgress?> load(String sourceId, String titleUrl);
  Future<void> save(MangaProgress progress);
  Future<List<MangaProgress>> recent({int limit = 30});
}

/// Reader prefs are data only here; manga.dart owns the widgets
/// (vertical ListView + page PageView, both pinch/double-tap zoom
/// via InteractiveViewer, next-chapter preload).
class MangaReaderPrefs {
  const MangaReaderPrefs({
    this.mode = MangaReaderMode.vertical,
    this.zoom = 1.0,
    this.fitWidth = true,
  });

  final MangaReaderMode mode;
  final double zoom;
  final bool fitWidth;
}

// ---------------------------------------------------------------------
// Transport (injected; this file never opens a socket itself)
// ---------------------------------------------------------------------

class MangaHttpResult {
  const MangaHttpResult(this.status, this.body, {this.finalUrl = ''});

  final int status;
  final String body;
  final String finalUrl;

  bool get ok => status >= 200 && status < 300 && body.isNotEmpty;

  /// 404/410 proves dead ONLY for the host root. A 404 on a guessed
  /// adapter path (/manga/page/1/, a search URL) proves nothing
  /// about the host — the slug may simply differ — so search/probe
  /// must never mark a source proven-dead from a path 404.
  /// Timeout/403/Cloudflare is blocked/unverified, never dead.
  bool get provenDead => status == 404 || status == 410;

  bool get blocked => status == 403 || status == 429 || status == 503;
}

/// UI supplies this over dart:io HttpClient (desktop UA, redirects,
/// gzip) with nativeHttpText fallback for Cloudflare-ish hosts,
/// mirroring adult_fetch.dart. Must apply its own timeout.
typedef MangaFetch = Future<MangaHttpResult> Function(
  Uri url, {
  Map<String, String> headers,
  String? postBody,
});

class MangaSourceException implements Exception {
  const MangaSourceException(this.sourceId, this.message, {this.status = 0});

  final String sourceId;
  final String message;
  final int status;

  @override
  String toString() => 'MangaSourceException($sourceId, $status, $message)';
}

// ---------------------------------------------------------------------
// Adapter interface
// ---------------------------------------------------------------------

abstract class MangaAdapter {
  MangaAdapter(this.def, this.fetch, {required this.adultAllowed});

  final MangaSourceDef def;
  final MangaFetch fetch;

  /// Bound by manga.dart to `() => AdultGate.open`. Checked before
  /// every request that could return adult material.
  final bool Function() adultAllowed;

  String get id => def.id;

  /// Latest-updates listing, 1-based page. Empty = end / no results.
  Future<List<MangaTitle>> browse(int page);

  Future<List<MangaTitle>> search(String query, int page);

  /// Category/genre listing, 1-based page. Default falls back to
  /// searching the category word; theme adapters override with
  /// the site's real genre archive paths.
  Future<List<MangaTitle>> category(String genre, int page) =>
      search(genre, page);

  /// Title page + full chapter list (newest first).
  Future<MangaDetails> details(MangaTitle title);

  /// Ordered page images for one chapter.
  Future<List<MangaPageImage>> pages(MangaChapter chapter);

  /// Cheap liveness probe for the source picker / dead-skip.
  /// Page 1 of browse must parse to at least 3 titles — one
  /// stray anchor (header/logo link) is not proof a listing
  /// works. Seating a NEW engine needs the full chain instead
  /// (see MangaRegistry.probeUnknown).
  Future<bool> probe() async {
    final List<MangaTitle> first = await browse(1);
    return first.length >= 3;
  }

  void guardAdult() {
    if (def.needsAdultGate && !adultAllowed()) {
      throw MangaSourceException(id, 'adult gate closed');
    }
  }

  /// Source gate + per-title/chapter flag (adult title on a general
  /// source). Checked in details()/pages() so a gate closed after
  /// search still blocks the fetch.
  void guardTitle(bool adult) {
    if ((adult || def.needsAdultGate) && !adultAllowed()) {
      throw MangaSourceException(id, 'adult gate closed');
    }
  }

  static int clampPage(int page) => page < 1 ? 1 : page;

  Future<String> getHtml(Uri url, {Map<String, String>? headers}) async {
    guardAdult();
    final MangaHttpResult r =
        await fetch(url, headers: headers ?? const <String, String>{});
    if (!r.ok) {
      throw MangaSourceException(id, 'HTTP ${r.status}', status: r.status);
    }
    return r.body;
  }

  Uri uri(String path) => Uri.parse('${def.baseUrl}$path');

  /// Resolve a scraped href/src. Returns '' for non-navigable
  /// values (empty, data:, javascript:, mailto:, bare #fragment)
  /// so callers never fabricate a cover/page URL from nothing.
  /// Relative paths resolve against [base] (the page they were
  /// scraped from) when given, else the origin — a bare
  /// `chapter-2/` or `../page.jpg` resolved against the origin
  /// alone lands on the wrong URL.
  String abs(String href, [String? base]) {
    final String h = href.trim().replaceAll('&amp;', '&');
    if (h.isEmpty || h.startsWith('#')) return '';
    final String lower = h.toLowerCase();
    if (lower.startsWith('data:') ||
        lower.startsWith('javascript:') ||
        lower.startsWith('mailto:') ||
        lower.startsWith('tel:')) {
      return '';
    }
    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      return h.replaceAll(' ', '%20');
    }
    if (h.startsWith('//')) return 'https:${h.replaceAll(' ', '%20')}';
    try {
      final Uri resolved =
          Uri.parse(base ?? '${def.baseUrl}/').resolve(h);
      if (resolved.scheme != 'http' && resolved.scheme != 'https') {
        return '';
      }
      return resolved.toString().replaceAll(' ', '%20');
    } catch (_) {
      return '';
    }
  }
}

// ---------------------------------------------------------------------
// Shared regex parsing helpers (no html package in the app)
// ---------------------------------------------------------------------

String mangaStripTags(String html) {
  String out = html
      .replaceAll(RegExp(r'<script[\s\S]*?</script>', caseSensitive: false), ' ')
      .replaceAll(RegExp(r'<style[\s\S]*?</style>', caseSensitive: false), ' ')
      .replaceAll(RegExp(r'<[^>]+>'), ' ');
  // Numeric entities (&#8217; &#x2019;) are how WordPress titles
  // carry quotes/dashes; leaving them raw seats '&#8217;' in cards
  // and breaks cross-source title dedupe.
  out = out.replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (Match m) {
    final int? v = int.tryParse(m.group(1)!, radix: 16);
    return (v == null || v > 0x10FFFF) ? '' : String.fromCharCode(v);
  });
  out = out.replaceAllMapped(RegExp(r'&#(\d+);'), (Match m) {
    final int? v = int.tryParse(m.group(1)!);
    return (v == null || v > 0x10FFFF) ? '' : String.fromCharCode(v);
  });
  return out
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&') // last: never double-unescape
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

String? mangaAttr(String tag, String name) {
  // Attribute-name boundary: without it, asking for `src` matches
  // the tail of `data-src=` and `href` matches `data-href=`.
  // Unquoted values (href=/manga/x/) are legal HTML and some
  // minified themes emit them.
  final RegExp re = RegExp(
    r'(?:^|\s)' + name + r'''\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))''',
    caseSensitive: false,
  );
  final RegExpMatch? m = re.firstMatch(tag);
  if (m == null) return null;
  final String v = (m.group(1) ?? m.group(2) ?? m.group(3) ?? '')
      .trim()
      .replaceAll('&amp;', '&');
  return v.isEmpty ? null : v;
}

/// Lazy-load aware cover/page src: data-src wins over placeholder
/// src. srcset picks the LARGEST candidate by its w/x descriptor
/// (candidate order is not guaranteed; URLs may contain commas,
/// e.g. Cloudinary transforms, so never split naively on ',').
String? mangaImgSrc(String imgTag) {
  for (final String name in <String>[
    'data-src',
    'data-lazy-src',
    'data-original',
    'srcset',
    'data-srcset',
    'src',
  ]) {
    final String? v = mangaAttr(imgTag, name);
    if (v == null) continue;
    final String? url =
        name.contains('srcset') ? _largestSrcsetCandidate(v) : v;
    if (url == null || url.startsWith('data:')) continue;
    // A placeholder in data-src must not shadow the real src:
    // returning it made callers drop the cover entirely.
    if (mangaIsPlaceholderImage(url)) continue;
    return url;
  }
  return null;
}

String? _largestSrcsetCandidate(String srcset) {
  String? best;
  double bestScore = -1;
  // Candidate = URL token + descriptor. \S+ keeps commas inside
  // the URL; the descriptor follows whitespace.
  for (final RegExpMatch m in RegExp(r'(\S+)\s+(\d+(?:\.\d+)?)(w|x)')
      .allMatches(srcset)) {
    final String url = m.group(1)!;
    if (url.startsWith('data:')) continue;
    double score = double.tryParse(m.group(2)!) ?? 0;
    if (m.group(3) == 'x') score *= 1000;
    if (score > bestScore) {
      bestScore = score;
      best = url;
    }
  }
  if (best != null) return best;
  // No descriptors: last candidate, comma-separated.
  final List<String> parts = srcset.split(',');
  for (int i = parts.length - 1; i >= 0; i--) {
    final String url = parts[i].trim().split(RegExp(r'\s+')).first;
    if (url.isNotEmpty && !url.startsWith('data:')) return url;
  }
  return null;
}

/// Placeholder/spinner image, by file name only — a real page URL
/// that merely contains 'loading' in its slug, or a legit .gif
/// page, must survive.
bool mangaIsPlaceholderImage(String url) {
  final String base = url.toLowerCase().split('?').first.split('/').last;
  return base.contains('loading') ||
      base.contains('placeholder') ||
      base.contains('spinner') ||
      base == 'blank.gif' ||
      base == 'blank.png' ||
      base == '1x1.gif' ||
      base == '1x1.png';
}

/// Inner HTML of the <div> whose opening tag matches [marker],
/// found by counting nested <div> depth. A non-greedy regex to
/// the first </div></div> truncates wrapped page images and
/// nested description markup.
String? mangaDivScope(String html, RegExp marker) {
  final RegExpMatch? m = marker.firstMatch(html);
  if (m == null) return null;
  final int openEnd = html.indexOf('>', m.start);
  if (openEnd < 0) return null;
  int depth = 1;
  int i = openEnd + 1;
  final RegExp tagRe = RegExp(r'<div\b|</div\s*>', caseSensitive: false);
  while (true) {
    final RegExpMatch? t = tagRe.firstMatch(html.substring(i));
    if (t == null) return html.substring(openEnd + 1);
    if (t.group(0)!.startsWith('</')) {
      depth--;
      if (depth == 0) return html.substring(openEnd + 1, i + t.start);
    } else {
      depth++;
    }
    i += t.end;
  }
}

double? mangaChapterNumber(String name) {
  final String clean = name.replaceAll(',', '');
  // Prefer the number after a chapter keyword: 'Vol.2 Chapter 10'
  // is 10, '2024 Special Chapter 5' is 5 — not the first number.
  final RegExpMatch? kw = RegExp(
    // \b matters: without it 'March 2024' reads chapter 2024
    // ('ch' inside March) and 'Step 3' reads episode 3.
    r'\b(?:chapter|chap|ch|episode|ep)\.?\s*(\d+(?:\.\d+)?)|#\s*(\d+(?:\.\d+)?)',
    caseSensitive: false,
  ).firstMatch(clean);
  if (kw != null) return double.tryParse(kw.group(1) ?? kw.group(2)!);
  final RegExpMatch? m = RegExp(r'(\d+(?:\.\d+)?)').firstMatch(clean);
  return m == null ? null : double.tryParse(m.group(1)!);
}

/// Cross-source dedupe key for the mixed feed: same work on five
/// websites is one card. Unicode letters/numbers only — the old
/// [^a-z0-9] strip made every Japanese/Thai title key '' (dropped
/// from the feed) and 'Pokémon' collide with 'Pokmon'. A title
/// with no letters at all falls back to its URL, never ''.
String mangaTitleDedupeKey(MangaTitle t) {
  final String key = t.title
      .toLowerCase()
      .replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), '');
  return key.isEmpty ? 'url:${t.url}' : key;
}

List<MangaTitle> mangaDedupeTitles(List<MangaTitle> items) {
  final Set<String> seen = <String>{};
  final List<MangaTitle> out = <MangaTitle>[];
  for (final MangaTitle t in items) {
    if (t.title.isEmpty || t.url.isEmpty) continue;
    if (seen.add(t.url)) out.add(t);
  }
  return out;
}

/// Page URLs from a `"images":[...]` JSON blob (Themesia
/// ts_reader, some Madara reader scripts). The array end is found
/// by scanning with string/escape awareness — indexOf(']') cuts
/// the array at a ']' inside a URL and jsonDecode then fails,
/// silently dropping every page to the img fallback.
List<String> mangaImagesJsonUrls(String html) {
  final RegExpMatch? start = RegExp(r'"images"\s*:\s*\[').firstMatch(html);
  if (start == null) return const <String>[];
  final int arrStart = start.end - 1;
  int depth = 0;
  bool inString = false;
  bool escaped = false;
  for (int i = arrStart; i < html.length; i++) {
    final String ch = html[i];
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (ch == r'\') {
        escaped = true;
      } else if (ch == '"') {
        inString = false;
      }
      continue;
    }
    if (ch == '"') {
      inString = true;
    } else if (ch == '[') {
      depth++;
    } else if (ch == ']') {
      depth--;
      if (depth == 0) {
        try {
          final Object? decoded =
              jsonDecode(html.substring(arrStart, i + 1));
          if (decoded is List) {
            return <String>[
              for (final Object? u in decoded)
                if (u is String && u.isNotEmpty) u,
            ];
          }
        } on FormatException {
          return const <String>[];
        }
        return const <String>[];
      }
    }
  }
  return const <String>[];
}

List<MangaChapter> mangaDedupeChapters(List<MangaChapter> items) {
  final Set<String> seen = <String>{};
  final List<MangaChapter> out = <MangaChapter>[];
  for (final MangaChapter c in items) {
    if (c.url.isEmpty) continue;
    if (seen.add(c.url)) out.add(c);
  }
  return out;
}

// ---------------------------------------------------------------------
// Madara (WordPress wp-manga theme — hundreds of scanlator sites)
// ---------------------------------------------------------------------


/// Shared adult-evidence classifier (adult-leak fix 2026-12-28).
/// A general host can list explicit rows (live: comizy.io
/// Demon Slayer search seated explicit MangaBuddy rows with
/// Hentai/18+ OFF because listing parsers discarded genre/tag
/// evidence and the title alone carried no marker). Evidence =
/// card/inner HTML, title, URL, genres/tags, description.
/// explicit: Adult/Smut/Erotica/Hentai/18+/NSFW/pornographic...
/// probable: Ecchi/Doujinshi/Suggestive (needs gate, fail-closed).
/// Word boundaries matter: "Adulting" and "Mature Romance" and
/// "Solo Leveling" are NOT evidence; "mature" alone never gates.
class MangaAdultEvidence {
  const MangaAdultEvidence(this.explicit, this.probable);
  final bool explicit;
  final bool probable;
  bool get needsGate => explicit || probable;
}

final RegExp _mangaExplicitEvidence = RegExp(
  r'(?<![a-z0-9])(adult|smut|erotica|erotic|hentai|nsfw|pornographic|porn|xxx|18\+|r-?18|uncensored adult)(?![a-z0-9])',
  caseSensitive: false,
);
final RegExp _mangaProbableEvidence = RegExp(
  r'(?<![a-z0-9])(ecchi|doujinshi|suggestive)(?![a-z0-9])',
  caseSensitive: false,
);

MangaAdultEvidence mangaClassifyAdultEvidence(String evidence) {
  if (evidence.isEmpty) return const MangaAdultEvidence(false, false);
  // URL slugs use -/_ as separators: normalise so /genre/adult/
  // and adult-manga count, while adulting still cannot match.
  final String norm = evidence.toLowerCase().replaceAll(RegExp(r'[-_/]+'), ' ');
  return MangaAdultEvidence(
    _mangaExplicitEvidence.hasMatch(norm),
    _mangaProbableEvidence.hasMatch(norm),
  );
}

class MadaraAdapter extends MangaAdapter {
  MadaraAdapter(super.def, super.fetch, {required super.adultAllowed});

  Future<List<MangaTitle>> _firstListing(List<String> paths) async {
    Object? lastError;
    for (final String path in paths) {
      try {
        final List<MangaTitle> titles =
            _parseListing(await getHtml(uri(path)));
        if (titles.isNotEmpty) return titles;
      } catch (e) {
        lastError = e;
        if (e is MangaSourceException &&
            (e.status == 403 || e.status == 429 || e.status == 503)) {
          rethrow;
        }
      }
    }
    if (lastError != null) throw lastError;
    return const <MangaTitle>[];
  }

  @override
  Future<List<MangaTitle>> browse(int page) {
    final int p = MangaAdapter.clampPage(page);
    // Madara slug varies (manga/series/comic/read); try the
    // standard archives in order, first parse wins.
    return _firstListing(<String>[
      '/manga/page/$p/?m_orderby=latest',
      '/series/page/$p/?m_orderby=latest',
      '/comic/page/$p/?m_orderby=latest',
      '/manga/?m_orderby=latest&page=$p',
      '/page/$p/',
    ]);
  }

  @override
  Future<List<MangaTitle>> search(String query, int page) {
    final int p = MangaAdapter.clampPage(page);
    final String q = Uri.encodeQueryComponent(query.trim());
    return _firstListing(<String>[
      '/?s=$q&post_type=wp-manga&paged=$p',
      '/page/$p/?s=$q&post_type=wp-manga',
    ]);
  }

  @override
  Future<List<MangaTitle>> category(String genre, int page) {
    final int p = MangaAdapter.clampPage(page);
    final String slug = genre
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    return _firstListing(<String>[
      '/manga-genre/$slug/page/$p/',
      '/genre/$slug/page/$p/',
      '/genres/$slug/page/$p/',
    ]);
  }

  List<MangaTitle> _parseListing(String html) {
    final List<MangaTitle> out = <MangaTitle>[];
    // Each card: <div class="page-item-detail"> … title link …
    // <img …> … chapter link. Attribute order/quotes vary per
    // site and the title slug is not always /manga/ (series/comic/
    // read are common), so parse <a> tags + attrs, not one regex.
    // Split on the class ATTRIBUTE only: the theme CSS also
    // contains '.page-item-detail' selectors, and splitting on
    // the bare string seated a fake first card (site-name title,
    // header link) ahead of the real listing (live: euphoriascan
    // 11 titles for 10 cards).
    final List<String> cards =
        html.split(RegExp(r'class="[^"]*page-item-detail'));
    for (int i = 1; i < cards.length; i++) {
      final String card = cards[i];
      String href = '';
      String title = '';
      for (final RegExpMatch a
          in RegExp(r'<a\b[^>]*>', caseSensitive: false).allMatches(card)) {
        final String tag = a.group(0)!;
        final String? h = mangaAttr(tag, 'href');
        if (h == null) continue;
        final bool titlePath = RegExp(
          r'/(manga|series|comics?|read|title|webtoon|manhwa|manhua|doujin|hentai|porncomic|webcomic)/[^/]+',
          caseSensitive: false,
        ).hasMatch(h);
        if (!titlePath) continue;
        // Skip chapter links inside the card (…/chapter-12/).
        if (RegExp(r'(chapter|chap)[-_/]?\d', caseSensitive: false).hasMatch(h)) {
          continue;
        }
        href = h;
        title = mangaAttr(tag, 'title') ?? '';
        break;
      }
      if (href.isEmpty) continue;
      if (title.isEmpty) {
        final RegExpMatch? postTitle = RegExp(
          r'class="post-title[^"]*"[^>]*>[\s\S]*?<a\b[^>]*>([\s\S]*?)</a>',
          caseSensitive: false,
        ).firstMatch(card);
        if (postTitle != null) title = mangaStripTags(postTitle.group(1)!);
      }
      final RegExpMatch? img =
          RegExp(r'<img\b[^>]*>', caseSensitive: false).firstMatch(card);
      if (title.isEmpty && img != null) {
        title = mangaAttr(img.group(0)!, 'alt') ?? '';
      }
      if (title.isEmpty) continue;
      final String cover =
          img == null ? '' : abs(mangaImgSrc(img.group(0)!) ?? '');
      final RegExpMatch? chap = RegExp(
        r'class="chapter[^"]*"[^>]*>\s*<a\b[^>]*>([^<]+)</a>',
        caseSensitive: false,
      ).firstMatch(card);
      out.add(MangaTitle(
        sourceId: id,
        title: mangaStripTags(title),
        url: abs(href),
        coverUrl: mangaIsPlaceholderImage(cover) ? '' : cover,
        latestChapter:
            chap == null ? '' : mangaStripTags(chap.group(1)!),
        adult: def.needsAdultGate ||
            mangaClassifyAdultEvidence('$title $href $card').needsGate,
      ));
    }
    return mangaDedupeTitles(out);
  }

  @override
  Future<MangaDetails> details(MangaTitle title) async {
    guardTitle(title.adult);
    final String html = await getHtml(Uri.parse(title.url));
    List<MangaChapter> chapters =
        _parseChapters(html, title.url, title.adult);
    if (chapters.isEmpty) {
      // Modern Madara loads chapters via AJAX; the title page HTML
      // then has no chapter rows at all.
      chapters = await _ajaxChapters(title.url, title.adult);
    }
    final String? desc = mangaDivScope(
      html,
      RegExp(r'<div\b[^>]*class="[^"]*summary__content', caseSensitive: false),
    );
    return MangaDetails(
      title: title,
      description: desc == null ? '' : mangaStripTags(desc),
      chapters: chapters,
    );
  }

  Future<List<MangaChapter>> _ajaxChapters(
      String titleUrl, bool adult) async {
    guardTitle(adult);
    final String base =
        titleUrl.endsWith('/') ? titleUrl : '$titleUrl/';
    final MangaHttpResult r = await fetch(
      Uri.parse('${base}ajax/chapters/'),
      headers: const <String, String>{
        'X-Requested-With': 'XMLHttpRequest',
      },
      postBody: '',
    );
    if (!r.ok) return const <MangaChapter>[];
    return _parseChapters(r.body, titleUrl, adult);
  }

  List<MangaChapter> _parseChapters(
      String html, String titleUrl, bool adult) {
    final List<MangaChapter> out = <MangaChapter>[];
    final RegExp re = RegExp(
      // Wrapper divs between <li> and <a> are common; tempered
      // scan stops at </li> so a chapter row without a link can
      // never steal the next row's anchor.
      r'<li\b[^>]*class="[^"]*wp-manga-chapter[^"]*"[^>]*>(?:(?!</li>)[\s\S])*?(<a\b[^>]*>)([\s\S]*?)</a>',
      caseSensitive: false,
    );
    for (final RegExpMatch m in re.allMatches(html)) {
      final String? href = mangaAttr(m.group(1)!, 'href');
      if (href == null) continue;
      // Drop the release-date span before stripping tags, or the
      // chapter name becomes 'Chapter 2 Jan 1'.
      final String inner = m.group(2)!.replaceAll(
        RegExp(
          r'<span\b[^>]*class="[^"]*chapter-release-date[^"]*"[^>]*>[\s\S]*?</span>',
          caseSensitive: false,
        ),
        ' ',
      );
      final String name = mangaStripTags(inner);
      out.add(MangaChapter(
        sourceId: id,
        titleUrl: titleUrl,
        name: name,
        url: abs(href, titleUrl),
        number: mangaChapterNumber(name),
        adult: adult || def.needsAdultGate,
      ));
    }
    return mangaDedupeChapters(out);
  }

  @override
  Future<List<MangaPageImage>> pages(MangaChapter chapter) async {
    guardTitle(chapter.adult);
    final String html = await getHtml(Uri.parse(chapter.url));
    // Scope to the reading-content div by depth counting; falling
    // back to the whole page would seat logos/related thumbs as
    // pages. Some Madara variants name it page-break wrappers or
    // ship pages only in an "images" JSON blob — try those before
    // honest failure (next source), never the whole page.
    final String? scope = mangaDivScope(
          html,
          RegExp(r'<div\b[^>]*class="[^"]*reading-content',
              caseSensitive: false),
        ) ??
        mangaDivScope(
          html,
          RegExp(r'<div\b[^>]*class="[^"]*page-break',
              caseSensitive: false),
        );
    final List<MangaPageImage> out = <MangaPageImage>[];
    final Set<String> seen = <String>{};
    if (scope == null) {
      for (final String u in mangaImagesJsonUrls(html)) {
        final String url = abs(u, chapter.url);
        if (url.isEmpty || mangaIsPlaceholderImage(url)) continue;
        if (!seen.add(url)) continue;
        out.add(MangaPageImage(url,
            headers: <String, String>{'Referer': '${def.baseUrl}/'}));
      }
      if (out.isEmpty) {
        throw MangaSourceException(id, 'no reading-content parsed');
      }
      return out;
    }
    for (final RegExpMatch m
        in RegExp(r'<img\b[^>]*>', caseSensitive: false).allMatches(scope)) {
      final String? src = mangaImgSrc(m.group(0)!);
      if (src == null) continue;
      final String url = abs(src, chapter.url);
      if (url.isEmpty || mangaIsPlaceholderImage(url)) continue;
      if (!seen.add(url)) continue;
      out.add(MangaPageImage(url,
          headers: <String, String>{'Referer': '${def.baseUrl}/'}));
    }
    if (out.isEmpty) {
      throw MangaSourceException(id, 'no pages parsed');
    }
    return out;
  }
}

// ---------------------------------------------------------------------
// Themesia (manga/manhwa aggregator theme)
// ---------------------------------------------------------------------

class ThemesiaAdapter extends MangaAdapter {
  ThemesiaAdapter(super.def, super.fetch, {required super.adultAllowed});

  Future<List<MangaTitle>> _firstListing(List<String> paths) async {
    Object? lastError;
    for (final String path in paths) {
      try {
        final List<MangaTitle> titles =
            _parseListing(await getHtml(uri(path)));
        if (titles.isNotEmpty) return titles;
      } catch (e) {
        lastError = e;
        if (e is MangaSourceException &&
            (e.status == 403 || e.status == 429 || e.status == 503)) {
          rethrow;
        }
      }
    }
    if (lastError != null) throw lastError;
    return const <MangaTitle>[];
  }

  @override
  Future<List<MangaTitle>> browse(int page) {
    final int p = MangaAdapter.clampPage(page);
    return _firstListing(<String>[
      '/manga/?order=update&page=$p',
      '/manga/page/$p/?order=update',
      '/page/$p/',
    ]);
  }

  @override
  Future<List<MangaTitle>> search(String query, int page) {
    final int p = MangaAdapter.clampPage(page);
    final String q = Uri.encodeQueryComponent(query.trim());
    return _firstListing(<String>[
      '/page/$p/?s=$q',
      '/?s=$q&paged=$p',
    ]);
  }

  @override
  Future<List<MangaTitle>> category(String genre, int page) {
    final int p = MangaAdapter.clampPage(page);
    final String slug = genre
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    return _firstListing(<String>[
      '/genres/$slug/page/$p/',
      '/genre/$slug/page/$p/',
      '/manga-genre/$slug/page/$p/',
    ]);
  }

  List<MangaTitle> _parseListing(String html) {
    final List<MangaTitle> out = <MangaTitle>[];
    // Card: <div class="bsx …"><a href title><img …><div class="tt">…
    // Extra classes on bsx and either attribute order are common.
    final RegExp re = RegExp(
      r'class="[^"]*\bbsx\b[^"]*"[^>]*>\s*(<a\b[^>]*>)([\s\S]*?)</a>',
      caseSensitive: false,
    );
    for (final RegExpMatch m in re.allMatches(html)) {
      final String? href = mangaAttr(m.group(1)!, 'href');
      if (href == null) continue;
      String title = mangaAttr(m.group(1)!, 'title') ?? '';
      final String inner = m.group(2)!;
      if (title.isEmpty) {
        final RegExpMatch? tt = RegExp(
          r'class="[^"]*\btt\b[^"]*"[^>]*>([\s\S]*?)</div>',
          caseSensitive: false,
        ).firstMatch(inner);
        if (tt != null) title = mangaStripTags(tt.group(1)!);
      }
      if (title.isEmpty) continue;
      final RegExpMatch? img =
          RegExp(r'<img\b[^>]*>', caseSensitive: false).firstMatch(inner);
      final String cover =
          img == null ? '' : abs(mangaImgSrc(img.group(0)!) ?? '');
      final RegExpMatch? chap = RegExp(
        r'class="[^"]*\bepxs\b[^"]*"[^>]*>([^<]+)<',
        caseSensitive: false,
      ).firstMatch(inner);
      out.add(MangaTitle(
        sourceId: id,
        title: mangaStripTags(title),
        url: abs(href),
        coverUrl: mangaIsPlaceholderImage(cover) ? '' : cover,
        latestChapter:
            chap == null ? '' : mangaStripTags(chap.group(1)!),
        adult: def.needsAdultGate ||
            mangaClassifyAdultEvidence('$title $href $inner').needsGate,
      ));
    }
    return mangaDedupeTitles(out);
  }

  @override
  Future<MangaDetails> details(MangaTitle title) async {
    guardTitle(title.adult);
    final String html = await getHtml(Uri.parse(title.url));
    final List<MangaChapter> chapters = <MangaChapter>[];
    // #chapterlist rows: <li data-num="12"><a href><span class=
    // "chapternum">Chapter 12</span><span class="chapterdate">…
    final RegExp re = RegExp(
      // Live markup is <li data-num><div class="chbox"><div
      // class="eph-num"><a …> on ngomik/komikstation/komiktap —
      // requiring <li>\s*<a> parsed 0 chapters on a working
      // listing. Tempered scan cannot cross into the next row.
      r'''<li\b[^>]*data-num=["']([^"']*)["'][^>]*>(?:(?!</li>)[\s\S])*?(<a\b[^>]*>)([\s\S]*?)</a>''',
      caseSensitive: false,
    );
    for (final RegExpMatch m in re.allMatches(html)) {
      final String? href = mangaAttr(m.group(2)!, 'href');
      if (href == null) continue;
      final String inner = m.group(3)!;
      final RegExpMatch? nameM = RegExp(
        r'class="[^"]*chapternum[^"]*"[^>]*>([^<]+)<',
        caseSensitive: false,
      ).firstMatch(inner);
      final RegExpMatch? dateM = RegExp(
        r'class="[^"]*chapterdate[^"]*"[^>]*>([^<]+)<',
        caseSensitive: false,
      ).firstMatch(inner);
      final String name = nameM == null
          ? mangaStripTags(inner)
          : mangaStripTags(nameM.group(1)!);
      chapters.add(MangaChapter(
        sourceId: id,
        titleUrl: title.url,
        name: name,
        url: abs(href, title.url),
        number: double.tryParse(m.group(1) ?? '') ??
            mangaChapterNumber(name),
        dateLabel: dateM == null ? '' : mangaStripTags(dateM.group(1)!),
        adult: title.adult || def.needsAdultGate,
      ));
    }
    if (chapters.isEmpty) {
      // Older Themesia rows carry no data-num; the chapternum
      // span inside the anchor is the stable marker.
      final RegExp fb = RegExp(
        r'(<a\b[^>]*>)\s*<span\b[^>]*class="[^"]*chapternum[^"]*"[^>]*>([^<]+)</span>',
        caseSensitive: false,
      );
      for (final RegExpMatch m in fb.allMatches(html)) {
        final String? href = mangaAttr(m.group(1)!, 'href');
        if (href == null) continue;
        final String name = mangaStripTags(m.group(2)!);
        chapters.add(MangaChapter(
          sourceId: id,
          titleUrl: title.url,
          name: name,
          url: abs(href, title.url),
          number: mangaChapterNumber(name),
          adult: title.adult || def.needsAdultGate,
        ));
      }
    }
    final String? desc = mangaDivScope(
      html,
      RegExp(r'<div\b[^>]*class="[^"]*entry-content', caseSensitive: false),
    );
    return MangaDetails(
      title: title,
      description: desc == null ? '' : mangaStripTags(desc),
      chapters: mangaDedupeChapters(chapters),
    );
  }

  @override
  Future<List<MangaPageImage>> pages(MangaChapter chapter) async {
    guardTitle(chapter.adult);
    final String html = await getHtml(Uri.parse(chapter.url));
    final List<String> urls = <String>[
      // Preferred: ts_reader.run({... "images":[...]}) JSON blob,
      // decoded as JSON so relative URLs and \/ escapes resolve.
      for (final String u in mangaImagesJsonUrls(html))
        abs(u, chapter.url),
    ];
    if (urls.isEmpty) {
      final String? scope = mangaDivScope(
        html,
        RegExp(r'<div\b[^>]*id="readerarea"', caseSensitive: false),
      );
      if (scope != null) {
        for (final RegExpMatch m in RegExp(r'<img\b[^>]*>',
                caseSensitive: false)
            .allMatches(scope)) {
          final String? src = mangaImgSrc(m.group(0)!);
          if (src != null) urls.add(abs(src, chapter.url));
        }
      }
    }
    final List<MangaPageImage> out = <MangaPageImage>[];
    final Set<String> seen = <String>{};
    for (final String url in urls) {
      if (url.isEmpty || mangaIsPlaceholderImage(url)) continue;
      if (!seen.add(url)) continue;
      out.add(MangaPageImage(url,
          headers: <String, String>{'Referer': '${def.baseUrl}/'}));
    }
    if (out.isEmpty) {
      throw MangaSourceException(id, 'no pages parsed');
    }
    return out;
  }
}

// ---------------------------------------------------------------------
// MangaDex (public API, keyless; adult ratings only when gate open)
// ---------------------------------------------------------------------

class MangaDexAdapter extends MangaAdapter {
  MangaDexAdapter(super.def, super.fetch, {required super.adultAllowed});

  static const String _api = 'https://api.mangadex.org';

  // Gate closed = safe ONLY. Suggestive is probable-adult
  // (fail-closed, same rule manga.dart applies); requesting it
  // with the gate closed seated suggestive rows in the no-PIN
  // tab through this adapter. Gate open may return every rating,
  // but suggestive+ rows are flagged adult below so a general
  // caller must seat-check them, never trust the request filter.
  List<String> get _ratings => adultAllowed()
      ? const <String>['safe', 'suggestive', 'erotica', 'pornographic']
      : const <String>['safe'];

  Uri _apiUri(String path, Map<String, List<String>> params) {
    final List<String> parts = <String>[];
    params.forEach((String k, List<String> vs) {
      for (final String v in vs) {
        parts.add(
            '${Uri.encodeQueryComponent(k)}=${Uri.encodeQueryComponent(v)}');
      }
    });
    return Uri.parse('$_api$path?${parts.join('&')}');
  }

  Future<Map<String, Object?>> _getJson(Uri url) async {
    guardAdult();
    // MangaDex API bot-challenges browser UAs (verified in the
    // existing manga.dart, 2026-12-23): app UA or every call reads
    // as blocked. Fetcher must honour per-request headers.
    final MangaHttpResult r = await fetch(url,
        headers: const <String, String>{'user-agent': 'Onair/1.0 (Android)'});
    if (!r.ok) {
      throw MangaSourceException(id, 'HTTP ${r.status}', status: r.status);
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(r.body);
    } on FormatException {
      // Bot-challenge HTML with a 200 must read as a source
      // failure, not crash the caller with a raw FormatException.
      throw MangaSourceException(id, 'bad JSON');
    }
    if (decoded is! Map) {
      throw MangaSourceException(id, 'bad JSON');
    }
    return decoded.cast<String, Object?>();
  }

  @override
  Future<List<MangaTitle>> browse(int page) {
    return _list(_apiUri('/manga', <String, List<String>>{
      'limit': <String>['100'],
      'offset': <String>['${(MangaAdapter.clampPage(page) - 1) * 100}'],
      'order[latestUploadedChapter]': <String>['desc'],
      'contentRating[]': _ratings,
      'includes[]': <String>['cover_art'],
      'availableTranslatedLanguage[]': <String>['en'],
    }));
  }

  @override
  Future<List<MangaTitle>> search(String query, int page) {
    return _list(_apiUri('/manga', <String, List<String>>{
      'title': <String>[query.trim()],
      'limit': <String>['100'],
      'offset': <String>['${(MangaAdapter.clampPage(page) - 1) * 100}'],
      'order[relevance]': <String>['desc'],
      'contentRating[]': _ratings,
      'includes[]': <String>['cover_art'],
      // Reader only serves en chapters; searching titles without
      // en chapters seats dead-end cards (browse already filters).
      'availableTranslatedLanguage[]': <String>['en'],
    }));
  }

  Future<List<MangaTitle>> _list(Uri url) async {
    final Map<String, Object?> json = await _getJson(url);
    final List<MangaTitle> out = <MangaTitle>[];
    final Object? data = json['data'];
    if (data is! List) return out;
    for (final Object? item in data) {
      if (item is! Map) continue;
      final Map<String, Object?> m = item.cast<String, Object?>();
      final String mangaId = (m['id'] as String?) ?? '';
      final Map<String, Object?> attrs =
          ((m['attributes'] as Map?) ?? const <String, Object?>{})
              .cast<String, Object?>();
      final Map<String, Object?> titles =
          ((attrs['title'] as Map?) ?? const <String, Object?>{})
              .cast<String, Object?>();
      String name = (titles['en'] as String?) ?? '';
      if (name.isEmpty) {
        final Object? alts = attrs['altTitles'];
        if (alts is List) {
          for (final Object? alt in alts) {
            if (alt is Map && alt['en'] is String) {
              name = alt['en'] as String;
              break;
            }
          }
        }
      }
      if (name.isEmpty && titles.isNotEmpty) {
        name = titles.values.first.toString();
      }
      if (mangaId.isEmpty || name.isEmpty) continue;
      String cover = '';
      final Object? rels = m['relationships'];
      if (rels is List) {
        for (final Object? rel in rels) {
          if (rel is! Map) continue;
          final Map<String, Object?> r = rel.cast<String, Object?>();
          if (r['type'] != 'cover_art') continue;
          final Map<String, Object?> ra =
              ((r['attributes'] as Map?) ?? const <String, Object?>{})
                  .cast<String, Object?>();
          final String file = (ra['fileName'] as String?) ?? '';
          if (file.isNotEmpty) {
            // No .512.jpg suffix = original full-size cover
            // (highest quality rule); .512 is a downscaled thumb.
            cover = 'https://uploads.mangadex.org/covers/$mangaId/$file';
          }
        }
      }
      final String rating = (attrs['contentRating'] as String?) ?? 'safe';
      out.add(MangaTitle(
        sourceId: id,
        title: name,
        // MangaDex id rides in the URL; details()/pages() parse it
        // back out. Site URL stays human-openable in the browser.
        url: 'https://mangadex.org/title/$mangaId',
        coverUrl: cover,
        adult: rating != 'safe',
      ));
    }
    return mangaDedupeTitles(out);
  }

  String _idOf(String url) {
    final List<String> segs = Uri.parse(url)
        .pathSegments
        .where((String x) => x.isNotEmpty)
        .toList();
    if (segs.isEmpty) {
      throw MangaSourceException(id, 'missing MangaDex id in $url');
    }
    return segs.last;
  }

  @override
  Future<MangaDetails> details(MangaTitle title) async {
    guardTitle(title.adult);
    final String mangaId = _idOf(title.url);
    // Title info (description/genres/status) in parallel with the
    // feed loop below; failure degrades to empty fields, never
    // blocks chapters.
    final Future<Map<String, Object?>> infoFuture = _getJson(
      _apiUri('/manga/$mangaId', <String, List<String>>{}),
    ).catchError((Object _) => <String, Object?>{});
    final List<MangaChapter> chapters = <MangaChapter>[];
    int offset = 0;
    // Feed pages at 500; loop until a short page (bounded).
    for (int guard = 0; guard < 20; guard++) {
      final Map<String, Object?> json = await _getJson(
        _apiUri('/manga/$mangaId/feed', <String, List<String>>{
          'limit': <String>['500'],
          'offset': <String>['$offset'],
          'translatedLanguage[]': <String>['en'],
          'order[chapter]': <String>['desc'],
          'contentRating[]': _ratings,
        }),
      );
      final Object? data = json['data'];
      if (data is! List || data.isEmpty) break;
      for (final Object? item in data) {
        if (item is! Map) continue;
        final Map<String, Object?> m = item.cast<String, Object?>();
        final Map<String, Object?> attrs =
            ((m['attributes'] as Map?) ?? const <String, Object?>{})
                .cast<String, Object?>();
        // External-hosted / unavailable / zero-page chapters have
        // no readable pages on MangaDex; seating them = dead tap.
        if ((attrs['externalUrl'] as String?)?.isNotEmpty ?? false) {
          continue;
        }
        if (attrs['isUnavailable'] == true) continue;
        if (((attrs['pages'] as num?) ?? 0) <= 0) continue;
        if (m['id'] is! String) continue;
        final String chNum = (attrs['chapter'] as String?) ?? '';
        final String chTitle = (attrs['title'] as String?) ?? '';
        chapters.add(MangaChapter(
          sourceId: id,
          titleUrl: title.url,
          name: chNum.isEmpty
              ? (chTitle.isEmpty ? 'Oneshot' : chTitle)
              : (chTitle.isEmpty
                  ? 'Chapter $chNum'
                  : 'Chapter $chNum: $chTitle'),
          url: 'https://mangadex.org/chapter/${m['id']}',
          number: double.tryParse(chNum),
          adult: title.adult,
        ));
      }
      if (data.length < 500) break;
      offset += 500;
    }
    String description = '';
    String status = '';
    final List<String> genres = <String>[];
    final Map<String, Object?> info = await infoFuture;
    final Object? infoData = info['data'];
    if (infoData is Map) {
      final Map<String, Object?> attrs =
          ((infoData['attributes'] as Map?) ??
                  const <String, Object?>{})
              .cast<String, Object?>();
      final Map<String, Object?> descMap =
          ((attrs['description'] as Map?) ?? const <String, Object?>{})
              .cast<String, Object?>();
      description = (descMap['en'] as String?) ?? '';
      status = (attrs['status'] as String?) ?? '';
      final Object? tags = attrs['tags'];
      if (tags is List) {
        for (final Object? tag in tags) {
          if (tag is! Map) continue;
          final Map<String, Object?> tagAttrs =
              ((tag['attributes'] as Map?) ?? const <String, Object?>{})
                  .cast<String, Object?>();
          final Map<String, Object?> tagName =
              ((tagAttrs['name'] as Map?) ?? const <String, Object?>{})
                  .cast<String, Object?>();
          final String g = (tagName['en'] as String?) ?? '';
          if (g.isNotEmpty) genres.add(g);
        }
      }
    }
    return MangaDetails(
      title: title,
      description: description,
      genres: genres,
      status: status,
      chapters: mangaDedupeChapters(chapters),
    );
  }

  @override
  Future<List<MangaPageImage>> pages(MangaChapter chapter) async {
    guardTitle(chapter.adult);
    final String chapterId = _idOf(chapter.url);
    final Map<String, Object?> json =
        await _getJson(Uri.parse('$_api/at-home/server/$chapterId'));
    final String base = (json['baseUrl'] as String?) ?? '';
    final Map<String, Object?> ch =
        ((json['chapter'] as Map?) ?? const <String, Object?>{})
            .cast<String, Object?>();
    final String hash = (ch['hash'] as String?) ?? '';
    final Object? files = ch['data'];
    if (base.isEmpty || hash.isEmpty || files is! List || files.isEmpty) {
      throw MangaSourceException(id, 'no pages from at-home server');
    }
    // chapter.data = original quality; dataSaver is the low-res
    // set and is never used (highest quality rule). @Home nodes
    // also reject browser-like UAs (existing manga.dart).
    final List<MangaPageImage> out = <MangaPageImage>[];
    for (final Object? f in files) {
      if (f is! String || f.isEmpty) continue;
      out.add(MangaPageImage('$base/data/$hash/$f',
          headers: const <String, String>{
            'user-agent': 'Onair/1.0 (Android)'
          }));
    }
    if (out.isEmpty) {
      throw MangaSourceException(id, 'no pages from at-home server');
    }
    return out;
  }
}

// ---------------------------------------------------------------------
// nhentai (adult top-10 #2 — WIRED, NOT live-proven)
// ---------------------------------------------------------------------
// Built from the public API documentation collected in lane B
// (adult-sites.json): /api/galleries/search, /api/gallery/{id},
// media_id + images.pages[].t, i/t.nhentai.net CDN. The adult
// domain was policy-blocked in the VM, so NOTHING here is
// live-verified or phone-proven; a blocked/changed API surfaces
// as an empty/blocked source, never a fake working claim.
// Ruposh's phone must verify search + one gallery's pages before
// this is called working. Fail-closed: the def is adult-class,
// guardAdult runs before every request, and manga.dart only
// joins it to the adult-only feed/fallback with the gate open.

class NhentaiAdapter extends MangaAdapter {
  NhentaiAdapter(super.def, super.fetch, {required super.adultAllowed});

  static String _ext(Object? t) {
    switch ('$t') {
      case 'j':
        return 'jpg';
      case 'p':
        return 'png';
      case 'g':
        return 'gif';
      case 'w':
        return 'webp';
      default:
        final String v = '$t'.toLowerCase();
        return RegExp(r'^[a-z0-9]{2,4}$').hasMatch(v) ? v : 'jpg';
    }
  }

  Future<Map<String, Object?>> _getJson(Uri url) async {
    final String body = await getHtml(url);
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      throw MangaSourceException(id, 'bad JSON');
    }
    if (decoded is! Map) throw MangaSourceException(id, 'bad JSON');
    return decoded.cast<String, Object?>();
  }

  @override
  Future<List<MangaTitle>> browse(int page) async {
    guardAdult();
    final int p = MangaAdapter.clampPage(page);
    final Map<String, Object?> json =
        await _getJson(uri('/api/galleries/all?page=$p'));
    return _parseGalleries(json);
  }

  @override
  Future<List<MangaTitle>> search(String query, int page) async {
    guardAdult();
    final String q = query.trim();
    if (q.isEmpty) return browse(page);
    final int p = MangaAdapter.clampPage(page);
    final Map<String, Object?> json = await _getJson(uri(
        '/api/galleries/search?query=${Uri.encodeQueryComponent(q)}'
        '&page=$p'));
    return _parseGalleries(json);
  }

  List<MangaTitle> _parseGalleries(Map<String, Object?> json) {
    final List<MangaTitle> out = <MangaTitle>[];
    final Object? result = json['result'];
    if (result is! List) return out;
    for (final Object? item in result) {
      if (item is! Map) continue;
      final Map<String, Object?> g = item.cast<String, Object?>();
      final Object? gid = g['id'];
      final Object? mediaId = g['media_id'];
      if (gid == null || mediaId == null) continue;
      final Map<String, Object?> title =
          ((g['title'] as Map?) ?? const <String, Object?>{})
              .cast<String, Object?>();
      final String name = ((title['english'] as String?) ?? '').trim();
      final String pretty = ((title['pretty'] as String?) ?? '').trim();
      final String japanese =
          ((title['japanese'] as String?) ?? '').trim();
      final String display =
          name.isNotEmpty ? name : (pretty.isNotEmpty ? pretty : japanese);
      if (display.isEmpty) continue;
      final Map<String, Object?> images =
          ((g['images'] as Map?) ?? const <String, Object?>{})
              .cast<String, Object?>();
      final Map<String, Object?> cover =
          ((images['cover'] as Map?) ?? const <String, Object?>{})
              .cast<String, Object?>();
      final Object? numPages = g['num_pages'];
      out.add(MangaTitle(
        sourceId: id,
        title: display,
        url: '${def.baseUrl}/g/$gid/',
        coverUrl:
            'https://t.nhentai.net/galleries/$mediaId/cover.${_ext(cover['t'])}',
        latestChapter:
            numPages is num ? '${numPages.toInt()} pages' : '',
        adult: true,
      ));
    }
    return mangaDedupeTitles(out);
  }

  String _galleryId(String url) {
    final List<String> segs = Uri.parse(url)
        .pathSegments
        .where((String x) => x.isNotEmpty)
        .toList();
    final int g = segs.indexOf('g');
    if (g < 0 || g + 1 >= segs.length) {
      throw MangaSourceException(id, 'missing gallery id in $url');
    }
    return segs[g + 1];
  }

  Future<Map<String, Object?>> _gallery(String url) =>
      _getJson(uri('/api/gallery/${_galleryId(url)}'));

  @override
  Future<MangaDetails> details(MangaTitle title) async {
    guardTitle(true);
    final Map<String, Object?> g = await _gallery(title.url);
    final List<String> genres = <String>[];
    final Object? tags = g['tags'];
    if (tags is List) {
      for (final Object? tag in tags) {
        if (tag is! Map) continue;
        final String name = ((tag['name'] as String?) ?? '').trim();
        if (name.isNotEmpty) genres.add(name);
      }
    }
    final Object? numPages = g['num_pages'];
    return MangaDetails(
      title: title,
      genres: genres,
      // A gallery is one readable unit: one chapter row, so the
      // reader/detail machinery needs no gallery special case.
      chapters: <MangaChapter>[
        MangaChapter(
          sourceId: id,
          titleUrl: title.url,
          name: numPages is num
              ? 'Full gallery · ${numPages.toInt()} pages'
              : 'Full gallery',
          url: title.url,
          number: 1,
          adult: true,
        ),
      ],
    );
  }

  @override
  Future<List<MangaPageImage>> pages(MangaChapter chapter) async {
    guardTitle(true);
    final Map<String, Object?> g = await _gallery(chapter.url);
    final Object? mediaId = g['media_id'];
    final Map<String, Object?> images =
        ((g['images'] as Map?) ?? const <String, Object?>{})
            .cast<String, Object?>();
    final Object? pageList = images['pages'];
    if (mediaId == null || pageList is! List || pageList.isEmpty) {
      throw MangaSourceException(id, 'no pages in gallery JSON');
    }
    final List<MangaPageImage> out = <MangaPageImage>[];
    for (int i = 0; i < pageList.length; i++) {
      final Object? pg = pageList[i];
      final Object? t = pg is Map ? pg['t'] : null;
      out.add(MangaPageImage(
        'https://i.nhentai.net/galleries/$mediaId/${i + 1}.${_ext(t)}',
        headers: <String, String>{'Referer': '${def.baseUrl}/'},
      ));
    }
    return out;
  }
}

// ---------------------------------------------------------------------
// Generic selector adapter (one-series + odd themes; per-site config)
// ---------------------------------------------------------------------

/// Regex config for sites on no known theme. Patterns capture:
/// listing: group1=title href, group2=title text, group3=cover src
/// (group3 optional); chapter: group1=href, group2=name; page:
/// group1=image src. Patterns run case-insensitive but NOT dotAll:
/// use [\s\S] instead of . to span lines.
class MangaSelectorConfig {
  const MangaSelectorConfig({
    this.browsePath = '/',
    this.searchPath = '/?s={q}',
    required this.listingPattern,
    required this.chapterPattern,
    required this.pagePattern,
  });

  final String browsePath;

  /// `{q}` is replaced with the encoded query, `{p}` with the page.
  final String searchPath;
  final String listingPattern;
  final String chapterPattern;
  final String pagePattern;
}

class GenericSelectorAdapter extends MangaAdapter {
  GenericSelectorAdapter(
    super.def,
    super.fetch, {
    required super.adultAllowed,
    required this.config,
  });

  final MangaSelectorConfig config;

  @override
  Future<List<MangaTitle>> browse(int page) async {
    final String html = await getHtml(uri(
        config.browsePath.replaceAll('{p}', '${MangaAdapter.clampPage(page)}')));
    return _parseListing(html);
  }

  @override
  Future<List<MangaTitle>> search(String query, int page) async {
    final String path = config.searchPath
        .replaceAll('{q}', Uri.encodeQueryComponent(query.trim()))
        .replaceAll('{p}', '${MangaAdapter.clampPage(page)}');
    final String html = await getHtml(uri(path));
    return _parseListing(html);
  }

  List<MangaTitle> _parseListing(String html) {
    final List<MangaTitle> out = <MangaTitle>[];
    final RegExp re = RegExp(config.listingPattern, caseSensitive: false);
    for (final RegExpMatch m in re.allMatches(html)) {
      // group(3) on a 2-group pattern throws RangeError; a config
      // without a cover group is legal and means no cover.
      final String cover =
          m.groupCount >= 3 ? abs(m.group(3) ?? '') : '';
      out.add(MangaTitle(
        sourceId: id,
        title: mangaStripTags(
            m.groupCount >= 2 ? (m.group(2) ?? '') : ''),
        url: abs(m.group(1) ?? ''),
        coverUrl: mangaIsPlaceholderImage(cover) ? '' : cover,
        adult: def.needsAdultGate ||
            mangaClassifyAdultEvidence(
                    '${m.groupCount >= 2 ? (m.group(2) ?? '') : ''} ${m.group(1) ?? ''}')
                .needsGate,
      ));
    }
    return mangaDedupeTitles(out);
  }

  @override
  Future<MangaDetails> details(MangaTitle title) async {
    guardTitle(title.adult);
    final String html = await getHtml(Uri.parse(title.url));
    final List<MangaChapter> chapters = <MangaChapter>[];
    final RegExp re = RegExp(config.chapterPattern, caseSensitive: false);
    for (final RegExpMatch m in re.allMatches(html)) {
      final String name = mangaStripTags(
          m.groupCount >= 2 ? (m.group(2) ?? '') : '');
      chapters.add(MangaChapter(
        sourceId: id,
        titleUrl: title.url,
        name: name,
        url: abs(m.group(1) ?? ''),
        number: mangaChapterNumber(name),
        adult: title.adult || def.needsAdultGate,
      ));
    }
    return MangaDetails(
        title: title, chapters: mangaDedupeChapters(chapters));
  }

  @override
  Future<List<MangaPageImage>> pages(MangaChapter chapter) async {
    guardTitle(chapter.adult);
    final String html = await getHtml(Uri.parse(chapter.url));
    final List<MangaPageImage> out = <MangaPageImage>[];
    final Set<String> seen = <String>{};
    final RegExp re = RegExp(config.pagePattern, caseSensitive: false);
    for (final RegExpMatch m in re.allMatches(html)) {
      final String? src = m.group(1);
      if (src == null || src.startsWith('data:')) continue;
      final String url = abs(src, chapter.url);
      if (url.isEmpty || mangaIsPlaceholderImage(url)) continue;
      if (!seen.add(url)) continue;
      out.add(MangaPageImage(url,
          headers: <String, String>{'Referer': '${def.baseUrl}/'}));
    }
    if (out.isEmpty) {
      throw MangaSourceException(id, 'no pages parsed');
    }
    return out;
  }
}

/// Build the adapter for a registry def. `unknown` engine returns
/// null: an unprobed site is never silently guessed into an adapter
/// and shown as working — the probe stage seats its engine first.

/// Generic-HTML heuristic adapter (all-titles 2026-12-28): for
/// registry hosts whose candidate engine is `generic`. Listing =
/// anchors with a cover or a title-like path (nav links never
/// seat); chapters = chapter-like anchors on the title page;
/// pages = reader-scope images. Seats only on a real parse via
/// probeUnknown full-chain proof — never shown working before.
class HeuristicAdapter extends MangaAdapter {
  HeuristicAdapter(super.def, super.fetch, {required super.adultAllowed});

  Future<List<MangaTitle>> _firstListing(List<String> paths) async {
    Object? lastError;
    for (final String path in paths) {
      try {
        final List<MangaTitle> titles =
            _parseListing(await getHtml(uri(path)));
        if (titles.isNotEmpty) return titles;
      } catch (e) {
        lastError = e;
        if (e is MangaSourceException &&
            (e.status == 403 || e.status == 429 || e.status == 503)) {
          rethrow;
        }
      }
    }
    if (lastError != null) throw lastError;
    return const <MangaTitle>[];
  }

  @override
  Future<List<MangaTitle>> browse(int page) {
    final int p = MangaAdapter.clampPage(page);
    return _firstListing(p == 1
        ? const <String>['/', '/manga/', '/series/', '/browse', '/comics/']
        : <String>[
            '/page/$p/',
            '/manga/page/$p/',
            '/series/page/$p/',
            '/?page=$p',
            '/browse?page=$p',
          ]);
  }

  @override
  Future<List<MangaTitle>> search(String query, int page) {
    final int p = MangaAdapter.clampPage(page);
    final String q = Uri.encodeQueryComponent(query.trim());
    return _firstListing(<String>[
      '/?s=$q&paged=$p',
      '/search?q=$q&page=$p',
      '/search?keyword=$q&page=$p',
      '/page/$p/?s=$q',
    ]);
  }

  @override
  Future<List<MangaTitle>> category(String genre, int page) {
    final int p = MangaAdapter.clampPage(page);
    final String slug = genre
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    return _firstListing(<String>[
      '/genre/$slug/page/$p/',
      '/genres/$slug/page/$p/',
      '/manga-genre/$slug/page/$p/',
      '/category/$slug/page/$p/',
    ]);
  }

  List<MangaTitle> _parseListing(String html) {
    final List<MangaTitle> out = <MangaTitle>[];
    final RegExp anchor =
        RegExp(r'<a\b([^>]*)>([\s\S]*?)</a>', caseSensitive: false);
    for (final RegExpMatch m in anchor.allMatches(html)) {
      final String attrs = m.group(1)!;
      final String inner = m.group(2)!;
      final String? href = mangaAttr(attrs, 'href');
      if (href == null) continue;
      final String low = href.toLowerCase();
      if (low.startsWith('#') ||
          low.contains('chapter') ||
          low.contains('/genre') ||
          low.contains('/category') ||
          low.contains('/tag') ||
          low.contains('/author') ||
          low.contains('login') ||
          low.contains('register')) {
        continue;
      }
      final RegExpMatch? img =
          RegExp(r'<img\b[^>]*>', caseSensitive: false).firstMatch(inner);
      String title = mangaAttr(attrs, 'title') ?? '';
      if (title.isEmpty && img != null) {
        title = mangaAttr(img.group(0)!, 'alt') ?? '';
      }
      if (title.isEmpty) title = mangaStripTags(inner);
      title = mangaStripTags(title);
      if (title.length < 2 || title.length > 160) continue;
      if (RegExp(r'^[\d.\s★☆/]+$').hasMatch(title)) continue;
      final bool titlePath = RegExp(
              r'/(manga|series|comics?|title|read|book)/[^/]+',
              caseSensitive: false)
          .hasMatch(href);
      if (img == null && !titlePath) continue;
      final String cover =
          img == null ? '' : abs(mangaImgSrc(img.group(0)!) ?? '');
      out.add(MangaTitle(
        sourceId: id,
        title: title,
        url: abs(href),
        coverUrl: mangaIsPlaceholderImage(cover) ? '' : cover,
        adult: def.needsAdultGate ||
            mangaClassifyAdultEvidence('$title $href $inner').needsGate,
      ));
      if (out.length >= 80) break;
    }
    return mangaDedupeTitles(out);
  }

  @override
  Future<MangaDetails> details(MangaTitle title) async {
    guardTitle(title.adult);
    final String html = await getHtml(Uri.parse(title.url));
    final List<MangaChapter> chapters = <MangaChapter>[];
    for (final RegExpMatch m in RegExp(r'<a\b([^>]*)>([\s\S]*?)</a>',
            caseSensitive: false)
        .allMatches(html)) {
      final String? href = mangaAttr(m.group(1)!, 'href');
      if (href == null) continue;
      final String name = mangaStripTags(m.group(2)!);
      final bool chapterLike = href.toLowerCase().contains('chapter') ||
          RegExp(r'(chapter|episode|ch\.)\s*\d', caseSensitive: false)
              .hasMatch(name);
      if (!chapterLike) continue;
      chapters.add(MangaChapter(
        sourceId: id,
        titleUrl: title.url,
        name: name.isEmpty ? 'Chapter' : name,
        url: abs(href, title.url),
        number: mangaChapterNumber(name.isEmpty ? href : name),
        adult: title.adult || def.needsAdultGate,
      ));
      if (chapters.length >= 3000) break;
    }
    return MangaDetails(
        title: title, chapters: mangaDedupeChapters(chapters));
  }

  @override
  Future<List<MangaPageImage>> pages(MangaChapter chapter) async {
    guardTitle(chapter.adult);
    final String html = await getHtml(Uri.parse(chapter.url));
    String scope = html;
    final RegExpMatch? reader = RegExp(
            r'<div[^>]+(?:class|id)="[^"]*(reading-content|readerarea|chapter-content|page-break)',
            caseSensitive: false)
        .firstMatch(html);
    if (reader != null) scope = html.substring(reader.start);
    final List<MangaPageImage> out = <MangaPageImage>[];
    final Set<String> seen = <String>{};
    for (final RegExpMatch m
        in RegExp(r'<img\b[^>]*>', caseSensitive: false).allMatches(scope)) {
      final String? src = mangaImgSrc(m.group(0)!);
      if (src == null) continue;
      final String url = abs(src, chapter.url);
      final String low = url.toLowerCase();
      if (url.isEmpty ||
          mangaIsPlaceholderImage(url) ||
          low.contains('logo') ||
          low.contains('avatar') ||
          low.contains('banner') ||
          low.contains('sprite')) {
        continue;
      }
      if (!seen.add(url)) continue;
      out.add(MangaPageImage(url,
          headers: <String, String>{'Referer': '${def.baseUrl}/'}));
      if (out.length >= 400) break;
    }
    if (out.isEmpty) {
      throw MangaSourceException(id, 'no pages parsed');
    }
    return out;
  }
}

MangaAdapter? mangaAdapterFor(
  MangaSourceDef def,
  MangaFetch fetch, {
  required bool Function() adultAllowed,
  MangaSelectorConfig? genericConfig,
}) {
  switch (def.engine) {
    case MangaEngine.madara:
      return MadaraAdapter(def, fetch, adultAllowed: adultAllowed);
    case MangaEngine.themesia:
      return ThemesiaAdapter(def, fetch, adultAllowed: adultAllowed);
    case MangaEngine.mangaDex:
      return MangaDexAdapter(def, fetch, adultAllowed: adultAllowed);
    case MangaEngine.nhentai:
      return NhentaiAdapter(def, fetch, adultAllowed: adultAllowed);
    case MangaEngine.generic:
      if (genericConfig == null) {
        return HeuristicAdapter(def, fetch, adultAllowed: adultAllowed);
      }
      return GenericSelectorAdapter(def, fetch,
          adultAllowed: adultAllowed, config: genericConfig);
    case MangaEngine.unknown:
      return null;
  }
}

// ---------------------------------------------------------------------
// Health / dead-skip + registry views (source picker, search fan-out)
// ---------------------------------------------------------------------

class MangaSourceHealth {
  final Map<String, int> _failStreak = <String, int>{};
  final Map<String, int> _deadUntilMs = <String, int>{};
  final Map<String, int> _blockedUntilMs = <String, int>{};
  final Map<String, int> _probeMissUntilMs = <String, int>{};
  final Map<String, int> _probeTriedUntilMs = <String, int>{};
  final Set<String> _provenOk = <String>{};

  bool isProvenOk(String id) => _provenOk.contains(id);

  int deadUntilMs(String id) => _deadUntilMs[id] ?? 0;
  int blockedUntilMs(String id) => _blockedUntilMs[id] ?? 0;
  int probeMissUntilMs(String id) => _probeMissUntilMs[id] ?? 0;

  /// Restore persisted backoff (mangaSourceBackoffV1) so relaunch
  /// skips dead/blocked hosts instead of re-probing them.
  void restoreBackoff(String id,
      {int deadUntil = 0, int blockedUntil = 0, int probeMissUntil = 0}) {
    if (deadUntil > 0) _deadUntilMs[id] = deadUntil;
    if (blockedUntil > 0) _blockedUntilMs[id] = blockedUntil;
    if (probeMissUntil > 0) _probeMissUntilMs[id] = probeMissUntil;
  }

  /// Search/category probe tried recently (30m): empty search
  /// proves nothing about the host, so it must not rotate 24h,
  /// but re-probing every keystroke is waste.
  bool isProbeTried(String id, {int? nowMs}) {
    final int until = _probeTriedUntilMs[id] ?? 0;
    final int now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    return until > now;
  }

  void markProbeTried(String id, {int? nowMs}) {
    final int now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    _probeTriedUntilMs[id] = now + 30 * 60 * 1000;
  }

  /// Dead = host-root proven 404/410, or 3 straight non-blocked
  /// failures, until backoff expires. A single timeout never
  /// marks a source dead, and a 404 on a guessed adapter path is
  /// never provenDead (callers must not pass it as such).
  bool isDead(String id, {int? nowMs}) {
    final int until = _deadUntilMs[id] ?? 0;
    final int now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    return until > now;
  }

  /// Blocked (403/429/503, Cloudflare): skipped by search/probe
  /// for a short backoff so fan-out stays fast, but still shown
  /// in the picker — blocked is not dead and may need Verify.
  bool isBlocked(String id, {int? nowMs}) {
    final int until = _blockedUntilMs[id] ?? 0;
    final int now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    return until > now;
  }

  /// Recently probed without seating an engine. probeUnknown
  /// skips these so its bounded limit rotates through all 321
  /// hosts instead of re-trying the same first 60 forever.
  bool isProbeMiss(String id, {int? nowMs}) {
    final int until = _probeMissUntilMs[id] ?? 0;
    final int now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    return until > now;
  }

  void markOk(String id) {
    _provenOk.add(id);
    _failStreak.remove(id);
    _deadUntilMs.remove(id);
    _blockedUntilMs.remove(id);
    _probeMissUntilMs.remove(id);
    _probeTriedUntilMs.remove(id);
  }

  void markBlocked(String id, {int? nowMs}) {
    final int now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    _blockedUntilMs[id] = now + 30 * 60 * 1000;
  }

  void markProbeMiss(String id, {int? nowMs}) {
    final int now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    _probeMissUntilMs[id] = now + 24 * 3600 * 1000;
  }

  void markFail(String id, {bool provenDead = false, int? nowMs}) {
    final int now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final int streak = (_failStreak[id] ?? 0) + 1;
    _failStreak[id] = streak;
    if (provenDead) {
      // 7 days: domain gone/parked. Picker hides it, search skips it.
      _deadUntilMs[id] = now + 7 * 24 * 3600 * 1000;
      _provenOk.remove(id);
    } else if (streak >= 3) {
      // 6 hours: down for now, retry later, not forever.
      _deadUntilMs[id] = now + 6 * 3600 * 1000;
    }
  }
}

class MangaRegistry {
  MangaRegistry(this.sources, this.health);

  final List<MangaSourceDef> sources;
  final MangaSourceHealth health;

  /// Sources the picker may show: adult/uncertain only when the
  /// gate is open, dead hidden, proven-ok first. Unprobed sources
  /// are listed after proven ones (picker greys them until probed)
  /// but are never used by search until seated with an engine.
  List<MangaSourceDef> pickerSources({required bool adultAllowed}) {
    final List<MangaSourceDef> visible = sources
        .where((MangaSourceDef s) =>
            !s.infra &&
            (adultAllowed || !s.needsAdultGate) &&
            !health.isDead(s.id))
        .toList();
    visible.sort((MangaSourceDef a, MangaSourceDef b) {
      final int pa = health.isProvenOk(a.id) ? 0 : 1;
      final int pb = health.isProvenOk(b.id) ? 0 : 1;
      if (pa != pb) return pa - pb;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return visible;
  }

  /// Adapters eligible for search/browse fan-out right now: engine
  /// seated, not dead, adult-filtered BEFORE any request.
  List<MangaAdapter> liveAdapters(
    MangaFetch fetch, {
    required bool Function() adultAllowed,
    Map<String, MangaSelectorConfig> genericConfigs =
        const <String, MangaSelectorConfig>{},
  }) {
    final List<MangaAdapter> out = <MangaAdapter>[];
    for (final MangaSourceDef s in sources) {
      if (s.infra) continue;
      if (s.needsAdultGate && !adultAllowed()) continue;
      if (health.isDead(s.id) || health.isBlocked(s.id)) continue;
      final MangaAdapter? a = mangaAdapterFor(s, fetch,
          adultAllowed: adultAllowed, genericConfig: genericConfigs[s.id]);
      if (a != null) out.add(a);
    }
    return out;
  }

  /// Bounded fan-out search: at most [concurrency] sources at once,
  /// [perSourceTimeout] each, failures recorded in health and
  /// swallowed per-source. Results keep source order (proven-ok
  /// sources first), adult titles dropped if the gate closed
  /// mid-search.
  /// Bounded fan-out over every seated source: browse (empty
  /// query), search, or category, at [page]. [onBatch] fires per
  /// source as it lands; [shouldContinue] stops new work when
  /// the screen/query changed. Adult rows seat-checked here too.
  Future<List<MangaTitle>> fanout(
    MangaFetch fetch, {
    required bool Function() adultAllowed,
    String query = '',
    String category = '',
    int page = 1,
    int concurrency = 6,
    Duration perSourceTimeout = const Duration(seconds: 15),
    Map<String, MangaSelectorConfig> genericConfigs =
        const <String, MangaSelectorConfig>{},
    void Function(MangaSourceDef def, List<MangaTitle> titles)? onBatch,
    bool Function()? shouldContinue,
  }) async {
    final List<MangaAdapter> adapters = liveAdapters(fetch,
        adultAllowed: adultAllowed, genericConfigs: genericConfigs);
    adapters.sort((MangaAdapter a, MangaAdapter b) {
      final int pa = health.isProvenOk(a.id) ? 0 : 1;
      final int pb = health.isProvenOk(b.id) ? 0 : 1;
      return pa - pb;
    });
    final List<MangaTitle> out = <MangaTitle>[];
    int next = 0;
    Future<void> worker() async {
      while (next < adapters.length) {
        if (shouldContinue != null && !shouldContinue()) return;
        final MangaAdapter a = adapters[next++];
        try {
          final List<MangaTitle> r = await (category.isNotEmpty
                  ? a.category(category, page)
                  : query.trim().isEmpty
                      ? a.browse(page)
                      : a.search(query, page))
              .timeout(perSourceTimeout);
          if (r.isNotEmpty) health.markOk(a.id);
          final List<MangaTitle> kept = <MangaTitle>[
            for (final MangaTitle t in r)
              if (!t.adult || adultAllowed()) t,
          ];
          out.addAll(kept);
          onBatch?.call(a.def, kept);
        } on MangaSourceException catch (e) {
          if (e.status == 403 || e.status == 429 || e.status == 503) {
            health.markBlocked(a.id);
          } else if (e.message != 'adult gate closed' &&
              (e.status == 0 || e.status >= 500)) {
            health.markFail(a.id);
          }
          onBatch?.call(a.def, const <MangaTitle>[]);
        } catch (_) {
          health.markFail(a.id);
          onBatch?.call(a.def, const <MangaTitle>[]);
        }
      }
    }

    final int lanes = concurrency < 1 ? 1 : concurrency;
    final int workers = lanes < adapters.length ? lanes : adapters.length;
    if (workers > 0) {
      await Future.wait(
          List<Future<void>>.generate(workers, (_) => worker()));
    }
    return out;
  }

  Future<List<MangaTitle>> searchAll(
    String query,
    MangaFetch fetch, {
    required bool Function() adultAllowed,
    int page = 1,
    int concurrency = 6,
    Duration perSourceTimeout = const Duration(seconds: 12),
    void Function(MangaSourceDef def, List<MangaTitle> titles)? onBatch,
    bool Function()? shouldContinue,
    Map<String, MangaSelectorConfig> genericConfigs =
        const <String, MangaSelectorConfig>{},
  }) async {
    if (query.trim().isEmpty) return const <MangaTitle>[];
    final List<MangaAdapter> adapters = liveAdapters(fetch,
        adultAllowed: adultAllowed, genericConfigs: genericConfigs);
    adapters.sort((MangaAdapter a, MangaAdapter b) {
      final int pa = health.isProvenOk(a.id) ? 0 : 1;
      final int pb = health.isProvenOk(b.id) ? 0 : 1;
      return pa - pb;
    });
    final List<List<MangaTitle>> buckets =
        List<List<MangaTitle>>.filled(adapters.length, const <MangaTitle>[]);
    int next = 0;
    Future<void> worker() async {
      while (next < adapters.length) {
        final int i = next++;
        final MangaAdapter a = adapters[i];
        try {
          final List<MangaTitle> r =
              await a.search(query, page).timeout(perSourceTimeout);
          onBatch?.call(a.def, r);
          if (r.isNotEmpty) health.markOk(a.id);
          buckets[i] = r;
        } on MangaSourceException catch (e) {
          // Search-path 404 = wrong slug/path, never host-dead,
          // and never a fail streak either: three searches on a
          // source whose browse works but search path differs
          // must not dead-skip it for 6 hours. Only transport /
          // 5xx failures count toward dead.
          if (e.status == 403 || e.status == 429 || e.status == 503) {
            health.markBlocked(a.id);
          } else if (e.message != 'adult gate closed' &&
              (e.status == 0 || e.status >= 500)) {
            health.markFail(a.id);
          }
        } catch (_) {
          health.markFail(a.id);
        }
      }
    }

    final int lanes = concurrency < 1 ? 1 : concurrency;
    final int workers = lanes < adapters.length ? lanes : adapters.length;
    await Future.wait(
        List<Future<void>>.generate(workers, (_) => worker()));
    // Mixed-feed dedupe, round-robin so no single website fills
    // the first screen: same work from five sources is one card
    // (proven-ok source order wins), keyed unicode-safely.
    final List<MangaTitle> out = <MangaTitle>[];
    final Set<String> seen = <String>{};
    int maxLen = 0;
    for (final List<MangaTitle> bucket in buckets) {
      if (bucket.length > maxLen) maxLen = bucket.length;
    }
    for (int i = 0; i < maxLen; i++) {
      for (final List<MangaTitle> bucket in buckets) {
        if (i >= bucket.length) continue;
        final MangaTitle t = bucket[i];
        if (t.adult && !adultAllowed()) continue;
        if (!seen.add(mangaTitleDedupeKey(t))) continue;
        out.add(t);
      }
    }
    return out;
  }

  /// Probe unseated/dead-expired sources in bounded lanes and seat
  /// the first engine whose browse parses. Returns id -> engine for
  /// sources proven in this run; caller persists them (pref/asset
  /// update) so the next launch starts seated. Adult/uncertain
  /// sources are probed only while the gate is open.
  Future<Map<String, MangaEngine>> probeUnknown(
    MangaFetch fetch, {
    required bool Function() adultAllowed,
    int concurrency = 4,
    Duration perSourceTimeout = const Duration(seconds: 15),
    int limit = 10000,
    String query = '',
    String category = '',
    void Function(MangaSourceDef def, MangaEngine engine,
            List<MangaTitle> titles)?
        onSeated,
    bool Function()? shouldContinue,
  }) async {
    final List<MangaSourceDef> todo = sources
        .where((MangaSourceDef s) =>
            s.engine == MangaEngine.unknown &&
            !s.infra &&
            !health.isDead(s.id) &&
            !health.isBlocked(s.id) &&
            !health.isProbeMiss(s.id) &&
            !health.isProbeTried(s.id) &&
            (adultAllowed() || !s.needsAdultGate))
        .take(limit < 1 ? 1 : limit)
        .toList();
    // Candidate Madara/Themesia first (fastest proof), generic
    // heuristic hosts after; general before gated.
    int rank(MangaSourceDef s) =>
        (s.needsAdultGate ? 10 : 0) +
        (s.candidateEngine == MangaEngine.madara ||
                s.candidateEngine == MangaEngine.themesia
            ? 0
            : 1);
    todo.sort((MangaSourceDef a, MangaSourceDef b) => rank(a) - rank(b));
    final Map<String, MangaEngine> seated = <String, MangaEngine>{};
    int next = 0;
    Future<void> worker() async {
      while (next < todo.length) {
        if (shouldContinue != null && !shouldContinue()) return;
        final MangaSourceDef def = todo[next++];
        bool anyHttp = false;
        bool anyBlocked = false;
        final List<MangaEngine> engines = <MangaEngine>[
          if (def.candidateEngine != MangaEngine.unknown)
            def.candidateEngine,
          MangaEngine.madara,
          MangaEngine.themesia,
          MangaEngine.generic,
        ];
        final Set<MangaEngine> triedEngines = <MangaEngine>{};
        for (final MangaEngine engine in engines) {
          if (!triedEngines.add(engine)) continue;
          if (shouldContinue != null && !shouldContinue()) return;
          final MangaSourceDef trial = MangaSourceDef(
            id: def.id,
            name: def.name,
            baseUrl: def.baseUrl,
            engine: engine,
            candidateEngine: def.candidateEngine,
            adultClass: def.adultClass,
            language: def.language,
            oneSeries: def.oneSeries,
          );
          final MangaAdapter? a =
              mangaAdapterFor(trial, fetch, adultAllowed: adultAllowed);
          if (a == null) continue;
          try {
            // Seat only on FULL-CHAIN proof, not a homepage or a
            // browse parse alone (live 2026-12-28: Themesia
            // listings parsed 22-30 titles while details parsed
            // 0 chapters — browse-only seating seats dead taps):
            // browse >=3 titles, then details >=1 chapter and
            // pages >=1 image for one of the first titles.
            final List<MangaTitle> titles = await (category.isNotEmpty
                    ? a.category(category, 1)
                    : query.trim().isEmpty
                        ? a.browse(1)
                        : a.search(query, 1))
                .timeout(perSourceTimeout);
            bool proven = false;
            if (titles.length >= 3 ||
                (def.oneSeries && titles.isNotEmpty)) {
              for (final MangaTitle t in titles.take(2)) {
                try {
                  final MangaDetails d =
                      await a.details(t).timeout(perSourceTimeout);
                  if (d.chapters.isEmpty) continue;
                  final List<MangaPageImage> pages = await a
                      .pages(d.chapters.first)
                      .timeout(perSourceTimeout);
                  if (pages.isNotEmpty) {
                    proven = true;
                    break;
                  }
                } on MangaSourceException catch (e) {
                  if (e.status == 403 ||
                      e.status == 429 ||
                      e.status == 503) {
                    anyBlocked = true;
                  }
                } catch (_) {
                  // One stub title must not fail the source.
                }
              }
            }
            if (proven) {
              seated[def.id] = engine;
              health.markOk(def.id);
              onSeated?.call(trial, engine, titles);
              break;
            }
          } on MangaSourceException catch (e) {
            // A 404/403 on one engine's guessed path says nothing
            // about the other engine or the host: always try both,
            // never mark proven-dead from a probe path.
            if (e.status == 403 || e.status == 429 || e.status == 503) {
              anyBlocked = true;
            } else if (e.status >= 500) {
              anyHttp = true;
            }
          } catch (_) {
            // Timeout/network: unverified, try next engine, then
            // leave unseated — never seat, never call dead.
          }
        }
        if (!seated.containsKey(def.id)) {
          // Browse miss rotates 24h; search/category emptiness
          // proves nothing about the host (30m tried only).
          if (query.trim().isNotEmpty || category.isNotEmpty) {
            health.markProbeTried(def.id);
          } else {
            health.markProbeMiss(def.id);
          }
          if (anyBlocked) {
            health.markBlocked(def.id);
          } else if (anyHttp) {
            health.markFail(def.id);
          }
        }
      }
    }

    final int lanes = concurrency < 1 ? 1 : concurrency;
    final int workers = lanes < todo.length ? lanes : todo.length;
    if (workers > 0) {
      await Future.wait(
          List<Future<void>>.generate(workers, (_) => worker()));
    }
    return seated;
  }
}
