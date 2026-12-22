import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'bridge.dart';

class Channel {
  const Channel(this.name, this.url, this.group, this.category, this.logo);
  final String name, url, group, category, logo;
}

class Library {
  Library(this.channels) {
    for (final c in channels) {
      (categories[c.category] ??= []).add(c);
    }
  }
  final List<Channel> channels;
  final Map<String, List<Channel>> categories = {};
}

/// null while loading.
final library = ValueNotifier<Library?>(null);
final libraryError = ValueNotifier<bool>(false);

Future<void> loadLibrary() async {
  libraryError.value = false;
  library.value = null;
  try {
    final url = await getPref('playlist') ?? '';
    if (url.isNotEmpty) {
      try {
        library.value = Library(await fetchPlaylist(url));
        return;
      } catch (e) {
        debugPrint('Imported playlist failed, using built-in: $e');
      }
    }
    final data = await rootBundle.load('playlist.gz');
    final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    library.value = Library(await compute(_decode, bytes));
  } catch (e) {
    debugPrint('Playlist load failed: $e');
    libraryError.value = true;
  }
}

Future<List<Channel>> fetchPlaylist(String url) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  try {
    final res = await (await client.getUrl(Uri.parse(url))).close();
    if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
    final text =
        await res.transform(const Utf8Decoder(allowMalformed: true)).join();
    final list = await compute(parseM3u, text);
    if (list.isEmpty) throw const FormatException('No channels');
    return list;
  } finally {
    client.close();
  }
}

List<Channel> _decode(Uint8List bytes) =>
    parseM3u(utf8.decode(gzip.decode(bytes), allowMalformed: true));

// Adult entries are never loaded, including from imported playlists.
final _blocked = RegExp(
    r'xxx|mycam|\bmilf|porn|\badult|18\s*\+|\+\s*18|hentai|erotic|\bsex|\bjav|playboy|brazzers|redlight',
    caseSensitive: false);

final _attr = RegExp(r'([\w-]+)="([^"]*)"');

const _rules = {
  'Sports': r'sport',
  'News': r'news',
  'Music': r'music',
  'Movies': r'movie|cinema|film',
  'Anime': r'anime',
  'Kids': r'kid|child|cartoon|animation',
  'Religion': r'relig|islam|christ',
  'Documentary': r'documentary',
  'Education': r'educat',
  'Entertainment': r'entertain|comedy|series',
  'Lifestyle': r'lifestyle|fashion',
  'Culture': r'culture',
  'Travel': r'travel',
  'Food': r'food|cook',
  'Information': r'info|weather|legislat',
  'International': r'international',
  'General': r'general',
};
final _compiled = _rules.map((k, v) => MapEntry(k, RegExp(v, caseSensitive: false)));

String categoryOf(String group) {
  for (final e in _compiled.entries) {
    if (e.value.hasMatch(group)) return e.key;
  }
  return 'Uncategorized';
}

List<Channel> parseM3u(String text) {
  final out = <Channel>[];
  final seen = <String>{};
  String? info;
  String extGroup = '';
  for (final raw in const LineSplitter().convert(text)) {
    final line = raw.trim();
    if (line.startsWith('#EXTINF')) {
      info = line;
      extGroup = '';
    } else if (line.startsWith('#EXTGRP:')) {
      extGroup = line.substring(8).trim();
    } else if (line.isNotEmpty && !line.startsWith('#') && info != null) {
      final a = {for (final m in _attr.allMatches(info)) m[1]!: m[2]!};
      final comma = info.indexOf(',', info.lastIndexOf('"') + 1);
      final name = comma < 0 ? '' : info.substring(comma + 1).trim();
      final group = a['group-title'] ?? extGroup;
      if (name.isNotEmpty &&
          group.toUpperCase() != 'XX' &&
          !_blocked.hasMatch('$name $group $line') &&
          seen.add(line)) {
        out.add(Channel(name, line, group, categoryOf(group), a['tvg-logo'] ?? ''));
      }
      info = null;
    }
  }
  return out;
}
