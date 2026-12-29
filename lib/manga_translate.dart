// Manga bubble translation for Onair Flutter — STAGED, not wired.
// Lane D, 2026-12-28; lane G inpaint fields merged 2026-12-28;
// lane D recheck fixes 2026-12-28 (coord clamping, overlap dedupe,
// cache v3, force-refresh, priority queue, timeouts).
// NO PUSH, layout NOT final: this is the data layer only (text
// region model + Worker client + cache + limits). No widgets
// here; manga.dart owns painting. Ruposh lane G: NO bubble/pill
// UI — the original text region is covered (inpaint/white-out
// with the sampled page background) and the Bangla is rendered
// directly in that same place, no border/shadow/radius.
//
// Ruposh rule (2026-12-28): manga translate uses Groq models, NOT
// Gemini. The existing client spec in adult_fetch.dart
// (workerMangaOcrBangla, POST $adultWorkerUrl/manga-ocr,
// route 'manga-ocr-v1') assumed a Gemini-vision Worker route that
// was never added Worker-side (checked 2026-12-28: no /manga-ocr
// route in the workspace copies of the onair-ai Worker). This file
// supersedes that spec: same endpoint, route 'manga-ocr-v2',
// Groq vision only, no Gemini fallback anywhere. The Worker half is
// staged separately in ../../worker/manga-ocr-worker-patch.js
// (not deployed).
//
// Model reality check (Groq docs, crawled 2026-12-27):
// console.groq.com/docs/vision lists qwen/qwen3.8-27b as the vision
// model (JSON mode, OCR, 20 MB image-URL limit, max 3 images) plus
// meta-models/muse-spark-open in limited preview. The Llama vision
// models are gone: meta-llama/llama-4-scout-17b-16e-instruct was
// shut down 2026-07-17 (Groq changelog) and Maverick is no longer
// on the vision page. So the model name lives Worker-side only
// (env GROQ_VISION_MODEL, default qwen/qwen3.8-27b): if a Llama
// vision model returns to Groq, Ruposh switches it in the Worker
// with no app update. The app never sends a model name and never
// holds a key (secret name only: GROQ_KEYS, already the onair-ai
// Worker's Groq pool).
//
// Rules baked in:
//  - Fail-closed: any doubt (bad JSON, invalid boxes, refusal,
//    rate limit, gate closed mid-flight) throws a typed error and
//    paints nothing. Empty-but-ok (page has no text) is a success
//    with zero bubbles, distinct from an error.
//  - Adult pages translate only while the adult gate is open,
//    checked before the request AND after it returns (gate closing
//    mid-flight discards the result, same as manga.dart today).
//  - Cache per page image + language, in-memory LRU + injected
//    persistent store (manga.dart binds bridge prefs; keys reuse
//    the existing mangaOcr: prefix so its LRU pruning covers them).
//  - Client rate limit: one request in flight, queued, minimum
//    spacing + per-minute cap. The Worker enforces its own limit
//    and answers 429; the app surfaces retryAfter, never retries
//    in a loop burning Groq quota.

import 'bridge.dart' show appCheckHeaders;
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data' show Uint8List;

import 'manga_sources.dart' show MangaFetch, MangaHttpResult;

/// Target language for bubble translation. Source language is
/// whatever is printed on the page (ja/ko/zh/en/...); the Worker
/// prompt OCRs it as-is and translates.
enum MangaTranslateLang { bangla, english }

extension MangaTranslateLangCode on MangaTranslateLang {
  String get code => this == MangaTranslateLang.bangla ? 'bn' : 'en';
}

/// What kind of printed text a region holds. Inpaint painting may
/// treat sfx/sign differently (or skip them) — layout decision,
/// not made here.
enum MangaBubbleKind { bubble, caption, sfx, sign, unknown }

MangaBubbleKind _kindOf(Object? v) {
  switch (v is String ? v.trim().toLowerCase() : v) {
    case 'bubble':
      return MangaBubbleKind.bubble;
    case 'caption':
      return MangaBubbleKind.caption;
    case 'sfx':
      return MangaBubbleKind.sfx;
    case 'sign':
      return MangaBubbleKind.sign;
    default:
      return MangaBubbleKind.unknown;
  }
}

/// One translated text region on a page. Coordinates are normalized
/// 0..1 against the page image (x,y = top-left), so the inpaint
/// cover + Bangla scale with any rendered page size/zoom without
/// recompute. (Class name kept from lane D to avoid churn; it is a
/// text REGION, not a bubble widget — lane G paints no bubble.)
class MangaBubbleBox {
  const MangaBubbleBox({
    required this.x,
    required this.y,
    required this.w,
    required this.h,
    required this.original,
    required this.translated,
    this.kind = MangaBubbleKind.bubble,
    this.order = 0,
    this.bgColorArgb,
    this.textColorArgb,
    this.vertical = false,
  });

  final double x;
  final double y;
  final double w;
  final double h;

  /// OCR'd source text, exactly as printed (may be '' if the model
  /// translated without echoing the source — still paintable).
  final String original;

  /// Bangla (common spoken style) or English, per request lang.
  final String translated;
  final MangaBubbleKind kind;

  /// Reading order on the page, 0-based, as returned by the model.
  final int order;

  /// Lane G inpaint hints, OPTIONAL and model-reported: the page
  /// background colour behind the printed text and the printed
  /// text colour, as ARGB ints. Null when the Worker/model did not
  /// send them (current Worker does not) — manga.dart then samples
  /// the page image's edge pixels around the rect itself, and
  /// falls back to white-out only if sampling is unavailable.
  final int? bgColorArgb;
  final int? textColorArgb;

  /// Printed text runs vertically (e.g. Japanese tategaki).
  /// Bangla is never rendered glyph-by-glyph vertically (that
  /// breaks conjuncts); manga.dart keeps the same centre, widens
  /// the inpaint rect and wraps horizontal Bangla inside it.
  final bool vertical;

  /// Pixel rect for a page rendered at [pageWidth] x [pageHeight].
  /// Returns a record so this file stays Flutter-free; the UI wraps
  /// it in Rect.fromLTWH.
  ({double left, double top, double width, double height}) rectFor(
    double pageWidth,
    double pageHeight,
  ) {
    // A zero/NaN page size (aspect not resolved yet, rotation
    // mid-layout) must yield an empty rect, never NaN geometry
    // that crashes Positioned or paints at a guessed place.
    // Callers pass the CONTAIN-fitted page rect (letterbox removed),
    // inside the same zoom/scroll transform as the page image:
    // normalized coords then track zoom, scroll and rotation with
    // no recompute. Passing the raw viewport would misalign every
    // box on a letterboxed page.
    if (!pageWidth.isFinite ||
        !pageHeight.isFinite ||
        pageWidth <= 0 ||
        pageHeight <= 0) {
      return (left: 0, top: 0, width: 0, height: 0);
    }
    final double left = (x * pageWidth).clamp(0.0, pageWidth);
    final double top = (y * pageHeight).clamp(0.0, pageHeight);
    final double right =
        ((x + w) * pageWidth).clamp(left, pageWidth);
    final double bottom =
        ((y + h) * pageHeight).clamp(top, pageHeight);
    return (
      left: left,
      top: top,
      width: right - left,
      height: bottom - top,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'x': x,
        'y': y,
        'w': w,
        'h': h,
        'o': original,
        't': translated,
        'k': kind.name,
        'n': order,
        // Lane G hints only when known; older cache readers ignore
        // unknown keys, older entries parse with null/false here.
        if (bgColorArgb != null) 'bg': _hexOf(bgColorArgb!),
        if (textColorArgb != null) 'fg': _hexOf(textColorArgb!),
        if (vertical) 'v': 1,
      };

  /// Strict parse: any invalid field returns null and the caller
  /// drops the box. A box is never guessed into place.
  static MangaBubbleBox? fromJson(Map<String, Object?> j) {
    double? coord(String k) {
      final Object? v = j[k];
      if (v is! num || !v.isFinite) return null;
      return v.toDouble();
    }

    final double? x = coord('x');
    final double? y = coord('y');
    final double? w = coord('w');
    final double? h = coord('h');
    final Object? t = j['t'] ?? j['translated'] ?? j['bangla'];
    if (x == null || y == null || w == null || h == null) return null;
    if (t is! String || t.trim().isEmpty) return null;
    // Normalized coords with a small tolerance for model rounding;
    // anything further out is a hallucinated box, dropped.
    if (x < -0.02 || y < -0.02 || w <= 0 || h <= 0) return null;
    if (x + w > 1.02 || y + h > 1.02 || x >= 1 || y >= 1) return null;
    // Clamp the EDGES and derive w/h from them. Clamping x and w
    // independently (old code) shifted a box that hung 2% off the
    // right/bottom edge back onto the page at full width, so the
    // cover erased art beside the text and missed the text edge.
    final double left = x.clamp(0.0, 1.0);
    final double top = y.clamp(0.0, 1.0);
    final double width = (x + w).clamp(0.0, 1.0) - left;
    final double height = (y + h).clamp(0.0, 1.0) - top;
    // Degenerate slivers cannot hold readable Bangla; a box over
    // most of the page is a lazy/hallucinated region whose cover
    // would erase the artwork itself. Both are dropped, never
    // painted: the original page stays untouched.
    if (width < 0.004 || height < 0.004) return null;
    if (width * height > 0.60) return null;
    final String translated = _cleanText(t, 1000);
    if (translated.isEmpty) return null;
    final Object? o = j['o'] ?? j['original'] ?? j['text'];
    final Object? n = j['n'] ?? j['order'];
    final Object? v = j['v'] ?? j['vertical'];
    return MangaBubbleBox(
      x: left,
      y: top,
      w: width,
      h: height,
      original: o is String ? _cleanText(o, 1000) : '',
      translated: translated,
      kind: _kindOf(j['k'] ?? j['kind']),
      order: n is num && n.isFinite ? n.toInt().clamp(0, 999) : 0,
      // Bad colour hints never drop the box: they just read null
      // and the painter samples the page / white-outs instead.
      bgColorArgb: _argbOf(j['bg'] ?? j['bgColor'] ?? j['background']),
      textColorArgb: _argbOf(j['fg'] ?? j['textColor'] ?? j['color']),
      vertical: v == true ||
          v == 1 ||
          v == '1' ||
          v == 'true' ||
          v == 'vertical' ||
          v == 'v',
    );
  }
}

String _cap(String s, int maxRunes) {
  if (s.runes.length <= maxRunes) return s;
  String out = String.fromCharCodes(s.runes.take(maxRunes));
  // Never end mid-conjunct: drop a trailing virama / combining
  // mark / joiner the cut orphaned (Bangla glyphs would break).
  while (out.isNotEmpty) {
    final int r = out.runes.last;
    final bool orphan = r == 0x200c ||
        r == 0x200d ||
        (r >= 0x0981 && r <= 0x0983) ||
        r == 0x09bc ||
        (r >= 0x09be && r <= 0x09c4) ||
        r == 0x09c7 ||
        r == 0x09c8 ||
        (r >= 0x09cb && r <= 0x09cd) ||
        r == 0x09d7 ||
        (r >= 0x0300 && r <= 0x036f);
    if (!orphan) break;
    out = String.fromCharCodes(out.runes.take(out.runes.length - 1));
  }
  return out;
}

/// Model text, made paint-safe: control chars and bidi overrides
/// (which can visually reorder/spoof Bangla) stripped, whitespace
/// collapsed. ZWJ/ZWNJ are kept — Bangla conjuncts need them.
String _cleanText(String s, int maxRunes) {
  final StringBuffer b = StringBuffer();
  for (final int r in s.runes) {
    if (r < 0x20 || r == 0x7f) {
      b.write(' ');
    } else if ((r >= 0x202a && r <= 0x202e) ||
        (r >= 0x2066 && r <= 0x2069)) {
      continue;
    } else {
      b.writeCharCode(r);
    }
  }
  return _cap(
      b.toString().replaceAll(RegExp(r'\s+'), ' ').trim(), maxRunes);
}

/// Reading-order sort with a deterministic tie-break (Dart's sort
/// is not stable; equal orders must not shuffle between paints).
void _sortBoxes(List<MangaBubbleBox> boxes) {
  boxes.sort((MangaBubbleBox a, MangaBubbleBox b) {
    final int byOrder = a.order.compareTo(b.order);
    if (byOrder != 0) return byOrder;
    final int byY = a.y.compareTo(b.y);
    return byY != 0 ? byY : a.x.compareTo(b.x);
  });
}

/// Drop duplicate / heavily overlapping regions, keeping the
/// first in reading order. Two overlapping covers paint in list
/// order, so the second cover would erase the first region's
/// Bangla — overlap is a correctness bug, not just clutter.
List<MangaBubbleBox> _dedupeBoxes(List<MangaBubbleBox> boxes) {
  final List<MangaBubbleBox> out = <MangaBubbleBox>[];
  for (final MangaBubbleBox b in boxes) {
    bool dup = false;
    for (final MangaBubbleBox a in out) {
      final double ix =
          (a.x + a.w < b.x + b.w ? a.x + a.w : b.x + b.w) -
              (a.x > b.x ? a.x : b.x);
      final double iy =
          (a.y + a.h < b.y + b.h ? a.y + a.h : b.y + b.h) -
              (a.y > b.y ? a.y : b.y);
      if (ix <= 0 || iy <= 0) continue;
      final double inter = ix * iy;
      final double union = a.w * a.h + b.w * b.h - inter;
      final double iou = union > 0 ? inter / union : 0;
      final bool sameText = a.translated == b.translated;
      final double contain =
          inter / (a.w * a.h < b.w * b.h ? a.w * a.h : b.w * b.h);
      if (iou > 0.35 || contain > 0.6 || (sameText && iou > 0.15)) {
        dup = true;
        break;
      }
    }
    if (!dup) out.add(b);
  }
  return out;
}

/// '#rrggbb' for cache JSON (alpha is always opaque for inpaint).
String _hexOf(int argb) =>
    '#${(argb & 0xffffff).toRadixString(16).padLeft(6, '0')}';

/// Parse a model colour hint: '#rgb' / '#rrggbb' / '#aarrggbb'
/// (with or without '#') or a raw ARGB/RGB int. Anything else is
/// null — a guessed cover colour is worse than sampled/white.
int? _argbOf(Object? v) {
  if (v is num && v.isFinite) {
    final int i = v.toInt();
    if (i < 0 || i > 0xffffffff) return null;
    // Alpha is forced opaque: a model hint like #00ffffff would
    // otherwise paint a transparent cover and leave the original
    // text showing through under the Bangla.
    return 0xff000000 | (i & 0xffffff);
  }
  if (v is! String) return null;
  String h = v.trim().toLowerCase();
  if (h.startsWith('#')) h = h.substring(1);
  if (!RegExp(r'^[0-9a-f]+$').hasMatch(h)) return null;
  if (h.length == 3) {
    h = h.split('').map((String c) => '$c$c').join();
  }
  if (h.length == 6) return 0xff000000 | int.parse(h, radix: 16);
  if (h.length == 8) {
    return 0xff000000 | (int.parse(h, radix: 16) & 0xffffff);
  }
  return null;
}

/// Result for one page. [bubbles] empty + no throw = the model
/// read the page and found no text (or only untranslatable SFX the
/// prompt told it to skip) — UI shows nothing, no error toast.
class MangaPageTranslation {
  const MangaPageTranslation({
    required this.bubbles,
    required this.lang,
    this.fromCache = false,
    this.model = '',
  });

  /// Reading order.
  final List<MangaBubbleBox> bubbles;
  final MangaTranslateLang lang;
  final bool fromCache;

  /// Worker-reported Groq model id (diagnostics only; the app does
  /// not choose or depend on it).
  final String model;

  String toCacheJson() => jsonEncode(<String, Object?>{
        'v': 4,
        'lang': lang.code,
        'model': model,
        'bubbles': bubbles.map((MangaBubbleBox b) => b.toJson()).toList(),
      });

  static MangaPageTranslation? fromCacheJson(String raw,
      {MangaTranslateLang? expectLang}) {
    try {
      // A corrupt/oversized pref must not OOM or paint thousands
      // of boxes: cap the payload and the box count up front.
      if (raw.length > 262144) return null;
      final Object? j = jsonDecode(raw);
      if (j is! Map) return null;
      final Map<String, Object?> m = j.cast<String, Object?>();
      // v4: pre-glitch-fix entries (giant widened boxes) not served. v3: pre-recheck entries (unclamped edges, possible
      // overlapping covers, no bg/fg hints) are not served again.
      if (m['v'] != 4 || m['bubbles'] is! List) return null;
      final MangaTranslateLang lang = m['lang'] == 'en'
          ? MangaTranslateLang.english
          : MangaTranslateLang.bangla;
      // The store is keyed by language, but never trust it: an
      // English entry served for a Bangla request paints the
      // wrong language over the page.
      if (expectLang != null && lang != expectLang) return null;
      final List<Object?> rawBoxes = m['bubbles'] as List<Object?>;
      if (rawBoxes.length > 60) return null;
      final List<MangaBubbleBox> boxes = <MangaBubbleBox>[];
      for (final Object? e in rawBoxes) {
        if (e is! Map) return null; // corrupt cache: fail closed
        final MangaBubbleBox? b =
            MangaBubbleBox.fromJson(e.cast<String, Object?>());
        if (b == null) return null;
        boxes.add(b);
      }
      _sortBoxes(boxes);
      return MangaPageTranslation(
        bubbles: List<MangaBubbleBox>.unmodifiable(_dedupeBoxes(boxes)),
        lang: lang,
        fromCache: true,
        model: m['model'] is String ? _cap(m['model'] as String, 80) : '',
      );
    } catch (_) {
      return null;
    }
  }
}

enum MangaTranslateError {
  /// Adult page but the gate is closed (or closed mid-flight).
  adultGateClosed,

  /// Image URL is not public https / too long — never sent.
  invalidImageUrl,

  /// Worker route missing (404): patch not deployed yet.
  notConfigured,

  /// Worker or Groq rate limit; see retryAfterSec.
  rateLimited,

  /// Worker could not fetch the page image (CDN block, dead link).
  imageFetchFailed,

  /// Image too large for the Groq vision request.
  imageTooLarge,

  /// Model refused the page (e.g. explicit adult page). No Gemini
  /// fallback and no paste-text path (Ruposh 2026-12-28, lane F):
  /// the UI shows an honest note and offers one-tap retry.
  modelRefused,

  /// Response was not the agreed JSON shape.
  badResponse,

  /// Network/timeout/other HTTP.
  network,
}

class MangaTranslateException implements Exception {
  const MangaTranslateException(this.error,
      {this.status = 0, this.retryAfterSec = 0});

  final MangaTranslateError error;
  final int status;
  final int retryAfterSec;

  @override
  String toString() =>
      'MangaTranslateException($error, status=$status, retry=${retryAfterSec}s)';
}

/// Persistent per-page cache, injected. manga.dart binds this to
/// bridge getPref/setPref; keys already carry the mangaOcr: prefix
/// so the existing LRU index pruning in manga.dart covers them.
abstract class MangaTranslateCacheStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
}

/// Groq-vision bubble translator client. Transport is injected
/// (same MangaFetch as manga_sources.dart: dart:io HttpClient /
/// nativeHttpText in the UI layer). [workerBaseUrl] is the existing
/// onair-ai Worker origin (adultWorkerUrl in adult_fetch.dart) —
/// passed in, not hard-coded here, so this file has no opinion
/// about deployment.
class MangaTranslator {
  MangaTranslator({
    required this.fetch,
    required this.workerBaseUrl,
    required this.adultAllowed,
    this.cacheStore,
    this.minSpacing = const Duration(milliseconds: 1200),
    this.maxPerMinute = 20,
    this.memoryCacheSize = 60,
  });

  final MangaFetch fetch;
  final String workerBaseUrl;

  /// Bound by manga.dart to `() => AdultGate.open`.
  final bool Function() adultAllowed;
  final MangaTranslateCacheStore? cacheStore;

  /// Client-side pacing: Groq free-tier vision is the scarce
  /// resource; one page at a time, spaced, capped per minute.
  /// Cache hits never consume quota.
  final Duration minSpacing;
  final int maxPerMinute;
  final int memoryCacheSize;

  final Map<String, MangaPageTranslation> _memory =
      <String, MangaPageTranslation>{};
  final Map<String, Future<MangaPageTranslation>> _inFlight =
      <String, Future<MangaPageTranslation>>{};
  final List<_QueuedJob> _pending = <_QueuedJob>[];
  final Map<String, _QueuedJob> _queuedByKey = <String, _QueuedJob>{};
  bool _queueRunning = false;
  final List<int> _requestTimesMs = <int>[];
  int _lastRequestMs = 0;

  /// Cache key for one page image + language. Two independent
  /// 32-bit hashes + length (same scheme manga.dart already uses
  /// for mangaOcr: keys) so a collision cannot serve another
  /// page's translation (collision astronomically unlikely, not
  /// impossible). Language is part of the key: Bangla and English
  /// overlays cache separately. Note: a signed/expiring image URL
  /// changes the key, so such pages simply re-translate — the
  /// query is never stripped, since for some CDNs it IS the image
  /// identity and stripping it would serve another page's text.
  static String cacheKey(String imageUrl, MangaTranslateLang lang) {
    int h1 = 5381;
    int h2 = 52711;
    for (final int c in imageUrl.codeUnits) {
      h1 = ((h1 * 33) ^ c) & 0xffffffff;
      h2 = ((h2 * 31) + c) & 0xffffffff;
    }
    return 'mangaOcr:v4:${lang.code}:$h1-$h2-${imageUrl.length}';
  }

  /// Translate one page image into overlay bubbles.
  ///
  /// [referer] is the source-site origin some CDNs demand; the
  /// Worker uses it only if it has to fetch the image itself
  /// (Groq fetches the URL first). [isAdult] must be true for
  /// adult-source/adult-rated pages: gate checked before and after.
  /// [manga]/[chapter]/[page] are context hints for the prompt
  /// (names/terms), capped Worker-side too.
  ///
  /// [imageUrl] must be the HIGHEST-quality page image URL the
  /// source offers, never a thumbnail/resized variant: Groq reads
  /// exactly this URL (the Worker never downscales it), and small
  /// printed text is lost before OCR if a variant is passed.
  /// [forceRefresh] bypasses every cache layer (app + Worker) —
  /// the retry tap must use it, or a false-empty / bad-box result
  /// cached for a picture-only-looking page can never be retried.
  /// [priority] (the reader's one tap) jumps ahead of queued
  /// prefetch jobs so a tap never waits behind background pages.
  Future<MangaPageTranslation> translatePage({
    required String imageUrl,
    MangaTranslateLang lang = MangaTranslateLang.bangla,
    bool isAdult = false,
    String referer = '',
    String manga = '',
    String chapter = '',
    int page = 0,
    bool forceRefresh = false,
    bool priority = false,
    Uint8List? imageBytes,
  }) {
    if (isAdult && !adultAllowed()) {
      return Future<MangaPageTranslation>.error(
          const MangaTranslateException(
              MangaTranslateError.adultGateClosed));
    }
    final Uri? imgUri = Uri.tryParse(imageUrl);
    if (imgUri == null ||
        imgUri.scheme != 'https' ||
        imgUri.host.isEmpty ||
        imgUri.userInfo.isNotEmpty ||
        imageUrl.length > 2048 ||
        imageUrl.contains(RegExp(r'[\s\x00-\x1f\x7f]'))) {
      // Userinfo is refused: credentials in a page URL would be
      // forwarded to the Worker and to Groq.
      return Future<MangaPageTranslation>.error(
          const MangaTranslateException(
              MangaTranslateError.invalidImageUrl));
    }
    final Uri? workerUri = Uri.tryParse(workerBaseUrl);
    if (workerUri == null ||
        workerUri.scheme != 'https' ||
        workerUri.host.isEmpty) {
      // Never send page URLs/context over plain http, and never
      // paint boxes from an unauthenticated plaintext response.
      return Future<MangaPageTranslation>.error(
          const MangaTranslateException(
              MangaTranslateError.notConfigured));
    }
    final String key = cacheKey(imageUrl, lang);
    final MangaPageTranslation? mem = forceRefresh ? null : _memory[key];
    if (mem != null) {
      // LRU touch.
      _memory.remove(key);
      _memory[key] = mem;
      return Future<MangaPageTranslation>.value(mem);
    }
    // Dedupe: double-tap / prefetch + tap share one request. An
    // adult caller joining a non-adult caller's request still gets
    // the after-return gate check the original job may skip.
    final Future<MangaPageTranslation>? pending = _inFlight[key];
    if (pending != null) {
      // A force-refresh joining an in-flight job could receive
      // that job's cache-read result: wait for it, then run fresh.
      if (forceRefresh) {
        return pending.then(
          (_) => translatePage(
            imageUrl: imageUrl,
            lang: lang,
            isAdult: isAdult,
            referer: referer,
            manga: manga,
            chapter: chapter,
            page: page,
            forceRefresh: true,
            priority: priority,
            imageBytes: imageBytes,
          ),
          onError: (Object _) => translatePage(
            imageUrl: imageUrl,
            lang: lang,
            isAdult: isAdult,
            referer: referer,
            manga: manga,
            chapter: chapter,
            page: page,
            forceRefresh: true,
            priority: priority,
            imageBytes: imageBytes,
          ),
        );
      }
      // A tap joining a queued prefetch of the same page promotes
      // that job instead of waiting behind other prefetches.
      if (priority) _promote(key);
      if (!isAdult) return pending;
      return pending.then((MangaPageTranslation r) {
        if (!adultAllowed()) {
          throw const MangaTranslateException(
              MangaTranslateError.adultGateClosed);
        }
        return r;
      });
    }

    final Future<MangaPageTranslation> run =
        _queued(key, priority: priority, () async {
      final MangaPageTranslation? stored =
          forceRefresh ? null : await _readStore(key, lang);
      if (stored != null) {
        _remember(key, stored);
        return stored;
      }
      await _pace();
      final MangaPageTranslation result = await _request(
        imageUrl: imageUrl,
        lang: lang,
        isAdult: isAdult,
        forceRefresh: forceRefresh,
        referer: referer,
        imageBytes: imageBytes,
        manga: manga,
        chapter: chapter,
        page: page,
      );
      if (isAdult && !adultAllowed()) {
        // Gate closed while translating: discard, do not cache.
        throw const MangaTranslateException(
            MangaTranslateError.adultGateClosed);
      }
      _remember(key, result);
      // Fire-and-forget: painting must not wait on the pref write.
      unawaited(_writeStore(key, result));
      return result;
    });
    _inFlight[key] = run;
    return run.whenComplete(() {
      // Identity check: never evict a newer request for this key.
      if (identical(_inFlight[key], run)) _inFlight.remove(key);
    });
  }

  /// Drop cached translations (e.g. gate closes: adult overlays
  /// must not linger ready to paint). Persistent adult entries are
  /// the store owner's job (manga.dart prunes by prefix).
  void clearMemoryCache() => _memory.clear();

  void _promote(String key) {
    final _QueuedJob? job = _queuedByKey[key];
    if (job == null || job.priority) return;
    job.priority = true;
    if (_pending.remove(job)) {
      final int at =
          _pending.indexWhere((_QueuedJob e) => !e.priority);
      _pending.insert(at < 0 ? _pending.length : at, job);
    }
  }

  Future<MangaPageTranslation> _queued(
      String key, Future<MangaPageTranslation> Function() job,
      {bool priority = false}) {
    final Completer<MangaPageTranslation> done =
        Completer<MangaPageTranslation>();
    late final _QueuedJob queued;
    queued = _QueuedJob(priority, () async {
      _queuedByKey.remove(key);
      try {
        done.complete(await job());
      } catch (e, st) {
        done.completeError(e, st);
      }
    });
    _queuedByKey[key] = queued;
    if (priority) {
      final int at =
          _pending.indexWhere((_QueuedJob e) => !e.priority);
      _pending.insert(at < 0 ? _pending.length : at, queued);
    } else {
      _pending.add(queued);
    }
    unawaited(_drainQueue());
    return done.future;
  }

  Future<void> _drainQueue() async {
    if (_queueRunning) return;
    _queueRunning = true;
    try {
      while (_pending.isNotEmpty) {
        await _pending.removeAt(0).run();
      }
    } finally {
      _queueRunning = false;
    }
  }

  Future<void> _pace() async {
    // Constructor values are clamped: maxPerMinute <= 0 used to
    // crash on _requestTimesMs.first, a negative spacing was a
    // silent no-op.
    final int cap = maxPerMinute.clamp(1, 60);
    final int spacingMs = minSpacing.inMilliseconds.clamp(0, 10000);
    final int now = DateTime.now().millisecondsSinceEpoch;
    _requestTimesMs.removeWhere((int t) => now - t >= 60000);
    int waitMs = 0;
    final int sinceLast = now - _lastRequestMs;
    if (sinceLast < spacingMs) {
      waitMs = spacingMs - sinceLast;
    }
    if (_requestTimesMs.length >= cap && _requestTimesMs.isNotEmpty) {
      final int untilSlot = 60000 - (now - _requestTimesMs.first);
      if (untilSlot > waitMs) waitMs = untilSlot;
    }
    if (waitMs > 0) {
      await Future<void>.delayed(Duration(milliseconds: waitMs));
    }
    final int start = DateTime.now().millisecondsSinceEpoch;
    _lastRequestMs = start;
    _requestTimesMs.add(start);
  }

  Future<MangaPageTranslation> _request({
    required String imageUrl,
    required MangaTranslateLang lang,
    required bool isAdult,
    required bool forceRefresh,
    required String referer,
    Uint8List? imageBytes,
    required String manga,
    required String chapter,
    required int page,
  }) async {
    final String base = workerBaseUrl.endsWith('/')
        ? workerBaseUrl.substring(0, workerBaseUrl.length - 1)
        : workerBaseUrl;
    final Uri? refUri = Uri.tryParse(referer);
    final bool refOk = refUri != null &&
        refUri.scheme == 'https' &&
        refUri.host.isNotEmpty &&
        refUri.userInfo.isEmpty &&
        !referer.contains(RegExp(r'[\s\x00-\x1f\x7f]'));
    final MangaHttpResult r;
    try {
      // Hard timeout: a hung fetch must not wedge the one-at-a-time
      // queue (and every later page) forever.
      r = await fetch(
        Uri.parse('$base/manga-ocr'),
        headers: <String, String>{
          'Content-Type': 'application/json',
          ...await appCheckHeaders('$base/manga-ocr'),
        },
        postBody: jsonEncode(<String, Object?>{
          'route': 'manga-ocr-v2',
          'imageUrl': imageUrl,
          'lang': lang.code,
          // Adult pages are never stored in the Worker's shared
          // cache; force bypasses it (retry tap).
          'adult': isAdult,
          'force': forceRefresh,
          // Retry lane (2026-12-28): the reader already holds the
          // page bytes; sending them bypasses CDN hotlink blocks
          // that kill the Worker's own image fetch (live 502
          // 'image fetch failed'). Capped client-side; the Worker
          // re-checks size + magic bytes. Adult bytes go only to
          // the Worker/Groq for this page, never cached shared.
          if (imageBytes != null && imageBytes.isNotEmpty)
            'imageBase64': base64Encode(imageBytes),
          if (refOk) 'referer': _cap(referer, 512),
          'manga': _cleanText(manga, 120),
          'chapter': _cleanText(chapter, 60),
          'page': page.clamp(0, 100000),
        }),
      ).timeout(const Duration(seconds: 60));
    } catch (_) {
      throw const MangaTranslateException(MangaTranslateError.network);
    }
    return parseWorkerResponse(r.status, r.body, lang);
  }

  /// Pure response parser, split out so it is unit-testable without
  /// transport. Worker contract (v2):
  ///   200 {ok:true, model, lang, bubbles:[{x,y,w,h,original,
  ///        translated,kind,order}]}   coords normalized 0..1
  ///   4xx/5xx {ok:false, error:'rate_limited'|'image_fetch_failed'|
  ///        'image_too_large'|'model_refused'|'bad_request'|...,
  ///        retryAfterSec?}
  /// Legacy v1 shape {lines:[{text,bangla,x,y,w,h}]} is also
  /// accepted so an older Worker deploy still paints.
  static MangaPageTranslation parseWorkerResponse(
    int status,
    String body,
    MangaTranslateLang lang,
  ) {
    if (body.length > 524288) {
      throw MangaTranslateException(MangaTranslateError.badResponse,
          status: status);
    }
    Map<String, Object?>? j;
    try {
      final Object? decoded = jsonDecode(body);
      if (decoded is Map) j = decoded.cast<String, Object?>();
    } catch (_) {
      j = null;
    }
    if (status != 200 || j == null || j['ok'] != true) {
      throw MangaTranslateException(
        _errorOf(status, j?['error']),
        status: status,
        retryAfterSec: j?['retryAfterSec'] is num
            ? (j!['retryAfterSec'] as num).toInt().clamp(0, 3600)
            : 0,
      );
    }
    // A response in the wrong language must not paint as Bangla.
    final Object? respLang = j['lang'];
    if (respLang is String && respLang != lang.code) {
      throw MangaTranslateException(MangaTranslateError.badResponse,
          status: status);
    }
    final Object? rawList = j['bubbles'] ?? j['lines'];
    if (rawList is! List) {
      throw MangaTranslateException(MangaTranslateError.badResponse,
          status: status);
    }
    // Scale defence: the Worker contract is normalized 0..1, but
    // a Worker/model leak of the prompt's 0-1000 grid would drop
    // every box as out-of-range. If any coord is >1.02 and all
    // fit the 0-1000 grid, rescale the whole response once.
    bool grid1000 = false;
    for (final Object? e in rawList.take(60)) {
      if (e is! Map) continue;
      for (final String k in const <String>['x', 'y', 'w', 'h']) {
        final Object? v = e[k];
        if (v is num && v.isFinite && v > 1.02 && v <= 1020) {
          grid1000 = true;
        }
      }
    }
    final List<MangaBubbleBox> boxes = <MangaBubbleBox>[];
    for (final Object? e in rawList.take(60)) {
      if (e is! Map) continue;
      Map<String, Object?> m = e.cast<String, Object?>();
      if (grid1000) {
        m = Map<String, Object?>.of(m);
        for (final String k in const <String>['x', 'y', 'w', 'h']) {
          final Object? v = m[k];
          if (v is num && v.isFinite) m[k] = v / 1000;
        }
      }
      final MangaBubbleBox? b = MangaBubbleBox.fromJson(m);
      if (b != null) boxes.add(b);
    }
    // A non-empty list where every box was invalid is a bad
    // response, not a textless page: fail closed so the UI can
    // offer retry instead of silently showing nothing.
    if (rawList.isNotEmpty && boxes.isEmpty) {
      throw MangaTranslateException(MangaTranslateError.badResponse,
          status: status);
    }
    _sortBoxes(boxes);
    return MangaPageTranslation(
      bubbles: List<MangaBubbleBox>.unmodifiable(_dedupeBoxes(boxes)),
      lang: lang,
      model: j['model'] is String ? _cap(j['model'] as String, 80) : '',
    );
  }

  static MangaTranslateError _errorOf(int status, Object? code) {
    switch (code) {
      case 'rate_limited':
        return MangaTranslateError.rateLimited;
      case 'image_fetch_failed':
        return MangaTranslateError.imageFetchFailed;
      case 'image_too_large':
        return MangaTranslateError.imageTooLarge;
      case 'model_refused':
        return MangaTranslateError.modelRefused;
      case 'not_configured':
        return MangaTranslateError.notConfigured;
      case 'upstream':
        return MangaTranslateError.network;
      // Legacy live Worker (pre-Groq patch) error strings.
      case 'image fetch failed':
        return MangaTranslateError.imageFetchFailed;
      case 'image too large':
        return MangaTranslateError.imageTooLarge;
    }
    if (code is String && code.contains('rate')) {
      return MangaTranslateError.rateLimited;
    }
    if (status == 404) return MangaTranslateError.notConfigured;
    if (status == 429) return MangaTranslateError.rateLimited;
    if (status == 400 || status == 422) {
      return MangaTranslateError.badResponse;
    }
    return MangaTranslateError.network;
  }

  void _remember(String key, MangaPageTranslation value) {
    _memory.remove(key);
    _memory[key] = value;
    while (_memory.length > memoryCacheSize.clamp(1, 500)) {
      _memory.remove(_memory.keys.first);
    }
  }

  Future<MangaPageTranslation?> _readStore(
      String key, MangaTranslateLang lang) async {
    final MangaTranslateCacheStore? store = cacheStore;
    if (store == null) return null;
    try {
      final String? raw = await store.read(key);
      if (raw == null || raw.isEmpty) return null;
      return MangaPageTranslation.fromCacheJson(raw, expectLang: lang);
    } catch (_) {
      return null; // cache trouble never blocks translation
    }
  }

  Future<void> _writeStore(String key, MangaPageTranslation value) async {
    final MangaTranslateCacheStore? store = cacheStore;
    if (store == null) return;
    try {
      await store.write(key, value.toCacheJson());
    } catch (_) {
      // Best effort only.
    }
  }
}

class _QueuedJob {
  _QueuedJob(this.priority, this.run);
  bool priority;
  final Future<void> Function() run;
}
