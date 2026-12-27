// Manga 3-mode filter (All / Colorful / Sketch) — STAGED BACKEND ONLY,
// lane H, 2026-12-28. NO PUSH, no UI: Ruposh's layout image comes
// later, so this file deliberately contains zero widgets. It is pure
// Dart (imports only manga_sources.dart types, no Flutter) so the
// future tab/filter UI in manga.dart can bind to it without cycles,
// and so browse/search can filter before anything is rendered.
//
// Ruposh's modes:
//  - All      — everything, including titles we cannot classify.
//  - Colorful — colour comics: manhwa / manhua / webtoon / webcomic /
//               explicitly full-colour titles.
//  - Sketch   — black-and-white comics: (Japanese) manga and anything
//               explicitly B/W / monochrome.
//
// Classification honesty rule (same spirit as the adult gate and the
// dead-source rule in manga_sources.dart): a title is only seated in
// Colorful or Sketch on actual evidence — sampled page colour, its
// format/type, its tags, its origin, or a source whose very name/host
// is format-specific. No evidence = unknown, and unknown shows in
// All ONLY. It is never guessed into a colour tab, because a wrong
// tab is a broken promise the user can see. When a details fetch
// later brings genres/type, re-classifying the same title can
// promote unknown -> known; the classifier is stateless, so callers
// just run it again.
//
// Ruposh 2026-12-28 02:32: colorful আর black-and-white আলাদা করো —
// Colorful = manhwa/manhua/colour titles, Sketch = black-white
// manga, accurate per title/source, unknown All only, never guess.
// Recheck fixes in this pass: generic format "manga" is WEAK
// evidence (aggregators label manhwa "Manga" too) and must not beat
// a manhwa tag / Korean origin; contradictory explicit colour+B/W
// claims are unknown, not format-guessed; origin prefixes
// (ko-KR, zh-HK) classify; tags match per-tag, never across tag
// boundaries; page-colour sampling evidence added.

import 'manga_sources.dart';

/// The three user-facing modes (future tabs). Order is display order:
/// All, Colorful, Sketch.
enum MangaMode { all, colorful, sketch }

/// What a title/source actually is, colour-wise. Distinct from
/// [MangaMode] because a title is never "all" — it is colourful,
/// sketch, or honestly unknown.
enum MangaColorClass { colorful, sketch, unknown }

/// How strong the evidence behind a classification is. `explicit`
/// (format/tag says so) beats `origin` (ko/zh/ja origin) beats
/// `sourceHint` (format-specific source name/host). Callers may use
/// this to decide e.g. whether a badge is shown; filtering itself
/// treats every non-unknown class the same.
enum MangaClassConfidence { explicit, origin, sourceHint, none }

/// One classification verdict, with the reason kept for debugging and
/// for the future UI (e.g. an admin/long-press "why is this here").
class MangaClassification {
  const MangaClassification(this.colorClass, this.confidence, this.reason);

  final MangaColorClass colorClass;
  final MangaClassConfidence confidence;

  /// Short machine-readable reason, e.g. `format:manhwa`,
  /// `tag:full-color`, `origin:ko`, `source:webtoon-host`,
  /// `unknown:no-evidence`.
  final String reason;

  bool get isKnown => colorClass != MangaColorClass.unknown;

  static const MangaClassification unknown = MangaClassification(
    MangaColorClass.unknown,
    MangaClassConfidence.none,
    'unknown:no-evidence',
  );

  @override
  String toString() => 'MangaClassification($colorClass, $confidence, $reason)';
}

// ---------------------------------------------------------------------
// Mode <-> storage / labels
// ---------------------------------------------------------------------

/// Persisted pref key for the selected mode. Follows the existing
/// manga pref naming (mangaLibrary, mangaPage:, mangaOcr:,
/// mangaProg: in manga_sources.dart). Value is the enum name:
/// `all` | `colorful` | `sketch`.
const String mangaModePrefKey = 'mangaMode';

/// Default when nothing is stored yet, or the stored value is junk:
/// All — never hide titles from a user who never picked a tab.
const MangaMode mangaModeDefault = MangaMode.all;

String mangaModeToPref(MangaMode mode) => mode.name;

/// Tolerant decode: unknown/empty/null -> [mangaModeDefault].
/// Accepts a few obvious aliases so a hand-edited or older pref
/// (`colour`, `color`, `bw`, `black-and-white`) still lands right.
MangaMode mangaModeFromPref(String? raw) {
  switch ((raw ?? '').trim().toLowerCase()) {
    case 'colorful':
    case 'colourful':
    case 'color':
    case 'colour':
      return MangaMode.colorful;
    case 'sketch':
    case 'bw':
    case 'b/w':
    case 'black-and-white':
    case 'monochrome':
      return MangaMode.sketch;
    case 'all':
    default:
      return MangaMode.all;
  }
}

/// Display label for the future tab bar. Kept here so browse, search
/// and settings can never drift into three different spellings.
/// (UI language handling stays manga.dart's job; these are the
/// English source strings.)
String mangaModeLabel(MangaMode mode) => switch (mode) {
      MangaMode.all => 'All',
      MangaMode.colorful => 'Colorful',
      MangaMode.sketch => 'Sketch',
    };

/// Injected pref access, same bridge shape manga.dart already uses
/// (`getPref`/`setPref` returning Future<String?> / Future<void>).
/// Injected rather than imported so this file stays pure Dart.
typedef MangaPrefGet = Future<String?> Function(String key);
typedef MangaPrefSet = Future<void> Function(String key, String value);

Future<MangaMode> loadMangaMode(MangaPrefGet getPref) async =>
    mangaModeFromPref(await getPref(mangaModePrefKey));

Future<void> saveMangaMode(MangaPrefSet setPref, MangaMode mode) =>
    setPref(mangaModePrefKey, mangaModeToPref(mode));

// ---------------------------------------------------------------------
// Classification
// ---------------------------------------------------------------------

// Token sets are matched against normalized text (lowercase, every
// non-alphanumeric run collapsed to one space), as whole words or
// whole phrases — never substrings, so a title containing "colorful"
// or a host containing "toon" inside another word cannot misfire.
const Set<String> _colorfulFormats = <String>{
  'manhwa', // Korean, colour by default
  'manhua', // Chinese, colour by default
  'webtoon',
  'webcomic',
  'web comic',
  'long strip',
  'longstrip',
  'vertical comic',
};

const Set<String> _sketchFormats = <String>{
  'manga', // Japanese manga is B/W unless explicitly coloured
  'doujinshi',
  'doujin',
};

const Set<String> _explicitColorTags = <String>{
  'full color',
  'full colour',
  'colored',
  'coloured',
  'color',
  'colour',
  'in color',
  'in colour',
  'colorized',
  'colourised',
  'colorised',
};

const Set<String> _explicitSketchTags = <String>{
  'black and white',
  'black white', // "black & white" normalizes to this
  'b w',
  'bw',
  'monochrome',
  'monochromatic',
  'grayscale',
  'greyscale',
  'sketch',
};

String _normalize(String s) =>
    s.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();

/// True when [token] (already normalized) appears in [normalized] as
/// a whole word/phrase.
bool _hasToken(String normalized, String token) =>
    normalized == token ||
    normalized.startsWith('$token ') ||
    normalized.endsWith(' $token') ||
    normalized.contains(' $token ');

String? _firstToken(String normalized, Set<String> tokens) {
  for (final String t in tokens) {
    if (_hasToken(normalized, t)) return t;
  }
  return null;
}

/// Per-tag matching: tags are matched one by one, never joined —
/// joining let a phrase span two unrelated tags (["black", "and
/// white hair"] reading as "black and white").
String? _firstTokenInTags(List<String> tagList, Set<String> tokens) {
  for (final String tag in tagList) {
    final String? hit = _firstToken(tag, tokens);
    if (hit != null) return hit;
  }
  return null;
}

/// Generic format words are weak Sketch evidence: aggregators put
/// manhwa/manhua under type "Manga" (Madara's post type literally is
/// wp-manga), and doujinshi can be full colour. A weak verdict
/// seats a title in Sketch only when nothing colourful contradicts
/// it — a manhwa tag or Korean/Chinese origin beats it.
bool _isWeakSketch(MangaClassification c) =>
    c.colorClass == MangaColorClass.sketch &&
    (c.reason == 'format:manga' ||
        c.reason == 'format:doujinshi' ||
        c.reason == 'format:doujin' ||
        c.reason == 'tag:manga' ||
        c.reason == 'tag:doujinshi' ||
        c.reason == 'tag:doujin' ||
        c.reason == 'title-bracket:format:manga' ||
        c.reason == 'title-bracket:format:doujinshi' ||
        c.reason == 'title-bracket:format:doujin');

/// Classify from free-form evidence strings: a format/type field
/// (Madara `wp-manga` type, Themesia type, MangaDex
/// `originalLanguage` companion data, site "Type: Manhwa" rows) plus
/// genre/tag lists ([MangaDetails.genres] and friends).
///
/// Precedence, strongest first:
///  1. Explicit colour/B-W tag — beats format, so "full color manga"
///     is Colorful and a "black and white manhwa" is Sketch. BOTH
///     claimed at once is contradictory evidence: unknown (All
///     only), never format-guessed — only page-colour evidence in
///     [classifyMangaTitle] may resolve it, because that measures
///     this edition's actual pages.
///  2. Strong format/type — manhwa/manhua/webtoon = Colorful.
///  3. Colour format word as a tag (manhwa/webtoon/…) — beats the
///     weak generic format below, because aggregators label manhwa
///     type "Manga" all the time (Solo Leveling must not land in
///     Sketch from a generic type field).
///  4. Weak generic format/tag — manga/doujinshi = Sketch only when
///     nothing colourful above contradicted it. [classifyMangaTitle]
///     additionally lets a Korean/Chinese origin beat this level.
/// No match anywhere = unknown.
MangaClassification classifyMangaEvidence({
  String format = '',
  Iterable<String> tags = const <String>[],
}) {
  final String f = _normalize(format);
  final List<String> tagList =
      tags.map(_normalize).where((String t) => t.isNotEmpty).toList();

  // 1. Explicit colour / B-W, in format or tags (per-tag matching).
  final String? colorTag = _firstToken(f, _explicitColorTags) ??
      _firstTokenInTags(tagList, _explicitColorTags);
  final String? sketchTag = _firstToken(f, _explicitSketchTags) ??
      _firstTokenInTags(tagList, _explicitSketchTags);
  if (colorTag != null && sketchTag != null) {
    return const MangaClassification(MangaColorClass.unknown,
        MangaClassConfidence.none, 'unknown:contradictory-explicit');
  }
  if (colorTag != null) {
    return MangaClassification(MangaColorClass.colorful,
        MangaClassConfidence.explicit, 'tag:$colorTag');
  }
  if (sketchTag != null) {
    return MangaClassification(
        MangaColorClass.sketch, MangaClassConfidence.explicit, 'tag:$sketchTag');
  }

  // 2. Strong colour format field.
  final String? cf = _firstToken(f, _colorfulFormats);
  if (cf != null) {
    return MangaClassification(
        MangaColorClass.colorful, MangaClassConfidence.explicit, 'format:$cf');
  }

  // 3. Colour format word appearing only as a tag.
  final String? ct = _firstTokenInTags(tagList, _colorfulFormats);
  if (ct != null) {
    return MangaClassification(
        MangaColorClass.colorful, MangaClassConfidence.explicit, 'tag:$ct');
  }

  // 4. Weak generic format/tag (manga/doujinshi): Sketch, but only
  // reached with zero colourful evidence anywhere above.
  final String? sf = _firstToken(f, _sketchFormats);
  if (sf != null) {
    return MangaClassification(
        MangaColorClass.sketch, MangaClassConfidence.explicit, 'format:$sf');
  }
  final String? st = _firstTokenInTags(tagList, _sketchFormats);
  if (st != null) {
    return MangaClassification(
        MangaColorClass.sketch, MangaClassConfidence.explicit, 'tag:$st');
  }
  return MangaClassification.unknown;
}

/// Classify from origin language/country (MangaDex
/// `originalLanguage`, site "Country: KR" rows). This is the ORIGIN
/// of the work, never the translation/source language — an English
/// scanlation source says nothing about colour, so
/// [MangaSourceDef.language] is deliberately not used here (except
/// the raw-Japanese-publisher hint in [classifyMangaSource]).
MangaClassification classifyMangaOrigin(String origin) {
  final String o = _normalize(origin);
  // BCP-47 style values (ko-KR, zh-HK, ja-JP) classify by their
  // first subtag; the bare-code switch alone missed them.
  final String head = o.split(' ').first;
  switch (head) {
    case 'ko':
    case 'kr':
    case 'korean':
    case 'korea':
    case 'zh':
    case 'cn':
    case 'chinese':
    case 'china':
      return MangaClassification(
          MangaColorClass.colorful, MangaClassConfidence.origin, 'origin:$o');
    case 'ja':
    case 'jp':
    case 'japanese':
    case 'japan':
      return MangaClassification(
          MangaColorClass.sketch, MangaClassConfidence.origin, 'origin:$o');
    default:
      return MangaClassification.unknown;
  }
}

/// Source-level hint from the source's own identity. Only
/// format-specific names/hosts count: a host that calls itself
/// manhwa/webtoon/manhua is a colour source; a raw Japanese
/// publisher host (.jp) is a B/W manga source. Registry language
/// `ja` alone is NOT used: translation/source language says
/// nothing about colour (a Japanese-language webtoon source is
/// colour), same rule as [classifyMangaOrigin]. Generic
/// aggregators/scan groups (Asura, Flame, MangaDex, Komikindo, …)
/// carry both kinds, so they stay unknown here — their titles must
/// be classified per-title, and filtering must never drop a mixed
/// source from search fan-out (see [mangaSourceMayServe]).
MangaClassification classifyMangaSource(MangaSourceDef source) {
  final String name = _normalize(source.name);
  // Substring matching only inside id/host (manhuaplus.com,
  // manhwa-top…), where the format word is glued to the brand;
  // the display name must contain it as a whole word, so an
  // unrelated name containing the letters cannot misfire.
  final String idHost =
      _normalize('${source.id} ${source.baseUrl}').replaceAll(' ', '');
  for (final String token in const <String>['manhwa', 'manhua', 'webtoon']) {
    if (_hasToken(name, token) || idHost.contains(token)) {
      return MangaClassification(MangaColorClass.colorful,
          MangaClassConfidence.sourceHint, 'source:$token-host');
    }
  }
  final String host = Uri.tryParse(source.baseUrl)?.host ?? '';
  if (host.endsWith('.jp')) {
    return const MangaClassification(
        MangaColorClass.sketch, MangaClassConfidence.sourceHint, 'source:jp-host');
  }
  return MangaClassification.unknown;
}

/// Measured page-colour evidence for one title/edition, supplied
/// by whoever decoded page images (reader/prefetch sampling). This
/// is the strongest evidence there is — it measures THIS edition's
/// actual pages — but only when sampled honestly:
///  - [pagesSampled] counts INTERIOR pages only. Covers and page 1
///    are colour in plenty of B/W manga (colour insert), so a
///    caller must not count them; fewer than 2 interior pages is
///    never conclusive either way.
///  - [saturatedFraction] is the share of sampled pixels that are
///    clearly chromatic (see [mangaSaturatedFraction]); B/W scans
///    carry slight JPEG/paper tint, so the thresholds below keep a
///    wide unknown band instead of guessing near the line.
class MangaPageColorEvidence {
  const MangaPageColorEvidence({
    required this.pagesSampled,
    required this.saturatedFraction,
  });

  final int pagesSampled;

  /// 0..1 share of clearly chromatic pixels across sampled pages.
  final double saturatedFraction;
}

/// Share of clearly chromatic pixels in an RGB sample stream
/// (each record r/g/b 0..255, alpha already filtered by caller).
/// A pixel counts only when its channel spread is large in both
/// absolute and relative terms, so grey screentone, paper tint and
/// JPEG fringing around black ink do not read as colour.
double mangaSaturatedFraction(Iterable<({int r, int g, int b})> pixels) {
  int total = 0;
  int chromatic = 0;
  for (final ({int r, int g, int b}) p in pixels) {
    total++;
    final int hi = p.r > p.g ? (p.r > p.b ? p.r : p.b) : (p.g > p.b ? p.g : p.b);
    final int lo = p.r < p.g ? (p.r < p.b ? p.r : p.b) : (p.g < p.b ? p.g : p.b);
    // Spread >= 48/255 and >= 25% of brightness = clearly coloured.
    if (hi - lo >= 48 && (hi - lo) * 4 >= hi) chromatic++;
  }
  return total == 0 ? 0 : chromatic / total;
}

/// Verdict from page-colour evidence alone. Conservative bands:
///  - >= 8% chromatic pixels over >= 2 interior pages = Colorful
///    (a colour comic's backgrounds/skin/clothes clear this easily;
///    a B/W page with a small colour logo does not).
///  - <= 0.5% over >= 3 interior pages = Sketch (near-zero tint
///    residue only).
///  - Anything between, or too few pages = unknown. Never guessed.
MangaClassification classifyMangaPageColor(MangaPageColorEvidence? e) {
  if (e == null || e.pagesSampled < 2) return MangaClassification.unknown;
  if (e.saturatedFraction >= 0.08) {
    return const MangaClassification(MangaColorClass.colorful,
        MangaClassConfidence.explicit, 'page-color:chromatic');
  }
  if (e.pagesSampled >= 3 && e.saturatedFraction <= 0.005) {
    return const MangaClassification(MangaColorClass.sketch,
        MangaClassConfidence.explicit, 'page-color:monochrome');
  }
  return MangaClassification.unknown;
}

/// Classify one title with whatever evidence the caller has.
/// [MangaTitle] itself carries no format/tags (lane C type), so
/// browse/search rows usually arrive with only title+source; details
/// fetches add [format]/[tags]/[origin] via [MangaDetails.genres]
/// and site type rows; the reader can add [pageColor] once interior
/// pages are decoded. Evidence is tried strongest-first:
///
///  page colour > explicit/strong format+tags > bracket/URL colour
///  marker > origin > weak generic "manga" > source hint > unknown.
///
/// Weak generic "manga" sits below origin on purpose: a Korean
/// title an aggregator typed "Manga" is Colorful (Solo Leveling),
/// a Japanese one is Sketch (Chainsaw Man, Frieren) — origin is
/// the discriminating evidence, the generic type word is not.
///
/// The title text itself is NOT evidence ("Colorful Days" the manga
/// must not become Colorful), except bracketed format markers some
/// sites append, e.g. "Solo Leveling [Manhwa]" — those are read
/// from [MangaTitle.title] brackets and from format path segments
/// in the URL (`/manhwa/…`, `/webtoon/…`).
MangaClassification classifyMangaTitle(
  MangaTitle title, {
  MangaSourceDef? source,
  String format = '',
  Iterable<String> tags = const <String>[],
  String origin = '',
  MangaPageColorEvidence? pageColor,
}) {
  // Measured pages of this edition beat every metadata claim,
  // including contradictory explicit tags.
  MangaClassification c = classifyMangaPageColor(pageColor);
  if (c.isKnown) return c;

  c = classifyMangaEvidence(format: format, tags: tags);
  if (c.isKnown && !_isWeakSketch(c)) return c;
  final MangaClassification? weak = c.isKnown ? c : null;

  // Bracketed marker in the title, e.g. "[Manhwa]", "(Webtoon)".
  // A weak bracket ("[Manga]") is held to the same standard as a
  // weak format field: origin below may still beat it.
  MangaClassification? weakBracket;
  final RegExp bracket = RegExp(r'[\[\(]([^\]\)]{2,24})[\]\)]');
  for (final RegExpMatch m in bracket.allMatches(title.title)) {
    final MangaClassification b =
        classifyMangaEvidence(format: m.group(1) ?? '');
    if (!b.isKnown) continue;
    final MangaClassification verdict = MangaClassification(
        b.colorClass, b.confidence, 'title-bracket:${b.reason}');
    if (!_isWeakSketch(verdict)) return verdict;
    weakBracket ??= verdict;
  }

  // Format path segment in the title URL, e.g. /manhwa/solo-leveling.
  // Colour formats ONLY: Madara sites put every title — manhwa
  // included — under /manga/<slug>/, so a `manga` path segment is
  // routing, not evidence, and must never seat a title in Sketch.
  // Whole path segments only, so a slug like /manga/my-manhwa-life
  // (title words) does not count — only a routing segment that IS
  // the format word.
  final List<String> segments = (Uri.tryParse(title.url)?.pathSegments ??
          const <String>[])
      .map(_normalize)
      .toList();
  String? urlToken;
  for (final String seg in segments) {
    if (_colorfulFormats.contains(seg)) {
      urlToken = seg;
      break;
    }
  }
  if (urlToken != null) {
    return MangaClassification(MangaColorClass.colorful,
        MangaClassConfidence.explicit, 'url:format:$urlToken');
  }

  c = classifyMangaOrigin(origin);
  if (c.isKnown) return c;

  // Nothing colourful anywhere: the weak generic verdict stands.
  if (weak != null) return weak;
  if (weakBracket != null) return weakBracket;

  if (source != null) {
    c = classifyMangaSource(source);
    if (c.isKnown) return c;
  }
  return MangaClassification.unknown;
}

// ---------------------------------------------------------------------
// Filtering (browse + search share this; one filter, no drift)
// ---------------------------------------------------------------------

/// The one matching rule: All matches everything (unknown included);
/// Colorful/Sketch match only their own proven class. Unknown is
/// All-only, by design.
bool mangaModeMatches(MangaMode mode, MangaColorClass colorClass) =>
    switch (mode) {
      MangaMode.all => true,
      MangaMode.colorful => colorClass == MangaColorClass.colorful,
      MangaMode.sketch => colorClass == MangaColorClass.sketch,
    };

/// Generic filter for any row type (browse cards, search hits,
/// library entries): [classify] extracts the verdict per row.
/// Order is preserved; input is not mutated.
List<T> filterByMangaMode<T>(
  Iterable<T> items,
  MangaMode mode,
  MangaClassification Function(T item) classify,
) {
  if (mode == MangaMode.all) return List<T>.of(items);
  return items
      .where((T item) => mangaModeMatches(mode, classify(item).colorClass))
      .toList();
}

/// Convenience filter for the common case: [MangaTitle] rows plus a
/// source lookup (id -> def, e.g. built from mangaRegistrySeed) and
/// optional per-title evidence the caller already fetched
/// (keyed by title URL: format/tags/origin from a details call).
/// Titles with no evidence and a generic source classify unknown
/// and therefore appear in All only — browse/search callers that
/// want fuller Colorful/Sketch tabs should pass evidence as their
/// adapters learn to return type/tags, not loosen this filter.
List<MangaTitle> filterMangaTitles(
  Iterable<MangaTitle> titles,
  MangaMode mode, {
  Map<String, MangaSourceDef> sourceById = const <String, MangaSourceDef>{},
  Map<String, MangaTitleEvidence> evidenceByUrl =
      const <String, MangaTitleEvidence>{},
}) {
  return filterByMangaMode<MangaTitle>(titles, mode, (MangaTitle t) {
    final MangaTitleEvidence? e = evidenceByUrl[t.url];
    return classifyMangaTitle(
      t,
      source: sourceById[t.sourceId],
      format: e?.format ?? '',
      tags: e?.tags ?? const <String>[],
      origin: e?.origin ?? '',
      pageColor: e?.pageColor,
    );
  });
}

/// Per-title evidence bundle for [filterMangaTitles]; adapters fill
/// what their site actually states and leave the rest empty.
class MangaTitleEvidence {
  const MangaTitleEvidence({
    this.format = '',
    this.tags = const <String>[],
    this.origin = '',
    this.pageColor,
  });

  final String format;
  final List<String> tags;
  final String origin;
  final MangaPageColorEvidence? pageColor;
}

/// Counts per mode for future tab badges. `all` is the total;
/// colorful + sketch may sum to less than all (the remainder is
/// unknown, visible in All only) — the UI must not present the
/// three numbers as a partition.
Map<MangaMode, int> mangaModeCounts<T>(
  Iterable<T> items,
  MangaClassification Function(T item) classify,
) {
  int all = 0, colorful = 0, sketch = 0;
  for (final T item in items) {
    all++;
    switch (classify(item).colorClass) {
      case MangaColorClass.colorful:
        colorful++;
      case MangaColorClass.sketch:
        sketch++;
      case MangaColorClass.unknown:
        break;
    }
  }
  return <MangaMode, int>{
    MangaMode.all: all,
    MangaMode.colorful: colorful,
    MangaMode.sketch: sketch,
  };
}

/// Whether a source is worth querying at all under [mode] (search
/// fan-out / browse source picker). A source hint is NOT exclusivity:
/// a manhwa-named host can still carry a B/W title and vice versa,
/// and mixed/unknown sources serve every mode. So this returns true
/// unless the caller passes a proven [exclusiveClass] for the source
/// (e.g. a one-series source whose single title is classified) that
/// contradicts the mode. Title-level filtering after the fetch is
/// where Colorful/Sketch actually narrow results; dropping sources
/// here would silently lose titles, which standing rules forbid.
bool mangaSourceMayServe(
  MangaMode mode,
  MangaSourceDef source, {
  MangaColorClass? exclusiveClass,
}) {
  if (mode == MangaMode.all || exclusiveClass == null) return true;
  return mangaModeMatches(mode, exclusiveClass);
}

/// Sources to fan a search/browse out to under [mode]. With no
/// proven-exclusive sources this is the input unchanged (see
/// [mangaSourceMayServe]); it exists so the future UI has one call
/// site to tighten later if per-source exclusivity is ever proven.
List<MangaSourceDef> mangaSourcesForMode(
  Iterable<MangaSourceDef> sources,
  MangaMode mode, {
  Map<String, MangaColorClass> exclusiveClassBySourceId =
      const <String, MangaColorClass>{},
}) {
  return sources
      .where((MangaSourceDef s) => mangaSourceMayServe(mode, s,
          exclusiveClass: exclusiveClassBySourceId[s.id]))
      .toList();
}
