import 'dart:async';
import 'net_image.dart';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'adult.dart' show AdultGate;
import 'bridge.dart';
import 'theme.dart';
import 'i18n.dart' show tr;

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

Future<void> toggleFollow(String slug) async {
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
      // Socials/schedule shapes vary; take whatever the API really
      // sends, never invent links.
      final socials = <String, String>{};
      for (final src in [j['socials'], user['socials'], j, user]) {
        if (src is Map) {
          for (final k in ['instagram','twitter','x','youtube','tiktok','discord','facebook']) {
            final v = _s(src[k]);
            if (v.isNotEmpty) socials.putIfAbsent(k, () => v);
          }
        }
      }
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
        'socials': socials,
        'schedule': j['schedule'] ?? j['next_stream'] ?? j['upcoming'],
        'subs_on': _truthy(j['subscription_enabled']) ||
            _truthy(j['subscriptions_enabled']),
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
    'socials': const <String, String>{},
    'schedule': null,
    'subs_on': false,
  };
}

String _img(dynamic v) {
  if (v is Map) return _s(v['url']);
  return _s(v);
}


/// Honest channel count: always the actual list length handed in.
/// Never hardcode an old total (old 16,653 vs current list) and
/// never invent OnairTV/JAVair counts — callers pass list.length.
String channelCountLabel(int count, [String noun = 'channels']) =>
    '$count $noun';

/// Initials for a logo placeholder: first letters of the first two
/// real words, skipping bracket/quality noise like "[HD]".
String channelInitials(String name) {
  final words = name
      .replaceAll(RegExp(r'[\[\](){}|]'), ' ')
      .split(RegExp(r'\s+'))
      .where((w) => w.isNotEmpty && RegExp(r'[A-Za-z0-9]').hasMatch(w))
      .toList();
  if (words.isEmpty) return '?';
  return words
      .take(2)
      .map((w) => String.fromCharCode(w.runes.first))
      .join()
      .toUpperCase();
}

/// Shared channel logo: cached network image over a deterministic
/// purple-blue initials placeholder. Missing/broken logo, or
/// [dataSaver] on (Settings "no logos"), shows the initials tile —
/// never a blank box, never an invented logo URL. Home/Live should
/// pass dataSaver.value here so every surface behaves the same.
class ChannelLogo extends StatelessWidget {
  const ChannelLogo({
    super.key,
    required this.name,
    required this.logo,
    this.size = 46,
    this.dataSaver = false,
    this.radius = 14,
  });
  final String name, logo;
  final double size, radius;
  final bool dataSaver;

  @override
  Widget build(BuildContext context) {
    // Stable hue per channel from its name (same tile every visit).
    var hash = 0;
    for (final r in name.runes) {
      hash = (hash * 31 + r) & 0x7fffffff;
    }
    final hues = <(Color, Color)>[
      (OnairGlass.violet, OnairGlass.blue),
      (OnairGlass.indigo, OnairGlass.violet),
      (const Color(0xFF6C3FD8), OnairGlass.indigo),
      (OnairGlass.blue, OnairGlass.indigo),
    ];
    final (a, b) = hues[hash % hues.length];
    final dark = Theme.of(context).brightness == Brightness.dark;
    final placeholder = Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            a.withValues(alpha: dark ? .75 : .5),
            b.withValues(alpha: dark ? .5 : .32),
          ],
        ),
        border: OnairGlass.border(context),
        borderRadius: BorderRadius.circular(radius),
      ),
      child: Text(channelInitials(name),
          style: TextStyle(
              fontSize: size * .4,
              fontWeight: FontWeight.w800,
              color: dark ? Colors.white : const Color(0xFF241B4D))),
    );
    final url = logo.trim();
    if (dataSaver || !url.startsWith('http')) return placeholder;
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: SizedBox(
        width: size,
        height: size,
        child: CachedImage(
          url,
          fit: BoxFit.contain,
          // Decode near display size: full-size logos in a long
          // list were memory + scroll cost for no visual gain.
          cacheWidth: (size * 3).round(),
          gaplessPlayback: true,
          // Initials only while loading; a loaded logo sits on a plain
          // tile so no letters show through transparent parts.
          // No padding: the logo fills the tile edge-to-edge (the
          // 8% inset + contain left it floating small inside the
          // letter tile's box). Fade in over the placeholder so a
          // late logo does not hard-pop.
          frameBuilder: (_, child, frame, sync) => !sync && frame == null
              ? placeholder
              : Container(
                  decoration: placeholder.decoration,
                  child: sync
                      ? child
                      : TweenAnimationBuilder<double>(
                          tween: Tween(begin: 0, end: 1),
                          duration: const Duration(milliseconds: 180),
                          builder: (_, t, c) =>
                              Opacity(opacity: t, child: c),
                          child: child)),
          errorBuilder: (_, __, ___) => placeholder,
        ),
      ),
    );
  }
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
  String tab = 'Home'; // Home | About | Videos | Clips | Chat | Schedule
  String videoSort = 'new'; // new|old|view
  String clipTime = 'all'; // all|today|week|month
  List<Map> similar = [], panels = [];
  bool _similarStarted = false, _panelsStarted = false;
  List<Map> messages = [], videos = [], clips = [];
  bool chatFailed = false, listsLoaded = false, saver = false;
  Timer? _poll, _viewers;

  @override
  void initState() {
    super.initState();
    getPref('dataSaver').then((v) {
      if (mounted && v == '1') setState(() => saver = true);
    }).catchError((Object _) => null);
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
        _loadLists();
        _loadSimilar();
        _loadPanels();
        _poll?.cancel();
        _poll = Timer.periodic(const Duration(seconds: 8), (_) {
          if (ModalRoute.of(context)?.isCurrent != true) return;
          _loadChat(quiet: true);
        });
        _viewers?.cancel();
        _viewers = Timer.periodic(const Duration(seconds: 30), (_) async {
          // A fetch slower than the period must not stack polls that
          // then land out of order (stale viewers/gate overwriting).
          if (_viewersBusy) return;
          if (ModalRoute.of(context)?.isCurrent != true) return;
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
  // Infinite scroll (2026-12-31): cursor per list. Clips carry
  // nextCursor (same contract as category clips); videos answer
  // a root array, so the next cursor is the loaded count (offset)
  // unless the reply carries its own cursor — if the API ignores
  // it, dedupe finds nothing new and the list honestly ends.
  String _videosCursor = '0', _clipsCursor = '0';
  bool _videosBusy = false, _clipsBusy = false;
  bool _videosEnd = false, _clipsEnd = false;

  static String _cursorOf(dynamic j) => j is Map
      ? _s(j['nextCursor'] ?? j['next_cursor'] ?? j['cursor'])
      : '';

  Future<void> _loadLists() async {
    if (listsLoaded) return;
    if (!_videosLoaded) await _loadMoreVideos();
    if (!_clipsLoaded) await _loadMoreClips();
    // Latch only when BOTH halves landed: one success used to stop
    // the failed half retrying forever.
    listsLoaded = _videosLoaded && _clipsLoaded;
  }

  Future<void> _loadMoreVideos() async {
    if (_videosBusy || _videosEnd) return;
    _videosBusy = true;
    try {
      final slug = Uri.encodeComponent(widget.slug);
      final j = await kickJson('https://kick.com/api/v2/channels/$slug'
          '/videos?cursor=${Uri.encodeQueryComponent(_videosCursor)}'
          '&sort=date');
      final list = j is List ? j : (j is Map ? j['data'] : null);
      if (list is! List) return;
      _videosLoaded = true;
      if (!mounted) return;
      setState(() {
        final seen = {for (final v in videos) '${v['id']}'};
        final fresh = [
          for (final v in list)
            if (v is Map && seen.add('${v['id']}')) v
        ];
        videos = [...videos, ...fresh];
        final cur = _cursorOf(j);
        _videosCursor = cur.isNotEmpty ? cur : '${videos.length}';
        if (list.isEmpty || fresh.isEmpty) _videosEnd = true;
      });
    } catch (_) {
      // First page failed: _videosLoaded stays false so the tab
      // tap / bottom scroll retries; a later page failing ends
      // paging instead of hammering on every scroll tick.
      if (_videosLoaded) _videosEnd = true;
    } finally {
      _videosBusy = false;
    }
  }

  Future<void> _loadMoreClips() async {
    if (_clipsBusy || _clipsEnd) return;
    _clipsBusy = true;
    try {
      final slug = Uri.encodeComponent(widget.slug);
      final j = await kickJson('https://kick.com/api/v2/channels/$slug'
          '/clips?cursor=${Uri.encodeQueryComponent(_clipsCursor)}'
          '&sort=view');
      final list = j is Map ? (j['clips'] ?? j['data']) : j;
      if (list is! List) return;
      _clipsLoaded = true;
      if (!mounted) return;
      setState(() {
        final seen = {for (final v in clips) '${v['id']}'};
        final fresh = [
          for (final v in list)
            if (v is Map && seen.add('${v['id']}')) v
        ];
        clips = [...clips, ...fresh];
        _clipsCursor = _cursorOf(j);
        // No cursor / empty page = truly ended. A duplicate-only
        // page still advances through its new cursor.
        if (list.isEmpty || _clipsCursor.isEmpty) _clipsEnd = true;
      });
    } catch (_) {
      if (_clipsLoaded) _clipsEnd = true;
    } finally {
      _clipsBusy = false;
    }
  }

  Future<void> _loadSimilar() async {
    if (_similarStarted) return;
    _similarStarted = true;
    try {
      final j = await widget.fetch('/live?limit=50&sort=viewers');
      final list = j['streams'];
      if (list is! List || !mounted) return;
      final myCat = _s(channel?['category']).toLowerCase();
      final all = [for (final e in list) if (e is Map) e];
      bool vis(Map e) =>
          _s(e['slug']) != widget.slug &&
          (AdultGate.open || !_rawMature(e));
      final same = [
        for (final e in all)
          if (vis(e) &&
              myCat.isNotEmpty &&
              _s(e['category'] is Map ? (e['category'] as Map)['name'] : '')
                      .toLowerCase() ==
                  myCat)
            e
      ];
      setState(() => similar =
          (same.isNotEmpty ? same : [for (final e in all) if (vis(e)) e])
              .take(10)
              .toList());
    } catch (_) {}
  }

  Future<void> _loadPanels() async {
    if (_panelsStarted) return;
    _panelsStarted = true;
    try {
      final j = await kickJson(
          'https://kick.com/api/v2/channels/${Uri.encodeComponent(widget.slug)}/panels');
      final list = j is List ? j : (j is Map ? j['data'] : null);
      if (list is List && mounted) {
        setState(() => panels = [for (final e in list) if (e is Map) e]);
      }
    } catch (_) {
      // No panels endpoint/data: About simply shows none.
    }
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
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(tr('Live stream link not found'))));
    }
  }

  Future<void> _playVod(Map v) async {
    if (resolving) return;
    if (_rawMature(v) && !AdultGate.open) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text(
              'This video is 18+. Turn on the 18+ option in Settings.')));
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
          SnackBar(content: Text(tr('Video link not found'))));
    }
  }

  Future<void> _playClip(Map v) async {
    if (_rawMature(v) && !AdultGate.open) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text(
              'This clip is 18+. Turn on the 18+ option in Settings.')));
      return;
    }
    final url = _s(v['clip_url']).isNotEmpty
        ? _s(v['clip_url'])
        : _s(v['video_url']);
    if (url.startsWith('http')) {
      await play([url], [_s(v['title'])], 0);
    } else if (mounted) {
      // No direct clip URL: stay native, browser only on explicit tap.
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(tr('Direct clip link not found')),
        action: SnackBarAction(
          label: tr('Open in Kick'),
          onPressed: () => browse(
              'https://kick.com/${Uri.encodeComponent(widget.slug)}/clips/${Uri.encodeComponent(_s(v['id']))}'),
        ),
      ));
    }
  }

  Widget _image(String url, {double? height, int cacheWidth = 720}) =>
      url.startsWith('http')
          ? CachedImage(url,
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
            child: Text(tr('Could not load chat. Try again'))),
      );
    }
    if (messages.isEmpty) {
      return const Center(child: Text('No chat messages yet.'));
    }
    return ListView.builder(
      addAutomaticKeepAlives: false,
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

  List<Map> _shownVideos() {
    final list = [
      for (final v in videos)
        if (AdultGate.open || !_rawMature(v)) v
    ];
    list.sort((a, b) => switch (videoSort) {
          'old' => _s(a['created_at']).compareTo(_s(b['created_at'])),
          'view' => _n(b['views'] ?? b['view_count'])
              .compareTo(_n(a['views'] ?? a['view_count'])),
          _ => _s(b['created_at']).compareTo(_s(a['created_at'])),
        });
    return list;
  }

  List<Map> _shownClips() {
    final span = switch (clipTime) {
      'today' => const Duration(days: 1),
      'week' => const Duration(days: 7),
      'month' => const Duration(days: 30),
      _ => null,
    };
    final now = DateTime.now();
    return [
      for (final v in clips)
        if ((AdultGate.open || !_rawMature(v)) &&
            (span == null ||
                (DateTime.tryParse(_s(v['created_at'])) != null &&
                    now.difference(DateTime.parse(_s(v['created_at']))) <=
                        span)))
          v
    ];
  }

  Widget _vodTile(Map v, bool isClip) {
    final thumb = _img(v['thumbnail'] ?? v['thumbnail_url']);
    final title =
        _s(v['session_title']).isEmpty ? _s(v['title']) : _s(v['session_title']);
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
              child: !saver && thumb.startsWith('http')
                  ? CachedImage(thumb,
                      fit: BoxFit.cover,
                      cacheWidth: 360,
                      gaplessPlayback: true,
                      errorBuilder: (_, __, ___) => ChannelLogo(
                          name: title, logo: '', size: 72, radius: 10))
                  : ChannelLogo(name: title, logo: '', size: 72, radius: 10),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w700)),
              Text(
                  '${kickCount(_n(v['views'] ?? v['view_count']))} views'
                  '${_rawMature(v) ? ' · 18+' : ''}',
                  style: const TextStyle(fontSize: 12)),
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _vodList(List<Map> list, bool isClip) {
    if (list.isEmpty) {
      return Center(
          child: Text(isClip ? 'No clips yet.' : 'No videos yet.'));
    }
    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        if (n.metrics.axis == Axis.vertical &&
            n.metrics.pixels >= n.metrics.maxScrollExtent - 600) {
          if (isClip) {
            _loadMoreClips();
          } else {
            _loadMoreVideos();
          }
        }
        return false;
      },
      child: ListView.builder(
        addAutomaticKeepAlives: false,
        padding: const EdgeInsets.all(14),
        itemCount: list.length,
        itemBuilder: (_, i) => _vodTile(list[i], isClip),
      ),
    );
  }

  void _openKick([String suffix = '']) {
    if (gate) return;
    browse('https://kick.com/${Uri.encodeComponent(widget.slug)}$suffix');
  }

  Future<void> _share() async {
    await Clipboard.setData(ClipboardData(
        text: 'https://kick.com/${Uri.encodeComponent(widget.slug)}'));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Channel link copied'))));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: false,
          title: Text(widget.slug),
          actions: [
            IconButton(
              tooltip: 'Open on Kick',
              icon: const Icon(Icons.open_in_browser),
              onPressed: () => _openKick(),
            ),
          ],
        ),
        body: loading
            ? const Center(child: CircularProgressIndicator())
            : failed || channel == null
                ? Center(
                    child: TextButton(
                        onPressed: _load,
                        child: Text(
                            tr('Channel not found. Try again'))))
                : gate
                    ? Center(
                        child: Text(tr(
                            '18+ channel — turn ON "I am above 18" in Settings')))
                    : _page(channel!),
      );

  Widget _head(String text) => Padding(
        padding: const EdgeInsets.only(top: 16, bottom: 8),
        child: Text(text,
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
      );

  Widget _homeTab(Map c) {
    final vids = _shownVideos().take(5).toList();
    final cls = _shownClips().take(5).toList();
    final cats = <String>{
      if (_s(c['category']).isNotEmpty) _s(c['category']),
      for (final v in videos)
        if (v['categories'] is List)
          for (final e in v['categories'] as List)
            if (e is Map && _s(e['name']).isNotEmpty) _s(e['name']),
    };
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (similar.isNotEmpty) ...[
        _head('Similar channels'),
        SizedBox(
          height: 96,
          child: ListView.separated(
            addAutomaticKeepAlives: false,
            scrollDirection: Axis.horizontal,
            clipBehavior: Clip.none,
            itemCount: similar.length,
            separatorBuilder: (_, __) => const SizedBox(width: 12),
            itemBuilder: (_, i) {
              final s = similar[i];
              final slug = _s(s['slug']);
              return GestureDetector(
                onTap: () => pushOnce(
                    context,
                    opaqueRoute((_) =>
                            ChannelPage(slug: slug, fetch: widget.fetch))),
                child: SizedBox(
                  width: 76,
                  child: Column(children: [
                    ChannelLogo(
                        name: slug,
                        logo: _s(s['avatar']),
                        size: 52,
                        radius: 26,
                        dataSaver: saver),
                    const SizedBox(height: 4),
                    Text(slug,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12)),
                    Text('🔴 ${kickCount(_n(s['viewers']))}',
                        style: const TextStyle(fontSize: 11)),
                  ]),
                ),
              );
            },
          ),
        ),
      ],
      if (cats.isNotEmpty) ...[
        _head('Recently Streamed Categories'),
        Wrap(spacing: 8, children: [
          for (final name in cats.take(8))
            Chip(label: Text(name), visualDensity: VisualDensity.compact),
        ]),
      ],
      _head('Stream Videos'),
      if (vids.isEmpty)
        const Text('No videos yet.')
      else
        for (final v in vids) _vodTile(v, false),
      _head('Popular Clips'),
      if (cls.isEmpty)
        const Text('No clips yet.')
      else
        for (final v in cls) _vodTile(v, true),
    ]);
  }

  Widget _aboutTab(Map c) {
    final socials = c['socials'] is Map ? c['socials'] as Map : const {};
    String socialUrl(String k, String v) {
      if (v.startsWith('http')) return v;
      final handle = v.replaceFirst('@', '');
      return switch (k) {
        'instagram' => 'https://instagram.com/$handle',
        'twitter' || 'x' => 'https://x.com/$handle',
        'youtube' => 'https://youtube.com/@$handle',
        'tiktok' => 'https://tiktok.com/@$handle',
        'facebook' => 'https://facebook.com/$handle',
        _ => '',
      };
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const SizedBox(height: 10),
      Text(_s(c['description']).isEmpty
          ? tr('No description')
          : _s(c['description'])),
      const SizedBox(height: 8),
      Wrap(spacing: 8, runSpacing: 4, children: [
        Chip(
            label: Text('${kickCount(_n(c['followers']))} followers'),
            visualDensity: VisualDensity.compact),
        if (c['verified'] == true)
          const Chip(
              label: Text('Verified ✓'), visualDensity: VisualDensity.compact),
        if (c['subs_on'] == true)
          const Chip(
              label: Text('Subscriptions on'),
              visualDensity: VisualDensity.compact),
      ]),
      if (socials.isNotEmpty) ...[
        _head('Social links'),
        Wrap(spacing: 8, children: [
          for (final e in socials.entries)
            if (socialUrl('${e.key}', '${e.value}').isNotEmpty)
              OutlinedButton(
                onPressed: () =>
                    browse(socialUrl('${e.key}', '${e.value}')),
                child: Text('${e.key}' == 'x'
                    ? 'X / Twitter'
                    : '${e.key}'[0].toUpperCase() +
                        '${e.key}'.substring(1)),
              ),
        ]),
      ],
      if (panels.isNotEmpty) ...[
        _head('Panels'),
        for (final panel in panels) ...[
          if (_s(panel['title']).isNotEmpty)
            Text(_s(panel['title']),
                style: const TextStyle(fontWeight: FontWeight.w700)),
          if (_s(panel['description']).isNotEmpty)
            Text(_s(panel['description'])),
          if (_s(panel['link']).startsWith('http'))
            TextButton(
                onPressed: () => browse(_s(panel['link'])),
                child: const Text('Open link')),
          const SizedBox(height: 8),
        ],
      ],
      _head('Gift leaderboard'),
      Text(
          tr('The gift leaderboard cannot be loaded here without Kick login — see it on Kick.'),
          style: const TextStyle(fontSize: 12)),
      const SizedBox(height: 8),
      OutlinedButton(
          onPressed: () => _openKick('/about'),
          child: const Text('Open on Kick')),
    ]);
  }

  Widget _scheduleTab(Map c) {
    final sched = c['schedule'];
    final items = sched is List
        ? [for (final e in sched) if (e is Map) e]
        : sched is Map
            ? [sched]
            : const <Map>[];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _head('Schedule'),
      if (items.isEmpty) ...[
        const Text('No upcoming streams scheduled.'),
        const SizedBox(height: 8),
        OutlinedButton(
            onPressed: () => _openKick('/about'),
            child: const Text('Schedule on Kick')),
      ] else
        for (final e in items)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.schedule),
            title: Text(_s(e['title'] ?? e['session_title']).isEmpty
                ? widget.slug
                : _s(e['title'] ?? e['session_title'])),
            subtitle: Text(_s(e['start_time'] ?? e['starts_at'] ?? e['time'])),
          ),
    ]);
  }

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
            leading: ChannelLogo(
                name: _s(c['name']).isEmpty ? widget.slug : _s(c['name']),
                logo: _s(c['avatar']),
                size: 56,
                radius: 28,
                dataSaver: saver),
            title: Text(
                '${_s(c['name'])}${c['verified'] == true ? ' ✓' : ''}',
                style: const TextStyle(fontWeight: FontWeight.w800)),
            subtitle: Text(live
                ? '🔴 LIVE · ${kickCount(_n(c['viewers']))} watching'
                    '${_s(c['category']).isEmpty ? '' : ' · ${_s(c['category'])}'}'
                : 'Offline · ${kickCount(_n(c['followers']))} followers'),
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
                        child: Text('LIVE · ${kickCount(_n(c['viewers']))}',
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
          // Old action row: Follow · Gift · Subscribe · Share.
          // Gift/Subscribe need a Kick login, so they honestly open
          // the channel on Kick instead of pretending to work here.
          Wrap(spacing: 8, runSpacing: 8, children: [
            ValueListenableBuilder<List<String>>(
              valueListenable: follows,
              builder: (_, f, __) => FilledButton.icon(
                  onPressed: () => toggleFollow(widget.slug),
                  icon: Icon(f.contains(widget.slug)
                      ? Icons.favorite
                      : Icons.favorite_border),
                  label:
                      Text(f.contains(widget.slug) ? 'Following' : 'Follow')),
            ),
            OutlinedButton.icon(
              onPressed: () => _openKick(),
              icon: const Icon(Icons.card_giftcard),
              label: const Text('Gift'),
            ),
            OutlinedButton.icon(
              onPressed: () => _openKick(),
              icon: const Icon(Icons.star_outline),
              label: const Text('Subscribe'),
            ),
            OutlinedButton.icon(
              onPressed: _share,
              icon: const Icon(Icons.share),
              label: const Text('Share'),
            ),
          ]),
          const SizedBox(height: 6),
          Row(children: [
            Expanded(
              child: Text(
                  live
                      ? '• ${kickCount(_n(c['viewers']))} watching'
                      : '${kickCount(_n(c['followers']))} followers',
                  style: const TextStyle(fontSize: 12)),
            ),
            TextButton(
                onPressed: () => _openKick(),
                child: const Text('Open on Kick ›')),
          ]),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            clipBehavior: Clip.none,
            child: Row(children: [
              for (final t in const [
                'Home',
                'About',
                'Videos',
                'Clips',
                'Chat',
                'Schedule'
              ])
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(t),
                    selected: tab == t,
                    onSelected: (_) {
                      setState(() => tab = t);
                      if (t == 'Videos' || t == 'Clips' || t == 'Home') {
                        _loadLists();
                      }
                    },
                  ),
                ),
            ]),
          ),
          if (tab == 'Home') _homeTab(c),
          if (tab == 'About') _aboutTab(c),
          if (tab == 'Schedule') _scheduleTab(c),
          if (tab == 'Videos') ...[
            const SizedBox(height: 8),
            Wrap(spacing: 8, children: [
              for (final (v, label) in const [
                ('new', 'Newest'),
                ('old', 'Oldest'),
                ('view', 'Most viewed'),
              ])
                ChoiceChip(
                  label: Text(label),
                  selected: videoSort == v,
                  onSelected: (_) => setState(() => videoSort = v),
                ),
            ]),
          ],
          if (tab == 'Clips') ...[
            const SizedBox(height: 8),
            Wrap(spacing: 8, children: [
              for (final (v, label) in const [
                ('all', 'All time'),
                ('today', 'Today'),
                ('week', 'This week'),
                ('month', 'This month'),
              ])
                ChoiceChip(
                  label: Text(label),
                  selected: clipTime == v,
                  onSelected: (_) => setState(() => clipTime = v),
                ),
            ]),
          ],
        ]),
      ),
      if (tab == 'Chat') ...[
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 14, 0),
          child: Row(children: [
            const Expanded(
                child: Text('Chat',
                    style:
                        TextStyle(fontSize: 17, fontWeight: FontWeight.w800))),
            Text('${kickCount(_n(c['viewers']))} watching',
                style: const TextStyle(fontSize: 12)),
          ]),
        ),
        SizedBox(height: 300, child: _chatList()),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 4, 14, 12),
          child: OutlinedButton.icon(
            onPressed: () => _openKick(),
            icon: const Icon(Icons.login),
            label: const Text('Log in to Kick to send a message'),
          ),
        ),
      ] else if (tab == 'Videos')
        SizedBox(height: 320, child: _vodList(_shownVideos(), false))
      else if (tab == 'Clips')
        SizedBox(height: 320, child: _vodList(_shownClips(), true)),
    ]);
  }
}
