// Manga section for Onair Flutter (parts 94-95).
// Sources: MangaDex public API (no key) + Madara/Themesia/Next.js
// sites parsed natively. Chips SELECT a source and search/read
// in-app; no chip (or anything here) opens a website, so the
// MangaDex verification page can never appear — MangaDex is
// API-only, and a blocked/challenge answer is a note, not a page.
// Reader: PageView + zoom + saved progress. Bangla translation is
// ONE TAP and fully automatic (Ruposh 2026-12-28): tap Translate ->
// the page image goes to the Onair Worker POST /manga-ocr, Groq
// vision reads every text region and returns OCR + Bangla + coords
// (manga_translate.dart, lane D). Lane G (Ruposh): NO bubble/pill
// UI — the original text region is covered in place (inpaint:
// flat cover in the sampled page-background colour, white-out only
// when sampling is unavailable) and the Bangla renders directly
// there, same position, no border/shadow/radius. No paste-text
// box, no manual step, no Gemini, no API key in app. Results
// cached per page image in a pref (mangaOcr: prefix, LRU-pruned).
//
// ASSEMBLED SET (lane recheck B+E, 2026-12-28, NO PUSH, layout NOT
// final — Ruposh layout image pending, existing style only):
// lane G manga.dart + gate hardening + 3-mode wiring
// (manga_modes.dart: All/Colorful/Sketch, unknown All only) +
// registry host gate (manga_registry.dart / manga_sources.dart,
// prefixed imports — manga_sources also defines a MangaChapter,
// this file's own MangaChapter is the reader type, never merge
// the two names) + reader binding to manga_prefetch.dart
// (lane recheck E): cover-skeleton only while a chapter resolves
// (no spinner, no status text in the reader), silent source
// fallback, next-5 pages + next-chapter prefetch, vertical +
// page modes with pinch/double-tap zoom, page+scroll progress,
// highest-quality page bytes (no cacheWidth decode cap on
// reader pages), gate-close cancel/purge, translate retry
// forceRefresh + tap priority, and a page-colour sampler caller
// feeding Colorful/Sketch evidence. Seating dependencies:
// manga_translate.dart must carry the lane G inpaint fields
// (bg/fg/vertical) — the copy beside this file does. Shell:
// staged copy at app/lib/shell.dart defaults tab 11 to
// MangaScreen(); Adult 10 PIN-gated, Manga 11 no PIN, Ai Slop
// 12 last. No new pubspec asset/dependency is needed.
import 'net_image.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show ByteData, BytesBuilder, Uint8List;
import 'dart:ui' as ui show ImageByteFormat, instantiateImageCodec;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import 'adult.dart' show AdultGate;
import 'adult_fetch.dart';
import 'bridge.dart';
import 'anime_characters.dart' show AnimeCharacter, AnimeCharacterService;
import 'manga_categories.dart';
import 'manga_characters.dart';
import 'manga_modes.dart';
import 'manga_prefetch.dart' as pf;
import 'manga_registry.dart' as reg;
import 'manga_sources.dart' as src;
import 'manga_translate.dart';
import 'nav_logos.dart' show mangaWordmarkPng;
import 'theme.dart' show gridCols, pushOnce;

/// Hentai manga is allowed only while the 18+ gate is ON and any
/// Adult PIN has been entered this session. Checked at the data
/// layer too, so a caller passing adult:true can never leak it.
/// Manga tab ENTRY needs no PIN (shell index 11); this gate is
/// about adult/probable-adult CONTENT inside, fail-closed.
bool mangaAdultAllowed() => AdultGate.open;

// ---- adult gate classification (fail-closed, data layer) -----------
// Recheck B finding: the carried file trusted the caller's
// `adult:` bool alone. A deep link / continue entry / direct call
// with adult:false (the default) pointing at an adult title or
// host fetched it ungated, MangaDex responses were never checked
// against their own contentRating, and suggestive (probable
// adult) titles seated in the no-PIN tab with 18+ OFF. So content
// is classified from evidence here — rating, registry host class,
// explicit markers — and every fetch/seat path checks it. The
// caller's bool can only ADD gating, never remove it.

/// MangaDex ratings that are adult, full stop.
bool mangaRatingIsAdult(String rating) =>
    rating == 'erotica' || rating == 'pornographic';

/// Ratings that need the gate: adult, suggestive (probable
/// adult — fail-closed per Ruposh's rule), and any non-empty
/// rating we do not recognise. '' = not stated (legacy rows);
/// [mangaItemNeedsGate] decides that case per source.
bool mangaRatingNeedsGate(String rating) =>
    rating.isNotEmpty && rating != 'safe';

final RegExp _adultMarker = RegExp(
    r'(18\+|\bhentai\b|\bporn\w*|\bxxx\b|\buncensored\b|\berotica\b)');

/// Explicit adult marker in title/URL (general sites host adult
/// titles too; a marker title never seats in the normal tab).
bool mangaHasAdultMarker(String title, String url) =>
    _adultMarker.hasMatch('${title.toLowerCase()} ${url.toLowerCase()}');

Map<String, src.MangaAdultClass>? _registryHostClass;

String _hostKey(String host) =>
    host.toLowerCase().replaceFirst(RegExp(r'^www\.'), '');

/// Adult class of a host from the staged registry (312 hosts:
/// adult / uncertain=probable / general). A host in neither the
/// registry nor the known general manga sites is UNCERTAIN —
/// probable adult, gated — never assumed general.
src.MangaAdultClass mangaHostAdultClass(String url, String siteId) {
  final String host = _hostKey(Uri.tryParse(url)?.host ?? '');
  if (host.isEmpty) {
    // MangaDex items carry no site URL (API-only); known chip
    // sources are the general set. Anything else is unproven.
    if (siteId == 'mangadex' || mangaSiteById(siteId) != null) {
      return src.MangaAdultClass.general;
    }
    return src.MangaAdultClass.uncertain;
  }
  const Set<String> knownGeneral = <String>{
    'mangadex.org',
    'api.mangadex.org',
    'uploads.mangadex.org',
  };
  if (knownGeneral.contains(host)) return src.MangaAdultClass.general;
  for (final AdultSite s in mangaSites) {
    if (_hostKey(Uri.tryParse(s.base)?.host ?? '') == host) {
      return src.MangaAdultClass.general;
    }
  }
  Map<String, src.MangaAdultClass>? map = _registryHostClass;
  if (map == null) {
    map = <String, src.MangaAdultClass>{};
    for (final src.MangaSourceDef d in reg.mangaRegistrySeed) {
      final String h = _hostKey(Uri.tryParse(d.baseUrl)?.host ?? '');
      if (h.isNotEmpty) map[h] = d.adultClass;
    }
    _registryHostClass = map;
  }
  return map[host] ?? src.MangaAdultClass.uncertain;
}

/// Explicitly adult content: belongs on the gated adult screen
/// only, never in the normal Manga tab even when 18+ is ON.
bool mangaItemExplicitAdult(MangaItem item) =>
    item.adult ||
    mangaRatingIsAdult(item.rating) ||
    mangaHasAdultMarker(item.title, item.url) ||
    mangaHostAdultClass(item.url, item.siteId) == src.MangaAdultClass.adult;

/// Content that may only be fetched/shown while the gate is open:
/// explicit adult, probable adult (suggestive rating, uncertain
/// host), and MangaDex rows with no stated rating (legacy library
/// rows saved before ratings were stored — unproven, fail-closed;
/// they reappear when the gate opens and re-save with a rating).
bool mangaItemNeedsGate(MangaItem item) =>
    mangaItemExplicitAdult(item) ||
    mangaRatingNeedsGate(item.rating) ||
    mangaHostAdultClass(item.url, item.siteId) !=
        src.MangaAdultClass.general ||
    (item.siteId == 'mangadex' && item.rating.isEmpty && !item.adult);

/// The one seat/fetch decision, shared by search, browse,
/// continue, detail, reader, fallback and download:
///  - gate closed: gated content never seats, whoever asked.
///  - normal tab (adultScreen false): explicit adult never seats,
///    even with the gate open — it lives on the adult screen.
///  - adult screen: everything seats, but only while gate open
///    (the first rule already enforces that).
bool mangaItemMaySeat(MangaItem item, {required bool adultScreen}) {
  if (mangaItemNeedsGate(item) && !mangaAdultAllowed()) return false;
  if (!adultScreen && mangaItemExplicitAdult(item)) return false;
  return true;
}

/// 3-mode classification for one row (manga_modes.dart): page
/// colour > format/tags > origin > source hint, unknown = All
/// only. Evidence rides on the item from its adapter (MangaDex
/// originalLanguage/tags today; HTML sources contribute source
/// hint + bracket/URL markers until their type rows are parsed).
MangaClassification mangaItemClassification(MangaItem item) {
  final AdultSite? site = mangaSiteById(item.siteId);
  final Uri? u = Uri.tryParse(item.url);
  final String base = site?.base ??
      (u != null && u.host.isNotEmpty ? '${u.scheme}://${u.host}' : '');
  return classifyMangaTitle(
    src.MangaTitle(
        sourceId: item.siteId,
        title: item.title,
        url: item.url,
        coverUrl: item.cover,
        adult: mangaItemExplicitAdult(item)),
    source: src.MangaSourceDef(
      id: item.siteId,
      name: item.source,
      baseUrl: base,
      adultClass: mangaHostAdultClass(item.url, item.siteId),
    ),
    format: item.format,
    tags: item.tags,
    origin: item.origin,
    // Measured interior-page colour (reader sampler, lane E):
    // strongest evidence, resolves contradictory metadata.
    // Absent/unknown evidence stays All-only, never guessed.
    pageColor: _mangaColorEvidence[_mangaColorKey(item)],
  );
}

bool mangaItemMatchesMode(MangaItem item, MangaMode mode) =>
    mangaModeMatches(mode, mangaItemClassification(item).colorClass);

// ---- one-tap bubble translate binding (lane D client) ---------------
// Transport: native httpText (WebView UA/cookies) POST to the Worker.
// A null native answer is a transport failure, reported as status 0
// so the client maps it to its network error — never a silent empty.
Future<src.MangaHttpResult> _mangaWorkerFetch(Uri url,
    {Map<String, String> headers = const <String, String>{},
    String? postBody}) async {
  final Map<dynamic, dynamic>? r = await nativeHttpText(url.toString(),
      method: postBody == null ? 'GET' : 'POST',
      body: postBody ?? '',
      headers: headers,
      timeoutSec: 60);
  if (r == null) return const src.MangaHttpResult(0, '');
  return src.MangaHttpResult(
      r['status'] is num ? (r['status'] as num).toInt() : 0,
      '${r['body'] ?? ''}',
      finalUrl: '${r['url'] ?? ''}');
}

/// Persistent overlay cache on the existing mangaOcr: pref keys, so
/// the LRU index pruning below covers translations too.
class _MangaPrefCacheStore extends MangaTranslateCacheStore {
  @override
  Future<String?> read(String key) async {
    final String? v = await getPref(key);
    if (v != null && v.isNotEmpty) _mangaPrefTouch(key);
    return v;
  }

  @override
  Future<void> write(String key, String value) =>
      _mangaPrefWrite(key, value);
}

/// Shared client: its in-flight dedupe + pacing must span reader
/// screens, so it lives here, not in the reader State.
final MangaTranslator mangaTranslator = MangaTranslator(
  fetch: _mangaWorkerFetch,
  workerBaseUrl: adultWorkerUrl,
  adultAllowed: mangaAdultAllowed,
  cacheStore: _MangaPrefCacheStore(),
);


// ---- prefetch layer binding (lane recheck E) -------------------------
// manga_prefetch.dart is pure Dart: transport, disk, progress
// persistence and the adult gate are injected here. The reader
// below renders only its phases (instant / cover skeleton /
// ready / failed) — no spinner, no status text, silent fallback.

String _mangaHash(String s) {
  int a = 0xcbf29ce484222325;
  int b = 0x84222325cbf29ce4;
  for (final int c in utf8.encode(s)) {
    a = (a ^ c) * 0x100000001b3;
    b = (b * 0x100000001b3) ^ c;
  }
  return '${a.toRadixString(36)}_${b.toRadixString(36)}_${s.length}';
}

/// Page bytes over dart:io, headers (Referer/UA) applied, abort
/// on cancel so leave/gate-close really frees the socket, hard
/// 32 MiB ceiling while streaming (oversize fails, never seats,
/// never downgrades to a thumbnail). Highest quality: the URL
/// the adapter gave is fetched as-is, nothing is resized here.
final HttpClient _mangaBytesClient = HttpClient()
  ..connectionTimeout = const Duration(seconds: 6)
  ..maxConnectionsPerHost = 8
  // Browser UA for HTML-source CDNs (the old CachedImage path
  // sent the Dart UA); a page header User-Agent (MangaDex
  // Onair UA) overrides this per request below.
  ..userAgent = 'Mozilla/5.0 (Linux; Android 13; RMX3363) '
      'AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/124.0 Mobile Safari/537.36';

Future<Uint8List> _mangaFetchBytes(Uri url,
    {Map<String, String> headers = const <String, String>{},
    pf.MangaCancelToken? token}) async {
  if (token != null && token.cancelled) {
    throw const HttpException('cancelled');
  }
  final HttpClientRequest req =
      await _mangaBytesClient.getUrl(url).timeout(
            const Duration(seconds: 15),
          );
  token?.onCancel(() {
    try {
      req.abort();
    } catch (_) {}
  });
  req.headers
      .set(HttpHeaders.acceptHeader, 'image/webp,image/*,*/*;q=0.8');
  headers.forEach((String k, String v) {
    try {
      req.headers.set(k, v);
    } catch (_) {} // a bad header name must not kill the page
  });
  final HttpClientResponse res =
      await req.close().timeout(const Duration(seconds: 15));
  if (res.statusCode != HttpStatus.ok) {
    unawaited(res.drain<void>().catchError((Object _) {}));
    throw HttpException('HTTP ${res.statusCode}', uri: url);
  }
  final BytesBuilder data = BytesBuilder(copy: false);
  await for (final List<int> part
      in res.timeout(const Duration(seconds: 20))) {
    if (token != null && token.cancelled) {
      throw const HttpException('cancelled');
    }
    data.add(part);
    if (data.length > (32 << 20)) {
      throw HttpException('page image over 32 MiB', uri: url);
    }
  }
  if (data.isEmpty) throw HttpException('empty page image', uri: url);
  return data.takeBytes();
}

/// Disk backing under the app cache temp dir, beside net_image's
/// onair_img (same home DiskImage already trusts). Keys from the
/// prefetch layer are filesystem-safe; anything else is refused
/// here too, so a poisoned index can never walk the filesystem.
class _MangaDiskStore extends pf.MangaDiskStore {
  static final RegExp _safeKey = RegExp(r'^[a-z0-9_-]+$');
  Future<Directory>? _dirFuture;

  Future<Directory> _dir() => _dirFuture ??= () async {
        final Directory d =
            Directory('${Directory.systemTemp.path}/onair_manga');
        await d.create(recursive: true);
        return d;
      }();

  Future<File?> _file(String key, String ext) async {
    if (!_safeKey.hasMatch(key)) return null;
    return File('${(await _dir()).path}/$key.$ext');
  }

  @override
  Future<Uint8List?> read(String key) async {
    try {
      final File? f = await _file(key, 'bin');
      if (f == null) return null;
      final FileStat st = await f.stat();
      if (st.type != FileSystemEntityType.file) return null;
      // Never load an unbounded file into memory; the prefetch
      // layer treats null as poison and re-fetches.
      if (st.size <= 0 || st.size > (32 << 20)) return null;
      return await f.readAsBytes();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(String key, Uint8List bytes) async {
    final File? f = await _file(key, 'bin');
    if (f == null) return;
    final File tmp =
        File('${f.path}.${identityHashCode(bytes)}.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(f.path);
  }

  @override
  Future<void> delete(String key) async {
    try {
      final File? f = await _file(key, 'bin');
      if (f != null && await f.exists()) await f.delete();
    } catch (_) {}
  }

  @override
  Future<String?> readMeta(String key) async {
    try {
      final File? f = await _file(key, 'meta');
      if (f == null) return null;
      final FileStat st = await f.stat();
      if (st.type != FileSystemEntityType.file ||
          st.size <= 0 ||
          st.size > (4 << 20)) {
        return null;
      }
      return await f.readAsString();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> writeMeta(String key, String value) async {
    final File? f = await _file(key, 'meta');
    if (f == null) return;
    final File tmp =
        File('${f.path}.${identityHashCode(value)}.tmp');
    await tmp.writeAsString(value, flush: true);
    await tmp.rename(f.path);
  }

  @override
  Future<void> deleteMeta(String key) async {
    try {
      final File? f = await _file(key, 'meta');
      if (f != null && await f.exists()) await f.delete();
    } catch (_) {}
  }
}

// ---- progress persistence (page + scroll offset) --------------------
// The prefetch layer emits MangaProgress change-only; persisting
// is debounced here so a vertical-scroll storm cannot become a
// pref-write storm. Writes are accepted only for the chapter a
// live reader registered and only while that reader may seat its
// title — a gate close mid-scroll writes nothing gated.
class _MangaProgressContext {
  _MangaProgressContext(this.chapterUrl, this.mayWrite);
  final String chapterUrl;
  final bool Function() mayWrite;
}

_MangaProgressContext? _mangaProgressContext;
final Map<String, Timer> _mangaProgressTimers = <String, Timer>{};
final Map<String, src.MangaProgress> _mangaProgressPending =
    <String, src.MangaProgress>{};

String _mangaProgressKey(String sourceId, String titleUrl) =>
    'mangaProg:${_mangaHash('$sourceId|$titleUrl')}';

void _mangaProgressSink(src.MangaProgress progress) {
  final _MangaProgressContext? ctx = _mangaProgressContext;
  if (ctx == null || ctx.chapterUrl != progress.chapterUrl) return;
  if (!ctx.mayWrite()) return;
  final String key =
      _mangaProgressKey(progress.sourceId, progress.titleUrl);
  _mangaProgressPending[key] = progress;
  _mangaProgressTimers[key]?.cancel();
  _mangaProgressTimers[key] =
      Timer(const Duration(milliseconds: 700), () {
    final src.MangaProgress? p = _mangaProgressPending.remove(key);
    _mangaProgressTimers.remove(key);
    if (p != null) {
      _mangaPrefWrite(key, jsonEncode(p.toJson()));
    }
  });
}

/// Flush debounced progress now (reader leave / chapter switch),
/// so the last page+offset is never lost to the debounce window.
void mangaFlushProgress() {
  for (final Timer t in _mangaProgressTimers.values) {
    t.cancel();
  }
  _mangaProgressTimers.clear();
  final Map<String, src.MangaProgress> pending =
      Map<String, src.MangaProgress>.of(_mangaProgressPending);
  _mangaProgressPending.clear();
  pending.forEach((String key, src.MangaProgress p) {
    _mangaPrefWrite(key, jsonEncode(p.toJson()));
  });
}

Future<src.MangaProgress?> mangaLoadProgress(
    String sourceId, String titleUrl) async {
  try {
    final String key = _mangaProgressKey(sourceId, titleUrl);
    final String? raw = await getPref(key);
    if (raw == null || raw.isEmpty) return null;
    _mangaPrefTouch(key);
    final dynamic j = jsonDecode(raw);
    if (j is! Map) return null;
    return src.MangaProgress.fromJson(<String, Object?>{
      for (final MapEntry<dynamic, dynamic> e in j.entries)
        '${e.key}': e.value,
    });
  } catch (_) {
    return null;
  }
}

// ---- page-colour evidence (Colorful/Sketch sampler caller) ----------
// Measured interior pages are the strongest mode evidence
// (manga_modes.dart). The reader samples up to 3 interior pages
// (never cover/page 1 — colour inserts live there), stores the
// verdict evidence under a hashed pref key (no title stored),
// and classification consults it. Unknown band stays All-only.
final Map<String, MangaPageColorEvidence> _mangaColorEvidence =
    <String, MangaPageColorEvidence>{};
final Set<String> _mangaColorGatedKeys = <String>{};
final Set<String> _mangaColorLoadedKeys = <String>{};
final Map<String, int> _mangaColorAttempts = <String, int>{};

String _mangaColorKey(MangaItem item) =>
    _mangaHash('${item.siteId}|${mangaTitleUrl(item)}');

String _mangaColorPrefKey(MangaItem item) =>
    'mangaColor:${_mangaColorKey(item)}';

/// Load stored evidence for seat-able rows (caller seat-checks).
/// One pref read per not-yet-loaded title, then memory only.
Future<void> mangaLoadColorEvidence(List<MangaItem> items) async {
  bool changed = false;
  for (final MangaItem item in items) {
    final String key = _mangaColorKey(item);
    if (!_mangaColorLoadedKeys.add(key)) continue;
    try {
      final String? raw = await getPref(_mangaColorPrefKey(item));
      if (raw == null || raw.isEmpty) continue;
      final dynamic j = jsonDecode(raw);
      if (j is! Map) continue;
      final int n = j['n'] is num ? (j['n'] as num).toInt() : 0;
      final double f =
          j['f'] is num ? (j['f'] as num).toDouble() : -1;
      if (n <= 0 || f < 0 || f > 1) continue;
      _mangaColorEvidence[key] = MangaPageColorEvidence(
          pagesSampled: n, saturatedFraction: f);
      if (mangaItemNeedsGate(item)) _mangaColorGatedKeys.add(key);
      _mangaColorAttempts[key] =
          j['a'] is num ? (j['a'] as num).toInt() : 1;
      changed = true;
    } catch (_) {}
  }
  if (changed) _mangaColorTick.value++;
}

/// Bumped when evidence lands so browse/detail re-filter.
final ValueNotifier<int> _mangaColorTick = ValueNotifier<int>(0);

void _mangaPurgeGatedColorEvidence() {
  for (final String key in _mangaColorGatedKeys) {
    _mangaColorEvidence.remove(key);
    _mangaColorLoadedKeys.remove(key);
    _mangaColorAttempts.remove(key);
  }
  _mangaColorGatedKeys.clear();
}

/// Sample interior pages of the open chapter. Fire-and-forget
/// from the reader; never blocks reading, never samples gated
/// pages while the gate is closed, at most 3 attempts per title
/// until a known verdict lands.
Future<void> mangaSamplePageColor({
  required MangaItem item,
  required List<src.MangaPageImage> pages,
  required int startPage,
  required pf.MangaReaderSession session,
  required bool adultPages,
}) async {
  final String key = _mangaColorKey(item);
  final MangaPageColorEvidence? existing = _mangaColorEvidence[key];
  if (existing != null &&
      classifyMangaPageColor(existing).isKnown) {
    return;
  }
  if ((_mangaColorAttempts[key] ?? 0) >= 3) return;
  if (adultPages && !mangaAdultAllowed()) return;
  // Interior pages near where reading starts; index 0/1 are
  // cover/colour-insert territory and never counted.
  final List<int> indices = <int>[];
  for (int i = startPage + 2;
      i < pages.length && indices.length < 3;
      i++) {
    if (i >= 2) indices.add(i);
  }
  for (int i = 2; i < pages.length && indices.length < 3; i++) {
    if (!indices.contains(i)) indices.add(i);
  }
  if (indices.length < 2) return;
  _mangaColorAttempts[key] = (_mangaColorAttempts[key] ?? 0) + 1;
  int sampledPages = 0;
  int totalPixels = 0;
  double chromaticPixels = 0;
  for (final int i in indices) {
    if (session.left) return;
    if (adultPages && !mangaAdultAllowed()) return;
    final Uint8List? bytes = await mangaPrefetcher.fetchPage(
      pages[i],
      priority: pf.MangaFetchPriority.nextPages,
      session: session,
      adult: adultPages,
    );
    if (bytes == null) continue;
    try {
      // Sampling decode only (160px wide) — the reader page
      // itself always paints full-quality bytes.
      final codec =
          await ui.instantiateImageCodec(bytes, targetWidth: 160);
      final frame = await codec.getNextFrame();
      final ByteData? data = await frame.image
          .toByteData(format: ui.ImageByteFormat.rawRgba);
      final int w = frame.image.width;
      final int h = frame.image.height;
      frame.image.dispose();
      if (data == null || w <= 0 || h <= 0) continue;
      final int total = w * h;
      final int step = total > 3000 ? total ~/ 3000 : 1;
      final List<({int r, int g, int b})> pixels =
          <({int r, int g, int b})>[];
      for (int px = 0; px < total; px += step) {
        final int o = px * 4;
        if (o + 3 >= data.lengthInBytes) break;
        if (data.getUint8(o + 3) < 128) continue;
        pixels.add((
          r: data.getUint8(o),
          g: data.getUint8(o + 1),
          b: data.getUint8(o + 2),
        ));
      }
      if (pixels.length < 100) continue;
      sampledPages++;
      totalPixels += pixels.length;
      chromaticPixels +=
          mangaSaturatedFraction(pixels) * pixels.length;
    } catch (_) {
      // Undecodable sample page: no evidence, never a guess.
    }
  }
  if (sampledPages < 2 || totalPixels == 0) return;
  if (adultPages && !mangaAdultAllowed()) return;
  final MangaPageColorEvidence evidence = MangaPageColorEvidence(
    pagesSampled: sampledPages,
    saturatedFraction: chromaticPixels / totalPixels,
  );
  _mangaColorEvidence[key] = evidence;
  _mangaColorLoadedKeys.add(key);
  if (adultPages) _mangaColorGatedKeys.add(key);
  _mangaColorTick.value++;
  _mangaPrefWrite(
    _mangaColorPrefKey(item),
    jsonEncode(<String, Object?>{
      'n': evidence.pagesSampled,
      'f': evidence.saturatedFraction,
      'a': _mangaColorAttempts[key] ?? 1,
    }),
  );
}

// ---- shared prefetcher + gate-close hook ----------------------------
final src.MangaSourceHealth mangaSourceHealth =
    src.MangaSourceHealth();

pf.MangaPrefetcher? _mangaPrefetcher;
bool _mangaGateWatchInstalled = false;

/// The one prefetcher for the whole Manga section: its memory/
/// disk cache, dedupe and health must span browse/detail/reader.
pf.MangaPrefetcher get mangaPrefetcher {
  pf.MangaPrefetcher? p = _mangaPrefetcher;
  if (p == null) {
    p = pf.MangaPrefetcher(
      fetchBytes: _mangaFetchBytes,
      adultAllowed: mangaAdultAllowed,
      disk: _MangaDiskStore(),
      health: mangaSourceHealth,
      onProgress: _mangaProgressSink,
    );
    _mangaPrefetcher = p;
  }
  if (!_mangaGateWatchInstalled) {
    _mangaGateWatchInstalled = true;
    void watch() {
      if (mangaAdultAllowed()) return;
      // Gate closed (18+ OFF or PIN locked): cancel every
      // in-flight/queued job and purge memory state at once,
      // whoever is on screen. Disk bytes stay (prefetch design)
      // but every serve path re-checks the gate; gated colour
      // evidence and translation memory go too. Screens also
      // purge their own rows/pages (existing gate handlers).
      p!.onAdultGateClosed();
      mangaTranslator.clearMemoryCache();
      _mangaPurgeGatedColorEvidence();
      mangaFlushProgress();
    }

    AdultGate.enabled.addListener(watch);
    AdultGate.unlockTick.addListener(watch);
  }
  return p;
}

/// Feed connectivity into the prefetch caps. netType() values
/// beyond 'Offline' are native-side strings; only an explicit
/// mobile/cellular answer tightens caps — unknown stays
/// unmetered rather than guessing a data limit onto Wi-Fi.
Future<void> mangaRefreshMetered() async {
  try {
    final String t = (await netType()).toLowerCase();
    mangaPrefetcher.setMetered(t.contains('mobile') ||
        t.contains('cellular') ||
        t.contains('lte') ||
        t.contains('4g') ||
        t.contains('5g'));
  } catch (_) {}
}

// ---- UI <-> prefetch type bridge ------------------------------------
// This file's MangaItem/MangaChapter are the UI types; the
// prefetch layer speaks manga_sources types. Conversion is
// lossless for identity: MangaDex ids ride in real site URLs,
// HTML chapters keep their page URL, and each adapter remembers
// the UI objects behind the titles/chapters it handed out.
String mangaTitleUrl(MangaItem item) => item.url.isNotEmpty
    ? item.url
    : 'https://mangadex.org/title/${item.id}';

String mangaChapterUrl(MangaItem item, MangaChapter chapter) =>
    chapter.url.isNotEmpty
        ? chapter.url
        : 'https://mangadex.org/chapter/${chapter.id}';

src.MangaTitle mangaSrcTitle(MangaItem item) => src.MangaTitle(
      sourceId: item.siteId,
      title: item.title,
      url: mangaTitleUrl(item),
      coverUrl: item.cover,
      // Gated = explicit adult OR probable (suggestive/uncertain
      // host): the prefetch layer must refuse it gate-closed.
      adult: mangaItemNeedsGate(item),
    );

src.MangaChapter mangaSrcChapter(MangaItem item, MangaChapter c) =>
    src.MangaChapter(
      sourceId: item.siteId,
      titleUrl: mangaTitleUrl(item),
      name: c.label,
      url: mangaChapterUrl(item, c),
      number: src.mangaChapterNumber(c.label),
      adult: mangaItemNeedsGate(item),
    );

/// Transport for registry adapters (seated Madara fallback):
/// same native-first adultGet the UI sources use. A challenge
/// answer maps to 403 so health records blocked, never dead.
Future<src.MangaHttpResult> _mangaRegistryFetch(Uri url,
    {Map<String, String> headers = const <String, String>{},
    String? postBody}) async {
  final AdultFetchResult r = await adultGet(url.toString(),
      timeoutSec: 12, headers: headers);
  if (_isChallenge(r.body)) {
    return src.MangaHttpResult(403, '', finalUrl: r.url);
  }
  return src.MangaHttpResult(r.status, r.body, finalUrl: r.url);
}

/// Adapter over this file's native parsers for one chip source,
/// so the prefetch layer's silent fallback / warm / next-chapter
/// machinery drives the exact fetchers the UI already trusts.
/// Every path seat-checks through mangaItemMaySeat (inside
/// mangaSiteSearch/mangaDexSearch/mangaSiteDetail/mangaSitePages/
/// mangaDexPages) — the caller's adult bool can only add gating.
class _MangaUiAdapter extends src.MangaAdapter {
  _MangaUiAdapter({
    required AdultSite site,
    required bool adultScreen,
    MangaItem? primaryItem,
  })  : _site = site,
        _adultScreen = adultScreen,
        super(
          src.MangaSourceDef(
            id: site.id,
            name: site.name,
            baseUrl: site.base,
            adultClass: primaryItem != null
                ? mangaHostAdultClass(primaryItem.url, site.id)
                : src.MangaAdultClass.general,
          ),
          _mangaRegistryFetch,
          adultAllowed: mangaAdultAllowed,
        );

  final AdultSite _site;
  final bool _adultScreen;
  final Map<String, MangaItem> _items = <String, MangaItem>{};
  final Map<String, (MangaItem, MangaChapter)> _chapters =
      <String, (MangaItem, MangaChapter)>{};

  void register(MangaItem item, List<MangaChapter> chapters) {
    _items[mangaTitleUrl(item)] = item;
    for (final MangaChapter c in chapters) {
      _chapters[mangaChapterUrl(item, c)] = (item, c);
    }
  }

  MangaItem _itemFor(src.MangaTitle title) {
    final MangaItem? known = _items[title.url];
    if (known != null) return known;
    final String id = _site.id == 'mangadex'
        ? title.url.split('/').last
        : title.url;
    final MangaItem item = MangaItem(
      id: id,
      title: title.title,
      cover: title.coverUrl,
      description: '',
      source: _site.name,
      url: _site.id == 'mangadex' ? '' : title.url,
      siteId: _site.id,
      adult: title.adult,
    );
    _items[title.url] = item;
    return item;
  }

  @override
  Future<List<src.MangaTitle>> browse(int page) =>
      search('', page);

  @override
  Future<List<src.MangaTitle>> search(String query, int page) async {
    final List<MangaItem> items = _site.id == 'mangadex'
        ? await mangaDexSearch(query,
            adult: _adultScreen,
            offset: (src.MangaAdapter.clampPage(page) - 1) * 24)
        : await mangaSiteSearch(_site, query,
            page: page, adult: _adultScreen);
    for (final MangaItem i in items) {
      _items[mangaTitleUrl(i)] = i;
    }
    return <src.MangaTitle>[
      for (final MangaItem i in items) mangaSrcTitle(i),
    ];
  }

  @override
  Future<src.MangaDetails> details(src.MangaTitle title) async {
    final MangaItem item = _itemFor(title);
    if (!mangaItemMaySeat(item, adultScreen: _adultScreen)) {
      return src.MangaDetails(title: title);
    }
    final MangaDetailData d = _site.id == 'mangadex'
        ? MangaDetailData(
            await mangaDexChapters(item.id,
                adult: _adultScreen, item: item),
            '',
            '')
        : await mangaSiteDetail(item, adult: _adultScreen);
    register(item, d.chapters);
    return src.MangaDetails(
      title: title,
      description: d.description,
      chapters: <src.MangaChapter>[
        for (final MangaChapter c in d.chapters)
          mangaSrcChapter(item, c),
      ],
    );
  }

  @override
  Future<List<src.MangaPageImage>> pages(
      src.MangaChapter chapter) async {
    final (MangaItem, MangaChapter)? known = _chapters[chapter.url];
    final MangaItem item = known?.$1 ??
        _itemFor(src.MangaTitle(
          sourceId: _site.id,
          title: '',
          url: chapter.titleUrl,
          adult: chapter.adult,
        ));
    final MangaChapter ui = known?.$2 ??
        MangaChapter(
          _site.id == 'mangadex'
              ? chapter.url.split('/').last
              : chapter.url,
          chapter.name,
          url: _site.id == 'mangadex' ? '' : chapter.url,
        );
    // External MangaDex chapter: no real pages there, ever —
    // empty is what makes silent fallback run immediately.
    if (ui.isExternalPlaceholder) return <src.MangaPageImage>[];
    if (!mangaItemMaySeat(item, adultScreen: _adultScreen)) {
      return <src.MangaPageImage>[];
    }
    List<String> urls = _site.id == 'mangadex'
        ? await mangaDexPages(ui.id, adult: _adultScreen, item: item)
        : await mangaSitePages(ui, item, adult: _adultScreen);
    if (_site.id == 'mangadex' &&
        urls.length == 1 &&
        ui.externalUrl.isNotEmpty) {
      urls = <String>[]; // external placeholder, not a chapter
    }
    final Map<String, String> headers =
        mangaImageHeaders(item, referer: ui.url) ??
            const <String, String>{};
    return <src.MangaPageImage>[
      for (final String u in urls)
        src.MangaPageImage(u, headers: headers),
    ];
  }
}

/// Primary adapter for the open title (registered with its
/// chapter list so next-chapter resolution knows every chapter).
_MangaUiAdapter mangaPrimaryAdapter(
    MangaItem item, List<MangaChapter> chapters,
    {required bool adultScreen}) {
  final AdultSite site = mangaSiteById(item.siteId) ?? mangaSites.first;
  final _MangaUiAdapter a = _MangaUiAdapter(
      site: site, adultScreen: adultScreen, primaryItem: item);
  a.register(item, chapters);
  return a;
}

/// Silent-fallback pool, best first: the other chip sources
/// (MangaDex excluded as a fallback target — its external
/// chapters are the usual reason fallback runs, and its feed
/// pagination is slow), then the registry's live-proven Madara
/// seats. Adult/uncertain seats join ONLY on the adult screen
/// with the gate open; a general title in the normal tab can
/// never silently fall back to an adult source.
List<src.MangaAdapter> mangaFallbackAdapters(MangaItem item,
    {required bool adultScreen}) {
  final List<src.MangaAdapter> out = <src.MangaAdapter>[
    for (final AdultSite s in mangaSites)
      if (s.id != item.siteId && s.id != 'mangadex')
        _MangaUiAdapter(site: s, adultScreen: adultScreen),
  ];
  for (final src.MangaSourceDef def in reg.mangaRegistrySeed) {
    if (def.engine != src.MangaEngine.madara) continue;
    if (def.adultClass != src.MangaAdultClass.general &&
        !(adultScreen && mangaAdultAllowed())) {
      continue;
    }
    final src.MangaAdapter? a = src.mangaAdapterFor(
        def, _mangaRegistryFetch,
        adultAllowed: mangaAdultAllowed);
    if (a != null) out.add(a);
  }
  return out;
}

int _mangaSessionSeq = 0;
pf.MangaReaderSession mangaNewSession(String where) =>
    pf.MangaReaderSession(
        '$where-${DateTime.now().millisecondsSinceEpoch}-'
        '${_mangaSessionSeq++}');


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

/// Raw library rows. Callers that DISPLAY rows must seat them
/// through [mangaItemMaySeat] (screen/detail do): an entry's
/// adult flag is re-derived from rating/host/markers on every
/// read and can only be upgraded, never downgraded by a stored
/// `adult:false` — a mis-flagged or hand-edited pref row cannot
/// ungate itself.
Future<List<MangaLibraryEntry>> mangaLibrary() async {
  try {
    final dynamic raw = jsonDecode(await getPref('mangaLibrary') ?? '[]');
    if (raw is! List) return <MangaLibraryEntry>[];
    final List<MangaLibraryEntry> out = <MangaLibraryEntry>[];
    for (final dynamic e in raw) {
      if (e is! Map || '${e['id'] ?? ''}'.isEmpty) continue;
      final MangaItem item = MangaItem(
        id: '${e['id']}',
        title: '${e['title'] ?? ''}',
        cover: '${e['cover'] ?? ''}',
        description: '',
        source: '${e['source'] ?? 'MangaDex'}',
        url: '${e['url'] ?? ''}',
        siteId: '${e['siteId'] ?? 'mangadex'}',
        adult: e['adult'] == true,
        rating: '${e['rating'] ?? ''}',
        format: '${e['format'] ?? ''}',
        origin: '${e['origin'] ?? ''}',
        author: '${e['author'] ?? ''}',
        tags: e['tags'] is List
            ? <String>[for (final dynamic t in e['tags'] as List) '$t']
            : const <String>[],
      );
      out.add(MangaLibraryEntry(
        item,
        MangaChapter('${e['chapterId'] ?? ''}', '${e['chapterLabel'] ?? ''}',
            url: '${e['chapterUrl'] ?? ''}'),
        e['page'] is num ? (e['page'] as num).toInt() : 0,
        e['adult'] == true || mangaItemExplicitAdult(item),
        e['at'] is num ? (e['at'] as num).toInt() : 0,
      ));
    }
    return out;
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
        // Stored flag is evidence-derived, never caller-trusted:
        // a reader opened with adult:false on an adult title
        // still saves a gated entry.
        'adult': adult || mangaItemExplicitAdult(item),
        'rating': item.rating,
        'format': item.format,
        'origin': item.origin,
        'tags': item.tags,
        'author': item.author,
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
            'rating': e.item.rating,
            'format': e.item.format,
            'origin': e.item.origin,
            'tags': e.item.tags,
            'author': e.item.author,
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
    this.adult = false,
    this.rating = '',
    this.format = '',
    this.origin = '',
    this.tags = const <String>[],
    this.author = '',
    this.score = 0,
    this.lastChapter = '',
    this.status = '',
  });
  final String id;
  final String title;
  final String cover;
  final String description;
  final String source;
  final String url; // detail page fetched natively, never browsed
  final String siteId;

  /// Explicit-adult flag from the adapter (adult source/marker).
  /// Gate decisions never trust this alone — see
  /// [mangaItemExplicitAdult] / [mangaItemNeedsGate].
  final bool adult;

  /// MangaDex contentRating (safe/suggestive/erotica/
  /// pornographic), '' when the source states none.
  final String rating;

  /// Mode evidence (manga_modes.dart): format/type, origin
  /// language of the WORK, genre/format tags. Empty = unknown,
  /// and unknown shows in All mode only, never guessed.
  final String format;
  final String origin;
  final List<String> tags;

  /// Editorial layout data (2026-12-28), REAL only: author from
  /// the source relationship/meta, score = MangaDex statistics
  /// average (0 = unknown, UI omits the star row, never invents),
  /// lastChapter/status as the source states them ('' = unknown).
  final String author;
  final double score;
  final String lastChapter;
  final String status;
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
    {bool adult = false, int offset = 0, String tagId = ''}) async {
  // Adult screen + gate closed = nothing, never a silent downgrade
  // to safe/suggestive rows seated under an adult query. Normal
  // tab: safe always; suggestive (probable adult) only while the
  // gate is open; erotica/pornographic never (adult screen only).
  if (adult && !mangaAdultAllowed()) return <MangaItem>[];
  final String ratings = adult
      ? 'contentRating[]=erotica&contentRating[]=pornographic'
      : mangaAdultAllowed()
          ? 'contentRating[]=safe&contentRating[]=suggestive'
          : 'contentRating[]=safe';
  final String url = 'https://api.mangadex.org/manga?limit=24'
      '&offset=${offset < 0 ? 0 : offset}'
      '&includes[]=cover_art&includes[]=author&$ratings'
      '${tagId.isNotEmpty ? '&includedTags[]=${Uri.encodeComponent(tagId)}&order[followedCount]=desc' : query.trim().isEmpty ? '&order[followedCount]=desc' : '&title=${Uri.encodeComponent(query.trim())}'}';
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
      String author = '';
      for (final dynamic rel
          in (m['relationships'] is List ? m['relationships'] as List : <dynamic>[])) {
        if (rel is Map && rel['type'] == 'author') {
          final String n =
              '${(rel['attributes'] is Map ? (rel['attributes'] as Map)['name'] : null) ?? ''}';
          if (n.isNotEmpty && author.isEmpty) author = n;
        }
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
      // Rating/origin/tags ride on the item: rating drives the
      // gate, originalLanguage + tags drive Colorful/Sketch
      // (MangaDex tags include format tags like Long Strip /
      // Full Color). The response is seat-checked against its
      // OWN rating — the request filter alone was trusted before,
      // so a mis-rated/mis-filtered row seated ungated.
      final String rating = '${attrs['contentRating'] ?? ''}';
      final List<String> tags = <String>[
        for (final dynamic tag
            in (attrs['tags'] is List ? attrs['tags'] as List : <dynamic>[]))
          if (tag is Map &&
              tag['attributes'] is Map &&
              (tag['attributes'] as Map)['name'] is Map &&
              '${((tag['attributes'] as Map)['name'] as Map)['en'] ?? ''}'
                  .isNotEmpty)
            '${((tag['attributes'] as Map)['name'] as Map)['en']}',
      ];
      final MangaItem item = MangaItem(
        id: '${m['id']}',
        title: '${titleMap['en'] ?? (altEn.isNotEmpty ? altEn : (titleMap.isEmpty ? 'Untitled' : titleMap.values.first))}',
        cover: cover,
        description: '${descMap['en'] ?? ''}',
        url: '', // API-only; no website page exists to open
        adult: mangaRatingIsAdult(rating),
        rating: rating,
        origin: '${attrs['originalLanguage'] ?? ''}',
        tags: mangaCanonicalTags(tags,
            origin: '${attrs['originalLanguage'] ?? ''}'),
        author: author,
        lastChapter: '${attrs['lastChapter'] ?? ''}',
        status: '${attrs['status'] ?? ''}',
      );
      if (!mangaItemMaySeat(item, adultScreen: adult)) continue;
      out.add(item);
    }
    // Gate closed mid-search: gated rows never seat late.
    if (adult && !mangaAdultAllowed()) return <MangaItem>[];
    return await _mangaDexScores(out);
  } catch (e) {
    debugPrint('MangaDex search failed: $e');
    mangaLastNote = _blockedNote;
    return <MangaItem>[];
  }
}

/// Real MangaDex average scores (statistics endpoint), best
/// effort: failure leaves score 0 and the UI omits stars.
/// MangaItem is immutable, so scored copies replace the rows.
Future<List<MangaItem>> _mangaDexScores(List<MangaItem> items) async {
  if (items.isEmpty) return items;
  try {
    final String ids = items
        .map((MangaItem i) => 'manga[]=${Uri.encodeComponent(i.id)}')
        .join('&');
    final AdultFetchResult r = await adultGet(
        'https://api.mangadex.org/statistics/manga?$ids',
        timeoutSec: 10,
        headers: _mangaDexHeaders);
    if (!r.ok || !r.body.trimLeft().startsWith('{')) return items;
    final dynamic j = jsonDecode(r.body);
    final dynamic stats = j is Map ? j['statistics'] : null;
    if (stats is! Map) return items;
    return <MangaItem>[
      for (final MangaItem i in items)
        if (stats[i.id] is Map &&
            (stats[i.id] as Map)['rating'] is Map &&
            ((stats[i.id] as Map)['rating'] as Map)['average'] is num)
          MangaItem(
            id: i.id,
            title: i.title,
            cover: i.cover,
            description: i.description,
            source: i.source,
            url: i.url,
            siteId: i.siteId,
            adult: i.adult,
            rating: i.rating,
            format: i.format,
            origin: i.origin,
            tags: i.tags,
            author: i.author,
            score: (((stats[i.id] as Map)['rating'] as Map)['average']
                    as num)
                .toDouble(),
            lastChapter: i.lastChapter,
            status: i.status,
          )
        else
          i,
    ];
  } catch (_) {
    return items;
  }
}

/// Rated copy of a MangaDex row whose rating is unstated (legacy
/// library rows saved before ratings were stored). Null when the
/// API does not answer — caller stays fail-closed while gated,
/// instead of hiding a safe title forever or showing a probable
/// one ungated. Also refreshes origin/tags for mode evidence.
Future<MangaItem?> mangaDexTitleMeta(MangaItem item) async {
  try {
    final AdultFetchResult r = await adultGet(
        'https://api.mangadex.org/manga/${Uri.encodeComponent(item.id)}',
        timeoutSec: 15,
        headers: _mangaDexHeaders);
    if (!r.ok || _isChallenge(r.body)) return null;
    final dynamic j = jsonDecode(r.body);
    final dynamic data = j is Map ? j['data'] : null;
    final dynamic attrs = data is Map ? data['attributes'] : null;
    if (attrs is! Map) return null;
    final String rating = '${attrs['contentRating'] ?? ''}';
    if (rating.isEmpty) return null;
    return MangaItem(
      id: item.id,
      title: item.title,
      cover: item.cover,
      description: item.description,
      source: item.source,
      url: item.url,
      siteId: item.siteId,
      adult: item.adult || mangaRatingIsAdult(rating),
      rating: rating,
      format: item.format,
      origin: '${attrs['originalLanguage'] ?? item.origin}',
      tags: <String>[
        for (final dynamic tag
            in (attrs['tags'] is List ? attrs['tags'] as List : <dynamic>[]))
          if (tag is Map &&
              tag['attributes'] is Map &&
              (tag['attributes'] as Map)['name'] is Map &&
              '${((tag['attributes'] as Map)['name'] as Map)['en'] ?? ''}'
                  .isNotEmpty)
            '${((tag['attributes'] as Map)['name'] as Map)['en']}',
      ],
    );
  } catch (_) {
    return null;
  }
}

Future<List<MangaChapter>> mangaDexChapters(String mangaId,
    {bool adult = false, MangaItem? item}) async {
  // Adult screen / gated title + gate closed = nothing (no safe-
  // chapter downgrade of an adult title). Suggestive chapters
  // only while the gate is open; erotica/pornographic only on
  // the adult screen with the gate open.
  if ((adult || (item != null && mangaItemNeedsGate(item))) &&
      !mangaAdultAllowed()) {
    return <MangaChapter>[];
  }
  if (!adult && item != null && mangaItemExplicitAdult(item)) {
    return <MangaChapter>[];
  }
  final String ratings = adult
      ? 'contentRating[]=safe&contentRating[]=suggestive'
          '&contentRating[]=erotica&contentRating[]=pornographic'
      : mangaAdultAllowed()
          ? 'contentRating[]=safe&contentRating[]=suggestive'
          : 'contentRating[]=safe';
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
        // If the feed states a chapter rating, honour it even
        // when the request filter should already have excluded
        // it; absent rating = title-level gate above governs.
        final String chRating = '${a['contentRating'] ?? ''}';
        if (mangaRatingNeedsGate(chRating) && !mangaAdultAllowed()) {
          continue;
        }
        if (!adult && mangaRatingIsAdult(chRating)) continue;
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
/// Rating of a chapter's manga, for the continue/deep-link path
/// that reaches the reader without a rated title row. '' when
/// the API does not state it (caller fail-closes while gated).
Future<String> _mangaDexChapterRating(String chapterId) async {
  try {
    final AdultFetchResult r = await adultGet(
        'https://api.mangadex.org/chapter/'
        '${Uri.encodeComponent(chapterId)}?includes[]=manga',
        timeoutSec: 15,
        headers: _mangaDexHeaders);
    if (!r.ok) return '';
    final dynamic j = jsonDecode(r.body);
    final dynamic data = j is Map ? j['data'] : null;
    final dynamic rels = data is Map ? data['relationships'] : null;
    if (rels is List) {
      for (final dynamic rel in rels) {
        if (rel is Map && rel['type'] == 'manga' && rel['attributes'] is Map) {
          return '${(rel['attributes'] as Map)['contentRating'] ?? ''}';
        }
      }
    }
  } catch (_) {}
  return '';
}

Future<List<String>> mangaDexPages(String chapterId,
    {bool adult = false, MangaItem? item}) async {
  // Continue/deep-link straight to the reader used to bypass
  // every rating filter (at-home has no rating check). Gated
  // title/adult screen + gate closed = no pages; unknown rating
  // + gate closed = verify from the API first, fail-closed.
  if ((adult || (item != null && mangaItemNeedsGate(item))) &&
      !mangaAdultAllowed()) {
    // Legacy MangaDex rows (rating unstated) get one chance to
    // prove safe; a stated gated rating never does.
    final bool legacyUnknown = item != null &&
        item.siteId == 'mangadex' &&
        item.rating.isEmpty &&
        !mangaItemExplicitAdult(item);
    if (!legacyUnknown) return <String>[];
    final String rating = await _mangaDexChapterRating(chapterId);
    if (rating != 'safe') return <String>[];
  }
  if (!adult && item != null && mangaItemExplicitAdult(item)) {
    return <String>[];
  }
  if (item == null && !mangaAdultAllowed()) {
    // Bare chapter id, no title row to classify: prove safe.
    final String rating = await _mangaDexChapterRating(chapterId);
    if (rating != 'safe') return <String>[];
  }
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
      // General sites host adult titles: marker rows are flagged
      // here so seat checks can keep them out of the normal tab.
      adult: mangaHasAdultMarker(t, u) ||
          mangaHostAdultClass(u, site.id) == src.MangaAdultClass.adult,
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
  MangaDetailData(this.chapters, this.description, this.cover,
      {this.tags = const <String>[], this.author = ''});
  final List<MangaChapter> chapters;
  final String description;
  final String cover;
  final List<String> tags;
  final String author;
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
    {int page = 1, bool adult = false}) async {
  mangaLastNote = '';
  // An adult/probable host is never even touched with the gate
  // closed, whoever asked; explicit-adult rows from a general
  // host seat only on the adult screen (seat filter below).
  if (mangaHostAdultClass(site.base, site.id) !=
          src.MangaAdultClass.general &&
      !mangaAdultAllowed()) {
    return <MangaItem>[];
  }
  if (adult && !mangaAdultAllowed()) return <MangaItem>[];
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
  // Seat filter (also catches gate closing mid-fetch): gated
  // rows out while closed, explicit adult out of the normal tab.
  items = items
      .where((MangaItem i) => mangaItemMaySeat(i, adultScreen: adult))
      .toList();
  if (items.isEmpty) {
    mangaLastNote = 'Nothing found on ${site.name}. '
        'Try another title or another source.';
  }
  return items;
}

Future<MangaDetailData> mangaSiteDetail(MangaItem item,
    {bool adult = false}) async {
  mangaLastNote = '';
  // Deep-link/continue with an arbitrary URL: classify the item
  // itself, not the caller's bool, before touching the host.
  if (!mangaItemMaySeat(item, adultScreen: adult)) {
    return MangaDetailData(<MangaChapter>[], '', '');
  }
  final AdultSite? site = mangaSiteById(item.siteId);
  final AdultFetchResult r =
      await adultGet(item.url, timeoutSec: 20, referer: site?.base ?? '');
  if (!r.ok || _isChallenge(r.body)) {
    mangaLastNote = _blockedNote;
    return MangaDetailData(<MangaChapter>[], '', '');
  }
  if (!mangaItemMaySeat(item, adultScreen: adult)) {
    return MangaDetailData(<MangaChapter>[], '', '');
  }
  final List<MangaChapter> chapters = mangaParseChapters(r.body, item, r.url);
  if (chapters.isEmpty) {
    mangaLastNote = 'No chapter list found on ${item.source}.';
  }
  // Genre/category links every Madara/Themesia detail page
  // carries (manga-genre/<slug>, /genre/<slug>): canonicalised
  // so HTML titles join the same category rows as MangaDex.
  final Set<String> genreRaw = <String>{};
  for (final Match m in RegExp(
          r'href="[^"]*/(?:manga-genre|genre|genres)/([a-z0-9\-]+)/?"',
          caseSensitive: false)
      .allMatches(r.body)) {
    genreRaw.add(m.group(1)!.replaceAll('-', ' '));
  }
  final Match? authorM = RegExp(
          r'(?:author|artist)[^<]{0,40}<a[^>]*>([^<]{2,60})</a>',
          caseSensitive: false)
      .firstMatch(r.body);
  return MangaDetailData(
    chapters,
    _stripHtml(_metaContent(r.body, 'og:description')),
    _absUrl(r.url, _metaContent(r.body, 'og:image')),
    tags: mangaCanonicalTags(genreRaw.toList()),
    author: _stripHtml(authorM?.group(1) ?? ''),
  );
}

Future<List<String>> mangaSitePages(MangaChapter chapter, MangaItem item,
    {bool adult = false}) async {
  mangaLastNote = '';
  if (!mangaItemMaySeat(item, adultScreen: adult) ||
      (mangaHostAdultClass(chapter.url, item.siteId) !=
              src.MangaAdultClass.general &&
          !mangaAdultAllowed())) {
    return <String>[];
  }
  final AdultFetchResult r =
      await adultGet(chapter.url, timeoutSec: 20, referer: item.url);
  if (!r.ok || _isChallenge(r.body)) {
    mangaLastNote = _blockedNote;
    return <String>[];
  }
  if (!mangaItemMaySeat(item, adultScreen: adult)) return <String>[];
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



// ---- Dark Editorial Manga UI (Ruposh layout images 2026-12-28) ----
// Comic-magazine editorial: near-black paper, white condensed
// headlines, red accent tags/buttons, cover cards with chapter +
// real score (omitted when unknown). Every row is derived from
// real loaded titles/tags/authors — no fake rows, no fake counts.
const Color _edBg = Color(0xFF0A0A0B);
const Color _edCard = Color(0xFF161618);
const Color _edRed = Color(0xFFE5484D);
const Color _edMuted = Color(0xFF9A9AA3);

TextStyle _edHead(double size) => TextStyle(
    color: Colors.white,
    fontSize: size,
    fontWeight: FontWeight.w900,
    letterSpacing: 0.4,
    height: 1.05);

Widget _edCover(MangaItem m, {double? width, double? height}) {
  if (m.cover.isEmpty) {
    return Container(
        width: width,
        height: height,
        color: _edCard,
        child: const Center(
            child: Icon(Icons.menu_book, color: _edMuted)));
  }
  return CachedImage(m.cover,
      headers: mangaImageHeaders(m),
      width: width,
      height: height,
      fit: BoxFit.cover,
      cacheWidth: 480,
      errorBuilder: (BuildContext c, Object e, StackTrace? st) =>
          Container(
              width: width,
              height: height,
              color: _edCard,
              child: const Center(
                  child: Icon(Icons.broken_image, color: _edMuted))));
}

String _edChapterLine(MangaItem m) {
  if (m.lastChapter.isNotEmpty) return 'CH. ${m.lastChapter}';
  return m.source.toUpperCase();
}

Widget _edScore(MangaItem m) {
  if (m.score <= 0) return const SizedBox.shrink();
  return Row(mainAxisSize: MainAxisSize.min, children: <Widget>[
    const Icon(Icons.star, size: 13, color: Color(0xFFF5C518)),
    const SizedBox(width: 2),
    Text((m.score / 2).toStringAsFixed(1),
        style: const TextStyle(
            color: Color(0xFFF5C518),
            fontSize: 12,
            fontWeight: FontWeight.w800)),
  ]);
}

Widget _edTag(String text, {bool red = false}) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: red ? _edRed : Colors.white.withOpacity(0.14),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(text.toUpperCase(),
          style: TextStyle(
              color: Colors.white,
              fontSize: 9,
              fontWeight: FontWeight.w900,
              letterSpacing: 0.6)),
    );


// ---- MANGAi chat (Ruposh 2026-12-28) ---------------------------
// Dark Editorial companion + vision layout (Ruposh layout images
// 2026-12-28): avatar/online header, vision banner, gallery/camera
// image upload, Gemini vision analysis card (art/SFX/scene),
// suggestion cards with VIEW MANGA, chips, mic + send input.
// Name is MANGAi everywhere (never "Manga Vision AI"). Gemini via
// the Worker (mangaAiReply / mangaVisionReply, no key in app);
// page translate stays Groq. Suggestion cards are verified rows
// only: pool = loaded mixed feed + live MangaDex search, seat-
// checked (adult rows only while Hentai/18+ filter ON + gate
// open), card seats only when reply names that exact title (or
// clear suggest ask + no match = top verified). No fake titles.

class _MangaAiMsg {
  _MangaAiMsg(this.role, this.text,
      {this.cards = const <MangaItem>[],
      this.chars = const <AnimeCharacter>[],
      this.image,
      this.imageName = '',
      this.analysis = false,
      this.time = ''});
  final String role; // 'u' | 'm'
  final String text;
  final List<MangaItem> cards;
  final List<AnimeCharacter> chars;
  final Uint8List? image; // user upload preview (not persisted)
  final String imageName;
  final bool analysis;
  final String time;
}

String _mangAiNow() {
  final DateTime n = DateTime.now();
  final int h = n.hour % 12 == 0 ? 12 : n.hour % 12;
  final String m = n.minute.toString().padLeft(2, '0');
  return '$h:$m ${n.hour >= 12 ? 'PM' : 'AM'}';
}

bool _mangaAiWantsCharacter(String q) {
  final String s = q.toLowerCase();
  return s.contains('character') ||
      s.contains('cast') ||
      s.contains('voice actor') ||
      s.contains('seiyuu') ||
      s.contains('কে এই') ||
      s.contains('ke ei') ||
      s.contains('সম্পর্কে বলো') ||
      s.contains('shomporke') ||
      s.contains('profile');
}

bool _mangaAiWantsSuggest(String q) {
  final String s = q.toLowerCase();
  return s.contains('suggest') ||
      s.contains('recommend') ||
      s.contains('সাজেশন') ||
      s.contains('সাজেস্ট') ||
      s.contains('পড়ব') ||
      s.contains('porbo') ||
      s.contains('মতো') ||
      s.contains('moto') ||
      s.contains('ভালো manga') ||
      s.contains('valo manga') ||
      s.contains('কী পড়া') ||
      s.contains('ki pora');
}

/// Latin search terms from the ask (title/genre words); Bangla
/// filler drops out, so a pure-Bangla ask searches the pool only.
String _mangaAiSearchTerms(String q) {
  const Set<String> stop = <String>{
    'suggest', 'recommend', 'manga', 'manhwa', 'manhua', 'anime',
    'valo', 'bhalo', 'moto', 'porbo', 'porar', 'kisu', 'kichu',
    'dao', 'daw', 'please', 'like', 'similar', 'best', 'good',
    'the', 'and', 'for', 'with', 'ekta', 'akta',
  };
  final List<String> words = q
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9 ]'), ' ')
      .split(RegExp(r'\s+'))
      .where((String w) => w.length > 2 && !stop.contains(w))
      .toList();
  return words.take(4).join(' ');
}

String _mangaAiNorm(String s) =>
    s.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');

class MangaAiChatScreen extends StatefulWidget {
  const MangaAiChatScreen(
      {super.key,
      required this.pool,
      required this.adultOnly,
      required this.onOpen});
  final List<MangaItem> pool;
  final bool adultOnly;
  final void Function(MangaItem) onOpen;
  @override
  State<MangaAiChatScreen> createState() => _MangaAiChatState();
}

class _MangaAiChatState extends State<MangaAiChatScreen> {
  final TextEditingController _box = TextEditingController();
  final ScrollController _scroll = ScrollController();
  final List<_MangaAiMsg> _msgs = <_MangaAiMsg>[];
  bool _busy = false;
  Uint8List? _pendingImage;
  String _pendingName = '';
  Uint8List? _lastImage;
  String _lastImageName = '';
  bool get _adult => widget.adultOnly && mangaAdultAllowed();
  String get _prefKey =>
      _adult ? 'mangaAiHistoryAdult' : 'mangaAiHistory';

  @override
  void initState() {
    super.initState();
    AdultGate.enabled.addListener(_gateChanged);
    _restore();
  }

  @override
  void dispose() {
    AdultGate.enabled.removeListener(_gateChanged);
    _box.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _gateChanged() {
    if (_adult == false && widget.adultOnly && mounted) {
      Navigator.of(context).maybePop();
    }
  }

  void _greet() {
    final String name = profileName.value.trim();
    _msgs.add(_MangaAiMsg(
        'm',
        name.isEmpty || name == 'Guest'
            ? 'হাই! আমি MANGAi — Manga সাজেশন চাও, anime নিয়ে '
                'আড্ডা দেবে, নাকি একটা manga page/cover পাঠাবে '
                'analysis-এর জন্য?'
            : 'হাই $name! আমি MANGAi — Manga সাজেশন চাও, anime '
                'নিয়ে আড্ডা দেবে, নাকি একটা manga page/cover '
                'পাঠাবে analysis-এর জন্য?',
        time: _mangAiNow()));
  }

  Future<void> _restore() async {
    try {
      final String? raw = await getPref(_prefKey);
      if (raw != null && raw.isNotEmpty) {
        final dynamic j = jsonDecode(raw);
        if (j is List) {
          for (final dynamic e in j) {
            if (e is Map && e['t'] is String) {
              _msgs.add(_MangaAiMsg(
                  e['r'] == 'u' ? 'u' : 'm', e['t'] as String,
                  analysis: e['a'] == 1,
                  time: e['tm'] is String ? e['tm'] as String : ''));
            }
          }
        }
      }
    } catch (_) {}
    if (_msgs.isEmpty) _greet();
    if (mounted) setState(() {});
    _toEnd();
  }

  void _save() {
    final List<Map<String, dynamic>> keep =
        <Map<String, dynamic>>[
      for (final _MangaAiMsg m in _msgs.skip(
          _msgs.length > 40 ? _msgs.length - 40 : 0))
        <String, dynamic>{
          'r': m.role,
          't': m.text,
          if (m.analysis) 'a': 1,
          if (m.time.isNotEmpty) 'tm': m.time,
        },
    ];
    setPref(_prefKey, jsonEncode(keep));
  }

  void _toEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  List<MangaItem> _seatPool(List<MangaItem> rows) {
    final Set<String> seen = <String>{};
    final List<MangaItem> out = <MangaItem>[];
    for (final MangaItem i in rows) {
      if (!mangaItemMaySeat(i, adultScreen: _adult)) continue;
      if (_adult && !mangaItemExplicitAdult(i)) continue;
      if (!_adult && mangaItemExplicitAdult(i)) continue;
      final String key = _mangaAiNorm(i.title);
      if (key.isEmpty || !seen.add(key)) continue;
      out.add(i);
    }
    return out;
  }

  List<Map<String, String>> get _history =>
      <Map<String, String>>[
        for (final _MangaAiMsg m in _msgs)
          if (m.text.isNotEmpty)
            <String, String>{'r': m.role, 't': m.text},
      ];

  void _note(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(text),
        backgroundColor: _edCard,
        duration: const Duration(seconds: 3)));
  }

  Future<void> _pick(bool camera) async {
    if (_busy) return;
    if (widget.adultOnly && !mangaAdultAllowed()) return;
    final ({Uint8List bytes, String name})? picked =
        await pickImageBytes(camera: camera);
    if (!mounted) return;
    if (picked == null) {
      _note(camera
          ? 'Camera খোলা যায়নি, gallery থেকে দাও।'
          : 'ছবি পাওয়া যায়নি, আবার চেষ্টা করো।');
      return;
    }
    setState(() {
      _pendingImage = picked.bytes;
      _pendingName = picked.name;
    });
  }

  Future<void> _mic() async {
    if (_busy) return;
    final String? said = await speechText();
    if (!mounted) return;
    if (said == null || said.trim().isEmpty) {
      _note('Voice শোনা যায়নি, লিখে দাও।');
      return;
    }
    _box.text = said.trim();
    _box.selection =
        TextSelection.collapsed(offset: _box.text.length);
  }

  /// Send button: pending image wins (vision), else plain chat.
  Future<void> _submit() async {
    final String q = _box.text.trim();
    if (_pendingImage != null) {
      final Uint8List img = _pendingImage!;
      final String name = _pendingName;
      setState(() {
        _pendingImage = null;
        _pendingName = '';
      });
      _box.clear();
      await _sendImage(img, name, q);
      return;
    }
    await _send(q.isEmpty ? null : q);
  }

  Future<void> _sendImage(
      Uint8List img, String name, String q) async {
    if (_busy) return;
    if (widget.adultOnly && !mangaAdultAllowed()) return;
    final String ask = q.isEmpty
        ? 'এই manga page/cover-টা analysis করো।'
        : q;
    _lastImage = img;
    _lastImageName = name;
    setState(() {
      _msgs.add(_MangaAiMsg('u', ask,
          image: img, imageName: name, time: _mangAiNow()));
      _busy = true;
    });
    _toEnd();
    String reply = '';
    try {
      reply = await mangaVisionReply(img, ask, _history,
          userName: profileName.value, adult: _adult);
    } catch (_) {}
    if (!mounted) return;
    if (widget.adultOnly && !mangaAdultAllowed()) return;
    if (reply.isEmpty) {
      reply = 'ছবিটা analysis করা গেল না এখন। Vision server '
          'ready হলে আবার পাঠাও তো।';
    }
    setState(() {
      _msgs.add(_MangaAiMsg('m', reply,
          analysis: true, time: _mangAiNow()));
      _busy = false;
    });
    _save();
    _toEnd();
  }

  /// Analysis follow-up chips reuse the last uploaded image.
  Future<void> _visionChip(String ask) async {
    if (_busy) return;
    if (_lastImage == null) {
      _note('আগে একটা manga page/cover upload করো।');
      await _pick(false);
      return;
    }
    await _sendImage(_lastImage!, _lastImageName, ask);
  }

  Future<void> _send([String? preset]) async {
    final String q = (preset ?? _box.text).trim();
    if (q.isEmpty || _busy) return;
    if (widget.adultOnly && !mangaAdultAllowed()) return;
    _box.clear();
    setState(() {
      _msgs.add(_MangaAiMsg('u', q, time: _mangAiNow()));
      _busy = true;
    });
    _toEnd();
    List<MangaItem> pool = _seatPool(widget.pool);
    final String terms = _mangaAiSearchTerms(q);
    if (terms.isNotEmpty) {
      try {
        final List<MangaItem> live =
            await mangaDexSearch(terms, adult: _adult);
        pool = _seatPool(<MangaItem>[...live, ...pool]);
      } catch (_) {}
    }
    final List<MangaItem> evidenceRows = pool.take(24).toList();
    List<AnimeCharacter> charRows = const <AnimeCharacter>[];
    if (_mangaAiWantsCharacter(q) && terms.isNotEmpty) {
      try {
        charRows = await AnimeCharacterService(allowAdult: _adult)
            .searchCharacters(terms, limit: 8);
      } catch (_) {}
      if (!mounted) return;
      if (widget.adultOnly && !mangaAdultAllowed()) return;
    }
    final String charEvidence = charRows
        .map((AnimeCharacter c) =>
            'CHARACTER: ${c.name}'
            '${c.appearances.isEmpty ? '' : ' | ${c.appearances.first.title}'}'
            '${c.favourites == null ? '' : ' | favourites ${c.favourites}'}')
        .join('\n');
    final String evidence = evidenceRows
        .map((MangaItem i) =>
            '${i.title} | ${i.source}'
            '${i.tags.isEmpty ? '' : ' | ${i.tags.take(4).join(', ')}'}'
            '${i.score > 0 ? ' | score ${(i.score / 2).toStringAsFixed(1)}' : ''}'
            '${i.author.isEmpty ? '' : ' | ${i.author}'}')
        .join('\n') +
        (charEvidence.isEmpty ? '' : '\n$charEvidence');
    String reply = '';
    try {
      reply = await mangaAiReply(q, _history,
          evidence: evidence,
          userName: profileName.value,
          adult: _adult);
    } catch (_) {}
    if (!mounted) return;
    if (widget.adultOnly && !mangaAdultAllowed()) return;
    if (reply.isEmpty) {
      reply = 'এখন উত্তর আসছে না, একটু পরে আবার বলো তো।';
    }
    final String normReply = _mangaAiNorm(reply);
    List<MangaItem> cards = evidenceRows
        .where((MangaItem i) =>
            _mangaAiNorm(i.title).length > 3 &&
            normReply.contains(_mangaAiNorm(i.title)))
        .take(6)
        .toList();
    if (cards.isEmpty && _mangaAiWantsSuggest(q)) {
      cards = evidenceRows.take(6).toList();
    }
    List<AnimeCharacter> charCards = charRows
        .where((AnimeCharacter c) =>
            _mangaAiNorm(c.name).length > 3 &&
            normReply.contains(_mangaAiNorm(c.name)))
        .take(6)
        .toList();
    if (charCards.isEmpty && charRows.isNotEmpty) {
      charCards = charRows.take(3).toList();
    }
    setState(() {
      _msgs.add(_MangaAiMsg('m', reply,
          cards: cards, chars: charCards, time: _mangAiNow()));
      _busy = false;
    });
    _save();
    _toEnd();
  }

  Widget _avatar({double size = 40}) {
    return Stack(children: <Widget>[
      Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: const LinearGradient(
              colors: <Color>[_edRed, Color(0xFF2EC4B6)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight),
          border: Border.all(color: Colors.white24),
        ),
        child: Icon(Icons.auto_awesome,
            color: Colors.white, size: size * 0.52),
      ),
      Positioned(
        right: 0,
        bottom: 0,
        child: Container(
          width: size * 0.28,
          height: size * 0.28,
          decoration: BoxDecoration(
            color: const Color(0xFF2ECC71),
            shape: BoxShape.circle,
            border: Border.all(color: _edBg, width: 2),
          ),
        ),
      ),
    ]);
  }

  Widget _viewCharRow(AnimeCharacter c) {
    return GestureDetector(
      onTap: () => openCharacterProfile(context, c, adultOnly: _adult),
      child: Container(
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.fromLTRB(8, 7, 10, 7),
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(0.05),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: Colors.white12),
        ),
        child: Row(children: <Widget>[
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: c.image == null || c.image!.isEmpty
                ? Container(
                    width: 34,
                    height: 46,
                    color: _edCard,
                    child: const Icon(Icons.person, color: _edMuted))
                : Image.network(c.image!,
                    width: 34,
                    height: 46,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) =>
                        Container(width: 34, height: 46, color: _edCard)),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(c.name.toUpperCase(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w800,
                          fontSize: 13,
                          letterSpacing: 0.4)),
                  const SizedBox(height: 2),
                  Text(
                      c.appearances.isEmpty
                          ? 'Character profile'
                          : c.appearances.first.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style:
                          const TextStyle(color: _edMuted, fontSize: 11)),
                ]),
          ),
          const SizedBox(width: 8),
          Container(
            padding:
                const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: Colors.white30),
            ),
            child: const Text('PROFILE',
                style: TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.6)),
          ),
        ]),
      ),
    );
  }

  Widget _viewMangaRow(MangaItem m) {
    return GestureDetector(
      onTap: () => widget.onOpen(m),
      child: Container(
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.fromLTRB(8, 7, 10, 7),
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(0.05),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: Colors.white12),
        ),
        child: Row(children: <Widget>[
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: _edCover(m, width: 34, height: 46),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(m.title.toUpperCase(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w800,
                          fontSize: 13,
                          letterSpacing: 0.4)),
                  const SizedBox(height: 2),
                  Row(children: <Widget>[
                    _edScore(m),
                    if (m.score > 0) const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                          m.tags.isEmpty
                              ? m.source
                              : m.tags.take(2).join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: _edMuted, fontSize: 11)),
                    ),
                  ]),
                ]),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(
                horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: Colors.white30),
            ),
            child: const Text('VIEW MANGA',
                style: TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.6)),
          ),
        ]),
      ),
    );
  }

  Widget _analysisChips() {
    final List<(String, VoidCallback)> chips =
        <(String, VoidCallback)>[
      (
        'Art Breakdown',
        () => _visionChip(
            'Art style আর artist-এর technique আরো গভীরে ভাঙো।')
      ),
      (
        'Similar Works',
        () => _send('আগের ছবির মতো manga সাজেশন দাও')
      ),
      (
        'SFX মানে',
        () => _visionChip(
            'ছবির সব Japanese SFX আর background লেখার মানে বলো।')
      ),
    ];
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Wrap(spacing: 7, runSpacing: 7, children: <Widget>[
        for (final (String label, VoidCallback tap) in chips)
          ActionChip(
            label: Text(label),
            backgroundColor: Colors.white.withOpacity(0.06),
            labelStyle: const TextStyle(
                color: Colors.white, fontSize: 12),
            side: const BorderSide(color: Colors.white24),
            visualDensity: VisualDensity.compact,
            onPressed: _busy ? null : tap,
          ),
      ]),
    );
  }

  Widget _msgBubble(_MangaAiMsg m) {
    final bool mine = m.role == 'u';
    final double maxW = MediaQuery.sizeOf(context).width * 0.8;
    final Widget bubble = Container(
      constraints: BoxConstraints(maxWidth: maxW),
      padding: const EdgeInsets.symmetric(
          horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: mine
            ? const Color(0xFF4A1518)
            : _edCard,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
            color: mine
                ? _edRed.withOpacity(0.45)
                : Colors.white12),
      ),
      child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (m.analysis) ...<Widget>[
              Row(children: <Widget>[
                const Icon(Icons.search,
                    color: Color(0xFF2EC4B6), size: 15),
                const SizedBox(width: 6),
                Text('MANGAi ANALYSIS',
                    style: _edHead(13)),
              ]),
              const SizedBox(height: 8),
            ],
            if (m.image != null) ...<Widget>[
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: Image.memory(m.image!,
                    width: maxW - 28,
                    fit: BoxFit.cover),
              ),
              const SizedBox(height: 6),
              Row(children: <Widget>[
                const Icon(Icons.image_outlined,
                    color: _edMuted, size: 13),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                      m.imageName.isEmpty
                          ? 'Uploaded image'
                          : 'Uploaded: ${m.imageName}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: _edMuted, fontSize: 11)),
                ),
              ]),
              const SizedBox(height: 8),
            ],
            if (m.text.isNotEmpty)
              SelectableText(m.text,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 14.5,
                      height: 1.4)),
            for (final MangaItem c in m.cards) _viewMangaRow(c),
            for (final AnimeCharacter c in m.chars) _viewCharRow(c),
            if (m.analysis) _analysisChips(),
          ]),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
          crossAxisAlignment: mine
              ? CrossAxisAlignment.end
              : CrossAxisAlignment.start,
          children: <Widget>[
            if (mine)
              bubble
            else
              Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    _avatar(size: 30),
                    const SizedBox(width: 9),
                    Flexible(
                      child: m.analysis
                          ? Container(
                              decoration: const BoxDecoration(
                                border: Border(
                                    left: BorderSide(
                                        color: _edRed,
                                        width: 2.5)),
                              ),
                              padding:
                                  const EdgeInsets.only(left: 9),
                              child: bubble,
                            )
                          : bubble,
                    ),
                  ]),
            if (m.time.isNotEmpty)
              Padding(
                padding: EdgeInsets.only(
                    top: 4, left: mine ? 0 : 39, right: 2),
                child: Text(m.time,
                    style: const TextStyle(
                        color: _edMuted, fontSize: 10.5)),
              ),
          ]),
    );
  }

  Widget _banner() {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      padding: const EdgeInsets.fromLTRB(14, 11, 14, 11),
      decoration: BoxDecoration(
        color: _edCard,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.white12),
      ),
      child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Container(
              margin: const EdgeInsets.only(top: 4),
              width: 9,
              height: 9,
              decoration: const BoxDecoration(
                  color: _edRed, shape: BoxShape.circle),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    RichText(
                      text: TextSpan(
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            height: 1.35,
                            fontWeight: FontWeight.w700),
                        children: <TextSpan>[
                          const TextSpan(
                              text: 'VISION ACTIVE',
                              style: TextStyle(color: _edRed)),
                          TextSpan(
                              text: _adult
                                  ? ' — ADULT MANGA PAGE, COVER '
                                      'বা SKETCH পাঠাও, MANGAi '
                                      'ANALYSIS করবে'
                                  : ' — MANGA PAGE, COVER বা '
                                      'SKETCH পাঠাও, MANGAi '
                                      'ANALYSIS করবে'),
                        ],
                      ),
                    ),
                    const SizedBox(height: 3),
                    const Text(
                        'Manga সাজেশন, story arc, anime আড্ডা — '
                        'সবই জিজ্ঞেস করো',
                        style: TextStyle(
                            color: _edMuted, fontSize: 12)),
                  ]),
            ),
            const Icon(Icons.visibility_outlined,
                color: _edMuted, size: 18),
          ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.adultOnly && !mangaAdultAllowed()) {
      return const Scaffold(
          backgroundColor: _edBg,
          body: Center(
              child: Text('18+ is OFF',
                  style: TextStyle(color: Colors.white))));
    }
    final List<(String, VoidCallback)> chips =
        <(String, VoidCallback)>[
      (
        'এই mangaka কে?',
        () => _visionChip(
            'এই ছবি দেখে mangaka/artist কে হতে পারে, '
            'কোন manga-র panel মনে হচ্ছে বলো।')
      ),
      (
        'Panel composition ভাঙো',
        () => _visionChip('Panel composition-টা ভেঙে বোঝাও।')
      ),
      (
        'Japanese SFX মানে কী?',
        () => _visionChip(
            'ছবির Japanese SFX গুলোর মানে আর উচ্চারণ বলো।')
      ),
      ('Manga সাজেশন দাও', () => _send('Manga সাজেশন দাও')),
      (
        'Solo Leveling-এর মতো manhwa',
        () => _send('Solo Leveling-এর মতো manhwa সাজেশন দাও')
      ),
      ('Anime আড্ডা', () => _send('Anime নিয়ে আড্ডা দাও')),
    ];
    return Scaffold(
      backgroundColor: _edBg,
      appBar: AppBar(
        backgroundColor: _edBg,
        foregroundColor: Colors.white,
        titleSpacing: 0,
        title: Row(children: <Widget>[
          _avatar(size: 40),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text('MANGAi // COMPANION',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _edHead(17)),
                  Text(
                      _adult
                          ? 'ONLINE • 18+ • VISION + সাজেশন'
                          : 'ONLINE • VISION + সাজেশন + আড্ডা',
                      style: const TextStyle(
                          color: _edMuted,
                          fontSize: 10,
                          letterSpacing: 1)),
                ]),
          ),
        ]),
        actions: <Widget>[
          IconButton(
            icon: const Icon(Icons.add_photo_alternate_outlined),
            tooltip: 'ছবি upload',
            onPressed: _busy ? null : () => _pick(false),
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: 'Chat মুছো',
            onPressed: () {
              setState(() {
                _msgs.clear();
                _pendingImage = null;
                _lastImage = null;
                _greet();
              });
              setPref(_prefKey, '');
            },
          ),
        ],
      ),
      body: SafeArea(
        child: Column(children: <Widget>[
          _banner(),
          Expanded(
            child: ListView.builder(
              controller: _scroll,
              padding:
                  const EdgeInsets.fromLTRB(16, 12, 16, 8),
              itemCount: _msgs.length + (_busy ? 1 : 0),
              itemBuilder: (BuildContext c, int i) {
                if (i >= _msgs.length) {
                  return Padding(
                    padding:
                        const EdgeInsets.only(bottom: 14),
                    child: Row(children: <Widget>[
                      _avatar(size: 30),
                      const SizedBox(width: 9),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 14, vertical: 11),
                        decoration: BoxDecoration(
                          color: _edCard,
                          borderRadius:
                              BorderRadius.circular(16),
                          border: Border.all(
                              color: Colors.white12),
                        ),
                        child: const Text('MANGAi ভাবছে…',
                            style:
                                TextStyle(color: _edMuted)),
                      ),
                    ]),
                  );
                }
                return _msgBubble(_msgs[i]);
              },
            ),
          ),
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding:
                  const EdgeInsets.symmetric(horizontal: 16),
              children: <Widget>[
                for (final (String label, VoidCallback tap)
                    in chips)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ActionChip(
                      label: Text(label),
                      backgroundColor: _edCard,
                      labelStyle: const TextStyle(
                          color: Colors.white, fontSize: 12.5),
                      side: const BorderSide(
                          color: Colors.white24),
                      onPressed: _busy ? null : tap,
                    ),
                  ),
              ],
            ),
          ),
          if (_pendingImage != null)
            Padding(
              padding:
                  const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Row(children: <Widget>[
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Image.memory(_pendingImage!,
                      width: 52, height: 52, fit: BoxFit.cover),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                      _pendingName.isEmpty
                          ? 'ছবি ready — প্রশ্ন লিখে send করো'
                          : _pendingName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: Colors.white, fontSize: 12.5)),
                ),
                IconButton(
                  icon: const Icon(Icons.close,
                      color: _edMuted, size: 19),
                  tooltip: 'ছবি বাদ',
                  onPressed: () => setState(() {
                    _pendingImage = null;
                    _pendingName = '';
                  }),
                ),
              ]),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 14),
            child: Row(children: <Widget>[
              IconButton(
                icon: const Icon(Icons.photo_camera_outlined,
                    color: Colors.white),
                tooltip: 'Camera',
                onPressed: _busy ? null : () => _pick(true),
              ),
              IconButton(
                icon: const Icon(Icons.image_outlined,
                    color: Colors.white),
                tooltip: 'Gallery থেকে ছবি',
                onPressed: _busy ? null : () => _pick(false),
              ),
              Expanded(
                child: TextField(
                  controller: _box,
                  style: const TextStyle(color: Colors.white),
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => _submit(),
                  decoration: InputDecoration(
                    hintText:
                        'Ask MANGAi… (Vision Connected)',
                    hintStyle:
                        const TextStyle(color: _edMuted),
                    filled: true,
                    fillColor: _edCard,
                    suffixIcon: IconButton(
                      icon: const Icon(Icons.mic_none,
                          color: _edMuted),
                      tooltip: 'Voice',
                      onPressed: _busy ? null : _mic,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(24),
                      borderSide: const BorderSide(
                          color: Colors.white24),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(24),
                      borderSide: const BorderSide(
                          color: Colors.white24),
                    ),
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 9),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: _edRed,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14)),
                  padding: const EdgeInsets.all(14),
                ),
                onPressed: _busy ? null : _submit,
                child: const Icon(Icons.send, size: 19),
              ),
            ]),
          ),
        ]),
      ),
    );
  }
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
  String _note = '';
  // Editorial layout state: mixed feed by default (all proven
  // websites interleaved), Hentai/18+ filter = adult-only feed,
  // genre + sort from the filter sheet, search collapsible.
  bool _adultOnly = false;
  AdultSite? _sourceFilter; // null = all websites mix
  String _genre = '';
  String _sort = 'Popular';
  bool _searchOpen = false;
  final FocusNode _searchFocus = FocusNode();

  void _openSearch() {
    setState(() => _searchOpen = true);
    // Focus after the grow starts so keyboard + bar move together.
    Future<void>.delayed(const Duration(milliseconds: 120), () {
      if (mounted && _searchOpen) _searchFocus.requestFocus();
    });
  }

  /// Reverse morph back to the icon. Empty box clears the query;
  /// a submitted query stays applied (red icon) until cleared.
  void _closeSearch({bool keepQuery = false}) {
    if (!_searchOpen) return;
    _searchFocus.unfocus();
    setState(() => _searchOpen = false);
    if (!keepQuery && _box.text.trim().isEmpty && _query.isNotEmpty) {
      _load('');
    }
  }
  bool get _adultScreen => widget.adult || _adultOnly;
  // 3 modes (Ruposh): All / Colorful / Sketch. Layout is NOT
  // final, so this binds the existing chip style only — the
  // filter itself is manga_modes.dart, unknown = All only.
  MangaMode _mode = mangaModeDefault;

  List<MangaItem> get _visibleItems {
    final List<MangaItem> out = _items
        .where((MangaItem i) =>
            mangaItemMaySeat(i, adultScreen: _adultScreen) &&
            (!_adultOnly || mangaItemExplicitAdult(i)) &&
            (_genre.isEmpty ||
                i.tags.any((String t) =>
                    t.toLowerCase() == _genre.toLowerCase())) &&
            mangaItemMatchesMode(i, _mode))
        .toList();
    if (_sort == 'A-Z') {
      out.sort((MangaItem a, MangaItem b) =>
          a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    } else if (_sort == 'Rating') {
      out.sort((MangaItem a, MangaItem b) => b.score.compareTo(a.score));
    }
    return out;
  }

  List<MangaLibraryEntry> get _visibleLibrary => _library
      .where((MangaLibraryEntry e) => mangaItemMatchesMode(e.item, _mode))
      .toList();

  @override
  void initState() {
    super.initState();
    _adultOnly = widget.adult;
    _box.addListener(() {
      if (mounted && _searchOpen) setState(() {});
    });
    AdultGate.enabled.addListener(_gateChanged);
    AdultGate.unlockTick.addListener(_gateChanged);
    _mangaColorTick.addListener(_colorEvidenceChanged);
    // Install the gate-close hook + metered caps before any
    // warm/prefetch work can start from detail/reader.
    mangaPrefetcher;
    mangaRefreshMetered();
    loadMangaMode(getPref).then((MangaMode m) {
      if (mounted && m != _mode) setState(() => _mode = m);
    }).catchError((Object _) {});
    _load('');
    _loadLibrary();
  }

  Future<void> _loadLibrary() async {
    final List<MangaLibraryEntry> lib = await mangaLibrary();
    if (!mounted) return;
    setState(() => _library = <MangaLibraryEntry>[
          for (final MangaLibraryEntry e in lib)
            // Seat-checked from evidence, not the stored flag
            // alone; adult screen shows explicit-adult entries,
            // normal tab never does, gated rows hide gate-closed.
            if (mangaItemMaySeat(e.item, adultScreen: _adultScreen) &&
                e.adult == _adultScreen)
              e
        ]);
    mangaLoadColorEvidence(
        <MangaItem>[for (final MangaLibraryEntry e in _library) e.item]);
  }

  void _gateChanged() {
    if (!mounted) return;
    // Gate turned OFF: drop gated rows at once, on the NORMAL tab
    // too (suggestive/probable rows seated while open must not
    // stay tappable; before, the normal screen ignored the gate
    // entirely). Adult screen drops everything, as before.
    if (!mangaAdultAllowed()) {
      final bool wasAdultOnly = _adultOnly && !widget.adult;
      _adultOnly = widget.adult;
      _req++;
      // Adult translation overlays must not linger in memory
      // ready to paint; persistent mangaOcr: rows are hashed-key
      // pref entries, only reachable via a gated page again.
      mangaTranslator.clearMemoryCache();
      setState(() {
        _items = widget.adult
            ? <MangaItem>[]
            : _items
                .where((MangaItem i) => !mangaItemNeedsGate(i))
                .toList();
        _library = _library
            .where((MangaLibraryEntry e) =>
                mangaItemMaySeat(e.item, adultScreen: widget.adult))
            .toList();
        _busy = false;
        _moreBusy = false;
      });
      if (wasAdultOnly) _load(_box.text.trim());
    } else if (widget.adult && _items.isEmpty && !_busy) {
      // Unlocked again: items were dropped on lock, so reload —
      // before, this sat on 'No manga found' until a manual search.
      _load(_box.text.trim());
    } else {
      setState(() {});
    }
  }

/// One page from every proven website, interleaved round-robin
  /// (Ruposh: সব website থেকে mix করে আসবে), deduped by
  /// normalised title — MangaDex copy wins (author/score/tags).
  /// Hentai/18+ filter ON: adult sources only (MangaDex adult +
  /// seated adult Madara), explicit-adult rows only, gate
  /// fail-closed at every layer. Single-source filter narrows it.
  Future<List<MangaItem>> _fetchPage(String q, int page) async {
    final bool adult = _adultOnly;
    if (adult && !mangaAdultAllowed()) return <MangaItem>[];
    final List<Future<List<MangaItem>>> jobs =
        <Future<List<MangaItem>>>[];
    final AdultSite? only = _sourceFilter;
    if (only != null) {
      jobs.add(only.id == 'mangadex'
          ? mangaDexSearch(q,
              adult: adult, offset: (page - 1) * 24)
          : mangaSiteSearch(only, q, page: page, adult: adult));
    } else {
      jobs.add(mangaDexSearch(q,
          adult: adult, offset: (page - 1) * 24));
      if (!adult) {
        for (final AdultSite site in mangaSites) {
          if (site.id == 'mangadex') continue;
          jobs.add(mangaSiteSearch(site, q, page: page));
        }
      }
      // Seated Madara engines from the 321 registry: general
      // seats join the general mix, adult seats ONLY the
      // adult-only feed with the gate open.
      for (final src.MangaSourceDef def in reg.mangaRegistrySeed) {
        if (def.engine != src.MangaEngine.madara) continue;
        final bool seatAdult =
            def.adultClass != src.MangaAdultClass.general;
        if (seatAdult != adult) continue;
        if (seatAdult && !mangaAdultAllowed()) continue;
        final src.MangaAdapter? a = src.mangaAdapterFor(
            def, _mangaRegistryFetch,
            adultAllowed: mangaAdultAllowed);
        if (a == null) continue;
        jobs.add(() async {
          try {
            final List<src.MangaTitle> titles = q.trim().isEmpty
                ? await a.browse(page)
                : await a.search(q, page);
            return <MangaItem>[
              for (final src.MangaTitle t in titles)
                MangaItem(
                  id: t.url,
                  title: t.title,
                  cover: t.coverUrl,
                  description: '',
                  source: def.name,
                  url: t.url,
                  siteId: def.id,
                  adult: t.adult || seatAdult,
                ),
            ];
          } catch (_) {
            return <MangaItem>[];
          }
        }());
      }
    }
    final List<List<MangaItem>> parts = await Future.wait(jobs);
    if (adult && !mangaAdultAllowed()) return <MangaItem>[];
    final Set<String> seenTitles = <String>{};
    final List<MangaItem> out = <MangaItem>[];
    int maxLen = 0;
    for (final List<MangaItem> part in parts) {
      if (part.length > maxLen) maxLen = part.length;
    }
    for (int i = 0; i < maxLen; i++) {
      for (final List<MangaItem> part in parts) {
        if (i >= part.length) continue;
        final MangaItem item = part[i];
        if (!mangaItemMaySeat(item, adultScreen: adult)) continue;
        if (adult && !mangaItemExplicitAdult(item)) continue;
        final String key = item.title
            .toLowerCase()
            .replaceAll(RegExp(r'[^a-z0-9]'), '');
        if (key.isEmpty || !seenTitles.add(key)) continue;
        out.add(item);
      }
    }
    return out;
  }

  Future<void> _load(String q) async {
    if (_adultOnly && !mangaAdultAllowed()) return;
    final int mine = ++_req;
    _query = q;
    _page = 1;
    _noMore = false;
    setState(() {
      _busy = true;
      _note = '';
    });
    final List<MangaItem> r = await _fetchPage(q, 1);
    if (!mounted || mine != _req) return;
    setState(() {
      _items = r;
      _busy = false;
      _noMore = r.length < 12;
      _note = r.isEmpty ? mangaLastNote : '';
    });
    _loadLibrary();
    mangaLoadColorEvidence(_items);
  }

  void _colorEvidenceChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _loadMore() async {
    if (_moreBusy || _busy || _noMore) return;
    if (_adultOnly && !mangaAdultAllowed()) return;
    final int mine = _req;
    final int nextPage = _page + 1;
    setState(() => _moreBusy = true);
    final List<MangaItem> r = await _fetchPage(_query, nextPage);
    if (!mounted || mine != _req) return;
    final Set<String> seen = <String>{
      for (final MangaItem i in _items)
        i.title.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '')
    };
    final List<MangaItem> fresh = <MangaItem>[
      for (final MangaItem i in r)
        if (seen.add(
            i.title.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '')))
          i
    ];
    setState(() {
      _items = <MangaItem>[..._items, ...fresh];
      _page = nextPage;
      _moreBusy = false;
      if (fresh.isEmpty) _noMore = true;
    });
  }

  @override
  void dispose() {
    AdultGate.enabled.removeListener(_gateChanged);
    AdultGate.unlockTick.removeListener(_gateChanged);
    _mangaColorTick.removeListener(_colorEvidenceChanged);
    _box.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _openDetail(MangaItem m) {
    if (!mangaItemMaySeat(m, adultScreen: _adultScreen)) return;
    pushOnce(
        context,
        MaterialPageRoute<void>(
            builder: (_) => MangaDetailScreen(
                item: m, adult: _adultScreen, related: _visibleItems)));
  }

  void _openGrid(String title, List<MangaItem> items) {
    pushOnce(
        context,
        MaterialPageRoute<void>(
            builder: (_) => _MangaGridScreen(
                title: title, items: items, adult: _adultScreen)));
  }

  Widget _card(MangaItem m, {double width = 128}) {
    return GestureDetector(
      onTap: () => _openDetail(m),
      child: SizedBox(
        width: width,
        child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: _edCover(m, width: width, height: width * 1.32),
              ),
              const SizedBox(height: 6),
              Text(m.title.toUpperCase(),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w900,
                      height: 1.1)),
              const SizedBox(height: 2),
              Row(children: <Widget>[
                Expanded(
                  child: Text(_edChapterLine(m),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: _edMuted, fontSize: 10)),
                ),
                _edScore(m),
              ]),
            ]),
      ),
    );
  }

  Widget _rowHead(String title, String sub, List<MangaItem> items) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 22, 16, 10),
      child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(title, style: _edHead(19)),
                    if (sub.isNotEmpty)
                      Text(sub,
                          style: const TextStyle(
                              color: _edMuted, fontSize: 12)),
                  ]),
            ),
            if (items.length > 3)
              GestureDetector(
                onTap: () => _openGrid(title, items),
                child: const Text('SEE ALL',
                    style: TextStyle(
                        color: _edRed,
                        fontSize: 12,
                        fontWeight: FontWeight.w900)),
              ),
          ]),
    );
  }

  Widget _rail(List<MangaItem> items, {bool numbered = false}) {
    return SizedBox(
      height: numbered ? 218 : 232,
      child: ListView.builder(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        itemCount: items.length,
        itemBuilder: (BuildContext c, int i) => Padding(
          padding: const EdgeInsets.only(right: 14),
          child: numbered
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                      Text((i + 1).toString().padLeft(2, '0'),
                          style: const TextStyle(
                              color: Colors.white24,
                              fontSize: 44,
                              fontWeight: FontWeight.w900)),
                      const SizedBox(width: 4),
                      _card(items[i], width: 112),
                    ])
              : _card(items[i]),
        ),
      ),
    );
  }

  Map<String, String>? _dexTagIds;

  /// Category page data: MangaDex titles for the canonical
  /// category (tag id resolved from the live tag list, alias
  /// matched) merged into the feed, so a category row/page is
  /// real titles from the websites, not only what happened to
  /// load in the mixed feed.
  Future<void> _loadCategory(String genre) async {
    setState(() => _genre = genre);
    if (genre.isEmpty || _adultOnly) return;
    try {
      Map<String, String>? map = _dexTagIds;
      if (map == null) {
        map = <String, String>{};
        final AdultFetchResult r = await adultGet(
            'https://api.mangadex.org/manga/tag',
            timeoutSec: 12,
            headers: _mangaDexHeaders);
        if (r.ok && r.body.trimLeft().startsWith('{')) {
          final dynamic j = jsonDecode(r.body);
          final dynamic data = j is Map ? j['data'] : null;
          if (data is List) {
            for (final dynamic t in data) {
              if (t is! Map) continue;
              final dynamic name =
                  (t['attributes'] is Map)
                      ? (t['attributes'] as Map)['name']
                      : null;
              final String en =
                  name is Map ? '${name['en'] ?? ''}' : '';
              if (en.isNotEmpty) {
                map[mangaCanonicalCategory(en)] = '${t['id']}';
              }
            }
          }
        }
        _dexTagIds = map;
      }
      final String? tagId = map[genre];
      if (tagId == null) return;
      final List<MangaItem> more =
          await mangaDexSearch('', tagId: tagId);
      if (!mounted || _genre != genre) return;
      final Set<String> seen = <String>{
        for (final MangaItem i in _items)
          i.title.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '')
      };
      setState(() {
        _items = <MangaItem>[
          ..._items,
          for (final MangaItem i in more)
            if (seen.add(i.title
                .toLowerCase()
                .replaceAll(RegExp(r'[^a-z0-9]'), '')))
              i,
        ];
      });
      mangaLoadColorEvidence(more);
    } catch (_) {}
  }

  Future<void> _filterSheet() async {
    final List<String> genres = <String>{
      for (final MangaItem i in _items) ...i.tags,
    }.toList()
      ..sort();
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: _edCard,
      isScrollControlled: true,
      builder: (BuildContext c) => StatefulBuilder(
        builder: (BuildContext c, StateSetter setSheet) => Padding(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 28),
          child: SingleChildScrollView(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text('FILTER', style: _edHead(20)),
                  const SizedBox(height: 14),
                  Row(children: <Widget>[
                    const Expanded(
                      child: Text('Hentai / 18+ only',
                          style: TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w800)),
                    ),
                    Switch(
                      value: _adultOnly,
                      activeColor: _edRed,
                      onChanged: (bool v) {
                        if (v && !mangaAdultAllowed()) {
                          ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                  content: Text(
                                      '18+ ON করে PIN দিলে adult manga আসবে')));
                          return;
                        }
                        setSheet(() {});
                        setState(() {
                          _adultOnly = v;
                          _genre = '';
                        });
                        _load(_box.text.trim());
                      },
                    ),
                  ]),
                  const SizedBox(height: 10),
                  const Text('MODE',
                      style: TextStyle(color: _edMuted, fontSize: 11)),
                  Wrap(spacing: 8, children: <Widget>[
                    for (final MangaMode m in MangaMode.values)
                      ChoiceChip(
                        label: Text(mangaModeLabel(m)),
                        selected: m == _mode,
                        onSelected: (_) {
                          setSheet(() {});
                          setState(() => _mode = m);
                          saveMangaMode(setPref, m);
                        },
                      ),
                  ]),
                  const SizedBox(height: 14),
                  const Text('SOURCE',
                      style: TextStyle(color: _edMuted, fontSize: 11)),
                  Wrap(spacing: 8, children: <Widget>[
                    ChoiceChip(
                      label: const Text('All websites'),
                      selected: _sourceFilter == null,
                      onSelected: (_) {
                        setSheet(() {});
                        setState(() => _sourceFilter = null);
                        _load(_box.text.trim());
                      },
                    ),
                    for (final AdultSite s in mangaSites)
                      ChoiceChip(
                        label: Text(s.name),
                        selected: _sourceFilter?.id == s.id,
                        onSelected: (_) {
                          setSheet(() {});
                          setState(() => _sourceFilter = s);
                          _load(_box.text.trim());
                        },
                      ),
                  ]),
                  const SizedBox(height: 14),
                  const Text('SORT',
                      style: TextStyle(color: _edMuted, fontSize: 11)),
                  Wrap(spacing: 8, children: <Widget>[
                    for (final String s
                        in <String>['Popular', 'Rating', 'A-Z'])
                      ChoiceChip(
                        label: Text(s),
                        selected: _sort == s,
                        onSelected: (_) {
                          setSheet(() {});
                          setState(() => _sort = s);
                        },
                      ),
                  ]),
                  if (genres.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 14),
                    const Text('GENRE / CATEGORY',
                        style:
                            TextStyle(color: _edMuted, fontSize: 11)),
                    Wrap(spacing: 8, runSpacing: 4, children: <Widget>[
                      ChoiceChip(
                        label: const Text('All'),
                        selected: _genre.isEmpty,
                        onSelected: (_) {
                          setSheet(() {});
                          setState(() => _genre = '');
                        },
                      ),
                      for (final String g in genres.take(40))
                        ChoiceChip(
                          label: Text(g),
                          selected: _genre == g,
                          onSelected: (_) {
                            setSheet(() {});
                            _loadCategory(g);
                          },
                        ),
                    ]),
                  ],
                ]),
          ),
        ),
      ),
    );
  }

  /// MANGAi box (Ruposh 2026-12-28): editorial card under the
  /// hero, tap opens the chat (suggest + anime আড্ডা).
  Widget _aiBox(List<MangaItem> visible) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 2),
      child: GestureDetector(
        onTap: () {
          if (_adultOnly && !mangaAdultAllowed()) return;
          pushOnce(
              context,
              MaterialPageRoute<void>(
                  builder: (_) => MangaAiChatScreen(
                      pool: visible,
                      adultOnly: _adultOnly,
                      onOpen: _openDetail)));
        },
        child: Container(
          padding: const EdgeInsets.fromLTRB(15, 13, 15, 13),
          decoration: BoxDecoration(
            color: _edCard,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.white12),
          ),
          child: Row(children: <Widget>[
            Container(
              padding: const EdgeInsets.all(9),
              decoration: BoxDecoration(
                color: _edRed,
                borderRadius: BorderRadius.circular(10),
              ),
              child: const Icon(Icons.auto_awesome,
                  color: Colors.white, size: 20),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text('MANGAi // সাজেশন + আড্ডা',
                        style: _edHead(16)),
                    const SizedBox(height: 3),
                    Text(
                        _adultOnly
                            ? 'Adult manga সাজেশন, anime আড্ডা — বলো কী চাও'
                            : 'কী পড়বে বুঝছ না? সাজেশন নাও, anime আড্ডা দাও',
                        style: const TextStyle(
                            color: _edMuted, fontSize: 12.5)),
                  ]),
            ),
            const Icon(Icons.arrow_forward_ios,
                color: _edMuted, size: 16),
          ]),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.adult && !mangaAdultAllowed()) {
      return const Scaffold(
          backgroundColor: _edBg,
          body: Center(
              child: Text('18+ is OFF',
                  style: TextStyle(color: Colors.white))));
    }
    final List<MangaItem> visible = _visibleItems;
    final bool searching =
        _query.trim().isNotEmpty || _genre.isNotEmpty;
    final MangaItem? hero = visible.isEmpty ? null : visible.first;
    List<MangaItem> byTags(List<String> want) => visible
        .where((MangaItem i) => i.tags.any((String t) =>
            want.contains(t.toLowerCase())))
        .toList();
    final List<MangaItem> underground = byTags(<String>[
      'seinen', 'action', 'dark fantasy', 'horror', 'thriller',
      'martial arts', 'crime', 'psychological'
    ]);
    final List<MapEntry<String, int>> catCounts =
        mangaCategoryCounts(
            visible.map((MangaItem i) => i.tags));
    final List<String> topGenres = <String>[
      for (final MapEntry<String, int> e in catCounts)
        if (e.value >= 4) e.key,
    ];
    final Map<String, List<MangaItem>> byAuthor =
        <String, List<MangaItem>>{};
    for (final MangaItem i in visible) {
      if (i.author.isNotEmpty) {
        byAuthor.putIfAbsent(i.author, () => <MangaItem>[]).add(i);
      }
    }
    final List<MapEntry<String, List<MangaItem>>> creators =
        byAuthor.entries
            .where((MapEntry<String, List<MangaItem>> e) =>
                e.value.length >= 2)
            .toList();
    final List<MangaItem> gems = visible
        .where((MangaItem i) => i.score >= 15)
        .toList()
      ..sort((MangaItem a, MangaItem b) => b.score.compareTo(a.score));
    final List<MangaItem> hiddenGems =
        gems.isNotEmpty ? gems : visible.skip(18).take(12).toList();

    return PopScope(
      canPop: !_searchOpen,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (!didPop) _closeSearch();
      },
      child: Scaffold(
      backgroundColor: _edBg,
      body: SafeArea(
        bottom: false,
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (PointerDownEvent e) {
            // Tap anywhere below the header row reverses the morph.
            if (_searchOpen && e.localPosition.dy > 92) {
              _closeSearch(keepQuery: _box.text.trim().isNotEmpty);
            }
          },
          child: RefreshIndicator(
          onRefresh: () => _load(_box.text.trim()),
          child: CustomScrollView(
            slivers: <Widget>[
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
                  child: SizedBox(
                    height: 58,
                    child: Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: <Widget>[
                          // Wordmark dissolves + collapses left as
                          // the search bar grows over its space.
                          AnimatedSize(
                            duration:
                                const Duration(milliseconds: 340),
                            curve: Curves.easeOutCubic,
                            alignment: Alignment.centerLeft,
                            child: AnimatedOpacity(
                              duration:
                                  const Duration(milliseconds: 220),
                              opacity: _searchOpen ? 0 : 1,
                              child: _searchOpen
                                  ? const SizedBox(width: 0)
                                  : Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      children: <Widget>[
                                        Image.memory(
                                            mangaWordmarkPng,
                                            height: 34,
                                            alignment:
                                                Alignment.centerLeft,
                                            errorBuilder:
                                                (BuildContext c,
                                                        Object e,
                                                        StackTrace?
                                                            st) =>
                                                    Text('MANGA',
                                                        style: _edHead(
                                                            32))),
                                        const SizedBox(height: 3),
                                        Text(
                                            _adultOnly
                                                ? 'MANGA // 18+ // ADULT ONLY'
                                                : 'MANGA // EDITORIAL CURATION',
                                            style: const TextStyle(
                                                color: _edMuted,
                                                fontSize: 10,
                                                letterSpacing: 1.2)),
                                      ]),
                            ),
                          ),
                          // Search bar grows LEFT from the icon,
                          // same row, butter-smooth (120Hz: size +
                          // opacity only, RepaintBoundary inside).
                          Expanded(
                            child: Align(
                              alignment: Alignment.centerRight,
                              child: AnimatedContainer(
                                duration: const Duration(
                                    milliseconds: 340),
                                curve: Curves.easeOutCubic,
                                width: _searchOpen
                                    ? MediaQuery.sizeOf(context)
                                            .width -
                                        32
                                    : 44,
                                height: 44,
                                decoration: BoxDecoration(
                                  color: _searchOpen
                                      ? _edCard
                                      : Colors.transparent,
                                  borderRadius:
                                      BorderRadius.circular(24),
                                  border: Border.all(
                                      color: _searchOpen
                                          ? Colors.white24
                                          : Colors.transparent),
                                ),
                                child: _searchOpen
                                    ? Row(children: <Widget>[
                                        const Padding(
                                          padding: EdgeInsets.only(
                                              left: 14, right: 4),
                                          child: Icon(Icons.search,
                                              color: _edMuted,
                                              size: 20),
                                        ),
                                        Expanded(
                                          child: TextField(
                                            controller: _box,
                                            focusNode: _searchFocus,
                                            style: const TextStyle(
                                                color: Colors.white),
                                            textInputAction:
                                                TextInputAction.search,
                                            decoration: InputDecoration(
                                              hintText: _adultOnly
                                                  ? 'Search adult manga…'
                                                  : 'Search manga — all websites…',
                                              hintStyle:
                                                  const TextStyle(
                                                      color: _edMuted),
                                              border: InputBorder.none,
                                              isDense: true,
                                            ),
                                            onSubmitted: (String q) {
                                              _load(q);
                                              _closeSearch(
                                                  keepQuery: true);
                                            },
                                          ),
                                        ),
                                        if (_box.text.isNotEmpty)
                                          IconButton(
                                            icon: const Icon(
                                                Icons.close,
                                                color: _edMuted,
                                                size: 19),
                                            onPressed: () {
                                              _box.clear();
                                              setState(() {});
                                              _load('');
                                            },
                                          ),
                                      ])
                                    : IconButton(
                                        icon: Icon(Icons.search,
                                            color: _query
                                                    .trim()
                                                    .isNotEmpty
                                                ? _edRed
                                                : Colors.white),
                                        onPressed: _openSearch,
                                      ),
                              ),
                            ),
                          ),
                          AnimatedSize(
                            duration:
                                const Duration(milliseconds: 340),
                            curve: Curves.easeOutCubic,
                            alignment: Alignment.centerRight,
                            child: AnimatedOpacity(
                              duration:
                                  const Duration(milliseconds: 220),
                              opacity: _searchOpen ? 0 : 1,
                              child: _searchOpen
                                  ? const SizedBox(width: 0)
                                  : Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: <Widget>[
                                        IconButton(
                                          icon: const Icon(
                                              Icons.filter_list,
                                              color: Colors.white),
                                          onPressed: _filterSheet,
                                        ),
                                        PopupMenuButton<MangaMode>(
                                          color: _edCard,
                                          initialValue: _mode,
                                          onSelected: (MangaMode m) {
                                            setState(() => _mode = m);
                                            saveMangaMode(setPref, m);
                                          },
                                          itemBuilder:
                                              (BuildContext c) =>
                                                  <PopupMenuEntry<
                                                      MangaMode>>[
                                            for (final MangaMode m
                                                in MangaMode.values)
                                              PopupMenuItem<MangaMode>(
                                                  value: m,
                                                  child: Text(
                                                      mangaModeLabel(m)
                                                          .toUpperCase(),
                                                      style:
                                                          const TextStyle(
                                                              color: Colors
                                                                  .white))),
                                          ],
                                          child: Container(
                                            padding:
                                                const EdgeInsets
                                                    .symmetric(
                                                    horizontal: 12,
                                                    vertical: 8),
                                            decoration: BoxDecoration(
                                              color: _edCard,
                                              borderRadius:
                                                  BorderRadius.circular(
                                                      8),
                                              border: Border.all(
                                                  color: Colors.white24),
                                            ),
                                            child: Row(
                                                mainAxisSize:
                                                    MainAxisSize.min,
                                                children: <Widget>[
                                                  Text(
                                                      mangaModeLabel(
                                                              _mode)
                                                          .toUpperCase(),
                                                      style:
                                                          const TextStyle(
                                                              color: Colors
                                                                  .white,
                                                              fontWeight:
                                                                  FontWeight
                                                                      .w900,
                                                              fontSize:
                                                                  12)),
                                                  const Icon(
                                                      Icons
                                                          .arrow_drop_down,
                                                      color: Colors.white,
                                                      size: 18),
                                                ]),
                                          ),
                                        ),
                                      ]),
                            ),
                          ),
                        ]),
                  ),
                ),
              ),
              if (_note.isNotEmpty && !_busy && visible.isEmpty)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(_note,
                        style: const TextStyle(color: _edRed)),
                  ),
                ),
              if (_busy && visible.isEmpty)
                SliverPadding(
                  padding: const EdgeInsets.all(16),
                  sliver: SliverGrid.builder(
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 3,
                      crossAxisSpacing: 12,
                      mainAxisSpacing: 14,
                      childAspectRatio: 0.58,
                    ),
                    itemCount: 9,
                    itemBuilder: (BuildContext c, int i) =>
                        ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Container(color: _edCard),
                    ),
                  ),
                )
              else if (visible.isEmpty)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(children: <Widget>[
                      Text(
                          _adultOnly
                              ? 'No adult manga found'
                              : 'No manga found',
                          style: _edHead(18)),
                      TextButton(
                          onPressed: () => _load(_box.text.trim()),
                          child: const Text('Try again')),
                    ]),
                  ),
                )
              else if (searching) ...<Widget>[
                SliverToBoxAdapter(
                    child: _rowHead(
                        _genre.isNotEmpty
                            ? _genre.toUpperCase()
                            : 'RESULTS',
                        '${visible.length} titles · all websites mix',
                        visible)),
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  sliver: SliverGrid.builder(
                    gridDelegate:
                        SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: gridCols(context, target: 118),
                      crossAxisSpacing: 12,
                      mainAxisSpacing: 16,
                      childAspectRatio: 0.56,
                    ),
                    itemCount: visible.length,
                    itemBuilder: (BuildContext c, int i) =>
                        _card(visible[i], width: double.infinity),
                  ),
                ),
              ] else ...<Widget>[
                if (hero != null)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding:
                          const EdgeInsets.fromLTRB(16, 12, 16, 4),
                      child: GestureDetector(
                        onTap: () => _openDetail(hero),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(14),
                          child: SizedBox(
                            height: 232,
                            child: Stack(
                                fit: StackFit.expand,
                                children: <Widget>[
                                  _edCover(hero),
                                  const DecoratedBox(
                                    decoration: BoxDecoration(
                                      gradient: LinearGradient(
                                        begin: Alignment.topCenter,
                                        end: Alignment.bottomCenter,
                                        colors: <Color>[
                                          Colors.transparent,
                                          Colors.black87,
                                        ],
                                      ),
                                    ),
                                  ),
                                  Positioned(
                                    left: 14,
                                    top: 12,
                                    child: _edTag('Headline Story',
                                        red: true),
                                  ),
                                  Positioned(
                                    left: 14,
                                    right: 14,
                                    bottom: 14,
                                    child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: <Widget>[
                                          Text(
                                              hero.title.toUpperCase(),
                                              maxLines: 2,
                                              overflow:
                                                  TextOverflow.ellipsis,
                                              style: _edHead(25)),
                                          const SizedBox(height: 5),
                                          Row(children: <Widget>[
                                            _edScore(hero),
                                            const SizedBox(width: 8),
                                            Expanded(
                                              child: Wrap(
                                                  spacing: 5,
                                                  children: <Widget>[
                                                    for (final String t
                                                        in hero.tags
                                                            .take(3))
                                                      _edTag(t),
                                                  ]),
                                            ),
                                            FilledButton.icon(
                                              style: FilledButton
                                                  .styleFrom(
                                                backgroundColor:
                                                    Colors.white,
                                                foregroundColor:
                                                    Colors.black,
                                                padding:
                                                    const EdgeInsets
                                                        .symmetric(
                                                        horizontal: 14,
                                                        vertical: 8),
                                              ),
                                              onPressed: () =>
                                                  _openDetail(hero),
                                              icon: const Icon(
                                                  Icons.play_arrow,
                                                  size: 17),
                                              label: const Text('READ',
                                                  style: TextStyle(
                                                      fontWeight:
                                                          FontWeight
                                                              .w900)),
                                            ),
                                          ]),
                                        ]),
                                  ),
                                ]),
                          ),
                        ),
                      ),
                    ),
                  ),
                SliverToBoxAdapter(child: _aiBox(visible)),
                if (_visibleLibrary.isNotEmpty) ...<Widget>[
                  SliverToBoxAdapter(
                      child: _rowHead('CONTINUE READING',
                          'Pick up where you left off', visible)),
                  SliverToBoxAdapter(
                    child: SizedBox(
                      height: 104,
                      child: ListView.builder(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16),
                        itemCount: _visibleLibrary.length,
                        itemBuilder: (BuildContext c, int i) {
                          final MangaLibraryEntry e =
                              _visibleLibrary[i];
                          return Padding(
                            padding: const EdgeInsets.only(right: 12),
                            child: GestureDetector(
                              onTap: () {
                                if (!mangaItemMaySeat(e.item,
                                    adultScreen: _adultScreen)) {
                                  return;
                                }
                                pushOnce(
                                    context,
                                    MaterialPageRoute<void>(
                                        builder: (_) =>
                                            MangaReaderScreen(
                                                manga: e.item,
                                                chapter: e.chapter,
                                                startPage: e.page,
                                                adult: _adultScreen)));
                              },
                              child: Container(
                                width: 248,
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: _edCard,
                                  borderRadius:
                                      BorderRadius.circular(12),
                                ),
                                child: Row(children: <Widget>[
                                  ClipRRect(
                                    borderRadius:
                                        BorderRadius.circular(7),
                                    child: _edCover(e.item,
                                        width: 58, height: 82),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        children: <Widget>[
                                          Text(e.item.title,
                                              maxLines: 2,
                                              overflow: TextOverflow
                                                  .ellipsis,
                                              style: const TextStyle(
                                                  color: Colors.white,
                                                  fontWeight:
                                                      FontWeight.w800)),
                                          Text(
                                              '${e.chapter.label} · page ${e.page + 1}',
                                              style: const TextStyle(
                                                  color: _edMuted,
                                                  fontSize: 12)),
                                          Text(e.item.source,
                                              style: const TextStyle(
                                                  color: _edMuted,
                                                  fontSize: 12)),
                                        ]),
                                  ),
                                ]),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ],
                if (underground.isNotEmpty) ...<Widget>[
                  SliverToBoxAdapter(
                      child: _rowHead(
                          'THE UNDERGROUND • RAW & UNFILTERED',
                          'Indie, gritty, seinen manga',
                          underground)),
                  SliverToBoxAdapter(child: _rail(underground)),
                ],
                SliverToBoxAdapter(
                    child: _rowHead('WEEKLY PULSE // HOT RELEASES',
                        '', visible.take(10).toList())),
                SliverToBoxAdapter(
                    child:
                        _rail(visible.take(10).toList(), numbered: true)),
                if (topGenres.isNotEmpty) ...<Widget>[
                  SliverToBoxAdapter(
                      child: _rowHead(
                          'GENRE ARCHIVES: ${topGenres.first.toUpperCase()}',
                          'Categories from every website',
                          byTags(<String>[
                            topGenres.first.toLowerCase()
                          ]))),
                  SliverToBoxAdapter(
                    child: SizedBox(
                      height: 40,
                      child: ListView(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16),
                        children: <Widget>[
                          for (final String g in topGenres.take(14))
                            Padding(
                              padding:
                                  const EdgeInsets.only(right: 8),
                              child: ChoiceChip(
                                label: Text(g),
                                selected: _genre == g,
                                onSelected: (_) => _loadCategory(g),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  SliverToBoxAdapter(
                      child: _rail(byTags(<String>[
                    topGenres.first.toLowerCase()
                  ]))),
                  for (final String g in topGenres.skip(1).take(3)) ...<Widget>[
                    SliverToBoxAdapter(
                        child: _rowHead(
                            'GENRE ARCHIVES: ${g.toUpperCase()}',
                            '',
                            byTags(<String>[g.toLowerCase()]))),
                    SliverToBoxAdapter(
                        child: _rail(byTags(<String>[g.toLowerCase()]))),
                  ],
                ],
                if (creators.isNotEmpty) ...<Widget>[
                  SliverToBoxAdapter(
                      child: _rowHead(
                          'CREATOR SPOTLIGHT: ${creators.first.key.toUpperCase()}',
                          'More from this creator',
                          creators.first.value)),
                  SliverToBoxAdapter(
                      child: _rail(creators.first.value)),
                ],
                if (hiddenGems.isNotEmpty) ...<Widget>[
                  SliverToBoxAdapter(
                      child: _rowHead('HIDDEN GEMS // TOP RATED',
                          'High score, easy to miss', hiddenGems)),
                  SliverToBoxAdapter(child: _rail(hiddenGems)),
                ],
                if (!searching)
                  SliverToBoxAdapter(
                      child: MangaCharactersSection(
                          adultOnly: _adultOnly)),
                SliverToBoxAdapter(
                    child: _rowHead(
                        _adultOnly
                            ? 'ALL ADULT MANGA'
                            : 'ALL TITLES // EVERY WEBSITE',
                        '${visible.length} titles mixed',
                        visible)),
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  sliver: SliverGrid.builder(
                    gridDelegate:
                        SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: gridCols(context, target: 118),
                      crossAxisSpacing: 12,
                      mainAxisSpacing: 16,
                      childAspectRatio: 0.56,
                    ),
                    itemCount: visible.length,
                    itemBuilder: (BuildContext c, int i) =>
                        _card(visible[i], width: double.infinity),
                  ),
                ),
              ],
              if (visible.isNotEmpty && !_noMore)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 110),
                    child: Center(
                      child: OutlinedButton(
                        onPressed: _moreBusy ? null : _loadMore,
                        child: const Text('Load more'),
                      ),
                    ),
                  ),
                )
              else
                const SliverToBoxAdapter(
                    child: SizedBox(height: 110)),
            ],
          ),
          ),
        ),
      ),
      ),
    );
  }
}

class _MangaGridScreen extends StatelessWidget {
  const _MangaGridScreen(
      {required this.title, required this.items, required this.adult});
  final String title;
  final List<MangaItem> items;
  final bool adult;

  @override
  Widget build(BuildContext context) {
    final List<MangaItem> visible = items
        .where((MangaItem i) =>
            mangaItemMaySeat(i, adultScreen: adult))
        .toList();
    return Scaffold(
      backgroundColor: _edBg,
      appBar: AppBar(
        backgroundColor: _edBg,
        foregroundColor: Colors.white,
        title: Text(title, style: _edHead(17)),
      ),
      body: GridView.builder(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 110),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: gridCols(context, target: 118),
          crossAxisSpacing: 12,
          mainAxisSpacing: 16,
          childAspectRatio: 0.56,
        ),
        itemCount: visible.length,
        itemBuilder: (BuildContext c, int i) {
          final MangaItem m = visible[i];
          return GestureDetector(
            onTap: () => pushOnce(
                context,
                MaterialPageRoute<void>(
                    builder: (_) => MangaDetailScreen(
                        item: m, adult: adult, related: visible))),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: _edCover(m, width: double.infinity),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(m.title.toUpperCase(),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w900)),
                  Row(children: <Widget>[
                    Expanded(
                      child: Text(_edChapterLine(m),
                          style: const TextStyle(
                              color: _edMuted, fontSize: 10)),
                    ),
                    _edScore(m),
                  ]),
                ]),
          );
        },
      ),
    );
  }
}

class MangaDetailScreen extends StatefulWidget {
  const MangaDetailScreen(
      {super.key,
      required this.item,
      this.adult = false,
      this.related = const <MangaItem>[]});
  final MangaItem item;
  final bool adult;

  /// Same-feed titles for the Related tab (real loaded rows,
  /// shared-tag filtered in build; empty = tab omitted).
  final List<MangaItem> related;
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
  late MangaItem _item;
  int _tab = 0; // 0 Overview, 1 Chapters, 2 Related
  bool _inLibrary = false;
  bool _downloading = false;
  bool _chaptersLatestFirst = true;
  bool _metaPending = false;
  // Warm session: leaving detail cancels queued warm work;
  // gate-close cancels everything via the global hook.
  final pf.MangaReaderSession _warmSession =
      mangaNewSession('detail');
  final Set<String> _warmedChapters = <String>{};

  /// Blocked by evidence, not the caller's bool: gated title with
  /// gate closed, or explicit adult opened outside the adult
  /// screen (deep link / continue / direct push).
  bool get _blocked =>
      !mangaItemMaySeat(_item, adultScreen: widget.adult);

  @override
  void initState() {
    super.initState();
    _item = widget.item;
    _metaPending = _item.siteId == 'mangadex' && _item.rating.isEmpty;
    AdultGate.enabled.addListener(_gateChanged);
    AdultGate.unlockTick.addListener(_gateChanged);
    _mangaColorTick.addListener(_colorEvidenceChanged);
    mangaPrefetcher;
    mangaRefreshMetered();
    _init();
  }

  void _colorEvidenceChanged() {
    if (mounted) setState(() {});
  }

  /// Warm the chapter the reader will most likely open
  /// (Continue, else the earliest chapter) so the tap lands
  /// instant: page list + first pages, silent fallback armed.
  void _warmLikelyChapter() {
    if (_blocked || _chapters.isEmpty) return;
    MangaChapter? target = _continue?.chapter;
    if (target == null) {
      double best = double.infinity;
      for (final MangaChapter c in _chapters) {
        final double? n = src.mangaChapterNumber(c.label);
        if (n != null && n < best) {
          best = n;
          target = c;
        }
      }
      target ??= _chapters.last;
    }
    final MangaChapter chapter = target;
    if (!_warmedChapters.add(mangaChapterUrl(_item, chapter))) {
      return;
    }
    mangaPrefetcher.warmChapter(
      mangaPrimaryAdapter(_item, _chapters,
          adultScreen: widget.adult),
      mangaSrcTitle(_item),
      mangaSrcChapter(_item, chapter),
      fallbackAdapters:
          mangaFallbackAdapters(_item, adultScreen: widget.adult),
      session: _warmSession,
    );
  }

  Future<void> _init() async {
    // Legacy MangaDex row with no stated rating: prove it from
    // the API before deciding gate/mode, fail-closed if unknown.
    if (_item.siteId == 'mangadex' && _item.rating.isEmpty) {
      final MangaItem? meta = await mangaDexTitleMeta(_item);
      if (!mounted) return;
      if (meta != null) _item = meta;
      _metaPending = false;
    }
    if (_blocked) {
      setState(() {
        _busy = false;
        _gateLocked = true;
      });
      return;
    }
    _loadChapters();
    getPref('mangaBookmarks').then((String? raw) {
      if (!mounted || raw == null) return;
      try {
        final dynamic j = jsonDecode(raw);
        if (j is List) {
          setState(() => _inLibrary = j.any((dynamic e) =>
              e is Map &&
              '${e['siteId']}' == _item.siteId &&
              '${e['id']}' == _item.id));
        }
      } catch (_) {}
    });
    mangaLibrary().then((List<MangaLibraryEntry> lib) {
      if (!mounted) return;
      for (final MangaLibraryEntry e in lib) {
        if (e.item.siteId == _item.siteId &&
            e.item.id == _item.id &&
            e.adult == widget.adult &&
            mangaItemMaySeat(e.item, adultScreen: widget.adult)) {
          setState(() => _continue = e);
          _warmLikelyChapter();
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
    final Future<MangaDetailData> fut = _item.siteId == 'mangadex'
        ? mangaDexChapters(_item.id,
                adult: widget.adult, item: _item)
            .then((List<MangaChapter> c) => MangaDetailData(c, '', ''))
        : mangaSiteDetail(_item, adult: widget.adult);
    fut.then((MangaDetailData d) {
      if (!mounted || _blocked) return; // gate closed mid-load
      setState(() {
        _chapters = d.chapters;
        _busy = false;
        _note = mangaLastNote;
        if (d.description.isNotEmpty) _desc = d.description;
        if (d.cover.isNotEmpty && _item.cover.isEmpty) {
          _cover = d.cover;
        }
        if (d.tags.isNotEmpty || d.author.isNotEmpty) {
          _item = MangaItem(
            id: _item.id,
            title: _item.title,
            cover: _item.cover,
            description: _item.description,
            source: _item.source,
            url: _item.url,
            siteId: _item.siteId,
            adult: _item.adult,
            rating: _item.rating,
            format: _item.format,
            origin: _item.origin,
            tags: mangaCanonicalTags(
                <String>[..._item.tags, ...d.tags]),
            author: _item.author.isNotEmpty ? _item.author : d.author,
            score: _item.score,
            lastChapter: _item.lastChapter,
            status: _item.status,
          );
        }
      });
      mangaLoadColorEvidence(<MangaItem>[_item]);
      _warmLikelyChapter();
    }).catchError((Object e) {
      debugPrint('manga chapters failed: $e');
      if (mounted) setState(() => _busy = false);
    });
  }

  bool _gateLocked = false;

  void _gateChanged() {
    if (!mounted) return;
    final bool locked = _blocked;
    if (locked == _gateLocked && _chaptersStarted) return;
    _gateLocked = locked;
    // PIN entered while this screen sat locked: load now, not never.
    if (!locked && !_chaptersStarted) {
      setState(() => _busy = true);
      _loadChapters();
    } else {
      // Gate close purged prefetch memory globally; a general
      // title still on screen re-warms so its tap stays instant.
      if (!locked) {
        _warmedChapters.clear();
        _warmLikelyChapter();
      }
      setState(() {});
    }
  }

  @override
  void dispose() {
    AdultGate.enabled.removeListener(_gateChanged);
    AdultGate.unlockTick.removeListener(_gateChanged);
    _mangaColorTick.removeListener(_colorEvidenceChanged);
    mangaPrefetcher.leaveSession(_warmSession);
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
    if (_blocked) return;
    final List<String> lines = <String>[
      _item.title,
      if (_item.description.isNotEmpty)
        // runes, not substring: 900 could split a surrogate pair.
        String.fromCharCodes(_item.description.runes.take(900)),
    ];
    final List<String> out = await workerTranslateBangla(lines);
    if (!mounted) return;
    // Gate closed during translation: do not keep adult Bangla
    // ready to paint when the gate reopens.
    if (_blocked) return;
    final clean = out.where((String l) => l.trim().isNotEmpty).toList();
    setState(() {
      _bangla = clean.isEmpty
          ? 'No translation came back. Try again.'
          : clean.join('\n\n');
    });
  }


  Future<void> _toggleLibrary() async {
    if (_blocked) return;
    try {
      final dynamic raw =
          jsonDecode(await getPref('mangaBookmarks') ?? '[]');
      final List<dynamic> list = raw is List ? raw : <dynamic>[];
      list.removeWhere((dynamic e) =>
          e is Map &&
          '${e['siteId']}' == _item.siteId &&
          '${e['id']}' == _item.id);
      if (!_inLibrary) {
        list.insert(0, <String, dynamic>{
          'siteId': _item.siteId,
          'id': _item.id,
          'title': _item.title,
          'cover': _item.cover,
          'url': _item.url,
          'source': _item.source,
          'adult': mangaItemExplicitAdult(_item),
          'rating': _item.rating,
          'author': _item.author,
          'tags': _item.tags,
        });
      }
      await setPref('mangaBookmarks', jsonEncode(list.take(200).toList()));
      if (mounted) setState(() => _inLibrary = !_inLibrary);
    } catch (_) {}
  }

  MangaChapter? get _latestChapter {
    MangaChapter? best;
    double bestNum = -1;
    for (final MangaChapter c in _chapters) {
      final double? n = src.mangaChapterNumber(c.label);
      if (n != null && n > bestNum) {
        bestNum = n;
        best = c;
      }
    }
    return best ?? (_chapters.isEmpty ? null : _chapters.first);
  }

  MangaChapter? get _firstChapter {
    MangaChapter? best;
    double bestNum = double.infinity;
    for (final MangaChapter c in _chapters) {
      final double? n = src.mangaChapterNumber(c.label);
      if (n != null && n < bestNum) {
        bestNum = n;
        best = c;
      }
    }
    return best ?? (_chapters.isEmpty ? null : _chapters.last);
  }

  void _readChapter(MangaChapter c, {int? page}) {
    if (_blocked) return;
    pushOnce(
        context,
        MaterialPageRoute<void>(
            builder: (_) => MangaReaderScreen(
                manga: _item,
                chapter: c,
                chapters: _chapters,
                startPage: page,
                adult: widget.adult)));
  }

  /// Download the latest chapter's pages (native engine).
  Future<void> _downloadLatest() async {
    final MangaChapter? c = _latestChapter;
    if (c == null || _downloading || _blocked) return;
    setState(() => _downloading = true);
    int ok = 0;
    int total = 0;
    try {
      final List<String> pages = _item.siteId == 'mangadex'
          ? await mangaDexPages(c.id, adult: widget.adult, item: _item)
          : await mangaSitePages(c, _item, adult: widget.adult);
      total = pages.length;
      for (int i = 0; i < pages.length; i++) {
        if (_blocked) break;
        final String path = Uri.tryParse(pages[i])?.path ?? '';
        final String ext =
            path.contains('.') ? path.split('.').last.toLowerCase() : 'jpg';
        final Map r = await dlAdd(
            pages[i],
            '${_item.title} ${c.label} p${(i + 1).toString().padLeft(3, '0')}',
            ext.length <= 5 ? ext : 'jpg',
            referer: c.url.isNotEmpty ? c.url : _item.url);
        if (r['ok'] == true) ok++;
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() => _downloading = false);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(total == 0
            ? 'No pages found to download'
            : 'Download started: $ok/$total pages')));
  }

  Widget _chapterRow(MangaChapter c, bool isLatest) {
    final double? n = src.mangaChapterNumber(c.label);
    return InkWell(
      onTap: () => _readChapter(c),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              SizedBox(
                width: 52,
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                          n == null
                              ? '—'
                              : (n == n.roundToDouble()
                                  ? '${n.toInt()}'
                                  : '$n'),
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 24,
                              fontWeight: FontWeight.w900)),
                      if (isLatest)
                        const Text('Latest',
                            style: TextStyle(
                                color: _edRed,
                                fontSize: 11,
                                fontWeight: FontWeight.w800)),
                    ]),
              ),
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(c.label.toUpperCase(),
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 15,
                              fontWeight: FontWeight.w900)),
                      Text(
                          c.isExternalPlaceholder
                              ? 'External on MangaDex — opens from another source'
                              : _item.source,
                          style: const TextStyle(
                              color: _edMuted, fontSize: 12)),
                    ]),
              ),
              OutlinedButton(
                onPressed: () => _readChapter(c),
                style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: Colors.white24)),
                child: const Text('Read'),
              ),
            ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_blocked && !_metaPending) {
      return const Scaffold(
          backgroundColor: _edBg,
          body: Center(
              child: Text('18+ is OFF',
                  style: TextStyle(color: Colors.white))));
    }
    final String cover = _item.cover.isNotEmpty ? _item.cover : _cover;
    final String desc =
        _item.description.isNotEmpty ? _item.description : _desc;
    final MangaChapter? latest = _latestChapter;
    final MangaChapter? readTarget =
        _continue?.chapter ?? _firstChapter;
    final List<MangaChapter> sorted = List<MangaChapter>.of(_chapters)
      ..sort((MangaChapter a, MangaChapter b) {
        final double na = src.mangaChapterNumber(a.label) ?? -1;
        final double nb = src.mangaChapterNumber(b.label) ?? -1;
        return _chaptersLatestFirst
            ? nb.compareTo(na)
            : na.compareTo(nb);
      });
    final List<MangaItem> related = widget.related
        .where((MangaItem i) =>
            !(i.siteId == _item.siteId && i.id == _item.id) &&
            mangaItemMaySeat(i, adultScreen: widget.adult) &&
            i.tags.any((String t) => _item.tags.contains(t)))
        .take(18)
        .toList();
    final List<String> tabs = <String>[
      'OVERVIEW',
      'CHAPTERS (${_chapters.length})',
      if (related.isNotEmpty) 'RELATED',
    ];
    if (_tab >= tabs.length) _tab = 0;

    Widget chapterList({int? limit}) {
      if (_busy) {
        return Column(children: <Widget>[
          for (int i = 0; i < 6; i++)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Container(
                  height: 44,
                  decoration: BoxDecoration(
                      color: _edCard,
                      borderRadius: BorderRadius.circular(8))),
            ),
        ]);
      }
      if (_chapters.isEmpty) {
        return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                  _note.isNotEmpty
                      ? _note
                      : (_item.siteId == 'mangadex'
                          ? 'No English chapters on MangaDex'
                          : 'No chapters found on ${_item.source}'),
                  style: const TextStyle(color: _edMuted)),
              TextButton(
                  onPressed: () {
                    _chaptersStarted = false;
                    setState(() => _busy = true);
                    _loadChapters();
                  },
                  child: const Text('Try again')),
            ]);
      }
      final List<MangaChapter> show =
          limit == null ? sorted : sorted.take(limit).toList();
      return Column(children: <Widget>[
        for (final MangaChapter c in show) ...<Widget>[
          _chapterRow(c, latest != null && c.id == latest.id && c.url == latest.url),
          const Divider(color: Colors.white12, height: 1),
        ],
      ]);
    }

    return Scaffold(
      backgroundColor: _edBg,
      body: CustomScrollView(
        slivers: <Widget>[
          SliverAppBar(
            backgroundColor: _edBg,
            foregroundColor: Colors.white,
            pinned: true,
            title: const Text('MANGA // TITLES',
                style: TextStyle(
                    color: _edMuted,
                    fontSize: 12,
                    letterSpacing: 1.4,
                    fontWeight: FontWeight.w800)),
            actions: <Widget>[
              IconButton(
                tooltip: _inLibrary ? 'In library' : 'Add to library',
                icon: Icon(_inLibrary
                    ? Icons.bookmark
                    : Icons.bookmark_border),
                onPressed: _toggleLibrary,
              ),
              IconButton(
                tooltip: 'Copy title link',
                icon: const Icon(Icons.share),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(
                      text: _item.url.isNotEmpty
                          ? _item.url
                          : 'https://mangadex.org/title/${_item.id}'));
                  if (mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Link copied')));
                  }
                },
              ),
            ],
          ),
          SliverToBoxAdapter(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  if (cover.isNotEmpty)
                    SizedBox(
                      height: 300,
                      width: double.infinity,
                      child: Stack(
                          fit: StackFit.expand,
                          children: <Widget>[
                            _edCover(
                                MangaItem(
                                    id: _item.id,
                                    title: _item.title,
                                    cover: cover,
                                    description: '',
                                    source: _item.source,
                                    url: _item.url,
                                    siteId: _item.siteId)),
                            const DecoratedBox(
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  begin: Alignment.topCenter,
                                  end: Alignment.bottomCenter,
                                  colors: <Color>[
                                    Colors.transparent,
                                    _edBg,
                                  ],
                                ),
                              ),
                            ),
                          ]),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(_item.title.toUpperCase(),
                              style: _edHead(30)),
                          if (_item.author.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: Text('By ${_item.author}',
                                  style: const TextStyle(
                                      color: _edMuted, fontSize: 13)),
                            ),
                          const SizedBox(height: 8),
                          Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              crossAxisAlignment:
                                  WrapCrossAlignment.center,
                              children: <Widget>[
                                _edScore(_item),
                                for (final String t in _item.tags.take(5))
                                  _edTag(t),
                                if (_item.status.isNotEmpty)
                                  _edTag(_item.status),
                              ]),
                          const SizedBox(height: 8),
                          Text(
                              <String>[
                                if (_chapters.isNotEmpty)
                                  '${_chapters.length} CHAPTERS',
                                _item.source.toUpperCase(),
                                if (_item.lastChapter.isNotEmpty)
                                  'LATEST CH. ${_item.lastChapter}',
                              ].join('  •  '),
                              style: const TextStyle(
                                  color: _edMuted,
                                  fontSize: 11,
                                  letterSpacing: 0.8)),
                          const SizedBox(height: 16),
                          Row(children: <Widget>[
                            Expanded(
                              child: FilledButton.icon(
                                style: FilledButton.styleFrom(
                                  backgroundColor: _edRed,
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(
                                      vertical: 14),
                                  shape: RoundedRectangleBorder(
                                      borderRadius:
                                          BorderRadius.circular(10)),
                                ),
                                onPressed: readTarget == null
                                    ? null
                                    : () => _readChapter(readTarget,
                                        page: _continue?.page),
                                icon: const Icon(Icons.play_arrow),
                                label: Text(
                                    _continue != null
                                        ? 'CONTINUE READING — ${_continue!.chapter.label.toUpperCase()}'
                                        : 'START READING',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        fontWeight: FontWeight.w900)),
                              ),
                            ),
                            const SizedBox(width: 10),
                            OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.white,
                                side: const BorderSide(
                                    color: Colors.white24),
                                padding: const EdgeInsets.symmetric(
                                    vertical: 14, horizontal: 12),
                              ),
                              onPressed: _toggleLibrary,
                              icon: Icon(_inLibrary
                                  ? Icons.bookmark
                                  : Icons.bookmark_border),
                              label: Text(_inLibrary
                                  ? 'IN LIBRARY'
                                  : 'ADD TO LIBRARY'),
                            ),
                            const SizedBox(width: 10),
                            IconButton.outlined(
                              tooltip: 'Download latest chapter',
                              onPressed: (_downloading || latest == null)
                                  ? null
                                  : _downloadLatest,
                              icon: const Icon(Icons.download,
                                  color: Colors.white),
                            ),
                          ]),
                          const SizedBox(height: 18),
                          Row(children: <Widget>[
                            for (int i = 0; i < tabs.length; i++)
                              Padding(
                                padding:
                                    const EdgeInsets.only(right: 22),
                                child: GestureDetector(
                                  onTap: () =>
                                      setState(() => _tab = i),
                                  child: Column(children: <Widget>[
                                    Text(tabs[i],
                                        style: TextStyle(
                                            color: _tab == i
                                                ? _edRed
                                                : _edMuted,
                                            fontSize: 13,
                                            fontWeight:
                                                FontWeight.w900)),
                                    const SizedBox(height: 6),
                                    Container(
                                        height: 2,
                                        width: 34,
                                        color: _tab == i
                                            ? _edRed
                                            : Colors.transparent),
                                  ]),
                                ),
                              ),
                          ]),
                          const Divider(color: Colors.white12),
                          const SizedBox(height: 14),
                          if (_tab == 0) ...<Widget>[
                            Text('SYNOPSIS', style: _edHead(18)),
                            const SizedBox(height: 8),
                            Text(
                                desc.isEmpty
                                    ? 'No synopsis from ${_item.source}.'
                                    : desc,
                                style: const TextStyle(
                                    color: Colors.white70,
                                    height: 1.45)),
                            const SizedBox(height: 10),
                            OutlinedButton.icon(
                              onPressed:
                                  _translating ? null : _translate,
                              icon: const Icon(Icons.translate,
                                  size: 17),
                              label: const Text('Translate to Bangla'),
                            ),
                            if (_bangla.isNotEmpty)
                              Padding(
                                padding:
                                    const EdgeInsets.only(top: 10),
                                child: SelectableText(_bangla,
                                    style: const TextStyle(
                                        color: Colors.white70,
                                        height: 1.45)),
                              ),
                            if (_item.author.isNotEmpty) ...<Widget>[
                              const SizedBox(height: 20),
                              Text('CREATOR', style: _edHead(18)),
                              const SizedBox(height: 8),
                              Row(children: <Widget>[
                                const CircleAvatar(
                                  backgroundColor: _edCard,
                                  child: Icon(Icons.person,
                                      color: _edMuted),
                                ),
                                const SizedBox(width: 10),
                                Text(_item.author,
                                    style: const TextStyle(
                                        color: Colors.white,
                                        fontWeight: FontWeight.w800)),
                              ]),
                            ],
                            MangaTitleCastRail(
                                title: _item.title,
                                manga: true,
                                adultOnly: widget.adult),
                            const SizedBox(height: 22),
                            Row(children: <Widget>[
                              Expanded(
                                  child: Text('CHAPTER LIST',
                                      style: _edHead(18))),
                              TextButton.icon(
                                onPressed: () => setState(() =>
                                    _chaptersLatestFirst =
                                        !_chaptersLatestFirst),
                                icon: const Icon(Icons.swap_vert,
                                    size: 16),
                                label: Text(_chaptersLatestFirst
                                    ? 'Latest'
                                    : 'Oldest'),
                              ),
                            ]),
                            chapterList(limit: 12),
                            if (_chapters.length > 12)
                              Center(
                                child: TextButton(
                                    onPressed: () =>
                                        setState(() => _tab = 1),
                                    child: const Text(
                                        'See all chapters')),
                              ),
                          ] else if (_tab == 1) ...<Widget>[
                            Row(children: <Widget>[
                              Expanded(
                                  child: Text('CHAPTER LIST',
                                      style: _edHead(18))),
                              TextButton.icon(
                                onPressed: () => setState(() =>
                                    _chaptersLatestFirst =
                                        !_chaptersLatestFirst),
                                icon: const Icon(Icons.swap_vert,
                                    size: 16),
                                label: Text(_chaptersLatestFirst
                                    ? 'Latest'
                                    : 'Oldest'),
                              ),
                            ]),
                            chapterList(),
                          ] else ...<Widget>[
                            Text('RELATED', style: _edHead(18)),
                            const SizedBox(height: 12),
                            GridView.builder(
                              shrinkWrap: true,
                              physics:
                                  const NeverScrollableScrollPhysics(),
                              gridDelegate:
                                  SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount:
                                    gridCols(context, target: 118),
                                crossAxisSpacing: 12,
                                mainAxisSpacing: 16,
                                childAspectRatio: 0.56,
                              ),
                              itemCount: related.length,
                              itemBuilder: (BuildContext c, int i) {
                                final MangaItem m = related[i];
                                return GestureDetector(
                                  onTap: () => pushOnce(
                                      context,
                                      MaterialPageRoute<void>(
                                          builder: (_) =>
                                              MangaDetailScreen(
                                                  item: m,
                                                  adult: widget.adult,
                                                  related:
                                                      widget.related))),
                                  child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: <Widget>[
                                        Expanded(
                                          child: ClipRRect(
                                            borderRadius:
                                                BorderRadius.circular(8),
                                            child: _edCover(m,
                                                width: double.infinity),
                                          ),
                                        ),
                                        const SizedBox(height: 6),
                                        Text(m.title.toUpperCase(),
                                            maxLines: 2,
                                            overflow:
                                                TextOverflow.ellipsis,
                                            style: const TextStyle(
                                                color: Colors.white,
                                                fontSize: 12,
                                                fontWeight:
                                                    FontWeight.w900)),
                                        Row(children: <Widget>[
                                          Expanded(
                                            child: Text(
                                                _edChapterLine(m),
                                                style: const TextStyle(
                                                    color: _edMuted,
                                                    fontSize: 10)),
                                          ),
                                          _edScore(m),
                                        ]),
                                      ]),
                                );
                              },
                            ),
                          ],
                          const SizedBox(height: 110),
                        ]),
                  ),
                ]),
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
      this.startPage,
      this.adult = false});
  final MangaItem manga;
  final MangaChapter chapter;

  /// Full chapter list from detail, for prev/next chapter and
  /// next-chapter prefetch. Adjacency is by chapter NUMBER,
  /// never list position (source orders differ).
  final List<MangaChapter> chapters;

  /// Continue-reading page when the caller knows it; stored
  /// progress (page + scroll offset) fills in otherwise.
  final int? startPage;
  final bool adult;
  @override
  State<MangaReaderScreen> createState() => _MangaReaderState();
}

/// Reader bound to manga_prefetch.dart (lane recheck E):
/// cover skeleton only while resolving (no spinner, no status
/// text), silent source fallback, next-5 + next-chapter
/// prefetch, vertical + page modes, pinch/double-tap zoom,
/// full-quality page bytes (no cacheWidth decode cap),
/// page+scroll progress, gate-close cancel/purge.
class _MangaReaderState extends State<MangaReaderScreen> {
  List<src.MangaPageImage> _pageImages = <src.MangaPageImage>[];
  Set<String> _pageKeys = <String>{};
  bool _busy = true;
  String _error = '';
  String _actualSourceId = '';
  bool _adultPages = false;
  int _page = 0;
  double _scrollOffset = 0;
  PageController? _controller;
  final ScrollController _scrollController = ScrollController();
  bool _vertical = false;
  bool _modeLoaded = false;
  final TransformationController _zoomController =
      TransformationController();
  final TransformationController _vZoomController =
      TransformationController();
  bool _zoomed = false;
  bool _vZoomed = false;
  Offset _doubleTapAt = Offset.zero;

  pf.MangaReaderSession _session = mangaNewSession('reader');
  StreamSubscription<pf.MangaPageReady>? _readySub;
  _MangaUiAdapter? _adapter;
  List<src.MangaAdapter> _fallback = <src.MangaAdapter>[];
  src.MangaTitle? _srcTitle;
  src.MangaChapter? _srcChapter;
  List<src.MangaChapter> _srcChapters = <src.MangaChapter>[];

  // Inpaint text regions for _translatedPage only; cleared on
  // page change so one page's Bangla never paints over another.
  List<MangaBubbleBox> _bubbles = const <MangaBubbleBox>[];
  List<Color?> _inpaintBg = const <Color?>[];
  final Map<String, double> _fitCache = <String, double>{};
  int _translatedPage = -1;
  int _translateFailedPage = -1;
  bool _showOriginal = false;
  String _translateNote = '';
  bool _translating = false;
  final Map<int, double> _pageAspect = <int, double>{};
  final Set<int> _aspectPending = <int>{};
  final Set<int> _decodeRetry = <int>{};
  bool _downloading = false;
  // Editorial reader: quality enhancer (real colour-matrix
  // contrast/saturation lift on the full-quality bytes),
  // brightness dimmer, bookmark = library save at this page.
  bool _enhance = false;
  double _brightness = 1.0;
  bool _bookmarked = false;
  late MangaItem _manga;
  int _req = 0;
  bool _loading = false;
  bool _gateLocked = false;
  bool _peekSeated = false;
  bool _scrollRestored = false;
  bool _restoringScroll = false;
  Timer? _placeTimer;

  /// Blocked by evidence, not the caller's bool (see detail).
  bool get _blocked =>
      !mangaItemMaySeat(_manga, adultScreen: widget.adult);

  @override
  void initState() {
    super.initState();
    _manga = widget.manga;
    AdultGate.enabled.addListener(_gateChanged);
    AdultGate.unlockTick.addListener(_gateChanged);
    _scrollController.addListener(_onScroll);
    // Page bytes landing swap skeleton slots for pages; only
    // this chapter's keys rebuild the reader.
    _readySub = mangaPrefetcher.pageReady.listen(
        (pf.MangaPageReady ready) {
      if (!mounted || !_pageKeys.contains(ready.key)) return;
      final int i = _pageImages.indexWhere(
          (src.MangaPageImage p) =>
              pf.mangaPageCacheKey(p) == ready.key);
      if (i >= 0) _ensureAspect(i);
      setState(() {});
    });
    mangaRefreshMetered();
    _load();
  }

  void _gateChanged() {
    if (!mounted) return;
    if (_blocked) {
      // Gate closed on a gated title: cancel its work, purge
      // seated pages/overlays at once. Nothing gated stays
      // paintable; unlock reloads with a fresh session.
      _req++;
      mangaPrefetcher.leaveSession(_session);
      mangaTranslator.clearMemoryCache();
      if (_mangaProgressContext?.chapterUrl == _srcChapter?.url) {
        _mangaProgressContext = null;
      }
      setState(() {
        _gateLocked = true;
        _busy = false;
        _pageImages = <src.MangaPageImage>[];
        _pageKeys = <String>{};
        _bubbles = const <MangaBubbleBox>[];
        _inpaintBg = const <Color?>[];
        _translatedPage = -1;
        _translateNote = '';
        _pageAspect.clear();
      });
      return;
    }
    if (_gateLocked) {
      _gateLocked = false;
      _session = mangaNewSession('reader');
      _load();
      return;
    }
    // General title: the global gate-close hook purged prefetch
    // memory/cancelled jobs, so re-arm the reading window.
    if (_pageImages.isNotEmpty) {
      _prefetchWindow(_page);
      setState(() {});
    }
  }

  @override
  void dispose() {
    AdultGate.enabled.removeListener(_gateChanged);
    AdultGate.unlockTick.removeListener(_gateChanged);
    _readySub?.cancel();
    // Report final place before leaving cancels the session.
    if (_srcTitle != null && _srcChapter != null) {
      mangaPrefetcher.reportProgress(_session,
          title: _srcTitle!,
          chapter: _srcChapter!,
          pageIndex: _page,
          pageCount: _pageImages.length,
          scrollOffset: _vertical ? _scrollOffset : 0);
    }
    mangaFlushProgress();
    if (_mangaProgressContext?.chapterUrl == _srcChapter?.url) {
      _mangaProgressContext = null;
    }
    mangaPrefetcher.leaveSession(_session);
    _placeTimer?.cancel();
    _scrollController.dispose();
    _controller?.dispose();
    _zoomController.dispose();
    _vZoomController.dispose();
    super.dispose();
  }

  Future<void> _load({bool retry = false}) async {
    if (_loading) return;
    _loading = true;
    try {
      await _loadInner(retry: retry);
    } finally {
      _loading = false;
    }
  }

  bool _actualPagesAdult(String actualSourceId) {
    if (mangaItemNeedsGate(_manga)) return true;
    for (final src.MangaSourceDef def in reg.mangaRegistrySeed) {
      if (def.id == actualSourceId) return def.needsAdultGate;
    }
    final AdultSite? site = mangaSiteById(actualSourceId);
    if (site != null) {
      return mangaHostAdultClass(site.base, site.id) !=
          src.MangaAdultClass.general;
    }
    return false;
  }

  void _seatPages(List<src.MangaPageImage> pages, int page) {
    final bool samePages = _pageImages.length == pages.length &&
        _pageImages.asMap().entries.every(
            (MapEntry<int, src.MangaPageImage> e) =>
                e.value.url == pages[e.key].url);
    _pageImages = pages;
    _pageKeys = <String>{
      for (final src.MangaPageImage p in pages)
        pf.mangaPageCacheKey(p),
    };
    _page = pages.isEmpty ? 0 : page.clamp(0, pages.length - 1);
    if (!samePages || _controller == null) {
      _controller?.dispose();
      _controller = PageController(initialPage: _page);
      _zoomController.value = Matrix4.identity();
      _zoomed = false;
    }
  }

  Future<void> _loadInner({bool retry = false}) async {
    final int mine = ++_req;
    _peekSeated = false;
    _scrollRestored = false;
    if (_session.left) _session = mangaNewSession('reader');
    if (!_modeLoaded) {
      _modeLoaded = true;
      final String? mode = await getPref('mangaReaderMode');
      _vertical = mode == 'vertical';
      _enhance = (await getPref('mangaEnhance')) == '1';
      if (!mounted || mine != _req) return;
    }
    // Legacy MangaDex row: prove rating before gate decision.
    if (_manga.siteId == 'mangadex' && _manga.rating.isEmpty) {
      final MangaItem? meta = await mangaDexTitleMeta(_manga);
      if (!mounted || mine != _req) return;
      if (meta != null) _manga = meta;
    }
    if (_blocked) {
      if (mounted) {
        setState(() {
          _gateLocked = true;
          _busy = false;
          _pageImages = <src.MangaPageImage>[];
          _pageKeys = <String>{};
        });
      }
      return;
    }
    if (mounted && !_busy && _pageImages.isEmpty) {
      setState(() {
        _busy = true;
        _error = '';
      });
    } else {
      _error = '';
    }
    final List<MangaChapter> chapters = widget.chapters.isEmpty
        ? <MangaChapter>[widget.chapter]
        : widget.chapters;
    _adapter = mangaPrimaryAdapter(_manga, chapters,
        adultScreen: widget.adult);
    _fallback =
        mangaFallbackAdapters(_manga, adultScreen: widget.adult);
    _srcTitle = mangaSrcTitle(_manga);
    _srcChapter = mangaSrcChapter(_manga, widget.chapter);
    _srcChapters = <src.MangaChapter>[
      for (final MangaChapter c in chapters)
        mangaSrcChapter(_manga, c),
    ];
    _mangaProgressContext = _MangaProgressContext(
        _srcChapter!.url, () => mounted && !_blocked);
    if (retry) mangaPrefetcher.invalidateChapter(_srcChapter!);

    // Stored place: page + scroll offset for THIS chapter,
    // legacy mangaPage: page as fallback.
    int startPage = widget.startPage ?? 0;
    _scrollOffset = 0;
    final src.MangaProgress? progress = await mangaLoadProgress(
        _manga.siteId, mangaTitleUrl(_manga));
    if (!mounted || mine != _req) return;
    if (progress != null &&
        progress.chapterUrl == _srcChapter!.url) {
      if (widget.startPage == null) {
        startPage = progress.pageIndex;
      }
      if (progress.pageIndex == startPage) {
        _scrollOffset = progress.scrollOffset;
      }
    } else if (widget.startPage == null) {
      final String? saved =
          await getPref('mangaPage:${widget.chapter.id}');
      if (saved != null && saved.isNotEmpty) {
        _mangaPrefTouch('mangaPage:${widget.chapter.id}');
        startPage = int.tryParse(saved) ?? 0;
      }
    }
    if (startPage < 0) startPage = 0;

    // Instant first frame when warmed/cached; otherwise the
    // cover skeleton below is all that shows while resolving.
    final pf.MangaReaderOpenState peek = mangaPrefetcher
        .peekChapter(_srcTitle!, _srcChapter!,
            startPage: startPage);
    if (peek.phase == pf.MangaReaderPhase.instant &&
        peek.pages.isNotEmpty &&
        !_blocked) {
      _peekSeated = true;
      setState(() {
        _actualSourceId = peek.actualSourceId;
        _adultPages = _actualPagesAdult(peek.actualSourceId);
        _seatPages(peek.pages, startPage);
        _busy = false;
      });
      _ensureAspect(_page);
      _restoreScroll();
    }

    final pf.MangaReaderOpenState open =
        await mangaPrefetcher.openChapter(
      _session,
      adapter: _adapter!,
      title: _srcTitle!,
      chapters: _srcChapters,
      chapter: _srcChapter!,
      startPage: startPage,
      fallbackAdapters: _fallback,
    );
    if (!mounted || mine != _req) return;
    if (_blocked) {
      setState(() {
        _gateLocked = true;
        _busy = false;
        _pageImages = <src.MangaPageImage>[];
        _pageKeys = <String>{};
      });
      return;
    }
    if (open.phase == pf.MangaReaderPhase.failed ||
        open.pages.isEmpty) {
      // A peek-seated chapter stays seated; failure only shows
      // when nothing real ever arrived.
      if (_pageImages.isEmpty) {
        setState(() {
          _busy = false;
          _error = open.statusText.isEmpty
              ? 'Pages could not be loaded. Check your internet '
                  'and try again.'
              : open.statusText;
        });
      }
      return;
    }
    setState(() {
      _actualSourceId = open.actualSourceId;
      _adultPages = _actualPagesAdult(open.actualSourceId);
      // Reader may already have turned pages on the peek seat;
      // the open result must never yank them back to start.
      _seatPages(open.pages, _peekSeated ? _page : startPage);
      _busy = false;
      _error = '';
    });
    // openChapter already armed next-5 + next-chapter prefetch
    // and emitted progress for the start page.
    mangaLibrarySave(_manga, widget.chapter, _page, widget.adult);
    _ensureAspect(_page);
    _restoreScroll();
    mangaSamplePageColor(
      item: _manga,
      pages: _pageImages,
      startPage: _page,
      session: _session,
      adultPages: _adultPages,
    );
  }

  /// Keep next-5 pages + next chapter ready (prefetch layer
  /// dedupes, pins the window, emits progress).
  void _prefetchWindow(int page) {
    if (_adapter == null ||
        _srcTitle == null ||
        _srcChapter == null ||
        _pageImages.isEmpty ||
        _blocked) {
      return;
    }
    mangaPrefetcher.onPageChanged(
      _session,
      adapter: _adapter!,
      title: _srcTitle!,
      chapters: _srcChapters,
      chapter: _srcChapter!,
      pages: _pageImages,
      pageIndex: page,
      fallbackAdapters: _fallback,
      adultPages: _adultPages,
    );
  }

  void _onPageSettled(int i, {bool fromScroll = false}) {
    if (i == _page && fromScroll) return;
    setState(() {
      _page = i;
      if (_translatedPage != i) {
        _bubbles = const <MangaBubbleBox>[];
        _inpaintBg = const <Color?>[];
        _translatedPage = -1;
        _showOriginal = false;
        _translateNote = '';
      }
      if (!fromScroll) {
        _zoomController.value = Matrix4.identity();
        _zoomed = false;
      }
    });
    _ensureAspect(i);
    if (fromScroll) {
      // A fling crosses many pages; place writes debounce so
      // the library chain is not flooded per page crossed.
      _placeTimer?.cancel();
      _placeTimer = Timer(const Duration(milliseconds: 600), () {
        _mangaPrefWrite('mangaPage:${widget.chapter.id}', '$_page');
        mangaLibrarySave(
            _manga, widget.chapter, _page, widget.adult);
      });
    } else {
      _mangaPrefWrite('mangaPage:${widget.chapter.id}', '$i');
      mangaLibrarySave(_manga, widget.chapter, i, widget.adult);
    }
    _prefetchWindow(i);
  }

  double _pageHeight(int i, double width) =>
      width / (_pageAspect[i] ?? 0.66);

  double _offsetForPage(int page, double width) {
    double sum = 0;
    for (int i = 0; i < page && i < _pageImages.length; i++) {
      sum += _pageHeight(i, width);
    }
    return sum;
  }

  void _restoreScroll() {
    if (!_vertical || _scrollRestored) return;
    _scrollRestored = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      _restoringScroll = true;
      final double width = MediaQuery.sizeOf(context).width;
      final double target = _scrollOffset > 0
          ? _scrollOffset
          : _offsetForPage(_page, width);
      final double max =
          _scrollController.position.maxScrollExtent;
      _scrollController.jumpTo(target.clamp(0, max));
    });
  }

  void _onScroll() {
    if (!_vertical ||
        _pageImages.isEmpty ||
        !_scrollController.hasClients ||
        _blocked) {
      return;
    }
    final double offset = _scrollController.offset;
    _scrollOffset = offset;
    // Aspect estimates make the restore jump approximate; it
    // must not overwrite the saved page/progress it restores.
    if (_restoringScroll) return;
    final double width = MediaQuery.sizeOf(context).width;
    double cum = 0;
    int first = _pageImages.length - 1;
    for (int i = 0; i < _pageImages.length; i++) {
      final double h = _pageHeight(i, width);
      if (offset < cum + h) {
        first = i;
        break;
      }
      cum += h;
    }
    if (first != _page) _onPageSettled(first, fromScroll: true);
    if (_srcTitle != null && _srcChapter != null) {
      mangaPrefetcher.reportProgress(_session,
          title: _srcTitle!,
          chapter: _srcChapter!,
          pageIndex: _page,
          pageCount: _pageImages.length,
          scrollOffset: offset);
    }
  }

  void _toggleMode() {
    setState(() {
      _vertical = !_vertical;
      _zoomController.value = Matrix4.identity();
      _vZoomController.value = Matrix4.identity();
      _zoomed = false;
      _vZoomed = false;
      if (!_vertical) {
        _controller?.dispose();
        _controller = PageController(initialPage: _page);
      }
    });
    setPref('mangaReaderMode', _vertical ? 'vertical' : 'page');
    if (_vertical) {
      _scrollOffset = 0;
      _scrollRestored = false;
      _restoreScroll();
    }
    _prefetchWindow(_page);
    if (_srcTitle != null && _srcChapter != null) {
      mangaPrefetcher.reportProgress(_session,
          title: _srcTitle!,
          chapter: _srcChapter!,
          pageIndex: _page,
          pageCount: _pageImages.length,
          scrollOffset: _vertical ? _scrollOffset : 0);
    }
  }

  /// Aspect from the prefetched bytes themselves — never a
  /// second download through DiskImage.
  void _ensureAspect(int i) {
    if (i < 0 || i >= _pageImages.length) return;
    if (_pageAspect.containsKey(i) || !_aspectPending.add(i)) {
      return;
    }
    final Uint8List? bytes = mangaPrefetcher
        .pageBytesIfCached(_pageImages[i], adult: _adultPages);
    if (bytes == null) {
      _aspectPending.remove(i);
      return; // pageReady re-asks when bytes land
    }
    final ImageStream stream =
        MemoryImage(bytes).resolve(const ImageConfiguration());
    late final ImageStreamListener listener;
    listener = ImageStreamListener((ImageInfo info, bool _) {
      stream.removeListener(listener);
      _aspectPending.remove(i);
      final int w = info.image.width;
      final int h = info.image.height;
      if (w > 0 && h > 0 && mounted) {
        setState(() => _pageAspect[i] = w / h);
      }
    }, onError: (Object e, StackTrace? st) {
      stream.removeListener(listener);
      _aspectPending.remove(i);
      _onDecodeError(i);
    });
    stream.addListener(listener);
  }

  /// Corrupt/dead cached page: drop it and fetch fresh once;
  /// the slot shows the cover skeleton meanwhile, tap retries.
  void _onDecodeError(int i) {
    if (i < 0 || i >= _pageImages.length) return;
    if (!_decodeRetry.add(i)) return;
    mangaPrefetcher.invalidatePage(_pageImages[i]);
    mangaPrefetcher
        .fetchPage(_pageImages[i],
            priority: pf.MangaFetchPriority.visible,
            session: _session,
            adult: _adultPages,
            forceRetry: true)
        .then((Uint8List? bytes) {
      if (mounted && bytes != null) {
        _ensureAspect(i);
        setState(() {});
      }
    });
  }

  void _retryPage(int i) {
    if (i < 0 || i >= _pageImages.length || _blocked) return;
    _decodeRetry.remove(i);
    mangaPrefetcher.fetchPage(_pageImages[i],
        priority: pf.MangaFetchPriority.visible,
        session: _session,
        adult: _adultPages,
        forceRetry: true);
  }

  /// ONE TAP: Groq vision (via Worker /manga-ocr) reads every
  /// text region on the current page; the original rect is
  /// covered in place and the Bangla renders there. Tap again
  /// to hide. A tap after a failed/empty attempt is a RETRY:
  /// forceRefresh bypasses every cache layer (a false-empty
  /// must never be served forever) and priority jumps the
  /// one-tap ahead of queued prefetch translations.
  Future<void> _translateBubble() async {
    if (_translating) return;
    if (_bubbles.isNotEmpty && _translatedPage == _page) {
      setState(() {
        _bubbles = const <MangaBubbleBox>[];
        _inpaintBg = const <Color?>[];
        _translatedPage = -1;
        _showOriginal = false;
        _translateNote = '';
      });
      return;
    }
    if (_pageImages.isEmpty ||
        _page < 0 ||
        _page >= _pageImages.length ||
        _blocked) {
      return;
    }
    final bool retry = _translateFailedPage == _page;
    setState(() {
      _translating = true;
      _translateNote = '';
    });
    try {
      await _translateBubbleInner(forceRefresh: retry);
    } finally {
      if (mounted) setState(() => _translating = false);
    }
  }

  Future<void> _translateBubbleInner(
      {required bool forceRefresh}) async {
    final int page = _page;
    final src.MangaPageImage image = _pageImages[page];
    _ensureAspect(page);
    try {
      final MangaPageTranslation result =
          await mangaTranslator.translatePage(
        imageUrl: image.url,
        isAdult:
            widget.adult || _adultPages || mangaItemNeedsGate(_manga),
        referer: image.headers['Referer'] ??
            image.headers['referer'] ??
            (_srcChapter?.url ?? ''),
        manga: _manga.title,
        chapter: widget.chapter.label,
        page: page,
        forceRefresh: forceRefresh,
        priority: true,
      );
      if (_blocked) return;
      if (!mounted || _page != page) return;
      setState(() {
        _bubbles = result.bubbles;
        _inpaintBg = <Color?>[
          for (final MangaBubbleBox b in result.bubbles)
            b.bgColorArgb == null ? null : Color(b.bgColorArgb!),
        ];
        _translatedPage = page;
        _showOriginal = false;
        // Empty result: next tap retries with forceRefresh.
        _translateFailedPage =
            result.bubbles.isEmpty ? page : -1;
        _translateNote = result.bubbles.isEmpty
            ? 'No text found on this page. Tap translate to retry.'
            : '';
      });
      _sampleInpaintBg(page, result.bubbles);
    } on MangaTranslateException catch (e) {
      if (!mounted || _page != page) return;
      setState(() {
        _bubbles = const <MangaBubbleBox>[];
        _inpaintBg = const <Color?>[];
        _translatedPage = -1;
        _translateFailedPage = page;
        _translateNote = switch (e.error) {
          MangaTranslateError.rateLimited => e.retryAfterSec > 0
              ? 'Too many pages at once. Try again in '
                  '${e.retryAfterSec}s.'
              : 'Too many pages at once. Try again in a moment.',
          MangaTranslateError.modelRefused =>
            'The translator could not read this page. Tap to retry.',
          MangaTranslateError.notConfigured =>
            'Translate is not switched on yet.',
          MangaTranslateError.imageFetchFailed ||
          MangaTranslateError.invalidImageUrl =>
            'This page image could not be sent for translation. '
                'Tap to retry.',
          MangaTranslateError.imageTooLarge =>
            'This page image is too large to translate.',
          MangaTranslateError.adultGateClosed => '',
          MangaTranslateError.badResponse ||
          MangaTranslateError.network =>
            'Translation failed. Check internet and tap again.',
        };
      });
    }
  }

  /// Lane G inpaint: cover the ORIGINAL text rect flat with the
  /// sampled page background (white-out only until/unless sampling
  /// lands) and render the Bangla directly in that same place.
  /// No bubble, no pill, no border, no shadow, no corner radius —
  /// Ruposh: "bubble লাগবে না, background-এর লেখা মুছে translated
  /// লেখা ওখানে বসবে". Tap toggles the untouched original page:
  /// cover and Bangla both vanish, only the tap target remains.
  Widget _inpaintBox(
      MangaBubbleBox b, int index, double pageW, double pageH) {
    final ({double left, double top, double width, double height}) r =
        b.rectFor(pageW, pageH);
    if (_showOriginal) {
      return Positioned(
        left: r.left,
        top: r.top,
        width: r.width,
        height: r.height,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => setState(() => _showOriginal = false),
          child: const SizedBox.expand(),
        ),
      );
    }
    // Cover a hair beyond the model rect: glyph anti-alias edges
    // and descenders the box clipped must be erased too, or a
    // ghost of the original text shows around the Bangla.
    double left = r.left - (r.width * 0.04 + 1.5);
    double top = r.top - (r.height * 0.04 + 1.5);
    double right = r.left + r.width + (r.width * 0.04 + 1.5);
    double bottom = r.top + r.height + (r.height * 0.04 + 1.5);
    if (left < 0) left = 0;
    if (top < 0) top = 0;
    if (right > pageW) right = pageW;
    if (bottom > pageH) bottom = pageH;
    double width = right - left;
    final double height = bottom - top;
    // Vertical printed text (Japanese tategaki): Bangla stays
    // horizontal — vertical glyph stacking breaks conjuncts. Same
    // centre, cover widened so wrapped Bangla fits readably; this
    // erases a little more background beside the column (layout
    // not final, Ruposh to judge on phone).
    final bool vertical = b.vertical || r.height > r.width * 1.9;
    if (vertical && width < pageW * 0.34) {
      final double cx = left + width / 2;
      width = pageW * 0.34;
      left = cx - width / 2;
      if (left < 0) left = 0;
      if (left + width > pageW) left = pageW - width;
    }
    final Color cover =
        (index < _inpaintBg.length ? _inpaintBg[index] : null) ??
            Colors.white;
    Color ink = b.textColorArgb != null
        ? Color(b.textColorArgb!)
        : (cover.computeLuminance() > 0.55
            ? Colors.black
            : Colors.white);
    // A model ink hint that matches the sampled cover would paint
    // invisible Bangla; contrast wins over the hint.
    if ((ink.computeLuminance() - cover.computeLuminance()).abs() <
        0.3) {
      ink = cover.computeLuminance() > 0.55
          ? Colors.black
          : Colors.white;
    }
    final double pad = (width * 0.04).clamp(2.0, 8.0).toDouble();
    final double fontSize =
        _fitFontSize(b.translated, width - pad * 2, height - pad);
    return Positioned(
      left: left,
      top: top,
      width: width,
      height: height,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _showOriginal = true),
        // Flat cover only: ColoredBox has no radius/border/shadow.
        child: ColoredBox(
          color: cover,
          child: Padding(
            padding:
                EdgeInsets.symmetric(horizontal: pad, vertical: pad / 2),
            child: Center(
              child: Text(
                b.translated,
                textAlign: TextAlign.center,
                style: TextStyle(
                    color: ink,
                    fontSize: fontSize,
                    height: 1.15,
                    fontWeight: FontWeight.w600),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Largest font size (6..42) whose wrapped layout fits the rect,
  /// by TextPainter binary search. Bangla usually runs longer than
  /// the printed text, so size — never position — gives way first.
  double _fitFontSize(String text, double maxW, double maxH) {
    if (maxW <= 4 || maxH <= 4) return 6;
    final String key = '$text|${maxW.round()}|${maxH.round()}';
    final double? hit = _fitCache[key];
    if (hit != null) return hit;
    bool fits(double fs) {
      final TextPainter tp = TextPainter(
        text: TextSpan(
            text: text,
            style: TextStyle(
                fontSize: fs,
                height: 1.15,
                fontWeight: FontWeight.w600)),
        textAlign: TextAlign.center,
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: maxW);
      final bool ok = tp.width <= maxW + 0.5 && tp.height <= maxH + 0.5;
      tp.dispose();
      return ok;
    }

    double lo = 6;
    double hi = (maxH * 0.9).clamp(10.0, 42.0).toDouble();
    if (fits(lo)) {
      while (hi - lo > 0.5) {
        final double mid = (lo + hi) / 2;
        if (fits(mid)) {
          lo = mid;
        } else {
          hi = mid;
        }
      }
    }
    // Even 6px overflows a tiny rect: keep 6 (readable floor);
    // the text may spill a hair rather than shrink to nothing.
    if (_fitCache.length > 300) _fitCache.clear();
    _fitCache[key] = lo;
    return lo;
  }

  /// Sample each rect's page background from the prefetched
  /// bytes (decoded at sampling width only — the painted page
  /// stays full quality). Median of the rings just inside +
  /// outside the rect. Failure leaves white-out/model hint.
  void _sampleInpaintBg(int page, List<MangaBubbleBox> boxes) {
    if (boxes.isEmpty || page >= _pageImages.length) return;
    final Uint8List? bytes = mangaPrefetcher
        .pageBytesIfCached(_pageImages[page], adult: _adultPages);
    if (bytes == null) return;
    final ImageStream stream = ResizeImage(
      MemoryImage(bytes),
      width: 720,
    ).resolve(const ImageConfiguration());
    late final ImageStreamListener listener;
    listener = ImageStreamListener((ImageInfo info, bool _) async {
      stream.removeListener(listener);
      try {
        final ByteData? data = await info.image
            .toByteData(format: ui.ImageByteFormat.rawRgba);
        if (data == null || !mounted) return;
        if (_translatedPage != page || !identical(_bubbles, boxes)) {
          return;
        }
        final int iw = info.image.width;
        final int ih = info.image.height;
        if (iw <= 0 || ih <= 0) return;
        final List<Color?> sampled = <Color?>[
          for (int i = 0; i < boxes.length; i++)
            _sampleRectBg(data, iw, ih, boxes[i]) ??
                (i < _inpaintBg.length ? _inpaintBg[i] : null),
        ];
        if (!mounted ||
            _translatedPage != page ||
            !identical(_bubbles, boxes)) {
          return;
        }
        setState(() => _inpaintBg = sampled);
      } catch (_) {}
    }, onError: (Object e, StackTrace? st) {
      stream.removeListener(listener);
    });
    stream.addListener(listener);
  }

  /// Median background colour around one normalized rect, or null
  /// when too few opaque pixels could be sampled.
  Color? _sampleRectBg(
      ByteData data, int iw, int ih, MangaBubbleBox b) {
    final List<int> rs = <int>[];
    final List<int> gs = <int>[];
    final List<int> bs = <int>[];
    void px(double nx, double ny) {
      final int x = (nx * iw).floor().clamp(0, iw - 1).toInt();
      final int y = (ny * ih).floor().clamp(0, ih - 1).toInt();
      final int o = (y * iw + x) * 4;
      if (o + 3 >= data.lengthInBytes) return;
      if (data.getUint8(o + 3) < 128) return; // transparent: no bg
      rs.add(data.getUint8(o));
      gs.add(data.getUint8(o + 1));
      bs.add(data.getUint8(o + 2));
    }

    final double ix = b.w * 0.04 + 0.002; // ring just inside
    final double iy = b.h * 0.04 + 0.002;
    final double ox = b.w * 0.03 + 0.003; // ring just outside
    final double oy = b.h * 0.03 + 0.003;
    const int steps = 24;
    for (int i = 0; i <= steps; i++) {
      final double fx = b.x + b.w * i / steps;
      final double fy = b.y + b.h * i / steps;
      px(fx, b.y + iy);
      px(fx, b.y + b.h - iy);
      px(b.x + ix, fy);
      px(b.x + b.w - ix, fy);
      px(fx, b.y - oy);
      px(fx, b.y + b.h + oy);
      px(b.x - ox, fy);
      px(b.x + b.w + ox, fy);
    }
    if (rs.length < 12) return null;
    int med(List<int> v) {
      v.sort();
      return v[v.length ~/ 2];
    }

    return Color.fromARGB(255, med(rs), med(gs), med(bs));
  }

  /// Nearest chapter with a higher (dir=1) / lower (dir=-1)
  /// number; null when unknown or at the end, so the button
  /// disables instead of guessing a direction.
  MangaChapter? _adjacentChapter(int dir) {
    final double? cur = src.mangaChapterNumber(widget.chapter.label);
    if (cur == null) return null;
    MangaChapter? best;
    double? bestNum;
    for (final MangaChapter c in widget.chapters) {
      if (c.id == widget.chapter.id && c.url == widget.chapter.url) {
        continue;
      }
      final double? n = src.mangaChapterNumber(c.label);
      if (n == null || (dir > 0 ? n <= cur : n >= cur)) continue;
      if (bestNum == null || (dir > 0 ? n < bestNum : n > bestNum)) {
        best = c;
        bestNum = n;
      }
    }
    return best;
  }

  /// Download every loaded page through the native download
  /// engine (Download/Onair), oldest page first. Honest count.
  Future<void> _downloadChapter() async {
    if (_downloading || _pageImages.isEmpty || _blocked) return;
    setState(() => _downloading = true);
    int ok = 0;
    try {
      for (int i = 0; i < _pageImages.length; i++) {
        final String url = _pageImages[i].url;
        final String path = Uri.tryParse(url)?.path ?? '';
        final String ext = path.contains('.')
            ? path.split('.').last.toLowerCase()
            : 'jpg';
        final Map r = await dlAdd(
            url,
            '${_manga.title} ${widget.chapter.label} '
            'p${(i + 1).toString().padLeft(3, '0')}',
            ext.length <= 5 ? ext : 'jpg',
            referer: _pageImages[i].headers['Referer'] ??
                (_srcChapter?.url ?? ''));
        if (r['ok'] == true) ok++;
      }
    } finally {
      if (mounted) setState(() => _downloading = false);
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(ok == 0
            ? 'Download did not start'
            : 'Download started: $ok/${_pageImages.length} pages')));
  }

  void _openChapter(MangaChapter c) {
    if (_blocked) return;
    mangaFlushProgress();
    Navigator.of(context).pushReplacement(MaterialPageRoute<void>(
        builder: (_) => MangaReaderScreen(
            manga: _manga,
            chapter: c,
            chapters: widget.chapters,
            adult: widget.adult)));
  }

  /// Cover skeleton: the title cover (already on screen from
  /// detail, already disk-cached) + chapter name. This is the
  /// ONLY resolving placeholder in the reader.
  Widget _coverSkeleton() {
    final Widget cover = _manga.cover.isEmpty
        ? ColoredBox(
            color: Theme.of(context)
                .colorScheme
                .surfaceContainerHighest,
            child: const Center(child: Icon(Icons.menu_book)),
          )
        : CachedImage(_manga.cover,
            headers: mangaImageHeaders(_manga),
            fit: BoxFit.cover,
            width: double.infinity,
            height: double.infinity,
            cacheWidth: 360,
            errorBuilder:
                (BuildContext c, Object e, StackTrace? s) =>
                    ColoredBox(
                      color: Theme.of(context)
                          .colorScheme
                          .surfaceContainerHighest,
                      child: const Center(
                          child: Icon(Icons.menu_book)),
                    ));
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        cover,
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: Container(
            color: Colors.black54,
            padding: const EdgeInsets.symmetric(
                horizontal: 12, vertical: 8),
            child: Text(
              '${_manga.title} · ${widget.chapter.label}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white),
            ),
          ),
        ),
      ],
    );
  }

  /// One page slot: prefetched bytes at full quality (no
  /// cacheWidth cap — zoom must stay sharp), cover skeleton
  /// until bytes land, inpaint overlay aligned by aspect.
  Widget _pageSlot(int i, {required bool vertical}) {
    final src.MangaPageImage page = _pageImages[i];
    final Uint8List? bytes =
        mangaPrefetcher.pageBytesIfCached(page, adult: _adultPages);
    if (bytes == null) {
      final Widget skeleton = GestureDetector(
        onTap: () => _retryPage(i),
        child: _coverSkeleton(),
      );
      return vertical
          ? AspectRatio(
              aspectRatio: _pageAspect[i] ?? 0.66, child: skeleton)
          : skeleton;
    }
    Widget pageImage = Image.memory(
      bytes,
      fit: vertical ? BoxFit.fitWidth : BoxFit.contain,
      width: vertical ? double.infinity : null,
      gaplessPlayback: true,
      errorBuilder: (BuildContext c, Object e, StackTrace? s) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _onDecodeError(i);
        });
        return _coverSkeleton();
      },
    );
    if (_enhance) {
      // Contrast 1.18 + saturation 1.25 + slight lift: a real
      // per-pixel matrix over the original bytes (no re-encode,
      // no fake upscale claim).
      const double c = 1.18;
      const double sat = 1.25;
      const double lr = 0.2126, lg = 0.7152, lb = 0.0722;
      pageImage = ColorFiltered(
        colorFilter: ColorFilter.matrix(<double>[
          c * (lr + (1 - lr) * sat), c * (lg - lg * sat),
          c * (lb - lb * sat), 0, -18,
          c * (lr - lr * sat), c * (lg + (1 - lg) * sat),
          c * (lb - lb * sat), 0, -18,
          c * (lr - lr * sat), c * (lg - lg * sat),
          c * (lb + (1 - lb) * sat), 0, -18,
          0, 0, 0, 1, 0,
        ]),
        child: pageImage,
      );
    }
    final bool showBoxes =
        i == _page && _translatedPage == i && _bubbles.isNotEmpty;
    final double? aspect = _pageAspect[i];
    if (!showBoxes || aspect == null) {
      if (!vertical) return pageImage;
      return aspect == null
          ? pageImage
          : AspectRatio(aspectRatio: aspect, child: pageImage);
    }
    return LayoutBuilder(
        builder: (BuildContext c, BoxConstraints box) {
      double w = box.maxWidth;
      double h = w / aspect;
      if (!vertical && h > box.maxHeight) {
        h = box.maxHeight;
        w = h * aspect;
      }
      return Center(
        child: SizedBox(
          width: w,
          height: h,
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              pageImage,
              for (int b = 0; b < _bubbles.length; b++)
                _inpaintBox(_bubbles[b], b, w, h),
            ],
          ),
        ),
      );
    });
  }

  void _doubleTapZoom(
      TransformationController controller, bool zoomed,
      void Function(bool) setZoomed) {
    if (zoomed) {
      controller.value = Matrix4.identity();
      setZoomed(false);
    } else {
      const double scale = 2.5;
      controller.value = Matrix4.identity()
        ..translate(_doubleTapAt.dx * (1 - scale),
            _doubleTapAt.dy * (1 - scale))
        ..scale(scale);
      setZoomed(true);
    }
  }

  Widget _pageReader() {
    return PageView.builder(
      controller: _controller,
      physics: _zoomed
          ? const NeverScrollableScrollPhysics()
          : const PageScrollPhysics(),
      itemCount: _pageImages.length,
      onPageChanged: (int i) => _onPageSettled(i),
      itemBuilder: (BuildContext context, int i) {
        return GestureDetector(
          onDoubleTapDown: (TapDownDetails d) =>
              _doubleTapAt = d.localPosition,
          onDoubleTap: () => _doubleTapZoom(_zoomController,
              _zoomed, (bool v) => setState(() => _zoomed = v)),
          child: InteractiveViewer(
            transformationController: _zoomController,
            minScale: 1,
            maxScale: 4,
            panEnabled: _zoomed,
            onInteractionEnd: (_) {
              final bool z =
                  _zoomController.value.getMaxScaleOnAxis() > 1.01;
              if (z != _zoomed) setState(() => _zoomed = z);
            },
            child: _pageSlot(i, vertical: false),
          ),
        );
      },
    );
  }

  Widget _verticalReader() {
    return GestureDetector(
      onDoubleTapDown: (TapDownDetails d) =>
          _doubleTapAt = d.localPosition,
      onDoubleTap: () => _doubleTapZoom(_vZoomController,
          _vZoomed, (bool v) => setState(() => _vZoomed = v)),
      child: InteractiveViewer(
        transformationController: _vZoomController,
        minScale: 1,
        maxScale: 4,
        panEnabled: _vZoomed,
        onInteractionEnd: (_) {
          final bool z =
              _vZoomController.value.getMaxScaleOnAxis() > 1.01;
          if (z != _vZoomed) setState(() => _vZoomed = z);
        },
        child: NotificationListener<UserScrollNotification>(
          onNotification: (UserScrollNotification n) {
            _restoringScroll = false;
            return false;
          },
          child: ListView.builder(
          controller: _scrollController,
          physics: _vZoomed
              ? const NeverScrollableScrollPhysics()
              : const ClampingScrollPhysics(),
          itemCount: _pageImages.length,
          itemBuilder: (BuildContext context, int i) =>
              _pageSlot(i, vertical: true),
          ),
        ),
      ),
    );
  }


  void _jumpToPage(int i) {
    if (_pageImages.isEmpty) return;
    final int target = i.clamp(0, _pageImages.length - 1);
    if (_vertical) {
      if (_scrollController.hasClients) {
        final double w = MediaQuery.sizeOf(context).width;
        _scrollController.jumpTo(_offsetForPage(target, w).clamp(
            0, _scrollController.position.maxScrollExtent));
      }
      _onPageSettled(target, fromScroll: true);
    } else {
      _controller?.jumpToPage(target);
    }
  }

  void _readerSettings() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: _edCard,
      builder: (BuildContext c) => StatefulBuilder(
        builder: (BuildContext c, StateSetter setSheet) => Padding(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 28),
          child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text('READER SETTINGS', style: _edHead(18)),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Quality enhancer',
                      style: TextStyle(color: Colors.white)),
                  subtitle: const Text(
                      'Contrast + colour lift on full-quality pages',
                      style: TextStyle(color: _edMuted, fontSize: 12)),
                  value: _enhance,
                  activeColor: _edRed,
                  onChanged: (bool v) {
                    setSheet(() {});
                    setState(() => _enhance = v);
                    setPref('mangaEnhance', v ? '1' : '0');
                  },
                ),
                const Text('Brightness',
                    style: TextStyle(color: Colors.white)),
                Slider(
                  value: _brightness,
                  min: 0.35,
                  max: 1.0,
                  activeColor: _edRed,
                  onChanged: (double v) {
                    setSheet(() {});
                    setState(() => _brightness = v);
                  },
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Vertical reading',
                      style: TextStyle(color: Colors.white)),
                  value: _vertical,
                  activeColor: _edRed,
                  onChanged: (_) {
                    setSheet(() {});
                    _toggleMode();
                  },
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.translate,
                      color: Colors.white),
                  title: const Text('Translate page to Bangla',
                      style: TextStyle(color: Colors.white)),
                  onTap: () {
                    Navigator.of(c).pop();
                    _translateBubble();
                  },
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.download,
                      color: Colors.white),
                  title: const Text('Download chapter',
                      style: TextStyle(color: Colors.white)),
                  onTap: () {
                    Navigator.of(c).pop();
                    _downloadChapter();
                  },
                ),
              ]),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_blocked) {
      return const Scaffold(
          backgroundColor: _edBg,
          body: Center(
              child: Text('18+ is OFF',
                  style: TextStyle(color: Colors.white))));
    }
    final MangaChapter? prevChapter = _adjacentChapter(-1);
    final MangaChapter? nextChapter = _adjacentChapter(1);
    final String actualName =
        mangaSiteById(_actualSourceId)?.name ?? _actualSourceId;
    Widget pill(String label, VoidCallback? onTap,
        {bool current = false}) {
      return GestureDetector(
        onTap: onTap,
        child: Container(
          padding:
              const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: current ? Colors.white24 : _edCard,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: Colors.white24),
          ),
          child: Text(label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  color: onTap == null && !current
                      ? _edMuted
                      : Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.w800)),
        ),
      );
    }

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(_manga.title.toUpperCase(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w900)),
              Text(
                  '${widget.chapter.label.toUpperCase()} // PAGE ${_page + 1}/${_pageImages.length}',
                  style: const TextStyle(
                      color: _edMuted, fontSize: 10, letterSpacing: 1)),
            ]),
        actions: <Widget>[
          IconButton(
            tooltip: 'Bookmark this page',
            icon: Icon(_bookmarked
                ? Icons.bookmark
                : Icons.bookmark_border),
            onPressed: () {
              mangaLibrarySave(
                  _manga, widget.chapter, _page, widget.adult);
              setState(() => _bookmarked = true);
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                  content: Text('Bookmarked — Continue Reading-এ পাবে')));
            },
          ),
          IconButton(
            tooltip: 'Translate to Bangla',
            icon: const Icon(Icons.translate),
            onPressed: _translating ? null : _translateBubble,
          ),
          IconButton(
            tooltip: 'Reader settings',
            icon: const Icon(Icons.settings),
            onPressed: _readerSettings,
          ),
        ],
      ),
      body: _busy && _pageImages.isEmpty
          ? _coverSkeleton()
          : _pageImages.isEmpty
              ? Center(
                  child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                      Padding(
                        padding:
                            const EdgeInsets.symmetric(horizontal: 24),
                        child: Text(
                            _error.isEmpty
                                ? 'Pages could not be loaded'
                                : _error,
                            textAlign: TextAlign.center,
                            style:
                                const TextStyle(color: Colors.white)),
                      ),
                      TextButton(
                          onPressed: () => _load(retry: true),
                          child: const Text('Try again')),
                    ]))
              : Stack(
                  children: <Widget>[
                    Positioned.fill(
                      child: _vertical
                          ? _verticalReader()
                          : _pageReader(),
                    ),
                    if (_brightness < 1.0)
                      Positioned.fill(
                        child: IgnorePointer(
                          child: ColoredBox(
                              color: Colors.black
                                  .withOpacity(1.0 - _brightness)),
                        ),
                      ),
                    if (_translateNote.isNotEmpty)
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 118,
                        child: Container(
                          color: Colors.black87,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 8),
                          child: Text(_translateNote,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                  color: Colors.white)),
                        ),
                      ),
                    Positioned(
                      left: 10,
                      right: 10,
                      bottom: 12,
                      child: Container(
                        padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
                        decoration: BoxDecoration(
                          color: const Color(0xE6141416),
                          borderRadius: BorderRadius.circular(22),
                          border: Border.all(color: Colors.white12),
                        ),
                        child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Row(children: <Widget>[
                                pill(
                                    prevChapter == null
                                        ? '‹ PREV'
                                        : '‹ ${prevChapter.label.toUpperCase()}',
                                    prevChapter == null
                                        ? null
                                        : () =>
                                            _openChapter(prevChapter)),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: pill(
                                      widget.chapter.label
                                          .toUpperCase(),
                                      null,
                                      current: true),
                                ),
                                const SizedBox(width: 8),
                                pill(
                                    nextChapter == null
                                        ? 'NEXT ›'
                                        : '${nextChapter.label.toUpperCase()} ›',
                                    nextChapter == null
                                        ? null
                                        : () =>
                                            _openChapter(nextChapter)),
                              ]),
                              Row(children: <Widget>[
                                Text(
                                    '${_page + 1} / ${_pageImages.length}',
                                    style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w800)),
                                Expanded(
                                  child: SliderTheme(
                                    data: SliderTheme.of(context)
                                        .copyWith(
                                      trackHeight: 2.5,
                                      thumbShape:
                                          const RoundSliderThumbShape(
                                              enabledThumbRadius: 6),
                                    ),
                                    child: Slider(
                                      value: _page.toDouble(),
                                      min: 0,
                                      max: (_pageImages.length - 1)
                                          .toDouble(),
                                      activeColor: _edRed,
                                      inactiveColor: Colors.white24,
                                      onChanged: (double v) =>
                                          _jumpToPage(v.round()),
                                    ),
                                  ),
                                ),
                                IconButton(
                                  tooltip: 'Brightness',
                                  icon: const Icon(
                                      Icons.brightness_6,
                                      color: Colors.white,
                                      size: 19),
                                  onPressed: _readerSettings,
                                ),
                                if (actualName.isNotEmpty &&
                                    _actualSourceId != _manga.siteId)
                                  Text(actualName,
                                      style: const TextStyle(
                                          color: _edMuted,
                                          fontSize: 11)),
                                TextButton.icon(
                                  onPressed: _toggleMode,
                                  icon: Icon(
                                      _vertical
                                          ? Icons.swap_vert
                                          : Icons.view_carousel,
                                      size: 16,
                                      color: Colors.white),
                                  label: Text(
                                      _vertical ? 'VERTICAL' : 'PAGE',
                                      style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 11,
                                          fontWeight: FontWeight.w900)),
                                ),
                              ]),
                            ]),
                      ),
                    ),
                  ],
                ),
    );
  }
}
