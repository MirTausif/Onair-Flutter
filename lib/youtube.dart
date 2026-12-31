import 'dart:async';
import 'net_image.dart';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'bridge.dart';
import 'theme.dart';
import 'i18n.dart' show tr;
import 'voice_input.dart';

/// YouTube without any API key in the app.
///
/// Data: Onair Worker first (Invidious-shaped JSON), then public
/// Invidious + Piped instances racing (Piped replies are mapped to
/// the Invidious shape). Playback: on-device InnerTube first (see
/// _innerTubeStreams), then Piped / Worker / Invidious racing; the
/// winner's muxed-or-HLS stream goes into the native player: no
/// ads, no web player bar. Browsing the watch page is only the
/// last fallback when every extractor fails. 2026-12-23 live
/// check: Worker /yt/* 502, all six Invidious instances below
/// 403/dead, Piped alive — a single-family
/// extractor is exactly how YouTube broke everywhere at once.
///
/// Worker contract (Invidious /api/v1 shape):
///   GET /yt/trending?region=BD   -> [video, ...]
///   GET /yt/search?q=..&type=all -> [video|channel, ...]
///   GET /yt/videos/{id}          -> detail + formatStreams
///   GET /yt/channels/{id}        -> channel + latestVideos
///   GET /yt/comments/{id}        -> {comments: [...]}
///   GET /yt/stream?id={id}       -> {streams:[{url,height,bitrate,label,
///                                     headers?}], live?:bool}
/// Full Worker spec (part 55): reports/WORKER-SPECS-C.md. No API key,
/// cookie or token ever ships in the app; extraction secrets, if any,
/// live only in Worker secrets. Streams must be muxed (audio+video) or
/// HLS: adaptive video-only formats are useless to the native player.
const _ytWorker = 'https://onair-sport-live.tausif01729.workers.dev/yt';
const _instances = [
  'https://invidious.nerdvpn.de',
  'https://invidious.jing.rocks',
  'https://invidious.privacyredirect.com',
  'https://invidious.perennialte.ch',
  'https://yt.artemislena.eu',
  'https://invidious.flokinet.to',
];
/// Piped only via Onair Worker (instances raced server-side;
/// provider instances not in app, Ruposh rule).
const _pipedWorker = 'https://onair-ai.tausif01729.workers.dev/piped';

Future<dynamic> _pipedRace(String pipedPath,
    {bool Function(dynamic)? accept}) async {
  final j = await _getJson('$_pipedWorker$pipedPath',
      limit: const Duration(seconds: 12));
  if (accept != null && !accept(j)) throw StateError('piped empty');
  return j;
}

Future<dynamic> _getJson(String url,
    {Duration limit = const Duration(seconds: 14)}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final req = await client.getUrl(Uri.parse(url)).timeout(limit);
    req.headers.set('accept', 'application/json');
    // A bare app UA is bot-flagged by instances/Worker edge rules;
    // browser UA like every other fetch lane.
    req.headers.set('user-agent',
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36');
    final res = await req.close().timeout(limit);
    // Status first: reading a slow-drip error body to the end
    // before admitting failure stalled the fallback race.
    if (res.statusCode != 200) throw HttpException('${res.statusCode}');
    // Bounded body: a hostile/huge reply must not OOM the screen.
    final buf = StringBuffer();
    var bytes = 0;
    final watch = Stopwatch()..start();
    await for (final chunk
        in res.transform(utf8.decoder).timeout(limit)) {
      bytes += utf8.encode(chunk).length; // bytes, not UTF-16 units
      if (bytes > 4 * 1024 * 1024) throw const HttpException('too large');
      // Idle timeout alone let a slow-drip body run forever.
      if (watch.elapsed > limit * 2) {
        throw const HttpException('too slow');
      }
      buf.write(chunk);
    }
    return jsonDecode(buf.toString());
  } finally {
    client.close(force: true);
  }
}

/// First success wins; only fails when every source failed. The old
/// sequential walk could take 7 x 14 s before admitting defeat.
Future<dynamic> _firstOk(List<Future<dynamic>> tries,
    {bool Function(dynamic)? accept}) {
  final done = Completer<dynamic>();
  var left = tries.length;
  Object? last;
  void fail(Object e) {
    last = e;
    if (--left == 0 && !done.isCompleted) {
      done.completeError(last ?? const HttpException('no source'));
    }
  }

  if (tries.isEmpty) {
    return Future<dynamic>.error(const HttpException('no source'));
  }
  for (final t in tries) {
    t.then((v) {
      // A fast but useless reply (200 with no streams) must not beat
      // a slower instance that actually has the video.
      bool ok;
      try {
        ok = accept == null || accept(v);
      } catch (e) {
        fail(e);
        return;
      }
      if (!ok) {
        fail(const HttpException('empty reply'));
      } else if (!done.isCompleted) {
        done.complete(v);
      }
    }, onError: fail);
  }
  return done.future;
}

bool _ytShapeOk(dynamic j, bool wantList, bool allowEmpty) {
  if (wantList) {
    // An empty trending list is a broken Worker, not a result:
    // accepting it blanked Home instead of racing the instances.
    // Search may legitimately find nothing (allowEmpty).
    return j is List && (allowEmpty || j.any((e) => e is Map));
  }
  // A 200 error object ({error:...}) is a failure, not an empty
  // detail/comments screen.
  return j is Map && j.isNotEmpty && j['error'] == null;
}

Future<dynamic> _yt(String path,
    {bool wantList = false, bool allowEmpty = false}) async {
  // Worker first (fast, ours), but never let a hung Worker stall the
  // screen: after 6 s the public instances race in parallel. A 200
  // with the wrong shape (error object) is a failure, not an empty
  // screen: fall through to the instances.
  // All families race at once, Worker included: live 2026-12-28
  // the Worker answered 502 after ~12 s, and awaiting it first
  // (6 s cap) stalled every feed/detail/comments load before the
  // instances even started. First shape-ok reply wins; a fast
  // error object is a loss, never an empty screen.
  return _firstOk(
    [
      _getJson('$_ytWorker$path', limit: const Duration(seconds: 8)),
      for (final i in _instances)
        _getJson('$i/api/v1$path', limit: const Duration(seconds: 10)),
      // Piped family races alongside: when every Invidious
      // instance is down (2026-12-23) this is the only data
      // route left, mapped to the same shape the UI reads.
      _pipedData(path),
    ],
    accept: (v) => _ytShapeOk(v, wantList, allowEmpty),
  );
}

/// One Piped item (stream/channel/playlist) -> Invidious shape.
Map<String, dynamic> _pipedItem(Map v) {
  final url = _s(v['url']);
  final channelId = RegExp(r'/channel/([A-Za-z0-9_-]+)').firstMatch(url)?[1] ??
      RegExp(r'/channel/([A-Za-z0-9_-]+)')
          .firstMatch(_s(v['uploaderUrl']))?[1] ??
      '';
  if (v['type'] == 'channel') {
    return {
      'type': 'channel',
      'author': _s(v['name']),
      'authorId': channelId,
      'authorThumbnails': [
        {'url': _s(v['thumbnail'])}
      ],
      'subCount': _n(v['subscribers']),
      'description': _s(v['description']),
    };
  }
  final videoId =
      RegExp(r'[?&]v=([A-Za-z0-9_-]{11})').firstMatch(url)?[1] ?? '';
  final dur = _n(v['duration']);
  return {
    'type': 'video',
    'videoId': videoId,
    'title': _s(v['title']),
    'author': _s(v['uploaderName']),
    'authorId': channelId,
    'lengthSeconds': dur > 0 ? dur : 0,
    // Piped marks live streams with duration -1.
    'liveNow': dur < 0,
    'viewCount': _n(v['views']),
    'published': _n(v['uploaded']) ~/ 1000,
    'publishedText': _s(v['uploadedDate']),
    'videoThumbnails': [
      {'url': _s(v['thumbnail'])}
    ],
    'authorThumbnails': [
      {'url': _s(v['uploaderAvatar'])}
    ],
  };
}

List<Map<String, dynamic>> _pipedItems(dynamic list) => [
      for (final v in (list is List ? list : const []))
        if (v is Map && _s(v['url']).isNotEmpty) _pipedItem(v)
    ];

/// Piped equivalent of an Invidious-shaped _yt() path, racing the
/// Piped instances. Throws when no instance answers usefully, so
/// _firstOk treats it as one more losing try.
Future<dynamic> _pipedData(String path) async {
  final uri = Uri.parse(path);
  final seg = uri.pathSegments;
  Future<dynamic> race(String pipedPath,
      {bool Function(dynamic)? accept}) =>
      _pipedRace(pipedPath, accept: accept);

  if (uri.path == '/trending') {
    final region = uri.queryParameters['region'] ?? 'BD';
    final j = await race('/trending?region=$region',
        accept: (v) => v is List && v.isNotEmpty);
    return _pipedItems(j);
  }
  if (uri.path == '/search') {
    final q = uri.queryParameters['q'] ?? '';
    final page = int.tryParse(uri.queryParameters['page'] ?? '') ?? 1;
    final cont = uri.queryParameters['continuation'] ?? '';
    // Piped pages by nextpage token, not page number: without a
    // token from the previous Piped page this lane cannot answer
    // page 2+ (returning page 1 again would only duplicate).
    if (page > 1 && cont.isEmpty) {
      throw const HttpException('no piped nextpage token');
    }
    final j = await race(
        page > 1
            ? '/nextpage/search?q=${Uri.encodeQueryComponent(q)}'
                '&filter=all&nextpage=${Uri.encodeQueryComponent(cont)}'
            : '/search?q=${Uri.encodeQueryComponent(q)}&filter=all',
        accept: (v) => v is Map && v['items'] is List);
    var items = _pipedItems((j as Map)['items']);
    if (uri.queryParameters['duration'] == 'short') {
      items = [
        for (final v in items)
          if (v['type'] != 'video' ||
              (_n(v['lengthSeconds']) > 0 &&
                  _n(v['lengthSeconds']) <= 60))
            v
      ];
    } else if (uri.queryParameters['features'] == 'live') {
      items = [
        for (final v in items)
          if (v['liveNow'] == true) v
      ];
    }
    // Carry the nextpage token back as a sentinel row (no
    // videoId / not a channel, so the UI filters it out of the
    // list and keeps only the token for the next page).
    final token = _s((j as Map)['nextpage']);
    return [
      ...items,
      if (token.isNotEmpty) {'type': '__nextpage', 'token': token},
    ];
  }
  if (seg.length == 2 && seg[0] == 'videos') {
    final j = await race('/streams/${seg[1]}',
        accept: (v) => v is Map && _s(v['title']).isNotEmpty);
    final m = j as Map;
    final dur = _n(m['duration']);
    return {
      'videoId': seg[1],
      'title': _s(m['title']),
      'author': _s(m['uploader']),
      'authorId': RegExp(r'/channel/([A-Za-z0-9_-]+)')
              .firstMatch(_s(m['uploaderUrl']))?[1] ??
          '',
      'description': _s(m['description']),
      'lengthSeconds': dur > 0 ? dur : 0,
      'liveNow': m['livestream'] == true,
      'viewCount': _n(m['views']),
      'likeCount': _n(m['likes']),
      'published': _n(m['uploaded']) ~/ 1000,
      'videoThumbnails': [
        {'url': _s(m['thumbnailUrl'])}
      ],
      'authorThumbnails': [
        {'url': _s(m['uploaderAvatar'])}
      ],
      'recommendedVideos': _pipedItems(m['relatedStreams']),
    };
  }
  if (seg.length == 2 && seg[0] == 'channels') {
    final j = await race('/channel/${seg[1]}',
        accept: (v) => v is Map && _s(v['name']).isNotEmpty);
    final m = j as Map;
    return {
      'author': _s(m['name']),
      'authorId': _s(m['id']).isEmpty ? seg[1] : _s(m['id']),
      'authorThumbnails': [
        {'url': _s(m['avatarUrl'])}
      ],
      'subCount': _n(m['subscriberCount']),
      'description': _s(m['description']),
      'latestVideos': _pipedItems(m['relatedStreams']),
      'continuation': _s(m['nextpage']),
    };
  }
  if (seg.length == 3 && seg[0] == 'channels' && seg[2] == 'videos') {
    final cont = uri.queryParameters['continuation'] ?? '';
    if (cont.isEmpty) throw const HttpException('no continuation');
    final j = await race(
        '/nextpage/channel/${seg[1]}'
        '?nextpage=${Uri.encodeQueryComponent(cont)}',
        accept: (v) => v is Map && v['relatedStreams'] is List);
    final m = j as Map;
    return {
      'videos': _pipedItems(m['relatedStreams']),
      'continuation': _s(m['nextpage']),
    };
  }
  if (seg.length == 2 && seg[0] == 'comments') {
    final cont = uri.queryParameters['continuation'] ?? '';
    final j = await race(
        cont.isEmpty
            ? '/comments/${seg[1]}'
            : '/nextpage/comments/${seg[1]}'
                '?nextpage=${Uri.encodeQueryComponent(cont)}',
        accept: (v) => v is Map && v['comments'] is List);
    return {
      'continuation': _s((j as Map)['nextpage']),
      'comments': [
        for (final c in (j as Map)['comments'] as List)
          if (c is Map)
            {
              'author': _s(c['author']),
              'authorId': RegExp(r'/channel/([A-Za-z0-9_-]+)')
                      .firstMatch(_s(c['commentorUrl']))?[1] ??
                  '',
              'content': _s(c['commentText']),
              'publishedText': _s(c['commentedTime']),
              'likeCount': _n(c['likeCount']),
              'authorThumbnails': [
                {'url': _s(c['thumbnail'])}
              ],
            }
      ],
    };
  }
  if (seg.length == 2 && seg[0] == 'playlists') {
    final j = await race('/playlists/${seg[1]}',
        accept: (v) => v is Map && v['relatedStreams'] is List);
    final m = j as Map;
    return {
      'title': _s(m['name']),
      'videos': _pipedItems(m['relatedStreams']),
    };
  }
  throw const HttpException('no piped route');
}

String _s(dynamic v) => v == null ? '' : '$v';
// A huge/NaN num from a broken instance must not reach toInt()/sort.
int _n(dynamic v) => v is num
    ? (v.isFinite ? v.clamp(-9007199254740991, 9007199254740991).toInt() : 0)
    : int.tryParse(_s(v)) ?? 0;

String _count(int n) {
  if (n >= 1000000) return '${(n / 1000000).toStringAsFixed(1)}M';
  if (n >= 1000) return '${(n / 1000).toStringAsFixed(1)}K';
  return '$n';
}

String _ago(int published) {
  // A corrupt/huge published (ms/µs from another shape) overflowed
  // DateTime's range and threw in build; only sane epoch seconds.
  if (published <= 0 || published > 4102444800) return '';
  final d = DateTime.now()
      .difference(DateTime.fromMillisecondsSinceEpoch(published * 1000));
  if (d.inDays >= 365) return '${d.inDays ~/ 365}y ago';
  if (d.inDays >= 30) return '${d.inDays ~/ 30}mo ago';
  if (d.inDays >= 1) return '${d.inDays}d ago';
  if (d.inHours >= 1) return '${d.inHours}h ago';
  if (d.inMinutes >= 1) return '${d.inMinutes}m ago';
  return 'now';
}

String _dur(int sec) {
  if (sec <= 0) return '';
  final h = sec ~/ 3600, m = (sec % 3600) ~/ 60, s = sec % 60;
  final mm = h > 0 ? '$m'.padLeft(2, '0') : '$m';
  return '${h > 0 ? '$h:' : ''}$mm:${'$s'.padLeft(2, '0')}';
}

String _abs(String u) => u.startsWith('//') ? 'https:$u' : u;

String _thumb(Map v, {bool big = false}) {
  final list = v['videoThumbnails'];
  if (list is List && list.isNotEmpty) {
    for (final want in big ? ['maxres', 'high', 'medium'] : ['medium', 'high']) {
      for (final t in list) {
        if (t is Map && t['quality'] == want && _s(t['url']).isNotEmpty) {
          return _abs(_s(t['url']));
        }
      }
    }
    // First entry with a real URL, not just the first entry: an
    // empty-url head hid the ytimg fallback and blanked the card.
    for (final t in list) {
      if (t is Map && _s(t['url']).isNotEmpty) return _abs(_s(t['url']));
    }
  }
  final id = _s(v['videoId']);
  return id.isEmpty ? '' : 'https://i.ytimg.com/vi/$id/hqdefault.jpg';
}

String _avatar(Map v) {
  final list = v['authorThumbnails'];
  if (list is List && list.isNotEmpty) {
    // Largest is last, but an empty-url tail blanked the avatar
    // while earlier sizes were fine.
    for (final t in list.reversed) {
      if (t is Map && _s(t['url']).isNotEmpty) return _abs(_s(t['url']));
    }
  }
  return '';
}

bool _isShort(Map v) {
  final len = _n(v['lengthSeconds']);
  return len > 0 && len <= 60;
}

String? _videoIdOf(String text) {
  final m = RegExp(
          r'(?:v=|youtu\.be/|shorts/|live/|embed/|/v/)([A-Za-z0-9_-]{11})(?![A-Za-z0-9_-])')
      .firstMatch(text);
  if (m != null) return m[1];
  if (RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(text)) return text;
  return null;
}

/// Local History/Liked (old app: account history + local liked
/// fallback). The Flutter build has no native ytAccountFeed, so
/// both live on the phone; nothing is invented or synced.
Future<List<Map<String, dynamic>>> _ytLocal(String key) async {
  try {
    final decoded = jsonDecode(await getPref(key) ?? '[]');
    if (decoded is List) {
      return [
        for (final e in decoded)
          if (e is Map && _s(e['videoId']).isNotEmpty)
            Map<String, dynamic>.from(e)
      ];
    }
  } catch (_) {}
  return [];
}

Map<String, dynamic> _ytEntry(Map v) => {
      'videoId': _s(v['videoId']),
      'title': _s(v['title']),
      'author': _s(v['author']),
      'authorId': _s(v['authorId']),
      'lengthSeconds': _n(v['lengthSeconds']),
      'videoThumbnails': [
        {'url': _thumb(v)}
      ],
    };

Future<void> _ytRecord(String key, Map v, {int cap = 100}) async {
  if (_s(v['videoId']).isEmpty) return;
  final list = await _ytLocal(key);
  final next = [
    _ytEntry(v),
    for (final e in list)
      if (e['videoId'] != _s(v['videoId'])) e
  ].take(cap).toList();
  await setPref(key, jsonEncode(next));
}

/// One playable ad-free stream. [headers] (when the Worker supplies
/// them) are forwarded to the native player for referer/UA-gated URLs.
bool _cleanStreamUrl(String u) {
  if (!u.startsWith('https://') || u.contains(RegExp(r'[\s\x00-\x1f\x7f]'))) {
    return false;
  }
  final uri = Uri.tryParse(u);
  return uri != null && uri.host.isNotEmpty && uri.userInfo.isEmpty;
}

String _cleanHeader(String v) => String.fromCharCodes(
    v.replaceAll(RegExp(r'[\r\n\x00-\x1f\x7f]'), ' ').trim().runes.take(512));

class YtStream {
  const YtStream(this.url, this.label, [this.headers, this.audioUrl]);
  final String url;
  final String label;
  final Map<String, String>? headers;

  /// Separate audio track for an adaptive (video-only) [url]:
  /// InnerTube now answers most videos adaptive-only (no HLS, no
  /// muxed file — live-checked 2026-12-24), and the old app played
  /// those by merging video+audio in ExoPlayer. Null = [url] alone
  /// carries sound (HLS / muxed / proxied).
  final String? audioUrl;
}

/// Direct ad-free streams, best first: Worker extractor, then Invidious
/// muxed formats (video+audio in one file, which the native player
/// needs). 1080p is the primary quality: higher is kept in the list
/// for manual choice but never auto-picked over 1080p.
// Short-lived stream cache (55): reopening the same video (or
// back from comments) re-ran Worker+Invidious extraction and Watch
// waited again. URLs expire, so 10 minutes max, 12 videos.
final Map<String, (DateTime, List<YtStream>)> _ytStreamCache = {};
final Map<String, Future<List<YtStream>>> _ytExtracting = {};

Future<List<YtStream>> extractYouTubeStreams(String id) async {
  if (!RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(id)) return const [];
  final hit = _ytStreamCache[id];
  if (hit != null &&
      DateTime.now().difference(hit.$1) < const Duration(minutes: 10)) {
    return hit.$2;
  }
  _ytStreamCache.remove(id); // expired entry must not occupy a slot
  // Two pages for the same video raced two extractions.
  final running = _ytExtracting[id];
  if (running != null) return running;
  final future = _extractYouTubeStreams(id);
  _ytExtracting[id] = future;
  try {
    final out = await future;
    if (out.isNotEmpty) {
      while (_ytStreamCache.length >= 12) {
        _ytStreamCache.remove(_ytStreamCache.keys.first);
      }
      _ytStreamCache[id] = (DateTime.now(), out);
    }
    return out;
  } finally {
    if (identical(_ytExtracting[id], future)) _ytExtracting.remove(id);
  }
}

/// Direct InnerTube player extraction, no API key in the app (the
/// youtubei/v1/player endpoint needs none for these clients; old
/// app used native NewPipe + a VISIONOS fallback for the same
/// job). Verified live 2026-12-23 from a datacenter IP, keyless:
/// VISIONOS + IOS answer OK with an HLS manifest (variants to
/// 1080p avc, audio muxed by ExoPlayer track selection),
/// ANDROID_VR + ANDROID answer OK with a muxed progressive file
/// (itag 18, 360p); the itag-18 bytes and the HLS manifest both
/// fetched 200/206. Worker /yt/stream answered 502 and every
/// listed Invidious instance was 403/dead at the same time, which
/// is why YouTube played nowhere. All four clients race in
/// parallel — sequential client tries doubled the wait, and one
/// client family being bot-walled must not kill playback.
/// Extraction is on-device on purpose: googlevideo URLs carry
/// the extracting IP, so a Worker-extracted URL can 403 on the
/// phone. Age/login-gated videos answer LOGIN_REQUIRED/
/// UNPLAYABLE and fall through to Piped/Worker/Invidious below,
/// never a guessed stream. Ciphered formats (signatureCipher,
/// no plain url) are skipped, never deciphered.
/// A reply is usable only with a plain playable URL (HLS manifest
/// or a format/adaptive row carrying `url`). SABR-only replies
/// (IOS, live Dec 2026: streamingData + serverAbrStreamingUrl,
/// every format url-less) counted as usable before, won the race,
/// and produced an empty/dead list while a working client was
/// still in flight.
bool _usableReply(Map? reply) {
  final sd = reply?['streamingData'];
  if (sd is! Map) return false;
  if (_cleanStreamUrl(_s(sd['hlsManifestUrl']))) return true;
  for (final key in const ['formats', 'adaptiveFormats']) {
    final rows = sd[key];
    if (rows is List) {
      for (final f in rows) {
        if (f is Map && _cleanStreamUrl(_s(f['url']))) return true;
      }
    }
  }
  return false;
}

Future<List<YtStream>> _innerTubeStreams(String id) async {
  Future<(Map, String)?> player(Map<String, dynamic> client, String ua,
      String clientNameId, String clientVersion) async {
    final http = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await http
          .postUrl(Uri.parse(
              'https://youtubei.googleapis.com/youtubei/v1/player?prettyPrint=false'))
          .timeout(const Duration(seconds: 8));
      req.headers.contentType = ContentType.json;
      req.headers.set('user-agent', ua);
      req.headers.set('x-youtube-client-name', clientNameId);
      req.headers.set('x-youtube-client-version', clientVersion);
      req.headers.set('x-goog-api-format-version', '2');
      req.add(utf8.encode(jsonEncode(<String, dynamic>{
        'videoId': id,
        'context': <String, dynamic>{'client': client},
        'contentCheckOk': true,
        'racyCheckOk': true,
      })));
      final res = await req.close().timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) {
        await res.drain<void>().timeout(const Duration(seconds: 3),
            onTimeout: () {});
        return null;
      }
      final buf = StringBuffer();
      var bytes = 0;
      await for (final chunk
          in res.transform(utf8.decoder).timeout(const Duration(seconds: 10))) {
        bytes += chunk.length;
        if (bytes > 4 * 1024 * 1024) return null;
        buf.write(chunk);
      }
      final dynamic j = jsonDecode(buf.toString());
      if (j is! Map) return null;
      // A non-OK playability can still carry a stale streamingData;
      // only OK is a promise the URL plays.
      final ps = j['playabilityStatus'];
      if (ps is Map && _s(ps['status']) != 'OK') return null;
      return (j, ua);
    } catch (_) {
      return null;
    } finally {
      http.close(force: true);
    }
  }

  Map<String, dynamic> client(String name, String version,
          [Map<String, dynamic> extra = const {}]) =>
      {
        'clientName': name,
        'clientVersion': version,
        'hl': 'en',
        'gl': 'US',
        ...extra,
      };
  // Priority order, all started at once, awaited in order:
  // VISIONOS first (live Dec 2026: direct adaptive URLs download
  // 200, no PO token), then ANDROID_VR / ANDROID (plain URLs but
  // segment fetch can 403 without a PO token), IOS last (SABR-only
  // now, no direct URLs). The old first-usable race let a fast
  // ANDROID_VR/IOS reply win over VISIONOS: extraction "succeeded",
  // the player 403'd on every queue entry, and Piped was never
  // consulted because the primary list was non-empty (phone FAIL
  // 597eec6). Parallel start keeps the wait at the winner's own
  // latency; a hung VISIONOS is capped so the already-running
  // backups still land.
  final tries = <Future<(Map, String)?>>[
    // VISIONOS: the old app's proven fallback client, HLS ladder.
    player(
        client('VISIONOS', '1.04', {
          'deviceMake': 'Apple',
          'deviceModel': 'RealityDevice17,1',
          'osName': 'visionOS',
          'osVersion': '26.6.0.23O770',
          'platform': 'MOBILE',
          'clientScreen': 'WATCH',
        }),
        'com.google.visionos.youtube/1.04(RealityDevice17,1; U; CPU visionOS 26_6_0 like Mac OS X; US)',
        '101',
        '1.04'),
    // ANDROID_VR + ANDROID: muxed progressive backup (itag 18)
    // when HLS is absent or the manifest host refuses the player.
    player(
        client('ANDROID_VR', '1.62.20', {
          'deviceMake': 'Oculus',
          'deviceModel': 'Quest 3',
          'osName': 'Android',
          'osVersion': '12L',
          'androidSdkVersion': 32,
          'platform': 'MOBILE',
        }),
        'com.google.android.apps.youtube.vr.oculus/1.62.20 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip',
        '28',
        '1.62.20'),
    player(
        client('ANDROID', '20.10.38', {
          'osName': 'Android',
          'osVersion': '14',
          'androidSdkVersion': 34,
          'platform': 'MOBILE',
        }),
        'com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip',
        '3',
        '20.10.38'),
    // IOS: same HLS ladder shape, different bot-wall surface;
    // SABR-only replies are rejected by _usableReply.
    player(
        client('IOS', '20.10.4', {
          'deviceMake': 'Apple',
          'deviceModel': 'iPhone16,2',
          'osName': 'iPhone',
          'osVersion': '18.3.2.22D82',
          'platform': 'MOBILE',
        }),
        'com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)',
        '5',
        '20.10.4'),
  ];
  (Map, String)? winner;
  for (var i = 0; i < tries.length; i++) {
    final r = await tries[i].timeout(
        Duration(seconds: i == 0 ? 10 : 12),
        onTimeout: () => null);
    if (r != null && _usableReply(r.$1)) {
      winner = r;
      break;
    }
  }
  if (winner == null) return const [];
  final replies = <Map?>[winner.$1];
  // Segment fetch must carry the extracting client's UA: googlevideo
  // rejects UA-mismatched requests (CDN 403), and the player was
  // sending its default Chrome UA because InnerTube streams carried
  // no headers at all.
  final uaHeaders = <String, String>{'User-Agent': winner.$2};

  final hlsOut = <YtStream>[];
  final muxed = <YtStream>[];
  // Adaptive video rows by height (avc first: every phone decodes
  // it; vp9/av01 rows for the same height are the fallback pick
  // only when no avc row exists) + the best audio row overall.
  final adaptiveByHeight = <int, (int, String)>{};
  var bestAudio = '';
  var bestAudioRank = -1;
  final seen = <String>{};
  for (final reply in replies) {
    final sd = reply?['streamingData'];
    if (sd is! Map) continue;
    final adaptiveRows = sd['adaptiveFormats'];
    if (adaptiveRows is List) {
      for (final f in adaptiveRows) {
        if (f is! Map) continue;
        final url = _s(f['url']);
        if (!_cleanStreamUrl(url)) continue;
        final mime = _s(f['mimeType']).toLowerCase();
        if (mime.startsWith('audio/')) {
          // Original-language mp4a first (ExoPlayer-safe), then any
          // mp4a, then opus; dubbed tracks never win over original.
          final track = f['audioTrack'];
          final disp = track is Map ? _s(track['displayName']) : '';
          final dubbed = disp.isNotEmpty &&
              !disp.toLowerCase().contains('original');
          final rank = (dubbed ? 0 : 100) +
              (mime.contains('mp4a') ? 10 : 0) +
              (_n(f['bitrate']) ~/ 100000);
          if (rank > bestAudioRank) {
            bestAudioRank = rank;
            bestAudio = url;
          }
          continue;
        }
        if (!mime.startsWith('video/')) continue;
        final h = _n(f['height']);
        if (h <= 0) continue;
        final codecRank = mime.contains('avc1')
            ? 2
            : mime.contains('vp9') || mime.contains('vp09')
                ? 1
                : 0;
        final cur = adaptiveByHeight[h];
        if (cur == null || codecRank > cur.$1) {
          adaptiveByHeight[h] = (codecRank, url);
        }
      }
    }
    final hls = _s(sd['hlsManifestUrl']);
    if (_cleanStreamUrl(hls) && seen.add(hls)) {
      var maxH = 0;
      final adaptive = sd['adaptiveFormats'];
      if (adaptive is List) {
        for (final f in adaptive) {
          if (f is Map && _n(f['height']) > maxH) maxH = _n(f['height']);
        }
      }
      // Label carries the top height capped at the 1080p primary
      // convention: a raw 2160p label made quality pickers (Drama
      // Rush _pick) choose the 360p muxed file over this ladder
      // for a 720p target. The player's track menu still offers
      // every HLS variant.
      hlsOut.add(YtStream(
          hls, maxH > 0 ? '${maxH > 1080 ? 1080 : maxH}p' : 'Auto',
          uaHeaders));
    }
    final formats = sd['formats'];
    if (formats is List) {
      for (final f in formats) {
        if (f is! Map) continue;
        final url = _s(f['url']);
        // formats are muxed by definition; a ciphered row has no
        // plain url and is skipped, adaptive rows never read.
        if (!_cleanStreamUrl(url) || !seen.add(url)) continue;
        final h = _n(f['height']);
        muxed.add(YtStream(url, h > 0 ? '${h}p' : 'Auto', uaHeaders));
      }
    }
  }
  // Adaptive pairs: <=1080p heights descending first (1080p is
  // the primary quality), then taller rows for manual choice.
  // Only with a real audio row — a silent video row is never a
  // stream. Heights already covered by the HLS ladder still list:
  // the ladder can 403 while the plain adaptive file plays.
  final heights = adaptiveByHeight.keys.toList()
    ..sort((a, b) {
      final ra = a <= 1080 ? 0 : 1, rb = b <= 1080 ? 0 : 1;
      return ra != rb ? ra - rb : b - a;
    });
  final adaptive = <YtStream>[
    if (bestAudio.isNotEmpty)
      for (final h in heights)
        if (seen.add(adaptiveByHeight[h]!.$2))
          YtStream(adaptiveByHeight[h]!.$2, '${h}p', uaHeaders, bestAudio),
  ];
  // HLS first (adaptive quality in-player, live included), then
  // adaptive pairs (the only route for most videos now), then the
  // muxed file as the auto-next backup. One HLS entry is enough;
  // a second manifest is the same ladder.
  return [
    if (hlsOut.isNotEmpty) hlsOut.first,
    ...adaptive,
    ...muxed,
    if (hlsOut.length > 1) hlsOut[1],
  ];
}

/// Quality order for extractor replies: one chip per height,
/// auto-play <=1080p first, then step DOWN before ever jumping
/// up to 1440/2160 (data), unknown height last.
List<YtStream> _sortedYtStreams(List<YtStream> list, List<int> heights,
    [List<int> bitrates = const []]) {
  // Same height, several containers/bitrates: keep the highest
  // bitrate, not whichever the instance listed first.
  if (bitrates.length == list.length) {
    final order0 = [for (var i = 0; i < list.length; i++) i]
      ..sort((a, b) => bitrates[b].compareTo(bitrates[a]));
    list = [for (final i in order0) list[i]];
    heights = [for (final i in order0) heights[i]];
  }
  final seenH = <int>{};
  final keep = <int>[
    for (var i = 0; i < list.length; i++)
      if (heights[i] <= 0 || seenH.add(heights[i])) i,
  ];
  list = [for (final i in keep) list[i]];
  heights = [for (final i in keep) heights[i]];
  final order = [for (var i = 0; i < list.length; i++) i]
    ..sort((a, b) => heights[b].compareTo(heights[a]));
  final primary =
      order.indexWhere((i) => heights[i] > 0 && heights[i] <= 1080);
  if (primary < 0) return [for (final i in order) list[i]];
  final head = order[primary];
  final rest = [for (final i in order) if (i != head) i]
    ..sort((a, b) {
      int rank(int h) => h <= 0 ? 2 : (h <= 1080 ? 0 : 1);
      final r = rank(heights[a]).compareTo(rank(heights[b]));
      if (r != 0) return r;
      return rank(heights[a]) == 1
          ? heights[a].compareTo(heights[b])
          : heights[b].compareTo(heights[a]);
    });
  return [list[head], for (final i in rest) list[i]];
}

/// Piped /streams race: proxied muxed files (videoOnly == false),
/// adaptive video-only rows paired with the best audioStreams row
/// (never silent), plus the HLS field for live. Live 2026-12-28
/// Piped return only proxied itag-18 360p +
/// LBRY rows with audioStreams empty, so pairing is for instances/
/// videos that still carry the full ladder.
Future<List<YtStream>> _pipedStreams(String id) async {
  try {
    final j = await _pipedRace(
      '/streams/$id',
      accept: (v) =>
          v is Map &&
          ((v['videoStreams'] is List &&
                  (v['videoStreams'] as List).any((s) =>
                      s is Map &&
                      _cleanStreamUrl(_s(s['url'])) &&
                      (s['videoOnly'] != true ||
                          (v['audioStreams'] is List &&
                              (v['audioStreams'] as List).any((a) =>
                                  a is Map &&
                                  _cleanStreamUrl(_s(a['url']))))))) ||
              _cleanStreamUrl(_s(v['hls']))),
    );
    if (j is! Map) return const [];
    final streams = <YtStream>[];
    final heights = <int>[];
    final bitrates = <int>[];
    final seenUrls = <String>{};
    // Best proxied audio row (mp4a first, then bitrate) for
    // pairing adaptive video-only rows.
    var bestAudio = '';
    var bestAudioRank = -1;
    final audioRows = j['audioStreams'];
    if (audioRows is List) {
      for (final a in audioRows) {
        if (a is! Map || !_cleanStreamUrl(_s(a['url']))) continue;
        final rank = (_s(a['mimeType']).contains('mp4a') ? 1000000 : 0) +
            _n(a['bitrate']);
        if (rank > bestAudioRank) {
          bestAudioRank = rank;
          bestAudio = _s(a['url']);
        }
      }
    }
    final rows = j['videoStreams'];
    if (rows is List) {
      for (final s in rows) {
        if (s is! Map) continue;
        // Video-only without an audio pair is silent picture.
        if (s['videoOnly'] == true && bestAudio.isEmpty) continue;
        if (!_cleanStreamUrl(_s(s['url'])) ||
            !seenUrls.add(_s(s['url']))) {
          continue;
        }
        final label = _s(s['quality']);
        final height =
            int.tryParse(RegExp(r'(\d{3,4})p').firstMatch(label)?.group(1) ??
                    '') ??
                0;
        streams.add(YtStream(_s(s['url']), label.isEmpty ? 'Auto' : label,
            null, s['videoOnly'] == true ? bestAudio : null));
        heights.add(height);
        bitrates.add(_n(s['bitrate']));
      }
    }
    final hls = _s(j['hls']);
    if (_cleanStreamUrl(hls) &&
        (j['livestream'] == true || streams.isEmpty)) {
      return [
        YtStream(hls, j['livestream'] == true ? 'Live' : 'Auto'),
        ..._sortedYtStreams(streams, heights, bitrates)
      ];
    }
    return _sortedYtStreams(streams, heights, bitrates);
  } catch (_) {
    return const [];
  }
}

/// Worker /yt/stream (merged route races Piped/Invidious/InnerTube
/// server-side; until that deploy lands it 502s and loses fast).
Future<List<YtStream>> _workerStreams(String id) async {
  try {
    final j = await _getJson('$_ytWorker/stream?id=$id',
        limit: const Duration(seconds: 8));
    if (j is! Map) return const [];
    final streams = <YtStream>[];
    final heights = <int>[];
    final bitrates = <int>[];
    final seenUrls = <String>{};
    void add(Map st) {
      if (!_cleanStreamUrl(_s(st['url']))) return;
      // Audio-only adaptive format: black screen with sound.
      // Video-only adaptive is the mirror bug: picture, no sound.
      final mime = _s(st['mimeType'] ?? st['mime']).toLowerCase();
      final label = _s(st['label']).toLowerCase();
      if (mime.startsWith('audio/') ||
          label.contains('audio only') ||
          label.contains('video only') ||
          st['hasAudio'] == false ||
          st['audio'] == false ||
          st['hasVideo'] == false ||
          st['video'] == false) {
        return;
      }
      if (!seenUrls.add(_s(st['url']))) return; // duplicate chip
      var height = _n(st['height']);
      if (height <= 0) {
        height = int.tryParse(
                RegExp(r'(\d{3,4})p').firstMatch(_s(st['label']))?.group(1) ??
                    '') ??
            0;
      }
      final rawHeaders = st['headers'];
      streams.add(YtStream(
        _s(st['url']),
        _s(st['label']).isNotEmpty
            ? _s(st['label'])
            : height > 0
                ? '${height}p'
                : 'Auto',
        rawHeaders is Map
            ? {
                // Allowlist + canonical key + clean value: a
                // compromised Worker must not inject arbitrary
                // headers, duplicates (Referer+referer), or CRLF
                // into the player.
                for (final e in rawHeaders.entries)
                  if (const {'referer', 'user-agent', 'origin'}
                      .contains('${e.key}'.toLowerCase()))
                    if (_cleanHeader('${e.value}').isNotEmpty)
                      '${e.key}'.toLowerCase(): _cleanHeader('${e.value}')
              }
            : null,
      ));
      heights.add(height);
      bitrates.add(_n(st['bitrate']));
    }

    if (j['streams'] is List) {
      for (final st in j['streams'] as List) {
        if (st is Map) add(st);
      }
    } else if (_s(j['url']).startsWith('https://')) {
      add(j);
    }
    if (streams.isEmpty) return const [];
    // Worker live: HLS 'Live' (height 0) is first; sorting would
    // bury it last and autoplay the ending muxed snapshot. Label
    // is not always exactly 'Live' ('Live 720p', HLS mime with a
    // quality label): an .m3u8 URL is the live route too.
    final int liveAt = j['live'] == true
        ? streams.indexWhere((YtStream s) =>
            s.label.toLowerCase().contains('live') ||
            s.url.toLowerCase().contains('.m3u8'))
        : -1;
    if (liveAt >= 0) {
      final List<YtStream> restS = <YtStream>[...streams]..removeAt(liveAt);
      final List<int> restH = <int>[...heights]..removeAt(liveAt);
      final List<int> restB = <int>[...bitrates]..removeAt(liveAt);
      return [streams[liveAt], ..._sortedYtStreams(restS, restH, restB)];
    }
    return _sortedYtStreams(streams, heights, bitrates);
  } catch (_) {
    return const [];
  }
}

/// Invidious /videos race: muxed formatStreams + live hlsUrl.
Future<List<YtStream>> _invidiousStreams(String id) async {
  try {
    final j = await _firstOk(
      [
        for (final base in _instances)
          _getJson('$base/api/v1/videos/$id',
              limit: const Duration(seconds: 10))
      ],
      accept: (v) =>
          v is Map &&
          ((v['formatStreams'] is List &&
                  (v['formatStreams'] as List).isNotEmpty) ||
              _cleanStreamUrl(_s(v['hlsUrl']))),
    );
    if (j is! Map) return const [];
    final streams = <YtStream>[];
    final heights = <int>[];
    final bitrates = <int>[];
    final formats = j['formatStreams'];
    if (formats is List) {
      final Set<String> seenUrls = <String>{};
      for (final f in formats) {
        if (f is! Map || !_cleanStreamUrl(_s(f['url']))) continue;
        // Some instances list adaptive audio/video-only rows here
        // too: black screen or silent picture, same as Worker side.
        final mime = _s(f['type'] ?? f['mimeType']).toLowerCase();
        if (mime.startsWith('audio/') ||
            _s(f['qualityLabel']).toLowerCase().contains('audio only') ||
            _s(f['qualityLabel']).toLowerCase().contains('video only')) {
          continue;
        }
        if (!seenUrls.add(_s(f['url']))) continue;
        // Invidious formatStreams carries resolution ("1280x720")
        // and qualityLabel ("720p"), not height. qualityLabel
        // first: portrait Shorts resolution is 720x1280, and
        // reading the long side as height ranked a 720p short
        // above 1080p landscape qualities.
        var height = _n(f['height']);
        if (height <= 0) {
          final q = RegExp(r'(\d{3,4})p').firstMatch(_s(f['qualityLabel']));
          height = int.tryParse(q?.group(1) ?? '') ?? 0;
        }
        if (height <= 0) {
          final res = RegExp(r'x(\d{3,4})').firstMatch(_s(f['resolution']));
          height = int.tryParse(res?.group(1) ?? '') ?? 0;
        }
        streams.add(YtStream(
            _s(f['url']),
            _s(f['qualityLabel']).isNotEmpty
                ? _s(f['qualityLabel'])
                : height > 0
                    ? '${height}p'
                    : 'Auto'));
        heights.add(height);
        bitrates.add(_n(f['bitrate']));
      }
    }
    final hls = _s(j['hlsUrl']);
    // Live: formatStreams is a low muxed snapshot that ends;
    // HLS is the actual live ad-free route.
    final live = j['liveNow'] == true || j['isLive'] == true;
    if (live && _cleanStreamUrl(hls)) {
      return [YtStream(hls, 'Live'), ..._sortedYtStreams(streams, heights, bitrates)];
    }
    if (streams.isNotEmpty) return _sortedYtStreams(streams, heights, bitrates);
    if (_cleanStreamUrl(hls)) return [YtStream(hls, 'Live')];
    return const [];
  } catch (_) {
    return const [];
  }
}

/// First non-empty extractor reply wins; empty/error is a loss,
/// never a result. All-fail answers [] (honest not-found).
Future<List<YtStream>> _firstStreams(List<Future<List<YtStream>>> tries) {
  final done = Completer<List<YtStream>>();
  var left = tries.length;
  if (left == 0) return Future.value(const []);
  for (final t in tries) {
    t.then((list) {
      if (list.isNotEmpty && !done.isCompleted) {
        done.complete(list);
      } else if (--left == 0 && !done.isCompleted) {
        done.complete(const []);
      }
    }, onError: (_) {
      if (--left == 0 && !done.isCompleted) done.complete(const []);
    });
  }
  return done.future;
}

/// Video title for a pasted YouTube link. Empty on failure.
Future<String> youTubeTitle(String link) async {
  try {
    final j = await _getJson(
        'https://www.youtube.com/oembed?format=json&url='
        '${Uri.encodeComponent(link)}',
        limit: const Duration(seconds: 6));
    return j is Map ? '${j['title'] ?? ''}'.trim() : '';
  } catch (_) {
    return '';
  }
}

/// Old app's native engine (YouTubeNative.kt). Empty on failure.
Future<List<Map>> _nativeYt(String method, String id) async {
  try {
    final r = await const MethodChannel('onair')
        .invokeListMethod<Map>(method, {'id': id}).timeout(
            const Duration(seconds: 30));
    return r ?? const [];
  } catch (_) {
    return const [];
  }
}

/// Segment probe: extraction success is not playability (ANDROID_VR
/// plain URLs 403 on segment fetch without a PO token; a UA-mismatch
/// 403s too). One ranged GET with the stream's own headers, exactly
/// what the player will send. True = alive (200/206), false = dead
/// (401/403/404/410, fall through to the next family instead of
/// seating a queue that fails in the player), null = unknown
/// (timeout/network/other status: keep the list, slow net must not
/// discard a working extraction).
Future<bool?> _probeStream(YtStream stream) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
  try {
    final req = await client
        .getUrl(Uri.parse(stream.url))
        .timeout(const Duration(seconds: 4));
    stream.headers?.forEach((k, v) => req.headers.set(k, v));
    req.headers.set('range', 'bytes=0-65535');
    final res = await req.close().timeout(const Duration(seconds: 4));
    await res.drain<void>().timeout(const Duration(seconds: 2),
        onTimeout: () {});
    if (res.statusCode == 200 || res.statusCode == 206) return true;
    if (const {401, 403, 404, 410}.contains(res.statusCode)) return false;
    return null;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

/// Probe the head a tap would play: first non-HLS row (an HLS
/// manifest 200 does not prove its segments), else the first row.
Future<bool?> _probeHead(List<YtStream> list) {
  if (list.isEmpty) return Future.value(false);
  final head = list.firstWhere(
      (s) => !s.url.toLowerCase().contains('.m3u8'),
      orElse: () => list.first);
  return _probeStream(head);
}

Future<List<YtStream>> _extractYouTubeStreams(String id) async {
  // Every family starts at once. InnerTube is awaited first (on-
  // device, IP-correct, VISIONOS-priority inside), native NewPipe
  // and Piped/Worker/Invidious race behind it from the same start.
  // The old first-non-empty race seated whichever family answered
  // first even when its segment URLs were dead in the player
  // (ANDROID_VR 403 / SABR IOS / unchecked native rows), and the
  // non-empty list blocked every fallback (phone FAIL 597eec6).
  // Now a family must also pass the segment probe; a dead head
  // falls through to the next family, which is already running.
  Future<List<YtStream>> nativeStreams() async {
    final native = await _nativeYt('ytExtract', id);
    return [
      for (final m in native)
        if (_cleanStreamUrl(_s(m['url'])))
          YtStream(
            _s(m['url']),
            _s(m['label']).isNotEmpty ? _s(m['label']) : 'Auto',
            null,
            _cleanStreamUrl(_s(m['audioUrl'])) ? _s(m['audioUrl']) : null,
          )
    ];
  }

  final native = nativeStreams();
  final piped = _pipedStreams(id);
  final worker = _workerStreams(id);
  final invidious = _invidiousStreams(id);

  final inner = await _innerTubeStreams(id).timeout(
      const Duration(seconds: 14),
      onTimeout: () => const <YtStream>[]);
  if (inner.isNotEmpty && await _probeHead(inner) != false) return inner;

  // Age/login-gated or segment-dead InnerTube: proxied Piped next
  // (live 2026-12-28 Piped, 360p itag-18).
  final pipedList = await piped.timeout(const Duration(seconds: 12),
      onTimeout: () => const <YtStream>[]);
  if (pipedList.isNotEmpty && await _probeHead(pipedList) != false) {
    return pipedList;
  }

  final nativeList = await native.timeout(const Duration(seconds: 14),
      onTimeout: () => const <YtStream>[]);
  if (nativeList.isNotEmpty && await _probeHead(nativeList) != false) {
    return nativeList;
  }

  final rest = await _firstStreams([worker, invidious]);
  if (rest.isNotEmpty && await _probeHead(rest) != false) return rest;
  // Every family dead/empty: honest not-found, never a dead queue.
  // A probe-dead list is not returned, so it is never cached.
  return const [];
}

/// Playlist videos (Invidious /playlists/{id} shape, Worker
/// first via _yt): [{videoId,title,...}]. Empty on any failure —
/// callers say so honestly, never invent a pool.
Future<List<Map>> fetchYouTubePlaylist(String playlistId) async {
  if (!RegExp(r'^[A-Za-z0-9_-]{10,}$').hasMatch(playlistId)) return const [];
  final native = await _nativeYt('ytPlaylist', playlistId);
  if (native.isNotEmpty) return native;
  try {
    final j = await _yt('/playlists/${Uri.encodeComponent(playlistId)}');
    if (j is Map && j['videos'] is List) {
      return [
        for (final v in j['videos'] as List)
          if (v is Map &&
              RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(_s(v['videoId'])))
            v
      ];
    }
  } catch (_) {}
  return const [];
}

/// Virtual-channel playback: extract a bounded batch of videos
/// (best muxed stream each) and hand the native player a real
/// queue, so next/previous walk the pool like a channel.
/// Returns how many videos made the queue (0 = nothing playable).
Future<int> playYouTubePool(
    List<({String id, String title})> videos, String channelName,
    {String overlay = '',
    String overlayLogo = '',
    Map<String, List<String>> overlayTitleMap = const {}}) async {
  final picked = videos.take(10).toList();
  // Pabna/Mastiii embedded pools carry ids only; the old app
  // filled their Now/NEXT titles from YouTube oEmbed (pcT1).
  // Same here, in parallel with extraction, short limit, and a
  // failure just leaves the title empty (never invented).
  final oembed = (overlay == 'pabna' || overlay == 'mastiii')
      ? Future.wait([
          for (final v in picked)
            v.title.isNotEmpty
                ? Future<String>.value(v.title)
                : _getJson(
                        'https://www.youtube.com/oembed?format=json&url='
                        '${Uri.encodeComponent('https://www.youtube.com/watch?v=${v.id}')}',
                        limit: const Duration(seconds: 5))
                    .then((j) => j is Map ? '${j['title'] ?? ''}' : '')
                    .catchError((Object _) => '')
        ])
      : Future<List<String>>.value(
          [for (final v in picked) v.title]);
  final results = await Future.wait([
    for (final v in picked)
      extractYouTubeStreams(v.id).catchError((Object _) => <YtStream>[])
  ]);
  final titles = await oembed;
  final urls = <String>[];
  final names = <String>[];
  final referers = <String>[];
  final audioUrls = <String>[];
  final ovTitles = <String>[];
  final ovCredits = <String>[];
  for (var i = 0; i < picked.length; i++) {
    if (results[i].isEmpty) continue;
    final s = results[i].first;
    // editv/Phonk premium title+credit come from the old
    // EDV/PKV map; other pools use the playlist/oEmbed title.
    final mapped = overlayTitleMap[picked[i].id];
    final title = mapped != null && mapped.isNotEmpty
        ? mapped[0]
        : titles[i];
    urls.add(s.url);
    names.add(title.isEmpty ? channelName : '$channelName · $title');
    referers.add(s.headers?.entries
            .where((e) => e.key.toLowerCase() == 'referer')
            .map((e) => e.value)
            .firstOrNull ??
        '');
    audioUrls.add(s.audioUrl ?? '');
    ovTitles.add(title);
    ovCredits.add(mapped != null && mapped.length > 1 ? mapped[1] : '');
  }
  if (urls.isEmpty) return 0;
  await play(urls, names, 0,
      // InnerTube segment fetch needs the extracting client's UA;
      // the pool dropped headers entirely and played bare (403).
      headers: results
          .where((r) => r.isNotEmpty)
          .map((r) => r.first.headers)
          .firstOrNull,
      referers: referers,
      audioUrls: audioUrls,
      overlay: overlay,
      overlayLogo: overlayLogo,
      overlayTitles: ovTitles,
      overlayCredits: ovCredits);
  return urls.length;
}

class YouTubeScreen extends StatefulWidget {
  const YouTubeScreen({super.key, this.channelId, this.title = 'YouTube'});
  final String? channelId;
  final String title;
  @override
  State<YouTubeScreen> createState() => _YouTubeState();
}

class _YouTubeState extends State<YouTubeScreen> {
  // Screenshot 5: chips Home/Subs/Music/Live/More, then
  // All/Music/Gaming/Live/Shorts; bottom bar Home/Shorts/+/Subs/You.
  String tab = 'Home';
  String chip = 'All';
  String find = '';
  List<Map> videos = [];
  List<Map> channels = [];
  List<Map<String, dynamic>> subs = [];
  List<Map<String, dynamic>> history = [], liked = [];
  Map? channelInfo;
  bool loading = true, failed = false, subscribed = false;
  int request = 0;
  // Infinite scroll (2026-12-31) paging state, reset by _load.
  int _page = 1, _subsLoaded = 0;
  String _continuation = '';
  bool _moreBusy = false, _noMore = false, _channelPaged = false;
  DateTime? _moreFailedAt;
  final searchBox = TextEditingController();

  bool get _isChannel => widget.channelId != null;

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void dispose() {
    searchBox.dispose();
    super.dispose();
  }

  Future<void>? _subsLoading;

  Future<void> _loadSubs() {
    return _subsLoading ??= () async {
      try {
        final dynamic decoded = jsonDecode(await getPref('ytSubs') ?? '[]');
        if (decoded is List) {
          // Filter, don't cast: one non-Map entry threw, subs read
          // as empty, and the next toggle clobbered the pref.
          subs = [
            for (final e in decoded)
              if (e is Map) Map<String, dynamic>.from(e)
          ];
        }
      } catch (_) {}
      subscribed = subs.any((s) => s['id'] == widget.channelId);
    }();
  }

  Future<void> _start() async {
    await _loadSubs();
    history = await _ytLocal('ytHistory');
    liked = await _ytLocal('ytLiked');
    await _load();
  }

  Future<void> _refreshLocal() async {
    history = await _ytLocal('ytHistory');
    liked = await _ytLocal('ytLiked');
    if (mounted) setState(() {});
  }

  String get _query {
    if (find.isNotEmpty) return find;
    if (tab == 'Music') return 'music';
    if (tab == 'Live') return 'live';
    if (tab == 'Shorts') return '#shorts';
    if (tab == 'More') return 'trending';
    if (chip == 'Music') return 'music';
    if (chip == 'Gaming') return 'gaming';
    if (chip == 'Live') return 'live stream';
    if (chip == 'Shorts') return '#shorts';
    return '';
  }

  /// One batch of subscriptions (12 channels), latest videos
  /// each, newest first. Bottom scroll loads the next batch.
  Future<List<Map>> _fetchSubs(int start, int mine) async {
    final pages = <dynamic>[];
    final subList = subs.skip(start).take(12).toList();
    for (var i = 0; i < subList.length; i += 4) {
      if (mine != request) return [];
      pages.addAll(await Future.wait([
        for (final s in subList.skip(i).take(4))
          _yt('/channels/${Uri.encodeComponent(_s(s['id']))}')
              .then<dynamic>((j) => j, onError: (_) => null)
      ]));
    }
    if (mine != request) return [];
    final all = <Map>[];
    for (final j in pages) {
      final latest = j is Map ? j['latestVideos'] : null;
      if (latest is List) {
        all.addAll([for (final v in latest) if (v is Map) v]);
      }
    }
    all.sort((a, b) => _n(b['published']).compareTo(_n(a['published'])));
    return all;
  }

  Future<void> _load() async {
    final mine = ++request;
    if (mounted) {
      setState(() {
        loading = true;
        failed = false;
      });
    }
    _page = 1;
    _continuation = '';
    _noMore = false;
    _moreBusy = false;
    _channelPaged = false;
    _subsLoaded = 0;
    try {
      var vids = <Map>[];
      var chans = <Map>[];
      var cont = '';
      var subsLoaded = 0;
      if (_isChannel) {
        final j = await _yt('/channels/${Uri.encodeComponent(widget.channelId!)}');
        if (j is Map) {
          channelInfo = j;
          cont = _s(j['continuation']);
          final latest = j['latestVideos'];
          if (latest is List) {
            vids = [for (final v in latest) if (v is Map) v];
          }
        }
        if (find.isNotEmpty) {
          vids = [
            for (final v in vids)
              if (_s(v['title']).toLowerCase().contains(find.toLowerCase())) v
          ];
        }
      } else if (tab == 'Subs') {
        // Batched 4 at a time: 12 parallel _yt calls each fall back
        // to racing 6 Invidious instances — up to 72 requests at
        // once when the Worker is down.
        vids = await _fetchSubs(0, mine);
        subsLoaded = subs.length < 12 ? subs.length : 12;
      } else if (tab == 'You') {
        vids = [];
      } else if (_query.isEmpty) {
        final j = await _yt('/trending?region=BD', wantList: true);
        if (j is List) vids = [for (final v in j) if (v is Map) v];
      } else {
        final extra = (tab == 'Shorts' || chip == 'Shorts')
            ? '&duration=short'
            : (tab == 'Live' || chip == 'Live')
                ? '&features=live'
                : '';
        final j = await _yt(
            '/search?q=${Uri.encodeQueryComponent(_query)}&type=all$extra',
            wantList: true, allowEmpty: true);
        if (j is List) {
          for (final v in j) {
            if (v is! Map) continue;
            if (v['type'] == '__nextpage') {
              cont = _s(v['token']);
            } else if (v['type'] == 'channel') {
              chans.add(v);
            } else if (_s(v['videoId']).isNotEmpty) {
              vids.add(v);
            }
          }
        }
      }
      if (!mounted || mine != request) return;
      // Dedup by id: search/subs repeated the same video, and the
      // list keys below need unique ids.
      final seenV = <String>{};
      vids = [
        for (final v in vids)
          if (_s(v['videoId']).isEmpty || seenV.add(_s(v['videoId']))) v
      ];
      final seenC = <String>{};
      chans = [
        for (final c in chans)
          if (_s(c['authorId']).isEmpty || seenC.add(_s(c['authorId']))) c
      ];
      setState(() {
        videos = vids;
        channels = chans;
        loading = false;
        _continuation = cont;
        _subsLoaded = subsLoaded;
      });
    } catch (_) {
      if (!mounted || mine != request) return;
      setState(() {
        loading = false;
        failed = true;
      });
    }
  }

  /// Next page at the bottom (2026-12-31). Search pages by
  /// page=N (Invidious/Worker) carrying the Piped nextpage
  /// token when the last page came from Piped; channel pages by
  /// continuation; Subs by next subscription batch; trending
  /// has no page 2, so it continues into search results.
  /// Duplicate-only pages advance (max 3 tries per trigger);
  /// an empty page or a missing continuation is the true end.
  Future<void> _loadMore() async {
    if (loading || _moreBusy || _noMore) return;
    if (!_isChannel && tab == 'You') return;
    final failedAt = _moreFailedAt;
    if (failedAt != null &&
        DateTime.now().difference(failedAt) <
            const Duration(seconds: 5)) {
      return;
    }
    final mine = request;
    _moreBusy = true;
    try {
      final freshV = <Map>[];
      final freshC = <Map>[];
      final seenV = {for (final v in videos) _s(v['videoId'])};
      final seenC = {for (final c in channels) _s(c['authorId'])};
      void addV(Map v) {
        final id = _s(v['videoId']);
        if (id.isNotEmpty && seenV.add(id)) freshV.add(v);
      }

      if (_isChannel) {
        for (var t = 0; t < 3 && freshV.isEmpty; t++) {
          // The channel object may carry no continuation: the
          // first /videos call (no token) returns page 1 plus
          // its continuation, and the loop walks on from there.
          if (_continuation.isEmpty && _channelPaged) {
            _noMore = true;
            break;
          }
          _channelPaged = true;
          final j = await _yt('/channels/'
              '${Uri.encodeComponent(widget.channelId!)}/videos'
              '${_continuation.isEmpty ? '' : '?continuation=${Uri.encodeQueryComponent(_continuation)}'}');
          if (!mounted || mine != request) return;
          final list = j is Map ? j['videos'] : null;
          if (list is! List) throw const HttpException('bad page');
          _continuation = _s((j as Map)['continuation']);
          if (list.isEmpty) _noMore = true;
          for (final v in list) {
            if (v is! Map) continue;
            if (find.isNotEmpty &&
                !_s(v['title'])
                    .toLowerCase()
                    .contains(find.toLowerCase())) {
              // Still mark seen so the loop can advance past it.
              seenV.add(_s(v['videoId']));
              continue;
            }
            addV(v);
          }
          if (_continuation.isEmpty) _noMore = true;
        }
      } else if (tab == 'Subs') {
        if (_subsLoaded >= subs.length) {
          _noMore = true;
        } else {
          final batch = await _fetchSubs(_subsLoaded, mine);
          if (!mounted || mine != request) return;
          _subsLoaded += 12;
          if (_subsLoaded >= subs.length) {
            _subsLoaded = subs.length;
            _noMore = true;
          }
          for (final v in batch) {
            addV(v);
          }
        }
      } else {
        final query = _query.isEmpty ? 'trending' : _query;
        final extra = (tab == 'Shorts' || chip == 'Shorts')
            ? '&duration=short'
            : (tab == 'Live' || chip == 'Live')
                ? '&features=live'
                : '';
        // Trending showed no search page yet: start at search
        // page 1 (dedupe drops the overlap), then 2, 3, ...
        var nextPage = _query.isEmpty && _page == 1 ? 1 : _page + 1;
        for (var t = 0;
            t < 3 && freshV.isEmpty && freshC.isEmpty && !_noMore;
            t++, nextPage++) {
          _page = nextPage;
          final j = await _yt(
              '/search?q=${Uri.encodeQueryComponent(query)}'
              '&type=all$extra&page=$_page'
              '${_continuation.isEmpty ? '' : '&continuation=${Uri.encodeQueryComponent(_continuation)}'}',
              wantList: true, allowEmpty: true);
          if (!mounted || mine != request) return;
          if (j is! List) throw const HttpException('bad page');
          var raw = 0;
          var token = '';
          for (final v in j) {
            if (v is! Map) continue;
            if (v['type'] == '__nextpage') {
              token = _s(v['token']);
              continue;
            }
            raw++;
            if (v['type'] == 'channel') {
              final id = _s(v['authorId']);
              if (id.isNotEmpty && seenC.add(id)) freshC.add(v);
            } else {
              addV(v);
            }
          }
          _continuation = token;
          if (raw == 0) _noMore = true;
        }
        _page = nextPage - 1;
      }
      if (!mounted || mine != request) return;
      if (freshV.isNotEmpty || freshC.isNotEmpty) {
        setState(() {
          videos = [...videos, ...freshV];
          channels = [...channels, ...freshC];
        });
      }
    } catch (_) {
      _moreFailedAt = DateTime.now();
    } finally {
      if (mine == request) _moreBusy = false;
    }
  }

  Future<void> _toggleSub(String id, String name) async {
    // Toggle before the subs load landed wrote a one-entry pref
    // over every saved subscription.
    await _loadSubs();
    if (!mounted) return;
    setState(() {
      if (subs.any((s) => s['id'] == id)) {
        subs.removeWhere((s) => s['id'] == id);
        subscribed = false;
      } else {
        subs.add({'id': id, 'name': name});
        subscribed = true;
      }
    });
    await setPref('ytSubs', jsonEncode(subs));
  }

  void _openChannel(String id, String name) {
    if (id.isEmpty) return;
    pushOnce(
        context,
        MaterialPageRoute(
            builder: (_) => YouTubeScreen(channelId: id, title: name)));
  }

  void _openVideo(Map v) {
    if (_s(v['videoId']).isEmpty) return;
    _ytRecord('ytHistory', v);
    pushOnce(
        context,
        MaterialPageRoute(
            builder: (_) => _VideoPage(video: v, shorts: _isShort(v))))
        .then((_) => _refreshLocal());
  }

  Future<void> _pasteLink() async {
    var text = '';
    final ok = await showGlassDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Play YouTube link'),
        content: TextField(
          autofocus: true,
          keyboardType: TextInputType.url,
          style: TextStyle(color: Theme.of(d).colorScheme.onSurface),
          onChanged: (v) => text = v,
          decoration: const InputDecoration(
              hintText: 'youtube.com/watch?v=… or video id'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: const Text('Play')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final id = _videoIdOf(text.trim());
    if (id == null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(tr('Link not understood'))));
      return;
    }
    _openVideo({'videoId': id, 'title': 'YouTube'});
  }

  Widget _picture(String url, int cacheWidth, IconData fallback) =>
      url.startsWith('http')
          ? CachedImage(url,
              fit: BoxFit.cover,
              cacheWidth: cacheWidth,
              errorBuilder: (_, __, ___) => Center(child: Icon(fallback)))
          : Center(child: Icon(fallback));

  Widget _avatarCircle(Map v, double radius) {
    final url = _avatar(v);
    return CircleAvatar(
      radius: radius,
      backgroundImage: url.startsWith('http')
          ? ResizeImage(DiskImage(url), width: (radius * 4).round())
          : null,
      onBackgroundImageError: url.startsWith('http') ? (_, __) {} : null,
      child: url.startsWith('http')
          ? null
          : const Icon(Icons.person, size: 18),
    );
  }

  Widget _videoCard(Map v) {
    final live = v['liveNow'] == true;
    final len = _dur(_n(v['lengthSeconds']));
    final ago = _ago(_n(v['published']));
    return Padding(
      key: _s(v['videoId']).isEmpty
          ? null
          : ValueKey('v:${_s(v['videoId'])}'),
      padding: const EdgeInsets.only(bottom: 16),
      // Bare GestureDetector had no TalkBack button/onTap at all.
      child: PosterSemantics(
        label: _s(v['title']).isEmpty ? 'YouTube video' : _s(v['title']),
        onTap: () => _openVideo(v),
        excludeChild: false,
        child: GestureDetector(
        onTap: () => _openVideo(v),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: AspectRatio(
              aspectRatio: 16 / 9,
              child: Stack(fit: StackFit.expand, children: [
                _picture(_thumb(v), 640, Icons.smart_display),
                if (live || len.isNotEmpty)
                  Positioned(
                    right: 8,
                    bottom: 8,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: live ? Colors.red : Colors.black87,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(live ? 'LIVE' : len,
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 11,
                              fontWeight: FontWeight.w700)),
                    ),
                  ),
              ]),
            ),
          ),
          const SizedBox(height: 8),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Semantics(
              button: true,
              label: 'Channel ${_s(v['author'])}',
              onTap: () =>
                  _openChannel(_s(v['authorId']), _s(v['author'])),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () =>
                    _openChannel(_s(v['authorId']), _s(v['author'])),
                // 36dp avatar + 6+6 padding = 48dp tap target.
                child: Padding(
                    padding: const EdgeInsets.all(6),
                    child: _avatarCircle(v, 18)),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(_s(v['title']),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w700)),
                    Text(
                      '${_s(v['author'])} · ${_count(_n(v['viewCount']))} views'
                      '${ago.isEmpty ? '' : ' · $ago'}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12),
                    ),
                  ]),
            ),
          ]),
        ]),
        ),
      ),
    );
  }

  Widget _shortCard(Map v) => PosterSemantics(
        label: _s(v['title']).isEmpty ? 'Short' : _s(v['title']),
        onTap: () => _openVideo(v),
        child: GestureDetector(
        key: _s(v['videoId']).isEmpty
            ? null
            : ValueKey('s:${_s(v['videoId'])}'),
        onTap: () => _openVideo(v),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: SizedBox.expand(
                  child: _picture(_thumb(v), 360, Icons.play_arrow)),
            ),
          ),
          const SizedBox(height: 4),
          Text(_s(v['title']),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style:
                  const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
          Text('${_count(_n(v['viewCount']))} views',
              style: const TextStyle(fontSize: 11)),
        ]),
        ),
      );

  Widget _channelRow(Map c) => ListTile(
        key: _s(c['authorId']).isEmpty
            ? null
            : ValueKey('c:${_s(c['authorId'])}'),
        contentPadding: EdgeInsets.zero,
        leading: _avatarCircle(c, 24),
        title: Text(_s(c['author']),
            style: const TextStyle(fontWeight: FontWeight.w700)),
        subtitle: Text(
            '${_count(_n(c['subCount']))} subscribers · ${_count(_n(c['videoCount']))} videos'),
        onTap: () => _openChannel(_s(c['authorId']), _s(c['author'])),
      );

  Widget _chips(
          List<String> names, String selected, void Function(String) pick) =>
      SizedBox(
        height: 40 * fontGrow(context),
        child: ListView.separated(
          addAutomaticKeepAlives: false,
          scrollDirection: Axis.horizontal,
          clipBehavior: Clip.none,
          itemCount: names.length,
          separatorBuilder: (_, __) => const SizedBox(width: 8),
          itemBuilder: (_, i) => ChoiceChip(
            label: Text(names[i]),
            selected: selected == names[i],
            onSelected: (_) => pick(names[i]),
          ),
        ),
      );

  void _resetFind() {
    find = '';
    searchBox.clear();
  }

  Widget _header() {
    final pad = MediaQuery.paddingOf(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(14, pad.top + 10, 14, 0),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Icon(Icons.smart_display, color: Colors.red, size: 28),
          const SizedBox(width: 6),
          Expanded(
            child: Text(widget.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    fontSize: 20, fontWeight: FontWeight.w800)),
          ),
          PopupMenuButton<String>(
            tooltip: 'YouTube menu',
            onSelected: (url) => browse(url),
            itemBuilder: (_) => const [
              PopupMenuItem(
                  value: 'https://www.youtube.com/premium',
                  child: Text('Get YouTube Premium')),
              PopupMenuItem(
                  value: 'https://music.youtube.com',
                  child: Text('YouTube Music')),
              PopupMenuItem(
                  value: 'https://www.youtubekids.com',
                  child: Text('YouTube Kids')),
              PopupMenuItem(
                  value: 'https://studio.youtube.com',
                  child: Text('YouTube Studio')),
              PopupMenuItem(
                  value: 'https://www.youtube.com/playables',
                  child: Text('YouTube Playables')),
            ],
          ),
          IconButton(
            tooltip: 'Open in browser',
            icon: const Icon(Icons.open_in_browser),
            onPressed: () => browse(_isChannel
                ? 'https://m.youtube.com/channel/${Uri.encodeComponent(widget.channelId!)}'
                : 'https://m.youtube.com'),
          ),
        ]),
        TextField(
          controller: searchBox,
          textInputAction: TextInputAction.search,
          decoration: InputDecoration(
            hintText: 'Search YouTube',
            prefixIcon: const Icon(Icons.search),
            isDense: true,
            suffixIcon: VoiceMicButton(
                controller: searchBox,
                mode: VoiceMode.search,
                size: 34,
                iconSize: 19,
                onSearch: (v) {
                  find = v.trim();
                  if (find.isNotEmpty && (tab == 'Subs' || tab == 'You')) {
                    tab = 'Home';
                    chip = 'All';
                  }
                  _load();
                }),
          ),
          onSubmitted: (v) {
            find = v.trim();
            if (find.isNotEmpty && (tab == 'Subs' || tab == 'You')) {
              tab = 'Home';
              chip = 'All';
            }
            _load();
          },
        ),
        const SizedBox(height: 8),
        if (!_isChannel) ...[
          _chips(const ['Home', 'Subs', 'Music', 'Live', 'More'], tab, (t) {
            setState(() {
              tab = t;
              _resetFind();
            });
            _load();
          }),
          _chips(const ['All', 'Music', 'Gaming', 'Live', 'Shorts'], chip,
              (c) {
            setState(() {
              chip = c;
              tab = 'Home';
              _resetFind();
            });
            _load();
          }),
        ] else if (channelInfo != null) ...[
          Row(children: [
            _avatarCircle(channelInfo!, 26),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(_s(channelInfo!['author']),
                        style: const TextStyle(
                            fontSize: 17, fontWeight: FontWeight.w800)),
                    Text('${_count(_n(channelInfo!['subCount']))} subscribers',
                        style: const TextStyle(fontSize: 12)),
                  ]),
            ),
            FilledButton(
              onPressed: () => _toggleSub(widget.channelId!, widget.title),
              child: Text(subscribed ? 'Subscribed' : 'Subscribe'),
            ),
          ]),
          if (_s(channelInfo!['description']).isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(_s(channelInfo!['description']),
                  maxLines: 2, overflow: TextOverflow.ellipsis),
            ),
        ],
        const SizedBox(height: 6),
      ]),
    );
  }

  Widget _centered(Widget child) => LayoutBuilder(
        builder: (_, box) => SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          child: SizedBox(
              height: box.maxHeight, child: Center(child: child)),
        ),
      );

  Widget _body() {
    if (loading) return const Center(child: CircularProgressIndicator());
    if (failed) {
      return _centered(
        Column(mainAxisSize: MainAxisSize.min, children: [
          Text(tr('Could not load YouTube.')),
          TextButton(onPressed: _load, child: Text(tr('Try again'))),
          TextButton(
              onPressed: () => browse('https://m.youtube.com'),
              child: Text(tr('Open in browser'))),
        ]),
      );
    }
    if (!_isChannel && tab == 'You') {
      Widget head(String s, [Widget? action]) => Padding(
            padding: const EdgeInsets.only(top: 14, bottom: 4),
            child: Row(children: [
              Expanded(
                  child: Text(s,
                      style: const TextStyle(
                          fontSize: 17, fontWeight: FontWeight.w800))),
              if (action != null) action,
            ]),
          );
      Widget row(Map<String, dynamic> v, VoidCallback onRemove) => ListTile(
            contentPadding: EdgeInsets.zero,
            leading: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: SizedBox(
                  width: 96,
                  height: 54,
                  child: _picture(_thumb(v), 320, Icons.smart_display)),
            ),
            title: Text(_s(v['title']),
                maxLines: 2, overflow: TextOverflow.ellipsis),
            subtitle: Text(_s(v['author']),
                maxLines: 1, overflow: TextOverflow.ellipsis),
            trailing: IconButton(
                icon: const Icon(Icons.close), onPressed: onRemove),
            onTap: () => _openVideo(v),
          );
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(14),
        children: [
          head('History',
              history.isEmpty
                  ? null
                  : TextButton(
                      onPressed: () async {
                        await setPref('ytHistory', '[]');
                        _refreshLocal();
                      },
                      child: const Text('Clear'))),
          if (history.isEmpty)
            Text(tr('No videos watched yet')),
          for (final v in history)
            row(v, () async {
              await setPref(
                  'ytHistory',
                  jsonEncode([
                    for (final e in history)
                      if (e['videoId'] != v['videoId']) e
                  ]));
              _refreshLocal();
            }),
          head('Liked videos'),
          if (liked.isEmpty)
            const Text('No liked videos yet — tap Like on any video '
                'and it will show up here.'),
          for (final v in liked)
            row(v, () async {
              await setPref(
                  'ytLiked',
                  jsonEncode([
                    for (final e in liked)
                      if (e['videoId'] != v['videoId']) e
                  ]));
              _refreshLocal();
            }),
          head('Subscriptions'),
          if (subs.isEmpty)
            Text(tr('No channels subscribed yet')),
          for (final s in subs)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const CircleAvatar(child: Icon(Icons.person)),
              title: Text(_s(s['name'])),
              trailing: IconButton(
                icon: const Icon(Icons.close),
                onPressed: () => _toggleSub(_s(s['id']), _s(s['name'])),
              ),
              onTap: () => _openChannel(_s(s['id']), _s(s['name'])),
            ),
        ],
      );
    }
    if (!_isChannel && tab == 'Subs' && subs.isEmpty) {
      return _centered(Text(tr('Subscribe to a channel first')));
    }
    if (videos.isEmpty && channels.isEmpty) {
      // Dead-end text before: only pull-to-refresh (undiscoverable
      // on an empty page) could retry a failed/empty load.
      return _centered(Column(mainAxisSize: MainAxisSize.min, children: [
        Text(tr('Nothing found')),
        TextButton(onPressed: _load, child: Text(tr('Try again'))),
      ]));
    }
    if ((tab == 'Shorts' || chip == 'Shorts') && channels.isEmpty) {
      return GridView.builder(
        addAutomaticKeepAlives: false,
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(14, 4, 14, 16),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: gridCols(context, target: 115),
          mainAxisSpacing: 10,
          crossAxisSpacing: 8,
          childAspectRatio: 0.52,
        ),
        itemCount: videos.length,
        itemBuilder: (_, i) => _shortCard(videos[i]),
      );
    }
    return ListView.builder(
      addAutomaticKeepAlives: false,
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 16),
      itemCount: channels.length + videos.length,
      itemBuilder: (_, i) => i < channels.length
          ? _channelRow(channels[i])
          : _videoCard(videos[i - channels.length]),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Shelf filter ran on every build even on tabs/chips/search
    // where the shelf can never show; only compute when eligible.
    final shelfEligible = !_isChannel &&
        tab == 'Home' &&
        chip == 'All' &&
        find.isEmpty &&
        !loading;
    final shelf = shelfEligible
        ? [
            for (final v in videos)
              if (_isShort(v)) v
          ]
        : const <Map>[];
    return Scaffold(
      body: Column(children: [
        _header(),
        if (shelfEligible && shelf.isNotEmpty)
          SizedBox(
            height: 190 + 20 * (fontGrow(context) - 1),
            child: ListView.separated(
              addAutomaticKeepAlives: false,
              scrollDirection: Axis.horizontal,
              clipBehavior: Clip.none,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              itemCount: shelf.length,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (_, i) =>
                  SizedBox(width: 104, child: _shortCard(shelf[i])),
            ),
          ),
        Expanded(
            child: RefreshIndicator(
                onRefresh: _load,
                child: NotificationListener<ScrollNotification>(
                  onNotification: (n) {
                    if (n.metrics.axis == Axis.vertical &&
                        n.metrics.pixels >=
                            n.metrics.maxScrollExtent - 900) {
                      _loadMore();
                    }
                    return false;
                  },
                  child: _body(),
                ))),
      ]),
      bottomNavigationBar: _isChannel
          ? null
          : NavigationBar(
              selectedIndex:
                  tab == 'Shorts' ? 1 : tab == 'Subs' ? 3 : tab == 'You' ? 4 : 0,
              onDestinationSelected: (i) {
                if (i == 2) {
                  _pasteLink();
                  return;
                }
                setState(() {
                  tab = const ['Home', 'Shorts', '', 'Subs', 'You'][i];
                  chip = 'All';
                  _resetFind();
                });
                _load();
              },
              destinations: const [
                NavigationDestination(icon: Icon(Icons.home), label: 'Home'),
                NavigationDestination(
                    icon: Icon(Icons.play_circle_outline), label: 'Shorts'),
                NavigationDestination(
                    icon: Icon(Icons.add_circle_outline), label: ''),
                NavigationDestination(
                    icon: Icon(Icons.subscriptions_outlined), label: 'Subs'),
                NavigationDestination(
                    icon: Icon(Icons.person_outline), label: 'You'),
              ],
            ),
    );
  }
}

class _VideoPage extends StatefulWidget {
  const _VideoPage({required this.video, this.shorts = false});
  final Map video;
  final bool shorts;
  @override
  State<_VideoPage> createState() => _VideoPageState();
}

class _VideoPageState extends State<_VideoPage> {
  Map? detail;
  List<Map> comments = [], related = [];
  List<YtStream> streams = [];
  bool loading = true, playing = false, commentsFailed = false;
  String _commentsCont = '';
  bool _commentsBusy = false, _commentsEnd = false;
  DateTime? _commentsFailedAt;
  bool likedVideo = false;
  // Extraction starts with the page, so Watch is instant when tapped
  // instead of beginning the extractor race at tap time.
  late final Future<List<YtStream>> _extracting;

  String get _id => _s(widget.video['videoId']);

  @override
  void initState() {
    super.initState();
    _extracting = extractYouTubeStreams(_id);
    _extracting.then((list) {
      if (mounted) setState(() => streams = list);
    });
    _ytRecord('ytHistory', widget.video);
    _ytLocal('ytLiked').then((list) {
      if (mounted) {
        setState(() => likedVideo = list.any((e) => e['videoId'] == _id));
      }
    });
    _load();
  }

  Future<void> _load() async {
    try {
      final j = await _yt('/videos/${Uri.encodeComponent(_id)}');
      if (j is Map && mounted) {
        setState(() {
          detail = j;
          final rec = j['recommendedVideos'];
          if (rec is List) {
            related = [for (final v in rec) if (v is Map) v];
          }
        });
      }
    } catch (_) {}
    if (mounted) setState(() => loading = false);
    try {
      final j = await _yt('/comments/${Uri.encodeComponent(_id)}');
      final list = j is Map ? j['comments'] : null;
      if (list is List && mounted) {
        _commentsCont = _s((j as Map)['continuation']);
        _commentsEnd = _commentsCont.isEmpty;
        setState(() => comments = [for (final c in list) if (c is Map) c]);
      }
    } catch (_) {
      if (mounted) setState(() => commentsFailed = true);
    }
  }

  /// Next comments page at the bottom (2026-12-31).
  Future<void> _loadMoreComments() async {
    if (_commentsBusy || _commentsEnd || _commentsCont.isEmpty) {
      return;
    }
    final failedAt = _commentsFailedAt;
    if (failedAt != null &&
        DateTime.now().difference(failedAt) <
            const Duration(seconds: 5)) {
      return;
    }
    _commentsBusy = true;
    try {
      final j = await _yt('/comments/${Uri.encodeComponent(_id)}'
          '?continuation=${Uri.encodeQueryComponent(_commentsCont)}');
      final list = j is Map ? j['comments'] : null;
      if (list is! List) throw const HttpException('bad page');
      if (!mounted) return;
      _commentsCont = _s((j as Map)['continuation']);
      if (list.isEmpty || _commentsCont.isEmpty) {
        _commentsEnd = true;
      }
      String key(Map c) =>
          '${_s(c['author'])}|${_s(c['publishedText'])}|${_s(c['content'])}';
      final seen = {for (final c in comments) key(c)};
      final fresh = [
        for (final c in list)
          if (c is Map && seen.add(key(c))) c
      ];
      if (fresh.isNotEmpty) {
        setState(() => comments = [...comments, ...fresh]);
      }
    } catch (_) {
      _commentsFailedAt = DateTime.now();
    } finally {
      _commentsBusy = false;
    }
  }

  Future<void> _play([YtStream? chosen]) async {
    if (playing) return;
    setState(() => playing = true);
    try {
      // Empty extraction is not cached: a re-tap retries instead of
      // reusing the first failed future forever.
      final list = streams.isNotEmpty
          ? streams
          : await extractYouTubeStreams(_id);
      if (mounted && list.isNotEmpty) setState(() => streams = list);
      if (!mounted) return;
      final stream = chosen ?? (list.isEmpty ? null : list.first);
      if (stream != null) {
      // Whole quality list as the player queue: a dead/expired URL
      // auto-nexts to the next quality instead of failing the tap.
      final idx = list.indexOf(stream);
      await play(
          [for (final s in list) s.url],
          [
            for (final s in list)
              '${_s((detail ?? widget.video)['title'])} · ${s.label}'
          ],
          idx < 0 ? 0 : idx,
          headers: stream.headers,
          // Auto-next to another quality kept only the chosen
          // stream's referer; each queue entry carries its own.
          referers: [
            for (final s in list)
              s.headers?.entries
                      .where((e) => e.key.toLowerCase() == 'referer')
                      .map((e) => e.value)
                      .firstOrNull ??
                  ''
          ],
          // Adaptive rows are video-only: their audio track rides
          // along per queue item or the picture plays silent.
          audioUrls: [for (final s in list) s.audioUrl ?? '']);
      } else {
        // No dead end (phone d03a826): extraction empty used to
        // strand the tap on a "Direct stream not found" snackbar.
        // Auto-open the YouTube page in the in-app browser (proven
        // returnToCaller path, no hideBar) so the video plays;
        // back returns to this page.
        browse(
          'https://m.youtube.com/watch?v='
          '${Uri.encodeQueryComponent(_id)}&autoplay=1',
          returnToCaller: true,
        );
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(tr('Could not start stream, try again'))));
      }
    } finally {
      if (mounted) setState(() => playing = false);
    }
  }

  Widget _head(Map v) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          PosterSemantics(
            label: 'Play ${_s(v['title'])}',
            onTap: () => _play(),
            child: GestureDetector(
            onTap: () => _play(),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: AspectRatio(
                aspectRatio: widget.shorts ? 9 / 16 : 16 / 9,
                child: Stack(fit: StackFit.expand, children: [
                  if (_thumb(v, big: true).startsWith('http'))
                    CachedImage(_thumb(v, big: true),
                        fit: BoxFit.cover,
                        cacheWidth: 800,
                        errorBuilder: (_, __, ___) =>
                            const Icon(Icons.smart_display, size: 48)),
                  Center(
                    child: playing
                        ? const CircularProgressIndicator()
                        : const Icon(Icons.play_circle_fill,
                            size: 64, color: Colors.white),
                  ),
                ]),
              ),
            ),
            ),
          ),
          const SizedBox(height: 10),
          Text(_s(v['title']),
              style:
                  const TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
          Text(
              '${_count(_n(v['viewCount']))} views · ${_ago(_n(v['published']))}'
              '${_n(v['likeCount']) > 0 ? ' · ${_count(_n(v['likeCount']))} likes' : ''}',
              style: const TextStyle(fontSize: 12)),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 8, children: [
            FilledButton.icon(
              onPressed: playing ? null : () => _play(),
              icon: const Icon(Icons.play_arrow),
              label: const Text('Watch ad-free'),
            ),
            OutlinedButton.icon(
              onPressed: () async {
                final list = await _ytLocal('ytLiked');
                if (list.any((e) => e['videoId'] == _id)) {
                  await setPref(
                      'ytLiked',
                      jsonEncode([
                        for (final e in list)
                          if (e['videoId'] != _id) e
                      ]));
                  if (mounted) setState(() => likedVideo = false);
                } else {
                  await _ytRecord('ytLiked', detail ?? widget.video,
                      cap: 200);
                  if (mounted) setState(() => likedVideo = true);
                }
              },
              icon: Icon(likedVideo
                  ? Icons.thumb_up
                  : Icons.thumb_up_outlined),
              label: Text(likedVideo ? 'Liked' : 'Like'),
            ),
          ]),
          if (streams.length > 1)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Wrap(spacing: 8, children: [
                for (final st in streams)
                  ActionChip(
                    label: Text(st.label),
                    onPressed: playing ? null : () => _play(st),
                  ),
              ]),
            ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: CircleAvatar(
              backgroundImage: _avatar(v).startsWith('http')
                  ? ResizeImage(DiskImage(_avatar(v)), width: 96)
                  : null,
              onBackgroundImageError:
                  _avatar(v).startsWith('http') ? (_, __) {} : null,
              child: _avatar(v).startsWith('http')
                  ? null
                  : const Icon(Icons.person),
            ),
            title: Text(_s(v['author']),
                style: const TextStyle(fontWeight: FontWeight.w700)),
            subtitle: Text('${_count(_n(v['subCount']))} subscribers'),
            onTap: () {
              final id = _s(v['authorId']);
              if (id.isEmpty) return;
              pushOnce(
                  context,
                  MaterialPageRoute(
                      builder: (_) =>
                          YouTubeScreen(channelId: id, title: _s(v['author']))));
            },
          ),
          if (_s(v['description']).isNotEmpty)
            Glass(
              radius: 16,
              padding: const EdgeInsets.all(12),
              child: Text(_s(v['description']),
                  maxLines: 6, overflow: TextOverflow.ellipsis),
            ),
          if (loading) const LinearProgressIndicator(),
          if (related.isNotEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 14, bottom: 6),
              child: Text('Up next',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
            ),
        ],
      );

  @override
  Widget build(BuildContext context) {
    final v = detail ?? widget.video;
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        title: Text(widget.shorts ? 'Shorts' : 'YouTube'),
        actions: [
          IconButton(
            tooltip: 'Open in browser',
            icon: const Icon(Icons.open_in_browser),
            onPressed: () => browse('https://m.youtube.com/watch?v=${Uri.encodeQueryComponent(_id)}'),
          ),
        ],
      ),
      body: NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n.metrics.axis == Axis.vertical &&
              n.metrics.pixels >= n.metrics.maxScrollExtent - 900) {
            _loadMoreComments();
          }
          return false;
        },
        child: ListView.builder(
        addAutomaticKeepAlives: false,
        padding: const EdgeInsets.all(14),
        itemCount: 1 + related.length + 1 + comments.length,
        itemBuilder: (context, i) {
          if (i == 0) return _head(v);
          if (i <= related.length) {
            final r = related[i - 1];
            return ListTile(
              contentPadding: EdgeInsets.zero,
              leading: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: SizedBox(
                  width: 120,
                  height: 68,
                  child: _thumb(r).startsWith('http')
                      ? CachedImage(_thumb(r),
                          fit: BoxFit.cover,
                          cacheWidth: 320,
                          errorBuilder: (_, __, ___) =>
                              const Icon(Icons.smart_display))
                      : const Icon(Icons.smart_display),
                ),
              ),
              title: Text(_s(r['title']),
                  maxLines: 2, overflow: TextOverflow.ellipsis),
              subtitle: Text(
                  '${_s(r['author'])} · ${_count(_n(r['viewCount']))} views',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis),
              onTap: () => pushOnce(
                  context,
                  MaterialPageRoute(
                      builder: (_) =>
                          _VideoPage(video: r, shorts: _isShort(r)))),
            );
          }
          if (i == related.length + 1) {
            return Padding(
              padding: const EdgeInsets.only(top: 14, bottom: 6),
              child: Text(
                  commentsFailed
                      ? tr('Could not load comments')
                      : 'Comments (${comments.length})',
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w800)),
            );
          }
          final c = comments[i - related.length - 2];
          return ListTile(
            contentPadding: EdgeInsets.zero,
            leading: CircleAvatar(
              radius: 16,
              backgroundImage: _avatar(c).startsWith('http')
                  ? ResizeImage(DiskImage(_avatar(c)), width: 96)
                  : null,
              onBackgroundImageError:
                  _avatar(c).startsWith('http') ? (_, __) {} : null,
              child: _avatar(c).startsWith('http')
                  ? null
                  : const Icon(Icons.person, size: 16),
            ),
            title: Text('${_s(c['author'])} · ${_s(c['publishedText'])}',
                style:
                    const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
            subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(_s(c['content'])),
                  if (_n(c['likeCount']) > 0)
                    Text('👍 ${_count(_n(c['likeCount']))}',
                        style: const TextStyle(fontSize: 11)),
                ]),
          );
        },
        ),
      ),
    );
  }
}

/// Drama Rush hooks: the same segment probe and the on-device
/// NewPipe engine the YouTube section already uses, exposed so the
/// Drama player can reject dead links before ExoPlayer sees them.
Future<bool?> probeYtStream(YtStream stream) => _probeStream(stream);

Future<List<YtStream>> nativeYtStreams(String id) async {
  final native = await _nativeYt('ytExtract', id);
  return [
    for (final m in native)
      if (_cleanStreamUrl(_s(m['url'])))
        YtStream(
          _s(m['url']),
          _s(m['label']).isNotEmpty ? _s(m['label']) : 'Auto',
          null,
          _cleanStreamUrl(_s(m['audioUrl'])) ? _s(m['audioUrl']) : null,
        )
  ];
}
