import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'bridge.dart';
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
    final next = [
      for (final m in saved)
        known[m['u']] ??
            Channel(m['n'] as String, m['u'] as String,
                '${m['g'] ?? ''}', '${m['c'] ?? ''}', '${m['l'] ?? ''}',
                '${m['co'] ?? ''}', '${m['tid'] ?? ''}')
    ];
    // Identical history must not notify: every resume rebuilt
    // Home's hero/recent/favourites listeners for no change.
    final prev = recent.value;
    var same = prev.length == next.length;
    for (var i = 0; same && i < next.length; i++) {
      final a = prev[i], b = next[i];
      same = a.url == b.url &&
          a.name == b.name &&
          a.group == b.group &&
          a.category == b.category &&
          a.logo == b.logo &&
          a.country == b.country &&
          a.tvgId == b.tvgId;
    }
    if (!same) recent.value = next;
  } catch (e) {
    debugPrint('History load failed: $e');
  }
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

Future<List<Channel>> _builtInChannels() async {
  final data = await rootBundle.load('playlist.gz');
  final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  return compute(_decode, bytes);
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
          _builtInChannels()
        else
          fetchPlaylist(link).catchError((Object e) {
            debugPrint('Imported playlist failed: $e');
            return <Channel>[];
          }),
    ]);
    for (final list in lists) {
      add(list);
    }
    // Nothing ticked, or nothing could be loaded: use the built-in list.
    if (merged.isEmpty) add(await _builtInChannels());
    final gone = await removedChannels();
    merged.removeWhere((c) => gone.contains(c.url));
    if (gen == _libraryGen) library.value = Library(merged);
  } catch (e) {
    debugPrint('Playlist load failed: $e');
    if (gen == _libraryGen) libraryError.value = true;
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

// Adult entries are never loaded, including from imported playlists.
final _blocked = RegExp(
    // sex\b / adult-swim guard: "Sexton" and "Adult Swim" are not adult.
    r'xxx|mycam|\bmilf|porn|\badult(?!\s*swim)|18\s*\+|\+\s*18|hentai|erotic|\bsex\b|\bjav|playboy|brazzers|redlight',
    caseSensitive: false);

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
  'Sports': r'sport',
  'News': r'news',
  'Music': r'music',
  'Movies': r'movie|cinema|film',
  'Anime': r'anime',
  'Kids': r'kid|child|cartoon|animation',
  'Religion': r'relig|islam|christ',
  'Documentary': r'documentary',
  'Education': r'educat',
  'Entertainment': r'entertain|comedy|series',
  'Lifestyle': r'lifestyle|fashion',
  'Culture': r'culture',
  'Travel': r'travel',
  'Food': r'food|cook',
  'Information': r'info|weather|legislat',
  'International': r'international',
  'General': r'general',
};
final _compiled = _rules.map((k, v) => MapEntry(k, RegExp(v, caseSensitive: false)));

String categoryOf(String group) {
  for (final e in _compiled.entries) {
    if (e.value.hasMatch(group)) return e.key;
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
    } else if (line.isNotEmpty && !line.startsWith('#') && info != null) {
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
            catCache.putIfAbsent(group, () => categoryOf(group)),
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
  final byName = <String, String>{};
  for (final c in out) {
    if (c.logo.startsWith('http')) byName.putIfAbsent(key(c.name), () => c.logo);
  }
  return [
    for (final c in out)
      if (c.logo.startsWith('http') || byName[key(c.name)] == null)
        c
      else
        Channel(c.name, c.url, c.group, c.category, byName[key(c.name)]!,
            c.country, c.tvgId)
  ];
}
