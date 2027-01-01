import 'theme.dart' show showGlassDialog;
import 'dart:async';
import 'dart:convert' show jsonDecode, utf8;
import 'dart:io' show HttpClient, Platform;

import 'net_image.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'bridge.dart'
    show
        adminVerified,
        browse,
        getPref,
        keepScreenOn,
        miniPlaybackActive,
        nativeHttpText,
        play;
import 'i18n.dart' show tr;
import 'show_fetch.dart' show DownloadEntry, addDownload;
import 'voice_input.dart';

/// One external subtitle track a resolver proved exists (label +
/// SRT/VTT URL). Carried on the variant so the gear menu can offer
/// it and the overlay can render cues; a server merely NAMED
/// "English Sub" with no track is never claimed as subtitled.
class MiniSub {
  const MiniSub(this.label, this.url);
  final String label;
  final String url;
}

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
    this.loading = false,
    this.embed = false,
    this.headers = const <String, String>{},
    this.subs = const <MiniSub>[],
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
  // Source loading row (anime, phone 2026-12-26): a Where
  // website / proven Sub-or-Dub audio still resolving. Shown
  // in Source with a spinner, auto-replaced by the real row
  // when it seats; never playable, never auto-next/head.
  final bool loading;
  // API embed-fallback row (VidLink/AnimeSalt Worker page):
  // shown in Source, tap opens it in the in-app browser and
  // back returns here. Never auto-next/head/ExoPlayer.
  final bool embed;
  // Per-stream headers (UA/Cookie the resolver proved with);
  // native scopes credentials to the stream/referer hosts.
  final Map<String, String> headers;
  final List<MiniSub> subs;
}

/// Result of picking another season/episode inside the mini
/// player: the new ready queue plus that season's episode total
/// and meta line.
class MiniEpisodeData {
  const MiniEpisodeData({
    required this.variants,
    this.episode = 0,
    this.episodeTotal = 0,
    this.meta = '',
  });
  final List<MiniVariant> variants;

  /// Actual episode seated (Prev across a season boundary
  /// asks for ep 0 = last episode; the loader resolves which
  /// number that is). 0 = keep the picked episode.
  final int episode;
  final int episodeTotal;
  final String meta;
}

/// One remembered episode queue (Ruposh 2026-12-29: আগের
/// ২টা + পরের ২টা episode-এর link অনেক সময় মনে রাখবে)।
/// Static so leaving and reopening the same series still
/// switches instantly; keyed by title+poster+season+episode
/// so a same-name different work never seats wrong links.
class _EpCacheEntry {
  const _EpCacheEntry(this.data, this.at);
  final MiniEpisodeData data;
  final DateTime at;
  bool get playable =>
      data.variants.any((MiniVariant v) => !v.loading);
  bool get fresh {
    // Signed stream URLs die: a playable queue is trusted
    // 45 min, an empty (no such episode / resolve failed)
    // answer only 5 min so a later retry can still find it.
    final ttl = playable
        ? const Duration(minutes: 45)
        : const Duration(minutes: 5);
    return DateTime.now().difference(at) < ttl;
  }
}

/// One Cloudflare-blocked website on the old pp-vf row:
/// "Verification needed" + a Verify button per site. The detail
/// screen supplies the sites and the verify action; empty (the
/// default) = no Verify section is ever built.
class MiniVerifySite {
  const MiniVerifySite(
      {required this.name,
      required this.onVerify,
      this.id = '',
      this.verifyRev,
      this.isVerified});
  final String name;

  /// Stable site id for removing this row once verified.
  final String id;

  /// Existing Verify flow: first tap opens the blocked site,
  /// a later tap rechecks it. True = verified, row disappears.
  final Future<bool> Function() onVerify;

  /// Live Verify-state revision + proven-ok probe: the auto-
  /// recheck on return from the Verify browser clears the site
  /// behind this page, but the row only listened to its own
  /// tap result (first tap returns before the user solves the
  /// check), so the button stayed after a successful Verify.
  final Listenable? verifyRev;
  final bool Function()? isVerified;
}

/// One source row for the old Play Now report (ppRepTxt
/// SOURCES list). Detail screens whose resolve tried more
/// servers than the playable queue holds (adult: dead /
/// embed-only servers never become variants) supply every
/// tried server through [MiniWatchScreen.reportSources], so
/// the report lists ALL sources, not only queued ones.
class MiniReportSource {
  const MiniReportSource({
    required this.name,
    this.title = '',
    required this.url,
    this.streamUrl = '',
    this.failed = false,
    this.best = false,
    this.state = '',
    this.uncensored = false,
  });
  final String name; // website name (old e.name)
  final String title; // server/title text (old e.t, cut to 60)
  final String url; // source page (old e.u, query stripped)
  final String streamUrl; // queued stream, matched to failures
  final bool failed; // proven dead before queueing (red dot)
  final bool best; // old e.b "best" marker
  // Live resolve progress (Part 11 problem 12): '' not tried,
  // 'checking' resolving now, 'found' ready stream resolved
  // (yellow until probe-proven, never green by itself),
  // 'failed' tried, no stream. Read fresh on every rebuild
  // while Finding, so the lower half shows each website move.
  final String state;
  // Proven-uncensored row (marker/flag proof from the detail
  // screen): lite-green U badge before the server name, same
  // as Where/Source. Never set for western/censored rows.
  final bool uncensored;
}

/// Old watch page: small player on top; below it ONLY the old
/// pp-body — Refresh / Download row, title + Info, meta line,
/// description/storyline, the season/episode selector (series:
/// it lives HERE inside the mini player, never on the detail
/// card — Ruposh 2026-12-24), and the verified-admin Remove row.
/// No Servers / Quality / Source / Audio list below the player
/// (Ruposh 2026-12-24): source/audio/quality switching lives
/// inside the player gear menu only (native fullscreen queue
/// metas), never as rows under the mini player. Play Now
/// opens this page immediately — [loadVariants] resolves in the
/// background and the player area shows the loading state, so a
/// slow website can never strand the detail button on "Finding…".
/// Fullscreen is the expand button only: it opens the actual
/// main player (native PlayerActivity, all its glass controls)
/// with this same queue. The mini ExoPlayer itself is handed
/// over (shared instance), so switching never reloads or
/// rebuffers and the position is exact; coming back reattaches
/// the same player to this page (Ruposh 2026-12-24: expanding
/// must not just enlarge the mini player).
class MiniWatchScreen extends StatefulWidget {
  const MiniWatchScreen({
    super.key,
    required this.title,
    this.poster = '',
    this.about = '',
    this.meta = '',
    this.initialVariants = const <MiniVariant>[],
    this.loadVariants,
    this.refreshVariants,
    this.variantUpdates,
    this.emptyNote = '',
    this.onRemoveAdmin,
    this.onRemoveEpisodeAdmin,
    this.verifySites = const <MiniVerifySite>[],
    this.reportSources,
    this.claimedRuntimeMin = 0,
    this.onDurationKnown,
    this.seasons = const <int>[],
    this.season = 0,
    this.episode = 1,
    this.episodeTotal = 0,
    this.loadEpisode,
    this.prefetchEpisode,
    this.onEpisodeSeated,
    this.allowPreview = false,
    this.allowEmbedBrowser = true,
  });
  final String title;
  final String poster;
  final String about;
  final String meta;
  final List<MiniVariant> initialVariants;

  /// Background resolve: returns the ready queue, best server
  /// first. Called once on open and again on Retry.
  final Future<List<MiniVariant>> Function()? loadVariants;

  /// Refresh / all-failed re-resolve: must fetch fresh streams
  /// from the websites, never replay the snapshot's (possibly
  /// expired signed) URLs. Null = Refresh re-runs [loadVariants].
  final Future<List<MiniVariant>> Function()? refreshVariants;

  /// Live queue feed: servers resolving after Play Now join the
  /// queue (playing stream pinned, unfailed tail re-sorted; an
  /// all-failed page switches to the first new usable server).
  final Stream<List<MiniVariant>> Function()? variantUpdates;
  final String emptyNote;

  /// Old watch page admin bar (hidPPBar): verified admins only,
  /// removes this video for everyone (Firestore hides). Null =
  /// no Remove row is ever built.
  final Future<bool> Function()? onRemoveAdmin;

  /// Old hidPPBar on a series: "Remove this episode for
  /// everyone" beside "Remove whole video for everyone"
  /// ([onRemoveAdmin]). Receives the season/episode currently
  /// picked inside this player, never the detail's stale one.
  /// Null = only the whole-video row.
  final Future<bool> Function(int season, int episode)?
      onRemoveEpisodeAdmin;

  /// Old pp-vf Verify rows (blocked websites), between the meta
  /// line and the storyline. Empty = no section.
  final List<MiniVerifySite> verifySites;

  /// Detail-page runtime claim (TMDB minutes, 0 = unknown). The
  /// file itself is the truth (problem 43: detail 1h43m, player
  /// 1:53:17 — an extended cut): once the stream reports its real
  /// duration, [onDurationKnown] hands the actual minutes back so
  /// the detail stops contradicting the player, and the meta line
  /// below shows the actual length when it differs materially.
  final int claimedRuntimeMin;
  final void Function(int minutes)? onDurationKnown;

  /// Every source tried, for the old Play Now report shown
  /// after ALL sources fail. Null = report lists the queue.
  final List<MiniReportSource> Function()? reportSources;

  /// Series season/episode selector inside the mini player.
  /// [loadEpisode] resolves the picked season/episode's queue;
  /// null (movie / adult) = no selector is ever built.
  final List<int> seasons;
  final int season;
  final int episode;
  final int episodeTotal;
  final Future<MiniEpisodeData> Function(int season, int episode)?
      loadEpisode;

  /// Background neighbour resolve (next/prev episodes ready
  /// before the click, Ruposh 2026-12-29). MUST be side-effect
  /// free: unlike [loadEpisode] it may not move the detail
  /// page's episode state, emit into the variant feed, or
  /// save continue-progress for an episode nobody watched.
  /// Null = no background prefetch (visited-episode cache and
  /// end-of-episode autoplay still work).
  final Future<MiniEpisodeData> Function(int season, int episode)?
      prefetchEpisode;

  /// A cached/prefetched queue seated without [loadEpisode]:
  /// the detail page syncs its episode state + continue
  /// progress here, exactly as its loader would have.
  final void Function(int season, int episode, String headSite)?
      onEpisodeSeated;
  // Trailer page only: the chosen clip IS preview-class media,
  // so fullscreen must not drop it as an ad/preview (bridge
  // allowPreview, no shorts orientation/loop).
  final bool allowPreview;
  // Adult detail (Ruposh 2027-01-01): Play Now/Source never
  // leave the mini page for a browser embed sniff. Browser
  // is only Where external button / real Verify. Show API
  // embed fallback keeps its existing behaviour by default.
  final bool allowEmbedBrowser;
  @override
  State<MiniWatchScreen> createState() => _MiniWatchState();
}

class _MiniWatchState extends State<MiniWatchScreen>
    with WidgetsBindingObserver {
  List<MiniVariant> _variants = const <MiniVariant>[];
  int _index = -1;
  // Anime Source spinners for this load are done (a merge
  // arrived with no loading rows, or the empty finalClear):
  // a late initial/episode return or completion emit must
  // not resurrect them (must-fix 16). Reset on Refresh and
  // on every episode pick, which start a fresh load.
  bool _loadingCleared = false;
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
  bool _screenOnHeld = false; // FLAG_KEEP_SCREEN_ON held for this page
  bool _lifecyclePaused = false;
  int _posMs = 0;
  int _durMs = 0;
  int _resumeMs = 0; // position restored after a server switch
  int _nonce = 0;
  int _errTicks = 0;
  final Set<String> _failed = <String>{};
  final Set<String> _embedTried = <String>{};
  // Old Play Now report (PlayTrace + ppRepTxt): per-website
  // time-stamped trace, newest website first, shown once when
  // every source has been tried and failed.
  static int _reportSessionSeq = 0;
  final int _reportSession = ++_reportSessionSeq;
  DateTime _reportT0 = DateTime.now();
  DateTime _traceT0 = DateTime.now();
  String _traceUrl = '';
  String _traceHead = '';
  final StringBuffer _trace = StringBuffer();
  final List<String> _siteReports = <String>[];
  bool _reportShown = false;
  bool _reportOpen = false;
  bool _playTraced = false;
  // Stall watchdog: a stream that buffers forever fires no
  // error, so auto-next never ran and Play Now spun forever.
  // No position AND no buffer progress while buffering+wantPlay
  // = dead server, same auto-next as an error. Budget: ~5 s
  // before the first frame (black 0:00/0:00, click-to-play),
  // ~5 s for an unproven yellow/red server at any point (it must
  // never sit selected not playing), ~10 s mid-play on a proven
  // server so a brief dip does not throw it away. Was 15 s flat.
  int _stallTicks = 0;
  int _noFrameTicks = 0; // absolute: never-started, buffer growth or not
  int _lastPosMs = -1;
  int _lastBufferedMs = -1;
  bool _everPlayed = false; // this server produced a frame/position
  bool _manualPick = false; // user chose quality/source: no auto-upgrade
  int _loadGen = 0; // stale loader completion must not clobber Retry
  DateTime? _loadStarted; // Finding elapsed shown in the source list
  StreamSubscription<List<MiniVariant>>? _updatesSub;
  bool _autoRefreshed = false; // one all-failed re-resolve per queue
  bool _info = false; // old pp-info: storyline 3 lines -> full
  bool _removing = false;
  final Set<String> _verifyGone = <String>{};
  int _season = 0;
  int _episode = 1;

  /// Neighbour seasons for Prev/Next across a season boundary
  /// (widget.seasons is the detail's sorted chip list).
  int? get _prevSeason {
    int? best;
    for (final sn in widget.seasons) {
      if (sn < _season && (best == null || sn > best)) best = sn;
    }
    return best;
  }

  int? get _nextSeason {
    int? best;
    for (final sn in widget.seasons) {
      if (sn > _season && (best == null || sn < best)) best = sn;
    }
    return best;
  }
  int _epTotal = 0;
  int _epRangeStart = 1;
  String _meta = '';
  Widget? _belowCache;
  String _belowKey = '';
  // Episode link cache + neighbour prefetch (Ruposh
  // 2026-12-29): next 2 ready before the click, prev 2 +
  // next 2 remembered long, fast switching plays at once.
  static final Map<String, _EpCacheEntry> _epCache =
      <String, _EpCacheEntry>{};
  static final Map<String, Future<MiniEpisodeData?>> _epInFlight =
      <String, Future<MiniEpisodeData?>>{};
  int _prefetchGen = 0;
  String _prefetchFor = '';
  bool _dataSaver = false;
  bool _seatedFromCache = false;
  bool _cacheRetryDone = false;
  String _autoNextFor = '';

  String _epKey(int season, int episode) =>
      '${widget.title.trim().toLowerCase()}|${widget.poster}'
      '|$season:$episode';

  void _epStore(int season, int episode, MiniEpisodeData data) {
    // ep 0 sentinel (prev-season last) stores under its
    // alias plus the actual episode below; a bare 0 with no
    // actual episode is nothing to remember.
    if (episode < 0 || (episode == 0 && data.episode <= 0)) return;
    _epCache[_epKey(season, episode)] =
        _EpCacheEntry(data, DateTime.now());
    // Actual episode the loader seated (ep 0 = season last)
    // is the canonical key; the sentinel alias rides along.
    if (data.episode > 0 && data.episode != episode) {
      _epCache[_epKey(season, data.episode)] =
          _EpCacheEntry(data, DateTime.now());
    }
    // Cap: oldest out beyond 24 remembered episodes.
    while (_epCache.length > 24) {
      String? oldestKey;
      DateTime? oldestAt;
      for (final e in _epCache.entries) {
        if (oldestAt == null || e.value.at.isBefore(oldestAt)) {
          oldestAt = e.value.at;
          oldestKey = e.key;
        }
      }
      if (oldestKey == null) break;
      _epCache.remove(oldestKey);
    }
  }

  _EpCacheEntry? _epCached(int season, int episode) {
    final hit = _epCache[_epKey(season, episode)];
    if (hit == null) return null;
    if (!hit.fresh) {
      _epCache.remove(_epKey(season, episode));
      return null;
    }
    return hit;
  }

  /// Neighbour episodes in prefetch order: next, next+1,
  /// prev, prev-1 — crossing season boundaries exactly like
  /// the Prev/Next buttons (prev-season last = ep 0 sentinel
  /// the loader resolves; second-last of a previous season
  /// is unknowable here and is skipped, never guessed).
  List<(int, int)> _epNeighbours() {
    final out = <(int, int)>[];
    void add(int s, int e) {
      if (e < 0) return;
      if (s == _season && e == _episode) return;
      if (!out.contains((s, e))) out.add((s, e));
    }

    (int, int)? stepNext(int s, int e, int total) {
      if (total <= 0 || e < total) return (s, e + 1);
      final ns = _nextSeasonOf(s);
      return ns == null ? null : (ns, 1);
    }

    final n1 = stepNext(_season, _episode, _epTotal);
    if (n1 != null) {
      add(n1.$1, n1.$2);
      // Next+1 total is only known inside the same season.
      final n2 = stepNext(
          n1.$1, n1.$2, n1.$1 == _season ? _epTotal : 0);
      if (n2 != null) add(n2.$1, n2.$2);
    }
    if (_episode > 1) {
      add(_season, _episode - 1);
      if (_episode > 2) {
        add(_season, _episode - 2);
      } else if (_prevSeason != null) {
        add(_prevSeason!, 0);
      }
    } else if (_prevSeason != null) {
      add(_prevSeason!, 0);
    }
    return out;
  }

  int? _nextSeasonOf(int season) {
    int? best;
    for (final sn in widget.seasons) {
      if (sn > season && (best == null || sn < best)) best = sn;
    }
    return best;
  }

  /// The episode autoplay may move to at the end, or null.
  /// Known-next only (total/season proof, or a prefetched
  /// playable queue when the total is unknown): autoplay
  /// must never walk into a nonexistent episode error page.
  (int, int)? _autoNextTarget() {
    if (widget.loadEpisode == null) return null;
    if (_epTotal > 0 && _episode < _epTotal) {
      return (_season, _episode + 1);
    }
    if (_epTotal > 0 && _episode >= _epTotal) {
      final ns = _nextSeason;
      return ns == null ? null : (ns, 1);
    }
    final hit = _epCached(_season, _episode + 1);
    return (hit != null && hit.playable)
        ? (_season, _episode + 1)
        : null;
  }

  /// One neighbour resolve, deduped in-flight, cached on
  /// land. Background only: the pure prefetch loader, never
  /// the state-moving pick loader.
  Future<MiniEpisodeData?> _fetchNeighbour(int season, int episode) {
    final loader = widget.prefetchEpisode;
    if (loader == null) return Future<MiniEpisodeData?>.value(null);
    final key = _epKey(season, episode);
    final running = _epInFlight[key];
    if (running != null) return running;
    final fut = () async {
      try {
        final data = await loader(season, episode)
            .timeout(const Duration(seconds: 80));
        _epStore(season, episode, data);
        return data;
      } catch (_) {
        return null;
      } finally {
        _epInFlight.remove(key);
      }
    }();
    _epInFlight[key] = fut;
    return fut;
  }

  /// Arm neighbour prefetch for the episode on screen.
  /// Sequential, one at a time, after first play, pausing
  /// while the playing stream buffers: ready links must
  /// never eat the current episode's bandwidth. Data saver
  /// skips prefetch entirely (autoplay still resolves).
  void _schedulePrefetch() {
    if (widget.loadEpisode == null ||
        widget.prefetchEpisode == null ||
        _dataSaver) {
      return;
    }
    final forKey = _epKey(_season, _episode);
    if (_prefetchFor == forKey) return;
    _prefetchFor = forKey;
    final gen = ++_prefetchGen;
    // Remember the episode on screen too (prev when the
    // user moves forward), unless it seated from cache —
    // re-storing would fake a fresh signed-URL age.
    if (!_seatedFromCache &&
        _variants.any((MiniVariant v) => !v.loading)) {
      _epStore(
          _season,
          _episode,
          MiniEpisodeData(
            variants: List<MiniVariant>.of(_variants),
            episode: _episode,
            episodeTotal: _epTotal,
            meta: _meta,
          ));
    }
    final targets = _epNeighbours();
    if (targets.isEmpty) return;
    Future<void>(() async {
      // Let the current episode settle into steady play.
      await Future<void>.delayed(const Duration(seconds: 20));
      for (final t in targets) {
        if (!mounted || gen != _prefetchGen) return;
        // Current stream buffering = it needs the whole
        // line; wait (bounded) instead of competing.
        var waited = 0;
        while (mounted &&
            gen == _prefetchGen &&
            !_handedOff &&
            _buffering &&
            waited < 30) {
          await Future<void>.delayed(const Duration(seconds: 2));
          waited++;
        }
        if (!mounted || gen != _prefetchGen) return;
        if ((_buffering || _menu || !_playing) && !_handedOff) return;
        final hit = _epCached(t.$1, t.$2);
        if (hit != null && hit.playable) continue;
        await _fetchNeighbour(t.$1, t.$2);
        await Future<void>.delayed(const Duration(seconds: 10));
      }
    });
  }

  void _pauseFeed() {
    _updatesSub?.cancel();
    _updatesSub = null;
  }

  void _resumeFeed() {
    if (_updatesSub == null && widget.variantUpdates != null) {
      _updatesSub = widget.variantUpdates!().listen(_mergeVariants,
          onError: (Object _) {});
    }
  }
  // Black-video watchdog: audio/position advance but no video
  // frame ever arrives (unsupported codec track, e.g. HEVC the
  // phone cannot decode) — ExoPlayer fires no error, so the
  // page sat black forever (Naruto screenshot). ~4 s of playing
  // with videoWidth 0 = dead server, auto-next like an error.
  int _blackTicks = 0;
  bool _muted = false; // old pp-mu
  double _speed = 1; // old gear Play Speed (pp-sv)
  int _videoH = 0; // decoded height for the pp-ql label
  int _videoW = 0;
  // Which stream _videoH was decoded from: a stale height from
  // the previous server labelled the new one (bar 720P while the
  // Quality menu ticked the claimed 1080P, problem 44).
  String _videoForUrl = '';
  String _durReportedFor = ''; // duration callback once per stream
  // _below() HTML-decode cache: regex decode of title/about/meta
  // ran on every poll rebuild over the playing video.
  String _aboutSrc = '';
  String _aboutDecoded = '';
  String _metaSrc = '';
  String _metaDecoded = '';

  /// Decoded height of the CURRENT stream only (0 = unproven).
  int get _effVideoH =>
      _current != null && _videoForUrl == _current!.url ? _videoH : 0;
  int get _effVideoW =>
      _current != null && _videoForUrl == _current!.url ? _videoW : 0;
  bool _handedOff = false; // main player owns the shared player
  bool _leaving = false; // route moving: poster, no platform-view ghost
  Animation<double>? _routeAnim;
  bool _menu = false;
  String _tab = '';
  // Submenu slide direction: +1 in, -1 back to the main list.
  int _menuDir = 1;
  bool _mirror = false;
  // Default aspect setting (Ruposh 2026-12-28): Settings/player
  // pref 'aspect' 1/7=Stretch, 2/8=Fill(crop), else Original/Fit.
  // Mini hardcoded 'fit', so Stretch default never showed here.
  String _aspectMode = 'fit';
  String _sub = 'Off';
  // True once the USER picks a CC state (Off / track /
  // translate / embedded). The initial _sub 'Off' before the
  // auto-load lands is NOT a user choice: fullscreen must
  // still carry the English>Bangla auto track, and only an
  // explicit user Off survives a server switch / fullscreen
  // (dummy round-2 2027-01-02).
  bool _subTouched = false;
  // External SRT cues for the selected MiniSub, rendered over the
  // mini player (native text tracks only cover embedded subs; the
  // Pordax English track was dropped before it reached here).
  List<(int, int, String)> _cues = const <(int, int, String)>[];
  String _cueUrl = '';
  Map<dynamic, dynamic> _tracks = const {};

  // A loading row is a Source spinner, never the current
  // stream: even if a stale _index lands on one, play /
  // download / fullscreen / report see no current variant
  // instead of a loading:// URL (must-fix 15).
  MiniVariant? get _current =>
      _index >= 0 &&
              _index < _variants.length &&
              !_variants[_index].loading
          ? _variants[_index]
          : null;

  /// First playable (non-spinner) row, -1 when none: the
  /// only index a queue replacement may fall back to.
  static int _playableIndex(List<MiniVariant> list) =>
      list.indexWhere((MiniVariant v) => !v.loading && !v.embed);

  List<MiniVariant> _stripLoading(List<MiniVariant> list) =>
      <MiniVariant>[
        for (final MiniVariant v in list)
          if (!v.loading) v,
      ];

  /// Must-fix 8/9 settle for a loader that ended with no new
  /// playable row (empty / thrown / timed out / spinner- or
  /// dead-only return): strip every loading row so no Source
  /// spinner spins forever, and never unmount a real row
  /// that is still playing — a transient Refresh re-resolve
  /// failure keeps it playing with no error, only a return
  /// carrying new playable rows may replace it. With no
  /// playing row, an unfailed playable row already here
  /// takes over at the same position; otherwise the honest
  /// error + Retry shows instead of a dead row buffering
  /// forever. Call inside setState; returns true when the
  /// error is showing. [deadQueue] = the caller just seated
  /// a proven-dead queue, which keeps the old could-not-play
  /// text even when an emptyNote exists.
  bool _settleNoNewPlayable({bool deadQueue = false}) {
    final String? curUrl = _current?.url;
    final bool keepPlaying =
        curUrl != null && !_failed.contains(curUrl);
    _variants = _stripLoading(_variants);
    _loadingCleared = true;
    if (keepPlaying) {
      // Same stream, same nonce: the platform view is not
      // remounted and no error unmounts it (9).
      _index =
          _variants.indexWhere((MiniVariant v) => v.url == curUrl);
      _empty = false;
      _error = '';
      return false;
    }
    final int alive = _variants.indexWhere(
        (MiniVariant v) => !v.embed && !_failed.contains(v.url));
    if (alive >= 0) {
      _index = alive;
      _resumeMs = _posMs;
      _nonce++;
      _buffering = true;
      _wantPlay = true;
      _empty = false;
      _error = '';
      _everPlayed = false;
      _errTicks = 0;
      _stallTicks = 0;
      _noFrameTicks = 0;
      _blackTicks = 0;
      _lastPosMs = -1;
      return false;
    }
    _index = _playableIndex(_variants);
    _empty = _variants.isEmpty;
    _buffering = false;
    _error = deadQueue
        ? tr('This video could not be played. Try another source.')
        : widget.emptyNote.isNotEmpty
            ? widget.emptyNote
            : _variants.isNotEmpty
                ? tr('This video could not be played. '
                    'Try another source.')
                : tr('No direct stream found. '
                    'Tap Refresh to try again.');
    return true;
  }

  // Automatic screen-on while this page is the visible route
  // (Ruposh 2026-12-25): held on entry, released when another
  // route covers the page and on dispose, so no other page
  // inherits a screen that never sleeps.
  void _setScreenOn(bool on) {
    if (_screenOnHeld == on) return;
    _screenOnHeld = on;
    keepScreenOn(on);
  }

  @override
  void initState() {
    super.initState();
    _setScreenOn(true);
    WidgetsBinding.instance.addObserver(this);
    _variants = _dedupe(widget.initialVariants);
    _index = _playableIndex(_variants);
    _season = widget.season;
    _episode = widget.episode < 1 ? 1 : widget.episode;
    // Crash guard: a junk catalogue/website episode total must
    // never size the selector grid (every other episode path
    // already caps at 2000).
    _epTotal = widget.episodeTotal.clamp(0, 2000);
    _epRangeStart = ((_episode - 1) ~/ 100) * 100 + 1;
    _meta = widget.meta;
    _poll = Timer.periodic(const Duration(milliseconds: 400), (_) => _tick());
    if (widget.variantUpdates != null) {
      _updatesSub = widget.variantUpdates!().listen(_mergeVariants,
          onError: (Object _) {});
    }
    if (widget.loadVariants != null) _load();
    if (_current == null &&
        !_variants.any((MiniVariant v) => v.loading)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _current == null) _maybeAutoEmbed();
      });
    }
    _beginTrace(_current);
    _armHide();
    for (final MiniVerifySite s in widget.verifySites) {
      s.verifyRev?.addListener(_onVerifyRev);
    }
    _onVerifyRev();
    getPref('dataSaver').then((String? v) {
      _dataSaver = v == '1';
    });
    getPref('aspect').then((String? v) {
      final int a = int.tryParse(v ?? '') ?? 0;
      final String mode =
          (a == 1 || a == 7) ? 'stretch' : (a == 2 || a == 8) ? 'fill' : 'fit';
      if (mode != _aspectMode && mounted) {
        setState(() => _aspectMode = mode);
        _send('setAspect', {'mode': mode});
      }
    });
  }

  void _onVerifyRev() {
    bool changed = false;
    for (final MiniVerifySite s in widget.verifySites) {
      if ((s.isVerified?.call() ?? false) &&
          _verifyGone.add(s.id.isNotEmpty ? s.id : s.name)) {
        changed = true;
      }
    }
    if (changed && mounted) setState(() {});
  }

  void _onRouteAnim() {
    // Entry too (85): a ready stream (adult Play Now) mounted the
    // AndroidView during the 180ms slide-in, and a platform view
    // does not follow the slide — fixed video rectangle over the
    // detail. Poster covers the moving frames both ways; the
    // player mounts the frame the route settles.
    final AnimationStatus? st = _routeAnim?.status;
    final bool moving = st == AnimationStatus.forward ||
        st == AnimationStatus.reverse;
    if (moving != _leaving && mounted) setState(() => _leaving = moving);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final Animation<double>? a = ModalRoute.of(context)?.animation;
    if (a != _routeAnim) {
      _routeAnim?.removeListener(_onRouteAnim);
      _routeAnim = a;
      a?.addListener(_onRouteAnim);
      _onRouteAnim();
    }
  }

  @override
  void dispose() {
    for (final MiniVerifySite s in widget.verifySites) {
      s.verifyRev?.removeListener(_onVerifyRev);
    }
    _routeAnim?.removeListener(_onRouteAnim);
    _setScreenOn(false);
    _reportOpen = false;
    miniPlaybackActive = false;
    WidgetsBinding.instance.removeObserver(this);
    _prefetchGen++;
    _poll?.cancel();
    _updatesSub?.cancel();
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
        // HDPlay4u /range/<token>[.js|.html] + MLBD
        // mlbd-hls*.workers.dev/(m|hly)/<token>: HLS
        // playlists, not landing (same shapes as
        // show_fetch isSlowHlsShape).
        RegExp(r'^/range/[a-z0-9_-]{40,}(\.[a-z0-9]{2,5})?$')
            .hasMatch(path) ||
        (RegExp(r'^mlbd-hls(-[a-z0-9]+)?\.[a-z0-9-]+\.workers\.dev$')
                .hasMatch(uri.host.toLowerCase()) &&
            RegExp(r'^/(m|hly)/[a-z0-9_-]{40,}$').hasMatch(path)) ||
        // JAV GIGA (phone HOMA-147, Where Verified but no
        // Source row): getVideo's proven stream is an HLS
        // playlist named master.txt on javplayers.com/cdn/
        // hls/… — isDirectStreamUrl already accepts .txt
        // HLS playlists, so the row probed green, but this
        // gate had no .txt exemption and the javplayers
        // host below read it as landing HTML, so _dedupe
        // dropped the only GIGA variant. Same narrow rule
        // as isDirectStreamUrl; the /video/<id> embed page
        // itself stays landing.
        (path.endsWith('.txt') &&
            RegExp(r'hls|playlist|index|stream').hasMatch(path)) ||
        // JavMost START-695: extensionless CDN MP4 on
        // (cdn.)mostplayer/dooplayer.com/stream?t=…,
        // ftyp-proven before seating; dooplayer is in the
        // landing host list below, so without this the only
        // JavMost server dropped from Source/fullscreen.
        ((uri.host.toLowerCase() == 'mostplayer.com' ||
                uri.host.toLowerCase().endsWith('.mostplayer.com') ||
                uri.host.toLowerCase() == 'dooplayer.com' ||
                uri.host.toLowerCase().endsWith('.dooplayer.com')) &&
            path.contains('/stream')) ||
        path.contains('/videoplayback') ||
        // JavLeak/Abyss sora whole-file mp4 (extensionless
        // /sora/<size>/<hash> on *.sssrr.org, ftyp-probed
        // before seating, Ruposh 2027-01-02): direct file,
        // never the ad-locked Abyss embed page.
        (uri.host.toLowerCase().endsWith('.sssrr.org') &&
            path.startsWith('/sora/')) ||
        path.endsWith('/get_video') ||
        (uri.host.toLowerCase() == 'cdn.fnckcdn.com' &&
            path.startsWith('/d/')) ||
        path.startsWith('/api/file/')) {
      return false;
    }
    if (RegExp(
            r'(^|\.)(vidara\.|luluvid\.|lulustream\.|filemoon\.|morencius\.com|vidhide|streamwish\.|cloudwish\.|turbovidhls\.com|turbocloud\.|vidmoly\.|abyss\.|strmup\.cc|listeamed\.net|mixdrop\.|dood|myvidplay\.com|streamtape\.|voe\.|earnvid\.|surrit\.|fc2stream\.tv|javhdz\.today|supremejav\.com|evsishere\.xyz|playmogo\.com|ds2play\.|sexjavhd\.online|videplay\.us|javplayers\.com|dooplayer\.com|vsembed\.|findjav\.com|javside\.|emturbovid\.|emturbovip\.com|playmate\.to|mxdrop\.|streamsb\.|sbplay\.|goload\.|fembed\.|streamlare\.com|upstream\.to|vidoza\.net|waaw\.to|megaplay\.buzz|rabbitstream\.net|dokicloud\.one|vidcloud\.|javclan\.com|javship\.tv)')
        .hasMatch(uri.host.toLowerCase())) {
      return true;
    }
    return RegExp(r'/(e|embed|player|watch)/[a-z0-9._~%/-]+$')
            .hasMatch(path) ||
        path.contains('/embed-') ||
        RegExp(r'\.(html?|php|aspx|jsp)$').hasMatch(path);
  }


  /// Identity of one stream URL for dedupe. Direct files: host+path
  /// (query = signing noise, re-signed twins collapse). Proxy-style
  /// URLs carry the real file in the query (Pordax /pordax/media?
  /// url=..., every server/quality shares host+path): host+path
  /// alone collapsed the whole Pordax ladder to ONE row, so a dead
  /// first proxy had no auto-next and Quality/Source showed one
  /// server. Keep identity params (url/u/src/file/link/id/video),
  /// and for extension-less paths keep every non-token param.
  static String _urlIdentity(String url) {
    final Uri? uri = Uri.tryParse(url.trim());
    if (uri == null || uri.host.isEmpty) return url.trim().toLowerCase();
    // API embed fallback (/v1/embed/<opaque token>): every
    // re-resolve mints a new token for the same VidLink/
    // AnimeSalt embed, so token identity seated duplicate
    // Embed rows (yellow/red/yellow, Hometown 2026-12-30).
    // One embed per site+audio is the real identity.
    if (uri.path.toLowerCase().startsWith('/v1/embed/')) {
      return '${uri.host.toLowerCase()}/v1/embed';
    }
    final String hostPath =
        '${uri.host.toLowerCase()}${uri.path.toLowerCase()}';
    if (uri.queryParameters.isEmpty) return hostPath;
    const Set<String> identity = <String>{
      'url', 'u', 'src', 'file', 'link', 'id', 'video', 'stream',
    };
    const Set<String> volatile = <String>{
      'token', 'expires', 'expiry', 'exp', 'signature', 'sig', 'auth',
      'key', 'hash', 't', 'ts', 'time', 'nonce', 'session',
    };
    final bool mediaPath = RegExp(r'\.(m3u8|mp4|mkv|webm|mpd|m4v|mov|ts)$')
        .hasMatch(uri.path.toLowerCase());
    final List<String> kept = <String>[
      for (final MapEntry<String, String> e in uri.queryParameters.entries)
        if (identity.contains(e.key.toLowerCase()) ||
            (!mediaPath && !volatile.contains(e.key.toLowerCase())))
          '${e.key.toLowerCase()}=${e.value}',
    ]..sort();
    return kept.isEmpty ? hostPath : '$hostPath?${kept.join('&')}';
  }

  List<MiniVariant> _dedupe(List<MiniVariant> list) {
    // Duplicate/junk server rows: the same stream re-signed with a
    // fresh token query, or the same site+label+quality row handed
    // over twice, showed as repeated Source rows. Key on
    // host+path (query is signing/tracking noise) plus the row
    // identity, so a real quality/audio sibling on the same path
    // still survives. URL-shaped labels are junk, never shown.
    final seen = <String, int>{};
    final out = <MiniVariant>[];
    // Real rows seated in this list retire their loading row:
    // same website, and same audio when the loading row named
    // one (a seated Sub must not retire a still-loading Dub).
    // Tokenise dual labels too: a seated 'Japanese + Hindi'
    // row retires the Japanese Sub spinner (must-fix 17);
    // exact-label matching left it spinning beside the row.
    final realKeys = <String>{
      for (final v in list)
        if (!v.loading && v.url.startsWith('http') && !_isLanding(v.url))
          for (final part in v.audio.split('+'))
            '${v.siteName.toLowerCase()}|'
                '${part.replaceAll('(Dual Audio)', '').trim().toLowerCase()}',
    };
    final realSites = <String>{
      for (final v in list)
        if (!v.loading && v.url.startsWith('http') && !_isLanding(v.url))
          v.siteName.toLowerCase(),
    };
    for (final v in list) {
      if (v.loading) {
        final site = v.siteName.toLowerCase();
        final retired = v.audio.isEmpty
            ? realSites.contains(site)
            : realKeys.contains('$site|${v.audio.toLowerCase()}');
        if (retired) continue;
        final key = 'loading|$site|${v.audio.toLowerCase()}';
        if (seen.containsKey(key)) continue;
        seen[key] = out.length;
        out.add(v);
        continue;
      }
      if (!v.url.startsWith('http') ||
          (_isLanding(v.url) && !v.embed)) {
        continue;
      }
      // MovieLinkBD's 1DM download-guide ad mp4 sits on the title
      // page and page scans handed it over as the movie stream
      // (Bonolota Express played the guide). Never a server.
      if (RegExp(r'movielinkapp\.com/vid/|1dm[-_]?guide|mlbd[-_]?1dm',
              caseSensitive: false)
          .hasMatch(v.url)) {
        continue;
      }
      final String hostPath = _urlIdentity(v.url);
      // Junk scrape labels never become Source rows.
      const Set<String> junkLabels = <String>{
        'img', 'image', 'images', 'thumb', 'thumbs', 'thumbnail',
        'poster', 'static', 'favicon', 'logo', 'icon', 'banner',
      };
      if (junkLabels.contains(v.label.trim().toLowerCase())) continue;
      // Label/quality are metadata of the same file, not a
      // different server: including them showed the same stream
      // as duplicated Source rows ("Jav" x N, yellow, Not found).
      // Adult/JAV: same file under two website server labels
      // (SupJav EVS vs VAS) is two Source rows, not one.
      final key = v.status != null
          ? '$hostPath|${v.siteName.toLowerCase()}|${v.label.toLowerCase()}|${v.audio.toLowerCase()}'
          : '$hostPath|${v.siteName.toLowerCase()}|${v.audio.toLowerCase()}';
      final MiniVariant row = v.label.trim().startsWith('http')
          ? MiniVariant(
              url: v.url,
              label: v.siteName,
              siteName: v.siteName,
              audio: v.audio,
              quality: v.quality,
              referer: v.referer,
              status: v.status,
              uncensored: v.uncensored,
              loading: v.loading,
              embed: v.embed,
              headers: v.headers,
              subs: v.subs,
            )
          : v;
      final int? prev = seen[key];
      if (prev != null) {
        // Same server re-signed / re-probed: the proven (green)
        // or fresher row wins, an expired-token twin never
        // shadows it. Equal status keeps the later (fresher) URL
        // only when the old one already failed here.
        final int prevStatus = out[prev].status ?? 1;
        final int newStatus = row.status ?? 1;
        if (newStatus > prevStatus ||
            (newStatus == prevStatus &&
                _failed.contains(out[prev].url) &&
                !_failed.contains(row.url))) {
          out[prev] = row;
        }
        continue;
      }
      seen[key] = out.length;
      out.add(row);
    }
    return out;
  }

  static String _variantKey(MiniVariant v) {
    final String hostPath = _urlIdentity(v.url);
    return '$hostPath|${v.siteName.toLowerCase()}|'
        '${v.audio.toLowerCase()}';
  }

  /// Live-append merge (see [MiniWatchScreen.variantUpdates]).
  void _mergeVariants(List<MiniVariant> incoming) {
    if (!mounted) return;
    if (incoming.isEmpty) {
      // Empty emit = anime finalClear with no seated pairs
      // (must-fix 14): clear every spinner, keep any real
      // row already here, never leave _index on a spinner.
      // No other feed emits empty (adult/show non-anime
      // guard theirs), so neighbours are unchanged.
      _loadingCleared = true;
      final String? curUrl = _current?.url;
      setState(() {
        _variants = _stripLoading(_variants);
        final int keep = curUrl == null
            ? -1
            : _variants.indexWhere((MiniVariant v) => v.url == curUrl);
        _index = keep >= 0 ? keep : _playableIndex(_variants);
        _empty = _variants.isEmpty;
        if (_empty && !_loading && _error.isEmpty) {
          _buffering = false;
          _error = widget.emptyNote.isNotEmpty
              ? widget.emptyNote
              : tr('No direct stream found. Tap Refresh to try again.');
        }
      });
      return;
    }
    // Resurrection guard (16): after the clear, a late emit
    // may still merge real rows, never its spinners again.
    final List<MiniVariant> offered =
        _loadingCleared ? _stripLoading(incoming) : incoming;
    if (!offered.any((MiniVariant v) => v.loading)) {
      // A merge owing no spinner ends the loading phase.
      _loadingCleared = true;
    }
    // Fresh rows first so a re-signed twin wins its dedupe key.
    // Incoming carries the current loading set; old loading
    // rows not re-offered are done (seated or failed) and must
    // not spin forever beside the real queue.
    final List<MiniVariant> merged = _dedupe(<MiniVariant>[
      ...offered,
      for (final v in _variants)
        if (!v.loading) v,
    ]);
    if (merged.isEmpty) {
      // Only spinner/junk rows existed and none survived:
      // honest empty, no stale _index (15). A real old row
      // would have merged above, so this cannot wipe one.
      setState(() {
        _variants = const <MiniVariant>[];
        _index = -1;
        _empty = true;
        if (!_loading && _error.isEmpty) {
          _buffering = false;
          _error = widget.emptyNote.isNotEmpty
              ? widget.emptyNote
              : tr('No direct stream found. Tap Refresh to try again.');
        }
      });
      return;
    }
    final MiniVariant? cur = _current;
    // Green-first: a yellow server that has not produced a
    // frame yet yields to a newly proven green server instead
    // of staying pinned black while green sits in the tail.
    // Only when the queue HEAD actually changes to a green
    // row: a yellow top rung (xHamster 2160 / XNXX 1080) with
    // a green lower rung in the tail kept remounting ITSELF
    // on every variant emit, restarting buffering forever.
    final MiniVariant? head = merged
        .where((MiniVariant v) =>
            !v.loading && !v.embed && !_failed.contains(v.url))
        .firstOrNull;
    // Rtally/MoviBD/MovieLinkBD quality rule (d54ba31): a
    // yellow seated 1080P row is tried before a green 720P
    // row, and a late-seating higher quality upgrades the
    // playing lower row at the same position (auto-next back
    // to it if the 1080P fails). Green arrival must never
    // abandon a higher-quality gated row for a lower green
    // one. Other sites (anime/adult) keep the old behaviour.
    bool gated(MiniVariant v) =>
        v.siteName == 'Rtally' ||
        v.siteName == 'MoviBD' ||
        v.siteName == 'MovieLinkBD';
    final bool qualityUpgrade = cur != null &&
        head != null &&
        !_manualPick &&
        _error.isEmpty &&
        gated(cur) &&
        gated(head) &&
        head.quality >= 720 &&
        head.quality > cur.quality &&
        head.status != 0 &&
        _variantKey(head) != _variantKey(cur);
    final bool greenArrived = cur != null &&
        cur.status != null &&
        cur.status != 2 &&
        !_everPlayed &&
        !_playing &&
        head != null &&
        head.status == 2 &&
        !(gated(cur) && cur.quality > head.quality) &&
        _variantKey(head) != _variantKey(cur);
    final bool curFailed = cur == null ||
        _failed.contains(cur.url) ||
        _error.isNotEmpty ||
        greenArrived ||
        qualityUpgrade;
    // Show/Anime tail emits can repeat the same queue many
    // times; rebuilding the whole watch page (episode grid
    // included) for an identical emit caused visible lag.
    String sig(List<MiniVariant> rows) => rows
        .map((v) => '${v.url}|${v.status}|${v.loading}|${v.quality}')
        .join(';');
    if (!curFailed && sig(merged) == sig(_variants)) return;
    setState(() {
      if (!curFailed) {
        // Playing stream pinned at the head (no remount, exact
        // position); the unfailed tail follows best-first, so
        // auto-next lands on the best late server, not a stale
        // snapshot row.
        final String curKey = _variantKey(cur);
        _variants = <MiniVariant>[
          cur,
          for (final MiniVariant v in merged)
            if (_variantKey(v) != curKey && !_failed.contains(v.url)) v,
          for (final MiniVariant v in merged)
            if (_variantKey(v) != curKey && _failed.contains(v.url)) v,
        ];
        _index = 0;
      } else {
        _variants = merged;
        final int next = merged.indexWhere(
              (MiniVariant v) =>
              !v.loading && !v.embed && !_failed.contains(v.url));
        if (next >= 0) {
          _index = next;
          _reportShown = false;
          _beginTrace(merged[next]);
          if (_reportOpen) {
            _reportOpen = false;
            // A late proven server rescues the page: the
            // report box must not outlive its failure.
            Future<void>.microtask(() {
              if (mounted) Navigator.of(context).maybePop();
            });
          }
          _resumeMs = _posMs;
          // Crash guard: a re-emit of the SAME stream while an
          // error is showing must not remount the platform view
          // (new ExoPlayer) on every feed emit — anime resolve
          // emits repeatedly while its sites fail, and the
          // remount churn stacked native players until the app
          // died. A genuinely different server still remounts.
          if (merged[next].url != cur?.url) _nonce++;
          _buffering = true;
          _wantPlay = true;
          _error = '';
          _empty = false;
          _loading = false;
          _errTicks = 0;
          _stallTicks = 0;
          _lastPosMs = -1;
        } else {
          // No unfailed playable row (only spinners, or every
          // real row failed): _index falls to the first
          // playable row or -1, never a stale spinner (15).
          _index = _playableIndex(merged);
          _empty = false;
        }
      }
    });
    if (_error.isNotEmpty &&
        !_variants.any((MiniVariant v) => v.loading) &&
        !_variants.any((MiniVariant v) =>
            !v.loading && !v.embed && !_failed.contains(v.url))) {
      _maybeAutoEmbed();
    }
  }

  Future<void> _load({bool refresh = false}) async {
    final loader = refresh
        ? (widget.refreshVariants ?? widget.loadVariants)
        : widget.loadVariants;
    if (loader == null || _loading) return;
    final gen = ++_loadGen;
    _loadStarted = DateTime.now();
    // Refresh is a fresh load: its spinners are allowed
    // again even if the previous load already cleared (16).
    if (refresh) _loadingCleared = false;
    setState(() {
      _loading = true;
      _empty = false;
      _error = '';
    });
    try {
      // Bounded: a hung website resolve must end in the honest
      // empty state with Retry, not Finding/Checking forever
      // (Bungaku Shoujo screenshot: 90s cap read as stuck).
      List<MiniVariant> loaded =
          _dedupe(await loader().timeout(const Duration(seconds: 50)));
      if (!mounted || gen != _loadGen) return;
      // Spinner resurrection guard (16): the feed may have
      // final-cleared while this loader waited, or this very
      // return may owe no spinner any more; either way old
      // spinner rows must not ride back in with the merge.
      if (loaded.isNotEmpty &&
          !loaded.any((MiniVariant v) => v.loading)) {
        _loadingCleared = true;
      }
      if (_loadingCleared) loaded = _stripLoading(loaded);
      // Initial load merges (never wipes) servers the live feed
      // already seated while this loader was waiting; a refresh
      // replaces with fresh-signed rows.
      final List<MiniVariant> list = refresh
          ? loaded
          : _dedupe(<MiniVariant>[
              ...loaded,
              if (_loadingCleared)
                ..._stripLoading(_variants)
              else
                ..._variants,
            ]);
      // Must-fix 8: a return with no unfailed playable row
      // (anime-movie Refresh empty, spinner-only, or only
      // URLs already proven dead here) must not leave the
      // old spinners spinning or a dead row buffering with
      // no error/Retry; must-fix 9: it must not unmount a
      // real row still playing either. Only a return with
      // new playable rows replaces the queue below.
      final bool listAlive = list.any(
          (MiniVariant v) =>
              !v.loading && !v.embed && !_failed.contains(v.url));
      final bool listPlayable =
          list.any((MiniVariant v) => !v.loading);
      bool reportWanted = false;
      setState(() {
        _loading = false;
        if (!listAlive) {
          final MiniVariant? cur = _current;
          if (cur != null && !_failed.contains(cur.url)) {
            // Playing row survives the transient empty/dead
            // re-resolve; its spinners strip (8/9).
            _settleNoNewPlayable();
          } else if (listPlayable) {
            // Refresh only re-offered proven-dead URLs: seat
            // them stripped for Source/report and end in the
            // all-sources report, not another black stall
            // cycle remounting the same dead stream (Lady
            // Conductor: could-not-play, no auto-next/report).
            _variants = _stripLoading(list);
            _index = _playableIndex(_variants);
            reportWanted = _settleNoNewPlayable(deadQueue: true);
          } else {
            // Empty / spinner-only: settle the queue already
            // here (dead rows stay for the report, an
            // unfailed row takes over, else error + Retry).
            reportWanted = _settleNoNewPlayable() &&
                _siteReports.isNotEmpty;
          }
          return;
        }
        final playingUrl = _current?.url;
        final bool wasFailed = playingUrl != null &&
            (_failed.contains(playingUrl) || _error.isNotEmpty);
        // A refresh queue is fresh-signed: failed marks on the
        // old URLs must not block their fresh twins.
        if (refresh) _failed.clear();
        _variants = list;
        final int keepRaw =
            list.indexWhere((v) => v.url == playingUrl);
        // keep must be a playable row, never a spinner (15).
        final int keep =
            keepRaw >= 0 && !list[keepRaw].loading ? keepRaw : -1;
        if (keep >= 0 && !(refresh && wasFailed)) {
          _index = keep; // same stream keeps playing, no remount
        } else if (refresh && wasFailed) {
          // Refresh after failure: best fresh server first,
          // never remount the just-failed URL at the head
          // while another server sits ready. Only when it is
          // the sole row does it remount at the saved spot.
          final int alt =
              list.indexWhere((v) => !v.loading && v.url != playingUrl);
          _index = alt >= 0 ? alt : keep;
          if (_index >= 0) {
            _resumeMs = _posMs;
            _nonce++;
            _buffering = true;
            _wantPlay = true;
            _error = '';
          }
        } else if (_index < 0 || playingUrl == null) {
          // First playable row, not row 0: row 0 can be a
          // spinner when only loading rows have seated (15).
          _index = _playableIndex(list);
          if (_index >= 0) {
            _nonce++;
            _buffering = true;
          }
        } else {
          // Loader replaced the queue under a playing stream:
          // keep the position on the new best server.
          _index = _playableIndex(list);
          if (_index >= 0) {
            _resumeMs = _posMs;
            _nonce++;
            _buffering = true;
          }
        }
        _empty = _variants.isEmpty;
        // Empty queue must say so with Retry: silently leaving
        // poster-only with no controls/error was MLMM-066.
        if (_empty) {
          _error = widget.emptyNote.isNotEmpty
              ? widget.emptyNote
              : tr('No direct stream found. Tap Refresh to try again.');
        } else if (_current != null) {
          _error = '';
        }
        _stallTicks = 0;
        _lastPosMs = -1;
      });
      _beginTrace(_current);
      // All sources failed and the fresh re-resolve found
      // nothing playable: still the old all-sources-failed
      // report, not a bare empty note. A first load that
      // never tried a source keeps the empty note only
      // (old not-found).
      if (reportWanted && !_reportShown) {
        _reportShown = true;
        Future<void>.delayed(const Duration(milliseconds: 500),
            () {
          if (mounted && _error.isNotEmpty) _showReport();
        });
      }
    } catch (e) {
      // Timeout / throw (8): strip spinners; a playing real
      // row keeps playing (9), an unfailed row takes over,
      // else honest error + Retry — never a dead row left
      // buffering forever with no way out.
      if (kDebugMode) debugPrint('Mini watch load failed: $e');
      if (!mounted || gen != _loadGen) return;
      bool reportWanted = false;
      setState(() {
        _loading = false;
        reportWanted =
            _settleNoNewPlayable() && _siteReports.isNotEmpty;
      });
      _beginTrace(_current);
      if (reportWanted && !_reportShown) {
        _reportShown = true;
        Future<void>.delayed(const Duration(milliseconds: 500),
            () {
          if (mounted && _error.isNotEmpty) _showReport();
        });
      }
    }
  }

  void _switchTo(int i, {bool manual = false}) {
    if (i < 0 || i >= _variants.length || i == _index) return;
    if (_variants[i].loading) return; // spinner row, not a server
    if (_variants[i].embed) {
      // Manual tap only: embed player in-app, back returns to
      // this watch page; playing stream/index untouched.
      // In-app only (Ruposh Beta 201): hidden autoPlay sniff
      // hands the stream to Onair's player; a plain browse
      // showed the website FETCHING DATA page as the player.
      if (manual && widget.allowEmbedBrowser) {
        browse(_variants[i].url,
            hideBar: true, returnToCaller: true, autoPlay: true);
      } else if (manual &&
          _current == null &&
          !_variants.any((MiniVariant v) =>
              !v.loading && !v.embed && !_failed.contains(v.url))) {
        setState(() {
          _buffering = false;
          _error =
              tr('This video could not be played. Try another source.');
        });
      }
      return;
    }
    if (manual) _manualPick = true;
    _beginTrace(_variants[i]);
    _everPlayed = false;
    _lastBufferedMs = -1;
    setState(() {
      _index = i;
      // Stale cues never render over the new variant (BUG-7):
      // cleared here, the new variant's own track auto-loads
      // on platform-view creation (English first, Bangla
      // switchable, explicit Off respected).
      _cues = const <(int, int, String)>[];
      _cueUrl = '';
      _resumeMs = _posMs; // position preserved across servers
      _nonce++;
      _buffering = true;
      _error = '';
      _errTicks = 0;
      _stallTicks = 0;
      _noFrameTicks = 0;
      _lastPosMs = -1;
      _wantPlay = true;
    });
    _showControls();
  }

  /// Old pp-rf: find the video again. With a loader the queue is
  /// re-resolved (failed marks cleared, position kept); without
  /// one the current stream simply remounts at the same spot.
  void _refresh() {
    // Loader paths keep _failed/_siteReports: clearing them here
    // made _load's onlyDead check (refresh re-offered only proven
    // -dead URLs -> all-sources report) unreachable from the
    // Refresh button, remounting the same dead stream instead.
    // _load clears the marks itself when fresh rows arrive.
    if (widget.loadEpisode == null &&
        widget.loadVariants == null &&
        widget.refreshVariants == null) {
      _failed.clear();
      _siteReports.clear();
    }
    _trace.clear();
    _traceUrl = '';
    _reportShown = false;
    _reportT0 = DateTime.now();
    _autoRefreshed = false;
    _error = '';
    _resumeMs = _posMs;
    if (widget.loadEpisode != null) {
      // Re-resolve the episode actually on screen (the selector
      // may have moved past the one Play Now opened with).
      _pickEpisode(_season, _episode, keepPosition: true);
    } else if (widget.loadVariants != null ||
        widget.refreshVariants != null) {
      _load(refresh: true);
    } else if (_current != null) {
      setState(() {
        _nonce++;
        _buffering = true;
        _wantPlay = true;
      });
    }
    _showControls();
  }

  /// Season/episode pick inside the mini player: resolve that
  /// episode's queue and start it from 0 (Refresh keeps the
  /// position instead). The old episode pauses at once: it
  /// kept playing for seconds after the switch (phone
  /// 2026-12-26), which read as the switch not working.
  Future<void> _pickEpisode(int season, int episode,
      {bool keepPosition = false}) async {
    final loader = widget.loadEpisode;
    if (loader == null || _loading) return;
    // Source preserve: next episode prefers the same website
    // that was playing, else the best-first queue head.
    final String preferSite = _current?.siteName ?? '';
    _manualPick = false; // new episode: quality rule applies again
    final gen = ++_loadGen;
    _loadStarted = DateTime.now();
    // Fresh resolve: this load's spinners are allowed again
    // even if the previous episode already cleared (16).
    _loadingCleared = false;
    setState(() {
      _season = season;
      _episode = episode;
      _epRangeStart = ((episode - 1) ~/ 100) * 100 + 1;
      _loading = true;
      _empty = false;
      _error = '';
      if (!keepPosition) {
        // Old episode rows + spinners go at once: an empty /
        // failed switch must not leave them on screen as if
        // they were the new episode (must-fix 16).
        _variants = const <MiniVariant>[];
        _index = -1;
        _failed.clear();
        _siteReports.clear();
        _trace.clear();
        _traceUrl = '';
        _reportShown = false;
        _reportT0 = DateTime.now();
        _resumeMs = 0;
        _posMs = 0;
        _durMs = 0;
        _lastBufferedMs = -1;
        _everPlayed = false;
        _playing = false;
        _wantPlay = false;
        _buffering = true;
      }
    });
    if (!keepPosition) _send('pause');
    try {
      // Ready-link cache (Ruposh 2026-12-29): a prefetched /
      // remembered neighbour seats at once, click = play, no
      // resolve wait. The variant feed is paused for a cached
      // seat: its tail still belongs to the previous episode
      // and must never merge wrong-episode rows into this
      // queue. Refresh (keepPosition) always resolves fresh.
      MiniEpisodeData? data;
      bool fromCache = false;
      if (!keepPosition) {
        final hit = _epCached(season, episode);
        if (hit != null && hit.playable) {
          data = hit.data;
          fromCache = true;
        } else {
          final running = _epInFlight[_epKey(season, episode)];
          if (running != null) {
            final landed = await running;
            if (landed != null &&
                landed.variants
                    .any((MiniVariant v) => !v.loading)) {
              data = landed;
              fromCache = true;
            }
          }
        }
      }
      if (fromCache) {
        _pauseFeed();
      } else {
        _resumeFeed();
        // Anime episode resolve (queue+chain+landing) can pass
        // 50s; discarding the landed queue then left the paused
        // old episode on an error instead of the new episode.
        data = await loader(season, episode)
            .timeout(const Duration(seconds: 80));
        _epStore(season, episode, data);
      }
      final MiniEpisodeData seated = data!;
      _seatedFromCache = fromCache;
      _cacheRetryDone = false;
      _prefetchFor = ''; // re-arm neighbours for the new episode
      if (fromCache) {
        final head = seated.variants
            .where((MiniVariant v) => !v.loading)
            .firstOrNull;
        widget.onEpisodeSeated?.call(
            season,
            seated.episode > 0 ? seated.episode : episode,
            head?.siteName ?? '');
      }
      if (!mounted || gen != _loadGen) return;
      List<MiniVariant> list = _dedupe(seated.variants);
      // finalClear may have landed while resolving: its
      // spinners must not ride back in with this return (16).
      if (list.isNotEmpty &&
          !list.any((MiniVariant v) => v.loading)) {
        _loadingCleared = true;
      }
      if (_loadingCleared) list = _stripLoading(list);
      bool reportWanted = false;
      setState(() {
        _loading = false;
        if (seated.episode > 0) {
          _episode = seated.episode;
          _epRangeStart = ((_episode - 1) ~/ 100) * 100 + 1;
        }
        if (seated.episodeTotal > 0) {
          _epTotal = seated.episodeTotal.clamp(0, 2000);
        }
        if (seated.meta.isNotEmpty) _meta = seated.meta;
        // Must-fix 9: a keepPosition Refresh whose re-resolve
        // transiently returns empty / spinner-only / only
        // proven-dead URLs must not set an error that
        // unmounts the real row still playing; only a return
        // carrying new playable rows replaces it. The same
        // guard covers a fresh pick whose feed already
        // seated a playing row for the new episode.
        int alive = list.indexWhere(
            (v) => !v.loading && !_failed.contains(v.url));
        if (!keepPosition && preferSite.isNotEmpty) {
          final int same = list.indexWhere((v) =>
              !v.loading &&
              !_failed.contains(v.url) &&
              v.siteName == preferSite);
          if (same >= 0) alive = same;
        }
        final MiniVariant? cur = _current;
        if (alive < 0 && cur != null && !_failed.contains(cur.url)) {
          _settleNoNewPlayable();
        } else if (list.isNotEmpty && alive >= 0) {
          _variants = list;
          // A fresh episode pick cleared _failed, so it
          // starts at the first playable row, never a
          // spinner row 0 (15); Refresh clears the marks
          // for its fresh-signed queue.
          if (keepPosition) _failed.clear();
          _index = alive;
          _nonce++;
          _buffering = true;
          _wantPlay = true;
          _blackTicks = 0;
          _stallTicks = 0;
          _lastPosMs = -1;
          if (!keepPosition) _resumeMs = 0;
        } else if (list.isEmpty) {
          // Empty switch/Refresh (8/9): spinners strip; a
          // real feed/playing row still plays instead of an
          // error over it, an unfailed row takes over, else
          // honest error + Retry. Fresh picks cleared old
          // rows at pick start (16), so nothing stale seats.
          reportWanted = _settleNoNewPlayable() &&
              _siteReports.isNotEmpty;
        } else if (keepPosition ||
            list.any((MiniVariant v) => !v.loading)) {
          // Refresh re-offering only proven-dead URLs (or a
          // fresh return whose real rows all failed while
          // resolving): seat them stripped, report, never
          // remount row 0 dead or leave spinners spinning.
          // Spinner-only Refresh strips to the honest empty
          // error + Retry (8).
          final bool deadQueue =
              list.any((MiniVariant v) => !v.loading);
          _variants = _stripLoading(list);
          _index = _playableIndex(_variants);
          reportWanted =
              _settleNoNewPlayable(deadQueue: deadQueue) &&
                  (deadQueue || _siteReports.isNotEmpty);
        } else {
          // Fresh pick, only spinner rows seated so far:
          // they show in Source and auto-add from the feed
          // tail; nothing plays yet and _index stays off
          // them until a real row merges.
          _variants = list;
          _index = -1;
          _buffering = true;
          _wantPlay = false;
        }
        _empty = _variants.isEmpty;
      });
      _beginTrace(_current);
      if (reportWanted && !_reportShown) {
        _reportShown = true;
        Future<void>.delayed(const Duration(milliseconds: 500),
            () {
          if (mounted && _error.isNotEmpty) _showReport();
        });
      }
    } catch (e) {
      // Timeout / throw (8/9): spinners strip; a playing
      // real row keeps playing with no error unmount, an
      // unfailed row takes over, else honest error + Retry.
      // Fresh picks cleared old rows at start (16), so a
      // failed switch leaves no old episode behind.
      if (kDebugMode) debugPrint('Mini episode load failed: $e');
      if (!mounted || gen != _loadGen) return;
      bool reportWanted = false;
      setState(() {
        _loading = false;
        reportWanted =
            _settleNoNewPlayable() && _siteReports.isNotEmpty;
      });
      _beginTrace(_current);
      if (reportWanted && !_reportShown) {
        _reportShown = true;
        Future<void>.delayed(const Duration(milliseconds: 500),
            () {
          if (mounted && _error.isNotEmpty) _showReport();
        });
      }
    }
    _showControls();
  }

  /// Old pp-dl: enabled once playback has a real stream; queues
  /// the playing file in Downloads with its referer.
  Future<void> _download(MiniVariant cur) async {
    // A spinner row has no file to download (15).
    if (cur.loading || !cur.url.startsWith('http')) return;
    await addDownload(DownloadEntry(
      title: _decodeHtml(widget.title) +
          (widget.loadEpisode != null && _epTotal > 0
              ? '${_season > 0 ? ' S$_season' : ''} E$_episode'
              : ''),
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

  Future<void> _removeAdmin({bool episodeOnly = false}) async {
    final removeEpisode = widget.onRemoveEpisodeAdmin;
    final removeWhole = widget.onRemoveAdmin;
    if ((episodeOnly ? removeEpisode == null : removeWhole == null) ||
        _removing ||
        !adminVerified.value) {
      return;
    }
    final ok = await showGlassDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(tr(episodeOnly
            ? 'Remove this episode for everyone'
            : 'Remove this video for everyone?')),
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
    // Re-check after the dialog: admin revoked while it was open
    // must not still remove for everyone.
    if (ok != true || !mounted || !adminVerified.value) return;
    setState(() => _removing = true);
    final done = episodeOnly
        ? await removeEpisode!(_season, _episode)
        : await removeWhole!();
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
    // Main player on top: it owns the shared ExoPlayer now;
    // pausing here would pause the fullscreen video itself.
    // Flutter resumed = back from the main player (its route
    // never stopped being current, so lifecycle is the signal).
    if (_handedOff) {
      if (state == AppLifecycleState.resumed) _returnFromMain();
      return;
    }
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
    if (!mounted || _handedOff) return;
    // Covered (fullscreen PlayerActivity on top): pause the mini
    // player so two audios never overlap. On return it stays
    // paused at its own position — the native player has no
    // position hand-back channel, so auto-resuming would replay
    // from a stale spot without the user asking.
    final current = ModalRoute.of(context)?.isCurrent ?? true;
    if (!current) {
      if (!_covered) {
        _covered = true;
        _setScreenOn(false);
        await _send('pause');
      }
      return;
    }
    if (_covered) {
      _covered = false;
      _setScreenOn(true);
      if (mounted) {
        setState(() {
          _playing = false;
          _controls = true;
        });
      }
    }
    final ch = _viewCh;
    if (ch == null) {
      // Finding with no stream yet: no platform view exists, so
      // this poll is the only rebuild clock. Without it the
      // per-source progress list (checking/found/failed) and the
      // elapsed counter froze at their first frame for the whole
      // resolve (Part 11 problem 12: 21 s of static Finding).
      if (_loading && _current == null && mounted) setState(() {});
      return;
    }
    try {
      // A hung native state call wedged _ticking forever: no
      // poll, no watchdog, black 0:00 freeze. Bound it.
      final st = await ch
          .invokeMethod<Map<dynamic, dynamic>>('state')
          .timeout(const Duration(seconds: 2),
              onTimeout: () => null);
      if (!mounted || st == null) return;
      final pos = st['positionMs'];
      final dur = st['durationMs'];
      final err = '${st['error'] ?? ''}';
      final int newPos =
          _dragging ? _posMs : (pos is num ? pos.toInt().clamp(0, 86400000) : 0);
      final int newDur = dur is num ? dur.toInt().clamp(0, 86400000) : 0;
      final bool newPlaying = st['playing'] == true;
      final bool newBuffering = st['buffering'] == true;
      // Whole-page setState every 400 ms poll rebuilt the title/
      // description/episode tree over the playing video (frame
      // freeze on the 778G, Ruposh lag 2026-12-27). Controls
      // shown used to repaint at poll rate too: the clock/progress
      // only change visibly once a second, so gate on the second
      // (dragging still setStates per move; subtitles keep poll
      // rate for cue timing). Position still updates every poll
      // for the watchdog.
      final bool visibleChange =
          newPlaying != _playing ||
          newBuffering != _buffering ||
          newDur != _durMs ||
          (_controls && newPos ~/ 1000 != _posMs ~/ 1000) ||
          (_cues.isNotEmpty && _sub != 'Off');
      void applyState() {
        _posMs = newPos;
        _durMs = newDur;
        if (_durMs > 0 && _posMs > _durMs) _posMs = _durMs;
        _playing = newPlaying;
        _buffering = newBuffering;
      }

      if (visibleChange) {
        setState(applyState);
      } else {
        applyState();
      }
      if (_playing || _posMs > 0) {
        _everPlayed = true;
        if (!_playTraced && _current != null) {
          _playTraced = true;
          _traceAdd('play ${_current!.siteName} '
              '${Uri.tryParse(_current!.url)?.host ?? ''}');
        }
      }
      // Neighbour links ready before the click + end-of-
      // episode autoplay (Ruposh 2026-12-29). Series only
      // (loadEpisode), never movie/JAV/shorts; mini loop is
      // always off, so no Loop conflict here.
      if (_playing && widget.loadEpisode != null) {
        _schedulePrefetch();
      }
      if (st['ended'] == true &&
          widget.loadEpisode != null &&
          !_loading &&
          _wantPlay &&
          _error.isEmpty &&
          _everPlayed &&
          _durMs > 0 &&
          _posMs >= _durMs - 2000) {
        final target = _autoNextTarget();
        final guard = '$_season:$_episode:${_current?.url ?? ''}';
        if (target != null && _autoNextFor != guard) {
          _autoNextFor = guard;
          _pickEpisode(target.$1, target.$2);
          return;
        }
      }
      // Background probes/preload throttle while this plays.
      miniPlaybackActive = _wantPlay &&
          _error.isEmpty &&
          (_playing || _buffering) &&
          !_covered &&
          !_lifecyclePaused;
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
          _onStreamError('PLAYER ERROR $err');
        }
      } else {
        _errTicks = 0;
      }
      // Stall: buffering (or ready-but-never-started: black
      // 0:00/0:00, no duration, not playing), user wants play,
      // position frozen AND buffer not growing. Buffer growth =
      // slow CDN still delivering, never auto-next off it.
      // Budget (400 ms polls): 13 (~5 s) before first frame or
      // on an unproven yellow/red server, 25 (~10 s) mid-play
      // on a proven/Show server. Was 38 (~15 s) for everything:
      // a yellow JavMost sat selected, black, not playing.
      final buffered = st['bufferedMs'];
      final int bufferedMs =
          buffered is num ? buffered.toInt().clamp(0, 86400000) : -1;
      final bool bufferGrowing =
          bufferedMs > 0 && bufferedMs > _lastBufferedMs;
      if (bufferedMs >= 0) _lastBufferedMs = bufferedMs;
      final bool neverStarted = !_everPlayed &&
          !_playing &&
          _posMs <= 0 &&
          _current != null;
      final int? curStatus = _current?.status;
      // Slow-HLS shapes (MLBD mlbd-hls master, HDPlay4u
      // /range/ master, plain .m3u8): master alone measured
      // 3.6-20s live, then variant+segment are further
      // sequential requests with bufferedMs at 0, so the
      // 13-poll (~5s) stall budget auto-nexted before first
      // frame. HLS-shaped rows get 45 polls (~18s) before
      // first frame, matching the no-frame budget below.
      final String curUrlLower = (_current?.url ?? '').toLowerCase();
      final bool hlsShaped = curUrlLower.contains('.m3u8') ||
          RegExp(r'/range/[a-z0-9_-]{40,}').hasMatch(curUrlLower) ||
          (curUrlLower.contains('mlbd-hls') &&
              RegExp(r'/(m|hly)/[a-z0-9_-]{40,}')
                  .hasMatch(curUrlLower));
      // MLBD FSL extensionless progressive file (fsl-cdn.
      // movielinkbdcdn*/d/<token>, cdn.fnckcdn.com/d/<id>):
      // first frame can take >5s on the phone (Fights Break
      // Sphere 720p stuck at exactly 5s, 2026-12-30) while
      // bufferedMs is still 0. Give it the 12s no-frame
      // budget, not the 5s yellow budget; a truly dead file
      // still auto-nexts, just not before it can start.
      final bool mlbdFsl = RegExp(
              r'^(fsl-cdn\.movielinkbdcdn\d*\.workers\.dev|cdn\.fnckcdn\.com)$')
          .hasMatch(Uri.tryParse(_current?.url ?? '')?.host.toLowerCase() ??
              '');
      final int stallBudget = hlsShaped && !_everPlayed
          ? 45
          : mlbdFsl && !_everPlayed
              ? 30
          : (!_everPlayed || (curStatus != null && curStatus != 2))
              ? 13
              : 25;
      if (err.isEmpty &&
          (_buffering || neverStarted) &&
          _wantPlay &&
          !_lifecyclePaused &&
          !_covered &&
          _error.isEmpty &&
          _posMs == _lastPosMs &&
          !bufferGrowing) {
        if (++_stallTicks >= stallBudget) {
          _stallTicks = 0;
          _onStreamError('PLAYER STUCK no picture for '
              '${(stallBudget * 0.4).round()}s on '
              '${_current?.siteName ?? ''}');
        }
      } else {
        _stallTicks = 0;
      }
      // Absolute no-frame budget (~12 s): a drip-feeding CDN kept
      // bufferedMs growing, reset the stall watchdog every poll,
      // and sat black/buffering forever with no auto-next (Pordax
      // Ullu/Chill). Buffer growth is not a picture.
      // HLS masters can be generated on first fetch (MLBD
      // mlbd-hls master measured 15.3 s live 2026-12-27, then
      // warm): 12 s abandoned it just before the first frame.
      // HLS-shaped rows get ~18 s, everything else keeps 12 s.
      final String curLower = _current?.url.toLowerCase() ?? '';
      final int noFrameBudget =
          (curLower.contains('.m3u8') ||
                  curLower.contains('/range/') ||
                  curLower.contains('mlbd-hls'))
              ? 45
              : 30;
      if (err.isEmpty &&
          neverStarted &&
          _wantPlay &&
          !_lifecyclePaused &&
          !_covered &&
          _error.isEmpty) {
        if (++_noFrameTicks >= noFrameBudget) {
          _noFrameTicks = 0;
          _onStreamError('PLAYER STUCK no first frame for '
              '${(noFrameBudget * 0.4).round()}s on '
              '${_current?.siteName ?? ''}');
        }
      } else {
        _noFrameTicks = 0;
      }
      // Black video: playing, position past 3 s, not buffering,
      // yet no video frame size ever reported — the chosen track
      // is a codec this phone cannot decode (audio-only black
      // screen, no ExoPlayer error). ~4 s then auto-next server.
      final videoW = st['videoWidth'];
      final videoH = st['videoHeight'];
      if (videoH is num && videoH.toInt() > 0) {
        _videoH = videoH.toInt();
        _videoForUrl = _current?.url ?? '';
      }
      if (videoW is num && videoW.toInt() > 0) _videoW = videoW.toInt();
      // Real file duration -> detail (problem 43), once per stream.
      final String curUrl = _current?.url ?? '';
      if (_durMs > 0 &&
          curUrl.isNotEmpty &&
          _durReportedFor != curUrl &&
          widget.onDurationKnown != null) {
        _durReportedFor = curUrl;
        widget.onDurationKnown!((_durMs / 60000).round());
      }
      if (err.isEmpty &&
          _playing &&
          !_buffering &&
          _wantPlay &&
          !_covered &&
          _error.isEmpty &&
          _durMs > 0 &&
          _posMs > 3000 &&
          videoW is num &&
          videoW.toInt() <= 0) {
        if (++_blackTicks >= 10) {
          _blackTicks = 0;
          _onStreamError('PLAYER BLACK audio only, no video '
              'frame on ${_current?.siteName ?? ''}');
        }
      } else {
        _blackTicks = 0;
      }
      _lastPosMs = _posMs;
    } catch (_) {
      // View disposed mid-poll (switch / back).
    }
  }

  /// Last-resort API embed (VidLink/AnimeSalt): direct rows
  /// all failed but an untried embed remains. Open it in-app
  /// (hidden sniff hands the stream to Onair's player, same
  /// as a manual Source tap) instead of declaring failure
  /// with a valid source untried (Fights/Hometown
  /// 2026-12-30). Once per embed identity; if the sniff
  /// produces no playback in 25s, honest error + report.
  bool _maybeAutoEmbed() {
    if (!widget.allowEmbedBrowser) return false;
    final int i = _variants.indexWhere((MiniVariant v) =>
        v.embed &&
        !v.loading &&
        !_failed.contains(v.url) &&
        !_embedTried.contains(_variantKey(v)));
    if (i < 0 || !mounted) return false;
    final MiniVariant v = _variants[i];
    _embedTried.add(_variantKey(v));
    _beginTrace(v);
    setState(() {
      _buffering = true;
      _error = '';
      _wantPlay = true;
    });
    browse(v.url, hideBar: true, returnToCaller: true, autoPlay: true);
    Future<void>.delayed(const Duration(seconds: 25), () {
      if (!mounted || _everPlayed || _playing || _error.isNotEmpty) return;
      if (_variants.any((MiniVariant x) =>
          !x.loading && !x.embed && !_failed.contains(x.url))) {
        return;
      }
      _failed.add(v.url);
      _traceAdd('PLAYER STUCK embed sniff no stream');
      _traceAdd('GIVE UP this website');
      _finishTrace('PLAYER STUCK embed sniff no stream');
      if (_maybeAutoEmbed()) return;
      setState(() {
        _buffering = false;
        _error = tr('This video could not be played. Try another source.');
      });
      if (!_reportShown) {
        _reportShown = true;
        Future<void>.delayed(const Duration(milliseconds: 500), () {
          if (mounted && _error.isNotEmpty) _showReport();
        });
      }
    });
    return true;
  }

  /// A dead server silently moves to the next one in the queue
  /// (old auto-next); only when every server failed does the page
  /// say so, with Retry re-running the background resolve.
  void _onStreamError([String reason = 'PLAYER ERROR']) {
    final cur = _current;
    if (cur == null) return;
    _traceAdd(reason);
    _traceAdd('GIVE UP this website');
    _finishTrace(reason);
    _failed.add(cur.url);
    // Next = best remaining, not merely next in line: a proven
    // green server anywhere in the queue beats another yellow
    // (yellow-after-yellow was the START-255 black loop), then
    // yellow/checking, then red/Show rows. Queue order (best
    // first) is kept inside each tier.
    var next = -1;
    // Single-site queue (western ladder / xMovies SR3>SR4>SR5):
    // queue order IS the intended order (highest rung first,
    // descending auto-next). Tier-jumping to a green lower
    // rung skipped untried higher rungs / SR4 entirely.
    final bool singleSite = cur.status != null &&
        _variants.every((MiniVariant v) =>
            v.loading ||
            _failed.contains(v.url) ||
            v.siteName.toLowerCase() ==
                cur.siteName.toLowerCase());
    if (singleSite) {
      for (var step = 1; step <= _variants.length; step++) {
        final i = (_index + step) % _variants.length;
        if (!_variants[i].loading &&
            !_variants[i].embed &&
            !_failed.contains(_variants[i].url)) {
          next = i;
          break;
        }
      }
    }
    for (final int tier in const <int>[2, -1, 1, 0]) {
      if (next >= 0) break;
      for (var step = 1; step <= _variants.length; step++) {
        final i = (_index + step) % _variants.length;
        final v = _variants[i];
        if (v.loading || v.embed || _failed.contains(v.url)) continue;
        final int s = v.status ?? -1;
        if (tier == -1 ? (s == -1 || v.status == null) : s == tier) {
          next = i;
          break;
        }
      }
      if (next >= 0) break;
    }
    if (next >= 0) {
      _switchTo(next);
    } else if (_variants.any((MiniVariant v) => v.loading)) {
      // A website is still checking (Rtally 'checking…' in
      // Sources tried): final failure must not show while a
      // valid source is unresolved. The live feed seats it
      // (merge auto-plays) or final-clears to honest error.
      setState(() {
        _buffering = true;
        _error = '';
      });
    } else if (_maybeAutoEmbed()) {
      // Untried VidLink/AnimeSalt embed opened in-app.
    } else if (_seatedFromCache &&
        !_cacheRetryDone &&
        widget.loadEpisode != null &&
        !_loading) {
      // Remembered links died in the cache (signed URL
      // expiry): evict and re-resolve this episode fresh
      // once, silently — never a wrong episode, never a
      // dead remembered queue left on screen.
      _cacheRetryDone = true;
      _seatedFromCache = false;
      _epCache.remove(_epKey(_season, _episode));
      _pickEpisode(_season, _episode, keepPosition: true);
    } else if (!_autoRefreshed &&
        (widget.refreshVariants != null ||
            widget.loadVariants != null ||
            widget.variantUpdates != null) &&
        !_loading) {
      // Every snapshot server failed: re-resolve fresh streams
      // once (expired signed URLs) and keep waiting on the live
      // feed instead of ending the page while the detail race
      // may still prove a green server.
      _autoRefreshed = true;
      setState(() {
        _buffering = true;
        _error = '';
      });
      _load(refresh: true);
    } else if (mounted) {
      // ALL sources tried and failed (old ppAuto exhausted):
      // old toast text on the player, then the old Play Now
      // report box after 500 ms (old setTimeout 500).
      setState(() {
        _buffering = false;
        _error = tr(
            'This video could not be played. Try another source.');
      });
      if (!_reportShown) {
        _reportShown = true;
        Future<void>.delayed(const Duration(milliseconds: 500),
            () {
          if (mounted && _error.isNotEmpty) _showReport();
        });
      }
    }
  }

  // ---- Old Play Now report (BrowserOverlay.PlayTrace +
  // MainActivity.showFlowReport + index ppRepTxt), ported
  // line for line where Flutter has the same evidence. The
  // hidden-browser step events have no Flutter equivalent;
  // the trace records the player events Flutter really sees
  // (START / play / PLAYER ERROR / PLAYER STUCK / PLAYER
  // BLACK / GIVE UP this website), never invented steps.
  void _beginTrace(MiniVariant? v) {
    // A spinner row is never a tried source in the report.
    if (v == null || v.loading || v.url == _traceUrl) return;
    if (_trace.isNotEmpty) {
      _finishTrace('(এই সাইটের শেষ অবস্থা আলাদা করে ধরা '
          'পড়েনি — পরের সাইট শুরু হয়েছে; নিচের ধাপগুলো দেখুন)');
    }
    _traceUrl = v.url;
    _traceHead = '${v.siteName} | ${v.label} | '
        '${v.url.split('?').first}';
    _traceT0 = DateTime.now();
    _playTraced = false;
    _traceAdd('START');
  }

  void _traceAdd(String msg) {
    if (_traceUrl.isEmpty || _trace.length > 6000) return;
    final int ms = DateTime.now().difference(_traceT0).inMilliseconds;
    if (ms < 0 || ms > 1800000) return;
    final int d = ms ~/ 100;
    _trace.writeln('+${d ~/ 10}.${d % 10}s '
        '${msg.length > 160 ? msg.substring(0, 160) : msg}');
  }

  void _finishTrace(String summary) {
    if (_trace.isEmpty) return;
    final List<String> lines = _trace
        .toString()
        .split('\n')
        .where((String l) => l.trim().isNotEmpty)
        .toList();
    final List<String> msgs = <String>[
      for (final String l in lines)
        l.contains('s ') ? l.substring(l.indexOf('s ') + 2) : l,
    ];
    final StringBuffer t = StringBuffer()
      ..writeln('██ ওয়েবসাইট #${_siteReports.length + 1}   '
          '$_traceHead   (সেশন #$_reportSession)')
      ..writeln('সারাংশ: ${summary.replaceAll('\n', '\n          ')}')
      ..writeln()
      ..writeln('কী সমস্যা হয়েছে:');
    final List<String> d = _diagnose(msgs, lines);
    for (int k = 0; k < d.length; k++) {
      t.writeln('${k == 0 ? ' ★ ' : ' • '}${d[k]}');
    }
    t
      ..writeln()
      ..writeln('ধাপে ধাপে ঘটনা (সময় অনুযায়ী):')
      ..write(_trace)
      ..writeln();
    // Old PlayTrace.all: newest website first, 60000 cap.
    _siteReports.insert(0, t.toString());
    int total = _siteReports.fold(0, (int a, String e) => a + e.length);
    while (total > 60000 && _siteReports.length > 1) {
      total -= _siteReports.removeLast().length;
    }
    _trace.clear();
    _traceUrl = '';
  }

  /// Old PlayTrace.diagnose, same sentences for the events
  /// Flutter records; PLAYER BLACK is the one addition (the
  /// old player had no black-video watchdog to report).
  List<String> _diagnose(List<String> ms, List<String> lines) {
    final List<String> out = <String>[];
    String? first(String p) {
      for (final String m in ms) {
        if (m.startsWith(p)) return m;
      }
      return null;
    }

    final String? pErr = first('PLAYER ERROR');
    final String? pStuck = first('PLAYER STUCK');
    final String? pBlack = first('PLAYER BLACK');
    final bool played = ms.any((String m) => m.startsWith('play '));
    if (pErr != null) {
      out.add('ভিডিও লিংক পাওয়া গেছে, কিন্তু প্লেয়ার চালাতে '
          'পারেনি: ${pErr.substring(13)} → সার্ভার লিংক ব্লক '
          'করছে (403) বা লিংক মেয়াদ শেষ।');
    }
    if (pStuck != null) {
      out.add('ভিডিও লিংক প্লেয়ারে গেছে, কিন্তু চালু হয়নি: '
          '${pStuck.substring(13)}');
    }
    if (pBlack != null) {
      out.add('শুধু শব্দ এসেছে, ছবি আসেনি (codec এই ফোনে '
          'চলে না): ${pBlack.substring(13)}');
    }
    if (played && pErr == null && pStuck == null && pBlack == null) {
      out.add('ভিডিও চলছিল, তারপর থেমে গেছে।');
    }
    if (out.isEmpty) {
      out.add('স্পষ্ট কোনো ব্যর্থতার চিহ্ন নেই: কাজ চলতে চলতে '
          'সময় শেষ হয়ে গেছে।');
    }
    final String last = lines.isEmpty
        ? '0'
        : lines.last.split('s ').first.replaceAll('+', '');
    out.add('মোট সময়: প্রায় $last সেকেন্ড পর্যন্ত কাজ চলেছে।');
    return out;
  }

  /// Old ppRepTxt0: attempts/time + every source with its
  /// FAILED / not tried state and best marker.
  String _reportText() {
    final int secs =
        DateTime.now().difference(_reportT0).inSeconds;
    final int attempts = _failed.isEmpty ? 1 : _failed.length;
    final List<MiniReportSource> extra =
        widget.reportSources?.call() ?? const <MiniReportSource>[];
    final List<String> rows;
    if (extra.isNotEmpty) {
      rows = <String>[
        for (final MiniReportSource e in extra)
          '- ${e.name} | '
              '${e.title.length > 60 ? e.title.substring(0, 60) : e.title} | '
              '${e.url.split('?').first} | '
              '${e.failed || _failed.contains(e.streamUrl) || _failed.contains(e.url) || _variants.any((MiniVariant v) => v.siteName == e.name && _failed.contains(v.url)) ? 'FAILED' : 'not tried'}'
              '${e.best ? ' | best' : ''}',
      ];
    } else {
      rows = <String>[
        for (int i = 0; i < _variants.length; i++)
          if (!_variants[i].loading)
            '- ${_variants[i].siteName} | '
              '${_variants[i].label.length > 60 ? _variants[i].label.substring(0, 60) : _variants[i].label} | '
              '${_variants[i].url.split('?').first} | '
              '${_failed.contains(_variants[i].url) ? 'FAILED' : 'not tried'}'
              '${i == 0 ? ' | best' : ''}',
      ];
    }
    return 'Attempts: $attempts | time: ${secs}s\n'
        'SOURCES:\n${rows.join('\n')}';
  }

  /// Old showFlowReport box: near-full-screen dark dialog,
  /// "Play Now রিপোর্ট — <first source>", Android line,
  /// selectable report text, Copy / Clear / Close row.
  void _showReport() {
    if (_reportOpen || !mounted) return;
    if (_trace.isNotEmpty) {
      _finishTrace('(এই সাইটটা চলার সময়েই সময় শেষ হয়েছে)');
    }
    final MiniVariant? firstReal = _variants
        .where((MiniVariant v) => !v.loading)
        .firstOrNull;
    final String firstUrl = firstReal == null
        ? widget.title
        : firstReal.url.replaceFirst(RegExp(r'^[^:]+://'), '');
    final String head = 'Play Now রিপোর্ট — '
        '${firstUrl.length > 70 ? firstUrl.substring(0, 70) : firstUrl}';
    String body = '${_reportText()}\n\n${_siteReports.join()}';
    final String txt = '${Platform.operatingSystemVersion}\n\n$body';
    _reportOpen = true;
    showGlassDialog<void>(
      context: context,
      builder: (BuildContext ctx) => StatefulBuilder(
        builder: (BuildContext ctx, StateSetter setDlg) {
          String shown = txt;
          // Clear empties the box only (old Clear); the
          // closure keeps that state across rebuilds via body.
          if (body.isEmpty) shown = '';
          return Dialog(
            insetPadding: EdgeInsets.zero,
            backgroundColor: const Color(0xFF0B0C10),
            child: SizedBox(
              width: double.infinity,
              height: MediaQuery.sizeOf(ctx).height * 0.92,
              child: Column(children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(head,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                            fontWeight: FontWeight.bold)),
                  ),
                ),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: SelectableText(shown,
                          style: const TextStyle(
                              color: Color(0xFFE6E8EE),
                              fontSize: 12.5,
                              height: 1.15)),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 6, 8, 10),
                  child: Row(children: <Widget>[
                    Expanded(
                      child: TextButton(
                        onPressed: () async {
                          await Clipboard.setData(
                              ClipboardData(text: shown));
                          if (ctx.mounted) {
                            ScaffoldMessenger.of(ctx)
                              ..hideCurrentSnackBar()
                              ..showSnackBar(const SnackBar(
                                  content: Text('Copied')));
                          }
                        },
                        child: const Text('Copy'),
                      ),
                    ),
                    Expanded(
                      child: TextButton(
                        onPressed: () => setDlg(() {
                          body = '';
                          _siteReports.clear();
                        }),
                        child: const Text('Clear'),
                      ),
                    ),
                    Expanded(
                      child: TextButton(
                        onPressed: () => Navigator.of(ctx).pop(),
                        child: const Text('Close'),
                      ),
                    ),
                  ]),
                ),
              ]),
            ),
          );
        },
      ),
    ).whenComplete(() => _reportOpen = false);
  }

  void _armHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(milliseconds: 3200), () {
      if (mounted && _playing && !_menu) setState(() => _controls = false);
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

  void _toggleMute() {
    setState(() => _muted = !_muted);
    _send('setMuted', {'muted': _muted});
    _showControls();
  }

  void _setSpeed(double speed) {
    setState(() => _speed = speed);
    _send('setSpeed', {'speed': speed});
  }

  /// Nearest standard height, e.g. 1072 -> 1080 (0 = unknown).
  static int _qSnap(int h) {
    if (h <= 0) return 0;
    var best = 2160;
    var diff = 1 << 30;
    for (final t in const [2160, 1440, 1080, 720, 480, 360, 240]) {
      final d = (h - t).abs();
      if (d < diff) {
        diff = d;
        best = t;
      }
    }
    return diff <= (best * .18 > 60 ? best * .18 : 60) ? best : h;
  }

  /// Quality class from BOTH decoded dimensions. Height alone
  /// demoted cropped 1080p films: Evil Hunter's 1920x816 file
  /// snapped to 720P in the bar and '720P (actual)' ticked in
  /// the Quality menu while the 1080p source played (phone
  /// 2026-12-26, fullscreen info proved 1920x816). Width class
  /// (1920->1080, 1280->720) wins when it is higher; portrait
  /// video keeps the height class.
  static int _qSnapWH(int w, int h) {
    var byW = 0;
    if (w >= 3000) {
      byW = 2160;
    } else if (w >= 2200) {
      byW = 1440;
    } else if (w >= 1700) {
      byW = 1080;
    } else if (w >= 1100) {
      byW = 720;
    } else if (w >= 700) {
      byW = 480;
    } else if (w >= 560) {
      byW = 360;
    } else if (w >= 400) {
      byW = 240;
    }
    final byH = _qSnap(h);
    return byW > byH ? byW : byH;
  }

  /// Old ppQLabel: nearest standard height, e.g. 1072 -> 1080P.
  static String _qLabel(int h) => h <= 0 ? '' : '${_qSnap(h)}P';

  /// Best queue index matching [test]: current site first, then
  /// unfailed in queue order (position preserved by _switchTo).
  int _bestMatch(bool Function(MiniVariant) test) {
    var fallback = -1;
    for (var i = 0; i < _variants.length; i++) {
      final v = _variants[i];
      if (v.loading || !test(v) || _failed.contains(v.url)) continue;
      if (v.siteName == _current?.siteName) return i;
      if (fallback < 0) fallback = i;
    }
    return fallback;
  }

  static const _green = Color(0xFF7ED6A0);

  Future<void> _loadTracks() async {
    try {
      final t = await _viewCh?.invokeMethod<Map<dynamic, dynamic>>('tracks');
      if (mounted && t != null) setState(() => _tracks = t);
    } catch (_) {}
  }

  List<Map<dynamic, dynamic>> _trackList(String key) => [
        for (final t in (_tracks[key] as List<dynamic>? ?? const []))
          t as Map<dynamic, dynamic>
      ];

  void _gearMenu() {
    setState(() {
      _menu = !_menu;
      _tab = '';
      _menuDir = 1;
      _controls = true;
    });
    if (_menu) {
      _hideTimer?.cancel();
      _loadTracks();
    } else {
      _armHide();
    }
  }

  void _closeMenu() {
    setState(() => _menu = false);
    _armHide();
  }

  Future<void> _selectTrack(int type, [Map<dynamic, dynamic>? t]) async {
    _closeMenu();
    await _send('selectTrack', {
      'type': type,
      'group': t?['group'] ?? -1,
      'track': t?['track'] ?? -1,
    });
  }

  /// Fetch + parse one external SRT/VTT track; cues render in the
  /// overlay synced to the polled position. Failure keeps the
  /// honest Off state, never a claimed-but-absent subtitle.
  Future<void> _loadCues(MiniSub ms) async {
    // A fetch started before the user picked Off (or another
    // track) must not land over that pick when it completes.
    if (_subTouched && _sub != ms.label) return;
    if (_cueUrl == ms.url && _cues.isNotEmpty) {
      setState(() => _sub = ms.label);
      return;
    }
    // Caption files can be referer/cookie-gated exactly like
    // the stream (GetAV, Ruposh 2027-01-02): native jar fetch
    // first (WebView UA + CookieManager cookies + the
    // variant's embed Referer), plain client with UA/Referer
    // headers as fallback. The old cookieless headerless fetch
    // 403'd gated tracks while the stream played.
    final String referer = _current?.referer ?? '';
    String body = '';
    void fail() {
      // Fetch/parse failure is honest Off, never a ticked
      // label with no cues under it.
      if (mounted && _sub == ms.label && _cueUrl != ms.url) {
        setState(() => _sub = 'Off');
      }
    }
    try {
      final Map<dynamic, dynamic>? native = await nativeHttpText(
              ms.url,
              referer: referer,
              timeoutSec: 8)
          .timeout(const Duration(seconds: 9), onTimeout: () => null);
      final int status = (native?['status'] as num?)?.toInt() ?? 0;
      if (status >= 200 && status < 300) {
        body = '${native?['body'] ?? ''}';
      }
    } catch (_) {
      body = '';
    }
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      // A native body that does not actually parse to cues
      // (error HTML with 200, even one containing '-->' in an
      // HTML comment) must not short-circuit the plain
      // fallback (BUG-7, R3): gate on cue-parse success, not
      // on a substring.
      if (_parseCues(body).isEmpty) {
        final req = await client
            .getUrl(Uri.parse(ms.url))
            .timeout(const Duration(seconds: 10));
        req.headers.set('User-Agent',
            'Mozilla/5.0 (Linux; Android 13; RMX3363) '
            'AppleWebKit/537.36 (KHTML, like Gecko) '
            'Chrome/124.0 Mobile Safari/537.36');
        if (referer.isNotEmpty) {
          req.headers.set('Referer', referer);
        }
        final res =
            await req.close().timeout(const Duration(seconds: 10));
        if (res.statusCode != 200) {
          fail();
          return;
        }
        final List<int> bytes = <int>[];
        await for (final List<int> chunk
            in res.timeout(const Duration(seconds: 10))) {
          bytes.addAll(chunk);
          if (bytes.length > 2 * 1024 * 1024) break;
        }
        body = utf8.decode(bytes, allowMalformed: true);
      }
      final List<(int, int, String)> cues = _parseCues(body);
      // Stale-fetch guard: the user may have switched server or
      // episode while this track downloaded; cues for a variant
      // no longer current must not render over the new video.
      if (!mounted) return;
      if (cues.isEmpty) {
        fail();
        return;
      }
      if (_subTouched && _sub != ms.label) return;
      if (!(_current?.subs.any((MiniSub x) => x.url == ms.url) ??
          false)) {
        return;
      }
      setState(() {
        _cues = cues;
        _cueUrl = ms.url;
        _sub = ms.label;
      });
    } catch (_) {
      // Subtitle fetch failed: honest Off, playback untouched.
      fail();
    } finally {
      client.close(force: true);
    }
  }

  static List<(int, int, String)> _parseCues(String body) {
    int stamp(String t) {
      // HH:MM:SS and standard WebVTT MM:SS both parse (BUG-4).
      final RegExpMatch? m = RegExp(
              r'(?:(\d+):)?(\d{1,2}):(\d{2})[,.](\d{1,3})')
          .firstMatch(t);
      if (m == null) return -1;
      return (((int.tryParse(m.group(1) ?? '') ?? 0) * 60 +
                      int.parse(m.group(2)!)) *
                  60 +
              int.parse(m.group(3)!)) *
              1000 +
          int.parse(m.group(4)!.padRight(3, '0'));
    }

    final List<(int, int, String)> out = <(int, int, String)>[];
    for (final String block in body.replaceAll('\r', '').split('\n\n')) {
      final List<String> lines = block.split('\n');
      final int ti = lines.indexWhere((String l) => l.contains('-->'));
      if (ti < 0) continue;
      final List<String> span = lines[ti].split('-->');
      if (span.length < 2) continue;
      final int a = stamp(span[0]);
      final int b = stamp(span[1]);
      final String text = lines
          .sublist(ti + 1)
          .join('\n')
          .replaceAll(RegExp(r'<[^>]+>'), '')
          .trim();
      if (a >= 0 && b > a && text.isNotEmpty) out.add((a, b, text));
    }
    return out;
  }

  String get _cueNow {
    if (_sub == 'Off' || _cues.isEmpty) return '';
    for (final (int, int, String) c in _cues) {
      if (_posMs >= c.$1 && _posMs <= c.$2) return c.$3;
      if (c.$1 > _posMs) break;
    }
    return '';
  }

  /// Old app subtitle search (sbd dialog, exact copy): glass
  /// sheet, back + search box + Search/Auto/Download, language
  /// chips, checkbox results, multi-select then Download.
  /// Sources: OpenSubtitles + Subdl + SubtitleCat (native),
  /// then subtitle DB via Worker /subs when native is empty.
  Future<void> _searchSubs() async {
    _closeMenu();
    final String _javTitle = _decodeHtml(widget.title);
    final RegExpMatch? _javRaw =
        RegExp(r'^\s*[\[(]?\s*FC2[-_ ]?PPV[-_ ]?(\d{5,8})',
                    caseSensitive: false)
                .firstMatch(_javTitle) ??
            RegExp(r'^\s*[\[(]?\s*([A-Za-z]{2,7})[-_](\d{2,6})\b')
                .firstMatch(_javTitle) ??
            RegExp(r'^\s*[\[(]?\s*([A-Za-z]{2,7}) (\d{3})\b')
                .firstMatch(_javTitle) ??
            RegExp(r'\[([A-Za-z]{2,7})[-_ ](\d{2,6})\]')
                .firstMatch(_javTitle);
    const _javStop = {
      'HD', 'SD', 'FHD', 'UHD', 'HDR', 'WEB', 'DL', 'EP', 'SRT',
      'MP4', 'MKV', 'AAC', 'HEVC', 'FAST', 'EPISODE', 'SEASON',
      'PART', 'CHAPTER', 'MOVIE', 'IT', 'THE', 'AND', 'VOL',
      'VOLUME', 'DISC', 'DVD', 'BLURAY', 'TRAILER', 'TEASER',
    };
    final bool _javBad = _javRaw != null &&
        _javRaw.groupCount > 1 &&
        (_javStop.contains(_javRaw.group(1)!.toUpperCase()) ||
            (_javRaw.group(2)!.length == 4 &&
                int.parse(_javRaw.group(2)!) >= 1900 &&
                int.parse(_javRaw.group(2)!) <= 2099));
    final RegExpMatch? _javM = _javBad ? null : _javRaw;
    final String? _javCode = _javM == null
        ? null
        : (_javM.groupCount == 1
            ? 'FC2PPV-${_javM.group(1)}'
            : '${_javM.group(1)!.toUpperCase()}-${_javM.group(2)}');
    final input = TextEditingController(text: _javCode ?? _javTitle);
    const langs = <(String, String)>[
      ('en', 'English'), ('bn', 'Bangla'), ('ja', 'Japanese'),
      ('hi', 'Hindi'), ('ar', 'Arabic'), ('es', 'Spanish'),
      ('fr', 'French'), ('de', 'German'), ('tr', 'Turkish'),
      ('ru', 'Russian'),
    ];
    var lang = 'en';
    var busy = false;
    var results = <String>[];
    // Worker /subs result urls, parallel to [results] when the
    // native search found nothing (empty = native results).
    var workerSubUrls = <String>[];
    final sel = <int>{};
    var msg = '';

    Widget pill(String text, bool primary, VoidCallback? onTap) =>
        Material(
          color: primary
              ? Colors.white
              : Colors.white.withValues(alpha: .10),
          borderRadius: BorderRadius.circular(20),
          child: InkWell(
            borderRadius: BorderRadius.circular(20),
            onTap: onTap,
            child: Container(
              height: 42,
              alignment: Alignment.center,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(20),
                border: Border.all(
                    color: Colors.white.withValues(alpha: .35)),
              ),
              child: Text(text,
                  style: TextStyle(
                      color: primary ? const Color(0xFF121216) : Colors.white,
                      fontWeight:
                          primary ? FontWeight.w700 : FontWeight.w400)),
            ),
          ),
        );

    await showGlassDialog<void>(
      context: context,
      builder: (d) => StatefulBuilder(
        builder: (d, set) {
          Future<void> download(bool auto) async {
            if (busy || sel.isEmpty) return;
            final idx = sel.toList()..sort();
            set(() {
              busy = true;
              msg = 'Downloading 1 of ${idx.length}…';
            });
            if (workerSubUrls.isNotEmpty) {
              // Worker subtitle DB row: fetch the SRT the Worker
              // proxied (gunzipped server-side) and seat its cues
              // in the same overlay external tracks use.
              final String subUrl = workerSubUrls[idx.first];
              final HttpClient subClient = HttpClient()
                ..connectionTimeout = const Duration(seconds: 8);
              try {
                final req = await subClient
                    .getUrl(Uri.parse(subUrl))
                    .timeout(const Duration(seconds: 12));
                final res =
                    await req.close().timeout(const Duration(seconds: 12));
                if (res.statusCode == 200) {
                  final List<int> bytes = <int>[];
                  await for (final List<int> chunk
                      in res.timeout(const Duration(seconds: 12))) {
                    bytes.addAll(chunk);
                    if (bytes.length > 2 * 1024 * 1024) break;
                  }
                  final cues = _parseCues(
                      utf8.decode(bytes, allowMalformed: true));
                  if (mounted && cues.isNotEmpty) {
                    setState(() {
                      _cues = cues;
                      _cueUrl = subUrl;
                      _subTouched = true;
                      _sub = 'On';
                    });
                  }
                }
              } catch (_) {
                // Download failed: honest Off, playback untouched.
              } finally {
                subClient.close(force: true);
              }
            } else {
              await _send('subPickList', {'indices': idx});
            }
            if (!mounted) return;
            setState(() {
              _subTouched = true;
              _sub = 'On';
            });
            set(() {
              busy = false;
              sel.clear();
              msg = idx.length > 1
                  ? 'Loaded the first of ${idx.length} selected. Choose it in the CC menu.'
                  : 'Loaded 1. Choose it in the CC menu.';
            });
            if (auto && d.mounted) Navigator.pop(d);
          }

          Future<void> go(bool auto) async {
            if (busy) return;
            final q = input.text.trim();
            if (q.isEmpty) {
              set(() => msg = 'Type a movie or series name');
              return;
            }
            set(() {
              busy = true;
              results = <String>[];
              sel.clear();
              msg = 'Searching…';
            });
            List<String>? list;
            try {
              list = await _viewCh?.invokeListMethod<String>(
                  'subSearch', {'query': q, 'lang': lang});
            } catch (_) {}
            if (list == null || list.isEmpty) {
              // Subtitle DB backup: Worker /subs (OpenSubtitles
              // by name; keyless DBs server-side, no key in app).
              try {
                final HttpClient subClient = HttpClient()
                  ..connectionTimeout = const Duration(seconds: 8);
                try {
                  final req = await subClient
                      .getUrl(Uri.parse(
                          'https://onair-ai.tausif01729.workers.dev'
                          '/subs?q=${Uri.encodeQueryComponent(q)}'
                          '&lang=$lang'))
                      .timeout(const Duration(seconds: 12));
                  final res = await req
                      .close()
                      .timeout(const Duration(seconds: 12));
                  if (res.statusCode == 200) {
                    final body = await res
                        .transform(utf8.decoder)
                        .join()
                        .timeout(const Duration(seconds: 12));
                    final j = jsonDecode(body);
                    final rows = j is Map ? j['results'] : null;
                    if (rows is List && rows.isNotEmpty) {
                      final titles = <String>[];
                      final urls = <String>[];
                      for (final r in rows) {
                        if (r is Map &&
                            '${r['url'] ?? ''}'.startsWith('http')) {
                          titles.add('${r['title'] ?? 'Subtitle'}');
                          urls.add('${r['url']}');
                        }
                      }
                      if (titles.isNotEmpty) {
                        list = titles;
                        workerSubUrls = urls;
                      }
                    }
                  }
                } finally {
                  subClient.close(force: true);
                }
              } catch (_) {}
            }
            if ((list == null || list.isEmpty) && lang != 'en') {
              try {
                final en = await _viewCh?.invokeListMethod<String>(
                    'subSearch', {'query': q, 'lang': 'en'});
                if (en != null && en.isNotEmpty) {
                  list = en;
                  msg =
                      'English results (none found in the chosen language)';
                }
              } catch (_) {}
            }
            if (!d.mounted) return;
            set(() {
              busy = false;
              results = list ?? const <String>[];
              if (results.isEmpty) {
                msg = 'Nothing found. Try a shorter name.';
              } else if (!msg.startsWith('English results')) {
                msg = 'Tap results to select them, then press Download.';
              }
            });
            if (auto && results.isNotEmpty) {
              sel
                ..clear()
                ..add(0);
              await download(true);
            }
          }

          // Old app: opening with a name searches straight away.
          if (results.isEmpty && !busy && msg.isEmpty &&
              input.text.trim().isNotEmpty) {
            WidgetsBinding.instance
                .addPostFrameCallback((_) => go(false));
          }
          final size = MediaQuery.of(d).size;
          return Dialog(
            backgroundColor: Colors.transparent,
            insetPadding: const EdgeInsets.all(8),
            child: Container(
              width: size.width * .96 > 680 ? 680 : size.width * .96,
              height: size.height * .92,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0xB3423A46), Color(0xB316121A)],
                ),
                borderRadius: BorderRadius.circular(26),
                border: Border.all(
                    color: Colors.white.withValues(alpha: .39)),
              ),
              child: Column(children: [
                Row(children: [
                  Expanded(
                    child: TextField(
                      controller: input,
                      style: const TextStyle(color: Colors.white),
                      decoration: InputDecoration(
                        hintText: _javCode != null
                            ? 'JAV code'
                            : 'Movie or series name',
                        hintStyle: TextStyle(
                            color: Colors.white.withValues(alpha: .59)),
                        filled: true,
                        fillColor: Colors.white.withValues(alpha: .10),
                        contentPadding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        suffixIcon: VoiceMicButton(
                            controller: input,
                            mode: VoiceMode.search,
                            size: 34,
                            iconSize: 19,
                            onSearch: (_) => go(false)),
                        border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(20),
                            borderSide: BorderSide(
                                color:
                                    Colors.white.withValues(alpha: .35))),
                        enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(20),
                            borderSide: BorderSide(
                                color:
                                    Colors.white.withValues(alpha: .35))),
                      ),
                      onSubmitted: (_) => go(false),
                    ),
                  ),
                  const SizedBox(width: 8),
                  pill('Search', true, () => go(false)),
                ]),
                const SizedBox(height: 8),
                Row(children: [
                  Expanded(
                    child: pill('Auto', true, () {
                      if (results.isEmpty) {
                        go(true);
                      } else {
                        sel
                          ..clear()
                          ..add(0);
                        download(true);
                      }
                    }),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Opacity(
                      opacity: sel.isEmpty || busy ? .4 : 1,
                      child: pill(
                          sel.isEmpty
                              ? 'Download'
                              : 'Download (${sel.length})',
                          true,
                          sel.isEmpty || busy
                              ? null
                              : () => download(false)),
                    ),
                  ),
                ]),
                const SizedBox(height: 8),
                SizedBox(
                  height: 36,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    children: [
                      for (final (code, name) in langs)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: pill(name, code == lang,
                              () => set(() => lang = code)),
                        ),
                    ],
                  ),
                ),
                if (msg.isNotEmpty)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(4, 6, 4, 2),
                      child: Text(msg,
                          style: TextStyle(
                              fontSize: 12.5,
                              color:
                                  Colors.white.withValues(alpha: .75))),
                    ),
                  ),
                Expanded(
                  child: ListView.builder(
                    itemCount: results.length,
                    itemBuilder: (_, i) {
                      final parts = results[i].split('\n');
                      final on = sel.contains(i);
                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 3),
                        child: Material(
                          color: on
                              ? Colors.white
                              : Colors.white.withValues(alpha: .10),
                          borderRadius: BorderRadius.circular(18),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(18),
                            onTap: busy
                                ? null
                                : () => set(() {
                                      if (on) {
                                        sel.remove(i);
                                      } else {
                                        sel.add(i);
                                      }
                                    }),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 12, vertical: 8),
                              child: Row(children: [
                                SizedBox(
                                  width: 34,
                                  child: Text(on ? '☑' : '☐',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                          fontSize: 20,
                                          color: on
                                              ? const Color(0xFF121216)
                                              : Colors.white)),
                                ),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(parts.first,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                              fontWeight: FontWeight.w700,
                                              color: on
                                                  ? const Color(0xFF121216)
                                                  : Colors.white)),
                                      Text(
                                          '${i == 0 && results.length > 1 ? '★ ' : ''}${parts.length > 1 ? parts[1] : ''}',
                                          style: TextStyle(
                                              fontSize: 11,
                                              color: (on
                                                      ? const Color(
                                                          0xFF121216)
                                                      : Colors.white)
                                                  .withValues(alpha: .65))),
                                    ],
                                  ),
                                ),
                              ]),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ]),
            ),
          );
        },
      ),
    );
  }

  /// Lite-green U badge (same colour/size as adult.dart UBadge):
  /// proven uncensored only, before the server name.
  Widget _uBadge() => Container(
        margin: const EdgeInsets.only(right: 6),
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

  /// Display name for a server row: a real server name stays;
  /// an unnamed/generic row ('', 'SERVER') becomes Server 1,
  /// Server 2... in list order (Ruposh 2026-12-25), never a
  /// row of identical 'SERVER' labels.
  String _serverName(String label, int unnamedIndex) {
    final String t = _decodeHtml(label).trim();
    if (t.isEmpty || t.toUpperCase() == 'SERVER') {
      return '${tr('Server')} $unnamedIndex';
    }
    return t;
  }

  bool _unnamedServer(String label) {
    final String t = _decodeHtml(label).trim();
    return t.isEmpty || t.toUpperCase() == 'SERVER';
  }

  Widget _mRow(String label,
      {IconData? icon,
      String value = '',
      bool selected = false,
      bool chevron = false,
      Widget? mark,
      bool uBadge = false,
      VoidCallback? onTap}) {
    final color = selected ? _green : Colors.white;
    return InkWell(
      onTap: onTap,
      child: SizedBox(
        height: 28,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 9),
          child: Row(children: [
            if (icon != null) ...[
              Icon(icon, size: 14, color: Colors.white),
              const SizedBox(width: 7),
            ],
            if (uBadge) _uBadge(),
            Expanded(
                child: Text(label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: color, fontSize: 11.5))),
            if (mark != null) mark,
            if (value.isNotEmpty) ...[
              const SizedBox(width: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 72),
                child: Text(value,
                    maxLines: 1,
                    textAlign: TextAlign.right,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        color: selected ? _green : Colors.white60,
                        fontSize: 10.5)),
              ),
            ],
            if (chevron)
              const Icon(Icons.chevron_right, size: 14, color: Colors.white70),
            if (selected) ...[
              const SizedBox(width: 6),
              const Icon(Icons.check, size: 11, color: _green),
            ],
          ]),
        ),
      ),
    );
  }

  /// Old gear (pp-st): Play Speed, Audio, Subtitles, Quality,
  /// Mirror, Source in a small box above the settings button.
  Widget _menuBox({required double width, required double maxHeight}) {
    final cur = _current;
    final audios = <String>{
      for (final v in _variants)
        if (!v.loading && v.audio.trim().isNotEmpty) v.audio.trim(),
    }.toList()
      ..sort();
    final qualities = <int>{
      for (final v in _variants)
        if (!v.loading && v.quality > 0) v.quality,
    }.toList()
      ..sort((a, b) => b.compareTo(a));
    final audioTracks = _trackList('audio');
    final videoTracks = _trackList('video')
      ..removeWhere((t) => (t['height'] as int) <= 0)
      ..sort((a, b) => (b['height'] as int).compareTo(a['height'] as int));
    final textTracks = _trackList('text');
    final auto = _tracks['videoAuto'] != false;
    // A metadata claim of 1440/2160 is not proof (upscale labels):
    // show the decoded height, or Auto until a frame proves it.
    // Decoded height is the truth, the variant quality is only a
    // website label claim (1080p button = 720p file): header, bar
    // and tick must all read the same number (problem 44).
    final int claimed = cur?.quality ?? 0;
    final int effQ = _qSnapWH(_effVideoW, _effVideoH);
    final quality = effQ > 0
        ? '${effQ}P'
        : claimed > 0 && claimed <= 1080 && qualities.length > 1
            ? '${claimed}P'
            : '${auto ? '${tr('Auto')} ' : ''}${_qLabel(_effVideoH)}';
    // Actual selected native track beats the catalogue audio
    // claim for the header (problem 47).
    String audioNow = '';
    for (final t in audioTracks) {
      if (t['selected'] == true) {
        audioNow = '${t['label']}';
        break;
      }
    }
    if (audioNow.isEmpty) audioNow = cur?.audio.trim() ?? '';

    final rows = <Widget>[];
    switch (_tab) {
      case 'Play Speed':
        for (final sp in const [.5, .75, 1.0, 1.25, 1.5, 2.0]) {
          rows.add(_mRow(sp == 1 ? tr('Normal') : '${sp}x',
              selected: _speed == sp, onTap: () {
            _setSpeed(sp);
            _closeMenu();
          }));
        }
      case 'Audio':
        // ONE authority (problem 47: English + Hindi both
        // ticked). Variant rows (catalogue claim, tick = current
        // file) and native track rows (actual embedded tracks,
        // tick = selected track) were listed together, so the
        // claim tick and the track tick showed at once. Embedded
        // tracks > 1: they are the truth, list only them (first
        // selected ticked, multi-group reports tick once).
        // Otherwise variant rows only; a dual-audio file stays
        // one 'English + Hindi' row, one tick.
        if (audioTracks.length > 1) {
          var ticked = false;
          for (final t in audioTracks) {
            final bool sel = !ticked && t['selected'] == true;
            if (sel) ticked = true;
            rows.add(_mRow('${t['label']}',
                selected: sel, onTap: () => _selectTrack(1, t)));
          }
        } else {
          for (final a in audios) {
            final i = _bestMatch((v) => v.audio.trim() == a);
            rows.add(_mRow(a,
                value: i >= 0 ? _variants[i].siteName : '',
                selected: cur?.audio.trim() == a, onTap: () {
              _closeMenu();
              if (i >= 0) _switchTo(i, manual: true);
            }));
          }
        }
        if (rows.isEmpty) rows.add(_mRow(tr('No other audio')));
      case 'Subtitles':
        rows.add(_mRow(tr('Off'), selected: _sub == 'Off', onTap: () {
          setState(() {
            _subTouched = true;
            _sub = 'Off';
            _cues = const <(int, int, String)>[];
            _cueUrl = '';
          });
          _closeMenu();
          _send('subOff');
        }));
        for (final MiniSub ms in cur?.subs ?? const <MiniSub>[]) {
          rows.add(_mRow(ms.label, selected: _sub == ms.label, onTap: () {
            // Record the pick before the async fetch so the
            // touched-guard in _loadCues lets this track land
            // (and blocks a stale auto-load behind it).
            setState(() {
              _subTouched = true;
              _sub = ms.label;
              if (_cueUrl != ms.url) {
                _cues = const <(int, int, String)>[];
                _cueUrl = '';
              }
            });
            _closeMenu();
            _loadCues(ms);
          }));
        }
        for (final e in const {'bn': 'Bangla', 'ja': 'Japanese'}.entries) {
          rows.add(_mRow(tr('Translate to ${e.value}'),
              selected: _sub == e.value, onTap: () {
            setState(() {
              _subTouched = true;
              _sub = e.value;
            });
            _closeMenu();
            _send('subTranslate', {'target': e.key});
          }));
        }
        rows.add(_mRow(tr('Search subtitles'), onTap: _searchSubs));
        var subTicked = false;
        for (final t in textTracks) {
          final bool sel = !subTicked && t['selected'] == true;
          if (sel) subTicked = true;
          rows.add(_mRow('${t['label']}', selected: sel, onTap: () {
            setState(() {
              _subTouched = true;
              _sub = '${t['label']}';
            });
            _selectTrack(3, t);
          }));
        }
      case 'Quality':
        // Tick = decoded quality when a frame proved it, never
        // the claimed label (problem 44: 1080P ticked, bar 720P).
        // The decoded row joins the list even when no variant
        // claims it; tapping it just closes (already playing it).
        final qRows = <int>{
          ...qualities,
          if (effQ > 0) effQ,
        }.toList()
          ..sort((a, b) => b.compareTo(a));
        if (qRows.length > 1) {
          final int tickQ = effQ > 0 ? effQ : claimed;
          for (final q in qRows) {
            rows.add(_mRow(
                // 2160 surfaces as 2160P UHD (GetAV 4K source,
                // Ruposh 2027-01-02); '(claimed)' until a decoded
                // frame proves it, never fake-labelled.
                q == 2160
                    ? effQ == 2160
                        ? '2160P UHD'
                        : '2160P UHD (claimed)'
                    : q > 1080
                        ? '${q}P (claimed)'
                        : effQ > 0 && q == effQ && q != claimed
                            ? '${q}P (actual)'
                            : '${q}P',
                selected: tickQ == q, onTap: () {
              _closeMenu();
              if (q == tickQ) return; // already this quality
              final i = _bestMatch((v) => v.quality == q);
              if (i >= 0) _switchTo(i, manual: true);
            }));
          }
        } else {
          rows.add(_mRow(tr('Auto'),
              selected: auto, onTap: () => _selectTrack(2)));
          var vTicked = false;
          for (final t in videoTracks) {
            final bool sel = !auto && !vTicked && t['selected'] == true;
            if (sel) vTicked = true;
            rows.add(_mRow('${t['height']}P',
                selected: sel, onTap: () => _selectTrack(2, t)));
          }
        }
      case 'Source':
        // Ready valid sources only: failed/red rows showed as
        // duplicated yellow "Not found" rows. They stay in the
        // queue as last-resort auto-next, never as Source rows.
        // (If every row failed, the current one still shows so
        // the menu is never empty under the error state.)
        // Adult/JAV multi-server: EVERY website server shows
        // (green/yellow/red/checking dot honest); hiding red
        // rows hid SupJav VAS/ST/VOE/LUC beside green EVS.
        final bool adultRows =
            _variants.any((MiniVariant v) => v.status != null);
        List<int> visible = <int>[
          for (var i = 0; i < _variants.length; i++)
            if (adultRows ||
                (!_failed.contains(_variants[i].url) &&
                    _variants[i].status != 0))
              i,
        ];
        // Every Where website must appear in Source (problem 45:
        // Rtally in Where, absent here): a site whose only rows
        // probed red / failed in-player still shows its first
        // row with the red dot; extra red rows of a site that
        // already has a visible row stay hidden (no duplicates).
        final Set<String> visibleSites = <String>{
          for (final int i in visible) _variants[i].siteName,
        };
        visible = <int>[
          for (var i = 0; i < _variants.length; i++)
            if (visible.contains(i) || visibleSites.add(_variants[i].siteName))
              i,
        ];
        if (visible.isEmpty && _current != null) visible = <int>[_index];
        String? site;
        int unnamed = 0;
        for (final int i in visible) {
          final v = _variants[i];
          if (_unnamedServer(v.label)) unnamed++;
          if (v.siteName != site) {
            site = v.siteName;
            rows.add(Padding(
              padding: const EdgeInsets.fromLTRB(9, 5, 9, 1),
              child: Text(v.siteName,
                  style: const TextStyle(
                      color: Colors.white54,
                      fontSize: 10,
                      fontWeight: FontWeight.w600)),
            ));
          }
          // A row the player already failed on is proven dead
          // here: red dot, never yellow beside 'Not found'.
          final dot = _failed.contains(v.url)
              ? const Color(0xFFE5484D)
              : switch (v.status) {
                  2 => const Color(0xFF2ECC71),
                  0 => const Color(0xFFE5484D),
                  1 => const Color(0xFFF5C518),
                  _ => null,
                };
          rows.add(_mRow(
              v.loading ? v.label : _serverName(v.label, unnamed),
              uBadge: v.uncensored,
              value: [
                if (v.loading) tr('Checking'),
                if (!v.loading && v.quality > 0 && v.quality <= 1080)
                  '${v.quality}P',
                // Best match = proven only; a yellow head row
                // must not claim it (deep recheck bug 9).
                if (i == visible.first && v.status == 2)
                  tr('Best match'),
              ].join(' · '),
              selected: i == _index,
              mark: v.loading
                  ? const Padding(
                      padding: EdgeInsets.only(right: 5),
                      child: SizedBox(
                          width: 10,
                          height: 10,
                          child: CircularProgressIndicator(
                              strokeWidth: 1.6, color: Colors.white54)))
                  : dot == null
                      ? null
                      : Padding(
                          padding: const EdgeInsets.only(right: 5),
                          child:
                              Icon(Icons.circle, size: 8, color: dot)),
              onTap: () {
            if (v.loading) return; // still resolving; row auto-adds
            _closeMenu();
            if (i == _index) {
              _refresh();
            } else {
              _failed.remove(v.url);
              _switchTo(i, manual: true);
            }
          }));
        }
      default:
        void open(String t) => setState(() {
              _menuDir = 1;
              _tab = t;
            });
        rows.addAll([
          for (final item in <(String, IconData, String)>[
            (
              'Play Speed',
              Icons.play_circle_outline,
              _speed == 1 ? tr('Normal') : '${_speed}x'
            ),
            ('Audio', Icons.volume_up_outlined, audioNow),
            ('Subtitles', Icons.subtitles_outlined, tr(_sub)),
            ('Quality', Icons.image_outlined, quality),
            ('Mirror', Icons.flip, tr(_mirror ? 'On' : 'Off')),
            ('Source', Icons.list, cur?.siteName ?? ''),
          ])
            _mRow(tr(item.$1),
                icon: item.$2, value: item.$3, chevron: true, onTap: () {
              if (item.$1 == 'Mirror') {
                setState(() => _mirror = !_mirror);
                _send('setMirror', {'on': _mirror});
              } else {
                open(item.$1);
              }
            }),
        ]);
    }
    // Mini menu is the old opaque box: backdrop glass over a
    // TextureView forced a full blur pass on every poll and
    // lagged/crashed Show/Anime. Main player glass untouched.
    // List <-> submenu switch slides/fades (forward from the
    // right, back from the left); AnimatedSize smooths the
    // height change so nothing jumps. Transform/opacity only.
    final Widget page = SingleChildScrollView(
      key: ValueKey('menu-$_tab'),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        if (_tab.isNotEmpty) ...[
          // Back icon ONLY inside this popup (Ruposh
          // 2026-12-30): submenu -> main settings list.
          // The no-back-arrow rule elsewhere is unchanged;
          // it was removed here by the blanket removal and
          // the header text alone was not discoverable.
          InkWell(
            onTap: () => setState(() {
              _menuDir = -1;
              _tab = '';
            }),
            child: SizedBox(
              height: 28,
              child: Row(children: [
                const SizedBox(width: 9),
                const Icon(Icons.chevron_left,
                    size: 15, color: Colors.white),
                const SizedBox(width: 2),
                Text(tr(_tab),
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700)),
              ]),
            ),
          ),
          const Divider(height: 1, color: Colors.white12),
        ],
        ...rows,
        const SizedBox(height: 2),
      ]),
    );
    return Material(
      color: const Color(0xFF1E1A16),
      elevation: 8,
      shadowColor: Colors.black54,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(11),
          side: const BorderSide(color: Colors.white12)),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: width,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: AnimatedSize(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            alignment: Alignment.bottomCenter,
            child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 220),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                layoutBuilder: (current, previous) => Stack(
                  alignment: Alignment.bottomCenter,
                  children: [...previous, if (current != null) current],
                ),
                transitionBuilder: (child, animation) {
                  final bool incoming =
                      child.key == ValueKey('menu-$_tab');
                  final double dx =
                      _menuDir * (incoming ? 0.16 : -0.16);
                  return FadeTransition(
                    opacity: animation,
                    child: SlideTransition(
                      position: Tween<Offset>(
                        begin: Offset(dx, 0),
                        end: Offset.zero,
                      ).animate(animation),
                      child: child,
                    ),
                  );
                },
              child: page,
            ),
          ),
        ),
      ),
    );
  }

  /// Fullscreen = the actual main player (PlayerActivity),
  /// exactly like the old app — never this mini view enlarged.
  /// The mini ExoPlayer instance itself is handed over, so the
  /// stream, buffer and exact position continue with no reload;
  /// the whole server queue goes along for its Source / Audio /
  /// Quality gear menus and prev/next.
  Future<void> _fullscreen() async {
    final cur = _current;
    if (cur == null || cur.loading || _handedOff) return;
    // Arm neighbour prefetch before handoff: the tick poll
    // stops while the main player owns playback, and its
    // end-of-episode autoplay returns here for the ready link.
    _schedulePrefetch();
    // Loading rows are Source spinners, never player queue
    // rows. Build + locate BEFORE handoff: an empty queue
    // clamp(0, -1) threw and wedged the mini handed-off (15).
    final queue = <MiniVariant>[
      for (final v in _variants)
        if (!v.loading) v,
    ];
    final int queueIndex =
        queue.indexWhere((v) => v.url == cur.url);
    if (queue.isEmpty || queueIndex < 0) return;
    setState(() => _menu = false);
    // Native detach: frees the texture surface for the main
    // player's PlayerView and reports the exact position.
    int posMs = _posMs;
    try {
      final st = await _viewCh
          ?.invokeMethod<Map<dynamic, dynamic>>('handoff');
      final pos = st?['positionMs'];
      if (pos is num) posMs = pos.toInt().clamp(0, 86400000);
    } catch (_) {
      // View gone mid-tap: fall back to the last polled position;
      // the main player then starts its own player there.
    }
    if (!mounted) return;
    _handedOff = true;
    final launched = await play(
      queue.map((v) => v.url).toList(),
      List<String>.filled(queue.length, widget.title),
      queueIndex,
      headers: cur.headers.isEmpty ? null : cur.headers,
      referers: queue.map((v) => v.referer).toList(),
      metas: queue
          .map((v) =>
              '${v.siteName}|${v.audio}|${v.quality}|${v.label}')
          .toList(),
      // GetAV subtitle auto-load in the MAIN player too (Ruposh
      // 2027-01-02): each queue item carries its chosen track
      // URL (current CC pick when it matches, else English >
      // Bangla) through the existing bridge subs channel.
      // Explicit CC Off in mini stays Off in fullscreen:
      // never re-enable English behind the user's pick
      // (dummy recheck 2027-01-02). But the INITIAL _sub
      // 'Off' before the auto-load fetch lands is not a
      // pick (dummy round-2): untouched Off falls through
      // to the English>Bangla auto track below instead of
      // sending an empty track to the main player.
      // All proven tracks ride per item as label<TAB>url
      // lines, chosen/auto track first (current CC pick, else
      // English > Bangla): the main player auto-loads the
      // first line and its CC menu switches to the rest
      // (English first, Bangla switchable in BOTH players,
      // Ruposh 2027-01-02). Explicit CC Off sends nothing.
      subs: queue.map((v) {
        if ((_sub == 'Off' && _subTouched) || v.subs.isEmpty) {
          return '';
        }
        final List<MiniSub> ordered = <MiniSub>[];
        void take(bool Function(MiniSub) test) {
          for (final MiniSub x in v.subs) {
            if (test(x) && !ordered.contains(x)) ordered.add(x);
          }
        }

        take((MiniSub x) => x.label == _sub);
        take((MiniSub x) => x.label == 'English');
        take((MiniSub x) =>
            x.label == 'Bangla' || x.label == 'Bengali');
        take((MiniSub x) => true);
        return ordered
            .map((MiniSub x) =>
                '${x.label.replaceAll(RegExp(r'[\t\n]'), ' ')}\t${x.url}')
            .join('\n');
      }).toList(),
      startMs: posMs,
      shared: true,
      epSeason: widget.loadEpisode != null ? _season : 0,
      epEpisode: widget.loadEpisode != null ? _episode : 0,
      epTotal: _epTotal,
      epSeasons: widget.seasons,
      allowPreview: widget.allowPreview,
    );
    // Main player never opened: take the shared player back
    // instead of sitting handed-off on a black mini.
    if (!launched && mounted && _handedOff) {
      await _returnFromMain();
    }
  }

  /// Back from the main player: reattach the same ExoPlayer to
  /// this page's texture — position and buffer untouched. If
  /// the main player moved to another server in the queue, the
  /// mini follows it (the remounted view adopts the player).
  Future<void> _returnFromMain() async {
    _handedOff = false;
    Map<dynamic, dynamic>? st;
    try {
      st = await _viewCh
          ?.invokeMethod<Map<dynamic, dynamic>>('reattach');
    } catch (_) {
      st = null;
    }
    if (!mounted) return;
    // Main-player Next/Prev episode request: resolve that
    // episode here (best source first, same site preferred).
    final int reqSeason = (st?['epSeason'] as num?)?.toInt() ?? 0;
    final int reqEpisode = (st?['epEpisode'] as num?)?.toInt() ?? 0;
    if (widget.loadEpisode != null && reqSeason > 0 &&
        reqEpisode != 0) {
      _handedOff = false;
      _pickEpisode(reqSeason, reqEpisode < 0 ? 0 : reqEpisode);
      return;
    }
    final url = '${st?['url'] ?? ''}';
    final pos = st?['positionMs'];
    setState(() {
      if (url.isNotEmpty && url != _current?.url) {
        final i = _variants.indexWhere(
            (v) => !v.loading && v.url == url);
        if (i >= 0) {
          _index = i;
          _failed.remove(url);
          // Adopted player needs no seek; only the fallback
          // fresh player resumes from the main player's spot.
          if (pos is num && st?['adopted'] == false) {
            _resumeMs = pos.toInt().clamp(0, 86400000);
          }
        }
      }
      if (pos is num) _posMs = pos.toInt().clamp(0, 86400000);
      _playing = st?['playing'] == true;
      _wantPlay = _playing;
      _buffering = st?['buffering'] == true;
      _controls = true;
    });
    _armHide();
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
    return PopScope(
      canPop: !_menu,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_menu) _closeMenu();
      },
      child: Scaffold(
      // Opaque page (Part 11 problem 11): a translucent surface
      // let the detail show through the player during the route
      // transition (detail/player ghost overlap). Same hue,
      // alpha forced to 1; playing layout unchanged.
      backgroundColor: c.surface.withValues(alpha: 1),
      body: SafeArea(
        child: LayoutBuilder(builder: (_, box) => Stack(children: [
          Column(children: [
          SizedBox(
            width: box.maxWidth,
            height: box.maxWidth * 9 / 16,
            child: ColoredBox(
              color: Colors.black,
              child: Stack(fit: StackFit.expand, children: [
                // Back ghosting (30): a platform view does not
                // follow the route pop animation and overlapped
                // the detail underneath; poster takes its place
                // for the leaving frames only.
                if (cur != null && _error.isEmpty && !_leaving)
                  AndroidView(
                    key: ValueKey('mini-${cur.url}-$_nonce'),
                    viewType: 'onair/inline',
                    creationParams: <String, dynamic>{
                      'url': cur.url,
                      'referer': cur.referer,
                      if (cur.headers.isNotEmpty) 'headers': cur.headers,
                      'muted': false,
                      'loop': false,
                      // Same fit the setAspect below sends, but
                      // at creation: no centre-crop first frame.
                      'aspect': _aspectMode,
                      // Shared with the main player on expand.
                      'shared': true,
                    },
                    creationParamsCodec: const StandardMessageCodec(),
                    onPlatformViewCreated: (id) {
                      _viewCh = MethodChannel('onair/inline_$id');
                      // Whole frame letterboxed in the 16:9 box,
                      // never the reel centre-crop.
                      _send('setAspect', {'mode': _aspectMode});
                      if (_muted) _send('setMuted', {'muted': true});
                      if (_speed != 1) {
                        _send('setSpeed', {'speed': _speed});
                      }
                      if (!_wantPlay) _send('pause');
                      if (_mirror) _send('setMirror', {'on': true});
                      _tracks = const {};
                      // Proven subtitle track auto-on (the server
                      // claimed English Sub while gear said Off);
                      // no track = honest Off. GetAV rule (Ruposh
                      // 2027-01-02): English first when both,
                      // Bangla switchable in CC; Bangla-only
                      // auto-loads Bangla.
                      final List<MiniSub> subs =
                          _current?.subs ?? const <MiniSub>[];
                      // Explicit user Off survives a server
                      // switch: no English re-auto-load behind
                      // it (dummy round-2 2027-01-02). A user
                      // track pick reloads that same label on
                      // the new server when it carries it.
                      if (!(_subTouched && _sub == 'Off')) {
                        final MiniSub? auto = (_subTouched
                                ? subs
                                    .where((MiniSub x) =>
                                        x.label == _sub)
                                    .firstOrNull
                                : null) ??
                            subs
                                .where(
                                    (MiniSub x) => x.label == 'English')
                                .firstOrNull ??
                            subs
                                .where((MiniSub x) =>
                                    x.label == 'Bangla' ||
                                    x.label == 'Bengali')
                                .firstOrNull;
                        if (_cueUrl.isNotEmpty &&
                            !subs.any((MiniSub x) =>
                                x.url == _cueUrl)) {
                          _cues = const <(int, int, String)>[];
                          _cueUrl = '';
                        }
                        if (auto != null) {
                          _loadCues(auto);
                        } else if (_sub != 'Off' &&
                            !subs.any((MiniSub x) =>
                                x.label == _sub)) {
                          // No track for the old label on this
                          // variant: honest Off, no stale tick.
                          _sub = 'Off';
                          _cues = const <(int, int, String)>[];
                          _cueUrl = '';
                        }
                      }
                      _tick();
                    },
                  )
                else if (widget.poster.isNotEmpty)
                  CachedImage(widget.poster,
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
                      if (_menu) {
                        _closeMenu();
                      } else if (_controls && _playing) {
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
                if (_error.isNotEmpty && !_menu)
                  Center(
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        Text(_error,
                            textAlign: TextAlign.center,
                            style: const TextStyle(color: Colors.white)),
                        const SizedBox(height: 12),
                        FilledButton(
                          onPressed: _loading ? null : _refresh,
                          child: Text(tr('Retry')),
                        ),
                      ]),
                    ),
                  ),
                if (_cueNow.isNotEmpty)
                  Positioned(
                    left: 16,
                    right: 16,
                    // Above progress bar + control row (48dp).
                    bottom: 56,
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: Colors.black87,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(_cueNow,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                                color: Colors.white, fontSize: 14)),
                      ),
                    ),
                  ),
                if (_controls || _error.isNotEmpty || cur == null || _menu)
                  _overlay(cur),
                // Drop-up above the progress bar (Ruposh
                // 2026-12-31): progress + labels/controls stay
                // visible and tappable while settings/submenu
                // is open; box sits right 6, bottom 52 (14dp
                // progress + 34dp controls + 4 gap), never at
                // the top, never over Refresh/Download below.
                if (_menu && _variants.isNotEmpty) ...[
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    bottom: 48,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _closeMenu,
                      child: const ColoredBox(
                          color: Color(0x2E000000)),
                    ),
                  ),
                  Positioned(
                    bottom: 52,
                    right: 6,
                    child: _menuBox(
                      width: box.maxWidth * 0.72 > 186
                          ? 186
                          : box.maxWidth * 0.72,
                      maxHeight: box.maxWidth * 9 / 16 - 58,
                    ),
                  ),
                ],
              ]),
            ),
          ),
          // Own layer: poll/overlay repaints must not repaint
          // the title/description/episode list under the video.
          Expanded(child: RepaintBoundary(child: _below(cur, c))),
          ]),
        ])),
      ),
    ),
    );
  }

  Widget _overlay(MiniVariant? cur) {
    const white = Colors.white;
    Widget btn(IconData icon, String tip, VoidCallback? onTap) => IconButton(
          tooltip: tr(tip),
          // Tight 34dp control row (Ruposh 2026-12-27): no
          // default IconButton padding inflating the gap
          // between the progress bar and this row.
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 40, height: 34),
          icon: Icon(icon, color: white, size: 22),
          onPressed: onTap,
        );
    final int claimedQ = cur?.quality ?? 0;
    final q = _effVideoH > 0
        ? '${_qSnapWH(_effVideoW, _effVideoH)}P'
        : (claimedQ > 0 && claimedQ <= 1080 ? '${claimedQ}P' : '');
    return Positioned.fill(
      child: Column(children: [
        // No top-left back icon over the video (Ruposh
        // 2026-12-27): system back / swipe-back still pops
        // this route exactly as before.
        const Spacer(),
        // Old mini form (Ruposh 2026-12-29): plain progress +
        // control rows over the video, NO liquid-glass pill —
        // glass is for the main/fullscreen player only.
        if (cur != null || _variants.isNotEmpty) ...[
          // Progress ABOVE the control row, thin, small gap
          // between the two rows (Ruposh 2026-12-27): 14dp
          // slider row + 34dp control row, 2dp track; seek
          // drag/tap unchanged.
          SizedBox(
            height: 14,
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 2,
                activeTrackColor: white,
                thumbColor: white,
                inactiveTrackColor: Colors.white24,
                thumbShape:
                    const RoundSliderThumbShape(enabledThumbRadius: 5),
                overlayShape:
                    const RoundSliderOverlayShape(overlayRadius: 10),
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
          SizedBox(
            height: 34,
            child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  btn(_playing ? Icons.pause : Icons.play_arrow,
                      _playing ? 'Pause' : 'Play',
                      cur == null ? null : _togglePlay),
                  btn(_muted ? Icons.volume_off : Icons.volume_up,
                      _muted ? 'Unmute' : 'Mute',
                      cur == null ? null : _toggleMute),
                  Flexible(
                    child: Text('${_clock(_posMs)} / ${_clock(_durMs)}',
                        maxLines: 1,
                        style: const TextStyle(
                            color: Colors.white70, fontSize: 12)),
                  ),
                  Text(q,
                      style: const TextStyle(
                          color: white,
                          fontSize: 12,
                          fontWeight: FontWeight.w700)),
                  btn(Icons.tune, 'Settings',
                      _variants.isEmpty ? null : _gearMenu),
                  btn(Icons.fullscreen, 'Fullscreen',
                      cur == null ? null : _fullscreen),
                ]),
          ),
        ],
      ]),
    );
  }

  Widget _below(MiniVariant? cur, ColorScheme c) {
    // Poll rebuilds only need the overlay clock. Reuse the
    // below-player tree (title/about/episode grid/source
    // list) until an input it actually shows changes.
    final String key = '${cur?.url}|$_index|$_loading|$_error|'
        '${_variants.length}|${_failed.length}|$_season|$_episode|'
        '$_epTotal|$_epRangeStart|$_info|$_meta|${_durMs ~/ 60000}|'
        '${_verifyGone.length}|$_removing|$_playing|${_durMs > 0}|'
        '${Object.hashAll(_variants.map((v) => '${v.url}${v.status}${v.loading}'))}|'
        '${_loading ? DateTime.now().second : 0}';
    if (_belowCache != null && _belowKey == key) return _belowCache!;
    _belowKey = key;
    return _belowCache = _belowBody(cur, c);
  }

  Widget _belowBody(MiniVariant? cur, ColorScheme c) {
    // Old pp-body, exactly: Refresh / Download action row, title
    // with Info toggle, meta line, description/storyline, then
    // the verified-admin Remove row. Nothing else — no Servers /
    // Quality / Source / Audio rows below the player for either
    // the Show or the Adult/JAV path (same widget); switching
    // stays inside the player gear menu only.
    if (_aboutSrc != widget.about) {
      _aboutSrc = widget.about;
      _aboutDecoded = _decodeHtml(widget.about).trim();
    }
    if (_metaSrc != _meta) {
      _metaSrc = _meta;
      _metaDecoded = _decodeHtml(_meta).trim();
    }
    final about = _aboutDecoded;
    String meta = _metaDecoded;
    // Actual file length when it materially differs from the
    // detail claim (problem 43), so the two pages agree.
    if (_durMs > 0 && widget.claimedRuntimeMin > 0) {
      final int actualMin = (_durMs / 60000).round();
      if ((actualMin - widget.claimedRuntimeMin).abs() > 3) {
        final String len = tr('{h}h {m}m')
            .replaceAll('{h}', '${actualMin ~/ 60}')
            .replaceAll('{m}', '${actualMin % 60}');
        meta = meta.isEmpty ? len : '$meta · $len';
      }
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 28),
      children: [
        Row(children: [
          Expanded(
              child: _actBtn(
                  Icons.refresh,
                  tr('Refresh'),
                  // Refresh must really re-resolve/remount; with no
                  // loader and no stream it was a dead dimmed tap
                  // (81), so it disables with the reason instead.
                  _loading ||
                          (cur == null &&
                              widget.loadVariants == null &&
                              widget.refreshVariants == null &&
                              widget.loadEpisode == null)
                      ? null
                      : _refresh,
                  disabledReason: _loading
                      ? tr('Already finding a stream…')
                      : tr('Nothing to refresh yet — no source found.'))),
          Expanded(
              child: _actBtn(
                  Icons.download_outlined,
                  tr('Download'),
                  // Old pp-dl: disabled until playback has started,
                  // and a tap says why instead of doing nothing.
                  cur == null || (_durMs <= 0 && !_playing)
                      ? null
                      : () => _download(cur),
                  disabledReason:
                      tr('Download needs a playing stream first.'))),
          // Old pp-pv / pp-nx sit in this same action row.
          // Prev/Next cross season boundaries (one-card
          // completeness): Prev at S2E1 goes to S1's last
          // episode (ep 0 = loader resolves the total), Next
          // at a season's last episode goes to next season E1.
          if (widget.loadEpisode != null &&
              (_epTotal > 1 || widget.seasons.length > 1)) ...[
            Expanded(
                child: _actBtn(
                    Icons.skip_previous,
                    tr('Prev'),
                    !_loading && (_episode > 1 || _prevSeason != null)
                        ? () => _episode > 1
                            ? _pickEpisode(_season, _episode - 1)
                            // Ep 1 Prev = previous season's
                            // last episode (ep 0 sentinel;
                            // detail resolves its total).
                            : _pickEpisode(_prevSeason!, 0)
                        : null)),
            Expanded(
                child: _actBtn(
                    Icons.skip_next,
                    tr('Next'),
                    !_loading &&
                            (_epTotal <= 0 ||
                                _episode < _epTotal ||
                                _nextSeason != null)
                        ? () => _epTotal <= 0 || _episode < _epTotal
                            ? _pickEpisode(_season, _episode + 1)
                            // Last-ep Next = next season Ep 1,
                            // incl. a 1-episode season.
                            : _pickEpisode(_nextSeason!, 1)
                        : null)),
          ],
        ]),
        const Divider(height: 25),
        InkWell(
          onTap: about.isEmpty
              ? null
              : () => setState(() => _info = !_info),
          child: Row(children: [
            Expanded(
              child: Text(_decodeHtml(widget.title),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 20,
                      height: 1.25,
                      fontWeight: FontWeight.w800)),
            ),
            if (about.isNotEmpty) ...[
              const SizedBox(width: 10),
              Text('${tr('Info')} ${_info ? '▴' : '▾'}',
                  style:
                      TextStyle(fontSize: 13, color: c.onSurfaceVariant)),
            ],
          ]),
        ),
        if (meta.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(meta,
              style: TextStyle(fontSize: 13, color: c.onSurfaceVariant)),
        ],
        // Verify never blocks playback: with a ready queue it
        // is a compact row under the storyline (below); only
        // an empty queue shows the prominent block here.
        if (_variants.isEmpty) _verifySection(c, compact: false),
        if (_error.isNotEmpty || (_loading && _variants.isEmpty))
          _failedSection(c),
        if (about.isNotEmpty) ...[
          const SizedBox(height: 10),
          InkWell(
            onTap: () => setState(() => _info = !_info),
            child: Text(about,
                maxLines: _info ? null : 3,
                overflow:
                    _info ? TextOverflow.visible : TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 14,
                    height: 1.55,
                    color: c.onSurface.withValues(alpha: .82))),
          ),
        ],
        if (_variants.isNotEmpty) _verifySection(c, compact: true),
        // Season/episode selector: inside the mini player only,
        // never on the detail card (Ruposh 2026-12-24).
        if (widget.loadEpisode != null &&
            (widget.seasons.length > 1 || _epTotal > 1))
          _episodeSection(c),
        // Old admin bar at the foot of the watch page; guests
        // never see it (adminVerified is the verified-admin gate).
        if (widget.onRemoveAdmin != null ||
            widget.onRemoveEpisodeAdmin != null)
          ValueListenableBuilder<bool>(
            valueListenable: adminVerified,
            builder: (_, admin, __) => admin
                ? Padding(
                    padding: const EdgeInsets.only(top: 22),
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (widget.onRemoveEpisodeAdmin != null) ...[
                            OutlinedButton.icon(
                              onPressed: _removing
                                  ? null
                                  : () => _removeAdmin(episodeOnly: true),
                              icon: const Icon(Icons.delete_outline, size: 18),
                              label: Text(
                                  tr('Remove this episode for everyone')),
                            ),
                            const SizedBox(height: 8),
                          ],
                          if (widget.onRemoveAdmin != null)
                            OutlinedButton.icon(
                              onPressed: _removing ? null : _removeAdmin,
                              icon: const Icon(Icons.delete_outline, size: 18),
                              label: Text(tr(
                                  widget.onRemoveEpisodeAdmin != null
                                      ? 'Remove whole video for everyone'
                                      : 'Remove this video for everyone')),
                            ),
                        ]),
                  )
                : const SizedBox.shrink(),
          ),
      ],
    );
  }

  /// Failed / still-finding state (30/81): the lower half was
  /// empty black under a poster — only dimmed Refresh/Download,
  /// title, Remove. Now it lists every source tried (queue rows
  /// tappable to retry that server, report-only rows honest
  /// failed/not-tried), plus Retry and the old report. Playing
  /// state never builds this: old pp-body stays exact.
  Widget _failedSection(ColorScheme c) {
    final List<MiniReportSource> extra =
        widget.reportSources?.call() ?? const <MiniReportSource>[];
    final Set<String> queued = <String>{
      for (final MiniVariant v in _variants) v.url,
    };
    final Set<String> queuedSites = <String>{
      for (final MiniVariant v in _variants)
        if (!v.loading) v.siteName,
    };
    final List<MiniReportSource> reportOnly = <MiniReportSource>[
      for (final MiniReportSource e in extra)
        // A queued row already represents this website: the
        // report row beside it read as a duplicate untried
        // VidLink/Kissasian (2026-12-30). Checking rows for
        // a site with no queued row yet still show.
        if (!queued.contains(e.streamUrl) &&
            !queued.contains(e.url) &&
            !queuedSites.contains(e.name))
          e,
    ];
    // Unnamed servers numbered Server 1, Server 2... across
    // both lists below, in shown order.
    int unnamed = 0;
    String nameFor(String label) {
      if (_unnamedServer(label)) unnamed++;
      return _serverName(label, unnamed);
    }

    Widget titleRow(String label, bool unc) => Row(children: [
          if (unc) _uBadge(),
          Expanded(
              child: Text(nameFor(label),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13))),
        ]);
    Widget dot(Color color) => Padding(
        padding: const EdgeInsets.only(right: 8),
        child: Icon(Icons.circle, size: 8, color: color));
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(
            _loading && _error.isEmpty
                ? '${tr('Finding…')}'
                    '${_loadStarted == null ? '' : ' ${DateTime.now().difference(_loadStarted!).inSeconds}s'}'
                : tr('Sources tried'),
            style:
                const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
        const SizedBox(height: 4),
        Text(
            _loading && _error.isEmpty
                ? tr('Checking each website — the first working '
                    'stream plays automatically.')
                : _variants.isEmpty && reportOnly.isEmpty
                    ? tr('No source could be played yet.')
                    : tr('Tap a source to try it again.'),
            style: TextStyle(fontSize: 12.5, color: c.onSurfaceVariant)),
        if (_loading && _error.isEmpty) ...[
          const SizedBox(height: 8),
          const LinearProgressIndicator(minHeight: 3),
        ],
        const SizedBox(height: 8),
        for (int i = 0; i < _variants.length && i < 30; i++)
          if (!_variants[i].loading)
            ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: dot(_failed.contains(_variants[i].url)
                ? const Color(0xFFE5484D)
                : switch (_variants[i].status) {
                    2 => const Color(0xFF2ECC71),
                    0 => const Color(0xFFE5484D),
                    _ => const Color(0xFFF5C518),
                  }),
            title: titleRow(_variants[i].label, _variants[i].uncensored),
            subtitle: Text(
                '${_variants[i].siteName}'
                '${_variants[i].quality > 0 && _variants[i].quality <= 1080 ? ' · ${_variants[i].quality}P' : ''}'
                '${_failed.contains(_variants[i].url) ? ' · ${tr('failed')}' : ''}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11.5)),
            trailing: const Icon(Icons.refresh, size: 18),
            onTap: _loading
                ? null
                : () {
                    if (i == _index) {
                      _refresh();
                    } else {
                      _failed.remove(_variants[i].url);
                      _switchTo(i, manual: true);
                    }
                  },
          ),
        for (final MiniReportSource e in reportOnly.take(30))
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            // Dot honesty: green is probe-proven playable only,
            // so a merely 'found' (resolved, unprobed) source is
            // yellow; checking amber, failed red, untried grey.
            leading: dot(switch (e.state) {
              'failed' => const Color(0xFFE5484D),
              'checking' => const Color(0xFFF5C518),
              'found' => const Color(0xFFF5C518),
              _ => e.failed
                  ? const Color(0xFFE5484D)
                  : const Color(0xFF8A8F98),
            }),
            title: titleRow(e.title, e.uncensored),
            subtitle: Text(
                '${e.name} · ${switch (e.state) {
                  'checking' => tr('checking…'),
                  'found' => tr('found'),
                  'failed' => tr('failed'),
                  _ => e.failed ? tr('failed') : tr('not tried'),
                }}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11.5)),
          ),
        const SizedBox(height: 6),
        Row(children: [
          Expanded(
            child: FilledButton.icon(
              onPressed: _loading ? null : _refresh,
              icon: const Icon(Icons.refresh, size: 18),
              label: Text(tr('Retry')),
            ),
          ),
          if (_siteReports.isNotEmpty || extra.isNotEmpty) ...[
            const SizedBox(width: 10),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _showReport,
                icon: const Icon(Icons.list_alt_outlined, size: 18),
                label: Text(tr('Report')),
              ),
            ),
          ],
        ]),
      ]),
    );
  }

  Widget _verifySection(ColorScheme c, {required bool compact}) {
    final List<MiniVerifySite> sites = <MiniVerifySite>[
      for (final MiniVerifySite site in widget.verifySites)
        if (!_verifyGone
            .contains(site.id.isNotEmpty ? site.id : site.name))
          site,
    ];
    if (sites.isEmpty) return const SizedBox.shrink();
    Widget row(MiniVerifySite site) => OutlinedButton(
          onPressed: () async {
            final ok = await site.onVerify();
            if (ok && mounted) {
              setState(() => _verifyGone
                  .add(site.id.isNotEmpty ? site.id : site.name));
            }
          },
          child: Row(children: [
            Expanded(
                child: Text(site.name,
                    maxLines: 1, overflow: TextOverflow.ellipsis)),
            Text(tr('Verify')),
          ]),
        );
    if (compact) {
      return Padding(
        padding: const EdgeInsets.only(top: 14),
        child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(tr('Verification needed'),
                  style: TextStyle(
                      fontSize: 13, color: c.onSurfaceVariant)),
              const SizedBox(height: 6),
              for (final MiniVerifySite site in sites)
                Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: row(site)),
            ]),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(tr('Verification needed'),
            style:
                const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
        const SizedBox(height: 4),
        Text(
            tr('These websites ask you to prove you are human. Tap Verify, finish the check, then come back.'),
            style: TextStyle(fontSize: 13, color: c.onSurfaceVariant)),
        const SizedBox(height: 8),
        for (final MiniVerifySite site in sites)
          Padding(
              padding: const EdgeInsets.only(bottom: 8), child: row(site)),
      ]),
    );
  }

  /// Catalogue/website text arrives HTML-escaped and showed raw
  /// under the player (&comma; &amp; &excl; in Ruposh's
  /// screenshot). Decode named + numeric entities; loop (max 3)
  /// so double-escaped text (&amp;comma;) also lands clean.
  /// Unknown entities are left untouched, never dropped.
  static String _decodeHtml(String input) {
    if (!input.contains('&')) return input;
    var out = input;
    for (var pass = 0; pass < 3; pass++) {
      final next = out.replaceAllMapped(
        RegExp(r'&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z][a-zA-Z0-9]+);'),
        (m) {
          final body = m.group(1)!;
          if (body.startsWith('#')) {
            final code = body.length > 1 && (body[1] == 'x' || body[1] == 'X')
                ? int.tryParse(body.substring(2), radix: 16)
                : int.tryParse(body.substring(1));
            if (code == null ||
                code <= 0 ||
                code > 0x10FFFF ||
                (code >= 0xD800 && code <= 0xDFFF)) {
              return m.group(0)!;
            }
            return String.fromCharCode(code);
          }
          return _htmlEntities[body] ?? m.group(0)!;
        },
      );
      if (next == out) break;
      out = next;
    }
    return out;
  }

  static const Map<String, String> _htmlEntities = <String, String>{
    'amp': '&', 'lt': '<', 'gt': '>', 'quot': '"', 'apos': "'",
    'nbsp': ' ', 'comma': ',', 'excl': '!', 'period': '.',
    'colon': ':', 'semi': ';', 'quest': '?', 'lpar': '(',
    'rpar': ')', 'lsqb': '[', 'rsqb': ']', 'lcub': '{', 'rcub': '}',
    'sol': '/', 'bsol': '\\', 'hyphen': '-', 'ndash': '–',
    'mdash': '—', 'hellip': '…', 'lsquo': '‘', 'rsquo': '’',
    'ldquo': '“', 'rdquo': '”', 'laquo': '«', 'raquo': '»',
    'sbquo': '‚', 'bdquo': '„', 'prime': '′', 'Prime': '″',
    'copy': '©', 'reg': '®', 'trade': '™', 'deg': '°',
    'middot': '·', 'bull': '•', 'dagger': '†', 'Dagger': '‡',
    'permil': '‰', 'lsaquo': '‹', 'rsaquo': '›', 'euro': '€',
    'pound': '£', 'yen': '¥', 'cent': '¢', 'curren': '¤',
    'sect': '§', 'para': '¶', 'micro': 'µ', 'plusmn': '±',
    'times': '×', 'divide': '÷', 'frac12': '½', 'frac14': '¼',
    'frac34': '¾', 'sup1': '¹', 'sup2': '²', 'sup3': '³',
    'iexcl': '¡', 'iquest': '¿', 'szlig': 'ß', 'agrave': 'à',
    'aacute': 'á', 'acirc': 'â', 'atilde': 'ã', 'auml': 'ä',
    'aring': 'å', 'aelig': 'æ', 'ccedil': 'ç', 'egrave': 'è',
    'eacute': 'é', 'ecirc': 'ê', 'euml': 'ë', 'igrave': 'ì',
    'iacute': 'í', 'icirc': 'î', 'iuml': 'ï', 'ntilde': 'ñ',
    'ograve': 'ò', 'oacute': 'ó', 'ocirc': 'ô', 'otilde': 'õ',
    'ouml': 'ö', 'oslash': 'ø', 'ugrave': 'ù', 'uacute': 'ú',
    'ucirc': 'û', 'uuml': 'ü', 'yacute': 'ý', 'yuml': 'ÿ',
    'Agrave': 'À', 'Aacute': 'Á', 'Acirc': 'Â', 'Atilde': 'Ã',
    'Auml': 'Ä', 'Aring': 'Å', 'AElig': 'Æ', 'Ccedil': 'Ç',
    'Egrave': 'È', 'Eacute': 'É', 'Ecirc': 'Ê', 'Euml': 'Ë',
    'Igrave': 'Ì', 'Iacute': 'Í', 'Icirc': 'Î', 'Iuml': 'Ï',
    'Ntilde': 'Ñ', 'Ograve': 'Ò', 'Oacute': 'Ó', 'Ocirc': 'Ô',
    'Otilde': 'Õ', 'Ouml': 'Ö', 'Oslash': 'Ø', 'Ugrave': 'Ù',
    'Uacute': 'Ú', 'Ucirc': 'Û', 'Uuml': 'Ü', 'Yacute': 'Ý',
    'alpha': 'α', 'beta': 'β', 'gamma': 'γ', 'delta': 'δ',
    'pi': 'π', 'sigma': 'σ', 'omega': 'ω', 'infin': '∞',
    'ne': '≠', 'le': '≤', 'ge': '≥', 'larr': '←', 'rarr': '→',
    'uarr': '↑', 'darr': '↓', 'harr': '↔', 'minus': '−',
    'lowast': '∗', 'radic': '√', 'prop': '∝', 'part': '∂',
    'exist': '∃', 'empty': '∅', 'nabla': '∇', 'isin': '∈',
    'notin': '∉', 'prod': '∏', 'sum': '∑', 'asymp': '≈',
    'equiv': '≡', 'oplus': '⊕', 'otimes': '⊗', 'perp': '⊥',
    'sdot': '⋅', 'spades': '♠', 'clubs': '♣', 'hearts': '♥',
    'diams': '♦', 'check': '✓', 'cross': '✗', 'star': '★',
    'Tab': '\t', 'NewLine': '\n',
  };

  Widget _episodeSection(ColorScheme c) {
    final eps = _epTotal;
    final epStart = eps <= 0
        ? 1
        : (_epRangeStart > eps
            ? ((eps - 1) ~/ 100) * 100 + 1
            : _epRangeStart);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const SizedBox(height: 22),
      Text(
          eps > 1
              ? '${tr('Episodes')} ($eps) · ${tr('Ep {n}').replaceAll('{n}', '$_episode')}'
              : tr('Episodes'),
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
      if (widget.seasons.length > 1) ...[
        const SizedBox(height: 10),
        Text(tr('Seasons'),
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
        const SizedBox(height: 8),
        Wrap(spacing: 6, runSpacing: 6, children: [
          for (final sn in widget.seasons)
            ChoiceChip(
              label: Text(tr('Season {n}').replaceAll('{n}', '$sn')),
              selected: sn == _season,
              onSelected: _loading || sn == _season
                  ? null
                  : (_) => _pickEpisode(sn, 1),
            ),
        ]),
      ],
      if (eps > 100) ...[
        const SizedBox(height: 8),
        SizedBox(
          height: 40,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: (eps + 99) ~/ 100,
            separatorBuilder: (_, __) => const SizedBox(width: 6),
            itemBuilder: (_, i) {
              final start = i * 100 + 1;
              final end = start + 99 > eps ? eps : start + 99;
              return ChoiceChip(
                label: Text('$start–$end'),
                selected: epStart == start,
                onSelected: (_) => setState(() => _epRangeStart = start),
              );
            },
          ),
        ),
      ],
      if (eps > 1) ...[
        const SizedBox(height: 10),
        GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: (epStart + 99 > eps ? eps : epStart + 99) - epStart + 1,
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 6,
              mainAxisSpacing: 8,
              crossAxisSpacing: 8,
              childAspectRatio: 1.5),
          itemBuilder: (_, i) {
            final e = epStart + i;
            return e == _episode
                ? FilledButton(
                    onPressed:
                        _loading ? null : () => _pickEpisode(_season, e),
                    style: FilledButton.styleFrom(padding: EdgeInsets.zero),
                    child: Text('$e'))
                : OutlinedButton(
                    onPressed:
                        _loading ? null : () => _pickEpisode(_season, e),
                    style: OutlinedButton.styleFrom(padding: EdgeInsets.zero),
                    child: Text('$e'));
          },
        ),
      ],
    ]);
  }

  /// Old pp-act button: icon over label, disabled at 35% (the
  /// Download button before a stream exists).
  Widget _actBtn(IconData icon, String label, VoidCallback? onTap,
      {String disabledReason = ''}) {
    final color = Theme.of(context).colorScheme.onSurface;
    return InkWell(
      // Dimmed must not mean dead-silent: a tap explains why.
      onTap: onTap ??
          (disabledReason.isEmpty
              ? null
              : () => ScaffoldMessenger.of(context)
                ..hideCurrentSnackBar()
                ..showSnackBar(SnackBar(
                  content: Text(disabledReason),
                  behavior: SnackBarBehavior.floating,
                ))),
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
}
