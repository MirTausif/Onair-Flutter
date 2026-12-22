import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart';
import 'data.dart';
import 'theme.dart';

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
  bool busy = false;
  Map<String, String> names = {};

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
    final active = (await getPref('playlist') ?? '')
        .split('\n')
        .where((e) => e.isNotEmpty)
        .toSet();
    var links = <String>[];
    try {
      final s = await getPref('playlists');
      if (s != null && s.isNotEmpty) links = List<String>.from(jsonDecode(s));
    } catch (_) {}
    try {
      names = Map<String, String>.from(
          jsonDecode(await getPref('playlistNames') ?? '{}'));
    } catch (_) {}
    // A link imported by an older build is not in the saved list yet.
    for (final a in active) {
      if (a != builtInPlaylist && !links.contains(a)) links.add(a);
    }
    if (!mounted) return;
    setState(() {
      saved = links;
      ticked = active.isEmpty ? {builtInPlaylist} : active;
    });
  }

  void _say(String text) => ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), behavior: SnackBarBehavior.floating));

  Future<void> _apply(Set<String> next) async {
    setState(() {
      ticked = next.isEmpty ? {builtInPlaylist} : next;
      busy = true;
    });
    await setPref('playlist', ticked.join('\n'));
    await loadLibrary();
    if (mounted) setState(() => busy = false);
  }

  Future<String?> _askName(String title, String info, String start) {
    final text = TextEditingController(text: start);
    return showDialog<String>(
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
      if (name != null) {
        if (!saved.contains(key)) saved = [...saved, key];
        if (name.isNotEmpty) names[key] = name;
        await setPref('playlists', jsonEncode(saved));
        await _saveNames();
        url.clear();
        await _apply({key});
      }
    } catch (e) {
      if (mounted) _say('Playlist আনা গেল না। File বা link ঠিক আছে কিনা দেখুন।');
    }
    if (mounted) setState(() => busy = false);
  }

  Future<void> _import() async {
    final link = url.text.trim();
    if (!link.startsWith('http')) return _say('সঠিক playlist link দিন');
    await _add(link, '');
  }

  Future<void> _importFile() async {
    final path =
        await const MethodChannel('onair').invokeMethod<String>('openFile');
    if (path != null && mounted) await _add('file:$path', 'My playlist');
  }

  Future<void> _rename(String key) async {
    final name = await _askName('Rename', '', names[key] ?? '');
    if (name == null || name.isEmpty || !mounted) return;
    setState(() => names[key] = name);
    await _saveNames();
  }

  Future<void> _remove(String link) async {
    setState(() => saved = saved.where((e) => e != link).toList());
    await setPref('playlists', jsonEncode(saved));
    if (ticked.contains(link)) await _apply({...ticked}..remove(link));
  }

  /// Writes the channels now shown (all ticked playlists) to an M3U file.
  Future<void> _export() async {
    final channels = library.value?.channels ?? <Channel>[];
    if (channels.isEmpty) return _say('কোনো channel নেই');
    final text = StringBuffer('#EXTM3U\n');
    for (final c in channels) {
      final id = c.country.isEmpty ? '' : ' tvg-id="ch.${c.country}"';
      text.writeln('#EXTINF:-1$id tvg-logo="${c.logo}" '
          'group-title="${c.group}",${c.name}\n${c.url}');
    }
    final ok = await const MethodChannel('onair')
        .invokeMethod<bool>('saveFile', {'value': text.toString()});
    if (mounted && ok == true) _say('File save হয়েছে');
  }

  Widget _row(String key, String label) => CheckboxListTile(
        contentPadding: EdgeInsets.zero,
        controlAffinity: ListTileControlAffinity.leading,
        title: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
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
          _row(builtInPlaylist, 'Onair Playlist'),
          for (final link in saved) _row(link, names[link] ?? link),
          TextButton(
              onPressed: busy ? null : _export,
              child: const Text('Merge ticked playlists → save file')),
        ]),
      );
}
