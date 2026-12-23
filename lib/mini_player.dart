import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'bridge.dart' show adminVerified, play;
import 'i18n.dart' show tr;
import 'show_fetch.dart' show DownloadEntry, addDownload;

/// One playable server on the mini-player / watch page. The detail
/// screens (Show, JAV/adult) resolve their catalogue sources into
/// these; the page itself never fetches a website and holds no key.
class MiniVariant {
  const MiniVariant({
    required this.url,
    required this.label,
    required this.siteName,
    this.audio = '',
    this.quality = 0,
    this.referer = '',
    this.status,
    this.uncensored = false,
    this.headers = const <String, String>{},
  });
  final String url;
  final String label;
  final String siteName;
  final String audio; // evidence-only language label, '' = unknown
  final int quality; // 1080/720/... 0 = unknown
  final String referer;
  // Adult server dot: -1 checking, 0 dead, 1 unverified, 2 proven.
  // Null (Show) = no dot claimed.
  final int? status;
  final bool uncensored;
  // Per-stream headers (UA/Cookie the resolver proved with);
  // native scopes credentials to the stream/referer hosts.
  final Map<String, String> headers;
}

/// Old watch page: small player on top, detail/about and the
/// Source / Audio / Quality / server switching below it. Play Now
/// opens this page immediately — [loadVariants] resolves in the
/// background and the player area shows the loading state, so a
/// slow website can never strand the detail button on "Finding…".
/// Fullscreen is the expand button only (native PlayerActivity,
/// same queue, position carried over).
class MiniWatchScreen extends StatefulWidget {
  const MiniWatchScreen({
    super.key,
    required this.title,
    this.poster = '',
    this.about = '',
    this.meta = '',
    this.initialVariants = const <MiniVariant>[],
    this.loadVariants,
    this.emptyNote = '',
    this.onRemoveAdmin,
  });
  final String title;
  final String poster;
  final String about;
  final String meta;
  final List<MiniVariant> initialVariants;

  /// Background resolve: returns the ready queue, best server
  /// first. Called once on open and again on Retry.
  final Future<List<MiniVariant>> Function()? loadVariants;
  final String emptyNote;

  /// Old watch page admin bar (hidPPBar): verified admins only,
  /// removes this video for everyone (Firestore hides). Null =
  /// no Remove row is ever built.
  final Future<bool> Function()? onRemoveAdmin;
  @override
  State<MiniWatchScreen> createState() => _MiniWatchState();
}

class _MiniWatchState extends State<MiniWatchScreen>
    with WidgetsBindingObserver {
  List<MiniVariant> _variants = const <MiniVariant>[];
  int _index = -1;
  bool _loading = false;
  bool _empty = false;
  String _error = '';
  MethodChannel? _viewCh;
  Timer? _poll;
  Timer? _hideTimer;
  bool _controls = true;
  bool _wantPlay = true;
  bool _playing = false;
  bool _buffering = true;
  bool _dragging = false;
  bool _covered = false; // fullscreen player / another route on top
  bool _lifecyclePaused = false;
  int _posMs = 0;
  int _durMs = 0;
  int _resumeMs = 0; // position restored after a server switch
  int _nonce = 0;
  int _errTicks = 0;
  final Set<String> _failed = <String>{};
  // Stall watchdog: a stream that buffers forever fires no
  // error, so auto-next never ran and Play Now spun forever.
  // No position progress while buffering+wantPlay for 15 s =
  // dead server, same auto-next as an error.
  int _stallTicks = 0;
  int _lastPosMs = -1;
  int _loadGen = 0; // stale loader completion must not clobber Retry
  bool _info = false; // old pp-info: storyline 3 lines -> full
  bool _removing = false;

  MiniVariant? get _current =>
      _index >= 0 && _index < _variants.length ? _variants[_index] : null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _variants = _dedupe(widget.initialVariants);
    if (_variants.isNotEmpty) _index = 0;
    _poll = Timer.periodic(const Duration(milliseconds: 400), (_) => _tick());
    if (widget.loadVariants != null) _load();
    _armHide();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    _hideTimer?.cancel();
    _viewCh = null; // native side releases in PlatformView.dispose()
    super.dispose();
  }

  // Landing/embed HTML must never reach ExoPlayer (parse error,
  // then every server "fails" in turn): adult embed-only rows and
  // unresolved Show embeds slipped in here while the fullscreen
  // bridge gate dropped them, so mini played nothing and expand
  // did nothing. Direct media (extension / googlevideo / FSL-CDN
  // shapes) always passes; known embed hosts and /e|embed|player|
  // watch/ pages drop, the next real server plays instead.
  static bool _isLanding(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.host.isEmpty) return true;
    final path = uri.path.toLowerCase();
    if (RegExp(r'\.(m3u8|mp4|mkv|webm|mpd|m4v|mov|ts)$').hasMatch(path) ||
        path.contains('/videoplayback') ||
        path.endsWith('/get_video') ||
        (uri.host.toLowerCase() == 'cdn.fnckcdn.com' &&
            path.startsWith('/d/')) ||
        path.startsWith('/api/file/')) {
      return false;
    }
    if (RegExp(
            r'(^|\.)(vidara\.|luluvid\.|lulustream\.|filemoon\.|morencius\.com|vidhide|streamwish\.|cloudwish\.|turbovidhls\.com|turbocloud\.|vidmoly\.|abyss\.|strmup\.cc|listeamed\.net|mixdrop\.|dood|myvidplay\.com|streamtape\.|voe\.|earnvid\.|surrit\.|fc2stream\.tv|javhdz\.today|supremejav\.com|evsishere\.xyz|playmogo\.com|ds2play\.|sexjavhd\.online|videplay\.us|javplayers\.com|dooplayer\.com|vsembed\.|findjav\.com|javside\.|emturbovid\.|emturbovip\.com|playmate\.to|mxdrop\.to|streamsb\.|sbplay\.|goload\.|fembed\.|streamlare\.com|upstream\.to|vidoza\.net|waaw\.to|megaplay\.buzz|rabbitstream\.net|dokicloud\.one|vidcloud\.|javclan\.com|javship\.tv)')
        .hasMatch(uri.host.toLowerCase())) {
      return true;
    }
    return RegExp(r'/(e|embed|player|watch)/[a-z0-9._~%/-]+$')
            .hasMatch(path) ||
        path.contains('/embed-') ||
        RegExp(r'\.(html?|php|aspx|jsp)$').hasMatch(path);
  }

  List<MiniVariant> _dedupe(List<MiniVariant> list) {
    // Duplicate/junk server rows: the same stream re-signed with a
    // fresh token query, or the same site+label+quality row handed
    // over twice, showed as repeated Source rows. Key on
    // host+path (query is signing/tracking noise) plus the row
    // identity, so a real quality/audio sibling on the same path
    // still survives. URL-shaped labels are junk, never shown.
    final seen = <String>{};
    final out = <MiniVariant>[];
    for (final v in list) {
      if (!v.url.startsWith('http') || _isLanding(v.url)) continue;
      final uri = Uri.tryParse(v.url);
      final hostPath = uri == null
          ? v.url
          : '${uri.host.toLowerCase()}${uri.path.toLowerCase()}';
      final key =
          '$hostPath|${v.siteName.toLowerCase()}|${v.label.trim().toLowerCase()}|${v.quality}|${v.audio.toLowerCase()}';
      if (!seen.add(key)) continue;
      out.add(v.label.trim().startsWith('http')
          ? MiniVariant(
              url: v.url,
              label: v.siteName,
              siteName: v.siteName,
              audio: v.audio,
              quality: v.quality,
              referer: v.referer,
              status: v.status,
              uncensored: v.uncensored,
              headers: v.headers,
            )
          : v);
    }
    return out;
  }

  Future<void> _load() async {
    final loader = widget.loadVariants;
    if (loader == null || _loading) return;
    final gen = ++_loadGen;
    setState(() {
      _loading = true;
      _empty = false;
      _error = '';
    });
    try {
      // Bounded: a hung website resolve must end in the honest
      // empty state with Retry, not Finding/Checking forever
      // (Bungaku Shoujo screenshot: 90s cap read as stuck).
      final list = _dedupe(await loader().timeout(const Duration(seconds: 50)));
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _loading = false;
        if (list.isNotEmpty) {
          final playingUrl = _current?.url;
          _variants = list;
          final keep = list.indexWhere((v) => v.url == playingUrl);
          if (keep >= 0) {
            _index = keep; // same stream keeps playing, no remount
          } else if (_index < 0 || playingUrl == null) {
            _index = 0;
            _nonce++;
            _buffering = true;
          } else {
            // Loader replaced the queue under a playing stream:
            // keep the position on the new best server.
            _index = 0;
            _resumeMs = _posMs;
            _nonce++;
            _buffering = true;
          }
        }
        _empty = _variants.isEmpty;
        _stallTicks = 0;
        _lastPosMs = -1;
      });
    } catch (e) {
      debugPrint('Mini watch load failed: $e');
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _loading = false;
        _empty = _variants.isEmpty;
        if (_empty) {
          _error = widget.emptyNote.isNotEmpty
              ? widget.emptyNote
              : tr(
                  'No direct stream found. Change the source, or open the website from Where to watch below.');
        }
      });
    }
  }

  void _switchTo(int i) {
    if (i < 0 || i >= _variants.length || i == _index) return;
    setState(() {
      _index = i;
      _resumeMs = _posMs; // position preserved across servers
      _nonce++;
      _buffering = true;
      _error = '';
      _errTicks = 0;
      _stallTicks = 0;
      _lastPosMs = -1;
      _wantPlay = true;
    });
    _showControls();
  }

  /// Chip switch (Source/Audio/Quality): first queue entry that
  /// matches — the queue is best-first, so that is the best server
  /// for the picked value. Already on a match = no restart.
  void _switchMatching(bool Function(MiniVariant) test) {
    final cur = _current;
    if (cur != null && test(cur)) return;
    var i = _variants.indexWhere((v) => test(v) && !_failed.contains(v.url));
    if (i < 0) i = _variants.indexWhere(test);
    if (i >= 0) _switchTo(i);
  }

  /// Old pp-rf: find the video again. With a loader the queue is
  /// re-resolved (failed marks cleared, position kept); without
  /// one the current stream simply remounts at the same spot.
  void _refresh() {
    _failed.clear();
    _error = '';
    _resumeMs = _posMs;
    if (widget.loadVariants != null) {
      _load();
    } else if (_current != null) {
      setState(() {
        _nonce++;
        _buffering = true;
        _wantPlay = true;
      });
    }
    _showControls();
  }

  /// Old pp-dl: enabled once playback has a real stream; queues
  /// the playing file in Downloads with its referer.
  Future<void> _download(MiniVariant cur) async {
    await addDownload(DownloadEntry(
      title: widget.title,
      label: cur.label,
      url: cur.url,
      site: cur.siteName,
      ref: cur.referer,
      added: DateTime.now().millisecondsSinceEpoch,
    ));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content:
            Text(tr('Saved to Downloads — start it from Downloads.')),
        behavior: SnackBarBehavior.floating,
      ));
  }

  Future<void> _removeAdmin() async {
    final remove = widget.onRemoveAdmin;
    if (remove == null || _removing || !adminVerified.value) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(tr('Remove this video for everyone?')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(tr('Cancel'))),
          FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(tr('Remove'))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _removing = true);
    final done = await remove();
    if (!mounted) return;
    setState(() => _removing = false);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(done
            ? tr('Removed for everyone')
            : tr('Could not save for everyone')),
        behavior: SnackBarBehavior.floating,
      ));
    if (done) Navigator.of(context).maybePop();
  }

  Future<void> _send(String method, [Map<String, dynamic>? args]) async {
    try {
      await _viewCh?.invokeMethod<void>(method, args);
    } catch (_) {
      // View disposed mid-call (switch / back): nothing to command.
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      final current = ModalRoute.of(context)?.isCurrent ?? true;
      if (_lifecyclePaused && current && _wantPlay) {
        _lifecyclePaused = false;
        _send('play');
      }
    } else if (!_lifecyclePaused) {
      _lifecyclePaused = true;
      _send('pause');
    }
  }

  bool _ticking = false;

  Future<void> _tick() async {
    if (_ticking || !mounted) return;
    _ticking = true;
    try {
      await _tickInner();
    } finally {
      _ticking = false;
    }
  }

  Future<void> _tickInner() async {
    if (!mounted) return;
    // Covered (fullscreen PlayerActivity on top): pause the mini
    // player so two audios never overlap. On return it stays
    // paused at its own position — the native player has no
    // position hand-back channel, so auto-resuming would replay
    // from a stale spot without the user asking.
    final current = ModalRoute.of(context)?.isCurrent ?? true;
    if (!current) {
      if (!_covered) {
        _covered = true;
        await _send('pause');
      }
      return;
    }
    if (_covered) {
      _covered = false;
      if (mounted) {
        setState(() {
          _playing = false;
          _controls = true;
        });
      }
    }
    final ch = _viewCh;
    if (ch == null) return;
    try {
      final st = await ch.invokeMethod<Map<dynamic, dynamic>>('state');
      if (!mounted || st == null) return;
      final pos = st['positionMs'];
      final dur = st['durationMs'];
      final err = '${st['error'] ?? ''}';
      setState(() {
        if (!_dragging) {
          _posMs = pos is num ? pos.toInt().clamp(0, 86400000) : 0;
        }
        _durMs = dur is num ? dur.toInt().clamp(0, 86400000) : 0;
        if (_durMs > 0 && _posMs > _durMs) _posMs = _durMs;
        _playing = st['playing'] == true;
        _buffering = st['buffering'] == true;
      });
      // Server switch: restore position once the new stream knows
      // its duration (drama_rush quality-switch pattern).
      if (_resumeMs > 0 && _durMs > 0) {
        // Clamp inside the new stream: a shorter cut resumed
        // past its end instantly ended/errored.
        final at = _resumeMs.clamp(0, _durMs > 1000 ? _durMs - 1000 : 0);
        _resumeMs = 0;
        if (at > 0) await _send('seekTo', {'positionMs': at});
      }
      if (err.isNotEmpty) {
        // Two consecutive error polls (~0.8 s) before giving up on
        // this server: one flicker must not skip a playable one.
        if (++_errTicks >= 2) {
          _errTicks = 0;
          _onStreamError();
        }
      } else {
        _errTicks = 0;
      }
      // Stall: buffering, user wants play, position frozen.
      // ~15 s (38 x 400 ms polls) then auto-next like an error.
      if (err.isEmpty &&
          _buffering &&
          _wantPlay &&
          !_lifecyclePaused &&
          !_covered &&
          _error.isEmpty &&
          _posMs == _lastPosMs) {
        if (++_stallTicks >= 38) {
          _stallTicks = 0;
          _onStreamError();
        }
      } else {
        _stallTicks = 0;
      }
      _lastPosMs = _posMs;
    } catch (_) {
      // View disposed mid-poll (switch / back).
    }
  }

  /// A dead server silently moves to the next one in the queue
  /// (old auto-next); only when every server failed does the page
  /// say so, with Retry re-running the background resolve.
  void _onStreamError() {
    final cur = _current;
    if (cur == null) return;
    _failed.add(cur.url);
    var next = -1;
    for (var step = 1; step <= _variants.length; step++) {
      final i = (_index + step) % _variants.length;
      if (!_failed.contains(_variants[i].url)) {
        next = i;
        break;
      }
    }
    if (next >= 0) {
      _switchTo(next);
    } else if (mounted) {
      setState(() {
        _buffering = false;
        _error = widget.emptyNote.isNotEmpty
            ? widget.emptyNote
            : tr(
                'No direct stream found. Change the source, or open the website from Where to watch below.');
      });
    }
  }

  void _armHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(milliseconds: 3200), () {
      if (mounted && _playing) setState(() => _controls = false);
    });
  }

  void _showControls() {
    if (mounted) setState(() => _controls = true);
    _armHide();
  }

  void _togglePlay() {
    _wantPlay = !_playing;
    _send(_playing ? 'pause' : 'play');
    setState(() => _playing = !_playing);
    _showControls();
  }

  void _seekBy(int deltaMs) {
    final target = (_posMs + deltaMs).clamp(0, _durMs > 0 ? _durMs : 1 << 30);
    setState(() => _posMs = target);
    _send('seekTo', {'positionMs': target});
    _showControls();
  }

  /// Expand: the same queue in the native fullscreen player,
  /// starting at the mini player's position. Source/Audio/Quality
  /// menus there group by the metas, like the old watch page.
  Future<void> _fullscreen() async {
    if (_variants.isEmpty || _index < 0) return;
    // Stay paused on return: the native player has no position
    // hand-back, and the lifecycle-resume path must not restart
    // the mini player under / after the fullscreen one.
    _wantPlay = false;
    await _send('pause');
    String clean(String v) => v.replaceAll('|', '/');
    // Current first, then unfailed, proven-failed last: native
    // auto-next must not retry a server the mini player already
    // watched die before trying the rest.
    final queue = <MiniVariant>[
      _variants[_index],
      for (var i = 0; i < _variants.length; i++)
        if (i != _index && !_failed.contains(_variants[i].url))
          _variants[i],
      for (var i = 0; i < _variants.length; i++)
        if (i != _index && _failed.contains(_variants[i].url))
          _variants[i],
    ];
    await play(
      [for (final v in queue) v.url],
      [
        for (final v in queue)
          '${widget.title} · ${v.siteName} · ${v.label}'
      ],
      0,
      referer: _current?.referer.isNotEmpty ?? false ? _current!.referer : null,
      referers: [for (final v in queue) v.referer],
      metas: [
        for (final v in queue)
          '${clean(v.siteName)}|${clean(v.audio)}|${v.quality}|${clean(v.label)}'
      ],
      startSec: _posMs ~/ 1000,
    );
  }

  String _clock(int ms) {
    final sec = ms ~/ 1000;
    final h = sec ~/ 3600;
    final m = (sec % 3600) ~/ 60;
    final r = sec % 60;
    final mm = h > 0 ? m.toString().padLeft(2, '0') : '$m';
    return '${h > 0 ? '$h:' : ''}$mm:${r.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final cur = _current;
    final c = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: Column(children: [
          AspectRatio(
            aspectRatio: 16 / 9,
            child: ColoredBox(
              color: Colors.black,
              child: Stack(fit: StackFit.expand, children: [
                if (cur != null && _error.isEmpty)
                  AndroidView(
                    key: ValueKey('mini-${cur.url}-$_nonce'),
                    viewType: 'onair/inline',
                    creationParams: <String, dynamic>{
                      'url': cur.url,
                      'referer': cur.referer,
                      if (cur.headers.isNotEmpty) 'headers': cur.headers,
                      'muted': false,
                      'loop': false,
                    },
                    creationParamsCodec: const StandardMessageCodec(),
                    onPlatformViewCreated: (id) {
                      _viewCh = MethodChannel('onair/inline_$id');
                      // Whole frame letterboxed in the 16:9 box,
                      // never the reel centre-crop.
                      _send('setAspect', {'mode': 'fit'});
                      if (!_wantPlay) _send('pause');
                      _tick();
                    },
                  )
                else if (widget.poster.isNotEmpty)
                  Image.network(widget.poster,
                      fit: BoxFit.cover,
                      cacheWidth: 780,
                      errorBuilder: (_, __, ___) => const SizedBox.expand()),
                const ColoredBox(color: Color(0x33000000)),
                // Tap toggles controls; double-tap sides seek
                // -/+10 s, centre toggles play (old watch page).
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      if (_controls && _playing) {
                        setState(() => _controls = false);
                      } else {
                        _showControls();
                      }
                    },
                    onDoubleTapDown: (d) {
                      if (cur == null) return;
                      final w = MediaQuery.sizeOf(context).width;
                      final x = d.localPosition.dx / w;
                      if (x < .4) {
                        _seekBy(-10000);
                      } else if (x > .6) {
                        _seekBy(10000);
                      } else {
                        _togglePlay();
                      }
                    },
                    child: const SizedBox.expand(),
                  ),
                ),
                if (_loading && cur == null)
                  Center(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      const CircularProgressIndicator(color: Colors.white),
                      const SizedBox(height: 12),
                      Text(tr('Finding…'),
                          style: const TextStyle(color: Colors.white)),
                    ]),
                  )
                else if (_buffering && cur != null && _error.isEmpty)
                  const Center(
                      child: CircularProgressIndicator(color: Colors.white)),
                if (_error.isNotEmpty)
                  Center(
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        Text(_error,
                            textAlign: TextAlign.center,
                            style: const TextStyle(color: Colors.white)),
                        const SizedBox(height: 12),
                        if (widget.loadVariants != null)
                          FilledButton(
                            onPressed: _loading
                                ? null
                                : () {
                                    _failed.clear();
                                    _resumeMs = _posMs;
                                    _load();
                                  },
                            child: Text(tr('Retry')),
                          ),
                      ]),
                    ),
                  ),
                if (_controls || _error.isNotEmpty || cur == null)
                  _overlay(cur),
              ]),
            ),
          ),
          Expanded(child: _below(cur, c)),
        ]),
      ),
    );
  }

  Widget _overlay(MiniVariant? cur) {
    return Positioned.fill(
      child: Column(children: [
        Row(children: [
          IconButton(
            tooltip: tr('Close'),
            icon: const Icon(Icons.chevron_left, color: Colors.white),
            onPressed: () => Navigator.of(context).maybePop(),
          ),
          Expanded(
            child: Text(widget.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    color: Colors.white, fontWeight: FontWeight.w700)),
          ),
          if (cur != null)
            IconButton(
              tooltip: tr('Fullscreen'),
              icon: const Icon(Icons.fullscreen, color: Colors.white),
              onPressed: _fullscreen,
            ),
        ]),
        const Spacer(),
        if (cur != null && _error.isEmpty)
          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            _roundBtn(Icons.replay_10, () => _seekBy(-10000)),
            const SizedBox(width: 24),
            _roundBtn(_playing ? Icons.pause : Icons.play_arrow, _togglePlay,
                big: true),
            const SizedBox(width: 24),
            _roundBtn(Icons.forward_10, () => _seekBy(10000)),
          ]),
        const Spacer(),
        if (cur != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 4, 2),
            child: Row(children: [
              Text(_clock(_posMs),
                  style: const TextStyle(color: Colors.white70, fontSize: 11)),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 2.5,
                    activeTrackColor: Colors.white,
                    thumbColor: Colors.white,
                    inactiveTrackColor: Colors.white24,
                    thumbShape:
                        const RoundSliderThumbShape(enabledThumbRadius: 6),
                    overlayShape:
                        const RoundSliderOverlayShape(overlayRadius: 12),
                  ),
                  child: Slider(
                    value: _durMs > 0 ? _posMs.clamp(0, _durMs).toDouble() : 0,
                    max: _durMs > 0 ? _durMs.toDouble() : 1,
                    onChangeStart: (_) {
                      _dragging = true;
                      _hideTimer?.cancel();
                    },
                    onChanged: (v) => setState(() => _posMs = v.toInt()),
                    onChangeEnd: (v) {
                      _dragging = false;
                      _send('seekTo', {'positionMs': v.toInt()});
                      _armHide();
                    },
                  ),
                ),
              ),
              Text(_clock(_durMs),
                  style: const TextStyle(color: Colors.white70, fontSize: 11)),
              IconButton(
                tooltip: tr('Fullscreen'),
                icon: const Icon(Icons.fullscreen, color: Colors.white),
                onPressed: _fullscreen,
              ),
            ]),
          ),
      ]),
    );
  }

  Widget _roundBtn(IconData icon, VoidCallback onTap, {bool big = false}) =>
      GestureDetector(
        onTap: onTap,
        child: Container(
          width: big ? 62 : 48,
          height: big ? 62 : 48,
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: .35),
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white24),
          ),
          child: Icon(icon, color: Colors.white, size: big ? 34 : 26),
        ),
      );

  Widget _below(MiniVariant? cur, ColorScheme c) {
    final sites = <String>{
      for (final v in _variants)
        if (v.siteName.isNotEmpty) v.siteName,
    }.toList();
    final audios = <String>{
      for (final v in _variants)
        if (v.audio.isNotEmpty) v.audio,
    }.toList();
    final qualities = <int>{
      for (final v in _variants)
        if (v.quality > 0) v.quality,
    }.toList()
      ..sort((a, b) => b.compareTo(a));
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 28),
      children: [
        // Old watch page order (ppRender): Refresh / Download
        // action row, title with Info toggle, meta, storyline,
        // then Source / Audio / Quality / servers below.
        Row(children: [
          Expanded(
              child: _actBtn(Icons.refresh, tr('Refresh'),
                  _loading ? null : _refresh)),
          Expanded(
              child: _actBtn(
                  Icons.download_outlined,
                  tr('Download'),
                  cur == null ? null : () => _download(cur))),
        ]),
        const Divider(height: 25),
        InkWell(
          onTap: widget.about.isEmpty
              ? null
              : () => setState(() => _info = !_info),
          child: Row(children: [
            Expanded(
              child: Text(widget.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 20,
                      height: 1.25,
                      fontWeight: FontWeight.w800)),
            ),
            if (widget.about.isNotEmpty) ...[
              const SizedBox(width: 10),
              Text('${tr('Info')} ${_info ? '▴' : '▾'}',
                  style:
                      TextStyle(fontSize: 13, color: c.onSurfaceVariant)),
            ],
          ]),
        ),
        if (widget.meta.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(widget.meta,
              style: TextStyle(fontSize: 13, color: c.onSurfaceVariant)),
        ],
        if (cur != null) ...[
          const SizedBox(height: 4),
          Text(
            [
              cur.siteName,
              cur.label,
              if (cur.quality > 0) '${cur.quality}p',
              if (cur.audio.isNotEmpty) cur.audio,
            ].where((e) => e.isNotEmpty).join(' · '),
            style: TextStyle(fontSize: 12.5, color: c.onSurfaceVariant),
          ),
        ],
        if (widget.about.isNotEmpty) ...[
          const SizedBox(height: 10),
          InkWell(
            onTap: () => setState(() => _info = !_info),
            child: Text(widget.about,
                maxLines: _info ? null : 3,
                overflow:
                    _info ? TextOverflow.visible : TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 14,
                    height: 1.55,
                    color: c.onSurface.withValues(alpha: .82))),
          ),
        ],
        if (_loading && _variants.isNotEmpty) ...[
          const SizedBox(height: 10),
          const LinearProgressIndicator(),
        ],
        if (sites.length > 1) ...[
          const SizedBox(height: 18),
          Text(tr('Source'),
              style:
                  const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final s in sites)
              ChoiceChip(
                label: Text(s),
                selected: cur?.siteName == s,
                onSelected: (_) => _switchMatching((v) => v.siteName == s),
              ),
          ]),
        ],
        if (audios.length > 1) ...[
          const SizedBox(height: 18),
          Text(tr('Audio'),
              style:
                  const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final a in audios)
              ChoiceChip(
                label: Text(a),
                selected: cur?.audio == a,
                onSelected: (_) => _switchMatching((v) => v.audio == a),
              ),
          ]),
        ],
        if (qualities.length > 1) ...[
          const SizedBox(height: 18),
          Text(tr('Quality'),
              style:
                  const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final q in qualities)
              ChoiceChip(
                label: Text('${q}p'),
                selected: cur?.quality == q,
                onSelected: (_) => _switchMatching((v) => v.quality == q),
              ),
          ]),
        ],
        const SizedBox(height: 18),
        Text(tr('Servers / Quality'),
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
        if (_variants.isEmpty && _loading)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2)),
            title: Text(tr('Checking servers…')),
          ),
        if (_variants.isEmpty && !_loading)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(_error.isNotEmpty
                ? _error
                : tr(
                    'No direct stream found. Change the source, or open the website from Where to watch below.')),
          ),
        for (var i = 0; i < _variants.length; i++)
          ListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            leading: _dot(_variants[i].status),
            title: Row(children: [
              if (_variants[i].uncensored) ...[
                _uBadge(),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: Text(_variants[i].label,
                    maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
            ]),
            subtitle: Text([
              _variants[i].siteName,
              if (_variants[i].quality > 0) '${_variants[i].quality}p',
              if (_variants[i].audio.isNotEmpty) _variants[i].audio,
            ].where((e) => e.isNotEmpty).join(' · ')),
            trailing: i == _index
                ? Icon(Icons.check_circle, color: c.primary)
                : const Icon(Icons.play_circle_outline),
            onTap: () => _switchTo(i),
          ),
        // Old admin bar at the foot of the watch page; guests
        // never see it (adminVerified is the verified-admin gate).
        if (widget.onRemoveAdmin != null)
          ValueListenableBuilder<bool>(
            valueListenable: adminVerified,
            builder: (_, admin, __) => admin
                ? Padding(
                    padding: const EdgeInsets.only(top: 22),
                    child: OutlinedButton.icon(
                      onPressed: _removing ? null : _removeAdmin,
                      icon: const Icon(Icons.delete_outline, size: 18),
                      label: Text(tr('Remove this video for everyone')),
                    ),
                  )
                : const SizedBox.shrink(),
          ),
      ],
    );
  }

  /// Old pp-act button: icon over label, disabled at 35% (the
  /// Download button before a stream exists).
  Widget _actBtn(IconData icon, String label, VoidCallback? onTap) {
    final color = Theme.of(context).colorScheme.onSurface;
    return InkWell(
      onTap: onTap,
      child: Opacity(
        opacity: onTap == null ? .35 : 1,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Column(children: [
            Icon(icon, size: 24, color: color),
            const SizedBox(height: 4),
            Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12)),
          ]),
        ),
      ),
    );
  }

  /// Same 8px dot language as the adult detail (green only when
  /// stream-proven); Show variants carry no status and no dot.
  Widget _dot(int? status) {
    if (status == null) return const Icon(Icons.play_circle_outline);
    if (status < 0) {
      return const SizedBox(
          width: 8,
          height: 8,
          child: CircularProgressIndicator(strokeWidth: 1.4));
    }
    final color = status == 2
        ? const Color(0xFF35D461)
        : status == 0
            ? const Color(0xFFE5484D)
            : const Color(0xFFF5C518);
    return Semantics(
      label: status == 2
          ? 'Verified playable'
          : status == 0
              ? 'Not playable'
              : 'Not verified yet',
      child: Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
    );
  }

  Widget _uBadge() => Container(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
        decoration: BoxDecoration(
            color: const Color(0xFF9BE15D),
            borderRadius: BorderRadius.circular(4)),
        child: Semantics(
          label: 'Uncensored',
          child: const ExcludeSemantics(
            child: Text('U',
                style: TextStyle(
                    fontSize: 9,
                    fontWeight: FontWeight.w900,
                    color: Color(0xFF10240A))),
          ),
        ),
      );
}
