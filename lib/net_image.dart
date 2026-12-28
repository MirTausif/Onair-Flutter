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

/// wsrv.nl resize/WebP behind the Onair Worker (/wsrv route):
/// the app only ever builds Worker URLs, never wsrv directly.
const String kWorkerImageBase =
    'https://onair-ai.tausif01729.workers.dev';

String workerWsrvUrl(String url, {int width = 720, String? referer}) =>
    '$kWorkerImageBase/wsrv?u=${Uri.encodeComponent(url)}'
    '&w=$width&q=80'
    '${referer == null || referer.isEmpty ? '' : '&r=${Uri.encodeComponent(referer)}'}';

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
                DiskImage(
                    _sized(url,
                        width ?? (cacheWidth == null ? null : cacheWidth / 3)),
                    headers: headers)));
}

/// One queued download. Waiters carry their enqueue time so stale
/// work (cards flung past seconds ago) can be dropped instead of
/// consuming slots ahead of the cards now on screen.
class _Waiter {
  _Waiter(this.prefetch, {this.abandoned, this.hedge = false})
      : enqueued = DateTime.now();
  final Completer<void> completer = Completer<void>();

  /// Mutable: a visible card joining a prefetch flight (or a
  /// rescue joining a hedge flight) promotes the queued waiter
  /// in place — see DiskImage._bytes. As final fields, a card
  /// that scrolled into a prefetched poster inherited the
  /// prefetch class and was admitted only when NO visible load
  /// was queued, i.e. never during a scroll (Part 1, 98).
  bool prefetch;

  /// Second candidate of a racing pair. Yields to direct
  /// waiters only while fresh (see _wakeNext aging): as a
  /// strict lower class it starved behind the endless direct
  /// queue a scroll keeps refilling, so the proxy rescue for
  /// a 403/hanging direct waited 24s+ (Part 1, 94/96/97/98).
  bool hedge;
  final DateTime enqueued;
  DateTime? graceUntil;

  /// True when every caller waiting on this download no longer
  /// needs it (a racing pair's other candidate already won).
  /// Such a waiter is dropped from the queue instead of
  /// downloading a full loser poster nobody will show: with a
  /// 700ms hedge most cards doubled their downloads, and the
  /// loser bytes (often the larger Worker-proxy copy) stole
  /// bandwidth from the cards still blank — the endless
  /// one-by-one trickle in Ruposh's 2026-12-24 videos.
  final bool Function()? abandoned;
}

/// One in-flight download plus every caller's interest in it.
/// The download is abandoned only when ALL interests are gone,
/// so a second card sharing the same poster URL keeps it alive.
class _Flight {
  final List<bool Function()> interests = <bool Function()>[];
  late final Future<Uint8List> future;

  /// Queued waiter while this flight waits for a slot, so a
  /// later visible/rescue joiner can promote it (see _Waiter).
  _Waiter? waiter;

  /// True once the download really started (slot admitted).
  /// Joiners' onStart must wait for this: firing it on join
  /// started the hedge clock while the direct was still
  /// queued, queueing a proxy for every queued card too.
  bool started = false;
  final List<void Function()> startCallbacks = <void Function()>[];
  bool get abandoned =>
      interests.isNotEmpty && interests.every((bool Function() f) => f());
}

/// A queued load dropped as stale/overflow. Callers treat it like
/// any other load failure (next candidate / placeholder); the card
/// retries for real when it is built again.
class _StaleLoad implements Exception {
  const _StaleLoad();
  @override
  String toString() => 'stale image load dropped';
}

/// True when retrying the SAME candidate can succeed: queue drop,
/// timeout, socket drop, 429/5xx. 403/404 are real answers for
/// that candidate — the chain should move on, not retry it.
/// Widgets use this so a transient failure never burns every
/// fallback in one frame and leaves a permanent clapper card
/// (Ruposh videos 2026-12-24: blank cards that never filled).
bool isTransientImageError(Object e) =>
    e is _StaleLoad ||
    e is TimeoutException ||
    e is SocketException ||
    e is HttpException ||
    (e is NetworkImageLoadException &&
        (e.statusCode == 429 || e.statusCode >= 500));

@immutable
class DiskImage extends ImageProvider<DiskImage> {
  const DiskImage(this.url, {this.headers});
  final String url;
  final Map<String, String>? headers;

  static const _maxAge = Duration(days: 30);
  static const _maxBytes = 400 << 20;
  static final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 3)
    // Matches _maxActive: admitted same-host downloads must
    // not sit blocked inside HttpClient holding queue slots
    // other hosts could use.
    ..maxConnectionsPerHost = 16;
  // Download concurrency cap + in-flight dedupe: a fling used to
  // spawn unbounded parallel downloads/decodes, and the same URL
  // at 300/360/420 cacheWidth downloaded 3x before the first save.
  // Visible loads may use all slots, oldest first (FIFO);
  // prefetch only ever uses spare capacity and queues last.
  // 16, not 32 (Part 1, 98): JAV posters download at original
  // size (only TMDB is downsized), often 200KB+. On the phone
  // video's 1.1-2.0MB/s line, 32 concurrent downloads each got
  // ~40-60KB/s, so most hit the 7s deadline near-complete,
  // were killed, and restarted from zero on retry — bandwidth
  // fully used, not one poster finished in 24s of scrolling.
  // 16 still covers every on-screen card (grid shows ~8) plus
  // cacheExtent rows, and each download finishes ~2x sooner.
  // Visible waiters are NEVER dropped: a card on screen must
  // eventually load. Only prefetch (off-screen warming) may
  // be dropped, and it may only use truly spare capacity, so
  // it can no longer starve the cards Ruposh is looking at.
  static const _maxActive = 16;
  // Prefetch may use spare capacity only while NO visible load
  // is queued, and leaves 10 of 16 slots for visible cards the
  // moment they arrive (at 10-of-32 it could hold most of the
  // line for a full deadline after a screen change).
  static const _prefetchBelow = 6;
  static const _maxQueuedPrefetch = 32;
  static const _prefetchQueueTtl = Duration(seconds: 20);
  static int _active = 0;
  static String get loadStats => 'loading $_active   waiting ${_queue.length}';
  static final List<_Waiter> _queue = <_Waiter>[];
  static final Map<String, _Flight> _inflight = <String, _Flight>{};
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
  /// never lower a larger setting made elsewhere. 160MB decoded
  /// (was 256MB): on the 8GB phone the larger resident set fed
  /// GC pauses on detail/player pages (lag 2026-12-27); the disk
  /// cache still holds every poster, only re-decode is paid.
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
      // 10s, not 20: when the proxy also 403s, the widget
      // retries at ~2/7/17s all hit this dead window and the
      // card only recovered on the ~37s attempt (Part 1:
      // thumbnails ~24s late). Bare CachedImage likewise
      // waited TTL+1+jitter before its one retry.
      403 => const Duration(seconds: 10),
      429 => const Duration(seconds: 30),
      404 || 410 => const Duration(minutes: 10),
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
      // Bare CachedImage surfaces (Live/Home ChannelLogo, Drama
      // thumb, platform/creator logos, mini poster) have no
      // widget retry and no proxy chain: one transient drop or
      // one 403 burst left the letter/blank tile for the whole
      // time the card stayed on screen. Retry here, bounded:
      // transient twice, 403/429 (or joining during their
      // dead-set window) once after the TTL, jittered by URL
      // so a burst of logos does not retry in lockstep.
      // 404/decode/not-image stay final. RacingDiskImage does
      // not use this path (it calls _bytes directly), so pair
      // failover to the proxy is not delayed by these retries.
      int transientRetries = 0;
      bool deadRetried = false;
      bool wsrvTried = false;
      while (true) {
        try {
          final Uint8List bytes = await _bytes(chunks);
          return await decode(await ui.ImmutableBuffer.fromUint8List(bytes));
        } catch (e) {
          if (isTransientImageError(e) && transientRetries < 2) {
            transientRetries++;
            await Future<void>.delayed(Duration(
                milliseconds: transientRetries == 1 ? 900 : 3000));
            continue;
          }
          final int? code =
              e is NetworkImageLoadException ? e.statusCode : null;
          final DateTime? until = _deadUntil[_flightKey];
          final bool deadWindow = e is StateError &&
              until != null &&
              DateTime.now().isBefore(until);
          if (!deadRetried && (code == 403 || code == 429 || deadWindow)) {
            deadRetried = true;
            Duration wait = until == null
                ? const Duration(seconds: 11)
                : until.difference(DateTime.now()) +
                    const Duration(seconds: 1);
            if (wait < const Duration(seconds: 2)) {
              wait = const Duration(seconds: 2);
            }
            wait += Duration(milliseconds: url.hashCode.abs() % 4000);
            if (wait > const Duration(seconds: 40)) rethrow;
            await Future<void>.delayed(wait);
            continue;
          }
          // Last resort: Worker /wsrv copy (resized WebP). Only
          // after direct + retries failed, never for Worker/data
          // URLs, and a wsrv failure rethrows the original error
          // so chain/placeholder behaviour is unchanged.
          if (!wsrvTried &&
              url.startsWith('http') &&
              !url.startsWith(kWorkerImageBase)) {
            wsrvTried = true;
            try {
              final Uint8List bytes =
                  await DiskImage(workerWsrvUrl(url, referer: headers?['Referer'] ?? headers?['referer']))._bytes(chunks);
              return await decode(
                  await ui.ImmutableBuffer.fromUint8List(bytes));
            } catch (_) {}
          }
          rethrow;
        }
      }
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
      {bool prefetch = false,
      void Function()? onStart,
      bool hedge = false,
      bool Function()? abandoned}) async {
    final String flightKey = _flightKey;
    final bool Function() interest = abandoned ?? () => false;
    // A flight dropped as abandoned just before this caller
    // joined errors with _StaleLoad even though THIS caller
    // still needs the poster: rejoin once as a fresh flight
    // instead of failing the card.
    for (int attempt = 0; attempt < 2; attempt++) {
      _Flight? flight = _inflight[flightKey];
      if (flight == null) {
        flight = _Flight();
        flight.interests.add(interest);
        _inflight[flightKey] = flight;
        final _Flight f = flight;
        f.future = _downloadCapped(chunks,
            prefetch: prefetch,
            onWaiter: (_Waiter w) => f.waiter = w,
            onStart: () {
              f.started = true;
              onStart?.call();
              for (final void Function() cb in f.startCallbacks) {
                cb();
              }
              f.startCallbacks.clear();
            },
            hedge: hedge,
            abandoned: () => f.abandoned);
      } else {
        flight.interests.add(interest);
        // Promote the queued waiter to this joiner's class: a
        // visible card joining a prefetch flight, or a rescue
        // (hedge: false) joining a hedge flight, must not
        // inherit the lower class and starve behind the queue
        // it is now part of the visible front of (Part 1, 98).
        final _Waiter? w = flight.waiter;
        if (w != null && _queue.contains(w)) {
          bool promoted = false;
          if (!prefetch && w.prefetch) {
            w.prefetch = false;
            promoted = true;
          }
          if (!hedge && w.hedge) {
            w.hedge = false;
            promoted = true;
          }
          if (promoted) _wakeNext();
        }
        // Hedge clock starts at real download start, not on
        // join while still queued (see _Flight.started).
        if (onStart != null) {
          if (flight.started) {
            onStart();
          } else {
            flight.startCallbacks.add(onStart);
          }
        }
      }
      final Uint8List bytes;
      try {
        bytes = await flight.future;
      } on _StaleLoad {
        if (attempt == 0 && !interest()) continue;
        rethrow;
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
    throw const _StaleLoad();
  }

  /// Promote this candidate's queued flight to direct class.
  /// Called by the racing pair when the direct candidate has
  /// failed and the already-queued speculative proxy becomes
  /// the card's only rescue — as a hedge it waited behind
  /// every queued direct for as long as scrolling refilled
  /// the queue (Part 1, 94/96/97/98).
  void _promoteQueued() {
    final _Waiter? w = _inflight[_flightKey]?.waiter;
    if (w == null || !_queue.contains(w)) return;
    w.prefetch = false;
    w.hedge = false;
    _wakeNext();
  }

  Future<Uint8List> _downloadCapped(
      StreamController<ImageChunkEvent> chunks,
      {bool prefetch = false,
      void Function()? onStart,
      void Function(_Waiter)? onWaiter,
      bool hedge = false,
      bool Function()? abandoned}) async {
    // Fail fast to the next candidate (proxy) instead of queueing
    // a known-dead URL behind 100 visible cards first.
    if (_isDead) throw StateError('dead image: $url');
    if (abandoned != null && abandoned()) throw const _StaleLoad();
    _pruneQueue();
    final int limit = prefetch ? _prefetchBelow : _maxActive;
    final bool visibleWaiting = _queue.any((_Waiter w) => !w.prefetch);
    // No queue-jumping: with a free slot but waiters queued
    // (e.g. a hedge in its 40ms grace), a new arrival used to
    // take the slot at once, refilling every slot ahead of
    // the waiting proxy forever during a scroll. Enqueue and
    // let _wakeNext admit in fair order instead; it admits
    // immediately when a slot is truly free for this waiter.
    if (_active >= limit ||
        (prefetch && visibleWaiting) ||
        _queue.isNotEmpty) {
      final _Waiter wait =
          _Waiter(prefetch, abandoned: abandoned, hedge: hedge);
      onWaiter?.call(wait);
      _queue.add(wait);
      _pruneQueue(keep: wait);
      _wakeNext();
      // The waker counts this slot in _active before completing
      // the waiter, so waking several at once cannot over-admit.
      await wait.completer.future;
    } else {
      _active++;
    }
    onStart?.call();
    try {
      // Won/lost while queued: never spend a slot or bandwidth
      // downloading a poster nobody will show.
      if (abandoned != null && abandoned()) throw const _StaleLoad();
      return await _download(chunks, abandoned: abandoned);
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
    int prefetch = 0;
    for (final _Waiter w in _queue) {
      if (w.prefetch) prefetch++;
    }
    _queue.removeWhere((_Waiter w) {
      // Abandoned waiters (racing loser, every interested caller
      // already has a frame) are dropped even when visible:
      // they are not a card waiting for a poster any more.
      if (!identical(w, keep) && (w.abandoned?.call() ?? false)) {
        if (!w.completer.isCompleted) {
          w.completer.completeError(const _StaleLoad());
        }
        if (w.prefetch) prefetch--;
        return true;
      }
      // Visible waiters are never dropped (see _maxActive note):
      // dropping one left a permanent clapper on screen.
      if (!w.prefetch || identical(w, keep)) return false;
      final bool expired =
          now.difference(w.enqueued) > _prefetchQueueTtl;
      final bool overflow = prefetch > _maxQueuedPrefetch;
      if (!expired && !overflow) return false;
      prefetch--;
      if (!w.completer.isCompleted) {
        w.completer.completeError(const _StaleLoad());
      }
      return true;
    });
  }

  /// Wake every waiter that now fits: OLDEST visible first
  /// (FIFO). Newest-first starved the first rows for as long as
  /// Ruposh kept scrolling — each new card jumped ahead of the
  /// blank ones already on screen, so posters trickled in
  /// one-by-one and never finished. Prefetch only when no
  /// visible load is waiting and spare capacity exists.
  ///
  /// Hedge (proxy) waiters yield to direct waiters only while
  /// FRESH (<700ms queued): strict direct-first starved the
  /// proxy rescue behind a direct queue that scrolling keeps
  /// refilling — the direct host 403s/hangs, the working proxy
  /// never got a slot, and the whole Latest grid stayed
  /// placeholder for 24s+ despite full bandwidth (Part 1,
  /// 94/96/97/98). An aged hedge is older than the directs
  /// behind it, so plain FIFO across classes is the fair
  /// order and bounds every proxy's wait by its queue age.
  static void _wakeNext() {
    _pruneQueue();
    while (_active < _maxActive) {
      final int oldest =
          _queue.indexWhere((_Waiter w) => !w.prefetch);
      if (oldest < 0) break;
      int idx = oldest;
      final _Waiter head = _queue[oldest];
      if (head.hedge &&
          DateTime.now().difference(head.enqueued) <
              const Duration(milliseconds: 700)) {
        final int direct =
            _queue.indexWhere((_Waiter w) => !w.prefetch && !w.hedge);
        if (direct >= 0) {
          idx = direct;
        } else {
          // Hedge grace: the slot usually freed because the
          // pair's direct download just finished; its decode
          // completes the race a few ms later, making this
          // waiter abandoned. Admitting it instantly downloaded
          // the loser anyway (unit test: 32/40 proxies hit).
          // Wait 40ms once, then prune/admit for real. A hanging
          // direct's rescue is delayed by only that grace.
          final DateTime now = DateTime.now();
          if (head.graceUntil == null) {
            head.graceUntil =
                now.add(const Duration(milliseconds: 40));
            Timer(const Duration(milliseconds: 45), _wakeNext);
            break;
          }
          if (now.isBefore(head.graceUntil!)) break;
        }
      }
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

  Future<Uint8List> _download(StreamController<ImageChunkEvent> chunks,
      {bool Function()? abandoned}) async {
    if (_isDead) throw StateError('dead image: $url');
    // Headers must land fast (getUrl/close 4s each, 7s to first
    // byte) so a hanging host fails over to the proxy quickly.
    // But a body that IS flowing must not be killed at a fixed
    // 7s: under grid concurrency a 200KB+ poster on a
    // 1.1-2.0MB/s line legitimately needs longer, and killing
    // it near-complete wasted every byte and restarted from
    // zero on retry — full bandwidth, no finished poster
    // (Part 1, 98). Each chunk extends the deadline 4s, hard
    // cap 20s; the 3s idle timeout still cuts a stalled body.
    final DateTime started = DateTime.now();
    DateTime deadline = started.add(const Duration(seconds: 7));
    Duration remaining(Duration cap) {
      final Duration left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) throw TimeoutException('image: $url');
      return left < cap ? left : cap;
    }

    final Future<HttpClientRequest> requestFuture =
        _client.getUrl(Uri.base.resolve(url));
    final HttpClientRequest request;
    try {
      request =
          await requestFuture.timeout(remaining(const Duration(seconds: 4)));
    } catch (_) {
      // A timed-out getUrl still completes later and holds a
      // pooled connection nobody closes; enough of those
      // exhaust maxConnectionsPerHost for that host and every
      // later poster queues inside HttpClient holding a slot.
      unawaited(requestFuture.then((HttpClientRequest r) => r.abort(),
          onError: (Object _) {}));
      rethrow;
    }
    request.headers.set(HttpHeaders.acceptHeader, 'image/webp,image/*,*/*;q=0.8');
    // Browser UA + own-origin Referer by DEFAULT for every host:
    // the old app's <img> always sent a browser UA, and many
    // poster CDNs 403 the bare Dart UA (javtiful/avtik proven;
    // Show/Drama/photo hosts loaded headerless and blanked the
    // same way). Caller headers still override both.
    final Uri? uri = Uri.tryParse(url);
    final String host = uri?.host ?? '';
    request.headers.set(HttpHeaders.userAgentHeader,
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36');
    if (host.endsWith('javtiful.com') || host.endsWith('avtik.com')) {
      request.headers.set(
          HttpHeaders.refererHeader, 'https://javtiful.com/shorts');
    } else if (uri != null && host.isNotEmpty) {
      request.headers.set(HttpHeaders.refererHeader, '${uri.origin}/');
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
    if (abandoned != null && abandoned()) {
      request.abort();
      throw const _StaleLoad();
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
    // SVG/AVIF pass the image/ test but Flutter cannot decode
    // them here: they downloaded, failed decode, and the bytes
    // were disk-cached to fail again on the next visit. Fail
    // now so the chain tries the proxy (which may transcode).
    if (mime != null &&
        ((!mime.startsWith('image/') &&
                mime != 'application/octet-stream' &&
                mime != 'binary/octet-stream') ||
            mime == 'image/svg+xml' ||
            mime == 'image/avif')) {
      unawaited(response.drain<void>().catchError((_) {}));
      throw StateError('not an image ($mime): $url');
    }
    final data = BytesBuilder(copy: false);
    final total = response.contentLength < 0 ? null : response.contentLength;
    int emitted = 0;
    try {
      await for (final part
          in response.timeout(const Duration(seconds: 3))) {
        if (abandoned != null && abandoned()) {
          throw const _StaleLoad();
        }
        final DateTime now = DateTime.now();
        if (now.isAfter(deadline)) {
          throw TimeoutException('image: $url');
        }
        // Flowing body: extend (see deadline note above).
        final DateTime extended = now.add(const Duration(seconds: 4));
        final DateTime hardCap = started.add(const Duration(seconds: 20));
        deadline = extended.isBefore(hardCap) ? extended : hardCap;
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
    } catch (_) {
      // Free the pooled connection at once on idle-timeout /
      // deadline / abandoned / too-large instead of leaving
      // the response stream to time out on its own.
      request.abort();
      rethrow;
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
  // 1400ms, not 700: a normal poster on Ruposh's line often
  // lands in 0.7-1.4s, so the old hedge doubled most cards'
  // downloads (loser bytes stealing bandwidth from blank
  // cards). A fast failure (403/timeout) still launches the
  // proxy at once; only a hanging direct waits the hedge.
  const RacingDiskImage(this.candidates,
      {this.hedge = const Duration(milliseconds: 1400)});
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
      for (int attempt = 0; attempt < 2; attempt++) {
        if (attempt > 0) {
          await Future<void>.delayed(const Duration(seconds: 1));
        }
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
        // Only a transient failure earns the second pass; a real
        // 403/404 chain answer goes to the placeholder at once
        // (the widget retries later with backoff).
        if (lastError == null || !isTransientImageError(lastError)) break;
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

    void launch(DiskImage c, {bool rescue = false}) {
      final bool isFirst = launched == 0;
      launched++;
      unawaited(() async {
        try {
          final Uint8List bytes = await c._bytes(chunks,
              // Speculative proxy (direct still running) is a
              // hedge; a proxy launched because the direct
              // FAILED is the card's only rescue and queues as
              // a direct — as a hedge it starved behind every
              // queued direct during a scroll (Part 1, 98).
              hedge: !isFirst && !rescue,
              abandoned: () => done.isCompleted, onStart: () {
            // Hedge clock starts when the direct download really
            // starts, not while it is still queued: before, every
            // queued card also queued its proxy after 700ms,
            // doubling queue pressure exactly when the queue was
            // the problem.
            if (isFirst && pair.length > 1 && hedgeTimer == null) {
              hedgeTimer = Timer(hedge, () {
                if (!done.isCompleted && launched < pair.length) {
                  launch(pair[launched]);
                }
              });
            }
          });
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
            // now, not after the hedge delay, as a rescue.
            hedgeTimer?.cancel();
            launch(pair[launched], rescue: true);
          } else if (failed < pair.length) {
            // Direct failed after the speculative proxy was
            // already queued as a hedge: promote that waiter
            // to direct class (it is the only rescue left).
            pair.last._promoteQueued();
          } else {
            hedgeTimer?.cancel();
            done.completeError(firstError!);
          }
        }
      }());
    }

    launch(pair.first);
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
