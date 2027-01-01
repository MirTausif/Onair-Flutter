import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'i18n.dart' show tr;
import 'bridge.dart' show getPref, setPref;
import 'music_fetch.dart';
import 'music_player.dart' show MusicPlayer, showMusicSongMenu,
    MusicLocalPlaylist, loadMusicPlaylists, createMusicPlaylist,
    renameMusicPlaylist, deleteMusicPlaylist,
    removeSongFromMusicPlaylist, loadMusicLikedSongs,
    loadMusicHistory, loadMusicPlayCount, clearMusicHistory,
    MusicHistoryEntry, MusicDownload, musicDownloadsWithState,
    deleteMusicDownload;
import 'voice_input.dart';
// Plain frosted card: LiquidGlass shader drew a diagonal streak
// across Music cards and its backdrop blur lagged scroll on
// Ruposh's phone. Same premium look, no shader, no blur cost.
class _MusicGlass extends StatelessWidget {
  const _MusicGlass({required this.radius, this.blur = 0,
      required this.child});
  final double radius;
  final double blur;
  final Widget child;
  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return RepaintBoundary(child: Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        color: dark ? const Color(0xE61C1C22) : const Color(0xE6F2F2F5),
        border: Border.all(color: dark
            ? const Color(0x33FFFFFF) : const Color(0x22000000)),
      ),
      child: ClipRRect(
          borderRadius: BorderRadius.circular(radius), child: child),
    ));
  }
}




/// Music Parts 2–11 (Ruposh 2026-12-31): home rails/boxes,
/// Search, Playlist/Album, Artist, song … menus, device
/// Library/History/Liked (Part 9), Browse (Part 10) and
/// Downloads/offline (Part 11).
// Part 7 menu navigation hooks (music_player.dart cannot
// import this file): Go to artist/album from any song menu.
void registerMusicMenuHooks() {
  MusicPlayer.openArtist = (context, s) =>
      _openArtist(context, s.artistId, name: s.artist);
  MusicPlayer.openAlbum = (context, s) => _openCollection(
      context,
      MusicCollection(id: s.albumId, title: s.album,
          subtitle: s.artist, cover: s.cover, kind: 'album'));
}

class MusicScreen extends StatefulWidget {
  const MusicScreen({super.key});
  @override
  State<MusicScreen> createState() => _MusicState();
}

const _moods = ['Relax', 'Sleep', 'Energize', 'Sad', 'Romance',
  'Workout', 'Party', 'Bengali', 'Hindi', 'Focus'];

class _MusicState extends State<MusicScreen> {
  final _scroll = ScrollController();
  List<MusicSection> _sections = const [];
  String? _cont;
  String _mood = '';
  bool _loading = true, _more = false, _failed = false;
  // Part 9 home box counts + Recently played (device library).
  int _savedCount = 0, _playCount = 0, _likedCount = 0;
  List<MusicHistoryEntry> _recent = const [];

  @override
  void initState() {
    super.initState();
    registerMusicMenuHooks();
    _scroll.addListener(_onScroll);
    _load();
    _loadLibraryCounts();
  }

  Future<void> _loadLibraryCounts() async {
    try {
      final playlists = await loadMusicPlaylists();
      final saved = await _loadSavedCollections();
      final followed = await _loadFollowedArtists();
      final history = await loadMusicHistory();
      final plays = await loadMusicPlayCount();
      if (!mounted) return;
      setState(() {
        _savedCount = playlists.length + saved.length + followed.length;
        _playCount = plays;
        _likedCount = MusicPlayer.instance.liked.value.length;
        _recent = history.take(20).toList();
      });
    } catch (_) {/* counts are best-effort, boxes still open */}
  }

  Future<void> _openBox(Widget page) async {
    await Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => page));
    _loadLibraryCounts(); // counts/rail reflect edits on return
  }

  @override
  void dispose() { _scroll.dispose(); super.dispose(); }

  void _onScroll() {
    if (!_scroll.hasClients || _more || _cont == null) return;
    if (_scroll.position.pixels >
        _scroll.position.maxScrollExtent - 900) _loadMore();
  }

  Future<void> _load() async {
    setState(() { _loading = true; _failed = false; });
    try {
      final p = await MusicFetch.get('/home',
          query: _mood.isEmpty ? const {} : {'mood': _mood});
      if (!mounted) return;
      setState(() { _sections = p.sections; _cont = p.continuation;
        _loading = false; _failed = p.sections.isEmpty; });
    } catch (_) {
      if (mounted) setState(() { _loading = false; _failed = true; });
    }
  }

  Future<void> _loadMore() async {
    final c = _cont; if (c == null) return;
    setState(() => _more = true);
    try {
      final p = await MusicFetch.get('/home', query: {
        'continuation': c, if (_mood.isNotEmpty) 'mood': _mood});
      if (!mounted) return;
      setState(() {
        _sections = [..._sections, ...p.sections];
        // True end only: no continuation or empty page.
        _cont = p.sections.isEmpty ? null : p.continuation;
        _more = false;
      });
      // Short page: keep chaining while more exists.
      WidgetsBinding.instance.addPostFrameCallback((_) => _onScroll());
    } catch (_) {
      if (mounted) setState(() => _more = false); // retry on next scroll
    }
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView.builder(
        controller: _scroll,
        physics: const AlwaysScrollableScrollPhysics(
            parent: BouncingScrollPhysics()),
        padding: EdgeInsets.fromLTRB(0, pad.top + 16, 0, pad.bottom + 90),
        itemCount: 3 + (_recent.isEmpty ? 0 : 1) + _sections.length + 1,
        itemBuilder: (context, i) {
          if (i == 0) return _header(context);
          if (i == 1) return _boxes(context);
          var at = i - 2;
          if (_recent.isNotEmpty) {
            if (at == 0) return _recentRail(context);
            at -= 1;
          }
          if (at == 0) return _moodRow(context);
          at -= 1;
          if (at >= _sections.length) return _footer(context);
          return _rail(context, _sections[at], first: at == 0);
        },
      ),
    );
  }

  Widget _header(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start,
            children: [
          Text(tr('Music'), style: const TextStyle(
              fontSize: 30, fontWeight: FontWeight.w800)),
          const SizedBox(height: 4),
          Text(tr('Every song on YouTube Music'), style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant)),
          const SizedBox(height: 14),
          GestureDetector(
            onTap: () => Navigator.of(context).push(
                MaterialPageRoute(
                    builder: (_) => const MusicSearchScreen())),
            child: _MusicGlass(radius: 999, blur: 8, child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
            child: Row(children: [
              const Icon(Icons.search, size: 20),
              const SizedBox(width: 10),
              Expanded(child: Text(
                  tr('Search music, or paste a playlist link'),
                  maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: Theme.of(context)
                      .colorScheme.onSurfaceVariant))),
            ]),
          ))),
        ]),
      );

  Widget _boxes(BuildContext context) {
    // Part 9 counts; Part 10 seats the Browse page.
    final boxes = <(IconData, String, String, VoidCallback?)>[
      (Icons.library_music_outlined, tr('Library'),
          '$_savedCount ${tr('saved')}',
          () => _openBox(const MusicLibraryScreen())),
      (Icons.explore_outlined, tr('Browse'), tr('Charts, moods'),
          () => _openBox(const MusicBrowseScreen())),
      (Icons.history, tr('History'), '$_playCount ${tr('plays')}',
          () => _openBox(const MusicHistoryScreen())),
      (Icons.favorite_border, tr('Liked songs'),
          '$_likedCount ${tr('songs')}',
          () => _openBox(const MusicLikedScreen())),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: GridView.count(
        crossAxisCount: 2, shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        mainAxisSpacing: 10, crossAxisSpacing: 10, childAspectRatio: 2.6,
        children: [
          for (final b in boxes)
            GestureDetector(
              onTap: b.$4,
              child: _MusicGlass(radius: 18, blur: 8, child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Row(children: [
                Icon(b.$1, size: 22),
                const SizedBox(width: 10),
                Expanded(child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(b.$2, maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontWeight: FontWeight.w700)),
                      Text(b.$3, maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color:
                              Theme.of(context)
                                  .colorScheme.onSurfaceVariant)),
                    ])),
              ]),
            ))),
        ],
      ),
    );
  }

  /// Part 9 Recently played rail (device history, newest
  /// first). Tap plays the history queue from that song.
  Widget _recentRail(BuildContext context) =>
      RepaintBoundary(child: Column(
          crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 18, 16, 10),
          child: Text(tr('Recently played'), style: const TextStyle(
              fontSize: 19, fontWeight: FontWeight.w800)),
        ),
        SizedBox(
          height: 196,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: _recent.length,
            itemBuilder: (context, i) {
              final s = _recent[i].song;
              return Padding(
                padding: const EdgeInsets.only(right: 12),
                child: GestureDetector(
                  onTap: () => MusicPlayer.instance.playQueue(
                      [for (final e in _recent) e.song], i),
                  child: SizedBox(width: 148, child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                    _musicCover(context, s.cover, 148),
                    const SizedBox(height: 8),
                    Text(s.title, maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontWeight: FontWeight.w700)),
                    if (s.artist.isNotEmpty)
                      Text(s.artist, maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color:
                              Theme.of(context)
                                  .colorScheme.onSurfaceVariant)),
                  ])),
                ),
              );
            },
          ),
        ),
      ]));

  Widget _moodRow(BuildContext context) => SizedBox(
        height: 52,
        child: ListView.builder(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          itemCount: _moods.length,
          itemBuilder: (context, i) {
            final m = _moods[i];
            final on = _mood == m;
            return Padding(
              padding: const EdgeInsets.only(right: 8),
              child: ChoiceChip(
                label: Text(tr(m)), selected: on,
                onSelected: (_) {
                  setState(() => _mood = on ? '' : m);
                  _load();
                },
              ),
            );
          },
        ),
      );

  Widget _rail(BuildContext context, MusicSection s,
      {bool first = false}) {
    if (s.items.isEmpty) return const SizedBox.shrink();
    return RepaintBoundary(child: Column(
        crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 18, 16, 10),
        child: Text(s.title, maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
                fontSize: 19, fontWeight: FontWeight.w800)),
      ),
      SizedBox(
        height: 196,
        child: ListView.builder(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          itemCount: s.items.length + (first ? 1 : 0),
          itemBuilder: (context, i) {
            if (first && i == 0) return _surprise(context);
            return _card(context, s.items[first ? i - 1 : i]);
          },
        ),
      ),
    ]));
  }

  Widget _surprise(BuildContext context) => Padding(
        padding: const EdgeInsets.only(right: 12),
        child: GestureDetector(
          onTap: () {
            final all = [for (final sec in _sections)
              for (final c in sec.items) if (c.id.isNotEmpty) c];
            if (all.isEmpty) {
              Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => const MusicSearchScreen()));
            } else {
              all.shuffle();
              _openMusicItem(context, all.first);
            }
          },
        child: SizedBox(width: 148, child: Column(
            crossAxisAlignment: CrossAxisAlignment.start, children: [
          _MusicGlass(radius: 16, blur: 8, child: const SizedBox(
            width: 148, height: 148,
            child: Icon(Icons.shuffle, size: 44))),
          const SizedBox(height: 8),
          Text(tr('Surprise me'), style: const TextStyle(
              fontWeight: FontWeight.w700)),
        ]))),
      );

  Widget _card(BuildContext context, MusicCollection c) => Padding(
        padding: const EdgeInsets.only(right: 12),
        child: GestureDetector(
          onTap: () => _openMusicItem(context, c),
          child: SizedBox(width: 148, child: Column(
            crossAxisAlignment: CrossAxisAlignment.start, children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: c.cover.isEmpty
                ? Container(width: 148, height: 148,
                    color: Theme.of(context)
                        .colorScheme.surfaceContainerHighest,
                    child: const Icon(Icons.music_note, size: 40))
                : Image.network(c.cover, width: 148, height: 148,
                    fit: BoxFit.cover,
                    // Resized decode: no full-size bitmaps, no jank.
                    cacheWidth: 296, cacheHeight: 296,
                    errorBuilder: (_, __, ___) => Container(
                        width: 148, height: 148,
                        color: Theme.of(context)
                            .colorScheme.surfaceContainerHighest,
                        child: const Icon(Icons.music_note, size: 40))),
          ),
          const SizedBox(height: 8),
          Text(c.title, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w700)),
          if (c.subtitle.isNotEmpty)
            Text(c.subtitle, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: Theme.of(context)
                    .colorScheme.onSurfaceVariant)),
        ]))),
      );

  Widget _footer(BuildContext context) {
    if (_loading) return const Padding(
        padding: EdgeInsets.all(28),
        child: Center(child: CircularProgressIndicator()));
    if (_failed) return Padding(
        padding: const EdgeInsets.all(28),
        child: Column(children: [
          Text(tr('Music source is not reachable yet')),
          const SizedBox(height: 10),
          FilledButton(onPressed: _load, child: Text(tr('Retry'))),
        ]));
    if (_more) return const Padding(
        padding: EdgeInsets.all(20),
        child: Center(child: CircularProgressIndicator()));
    return const SizedBox(height: 8);
  }
}

/// Part 3 search: All/Songs/Albums/Artists/Playlists/Videos,
/// top result card, typing suggestions, pasted playlist link,
/// infinite continuation. Debounced, stale replies dropped,
/// rows lazy + RepaintBoundary — no frame drop while typing.
class MusicSearchScreen extends StatefulWidget {
  const MusicSearchScreen({super.key, this.initialQuery = ''});
  final String initialQuery;
  @override
  State<MusicSearchScreen> createState() => _MusicSearchState();
}

const _filters = [
  ('all', 'All'), ('songs', 'Songs'), ('albums', 'Albums'),
  ('artists', 'Artists'), ('playlists', 'Playlists'),
  ('videos', 'Videos'),
];

class _MusicSearchState extends State<MusicSearchScreen> {
  final _text = TextEditingController();
  final _scroll = ScrollController();
  Timer? _debounce, _suggestTimer;
  int _seq = 0;
  String _filter = 'all', _query = '';
  MusicPage? _page;
  List<String> _suggestions = const [];
  bool _loading = false, _more = false, _failed = false, _typing = false;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    if (widget.initialQuery.isNotEmpty) {
      _text.text = widget.initialQuery;
      WidgetsBinding.instance.addPostFrameCallback(
          (_) => _search(widget.initialQuery));
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _suggestTimer?.cancel();
    _text.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scroll.hasClients || _more || _page?.continuation == null) {
      return;
    }
    if (_scroll.position.pixels >
        _scroll.position.maxScrollExtent - 700) _loadMore();
  }

  void _onChanged(String v) {
    _debounce?.cancel();
    _suggestTimer?.cancel();
    setState(() => _typing = v.trim().isNotEmpty);
    if (v.trim().isEmpty) {
      setState(() { _suggestions = const []; _page = null;
        _query = ''; _failed = false; });
      return;
    }
    _suggestTimer = Timer(const Duration(milliseconds: 350), () async {
      final s = await MusicFetch.suggest(v);
      if (mounted && _text.text == v) {
        setState(() => _suggestions = s);
      }
    });
    // Auto-search while typing, a beat after suggestions.
    _debounce = Timer(const Duration(milliseconds: 700),
        () => _search(v));
  }

  Future<void> _search(String v) async {
    final q = v.trim();
    if (q.isEmpty) return;
    final my = ++_seq;
    setState(() { _loading = true; _failed = false; _query = q;
      _typing = false; _suggestions = const []; });
    try {
      final p = await MusicFetch.get('/search',
          query: {'q': q, 'filter': _filter});
      if (!mounted || my != _seq) return;
      setState(() { _page = p; _loading = false;
        _failed = p.isEmpty; });
    } catch (_) {
      if (mounted && my == _seq) {
        setState(() { _loading = false; _failed = true; });
      }
    }
  }

  Future<void> _loadMore() async {
    final cont = _page?.continuation;
    if (cont == null) return;
    final my = _seq;
    setState(() => _more = true);
    try {
      final p = await MusicFetch.get('/search', query: {
        'q': _query, 'filter': _filter, 'continuation': cont});
      if (!mounted || my != _seq) return;
      final old = _page!;
      List<T> merge<T>(List<T> a, List<T> b, String Function(T) id) {
        final seen = {for (final e in a) id(e)};
        return [...a, for (final e in b) if (seen.add(id(e))) e];
      }
      setState(() {
        _page = MusicPage(
          songs: merge(old.songs, p.songs, (e) => e.id),
          videos: merge(old.videos, p.videos, (e) => e.id),
          albums: merge(old.albums, p.albums, (e) => e.id),
          playlists: merge(old.playlists, p.playlists, (e) => e.id),
          artists: merge(old.artists, p.artists, (e) => e.id),
          top: old.top,
          // True end only: empty page or no continuation.
          continuation: p.isEmpty ? null : p.continuation,
        );
        _more = false;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) => _onScroll());
    } catch (_) {
      if (mounted) setState(() => _more = false); // retry on scroll
    }
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final entries = _entries(context);
    return Scaffold(
      body: Column(children: [
        SizedBox(height: pad.top + 10),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(children: [
            IconButton(
              icon: const Icon(Icons.arrow_back),
              onPressed: () => Navigator.of(context).pop(),
            ),
            Expanded(child: _MusicGlass(radius: 999, blur: 8,
              child: TextField(
                controller: _text,
                autofocus: true,
                textInputAction: TextInputAction.search,
                onChanged: _onChanged,
                onSubmitted: _search,
                decoration: InputDecoration(
                  hintText: tr('Search music, or paste a playlist link'),
                  border: InputBorder.none,
                  filled: false,
                  contentPadding: const EdgeInsets.symmetric(
                      horizontal: 16, vertical: 13),
                  suffixIcon: Row(mainAxisSize: MainAxisSize.min, children: [
                    VoiceMicButton(
                        controller: _text,
                        mode: VoiceMode.search,
                        size: 34,
                        iconSize: 19,
                        onSearch: _onChanged),
                    if (_text.text.isNotEmpty)
                      IconButton(
                        icon: const Icon(Icons.close, size: 20),
                        onPressed: () {
                          _text.clear();
                          _onChanged('');
                        },
                      ),
                  ]),
                ),
              ))),
          ]),
        ),
        SizedBox(
          height: 52,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            itemCount: _filters.length,
            itemBuilder: (context, i) {
              final f = _filters[i];
              return Padding(
                padding: const EdgeInsets.only(right: 8),
                child: ChoiceChip(
                  label: Text(tr(f.$2)),
                  selected: _filter == f.$1,
                  onSelected: (_) {
                    if (_filter == f.$1) return;
                    setState(() => _filter = f.$1);
                    if (_query.isNotEmpty) _search(_query);
                  },
                ),
              );
            },
          ),
        ),
        Expanded(child: _body(context, entries, pad)),
      ]),
    );
  }

  Widget _body(BuildContext context,
      List<({String kind, Object? data})> entries,
      EdgeInsets pad) {
    if (_typing && _suggestions.isNotEmpty) {
      return ListView.builder(
        padding: EdgeInsets.only(bottom: pad.bottom + 24),
        itemCount: _suggestions.length,
        itemBuilder: (context, i) => ListTile(
          leading: const Icon(Icons.search, size: 20),
          title: Text(_suggestions[i], maxLines: 1,
              overflow: TextOverflow.ellipsis),
          onTap: () {
            _text.text = _suggestions[i];
            _search(_suggestions[i]);
          },
        ),
      );
    }
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_failed) {
      return Center(child: Column(mainAxisSize: MainAxisSize.min,
          children: [
        Text(_page == null
            ? tr('Music source is not reachable yet')
            : tr('No results')),
        const SizedBox(height: 10),
        FilledButton(
            onPressed: () => _search(_query),
            child: Text(tr('Retry'))),
      ]));
    }
    if (entries.isEmpty) {
      return Center(child: Text(
          tr('Search music, or paste a playlist link'),
          style: TextStyle(color: Theme.of(context)
              .colorScheme.onSurfaceVariant)));
    }
    return ListView.builder(
      controller: _scroll,
      physics: const BouncingScrollPhysics(),
      padding: EdgeInsets.only(bottom: pad.bottom + 90),
      itemCount: entries.length + 1,
      itemBuilder: (context, i) {
        if (i == entries.length) {
          return _more
              ? const Padding(padding: EdgeInsets.all(20),
                  child: Center(child: CircularProgressIndicator()))
              : const SizedBox(height: 8);
        }
        // Rows build only when visible: infinite result, no jank.
        final e = entries[i];
        return switch (e.kind) {
          'header' => Padding(
              padding: const EdgeInsets.fromLTRB(16, 20, 16, 6),
              child: Text(tr(e.data as String),
                  style: const TextStyle(fontSize: 18,
                      fontWeight: FontWeight.w800))),
          'top' => _topCard(context, e.data as MusicTop),
          'song' || 'video' =>
            _songRow(context, e.data as MusicSong),
          'artist' => _artistRow(context, e.data as MusicArtist),
          _ => _collectionRow(context, e.data as MusicCollection),
        };
      },
    );
  }

  List<({String kind, Object? data})> _entries(BuildContext context) {
    final p = _page;
    if (p == null) return const [];
    final out = <({String kind, Object? data})>[];
    void section(String title, String kind, List<Object> rows) {
      if (rows.isEmpty) return;
      if (_filter == 'all') out.add((kind: 'header', data: title));
      out.addAll([for (final r in rows) (kind: kind, data: r)]);
    }
    if (p.top != null && _filter == 'all') {
      out.add((kind: 'top', data: p.top));
    }
    section('Songs', 'song', p.songs);
    section('Albums', 'album', p.albums);
    section('Artists', 'artist', p.artists);
    section('Playlists', 'playlist', p.playlists);
    section('Videos', 'video', p.videos);
    return out;
  }

  Widget _cover(BuildContext context, String url, double size,
      {bool circle = false}) {
    final radius = circle ? size / 2 : 10.0;
    final fallback = Container(
      width: size, height: size,
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Icon(circle ? Icons.person : Icons.music_note,
          size: size * 0.45),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: url.isEmpty
          ? fallback
          : Image.network(url, width: size, height: size,
              fit: BoxFit.cover,
              cacheWidth: (size * 2).round(),
              cacheHeight: (size * 2).round(),
              errorBuilder: (_, __, ___) => fallback),
    );
  }

  String _dur(int sec) {
    if (sec <= 0) return '';
    final h = sec ~/ 3600, m = (sec % 3600) ~/ 60, s = sec % 60;
    final ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$ss'
        : '$m:$ss';
  }

  Widget _topCard(BuildContext context, MusicTop t) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
        child: GestureDetector(
          onTap: () => _openMusicItem(context, MusicCollection(
              id: t.id, title: t.title, subtitle: t.subtitle,
              cover: t.cover, kind: t.kind)),
          child: _MusicGlass(radius: 20, blur: 8, child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(children: [
            _cover(context, t.cover, 92,
                circle: t.kind == 'artist'),
            const SizedBox(width: 14),
            Expanded(child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(tr('Top result'), style: TextStyle(
                      fontSize: 12, fontWeight: FontWeight.w700,
                      color: Theme.of(context)
                          .colorScheme.onSurfaceVariant)),
                  const SizedBox(height: 4),
                  Text(t.title, maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 19,
                          fontWeight: FontWeight.w800)),
                  if (t.subtitle.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(t.subtitle, maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: Theme.of(context)
                            .colorScheme.onSurfaceVariant)),
                  ],
                ])),
          ]),
        ))),
      );

  Widget _songRow(BuildContext context, MusicSong s) =>
      RepaintBoundary(child: ListTile(
        onTap: () {
          final songs = _page?.songs ?? const <MusicSong>[];
          final videos = _page?.videos ?? const <MusicSong>[];
          final q = videos.contains(s) && !songs.contains(s)
              ? videos : songs;
          MusicPlayer.instance.playQueue(
              q.isEmpty ? [s] : q, q.indexOf(s).clamp(0, 9999));
        },
        leading: _cover(context, s.cover, 52),
        title: Text(s.title, maxLines: 1,
            overflow: TextOverflow.ellipsis),
        subtitle: Text(
            [s.artist, s.album].where((e) => e.isNotEmpty).join(' • '),
            maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          if (_dur(s.durationSec).isNotEmpty)
            Text(_dur(s.durationSec), style: TextStyle(
                color: Theme.of(context)
                    .colorScheme.onSurfaceVariant)),
          IconButton(
            icon: const Icon(Icons.more_vert, size: 20),
            onPressed: () => showMusicSongMenu(context, s),
          ),
        ]),
      ));

  Widget _collectionRow(BuildContext context, MusicCollection c) =>
      RepaintBoundary(child: ListTile(
        onTap: () => _openMusicItem(context, c),
        leading: _cover(context, c.cover, 52),
        title: Text(c.title, maxLines: 1,
            overflow: TextOverflow.ellipsis),
        subtitle: c.subtitle.isEmpty
            ? null
            : Text(c.subtitle, maxLines: 1,
                overflow: TextOverflow.ellipsis),
      ));

  Widget _artistRow(BuildContext context, MusicArtist a) =>
      RepaintBoundary(child: ListTile(
        onTap: () => _openArtist(context, a.id,
            name: a.name, cover: a.cover),
        leading: _cover(context, a.cover, 52, circle: true),
        title: Text(a.name, maxLines: 1,
            overflow: TextOverflow.ellipsis),
        subtitle: Text(tr('Artist')),
      ));
}

/// Part 4 Playlist/Album/Single page: big cover, kind label,
/// source/count/duration/year line, save-to-library (real local
/// toggle), Filter search inside the list, numbered song rows,
/// Featured on / Fans might also like rails, infinite songs.
/// Play/Shuffle/queue arrive with the player (Part 6) and the
/// artist page in Part 5 — no fake/dead buttons before then.
class MusicCollectionScreen extends StatefulWidget {
  const MusicCollectionScreen({super.key, required this.id,
    required this.kind, this.title = '', this.cover = ''});
  final String id, kind, title, cover;
  @override
  State<MusicCollectionScreen> createState() =>
      _MusicCollectionState();
}

class _MusicCollectionState extends State<MusicCollectionScreen> {
  final _scroll = ScrollController();
  final _filterCtl = TextEditingController();
  MusicDetail? _d;
  String _filter = '';
  bool _loading = true, _more = false, _failed = false, _saved = false;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _load();
    _loadSaved();
  }

  @override
  void dispose() { _scroll.dispose(); _filterCtl.dispose(); super.dispose(); }

  void _onScroll() {
    if (!_scroll.hasClients || _more || _d?.continuation == null) return;
    if (_scroll.position.pixels >
        _scroll.position.maxScrollExtent - 700) _loadMore();
  }

  Future<void> _loadSaved() async {
    try {
      final raw = await getPref('musicSavedCollections');
      if (mounted) {
        setState(() => _saved =
            (raw ?? '').split(',').contains(widget.id));
      }
    } catch (_) {/* save state is best-effort */}
  }

  Future<void> _toggleSave() async {
    final next = !_saved;
    setState(() => _saved = next);
    try {
      final raw = await getPref('musicSavedCollections') ?? '';
      final ids = raw.split(',').where((e) => e.isNotEmpty).toSet();
      next ? ids.add(widget.id) : ids.remove(widget.id);
      await setPref('musicSavedCollections', ids.join(','));
      // Part 9: keep title/cover too, Library lists real rows.
      final items = [for (final e in await _loadSavedCollections())
        if (e.id != widget.id) e];
      if (next) {
        items.insert(0, MusicCollection(
            id: widget.id, kind: _d?.kind ?? widget.kind,
            title: (_d?.title.isNotEmpty ?? false)
                ? _d!.title : widget.title,
            subtitle: _d?.subtitle ?? '',
            cover: (_d?.cover.isNotEmpty ?? false)
                ? _d!.cover : widget.cover));
      }
      await setPref('musicSavedCollectionItems',
          jsonEncode([for (final e in items) e.toJson()]));
    } catch (_) {/* toggle still reflects this session */}
  }

  Future<void> _load() async {
    setState(() { _loading = true; _failed = false; });
    try {
      final d = await MusicFetch.collection(widget.id, widget.kind);
      if (!mounted) return;
      setState(() { _d = d; _loading = false; _failed = d.isEmpty; });
    } catch (_) {
      if (mounted) setState(() { _loading = false; _failed = true; });
    }
  }

  Future<void> _loadMore() async {
    final cont = _d?.continuation;
    if (cont == null) return;
    setState(() => _more = true);
    try {
      final p = await MusicFetch.collection(widget.id, widget.kind,
          continuation: cont);
      if (!mounted) return;
      final old = _d!;
      final seen = {for (final e in old.songs) e.id};
      setState(() {
        _d = MusicDetail(
          id: old.id, title: old.title, kind: old.kind,
          subtitle: old.subtitle, cover: old.cover,
          description: old.description,
          songs: [...old.songs,
            for (final e in p.songs) if (seen.add(e.id)) e],
          sections: old.sections,
          artistId: old.artistId, artistName: old.artistName,
          continuation: p.songs.isEmpty ? null : p.continuation,
        );
        _more = false;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) => _onScroll());
    } catch (_) {
      if (mounted) setState(() => _more = false);
    }
  }

  List<MusicSong> get _shown {
    final songs = _d?.songs ?? const <MusicSong>[];
    if (_filter.isEmpty) return songs;
    final q = _filter.toLowerCase();
    return [for (final s in songs)
      if (s.title.toLowerCase().contains(q) ||
          s.artist.toLowerCase().contains(q)) s];
  }

  String _totalDur(List<MusicSong> songs) {
    final sec = songs.fold<int>(0, (a, s) => a + s.durationSec);
    if (sec <= 0) return '';
    final h = sec ~/ 3600, m = (sec % 3600) ~/ 60;
    return h > 0 ? '$h hr $m min' : '$m min';
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final d = _d;
    final shown = _shown;
    // Header + filter + songs + rails in one lazy list.
    final rails = d?.sections ?? const <MusicSection>[];
    return Scaffold(
      body: ListView.builder(
        controller: _scroll,
        physics: const BouncingScrollPhysics(),
        padding: EdgeInsets.fromLTRB(0, pad.top + 10, 0, pad.bottom + 90),
        itemCount: 2 + shown.length + rails.length + 1,
        itemBuilder: (context, i) {
          if (i == 0) return _head(context, d);
          if (i == 1) return _filterBar(context);
          if (i < 2 + shown.length) {
            return _row(context, shown[i - 2], i - 1);
          }
          final r = i - 2 - shown.length;
          if (r < rails.length) return _rail(context, rails[r]);
          return _footer(context);
        },
      ),
    );
  }

  Widget _head(BuildContext context, MusicDetail? d) {
    final title = (d?.title.isNotEmpty ?? false) ? d!.title : widget.title;
    final cover = (d?.cover.isNotEmpty ?? false) ? d!.cover : widget.cover;
    final kind = (d?.kind ?? widget.kind).toUpperCase();
    final meta = [
      if ((d?.subtitle ?? '').isNotEmpty) d!.subtitle,
      if (d != null && d.songs.isNotEmpty)
        '${d.songs.length} ${tr('songs')}',
      if (d != null) _totalDur(d.songs),
    ].where((e) => e.isNotEmpty).join(' • ');
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start,
          children: [
        Row(children: [
          IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: () => Navigator.of(context).pop(),
          ),
          const Spacer(),
          IconButton(
            icon: Icon(_saved
                ? Icons.bookmark : Icons.bookmark_border),
            tooltip: tr(_saved ? 'Saved' : 'Save to library'),
            onPressed: _toggleSave,
          ),
        ]),
        Center(child: ClipRRect(
          borderRadius: BorderRadius.circular(20),
          child: cover.isEmpty
              ? Container(width: 220, height: 220,
                  color: Theme.of(context)
                      .colorScheme.surfaceContainerHighest,
                  child: const Icon(Icons.music_note, size: 72))
              : Image.network(cover, width: 220, height: 220,
                  fit: BoxFit.cover, cacheWidth: 440, cacheHeight: 440,
                  errorBuilder: (_, __, ___) => Container(
                      width: 220, height: 220,
                      color: Theme.of(context)
                          .colorScheme.surfaceContainerHighest,
                      child: const Icon(Icons.music_note, size: 72))),
        )),
        const SizedBox(height: 16),
        Text(tr(kind), style: TextStyle(fontSize: 12,
            fontWeight: FontWeight.w800, letterSpacing: 1.2,
            color: Theme.of(context).colorScheme.onSurfaceVariant)),
        const SizedBox(height: 4),
        Text(title, style: const TextStyle(
            fontSize: 26, fontWeight: FontWeight.w800)),
        if (meta.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(meta, style: TextStyle(color: Theme.of(context)
              .colorScheme.onSurfaceVariant)),
        ],
        if ((d?.artistId ?? '').isNotEmpty) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: () => _openArtist(context, d!.artistId,
                name: d.artistName),
            icon: const Icon(Icons.person, size: 18),
            label: Text(d!.artistName.isEmpty
                ? tr('Artist') : d.artistName),
          ),
        ],
        if ((d?.description ?? '').isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(d!.description, maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: Theme.of(context)
                  .colorScheme.onSurfaceVariant)),
        ],
        if (d != null && d.songs.isNotEmpty) ...[
          const SizedBox(height: 16),
          Row(children: [
            Expanded(child: FilledButton.icon(
              onPressed: () =>
                  MusicPlayer.instance.playQueue(d.songs, 0),
              icon: const Icon(Icons.play_arrow),
              label: Text(tr('Play')),
            )),
            const SizedBox(width: 12),
            Expanded(child: FilledButton.tonalIcon(
              onPressed: () => MusicPlayer.instance
                  .playQueue(d.songs, 0, shuffleFirst: true),
              icon: const Icon(Icons.shuffle),
              label: Text(tr('Shuffle')),
            )),
          ]),
        ],
      ]),
    );
  }

  Widget _filterBar(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 6),
        child: _MusicGlass(radius: 999, blur: 8, child: TextField(
          controller: _filterCtl,
          onChanged: (v) => setState(() => _filter = v.trim()),
          decoration: InputDecoration(
            hintText: tr('Filter'),
            prefixIcon: const Icon(Icons.search, size: 20),
            suffixIcon: VoiceMicButton(
                controller: _filterCtl,
                mode: VoiceMode.search,
                size: 34,
                iconSize: 19,
                onSearch: (v) => setState(() => _filter = v.trim())),
            border: InputBorder.none,
            filled: false,
            contentPadding: const EdgeInsets.symmetric(
                horizontal: 16, vertical: 12),
          ),
        )),
      );

  String _dur(int sec) {
    if (sec <= 0) return '';
    final h = sec ~/ 3600, m = (sec % 3600) ~/ 60, s = sec % 60;
    final ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$ss' : '$m:$ss';
  }

  Widget _row(BuildContext context, MusicSong s, int n) =>
      RepaintBoundary(child: ListTile(
        onTap: () => MusicPlayer.instance
            .playQueue(_shown, _shown.indexOf(s).clamp(0, 9999)),
        leading: Row(mainAxisSize: MainAxisSize.min, children: [
          SizedBox(width: 28, child: Text('$n',
              textAlign: TextAlign.center,
              style: TextStyle(color: Theme.of(context)
                  .colorScheme.onSurfaceVariant))),
          const SizedBox(width: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: s.cover.isEmpty
                ? Container(width: 52, height: 52,
                    color: Theme.of(context)
                        .colorScheme.surfaceContainerHighest,
                    child: const Icon(Icons.music_note))
                : Image.network(s.cover, width: 52, height: 52,
                    fit: BoxFit.cover, cacheWidth: 104, cacheHeight: 104,
                    errorBuilder: (_, __, ___) => Container(
                        width: 52, height: 52,
                        color: Theme.of(context)
                            .colorScheme.surfaceContainerHighest,
                        child: const Icon(Icons.music_note))),
          ),
        ]),
        title: Text(s.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(
            [s.artist, s.album].where((e) => e.isNotEmpty).join(' • '),
            maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          if (_dur(s.durationSec).isNotEmpty)
            Text(_dur(s.durationSec), style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant)),
          IconButton(
            icon: const Icon(Icons.more_vert, size: 20),
            onPressed: () => showMusicSongMenu(context, s),
          ),
        ]),
      ));

  Widget _rail(BuildContext context, MusicSection s) {
    if (s.items.isEmpty) return const SizedBox.shrink();
    return RepaintBoundary(child: Column(
        crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 22, 16, 10),
        child: Text(s.title, maxLines: 1, overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 19,
                fontWeight: FontWeight.w800)),
      ),
      SizedBox(
        height: 196,
        child: ListView.builder(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          itemCount: s.items.length,
          itemBuilder: (context, i) {
            final c = s.items[i];
            return Padding(
              padding: const EdgeInsets.only(right: 12),
              child: GestureDetector(
                onTap: () => _openMusicItem(context, c),
                child: SizedBox(width: 148, child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    child: c.cover.isEmpty
                        ? Container(width: 148, height: 148,
                            color: Theme.of(context)
                                .colorScheme.surfaceContainerHighest,
                            child: const Icon(Icons.music_note, size: 40))
                        : Image.network(c.cover, width: 148, height: 148,
                            fit: BoxFit.cover,
                            cacheWidth: 296, cacheHeight: 296,
                            errorBuilder: (_, __, ___) => Container(
                                width: 148, height: 148,
                                color: Theme.of(context)
                                    .colorScheme.surfaceContainerHighest,
                                child: const Icon(Icons.music_note,
                                    size: 40))),
                  ),
                  const SizedBox(height: 8),
                  Text(c.title, maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                  if (c.subtitle.isNotEmpty)
                    Text(c.subtitle, maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color:
                            Theme.of(context)
                                .colorScheme.onSurfaceVariant)),
                ])),
              ),
            );
          },
        ),
      ),
    ]));
  }

  Widget _footer(BuildContext context) {
    if (_loading) return const Padding(padding: EdgeInsets.all(28),
        child: Center(child: CircularProgressIndicator()));
    if (_failed) return Padding(
        padding: const EdgeInsets.all(28),
        child: Column(children: [
          Text(tr('Music source is not reachable yet')),
          const SizedBox(height: 10),
          FilledButton(onPressed: _load, child: Text(tr('Retry'))),
        ]));
    if (_more) return const Padding(padding: EdgeInsets.all(20),
        child: Center(child: CircularProgressIndicator()));
    return const SizedBox(height: 8);
  }
}

void _openCollection(BuildContext context, MusicCollection c) {
  if (c.id.isEmpty) {
    Navigator.of(context).push(MaterialPageRoute(
        builder: (_) =>
            MusicSearchScreen(initialQuery: c.title)));
    return;
  }
  Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => MusicCollectionScreen(
          id: c.id, kind: c.kind, title: c.title, cover: c.cover)));
}

/// Part 5 Artist page: big photo, ARTIST label, name,
/// monthly audience, Follow (real local toggle), Popular
/// numbered list, All songs, Releases (All / Singles & EPs),
/// Videos, Playlists, Fans might also like (circle), About
/// with Read more. Play/Shuffle (Part 6) + Radio (Part 8, seeded by the
/// artist's top popular song).
class MusicArtistScreen extends StatefulWidget {
  const MusicArtistScreen({super.key, required this.id,
    this.name = '', this.cover = ''});
  final String id, name, cover;
  @override
  State<MusicArtistScreen> createState() => _MusicArtistState();
}

class _MusicArtistState extends State<MusicArtistScreen> {
  MusicArtistDetail? _d;
  bool _loading = true, _failed = false, _following = false;
  bool _aboutOpen = false;
  String _releaseFilter = 'all'; // all | singles

  @override
  void initState() {
    super.initState();
    _load();
    _loadFollow();
  }

  Future<void> _loadFollow() async {
    try {
      final raw = await getPref('musicFollowedArtists');
      if (mounted) {
        setState(() => _following =
            (raw ?? '').split(',').contains(widget.id));
      }
    } catch (_) {/* follow state is best-effort */}
  }

  Future<void> _toggleFollow() async {
    final next = !_following;
    setState(() => _following = next);
    try {
      final raw = await getPref('musicFollowedArtists') ?? '';
      final ids = raw.split(',').where((e) => e.isNotEmpty).toSet();
      next ? ids.add(widget.id) : ids.remove(widget.id);
      await setPref('musicFollowedArtists', ids.join(','));
      // Part 9: keep name/cover too, Library lists real rows.
      final items = [for (final e in await _loadFollowedArtists())
        if (e.id != widget.id) e];
      if (next) {
        items.insert(0, MusicArtist(
            id: widget.id,
            name: (_d?.name.isNotEmpty ?? false) ? _d!.name : widget.name,
            cover: (_d?.cover.isNotEmpty ?? false)
                ? _d!.cover : widget.cover));
      }
      await setPref('musicFollowedArtistItems',
          jsonEncode([for (final e in items) e.toJson()]));
    } catch (_) {/* toggle still reflects this session */}
  }

  Future<void> _load() async {
    setState(() { _loading = true; _failed = false; });
    try {
      final d = await MusicFetch.artist(widget.id);
      if (!mounted) return;
      setState(() { _d = d; _loading = false; _failed = d.isEmpty; });
    } catch (_) {
      if (mounted) setState(() { _loading = false; _failed = true; });
    }
  }

  bool _isReleases(MusicSection s) =>
      RegExp(r'release|album|single', caseSensitive: false)
          .hasMatch(s.title);

  List<MusicCollection> _releaseItems(MusicSection s) {
    if (_releaseFilter == 'all') return s.items;
    return [for (final c in s.items)
      if (RegExp(r'single|\bep\b', caseSensitive: false)
          .hasMatch('${c.kind} ${c.subtitle}')) c];
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final d = _d;
    final popular = d?.popular ?? const <MusicSong>[];
    final sections = d?.sections ?? const <MusicSection>[];
    // header, popular head+rows, all-songs, sections, about, footer
    return Scaffold(
      body: ListView.builder(
        physics: const BouncingScrollPhysics(),
        padding: EdgeInsets.fromLTRB(0, pad.top + 10, 0, pad.bottom + 90),
        itemCount: 1 +
            (popular.isEmpty ? 0 : 1 + popular.length) +
            ((d?.allSongsId ?? '').isEmpty ? 0 : 1) +
            sections.length +
            ((d?.description ?? '').isEmpty ? 0 : 1) + 1,
        itemBuilder: (context, i) {
          var at = i;
          if (at == 0) return _head(context, d);
          at -= 1;
          if (popular.isNotEmpty) {
            if (at == 0) return _sectionTitle(context, 'Popular');
            at -= 1;
            if (at < popular.length) {
              return _songRow(context, popular[at], at + 1);
            }
            at -= popular.length;
          }
          if ((d?.allSongsId ?? '').isNotEmpty) {
            if (at == 0) {
              return Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                child: OutlinedButton(
                  onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute(builder: (_) =>
                          MusicCollectionScreen(
                              id: d!.allSongsId, kind: 'playlist',
                              title: tr('All songs')))),
                  child: Text(tr('All songs')),
                ),
              );
            }
            at -= 1;
          }
          if (at < sections.length) {
            return _rail(context, sections[at]);
          }
          at -= sections.length;
          if ((d?.description ?? '').isNotEmpty && at == 0) {
            return _about(context, d!);
          }
          return _footer(context);
        },
      ),
    );
  }

  Widget _sectionTitle(BuildContext context, String t) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 22, 16, 6),
        child: Text(tr(t), style: const TextStyle(
            fontSize: 19, fontWeight: FontWeight.w800)),
      );

  Widget _head(BuildContext context, MusicArtistDetail? d) {
    final name = (d?.name.isNotEmpty ?? false) ? d!.name : widget.name;
    final cover = (d?.cover.isNotEmpty ?? false) ? d!.cover : widget.cover;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start,
          children: [
        Row(children: [
          IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: () => Navigator.of(context).pop(),
          ),
          const Spacer(),
          FilledButton.tonal(
            onPressed: _toggleFollow,
            child: Text(tr(_following ? 'Following' : 'Follow')),
          ),
        ]),
        Center(child: ClipOval(
          child: cover.isEmpty
              ? Container(width: 200, height: 200,
                  color: Theme.of(context)
                      .colorScheme.surfaceContainerHighest,
                  child: const Icon(Icons.person, size: 72))
              : Image.network(cover, width: 200, height: 200,
                  fit: BoxFit.cover, cacheWidth: 400, cacheHeight: 400,
                  errorBuilder: (_, __, ___) => Container(
                      width: 200, height: 200,
                      color: Theme.of(context)
                          .colorScheme.surfaceContainerHighest,
                      child: const Icon(Icons.person, size: 72))),
        )),
        const SizedBox(height: 16),
        Text(tr('ARTIST'), style: TextStyle(fontSize: 12,
            fontWeight: FontWeight.w800, letterSpacing: 1.2,
            color: Theme.of(context).colorScheme.onSurfaceVariant)),
        const SizedBox(height: 4),
        Text(name, style: const TextStyle(
            fontSize: 28, fontWeight: FontWeight.w800)),
        if ((d?.subtitle ?? '').isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(d!.subtitle, style: TextStyle(color: Theme.of(context)
              .colorScheme.onSurfaceVariant)),
        ],
        if (d != null && d.popular.isNotEmpty) ...[
          const SizedBox(height: 16),
          Row(children: [
            Expanded(child: FilledButton.icon(
              onPressed: () =>
                  MusicPlayer.instance.playQueue(d.popular, 0),
              icon: const Icon(Icons.play_arrow),
              label: Text(tr('Play')),
            )),
            const SizedBox(width: 12),
            Expanded(child: FilledButton.tonalIcon(
              onPressed: () => MusicPlayer.instance
                  .playQueue(d.popular, 0, shuffleFirst: true),
              icon: const Icon(Icons.shuffle),
              label: Text(tr('Shuffle')),
            )),
            const SizedBox(width: 12),
            Expanded(child: FilledButton.tonalIcon(
              onPressed: () async {
                final ok = await MusicPlayer.instance
                    .startRadio(d.popular.first);
                if (!ok && context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text(tr(
                          'Radio is not available for this song'))));
                }
              },
              icon: const Icon(Icons.radio),
              label: Text(tr('Radio')),
            )),
          ]),
        ],
      ]),
    );
  }

  String _dur(int sec) {
    if (sec <= 0) return '';
    final h = sec ~/ 3600, m = (sec % 3600) ~/ 60, s = sec % 60;
    final ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$ss' : '$m:$ss';
  }

  Widget _songRow(BuildContext context, MusicSong s, int n) =>
      RepaintBoundary(child: ListTile(
        onTap: () => MusicPlayer.instance.playQueue(
            _d?.popular ?? [s], (n - 1).clamp(0, 9999)),
        leading: Row(mainAxisSize: MainAxisSize.min, children: [
          SizedBox(width: 28, child: Text('$n',
              textAlign: TextAlign.center,
              style: TextStyle(color: Theme.of(context)
                  .colorScheme.onSurfaceVariant))),
          const SizedBox(width: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: s.cover.isEmpty
                ? Container(width: 52, height: 52,
                    color: Theme.of(context)
                        .colorScheme.surfaceContainerHighest,
                    child: const Icon(Icons.music_note))
                : Image.network(s.cover, width: 52, height: 52,
                    fit: BoxFit.cover, cacheWidth: 104, cacheHeight: 104,
                    errorBuilder: (_, __, ___) => Container(
                        width: 52, height: 52,
                        color: Theme.of(context)
                            .colorScheme.surfaceContainerHighest,
                        child: const Icon(Icons.music_note))),
          ),
        ]),
        title: Text(s.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(
            [s.artist, s.album].where((e) => e.isNotEmpty).join(' • '),
            maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          if (_dur(s.durationSec).isNotEmpty)
            Text(_dur(s.durationSec), style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant)),
          IconButton(
            icon: const Icon(Icons.more_vert, size: 20),
            onPressed: () => showMusicSongMenu(context, s),
          ),
        ]),
      ));

  Widget _rail(BuildContext context, MusicSection s) {
    final releases = _isReleases(s);
    final items = releases ? _releaseItems(s) : s.items;
    if (s.items.isEmpty) return const SizedBox.shrink();
    return RepaintBoundary(child: Column(
        crossAxisAlignment: CrossAxisAlignment.start, children: [
      _sectionTitle(context, s.title),
      if (releases)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Row(children: [
            ChoiceChip(
              label: Text(tr('All')),
              selected: _releaseFilter == 'all',
              onSelected: (_) =>
                  setState(() => _releaseFilter = 'all'),
            ),
            const SizedBox(width: 8),
            ChoiceChip(
              label: Text(tr('Singles & EPs')),
              selected: _releaseFilter == 'singles',
              onSelected: (_) =>
                  setState(() => _releaseFilter = 'singles'),
            ),
          ]),
        ),
      if (items.isEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: Text(tr('No results'), style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant)),
        )
      else
        SizedBox(
          height: 196,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: items.length,
            itemBuilder: (context, i) => _card(context, items[i]),
          ),
        ),
    ]));
  }

  Widget _card(BuildContext context, MusicCollection c) {
    final circle = c.kind == 'artist';
    return Padding(
      padding: const EdgeInsets.only(right: 12),
      child: GestureDetector(
        onTap: () => _openMusicItem(context, c),
        child: SizedBox(width: 148, child: Column(
            crossAxisAlignment: CrossAxisAlignment.start, children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(circle ? 74 : 16),
            child: c.cover.isEmpty
                ? Container(width: 148, height: 148,
                    color: Theme.of(context)
                        .colorScheme.surfaceContainerHighest,
                    child: Icon(circle ? Icons.person : Icons.music_note,
                        size: 40))
                : Image.network(c.cover, width: 148, height: 148,
                    fit: BoxFit.cover, cacheWidth: 296, cacheHeight: 296,
                    errorBuilder: (_, __, ___) => Container(
                        width: 148, height: 148,
                        color: Theme.of(context)
                            .colorScheme.surfaceContainerHighest,
                        child: Icon(
                            circle ? Icons.person : Icons.music_note,
                            size: 40))),
          ),
          const SizedBox(height: 8),
          Text(c.title, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w700)),
          if (c.subtitle.isNotEmpty)
            Text(c.subtitle, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: Theme.of(context)
                    .colorScheme.onSurfaceVariant)),
        ])),
      ),
    );
  }

  Widget _about(BuildContext context, MusicArtistDetail d) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start,
            children: [
          _sectionTitle(context, 'About'),
          if (d.subtitle.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(d.subtitle, style: const TextStyle(
                  fontWeight: FontWeight.w700)),
            ),
            const SizedBox(height: 6),
          ],
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(d.description,
                maxLines: _aboutOpen ? null : 4,
                overflow: _aboutOpen
                    ? TextOverflow.visible : TextOverflow.ellipsis,
                style: TextStyle(color: Theme.of(context)
                    .colorScheme.onSurfaceVariant)),
          ),
          TextButton(
            onPressed: () => setState(() => _aboutOpen = !_aboutOpen),
            child: Text(tr(_aboutOpen ? 'Read less' : 'Read more')),
          ),
        ]),
      );

  Widget _footer(BuildContext context) {
    if (_loading) return const Padding(padding: EdgeInsets.all(28),
        child: Center(child: CircularProgressIndicator()));
    if (_failed) return Padding(
        padding: const EdgeInsets.all(28),
        child: Column(children: [
          Text(tr('Music source is not reachable yet')),
          const SizedBox(height: 10),
          FilledButton(onPressed: _load, child: Text(tr('Retry'))),
        ]));
    return const SizedBox(height: 8);
  }
}

void _openArtist(BuildContext context, String id,
    {String name = '', String cover = ''}) {
  if (id.isEmpty) {
    Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => MusicSearchScreen(initialQuery: name)));
    return;
  }
  Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => MusicArtistScreen(id: id, name: name, cover: cover)));
}

/// Rail/card tap by kind: artist -> artist page, album/
/// playlist/single/ep -> collection page, song/video rows
/// wait for the player (Part 6), never a dead open.
void _openMusicItem(BuildContext context, MusicCollection c) {
  if (c.kind == 'artist') {
    _openArtist(context, c.id, name: c.title, cover: c.cover);
  } else if (c.kind == 'album' || c.kind == 'playlist' ||
      c.kind == 'single' || c.kind == 'ep') {
    _openCollection(context, c);
  } else if (c.kind == 'song' || c.kind == 'video') {
    if (c.id.isEmpty) {
      Navigator.of(context).push(MaterialPageRoute(
          builder: (_) =>
              MusicSearchScreen(initialQuery: c.title)));
      return;
    }
    final parts = c.subtitle.split('•').map((e) => e.trim()).toList();
    MusicPlayer.instance.playQueue([
      MusicSong(id: c.id, title: c.title,
          artist: parts.length > 1 &&
                  (parts[0].toLowerCase() == 'song' ||
                      parts[0].toLowerCase() == 'video')
              ? parts[1] : (parts.isEmpty ? '' : parts[0]),
          cover: c.cover),
    ], 0);
  } else {
    Navigator.of(context).push(MaterialPageRoute(
        builder: (_) =>
            MusicSearchScreen(initialQuery: c.title)));
  }
}

/// ---- Part 9 Library / History / Liked (device only) ----
/// No account sync exists for Music yet: playlists, saved
/// albums/playlists, followed artists, liked songs and
/// history all live on this device, and the pages say so.
Future<List<MusicCollection>> _loadSavedCollections() async {
  try {
    final raw = await getPref('musicSavedCollectionItems');
    if (raw == null || raw.isEmpty) return const [];
    return [for (final e in jsonDecode(raw) as List)
      if (e is Map) MusicCollection.fromJson(e, 'playlist')];
  } catch (_) {
    return const [];
  }
}

Future<List<MusicArtist>> _loadFollowedArtists() async {
  try {
    final raw = await getPref('musicFollowedArtistItems');
    if (raw == null || raw.isEmpty) return const [];
    return [for (final e in jsonDecode(raw) as List)
      if (e is Map) MusicArtist.fromJson(e)];
  } catch (_) {
    return const [];
  }
}

Future<void> _unsaveCollection(String id) async {
  final ids = ((await getPref('musicSavedCollections')) ?? '')
      .split(',').where((e) => e.isNotEmpty && e != id);
  await setPref('musicSavedCollections', ids.join(','));
  await setPref('musicSavedCollectionItems', jsonEncode([
    for (final e in await _loadSavedCollections())
      if (e.id != id) e.toJson(),
  ]));
}

Future<void> _unfollowArtist(String id) async {
  final ids = ((await getPref('musicFollowedArtists')) ?? '')
      .split(',').where((e) => e.isNotEmpty && e != id);
  await setPref('musicFollowedArtists', ids.join(','));
  await setPref('musicFollowedArtistItems', jsonEncode([
    for (final e in await _loadFollowedArtists())
      if (e.id != id) e.toJson(),
  ]));
}

Widget _musicCover(BuildContext context, String url, double size,
        {bool circle = false}) =>
    ClipRRect(
      borderRadius: BorderRadius.circular(circle ? size / 2 : 12),
      child: url.isEmpty
          ? Container(width: size, height: size,
              color: Theme.of(context)
                  .colorScheme.surfaceContainerHighest,
              child: Icon(circle ? Icons.person : Icons.music_note,
                  size: size * 0.4))
          : Image.network(url, width: size, height: size,
              fit: BoxFit.cover,
              cacheWidth: (size * 2).round(),
              cacheHeight: (size * 2).round(),
              errorBuilder: (_, __, ___) => Container(
                  width: size, height: size,
                  color: Theme.of(context)
                      .colorScheme.surfaceContainerHighest,
                  child: Icon(circle ? Icons.person : Icons.music_note,
                      size: size * 0.4))),
    );

String _musicDur(int sec) {
  if (sec <= 0) return '';
  final h = sec ~/ 3600, m = (sec % 3600) ~/ 60, s = sec % 60;
  final ss = s.toString().padLeft(2, '0');
  return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$ss' : '$m:$ss';
}

/// Shared song row for Library/History/Liked/own playlist.
/// Tap plays [queue] from this song; … opens the Part 7 menu.
Widget _librarySongRow(BuildContext context, MusicSong s,
        List<MusicSong> queue, int at,
        {Widget? trailing}) =>
    RepaintBoundary(child: ListTile(
      onTap: () => MusicPlayer.instance.playQueue(queue, at),
      leading: _musicCover(context, s.cover, 52),
      title: Text(s.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
          [s.artist, s.album].where((e) => e.isNotEmpty).join(' • '),
          maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: trailing ??
          Row(mainAxisSize: MainAxisSize.min, children: [
            if (_musicDur(s.durationSec).isNotEmpty)
              Text(_musicDur(s.durationSec), style: TextStyle(
                  color: Theme.of(context)
                      .colorScheme.onSurfaceVariant)),
            IconButton(
              icon: const Icon(Icons.more_vert, size: 20),
              onPressed: () => showMusicSongMenu(context, s),
            ),
          ]),
    ));

Widget _libraryHead(BuildContext context, String title,
        {List<Widget> actions = const [], String subtitle = ''}) =>
    Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start,
          children: [
        Row(children: [
          IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: () => Navigator.of(context).pop(),
          ),
          const Spacer(),
          ...actions,
        ]),
        Text(tr(title), style: const TextStyle(
            fontSize: 28, fontWeight: FontWeight.w800)),
        if (subtitle.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(tr(subtitle), style: TextStyle(color: Theme.of(context)
              .colorScheme.onSurfaceVariant)),
        ],
      ]),
    );

Widget _emptyNote(BuildContext context, String text) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 28, 16, 28),
      child: Center(child: Text(tr(text), style: TextStyle(
          color: Theme.of(context).colorScheme.onSurfaceVariant))),
    );

/// Library: New playlist, Playlists/Songs/Albums/Artists
/// tabs + count, Filter library, Recently added / A–Z sort,
/// Liked songs card. Songs = liked + own-playlist songs.
class MusicLibraryScreen extends StatefulWidget {
  const MusicLibraryScreen({super.key});
  @override
  State<MusicLibraryScreen> createState() => _MusicLibraryState();
}

class _MusicLibraryState extends State<MusicLibraryScreen> {
  final _filterCtl = TextEditingController();
  String _tab = 'playlists'; // playlists|songs|albums|artists
  String _filter = '';
  bool _az = false; // false = Recently added
  bool _loading = true;
  List<MusicLocalPlaylist> _playlists = const [];
  List<MusicCollection> _saved = const [];
  List<MusicArtist> _artists = const [];
  List<MusicSong> _songs = const [];
  int _likedCount = 0;

  @override
  void initState() { super.initState(); _load(); }

  @override
  void dispose() { _filterCtl.dispose(); super.dispose(); }

  Future<void> _load() async {
    final playlists = await loadMusicPlaylists();
    final saved = await _loadSavedCollections();
    final artists = await _loadFollowedArtists();
    final liked = await loadMusicLikedSongs();
    final seen = <String>{};
    final songs = <MusicSong>[
      for (final s in liked) if (seen.add(s.id)) s,
      for (final p in playlists)
        for (final s in p.songs) if (seen.add(s.id)) s,
    ];
    if (!mounted) return;
    setState(() {
      _playlists = playlists;
      _saved = saved;
      _artists = artists;
      _songs = songs;
      _likedCount = MusicPlayer.instance.liked.value.length;
      _loading = false;
    });
  }

  bool _hit(String text) =>
      _filter.isEmpty || text.toLowerCase().contains(_filter);

  List<T> _sorted<T>(List<T> rows, String Function(T) name,
      int Function(T) added) {
    if (_az) {
      return [...rows]..sort((a, b) =>
          name(a).toLowerCase().compareTo(name(b).toLowerCase()));
    }
    // Recently added: newest stamp first. Index tiebreak
    // keeps unstamped rows in stored order (List.sort is
    // not stable, newest was inserted first when saved).
    final indexed = [for (var i = 0; i < rows.length; i++) (i, rows[i])];
    indexed.sort((a, b) {
      final byAdded = added(b.$2).compareTo(added(a.$2));
      return byAdded != 0 ? byAdded : a.$1.compareTo(b.$1);
    });
    return [for (final e in indexed) e.$2];
  }

  Future<void> _newPlaylist() async {
    final ctl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(tr('New playlist')),
        content: TextField(
          controller: ctl, autofocus: true,
          decoration: InputDecoration(hintText: tr('Playlist name')),
          onSubmitted: (v) => Navigator.of(dialog).pop(v.trim()),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(dialog).pop(),
              child: Text(tr('Cancel'))),
          FilledButton(
              onPressed: () =>
                  Navigator.of(dialog).pop(ctl.text.trim()),
              child: Text(tr('Create'))),
        ],
      ),
    );
    ctl.dispose();
    if (name == null || name.isEmpty || !mounted) return;
    final pl = await createMusicPlaylist(name, null);
    await _load();
    if (mounted) _openLocalPlaylist(pl);
  }

  Future<void> _openLocalPlaylist(MusicLocalPlaylist pl) async {
    await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => MusicLocalPlaylistScreen(id: pl.id)));
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final albums = [for (final e in _saved)
      if (e.kind != 'playlist') e];
    final savedPlaylists = [for (final e in _saved)
      if (e.kind == 'playlist') e];
    final tabs = <(String, String, int)>[
      ('playlists', 'Playlists',
          _playlists.length + savedPlaylists.length),
      ('songs', 'Songs', _songs.length),
      ('albums', 'Albums', albums.length),
      ('artists', 'Artists', _artists.length),
    ];
    final rows = _tabRows(savedPlaylists, albums);
    return Scaffold(
      body: ListView.builder(
        physics: const BouncingScrollPhysics(),
        padding: EdgeInsets.fromLTRB(0, pad.top + 10, 0, pad.bottom + 90),
        itemCount: 4 + rows.length,
        itemBuilder: (context, i) {
          if (i == 0) {
            return _libraryHead(context, 'Library',
                subtitle: 'Saved on this device');
          }
          if (i == 1) return _controls(context, tabs);
          if (i == 2) return _likedCard(context);
          if (i == 3) {
            if (_loading) {
              return const Padding(padding: EdgeInsets.all(28),
                  child: Center(child: CircularProgressIndicator()));
            }
            if (rows.isEmpty) {
              return _emptyNote(context, 'Nothing saved yet');
            }
            return const SizedBox(height: 4);
          }
          return rows[i - 4];
        },
      ),
    );
  }

  Widget _controls(BuildContext context,
      List<(String, String, int)> tabs) =>
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start,
            children: [
          Row(children: [
            FilledButton.icon(
              onPressed: _newPlaylist,
              icon: const Icon(Icons.add),
              label: Text(tr('New playlist')),
            ),
            const SizedBox(width: 10),
            OutlinedButton.icon(
              onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) =>
                      const MusicDownloadsScreen())),
              icon: const Icon(Icons.download_done),
              label: Text(tr('Downloads')),
            ),
          ]),
          const SizedBox(height: 12),
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                for (final t in tabs) ...[
                  ChoiceChip(
                    label: Text('${tr(t.$2)} (${t.$3})'),
                    selected: _tab == t.$1,
                    onSelected: (_) => setState(() => _tab = t.$1),
                  ),
                  const SizedBox(width: 8),
                ],
              ],
            ),
          ),
          const SizedBox(height: 10),
          Row(children: [
            Expanded(child: _MusicGlass(radius: 999, blur: 8,
                child: TextField(
              controller: _filterCtl,
              onChanged: (v) =>
                  setState(() => _filter = v.trim().toLowerCase()),
              decoration: InputDecoration(
                hintText: tr('Filter library'),
                prefixIcon: const Icon(Icons.search, size: 20),
                suffixIcon: VoiceMicButton(
                    controller: _filterCtl,
                    mode: VoiceMode.search,
                    size: 34,
                    iconSize: 19,
                    onSearch: (v) => setState(
                        () => _filter = v.trim().toLowerCase())),
                border: InputBorder.none,
                filled: false,
                contentPadding: const EdgeInsets.symmetric(
                    horizontal: 16, vertical: 12),
              ),
            ))),
            const SizedBox(width: 8),
            PopupMenuButton<bool>(
              tooltip: tr('Sort'),
              initialValue: _az,
              onSelected: (v) => setState(() => _az = v),
              itemBuilder: (_) => [
                PopupMenuItem(value: false,
                    child: Text(tr('Recently added'))),
                PopupMenuItem(value: true, child: Text(tr('A–Z'))),
              ],
              child: Chip(
                avatar: const Icon(Icons.sort, size: 18),
                label: Text(tr(_az ? 'A–Z' : 'Recently added')),
              ),
            ),
          ]),
        ]),
      );

  Widget _likedCard(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
        child: GestureDetector(
          onTap: () async {
            await Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const MusicLikedScreen()));
            _load();
          },
          child: _MusicGlass(radius: 18, blur: 8, child: Padding(
            padding: const EdgeInsets.symmetric(
                horizontal: 14, vertical: 12),
            child: Row(children: [
              const Icon(Icons.favorite, size: 26),
              const SizedBox(width: 12),
              Expanded(child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                Text(tr('Liked songs'), style: const TextStyle(
                    fontWeight: FontWeight.w700)),
                Text('$_likedCount ${tr('songs')}', style: TextStyle(
                    fontSize: 12, color: Theme.of(context)
                        .colorScheme.onSurfaceVariant)),
              ])),
              const Icon(Icons.chevron_right),
            ]),
          )),
        ),
      );

  List<Widget> _tabRows(List<MusicCollection> savedPlaylists,
      List<MusicCollection> albums) {
    switch (_tab) {
      case 'songs':
        final rows = _sorted(
            [for (final s in _songs)
              if (_hit('${s.title} ${s.artist}')) s],
            (s) => s.title, (_) => 0);
        return [for (var i = 0; i < rows.length; i++)
          _librarySongRow(context, rows[i], rows, i)];
      case 'albums':
        final rows = _sorted(
            [for (final e in albums)
              if (_hit('${e.title} ${e.subtitle}')) e],
            (e) => e.title, (_) => 0);
        return [for (final e in rows) _collectionRow(e)];
      case 'artists':
        final rows = _sorted(
            [for (final e in _artists) if (_hit(e.name)) e],
            (e) => e.name, (_) => 0);
        return [for (final e in rows)
          RepaintBoundary(child: ListTile(
            onTap: () => _openArtist(context, e.id,
                name: e.name, cover: e.cover),
            leading: _musicCover(context, e.cover, 52, circle: true),
            title: Text(e.name, maxLines: 1,
                overflow: TextOverflow.ellipsis),
            subtitle: Text(tr('Artist')),
            trailing: IconButton(
              icon: const Icon(Icons.person_remove_outlined, size: 20),
              tooltip: tr('Unfollow'),
              onPressed: () async {
                await _unfollowArtist(e.id);
                _load();
              },
            ),
          ))];
      default: // playlists: own first, then saved
        final own = _sorted(
            [for (final p in _playlists) if (_hit(p.name)) p],
            (p) => p.name, (p) => p.updatedAt);
        final saved = _sorted(
            [for (final e in savedPlaylists)
              if (_hit('${e.title} ${e.subtitle}')) e],
            (e) => e.title, (_) => 0);
        return [
          for (final p in own)
            RepaintBoundary(child: ListTile(
              onTap: () => _openLocalPlaylist(p),
              leading: _musicCover(context,
                  p.songs.isEmpty ? '' : p.songs.first.cover, 52),
              title: Text(p.name, maxLines: 1,
                  overflow: TextOverflow.ellipsis),
              subtitle: Text(
                  '${p.songs.length} ${tr('songs')} • ${tr('Your playlist')}'),
              trailing: const Icon(Icons.chevron_right),
            )),
          for (final e in saved) _collectionRow(e),
        ];
    }
  }

  Widget _collectionRow(MusicCollection e) =>
      RepaintBoundary(child: ListTile(
        onTap: () => _openCollection(context, e),
        leading: _musicCover(context, e.cover, 52),
        title: Text(e.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(
            [tr(e.kind.toUpperCase()), e.subtitle]
                .where((x) => x.isNotEmpty).join(' • '),
            maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: IconButton(
          icon: const Icon(Icons.bookmark, size: 20),
          tooltip: tr('Remove from library'),
          onPressed: () async {
            await _unsaveCollection(e.id);
            _load();
          },
        ),
      ));
}

/// Own playlist page: Play/Shuffle, Filter, rename, delete,
/// remove song. Empty playlist is honest, never fake rows.
class MusicLocalPlaylistScreen extends StatefulWidget {
  const MusicLocalPlaylistScreen({super.key, required this.id});
  final String id;
  @override
  State<MusicLocalPlaylistScreen> createState() =>
      _MusicLocalPlaylistState();
}

class _MusicLocalPlaylistState extends State<MusicLocalPlaylistScreen> {
  final _filterCtl = TextEditingController();
  MusicLocalPlaylist? _pl;
  String _filter = '';
  bool _loading = true;

  @override
  void initState() { super.initState(); _load(); }

  @override
  void dispose() { _filterCtl.dispose(); super.dispose(); }

  Future<void> _load() async {
    final all = await loadMusicPlaylists();
    if (!mounted) return;
    setState(() {
      final found = all.where((p) => p.id == widget.id);
      _pl = found.isEmpty ? null : found.first;
      _loading = false;
    });
  }

  List<MusicSong> get _shown {
    final songs = _pl?.songs ?? const <MusicSong>[];
    if (_filter.isEmpty) return songs;
    return [for (final s in songs)
      if ('${s.title} ${s.artist}'.toLowerCase().contains(_filter)) s];
  }

  Future<void> _rename() async {
    final ctl = TextEditingController(text: _pl?.name ?? '');
    final name = await showDialog<String>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(tr('Rename playlist')),
        content: TextField(
          controller: ctl, autofocus: true,
          onSubmitted: (v) => Navigator.of(dialog).pop(v.trim()),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(dialog).pop(),
              child: Text(tr('Cancel'))),
          FilledButton(
              onPressed: () =>
                  Navigator.of(dialog).pop(ctl.text.trim()),
              child: Text(tr('Save'))),
        ],
      ),
    );
    ctl.dispose();
    if (name == null || name.isEmpty) return;
    await renameMusicPlaylist(widget.id, name);
    _load();
  }

  Future<void> _delete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(tr('Delete playlist')),
        content: Text(tr('This playlist will be removed from this device')),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(dialog).pop(false),
              child: Text(tr('Cancel'))),
          FilledButton(
              onPressed: () => Navigator.of(dialog).pop(true),
              child: Text(tr('Delete'))),
        ],
      ),
    );
    if (ok != true) return;
    await deleteMusicPlaylist(widget.id);
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final pl = _pl;
    final shown = _shown;
    return Scaffold(
      body: ListView.builder(
        physics: const BouncingScrollPhysics(),
        padding: EdgeInsets.fromLTRB(0, pad.top + 10, 0, pad.bottom + 90),
        itemCount: 2 + shown.length,
        itemBuilder: (context, i) {
          if (i == 0) {
            return _libraryHead(context, pl?.name ?? 'Playlist',
                subtitle: pl == null
                    ? '' : '${pl.songs.length} songs',
                actions: [
                  IconButton(
                    icon: const Icon(Icons.edit_outlined),
                    tooltip: tr('Rename playlist'),
                    onPressed: pl == null ? null : _rename,
                  ),
                  IconButton(
                    icon: const Icon(Icons.delete_outline),
                    tooltip: tr('Delete playlist'),
                    onPressed: pl == null ? null : _delete,
                  ),
                ]);
          }
          if (i == 1) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Column(children: [
                if (pl != null && pl.songs.isNotEmpty)
                  Row(children: [
                    Expanded(child: FilledButton.icon(
                      onPressed: () => MusicPlayer.instance
                          .playQueue(pl.songs, 0),
                      icon: const Icon(Icons.play_arrow),
                      label: Text(tr('Play')),
                    )),
                    const SizedBox(width: 12),
                    Expanded(child: FilledButton.tonalIcon(
                      onPressed: () => MusicPlayer.instance
                          .playQueue(pl.songs, 0, shuffleFirst: true),
                      icon: const Icon(Icons.shuffle),
                      label: Text(tr('Shuffle')),
                    )),
                  ]),
                const SizedBox(height: 12),
                _MusicGlass(radius: 999, blur: 8, child: TextField(
                  controller: _filterCtl,
                  onChanged: (v) =>
                      setState(() => _filter = v.trim().toLowerCase()),
                  decoration: InputDecoration(
                    hintText: tr('Filter'),
                    prefixIcon: const Icon(Icons.search, size: 20),
                    suffixIcon: VoiceMicButton(
                        controller: _filterCtl,
                        mode: VoiceMode.search,
                        size: 34,
                        iconSize: 19,
                        onSearch: (v) => setState(
                            () => _filter = v.trim().toLowerCase())),
                    border: InputBorder.none,
                    filled: false,
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 12),
                  ),
                )),
                if (_loading)
                  const Padding(padding: EdgeInsets.all(28),
                      child: CircularProgressIndicator())
                else if (pl == null)
                  _emptyNote(context, 'Playlist not found')
                else if (shown.isEmpty)
                  _emptyNote(context, 'No songs yet'),
              ]),
            );
          }
          final s = shown[i - 2];
          return _librarySongRow(context, s, shown, i - 2,
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                IconButton(
                  icon: const Icon(Icons.more_vert, size: 20),
                  onPressed: () => showMusicSongMenu(context, s),
                ),
                IconButton(
                  icon: const Icon(Icons.close, size: 20),
                  tooltip: tr('Remove from playlist'),
                  onPressed: () async {
                    await removeSongFromMusicPlaylist(widget.id, s.id);
                    _load();
                  },
                ),
              ]));
        },
      ),
    );
  }
}

/// History: Today / Yesterday / Earlier groups, Clear with
/// confirm. Tap plays the history queue from that song.
class MusicHistoryScreen extends StatefulWidget {
  const MusicHistoryScreen({super.key});
  @override
  State<MusicHistoryScreen> createState() => _MusicHistoryState();
}

class _MusicHistoryState extends State<MusicHistoryScreen> {
  List<MusicHistoryEntry> _rows = const [];
  bool _loading = true;

  @override
  void initState() { super.initState(); _load(); }

  Future<void> _load() async {
    final rows = await loadMusicHistory();
    if (!mounted) return;
    setState(() { _rows = rows; _loading = false; });
  }

  String _group(int at) {
    final now = DateTime.now();
    final day = DateTime(now.year, now.month, now.day);
    final when = DateTime.fromMillisecondsSinceEpoch(at);
    if (!when.isBefore(day)) return 'Today';
    if (!when.isBefore(day.subtract(const Duration(days: 1)))) {
      return 'Yesterday';
    }
    return 'Earlier';
  }

  Future<void> _clear() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(tr('Clear history')),
        content: Text(tr('Listening history will be removed from this device')),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(dialog).pop(false),
              child: Text(tr('Cancel'))),
          FilledButton(
              onPressed: () => Navigator.of(dialog).pop(true),
              child: Text(tr('Clear'))),
        ],
      ),
    );
    if (ok != true) return;
    await clearMusicHistory();
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    // Flatten to group-title / song rows for one lazy list.
    final flat = <Object>[];
    String? last;
    for (var i = 0; i < _rows.length; i++) {
      final g = _group(_rows[i].at);
      if (g != last) { flat.add(g); last = g; }
      flat.add(i);
    }
    final queue = [for (final e in _rows) e.song];
    return Scaffold(
      body: ListView.builder(
        physics: const BouncingScrollPhysics(),
        padding: EdgeInsets.fromLTRB(0, pad.top + 10, 0, pad.bottom + 90),
        itemCount: 1 + flat.length,
        itemBuilder: (context, i) {
          if (i == 0) {
            return Column(children: [
              _libraryHead(context, 'History',
                  subtitle: 'Saved on this device',
                  actions: [
                    if (_rows.isNotEmpty)
                      TextButton(
                          onPressed: _clear, child: Text(tr('Clear'))),
                  ]),
              if (_loading)
                const Padding(padding: EdgeInsets.all(28),
                    child: CircularProgressIndicator())
              else if (_rows.isEmpty)
                _emptyNote(context, 'No listening history yet'),
            ]);
          }
          final row = flat[i - 1];
          if (row is String) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(16, 20, 16, 6),
              child: Text(tr(row), style: const TextStyle(
                  fontSize: 17, fontWeight: FontWeight.w800)),
            );
          }
          final at = row as int;
          return _librarySongRow(context, queue[at], queue, at);
        },
      ),
    );
  }
}

/// Liked songs: heart cover, Play/Shuffle, empty state.
/// Unlike from the … menu refreshes the list live.
class MusicLikedScreen extends StatefulWidget {
  const MusicLikedScreen({super.key});
  @override
  State<MusicLikedScreen> createState() => _MusicLikedState();
}

class _MusicLikedState extends State<MusicLikedScreen> {
  List<MusicSong> _songs = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    MusicPlayer.instance.liked.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    MusicPlayer.instance.liked.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    final liked = MusicPlayer.instance.liked.value;
    final songs = [for (final s in await loadMusicLikedSongs())
      if (liked.contains(s.id)) s];
    if (!mounted) return;
    setState(() { _songs = songs; _loading = false; });
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    return Scaffold(
      body: ListView.builder(
        physics: const BouncingScrollPhysics(),
        padding: EdgeInsets.fromLTRB(0, pad.top + 10, 0, pad.bottom + 90),
        itemCount: 1 + _songs.length,
        itemBuilder: (context, i) {
          if (i == 0) {
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                Row(children: [
                  IconButton(
                    icon: const Icon(Icons.arrow_back),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ]),
                Center(child: _MusicGlass(radius: 20, blur: 8,
                    child: const SizedBox(width: 200, height: 200,
                        child: Icon(Icons.favorite, size: 84)))),
                const SizedBox(height: 16),
                Text(tr('Liked songs'), style: const TextStyle(
                    fontSize: 28, fontWeight: FontWeight.w800)),
                const SizedBox(height: 4),
                Text('${_songs.length} ${tr('songs')}',
                    style: TextStyle(color: Theme.of(context)
                        .colorScheme.onSurfaceVariant)),
                if (_songs.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  Row(children: [
                    Expanded(child: FilledButton.icon(
                      onPressed: () =>
                          MusicPlayer.instance.playQueue(_songs, 0),
                      icon: const Icon(Icons.play_arrow),
                      label: Text(tr('Play')),
                    )),
                    const SizedBox(width: 12),
                    Expanded(child: FilledButton.tonalIcon(
                      onPressed: () => MusicPlayer.instance
                          .playQueue(_songs, 0, shuffleFirst: true),
                      icon: const Icon(Icons.shuffle),
                      label: Text(tr('Shuffle')),
                    )),
                  ]),
                ],
                if (_loading)
                  const Padding(padding: EdgeInsets.all(28),
                      child: Center(
                          child: CircularProgressIndicator()))
                else if (_songs.isEmpty)
                  _emptyNote(context, 'No liked songs yet'),
                const SizedBox(height: 8),
              ]),
            );
          }
          return _librarySongRow(
              context, _songs[i - 1], _songs, i - 1);
        },
      ),
    );
  }
}


/// ---- Part 10 Browse: Charts / New releases / moods ----
/// Full genre list from the Vyse video (Bengali included);
/// used only when the Worker category list is empty, each
/// title still resolves to its real page through the
/// Worker, so no tile is ever a dead button.
const _browseGenres = [
  'Party', 'Romance', 'Sad', 'Sleep', 'Workout', 'African',
  'Arabic', 'Bengali', 'Bhojpuri', 'Carnatic classical',
  'Classical', 'Country & American', 'Dance & electronic',
  'Decades', 'Desi hip-hop', 'Family', 'Folk & acoustic',
  'Gujarati', 'Haryanvi', 'Hindi', 'Hindustani classical',
  'Indian pop', 'Indie & alternative', 'J-Pop', 'Jazz',
  'K-Pop', 'Kannada', 'Latin', 'Malayalam', 'Marathi',
  'Metal', 'Pop', 'Punjabi', 'R&B & soul',
  'Reggae & caribbean', 'Rock', 'Tamil', 'Telugu',
  'Relax', 'Energize', 'Focus', 'Chill', 'Commute',
];

class MusicBrowseScreen extends StatefulWidget {
  const MusicBrowseScreen({super.key});
  @override
  State<MusicBrowseScreen> createState() => _MusicBrowseState();
}

class _MusicBrowseState extends State<MusicBrowseScreen> {
  // 0 moods & genres, 1 charts, 2 new releases (video order
  // kept as tabs; moods first like the source page).
  int _tab = 0;
  final _pages = <int, MusicPage>{};
  final _failed = <int>{};
  bool _loading = true;

  static const _tabs = ['moods', 'charts', 'new'];
  static const _labels = ['Moods & genres', 'Charts', 'New releases'];

  @override
  void initState() { super.initState(); _load(0); }

  Future<void> _load(int tab) async {
    if (_pages.containsKey(tab)) {
      setState(() { _tab = tab; _loading = false; });
      return;
    }
    setState(() { _tab = tab; _loading = true; });
    try {
      final p = await MusicFetch.get('/browse',
          query: {'tab': _tabs[tab]});
      if (!mounted) return;
      setState(() {
        _pages[tab] = p;
        _failed.remove(tab);
        _loading = false;
      });
    } catch (_) {
      if (mounted) {
        setState(() { _failed.add(tab); _loading = false; });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final page = _pages[_tab];
    return Scaffold(body: ListView(
      physics: const BouncingScrollPhysics(),
      padding: EdgeInsets.fromLTRB(0, pad.top + 8, 0, pad.bottom + 90),
      children: [
        _libraryHead(context, 'Browse',
            subtitle: 'Charts, moods and genres'),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
          child: Wrap(spacing: 8, children: [
            for (var i = 0; i < _labels.length; i++)
              ChoiceChip(
                label: Text(tr(_labels[i])),
                selected: _tab == i,
                onSelected: (_) => _load(i),
              ),
          ]),
        ),
        if (_loading)
          const Padding(padding: EdgeInsets.all(32),
              child: Center(child: CircularProgressIndicator()))
        else if (_tab == 0)
          _categoryGrid(context, page)
        else if (page == null || page.isEmpty)
          _browseEmpty(context)
        else ...[
          for (final sec in page.sections)
            _browseRail(context, sec),
          if (page.songs.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 18, 16, 6),
              child: Text(
                  tr(_tab == 1 ? 'Top songs' : 'Songs'),
                  style: const TextStyle(fontSize: 19,
                      fontWeight: FontWeight.w800)),
            ),
            for (var i = 0; i < page.songs.length; i++)
              _librarySongRow(context, page.songs[i],
                  page.songs, i),
          ],
        ],
      ],
    ));
  }

  Widget _browseEmpty(BuildContext context) => Padding(
        padding: const EdgeInsets.all(28),
        child: Column(children: [
          Text(tr('Music source is not reachable yet')),
          const SizedBox(height: 10),
          FilledButton(
              onPressed: () => _load(_tab),
              child: Text(tr('Retry'))),
        ]),
      );

  Widget _categoryGrid(BuildContext context, MusicPage? page) {
    final cats = (page != null && page.categories.isNotEmpty)
        ? page.categories
        : [for (final g in _browseGenres)
            MusicCategory(id: '', title: g)];
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
      gridDelegate:
          const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2, mainAxisSpacing: 10,
        crossAxisSpacing: 10, childAspectRatio: 2.7),
      itemCount: cats.length,
      itemBuilder: (context, i) {
        final c = cats[i];
        return GestureDetector(
          onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) =>
                  MusicBrowsePageScreen(category: c))),
          child: _MusicGlass(radius: 16, blur: 8,
              child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Row(children: [
              const Icon(Icons.music_note, size: 20),
              const SizedBox(width: 10),
              Expanded(child: Text(tr(c.title), maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontWeight: FontWeight.w700))),
            ]),
          )),
        );
      },
    );
  }
}

/// One mood/genre page: playlist/song rails from the
/// source (Relax, Bengali, Workout…), infinite continuation.
class MusicBrowsePageScreen extends StatefulWidget {
  const MusicBrowsePageScreen({super.key, required this.category});
  final MusicCategory category;
  @override
  State<MusicBrowsePageScreen> createState() =>
      _MusicBrowsePageState();
}

class _MusicBrowsePageState extends State<MusicBrowsePageScreen> {
  final _scroll = ScrollController();
  List<MusicSection> _sections = const [];
  List<MusicSong> _songs = const [];
  String? _cont;
  bool _loading = true, _more = false, _failed = false;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _load();
  }

  @override
  void dispose() { _scroll.dispose(); super.dispose(); }

  void _onScroll() {
    if (!_scroll.hasClients || _more || _cont == null) return;
    if (_scroll.position.pixels >
        _scroll.position.maxScrollExtent - 900) _loadMore();
  }

  Map<String, String> _query({String? cont}) => {
        if (widget.category.id.isNotEmpty)
          'id': widget.category.id,
        if (widget.category.params.isNotEmpty)
          'params': widget.category.params,
        'title': widget.category.title,
        if (cont != null) 'continuation': cont,
      };

  Future<void> _load() async {
    setState(() { _loading = true; _failed = false; });
    try {
      final p = await MusicFetch.get('/browse-page',
          query: _query());
      if (!mounted) return;
      setState(() {
        _sections = p.sections;
        _songs = p.songs;
        _cont = p.continuation;
        _loading = false;
        _failed = p.isEmpty;
      });
    } catch (_) {
      if (mounted) setState(() { _loading = false; _failed = true; });
    }
  }

  Future<void> _loadMore() async {
    final c = _cont; if (c == null) return;
    setState(() => _more = true);
    try {
      final p = await MusicFetch.get('/browse-page',
          query: _query(cont: c));
      if (!mounted) return;
      final seenS = {for (final s in _sections) s.title};
      final seenSong = {for (final s in _songs) s.id};
      setState(() {
        _sections = [..._sections,
          for (final s in p.sections)
            if (!seenS.contains(s.title)) s];
        _songs = [..._songs,
          for (final s in p.songs)
            if (!seenSong.contains(s.id)) s];
        _cont = (p.sections.isEmpty && p.songs.isEmpty)
            ? null : p.continuation;
        _more = false;
      });
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _onScroll());
    } catch (_) {
      if (mounted) setState(() => _more = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    return Scaffold(body: RefreshIndicator(
      onRefresh: _load,
      child: ListView.builder(
        controller: _scroll,
        physics: const AlwaysScrollableScrollPhysics(
            parent: BouncingScrollPhysics()),
        padding: EdgeInsets.fromLTRB(0, pad.top + 8, 0,
            pad.bottom + 90),
        itemCount: 1 + _sections.length +
            (_songs.isEmpty ? 0 : 1 + _songs.length) + 1,
        itemBuilder: (context, i) {
          if (i == 0) {
            return _libraryHead(context, widget.category.title,
                subtitle: 'Moods & genres');
          }
          var at = i - 1;
          if (at < _sections.length) {
            return _browseRail(context, _sections[at]);
          }
          at -= _sections.length;
          if (_songs.isNotEmpty) {
            if (at == 0) {
              return Padding(
                padding:
                    const EdgeInsets.fromLTRB(16, 18, 16, 6),
                child: Text(tr('Songs'),
                    style: const TextStyle(fontSize: 19,
                        fontWeight: FontWeight.w800)),
              );
            }
            at -= 1;
            if (at < _songs.length) {
              return _librarySongRow(
                  context, _songs[at], _songs, at);
            }
          }
          if (_loading || _more) {
            return const Padding(padding: EdgeInsets.all(28),
                child: Center(
                    child: CircularProgressIndicator()));
          }
          if (_failed) {
            return Padding(padding: const EdgeInsets.all(28),
                child: Column(children: [
                  Text(tr('Music source is not reachable yet')),
                  const SizedBox(height: 10),
                  FilledButton(onPressed: _load,
                      child: Text(tr('Retry'))),
                ]));
          }
          return const SizedBox(height: 8);
        },
      ),
    ));
  }
}

/// Browse rail: playlist/album cards, artist circle cards
/// (Top artists), song cards play through the queue.
Widget _browseRail(BuildContext context, MusicSection s) {
  if (s.items.isEmpty) return const SizedBox.shrink();
  return RepaintBoundary(child: Column(
      crossAxisAlignment: CrossAxisAlignment.start, children: [
    Padding(
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 10),
      child: Text(s.title, maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 19,
              fontWeight: FontWeight.w800)),
    ),
    SizedBox(
      height: 196,
      child: ListView.builder(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        itemCount: s.items.length,
        itemBuilder: (context, i) {
          final c = s.items[i];
          return Padding(
            padding: const EdgeInsets.only(right: 12),
            child: GestureDetector(
              onTap: () {
                if (c.kind == 'song' || c.kind == 'video') {
                  if (c.id.isEmpty) {
                    Navigator.of(context).push(MaterialPageRoute(
                        builder: (_) => MusicSearchScreen(
                            initialQuery: c.title)));
                  } else {
                    final parts = c.subtitle.split('•')
                        .map((e) => e.trim()).toList();
                    MusicPlayer.instance.playQueue([
                      MusicSong(id: c.id, title: c.title,
                          artist: parts.length > 1 &&
                                  (parts[0].toLowerCase() == 'song' ||
                                      parts[0].toLowerCase() == 'video')
                              ? parts[1]
                              : (parts.isEmpty ? '' : parts[0]),
                          cover: c.cover),
                    ], 0);
                  }
                } else {
                  _openMusicItem(context, c);
                }
              },
              child: SizedBox(width: 148, child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                _musicCover(context, c.cover, 148,
                    circle: c.kind == 'artist'),
                const SizedBox(height: 8),
                Text(c.title, maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontWeight: FontWeight.w700)),
                if (c.subtitle.isNotEmpty)
                  Text(c.subtitle, maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color:
                          Theme.of(context)
                              .colorScheme.onSurfaceVariant)),
              ])),
            ),
          );
        },
      ),
    ),
  ]));
}


/// ---- Part 11 Downloads / offline ----
/// Downloaded songs play from the local file with no network
/// (player checks the registry before any stream). Live
/// engine state/progress polls once a second only while a
/// download is running and this page is current.
class MusicDownloadsScreen extends StatefulWidget {
  const MusicDownloadsScreen({super.key});
  @override
  State<MusicDownloadsScreen> createState() =>
      _MusicDownloadsState();
}

class _MusicDownloadsState extends State<MusicDownloadsScreen> {
  List<({MusicDownload d, String state, double progress})> _rows =
      const [];
  bool _loading = true;
  Timer? _poll;

  @override
  void initState() { super.initState(); _refresh(); }

  @override
  void dispose() { _poll?.cancel(); super.dispose(); }

  Future<void> _refresh() async {
    final rows = await musicDownloadsWithState();
    if (!mounted) return;
    setState(() { _rows = rows; _loading = false; });
    final live = rows.any((e) => e.state == 'RUNNING' ||
        e.state == 'QUEUED' || e.state == 'SAVING' ||
        e.state == 'WAITING_WIFI');
    _poll?.cancel();
    _poll = live
        ? Timer.periodic(const Duration(seconds: 1), (_) {
            if (ModalRoute.of(context)?.isCurrent == true) {
              _refresh();
            }
          })
        : null;
  }

  String _stateLabel(String s) => switch (s) {
        'DONE' => tr('Downloaded'),
        'RUNNING' => tr('Downloading'),
        'QUEUED' => tr('Queued'),
        'SAVING' => tr('Saving'),
        'WAITING_WIFI' => tr('Waiting for Wi-Fi'),
        'PAUSED' => tr('Paused'),
        'FAILED' => tr('Failed'),
        _ => s,
      };

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final done = [for (final e in _rows) if (e.state == 'DONE') e];
    return Scaffold(
      body: ListView.builder(
        physics: const BouncingScrollPhysics(),
        padding: EdgeInsets.fromLTRB(0, pad.top + 10, 0, pad.bottom + 90),
        itemCount: 2 + (_loading || _rows.isEmpty ? 1 : _rows.length),
        itemBuilder: (context, i) {
          if (i == 0) {
            return _libraryHead(context, 'Downloads',
                subtitle: 'Plays offline, no internet needed');
          }
          if (i == 1) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Row(children: [
                FilledButton.icon(
                  onPressed: done.isEmpty ? null : () =>
                      MusicPlayer.instance.playQueue(
                          [for (final e in done) e.d.song], 0),
                  icon: const Icon(Icons.play_arrow),
                  label: Text(tr('Play')),
                ),
                const SizedBox(width: 10),
                OutlinedButton.icon(
                  onPressed: done.isEmpty ? null : () =>
                      MusicPlayer.instance.playQueue(
                          [for (final e in done) e.d.song], 0,
                          shuffleFirst: true),
                  icon: const Icon(Icons.shuffle),
                  label: Text(tr('Shuffle')),
                ),
              ]),
            );
          }
          if (_loading) {
            return const Padding(padding: EdgeInsets.all(28),
                child: Center(child: CircularProgressIndicator()));
          }
          if (_rows.isEmpty) {
            return _emptyNote(context,
                'No downloads yet. Use Download song in a song menu.');
          }
          final e = _rows[i - 2];
          final s = e.d.song;
          final queue = [for (final x in done) x.d.song];
          final at = queue.indexWhere((x) => x.id == s.id);
          return RepaintBoundary(child: ListTile(
            onTap: at < 0 ? null : () =>
                MusicPlayer.instance.playQueue(queue, at),
            leading: _musicCover(context, s.cover, 52),
            title: Text(s.title, maxLines: 1,
                overflow: TextOverflow.ellipsis),
            subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
              Text([
                if (s.artist.isNotEmpty) s.artist,
                _stateLabel(e.state),
                if (e.d.preview) tr('30-second preview'),
              ].join(' • '), maxLines: 1,
                  overflow: TextOverflow.ellipsis),
              if (e.state == 'RUNNING' || e.state == 'QUEUED')
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: LinearProgressIndicator(
                      value: e.progress >= 0
                          ? e.progress.clamp(0.0, 1.0) : null,
                      minHeight: 2),
                ),
            ]),
            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(e.state == 'DONE'
                  ? Icons.download_done
                  : Icons.downloading, size: 20),
              IconButton(
                icon: const Icon(Icons.delete_outline, size: 20),
                tooltip: tr('Delete'),
                onPressed: () async {
                  await deleteMusicDownload(e.d);
                  _refresh();
                },
              ),
            ]),
          ));
        },
      ),
    );
  }
}
