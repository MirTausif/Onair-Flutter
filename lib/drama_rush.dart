import 'dart:async';
import 'net_image.dart';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'adult_fetch.dart' show imageHeadersFor, workerImgProxy;
import 'bridge.dart' show adminVerified, browse;
import 'i18n.dart' show tr;
import 'theme.dart' show LiquidGlass, pushOnce;
import 'youtube.dart' show YtStream, nativeYtStreams;

/// Drama Rush (old app build-91 index.html, the `dr-` script):
/// 164 Hindi-dubbed Chinese micro dramas on YouTube, exact old
/// dataset, chips, card, detail and portrait player. The old
/// word-search ("drama" / sub-word in the Show catalogue) is gone:
/// the Show "Drama Rush" chip shows this section instead.
class DramaItem {
  const DramaItem({
    required this.id,
    required this.title,
    required this.zh,
    required this.zhMeaning,
    required this.alsoKnownAs,
    required this.channel,
    required this.durationSec,
    required this.views,
    required this.tags,
    required this.episodes,
    required this.cast,
    required this.characters,
    required this.poster,
    required this.thumb,
    required this.desc,
  });

  final String id; // YouTube video id
  final String title;
  final String zh; // Chinese title
  final String zhMeaning;
  final List<String> alsoKnownAs;
  final String channel; // admin-only, like old sitesIsAdmin
  final int durationSec;
  final int views;
  final List<String> tags;
  final int episodes; // original episode count, 0 = unknown
  final List<String> cast;
  final List<String> characters;
  final String poster;
  final String thumb;
  final String desc;
}

List<DramaItem>? _cache;

List<DramaItem> get dramaItems {
  final cached = _cache;
  if (cached != null) return cached;
  List<String> strs(dynamic v) => [
        if (v is List)
          for (final e in v)
            if ('$e'.trim().isNotEmpty) '$e',
      ];
  int num_(dynamic v) => v is num ? v.toInt() : 0;
  final raw = jsonDecode(_dramaJson) as List;
  return _cache = [
    for (final e in raw)
      if (e is Map)
        DramaItem(
          id: '${e['id'] ?? ''}',
          title: '${e['t'] ?? ''}',
          zh: '${e['zh'] ?? ''}',
          zhMeaning: '${e['zhe'] ?? ''}',
          alsoKnownAs: strs(e['al']),
          channel: '${e['ch'] ?? ''}',
          durationSec: num_(e['du']),
          views: num_(e['vw']),
          tags: strs(e['tg']),
          episodes: num_(e['ep']),
          cast: strs(e['ca']),
          characters: strs(e['cr']),
          poster: '${e['p'] ?? ''}',
          thumb: '${e['th'] ?? ''}',
          desc: '${e['ds'] ?? ''}',
        ),
  ];
}

/// Old chip rail, old order and old tag mapping:
/// All / CEO / Romance / Family / Village / Power / Rebirth /
/// Revenge / Drama (counts 164/122/62/48/28/27/18/13/10).
const dramaChips = <(String, String)>[
  ('All', ''),
  ('CEO', 'CEO/Billionaire'),
  ('Romance', 'Marriage/Romance'),
  ('Family', 'Family'),
  ('Village', 'Farmer/Rural'),
  ('Power', 'System/Power'),
  ('Rebirth', 'Rebirth/Time'),
  ('Revenge', 'Revenge'),
  ('Drama', 'Drama'),
];

const _grad = LinearGradient(
  colors: [Color(0xFFFF4668), Color(0xFFFF8A3C)],
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
);
const _playGrad = LinearGradient(
  colors: [Color(0xFFFF2D55), Color(0xFFFF5A3C)],
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
);

/// Old n(): 865K / 5.6M / 10M.
String dramaViews(int v) {
  if (v <= 0) return '';
  if (v >= 1000000) {
    final m = v / 1000000;
    return '${m >= 10 ? m.round() : (m * 10).round() / 10}M';
  }
  if (v >= 1000) return '${(v / 1000).round()}K';
  return '$v';
}

/// Old r(): 2h 6m / 2h / 45m.
String dramaDuration(int sec) {
  if (sec <= 0) return '';
  final h = sec ~/ 3600;
  final m = ((sec % 3600) / 60).round();
  if (h == 0) return '${m}m';
  return m == 0 ? '${h}h' : '${h}h ${m}m';
}

String _clock(int ms) {
  final s = math.max(0, ms ~/ 1000);
  final h = s ~/ 3600, m = (s % 3600) ~/ 60, r = s % 60;
  final mm = h > 0 ? '$m'.padLeft(2, '0') : '$m';
  return '${h > 0 ? '$h:' : ''}$mm:${'$r'.padLeft(2, '0')}';
}

/// Old d(): poster over the YouTube thumb; a poster that fails
/// falls back to the thumb, never a dead box while the thumb
/// works. No poster: thumb contained over its own blurred fill.
class _DramaPoster extends StatefulWidget {
  const _DramaPoster(this.item,
      {this.cacheWidth = 342, this.alignment = Alignment.center});
  final DramaItem item;
  final int cacheWidth;
  final Alignment alignment;
  @override
  State<_DramaPoster> createState() => _DramaPosterState();
}

class _DramaPosterState extends State<_DramaPoster> {
  bool _posterFailed = false;
  // Transient poster failure retries instead of permanently
  // dropping to the thumb/box for the card's life on screen.
  int _attempt = 0;
  bool _retryArmed = false;
  Timer? _retryTimer;

  @override
  void dispose() {
    _retryTimer?.cancel();
    super.dispose();
  }

  @override
  void didUpdateWidget(_DramaPoster old) {
    super.didUpdateWidget(old);
    if (old.item.id != widget.item.id ||
        old.item.poster != widget.item.poster ||
        old.item.thumb != widget.item.thumb) {
      _posterFailed = false;
      _attempt = 0;
      _retryArmed = false;
      _retryTimer?.cancel();
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final box = Container(
      color: const Color(0xFF1B1B21),
      alignment: Alignment.center,
      child: const Icon(Icons.movie_outlined, size: 32, color: Colors.white38),
    );
    Widget thumb({BoxFit fit = BoxFit.cover}) => item.thumb.isEmpty
        ? box
        : CachedImage(item.thumb,
            fit: fit,
            cacheWidth: widget.cacheWidth,
            errorBuilder: (_, __, ___) => box);
    if (item.poster.isEmpty || _posterFailed) {
      // Old dr-nf: 16:9 thumb centred over blurred thumb fill.
      return Stack(fit: StackFit.expand, children: [
        Transform.scale(scale: 1.2, child: thumb()),
        const ColoredBox(color: Color(0x66000000)),
        Center(child: thumb(fit: BoxFit.contain)),
      ]);
    }
    // Poster ONLY while it can still load: downloading the
    // YouTube thumb under every poster doubled DramaRush's
    // image-queue pressure and both halves trickled. The thumb
    // stack above remains the real-failure fallback (old dr-nf).
    // Direct -> Worker proxy race: embedded posters are
    // 95-258KB (one 1.9MB PNG) on slow hosts; live probe
    // 2026-12-24 the proxy copy was ~half the bytes and faster
    // on 3/4 hosts, 502 on one — so race, never proxy-only.
    // A 403 direct used to drop straight to the thumb forever.
    return Image(
        key: ValueKey<int>(_attempt),
        image: ResizeImage(
            RacingDiskImage(<DiskImage>[
              DiskImage(item.poster, headers: imageHeadersFor(item.poster)),
              DiskImage(workerImgProxy(item.poster)),
            ]),
            width: widget.cacheWidth),
        fit: BoxFit.cover,
        alignment: widget.alignment,
        gaplessPlayback: true,
        frameBuilder: (_, Widget child, int? frame, __) =>
            frame == null ? box : child,
        errorBuilder: (_, Object e, ___) {
      if ((isTransientImageError(e) ||
              (e is NetworkImageLoadException &&
                  (e.statusCode == 403 || e.statusCode == 429))) &&
          _attempt < 3) {
        if (!_retryArmed) {
          _retryArmed = true;
          final Duration delay = <Duration>[
            const Duration(seconds: 2),
            const Duration(seconds: 5),
            // Past the 20s 403 dead-set TTL.
            const Duration(seconds: 20),
          ][_attempt];
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _retryTimer?.cancel();
            _retryTimer = Timer(delay, () {
              _retryArmed = false;
              if (mounted) setState(() => _attempt++);
            });
          });
        }
        return box;
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _posterFailed = true);
      });
      return box;
    });
  }
}

class _HindiDubBadge extends StatelessWidget {
  const _HindiDubBadge();
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        decoration: BoxDecoration(
            gradient: _grad, borderRadius: BorderRadius.circular(7)),
        child: const Text('Hindi Dub',
            style: TextStyle(
                color: Colors.white,
                fontSize: 9.5,
                fontWeight: FontWeight.w800,
                height: 1)),
      );
}

/// Old dr-c card: 2:3 poster, Hindi Dub badge, duration + views
/// on the poster foot, title below, channel admin-only.
class DramaCard extends StatelessWidget {
  const DramaCard(this.index, {super.key, this.width});
  final int index;
  final double? width;

  @override
  Widget build(BuildContext context) {
    final item = dramaItems[index];
    final views = dramaViews(item.views);
    final dur = dramaDuration(item.durationSec);
    return Semantics(
      button: true,
      label: item.title,
      child: GestureDetector(
        onTap: () => pushOnce(context,
            MaterialPageRoute<void>(builder: (_) => DramaDetailScreen(index))),
        child: SizedBox(
          width: width,
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: AspectRatio(
                aspectRatio: 2 / 3,
                child: Stack(fit: StackFit.expand, children: [
                  _DramaPoster(item),
                  const DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Color(0x59000000),
                          Colors.transparent,
                          Colors.transparent,
                          Color(0xD1000000),
                        ],
                        stops: [0, .28, .58, 1],
                      ),
                    ),
                  ),
                  const Positioned(left: 6, top: 6, child: _HindiDubBadge()),
                  Positioned(
                    left: 6,
                    right: 6,
                    bottom: 6,
                    child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(dur,
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                  shadows: [
                                    Shadow(blurRadius: 3, color: Colors.black)
                                  ])),
                          if (views.isNotEmpty)
                            Row(mainAxisSize: MainAxisSize.min, children: [
                              const Icon(Icons.visibility_outlined,
                                  size: 13, color: Colors.white),
                              const SizedBox(width: 3),
                              Text(views,
                                  style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w700,
                                      shadows: [
                                        Shadow(
                                            blurRadius: 3, color: Colors.black)
                                      ])),
                            ]),
                        ]),
                  ),
                ]),
              ),
            ),
            const SizedBox(height: 6),
            Text(item.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    fontSize: 12.5, fontWeight: FontWeight.w600, height: 1.25)),
            // Channel is admin-only (old sitesIsAdmin gate).
            ValueListenableBuilder<bool>(
              valueListenable: adminVerified,
              builder: (_, admin, __) => admin && item.channel.isNotEmpty
                  ? Text(item.channel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 10.5,
                          color: Theme.of(context)
                              .colorScheme
                              .onSurface
                              .withValues(alpha: .55)))
                  : const SizedBox.shrink(),
            ),
          ]),
        ),
      ),
    );
  }
}

/// The Drama Rush section inside Show: counted chips (selected
/// chip auto-centres, old dr-cat scroll) + the 3-col grid.
class DramaRushSection extends StatefulWidget {
  const DramaRushSection({super.key});
  @override
  State<DramaRushSection> createState() => _DramaRushSectionState();
}

class _DramaRushSectionState extends State<DramaRushSection> {
  String _tag = '';
  final _chipScroll = ScrollController();
  final _chipKeys = [for (final _ in dramaChips) GlobalKey()];

  @override
  void dispose() {
    _chipScroll.dispose();
    super.dispose();
  }

  void _select(int i) {
    setState(() => _tag = dramaChips[i].$2);
    // Old: a.scrollTo centre the tapped chip, smooth.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _chipKeys[i].currentContext;
      if (ctx == null || !_chipScroll.hasClients) return;
      final box = ctx.findRenderObject() as RenderBox?;
      final view = _chipScroll.position.context.storageContext
          .findRenderObject() as RenderBox?;
      if (box == null || view == null) return;
      final chipX = box.localToGlobal(Offset.zero).dx;
      final viewX = view.localToGlobal(Offset.zero).dx;
      final target = _chipScroll.offset +
          (chipX - viewX) -
          (view.size.width - box.size.width) / 2;
      _chipScroll.animateTo(
          target.clamp(0.0, _chipScroll.position.maxScrollExtent),
          duration: const Duration(milliseconds: 320),
          curve: Curves.easeOutCubic);
    });
  }

  @override
  Widget build(BuildContext context) {
    final items = dramaItems;
    final shown = [
      for (var i = 0; i < items.length; i++)
        if (_tag.isEmpty || items[i].tags.contains(_tag)) i,
    ];
    final cols = (MediaQuery.sizeOf(context).width / 115).round().clamp(3, 8);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const SizedBox(height: 12),
      SingleChildScrollView(
        controller: _chipScroll,
        scrollDirection: Axis.horizontal,
        child: Row(children: [
          for (var i = 0; i < dramaChips.length; i++)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: _chip(i, items),
            ),
        ]),
      ),
      const SizedBox(height: 6),
      if (shown.isEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 40),
          child: Center(child: Text(tr('Nothing found'))),
        )
      else
        GridView.builder(
          addAutomaticKeepAlives: false,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          padding: EdgeInsets.zero,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cols,
            crossAxisSpacing: 10,
            mainAxisSpacing: 16,
            // 2:3 poster + 2-line title (+ admin channel line).
            childAspectRatio: 0.50,
          ),
          itemCount: shown.length,
          itemBuilder: (_, i) => DramaCard(shown[i]),
        ),
    ]);
  }

  Widget _chip(int i, List<DramaItem> items) {
    final (label, tag) = dramaChips[i];
    final count = tag.isEmpty
        ? items.length
        : items.where((e) => e.tags.contains(tag)).length;
    final selected = _tag == tag;
    final onSurface = Theme.of(context).colorScheme.onSurface;
    return GestureDetector(
      key: _chipKeys[i],
      onTap: () => _select(i),
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          gradient: selected ? _playGrad : null,
          color: selected ? null : onSurface.withValues(alpha: .07),
          borderRadius: BorderRadius.circular(99),
          border: Border.all(
              color: selected
                  ? Colors.transparent
                  : onSurface.withValues(alpha: .14)),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text(tr(label),
              style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: selected ? Colors.white : null)),
          const SizedBox(width: 6),
          Text('$count',
              style: TextStyle(
                  fontSize: 11,
                  color: selected
                      ? Colors.white70
                      : onSurface.withValues(alpha: .55))),
        ]),
      ),
    );
  }
}

/// Old dr-d detail: hero, chips, meta, Play Now, About with
/// See More/Less, You May Also Like (top 12 shared tags).
class DramaDetailScreen extends StatefulWidget {
  const DramaDetailScreen(this.index, {super.key});
  final int index;
  @override
  State<DramaDetailScreen> createState() => _DramaDetailScreenState();
}

class _DramaDetailScreenState extends State<DramaDetailScreen> {
  bool _aboutOpen = false;

  @override
  Widget build(BuildContext context) {
    final items = dramaItems;
    final item = items[widget.index];
    final size = MediaQuery.sizeOf(context);
    final heroH =
        math.min(size.width * 1.22, math.min(size.height * .66, 660.0));
    final bg = Theme.of(context).scaffoldBackgroundColor;
    // Old related: shared-tag count desc, index asc, same Chinese
    // title excluded, top 12.
    final related = [
      for (var i = 0; i < items.length; i++)
        if (i != widget.index && (item.zh.isEmpty || items[i].zh != item.zh))
          (i, items[i].tags.where(item.tags.contains).length),
    ]..sort((a, b) => b.$2 != a.$2 ? b.$2 - a.$2 : a.$1 - b.$1);
    final meta = [
      'Micro Drama',
      dramaDuration(item.durationSec),
      if (item.views > 0) '${dramaViews(item.views)} views',
      if (item.episodes > 0) '${item.episodes} episodes',
    ].where((e) => e.isNotEmpty).join(' • ');
    return Scaffold(
      body: ListView(padding: EdgeInsets.zero, children: [
        Stack(children: [
          SizedBox(
            height: heroH,
            width: double.infinity,
            child: Stack(fit: StackFit.expand, children: [
              _DramaPoster(item,
                  cacheWidth: 800, alignment: Alignment.topCenter),
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      const Color(0x73000000),
                      Colors.transparent,
                      Colors.transparent,
                      bg,
                    ],
                    stops: const [0, .22, .46, 1],
                  ),
                ),
              ),
            ]),
          ),
          Positioned(
            left: 14,
            top: MediaQuery.paddingOf(context).top + 10,
            child: _glassButton(
                Icons.chevron_left, () => Navigator.of(context).maybePop()),
          ),
        ]),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 0, 14, 28),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Transform.translate(
              offset: const Offset(0, -44),
              child: Text(item.title,
                  style: const TextStyle(
                      fontSize: 24, fontWeight: FontWeight.w800, height: 1.2)),
            ),
            Transform.translate(
              offset: const Offset(0, -34),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(spacing: 8, runSpacing: 8, children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 11, vertical: 6),
                        decoration: BoxDecoration(
                            gradient: _grad,
                            borderRadius: BorderRadius.circular(99)),
                        child: const Text('Hindi Dub',
                            style: TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                                fontWeight: FontWeight.w600)),
                      ),
                      for (final t in item.tags) _tagChip(t),
                    ]),
                    const SizedBox(height: 10),
                    Text(meta,
                        style: TextStyle(
                            fontSize: 13,
                            color: Theme.of(context)
                                .colorScheme
                                .onSurface
                                .withValues(alpha: .72))),
                    if (item.desc.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(item.desc,
                          style: const TextStyle(fontSize: 14, height: 1.45)),
                    ],
                    const SizedBox(height: 16),
                    _playNow(item),
                    const SizedBox(height: 24),
                    Row(children: [
                      Expanded(
                        child: Text(tr('About This Drama'),
                            style: const TextStyle(
                                fontSize: 17, fontWeight: FontWeight.w700)),
                      ),
                      GestureDetector(
                        onTap: () => setState(() => _aboutOpen = !_aboutOpen),
                        behavior: HitTestBehavior.opaque,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 4),
                          child: Text(
                              _aboutOpen
                                  ? '${tr('See Less')} ‹'
                                  : '${tr('See More')} ›',
                              style: const TextStyle(
                                  fontSize: 13, fontWeight: FontWeight.w600)),
                        ),
                      ),
                    ]),
                    const SizedBox(height: 10),
                    _aboutCard(item),
                    if (_aboutOpen) ...[
                      const SizedBox(height: 10),
                      _aboutRows(item, full: true),
                    ],
                    if (related.isNotEmpty) ...[
                      const SizedBox(height: 24),
                      Text(tr('You May Also Like'),
                          style: const TextStyle(
                              fontSize: 17, fontWeight: FontWeight.w700)),
                      const SizedBox(height: 10),
                      SizedBox(
                        height: math.min(size.width * .31, 150) * 1.5 + 52,
                        child: ListView.separated(
                          addAutomaticKeepAlives: false,
                          scrollDirection: Axis.horizontal,
                          itemCount: math.min(12, related.length),
                          separatorBuilder: (_, __) =>
                              const SizedBox(width: 10),
                          itemBuilder: (_, i) => DramaCard(related[i].$1,
                              width: math.min(size.width * .31, 150)),
                        ),
                      ),
                    ],
                  ]),
            ),
          ]),
        ),
      ]),
    );
  }

  Widget _glassButton(IconData icon, VoidCallback onTap) => GestureDetector(
        onTap: onTap,
        child: Container(
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: .35),
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white24),
          ),
          child: Icon(icon, color: Colors.white, size: 26),
        ),
      );

  Widget _tagChip(String t) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.onSurface.withValues(alpha: .06),
          borderRadius: BorderRadius.circular(99),
          border: Border.all(
              color: Theme.of(context)
                  .colorScheme
                  .onSurface
                  .withValues(alpha: .16)),
        ),
        child: Text(t,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
      );

  Widget _playNow(DramaItem item) => GestureDetector(
        onTap: () => pushOnce(context,
            MaterialPageRoute<void>(builder: (_) => DramaPlayerScreen(item))),
        child: Container(
          height: 54,
          decoration: BoxDecoration(
            gradient: _playGrad,
            borderRadius: BorderRadius.circular(99),
            boxShadow: [
              BoxShadow(
                  color: const Color(0xFFFF2D55).withValues(alpha: .45),
                  blurRadius: 24,
                  offset: const Offset(0, 12)),
            ],
          ),
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            const Icon(Icons.play_arrow, color: Colors.white, size: 24),
            const SizedBox(width: 8),
            Text(tr('Play Now'),
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w700)),
          ]),
        ),
      );

  /// Collapsed About (old dr-ab2): poster left, Genre / Language /
  /// Duration / Total Views right.
  Widget _aboutCard(DramaItem item) => ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: Container(
          color: Theme.of(context).colorScheme.onSurface.withValues(alpha: .05),
          child: IntrinsicHeight(
            child:
                Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              SizedBox(
                width: MediaQuery.sizeOf(context).width * .32,
                child: _DramaPoster(item),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: _aboutRows(item, full: false),
                ),
              ),
            ]),
          ),
        ),
      );

  Widget _aboutRows(DramaItem item, {required bool full}) {
    final rows = <(String, String)>[
      if (full) ...[
        ('Chinese title', item.zh),
        if (item.zhMeaning.isNotEmpty && item.zhMeaning != item.title)
          ('Meaning', item.zhMeaning),
        ('Also known as', item.alsoKnownAs.join(' · ')),
      ],
      ('Genre', item.tags.join(', ')),
      ('Language', 'Hindi Dubbed'),
      ('Duration', dramaDuration(item.durationSec)),
      (
        'Total Views',
        item.views > 0
            ? '${dramaViews(item.views)} (${_grouped(item.views)})'
            : ''
      ),
      if (full) ...[
        if (item.episodes > 0) ('Episodes', '${item.episodes} (original)'),
        ('Cast', item.cast.join(', ')),
        ('Characters', item.characters.join(', ')),
      ],
    ].where((r) => r.$2.trim().isNotEmpty).toList();
    return ValueListenableBuilder<bool>(
      valueListenable: adminVerified,
      builder: (_, admin, __) {
        final all = [
          ...rows,
          if (full && admin && item.channel.isNotEmpty)
            ('Channel', item.channel),
        ];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final r in all)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(tr(r.$1),
                          style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurface
                                  .withValues(alpha: .55))),
                      const SizedBox(height: 2),
                      Text(r.$2,
                          style: const TextStyle(fontSize: 13.5, height: 1.35)),
                    ]),
              ),
          ],
        );
      },
    );
  }

  String _grouped(int v) {
    final s = '$v';
    final buf = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      if (i > 0 && (s.length - i) % 3 == 0) buf.write(',');
      buf.write(s[i]);
    }
    return buf.toString();
  }
}

/// ------------------------------------------------------------------
/// Drama Rush playback: the OLD app route, copied (Ruposh
/// 2026-12-29, old app plays, Flutter race did not).
///
/// Old build-91: Play -> AN.ytQuality(0) + AN.setPortrait(true)
/// -> AN.playYouTube("https://www.youtube.com/watch?v=" + id).
/// That is YouTubeTempPlayer: on-device NewPipe extraction into
/// ExoPlayer, adaptive video + merged audio, quality cap,
/// speed/enhance/aspect applied to the same player, stats polled
/// every 400 ms for the overlay. No InnerTube race, no Piped,
/// no browser page, no 12 s grace-then-browser.
///
/// Flutter copy: nativeYtStreams(id) is that same engine
/// (YouTubeNative.kt, NewPipe, adaptive avc1 <=1080p rows with
/// merged audioUrl). It is the ONLY lane now; the player waits
/// for it with the old spinner instead of opening a browser
/// page over a still-running extraction. Empty = honest error
/// + Retry (manual Play stays as a last-resort page open).
/// Quality pill = old ytQuality + ytStartAt(pos) + replay,
/// here a re-pick of the extracted row at the same position.
/// ------------------------------------------------------------------

Future<List<YtStream>> _dramaStreamsFor(String id) =>
    nativeYtStreams(id).timeout(const Duration(seconds: 35),
        onTimeout: () => const <YtStream>[]);

/// Portrait player (old dr-pl overlay over the native YouTube
/// player). Streams come from the existing YouTube extractor
/// (Worker/Invidious, no key in app) into the existing inline
/// ExoPlayer platform view; Enhance / Speed / Ratio go to that
/// view's channel, Quality re-picks the extracted stream at the
/// same position. No fake controls: every pill acts on playback.
class DramaPlayerScreen extends StatefulWidget {
  const DramaPlayerScreen(this.item, {super.key});
  final DramaItem item;
  @override
  State<DramaPlayerScreen> createState() => _DramaPlayerScreenState();
}

class _DramaPlayerScreenState extends State<DramaPlayerScreen> {
  static const _speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
  static const _qualities = <(int, String)>[
    (0, 'Auto'),
    (1080, '1080p'),
    (720, '720p'),
    (480, '480p'),
    (360, '360p'),
  ];
  static const _ratios = <(String, String)>[
    ('fit', 'Fit'),
    ('9:16', '9:16'),
    ('3:4', '3:4'),
    ('fill', 'Fill'),
    ('stretch', 'Stretch'),
  ];
  static const _enhance = ['Off', 'Low', 'Medium', 'High'];

  List<YtStream> _streams = const [];
  YtStream? _stream;
  bool _loading = true;
  String _error = '';
  MethodChannel? _viewCh;
  Timer? _poll;
  Timer? _hideTimer;
  bool _controls = true;
  bool _playing = false;
  bool _buffering = true;
  bool _dragging = false;
  bool _descFull = false;
  int _posMs = 0;
  int _durMs = 0;
  int _enhanceLevel = 0;
  double _speed = 1;
  int _quality = 0; // target height, 0 = Auto
  String _ratio = 'fit';
  String? _menu; // enhance | speed | quality | ratio
  int _resumeMs = 0; // position to restore after a quality switch
  int _nonce = 0;
  // Auto-next across extracted qualities: one dead/stalling
  // stream used to strand the page on an error while other
  // qualities sat unused.
  final Set<String> _failedUrls = <String>{};
  int _loadGen = 0; // Retry while a chain runs must not double-load
  bool _reextracted = false; // one silent fresh extract on all-fail
  int _stallTicks = 0;
  int _lastPosMs = -1;
  bool _wantPlay = true;
  String _lastErr = ''; // last native player error code, shown small

  @override
  void initState() {
    super.initState();
    _load();
    _poll = Timer.periodic(const Duration(milliseconds: 400), (_) => _tick());
  }

  @override
  void dispose() {
    _poll?.cancel();
    _hideTimer?.cancel();
    _viewCh = null;
    super.dispose();
  }

  Future<void> _load() async {
    final gen = ++_loadGen;
    _failedUrls.clear();
    _stallTicks = 0;
    _lastPosMs = -1;
    _lastErr = '';
    setState(() {
      _loading = true;
      _error = '';
    });
    // Old route: playYouTube went straight to the native engine
    // and the overlay spinner waited for it. No grace timer, no
    // browser page opened over a running extraction.
    final list = await _dramaStreamsFor(widget.item.id)
        .catchError((Object _) => const <YtStream>[]);
    if (!mounted || gen != _loadGen) return;
    if (list.isNotEmpty) {
      _playStreams(list);
      return;
    }
    setState(() {
      _loading = false;
      _error = tr('Direct stream not found');
    });
  }

  void _playStreams(List<YtStream> list) {
    // Old app (build-91 playYouTube, preferFastStart) played a
    // MUXED mp4 through its temp cache, never the adaptive
    // video-only rows first. The Flutter copy took
    // nativeYtStreams order as-is: adaptive <=1080p first, so
    // Auto opened a video-only googlevideo URL + merged audio
    // direct in the inline player and the CDN answered
    // BAD_HTTP_STATUS for every row (phone 9bec077, Divorced
    // and Loaded). Muxed rows (no audioUrl) go first, best
    // height first; adaptive rows stay as later fallback and
    // for a named quality no muxed row can serve.
    final ordered = [...list]..sort((a, b) {
        final am = (a.audioUrl ?? '').isEmpty ? 0 : 1;
        final bm = (b.audioUrl ?? '').isEmpty ? 0 : 1;
        if (am != bm) return am - bm;
        return _heightOf(b).compareTo(_heightOf(a));
      });
    setState(() {
      _streams = ordered;
      _stream = _pick(_quality);
      _loading = false;
      _error = '';
      _buffering = true;
      _nonce++;
    });
    _armHide();
  }

  /// Retry: old route again — native extraction, spinner, play.
  void _retry() {
    _reextracted = false;
    _load();
  }

  /// Manual Play only (old app had no browser route; this stays
  /// as a last resort under the error block, never auto-opened).
  /// YouTube page in the fullscreen in-app browser; back returns
  /// to this player page (Play / Retry stay under it).
  ///
  /// NOT youtube-nocookie.com/embed/<id>: live-checked
  /// 2026-12-28, a top-level embed navigation (no embedding page,
  /// no Referer — browse() cannot send one) answers Error 153
  /// "Video player configuration error" for every DramaRush id
  /// tested and for a known-embeddable control; ?origin= does not
  /// help. That dead page was the phone FAIL. m.youtube.com/watch
  /// answers playability OK for the same ids, and BrowserOverlay
  /// only allows autoplay (mediaPlaybackRequiresUserGesture off)
  /// and injects its ad-clean YT_JS for m/www.youtube.com hosts —
  /// youtube-nocookie got neither. A true iframe embed needs a
  /// native loadDataWithBaseURL wrapper + nocookie in that yt
  /// check; until then this is the working fast fallback.
  void _embedFallback() {
    // Phone d03a826: hideBar+returnToCaller landed straight back
    // on the "Direct stream not found" page (Mystery Love: Twin
    // Souls) — the fullscreen configure path never stayed open.
    // The proven Verify path is returnToCaller WITHOUT hideBar;
    // the browser bar shows, but the video page actually opens
    // and plays, and back returns here. No dead end beats pretty.
    browse(
      'https://m.youtube.com/watch?v='
      '${Uri.encodeQueryComponent(widget.item.id)}&autoplay=1',
      returnToCaller: true,
    );
  }

  int _heightOf(YtStream s) {
    final m = RegExp(r'(\d{3,4})p').firstMatch(s.label);
    return m == null ? 0 : int.parse(m.group(1)!);
  }

  /// Auto = extractor's primary (<=1080p first). A named quality
  /// picks that height, else the closest extracted height.
  YtStream _pick(int target) {
    if (target == 0 || _streams.isEmpty) return _streams.first;
    YtStream best = _streams.first;
    var bestDiff = 1 << 30;
    for (final s in _streams) {
      final h = _heightOf(s);
      if (h == 0) continue;
      final d = (h - target).abs();
      if (d < bestDiff) {
        bestDiff = d;
        best = s;
      }
    }
    return best;
  }

  Future<void> _send(String method, [Map<String, dynamic>? args]) async {
    try {
      await _viewCh?.invokeMethod<void>(method, args);
    } catch (_) {
      // View disposed mid-call (quality switch / back).
    }
  }

  bool _ticking = false;
  Future<void> _tick() async {
    if (_ticking || !mounted) return;
    _ticking = true;
    try {
      final ch = _viewCh;
      if (ch == null) return;
      final st = await ch.invokeMethod<Map<dynamic, dynamic>>('state');
      if (!mounted || st == null) return;
      final pos = st['positionMs'];
      final dur = st['durationMs'];
      setState(() {
        if (!_dragging) {
          _posMs = pos is num ? pos.toInt().clamp(0, 86400000) : 0;
        }
        _durMs = dur is num ? dur.toInt().clamp(0, 86400000) : 0;
        if (_durMs > 0 && _posMs > _durMs) _posMs = _durMs;
        _playing = st['playing'] == true;
        _buffering = st['buffering'] == true;
        final err = '${st['error'] ?? ''}';
        if (err.isNotEmpty) _lastErr = err;
        if (err.isNotEmpty && _error.isEmpty) {
          // Deferred: _nextStream setStates, cannot run inside
          // this setState.
          final failedUrl = _stream?.url;
          Future<void>.microtask(() => _nextStream(failedUrl));
        }
      });
      // Stall watchdog (no error ever fires): buffering with a
      // frozen position for ~15 s = dead stream, auto-next.
      if (_error.isEmpty &&
          _buffering &&
          _wantPlay &&
          _posMs == _lastPosMs &&
          _stream != null) {
        if (++_stallTicks >= 38) {
          _stallTicks = 0;
          _nextStream();
        }
      } else {
        _stallTicks = 0;
      }
      _lastPosMs = _posMs;
      // Quality switch: restore position + settings on the new view.
      if (_resumeMs > 0 && _durMs > 0) {
        final at = _resumeMs.clamp(0, _durMs > 1000 ? _durMs - 1000 : 0);
        _resumeMs = 0;
        if (at > 0) await _send('seekTo', {'positionMs': at});
        await _applySettings();
      }
    } catch (_) {
    } finally {
      _ticking = false;
    }
  }

  /// Dead/stalling stream: silently move to the next extracted
  /// quality at the same position; error only when all failed.
  void _nextStream([String? failedUrl]) {
    if (!mounted || _error.isNotEmpty || _loading) return;
    final cur = _stream;
    // Stale microtask from an earlier error poll: the queue
    // already moved on, do not skip the new stream too.
    if (failedUrl != null && cur?.url != failedUrl) return;
    if (cur != null) _failedUrls.add(cur.url);
    YtStream? next;
    for (final st in _streams) {
      if (!_failedUrls.contains(st.url)) {
        next = st;
        break;
      }
    }
    if (next == null) {
      // Every extracted row failed: the URLs may simply have
      // expired between extraction and play (googlevideo URLs
      // live a few hours, less when the page sat open). One
      // silent fresh extract at the same position before the
      // honest error; manual Retry resets the allowance.
      if (!_reextracted) {
        _reextracted = true;
        _resumeMs = _posMs;
        _load();
        return;
      }
      setState(() {
        _buffering = false;
        _error = tr('Could not start stream, try again');
      });
      return;
    }
    setState(() {
      _stream = next;
      _resumeMs = _posMs;
      _buffering = true;
      _stallTicks = 0;
      _lastPosMs = -1;
      _nonce++;
    });
  }

  Future<void> _applySettings() async {
    await _send('setSpeed', {'speed': _speed});
    await _send('setEnhance', {'level': _enhanceLevel});
    // 9:16 / 3:4 size the view box in Flutter and crop-fill it
    // natively; fit / fill / stretch are native transform modes.
    await _send('setAspect',
        {'mode': (_ratio == '9:16' || _ratio == '3:4') ? 'fill' : _ratio});
  }

  void _armHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(milliseconds: 3200), () {
      if (mounted && _playing && _menu == null && !_descFull) {
        setState(() => _controls = false);
      }
    });
  }

  void _showControls() {
    setState(() => _controls = true);
    _armHide();
  }

  void _seekBy(int deltaMs) {
    final target = (_posMs + deltaMs).clamp(0, _durMs > 0 ? _durMs : 1 << 30);
    setState(() => _posMs = target);
    _send('seekTo', {'positionMs': target});
    _showControls();
  }

  void _togglePlay() {
    _wantPlay = !_playing;
    _send(_playing ? 'pause' : 'play');
    setState(() => _playing = !_playing);
    _showControls();
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final stream = _stream;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(fit: StackFit.expand, children: [
        // Old dp-bg: blurred thumb behind the portrait video.
        if (item.thumb.isNotEmpty)
          Transform.scale(
            scale: 1.2,
            child: CachedImage(item.thumb,
                fit: BoxFit.cover,
                cacheWidth: 400,
                errorBuilder: (_, __, ___) => const SizedBox.expand()),
          ),
        const ColoredBox(color: Color(0x99000000)),
        if (stream != null && _error.isEmpty) _videoBox(stream),
        // Tap toggles controls; double-tap sides seek -/+10s,
        // centre toggles play (old dp gestures).
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              if (_menu != null) {
                setState(() => _menu = null);
                _showControls();
              } else if (_controls) {
                setState(() => _controls = false);
              } else {
                _showControls();
              }
            },
            onDoubleTapDown: (d) {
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
        // Loading / buffering ring: only when the overlay is hidden;
        // with the overlay it runs around the play button's edge.
        if (!(_controls || _error.isNotEmpty) &&
            _error.isEmpty &&
            (_loading || (_buffering && stream != null)))
          const Center(
            child: SizedBox(
              width: 68,
              height: 68,
              child: CircularProgressIndicator(
                  color: Colors.white, strokeWidth: 3),
            ),
          ),
        if (_controls || _error.isNotEmpty) _overlay(item),
      ]),
    );
  }

  Widget _videoBox(YtStream stream) {
    final view = AndroidView(
      key: ValueKey('drama-${stream.url}-$_nonce'),
      viewType: 'onair/inline',
      creationParams: <String, dynamic>{
        'url': stream.url,
        // Adaptive YouTube row: merge its audio track inline too,
        // or Drama Rush plays the picture silent.
        if (stream.audioUrl != null && stream.audioUrl!.isNotEmpty)
          'audioUrl': stream.audioUrl,
        'referer': stream.headers?.entries
                .where((e) => e.key.toLowerCase() == 'referer')
                .map((e) => e.value)
                .firstOrNull ??
            '',
        // Worker-supplied UA/Cookie for this stream: dropping
        // them played the URL bare and the CDN answered 403
        // while fullscreen (bridge headers) played it.
        // googlevideo URLs are issued to the extractor's client;
        // the inline player's own UA (device model string) is a
        // different client and the CDN can answer 403. Present
        // the extractor UA exactly, like the old temp cache did.
        'headers': <String, String>{
          ...?stream.headers,
          if (stream.url.contains('.googlevideo.com'))
            'User-Agent': 'Mozilla/5.0 (Linux; Android 13) '
                'AppleWebKit/537.36 (KHTML, like Gecko) '
                'Chrome/124.0.0.0 Mobile Safari/537.36',
        },
        'muted': false,
        'loop': false,
      },
      creationParamsCodec: const StandardMessageCodec(),
      onPlatformViewCreated: (id) {
        _viewCh = MethodChannel('onair/inline_$id');
        _applySettings();
        _tick();
      },
    );
    // Old Ratio 9:16 / 3:4: the video box itself takes that
    // shape (native crop-fill inside it); Fit/Fill/Stretch use
    // the full portrait box with a native transform mode.
    // Same widget shape for every ratio: changing ratio must not
    // remount the platform view and restart playback.
    final size = MediaQuery.sizeOf(context);
    final aspect = switch (_ratio) {
      '9:16' => 9 / 16,
      '3:4' => 3 / 4,
      _ => size.width / size.height,
    };
    return Center(child: AspectRatio(aspectRatio: aspect, child: view));
  }

  Widget _overlay(DramaItem item) {
    final pad = MediaQuery.paddingOf(context);
    return Positioned.fill(
      child: Column(children: [
        Padding(
          padding: EdgeInsets.fromLTRB(14, pad.top + 10, 14, 0),
          child: Align(
            alignment: Alignment.centerLeft,
            child: GestureDetector(
              onTap: () => Navigator.of(context).maybePop(),
              child: LiquidGlass(
                radius: 999,
                sigma: 10,
                child: Container(
                  width: 42,
                  height: 42,
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: .18),
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white24),
                  ),
                  child: const Icon(Icons.chevron_left,
                      color: Colors.white, size: 26),
                ),
              ),
            ),
          ),
        ),
        // Middle area: either the transport row or the error block,
        // never both, so nothing can overlap.
        Expanded(
          child: Center(
            child: _error.isNotEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Text(_error,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 16,
                              fontWeight: FontWeight.w600)),
                      if (_lastErr.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Text(_lastErr,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                                color: Colors.white38, fontSize: 10.5)),
                      ],
                      const SizedBox(height: 18),
                      Wrap(spacing: 10, runSpacing: 10, children: [
                        FilledButton(
                            onPressed: _embedFallback,
                            child: Text(tr('Play'))),
                        OutlinedButton(
                            onPressed: _retry, child: Text(tr('Retry'))),
                      ]),
                    ]),
                  )
                : Column(mainAxisSize: MainAxisSize.min, children: [
                    // -10 / play-pause / +10 (old dp-mid).
                    Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                      _roundBtn(Icons.replay_10, () => _seekBy(-10000)),
                      const SizedBox(width: 28),
                      _playBtn(),
                      const SizedBox(width: 28),
                      _roundBtn(Icons.forward_10, () => _seekBy(10000)),
                    ]),
                    if (_loading) ...[
                      const SizedBox(height: 22),
                      FilledButton(
                          onPressed: _embedFallback,
                          child: Text(tr('Play'))),
                    ],
                  ]),
          ),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(14, 0, 14, pad.bottom + 14),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            LiquidGlass(
              radius: 999,
              sigma: 10,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: .18),
                  borderRadius: BorderRadius.circular(99),
                  border: Border.all(color: Colors.white24),
                ),
                child: Row(children: [
              Text(_clock(_posMs),
                  style: const TextStyle(color: Colors.white70, fontSize: 11)),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    activeTrackColor: const Color(0xFFFF2D55),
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
            ])
              ),
            ),
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: SizedBox(
                    width: 54,
                    height: 76,
                    child: _DramaPoster(item, cacheWidth: 160)),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(item.title,
                          maxLines: _descFull ? 3 : 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              height: 1.25)),
                      const SizedBox(height: 6),
                      Wrap(spacing: 6, runSpacing: 6, children: [
                        if (item.tags.isNotEmpty) _miniChip(item.tags.first),
                        _miniChip('Hindi Dub'),
                        if (dramaDuration(item.durationSec).isNotEmpty)
                          _miniChip(dramaDuration(item.durationSec)),
                      ]),
                      if (item.desc.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        GestureDetector(
                          onTap: () {
                            setState(() => _descFull = !_descFull);
                            _showControls();
                          },
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(item.desc,
                                    maxLines: _descFull ? null : 2,
                                    overflow: _descFull
                                        ? null
                                        : TextOverflow.ellipsis,
                                    style: TextStyle(
                                        color:
                                            Colors.white.withValues(alpha: .72),
                                        fontSize: 12,
                                        height: 1.4)),
                                Text(
                                    _descFull
                                        ? '${tr('Less')} ▴'
                                        : '${tr('More')} ▾',
                                    style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600)),
                              ]),
                        ),
                      ],
                    ]),
              ),
            ]),
            const SizedBox(height: 12),
            if (_menu != null) _menuBox(),
            Row(children: [
              Expanded(
                  child: _pill(
                      'enhance',
                      Icons.auto_awesome,
                      _enhanceLevel == 0
                          ? tr('Enhance')
                          : _enhance[_enhanceLevel],
                      _enhanceLevel != 0)),
              const SizedBox(width: 8),
              Expanded(
                  child: _pill('speed', Icons.speed,
                      _speed == 1 ? tr('Speed') : '${_speed}x', _speed != 1)),
              const SizedBox(width: 8),
              Expanded(
                  child: _pill(
                      'quality',
                      Icons.tune,
                      _quality == 0
                          ? tr('Quality')
                          : _qualities.firstWhere((q) => q.$1 == _quality).$2,
                      _quality != 0)),
              const SizedBox(width: 8),
              Expanded(
                  child: _pill(
                      'ratio',
                      Icons.aspect_ratio,
                      _ratio == 'fit'
                          ? tr('Ratio')
                          : _ratios.firstWhere((r) => r.$1 == _ratio).$2,
                      _ratio != 'fit')),
            ]),
          ]),
        ),
      ]),
    );
  }

  /// Big play/pause button; while loading or buffering a white ring
  /// runs around its edge (inside the button, not under it).
  Widget _playBtn() {
    final busy = _loading || (_buffering && _stream != null);
    return SizedBox(
      width: 76,
      height: 76,
      child: Stack(alignment: Alignment.center, children: [
        _roundBtn(_playing ? Icons.pause : Icons.play_arrow, _togglePlay,
            big: true),
        if (busy)
          const IgnorePointer(
            child: SizedBox(
              width: 76,
              height: 76,
              child: CircularProgressIndicator(
                  color: Colors.white, strokeWidth: 3),
            ),
          ),
      ]),
    );
  }

  Widget _roundBtn(IconData icon, VoidCallback onTap, {bool big = false}) =>
      GestureDetector(
        onTap: onTap,
        child: LiquidGlass(
          radius: 999,
          sigma: 10,
          child: Container(
            width: big ? 68 : 54,
            height: big ? 68 : 54,
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: .18),
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white24),
            ),
            child: Icon(icon, color: Colors.white, size: big ? 36 : 28),
          ),
        ),
      );

  Widget _miniChip(String t) => LiquidGlass(
        radius: 999,
        sigma: 10,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: .18),
            borderRadius: BorderRadius.circular(99),
            border: Border.all(color: Colors.white24),
          ),
          child: Text(t,
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600)),
        ),
      );

  Widget _pill(String menu, IconData icon, String label, bool active) =>
      GestureDetector(
        onTap: () {
          setState(() => _menu = _menu == menu ? null : menu);
          _showControls();
        },
        child: LiquidGlass(radius: 999, sigma: 10, child: Container(
          height: 44,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          decoration: BoxDecoration(
            gradient: active ? _playGrad : null,
            color: active ? null : Colors.black.withValues(alpha: .18),
            borderRadius: BorderRadius.circular(99),
            border: Border.all(color: Colors.white24),
          ),
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            Icon(icon, color: Colors.white, size: 15),
            const SizedBox(width: 4),
            // FittedBox, not ellipsis: Enhance/Quality/Ratio were
            // clipped mid-word at the phone's font scale.
            Flexible(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(label,
                    maxLines: 1,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w600)),
              ),
            ),
          ]),
        ),
        ),
      );

  Widget _menuBox() {
    final options = switch (_menu) {
      'enhance' => [
          for (var i = 0; i < _enhance.length; i++)
            (
              _enhance[i],
              i == _enhanceLevel,
              () {
                setState(() => _enhanceLevel = i);
                _send('setEnhance', {'level': i});
              }
            ),
        ],
      'speed' => [
          for (final s in _speeds)
            (
              '${s}x',
              s == _speed,
              () {
                setState(() => _speed = s);
                _send('setSpeed', {'speed': s});
              }
            ),
        ],
      'quality' => [
          for (final q in _qualities)
            (
              q.$2,
              q.$1 == _quality,
              () {
                if (q.$1 == _quality) return;
                setState(() {
                  _quality = q.$1;
                  _resumeMs = _posMs;
                  _stream = _pick(q.$1);
                  _failedUrls.remove(_stream?.url);
                  _error = '';
                  _stallTicks = 0;
                  _lastPosMs = -1;
                  _buffering = true;
                  _nonce++;
                });
              }
            ),
        ],
      _ => [
          for (final r in _ratios)
            (
              r.$2,
              r.$1 == _ratio,
              () {
                setState(() => _ratio = r.$1);
                _applySettings();
              }
            ),
        ],
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: LiquidGlass(
        radius: 16,
        sigma: 10,
        child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: .18),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: Colors.white24),
        ),
        child: Wrap(spacing: 8, runSpacing: 8, children: [
          for (final o in options)
            GestureDetector(
              onTap: () {
                o.$3();
                setState(() => _menu = null);
                _showControls();
              },
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                decoration: BoxDecoration(
                  gradient: o.$2 ? _playGrad : null,
                  color: o.$2 ? null : Colors.white.withValues(alpha: .1),
                  borderRadius: BorderRadius.circular(99),
                ),
                child: Text(o.$1,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w600)),
              ),
            ),
        ]),
        ),
      ),
    );
  }
}

/// Exact old dataset (build-91 index.html line 1173), extracted
/// programmatically: 164 titles, keys id/t/zh/zhe/al/ch/du/vw/tg/
/// ep/ca/cr/p/th/ds. Do not hand-edit; re-extract from old.
const _dramaJson =
    r'''[{"id":"90pGADEjuqc","t":"Mr. Perfect and Boss Wife","zh":"闪婚妈咪竟是帮派团宠","zhe":"The Flash-Married Mommy Turned Out to Be the Gang's Beloved Darling","al":["My Flash Marriage Wife Turned Out To Be A Gang Leader"],"ch":"@ccaphindi","du":7584,"vw":865000,"tg":["CEO/Billionaire","Farmer/Rural","Family"],"ep":86,"ca":["张若辰 (Zhang Ruochen)","韦若辰 (Wei Ruochen)"],"cr":["Su Moran","Fu Yebai"],"p":"https://www.cpophome.com/wp-content/uploads/2026/05/Mr.-Perfect-and-Boss-Wife.jpg","th":"https://i.ytimg.com/vi/90pGADEjuqc/hqdefault.jpg","ds":"A rural wife with a hidden identity enters a contract marriage with a powerful CEO; when danger comes for him, she reveals she is far more than she seems."},{"id":"lCWSDiNYe04","t":"The Bodyguard with Superhuman Strength","zh":"保镖有神力","zhe":"The Bodyguard with Superhuman Strength","al":["天降神力老婆，顾爷他顶不住了"],"ch":"@ccaphindi","du":7586,"vw":5600000,"tg":["CEO/Billionaire"],"ep":0,"ca":[],"cr":["牛小花 (Niu Xiaohua)","顾承泽 (Gu Chengze)"],"p":"https://suboimage.com/cover/2fb73614bc29317710e1c9936f9acc3b.jpg","th":"https://i.ytimg.com/vi/lCWSDiNYe04/hqdefault.jpg","ds":"A super-strong young woman saves a CEO years before they meet again; he hires her as his bodyguard, and their past connection resurfaces."},{"id":"OaTKJeM6LS4","t":"Mystery Love: Twin Souls","zh":"情谜双生花","zhe":"The Mystery of Love: Twin Flowers","al":[],"ch":"@ccaphindi","du":8112,"vw":3200000,"tg":["CEO/Billionaire"],"ep":100,"ca":["Chen Yizi / 陈一孜","Jin Jiayu / 金佳遇"],"cr":["Jiang Yun / 姜韵","Huo Beishen / 霍北深","Zhao Lu / 赵璐"],"p":"https://i.mydramalist.com/73EqVb_4f.jpg","th":"https://i.ytimg.com/vi/OaTKJeM6LS4/hqdefault.jpg","ds":"To save her ill mother, a young woman takes her twin sister's place in a marriage to a cold CEO, hiding her true identity."},{"id":"gRfQ6F-wOZ0","t":"Starlight With No Way Back","zh":"无路可退的星光","zhe":"Starlight with No Way Back","al":["You Make Me Shine","無路可退的星光"],"ch":"@ccaphindi","du":6181,"vw":8300000,"tg":["CEO/Billionaire"],"ep":54,"ca":["Su Yihan / 苏弋涵","Yu Xingchen / 禹星臣"],"cr":["Tang Shiyue / 唐时悦","Chu Jin / 楚烬"],"p":"https://i.mydramalist.com/yWrw1N_4f.jpg?v=1","th":"https://i.ytimg.com/vi/gRfQ6F-wOZ0/hqdefault.jpg","ds":"Exploited by her family, a poor girl fights to survive and finds unexpected support when she crosses paths with a powerful man."},{"id":"XrogbWDPe4Y","t":"Divine Fortune: Kitchen Goddess Unwrapped","zh":"天降阔太是厨神","zhe":"The Heaven-Sent Rich Wife Is a Master Chef","al":[],"ch":"@ccaphindi","du":8061,"vw":7300000,"tg":["CEO/Billionaire","Family","Marriage/Romance"],"ep":80,"ca":["Zhang Yuqing / 张雨晴 (also listed 张雨荷 in some catalogues)","Du Yafei / 杜亚飞"],"cr":[],"p":"https://static.yuny.bar/app/video/info/cover/2026/04/18/72ff0b23fdee02ceea417b2b4f0a11bc.webp","th":"https://i.ytimg.com/vi/XrogbWDPe4Y/hqdefault.jpg","ds":"A gifted cook wins over a CEO's picky daughter with her food, and the CEO decides to marry her."},{"id":"OGHsvG1J7ag","t":"Divorced and Loaded: The Billionaire She Cast Away","zh":"人到中年，天降遗产","zhe":"At Middle Age, an Inheritance Falls from the Sky","al":["人到中年天降遗产"],"ch":"@dramakasansar","du":5904,"vw":0,"tg":["Farmer/Rural","Family"],"ep":68,"ca":["田不凡 (Tian Bufan)","张苒 (Zhang Ran)","卢梦依 (Lu Mengyi)"],"cr":["赵晋松 (Zhao Jinsong) / Andrew Miller","何婷 (He Ting)","李莹 (Li Ying)","刘路明 (Liu Luming)"],"p":"https://www.oranpage.com/upload/vod/20260425-2/rendaozhongniantianjiangyichan.webp","th":"https://i.ytimg.com/vi/OGHsvG1J7ag/hqdefault.jpg","ds":"A middle-aged barbecue vendor is abandoned by his wife, then unexpectedly inherits a vast fortune and empire."},{"id":"1_GcyR6WGxM","t":"The Ming Dynasty in a Box","zh":"箱子里的大明","zhe":"The Ming Dynasty in a Box","al":[],"ch":"@dramadeewanahindi","du":8123,"vw":9400000,"tg":["CEO/Billionaire","Rebirth/Time"],"ep":65,"ca":["韩叙 (Han Xu)","柳颖 (Liu Ying)"],"cr":["李道玄 (Li Daoxuan)","高一叶 (Gao Yiye)"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7658608912223980568.jpg","th":"https://i.ytimg.com/vi/1_GcyR6WGxM/hqdefault.jpg","ds":"A modern designer receives a miniature chest containing a real Ming-dynasty world and becomes its people's savior."},{"id":"tK-Cg_d0IvQ","t":"After Gaining Status Through Her Son, She Was Pampered to the Skies by the Imperial Family","zh":"母凭子贵后被皇家宠上天","zhe":"After Gaining Status Through Her Son, She Was Pampered to the Skies by the Imperial Family","al":["蜜梨传1"],"ch":"@dramadeewanahindi","du":8094,"vw":16000000,"tg":["CEO/Billionaire","Farmer/Rural"],"ep":66,"ca":["Zhao Huawei (赵华为)","Chen Yangtingdan (陈杨婷丹)"],"cr":["Xiao Shiyan"],"p":"https://p6-novel.byteimg.com/novel-pic/64c134e82e6061f2e1d529a502e9ad6e~tplv-shrink:1200:0.image","th":"https://i.ytimg.com/vi/tK-Cg_d0IvQ/hqdefault.jpg","ds":"A rural girl becomes wet nurse in a prince's household and wins the royal family's favor."},{"id":"Tafnyq1R6zw","t":"Married to a CEO, Still Selling Fish","zh":"总裁夫人非要去卖鱼","zhe":"The CEO's Wife Insists on Selling Fish","al":[],"ch":"@dramadeewanahindi","du":8327,"vw":3400000,"tg":["CEO/Billionaire","Farmer/Rural"],"ep":95,"ca":[],"cr":["姜思思 (Jiang Sisi/Jiang Si)","许麟 (Xu Lin)"],"p":"https://img8.yk-lchb.com/posters/2e0f923a525e8745db30b76f9e1a0e56.webp","th":"https://i.ytimg.com/vi/Tafnyq1R6zw/hqdefault.jpg","ds":"A fish-selling girl rescues a hunted CEO and hides him, while keeping her own identity secret."},{"id":"smS16WGJdl8","t":"After Marrying as a Substitute Bride, She Specializes in Putting Defiant People in Their Place","zh":"替嫁后夫人她专治不服","zhe":"After Marrying as a Substitute Bride, She Specializes in Putting Defiant People in Their Place","al":[],"ch":"@dramadeewanahindi","du":9672,"vw":864000,"tg":["CEO/Billionaire","Farmer/Rural","Marriage/Romance"],"ep":78,"ca":["Zhang Sifan","Xiong Yuting"],"cr":["宋婳 (Song Hua)","郁廷之 (Yu Tingzhi)"],"p":"https://pidrama.com/k/217816-720.webp","th":"https://i.ytimg.com/vi/smS16WGJdl8/hqdefault.jpg","ds":"A rural substitute bride with medical skills marries a wheelchair-bound heir and sets out to heal him."},{"id":"t4OwutlYjRQ","t":"Sweet Longing","zh":"慕色正甜","zhe":"Sweet Longing","al":["母凭子贵后被老板全家宠上天"],"ch":"@dramadeewanahindi","du":8299,"vw":21000000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":74,"ca":["Wang Xuan (王轩)","Cheng Linmiao (程琳淼)"],"cr":["Ji Tiantian (季甜甜)","Jiang Mubai (江慕白)"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7509044244561005593.jpg","th":"https://i.ytimg.com/vi/t4OwutlYjRQ/hqdefault.jpg","ds":"After an accidental pregnancy, a girl disappears for five years—until the CEO father finds her again."},{"id":"tNBXft7yjAQ","t":"Forever Mine","zh":"原来你也一直深爱我","zhe":"So You Have Always Loved Me Deeply Too","al":["隐秘宠婚","The Man I Should Never Have Loved"],"ch":"@dramadeewanahindi","du":7755,"vw":7000000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":74,"ca":["Li Zijie (李子杰)","Li Keyi (李柯以)"],"cr":["Ji Chicheng (纪池城)","Ji Anning (纪安宁)","Ji Jingfeng (纪景枫)"],"p":"https://djm0.com/img/Lzc1MDQ4Njc0MDg2OTIxMjA2MzgvY292ZXIud2VicA%3D%3D.webp","th":"https://i.ytimg.com/vi/tNBXft7yjAQ/hqdefault.jpg","ds":"Betrayed by her fiancé, a woman spends one night with a stranger who turns out to be her fiancé's uncle."},{"id":"WLbuTOjupLM","t":"Sunny Day Romance","zh":"今日天晴宜爱你","zhe":"Today the Sky Is Clear — Perfect for Loving You","al":["Today's Sky Is Clear, Perfect for Loving You"],"ch":"@dramadeewanahindi","du":9552,"vw":5300000,"tg":["CEO/Billionaire"],"ep":77,"ca":["Zhu Yiwei (朱一未)","Bai Xinyi (白昕怡)"],"cr":["Gu Hansong (顾寒松)","Li Xinyi (黎心怡)"],"p":"https://allshorts.net/cover/5h8xcayd/%E4%BB%8A%E6%97%A5%E5%A4%A9%E6%99%B4%E5%AE%9C%E7%88%B1%E4%BD%A0.jpg?v=1aczjq7","th":"https://i.ytimg.com/vi/WLbuTOjupLM/hqdefault.jpg","ds":"A girl fleeing a forced marriage gets into a billionaire CEO's car; the man who never let women near him falls for her."},{"id":"iNlJkNueWRY","t":"The Heirless Emperor's Pampered Darling","zh":"绝嗣皇帝娇娇宠","zhe":"The Heirless Emperor's Pampered Darling","al":["絕嗣皇帝嬌嬌寵","腰软娇娇超好孕，被绝嗣暴君逼嫁 (source novel)"],"ch":"@dramadeewanahindi","du":7637,"vw":474000,"tg":["CEO/Billionaire"],"ep":77,"ca":["雷艺昊 (Lei Yihao)","甜九洛 (Tian Jiuluo)"],"cr":["赵君言 (Zhao Junyan)","纪千雪 (Ji Qianxue)"],"p":"https://cdn.jsbaidu.com/duanju/media/covers/45/4564e8379b41851b5ab0142ea51d7eb3666a0ddc146389f2929f64cc6b544aed.jpg?x-image-process=image/resize,w_600/quality,q_80","th":"https://i.ytimg.com/vi/iNlJkNueWRY/hqdefault.jpg","ds":"A modern doctor is sent by a fertility system to bear a child for an infertile man who will become emperor."},{"id":"wts8OqE4fFo","t":"Swear to Divorce the Husband","zh":"誓要休夫：王爷马甲藏不住了","zhe":"Vowing to Divorce Her Husband: The Prince's Hidden Identity Can No Longer Be Concealed","al":["Married a Beast, Found a Prince"],"ch":"@dramadeewanahindi","du":8381,"vw":2600000,"tg":["CEO/Billionaire","Rebirth/Time","Marriage/Romance"],"ep":78,"ca":["冯俊熙 (Feng Junxi)","刘容榕 (Liu Rongrong)"],"cr":["君临天 (Jun Lintian) / 煜王 Prince Yu","花道雪 (Hua Daoxue)"],"p":"https://img.zongyimi.com/zongyimi/811b2ef20ca5012b2383b3b2064b8e99f9fd834e5af5eec9f43a0b1e0b116fe0.png","th":"https://i.ytimg.com/vi/wts8OqE4fFo/hqdefault.jpg","ds":"A top agent transmigrates into a foolish girl forced to marry a feared prince—and demands a divorce."},{"id":"WnpyRU5OhBQ","t":"Back to 1984: Building a Fortune Starting with Scrap Collecting","zh":"重返八四，从收破烂开始致富","zhe":"Back to 1984: Building a Fortune Starting with Scrap Collecting","al":["重返84：从收破烂开始致富 (source novel)"],"ch":"@dramadeewanahindi","du":8537,"vw":6900000,"tg":["CEO/Billionaire","Rebirth/Time","Farmer/Rural"],"ep":80,"ca":["郑明洋 (Zheng Mingyang)","胡少琛 (Hu Shaochen)","张媛媛 (Zhang Yuanyuan)"],"cr":["沈林 (Shen Lin)","鲁小荣 (Lu Xiaorong)"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7527125460413598782.jpg","th":"https://i.ytimg.com/vi/WnpyRU5OhBQ/hqdefault.jpg","ds":"Reborn in 1984, a man who ruined his family gets a second chance, starting by collecting scrap and repairing radios."},{"id":"8dAFljHToEM","t":"Love, Unexpectedly","zh":"抢婚后我成了霍少的掌心宠","zhe":"After the Marriage-Snatching, I Became Young Master Huo's Pampered Darling","al":[],"ch":"@milktoffeedrama","du":7982,"vw":1300000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":102,"ca":[],"cr":["Gu Nian","Huo Yuchen","Yan Junxi","Wen Xiaoman"],"p":"https://file-cdn.flextv.cc/image/42/7883fa2361f092090ea0563ae26917.jpg","th":"https://i.ytimg.com/vi/8dAFljHToEM/hqdefault.jpg","ds":"A cleaner on her first day defies the CEO and exposes wrongdoing; instead of firing her, he proposes."},{"id":"kx3dppt4xF8","t":"Mr. Fu, Your Runaway Wife Is At It Again!","zh":"报告傅总！太太她又离家出走了","zhe":"","al":[],"ch":"@ceodramahinditv","du":8554,"vw":3500000,"tg":["CEO/Billionaire","Family","Marriage/Romance"],"ep":0,"ca":[],"cr":[],"p":"https://image.tmdb.org/t/p/w780/aGZFnCPMk5nZv16KvdS61GrQADc.jpg","th":"https://i.ytimg.com/vi/kx3dppt4xF8/hqdefault.jpg","ds":"Forced by his grandmother to marry, a CEO expects to resist—then falls for his new wife at first sight."},{"id":"kxr4KQcCEZE","t":"She Ordered a Hidden Heir","zh":"她下单了一个隐世继承人","zhe":"She Ordered a Hidden Heir","al":[],"ch":"@ccaphindi","du":8840,"vw":522000,"tg":["CEO/Billionaire","Farmer/Rural","Marriage/Romance"],"ep":75,"ca":["陈子轩","朱梦茹"],"cr":["林凡 Lin Fan","薛静初 Xue Jingchu","赵琪 Zhao Qi"],"p":"https://dramaspot.app/img/ifo8i2.jpg?w=360","th":"https://i.ytimg.com/vi/kxr4KQcCEZE/hqdefault.jpg","ds":"No One Wants to Marry the Poor Farmer—Only She Did, Unaware He's a Hidden Billionaire!"},{"id":"uvucqKpssnI","t":"Lucky Rickshaw Puller Gets Boss's Wife's Virginity, Awakens Power To Rule All Of Shanghai Bund!","zh":"我靠情报系统称霸上海滩","zhe":"","al":[],"ch":"@ccaphindi","du":7791,"vw":194000,"tg":["System/Power","Farmer/Rural","Family"],"ep":72,"ca":["严浩","梦露","芮熙"],"cr":["何东升","苏曼雯","方婷","李金荣"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7606168649996454936.jpg","th":"https://i.ytimg.com/vi/uvucqKpssnI/hqdefault.jpg","ds":""},{"id":"wJzqbxl6QJY","t":"A Mother's Tears, Warm Return Journey","zh":"慈母泪，暖归途","zhe":"A Mother's Tears, Warm Return Journey","al":[],"ch":"@ccaphindi","du":6015,"vw":725000,"tg":["CEO/Billionaire","Revenge","Farmer/Rural","Family"],"ep":70,"ca":["张现斌","红卫姝辰","叁野","曹茉可"],"cr":["李玉梅 Li Yumei","江辰 Jiang Chen (张现斌)"],"p":"https://allshorts.net/cover/w27zdewk/a-mothers-tears-warm-return-journey.jpg?v=1oovdyt","th":"https://i.ytimg.com/vi/wJzqbxl6QJY/hqdefault.jpg","ds":"3 Billionaires Return Home to Find Their Mother Kicked Out by the Villagers, Then Take Revenge!"},{"id":"3FT6RL3GZJ0","t":"Before I Met You","zh":"遇见你之前","zhe":"Before I Met You","al":[],"ch":"@ccaphindi","du":7134,"vw":870000,"tg":["CEO/Billionaire","Family"],"ep":60,"ca":["滕林","姚鸣萧","田恬","王宣凯","王宏扬"],"cr":["高秀兰 Gao Xiulan","封毅 Feng Yi","封悠悠 Feng Youyou"],"p":"https://static-v1.mydramawave.com/vt/openplatform/cover/21565_cover_translate_en_425666aa-eba1-4937-9780-aea4e3167bbc.png?image_process=quality,85/resize,w_600/format,webp","th":"https://i.ytimg.com/vi/3FT6RL3GZJ0/hqdefault.jpg","ds":"The Billionaire’s Daughter Disguises Herself as a Beggar to Find a New Stepmother!"},{"id":"eX5vcPETSlQ","t":"Ruler of My Heart","zh":"全世界最爱我的她","zhe":"Ruler of My Heart","al":["The Sister Who Stole My Husband","She Who Loves Me Most in the World"],"ch":"@ccaphindi","du":9078,"vw":921000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":70,"ca":["刘萧旭 (Liu Xiaoxu)","袁雨涵 (Yuan Yuhan)"],"cr":["Qi Jingluo","Xiao Xu","Qi Tongtong"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7472587229286632510.jpg","th":"https://i.ytimg.com/vi/eX5vcPETSlQ/hqdefault.jpg","ds":"Married 3 Years, He Ignored Her. She Signed Divorce and Leaves_Now CEO Begs to Win Her Back!"},{"id":"5ckrrihlO6I","t":"The Street Vendor was abandoned by his wife, unaware he was the heir of a Billionaire!","zh":"拜拜了，虚荣女友","zhe":"","al":[],"ch":"@ccaphindi","du":6531,"vw":945000,"tg":["CEO/Billionaire","Farmer/Rural","Family"],"ep":70,"ca":["王楚沅","王石","孙园静","齐相循","刘倩宇"],"cr":["林朗 Lin Lang","陶欣语 Tao Xinyu"],"p":"https://p3-reading-sign.fqnovelpic.com/novel-pic/7490a0660bf9c3ff372ae172bbc0c9c5~tplv-81nmtwyey9-superreso-aifit:1200:0.image?lk3s=253f70db&x-expires=1802378525&x-signature=%2B94sQWnT0gQTlH4CjagG0FbBmLs%3D","th":"https://i.ytimg.com/vi/5ckrrihlO6I/hqdefault.jpg","ds":""},{"id":"8h-kGz8npEg","t":"Nine Godmothers: I Reveal All","zh":"天降九个绝世干妈后我摊牌了","zhe":"Nine Godmothers: I Reveal All","al":[],"ch":"@ccaphindi","du":8893,"vw":741000,"tg":["System/Power"],"ep":65,"ca":["孙军","刘艺潼","周静珊","王子亓","郑晨阳","任柏玉","武鸿蕊","谢文琦"],"cr":["叶伏天 Ye Futian (孙军)","李嘉佳 (刘艺潼)","秦若男 (周静珊)","月星儿 (王子亓)","王芳 (郑晨阳)","顾晓晓 (任柏玉)","康晴 (武鸿蕊)","蒋婷 (谢文琦)","王嫣然","吴天奋"],"p":"https://p6-novel.byteimg.com/novel-pic/cb4f13feb0ce581a24e32ff9eab00707~tplv-shrink:640:0.image","th":"https://i.ytimg.com/vi/8h-kGz8npEg/hqdefault.jpg","ds":"9 Adoptive Sisters Give Their Virginity to Lucky Fool: He Suddenly Awakens Divine Eyes!"},{"id":"aM1YG1d8jRo","t":"They Left Me to Die. I Learned Animal Language and Became the Darling of the Super-Rich!","zh":"天降福犬旺全家","zhe":"","al":[],"ch":"@ccaphindi","du":3261,"vw":616000,"tg":["Drama"],"ep":30,"ca":["樊奕祎","周煜枫","张艺娜","史小强","章博文"],"cr":["明珠 Mingzhu","来福 Laifu (talking dog)","周保成","周蕙兰","刘翠花"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7587734483768462360.jpg","th":"https://i.ytimg.com/vi/aM1YG1d8jRo/hqdefault.jpg","ds":""},{"id":"n7E9vezhosY","t":"Billionaire Pretends to Be a Beggar to Find a Wife - 100 Beauties Reject Him, Except ONE!","zh":"爱你到白头","zhe":"","al":["退休后霸道总裁爱上我"],"ch":"@ccaphindi","du":8156,"vw":1000000,"tg":["CEO/Billionaire","Family"],"ep":72,"ca":["满柠溪","李威斯","司徒星海","宫詝"],"cr":["姜玉兰 Jiang Yulan (满柠溪)","张国栋 Zhang Guodong (李威斯)","刘春雷 (司徒星海)","陈冬梅 (宫詝)","嘟嘟 Dudu"],"p":"https://p3-novel.byteimg.com/novel-pic/bf759c3912669180431a7da177a0d12a~tplv-shrink:640:0.image","th":"https://i.ytimg.com/vi/n7E9vezhosY/hqdefault.jpg","ds":""},{"id":"I3_Ekkiljvg","t":"The Boss in My Body","zh":"灵魂错换：黑帮老大变身缉毒少女","zhe":"The Boss in My Body","al":[],"ch":"@ccaphindi","du":7704,"vw":604000,"tg":["Drama"],"ep":70,"ca":[],"cr":["周楚楚 Zhou Chuchu","韩九廷 Han Jiuting"],"p":"https://static-v1.mydramawave.com/vt/prod/cover/df5f35dc-4c43-42ca-804f-a59f98dc2931.jpg?image_process=quality,85/resize,w_600/format,webp","th":"https://i.ytimg.com/vi/I3_Ekkiljvg/hqdefault.jpg","ds":"Female Agent Disguises As A Sexy Girl To Approach The Mafia Boss, And Then…"},{"id":"Ousluw3rRUo","t":"Hidden Marriage Lucky Sweet Wife","zh":"隐婚好运甜妻","zhe":"Hidden Marriage Lucky Sweet Wife","al":[],"ch":"@ccaphindi","du":7467,"vw":4200000,"tg":["Family"],"ep":65,"ca":["聂博宣","李颂慈","乔馨莹"],"cr":["黎曜和 Li Yaohe (聂博宣)","兰夏 Lan Xia (李颂慈)","高雨 (乔馨莹)","黎君君","朱曼彤"],"p":"https://p6-novel.byteimg.com/novel-pic/65d1c7787755a9fedb4f8cec828a0d70~tplv-shrink:640:0.image","th":"https://i.ytimg.com/vi/Ousluw3rRUo/hqdefault.jpg","ds":"Helping an Old Lady, Poor Girl Suddenly Chosen As Richest Family's Daughter-in-Law!"},{"id":"voM_HB7SvsY","t":"Beggar Kicked Out by His Wife Turns Out to Be a Hidden Billionaire— Top Beauties Fight to Marry Him!","zh":"他年我若为真龙","zhe":"","al":[],"ch":"@ccaphindi","du":6900,"vw":6000000,"tg":["CEO/Billionaire","Family","Marriage/Romance"],"ep":76,"ca":["袁颖","王燕飞","曹明","刘晗"],"cr":["陈默 Chen Mo","柳蓝溪 Liu Lanxi","夏香寒 Xia Xianghan"],"p":"https://img.zongyimi.com/zongyimi/ef0869c61fdc43eba73003eeac095c1457bf2de16bb97a088a4254bbbea86608.jpg","th":"https://i.ytimg.com/vi/voM_HB7SvsY/hqdefault.jpg","ds":""},{"id":"WAEY8hDb9GA","t":"Female CEO Returns Home To Marry A Farmer, Mocked By All, Unexpectedly He's Gold Vault Tycoon","zh":"过年带女神回家，爸妈装穷被曝光了","zhe":"","al":[],"ch":"@ccaphindi","du":9066,"vw":3900000,"tg":["CEO/Billionaire","Farmer/Rural","Marriage/Romance"],"ep":73,"ca":["李烨宸","尹喜善","梅怡然","星野","马宁","李子游","赵家峻","羽毛","彭京粉","许超","周建华","唐伟鹏","付永刚","党胜","大飞"],"cr":["林深 Lin Shen","赵伊人 Zhao Yiren"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7604057591806692377.jpg","th":"https://i.ytimg.com/vi/WAEY8hDb9GA/hqdefault.jpg","ds":""},{"id":"QXCwxbdyE18","t":"Super Rich Heiress Dressed Poor Visits Mom, Unexpectedly Despised & Kicked Out By Whole Village!","zh":"逆光重逢","zhe":"","al":[],"ch":"@ccaphindi","du":5829,"vw":689000,"tg":["Farmer/Rural"],"ep":68,"ca":["武鸿蕊","李瀚均","杨皓文"],"cr":["苏汀 Su Ting (武鸿蕊)","小可 Xiaoke (childhood name)","慕言 Muyan"],"p":"https://ihddj.com/upload/vod/20261023-1/079565241d44483717cda88f14e2a9f8.jpg","th":"https://i.ytimg.com/vi/QXCwxbdyE18/hqdefault.jpg","ds":""},{"id":"jwL0fOYHCU4","t":"The Heart You Ignored","zh":"","zhe":"The Heart You Ignored","al":[],"ch":"@ccaphindi","du":5388,"vw":1700000,"tg":["CEO/Billionaire","Family"],"ep":70,"ca":[],"cr":["傅景辰 Fu Jingchen","顾安妍 Gu Anyan","程意 Cheng Yi","妍妍 Yanyan","平安 Ping'an"],"p":"https://static-v1.mydramawave.com/vt/prod/cover/f2d8f113-e19c-4388-bf27-7b2661df11ec.jpg?image_process=quality,85/resize,w_600/format,webp","th":"https://i.ytimg.com/vi/jwL0fOYHCU4/hqdefault.jpg","ds":"Poor Husband Kicked Out, Suddenly Welcomed By 2 CEO Sisters To Inherit Billions!"},{"id":"yDILCWnWk8s","t":"King of the Deserted Isle","zh":"心动值拉满：我在荒岛称王","zhe":"King of the Deserted Isle","al":["心动值拉满，我在荒岛称王"],"ch":"@ccaphindi","du":5645,"vw":6200000,"tg":["System/Power"],"ep":74,"ca":["俊奇","陈诗诗","梦露","钟西滟"],"cr":["陈超 Chen Chao","薛静初 Xue Jingchu","白青青 Bai Qingqing","江墨瑶 Jiang Moyao","赵琦 Zhao Qi","安远 An Yuan"],"p":"https://static-v1.mydramawave.com/vt/prod/cover/e8c07c8a-54c7-487b-b080-9b34302c33a6.jpg?image_process=quality,85/resize,w_600/format,webp","th":"https://i.ytimg.com/vi/yDILCWnWk8s/hqdefault.jpg","ds":"Poor Guy Stranded On Desert Island Activates Survival System, 4 Beauties Fight To \"Battle\" Him!"},{"id":"2UaEgGjGFt8","t":"A Billionaire Heir, but pretends to be poor, despised and looked down on by his wife!","zh":"逆袭归来，前妻破防了","zhe":"","al":["假意浓时花自伤"],"ch":"@ccaphindi","du":4599,"vw":773000,"tg":["CEO/Billionaire","Family"],"ep":56,"ca":["朱鹏","粥粥"],"cr":["叶凡 Ye Fan","王映雪 Wang Yingxue","沈清荷 Shen Qinghe","钱博士 Dr Qian"],"p":"https://p3-novel.byteimg.com/novel-pic/18729511b4063f09f784e75d8da429cf~tplv-shrink:640:0.image","th":"https://i.ytimg.com/vi/2UaEgGjGFt8/hqdefault.jpg","ds":""},{"id":"WL4xL2WHrTI","t":"Transmigrated as Stepmother in a Famine! I feed kids meat daily, win handsome husband","zh":"穿书后恶毒后娘偷听我心声","zhe":"","al":["穿成荒年后娘，赚钱养崽驯夫忙 (99-ep animated remake, same story)"],"ch":"@ccaphindi","du":7863,"vw":1700000,"tg":["Rebirth/Time","Family"],"ep":73,"ca":["周婉婷","周凌丰","徐真","小冉","李一鸿","孟雪威","齐笑瑶"],"cr":["温棠 Wen Tang","姜栾 Jiang Luan","朵朵 Duoduo","姜南川 Jiang Nanchuan"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7437446357914225726.jpg","th":"https://i.ytimg.com/vi/WL4xL2WHrTI/hqdefault.jpg","ds":""},{"id":"QQIM-hLlEjE","t":"Poor Girl Pregnant Before Marriage & Was Kicked Out. Unexpectedly Baby’s Dad Was CEO","zh":"萌宝总动员","zhe":"","al":[],"ch":"@ccaphindi","du":8043,"vw":999000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":77,"ca":["徐忠慧","周煴非","倪越杭","张薛浩","胡睿","李珞桐","樊奕祎","鼎鼎","徐延昭","王煎妮","宋昊泽"],"cr":["云晚晚 Yun Wanwan (徐忠慧)","东方衍 Dongfang Yan (周煴非)","叶有容 Ye Yourong","金仔 Jinzi (倪越杭)","木仔 Muzi (张薛浩)","水仔 Shuizi (胡睿)","火妹 Huomei (李珞桐)","土妞 Tuniu (樊奕祎)"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7502697008512125977.jpg","th":"https://i.ytimg.com/vi/QQIM-hLlEjE/hqdefault.jpg","ds":""},{"id":"scCJQUXeVxk","t":"Remarried a Dandy, It's Not Easy to Be the Head Mother of the Mansion","zh":"改嫁纨绔，侯府主母不好当","zhe":"Remarried a Dandy, It's Not Easy to Be the Head Mother of the Mansion","al":["改嫁纨绔侯府主母不好当"],"ch":"@ccaphindi","du":10912,"vw":1000000,"tg":["Revenge","Rebirth/Time"],"ep":80,"ca":["田甜一","安子杨","常文景","韦采依","王勇"],"cr":["沈棠宁 Shen Tangning","池宴 Chi Yan","池景玉 Chi Jingyu","沈熹微 Shen Xiwei"],"p":"https://i.mydramalist.com/nO731L_4c.jpg?v=1","th":"https://i.ytimg.com/vi/scCJQUXeVxk/hqdefault.jpg","ds":"In Past Life, The Girl Made Boyfriend Emperor, But Got Betrayed! Reborn…"},{"id":"EUXH7QQz_KE","t":"Shock Value Maxed Out, In the Famine Years I Turn My Life Around with a System","zh":"震惊值拉满，灾荒年我靠系统翻身","zhe":"Shock Value Maxed Out, In the Famine Years I Turn My Life Around with a System","al":["炊烟起时"],"ch":"@ccaphindi","du":7710,"vw":6100000,"tg":["Rebirth/Time","System/Power","Farmer/Rural","Family"],"ep":80,"ca":["张元帅","时一","薛琪慧","凌乙桐"],"cr":["赵齐 Zhao Qi","赵慧兰 Zhao Huilan","寡妇王氏 Widow Wang","薛静初 Xue Jingchu","安源 An Yuan"],"p":"https://allshorts.net/cover/7xtb8750/shock-value-maxed-out-in-the-famine-years-i-turn-my-life-around-with-a-system.jpg?v=9pmc84","th":"https://i.ytimg.com/vi/EUXH7QQz_KE/hqdefault.jpg","ds":"Poor Guy Time-Traveled to Ancient Famine, Unlocked Food System to Save Village & Wife!"},{"id":"JzPDw_clgQw","t":"Fubao Has a Crow's Mouth","zh":"福宝她有乌鸦嘴","zhe":"Fubao Has a Crow's Mouth","al":[],"ch":"@ccaphindi","du":7091,"vw":2800000,"tg":["CEO/Billionaire","Family"],"ep":77,"ca":["俞奕宁","郭思宇","石佳","张家骏"],"cr":["洛绵绵 Luo Mianmian","洛初瑶 Luo Chuyao","霍景深 Huo Jingshen","甜甜 Tiantian"],"p":"https://picture.ziyuans.top/upload/vod/20260926-1/1223526efa6549d551.jpg","th":"https://i.ytimg.com/vi/JzPDw_clgQw/hqdefault.jpg","ds":"CEO Adopts Abandoned Girl; Unexpectedly She's His Lost Daughter & Saves His Family!"},{"id":"cWCkXrYssZQ","t":"Clay Pot Porridge and Financier","zh":"砂锅粥与费南雪","zhe":"Clay Pot Porridge and Financier","al":[],"ch":"@ccaphindi","du":8174,"vw":1500000,"tg":["CEO/Billionaire"],"ep":77,"ca":["王燕飞","梁思伟","张丰一","王嬿雯"],"cr":["时知味 Shi Zhiwei","程宴 Cheng Yan","施淑兰 Shi Shulan"],"p":"https://seoali.zqkanshu.com/cppartner/4x1/41x0/410x0/41000105425/41000105425.jpg?t=1723789547736&imageView2/0/w/200/h/267","th":"https://i.ytimg.com/vi/cWCkXrYssZQ/hqdefault.jpg","ds":"Poor Girl Gave Virginity to Save a Poisoned stranger, Unexpectedly He's CEO & proposes Instantly!"},{"id":"U6H47eD0BQM","t":"Loving You Is My Secret","zh":"爱你是我的秘密","zhe":"Loving You Is My Secret","al":[],"ch":"@ccaphindi","du":6124,"vw":1100000,"tg":["CEO/Billionaire","Revenge","Family"],"ep":68,"ca":["琬琬儿","张涵"],"cr":["蓝雨 Lan Yu","霍执霆 Huo Zhiting","张宇正 Zhang Yuzheng","张鑫 Zhang Xin","霍多多 Huo Duoduo"],"p":"https://picture.ziyuans.top/upload/vod/20260926-1/134044aaa1e9287a76.jpg","th":"https://i.ytimg.com/vi/U6H47eD0BQM/hqdefault.jpg","ds":"CEO Sends Pregnant Wife to Jail, 6 Years Later Returns with Secret Child for Revenge!"},{"id":"YAld7mt4VYU","t":"Jewels of Grace","zh":"怀瑾绽琳琅","zhe":"Jewels of Grace","al":["Embracing the Jade and Blooming with Splendor"],"ch":"@ccaphindi","du":6535,"vw":1200000,"tg":["CEO/Billionaire"],"ep":94,"ca":["滕林","李虹艺","刘可欣","高梓淇"],"cr":["郑怀瑾 Zheng Huaijin","楚琳琅 Chu Linlang","郑南 Zheng Nan","郑静 Zheng Jing"],"p":"https://img.zongyimi.com/zongyimi/83b8f61caadae468f8dfd17e5bedf90d011837de449da58d5ed8b0ac12c35ac8.jpg","th":"https://i.ytimg.com/vi/YAld7mt4VYU/hqdefault.jpg","ds":"CEO gave a beggar girl noodles, never expected 15 years later she would save his empire!"},{"id":"q7JVglBgf60","t":"Kissed by the Abyss","zh":"深渊吻过你","zhe":"Kissed by the Abyss","al":["这白月光我不当了"],"ch":"@ccaphindi","du":9670,"vw":767000,"tg":["CEO/Billionaire","Family"],"ep":98,"ca":["伍怡桥","梁思伟"],"cr":["唐舟舟 Tang Zhouzhou","傅临渊 Fu Linyuan","唐诗意 Tang Shiyi"],"p":"https://img.zongyimi.com/zongyimi/93b5a1a2ef981c9d83636e6ccd7a94dc9ab5dc086e56698d05d40e0d34058132.jpg","th":"https://i.ytimg.com/vi/q7JVglBgf60/hqdefault.jpg","ds":"Abandoned By Her Family, Poor Girl Is Unexpectedly Saved By A Cold CEO And Spoiled Like A Princess"},{"id":"ivQu48aEjG4","t":"Madam Has Gone to Be a Stand-In Again","zh":"夫人又去当替身了","zhe":"Madam Has Gone to Be a Stand-In Again","al":["Madam Is Acting as a Substitute Again"],"ch":"@ccaphindi","du":8435,"vw":6300000,"tg":["CEO/Billionaire"],"ep":76,"ca":["石佳","吴佳璐","锦鑫","凯迪"],"cr":["叶知晴 Ye Zhiqing","顾瑾亦 Gu Jinyi","沈芷嫣 Shen Zhiyan","陆梓琳 Lu Zilin"],"p":"https://allshorts.net/cover/fnpie0di/madam-has-gone-to-be-a-stand-in-again.jpg?v=kljb5","th":"https://i.ytimg.com/vi/ivQu48aEjG4/hqdefault.jpg","ds":"Poor Girl Saved The Injured Man With A Kiss. Unexpectedy He's CEO & Spoils Her Endlessly"},{"id":"ErO-QLTDpEk","t":"My Big Bed Connects to Ancient Times, and the Female Emperor Overhears My Inner Thoughts","zh":"我家大床通古代，被女帝偷听心声","zhe":"My Big Bed Connects to Ancient Times, and the Female Emperor Overhears My Inner Thoughts","al":[],"ch":"@ccaphindi","du":6789,"vw":1500000,"tg":["Rebirth/Time"],"ep":60,"ca":["韩明熙","王嘉禾","李洛曦"],"cr":["夏安 Xia An (小夏子)","李寒君 Li Hanjun (女帝)","年启山 Nian Qishan","年冰芸 Nian Bingyun","燕王 Prince Yan"],"p":"https://allshorts.net/cover/xvmw0hrj/my-big-bed-connects-to-ancient-times-and-the-female-emperor-overhears-my-inner.jpg?v=18gq3mk","th":"https://i.ytimg.com/vi/ErO-QLTDpEk/hqdefault.jpg","ds":"A guy teases the empress in his mind after time-traveling but the empress can hear him"},{"id":"BCsGTJOKrdY","t":"The Technical Secondary School Student's Comeback: Send Me Soaring to the Azure Heavens","zh":"中专生逆袭之送我上青云","zhe":"The Technical Secondary School Student's Comeback: Send Me Soaring to the Azure Heavens","al":["中專生逆襲: 送我上青雲","Qin Yu's Math Ascension"],"ch":"@ccaphindi","du":8845,"vw":1000000,"tg":["CEO/Billionaire","Farmer/Rural"],"ep":72,"ca":[],"cr":["秦雨 Qin Yu","Hongmei","Qiang","Qing'er"],"p":"https://allshorts.net/cover/3j4zfyrh/the-technical-secondary-school-students-comeback-send-me-soaring-to-the-azure.jpg?v=15uzbqt","th":"https://i.ytimg.com/vi/BCsGTJOKrdY/hqdefault.jpg","ds":"Poor girl kicked out by villagers, unexpectedly kind CEO rescued her, life changed from then on!"},{"id":"LFShjZd8f6Q","t":"Divorcing with a Child, the Younger CEO Wants to Marry Me","zh":"带娃离婚，年下总裁要娶我","zhe":"Divorcing with a Child, the Younger CEO Wants to Marry Me","al":["带娃离婚年下总裁要娶我","带娃离婚后爱上总裁"],"ch":"@ccaphindi","du":6382,"vw":1600000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":84,"ca":[],"cr":["顾暖 Gu Nuan","陆霄 Lu Xiao","洛洛 Luo Luo","许泽 Xu Ze"],"p":"https://allshorts.net/cover/0r8p39t6/divorcing-with-a-child-the-younger-ceo-wants-to-marry-me.jpg?v=kbk3mp","th":"https://i.ytimg.com/vi/LFShjZd8f6Q/hqdefault.jpg","ds":"CEO Hated All Fake Elegant Women, But Fell for a Single Mom & Married Her on the Spot!"},{"id":"X-uqaQ7HM2o","t":"Iron Fist Goddess / Boxer Girl with Strong Hands","zh":"铁拳大力女","zhe":"Iron Fist Goddess / Boxer Girl with Strong Hands","al":["Strong Bodyguard and Her CEO"],"ch":"@ccaphindi","du":5103,"vw":5700000,"tg":["CEO/Billionaire"],"ep":50,"ca":["翟欣然 Zhai Xinran","杨皓然 Yang Haoran"],"cr":["夏安宁 Xia Anning","萧景逸 Xiao Jingyi"],"p":"https://dh-stream.2345cdn.net/video/upload/poster/playlet/newqiyi/4125238142643301/pv_245804698c6d0276.jpg","th":"https://i.ytimg.com/vi/X-uqaQ7HM2o/hqdefault.jpg","ds":"CEO Randomly Hired a Girl as His Bodyguard, Unexpectedly, She Defeated Them All Alone"},{"id":"wetS0X3Y018","t":"That Year Love Letter","zh":"那年情书","zhe":"That Year Love Letter","al":["那年的情书","The Love Letter from That Year","Love Letter of That Year"],"ch":"@ccaphindi","du":9785,"vw":7400000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":80,"ca":["左铭 Zuo Ming","李若琪 Li Ruoqi"],"cr":["裴予言 Pei Yuyan","沈知微 Shen Zhiwei","顾薇薇 Gu Weiwei"],"p":"https://i.mydramalist.com/oQYQ6N_4c.jpg?v=1","th":"https://i.ytimg.com/vi/wetS0X3Y018/hqdefault.jpg","ds":"Forced to marry a disabled man for $5 million, Not realizing he's a CEO & Loves Her!"},{"id":"8qb-g2x4Juo","t":"Forced to marry evil CEO in place of her sister, ugly girl got his unexpected sweetness","zh":"泣血成凰","zhe":"","al":[],"ch":"@ccaphindi","du":4612,"vw":2100000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":47,"ca":["张雨荷 Zhang Yuhe","滑磊 Hua Lei","刘沿汐 Liu Yanxi"],"cr":["李允真 Li Yunzhen (张雨荷)","金哲浩 Jin Zhehao (actor unconfirmed)","金善英 Jin Shanying (刘沿汐)","李成仁 Li Chengren (滑磊)","林慧雅 Lin Huiya (李允真生母)","崔秀莉 Cui Xiuli"],"p":"https://p3-reading-sign.fqnovelpic.com/novel-pic/f9d19bf9edec0905027d31b4713f4f64~tplv-81nmtwyey9-superreso-aifit:1200:0.image?lk3s=253f70db&x-expires=1802378498&x-signature=FkkSYfAXMj49RdWOXAHvlIUNgzk%3D","th":"https://i.ytimg.com/vi/8qb-g2x4Juo/hqdefault.jpg","ds":""},{"id":"3nBLaBW9ZIw","t":"Beauty Don't Flirt, Brother Doesn't Play Flash Marriage","zh":"美女别撩，哥不玩闪婚","zhe":"Beauty Don't Flirt, Brother Doesn't Play Flash Marriage","al":["总裁美女别撩，哥不玩闪婚","拒做闪婚赘婿","Beauty Defies Wind and Frost","No Flash Marriage"],"ch":"@ccaphindi","du":6032,"vw":1300000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":71,"ca":["张瀚文 Zhang Hanwen","刘昱辰 Liu Yuchen","刘凡","王莎","李承灏","魏祁风","党宇晨","程吉东","袁浩","李军","周瑶"],"cr":["陆凡 Lu Fan (张瀚文)","叶芷涵 Ye Zhihan (刘昱辰)","谢雅岚 Xie Yalan (刘凡)","陆紫晴 Lu Ziqing (王莎)","郝富贵 Hao Fugui (李承灏)","袁坤 Yuan Kun (魏祁风)","叶振航 Ye Zhenhang (党宇晨)","赵逸晨 Zhao Yichen","黑豹 Black Panther"],"p":"https://cdn.duanjubaike.cn/cover/2025/10/YKnhoYlemwooAKrKYg3Vf6Od8LCRrX29TmTcm4nm.jpg","th":"https://i.ytimg.com/vi/3nBLaBW9ZIw/hqdefault.jpg","ds":"Retired War God became a delivery Man & hits female CEO, Unexpectedly forced to marry"},{"id":"U7d1oqh_f3o","t":"What Joy Is Left in the Rest of My Life?","zh":"余生尽何欢","zhe":"What Joy Is Left in the Rest of My Life?","al":[],"ch":"@dramakasansar","du":6549,"vw":156000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":61,"ca":["Shi Jia","Guo Siyu","Wu Yu'en","Xu Zhiyi","Zhang Congcong"],"cr":["何欢 He Huan","傅瑾尧 Fu Jinyao"],"p":"https://allshorts.net/cover/ntcatbi1/what-joy-is-left-in-the-rest-of-my-life.jpg?v=1rvncr3","th":"https://i.ytimg.com/vi/U7d1oqh_f3o/hqdefault.jpg","ds":"CEO pretended to be poor to test all his blind dates, but only kind girl agreed to marry him!"},{"id":"UDm9aVBJboE","t":"Love Awakens","zh":"错嫁枭爷宠","zhe":"Love Awakens","al":["爱情睡醒了","Love Wakes Up"],"ch":"@dramakasansar","du":8455,"vw":1600000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":89,"ca":["张楚萱 Zhang Chuxuan","李豪 Li Hao"],"cr":["江暖暖 Jiang Nuannuan (张楚萱)","慕庭枭/慕霆枭 Mu Tingxiao (李豪)","江婉琪 Jiang Wanqi (sister, approx)"],"p":"https://img.zongyimi.com/zongyimi/a987413e7e439072e7a70fb90550c93bb883fe6dc285c6ce451b103c88322616.jpg","th":"https://i.ytimg.com/vi/UDm9aVBJboE/hqdefault.jpg","ds":"Forced to Marry a Cruel CEO, an Ugly Girl Thinks Her Life Is Over—But He Spoils Her Endlessly!"},{"id":"94vbAQJTkBI","t":"Your Dad Is Still Your Dad","zh":"你爹还得是你爹","zhe":"Your Dad Is Still Your Dad","al":[],"ch":"@dramakasansar","du":5261,"vw":70000,"tg":["CEO/Billionaire","Family"],"ep":56,"ca":["孔德锋 Kong Defeng","吴海波 Wu Haibo","张本睿 Zhang Benrui","孙梦涵 Sun Menghan","蔡雨辰 Cai Yuchen"],"cr":["萧卫江 Xiao Weijiang (孔德锋)","萧少轩 Xiao Shaoxuan (张本睿)","白月 Bai Yue (孙梦涵)","孙志超 Sun Zhichao (吴海波)","孙小光 Sun Xiaoguang (蔡雨辰)","周雯雯 Zhou Wenwen"],"p":"https://p6-novel.byteimg.com/novel-pic/0d2da6798483301e219701bbb95e15d4~tplv-shrink:640:0.image","th":"https://i.ytimg.com/vi/94vbAQJTkBI/hqdefault.jpg","ds":"Billionaire Father Pretends To Be Selling Eggs To Test His Long-Lost Daughter-In-Law And Then..."},{"id":"eR8Nl6fkvfY","t":"Meeting You, Meeting the Light","zh":"遇见你遇见光","zhe":"Meeting You, Meeting the Light","al":["相遇是最美的光","朔风有解意 (same characters listing)"],"ch":"@dramakasansar","du":5447,"vw":576000,"tg":["Family"],"ep":57,"ca":["张嘉芮 Zhang Jiarui","余沛杉 Yu Peishan","林津伊 Lin Jinyi"],"cr":["夏清韵 Xia Qingyun","傅君恒 Fu Junheng","傅世昌 Fu Shichang","何峰 He Feng (assistant)"],"p":"https://img.zongyimi.com/zongyimi/ccd818a6ff3c15bf596baa03744086a1c53080b43cf4484b4b20de9ccf680a81.png","th":"https://i.ytimg.com/vi/eR8Nl6fkvfY/hqdefault.jpg","ds":"Abandoned by Her Family for 18 Years, She Returns as a Mafia Queen to Reclaim Her Fortune!"},{"id":"HkFRDRKPuEI","t":"After Returning Home, the Sassy Mommy Slays All the Way","zh":"回国后飒爽妈咪一路虐渣","zhe":"After Returning Home, the Sassy Mommy Slays All the Way","al":["妈咪回国虐渣","飒爽妈咪带萌娃回国虐渣"],"ch":"@dramakasansar","du":9137,"vw":292000,"tg":["CEO/Billionaire","Farmer/Rural"],"ep":82,"ca":["高岫楠 Gao Xiunan","聂博宣 Nie Boxuan","刘雨鑫 Liu Yuxin","姚羽筱恬","杨洁 Yang Jie"],"cr":["宋暖 Song Nuan / Mina (高岫楠)","唐时言 Tang Shiyan (聂博宣)","唐时枫 (刘雨鑫)","宋允儿 (姚羽筱恬)","苏艳 (杨洁)","宋玥/宋钥 Song Yue"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7330832263376030782.jpg","th":"https://i.ytimg.com/vi/HkFRDRKPuEI/hqdefault.jpg","ds":"Rural Girl Saves An Injured Man, Unaware He’s The Richest CEO And Her Child's Biological Father!"},{"id":"EwmlCD7WNNU","t":"Divine Doctor and His CEO Wife","zh":"神医下山，冷艳总裁爱上我","zhe":"Divine Doctor and His CEO Wife","al":["神医下山，被总裁未婚妻反向拿捏"],"ch":"@dramadeewanahindi","du":7216,"vw":173000,"tg":["CEO/Billionaire","System/Power","Marriage/Romance"],"ep":67,"ca":["林亚冬","杨洪","杨济瑀","琪柒","熊九九","赵梦佳","杨嘉琪","肖肖","杨立华","蔡恒辉","阳阳","田林","杨轩轩","陆鑫杰","张相英"],"cr":["陈嚣 Chen Xiao","洛清璃 Luo Qingli"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7638551243798875160.jpg","th":"https://i.ytimg.com/vi/EwmlCD7WNNU/hqdefault.jpg","ds":"Female CEO Gives Her Virginity To A Beggar, Unexpectedly He's A Peerless Martial Divine Doctor!"},{"id":"p6qO9wI6Qj4","t":"Guoshu: One Day Gains a Year of Power","zh":"国术，一天涨一年功力","zhe":"Guoshu: One Day Gains a Year of Power","al":["国术：一天涨一年功力 (63-episode catalogue variant, relationship unresolved)"],"ch":"@dramadeewanahindi","du":6340,"vw":2000000,"tg":["System/Power"],"ep":66,"ca":["江宇顺 Jiang Yushun","刘金妍 Liu Jinyan","王晨 Wang Chen","赵常客 Zhao Changke","马媛媛 Ma Yuanyuan","徐立伟 Xu Liwei","安建霖 An Jianlin","孙腾 Sun Teng"],"cr":["霍元鸿 Huo Yuanhong","李书行 Li Shuxing"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7624427331582430270.jpg","th":"https://i.ytimg.com/vi/p6qO9wI6Qj4/hqdefault.jpg","ds":"Arrogant Champion Despises a Beggar—Then Faces His Hidden Kung Fu Power!"},{"id":"mtuBYVStJvg","t":"She Is a True God but Pretends to Be Well-behaved","zh":"她是真神却装乖","zhe":"She Is a True God but Pretends to Be Well-behaved","al":["She is a true goddess but pretends to be innocent"],"ch":"@dramadeewanahindi","du":6667,"vw":1000000,"tg":["CEO/Billionaire","Farmer/Rural","Marriage/Romance"],"ep":64,"ca":["胡少琛 Hu Shaochen","邱柏皓 Qiu Baihao","容潇文","冯曦","左桐月","胡晓天","张宸","胡晓燕","伊伊","杨雯珺","薛玲","王妮思"],"cr":["宁渺 Ning Miao / Sky (胡少琛)","秦禅 Qin Chan (邱柏皓)","宁雨/宁玉 Ning Yu"],"p":"https://djm0.com/img/Lzc1ODQ3MzY2NzczMzYyMDYzNjAvY292ZXIud2VicA%3D%3D.webp","th":"https://i.ytimg.com/vi/mtuBYVStJvg/hqdefault.jpg","ds":"CEO's Rural Wife Turns Out to Be a Hidden Mafia Boss — Cross Her & Get Crushed! She Fears No One!"},{"id":"L4nJaj1FeMc","t":"Daily Intelligence System: Don't Kill Me, Honey!","zh":"娘子，你不会真的给我下药了吧","zhe":"Daily Intelligence System: Don't Kill Me, Honey!","al":["郎君该喝药了"],"ch":"@dramadeewanahindi","du":7037,"vw":4800000,"tg":["Rebirth/Time","System/Power"],"ep":73,"ca":["陈外 Chen Wai","刘金妍 Liu Jinyan","泮李彤","凌嘉","李乐岐","张宸"],"cr":["陈解 Chen Jie (陈外)","苏云锦 Su Yunjin (刘金妍)","苏云睿 Su Yunrui (泮李彤)","系统 System (凌嘉)"],"p":"https://picture.ziyuans.top/upload/vod/20261127-1/103619954de63fe092.jpg","th":"https://i.ytimg.com/vi/L4nJaj1FeMc/hqdefault.jpg","ds":"Transmigrated To Famine Era, I Awaken System & Spoil Original Owner's 2 Wives Like Crazy!"},{"id":"Qz9hcbHP1Ng","t":"Martial Peak","zh":"武炼巅峰","zhe":"Martial Peak","al":[],"ch":"@dramadeewanahindi","du":7382,"vw":1800000,"tg":["System/Power"],"ep":70,"ca":["王珞嘉","李欣然","李汶轩","牛威","朱晏","陈杰","潘宝明","王瑞","李瑞","王伟"],"cr":["杨开 Yang Kai"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7623414069357202456.jpg","th":"https://i.ytimg.com/vi/Qz9hcbHP1Ng/hqdefault.jpg","ds":"A Martial Art Lost For Years, Suddenly Mastered By A Beggar!"},{"id":"IxRuV3PGEt0","t":"Invisible Bodyguard","zh":"隐身侍卫","zhe":"Invisible Bodyguard","al":[],"ch":"@dramadeewanahindi","du":9558,"vw":4000000,"tg":["CEO/Billionaire","System/Power"],"ep":80,"ca":["宣嘉橙","金鑫欣","王圣砚","吴双旭","仲晓鸥","倪楠","高君伟","林雨帆","杨烈","杨芳婷","黄哲","张鹏","张美丽","韩雲举","徐世鑫","姜潇峰","景程","洛琪","程昱博","张炫羽","林星"],"cr":["张易 Zhang Yi (宣嘉橙)","许嘉允 Xu Jiayun (金鑫欣)"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7616261652450642968.jpg","th":"https://i.ytimg.com/vi/IxRuV3PGEt0/hqdefault.jpg","ds":"Hunted CEO Begs a Beggar, Unexpectedly He's a God Of War Who Saves Her & She Gives Herself To Him!"},{"id":"VMsqGCFPoIE","t":"I Promise You a Lifetime, Just as at the Beginning","zh":"许你一世如初","zhe":"I Promise You a Lifetime, Just as at the Beginning","al":[],"ch":"@dramadeewanahindi","du":7516,"vw":906000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":71,"ca":["高曼尔 Gao Man'er","王峥睿 Wang Zhengrui","侯煦熙"],"cr":["安如初 An Ruchu","时域霆 Shi Yuting","时振轩 Shi Zhenxuan","夏初 Xia Chu"],"p":"https://allshorts.net/cover/yobnnbxs/i-promise-you-a-lifetime-just-as-at-the-beginning.jpg?v=1g1kpm4","th":"https://i.ytimg.com/vi/VMsqGCFPoIE/hqdefault.jpg","ds":"Forced to marry a cold CEO, she expected loneliness but he turned into an obsessed husband overnight"},{"id":"HftwClQ31cU","t":"You Are My Unforgettable Love","zh":"你是我的恋恋不忘","zhe":"You Are My Unforgettable Love","al":["你是我的念念不忘","我竟是影帝的白月光","顶流的缄默白月光","全网都在磕我和影帝cp","此生只为你"],"ch":"@dramadeewanahindi","du":8374,"vw":6200000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":82,"ca":["李柏言 Li Boyan","刘翎樱 (catalogue list; female-lead attribution conflict)","颜铭利","王洋","高璐"],"cr":["沈凉川 Shen Liangchuan (李柏言)","乔恋 Qiao Lian","乔玲思 Qiao Lingsi"],"p":"https://awscover.netshort.com/tos-vod-mya-v-da59d5a2040f5f77/coverG/test/1167827199_1080_14403%E6%AF%944.jpg~tplv-vod-cs:651:868.webp","th":"https://i.ytimg.com/vi/HftwClQ31cU/hqdefault.jpg","ds":"No One Knows The New Intern Is The CEO's Secret Wife. Bullies Panic As He Defends Her!"},{"id":"RelkqqEgWiI","t":"Prices Devalued, After I Traveled Back, I Carried My Whole Family to Success","zh":"物价贬值，我穿回来后带飞全家","zhe":"Prices Devalued, After I Traveled Back, I Carried My Whole Family to Success","al":["全球贬值，我穿回来后带飞全家 (novel)"],"ch":"@dramadeewanahindi","du":7320,"vw":2600000,"tg":["CEO/Billionaire","Rebirth/Time"],"ep":74,"ca":["金鑫欣 (lead/promoter listing; role not asserted)","贾馨雨","依一"],"cr":["沈慈 Shen Ci","黎霄 Li Xiao","沈梨 Shen Li","林璧绮 Lin Biqi (依一)"],"p":"https://allshorts.net/cover/zhiz3x0i/prices-devalued-after-i-traveled-back-i-carried-my-whole-family-to-success.jpg?v=g2cg99","th":"https://i.ytimg.com/vi/RelkqqEgWiI/hqdefault.jpg","ds":"Time-Traveling To Age 20, Her Meager Pension Deposit In The Bank Makes Her The Richest Alive!"},{"id":"LjImTW4jY3c","t":"Peerless Concubine's Son","zh":"无双庶子","zhe":"Peerless Concubine's Son","al":[],"ch":"@dramadeewanahindi","du":8096,"vw":372000,"tg":["CEO/Billionaire"],"ep":60,"ca":["陈外 Chen Wai","阮思瑶","纪忠庆","庄子瑶","何阳"],"cr":["李信 Li Xin","李淳 Li Chun","李慎 Li Shen","姬温 Ji Wen","钟小小 Zhong Xiaoxiao"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7511170529261259801.jpg","th":"https://i.ytimg.com/vi/LjImTW4jY3c/hqdefault.jpg","ds":"Poor Girl Accidentally Saves Dying Man, Shocked He's Crown Prince, Her Life Changes!"},{"id":"Q86KUWuwUEQ","t":"Northern King Mad Blade","zh":"北王狂刀","zhe":"Northern King Mad Blade","al":[],"ch":"@dramadeewanahindi","du":9350,"vw":230000,"tg":["Drama"],"ep":99,"ca":["李可乐 Li Kele","白野 Bai Ye","杨志刚","王小健","王鑫","高蕊","孟岳","李鹏涛"],"cr":["宁北 Ning Bei (李可乐)","苏清荷 Su Qinghe (白野)","宁辅国 Ning Fuguo","燕归山 (王鑫)","说书先生 (王小健)"],"p":"https://img.zongyimi.com/zongyimi/98b4a58f0dd9d23d08ad7aac2efa79b35ed0f772425883485cd2d286f2c63bfd.jpg","th":"https://i.ytimg.com/vi/Q86KUWuwUEQ/hqdefault.jpg","ds":"Hidden War God Drinks, Sees a Beautiful Owner Bullied by Thugs — Instantly Crushes Them All!"},{"id":"whp9IabsH54","t":"Wife, Protect Me!","zh":"娘子，护驾","zhe":"Wife, Protect Me!","al":["娘子，护驾！","我娘子天下无敌，你动我一下试试？","大夏明镜 (novel listing)"],"ch":"@dramadeewanahindi","du":7951,"vw":1600000,"tg":["Rebirth/Time","System/Power","Marriage/Romance"],"ep":78,"ca":["陈外 Chen Wai","刘柠熹 Liu Ningxi","韩凤儿","马路桥"],"cr":["李诺 Li Nuo (陈外)","宋佳人 Song Jiaren (刘柠熹)","李玄靖 Li Xuanjing","顾嫣然 Gu Yanran"],"p":"https://p3-novel.byteimg.com/novel-pic/275b1d224c09529cf4b606c581c248f1~tplv-shrink:640:0.image","th":"https://i.ytimg.com/vi/whp9IabsH54/hqdefault.jpg","ds":"Loser transmigrates as Magistrate, solves cases like a God via system & gets free wife!"},{"id":"h_l2TWISJKY","t":"Master Zhan, Miss Yun Suddenly Isn't Stupid Anymore","zh":"战爷，云小姐她忽然不傻了","zhe":"Master Zhan, Miss Yun Suddenly Isn't Stupid Anymore","al":["戰爺，您的傻妻不傻了 (DramaBox traditional)"],"ch":"@dramadeewanahindi","du":9368,"vw":1000000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":66,"ca":["王浩翔 Wang Haoxiang","吴佳璐 Wu Jialu","邹梓豪","时越","杨舒晴","张艳"],"cr":["陆战霆 Lu Zhanting (王浩翔)","云薇 Yun Wei (吴佳璐)","白文平 Bai Wenping","华莎莎 Hua Shasha"],"p":"https://abaeterno.services/covers/dramabox/42000003128.jpg","th":"https://i.ytimg.com/vi/h_l2TWISJKY/hqdefault.jpg","ds":"CEO Pretends to be Poor to Test City Wife, Unexpectedly She Doesn't Despise Him But Moves In!"},{"id":"J6jzE7HEA9Q","t":"Her Pregnant Belly Couldn't Be Hidden, and She Became the Cold King's Darling","zh":"孕肚藏不住，竟成冷王心尖宠","zhe":"Her Pregnant Belly Couldn't Be Hidden, and She Became the Cold King's Darling","al":["重生成残王心尖宠 (source novel)"],"ch":"@dramadeewanahindi","du":7456,"vw":2200000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":66,"ca":["田雨晴 (Tian Yuqing) as 慕容九","郭芷铭 (Guo Zhiming) as 君御炎","沙晓东 as 君昊泽","潘小雪","韩佳倪"],"cr":["慕容九","君御炎","慕容曼","君昊泽"],"p":"https://img.reelhunter.xyz/covers/72bcff94-04f3-4693-97b5-fde4392a622f.webp","th":"https://i.ytimg.com/vi/J6jzE7HEA9Q/hqdefault.jpg","ds":"Prince Refuses to Marry the Ugly Princess, But Regrets It When She Removes Her Mask!"},{"id":"Biw_zlZcpYc","t":"I'm Really Just a Veterinarian","zh":"我真的只是个兽医","zhe":"I'm Really Just a Veterinarian","al":[],"ch":"@dramadeewanahindi","du":7458,"vw":6500000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":64,"ca":["陈外 (Chen Wai) as 李洪文","赵菲 (Zhao Fei) as 张倩","唐宁","徐彬兵","左桐月"],"cr":["李洪文","张倩","苏军","赵辰"],"p":"https://zuodaizi.com/img/yy6/caixukunwoaini/leitingnid7564.jpg","th":"https://i.ytimg.com/vi/Biw_zlZcpYc/hqdefault.jpg","ds":"Dying Female CEO Promises Virginity To Her Savior, Entire Nation Fails Except A Beggar!"},{"id":"axcG12mdw5g","t":"Ruling Over All I See","zh":"万里江山入我怀","zhe":"Ruling Over All I See","al":["Transmigrated Hero: System & 3 Wives","Three Wives, One System, Infinite Power Ups","强制配婚？开局迎娶三位贵女！"],"ch":"@dramadeewanahindi","du":9244,"vw":3400000,"tg":["Rebirth/Time","System/Power"],"ep":74,"ca":["谢泽成 (Xie Zecheng)","刘金妍","王思齐","张欣源"],"cr":["孙坚 (Sun Jian)","周婉儿","楚倾城","顾紫剑"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7565831093694254104.jpg","th":"https://i.ytimg.com/vi/axcG12mdw5g/hqdefault.jpg","ds":"Transmigrated Guy gets 3 free wives, activates a system: more nightly battles, stronger!"},{"id":"UdY2SeP9uDM","t":"The Whole Family Reads the Cannon Fodder's Mind; the True Heiress Becomes the Family Darling","zh":"被全家炮灰读心，真千金作成团宠","zhe":"The Whole Family Reads the Cannon Fodder's Mind; the True Heiress Becomes the Family Darling","al":[],"ch":"@dramadeewanahindi","du":6731,"vw":818000,"tg":["CEO/Billionaire","System/Power","Family"],"ep":79,"ca":["曹妃妃 (Cao Feifei) as 姜南书","李启歌 (Li Qige) as 陆清衍","牛紫阳 as 姜亦森","南枝 as 姜母"],"cr":["姜南书","陆清衍","苏冉"],"p":"https://p3-novel.byteimg.com/novel-pic/ff821773052e574f0dbc81fe48d7bb68~tplv-shrink:640:0.image","th":"https://i.ytimg.com/vi/UdY2SeP9uDM/hqdefault.jpg","ds":"Her Inner Thoughts Were Heard by the Rich Family… Once Hated, Now Everyone Fights to Love Her!"},{"id":"gKwoKrOemIw","t":"When the Rose Loses Her Voice, Master Fu Kneels to Coax Her","zh":"玫瑰失声时，傅爷跪地哄","zhe":"When the Rose Loses Her Voice, Master Fu Kneels to Coax Her","al":["傅先生的失语娇妻","失声玫瑰"],"ch":"@dramadeewanahindi","du":7387,"vw":830000,"tg":["Revenge","Marriage/Romance"],"ep":70,"ca":["詹妮 (Zhan Ni) as 乔望舒","于济玮 (Yu Jiwei) as 傅时修","苏子淇","贾梓骞"],"cr":["乔望舒","周淮南","傅时修"],"p":"https://p3-reading-sign.fqnovelpic.com/novel-pic/b638c6c27ad702059f51520f600ab3a1~tplv-81nmtwyey9-superreso-aifit:1200:0.image?lk3s=253f70db&x-expires=1802378719&x-signature=7Aa%2FQGkNHSljj%2BPYbnOvPn2SQ%2BQ%3D","th":"https://i.ytimg.com/vi/gKwoKrOemIw/hqdefault.jpg","ds":"Husband beds mistress in front of wife, unaware her weakness hides a revenge plan!"},{"id":"akBNBKq_-G4","t":"This Bodyguard Is Too Invincible","zh":"这个保镖太无敌了","zhe":"This Bodyguard Is Too Invincible","al":[],"ch":"@dramadeewanahindi","du":7534,"vw":1800000,"tg":["CEO/Billionaire"],"ep":77,"ca":["宣嘉橙 (Xuan Jiacheng) as 林霜","金鑫欣 (Jin Xinxin) as 苏晚乔","高君伟"],"cr":["林霜","苏晚乔"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7535003579040418878.jpg","th":"https://i.ytimg.com/vi/akBNBKq_-G4/hqdefault.jpg","ds":"Beggar saves a CEO from kidnappers, She not only hires him as a Bodyguard but also marries him!"},{"id":"TePQcbksrCY","t":"The World Gave Me You","zh":"世界赠我以你","zhe":"The World Gave Me You","al":["抱歉我拿的是女主剧本"],"ch":"@dramadeewanahindi","du":8293,"vw":1500000,"tg":["CEO/Billionaire","Revenge"],"ep":64,"ca":["马乐婕 (Ma Lejie) as 唐宁","程澄 (Cheng Cheng) as 墨霆","张天成 as 韩宇凡"],"cr":["唐宁","墨霆","韩宇凡","霍雨柔"],"p":"https://img.zongyimi.com/zongyimi/7c28a49a591b196b1df49f3e97b391471728d7189f638dad20436dd458ccb02d.jpg","th":"https://i.ytimg.com/vi/TePQcbksrCY/hqdefault.jpg","ds":"Betrayed, She Contract Marries a Random Stranger, Unaware He's a CEO Who Loved Her For 3 Years!"},{"id":"iefXObt2euY","t":"Sister-in-Law, I'm Really Not a Fool Anymore","zh":"嫂子：我真不是傻子了","zhe":"Sister-in-Law, I'm Really Not a Fool Anymore","al":["嫂子我真不是傻子了","From Fool to Full Power (ReelShort)"],"ch":"@dramadeewanahindi","du":5967,"vw":553000,"tg":["CEO/Billionaire","System/Power","Family","Marriage/Romance"],"ep":58,"ca":["李云鹏 (Li Yunpeng) as 叶凡"],"cr":["叶凡","轩雨妃","苏依雪"],"p":"https://allshorts.net/cover/a5sp5f5w/sister-in-law-im-really-not-a-fool-anymore.jpg?v=1g4pqof","th":"https://i.ytimg.com/vi/iefXObt2euY/hqdefault.jpg","ds":"Fool was mocked by everyone, turns out to be God of War! even 7 CEO Sisters-in-Law want to marry him"},{"id":"Mm_Zw2z_OCM","t":"After Leaving Home, I Take My Daughter to Rise Like a Phoenix","zh":"离家后我带着女儿涅槃重生","zhe":"After Leaving Home, I Take My Daughter to Rise Like a Phoenix","al":["携女启程，重启人生"],"ch":"@dramadeewanahindi","du":6732,"vw":3100000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":64,"ca":["詹妮 (Zhan Ni) as 秦江南","邱柏皓 (Qiu Baihao) as 赵宁生"],"cr":["秦江南","赵宁生","李玉成","秦雨薇"],"p":"https://allshorts.net/cover/n7n0z3do/after-leaving-home-i-take-my-daughter-to-rise-like-a-phoenix.jpg?v=o6qpvw","th":"https://i.ytimg.com/vi/Mm_Zw2z_OCM/hqdefault.jpg","ds":"Kicked Out by Fiancé in Heavy Rain, Unexpectedly She Ends Up Marrying a CEO!"},{"id":"2XzW37f_iMM","t":"1980s Sweet Wife, Bright as the Wilds","zh":"八零甜妻灿若明野","zhe":"1980s Sweet Wife, Bright as the Wilds","al":[],"ch":"@dramadeewanahindi","du":8167,"vw":13000000,"tg":["CEO/Billionaire","Revenge"],"ep":80,"ca":["陈思予 (Chen Siyu) as 许灿","周凌丰 (Zhou Lingfeng) as 宋明野","芶中彬 as 梁鹏飞","梅莉那 as 贾红玉"],"cr":["许灿","宋明野","梁鹏飞"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7559858507445455897.jpg","th":"https://i.ytimg.com/vi/2XzW37f_iMM/hqdefault.jpg","ds":"Betrayed, Girl marries random poor man, but turns out he's a billionaire who spoils her like crazy!"},{"id":"QvJ15e13Qus","t":"The Empress Is My Black Moonlight","zh":"皇后是朕的黑月光","zhe":"The Empress Is My Black Moonlight","al":[],"ch":"@dramadeewanahindi","du":6665,"vw":6400000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":61,"ca":["张雅卓 (Zhang Yazhuo) as 顾云黛","易柏辰 (Yi Baichen) as 赵元璟"],"cr":["顾云黛","赵元璟","林凤仪","陈侧妃"],"p":"https://5dmj.com/image/Lzc1MjU2ODU0NzU4Mzk4MzkyNTYvZTA4LndlYnA%3D.webp","th":"https://i.ytimg.com/vi/QvJ15e13Qus/hqdefault.jpg","ds":"Girl’s Virginity Was Taken in Abandoned House! 5 Years Later, He Becomes Emperor & Recognizes Her…"},{"id":"mg_lNQqanxg","t":"I Can See the Countdown","zh":"我能看见倒计时","zhe":"I Can See the Countdown","al":[],"ch":"@dramadeewanahindi","du":8345,"vw":16000000,"tg":["CEO/Billionaire","System/Power"],"ep":68,"ca":["龚小钧","谭骁燃"],"cr":["苏辰","萧婉儿","杨珊珊","陈龙","孙秀梅"],"p":"https://allshorts.net/cover/wwftp5me/i-can-see-the-countdown.jpg?v=1miqtao","th":"https://i.ytimg.com/vi/mg_lNQqanxg/hqdefault.jpg","ds":"Hit by CEO, Delivery Boy Unlocks Divine Eye & Becomes Billionaire Appraising Antiques!"},{"id":"Obhzd87cXGY","t":"My Wife Is Not Right / Something's Wrong with My Wife","zh":"我家娘子，不对劲","zhe":"My Wife Is Not Right / Something's Wrong with My Wife","al":["我家娘子不对劲"],"ch":"@dramadeewanahindi","du":11673,"vw":2000000,"tg":["Rebirth/Time"],"ep":88,"ca":["陈外 (Chen Wai) as 洛青舟","鲁芳岐 (Lu Fangqi) as 秦蒹葭","苏漌锦","田婷婷","谭义然"],"cr":["洛青舟","秦蒹葭","秦家二小姐"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7530467355571276862.jpg","th":"https://i.ytimg.com/vi/Obhzd87cXGY/hqdefault.jpg","ds":"PhD Time-Travels into a Useless Man, Uses Literary Genius to Gain Power & Beauties!"},{"id":"qVE6-YRhB9w","t":"The Whole Family Is Sent to the Cold Palace; Hearing the Child's Inner Voice Reverses Fate","zh":"全家打入冷宫，听崽心声后逆天改命","zhe":"The Whole Family Is Sent to the Cold Palace; Hearing the Child's Inner Voice Reverses Fate","al":[],"ch":"@dramadeewanahindi","du":6622,"vw":999000,"tg":["CEO/Billionaire","Rebirth/Time","System/Power"],"ep":61,"ca":["刘彦伶 (Liu Yanling) as 楚夭夭"],"cr":["楚夭夭"],"p":"https://img3.doubanio.com/view/photo/m_ratio_poster/public/p2923832672.jpg","th":"https://i.ytimg.com/vi/qVE6-YRhB9w/hqdefault.jpg","ds":"She Transmigrated Into a Hated Princess! But Her Thoughts can Expose Corrupt Officials"},{"id":"EIWB7diJ5dk","t":"Professor Zhou, Let's Get Married","zh":"周教授，我们结婚吧","zhe":"Professor Zhou, Let's Get Married","al":["小娇妻眼一红，禁欲教授揽腰哄 (source novel)"],"ch":"@milktoffeedrama","du":11002,"vw":5900,"tg":["Marriage/Romance","Drama"],"ep":82,"ca":["龚芳妮 (Gong Fangni) as 辛知遥","卡戎 (Ka Rong) as 周霁","张环","靳霏雨"],"cr":["辛知遥","周霁","余确"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7517897205076741182.jpg","th":"https://i.ytimg.com/vi/EIWB7diJ5dk/hqdefault.jpg","ds":"Impotent Professor never showed interest in women, until an 18-year-old student broke his rules!"},{"id":"UeGWVVhzH4c","t":"Mrs. Chi's Glamorous Transformation","zh":"迟太太的华丽转身","zhe":"Mrs. Chi's Glamorous Transformation","al":["子贵母荣被冷面老板全家宠上天","冷面老板狂宠我"],"ch":"@milktoffeedrama","du":9778,"vw":544000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":80,"ca":[],"cr":["Rong Yan / 容嫣","Chi Jingyuan / 迟景渊","Shen Yan / 沈宴","Shen Mingzhu / 沈明珠"],"p":"https://allshorts.net/cover/y6d68zzh/mrs-chis-glamorous-transformation.jpg?v=b7fjcg","th":"https://i.ytimg.com/vi/UeGWVVhzH4c/hqdefault.jpg","ds":"One Night With a Cold CEO Left Her Pregnant—He Married Her by Contract, Then Fell First!"},{"id":"WO5oQrpkziY","t":"My Secret Billionaire Husband","zh":"隐婚娇妻有点甜","zhe":"My Secret Billionaire Husband","al":["隐婚天价老公","Secretly Married to a Billionaire Husband"],"ch":"@milktoffeedrama","du":9408,"vw":3200000,"tg":["CEO/Billionaire","Farmer/Rural","Marriage/Romance"],"ep":57,"ca":["张若辰 (Zhang Ruochen) as 姜甜","王博 (Wang Bo) as 沈锦时","乔馨莹 as 陈琳琳","陈晓东 as 宋天成","程彪 as 谭庭","赵淑群 as 城主夫人","赵永见 as 黄迅"],"cr":["姜甜 (Jiang Tian)","沈锦时 (Shen Jinshi)","何楚月 (He Chuyue)"],"p":"https://wizdrama.com/cdn/posters/en-my-secret-billionaire-husband/poster.webp","th":"https://i.ytimg.com/vi/WO5oQrpkziY/hqdefault.jpg","ds":"Cold CEO Forced by Grandpa to Marry a Rural Girl, Unexpectedly Gets Obsessed at First Sight!"},{"id":"DDtP6cZ7hUY","t":"After Transmigrating, I Became the Villain's Biological Mother","zh":"穿越后我成了反派亲妈","zhe":"After Transmigrating, I Became the Villain's Biological Mother","al":[],"ch":"@milktoffeedrama","du":9239,"vw":589000,"tg":["CEO/Billionaire","Rebirth/Time","Marriage/Romance"],"ep":80,"ca":[],"cr":["Fang Li / 方黎","Jiang Tang / 江棠","Mu Yanzhi / 沐言知","Mu Tingzhou / 沐庭州"],"p":"https://allshorts.net/cover/rfa1n2oy/after-transmigrating-i-became-the-villains-biological-mother.jpg?v=i4i33x","th":"https://i.ytimg.com/vi/DDtP6cZ7hUY/hqdefault.jpg","ds":"Transmigrated as the Villainess, I Tried to Give CEO Back to the Heroine, but He’s Obsessed with Me!"},{"id":"VZ-WqKM5EdU","t":"Meeting a Soft-Hearted God","zh":"遇见心软的神","zhe":"Meeting a Soft-Hearted God","al":["My Secret Rose","Meeting the Soft-Hearted God","You Chong","Temptation","甜溺！京圈大佬诱宠温软小仙女","诱宠"],"ch":"@ceodramahinditv","du":9617,"vw":162000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":91,"ca":["杨殊予 (Yang Shuyu) as Jiang Wansheng","王皓祯 (Wang Haozhen) as Qin Mo"],"cr":["Jiang Wansheng / 江挽声","Qin Mo / 秦谟"],"p":"https://i.mydramalist.com/YYleEo_4c.jpg?v=1","th":"https://i.ytimg.com/vi/VZ-WqKM5EdU/hqdefault.jpg","ds":"CEO never touches any woman! Until an 18-year-old girl broke his rules! addicted every night!"},{"id":"0MpBLemvfjc","t":"Poor Couple Adopts a Girl From the Trash! Years Later, She Repays Them With Billions—So Touching!","zh":"星星知我心","zhe":"","al":["星落誰家","新版：星星知我心"],"ch":"@ccaphindi","du":7865,"vw":1200000,"tg":["Drama"],"ep":80,"ca":[],"cr":["陆星儿 Lu Xing'er","沈月白 Shen Yuebai (mother)","陆子恒 Lu Ziheng (brother)","胡小雅/胡小秋 Hu Xiaoya/Xiaoqiu (adoptive name, listing variants)","胡自强 Hu Ziqiang (adoptive father)"],"p":"https://assets.stardusttv.cc/uploadfile/20250930/831552687498973184.jpg?x-oss-process=image%2Fresize%2Cm_fill%2Cw_576%2Ch_768%2Fformat%2Cwebp%2Fquality%2Cq_100","th":"https://i.ytimg.com/vi/0MpBLemvfjc/hqdefault.jpg","ds":""},{"id":"ENJsYgQalyo","t":"The Startled Swan Glides Over the Fields","zh":"惊鸿掠野","zhe":"The Startled Swan Glides Over the Fields","al":["从精神病院回来的大小姐，打人超疼"],"ch":"@ccaphindi","du":6453,"vw":2500000,"tg":["Drama"],"ep":62,"ca":["王小亿","蓝博","金星颖","程彪","王楚贤"],"cr":["陆惊棠 Lu Jingtang","盛昭野 Sheng Zhaoye","陆临嫣 Lu Linyan","陆云川 Lu Yunchuan","周云柔 Zhou Yunrou"],"p":"https://image.tmdb.org/t/p/original/us9TX0V0k2BShNHwHqtY5d5fSeW.jpg","th":"https://i.ytimg.com/vi/ENJsYgQalyo/hqdefault.jpg","ds":"Everyone think the naive, weak girl is easy to bully, not knowing she’s the world’s top assassin!"},{"id":"5l5ViMg4GXo","t":"Chubby Girl Set Up To Sleep With Old Man, Thought She Was Ruined—Turns Out He's CEO & Spoils Her!","zh":"","zhe":"","al":[],"ch":"@milktoffeedrama","du":8330,"vw":4800000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":0,"ca":[],"cr":[],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7622907426886405182.jpg","th":"https://i.ytimg.com/vi/5l5ViMg4GXo/hqdefault.jpg","ds":""},{"id":"0RKfFc38BzA","t":"Husband Humiliates & Divorces His Cleaner Wife. Little Did He Know She's Actually A Billionaire","zh":"","zhe":"","al":[],"ch":"@ccaphindi","du":3746,"vw":450000,"tg":["CEO/Billionaire","Family"],"ep":0,"ca":[],"cr":[],"p":"https://52sofa.vip/home/detail/6d866d880896c4ff/e525fffc0af51ad8b5bedc063d01de8b#inline-image-27e6aeb2df66703f.jpg","th":"https://i.ytimg.com/vi/0RKfFc38BzA/hqdefault.jpg","ds":""},{"id":"RS_M66trbeQ","t":"Super-Rich Mom Dresses Poor to Attend Son's Wedding, Unexpectedly Despised & Kicked Out By In-Laws!","zh":"大婚当日，卖桃养母震翻全场","zhe":"","al":[],"ch":"@ccaphindi","du":5142,"vw":760000,"tg":["Drama"],"ep":0,"ca":[],"cr":[],"p":"https://drama-feed.com/img/9c6f257a907d6023.webp","th":"https://i.ytimg.com/vi/RS_M66trbeQ/hqdefault.jpg","ds":""},{"id":"j2g4vLyncjo","t":"Poor Student Forced to Be CEO's Cure, Unexpectedly Pregnant with Twins!","zh":"","zhe":"","al":[],"ch":"@ccaphindi","du":7777,"vw":15000000,"tg":["CEO/Billionaire"],"ep":0,"ca":[],"cr":[],"p":"https://gimg0.baidu.com/gimg/app=2001&n=0&g=0n&src=img.duanjubaike.net/duanju/7485305076190284862.jpg","th":"https://i.ytimg.com/vi/j2g4vLyncjo/hqdefault.jpg","ds":""},{"id":"bkep773Y2Vs","t":"CEO thought he had married a poor girl. Little did he know, she was the world's richest woman!","zh":"小祖宗她芳心纵火","zhe":"","al":[],"ch":"@ccaphindi","du":6356,"vw":2700000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":0,"ca":[],"cr":[],"p":"https://picture.ziyuans.top/upload/vod/20260926-1/12543605c57dae7c5e.jpg","th":"https://i.ytimg.com/vi/bkep773Y2Vs/hqdefault.jpg","ds":""},{"id":"0_IlpcLp2hc","t":"After the divorce, his wife got pregnant. Seeing the CEO cherish her, he regretted it","zh":"","zhe":"","al":[],"ch":"@ccaphindi","du":7546,"vw":1700000,"tg":["CEO/Billionaire","Family"],"ep":0,"ca":[],"cr":[],"p":"","th":"https://i.ytimg.com/vi/0_IlpcLp2hc/hqdefault.jpg","ds":""},{"id":"JXF8NpVcGQk","t":"Married for 7 years, the first time they met was in bed! After that night CEO became addicted to her","zh":"婚不由己","zhe":"","al":[],"ch":"@ccaphindi","du":9343,"vw":927000,"tg":["CEO/Billionaire","Rebirth/Time","Marriage/Romance"],"ep":0,"ca":[],"cr":[],"p":"https://cdn.duanjubaike.org/cover/2025/11/5z0TYC8r4aHarWSkl3cKiD8vskq22bdiufZhlEIW.jpg","th":"https://i.ytimg.com/vi/JXF8NpVcGQk/hqdefault.jpg","ds":""},{"id":"BBxmsnruHNM","t":"To Test His Future Son-in-law, Billionaire Pretended to Be a Junk Collector and then..","zh":"真龙藏身","zhe":"","al":[],"ch":"@ccaphindi","du":6819,"vw":4400000,"tg":["CEO/Billionaire"],"ep":0,"ca":[],"cr":[],"p":"https://img.zongyimi.com/zongyimi/91804149a51cdf7206dc3639f7af10937eb22778a74a049442563aa8f2d91cca.jpg","th":"https://i.ytimg.com/vi/BBxmsnruHNM/hqdefault.jpg","ds":""},{"id":"ZeL6rGVappk","t":"Poor guy picked up an abandoned girl, unexpectedly she was the Lucky Koi Angel! changed his life!","zh":"天降好运，锦鲤赐福","zhe":"","al":[],"ch":"@ccaphindi","du":5379,"vw":2200000,"tg":["Drama"],"ep":0,"ca":[],"cr":[],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7505993846593965118.jpg","th":"https://i.ytimg.com/vi/ZeL6rGVappk/hqdefault.jpg","ds":""},{"id":"gIwmNhbHIBs","t":"Billionaire wife pretended to a poor mechanic for 3 years to test her husband 💗 Cdrama","zh":"闪婚总裁夫人马甲又爆了","zhe":"","al":[],"ch":"@ccaphindi","du":4652,"vw":4400000,"tg":["CEO/Billionaire","Family"],"ep":0,"ca":[],"cr":[],"p":"https://img15.xpmu38.com/short/zh-cn/Kuai_shanhunzcfrmjybc/Kuai_shanhunzcfrmjybc.webp","th":"https://i.ytimg.com/vi/gIwmNhbHIBs/hqdefault.jpg","ds":""},{"id":"NXWfyKgVsxI","t":"Girl was despised by husband as poor street Vendor, 8 CEO bros appeared to protect her","zh":"天降后妈，还有八个哥哥","zhe":"","al":[],"ch":"@ccaphindi","du":6483,"vw":5000000,"tg":["CEO/Billionaire","Farmer/Rural","Family"],"ep":0,"ca":[],"cr":[],"p":"https://img.zongyimi.com/zongyimi/0101a4a6518971d04873edcd93c1079e1fdd28808c09633746eecf1886f717bb.jpg","th":"https://i.ytimg.com/vi/NXWfyKgVsxI/hqdefault.jpg","ds":""},{"id":"lOyDM_8I8lI","t":"Sexy CEO Gives Virginity To Lucky Fool On Island: He Suddenly Awakens The God Of War Power!","zh":"","zhe":"","al":[],"ch":"@dramakasansar","du":5645,"vw":67000,"tg":["CEO/Billionaire","System/Power"],"ep":0,"ca":[],"cr":[],"p":"https://picture.ziyuans.top/upload/vod/20261206-1/0101099026a7c62746.jpg","th":"https://i.ytimg.com/vi/lOyDM_8I8lI/hqdefault.jpg","ds":""},{"id":"7X3Rx57Q7T8","t":"A 19-Year-Old Girl Gets Pregnant With a Cold CEO’s Overnight—Now He Treats Her Like a Princess!","zh":"余生偏宠小甜妻","zhe":"","al":[],"ch":"@dramakasansar","du":7700,"vw":259000,"tg":["CEO/Billionaire"],"ep":0,"ca":[],"cr":[],"p":"https://img.haixingduanju.com/uploads/duanju/7485305076190284862.jpg?x-oss-process=style/thumb","th":"https://i.ytimg.com/vi/7X3Rx57Q7T8/hqdefault.jpg","ds":""},{"id":"2gRddHaiGcM","t":"Forced to Marry a Disabled CEO, One Kiss Won His Heart—Now He Obeys Her and Spoils Her!","zh":"那年的情书","zhe":"","al":[],"ch":"@dramakasansar","du":9644,"vw":366000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":0,"ca":[],"cr":[],"p":"https://img.zongyimi.com/zongyimi/b15ac5a03f5013df36bfdbd2acf9c71f812aa645d77d396bcd3bdbf913892ee4.png","th":"https://i.ytimg.com/vi/2gRddHaiGcM/hqdefault.jpg","ds":""},{"id":"d1ipkkIkbhE","t":"CEO Rejected 99 Heiresses—But Chose the Poor Girl as His Wife! unaware she's the richest woman!","zh":"","zhe":"","al":[],"ch":"@dramakasansar","du":6213,"vw":176000,"tg":["CEO/Billionaire","Family"],"ep":0,"ca":[],"cr":[],"p":"https://gimg0.baidu.com/gimg/app=2001&n=0&g=0n&src=img.duanjubaike.net/duanju/7460730837206584345.jpg","th":"https://i.ytimg.com/vi/d1ipkkIkbhE/hqdefault.jpg","ds":""},{"id":"_kNYkNJTyJ0","t":"Poor Single Mom Is Kicked Out by Her Cruel Family, But a Powerful CEO Takes Her Home and Spoils Her!","zh":"","zhe":"","al":[],"ch":"@dramakasansar","du":6318,"vw":1900000,"tg":["CEO/Billionaire","Family"],"ep":0,"ca":[],"cr":[],"p":"","th":"https://i.ytimg.com/vi/_kNYkNJTyJ0/hqdefault.jpg","ds":""},{"id":"z4IPBqq4R8c","t":"Poor girl was forced to marry a cold CEO, Unaware after one night, CEO became addicted to her!","zh":"","zhe":"","al":[],"ch":"@dramakasansar","du":8113,"vw":901000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":0,"ca":[],"cr":[],"p":"https://cdn.duanjubaike.org/cover/2025/10/n5WINtMNuTQ7lNOFgX1lC3fMJ9lJrrGSvCCA1Q2z.jpg?width=400","th":"https://i.ytimg.com/vi/z4IPBqq4R8c/hqdefault.jpg","ds":""},{"id":"KEY2jn_BLhU","t":"Poor Street Vendor Is Bullied & Kicked Out by Husband—Unaware She Has 3 CEO Brothers Protecting Her!","zh":"我爸带我过上豪门生活","zhe":"","al":[],"ch":"@dramakasansar","du":6483,"vw":1400000,"tg":["CEO/Billionaire","Farmer/Rural","Family"],"ep":0,"ca":[],"cr":[],"p":"https://directdrama.com/img/covers/06ea49663329622d/720.webp","th":"https://i.ytimg.com/vi/KEY2jn_BLhU/hqdefault.jpg","ds":""},{"id":"P-tiUN2-AXE","t":"Forced to marry a boss mafia, she expected loneliness, but he spoiled and protected her endlessly!","zh":"","zhe":"","al":[],"ch":"@dramakasansar","du":6264,"vw":384000,"tg":["Marriage/Romance"],"ep":0,"ca":[],"cr":[],"p":"","th":"https://i.ytimg.com/vi/P-tiUN2-AXE/hqdefault.jpg","ds":""},{"id":"X3Osv6pxMKs","t":"CEO gave a poor girl a bowl of noodles; 17 Years Later She Returns As A Billionaire To Repay Him!","zh":"","zhe":"","al":[],"ch":"@dramakasansar","du":6531,"vw":2100000,"tg":["CEO/Billionaire"],"ep":0,"ca":[],"cr":[],"p":"https://img.zongyimi.com/zongyimi/83b8f61caadae468f8dfd17e5bedf90d011837de449da58d5ed8b0ac12c35ac8.jpg","th":"https://i.ytimg.com/vi/X3Osv6pxMKs/hqdefault.jpg","ds":""},{"id":"14l22lN8wTk","t":"To Test His Long-Lost Daughter, A Billionaire Father Pretends To Be A Poor Beggar, And Then...","zh":"龙父犬女","zhe":"","al":[],"ch":"@dramakasansar","du":6819,"vw":204000,"tg":["CEO/Billionaire","Family"],"ep":0,"ca":[],"cr":[],"p":"https://img.zongyimi.com/zongyimi/91804149a51cdf7206dc3639f7af10937eb22778a74a049442563aa8f2d91cca.jpg","th":"https://i.ytimg.com/vi/14l22lN8wTk/hqdefault.jpg","ds":""},{"id":"ceEmzDAMkHo","t":"Beggar Saves a Female CEO from Gang—She Hires Him as Her Bodyguard and Wants to Marry Him!","zh":"高贵的她","zhe":"","al":[],"ch":"@dramakasansar","du":3815,"vw":103000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":0,"ca":[],"cr":[],"p":"https://img.zongyimi.com/zongyimi/09ec3a929c8a0fa063688e1ecc1a0dcad90eda0db8cebc3406f5173964f076dc.jpg","th":"https://i.ytimg.com/vi/ceEmzDAMkHo/hqdefault.jpg","ds":""},{"id":"w8fn2Xsn3fc","t":"CEO Didn’t Know the Abandoned Girl He Took In Was the God of Wealth; She Made Him $10M in 3 Seconds!","zh":"","zhe":"","al":[],"ch":"@dramakasansar","du":5434,"vw":137000,"tg":["CEO/Billionaire"],"ep":0,"ca":[],"cr":[],"p":"https://thwztchapter.dramaboxdb.com/data/cppartner/4x1/41x0/410x0/41000116469/41000116469.jpg@w=360&h=640","th":"https://i.ytimg.com/vi/w8fn2Xsn3fc/hqdefault.jpg","ds":""},{"id":"yq-XS-KxDKY","t":"Grandpa Forces CEO To Marry: Thinks He'll Resist, Unexpectedly Obsessed At First Sight","zh":"傅少追妻，追到自己的恩人","zhe":"","al":[],"ch":"@dramadeewanahindi","du":7223,"vw":919000,"tg":["CEO/Billionaire","Family","Marriage/Romance"],"ep":0,"ca":[],"cr":[],"p":"https://cover.netshort.com/tos-vod-mya-v-da59d5a2040f5f77/imageG/production/2099672460413337602/1789543743412-8477961860381834-3比4jpg~tplv-vod-noop.image","th":"https://i.ytimg.com/vi/yq-XS-KxDKY/hqdefault.jpg","ds":""},{"id":"UOqTRasxpwQ","t":"This Lowly Woodcutter Turns Out to Be a Shaolin Master with Supreme Martial Arts!","zh":"","zhe":"","al":[],"ch":"@dramadeewanahindi","du":7976,"vw":3100000,"tg":["System/Power","Farmer/Rural"],"ep":0,"ca":[],"cr":[],"p":"","th":"https://i.ytimg.com/vi/UOqTRasxpwQ/hqdefault.jpg","ds":""},{"id":"D_gbVcvYeSw","t":"Reborn in the 80s as a stepmother, disciplines 4 ungrateful kids & Becomes a Billionaire!","zh":"重生后，霸道后妈带飞全家","zhe":"","al":[],"ch":"@milktoffeedrama","du":7988,"vw":290000,"tg":["CEO/Billionaire","Rebirth/Time","Family"],"ep":0,"ca":[],"cr":[],"p":"https://img.zongyimi.com/zongyimi/89a763246ae65e3ed8dbeed238a008c1bb0c7482a4f9731816d859fcc2dc9d88.jpg","th":"https://i.ytimg.com/vi/D_gbVcvYeSw/hqdefault.jpg","ds":""},{"id":"VE4xiA7l6uA","t":"Parents Jailed Female War God for 6 Years Over Adopted Daughter—Out Of Prison, She Makes Them Pay!","zh":"穿书九次，女配觉醒在线打脸","zhe":"","al":[],"ch":"@milktoffeedrama","du":7360,"vw":303000,"tg":["Revenge","Family","System/Power"],"ep":0,"ca":[],"cr":[],"p":"https://picture.ziyuans.top/upload/vod/20261127-1/0640095dd526282e6c.jpg","th":"https://i.ytimg.com/vi/VE4xiA7l6uA/hqdefault.jpg","ds":""},{"id":"4JkEEMldx2Q","t":"Buried Alive by Her Adoptive Sister, She Survived—Now She’s Back to Destroy Every Enemy!","zh":"重生之全能大佬","zhe":"","al":[],"ch":"@milktoffeedrama","du":8279,"vw":569000,"tg":["Revenge","Family"],"ep":0,"ca":[],"cr":[],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7625944397686770750.jpg","th":"https://i.ytimg.com/vi/4JkEEMldx2Q/hqdefault.jpg","ds":""},{"id":"9K7TluWTlNM","t":"Betrayed, I Crush Arrogant Mistress & Return to Inherit Billion Empire, Now Ex-Husband Regrets!","zh":"","zhe":"","al":[],"ch":"@milktoffeedrama","du":6588,"vw":880000,"tg":["CEO/Billionaire","Revenge","Family"],"ep":0,"ca":[],"cr":[],"p":"https://dramaspot.app/img/hh9mpg.jpg?w=360","th":"https://i.ytimg.com/vi/9K7TluWTlNM/hqdefault.jpg","ds":""},{"id":"A_7BA_zs_b0","t":"Rural Girl Saves an Injured Man, but She Doesn't Expect That He's a Billionaire, Her Life Changes!","zh":"旧时光里槐花香","zhe":"","al":[],"ch":"@milktoffeedrama","du":8720,"vw":3600000,"tg":["CEO/Billionaire","Farmer/Rural"],"ep":0,"ca":[],"cr":[],"p":"https://img.zongyimi.com/zongyimi/3bfafeedb496bedb7291825af8f6a56bb07094d4e37c8f1c33570f525fc8229a.jpg","th":"https://i.ytimg.com/vi/A_7BA_zs_b0/hqdefault.jpg","ds":""},{"id":"6buy_6YtRPM","t":"Bullied Rural Girl Makes One Call, 3 Mafia Kings Arrive: “Who Dares Touch Our Master!”","zh":"别惹真千金，她会反狙","zhe":"","al":[],"ch":"@milktoffeedrama","du":7591,"vw":1100000,"tg":["Farmer/Rural","System/Power"],"ep":0,"ca":[],"cr":[],"p":"https://img.zongyimi.com/zongyimi/315017580e6e02ac4da3528190ab6b99fbbcd4cba99bc0978f9c260c9e0e6158.jpg","th":"https://i.ytimg.com/vi/6buy_6YtRPM/hqdefault.jpg","ds":""},{"id":"xqtSPlIC1nc","t":"Girl Sat At Wrong Blind Date Table, So Accidentally Married A Billionaire CEO!","zh":"不婚指控","zhe":"","al":[],"ch":"@milktoffeedrama","du":9206,"vw":2200000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":0,"ca":[],"cr":[],"p":"https://img.zongyimi.com/zongyimi/f741462b07eeaec68df936dea2a9c26f2f9e9e1b73f55234a824377920b5a38f.jpg","th":"https://i.ytimg.com/vi/xqtSPlIC1nc/hqdefault.jpg","ds":""},{"id":"sTXLbniRex4","t":"Cold CEO Recruits 1/1000 Secretary; Whole City Fails, Only She Passes, Instantly Marries","zh":"他才是高枝","zhe":"","al":[],"ch":"@milktoffeedrama","du":8338,"vw":3600000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":0,"ca":[],"cr":[],"p":"https://img.zongyimi.com/zongyimi/460efa1698d23714916f5277e025318b8eaab90c1f3eb5a4c00255a6d277bf21.jpg","th":"https://i.ytimg.com/vi/sTXLbniRex4/hqdefault.jpg","ds":""},{"id":"JEvH_MEGY8k","t":"Weak Girl Sold to Mafia by Father, Unexpectedly Saved by Powerful CEO Who Helps Her Get Revenge!","zh":"别惹真千金，她是满级异能大佬","zhe":"","al":[],"ch":"@milktoffeedrama","du":7564,"vw":3800000,"tg":["CEO/Billionaire","Revenge","Family"],"ep":0,"ca":[],"cr":[],"p":"https://img.zongyimi.com/zongyimi/042e1bfda9eaeb7ab4d1c56685e9070d81def7757377a63a33f5abec3b2b13aa.jpg","th":"https://i.ytimg.com/vi/JEvH_MEGY8k/hqdefault.jpg","ds":""},{"id":"znU-McKzN-M","t":"Poor Son-in-Law Kicked Out by In-Laws Turns Out to Be the Secret Billionaire They Cling To!","zh":"超级狂婿归来","zhe":"","al":[],"ch":"@ceodramahinditv","du":9649,"vw":657000,"tg":["CEO/Billionaire","Family"],"ep":0,"ca":[],"cr":[],"p":"https://p3-reading-sign.fqnovelpic.com/novel-pic/c90ae7f8b075c553882927306655d625~tplv-81nmtwyey9-superreso-aifit:1200:0.image?lk3s=253f70db&x-expires=1802384885&x-signature=YN6ScNytr1HeKaXIHp%2BeShXEBxA%3D","th":"https://i.ytimg.com/vi/znU-McKzN-M/hqdefault.jpg","ds":""},{"id":"5pMxHqHJf1g","t":"Meeting You, Meeting the Light","zh":"遇见你遇见光","zhe":"Meeting You, Meeting the Light","al":["相遇是最美的光","朔风有解意 (same characters listing)"],"ch":"@ccaphindi","du":5484,"vw":6000000,"tg":["CEO/Billionaire","System/Power"],"ep":57,"ca":["张嘉芮 Zhang Jiarui","余沛杉 Yu Peishan","林津伊 Lin Jinyi"],"cr":["夏清韵 Xia Qingyun","傅君恒 Fu Junheng","傅世昌 Fu Shichang","何峰 He Feng (assistant)"],"p":"https://gimg0.baidu.com/gimg/app=2001&n=0&g=0n&src=img.duanjubaike.net/duanju/7468236431190674494.jpg","th":"https://i.ytimg.com/vi/5pMxHqHJf1g/hqdefault.jpg","ds":"Abandoned by Her Family for 18 Years, She Returns as a Mafia Queen to Reclaim Her Fortune!"},{"id":"24dCUW7qPtI","t":"Divorced and Loaded: The Billionaire She Cast Away","zh":"人到中年，天降遗产","zhe":"At Middle Age, an Inheritance Falls from the Sky","al":["人到中年天降遗产"],"ch":"@ccaphindi","du":5904,"vw":14000000,"tg":["CEO/Billionaire","Family"],"ep":68,"ca":["田不凡 (Tian Bufan)","张苒 (Zhang Ran)","卢梦依 (Lu Mengyi)"],"cr":["赵晋松 (Zhao Jinsong) / Andrew Miller","何婷 (He Ting)","李莹 (Li Ying)","刘路明 (Liu Luming)"],"p":"https://www.oranpage.com/upload/vod/20260425-2/rendaozhongniantianjiangyichan.webp","th":"https://i.ytimg.com/vi/24dCUW7qPtI/hqdefault.jpg","ds":"A middle-aged barbecue vendor is abandoned by his wife, then unexpectedly inherits a vast fortune and empire."},{"id":"WDb-GaUCpD8","t":"What Joy Is Left in the Rest of My Life?","zh":"余生尽何欢","zhe":"What Joy Is Left in the Rest of My Life?","al":[],"ch":"@ccaphindi","du":6549,"vw":1100000,"tg":["CEO/Billionaire","Farmer/Rural","Family"],"ep":61,"ca":["Shi Jia","Guo Siyu","Wu Yu'en","Xu Zhiyi","Zhang Congcong"],"cr":["何欢 He Huan","傅瑾尧 Fu Jinyao"],"p":"https://allshorts.net/cover/ntcatbi1/what-joy-is-left-in-the-rest-of-my-life.jpg?v=1rvncr3","th":"https://i.ytimg.com/vi/WDb-GaUCpD8/hqdefault.jpg","ds":"CEO pretended to be poor to test all his blind dates, but only kind girl agreed to marry him!"},{"id":"wXfRyOI0tmE","t":"Your Dad Is Still Your Dad","zh":"你爹还得是你爹","zhe":"Your Dad Is Still Your Dad","al":[],"ch":"@ccaphindi","du":5616,"vw":1000000,"tg":["CEO/Billionaire","Family"],"ep":56,"ca":["孔德锋 Kong Defeng","吴海波 Wu Haibo","张本睿 Zhang Benrui","孙梦涵 Sun Menghan","蔡雨辰 Cai Yuchen"],"cr":["萧卫江 Xiao Weijiang (孔德锋)","萧少轩 Xiao Shaoxuan (张本睿)","白月 Bai Yue (孙梦涵)","孙志超 Sun Zhichao (吴海波)","孙小光 Sun Xiaoguang (蔡雨辰)","周雯雯 Zhou Wenwen"],"p":"http://img.ffzy888.com/upload/vod/20250130-1/bb1a6c2d5e9f05660c1b3d903c0cf9a5.jpg","th":"https://i.ytimg.com/vi/wXfRyOI0tmE/hqdefault.jpg","ds":"Billionaire Father Pretends To Be Selling Eggs To Test His Long-Lost Daughter-In-Law And Then..."},{"id":"lLXq46v7z6A","t":"Fubao Has a Crow's Mouth","zh":"福宝她有乌鸦嘴","zhe":"Fubao Has a Crow's Mouth","al":[],"ch":"@dramakasansar","du":7124,"vw":47000,"tg":["CEO/Billionaire"],"ep":77,"ca":["俞奕宁","郭思宇","石佳","张家骏"],"cr":["洛绵绵 Luo Mianmian","洛初瑶 Luo Chuyao","霍景深 Huo Jingshen","甜甜 Tiantian"],"p":"https://img.haixingduanju.com/uploads/duanju/7508299554882604057.jpg?x-oss-process=style/thumb","th":"https://i.ytimg.com/vi/lLXq46v7z6A/hqdefault.jpg","ds":"CEO Adopts Abandoned Girl; Unexpectedly She's His Lost Daughter & Saves His Family!"},{"id":"-TJ8o0v_MAA","t":"Poor Girl Pregnant Before Marriage & Was Kicked Out. Unexpectedly Baby’s Dad Was CEO","zh":"萌宝总动员","zhe":"","al":[],"ch":"@dramakasansar","du":8129,"vw":174000,"tg":["CEO/Billionaire","System/Power"],"ep":77,"ca":["徐忠慧","周煴非","倪越杭","张薛浩","胡睿","李珞桐","樊奕祎","鼎鼎","徐延昭","王煎妮","宋昊泽"],"cr":["云晚晚 Yun Wanwan (徐忠慧)","东方衍 Dongfang Yan (周煴非)","叶有容 Ye Yourong","金仔 Jinzi (倪越杭)","木仔 Muzi (张薛浩)","水仔 Shuizi (胡睿)","火妹 Huomei (李珞桐)","土妞 Tuniu (樊奕祎)"],"p":"https://cdn.duanjubaike.org/picture/2025/10/ewarcxJXcoQHlbpKAiOfvsf3wKylDcGUYeBOCIJ1.jpg?width=400","th":"https://i.ytimg.com/vi/-TJ8o0v_MAA/hqdefault.jpg","ds":""},{"id":"x-zz_CfZZNs","t":"A Billionaire Heir, but pretends to be poor, despised and looked down on by his wife!","zh":"逆袭归来，前妻破防了","zhe":"","al":["假意浓时花自伤"],"ch":"@dramakasansar","du":4599,"vw":46000,"tg":["CEO/Billionaire","Family"],"ep":56,"ca":["朱鹏","粥粥"],"cr":["叶凡 Ye Fan","王映雪 Wang Yingxue","沈清荷 Shen Qinghe","钱博士 Dr Qian"],"p":"https://p3-novel.byteimg.com/novel-pic/18729511b4063f09f784e75d8da429cf~tplv-shrink:640:0.image","th":"https://i.ytimg.com/vi/x-zz_CfZZNs/hqdefault.jpg","ds":""},{"id":"Zq6Y3xF_Ak8","t":"The Startled Swan Glides Over the Fields","zh":"惊鸿掠野","zhe":"The Startled Swan Glides Over the Fields","al":["从精神病院回来的大小姐，打人超疼"],"ch":"@dramakasansar","du":6350,"vw":491000,"tg":["Drama"],"ep":62,"ca":["王小亿","蓝博","金星颖","程彪","王楚贤"],"cr":["陆惊棠 Lu Jingtang","盛昭野 Sheng Zhaoye","陆临嫣 Lu Linyan","陆云川 Lu Yunchuan","周云柔 Zhou Yunrou"],"p":"https://www.cpophome.com/wp-content/uploads/2026/06/The-Untamable-Heiress.jpg","th":"https://i.ytimg.com/vi/Zq6Y3xF_Ak8/hqdefault.jpg","ds":"Everyone think the naive, weak girl is easy to bully, not knowing she’s the world’s top assassin!"},{"id":"zWhs5Fg6QLI","t":"Super Rich Heiress Dressed Poor Visits Mom, Unexpectedly Despised & Kicked Out By Whole Village!","zh":"逆光重逢","zhe":"","al":[],"ch":"@dramakasansar","du":5842,"vw":100000,"tg":["CEO/Billionaire"],"ep":68,"ca":["武鸿蕊","李瀚均","杨皓文"],"cr":["苏汀 Su Ting (武鸿蕊)","小可 Xiaoke (childhood name)","慕言 Muyan"],"p":"https://ihddj.com/upload/vod/20261023-1/079565241d44483717cda88f14e2a9f8.jpg","th":"https://i.ytimg.com/vi/zWhs5Fg6QLI/hqdefault.jpg","ds":""},{"id":"f2sFxVFHsYY","t":"Beggar Kicked Out by His Wife Turns Out to Be a Hidden Billionaire— Top Beauties Fight to Marry Him!","zh":"他年我若为真龙","zhe":"","al":[],"ch":"@dramakasansar","du":6900,"vw":4000000,"tg":["System/Power","Family"],"ep":76,"ca":["袁颖","王燕飞","曹明","刘晗"],"cr":["陈默 Chen Mo","柳蓝溪 Liu Lanxi","夏香寒 Xia Xianghan"],"p":"https://img.zongyimi.com/zongyimi/ef0869c61fdc43eba73003eeac095c1457bf2de16bb97a088a4254bbbea86608.jpg","th":"https://i.ytimg.com/vi/f2sFxVFHsYY/hqdefault.jpg","ds":""},{"id":"Eca9s7bkXWg","t":"Female CEO Returns Home To Marry A Farmer, Mocked By All, Unexpectedly He's Gold Vault Tycoon","zh":"过年带女神回家，爸妈装穷被曝光了","zhe":"","al":[],"ch":"@dramakasansar","du":8821,"vw":204000,"tg":["CEO/Billionaire","Farmer/Rural","Marriage/Romance"],"ep":73,"ca":["李烨宸","尹喜善","梅怡然","星野","马宁","李子游","赵家峻","羽毛","彭京粉","许超","周建华","唐伟鹏","付永刚","党胜","大飞"],"cr":["林深 Lin Shen","赵伊人 Zhao Yiren"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7604057591806692377.jpg","th":"https://i.ytimg.com/vi/Eca9s7bkXWg/hqdefault.jpg","ds":""},{"id":"4IvIsDnmCIQ","t":"Poor Couple Adopts a Girl From the Trash! Years Later, She Repays Them With Billions—So Touching!","zh":"星星知我心","zhe":"","al":["星落誰家","新版：星星知我心"],"ch":"@dramakasansar","du":7865,"vw":371000,"tg":["CEO/Billionaire"],"ep":80,"ca":[],"cr":["陆星儿 Lu Xing'er","沈月白 Shen Yuebai (mother)","陆子恒 Lu Ziheng (brother)","胡小雅/胡小秋 Hu Xiaoya/Xiaoqiu (adoptive name, listing variants)","胡自强 Hu Ziqiang (adoptive father)"],"p":"https://img.haixingduanju.com/uploads/duanju/7324240433792420926.jpg?x-oss-process=style/thumb","th":"https://i.ytimg.com/vi/4IvIsDnmCIQ/hqdefault.jpg","ds":""},{"id":"j53bon315AU","t":"Forced to marry evil CEO in place of her sister, ugly girl got his unexpected sweetness","zh":"泣血成凰","zhe":"","al":[],"ch":"@dramakasansar","du":4606,"vw":137000,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":47,"ca":["张雨荷 Zhang Yuhe","滑磊 Hua Lei","刘沿汐 Liu Yanxi"],"cr":["李允真 Li Yunzhen (张雨荷)","金哲浩 Jin Zhehao (actor unconfirmed)","金善英 Jin Shanying (刘沿汐)","李成仁 Li Chengren (滑磊)","林慧雅 Lin Huiya (李允真生母)","崔秀莉 Cui Xiuli"],"p":"https://img.zongyimi.com/zongyimi/7b6f0a707d9bac3a5ea19c26446681a35c9ee1ef0b1547041461fab5476d4166.jpg","th":"https://i.ytimg.com/vi/j53bon315AU/hqdefault.jpg","ds":""},{"id":"6dnRUasQ8Qw","t":"Divine Fortune: Kitchen Goddess Unwrapped","zh":"天降阔太是厨神","zhe":"The Heaven-Sent Rich Wife Is a Master Chef","al":[],"ch":"@dramakasansar","du":7965,"vw":1000000,"tg":["CEO/Billionaire","Farmer/Rural"],"ep":80,"ca":["Zhang Yuqing / 张雨晴 (also listed 张雨荷 in some catalogues)","Du Yafei / 杜亚飞"],"cr":[],"p":"https://img.zongyimi.com/zongyimi/4809d319dd2ac5139ca26b099fb33e49774ba199c5371d05a25f115bab2d5d6f.png","th":"https://i.ytimg.com/vi/6dnRUasQ8Qw/hqdefault.jpg","ds":"A gifted cook wins over a CEO's picky daughter with her food, and the CEO decides to marry her."},{"id":"1rdGeOvG0mQ","t":"Clay Pot Porridge and Financier","zh":"砂锅粥与费南雪","zhe":"Clay Pot Porridge and Financier","al":[],"ch":"@dramakasansar","du":8138,"vw":487000,"tg":["CEO/Billionaire"],"ep":77,"ca":["王燕飞","梁思伟","张丰一","王嬿雯"],"cr":["时知味 Shi Zhiwei","程宴 Cheng Yan","施淑兰 Shi Shulan"],"p":"https://i.mydramalist.com/YY2KZQ_4c.jpg?v=1","th":"https://i.ytimg.com/vi/1rdGeOvG0mQ/hqdefault.jpg","ds":"Poor Girl Gave Virginity to Save a Poisoned stranger, Unexpectedly He's CEO & proposes Instantly!"},{"id":"SeL8nzvfqqQ","t":"The Technical Secondary School Student's Comeback: Send Me Soaring to the Azure Heavens","zh":"中专生逆袭之送我上青云","zhe":"The Technical Secondary School Student's Comeback: Send Me Soaring to the Azure Heavens","al":["中專生逆襲: 送我上青雲","Qin Yu's Math Ascension"],"ch":"@dramakasansar","du":8740,"vw":0,"tg":["Drama"],"ep":72,"ca":[],"cr":["秦雨 Qin Yu","Hongmei","Qiang","Qing'er"],"p":"https://img.zongyimi.com/zongyimi/295ec1a6a18c926b9a27c4d234141f7116781886f14d2ebdd81574251c2f5605.jpg","th":"https://i.ytimg.com/vi/SeL8nzvfqqQ/hqdefault.jpg","ds":"Poor girl kicked out by villagers, unexpectedly kind CEO rescued her, life changed from then on!"},{"id":"wNB8Cq9loLI","t":"Kissed by the Abyss","zh":"深渊吻过你","zhe":"Kissed by the Abyss","al":["这白月光我不当了"],"ch":"@dramakasansar","du":9380,"vw":2000000,"tg":["CEO/Billionaire","Family"],"ep":98,"ca":["伍怡桥","梁思伟"],"cr":["唐舟舟 Tang Zhouzhou","傅临渊 Fu Linyuan","唐诗意 Tang Shiyi"],"p":"https://img.zongyimi.com/zongyimi/93b5a1a2ef981c9d83636e6ccd7a94dc9ab5dc086e56698d05d40e0d34058132.jpg","th":"https://i.ytimg.com/vi/wNB8Cq9loLI/hqdefault.jpg","ds":"Abandoned By Her Family, Poor Girl Is Unexpectedly Saved By A Cold CEO And Spoiled Like A Princess"},{"id":"Rv9_AaALPsg","t":"The World Gave Me You","zh":"世界赠我以你","zhe":"The World Gave Me You","al":["抱歉我拿的是女主剧本"],"ch":"@dramadeewanahindi","du":7013,"vw":1500000,"tg":["CEO/Billionaire","Revenge","Marriage/Romance"],"ep":64,"ca":["马乐婕 (Ma Lejie) as 唐宁","程澄 (Cheng Cheng) as 墨霆","张天成 as 韩宇凡"],"cr":["唐宁","墨霆","韩宇凡","霍雨柔"],"p":"https://img.zongyimi.com/zongyimi/7c28a49a591b196b1df49f3e97b391471728d7189f638dad20436dd458ccb02d.jpg","th":"https://i.ytimg.com/vi/Rv9_AaALPsg/hqdefault.jpg","ds":"Betrayed, She Contract Marries a Random Stranger, Unaware He's a CEO Who Loved Her For 3 Years!"},{"id":"JHp_7BbqjPI","t":"Helping an Old Lady, Delivery Girl Suddenly Chosen As Richest Family's Daughter-in-Law","zh":"你似骄阳耀眼","zhe":"You Are as Dazzling as the Blazing Sun","al":["Dazzling as the Blazing Sun"],"ch":"@ccaphindi","du":5813,"vw":2849932,"tg":["CEO/Billionaire","Family","Marriage/Romance"],"ep":64,"ca":["李咏婧 (Li Yongjing)","熊云皓 (Xiong Yunhao)","董海珠 (Dong Haizhu)","王楚渝 (Wang Chuyu)","古真 (Gu Zhen)","李冠霖 (Li Guanlin)"],"cr":["夏小雨 (Xia Xiaoyu)","云野 (Yun Ye)","林白霜 (Lin Baishuang)","云翔 (Yun Xiang)"],"p":"https://f6h9j6gs.com/upload/vod/20260930-1/0214f9169becd798944d4d474e261992.webp","th":"https://i.ytimg.com/vi/JHp_7BbqjPI/hqdefault.jpg","ds":"Delivery rider Xia Xiaoyu saves wealthy Lin Baishuang, is taken into the Yun family and matched with Yun Ye, who helps her reclaim her property."},{"id":"Rw4FweWZgt0","t":"A Martial Art Lost For Years, Suddenly Mastered By A Death Row Prisoner!","zh":"","zhe":"","al":[],"ch":"@ccaphindi","du":6167,"vw":491456,"tg":["System/Power","Revenge"],"ep":0,"ca":[],"cr":[],"p":"","th":"https://i.ytimg.com/vi/Rw4FweWZgt0/hqdefault.jpg","ds":"A martial art lost for years is suddenly mastered by a death-row prisoner."},{"id":"RaxZAW8nTVo","t":"Betrayed, She Marries a Random Man, Turns Out He's a Billionaire","zh":"","zhe":"","al":[],"ch":"@ccaphindi","du":5322,"vw":751516,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":0,"ca":[],"cr":[],"p":"","th":"https://i.ytimg.com/vi/RaxZAW8nTVo/hqdefault.jpg","ds":"Betrayed, she marries a random poor man, only to learn he is a billionaire."},{"id":"9RiFsOrK3kM","t":"Guy Hunted By Martial World Hides In Cave, Finds Broken Sword, Masters Divine Art!","zh":"绝代神主","zhe":"Peerless Divine Lord","al":[],"ch":"@dramadeewanahindi","du":7634,"vw":440403,"tg":["System/Power"],"ep":69,"ca":["李家豪 (Li Jiahao)","王格格 (Wang Gege)","朱昕瑶 (Zhu Xinyao)","顾有利 (Gu Youli)"],"cr":["苏莫 (Su Mo)","洛嬛 (Luo Huan)","古蓝夕 (Gu Lanxi)"],"p":"https://yumingjiasu3.com/public/drama/cover/hongguo_7548642221076007961.jpg","th":"https://i.ytimg.com/vi/9RiFsOrK3kM/hqdefault.jpg","ds":"Su Mo's heaven-defying martial soul is mistaken for trash; cast out as a sacrifice, he awakens a devouring soul and rises in a counterattack."},{"id":"8d72yy9JCyc","t":"Mocked Beggar Steps Into the Arena, Knocks Out Kung Fu Masters With One Punch!","zh":"国术，一天涨一年功力","zhe":"Chinese Martial Arts: Gaining a Year of Power Every Day","al":["I Gain a Year of Power Every Day"],"ch":"@dramadeewanahindi","du":7048,"vw":336950,"tg":["System/Power"],"ep":66,"ca":["江宇顺 (Jiang Yushun)","刘金妍 (Liu Jinyan)","王晨 (Wang Chen)","赵常客 (Zhao Changke)","马媛媛 (Ma Yuanyuan)"],"cr":["霍元鸿 (Huo Yuanhong)"],"p":"https://yumingjiasu3.com/public/drama/cover/hongguo_7624427331582430270.jpg","th":"https://i.ytimg.com/vi/8d72yy9JCyc/hqdefault.jpg","ds":"Mocked disciple Huo Yuanhong gains a year of martial power every day and fights up through the arena to become a pillar of Chinese martial arts."},{"id":"pOUNXEABnoQ","t":"Forced to Marry Disabled Man, She Expected Hell, Unaware He's CEO in Disguise","zh":"今日宜宠爱","zhe":"Today Is Suitable for Pampering","al":[],"ch":"@dramadeewanahindi","du":8069,"vw":2622381,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":80,"ca":["杨文昊 (Yang Wenhao)","付予 (Fu Yu)","唐梓铭 (Tang Ziming)","周瑜 (Zhou Yu)","刘哲 (Liu Zhe)"],"cr":["傅正南 (Fu Zhengnan)","徐晚安 (Xu Wan'an)","顾长河 (Gu Changhe)"],"p":"https://p3-reading-sign.fqnovelpic.com/novel-pic/97dfe1a4cd3ee8c919f6ebc278963939~tplv-81nmtwyey9-superreso-aifit:1200:0.image?lk3s=253f70db&x-expires=1803726383&x-signature=67mtBuiejLB9%2FzgkO8wVAfTxnKM%3D","th":"https://i.ytimg.com/vi/pOUNXEABnoQ/hqdefault.jpg","ds":"Xu Wan'an substitutes for her sister and marries Fu Zhengnan, her cheating fiance's uncle; their fake marriage slowly becomes real love."},{"id":"OK9nXl3s7Cc","t":"Dying Female CEO Promises Herself To Her Savior, Only A Beggar Succeeds","zh":"龙腾九霄","zhe":"The Dragon Soars to the Ninth Heaven","al":["龙吟八荒","龙驭九重"],"ch":"@dramadeewanahindi","du":7157,"vw":3138082,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":0,"ca":["赖艺 (Lai Yi)","林思彤 (Lin Sitong)"],"cr":["林峰 (Lin Feng)","柳芊芊 (Liu Qianqian)"],"p":"","th":"https://i.ytimg.com/vi/OK9nXl3s7Cc/hqdefault.jpg","ds":"Divine doctor Lin Feng hides as a beggar; dying heiress Liu Qianqian shows him kindness, and he saves her when three famed doctors fail."},{"id":"zQysl6QSZuM","t":"Pregnant After a One-Night Stand, Girl Fled for 5 Years, But the Prince Still Finds Her!","zh":"","zhe":"","al":[],"ch":"@dramadeewanahindi","du":8997,"vw":14110269,"tg":["Marriage/Romance","Family"],"ep":0,"ca":["Qiu Bai Hao","Hu Shao Chen"],"cr":[],"p":"","th":"https://i.ytimg.com/vi/zQysl6QSZuM/hqdefault.jpg","ds":"Pregnant after a one-night stand, she fled for five years, but the prince still finds her."},{"id":"2vSxSpplrpY","t":"Pregnant After One-Night Stand, Delivery Girl Fled for 5 Years, CEO Still Finds Her","zh":"","zhe":"","al":[],"ch":"@dramakasansar","du":8435,"vw":29599,"tg":["CEO/Billionaire","Family"],"ep":0,"ca":[],"cr":[],"p":"","th":"https://i.ytimg.com/vi/2vSxSpplrpY/hqdefault.jpg","ds":"Pregnant after a one-night stand, a delivery girl fled for five years, but the CEO still finds her."},{"id":"LEJ_3awJ4vg","t":"Cold CEO Never Touches Women, Falls For Student At Bar, Unaware She's Secret Agent!","zh":"","zhe":"","al":[],"ch":"@dramakasansar","du":7669,"vw":704183,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":0,"ca":[],"cr":[],"p":"","th":"https://i.ytimg.com/vi/LEJ_3awJ4vg/hqdefault.jpg","ds":"A cold CEO who never touches women falls for a student at a bar, unaware she is a secret agent."},{"id":"Sw7DEuUZWUo","t":"CEO Disguises As Cleaner To Test Staff; Only Rural Girl Receives Him, He Marries Her!","zh":"","zhe":"","al":[],"ch":"@dramakasansar","du":7624,"vw":382045,"tg":["CEO/Billionaire","Farmer/Rural","Marriage/Romance"],"ep":0,"ca":[],"cr":[],"p":"","th":"https://i.ytimg.com/vi/Sw7DEuUZWUo/hqdefault.jpg","ds":"A CEO disguises himself as a cleaner to test his staff; only a kind rural girl receives him, and he marries her."},{"id":"LMvhMsb6J4k","t":"Transmigrates To Ming Dynasty, Awakens War God Power","zh":"震惊值拉满，灾荒年我靠系统翻身","zhe":"Shock Value Maxed Out: In the Famine Years, I Turn My Life Around with a System","al":["炊烟起时"],"ch":"@dramakasansar","du":7679,"vw":1540606,"tg":["Rebirth/Time","System/Power"],"ep":80,"ca":["张元帅 (Zhang Yuanshuai)","时一 (Shi Yi)","薛琪慧 (Xue Qihui)","凌乙桐 (Ling Yitong)","吴海波 (Wu Haibo)"],"cr":["赵齐 (Zhao Qi)","赵慧兰 (Zhao Huilan)","薛静初 (Xue Jingchu)"],"p":"https://allshorts.net/cover/7xtb8750/shock-value-maxed-out-in-the-famine-years-i-turn-my-life-around-with-a-system.jpg?v=9pmc84","th":"https://i.ytimg.com/vi/LMvhMsb6J4k/hqdefault.jpg","ds":"Zhao Qi transmigrates into a famine-era scoundrel, awakens a Shock System, rescues his sold sister and rebuilds the starving county."},{"id":"IncGJgLfwjU","t":"Transmigrated! A Village Hid in My Heirloom Box, I Became Their Savior!","zh":"箱子里的大明","zhe":"The Great Ming in the Box","al":["The Great Ming in a Box"],"ch":"@dramakasansar","du":7817,"vw":461969,"tg":["Rebirth/Time","Farmer/Rural"],"ep":65,"ca":["韩叙 (Han Xu)","柳颖 (Liu Ying)","田娜 (Tian Na)","胡天禹 (Hu Tianyu)","舒辰 (Shu Chen)"],"cr":["李道玄 (Li Daoxuan)","高一叶 (Gao Yiye)","李英 (Li Ying)"],"p":"https://yumingjiasu4.com/public/drama/cover/hongguo_7658608912223980568.jpg","th":"https://i.ytimg.com/vi/IncGJgLfwjU/hqdefault.jpg","ds":"Li Daoxuan's diorama box holds a real miniature late-Ming village; dropping in food and supplies, he is worshipped as their god and savior."},{"id":"FQHqturVHeo","t":"Helping an Old Lady, the Intern Suddenly Chosen as Richest Family's Daughter-in-Law!","zh":"","zhe":"","al":[],"ch":"@dramakasansar","du":7494,"vw":103822,"tg":["CEO/Billionaire","Family","Marriage/Romance"],"ep":0,"ca":[],"cr":[],"p":"","th":"https://i.ytimg.com/vi/FQHqturVHeo/hqdefault.jpg","ds":"An intern who helps an old lady is suddenly chosen as the richest family's daughter-in-law."},{"id":"RR6vxreTEZs","t":"Betrayed, She Marries a Random Waiter, But He's a Billionaire Who Spoils Her","zh":"","zhe":"","al":[],"ch":"@dramakasansar","du":4652,"vw":356810,"tg":["CEO/Billionaire","Marriage/Romance","Revenge"],"ep":0,"ca":[],"cr":[],"p":"","th":"https://i.ytimg.com/vi/RR6vxreTEZs/hqdefault.jpg","ds":"Betrayed, she marries a random waiter, but he is a billionaire who spoils her like crazy."},{"id":"LsRL7yrLhUQ","t":"Cold CEO Forced by Grandpa to Marry an Ugly Girl, Gets Obsessed at First Sight!","zh":"南太太选夫计","zhe":"Mrs. Nan's Husband-Selection Scheme","al":["Ms. Su's Marriage Game","南太太选夫记"],"ch":"@milktoffeedrama","du":10697,"vw":1069741,"tg":["CEO/Billionaire","Marriage/Romance","Family"],"ep":76,"ca":["左一 (Zuo Yi)","王楠 (Wang Nan)","刘珈睿 (Liu Jiarui)","潘霖 (Pan Lin)"],"cr":["苏清欢 (Su Qinghuan)","南司城 (Nan Sicheng)","南景 (Nan Jing)","南楚江 (Nan Chujiang)"],"p":"https://www.yxtxc.com/static/uploads/allimg/20250819/57ad79f1707b5fd8f7e75b46e2106e1f.jpg","th":"https://i.ytimg.com/vi/LsRL7yrLhUQ/hqdefault.jpg","ds":"Heiress Su Qinghuan disguises herself as an ugly bumpkin to escape marrying a Nan brother, but cold eldest brother Nan Sicheng sees through her."},{"id":"tQGnu4YIA4M","t":"Cleaner Despised By All Turns Out to Be a Hidden Divine Doctor","zh":"龙妈","zhe":"Dragon Mother","al":["Mother Dragon"],"ch":"@ceodramahinditv","du":6411,"vw":95764,"tg":["System/Power","Marriage/Romance"],"ep":70,"ca":["周瑞然 (Zhou Ruiran)","李彬航 (Li Binhang)","欧怡彤 (Ou Yitong)","李炜 (Li Wei)","朱珂 (Zhu Ke)"],"cr":["唐珍珠 (Tang Zhenzhu)","赫连澈 (Helian Che)","唐一曼 (Tang Yiman)"],"p":"https://img.zongyimi.com/zongyimi/257e3c811ed58e374858b8624cc3a500fa0433503703caa9a31cf5fb8c571d13.webp","th":"https://i.ytimg.com/vi/tQGnu4YIA4M/hqdefault.jpg","ds":"Despised cleaner Tang Zhenzhu is secretly Dragon Mother, a legendary divine doctor who cures dying heir Helian Che and crushes those who humiliated her."},{"id":"2RYb3kLFgaE","t":"Cold General Who Never Touched Women Takes Home an Unlucky Girl and Spoils Her!","zh":"","zhe":"","al":[],"ch":"@ceodramahinditv","du":9062,"vw":593871,"tg":["Marriage/Romance"],"ep":0,"ca":[],"cr":[],"p":"","th":"https://i.ytimg.com/vi/2RYb3kLFgaE/hqdefault.jpg","ds":"A cold general who never touched women suddenly takes home an unlucky girl and spoils her."},{"id":"YIMehggRkJI","t":"Clumsy Intern Drops CEO's Pants, But He Falls for Her at First Sight and Weds Her!","zh":"老板非要和我结婚怎么办","zhe":"What Should I Do When My Boss Insists on Marrying Me?","al":[],"ch":"@ceodramahinditv","du":8058,"vw":993538,"tg":["CEO/Billionaire","Marriage/Romance"],"ep":100,"ca":["李媛菁 (Li Yuanjing)","王博 (Wang Bo)"],"cr":["姜枝 (Jiang Zhi)","霍景慕 (Huo Jingmu)"],"p":"https://gimg0.baidu.com/gimg/app=2001&n=0&g=0n&src=img.duanjubaike.net/duanju/7615509430846639129.jpg","th":"https://i.ytimg.com/vi/YIMehggRkJI/hqdefault.jpg","ds":"Intern Jiang Zhi accidentally pulls down CEO Huo Jingmu's trousers; after a drugged night together she becomes his secretary, then his wife."},{"id":"zEWgXZ8oMRg","t":"Hunted CEO Found No Help, Until a Rural Girl Rescues Him From Assassins!","zh":"总裁夫人非要去卖鱼","zhe":"The CEO's Wife Insists on Selling Fish","al":["Married to a CEO, Still Selling Fish","总裁的卖鱼日记"],"ch":"@ceodramahinditv","du":9305,"vw":1032507,"tg":["CEO/Billionaire","Farmer/Rural","Marriage/Romance"],"ep":95,"ca":["王琳惠 (Wang Linhui)","成乔斯 (Cheng Qiaosi)","刘美希 (Liu Meixi)","刘学田 (Liu Xuetian)","韩昭玥 (Han Zhaoyue)"],"cr":["姜思 (Jiang Si)","许麟 (Xu Lin)"],"p":"https://media.themoviedb.org/t/p/w600_and_h900_bestv2/eSxDFA2FA60sn0Ly9KqDcVzbx3D.jpg","th":"https://i.ytimg.com/vi/zEWgXZ8oMRg/hqdefault.jpg","ds":"Fish-selling girl Jiang Si rescues hunted CEO Xu Lin, who hides in her home; even after learning who he is, she insists on selling fish to support him."}]''';
