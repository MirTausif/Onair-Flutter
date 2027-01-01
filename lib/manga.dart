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
import 'voice_input.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show ByteData, BytesBuilder, Uint8List;
import 'dart:ui' as ui
    show ImageByteFormat, instantiateImageCodec;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show Clipboard, ClipboardData, SystemChrome, SystemUiMode,
        SystemUiOverlay, SystemUiOverlayStyle;

import 'adult.dart' show AdultGate;
import 'adult_fetch.dart';
import 'bridge.dart';
import 'i18n.dart' show language;
import 'anime_characters.dart' show AnimeCharacter, AnimeCharacterService;
import 'manga_categories.dart';
import 'manga_characters.dart';
import 'manga_font.dart';
import 'nav_logos.dart' show mangaWordmarkPng;
import 'manga_modes.dart';
import 'manga_prefetch.dart' as pf;
import 'manga_registry.dart' as reg;
import 'manga_sources.dart' as src;
import 'manga_translate.dart';
import 'theme.dart'
    show
        GlassMenuButton,
        GlassMenuItem,
        LiquidGlass,
        gridCols,
        pushOnce,
        showGlassMenuSheet;

/// UI-language string (Ruposh 2026-12-28): English selected =
/// English only, Bangla/Japanese = whole string in that language.
String _mt(String en, String bn, String ja) =>
    language.value == 'bn' ? bn : language.value == 'ja' ? ja : en;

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
    for (final src.MangaSourceDef d in <src.MangaSourceDef>[
      ...reg.mangaRegistrySeed,
      ...reg.mangaAdultTop10Seed,
      ...reg.mangaAdultExtraSeed,
    ]) {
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

/// Mixed-feed dedupe key: same work from many websites is one
/// card. Unicode letters/numbers — the old [^a-z0-9] strip made
/// every Japanese/Thai title key '' and the feed dropped them
/// all (and accented titles collided). No-letter titles fall
/// back to site+id, never a shared ''.
final Map<String, String> _titleKeyMemo = <String, String>{};
final RegExp _titleKeyStrip = RegExp(r'[^\p{L}\p{N}]', unicode: true);

String mangaNormTitleKey(String title) {
  if (_titleKeyMemo.length > 20000) _titleKeyMemo.clear();
  return _titleKeyMemo[title] ??=
      title.toLowerCase().replaceAll(_titleKeyStrip, '');
}

String mangaItemDedupeKey(MangaItem item) {
  final String key = mangaNormTitleKey(item.title);
  return key.isEmpty ? 'id:${item.siteId}:${item.id}' : key;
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
    pf.MangaCancelToken? token,
    pf.MangaBytesProgress? onBytes}) async {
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

/// Transport for registry adapters (seated Madara/Themesia +
/// adult top-10): same native-first fetch the UI sources use. A
/// challenge answer maps to 403 so health records blocked, never
/// dead. POST bodies are really POSTed (nativeHttpText method) —
/// ignoring postBody turned Madara's ajax/chapters POST into a
/// GET and AJAX chapter lists came back empty.
Future<src.MangaHttpResult> _mangaRegistryFetch(Uri url,
    {Map<String, String> headers = const <String, String>{},
    String? postBody}) async {
  if (postBody != null) {
    final Map<dynamic, dynamic>? r = await nativeHttpText(
        url.toString(),
        method: 'POST',
        body: postBody,
        headers: headers,
        timeoutSec: 20);
    if (r == null) return const src.MangaHttpResult(0, '');
    final String body = '${r['body'] ?? ''}';
    final int status = r['status'] is num ? (r['status'] as num).toInt() : 0;
    if (_isChallenge(body)) {
      return src.MangaHttpResult(403, '', finalUrl: '${r['url'] ?? url}');
    }
    return src.MangaHttpResult(status, body,
        finalUrl: '${r['url'] ?? url}');
  }
  final AdultFetchResult r = await adultGet(url.toString(),
      timeoutSec: 20, headers: headers);
  if (_isChallenge(r.body)) {
    return src.MangaHttpResult(403, '', finalUrl: r.url);
  }
  return src.MangaHttpResult(r.status, r.body, finalUrl: r.url);
}

/// Registry def for a siteId (321 seed + adult top-10), or null
/// for chip sources / unknown ids.
src.MangaSourceDef? mangaRegistryDefById(String siteId) {
  for (final src.MangaSourceDef d in <src.MangaSourceDef>[
    ...reg.mangaRegistrySeed,
    ...reg.mangaAdultTop10Seed,
      ...reg.mangaAdultExtraSeed,
  ]) {
    if (d.id == siteId) return d;
  }
  return null;
}

/// Seated/wired adapter for a registry siteId, else null.
/// `unknown` engine defs return null here (mangaAdapterFor):
/// unproven hosts are never searched or shown as working.
src.MangaAdapter? mangaRegistryAdapterById(String siteId) {
  final src.MangaSourceDef? def = mangaRegistryDefById(siteId);
  if (def == null || def.infra) return null;
  // A host seated by probeUnknown (persisted engine) must open
  // detail/chapter/pages with that engine, not its seed
  // `unknown` — otherwise probed adult hosts browse but a tap
  // finds no adapter.
  final src.MangaEngine seated = _mangaSeatedEngines[def.id] ?? def.engine;
  final src.MangaSourceDef effective = seated == def.engine
      ? def
      : src.MangaSourceDef(
          id: def.id,
          name: def.name,
          baseUrl: def.baseUrl,
          engine: seated,
          candidateEngine: def.candidateEngine,
          adultClass: def.adultClass,
          language: def.language,
          oneSeries: def.oneSeries,
        );
  return src.mangaAdapterFor(effective, _mangaRegistryFetch,
      adultAllowed: mangaAdultAllowed);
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
/// A seated registry title drives its own adapter; an unknown
/// siteId with a real URL drives the generic parser on THAT
/// host. The old `?? mangaSites.first` sent every seated Madara
/// title to MangaDex: pages() called the at-home API with a
/// foreign chapter id, always empty, so seated titles only
/// ever read via slow cross-source fallback (or not at all).
src.MangaAdapter mangaPrimaryAdapter(
    MangaItem item, List<MangaChapter> chapters,
    {required bool adultScreen}) {
  final src.MangaAdapter? seated = mangaRegistryAdapterById(item.siteId);
  if (seated != null) return seated;
  AdultSite? site = mangaSiteById(item.siteId);
  if (site == null) {
    final Uri? u = Uri.tryParse(item.url);
    site = AdultSite(
        item.siteId,
        item.source,
        (u != null && u.host.isNotEmpty)
            ? '${u.scheme}://${u.host}'
            : mangaSites.first.base,
        '',
        'manga');
  }
  final _MangaUiAdapter a = _MangaUiAdapter(
      site: site, adultScreen: adultScreen, primaryItem: item);
  a.register(item, chapters);
  return a;
}

/// Chapter list from whichever website the card came from.
/// Seated registry adapter first (Madara AJAX POST chapter
/// lists, /chap-N/ slugs — the generic anchor parser returned
/// 0-2 chapters for Mangasushi/ManhuaHot/ManhwaReads live),
/// generic native parse as fallback.
Future<MangaDetailData> mangaItemDetail(MangaItem item,
    {required bool adult}) async {
  if (item.siteId == 'mangadex') {
    return MangaDetailData(
        await mangaDexChapters(item.id, adult: adult, item: item), '', '');
  }
  final src.MangaAdapter? a = mangaRegistryAdapterById(item.siteId);
  if (a != null) {
    try {
      final src.MangaDetails d = await a
          .details(mangaSrcTitle(item))
          .timeout(const Duration(seconds: 25));
      if (d.chapters.isNotEmpty) {
        return MangaDetailData(
          <MangaChapter>[
            for (final src.MangaChapter c in d.chapters)
              MangaChapter(c.url, c.name, url: c.url),
          ],
          d.description,
          '',
          tags: mangaCanonicalTags(d.genres),
        );
      }
    } catch (_) {}
  }
  return mangaSiteDetail(item, adult: adult);
}

/// Page URLs from the card's own website (registry adapter
/// first, generic native parse as fallback).
Future<List<String>> mangaItemPages(MangaItem item, MangaChapter chapter,
    {required bool adult}) async {
  if (item.siteId == 'mangadex') {
    return mangaDexPages(chapter.id, adult: adult, item: item);
  }
  final src.MangaAdapter? a = mangaRegistryAdapterById(item.siteId);
  if (a != null) {
    try {
      final List<src.MangaPageImage> pages = await a
          .pages(mangaSrcChapter(item, chapter))
          .timeout(const Duration(seconds: 25));
      if (pages.isNotEmpty) {
        return <String>[for (final src.MangaPageImage pg in pages) pg.url];
      }
    } catch (_) {}
  }
  return mangaSitePages(chapter, item, adult: adult);
}

/// Silent-fallback pool, best first: the other chip sources
/// (MangaDex excluded as a fallback target — its external
/// chapters are the usual reason fallback runs, and its feed
/// pagination is slow), then the registry's live-proven Madara
/// seats (Madara/Themesia) + nhentai. Adult/uncertain seats
/// join ONLY on the adult screen
/// with the gate open; a general title in the normal tab can
/// never silently fall back to an adult source.
List<src.MangaAdapter> mangaFallbackAdapters(MangaItem item,
    {required bool adultScreen}) {
  final List<src.MangaAdapter> out = <src.MangaAdapter>[
    for (final AdultSite s in mangaSites)
      if (s.id != item.siteId && s.id != 'mangadex')
        _MangaUiAdapter(site: s, adultScreen: adultScreen),
  ];
  for (final src.MangaSourceDef def in <src.MangaSourceDef>[
    ...reg.mangaRegistrySeed,
    ...reg.mangaAdultTop10Seed,
      ...reg.mangaAdultExtraSeed,
  ]) {
    // Seated engines only (Madara/Themesia proven, nhentai wired
    // adult-only): unknown/generic/MangaDex registry rows never
    // join fallback. The title's own source is not its fallback.
    if (def.id == item.siteId) continue;
    if (def.engine != src.MangaEngine.madara &&
        def.engine != src.MangaEngine.themesia &&
        def.engine != src.MangaEngine.nhentai) {
      continue;
    }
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
    this.createdAt = '',
    this.alternates = const <MangaItem>[],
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
  /// MangaDex createdAt (deep-catalogue cursor past 10k window).
  final String createdAt;

  /// Same title on other websites (dedupe merge: one card, every
  /// source kept, detail SOURCE chips switch website).
  final List<MangaItem> alternates;

  int get sourceCount => 1 + alternates.length;

  MangaItem copyWith({
    String? cover,
    String? description,
    bool? adult,
    String? rating,
    String? format,
    String? origin,
    List<String>? tags,
    String? author,
    double? score,
    String? lastChapter,
    String? status,
    String? createdAt,
    List<MangaItem>? alternates,
  }) =>
      MangaItem(
        id: id,
        title: title,
        cover: cover ?? this.cover,
        description: description ?? this.description,
        source: source,
        url: url,
        siteId: siteId,
        adult: adult ?? this.adult,
        rating: rating ?? this.rating,
        format: format ?? this.format,
        origin: origin ?? this.origin,
        tags: tags ?? this.tags,
        author: author ?? this.author,
        score: score ?? this.score,
        lastChapter: lastChapter ?? this.lastChapter,
        status: status ?? this.status,
        createdAt: createdAt ?? this.createdAt,
        alternates: alternates ?? this.alternates,
      );
}

String mangaTitleKey(String t) => mangaNormTitleKey(t);

/// Merge [incoming] into [base] when they are the same title:
/// richer copy wins the card (MangaDex metadata first), the
/// other copy is kept in alternates — no source is dropped.
MangaItem mangaMergeItem(MangaItem base, MangaItem incoming) {
  final List<MangaItem> all = <MangaItem>[
    base,
    ...base.alternates,
    incoming,
    ...incoming.alternates,
  ];
  final Set<String> seen = <String>{};
  final List<MangaItem> uniq = <MangaItem>[];
  for (final MangaItem i in all) {
    if (seen.add('${i.siteId}|${i.url}|${i.id}')) uniq.add(i);
  }
  int rank(MangaItem i) =>
      (i.siteId == 'mangadex' ? 0 : 10) +
      (i.cover.isEmpty ? 2 : 0) +
      (i.author.isEmpty ? 1 : 0) +
      (i.score <= 0 ? 1 : 0);
  uniq.sort((MangaItem a, MangaItem b) => rank(a) - rank(b));
  MangaItem primary = uniq.first;
  final Set<String> tags = <String>{...primary.tags};
  String cover = primary.cover;
  String author = primary.author;
  String desc = primary.description;
  double score = primary.score;
  for (final MangaItem i in uniq.skip(1)) {
    tags.addAll(i.tags);
    if (cover.isEmpty) cover = i.cover;
    if (author.isEmpty) author = i.author;
    if (desc.isEmpty) desc = i.description;
    if (score <= 0) score = i.score;
  }
  // Adult-leak: worst evidence wins the merged card — a safe
  // primary must never hide an explicit alternate (or rating).
  int ratingRank(String r) => r == 'pornographic'
      ? 3
      : r == 'erotica'
          ? 2
          : r == 'suggestive'
              ? 1
              : 0;
  String worstRating = primary.rating;
  bool anyAdult = primary.adult;
  for (final MangaItem i in uniq) {
    if (i.adult) anyAdult = true;
    if (ratingRank(i.rating) > ratingRank(worstRating)) {
      worstRating = i.rating;
    }
  }
  primary = primary.copyWith(
    adult: anyAdult,
    rating: worstRating,
    cover: cover,
    author: author,
    description: desc,
    score: score,
    tags: tags.toList(),
    alternates: <MangaItem>[
      for (final MangaItem i in uniq.skip(1))
        i.copyWith(alternates: const <MangaItem>[]),
    ],
  );
  return primary;
}

/// Merge a batch into a list by title identity, preserving
/// first-seen order. Returns the new list.
List<MangaItem> mangaMergeInto(
    List<MangaItem> base, Iterable<MangaItem> incoming) {
  final List<MangaItem> out = List<MangaItem>.of(base);
  final Map<String, int> index = <String, int>{
    for (int i = 0; i < out.length; i++) mangaTitleKey(out[i].title): i,
  };
  for (final MangaItem item in incoming) {
    final String key = mangaTitleKey(item.title);
    if (key.isEmpty) continue;
    final int? at = index[key];
    if (at == null) {
      index[key] = out.length;
      out.add(item);
    } else {
      out[at] = mangaMergeItem(out[at], item);
    }
  }
  return out;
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
      '/search?q={p}', 'manga',
      // '/' is a landing page with no catalogue (live 2026-12-28:
      // 0 items); /latest is the SSR listing (24 items, ?page=N).
      browsePath: '/latest'),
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

Future<(List<MangaItem>, int)> mangaDexPage(String query,
    {bool adult = false,
    int offset = 0,
    String tagId = '',
    String createdAtSince = '',
    int limit = 100}) async {
  // Adult screen + gate closed = nothing, never a silent downgrade
  // to safe/suggestive rows seated under an adult query. Normal
  // tab: safe always; suggestive (probable adult) only while the
  // gate is open; erotica/pornographic never (adult screen only).
  if (adult && !mangaAdultAllowed()) return (<MangaItem>[], 0);
  final String ratings = adult
      ? 'contentRating[]=erotica&contentRating[]=pornographic'
      : mangaAdultAllowed()
          ? 'contentRating[]=safe&contentRating[]=suggestive'
          : 'contentRating[]=safe';
  final int safeOffset = offset < 0
      ? 0
      : (offset > 9900 ? 9900 : offset);
  final String order = createdAtSince.isNotEmpty
      ? '&createdAtSince=${Uri.encodeComponent(createdAtSince)}'
          '&order[createdAt]=asc'
      : tagId.isNotEmpty || query.trim().isEmpty
          ? '&order[followedCount]=desc'
          : '';
  final String url = 'https://api.mangadex.org/manga?limit=${limit < 1 ? 1 : (limit > 100 ? 100 : limit)}'
      '&offset=$safeOffset'
      '&includes[]=cover_art&includes[]=author&$ratings'
      '${tagId.isNotEmpty ? '&includedTags[]=${Uri.encodeComponent(tagId)}' : ''}'
      '${query.trim().isEmpty ? '' : '&title=${Uri.encodeComponent(query.trim())}'}'
      '$order';
  final AdultFetchResult r = await adultGet(url, timeoutSec: 15, headers: _mangaDexHeaders);
  // API-only: a challenge/blocked answer is a note, never the
  // mangadex.org verification page.
  if (!r.ok || _isChallenge(r.body) || !r.body.trimLeft().startsWith('{')) {
    mangaLastNote = _blockedNote;
    return (<MangaItem>[], 0);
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
        createdAt: '${attrs['createdAt'] ?? ''}',
      );
      if (!mangaItemMaySeat(item, adultScreen: adult)) continue;
      out.add(item);
    }
    // Gate closed mid-search: gated rows never seat late.
    if (adult && !mangaAdultAllowed()) return (<MangaItem>[], 0);
    final int total = j is Map && j['total'] is num
        ? (j['total'] as num).toInt()
        : out.length;
    return (await _mangaDexScores(out), total);
  } catch (e) {
    debugPrint('MangaDex search failed: $e');
    mangaLastNote = _blockedNote;
    return (<MangaItem>[], 0);
  }
}


class _DexPager {
  int offset = 0;
  String since = '';
  int total = -1;
  bool done = false;
  int _emptyStreak = 0;

  void reset() {
    offset = 0;
    since = '';
    total = -1;
    done = false;
    _emptyStreak = 0;
  }

  Future<List<MangaItem>> next(String query,
      {required bool adult, String tagId = ''}) async {
    if (done) return <MangaItem>[];
    final (List<MangaItem> items, int t) = await mangaDexPage(query,
        adult: adult, offset: offset, tagId: tagId, createdAtSince: since);
    if (t > 0) total = t;
    if (items.isEmpty) {
      // Empty can be a transient block/failure, not the end:
      // retry the same offset on later load-more hits, and
      // only call it exhausted after 3 empty answers.
      if (++_emptyStreak >= 3) done = true;
      return items;
    }
    _emptyStreak = 0;
    offset += 100;
    if (since.isEmpty && total > 0 && offset >= total) done = true;
    if (offset >= 9900 && !done) {
      if (since.isEmpty) {
        // Popular window exhausted: restart as a createdAt-asc
        // sweep from the beginning (merge dedupes the overlap)
        // so every catalogue title is eventually reachable.
        since = '1970-01-01T00:00:00';
        offset = 0;
      } else {
        // Asc sweep window edge: cursor = newest row returned.
        String newest = '';
        for (final MangaItem i in items) {
          if (i.createdAt.compareTo(newest) > 0) newest = i.createdAt;
        }
        if (newest.isNotEmpty && newest != since) {
          since = newest;
          offset = 0;
        } else {
          done = true;
        }
      }
    }
    if (items.length < 100 && since.isEmpty) done = true;
    return items;
  }
}

/// Real MangaDex average scores (statistics endpoint), best
/// effort: failure leaves score 0 and the UI omits stars.
/// MangaItem is immutable, so scored copies replace the rows.

Future<List<MangaItem>> mangaDexSearch(String query,
    {bool adult = false,
    int offset = 0,
    String tagId = '',
    int limit = 24}) async {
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
  final String url =
      'https://api.mangadex.org/manga?limit=${limit < 1 ? 1 : (limit > 100 ? 100 : limit)}'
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
        // Scores are decoration; a slow statistics answer must
        // not hold the whole feed hostage after items arrived.
        timeoutSec: 5,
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
  // Attribute-name boundary: without it, asking for `src` matches
  // the tail of `data-src=` (placeholder wins over the real src)
  // and `href` matches `data-href=`.
  final Match? m = RegExp(
          '(?:^|\\s)$name\\s*=\\s*"([^"]*)"|(?:^|\\s)$name\\s*=\\s*\'([^\']*)\'',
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
  if (RegExp(r'(chapter|chap)[-/]?\d').hasMatch(h) ||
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
List<MangaItem> mangaParseListing(String html, AdultSite site, String pageUrl,
    {String titleFilter = ''}) {
  // Flame search is local over its whole-catalogue /browse page:
  // the filter must run BEFORE the 60-item cap, or every title
  // past the first 60 (alphabetical A-J live) searches as absent
  // (Solo Leveling is in the page, id 1, and returned 0).
  final List<String> filterWords = titleFilter
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((String w) => w.isNotEmpty)
      .toList();
  final List<MangaItem> out = <MangaItem>[];
  final Set<String> seen = <String>{};
  void add(String title, String url, String cover, String desc) {
    final String t = _stripHtml(title);
    if (filterWords.isNotEmpty &&
        !filterWords.every((String w) => t.toLowerCase().contains(w))) {
      return;
    }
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
  final Match? m = RegExp(r'(?:chapter|chap)[- ]?(\d+(?:\.\d+)?)',
          caseSensitive: false)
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
      // ManhuaHot-style /chap-52/ chapter URLs contain no
      // 'chapter' at all (live: 53 chapters, generic parse 0).
      if (!RegExp(r'(chapter|chap)[-_/]?\d', caseSensitive: false)
              .hasMatch(href) ||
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
  // Sidebar/related widgets carry OTHER titles' chapter links
  // (live ManhuaPlus detail: 546 parsed, 18 from other manga,
  // incl. Martial Peak ch.3862 as this title's "latest"). When
  // any chapter sits under the title URL, only those are its
  // chapters; when none do (chapter URLs on another path shape,
  // e.g. /read/<slug>/...), keep all rather than zero the list.
  final String titlePrefix =
      item.url.endsWith('/') ? item.url : '${item.url}/';
  final List<MangaChapter> own = item.url.isEmpty
      ? out
      : out
          .where((MangaChapter c) => c.url.startsWith(titlePrefix))
          .toList();
  final List<MangaChapter> scoped = own.isNotEmpty ? own : out;
  final List<MapEntry<int, MangaChapter>> indexed =
      scoped.asMap().entries.toList()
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
        // Asura chapter page seats the series cover as page 1;
        // Flame inserts read_on_flame promo images between pages
        // (live: 8 of 85). Neither is a chapter page.
        low.contains('/covers/') ||
        low.contains('read_on_flame') ||
        low.contains('/assets/read/') ||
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
String mangaPageUrl(String url, int page, {String siteId = ''}) {
  if (page <= 1) return url;
  // Live pagination shapes differ per source: Asura/Comizy use
  // ?page=N even on browse paths (/browse/comics?page=2,
  // /latest?page=2 — /page/2/ there is a dead path), WordPress
  // search takes &paged=N (&page=N repeats page 1), WordPress
  // browse takes /page/N/.
  if (siteId == 'asurascans' ||
      siteId == 'mangabuddy' ||
      siteId == 'mangareader') {
    return url.contains('?') ? '$url&page=$page' : '$url?page=$page';
  }
  if (url.contains('?')) {
    return siteId == 'manhuaplus' ? '$url&paged=$page' : '$url&page=$page';
  }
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
  // Flame /browse is the whole catalogue in one page (155 series
  // live); page 2+ has nothing new — never refetch 1.5 MB to
  // return the same rows for the caller to dedupe.
  if (site.id == 'flamecomics' && page > 1) return <MangaItem>[];
  final String base =
      (q.isEmpty || site.id == 'flamecomics') ? site.browseUrl() : site.searchUrl(q);
  final String url = mangaPageUrl(base, page, siteId: site.id);
  // 15 s: a dead source (MangaReader 522 after 28 s live)
  // must not hold the mixed feed / chip screen for 20 s+.
  final AdultFetchResult r = await adultGet(url, timeoutSec: 15);
  if (!r.ok || _isChallenge(r.body)) {
    mangaLastNote = _blockedNote;
    return <MangaItem>[];
  }
  List<MangaItem> items = mangaParseListing(r.body, site, r.url,
      titleFilter: site.id == 'flamecomics' ? q : '');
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
  // Registry-seated source (Madara/Themesia/nhentai): its adapter
  // knows the chapter list shape (incl. Madara AJAX chapters and
  // Themesia wrapped rows) that the generic anchor parse misses.
  // Adapter failure/empty falls through to the generic parse —
  // never a dead detail while the page itself might parse.
  final src.MangaAdapter? registryAdapter =
      mangaRegistryAdapterById(item.siteId);
  if (registryAdapter != null) {
    try {
      final src.MangaDetails d = await registryAdapter
          .details(src.MangaTitle(
            sourceId: item.siteId,
            title: item.title,
            url: item.url,
            coverUrl: item.cover,
            adult: mangaItemNeedsGate(item),
          ))
          .timeout(const Duration(seconds: 20));
      if (d.chapters.isNotEmpty &&
          mangaItemMaySeat(item, adultScreen: adult)) {
        mangaLastNote = '';
        return MangaDetailData(
          // Adapter lists newest first; this file's contract is
          // oldest first (reader prev/next + Continue rely on it).
          <MangaChapter>[
            for (final src.MangaChapter c in d.chapters.reversed)
              MangaChapter(_stableId(c.url), c.name, url: c.url),
          ],
          d.description,
          item.cover,
          tags: mangaCanonicalTags(d.genres),
        );
      }
    } catch (_) {
      // Fall through to generic HTML parse below.
    }
    if (!mangaItemMaySeat(item, adultScreen: adult)) {
      return MangaDetailData(<MangaChapter>[], '', '');
    }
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
  final src.MangaAdapter? registryAdapter =
      mangaRegistryAdapterById(item.siteId);
  if (registryAdapter != null) {
    try {
      final List<src.MangaPageImage> pages = await registryAdapter
          .pages(src.MangaChapter(
            sourceId: item.siteId,
            titleUrl: item.url,
            name: chapter.label,
            url: chapter.url,
            adult: mangaItemNeedsGate(item),
          ))
          .timeout(const Duration(seconds: 20));
      if (pages.isNotEmpty &&
          mangaItemMaySeat(item, adultScreen: adult)) {
        mangaLastNote = '';
        return <String>[for (final src.MangaPageImage p in pages) p.url];
      }
    } catch (_) {
      // Fall through to generic page parse below.
    }
    if (!mangaItemMaySeat(item, adultScreen: adult)) {
      return <String>[];
    }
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
  final String ref = referer.isNotEmpty
      ? referer
      : (mangaSiteById(item.siteId)?.base ??
          mangaRegistryDefById(item.siteId)?.baseUrl ??
          '');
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
    fontFamily: mangaFont,
    color: Colors.white,
    fontSize: size,
    fontWeight: FontWeight.w900,
    letterSpacing: 0.3,
    height: 1.08);

Widget _edTitle(String text, double size,
        {int maxLines = 2, Color color = Colors.white}) =>
    Text(text,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
        style: _edHead(size).copyWith(color: color));

/// Editorial poster: cover fills the frame, title sits on the art.
Widget _edPoster(MangaItem m, {double title = 15}) => Container(
      foregroundDecoration: BoxDecoration(
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Colors.white24)),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Stack(fit: StackFit.expand, children: <Widget>[
          _edCover(m),
          const DecoratedBox(
              decoration: BoxDecoration(
                  gradient: LinearGradient(
                      begin: Alignment.center,
                      end: Alignment.bottomCenter,
                      colors: <Color>[Colors.transparent, Color(0xF2000000)]))),
          Positioned(
            left: 8,
            right: 8,
            bottom: 6,
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  _edTitle(m.title.toUpperCase(), title),
                  Row(children: <Widget>[
                    Expanded(
                        child: Text(_edChapterLine(m),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Colors.white70, fontSize: 9))),
                    _edScore(m),
                  ]),
                ]),
          ),
        ]),
      ),
    );

/// Off-white paper sheet peeking out behind a poster.
Widget _edPaper(double angle, Widget child) => Stack(children: <Widget>[
      Positioned.fill(
          child: Transform.rotate(
              angle: angle,
              child: const ColoredBox(color: Color(0xFFBDBAB2)))),
      Positioned.fill(
          child: Padding(padding: const EdgeInsets.all(3), child: child)),
    ]);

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

/// Finite manga grid cell height: cover (width/0.76) + title
/// block. Aspect-ratio-only cells with an infinite-width card
/// blanked RESULTS / All Titles grids on phone.
double _mangaGridExtent(BuildContext context) {
  final int cols = gridCols(context, target: 118);
  final double cellW =
      (MediaQuery.sizeOf(context).width - 32 - 12 * (cols - 1)) / cols;
  return cellW / 0.76 + 54;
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

String _mangaAiNorm(String s) => mangaNormTitleKey(s);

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
            ? _mt(
                'Hi! I am MANGAi — want a manga suggestion, an '
                    'anime chat, or send a manga page/cover for '
                    'analysis?',
                'হাই! আমি MANGAi — Manga সাজেশন চাও, anime নিয়ে '
                    'আড্ডা দেবে, নাকি একটা manga page/cover পাঠাবে '
                    'analysis-এর জন্য?',
                'やあ！MANGAiだよ — mangaのおすすめがほしい？animeの話がしたい？'
                    'それともmangaのページ／表紙を送って分析する？')
            : _mt(
                'Hi $name! I am MANGAi — want a manga suggestion, '
                    'an anime chat, or send a manga page/cover '
                    'for analysis?',
                'হাই $name! আমি MANGAi — Manga সাজেশন চাও, anime '
                    'নিয়ে আড্ডা দেবে, নাকি একটা manga page/cover '
                    'পাঠাবে analysis-এর জন্য?',
                'やあ $name！MANGAiだよ — mangaのおすすめがほしい？'
                    'animeの話がしたい？それともmangaのページ／表紙を'
                    '送って分析する？'),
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

  // ---- New chat + history + copy (Ruposh 2026-12-29) ----
  String get _archKey => '${_prefKey}Archive';

  List<Map<String, dynamic>> _snapshot() => <Map<String, dynamic>>[
        for (final _MangaAiMsg m in _msgs)
          if (m.text.isNotEmpty)
            <String, dynamic>{
              'r': m.role,
              't': m.text,
              if (m.analysis) 'a': 1,
              if (m.time.isNotEmpty) 'tm': m.time,
            },
      ];

  Future<List<Map<String, dynamic>>> _loadArchive() async {
    try {
      final String? raw = await getPref(_archKey);
      if (raw != null && raw.isNotEmpty) {
        final dynamic j = jsonDecode(raw);
        if (j is List) {
          return <Map<String, dynamic>>[
            for (final dynamic e in j)
              if (e is Map) Map<String, dynamic>.from(e),
          ];
        }
      }
    } catch (_) {}
    return <Map<String, dynamic>>[];
  }

  /// Saves the current chat into history (only if the user wrote something).
  Future<void> _archiveCurrent() async {
    final Iterable<_MangaAiMsg> mine =
        _msgs.where((_MangaAiMsg m) => m.role == 'u');
    if (mine.isEmpty) return;
    final String first = mine.first.text.trim();
    final List<Map<String, dynamic>> arch = await _loadArchive();
    arch.insert(0, <String, dynamic>{
      'id': DateTime.now().millisecondsSinceEpoch,
      'title': first.length > 40 ? '${first.substring(0, 40)}…' : first,
      'msgs': _snapshot(),
    });
    if (arch.length > 30) arch.removeRange(30, arch.length);
    setPref(_archKey, jsonEncode(arch));
  }

  Future<void> _newChat() async {
    if (_busy) return;
    await _archiveCurrent();
    if (!mounted) return;
    setState(() {
      _msgs.clear();
      _pendingImage = null;
      _pendingName = '';
      _lastImage = null;
      _greet();
    });
    setPref(_prefKey, '');
  }

  Future<void> _openArchived(Map<String, dynamic> e) async {
    if (_busy) return;
    final dynamic saved = e['msgs'];
    if (saved is! List) return;
    await _archiveCurrent();
    final List<Map<String, dynamic>> arch = await _loadArchive();
    arch.removeWhere((Map<String, dynamic> x) => x['id'] == e['id']);
    setPref(_archKey, jsonEncode(arch));
    if (!mounted) return;
    setState(() {
      _msgs.clear();
      _pendingImage = null;
      _pendingName = '';
      _lastImage = null;
      for (final dynamic x in saved) {
        if (x is Map && x['t'] is String) {
          _msgs.add(_MangaAiMsg(
              x['r'] == 'u' ? 'u' : 'm', x['t'] as String,
              analysis: x['a'] == 1,
              time: x['tm'] is String ? x['tm'] as String : ''));
        }
      }
      if (_msgs.isEmpty) _greet();
    });
    _save();
    _toEnd();
  }

  Future<void> _historySheet() async {
    final List<Map<String, dynamic>> arch = await _loadArchive();
    if (!mounted) return;
    await showGlassMenuSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext ctx) => StatefulBuilder(
        builder: (BuildContext ctx, StateSetter setS) => SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(ctx).height * 0.7),
            child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(
                        _mt('Chat history', 'Chat history', 'チャット履歴'),
                        style: _edHead(16)),
                  ),
                  if (arch.isEmpty)
                    Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                          _mt('No saved chats yet.',
                              'এখনো কোনো সেভ করা chat নেই।',
                              '保存されたチャットはまだありません。'),
                          style: const TextStyle(color: _edMuted)),
                    )
                  else
                    Flexible(
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: arch.length,
                        itemBuilder: (BuildContext c, int i) {
                          final Map<String, dynamic> e = arch[i];
                          return ListTile(
                            title: Text('${e['title'] ?? ''}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    color: Colors.white)),
                            trailing: IconButton(
                              icon: const Icon(Icons.delete_outline,
                                  color: _edMuted),
                              onPressed: () {
                                arch.removeAt(i);
                                setPref(_archKey, jsonEncode(arch));
                                setS(() {});
                              },
                            ),
                            onTap: () {
                              Navigator.pop(ctx);
                              _openArchived(e);
                            },
                          );
                        },
                      ),
                    ),
                ]),
          ),
        ),
      ),
    );
  }

  void _copyMsg(String t) {
    Clipboard.setData(ClipboardData(text: t));
    _note(_mt('Copied', 'কপি হয়েছে', 'コピーしました'));
  }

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
          ? _mt('Camera could not open, pick from gallery.',
              'Camera খোলা যায়নি, gallery থেকে দাও।',
              'カメラを開けませんでした。ギャラリーから選んでください。')
          : _mt('No image found, try again.',
              'ছবি পাওয়া যায়নি, আবার চেষ্টা করো।',
              '画像が見つかりませんでした。もう一度お試しください。'));
      return;
    }
    setState(() {
      _pendingImage = picked.bytes;
      _pendingName = picked.name;
    });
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
        ? _mt('Analyse this manga page/cover.',
            'এই manga page/cover-টা analysis করো।',
            'このmangaのページ／表紙を分析して。')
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
          userName: profileName.value,
          adult: _adult,
          lang: language.value);
    } catch (_) {}
    if (!mounted) return;
    if (widget.adultOnly && !mangaAdultAllowed()) return;
    if (reply.isEmpty) {
      reply = _mt(
          'Could not analyse the image right now. Send it again '
              'when the vision server is ready.',
          'ছবিটা analysis করা গেল না এখন। Vision server '
              'ready হলে আবার পাঠাও তো।',
          '今は画像を分析できませんでした。ビジョンサーバーが'
              '準備できたらもう一度送ってください。');
    }
    setState(() {
      _msgs.add(_MangaAiMsg('m', reply,
          analysis: true, time: _mangAiNow()));
      _busy = false;
    });
    _save();
    _toEnd();
  }

  /// Chip tap NEVER opens the picker (Ruposh 2026-12-28): it only
  /// sends the question — with the pending/last image when one is
  /// attached, else as plain text. Picker = icon buttons only.
  Future<void> _visionChip(String ask) async {
    if (_busy) return;
    if (_pendingImage != null) {
      final Uint8List img = _pendingImage!;
      final String name = _pendingName;
      setState(() {
        _pendingImage = null;
        _pendingName = '';
      });
      await _sendImage(img, name, ask);
      return;
    }
    if (_lastImage != null) {
      await _sendImage(_lastImage!, _lastImageName, ask);
      return;
    }
    await _send(ask);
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
          adult: _adult,
          lang: language.value);
    } catch (_) {}
    if (!mounted) return;
    if (widget.adultOnly && !mangaAdultAllowed()) return;
    if (reply.isEmpty) {
      reply = _mt('No reply right now, ask again in a bit.',
          'এখন উত্তর আসছে না, একটু পরে আবার বলো তো।',
          '今は返信がありません。少し後でもう一度聞いてください。');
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
            child: Text(_mt('PROFILE', 'প্রোফাইল', 'プロフィール'),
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
            child: Text(_mt('VIEW MANGA', 'MANGA দেখো', 'MANGAを見る'),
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
        _mt('Art Breakdown', 'Art ভাঙো', 'アート解説'),
        () => _visionChip(_mt(
            'Break down the art style and artist technique deeper.',
            'Art style আর artist-এর technique আরো গভীরে ভাঙো।',
            '画風と作家の技法をもっと深く解説して。'))
      ),
      (
        _mt('Similar Works', 'একই রকম কাজ', '似た作品'),
        () => _send(_mt('Suggest manga like the previous image',
            'আগের ছবির মতো manga সাজেশন দাও',
            '前の画像に似たmangaをおすすめして'))
      ),
      (
        _mt('SFX meaning', 'SFX মানে', 'SFXの意味'),
        () => _visionChip(_mt(
            'Explain every Japanese SFX and background text in '
                'the image.',
            'ছবির সব Japanese SFX আর background লেখার মানে বলো।',
            '画像の日本語SFXと背景の文字をすべて説明して。'))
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
    final Widget bubble = GestureDetector(
      onLongPress: m.text.isEmpty ? null : () => _copyMsg(m.text),
      child: Container(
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
                Text(_mt('ANALYSIS', 'বিশ্লেষণ', '分析'),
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
                          ? _mt('Uploaded image', 'Upload করা ছবি',
                              'アップロード画像')
                          : '${_mt('Uploaded', 'Upload করা', 'アップロード済み')}: ${m.imageName}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: _edMuted, fontSize: 11)),
                ),
              ]),
              const SizedBox(height: 8),
            ],
            if (m.text.isNotEmpty)
              Text(m.text,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 14.5,
                      height: 1.4)),
            for (final MangaItem c in m.cards) _viewMangaRow(c),
            for (final AnimeCharacter c in m.chars) _viewCharRow(c),
            if (m.analysis) _analysisChips(),
          ]),
    ));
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
      // Ruposh 2026-12-28: first default questions, text-only
      // send (never the image picker), label + question follow
      // the selected UI language.
      (
        _mt('How to read manga?', 'Manga কীভাবে পড়ব?',
            'マンガの読み方は？'),
        () => _send(_mt(
            'How to read manga? Explain it simply for a '
            'beginner — reading direction, panels, speech '
            'bubbles, and where to start.',
            'Manga কীভাবে পড়ব? Beginner-এর জন্য সহজ করে বোঝাও — '
            'কোন দিক থেকে পড়তে হয়, panel, speech bubble, '
            'কোথা থেকে শুরু করব।',
            'マンガの読み方を初心者向けに簡単に教えて。読む方向、'
            'コマ、吹き出し、どこから始めるかも。'))
      ),
      (
        _mt('Manga reading tips', 'Manga পড়ার tips',
            'マンガを読むコツ'),
        () => _send(_mt(
            'Give me manga reading tips — how to enjoy it '
            'more, follow the art and story, and pick what '
            'to read next.',
            'Manga পড়ার tips দাও — কীভাবে বেশি মজা পাব, art আর '
            'story ঠিকমতো follow করব, এরপর কী পড়ব বাছব।',
            'マンガを読むコツを教えて。もっと楽しむ方法、絵と'
            'ストーリーの追い方、次に読む作品の選び方も。'))
      ),
      (
        _mt('Who is this mangaka?', 'এই mangaka কে?',
            'この漫画家は誰？'),
        () => _visionChip(_mt(
            'From this image, who might the mangaka/artist be, '
                'and which manga panel does it look like?',
            'এই ছবি দেখে mangaka/artist কে হতে পারে, '
                'কোন manga-র panel মনে হচ্ছে বলো।',
            'この画像から、漫画家／作家は誰で、どのmangaの'
                'コマに見えるか教えて。'))
      ),
      (
        _mt('Break down panel composition',
            'Panel composition ভাঙো', 'コマ構成を解説'),
        () => _visionChip(_mt(
            'Break down the panel composition.',
            'Panel composition-টা ভেঙে বোঝাও।',
            'コマ構成を解説して。'))
      ),
      (
        _mt('What do the Japanese SFX mean?',
            'Japanese SFX মানে কী?', '日本語SFXの意味は？'),
        () => _visionChip(_mt(
            'Explain the Japanese SFX in the image with '
                'pronunciation.',
            'ছবির Japanese SFX গুলোর মানে আর উচ্চারণ বলো।',
            '画像の日本語SFXの意味と読み方を教えて。'))
      ),
      (
        _mt('Suggest manga', 'Manga সাজেশন দাও', 'mangaをおすすめして'),
        () => _send(_mt('Suggest manga', 'Manga সাজেশন দাও',
            'mangaをおすすめして'))
      ),
      (
        _mt('Manhwa like Solo Leveling',
            'Solo Leveling-এর মতো manhwa',
            'Solo Levelingみたいなmanhwa'),
        () => _send(_mt('Suggest manhwa like Solo Leveling',
            'Solo Leveling-এর মতো manhwa সাজেশন দাও',
            'Solo Levelingみたいなmanhwaをおすすめして'))
      ),
      (
        _mt('Anime chat', 'Anime আড্ডা', 'animeの話'),
        () => _send(_mt('Chat about anime', 'Anime নিয়ে আড্ডা দাও',
            'animeについて話そう'))
      ),
    ];
    return Scaffold(
      backgroundColor: _edBg,
      appBar: AppBar(
        automaticallyImplyLeading: false,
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
                  Text('MANGAi',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _edHead(17)),
                  Text(
                      _adult ? 'ONLINE 18+' : 'ONLINE',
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
            tooltip: _mt('Upload image', 'ছবি upload', '画像をアップロード'),
            onPressed: _busy ? null : () => _pick(false),
          ),
          IconButton(
            icon: const Icon(Icons.history),
            tooltip: _mt('Chat history', 'Chat history', 'チャット履歴'),
            onPressed: _historySheet,
          ),
          IconButton(
            icon: const Icon(Icons.add),
            tooltip: _mt('New chat', 'নতুন chat', '新しいチャット'),
            onPressed: _busy ? null : _newChat,
          ),
        ],
      ),
      body: SafeArea(
        child: Column(children: <Widget>[
          Expanded(
            child: ListView.builder(
              controller: _scroll,
              keyboardDismissBehavior:
                  ScrollViewKeyboardDismissBehavior.onDrag,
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
                        child: Text(_mt('MANGAi is thinking…', 'MANGAi ভাবছে…',
                                'MANGAiが考え中…'),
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
                          ? _mt('Image ready — write a question and send',
                              'ছবি ready — প্রশ্ন লিখে send করো',
                              '画像準備完了 — 質問を書いて送信')
                          : _pendingName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: Colors.white, fontSize: 12.5)),
                ),
                IconButton(
                  icon: const Icon(Icons.close,
                      color: _edMuted, size: 19),
                  tooltip: _mt('Remove image', 'ছবি বাদ', '画像を削除'),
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
                tooltip: _mt('Image from gallery', 'Gallery থেকে ছবি',
                    'ギャラリーから画像'),
                onPressed: _busy ? null : () => _pick(false),
              ),
              Expanded(
                child: TextField(
                  controller: _box,
                  style: const TextStyle(color: Colors.white),
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => _submit(),
                  decoration: InputDecoration(
                    hintText: _mt('Ask MANGAi', 'MANGAi-কে জিজ্ঞেস করো',
                        'MANGAiに聞く'),
                    hintStyle:
                        const TextStyle(color: _edMuted),
                    filled: true,
                    fillColor: _edCard,
                    suffixIcon: VoiceMicButton(controller: _box),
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

// Ruposh 2026-12-28: category মাত্র এই কয়টা title কেন — each
// category row fetches its own titles (MangaDex tag pages,
// load-more by offset) instead of only what the mixed feed
// happened to load, deduped against every other row via the
// shared claim set. SEE ALL opens a category page with
// load-more. No fake titles: a category with no fetchable
// titles hides its row.
final Map<String, String> _dexTagCache = <String, String>{};
bool _dexTagLoaded = false;

Future<String> _dexTagId(String genre) async {
  if (!_dexTagLoaded) {
    _dexTagLoaded = true;
    try {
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
            final dynamic name = (t['attributes'] is Map)
                ? (t['attributes'] as Map)['name']
                : null;
            final String en = name is Map ? '${name['en'] ?? ''}' : '';
            if (en.isNotEmpty) {
              _dexTagCache[mangaCanonicalCategory(en)] = '${t['id']}';
            }
          }
        }
      }
    } catch (_) {}
  }
  return _dexTagCache[genre] ?? '';
}

String _mangaTitleKey(String t) =>
    t.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');

/// One page of real titles for a category. MangaDex tag page
/// when the category is a MangaDex tag; otherwise a title
/// search for the category word (manhwa-site genres like
/// Murim/Regression live in titles/tags of the pool).
Future<List<MangaItem>> _categoryPage(String genre, int page,
    {required bool adult}) async {
  final String tagId = await _dexTagId(genre);
  if (tagId.isNotEmpty) {
    return mangaDexSearch('',
        adult: adult, offset: page * 24, tagId: tagId, limit: 24);
  }
  return mangaDexSearch(genre,
      adult: adult, offset: page * 24, limit: 24);
}


// ---- All-websites seating + deep paging (Ruposh 2026-12-28) -------
// Title অনেক কম, website গুলোর সব চাই: every registry host is
// probed in bounded lanes (candidate engine first, then Madara /
// Themesia / generic heuristic); a host seats only when its
// listing actually parses to titles, then joins browse, search,
// category and load-more at its own page cursor. Seated engines
// and dead/blocked backoff persist in prefs, so relaunch starts
// with every proven website and skips dead ones. Counts shown
// in UI are live seated/total, never a fake all-working claim.
final Map<String, src.MangaEngine> _mangaSeatedEngines =
    <String, src.MangaEngine>{};
bool _mangaSeatedLoaded = false;
Future<void>? _mangaSeatedLoading;

Future<void> mangaLoadSeated() {
  if (_mangaSeatedLoaded) return Future<void>.value();
  return _mangaSeatedLoading ??= () async {
    try {
      final dynamic j =
          jsonDecode(await getPref('mangaSeatedEnginesV1') ?? '{}');
      if (j is Map) {
        j.forEach((dynamic k, dynamic v) {
          for (final src.MangaEngine e in src.MangaEngine.values) {
            if (e.name == '$v' && e != src.MangaEngine.unknown) {
              _mangaSeatedEngines['$k'] = e;
            }
          }
        });
      }
      final dynamic b =
          jsonDecode(await getPref('mangaSourceBackoffV1') ?? '{}');
      if (b is Map) {
        b.forEach((dynamic k, dynamic v) {
          if (v is Map) {
            mangaSourceHealth.restoreBackoff('$k',
                deadUntil: (v['d'] as num?)?.toInt() ?? 0,
                blockedUntil: (v['b'] as num?)?.toInt() ?? 0,
                probeMissUntil: (v['p'] as num?)?.toInt() ?? 0);
          }
        });
      }
    } catch (_) {}
    _mangaSeatedLoaded = true;
  }();
}

Future<void> _mangaPersistSeated() async {
  try {
    await setPref(
        'mangaSeatedEnginesV1',
        jsonEncode(<String, String>{
          for (final MapEntry<String, src.MangaEngine> e
              in _mangaSeatedEngines.entries)
            e.key: e.value.name,
        }));
    final Map<String, Map<String, int>> backoff =
        <String, Map<String, int>>{};
    for (final src.MangaSourceDef d in reg.mangaRegistrySeed) {
      final int dead = mangaSourceHealth.deadUntilMs(d.id);
      final int blocked = mangaSourceHealth.blockedUntilMs(d.id);
      final int miss = mangaSourceHealth.probeMissUntilMs(d.id);
      if (dead > 0 || blocked > 0 || miss > 0) {
        backoff[d.id] = <String, int>{'d': dead, 'b': blocked, 'p': miss};
      }
    }
    await setPref('mangaSourceBackoffV1', jsonEncode(backoff));
  } catch (_) {}
}

String _mangaHostOf(String url) =>
    _hostKey(Uri.tryParse(url)?.host ?? '');

/// Registry defs eligible for this screen, seated engine applied.
/// Chip-source hosts are excluded (already fetched natively, no
/// double work). Normal tab = general hosts only; adult feed =
/// adult/uncertain hosts only, gate-checked by callers.
List<src.MangaSourceDef> mangaRegistryDefs({required bool adult}) {
  final Set<String> chipHosts = <String>{
    for (final AdultSite s in mangaSites) _mangaHostOf(s.base),
  };
  final List<src.MangaSourceDef> out = <src.MangaSourceDef>[];
  for (final src.MangaSourceDef d in <src.MangaSourceDef>[
    ...reg.mangaRegistrySeed,
    ...reg.mangaAdultTop10Seed,
      ...reg.mangaAdultExtraSeed,
  ]) {
    if (d.infra) continue;
    if (chipHosts.contains(_mangaHostOf(d.baseUrl))) continue;
    if (adult != d.needsAdultGate) continue;
    final src.MangaEngine seated =
        _mangaSeatedEngines[d.id] ?? d.engine;
    out.add(src.MangaSourceDef(
      id: d.id,
      name: d.name,
      baseUrl: d.baseUrl,
      engine: seated,
      candidateEngine: d.candidateEngine,
      adultClass: d.adultClass,
      language: d.language,
      oneSeries: d.oneSeries,
    ));
  }
  return out;
}

src.MangaSourceDef? mangaDefById(String id) {
  for (final bool adult in <bool>[false, true]) {
    for (final src.MangaSourceDef d in mangaRegistryDefs(adult: adult)) {
      if (d.id == id) return d;
    }
  }
  return null;
}

int mangaSeatedRegistryCount({required bool adult}) =>
    mangaRegistryDefs(adult: adult)
        .where((src.MangaSourceDef d) =>
            d.engine != src.MangaEngine.unknown)
        .length;

MangaItem _mangaItemFromTitle(
        src.MangaSourceDef def, src.MangaTitle t, bool adult) =>
    MangaItem(
      id: t.url,
      title: t.title,
      cover: t.coverUrl,
      description: '',
      source: def.name,
      url: t.url,
      siteId: def.id,
      adult: t.adult || adult,
      lastChapter: t.latestChapter,
    );

/// One page from one seated registry website. Failure records
/// health (blocked/dead backoff) and returns empty — dead
/// sources are skipped, never shown as working.
Future<List<MangaItem>> mangaRegistryPage(
  src.MangaSourceDef def,
  int page, {
  String query = '',
  String category = '',
  required bool adult,
}) async {
  if (adult && !mangaAdultAllowed()) return <MangaItem>[];
  if (mangaSourceHealth.isDead(def.id) ||
      mangaSourceHealth.isBlocked(def.id)) {
    return <MangaItem>[];
  }
  final src.MangaAdapter? a = src.mangaAdapterFor(
      def, _mangaRegistryFetch,
      adultAllowed: mangaAdultAllowed);
  if (a == null) return <MangaItem>[];
  try {
    final List<src.MangaTitle> titles = await (category.isNotEmpty
            ? a.category(category, page)
            : query.trim().isEmpty
                ? a.browse(page)
                : a.search(query, page))
        .timeout(const Duration(seconds: 15));
    if (titles.isNotEmpty) mangaSourceHealth.markOk(def.id);
    return <MangaItem>[
      for (final src.MangaTitle t in titles)
        if (mangaItemMaySeat(_mangaItemFromTitle(def, t, adult),
            adultScreen: adult))
          _mangaItemFromTitle(def, t, adult),
    ];
  } on src.MangaSourceException catch (e) {
    if (e.status == 403 || e.status == 429 || e.status == 503) {
      mangaSourceHealth.markBlocked(def.id);
    } else if (e.message != 'adult gate closed') {
      mangaSourceHealth.markFail(def.id);
    }
    return <MangaItem>[];
  } catch (_) {
    mangaSourceHealth.markFail(def.id);
    return <MangaItem>[];
  }
}

/// Deep pager over EVERY website: MangaDex (100/page + cursor
/// past 10k), chip sources, and every seated registry source,
/// each at its own page cursor; unseated registry hosts are
/// probed in the background and join as they prove themselves.
/// Load-more is infinite until every source is exhausted
/// (empty page or a page that only repeats seen titles).
class _AllSourcePager {
  _AllSourcePager({
    required this.adult,
    this.query = '',
    this.category = '',
    this.filterId = '',
  });

  final bool adult;
  final String query;
  final String category;
  final String filterId;
  final _DexPager _dex = _DexPager();
  final Map<String, int> _nextPage = <String, int>{};
  final Map<String, Set<String>> _seen = <String, Set<String>>{};
  final Set<String> _exhausted = <String>{};
  final Map<String, int> _emptyStreak = <String, int>{};
  bool _probeStarted = false;
  bool probeDone = false;
  bool _loading = false;
  String _tagId = '';
  bool _tagResolved = false;

  int get totalWebsites {
    if (filterId.isNotEmpty) return 1;
    return 1 +
        (adult ? 0 : mangaSites.length - 1) +
        mangaRegistryDefs(adult: adult).length;
  }

  int get seatedWebsites {
    if (filterId.isNotEmpty) return 1;
    return 1 +
        (adult ? 0 : mangaSites.length - 1) +
        mangaSeatedRegistryCount(adult: adult);
  }

  bool get done {
    if (!probeDone && filterId.isEmpty) return false;
    if (filterId.isEmpty || filterId == 'mangadex') {
      if (!_dex.done) return false;
    }
    final List<String> ids = <String>[
      if (filterId.isEmpty && !adult)
        for (final AdultSite s in mangaSites)
          if (s.id != 'mangadex') s.id,
      if (filterId.isNotEmpty && filterId != 'mangadex') filterId,
      if (filterId.isEmpty)
        for (final src.MangaSourceDef d
            in mangaRegistryDefs(adult: adult))
          if (d.engine != src.MangaEngine.unknown) d.id,
    ];
    return ids.every(_exhausted.contains);
  }

  bool _fresh(String sourceId, List<MangaItem> items, {int? page}) {
    if (items.isEmpty) {
      // Empty can be transient (block/timeout/seat-filter):
      // retry the same page on later load-more hits instead
      // of ending the source forever; 3 empties = exhausted.
      final int streak = (_emptyStreak[sourceId] ?? 0) + 1;
      _emptyStreak[sourceId] = streak;
      if (streak >= 3) {
        _exhausted.add(sourceId);
      } else if (page != null) {
        _nextPage[sourceId] = page;
      }
      return false;
    }
    _emptyStreak.remove(sourceId);
    final Set<String> seen = _seen.putIfAbsent(sourceId, () => <String>{});
    bool any = false;
    for (final MangaItem i in items) {
      if (seen.add('${i.siteId}|${i.url}|${i.id}')) any = true;
    }
    // A full page of repeats = site ignoring the page cursor.
    if (!any) _exhausted.add(sourceId);
    return any;
  }

  Future<void> _probe(
      void Function(List<MangaItem>) onBatch, bool Function() alive) async {
    if (_probeStarted || filterId.isNotEmpty) {
      probeDone = true;
      return;
    }
    _probeStarted = true;
    await mangaLoadSeated();
    final List<src.MangaSourceDef> unknown = mangaRegistryDefs(adult: adult)
        .where((src.MangaSourceDef d) =>
            d.engine == src.MangaEngine.unknown)
        .toList();
    if (unknown.isEmpty) {
      probeDone = true;
      return;
    }
    final src.MangaRegistry registry =
        src.MangaRegistry(unknown, mangaSourceHealth);
    await registry.probeUnknown(
      _mangaRegistryFetch,
      adultAllowed: mangaAdultAllowed,
      concurrency: 4,
      query: query,
      category: category,
      shouldContinue: alive,
      onSeated: (src.MangaSourceDef def, src.MangaEngine engine,
          List<src.MangaTitle> titles) {
        _mangaSeatedEngines[def.id] = engine;
        _nextPage[def.id] = 2;
        final List<MangaItem> items = <MangaItem>[
          for (final src.MangaTitle t in titles)
            _mangaItemFromTitle(def, t, adult),
        ];
        _fresh(def.id, items);
        if (alive()) onBatch(items);
        _mangaPersistSeated();
      },
    );
    probeDone = true;
    _mangaPersistSeated();
    if (alive()) onBatch(const <MangaItem>[]);
  }

  /// Fetch the next page from every live source, batch by batch.
  Future<void> loadNext(
      void Function(List<MangaItem>) onBatch, bool Function() alive) async {
    if (_loading) return;
    _loading = true;
    try {
      await mangaLoadSeated();
      if (!alive()) return;
      if (!_tagResolved && category.isNotEmpty) {
        _tagResolved = true;
        _tagId = await _dexTagId(category);
      }
      // Background seating of every remaining website.
      unawaited(_probe(onBatch, alive));
      final List<Future<void> Function()> tasks =
          <Future<void> Function()>[];
      if (filterId.isEmpty || filterId == 'mangadex') {
        tasks.add(() async {
          if (_dex.done) return;
          final List<MangaItem> items = await _dex.next(
              category.isNotEmpty && _tagId.isEmpty ? category : query,
              adult: adult,
              tagId: _tagId);
          if (alive() && items.isNotEmpty) onBatch(items);
        });
      }
      if (filterId != 'mangadex' && (!adult || filterId.isNotEmpty)) {
        for (final AdultSite site in mangaSites) {
          if (site.id == 'mangadex') continue;
          if (filterId.isNotEmpty && filterId != site.id) continue;
          if (_exhausted.contains(site.id)) continue;
          tasks.add(() async {
            final int page = _nextPage[site.id] ?? 1;
            _nextPage[site.id] = page + 1;
            final List<MangaItem> items = category.isNotEmpty
                ? await mangaSiteSearch(site, category,
                    page: page, adult: adult)
                : await mangaSiteSearch(site, query,
                    page: page, adult: adult);
            if (_fresh(site.id, items, page: page) && alive()) onBatch(items);
          });
        }
      }
      if (filterId != 'mangadex' &&
          mangaSiteById(filterId) == null) {
        for (final src.MangaSourceDef def
            in mangaRegistryDefs(adult: adult)) {
          if (def.engine == src.MangaEngine.unknown) continue;
          if (filterId.isNotEmpty && filterId != def.id) continue;
          if (_exhausted.contains(def.id)) continue;
          tasks.add(() async {
            final int page = _nextPage[def.id] ?? 1;
            _nextPage[def.id] = page + 1;
            final List<MangaItem> items = await mangaRegistryPage(
                def, page,
                query: query, category: category, adult: adult);
            if (_fresh(def.id, items, page: page) && alive()) onBatch(items);
          });
        }
      }
      int next = 0;
      Future<void> worker() async {
        while (next < tasks.length && alive()) {
          await tasks[next++]();
        }
      }

      final int workers = tasks.length < 6 ? tasks.length : 6;
      if (workers > 0) {
        await Future.wait(
            List<Future<void>>.generate(workers, (_) => worker()));
      }
    } finally {
      _loading = false;
    }
  }
}

class _CategoryRail extends StatefulWidget {
  const _CategoryRail(
      {super.key,
      required this.genre,
      required this.initial,
      required this.adult,
      required this.claimed,
      required this.cardBuilder,
      required this.onOpenAll});
  final String genre;
  final List<MangaItem> initial;
  final bool adult;
  final Set<String> claimed;
  final Widget Function(MangaItem) cardBuilder;
  final void Function(List<MangaItem>) onOpenAll;
  @override
  State<_CategoryRail> createState() => _CategoryRailState();
}

class _CategoryRailState extends State<_CategoryRail> {
  late List<MangaItem> _items;
  bool _loading = false;
  bool _tried = false;
  // Infinite rail (Ruposh 2026-12-31): horizontal near-end
  // pages _categoryPage 0,1,2... until a short page; fetched
  // rows not yet shown wait in _pending so no page is lost
  // to the per-trigger add cap.
  int _nextPage = 0;
  bool _end = false;
  final List<MangaItem> _pending = <MangaItem>[];
  final Set<String> _seen = <String>{};

  @override
  void initState() {
    super.initState();
    _items = List<MangaItem>.of(widget.initial);
    for (final MangaItem i in _items) {
      _seen.add(_mangaTitleKey(i.title));
    }
    if (_items.length < 10) _fetch();
  }

  Future<void> _fetch() async {
    if (_loading || (_end && _pending.isEmpty)) return;
    _loading = true;
    _tried = true;
    int added = 0;
    int pages = 0;
    while (added < 12 && pages < 4) {
      if (_pending.isEmpty) {
        if (_end) break;
        pages++;
        final List<MangaItem> more = await _categoryPage(
            widget.genre, _nextPage,
            adult: widget.adult);
        if (!mounted) return;
        _nextPage++;
        if (more.length < 24) _end = true;
        if (more.isEmpty) break;
        _pending.addAll(more);
      }
      final MangaItem i = _pending.removeAt(0);
      if (!mangaItemMaySeat(i, adultScreen: widget.adult)) continue;
      if (widget.adult && !mangaItemExplicitAdult(i)) continue;
      if (!_seen.add(_mangaTitleKey(i.title))) continue;
      if (!widget.claimed.add(_mangaTitleKey(i.title))) continue;
      _items.add(i);
      added++;
    }
    if (!mounted) return;
    setState(() => _loading = false);
  }

  @override
  Widget build(BuildContext context) {
    if (_items.isEmpty) {
      return _tried && !_loading
          ? const SizedBox.shrink()
          : const SizedBox(height: 8);
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
        child: Row(children: [
          Expanded(
              child: _edTitle(
                  'GENRE ARCHIVES: ${widget.genre.toUpperCase()}', 19)),
          GestureDetector(
            onTap: () => widget.onOpenAll(_items),
            child: Text(_mt('SEE ALL','সব দেখাও','すべて見る'),
                style: TextStyle(
                    color: _edRed,
                    fontSize: 12,
                    fontWeight: FontWeight.w900)),
          ),
        ]),
      ),
      SizedBox(
        height: 158,
        child: NotificationListener<ScrollNotification>(
          onNotification: (ScrollNotification n) {
            if (n.depth == 0 &&
                n.metrics.axis == Axis.horizontal &&
                n.metrics.extentAfter < 500) {
              _fetch();
            }
            return false;
          },
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: _items.length,
            itemBuilder: (BuildContext c, int i) => Padding(
                padding: const EdgeInsets.only(right: 12),
                child: widget.cardBuilder(_items[i])),
          ),
        ),
      ),
    ]);
  }
}

/// Category page: grid + load-more (next MangaDex tag pages),
/// deduped, seat-checked. Many real titles per category.
class _MangaCategoryScreen extends StatefulWidget {
  const _MangaCategoryScreen(
      {required this.genre,
      required this.initial,
      required this.adult,
      required this.cardBuilder,
      this.query = '',
      this.filterId = ''});
  final String genre;
  final String query;
  final String filterId;
  final List<MangaItem> initial;
  final bool adult;
  final Widget Function(MangaItem) cardBuilder;
  @override
  State<_MangaCategoryScreen> createState() =>
      _MangaCategoryScreenState();
}

class _MangaCategoryScreenState extends State<_MangaCategoryScreen> {
  late List<MangaItem> _items;
  late final _AllSourcePager _pager;
  bool _busy = false;
  bool _done = false;
  final ScrollController _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  // Grid shorter than the screen = nothing to scroll, so the
  // scroll listener never fires; fill until scrollable or
  // every source is exhausted.
  void _maybeFill() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _busy || _done) return;
      if (_scroll.hasClients &&
          _scroll.position.maxScrollExtent < 900) {
        _more();
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _items = mangaMergeInto(<MangaItem>[], widget.initial);
    _pager = _AllSourcePager(adult: widget.adult, category: widget.genre, query: widget.query, filterId: widget.filterId);
    _more();
  }

  void _absorb(List<MangaItem> batch) {
    if (!mounted) return;
    final List<MangaItem> kept = <MangaItem>[
      for (final MangaItem i in batch)
        if (mangaItemMaySeat(i, adultScreen: widget.adult) &&
            (!widget.adult || mangaItemExplicitAdult(i)))
          i,
    ];
    setState(() {
      if (kept.isNotEmpty) _items = mangaMergeInto(_items, kept);
      _done = _pager.done;
    });
  }

  Future<void> _more() async {
    if (_busy || _done) return;
    setState(() => _busy = true);
    await _pager.loadNext(_absorb, () => mounted);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _done = _pager.done;
    });
    _maybeFill();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _edBg,
      appBar: AppBar(
        automaticallyImplyLeading: false,
        backgroundColor: _edBg,
        foregroundColor: Colors.white,
        title: _edTitle(
            '${(widget.genre.isEmpty ? 'ALL TITLES' : widget.genre).toUpperCase()} · ${_items.length} · '
            '${_pager.seatedWebsites}/${_pager.totalWebsites} websites',
            18),
      ),
      body: NotificationListener<ScrollNotification>(
        onNotification: (ScrollNotification n) {
          if (n.depth == 0 &&
              n.metrics.axis == Axis.vertical &&
              n.metrics.extentAfter < 900) {
            _more();
          }
          return false;
        },
        child: CustomScrollView(controller: _scroll, slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            sliver: SliverGrid.builder(
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: gridCols(context, target: 118),
                crossAxisSpacing: 12,
                mainAxisSpacing: 16,
                childAspectRatio: 0.54,
              ),
              itemCount: _items.length,
              itemBuilder: (BuildContext c, int i) =>
                  widget.cardBuilder(_items[i]),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 110),
              child: Center(
                child: _done
                    ? Text(_mt('No more', 'আর নেই', 'これ以上ありません'),
                        style: const TextStyle(color: _edMuted))
                    : OutlinedButton(
                        onPressed: _busy ? null : _more,
                        child: Text(_busy ? _mt('Loading…', 'Load হচ্ছে…', '読み込み中…') : _mt('Load more', 'আরো দেখাও', 'もっと見る'))),
              ),
            ),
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
  _AllSourcePager? _pager;
  String _sourceFilterId = ''; // '' = all websites mix
  final Set<String> _rowClaimed = <String>{};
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
  // Live search (Ruposh 2026-12-28): typing shows instant local
  // suggestions, then a debounced all-websites search replaces
  // them — no submit needed, no black blank while waiting.
  String _typed = '';
  Timer? _searchDebounce;
  Offset? _tapDownPos;
  DateTime? _tapDownAt;

  void _onSearchTyped(String v) {
    final String q = v.trim();
    setState(() => _typed = q);
    _searchDebounce?.cancel();
    if (q.isEmpty) {
      if (_query.isNotEmpty) {
        _searchDebounce = Timer(const Duration(milliseconds: 250), () {
          if (mounted && _box.text.trim().isEmpty) _load('');
        });
      }
      return;
    }
    // One letter: local suggestions only, never hammer every
    // website for it. Two+ letters: debounced live search.
    if (q.length < 2 || q == _query) return;
    _searchDebounce = Timer(const Duration(milliseconds: 450), () {
      if (mounted && _box.text.trim() == q && q != _query) _load(q);
    });
  }

  /// Instant suggestions from already-loaded titles while the
  /// debounced all-websites search runs: exact first, then
  /// starts-with, then contains; score breaks ties.
  List<MangaItem> _suggestions(String q) {
    String norm(String t) =>
        t.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();
    final String nq = norm(q);
    if (nq.isEmpty) return const <MangaItem>[];
    int tier(MangaItem i) {
      final String t = norm(i.title);
      if (t == nq) return 0;
      if (t.startsWith(nq)) return 1;
      if (t.contains(' $nq')) return 2;
      if (t.contains(nq)) return 3;
      return 4;
    }
    final List<MangaItem> out = _items
        .where((MangaItem i) =>
            tier(i) < 4 &&
            mangaItemMaySeat(i, adultScreen: _adultScreen) &&
            (!_adultOnly || mangaItemExplicitAdult(i)) &&
            mangaItemMatchesMode(i, _mode))
        .toList()
      ..sort((MangaItem a, MangaItem b) {
        final int t = tier(a).compareTo(tier(b));
        return t != 0 ? t : b.score.compareTo(a.score);
      });
    return out.take(24).toList();
  }

  /// Search results relevance order (exact title first, not
  /// buried under the whole mixed feed).
  List<MangaItem> _rankedResults(List<MangaItem> items) {
    if (_query.trim().isEmpty) return items;
    String norm(String t) =>
        t.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();
    final String nq = norm(_query);
    int tier(MangaItem i) {
      final String t = norm(i.title);
      if (t == nq) return 0;
      if (t.startsWith(nq)) return 1;
      if (t.contains(' $nq')) return 2;
      if (t.contains(nq)) return 3;
      // Every query word present (alt-title / word-order rows).
      if (nq.split(' ').every((String w) => t.contains(w))) return 4;
      return 5;
    }
    return List<MangaItem>.of(items)
      ..sort((MangaItem a, MangaItem b) {
        final int t = tier(a).compareTo(tier(b));
        return t != 0 ? t : b.score.compareTo(a.score);
      });
  }

  void _openSearch() {
    setState(() {
      _searchOpen = true;
      _typed = _box.text.trim();
    });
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
    if (!keepQuery && _box.text.trim().isEmpty) {
      _searchDebounce?.cancel();
      _typed = '';
      if (_query.isNotEmpty) _load('');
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
    AdultGate.enabled.addListener(_gateChanged);
    AdultGate.unlockTick.addListener(_gateChanged);
    _mangaColorTick.addListener(_colorEvidenceChanged);
    // Install the gate-close hook + metered caps before any
    // warm/prefetch work can start from detail/reader.
    mangaPrefetcher;
    mangaFontReady.then((_) {
      if (mounted) setState(() {});
    });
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
  /// seated adult Madara/Themesia + nhentai), explicit-adult
  /// rows only, gate
  /// fail-closed at every layer. Single-source filter narrows it.
  Future<List<MangaItem>> _fetchPage(String q, int page) async {
    final bool adult = _adultOnly;
    if (adult && !mangaAdultAllowed()) return <MangaItem>[];
    final List<Future<List<MangaItem>>> jobs =
        <Future<List<MangaItem>>>[];
    List<List<MangaItem>>? seatBuckets;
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
      // Seated engines from the 321 registry (Madara/Themesia
      // proven full-chain) + nhentai (adult top-10, wired not
      // live-proven): general seats join the general mix, adult
      // seats ONLY the adult-only feed with the gate open.
      // Registry jobs run bounded (8 at once, 8 s each): seating
      // more proven sources must not turn one feed page into
      // dozens of parallel website fetches on the phone.
      final List<src.MangaSourceDef> seats = <src.MangaSourceDef>[
        for (final src.MangaSourceDef def in <src.MangaSourceDef>[
          ...reg.mangaRegistrySeed,
          ...reg.mangaAdultTop10Seed,
      ...reg.mangaAdultExtraSeed,
        ])
          if ((def.engine == src.MangaEngine.madara ||
                  def.engine == src.MangaEngine.themesia ||
                  def.engine == src.MangaEngine.nhentai) &&
              (def.adultClass != src.MangaAdultClass.general) == adult &&
              (!adult || mangaAdultAllowed()))
            def,
      ];
      final List<List<MangaItem>> seatParts =
          List<List<MangaItem>>.filled(seats.length, const <MangaItem>[]);
      int seatNext = 0;
      Future<void> seatWorker() async {
        while (seatNext < seats.length) {
          final int i = seatNext++;
          final src.MangaSourceDef def = seats[i];
          final bool seatAdult =
              def.adultClass != src.MangaAdultClass.general;
          final src.MangaAdapter? a = src.mangaAdapterFor(
              def, _mangaRegistryFetch,
              adultAllowed: mangaAdultAllowed);
          if (a == null) continue;
          try {
            final List<src.MangaTitle> titles = await (q.trim().isEmpty
                    ? a.browse(page)
                    : a.search(q, page))
                .timeout(const Duration(seconds: 8));
            seatParts[i] = <MangaItem>[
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
                  lastChapter: t.latestChapter,
                ),
            ];
          } catch (_) {
            // Dead/blocked/slow seat: skipped this page, never
            // shown as working, never fails the mixed feed.
            seatParts[i] = const <MangaItem>[];
          }
        }
      }

      final int seatLanes = seats.length < 8 ? seats.length : 8;
      if (seatLanes > 0) {
        jobs.add(Future.wait(
                List<Future<void>>.generate(seatLanes, (_) => seatWorker()))
            .then((_) => <MangaItem>[
                  // Flattened only to join `jobs`; real per-seat
                  // buckets are spliced back below for round-robin.
                  for (final List<MangaItem> part in seatParts) ...part,
                ]));
      }
      // Splice marker: seat buckets replace the flattened job.
      seatBuckets = seatParts;
    }
    final List<List<MangaItem>> waited = await Future.wait(jobs);
    if (adult && !mangaAdultAllowed()) return <MangaItem>[];
    final List<List<MangaItem>> parts = <List<MangaItem>>[
      ...waited,
      ...?seatBuckets,
    ];
    // The flattened seat job (last of `waited` when seats ran)
    // duplicates the buckets; drop it so dedupe/order stay clean.
    if (parts.length > waited.length && waited.isNotEmpty) {
      parts.removeAt(waited.length - 1);
    }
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
        if (!seenTitles.add(mangaItemDedupeKey(item))) continue;
        out.add(item);
      }
    }
    return out;
  }

  void _absorbBatch(int mine, List<MangaItem> batch) {
    if (!mounted || mine != _req) return;
    final bool adult = _adultOnly;
    final List<MangaItem> kept = <MangaItem>[
      for (final MangaItem i in batch)
        if (mangaItemMaySeat(i, adultScreen: adult) &&
            (!adult || mangaItemExplicitAdult(i)))
          i,
    ];
    final bool first = _items.isEmpty;
    if (kept.isNotEmpty) {
      _items = mangaMergeInto(_items, kept);
      _busy = false;
      _note = '';
    }
    _noMore = _pager?.done ?? false;
    if (first) {
      setState(() {});
    } else {
      // Hundreds of websites answer one by one: redraw at most
      // twice a second, and not at all while this page is hidden
      // (it redraws by itself when shown again).
      _batchRedraw ??= Timer(const Duration(milliseconds: 500), () {
        _batchRedraw = null;
        if (mounted && TickerMode.of(context)) setState(() {});
      });
    }
    if (kept.isNotEmpty) mangaLoadColorEvidence(kept);
  }

  Timer? _batchRedraw;

  Future<void> _load(String q) async {
    if (_adultOnly && !mangaAdultAllowed()) return;
    final int mine = ++_req;
    _query = q;
    _genre = '';
    _fillChain = 0;
    _noMore = false;
    _pager = _AllSourcePager(
        adult: _adultOnly, query: q, filterId: _sourceFilter?.id ?? _sourceFilterId);
    setState(() {
      _items = <MangaItem>[];
      _busy = true;
      _note = '';
    });
    await _pager!.loadNext(
        (List<MangaItem> b) => _absorbBatch(mine, b),
        () => mounted && mine == _req);
    if (!mounted || mine != _req) return;
    setState(() {
      _busy = false;
      _noMore = _pager?.done ?? false;
      _note = _items.isEmpty ? mangaLastNote : '';
    });
    _maybeFillSearch();
    _loadLibrary();
  }

  void _colorEvidenceChanged() {
    if (mounted) setState(() {});
  }

  int _fillChain = 0;

  // Search/genre results too short to scroll can never hit
  // the bottom trigger: fill a bounded number of pages until
  // the grid is scrollable; bottom-scroll takes over after.
  void _maybeFillSearch() {
    if (_query.isEmpty && _genre.isEmpty) return;
    if (_busy || _moreBusy || _noMore || _fillChain >= 3) return;
    if (_visibleItems.length >= 12) return;
    _fillChain++;
    WidgetsBinding.instance
        .addPostFrameCallback((_) => _loadMore());
  }

  /// Infinite load-more: next page from every website that is
  /// not exhausted; stops only when all sources + MangaDex
  /// catalogue + probing are done. Returns false when a guard
  /// refused (busy/done/gate), true when a page ran.
  Future<bool> _loadMore() async {
    if (_moreBusy || _busy || _noMore || _pager == null) return false;
    if (_adultOnly && !mangaAdultAllowed()) return false;
    final int mine = _req;
    setState(() => _moreBusy = true);
    await _pager!.loadNext(
        (List<MangaItem> b) => _absorbBatch(mine, b),
        () => mounted && mine == _req);
    if (!mounted || mine != _req) return false;
    setState(() {
      _moreBusy = false;
      _noMore = _pager?.done ?? false;
    });
    _maybeFillSearch();
    return true;
  }


  @override
  void dispose() {
    AdultGate.enabled.removeListener(_gateChanged);
    AdultGate.unlockTick.removeListener(_gateChanged);
    _batchRedraw?.cancel();
    _mangaColorTick.removeListener(_colorEvidenceChanged);
    _searchDebounce?.cancel();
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

  void _openGrid(String title, List<MangaItem> items,
      {bool Function(MangaItem)? match}) {
    pushOnce(
        context,
        MaterialPageRoute<void>(
            builder: (_) => _MangaGridScreen(
                title: title,
                items: items,
                adult: _adultScreen,
                // SEE ALL infinite scroll: page the main feed
                // and re-filter by this section's rule; the
                // grid dedupes and stops at _noMore.
                loadMore: () async {
                  await _loadMore();
                  if (!mounted) return null;
                  final List<MangaItem> pool = match == null
                      ? _visibleItems
                      : _visibleItems.where(match).toList();
                  return (pool, _noMore);
                })));
  }

  Widget _card(MangaItem m, {double width = 128}) {
    return GestureDetector(
      onTap: () => _openDetail(m),
      child: width.isFinite
          ? SizedBox(width: width, height: width * 1.45, child: _edPoster(m))
          : SizedBox.expand(child: _edPoster(m)),
    );
  }

  Widget _wideCard(MangaItem m, {String badge = '', int tilt = 0}) {
    return GestureDetector(
      onTap: () => _openDetail(m),
      child: SizedBox(
        width: 176,
        child: Stack(fit: StackFit.expand, children: <Widget>[
          _edPaper(tilt.isEven ? -0.035 : 0.03, _edPoster(m, title: 16)),
          if (badge.isNotEmpty)
            Positioned(
              right: 0,
              top: 0,
              child: CircleAvatar(
                radius: 23,
                backgroundColor: _edRed,
                child: Text(badge,
                    textAlign: TextAlign.center,
                    style: _edHead(9)),
              ),
            ),
        ]),
      ),
    );
  }

  /// Tape card: paper sheet + masking-tape strip in the corner.
  Widget _tapeCard(MangaItem m, {int tilt = 0}) {
    return GestureDetector(
      onTap: () => _openDetail(m),
      child: SizedBox(
        width: 142,
        height: 150,
        child: Stack(children: <Widget>[
          Positioned.fill(
              child: _edPaper(
                  tilt.isEven ? -0.03 : 0.025, _edPoster(m, title: 14))),
          Positioned(
            left: -6,
            top: 4,
            child: Transform.rotate(
              angle: -0.7,
              child: Container(
                  width: 42, height: 13, color: const Color(0xCCD8D2C0)),
            ),
          ),
        ]),
      ),
    );
  }

  /// Reference vinyl card (Soundtrack & Panel Mix).
  Widget _vinylCard(MangaItem m) {
    return GestureDetector(
      onTap: () => _openDetail(m),
      child: SizedBox(
        width: 132,
        child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Stack(children: <Widget>[
                Positioned(
                  right: 0,
                  top: 8,
                  child: Container(
                    width: 84,
                    height: 84,
                    decoration: BoxDecoration(
                      color: const Color(0xFF111113),
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white24),
                    ),
                    child: const Center(
                      child: Icon(Icons.music_note,
                          color: _edRed, size: 18),
                    ),
                  ),
                ),
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: _edCover(m, width: 100, height: 100),
                ),
              ]),
              const SizedBox(height: 7),
              _edTitle(m.title.toUpperCase(), 13),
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


  /// Creator Spotlight banner: avatar initial + name + cover
  /// thumb, then the creator rail (UI parity 2026-12-28).
  Widget _creatorBanner(String name, List<MangaItem> items) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
            color: _edCard,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Colors.white24)),
        child: Row(children: <Widget>[
          CircleAvatar(
            radius: 22,
            backgroundColor: _edRed,
            child: Text(name.isEmpty ? '?' : name[0].toUpperCase(),
                style: const TextStyle(
                    color: Colors.white, fontWeight: FontWeight.w900)),
          ),
          const SizedBox(width: 12),
          Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                _edTitle(name.toUpperCase(), 17),
                Text('${items.length} titles',
                    style: const TextStyle(color: _edMuted, fontSize: 12)),
              ])),
          if (items.isNotEmpty)
            ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: _edCover(items.first, width: 42, height: 60)),
        ]),
      ),
    );
  }

  Widget _rowHead(String title, String sub, List<MangaItem> items,
      {VoidCallback? onSeeAll,
      bool hideSeeAll = false,
      bool Function(MangaItem)? gridMatch}) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 22, 16, 10),
      child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: _edTitle(title, 21, maxLines: 1)),
                    if (sub.isNotEmpty)
                      Text(sub,
                          style: const TextStyle(
                              color: _edMuted, fontSize: 12)),
                  ]),
            ),
            if (!hideSeeAll && (onSeeAll != null || items.length > 3))
              GestureDetector(
                onTap: onSeeAll ??
                        () => _openGrid(title, items, match: gridMatch),
                child: Text(_mt('SEE ALL','সব দেখাও','すべて見る'),
                    style: TextStyle(
                        color: _edRed,
                        fontSize: 12,
                        fontWeight: FontWeight.w900)),
              ),
          ]),
    );
  }

  Widget _rail(List<MangaItem> items,
      {bool numbered = false, String kind = 'card'}) {
    final double h = kind == 'wide'
        ? 138
        : kind == 'tape'
            ? 150
            : kind == 'vinyl'
                ? 152
                : numbered
                    ? 160
                    : 186;
    return SizedBox(
      height: h,
      // Rail near-end pages the main feed; sections derived
      // from it grow on the next rebuild (single-flight and
      // end guards live in _loadMore/_AllSourcePager).
      child: NotificationListener<ScrollNotification>(
        onNotification: (ScrollNotification n) {
          if (n.depth == 0 &&
              n.metrics.axis == Axis.horizontal &&
              n.metrics.extentAfter < 500) {
            _loadMore();
          }
          return false;
        },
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
                      // Huge outlined rank number overlapping
                      // the cover, reference Weekly Pulse style.
                      Text((i + 1).toString().padLeft(2, '0'),
                          style: _edHead(64).copyWith(
                              color: i == 0 ? Colors.white : Colors.white38)),
                      const SizedBox(width: 6),
                      _card(items[i], width: 108),
                    ])
              : kind == 'wide'
                  ? _wideCard(items[i],
                      badge: i == 2 ? "READERS'\nCHOICE" : '',
                      tilt: i)
                  : kind == 'tape'
                      ? _tapeCard(items[i], tilt: i)
                      : kind == 'vinyl'
                          ? _vinylCard(items[i])
                          : _card(items[i]),
        ),
        ),
      ),
    );
  }

  /// Category from EVERY website: MangaDex tag deep paging +
  /// chip/registry genre archives + background probing, merged
  /// by title. Load-more continues the same pager.

  Map<String, String>? _dexTagIds;

  /// Category page data: MangaDex titles for the canonical
  /// category (tag id resolved from the live tag list, alias
  /// matched) merged into the feed, so a category row/page is
  /// real titles from the websites, not only what happened to
  /// load in the mixed feed.
  Future<void> _loadCategory(String genre) async {
    if (genre.isEmpty) {
      _load(_box.text.trim());
      return;
    }
    if (_adultOnly && !mangaAdultAllowed()) return;
    final int mine = ++_req;
    _genre = genre;
    _query = '';
    _fillChain = 0;
    _noMore = false;
    _pager = _AllSourcePager(
        adult: _adultOnly,
        category: genre,
        filterId: _sourceFilter?.id ?? _sourceFilterId);
    setState(() {
      _items = <MangaItem>[];
      _busy = true;
      _note = '';
    });
    await _pager!.loadNext(
        (List<MangaItem> b) => _absorbBatch(mine, b),
        () => mounted && mine == _req);
    if (!mounted || mine != _req) return;
    setState(() {
      _busy = false;
      _noMore = _pager?.done ?? false;
    });
    _maybeFillSearch();
  }

  Future<void> _filterSheet() async {
    final List<String> genres = <String>{
      for (final MangaItem i in _items) ...i.tags,
    }.toList()
      ..sort();
    await showGlassMenuSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext c) => StatefulBuilder(
        builder: (BuildContext c, StateSetter setSheet) => Padding(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 28),
          child: SingleChildScrollView(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(_mt('FILTER', 'ফিল্টার', 'フィルター'), style: _edHead(20)),
                  const SizedBox(height: 14),
                  Row(children: <Widget>[
                    Expanded(
                      child: Text(
                          _mt('Hentai / 18+ only',
                              'শুধু Hentai / 18+', 'Hentai / 18+のみ'),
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
                              SnackBar(
                                  content: Text(_mt(
                                      'Turn 18+ ON and enter PIN for '
                                          'adult manga',
                                      '18+ ON করে PIN দিলে adult manga আসবে',
                                      '18+をオンにしてPINを入れるとadult mangaが表示されます'))));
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
                  Text(_mt('MODE', 'মোড', 'モード'),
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
                  Text(_mt('SOURCE', 'সোর্স', 'ソース'),
                      style: TextStyle(color: _edMuted, fontSize: 11)),
                  Wrap(spacing: 8, children: <Widget>[
                    ChoiceChip(
                      label: Text(_mt('All websites', 'সব website', 'すべてのサイト')),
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
                  Text(_mt('SORT', 'সাজানো', '並び替え'),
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
                    Text(_mt('GENRE / CATEGORY', 'ধরন / ক্যাটাগরি',
                            'ジャンル / カテゴリー'),
                        style:
                            TextStyle(color: _edMuted, fontSize: 11)),
                    Wrap(spacing: 8, runSpacing: 4, children: <Widget>[
                      ChoiceChip(
                        label: Text(_mt('All', 'সব', 'すべて')),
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
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Colors.white24),
          ),
          child: Row(children: <Widget>[
            Container(
              padding: const EdgeInsets.all(9),
              decoration: BoxDecoration(
                color: _edRed,
                borderRadius: BorderRadius.circular(6),
              ),
              child: const Icon(Icons.auto_awesome,
                  color: Colors.white, size: 20),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text('MANGAi', style: _edHead(16)),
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
    _rowClaimed.clear();
    TickerMode.of(context); // redraw when the page is shown again
    final List<MangaItem> visible = _visibleItems;
    final bool searching =
        _query.trim().isNotEmpty || _genre.isNotEmpty;
    // Live typing state: suggestions until the debounced search
    // for exactly this text has landed.
    final bool liveTyping = _searchOpen && _typed.isNotEmpty;
    final bool livePending = liveTyping &&
        (_typed != _query || (_busy && visible.isEmpty));
    final List<MangaItem> suggestions =
        livePending ? _suggestions(_typed) : const <MangaItem>[];
    final List<MangaItem> results =
        searching ? _rankedResults(visible) : visible;
    final double _kb = MediaQuery.viewInsetsOf(context).bottom;
    // Header width budget (COLORFUL overlap, Ruposh screenshot):
    // wordmark intrinsic (~170 subtitle) + search + filter + mode
    // pill overflowed the row and icons sat on the wordmark.
    // Fixed: mode pill ALL 62 / COLORFUL 104 / SKETCH 84, search
    // 40, filter 38, gap 4 (+4 slack); wordmark gets the rest,
    // clamped 96-176 and scaled down, never overlapped.
    final double _hdrW = MediaQuery.sizeOf(context).width - 32;
    final double _modeW = switch (_mode) {
      MangaMode.all => 62,
      MangaMode.colorful => 104,
      MangaMode.sketch => 84,
    };
    final double _wordW =
        (_hdrW - _modeW - 40 - 38 - 8).clamp(96.0, 176.0);
    final MangaItem? hero = visible.isEmpty ? null : visible.first;
    List<MangaItem> byTags(List<String> want) => visible
        .where((MangaItem i) => i.tags.any((String t) =>
            want.contains(t.toLowerCase())))
        .toList();
    const List<String> undergroundTags = <String>[
      'seinen', 'action', 'dark fantasy', 'horror', 'thriller',
      'martial arts', 'crime', 'psychological'
    ];
    final List<MangaItem> underground = byTags(undergroundTags);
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
        gems.isNotEmpty ? gems : visible.skip(18).toList();

    return PopScope(
      canPop: !_searchOpen,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (!didPop) _closeSearch();
      },
      child: Scaffold(
      backgroundColor: _edBg,
      // The shell Scaffold already resizes its body above the
      // keyboard. Resizing AGAIN here cut the viewport a second
      // time: it ended mid-hero and the rest of the screen was
      // a black void down to the keyboard (Ruposh screenshot).
      resizeToAvoidBottomInset: false,
      body: SafeArea(
        bottom: false,
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (PointerDownEvent e) {
            _tapDownPos = e.localPosition;
            _tapDownAt = DateTime.now();
          },
          onPointerUp: (PointerUpEvent e) {
            // A real TAP below the header reverses the morph
            // (Ruposh order); a scroll drag through live
            // results must not close search / drop keyboard.
            final Offset? d = _tapDownPos;
            final DateTime? at = _tapDownAt;
            _tapDownPos = null;
            _tapDownAt = null;
            if (!_searchOpen || d == null || at == null) return;
            final bool tap = (e.localPosition - d).distance < 14 &&
                DateTime.now().difference(at).inMilliseconds < 350;
            if (tap && e.localPosition.dy > 92) {
              _closeSearch(keepQuery: _box.text.trim().isNotEmpty);
            }
          },
          child: RefreshIndicator(
          onRefresh: () => _load(_box.text.trim()),
          // Infinite scroll (Ruposh 2026-12-31): bottom of the
          // main / search / genre page pages the all-websites
          // feed; the Load more button stays as fallback.
          // Depth 0 = this vertical page only, never the
          // horizontal rails inside it.
          child: NotificationListener<ScrollNotification>(
          onNotification: (ScrollNotification n) {
            if (n.depth == 0 &&
                n.metrics.axis == Axis.vertical &&
                n.metrics.extentAfter < 900) {
              _loadMore();
            }
            return false;
          },
          child: CustomScrollView(
            // Two frames only (Ruposh Beta 201): the visible
            // frame plus one screen of cache below; sections
            // further down build/load as he scrolls to them,
            // not all at once on entry (that was the lag).
            cacheExtent: MediaQuery.sizeOf(context).height,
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
                                  : SizedBox(
                                      width: _wordW,
                                      child: FittedBox(
                                        fit: BoxFit.scaleDown,
                                        alignment:
                                            Alignment.centerLeft,
                                        child: Column(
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
                                            maxLines: 1,
                                            softWrap: false,
                                            style: const TextStyle(
                                                color: _edMuted,
                                                fontSize: 10,
                                                letterSpacing: 1.2)),
                                      ]),
                                      ),
                                    ),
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
                                width: _searchOpen ? _hdrW - 8 : 40,
                                height: 44,
                                // ONE fresh minimal liquid-glass
                                // pill while searching, nothing
                                // else (Ruposh): translucent
                                // gradient + blur + one hairline.
                                decoration: BoxDecoration(
                                  gradient: _searchOpen
                                      ? LinearGradient(
                                          begin: Alignment.topLeft,
                                          end: Alignment.bottomRight,
                                          colors: <Color>[
                                            Colors.white
                                                .withOpacity(0.13),
                                            Colors.white
                                                .withOpacity(0.05),
                                          ],
                                        )
                                      : null,
                                  color: _searchOpen
                                      ? null
                                      : Colors.transparent,
                                  borderRadius:
                                      BorderRadius.circular(24),
                                  border: Border.all(
                                      color: _searchOpen
                                          ? Colors.white
                                              .withOpacity(0.22)
                                          : Colors.transparent),
                                ),
                                child: ClipRRect(
                                  borderRadius:
                                      BorderRadius.circular(24),
                                  child: LiquidGlass(radius: 24, sigma: _searchOpen ? 18 : 0,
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
                                              // No nested pill:
                                              // theme focusedBorder
                                              // drew a second oval
                                              // inside the glass.
                                              border: InputBorder.none,
                                              enabledBorder:
                                                  InputBorder.none,
                                              focusedBorder:
                                                  InputBorder.none,
                                              disabledBorder:
                                                  InputBorder.none,
                                              filled: false,
                                              isDense: true,
                                              contentPadding:
                                                  EdgeInsets.zero,
                                            ),
                                            onChanged: _onSearchTyped,
                                            onSubmitted: (String q) {
                                              _searchDebounce
                                                  ?.cancel();
                                              _typed = q.trim();
                                              if (q.trim() != _query) {
                                                _load(q);
                                              }
                                              _closeSearch(
                                                  keepQuery: true);
                                            },
                                          ),
                                        ),
                                        VoiceMicButton(
                                            controller: _box,
                                            mode: VoiceMode.search,
                                            size: 34,
                                            iconSize: 19,
                                            onSearch: (String q) {
                                              _searchDebounce?.cancel();
                                              _typed = q.trim();
                                              if (q.trim() != _query) {
                                                _load(q);
                                              }
                                              _closeSearch(
                                                  keepQuery: true);
                                            }),
                                        if (_box.text.isNotEmpty)
                                          IconButton(
                                            icon: const Icon(
                                                Icons.close,
                                                color: _edMuted,
                                                size: 19),
                                            onPressed: () {
                                              _searchDebounce
                                                  ?.cancel();
                                              _box.clear();
                                              setState(
                                                  () => _typed = '');
                                              _load('');
                                            },
                                          ),
                                      ])
                                    : IconButton(
                                        padding: EdgeInsets.zero,
                                        constraints:
                                            const BoxConstraints
                                                .tightFor(
                                                    width: 40,
                                                    height: 44),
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
                            ),
                          ),
                          const SizedBox(width: 4),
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
                                          padding: EdgeInsets.zero,
                                          constraints:
                                              const BoxConstraints
                                                  .tightFor(
                                                      width: 38,
                                                      height: 40),
                                          icon: const Icon(
                                              Icons.filter_list,
                                              color: Colors.white),
                                          onPressed: _filterSheet,
                                        ),
                                        GlassMenuButton<MangaMode>(
                                          initialValue: _mode,
                                          onSelected: (MangaMode m) {
                                            setState(() => _mode = m);
                                            saveMangaMode(setPref, m);
                                          },
                                          items: <GlassMenuItem<MangaMode>>[
                                            for (final MangaMode m
                                                in MangaMode.values)
                                              GlassMenuItem<MangaMode>(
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
                                            width: _modeW,
                                            padding:
                                                const EdgeInsets
                                                    .symmetric(
                                                    horizontal: 8,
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
                                                  Expanded(
                                                    child: Text(
                                                        mangaModeLabel(
                                                                _mode)
                                                            .toUpperCase(),
                                                        maxLines: 1,
                                                        overflow:
                                                            TextOverflow
                                                                .ellipsis,
                                                        textAlign:
                                                            TextAlign
                                                                .center,
                                                        style:
                                                            const TextStyle(
                                                                color: Colors
                                                                    .white,
                                                                fontWeight:
                                                                    FontWeight
                                                                        .w900,
                                                                fontSize:
                                                                    11)),
                                                  ),
                                                  const Icon(
                                                      Icons
                                                          .arrow_drop_down,
                                                      color: Colors.white,
                                                      size: 16),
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
              if (livePending && suggestions.isNotEmpty) ...<Widget>[
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          const Text('SUGGESTIONS',
                              style: TextStyle(
                                  color: _edMuted,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w900,
                                  letterSpacing: 1.4)),
                          const SizedBox(height: 6),
                          const LinearProgressIndicator(
                            minHeight: 2,
                            color: _edRed,
                            backgroundColor: Colors.white12,
                          ),
                        ]),
                  ),
                ),
                SliverList.builder(
                  itemCount: suggestions.length,
                  itemBuilder: (BuildContext c, int i) {
                    final MangaItem m = suggestions[i];
                    return ListTile(
                      dense: true,
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 2),
                      leading: ClipRRect(
                        borderRadius: BorderRadius.circular(5),
                        child:
                            _edCover(m, width: 36, height: 50),
                      ),
                      title: Text(m.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w700)),
                      subtitle: Text(
                          '${m.source} · ${_edChapterLine(m)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: _edMuted, fontSize: 11)),
                      onTap: () => _openDetail(m),
                    );
                  },
                ),
              ] else if ((_busy || livePending) &&
                  visible.isEmpty) ...<Widget>[
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                              liveTyping
                                  ? 'Searching “$_typed” · all websites…'
                                  : 'Loading manga…',
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w800)),
                          const SizedBox(height: 8),
                          const LinearProgressIndicator(
                            minHeight: 2,
                            color: _edRed,
                            backgroundColor: Colors.white12,
                          ),
                        ]),
                  ),
                ),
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
                      child: Container(
                        decoration: BoxDecoration(
                          color: _edCard,
                          border:
                              Border.all(color: Colors.white12),
                        ),
                      ),
                    ),
                  ),
                ),
              ] else if (visible.isEmpty)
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
                        '${results.length} titles · all websites mix',
                        results,
                        // Direct results in place (Ruposh):
                        // no SEE ALL extra tap on RESULTS.
                        hideSeeAll: true)),
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  sliver: SliverGrid.builder(
                    // Explicit finite cell height (cover + title
                    // block): aspect-ratio-only cells with an
                    // infinite-width card blanked this grid.
                    gridDelegate:
                        SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: gridCols(context, target: 118),
                      crossAxisSpacing: 12,
                      mainAxisSpacing: 16,
                      mainAxisExtent: _mangaGridExtent(context),
                    ),
                    itemCount: results.length,
                    itemBuilder: (BuildContext c, int i) =>
                        _card(results[i], width: double.infinity),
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
                          borderRadius: BorderRadius.circular(10),
                          child: SizedBox(
                            height: 250,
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
                                              style: _edHead(29)),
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
                                                shape: RoundedRectangleBorder(
                                                    borderRadius:
                                                        BorderRadius.circular(6)),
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
                                      BorderRadius.circular(8),
                                  border: Border.all(color: Colors.white24),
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
                          _mt('THE UNDERGROUND • RAW & UNFILTERED',
                              'আন্ডারগ্রাউন্ড • কাঁচা ও ফিল্টারছাড়া',
                              'アンダーグラウンド • 生々しく無修正'),
                          _mt('Indie, gritty, seinen manga',
                              'Indie, gritty, seinen manga',
                              'インディーで荒々しい青年manga'),
                          underground,
                          gridMatch: (MangaItem i) => i.tags.any(
                              (String t) => undergroundTags
                                  .contains(t.toLowerCase())))),
                  SliverToBoxAdapter(
                      child: _rail(underground, kind: 'wide')),
                ],
                SliverToBoxAdapter(
                    child: _rowHead(
                        _mt('WEEKLY PULSE // HOT RELEASES',
                            'সাপ্তাহিক ধারা // নতুন গরম রিলিজ',
                            '週間パルス // 話題の新作'),
                        '', visible)),
                SliverToBoxAdapter(
                    child: _rail(visible, numbered: true)),
                if (topGenres.isNotEmpty) ...<Widget>[
                  SliverToBoxAdapter(
                      child: _rowHead(
                          '${_mt('GENRE ARCHIVES', 'ধরনের আর্কাইভ', 'ジャンルアーカイブ')}: ${topGenres.first.toUpperCase()}',
                          _mt('Categories from every website',
                              'সব website থেকে ক্যাটাগরি',
                              'すべてのサイトのカテゴリー'),
                          byTags(<String>[
                            topGenres.first.toLowerCase()
                          ]),
                          onSeeAll: () => pushOnce(
                              context,
                              MaterialPageRoute<void>(
                                  builder: (_) =>
                                      _MangaCategoryScreen(
                                          genre: topGenres.first,
                                          initial: byTags(<String>[
                                            topGenres.first
                                                .toLowerCase()
                                          ]),
                                          adult: _adultOnly,
                                          cardBuilder:
                                              (MangaItem m) =>
                                                  _card(m)))))),
                  SliverToBoxAdapter(
                    child: SizedBox(
                      height: 40,
                      child: ListView(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16),
                        children: <Widget>[
                          for (final String g in topGenres)
                            Padding(
                              padding:
                                  const EdgeInsets.only(right: 8),
                              child: ChoiceChip(
                                label: Text(g),
                                selected: _genre == g,
                                backgroundColor: _edCard,
                                selectedColor: _edRed,
                                labelStyle: _edHead(13),
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(6),
                                    side: const BorderSide(color: Colors.white24)),
                                onSelected: (_) => _loadCategory(g),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  SliverToBoxAdapter(
                      child: _rail(
                          byTags(<String>[topGenres.first.toLowerCase()]),
                          kind: 'tape')),
                  for (final String g in topGenres.skip(1).take(3)) ...<Widget>[
                    SliverToBoxAdapter(
                        child: _rowHead(
                            '${_mt('GENRE ARCHIVES', 'ধরনের আর্কাইভ', 'ジャンルアーカイブ')}: ${g.toUpperCase()}',
                            '',
                            byTags(<String>[g.toLowerCase()]),
                            onSeeAll: () => pushOnce(
                                context,
                                MaterialPageRoute<void>(
                                    builder: (_) =>
                                        _MangaCategoryScreen(
                                            genre: g,
                                            initial: byTags(<String>[
                                              g.toLowerCase()
                                            ]),
                                            adult: _adultOnly,
                                            cardBuilder:
                                                (MangaItem m) =>
                                                    _card(m)))))),
                    SliverToBoxAdapter(
                        child: _rail(byTags(<String>[g.toLowerCase()]),
                            kind: 'tape')),
                  ],
                ],
                if (creators.isNotEmpty) ...<Widget>[
                  SliverToBoxAdapter(
                      child: _rowHead(
                          '${_mt('CREATOR SPOTLIGHT', 'স্রষ্টা স্পটলাইট', 'クリエイタースポットライト')}: ${creators.first.key.toUpperCase()}',
                          _mt('More from this creator',
                              'এই স্রষ্টার আরো কাজ',
                              'このクリエイターの他の作品'),
                          creators.first.value,
                          gridMatch: (MangaItem i) =>
                              i.author == creators.first.key)),
                  SliverToBoxAdapter(
                      child: _creatorBanner(
                          creators.first.key, creators.first.value)),
                  SliverToBoxAdapter(
                      child: _rail(creators.first.value, kind: 'wide')),
                ],
                if (hiddenGems.isNotEmpty) ...<Widget>[
                  SliverToBoxAdapter(
                      child: _rowHead(
                          _mt('HIDDEN GEMS // TOP RATED',
                              'লুকানো রত্ন // সেরা রেটেড',
                              '隠れた名作 // 高評価'),
                          _mt('High score, easy to miss',
                              'বেশি স্কোর, সহজে মিস হয়',
                              '高スコア、見逃しやすい'),
                          hiddenGems,
                          gridMatch: gems.isNotEmpty
                              ? (MangaItem i) => i.score >= 15
                              : null)),
                  SliverToBoxAdapter(
                      child: _rail(hiddenGems, kind: 'tape')),
                ],
                if (!searching)
                  SliverToBoxAdapter(
                      child: MangaCharactersSection(
                          adultOnly: _adultOnly)),
                if (!searching)
                  for (final String g in mangaCategories)
                    SliverToBoxAdapter(
                        child: _CategoryRail(
                      genre: g,
                      initial: byTags(<String>[g.toLowerCase()]),
                      adult: _adultOnly,
                      claimed: _rowClaimed,
                      cardBuilder: (MangaItem m) => _tapeCard(m),
                      onOpenAll: (List<MangaItem> items) => pushOnce(
                          context,
                          MaterialPageRoute<void>(
                              builder: (_) => _MangaCategoryScreen(
                                  genre: g,
                                  initial: items,
                                  adult: _adultOnly,
                                  cardBuilder: (MangaItem m) =>
                                      _card(m)))),
                    )),
                SliverToBoxAdapter(
                    child: _rowHead(
                        _adultOnly
                            ? _mt('ALL ADULT MANGA',
                                'সব ADULT MANGA', 'すべてのADULT MANGA')
                            : _mt('ALL TITLES // EVERY WEBSITE',
                                'সব টাইটেল // সব WEBSITE',
                                'すべてのタイトル // すべてのサイト'),
                        '${visible.length} titles · '
                        '${_pager?.seatedWebsites ?? 0}/${_pager?.totalWebsites ?? 0} websites live'
                        '${_pager != null && !_pager!.probeDone ? ' · checking more…' : ''}',
                        visible,
                        onSeeAll: () => pushOnce(
                            context,
                            MaterialPageRoute<void>(
                                builder: (_) => _MangaCategoryScreen(
                                    genre: '',
                                    initial: visible,
                                    adult: _adultOnly,
                                    query: _query,
                                    filterId: _sourceFilter?.id ??
                                        _sourceFilterId,
                                    cardBuilder: (MangaItem m) =>
                                        _card(m)))))),
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  sliver: SliverGrid.builder(
                    gridDelegate:
                        SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: gridCols(context, target: 118),
                      crossAxisSpacing: 12,
                      mainAxisSpacing: 16,
                      mainAxisExtent: _mangaGridExtent(context),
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
                    padding: EdgeInsets.only(
                        bottom: _kb > 0 ? 24 : 110),
                    child: Center(
                      child: OutlinedButton(
                        onPressed: _moreBusy ? null : _loadMore,
                        child: const Text('Load more'),
                      ),
                    ),
                  ),
                )
              else
                SliverToBoxAdapter(
                    child: SizedBox(height: _kb > 0 ? 24 : 110)),
            ],
          ),
          ),
          ),
        ),
      ),
      ),
    );
  }
}

class _MangaGridScreen extends StatefulWidget {
  const _MangaGridScreen(
      {required this.title,
      required this.items,
      required this.adult,
      this.loadMore});
  final String title;
  final List<MangaItem> items;
  final bool adult;
  // Infinite scroll: returns (current full section pool,
  // exhausted) after paging the main feed, or null when no
  // more can load. Null loader = exact old static grid.
  final Future<(List<MangaItem>, bool)?> Function()? loadMore;
  @override
  State<_MangaGridScreen> createState() => _MangaGridScreenState();
}

class _MangaGridScreenState extends State<_MangaGridScreen> {
  late List<MangaItem> _items;
  bool _busy = false;
  bool _done = false;
  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _items = widget.items
        .where((MangaItem i) =>
            mangaItemMaySeat(i, adultScreen: widget.adult))
        .toList();
    _done = widget.loadMore == null;
    _maybeFill();
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _maybeFill() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _busy || _done) return;
      if (_scroll.hasClients &&
          _scroll.position.maxScrollExtent < 900) {
        _loadMore();
      }
    });
  }

  Future<void> _loadMore() async {
    if (_busy || _done || widget.loadMore == null) return;
    setState(() => _busy = true);
    final (List<MangaItem>, bool)? r = await widget.loadMore!();
    if (!mounted) return;
    if (r == null) {
      setState(() {
        _busy = false;
        _done = true;
      });
      return;
    }
    final List<MangaItem> merged = mangaMergeInto(
        _items,
        r.$1.where((MangaItem i) =>
            mangaItemMaySeat(i, adultScreen: widget.adult)));
    final bool grew = merged.length > _items.length;
    setState(() {
      _items = merged;
      _busy = false;
      _done = r.$2;
    });
    // No growth and not exhausted (feed page added nothing
    // for this section, or a guard refused): wait for the
    // next scroll hit instead of chaining feed pages here.
    if (grew) _maybeFill();
  }

  @override
  Widget build(BuildContext context) {
    final List<MangaItem> visible = _items;
    return Scaffold(
      backgroundColor: _edBg,
      appBar: AppBar(
        automaticallyImplyLeading: false,
        backgroundColor: _edBg,
        foregroundColor: Colors.white,
        title: Text(widget.title, style: _edHead(17)),
      ),
      body: NotificationListener<ScrollNotification>(
        onNotification: (ScrollNotification n) {
          if (n.depth == 0 &&
              n.metrics.axis == Axis.vertical &&
              n.metrics.extentAfter < 900) {
            _loadMore();
          }
          return false;
        },
        child: GridView.builder(
        controller: _scroll,
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 110),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: gridCols(context, target: 118),
          crossAxisSpacing: 12,
          mainAxisSpacing: 16,
          mainAxisExtent: _mangaGridExtent(context),
        ),
        itemCount: visible.length,
        itemBuilder: (BuildContext c, int i) {
          final MangaItem m = visible[i];
          return GestureDetector(
            onTap: () => pushOnce(
                context,
                MaterialPageRoute<void>(
                    builder: (_) => MangaDetailScreen(
                        item: m,
                        adult: widget.adult,
                        related: visible))),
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

  Future<(MangaItem, MangaDetailData)?> _chapterFallback() async {
    final String key = mangaTitleKey(_item.title);
    Future<(MangaItem, MangaDetailData)?> tryItem(MangaItem cand) async {
      if (cand.siteId == _item.siteId && cand.id == _item.id) {
        return null;
      }
      if (mangaTitleKey(cand.title) != key) return null;
      if (!mangaItemMaySeat(cand, adultScreen: widget.adult)) {
        return null;
      }
      try {
        final MangaDetailData d = await mangaItemDetail(cand,
                adult: widget.adult)
            .timeout(const Duration(seconds: 25));
        if (d.chapters.isNotEmpty) return (cand, d);
      } catch (_) {}
      return null;
    }

    for (final MangaItem alt in _item.alternates) {
      final (MangaItem, MangaDetailData)? r = await tryItem(alt);
      if (r != null) return r;
      if (!mounted || _blocked) return null;
    }
    final List<Future<List<MangaItem>>> searches =
        <Future<List<MangaItem>>>[
      if (_item.siteId != 'mangadex')
        mangaDexSearch(_item.title, adult: widget.adult, limit: 20),
      for (final AdultSite site in mangaSites)
        if (site.id != _item.siteId && site.id != 'mangadex')
          mangaSiteSearch(site, _item.title, adult: widget.adult),
    ];
    final List<List<MangaItem>> results = await Future.wait(
        searches.map((Future<List<MangaItem>> f) =>
            f.catchError((Object _) => <MangaItem>[])));
    for (final List<MangaItem> rows in results) {
      for (final MangaItem cand in rows) {
        final (MangaItem, MangaDetailData)? r = await tryItem(cand);
        if (r != null) return r;
        if (!mounted || _blocked) return null;
      }
    }
    return null;
  }


  bool _chaptersStarted = false;

  void _loadChapters() {
    if (_chaptersStarted) return;
    _chaptersStarted = true;
    // Native only: MangaDex API feed, other sources parsed in-app.
    final Future<MangaDetailData> fut =
        mangaItemDetail(_item, adult: widget.adult);
    fut.then((MangaDetailData d) async {
      if (!mounted || _blocked) return; // gate closed mid-load
      // Adult-leak detail re-check: fetched genres/tags/description
      // are evidence too — explicit/probable evidence blocks
      // chapters when the 18+ filter is OFF or the gate is closed,
      // even if the listing row looked safe.
      final src.MangaAdultEvidence ev = src.mangaClassifyAdultEvidence(
          '${d.tags.join(' ')} ${d.description} ${_item.tags.join(' ')}');
      if (ev.needsGate && !widget.adult) {
        _item = _item.copyWith(adult: true);
        if (_blocked) {
          setState(() {
            _busy = false;
            _chapters = <MangaChapter>[];
            _note = '';
          });
          return;
        }
      }
      if (d.chapters.isEmpty) {
        // No blank chapter list: same title, another website.
        final (MangaItem, MangaDetailData)? fb =
            await _chapterFallback();
        if (!mounted || _blocked) return;
        if (fb != null) {
          final MangaItem found = fb.$1;
          d = fb.$2;
          _item = MangaItem(
            id: found.id,
            title: found.title,
            cover: found.cover.isNotEmpty ? found.cover : _item.cover,
            description: found.description.isNotEmpty
                ? found.description
                : _item.description,
            source: found.source,
            url: found.url,
            siteId: found.siteId,
            adult: found.adult,
            rating: found.rating.isNotEmpty ? found.rating : _item.rating,
            format: found.format,
            origin: found.origin,
            tags: mangaCanonicalTags(
                <String>[..._item.tags, ...found.tags, ...d.tags]),
            author:
                found.author.isNotEmpty ? found.author : _item.author,
            score: found.score > 0 ? found.score : _item.score,
            lastChapter: found.lastChapter,
            status: found.status,
            alternates: <MangaItem>[
              _item.copyWith(alternates: const <MangaItem>[]),
              ..._item.alternates,
            ],
          );
          mangaLastNote = 'Chapters from ${found.source}';
        }
      }
      setState(() {
        _chapters = d.chapters;
        _busy = false;
        _note = mangaLastNote;
        if (d.description.isNotEmpty) _desc = d.description;
        if (d.cover.isNotEmpty && _item.cover.isEmpty) {
          _cover = d.cover;
        }
        if (d.tags.isNotEmpty || d.author.isNotEmpty) {
          _item = _item.copyWith(
            tags: mangaCanonicalTags(
                <String>[..._item.tags, ...d.tags]),
            author: _item.author.isNotEmpty ? _item.author : d.author,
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

  List<MangaChapter>? _sortedFor;
  bool _sortedLatest = true;
  List<MangaChapter> _sortedCache = const <MangaChapter>[];
  List<MangaChapter>? _latestFor, _firstFor;
  MangaChapter? _latestCache, _firstCache;

  List<MangaChapter> get _sortedChapters {
    if (identical(_sortedFor, _chapters) &&
        _sortedLatest == _chaptersLatestFirst) {
      return _sortedCache;
    }
    _sortedFor = _chapters;
    _sortedLatest = _chaptersLatestFirst;
    final Map<MangaChapter, double> nums = <MangaChapter, double>{
      for (final MangaChapter c in _chapters)
        c: src.mangaChapterNumber(c.label) ?? -1
    };
    return _sortedCache = List<MangaChapter>.of(_chapters)
      ..sort((MangaChapter a, MangaChapter b) => _chaptersLatestFirst
          ? nums[b]!.compareTo(nums[a]!)
          : nums[a]!.compareTo(nums[b]!));
  }

  MangaChapter? get _latestChapter {
    if (!identical(_latestFor, _chapters)) {
      _latestFor = _chapters;
      _latestCache = _findLatest();
    }
    return _latestCache;
  }

  MangaChapter? get _firstChapter {
    if (!identical(_firstFor, _chapters)) {
      _firstFor = _chapters;
      _firstCache = _findFirst();
    }
    return _firstCache;
  }

  MangaChapter? _findLatest() {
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

  MangaChapter? _findFirst() {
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
      final List<String> pages =
          await mangaItemPages(_item, c, adult: widget.adult);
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
    final List<MangaChapter> sorted = _sortedChapters;
    final List<MangaItem> related = widget.related
        .where((MangaItem i) =>
            !(i.siteId == _item.siteId && i.id == _item.id) &&
            mangaItemMaySeat(i, adultScreen: widget.adult) &&
            i.tags.any((String t) => _item.tags.contains(t)))
        .take(18)
        .toList();
    final List<String> tabs = <String>[
      'OVERVIEW',
      _chapters.isEmpty ? 'CHAPTERS' : 'CHAPTERS (${_chapters.length})',
      if (related.isNotEmpty) 'RELATED',
    ];
    if (_tab >= tabs.length) _tab = 0;

    Widget chapterList({int? limit}) {
      if (_busy) {
        // No blank skeleton boxes: progress + source note only.
        return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              const LinearProgressIndicator(color: _edRed),
              const SizedBox(height: 10),
              Text('Loading chapters from ${_item.source}…',
                  style: const TextStyle(color: _edMuted)),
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
            automaticallyImplyLeading: false,
            backgroundColor: _edBg,
            foregroundColor: Colors.white,
            pinned: true,
            title: Text(_mt('MANGA // TITLES', 'MANGA // টাইটেল',
                  'MANGA // タイトル'),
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
                              flex: 5,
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
                                label: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                      _continue != null
                                          ? 'CONTINUE'
                                          : 'START READING',
                                      maxLines: 1,
                                      style: const TextStyle(
                                          fontWeight: FontWeight.w900)),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              flex: 4,
                              child: OutlinedButton.icon(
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
                                  label: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Text(_inLibrary
                                        ? 'IN LIBRARY'
                                        : 'ADD TO LIBRARY',
                                        maxLines: 1),
                                  ),
                                ),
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
                          if (_item.alternates.isNotEmpty) ...<Widget>[
                            const SizedBox(height: 14),
                            Text(
                                'SOURCE · ${_item.sourceCount} websites',
                                style: const TextStyle(
                                    color: _edMuted,
                                    fontSize: 11,
                                    letterSpacing: 0.8)),
                            const SizedBox(height: 8),
                            Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: <Widget>[
                                  _edTag(_item.source, red: true),
                                  for (final MangaItem alt
                                      in _item.alternates)
                                    GestureDetector(
                                      onTap: () {
                                        if (!mangaItemMaySeat(alt,
                                            adultScreen: widget.adult)) {
                                          return;
                                        }
                                        setState(() {
                                          _item = alt.copyWith(
                                              alternates: <MangaItem>[
                                                _item.copyWith(
                                                    alternates:
                                                        const <MangaItem>[]),
                                                ..._item.alternates.where(
                                                    (MangaItem a) =>
                                                        a.siteId !=
                                                            alt.siteId ||
                                                        a.id != alt.id),
                                              ]);
                                          _chapters = <MangaChapter>[];
                                          _busy = true;
                                          _chaptersStarted = false;
                                        });
                                        _loadChapters();
                                      },
                                      child: _edTag(alt.source),
                                    ),
                                ]),
                          ],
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
                            if (desc.isNotEmpty) ...<Widget>[
                              Text(_mt('SYNOPSIS', 'সারসংক্ষেপ', 'あらすじ'),
                                style: _edHead(18)),
                              const SizedBox(height: 8),
                              Text(desc,
                                  style: const TextStyle(
                                      color: Colors.white70,
                                      height: 1.45)),
                            ],
                            const SizedBox(height: 10),
                            OutlinedButton.icon(
                              onPressed:
                                  _translating ? null : _translate,
                              icon: const Icon(Icons.translate,
                                  size: 17),
                              label: Text(_mt('Translate to Bangla', 'বাংলায় অনুবাদ',
                                  'ベンガル語に翻訳')),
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
                              Text(_mt('CREATOR', 'স্রষ্টা', 'クリエイター'),
                                      style: _edHead(18)),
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
                                  child: Text(_mt('CHAPTER LIST', 'অধ্যায়ের তালিকা',
                                          'チャプターリスト'),
                                      style: _edHead(18))),
                              TextButton.icon(
                                onPressed: () => setState(() =>
                                    _chaptersLatestFirst =
                                        !_chaptersLatestFirst),
                                icon: const Icon(Icons.swap_vert,
                                    size: 16),
                                label: Text(_chaptersLatestFirst
                                    ? _mt('Latest', 'সর্বশেষ', '最新')
                                    : _mt('Oldest', 'সবচেয়ে পুরোনো',
                                        '最古')),
                              ),
                            ]),
                            chapterList(limit: 12),
                            if (_chapters.length > 12)
                              Center(
                                child: TextButton(
                                    onPressed: () =>
                                        setState(() => _tab = 1),
                                    child: Text(_mt(
                                        'See all chapters',
                                        'সব অধ্যায় দেখো',
                                        'すべてのチャプターを見る'))),
                              ),
                          ] else if (_tab == 1) ...<Widget>[
                            Row(children: <Widget>[
                              Expanded(
                                  child: Text(_mt('CHAPTER LIST', 'অধ্যায়ের তালিকা',
                                          'チャプターリスト'),
                                      style: _edHead(18))),
                              TextButton.icon(
                                onPressed: () => setState(() =>
                                    _chaptersLatestFirst =
                                        !_chaptersLatestFirst),
                                icon: const Icon(Icons.swap_vert,
                                    size: 16),
                                label: Text(_chaptersLatestFirst
                                    ? _mt('Latest', 'সর্বশেষ', '最新')
                                    : _mt('Oldest', 'সবচেয়ে পুরোনো',
                                        '最古')),
                              ),
                            ]),
                            if (_busy || _chapters.isEmpty) chapterList(),
                          ] else ...<Widget>[
                            Text(_mt('RELATED', 'সম্পর্কিত', '関連'),
                                style: _edHead(18)),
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
                        ]),
                  ),
                ]),
          ),
          if (_tab == 1 && !_busy && _chapters.isNotEmpty)
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              sliver: SliverList.builder(
                itemCount: sorted.length,
                itemBuilder: (BuildContext context, int i) {
                  final MangaChapter c = sorted[i];
                  return Column(children: <Widget>[
                    _chapterRow(
                        c,
                        latest != null &&
                            c.id == latest.id &&
                            c.url == latest.url),
                    const Divider(color: Colors.white12, height: 1),
                  ]);
                },
              ),
            ),
          const SliverToBoxAdapter(child: SizedBox(height: 110)),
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
class _MangaReaderState extends State<MangaReaderScreen>
    with SingleTickerProviderStateMixin {
  List<src.MangaPageImage> _pageImages = <src.MangaPageImage>[];
  Set<String> _pageKeys = <String>{};
  // Lag fix: cache keys precomputed once per seat (hashing the
  // URL+headers on every build/event was per-frame work), plus
  // key->index for ready/progress events (was indexWhere over
  // every page, hashing each key again).
  List<String> _pageKeyList = <String>[];
  Map<String, int> _keyIndex = <String, int>{};
  // Chrome-only page label/slider tick: roll scrolling updates
  // this instead of setState-ing the whole reader (which
  // rebuilt every visible+cacheExtent page per page crossed).
  final ValueNotifier<int> _pageTick = ValueNotifier<int>(0);
  // Loading-% badge tick: byte progress repaints only the
  // skeleton badge, never the whole reader (~7x/sec before).
  final ValueNotifier<int> _loadTick = ValueNotifier<int>(0);
  int _decodeWidth = 1080;
  // Roll prefix heights cache for _onScroll binary search
  // (was an O(pages) loop on every scroll tick).
  List<double> _heightPrefix = <double>[];
  double _heightPrefixWidth = -1;
  int _heightPrefixAspectCount = -1;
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
  src.MangaAdapter? _adapter;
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
    _zoomAnim = AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 240))
      ..addListener(() => _animStep?.call(_zoomAnim.value));
    _loadSub = mangaPrefetcher.pageLoadProgress.listen(
        (pf.MangaPageLoadProgress prog) {
      if (!mounted || !_pageKeys.contains(prog.key)) return;
      _loadProg[prog.key] = prog;
      final int pi = _keyIndex[prog.key] ?? -1;
      // Badge-only repaint; whole-reader setState here rebuilt
      // every built page ~7x/sec while the next page loaded.
      if (pi >= 0 && (pi - _page).abs() <= 1) _loadTick.value++;
    });
    _armChromeTimer();
    // Full screen from entry (Ruposh 2027-01-01): page draws
    // edge-to-edge under transparent system bars, so no black
    // strip sits above/below the page even before the first
    // tap hides the chrome. Tap-hide still goes immersiveSticky
    // (swipe from edge reveals bars briefly); dispose restores
    // the app's normal bars.
    _readerBarsStyle();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    // Page bytes landing swap skeleton slots for pages; only
    // this chapter's keys rebuild the reader.
    _readySub = mangaPrefetcher.pageReady.listen(
        (pf.MangaPageReady ready) {
      if (!mounted || !_pageKeys.contains(ready.key)) return;
      final int i = _keyIndex[ready.key] ?? -1;
      _loadProg.remove(ready.key);
      if (i >= 0) _ensureAspect(i);
      if (i < 0 || (i - _page).abs() <= 2) setState(() {});
    });
    // Decoded-page cache cap: Flutter's default 100MB of tall
    // bitmaps pressures GC on the phone (scroll jank). 64MB /
    // 48 entries keeps neighbours, evicts the far past.
    PaintingBinding.instance.imageCache.maximumSizeBytes = 128 << 20;
    PaintingBinding.instance.imageCache.maximumSize = 48;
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
        _pageKeyList = <String>[];
        _keyIndex = <String, int>{};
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
    final DateTime nowR = DateTime.now();
    if (_srcTitle != null &&
        _srcChapter != null &&
        (_lastScrollReportAt == null ||
            nowR.difference(_lastScrollReportAt!).inMilliseconds > 300)) {
      _lastScrollReportAt = nowR;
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
    _chromeTimer?.cancel();
    _immersiveTimer?.cancel();
    _tapTimer?.cancel();
    _loadSub?.cancel();
    _pageTick.dispose();
    _loadTick.dispose();
    _preview.dispose();
    // Free reader bitmaps before video playback needs memory.
    PaintingBinding.instance.imageCache.maximumSizeBytes = 64 << 20;
    _zoomAnim.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
        overlays: SystemUiOverlay.values);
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
    _pageKeyList = <String>[
      for (final src.MangaPageImage p in pages)
        pf.mangaPageCacheKey(p),
    ];
    _pageKeys = _pageKeyList.toSet();
    _keyIndex = <String, int>{
      for (int i = 0; i < _pageKeyList.length; i++)
        _pageKeyList[i]: i,
    };
    _heightPrefixWidth = -1;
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
      _modeExplicit = mode != null;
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
          _pageKeyList = <String>[];
          _keyIndex = <String, int>{};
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
        _pageKeyList = <String>[];
        _keyIndex = <String, int>{};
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
    final bool hadOverlay =
        _bubbles.isNotEmpty || _translateNote.isNotEmpty;
    void apply() {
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
    }

    if (fromScroll && _vertical && !hadOverlay) {
      // Roll fling crosses pages constantly; a whole-reader
      // setState rebuilt every visible+cache page each cross
      // (the scroll lag). Chrome listens to _pageTick instead.
      apply();
      _pageTick.value = i;
    } else {
      setState(apply);
      _pageTick.value = i;
    }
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

  List<double> _prefixHeights(double width) {
    if (_heightPrefixWidth != width ||
        _heightPrefixAspectCount != _pageAspect.length ||
        _heightPrefix.length != _pageImages.length + 1) {
      _heightPrefixWidth = width;
      _heightPrefixAspectCount = _pageAspect.length;
      _heightPrefix = List<double>.filled(_pageImages.length + 1, 0);
      for (int i = 0; i < _pageImages.length; i++) {
        _heightPrefix[i + 1] =
            _heightPrefix[i] + _pageHeight(i, width);
      }
    }
    return _heightPrefix;
  }

  double _offsetForPage(int page, double width) {
    final List<double> pre = _prefixHeights(width);
    return pre[page.clamp(0, _pageImages.length)];
  }

  void _restoreScroll() {
    if (!_vertical || _scrollRestored) return;
    _scrollRestored = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      _restoringScroll = true;
      final double width =
          MediaQuery.sizeOf(context).width * _rollScale;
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
    final double width =
          MediaQuery.sizeOf(context).width * _rollScale;
    // Binary search over cached prefix heights: this ran an
    // O(pages) loop + a progress emit (string key + hash) on
    // EVERY scroll tick.
    final List<double> pre = _prefixHeights(width);
    int lo = 0;
    int hi = _pageImages.length - 1;
    while (lo < hi) {
      final int mid = (lo + hi) ~/ 2;
      if (offset < pre[mid + 1]) {
        hi = mid;
      } else {
        lo = mid + 1;
      }
    }
    final int first = lo;
    final bool pageChanged = first != _page;
    if (pageChanged) _onPageSettled(first, fromScroll: true);
    if (_srcTitle != null && _srcChapter != null) {
      final DateTime now = DateTime.now();
      if (pageChanged ||
          _lastScrollReportAt == null ||
          now.difference(_lastScrollReportAt!).inMilliseconds >
              500) {
        _lastScrollReportAt = now;
        mangaPrefetcher.reportProgress(_session,
            title: _srcTitle!,
            chapter: _srcChapter!,
            pageIndex: _page,
            pageCount: _pageImages.length,
            scrollOffset: offset);
      }
    }
  }


  // ---- laneC-2026-12-28 reader gallery + loading % ----------
  bool _chromeVisible = true;
  bool _settingsOpen = false;
  bool _modeExplicit = false;
  Timer? _chromeTimer;
  Timer? _immersiveTimer;
  Timer? _tapTimer;
  StreamSubscription<pf.MangaPageLoadProgress>? _loadSub;
  final Map<String, pf.MangaPageLoadProgress> _loadProg =
      <String, pf.MangaPageLoadProgress>{};
  double _rollScale = 1.0;
  // Zoom preview: while fingers move only this GPU transform
  // changes; the strip is re-laid-out once, when zoom ends.
  final ValueNotifier<Matrix4?> _preview = ValueNotifier<Matrix4?>(null);
  double? _nextScale;
  double _nextPanX = 0;
  double _nextOffset = 0;

  void _previewZoom(
      double scale, double panX, Offset from, Offset to,
      {double? startOffset}) {
    final double r = scale / _rollScale;
    _nextScale = scale;
    _nextPanX = panX;
    final double off = startOffset ??
        (_scrollController.hasClients ? _scrollController.offset : 0);
    _nextOffset = (off + from.dy) * r - to.dy;
    _preview.value = Matrix4.identity()
      ..translate(panX - _rollPanX, to.dy - r * from.dy)
      ..scale(r, r);
  }

  void _commitZoom() {
    final double? next = _nextScale;
    if (next == null || !mounted) return;
    _nextScale = null;
    _preview.value = null;
    setState(() {
      _rollScale = (next - 1).abs() < 0.03 ? 1.0 : next;
      _rollPanX = _rollScale == 1.0 ? 0 : _nextPanX;
    });
    _rollPanTick.value = _rollPanX;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      _scrollController.jumpTo(_nextOffset.clamp(
          0, _scrollController.position.maxScrollExtent));
    });
  }
  double _rollPanX = 0;
  final Map<int, Offset> _pointers = <int, Offset>{};
  Offset _downPos = Offset.zero;
  DateTime? _downAt;
  bool _pinching = false;
  double _pinchStartDist = 0;
  double _pinchStartScale = 1.0;
  double _pinchStartPanX = 0;
  double _pinchStartOffset = 0;
  Offset _pinchFocal = Offset.zero;
  // Instant single tap: chrome toggles on the FIRST tap (no
  // 300ms dead wait Ruposh felt as lag); if a second tap
  // lands in the window it becomes double-tap zoom and the
  // chrome goes back to this saved state.
  bool? _chromeBeforeTap;
  // Roll pan repaint: only the translate layer rebuilds per
  // frame, not the whole reader/strip (setState pan was lag).
  final ValueNotifier<double> _rollPanTick = ValueNotifier<double>(0);
  DateTime? _lastMiddleTapAt;
  Size _readerSize = Size.zero;
  bool _rollPanLock = false;
  Offset _panLockStart = Offset.zero;
  bool _panFrameQueued = false;
  double? _pendingPanX;
  DateTime? _lastScrollReportAt;
  Offset _lastMiddleTapPos = Offset.zero;
  late final AnimationController _zoomAnim;
  void Function(double)? _animStep;

  /// Transparent system bars over the page (light icons: the
  /// reader background is black). Applied on entry and on
  /// every chrome show/hide so a swipe-revealed bar never
  /// paints a black strip over the page.
  static const SystemUiOverlayStyle _barsStyle =
      SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    systemNavigationBarColor: Colors.transparent,
    statusBarIconBrightness: Brightness.light,
    systemNavigationBarIconBrightness: Brightness.light,
    systemNavigationBarContrastEnforced: false,
  );

  void _readerBarsStyle() {
    SystemChrome.setSystemUIOverlayStyle(_barsStyle);
  }

  void _setChrome(bool visible) {
    if (!mounted) return;
    setState(() => _chromeVisible = visible);
    // Phone status bar + navigation bar hide/show WITH the
    // reader chrome (gallery immersive), never separately.
    // Hiding waits for the 320ms slide-out to finish first:
    // switching to immersive instantly shrank the top bar's
    // SafeArea inset mid-animation, so the bars looked like
    // they vanished abruptly instead of sliding (Ruposh
    // 2026-12-29). Showing restores the system bars at once
    // so the chrome slides in under them.
    _immersiveTimer?.cancel();
    if (visible) {
      // Edge-to-edge, not manual: manual takes the legacy path
      // that re-insets the window, which left the black strip
      // above the page on Ruposh's phone (2027-01-01). Bars
      // show transparent OVER the page; chrome controls keep
      // their viewPadding safe-area offsets.
      _readerBarsStyle();
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      _armChromeTimer();
    } else {
      _chromeTimer?.cancel();
      _immersiveTimer =
          Timer(const Duration(milliseconds: 340), () {
        if (!mounted || _chromeVisible) return;
        _readerBarsStyle();
        SystemChrome.setEnabledSystemUIMode(
            SystemUiMode.immersiveSticky);
      });
    }
  }

  void _armChromeTimer() {
    // No auto-hide (Ruposh 2026-12-30): chrome hides/shows
    // ONLY on a true single tap, never by itself.
    _chromeTimer?.cancel();
    _chromeTimer = null;
  }

  int get _readyCount {
    int n = 0;
    for (final String k in _pageKeyList) {
      if (mangaPrefetcher.isPageKeyCached(k, adult: _adultPages)) {
        n++;
      }
    }
    return n;
  }

  /// Loading badge (laneC): real byte % when the server gave a
  /// total, received KB otherwise (never a fake %), plus
  /// ready/total pages and the actual source name.
  Widget _loadBadge(int i) {
    final pf.MangaPageLoadProgress? prog =
        i < _pageKeyList.length ? _loadProg[_pageKeyList[i]] : null;
    final double? frac = prog?.fraction;
    final String head = frac != null
        ? '${(frac * 100).round()}%'
        : prog != null
            ? '${(prog.received / 1024).round()} KB'
            : 'Loading…';
    final String source =
        mangaSiteById(_actualSourceId)?.name ?? _actualSourceId;
    return Center(
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 36),
        padding:
            const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          color: const Color(0xD9141416),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: Colors.white24),
        ),
        child: Column(mainAxisSize: MainAxisSize.min, children: <Widget>[
          Text(head,
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 22,
                  fontWeight: FontWeight.w900)),
          const SizedBox(height: 8),
          LinearProgressIndicator(
            value: frac,
            minHeight: 4,
            backgroundColor: Colors.white24,
            color: _edRed,
          ),
          const SizedBox(height: 8),
          Text(
              'Page ${i + 1}/${_pageImages.length} · '
              '$_readyCount/${_pageImages.length} ready'
              '${source.isEmpty ? '' : ' · $source'}',
              textAlign: TextAlign.center,
              style: const TextStyle(
                  color: Colors.white70, fontSize: 11)),
        ]),
      ),
    );
  }

  void _animateZoom(void Function(double t) step) {
    _animStep = (double t) => step(Curves.easeOutCubic.transform(t));
    _zoomAnim
      ..reset()
      ..forward();
  }

  /// Clamp page-mode zoom so the scaled page never leaves a
  /// black void: cover the viewport where the page is larger,
  /// stay centred where it is smaller (zoom-out included).
  Matrix4 _clampZoom(Matrix4 m) {
    final Size vp = _readerSize;
    if (vp.isEmpty) return m;
    final double sc = m.getMaxScaleOnAxis();
    final double? aspect = _pageAspect[_page];
    double w = vp.width;
    double h = aspect == null ? vp.height : w / aspect;
    if (aspect != null && aspect >= 0.45 && h > vp.height) {
      h = vp.height;
      w = h * aspect;
    }
    double clampAxis(double t, double view, double page) {
      final double scaled = page * sc;
      if (scaled <= view) return view * (1 - sc) / 2;
      final double lo = view - sc * (view + page) / 2;
      final double hi = -sc * (view - page) / 2;
      return t.clamp(lo, hi).toDouble();
    }
    final Matrix4 out = m.clone();
    out.setTranslationRaw(
        clampAxis(m.storage[12], vp.width, w),
        clampAxis(m.storage[13], vp.height, h),
        0);
    return out;
  }

  /// Roll pan clamp: scaled strip covers viewport when zoomed
  /// (pan in [w-w*scale, 0]), centred when smaller than viewport.
  double _clampRollPan(double pan, double scale, double w) {
    if (w <= 0) return 0;
    if (scale <= 1) return w * (1 - scale) / 2;
    return pan.clamp(w - w * scale, 0.0).toDouble();
  }

  void _doubleTapZoomAt(Offset at, Size size) {
    if (_vertical) {
      final double fromS = _rollScale;
      final double fromX = _rollPanX;
      final double toS = fromS > 1.05 ? 1.0 : 2.0;
      final double toX = toS == 1.0
          ? 0
          : _clampRollPan(
              at.dx - (at.dx - fromX) * (toS / fromS), toS, size.width);
      final Offset focal = Offset(at.dx, at.dy);
      _animateZoom((double t) {
        if (!mounted) return;
        final double sc = fromS + (toS - fromS) * t;
        _previewZoom(
            sc,
            _clampRollPan(fromX + (toX - fromX) * t, sc, size.width),
            focal,
            focal);
        if (t >= 1) _commitZoom();
      });
      return;
    }
    final bool zoomed =
        _zoomController.value.getMaxScaleOnAxis() > 1.01;
    const double scale = 2.5;
    final Matrix4 from = _zoomController.value.clone();
    final Matrix4 to = zoomed
        ? Matrix4.identity()
        : _clampZoom(Matrix4.identity()
          ..translate(at.dx * (1 - scale), at.dy * (1 - scale))
          ..scale(scale));
    final Matrix4Tween tween = Matrix4Tween(begin: from, end: to);
    _animateZoom((double t) {
      if (!mounted) return;
      _zoomController.value = _clampZoom(tween.transform(t));
      if (t >= 1) setState(() => _zoomed = !zoomed);
    });
  }


  // Hand-timed tap/pinch (laneC): tap waits 260ms only to tell
  // single (chrome toggle) from double (zoom). No edge zones. Pinch in roll
  // mode zooms the WHOLE strip; page mode pinch is the
  // InteractiveViewer's, here it only suppresses the tap.
  void _onPointerDown(PointerDownEvent e) {
    // Second touch in the double-tap window kills the
    // pending chrome toggle on finger-down (gallery nav
    // flicker fix, same mechanism here).
    if (_tapTimer?.isActive ?? false) _tapTimer?.cancel();
    _pointers[e.pointer] = e.localPosition;
    if (_pointers.length == 1) {
      _panLockStart = e.localPosition;
      _downPos = e.localPosition;
      _downAt = DateTime.now();
      _pinching = false;
    } else if (_pointers.length == 2) {
      _pinching = true;
      _tapTimer?.cancel();
      final List<Offset> pts = _pointers.values.toList();
      _pinchStartDist = (pts[0] - pts[1]).distance;
      _pinchStartScale = _rollScale;
      _pinchStartPanX = _rollPanX;
      _pinchStartOffset =
          _scrollController.hasClients ? _scrollController.offset : 0;
      _pinchFocal = (pts[0] + pts[1]) / 2;
      setState(() {}); // lock scroll/swipe before fingers move
    }
  }

  void _onPointerMove(PointerMoveEvent e, Size size) {
    if (!_pointers.containsKey(e.pointer)) return;
    final Offset prevPos = _pointers[e.pointer]!;
    _pointers[e.pointer] = e.localPosition;
    if (_vertical && _pointers.length == 1 && _rollScale > 1.01) {
      // Zoomed roll: horizontal drag pans the strip; once the
      // drag is clearly horizontal, lock vertical scroll so
      // the two never fight (lag/jitter root).
      final Offset d = e.localPosition - _panLockStart;
      if (!_rollPanLock &&
          d.dx.abs() > 14 &&
          d.dx.abs() > d.dy.abs() * 1.4) {
        setState(() => _rollPanLock = true);
      }
      if (_rollPanLock) {
        // Frame-coalesced like pinch: pointer moves outrun
        // vsync and each setState rebuilt the strip.
        final double base = _pendingPanX ?? _rollPanX;
        _pendingPanX = _clampRollPan(
            base + e.localPosition.dx - prevPos.dx,
            _rollScale,
            size.width);
        if (!_panFrameQueued) {
          _panFrameQueued = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _panFrameQueued = false;
            if (!mounted || _pendingPanX == null) return;
            final double nextX = _pendingPanX!;
            _pendingPanX = null;
            if (nextX != _rollPanX) {
              _rollPanX = nextX;
              _rollPanTick.value = nextX; // translate layer only
            }
          });
        }
        return;
      }
    }
    if (!_vertical || _pointers.length != 2 || _pinchStartDist <= 0) {
      return;
    }
    final List<Offset> pts = _pointers.values.toList();
    final double dist = (pts[0] - pts[1]).distance;
    final Offset focal = (pts[0] + pts[1]) / 2;
    double next =
        (_pinchStartScale * dist / _pinchStartDist).clamp(0.35, 2.5);
    if ((next - 1).abs() < 0.03) next = 1.0; // snap exact full width
    // Measured from the pinch START (scale/pan/offset captured
    // on finger-down). The old formula used the current
    // _rollPanX/_rollScale, which the preview itself kept
    // changing — every move compounded, so the strip drifted
    // and jittered under the fingers (Ruposh 2026-12-29).
    final double panX = _clampRollPan(
        focal.dx -
            (_pinchFocal.dx - _pinchStartPanX) *
                (next / _pinchStartScale),
        next,
        size.width);
    _previewZoom(next, panX, _pinchFocal, focal,
        startOffset: _pinchStartOffset);
  }

  void _onPointerUp(PointerUpEvent e, Size size) {
    if (_rollPanLock && _pointers.length <= 1) {
      setState(() => _rollPanLock = false);
    }
    final bool wasPinching = _pinching;
    _pointers.remove(e.pointer);
    if (wasPinching && _vertical && _pointers.length < 2) _commitZoom();
    if (_pointers.isEmpty && _pinching) setState(() => _pinching = false);
    if (wasPinching || _pointers.isNotEmpty) return;
    final DateTime? downAt = _downAt;
    if (downAt == null) return;
    if (DateTime.now().difference(downAt).inMilliseconds > 350) {
      return;
    }
    if ((e.localPosition - _downPos).distance > 18) return;
    // No edge-tap page turn (Ruposh 2026-12-30): left/right
    // edge taps behave like any normal tap below — single tap
    // toggles chrome, double tap zooms, page never changes.
    final DateTime now = DateTime.now();
    final bool isDouble = _lastMiddleTapAt != null &&
        now.difference(_lastMiddleTapAt!).inMilliseconds < 260 &&
        (e.localPosition - _lastMiddleTapPos).distance < 72;
    if (isDouble) {
      // Double tap = zoom ONLY. The pending single-tap chrome
      // toggle is cancelled, so the bars never move (the old
      // toggle-then-restore was the visible lag/glitch).
      _tapTimer?.cancel();
      _lastMiddleTapAt = null;
      _chromeBeforeTap = null;
      _doubleTapZoomAt(e.localPosition, size);
      return;
    }
    _lastMiddleTapAt = now;
    _lastMiddleTapPos = e.localPosition;
    // True single tap only: wait out the short double-tap
    // window (260ms), then toggle chrome once. A second tap
    // inside the window cancels this and zooms instead.
    _tapTimer?.cancel();
    _tapTimer = Timer(const Duration(milliseconds: 260), () {
      _lastMiddleTapAt = null;
      _chromeBeforeTap = null;
      if (mounted) _setChrome(!_chromeVisible);
    });
  }

  void _onPointerCancel(PointerCancelEvent e) {
    if (_rollPanLock) setState(() => _rollPanLock = false);
    _pointers.remove(e.pointer);
    if (_vertical && _pointers.length < 2) _commitZoom();
    if (_pointers.isEmpty && _pinching) setState(() => _pinching = false);
  }

  Widget _tapLayer(Widget child) {
    return LayoutBuilder(
        builder: (BuildContext c, BoxConstraints box) {
      final Size size = Size(box.maxWidth, box.maxHeight);
      return Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: _onPointerDown,
        onPointerMove: (PointerMoveEvent e) => _onPointerMove(e, size),
        onPointerUp: (PointerUpEvent e) => _onPointerUp(e, size),
        onPointerCancel: _onPointerCancel,
        child: child,
      );
    });
  }

  void _toggleMode() {
    _modeExplicit = true;
    setState(() {
      _vertical = !_vertical;
      _rollScale = 1.0;
      _rollPanX = 0;
      _rollPanTick.value = 0;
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

  /// Aspect from the image HEADER bytes (PNG/JPEG/WebP/GIF/
  /// BMP): no bitmap decode at all. The old path resolved
  /// MemoryImage(bytes) with no size cap — a second FULL-RES
  /// decode of every page beside the painted one, the single
  /// biggest reader lag/OOM source. Returns null when the
  /// header is unknown/truncated (caller falls back).
  static int _sqrtInt(int v) {
    if (v <= 0) return 0;
    int lo = 1;
    int hi = v < 46341 ? v : 46341;
    while (lo < hi) {
      final int mid = (lo + hi + 1) ~/ 2;
      if (mid * mid <= v) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  static double? _headerAspect(Uint8List b) {
    int be32(int o) =>
        (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];
    int be16(int o) => (b[o] << 8) | b[o + 1];
    int le16(int o) => b[o] | (b[o + 1] << 8);
    int le24(int o) => b[o] | (b[o + 1] << 8) | (b[o + 2] << 16);
    int le32(int o) =>
        b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);
    double? ratio(int w, int h) =>
        (w > 0 && h > 0 && w < 100000 && h < 100000) ? w / h : null;
    try {
      if (b.length >= 24 &&
          b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E &&
          b[3] == 0x47) {
        return ratio(be32(16), be32(20)); // PNG IHDR
      }
      if (b.length >= 10 &&
          b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) {
        return ratio(le16(6), le16(8)); // GIF
      }
      if (b.length >= 26 && b[0] == 0x42 && b[1] == 0x4D) {
        return ratio(le32(18), le32(22).abs()); // BMP
      }
      if (b.length >= 21 &&
          b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 &&
          b[3] == 0x46 && b[8] == 0x57 && b[9] == 0x45 &&
          b[10] == 0x42 && b[11] == 0x50) {
        final String kind = String.fromCharCodes(b.sublist(12, 16));
        if (kind == 'VP8X' && b.length >= 30) {
          return ratio(le24(24) + 1, le24(27) + 1);
        }
        if (kind == 'VP8L' && b.length >= 25) {
          final int v = le32(21);
          return ratio((v & 0x3FFF) + 1, ((v >> 14) & 0x3FFF) + 1);
        }
        if (kind == 'VP8 ' && b.length >= 30) {
          return ratio(le16(26) & 0x3FFF, le16(28) & 0x3FFF);
        }
        return null;
      }
      if (b.length >= 4 && b[0] == 0xFF && b[1] == 0xD8) {
        int o = 2; // JPEG: walk segments to SOF0/1/2
        while (o + 9 < b.length) {
          if (b[o] != 0xFF) {
            o++;
            continue;
          }
          final int marker = b[o + 1];
          if (marker == 0xC0 || marker == 0xC1 || marker == 0xC2) {
            return ratio(be16(o + 7), be16(o + 5));
          }
          if (marker == 0xD8 || marker == 0x01 ||
              (marker >= 0xD0 && marker <= 0xD7)) {
            o += 2;
            continue;
          }
          final int len = be16(o + 2);
          if (len < 2) return null;
          o += 2 + len;
        }
      }
    } catch (_) {}
    return null;
  }

  void _seatAspect(int i, double aspect) {
    if (_pageAspect[i] == aspect) return;
    _pageAspect[i] = aspect;
    _heightPrefixWidth = -1;
    // Long-strip chapter opens in roll mode unless a mode was
    // explicitly chosen (laneC). Only this switch rebuilds;
    // plain aspect arrival no longer setStates the reader
    // (slots read the header aspect synchronously in build).
    if (!_vertical && !_modeExplicit && aspect < 0.4 && mounted) {
      setState(() => _vertical = true);
      _scrollRestored = false;
      _restoreScroll();
    }
  }

  /// Aspect from the prefetched bytes themselves — never a
  /// second download, and now never a full decode either.
  void _ensureAspect(int i) {
    if (i < 0 || i >= _pageImages.length) return;
    if (_pageAspect.containsKey(i) || !_aspectPending.add(i)) {
      return;
    }
    final Uint8List? bytes = i < _pageKeyList.length
        ? mangaPrefetcher.pageBytesPeekKey(_pageKeyList[i],
            adult: _adultPages)
        : null;
    if (bytes == null) {
      _aspectPending.remove(i);
      return; // pageReady re-asks when bytes land
    }
    final double? aspect = _headerAspect(bytes);
    if (aspect != null) {
      _aspectPending.remove(i);
      _seatAspect(i, aspect);
      return;
    }
    // Unknown header (AVIF etc.): tiny 96px decode only.
    final ImageStream stream = ResizeImage(MemoryImage(bytes),
            width: 96)
        .resolve(const ImageConfiguration());
    late final ImageStreamListener listener;
    listener = ImageStreamListener((ImageInfo info, bool _) {
      stream.removeListener(listener);
      _aspectPending.remove(i);
      final int w = info.image.width;
      final int h = info.image.height;
      if (w > 0 && h > 0 && mounted) _seatAspect(i, w / h);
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


  /// laneC-2026-12-28 translate auto-retry: on imageFetchFailed
  /// (Worker could not fetch the CDN image) retry ONCE sending
  /// the page bytes the reader already holds as imageBase64,
  /// native-capped via ocrJpegBytes. Adult gate re-checked
  /// before the retry; refusal/not-configured stay honest.
  Future<MangaPageTranslation> _translateWithRetry(
      src.MangaPageImage image, int page,
      {required bool forceRefresh}) async {
    final bool adult =
        widget.adult || _adultPages || mangaItemNeedsGate(_manga);
    Future<MangaPageTranslation> call(Uint8List? bytes) =>
        mangaTranslator.translatePage(
          imageUrl: image.url,
          isAdult: adult,
          referer: image.headers['Referer'] ??
              image.headers['referer'] ??
              (_srcChapter?.url ?? ''),
          manga: _manga.title,
          chapter: widget.chapter.label,
          page: page,
          forceRefresh: forceRefresh,
          priority: true,
          imageBytes: bytes,
        );
    try {
      return await call(null);
    } on MangaTranslateException catch (e) {
      if (e.error != MangaTranslateError.imageFetchFailed ||
          _blocked) {
        rethrow;
      }
      final Uint8List? held = mangaPrefetcher.pageBytesIfCached(
          image, adult: _adultPages);
      if (held == null || held.isEmpty) rethrow;
      Uint8List? capped = await ocrJpegBytes(held);
      capped ??= held.length <= 2400000 ? held : null;
      if (capped == null || capped.isEmpty || _blocked) rethrow;
      return call(capped);
    }
  }

  Future<void> _translateBubbleInner(
      {required bool forceRefresh}) async {
    final int page = _page;
    final src.MangaPageImage image = _pageImages[page];
    _ensureAspect(page);
    try {
      final MangaPageTranslation result =
          await _translateWithRetry(image, page,
              forceRefresh: forceRefresh);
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
  /// Paint rects for every overlay region on one page.
  /// Glitch fix 2026-12-28 (Ruposh screenshot): vertical columns
  /// were widened to 34% of page width, so a narrow caption became
  /// a giant box overlapping its neighbours with huge Bangla.
  /// Now: cover = original text rect + tiny pad; vertical widening
  /// is capped (<=1.7x original, <=26% page width); any remaining
  /// overlap shrinks the widened box back toward its original
  /// width instead of painting over the neighbouring region.
  List<Rect> _overlayRects(double pageW, double pageH) {
    final List<Rect> orig = <Rect>[];
    final List<Rect> out = <Rect>[];
    for (final MangaBubbleBox b in _bubbles) {
      final r = b.rectFor(pageW, pageH);
      final double px = (r.width * 0.03 + 1).clamp(1.0, 5.0).toDouble();
      final double py = (r.height * 0.03 + 1).clamp(1.0, 5.0).toDouble();
      Rect rect = Rect.fromLTRB(
        (r.left - px).clamp(0.0, pageW).toDouble(),
        (r.top - py).clamp(0.0, pageH).toDouble(),
        (r.left + r.width + px).clamp(0.0, pageW).toDouble(),
        (r.top + r.height + py).clamp(0.0, pageH).toDouble(),
      );
      orig.add(rect);
      final bool vertical = b.vertical || r.height > r.width * 1.9;
      if (vertical) {
        final double target =
            (rect.width * 1.7).clamp(rect.width, pageW * 0.26).toDouble();
        if (target > rect.width) {
          double left = rect.center.dx - target / 2;
          left = left.clamp(0.0, (pageW - target).clamp(0.0, pageW)).toDouble();
          rect = Rect.fromLTWH(left, rect.top, target, rect.height);
        }
      }
      out.add(rect);
    }
    // Overlap resolution: a widened box must never cover a
    // neighbour's region (its cover would erase that Bangla).
    for (int pass = 0; pass < 3; pass++) {
      for (int i = 0; i < out.length; i++) {
        for (int j = 0; j < out.length; j++) {
          if (i == j) continue;
          final Rect inter = out[i].intersect(out[j]);
          if (inter.width <= 0 || inter.height <= 0) continue;
          final double smaller = out[i].width * out[i].height <
                  out[j].width * out[j].height
              ? out[i].width * out[i].height
              : out[j].width * out[j].height;
          if (inter.width * inter.height < smaller * 0.08) continue;
          // Shrink the box that was widened beyond its original.
          final int k =
              (out[i].width - orig[i].width) >= (out[j].width - orig[j].width)
                  ? i
                  : j;
          final Rect o = out[k == i ? j : i];
          double left = out[k].left;
          double right = out[k].right;
          if (out[k].center.dx < o.center.dx) {
            right = o.left;
          } else {
            left = o.right;
          }
          if (right - left >= orig[k].width * 0.75 && right > left) {
            out[k] = Rect.fromLTRB(left, out[k].top, right, out[k].bottom);
          } else if (out[k].width > orig[k].width) {
            // Cannot fit beside the neighbour: fall back to the
            // original text rect, font will shrink instead.
            out[k] = orig[k];
          }
        }
      }
    }
    return out;
  }

  Widget _inpaintBox(MangaBubbleBox b, int index, double pageW,
      double pageH, Rect rect) {
    if (_showOriginal) {
      return Positioned(
        left: rect.left,
        top: rect.top,
        width: rect.width,
        height: rect.height,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => setState(() => _showOriginal = false),
          child: const SizedBox.expand(),
        ),
      );
    }
    final double left = rect.left;
    final double top = rect.top;
    final double width = rect.width;
    final double height = rect.height;
    final Color cover =
        (index < _inpaintBg.length ? _inpaintBg[index] : null) ??
            Colors.white;
    Color ink = b.textColorArgb != null
        ? Color(b.textColorArgb!)
        : (cover.computeLuminance() > 0.55
            ? Colors.black
            : Colors.white);
    if ((ink.computeLuminance() - cover.computeLuminance()).abs() <
        0.3) {
      ink = cover.computeLuminance() > 0.55
          ? Colors.black
          : Colors.white;
    }
    final double pad = (width * 0.04).clamp(2.0, 6.0).toDouble();
    // Font cap tied to page width: printed manga text is small;
    // the old 42px cap let a widened box render giant Bangla.
    final double cap = (pageW * 0.042).clamp(9.0, 18.0).toDouble();
    final double fontSize = _fitFontSize(
        b.translated, width - pad * 2, height - pad, cap);
    return Positioned(
      left: left,
      top: top,
      width: width,
      height: height,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _showOriginal = true),
        child: ColoredBox(
          color: cover,
          child: Padding(
            padding:
                EdgeInsets.symmetric(horizontal: pad, vertical: pad / 2),
            child: Center(
              child: Text(
                b.translated,
                textAlign: TextAlign.center,
                softWrap: true,
                overflow: TextOverflow.clip,
                // Fit math assumes unscaled text; the device font
                // scale must not blow the Bangla out of its region.
                textScaler: TextScaler.noScaling,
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
  double _fitFontSize(String text, double maxW, double maxH, double cap) {
    if (maxW <= 4 || maxH <= 4) return 6;
    final String key = '$text|${maxW.round()}|${maxH.round()}|${cap.round()}';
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

    double lo = 5.5;
    double hi = cap.clamp(5.5, 18.0).toDouble();
    if (hi < lo) hi = lo;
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
    // Even 5.5px overflows a tiny rect: keep 5.5 and clip
    // (TextOverflow.clip) rather than spill over the artwork.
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
    // Dominant-colour (mode) histogram INSIDE the text rect only.
    // The old median of rings inside+outside mixed the black panel
    // border into a white bubble and painted a grey cover
    // (Ruposh screenshot 2026-12-28). Inside a bubble the
    // background is the most common colour; glyphs are the
    // minority. A black caption box modes to black, correctly.
    final Map<int, int> hist = <int, int>{};
    final Map<int, List<int>> sums = <int, List<int>>{};
    const int steps = 28;
    // Inset 10% so bubble outline / panel border stays out.
    final double x0 = b.x + b.w * 0.10;
    final double y0 = b.y + b.h * 0.10;
    final double x1 = b.x + b.w * 0.90;
    final double y1 = b.y + b.h * 0.90;
    int total = 0;
    for (int i = 0; i <= steps; i++) {
      for (int j = 0; j <= steps; j++) {
        final double nx = x0 + (x1 - x0) * i / steps;
        final double ny = y0 + (y1 - y0) * j / steps;
        final int x = (nx * iw).floor().clamp(0, iw - 1).toInt();
        final int y = (ny * ih).floor().clamp(0, ih - 1).toInt();
        final int o = (y * iw + x) * 4;
        if (o + 3 >= data.lengthInBytes) continue;
        if (data.getUint8(o + 3) < 128) continue;
        final int r = data.getUint8(o);
        final int g = data.getUint8(o + 1);
        final int bl = data.getUint8(o + 2);
        final int key = ((r >> 5) << 6) | ((g >> 5) << 3) | (bl >> 5);
        hist[key] = (hist[key] ?? 0) + 1;
        final List<int> acc = sums.putIfAbsent(key, () => <int>[0, 0, 0]);
        acc[0] += r;
        acc[1] += g;
        acc[2] += bl;
        total++;
      }
    }
    if (total < 40 || hist.isEmpty) return null;
    int bestKey = hist.keys.first;
    for (final MapEntry<int, int> e in hist.entries) {
      if (e.value > hist[bestKey]!) bestKey = e.key;
    }
    // The dominant colour must actually dominate; a busy art
    // background has no flat cover colour — fall back to the
    // model hint / white-out instead of a wrong flat patch.
    if (hist[bestKey]! < total * 0.28) return null;
    final List<int> acc = sums[bestKey]!;
    final int n = hist[bestKey]!;
    return Color.fromARGB(
        255, acc[0] ~/ n, acc[1] ~/ n, acc[2] ~/ n);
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
            cacheWidth: 216,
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
    // laneC-2026-12-28: full-width fitWidth everywhere (a long
    // strip never shrinks to a contain column); tall page-mode
    // pages scroll vertically at full width; skeleton carries
    // the real loading-% badge.
    final Uint8List? bytes = i < _pageKeyList.length
        ? mangaPrefetcher.pageBytesPeekKey(_pageKeyList[i],
            adult: _adultPages)
        : null;
    if (bytes == null) {
      final Widget skeleton = GestureDetector(
        onTap: () => _retryPage(i),
        child: Stack(fit: StackFit.expand, children: <Widget>[
          _coverSkeleton(),
          // Badge repaints alone on byte progress.
          ValueListenableBuilder<int>(
            valueListenable: _loadTick,
            builder: (BuildContext c, int _, Widget? __) =>
                _loadBadge(i),
          ),
        ]),
      );
      return vertical
          ? AspectRatio(
              aspectRatio: _pageAspect[i] ?? 0.66, child: skeleton)
          : skeleton;
    }
    // Header aspect synchronously (no decode, no layout jump
    // when _ensureAspect lands later).
    double? slotAspect = _pageAspect[i];
    if (slotAspect == null) {
      slotAspect = _headerAspect(bytes);
      if (slotAspect != null) _pageAspect[i] = slotAspect;
    }
    // Decode cap: ~1.15x screen pixels wide AND ~5MP total.
    // Before: 1.5x/1920 wide with no pixel cap — a tall strip
    // decoded to 1600x8000+ (50MB+ bitmap) per built page.
    int decodeW = _decodeWidth;
    if (slotAspect != null && slotAspect > 0) {
      final int byPixels =
          _sqrtInt((4000000 * slotAspect).round());
      if (byPixels < decodeW) decodeW = byPixels.clamp(640, 1920);
    }
    Widget pageImage = Image.memory(
      bytes,
      fit: BoxFit.fitWidth,
      width: double.infinity,
      gaplessPlayback: true,
      cacheWidth: decodeW,
      filterQuality: FilterQuality.medium,
      errorBuilder: (BuildContext c, Object e, StackTrace? s) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _onDecodeError(i);
        });
        return _coverSkeleton();
      },
    );
    if (_enhance) {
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
    final double? aspect = slotAspect;
    if (!showBoxes || aspect == null) {
      if (vertical) {
        return aspect == null
            ? pageImage
            : AspectRatio(aspectRatio: aspect, child: pageImage);
      }
      if (aspect != null && aspect < 0.45) {
        // Tall strip in page mode: full width, scrolls inside.
        return SingleChildScrollView(
          physics: const ClampingScrollPhysics(),
          child: AspectRatio(aspectRatio: aspect, child: pageImage),
        );
      }
      return LayoutBuilder(
          builder: (BuildContext c, BoxConstraints box) {
        double w = box.maxWidth;
        if (aspect != null && w / aspect > box.maxHeight) {
          w = box.maxHeight * aspect;
        }
        return Center(
            child: SizedBox(
                width: w,
                child: aspect == null
                    ? pageImage
                    : AspectRatio(
                        aspectRatio: aspect, child: pageImage)));
      });
    }
    return LayoutBuilder(
        builder: (BuildContext c, BoxConstraints box) {
      double w = box.maxWidth;
      double h = w / aspect;
      final bool tall = !vertical && aspect < 0.45;
      if (!vertical && !tall && h > box.maxHeight) {
        h = box.maxHeight;
        w = h * aspect;
      }
      final List<Rect> rects = _overlayRects(w, h);
      final Widget framed = SizedBox(
        width: w,
        height: h,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            pageImage,
            for (int b = 0; b < _bubbles.length; b++)
              _inpaintBox(_bubbles[b], b, w, h, rects[b]),
          ],
        ),
      );
      if (tall) {
        return SingleChildScrollView(
            physics: const ClampingScrollPhysics(), child: framed);
      }
      return Center(child: framed);
    });
  }

  Widget _pageReader() {
    // laneC-2026-12-28 gallery page mode: pinch maxScale 5,
    // swipe locked while zoomed, neighbours pre-built, tap
    // layer for edge prev/next + middle chrome/double zoom.
    return _tapLayer(LayoutBuilder(
        builder: (BuildContext c, BoxConstraints box) {
      _readerSize = Size(box.maxWidth, box.maxHeight);
      return PageView.builder(
      controller: _controller,
      allowImplicitScrolling: true,
      physics: (_zoomed || _pinching)
          ? const NeverScrollableScrollPhysics()
          : const PageScrollPhysics(),
      itemCount: _pageImages.length,
      onPageChanged: (int i) => _onPageSettled(i),
      itemBuilder: (BuildContext context, int i) {
        // Only the settled page is zoomable; neighbours stay
        // plain (one shared controller transforming 3 built
        // pages was lag + wrong-page zoom).
        if (i != _page) {
          return RepaintBoundary(child: _pageSlot(i, vertical: false));
        }
        return InteractiveViewer(
          transformationController: _zoomController,
          minScale: 0.5,
          maxScale: 4,
          boundaryMargin: EdgeInsets.zero,
          clipBehavior: Clip.hardEdge,
          panEnabled: _zoomed,
          onInteractionStart: (ScaleStartDetails d) {
            // Pinch (Ruposh 2026-12-31): no setState mid-pinch;
            // rebuilding InteractiveViewer under the fingers
            // reset its scale recogniser and the pinch died.
            // PageView already locked by _pinching (tap layer);
            // _zoomed settles in onInteractionEnd below.
          },
          onInteractionUpdate: (_) {},
          onInteractionEnd: (_) {
            double s = _zoomController.value.getMaxScaleOnAxis();
            if (s < 1.05) {
              _zoomController.value = Matrix4.identity();
              s = 1;
            } else {
              _zoomController.value = _clampZoom(_zoomController.value);
            }
            final bool z = s > 1.01;
            if (z != _zoomed) setState(() => _zoomed = z);
          },
          child: RepaintBoundary(child: _pageSlot(i, vertical: false)),
        );
      },
      );
    }));
  }

  Widget _verticalReader() {
    // laneC-2026-12-28 roll mode: zero-gap full-width strip,
    // whole-roll pinch/double zoom (tap layer Listener, never
    // steals one-finger roll), cacheExtent preload ahead.
    return _tapLayer(LayoutBuilder(
        builder: (BuildContext c, BoxConstraints box) {
      final double w = box.maxWidth;
      return ClipRect(
        child: ValueListenableBuilder<double>(
          valueListenable: _rollPanTick,
          builder: (BuildContext c, double pan, Widget? child) =>
              Transform.translate(
                  offset: Offset(_clampRollPan(pan, _rollScale, w), 0),
                  child: child),
          // OverflowBox, not Align+SizedBox: Align loosened but
          // still capped the child at viewport width, so the
          // strip never actually widened on zoom — double-tap
          // only panned it left and the right half went black
          // (phone screenshot 2026-12-28). OverflowBox lets the
          // strip be w*scale wide inside the viewport.
          child: OverflowBox(
            alignment: Alignment.topLeft,
            minWidth: w * _rollScale,
            maxWidth: w * _rollScale,
            minHeight: box.maxHeight,
            maxHeight: box.maxHeight,
            child: ValueListenableBuilder<Matrix4?>(
              valueListenable: _preview,
              builder: (BuildContext c, Matrix4? m, Widget? child) =>
                  Transform(
                      transform: m ?? Matrix4.identity(), child: child),
              child: SizedBox(
              width: w * _rollScale,
              height: box.maxHeight,
              child: NotificationListener<UserScrollNotification>(
                onNotification: (UserScrollNotification n) {
                  _restoringScroll = false;
                  return false;
                },
                child: ListView.builder(
                  controller: _scrollController,
                  padding: EdgeInsets.zero,
                  cacheExtent: box.maxHeight * 1.5,
                  physics: (_pinching || _rollPanLock)
                      ? const NeverScrollableScrollPhysics()
                      : const ClampingScrollPhysics(),
                  itemCount: _pageImages.length,
                  itemBuilder: (BuildContext context, int i) =>
                      RepaintBoundary(
                          child: _pageSlot(i, vertical: true)),
                ),
              ),
            ),
            ),
          ),
        ),
      );
    }));
  }


  void _jumpToPage(int i) {
    if (_pageImages.isEmpty) return;
    final int target = i.clamp(0, _pageImages.length - 1);
    if (_vertical) {
      if (_scrollController.hasClients) {
        final double w =
            MediaQuery.sizeOf(context).width * _rollScale;
        _scrollController.jumpTo(_offsetForPage(target, w).clamp(
            0, _scrollController.position.maxScrollExtent));
      }
      _onPageSettled(target, fromScroll: true);
    } else {
      _controller?.jumpToPage(target);
    }
  }

  void _readerSettings() {
    _settingsOpen = true;
    showGlassMenuSheet<void>(
      context: context,
      builder: (BuildContext c) => StatefulBuilder(
        builder: (BuildContext c, StateSetter setSheet) => Padding(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 28),
          child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(_mt('READER SETTINGS', 'রিডার সেটিংস', 'リーダー設定'),
                    style: _edHead(18)),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(_mt('Quality enhancer', 'কোয়ালিটি এনহ্যান্সার',
                          '画質エンハンサー'),
                      style: TextStyle(color: Colors.white)),
                  subtitle: Text(
                      _mt(
                          'Contrast + colour lift on full-quality pages',
                          'পূর্ণ কোয়ালিটির পেজে contrast + রঙ বাড়ানো',
                          'フル画質ページのコントラスト＋色補正'),
                      style: TextStyle(color: _edMuted, fontSize: 12)),
                  value: _enhance,
                  activeColor: _edRed,
                  onChanged: (bool v) {
                    setSheet(() {});
                    setState(() => _enhance = v);
                    setPref('mangaEnhance', v ? '1' : '0');
                  },
                ),
                Text(_mt('Brightness', 'উজ্জ্বলতা', '明るさ'),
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
                  title: Text(_mt('Vertical reading', 'উল্লম্ব পড়া', '縦読み'),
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
                  title: Text(_mt('Translate page to Bangla',
                          'পেজ বাংলায় অনুবাদ', 'ページをベンガル語に翻訳'),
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
                  title: Text(_mt('Download chapter', 'অধ্যায় ডাউনলোড',
                          'チャプターをダウンロード'),
                      style: TextStyle(color: Colors.white)),
                  onTap: () {
                    Navigator.of(c).pop();
                    _downloadChapter();
                  },
                ),
              ]),
        ),
      ),
    ).whenComplete(() {
      _settingsOpen = false;
      _armChromeTimer();
    });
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

    // laneC-2026-12-28: reader full-screen underneath, top and
    // bottom chrome are sliding overlays (no layout jump);
    // middle tap hides them AND the phone status/navigation
    // bars (immersiveSticky), tap again restores everything.
    final MediaQueryData mq = MediaQuery.of(context);
    _decodeWidth = (mq.size.width * mq.devicePixelRatio * 1.15)
        .round()
        .clamp(900, 1440);
    final int ready = _readyCount;
    final int loadedPct = _pageImages.isEmpty
        ? 0
        : (ready * 100 / _pageImages.length).round();
    // AnnotatedRegion (not imperative style alone): the
    // underlying route's region can overwrite the style
    // during the push transition and nothing reapplies it
    // until the first tap. Region wins every frame and
    // auto-restores the app's bars on pop.
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: _barsStyle,
      child: Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: <Widget>[
          Positioned.fill(
            child: _busy && _pageImages.isEmpty
                ? _coverSkeleton()
                : _pageImages.isEmpty
                    ? Center(
                        child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 24),
                              child: Text(
                                  _error.isEmpty
                                      ? 'Pages could not be loaded'
                                      : _error,
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                      color: Colors.white)),
                            ),
                            TextButton(
                                onPressed: () => _load(retry: true),
                                child: const Text('Try again')),
                          ]))
                    : _vertical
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
            AnimatedPositioned(
              duration: const Duration(milliseconds: 320),
              curve: Curves.easeInOutCubic,
              left: 0,
              right: 0,
              bottom: (_chromeVisible ? 118 : 24) +
                  mq.viewPadding.bottom,
              child: Container(
                color: Colors.black87,
                padding: const EdgeInsets.symmetric(
                    horizontal: 12, vertical: 8),
                child: Text(_translateNote,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white)),
              ),
            ),
          Positioned(
            left: 0,
            right: 0,
            top: 0,
            // Ruposh 2026-12-29: tap = bars slide smoothly out
            // of the screen (top up, bottom down) with a fade,
            // never vanish abruptly; tap again slides them
            // back. Transform/opacity only, no layout jump.
            child: IgnorePointer(
              ignoring: !_chromeVisible,
              child: AnimatedSlide(
                duration: const Duration(milliseconds: 320),
                curve: Curves.easeInOutCubic,
                // Settle rebuild: LiquidGlass re-measures its
                // rect after the slide (shader rim position).
                onEnd: () {
                  if (mounted) setState(() {});
                },
                offset: _chromeVisible
                    ? Offset.zero
                    : const Offset(0, -1.25),
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 320),
                  curve: Curves.easeInOutCubic,
                  opacity: _chromeVisible ? 1 : 0,
            // Page label follows _pageTick (roll scroll does
            // not setState the whole reader any more).
            child: ValueListenableBuilder<int>(
              valueListenable: _pageTick,
              builder: (BuildContext c, int _, Widget? __) =>
                  // Ruposh 2026-12-29: dark as before, liquid
                  // glass added on top of the dark tint (70%
                  // black, labels stay readable over page text).
                  LiquidGlass(
              radius: 0,
              sigma: 14,
              child: Container(
              color: const Color(0x85000000), // dark kept (Ruposh), lighter so the glass bend reads
              // viewPadding (not SafeArea/padding): the status
              // bar inset stays frozen while immersive toggles,
              // so the bar height cannot jump mid-slide.
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                    14, mq.viewPadding.top, 0, 0),
                child: Row(children: <Widget>[
                  Expanded(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(_manga.title.toUpperCase(),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 16,
                                  fontWeight: FontWeight.w900)),
                          Text(
                              '${widget.chapter.label.toUpperCase()} // PAGE ${_page + 1}/${_pageImages.length} · $loadedPct% loaded',
                              style: const TextStyle(
                                  color: _edMuted,
                                  fontSize: 10,
                                  letterSpacing: 1)),
                        ]),
                  ),
                  IconButton(
                    tooltip: 'Bookmark this page',
                    icon: Icon(
                        _bookmarked
                            ? Icons.bookmark
                            : Icons.bookmark_border,
                        color: Colors.white),
                    onPressed: () {
                      mangaLibrarySave(_manga, widget.chapter,
                          _page, widget.adult);
                      setState(() => _bookmarked = true);
                      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                          content: Text(_mt(
                              'Bookmarked — find it in Continue Reading',
                              'Bookmarked — Continue Reading-এ পাবে',
                              'ブックマーク済み — Continue Readingで見つかります'))));
                    },
                  ),
                  IconButton(
                    tooltip: 'Translate to Bangla',
                    icon: const Icon(Icons.translate,
                        color: Colors.white),
                    onPressed:
                        _translating ? null : _translateBubble,
                  ),
                  IconButton(
                    tooltip: 'Reader settings',
                    icon: const Icon(Icons.settings,
                        color: Colors.white),
                    onPressed: _readerSettings,
                  ),
                ]),
              ),
              ),
                  ),
            ),
                ),
              ),
            ),
          ),
          if (_pageImages.isNotEmpty)
          Positioned(
            left: 10,
            right: 10,
            // Edge-to-edge: keep the pill above the gesture bar
            // (viewPadding is frozen while immersive toggles).
            bottom: 12 + mq.viewPadding.bottom,
            child: IgnorePointer(
              ignoring: !_chromeVisible,
              child: AnimatedSlide(
                duration: const Duration(milliseconds: 320),
                curve: Curves.easeInOutCubic,
                onEnd: () {
                  if (mounted) setState(() {});
                },
                offset: _chromeVisible
                    ? Offset.zero
                    : const Offset(0, 1.35),
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 320),
                  curve: Curves.easeInOutCubic,
                  opacity: _chromeVisible ? 1 : 0,
            child: ValueListenableBuilder<int>(
              valueListenable: _pageTick,
              builder: (BuildContext c, int _, Widget? __) =>
                  LiquidGlass(
              radius: 22,
              sigma: 14,
              child: Container(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
              decoration: BoxDecoration(
                color: const Color(0x85141416),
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
                              : () => _openChapter(prevChapter)),
                      const SizedBox(width: 8),
                      Expanded(
                        child: pill(
                            widget.chapter.label.toUpperCase(), null,
                            current: true),
                      ),
                      const SizedBox(width: 8),
                      pill(
                          nextChapter == null
                              ? 'NEXT ›'
                              : '${nextChapter.label.toUpperCase()} ›',
                          nextChapter == null
                              ? null
                              : () => _openChapter(nextChapter)),
                    ]),
                    Row(children: <Widget>[
                      Text('${_page + 1} / ${_pageImages.length}',
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                              fontWeight: FontWeight.w800)),
                      Expanded(
                        child: SliderTheme(
                          data: SliderTheme.of(context).copyWith(
                            trackHeight: 2.5,
                            thumbShape: const RoundSliderThumbShape(
                                enabledThumbRadius: 6),
                          ),
                          child: Slider(
                            value: _page.clamp(0, (_pageImages.length - 1).clamp(0, 100000)).toDouble(),
                            min: 0,
                            max: (_pageImages.length - 1).clamp(1, 100000).toDouble(),
                            activeColor: _edRed,
                            inactiveColor: Colors.white24,
                            onChanged: (double v) =>
                                _jumpToPage(v.round()),
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Brightness',
                        icon: const Icon(Icons.brightness_6,
                            color: Colors.white, size: 19),
                        onPressed: _readerSettings,
                      ),
                      if (actualName.isNotEmpty &&
                          _actualSourceId != _manga.siteId)
                        Text(actualName,
                            style: const TextStyle(
                                color: _edMuted, fontSize: 11)),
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
            ),
                ),
              ),
            ),
          ),
        ],
      ),
      ),
    );
  }
}
