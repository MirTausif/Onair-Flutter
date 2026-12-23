import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'adult.dart' show AdultGate;
import 'bridge.dart';
import 'theme.dart';

/// Followed Kick channel names, saved on the phone.
final follows = ValueNotifier<List<String>>([]);

Future<void>? _followsLoading;

Future<void> loadFollows() {
  // Cached future + toggle awaits it: toggling before the load
  // landed overwrote the pref with a one-entry list (all other
  // follows lost), then the load resurrected the old list.
  return _followsLoading ??= () async {
    try {
      final dynamic decoded = jsonDecode(await getPref('follows') ?? '[]');
      if (decoded is List) {
        follows.value = [for (final e in decoded) if (e is String) e];
      }
    } catch (_) {}
  }();
}

Future<void> _toggle(String slug) async {
  await loadFollows();
  final next = [...follows.value];
  if (!next.remove(slug)) next.add(slug);
  follows.value = next;
  await setPref('follows', jsonEncode(next));
}

/// 18+ gate shared by Gaming Arena, JAVair and mature Kick streams.
/// PIN-aware (AdultGate.open): the old pref-only read let a mature
/// stream play while a set PIN was still locked.
Future<bool> adult18() async => AdultGate.open;

String kickCount(num n) {
  if (n >= 1000000) return '${(n / 1000000).toStringAsFixed(1)}M';
  if (n >= 1000) return '${(n / 1000).toStringAsFixed(1)}K';
  return '${n.toInt()}';
}

String _s(dynamic v) => v == null ? '' : '$v';
// Truthy mature flag: "true"/1 from a shape variant must gate too.
bool _truthy(dynamic v) =>
    v == true || v == 1 || (v is String && v.toLowerCase() == 'true');
bool _rawMature(Map v) => _truthy(v['is_mature']) || _truthy(v['mature']);
int _n(dynamic v) => v is num ? v.toInt() : int.tryParse(_s(v)) ?? 0;

/// Kick's public web API (same calls the old app made). No key needed;
/// the official-API Worker is the fallback for channel info.
Future<dynamic> kickJson(String url, {Map? post}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final req = await (post == null
            ? client.getUrl(Uri.parse(url))
            : client.postUrl(Uri.parse(url)))
        .timeout(const Duration(seconds: 10));
    req.headers.set('accept', 'application/json');
    req.headers.set('user-agent',
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36');
    req.headers.set('referer', 'https://kick.com/');
    if (post != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(post));
    }
    final res = await req.close().timeout(const Duration(seconds: 15));
    final bytes = <int>[];
    await for (final chunk in res.timeout(const Duration(seconds: 15))) {
      bytes.addAll(chunk);
      if (bytes.length > 4 * 1024 * 1024) break;
    }
    if (res.statusCode != 200) throw HttpException('${res.statusCode}');
    return jsonDecode(utf8.decode(bytes, allowMalformed: true));
  } finally {
    client.close(force: true);
  }
}

/// Normalised channel: direct Kick API first (it carries the HLS
/// `playback_url` + chatroom id), Worker channel as fallback (no HLS).
Future<Map> loadKickChannel(
    String slug, Future<Map> Function(String path) fetch) async {
  try {
    final j = await kickJson(
        'https://kick.com/api/v2/channels/${Uri.encodeComponent(slug)}');
    if (j is Map) {
      final user = j['user'] is Map ? j['user'] as Map : const {};
      final live = j['livestream'] is Map ? j['livestream'] as Map : null;
      final cats = live?['categories'];
      final cat = cats is List && cats.isNotEmpty && cats.first is Map
          ? cats.first as Map
          : const {};
      final thumb = live?['thumbnail'];
      return {
        'slug': _s(j['slug']).isEmpty ? slug : _s(j['slug']),
        'id': _n(j['id']),
        'name': _s(user['username']).isEmpty ? slug : _s(user['username']),
        'avatar': _s(user['profile_pic']),
        'banner': _img(j['banner_image']),
        'description': _s(user['bio']),
        'followers': _n(j['followers_count']),
        'verified': j['verified'] == true,
        'is_live': live != null && live['is_live'] == true,
        'title': _s(live?['session_title']),
        'viewers': _n(live?['viewer_count']),
        'mature': _truthy(live?['is_mature']),
        'thumb': thumb is Map ? _s(thumb['url']) : _s(thumb),
        'category': _s(cat['name']),
        'hls': _s(j['playback_url']),
        'chatroom': j['chatroom'] is Map ? _n(j['chatroom']['id']) : 0,
        'started_at': _s(live?['created_at']),
      };
    }
  } catch (_) {}
  final fetched =
      await fetch('/channel?slug=${Uri.encodeQueryComponent(slug)}');
  final w = fetched['channel'] is Map
      ? fetched['channel'] as Map
      : const <String, dynamic>{};
  return {
    'slug': slug,
    'id': 0,
    'name': _s(w['name']).isEmpty ? slug : _s(w['name']),
    'avatar': _s(w['avatar']),
    'banner': _s(w['banner']),
    'description': _s(w['description']),
    'followers': 0,
    'verified': false,
    'is_live': w['is_live'] == true,
    'title': _s(w['title']),
    'viewers': _n(w['viewers']),
    'mature': _truthy(w['mature']) || _truthy(w['is_mature']),
    'thumb': _s(w['thumb']),
    'category':
        w['category'] is Map ? _s((w['category'] as Map)['name']) : '',
    'hls': '',
    'chatroom': 0,
    'started_at': _s(w['started_at']),
  };
}

String _img(dynamic v) {
  if (v is Map) return _s(v['url']);
  return _s(v);
}

class ChannelPage extends StatefulWidget {
  const ChannelPage({super.key, required this.slug, required this.fetch});
  final String slug;
  final Future<Map> Function(String path) fetch;
  @override
  State<ChannelPage> createState() => _ChannelState();
}

class _ChannelState extends State<ChannelPage> {
  Map? channel;
  bool loading = true, failed = false, gate = false, resolving = false, ok18 = false;
  String tab = 'Chat'; // Chat | Videos | Clips | About
  List<Map> messages = [], videos = [], clips = [];
  bool chatFailed = false, listsLoaded = false;
  Timer? _poll, _viewers;

  @override
  void initState() {
    super.initState();
    AdultGate.enabled.addListener(_gateChanged);
    AdultGate.unlockTick.addListener(_gateChanged);
    _load();
  }

  void _gateChanged() {
    if (!mounted) return;
    ok18 = AdultGate.open;
    final c = channel;
    if (c != null && c['mature'] == true && !ok18 && !gate) {
      // Gate closed under an open mature channel: re-gate now, not
      // at the next 30s viewers poll.
      setState(() => gate = true);
      _poll?.cancel();
      _viewers?.cancel();
    } else if (gate && ok18) {
      _load();
    } else {
      setState(() {});
    }
  }

  @override
  void dispose() {
    AdultGate.enabled.removeListener(_gateChanged);
    AdultGate.unlockTick.removeListener(_gateChanged);
    _poll?.cancel();
    _viewers?.cancel();
    super.dispose();
  }

  bool _loadingChannel = false;
  bool _viewersBusy = false;

  Future<void> _load() async {
    if (_loadingChannel) return;
    _loadingChannel = true;
    try {
      await _loadInner();
    } finally {
      _loadingChannel = false;
    }
  }

  Future<void> _loadInner() async {
    setState(() {
      loading = true;
      failed = false;
    });
    try {
      final c = await loadKickChannel(widget.slug, widget.fetch);
      ok18 = await adult18();
      if (!mounted) return;
      setState(() {
        channel = c;
        gate = c['mature'] == true && !ok18;
        loading = false;
      });
      if (gate) {
        _poll?.cancel();
        _viewers?.cancel();
      }
      if (!gate) {
        _loadChat();
        _poll?.cancel();
        _poll = Timer.periodic(
            const Duration(seconds: 8), (_) => _loadChat(quiet: true));
        _viewers?.cancel();
        _viewers = Timer.periodic(const Duration(seconds: 30), (_) async {
          // A fetch slower than the period must not stack polls that
          // then land out of order (stale viewers/gate overwriting).
          if (_viewersBusy) return;
          _viewersBusy = true;
          try {
            final fresh = await loadKickChannel(widget.slug, widget.fetch);
            if (!mounted) return;
            ok18 = AdultGate.open; // 18+ switched OFF mid-stream re-gates
            // A stream can go live mature after opening: re-gate, or
            // the 18+ check from first load is bypassed.
            setState(() {
              channel = fresh;
              gate = fresh['mature'] == true && !ok18;
            });
            if (gate) {
              _poll?.cancel();
              _viewers?.cancel();
            }
          } catch (_) {
          } finally {
            _viewersBusy = false;
          }
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          loading = false;
          failed = true;
        });
      }
    }
  }

  bool _chatBusy = false;

  Future<void> _loadChat({bool quiet = false}) async {
    if (_chatBusy) return; // polls must not overwrite each other out of order
    _chatBusy = true;
    try {
      await _loadChatInner(quiet: quiet);
    } finally {
      _chatBusy = false;
    }
  }

  Future<void> _loadChatInner({bool quiet = false}) async {
    final room = _n(channel?['chatroom']);
    if (room <= 0) {
      if (!quiet && mounted) setState(() => chatFailed = true);
      return;
    }
    try {
      final j = await kickJson('https://kick.com/api/v2/channels/$room/messages');
      final data = j is Map ? j['data'] : null;
      final list = data is Map ? data['messages'] : null;
      if (list is List && mounted) {
        setState(() {
          // API gives newest first; keep chronological for display.
          messages = [for (final m in list.reversed) if (m is Map) m];
          chatFailed = false;
        });
      }
    } catch (_) {
      if (!quiet && mounted) setState(() => chatFailed = true);
    }
  }

  bool _videosLoaded = false, _clipsLoaded = false;

  Future<void> _loadLists() async {
    if (listsLoaded) return;
    final slug = Uri.encodeComponent(widget.slug);
    try {
      if (!_videosLoaded) {
      final j = await kickJson(
          'https://kick.com/api/v2/channels/$slug/videos?cursor=0&sort=date');
      final list = j is List ? j : (j is Map ? j['data'] : null);
      if (list is List) {
        _videosLoaded = true;
        if (mounted) {
          setState(() => videos = [for (final v in list) if (v is Map) v]);
        }
      }
      }
    } catch (_) {}
    try {
      if (!_clipsLoaded) {
      final j = await kickJson(
          'https://kick.com/api/v2/channels/$slug/clips?cursor=0&sort=view');
      final list = j is Map ? (j['clips'] ?? j['data']) : j;
      if (list is List) {
        _clipsLoaded = true;
        if (mounted) {
          setState(() => clips = [for (final v in list) if (v is Map) v]);
        }
      }
      }
    } catch (_) {}
    // Latch only when BOTH halves landed: one success used to stop
    // the failed half retrying forever.
    listsLoaded = _videosLoaded && _clipsLoaded;
  }

  /// Native player, never the web player, when the HLS url is known.
  Future<void> _playLive() async {
    var c = channel!;
    var hls = _s(c['hls']);
    if (!hls.startsWith('http')) {
      setState(() => resolving = true);
      try {
        final fresh = await loadKickChannel(widget.slug, widget.fetch);
        hls = _s(fresh['hls']);
        c = fresh;
        if (mounted) setState(() => channel = fresh);
      } catch (_) {}
      if (mounted) setState(() => resolving = false);
    }
    if (!mounted) return;
    if (c['mature'] == true && !AdultGate.open) {
      setState(() => gate = true);
      return;
    }
    if (hls.startsWith('http')) {
      await play([hls], [_s(c['title']).isEmpty ? widget.slug : _s(c['title'])], 0);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Live stream link পাওয়া গেল না')));
    }
  }

  Future<void> _playVod(Map v) async {
    if (resolving) return;
    if (_rawMature(v) && !AdultGate.open) {
      return;
    }
    setState(() => resolving = true);
    var url = _s(v['recording_url']);
    final id = _s(v['id']);
    if (!url.startsWith('http') && id.isNotEmpty) {
      try {
        final j = await kickJson(
          'https://web.kick.com/api/v1/stream/${Uri.encodeComponent(id)}/playback',
          post: {
            'video_player': {'player': {}},
            'video_session': {},
            'user_session': {'non_personalised_ads': true},
          },
        );
        final p = j is Map ? j['playback_url'] : null;
        if (p is Map) url = _s(p['vod']);
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() => resolving = false);
    // Gate closed while the playback URL was resolving: the
    // pre-fetch mature check no longer protects this play.
    if (_rawMature(v) && !AdultGate.open) return;
    if (url.startsWith('http')) {
      await play([url], [_s(v['session_title'])], 0);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Video link পাওয়া গেল না')));
    }
  }

  Future<void> _playClip(Map v) async {
    if (_rawMature(v) && !AdultGate.open) {
      return;
    }
    final url = _s(v['clip_url']).isNotEmpty
        ? _s(v['clip_url'])
        : _s(v['video_url']);
    if (url.startsWith('http')) {
      await play([url], [_s(v['title'])], 0);
    } else {
      await browse(
          'https://kick.com/${Uri.encodeComponent(widget.slug)}/clips/${Uri.encodeComponent(_s(v['id']))}');
    }
  }

  Widget _image(String url, {double? height, int cacheWidth = 720}) =>
      url.startsWith('http')
          ? Image.network(url,
              height: height,
              width: double.infinity,
              fit: BoxFit.cover,
              cacheWidth: cacheWidth,
              errorBuilder: (_, __, ___) => const SizedBox())
          : const SizedBox();

  Widget _chatList() {
    if (chatFailed && messages.isEmpty) {
      return Center(
        child: TextButton(
            onPressed: () => _loadChat(),
            child: const Text('Chat আনা গেল না। আবার চেষ্টা করুন')),
      );
    }
    if (messages.isEmpty) {
      return const Center(child: Text('Chat লোড হচ্ছে…'));
    }
    return ListView.builder(
      reverse: true,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      itemCount: messages.length,
      itemBuilder: (_, i) {
        final m = messages[messages.length - 1 - i];
        final sender = m['sender'] is Map ? m['sender'] as Map : const {};
        final name = _s(sender['username']).isEmpty
            ? _s(m['username'])
            : _s(sender['username']);
        return Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: RichText(
            text: TextSpan(
                style: DefaultTextStyle.of(context).style,
                children: [
              TextSpan(
                  text: '$name: ',
                  style: const TextStyle(fontWeight: FontWeight.w800)),
              TextSpan(text: _s(m['content'])),
            ]),
          ),
        );
      },
    );
  }

  Widget _vodList(List<Map> list, bool isClip) {
    if (list.isEmpty) {
      return const Center(child: Text('কিছু পাওয়া যায়নি'));
    }
    return ListView.builder(
      padding: const EdgeInsets.all(14),
      itemCount: list.length,
      itemBuilder: (_, i) {
        final v = list[i];
        if (_rawMature(v) && !AdultGate.open) {
          return const SizedBox();
        }
        final thumb = _img(v['thumbnail'] ?? v['thumbnail_url']);
        return Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Glass(
            radius: 18,
            padding: const EdgeInsets.all(10),
            onTap: () => isClip ? _playClip(v) : _playVod(v),
            child: Row(children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: SizedBox(
                  width: 128,
                  height: 72,
                  child: thumb.startsWith('http')
                      ? Image.network(thumb,
                          fit: BoxFit.cover,
                          cacheWidth: 360,
                          errorBuilder: (_, __, ___) =>
                              const Icon(Icons.play_arrow))
                      : const Icon(Icons.play_arrow),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                          _s(v['session_title']).isEmpty
                              ? _s(v['title'])
                              : _s(v['session_title']),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w700)),
                      Text(
                          '${kickCount(_n(v['views'] ?? v['view_count']))} views',
                          style: const TextStyle(fontSize: 12)),
                    ]),
              ),
            ]),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: Text(widget.slug),
          actions: [
            IconButton(
              tooltip: 'Open on Kick',
              icon: const Icon(Icons.open_in_browser),
              onPressed: () {
                // Gated mature channel must not open on the website.
                if (gate) return;
                browse(
                    'https://kick.com/${Uri.encodeComponent(widget.slug)}');
              },
            ),
          ],
        ),
        body: loading
            ? const Center(child: CircularProgressIndicator())
            : failed || channel == null
                ? Center(
                    child: TextButton(
                        onPressed: _load,
                        child: const Text(
                            'Channel পাওয়া গেল না। আবার চেষ্টা করুন')))
                : gate
                    ? const Center(
                        child: Text(
                            '18+ channel — Settings-এ "I am above 18" ON করুন'))
                    : _page(channel!),
      );

  Widget _page(Map c) {
    final live = c['is_live'] == true;
    return Column(children: [
      Expanded(
        child: ListView(padding: const EdgeInsets.all(14), children: [
          if (_s(c['banner']).startsWith('http')) ...[
            ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: _image(_s(c['banner']), height: 120)),
            const SizedBox(height: 10),
          ],
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: CircleAvatar(
                radius: 28,
                backgroundImage: _s(c['avatar']).startsWith('http')
                    ? ResizeImage(NetworkImage(_s(c['avatar'])), width: 112)
                    : null,
                onBackgroundImageError:
                    _s(c['avatar']).startsWith('http') ? (_, __) {} : null,
                child: _s(c['avatar']).startsWith('http')
                    ? null
                    : const Icon(Icons.person)),
            title: Text(
                '${_s(c['name'])}${c['verified'] == true ? ' ✓' : ''}',
                style: const TextStyle(fontWeight: FontWeight.w800)),
            subtitle: Text(live
                ? '🔴 LIVE · ${kickCount(_n(c['viewers']))} watching'
                    '${_s(c['category']).isEmpty ? '' : ' · ${_s(c['category'])}'}'
                : 'Offline · ${kickCount(_n(c['followers']))} followers'),
            trailing: ValueListenableBuilder<List<String>>(
              valueListenable: follows,
              builder: (_, f, __) => FilledButton(
                  onPressed: () => _toggle(widget.slug),
                  child:
                      Text(f.contains(widget.slug) ? 'Following' : 'Follow')),
            ),
          ),
          if (live) ...[
            GestureDetector(
              onTap: resolving ? null : _playLive,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: AspectRatio(
                  aspectRatio: 16 / 9,
                  child: Stack(fit: StackFit.expand, children: [
                    _image(_s(c['thumb'])),
                    Center(
                      child: resolving
                          ? const CircularProgressIndicator()
                          : const Icon(Icons.play_circle_fill,
                              size: 64, color: Colors.white),
                    ),
                    Positioned(
                      left: 10,
                      bottom: 10,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                            color: Colors.red,
                            borderRadius: BorderRadius.circular(6)),
                        child: Text(
                            'LIVE · ${kickCount(_n(c['viewers']))}',
                            style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w800,
                                fontSize: 12)),
                      ),
                    ),
                  ]),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(_s(c['title']),
                style:
                    const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            FilledButton.icon(
              onPressed: resolving ? null : _playLive,
              icon: const Icon(Icons.play_arrow),
              label: const Text('Watch Live'),
            ),
          ],
          const SizedBox(height: 10),
          Wrap(spacing: 8, children: [
            for (final t in const ['Chat', 'Videos', 'Clips', 'About'])
              ChoiceChip(
                label: Text(t),
                selected: tab == t,
                onSelected: (_) {
                  setState(() => tab = t);
                  if (t == 'Videos' || t == 'Clips') _loadLists();
                },
              ),
          ]),
          if (tab == 'About') ...[
            const SizedBox(height: 10),
            Text(_s(c['description']).isEmpty
                ? 'কোনো বিবরণ নেই'
                : _s(c['description'])),
            const SizedBox(height: 8),
            Text('${kickCount(_n(c['followers']))} followers'),
            Wrap(spacing: 8, children: [
              OutlinedButton(
                  onPressed: () => browse(
                      'https://kick.com/${Uri.encodeComponent(widget.slug)}/videos'),
                  child: const Text('Videos on Kick')),
              OutlinedButton(
                  onPressed: () => browse(
                      'https://kick.com/${Uri.encodeComponent(widget.slug)}/about'),
                  child: const Text('Schedule')),
            ]),
          ],
        ]),
      ),
      if (tab == 'Chat')
        SizedBox(height: 320, child: _chatList())
      else if (tab == 'Videos')
        SizedBox(height: 320, child: _vodList(videos, false))
      else if (tab == 'Clips')
        SizedBox(height: 320, child: _vodList(clips, true)),
    ]);
  }
}
