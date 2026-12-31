import 'dart:async';
import 'net_image.dart';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'adult.dart' show AdultGate;
import 'bridge.dart';
import 'data.dart';
import 'theme.dart';
import 'i18n.dart' show tr;
import 'voice_input.dart';

/// Channel name key -> programmes as [start, stop, title].
final guide = ValueNotifier<Map<String, List>>({});

const _base = 'https://epgshare01.online/epgshare01/epg_ripper_';
// The old app's full source list (same URLs). Existing names are kept
// so a saved 'epgSources' selection still matches.
const _sources = {
  'United States': '${_base}US2.xml.gz',
  'United Kingdom': '${_base}UK1.xml.gz',
  'Canada': '${_base}CA2.xml.gz',
  'Australia': '${_base}AU1.xml.gz',
  'India': '${_base}IN1.xml.gz',
  'Germany': '${_base}DE1.xml.gz',
  'France': '${_base}FR1.xml.gz',
  'Spain': '${_base}ES1.xml.gz',
  'Italy': '${_base}IT1.xml.gz',
  'South Africa': '${_base}ZA1.xml.gz',
  'Nigeria': '${_base}NG1.xml.gz',
  'UAE and Arabic': '${_base}AE1.xml.gz',
  'Ireland': '${_base}IE1.xml.gz',
  'New Zealand': '${_base}NZ1.xml.gz',
  'Netherlands': '${_base}NL1.xml.gz',
  'Portugal': '${_base}PT1.xml.gz',
  'Poland': '${_base}PL1.xml.gz',
  'Romania': '${_base}RO1.xml.gz',
  'Turkey': '${_base}TR1.xml.gz',
  'Brazil': '${_base}BR1.xml.gz',
  'Mexico': '${_base}MX1.xml.gz',
  'Kenya': '${_base}KE1.xml.gz',
  'Al Jazeera channels': '${_base}ALJAZEERA1.xml.gz',
  'US sports channels': '${_base}US_SPORTS1.xml.gz',
  'US local stations (very large file)': '${_base}US_LOCALS1.xml.gz',
  'Pluto TV (US)': 'https://i.mjh.nz/PlutoTV/us.xml.gz',
  'Samsung TV Plus (US)': 'https://i.mjh.nz/SamsungTVPlus/us.xml.gz',
  'Plex (US)': 'https://i.mjh.nz/Plex/us.xml.gz',
  'The Roku Channel': 'https://i.mjh.nz/Roku/all.xml.gz',
};
// Country code per source for Auto (old app: a source is auto-picked
// when at least 3 channels carry its country; fallback United States).
const _sourceCountry = {
  'United States': 'us', 'United Kingdom': 'uk', 'Canada': 'ca',
  'Australia': 'au', 'India': 'in', 'Germany': 'de', 'France': 'fr',
  'Spain': 'es', 'Italy': 'it', 'South Africa': 'za', 'Nigeria': 'ng',
  'UAE and Arabic': 'ae', 'Ireland': 'ie', 'New Zealand': 'nz',
  'Netherlands': 'nl', 'Portugal': 'pt', 'Poland': 'pl',
  'Romania': 'ro', 'Turkey': 'tr', 'Brazil': 'br', 'Mexico': 'mx',
  'Kenya': 'ke',
};

Set<String> _autoSources() {
  final n = <String, int>{};
  for (final c in library.value?.channels ?? <Channel>[]) {
    final k = c.country.trim().toLowerCase();
    if (k.length == 2) n[k] = (n[k] ?? 0) + 1;
  }
  final picked = {
    for (final e in _sourceCountry.entries)
      if ((n[e.value] ?? 0) >= 3) e.key
  };
  return picked.isEmpty ? {'United States'} : picked;
}

final _keyNoise = RegExp(r'\(.*?\)|\[.*?\]|\b(hd|fhd|sd|4k)\b');
final _keySep = RegExp(r'[\s\-_.|:]');

final Map<String, String> _keyCache = <String, String>{};

String _key(String name) {
  // Bounded: playlist reloads with new channel names grew this
  // for the life of the process.
  if (_keyCache.length > 40000) _keyCache.clear();
  return _keyCache.putIfAbsent(
      name,
      () => name
          .toLowerCase()
          .replaceAll(_keyNoise, '')
          .replaceAll(_keySep, ''));
}

final _adultChannel = RegExp(
    r'xxx|mycam|\bmilf|porn|\badult|18\s*\+|\+\s*18|hentai|erotic|\bsex|\bjav|playboy|brazzers|redlight',
    caseSensitive: false);

/// Persistent guide cache in the app files dir. systemTemp is the
/// cache dir Android wipes freely, so the guide vanished between
/// launches. Null when the native dir is unavailable: the guide
/// then lives in memory only, never in temp.
Future<File?> _cacheFile() async {
  final dir = await appFilesDir();
  return dir == null ? null : File('$dir/epg.json');
}

/// Every key a channel can be matched by: display name, plus its
/// tvg-id in the shapes XMLTV uses (full id, id without the
/// @quality suffix, name part before the .cc country, and the
/// noise-stripped key of each). Guide rows are stored under all
/// of them, so name-only and id-only guides both hit.
Set<String> epgKeysFor(String name, String tvgId) {
  // tvg-id variants first: a same-name channel from another
  // country must not win over this channel's own id match.
  final keys = <String>{};
  final id = tvgId.trim().toLowerCase();
  if (id.isNotEmpty) {
    keys.add(id);
    keys.add(_key(id));
    final noQuality = id.split('@').first;
    keys.add(noQuality);
    keys.add(_key(noQuality));
    final dot = noQuality.lastIndexOf('.');
    if (dot > 0) {
      keys.add(noQuality.substring(0, dot));
      keys.add(_key(noQuality.substring(0, dot)));
    }
  }
  keys.add(_key(name));
  keys.remove('');
  return keys;
}

bool _hasGuide(Channel c) =>
    epgKeysFor(c.name, c.tvgId).any(guide.value.containsKey);

List _programmes(Channel c) {
  for (final k in epgKeysFor(c.name, c.tvgId)) {
    final list = guide.value[k];
    if (list != null && list.isNotEmpty) return list;
  }
  return const [];
}

int _guideGen = 0;

Future<void> loadGuide() async {
  // A cache read landing after Update/Clear (or clear-all) must
  // not resurrect the stale/cleared guide over the fresh one.
  final gen = ++_guideGen;
  try {
    var cache = await _cacheFile();
    // One-time migration: a guide cached by an older build in the
    // temp dir is read once, then rewritten to the persistent dir.
    if (cache != null && !await cache.exists()) {
      final legacy = File('${Directory.systemTemp.path}/epg.json');
      if (await legacy.exists()) {
        try {
          await legacy.copy(cache.path);
          await legacy.delete();
        } catch (_) {
          cache = legacy;
        }
      }
    }
    if (cache != null && await cache.exists()) {
      final dynamic decoded = jsonDecode(await cache.readAsString());
      if (decoded is Map && gen == _guideGen) {
        guide.value = <String, List>{
          for (final e in decoded.entries)
            if (e.value is List) '${e.key}': e.value as List
        };
      }
    }
  } catch (e) {
    debugPrint('Guide cache failed: $e');
  }
}

/// Guide + cache file gone (EPG Clear and Settings clear-all:
/// clear-all left the guide in memory and epg.json on disk).
Future<void> clearGuide() async {
  _guideGen++;
  guide.value = {};
  try {
    final cache = await _cacheFile();
    if (cache != null && await cache.exists()) await cache.delete();
    final legacy = File('${Directory.systemTemp.path}/epg.json');
    if (await legacy.exists()) await legacy.delete();
  } catch (_) {}
}

/// Title of the programme on air now, or null. Matches by
/// tvg-id first (via [epgKeysFor]), display name as fallback.
String? nowTitleFor(Channel channel) {
  final now = DateTime.now().millisecondsSinceEpoch;
  for (final p in _programmes(channel)) {
    if (p is List && p.length >= 3 && p[0] is num && p[1] is num &&
        p[0] <= now && now < p[1]) return '${p[2]}';
  }
  return null;
}

/// Next programme as "HH:MM Title", or null.
String? nextTitleFor(Channel channel) {
  final now = DateTime.now().millisecondsSinceEpoch;
  List? best;
  for (final p in _programmes(channel)) {
    if (p is List && p.length >= 3 && p[0] is num &&
        p[0] > now && (best == null || p[0] < best[0])) best = p;
  }
  if (best == null) return null;
  final int startMs = (best[0] as num).toInt();
  // Corrupt cache value outside DateTime's range threw in build.
  if (startMs < 0 || startMs > 8640000000000000) return null;
  final t = DateTime.fromMillisecondsSinceEpoch(startMs).toLocal();
  final hh = '${t.hour}'.padLeft(2, '0');
  final mm = '${t.minute}'.padLeft(2, '0');
  return '$hh:$mm ${best[2]}';
}

/// All programmes for one channel today, sorted by start.
List programmesOf(Channel channel) {
  final list = [
    for (final p in _programmes(channel))
      if (p is List && p.length >= 3 && p[0] is num) p
  ];
  list.sort((a, b) => (a[0] as num).compareTo(b[0] as num));
  return list;
}

/// EPG guide: every channel that has guide data, now/next, tap to play.
/// Lazy list; search filters by channel name.
class EpgGuideScreen extends StatefulWidget {
  const EpgGuideScreen({super.key});
  @override
  State<EpgGuideScreen> createState() => _EpgGuideState();
}

class _EpgGuideState extends State<EpgGuideScreen> {
  String find = '';
  final _voiceCtl = TextEditingController();
  // Base list (has-guide + gate) cached per library/guide/gate:
  // every keystroke and every library/guide rebuild re-scanned
  // ~16k channels with name-key + lowercase + adult regex. The
  // search filter now runs over the cached base + cached lowers.
  Object? _baseKey;
  List<Channel> _base = const [];
  List<String> _baseLower = const [];
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _scheduleTick();
  }

  @override
  void dispose() {
    _tick?.cancel();
    _voiceCtl.dispose();
    super.dispose();
  }

  /// Now/Next are computed in build: refresh on the minute so a
  /// guide left open (or returned to) never shows the last show.
  void _scheduleTick() {
    final now = DateTime.now();
    _tick = Timer(
        Duration(seconds: 61 - now.second, milliseconds: -now.millisecond),
        () {
      if (!mounted) return;
      if (guide.value.isNotEmpty) setState(() {});
      _scheduleTick();
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(automaticallyImplyLeading: false, title: const Text('Program guide (EPG)')),
        body: ListenableBuilder(
          // Gate too: turning 18+ off must re-filter this already
          // open guide, not only on the next library/guide change.
          listenable: Listenable.merge(
              [library, guide, AdultGate.enabled, AdultGate.unlockTick]),
          builder: (context, _) {
            final lib = library.value;
            if (lib == null) {
              return const Center(child: CircularProgressIndicator());
            }
            // Objects, not identityHashCode (hash reuse after GC
            // could serve the stale base list); record equality
            // compares them by identity.
            final baseKey = (lib, guide.value, AdultGate.open);
            if (_baseKey != baseKey) {
              _baseKey = baseKey;
              _base = [
                for (final c in lib.channels)
                  if (_hasGuide(c) &&
                      (AdultGate.open ||
                          !_adultChannel
                              .hasMatch('${c.name} ${c.group} ${c.category}')))
                    c
              ];
              _baseLower = [for (final c in _base) c.name.toLowerCase()];
            }
            final withGuide = find.isEmpty
                ? _base
                : [
                    for (var i = 0; i < _base.length; i++)
                      if (_baseLower[i].contains(find)) _base[i]
                  ];
            return Column(children: [
              Padding(
                padding: const EdgeInsets.all(14),
                child: TextField(
                  controller: _voiceCtl,
                  decoration: InputDecoration(
                    hintText: 'Search channel',
                    prefixIcon: const Icon(Icons.search),
                    isDense: true,
                    suffixIcon: VoiceMicButton(
                        controller: _voiceCtl,
                        mode: VoiceMode.search,
                        size: 34,
                        iconSize: 19,
                        onSearch: (v) => setState(
                            () => find = v.trim().toLowerCase())),
                  ),
                  onChanged: (v) =>
                      setState(() => find = v.trim().toLowerCase()),
                ),
              ),
              if (guide.value.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  child: Text(tr(
                      'Guide not loaded yet — use Update EPG from Settings → Program guide (EPG)')),
                )
              else
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text('${withGuide.length} channels with guide'),
                  ),
                ),
              Expanded(
                child: ListView.builder(
                  addAutomaticKeepAlives: false,
                  padding: const EdgeInsets.all(14),
                  itemCount: withGuide.length,
                  itemBuilder: (_, i) {
                    final c = withGuide[i];
                    final now = nowTitleFor(c);
                    final next = nextTitleFor(c);
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Glass(
                        radius: 18,
                        padding: const EdgeInsets.all(12),
                        onTap: () async {
                          // Recheck at tap time (live.dart _open does):
                          // the row was built under the old gate state.
                          if (!AdultGate.open &&
                              _adultChannel.hasMatch(
                                  '${c.name} ${c.group} ${c.category}')) {
                            return;
                          }
                          final list = lib.channels;
                          final idx = list.indexOf(c);
                          if (idx >= 0 &&
                              !await playChannel(list, idx) &&
                              context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                    content: Text(tr('No internet connection'))));
                          }
                        },
                        child: Row(children: [
                          SizedBox(
                            width: 46,
                            height: 46,
                            child: c.logo.startsWith('http')
                                ? CachedImage(c.logo,
                                    cacheWidth: 140,
                                    errorBuilder: (_, __, ___) =>
                                        const Icon(Icons.live_tv))
                                : const Icon(Icons.live_tv),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(c.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                          fontWeight: FontWeight.w700)),
                                  Text(now == null ? '—' : 'Now: $now',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 12)),
                                  if (next != null)
                                    Text('Next: $next',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(fontSize: 12)),
                                ]),
                          ),
                          const Icon(Icons.play_arrow),
                        ]),
                      ),
                    );
                  },
                ),
              ),
            ]);
          },
        ),
      );
}

int? _time(String s) {
  final m = RegExp(r'^(\d{8})(\d{6})\s*([+-]\d{4})?').firstMatch(s);
  if (m == null) return null;
  final z = m[3] ?? '+0000';
  return DateTime.tryParse(
          '${m[1]}T${m[2]}${z.substring(0, 3)}:${z.substring(3)}')
      ?.millisecondsSinceEpoch;
}

String _text(String s) => s
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'")
    .replaceAll('&amp;', '&');

/// Reads the XMLTV file piece by piece and keeps only our channels.
Future<Map<String, List>> _download((String, Set<String>) job) async {
  final (url, wanted) = job;
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
  try {
    final req =
        await client.getUrl(Uri.parse(url)).timeout(const Duration(seconds: 20));
    final res = await req.close().timeout(const Duration(seconds: 30));
    if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
    Stream<List<int>> bytes = res;
    if (url.endsWith('.gz')) bytes = bytes.transform(gzip.decoder);
    final block = RegExp(r'<(channel|programme)\s([^>]*)>(.*?)</\1>', dotAll: true);
    String attr(String a, String n) =>
        RegExp('\\b$n="([^"]*)"').firstMatch(a)?[1] ?? '';
    final ids = <String, String>{};
    final out = <String, List>{};
    final from = DateTime.now().millisecondsSinceEpoch;
    final to = from + const Duration(hours: 24).inMilliseconds;
    var buffer = '';
    var total = 0;
    await for (final part in bytes
        .transform(const Utf8Decoder(allowMalformed: true))
        .timeout(const Duration(seconds: 60))) {
      total += part.length;
      buffer += part;
      // Self-closing <channel .../> never matches the block regex and
      // accumulated in the buffer (rescanned every chunk, whole file
      // in memory on channel-heavy guides).
      buffer = buffer.replaceAll(
          RegExp(r'<(?:channel|programme)\b[^>]*/>'), '');
      var end = 0;
      for (final m in block.allMatches(buffer)) {
        end = m.end;
        if (m[1] == 'channel') {
          final cid = attr(m[2]!, 'id');
          // tvg-id match: the XMLTV channel id IS the playlist
          // tvg-id (often with no usable display-name at all).
          // Wanted holds every epgKeysFor variant, so check the
          // id's variants too and keep programmes under all keys
          // the wanted set knows for this channel.
          final matched = <String>{
            for (final k in epgKeysFor(cid, cid))
              if (wanted.contains(k)) k,
          };
          for (final n in RegExp(r'<display-name[^>]*>([^<]*)<').allMatches(m[3]!)) {
            final k = _key(_text(n[1]!));
            if (wanted.contains(k)) matched.add(k);
          }
          if (matched.isNotEmpty) {
            // Programme rows fan out to every matched key below
            // via a joined key, split again when storing.
            ids[cid] = matched.join('\u0001');
          }
        } else {
          final joined = ids[attr(m[2]!, 'channel')];
          if (joined == null) continue;
          final a = _time(attr(m[2]!, 'start')), b = _time(attr(m[2]!, 'stop'));
          final t = RegExp(r'<title[^>]*>([^<]*)<').firstMatch(m[3]!)?[1];
          if (a == null || b == null || t == null || b < from || a > to) continue;
          for (final k in joined.split('\u0001')) {
            (out[k] ??= []).add([a, b, _text(t)]);
          }
        }
      }
      buffer = buffer.substring(end);
      // Cap an unmatched tail (malformed/huge block): keep only the
      // last 256KB so memory stays bounded on any guide file.
      if (buffer.length > 1024 * 1024) {
        buffer = buffer.substring(buffer.length - 256 * 1024);
      }
      // Whole-guide cap: the tail cap above bounds memory, but an
      // endless/gzip-bomb guide (user-entered URL) would stream and
      // regex-rescan forever on idle timeouts alone. Past 128M
      // decoded chars, keep what parsed so far and stop.
      if (total > 128 * 1024 * 1024) break;
    }
    return out;
  } finally {
    client.close(force: true);
  }
}

class EpgSettings extends StatefulWidget {
  const EpgSettings({super.key});
  @override
  State<EpgSettings> createState() => _EpgState();
}

class _EpgState extends State<EpgSettings> {
  final link = TextEditingController();
  Set<String> picked = {};
  bool auto = true; // 'epgSources' empty/'auto' = Auto, as the old app
  bool _touched = false;
  String status = '';
  bool busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    link.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final p = await getPref('epgSources') ?? '';
    final l = await getPref('epgLink') ?? '';
    if (!mounted || _touched) return;
    setState(() {
      final saved = p.split('\n').where(_sources.containsKey).toSet();
      auto = saved.isEmpty;
      picked = auto ? _autoSources() : saved;
      if (link.text.isEmpty) link.text = l; // don't clobber typing
    });
  }

  void _persist() =>
      setPref('epgSources', auto ? 'auto' : picked.join('\n'));

  Future<void> _update() async {
    if (busy) return;
    final extra = link.text.trim();
    if (auto) picked = _autoSources(); // library may have loaded since
    final urls = [
      for (final n in picked) _sources[n]!,
      if (extra.startsWith('http')) extra,
    ];
    if (urls.isEmpty) return setState(() => status = tr('Choose a guide first'));
    // Busy BEFORE the pref awaits: double-tap ran two downloads that
    // overwrote each other's guide/cache.
    setState(() {
      busy = true;
      status = tr('Loading… please wait');
    });
    try {
      await _updateInner(extra, urls);
    } catch (e) {
      debugPrint('Guide update failed: $e');
      if (mounted) setState(() => status = tr('Could not load guide'));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _updateInner(String extra, List<String> urls) async {
    _persist();
    await setPref('epgLink', extra);
    final wanted = {
      for (final c in library.value?.channels ?? <Channel>[])
        ...epgKeysFor(c.name, c.tvgId)
    };
    final all = <String, List>{};
    var failed = 0;
    for (final u in urls) {
      try {
        // Merge, not addAll: same channel in two sources must keep
        // both programme lists, not lose the first source's.
        for (final e in (await compute(_download, (u, wanted))).entries) {
          // Dedupe exact programmes: the same channel in two sources
          // (or repeated in one XML) listed every programme twice.
          final List list = all[e.key] ??= [];
          final Set<String> seen = {
            for (final p in list) if (p is List) '${p[0]}|${p[1]}|${p[2]}'
          };
          for (final p in e.value) {
            if (p is List && p.length >= 3 &&
                seen.add('${p[0]}|${p[1]}|${p[2]}')) {
              list.add(p);
            }
          }
        }
      } catch (e) {
        debugPrint('Guide failed: $e');
        failed++;
      }
    }
    if (all.isNotEmpty) {
      _guideGen++; // fresh guide wins over any cache read in flight
      guide.value = all;
      try {
        final cache = await _cacheFile();
        if (cache != null) await cache.writeAsString(jsonEncode(all));
      } catch (e) {
        debugPrint('Guide cache write failed: $e');
      }
    }
    if (!mounted) return;
    setState(() {
      status = all.isEmpty
          ? tr('Guide could not be loaded — the previous guide was kept') +
              (failed > 0
                  ? tr(' · {n} sources could not be loaded')
                      .replaceAll('{n}', '$failed')
                  : '')
          : tr('Guide found for {n} channels')
                  .replaceAll(
                      '{n}',
                      '${(library.value?.channels ?? <Channel>[]).where((c) => epgKeysFor(c.name, c.tvgId).any(all.containsKey)).length}') +
              (failed > 0
                  ? tr(' · {n} sources could not be loaded')
                      .replaceAll('{n}', '$failed')
                  : '');
    });
  }

  Future<void> _clear() async {
    if (busy) return;
    // Busy during the delete too: an Update tapped mid-clear wrote
    // a fresh guide/cache that this delete then removed under it.
    setState(() => busy = true);
    try {
      await clearGuide();
      if (mounted) setState(() => status = tr('Guide deleted'));
    } catch (e) {
      debugPrint('Guide clear failed: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Glass(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: Text(tr('Choose guide sources')),
            subtitle: Text(auto
                ? '${tr('Sources: Auto — ')}${picked.length}'
                : tr('Sources: your selection')),
            children: [
              for (final n in _sources.keys)
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(n),
                  value: picked.contains(n),
                  onChanged: (on) {
                    _touched = true;
                    setState(() {
                      auto = false;
                      on ? picked.add(n) : picked.remove(n);
                    });
                    _persist();
                  },
                ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                    onPressed: () {
                      _touched = true;
                      setState(() {
                        auto = true;
                        picked = _autoSources();
                      });
                      _persist();
                    },
                    child: const Text('Back to Auto')),
              ),
            ],
          ),
          TextField(
            controller: link,
            autocorrect: false,
            decoration: const InputDecoration(
                labelText: 'Extra EPG link (optional)'),
            onChanged: (v) {
              _touched = true;
              setPref('epgLink', v.trim());
            },
          ),
          const SizedBox(height: 8),
          Wrap(spacing: 8, children: [
            FilledButton(
                onPressed: busy ? null : _update, child: const Text('Update EPG')),
            TextButton(
                onPressed: busy ? null : _clear, child: const Text('Clear')),
          ]),
          Text(status),
        ]),
      );
}
