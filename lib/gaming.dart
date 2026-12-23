import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;
import 'package:flutter/material.dart';
import 'adult.dart' show AdultGate;
import 'bridge.dart';
import 'channel.dart';
import 'theme.dart';

const _base = 'https://onair-sport-live.tausif01729.workers.dev/kick';

Future<Map> _get(String path) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
  try {
    final req = await client
        .getUrl(Uri.parse('$_base$path'))
        .timeout(const Duration(seconds: 12));
    final res = await req.close().timeout(const Duration(seconds: 15));
    final bytes = BytesBuilder(copy: false);
    final watch = Stopwatch()..start();
    await for (final chunk in res.timeout(const Duration(seconds: 15))) {
      bytes.add(chunk);
      if (bytes.length > 4 * 1024 * 1024 ||
          watch.elapsed.inSeconds > 30) {
        break;
      }
    }
    if (res.statusCode != 200) throw HttpException('${res.statusCode}');
    final decoded =
        jsonDecode(utf8.decode(bytes.takeBytes(), allowMalformed: true));
    if (decoded is! Map) throw const FormatException('not a map');
    return decoded;
  } finally {
    client.close(force: true);
  }
}

String _str(dynamic v) => v == null ? '' : '$v';
// 1e400 / "Infinity" / "NaN" reached kickCount().toInt() /
// toStringAsFixed and threw in build; clamp like youtube _n.
num _num(dynamic v) {
  final n = v is num ? v : num.tryParse(_str(v)) ?? 0;
  return n.isFinite ? n.clamp(0, 9007199254740991) : 0;
}
// Truthy, not only bool true: a Worker/Kick shape sending
// "true"/1 for mature bypassed the 18+ filter entirely.
bool _truthy(dynamic v) =>
    v == true || v == 1 || (v is String && v.toLowerCase() == 'true');
bool _mature(Map s) => _truthy(s['mature']) || _truthy(s['is_mature']);

/// Gaming Arena (Kick). Screenshot 26: search, Home/Browse/Following/Clips,
/// Most viewers/Newest/18+ only, Popular Categories, Popular Clips.
/// Tapping a stream opens the native channel page (HLS in the native
/// player, never the Kick web player). Mature streams only with 18+ ON.
class GamingScreen extends StatefulWidget {
  const GamingScreen({super.key});
  @override
  State<GamingScreen> createState() => _GamingState();
}

class _GamingState extends State<GamingScreen> {
  List<Map> streams = [], categories = [], clips = [], foundCats = [];
  String tab = 'Home'; // Home | Browse | Following | Clips
  String sort = 'viewers'; // viewers | new
  bool matureOnly = false, ok18 = false;
  // ValueNotifier, not setState: typing rebuilt header + every
  // visible Glass stream card per keystroke.
  final _find = ValueNotifier<String>('');
  Map? category;
  int? liveTotal;
  bool loading = true, failed = false, clipsFailed = false;
  int request = 0, catRequest = 0;
  Timer? _catDebounce;

  @override
  void initState() {
    super.initState();
    loadFollows();
    // Live gate, not a one-shot pref read: streams were filtered with
    // ok18=false before the pref arrived, and toggling 18+ in Settings
    // never reached this already-visited tab.
    ok18 = AdultGate.open;
    AdultGate.enabled.addListener(_gateChanged);
    AdultGate.unlockTick.addListener(_gateChanged);
    _load();
    _get('/popular').then((j) {
      if (mounted) setState(() => categories = _maps(j['categories']));
    }).catchError((_) {});
    _get('/stats').then((j) {
      if (mounted && j['live_total'] != null) {
        setState(() => liveTotal = _num(j['live_total']).toInt());
      }
    }).catchError((_) {});
    // Clips load lazily on first Clips tab: the Kick clips fetch
    // competed with streams/categories/stats at first open.
  }

  void _gateChanged() {
    if (!mounted || ok18 == AdultGate.open) return;
    setState(() {
      ok18 = AdultGate.open;
      if (!ok18) {
        matureOnly = false;
        // Drop mature cards NOW: they stayed visible/tappable until
        // the reload landed (forever if it failed).
        streams = [for (final s in streams) if (!_mature(s)) s];
        clips = [for (final c in clips) if (!_mature(c)) c];
      }
    });
    _load(); // mature streams appear/disappear with the gate
  }

  @override
  void dispose() {
    _find.dispose();
    _catDebounce?.cancel();
    AdultGate.enabled.removeListener(_gateChanged);
    AdultGate.unlockTick.removeListener(_gateChanged);
    super.dispose();
  }

  static List<Map> _maps(dynamic v) =>
      v is List ? [for (final e in v) if (e is Map) e] : [];

  bool clipsLoaded = false;
  bool _clipsStarted = false;
  // Lowercased search haystacks, rebuilt only when the streams
  // list itself is replaced (load/gate), not per keystroke.
  List<Map>? _haySrc;
  List<String> _hay = const [];

  Future<void> _loadClips() async {
    _clipsStarted = true;
    try {
      final j = await kickJson('https://kick.com/api/v2/clips?sort=view');
      final list = j is Map ? j['clips'] : null;
      if (!mounted) return;
      setState(() {
        clipsLoaded = true;
        if (list is List) {
          clips = [for (final c in list) if (c is Map) c];
          clipsFailed = false;
        } else {
          clipsFailed = true;
        }
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          clipsLoaded = true;
          clipsFailed = true;
        });
      }
    }
  }

  bool _visible(Map s) {
    if (_mature(s) && !ok18) return false;
    if (matureOnly && !_mature(s)) return false;
    return true;
  }

  Future<void> _load() async {
    final mine = ++request;
    if (!mounted) return;
    setState(() {
      loading = true;
      failed = false;
    });
    try {
      final id = category == null
          ? ''
          : '&category=${Uri.encodeQueryComponent(_str(category!['id']))}';
      final j = await _get('/live?limit=100&sort=$sort$id');
      if (!mounted || mine != request) return;
      setState(() {
        streams = [
          for (final s in _maps(j['streams']))
            if (_visible(s)) s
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

  Future<void> _searchCategories(String q) async {
    final mine = ++catRequest;
    if (q.trim().length < 2) {
      if (mounted) setState(() => foundCats = []);
      return;
    }
    try {
      final j =
          await _get('/categories?q=${Uri.encodeQueryComponent(q.trim())}');
      // A slower earlier search must not overwrite a newer one.
      if (mounted && mine == catRequest) {
        setState(() => foundCats = _maps(j['categories']));
      }
    } catch (_) {}
  }

  Widget _picture(String url, IconData fallback, {int cacheWidth = 500}) =>
      url.startsWith('https://')
          ? Image.network(url,
              fit: BoxFit.cover,
              cacheWidth: cacheWidth,
              errorBuilder: (_, __, ___) => Icon(fallback))
          : Icon(fallback);

  void _channel(String slug) {
    if (slug.isEmpty || slug == 'null') return;
    pushOnce(
      context,
      MaterialPageRoute(
          builder: (_) => ChannelPage(slug: slug, fetch: _get)));
  }

  Widget _stream(Map s) => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Glass(
          radius: 22,
          padding: const EdgeInsets.all(10),
          semanticLabel: _str(s['title']).isEmpty
              ? _str(s['slug'])
              : '${_str(s['title'])}'
                  '${_str(s['slug']).isEmpty ? '' : ', ${_str(s['slug'])}'}',
          onTap: () => _channel(_str(s['slug'])),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: AspectRatio(
                aspectRatio: 16 / 9,
                child: Stack(fit: StackFit.expand, children: [
                  _picture(_str(s['thumb']), Icons.live_tv),
                  Positioned(
                    left: 8,
                    top: 8,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                          color: Colors.red,
                          borderRadius: BorderRadius.circular(6)),
                      child: Text(
                          'LIVE · ${kickCount(_num(s['viewers']))}',
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 11,
                              fontWeight: FontWeight.w800)),
                    ),
                  ),
                  if (_mature(s))
                    const Positioned(
                      right: 8,
                      top: 8,
                      child: Chip(
                          label: Text('18+', style: TextStyle(fontSize: 11)),
                          visualDensity: VisualDensity.compact),
                    ),
                ]),
              ),
            ),
            const SizedBox(height: 8),
            Text(_str(s['title']),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w700)),
            Text(
                '${_str(s['slug'])} · ${s['category'] is Map ? _str((s['category'] as Map)['name']) : _str(s['category'])}'
                '${_str(s['language']).isEmpty ? '' : ' · ${_str(s['language'])}'}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12)),
          ]),
        ),
      );

  Widget _categoryCard(Map c, {double width = 96}) {
    final on = category?['id'] == c['id'];
    void tap() {
      setState(() {
        category = on ? null : c;
        tab = 'Home';
      });
      _load();
    }

    return SizedBox(
      width: width,
      child: PosterSemantics(
        label: _str(c['name']),
        selected: on,
        onTap: tap,
        child: GestureDetector(
        onTap: tap,
        child: Column(children: [
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: SizedBox.expand(
                  child: _picture(_str(c['thumb']), Icons.sports_esports,
                      cacheWidth: 300)),
            ),
          ),
          Text('${on ? '✓ ' : ''}${_str(c['name'])}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12)),
          if (c['viewers'] is num)
            Text('${kickCount(_num(c['viewers']))} watching',
                maxLines: 1,
                style: const TextStyle(fontSize: 11)),
        ]),
        ),
      ),
    );
  }

  Widget _clipCard(Map c) {
    final ch = c['channel'] is Map ? c['channel'] as Map : const {};
    final slug = '${ch['slug'] ?? ''}';
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Glass(
        radius: 18,
        padding: const EdgeInsets.all(10),
        semanticLabel: _str(c['title']),
        onTap: () async {
          if (_mature(c) && !AdultGate.open) return;
          final url = _str(c['clip_url'] ?? c['video_url']);
          if (url.startsWith('http')) {
            await play([url], [_str(c['title'])], 0,
                referer: slug.isEmpty
                    ? null
                    : 'https://kick.com/${Uri.encodeComponent(slug)}');
          } else if (slug.isNotEmpty) {
            _channel(slug);
          }
        },
        child: Row(children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(
              width: 128,
              height: 72,
              child: _picture(
                  _str(c['thumbnail_url']), Icons.play_arrow,
                  cacheWidth: 360),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(_str(c['title']),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w700)),
              Text(
                  '$slug · ${kickCount(_num(c['views'] ?? c['view_count']))} views',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12)),
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _header(EdgeInsets pad) => Padding(
        padding: EdgeInsets.fromLTRB(14, pad.top + 12, 14, 0),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          TextField(
            onChanged: (v) {
              _find.value = v.trim().toLowerCase();
              // Debounced: a network search per keystroke was a
              // request storm on the Worker while typing.
              _catDebounce?.cancel();
              if (tab == 'Browse') {
                _catDebounce = Timer(const Duration(milliseconds: 300),
                    () => _searchCategories(v));
              }
            },
            textInputAction: TextInputAction.search,
            onSubmitted: (v) {
              final slug = v.trim().toLowerCase();
              if (slug.isEmpty || tab == 'Browse') return;
              if (RegExp(r'^[a-z0-9_-]+$').hasMatch(slug)) {
                _channel(slug);
              } else {
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                    content: Text('Channel-এর নাম এক শব্দে লিখুন')));
              }
            },
            decoration: const InputDecoration(
                hintText: 'Search Gaming Arena',
                prefixIcon: Icon(Icons.search),
                isDense: true),
          ),
          const SizedBox(height: 8),
          Wrap(spacing: 8, children: [
            for (final t in const ['Home', 'Browse', 'Following', 'Clips'])
              ChoiceChip(
                label: Text(t),
                selected: tab == t,
                onSelected: (_) {
                  setState(() => tab = t);
                  if (t == 'Clips' && !_clipsStarted) _loadClips();
                },
              ),
          ]),
          const SizedBox(height: 6),
          Wrap(spacing: 8, children: [
            ChoiceChip(
              label: const Text('Most viewers'),
              selected: sort == 'viewers' && !matureOnly,
              onSelected: (_) {
                sort = 'viewers';
                matureOnly = false;
                _load();
              },
            ),
            ChoiceChip(
              label: const Text('Newest'),
              selected: sort == 'new' && !matureOnly,
              onSelected: (_) {
                sort = 'new';
                matureOnly = false;
                _load();
              },
            ),
            ChoiceChip(
              label: const Text('18+ only'),
              selected: matureOnly,
              onSelected: (_) {
                if (!ok18) {
                  ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                      content: Text(
                          'Settings-এ "I am above 18" ON করুন')));
                  return;
                }
                matureOnly = !matureOnly;
                _load();
              },
            ),
            if (category != null)
              ActionChip(
                label: Text('${_str(category!['name'])} ✕'),
                onPressed: () {
                  category = null;
                  _load();
                },
              ),
          ]),
          if (liveTotal != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('🔴 ${kickCount(liveTotal!)} live now on Kick',
                  style: const TextStyle(fontSize: 12)),
            ),
          const SizedBox(height: 8),
        ]),
      );

  Widget _homeBody() {
    if (loading) return const Center(child: CircularProgressIndicator());
    if (failed) {
      return LayoutBuilder(
          builder: (_, box) => SingleChildScrollView(
                physics: const AlwaysScrollableScrollPhysics(),
                child: SizedBox(
                  height: box.maxHeight,
                  child: Center(
                      child: TextButton(
                          onPressed: _load,
                          child:
                              const Text('আনা গেল না। আবার চেষ্টা করুন'))),
                ),
              ));
    }
    // Item 0 = Popular Categories rail, then lazy stream cards.
    // Only this list rebuilds while typing in search.
    return ValueListenableBuilder<String>(
      valueListenable: _find,
      builder: (_, find, __) {
        if (!identical(_haySrc, streams)) {
          _haySrc = streams;
          _hay = [
            for (final s in streams)
              '${_str(s['title'])} ${_str(s['slug'])}'.toLowerCase()
          ];
        }
        final shown = [
          for (var i = 0; i < streams.length; i++)
            if (_visible(streams[i]) && _hay[i].contains(find)) streams[i]
        ];
        return ListView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
      itemCount: shown.length + 1,
      itemBuilder: (_, i) {
        if (i == 0) {
          if (categories.isEmpty) return const SizedBox();
          return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Popular Categories',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            SizedBox(
              height: 150,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: categories.length,
                separatorBuilder: (_, __) => const SizedBox(width: 10),
                itemBuilder: (_, j) => _categoryCard(categories[j]),
              ),
            ),
            const SizedBox(height: 12),
            Text(
                category == null
                    ? 'Live streams now'
                    : '${_str(category!['name'])} — live now',
                style:
                    const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            if (shown.isEmpty) const Text('কিছু পাওয়া যায়নি'),
          ]);
        }
        return _stream(shown[i - 1]);
      },
        );
      },
    );
  }

  Widget _browseBody() {
    final list = foundCats.isNotEmpty ? foundCats : categories;
    if (list.isEmpty) {
      // Dead-end text before (and not scrollable, so the
      // RefreshIndicator around it could never trigger either).
      return Center(
          child: TextButton(
              onPressed: _load,
              child: const Text('Category আনা গেল না। আবার চেষ্টা করুন')));
    }
    return GridView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: gridCols(context, target: 115),
        mainAxisSpacing: 12,
        crossAxisSpacing: 10,
        childAspectRatio: 0.72,
      ),
      itemCount: list.length,
      itemBuilder: (_, i) => _categoryCard(list[i], width: double.infinity),
    );
  }

  Widget _followingBody() => ValueListenableBuilder<List<String>>(
        valueListenable: follows,
        builder: (_, f, __) {
          if (f.isEmpty) {
            return const Center(
                child: Text('এখনো কাউকে follow করা হয়নি'));
          }
          return ListView.builder(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
            itemCount: f.length,
            itemBuilder: (_, i) => ListTile(
              leading: const CircleAvatar(child: Icon(Icons.person)),
              title: Text(f[i]),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => _channel(f[i]),
            ),
          );
        },
      );

  Widget _clipsBody() {
    final shown = [
      for (final c in clips)
        if (ok18 || !_mature(c)) c
    ];
    if (clipsFailed && shown.isEmpty) {
      return Center(
          child: TextButton(
              onPressed: _loadClips,
              child: const Text('Clips আনা গেল না। আবার চেষ্টা করুন')));
    }
    if (shown.isEmpty) {
      return Center(
          child: clipsLoaded
              ? TextButton(
                  onPressed: _loadClips,
                  child: const Text('Clips পাওয়া যায়নি। আবার চেষ্টা করুন'))
              : const CircularProgressIndicator());
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
      itemCount: shown.length + 1,
      itemBuilder: (_, i) => i == 0
          ? const Padding(
              padding: EdgeInsets.only(bottom: 10),
              child: Text('Popular Clips',
                  style:
                      TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
            )
          : _clipCard(shown[i - 1]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    return Column(children: [
      _header(pad),
      Expanded(
        child: RefreshIndicator(
          onRefresh: () async {
            await _load();
            if (_clipsStarted) await _loadClips();
          },
          child: tab == 'Browse'
              ? _browseBody()
              : tab == 'Following'
                  ? _followingBody()
                  : tab == 'Clips'
                      ? _clipsBody()
                      : _homeBody(),
        ),
      ),
    ]);
  }
}
