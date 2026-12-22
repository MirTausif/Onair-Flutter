import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'channel.dart';
import 'theme.dart';

const _base = 'https://onair-sport-live.tausif01729.workers.dev/kick';

Future<Map> _get(String path) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
  try {
    final res = await (await client.getUrl(Uri.parse('$_base$path')))
        .close()
        .timeout(const Duration(seconds: 15));
    final body = await res.transform(utf8.decoder).join();
    if (res.statusCode != 200) throw HttpException('${res.statusCode}');
    return jsonDecode(body) as Map;
  } finally {
    client.close();
  }
}

String _count(num n) =>
    n >= 1000 ? '${(n / 1000).toStringAsFixed(1)}K' : '$n';

/// Live Kick streams through the same server the old app used.
/// Streams marked 18+ are not shown.
class GamingScreen extends StatefulWidget {
  const GamingScreen({super.key});
  @override
  State<GamingScreen> createState() => _GamingState();
}

class _GamingState extends State<GamingScreen> {
  List<Map> streams = [], categories = [];
  String sort = 'viewers', find = '';
  Map? category;
  bool loading = true, failed = false;
  int request = 0;

  @override
  void initState() {
    super.initState();
    loadFollows();
    _load();
    _get('/popular').then((j) {
      if (mounted) {
        setState(() => categories = (j['categories'] as List).cast<Map>());
      }
    }).catchError((_) {});
  }

  Future<void> _load() async {
    final mine = ++request; // a slower, older answer is ignored
    setState(() {
      loading = true;
      failed = false;
    });
    try {
      final id = category == null ? '' : '&category=${category!['id']}';
      final j = await _get('/live?limit=60&sort=$sort$id');
      if (!mounted || mine != request) return;
      setState(() {
        streams = [
          for (final s in (j['streams'] as List).cast<Map>())
            if (s['mature'] != true) s
        ];
        loading = false;
      });
    } catch (_) {
      if (!mounted || mine != request) return;
      setState(() {
        loading = false;
        failed = true;
      });
    }
  }

  Widget _picture(String url, IconData fallback) => url.startsWith('https://')
      ? Image.network(url,
          fit: BoxFit.cover,
          cacheWidth: 500,
          errorBuilder: (_, __, ___) => Icon(fallback))
      : Icon(fallback);

  void _channel(String slug) => Navigator.push(
      context,
      MaterialPageRoute(
          builder: (_) => ChannelPage(slug: slug, fetch: _get)));

  Widget _stream(Map s) => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Glass(
          radius: 22,
          padding: const EdgeInsets.all(10),
          onTap: () => _channel('${s['slug']}'),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: AspectRatio(
                  aspectRatio: 16 / 9,
                  child: _picture('${s['thumb']}', Icons.live_tv)),
            ),
            const SizedBox(height: 8),
            Text('${s['title']}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w700)),
            Text(
                '🔴 ${_count(s['viewers'] as num? ?? 0)} · ${s['slug']} · ${(s['category'] as Map?)?['name'] ?? ''}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12)),
          ]),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final shown = [
      for (final s in streams)
        if ('${s['title']} ${s['slug']}'.toLowerCase().contains(find)) s
    ];
    return RefreshIndicator(
      onRefresh: _load,
      edgeOffset: pad.top,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(14, pad.top + 12, 14, pad.bottom + 16),
        children: [
          TextField(
            onChanged: (v) => setState(() => find = v.trim().toLowerCase()),
            // Keyboard "search" opens the channel with exactly this name.
            textInputAction: TextInputAction.search,
            onSubmitted: (v) {
              if (v.trim().isNotEmpty) _channel(v.trim());
            },
            decoration: const InputDecoration(
                hintText: 'Search Gaming Arena',
                prefixIcon: Icon(Icons.search),
                isDense: true),
          ),
          const SizedBox(height: 8),
          Wrap(spacing: 8, children: [
            for (final e in const {
              'viewers': 'Most viewers',
              'new': 'Newest'
            }.entries)
              ChoiceChip(
                label: Text(e.value),
                selected: sort == e.key,
                onSelected: (_) {
                  sort = e.key;
                  _load();
                },
              ),
          ]),
          ValueListenableBuilder<List<String>>(
            valueListenable: follows,
            builder: (_, f, __) => Wrap(spacing: 8, children: [
              for (final slug in f)
                ActionChip(
                    label: Text('★ $slug'), onPressed: () => _channel(slug)),
            ]),
          ),
          if (categories.isNotEmpty) ...[
            const SizedBox(height: 8),
            const Text('Popular Categories',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            SizedBox(
              height: 148,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: categories.length,
                separatorBuilder: (_, __) => const SizedBox(width: 10),
                itemBuilder: (_, i) {
                  final c = categories[i];
                  final on = category?['id'] == c['id'];
                  return SizedBox(
                    width: 96,
                    child: GestureDetector(
                      // Tapping the chosen category again clears it.
                      onTap: () {
                        category = on ? null : c;
                        _load();
                      },
                      child: Column(children: [
                        Expanded(
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(14),
                            child: SizedBox.expand(
                                child: _picture(
                                    '${c['thumb']}', Icons.sports_esports)),
                          ),
                        ),
                        Text('${on ? '✓ ' : ''}${c['name']}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 12)),
                      ]),
                    ),
                  );
                },
              ),
            ),
          ],
          const SizedBox(height: 12),
          if (loading)
            const Center(child: CircularProgressIndicator())
          else if (failed)
            Center(
                child: TextButton(
                    onPressed: _load,
                    child: const Text('আনা গেল না। আবার চেষ্টা করুন')))
          else if (shown.isEmpty)
            const Center(child: Text('কিছু পাওয়া যায়নি'))
          else
            for (final s in shown) _stream(s),
        ],
      ),
    );
  }
}
