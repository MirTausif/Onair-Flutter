import 'package:flutter/material.dart';
import 'bridge.dart';
import 'data.dart';
import 'dart:convert';
import 'epg.dart';
import 'playlists.dart';
import 'theme.dart';
import 'scanner.dart';

final gridLayout = ValueNotifier(true);
final dataSaver = ValueNotifier(false);
final catNames = ValueNotifier<Map<String, String>>({});
String catName(String key) => catNames.value[key] ?? key;

// The playlist has no language field, so it is estimated from the country.
const _languageCountries = {
  'Bangla': ['bd'],
  'Hindi': ['in'],
  'English': ['us', 'uk', 'au', 'nz', 'ie', 'ca'],
  'Arabic': ['ae', 'sa', 'eg', 'iq', 'jo', 'kw', 'lb', 'ly', 'ma', 'om', 'qa', 'sy', 'ye', 'dz', 'tn', 'sd', 'bh', 'ps'],
  'Spanish': ['es', 'mx', 'ar', 'co', 'cl', 'pe', 've', 'ec', 'do', 'bo', 'uy', 'py', 'cr', 'gt', 'hn', 'ni', 'pa', 'sv', 'cu'],
  'French': ['fr', 'sn', 'ci', 'cm'],
  'German': ['de', 'at'],
  'Russian': ['ru', 'by', 'kz'],
  'Turkish': ['tr'],
  'Urdu': ['pk'],
  'Chinese': ['cn', 'tw', 'hk'],
  'Japanese': ['jp'],
  'Korean': ['kr'],
  'Portuguese': ['pt', 'br'],
};

/// Reads the saved "Channel layout" and "Data saver" settings.
Future<void> loadViewPrefs() async {
  gridLayout.value = await getPref('layout') != 'list';
  dataSaver.value = await getPref('dataSaver') == '1';
  try {
    catNames.value = Map<String, String>.from(
        jsonDecode(await getPref('catNames') ?? '{}'));
  } catch (_) {}
  await loadGuide();
}

const _icons = {
  'Sports': Icons.sports_basketball,
  'News': Icons.article_outlined,
  'Music': Icons.music_note,
  'Movies': Icons.movie_outlined,
  'Anime': Icons.auto_awesome,
  'Kids': Icons.sentiment_satisfied_alt,
  'Religion': Icons.account_balance,
  'Documentary': Icons.videocam_outlined,
  'Education': Icons.school_outlined,
  'Entertainment': Icons.star_border,
  'Lifestyle': Icons.favorite_border,
  'Culture': Icons.palette_outlined,
  'Travel': Icons.near_me_outlined,
  'Food': Icons.restaurant,
  'Information': Icons.info_outline,
  'International': Icons.public,
  'General': Icons.tv,
};

class LiveScreen extends StatefulWidget {
  const LiveScreen({super.key});
  @override
  State<LiveScreen> createState() => _LiveScreenState();
}

class _LiveScreenState extends State<LiveScreen> {
  final search = TextEditingController();
  bool showCategories = false, favOnly = false;
  bool get grid => gridLayout.value;
  String? category, country, language;

  Future<void> _renameCategory(String key) async {
    final text = TextEditingController(text: catName(key));
    final name = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Rename category'),
        content: TextField(controller: text),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, key),
              child: const Text('Reset')),
          FilledButton(
              onPressed: () => Navigator.pop(c, text.text.trim()),
              child: const Text('Save')),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;
    final next = {...catNames.value, key: name};
    if (name == key) next.remove(key);
    catNames.value = next;
    await setPref('catNames', jsonEncode(next));
  }

  @override
  void initState() {
    super.initState();
    loadViewPrefs();
  }

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  Future<void> _open(List<Channel> list, int i) async {
    if (!await playChannel(list, i) && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('ইন্টারনেট সংযোগ নেই')));
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([
          library,
          libraryError,
          favorites,
          scanStatus,
          hideDead,
          gridLayout,
          dataSaver,
          catNames,
          guide
        ]),
        builder: (context, _) {
          final lib = library.value;
          if (lib == null) {
            return Center(
                child: libraryError.value
                    ? const TextButton(
                        onPressed: loadLibrary, child: Text('Retry'))
                    : const CircularProgressIndicator());
          }
          final q = search.text.trim().toLowerCase();
          var list = category == null ? lib.channels : lib.categories[category]!;
          if (hideDead.value) {
            list = list.where((c) => scanStatus.value[c.url] != false).toList();
          }
          if (favOnly) {
            list = list.where((c) => favorites.value.contains(c.url)).toList();
          }
          if (country != null) {
            list = list.where((c) => c.country == country).toList();
          }
          if (language != null) {
            final codes = _languageCountries[language]!;
            list = list.where((c) => codes.contains(c.country)).toList();
          }
          if (q.isNotEmpty) {
            list = list.where((c) => c.name.toLowerCase().contains(q)).toList();
          }
          final pad = MediaQuery.paddingOf(context);
          return Padding(
            padding: EdgeInsets.fromLTRB(14, pad.top + 12, 14, 0),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Expanded(
                  child: TextField(
                    controller: search,
                    onChanged: (_) => setState(() => showCategories = false),
                    decoration: InputDecoration(
                      hintText: 'Search',
                      prefixIcon: const Icon(Icons.search),
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: () {
                    gridLayout.value = !grid;
                    setPref('layout', grid ? 'grid' : 'list');
                  },
                  child: Text(grid ? 'List' : 'Grid'),
                ),
                const SizedBox(width: 6),
                OutlinedButton(
                  onPressed: () => _filter(lib),
                  child: Text(country == null && language == null ? 'Filter' : 'Filter •'),
                ),
                const IconButton(
                  tooltip: 'Refresh',
                  icon: Icon(Icons.refresh),
                  onPressed: loadLibrary,
                ),
              ]),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton(
                  onPressed: _playlists,
                  child: const Row(children: [
                    Expanded(child: Text('Playlists')),
                    Icon(Icons.expand_more, size: 18),
                  ]),
                ),
              ),
              const SizedBox(height: 8),
              Wrap(spacing: 8, children: [
                ChoiceChip(
                  label: const Text('All'),
                  selected: !showCategories && !favOnly && category == null,
                  onSelected: (_) => setState(() {
                    category = null;
                    showCategories = favOnly = false;
                  }),
                ),
                ChoiceChip(
                  label: Text(category == null ? 'Categories' : catName(category!)),
                  selected: showCategories || category != null,
                  onSelected: (_) => setState(() {
                    showCategories = true;
                    favOnly = false;
                  }),
                ),
                ChoiceChip(
                  label: const Text('★ Favorites'),
                  selected: favOnly,
                  onSelected: (_) => setState(() {
                    category = null;
                    showCategories = false;
                    favOnly = true;
                  }),
                ),
              ]),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(showCategories
                    ? '${lib.categories.length} categories'
                    : '${country == null ? '' : '${countryName(country!)} · '}${list.length} channels'),
              ),
              Expanded(
                child: showCategories ? _categories(lib, pad) : _list(list, pad),
              ),
            ]),
          );
        },
      );

  void _playlists() => showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (sheet) => SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
              14, 16, 14, 16 + MediaQuery.viewInsetsOf(sheet).bottom),
          child: const PlaylistSettings(),
        ),
      );

  /// Country picker with search. An empty result clears the filter.
  Future<void> _filter(Library lib) async {
    final counts = <String, int>{};
    for (final c in lib.channels) {
      if (c.country.isNotEmpty) {
        counts[c.country] = (counts[c.country] ?? 0) + 1;
      }
    }
    final codes = counts.keys.toList()
      ..sort((a, b) => countryName(a).compareTo(countryName(b)));
    var find = '';
    final picked = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheet) => StatefulBuilder(builder: (sheet, set) {
        final shown = codes
            .where((c) => countryName(c).toLowerCase().contains(find))
            .toList();
        return Padding(
          padding: EdgeInsets.fromLTRB(
              14, 14, 14, MediaQuery.viewInsetsOf(sheet).bottom),
          child: Column(children: [
            Row(children: [
              const Expanded(
                  child: Text('Country',
                      style: TextStyle(
                          fontSize: 18, fontWeight: FontWeight.w700))),
              OutlinedButton(
                  onPressed: () {
                    language = null;
                    Navigator.pop(sheet, '');
                  },
                  child: const Text('Clear')),
            ]),
            DropdownButton<String>(
              isExpanded: true,
              hint: const Text('Language'),
              value: language,
              items: [
                for (final l in _languageCountries.keys)
                  DropdownMenuItem(value: l, child: Text(l))
              ],
              onChanged: (v) {
                language = v;
                Navigator.pop(sheet, '');
              },
            ),
            TextField(
              decoration: const InputDecoration(
                  hintText: 'Search country', isDense: true),
              onChanged: (v) => set(() => find = v.trim().toLowerCase()),
            ),
            Expanded(
              child: ListView.builder(
                itemCount: shown.length,
                itemBuilder: (_, i) => ListTile(
                  title: Text(countryName(shown[i])),
                  subtitle: Text('${counts[shown[i]]} channels'),
                  selected: shown[i] == country,
                  onTap: () => Navigator.pop(sheet, shown[i]),
                ),
              ),
            ),
          ]),
        );
      }),
    );
    if (picked != null && mounted) {
      setState(() {
        country = picked.isEmpty ? null : picked;
        showCategories = false;
      });
    }
  }

  Widget _categories(Library lib, EdgeInsets pad) => GridView.count(
        padding: EdgeInsets.only(bottom: pad.bottom + 12),
        crossAxisCount: 2,
        childAspectRatio: 1.35,
        mainAxisSpacing: 10,
        crossAxisSpacing: 10,
        children: [
          for (final e in lib.categories.entries)
            _Card(
              onLongPress: () => _renameCategory(e.key),
              onTap: () => setState(() {
                category = e.key;
                showCategories = false;
              }),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(_icons[e.key] ?? Icons.more_horiz),
                  const SizedBox(height: 6),
                  Text(catName(e.key),
                      maxLines: 1,
                      style: const TextStyle(
                          fontSize: 17, fontWeight: FontWeight.w700)),
                  Text('${e.value.length} channels'),
                ],
              ),
            ),
        ],
      );

  Widget _list(List<Channel> list, EdgeInsets pad) {
    if (list.isEmpty) return const Center(child: Text('কিছু পাওয়া যায়নি'));
    return GridView.builder(
      padding: EdgeInsets.only(bottom: pad.bottom + 12),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: grid ? 2 : 1,
        mainAxisExtent: grid ? 150 : 76,
        mainAxisSpacing: 10,
        crossAxisSpacing: 10,
      ),
      itemCount: list.length,
      itemBuilder: (_, i) {
        final ch = list[i];
        final fav = favorites.value.contains(ch.url);
        final star = IconButton(
          tooltip: 'Favorite',
          icon: Icon(fav ? Icons.star : Icons.star_border),
          onPressed: () => toggleFavorite(ch.url),
        );
        final name = Text(ch.name,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w700));
        return _Card(
          ok: scanStatus.value[ch.url],
          onTap: () => _open(list, i),
          child: grid
              ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [_Logo(ch), const Spacer(), star]),
                  const Spacer(),
                  name,
                  Text(nowTitle(ch.name) ?? catName(ch.category),
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                ])
              : Row(children: [
                  _Logo(ch),
                  const SizedBox(width: 12),
                  Expanded(child: name),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 80),
                    child: Text(nowTitle(ch.name) ?? catName(ch.category),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12)),
                  ),
                  star,
                ]),
        );
      },
    );
  }
}

/// Same glass as the other cards; no blur, so long lists stay smooth.
class _Card extends StatelessWidget {
  const _Card({required this.child, required this.onTap, this.ok, this.onLongPress});
  final VoidCallback? onLongPress;
  final bool? ok;
  final Widget child;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => GestureDetector(
      onLongPress: onLongPress,
      child: Glass(
        radius: 22,
        padding: const EdgeInsets.all(12),
        onTap: onTap,
        child: Stack(fit: StackFit.expand, children: [
          child,
          if (ok != null)
            Positioned(
              right: 0,
              bottom: 0,
              child: Icon(Icons.circle,
                  size: 9,
                  color: ok! ? Colors.greenAccent : Colors.redAccent),
            ),
        ]),
      ));
}

class _Logo extends StatelessWidget {
  const _Logo(this.ch);
  final Channel ch;

  @override
  Widget build(BuildContext context) {
    final letter = Center(child: Text(ch.name.characters.first));
    return SizedBox(
      width: 46,
      height: 46,
      child: !dataSaver.value && ch.logo.startsWith('http')
          ? Image.network(ch.logo,
              cacheWidth: 140, errorBuilder: (_, __, ___) => letter)
          : letter,
    );
  }
}
