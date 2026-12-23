// Manga section for Onair Flutter (parts 94-95).
// Sources: MangaDex public API (no key) + Madara/Themesia/Next.js
// sites parsed natively. Chips SELECT a source and search/read
// in-app; no chip (or anything here) opens a website, so the
// MangaDex verification page can never appear — MangaDex is
// API-only, and a blocked/challenge answer is a note, not a page.
// Reader: PageView + zoom + saved progress. Bangla translation goes
// through the Onair Worker only (no API key in app): page image ->
// POST /manga-ocr (Gemini vision OCR+Bangla, spec in adult_fetch.dart
// workerMangaOcrBangla); until that Worker route answers, paste-text
// -> /subtr fallback. Results cached per chapter+page in a pref.
import 'dart:convert';

import 'package:flutter/material.dart';

import 'adult.dart' show AdultGate;
import 'adult_fetch.dart';
import 'bridge.dart';
import 'theme.dart' show PosterSemantics, fontGrow, gridCols, pushOnce;

/// Hentai manga is allowed only while the 18+ gate is ON and any
/// Adult PIN has been entered this session. Checked at the data
/// layer too, so a caller passing adult:true can never leak it.
bool mangaAdultAllowed() => AdultGate.open;

// ---- mangaPage:/mangaOcr: pref pruning -------------------------------
// Those dynamic keys grew one per chapter/page forever and the pref
// bridge cannot enumerate or delete keys. So every write/touch also
// maintains an LRU index pref (mangaPageIndex / mangaOcrIndex, JSON
// list oldest->newest, cached in memory after first read) capped at
// 200 entries each; evicted values are blanked ('' reads back as
// page 0 / OCR miss, exactly like a missing key), so recent progress
// and translations are never lost. Keys written before this index
// existed cannot be enumerated: they join the index when next read
// (touch) or rewritten, and are pruned from then on.
const int _mangaPrefCap = 200;
final Map<String, List<String>> _mangaIndexCache = <String, List<String>>{};
Future<void> _mangaIndexChain = Future<void>.value();

Future<void> _mangaPrefRegister(String key) {
  final String prefix = key.split(':').first; // mangaPage | mangaOcr
  _mangaIndexChain = _mangaIndexChain.then((_) async {
    List<String>? index = _mangaIndexCache[prefix];
    if (index == null) {
      index = <String>[];
      try {
        final dynamic raw = jsonDecode(await getPref('${prefix}Index') ?? '');
        if (raw is List) {
          index = <String>[
            for (final dynamic e in raw)
              if (e is String && e.startsWith('$prefix:')) e,
          ];
        }
      } catch (_) {
        index = <String>[]; // corrupt index: restart it, values stay
      }
      _mangaIndexCache[prefix] = index;
    }
    // Already most-recent and within cap: a page swipe inside one
    // chapter (or a repeat OCR hit) must not rewrite the whole
    // index pref through the bridge every time.
    if (index.isNotEmpty &&
        index.last == key &&
        index.length <= _mangaPrefCap) {
      return;
    }
    index.remove(key);
    index.add(key); // most recent last
    while (index.length > _mangaPrefCap) {
      final String old = index.removeAt(0);
      if (old != key) await setPref(old, ''); // blank = pruned
    }
    await setPref('${prefix}Index', jsonEncode(index));
  }).catchError((Object _) {});
  return _mangaIndexChain;
}

/// Write a mangaPage:/mangaOcr: value and register it for pruning.
/// The value write itself is not queued behind index updates, so
/// rapid page swipes still land in call order.
Future<void> _mangaPrefWrite(String key, String value) async {
  await setPref(key, value);
  // Not awaited: the OCR result must paint without waiting behind
  // queued index writes. The chain swallows its own errors; a kill
  // before it lands just means the key joins the index on next touch.
  _mangaPrefRegister(key);
}

/// Mark an existing (possibly pre-index) entry as recently used.
void _mangaPrefTouch(String key) {
  _mangaPrefRegister(key);
}

class MangaItem {
  MangaItem({
    required this.id,
    required this.title,
    required this.cover,
    required this.description,
    this.source = 'MangaDex',
    this.url = '',
    this.siteId = 'mangadex',
  });
  final String id;
  final String title;
  final String cover;
  final String description;
  final String source;
  final String url; // detail page fetched natively, never browsed
  final String siteId;
}

class MangaChapter {
  MangaChapter(this.id, this.label, {this.url = ''});
  final String id;
  final String label;
  final String url; // non-MangaDex chapter page, fetched natively
}

/// Manga sources. A chip selects one; search, chapters and pages
/// are fetched and parsed in-app (native grid/detail/reader).
/// Bases verified 2026-12-23: MangaBuddy now lives on comizy.io,
/// Asura on asurascans.com (/browse/comics?search=), Flame search
/// is client-side so /browse is parsed and filtered locally.
const List<AdultSite> mangaSites = <AdultSite>[
  AdultSite('mangadex', 'MangaDex', 'https://mangadex.org',
      '/search?q={q}', 'manga'),
  AdultSite('mangabuddy', 'MangaBuddy', 'https://comizy.io',
      '/search?q={p}', 'manga'),
  AdultSite('manhuaplus', 'ManhuaPlus', 'https://manhuaplus.com',
      '/?s={p}&post_type=wp-manga', 'manga',
      browsePath: '/manga/'),
  AdultSite('mangareader', 'MangaReader', 'https://mangareader.to',
      '/search?keyword={q}', 'manga'),
  AdultSite('asurascans', 'Asura Scans', 'https://asurascans.com',
      '/browse/comics?search={q}', 'manga',
      browsePath: '/browse/comics'),
  AdultSite('flamecomics', 'Flame Comics', 'https://flamecomics.xyz',
      '/browse', 'manga',
      browsePath: '/browse'),
];

AdultSite? mangaSiteById(String id) {
  for (final AdultSite s in mangaSites) {
    if (s.id == id) return s;
  }
  return null;
}

/// Last native-fetch problem, shown as a note in-app. A blocked or
/// verification answer is reported here — never opened as a page.
String mangaLastNote = '';

bool _isChallenge(String body) =>
    body.contains('/edge/challenge') ||
    body.contains('Just a moment') ||
    body.contains('cf-chl') ||
    body.contains('Verify you are human') ||
    body.contains('Attention Required');

const String _blockedNote =
    'এই source এখন উত্তর দিচ্ছে না (block/verification)। '
    'Website খোলা হবে না — অন্য source chip বেছে নিন বা আবার চেষ্টা করুন।';

// MangaDex API bot-challenges browser user-agents ("if this isn't a
// browser, don't send a browser UA", verified 2026-12-23: browser UA
// -> challenge page, app UA -> JSON). adultGet's default UA is a
// browser UA for the HTML sources, so every MangaDex API call must
// override it or search/chapters/pages all read as blocked.
const Map<String, String> _mangaDexHeaders = <String, String>{
  'user-agent': 'Onair/1.0 (Android)',
};

Future<List<MangaItem>> mangaDexSearch(String query,
    {bool adult = false}) async {
  final String ratings = adult && mangaAdultAllowed()
      ? 'contentRating[]=erotica&contentRating[]=pornographic'
      : 'contentRating[]=safe&contentRating[]=suggestive';
  final String url = 'https://api.mangadex.org/manga?limit=24'
      '&includes[]=cover_art&$ratings'
      '${query.trim().isEmpty ? '&order[followedCount]=desc' : '&title=${Uri.encodeComponent(query.trim())}'}';
  final AdultFetchResult r = await adultGet(url, timeoutSec: 15, headers: _mangaDexHeaders);
  // API-only: a challenge/blocked answer is a note, never the
  // mangadex.org verification page.
  if (!r.ok || _isChallenge(r.body) || !r.body.trimLeft().startsWith('{')) {
    mangaLastNote = _blockedNote;
    return <MangaItem>[];
  }
  mangaLastNote = '';
  try {
    final dynamic j = jsonDecode(r.body);
    final List<dynamic> data =
        (j is Map && j['data'] is List) ? j['data'] as List<dynamic> : <dynamic>[];
    final List<MangaItem> out = <MangaItem>[];
    for (final dynamic m in data) {
      if (m is! Map || m['id'] == null) continue;
      final Map<dynamic, dynamic> attrs = m['attributes'] is Map
          ? m['attributes'] as Map<dynamic, dynamic>
          : <dynamic, dynamic>{};
      final Map<dynamic, dynamic> titleMap = attrs['title'] is Map
          ? attrs['title'] as Map<dynamic, dynamic>
          : <dynamic, dynamic>{};
      final Map<dynamic, dynamic> descMap = attrs['description'] is Map
          ? attrs['description'] as Map<dynamic, dynamic>
          : <dynamic, dynamic>{};
      String cover = '';
      for (final dynamic rel
          in (m['relationships'] is List ? m['relationships'] as List : <dynamic>[])) {
        if (rel is Map && rel['type'] == 'cover_art') {
          final String file =
              '${(rel['attributes'] is Map ? (rel['attributes'] as Map)['fileName'] : null) ?? ''}';
          if (file.isNotEmpty) {
            cover = 'https://uploads.mangadex.org/covers/'
                '${Uri.encodeComponent('${m['id']}')}/'
                '${Uri.encodeComponent(file)}.256.jpg';
          }
        }
      }
      out.add(MangaItem(
        id: '${m['id']}',
        title: '${titleMap['en'] ?? (titleMap.isEmpty ? 'Untitled' : titleMap.values.first)}',
        cover: cover,
        description: '${descMap['en'] ?? ''}',
        url: '', // API-only; no website page exists to open
      ));
    }
    return out;
  } catch (e) {
    debugPrint('MangaDex search failed: $e');
    mangaLastNote = _blockedNote;
    return <MangaItem>[];
  }
}

Future<List<MangaChapter>> mangaDexChapters(String mangaId,
    {bool adult = false}) async {
  // Never request erotica/pornographic chapters unless this is the
  // gated adult screen and the gate is actually open right now.
  final String ratings = adult && mangaAdultAllowed()
      ? 'contentRating[]=safe&contentRating[]=suggestive'
          '&contentRating[]=erotica&contentRating[]=pornographic'
      : 'contentRating[]=safe&contentRating[]=suggestive';
  // Paginate the feed (100/page) until MangaDex `total` is reached,
  // so series with >100 chapters are not cut off at chapter 100.
  final List<MangaChapter> out = <MangaChapter>[];
  final Set<String> seen = <String>{};
  int offset = 0;
  int total = -1;
  // Hard cap: a bogus/huge `total` must not page forever (100/page).
  while ((total < 0 || offset < total) && offset < 20000) {
    // Gate closed mid-load: never keep fetching adult chapters.
    if (adult && !mangaAdultAllowed()) return <MangaChapter>[];
    final String url =
        'https://api.mangadex.org/manga/${Uri.encodeComponent(mangaId)}/feed'
        '?limit=100&offset=$offset&translatedLanguage[]=en'
        '&order[chapter]=asc&$ratings';
    final AdultFetchResult r = await adultGet(url, timeoutSec: 15, headers: _mangaDexHeaders);
    // A later page failing keeps what already arrived instead of
    // emptying the whole list; first page failing = empty (as before).
    if (!r.ok) break;
    try {
      final dynamic j = jsonDecode(r.body);
      if (j is! Map) break;
      final List<dynamic> data =
          j['data'] is List ? j['data'] as List<dynamic> : <dynamic>[];
      // total as a string threw the cast and emptied page 1.
      total = j['total'] is num && (j['total'] as num).isFinite
          ? (j['total'] as num).clamp(0, 1000000).toInt()
          : int.tryParse('${j['total'] ?? ''}') ?? (offset + data.length);
      if (data.isEmpty) break;
      for (final dynamic c in data) {
        if (c is! Map || c['id'] == null) continue;
        final String id = '${c['id']}';
        if (!seen.add(id)) continue; // same chapter id never twice
        final Map<dynamic, dynamic> a = c['attributes'] is Map
            ? c['attributes'] as Map<dynamic, dynamic>
            : <dynamic, dynamic>{};
        final String vol = '${a['volume'] ?? ''}';
        final String ch = '${a['chapter'] ?? ''}';
        final String title = '${a['title'] ?? ''}';
        out.add(MangaChapter(
          id,
          '${vol.isNotEmpty ? 'Vol $vol · ' : ''}Chapter $ch'
          '${title.isNotEmpty ? ' — $title' : ''}',
        ));
      }
      offset += data.length;
      if (data.length < 100) break; // short page = last page
    } catch (e) {
      debugPrint('MangaDex chapters page failed: $e');
      break;
    }
  }
  return out;
}

Future<List<String>> mangaDexPages(String chapterId) async {
  final AdultFetchResult r = await adultGet(
      'https://api.mangadex.org/at-home/server/${Uri.encodeComponent(chapterId)}',
      timeoutSec: 15, headers: _mangaDexHeaders);
  if (!r.ok) return <String>[];
  try {
    final dynamic j = jsonDecode(r.body);
    if (j is! Map || j['chapter'] is! Map) return <String>[];
    final String base = '${j['baseUrl'] ?? ''}';
    final Map<dynamic, dynamic> chapter =
        j['chapter'] as Map<dynamic, dynamic>;
    final String hash = '${chapter['hash'] ?? ''}';
    if (!base.startsWith('https://') ||
        hash.isEmpty ||
        chapter['data'] is! List) {
      return <String>[];
    }
    // Null/empty page entries became a literal 'null' page URL
    // (broken image mid-chapter); base must be a real https host
    // with no userinfo before page URLs are built on it.
    final Uri? baseUri = Uri.tryParse(base);
    if (baseUri == null ||
        baseUri.host.isEmpty ||
        baseUri.userInfo.isNotEmpty) {
      return <String>[];
    }
    return (chapter['data'] as List<dynamic>)
        .where((dynamic f) => f is String && f.isNotEmpty)
        .map((dynamic f) =>
            '$base/data/${Uri.encodeComponent(hash)}/${Uri.encodeComponent(f as String)}')
        .toList();
  } catch (e) {
    return <String>[];
  }
}


// ---- native non-MangaDex sources -------------------------------------
// Listing/detail/chapter HTML is fetched with adultGet and parsed
// here; the grid, detail and reader stay fully in-app. Parsers are
// pure (html in, models out) so the harness can sim them on fixtures
// copied from the real sites (Comizy/Flame __NEXT_DATA__, Madara
// anchors, Asura Astro anchors).

String _htmlUnescape(String s) {
  String out = s
      .replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (Match m) {
        final int? v = int.tryParse(m.group(1)!, radix: 16);
        return v == null ? '' : String.fromCharCode(v);
      })
      .replaceAllMapped(RegExp(r'&#(\d+);'), (Match m) {
        final int? v = int.tryParse(m.group(1)!);
        return v == null ? '' : String.fromCharCode(v);
      })
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&'); // last: never double-unescape
  return out;
}

String _stripHtml(String s) => _htmlUnescape(s
        .replaceAll(
            RegExp(r'<script[\s\S]*?</script>', caseSensitive: false), ' ')
        .replaceAll(
            RegExp(r'<style[\s\S]*?</style>', caseSensitive: false), ' ')
        .replaceAll(RegExp(r'<[^>]+>'), ' '))
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

String _absUrl(String base, String href) {
  final String h = _htmlUnescape(href.trim());
  if (h.isEmpty ||
      h.startsWith('#') ||
      h.startsWith('javascript:') ||
      h.startsWith('data:') ||
      h.startsWith('mailto:')) {
    return '';
  }
  try {
    final Uri u = Uri.parse(base).resolve(h);
    return (u.scheme == 'http' || u.scheme == 'https') ? u.toString() : '';
  } catch (_) {
    return '';
  }
}

String _attr(String attrs, String name) {
  final Match? m = RegExp(
          '$name\\s*=\\s*"([^"]*)"|$name\\s*=\\s*\'([^\']*)\'',
          caseSensitive: false)
      .firstMatch(attrs);
  return _htmlUnescape(m?.group(1) ?? m?.group(2) ?? '');
}

dynamic _nextData(String html) {
  final Match? m = RegExp(
          r'<script[^>]+id="__NEXT_DATA__"[^>]*>([\s\S]*?)</script>')
      .firstMatch(html);
  if (m == null) return null;
  try {
    return jsonDecode(m.group(1)!);
  } catch (_) {
    return null;
  }
}

bool _badCover(String url) {
  final String u = url.toLowerCase();
  return u.isEmpty ||
      u.contains('dflazy') ||
      u.contains('placeholder') ||
      u.contains('logo') ||
      u.contains('avatar') ||
      u.contains('default-pp') ||
      u.contains('no-image') ||
      u.contains('blank.');
}

bool _genericTitle(String t) => const <String>{
      '',
      'unnamed',
      'image',
      'cover',
      'thumbnail',
      'logo',
      'hot',
      'new',
    }.contains(t.trim().toLowerCase());

bool _badMangaHref(String href) {
  final String h = _htmlUnescape(href.trim()).toLowerCase();
  if (h.isEmpty ||
      h.startsWith('#') ||
      h.startsWith('javascript:') ||
      h.startsWith('mailto:')) {
    return true;
  }
  if (RegExp(r'chapter[-/]?\d').hasMatch(h) ||
      h.contains('/genre') ||
      h.contains('manga-genre') ||
      h.contains('/login') ||
      h.contains('/register') ||
      h.contains('/bookmark') ||
      h.contains('/search') ||
      h.contains('?s=') ||
      h.contains('/page/') ||
      h.contains('/feed') ||
      RegExp(r'\.(jpg|jpeg|png|webp|gif|css|js)(\?|$)').hasMatch(h)) {
    return true;
  }
  final List<String> seg = (Uri.tryParse(h)?.pathSegments ?? <String>[])
      .where((String x) => x.isNotEmpty)
      .toList();
  if (seg.isEmpty) return true;
  return const <String>{
    'manga',
    'series',
    'comics',
    'comic',
    'browse',
    'home',
    'latest',
    'popular',
    'genres',
    'genre',
  }.contains(seg.last);
}

/// Listing page -> native grid items. __NEXT_DATA__ first (Comizy
/// ssrItems name/url/cover, Flame series title/series_id/cover);
/// otherwise Madara/Themesia/Astro anchors (title attr or img alt,
/// data-src cover). Nav/genre/chapter links never become cards.
List<MangaItem> mangaParseListing(String html, AdultSite site, String pageUrl) {
  final List<MangaItem> out = <MangaItem>[];
  final Set<String> seen = <String>{};
  void add(String title, String url, String cover, String desc) {
    final String t = _stripHtml(title);
    final String u = _absUrl(pageUrl, url);
    final String c = _absUrl(pageUrl, cover);
    if (t.length < 2 || u.isEmpty || _badMangaHref(u) || !seen.add(u)) {
      return;
    }
    out.add(MangaItem(
      id: u,
      title: t,
      cover: _badCover(c) ? '' : c,
      description: _stripHtml(desc),
      source: site.name,
      url: u,
      siteId: site.id,
    ));
  }

  void walk(dynamic o) {
    if (o is Map) {
      final String title = '${o['name'] ?? o['title'] ?? ''}';
      final String cover = '${o['cover'] ?? ''}';
      if (title.isNotEmpty && cover.isNotEmpty) {
        String url = '${o['url'] ?? ''}';
        if (url.isEmpty && o['series_id'] != null) {
          url = '/series/${o['series_id']}';
        }
        String cov = cover;
        if (!cov.startsWith('http') && o['series_id'] != null) {
          cov = 'https://cdn.flamecomics.xyz/uploads/images/series/'
              '${o['series_id']}/$cover';
        }
        if (url.isNotEmpty) add(title, url, cov, '${o['description'] ?? ''}');
      }
      o.values.forEach(walk);
    } else if (o is List) {
      o.forEach(walk);
    }
  }

  final dynamic nd = _nextData(html);
  if (nd != null) walk(nd);
  // SSR list is authoritative; anchors would only add nav noise.
  if (out.isNotEmpty) return out.take(60).toList();

  for (final Match m in RegExp(r'<a\b([^>]*)>([\s\S]*?)</a>',
          caseSensitive: false)
      .allMatches(html)) {
    final String attrs = m.group(1)!;
    final String inner = m.group(2)!;
    final String href = _attr(attrs, 'href');
    if (_badMangaHref(href)) continue;
    final Match? img =
        RegExp(r'<img\b([^>]*)>', caseSensitive: false).firstMatch(inner);
    String cover = '';
    String alt = '';
    if (img != null) {
      final String ia = img.group(1)!;
      cover = _attr(ia, 'data-src');
      if (_badCover(cover)) cover = _attr(ia, 'data-lazy-src');
      if (_badCover(cover)) cover = _attr(ia, 'src');
      alt = _attr(ia, 'alt');
    } else if (!RegExp(r'/(manga|series|comics?|title)/').hasMatch(href)) {
      continue; // text-only nav link, not a title card
    }
    String title = _attr(attrs, 'title');
    if (_genericTitle(title)) title = alt;
    if (_genericTitle(title) ||
        RegExp(r'^[\d.\s★☆/]+$').hasMatch(title.trim())) {
      // Asura card text is just the rating; the title is the img alt.
      title = alt.isNotEmpty && !_genericTitle(alt)
          ? alt
          : _stripHtml(inner);
    }
    add(title, href, cover, '');
    if (out.length >= 60) break;
  }
  return out;
}

String _stableId(String s) {
  int h1 = 0x811c9dc5;
  int h2 = 5381;
  for (final int c in s.codeUnits) {
    h1 = ((h1 ^ c) * 0x01000193) & 0x7fffffff;
    h2 = ((h2 * 33) ^ c) & 0x7fffffff;
  }
  return 'm$h1-$h2-${s.length}';
}

double _chapterNum(String s) {
  final Match? m =
      RegExp(r'chapter[- ]?(\d+(?:\.\d+)?)', caseSensitive: false)
          .firstMatch(s);
  return double.tryParse(m?.group(1) ?? '') ?? 1e9;
}

/// Detail page -> chapter list, oldest first. Flame chapters live
/// in __NEXT_DATA__ (token URL /series/{id}/{token}); other sites
/// use chapter anchors (Comizy data-chapter-name, Madara/Themesia
/// "Chapter N" text). Duplicate URLs collapse to one row.
List<MangaChapter> mangaParseChapters(
    String html, MangaItem item, String pageUrl) {
  final List<MangaChapter> out = <MangaChapter>[];
  final Set<String> seen = <String>{};
  void add(String label, String url) {
    final String u = _absUrl(pageUrl, url);
    if (u.isEmpty || !seen.add(u)) return;
    out.add(MangaChapter(_stableId(u), label, url: u));
  }

  void walk(dynamic o) {
    if (o is Map) {
      // Comizy initialManga.chapters (latest 50 SSR) + firstChapter:
      // name/url pairs whose url is a chapter page.
      final String chUrl = '${o['url'] ?? ''}';
      final String chName = '${o['name'] ?? ''}'.trim();
      if (chName.isNotEmpty && chUrl.toLowerCase().contains('chapter')) {
        add(chName, chUrl);
      }
      if (o['token'] != null && o['chapter'] != null && o['series_id'] != null) {
        final String ch = '${o['chapter']}';
        final String num =
            ch.endsWith('.00') ? ch.substring(0, ch.length - 3) : ch;
        final String title = '${o['title'] ?? ''}'.trim();
        add('Chapter $num${title.isNotEmpty ? ' — $title' : ''}',
            '/series/${o['series_id']}/${o['token']}');
      }
      o.values.forEach(walk);
    } else if (o is List) {
      o.forEach(walk);
    }
  }

  final dynamic nd = _nextData(html);
  if (nd != null) walk(nd);
  if (out.isEmpty) {
    for (final Match m in RegExp(r'<a\b([^>]*)>([\s\S]*?)</a>',
            caseSensitive: false)
        .allMatches(html)) {
      final String href = _attr(m.group(1)!, 'href');
      if (!href.toLowerCase().contains('chapter') ||
          href.startsWith('#') ||
          href.startsWith('javascript:')) {
        continue;
      }
      final String inner = m.group(2)!;
      final Match? named = RegExp(
              r'data-chapter-name[^>]*>([\s\S]*?)</span>',
              caseSensitive: false)
          .firstMatch(inner);
      String label = named == null ? '' : _stripHtml(named.group(1)!);
      if (label.isEmpty) {
        final double n = _chapterNum('${_stripHtml(inner)} $href');
        if (n >= 1e9) continue; // "Start Reading" etc., no number
        label = 'Chapter ${n == n.roundToDouble() ? n.toInt() : n}';
      }
      add(label, href);
      if (out.length >= 3000) break;
    }
  }
  final List<MapEntry<int, MangaChapter>> indexed =
      out.asMap().entries.toList()
        ..sort((MapEntry<int, MangaChapter> a, MapEntry<int, MangaChapter> b) {
          final int c = _chapterNum('${a.value.label} ${a.value.url}')
              .compareTo(_chapterNum('${b.value.label} ${b.value.url}'));
          return c != 0 ? c : a.key.compareTo(b.key);
        });
  return <MangaChapter>[for (final MapEntry<int, MangaChapter> e in indexed) e.value]
      .take(3000)
      .toList();
}

/// Chapter page -> page image URLs in reading order. Comizy pages
/// live in __NEXT_DATA__ initialChapter.pages; Madara/Themesia/
/// Flame use reader <img> tags (scan starts at the reader container
/// so header logos/covers never become page 1).
List<String> mangaParsePages(String html, String pageUrl) {
  final List<String> out = <String>[];
  final Set<String> seen = <String>{};
  void add(String url) {
    final String u = _absUrl(pageUrl, _htmlUnescape(url).replaceAll(r'\/', '/'));
    final String low = u.toLowerCase();
    if (u.isEmpty ||
        low.contains('logo') ||
        low.contains('avatar') ||
        low.contains('banner') ||
        low.contains('dflazy') ||
        low.contains('placeholder') ||
        low.contains('thumbnail') ||
        low.contains('default-pp') ||
        low.contains('/icon') ||
        low.contains('sprite') ||
        !RegExp(r'\.(jpg|jpeg|png|webp|gif|avif)(\?|$)').hasMatch(low)) {
      return;
    }
    if (seen.add(u)) out.add(u);
  }

  void walk(dynamic o) {
    if (o is Map) {
      final dynamic pages = o['pages'];
      if (pages is List) {
        for (final dynamic pg in pages) {
          if (pg is Map && pg['url'] != null) add('${pg['url']}');
          if (pg is String) add(pg);
        }
      }
      o.values.forEach(walk);
    } else if (o is List) {
      o.forEach(walk);
    }
  }

  final dynamic nd = _nextData(html);
  if (nd != null) walk(nd);
  if (out.isNotEmpty) return out.take(400).toList();

  String scope = html;
  final Match? reader = RegExp(
          r'<div[^>]+(?:class|id)="[^"]*(reading-content|readerarea|chapter-content|page-break)',
          caseSensitive: false)
      .firstMatch(html);
  if (reader != null) scope = html.substring(reader.start);
  for (final Match m
      in RegExp(r'<img\b([^>]*)>', caseSensitive: false).allMatches(scope)) {
    final String ia = m.group(1)!;
    String src = _attr(ia, 'data-src');
    if (_badCover(src)) src = _attr(ia, 'data-lazy-src');
    if (_badCover(src)) src = _attr(ia, 'src');
    add(src);
    if (out.length >= 400) break;
  }
  if (out.length < 3) {
    for (final Match m in RegExp(
            r'https?:\\?/\\?/[^"\s<>]+?\.(?:jpg|jpeg|png|webp)(?:\?[^"\s<>]*)?')
        .allMatches(html)) {
      add(m.group(0)!);
      if (out.length >= 400) break;
    }
  }
  return out;
}

class MangaDetailData {
  MangaDetailData(this.chapters, this.description, this.cover);
  final List<MangaChapter> chapters;
  final String description;
  final String cover;
}

String _metaContent(String html, String property) {
  final Match? m = RegExp(
          '<meta[^>]+property="$property"[^>]+content="([^"]*)"'
          '|<meta[^>]+content="([^"]*)"[^>]+property="$property"',
          caseSensitive: false)
      .firstMatch(html);
  return _htmlUnescape(m?.group(1) ?? m?.group(2) ?? '');
}

/// Native search/browse for one non-MangaDex source. Flame search
/// is client-side: its /browse list is parsed and filtered here.
Future<List<MangaItem>> mangaSiteSearch(AdultSite site, String query) async {
  mangaLastNote = '';
  final String q = query.trim();
  final String url =
      (q.isEmpty || site.id == 'flamecomics') ? site.browseUrl() : site.searchUrl(q);
  final AdultFetchResult r = await adultGet(url, timeoutSec: 20);
  if (!r.ok || _isChallenge(r.body)) {
    mangaLastNote = _blockedNote;
    return <MangaItem>[];
  }
  List<MangaItem> items = mangaParseListing(r.body, site, r.url);
  if (site.id == 'flamecomics' && q.isNotEmpty) {
    final List<String> words = q.toLowerCase().split(RegExp(r'\s+'));
    items = items
        .where((MangaItem i) =>
            words.every((String w) => i.title.toLowerCase().contains(w)))
        .toList();
  }
  if (items.isEmpty) {
    mangaLastNote = '${site.name}-এ কিছু পাওয়া যায়নি। '
        'অন্য নাম বা অন্য source chip চেষ্টা করুন।';
  }
  return items;
}

Future<MangaDetailData> mangaSiteDetail(MangaItem item) async {
  mangaLastNote = '';
  final AdultSite? site = mangaSiteById(item.siteId);
  final AdultFetchResult r =
      await adultGet(item.url, timeoutSec: 20, referer: site?.base ?? '');
  if (!r.ok || _isChallenge(r.body)) {
    mangaLastNote = _blockedNote;
    return MangaDetailData(<MangaChapter>[], '', '');
  }
  final List<MangaChapter> chapters = mangaParseChapters(r.body, item, r.url);
  if (chapters.isEmpty) {
    mangaLastNote = '${item.source}-এ chapter list পাওয়া যায়নি।';
  }
  return MangaDetailData(
    chapters,
    _stripHtml(_metaContent(r.body, 'og:description')),
    _absUrl(r.url, _metaContent(r.body, 'og:image')),
  );
}

Future<List<String>> mangaSitePages(MangaChapter chapter, MangaItem item) async {
  mangaLastNote = '';
  final AdultFetchResult r =
      await adultGet(chapter.url, timeoutSec: 20, referer: item.url);
  if (!r.ok || _isChallenge(r.body)) {
    mangaLastNote = _blockedNote;
    return <String>[];
  }
  final List<String> pages = mangaParsePages(r.body, r.url);
  if (pages.isEmpty) {
    mangaLastNote = '${item.source}-এ এই chapter-এর page পাওয়া যায়নি।';
  }
  return pages;
}

/// Cover/page CDNs often check Referer; MangaDex uploads do not.
Map<String, String>? mangaImageHeaders(MangaItem item, {String referer = ''}) {
  if (item.siteId == 'mangadex') return null;
  final String ref =
      referer.isNotEmpty ? referer : (mangaSiteById(item.siteId)?.base ?? '');
  return ref.isEmpty ? null : <String, String>{'Referer': ref};
}

class MangaScreen extends StatefulWidget {
  const MangaScreen({super.key, this.adult = false});
  final bool adult; // coordinator/hub only opens this when 18+ is ON
  @override
  State<MangaScreen> createState() => _MangaState();
}

class _MangaState extends State<MangaScreen> {
  final TextEditingController _box = TextEditingController();
  List<MangaItem> _items = <MangaItem>[];
  bool _busy = true;
  int _req = 0;
  AdultSite _site = mangaSites.first; // chip-selected native source
  String _note = '';

  @override
  void initState() {
    super.initState();
    AdultGate.enabled.addListener(_gateChanged);
    AdultGate.unlockTick.addListener(_gateChanged);
    _load('');
  }

  void _gateChanged() {
    if (!mounted || !widget.adult) return;
    // Gate turned OFF under an open adult screen: drop hentai items
    // at once instead of leaving them tappable.
    if (!mangaAdultAllowed()) {
      _req++;
      setState(() {
        _items = <MangaItem>[];
        _busy = false;
      });
    } else if (_items.isEmpty && !_busy) {
      // Unlocked again: items were dropped on lock, so reload —
      // before, this sat on 'No manga found' until a manual search.
      _load(_box.text.trim());
    } else {
      setState(() {});
    }
  }

  Future<void> _load(String q) async {
    if (widget.adult && !mangaAdultAllowed()) return;
    final int mine = ++_req;
    final AdultSite site = _site;
    setState(() {
      _busy = true;
      _note = '';
    });
    // Native only: MangaDex via API, other sources parsed in-app.
    // No website (and no verification page) is ever opened here.
    final List<MangaItem> r = site.id == 'mangadex'
        ? await mangaDexSearch(q, adult: widget.adult)
        : await mangaSiteSearch(site, q);
    if (!mounted || mine != _req) return; // stale search never wins
    setState(() {
      _items = r;
      _busy = false;
      _note = mangaLastNote;
    });
  }

  @override
  void dispose() {
    AdultGate.enabled.removeListener(_gateChanged);
    AdultGate.unlockTick.removeListener(_gateChanged);
    _box.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.adult && !mangaAdultAllowed()) {
      return const Scaffold(body: Center(child: Text('18+ is OFF')));
    }
    return Scaffold(
      appBar: AppBar(
          title: Text(widget.adult ? 'Manga 18+' : 'Manga')),
      body: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: _box,
              decoration: InputDecoration(
                hintText: 'Search manga (${_site.name})…',
                prefixIcon: const Icon(Icons.search),
                border: const OutlineInputBorder(),
              ),
              onSubmitted: _load,
            ),
          ),
          SizedBox(
            height: 52 * fontGrow(context),
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              children: mangaSites.map((AdultSite s) {
                return Padding(
                  padding:
                      const EdgeInsets.only(right: 8, top: 8, bottom: 8),
                  child: ChoiceChip(
                    avatar: const Icon(Icons.menu_book, size: 16),
                    label: Text(s.name),
                    selected: s.id == _site.id,
                    onSelected: (_) {
                      if (widget.adult && !mangaAdultAllowed()) return;
                      // Select + load natively; never open the website.
                      setState(() => _site = s);
                      _load(_box.text.trim());
                    },
                  ),
                );
              }).toList(),
            ),
          ),
          if (_note.isNotEmpty && !_busy)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 2, 14, 8),
              child: Text(_note,
                  style: TextStyle(
                      color: Theme.of(context).colorScheme.error)),
            ),
          if (_busy) const LinearProgressIndicator(),
          Expanded(
            child: _items.isEmpty && !_busy
                // Failure and empty looked identical with no way
                // back except re-submitting the search field.
                ? Center(
                    child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                        Text('No manga found on ${_site.name}'),
                        TextButton(
                            onPressed: () => _load(_box.text.trim()),
                            child: const Text('আবার চেষ্টা করুন')),
                      ]))
                : GridView.builder(
                    padding: const EdgeInsets.all(10),
                    gridDelegate:
                        SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: gridCols(context, target: 115),
                      crossAxisSpacing: 10,
                      mainAxisSpacing: 12,
                      childAspectRatio: 0.6,
                    ),
                    itemCount: _items.length,
                    itemBuilder: (BuildContext context, int i) {
                      final MangaItem m = _items[i];
                      return PosterSemantics(
                        label: m.title,
                        onTap: () => pushOnce(
                            context,
                            MaterialPageRoute<void>(
                                builder: (_) =>
                                    MangaDetailScreen(item: m, adult: widget.adult))),
                        child: InkWell(
                        onTap: () => pushOnce(
                            context,
                            MaterialPageRoute<void>(
                                builder: (_) =>
                                    MangaDetailScreen(item: m, adult: widget.adult))),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Expanded(
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(10),
                                child: m.cover.isEmpty
                                    ? const Center(
                                        child: Icon(Icons.menu_book))
                                    : Image.network(m.cover,
                                        headers: mangaImageHeaders(m),
                                        fit: BoxFit.cover,
                                        width: double.infinity,
                                        cacheWidth: 360,
                                        errorBuilder: (BuildContext c,
                                                Object e, StackTrace? s) =>
                                            const Center(
                                                child:
                                                    Icon(Icons.broken_image))),
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(m.title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700)),
                          ],
                        ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class MangaDetailScreen extends StatefulWidget {
  const MangaDetailScreen({super.key, required this.item, this.adult = false});
  final MangaItem item;
  final bool adult;
  @override
  State<MangaDetailScreen> createState() => _MangaDetailState();
}

class _MangaDetailState extends State<MangaDetailScreen> {
  List<MangaChapter> _chapters = <MangaChapter>[];
  bool _busy = true;
  String _bangla = '';
  String _note = '';
  String _desc = '';
  String _cover = '';

  @override
  void initState() {
    super.initState();
    AdultGate.enabled.addListener(_gateChanged);
    AdultGate.unlockTick.addListener(_gateChanged);
    if (widget.adult && !mangaAdultAllowed()) {
      _busy = false;
      _gateLocked = true;
      return;
    }
    _loadChapters();
  }

  bool _chaptersStarted = false;

  void _loadChapters() {
    if (_chaptersStarted) return;
    _chaptersStarted = true;
    // Native only: MangaDex API feed, other sources parsed in-app.
    final Future<MangaDetailData> fut = widget.item.siteId == 'mangadex'
        ? mangaDexChapters(widget.item.id, adult: widget.adult).then(
            (List<MangaChapter> c) => MangaDetailData(c, '', ''))
        : mangaSiteDetail(widget.item);
    fut.then((MangaDetailData d) {
      if (!mounted) return;
      setState(() {
        _chapters = d.chapters;
        _busy = false;
        _note = mangaLastNote;
        if (d.description.isNotEmpty) _desc = d.description;
        if (d.cover.isNotEmpty && widget.item.cover.isEmpty) {
          _cover = d.cover;
        }
      });
    }).catchError((Object e) {
      debugPrint('manga chapters failed: $e');
      if (mounted) setState(() => _busy = false);
    });
  }

  bool _gateLocked = false;

  void _gateChanged() {
    if (!mounted || !widget.adult) return;
    final bool locked = !mangaAdultAllowed();
    if (locked == _gateLocked && _chaptersStarted) return;
    _gateLocked = locked;
    // PIN entered while this screen sat locked: load now, not never.
    if (!locked && !_chaptersStarted) {
      setState(() => _busy = true);
      _loadChapters();
    } else {
      setState(() {});
    }
  }

  @override
  void dispose() {
    AdultGate.enabled.removeListener(_gateChanged);
    AdultGate.unlockTick.removeListener(_gateChanged);
    super.dispose();
  }

  bool _translating = false;

  Future<void> _translate() async {
    if (_translating) return;
    setState(() => _translating = true);
    try {
      await _translateInner();
    } finally {
      if (mounted) setState(() => _translating = false);
    }
  }

  Future<void> _translateInner() async {
    final List<String> lines = <String>[
      widget.item.title,
      if (widget.item.description.isNotEmpty)
        // runes, not substring: 900 could split a surrogate pair.
        String.fromCharCodes(widget.item.description.runes.take(900)),
    ];
    final List<String> out = await workerTranslateBangla(lines);
    if (!mounted) return;
    // Gate closed during translation: do not keep adult Bangla
    // ready to paint when the gate reopens.
    if (widget.adult && !mangaAdultAllowed()) return;
    final clean = out.where((String l) => l.trim().isNotEmpty).toList();
    setState(() {
      _bangla = clean.isEmpty
          ? 'Worker থেকে অনুবাদ এলো না।'
          : clean.join('\n\n');
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.adult && !mangaAdultAllowed()) {
      return const Scaffold(body: Center(child: Text('18+ is OFF')));
    }
    return Scaffold(
      appBar: AppBar(
          title: Text(widget.item.title,
              maxLines: 1, overflow: TextOverflow.ellipsis)),
      // Lazy chapter list: a 1000+ chapter series must not build every
      // ListTile up front (SliverList.builder builds only visible rows).
      body: CustomScrollView(
        slivers: <Widget>[
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(14, 14, 14, 0),
            sliver: SliverList.list(children: <Widget>[
          if ((widget.item.cover.isNotEmpty ? widget.item.cover : _cover)
              .isNotEmpty)
            ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: Image.network(
                  widget.item.cover.isNotEmpty ? widget.item.cover : _cover,
                  headers: mangaImageHeaders(widget.item),
                  height: 260,
                  width: double.infinity,
                  fit: BoxFit.cover,
                  cacheWidth: 720,
                  errorBuilder: (BuildContext c, Object e, StackTrace? s) =>
                      const SizedBox.shrink()),
            ),
          const SizedBox(height: 10),
          Text(widget.item.title,
              style:
                  const TextStyle(fontSize: 19, fontWeight: FontWeight.w800)),
          if ((widget.item.description.isNotEmpty
                  ? widget.item.description
                  : _desc)
              .isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                  widget.item.description.isNotEmpty
                      ? widget.item.description
                      : _desc,
                  maxLines: 6, overflow: TextOverflow.ellipsis),
            ),
          const SizedBox(height: 10),
          OutlinedButton.icon(
            onPressed: _translating ? null : _translate,
            icon: _translating
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.translate),
            label: Text(_translating
                ? 'অনুবাদ হচ্ছে…'
                : 'বাংলা অনুবাদ (Worker Gemini)'),
          ),
          if (_bangla.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: SelectableText(_bangla),
            ),
          const SizedBox(height: 16),
          Text(
              _chapters.isEmpty
                  ? 'Chapters'
                  : 'Chapters (${_chapters.length})',
              style: const TextStyle(
                  fontSize: 16, fontWeight: FontWeight.w800)),
          if (_busy) const LinearProgressIndicator(),
          if (_note.isNotEmpty && !_busy)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(_note,
                  style: TextStyle(
                      color: Theme.of(context).colorScheme.error)),
            ),
          if (!_busy && _chapters.isEmpty)
            TextButton(
                onPressed: () {
                  _chaptersStarted = false;
                  setState(() => _busy = true);
                  _loadChapters();
                },
                child: const Text('আবার চেষ্টা করুন')),
          if (!_busy && _chapters.isEmpty)
            ListTile(
                title: Text(widget.item.siteId == 'mangadex'
                    ? 'No English chapters on MangaDex'
                    : 'No chapters found on ${widget.item.source}')),
            ]),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
            sliver: SliverList.builder(
              itemCount: _chapters.length,
              itemBuilder: (BuildContext context, int i) {
                final MangaChapter c = _chapters[i];
                return ListTile(
                  dense: true,
                  leading: const Icon(Icons.menu_book),
                  title: Text(c.label),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => pushOnce(
                      context,
                      MaterialPageRoute<void>(
                          builder: (_) => MangaReaderScreen(
                              manga: widget.item,
                              chapter: c,
                              chapters: _chapters,
                              adult: widget.adult))),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class MangaReaderScreen extends StatefulWidget {
  const MangaReaderScreen(
      {super.key,
      required this.manga,
      required this.chapter,
      this.chapters = const <MangaChapter>[],
      this.adult = false});
  final MangaItem manga;
  final MangaChapter chapter;

  /// Full chapter list from detail, for prev/next chapter. Order
  /// differs per source (MangaDex asc, HTML sites newest-first),
  /// so adjacency is by chapter NUMBER, never list position.
  final List<MangaChapter> chapters;
  final bool adult;
  @override
  State<MangaReaderScreen> createState() => _MangaReaderState();
}

class _MangaReaderState extends State<MangaReaderScreen> {
  List<String> _pages = <String>[];
  bool _busy = true;
  int _page = 0;
  PageController? _controller;
  String _translation = '';
  bool _translating = false;

  @override
  void initState() {
    super.initState();
    AdultGate.enabled.addListener(_gateChanged);
    AdultGate.unlockTick.addListener(_gateChanged);
    _load();
  }

  bool _loadStarted = false;

  bool _gateLocked = false;

  void _gateChanged() {
    if (!mounted || !widget.adult) return;
    final bool locked = !mangaAdultAllowed();
    if (locked == _gateLocked && _loadStarted) return;
    _gateLocked = locked;
    if (!locked && !_loadStarted) {
      setState(() => _busy = true);
      _load();
    } else {
      setState(() {});
    }
  }

  bool _loading = false;

  Future<void> _load() async {
    if (_loading) return; // retry + gate-unlock raced two loads
    _loading = true;
    try {
      await _loadInner();
    } finally {
      _loading = false;
    }
  }

  Future<void> _loadInner() async {
    if (widget.adult && !mangaAdultAllowed()) {
      _gateLocked = true;
      if (mounted) setState(() => _busy = false);
      return;
    }
    _loadStarted = true;
    // Native only: MangaDex at-home API, other sources parsed in-app.
    final List<String> pages = widget.manga.siteId == 'mangadex'
        ? await mangaDexPages(widget.chapter.id)
        : await mangaSitePages(widget.chapter, widget.manga);
    final String? saved =
        await getPref('mangaPage:${widget.chapter.id}');
    if (saved != null && saved.isNotEmpty) {
      _mangaPrefTouch('mangaPage:${widget.chapter.id}');
    }
    if (!mounted) return;
    setState(() {
      _pages = pages;
      _busy = false;
      _page = int.tryParse(saved ?? '0') ?? 0;
      // Negative saved page crashed PageController(initialPage:).
      if (_page < 0 || _page >= _pages.length) _page = 0;
      _controller?.dispose(); // retry leaked the previous controller
      _controller = PageController(initialPage: _page);
    });
  }

  @override
  void dispose() {
    AdultGate.enabled.removeListener(_gateChanged);
    AdultGate.unlockTick.removeListener(_gateChanged);
    _controller?.dispose();
    super.dispose();
  }

  Future<void> _translateBubble() async {
    if (_translating) return; // double-tap must not double-OCR
    setState(() => _translating = true);
    try {
      await _translateBubbleInner();
    } finally {
      if (mounted) setState(() => _translating = false);
    }
  }

  Future<void> _translateBubbleInner() async {
    // Capture page+image now: swiping during OCR must not paint this
    // page's Bangla over another page (part 95 overlay honesty).
    final int page = _page;
    // 1) Worker OCR on the current page image (cached by image URL, so
    // a reordered page list never serves another page's translation).
    if (_pages.isNotEmpty && page >= 0 && page < _pages.length) {
      final String imageUrl = _pages[page];
      // Stable FNV hash: String.hashCode is not a persistent key and
      // a collision would serve another page's translation.
      // Two independent 31-bit hashes + length: a single 31-bit
      // hash collision served another page's translation.
      int h1 = 0x811c9dc5;
      int h2 = 5381;
      for (final int c in imageUrl.codeUnits) {
        h1 = ((h1 ^ c) * 0x01000193) & 0x7fffffff;
        h2 = ((h2 * 33) ^ c) & 0x7fffffff;
      }
      final String cacheKey =
          'mangaOcr:${widget.chapter.id}:$h1-$h2-${imageUrl.length}';
      final String? cached = await getPref(cacheKey);
      // Gate closed while the cache read was in flight: cached
      // adult Bangla must not paint (worker path already checked).
      if (widget.adult && !mangaAdultAllowed()) return;
      if (cached != null && cached.trim().isNotEmpty) {
        _mangaPrefTouch(cacheKey);
        if (mounted && _page == page) {
          setState(() => _translation = cached);
        }
        return;
      }
      if (mounted && _page == page) {
        setState(() => _translation = 'Worker Gemini OCR চলছে…');
      }
      final List<MangaOcrLine> lines = await workerMangaOcrBangla(
        imageUrl,
        manga: widget.manga.title,
        chapter: widget.chapter.label,
        page: page,
      );
      final List<String> clean = lines
          .map((MangaOcrLine l) => l.bangla.trim())
          .where((String l) => l.isNotEmpty)
          .toList();
      // Gate closed during OCR: do not cache/paint adult Bangla.
      if (widget.adult && !mangaAdultAllowed()) return;
      if (clean.isNotEmpty) {
        final String out = clean.join('\n');
        await _mangaPrefWrite(cacheKey, out); // cache even if swiped away
        if (mounted && _page == page) {
          setState(() => _translation = out);
        }
        return;
      }
      if (mounted && _page == page) setState(() => _translation = '');
      if (_page != page) return; // fallback dialog belongs to its page
    }
    // 2) Fallback: paste bubble text -> Worker /subtr Bangla.
    if (!mounted) return;
    final TextEditingController c = TextEditingController();
    final String? text = await showDialog<String>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: const Text('Bubble text → বাংলা'),
        content: TextField(
          controller: c,
          // Unbounded paste went whole to the Worker per line.
          maxLength: 4000,
          maxLines: 4,
          decoration: const InputDecoration(
              counterText: '',
              hintText: 'Worker OCR এলো না — bubble text paste করুন'),
        ),
        actions: <Widget>[
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, c.text.trim()),
              child: const Text('Translate')),
        ],
      ),
    );
    Future<void>.delayed(const Duration(milliseconds: 400), c.dispose);
    if (text == null || text.isEmpty) return;
    final List<String> lines = text
        .split('\n')
        .where((String l) => l.trim().isNotEmpty)
        .take(200)
        .toList();
    final List<String> out = await workerTranslateBangla(lines);
    // Swiped during the dialog/translate: don't paint this page's
    // Bangla over the page now showing. Gate closed meanwhile:
    // don't keep adult Bangla ready to paint on reopen (the OCR
    // path above already refuses this).
    if (!mounted || _page != page) return;
    if (widget.adult && !mangaAdultAllowed()) return;
    final cleanOut =
        out.where((String l) => l.trim().isNotEmpty).toList();
    setState(() {
      _translation = cleanOut.isEmpty
          ? 'Worker থেকে অনুবাদ এলো না।'
          : cleanOut.join('\n');
    });
  }

  static double? _chapterNum(String label) {
    final RegExpMatch? m =
        RegExp(r'chapter\s*([0-9]+(?:\.[0-9]+)?)', caseSensitive: false)
            .firstMatch(label);
    return m == null ? null : double.tryParse(m.group(1) ?? '');
  }

  /// Nearest chapter with a higher (dir=1) / lower (dir=-1) number
  /// than the current one; null when unknown or at the end, so the
  /// button disables instead of guessing a direction.
  MangaChapter? _adjacentChapter(int dir) {
    final double? cur = _chapterNum(widget.chapter.label);
    if (cur == null) return null;
    MangaChapter? best;
    double? bestNum;
    for (final MangaChapter c in widget.chapters) {
      if (c.id == widget.chapter.id && c.url == widget.chapter.url) {
        continue;
      }
      final double? n = _chapterNum(c.label);
      if (n == null || (dir > 0 ? n <= cur : n >= cur)) continue;
      if (bestNum == null || (dir > 0 ? n < bestNum : n > bestNum)) {
        best = c;
        bestNum = n;
      }
    }
    return best;
  }

  void _openChapter(MangaChapter c) {
    Navigator.of(context).pushReplacement(MaterialPageRoute<void>(
        builder: (_) => MangaReaderScreen(
            manga: widget.manga,
            chapter: c,
            chapters: widget.chapters,
            adult: widget.adult)));
  }

  @override
  Widget build(BuildContext context) {
    if (widget.adult && !mangaAdultAllowed()) {
      return const Scaffold(body: Center(child: Text('18+ is OFF')));
    }
    final MangaChapter? prevChapter = _adjacentChapter(-1);
    final MangaChapter? nextChapter = _adjacentChapter(1);
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: Text('${widget.manga.title} · ${widget.chapter.label}',
            maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: <Widget>[
          IconButton(
            tooltip: 'বাংলা অনুবাদ',
            icon: _translating
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.translate),
            onPressed: _translating ? null : _translateBubble,
          ),
        ],
      ),
      body: _busy
          ? const Center(child: CircularProgressIndicator())
          : _pages.isEmpty
              // Dead end before: back was the only way out.
              ? Center(
                  child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                      Text(
                          mangaLastNote.isEmpty
                              ? 'Pages could not be loaded'
                              : mangaLastNote,
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: Colors.white)),
                      TextButton(
                          onPressed: _load,
                          child: const Text('আবার চেষ্টা করুন')),
                    ]))
              : Column(
                  children: <Widget>[
                    Expanded(
                      child: PageView.builder(
                        controller: _controller,
                        itemCount: _pages.length,
                        onPageChanged: (int i) {
                          // Previous page's Bangla never overlays this one.
                          setState(() {
                            _page = i;
                            _translation = '';
                          });
                          _mangaPrefWrite(
                              'mangaPage:${widget.chapter.id}', '$i');
                        },
                        itemBuilder: (BuildContext context, int i) {
                          // Decode near screen width, not always 1080:
                          // tall pages at 1080 wide are huge bitmaps.
                          final int cacheW = (MediaQuery.sizeOf(context)
                                      .width *
                                  MediaQuery.devicePixelRatioOf(context))
                              .round()
                              .clamp(720, 1080);
                          return InteractiveViewer(
                            minScale: 1,
                            maxScale: 4,
                            child: Image.network(_pages[i],
                                headers: mangaImageHeaders(widget.manga,
                                    referer: widget.chapter.url),
                                fit: BoxFit.contain,
                                cacheWidth: cacheW,
                                loadingBuilder: (BuildContext c, Widget child,
                                    ImageChunkEvent? p) {
                                  return p == null
                                      ? child
                                      : const Center(
                                          child:
                                              CircularProgressIndicator());
                                },
                                errorBuilder: (BuildContext c, Object e,
                                        StackTrace? s) =>
                                    const Center(
                                        child: Icon(Icons.broken_image,
                                            color: Colors.white))),
                          );
                        },
                      ),
                    ),
                    if (_translation.isNotEmpty)
                      Container(
                        width: double.infinity,
                        color: Colors.black87,
                        constraints: const BoxConstraints(maxHeight: 180),
                        padding: const EdgeInsets.all(12),
                        child: SingleChildScrollView(
                          child: SelectableText(_translation,
                              style: const TextStyle(color: Colors.white)),
                        ),
                      ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: <Widget>[
                          IconButton(
                            tooltip: prevChapter == null
                                ? 'আগের chapter নেই'
                                : 'আগের: ${prevChapter.label}',
                            icon: const Icon(Icons.skip_previous,
                                color: Colors.white),
                            onPressed: prevChapter == null
                                ? null
                                : () => _openChapter(prevChapter),
                          ),
                          Text('${_page + 1} / ${_pages.length}',
                              style:
                                  const TextStyle(color: Colors.white)),
                          IconButton(
                            tooltip: nextChapter == null
                                ? 'পরের chapter নেই'
                                : 'পরের: ${nextChapter.label}',
                            icon: const Icon(Icons.skip_next,
                                color: Colors.white),
                            onPressed: nextChapter == null
                                ? null
                                : () => _openChapter(nextChapter),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
    );
  }
}
