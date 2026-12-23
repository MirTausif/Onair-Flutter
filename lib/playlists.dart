import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart';
import 'data.dart';
import 'show.dart';
import 'theme.dart';

// ---------------------------------------------------------------- account
// Shared account state lives here because this lane may only edit
// home/settings/playlists/main/shell and playlists.dart is already
// imported by settings (home/shell/main import it too, no cycle:
// playlists never imports them back).
//
// Firebase config nai in this build, so Google sign-in cannot really
// happen: the login screen says so honestly and only Guest enters.
// authMode: '' = no choice yet (login screen), 'guest' = entered.
final authMode = ValueNotifier<String>('');
final profileName = ValueNotifier<String>('Guest');

Future<void> loadAuthMode() async {
  try {
    final m = await getPref('authMode');
    authMode.value = m == 'guest' ? 'guest' : '';
    final n = await getPref('profileName');
    if (n != null && n.trim().isNotEmpty) profileName.value = n.trim();
  } catch (_) {
    authMode.value = '';
  }
}

Future<void> chooseGuest() async {
  authMode.value = 'guest';
  await setPref('authMode', 'guest');
}

/// Sign out / switch account: back to the login screen. Local data
/// (favorites, playlists, My Shows) stays on the phone.
Future<void> signOutToLogin() async {
  authMode.value = '';
  await setPref('authMode', '');
}

Future<void> saveProfileName(String name) async {
  final n = name.trim().isEmpty ? 'Guest' : name.trim();
  profileName.value = n;
  await setPref('profileName', n);
}

/// Old-app glass purple-blue accent, from the theme tokens
/// (accents['violet'] + accents['blue'], [dark, light] pairs).
LinearGradient onairAccentGradient(BuildContext context) {
  final dark = Theme.of(context).brightness == Brightness.dark;
  return LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [accents['violet']![dark ? 0 : 1], accents['blue']![dark ? 0 : 1]],
  );
}

Color onairAccentInk(BuildContext context) =>
    Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFF14101F)
        : Colors.white;

/// Import links and tick one or more playlists; ticked ones are merged.
/// Pref "playlist": ticked entries, one per line ("" = only Onair Playlist).
/// Pref "playlists": every saved link.
class PlaylistSettings extends StatefulWidget {
  const PlaylistSettings({super.key});
  @override
  State<PlaylistSettings> createState() => _PlaylistState();
}

class _PlaylistState extends State<PlaylistSettings> {
  final url = TextEditingController();
  List<String> saved = [];
  Set<String> ticked = {builtInPlaylist};
  bool busy = true; // until _load lands: ticks before it were overwritten
  Map<String, String> names = {};
  // key -> {count, at}: channel count + import date per playlist,
  // recorded on import (old app showed count + date on the row).
  Map<String, Map<String, dynamic>> meta = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    url.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    String? playlistPref;
    try {
      playlistPref = await getPref('playlist');
    } catch (_) {}
    final active = (playlistPref ?? '')
        .split('\n')
        .where((e) => e.isNotEmpty)
        .toSet();
    var links = <String>[];
    try {
      final s = await getPref('playlists');
      final dynamic decoded = (s == null || s.isEmpty) ? null : jsonDecode(s);
      // Filter, don't cast: one non-string entry emptied the list.
      if (decoded is List) {
        links = [for (final e in decoded) if (e is String) e];
      }
    } catch (_) {}
    try {
      final dynamic decoded =
          jsonDecode(await getPref('playlistNames') ?? '{}');
      if (decoded is Map) {
        names = {
          for (final e in decoded.entries)
            if (e.value is String) '${e.key}': e.value as String
        };
      }
    } catch (_) {}
    try {
      final dynamic decoded =
          jsonDecode(await getPref('playlistMeta') ?? '{}');
      if (decoded is Map) {
        meta = {
          for (final e in decoded.entries)
            if (e.value is Map)
              '${e.key}': Map<String, dynamic>.from(e.value as Map)
        };
      }
    } catch (_) {}
    // A link imported by an older build is not in the saved list yet.
    for (final a in active) {
      if (a != builtInPlaylist && !links.contains(a)) links.add(a);
    }
    if (!mounted) return;
    setState(() {
      saved = links;
      ticked = active.isEmpty ? {builtInPlaylist} : active;
      busy = false;
    });
  }

  void _say(String text) => ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), behavior: SnackBarBehavior.floating));

  Future<void> _apply(Set<String> next) async {
    if (!mounted) return;
    setState(() {
      ticked = next.isEmpty ? {builtInPlaylist} : next;
      busy = true;
    });
    try {
      await setPref('playlist', ticked.join('\n'));
      await loadLibrary();
    } catch (e) {
      debugPrint('Playlist apply failed: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<String?> _askName(String title, String info, String start) async {
    final text = TextEditingController(text: start);
    final result = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(title),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(info),
          TextField(
              controller: text,
              decoration: const InputDecoration(hintText: 'Playlist name')),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(c, text.text.trim()),
              child: const Text('Save')),
        ],
      ),
    );
    text.dispose();
    return result;
  }

  Future<void> _saveNames() => setPref('playlistNames', jsonEncode(names));

  /// Shows what is inside before anything is added.
  Future<void> _add(String key, String start) async {
    setState(() => busy = true);
    try {
      final list = await fetchPlaylist(key);
      if (!mounted) return;
      final groups = {for (final c in list) c.category}.length;
      final name = await _askName(
          'Import preview', '${list.length} channels · $groups categories', start);
      if (name != null && mounted) {
        if (!saved.contains(key)) saved = [...saved, key];
        if (name.isNotEmpty) names[key] = name;
        meta[key] = {
          'count': list.length,
          'at': DateTime.now().toIso8601String(),
        };
        await setPref('playlistMeta', jsonEncode(meta));
        await setPref('playlists', jsonEncode(saved));
        await _saveNames();
        url.clear();
        // Keep the other ticked playlists: importing one used to
        // untick Onair Playlist + everything else, shrinking the library.
        await _apply({...ticked, key});
      }
    } catch (e) {
      if (mounted) _say('Playlist আনা গেল না। File বা link ঠিক আছে কিনা দেখুন।');
    }
    if (mounted) setState(() => busy = false);
  }

  Future<void> _import() async {
    final link = url.text.trim();
    final uri = Uri.tryParse(link);
    if (uri == null ||
        !(uri.scheme == 'http' || uri.scheme == 'https') ||
        uri.host.isEmpty) {
      return _say('সঠিক playlist link দিন');
    }
    await _add(link, '');
  }

  Future<void> _importFile() async {
    try {
      final path =
          await const MethodChannel('onair').invokeMethod<String>('openFile');
      if (path != null && mounted) {
        await _add('file:$path', 'My playlist');
        // Cancelled/failed import: the openFile copy is not saved
        // anywhere, so delete it instead of leaking it in storage.
        if (!saved.contains('file:$path')) await _dropCopy(path);
      } else if (path != null) {
        await _dropCopy(path);
      }
    } catch (e) {
      debugPrint('Import file failed: $e');
      if (mounted) _say('File খোলা গেল না');
    }
  }

  Future<void> _rename(String key) async {
    final name = await _askName('Rename', '', names[key] ?? '');
    if (name == null || name.isEmpty || !mounted) return;
    setState(() => names[key] = name);
    await _saveNames();
  }

  /// Deletes an openFile copy (filesDir/pl_<millis>.m3u) and nothing
  /// else: the name check keeps a hand-edited pref from deleting
  /// arbitrary files through _remove.
  Future<void> _dropCopy(String path) async {
    if (!RegExp(r'/pl_\d+\.m3u$').hasMatch(path)) return;
    try {
      await File(path).delete();
    } catch (_) {}
  }

  Future<void> _remove(String link) async {
    setState(() {
      saved = saved.where((e) => e != link).toList();
      meta.remove(link);
    });
    await setPref('playlistMeta', jsonEncode(meta));
    await setPref('playlists', jsonEncode(saved));
    if (ticked.contains(link)) await _apply({...ticked}..remove(link));
    if (link.startsWith('file:')) await _dropCopy(link.substring(5));
  }

  /// Writes the channels now shown (all ticked playlists) to an M3U file.
  bool _exporting = false;
  static final _cleanRe = RegExp(r'["\r\n]');

  Future<void> _export() async {
    if (_exporting) return; // double tap opened two save dialogs
    _exporting = true;
    try {
      await _exportOnce();
    } finally {
      _exporting = false;
    }
  }

  Future<void> _exportOnce() async {
    final channels = library.value?.channels ?? <Channel>[];
    if (channels.isEmpty) return _say('কোনো channel নেই');
    final text = StringBuffer('#EXTM3U\n');
    // One compiled pattern: a fresh RegExp per field per channel
    // was ~48k compilations on a full library export.
    String clean(String s) => s.replaceAll(_cleanRe, ' ');
    for (final c in channels) {
      final id = c.country.isEmpty ? '' : ' tvg-id="ch.${c.country}"';
      text.writeln('#EXTINF:-1$id tvg-logo="${clean(c.logo)}" '
          'group-title="${clean(c.group)}",${clean(c.name)}\n${c.url}');
    }
    try {
      final ok = await const MethodChannel('onair')
          .invokeMethod<bool>('saveFile', {'value': text.toString()});
      if (mounted && ok == true) _say('File save হয়েছে');
    } catch (e) {
      debugPrint('Export failed: $e');
      if (mounted) _say('File save হলো না');
    }
  }

  String _metaLine(String key) {
    final m = meta[key];
    if (m == null) return 'Count/date jana nai — abar import korle save hobe';
    final count = m['count'];
    final at = DateTime.tryParse('${m['at'] ?? ''}');
    final date = at == null
        ? ''
        : ' · ${at.year}-${at.month.toString().padLeft(2, '0')}-${at.day.toString().padLeft(2, '0')}';
    return '${count is num ? '${count.toInt()} channels' : 'channels ?'}$date';
  }

  /// Saved playlists newest-first (only ones with a recorded date).
  List<String> get _recentlyAdded {
    final dated = [
      for (final k in saved)
        if (meta[k]?['at'] != null) k
    ]..sort((a, b) => '${meta[b]!['at']}'.compareTo('${meta[a]!['at']}'));
    return dated.take(5).toList();
  }

  Widget _row(String key, String label) => CheckboxListTile(
        contentPadding: EdgeInsets.zero,
        controlAffinity: ListTileControlAffinity.leading,
        title: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: key == builtInPlaylist
            ? ValueListenableBuilder(
                valueListenable: library,
                builder: (_, lib, __) => Text(lib == null
                    ? 'Onair Playlist · loading…'
                    : 'Onair Playlist · ${lib.channels.length} channels (ticked sob merge)'))
            : Text(_metaLine(key),
                maxLines: 1, overflow: TextOverflow.ellipsis),
        value: ticked.contains(key),
        secondary: key == builtInPlaylist
            ? null
            : Row(mainAxisSize: MainAxisSize.min, children: [
                IconButton(
                  tooltip: 'Rename',
                  icon: const Icon(Icons.edit_outlined),
                  onPressed: busy ? null : () => _rename(key),
                ),
                IconButton(
                  tooltip: 'Remove',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: busy ? null : () => _remove(key),
                ),
              ]),
        onChanged: busy
            ? null
            : (on) => _apply(on == true
                ? {...ticked, key}
                : ({...ticked}..remove(key))),
      );

  @override
  Widget build(BuildContext context) => Glass(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          TextField(
            controller: url,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(hintText: 'M3U link'),
          ),
          const SizedBox(height: 12),
          FilledButton(
              onPressed: busy ? null : _import,
              child: Text(busy ? 'আনা হচ্ছে…' : 'Import')),
          TextButton(
              onPressed: busy ? null : _importFile,
              child: const Text('Import from file')),
          if (_recentlyAdded.isNotEmpty) ...[
            const Padding(
              padding: EdgeInsets.only(top: 8, bottom: 4),
              child: Text('Recently added',
                  style: TextStyle(fontWeight: FontWeight.w700)),
            ),
            for (final k in _recentlyAdded)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.playlist_add_check),
                title: Text(names[k] ?? k,
                    maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(_metaLine(k)),
              ),
          ],
          _row(builtInPlaylist, 'Onair Playlist'),
          for (final link in saved) _row(link, names[link] ?? link),
          TextButton(
              onPressed: busy ? null : _export,
              child: const Text('Merge ticked playlists → save file')),
          TextButton.icon(
              onPressed: () => pushOnce(context, 
                  MaterialPageRoute<void>(
                      builder: (_) => const DownloadsScreen())),
              icon: const Icon(Icons.download_outlined),
              label: const Text('Downloads')),
        ]),
      );
}
