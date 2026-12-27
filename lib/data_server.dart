// Onair data server client (2026-12-27, Lane B staged, NOT pushed).
//
// Loading-time first (Ruposh 2026-12-27): every catalogue paints
// from the bundled hot fallback or the disk cache first, then the
// full server dataset merges in behind it. The server is never on
// the first-paint path, and a slow/dead server never empties a
// catalogue that already painted (stale-while-revalidate).
//
// CONTRACT (aligned 2026-12-27 with the data lane packaging in
// server-catalogues-2026-12-27/data-lane/tools/package_data.py;
// this file is the ONLY place names/paths live):
//   GET {base}/v1/version  -> {"version": "<string>"}
//   GET {base}/v1/manifest -> {"version": "...", "counts": {...},
//     "shards": [{"path": "jav/data/0000.json.gz",
//       "sha256": "<hex of exact gzip bytes>", "size": 123,
//       "raw": 456, "count": 700}, ...]}   (flat list)
//   GET {base}/v1/shard/{path} -> gzip JSON bytes (plain JSON
//     also accepted; detected by magic bytes).
//   Dataset -> shard path prefixes (see _datasetOfPath):
//     jav            jav/data/*        bare row list (JAVCAT row)
//     jav-logos      logos/*           indian packs {name:uri},
//       adult-studios packs, adult-studios-list, jav-studios
//       {JVH_STU,JVH_LOGO,JVH_LOGO_BG,JVH_STU_ORD}, javair-*
//     show           show/data/*       bare rows; mlcat-* bare
//       columnar list (MLCAT shape)
//     platform-logos logos/platform.json.gz  {name: data uri}
//     stars          stars/data/*      bare seed row list
//     xmovies        xmovies/data/*    bare xm v-row list
//     channels       channels/data/*   {group: [[name,logo,url,
//       tvgId,extinf], ...]}
//   Search indexes are per-key shards, fetched on demand (never
//   prefetched whole): jav/idx-code/{kk}.json.gz,
//   jav/idx-token/{kk}.json.gz, show/idx-title/{kk}.json.gz,
//   stars/idx-name/{kk}.json.gz (kk = first 2 chars; oversize
//   keys split as {kk}.0.json.gz, {kk}.1.json.gz, ...).
//   Hot fallback assets (bundled, data-lane generated, original
//   formats so existing parsers run unchanged):
//     jav-hot.js   window.JAVCAT_B85 (top 5000 JAV rows)
//     show-hot.js  window.MLCAT_B85 + window.NEWCAT_B85 (2500+2500)
//     excat-hot.js plain JSON row list (top 10000 Exclusive)
//   Absent hot asset is tolerated (cache/server/legacy only).
//
// Disk cache: Directory.systemTemp/onair_data_v1/<dataset>/ —
// shard bytes + meta.json {version, sha per shard}. A shard is
// only seated after its sha256 matches the manifest; writes are
// tmp-file + rename so a killed app never leaves a torn shard.
// systemTemp can be purged by Android under storage pressure:
// that only costs a re-download, hot fallback still paints.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder, Uint8List;

import 'package:flutter/foundation.dart'
    show ValueNotifier, compute, debugPrint, kDebugMode;
import 'package:flutter/services.dart' show rootBundle;

const String kDataServerBase =
    'https://onair-data.tausif01729.workers.dev';
const String kDataVersionPath = '/v1/version';
const String kDataManifestPath = '/v1/manifest';
String kDataShardPath(String path) =>
    '/v1/shard/${path.split('/').map(Uri.encodeComponent).join('/')}';

/// Bundled hot fallback asset per dataset (data-lane files).
const Map<String, String> kDataHotAssets = <String, String>{
  'jav': 'jav-hot.js',
  'show': 'show-hot.js',
  'excat': 'excat-hot.js',
};

/// Manifest shard path -> dataset, or '' for on-demand index /
/// auxiliary shards (idx-*, koddo, studios packs, groups list)
/// that are never part of a paint-first dataset load.
String dataDatasetOfPath(String path) {
  if (path.startsWith('jav/data/')) return DataSets.jav;
  if (path == 'logos/platform.json.gz') {
    return DataSets.platformLogos;
  }
  if (path.startsWith('logos/')) return DataSets.javLogos;
  if (path.startsWith('show/data/')) return DataSets.show;
  if (path.startsWith('stars/data/')) return DataSets.stars;
  if (path.startsWith('xmovies/data/')) return DataSets.xmovies;
  if (path.startsWith('channels/data/')) return DataSets.channels;
  return '';
}

/// Dataset names (manifest keys + hot asset stems).
class DataSets {
  static const String jav = 'jav';
  static const String javLogos = 'jav-logos';
  static const String javSearch = 'jav-search';
  static const String show = 'show';
  static const String showSearch = 'show-search';
  static const String platformLogos = 'platform-logos';
  static const String stars = 'stars';
  static const String starsSearch = 'stars-search';
  static const String xmovies = 'xmovies';
  static const String channels = 'channels';
  static const String excat = 'excat'; // hot only; server is Exclusive's
}

enum DataOrigin { cache, hot, partial, server, legacy }

/// One decoded dataset delivery. [shards] are the decoded JSON
/// payloads in manifest order (hot/cache may be a single payload).
/// [complete] is true only for a full server/cache dataset; a
/// hot/partial delivery must never shrink a fuller catalogue.
class DataPayload {
  DataPayload(this.dataset, this.rawShards, this.origin,
      {required this.complete,
      this.version = '',
      List<dynamic>? decoded,
      this.shardNames = const <String>[]})
      : _decoded = decoded;

  /// Manifest path per raw shard (parallel to [rawShards]);
  /// adapters key off it (mlcat vs rows, logo pack kinds).
  final List<String> shardNames;
  final String dataset;

  /// Exact shard bytes (gzip JSON) in manifest order. Big
  /// catalogues decode these inside compute() so JSON parsing
  /// never janks the UI isolate; small payloads use [shards].
  final List<Uint8List> rawShards;
  final DataOrigin origin;
  final bool complete;
  final String version;
  List<dynamic>? _decoded;

  /// Decoded JSON payloads (main isolate; small datasets only).
  List<dynamic> get shards =>
      _decoded ??= <dynamic>[
        for (final Uint8List b in rawShards) dataDecodeJsonBytes(b),
      ];
}

/// gzip-or-plain JSON bytes -> decoded JSON. Top-level so callers
/// can run it in compute() with their row parser.
dynamic dataDecodeJsonBytes(Uint8List bytes) {
  final List<int> raw = bytes.length > 2 &&
          bytes[0] == 0x1f &&
          bytes[1] == 0x8b
      ? GZipCodec().decode(bytes)
      : bytes;
  return jsonDecode(utf8.decode(raw));
}

class _Shard {
  const _Shard(this.name, this.sha256, this.bytes, this.kind);
  final String name;
  final String sha256;
  final int bytes;
  final String kind;
}

class _DatasetMeta {
  const _DatasetMeta(this.shards, this.hot);
  final List<_Shard> shards;
  final String hot;
}

class DataServer {
  DataServer._();
  static final DataServer instance = DataServer._();

  /// Bumped whenever a fuller dataset lands behind a painted one,
  /// so screens can rebuild without polling.
  final ValueNotifier<int> tick = ValueNotifier<int>(0);

  static const Duration _timeout = Duration(seconds: 12);
  static const int _concurrency = 4;
  static const Duration _retryCooldown = Duration(seconds: 60);
  // A shard larger than this is a contract breach, not a catalogue:
  // refuse it instead of OOM-ing the phone mid-scroll.
  static const int _maxShardBytes = 32 << 20;

  String _version = '';
  Map<String, _DatasetMeta> _manifest = <String, _DatasetMeta>{};
  final Map<String, _Shard> _shardByPath = <String, _Shard>{};
  Future<void>? _manifestFlight;
  final Map<String, Future<void>> _flights = <String, Future<void>>{};
  final Map<String, DateTime> _lastFail = <String, DateTime>{};
  final Set<String> _fullThisSession = <String>{};

  Directory get _root =>
      Directory('${Directory.systemTemp.path}/onair_data_v1');

  bool _coolingDown(String dataset) {
    final DateTime? at = _lastFail[dataset];
    return at != null &&
        DateTime.now().difference(at) < _retryCooldown;
  }

  // ------------------------------------------------------------ HTTP
  Future<Uint8List?> _get(String path) async {
    final HttpClient client = HttpClient()
      ..connectionTimeout = _timeout;
    try {
      final HttpClientRequest req = await client
          .getUrl(Uri.parse('$kDataServerBase$path'))
          .timeout(_timeout);
      req.headers.set('accept', 'application/json');
      final HttpClientResponse resp =
          await req.close().timeout(_timeout);
      if (resp.statusCode != 200) return null;
      final BytesBuilder bb = BytesBuilder(copy: false);
      await for (final List<int> chunk in resp.timeout(_timeout)) {
        bb.add(chunk);
        if (bb.length > _maxShardBytes) return null;
      }
      return bb.takeBytes();
    } catch (e) {
      if (kDebugMode) debugPrint('data server GET $path failed: $e');
      return null;
    } finally {
      client.close(force: true);
    }
  }


  // -------------------------------------------------------- manifest
  Map<String, _DatasetMeta> _parseManifest(dynamic j) {
    final Map<String, _DatasetMeta> out = <String, _DatasetMeta>{};
    if (j is! Map) return out;
    _version = '${j['version'] ?? j['v'] ?? ''}';
    final Map<String, List<_Shard>> byDataset =
        <String, List<_Shard>>{};
    final dynamic flat = j['shards'];
    if (flat is List) {
      // Data-lane flat manifest: [{path, sha256, size, count}].
      for (final dynamic e in flat) {
        if (e is! Map) continue;
        final String path = '${e['path'] ?? e['name'] ?? ''}'.trim();
        if (path.isEmpty) continue;
        // Keep every shard addressable for on-demand index fetch.
        _shardByPath[path] = _Shard(
          path,
          '${e['sha256'] ?? e['sha'] ?? ''}'.trim().toLowerCase(),
          (e['size'] as num?)?.toInt() ??
              (e['bytes'] as num?)?.toInt() ??
              0,
          '${e['kind'] ?? ''}',
        );
        final String dataset = dataDatasetOfPath(path);
        if (dataset.isEmpty) continue;
        (byDataset[dataset] ??= <_Shard>[]).add(_shardByPath[path]!);
      }
    }
    final dynamic sets = j['datasets'];
    if (sets is Map) {
      // Nested variant (tolerated): {dataset: {shards: [...]}}.
      sets.forEach((dynamic k, dynamic v) {
        if (v is! Map || v['shards'] is! List) return;
        for (final dynamic e in v['shards'] as List<dynamic>) {
          if (e is! Map) continue;
          final String path =
              '${e['path'] ?? e['name'] ?? ''}'.trim();
          if (path.isEmpty) continue;
          (byDataset['$k'] ??= <_Shard>[]).add(_Shard(
            path,
            '${e['sha256'] ?? e['sha'] ?? ''}'.trim().toLowerCase(),
            (e['size'] as num?)?.toInt() ??
                (e['bytes'] as num?)?.toInt() ??
                0,
            '${e['kind'] ?? ''}',
          ));
        }
      });
    }
    byDataset.forEach((String dataset, List<_Shard> shards) {
      // Manifest order = paint order; sort by path so numbered
      // shards seat in catalogue order however the manifest came.
      shards.sort((_Shard a, _Shard b) => a.name.compareTo(b.name));
      out[dataset] = _DatasetMeta(shards, '');
    });
    return out;
  }

  Future<File> _manifestFile() async {
    await _root.create(recursive: true);
    return File('${_root.path}/manifest.json');
  }

  /// Cached manifest first (instant, offline-safe), network refresh
  /// behind it. Returns true when a manifest (either) is usable.
  Future<bool> _ensureManifest() {
    if (_manifest.isNotEmpty) {
      _unawaited(_refreshManifest());
      return Future<bool>.value(true);
    }
    final Future<void> flight = _manifestFlight ??= () async {
      try {
        final File f = await _manifestFile();
        if (await f.exists()) {
          final dynamic j =
              jsonDecode(await f.readAsString());
          final Map<String, _DatasetMeta> cached =
              _parseManifest(j);
          if (cached.isNotEmpty) _manifest = cached;
        }
      } catch (_) {}
      await _refreshManifest();
    }();
    return flight.then((_) {
      _manifestFlight = null;
      return _manifest.isNotEmpty;
    });
  }

  Future<void> _refreshManifest() async {
    final Uint8List? bytes = await _get(kDataManifestPath);
    if (bytes == null) return;
    try {
      final dynamic j = dataDecodeJsonBytes(bytes);
      final Map<String, _DatasetMeta> next = _parseManifest(j);
      if (next.isEmpty) return;
      _manifest = next;
      final File f = await _manifestFile();
      final File tmp = File('${f.path}.tmp');
      await tmp.writeAsBytes(bytes, flush: true);
      await tmp.rename(f.path);
    } catch (e) {
      if (kDebugMode) debugPrint('data manifest parse failed: $e');
    }
  }

  // ------------------------------------------------------- disk cache
  Directory _datasetDir(String dataset) =>
      Directory('${_root.path}/$dataset');

  Future<Map<String, String>> _cacheMeta(String dataset) async {
    try {
      final File f = File('${_datasetDir(dataset).path}/meta.json');
      if (!await f.exists()) return <String, String>{};
      final dynamic j = jsonDecode(await f.readAsString());
      if (j is! Map || j['shards'] is! Map) {
        return <String, String>{};
      }
      return (j['shards'] as Map<dynamic, dynamic>).map(
          (dynamic k, dynamic v) =>
              MapEntry<String, String>('$k', '$v'));
    } catch (_) {
      return <String, String>{};
    }
  }

  /// Complete cached dataset, only when every manifest shard is on
  /// disk with the manifest sha. Partial cache never paints as full.
  Future<List<Uint8List>?> _readCache(
      String dataset, _DatasetMeta meta) async {
    if (meta.shards.isEmpty) return null;
    final Map<String, String> have = await _cacheMeta(dataset);
    final List<Uint8List> out = <Uint8List>[];
    for (final _Shard s in meta.shards) {
      if (s.sha256.isNotEmpty && have[s.name] != s.sha256) {
        return null;
      }
      try {
        final File f = File(
            '${_datasetDir(dataset).path}/${s.name.replaceAll('/', '_')}.bin');
        if (!await f.exists()) return null;
        out.add(await f.readAsBytes());
      } catch (_) {
        return null;
      }
    }
    return out;
  }

  Future<void> _writeShard(
      String dataset, _Shard shard, Uint8List bytes) async {
    final Directory dir = _datasetDir(dataset);
    await dir.create(recursive: true);
    final String flat = shard.name.replaceAll('/', '_');
    final File tmp = File('${dir.path}/$flat.bin.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename('${dir.path}/$flat.bin');
  }

  Future<void> _writeCacheMeta(
      String dataset, _DatasetMeta meta) async {
    final Directory dir = _datasetDir(dataset);
    await dir.create(recursive: true);
    final File tmp = File('${dir.path}/meta.json.tmp');
    await tmp.writeAsString(
        jsonEncode(<String, dynamic>{
          'version': _version,
          'shards': <String, String>{
            for (final _Shard s in meta.shards) s.name: s.sha256,
          },
        }),
        flush: true);
    await tmp.rename('${dir.path}/meta.json');
  }

  // ------------------------------------------------------------ hot
  /// Bundled hot fallback. Tries the manifest-declared path, then
  /// the conventional assets/hot/<dataset>.json.gz / .json.
  /// Absent asset -> null (tolerated, never throws).
  Future<Uint8List?> hotBytes(String dataset,
      {String declared = ''}) async {
    final List<String> paths = <String>[
      if (declared.isNotEmpty) declared,
      if (kDataHotAssets[dataset] != null) kDataHotAssets[dataset]!,
      'assets/hot/$dataset.json.gz',
      'assets/hot/$dataset.json',
    ];
    for (final String p in paths) {
      try {
        final dynamic data = await rootBundle.load(p);
        final Uint8List bytes = data.buffer
            .asUint8List(data.offsetInBytes, data.lengthInBytes);
        if (bytes.isEmpty) continue;
        return bytes;
      } catch (_) {
        // Not seated yet: try the next spelling, then give up.
      }
    }
    return null;
  }

  // ------------------------------------------------------------ load
  /// Paint-first dataset load.
  ///
  /// [onPayload] is called with the first paintable payload
  /// (complete disk cache, else hot fallback, else first server
  /// shard as partial, else [legacy] when provided), then again
  /// with the complete server dataset when it lands behind it.
  /// The returned future completes after the FIRST delivery, so
  /// existing `await load()` callers unblock at paint speed;
  /// [whenFull] tracks the background completion.
  ///
  /// A delivery the caller rejects (returns false — e.g. smaller
  /// than what is already painted) is simply not seated; the
  /// fuller local catalogue always wins over a slower server.
  Future<void> loadDataset(
    String dataset, {
    required Future<bool> Function(DataPayload payload) onPayload,
    Future<dynamic> Function()? legacy,
  }) async {
    bool painted = false;
    Future<bool> deliver(DataPayload p) async {
      final bool seated = await onPayload(p);
      if (seated) {
        painted = true;
        tick.value++;
      }
      return seated;
    }

    // 1) Hot fallback paints first, without waiting on the
    //    manifest network round-trip (first install, dead server).
    final Uint8List? hot = await hotBytes(dataset);
    if (hot != null) {
      await deliver(DataPayload(
          dataset, <Uint8List>[hot], DataOrigin.hot,
          complete: false, version: _version));
    }

    final bool haveManifest = await _ensureManifest();
    final _DatasetMeta? meta = _manifest[dataset];

    // 2) Complete disk cache is already full; seat it over the
    //    hot subset, then revalidate behind it (SWR) unless the
    //    revalidation already ran this session.
    if (meta != null) {
      final List<Uint8List>? cached = await _readCache(dataset, meta);
      if (cached != null && cached.isNotEmpty) {
        final bool seated = await deliver(DataPayload(
            dataset, cached, DataOrigin.cache,
            complete: true,
            version: _version,
            shardNames: <String>[
              for (final _Shard sh in meta.shards) sh.name
            ]));
        if (seated && !_fullThisSession.contains(dataset)) {
          _unawaited(_fetchFull(dataset, meta, deliver,
              alreadyPainted: true));
        }
        if (painted) return;
      }
    }

    // 3) Server shards, bounded concurrency, manifest order.
    if (haveManifest && meta != null && meta.shards.isNotEmpty) {
      final Future<void> full = _fetchFull(dataset, meta, deliver,
          alreadyPainted: painted);
      if (painted) {
        _unawaited(full);
        return;
      }
      await full;
      if (painted) return;
    }

    // 4) Nothing from cache/hot/server: legacy bundled asset
    //    (transition builds) is the honest last resort.
    if (!painted && legacy != null) {
      try {
        final dynamic old = await legacy();
        if (old != null) {
          await deliver(DataPayload(
              dataset, const <Uint8List>[], DataOrigin.legacy,
              complete: true,
              version: _version,
              decoded: <dynamic>[old]));
        }
      } catch (e) {
        if (kDebugMode) {
          debugPrint('data legacy $dataset failed: $e');
        }
      }
    }
  }

  Future<void> _fetchFull(
    String dataset,
    _DatasetMeta meta,
    Future<bool> Function(DataPayload payload) deliver, {
    required bool alreadyPainted,
  }) {
    if (_coolingDown(dataset)) return Future<void>.value();
    return _flights[dataset] ??= () async {
      try {
        final Map<String, String> have = await _cacheMeta(dataset);
        final List<Uint8List> raw =
            List<Uint8List>.filled(meta.shards.length, Uint8List(0));
        bool partialDelivered = alreadyPainted;
        int next = 0;
        Future<void> worker() async {
          while (next < meta.shards.length) {
            final int i = next++;
            final _Shard shard = meta.shards[i];
            Uint8List? bytes;
            // Unchanged shard already on disk: no download at all.
            if (shard.sha256.isNotEmpty &&
                have[shard.name] == shard.sha256) {
              try {
                final File f = File(
                    '${_datasetDir(dataset).path}/${shard.name.replaceAll('/', '_')}.bin');
                if (await f.exists()) bytes = await f.readAsBytes();
              } catch (_) {}
            }
            if (bytes == null) {
              bytes = await _get(kDataShardPath(shard.name));
              if (bytes == null) {
                throw StateError('shard ${shard.name} fetch failed');
              }
              if (shard.bytes > 0 && bytes.length != shard.bytes) {
                throw StateError('shard ${shard.name} size mismatch');
              }
              if (shard.sha256.isNotEmpty &&
                  sha256Hex(bytes) != shard.sha256) {
                throw StateError('shard ${shard.name} sha mismatch');
              }
              await _writeShard(dataset, shard, bytes);
            }
            // No JSON decode here: sha already proved integrity,
            // and decoding 96k rows on the UI isolate would jank.
            // The caller decodes + parses inside compute().
            raw[i] = bytes;
            // First shard in manifest order paints early when
            // nothing else has (cold install, no hot seated).
            if (!partialDelivered && i == 0) {
              partialDelivered = true;
              await deliver(DataPayload(
                  dataset, <Uint8List>[raw[0]],
                  DataOrigin.partial,
                  complete: false,
                  version: _version,
                  shardNames: <String>[meta.shards[0].name]));
            }
          }
        }

        await Future.wait(<Future<void>>[
          for (int w = 0;
              w < _concurrency && w < meta.shards.length;
              w++)
            worker(),
        ]);
        await _writeCacheMeta(dataset, meta);
        _fullThisSession.add(dataset);
        _lastFail.remove(dataset);
        await deliver(DataPayload(
            dataset, raw, DataOrigin.server,
            complete: true,
            version: _version,
            shardNames: <String>[
              for (final _Shard sh in meta.shards) sh.name
            ]));
      } catch (e) {
        // Keep whatever painted (hot/cache/legacy). Retry on a
        // later open, never in a tight loop against a dead server.
        _lastFail[dataset] = DateTime.now();
        if (kDebugMode) {
          debugPrint('data server $dataset failed: $e');
        }
      } finally {
        _flights.remove(dataset);
      }
    }();
  }

  /// Completes when the background full fetch for [dataset]
  /// settles (success or failure). For tests / idle prefetch.
  Future<void> whenFull(String dataset) =>
      _flights[dataset] ?? Future<void>.value();

  bool isFullThisSession(String dataset) =>
      _fullThisSession.contains(dataset);

  /// Idle prefetch: manifest + shards into disk cache without
  /// seating anything on screen. Bounded by the same concurrency;
  /// datasets run one after another so prefetch never competes
  /// with first paint or playback for radio/CPU.
  Future<void> prefetchIdle(List<String> datasets,
      {Duration delay = const Duration(seconds: 3)}) async {
    await Future<void>.delayed(delay);
    if (!await _ensureManifest()) return;
    for (final String dataset in datasets) {
      final _DatasetMeta? meta = _manifest[dataset];
      if (meta == null || meta.shards.isEmpty) continue;
      if (_fullThisSession.contains(dataset)) continue;
      // Already fully cached: nothing to download.
      if (await _readCache(dataset, meta) != null) {
        _fullThisSession.add(dataset);
        continue;
      }
      await _fetchFull(dataset, meta, (_) async => false,
          alreadyPainted: true);
    }
  }

  /// On-demand search index shards (data lane): per-key files
  /// jav/idx-code/{kk}.json.gz etc. Fetched only when a query
  /// needs them, cached in memory + disk; never prefetched
  /// whole and never on the greeting/first-paint path.
  final Map<String, List<dynamic>> _indexCache =
      <String, List<dynamic>>{};

  static String indexKey2(String raw) {
    final String flat =
        raw.toUpperCase().replaceAll(RegExp(r'[^0-9A-Z]'), '');
    return (flat.length >= 2 ? flat.substring(0, 2) : flat)
        .toLowerCase();
  }

  /// Entries for one index key (all split parts merged).
  /// Empty on any failure: live search / full catalogue remain.
  Future<List<dynamic>> indexEntries(
      String prefix, String rawKey) async {
    final String kk = indexKey2(rawKey);
    if (kk.isEmpty) return const <dynamic>[];
    final String cacheKey = '$prefix/$kk';
    final List<dynamic>? hit = _indexCache[cacheKey];
    if (hit != null) return hit;
    if (!await _ensureManifest()) return const <dynamic>[];
    final List<_Shard> parts = <_Shard>[
      for (final _Shard sh in _shardByPath.values)
        if (sh.name == '$prefix/$kk.json.gz' ||
            sh.name.startsWith('$prefix/$kk.'))
          sh,
    ]..sort((_Shard a, _Shard b) => a.name.compareTo(b.name));
    final List<dynamic> out = <dynamic>[];
    for (final _Shard sh in parts) {
      final Uint8List? bytes = await _get(kDataShardPath(sh.name));
      if (bytes == null) continue;
      if (sh.sha256.isNotEmpty && sha256Hex(bytes) != sh.sha256) {
        continue;
      }
      try {
        final dynamic decoded = dataDecodeJsonBytes(bytes);
        if (decoded is List) out.addAll(decoded);
        if (decoded is Map) {
          decoded.forEach((dynamic k, dynamic v) {
            out.add(<dynamic>[k, v]);
          });
        }
      } catch (_) {}
    }
    if (out.isNotEmpty) _indexCache[cacheKey] = out;
    return out;
  }

  /// Synchronous known-check against already-fetched index
  /// entries; triggers the on-demand fetch behind it. An index
  /// hit alone never seats a card (see JavCatalogue).
  bool indexKnownSync(String prefix, String code) {
    final String kk = indexKey2(code);
    final List<dynamic>? entries = _indexCache['$prefix/$kk'];
    if (entries == null) {
      _unawaited(indexEntries(prefix, code).then((_) {}));
      return false;
    }
    final String want = code.trim().toUpperCase();
    return entries.any((dynamic e) =>
        e is List && e.isNotEmpty && '${e[0]}'.toUpperCase() == want);
  }
}

void _unawaited(Future<void> future) {
  future.catchError((Object _) {});
}

// ------------------------------------------------------------- SHA-256
// Pure Dart (no crypto dependency in pubspec). Standard FIPS 180-4.
const List<int> _shaK = <int>[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b,
  0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01,
  0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7,
  0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc,
  0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152,
  0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
  0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819,
  0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08,
  0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f,
  0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

String sha256Hex(List<int> input) {
  int rotr(int x, int n) =>
      ((x >> n) | (x << (32 - n))) & 0xffffffff;
  final List<int> h = <int>[
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
  ];
  final int bitLen = input.length * 8;
  final BytesBuilder bb = BytesBuilder(copy: false)..add(input);
  bb.addByte(0x80);
  while ((bb.length % 64) != 56) {
    bb.addByte(0);
  }
  for (int i = 7; i >= 0; i--) {
    bb.addByte((bitLen >> (8 * i)) & 0xff);
  }
  final Uint8List msg = bb.takeBytes();
  final List<int> w = List<int>.filled(64, 0);
  for (int off = 0; off < msg.length; off += 64) {
    for (int t = 0; t < 16; t++) {
      final int i = off + t * 4;
      w[t] = (msg[i] << 24) |
          (msg[i + 1] << 16) |
          (msg[i + 2] << 8) |
          msg[i + 3];
    }
    for (int t = 16; t < 64; t++) {
      final int s0 = rotr(w[t - 15], 7) ^
          rotr(w[t - 15], 18) ^
          (w[t - 15] >> 3);
      final int s1 = rotr(w[t - 2], 17) ^
          rotr(w[t - 2], 19) ^
          (w[t - 2] >> 10);
      w[t] = (w[t - 16] + s0 + w[t - 7] + s1) & 0xffffffff;
    }
    int a = h[0], b = h[1], c = h[2], d = h[3];
    int e = h[4], f = h[5], g = h[6], hh = h[7];
    for (int t = 0; t < 64; t++) {
      final int s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      final int ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final int t1 =
          (hh + s1 + ch + _shaK[t] + w[t]) & 0xffffffff;
      final int s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      final int maj = (a & b) ^ (a & c) ^ (b & c);
      final int t2 = (s0 + maj) & 0xffffffff;
      hh = g;
      g = f;
      f = e;
      e = (d + t1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & 0xffffffff;
    }
    h[0] = (h[0] + a) & 0xffffffff;
    h[1] = (h[1] + b) & 0xffffffff;
    h[2] = (h[2] + c) & 0xffffffff;
    h[3] = (h[3] + d) & 0xffffffff;
    h[4] = (h[4] + e) & 0xffffffff;
    h[5] = (h[5] + f) & 0xffffffff;
    h[6] = (h[6] + g) & 0xffffffff;
    h[7] = (h[7] + hh) & 0xffffffff;
  }
  return h
      .map((int v) => v.toRadixString(16).padLeft(8, '0'))
      .join();
}
