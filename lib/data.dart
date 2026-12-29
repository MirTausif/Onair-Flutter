import 'dart:async' show unawaited;
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder, Uint8List;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'bridge.dart';
import 'data_server.dart';
import 'epg.dart' show nowTitleFor, nextTitleFor;
import 'show_fetch.dart';

/// Show catalogue (mlcat/sitecat/newcat/newcat2) loads lazily on first
/// Show/search use, decoded in isolates; see show_fetch.dart.
Future<ShowCatalogue> showCatalogue() => ShowCatalogue.load();

class Channel {
  const Channel(this.name, this.url, this.group, this.category, this.logo,
      [this.country = '', this.tvgId = '']);
  final String name, url, group, category, logo, country;
  // Playlist tvg-id (EPG matching): XMLTV channel ids use this,
  // not the display name, so dropping it lost most guide matches.
  final String tvgId;
}

class Library {
  // Unmodifiable: channel search caches normalised names by list
  // identity, so in-place mutation would serve stale names.
  Library(List<Channel> channels)
      : channels = List<Channel>.unmodifiable(channels) {
    for (final c in channels) {
      (categories[c.category] ??= []).add(c);
    }
  }
  final List<Channel> channels;
  final Map<String, List<Channel>> categories = {};
}

/// null while loading.
final library = ValueNotifier<Library?>(null);
final libraryError = ValueNotifier<bool>(false);

/// Recently watched channels, newest first.
final recent = ValueNotifier<List<Channel>>([]);

AppLifecycleListener? _resume;

int _recentGen = 0;

Future<void> loadRecent() async {
  // Reload after the player closes: it also writes the history.
  _resume ??= AppLifecycleListener(onResume: loadRecent);
  // Overlapping reloads (startup + resume): only the newest read may
  // publish, or a slower older one resurrects cleared history.
  final gen = ++_recentGen;
  try {
    final s = await getPref('recent');
    if (s == null || gen != _recentGen) return;
    final seenUrls = <String>{};
    final saved = <Map>[
      for (final m in jsonDecode(s) as List)
        if (m is Map &&
            m['u'] is String &&
            m['n'] is String &&
            // A saved adult channel (older build / imported list)
            // must not resurface through Recent: parseM3u blocks it
            // at import, Recent bypassed that guard.
            !_blocked.hasMatch('${m['n']} ${m['g'] ?? ''} ${m['u']}') &&
            seenUrls.add(m['u'] as String))
          m
    ].take(20).toList();
    // Only the <=20 saved urls are looked up: building a url->channel
    // map of the whole ~16k library on every app resume (player
    // return) was pure allocation. One scan, stop when all found.
    final wanted = {for (final m in saved) m['u'] as String};
    final known = <String, Channel>{};
    for (final c in wanted.isEmpty
        ? const <Channel>[]
        : library.value?.channels ?? <Channel>[]) {
      if (wanted.contains(c.url)) {
        known[c.url] = c;
        if (known.length == wanted.length) break;
      }
    }
    // Merge, never replace: a library match with no tvg-logo used
    // to discard the saved entry's own poster/logo, leaving the
    // Home Recently card a blank initials tile (problems 1/32).
    // The saved stream url/name always win; only empty fields
    // are filled from the library channel.
    final next = [
      for (final m in saved)
        _fillRecent(
            Channel(m['n'] as String, m['u'] as String,
                '${m['g'] ?? ''}', '${m['c'] ?? ''}', '${m['l'] ?? ''}',
                '${m['co'] ?? ''}', '${m['tid'] ?? ''}'),
            known[m['u']])
    ];
    _publishRecent(next);
    // The library may already be loaded (resume), or a Show title
    // played in the native player may only have its poster in the
    // Continue list: fill both before Home paints the row.
    _enrichRecentFromLibrary();
    _enrichRecentPosters();
  } catch (e) {
    if (kDebugMode) debugPrint('History load failed: $e');
  }
}

bool _sameRecent(List<Channel> a, List<Channel> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    final x = a[i], y = b[i];
    if (x.url != y.url ||
        x.name != y.name ||
        x.group != y.group ||
        x.category != y.category ||
        x.logo != y.logo ||
        x.country != y.country ||
        x.tvgId != y.tvgId) {
      return false;
    }
  }
  return true;
}

/// Identical history must not notify: every resume rebuilt
/// Home's hero/recent/favourites listeners for no change.
void _publishRecent(List<Channel> next) {
  if (!_sameRecent(recent.value, next)) recent.value = next;
}

Channel _fillRecent(Channel c, Channel? known) {
  if (known == null) return c;
  String pick(String a, String b) => a.trim().isNotEmpty ? a : b;
  return Channel(
      pick(c.name, known.name),
      c.url,
      pick(c.group, known.group),
      pick(c.category, known.category),
      c.logo.startsWith('http') ? c.logo : known.logo,
      pick(c.country, known.country),
      pick(c.tvgId, known.tvgId));
}

String _recentNameKey(String name) => name
    .toLowerCase()
    .replaceAll(_nameBracket, '')
    .replaceAll(_nameNonAlnum, '');

/// loadRecent usually runs before the library exists (startup:
/// loadLibrary fires it, then nulls the library), so its url
/// lookup found nothing and saved entries with no logo stayed
/// blank initials tiles forever — nothing re-ran it when the
/// library landed. Fill logo/category from the library now,
/// by url first, then by same-name variant (the parseM3u
/// byName rule); the tapped stream url is never swapped.
void _enrichRecentFromLibrary() {
  final lib = library.value;
  final cur = recent.value;
  if (lib == null || cur.isEmpty) return;
  if (cur.every(
      (c) => c.logo.startsWith('http') && c.category.trim().isNotEmpty)) {
    return;
  }
  final wantedUrls = {
    for (final c in cur)
      if (!c.logo.startsWith('http') || c.category.trim().isEmpty) c.url
  };
  final wantedNames = {
    for (final c in cur)
      if (!c.logo.startsWith('http')) _recentNameKey(c.name)
  }..remove('');
  final byUrl = <String, Channel>{};
  final byName = <String, Channel>{};
  for (final ch in lib.channels) {
    if (wantedUrls.contains(ch.url)) byUrl.putIfAbsent(ch.url, () => ch);
    if (wantedNames.isNotEmpty && ch.logo.startsWith('http')) {
      final k = _recentNameKey(ch.name);
      if (wantedNames.contains(k)) byName.putIfAbsent(k, () => ch);
    }
  }
  if (byUrl.isEmpty && byName.isEmpty) return;
  _publishRecent([
    for (final c in cur)
      _fillRecent(c, byUrl[c.url] ?? byName[_recentNameKey(c.name)])
  ]);
}

/// A Show/movie title played in the native player is written to
/// 'recent' with no poster; its saved Continue entry has one.
/// Exact clean-title match only — never a guessed poster.
Future<void> _enrichRecentPosters() async {
  final cur = recent.value;
  if (cur.isEmpty || cur.every((c) => c.logo.startsWith('http'))) return;
  try {
    final entries = await loadContinue();
    // History changed while reading: the newer list owns the row
    // (its own load/play path re-enriches); do not resurrect this.
    if (entries.isEmpty || !identical(recent.value, cur)) return;
    final byKey = {
      for (final e in entries)
        if (e.poster.startsWith('http')) showCleanKey(e.title): e
    };
    if (byKey.isEmpty) return;
    _publishRecent([
      for (final c in cur)
        if (c.logo.startsWith('http') || byKey[showCleanKey(c.name)] == null)
          c
        else
          Channel(
              c.name,
              c.url,
              c.group,
              c.category.trim().isNotEmpty
                  ? c.category
                  : byKey[showCleanKey(c.name)]!.type,
              byKey[showCleanKey(c.name)]!.poster,
              c.country,
              c.tvgId)
    ]);
  } catch (_) {}
}

/// Small line under the channel name in the player (old pgText).
String _programmeLine(Channel c) {
  final now = nowTitleFor(c);
  final next = nextTitleFor(c);
  final line = [
    if (c.group.isNotEmpty) c.group,
    if (now != null) 'Now: $now',
    if (next != null) 'Next: $next',
  ].join(' · ');
  return line.length > 200 ? line.substring(0, 200) : line;
}

/// Opens the player and remembers the channel. Returns false when offline.
Future<bool> playChannel(List<Channel> list, int i) async {
  if (i < 0 || i >= list.length) return false;
  // A landing/embed page is dropped by play()'s queue gate, which
  // would silently play the NEXT channel instead of the tapped one.
  final tapped = list[i].url.trim();
  if (!tapped.startsWith('http') || isLandingEmbedUrl(tapped)) {
    return false;
  }
  if (await netType() == 'Offline') return false;
  // Only nearby channels are sent: Android limits the message size.
  final from = i < 50 ? 0 : i - 50;
  final near = list.sublist(from, (i + 51).clamp(0, list.length));
  // Auto-next only through same-name backup rows of THIS
  // channel; a dead channel must not silently become the next
  // channel in the list.
  var backups = 0;
  for (var j = i + 1;
      j < list.length && list[j].name == list[i].name;
      j++) {
    // Landing rows are dropped from the queue natively; they
    // must not widen the cap into the next channel.
    if (!isLandingEmbedUrl(list[j].url.trim())) backups++;
  }
  await play([for (final c in near) c.url], [for (final c in near) c.name],
      i - from,
      maxFallbacks: backups,
      subs: [for (final c in near) _programmeLine(c)]);
  final ch = list[i];
  recent.value = [ch, ...recent.value.where((c) => c.url != ch.url)]
      .take(20)
      .toList();
  await setPref(
      'recent',
      jsonEncode([
        for (final c in recent.value)
          {
            'n': c.name, 'u': c.url, 'g': c.group, 'c': c.category,
            'l': c.logo, 'co': c.country, 'tid': c.tvgId
          }
      ]));
  return true;
}

const builtInPlaylist = 'builtin';

/// Paint-first built-in channels (2026-12-27): bundled
/// playlist.gz seats first (keep-local verdict), the full
/// server playlist swaps in behind via [onFull] (only when it
/// is not smaller). Returns the first paintable list.
Future<List<Channel>> _builtInChannels(
    {void Function(List<Channel> full)? onFull}) async {
  // Keep-local paint-first (final merge 2026-12-27): bundled
  // playlist.gz (16,515 channels, decodes in ~17 ms) seats
  // first — first Live-TV open never waits on the network.
  // The server playlist then swaps in behind via [onFull]
  // only when it is not smaller (idle update-without-build).
  List<Channel> painted = <Channel>[];
  try {
    final data = await rootBundle.load('playlist.gz');
    final bytes =
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    painted = await compute(_decode, bytes);
  } catch (e) {
    if (kDebugMode) debugPrint('playlist local failed: $e');
  }
  final Future<void> server = DataServer.instance.loadDataset(
    DataSets.channels,
    onPayload: (DataPayload p) async {
      if (p.rawShards.isEmpty) return false;
      final List<Channel> next =
          await compute(_decodeChannelShards, p.rawShards);
      if (next.isEmpty || next.length < painted.length) {
        return false;
      }
      final bool first = painted.isEmpty;
      painted = next;
      if (!first && onFull != null) onFull(next);
      return true;
    },
  ).catchError((Object e) {
    if (kDebugMode) debugPrint('channels server load failed: $e');
  });
  if (painted.isNotEmpty) {
    unawaited(server);
    return painted;
  }
  // No bundled playlist (transition build): server/cache is
  // the only source, wait for its first paintable delivery.
  await server;
  return painted;
}

List<Channel> _decodeChannelShards(List<Uint8List> shards) {
  // Data-lane packs: {group: [[name, logo, url, tvgId, extinf]]}.
  // Rebuild the playlist text and run parseM3u unchanged, so
  // blocked/category/logo-fill rules are identical to legacy.
  final StringBuffer m3u = StringBuffer();
  for (final Uint8List bytes in shards) {
    final dynamic shard = dataDecodeJsonBytes(bytes);
    if (shard is Map && shard['m3u'] is String) {
      m3u.writeln(shard['m3u']);
      continue;
    }
    if (shard is! Map) continue;
    shard.forEach((dynamic group, dynamic rows) {
      if (rows is! List) return;
      for (final dynamic r in rows) {
        if (r is! List || r.length < 3) continue;
        final String extinf =
            r.length > 4 ? '${r[4]}' : '#EXTINF:-1,${r[0]}';
        m3u.writeln(extinf);
        m3u.writeln('${r[2]}');
      }
    });
  }
  return parseM3u(m3u.toString());
}

int _libraryGen = 0;

Future<void> loadLibrary() async {
  // Overlapping reloads (playlist tick + scanner remove): only the
  // newest may publish, a slower older load must not overwrite it.
  final gen = ++_libraryGen;
  loadRecent();
  libraryError.value = false;
  library.value = null;
  try {
    // One entry per line; several playlists are merged.
    // Trim + dedupe: a pasted link with a trailing space fetched a
    // %20 URL and failed, and the same playlist ticked twice was
    // downloaded twice for one merged list.
    final active = <String>[];
    for (final e in (await getPref('playlist') ?? '').split('\n')) {
      final link = e.trim();
      if (link.isNotEmpty && !active.contains(link)) active.add(link);
    }
    final merged = <Channel>[];
    final seen = <String>{};
    void add(List<Channel> list) =>
        merged.addAll(list.where((c) => seen.add(c.url)));
    // Parallel, merged in ticked order: sequential awaits made
    // startup wait for every imported playlist download one after
    // another (built-in decode included) before any channel showed.
    final lists = await Future.wait<List<Channel>>([
      for (final link in active)
        if (link == builtInPlaylist)
          _builtInChannels(onFull: (List<Channel> full) async {
            // Server playlist landed behind the hot paint: swap
            // only a builtin-only library of this same load gen,
            // never over the user's imported playlists.
            if (gen != _libraryGen) return;
            if (active.length != 1 ||
                active.first != builtInPlaylist) {
              return;
            }
            final List<Channel> kept = List<Channel>.of(full);
            final gone = await removedChannels();
            kept.removeWhere((c) => gone.contains(c.url));
            if (gen != _libraryGen) return;
            library.value = Library(kept);
            _enrichRecentFromLibrary();
          })
        else
          fetchPlaylist(link).catchError((Object e) {
            if (kDebugMode) debugPrint('Imported playlist failed: $e');
            return <Channel>[];
          }),
    ]);
    for (final list in lists) {
      add(list);
    }
    // Nothing ticked, or nothing could be loaded: use the built-in list.
    if (merged.isEmpty) {
      add(await _builtInChannels(onFull: (List<Channel> full) async {
        if (gen != _libraryGen) return;
        final List<Channel> kept = List<Channel>.of(full);
        final gone = await removedChannels();
        kept.removeWhere((c) => gone.contains(c.url));
        if (gen != _libraryGen) return;
        library.value = Library(kept);
        _enrichRecentFromLibrary();
      }));
    }
    // Backup of last resort: bundled + server both empty ->
    // iptv-org index via the Worker /iptv-org route (app never
    // calls iptv-org directly). Adult rows stay excluded here.
    if (merged.isEmpty) {
      add(await _iptvOrgFallback());
    }
    final gone = await removedChannels();
    merged.removeWhere((c) => gone.contains(c.url));
    if (gen == _libraryGen) {
      library.value = Library(merged);
      // Recent loaded before the library existed: give its blank
      // tiles their real logo/category now (problems 1/32).
      _enrichRecentFromLibrary();
      _enrichRecentPosters();
    }
  } catch (e) {
    if (kDebugMode) debugPrint('Playlist load failed: $e');
    if (gen == _libraryGen) libraryError.value = true;
  }
}

/// iptv-org Live-TV backup (Worker route, compact JSON).
/// Failure is an empty list, never a thrown library load.
Future<List<Channel>> _iptvOrgFallback() async {
  try {
    final res = await (await _client.getUrl(Uri.parse(
            'https://onair-ai.tausif01729.workers.dev'
            '/iptv-org?limit=20000&adult=0')))
        .close()
        .timeout(const Duration(seconds: 25));
    if (res.statusCode != 200) return const <Channel>[];
    final body = BytesBuilder(copy: false);
    await for (final chunk in res.timeout(const Duration(seconds: 25))) {
      body.add(chunk);
      if (body.length > _maxPlaylistBytes) return const <Channel>[];
    }
    final j = jsonDecode(utf8.decode(body.takeBytes()));
    final rows = j is Map ? j['channels'] : null;
    if (rows is! List) return const <Channel>[];
    return <Channel>[
      for (final r in rows)
        if (r is Map &&
            '${r['name'] ?? ''}'.trim().isNotEmpty &&
            '${r['url'] ?? ''}'.startsWith('http') &&
            !_blocked.hasMatch('${r['name']} ${r['group'] ?? ''}'))
          Channel(
            '${r['name']}',
            '${r['url']}',
            '${r['group'] ?? 'General'}',
            '${r['group'] ?? 'General'}',
            '${r['logo'] ?? ''}',
            '${r['country'] ?? ''}',
            '${r['tvgId'] ?? ''}',
          ),
    ];
  } catch (e) {
    if (kDebugMode) debugPrint('iptv-org fallback failed: $e');
    return const <Channel>[];
  }
}

Future<Set<String>> removedChannels() async {
  try {
    return Set<String>.from(jsonDecode(await getPref('removed') ?? '[]'));
  } catch (_) {
    return {};
  }
}

// Imported playlists are untrusted input: cap the body so a huge or
// endless response cannot OOM the phone (16k channels is a few MB).
const _maxPlaylistBytes = 32 << 20;

// Shared, never closed: a fresh HttpClient per playlist threw away
// keep-alive, so reloading/retrying an imported playlist (and every
// parallel playlist on the same host) paid a new TLS handshake each
// time. HttpOverrides (main.dart) still caps connections per host
// and idleTimeout reaps unused sockets.
HttpClient? _playlistClient;
HttpClient get _client => _playlistClient ??= HttpClient()
  ..connectionTimeout = const Duration(seconds: 15);

// Decode + parse both in the isolate: utf8.decode of a multi-MB
// playlist ran on the UI thread before compute() even started,
// freezing scroll/animation for the whole decode.
List<Channel> _parseBytes(Uint8List bytes) =>
    parseM3u(utf8.decode(bytes, allowMalformed: true));

Future<List<Channel>> fetchPlaylist(String url) async {
  if (url.startsWith('file:')) {
    final file = File(url.substring(5));
    if (await file.length() > _maxPlaylistBytes) {
      throw const FormatException('Playlist too large');
    }
    final list = await compute(_parseBytes, await file.readAsBytes());
    if (list.isEmpty) throw const FormatException('No channels');
    return list;
  }
  final res = await (await _client.getUrl(Uri.parse(url))).close();
  if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
  // connectionTimeout only covers connecting; a stalled body would
  // otherwise leave the library spinner up forever.
  // BytesBuilder, not List.addAll: addAll re-copied the whole
  // accumulated body per chunk (quadratic on a multi-MB playlist).
  final body = BytesBuilder(copy: false);
  await for (final chunk in res.timeout(const Duration(seconds: 30))) {
    body.add(chunk);
    if (body.length > _maxPlaylistBytes) {
      throw const FormatException('Playlist too large');
    }
  }
  final list = await compute(_parseBytes, body.takeBytes());
  if (list.isEmpty) throw const FormatException('No channels');
  return list;
}

List<Channel> _decode(Uint8List bytes) =>
    parseM3u(utf8.decode(gzip.decode(bytes), allowMalformed: true));

/// The ONE adult-channel pattern (parse, Recent and the Live list
/// all use this): live.dart kept its own wider copy (dorcel,
/// \badult without the swim guard, \bsex without the end guard),
/// so Dorcel TV was in the library/Home count (16,515) but hidden
/// in Live (16,514) — and Adult Swim/Sexton were hidden too.
/// Dorcel belongs to the gated Adult 107, never the open library.
final adultChannelPattern = RegExp(
    // sex\b / adult-swim guard: "Sexton" and "Adult Swim" are not adult.
    r'xxx|mycam|\bmilf|porn|\badult(?!\s*swim)|18\s*\+|\+\s*18|hentai|erotic|\bsex\b|\bjav|playboy|brazzers|redlight|dorcel',
    caseSensitive: false);

// Adult entries are never loaded, including from imported playlists.
final _blocked = adultChannelPattern;

// tvg-id looks like "Name.bd@SD": the two letters are the country.
final _country = RegExp(r'\.([a-zA-Z]{2})(?:@|$)');

const _countryList =
    'ae:UAE,af:Afghanistan,al:Albania,am:Armenia,ao:Angola,ar:Argentina,at:Austria,au:Australia,az:Azerbaijan,ba:Bosnia,bd:Bangladesh,be:Belgium,bg:Bulgaria,bh:Bahrain,bo:Bolivia,br:Brazil,by:Belarus,ca:Canada,cd:DR Congo,ch:Switzerland,ci:Ivory Coast,cl:Chile,cm:Cameroon,cn:China,co:Colombia,cr:Costa Rica,cu:Cuba,cy:Cyprus,cz:Czechia,de:Germany,dk:Denmark,do:Dominican Republic,dz:Algeria,ec:Ecuador,ee:Estonia,eg:Egypt,es:Spain,et:Ethiopia,fi:Finland,fr:France,ge:Georgia,gh:Ghana,gr:Greece,gt:Guatemala,hk:Hong Kong,hn:Honduras,hr:Croatia,ht:Haiti,hu:Hungary,id:Indonesia,ie:Ireland,il:Israel,in:India,iq:Iraq,ir:Iran,is:Iceland,it:Italy,jm:Jamaica,jo:Jordan,jp:Japan,ke:Kenya,kg:Kyrgyzstan,kh:Cambodia,kr:South Korea,kw:Kuwait,kz:Kazakhstan,la:Laos,lb:Lebanon,lk:Sri Lanka,lt:Lithuania,lu:Luxembourg,lv:Latvia,ly:Libya,ma:Morocco,md:Moldova,me:Montenegro,mk:North Macedonia,mm:Myanmar,mn:Mongolia,mt:Malta,mv:Maldives,mx:Mexico,my:Malaysia,mz:Mozambique,ng:Nigeria,ni:Nicaragua,nl:Netherlands,no:Norway,np:Nepal,nz:New Zealand,om:Oman,pa:Panama,pe:Peru,ph:Philippines,pk:Pakistan,pl:Poland,pr:Puerto Rico,ps:Palestine,pt:Portugal,py:Paraguay,qa:Qatar,ro:Romania,rs:Serbia,ru:Russia,rw:Rwanda,sa:Saudi Arabia,sd:Sudan,se:Sweden,sg:Singapore,si:Slovenia,sk:Slovakia,sn:Senegal,so:Somalia,sv:El Salvador,sy:Syria,th:Thailand,tj:Tajikistan,tm:Turkmenistan,tn:Tunisia,tr:Turkey,tt:Trinidad and Tobago,tw:Taiwan,tz:Tanzania,ua:Ukraine,ug:Uganda,uk:United Kingdom,us:United States,uy:Uruguay,uz:Uzbekistan,ve:Venezuela,vn:Vietnam,xk:Kosovo,ye:Yemen,za:South Africa,zm:Zambia,zw:Zimbabwe,ad:Andorra,ag:Antigua & Barbuda,ai:Anguilla,as:American Samoa,aw:Aruba,bb:Barbados,bf:Burkina Faso,bi:Burundi,bj:Benin,bm:Bermuda,bn:Brunei,bs:Bahamas,bt:Bhutan,bw:Botswana,bz:Belize,cg:Congo,cv:Cape Verde,cw:Curacao,dj:Djibouti,dm:Dominica,er:Eritrea,fj:Fiji,fo:Faroe Islands,ga:Gabon,gd:Grenada,gf:French Guiana,gi:Gibraltar,gl:Greenland,gm:Gambia,gn:Guinea,gp:Guadeloupe,gq:Equatorial Guinea,gu:Guam,gw:Guinea-Bissau,gy:Guyana,kn:Saint Kitts & Nevis,ky:Cayman Islands,lc:Saint Lucia,li:Liechtenstein,lr:Liberia,ls:Lesotho,mc:Monaco,mg:Madagascar,ml:Mali,mo:Macau,mq:Martinique,mr:Mauritania,mu:Mauritius,mw:Malawi,na:Namibia,nc:New Caledonia,ne:Niger,pf:French Polynesia,pg:Papua New Guinea,re:Reunion,sb:Solomon Islands,sc:Seychelles,sl:Sierra Leone,sm:San Marino,sr:Suriname,ss:South Sudan,sz:Eswatini,td:Chad,tg:Togo,tl:Timor-Leste,to:Tonga,va:Vatican City,vc:Saint Vincent,vg:British Virgin Islands,vi:US Virgin Islands,vu:Vanuatu,ws:Samoa';
final _countries = {
  for (final e in _countryList.split(',')) e.split(':')[0]: e.split(':')[1]
};
String countryName(String code) => _countries[code] ?? code.toUpperCase();

final _attr = RegExp(r'([\w-]+)="([^"]*)"');
final _nameBracket = RegExp(r'\([^)]*\)|\[[^\]]*\]');
final _nameNonAlnum = RegExp(r'[^a-z0-9]');

const _rules = {
  'Sports': r'\bsport|football|soccer|cricket|tennis|golf|racing|motorsport|olympic',
  'News': r'\bnews\b|noticias|nachrichten',
  'Music': r'music|musik|musica|\bmtv\b|vh1|\bradio\b',
  'Movies': r'movie|cinema|film|pelicula',
  'Anime': r'anime',
  'Kids': r'kid|child|cartoon|animation|animated|junior',
  'Religion': r'relig|islam|christ|quran|bible|church|gospel',
  'Documentary':
      r'documentary|nature|wildlife|\banimals?\b|science|history|discovery|national geographic|nat geo',
  'Education': r'educat|school|learn',
  'Food': r'food|cook|kitchen|recipe',
  'Travel': r'travel|tourism|outdoor',
  'Lifestyle':
      r'lifestyle|fashion|home & design|home and design|garden|\bshop|shopping|\bauto\b|motor',
  'Culture': r'culture|\barts?\b',
  'Information': r'info|weather|legislat|business|finance|economy',
  'International': r'international',
  'Entertainment':
      r'entertain|comedy|series|drama|reality|crime|horror|sci-fi|family|classic|action|game show',
  'General': r'general',
};
final _compiled = _rules.map((k, v) => MapEntry(k, RegExp(v, caseSensitive: false)));

String categoryOf(String group) {
  for (final e in _compiled.entries) {
    if (e.value.hasMatch(group)) return e.key;
  }
  return 'Uncategorized';
}

// Group-title is often just a country ("Italy", "NZ") or a platform
// bundle (VIDAA/LocalNow/XUMO): those are general TV, not unknown.
// With group-only keywords 7,979 of 16,514 sat in Uncategorized.
final _countryGroups = <String>{
  for (final e in _countries.entries) ...[e.key, e.value.toLowerCase()],
};
final _platformGroup =
    RegExp(r'\b(vidaa|localnow|xumo|plex|pluto|tubi|roku)\b|local channels',
        caseSensitive: false);

/// Category for one channel: group keyword first, then the channel
/// name (a "Rai News" in group "Italy" is News), then country /
/// platform groups as General. Junk groups (Undefined/-/Backup)
/// with no keyword anywhere stay honestly Uncategorized.
String categoryFor(String name, String group) {
  final byGroup = categoryOf(group);
  if (byGroup != 'Uncategorized') return byGroup;
  final byName = categoryOf(name);
  if (byName != 'Uncategorized') return byName;
  final g = group.trim().toLowerCase();
  if (_countryGroups.contains(g) || _platformGroup.hasMatch(group)) {
    return 'General';
  }
  return 'Uncategorized';
}

List<Channel> parseM3u(String text) {
  // BOM before the first #EXTINF (no #EXTM3U header) dropped the
  // first channel: the line no longer started with '#EXTINF'.
  if (text.startsWith('\uFEFF')) text = text.substring(1);
  final out = <Channel>[];
  final seen = <String>{};
  // Group titles repeat across thousands of channels; categoryOf
  // ran up to 17 regexes per channel. Memoised per parse (the
  // compute isolate is one-shot, so the cache dies with it).
  final catCache = <String, String>{};
  final nameCatCache = <(String, String), String>{};
  String? info;
  String extGroup = '';
  for (final raw in const LineSplitter().convert(text)) {
    final line = raw.trim();
    if (line.startsWith('#EXTINF')) {
      info = line;
      // Keep extGroup: #EXTGRP may come before #EXTINF (group block)
      // or after it; resetting here dropped the before-form entirely.
    } else if (line.startsWith('#EXTGRP:')) {
      extGroup = line.substring(8).trim();
    } else if (line.isNotEmpty && !line.startsWith('#') && info != null &&
        // A playlist must not point at files inside the phone.
        !line.startsWith('file:') && !line.startsWith('content:')) {
      final a = {for (final m in _attr.allMatches(info)) m[1]!: m[2]!};
      final comma = info.indexOf(',', info.lastIndexOf('"') + 1);
      final name = comma < 0 ? '' : info.substring(comma + 1).trim();
      final group = a['group-title'] ?? extGroup;
      if (name.isNotEmpty &&
          group.toUpperCase() != 'XX' &&
          !_blocked.hasMatch('$name $group $line') &&
          seen.add(line)) {
        final code = _country.firstMatch(a['tvg-id'] ?? '')?[1] ?? '';
        out.add(Channel(
            name,
            line,
            group,
            // Group result cached per group; the name pass runs
            // only for uncategorised groups, cached per name.
            catCache.putIfAbsent(group, () => categoryOf(group)) ==
                    'Uncategorized'
                ? nameCatCache.putIfAbsent(
                    (name, group), () => categoryFor(name, group))
                : catCache[group]!,
            (a['tvg-logo'] ?? '').trim(), code.toLowerCase(),
            (a['tvg-id'] ?? '').trim()));
      }
      info = null;
    }
  }
  // 2,405 of 16,515 built-in channels carry no tvg-logo, but ~280
  // of them are the same channel (quality/country variant) as one
  // that does. Fill from the playlist itself before giving up to
  // a letter placeholder; never invent a logo URL.
  // Hoisted patterns: key() runs twice per channel (~33k calls on
  // the built-in list) and built two fresh RegExps every call.
  // Channel names repeat across quality/country variants; the
  // two regex passes ran twice per channel (~33k calls).
  final keyCache = <String, String>{};
  String key(String name) => keyCache.putIfAbsent(
      name,
      () => name
          .toLowerCase()
          .replaceAll(_nameBracket, '')
          .replaceAll(_nameNonAlnum, ''));
  // Fill ONLY when unambiguous: the old first-logo-wins map put the
  // same (red) logo on different same-name channels from other
  // countries/variants. Same normalised name + same country (or a
  // country-less donor/recipient) with exactly ONE distinct logo.
  final byNameCountry = <(String, String), Set<String>>{};
  final byName = <String, Set<String>>{};
  for (final c in out) {
    if (!c.logo.startsWith('http')) continue;
    (byNameCountry[(key(c.name), c.country)] ??= {}).add(c.logo);
    (byName[key(c.name)] ??= {}).add(c.logo);
  }
  String? fillFor(Channel c) {
    final same = byNameCountry[(key(c.name), c.country)];
    if (same != null && same.length == 1) return same.single;
    if (c.country.isNotEmpty) {
      final noCountry = byNameCountry[(key(c.name), '')];
      if (noCountry != null && noCountry.length == 1) {
        return noCountry.single;
      }
      return null;
    }
    final all = byName[key(c.name)];
    return all != null && all.length == 1 ? all.single : null;
  }

  return [
    for (final c in out)
      if (c.logo.startsWith('http') || fillFor(c) == null)
        c
      else
        Channel(c.name, c.url, c.group, c.category, fillFor(c)!,
            c.country, c.tvgId)
  ];
}
