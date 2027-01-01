import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart' show getPref, setPref, dlAdd, dlList, dlAction;
import 'i18n.dart' show tr;
import 'music_fetch.dart';
import 'theme.dart' show LiquidGlass;

/// Music Parts 6-11 (Ruposh 2026-12-31): Now Playing + mini player
/// on every tab + background/screen-off playback. Audio itself
/// lives in the native Android foreground service
/// (MusicService.kt, MediaSession + notification/lock-screen
/// controls, audio focus, headset/Bluetooth buttons) so it
/// keeps playing with the app backgrounded and the screen off.
/// This controller only owns the queue and mirrors native state;
/// progress ticks update a ValueNotifier so only the seek bar /
/// mini progress line redraw, never the whole page (no lag).
enum MusicRepeat { off, all, one }

class MusicPlayer extends ChangeNotifier {
  MusicPlayer._() { _listen(); _loadLiked(); _loadAutoplay(); }
  static final MusicPlayer instance = MusicPlayer._();

  static const _ch = MethodChannel('onair/music');
  static const _events = EventChannel('onair/music/events');

  List<MusicSong> queue = const [];
  int index = -1;
  bool playing = false, loading = false, shuffle = false;
  bool autoplay = true;
  String radioTitle = ''; // Part 8 station name, '' = not radio
  // Navigation hooks seated by music.dart (avoids a circular
  // import): menu Go to artist/album opens those pages.
  static void Function(BuildContext, MusicSong)? openArtist;
  static void Function(BuildContext, MusicSong)? openAlbum;
  MusicRepeat repeat = MusicRepeat.off;
  String error = '';
  bool previewOnly = false; // Part 11 Deezer 30s clip
  String streamSource = '';
  final position = ValueNotifier<Duration>(Duration.zero);
  final duration = ValueNotifier<Duration>(Duration.zero);
  final liked = ValueNotifier<Set<String>>(<String>{});
  final _rng = math.Random();
  int _playSeq = 0;
  int _skipStreak = 0; // consecutive failed songs, capped
  String _errorRetriedId = '';

  MusicSong? get current =>
      (index >= 0 && index < queue.length) ? queue[index] : null;
  bool get hasSong => current != null;

  void _listen() {
    _events.receiveBroadcastStream().listen((e) {
      if (e is! Map) return;
      switch ('${e['type']}') {
        case 'state':
          playing = e['playing'] == true;
          if (playing) _skipStreak = 0; // proven playback only
          loading = e['loading'] == true;
          position.value =
              Duration(milliseconds: (e['position'] as num?)?.toInt() ?? 0);
          final d = (e['duration'] as num?)?.toInt() ?? 0;
          if (d > 0) duration.value = Duration(milliseconds: d);
          notifyListeners();
        case 'completed':
          _onCompleted();
        case 'next':
          next();
        case 'previous':
          previous();
        case 'error':
          // Native player rejected the stream: never sit on a
          // dead song — move to the next queue song (capped).
          loading = false; playing = false;
          error = '${e['message'] ?? 'playback failed'}';
          notifyListeners();
          // Error events carry no song id: a stale error for
          // the previous song must not skip the chosen one.
          // First error per song retries that same song with a
          // fresh stream; only a second error skips forward.
          final curId = current?.id ?? '';
          if (curId.isNotEmpty && _errorRetriedId != curId) {
            _errorRetriedId = curId;
            _playAt(index);
          } else {
            _skipFailed();
          }
      }
    }, onError: (_) {/* native side not seated yet: stay honest */});
  }

  Future<void> _loadLiked() async {
    try {
      final raw = await getPref('musicLiked');
      final ids = <String>{
        if (raw != null && raw.isNotEmpty)
          for (final e in jsonDecode(raw) as List) '$e',
      };
      // Part 9: liked song objects (cover/title/artist) so the
      // Liked page can render without a network fetch. Old
      // id-only likes stay liked; their row appears once the
      // song is liked again from a row that carries metadata.
      ids.addAll([for (final s in await loadMusicLikedSongs()) s.id]);
      liked.value = ids;
    } catch (_) {}
  }

  Future<void> toggleLike(MusicSong s) async {
    final next = {...liked.value};
    final adding = !next.contains(s.id);
    adding ? next.add(s.id) : next.remove(s.id);
    liked.value = next;
    unawaited(setPref('musicLiked', jsonEncode(next.toList())));
    unawaited(_saveLikedSong(s, adding));
    notifyListeners();
  }

  Future<void> _saveLikedSong(MusicSong s, bool adding) async {
    try {
      final songs = [for (final e in await loadMusicLikedSongs())
        if (e.id != s.id) e];
      if (adding) songs.insert(0, s);
      await setPref('musicLikedSongs',
          jsonEncode([for (final e in songs) e.toJson()]));
    } catch (_) {/* id set above is the source of truth */}
  }

  /// Part 9 history: newest first, one row per song, capped.
  /// Recorded only after the native player accepted the song,
  /// so a failed stream never poses as a play.
  Future<void> _recordHistory(MusicSong s) async {
    try {
      final rows = [for (final e in await loadMusicHistory())
        if (e.song.id != s.id) e];
      rows.insert(0, MusicHistoryEntry(
          song: s, at: DateTime.now().millisecondsSinceEpoch));
      await setPref('musicHistory', jsonEncode(
          [for (final e in rows.take(200)) e.toJson()]));
      final count = await loadMusicPlayCount();
      await setPref('musicPlayCount', '${count + 1}');
    } catch (_) {/* history is best-effort, never blocks play */}
  }

  Future<void> _loadAutoplay() async {
    try {
      final raw = await getPref('musicAutoplay');
      if (raw != null) { autoplay = raw != '0'; notifyListeners(); }
    } catch (_) {}
  }

  void toggleAutoplay() {
    autoplay = !autoplay;
    unawaited(setPref('musicAutoplay', autoplay ? '1' : '0'));
    notifyListeners();
  }

  /// Part 7 queue edits. Nothing playing yet: the song starts
  /// (a queued song that can never play would be a dead row).
  void playNext(MusicSong s) {
    if (s.id.isEmpty) return;
    if (!hasSong) { playQueue([s], 0); return; }
    queue = [...queue]..insert(index + 1, s);
    notifyListeners();
  }

  void addToQueue(MusicSong s) {
    if (s.id.isEmpty) return;
    if (!hasSong) { playQueue([s], 0); return; }
    queue = [...queue, s];
    notifyListeners();
  }

  void jumpTo(int at) {
    if (at >= 0 && at < queue.length && at != index) _playAt(at);
  }

  void removeAt(int at) {
    if (at < 0 || at >= queue.length) return;
    final wasCurrent = at == index;
    queue = [...queue]..removeAt(at);
    if (queue.isEmpty) { close(); return; }
    if (at < index) index--;
    if (wasCurrent) {
      _playAt(index.clamp(0, queue.length - 1));
    } else {
      notifyListeners();
    }
  }

  /// Drag reorder (Up next). Current song keeps playing; only
  /// its position in the list follows the drag.
  void reorder(int oldAt, int newAt) {
    if (oldAt < 0 || oldAt >= queue.length) return;
    if (newAt > oldAt) newAt--;
    newAt = newAt.clamp(0, queue.length - 1);
    if (oldAt == newAt) return;
    final q = [...queue];
    final moved = q.removeAt(oldAt);
    q.insert(newAt, moved);
    if (index == oldAt) {
      index = newAt;
    } else if (oldAt < index && newAt >= index) {
      index--;
    } else if (oldAt > index && newAt <= index) {
      index++;
    }
    queue = q;
    notifyListeners();
  }

  /// Start radio: seed song first, Worker /music/next related
  /// songs after it (same path Autoplay extends the queue with;
  /// full radio polish is Part 8).
  Future<bool> startRadio(MusicSong seed) async {
    if (seed.id.isEmpty) return false;
    try {
      final station = await MusicFetch.radio(seed.id);
      final rest = [for (final s in station.songs)
        if (s.id != seed.id) s];
      autoplay = true; // radio is endless by definition
      await playQueue([seed, ...rest], 0, keepRadio: true);
      radioTitle = station.title.isEmpty
          ? '${seed.artist} Radio' : station.title;
      notifyListeners();
      return rest.isNotEmpty;
    } catch (_) {
      radioTitle = '';
      await playQueue([seed], 0);
      return false;
    }
  }

  /// Part 11 download: fallback stream (full song preferred;
  /// a Deezer preview downloads as a clearly-named preview)
  /// through the native engine (Download/Onair), recorded in
  /// the offline registry so Music can play it without net.
  Future<bool> download(MusicSong s) async {
    try {
      if (await musicDownloadedPath(s.id) != null) return true;
      final stream = await MusicFetch.stream(s);
      final base = '${s.artist} - ${s.title}'
          '${stream.preview ? ' (preview)' : ''}'
          .replaceAll(RegExp(r'[^\w\- ()]+'), '').trim();
      final name = base.isEmpty ? 'song'
          : base.substring(0, base.length.clamp(0, 60));
      final r = await dlAdd(stream.url, name, stream.ext);
      final ok = r is Map && r['ok'] == true;
      if (ok) {
        await _saveMusicDownload(MusicDownload(
            song: s, name: name, ext: stream.ext,
            url: stream.url, preview: stream.preview,
            at: DateTime.now().millisecondsSinceEpoch));
      }
      return ok;
    } catch (_) {
      return false;
    }
  }

  /// Play [songs] starting at [start]. Shuffle keeps the tapped
  /// song first, the rest shuffled (Vyse behaviour).
  Future<void> playQueue(List<MusicSong> songs, int start,
      {bool shuffleFirst = false, bool keepRadio = false}) async {
    if (!keepRadio) radioTitle = '';
    final playable = [for (final s in songs) if (s.id.isNotEmpty) s];
    if (playable.isEmpty) return;
    var at = start.clamp(0, playable.length - 1);
    if (shuffleFirst) {
      shuffle = true;
      final first = playable.removeAt(at);
      playable.shuffle(_rng);
      playable.insert(0, first);
      at = 0;
    }
    queue = playable;
    _skipStreak = 0; // fresh user tap, fresh skip budget
    await _playAt(at);
  }

  Future<void> _playAt(int at) async {
    if (at < 0 || at >= queue.length) return;
    index = at;
    final song = queue[at];
    final seq = ++_playSeq;
    loading = true; error = '';
    position.value = Duration.zero;
    duration.value = Duration(seconds: song.durationSec);
    notifyListeners();
    try {
      // Part 11 offline first: a downloaded file plays with
      // no network at all; only then the fallback stream.
      final local = await musicDownloadedPath(song.id);
      if (seq != _playSeq) return;
      final stream = local != null
          ? MusicStream(url: local, source: 'downloaded')
          : await MusicFetch.stream(song);
      if (seq != _playSeq) return; // user already moved on
      previewOnly = stream.preview;
      streamSource = stream.source;
      await _ch.invokeMethod<void>('play', {
        'url': stream.url, 'title': song.title,
        'artist': song.artist, 'album': song.album,
        'cover': song.cover, 'headers': stream.headers,
      });
      playing = true; loading = false;
      unawaited(_recordHistory(song));
    } catch (_) {
      if (seq != _playSeq) return;
      loading = false; playing = false;
      error = 'stream unavailable';
      notifyListeners();
      _skipFailed();
      return;
    }
    notifyListeners();
  }

  /// A song that cannot play never blocks the queue: skip
  /// forward, at most 3 in a row, then stop honestly.
  void _skipFailed() {
    if (++_skipStreak > 3) return;
    if (index + 1 < queue.length) {
      _playAt(index + 1);
    } else if (repeat == MusicRepeat.all && queue.length > 1) {
      _playAt(0);
    }
  }

  Future<void> toggle() async {
    if (!hasSong) return;
    try {
      await _ch.invokeMethod<void>(playing ? 'pause' : 'resume');
      playing = !playing;
    } catch (_) { error = 'player unavailable'; }
    notifyListeners();
  }

  Future<void> seek(Duration to) async {
    position.value = to;
    try {
      await _ch.invokeMethod<void>('seek', {'ms': to.inMilliseconds});
    } catch (_) {}
  }

  void next() {
    _skipStreak = 0;
    if (queue.isEmpty) return;
    if (shuffle && queue.length > 1) {
      var at = index;
      while (at == index) { at = _rng.nextInt(queue.length); }
      _playAt(at);
    } else if (index + 1 < queue.length) {
      _playAt(index + 1);
    } else if (repeat == MusicRepeat.all) {
      _playAt(0);
    }
  }

  void previous() {
    _skipStreak = 0;
    if (queue.isEmpty) return;
    // Past 3s: restart the song, like every music player.
    if (position.value.inSeconds > 3 || index <= 0) {
      seek(Duration.zero);
    } else {
      _playAt(index - 1);
    }
  }

  void _onCompleted() {
    if (repeat == MusicRepeat.one) { _playAt(index); return; }
    if (index + 1 < queue.length || repeat == MusicRepeat.all ||
        shuffle) {
      next();
    } else if (autoplay && current != null) {
      _extendAutoplay(current!);
    } else {
      playing = false;
      position.value = Duration.zero;
      notifyListeners();
    }
  }

  Future<void> _extendAutoplay(MusicSong seed) async {
    final seq = _playSeq;
    loading = true; notifyListeners();
    try {
      final related = await MusicFetch.related(seed.id);
      if (seq != _playSeq || !hasSong) return; // user closed/moved
      final have = {for (final s in queue) s.id};
      final fresh = [for (final s in related)
        if (have.add(s.id)) s];
      if (fresh.isEmpty) throw StateError('no related');
      queue = [...queue, ...fresh];
      await _playAt(index + 1);
    } catch (_) {
      loading = false; playing = false;
      position.value = Duration.zero;
      notifyListeners();
    }
  }

  void toggleShuffle() { shuffle = !shuffle; notifyListeners(); }
  void cycleRepeat() {
    repeat = MusicRepeat.values[(repeat.index + 1) % 3];
    notifyListeners();
  }

  Future<void> close() async {
    _playSeq++;
    queue = const []; index = -1; radioTitle = '';
    playing = false; loading = false;
    position.value = Duration.zero;
    try { await _ch.invokeMethod<void>('stop'); } catch (_) {}
    notifyListeners();
  }
}

String _fmt(Duration d) {
  final h = d.inHours, m = d.inMinutes % 60, s = d.inSeconds % 60;
  final ss = s.toString().padLeft(2, '0');
  return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$ss' : '$m:$ss';
}

Widget _cover(BuildContext context, String url, double size,
        {double radius = 12}) =>
    ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: url.isEmpty
          ? Container(width: size, height: size,
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              child: Icon(Icons.music_note, size: size * 0.45))
          : Image.network(url, width: size, height: size,
              fit: BoxFit.cover,
              cacheWidth: (size * 2).round(),
              cacheHeight: (size * 2).round(),
              errorBuilder: (_, __, ___) => Container(
                  width: size, height: size,
                  color: Theme.of(context)
                      .colorScheme.surfaceContainerHighest,
                  child: Icon(Icons.music_note, size: size * 0.45))),
    );

/// Mini player: floats above the nav on every tab (shell seats
/// it). Cover/title/artist, heart, previous/play/next, close,
/// thin progress line. Tap opens Now Playing.
class MusicMiniPlayer extends StatelessWidget {
  const MusicMiniPlayer({super.key});
  @override
  Widget build(BuildContext context) {
    final p = MusicPlayer.instance;
    return ListenableBuilder(
      listenable: p,
      builder: (context, _) {
        final s = p.current;
        if (s == null) return const SizedBox.shrink();
        return RepaintBoundary(child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
          child: GestureDetector(
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const MusicNowPlayingScreen())),
            // Frosted readable glass (Ruposh 2027-01-01 "Eta
            // emon keno?"): blur 14 let bright album art bleed
            // through as an orange streak over the buttons.
            // Stronger blur + an opaque surface tint inside the
            // glass keeps controls readable over any artwork.
            child: LiquidGlass(radius: 18, blur: 28, child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(18),
                  color: Theme.of(context).colorScheme.surface
                      .withValues(alpha: 0.82),
                ),
                child: Column(
                mainAxisSize: MainAxisSize.min, children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 4, 8),
                child: Row(children: [
                  _cover(context, s.cover, 46),
                  const SizedBox(width: 10),
                  Expanded(child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min, children: [
                    Text(s.title, maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontWeight: FontWeight.w700)),
                    if (s.artist.isNotEmpty)
                      Text(s.artist, maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12,
                              color: Theme.of(context)
                                  .colorScheme.onSurfaceVariant)),
                  ])),
                  ValueListenableBuilder<Set<String>>(
                    valueListenable: p.liked,
                    builder: (_, liked, __) => IconButton(
                      icon: Icon(liked.contains(s.id)
                          ? Icons.favorite : Icons.favorite_border,
                          size: 20,
                          color: liked.contains(s.id)
                              ? Colors.redAccent : null),
                      onPressed: () => p.toggleLike(s),
                    ),
                  ),
                  IconButton(icon: const Icon(Icons.skip_previous),
                      onPressed: p.previous),
                  IconButton(
                    icon: p.loading
                        ? const SizedBox(width: 22, height: 22,
                            child: CircularProgressIndicator(
                                strokeWidth: 2.4))
                        : Icon(p.playing
                            ? Icons.pause_circle_filled
                            : Icons.play_circle_filled, size: 34),
                    onPressed: p.toggle,
                  ),
                  IconButton(icon: const Icon(Icons.skip_next),
                      onPressed: p.next),
                  IconButton(icon: const Icon(Icons.close, size: 20),
                      onPressed: p.close),
                ]),
              ),
              // Only this line redraws on progress ticks.
              ValueListenableBuilder<Duration>(
                valueListenable: p.position,
                builder: (_, pos, __) {
                  final total = p.duration.value.inMilliseconds;
                  final v = total > 0
                      ? (pos.inMilliseconds / total).clamp(0.0, 1.0)
                      : 0.0;
                  return LinearProgressIndicator(value: v,
                      minHeight: 2,
                      backgroundColor: Colors.white12);
                },
              ),
            ]))),
          ),
        ));
      },
    );
  }
}

/// Now Playing: cover, title/artist, heart, seek + times,
/// shuffle/previous/play/next/repeat, … song menu and the
/// Up next queue (Part 7) + Lyrics/Radio (Part 8).
class MusicNowPlayingScreen extends StatelessWidget {
  const MusicNowPlayingScreen({super.key});
  @override
  Widget build(BuildContext context) {
    final p = MusicPlayer.instance;
    final pad = MediaQuery.paddingOf(context);
    return Scaffold(
      body: ListenableBuilder(
        listenable: p,
        builder: (context, _) {
          final s = p.current;
          if (s == null) {
            return Center(child: Text(tr('Nothing playing')));
          }
          final accent = Theme.of(context).colorScheme.primary;
          return Padding(
            padding: EdgeInsets.fromLTRB(24, pad.top + 8, 24,
                pad.bottom + 24),
            child: Column(children: [
              Row(children: [
                IconButton(
                  icon: const Icon(Icons.keyboard_arrow_down, size: 30),
                  onPressed: () => Navigator.of(context).pop(),
                ),
                const Spacer(),
                Text(tr('Now Playing'), style: const TextStyle(
                    fontWeight: FontWeight.w800)),
                const Spacer(),
                IconButton(
                  icon: const Icon(Icons.more_vert),
                  onPressed: () => showMusicSongMenu(context, s),
                ),
              ]),
              const Spacer(),
              _cover(context, s.cover, 300, radius: 24),
              const SizedBox(height: 28),
              Row(children: [
                Expanded(child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                  Text(s.title, maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 22,
                          fontWeight: FontWeight.w800)),
                  if (s.artist.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(s.artist, maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 15, color: accent)),
                  ],
                ])),
                ValueListenableBuilder<Set<String>>(
                  valueListenable: p.liked,
                  builder: (_, liked, __) => IconButton(
                    iconSize: 28,
                    icon: Icon(liked.contains(s.id)
                        ? Icons.favorite : Icons.favorite_border,
                        color: liked.contains(s.id)
                            ? Colors.redAccent : null),
                    onPressed: () => p.toggleLike(s),
                  ),
                ),
              ]),
              if (p.previewOnly || p.streamSource == 'downloaded') ...[
                const SizedBox(height: 10),
                Chip(
                  avatar: Icon(p.previewOnly
                      ? Icons.timer_outlined
                      : Icons.download_done, size: 16),
                  label: Text(tr(p.previewOnly
                      ? '30-second preview (Deezer)'
                      : 'Playing offline')),
                ),
              ],
              const SizedBox(height: 18),
              // Seek bar redraws alone on progress ticks.
              ValueListenableBuilder<Duration>(
                valueListenable: p.position,
                builder: (_, pos, __) {
                  final total = p.duration.value;
                  final maxMs = total.inMilliseconds > 0
                      ? total.inMilliseconds.toDouble() : 1.0;
                  return Column(children: [
                    Slider(
                      value: pos.inMilliseconds
                          .clamp(0, maxMs.round()).toDouble(),
                      max: maxMs,
                      onChanged: (v) => p.position.value =
                          Duration(milliseconds: v.round()),
                      onChangeEnd: (v) =>
                          p.seek(Duration(milliseconds: v.round())),
                    ),
                    Row(children: [
                      Text(_fmt(pos), style: const TextStyle(
                          fontSize: 12)),
                      const Spacer(),
                      Text(_fmt(total), style: const TextStyle(
                          fontSize: 12)),
                    ]),
                  ]);
                },
              ),
              if (p.error.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(tr('This song could not be played'),
                    style: const TextStyle(color: Colors.redAccent)),
              ],
              const SizedBox(height: 12),
              Row(mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                IconButton(
                  icon: Icon(Icons.shuffle,
                      color: p.shuffle ? accent : null),
                  onPressed: p.toggleShuffle,
                ),
                IconButton(iconSize: 40,
                    icon: const Icon(Icons.skip_previous),
                    onPressed: p.previous),
                IconButton(
                  iconSize: 76,
                  icon: p.loading
                      ? const SizedBox(width: 56, height: 56,
                          child: CircularProgressIndicator(
                              strokeWidth: 3))
                      : Icon(p.playing
                          ? Icons.pause_circle_filled
                          : Icons.play_circle_filled,
                          color: accent),
                  onPressed: p.toggle,
                ),
                IconButton(iconSize: 40,
                    icon: const Icon(Icons.skip_next),
                    onPressed: p.next),
                IconButton(
                  icon: Icon(
                      p.repeat == MusicRepeat.one
                          ? Icons.repeat_one : Icons.repeat,
                      color: p.repeat != MusicRepeat.off
                          ? accent : null),
                  onPressed: p.cycleRepeat,
                ),
              ]),
              const SizedBox(height: 16),
              if (p.radioTitle.isNotEmpty) ...[
                Row(mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                  Icon(Icons.radio, size: 18, color: accent),
                  const SizedBox(width: 6),
                  Text(p.radioTitle, style: TextStyle(
                      color: accent, fontWeight: FontWeight.w700)),
                ]),
                const SizedBox(height: 10),
              ],
              Row(mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                OutlinedButton.icon(
                  onPressed: () => showMusicLyrics(context),
                  icon: const Icon(Icons.lyrics_outlined),
                  label: Text(tr('Lyrics')),
                ),
                const SizedBox(width: 12),
                OutlinedButton.icon(
                  onPressed: () => showMusicQueue(context),
                  icon: const Icon(Icons.queue_music),
                  label: Text(tr('Up next')),
                ),
                const SizedBox(width: 12),
                OutlinedButton.icon(
                  onPressed: () async {
                    final ok = await p.startRadio(s);
                    if (!ok && context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text(tr(
                              'Radio is not available for this song'))));
                    }
                  },
                  icon: const Icon(Icons.radio),
                  label: Text(tr('Radio')),
                ),
              ]),
              const Spacer(),
            ]),
          );
        },
      ),
    );
  }
}

/// Part 7 song menu (…): Play next, Add to queue, Start radio,
/// Like, Add to playlist, Download, Go to artist/album.
/// Artist/album rows appear only when the source gave those
/// ids — never a dead menu row.
Future<void> showMusicSongMenu(BuildContext context, MusicSong s) {
  final p = MusicPlayer.instance;
  Widget row(IconData icon, String label, VoidCallback onTap) =>
      ListTile(
        leading: Icon(icon),
        title: Text(tr(label)),
        onTap: () {
          Navigator.of(context).pop();
          onTap();
        },
      );
  void toast(String msg) => ScaffoldMessenger.of(context)
      .showSnackBar(SnackBar(content: Text(tr(msg))));
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (sheet) => SafeArea(child: Column(
        mainAxisSize: MainAxisSize.min, children: [
      ListTile(
        leading: _cover(sheet, s.cover, 48),
        title: Text(s.title, maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w700)),
        subtitle: Text(s.artist, maxLines: 1,
            overflow: TextOverflow.ellipsis),
      ),
      const Divider(height: 1),
      row(Icons.playlist_play, 'Play next', () {
        p.playNext(s); toast('Playing next');
      }),
      row(Icons.queue_music, 'Add to queue', () {
        p.addToQueue(s); toast('Added to queue');
      }),
      row(Icons.radio, 'Start radio', () async {
        final ok = await p.startRadio(s);
        if (!ok) toast('Radio is not available for this song');
      }),
      ValueListenableBuilder<Set<String>>(
        valueListenable: p.liked,
        builder: (_, liked, __) => row(
          liked.contains(s.id)
              ? Icons.favorite : Icons.favorite_border,
          liked.contains(s.id) ? 'Liked' : 'Like',
          () => p.toggleLike(s),
        ),
      ),
      row(Icons.playlist_add, 'Add to playlist',
          () => showMusicAddToPlaylist(context, s)),
      FutureBuilder<String?>(
        future: musicDownloadedPath(s.id),
        builder: (_, snap) => row(
          snap.data != null
              ? Icons.download_done : Icons.download_outlined,
          snap.data != null ? 'Downloaded' : 'Download song',
          () async {
            if (snap.data != null) {
              toast('Already downloaded');
              return;
            }
            toast('Download started');
            if (!await p.download(s)) toast('Could not download');
          },
        ),
      ),
      if (s.artistId.isNotEmpty && MusicPlayer.openArtist != null)
        row(Icons.person_outline, 'Go to artist',
            () => MusicPlayer.openArtist!(context, s)),
      if (s.albumId.isNotEmpty && MusicPlayer.openAlbum != null)
        row(Icons.album_outlined, 'Go to album',
            () => MusicPlayer.openAlbum!(context, s)),
      const SizedBox(height: 8),
    ])),
  );
}

/// Add to playlist: local playlists (device), New playlist
/// inline. Library page managing them is Part 9; the storage
/// shape here is the one Part 9 reads.
Future<void> showMusicAddToPlaylist(
    BuildContext context, MusicSong s) async {
  final playlists = await loadMusicPlaylists();
  if (!context.mounted) return;
  final nameCtl = TextEditingController();
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheet) => Padding(
      padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(sheet).bottom),
      child: SafeArea(child: Column(
          mainAxisSize: MainAxisSize.min, children: [
        ListTile(
          leading: const Icon(Icons.playlist_add),
          title: Text(tr('Add to playlist'),
              style: const TextStyle(fontWeight: FontWeight.w800)),
        ),
        for (final pl in playlists)
          ListTile(
            leading: const Icon(Icons.queue_music),
            title: Text(pl.name, maxLines: 1,
                overflow: TextOverflow.ellipsis),
            subtitle: Text('${pl.songs.length} ${tr('songs')}'),
            onTap: () async {
              Navigator.of(sheet).pop();
              await addSongToMusicPlaylist(pl.id, s);
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                    content: Text('${tr('Added to')} ${pl.name}')));
              }
            },
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          child: Row(children: [
            Expanded(child: TextField(
              controller: nameCtl,
              decoration: InputDecoration(
                  hintText: tr('New playlist')),
            )),
            const SizedBox(width: 10),
            FilledButton(
              onPressed: () async {
                final name = nameCtl.text.trim();
                if (name.isEmpty) return;
                Navigator.of(sheet).pop();
                await createMusicPlaylist(name, s);
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content:
                          Text('${tr('Added to')} $name')));
                }
              },
              child: Text(tr('Create')),
            ),
          ]),
        ),
      ])),
    ),
  );
  nameCtl.dispose();
}

class MusicLocalPlaylist {
  const MusicLocalPlaylist({required this.id, required this.name,
    this.songs = const [], this.updatedAt = 0});
  final String id, name;
  final List<MusicSong> songs;
  final int updatedAt; // Part 9 Recently added sort
  Map<String, Object?> toJson() => {'id': id, 'name': name,
      'updatedAt': updatedAt,
      'songs': [for (final s in songs) s.toJson()]};
  factory MusicLocalPlaylist.fromJson(Map j) => MusicLocalPlaylist(
      id: '${j['id'] ?? ''}', name: '${j['name'] ?? ''}',
      updatedAt: (j['updatedAt'] as num?)?.toInt() ?? 0,
      songs: [for (final e in (j['songs'] as List? ?? const []))
        if (e is Map) MusicSong.fromJson(e)]);
  MusicLocalPlaylist copy({String? name, List<MusicSong>? songs}) =>
      MusicLocalPlaylist(id: id, name: name ?? this.name,
          songs: songs ?? this.songs,
          updatedAt: DateTime.now().millisecondsSinceEpoch);
}

Future<List<MusicLocalPlaylist>> loadMusicPlaylists() async {
  try {
    final raw = await getPref('musicPlaylists');
    if (raw == null || raw.isEmpty) return const [];
    return [for (final e in jsonDecode(raw) as List)
      if (e is Map) MusicLocalPlaylist.fromJson(e)];
  } catch (_) {
    return const [];
  }
}

Future<void> _saveMusicPlaylists(
        List<MusicLocalPlaylist> all) =>
    setPref('musicPlaylists',
        jsonEncode([for (final p in all) p.toJson()]));

Future<MusicLocalPlaylist> createMusicPlaylist(
    String name, MusicSong? first) async {
  final pl = MusicLocalPlaylist(
      id: 'pl${DateTime.now().millisecondsSinceEpoch}',
      name: name, songs: [if (first != null) first],
      updatedAt: DateTime.now().millisecondsSinceEpoch);
  await _saveMusicPlaylists([...await loadMusicPlaylists(), pl]);
  return pl;
}

Future<void> addSongToMusicPlaylist(String id, MusicSong s) async {
  final all = [for (final p in await loadMusicPlaylists())
    if (p.id == id)
      p.copy(songs: [for (final e in p.songs) if (e.id != s.id) e, s])
    else p];
  await _saveMusicPlaylists(all);
}

/// Part 9 playlist edit/delete/remove-song (Library page).
Future<void> renameMusicPlaylist(String id, String name) async {
  await _saveMusicPlaylists([for (final p in await loadMusicPlaylists())
    if (p.id == id) p.copy(name: name) else p]);
}

Future<void> deleteMusicPlaylist(String id) async {
  await _saveMusicPlaylists([for (final p in await loadMusicPlaylists())
    if (p.id != id) p]);
}

Future<void> removeSongFromMusicPlaylist(
    String id, String songId) async {
  await _saveMusicPlaylists([for (final p in await loadMusicPlaylists())
    if (p.id == id)
      p.copy(songs: [for (final e in p.songs) if (e.id != songId) e])
    else p]);
}

/// Part 9 device library storage. No account sync exists for
/// Music yet — everything below lives on this device only,
/// and the Library page says so honestly.
Future<List<MusicSong>> loadMusicLikedSongs() async {
  try {
    final raw = await getPref('musicLikedSongs');
    if (raw == null || raw.isEmpty) return const [];
    return [for (final e in jsonDecode(raw) as List)
      if (e is Map) MusicSong.fromJson(e)];
  } catch (_) {
    return const [];
  }
}

class MusicHistoryEntry {
  const MusicHistoryEntry({required this.song, required this.at});
  final MusicSong song;
  final int at; // epoch ms
  Map<String, Object?> toJson() =>
      {'song': song.toJson(), 'at': at};
  factory MusicHistoryEntry.fromJson(Map j) => MusicHistoryEntry(
      song: MusicSong.fromJson((j['song'] as Map?) ?? const {}),
      at: (j['at'] as num?)?.toInt() ?? 0);
}

Future<List<MusicHistoryEntry>> loadMusicHistory() async {
  try {
    final raw = await getPref('musicHistory');
    if (raw == null || raw.isEmpty) return const [];
    return [for (final e in jsonDecode(raw) as List)
      if (e is Map) MusicHistoryEntry.fromJson(e)]
      .where((e) => e.song.id.isNotEmpty).toList();
  } catch (_) {
    return const [];
  }
}

Future<int> loadMusicPlayCount() async {
  try {
    return int.tryParse(await getPref('musicPlayCount') ?? '') ?? 0;
  } catch (_) {
    return 0;
  }
}

Future<void> clearMusicHistory() async {
  await setPref('musicHistory', '[]');
  await setPref('musicPlayCount', '0');
}

/// Up next: queue list, drag reorder, X remove, tap jump,
/// Autoplay chip, per-song … menu. Current song highlighted.
/// ReorderableListView builds only visible rows — long radio
/// queues stay lag-free.
Future<void> showMusicQueue(BuildContext context) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheet) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.72,
        minChildSize: 0.4,
        maxChildSize: 0.94,
        builder: (_, scroll) => ListenableBuilder(
          listenable: MusicPlayer.instance,
          builder: (context, __) {
            final p = MusicPlayer.instance;
            return Column(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 12, 8),
                child: Row(children: [
                  Text(tr('Up next'), style: const TextStyle(
                      fontSize: 19, fontWeight: FontWeight.w800)),
                  const SizedBox(width: 12),
                  FilterChip(
                    label: Text(tr('Autoplay')),
                    selected: p.autoplay,
                    onSelected: (_) => p.toggleAutoplay(),
                  ),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(sheet).pop(),
                  ),
                ]),
              ),
              Expanded(child: p.queue.isEmpty
                  ? Center(child: Text(tr('Queue is empty')))
                  : ReorderableListView.builder(
                      scrollController: scroll,
                      buildDefaultDragHandles: false,
                      itemCount: p.queue.length,
                      onReorder: p.reorder,
                      itemBuilder: (context, i) {
                        final s = p.queue[i];
                        final now = i == p.index;
                        final accent =
                            Theme.of(context).colorScheme.primary;
                        return ListTile(
                          key: ValueKey('q$i-${s.id}'),
                          onTap: () => p.jumpTo(i),
                          leading: _cover(context, s.cover, 48),
                          title: Text(s.title, maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontWeight: now
                                      ? FontWeight.w800
                                      : FontWeight.w500,
                                  color: now ? accent : null)),
                          subtitle: Text(s.artist, maxLines: 1,
                              overflow: TextOverflow.ellipsis),
                          trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                            if (now)
                              Icon(p.playing
                                  ? Icons.equalizer
                                  : Icons.pause_circle_outline,
                                  color: accent, size: 20),
                            IconButton(
                              icon: const Icon(Icons.more_vert,
                                  size: 20),
                              onPressed: () =>
                                  showMusicSongMenu(context, s),
                            ),
                            IconButton(
                              icon: const Icon(Icons.close,
                                  size: 20),
                              tooltip: tr('Remove from queue'),
                              onPressed: () => p.removeAt(i),
                            ),
                            ReorderableDragStartListener(
                              index: i,
                              child: const Padding(
                                padding: EdgeInsets.all(8),
                                child: Icon(Icons.drag_handle,
                                    size: 20),
                              ),
                            ),
                          ]),
                        );
                      },
                    )),
            ]);
          },
        ),
      ),
    );


/// Part 8 Lyrics: synced LRCLIB lines highlight with the
/// song and auto-scroll (only the active line rebuilds via
/// the position notifier); tap a line to seek there. Plain
/// lyrics scroll as text. Honest empty state, never invented.
Future<void> showMusicLyrics(BuildContext context) {
  final p = MusicPlayer.instance;
  final song = p.current;
  if (song == null) return Future.value();
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheet) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.82,
      minChildSize: 0.45,
      maxChildSize: 0.96,
      builder: (_, scroll) => _MusicLyricsView(
          song: song, scroll: scroll),
    ),
  );
}

class _MusicLyricsView extends StatefulWidget {
  const _MusicLyricsView({required this.song, required this.scroll});
  final MusicSong song;
  final ScrollController scroll;
  @override
  State<_MusicLyricsView> createState() => _MusicLyricsState();
}

class _MusicLyricsState extends State<_MusicLyricsView> {
  MusicLyrics? _lyrics;
  bool _failed = false;
  int _active = -1;
  final _lineKeys = <int, GlobalKey>{};

  @override
  void initState() {
    super.initState();
    _load();
    MusicPlayer.instance.position.addListener(_follow);
  }

  @override
  void dispose() {
    MusicPlayer.instance.position.removeListener(_follow);
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final l = await MusicFetch.lyrics(widget.song);
      if (mounted) setState(() => _lyrics = l);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  void _follow() {
    final lines = _lyrics?.synced ?? const [];
    if (lines.isEmpty || !mounted) return;
    final sec = MusicPlayer.instance.position.value.inMilliseconds / 1000;
    var at = -1;
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].t <= sec) { at = i; } else { break; }
    }
    if (at == _active) return;
    setState(() => _active = at);
    final key = _lineKeys[at];
    final ctx = key?.currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(ctx, alignment: 0.42,
          duration: const Duration(milliseconds: 350),
          curve: Curves.easeOut);
    }
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    Widget body;
    final l = _lyrics;
    if (_failed) {
      body = Center(child: Text(tr('Lyrics could not be loaded')));
    } else if (l == null) {
      body = const Center(child: CircularProgressIndicator());
    } else if (l.instrumental) {
      body = Center(child: Text(tr('Instrumental')));
    } else if (l.synced.isNotEmpty) {
      body = ListView.builder(
        controller: widget.scroll,
        padding: const EdgeInsets.fromLTRB(24, 8, 24, 40),
        itemCount: l.synced.length,
        itemBuilder: (context, i) {
          final line = l.synced[i];
          final now = i == _active;
          return InkWell(
            key: _lineKeys.putIfAbsent(i, GlobalKey.new),
            onTap: () => MusicPlayer.instance
                .seek(Duration(milliseconds: (line.t * 1000).round())),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 7),
              child: Text(line.text.isEmpty ? '♪' : line.text,
                  style: TextStyle(
                      fontSize: now ? 21 : 18,
                      height: 1.35,
                      fontWeight: now
                          ? FontWeight.w800 : FontWeight.w500,
                      color: now ? accent : muted)),
            ),
          );
        },
      );
    } else if (l.plain.trim().isNotEmpty) {
      body = SingleChildScrollView(
        controller: widget.scroll,
        padding: const EdgeInsets.fromLTRB(24, 8, 24, 40),
        child: Text(l.plain,
            style: const TextStyle(fontSize: 18, height: 1.5)),
      );
    } else {
      body = Center(child: Text(tr('Lyrics not available')));
    }
    return Column(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 2, 12, 6),
        child: Row(children: [
          Expanded(child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
            Text(tr('Lyrics'), style: const TextStyle(
                fontSize: 19, fontWeight: FontWeight.w800)),
            Text('${widget.song.title} • ${widget.song.artist}',
                maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: muted)),
          ])),
          IconButton(
            icon: const Icon(Icons.close),
            onPressed: () => Navigator.of(context).pop(),
          ),
        ]),
      ),
      Expanded(child: body),
      Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Text('LRCLIB',
            style: TextStyle(fontSize: 11, color: muted)),
      ),
    ]);
  }
}


/// ---- Part 11 offline downloads registry (device) ----
/// One row per downloaded song: metadata + native engine
/// name/ext/url. The finished file path is matched from
/// dlList (state DONE, out path) and then remembered, so
/// offline play needs no network and no engine poll.
class MusicDownload {
  const MusicDownload({required this.song, required this.name,
    required this.ext, this.url = '', this.path = '',
    this.preview = false, this.at = 0});
  final MusicSong song;
  final String name, ext, url, path;
  final bool preview;
  final int at;
  Map<String, Object?> toJson() => {'song': song.toJson(),
      'name': name, 'ext': ext, 'url': url, 'path': path,
      'preview': preview, 'at': at};
  factory MusicDownload.fromJson(Map j) => MusicDownload(
      song: MusicSong.fromJson((j['song'] as Map?) ?? const {}),
      name: '${j['name'] ?? ''}', ext: '${j['ext'] ?? 'm4a'}',
      url: '${j['url'] ?? ''}', path: '${j['path'] ?? ''}',
      preview: j['preview'] == true,
      at: (j['at'] as num?)?.toInt() ?? 0);
  MusicDownload withPath(String p) => MusicDownload(song: song,
      name: name, ext: ext, url: url, path: p,
      preview: preview, at: at);
}

Future<List<MusicDownload>> loadMusicDownloads() async {
  try {
    final raw = await getPref('musicDownloads');
    if (raw == null || raw.isEmpty) return const [];
    return [for (final e in jsonDecode(raw) as List)
      if (e is Map) MusicDownload.fromJson(e)]
      .where((d) => d.song.id.isNotEmpty).toList();
  } catch (_) {
    return const [];
  }
}

Future<void> _saveMusicDownloads(List<MusicDownload> all) =>
    setPref('musicDownloads',
        jsonEncode([for (final d in all) d.toJson()]));

Future<void> _saveMusicDownload(MusicDownload d) async {
  await _saveMusicDownloads(
      [d, for (final e in await loadMusicDownloads())
        if (e.song.id != d.song.id) e]);
}

/// Refresh registry paths from the native engine once:
/// DONE rows matched by url, else name+ext. Returns rows
/// with live state merged for the Downloads page.
Future<List<({MusicDownload d, String state, double progress})>>
    musicDownloadsWithState() async {
  var rows = await loadMusicDownloads();
  List<Map> native = const [];
  try { native = await dlList(); } catch (_) {}
  var changed = false;
  final out = <({MusicDownload d, String state, double progress})>[];
  for (final d in rows) {
    Map? hit;
    for (final m in native) {
      if ('${m['url']}' == d.url && d.url.isNotEmpty) { hit = m; break; }
    }
    hit ??= native.where((m) =>
        '${m['name']}' == d.name && '${m['ext']}' == d.ext)
        .firstOrNull;
    var row = d;
    final state = hit == null
        ? (d.path.isNotEmpty ? 'DONE' : 'QUEUED')
        : '${hit['state']}';
    final outPath = hit == null ? '' : '${hit['out'] ?? ''}';
    if (state == 'DONE' && outPath.isNotEmpty && d.path != outPath) {
      row = d.withPath(outPath);
      changed = true;
    }
    out.add((d: row, state: state,
        progress: (hit?['progress'] as num?)?.toDouble() ?? -1));
  }
  if (changed) {
    rows = [for (final e in out) e.d];
    await _saveMusicDownloads(rows);
  }
  return out;
}

/// Local file for [songId] when truly on disk, else null.
Future<String?> musicDownloadedPath(String songId) async {
  try {
    for (final e in await musicDownloadsWithState()) {
      if (e.d.song.id == songId && e.d.path.isNotEmpty &&
          await File(e.d.path).exists()) {
        return e.d.path;
      }
    }
  } catch (_) {}
  return null;
}

Future<void> deleteMusicDownload(MusicDownload d) async {
  try {
    for (final m in await dlList()) {
      if (('${m['url']}' == d.url && d.url.isNotEmpty) ||
          ('${m['name']}' == d.name && '${m['ext']}' == d.ext)) {
        await dlAction('remove', (m['id'] as num?)?.toInt() ?? 0);
      }
    }
  } catch (_) {}
  try {
    if (d.path.isNotEmpty) await File(d.path).delete();
  } catch (_) {}
  await _saveMusicDownloads([for (final e in await loadMusicDownloads())
    if (e.song.id != d.song.id) e]);
}
