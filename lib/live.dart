import 'dart:async';
import 'dart:math' show Random;
import 'dart:typed_data' show Uint8List;

import 'package:flutter/material.dart';
import 'bridge.dart';
import 'data.dart';
import 'dart:convert';
import 'epg.dart';
import 'playlists.dart';
import 'channel.dart' show ChannelLogo;
import 'theme.dart';
import 'scanner.dart';
import 'adult.dart' show AdultGate;
import 'i18n.dart' show tr;
import 'onair_tv_pools.dart';
import 'youtube.dart' show fetchYouTubePlaylist, playYouTubePool;
import 'adult_fetch.dart'
    show
        JavCatalogue,
        JavAirSlot,
        javAirChannels,
        javAirNow,
        setLearnedDurationsJson;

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
};

final _adultChannel = RegExp(
    r'xxx|mycam|\bmilf|porn|\badult|18\s*\+|\+\s*18|hentai|erotic|\bsex|\bjav|playboy|brazzers|redlight',
    caseSensitive: false);

// Cached per Channel object: the adult regex + string build ran
// over the whole playlist (16k) on every Live rebuild — every
// favorite tap, scan-status tick and search debounce.
final _adultCache = Expando<bool>('adultChannel');
final _lowerCache = Expando<String>('lowerName');

bool _isAdultChannel(Channel c) => _adultCache[c] ??=
    _adultChannel.hasMatch('${c.name} ${c.group} ${c.category}');

String _lowerName(Channel c) => _lowerCache[c] ??= c.name.toLowerCase();

/// OnairTV's own virtual channels (old app onair:// pools). One
/// list for the header count and the OnairTV page, so the count
/// can never drift from the rows actually shown.
const _onairVirtualNames = [
  'GaanBangla', 'Pabna', 'Mastiii', 'MTunes', 'ChillPill Japan',
  'editv', 'Phonk Hub'
];

class LiveScreen extends StatefulWidget {
  const LiveScreen({super.key});
  @override
  State<LiveScreen> createState() => _LiveScreenState();
}

class _LiveScreenState extends State<LiveScreen> {
  final search = TextEditingController();
  String _q = '';
  bool showCategories = false, favOnly = false;
  bool ok18 = false, javAir = false, onairTv = false;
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
    final name = await showDialog<String>(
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
      if (!ok18) javAir = false; // turning 18+ off re-gates JAVair now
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
    super.dispose();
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
            list = category == null
                ? lib.channels
                : lib.categories[category] ?? lib.channels;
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
          return Padding(
            padding: EdgeInsets.fromLTRB(14, pad.top + 12, 14, 0),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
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
                    ),
                  ),
                ),
                const SizedBox(width: 8),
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
                const IconButton(
                  tooltip: 'Refresh',
                  icon: Icon(Icons.refresh),
                  onPressed: loadLibrary,
                ),
              ]),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton(
                  onPressed: _playlists,
                  child: const Row(children: [
                    Expanded(child: Text('Onair Playlist')),
                    Icon(Icons.expand_more, size: 18),
                  ]),
                ),
              ),
              const SizedBox(height: 8),
              Wrap(spacing: 8, children: [
                ChoiceChip(
                  label: const Text('All'),
                  selected: !showCategories && !favOnly && category == null,
                  onSelected: (_) => _chipTap(() {
                    category = null;
                    showCategories = favOnly = false;
                    javAir = onairTv = false;
                  }),
                ),
                ChoiceChip(
                  label: Text(category == null ? 'Categories' : catName(category!)),
                  selected: showCategories || category != null,
                  onSelected: (_) => _chipTap(() {
                    showCategories = true;
                    favOnly = false;
                    javAir = onairTv = false;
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
                    ? '${lib.categories.values.where((v) => ok18 || v.any((c) => !_isAdultChannel(c))).length} categories'
                    : javAir
                        ? 'JAVair · ${javAirChannels.length} channels'
                        : onairTv
                            ? 'OnairTV · ${_onairVirtualNames.length} channels'
                            : '${country == null ? '' : '${countryName(country!)} · '}${fmtCount(list.length)} channels'),
              ),
              Expanded(
                child: javAir && ok18
                    ? _javAir(pad)
                    : onairTv
                        ? _onairTv(lib, pad)
                        : showCategories
                            ? _categories(lib, pad)
                            : _list(list, pad),
              ),
            ]),
          );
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
    final base = (category == null
            ? lib.channels
            : lib.categories[category] ?? lib.channels)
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
                onTap: () => set(() { page = 1; find = ''; }),
              ),
              ListTile(
                title: const Text('Language'),
                trailing: Text(la ?? 'All'),
                onTap: () => set(() { page = 2; find = ''; }),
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
              decoration: InputDecoration(
                  hintText: isCountry ? 'Search country' : 'Search language', isDense: true),
              onChanged: (v) => set(() => find = v.trim().toLowerCase()),
            ),
            Expanded(
              child: ListView.builder(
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
  Library? _onairLib;
  List<Channel> _onairFound = const [];
  String _virtualBusy = '';

  /// OnairTV virtual channel tap: old-app YouTube pool ->
  /// shuffled batch -> native player queue (youtube.dart
  /// playYouTubePool). Playlist pools fetch one playlist (two
  /// for GaanBangla's 13) and merge; embedded pools shuffle ids.
  /// Nothing playable = honest snackbar, never a fake player.
  Future<void> _playVirtual(String name) async {
    if (_virtualBusy.isNotEmpty) return;
    setState(() => _virtualBusy = name);
    try {
      final rnd = Random();
      List<({String id, String title})> pool = const [];
      Future<List<({String id, String title})>> fromPlaylists(
          List<String> playlists, int take) async {
        final shuffled = [...playlists]..shuffle(rnd);
        final out = <({String id, String title})>[];
        for (final pl in shuffled.take(take)) {
          for (final v in await fetchYouTubePlaylist(pl)) {
            out.add((id: '${v['videoId']}', title: '${v['title'] ?? ''}'));
          }
          if (out.length >= 24) break;
        }
        return out..shuffle(rnd);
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
              main ? 2 : 1);
          if (pool.isEmpty && !main) {
            pool = await fromPlaylists(gaanBanglaPlaylists, 2);
          }
        case 'MTunes':
          pool = await fromPlaylists(mTunesPlaylists, 1);
        case 'ChillPill Japan':
          pool = await fromPlaylists(chillPillPlaylists, 1);
        case 'editv':
          pool = fromIds(editvVideoIds);
        case 'Phonk Hub':
          pool = fromIds(phonkVideoIds);
        case 'Pabna':
          pool = fromIds(pabnaVideoIds);
        case 'Mastiii':
          pool = fromIds(mastiiiVideoIds);
      }
      final played =
          pool.isEmpty ? 0 : await playYouTubePool(pool, name);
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

  Widget _onairTv(Library lib, EdgeInsets pad) {
    // Cached by library: 7 needles x ~16k channels re-scanned on
    // every Live rebuild (guide/favourite/scan ticks) while this
    // chip was open.
    if (!identical(_onairLib, lib)) {
      _onairLib = lib;
      const names = _onairVirtualNames;
      final found = <Channel>[];
      for (final n in names) {
        final needle = n.toLowerCase();
        for (final c in lib.channels) {
          if (_lowerName(c).contains(needle) && !found.contains(c)) {
            found.add(c);
            break;
          }
        }
      }
      _onairFound = found;
    }
    final found = _onairFound;
    // Old app pushed these as virtual channels (onair://editv etc.)
    // with their own YouTube pools (onair_tv_pools.dart, exact old
    // playlist/video ids). A name also in the playlist keeps its
    // playlist row; the rest play from their pool queue.
    // All 7 names, Mastiii included, so the category card's
    // '7 channels' stays true.
    const virtual = _onairVirtualNames;
    final missing = [
      for (final n in virtual)
        if (!found.any((c) => _lowerName(c).contains(n.toLowerCase()))) n
    ];
    return Column(children: [
      Expanded(
        child: ListView.builder(
          padding: EdgeInsets.only(bottom: pad.bottom + 96),
          itemCount: found.length + missing.length,
          itemBuilder: (_, i) {
            if (i < found.length) {
              final ch = found[i];
              return Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: _Card(
                  onTap: () => _open(found, i),
                  child: Row(children: [
                    _Logo(ch),
                    const SizedBox(width: 12),
                    Expanded(
                        child: Text(ch.name,
                            style: const TextStyle(
                                fontWeight: FontWeight.w700))),
                    const Icon(Icons.play_arrow),
                  ]),
                ),
              );
            }
            final name = missing[i - found.length];
            return Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: _Card(
                onTap: () => _playVirtual(name),
                child: Row(children: [
                  _Logo(Channel(name, '', 'OnairTV', 'General', '')),
                  const SizedBox(width: 12),
                  Expanded(
                      child: Text(name,
                          style: const TextStyle(
                              fontWeight: FontWeight.w700))),
                  _virtualBusy == name
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.play_arrow),
                ]),
              ),
            );
          },
        ),
      ),
      if (ok18)
        Padding(
          padding: EdgeInsets.only(bottom: pad.bottom + 96),
          child: OutlinedButton(
            onPressed: () {
              _loadJavAirLogos();
              setState(() {
                javAir = true;
                onairTv = false;
              });
            },
            child: const Text('JAVair 18+ channels'),
          ),
        ),
    ]);
  }

  // JAVair MISM/MISM+/GTJ/NEOB (old app virtual channels, exact old
  // logos from JAVAIR_LOGOS + LIVE badge; only reachable with 18+
  // ON). Playback queue/resume are written by adult.dart as prefs
  // javQueue_<id> / javAirResume_<id>; now-playing below is the same
  // deterministic epoch schedule (javAirNow) the Adult hub shows, so
  // both surfaces agree. Until a queue exists the tap says so.
  Widget _javAir(EdgeInsets pad) {
    final chans = [
      for (final ch in javAirChannels) (ch.id, ch.name, ch.queueKey),
    ];
    return ListView.builder(
      padding: EdgeInsets.only(bottom: pad.bottom + 96),
      itemCount: chans.length,
      itemBuilder: (_, i) {
        final (id, name, queueKey) = chans[i];
        final JavAirSlot? slot = JavCatalogue.instance.loaded
            ? javAirNow(queueKey)
            : null;
        return Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _Card(
            onTap: () async {
              List<String> urls = [];
              List<String> names = [];
              List<String> referers = [];
              int startSec = 0;
              try {
                urls = List<String>.from(
                    jsonDecode(await getPref('javQueue_$id') ?? '[]'));
                // Resume pref written by adult.dart JAVair (46): seek
                // into the live slot, aged by wall-clock since saved,
                // only while it still names the current slot entry.
                final dynamic resume =
                    jsonDecode(await getPref('javAirResume_$id') ?? '{}');
                if (resume is Map) {
                  names = (resume['names'] as List<dynamic>? ?? <dynamic>[])
                      .map((dynamic e) => '$e')
                      .toList();
                  referers =
                      (resume['referers'] as List<dynamic>? ?? <dynamic>[])
                          .map((dynamic e) => '$e')
                          .toList();
                  final int savedAt =
                      (resume['epochSec'] as num?)?.toInt() ?? 0;
                  final int age = DateTime.now().toUtc()
                              .millisecondsSinceEpoch ~/
                          1000 -
                      savedAt;
                  if (slot != null &&
                      '${resume['code'] ?? ''}' == slot.entry.code &&
                      age >= 0 &&
                      age < 3600) {
                    // clamp(0, negative) throws for a <10s entry.
                    startSec = slot.offsetSec.clamp(
                        0,
                        (slot.entry.durationSec - 10)
                            .clamp(0, 1 << 30));
                  }
                }
              } catch (_) {}
              if (!mounted) return;
              if (!AdultGate.open) return;
              if (urls.isEmpty) {
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                    content: Text(tr('{name} queue is not ready yet').replaceAll('{name}', name))));
              } else {
                await play(
                    urls,
                    names.length == urls.length
                        ? names
                        : [for (final _ in urls) name],
                    0,
                    startSec: startSec,
                    referers: referers.length == urls.length
                        ? referers
                        : null);
              }
            },
            child: Row(children: [
              Stack(children: [
                _javAirLogo(id),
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
              const SizedBox(width: 12),
              Expanded(
                  child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(name,
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                  if (slot != null)
                    Text(
                        'LIVE ${slot.entry.code} · ${slot.offsetLabel} in'
                        '${slot.next == null ? '' : ' · next ${slot.next!.code}'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12)),
                ],
              )),
              const Chip(
                  label: Text('18+', style: TextStyle(fontSize: 11)),
                  visualDensity: VisualDensity.compact),
              const Icon(Icons.play_arrow),
            ]),
          ),
        );
      },
    );
  }

  List<(String, int)>? _catEntries;
  (Library, bool)? _catEntriesKey;

  Widget _categories(Library lib, EdgeInsets pad) {
    // Visible count only: the tile showed the full count including
    // adult channels while the gate was OFF. Cached by library+gate:
    // counting scanned every channel on every Live rebuild.
    final key = (lib, ok18);
    if (_catEntriesKey != key || _catEntries == null) {
      _catEntriesKey = key;
      const order = ['General','Sports','News','Music','Movies','Anime','Kids','Information','Food','Religion','Travel','International','Entertainment','Documentary','Education','Lifestyle','Culture','Uncategorized'];
      final sorted = lib.categories.entries.toList()
        ..sort((a,b){ final ia=order.indexOf(a.key), ib=order.indexOf(b.key);
          return (ia<0?99:ia).compareTo(ib<0?99:ib); });
      _catEntries = <(String, int)>[
        for (final e in sorted)
          if (ok18 || e.value.any((c) => !_isAdultChannel(c)))
            (
              e.key,
              ok18
                  ? e.value.length
                  : e.value.where((c) => !_isAdultChannel(c)).length
            )
      ];
    }
    final entries = _catEntries!;
    return GridView.builder(
        padding: EdgeInsets.only(bottom: pad.bottom + 96),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: gridCols(context, target: 175),
          childAspectRatio: 1.35 / fontGrow(context),
          mainAxisSpacing: 10,
          crossAxisSpacing: 10,
        ),
        itemCount: entries.length + 1,
        itemBuilder: (_, i) {
          if (i == 0) {
            return _Card(
              onTap: () => setState(() { onairTv = true; showCategories = false; }),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center, children: [
                  const Icon(Icons.sensors),
                  const SizedBox(height: 6),
                  const Text('OnairTV', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
                  const Text('7 channels'),
                ]));
          }
          final (key, count) = entries[i - 1];
          return
            _Card(
              onLongPress: () => _renameCategory(key),
              onTap: () => setState(() {
                category = key;
                showCategories = false;
              }),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(_icons[key] ?? Icons.more_horiz),
                  const SizedBox(height: 6),
                  Text(catName(key),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 17, fontWeight: FontWeight.w700)),
                  Text('${fmtCount(count)} channels',
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                ],
              ),
            );
        },
      );
  }

  Widget _list(List<Channel> list, EdgeInsets pad) {
    if (list.isEmpty) return Center(child: Text(tr('Nothing found')));
    return GridView.builder(
      cacheExtent: 600,
      padding: EdgeInsets.only(bottom: pad.bottom + 96),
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
        child: Stack(fit: StackFit.expand, children: [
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
