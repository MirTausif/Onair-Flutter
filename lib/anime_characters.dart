// Anime character details for Onair (staged 2026-12-28, NO PUSH).
// Source order (research: ../REPORT.md):
//   1. AniList GraphQL — free, no key for public reads, richest
//      character fields (bio/image/age/gender/blood/DOB/favourites,
//      appearances with role, voice actors per language on the
//      media edge). Rate limit: docs 90/min, currently degraded
//      30/min — this client self-throttles and caches.
//   2. Tenrai (Tenrai-v4 schema, unofficial MyAnimeList)
//      via the Onair Worker /tenrai proxy — no key in app,
//      app never calls Tenrai directly. /characters/{id}/full gives bio, kanji,
//      nicknames, favourites, animeography, mangaography and
//      multi-language voices in one call. Fallback when AniList
//      is blocked/429 (VM egress was 403; phone route unproven).
//   3. Kitsu JSON:API — free, no auth for public GET, live-proven
//      200 from VM 2026-12-28. Thinner bio, malId cross-link.
// No API key in app. Adult appearances are dropped unless
// allowAdult (caller passes the 18+ gate state; fail-closed).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

class AnimeVoiceActor {
  const AnimeVoiceActor(
      {required this.name, this.nativeName, this.image, this.language});
  final String name;
  final String? nativeName;
  final String? image;
  final String? language;
}

class AnimeAppearance {
  const AnimeAppearance(
      {required this.title,
      this.role,
      this.type,
      this.cover,
      this.anilistId,
      this.malId,
      this.isAdult = false});
  final String title;
  final String? role; // MAIN / SUPPORTING / BACKGROUND
  final String? type; // ANIME / MANGA
  final String? cover;
  final int? anilistId;
  final int? malId;
  final bool isAdult;
}

class AnimeCharacter {
  const AnimeCharacter({
    required this.source, // anilist | tenrai | kitsu
    required this.id,
    required this.name,
    this.nativeName,
    this.aliases = const <String>[],
    this.image,
    this.description,
    this.gender,
    this.age,
    this.bloodType,
    this.dateOfBirth,
    this.favourites,
    this.siteUrl,
    this.malId,
    this.role,
    this.appearances = const <AnimeAppearance>[],
    this.voiceActors = const <AnimeVoiceActor>[],
  });
  final String source;
  final String id;
  final String name;
  final String? nativeName;
  final List<String> aliases;
  final String? image;
  final String? description;
  final String? gender;
  final String? age;
  final String? bloodType;
  final String? dateOfBirth;
  final int? favourites;
  final String? siteUrl;
  final int? malId;
  final String? role;
  final List<AnimeAppearance> appearances;
  final List<AnimeVoiceActor> voiceActors;

  AnimeCharacter copyWith(
          {List<AnimeAppearance>? appearances,
          List<AnimeVoiceActor>? voiceActors,
          String? description}) =>
      AnimeCharacter(
        source: source,
        id: id,
        name: name,
        nativeName: nativeName,
        aliases: aliases,
        image: image,
        description: description ?? this.description,
        gender: gender,
        age: age,
        bloodType: bloodType,
        dateOfBirth: dateOfBirth,
        favourites: favourites,
        siteUrl: siteUrl,
        malId: malId,
        role: role,
        appearances: appearances ?? this.appearances,
        voiceActors: voiceActors ?? this.voiceActors,
      );
}

String _cleanBio(String? raw) {
  if (raw == null) return '';
  var s = raw
      .replaceAll(RegExp(r'~!.*? !~', dotAll: true), '')
      .replaceAll(RegExp(r'<[^>]+>'), ' ')
      .replaceAll(RegExp(r'\[([^\]]+)\]\([^)]+\)'), r'$1')
      .replaceAll('__', '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  return s;
}

/// Tenrai through the Onair Worker only (API not direct in app).
const String _tenraiBase =
    'https://onair-ai.tausif01729.workers.dev/tenrai';

class AnimeCharacterService {
  AnimeCharacterService({this.allowAdult = false});
  final bool allowAdult;
  static final Map<String, Object?> _cache = <String, Object?>{};
  static final Map<String, Future<List<AnimeCharacter>>> _inflight =
      <String, Future<List<AnimeCharacter>>>{};
  static DateTime _lastAniList = DateTime.fromMillisecondsSinceEpoch(0);
  static DateTime _lastTenrai = DateTime.fromMillisecondsSinceEpoch(0);

  Future<void> _throttle(bool anilist) async {
    // Reserve the slot BEFORE waiting: rail + SEE ALL + profile
    // firing together used to compute the same gap, all wake at
    // once and stampede AniList into 429/403 (blank SEE ALL,
    // phone 2026-12-29). Now each caller queues behind the last.
    final Duration minGap =
        Duration(milliseconds: anilist ? 2100 : 1100);
    final DateTime now = DateTime.now();
    final DateTime last = anilist ? _lastAniList : _lastTenrai;
    final DateTime slot =
        last.add(minGap).isAfter(now) ? last.add(minGap) : now;
    if (anilist) {
      _lastAniList = slot;
    } else {
      _lastTenrai = slot;
    }
    final Duration wait = slot.difference(now);
    if (wait > Duration.zero) await Future<void>.delayed(wait);
  }

  Future<Object?> _json(String url,
      {Object? postBody,
      String accept = 'application/json',
      int timeoutSec = 9}) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6);
    try {
      // ONE deadline for the whole exchange (open + headers +
      // body). The old code timed each stage separately, so a
      // slow lane could hold the page 2x its budget (Tenrai
      // 22+22s) while a finished fallback waited behind it.
      return await () async {
        final req = postBody == null
            ? await client.getUrl(Uri.parse(url))
            : await client.postUrl(Uri.parse(url));
        req.headers.set(HttpHeaders.acceptHeader, accept);
        req.headers.set(HttpHeaders.userAgentHeader, 'Onair/1.0');
        if (postBody != null) {
          req.headers.contentType = ContentType.json;
          req.write(jsonEncode(postBody));
        }
        final resp = await req.close();
        final body = await resp.transform(utf8.decoder).join();
        if (resp.statusCode != 200) return null;
        return jsonDecode(body);
      }()
          .timeout(Duration(seconds: timeoutSec));
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  // ---- AniList ----------------------------------------------------
  static const String _charFields =
      'id name{full native alternative} image{large} description '
      'gender age bloodType dateOfBirth{year month day} favourites siteUrl idMal';

  AnimeCharacter _fromAniList(Map<String, dynamic> c,
      {String? role, List<AnimeVoiceActor> vas = const <AnimeVoiceActor>[]}) {
    final name = (c['name'] as Map?) ?? const {};
    final dob = (c['dateOfBirth'] as Map?) ?? const {};
    final apps = <AnimeAppearance>[];
    final media = c['media'] as Map?;
    for (final e in ((media?['edges'] as List?) ?? const [])) {
      final edge = e as Map;
      final node = (edge['node'] as Map?) ?? const {};
      final adult = node['isAdult'] == true;
      if (adult && !allowAdult) continue;
      final title = (node['title'] as Map?) ?? const {};
      apps.add(AnimeAppearance(
        title: (title['english'] ?? title['romaji'] ?? '').toString(),
        role: edge['characterRole']?.toString(),
        type: node['type']?.toString(),
        cover: ((node['coverImage'] as Map?)?['large'])?.toString(),
        anilistId: node['id'] as int?,
        malId: node['idMal'] as int?,
        isAdult: adult,
      ));
    }
    return AnimeCharacter(
      source: 'anilist',
      id: '${c['id']}',
      name: (name['full'] ?? '').toString(),
      nativeName: name['native']?.toString(),
      aliases: ((name['alternative'] as List?) ?? const [])
          .map((e) => e.toString())
          .toList(),
      image: ((c['image'] as Map?)?['large'])?.toString(),
      description: _cleanBio(c['description']?.toString()),
      gender: c['gender']?.toString(),
      age: c['age']?.toString(),
      bloodType: c['bloodType']?.toString(),
      dateOfBirth: dob['month'] == null
          ? null
          : '${dob['day'] ?? ''}/${dob['month']}/${dob['year'] ?? ''}',
      favourites: c['favourites'] as int?,
      siteUrl: c['siteUrl']?.toString(),
      malId: c['idMal'] as int?,
      role: role,
      appearances: apps,
      voiceActors: vas,
    );
  }

  Future<List<AnimeCharacter>> _aniListSearch(String q, int limit,
      {int page = 1}) async {
    await _throttle(true);
    final data = await _json('https://graphql.anilist.co', postBody: {
      'query':
          'query(\$s:String,\$n:Int,\$p:Int){Page(page:\$p,perPage:\$n){characters(search:\$s,'
              'sort:FAVOURITES_DESC){$_charFields '
              'media(perPage:8,sort:POPULARITY_DESC){edges{characterRole '
              'node{id idMal type isAdult title{romaji english} '
              'coverImage{large}}}}}}}',
      'variables': {'s': q, 'n': limit, 'p': page},
    });
    final list =
        (((data as Map?)?['data'] as Map?)?['Page'] as Map?)?['characters'];
    if (list is! List) return const [];
    return list
        .whereType<Map>()
        .map((c) => _fromAniList(c.cast<String, dynamic>()))
        .where((c) => c.name.trim().length > 1)
        .toList();
  }

  /// Characters of one anime/manga title, with Japanese VA.
  Future<List<AnimeCharacter>> _aniListForTitle(String title,
      {required bool manga, int limit = 24}) async {
    await _throttle(true);
    final data = await _json('https://graphql.anilist.co', postBody: {
      'query': 'query(\$s:String,\$t:MediaType,\$a:Boolean){'
          'Media(search:\$s,type:\$t,isAdult:\$a){id characters(perPage:$limit,'
          'sort:[ROLE,FAVOURITES_DESC]){edges{role node{$_charFields} '
          'voiceActors(language:JAPANESE){name{full native} image{large} '
          'languageV2}}}}}',
      'variables': {
        's': title,
        't': manga ? 'MANGA' : 'ANIME',
        'a': allowAdult ? null : false,
      },
    });
    final edges = (((data as Map?)?['data'] as Map?)?['Media']
        as Map?)?['characters']?['edges'];
    if (edges is! List) return const [];
    return edges.whereType<Map>().map((e) {
      final vas = ((e['voiceActors'] as List?) ?? const [])
          .whereType<Map>()
          .map((v) => AnimeVoiceActor(
                name: ((v['name'] as Map?)?['full'] ?? '').toString(),
                nativeName: ((v['name'] as Map?)?['native'])?.toString(),
                image: ((v['image'] as Map?)?['large'])?.toString(),
                language: v['languageV2']?.toString() ?? 'Japanese',
              ))
          .toList();
      return _fromAniList((e['node'] as Map).cast<String, dynamic>(),
          role: e['role']?.toString(), vas: vas);
    }).toList();
  }

  // ---- Tenrai (MyAnimeList) ---------------------------------------
  AnimeCharacter _fromTenrai(Map<String, dynamic> c) {
    AnimeAppearance app(Map e, String type) {
      final m = (e[type.toLowerCase()] as Map?) ?? const {};
      return AnimeAppearance(
        title: (m['title'] ?? '').toString(),
        role: e['role']?.toString(),
        type: type,
        cover: (((m['images'] as Map?)?['jpg'] as Map?)?['image_url'])
            ?.toString(),
        malId: m['mal_id'] as int?,
      );
    }

    return AnimeCharacter(
      source: 'tenrai',
      id: '${c['mal_id']}',
      name: (c['name'] ?? '').toString(),
      nativeName: c['name_kanji']?.toString(),
      aliases: ((c['nicknames'] as List?) ?? const [])
          .map((e) => e.toString())
          .toList(),
      image: (((c['images'] as Map?)?['jpg'] as Map?)?['image_url'])
          ?.toString(),
      description: _cleanBio(c['about']?.toString()),
      favourites: c['favorites'] as int?,
      siteUrl: c['url']?.toString(),
      malId: c['mal_id'] as int?,
      appearances: <AnimeAppearance>[
        ...((c['anime'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => app(e, 'ANIME')),
        ...((c['manga'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => app(e, 'MANGA')),
      ],
      voiceActors: ((c['voices'] as List?) ?? const [])
          .whereType<Map>()
          .map((v) => AnimeVoiceActor(
                name: ((v['person'] as Map?)?['name'] ?? '').toString(),
                image: ((((v['person'] as Map?)?['images'] as Map?)?['jpg']
                        as Map?)?['image_url'])
                    ?.toString(),
                language: v['language']?.toString(),
              ))
          .toList(),
    );
  }

  Future<List<AnimeCharacter>> _tenraiSearch(String q, int limit,
      {int page = 1}) async {
    await _throttle(false);
    // Tenrai live-measured 6-14s; 9s budget killed the lane.
    final data = await _json(
        '$_tenraiBase/characters?q=${Uri.encodeQueryComponent(q)}'
        '&limit=$limit&page=$page&order_by=favorites&sort=desc'
        '${allowAdult ? '' : '&sfw=true'}',
        timeoutSec: 16);
    final list = (data as Map?)?['data'];
    if (list is! List) return const [];
    return list
        .whereType<Map>()
        .map((c) => _fromTenrai(c.cast<String, dynamic>()))
        .where((c) => c.name.trim().length > 1)
        .toList();
  }

  /// Full Tenrai record (bio + animeography + mangaography + voices).
  Future<AnimeCharacter?> tenraiFull(int malId) async {
    await _throttle(false);
    final data = await _json(
        '$_tenraiBase/characters/$malId/full${allowAdult ? '' : '?sfw=true'}',
        timeoutSec: 16);
    final c = (data as Map?)?['data'];
    return c is Map ? _fromTenrai(c.cast<String, dynamic>()) : null;
  }

  // ---- Kitsu ------------------------------------------------------
  Future<List<AnimeCharacter>> _kitsuSearch(String q, int limit,
      {int page = 1}) async {
    // Kitsu hard-caps page[limit] at 20 and 400s above it.
    // SEE ALL/search ask 24, so this lane was DEAD exactly on
    // the browse page while the rail (18) worked (live-proven
    // 2026-12-29: limit=24 -> 400 "Limit exceeds maximum page
    // size of 20"). Fetch 20 + the remainder, no rows skipped.
    if (limit > 20) {
      final int base = (page - 1) * limit;
      final List<List<AnimeCharacter>> parts =
          await Future.wait(<Future<List<AnimeCharacter>>>[
        _kitsuPage(q, 20, base),
        _kitsuPage(q, limit - 20, base + 20),
      ]);
      return <AnimeCharacter>[...parts[0], ...parts[1]];
    }
    return _kitsuPage(q, limit, (page - 1) * limit);
  }

  /// Kitsu has no favourites sort and filter[name]=a returns
  /// rows literally named "A" (dropped by the 1-char guard), so
  /// the old popular fallback always came back empty. Plain
  /// browse is the honest last resort: real rows, paged.
  Future<List<AnimeCharacter>> _kitsuBrowse(int limit,
      {int page = 1}) async {
    if (limit > 20) {
      final int base = (page - 1) * limit;
      final List<List<AnimeCharacter>> parts =
          await Future.wait(<Future<List<AnimeCharacter>>>[
        _kitsuPage(null, 20, base),
        _kitsuPage(null, limit - 20, base + 20),
      ]);
      return <AnimeCharacter>[...parts[0], ...parts[1]];
    }
    return _kitsuPage(null, limit, (page - 1) * limit);
  }

  Future<List<AnimeCharacter>> _kitsuPage(
      String? q, int limit, int offset) async {
    final data = await _json(
        'https://kitsu.io/api/edge/characters'
        '?${q == null ? '' : 'filter[name]=${Uri.encodeQueryComponent(q)}&'}'
        'page[limit]=$limit&page[offset]=$offset',
        accept: 'application/vnd.api+json');
    final list = (data as Map?)?['data'];
    if (list is! List) return const [];
    return list.whereType<Map>().map((row) {
      final a = (row['attributes'] as Map?) ?? const {};
      final img = a['image'] as Map?;
      // Kitsu canonicalName is often absent; names.en / otherNames
      // carry the real name. A 1-char name ('A' bug on phone) is
      // never a real character name — fall through, then drop.
      final Map names = (a['names'] as Map?) ?? const {};
      final List<String> others = ((a['otherNames'] as List?) ?? const [])
          .map((e) => e.toString().trim())
          .where((String e) => e.length > 1)
          .toList();
      String nm = (a['canonicalName'] ?? '').toString().trim();
      if (nm.length < 2) nm = (names['en'] ?? '').toString().trim();
      if (nm.length < 2 && others.isNotEmpty) nm = others.first;
      return AnimeCharacter(
        source: 'kitsu',
        id: '${row['id']}',
        name: nm,
        nativeName: ((a['names'] as Map?)?['ja_jp'])?.toString(),
        aliases: others,
        image: (img?['original'] ?? img?['medium'])?.toString(),
        description: _cleanBio(a['description']?.toString()),
        siteUrl: 'https://kitsu.io/characters/${a['slug'] ?? row['id']}',
      );
    }).where((c) => c.name.trim().length > 1).toList();
  }

  // ---- Public API: AniList -> Tenrai -> Kitsu, cached -------------
  /// AniList/Tenrai/Kitsu in parallel, priority order wins —
  /// but return as soon as the highest-priority lane that can
  /// still win answers. The old Future.wait gated on the
  /// SLOWEST lane: Tenrai 6-14s / Kitsu stall held the page
  /// blank even when AniList had already answered (phone
  /// 2026-12-29). Fallback lanes also start delayed, so a fast
  /// AniList win never burns Tenrai quota on the shared Worker
  /// egress IP at all.
  Future<List<AnimeCharacter>> _race(
      List<Future<List<AnimeCharacter>> Function()> lanes) async {
    // Priority order still wins, but only within a grace window:
    // the old code awaited lane 0 to the end, so a slow/blocked
    // AniList held a FINISHED Tenrai answer hostage and SEE ALL
    // sat blank (phone 2026-12-29). Now a finished lower lane
    // waits at most 1.5s for a higher lane, then seats.
    bool won = false;
    final List<Future<List<AnimeCharacter>>> started =
        <Future<List<AnimeCharacter>>>[
      for (int i = 0; i < lanes.length; i++)
        () async {
          if (i > 0) {
            await Future<void>.delayed(Duration(milliseconds: 400 * i));
            if (won) return const <AnimeCharacter>[];
          }
          try {
            return await lanes[i]();
          } catch (_) {
            return const <AnimeCharacter>[];
          }
        }(),
    ];
    final List<List<AnimeCharacter>?> done =
        List<List<AnimeCharacter>?>.filled(lanes.length, null);
    for (int i = 0; i < started.length; i++) {
      final int idx = i;
      started[idx].then((List<AnimeCharacter> rows) {
        done[idx] = rows;
      });
    }
    while (true) {
      // Highest-priority finished non-empty lane wins outright.
      for (int i = 0; i < done.length; i++) {
        final List<AnimeCharacter>? rows = done[i];
        if (rows != null && rows.isNotEmpty) {
          final bool higherPending = done
              .take(i)
              .any((List<AnimeCharacter>? r) => r == null);
          if (!higherPending) {
            won = true;
            return rows;
          }
          // Give higher lanes a short grace, then seat this.
          await Future<void>.delayed(
              const Duration(milliseconds: 1500));
          for (int j = 0; j < i; j++) {
            final List<AnimeCharacter>? hi = done[j];
            if (hi != null && hi.isNotEmpty) {
              won = true;
              return hi;
            }
          }
          won = true;
          return rows;
        }
      }
      if (done.every((List<AnimeCharacter>? r) => r != null)) {
        return const <AnimeCharacter>[];
      }
      // Wait for the next lane to finish, then re-check.
      final Completer<void> next = Completer<void>();
      for (int i = 0; i < started.length; i++) {
        if (done[i] == null) {
          started[i].then((_) {
            if (!next.isCompleted) next.complete();
          });
        }
      }
      await next.future;
    }
  }

  Future<List<AnimeCharacter>> searchCharacters(String query,
      {int limit = 12, int page = 1}) {
    final key = 's:${query.toLowerCase()}:$page:$limit:$allowAdult';
    final hit = _cache[key];
    if (hit is List<AnimeCharacter>) return Future.value(hit);
    return _inflight.putIfAbsent(key, () async {
      try {
        final out = await _race(<Future<List<AnimeCharacter>> Function()>[
          () => _aniListSearch(query, limit, page: page),
          () => _tenraiSearch(query, limit, page: page),
          () => _kitsuSearch(query, limit, page: page),
        ]);
        if (out.isNotEmpty) _cache[key] = out;
        return out;
      } finally {
        _inflight.remove(key);
      }
    });
  }

  Future<List<AnimeCharacter>> charactersForTitle(String title,
      {bool manga = false, int limit = 24}) async {
    final key = 't:${title.toLowerCase()}:$manga:$allowAdult';
    final hit = _cache[key];
    if (hit is List<AnimeCharacter>) return hit;
    var out = await _aniListForTitle(title, manga: manga, limit: limit);
    if (out.isEmpty) {
      // Tenrai needs a MAL id: search the title, then /characters.
      await _throttle(false);
      final kind = manga ? 'manga' : 'anime';
      final found = await _json(
          '$_tenraiBase/$kind'
          '?q=${Uri.encodeQueryComponent(title)}&limit=5${allowAdult ? '' : '&sfw=true'}',
          timeoutSec: 16);
      final rows = (found as Map?)?['data'];
      // Exact-title identity first: q=Naruto must not seat
      // Shippuden's cast (same guard as AnimeSalt, 2026-12-29).
      int? malId;
      if (rows is List && rows.isNotEmpty) {
        final String want = title.trim().toLowerCase();
        for (final r in rows.whereType<Map>()) {
          if ((r['title'] ?? '').toString().trim().toLowerCase() ==
                  want ||
              (r['title_english'] ?? '').toString().trim().toLowerCase() ==
                  want) {
            malId = r['mal_id'] as int?;
            break;
          }
        }
        malId ??= (rows.first as Map)['mal_id'] as int?;
      }
      if (malId is int) {
        await _throttle(false);
        final data = await _json(
            '$_tenraiBase/$kind/$malId/characters'
            '${allowAdult ? '' : '?sfw=true'}',
            timeoutSec: 16);
        final list = (data as Map?)?['data'];
        if (list is List) {
          out = list.whereType<Map>().map((e) {
            final base =
                _fromTenrai((e['character'] as Map).cast<String, dynamic>());
            return AnimeCharacter(
              source: base.source,
              id: base.id,
              name: base.name,
              nativeName: base.nativeName,
              image: base.image,
              malId: base.malId,
              role: e['role']?.toString(),
              voiceActors: ((e['voice_actors'] as List?) ?? const [])
                  .whereType<Map>()
                  .map((v) => AnimeVoiceActor(
                        name:
                            ((v['person'] as Map?)?['name'] ?? '').toString(),
                        image: ((((v['person'] as Map?)?['images'] as Map?)
                                ?['jpg'] as Map?)?['image_url'])
                            ?.toString(),
                        language: v['language']?.toString(),
                      ))
                  .toList(),
            );
          }).take(limit).toList();
        }
      }
    }
    if (out.isNotEmpty) _cache[key] = out;
    return out;
  }

  // ---- Popular / browse (Characters section) ----------------------
  /// Most-favourited characters, paged. AniList FAVOURITES_DESC ->
  /// Tenrai /top/characters -> Kitsu favourites sort. Adult
  /// appearances are dropped unless allowAdult; a character whose
  /// every appearance was adult-dropped does not seat (fail-closed).
  Future<List<AnimeCharacter>> popularCharacters(
      {int page = 1, int limit = 24}) {
    // limit in key: home rail (18) must not poison browse (24)
    // cache and kill load-more (rows.length < 24).
    final key = 'pop:$page:$limit:$allowAdult';
    final hit = _cache[key];
    if (hit is List<AnimeCharacter>) return Future.value(hit);
    return _inflight.putIfAbsent(key, () async {
      try {
        Future<List<AnimeCharacter>> anilist() async {
          await _throttle(true);
          final data =
              await _json('https://graphql.anilist.co', postBody: {
            'query': 'query(\$p:Int,\$n:Int){Page(page:\$p,perPage:\$n){'
                'characters(sort:FAVOURITES_DESC){$_charFields '
                'media(perPage:8,sort:POPULARITY_DESC){edges{characterRole '
                'node{id idMal type isAdult title{romaji english} '
                'coverImage{large}}}}}}}',
            'variables': {'p': page, 'n': limit},
          });
          final list = (((data as Map?)?['data'] as Map?)?['Page']
              as Map?)?['characters'];
          if (list is! List) return const <AnimeCharacter>[];
          return list
              .whereType<Map>()
              .map((c) => _fromAniList(c.cast<String, dynamic>()))
              .where((c) => c.name.trim().length > 1)
              .toList();
        }

        Future<List<AnimeCharacter>> tenrai() async {
          await _throttle(false);
          final top = await _json(
              '$_tenraiBase/top/characters?page=$page&limit=$limit'
              '${allowAdult ? '' : '&sfw=true'}',
              timeoutSec: 16);
          final rows = (top as Map?)?['data'];
          if (rows is! List) return const <AnimeCharacter>[];
          return rows
              .whereType<Map>()
              .map((c) => _fromTenrai(c.cast<String, dynamic>()))
              .where((c) => c.name.trim().length > 1)
              .toList();
        }

        var out = await _race(<Future<List<AnimeCharacter>> Function()>[
          anilist,
          tenrai,
          // Kitsu has no favourites sort; plain browse,
          // offset-paged so load-more keeps going. Real rows only.
          () => _kitsuBrowse(limit, page: page),
        ]);
        if (!allowAdult) {
          out = out
              .where((c) =>
                  c.appearances.isEmpty ||
                  c.appearances.any((a) => !a.isAdult))
              .toList();
        }
        if (out.isNotEmpty) _cache[key] = out;
        return out;
      } finally {
        _inflight.remove(key);
      }
    });
  }

  /// Enrich one character for the profile page: AniList by id
  /// (media + Japanese VA per appearance), else Tenrai /full by
  /// MAL id, else the row as-is. Never invents fields.
  Future<AnimeCharacter> fullCharacter(AnimeCharacter c) async {
    final key = 'full:${c.source}:${c.id}:$allowAdult';
    final hit = _cache[key];
    if (hit is AnimeCharacter) return hit;
    AnimeCharacter out = c;
    if (c.source == 'anilist' && int.tryParse(c.id) != null) {
      await _throttle(true);
      final data = await _json('https://graphql.anilist.co', postBody: {
        'query': 'query(\$id:Int){Character(id:\$id){$_charFields '
            'media(perPage:25,sort:POPULARITY_DESC){edges{characterRole '
            'node{id idMal type isAdult title{romaji english} '
            'coverImage{large}} '
            'voiceActors(language:JAPANESE){name{full native} '
            'image{large} languageV2}}}}}',
        'variables': {'id': int.parse(c.id)},
      });
      final node = ((data as Map?)?['data'] as Map?)?['Character'];
      if (node is Map) {
        final vas = <AnimeVoiceActor>[];
        final seenVa = <String>{};
        final media = node['media'] as Map?;
        for (final e in ((media?['edges'] as List?) ?? const [])) {
          for (final v in (((e as Map)['voiceActors'] as List?) ??
              const [])) {
            final vm = v as Map;
            final name = ((vm['name'] as Map?)?['full'] ?? '').toString();
            if (name.isEmpty || !seenVa.add(name)) continue;
            vas.add(AnimeVoiceActor(
              name: name,
              nativeName: ((vm['name'] as Map?)?['native'])?.toString(),
              image: ((vm['image'] as Map?)?['large'])?.toString(),
              language: vm['languageV2']?.toString() ?? 'Japanese',
            ));
          }
        }
        out = _fromAniList(node.cast<String, dynamic>(),
            role: c.role, vas: vas);
      }
    }
    if (out.appearances.isEmpty || (out.description ?? '').isEmpty) {
      final malId = out.malId ?? c.malId;
      if (malId != null) {
        final full = await tenraiFull(malId);
        if (full != null) {
          out = AnimeCharacter(
            source: out.source,
            id: out.id,
            name: out.name.isNotEmpty ? out.name : full.name,
            nativeName: out.nativeName ?? full.nativeName,
            aliases: out.aliases.isNotEmpty ? out.aliases : full.aliases,
            image: out.image ?? full.image,
            description: (out.description ?? '').isNotEmpty
                ? out.description
                : full.description,
            gender: out.gender,
            age: out.age,
            bloodType: out.bloodType,
            dateOfBirth: out.dateOfBirth,
            favourites: out.favourites ?? full.favourites,
            siteUrl: out.siteUrl ?? full.siteUrl,
            malId: malId,
            role: out.role,
            appearances:
                out.appearances.isNotEmpty ? out.appearances : full.appearances,
            voiceActors:
                out.voiceActors.isNotEmpty ? out.voiceActors : full.voiceActors,
          );
        }
      }
    }
    if (!allowAdult) {
      out = out.copyWith(
          appearances:
              out.appearances.where((a) => !a.isAdult).toList());
    }
    _cache[key] = out;
    return out;
  }

  /// Related characters = cast of this character's best-known
  /// appearance, self excluded. Real rows only.
  Future<List<AnimeCharacter>> relatedCharacters(AnimeCharacter c,
      {int limit = 18}) async {
    for (final a in c.appearances) {
      if (a.title.isEmpty) continue;
      if (a.isAdult && !allowAdult) continue;
      final cast = await charactersForTitle(a.title,
          manga: a.type == 'MANGA', limit: limit + 1);
      final out = cast
          .where((x) =>
              !(x.source == c.source && x.id == c.id) &&
              x.name.toLowerCase() != c.name.toLowerCase())
          .take(limit)
          .toList();
      if (out.isNotEmpty) return out;
    }
    return const <AnimeCharacter>[];
  }
}
/// Horizontal character rail for anime/manga detail + Manga AI cards.
/// Tap opens the detail sheet. No spinner text: skeleton boxes only.
class AnimeCharacterRail extends StatefulWidget {
  const AnimeCharacterRail(
      {super.key, required this.title, this.manga = false, this.allowAdult = false});
  final String title;
  final bool manga;
  final bool allowAdult;
  @override
  State<AnimeCharacterRail> createState() => _AnimeCharacterRailState();
}

class _AnimeCharacterRailState extends State<AnimeCharacterRail> {
  List<AnimeCharacter>? _chars;
  @override
  void initState() {
    super.initState();
    AnimeCharacterService(allowAdult: widget.allowAdult)
        .charactersForTitle(widget.title, manga: widget.manga)
        .then((v) {
      if (mounted) setState(() => _chars = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    final chars = _chars;
    if (chars != null && chars.isEmpty) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Padding(
        padding: EdgeInsets.fromLTRB(16, 18, 16, 10),
        child: Text('CHARACTERS',
            style: TextStyle(
                fontSize: 17, fontWeight: FontWeight.w800, letterSpacing: 1.2)),
      ),
      SizedBox(
        height: 168,
        child: chars == null
            ? ListView.builder(
                scrollDirection: Axis.horizontal,
                clipBehavior: Clip.none,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                itemCount: 5,
                itemBuilder: (_, __) => Container(
                    width: 92,
                    margin: const EdgeInsets.only(right: 12),
                    decoration: BoxDecoration(
                        color: Colors.white10,
                        borderRadius: BorderRadius.circular(12))))
            : ListView.builder(
                scrollDirection: Axis.horizontal,
                clipBehavior: Clip.none,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                itemCount: chars.length,
                itemBuilder: (_, i) {
                  final c = chars[i];
                  return GestureDetector(
                    onTap: () => showAnimeCharacterSheet(context, c),
                    child: Container(
                      width: 92,
                      margin: const EdgeInsets.only(right: 12),
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(12),
                              child: c.image == null
                                  ? Container(
                                      width: 92,
                                      height: 118,
                                      color: Colors.white10)
                                  : Image.network(c.image!,
                                      width: 92,
                                      height: 118,
                                      fit: BoxFit.cover,
                                      errorBuilder: (_, __, ___) => Container(
                                          width: 92,
                                          height: 118,
                                          color: Colors.white10)),
                            ),
                            const SizedBox(height: 6),
                            Text(c.name,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700)),
                            if (c.role != null)
                              Text(c.role!,
                                  style: const TextStyle(
                                      fontSize: 10, color: Colors.white54)),
                          ]),
                    ),
                  );
                }),
      ),
    ]);
  }
}

void showAnimeCharacterSheet(BuildContext context, AnimeCharacter c) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFF111111),
    shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
    builder: (_) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.72,
      maxChildSize: 0.94,
      builder: (_, controller) => ListView(
        controller: controller,
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 32),
        children: [
          Center(
              child: Container(
                  width: 44,
                  height: 4,
                  decoration: BoxDecoration(
                      color: Colors.white24,
                      borderRadius: BorderRadius.circular(2)))),
          const SizedBox(height: 16),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (c.image != null)
              ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: Image.network(c.image!,
                      width: 104, height: 140, fit: BoxFit.cover)),
            const SizedBox(width: 16),
            Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                  Text(c.name,
                      style: const TextStyle(
                          fontSize: 22, fontWeight: FontWeight.w900)),
                  if (c.nativeName != null)
                    Text(c.nativeName!,
                        style: const TextStyle(color: Colors.white60)),
                  const SizedBox(height: 8),
                  Wrap(spacing: 6, runSpacing: 6, children: [
                    for (final t in <String?>[
                      c.role,
                      c.gender,
                      if (c.age != null) 'Age ${c.age}',
                      if (c.bloodType != null) 'Blood ${c.bloodType}',
                      c.dateOfBirth,
                      if (c.favourites != null) '♥ ${c.favourites}',
                    ])
                      if (t != null && t.isNotEmpty)
                        Chip(
                            label: Text(t, style: const TextStyle(fontSize: 11)),
                            visualDensity: VisualDensity.compact),
                  ]),
                ])),
          ]),
          if ((c.description ?? '').isNotEmpty) ...[
            const SizedBox(height: 18),
            Text(c.description!,
                style: const TextStyle(height: 1.45, color: Colors.white70)),
          ],
          if (c.voiceActors.isNotEmpty) ...[
            const SizedBox(height: 20),
            const Text('VOICE ACTORS',
                style: TextStyle(fontWeight: FontWeight.w800, letterSpacing: 1)),
            const SizedBox(height: 8),
            for (final v in c.voiceActors)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: v.image == null
                    ? const CircleAvatar(child: Icon(Icons.mic))
                    : CircleAvatar(backgroundImage: NetworkImage(v.image!)),
                title: Text(v.name),
                subtitle: Text(
                    [v.nativeName, v.language].whereType<String>().join(' · ')),
              ),
          ],
          if (c.appearances.isNotEmpty) ...[
            const SizedBox(height: 20),
            const Text('APPEARS IN',
                style: TextStyle(fontWeight: FontWeight.w800, letterSpacing: 1)),
            const SizedBox(height: 8),
            for (final a in c.appearances)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: a.cover == null
                    ? const SizedBox(width: 40, height: 56)
                    : Image.network(a.cover!,
                        width: 40, height: 56, fit: BoxFit.cover),
                title: Text(a.title),
                subtitle:
                    Text([a.type, a.role].whereType<String>().join(' · ')),
              ),
          ],
          const SizedBox(height: 16),
          Text('Source: ${c.source}',
              style: const TextStyle(fontSize: 11, color: Colors.white38)),
        ],
      ),
    ),
  );
}
