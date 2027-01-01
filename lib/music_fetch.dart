import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'dart:io';
import 'bridge.dart' show getPref, setPref;

/// Music Part 1 foundation (Ruposh 2026-12-31).
/// Source path: YouTube Music via Onair Worker only. No API key,
/// token or Innertube key ever lives in the app; the Worker owns
/// the upstream request and returns small normalised JSON:
/// {songs:[],albums:[],artists:[],playlists:[],continuation}
/// Later parts add home/search/detail/player on this contract.
const musicWorkerBase = 'https://onair-ai.tausif01729.workers.dev/music';

class MusicSong {
  const MusicSong({required this.id, required this.title, this.artist = '',
    this.album = '', this.cover = '', this.durationSec = 0, this.artistId = '',
    this.albumId = ''});
  final String id, title, artist, album, cover, artistId, albumId;
  final int durationSec;
  factory MusicSong.fromJson(Map j) => MusicSong(
      id: '${j['id'] ?? j['videoId'] ?? ''}',
      title: '${j['title'] ?? ''}',
      artist: '${j['artist'] ?? ''}',
      album: '${j['album'] ?? ''}',
      cover: '${j['cover'] ?? j['thumbnail'] ?? ''}',
      durationSec: (j['durationSec'] as num?)?.toInt() ?? 0,
      artistId: '${j['artistId'] ?? ''}',
      albumId: '${j['albumId'] ?? ''}');
  Map<String, Object?> toJson() => {'id': id, 'title': title,
      'artist': artist, 'album': album, 'cover': cover,
      'durationSec': durationSec, 'artistId': artistId, 'albumId': albumId};
}

class MusicCollection {
  const MusicCollection({required this.id, required this.title,
    this.subtitle = '', this.cover = '', this.kind = 'playlist'});
  final String id, title, subtitle, cover, kind; // album|playlist
  factory MusicCollection.fromJson(Map j, String kind) => MusicCollection(
      id: '${j['id'] ?? j['browseId'] ?? ''}',
      title: '${j['title'] ?? ''}',
      subtitle: '${j['subtitle'] ?? j['artist'] ?? ''}',
      cover: '${j['cover'] ?? j['thumbnail'] ?? ''}',
      kind: '${j['kind'] ?? kind}');
  Map<String, Object?> toJson() => {'id': id, 'title': title,
      'subtitle': subtitle, 'cover': cover, 'kind': kind};
}

class MusicArtist {
  const MusicArtist({required this.id, required this.name, this.cover = ''});
  final String id, name, cover;
  factory MusicArtist.fromJson(Map j) => MusicArtist(
      id: '${j['id'] ?? j['browseId'] ?? ''}',
      name: '${j['name'] ?? j['title'] ?? ''}',
      cover: '${j['cover'] ?? j['thumbnail'] ?? ''}');
  Map<String, Object?> toJson() => {'id': id, 'name': name, 'cover': cover};
}

/// One home rail (Part 2): Made for you, Indian Music, mixes…
class MusicSection {
  const MusicSection({required this.title, this.items = const []});
  final String title;
  final List<MusicCollection> items;
}

/// Search top result (Part 3): one big card, any kind.
class MusicTop {
  const MusicTop({required this.kind, required this.id,
    required this.title, this.subtitle = '', this.cover = ''});
  final String kind, id, title, subtitle, cover;
  factory MusicTop.fromJson(Map j) => MusicTop(
      kind: '${j['kind'] ?? 'song'}', id: '${j['id'] ?? ''}',
      title: '${j['title'] ?? ''}',
      subtitle: '${j['subtitle'] ?? j['artist'] ?? ''}',
      cover: '${j['cover'] ?? j['thumbnail'] ?? ''}');
}

/// Playlist/Album/Single detail (Part 4).
class MusicDetail {
  const MusicDetail({required this.id, required this.title,
    this.kind = 'playlist', this.subtitle = '', this.cover = '',
    this.description = '', this.songs = const [],
    this.sections = const [], this.continuation,
    this.artistId = '', this.artistName = ''});
  final String id, title, kind, subtitle, cover, description;
  final List<MusicSong> songs;
  final List<MusicSection> sections; // Featured on / Fans might also like
  final String? continuation;
  final String artistId, artistName;
  bool get isEmpty => title.isEmpty && songs.isEmpty;
}

/// Mood/genre category (Part 10 Browse).
class MusicCategory {
  const MusicCategory({required this.id, required this.title,
    this.params = ''});
  final String id, title, params;
  factory MusicCategory.fromJson(Map j) => MusicCategory(
      id: '${j['id'] ?? ''}', title: '${j['title'] ?? ''}',
      params: '${j['params'] ?? ''}');
}

class MusicPage {
  const MusicPage({this.songs = const [], this.albums = const [],
    this.artists = const [], this.playlists = const [],
    this.videos = const [], this.sections = const [],
    this.categories = const [], this.top, this.continuation});
  final List<MusicSong> songs, videos;
  final List<MusicCollection> albums, playlists;
  final List<MusicArtist> artists;
  final List<MusicSection> sections;
  final List<MusicCategory> categories;
  final MusicTop? top;
  final String? continuation;
  bool get isEmpty => songs.isEmpty && albums.isEmpty &&
      artists.isEmpty && playlists.isEmpty && videos.isEmpty &&
      sections.isEmpty && categories.isEmpty && top == null;
}

/// One prioritised queue: a newer request cancels the older token,
/// so fast tab/search changes never stack stale network work.
class MusicFetch {
  static int _seq = 0;
  static final _mem = <String, (DateTime, MusicPage)>{};
  static const _ttl = Duration(minutes: 20);

  static Future<MusicPage> get(String path,
      {Map<String, String> query = const {}, bool cache = true}) async {
    final uri = Uri.parse('$musicWorkerBase$path')
        .replace(queryParameters: query.isEmpty ? null : query);
    final key = uri.toString();
    if (cache) {
      final hit = _mem[key];
      if (hit != null && DateTime.now().difference(hit.$1) < _ttl) {
        return hit.$2;
      }
      final raw = await getPref('musicCacheV2:$key');
      if (raw != null && raw.isNotEmpty) {
        try {
          final j = jsonDecode(raw) as Map;
          final at = DateTime.fromMillisecondsSinceEpoch(
              (j['at'] as num?)?.toInt() ?? 0);
          if (DateTime.now().difference(at) < _ttl) {
            final page = await compute(_parsePage, '${j['body']}');
            _mem[key] = (at, page);
            return page;
          }
        } catch (_) {/* stale cache never blocks fresh fetch */}
      }
    }
    final my = ++_seq;
    final body = await _httpGet(key);
    if (my != _seq) throw const _Cancelled();
    // Heavy JSON parse off the UI thread: no frame drop.
    final page = await compute(_parsePage, body);
    if (cache && !page.isEmpty) {
      _mem[key] = (DateTime.now(), page);
      unawaited(setPref('musicCacheV2:$key', jsonEncode(
          {'at': DateTime.now().millisecondsSinceEpoch, 'body': body})));
    }
    return page;
  }

  /// Typing suggestions (Part 3), small payload, never cached
  /// to disk. Failure is silent: search itself still works.
  static Future<List<String>> suggest(String q) async {
    if (q.trim().isEmpty) return const [];
    try {
      final uri = Uri.parse('$musicWorkerBase/suggest')
          .replace(queryParameters: {'q': q.trim()});
      final body = await _httpGet(uri.toString());
      final j = jsonDecode(body);
      if (j is! Map) return const [];
      return [for (final e in (j['suggestions'] as List? ?? const []))
        if ('$e'.isNotEmpty) '$e'];
    } catch (_) {
      return const [];
    }
  }

  static Future<MusicDetail> collection(String id, String kind,
      {String? continuation}) async {
    final uri = Uri.parse('$musicWorkerBase/collection').replace(
        queryParameters: {'id': id, 'kind': kind,
          if (continuation != null) 'continuation': continuation});
    final body = await _httpGet(uri.toString());
    return compute(_parseDetail, body);
  }

  static Future<MusicArtistDetail> artist(String id) async {
    final uri = Uri.parse('$musicWorkerBase/artist')
        .replace(queryParameters: {'id': id});
    final body = await _httpGet(uri.toString());
    return compute(_parseArtist, body);
  }

  /// Part 6 playback + Part 11 fallback: Worker resolves the
  /// audio URL (YouTube Music -> YouTube -> Deezer preview;
  /// no key/innertube in app). [preview] true means a 30s
  /// Deezer clip — labelled in UI, never the full song.
  /// Throws when no source gives a direct stream.
  static Future<MusicStream> stream(MusicSong song) async {
    // Direct on-device extraction races the Worker (Ruposh
    // 2027-01-01 build 249: Worker /music/stream 502 — YouTube
    // bot-walls the Worker's datacenter egress, LOGIN_REQUIRED,
    // and Piped/Invidious are dead/403; the phone's own IP is
    // not walled, same direct InnerTube path the YouTube
    // section already plays through). First success wins; the
    // Worker lane still provides the Deezer preview fallback.
    final done = Completer<MusicStream>();
    var pending = 2;
    MusicStream? preview;
    void lane(Future<MusicStream?> f) {
      f.then((v) {
        if (v == null || done.isCompleted) return;
        // A 30s Deezer preview never beats a full song: hold it
        // until both lanes settle without a full stream.
        if (v.preview) { preview ??= v; return; }
        done.complete(v);
      }).catchError((_) {}).whenComplete(() {
        if (--pending == 0 && !done.isCompleted) {
          if (preview != null) {
            done.complete(preview);
          } else {
            done.completeError(const HttpException('no stream'));
          }
        }
      });
    }
    lane(_directStream(song.id));
    lane(_workerStream(song)
        .timeout(const Duration(seconds: 16))
        .then<MusicStream?>((v) => v));
    return done.future.timeout(const Duration(seconds: 20),
        onTimeout: () => throw const HttpException('no stream'));
  }

  static Future<MusicStream?> _directStream(String id) async {
    if (id.isEmpty) return null;
    Map<String, dynamic> client(String name, String version,
            [Map<String, dynamic> extra = const {}]) =>
        {'clientName': name, 'clientVersion': version,
          'hl': 'en', 'gl': 'BD', ...extra};
    final tries = <Future<MusicStream?>>[
      _playerAudio(id, client('VISIONOS', '1.04', {
        'deviceMake': 'Apple', 'deviceModel': 'RealityDevice17,1',
        'osName': 'visionOS', 'osVersion': '26.6.0.23O770',
        'platform': 'MOBILE', 'clientScreen': 'WATCH'}),
        'com.google.visionos.youtube/1.04(RealityDevice17,1; U; CPU visionOS 26_6_0 like Mac OS X; US)',
        '101', '1.04'),
      _playerAudio(id, client('ANDROID_VR', '1.62.20', {
        'deviceMake': 'Oculus', 'deviceModel': 'Quest 3',
        'osName': 'Android', 'osVersion': '12L',
        'androidSdkVersion': 32, 'platform': 'MOBILE'}),
        'com.google.android.apps.youtube.vr.oculus/1.62.20 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip',
        '28', '1.62.20'),
      _playerAudio(id, client('ANDROID', '20.10.38', {
        'osName': 'Android', 'osVersion': '14',
        'androidSdkVersion': 34, 'platform': 'MOBILE'}),
        'com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip',
        '3', '20.10.38'),
      _playerAudio(id, client('IOS', '20.10.4', {
        'deviceMake': 'Apple', 'deviceModel': 'iPhone16,2',
        'osName': 'iPhone', 'osVersion': '18.3.2.22D82',
        'platform': 'MOBILE'}),
        'com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)',
        '5', '20.10.4'),
    ];
    // True first-success race: a hanging client never blocks a
    // client that already answered.
    final done = Completer<MusicStream?>();
    var pending = tries.length;
    for (final t in tries) {
      t.timeout(const Duration(seconds: 12), onTimeout: () => null)
          .then((v) {
        if (v != null && !done.isCompleted) done.complete(v);
      }).catchError((_) {}).whenComplete(() {
        if (--pending == 0 && !done.isCompleted) done.complete(null);
      });
    }
    return done.future;
  }

  static Future<MusicStream?> _playerAudio(String id,
      Map<String, dynamic> client, String ua,
      String clientNameId, String clientVersion) async {
    final http = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await http.postUrl(Uri.parse(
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
      await for (final chunk in res.transform(utf8.decoder)
          .timeout(const Duration(seconds: 10))) {
        bytes += chunk.length;
        if (bytes > 4 * 1024 * 1024) return null;
        buf.write(chunk);
      }
      final dynamic j = jsonDecode(buf.toString());
      if (j is! Map) return null;
      final ps = j['playabilityStatus'];
      if (ps is Map && '${ps['status']}' != 'OK') return null;
      final sd = j['streamingData'];
      if (sd is! Map) return null;
      // Android MediaPlayer cannot play webm/opus, and an
      // unverified googlevideo URL can 403 in the player:
      // candidates are muxed mp4 / m4a / HLS only, each
      // range-probed before it is handed over, so a tap
      // either starts sound or falls to the next lane.
      final cands = <(int, String, String)>[]; // rank,url,mime
      void addRows(Object? rows, bool muxed) {
        if (rows is! List) return;
        for (final f in rows) {
          if (f is! Map) continue;
          final url = '${f['url'] ?? ''}';
          final mime = '${f['mimeType'] ?? ''}'.toLowerCase();
          if (!url.startsWith('https://')) continue;
          if (mime.contains('webm') || mime.contains('opus')) continue;
          final track = f['audioTrack'];
          final disp = track is Map ? '${track['displayName'] ?? ''}' : '';
          final dubbed = disp.isNotEmpty &&
              !disp.toLowerCase().contains('original');
          final br = (f['bitrate'] as num?)?.toInt() ?? 0;
          final rank = (dubbed ? 0 : 1000) +
              (muxed ? 300 - (br ~/ 100000) : 200 + (br ~/ 100000));
          if (muxed ? mime.startsWith('video/mp4')
              : mime.startsWith('audio/mp4')) {
            cands.add((rank, url, mime));
          }
        }
      }
      addRows(sd['formats'], true);
      addRows(sd['adaptiveFormats'], false);
      final hls = '${sd['hlsManifestUrl'] ?? ''}';
      if (hls.startsWith('https://')) {
        cands.add((500, hls, 'application/x-mpegURL'));
      }
      cands.sort((a, b) => b.$1.compareTo(a.$1));
      for (final c in cands.take(4)) {
        if (await _probePlayable(c.$2, ua)) {
          return MusicStream(url: c.$2, source: 'youtube-direct',
              preview: false, mimeType: c.$3,
              headers: {'User-Agent': ua});
        }
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      http.close(force: true);
    }
  }

  /// Range-probe a stream URL: first bytes must answer
  /// 200/206 with a media content type, never an error page.
  static Future<bool> _probePlayable(String url, String ua) async {
    final http = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await http.getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 5));
      req.headers.set('user-agent', ua);
      req.headers.set('range', 'bytes=0-32767');
      final res = await req.close()
          .timeout(const Duration(seconds: 6));
      final ct = res.headers.contentType?.mimeType ?? '';
      final ok = (res.statusCode == 200 || res.statusCode == 206) &&
          (ct.startsWith('audio/mp4') || ct.startsWith('video/mp4') ||
              ct.contains('mpegurl') || ct == 'audio/mpeg');
      await res.drain<void>().timeout(const Duration(seconds: 3),
          onTimeout: () {});
      return ok;
    } catch (_) {
      return false;
    } finally {
      http.close(force: true);
    }
  }

  static Future<MusicStream> _workerStream(MusicSong song) async {
    final uri = Uri.parse('$musicWorkerBase/stream').replace(
        queryParameters: {'id': song.id,
          if (song.title.isNotEmpty) 'title': song.title,
          if (song.artist.isNotEmpty) 'artist': song.artist,
          if (song.durationSec > 0)
            'duration': '${song.durationSec}'});
    final body = await _httpGet(uri.toString());
    final j = jsonDecode(body);
    if (j is! Map || '${j['url'] ?? ''}'.isEmpty) {
      throw const HttpException('no stream');
    }
    final mime = '${j['mimeType'] ?? ''}'.toLowerCase();
    if (mime.contains('webm') || mime.contains('opus') ||
        mime.contains('ogg')) {
      throw const HttpException('unplayable mime');
    }
    final headers = {
        for (final e in ((j['headers'] as Map?) ?? const {}).entries)
          '${e.key}': '${e.value}',
      };
    if (j['preview'] != true &&
        !await _probePlayable('${j['url']}',
            headers['User-Agent'] ?? 'Mozilla/5.0')) {
      throw const HttpException('stream probe failed');
    }
    return MusicStream(
      url: '${j['url']}',
      source: '${j['source'] ?? 'youtube-music'}',
      preview: j['preview'] == true,
      mimeType: '${j['mimeType'] ?? ''}',
      headers: headers,
    );
  }

  /// Part 7 Autoplay/radio seed: related songs for [id] from
  /// the Worker /music/next route. Empty on any failure.
  static Future<List<MusicSong>> related(String id) async {
    final uri = Uri.parse('$musicWorkerBase/next')
        .replace(queryParameters: {'id': id});
    final body = await _httpGet(uri.toString());
    final page = await compute(_parsePage, body);
    return page.songs;
  }

  /// Part 8 lyrics (LRCLIB via Worker): synced lines + plain
  /// fallback, cached per song on device.
  static Future<MusicLyrics> lyrics(MusicSong s) async {
    final key = 'musicLyricsV2:${s.id}';
    try {
      final raw = await getPref(key);
      if (raw != null && raw.isNotEmpty) {
        return MusicLyrics.fromJson(jsonDecode(raw) as Map);
      }
    } catch (_) {}
    final uri = Uri.parse('$musicWorkerBase/lyrics').replace(
        queryParameters: {'title': s.title, 'artist': s.artist,
          if (s.album.isNotEmpty) 'album': s.album,
          if (s.durationSec > 0) 'duration': '${s.durationSec}'});
    final body = await _httpGet(uri.toString());
    final lyrics = MusicLyrics.fromJson(jsonDecode(body) as Map);
    if (!lyrics.isEmpty) unawaited(setPref(key, body));
    return lyrics;
  }

  /// Part 8 radio station seeded by a song.
  static Future<({String title, List<MusicSong> songs})>
      radio(String id) async {
    final uri = Uri.parse('$musicWorkerBase/radio')
        .replace(queryParameters: {'id': id});
    final body = await _httpGet(uri.toString());
    final j = jsonDecode(body) as Map;
    final page = await compute(_parsePage, body);
    return (title: '${j['title'] ?? 'Radio'}', songs: page.songs);
  }

  static Future<bool> health() async {
    try {
      final p = await get('/home', cache: false)
          .timeout(const Duration(seconds: 12));
      return !p.isEmpty;
    } catch (_) {
      return false;
    }
  }
}

class _Cancelled implements Exception { const _Cancelled(); }

MusicPage _parsePage(String body) {
  final j = jsonDecode(body);
  if (j is! Map) return const MusicPage();
  List<Map> rows(String k) => [
        for (final e in (j[k] as List? ?? const []))
          if (e is Map) e
      ];
  return MusicPage(
    songs: [for (final e in rows('songs')) MusicSong.fromJson(e)],
    albums: [for (final e in rows('albums'))
      MusicCollection.fromJson(e, 'album')],
    playlists: [for (final e in rows('playlists'))
      MusicCollection.fromJson(e, 'playlist')],
    artists: [for (final e in rows('artists')) MusicArtist.fromJson(e)],
    videos: [for (final e in rows('videos')) MusicSong.fromJson(e)],
    top: j['top'] is Map ? MusicTop.fromJson(j['top'] as Map) : null,
    sections: [
      for (final s in rows('sections'))
        if ('${s['title'] ?? ''}'.isNotEmpty)
          MusicSection(title: '${s['title']}', items: [
            for (final e in (s['items'] as List? ?? const []))
              if (e is Map) MusicCollection.fromJson(e, 'playlist'),
          ]),
    ],
    categories: [for (final e in rows('categories'))
      if ('${e['title'] ?? ''}'.isNotEmpty)
        MusicCategory.fromJson(e)],
    continuation: j['continuation']?.toString(),
  );
}

Future<String> _httpGet(String url) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
  try {
    final req = await client.getUrl(Uri.parse(url))
        .timeout(const Duration(seconds: 12));
    final res = await req.close().timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) throw HttpException('${res.statusCode}');
    return await res.transform(utf8.decoder).join()
        .timeout(const Duration(seconds: 15));
  } finally {
    client.close(force: true);
  }
}

MusicDetail _parseDetail(String body) {
  final j = jsonDecode(body);
  if (j is! Map) return const MusicDetail(id: '', title: '');
  List<Map> rows(String k) => [
        for (final e in (j[k] as List? ?? const []))
          if (e is Map) e
      ];
  return MusicDetail(
    id: '${j['id'] ?? ''}', title: '${j['title'] ?? ''}',
    kind: '${j['kind'] ?? 'playlist'}',
    subtitle: '${j['subtitle'] ?? ''}',
    cover: '${j['cover'] ?? ''}',
    description: '${j['description'] ?? ''}',
    songs: [for (final e in rows('songs')) MusicSong.fromJson(e)],
    sections: [
      for (final s in rows('sections'))
        if ('${s['title'] ?? ''}'.isNotEmpty)
          MusicSection(title: '${s['title']}', items: [
            for (final e in (s['items'] as List? ?? const []))
              if (e is Map) MusicCollection.fromJson(e, 'playlist'),
          ]),
    ],
    continuation: j['continuation']?.toString(),
    artistId: '${j['artistId'] ?? ''}',
    artistName: '${j['artistName'] ?? ''}',
  );
}


/// Artist detail (Part 5).
class MusicArtistDetail {
  const MusicArtistDetail({required this.id, required this.name,
    this.cover = '', this.subtitle = '', this.description = '',
    this.popular = const [], this.sections = const [],
    this.allSongsId = ''});
  final String id, name, cover, subtitle, description, allSongsId;
  final List<MusicSong> popular;
  final List<MusicSection> sections; // Releases/Videos/Playlists/Fans
  bool get isEmpty => name.isEmpty && popular.isEmpty && sections.isEmpty;
}

MusicArtistDetail _parseArtist(String body) {
  final j = jsonDecode(body);
  if (j is! Map) return const MusicArtistDetail(id: '', name: '');
  List<Map> rows(String k) => [
        for (final e in (j[k] as List? ?? const []))
          if (e is Map) e
      ];
  return MusicArtistDetail(
    id: '${j['id'] ?? ''}', name: '${j['name'] ?? ''}',
    cover: '${j['cover'] ?? ''}',
    subtitle: '${j['subtitle'] ?? ''}',
    description: '${j['description'] ?? ''}',
    allSongsId: '${j['allSongsId'] ?? ''}',
    popular: [for (final e in rows('popular')) MusicSong.fromJson(e)],
    sections: [
      for (final s in rows('sections'))
        if ('${s['title'] ?? ''}'.isNotEmpty)
          MusicSection(title: '${s['title']}', items: [
            for (final e in (s['items'] as List? ?? const []))
              if (e is Map) MusicCollection.fromJson(e, 'playlist'),
          ]),
    ],
  );
}


/// Synced/plain lyrics (Part 8, LRCLIB).
class MusicLyrics {
  const MusicLyrics({this.synced = const [], this.plain = '',
    this.instrumental = false});
  final List<({double t, String text})> synced;
  final String plain;
  final bool instrumental;
  bool get isEmpty => synced.isEmpty && plain.trim().isEmpty;
  factory MusicLyrics.fromJson(Map j) => MusicLyrics(
      synced: [for (final e in (j['synced'] as List? ?? const []))
        if (e is Map)
          (t: (e['t'] as num?)?.toDouble() ?? 0,
           text: '${e['text'] ?? ''}')],
      plain: '${j['plain'] ?? ''}',
      instrumental: j['instrumental'] == true);
}


/// Resolved audio (Part 11): which fallback source won and
/// whether it is only a 30-second preview.
class MusicStream {
  const MusicStream({required this.url, this.source = '',
    this.preview = false, this.mimeType = '',
    this.headers = const {}});
  final String url, source, mimeType;
  final bool preview;
  final Map<String, String> headers;
  String get ext => mimeType.contains('mpeg') || preview ? 'mp3'
      : mimeType.contains('webm') ? 'webm' : 'm4a';
}
