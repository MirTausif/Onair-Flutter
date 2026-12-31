import 'dart:async';
import 'dart:io' show gzip;
import 'dart:math' show Random;
import 'dart:typed_data' show Uint8List;

import 'package:flutter/material.dart';
import 'bridge.dart';
import 'data.dart';
import 'dart:convert';
import 'epg.dart';
import 'playlists.dart';
import 'channel.dart' show ChannelLogo;
import 'net_image.dart' show DiskImage;
import 'theme.dart';
import 'scanner.dart';
import 'adult.dart' show AdultGate, askAdultPin;
import 'i18n.dart' show tr;
import 'onair_tv_pools.dart';
import 'onair_tv_logos.dart';
import 'youtube.dart' show fetchYouTubePlaylist, playYouTubePool;
import 'adult_fetch.dart'
    show
        AdultServer,
        AdultSite,
        JavAirChannel,
        JavCatalogue,
        JavAirSlot,
        JavItem,
        JavSource,
        adultGet,
        allAdultSites,
        genericAdultList,
        javAirChannels,
        javAirNow,
        javAirQueueFromNow,
        parseListing,
        resolveJavAirEntry,
        resolveServers,
        setLearnedDurationsJson;
import 'voice_input.dart';

final gridLayout = ValueNotifier(true);
final dataSaver = ValueNotifier(false);
final catNames = ValueNotifier<Map<String, String>>({});
String catName(String key) => catNames.value[key] ?? key;
String fmtCount(int n) => n.toString().replaceAllMapped(RegExp(r'(\d)(?=(\d{3})+$)'), (m) => '${m[1]},');

// The playlist has no language field, so it is estimated from the country.
const _languageCountries = {
  'Bangla': ['bd'],
  'Hindi': ['in'],
  'English': ['us', 'uk', 'au', 'nz', 'ie', 'ca'],
  'Arabic': ['ae', 'sa', 'eg', 'iq', 'jo', 'kw', 'lb', 'ly', 'ma', 'om', 'qa', 'sy', 'ye', 'dz', 'tn', 'sd', 'bh', 'ps'],
  'Spanish': ['es', 'mx', 'ar', 'co', 'cl', 'pe', 've', 'ec', 'do', 'bo', 'uy', 'py', 'cr', 'gt', 'hn', 'ni', 'pa', 'sv', 'cu'],
  'French': ['fr', 'sn', 'ci', 'cm'],
  'German': ['de', 'at'],
  'Russian': ['ru', 'by', 'kz'],
  'Turkish': ['tr'],
  'Urdu': ['pk'],
  'Chinese': ['cn', 'tw', 'hk'],
  'Japanese': ['jp'],
  'Korean': ['kr'],
  'Portuguese': ['pt', 'br'],
};

/// One canonical country code per channel: playlists mix case
/// ('BD'/'bd') and UK/GB for the same country, which split the
/// filter picker into duplicate rows with split counts.
String _countryCode(Channel c) {
  final code = c.country.trim().toLowerCase();
  return code == 'gb' ? 'uk' : code;
}

bool _viewPrefsBusy = false;

/// Reads the saved "Channel layout" and "Data saver" settings.
/// Live init + Settings init both called this: prefs + EPG guide
/// loaded twice at startup. In-flight calls now share one run.
Future<void> loadViewPrefs() async {
  if (_viewPrefsBusy) return;
  _viewPrefsBusy = true;
  try {
    await _loadViewPrefs();
  } finally {
    _viewPrefsBusy = false;
  }
}

Future<void> _loadViewPrefs() async {
  gridLayout.value = await getPref('layout') != 'list';
  dataSaver.value = await getPref('dataSaver') == '1';
  try {
    catNames.value = Map<String, String>.from(
        jsonDecode(await getPref('catNames') ?? '{}'));
  } catch (_) {}
  await loadGuide();
}

const _icons = {
  'Sports': Icons.sports_basketball,
  'News': Icons.article_outlined,
  'Music': Icons.music_note,
  'Movies': Icons.movie_outlined,
  'Anime': Icons.auto_awesome,
  'Kids': Icons.sentiment_satisfied_alt,
  'Religion': Icons.account_balance,
  'Documentary': Icons.videocam_outlined,
  'Education': Icons.school_outlined,
  'Entertainment': Icons.star_border,
  'Lifestyle': Icons.favorite_border,
  'Culture': Icons.palette_outlined,
  'Travel': Icons.near_me_outlined,
  'Food': Icons.restaurant,
  'Information': Icons.info_outline,
  'International': Icons.public,
  'General': Icons.tv,
  'Adult': Icons.no_adult_content,
};

// ONE pattern, owned by data.dart (parse/Recent/Live): a second
// wider copy here hid Dorcel TV from Live only, so Home said
// 16,515 and Live 16,514 for the same library.
final _adultChannel = adultChannelPattern;

// Cached per Channel object: the adult regex + string build ran
// over the whole playlist (16k) on every Live rebuild — every
// favorite tap, scan-status tick and search debounce.
final _adultCache = Expando<bool>('adultChannel');
final _lowerCache = Expando<String>('lowerName');

bool _isAdultChannel(Channel c) => _adultCache[c] ??=
    _adultChannel.hasMatch('${c.name} ${c.group} ${c.category}');

String _lowerName(Channel c) => _lowerCache[c] ??= c.name.toLowerCase();

/// Old-app Adult live category: 107 channels (group XXX 92 + XX 15,
/// Brazzers/Babes/Extasy...). The new playlist.gz was stripped of
/// them (16,515 rows vs old inbuilt 16,645) and data.dart parseM3u
/// blocks adult rows from every playlist, so no Adult category
/// could ever appear even with 18+ ON — the tile, All, search and
/// filter counts all derive from that library. The exact old
/// EXTINF rows (name/group/tvg-logo/url, gzip+base64 like the old
/// inbuilt playlist) live here until playlist.gz + data.dart carry
/// them again. Decoded lazily and ONLY while AdultGate is open;
/// deduped against the library by url so a restored playlist
/// cannot double them. 25 rows carry a playlist logo, the rest
/// keep the letter placeholder (never an invented logo).
const _adultM3uGz =
    'H4sIAIEPLGsC/72ZXW/TMBSG7/kV1bhlqQYXTEhcDPbBxAZoq2BcTU7ipmb5KLZTmv167LRb3eT4'
    'E5mLTapy+uStfezz2ufl2d3s8sv5u8OjSUGbdnnICS/x+4O7u7uDVx8oenzElL1YcL58N50eHyev'
    'j14nb5Ojo2lJVnjKMeP36TbqfpHfL/Aqmy5L1JWE8aR60x6/eGl8A0qxDY+YiAmBn605Yp2ZjvuY'
    'EPopZoRiMz3vY4K002ZtUS4iQslrB/Y6iH7a0AyXllHpY0LoV7gxo0vcBHInF02ZW+GFCAp5wQ1G'
    'JeHd5DOpC0u+003og4y8ZwEz0LIHy/iLiBDydfcRVbPvkxnG9eSC0HLzS5h4kYQnVZehiq+SrKnE'
    'i3Dtgby+vDrXwypSzj1gP5u2LmwCOxnkoxDxdrvcQV5KCvE15kE8oSi1qUQixgN5ljZ1Z2NiGeSj'
    'kxFknW8kgzygH2hbY86xjZtu4zzQV4iTGtnAZR/lgf2xIHa5f2SQzzCUTZ3bB6GP8pmyGpWGuRJP'
    'fTSSQuQAs4okBWI++d/zJre/W0K5Hsv65x7YW7Fz2hcB66N81j/OSVvZsFUf5ZcAf341qXHuZYAD'
    'UvybXImvTwT5ucbI7T0hS74S9TwRK6l/gaAzR+DzxgyxHPdlyZFJdEqyBy1LpE8unnvgZmK7NeEc'
    't2OJO8ecsIUWNu8fO7K+NbRmHFEtbbkN8PipYvmZfqnbupOwy5pjSlFGUKkFkl2Ma9b1e6k+5Vy3'
    '2n74vn43jNzKddCUZQUOmteqkoZHi3J0OpLzCdE8a3aHhhFrsQ1w5H1sswfFtY5w2ea5669cUIxZ'
    'U+nl8acIR+JNy6Qt0PLo5rlrlmGWmmjl5rmrtqYt9CueyqeOpAtUF6n408KKbYAj77l4QyzH2t1n'
    'R1MtiVx7jX7Msl2M68raGjL90nJ3bNuVKryNaaG6WZ/NTHSGSRhXe74qDktxpnt/8FR+50RkUYLy'
    'tuTyy5shf/okPiS/lsUB8PYTGXP9ppUle1yEs7weMLVVOJIktYyP1YB1PJKSoREYq9E5gYiCVCsB'
    'CgK9RCRB+2ZkLEfjRiKpGdqZsR6tn4k4YYohAucLckSR5ACWaizJ5Kli7UJ7pgzYgmBXFiuNdrYO'
    'yqDVf0uefWMIJI/GGUbSo1rLsRjQW0ZSMjSnYzVadxpJ0cDejgXp/G2suRoaZGDCtA45kqaBxR4r'
    '0nnsWLvOvkkHth2NS481PqrNB0YH9PmRtAwPCmM52pNCJEXqUWOsBjxrxFrr48MKsN4Np5VY9WJw'
    '3AEKhu68E6+CKQcmsIBBJ6ZoOd2Z0vm/nblOzLuga3viBucziuZzko3qYX8zS3HON8+Tdffoc1+j'
    'kAHHCMH97uEU/r7zg9DON3IqdX9nB7HONzAK91ocPk1Qx0tmhTg8skBUj0tYlbxzsTB05ccbVG+I'
    '6X5HpnBVVwlBHe8sVeLQ+4BYj/tBhT040EFk50vuAVa9adBwHbsOA7B6Y6ABO/YfFPDA8EJc9ytd'
    'hbt/owBh3TocQL8+tF0PNtb/oa+ubauHdtX1TfXgnrq+pR7cUTc21P+ln25op4d30/XN9OBeuqGV'
    'Ht5JBxrpoX10Uxs9vItuaKKH99ANLfTwDrqhgR7eP4fb59bu+V/WlxDf7CgAAA==';
List<Channel>? _adultParsed;
Library? _adultLib;
List<Channel> _adultLive = const [];

List<Channel> _adultChannels(Library lib) {
  // Open, not merely enabled: with 18+ ON but the PIN still locked
  // this decoded the 107 and the Categories tile showed the count
  // before any PIN. Locked, nothing adult is decoded or counted.
  if (!AdultGate.open) return const [];
  if (identical(_adultLib, lib)) return _adultLive;
  _adultLib = lib;
  try {
    _adultParsed ??= _parseAdultM3u();
  } catch (_) {
    _adultParsed = const [];
  }
  final known = {for (final c in lib.channels) c.url};
  _adultLive = [
    for (final c in _adultParsed!)
      if (!known.contains(c.url)) c
  ];
  return _adultLive;
}

List<Channel> _parseAdultM3u() {
  final text = utf8.decode(gzip.decode(base64Decode(_adultM3uGz)));
  final attr = RegExp(r'([\w-]+)="([^"]*)"');
  final out = <Channel>[];
  String? info;
  for (final raw in const LineSplitter().convert(text)) {
    final line = raw.trim();
    if (line.startsWith('#EXTINF')) {
      info = line;
    } else if (line.isNotEmpty && !line.startsWith('#') && info != null) {
      final a = {for (final m in attr.allMatches(info)) m[1]!: m[2]!};
      final comma = info.indexOf(',', info.lastIndexOf('"') + 1);
      final name = comma < 0 ? '' : info.substring(comma + 1).trim();
      if (name.isNotEmpty) {
        out.add(Channel(name, line, a['group-title'] ?? 'XXX', 'Adult',
            (a['tvg-logo'] ?? '').trim()));
      }
      info = null;
    }
  }
  return out;
}

/// OnairTV's own virtual channels (old app onair:// pools). One
/// list for the header count and the OnairTV page, so the count
/// can never drift from the rows actually shown.
/// Exact old-app OnairTV cards (build-91 onair:// ids + display
/// names as Ruposh's screenshots): 7 virtual pool channels, then
/// the 4 JAVair channels in the SAME OnairTV list (11 total) while
/// 18+ is enabled — never a separate JAVair page to hunt for.
const _onairCards = <({String id, String name, String pool})>[
  (id: 'gaan-bangla', name: 'Gaan Bangla TV', pool: 'GaanBangla'),
  (id: 'pabna', name: 'Pabna Cable Vision', pool: 'Pabna'),
  (id: 'mastiii', name: 'Mastiii', pool: 'Mastiii'),
  (id: 'mtunes', name: 'MTunes', pool: 'MTunes'),
  (id: 'chillpill-japan', name: 'ChillPill Japan', pool: 'ChillPill Japan'),
  (id: 'editv', name: 'editv', pool: 'editv'),
  (id: 'phonk-hub', name: 'Phonk Hub', pool: 'Phonk Hub'),
];

/// OnairTV count shown in the header + Categories tile: 11 with
/// 18+ enabled (JAVair included, PIN asked on tap like the Adult
/// tile), 7 with 18+ off (no JAVair leak).
int get _onairTvCount =>
    _onairCards.length +
    (AdultGate.enabled.value ? javAirChannels.length : 0);

class LiveScreen extends StatefulWidget {
  const LiveScreen({super.key});
  @override
  State<LiveScreen> createState() => _LiveScreenState();
}

class _LiveScreenState extends State<LiveScreen> {
  final search = TextEditingController();
  final _filterSearch = TextEditingController();
  String _q = '';
  bool showCategories = false, favOnly = false;
  bool ok18 = false, onairTv = false;
  bool get grid => gridLayout.value;
  String? category, country, language;
  // Filtered-list cache: the chain below ran up to 6 passes over
  // ~16k channels on EVERY ListenableBuilder rebuild — guide,
  // scan-status and favourite ticks included, even when no filter
  // input had changed. Keyed by every input (favourites/scan maps
  // are replaced, never mutated, so identity is a valid version).
  Object? _filterKey;
  List<Channel>? _filterCache;

  Future<void> _renameCategory(String key) async {
    final text = TextEditingController(text: catName(key));
    final name = await showGlassDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Rename category'),
        content: TextField(controller: text),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, key),
              child: const Text('Reset')),
          FilledButton(
              onPressed: () => Navigator.pop(c, text.text.trim()),
              child: const Text('Save')),
        ],
      ),
    );
    text.dispose();
    if (name == null || name.isEmpty) return;
    final next = {...catNames.value, key: name};
    if (name == key) next.remove(key);
    catNames.value = next;
    await setPref('catNames', jsonEncode(next));
  }

  Timer? _debounce;
  Timer? _epgTick;

  /// Chip tap wins over a pending search debounce: typing, then
  /// tapping Categories within 250ms, flipped back to the channel
  /// list when the debounce fired after the tap.
  void _chipTap(void Function() fn) {
    _debounce?.cancel();
    setState(fn);
  }

  /// Now/Next titles are computed in build; without a tick they
  /// stayed stale past the programme boundary (and after returning
  /// from the player) until some unrelated rebuild. One rebuild a
  /// minute, only when a guide exists; the filter cache makes it
  /// cheap even while the tab is hidden.
  void _scheduleEpgTick() {
    final now = DateTime.now();
    _epgTick = Timer(
        Duration(seconds: 61 - now.second, milliseconds: -now.millisecond),
        () {
      if (!mounted) return;
      if (guide.value.isNotEmpty) setState(() {});
      _scheduleEpgTick();
    });
  }

  void _gateChanged() {
    if (!mounted) return;
    setState(() {
      ok18 = AdultGate.open;
      if (!ok18) {
        if (category == 'Adult') category = null;
      }
    });
  }

  /// JAVair logos (JAVAIR_LOGOS in indian-logos.js) come from the same
  /// parsed catalogue the Adult hub uses. Loaded lazily, only after the
  /// 18+ gate is ON and the JAVair list is opened — never before.
  void _loadJavAirLogos() {
    if (!AdultGate.open) return;
    getPref('learnedDurations').then((String? raw) {
      setLearnedDurationsJson(raw);
      if (mounted && ok18) setState(() {});
    });
    if (JavCatalogue.instance.javAirLogos.isNotEmpty) return;
    JavCatalogue.instance.load().then((_) {
      if (mounted && ok18) setState(() {});
    });
  }

  final _logoBytes = <String, Uint8List>{};
  final _playlistRows = <(Library, String), Channel?>{};

  Widget _javAirLogo(String id) {
    final data = JavCatalogue.instance.javAirLogos[id] ?? '';
    if (data.isEmpty) return const Icon(Icons.live_tv, size: 40);
    try {
      // Cached bytes: fresh base64Decode per build made a new
      // MemoryImage provider every time, re-decoding the logo.
      final bytes =
          _logoBytes[id] ??= base64Decode(data.split(',').last);
      return Image.memory(bytes,
          cacheWidth: 192,
          width: 96,
          height: 48,
          fit: BoxFit.contain,
          errorBuilder: (_, __, ___) =>
              const Icon(Icons.live_tv, size: 40));
    } catch (_) {
      return const Icon(Icons.live_tv, size: 40);
    }
  }

  @override
  void initState() {
    super.initState();
    loadViewPrefs();
    ok18 = AdultGate.open;
    AdultGate.enabled.addListener(_gateChanged);
    AdultGate.unlockTick.addListener(_gateChanged);
    _scheduleEpgTick();
  }

  @override
  void dispose() {
    AdultGate.enabled.removeListener(_gateChanged);
    AdultGate.unlockTick.removeListener(_gateChanged);
    _debounce?.cancel();
    _epgTick?.cancel();
    search.dispose();
    _filterSearch.dispose();
    super.dispose();
  }

  /// Channels before the hide-dead/favourite/country/language/
  /// search filters. Adult rows join All and their own category
  /// only while the gate is open; closed, they are in no list,
  /// count or search result here.
  List<Channel> _baseChannels(Library lib) {
    if (category == 'Adult') {
      return ok18 ? _adultChannels(lib) : const [];
    }
    final base = category == null
        ? lib.channels
        : lib.categories[category] ?? lib.channels;
    if (!ok18 || category != null) return base;
    final adult = _adultChannels(lib);
    return adult.isEmpty ? base : [...base, ...adult];
  }

  bool _opening = false;

  Future<void> _open(List<Channel> list, int i) async {
    if (_opening || i < 0 || i >= list.length) return;
    if (_isAdultChannel(list[i]) && !AdultGate.open) return;
    _opening = true; // double tap launched the player twice
    try {
      await _openOnce(list, i);
    } finally {
      _opening = false;
    }
  }

  Future<void> _openOnce(List<Channel> list, int i) async {
    if (!await playChannel(list, i) && mounted) {
      final offline = await netType() == 'Offline';
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(offline
              ? tr('No internet connection')
              : tr('This channel has no direct stream'))));
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([
          library,
          libraryError,
          favorites,
          scanStatus,
          hideDead,
          gridLayout,
          dataSaver,
          catNames,
          guide
        ]),
        builder: (context, _) {
          final lib = library.value;
          if (lib == null) {
            return Center(
                child: libraryError.value
                    ? const TextButton(
                        onPressed: loadLibrary, child: Text('Retry'))
                    : const CircularProgressIndicator());
          }
          final q = _q;
          // Objects, not identityHashCode: a hash can be reused by
          // a new library/map after the old one is GC'd, serving
          // the stale filtered list. Record equality compares
          // these by identity (no == override on them).
          final filterKey = (
            lib,
            category,
            ok18,
            hideDead.value,
            scanStatus.value,
            favOnly,
            favorites.value,
            country,
            language,
            q,
          );
          List<Channel> list;
          if (_filterKey == filterKey && _filterCache != null) {
            list = _filterCache!;
          } else {
            _filterKey = filterKey;
            list = _baseChannels(lib);
            if (!ok18) {
              list = list.where((c) => !_isAdultChannel(c)).toList();
            }
            if (hideDead.value) {
              list =
                  list.where((c) => scanStatus.value[c.url] != false).toList();
            }
            if (favOnly) {
              list =
                  list.where((c) => favorites.value.contains(c.url)).toList();
            }
            if (country != null) {
              list = list.where((c) => _countryCode(c) == country).toList();
            }
            if (language != null) {
              final codes = _languageCountries[language]!;
              list =
                  list.where((c) => codes.contains(_countryCode(c))).toList();
            }
            if (q.isNotEmpty) {
              list = list.where((c) => _lowerName(c).contains(q)).toList();
            }
            _filterCache = list;
          }
          final pad = MediaQuery.paddingOf(context);
          // Full-screen scroll: search/List/Filter/refresh, the
          // playlist dropdown and the All/Categories chips are a
          // header sliver in the same CustomScrollView as the
          // channels, so they scroll up with the content instead
          // of staying fixed and blocking the top of the screen.
          return Column(children: [
            Expanded(
              child: CustomScrollView(
                cacheExtent: 600,
                slivers: [
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(14, pad.top + 12, 14, 0),
                    sliver: SliverToBoxAdapter(
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            // Search gets the full row: sharing it with
                            // List/Filter/refresh squeezed the field to
                            // ~110dp and the hint showed as "Sea…".
                            Row(children: [
                              Expanded(
                                child: TextField(
                                  controller: search,
                                  onChanged: (_) {
                                    // Debounced: re-filtering the whole playlist on
                                    // every keystroke was the Live tab's typing lag.
                                    _debounce?.cancel();
                                    _debounce = Timer(const Duration(milliseconds: 250),
                                        () {
                                      final next = search.text.trim().toLowerCase();
                                      if (mounted && next != _q) {
                                        setState(() {
                                          _q = next;
                                          showCategories = false;
                                        });
                                      }
                                    });
                                  },
                                  decoration: InputDecoration(
                                    hintText: 'Search channels',
                                    prefixIcon: const Icon(Icons.search),
                                    isDense: true,
                                    suffixIcon: VoiceMicButton(
                                        controller: search,
                                        mode: VoiceMode.search,
                                        size: 34,
                                        iconSize: 19,
                                        onSearch: (v) {
                                          _debounce?.cancel();
                                          final next =
                                              v.trim().toLowerCase();
                                          if (mounted && next != _q) {
                                            setState(() {
                                              _q = next;
                                              showCategories = false;
                                            });
                                          }
                                        }),
                                  ),
                                ),
                              ),
                              const IconButton(
                                tooltip: 'Refresh',
                                icon: Icon(Icons.refresh),
                                onPressed: loadLibrary,
                              ),
                            ]),
                            const SizedBox(height: 8),
                            Row(children: [
                              OutlinedButton(
                                onPressed: () {
                                  gridLayout.value = !grid;
                                  setPref('layout', grid ? 'grid' : 'list');
                                },
                                child: Text(grid ? 'List' : 'Grid'),
                              ),
                              const SizedBox(width: 6),
                              OutlinedButton(
                                onPressed: () => _filter(lib),
                                child: Text('Filter${(country==null?0:1)+(language==null?0:1)==0?'':' · ${(country==null?0:1)+(language==null?0:1)}'}'),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: OutlinedButton(
                                  onPressed: _playlists,
                                  child: const Row(children: [
                                    Expanded(
                                        child: Text('Onair Playlist',
                                            maxLines: 1,
                                            overflow:
                                                TextOverflow.ellipsis)),
                                    Icon(Icons.expand_more, size: 18),
                                  ]),
                                ),
                              ),
                            ]),
                            const SizedBox(height: 8),
                            Wrap(spacing: 8, children: [
                              ChoiceChip(
                                label: const Text('All'),
                                selected: !showCategories && !favOnly && category == null,
                                onSelected: (_) => _chipTap(() {
                                  category = null;
                                  showCategories = favOnly = false;
                                  onairTv = false;
                                }),
                              ),
                              ChoiceChip(
                                label: Text(category == null ? 'Categories' : catName(category!)),
                                selected: showCategories || category != null,
                                onSelected: (_) => _chipTap(() {
                                  showCategories = true;
                                  favOnly = false;
                                  onairTv = false;
                                }),
                              ),
                            ]),
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              child: Text(
                                  style: TextStyle(
                                      fontSize: 13,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant),
                                  showCategories
                                  // Visible categories only: adult-only ones are
                                  // hidden from the grid while the gate is OFF,
                                  // so the raw map length overstated the count.
                                  ? '${lib.categories.values.where((v) => ok18 || v.any((c) => !_isAdultChannel(c))).length + (AdultGate.enabled.value ? 1 : 0)} categories'
                                  : onairTv
                                          ? 'OnairTV · $_onairTvCount channels'
                                          : '${country == null ? '' : '${countryName(country!)} · '}${fmtCount(list.length)} channels'),
                            ),
                          ]),
                    ),
                  ),
                  SliverPadding(
                    padding:
                        EdgeInsets.fromLTRB(14, 0, 14, pad.bottom + 22),
                    sliver: onairTv
                        ? _onairTv(lib)
                        : showCategories
                            ? _categories(lib)
                            : _list(list),
                  ),
                ],
              ),
            ),
          ]);
        },
      );

  void _playlists() => showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (sheet) => SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
              14, 16, 14, 16 + MediaQuery.viewInsetsOf(sheet).bottom),
          child: const PlaylistSettings(),
        ),
      );

  /// Old-app filter sheet: Filter channels -> Country / Language
  /// rows -> picker page (Back / title / Clear, search, counts,
  /// check on selected) -> white "Show N channels" pill.
  Future<void> _filter(Library lib) async {
    // Same base as the channel list (category, 18+ gate, hide-dead,
    // favourites, search): picker counts and the "Show N" pill
    // must equal the list actually shown after applying. Before,
    // country/language rows counted adult channels the gate hides
    // and ignored the other filters, so counts never matched.
    final base = _baseChannels(lib)
        .where((c) =>
            (ok18 || !_isAdultChannel(c)) &&
            (!hideDead.value || scanStatus.value[c.url] != false) &&
            (!favOnly || favorites.value.contains(c.url)) &&
            (_q.isEmpty || _lowerName(c).contains(_q)))
        .toList();
    final codes = <String>{
      for (final c in base)
        if (_countryCode(c).isNotEmpty) _countryCode(c)
    }.toList()
      ..sort((a, b) => countryName(a).compareTo(countryName(b)));
    var page = 0; // 0 menu, 1 country, 2 language
    var find = '';
    String? co = country, la = language;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      showDragHandle: false,
      builder: (sheet) => GlassSheet(
        radius: 26,
        topOnly: true,
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius:
                const BorderRadius.vertical(top: Radius.circular(26)),
            color: Theme.of(sheet).bottomSheetTheme.backgroundColor,
          ),
          child: StatefulBuilder(builder: (sheet, set) {
        // One pass per sheet rebuild: country counts respect the
        // chosen language, language counts the chosen country,
        // and `shown` is exactly the applied list length.
        final countryCounts = <String, int>{};
        final languageCounts = <String, int>{};
        var shown = 0;
        for (final c in base) {
          final code = _countryCode(c);
          final langOk =
              la == null || _languageCountries[la]!.contains(code);
          final countryOk = co == null || code == co;
          if (langOk && code.isNotEmpty) {
            countryCounts[code] = (countryCounts[code] ?? 0) + 1;
          }
          if (countryOk) {
            for (final e in _languageCountries.entries) {
              if (e.value.contains(code)) {
                languageCounts[e.key] = (languageCounts[e.key] ?? 0) + 1;
              }
            }
          }
          if (langOk && countryOk) shown++;
        }
        Widget showPill() => Padding(
              padding: const EdgeInsets.only(top: 10),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(
                  style: FilledButton.styleFrom(
                      backgroundColor: Colors.white,
                      foregroundColor: Colors.black,
                      padding: const EdgeInsets.symmetric(vertical: 14)),
                  onPressed: () {
                    setState(() { country = co; language = la; showCategories = false; });
                    Navigator.pop(sheet);
                  },
                  child: Text('Show ${fmtCount(shown)} channels'),
                ),
              ),
            );
        if (page == 0) {
          return Padding(
            padding: EdgeInsets.fromLTRB(14, 14, 14, 14 + MediaQuery.viewInsetsOf(sheet).bottom),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Filter channels', style: TextStyle(fontSize: 13)),
              ListTile(
                title: const Text('Country'),
                trailing: Text(co == null ? 'All' : countryName(co!)),
                onTap: () => set(() { page = 1; find = ''; _filterSearch.clear(); }),
              ),
              ListTile(
                title: const Text('Language'),
                trailing: Text(la ?? 'All'),
                onTap: () => set(() { page = 2; find = ''; _filterSearch.clear(); }),
              ),
              showPill(),
            ]),
          );
        }
        final isCountry = page == 1;
        final items = isCountry
            ? codes.where((c) => countryName(c).toLowerCase().contains(find)).toList()
            : _languageCountries.keys.where((l) => l.toLowerCase().contains(find)).toList();
        return Padding(
          padding: EdgeInsets.fromLTRB(14, 14, 14, MediaQuery.viewInsetsOf(sheet).bottom),
          child: Column(children: [
            Row(children: [
              OutlinedButton(onPressed: () => set(() => page = 0), child: const Text('‹ Back')),
              Expanded(child: Text(isCountry ? 'Country' : 'Language',
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700))),
              OutlinedButton(
                  onPressed: () => set(() { if (isCountry) { co = null; } else { la = null; } }),
                  child: const Text('Clear')),
            ]),
            const SizedBox(height: 8),
            TextField(
              controller: _filterSearch,
              decoration: InputDecoration(
                  hintText: isCountry ? 'Search country' : 'Search language',
                  isDense: true,
                  suffixIcon: VoiceMicButton(
                      controller: _filterSearch,
                      mode: VoiceMode.search,
                      size: 34,
                      iconSize: 19,
                      onSearch: (v) =>
                          set(() => find = v.trim().toLowerCase()))),
              onChanged: (v) => set(() => find = v.trim().toLowerCase()),
            ),
            Expanded(
              child: ListView.builder(
                addAutomaticKeepAlives: false,
                itemCount: items.length,
                itemBuilder: (_, i) {
                  final v = items[i];
                  final n = isCountry
                      ? countryCounts[v] ?? 0
                      : languageCounts[v] ?? 0;
                  final selected = isCountry ? v == co : v == la;
                  return ListTile(
                    shape: const StadiumBorder(),
                    selectedTileColor: Theme.of(sheet)
                        .colorScheme
                        .onSurface
                        .withValues(alpha: .09),
                    selected: selected,
                    title: Text(isCountry ? countryName(v) : v),
                    subtitle: Text(n == 1 ? '1 channel' : '${fmtCount(n)} channels'),
                    trailing: selected ? const Icon(Icons.check) : null,
                    onTap: () => set(() { if (isCountry) { co = v; } else { la = v; } }),
                  );
                },
              ),
            ),
            showPill(),
            const SizedBox(height: 12),
          ]),
        );
          }),
        ),
      ),
    );
  }

  // Screenshot 20-21: OnairTV's own channels first (matched by name in
  // the playlist), JAVair entries only when 18+ is ON.
  String _virtualBusy = '';
  bool _javLogosAsked = false;

  /// OnairTV virtual channel tap: old-app YouTube pool ->
  /// shuffled batch -> native player queue (youtube.dart
  /// playYouTubePool). Playlist pools fetch one playlist (two
  /// for GaanBangla's 13) and merge; embedded pools shuffle ids.
  /// Nothing playable = honest snackbar, never a fake player.
  Future<void> _playVirtual(String name) async {
    if (_virtualBusy.isNotEmpty) return;
    // Pabna 01:00-04:00 Dhaka adult mode (old gbOpen: pcAdult()
    // && S.adult -> paOpen). Both conditions or the normal
    // 150-id pool below — 18+ off never fetches adult content.
    if (name == 'Pabna' &&
        pabnaAdultNow() &&
        AdultGate.enabled.value) {
      await _playPabnaAdult();
      return;
    }
    setState(() => _virtualBusy = name);
    try {
      final rnd = Random();
      List<({String id, String title})> pool = const [];
      Future<List<({String id, String title})>> fromPlaylists(
          List<String> playlists, int take,
          {bool shufflePool = true}) async {
        final shuffled = [...playlists]..shuffle(rnd);
        // Parallel fetch + dedupe by id (old app merged every
        // playlist in the pool, first non-empty unblocked start).
        final lists = await Future.wait(
            shuffled.take(take).map(fetchYouTubePlaylist));
        final seen = <String>{};
        final out = <({String id, String title})>[];
        for (final list in lists) {
          for (final v in list) {
            final id = '${v['videoId']}';
            if (seen.add(id)) {
              out.add((id: id, title: '${v['title'] ?? ''}'));
            }
          }
        }
        return shufflePool ? (out..shuffle(rnd)) : out;
      }

      // Old gbPlan: an intro/CM clip between programme items.
      List<({String id, String title})> withBreaks(
          List<({String id, String title})> songs,
          List<({String id, String title})> breaks,
          int every) {
        if (breaks.isEmpty || songs.isEmpty) return songs;
        final out = <({String id, String title})>[];
        var b = 0;
        for (var i = 0; i < songs.length; i++) {
          out.add(songs[i]);
          if ((i + 1) % every == 0 && i + 1 < songs.length) {
            out.add(breaks[b++ % breaks.length]);
          }
        }
        return out;
      }

      List<({String id, String title})> fromIds(List<String> ids) =>
          ([...ids]..shuffle(rnd))
              .take(24)
              .map((id) => (id: id, title: ''))
              .toList();

      switch (name) {
        case 'GaanBangla':
          // Old gbMode: main 05-12/16-23 Dhaka, logo otherwise.
          final hour = (DateTime.now().toUtc().hour + 6) % 24;
          final main = (hour >= 5 && hour < 12) ||
              (hour >= 16 && hour < 23);
          pool = await fromPlaylists(
              main ? gaanBanglaPlaylists : gaanBanglaLogoPlaylists,
              main ? gaanBanglaPlaylists.length : 1);
          if (pool.isEmpty && !main) {
            pool = await fromPlaylists(
                gaanBanglaPlaylists, gaanBanglaPlaylists.length);
          }
          // Intro clip between every song (old gbPlan).
          final intro =
              await fromPlaylists(gaanBanglaIntroPlaylists, 1);
          pool = withBreaks(pool.take(12).toList(), intro, 1);
        case 'MTunes':
          pool = await fromPlaylists(mTunesPlaylists, 1);
        case 'ChillPill Japan':
          // Deterministic clock schedule (old cpjAt): the show on
          // air now by Dhaka day/hour/week, chart shows in reverse
          // playlist order, CM break after every 5 songs.
          final show = chillPillNow();
          pool = show.playlistId.isEmpty
              ? await fromPlaylists(chillPillPlaylists, 1)
              : await fromPlaylists([show.playlistId], 1,
                  shufflePool: !show.chart);
          if (show.chart) pool = pool.reversed.toList();
          final cms = ([...chillPillCmIds]..shuffle(rnd))
              .take(4)
              .map((id) => (id: id, title: ''))
              .toList();
          pool = withBreaks(pool.take(15).toList(), cms, 5);
        case 'editv':
          pool = fromIds(editvVideoIds);
        case 'Phonk Hub':
          pool = fromIds(phonkVideoIds);
        case 'Pabna':
          pool = fromIds(pabnaVideoIds);
        case 'Mastiii':
          pool = fromIds(mastiiiVideoIds);
      }
      // Channel identity for the native in-player overlay
      // animation (old gbShowOv/edDeco/pkDeco): card id + exact
      // embedded logo + editv/Phonk premium title map. GaanBangla
      // shows its logo only in logo mode (old gbLoopText), so
      // that mode gets its own overlay id.
      var overlayId = '';
      for (final c in _onairCards) {
        if (c.pool == name) overlayId = c.id;
      }
      if (name == 'GaanBangla') {
        final hour = (DateTime.now().toUtc().hour + 6) % 24;
        final mainMode =
            (hour >= 5 && hour < 12) || (hour >= 16 && hour < 23);
        if (!mainMode) overlayId = 'gaan-bangla-logo';
      }
      final played = pool.isEmpty
          ? 0
          : await playYouTubePool(pool, name,
              overlay: overlayId,
              overlayLogo: onairTvLogoB64[
                      overlayId.replaceAll('-logo', '')] ??
                  '',
              overlayTitleMap: name == 'editv'
                  ? editvTitles
                  : name == 'Phonk Hub'
                      ? phonkTitles
                      : const {});
      if (played == 0 && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(tr(
                '{name} could not load right now — check your internet and try again')
                .replaceAll('{name}', name))));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(tr(
                '{name} could not load right now — check your internet and try again')
                .replaceAll('{name}', name))));
      }
    } finally {
      if (mounted) setState(() => _virtualBusy = '');
    }
  }

  /// Pabna Cable Vision 01:00-04:00 adult programme (old paOpen/
  /// paVidMore/paAdMore/paTick): main videos from FullPorn search
  /// (random PAW keyword, page 1-5, >= 420s or unknown duration,
  /// PAB title blocklist), break clips from the PAS PissVids/
  /// AnalVids studios (?size=99, <= 360s first), interleaved
  /// vid/break like the old break block, best stream first (old
  /// paBest highest height), first video joined mid-way (old
  /// paTick seek 5-90%). Only reachable with 18+ enabled inside
  /// the window; PIN asked first if locked, gate + window
  /// rechecked before play() so nothing adult leaks if either
  /// closes mid-fetch (old paTick exits to normal Pabna then).
  /// Finite native queue: no infinite refill, ticker/about/
  /// countdown overlay or mid-play 01:00/04:00 switch (those
  /// live in PlayerActivity, untouched).
  Future<void> _playPabnaAdult() async {
    if (!AdultGate.open) {
      if (!await askAdultPin(context, tr('Adult PIN'))) return;
      if (!mounted || !AdultGate.open) return;
      setState(() => ok18 = true);
    }
    setState(() => _virtualBusy = 'Pabna');
    var fellBack = false;
    try {
      final rnd = Random();
      AdultSite? site(String id) {
        for (final s in allAdultSites) {
          if (s.id == id) return s;
        }
        return null;
      }

      final fullPorn = site('fullporn');
      final seen = <String>{};
      bool keep(JavItem it) =>
          it.url.isNotEmpty &&
          it.title.isNotEmpty &&
          !pabnaAdultBlock.hasMatch(it.title) &&
          seen.add(it.url);

      Future<List<JavItem>> mainMore() async {
        final out = <JavItem>[];
        if (fullPorn == null) return out;
        for (var t = 0; t < 4 && out.length < 10; t++) {
          final kw = pabnaAdultKeywords[
              rnd.nextInt(pabnaAdultKeywords.length)];
          List<JavItem> items = const [];
          try {
            items = await genericAdultList(fullPorn, kw,
                page: 1 + rnd.nextInt(5));
          } catch (_) {}
          for (final it in items) {
            if (it.durationSec > 0 && it.durationSec < 420) continue;
            if (keep(it)) out.add(it);
          }
        }
        return out..shuffle(rnd);
      }

      Future<List<JavItem>> breakMore() async {
        final out = <JavItem>[];
        final studios = [...pabnaAdultStudios]..shuffle(rnd);
        var tried = 0;
        for (final url in studios.take(6)) {
          if (tried >= 3 && out.isNotEmpty) break;
          tried++;
          final s = site(url.contains('analvids') ? 'analvids' : 'pissvids');
          if (s == null) continue;
          try {
            final r = await adultGet('$url?size=99');
            if (!r.ok) continue;
            for (final it in parseListing(r.body, s, r.url, limit: 80)) {
              if (keep(it)) out.add(it);
            }
          } catch (_) {}
        }
        out.shuffle(rnd);
        out.sort((a, b) => (a.durationSec > 360 ? 1 : 0) -
            (b.durationSec > 360 ? 1 : 0));
        return out;
      }

      final both = await Future.wait([mainMore(), breakMore()]);
      final mains = both[0], breaks = both[1];
      // Old programme shape: main video, break block, main, ...
      final programme = <JavItem>[];
      for (var i = 0; i < mains.length && programme.length < 12; i++) {
        programme.add(mains[i]);
        if (i < breaks.length && programme.length < 12) {
          programme.add(breaks[i]);
        }
      }
      if (programme.isEmpty && breaks.isNotEmpty) {
        programme.addAll(breaks.take(8));
      }

      final urls = <String>[];
      final names = <String>[];
      final referers = <String>[];
      var firstDur = 0;
      var i = 0;
      while (urls.length < 8 && i < programme.length) {
        final batch = programme.skip(i).take(6).toList();
        i += batch.length;
        final results = await Future.wait(batch.map((it) =>
            resolveServers(JavSource(it.site, it.url, 0))
                .catchError((Object _) => <AdultServer>[])));
        for (var j = 0; j < batch.length; j++) {
          final servers = results[j]
              .where((s) =>
                  s.playUrl.isNotEmpty && !isAdStreamUrl(s.playUrl))
              .toList()
            ..sort((a, b) {
              final direct =
                  (a.streamUrl.isEmpty ? 1 : 0) - (b.streamUrl.isEmpty ? 1 : 0);
              return direct != 0 ? direct : b.quality - a.quality;
            });
          if (servers.isEmpty || urls.length >= 8) continue;
          final srv = servers.first;
          if (urls.contains(srv.playUrl)) continue;
          if (urls.isEmpty) firstDur = batch[j].durationSec;
          urls.add(srv.playUrl);
          names.add('Pabna Cable Vision · ${batch[j].title}');
          referers.add(srv.referer.isNotEmpty ? srv.referer : srv.pageUrl);
        }
      }
      if (!mounted) return;
      // Window ended or gate closed while fetching: old paTick
      // stops adult and reopens normal Pabna — never play adult.
      if (!pabnaAdultNow() || !AdultGate.enabled.value) {
        fellBack = true;
        if (mounted) setState(() => _virtualBusy = '');
        await _playVirtual('Pabna');
        return;
      }
      if (!AdultGate.open) return;
      if (urls.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(tr(
                'Pabna Cable Vision could not load right now — check your internet and try again'))));
        return;
      }
      // Old first-video join: seek 5-90% into a > 60s opener.
      final startSec = firstDur > 60
          ? (firstDur * (0.05 + rnd.nextDouble() * 0.85)).round()
          : 0;
      await play(urls, names, 0, startSec: startSec, referers: referers);
    } catch (_) {
      if (mounted && !fellBack) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(tr(
                'Pabna Cable Vision could not load right now — check your internet and try again'))));
      }
    } finally {
      if (mounted && !fellBack) setState(() => _virtualBusy = '');
    }
  }

  /// OnairTV grid exactly like the old app / Ruposh screenshots:
  /// 2-column glass cards, logo top-left in its dark tile, star
  /// top-right, name, 'OnairTV' under it, magical wave sweep over
  /// the glass. 7 pool channels + 4 JAVair (18+ enabled) = 11.
  Widget _onairTv(Library lib) {
    // Playlist logo only where the playlist really carries that
    // channel (Mastiii); exact-name match so 'editv' can never
    // steal Imedi TV's row/logo again.
    Channel? playlistRow(String name) {
      // Cached per library+name: this scanned all ~16k channels
      // for EACH of the 7 OnairTV cards on EVERY grid build
      // (scroll builds + every guide/favourite rebuild).
      final key = (lib, name);
      if (_playlistRows.containsKey(key)) return _playlistRows[key];
      Channel? found;
      final want = name.toLowerCase();
      for (final c in lib.channels) {
        if (_lowerName(c) == want || _lowerName(c) == '$want (576p)') {
          found = c;
          break;
        }
      }
      if (_playlistRows.length > 64) _playlistRows.clear();
      return _playlistRows[key] = found;
    }

    final showJav = AdultGate.enabled.value;
    if (showJav && ok18 && !_javLogosAsked) {
      _javLogosAsked = true;
      _loadJavAirLogos();
    }
    final total = _onairCards.length + (showJav ? javAirChannels.length : 0);
    return SliverGrid.builder(
      addAutomaticKeepAlives: false,
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: gridCols(context, target: 175),
        mainAxisExtent: 132 + 18 * fontGrow(context),
        mainAxisSpacing: 10,
        crossAxisSpacing: 10,
      ),
      itemCount: total,
      itemBuilder: (_, i) {
        if (i < _onairCards.length) {
          final card = _onairCards[i];
          final row = playlistRow(card.pool);
          return RepaintBoundary(
            child: _Card(
              onTap: () => _playVirtual(card.pool),
              child: _WaveShine(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [
                        _virtualLogo(card.id, card.name, row?.logo ?? ''),
                        const Spacer(),
                        if (_virtualBusy == card.pool)
                          const SizedBox(
                              width: 20,
                              height: 20,
                              child:
                                  CircularProgressIndicator(strokeWidth: 2))
                        else
                          _favStar('onair://${card.id}'),
                      ]),
                      const Spacer(),
                      Text(card.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontWeight: FontWeight.w700)),
                      const Text('OnairTV',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12)),
                    ]),
              ),
            ),
          );
        }
        final ch = javAirChannels[i - _onairCards.length];
        final JavAirSlot? slot =
            ok18 && JavCatalogue.instance.loaded ? javAirNow(ch.queueKey) : null;
        return RepaintBoundary(
          child: _Card(
            onTap: () => _playJavAir(ch),
            child: _WaveShine(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Stack(children: [
                        _javAirLogo(ch.id),
                        Positioned(
                          left: 0,
                          top: 0,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                                color: Colors.red,
                                borderRadius: BorderRadius.circular(4)),
                            child: const Text('LIVE',
                                style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 10,
                                    fontWeight: FontWeight.w900)),
                          ),
                        ),
                      ]),
                      const Spacer(),
                      if (_virtualBusy == ch.id)
                        const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2))
                      else
                        _favStar('onair://${ch.id}'),
                    ]),
                    const Spacer(),
                    Text(ch.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w700)),
                    Text(
                        slot == null
                            ? 'OnairTV'
                            : 'LIVE ${slot.entry.code} · ${slot.offsetLabel} in'
                                '${slot.next == null ? '' : ' · next ${slot.next!.code}'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12)),
                  ]),
            ),
          ),
        );
      },
    );
  }

  Widget _favStar(String url) {
    final fav = favorites.value.contains(url);
    return IconButton(
      tooltip: 'Favorite',
      icon: Icon(fav ? Icons.star : Icons.star_border),
      onPressed: () => toggleFavorite(url),
    );
  }

  /// Exact old logo artwork embedded (onair_tv_logos.dart, Pabna
  /// = old PCLOGO WebP) in the dark rounded tile from the
  /// screenshots; playlist tvg-logo only for Mastiii.
  Widget _virtualLogo(String id, String name, String playlistLogo) {
    final b64 = onairTvLogoB64[id] ?? '';
    Widget inner;
    if (b64.isNotEmpty) {
      final bytes = _logoBytes[id] ??= base64Decode(b64);
      inner = Image.memory(bytes,
          cacheWidth: 192,
          fit: BoxFit.contain,
          errorBuilder: (_, __, ___) =>
              ChannelLogo(name: name, logo: '', size: 46));
    } else {
      inner = ChannelLogo(
          name: name, logo: playlistLogo, size: 46, dataSaver: dataSaver.value);
    }
    return Container(
      width: 52,
      height: 52,
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: const Color(0xCC0B0B12),
        borderRadius: BorderRadius.circular(14),
      ),
      child: inner,
    );
  }

  /// JAVair tap plays the channel directly (old app): PIN first if
  /// 18+ is enabled but locked, then resolve from the deterministic
  /// live slot forward (same schedule/resolve as the Adult hub
  /// JavAirScreen), seek into the slot, queue the next entries.
  Future<void> _playJavAir(JavAirChannel ch) async {
    if (_virtualBusy.isNotEmpty) return;
    if (!AdultGate.open) {
      if (!await askAdultPin(context, tr('Adult PIN'))) return;
      if (!mounted || !AdultGate.open) return;
      setState(() => ok18 = true);
    }
    setState(() => _virtualBusy = ch.id);
    try {
      await JavCatalogue.instance.load();
      setLearnedDurationsJson(await getPref('learnedDurations'));
      final JavAirSlot? slot = javAirNow(ch.queueKey);
      final queue = javAirQueueFromNow(ch.queueKey);
      final urls = <String>[];
      final names = <String>[];
      final referers = <String>[];
      final codes = <String>[];
      var firstCode = '';
      var blocked = false;
      var i = 0;
      while (urls.length < 8 && i < queue.length && i < 40) {
        final batch = queue.skip(i).take(6).toList();
        i += batch.length;
        final results =
            await Future.wait(batch.map(resolveJavAirEntry));
        for (var j = 0; j < batch.length; j++) {
          if (results[j].blocked) blocked = true;
          final AdultServer? srv = results[j].server;
          if (srv != null &&
              srv.playUrl.isNotEmpty &&
              !isAdStreamUrl(srv.playUrl) &&
              urls.length < 8 &&
              !urls.contains(srv.playUrl) &&
              !names.contains('${ch.name} · ${batch[j].code}')) {
            if (urls.isEmpty) firstCode = batch[j].code;
            urls.add(srv.playUrl);
            names.add('${ch.name} · ${batch[j].code}');
            referers.add(srv.pageUrl);
            codes.add(batch[j].code);
          }
        }
      }
      if (!mounted) return;
      if (urls.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(blocked
                ? tr('SupJav needs Verify — open the Adult hub, tap Verify, then tap the channel again.')
                : '${ch.name} ${tr('stream is not available right now, try again.')}')));
        return;
      }
      if (!AdultGate.open) return;
      final JavAirSlot? fresh = javAirNow(ch.queueKey);
      final JavAirSlot? liveSlot =
          (fresh != null && fresh.entry.code == firstCode) ? fresh : slot;
      final int cap = liveSlot == null
          ? 0
          : (liveSlot.entry.durationSec - 10).clamp(0, 1 << 30);
      final int startSec =
          (liveSlot != null && firstCode == liveSlot.entry.code)
              ? liveSlot.offsetSec.clamp(0, cap)
              : 0;
      // Old javShowOv: logo corner + Now/Next code flip in the
      // native player; identity + exact logo + codes ride along.
      await play(urls, names, 0,
          startSec: startSec,
          referers: referers,
          overlay: ch.id,
          overlayLogo:
              (JavCatalogue.instance.javAirLogos[ch.id] ?? '')
                  .split(',')
                  .last,
          overlayTitles: codes);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(
                '${ch.name} ${tr('stream is not available right now, try again.')}')));
      }
    } finally {
      if (mounted) setState(() => _virtualBusy = '');
    }
  }

  List<(String, int)>? _catEntries;
  (Library, bool, bool)? _catEntriesKey;

  /// Category tile content that fills the glass: icon disc, name,
  /// count pill, chevron. Bare icon+2 lines centred in a tall tile
  /// read as empty black cards.
  Widget _catTile(
      BuildContext context, IconData icon, String name, String sub) {
    final c = Theme.of(context).colorScheme;
    // Column, not row: a row squeezed long names (Entertainment /
    // Uncategorized) into ellipsis beside the icon disc.
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Container(
          width: 38,
          height: 38,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                c.primary.withValues(alpha: .45),
                c.primary.withValues(alpha: .16),
              ],
            ),
            border: Border.all(color: c.primary.withValues(alpha: .35)),
          ),
          child: Icon(icon, size: 21),
        ),
        const Spacer(),
        Icon(Icons.chevron_right, size: 20, color: c.onSurfaceVariant),
      ]),
      const Spacer(),
      Text(name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style:
              const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
      const SizedBox(height: 4),
      Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(
          color: c.onSurface.withValues(alpha: .08),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(sub,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12)),
      ),
    ]);
  }

  // Logo prefetch window: cards only fetched their logo when built,
  // so scrolling showed letter tiles that popped into logos late.
  // Warm the next window ahead of the scroll position (DiskImage
  // caps at 32 and dedupes in-flight/dead urls itself).
  List<Channel>? _prefetchList;
  int _prefetchUpTo = 0;
  void _prefetchLogos(List<Channel> list, int from) {
    if (dataSaver.value) return;
    if (!identical(_prefetchList, list)) {
      _prefetchList = list;
      _prefetchUpTo = 0;
    }
    if (from < _prefetchUpTo) return;
    _prefetchUpTo = from + 32;
    DiskImage.prefetch([
      for (var i = from; i < list.length && i < from + 32; i++)
        if (list[i].logo.startsWith('http')) list[i].logo,
    ]);
  }

  /// Sliver for the Live CustomScrollView (header scrolls too).
  Widget _categories(Library lib) {
    // Visible count only: the tile showed the full count including
    // adult channels while the gate was OFF. Cached by library+gate:
    // counting scanned every channel on every Live rebuild.
    final key = (lib, ok18, AdultGate.enabled.value);
    if (_catEntriesKey != key || _catEntries == null) {
      _catEntriesKey = key;
      const order = ['General','Sports','News','Music','Movies','Anime','Kids','Information','Food','Religion','Travel','International','Entertainment','Documentary','Education','Lifestyle','Culture','Uncategorized'];
      final sorted = lib.categories.entries.toList()
        ..sort((a,b){ final ia=order.indexOf(a.key), ib=order.indexOf(b.key);
          return (ia<0?99:ia).compareTo(ib<0?99:ib); });
      // Locked (18+ ON, PIN not entered): tile stays as the PIN
      // door (like JAVair) but with count -1 = "Locked" — the 107
      // is neither decoded nor shown before the PIN.
      final adult = ok18 ? _adultChannels(lib) : const <Channel>[];
      _catEntries = <(String, int)>[
        for (final e in sorted)
          if (ok18 || e.value.any((c) => !_isAdultChannel(c)))
            (
              e.key,
              ok18
                  ? e.value.length
                  : e.value.where((c) => !_isAdultChannel(c)).length
            ),
        if (adult.isNotEmpty)
          ('Adult', adult.length)
        else if (AdultGate.enabled.value)
          ('Adult', -1),
      ];
    }
    final entries = _catEntries!;
    return SliverGrid.builder(
        addAutomaticKeepAlives: false,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: gridCols(context, target: 175),
          childAspectRatio: 1.45 / fontGrow(context),
          mainAxisSpacing: 10,
          crossAxisSpacing: 10,
        ),
        itemCount: entries.length + 1,
        itemBuilder: (_, i) {
          if (i == 0) {
            return _Card(
              onTap: () => setState(() { onairTv = true; showCategories = false; }),
              child: _catTile(context, Icons.sensors, 'OnairTV',
                  '$_onairTvCount channels'));
          }
          final (key, count) = entries[i - 1];
          return
            _Card(
              onLongPress: () => _renameCategory(key),
              onTap: () async {
                // 18+ ON shows the Adult tile even before the PIN
                // is entered this session; tapping asks the PIN,
                // then the 107 channels open (never before).
                if (key == 'Adult' && !AdultGate.open) {
                  if (!await askAdultPin(context, tr('Adult PIN'))) return;
                  if (!mounted) return;
                }
                setState(() {
                  ok18 = AdultGate.open;
                  category = key;
                  showCategories = false;
                });
              },
              child: _catTile(
                  context,
                  count < 0
                      ? Icons.lock_outline
                      : _icons[key] ?? Icons.more_horiz,
                  catName(key),
                  count < 0
                      ? 'Locked · tap for PIN'
                      : '${fmtCount(count)} channels'),
            );
        },
      );
  }

  /// Sliver for the Live CustomScrollView (header scrolls too).
  Widget _list(List<Channel> list) {
    _prefetchLogos(list, 0);
    if (list.isEmpty) {
      return SliverFillRemaining(
        hasScrollBody: false,
        child: Center(child: Text(tr('Nothing found'))),
      );
    }
    return SliverGrid.builder(
      addAutomaticKeepAlives: false,
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: grid ? gridCols(context, target: 175) : 1,
        // 150 at normal font; grows so logo+2-line name+meta fit
        // at textScale 1.3 instead of clipping inside the card.
        mainAxisExtent: grid ? 132 + 18 * fontGrow(context) : 76,
        mainAxisSpacing: 10,
        crossAxisSpacing: 10,
      ),
      itemCount: list.length,
      itemBuilder: (_, i) {
        if (i % 16 == 0) _prefetchLogos(list, i + 16);
        final ch = list[i];
        final fav = favorites.value.contains(ch.url);
        // Once per card: nowTitle/nextTitle scan the programme list
        // and were called up to 4x per card build.
        final now = nowTitleFor(ch);
        final next = nextTitleFor(ch);
        final star = IconButton(
          tooltip: 'Favorite',
          icon: Icon(fav ? Icons.star : Icons.star_border),
          onPressed: () => toggleFavorite(ch.url),
        );
        final name = Text(ch.name,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w700));
        return RepaintBoundary(
            child: _Card(
          ok: scanStatus.value[ch.url],
          onTap: () => _open(list, i),
          child: grid
              ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [_Logo(ch), const Spacer(), star]),
                  const Spacer(),
                  name,
                  Text(
                      now == null
                          ? catName(ch.category)
                          : 'Now: $now'
                              '${next == null ? '' : ' · Next $next'}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12)),
                ])
              : Row(children: [
                  _Logo(ch),
                  const SizedBox(width: 12),
                  Expanded(child: name),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 80),
                    child: Text(now ?? catName(ch.category),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12)),
                  ),
                  star,
                ]),
        ));
      },
    );
  }
}

/// Same glass as the other cards; no blur, so long lists stay smooth.
class _Card extends StatelessWidget {
  const _Card({required this.child, required this.onTap, this.ok, this.onLongPress});
  final VoidCallback? onLongPress;
  final bool? ok;
  final Widget child;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => GestureDetector(
      onLongPress: onLongPress,
      child: Glass(
        radius: 18,
        padding: const EdgeInsets.all(12),
        onTap: onTap,
        child: Stack(children: [
          child,
          if (ok != null)
            Positioned(
              right: 0,
              bottom: 0,
              child: Icon(Icons.circle,
                  size: 9,
                  color: ok! ? Colors.greenAccent : Colors.redAccent),
            ),
        ]),
      ));
}

class _Logo extends StatelessWidget {
  const _Logo(this.ch);
  final Channel ch;

  @override
  Widget build(BuildContext context) {
    return ChannelLogo(name: ch.name, logo: ch.logo, size: 46, dataSaver: dataSaver.value);
  }
}

/// Magical wave: a soft light band sweeping across the glass
/// card (Ruposh's appearance video), over the static GlassShine
/// reflection + GlassEdge rim. Lite graphics / non-liquid styles
/// keep the plain card; the sweep is paint-only, no rebuild of
/// the card content.
class _WaveShine extends StatefulWidget {
  const _WaveShine({required this.child});
  final Widget child;
  @override
  State<_WaveShine> createState() => _WaveShineState();
}

class _WaveShineState extends State<_WaveShine>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 4200))
    ..repeat();

  // 11 OnairTV cards each ran this repeat() at 120Hz — builder +
  // gradient-shader paint per card per frame, including the
  // pause phase and cards in cacheExtent below the fold — and
  // with no boundary of its own the wave repainted the whole
  // glass card (logo, text, gradient) every frame, including
  // while the user was scrolling the Live list. Now: pauses
  // while a vertical list scrolls, repaints only its own layer,
  // and the sweep steps at ~30Hz (quantized t; 126 steps over
  // the 4.2s cycle, same speed/path, builder returns the cached
  // paint widget between steps).
  double _step = -1;
  Widget? _paint;

  void _onScrollActivity() {
    if (!mounted) return;
    if (verticalScrolling.value) {
      _c.stop();
    } else if (!_c.isAnimating) {
      _c.repeat();
    }
  }

  @override
  void initState() {
    super.initState();
    verticalScrolling.addListener(_onScrollActivity);
    if (verticalScrolling.value) _c.stop();
  }

  @override
  void dispose() {
    verticalScrolling.removeListener(_onScrollActivity);
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (styleOf(context) != 'liquid' || gfxOf(context) == 'lite') {
      return widget.child;
    }
    return Stack(children: [
      widget.child,
      Positioned.fill(
        child: IgnorePointer(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(18),
            child: RepaintBoundary(
              child: AnimatedBuilder(
                animation: _c,
                builder: (_, __) {
                  final step = (_c.value * 126).floorToDouble() / 126;
                  if (step == _step && _paint != null) return _paint!;
                  _step = step;
                  return _paint =
                      CustomPaint(painter: _WavePainter(step));
                },
              ),
            ),
          ),
        ),
      ),
    ]);
  }
}

class _WavePainter extends CustomPainter {
  const _WavePainter(this.t);
  final double t; // 0..1 sweep progress

  @override
  void paint(Canvas canvas, Size size) {
    // Band travels left->right with a pause built into the cycle
    // (t mapped so the shine crosses in the first 55%).
    final x = (t / 0.55).clamp(0.0, 1.0);
    if (x >= 1) return;
    final cx = -size.width * 0.6 + x * size.width * 2.2;
    final rect = Rect.fromLTWH(cx - size.width * 0.55, 0,
        size.width * 1.1, size.height);
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: const [
            Color(0x00FFFFFF),
            Color(0x14FFFFFF),
            Color(0x2EFFFFFF),
            Color(0x14FFFFFF),
            Color(0x00FFFFFF),
          ],
          stops: const [0, .35, .5, .65, 1],
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(_WavePainter old) => old.t != t;
}
