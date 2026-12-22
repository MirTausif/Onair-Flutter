import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'bridge.dart';

class Channel {
  const Channel(this.name, this.url, this.group, this.category, this.logo,
      [this.country = '']);
  final String name, url, group, category, logo, country;
}

class Library {
  Library(this.channels) {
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

Future<void> loadRecent() async {
  // Reload after the player closes: it also writes the history.
  _resume ??= AppLifecycleListener(onResume: loadRecent);
  try {
    final s = await getPref('recent');
    if (s == null) return;
    final known = {
      for (final c in library.value?.channels ?? <Channel>[]) c.url: c
    };
    recent.value = [
      for (final m in jsonDecode(s) as List)
        known[m['u']] ?? Channel(m['n'], m['u'], m['g'], m['c'], m['l'])
    ];
  } catch (e) {
    debugPrint('History load failed: $e');
  }
}

/// Opens the player and remembers the channel. Returns false when offline.
Future<bool> playChannel(List<Channel> list, int i) async {
  if (await netType() == 'Offline') return false;
  // Only nearby channels are sent: Android limits the message size.
  final from = i < 50 ? 0 : i - 50;
  final near = list.sublist(from, (i + 51).clamp(0, list.length));
  await play([for (final c in near) c.url], [for (final c in near) c.name],
      i - from);
  final ch = list[i];
  recent.value = [ch, ...recent.value.where((c) => c.url != ch.url)]
      .take(20)
      .toList();
  await setPref(
      'recent',
      jsonEncode([
        for (final c in recent.value)
          {'n': c.name, 'u': c.url, 'g': c.group, 'c': c.category, 'l': c.logo}
      ]));
  return true;
}

Future<void> loadLibrary() async {
  loadRecent();
  libraryError.value = false;
  library.value = null;
  try {
    final url = await getPref('playlist') ?? '';
    if (url.isNotEmpty) {
      try {
        library.value = Library(await fetchPlaylist(url));
        return;
      } catch (e) {
        debugPrint('Imported playlist failed, using built-in: $e');
      }
    }
    final data = await rootBundle.load('playlist.gz');
    final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    library.value = Library(await compute(_decode, bytes));
  } catch (e) {
    debugPrint('Playlist load failed: $e');
    libraryError.value = true;
  }
}

Future<List<Channel>> fetchPlaylist(String url) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  try {
    final res = await (await client.getUrl(Uri.parse(url))).close();
    if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
    final text =
        await res.transform(const Utf8Decoder(allowMalformed: true)).join();
    final list = await compute(parseM3u, text);
    if (list.isEmpty) throw const FormatException('No channels');
    return list;
  } finally {
    client.close();
  }
}

List<Channel> _decode(Uint8List bytes) =>
    parseM3u(utf8.decode(gzip.decode(bytes), allowMalformed: true));

// Adult entries are never loaded, including from imported playlists.
final _blocked = RegExp(
    r'xxx|mycam|\bmilf|porn|\badult|18\s*\+|\+\s*18|hentai|erotic|\bsex|\bjav|playboy|brazzers|redlight',
    caseSensitive: false);

// tvg-id looks like "Name.bd@SD": the two letters are the country.
final _country = RegExp(r'\.([a-zA-Z]{2})(?:@|$)');

const _countryList =
    'ae:UAE,af:Afghanistan,al:Albania,am:Armenia,ao:Angola,ar:Argentina,at:Austria,au:Australia,az:Azerbaijan,ba:Bosnia,bd:Bangladesh,be:Belgium,bg:Bulgaria,bh:Bahrain,bo:Bolivia,br:Brazil,by:Belarus,ca:Canada,cd:DR Congo,ch:Switzerland,ci:Ivory Coast,cl:Chile,cm:Cameroon,cn:China,co:Colombia,cr:Costa Rica,cu:Cuba,cy:Cyprus,cz:Czechia,de:Germany,dk:Denmark,do:Dominican Republic,dz:Algeria,ec:Ecuador,ee:Estonia,eg:Egypt,es:Spain,et:Ethiopia,fi:Finland,fr:France,ge:Georgia,gh:Ghana,gr:Greece,gt:Guatemala,hk:Hong Kong,hn:Honduras,hr:Croatia,ht:Haiti,hu:Hungary,id:Indonesia,ie:Ireland,il:Israel,in:India,iq:Iraq,ir:Iran,is:Iceland,it:Italy,jm:Jamaica,jo:Jordan,jp:Japan,ke:Kenya,kg:Kyrgyzstan,kh:Cambodia,kr:South Korea,kw:Kuwait,kz:Kazakhstan,la:Laos,lb:Lebanon,lk:Sri Lanka,lt:Lithuania,lu:Luxembourg,lv:Latvia,ly:Libya,ma:Morocco,md:Moldova,me:Montenegro,mk:North Macedonia,mm:Myanmar,mn:Mongolia,mt:Malta,mv:Maldives,mx:Mexico,my:Malaysia,mz:Mozambique,ng:Nigeria,ni:Nicaragua,nl:Netherlands,no:Norway,np:Nepal,nz:New Zealand,om:Oman,pa:Panama,pe:Peru,ph:Philippines,pk:Pakistan,pl:Poland,pr:Puerto Rico,ps:Palestine,pt:Portugal,py:Paraguay,qa:Qatar,ro:Romania,rs:Serbia,ru:Russia,rw:Rwanda,sa:Saudi Arabia,sd:Sudan,se:Sweden,sg:Singapore,si:Slovenia,sk:Slovakia,sn:Senegal,so:Somalia,sv:El Salvador,sy:Syria,th:Thailand,tj:Tajikistan,tm:Turkmenistan,tn:Tunisia,tr:Turkey,tt:Trinidad and Tobago,tw:Taiwan,tz:Tanzania,ua:Ukraine,ug:Uganda,uk:United Kingdom,us:United States,uy:Uruguay,uz:Uzbekistan,ve:Venezuela,vn:Vietnam,xk:Kosovo,ye:Yemen,za:South Africa,zm:Zambia,zw:Zimbabwe';
final _countries = {
  for (final e in _countryList.split(',')) e.split(':')[0]: e.split(':')[1]
};
String countryName(String code) => _countries[code] ?? code.toUpperCase();

final _attr = RegExp(r'([\w-]+)="([^"]*)"');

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
  final out = <Channel>[];
  final seen = <String>{};
  String? info;
  String extGroup = '';
  for (final raw in const LineSplitter().convert(text)) {
    final line = raw.trim();
    if (line.startsWith('#EXTINF')) {
      info = line;
      extGroup = '';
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
        out.add(Channel(name, line, group, categoryOf(group), a['tvg-logo'] ?? '',
            code.toLowerCase()));
      }
      info = null;
    }
  }
  return out;
}
