import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:io';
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
    super.gaplessPlayback,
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

@immutable
class DiskImage extends ImageProvider<DiskImage> {
  const DiskImage(this.url, {this.headers});
  final String url;
  final Map<String, String>? headers;

  static const _maxAge = Duration(days: 30);
  static const _maxBytes = 400 << 20;
  static final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 4)
    ..maxConnectionsPerHost = 16;
  // Download concurrency cap + in-flight dedupe: a fling used to
  // spawn unbounded parallel downloads/decodes, and the same URL
  // at 300/360/420 cacheWidth downloaded 3x before the first save.
  // Cap is 12, not 24: two dozen downloads finishing together
  // meant two dozen decodes + texture uploads landing in the
  // same few frames (the scroll hitch), and prefetch competed
  // with visible posters as an equal. Now visible loads may use
  // all 12 slots and jump the queue (newest first — the cards
  // just scrolled to), while prefetch only ever uses spare
  // capacity (starts only below 6 active) and queues last.
  static const _maxActive = 12;
  static const _prefetchBelow = 6;
  static int _active = 0;
  static final List<(Completer<void>, bool)> _queue =
      <(Completer<void>, bool)>[];
  static final Map<String, Future<Uint8List>> _inflight =
      <String, Future<Uint8List>>{};
  // Dead links (403/404/410) fail at once for this session, so the
  // fallback poster shows without another network round trip.
  static final Set<String> _dead = <String>{};
  static final Future<Directory> _dir = _openDir();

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

  static void prefetch(Iterable<String> urls) {
    final seen = <String>{};
    for (final u in urls.take(24)) {
      if (u.isEmpty || _dead.contains(u) || !seen.add(u)) continue;
      // Already downloading (visible card or an earlier prefetch):
      // spawning another waiter only added a file-exists check and
      // a second save of the same bytes.
      if (_inflight.containsKey('$u|0')) continue;
      unawaited(() async {
        // Closed after use: the unlistened controller buffered
        // every chunk event for the life of the download.
        final chunks = StreamController<ImageChunkEvent>();
        try {
          final f = File('${(await _dir).path}/${_name(u)}');
          if (await f.exists()) return;
          final flight = _inflight.putIfAbsent('$u|0',
              () => DiskImage(u)._downloadCapped(chunks, prefetch: true));
          try {
            await _save(f, await flight);
          } finally {
            // The completed future retained its bytes in the map
            // for the whole session (one poster per prefetch).
            if (identical(_inflight['$u|0'], flight)) {
              _inflight.remove('$u|0');
            }
          }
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
    final chunks = StreamController<ImageChunkEvent>();
    return MultiFrameImageStreamCompleter(
      codec: _load(key, decode, chunks),
      chunkEvents: chunks.stream,
      scale: 1,
    );
  }

  Future<ui.Codec> _load(DiskImage key, ImageDecoderCallback decode,
      StreamController<ImageChunkEvent> chunks) async {
    try {
      File? file;
      try {
        file = File('${(await _dir).path}/${_name(url)}');
        final stat = await file.stat();
        if (stat.type == FileSystemEntityType.file &&
            DateTime.now().difference(stat.modified) < _maxAge) {
          return await decode(
              await ui.ImmutableBuffer.fromFilePath(file.path));
        }
      } catch (_) {
        // Unreadable or broken cache file: download again.
      }
      final String flightKey = '$url|${headers?.length ?? 0}';
      final Future<Uint8List> flight = _inflight.putIfAbsent(
          flightKey, () => _downloadCapped(chunks));
      final Uint8List bytes;
      try {
        bytes = await flight;
      } finally {
        if (identical(_inflight[flightKey], flight)) {
          _inflight.remove(flightKey);
        }
      }
      final codec =
          await decode(await ui.ImmutableBuffer.fromUint8List(bytes));
      // Saved only after a good decode; not awaited, so it shows sooner.
      if (file != null) unawaited(_save(file, bytes));
      return codec;
    } catch (_) {
      scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(key));
      rethrow;
    } finally {
      unawaited(chunks.close());
    }
  }

  Future<Uint8List> _downloadCapped(
      StreamController<ImageChunkEvent> chunks,
      {bool prefetch = false}) async {
    final limit = prefetch ? _prefetchBelow : _maxActive;
    if (_active >= limit) {
      final Completer<void> wait = Completer<void>();
      _queue.add((wait, prefetch));
      await wait.future;
    }
    _active++;
    try {
      return await _download(chunks);
    } finally {
      _active--;
      _wakeNext();
    }
  }

  /// Wake one waiter whose limit now has room: newest visible
  /// load first (the cards just scrolled to), prefetch only when
  /// no visible load is waiting and spare capacity exists.
  static void _wakeNext() {
    for (var i = _queue.length - 1; i >= 0; i--) {
      if (!_queue[i].$2 && _active < _maxActive) {
        _queue.removeAt(i).$1.complete();
        return;
      }
    }
    if (_active < _prefetchBelow) {
      for (var i = 0; i < _queue.length; i++) {
        if (_queue[i].$2) {
          _queue.removeAt(i).$1.complete();
          return;
        }
      }
    }
  }

  Future<Uint8List> _download(
      StreamController<ImageChunkEvent> chunks) async {
    if (_dead.contains(url)) throw StateError('dead image: $url');
    const limit = Duration(seconds: 7);
    final request = await _client.getUrl(Uri.base.resolve(url)).timeout(limit);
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
    final response = await request.close().timeout(limit);
    final code = response.statusCode;
    if (code != HttpStatus.ok) {
      if (code == 403 || code == 404 || code == 410) _dead.add(url);
      unawaited(response.drain<void>().catchError((_) {}));
      throw NetworkImageLoadException(statusCode: code, uri: Uri.parse(url));
    }
    final data = BytesBuilder(copy: false);
    final total = response.contentLength < 0 ? null : response.contentLength;
    int emitted = 0;
    await for (final part in response.timeout(limit)) {
      data.add(part);
      // Per-chunk events rebuilt every loading placeholder on
      // every network chunk (hundreds of rebuilds/sec while
      // scrolling); 64KB steps keep progress smooth, rebuilds ~0.
      if (data.length - emitted >= 65536) {
        emitted = data.length;
        chunks.add(ImageChunkEvent(
            cumulativeBytesLoaded: data.length,
            expectedTotalBytes: total));
      }
    }
    if (data.isEmpty) throw StateError('empty image: $url');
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
