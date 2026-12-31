// Manga Characters section for Onair (Ruposh 2026-12-28, NO PUSH).
// Cast/stars-style character profiles inside Manga: popular rail on
// the Dark Editorial home, browse + search page, full profile page
// (image, bio + Bangla translate, age/gender/blood/DOB, favourites,
// appearances with role, voice actors, related characters, source
// label). Data: anime_characters.dart AniList -> Tenrai -> Kitsu,
// keyless, cached, adult appearances fail-closed unless the caller
// passes the open 18+ gate state. No fake characters, ever: an
// empty answer hides the rail and the browse page says so plainly.
import 'dart:async';

import 'package:flutter/material.dart';

import 'adult.dart' show AdultGate;
import 'i18n.dart' show language;
import 'adult_fetch.dart' show workerTranslateBangla;
import 'anime_characters.dart';
import 'theme.dart' show gridCols, pushOnce;
import 'voice_input.dart';

String _ct(String en, String bn, String ja) =>
    language.value == 'bn' ? bn : language.value == 'ja' ? ja : en;

const Color _cBg = Color(0xFF0A0A0B);
const Color _cCard = Color(0xFF161618);
const Color _cRed = Color(0xFFE5484D);
const Color _cMuted = Color(0xFF9A9AA3);

TextStyle _cHead(double size) => TextStyle(
      color: Colors.white,
      fontSize: size,
      fontWeight: FontWeight.w900,
      letterSpacing: 0.4,
      height: 1.05,
    );

bool _gateOpen(bool adultOnly) => !adultOnly || AdultGate.open;

Widget _charImage(AnimeCharacter c, double w, double h) {
  final Widget fallback = Container(
    width: w,
    height: h,
    color: _cCard,
    child: const Icon(Icons.person, color: _cMuted, size: 34),
  );
  if (c.image == null || c.image!.isEmpty) return fallback;
  return Image.network(c.image!,
      width: w,
      height: h,
      fit: BoxFit.cover,
      // Decode near display size only (grid cell ~118dp): full-res
      // portraits for hundreds of scrolled cards = lag/OOM on phone.
      cacheWidth: w.isFinite ? (w * 2).round() : 320,
      errorBuilder: (_, __, ___) => fallback);
}

String _favLabel(int n) {
  if (n >= 100000) return '♥ ${(n / 1000).round()}k';
  if (n >= 1000) return '♥ ${(n / 1000).toStringAsFixed(1)}k';
  return '♥ $n';
}

void openCharacterProfile(BuildContext context, AnimeCharacter c,
    {bool adultOnly = false}) {
  if (!_gateOpen(adultOnly)) return;
  pushOnce(
      context,
      MaterialPageRoute<void>(
          builder: (_) =>
              MangaCharacterProfileScreen(character: c, adultOnly: adultOnly)));
}

Widget _charCard(BuildContext context, AnimeCharacter c,
    {required bool adultOnly, double width = 104}) {
  if (!width.isFinite || width <= 0) width = 118;
  return GestureDetector(
    onTap: () => openCharacterProfile(context, c, adultOnly: adultOnly),
    child: SizedBox(
      width: width,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: _charImage(c, width, width * 1.32),
        ),
        const SizedBox(height: 6),
        Text(c.name.toUpperCase(),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w800,
                height: 1.15)),
        if (c.favourites != null)
          Text(_favLabel(c.favourites!),
              style: const TextStyle(color: _cRed, fontSize: 11)),
        if (c.role != null && c.role!.isNotEmpty)
          Text(c.role!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: _cMuted, fontSize: 10.5)),
      ]),
    ),
  );
}

/// Home section: CHARACTERS rail (popular) + SEE ALL browse page.
class MangaCharactersSection extends StatefulWidget {
  const MangaCharactersSection({super.key, this.adultOnly = false});
  final bool adultOnly;
  @override
  State<MangaCharactersSection> createState() =>
      _MangaCharactersSectionState();
}

class _MangaCharactersSectionState extends State<MangaCharactersSection> {
  List<AnimeCharacter>? _chars;
  // Infinite rail (Ruposh 2026-12-31): horizontal near-end
  // pages the popular list; SEE ALL keeps its own paging.
  int _page = 1;
  bool _moreBusy = false;
  bool _noMore = false;
  int _emptyStreak = 0;
  int _staleStreak = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(MangaCharactersSection old) {
    super.didUpdateWidget(old);
    if (old.adultOnly != widget.adultOnly) {
      _chars = null;
      _page = 1;
      _noMore = false;
      _emptyStreak = 0;
      _staleStreak = 0;
      _load();
    }
  }

  Future<void> _load() async {
    final bool adult = widget.adultOnly && AdultGate.open;
    final List<AnimeCharacter> rows =
        await AnimeCharacterService(allowAdult: adult)
            .popularCharacters(limit: 18);
    if (!mounted) return;
    if (widget.adultOnly && !AdultGate.open) {
      setState(() => _chars = const <AnimeCharacter>[]);
      return;
    }
    setState(() {
      _chars = rows;
      _page = 1;
      _noMore = rows.length < 18;
    });
  }

  Future<void> _loadMore() async {
    if (_moreBusy || _noMore || _chars == null || _chars!.isEmpty) {
      return;
    }
    if (!_gateOpen(widget.adultOnly)) return;
    _moreBusy = true;
    final bool adult = widget.adultOnly && AdultGate.open;
    List<AnimeCharacter> next;
    try {
      next = await AnimeCharacterService(allowAdult: adult)
          .popularCharacters(page: _page + 1, limit: 18);
    } catch (_) {
      next = const <AnimeCharacter>[];
    }
    if (!mounted) return;
    _moreBusy = false;
    if (!_gateOpen(widget.adultOnly)) return;
    if (next.isEmpty) {
      // Transient empty retries the same page on the next
      // near-end hit; 3 empties = truly exhausted.
      if (++_emptyStreak >= 3) _noMore = true;
      return;
    }
    _emptyStreak = 0;
    _page++;
    final Set<String> seen = <String>{
      for (final AnimeCharacter c in _chars!) '${c.source}:${c.id}',
    };
    final List<AnimeCharacter> add = next
        .where((AnimeCharacter c) => seen.add('${c.source}:${c.id}'))
        .toList();
    if (next.length < 18) _noMore = true;
    if (add.isEmpty) {
      if (++_staleStreak >= 2) _noMore = true;
      return;
    }
    _staleStreak = 0;
    setState(() => _chars = <AnimeCharacter>[..._chars!, ...add]);
  }

  @override
  Widget build(BuildContext context) {
    final List<AnimeCharacter>? chars = _chars;
    // No blank anything (Ruposh 2026-12-28): hide the whole
    // section until real character rows arrive.
    if (chars == null || chars.isEmpty) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 22, 16, 4),
        child: Row(children: [
          Expanded(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(_ct('CHARACTERS // CAST', 'চরিত্র // CAST', 'キャラクター // CAST'), style: _cHead(19)),
                  Text(_ct('Every character profile, in one place', 'সব character-এর profile, এক জায়গায়', 'すべてのキャラクタープロフィール'),
                      style: const TextStyle(color: _cMuted, fontSize: 12)),
                ]),
          ),
          TextButton(
            onPressed: () {
              if (!_gateOpen(widget.adultOnly)) return;
              pushOnce(
                  context,
                  MaterialPageRoute<void>(
                      builder: (_) => MangaCharactersScreen(
                          adultOnly: widget.adultOnly,
                          // Seed with the rail rows already on
                          // screen: SEE ALL must never open blank
                          // while page 1 loads (phone 2026-12-29).
                          initialRows: chars)));
            },
            child: Text(_ct('SEE ALL', 'সব দেখাও', 'すべて見る'),
                style: TextStyle(
                    color: _cRed, fontWeight: FontWeight.w900)),
          ),
        ]),
      ),
      SizedBox(
        height: 196,
        child: NotificationListener<ScrollNotification>(
          onNotification: (ScrollNotification n) {
            if (n.depth == 0 &&
                n.metrics.axis == Axis.horizontal &&
                n.metrics.extentAfter < 500) {
              _loadMore();
            }
            return false;
          },
          child: ListView.builder(
                scrollDirection: Axis.horizontal,
                clipBehavior: Clip.none,
                cacheExtent: 600,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                itemCount: chars.length,
                itemBuilder: (_, int i) => Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: _charCard(context, chars[i],
                        adultOnly: widget.adultOnly)),
              ),
        ),
      ),
    ]);
  }
}

/// Browse + search all characters. Popular grid by default,
/// debounced live search, load-more pages the popular list.
class MangaCharactersScreen extends StatefulWidget {
  const MangaCharactersScreen(
      {super.key, this.adultOnly = false, this.initialRows});
  final bool adultOnly;
  final List<AnimeCharacter>? initialRows;
  @override
  State<MangaCharactersScreen> createState() => _MangaCharactersState();
}

class _MangaCharactersState extends State<MangaCharactersScreen> {
  final TextEditingController _box = TextEditingController();
  Timer? _debounce;
  List<AnimeCharacter>? _rows;
  String _query = '';
  int _page = 1;
  bool _moreBusy = false;
  bool _noMore = false;
  int _emptyStreak = 0;
  int _staleStreak = 0;
  final ScrollController _scroll = ScrollController();

  bool get _adult => widget.adultOnly && AdultGate.open;
  AnimeCharacterService get _svc =>
      AnimeCharacterService(allowAdult: _adult);

  @override
  void initState() {
    super.initState();
    // Rail rows first paint; page 1 replaces them when it lands.
    if (widget.initialRows != null && widget.initialRows!.isNotEmpty) {
      _rows = widget.initialRows;
    }
    AdultGate.enabled.addListener(_gateChanged);
    _scroll.addListener(() {
      // Infinite scroll: start the next page ~2 screens before the
      // end so it is already there when the user arrives.
      if (_scroll.hasClients &&
          _scroll.position.pixels >
              _scroll.position.maxScrollExtent - 1400) {
        _loadMore();
      }
    });
    _loadPopular();
  }

  @override
  void dispose() {
    AdultGate.enabled.removeListener(_gateChanged);
    _debounce?.cancel();
    _scroll.dispose();
    _box.dispose();
    super.dispose();
  }

  void _gateChanged() {
    if (widget.adultOnly && !AdultGate.open && mounted) {
      Navigator.of(context).maybePop();
    }
  }

  Future<void> _loadPopular() async {
    // UI deadline: sources get 25s total here; after that the
    // page shows Retry instead of sitting blank forever. (The
    // service lanes have their own shorter deadlines; this is
    // the last guard if a lane still stalls.)
    List<AnimeCharacter> rows;
    try {
      rows = await _svc
          .popularCharacters(page: 1, limit: 24)
          .timeout(const Duration(seconds: 25));
    } catch (_) {
      rows = const <AnimeCharacter>[];
    }
    if (!mounted || !_gateOpen(widget.adultOnly)) return;
    if (rows.isEmpty && _rows != null && _rows!.isNotEmpty) {
      // Page 1 failed but rail seed rows are on screen: keep
      // them, scroll can still try page 2. Never blank out
      // real characters for a failed refresh.
      setState(() {
        _page = 1;
        _noMore = false;
        _emptyStreak = 0;
        _staleStreak = 0;
      });
      return;
    }
    setState(() {
      _rows = rows;
      _page = 1;
      _noMore = rows.length < 24;
      _emptyStreak = 0;
      _staleStreak = 0;
    });
    _maybeFill();
  }

  void _onQuery(String q) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 450), () async {
      final String query = q.trim();
      if (!mounted) return;
      setState(() {
        _query = query;
        _rows = null;
      });
      List<AnimeCharacter> rows;
      try {
        rows = await (query.isEmpty
                ? _svc.popularCharacters(page: 1, limit: 24)
                : _svc.searchCharacters(query, limit: 24))
            .timeout(const Duration(seconds: 25));
      } catch (_) {
        rows = const <AnimeCharacter>[];
      }
      if (!mounted || _query != query || !_gateOpen(widget.adultOnly)) {
        return;
      }
      setState(() {
        _rows = rows;
        _page = 1;
        _noMore = rows.length < 24;
        _emptyStreak = 0;
        _staleStreak = 0;
      });
      _maybeFill();
    });
  }

  // First page shorter than the screen = nothing to scroll, so the
  // scroll listener never fires; keep filling until scrollable.
  void _maybeFill() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _noMore || _rows == null || _rows!.isEmpty) return;
      if (_scroll.hasClients &&
          _scroll.position.maxScrollExtent < 1400) {
        _loadMore();
      }
    });
  }

  Future<void> _loadMore() async {
    if (_moreBusy || _noMore || _rows == null) return;
    final String q = _query;
    final int wantPage = _page + 1;
    setState(() => _moreBusy = true);
    List<AnimeCharacter> next;
    try {
      next = q.isEmpty
          ? await _svc.popularCharacters(page: wantPage, limit: 24)
          : await _svc.searchCharacters(q, limit: 24, page: wantPage);
    } catch (_) {
      // A thrown lane must not leave _moreBusy stuck true.
      next = const <AnimeCharacter>[];
    }
    if (!mounted || !_gateOpen(widget.adultOnly)) return;
    if (_query != q) {
      // Search changed while this page was loading: stale page must
      // not append into the new result list.
      setState(() => _moreBusy = false);
      return;
    }
    bool addedAny = false;
    bool stalePage = false;
    setState(() {
      _moreBusy = false;
      if (next.isEmpty) {
        // Transient empty retries the same page on the next
        // bottom hit; only 3 empties mean truly exhausted.
        if (++_emptyStreak >= 3) _noMore = true;
      } else {
        _emptyStreak = 0;
        _page++;
        final Set<String> seen = <String>{
          for (final AnimeCharacter c in _rows ?? const <AnimeCharacter>[])
            '${c.source}:${c.id}',
        };
        final List<AnimeCharacter> add = next
            .where((AnimeCharacter c) =>
                seen.add('${c.source}:${c.id}'))
            .toList();
        addedAny = add.isNotEmpty;
        stalePage = !addedAny;
        _rows = <AnimeCharacter>[...?_rows, ...add];
        if (next.length < 24) {
          _noMore = true;
        } else if (stalePage) {
          // Full page of repeats (lane ignoring page): end
          // after 2 stale pages, never spin forever.
          if (++_staleStreak >= 2) _noMore = true;
        } else {
          _staleStreak = 0;
        }
      }
    });
    if (stalePage && !_noMore) {
      // Page cursor advanced but nothing seated: fetch the
      // next page without waiting for a scroll wiggle.
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _loadMore());
    } else {
      _maybeFill();
    }
  }

  void _retry() {
    setState(() => _rows = null);
    if (_query.isEmpty) {
      _loadPopular();
    } else {
      _onQuery(_query);
    }
  }

  // Loading must LOOK like loading: the old skeleton cards were
  // 0xFF161618 on a 0xFF0A0A0B page — invisible, so a slow load
  // read as a blank black page (Ruposh phone 2026-12-29).
  Widget _skeletonGrid(BuildContext context) => Column(children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 14),
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(
                    strokeWidth: 2.4, color: _cRed)),
            const SizedBox(width: 10),
            Text(
                _ct('Loading characters…', 'Character load হচ্ছে…',
                    'キャラクター読み込み中…'),
                style: const TextStyle(color: _cMuted, fontSize: 13)),
          ]),
        ),
        Expanded(child: _skeletonCards(context)),
      ]);

  Widget _skeletonCards(BuildContext context) => GridView.builder(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: gridCols(context, target: 118),
          crossAxisSpacing: 12,
          mainAxisSpacing: 16,
          childAspectRatio: 0.58,
        ),
        itemCount: 12,
        itemBuilder: (_, __) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                  child: Container(
                      decoration: BoxDecoration(
                          color: const Color(0xFF26262B),
                          borderRadius: BorderRadius.circular(12)))),
              const SizedBox(height: 8),
              Container(
                  height: 12, width: 72, color: const Color(0xFF26262B)),
              const SizedBox(height: 6),
              Container(
                  height: 10, width: 44, color: const Color(0xFF26262B)),
            ]),
      );

  @override
  Widget build(BuildContext context) {
    if (!_gateOpen(widget.adultOnly)) {
      return Scaffold(
          backgroundColor: _cBg,
          body: Center(
              child: Text(_ct('18+ is OFF', '18+ বন্ধ আছে', '18+はオフです'),
                  style: const TextStyle(color: Colors.white))));
    }
    final List<AnimeCharacter>? rows = _rows;
    return Scaffold(
      backgroundColor: _cBg,
      appBar: AppBar(
        automaticallyImplyLeading: false,
        backgroundColor: _cBg,
        foregroundColor: Colors.white,
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(_ct('CHARACTERS', 'চরিত্র', 'キャラクター'), style: _cHead(19)),
          Text(
              _adult
                  ? 'MANGA // 18+ // CAST & STARS'
                  : _ct('CAST & STARS // ALL CHARACTERS', 'CAST & STARS // সব character', 'CAST & STARS // 全キャラクター'),
              style: const TextStyle(
                  color: _cMuted, fontSize: 10, letterSpacing: 1)),
        ]),
      ),
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: TextField(
              controller: _box,
              onChanged: _onQuery,
              style: const TextStyle(color: Colors.white),
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: _ct('Search characters — Luffy, Gojo, Mikasa…', 'Character খোঁজো — Luffy, Gojo, Mikasa…', 'キャラクター検索 — Luffy, Gojo, Mikasa…'),
                hintStyle: const TextStyle(color: _cMuted),
                prefixIcon: const Icon(Icons.search, color: _cMuted),
                suffixIcon: VoiceMicButton(
                    controller: _box,
                    mode: VoiceMode.search,
                    size: 34,
                    iconSize: 19,
                    onSearch: _onQuery),
                filled: true,
                fillColor: _cCard,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(24),
                  borderSide: const BorderSide(color: Colors.white24),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(24),
                  borderSide: const BorderSide(color: Colors.white24),
                ),
                isDense: true,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                  _query.isEmpty
                      ? _ct('POPULAR // MOST FAVOURITED', 'জনপ্রিয় // সবচেয়ে পছন্দের', '人気 // お気に入り順')
                      : '${_ct('RESULTS', 'ফলাফল', '結果')} // "${_query.toUpperCase()}"',
                  style: const TextStyle(
                      color: _cMuted, fontSize: 11, letterSpacing: 1)),
            ),
          ),
          Expanded(
            child: rows == null
                ? _skeletonGrid(context)
                : rows.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(mainAxisSize: MainAxisSize.min, children: [
                            Text(
                                _query.isEmpty
                                    ? _ct('Characters could not load. Check your connection and try again.', 'Character load হয়নি। Connection দেখে আবার চেষ্টা করো।', 'キャラクターを読み込めませんでした。接続を確認して再試行してください。')
                                    : _ct('No character found. Try another name.', 'Character পাওয়া গেল না। অন্য নামে খোঁজো।', 'キャラクターが見つかりません。別の名前で検索してください。'),
                                textAlign: TextAlign.center,
                                style: const TextStyle(color: _cMuted)),
                            const SizedBox(height: 14),
                            OutlinedButton(
                              onPressed: _retry,
                              child: Text(_ct('Retry', 'আবার চেষ্টা', '再試行')),
                            ),
                          ]),
                        ),
                      )
                    // Lazy infinite grid: SliverGrid.builder builds
                    // only on-screen (+cacheExtent) cards. The old
                    // shrinkWrap GridView inside ListView built
                    // EVERY loaded card + image at once, so long
                    // scrolling got heavier page after page.
                    : CustomScrollView(
                        controller: _scroll,
                        cacheExtent: 900,
                        slivers: [
                          SliverPadding(
                            padding:
                                const EdgeInsets.fromLTRB(16, 0, 16, 8),
                            sliver: SliverGrid.builder(
                              gridDelegate:
                                  SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount:
                                    gridCols(context, target: 118),
                                crossAxisSpacing: 12,
                                mainAxisSpacing: 16,
                                childAspectRatio: 0.58,
                              ),
                              itemCount: rows.length,
                              // Finite cell width: double.infinity made
                              // the image height infinite, layout broke
                              // and SEE ALL painted blank black
                              // (Ruposh phone Beta 201).
                              itemBuilder: (_, int i) {
                                final int cols =
                                    gridCols(context, target: 118);
                                final double cellW = (MediaQuery.sizeOf(
                                            context)
                                        .width -
                                    32 -
                                    (cols - 1) * 12) /
                                    cols;
                                return _charCard(context, rows[i],
                                    adultOnly: widget.adultOnly,
                                    width: cellW);
                              },
                            ),
                          ),
                          SliverToBoxAdapter(
                            child: Padding(
                              padding:
                                  const EdgeInsets.only(bottom: 28, top: 8),
                              child: Center(
                                child: _noMore
                                    ? Text(
                                        _ct('— End —', '— শেষ —', '— 終わり —'),
                                        style: const TextStyle(
                                            color: _cMuted, fontSize: 12))
                                    : const SizedBox(
                                        width: 22,
                                        height: 22,
                                        child: CircularProgressIndicator(
                                            strokeWidth: 2.4,
                                            color: _cRed)),
                              ),
                            ),
                          ),
                        ],
                      ),
          ),
        ]),
      ),
    );
  }
}

/// Full character profile, cast/stars style.
class MangaCharacterProfileScreen extends StatefulWidget {
  const MangaCharacterProfileScreen(
      {super.key, required this.character, this.adultOnly = false});
  final AnimeCharacter character;
  final bool adultOnly;
  @override
  State<MangaCharacterProfileScreen> createState() =>
      _MangaCharacterProfileState();
}

class _MangaCharacterProfileState
    extends State<MangaCharacterProfileScreen> {
  late AnimeCharacter _c;
  List<AnimeCharacter> _related = const <AnimeCharacter>[];
  String _bangla = '';
  bool _translating = false;

  bool get _adult => widget.adultOnly && AdultGate.open;

  @override
  void initState() {
    super.initState();
    _c = widget.character;
    AdultGate.enabled.addListener(_gateChanged);
    _enrich();
  }

  @override
  void dispose() {
    AdultGate.enabled.removeListener(_gateChanged);
    super.dispose();
  }

  void _gateChanged() {
    if (widget.adultOnly && !AdultGate.open && mounted) {
      Navigator.of(context).maybePop();
    }
  }

  Future<void> _enrich() async {
    final AnimeCharacterService svc =
        AnimeCharacterService(allowAdult: _adult);
    final AnimeCharacter full = await svc.fullCharacter(_c);
    if (!mounted || !_gateOpen(widget.adultOnly)) return;
    setState(() => _c = full);
    final List<AnimeCharacter> rel = await svc.relatedCharacters(full);
    if (!mounted || !_gateOpen(widget.adultOnly)) return;
    setState(() => _related = rel);
  }

  Future<void> _translateBio() async {
    final String bio = (_c.description ?? '').trim();
    if (bio.isEmpty || _translating) return;
    setState(() => _translating = true);
    try {
      final List<String> out = await workerTranslateBangla(<String>[
        String.fromCharCodes(bio.runes.take(3600)),
      ]);
      if (!mounted || !_gateOpen(widget.adultOnly)) return;
      final String clean =
          out.where((String l) => l.trim().isNotEmpty).join('\n\n');
      setState(() => _bangla =
          clean.isEmpty ? _ct('Translation did not arrive, try again.', 'Translation আসেনি, আবার চেষ্টা করো।', '翻訳が届きませんでした。もう一度試してください。') : clean);
    } catch (_) {
      if (mounted) {
        setState(() => _bangla = _ct('Translation did not arrive, try again.', 'Translation আসেনি, আবার চেষ্টা করো।', '翻訳が届きませんでした。もう一度試してください。'));
      }
    } finally {
      if (mounted) setState(() => _translating = false);
    }
  }

  Widget _chip(String text, {bool red = false}) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: red ? _cRed : Colors.white.withOpacity(0.12),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(text,
            style: const TextStyle(
                color: Colors.white,
                fontSize: 11,
                fontWeight: FontWeight.w800)),
      );

  @override
  Widget build(BuildContext context) {
    if (!_gateOpen(widget.adultOnly)) {
      return Scaffold(
          backgroundColor: _cBg,
          body: Center(
              child: Text(_ct('18+ is OFF', '18+ বন্ধ আছে', '18+はオフです'),
                  style: const TextStyle(color: Colors.white))));
    }
    final AnimeCharacter c = _c;
    final String bio = (c.description ?? '').trim();
    final List<Widget> chips = <Widget>[
      if (c.role != null && c.role!.isNotEmpty) _chip(c.role!, red: true),
      if (c.gender != null && c.gender!.isNotEmpty) _chip(c.gender!),
      if (c.age != null && c.age!.isNotEmpty) _chip('Age ${c.age}'),
      if (c.bloodType != null && c.bloodType!.isNotEmpty)
        _chip('Blood ${c.bloodType}'),
      if (c.dateOfBirth != null && c.dateOfBirth!.isNotEmpty)
        _chip('DOB ${c.dateOfBirth}'),
      if (c.favourites != null) _chip(_favLabel(c.favourites!)),
    ];
    return Scaffold(
      backgroundColor: _cBg,
      appBar: AppBar(
        automaticallyImplyLeading: false,
        backgroundColor: _cBg,
        foregroundColor: Colors.white,
        title: Text(_ct('CHARACTER // PROFILE', 'চরিত্র // PROFILE', 'キャラクター // PROFILE'), style: _cHead(15)),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 40),
          children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: _charImage(c, 128, 172),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(c.name.toUpperCase(), style: _cHead(25)),
                      if (c.nativeName != null && c.nativeName!.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(c.nativeName!,
                              style: const TextStyle(
                                  color: _cMuted, fontSize: 14)),
                        ),
                      if (c.aliases.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(c.aliases.take(4).join(' · '),
                              style: const TextStyle(
                                  color: _cMuted, fontSize: 12)),
                        ),
                      const SizedBox(height: 10),
                      Wrap(spacing: 6, runSpacing: 6, children: chips),
                    ]),
              ),
            ]),
            const SizedBox(height: 22),
            Text(_ct('BIO', 'পরিচিতি', 'プロフィール'), style: _cHead(18)),
            const SizedBox(height: 8),
            Text(bio.isEmpty ? _ct('No bio from this source yet.', 'Bio এখনো আসেনি এই source থেকে।', 'このソースにはまだプロフィールがありません。') : bio,
                style: const TextStyle(
                    color: Colors.white70, height: 1.5, fontSize: 14.5)),
            if (bio.isNotEmpty) ...[
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: _translating ? null : _translateBio,
                icon: const Icon(Icons.translate, size: 17),
                label: Text(_ct('Translate to Bangla', 'বাংলায় অনুবাদ', 'ベンガル語に翻訳')),
              ),
              if (_bangla.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: SelectableText(_bangla,
                      style: const TextStyle(
                          color: Colors.white70, height: 1.5)),
                ),
            ],
            if (c.voiceActors.isNotEmpty) ...[
              const SizedBox(height: 24),
              Text(_ct('VOICE ACTORS', 'কণ্ঠশিল্পী', '声優'), style: _cHead(18)),
              const SizedBox(height: 6),
              for (final AnimeVoiceActor v in c.voiceActors)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: v.image == null || v.image!.isEmpty
                      ? const CircleAvatar(
                          backgroundColor: _cCard,
                          child: Icon(Icons.mic, color: _cMuted))
                      : CircleAvatar(
                          backgroundImage: NetworkImage(v.image!)),
                  title: Text(v.name,
                      style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w800)),
                  subtitle: Text(
                      <String?>[v.nativeName, v.language]
                          .whereType<String>()
                          .where((String s) => s.isNotEmpty)
                          .join(' · '),
                      style: const TextStyle(color: _cMuted)),
                ),
            ],
            if (c.appearances.isNotEmpty) ...[
              const SizedBox(height: 24),
              Text(_ct('APPEARS IN', 'যেখানে আছে', '登場作品'), style: _cHead(18)),
              const SizedBox(height: 6),
              for (final AnimeAppearance a in c.appearances)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: a.cover == null || a.cover!.isEmpty
                      ? Container(width: 42, height: 58, color: _cCard)
                      : Image.network(a.cover!,
                          width: 42,
                          height: 58,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) =>
                              Container(width: 42, height: 58, color: _cCard)),
                  title: Text(a.title,
                      style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w800)),
                  subtitle: Text(
                      <String?>[a.type, a.role]
                          .whereType<String>()
                          .where((String s) => s.isNotEmpty)
                          .join(' · '),
                      style: const TextStyle(color: _cMuted)),
                ),
            ],
            if (_related.isNotEmpty) ...[
              const SizedBox(height: 24),
              Text(_ct('RELATED CHARACTERS', 'সম্পর্কিত চরিত্র', '関連キャラクター'), style: _cHead(18)),
              const SizedBox(height: 10),
              SizedBox(
                height: 196,
                child: ListView.builder(
                  scrollDirection: Axis.horizontal,
                  clipBehavior: Clip.none,
                  itemCount: _related.length,
                  itemBuilder: (_, int i) => Padding(
                      padding: const EdgeInsets.only(right: 12),
                      child: _charCard(context, _related[i],
                          adultOnly: widget.adultOnly)),
                ),
              ),
            ],
            const SizedBox(height: 20),
            Text('Source: ${c.source} · AniList → Tenrai → Kitsu',
                style: const TextStyle(color: _cMuted, fontSize: 11)),
          ],
        ),
      ),
    );
  }
}

/// Cast rail for one manga/anime title (detail page). Tap opens
/// the full profile. Empty answer hides the section, no fake cast.
class MangaTitleCastRail extends StatefulWidget {
  const MangaTitleCastRail(
      {super.key,
      required this.title,
      this.manga = true,
      this.adultOnly = false});
  final String title;
  final bool manga;
  final bool adultOnly;
  @override
  State<MangaTitleCastRail> createState() => _MangaTitleCastRailState();
}

class _MangaTitleCastRailState extends State<MangaTitleCastRail> {
  List<AnimeCharacter>? _chars;

  @override
  void initState() {
    super.initState();
    AnimeCharacterService(allowAdult: widget.adultOnly && AdultGate.open)
        .charactersForTitle(widget.title, manga: widget.manga)
        .then((List<AnimeCharacter> v) {
      if (mounted) setState(() => _chars = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    final List<AnimeCharacter>? chars = _chars;
    // No blank anything (Ruposh 2026-12-28): hide the whole
    // section until real character rows arrive.
    if (chars == null || chars.isEmpty) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const SizedBox(height: 22),
      Text(_ct('CHARACTERS // CAST', 'চরিত্র // CAST', 'キャラクター // CAST'), style: _cHead(18)),
      const SizedBox(height: 10),
      SizedBox(
        height: 196,
        child: ListView.builder(
                scrollDirection: Axis.horizontal,
                clipBehavior: Clip.none,
                cacheExtent: 600,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                itemCount: chars.length,
                itemBuilder: (_, int i) => Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: _charCard(context, chars[i],
                        adultOnly: widget.adultOnly)),
              ),
      ),
    ]);
  }
}
