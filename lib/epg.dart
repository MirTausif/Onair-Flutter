import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'bridge.dart';
import 'data.dart';
import 'theme.dart';

/// Channel name key -> programmes as [start, stop, title].
final guide = ValueNotifier<Map<String, List>>({});

const _base = 'https://epgshare01.online/epgshare01/epg_ripper_';
const _sources = {
  'India': '${_base}IN1.xml.gz',
  'United States': '${_base}US2.xml.gz',
  'United Kingdom': '${_base}UK1.xml.gz',
  'Canada': '${_base}CA2.xml.gz',
  'Australia': '${_base}AU1.xml.gz',
  'Germany': '${_base}DE1.xml.gz',
  'France': '${_base}FR1.xml.gz',
  'Spain': '${_base}ES1.xml.gz',
  'Italy': '${_base}IT1.xml.gz',
  'Turkey': '${_base}TR1.xml.gz',
  'Brazil': '${_base}BR1.xml.gz',
  'UAE and Arabic': '${_base}AE1.xml.gz',
};

String _key(String name) => name
    .toLowerCase()
    .replaceAll(RegExp(r'\(.*?\)|\[.*?\]|\b(hd|fhd|sd|4k)\b'), '')
    .replaceAll(RegExp(r'[\s\-_.|:]'), '');

File get _cache => File('${Directory.systemTemp.path}/epg.json');

Future<void> loadGuide() async {
  try {
    if (await _cache.exists()) {
      guide.value = Map<String, List>.from(
          jsonDecode(await _cache.readAsString()) as Map);
    }
  } catch (e) {
    debugPrint('Guide cache failed: $e');
  }
}

/// Title of the programme on air now, or null.
String? nowTitle(String channel) {
  final now = DateTime.now().millisecondsSinceEpoch;
  for (final p in guide.value[_key(channel)] ?? const []) {
    if (p[0] <= now && now < p[1]) return p[2] as String;
  }
  return null;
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
    final res = await (await client.getUrl(Uri.parse(url))).close();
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
    await for (final part
        in bytes.transform(const Utf8Decoder(allowMalformed: true))) {
      buffer += part;
      var end = 0;
      for (final m in block.allMatches(buffer)) {
        end = m.end;
        if (m[1] == 'channel') {
          for (final n in RegExp(r'<display-name[^>]*>([^<]*)<').allMatches(m[3]!)) {
            final k = _key(_text(n[1]!));
            if (wanted.contains(k)) ids[attr(m[2]!, 'id')] = k;
          }
        } else {
          final k = ids[attr(m[2]!, 'channel')];
          if (k == null) continue;
          final a = _time(attr(m[2]!, 'start')), b = _time(attr(m[2]!, 'stop'));
          final t = RegExp(r'<title[^>]*>([^<]*)<').firstMatch(m[3]!)?[1];
          if (a == null || b == null || t == null || b < from || a > to) continue;
          (out[k] ??= []).add([a, b, _text(t)]);
        }
      }
      buffer = buffer.substring(end);
    }
    return out;
  } finally {
    client.close();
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
    if (!mounted) return;
    setState(() {
      picked = p.split('\n').where(_sources.containsKey).toSet();
      link.text = l;
    });
  }

  Future<void> _update() async {
    final extra = link.text.trim();
    final urls = [
      for (final n in picked) _sources[n]!,
      if (extra.startsWith('http')) extra,
    ];
    if (urls.isEmpty) return setState(() => status = 'আগে একটা guide বেছে নিন');
    await setPref('epgSources', picked.join('\n'));
    await setPref('epgLink', extra);
    if (!mounted) return;
    setState(() {
      busy = true;
      status = 'আনা হচ্ছে…';
    });
    final wanted = {
      for (final c in library.value?.channels ?? <Channel>[]) _key(c.name)
    };
    final all = <String, List>{};
    var failed = 0;
    for (final u in urls) {
      try {
        all.addAll(await compute(_download, (u, wanted)));
      } catch (e) {
        debugPrint('Guide failed: $e');
        failed++;
      }
    }
    if (all.isNotEmpty) {
      guide.value = all;
      await _cache.writeAsString(jsonEncode(all));
    }
    if (!mounted) return;
    setState(() {
      busy = false;
      status = '${all.length} টা channel-এর guide পাওয়া গেছে'
          '${failed > 0 ? ' · $failed টা source আনা যায়নি' : ''}';
    });
  }

  Future<void> _clear() async {
    guide.value = {};
    if (await _cache.exists()) await _cache.delete();
    if (mounted) setState(() => status = 'Guide মুছে ফেলা হয়েছে');
  }

  @override
  Widget build(BuildContext context) => Glass(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Wrap(spacing: 8, children: [
            for (final n in _sources.keys)
              FilterChip(
                label: Text(n),
                selected: picked.contains(n),
                onSelected: (on) =>
                    setState(() => on ? picked.add(n) : picked.remove(n)),
              ),
          ]),
          TextField(
            controller: link,
            decoration: const InputDecoration(hintText: 'Extra EPG link (optional)'),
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
