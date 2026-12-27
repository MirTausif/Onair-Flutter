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
enum MangaEngine { madara, themesia, mangaDex, generic, unknown }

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

  /// Title page + full chapter list (newest first).
  Future<MangaDetails> details(MangaTitle title);

  /// Ordered page images for one chapter.
  Future<List<MangaPageImage>> pages(MangaChapter chapter);

  /// Cheap liveness+engine probe for the source picker / dead-skip.
  /// Default: page 1 of browse must parse to at least one title —
  /// a bare 200 with junk markup is not proof the source works.
  Future<bool> probe() async {
    final List<MangaTitle> first = await browse(1);
    return first.isNotEmpty;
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
  /// Relative paths resolve against the origin (scraped listing
  /// links are root-relative or absolute on these themes).
  String abs(String href) {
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
    if (h.startsWith('/')) {
      return '${def.baseUrl}${h.replaceAll(' ', '%20')}';
    }
    return '${def.baseUrl}/${h.replaceAll(' ', '%20')}';
  }
}

// ---------------------------------------------------------------------
// Shared regex parsing helpers (no html package in the app)
// ---------------------------------------------------------------------

String mangaStripTags(String html) {
  return html
      .replaceAll(RegExp(r'<script[\s\S]*?</script>', caseSensitive: false), ' ')
      .replaceAll(RegExp(r'<style[\s\S]*?</style>', caseSensitive: false), ' ')
      .replaceAll(RegExp(r'<[^>]+>'), ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&quot;', '"')
      .replaceAll('&#039;', "'")
      .replaceAll('&apos;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&nbsp;', ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

String? mangaAttr(String tag, String name) {
  // Attribute-name boundary: without it, asking for `src` matches
  // the tail of `data-src=` and `href` matches `data-href=`.
  final RegExp re = RegExp(
    r'(?:^|\s)' + name + r'''\s*=\s*(?:"([^"]*)"|'([^']*)')''',
    caseSensitive: false,
  );
  final RegExpMatch? m = re.firstMatch(tag);
  if (m == null) return null;
  final String v =
      (m.group(1) ?? m.group(2) ?? '').trim().replaceAll('&amp;', '&');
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
    r'(?:chapter|chap|ch|episode|ep|#)\.?\s*(\d+(?:\.\d+)?)',
    caseSensitive: false,
  ).firstMatch(clean);
  if (kw != null) return double.tryParse(kw.group(1)!);
  final RegExpMatch? m = RegExp(r'(\d+(?:\.\d+)?)').firstMatch(clean);
  return m == null ? null : double.tryParse(m.group(1)!);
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

class MadaraAdapter extends MangaAdapter {
  MadaraAdapter(super.def, super.fetch, {required super.adultAllowed});

  @override
  Future<List<MangaTitle>> browse(int page) async {
    final int p = MangaAdapter.clampPage(page);
    final String html =
        await getHtml(uri('/manga/page/$p/?m_orderby=latest'));
    return _parseListing(html);
  }

  @override
  Future<List<MangaTitle>> search(String query, int page) async {
    final int p = MangaAdapter.clampPage(page);
    final String q = Uri.encodeQueryComponent(query.trim());
    final String html =
        await getHtml(uri('/?s=$q&post_type=wp-manga&paged=$p'));
    return _parseListing(html);
  }

  List<MangaTitle> _parseListing(String html) {
    final List<MangaTitle> out = <MangaTitle>[];
    // Each card: <div class="page-item-detail"> … title link …
    // <img …> … chapter link. Attribute order/quotes vary per
    // site and the title slug is not always /manga/ (series/comic/
    // read are common), so parse <a> tags + attrs, not one regex.
    final List<String> cards = html.split('page-item-detail');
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
          r'/(manga|series|comic|read|title)/[^/]+',
          caseSensitive: false,
        ).hasMatch(h);
        if (!titlePath) continue;
        // Skip chapter links inside the card (…/chapter-12/).
        if (RegExp(r'chapter[-_/]?\d', caseSensitive: false).hasMatch(h)) {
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
        adult: def.needsAdultGate,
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
      r'<li\b[^>]*class="[^"]*wp-manga-chapter[^"]*"[^>]*>\s*(<a\b[^>]*>)([\s\S]*?)</a>',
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
        url: abs(href),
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
    // pages, so no scope = no pages (honest failure, next source).
    final String? scope = mangaDivScope(
      html,
      RegExp(r'<div\b[^>]*class="[^"]*reading-content', caseSensitive: false),
    );
    if (scope == null) {
      throw MangaSourceException(id, 'no reading-content parsed');
    }
    final List<MangaPageImage> out = <MangaPageImage>[];
    final Set<String> seen = <String>{};
    for (final RegExpMatch m
        in RegExp(r'<img\b[^>]*>', caseSensitive: false).allMatches(scope)) {
      final String? src = mangaImgSrc(m.group(0)!);
      if (src == null) continue;
      final String url = abs(src);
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

  @override
  Future<List<MangaTitle>> browse(int page) async {
    final int p = MangaAdapter.clampPage(page);
    final String html =
        await getHtml(uri('/manga/?order=update&page=$p'));
    return _parseListing(html);
  }

  @override
  Future<List<MangaTitle>> search(String query, int page) async {
    final int p = MangaAdapter.clampPage(page);
    final String q = Uri.encodeQueryComponent(query.trim());
    final String html = await getHtml(uri('/page/$p/?s=$q'));
    return _parseListing(html);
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
        adult: def.needsAdultGate,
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
      r'''<li\b[^>]*data-num=["']([^"']*)["'][^>]*>\s*(<a\b[^>]*>)([\s\S]*?)</a>''',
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
        url: abs(href),
        number: double.tryParse(m.group(1) ?? '') ??
            mangaChapterNumber(name),
        dateLabel: dateM == null ? '' : mangaStripTags(dateM.group(1)!),
        adult: title.adult || def.needsAdultGate,
      ));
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
    final List<String> urls = <String>[];
    // Preferred: ts_reader.run({... "images":[...]}) JSON blob.
    // Decode the array as JSON so relative URLs, \/ and \uXXXX
    // escapes all resolve; a https-only regex drops relative pages.
    final RegExpMatch? blobStart =
        RegExp(r'"images"\s*:\s*\[').firstMatch(html);
    if (blobStart != null) {
      final int arrStart = blobStart.end - 1;
      final int arrEnd = html.indexOf(']', arrStart);
      if (arrEnd > arrStart) {
        try {
          final Object? decoded =
              jsonDecode(html.substring(arrStart, arrEnd + 1));
          if (decoded is List) {
            for (final Object? u in decoded) {
              if (u is String && u.isNotEmpty) urls.add(abs(u));
            }
          }
        } on FormatException {
          // Fall through to readerarea imgs below.
        }
      }
    }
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
          if (src != null) urls.add(abs(src));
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

  List<String> get _ratings => adultAllowed()
      ? const <String>['safe', 'suggestive', 'erotica', 'pornographic']
      : const <String>['safe', 'suggestive'];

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
      'limit': <String>['30'],
      'offset': <String>['${(MangaAdapter.clampPage(page) - 1) * 30}'],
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
      'limit': <String>['30'],
      'offset': <String>['${(MangaAdapter.clampPage(page) - 1) * 30}'],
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
        adult: rating == 'erotica' || rating == 'pornographic',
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
          name: chTitle.isEmpty ? 'Chapter $chNum' : 'Chapter $chNum: $chTitle',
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
        adult: def.needsAdultGate,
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
      final String url = abs(src);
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
    case MangaEngine.generic:
      if (genericConfig == null) return null;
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
  final Set<String> _provenOk = <String>{};

  bool isProvenOk(String id) => _provenOk.contains(id);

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
  Future<List<MangaTitle>> searchAll(
    String query,
    MangaFetch fetch, {
    required bool Function() adultAllowed,
    int concurrency = 6,
    Duration perSourceTimeout = const Duration(seconds: 12),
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
              await a.search(query, 1).timeout(perSourceTimeout);
          if (r.isNotEmpty) health.markOk(a.id);
          buckets[i] = r;
        } on MangaSourceException catch (e) {
          // Search-path 404 = wrong slug/path, never host-dead.
          if (e.status == 403 || e.status == 429 || e.status == 503) {
            health.markBlocked(a.id);
          } else if (e.message != 'adult gate closed') {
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
    final List<MangaTitle> out = <MangaTitle>[];
    for (final List<MangaTitle> bucket in buckets) {
      for (final MangaTitle t in bucket) {
        if (t.adult && !adultAllowed()) continue;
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
    int concurrency = 6,
    Duration perSourceTimeout = const Duration(seconds: 12),
    int limit = 60,
  }) async {
    final List<MangaSourceDef> todo = sources
        .where((MangaSourceDef s) =>
            s.engine == MangaEngine.unknown &&
            !s.infra &&
            !health.isDead(s.id) &&
            !health.isBlocked(s.id) &&
            !health.isProbeMiss(s.id) &&
            (adultAllowed() || !s.needsAdultGate))
        .take(limit < 1 ? 1 : limit)
        .toList();
    final Map<String, MangaEngine> seated = <String, MangaEngine>{};
    int next = 0;
    Future<void> worker() async {
      while (next < todo.length) {
        final MangaSourceDef def = todo[next++];
        bool anyHttp = false;
        bool anyBlocked = false;
        for (final MangaEngine engine in <MangaEngine>[
          MangaEngine.madara,
          MangaEngine.themesia,
        ]) {
          final MangaSourceDef trial = MangaSourceDef(
            id: def.id,
            name: def.name,
            baseUrl: def.baseUrl,
            engine: engine,
            adultClass: def.adultClass,
            language: def.language,
            oneSeries: def.oneSeries,
          );
          final MangaAdapter? a =
              mangaAdapterFor(trial, fetch, adultAllowed: adultAllowed);
          if (a == null) continue;
          try {
            if (await a.probe().timeout(perSourceTimeout)) {
              seated[def.id] = engine;
              health.markOk(def.id);
              break;
            }
          } on MangaSourceException catch (e) {
            // A 404/403 on one engine's guessed path says nothing
            // about the other engine or the host: always try both,
            // never mark proven-dead from a probe path.
            if (e.status == 403 || e.status == 429 || e.status == 503) {
              anyBlocked = true;
            } else if (e.status > 0) {
              anyHttp = true;
            }
          } catch (_) {
            // Timeout/network: unverified, try next engine, then
            // leave unseated — never seat, never call dead.
          }
        }
        if (!seated.containsKey(def.id)) {
          // Rotate: even a 200-with-no-parse source must not block
          // the bounded probe queue on every run.
          health.markProbeMiss(def.id);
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
