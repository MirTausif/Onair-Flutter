// Canonical manga category taxonomy (Ruposh 2026-12-28:
// category ঠিকমতো বানাবে, সব website থেকে help নাও).
//
// Every source names genres differently — MangaDex tags
// ("Slice of Life", "Long Strip"), Madara genre slugs
// (manga-genre/action), manhwa sites ("Murim", "Regression"),
// Themesia labels. This maps all of those spellings onto ONE
// canonical category list so rows/pages/filter merge the same
// category across websites instead of fragmenting it.
// Unknown tags pass through title-cased (never dropped, never
// guessed into a category they do not name).

/// Canonical categories, editorial order.
const List<String> mangaCategories = <String>[
  'Action',
  'Adventure',
  'Comedy',
  'Drama',
  'Fantasy',
  'Romance',
  'Slice of Life',
  'Horror',
  'Thriller',
  'Mystery',
  'Sci-Fi',
  'Martial Arts',
  'Murim',
  'Cultivation',
  'Regression',
  'Reincarnation',
  'Isekai',
  'School Life',
  'Shounen',
  'Shoujo',
  'Seinen',
  'Josei',
  'Sports',
  'Historical',
  'Supernatural',
  'Psychological',
  'Crime',
  'Military',
  'Medical',
  'Cooking',
  'Music',
  'Game',
  'Mecha',
  'Magic',
  'Demons',
  'Vampires',
  'Zombies',
  'Apocalypse',
  'Dungeon',
  'System',
  'Harem',
  'Ecchi',
  'Boys Love',
  'Girls Love',
  'Tragedy',
  'Family',
  'Office',
  'Manhwa',
  'Manhua',
  'Manga',
  'Webtoon',
  'Full Color',
  'Long Strip',
];

/// Alias (lowercase, punctuation-insensitive) -> canonical.
const Map<String, String> _aliases = <String, String>{
  'sci fi': 'Sci-Fi',
  'science fiction': 'Sci-Fi',
  'scifi': 'Sci-Fi',
  'slice-of-life': 'Slice of Life',
  'sol': 'Slice of Life',
  'martial-arts': 'Martial Arts',
  'wuxia': 'Murim',
  'xianxia': 'Cultivation',
  'xuanhuan': 'Cultivation',
  'cultivation': 'Cultivation',
  'regression': 'Regression',
  'regressor': 'Regression',
  'reincarnation': 'Reincarnation',
  'rebirth': 'Reincarnation',
  'transmigration': 'Isekai',
  'isekai': 'Isekai',
  'another world': 'Isekai',
  'school': 'School Life',
  'school life': 'School Life',
  'shonen': 'Shounen',
  'shounen': 'Shounen',
  'shojo': 'Shoujo',
  'shoujo': 'Shoujo',
  'seinen': 'Seinen',
  'josei': 'Josei',
  'historical': 'Historical',
  'history': 'Historical',
  'supernatural': 'Supernatural',
  'psychological': 'Psychological',
  'military': 'Military',
  'war': 'Military',
  'cooking': 'Cooking',
  'food': 'Cooking',
  'gourmet': 'Cooking',
  'video games': 'Game',
  'gaming': 'Game',
  'game': 'Game',
  'mecha': 'Mecha',
  'robots': 'Mecha',
  'magic': 'Magic',
  'demons': 'Demons',
  'demon': 'Demons',
  'vampires': 'Vampires',
  'vampire': 'Vampires',
  'zombies': 'Zombies',
  'zombie': 'Zombies',
  'apocalypse': 'Apocalypse',
  'apocalyptic': 'Apocalypse',
  'post apocalyptic': 'Apocalypse',
  'dungeon': 'Dungeon',
  'dungeons': 'Dungeon',
  'system': 'System',
  'level up': 'System',
  'harem': 'Harem',
  'ecchi': 'Ecchi',
  'boys love': 'Boys Love',
  'bl': 'Boys Love',
  'yaoi': 'Boys Love',
  'girls love': 'Girls Love',
  'gl': 'Girls Love',
  'yuri': 'Girls Love',
  'tragedy': 'Tragedy',
  'family': 'Family',
  'office': 'Office',
  'office romance': 'Office',
  'manhwa': 'Manhwa',
  'manhua': 'Manhua',
  'manga': 'Manga',
  'webtoon': 'Webtoon',
  'webtoons': 'Webtoon',
  'full color': 'Full Color',
  'colored': 'Full Color',
  'long strip': 'Long Strip',
  'dark fantasy': 'Fantasy',
  'urban fantasy': 'Fantasy',
  'romantic comedy': 'Romance',
  'romcom': 'Romance',
  'shounen ai': 'Boys Love',
  'shoujo ai': 'Girls Love',
  'gender bender': 'Drama',
  'super power': 'Action',
  'superpower': 'Action',
  'superpowers': 'Action',
  'magic academy': 'Magic',
  'academy': 'School Life',
  'tower': 'Dungeon',
  'hunter': 'Action',
  'hunters': 'Action',
  'necromancer': 'Fantasy',
  'sword': 'Martial Arts',
  'swordsman': 'Martial Arts',
};

String _key(String raw) => raw
    .toLowerCase()
    .replaceAll(RegExp(r'[-_/]+'), ' ')
    .replaceAll(RegExp(r'[^a-z0-9 ]'), '')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// One raw source tag -> canonical category (or title-cased raw).
String mangaCanonicalCategory(String raw) {
  final String k = _key(raw);
  if (k.isEmpty) return '';
  final String? hit = _aliases[k];
  if (hit != null) return hit;
  for (final String c in mangaCategories) {
    if (_key(c) == k) return c;
  }
  return raw
      .trim()
      .split(RegExp(r'[\s\-_/]+'))
      .where((String w) => w.isNotEmpty)
      .map((String w) =>
          '${w[0].toUpperCase()}${w.substring(1).toLowerCase()}')
      .join(' ');
}

/// Canonical, deduped, taxonomy-ordered categories for a title.
/// Format evidence rides along: origin ko -> Manhwa, zh ->
/// Manhua, ja -> Manga (only when the source states origin).
List<String> mangaCanonicalTags(List<String> raw,
    {String origin = '', String format = ''}) {
  final Set<String> out = <String>{};
  for (final String t in raw) {
    final String c = mangaCanonicalCategory(t);
    if (c.isNotEmpty) out.add(c);
  }
  final String f = mangaCanonicalCategory(format);
  if (f.isNotEmpty) out.add(f);
  switch (origin.toLowerCase()) {
    case 'ko':
      out.add('Manhwa');
      break;
    case 'zh':
    case 'zh-hk':
      out.add('Manhua');
      break;
    case 'ja':
      out.add('Manga');
      break;
  }
  final List<String> list = out.toList()
    ..sort((String a, String b) {
      final int ia = mangaCategories.indexOf(a);
      final int ib = mangaCategories.indexOf(b);
      if (ia >= 0 && ib >= 0) return ia.compareTo(ib);
      if (ia >= 0) return -1;
      if (ib >= 0) return 1;
      return a.compareTo(b);
    });
  return list;
}

/// Categories present in a title set with counts, taxonomy
/// order first (for Genre Archives rows + filter sheet).
List<MapEntry<String, int>> mangaCategoryCounts(
    Iterable<List<String>> tagSets) {
  final Map<String, int> counts = <String, int>{};
  for (final List<String> tags in tagSets) {
    for (final String t in tags) {
      counts[t] = (counts[t] ?? 0) + 1;
    }
  }
  final List<MapEntry<String, int>> out = counts.entries.toList()
    ..sort((MapEntry<String, int> a, MapEntry<String, int> b) {
      final int byCount = b.value.compareTo(a.value);
      if (byCount != 0) return byCount;
      return a.key.compareTo(b.key);
    });
  return out;
}
