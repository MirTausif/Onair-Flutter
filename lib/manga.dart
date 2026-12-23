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

// ---- library / continue reading -------------------------------------
// One pref list (newest first, cap 50): the manga, the chapter
// being read and the page. Reader writes it; MangaScreen surfaces
// it as a Continue reading rail and detail shows a Continue
// button. Adult entries are stored flagged and only ever shown
// on the gated adult screen while the gate is open.
class MangaLibraryEntry {
  MangaLibraryEntry(this.item, this.chapter, this.page, this.adult, this.at);
  final MangaItem item;
  final MangaChapter chapter;
  final int page;
  final bool adult;
  final int at;
}

Future<List<MangaLibraryEntry>> mangaLibrary() async {
  try {
    final dynamic raw = jsonDecode(await getPref('mangaLibrary') ?? '[]');
    if (raw is! List) return <MangaLibraryEntry>[];
    return <MangaLibraryEntry>[
      for (final dynamic e in raw)
        if (e is Map && '${e['id'] ?? ''}'.isNotEmpty)
          MangaLibraryEntry(
            MangaItem(
              id: '${e['id']}',
              title: '${e['title'] ?? ''}',
              cover: '${e['cover'] ?? ''}',
              description: '',
              source: '${e['source'] ?? 'MangaDex'}',
              url: '${e['url'] ?? ''}',
              siteId: '${e['siteId'] ?? 'mangadex'}',
            ),
            MangaChapter('${e['chapterId'] ?? ''}',
                '${e['chapterLabel'] ?? ''}',
                url: '${e['chapterUrl'] ?? ''}'),
            e['page'] is num ? (e['page'] as num).toInt() : 0,
            e['adult'] == true,
            e['at'] is num ? (e['at'] as num).toInt() : 0,
          )
    ];
  } catch (_) {
    return <MangaLibraryEntry>[];
  }
}

Future<void> _mangaLibraryChain = Future<void>.value();

Future<void> mangaLibrarySave(MangaItem item, MangaChapter chapter,
    int page, bool adult) {
  // Serialized: rapid page swipes raced read-modify-write and
  // could resurrect an older page/entry order.
  _mangaLibraryChain = _mangaLibraryChain.then((_) async {
  try {
    final List<MangaLibraryEntry> old = await mangaLibrary();
    final List<Map<String, dynamic>> next = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': item.id,
        'title': item.title,
        'cover': item.cover,
        'source': item.source,
        'url': item.url,
        'siteId': item.siteId,
        'chapterId': chapter.id,
        'chapterLabel': chapter.label,
        'chapterUrl': chapter.url,
        'page': page,
        'adult': adult,
        'at': DateTime.now().millisecondsSinceEpoch,
      },
      for (final MangaLibraryEntry e in old)
        if (!(e.item.siteId == item.siteId && e.item.id == item.id))
          <String, dynamic>{
            'id': e.item.id,
            'title': e.item.title,
            'cover': e.item.cover,
            'source': e.item.source,
            'url': e.item.url,
            'siteId': e.item.siteId,
            'chapterId': e.chapter.id,
            'chapterLabel': e.chapter.label,
            'chapterUrl': e.chapter.url,
            'page': e.page,
            'adult': e.adult,
            'at': e.at,
          },
    ].take(50).toList();
    await setPref('mangaLibrary', jsonEncode(next));
  } catch (_) {}
  });
  return _mangaLibraryChain;
}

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
  MangaChapter(this.id, this.label,
      {this.url = '', this.externalUrl = '', this.pageCount = -1});
  final String id;
  final String label;
  final String url; // non-MangaDex chapter page, fetched natively

  /// MangaDex external chapter (e.g. Manga UP): at-home returns an
  /// empty hash / 0-1 placeholder page, never the real pages.
  /// Verified 2026-12-23 on Sono Bisque Doll: all 220 English
  /// chapters are external, 4 with 0 pages, 216 with 1 placeholder.
  final String externalUrl;
  final int pageCount; // -1 = unknown (non-MangaDex sources)
  bool get isExternalPlaceholder =>
      externalUrl.isNotEmpty && pageCount >= 0 && pageCount <= 1;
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
    'This source is not answering right now (blocked or verification). '
    'No website will be opened — pick another source or try again.';

// MangaDex API bot-challenges browser user-agents ("if this isn't a
// browser, don't send a browser UA", verified 2026-12-23: browser UA
// -> challenge page, app UA -> JSON). adultGet's default UA is a
// browser UA for the HTML sources, so every MangaDex API call must
// override it or search/chapters/pages all read as blocked.
const Map<String, String> _mangaDexHeaders = <String, String>{
  'user-agent': 'Onair/1.0 (Android)',
};

Future<List<MangaItem>> mangaDexSearch(String query,
    {bool adult = false, int offset = 0}) async {
  final String ratings = adult && mangaAdultAllowed()
      ? 'contentRating[]=erotica&contentRating[]=pornographic'
      : 'contentRating[]=safe&contentRating[]=suggestive';
  final String url = 'https://api.mangadex.org/manga?limit=24'
      '&offset=${offset < 0 ? 0 : offset}'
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
      // title.en is often missing (Sono Bisque Doll only has ja-ro);
      // the English name then lives in altTitles. Preferring it also
      // makes the cross-source fallback search match other sites.
      String altEn = '';
      for (final dynamic alt
          in (attrs['altTitles'] is List ? attrs['altTitles'] as List : <dynamic>[])) {
        if (alt is Map && '${alt['en'] ?? ''}'.trim().isNotEmpty) {
          altEn = '${alt['en']}'.trim();
          break;
        }
      }
      out.add(MangaItem(
        id: '${m['id']}',
        title: '${titleMap['en'] ?? (altEn.isNotEmpty ? altEn : (titleMap.isEmpty ? 'Untitled' : titleMap.values.first))}',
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
          externalUrl: '${a['externalUrl'] ?? ''}',
          pageCount: a['pages'] is num
              ? (a['pages'] as num).toInt()
              : int.tryParse('${a['pages'] ?? ''}') ?? -1,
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

/// MangaDex at-home: GET /at-home/server/{chapterId} ->
/// {baseUrl, chapter:{hash, data:[files], dataSaver:[files]}};
/// page URL = baseUrl + /data/{hash}/{file} (or /data-saver/...).
/// External chapters answer 200 with an empty hash and empty data
/// (or one placeholder page) — that is NOT a loadable chapter, so
/// it returns [] and the reader falls back to another source.
/// One bounded retry: a single transient failure used to dead-end
/// the reader on "Pages could not be loaded".
Future<List<String>> mangaDexPages(String chapterId) async {
  for (int attempt = 0; attempt < 2; attempt++) {
    if (attempt > 0) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    final AdultFetchResult r = await adultGet(
        'https://api.mangadex.org/at-home/server/'
        '${Uri.encodeComponent(chapterId)}?forcePort443=true',
        timeoutSec: 15, headers: _mangaDexHeaders);
    if (!r.ok || _isChallenge(r.body)) continue;
    try {
      final dynamic j = jsonDecode(r.body);
      if (j is! Map || j['chapter'] is! Map) continue;
      String base = '${j['baseUrl'] ?? ''}'.trim();
      while (base.endsWith('/')) {
        base = base.substring(0, base.length - 1);
      }
      final Map<dynamic, dynamic> chapter =
          j['chapter'] as Map<dynamic, dynamic>;
      final String hash = '${chapter['hash'] ?? ''}'.trim();
      // data first (full quality); dataSaver when data is empty.
      List<dynamic> files = chapter['data'] is List
          ? chapter['data'] as List<dynamic>
          : <dynamic>[];
      String kind = 'data';
      if (files.where((dynamic f) => f is String && f.isNotEmpty).isEmpty &&
          chapter['dataSaver'] is List) {
        files = chapter['dataSaver'] as List<dynamic>;
        kind = 'data-saver';
      }
      final Uri? baseUri = Uri.tryParse(base);
      if (baseUri == null ||
          baseUri.scheme != 'https' ||
          baseUri.host.isEmpty ||
          baseUri.userInfo.isNotEmpty ||
          hash.isEmpty) {
        // Empty hash = external chapter: retrying cannot fix it.
        mangaLastNote =
            'This chapter is external on MangaDex, so MangaDex has '
            'no pages for it.';
        return <String>[];
      }
      final List<String> pages = files
          .where((dynamic f) => f is String && f.trim().isNotEmpty)
          .map((dynamic f) =>
              '$base/$kind/${Uri.encodeComponent(hash)}/'
              '${Uri.encodeComponent((f as String).trim())}')
          .toList();
      if (pages.isNotEmpty) {
        mangaLastNote = '';
        return pages;
      }
      mangaLastNote =
          'This chapter is external on MangaDex, so MangaDex has '
          'no pages for it.';
      return <String>[];
    } catch (e) {
      debugPrint('MangaDex at-home failed: $e');
    }
  }
  mangaLastNote = 'MangaDex did not answer for this chapter. '
      'Check your internet and try again.';
  return <String>[];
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
/// Page 2+ URL for an HTML source listing: WordPress/Madara
/// browse paths take /page/N/, query-string searches take
/// &page=N (both shapes the manga sources use).
String mangaPageUrl(String url, int page) {
  if (page <= 1) return url;
  if (url.contains('?')) return '$url&page=$page';
  return '${url.endsWith('/') ? url : '$url/'}page/$page/';
}

Future<List<MangaItem>> mangaSiteSearch(AdultSite site, String query,
    {int page = 1}) async {
  mangaLastNote = '';
  final String q = query.trim();
  final String base =
      (q.isEmpty || site.id == 'flamecomics') ? site.browseUrl() : site.searchUrl(q);
  final String url = mangaPageUrl(base, page);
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
    mangaLastNote = 'Nothing found on ${site.name}. '
        'Try another title or another source.';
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
    mangaLastNote = 'No chapter list found on ${item.source}.';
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
    mangaLastNote = 'No pages found for this chapter on ${item.source}.';
  }
  return pages;
}

/// Cover/page CDNs often check Referer; MangaDex uploads do not.
Map<String, String>? mangaImageHeaders(MangaItem item, {String referer = ''}) {
  // MangaDex@Home nodes reject browser-like user agents (verified
  // 2026-12-23: Mozilla UA -> 404, app UA -> 200 image). Image.network
  // would otherwise send the Dart UA; pin the same app UA as the API.
  if (item.siteId == 'mangadex') {
    return const <String, String>{'User-Agent': 'Onair/1.0 (Android)'};
  }
  final String ref =
      referer.isNotEmpty ? referer : (mangaSiteById(item.siteId)?.base ?? '');
  return ref.isEmpty ? null : <String, String>{'Referer': ref};
}


/// Pages plus the source they actually came from, so the reader
/// sends the right image headers and caches translation per page.
class MangaPagesResult {
  MangaPagesResult(this.pages, this.item, this.chapter);
  final List<String> pages;
  final MangaItem item;
  final MangaChapter chapter;
}

List<String> _titleTokens(String t) => t
    .toLowerCase()
    .replaceAll(RegExp(r'[^a-z0-9]+'), ' ')
    .trim()
    .split(RegExp(r'\s+'))
    .where((String w) => w.isNotEmpty)
    .toList();

/// A fallback candidate must be the same series, not a spin-off:
/// exact token match, or it contains every query token (subtitle
/// variants). "Sono Bisque Doll wa H o Suru" is rejected for
/// "...wa Koi o Suru" because it is missing a query token.
bool _sameSeries(String query, String candidate) {
  final List<String> q = _titleTokens(query);
  final List<String> c = _titleTokens(candidate);
  if (q.isEmpty || c.isEmpty) return false;
  if (q.join(' ') == c.join(' ')) return true;
  final Set<String> cSet = c.toSet();
  return q.every(cSet.contains);
}

double _seriesScore(String query, String candidate) {
  final List<String> q = _titleTokens(query);
  final List<String> c = _titleTokens(candidate);
  if (q.join(' ') == c.join(' ')) return 100;
  // Fewer extra tokens = closer title.
  return 50.0 - (c.length - q.length).abs();
}

/// Cross-source fallback: when the chosen source has no real pages
/// for a chapter (MangaDex external chapters are the common case),
/// search the other native sources in parallel for the same series,
/// match the chapter number (exact, else the whole chapter a split
/// part like 1.1 belongs to), and load its pages in-app. Returns
/// null only when no source produced pages; the caller then shows
/// an honest error instead of a placeholder page.
Future<MangaPagesResult?> mangaFallbackPages(
  MangaItem item,
  MangaChapter chapter, {
  bool adult = false,
  void Function(String status)? onStatus,
}) async {
  if (adult && !mangaAdultAllowed()) return null;
  final double? wantNum = _chapterNum('${chapter.label} ${chapter.url}');
  final List<AdultSite> sites = mangaSites
      .where((AdultSite s) => s.id != item.siteId && s.id != 'mangadex')
      .toList();
  onStatus?.call('Trying another source…');
  final List<List<MangaItem>> found = await Future.wait(<Future<List<MangaItem>>>[
    for (final AdultSite site in sites)
      // One slow/dead source must not hold the reader hostage:
      // mangaSiteSearch itself allows 20 s per source.
      mangaSiteSearch(site, item.title)
          .timeout(const Duration(seconds: 12),
              onTimeout: () => <MangaItem>[])
          .catchError((Object _) => <MangaItem>[]),
  ]);
  if (adult && !mangaAdultAllowed()) return null;
  final List<MangaItem> candidates = <MangaItem>[
    for (final List<MangaItem> list in found)
      for (final MangaItem c in list)
        if (_sameSeries(item.title, c.title)) c,
  ]..sort((MangaItem a, MangaItem b) =>
      _seriesScore(item.title, b.title)
          .compareTo(_seriesScore(item.title, a.title)));
  // One candidate per site, best first, bounded work.
  final Set<String> seenSites = <String>{};
  final List<MangaItem> queue = <MangaItem>[
    for (final MangaItem c in candidates)
      if (seenSites.add(c.siteId)) c,
  ].take(4).toList();
  MangaPagesResult? onePage;
  for (final MangaItem cand in queue) {
    if (adult && !mangaAdultAllowed()) return null;
    onStatus?.call('Loading from ${cand.source}…');
    try {
      final MangaDetailData detail = await mangaSiteDetail(cand)
          .timeout(const Duration(seconds: 15),
              onTimeout: () =>
                  MangaDetailData(<MangaChapter>[], '', ''));
      MangaChapter? pick;
      for (final MangaChapter c in detail.chapters) {
        final double n = _chapterNum('${c.label} ${c.url}');
        if (wantNum != null && wantNum < 1e9 && n == wantNum) {
          pick = c;
          break;
        }
      }
      if (pick == null && wantNum != null && wantNum < 1e9) {
        // Split part (1.1) with no exact match: the whole chapter.
        final double whole = wantNum.floorToDouble();
        for (final MangaChapter c in detail.chapters) {
          if (_chapterNum('${c.label} ${c.url}') == whole) {
            pick = c;
            break;
          }
        }
      }
      pick ??= (wantNum == null || wantNum >= 1e9) &&
              detail.chapters.isNotEmpty
          ? detail.chapters.first
          : null;
      if (pick == null) continue;
      final List<String> pages = await mangaSitePages(pick, cand)
          .timeout(const Duration(seconds: 15),
              onTimeout: () => <String>[]);
      if (pages.length > 1) return MangaPagesResult(pages, cand, pick);
      if (pages.length == 1) {
        onePage ??= MangaPagesResult(pages, cand, pick);
      }
    } catch (e) {
      debugPrint('manga fallback ${cand.source} failed: $e');
    }
  }
  return onePage;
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
  bool _moreBusy = false, _noMore = false;
  int _page = 1;
  String _query = '';
  List<MangaLibraryEntry> _library = <MangaLibraryEntry>[];
  int _req = 0;
  AdultSite _site = mangaSites.first; // chip-selected native source
  String _note = '';

  @override
  void initState() {
    super.initState();
    AdultGate.enabled.addListener(_gateChanged);
    AdultGate.unlockTick.addListener(_gateChanged);
    _load('');
    _loadLibrary();
  }

  Future<void> _loadLibrary() async {
    final List<MangaLibraryEntry> lib = await mangaLibrary();
    if (!mounted) return;
    setState(() => _library = <MangaLibraryEntry>[
          for (final MangaLibraryEntry e in lib)
            if (e.adult == widget.adult &&
                (!e.adult || mangaAdultAllowed()))
              e
        ]);
  }

  void _gateChanged() {
    if (!mounted || !widget.adult) return;
    // Gate turned OFF under an open adult screen: drop hentai items
    // at once instead of leaving them tappable.
    if (!mangaAdultAllowed()) {
      _req++;
      setState(() {
        _items = <MangaItem>[];
        _library = <MangaLibraryEntry>[];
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
    _query = q;
    _page = 1;
    _noMore = false;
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
      _noMore = r.length < 12;
      _note = mangaLastNote;
    });
    _loadLibrary();
  }

  /// Next page: MangaDex offset, HTML /page/2/ (or &page=2).
  /// Deduped by site+id/url; a page with nothing new ends it
  /// honestly instead of looping the same listing forever.
  Future<void> _loadMore() async {
    if (_moreBusy || _busy || _noMore) return;
    if (widget.adult && !mangaAdultAllowed()) return;
    final int mine = _req;
    final AdultSite site = _site;
    final int nextPage = _page + 1;
    setState(() => _moreBusy = true);
    final List<MangaItem> r = site.id == 'mangadex'
        ? await mangaDexSearch(_query,
            adult: widget.adult, offset: _page * 24)
        : await mangaSiteSearch(site, _query, page: nextPage);
    if (!mounted || mine != _req) return;
    final Set<String> seen = <String>{
      for (final MangaItem i in _items) '${i.siteId}|${i.id}|${i.url}'
    };
    final List<MangaItem> fresh = <MangaItem>[
      for (final MangaItem i in r)
        if (seen.add('${i.siteId}|${i.id}|${i.url}')) i
    ];
    setState(() {
      _items = <MangaItem>[..._items, ...fresh];
      _page = nextPage;
      _moreBusy = false;
      if (fresh.isEmpty) _noMore = true;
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
          if (_library.isNotEmpty) ...<Widget>[
            const Padding(
              padding: EdgeInsets.fromLTRB(14, 6, 14, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('Continue reading',
                    style: TextStyle(
                        fontSize: 16, fontWeight: FontWeight.w800)),
              ),
            ),
            SizedBox(
              height: 92,
              child: ListView.builder(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                itemCount: _library.length,
                itemBuilder: (BuildContext context, int i) {
                  final MangaLibraryEntry e = _library[i];
                  return Padding(
                    padding: const EdgeInsets.only(right: 10),
                    child: InkWell(
                      onTap: () {
                        if (widget.adult && !mangaAdultAllowed()) return;
                        pushOnce(
                            context,
                            MaterialPageRoute<void>(
                                builder: (_) => MangaReaderScreen(
                                    manga: e.item,
                                    chapter: e.chapter,
                                    adult: widget.adult)));
                      },
                      child: SizedBox(
                        width: 210,
                        child: Row(children: <Widget>[
                          ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: SizedBox(
                              width: 52,
                              height: 76,
                              child: e.item.cover.isEmpty
                                  ? const Center(
                                      child: Icon(Icons.menu_book))
                                  : Image.network(e.item.cover,
                                      headers: mangaImageHeaders(e.item),
                                      fit: BoxFit.cover,
                                      cacheWidth: 180,
                                      errorBuilder: (BuildContext c,
                                              Object err, StackTrace? s) =>
                                          const Center(
                                              child: Icon(Icons.menu_book))),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: <Widget>[
                                Text(e.item.title,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        fontWeight: FontWeight.w700)),
                                Text(
                                    '${e.chapter.label} · page ${e.page + 1}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12)),
                                Text(e.item.source,
                                    style: const TextStyle(fontSize: 12)),
                              ],
                            ),
                          ),
                        ]),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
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
                            child: const Text('Try again')),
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
          if (_items.isNotEmpty && !_noMore)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: OutlinedButton(
                onPressed: _moreBusy ? null : _loadMore,
                child: Text(_moreBusy ? 'Loading…' : 'Show more'),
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
  MangaLibraryEntry? _continue;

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
    mangaLibrary().then((List<MangaLibraryEntry> lib) {
      if (!mounted) return;
      for (final MangaLibraryEntry e in lib) {
        if (e.item.siteId == widget.item.siteId &&
            e.item.id == widget.item.id &&
            e.adult == widget.adult) {
          setState(() => _continue = e);
          break;
        }
      }
    });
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
          ? 'No translation came back. Try again.'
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
          if (_continue != null) ...<Widget>[
            FilledButton.icon(
              onPressed: () {
                if (widget.adult && !mangaAdultAllowed()) return;
                pushOnce(
                    context,
                    MaterialPageRoute<void>(
                        builder: (_) => MangaReaderScreen(
                            manga: widget.item,
                            chapter: _continue!.chapter,
                            chapters: _chapters,
                            adult: widget.adult)));
              },
              icon: const Icon(Icons.play_arrow),
              label: Text(
                  'Continue · ${_continue!.chapter.label} · page ${_continue!.page + 1}'),
            ),
            const SizedBox(height: 10),
          ],
          OutlinedButton.icon(
            onPressed: _translating ? null : _translate,
            icon: _translating
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.translate),
            label: Text(_translating
                ? 'Translating…'
                : 'Translate to Bangla'),
          ),
          if (_bangla.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: SelectableText(_bangla),
            ),
          const SizedBox(height: 16),
          if (_chapters.any((MangaChapter c) => c.isExternalPlaceholder))
            const Padding(
              padding: EdgeInsets.only(bottom: 8),
              child: Text(
                  'Some chapters are external on MangaDex. Opening one '
                  'loads it from another source automatically.'),
            ),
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
                child: const Text('Try again')),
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
                  subtitle: c.isExternalPlaceholder
                      ? const Text('External on MangaDex — opens from '
                          'another source')
                      : null,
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
  String _status = 'Loading pages…';
  String _error = '';
  // Source the pages really came from (fallback may differ).
  late MangaItem _sourceItem = widget.manga;
  late MangaChapter _sourceChapter = widget.chapter;
  int _page = 0;
  PageController? _controller;
  String _translation = '';
  bool _translating = false;
  bool _downloading = false;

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
    // No setState on first load (called from initState; fields
    // already hold these values). Retry needs the spinner back.
    if (mounted && !_busy) {
      setState(() {
        _busy = true;
        _error = '';
        _status = 'Loading pages…';
      });
    } else {
      _error = '';
      _status = 'Loading pages…';
    }
    // Native only: MangaDex at-home API, other sources parsed in-app.
    // An external MangaDex chapter (0-1 placeholder page) never goes
    // to at-home expecting real pages; it falls back directly.
    List<String> pages = <String>[];
    MangaItem sourceItem = widget.manga;
    MangaChapter sourceChapter = widget.chapter;
    if (!widget.chapter.isExternalPlaceholder) {
      pages = widget.manga.siteId == 'mangadex'
          ? await mangaDexPages(widget.chapter.id)
          : await mangaSitePages(widget.chapter, widget.manga);
      if (pages.length == 1 &&
          widget.manga.siteId == 'mangadex' &&
          widget.chapter.externalUrl.isNotEmpty) {
        pages = <String>[]; // external placeholder, not a chapter
      }
    }
    if (pages.isEmpty) {
      final MangaPagesResult? fb = await mangaFallbackPages(
        widget.manga,
        widget.chapter,
        adult: widget.adult,
        onStatus: (String st) {
          if (mounted) setState(() => _status = st);
        },
      );
      if (fb != null && fb.pages.isNotEmpty) {
        pages = fb.pages;
        sourceItem = fb.item;
        sourceChapter = fb.chapter;
        mangaLastNote = '';
      }
    }
    final String? saved =
        await getPref('mangaPage:${widget.chapter.id}');
    if (saved != null && saved.isNotEmpty) {
      _mangaPrefTouch('mangaPage:${widget.chapter.id}');
    }
    if (!mounted) return;
    setState(() {
      _pages = pages;
      _sourceItem = sourceItem;
      _sourceChapter = sourceChapter;
      _busy = false;
      _error = pages.isEmpty
          ? (widget.chapter.isExternalPlaceholder
              ? 'This chapter is external on MangaDex and no other '
                  'source had it. Check your internet and try again.'
              : (mangaLastNote.isEmpty
                  ? 'Pages could not be loaded. Check your internet '
                      'and try again.'
                  : mangaLastNote))
          : '';
      _page = int.tryParse(saved ?? '0') ?? 0;
      // Negative saved page crashed PageController(initialPage:).
      if (_page < 0 || _page >= _pages.length) _page = 0;
      _controller?.dispose(); // retry leaked the previous controller
      _controller = PageController(initialPage: _page);
    });
    if (_pages.isNotEmpty) {
      mangaLibrarySave(widget.manga, widget.chapter, _page, widget.adult);
    }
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
          'mangaOcr:${_sourceChapter.id}:$h1-$h2-${imageUrl.length}';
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
        setState(() => _translation = 'Translating this page…');
      }
      final List<MangaOcrLine> lines = await workerMangaOcrBangla(
        imageUrl,
        manga: _sourceItem.title,
        chapter: _sourceChapter.label,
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
        title: const Text('Translate bubble text'),
        content: TextField(
          controller: c,
          // Unbounded paste went whole to the Worker per line.
          maxLength: 4000,
          maxLines: 4,
          decoration: const InputDecoration(
              counterText: '',
              hintText: 'Paste the bubble text here'),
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
          ? 'No translation came back. Try again.'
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

  /// Download every loaded page through the native download
  /// engine (Download/Onair), oldest page first. Honest count:
  /// only pages the engine accepted are reported as started.
  Future<void> _downloadChapter() async {
    if (_downloading || _pages.isEmpty) return;
    setState(() => _downloading = true);
    int ok = 0;
    try {
      for (int i = 0; i < _pages.length; i++) {
        final String url = _pages[i];
        final String path = Uri.tryParse(url)?.path ?? '';
        final String ext = path.contains('.')
            ? path.split('.').last.toLowerCase()
            : 'jpg';
        final Map r = await dlAdd(
            url,
            '${widget.manga.title} ${widget.chapter.label} '
            'p${(i + 1).toString().padLeft(3, '0')}',
            ext.length <= 5 ? ext : 'jpg',
            referer: _sourceChapter.url);
        if (r['ok'] == true) ok++;
      }
    } finally {
      if (mounted) setState(() => _downloading = false);
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(ok == 0
            ? 'Download did not start'
            : 'Download started: $ok/${_pages.length} pages')));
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
            tooltip: 'Download chapter',
            icon: _downloading
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.download),
            onPressed: (_downloading || _pages.isEmpty)
                ? null
                : _downloadChapter,
          ),
          IconButton(
            tooltip: 'Translate to Bangla',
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
          ? Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: <Widget>[
              const CircularProgressIndicator(),
              const SizedBox(height: 14),
              Text(_status, style: const TextStyle(color: Colors.white)),
            ]))
          : _pages.isEmpty
              // Dead end before: back was the only way out.
              ? Center(
                  child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                      Text(
                          _error.isEmpty
                              ? 'Pages could not be loaded'
                              : _error,
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: Colors.white)),
                      TextButton(
                          onPressed: _load,
                          child: const Text('Try again')),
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
                          mangaLibrarySave(widget.manga, widget.chapter,
                              i, widget.adult);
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
                                headers: mangaImageHeaders(_sourceItem,
                                    referer: _sourceChapter.url),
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
                                ? 'No previous chapter'
                                : 'Previous: ${prevChapter.label}',
                            icon: const Icon(Icons.skip_previous,
                                color: Colors.white),
                            onPressed: prevChapter == null
                                ? null
                                : () => _openChapter(prevChapter),
                          ),
                          Text(
                              '${_page + 1} / ${_pages.length}'
                              '${_sourceItem.siteId == widget.manga.siteId ? '' : ' · ${_sourceItem.source}'}',
                              style:
                                  const TextStyle(color: Colors.white)),
                          IconButton(
                            tooltip: nextChapter == null
                                ? 'No next chapter'
                                : 'Next: ${nextChapter.label}',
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
