import 'i18n.dart';
import 'youtube.dart';
import 'dart:convert';
import 'dart:typed_data' show Uint8List;
import 'package:flutter/material.dart';
import 'adult.dart' show AdultGate;
import 'bridge.dart';
import 'channel.dart' show ChannelLogo;
import 'data.dart';
import 'icons.dart';
import 'nav_logos.dart' show animeNavLogoPng, dramaRushLogoPng;
import 'net_image.dart' show DiskImage;
import 'shows.dart';
import 'wrapped.dart';
import 'playlists.dart' show showImportPlaylistSheet, showPlayStreamLinkSheet;
import 'theme.dart';

/// The native player writes EVERY played title into 'recent' (JAV code
/// names, JAVair), so while the 18+ gate is OFF those entries must not
/// show or replay from Home. Proper fix is player-side (parent lane);
/// this hides the recognisable adult entries meanwhile.
final _adultRecent = RegExp(
    r'^(JAVair\b|MissAV\b|SupJav\b|JavGG\b|nJAV\b)|·\s*[A-Z]{2,}-?\d{2,}\b|^\s*[A-Z]{2,6}-\d{3,}\b|adult|porn|hentai|xxx',
    caseSensitive: false);

/// Adult playlist channels (same shape as live.dart): favorites
/// must not show/play them while the gate is OFF or PIN-locked.
final _adultChannel = RegExp(
    r'xxx|mycam|\bmilf|porn|\badult|18\s*\+|\+\s*18|hentai|erotic|\bsex|\bjav|playboy|brazzers|redlight',
    caseSensitive: false);

bool _isAdultChannel(Channel c) =>
    _adultChannel.hasMatch('${c.name} ${c.group} ${c.category}');

// Favorites scan cached by identity: it walked the whole library
// on every Home rebuild.
Object? _favLib;
Object? _favSet;
List<Channel> _favList = const [];

List<Channel> _favoriteChannels(List<Channel> channels, Set<String> favs) {
  if (identical(_favLib, channels) && identical(_favSet, favs)) {
    return _favList;
  }
  _favLib = channels;
  _favSet = favs;
  return _favList = [
    for (final ch in channels)
      if (favs.contains(ch.url)) ch
  ];
}

List<Channel> _visibleRecent(List<Channel> list, bool gateOn) => gateOn
    ? list
    : [
        for (final c in list)
          if (!_adultRecent.hasMatch('${c.name} ${c.category} ${c.group}')) c
      ];

/// Scroll clearance under the floating nav (shell.dart: 62dp bar
/// + 12dp bottom margin + shadow). 96 left the Wrapped card and
/// the last Favorites/count cards cut by the nav at the end of
/// the scroll (problems 32/87): the list could not scroll far
/// enough to lift them clear. 124 = nav + margin + breathing
/// room, on top of whatever bottom inset the Scaffold reports.
const _navClearance = 50.0; // +74 shell-injected = 124 total

/// Collapses native-history name whitespace for display.
final _wsRe = RegExp(r'\s+');

/// 16545 -> 16,545 (old Home count style).
final _commaRe = RegExp(r'\B(?=(\d{3})+(?!\d))');
String _comma(int n) =>
    n.toString().replaceAllMapped(_commaRe, (_) => ',');

/// Home screen.
class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key, required this.onOpenTab});
  final ValueChanged<int> onOpenTab;

  void _later(BuildContext context, String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(text),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 2),
      ));
  }

  static bool _refreshing = false;

  Future<void> _refresh(BuildContext context) async {
    if (_refreshing) return;
    _refreshing = true;
    try {
      await loadLibrary();
      if (context.mounted) {
        _later(context,
            libraryError.value ? 'Refresh failed' : 'Playlist refreshed');
      }
    } finally {
      _refreshing = false;
    }
  }

  static bool _watching = false;

  Future<void> _watch(
      BuildContext context, List<Channel> list, int i) async {
    if (_watching) return; // double tap launched the player twice
    _watching = true;
    try {
      if (!await playChannel(list, i) && context.mounted) {
        _later(context, 'No internet connection');
      }
    } finally {
      _watching = false;
    }
  }

  // Last row identity prefetched: _cards rebuilds on every Home
  // rebuild, and re-prefetching would re-stat the same logo files.
  static final _prefetchedRows = <String>{};

  Widget _cards(BuildContext context, List<Channel> list) {
    // Warm the disk cache for logos past the row's cacheExtent
    // (400px ≈ 2 cards): a fling through Favorites/Recent used to
    // start each logo download only as its card was built, so
    // cards slid in blank. Guarded by row identity (length +
    // first/last url) so rebuilds do not repeat the work; the
    // downloads themselves are capped/deduped in DiskImage.
    if (list.length > 6) {
      final key = '${list.length}|${list.first.url}|${list.last.url}';
      if (_prefetchedRows.add(key)) {
        if (_prefetchedRows.length > 8) {
          _prefetchedRows.remove(_prefetchedRows.first);
        }
        DiskImage.prefetch([
          for (final ch in list.skip(6).take(10))
            if (ch.logo.startsWith('http')) ch.logo,
        ]);
      }
    }
    // Duplicate urls (same stream in two playlists, both favourited)
    // gave duplicate ValueKeys and crashed the row. Key by url plus
    // its occurrence number: stable across unfavourite shifts for
    // the common unique-url case, unique for duplicates.
    final seen = <String, int>{};
    final keys = [
      for (final ch in list)
        ValueKey('${ch.url}#${seen[ch.url] = (seen[ch.url] ?? 0) + 1}')
    ];
    return SizedBox(
        // Grows with the font size (capped 1.3) instead of clipping
        // the 2-line name + category at large system fonts.
        height: 150 * fontGrow(context),
        child: ListView.builder(
          addAutomaticKeepAlives: false,
          scrollDirection: Axis.horizontal,
          clipBehavior: Clip.none,
          physics: const BouncingScrollPhysics(),
          cacheExtent: 400,
          itemCount: list.length,
          itemBuilder: (context, i) {
            final ch = list[i];
            final c = Theme.of(context).colorScheme;
            // Native-player history names can carry newlines/extra
            // spaces, which pushed the real title out of the
            // 2-line box and left a blank tile under the initials
            // (problems 1/32). One cleaned line set, explicit
            // colour/size, and a real fallback label — a card
            // must never render title-less.
            final title = ch.name.trim().replaceAll(_wsRe, ' ');
            final shownTitle = title.isNotEmpty
                ? title
                : (ch.category.trim().isNotEmpty
                    ? ch.category.trim()
                    : (ch.group.trim().isNotEmpty
                        ? ch.group.trim()
                        : 'Channel'));
            final shownSub = ch.category.trim().isNotEmpty
                ? ch.category.trim()
                : (ch.group.trim().isNotEmpty ? ch.group.trim() : 'Channel');
            return RepaintBoundary(
              // Keyed by url: unfavouriting shifted every later card
              // into the previous card's element, re-decoding its
              // logo and flashing the wrong star state.
              key: keys[i],
              child: Container(
                width: 190,
                margin: EdgeInsets.only(right: i == list.length - 1 ? 0 : 12),
                child: Glass(
                  radius: 18,
                  onTap: () => _watch(context, list, i),
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [
                        ChannelLogo(
                            name: shownTitle,
                            logo: ch.logo,
                            size: 52,
                            radius: 14),
                        const Spacer(),
                        // Real toggle, not a dead star: tapping it used
                        // to play the channel like the rest of the card.
                        ValueListenableBuilder(
                          valueListenable: favorites,
                          builder: (_, f, __) => Semantics(
                            button: true,
                            label: f.contains(ch.url)
                                ? 'Remove favorite $shownTitle'
                                : 'Favorite $shownTitle',
                            onTap: () => toggleFavorite(ch.url),
                            child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => toggleFavorite(ch.url),
                            child: Padding(
                              // 48dp tap target (was 20+12=32dp: the
                              // star was the hardest tap on Home).
                              padding: const EdgeInsets.all(14),
                              child: Icon(
                                  f.contains(ch.url)
                                      ? Icons.star
                                      : Icons.star_border,
                                  size: 20,
                                  color: c.onSurfaceVariant),
                            ),
                            ),
                          ),
                        ),
                      ]),
                      const Spacer(),
                      Text(shownTitle,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 15,
                              height: 1.25,
                              fontWeight: FontWeight.w700,
                              color: c.onSurface)),
                      const SizedBox(height: 2),
                      Text(shownSub,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 12, color: c.onSurfaceVariant)),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final p = MediaQuery.paddingOf(context);
    final muted = TextStyle(color: c.onSurfaceVariant, fontSize: 14);
    final narrow = MediaQuery.sizeOf(context).width < 300;
    final sections = <Widget Function()>[
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Semantics(
            label: 'Onair',
            child: CustomPaint(
                // 280dp: brand 114 + 3x44 buttons + gaps = 266 >
                // 252 inner width (RenderFlex overflow). Brand
                // shrinks under 340dp so the 48dp buttons fit:
                // 80 + 3x48 + 20 = 244 < 252.
                // Under 300dp even 80 overflowed (80+3x48+2x10=244
                // over a 212dp inner width at 240dp): brand 56 and
                // 6dp gaps = 212, buttons keep their 48dp targets.
                size: narrow
                    ? const Size(56, 15.75)
                    : MediaQuery.sizeOf(context).width < 340
                        ? const Size(80, 22.5)
                        : const Size(114, 32),
                painter: _Brand(c.onSurface)),
          ),
          const Spacer(),
          // Ruposh 2026-12-23: no search bar/button and no Community
          // button on Home top — Community lives in the bottom nav.
          _RoundButton(globeIcon(),
              label: 'Web',
              onTap: () => openBrowser()),
          const SizedBox(width: 10),
          _RoundButton(_refreshIcon(),
              label: 'Refresh playlist',
              onTap: () => _refresh(context)),
        ]),
        const SizedBox(height: 20),
        RepaintBoundary(
            child: Glass(
          glow: true,
          radius: 22,
          padding: const EdgeInsets.all(22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ListenableBuilder(
                listenable: Listenable.merge([library, libraryError]),
                builder: (_, __) {
                  if (libraryError.value) {
                    // Was a bare GestureDetector on ~20dp of text:
                    // no TalkBack button, tiny tap target.
                    return Semantics(
                      button: true,
                      label: 'Playlist load failed. Tap to retry.',
                      onTap: loadLibrary,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: loadLibrary,
                        child: Container(
                          constraints:
                              const BoxConstraints(minHeight: 48),
                          alignment: Alignment.centerLeft,
                          child: ExcludeSemantics(
                              child: Text(
                                  'Playlist load failed. Tap to retry.',
                                  style: muted)),
                        ),
                      ),
                    );
                  }
                  final n = library.value?.channels.length;
                  return Text(
                      n == null
                          ? 'Loading playlist…'
                          : 'Onair Playlist: ${_comma(n)} channels',
                      style: muted);
                },
              ),
              const SizedBox(height: 4),
              ValueListenableBuilder(
                valueListenable: recent,
                builder: (context, all, _) => ListenableBuilder(
                  // unlockTick too: PIN unlock changes AdultGate.open
                  // without enabled changing, so recent stayed hidden.
                  // library too: its arrival enriches the recent
                  // logo (data.dart), and the hero must repaint with
                  // the real poster instead of staying black.
                  listenable: Listenable.merge(
                      [AdultGate.enabled, AdultGate.unlockTick, library]),
                  builder: (context, __) {
                    final r = _visibleRecent(all, AdultGate.open);
                    // Cleaned like the Recent cards: raw native
                    // names carried newlines that overlapped the
                    // pill below (problems 32/48).
                    final heroSub = r.isEmpty
                        ? ''
                        : (r.first.category.trim().isNotEmpty
                            ? r.first.category.trim()
                            : r.first.group.trim());
                    final rawHeroTitle = r.isEmpty
                        ? 'Pick a channel'
                        : r.first.name.trim().replaceAll(_wsRe, ' ');
                    final heroTitle = rawHeroTitle.isNotEmpty
                        ? rawHeroTitle
                        : (heroSub.isNotEmpty ? heroSub : 'Channel');
                    return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Poster beside the title, never under it: the
                    // hero was a mostly-black card with the title
                    // alone (32) and long titles ran into the
                    // Continue pill (48). Title is capped at 3
                    // lines in its own Expanded column, pill stays
                    // full-width below with clear spacing.
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (r.isNotEmpty) ...[
                          ChannelLogo(
                              name: heroTitle,
                              logo: r.first.logo,
                              size: 60,
                              radius: 16),
                          const SizedBox(width: 14),
                        ],
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(heroTitle,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                      fontSize: 26,
                                      height: 1.2,
                                      fontWeight: FontWeight.w800,
                                      color: c.onSurface)),
                              if (heroSub.isNotEmpty) ...[
                                const SizedBox(height: 4),
                                Text(heroSub,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: muted.copyWith(fontSize: 13)),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 18),
                    if (r.isNotEmpty) ...[
                      _Pill('▶  Continue watching',
                          primary: true, onTap: () => _watch(context, r, 0)),
                      const SizedBox(height: 10),
                    ],
                  ],
                    );
                  },
                ),
              ),
              // One white pill like old: Continue when there is
              // a recent, Import otherwise (was two white pills).
              ValueListenableBuilder(
                valueListenable: recent,
                builder: (context, all, _) => _Pill('Import playlist',
                  primary: _visibleRecent(all, AdultGate.open).isEmpty,
                  onTap: () async {
                    final picked = await showImportPlaylistSheet(context);
                    if (picked != null && context.mounted) {
                      await loadLibrary();
                    }
                  }),
              ),
              const SizedBox(height: 10),
              _Pill('Play a stream link',
                  onTap: () => showPlayStreamLinkSheet(context)),
            ],
          ),
            )),
      ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const SizedBox(height: 12),
        Glass(
          onTap: () => pushOnce(context,
              opaqueRoute((_) => const YouTubeScreen())),
          padding: const EdgeInsets.all(16),
          child: Row(children: [
            const _YouTubeLogo(),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('YouTube Enhanced',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 17, fontWeight: FontWeight.w700)),
                  Text('Watch, search & subscribe — ad-free',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: muted.copyWith(fontSize: 12.5)),
                ],
              ),
            ),
            Text('›', style: TextStyle(fontSize: 26, color: c.onSurface)),
          ]),
        ),
      ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _Section(tr('Recently watched')),
        ValueListenableBuilder(
          valueListenable: recent,
          builder: (context, all, _) => ListenableBuilder(
            // library: enrichment on its arrival must repaint the
            // row with real posters, not leave blank tiles (1/32).
            listenable: Listenable.merge(
                [AdultGate.enabled, AdultGate.unlockTick, library]),
            builder: (context, __) {
              final r = _visibleRecent(all, AdultGate.open);
              return r.isEmpty
                  ? Glass(child: Text('Nothing watched yet.', style: muted))
                  : _cards(context, r);
            },
          ),
        ),
      ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const _Section('My TV Wrapped'),
        _WrappedCard(onStart: () => onOpenTab(1)),
      ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        ValueListenableBuilder(
            valueListenable: favorites,
            builder: (_, f, __) => _Section('${tr('Favorites')}  ${f.length}')),
        ListenableBuilder(
          listenable: Listenable.merge(
              [favorites, library, AdultGate.enabled, AdultGate.unlockTick]),
          builder: (context, _) {
            final all = _favoriteChannels(
                library.value?.channels ?? const <Channel>[],
                favorites.value);
            final list = AdultGate.open
                ? all
                : [
                    for (final ch in all)
                      if (!_isAdultChannel(ch)) ch
                  ];
            return list.isEmpty
                ? Glass(
                    child: Text(
                        'No favorites yet. Tap the star on any channel to add it here.',
                        style: muted.copyWith(fontSize: 16)))
                : _cards(context, list);
          },
        ),
        const SizedBox(height: 10),
        _CountsRow(onOpenTab: onOpenTab),
      ]),
    ];
    // Lazy: sections below the fold are not built until scrolled to.
    return ListView.builder(
      addAutomaticKeepAlives: false,
      physics: const BouncingScrollPhysics(),
      // 800 built every section (incl. the favorites library scan) at
      // startup; 300 keeps one section ready below the fold.
      cacheExtent: 300,
      padding: EdgeInsets.fromLTRB(14, p.top + 14, 14, p.bottom + _navClearance),
      itemCount: sections.length,
      itemBuilder: (_, i) => RepaintBoundary(child: sections[i]()),
    );
  }
}

// Built once: the tile list and its icon Paths were recreated on
// every Categories rebuild (theme/language/graphics toggle).
// Tab indices match shell.dart (no Categories in the bottom nav;
// Anime 3 and DramaRush 4 are their own tabs since 2026-12-28,
// shifting Sports..Ai Slop up by two). Exactly one of the Path /
// logo-bytes fields is set per tile, same as the nav buttons.
// Logo PNGs are base64-embedded (nav_logos.dart; push is UTF-8
// only, PNG files excluded from the push).
final _categoryTiles = <(String, String, Path?, Uint8List?, int)>[
  ('Live TV', 'Live channels', liveIcon(), null, 1),
  ('Show', 'Movies & series', showIcon(), null, 2),
  ('Anime', 'Anime series', null, animeNavLogoPng, 3),
  ('DramaRush', 'Micro dramas', null, dramaRushLogoPng, 4),
  ('Sports', 'Live sports', sportIcon(), null, 5),
  ('Gaming Arena', 'Streams & clips', gameIcon(), null, 6),
  ('YouTube', 'YouTube Enhanced', youtubeIcon(), null, -1),
  ('Community', 'Onair community', chatIcon(), null, 8),
  ('Cast', 'Actors & people', castIcon(), null, 9),
  ('Adult', '18+ only', adultIcon(), null, 10),
  ('Manga', 'Read manga', mangaIcon(), null, 11),
  ('Settings', 'App settings', settingsIcon(), null, 7),
];

/// Categories grid (not a bottom-nav tab any more — every section
/// here is already reachable from the nav/Home buttons; kept so
/// the grid can be pushed from elsewhere if wanted). 2-column
/// glass grid, one tile per app section, shell tab indices.
class CategoriesScreen extends StatelessWidget {
  const CategoriesScreen({super.key, required this.onOpenTab});
  final ValueChanged<int> onOpenTab;

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final p = MediaQuery.paddingOf(context);
    final tiles = _categoryTiles;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: EdgeInsets.fromLTRB(14, p.top + 16, 14, 12),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Glass(
            radius: 22,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Text(tr('Categories'),
                style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                    color: c.onSurface)),
          ),
        ),
      ),
      Expanded(
        child: GridView.builder(
          addAutomaticKeepAlives: false,
          physics: const BouncingScrollPhysics(),
          cacheExtent: 400,
          padding: EdgeInsets.fromLTRB(14, 0, 14, p.bottom + _navClearance),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: gridCols(context, target: 175),
            mainAxisSpacing: 14,
            crossAxisSpacing: 14,
            // Taller tiles at large fonts so icon+name+subtitle fit.
            // Narrow screens too: at 280dp the 1.25 tile is ~95dp
            // tall but icon+name+subtitle+padding need ~106dp
            // (RenderFlex overflow); taller ratio under 340dp.
            childAspectRatio: (MediaQuery.sizeOf(context).width < 300
                    ? 0.92
                    : MediaQuery.sizeOf(context).width < 340
                        ? 1.05
                        : 1.25) /
                fontGrow(context),
          ),
          itemCount: tiles.length,
          itemBuilder: (_, i) {
            final (name, sub, icon, logoBytes, tab) = tiles[i];
            return RepaintBoundary(
              child: Glass(
                onTap: () => tab < 0
                    ? pushOnce(context,
                        opaqueRoute((_) => const YouTubeScreen()))
                    : onOpenTab(tab),
                radius: 24,
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (logoBytes != null)
                      // White-on-transparent logo, tinted like
                      // the nav button (see shell.dart).
                      Image.memory(logoBytes,
                          width: 23,
                          height: 23,
                          fit: BoxFit.contain,
                          color: c.onSurface,
                          colorBlendMode: BlendMode.srcIn)
                    else
                      NavIcon(icon!, color: c.onSurface),
                    const Spacer(),
                    Text(tr(name),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 19, fontWeight: FontWeight.w800)),
                    const SizedBox(height: 4),
                    Text(sub,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: c.onSurfaceVariant)),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    ]);
  }
}

/// This week's numbers, from the same data as the Wrapped screen.
class _WrappedCard extends StatefulWidget {
  const _WrappedCard({this.onStart});
  final VoidCallback? onStart;

  @override
  State<_WrappedCard> createState() => _WrappedCardState();
}

class _WrappedCardState extends State<_WrappedCard>
    with WidgetsBindingObserver {
  // '—' until loaded: 0 min / 0 KB before the pref read was a
  // fake zero flashed on every Home open.
  String time = '—', data = '—', top = '—';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Gate toggle must re-filter the top channel now, not on the
    // next app resume: an adult top stayed on Home after 18+ OFF.
    AdultGate.enabled.addListener(_gateLoad);
    AdultGate.unlockTick.addListener(_gateLoad);
    _load();
  }

  @override
  void dispose() {
    AdultGate.enabled.removeListener(_gateLoad);
    AdultGate.unlockTick.removeListener(_gateLoad);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _gateLoad() => _load();

  // Reload when the user comes back from the player.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _load();
  }

  int _loadGen = 0;

  Future<void> _load() async {
    // Gate toggle / resume / return-from-Wrapped can overlap loads:
    // only the newest may publish, or a slower load started while
    // 18+ was ON resurrects the adult top channel after gate OFF.
    final gen = ++_loadGen;
    try {
      final raw = await getPref('wrapped');
      final days = raw == null || raw.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(raw) as Map<String, dynamic>;
      final now = DateTime.now();
      final from = DateTime(now.year, now.month, now.day - 6)
          .toIso8601String()
          .substring(0, 10);
      final today = DateTime(now.year, now.month, now.day)
          .toIso8601String()
          .substring(0, 10);
      final channels = <String, num>{};
      num secs = 0, bytes = 0;
      for (final d in days.entries) {
        if (d.key.compareTo(from) < 0 || d.key.compareTo(today) > 0) {
          continue;
        }
        if (d.value is! Map) continue;
        for (final c in (d.value as Map).entries) {
          final v = c.value;
          if (v is! List || v.isEmpty || v[0] is! num) continue;
          // Clamp: corrupt negative values drew negative bars/times.
          final s = (v[0] as num) < 0 ? 0 : v[0] as num;
          final b = v.length > 1 && v[1] is num && (v[1] as num) > 0
              ? v[1] as num
              : 0;
          final name = '${c.key}';
          // Adult entries stay out of the totals too while the
          // gate is OFF/PIN-locked, matching WrappedScreen —
          // before, Home counted them and the two disagreed.
          if (!AdultGate.open && _adultRecent.hasMatch(name)) continue;
          secs += s;
          bytes += b;
          channels[name] = (channels[name] ?? 0) + s;
        }
      }
      var best = '—';
      num most = -1;
      channels.forEach((name, s) {
        // 0-second entries are not a "top channel".
        if (s > most && s > 0) {
          best = name;
          most = s;
        }
      });
      if (!mounted || gen != _loadGen) return;
      setState(() {
        // Real small usage must not read as fake 0 min / 0 KB.
        time = secs > 0 && secs < 60
            ? '${secs.round()} sec'
            : secs < 3600
                ? '${secs ~/ 60} min'
                : '${secs ~/ 3600} h ${(secs % 3600) ~/ 60} min';
        data = bytes >= 1 << 30
            ? '${(bytes / (1 << 30)).toStringAsFixed(2)} GB'
            : bytes >= 1 << 20
                ? '${(bytes / (1 << 20)).toStringAsFixed(1)} MB'
                : bytes > 0 && bytes < 1024
                    ? '${bytes.round()} B'
                    : '${(bytes / 1024).toStringAsFixed(bytes > 0 && bytes < 10240 ? 1 : 0)} KB';
        top = best;
      });
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) => Glass(
        onTap: () async {
          await pushOnce(context,
              opaqueRoute<void>((_) => const WrappedScreen()));
          _load();
        },
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            _Stat(time, 'watched this week'),
            _Stat(data, 'data this week'),
            _Stat(
                AdultGate.open || !_adultRecent.hasMatch(top) ? top : '—',
                'top channel'),
          ]),
          if (top == '—' && widget.onStart != null) ...[
            const SizedBox(height: 14),
            _Pill('▶  Start watching',
                primary: true, onTap: widget.onStart!),
          ],
        ]),
      );
}

class _Section extends StatelessWidget {
  const _Section(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 26, bottom: 12),
        child: Text(text,
            style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: Theme.of(context).colorScheme.onSurface)),
      );
}

class _Stat extends StatelessWidget {
  const _Stat(this.value, this.label);
  final String value;
  final String label;

  @override
  Widget build(BuildContext context) => Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style:
                    const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
            Text(label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant)),
          ],
        ),
      );
}

/// Pill button: solid when primary, glass otherwise.
class _Pill extends StatefulWidget {
  const _Pill(this.text, {required this.onTap, this.primary = false});
  final String text;
  final VoidCallback onTap;
  final bool primary;

  @override
  State<_Pill> createState() => _PillState();
}

class _PillState extends State<_Pill> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    if (!widget.primary) {
      return Glass(
        onTap: widget.onTap,
        radius: 24,
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 15),
        child: Text(widget.text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 16)),
      );
    }
    // Old Home: white pill, black text (monochrome glass).
    const ink = Color(0xFF111111);
    // Primary pill was a bare GestureDetector: no TalkBack button
    // (the non-primary Glass pill already had one via Glass).
    return Semantics(
      button: true,
      label: widget.text.replaceAll('▶', '').trim(),
      onTap: widget.onTap,
      child: GestureDetector(
      onTapDown: (_) => setState(() => _down = true),
      onTapUp: (_) => setState(() => _down = false),
      onTapCancel: () => setState(() => _down = false),
      onTap: widget.onTap,
      child: AnimatedScale(
        scale: _down ? .96 : 1,
        duration: const Duration(milliseconds: 120),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 15),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(26),
            gradient: const LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.white, Color(0xFFE9E7E0)]),
            border: Border.all(color: Colors.white70, width: 1.2),
            boxShadow: gfxOf(context) == 'lite'
                ? const []
                : [
                    BoxShadow(
                        color: Colors.white.withValues(alpha: .15),
                        blurRadius: 18,
                        offset: const Offset(0, 3),
                        blurStyle: BlurStyle.outer),
                    BoxShadow(
                        color: Colors.black.withValues(alpha: .35),
                        blurRadius: 14,
                        offset: const Offset(0, 6),
                        blurStyle: BlurStyle.outer),
                  ],
          ),
          child: ExcludeSemantics(
              child: Text(widget.text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      color: ink,
                      fontSize: 16,
                      fontWeight: FontWeight.w700))),
        ),
      ),
      ),
    );
  }
}

class _RoundButton extends StatelessWidget {
  const _RoundButton(this.icon, {required this.label, required this.onTap});
  final Path icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: label,
        onTap: onTap,
        child: Glass(
          onTap: onTap,
          radius: 24,
          padding: const EdgeInsets.all(12.5), // 23+25 = 48dp circle
          child:
              NavIcon(icon, color: Theme.of(context).colorScheme.onSurface),
        ),
      );
}

class _YouTubeLogo extends StatelessWidget {
  const _YouTubeLogo();

  @override
  Widget build(BuildContext context) => Container(
        width: 44,
        height: 32,
        decoration: BoxDecoration(
          color: const Color(0xFFFF0033),
          borderRadius: BorderRadius.circular(9),
        ),
        child: const Icon(Icons.play_arrow_rounded,
            color: Colors.white, size: 24),
      );
}

final _brand = brandPath();

class _Brand extends CustomPainter {
  const _Brand(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 464.1);
    canvas.drawPath(_brand, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_Brand old) => old.color != color;
}

/// Circular-arrow refresh glyph (24dp grid, like icons.dart).
Path _refreshIcon() => Path()
  ..addArc(
      Rect.fromCircle(center: const Offset(12, 12), radius: 8), -1.2, 4.6)
  ..moveTo(19.6, 3.6)
  ..lineTo(19.9, 8.4)
  ..lineTo(15.2, 7.4);

/// Channels / My Shows count pills (old Home). Channels count is the
/// merged library size (not favorites — that was the old bug here);
/// My Shows count is the local list (Firebase off: phone-only),
/// reloaded when the app resumes so a show added in My Shows shows.
class _CountsRow extends StatefulWidget {
  const _CountsRow({required this.onOpenTab});
  final ValueChanged<int> onOpenTab;
  @override
  State<_CountsRow> createState() => _CountsRowState();
}

class _CountsRowState extends State<_CountsRow>
    with WidgetsBindingObserver {
  int? _shows;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _load();
  }

  Future<void> _load() async {
    try {
      final raw = await getPref('myShowsLocal');
      final list = raw == null || raw.isEmpty ? const [] : jsonDecode(raw);
      if (mounted) {
        setState(() => _shows = list is List ? list.length : 0);
      }
    } catch (_) {
      if (mounted) setState(() => _shows = 0);
    }
  }

  @override
  Widget build(BuildContext context) => Wrap(
        spacing: 10,
        runSpacing: 10,
        children: [
          ValueListenableBuilder(
            valueListenable: library,
            builder: (_, lib, __) => _Pill(
                lib == null
                    ? 'Channels (…)'
                    : 'Channels (${_comma(lib.channels.length)})',
                onTap: () => widget.onOpenTab(1)),
          ),
          _Pill(_shows == null ? 'My Shows (…)' : 'My Shows (${_comma(_shows!)})',
              onTap: () async {
            await pushOnce(context,
                opaqueRoute<void>((_) => const ShowsScreen()));
            _load();
          }),
        ],
      );
}
