import 'dart:convert';

import 'package:flutter/material.dart';

import 'adult.dart' show AdultGate;
import 'bridge.dart';
import 'data.dart';
import 'i18n.dart';
import 'show.dart';
import 'show_fetch.dart';
import 'theme.dart' show pushOnce;
import 'voice_input.dart';

final _adultChannel = RegExp(
    r'xxx|mycam|\bmilf|porn|\badult|18\s*\+|\+\s*18|hentai|erotic|\bsex|\bjav|playboy|brazzers|redlight',
    caseSensitive: false);

// Lowercased names/groups cached by list identity: every keystroke
// lowercased all ~16k channel names again (typing lag).
List<Channel>? _findSrc;
List<String> _findNames = const [];
List<String?> _findGroups = const [];
List<bool> _findAdult = const [];

/// Every typed word must match; names starting with the query come first.
/// Matching is on showNorm text (accent/full-width folded, Bangla
/// kept) over name + group + category: "sports"/"news" found nothing
/// when the group was a country name, and "atn-bangla" missed
/// "ATN Bangla" on the hyphen.
List<Channel> findChannels(List<Channel> all, String query,
    {bool hideAdult = false}) {
  final capped = query.runes.length > 240
      ? String.fromCharCodes(query.runes.take(240))
      : query;
  final q = showNorm(capped);
  if (q.isEmpty) return const [];
  if (!identical(_findSrc, all) || _findNames.length != all.length) {
    _findSrc = all;
    _findNames = [for (final c in all) showNorm(c.name)];
    _findGroups = List<String?>.filled(all.length, null);
    // Adult flags once per library: the gate-off filter re-ran the
    // regex over every match (thousands for 'a') on every keystroke.
    _findAdult = [
      for (final c in all)
        _adultChannel.hasMatch('${c.name} ${c.group} ${c.category}')
    ];
  }
  final words = <String>[];
  for (final w in q.split(' ')) {
    if (!words.contains(w)) words.add(w);
    if (words.length >= 16) break;
  }
  final first = <Channel>[], second = <Channel>[], rest = <Channel>[];
  for (var i = 0; i < all.length; i++) {
    if (hideAdult && _findAdult[i]) continue;
    final c = all[i];
    final name = _findNames[i];
    if (!words.every((w) =>
        name.contains(w) ||
        (_findGroups[i] ??= showNorm('${c.group} ${c.category}'))
            .contains(w))) {
      continue;
    }
    if (name.startsWith(q)) {
      first.add(c);
    } else if (name.contains(q)) {
      second.add(c);
    } else {
      rest.add(c);
    }
  }
  // Reuse the first bucket instead of a fourth spread copy of
  // what can be thousands of matches on every keystroke.
  return first
    ..addAll(second)
    ..addAll(rest);
}

/// Global instant search (parts 6-7): channels + Show catalogue on every
/// keystroke, no debounce wait. The field uses explicit theme colours and
/// a filled background so typed text stays readable on glass themes.
class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key});
  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  final input = TextEditingController();
  List<Channel> channels = [];
  List<ShowItem> shows = [];
  List<String> recent = [];
  ShowCatalogue? cat;
  bool _opening = false;

  @override
  void initState() {
    super.initState();
    // Gate closing while this screen is open must re-filter the
    // results already on screen, not only the next keystroke.
    AdultGate.enabled.addListener(_search);
    AdultGate.unlockTick.addListener(_search);
    // Library finishing (or reloading) while this screen is open must
    // re-run the query: a query typed before the playlist landed
    // stayed on "not found" until the next keystroke.
    library.addListener(_search);
    _loadRecent();
    ShowCatalogue.load().then((c) {
      if (!mounted) return;
      setState(() => cat = c);
      _search();
    }).catchError((Object e) {
      debugPrint('Search catalogue failed: $e');
    });
  }

  @override
  void dispose() {
    AdultGate.enabled.removeListener(_search);
    AdultGate.unlockTick.removeListener(_search);
    library.removeListener(_search);
    input.dispose();
    super.dispose();
  }

  bool _recentTouched = false;

  Future<void> _loadRecent() async {
    try {
      final s = await getPref('recentSearches');
      // A search saved before this load landed is newer: the load
      // must not resurrect the old list over it.
      if (s != null && mounted && !_recentTouched) {
        setState(() => recent = [
              for (final e in jsonDecode(s) as List)
                if (e is String) e
            ].take(8).toList());
      }
    } catch (e) {
      debugPrint('Recent searches: $e');
    }
  }

  Future<void> _saveRecent(String raw) async {
    // Cap + case-insensitive dedupe: a pasted mega-query or
    // "Dune"/"dune" filled the recent list with junk duplicates.
    final q = raw.trim().runes.length > 120
        ? String.fromCharCodes(raw.trim().runes.take(120))
        : raw.trim();
    if (q.isEmpty) return;
    _recentTouched = true;
    final next = [
      q,
      ...recent.where((r) => r.toLowerCase() != q.toLowerCase())
    ].take(8).toList();
    if (mounted) setState(() => recent = next);
    await setPref('recentSearches', jsonEncode(next));
  }

  void _search() {
    if (!mounted) return;
    final q = input.text;
    setState(() {
      // Adult playlist channels never surface/play from global
      // search while the gate is OFF or PIN-locked (filtered
      // inside the scan from cached flags, same regex/fields).
      channels = findChannels(library.value?.channels ?? const [], q,
          hideAdult: !AdultGate.open);
      shows = cat?.search(q, limit: 40) ?? const [];
    });
  }

  Future<void> _openChannel(int i) async {
    if (_opening) return; // double tap launched the player twice
    _opening = true;
    try {
      await _openChannelOnce(i);
    } finally {
      _opening = false;
    }
  }

  Future<void> _openChannelOnce(int i) async {
    // Capture now: typing during the awaits below replaces [channels],
    // so the tapped index could point at a different channel.
    final list = channels;
    if (i < 0 || i >= list.length) return;
    if (await netType() == 'Offline') {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(tr('No internet connection'))));
      }
      return;
    }
    try {
      await _saveRecent(input.text.trim());
    } catch (_) {}
    if (!mounted) return;
    // playChannel, not raw play(): search-played channels were missing
    // from Recently watched / Continue on Home.
    if (!await playChannel(list, i) && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('No internet connection'))));
    }
  }

  Widget _header(String label) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
        child: Text(label,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
      );

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final empty = input.text.trim().isEmpty;
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        title: TextField(
          controller: input,
          autofocus: true,
          onChanged: (_) => _search(),
          textInputAction: TextInputAction.search,
          onSubmitted: (v) => _saveRecent(v.trim()).catchError((_) {}),
          style: TextStyle(color: scheme.onSurface, fontSize: 17),
          cursorColor: scheme.primary,
          decoration: InputDecoration(
            hintText: tr('Search channels, movies, series…'),
            hintStyle: TextStyle(color: scheme.onSurfaceVariant),
            filled: true,
            fillColor: scheme.surfaceContainerHighest,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: BorderSide(color: scheme.outline),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: BorderSide(color: scheme.outline),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: BorderSide(color: scheme.primary, width: 1.6),
            ),
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            suffixIcon: VoiceMicButton(
                controller: input,
                mode: VoiceMode.search,
                onSearch: (_) => _search()),
          ),
        ),
        actions: [
          IconButton(
            tooltip: tr('Clear'),
            icon: const Icon(Icons.close),
            onPressed: () {
              input.clear();
              _search();
            },
          ),
        ],
      ),
      body: empty
          ? ListView(children: [
              for (final r in recent)
                ListTile(
                  leading: const Icon(Icons.history),
                  title: Text(r,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  onTap: () {
                    input.text = r;
                    input.selection = TextSelection.collapsed(offset: r.length);
                    _search();
                  },
                ),
              if (recent.isNotEmpty)
                TextButton(
                    onPressed: () async {
                      _recentTouched = true;
                      setState(() => recent = []);
                      try {
                        await setPref('recentSearches', '[]');
                      } catch (_) {}
                    },
                    child: Text(tr('Clear history'))),
            ])
          : (channels.isEmpty && shows.isEmpty)
              ? Center(child: Text(tr('Nothing found')))
              // Builder, not children: channel matches are unbounded,
              // eager ListTiles for thousands of them jank every keystroke.
              : ListView.builder(
                  addAutomaticKeepAlives: false,
                  cacheExtent: 400,
                  itemCount: (shows.isEmpty ? 0 : shows.length + 1) +
                      (channels.isEmpty ? 0 : channels.length + 1),
                  itemBuilder: (context, index) {
                    var i = index;
                    if (shows.isNotEmpty) {
                      if (i == 0) return _header(tr('Show'));
                      i--;
                      if (i < shows.length) {
                        final item = shows[i];
                        return RepaintBoundary(child: ListTile(
                          leading: ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            // Empty poster must not hit the network stack.
                            // Source posters as fallbacks: a dead
                            // card poster showed a dead icon here
                            // while another site's poster worked.
                            child: showPosterImage(context, item.poster,
                                width: 42,
                                height: 60,
                                cacheWidth: 154,
                                fallbacks: [
                                  for (final s in item.sources) s.poster
                                ]),
                          ),
                          title: Text(item.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis),
                          // Poster source name is admin-only
                          // everywhere (old srcNameOk): this row
                          // printed it for every user.
                          subtitle: ValueListenableBuilder<bool>(
                            valueListenable: adminVerified,
                            builder: (_, bool admin, __) => Text(
                                [
                                  if (item.year.isNotEmpty) item.year,
                                  if (admin &&
                                      item.primarySite.isNotEmpty)
                                    item.primarySite,
                                  '${item.sources.length} sources',
                                  if (item.dub) 'DUB',
                                ].join(' · '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis),
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () {
                            _saveRecent(input.text.trim())
                                .catchError((_) {});
                            pushOnce(context, MaterialPageRoute<void>(
                                builder: (_) => ShowDetail(item)));
                          },
                        ));
                      }
                      i -= shows.length;
                    }
                    if (i == 0) return _header(tr('Channels'));
                    final c = channels[i - 1];
                    return ListTile(
                      title: Text(c.name,
                          maxLines: 2, overflow: TextOverflow.ellipsis),
                      // Category can be empty: fall back to the
                      // group, and drop the blank subtitle line
                      // when both are empty.
                      subtitle: c.category.isEmpty && c.group.isEmpty
                          ? null
                          : Text(
                              c.category.isNotEmpty ? c.category : c.group,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis),
                      trailing: const Icon(Icons.play_arrow),
                      onTap: () => _openChannel(i - 1),
                    );
                  },
                ),
    );
  }
}
