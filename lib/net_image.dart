import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:io';
import 'dart:typed_data' show BytesBuilder, Uint8List;
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Image.network with a disk cache: a poster is downloaded once, then
/// read from storage (also after an app restart).
// Hoisted: _sized runs in every CachedImage constructor (every
// poster card build) and compiled a fresh RegExp each time.
final _tmdbSize =
    RegExp(r'(image\.tmdb\.org/t/p/)(?:original|w780|w500|w342)');

String _sized(String url, double? width) {
  if (width == null || !width.isFinite || width > 220) return url;
  final String want = width <= 130 ? 'w342' : 'w500';
  return url.replaceFirst(_tmdbSize, '\$1$want');
}

class CachedImage extends Image {
  CachedImage(
    String url, {
    super.key,
    Map<String, String>? headers,
    int? cacheWidth,
    int? cacheHeight,
    super.width,
    super.height,
    super.fit,
    super.alignment,
    super.color,
    super.colorBlendMode,
    super.filterQuality,
    // Keep the previous frame while a replacement provider loads:
    // dropping it was one half of the card flicker (the other half
    // was a loadingBuilder that only showed its placeholder after
    // the first network chunk — see _ChainImage in adult.dart).
    super.gaplessPlayback = true,
    super.frameBuilder,
    super.loadingBuilder,
    super.errorBuilder,
  }) : super(
            // No explicit decode size + finite display width: decode
            // at 3x display width, never full-resolution (a 104dp
            // poster decoded at source size = huge GPU texture
            // scaled down every scroll frame). Visuals identical.
            image: ResizeImage.resizeIfNeeded(
                cacheWidth ??
                    (cacheHeight == null &&
                            width != null &&
                            width.isFinite
                        ? (width * 3).round()
                        : null),
                cacheHeight,
                DiskImage(_sized(url, width), headers: headers)));
}

/// One queued download. Waiters carry their enqueue time so stale
/// work (cards flung past seconds ago) can be dropped instead of
/// consuming slots ahead of the cards now on screen.
class _Waiter {
  _Waiter(this.prefetch) : enqueued = DateTime.now();
  final Completer<void> completer = Completer<void>();
  final bool prefetch;
  final DateTime enqueued;
}

/// A queued load dropped as stale/overflow. Callers treat it like
/// any other load failure (next candidate / placeholder); the card
/// retries for real when it is built again.
class _StaleLoad implements Exception {
  const _StaleLoad();
  @override
  String toString() => 'stale image load dropped';
}

@immutable
class DiskImage extends ImageProvider<DiskImage> {
  const DiskImage(this.url, {this.headers});
  final String url;
  final Map<String, String>? headers;

  static const _maxAge = Duration(days: 30);
  static const _maxBytes = 400 << 20;
  static final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 3)
    ..maxConnectionsPerHost = 16;
  // Download concurrency cap + in-flight dedupe: a fling used to
  // spawn unbounded parallel downloads/decodes, and the same URL
  // at 300/360/420 cacheWidth downloaded 3x before the first save.
  // Visible loads may use all slots and jump the queue (newest
  // first — the cards just scrolled to); prefetch only ever uses
  // spare capacity and queues last.
  //
  // 18, not the old 12: the JAV hub builds ~16-24 cards at once
  // (2-col grid + cacheExtent) and each card may hedge a second
  // candidate (RacingDiskImage), so 12 slots left on-screen cards
  // queued — with no timeout on the queue wait itself — behind
  // downloads for cards already scrolled past. The queue is now
  // bounded as well: overflow drops the OLDEST waiters, and any
  // waiter older than its TTL is dropped, so a fling can no
  // longer build an unbounded backlog that starves the visible
  // cards for many seconds (the pure-black hub thumbnails).
  static const _maxActive = 18;
  static const _prefetchBelow = 8;
  static const _maxQueuedVisible = 48;
  static const _maxQueuedPrefetch = 48;
  static const _visibleQueueTtl = Duration(seconds: 10);
  static const _prefetchQueueTtl = Duration(seconds: 20);
  static int _active = 0;
  static final List<_Waiter> _queue = <_Waiter>[];
  static final Map<String, Future<Uint8List>> _inflight =
      <String, Future<Uint8List>>{};
  // Recently-failed links fail at once instead of another network
  // round trip — but only for a short TTL and only for the exact
  // header set that failed. The old session-permanent, URL-only
  // dead set was poisoned by one headerless prefetch 403 (or one
  // rate-limit 403) and then blocked the same poster WITH its
  // Referer headers for the rest of the session.
  static final Map<String, DateTime> _deadUntil = <String, DateTime>{};
  static final Future<Directory> _dir = _openDir();
  static bool _cacheConfigured = false;

  /// The stock image cache (1000 images / 100MB) evicted hub
  /// posters after a few screens of scrolling, so scrolling back
  /// re-decoded (or re-downloaded) and flickered. Raise it once;
  /// never lower a larger setting made elsewhere.
  static void _configureImageCache() {
    if (_cacheConfigured) return;
    _cacheConfigured = true;
    final ImageCache cache = PaintingBinding.instance.imageCache;
    if (cache.maximumSize < 1500) cache.maximumSize = 1500;
    if (cache.maximumSizeBytes < (160 << 20)) {
      cache.maximumSizeBytes = 160 << 20;
    }
  }

  static Future<Directory> _openDir() async {
    final dir = Directory('${Directory.systemTemp.path}/onair_img');
    await dir.create(recursive: true);
    Timer(const Duration(seconds: 20), () => _trim(dir));
    return dir;
  }

  static Future<void> _trim(Directory dir) async {
    try {
      final found = <File>[
        await for (final f in dir.list())
          if (f is File) f,
      ];
      // Stat in batches: one awaited stat per file serialised
      // thousands of platform round-trips on the UI isolate 20s
      // after the first poster (a visible hitch while scrolling).
      final files = <(File, FileStat)>[];
      var total = 0;
      for (var i = 0; i < found.length; i += 64) {
        final batch = found.sublist(i, (i + 64).clamp(0, found.length));
        final stats = await Future.wait([for (final f in batch) f.stat()]);
        for (var j = 0; j < batch.length; j++) {
          files.add((batch[j], stats[j]));
          total += stats[j].size;
        }
      }
      files.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
      for (final (f, s) in files) {
        if (total <= _maxBytes) break;
        await f.delete();
        total -= s.size;
      }
    } catch (_) {}
  }

  /// Header signature for flight/dead keys. The old flight key was
  /// `url|headers.length`, so a headerless prefetch and a visible
  /// load WITH Referer (or two different Referers of the same
  /// count) shared one flight — the visible card inherited the
  /// prefetch's 403.
  static String _headerSig(Map<String, String>? headers) {
    if (headers == null || headers.isEmpty) return '';
    final List<String> parts = <String>[
      for (final MapEntry<String, String> e in headers.entries)
        '${e.key.toLowerCase()}=${e.value}',
    ]..sort();
    return parts.join('&');
  }

  String get _flightKey => '$url|${_headerSig(headers)}';

  bool get _isDead {
    final DateTime? until = _deadUntil[_flightKey];
    if (until == null) return false;
    if (DateTime.now().isBefore(until)) return true;
    _deadUntil.remove(_flightKey);
    return false;
  }

  void _markDead(int code) {
    // 403/429 are usually transient (hotlink gate, rate limit):
    // retry soon. 404/410 are really gone: back off longer, but
    // still not for the whole session — CDNs do come back.
    final Duration ttl = switch (code) {
      403 => const Duration(seconds: 90),
      429 => const Duration(seconds: 60),
      404 || 410 => const Duration(minutes: 20),
      _ => Duration.zero,
    };
    if (ttl == Duration.zero) return;
    if (_deadUntil.length > 2048) _deadUntil.clear();
    _deadUntil[_flightKey] = DateTime.now().add(ttl);
  }

  static void prefetch(Iterable<String> urls) {
    prefetchEntries(<(String, Map<String, String>)>[
      for (final String u in urls) (u, const <String, String>{}),
    ]);
  }

  /// Header-aware prefetch: JAV posters are hotlink-guarded, so
  /// warming them headerless only earned a 403 (and, before the
  /// TTL fix, poisoned the real load). Callers pass the same
  /// headers the card itself will load with.
  static void prefetchEntries(
      Iterable<(String, Map<String, String>)> entries) {
    _configureImageCache();
    final seen = <String>{};
    for (final (String u, Map<String, String> h) in entries.take(32)) {
      if (u.isEmpty) continue;
      final DiskImage img =
          DiskImage(u, headers: h.isEmpty ? null : h);
      if (img._isDead || !seen.add(img._flightKey)) continue;
      // Already downloading (visible card or an earlier prefetch):
      // spawning another waiter only added a file-exists check and
      // a second save of the same bytes.
      if (_inflight.containsKey(img._flightKey)) continue;
      unawaited(() async {
        // Closed after use: the unlistened controller buffered
        // every chunk event for the life of the download.
        final chunks = StreamController<ImageChunkEvent>();
        try {
          final f = File('${(await _dir).path}/${_name(u)}');
          if (await f.exists()) return;
          await img._bytes(chunks, prefetch: true);
        } catch (_) {
        } finally {
          unawaited(chunks.close());
        }
      }());
    }
  }

  // Filename cache: _name ran utf8.encode + a per-byte loop over
  // a long URL on every image load and every prefetch check,
  // i.e. per poster built while scrolling. Bounded, cleared
  // whole (recompute is cheap, correctness never depends on it).
  static final Map<String, String> _names = <String, String>{};

  static String _name(String url) {
    final hit = _names[url];
    if (hit != null) return hit;
    var a = 0xcbf29ce484222325, b = 0x84222325cbf29ce4;
    for (final c in utf8.encode(url)) {
      a = (a ^ c) * 0x100000001b3;
      b = (b * 0x100000001b3) ^ c;
    }
    final name =
        '${a.toRadixString(36)}_${b.toRadixString(36)}_${url.length}';
    if (_names.length > 4096) _names.clear();
    return _names[url] = name;
  }

  @override
  Future<DiskImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<DiskImage>(this);

  @override
  ImageStreamCompleter loadImage(DiskImage key, ImageDecoderCallback decode) {
    _configureImageCache();
    final chunks = StreamController<ImageChunkEvent>();
    // Emit an initial 0-byte event at once. Without it, a
    // loadingBuilder sees progress == null until the first 64KB
    // chunk step — which a small thumbnail queued behind the
    // concurrency cap may not reach for many seconds — and the
    // old chain code read null progress as "loaded", rendering
    // the empty child: a pure-black card.
    chunks.add(const ImageChunkEvent(
        cumulativeBytesLoaded: 0, expectedTotalBytes: null));
    return MultiFrameImageStreamCompleter(
      codec: _load(decode, chunks),
      chunkEvents: chunks.stream,
      scale: 1,
    );
  }

  Future<ui.Codec> _load(ImageDecoderCallback decode,
      StreamController<ImageChunkEvent> chunks) async {
    try {
      final ui.Codec? fromDisk = await _codecFromDisk(decode);
      if (fromDisk != null) return fromDisk;
      final Uint8List bytes = await _bytes(chunks);
      return await decode(await ui.ImmutableBuffer.fromUint8List(bytes));
    } catch (_) {
      scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(this));
      rethrow;
    } finally {
      unawaited(chunks.close());
    }
  }

  /// Fresh disk-cache copy decoded, or null. A corrupt cache file
  /// is deleted so it cannot fail every future load the same way.
  Future<ui.Codec?> _codecFromDisk(ImageDecoderCallback decode) async {
    File? file;
    try {
      file = File('${(await _dir).path}/${_name(url)}');
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file ||
          DateTime.now().difference(stat.modified) >= _maxAge) {
        return null;
      }
      return await decode(await ui.ImmutableBuffer.fromFilePath(file.path));
    } catch (_) {
      if (file != null) {
        final File f = file;
        unawaited(f.delete().catchError((_) => f));
      }
      return null;
    }
  }

  /// Download (deduped, capped) and save to the disk cache. The
  /// content-type is validated in _download, so saving before
  /// decode cannot cache an HTML error page; a byte-corrupt image
  /// is deleted by _codecFromDisk on its next read. Saving here
  /// (not after decode) also lets a race loser warm the cache.
  Future<Uint8List> _bytes(StreamController<ImageChunkEvent> chunks,
      {bool prefetch = false}) async {
    final String flightKey = _flightKey;
    final Future<Uint8List> flight = _inflight.putIfAbsent(
        flightKey, () => _downloadCapped(chunks, prefetch: prefetch));
    final Uint8List bytes;
    try {
      bytes = await flight;
    } finally {
      if (identical(_inflight[flightKey], flight)) {
        _inflight.remove(flightKey);
      }
    }
    unawaited(() async {
      try {
        await _save(File('${(await _dir).path}/${_name(url)}'), bytes);
      } catch (_) {}
    }());
    return bytes;
  }

  Future<Uint8List> _downloadCapped(
      StreamController<ImageChunkEvent> chunks,
      {bool prefetch = false}) async {
    _pruneQueue();
    final int limit = prefetch ? _prefetchBelow : _maxActive;
    final bool visibleWaiting = _queue.any((_Waiter w) => !w.prefetch);
    if (_active >= limit || (prefetch && visibleWaiting)) {
      final _Waiter wait = _Waiter(prefetch);
      _queue.add(wait);
      _pruneQueue(keep: wait);
      // The waker counts this slot in _active before completing
      // the waiter, so waking several at once cannot over-admit.
      await wait.completer.future;
    } else {
      _active++;
    }
    try {
      return await _download(chunks);
    } finally {
      _active--;
      _wakeNext();
    }
  }

  /// Drop expired waiters and, on overflow, the oldest waiters of
  /// each class (never [keep], the one just enqueued). Dropped
  /// waiters error with _StaleLoad instead of hanging forever.
  static void _pruneQueue({_Waiter? keep}) {
    if (_queue.isEmpty) return;
    final DateTime now = DateTime.now();
    int visible = 0;
    int prefetch = 0;
    for (final _Waiter w in _queue) {
      if (w.prefetch) {
        prefetch++;
      } else {
        visible++;
      }
    }
    _queue.removeWhere((_Waiter w) {
      if (identical(w, keep)) return false;
      final Duration ttl = w.prefetch ? _prefetchQueueTtl : _visibleQueueTtl;
      final bool expired = now.difference(w.enqueued) > ttl;
      final bool overflow = w.prefetch
          ? prefetch > _maxQueuedPrefetch
          : visible > _maxQueuedVisible;
      if (!expired && !overflow) return false;
      if (w.prefetch) {
        prefetch--;
      } else {
        visible--;
      }
      if (!w.completer.isCompleted) {
        w.completer.completeError(const _StaleLoad());
      }
      return true;
    });
  }

  /// Wake every waiter that now fits: newest visible loads first
  /// (the cards just scrolled to), prefetch only when no visible
  /// load is waiting and spare capacity exists.
  static void _wakeNext() {
    _pruneQueue();
    while (_active < _maxActive) {
      int idx = -1;
      for (var i = _queue.length - 1; i >= 0; i--) {
        if (!_queue[i].prefetch) {
          idx = i;
          break;
        }
      }
      if (idx < 0) break;
      final _Waiter w = _queue.removeAt(idx);
      _active++;
      w.completer.complete();
    }
    while (_active < _prefetchBelow &&
        !_queue.any((_Waiter w) => !w.prefetch)) {
      final int idx = _queue.indexWhere((_Waiter w) => w.prefetch);
      if (idx < 0) break;
      final _Waiter w = _queue.removeAt(idx);
      _active++;
      w.completer.complete();
    }
  }

  Future<Uint8List> _download(
      StreamController<ImageChunkEvent> chunks) async {
    if (_isDead) throw StateError('dead image: $url');
    // One overall deadline, not 7s per stage: the old chain could
    // spend getUrl 7s + close 7s + body-idle 7s on the direct URL
    // before even trying the proxy — ~21s of black card per
    // candidate. Headers must land in 4s, the body may idle 3s
    // between chunks, and the whole download caps at 9s.
    final DateTime deadline = DateTime.now().add(const Duration(seconds: 9));
    Duration remaining(Duration cap) {
      final Duration left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) throw TimeoutException('image: $url');
      return left < cap ? left : cap;
    }

    final request = await _client
        .getUrl(Uri.base.resolve(url))
        .timeout(remaining(const Duration(seconds: 4)));
    request.headers.set(HttpHeaders.acceptHeader, 'image/webp,image/*,*/*;q=0.8');
    // Javtiful/avtik hotlink-gate bare Dart-UA image requests
    // (avatar/poster answered 403 -> letter avatar): send a
    // browser UA + site Referer for those hosts only.
    final String host = Uri.tryParse(url)?.host ?? '';
    if (host.endsWith('javtiful.com') || host.endsWith('avtik.com')) {
      request.headers.set(HttpHeaders.userAgentHeader,
          'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36');
      request.headers.set(
          HttpHeaders.refererHeader, 'https://javtiful.com/shorts');
    }
    headers?.forEach((k, v) => request.headers.set(k, v));
    final HttpClientResponse response;
    try {
      response = await request
          .close()
          .timeout(remaining(const Duration(seconds: 4)));
    } catch (_) {
      request.abort();
      rethrow;
    }
    final code = response.statusCode;
    if (code != HttpStatus.ok) {
      _markDead(code);
      unawaited(response.drain<void>().catchError((_) {}));
      throw NetworkImageLoadException(statusCode: code, uri: Uri.parse(url));
    }
    // A 200 HTML/JSON error page (Cloudflare challenge, proxy
    // error) is not a poster: fail now so the chain races the
    // next candidate instead of downloading and failing decode.
    final String? mime = response.headers.contentType?.mimeType;
    if (mime != null &&
        !mime.startsWith('image/') &&
        mime != 'application/octet-stream' &&
        mime != 'binary/octet-stream') {
      unawaited(response.drain<void>().catchError((_) {}));
      throw StateError('not an image ($mime): $url');
    }
    final data = BytesBuilder(copy: false);
    final total = response.contentLength < 0 ? null : response.contentLength;
    int emitted = 0;
    await for (final part
        in response.timeout(const Duration(seconds: 3))) {
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('image: $url');
      }
      data.add(part);
      // A poster is never 16MB; an endless/wrong body must not
      // hold a download slot (or memory) hostage.
      if (data.length > (16 << 20)) {
        throw StateError('image too large: $url');
      }
      // Per-chunk events rebuilt every loading placeholder on
      // every network chunk (hundreds of rebuilds/sec while
      // scrolling); 64KB steps keep progress smooth, rebuilds ~0.
      if (data.length - emitted >= 65536 && !chunks.isClosed) {
        emitted = data.length;
        chunks.add(ImageChunkEvent(
            cumulativeBytesLoaded: data.length,
            expectedTotalBytes: total));
      }
    }
    if (data.isEmpty) throw StateError('empty image: $url');
    _deadUntil.remove(_flightKey);
    return data.takeBytes();
  }

  static Future<void> _save(File file, Uint8List bytes) async {
    try {
      final tmp = File('${file.path}.${identityHashCode(bytes)}.tmp');
      await tmp.writeAsBytes(bytes);
      await tmp.rename(file.path);
    } catch (_) {}
  }

  @override
  bool operator ==(Object other) =>
      other is DiskImage &&
      other.url == url &&
      mapEquals(other.headers, headers);

  @override
  // Must match == (mapEquals on headers): length-only hashing
  // put every same-length header map in one bucket. XOR of entry
  // hashes is order-independent, like map equality.
  int get hashCode {
    var h = url.hashCode;
    headers?.forEach((k, v) => h ^= Object.hash(k, v));
    return h;
  }
}

/// Poster chain as ONE provider: candidates are (direct, proxy)
/// pairs — primary poster, then alt poster. Any candidate already
/// on disk wins instantly. Otherwise each pair races: the direct
/// URL starts at once, the proxy joins after a short hedge delay
/// (or immediately if the direct fails fast), and the first frame
/// that decodes wins. The old serial chain waited out the direct
/// URL's full timeouts before the proxy was even requested, so a
/// single slow/hotlink-gated host blacked the card for many
/// seconds while a working proxy copy sat one step away. The
/// hedge delay keeps the common case (direct answers fast) at
/// one download per card instead of two.
@immutable
class RacingDiskImage extends ImageProvider<RacingDiskImage> {
  const RacingDiskImage(this.candidates,
      {this.hedge = const Duration(milliseconds: 700)});
  final List<DiskImage> candidates;
  final Duration hedge;

  @override
  Future<RacingDiskImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<RacingDiskImage>(this);

  @override
  ImageStreamCompleter loadImage(
      RacingDiskImage key, ImageDecoderCallback decode) {
    DiskImage._configureImageCache();
    final chunks = StreamController<ImageChunkEvent>();
    chunks.add(const ImageChunkEvent(
        cumulativeBytesLoaded: 0, expectedTotalBytes: null));
    return MultiFrameImageStreamCompleter(
      codec: _load(decode, chunks),
      chunkEvents: chunks.stream,
      scale: 1,
    );
  }

  Future<ui.Codec> _load(ImageDecoderCallback decode,
      StreamController<ImageChunkEvent> chunks) async {
    try {
      if (candidates.isEmpty) throw StateError('no image candidates');
      // Disk first, any candidate: a proxy copy cached earlier is
      // just as good as the direct one and needs no network.
      for (final DiskImage c in candidates) {
        final ui.Codec? fromDisk = await c._codecFromDisk(decode);
        if (fromDisk != null) return fromDisk;
      }
      Object? lastError;
      for (var i = 0; i < candidates.length; i += 2) {
        final int end =
            i + 2 <= candidates.length ? i + 2 : candidates.length;
        try {
          return await _racePair(
              candidates.sublist(i, end), decode, chunks);
        } catch (e) {
          lastError = e;
        }
      }
      throw lastError ?? StateError('image load failed');
    } catch (_) {
      scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(this));
      rethrow;
    } finally {
      unawaited(chunks.close());
    }
  }

  Future<ui.Codec> _racePair(List<DiskImage> pair,
      ImageDecoderCallback decode, StreamController<ImageChunkEvent> chunks) {
    final Completer<ui.Codec> done = Completer<ui.Codec>();
    int launched = 0;
    int failed = 0;
    Object? firstError;
    Timer? hedgeTimer;

    void launch(DiskImage c) {
      launched++;
      unawaited(() async {
        try {
          final Uint8List bytes = await c._bytes(chunks);
          // The other candidate already won: skip the decode.
          // Its bytes are saved to disk by _bytes either way.
          if (done.isCompleted) return;
          final ui.Codec codec =
              await decode(await ui.ImmutableBuffer.fromUint8List(bytes));
          if (done.isCompleted) {
            codec.dispose();
            return;
          }
          hedgeTimer?.cancel();
          done.complete(codec);
        } catch (e) {
          firstError ??= e;
          failed++;
          if (done.isCompleted) return;
          if (launched < pair.length) {
            // Direct failed fast (403/timeout): start the proxy
            // now, not after the hedge delay.
            hedgeTimer?.cancel();
            launch(pair[launched]);
          } else if (failed >= pair.length) {
            hedgeTimer?.cancel();
            done.completeError(firstError!);
          }
        }
      }());
    }

    launch(pair.first);
    if (pair.length > 1) {
      hedgeTimer = Timer(hedge, () {
        if (!done.isCompleted && launched < pair.length) {
          launch(pair[launched]);
        }
      });
    }
    return done.future;
  }

  @override
  bool operator ==(Object other) =>
      other is RacingDiskImage &&
      other.hedge == hedge &&
      listEquals(other.candidates, candidates);

  @override
  int get hashCode => Object.hash(hedge, Object.hashAll(candidates));
}
