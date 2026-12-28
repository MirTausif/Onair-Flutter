import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'show_fetch.dart'
    show
        ResolveOutcome,
        ShowItem,
        ShowSource,
        StreamOption,
        kShowWorkerBase,
        showCleanKey,
        showYearOf;

/// API sources via the Worker ONLY (Ruposh rule 2026-12-28:
/// API direct app-e noy, Worker/server diye; provider URL/key
/// app theke ber kora jabe na).
///
/// This file contains NO provider domain, embed URL or key. It
/// talks only to [kShowWorkerBase] `/v1/...` with opaque IDs the
/// Worker minted (AES-GCM encrypted server-side), and every
/// poster / subtitle / stream URL it receives back is a Worker
/// `/v1/...` proxy URL. Providers, in the Worker:
///   KickAssAnime (PASS), AnimeSalt (multi-audio; direct segment
///   403 from server egress -> opaque Worker embed page),
///   VidLink (Worker direct resolve first; encrypted-id relay
///   down -> opaque Worker embed page, opened in-app),
///   AnimeParadise (origin
///   down, fail-closed), DesiDubAnime (Cloudflare-blocked,
///   fail-closed; search route seated if Worker egress opens).
/// Search merges beside the catalogue (catalogue paints first,
/// API never blocks it); detail seats one selectable Source row
/// per proven provider, resolved through the same Worker route.

/// Site keys for API providers. Display names live in showSites
/// (show_fetch.dart) with the Worker origin, never a provider
/// origin, so Where icons/referers cannot leak a provider host.
const Set<String> apiSiteKeys = <String>{
  'apikaa',
  'apisalt',
  'apividlink',
  'apiparadise',
  'apidesidub',
};

bool isApiSite(String site) => apiSiteKeys.contains(site);

String apiProviderOfSite(String site) =>
    site.startsWith('api') ? site.substring(3) : '';

/// Plain JSON GET to our own Worker. Deliberately NOT
/// fetchTextDetailed: its native-WebView leg caps at 8s and a
/// Dart retry would run the whole Worker provider chain twice.
/// The Worker is our origin (no challenge/cookies needed), so a
/// bounded Dart GET with an honest timeout is the right shape.
Future<Map<String, dynamic>?> _apiGetJson(Uri uri,
    {Duration timeout = const Duration(seconds: 15)}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    final req = await client.getUrl(uri).timeout(timeout);
    req.headers.set(HttpHeaders.acceptHeader, 'application/json');
    req.headers.set(HttpHeaders.userAgentHeader, 'Onair');
    final res = await req.close().timeout(timeout);
    final bytes = await res
        .fold<List<int>>(<int>[], (a, b) => a..addAll(b)).timeout(timeout);
    final text = utf8.decode(bytes, allowMalformed: true);
    if (text.isEmpty) return null;
    final decoded = jsonDecode(text);
    return decoded is Map<String, dynamic> ? decoded : null;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

ShowSource _apiSource({
  required String provider,
  required String title,
  required String year,
  required String type,
  required String poster,
  required List<String> langs,
  required bool dub,
  required int season,
  required String spec,
  required String pageUrl,
}) =>
    ShowSource(
      site: 'api$provider',
      title: title,
      year: year,
      type: type,
      // No stream proof claimed at seat time: the Worker
      // verify-proves a segment before returning any option,
      // and the app probe still owns the green dot.
      hasVideo: false,
      pageUrl: pageUrl,
      poster: poster,
      dub: dub,
      season: season,
      spec: spec,
      meta: '',
      langs: langs.join(','),
    );

/// API search through the Worker, merged by the caller beside
/// catalogue results. Empty on any failure (provider down /
/// blocked / Worker not configured): search never breaks and a
/// dead provider never seats a fake card.
Future<List<ShowItem>> apiSearchItems(String query,
    {required bool anime}) async {
  final q = query.trim();
  if (q.length < 2 || kShowWorkerBase.isEmpty) return const <ShowItem>[];
  final uri = Uri.parse('$kShowWorkerBase/v1/search')
      .replace(queryParameters: <String, String>{
    'kind': anime ? 'anime' : 'movie',
    'q': q,
  });
  // 25s: live Worker search measured 14s on slow egress
  // (2026-12-28); 16s discarded real API cards on the phone.
  final json = await _apiGetJson(uri, timeout: const Duration(seconds: 25));
  if (json == null || json['ok'] != true || json['items'] is! List) {
    return const <ShowItem>[];
  }
  final items = <ShowItem>[];
  for (final raw in json['items'] as List) {
    if (raw is! Map) continue;
    final provider = '${raw['provider'] ?? ''}';
    final id = '${raw['id'] ?? ''}';
    final title = '${raw['title'] ?? ''}'.trim();
    if (!apiSiteKeys.contains('api$provider') || id.isEmpty || title.isEmpty) {
      continue;
    }
    final type = '${raw['type'] ?? (anime ? 'anime' : 'movie')}';
    final langs = <String>[
      for (final l in (raw['langs'] is List ? raw['langs'] as List : const []))
        '$l',
    ];
    final season = (raw['season'] as num?)?.toInt() ?? 0;
    final poster = '${raw['poster'] ?? ''}';
    items.add(ShowItem(
      title: title,
      year: '${raw['year'] ?? ''}',
      type: type,
      poster: poster,
      season: season,
      sources: <ShowSource>[
        _apiSource(
          provider: provider,
          title: title,
          year: '${raw['year'] ?? ''}',
          type: type,
          poster: poster,
          langs: langs,
          dub: raw['dub'] == true,
          season: season,
          spec: 'api1:$provider:id:$id',
          // Unique per title (cache/dedupe identity), Worker
          // origin only; Where tap selects instead of browsing.
          pageUrl: '$kShowWorkerBase/v1/title/$id',
        ),
      ],
    ));
  }
  return items;
}

/// Merge API cards into catalogue search results: same work
/// (clean key + family + year within tolerance + season) folds
/// its API sources into the catalogue card so detail Where/
/// Source shows them selectable; a genuinely new API-only title
/// appends after the catalogue. Catalogue order never changes.
List<ShowItem> mergeApiSearchResults(
    List<ShowItem> catalogue, List<ShowItem> api) {
  if (api.isEmpty) return catalogue;
  final out = List<ShowItem>.of(catalogue);
  for (final item in api) {
    var folded = false;
    for (var i = 0; i < out.length; i++) {
      final card = out[i];
      final sameFamily = (card.type == 'movie') == (item.type == 'movie');
      final cy = showYearOf(card.year);
      final iy = showYearOf(item.year);
      final yearOk = cy == 0 || iy == 0 || (cy - iy).abs() <= 1;
      final seasonOk =
          card.season == 0 || item.season == 0 || card.season == item.season;
      if (!sameFamily || !yearOk || !seasonOk) continue;
      if (showCleanKey(card.title) != showCleanKey(item.title)) continue;
      final have = card.sources.map((s) => s.site).toSet();
      final add = <ShowSource>[
        for (final s in item.sources)
          if (!have.contains(s.site)) s,
      ];
      if (add.isNotEmpty) {
        out[i] = ShowItem(
          title: card.title,
          year: card.year,
          type: card.type,
          poster: card.poster,
          season: card.season,
          sources: <ShowSource>[...card.sources, ...add],
          backdrop: card.backdrop,
          seasons: card.seasons,
        );
      }
      folded = true;
      break;
    }
    if (!folded) out.add(item);
  }
  return out;
}

/// Selectable API Source rows for a detail opened from anywhere
/// (Home row, continue, catalogue search), not only API search.
/// Proven lanes only: anime gets KickAssAnime + AnimeSalt,
/// movie/series gets VidLink. AnimeParadise (down) and
/// DesiDubAnime (Cloudflare-blocked) seat NO detail row while
/// fail-closed; they join only through a real search hit.
/// The Worker exact-title-matches server-side at resolve time
/// and fails honestly, so a seated row never plays a wrong work.
/// Caller guards Deepto/adult and inserts after the first site
/// group (Best match stays the catalogue primary; API rows are
/// inside pre-resolve/auto-next reach and manually selectable).
List<ShowSource> apiDetailSources({
  required String title,
  required String year,
  required String type,
  required int season,
  required String poster,
  required bool anime,
  required Set<String> existingSites,
}) {
  if (kShowWorkerBase.isEmpty || title.trim().isEmpty) {
    return const <ShowSource>[];
  }
  final providers =
      anime ? const <String>['kaa', 'salt'] : const <String>['vidlink'];
  final key = showCleanKey(title);
  return <ShowSource>[
    for (final provider in providers)
      if (!existingSites.contains('api$provider'))
        _apiSource(
          provider: provider,
          title: title,
          year: year,
          type: anime ? 'anime' : type,
          poster: poster,
          langs: const <String>[],
          dub: false,
          season: season,
          spec: 'api1:$provider:title',
          pageUrl: '$kShowWorkerBase/v1/title/'
              '${Uri.encodeComponent('$provider-$key-$year-s$season')}',
        ),
  ];
}

/// Seat API rows in priority position without stealing Best
/// match / selected primary from the catalogue. Proven anime
/// lanes (KickAssAnime/AnimeSalt, incl. rows merged back from
/// API search) go after the first distinct-site group, inside
/// pre-resolve/auto-next reach. VidLink seats after the third
/// site group: manually selectable in Source (direct stream or
/// embed fallback), but it can never block the proven backups'
/// auto-next race.
List<ShowSource> seatApiSources(List<ShowSource> list, List<ShowSource> api) {
  final existing = <ShowSource>[
    for (final s in list)
      if (isApiSite(s.site)) s,
  ];
  final rest = <ShowSource>[
    for (final s in list)
      if (!isApiSite(s.site)) s,
  ];
  final rows = <ShowSource>[...existing, ...api];
  if (rows.isEmpty) return list;
  if (rest.isEmpty) return rows;
  final proven = <ShowSource>[
    for (final s in rows)
      if (s.site != 'apividlink') s,
  ];
  final unproven = <ShowSource>[
    for (final s in rows)
      if (s.site == 'apividlink') s,
  ];
  int afterGroups(List<ShowSource> rowsIn, int groups) {
    var seen = 0;
    String? site;
    for (var i = 0; i < rowsIn.length; i++) {
      if (rowsIn[i].site != site) {
        site = rowsIn[i].site;
        seen++;
        if (seen > groups) return i;
      }
    }
    return rowsIn.length;
  }

  var out = rest;
  if (proven.isNotEmpty) {
    final at = afterGroups(out, 1);
    out = <ShowSource>[...out.sublist(0, at), ...proven, ...out.sublist(at)];
  }
  if (unproven.isNotEmpty) {
    final at = afterGroups(out, 3);
    out = <ShowSource>[...out.sublist(0, at), ...unproven, ...out.sublist(at)];
  }
  return out;
}

/// Resolve one API source through the Worker. Every returned
/// option was segment-proof-verified server-side; its URL and
/// subtitle URLs are Worker proxy URLs ending in .m3u8/.mp4, so
/// the mini/bridge landing gates accept them as direct media.
/// Audio label carries EVERY proven dub language (e.g. AnimeSalt
/// Hindi + Bangla + Tamil + ...), never a single guessed name.
Future<ResolveOutcome> apiResolveSource(ShowSource s,
    {required int episode, required int season}) async {
  final provider = apiProviderOfSite(s.site);
  final params = <String, String>{
    'ep': '${episode > 0 ? episode : 1}',
    'season': '$season',
  };
  final specParts = s.spec.split(':');
  if (specParts.length >= 4 && specParts[2] == 'id') {
    params['id'] = specParts.sublist(3).join(':');
  } else {
    params['provider'] = provider;
    params['title'] = s.title;
    params['year'] = s.year;
    params['type'] = s.type;
  }
  final uri =
      Uri.parse('$kShowWorkerBase/v1/play').replace(queryParameters: params);
  // Anime provider chains (search -> episodes -> embed -> verify)
  // run server-side; movie VidLink must stay inside the detail
  // primary cap, so its Worker budgets are tighter.
  final json = await _apiGetJson(uri,
      timeout: Duration(seconds: s.type == 'anime' ? 45 : 20));
  if (json == null) {
    return ResolveOutcome(const <StreamOption>[],
        note: '${s.siteName} is not responding (timeout).');
  }
  if (json['ok'] != true || json['options'] is! List) {
    final error = '${json['error'] ?? 'resolve failed'}';
    return ResolveOutcome(const <StreamOption>[],
        note: '${s.siteName}: $error');
  }
  final options = <StreamOption>[];
  for (final raw in json['options'] as List) {
    if (raw is! Map) continue;
    final url = '${raw['url'] ?? ''}';
    final kind = '${raw['kind'] ?? 'stream'}';
    // Defence in depth: only Worker proxy URLs may seat. A
    // provider URL in an answer (Worker bug/compromise) is
    // dropped, never handed to the player or shown in Source.
    if (!url.startsWith('$kShowWorkerBase/v1/')) continue;
    final subs = <String>[
      for (final sub in (raw['subs'] is List ? raw['subs'] as List : const []))
        if (sub is Map &&
            '${sub['url'] ?? ''}'.startsWith('$kShowWorkerBase/v1/'))
          '${sub['label'] ?? 'Subtitles'}\t${sub['url']}',
    ];
    options.add(StreamOption(
      label: '${raw['label'] ?? s.siteName}',
      // Embed fallback rows are landing pages by shape; the
      // detail opens them in the in-app browser on manual pick
      // (show.dart), never feeds them to ExoPlayer/auto-next.
      isDownload: kind == 'embed',
      url: url,
      quality: (raw['quality'] as num?)?.toInt() ?? 0,
      server: '${raw['server'] ?? s.siteName}',
      referer: kShowWorkerBase,
      episode: (raw['episode'] as num?)?.toInt() ?? episode,
      season: (raw['season'] as num?)?.toInt() ?? season,
      audio: '${raw['audio'] ?? ''}',
      subs: subs,
    ));
  }
  // Worker order is language/server preference (dub row, sub
  // row, multi-audio rows); sortOptions would bury it under
  // label order, so keep it exactly.
  final embedOnly = options.isNotEmpty &&
      options.every((o) => o.url.contains('/v1/embed/'));
  return ResolveOutcome(options,
      note: options.isEmpty
          ? '${s.siteName}: no verified stream'
          : embedOnly
              ? '${s.siteName}: opening embed player.'
              : '',
      episodeTotal: (json['episodeTotal'] as num?)?.toInt() ?? 0);
}

/// True for an API embed-fallback option (Worker page).
bool isApiEmbedOption(StreamOption o) => o.url.contains('/v1/embed/');
