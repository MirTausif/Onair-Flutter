// Manga reader prefetch / cache layer for Onair Flutter — STAGED,
// NO PUSH, layout NOT final (lane E, 2026-12-28; adversarial
// recheck lane C same day: cache-key collisions, unbounded
// cache/queue/waiters, prefetch stampede, stale-chapter and
// gate-close races, retry loops, corrupt-cache poisoning).
//
// Ruposh 2026-12-28 02:22 +06: the reader must show NO loading
// spinner and, as far as possible, no loading at all. This file is
// the data layer that makes that true; it contains no widgets.
// manga.dart (when Ruposh gives the layout) binds it and renders
// exactly three things while a chapter resolves:
//   instant      -> pages are already here, first frame is page 1
//   skeletonCover-> the title cover (already on screen from the
//                   detail page, already disk-cached) + chapter
//                   name. No spinner, no "Loading…", no
//                   "Trying another source…" text, ever.
//   failed       -> only after primary AND silent fallback both
//                   produced nothing: honest retry text.
// There is deliberately no phase that maps to a progress indicator.
//
// How "no loading" is achieved, in order of impact:
//  1. Warm before tap: detail screen warms the Continue chapter
//     (page list + first pages) and browse warms covers, so the
//     tap usually lands on `instant`.
//  2. While reading: next 5 pages always in flight / cached, and
//     the whole next chapter (page list + pages) prefetched in the
//     background at capped bandwidth, so chapter turns are instant.
//  3. Memory LRU + disk LRU for page bytes AND chapter page-lists,
//     so re-opening a chapter (even after app restart) is instant.
//  4. Silent source fallback: if the primary source is slow
//     (>1.5 s), empty, or fails — or its page list resolves but
//     the first page image fails fast (dead CDN / signed URL) —
//     other sources are searched in the background for the same
//     series + chapter number; first real page list wins. The
//     user sees the cover skeleton throughout, never a status
//     line. Series matching is exact-after-generic-words: token
//     containment accepted spin-offs as the same series.
//  5. Cancel on leave: leaving the reader cancels its queued and
//     in-flight prefetch; bandwidth is never spent on a chapter
//     nobody is reading. Visible page loads are never capped;
//     prefetch concurrency + bytes/sec + per-session byte budget
//     are capped, tighter on metered connections.
//
// Why not reuse net_image.dart DiskImage.prefetch? It takes bare
// URLs with no headers. Manga page CDNs commonly demand a Referer;
// a headerless prefetch would 403 and DiskImage would mark the URL
// dead for the session, poisoning the real visible load. So page
// bytes are fetched here with their headers and cached under a
// url+headers key; the UI renders MemoryImage(bytes) / cover via
// the existing CachedImage. If the coordinator later adds
// headers+touch-on-read to DiskImage, this layer can delegate.
//
// Pure Dart (no Flutter, no keys): transport and disk are injected,
// adultAllowed binds to AdultGate.open in manga.dart, exactly like
// manga_sources.dart (lane C), whose types this file builds on.

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'manga_sources.dart';

// ---------------------------------------------------------------------
// Config
// ---------------------------------------------------------------------

class MangaPrefetchConfig {
  const MangaPrefetchConfig({
    this.nextPages = 5,
    this.prevPages = 1,
    this.warmFirstPages = 5,
    this.nextChapterPagesMetered = 5,
    this.memoryCacheBytes = 48 << 20,
    this.memoryCacheEntries = 140,
    this.diskCacheBytes = 256 << 20,
    this.diskTtl = const Duration(days: 30),
    this.maxConcurrent = 4,
    this.maxPrefetchConcurrent = 1,
    this.prefetchBytesPerSecond = 2 << 20,
    this.prefetchBytesPerSecondMetered = 512 << 10,
    this.prefetchByteBudgetPerSession = 64 << 20,
    this.prefetchByteBudgetMetered = 16 << 20,
    this.fallbackAfter = const Duration(milliseconds: 1500),
    this.singlePageGrace = const Duration(seconds: 3),
    this.pageFetchTimeout = const Duration(seconds: 20),
    this.coverWarmLimit = 24,
    this.fallbackPoolLimit = 12,
    this.chapterListTtl = const Duration(days: 7),
    this.maxPageBytes = 32 << 20,
    this.maxPagesPerChapter = 600,
    this.pageFailureBackoff = const Duration(seconds: 45),
    this.visiblePageFailureBackoff = const Duration(seconds: 4),
    this.resolveFailureBackoff = const Duration(seconds: 30),
  });

  /// Pages kept ready ahead of the current page (Ruposh: next 5).
  final int nextPages;
  final int prevPages;

  /// First pages warmed when a chapter is merely visible/tappable
  /// on the detail screen, before any tap.
  final int warmFirstPages;

  /// Next-chapter pages prefetched on a metered connection. On
  /// unmetered the whole next chapter is prefetched (bandwidth cap
  /// still applies); 0 here would mean whole chapter even metered.
  final int nextChapterPagesMetered;

  final int memoryCacheBytes;
  final int memoryCacheEntries;
  final int diskCacheBytes;
  final Duration diskTtl;

  /// Download slots. Visible pages may use all of them and jump the
  /// queue; prefetch only ever uses [maxPrefetchConcurrent].
  final int maxConcurrent;
  final int maxPrefetchConcurrent;

  /// Prefetch pacing cap (visible loads exempt). 0 = uncapped.
  final int prefetchBytesPerSecond;
  final int prefetchBytesPerSecondMetered;

  /// Total prefetch bytes one reader session may spend; stops a
  /// long chapter + next chapter from eating a data pack. Visible
  /// loads and the next-5 window are exempt (they are the reading).
  final int prefetchByteBudgetPerSession;
  final int prefetchByteBudgetMetered;

  /// Primary source gets this long alone before silent fallback
  /// starts in parallel. Slow is treated like failing — the cover
  /// skeleton must not sit there while one host hangs.
  final Duration fallbackAfter;

  /// A 1-page result is usually an external/placeholder chapter
  /// (MangaDex), not a real chapter: fallback gets this long to
  /// beat it with a real page list before the single page is used.
  final Duration singlePageGrace;

  final Duration pageFetchTimeout;
  final int coverWarmLimit;

  /// Silent fallback searches at most this many other sources
  /// (caller orders proven-ok first); searching hundreds of hosts
  /// for one chapter would hammer them and the battery.
  final int fallbackPoolLimit;

  /// Page-list cache lifetime. Signed CDN page URLs can die long
  /// before this; that is recovered by first-page-failure
  /// invalidation + silent fallback in openChapter, not by making
  /// every re-open wait on the network.
  final Duration chapterListTtl;

  /// Hard ceiling for one page image. The injected transport
  /// returns whole bytes, so an unbounded "image" is an OOM
  /// before any cache cap can help; oversize fails, never seats.
  /// 32 MiB is far above a real highest-quality manga page.
  final int maxPageBytes;
  final int maxPagesPerChapter;

  /// Failure backoff so a dead CDN is not hammered on every page
  /// turn / scroll callback. Visible loads get a short backoff;
  /// an explicit retry passes forceRetry and bypasses both.
  final Duration pageFailureBackoff;
  final Duration visiblePageFailureBackoff;

  /// Background (warm / next-chapter) resolves that just failed
  /// are not retried for this long. A user tap always retries.
  final Duration resolveFailureBackoff;
}

// ---------------------------------------------------------------------
// Cancellation (cancel on leave)
// ---------------------------------------------------------------------

class MangaCancelToken {
  bool _cancelled = false;
  final List<void Function()> _listeners = <void Function()>[];

  bool get cancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final void Function() l in List<void Function()>.of(_listeners)) {
      try {
        l();
      } catch (_) {}
    }
    _listeners.clear();
  }

  void onCancel(void Function() listener) {
    if (_cancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
  }
}

/// One reader visit. manga.dart creates it in initState, calls
/// [leave] in dispose. Everything the session queued or started is
/// cancelled; bytes another live session also wants keep downloading
/// (shared in-flight jobs are refcounted by waiter).
class MangaReaderSession {
  MangaReaderSession(this.id);

  final String id;
  final MangaCancelToken token = MangaCancelToken();
  int prefetchBytesSpent = 0;
  bool get left => token.cancelled;
  void leave() => token.cancel();
}

// ---------------------------------------------------------------------
// Injected transport + disk
// ---------------------------------------------------------------------

/// Fetch raw image bytes. UI binds dart:io HttpClient with the same
/// UA/redirect rules as adult_fetch; MUST abort the request when
/// [token] cancels (that is what makes cancel-on-leave real rather
/// than cosmetic) and throw on non-200 / empty body.
/// Real download progress: received bytes so far and the
/// server-declared total (null when the server sends no
/// Content-Length — UI must then show bytes, never a fake %).
typedef MangaBytesProgress = void Function(int received, int? total);

typedef MangaBytesFetch = Future<Uint8List> Function(
  Uri url, {
  Map<String, String> headers,
  MangaCancelToken? token,
  MangaBytesProgress? onBytes,
});

/// Disk backing for page bytes + small JSON meta (index, page
/// lists). UI binds files under the app cache dir (same home as
/// net_image's onair_img, separate subdir e.g. onair_manga).
/// Keys handed here are filesystem-safe ([a-z0-9_-] only).
abstract class MangaDiskStore {
  Future<Uint8List?> read(String key);
  Future<void> write(String key, Uint8List bytes);
  Future<void> delete(String key);
  Future<String?> readMeta(String key);
  Future<void> writeMeta(String key, String value);
  Future<void> deleteMeta(String key);
}

// ---------------------------------------------------------------------
// Open state — the only thing the reader UI renders
// ---------------------------------------------------------------------

enum MangaReaderPhase { instant, skeletonCover, ready, failed }

/// First-frame state for opening a chapter. [showSpinner] is a
/// constant false by design (Ruposh: no spinner); it exists so a
/// widget test / review can assert the rule instead of trusting it.
/// [statusText] stays empty in every phase except [failed] —
/// fallback is silent, there is no "Trying another source…".
class MangaReaderOpenState {
  const MangaReaderOpenState({
    required this.phase,
    required this.title,
    required this.chapter,
    this.pages = const <MangaPageImage>[],
    this.firstPageBytes,
    this.actualSourceId = '',
    this.fromCache = false,
    this.statusText = '',
  });

  final MangaReaderPhase phase;
  final MangaTitle title;
  final MangaChapter chapter;

  /// Ordered pages when phase is instant/ready; empty on skeleton.
  final List<MangaPageImage> pages;

  /// Bytes of the start page when already in memory, so frame one
  /// is the page itself, not even a placeholder.
  final Uint8List? firstPageBytes;

  /// Source the pages really came from (silent fallback may differ
  /// from chapter.sourceId); headers/translation key off this.
  final String actualSourceId;
  final bool fromCache;
  final String statusText;

  bool get showSpinner => false;

  /// Cover the skeleton shows: already visible on the detail page
  /// and already in the poster disk cache, so it paints instantly.
  String get skeletonCoverUrl => title.coverUrl;
}

/// Emitted when page bytes land in cache; reader setStates only if
/// the key belongs to its chapter. No polling, no spinner timers.
class MangaPageReady {
  const MangaPageReady(this.key, this.bytes);
  final String key;
  final Uint8List bytes;
}

/// In-flight page download progress (Ruposh 2026-12-28 05:30:
/// slow sites showed just 1 page with no sign of loading —
/// show the real percentage). [fraction] is null when the
/// server gave no total; the UI then shows received KB only.
class MangaPageLoadProgress {
  const MangaPageLoadProgress(this.key, this.received, this.total);
  final String key;
  final int received;
  final int? total;
  double? get fraction =>
      (total == null || total! <= 0) ? null : (received / total!).clamp(0.0, 1.0);
}

enum MangaFetchPriority { visible, nextPages, nextChapter, coverWarm }

class MangaPrefetchStats {
  int memoryHits = 0;
  int diskHits = 0;
  int downloads = 0;
  int downloadFailures = 0;
  int bytesDownloaded = 0;
  int bytesPrefetched = 0;
  int cancelledJobs = 0;
  int fallbackWins = 0;
  int instantOpens = 0;
  int skeletonOpens = 0;
}

// ---------------------------------------------------------------------
// Keys / hashing
// ---------------------------------------------------------------------

String _fnv(String s) {
  var a = 0xcbf29ce484222325;
  var b = 0x84222325cbf29ce4;
  for (final int c in utf8.encode(s)) {
    a = (a ^ c) * 0x100000001b3;
    b = (b * 0x100000001b3) ^ c;
  }
  return '${a.toRadixString(36)}_${b.toRadixString(36)}_${s.length}';
}

/// Length-prefixed field encoding for key material. A plain
/// 'a|b=c&d=e' join is ambiguous: {a: 'b&c=d'} and {a: 'b', c: 'd'}
/// produced the SAME key, so one fetch could serve another's
/// bytes. Length prefixes make the encoding injective.
String _enc(String s) => '${s.length}:$s;';

/// Cache key for one page image. Headers are part of the key: the
/// same URL behind a different Referer is a different fetch, and a
/// headerless failure must never poison the headered one. Header
/// names are case-insensitive, so 'Referer' and 'referer' must
/// share one entry instead of downloading twice.
String mangaPageCacheKey(MangaPageImage page) {
  if (page.headers.isEmpty) return 'img_${_fnv(_enc(page.url))}';
  final List<String> entries = <String>[
    for (final MapEntry<String, String> e in page.headers.entries)
      '${_enc(e.key.trim().toLowerCase())}${_enc(e.value.trim())}',
  ]..sort();
  return 'img_${_fnv('${_enc(page.url)}${entries.join()}')}';
}

String _chapterKey(MangaChapter c) =>
    'chap_${_fnv('${_enc(c.sourceId)}${_enc(c.url)}')}';

/// Chapter number from a label, preferring an explicit
/// chapter/episode marker. The naive first-number parse reads
/// "Vol 2 Chapter 5" as chapter 2 and "2024 Chapter 5" as 2024,
/// which then prefetches / fallbacks to the wrong chapter.
double? mangaPrefetchChapterNumber(String name, [double? known]) {
  if (known != null && known.isFinite && known >= 0) return known;
  final String lower = name.toLowerCase();
  final RegExpMatch? marked = RegExp(
          r'(?:\b(?:chapter|chap|ch|episode|ep)\b|#)\s*[-:.]?\s*(\d+(?:\.\d+)?)')
      .firstMatch(lower);
  if (marked != null) return double.tryParse(marked.group(1)!);
  final String stripped = lower
      .replaceAll(
          RegExp(r'\b(?:vol(?:ume)?|season|part)\s*\d+(?:\.\d+)?'), ' ')
      .replaceAll(RegExp(r'\b(?:19|20)\d\d\b'), ' ');
  final RegExpMatch? first =
      RegExp(r'(\d+(?:\.\d+)?)').firstMatch(stripped);
  return first == null ? null : double.tryParse(first.group(1)!);
}

/// Next chapter by number (nearest greater), never raw list
/// position — sources disagree on order (MangaDex asc, HTML sites
/// newest-first; carried manga.dart learned this). Falls back to
/// list order (newest-first, so next = previous index) only when
/// numbers are unknown.
MangaChapter? mangaNextChapter(
    List<MangaChapter> chapters, MangaChapter current) {
  final double? cur =
      mangaPrefetchChapterNumber(current.name, current.number);
  if (cur != null) {
    MangaChapter? best;
    double? bestNum;
    for (final MangaChapter c in chapters) {
      if (c.url == current.url && c.sourceId == current.sourceId) continue;
      final double? n = mangaPrefetchChapterNumber(c.name, c.number);
      if (n == null || n <= cur) continue;
      // Tie (duplicate release groups): prefer the current source.
      if (bestNum == null ||
          n < bestNum ||
          (n == bestNum &&
              c.sourceId == current.sourceId &&
              best!.sourceId != current.sourceId)) {
        best = c;
        bestNum = n;
      }
    }
    // Known number, nothing greater: this IS the latest chapter.
    // The old list-position fallback returned the PREVIOUS chapter
    // as "next" here and prefetched it as the turn target.
    return best;
  }
  // Unknown current number: only trust list position when the
  // list's own numbers prove its direction (MangaDex asc, HTML
  // sites newest-first). Guessing direction prefetches the
  // previous chapter half the time; no prefetch beats wrong.
  final int i = chapters.indexWhere((MangaChapter c) =>
      c.url == current.url && c.sourceId == current.sourceId);
  if (i < 0) return null;
  final List<double> nums = <double>[
    for (final MangaChapter c in chapters)
      if (mangaPrefetchChapterNumber(c.name, c.number) != null)
        mangaPrefetchChapterNumber(c.name, c.number)!,
  ];
  if (nums.length < 2 || nums.first == nums.last) return null;
  if (nums.first < nums.last) {
    return i + 1 < chapters.length ? chapters[i + 1] : null;
  }
  return i > 0 ? chapters[i - 1] : null;
}

// ---------------------------------------------------------------------
// Prefetcher
// ---------------------------------------------------------------------

class _Job {
  _Job(this.key, this.page, this.priority, this.seq, this.epoch);
  final String key;
  final MangaPageImage page;
  MangaFetchPriority priority;
  final int seq;

  /// Gate/dispose epoch at creation; a job from before an
  /// adult-gate close must never seat its bytes afterwards.
  final int epoch;
  final MangaCancelToken token = MangaCancelToken();

  /// ONE shared future for every caller. The old per-caller waiter
  /// list grew without bound when scroll/page callbacks re-asked
  /// for a page whose download was hanging.
  final Completer<Uint8List?> completer = Completer<Uint8List?>();
  final Set<MangaReaderSession> sessions = <MangaReaderSession>{};
  bool started = false;
  bool abandoned = false;
  bool slotReleased = false;

  /// True when any caller asked at nextChapter priority: those
  /// bytes count against the session prefetch budget. The next-5
  /// reading window does not (it is the reading, not speculation).
  bool budgeted = false;
  // Slot accounting frozen at start: a queued prefetch upgraded
  // to visible mid-flight must still release its prefetch slot.
  bool countedPrefetch = false;
  // A waiter with no session (warm) keeps the job alive even if
  // every session that also wanted it has left.
  bool hasAnonymousWaiter = false;
  bool get isPrefetch => priority != MangaFetchPriority.visible;
  bool get orphaned =>
      !hasAnonymousWaiter &&
      sessions.isNotEmpty &&
      sessions.every((MangaReaderSession s) => s.left);
}

class _DiskEntry {
  _DiskEntry(this.size, this.lastAccessMs);
  int size;
  int lastAccessMs;
}

class _ChapterPages {
  _ChapterPages(this.pages, this.actualSourceId, this.atMs,
      {this.adult = false, this.fromCache = false});
  final List<MangaPageImage> pages;
  final String actualSourceId;
  final int atMs;

  /// Pages came from an adult-gated source/title. Re-checked at
  /// seat and at every cache return, so closing the gate mid-flight
  /// cannot seat or serve them.
  final bool adult;
  final bool fromCache;

  _ChapterPages asCached() => _ChapterPages(pages, actualSourceId, atMs,
      adult: adult, fromCache: true);
}

class _Resolving {
  _Resolving(this.future, this.owner);
  final Future<_ChapterPages?> future;
  final MangaReaderSession? owner;
}

class MangaPrefetcher {
  MangaPrefetcher({
    required this.fetchBytes,
    required this.adultAllowed,
    this.disk,
    this.health,
    this.config = const MangaPrefetchConfig(),
    this.onProgress,
  });

  /// Reading-progress sink (UI persists via MangaProgressStore).
  /// Fired from openChapter / onPageChanged / reportProgress only
  /// when the page actually changes, so a vertical-scroll callback
  /// storm cannot turn into a pref-write storm. This layer had no
  /// progress save at all before: place was lost unless the widget
  /// remembered to write it on every path.
  final void Function(MangaProgress progress)? onProgress;

  final MangaBytesFetch fetchBytes;

  /// Bound to AdultGate.open. Checked before any fallback search
  /// that could touch an adult source, and again before results are
  /// seated — gate closing mid-flight drops adult work silently.
  final bool Function() adultAllowed;
  final MangaDiskStore? disk;
  final MangaSourceHealth? health;
  final MangaPrefetchConfig config;
  final MangaPrefetchStats stats = MangaPrefetchStats();

  bool _metered = false;
  bool get metered => _metered;

  /// UI feeds connectivity changes here; caps tighten immediately
  /// for jobs not yet started.
  void setMetered(bool value) => _metered = value;

  // Sanitized config: a zero/negative slot count deadlocked the
  // queue forever (waiters never completed), and negative windows
  // threw in take()/clamp(). Bad config degrades, never hangs.
  int get _bytesPerSecond {
    final int v = _metered
        ? config.prefetchBytesPerSecondMetered
        : config.prefetchBytesPerSecond;
    return v < 0 ? 0 : v;
  }

  int get _sessionBudget {
    final int v = _metered
        ? config.prefetchByteBudgetMetered
        : config.prefetchByteBudgetPerSession;
    return v < 0 ? 0 : v;
  }

  int get _maxConcurrent => config.maxConcurrent.clamp(1, 16);
  int get _maxPrefetchConcurrent =>
      config.maxPrefetchConcurrent.clamp(0, _maxConcurrent);
  int get _memCapBytes =>
      config.memoryCacheBytes < 0 ? 0 : config.memoryCacheBytes;
  int get _memCapEntries => config.memoryCacheEntries.clamp(1, 10000);
  int get _diskCapBytes =>
      config.diskCacheBytes < 0 ? 0 : config.diskCacheBytes;
  int get _maxPageBytes => config.maxPageBytes <= 0
      ? (32 << 20)
      : config.maxPageBytes.clamp(1, 64 << 20);
  static Duration _nonNeg(Duration d) =>
      d.isNegative ? Duration.zero : d;

  bool _disposed = false;
  int _epoch = 0;

  // Memory LRU (insertion order = recency; reinsert on hit).
  final LinkedHashMap<String, Uint8List> _mem =
      LinkedHashMap<String, Uint8List>();
  int _memBytes = 0;

  // Pins are per-session: the old single global set meant one
  // reader leaving (or turning a page) unpinned another reader's
  // window, and its pages could be evicted mid-read.
  final Map<MangaReaderSession, Set<String>> _pinsBySession =
      <MangaReaderSession, Set<String>>{};
  bool _isPinned(String key) =>
      _pinsBySession.values.any((Set<String> s) => s.contains(key));

  // Failure backoff (bounded, insertion-ordered).
  final LinkedHashMap<String, int> _pageFailedAt =
      LinkedHashMap<String, int>();
  final LinkedHashMap<String, int> _resolveFailedAt =
      LinkedHashMap<String, int>();

  // Next-chapter prefetch dedupe: onPageChanged re-triggered the
  // whole next-chapter loop on EVERY page turn (disk reads for
  // every page, or re-download attempts for every failed page).
  final Set<(MangaReaderSession, String)> _nextInFlight =
      <(MangaReaderSession, String)>{};
  final Map<MangaReaderSession, Set<String>> _nextDone =
      <MangaReaderSession, Set<String>>{};
  final Set<String> _warmInFlight = <String>{};
  final Map<MangaReaderSession, String> _lastProgressKey =
      <MangaReaderSession, String>{};

  // Chapter page-lists, memory LRU (small; disk meta backs restart).
  final LinkedHashMap<String, _ChapterPages> _chapterMem =
      LinkedHashMap<String, _ChapterPages>();
  static const int _chapterMemCap = 48;

  // Disk index.
  final Map<String, _DiskEntry> _diskIndex = <String, _DiskEntry>{};
  int _diskBytes = 0;
  Future<void>? _diskLoaded;
  bool _diskIndexReady = false;
  Timer? _indexSaveTimer;
  Future<void> _indexSaveChain = Future<void>.value();

  // Scheduler.
  final Map<String, _Job> _jobs = <String, _Job>{};
  final List<_Job> _queue = <_Job>[];
  int _active = 0;
  int _activePrefetch = 0;
  int _seq = 0;

  final Map<String, _Resolving> _resolving = <String, _Resolving>{};

  final StreamController<MangaPageReady> _ready =
      StreamController<MangaPageReady>.broadcast();
  Stream<MangaPageReady> get pageReady => _ready.stream;
  final StreamController<MangaPageLoadProgress> _loadProgress =
      StreamController<MangaPageLoadProgress>.broadcast();
  Stream<MangaPageLoadProgress> get pageLoadProgress =>
      _loadProgress.stream;

  int get memoryCacheBytes => _memBytes;
  int get diskCacheBytes => _diskBytes;
  int get queuedJobs => _queue.length;
  int get activeJobs => _active;

  // ---- memory cache -------------------------------------------------

  Uint8List? _memGet(String key) {
    final Uint8List? hit = _mem.remove(key);
    if (hit == null) return null;
    _mem[key] = hit; // most-recent
    return hit;
  }

  void _memPut(String key, Uint8List bytes) {
    final Uint8List? old = _mem.remove(key);
    if (old != null) _memBytes -= old.length;
    if (_memCapBytes == 0 || bytes.length > _memCapBytes) {
      return; // disk only
    }
    _mem[key] = bytes;
    _memBytes += bytes.length;
    while (_memBytes > _memCapBytes || _mem.length > _memCapEntries) {
      // Non-pinned LRU first, then pinned LRU. The old loop broke
      // out when only pinned entries remained, so a window of
      // large pages retained multiples of the cap (OOM on phone).
      // Pins are a preference, never a licence to exceed the cap.
      String? victim;
      for (final String k in _mem.keys) {
        if (!_isPinned(k) && k != key) {
          victim = k;
          break;
        }
      }
      victim ??= _mem.keys.firstWhere((String k) => k != key,
          orElse: () => '');
      if (victim.isEmpty) break;
      _memBytes -= _mem.remove(victim)!.length;
    }
  }

  /// Synchronous peek for widget build: bytes or null, never a
  /// future, so build never waits and never spins. Pass
  /// [adult] for adult-title pages: cached adult bytes are never
  /// served while the gate is closed.
  Uint8List? pageBytesIfCached(MangaPageImage page,
      {bool adult = false}) {
    if (adult && !adultAllowed()) return null;
    return _memGet(mangaPageCacheKey(page));
  }

  bool isPageCached(MangaPageImage page, {bool adult = false}) {
    if (adult && !adultAllowed()) return false;
    return _mem.containsKey(mangaPageCacheKey(page));
  }

  /// Build-path peek by precomputed key: no cache-key hashing
  /// and NO LRU touch. pageBytesIfCached removes+reinserts on
  /// every call, so every widget build mutated the LRU map and
  /// cacheExtent neighbours looked most-recently-used (reader
  /// lag + wrong eviction). Recency is updated by real fetches.
  Uint8List? pageBytesPeekKey(String key, {bool adult = false}) {
    if (adult && !adultAllowed()) return null;
    return _mem[key];
  }

  bool isPageKeyCached(String key, {bool adult = false}) {
    if (adult && !adultAllowed()) return false;
    return _mem.containsKey(key);
  }

  /// Drop one page from memory + disk (UI decode failure, dead
  /// signed URL). Without this a corrupt/truncated cached page was
  /// served forever and the network was never retried.
  void invalidatePage(MangaPageImage page) {
    final String key = mangaPageCacheKey(page);
    final Uint8List? old = _mem.remove(key);
    if (old != null) _memBytes -= old.length;
    _pageFailedAt.remove(key);
    final MangaDiskStore? d = disk;
    if (d == null) return;
    void drop() {
      final _DiskEntry? entry = _diskIndex.remove(key);
      if (entry != null) _diskBytes -= entry.size;
      unawaited(d.delete(key).catchError((Object _) {}));
      _scheduleIndexSave();
    }

    // If the index has not loaded yet, dropping now would be
    // undone when the stored index loads and resurrects the page.
    if (_diskIndexReady) {
      drop();
    } else {
      unawaited(_ensureDiskIndex().then((_) => drop()));
    }
  }

  // ---- disk cache ---------------------------------------------------

  Future<void> _ensureDiskIndex() {
    final MangaDiskStore? d = disk;
    if (d == null) return Future<void>.value();
    return _diskLoaded ??= () async {
      try {
        final String? raw = await d.readMeta('manga_index_v1');
        if (raw == null || raw.isEmpty || raw.length > (4 << 20)) return;
        final Object? decoded = jsonDecode(raw);
        if (decoded is! Map) return;
        final int now = DateTime.now().millisecondsSinceEpoch;
        // Index keys reach d.delete()/d.read() in the disk binding,
        // which joins them onto a directory: an unvalidated key
        // ('../../x') is a path traversal, a negative size makes
        // _diskBytes negative so eviction never runs (unbounded
        // disk), and a future timestamp never expires. Validate all.
        final RegExp safeKey = RegExp(r'^img_[a-z0-9_-]+$');
        decoded.forEach((Object? k, Object? v) {
          if (k is String && v is List && v.length == 2) {
            if (!safeKey.hasMatch(k)) return;
            if (v[0] is! num || v[1] is! num) return;
            final int size = (v[0] as num).toInt();
            final int at = (v[1] as num).toInt();
            if (size <= 0 || size > _diskCapBytes) return;
            if (at < 0 || at > now + const Duration(days: 1).inMilliseconds) {
              return;
            }
            if (now - at > _nonNeg(config.diskTtl).inMilliseconds) {
              unawaited(d.delete(k).catchError((Object _) {}));
              return;
            }
            final _DiskEntry? dup = _diskIndex[k];
            if (dup != null) _diskBytes -= dup.size;
            _diskIndex[k] = _DiskEntry(size, at);
            _diskBytes += size;
          }
        });
      } catch (_) {
        // Corrupt index = cold cache, never a crash / spinner.
        _diskIndex.clear();
        _diskBytes = 0;
      } finally {
        _diskIndexReady = true;
      }
    }();
  }

  void _scheduleIndexSave() {
    _indexSaveTimer?.cancel();
    _indexSaveTimer = Timer(const Duration(milliseconds: 500), flushDiskIndex);
  }

  /// Persist the disk index now. Called on reader leave / dispose
  /// so a kill right after reading cannot orphan cached page files
  /// (bytes on disk but no index entry = cold cache next launch).
  void flushDiskIndex() {
    _indexSaveTimer?.cancel();
    final MangaDiskStore? d = disk;
    if (d == null) return;
    // Never write before the stored index has loaded: flushing an
    // empty in-memory index (reader leave / dispose before any
    // disk op) clobbered the real index and orphaned every cached
    // page file. Saves are also serialized and snapshot at write
    // time, so a slow older write cannot overwrite a newer index.
    _indexSaveChain = _indexSaveChain.then((_) async {
      if (!_diskIndexReady) await _ensureDiskIndex();
      final Map<String, List<int>> out = <String, List<int>>{
        for (final MapEntry<String, _DiskEntry> e in _diskIndex.entries)
          e.key: <int>[e.value.size, e.value.lastAccessMs],
      };
      await d.writeMeta('manga_index_v1', jsonEncode(out));
    }).catchError((Object _) {});
    unawaited(_indexSaveChain);
  }

  Future<Uint8List?> _diskGet(String key) async {
    final MangaDiskStore? d = disk;
    if (d == null) return null;
    await _ensureDiskIndex();
    final _DiskEntry? entry = _diskIndex[key];
    if (entry == null) return null;
    try {
      final Uint8List? bytes = await d.read(key);
      if (bytes == null ||
          bytes.isEmpty ||
          bytes.length > _maxPageBytes ||
          !_looksLikeImage(bytes)) {
        // Missing, oversize, or corrupt/truncated on disk: drop it
        // and let the caller go to network. Serving it seated the
        // poison in memory too and no retry ever happened.
        _diskBytes -= entry.size;
        _diskIndex.remove(key);
        unawaited(d.delete(key).catchError((Object _) {}));
        _scheduleIndexSave();
        return null;
      }
      if (bytes.length != entry.size) {
        // Index size is a claim, not truth; keep accounting honest.
        _diskBytes += bytes.length - entry.size;
        entry.size = bytes.length;
      }
      entry.lastAccessMs = DateTime.now().millisecondsSinceEpoch;
      _scheduleIndexSave();
      return bytes;
    } catch (_) {
      return null;
    }
  }

  Future<void> _diskPut(String key, Uint8List bytes) async {
    final MangaDiskStore? d = disk;
    if (d == null ||
        _diskCapBytes == 0 ||
        bytes.length > _diskCapBytes ||
        bytes.length > _maxPageBytes) {
      return;
    }
    await _ensureDiskIndex();
    try {
      await d.write(key, bytes);
    } catch (_) {
      return;
    }
    final _DiskEntry? old = _diskIndex[key];
    if (old != null) _diskBytes -= old.size;
    _diskIndex[key] =
        _DiskEntry(bytes.length, DateTime.now().millisecondsSinceEpoch);
    _diskBytes += bytes.length;
    // LRU evict oldest-access first; pinned (current window) last.
    while (_diskBytes > _diskCapBytes && _diskIndex.length > 1) {
      String? victim;
      int victimAt = 1 << 62;
      _diskIndex.forEach((String k, _DiskEntry e) {
        if (k == key) return;
        final int score =
            _isPinned(k) ? e.lastAccessMs + (1 << 40) : e.lastAccessMs;
        if (score < victimAt) {
          victimAt = score;
          victim = k;
        }
      });
      if (victim == null) break;
      _diskBytes -= _diskIndex.remove(victim)!.size;
      unawaited(d.delete(victim!).catchError((Object _) {}));
    }
    _scheduleIndexSave();
  }

  // ---- image fetch scheduler ---------------------------------------

  /// Bytes for one page: memory -> disk -> network (deduped,
  /// priority-queued, capped if prefetch). Null = failed/cancelled;
  /// caller shows cover-skeleton placeholder, never a spinner, and
  /// a later visible request retries (failures are not cached).
  Future<Uint8List?> fetchPage(
    MangaPageImage page, {
    MangaFetchPriority priority = MangaFetchPriority.visible,
    MangaReaderSession? session,
    bool adult = false,
    bool forceRetry = false,
  }) async {
    if (_disposed) return null;
    if (adult && !adultAllowed()) return null;
    if (session != null && session.left) return null;
    final String key = mangaPageCacheKey(page);
    final Uint8List? mem = _memGet(key);
    if (mem != null) {
      stats.memoryHits++;
      return mem;
    }
    final Uint8List? diskHit = await _diskGet(key);
    if (diskHit != null) {
      if (adult && !adultAllowed()) return null;
      stats.diskHits++;
      _memPut(key, diskHit);
      return diskHit;
    }
    if (_disposed || (session != null && session.left)) return null;
    if (adult && !adultAllowed()) return null;
    // A job may have completed and seated memory while this call
    // waited on disk; without this recheck it queued a duplicate
    // download of bytes already in cache (stampede on slow disk).
    final Uint8List? mem2 = _memGet(key);
    if (mem2 != null) {
      stats.memoryHits++;
      return mem2;
    }
    // Failure backoff: page turns / scroll callbacks re-asking for
    // a dead page must not re-hit its CDN every time. An explicit
    // user retry (forceRetry) always goes through.
    if (!forceRetry && !_jobs.containsKey(key)) {
      final int? failedAt = _pageFailedAt[key];
      if (failedAt != null) {
        final Duration backoff =
            priority == MangaFetchPriority.visible
                ? _nonNeg(config.visiblePageFailureBackoff)
                : _nonNeg(config.pageFailureBackoff);
        if (DateTime.now().millisecondsSinceEpoch - failedAt <
            backoff.inMilliseconds) {
          return null;
        }
      }
    }
    // Cover warming is the lowest value work in the system; an
    // unbounded queue of it (fast scroll through browse) delays
    // real pages and burns battery after the user has moved on.
    if (priority == MangaFetchPriority.coverWarm &&
        _queue.length >= 64 &&
        !_jobs.containsKey(key)) {
      return null;
    }
    // Bounded prefetch queue + zero prefetch slots: queued
    // speculation must not grow without bound behind slow
    // downloads, and a 0-slot config must fail fast, not hang
    // every prefetch waiter forever.
    if (priority != MangaFetchPriority.visible &&
        !_jobs.containsKey(key) &&
        (_maxPrefetchConcurrent == 0 || _queue.length >= 128)) {
      return null;
    }

    _Job? job = _jobs[key];
    if (job == null || job.abandoned) {
      job = _Job(key, page, priority, _seq++, _epoch);
      _jobs[key] = job;
      _queue.add(job);
    } else if (priority.index < job.priority.index) {
      // A visible request joining a queued prefetch upgrades it.
      job.priority = priority;
    }
    if (priority == MangaFetchPriority.nextChapter) job.budgeted = true;
    if (session != null) {
      job.sessions.add(session);
    } else {
      job.hasAnonymousWaiter = true;
    }
    _pump();
    return job.completer.future;
  }

  void _pump() {
    _queue.sort((_Job a, _Job b) {
      final int p = a.priority.index.compareTo(b.priority.index);
      return p != 0 ? p : a.seq.compareTo(b.seq);
    });
    while (_queue.isNotEmpty && _active < _maxConcurrent) {
      _Job? next;
      for (final _Job j in _queue) {
        if (j.isPrefetch && _activePrefetch >= _maxPrefetchConcurrent) {
          continue;
        }
        next = j;
        break;
      }
      if (next == null) return;
      _queue.remove(next);
      // Cancel-on-leave: every session that wanted it has left and
      // nobody visible is waiting -> drop before spending bandwidth.
      if (next.orphaned) {
        stats.cancelledJobs++;
        _finish(next, null);
        continue;
      }
      next.started = true;
      next.countedPrefetch = next.isPrefetch;
      _active++;
      if (next.countedPrefetch) _activePrefetch++;
      unawaited(_run(next));
    }
  }

  Future<void> _run(_Job job) async {
    final Stopwatch sw = Stopwatch()..start();
    Uint8List? bytes;
    try {
      final Uri? uri = Uri.tryParse(job.page.url);
      if (uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty) {
        throw StateError('bad page url');
      }
      final Duration timeout = _nonNeg(config.pageFetchTimeout);
      int lastEmitMs = 0;
      int lastPct = -1;
      bytes = await fetchBytes(uri,
              headers: _cleanHeaders(job.page.headers),
              token: job.token, onBytes: (int received, int? total) {
        if (_loadProgress.isClosed || job.abandoned) return;
        final int now = DateTime.now().millisecondsSinceEpoch;
        final int pct = (total == null || total <= 0)
            ? -1
            : (received * 100 ~/ total);
        // Change-only: at most ~7 emits/sec and only when the
        // visible number actually moves.
        if (now - lastEmitMs < 140 && pct == lastPct) return;
        lastEmitMs = now;
        lastPct = pct;
        _loadProgress
            .add(MangaPageLoadProgress(job.key, received, total));
      })
          .timeout(timeout, onTimeout: () {
        job.token.cancel(); // abort the socket, not just the wait
        throw TimeoutException('page fetch', timeout);
      });
      if (bytes.length > _maxPageBytes || !_looksLikeImage(bytes)) {
        // HTML challenge / error page with a 200, a truncated
        // image, or an oversize body: not a page. Never cache it,
        // never show it.
        bytes = null;
        stats.downloadFailures++;
      }
    } catch (_) {
      bytes = null;
      stats.downloadFailures++;
    }
    sw.stop();

    final bool discard =
        job.abandoned || job.epoch != _epoch || job.orphaned;
    if (bytes != null && !discard) {
      stats.downloads++;
      stats.bytesDownloaded += bytes.length;
      if (job.isPrefetch) stats.bytesPrefetched += bytes.length;
      if (job.budgeted) {
        for (final MangaReaderSession s in job.sessions) {
          s.prefetchBytesSpent += bytes.length;
        }
      }
      _pageFailedAt.remove(job.key);
      _memPut(job.key, bytes);
      unawaited(_diskPut(job.key, bytes));
      if (!_ready.isClosed) _ready.add(MangaPageReady(job.key, bytes));
    } else {
      if (bytes != null) stats.cancelledJobs++;
      bytes = null; // left / gate closed before it landed: no seat
      if (!discard) _recordPageFailure(job.key);
    }

    // Complete waiters BEFORE bandwidth pacing. The old order held
    // every waiter (including a visible page that had joined this
    // prefetch) for the whole pacing delay — seconds for a large
    // page — even though the bytes were already cached.
    _finish(job, bytes);

    // Bandwidth pacing: prefetch holds its SLOT (not its waiters)
    // for bytes/rate so the aggregate prefetch rate stays capped
    // even though individual downloads burst. Visible never waits.
    // Abandon (leave/gate/dispose) releases the slot immediately,
    // so this delay cannot starve the next reader either.
    if (job.countedPrefetch &&
        _bytesPerSecond > 0 &&
        bytes != null &&
        !job.slotReleased) {
      final int slots = _maxPrefetchConcurrent < 1
          ? 1
          : _maxPrefetchConcurrent;
      final int wantMs =
          (bytes.length * 1000 * slots) ~/ _bytesPerSecond;
      final int remainMs = wantMs - sw.elapsedMilliseconds;
      if (remainMs > 0 && !job.abandoned) {
        await Future<void>.delayed(Duration(milliseconds: remainMs));
      }
    }

    _releaseSlot(job);
    _pump();
  }

  void _recordPageFailure(String key) {
    _pageFailedAt.remove(key);
    _pageFailedAt[key] = DateTime.now().millisecondsSinceEpoch;
    while (_pageFailedAt.length > 512) {
      _pageFailedAt.remove(_pageFailedAt.keys.first);
    }
  }

  /// Headers as sent: drop empty names, CR/LF (header injection /
  /// HttpClient throw) and colon-bearing names. Referer/UA pass
  /// through untouched — CDNs that demand them keep working.
  static Map<String, String> _cleanHeaders(Map<String, String> headers) {
    if (headers.isEmpty) return headers;
    final Map<String, String> out = <String, String>{};
    headers.forEach((String k, String v) {
      final String name = k.trim();
      if (name.isEmpty ||
          name.contains(':') ||
          name.contains('\r') ||
          name.contains('\n') ||
          v.contains('\r') ||
          v.contains('\n')) {
        return;
      }
      out[name] = v.trim();
    });
    return out;
  }

  void _releaseSlot(_Job job) {
    if (!job.started || job.slotReleased) return;
    job.slotReleased = true;
    _active--;
    if (job.countedPrefetch) _activePrefetch--;
  }

  void _finish(_Job job, Uint8List? bytes) {
    if (identical(_jobs[job.key], job)) _jobs.remove(job.key);
    if (!job.completer.isCompleted) job.completer.complete(bytes);
  }

  /// Cancel a job for real: queued jobs drop, in-flight jobs get
  /// their token cancelled AND their slot released at once. A
  /// transport that ignores the token used to hold a slot for the
  /// full 20 s timeout, starving the next reader's visible page;
  /// its late bytes are discarded by the abandoned check in _run.
  void _abandon(_Job job) {
    job.abandoned = true;
    job.token.cancel();
    _queue.remove(job);
    _finish(job, null);
    _releaseSlot(job);
  }

  /// Header AND trailer must agree. Header-only sniffing seated
  /// truncated downloads (and any ftyp file, including MP4 video)
  /// in cache, where they were then served forever as "pages".
  static bool _looksLikeImage(Uint8List b) {
    if (b.length < 32) return false;
    bool tailHas(List<int> sig, int window) {
      final int from = b.length - window < 0 ? 0 : b.length - window;
      for (int i = from; i + sig.length <= b.length; i++) {
        bool ok = true;
        for (int j = 0; j < sig.length; j++) {
          if (b[i + j] != sig[j]) {
            ok = false;
            break;
          }
        }
        if (ok) return true;
      }
      return false;
    }

    // JPEG: SOI + EOI near the end (trailing junk tolerated).
    if (b[0] == 0xFF && b[1] == 0xD8) {
      return tailHas(const <int>[0xFF, 0xD9], 1024);
    }
    // PNG: signature + IEND chunk at the end.
    if (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) {
      return tailHas(
          const <int>[0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82], 64);
    }
    // GIF: header + 0x3B trailer near the end.
    if (b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x38) {
      return tailHas(const <int>[0x3B], 16);
    }
    // WebP: RIFF size must not claim more than arrived.
    if (b[0] == 0x52 &&
        b[1] == 0x49 &&
        b[2] == 0x46 &&
        b[3] == 0x46 &&
        b[8] == 0x57 &&
        b[9] == 0x45 &&
        b[10] == 0x42 &&
        b[11] == 0x50) {
      final int riffSize =
          b[4] | (b[5] << 8) | (b[6] << 16) | (b[7] << 24);
      return riffSize + 8 <= b.length;
    }
    // AVIF/HEIC: ftyp with an image brand only — 'ftypisom' is
    // MP4 video and must not seat as a page.
    if (b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70) {
      final String brand = String.fromCharCodes(b.sublist(8, 12));
      return const <String>{
        'avif',
        'avis',
        'heic',
        'heix',
        'hevc',
        'mif1',
        'mif2',
      }.contains(brand);
    }
    // BMP: declared file size must fit what arrived.
    if (b[0] == 0x42 && b[1] == 0x4D) {
      final int declared =
          b[2] | (b[3] << 8) | (b[4] << 16) | (b[5] << 24);
      return declared > 0 && declared <= b.length;
    }
    return false;
  }

  // ---- chapter page-list cache --------------------------------------

  bool _chapterFresh(_ChapterPages value) {
    final int now = DateTime.now().millisecondsSinceEpoch;
    if (value.atMs < 0 ||
        value.atMs > now + const Duration(days: 1).inMilliseconds) {
      return false;
    }
    return now - value.atMs <=
        _nonNeg(config.chapterListTtl).inMilliseconds;
  }

  _ChapterPages? _chapterMemGet(String key) {
    final _ChapterPages? hit = _chapterMem.remove(key);
    if (hit == null) return null;
    // Memory entries had NO expiry: a chapter opened once served
    // its (possibly signed, long-dead) page URLs for the whole
    // app session, and resolve never went back to the network.
    if (!_chapterFresh(hit)) return null;
    _chapterMem[key] = hit;
    return hit;
  }

  /// Validate a page list from any source (network or disk):
  /// http(s) URLs with a host only, headers cleaned, consecutive
  /// duplicates dropped, length capped. A buggy/hostile adapter
  /// returning 100k pages or file:// URLs must not seat.
  List<MangaPageImage> _sanitizePages(List<MangaPageImage> pages) {
    final int cap = config.maxPagesPerChapter.clamp(1, 5000);
    String? lastKey;
    final List<MangaPageImage> out = <MangaPageImage>[];
    for (final MangaPageImage p in pages) {
      if (out.length >= cap) break;
      final String url = p.url.trim();
      final Uri? uri = Uri.tryParse(url);
      if (uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty) {
        continue;
      }
      final MangaPageImage clean =
          MangaPageImage(url, headers: _cleanHeaders(p.headers));
      // Consecutive duplicates are parser double-emits; a legit
      // repeated page later in the chapter is kept.
      final String k = mangaPageCacheKey(clean);
      if (k == lastKey) continue;
      lastKey = k;
      out.add(clean);
    }
    return out;
  }

  void _chapterMemPut(String key, _ChapterPages value) {
    _chapterMem.remove(key);
    _chapterMem[key] = value;
    while (_chapterMem.length > _chapterMemCap) {
      _chapterMem.remove(_chapterMem.keys.first);
    }
  }

  Future<_ChapterPages?> _chapterDiskGet(String key) async {
    final MangaDiskStore? d = disk;
    if (d == null) return null;
    try {
      final String? raw = await d.readMeta(key);
      if (raw == null || raw.isEmpty || raw.length > (2 << 20)) {
        return null;
      }
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final int at = (decoded['at'] as num?)?.toInt() ?? 0;
      final _ChapterPages probe = _ChapterPages(
          const <MangaPageImage>[], '', at);
      if (!_chapterFresh(probe)) {
        unawaited(d.deleteMeta(key).catchError((Object _) {}));
        return null;
      }
      final List<MangaPageImage> pages = <MangaPageImage>[];
      final Object? rawPages = decoded['pages'];
      if (rawPages is List) {
        for (final Object? p in rawPages) {
          if (p is Map && p['u'] is String) {
            final Map<String, String> headers = <String, String>{};
            final Object? h = p['h'];
            if (h is Map) {
              h.forEach((Object? k, Object? v) {
                if (k is String && v is String) headers[k] = v;
              });
            }
            pages.add(MangaPageImage(p['u'] as String, headers: headers));
          }
        }
      }
      final List<MangaPageImage> clean = _sanitizePages(pages);
      if (clean.isEmpty) return null;
      return _ChapterPages(clean, (decoded['src'] as String?) ?? '', at,
          adult: decoded['a'] == 1, fromCache: true);
    } catch (_) {
      return null;
    }
  }

  /// Headers that must never be persisted to disk meta in
  /// plaintext (cookies / auth tokens an adapter may attach).
  /// Referer/UA persist — pages need them after restart. A page
  /// that truly needs a cookie re-resolves instead of leaking it.
  static const Set<String> _sensitiveHeaders = <String>{
    'cookie',
    'authorization',
    'proxy-authorization',
    'x-api-key',
    'api-key',
    'x-auth-token',
  };

  void _chapterDiskPut(String key, _ChapterPages value) {
    final MangaDiskStore? d = disk;
    if (d == null) return;
    Map<String, String> persistable(Map<String, String> headers) =>
        <String, String>{
          for (final MapEntry<String, String> e in headers.entries)
            if (!_sensitiveHeaders.contains(e.key.trim().toLowerCase()))
              e.key: e.value,
        };
    final String raw = jsonEncode(<String, Object?>{
      'at': value.atMs,
      'src': value.actualSourceId,
      if (value.adult) 'a': 1,
      'pages': <Map<String, Object?>>[
        for (final MangaPageImage p in value.pages)
          <String, Object?>{
            'u': p.url,
            if (persistable(p.headers).isNotEmpty)
              'h': persistable(p.headers),
          },
      ],
    });
    if (raw.length > (2 << 20)) return;
    unawaited(d.writeMeta(key, raw).catchError((Object _) {}));
  }

  /// Seat a page list, refusing to overwrite a NEWER cached list
  /// with an older one. A resolve that timed out keeps running in
  /// the background; without this its late result overwrote the
  /// fresher list a retry had already seated (stale-chapter race).
  /// Returns the effective (possibly pre-existing) value.
  _ChapterPages _seatChapter(MangaChapter requested, _ChapterPages value) {
    final String key = _chapterKey(requested);
    final _ChapterPages? existing = _chapterMemGet(key);
    if (existing != null && existing.atMs > value.atMs) {
      return existing.asCached();
    }
    _chapterMemPut(key, value);
    _chapterDiskPut(key, value);
    _resolveFailedAt.remove(key);
    return value;
  }

  /// Drop a chapter's cached page list (dead signed URLs, UI page
  /// failures). Next open re-resolves from the network / fallback.
  void invalidateChapter(MangaChapter chapter) {
    final String key = _chapterKey(chapter);
    _chapterMem.remove(key);
    _resolveFailedAt.remove(key);
    final MangaDiskStore? d = disk;
    if (d != null) {
      unawaited(d.deleteMeta(key).catchError((Object _) {}));
    }
  }

  void _emitProgress(
    MangaReaderSession session,
    MangaTitle title,
    MangaChapter chapter,
    int pageIndex, {
    double scrollOffset = 0,
  }) {
    final void Function(MangaProgress)? sink = onProgress;
    if (sink == null || session.left) return;
    final String k =
        '${_enc(chapter.sourceId)}${_enc(title.url)}${_enc(chapter.url)}'
        '$pageIndex|${scrollOffset.round()}';
    if (_lastProgressKey[session] == k) return;
    _lastProgressKey[session] = k;
    try {
      sink(MangaProgress(
        sourceId: chapter.sourceId,
        titleUrl: title.url,
        chapterUrl: chapter.url,
        pageIndex: pageIndex,
        scrollOffset: scrollOffset,
        updatedAtMs: DateTime.now().millisecondsSinceEpoch,
      ));
    } catch (_) {}
  }

  /// Vertical-reader scroll progress without triggering prefetch
  /// work per scroll event. Page changes emit; pure offset moves
  /// emit too (mode switch keeps place) — UI persistence should
  /// still debounce, this only stops duplicate page writes.
  void reportProgress(
    MangaReaderSession session, {
    required MangaTitle title,
    required MangaChapter chapter,
    required int pageIndex,
    required int pageCount,
    double scrollOffset = 0,
  }) {
    if (session.left || pageCount <= 0) return;
    final int i = pageIndex.clamp(0, pageCount - 1);
    _emitProgress(session, title, chapter, i,
        scrollOffset: scrollOffset);
  }

  // ---- warm / prefetch triggers (UI wiring points) ------------------

  /// Browse/search rail: warm covers about to be seen. Headers are
  /// the caller's (Referer/UA per source); a bare cover URL that
  /// 403s is simply not cached — it cannot poison the visible load
  /// because keys include headers and failures are never seated.
  void warmCovers(
    Iterable<MangaTitle> titles, {
    Map<String, String> Function(MangaTitle title)? headersFor,
    MangaReaderSession? session,
  }) {
    if (_disposed) return;
    final int limit = config.coverWarmLimit.clamp(0, 100);
    int n = 0;
    for (final MangaTitle t in titles) {
      if (n >= limit) break;
      if (t.coverUrl.isEmpty) continue;
      if (t.adult && !adultAllowed()) continue;
      n++;
      // Pass a session where the UI has one (browse/detail visit)
      // so leaving cancels queued cover work; anonymous warm jobs
      // cannot be cancelled by anyone and run to completion.
      unawaited(fetchPage(
        MangaPageImage(t.coverUrl,
            headers: headersFor?.call(t) ?? const <String, String>{}),
        priority: MangaFetchPriority.coverWarm,
        session: session,
        adult: t.adult,
      ));
    }
  }

  /// Detail screen: Continue chapter / first visible chapter rows.
  /// Resolves the page list and warms the first pages so the tap
  /// opens instant. Fire-and-forget, silent on failure.
  void warmChapter(
    MangaAdapter adapter,
    MangaTitle title,
    MangaChapter chapter, {
    List<MangaAdapter> fallbackAdapters = const <MangaAdapter>[],
    MangaReaderSession? session,
  }) {
    if (_disposed) return;
    if (title.adult && !adultAllowed()) return;
    if (adapter.def.needsAdultGate && !adultAllowed()) return;
    // Detail rebuilds re-call this; one in-flight warm per chapter.
    final String warmKey = _chapterKey(chapter);
    if (!_warmInFlight.add(warmKey)) return;
    unawaited(() async {
      try {
        final _ChapterPages? pages = await _resolvePages(
          adapter,
          title,
          chapter,
          fallbackAdapters: fallbackAdapters,
          session: session,
          background: true,
        );
        if (pages == null) return;
        if (session != null && session.left) return;
        for (final MangaPageImage p
            in pages.pages.take(config.warmFirstPages.clamp(0, 20))) {
          unawaited(fetchPage(p,
              priority: MangaFetchPriority.nextPages,
              session: session,
              adult: title.adult || pages.adult));
        }
      } catch (_) {
      } finally {
        _warmInFlight.remove(warmKey);
      }
    }());
  }

  /// Reader page turn (and first open): keep [config.nextPages]
  /// ahead + [config.prevPages] behind ready, pin that window in
  /// cache, and prefetch the next chapter in the background.
  void onPageChanged(
    MangaReaderSession session, {
    required MangaAdapter adapter,
    required MangaTitle title,
    required List<MangaChapter> chapters,
    required MangaChapter chapter,
    required List<MangaPageImage> pages,
    required int pageIndex,
    List<MangaAdapter> fallbackAdapters = const <MangaAdapter>[],
    bool adultPages = false,
  }) {
    if (_disposed || session.left || pages.isEmpty) return;
    // Pages may be adult via their SOURCE even when the title
    // flag is not (silent fallback); gate-check the union.
    final bool adult = title.adult || adultPages;
    if (adult && !adultAllowed()) return;
    final int current = pageIndex.clamp(0, pages.length - 1);
    final int from =
        (current - config.prevPages.clamp(0, 5)).clamp(0, pages.length - 1);
    final int to =
        (current + config.nextPages.clamp(0, 20)).clamp(0, pages.length - 1);
    final Set<String> window = <String>{
      for (int i = from; i <= to; i++) mangaPageCacheKey(pages[i]),
    };
    _pinsBySession[session] = window;
    // Demote this session's queued jobs that fell out of the
    // window: a fast swipe left old "visible" pages queued ahead
    // of the page now on screen, hogging download slots.
    for (final _Job job in _queue) {
      if (job.priority == MangaFetchPriority.visible &&
          !window.contains(job.key) &&
          job.sessions.contains(session) &&
          !job.hasAnonymousWaiter &&
          job.sessions.every(
              (MangaReaderSession s) => s == session || s.left)) {
        job.priority = MangaFetchPriority.nextChapter;
      }
    }
    for (int i = from; i <= to; i++) {
      unawaited(fetchPage(
        pages[i],
        priority: i == current
            ? MangaFetchPriority.visible
            : MangaFetchPriority.nextPages,
        session: session,
        adult: adult,
      ));
    }
    _emitProgress(session, title, chapter, current);
    // Next chapter: start at open (not only near the end) so even a
    // fast reader / short chapter turns instantly; budget + pacing
    // keep it polite. Re-triggered per page turn but deduped
    // in-flight and once-done per session in _prefetchNextChapter
    // (cache/job dedupe alone still re-walked every page on every
    // turn, re-reading disk and re-trying failed pages).
    // Lag fix: next-chapter prefetch starts only near the end
    // of this chapter (last 12 pages). From page 1 it competed
    // with the visible/next-5 window for bandwidth and decode
    // CPU while reading; near the end it still lands in time.
    final MangaChapter? next = current >= pages.length - 12
        ? mangaNextChapter(chapters, chapter)
        : null;
    if (next != null) {
      unawaited(_prefetchNextChapter(
        session,
        adapter: adapter,
        title: title,
        next: next,
        fallbackAdapters: fallbackAdapters,
      ));
    }
  }

  Future<void> _prefetchNextChapter(
    MangaReaderSession session, {
    required MangaAdapter adapter,
    required MangaTitle title,
    required MangaChapter next,
    required List<MangaAdapter> fallbackAdapters,
  }) async {
    if (_disposed || session.left) return;
    if (title.adult && !adultAllowed()) return;
    final String nextKey = _chapterKey(next);
    final (MangaReaderSession, String) flightKey = (session, nextKey);
    if (!_nextInFlight.add(flightKey)) return;
    // Done once per session per metered-state: a metered partial
    // prefetch may complete later on unmetered, but a finished
    // (or budget-stopped) walk is never re-walked on page turns.
    final String doneKey = '$nextKey|${_metered ? 'm' : 'u'}';
    final Set<String> done =
        _nextDone.putIfAbsent(session, () => <String>{});
    if (done.contains(doneKey) ||
        (!_metered && done.contains('$nextKey|u'))) {
      _nextInFlight.remove(flightKey);
      return;
    }
    try {
      if (session.prefetchBytesSpent >= _sessionBudget) {
        done.add(doneKey);
        return;
      }
      final _ChapterPages? resolved = await _resolvePages(
        adapter,
        title,
        next,
        fallbackAdapters: fallbackAdapters,
        session: session,
        background: true,
      );
      if (resolved == null || session.left) return;
      // Metered limit: 0 = whole chapter (documented), negative
      // is invalid config and must mean no pages, not whole.
      final int limit = !_metered || config.nextChapterPagesMetered == 0
          ? resolved.pages.length
          : config.nextChapterPagesMetered.clamp(0, resolved.pages.length);
      // Chunked await (not fire-all): the byte budget is checked
      // against bytes actually spent, so a 60-page chapter cannot
      // queue its whole weight before the budget ever trips.
      final List<MangaPageImage> want = resolved.pages.take(limit).toList();
      for (int i = 0; i < want.length; i += 2) {
        if (session.left || _disposed) return;
        if (title.adult && !adultAllowed()) return;
        if (session.prefetchBytesSpent >= _sessionBudget) {
          done.add(doneKey);
          return;
        }
        await Future.wait(<Future<Uint8List?>>[
          for (final MangaPageImage p in want.skip(i).take(2))
            fetchPage(p,
                priority: MangaFetchPriority.nextChapter,
                session: session,
                adult: title.adult || resolved.adult),
        ]);
      }
      done.add(doneKey);
    } catch (_) {
    } finally {
      _nextInFlight.remove(flightKey);
    }
  }

  // ---- open ----------------------------------------------------------

  /// Synchronous first frame (call once, in initState — not in
  /// build): instant if the page list is in
  /// memory, otherwise cover skeleton. Never waits, never spins.
  /// Call [openChapter] right after and swap state when it lands.
  MangaReaderOpenState peekChapter(
    MangaTitle title,
    MangaChapter chapter, {
    int startPage = 0,
  }) {
    // Peek had no gate check: a warmed adult chapter peeked
    // instant-open after the gate closed. Fail closed here too.
    if (title.adult && !adultAllowed()) {
      return MangaReaderOpenState(
        phase: MangaReaderPhase.failed,
        title: title,
        chapter: chapter,
        statusText: '18+ is OFF',
      );
    }
    final _ChapterPages? hit = _chapterMemGet(_chapterKey(chapter));
    if (hit != null && hit.pages.isNotEmpty) {
      if (hit.adult && !adultAllowed()) {
        return MangaReaderOpenState(
          phase: MangaReaderPhase.failed,
          title: title,
          chapter: chapter,
          statusText: '18+ is OFF',
        );
      }
      stats.instantOpens++;
      final int i = startPage.clamp(0, hit.pages.length - 1);
      return MangaReaderOpenState(
        phase: MangaReaderPhase.instant,
        title: title,
        chapter: chapter,
        pages: hit.pages,
        firstPageBytes:
            pageBytesIfCached(hit.pages[i], adult: title.adult || hit.adult),
        actualSourceId: hit.actualSourceId,
        fromCache: true,
      );
    }
    stats.skeletonOpens++;
    return MangaReaderOpenState(
      phase: MangaReaderPhase.skeletonCover,
      title: title,
      chapter: chapter,
    );
  }

  /// Full open: memory -> disk page-list -> primary source, with
  /// silent parallel fallback when primary is slow/empty/failing.
  /// Kicks the next-5 window + next-chapter prefetch before
  /// returning, so reading never waits on a page turn.
  Future<MangaReaderOpenState> openChapter(
    MangaReaderSession session, {
    required MangaAdapter adapter,
    required MangaTitle title,
    required List<MangaChapter> chapters,
    required MangaChapter chapter,
    int startPage = 0,
    List<MangaAdapter> fallbackAdapters = const <MangaAdapter>[],
  }) async {
    if (title.adult && !adultAllowed()) {
      return MangaReaderOpenState(
        phase: MangaReaderPhase.failed,
        title: title,
        chapter: chapter,
        statusText: '18+ is OFF',
      );
    }
    if (_disposed || session.left) {
      return MangaReaderOpenState(
        phase: MangaReaderPhase.failed,
        title: title,
        chapter: chapter,
        statusText: 'Pages could not be loaded. Check your internet '
            'and try again.',
      );
    }
    _ChapterPages? resolved = await _resolvePages(
      adapter,
      title,
      chapter,
      fallbackAdapters: fallbackAdapters,
      session: session,
    );
    if (resolved == null || resolved.pages.isEmpty || session.left) {
      return MangaReaderOpenState(
        phase: MangaReaderPhase.failed,
        title: title,
        chapter: chapter,
        statusText: 'Pages could not be loaded. Check your internet '
            'and try again.',
      );
    }
    int i = startPage.clamp(0, resolved.pages.length - 1);
    // First page visible-priority; do not block the state swap on
    // it if it is not already cached — UI paints skeleton cover
    // for that one page slot until pageReady fires. If it IS
    // cached, frame one is the page.
    final bool adultPages = title.adult || resolved.adult;
    Uint8List? first =
        pageBytesIfCached(resolved.pages[i], adult: adultPages);
    bool firstFailedFast = false;
    if (first == null) {
      // Restart case: page list + bytes are on disk but not in
      // memory. A short wait lets the disk hit land so frame one
      // is still the page; a slow network fetch keeps running in
      // the background and pageReady swaps it in — skeleton cover
      // either way, never a spinner. A fast FAILURE (403/dead CDN,
      // the common signed-URL death) is distinguished from a slow
      // success so silent fallback can run below.
      bool completed = false;
      first = await fetchPage(resolved.pages[i],
              priority: MangaFetchPriority.visible,
              session: session,
              adult: adultPages)
          .then((Uint8List? v) {
        completed = true;
        return v;
      }).timeout(const Duration(milliseconds: 350),
              onTimeout: () => null);
      firstFailedFast = completed && first == null && !session.left;
    }
    if (firstFailedFast && fallbackAdapters.isNotEmpty) {
      // Page LIST resolved but its image CDN is dead: previously
      // the reader sat on a skeleton slot forever with no source
      // fallback at page level. Invalidate the list and silently
      // try the same chapter on another source, once.
      invalidateChapter(chapter);
      final _ChapterPages? fb = await _fallbackPages(
        title,
        chapter,
        fallbackAdapters,
        excludeSourceId: resolved.actualSourceId,
        session: session,
      ).timeout(const Duration(seconds: 12),
          onTimeout: () => null);
      if (fb != null && fb.pages.isNotEmpty && !session.left) {
        resolved = _seatChapter(chapter, fb);
        stats.fallbackWins++;
        i = startPage.clamp(0, resolved.pages.length - 1);
        first = pageBytesIfCached(resolved.pages[i],
            adult: title.adult || resolved.adult);
        first ??= await fetchPage(resolved.pages[i],
                priority: MangaFetchPriority.visible,
                session: session,
                adult: title.adult || resolved.adult)
            .timeout(const Duration(milliseconds: 350),
                onTimeout: () => null);
      }
    }
    if (session.left) {
      return MangaReaderOpenState(
        phase: MangaReaderPhase.failed,
        title: title,
        chapter: chapter,
        statusText: 'Pages could not be loaded. Check your internet '
            'and try again.',
      );
    }
    onPageChanged(
      session,
      adapter: adapter,
      title: title,
      chapters: chapters,
      chapter: chapter,
      pages: resolved.pages,
      pageIndex: i,
      fallbackAdapters: fallbackAdapters,
      adultPages: resolved.adult,
    );
    return MangaReaderOpenState(
      phase: first != null ? MangaReaderPhase.instant : MangaReaderPhase.ready,
      title: title,
      chapter: chapter,
      pages: resolved.pages,
      firstPageBytes: first,
      actualSourceId: resolved.actualSourceId,
      // Honest label: a page fetched from network inside the
      // 350 ms window is not "from cache".
      fromCache: resolved.fromCache && first != null,
    );
  }

  // ---- resolution + silent fallback ----------------------------------

  Future<_ChapterPages?> _resolvePages(
    MangaAdapter adapter,
    MangaTitle title,
    MangaChapter chapter, {
    required List<MangaAdapter> fallbackAdapters,
    MangaReaderSession? session,
    bool background = false,
  }) {
    if (_disposed) return Future<_ChapterPages?>.value(null);
    // Background resolves (warm / next-chapter) respect a recent
    // failure instead of re-searching every fallback source on
    // every page turn. A user tap (background=false) always tries.
    if (background) {
      final String ck = _chapterKey(chapter);
      final int? failedAt = _resolveFailedAt[ck];
      if (failedAt != null &&
          _chapterMemGet(ck) == null &&
          DateTime.now().millisecondsSinceEpoch - failedAt <
              _nonNeg(config.resolveFailureBackoff).inMilliseconds) {
        return Future<_ChapterPages?>.value(null);
      }
    }
    // Deduped, but the dedupe key must capture everything that
    // changes the outcome. Keying on the chapter alone let a
    // warm resolve with NO fallback adapters (or a session that
    // had already left, or a since-closed adult gate) poison the
    // real open that joined it: primary failure then meant no
    // silent fallback at all, in the exact warm-before-tap flow.
    final String dedupeKey = '${_enc(_chapterKey(chapter))}'
        '${_enc(adapter.id)}${_enc(title.url)}${_enc(title.title)}'
        '${adultAllowed() ? '1' : '0'}'
        '${fallbackAdapters.map((MangaAdapter a) => _enc(a.id)).join()}';
    final _Resolving? existing = _resolving[dedupeKey];
    if (existing != null &&
        !(existing.owner != null &&
            existing.owner!.left &&
            session != null &&
            !session.left)) {
      return existing.future;
    }
    // Never throw into the reader: any unexpected resolve error
    // is a failed open with honest retry text, not a crash.
    final Future<_ChapterPages?> future = _resolvePagesInner(
      adapter,
      title,
      chapter,
      fallbackAdapters: fallbackAdapters,
      session: session,
    ).catchError((Object _) => null);
    final _Resolving entry = _Resolving(future, session);
    _resolving[dedupeKey] = entry;
    unawaited(future.then((_ChapterPages? v) {
      if (v == null) {
        final String ck = _chapterKey(chapter);
        _resolveFailedAt.remove(ck);
        _resolveFailedAt[ck] = DateTime.now().millisecondsSinceEpoch;
        while (_resolveFailedAt.length > 256) {
          _resolveFailedAt.remove(_resolveFailedAt.keys.first);
        }
      }
    }).whenComplete(() {
      if (identical(_resolving[dedupeKey], entry)) {
        _resolving.remove(dedupeKey);
      }
    }));
    return future;
  }

  Future<_ChapterPages?> _resolvePagesInner(
    MangaAdapter adapter,
    MangaTitle title,
    MangaChapter chapter, {
    required List<MangaAdapter> fallbackAdapters,
    MangaReaderSession? session,
  }) async {
    final String key = _chapterKey(chapter);
    // Gate checks BEFORE cache returns: cached adult page lists
    // were served while the gate was closed because the checks
    // sat after the memory/disk hits.
    if (title.adult && !adultAllowed()) return null;
    if (adapter.def.needsAdultGate && !adultAllowed()) return null;
    final _ChapterPages? mem = _chapterMemGet(key);
    if (mem != null && mem.pages.isNotEmpty) {
      if (mem.adult && !adultAllowed()) return null;
      return mem.asCached();
    }
    final _ChapterPages? diskHit = await _chapterDiskGet(key);
    if (diskHit != null && diskHit.pages.isNotEmpty) {
      if (diskHit.adult && !adultAllowed()) return null;
      _chapterMemPut(key, diskHit);
      return diskHit;
    }
    if (_disposed || (session != null && session.left)) return null;
    if (title.adult && !adultAllowed()) return null;
    if (adapter.def.needsAdultGate && !adultAllowed()) return null;

    final Completer<_ChapterPages?> done = Completer<_ChapterPages?>();
    _ChapterPages? singlePage; // 1-page placeholder candidate
    bool singleFromFallback = false;
    bool fallbackStarted = false;
    bool primaryDone = false;
    bool fallbackDone = false;
    bool blocked(_ChapterPages? v) =>
        v != null && (title.adult || v.adult) && !adultAllowed();
    void maybeFail() {
      if (done.isCompleted) return;
      if (primaryDone &&
          fallbackDone &&
          (singlePage == null || blocked(singlePage))) {
        done.complete(null);
      }
    }

    Timer? fallbackTimer;
    Timer? graceTimer;

    /// Returns false when the gate blocks this candidate, so the
    /// caller can still let the other path win instead of the old
    /// behaviour of completing the whole resolve with null.
    bool seat(_ChapterPages value, {required bool fromFallback}) {
      if (done.isCompleted) return true;
      if (blocked(value)) return false;
      if (fromFallback) stats.fallbackWins++;
      final _ChapterPages effective = _seatChapter(chapter, value);
      done.complete(effective);
      return true;
    }

    late void Function() startFallback;

    void consider(_ChapterPages? value, {required bool fromFallback}) {
      if (done.isCompleted || value == null || value.pages.isEmpty) return;
      if (value.pages.length > 1) {
        if (!seat(value, fromFallback: fromFallback)) {
          startFallback();
          maybeFail();
        }
        return;
      }
      // Single page: hold it, give fallback a short grace to beat
      // it with a real chapter, then use it rather than failing.
      if (singlePage == null) {
        singlePage = value;
        singleFromFallback = fromFallback;
      }
      graceTimer ??= Timer(_nonNeg(config.singlePageGrace), () {
        final _ChapterPages? s = singlePage;
        if (s != null && !seat(s, fromFallback: singleFromFallback)) {
          maybeFail();
        }
      });
      startFallback();
    }

    startFallback = () {
      if (fallbackStarted || done.isCompleted) return;
      fallbackStarted = true;
      if (fallbackAdapters.isEmpty) {
        fallbackDone = true;
        final _ChapterPages? s = singlePage;
        if (s == null || !seat(s, fromFallback: singleFromFallback)) {
          maybeFail();
        }
        return;
      }
      unawaited(() async {
        final _ChapterPages? fb = await _fallbackPages(
          title,
          chapter,
          fallbackAdapters,
          excludeSourceId: adapter.id,
          session: session,
        );
        if (done.isCompleted) return;
        if (fb != null && fb.pages.length > 1) {
          seat(fb, fromFallback: true);
        } else if (fb != null && fb.pages.isNotEmpty) {
          if (singlePage == null) {
            singlePage = fb;
            singleFromFallback = true;
          }
          final _ChapterPages? s = singlePage;
          if (s != null) seat(s, fromFallback: singleFromFallback);
        }
        fallbackDone = true;
        maybeFail();
      }());
    };

    // Slow primary = silent fallback in parallel (first real
    // page list wins, loser is ignored and never seated).
    fallbackTimer = Timer(_nonNeg(config.fallbackAfter), startFallback);

    unawaited(() async {
      try {
        // Timeout throws (not empty): empty conflated a hanging
        // host with a genuinely empty chapter and health was
        // never marked, so the dead source stayed first forever.
        final List<MangaPageImage> rawPages =
            await adapter.pages(chapter).timeout(
                  const Duration(seconds: 20),
                  onTimeout: () => throw TimeoutException(
                      'primary pages', const Duration(seconds: 20)),
                );
        final List<MangaPageImage> pages = _sanitizePages(rawPages);
        primaryDone = true;
        if (pages.isEmpty) {
          startFallback();
          maybeFail();
        } else {
          health?.markOk(adapter.id);
          consider(
            _ChapterPages(pages, adapter.id,
                DateTime.now().millisecondsSinceEpoch,
                adult: title.adult || adapter.def.needsAdultGate),
            fromFallback: false,
          );
        }
      } catch (e) {
        primaryDone = true;
        health?.markFail(adapter.id,
            provenDead: e is MangaSourceException &&
                (e.status == 404 || e.status == 410));
        startFallback();
        maybeFail();
      }
    }());

    // Bound the whole resolve: skeleton cover must never sit
    // forever. A late fallback win still seats into cache via
    // seat(), so the retry tap opens instant.
    final _ChapterPages? result = await done.future.timeout(
      const Duration(seconds: 30),
      onTimeout: () => blocked(singlePage) ? null : singlePage,
    );
    fallbackTimer.cancel();
    graceTimer?.cancel();
    if (result != null && !done.isCompleted && !blocked(result)) {
      return _seatChapter(chapter, result);
    }
    return result;
  }

  /// Same series + same chapter number on another source. Silent:
  /// no status callback exists to call. Bounded (4 candidates,
  /// per-step timeouts), adult-filtered before any request, one
  /// candidate per source, best title match first. Mirrors the
  /// carried manga.dart rules (exact token containment, split
  /// chapter 1.1 -> whole chapter 1).
  Future<_ChapterPages?> _fallbackPages(
    MangaTitle title,
    MangaChapter chapter,
    List<MangaAdapter> adapters, {
    required String excludeSourceId,
    MangaReaderSession? session,
  }) async {
    if (_disposed) return null;
    if (title.adult && !adultAllowed()) return null;
    final double? wantNum =
        mangaPrefetchChapterNumber(chapter.name, chapter.number);
    final List<MangaAdapter> pool = adapters
        .where((MangaAdapter a) =>
            a.id != excludeSourceId &&
            (!a.def.needsAdultGate || adultAllowed()))
        .take(config.fallbackPoolLimit.clamp(0, 32))
        .toList();
    if (pool.isEmpty) return null;

    // Parallel search, bounded lanes; one dead source never holds
    // the reader hostage.
    final List<(MangaAdapter, MangaTitle, double)> candidates =
        <(MangaAdapter, MangaTitle, double)>[];
    int next = 0;
    Future<void> worker() async {
      while (next < pool.length) {
        if (session != null && session.left) return;
        final MangaAdapter a = pool[next++];
        try {
          final List<MangaTitle> found = await a.search(title.title, 1).timeout(
              const Duration(seconds: 8),
              onTimeout: () => throw TimeoutException(
                  'fallback search', const Duration(seconds: 8)));
          for (final MangaTitle t in found.take(20)) {
            if (t.adult && !adultAllowed()) continue;
            final double? score = _seriesScore(title.title, t.title);
            if (score != null) candidates.add((a, t, score));
          }
        } catch (_) {
          health?.markFail(a.id);
        }
      }
    }

    final int workers = pool.length < 4 ? pool.length : 4;
    await Future.wait(List<Future<void>>.generate(workers, (_) => worker()));
    if (session != null && session.left) return null;
    candidates.sort(((MangaAdapter, MangaTitle, double) a,
            (MangaAdapter, MangaTitle, double) b) =>
        b.$3.compareTo(a.$3));
    final Set<String> seenSources = <String>{};
    final List<(MangaAdapter, MangaTitle, double)> queue =
        <(MangaAdapter, MangaTitle, double)>[
      for (final (MangaAdapter, MangaTitle, double) c in candidates)
        if (seenSources.add(c.$1.id)) c,
    ].take(4).toList();

    _ChapterPages? onePage;
    for (final (MangaAdapter a, MangaTitle t, double _) in queue) {
      if (session != null && session.left) return onePage;
      if (title.adult && !adultAllowed()) return null;
      try {
        final MangaDetails detail = await a.details(t).timeout(
              const Duration(seconds: 10),
              onTimeout: () => throw TimeoutException(
                  'fallback details', const Duration(seconds: 10)),
            );
        MangaChapter? pick;
        for (final MangaChapter c in detail.chapters) {
          final double? n =
              mangaPrefetchChapterNumber(c.name, c.number);
          if (wantNum != null && n == wantNum) {
            pick = c;
            break;
          }
        }
        if (pick == null && wantNum != null) {
          // Split chapter (1.1) may only exist as the whole
          // chapter (1) elsewhere; carried rule, kept.
          final double whole = wantNum.floorToDouble();
          if (whole != wantNum) {
            for (final MangaChapter c in detail.chapters) {
              final double? n =
                  mangaPrefetchChapterNumber(c.name, c.number);
              if (n == whole) {
                pick = c;
                break;
              }
            }
          }
        }
        if (pick == null && wantNum == null) {
          // Unknown number: exact chapter-name match only. The old
          // code picked the FIRST chapter (usually the latest) and
          // seated it as the requested one — wrong chapter, wrong
          // progress, silently.
          String norm(String s) =>
              s.toLowerCase().trim().replaceAll(RegExp(r'\s+'), ' ');
          for (final MangaChapter c in detail.chapters) {
            if (norm(c.name) == norm(chapter.name)) {
              pick = c;
              break;
            }
          }
        }
        if (pick == null) continue;
        final List<MangaPageImage> pages = _sanitizePages(
            await a.pages(pick).timeout(
              const Duration(seconds: 10),
              onTimeout: () => throw TimeoutException(
                  'fallback pages', const Duration(seconds: 10)),
            ));
        final bool adultValue =
            title.adult || t.adult || a.def.needsAdultGate;
        if (adultValue && !adultAllowed()) continue;
        if (pages.length > 1) {
          health?.markOk(a.id);
          final _ChapterPages value = _ChapterPages(
              pages, a.id, DateTime.now().millisecondsSinceEpoch,
              adult: adultValue);
          // Seat under the fallback chapter too, so opening it
          // from that source later is also instant.
          _seatChapter(pick, value);
          return value;
        }
        if (pages.length == 1) {
          onePage ??= _ChapterPages(
              pages, a.id, DateTime.now().millisecondsSinceEpoch,
              adult: adultValue);
        }
      } catch (_) {
        health?.markFail(a.id);
      }
    }
    return onePage;
  }

  static List<String> _titleTokens(String t) => t
      .toLowerCase()
      // ASCII punctuation splits; non-ASCII letters (Japanese /
      // Bangla titles) are kept as token characters instead of
      // being stripped to nothing, which made every such title
      // unmatchable. Fail-closed exactness beats wrong matches.
      .replaceAll(RegExp(r'''[\s\-_:/\\|.,!?()\[\]{}"'`~@#$%^&*+=<>]+'''),
          ' ')
      .trim()
      .split(RegExp(r'\s+'))
      .where((String w) => w.isNotEmpty)
      .toList();

  /// Null = not the same series. Token containment alone accepted
  /// spin-offs: "Solo Leveling" matched "Solo Leveling: Ragnarok"
  /// and its pages were seated as the requested chapter. Extra
  /// tokens on either side must now be generic edition words only.
  static double? _seriesScore(String query, String candidate) {
    const Set<String> generic = <String>{
      'manga',
      'manhwa',
      'manhua',
      'webtoon',
      'comic',
      'comics',
      'english',
      'en',
      'colored',
      'coloured',
      'color',
      'colour',
      'remastered',
      'official',
      'the',
    };
    final List<String> q = _titleTokens(query)
        .where((String w) => !generic.contains(w))
        .toList();
    final List<String> c = _titleTokens(candidate)
        .where((String w) => !generic.contains(w))
        .toList();
    if (q.isEmpty || c.isEmpty) return null;
    if (q.join(' ') == c.join(' ')) return 100;
    return null;
  }

  /// Leave reader / gate closed: cancel everything queued for the
  /// session and abort its in-flight prefetch sockets. Shared jobs
  /// another live session wants are left alone.
  void leaveSession(MangaReaderSession session) {
    session.leave();
    // Abandon (not just token-cancel) orphaned jobs: slots free
    // immediately even if the transport ignores cancellation.
    // Shared jobs another live session / anonymous waiter wants
    // are left alone. Only THIS session's pins/state are dropped.
    for (final _Job job in List<_Job>.of(_jobs.values)) {
      if (job.orphaned) {
        stats.cancelledJobs++;
        _abandon(job);
      }
    }
    _pinsBySession.remove(session);
    _nextDone.remove(session);
    _lastProgressKey.remove(session);
    flushDiskIndex();
    _pump();
  }

  /// 18+ gate closed: cancel all in-flight work (epoch bump makes
  /// late bytes unseatable), drop memory state. Disk page-lists
  /// stay, but every peek/resolve/fetch re-checks the gate before
  /// serving, and adult titles are never warmed while shut. The
  /// old version cleared caches while downloads kept running and
  /// simply re-seated adult bytes a moment later.
  void onAdultGateClosed() {
    _epoch++;
    for (final _Job job in List<_Job>.of(_jobs.values)) {
      stats.cancelledJobs++;
      _abandon(job);
    }
    _queue.clear();
    _chapterMem.clear();
    _mem.clear();
    _memBytes = 0;
    _pinsBySession.clear();
    _resolving.clear();
    _warmInFlight.clear();
    _pump();
  }

  /// Cancel everything and refuse new work. The old dispose only
  /// closed the stream: queued/in-flight jobs, pacing delays and
  /// the index timer all kept running after "dispose".
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _epoch++;
    _indexSaveTimer?.cancel();
    for (final _Job job in List<_Job>.of(_jobs.values)) {
      _abandon(job);
    }
    _queue.clear();
    _pinsBySession.clear();
    _nextDone.clear();
    _nextInFlight.clear();
    _warmInFlight.clear();
    _lastProgressKey.clear();
    _resolving.clear();
    flushDiskIndex();
    unawaited(_ready.close());
  }
}
