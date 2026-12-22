import 'package:flutter/material.dart';
import 'bridge.dart';
import 'data.dart';

class LiveScreen extends StatefulWidget {
  const LiveScreen({super.key});
  @override
  State<LiveScreen> createState() => _LiveScreenState();
}

class _LiveScreenState extends State<LiveScreen> {
  final search = TextEditingController();
  bool grid = true, showCategories = false, favOnly = false;
  String? category;

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  Future<void> _open(List<Channel> list, int i) async {
    if (await netType() == 'Offline') {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('ইন্টারনেট সংযোগ নেই')));
      }
      return;
    }
    // Only nearby channels are sent: Android limits the message size.
    final from = i < 50 ? 0 : i - 50;
    final near = list.sublist(from, (i + 51).clamp(0, list.length));
    await play([for (final c in near) c.url], [for (final c in near) c.name],
        i - from);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([library, libraryError, favorites]),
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
          if (favOnly) {
            list = list.where((c) => favorites.value.contains(c.url)).toList();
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
                      border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(28)),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: grid ? 'List' : 'Grid',
                  icon: Icon(grid ? Icons.view_list : Icons.grid_view),
                  onPressed: () => setState(() => grid = !grid),
                ),
              ]),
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
                  label: Text(category ?? 'Categories'),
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
                    : '${list.length} channels'),
              ),
              Expanded(
                child: showCategories ? _categories(lib, pad) : _list(list, pad),
              ),
            ]),
          );
        },
      );

  Widget _categories(Library lib, EdgeInsets pad) => GridView.count(
        padding: EdgeInsets.only(bottom: pad.bottom + 12),
        crossAxisCount: 2,
        childAspectRatio: 1.7,
        mainAxisSpacing: 10,
        crossAxisSpacing: 10,
        children: [
          for (final e in lib.categories.entries)
            _Card(
              onTap: () => setState(() {
                category = e.key;
                showCategories = false;
              }),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(e.key,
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
          onTap: () => _open(list, i),
          child: grid
              ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [_Logo(ch), const Spacer(), star]),
                  const Spacer(),
                  name,
                  Text(ch.category, maxLines: 1),
                ])
              : Row(children: [
                  _Logo(ch),
                  const SizedBox(width: 12),
                  Expanded(child: name),
                  star,
                ]),
        );
      },
    );
  }
}

/// Glass-look card without blur, so long lists stay smooth.
class _Card extends StatelessWidget {
  const _Card({required this.child, required this.onTap});
  final Widget child;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ink = Theme.of(context).colorScheme.onSurface;
    final shape = RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: BorderSide(color: ink.withValues(alpha: .16)));
    return Material(
      color: ink.withValues(alpha: .06),
      shape: shape,
      child: InkWell(
        customBorder: shape,
        onTap: onTap,
        child: Padding(padding: const EdgeInsets.all(12), child: child),
      ),
    );
  }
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
      child: ch.logo.startsWith('http')
          ? Image.network(ch.logo,
              cacheWidth: 140, errorBuilder: (_, __, ___) => letter)
          : letter,
    );
  }
}
