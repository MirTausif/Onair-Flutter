import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart';
import 'data.dart';
import 'theme.dart';
import 'youtube.dart' show extractYouTubeStreams, youTubeTitle;
import 'i18n.dart' show tr;

// ---------------------------------------------------------------- account
// authMode/profileName/profileEmail live in bridge.dart (the admin
// gate there must read authMode; this file imports bridge, so the
// reverse was a cycle). Re-exported so existing imports of
// playlists.dart keep working unchanged.
// authMode: '' = no choice yet (login screen), 'guest' = entered
// as guest, 'google' = signed in with Google (bridge
// signInWithGoogle). Admin rows need 'google' AND native verified
// admin — a stale native session behind a guest profile shows none.
export 'bridge.dart' show authMode, profileEmail, profileName;

Future<void> loadAuthMode() async {
  try {
    final m = await getPref('authMode');
    authMode.value = m == 'guest' || m == 'google' ? m! : '';
    final n = await getPref('profileName');
    if (n != null && n.trim().isNotEmpty) profileName.value = n.trim();
    final e = await getPref('profileEmail');
    if (e != null) profileEmail.value = e.trim();
  } catch (_) {
    authMode.value = '';
    return;
  }
  if (authMode.value == 'guest') {
    // Kill any stale native Firebase/Google session left behind a
    // guest profile (the screenshot bug: admin rows visible while
    // the profile said guest). Profile stays plainly guest.
    profileName.value = 'Guest';
    profileEmail.value = '';
    adminVerified.value = false;
    await nativeSignOut();
  } else if (authMode.value == 'google') {
    // Reconcile with the native session before first frame: gone
    // session downgrades to login, live one refreshes name/email
    // and the admin verdict (applyChatUserState).
    await refreshAdminVerified();
  } else {
    adminVerified.value = false;
  }
}

Future<void> chooseGuest() async {
  // Guest first (admin gate closes this frame), then sign the
  // native session out so nothing stale survives behind the guest.
  authMode.value = 'guest';
  profileName.value = 'Guest';
  profileEmail.value = '';
  adminVerified.value = false;
  await setPref('authMode', 'guest');
  await setPref('profileName', 'Guest');
  await setPref('profileEmail', '');
  await nativeSignOut();
}

/// Sign out / switch account: native session out, back to the
/// login screen. Local data (favorites, playlists, My Shows)
/// stays on the phone.
Future<void> signOutToLogin() async {
  authMode.value = '';
  profileName.value = 'Guest';
  profileEmail.value = '';
  adminVerified.value = false;
  await setPref('authMode', '');
  await setPref('profileName', 'Guest');
  await setPref('profileEmail', '');
  await nativeSignOut();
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

// ------------------------------------------------------------ old sheets
/// White primary button, as the old app's .pri in its dialogs.
ButtonStyle _whitePri(BuildContext context) {
  final c = Theme.of(context).colorScheme;
  return FilledButton.styleFrom(
      backgroundColor: c.onSurface, foregroundColor: c.surface);
}

/// Import playlist sheet, exact old dialog: Choose File /
/// No file chosen, https://…/playlist.m3u + Fetch, CORS note,
/// preview, Cancel / Add playlist (white, disabled until a
/// preview loads). Returns (key, channelCount) on Add, where key
/// is the URL or "file:<path>"; null on Cancel (a picked file
/// copy is then deleted, never leaked).
Future<({String key, int count})?> showImportPlaylistSheet(
    BuildContext context) {
  return showModalBottomSheet<({String key, int count})>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => const _ImportPlaylistSheet(),
  );
}

class _ImportPlaylistSheet extends StatefulWidget {
  const _ImportPlaylistSheet();
  @override
  State<_ImportPlaylistSheet> createState() => _ImportSheetState();
}

class _ImportSheetState extends State<_ImportPlaylistSheet> {
  final url = TextEditingController();
  String? filePath; // openFile copy, ours to delete on cancel
  String? fileName;
  ({String key, int count, int groups})? preview;
  bool busy = false;
  String? error;
  bool added = false;

  @override
  void dispose() {
    url.dispose();
    // Delete the picked copy unless it is the added playlist
    // (adding a fetched URL must not leak the earlier pick).
    if (filePath != null && !(added && preview?.key == 'file:$filePath')) {
      _dropCopy(filePath!);
    }
    super.dispose();
  }

  static Future<void> _dropCopy(String path) async {
    if (!RegExp(r'/pl_\d+\.m3u$').hasMatch(path)) return;
    try {
      await File(path).delete();
    } catch (_) {}
  }

  Future<void> _preview(String key) async {
    setState(() {
      busy = true;
      error = null;
      preview = null;
    });
    try {
      final list = await fetchPlaylist(key);
      if (!mounted) return;
      setState(() => preview = (
            key: key,
            count: list.length,
            groups: {for (final ch in list) ch.category}.length,
          ));
    } catch (_) {
      if (mounted) {
        setState(() =>
            error = tr('Could not load playlist. Check the file or link.'));
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _chooseFile() async {
    if (busy) return;
    String? path;
    try {
      path =
          await const MethodChannel('onair').invokeMethod<String>('openFile');
    } catch (_) {
      if (mounted) setState(() => error = tr('Could not open file'));
      return;
    }
    if (path == null || !mounted) {
      if (path != null) await _dropCopy(path);
      return;
    }
    final old = filePath;
    final picked = path;
    setState(() {
      filePath = picked;
      fileName = picked.split('/').last;
    });
    if (old != null && old != path) await _dropCopy(old);
    await _preview('file:$path');
  }

  Future<void> _fetch() async {
    final link = url.text.trim();
    final uri = Uri.tryParse(link);
    if (uri == null ||
        !(uri.scheme == 'http' || uri.scheme == 'https') ||
        uri.host.isEmpty) {
      setState(() => error = tr('Enter a valid playlist link'));
      return;
    }
    await _preview(link);
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.fromLTRB(
          16, 0, 16, 16 + MediaQuery.viewInsetsOf(context).bottom),
      child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Import playlist',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
            const SizedBox(height: 14),
            Row(children: [
              OutlinedButton(
                  onPressed: busy ? null : _chooseFile,
                  child: const Text('Choose File')),
              const SizedBox(width: 10),
              Expanded(
                child: Text(fileName ?? 'No file chosen',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: c.onSurfaceVariant)),
              ),
            ]),
            const SizedBox(height: 12),
            Row(children: [
              Expanded(
                child: TextField(
                  controller: url,
                  keyboardType: TextInputType.url,
                  style: TextStyle(color: c.onSurface),
                  decoration:
                      const InputDecoration(hintText: 'https://…/playlist.m3u'),
                  onSubmitted: (_) => _fetch(),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                  onPressed: busy ? null : _fetch,
                  child: Text(busy ? '…' : 'Fetch')),
            ]),
            const SizedBox(height: 10),
            Text(
                'Remote fetch can fail because of CORS, authentication '
                'or mixed content. If it does, download the file and '
                'use the picker. Only import content you are '
                'authorised to watch.',
                style: TextStyle(fontSize: 12, color: c.onSurfaceVariant)),
            if (error != null) ...[
              const SizedBox(height: 8),
              Text(error!, style: TextStyle(fontSize: 12, color: c.error)),
            ],
            if (preview != null) ...[
              const SizedBox(height: 8),
              Text(
                  '${preview!.count} channels · ${preview!.groups} categories'),
            ],
            const SizedBox(height: 16),
            Row(mainAxisAlignment: MainAxisAlignment.end, children: [
              TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Cancel')),
              const SizedBox(width: 8),
              FilledButton(
                style: _whitePri(context),
                onPressed: preview == null || busy
                    ? null
                    : () {
                        added = true;
                        Navigator.pop(context,
                            (key: preview!.key, count: preview!.count));
                      },
                child: const Text('Add playlist'),
              ),
            ]),
          ]),
    );
  }
}

/// Play a stream link sheet, exact old dialog: URL
/// (https://…/stream.m3u8 or YouTube link), Name (optional),
/// Save to favorites toggle, note, Cancel / Play (white).
/// Direct streams play in the native player; a YouTube link
/// opens in the in-app browser (ExoPlayer cannot play a watch
/// page). Favorites use the shared favorites set; the name is
/// kept in the streamNames pref.
Future<void> showPlayStreamLinkSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => const _PlayStreamSheet(),
  );
}

class _PlayStreamSheet extends StatefulWidget {
  const _PlayStreamSheet();
  @override
  State<_PlayStreamSheet> createState() => _PlayStreamState();
}

class _PlayStreamState extends State<_PlayStreamSheet> {
  final url = TextEditingController();
  final name = TextEditingController();
  bool saveFav = false;
  bool _favTouched = false;
  bool busy = false;
  String? error;

  @override
  void dispose() {
    url.dispose();
    name.dispose();
    super.dispose();
  }

  static bool _isYouTube(Uri uri) {
    final h = uri.host.toLowerCase();
    return h == 'youtu.be' ||
        h == 'youtube.com' ||
        h.endsWith('.youtube.com') ||
        h == 'youtube-nocookie.com' ||
        h.endsWith('.youtube-nocookie.com');
  }

  Future<void> _play() async {
    if (busy) return;
    final link = url.text.trim();
    final uri = Uri.tryParse(link);
    if (uri == null ||
        !(uri.scheme == 'http' || uri.scheme == 'https') ||
        uri.host.isEmpty ||
        link.contains(RegExp(r'\s'))) {
      setState(() => error = tr('Enter a valid link'));
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await loadFavorites();
      if (saveFav != favorites.value.contains(link)) {
        await toggleFavorite(link);
      }
      var title = name.text.trim();
      if (title.isEmpty && _isYouTube(uri)) title = await youTubeTitle(link);
      final label = title.isEmpty ? 'Direct stream' : title;
      if (title.isNotEmpty) {
        Map<String, String> names = {};
        try {
          final decoded = jsonDecode(await getPref('streamNames') ?? '{}');
          if (decoded is Map) {
            names = {
              for (final e in decoded.entries)
                if (e.value is String) '${e.key}': e.value as String
            };
          }
        } catch (_) {}
        names[link] = label;
        await setPref('streamNames', jsonEncode(names));
      }
      if (!mounted) return;
      // Capture before pop: the sheet context dies with the sheet,
      // the snackbar needs the messenger above it.
      final messenger = ScaffoldMessenger.of(context);
      Navigator.pop(context);
      if (_isYouTube(uri)) {
        // YouTube link plays natively through the same extractor as
        // the YouTube tab; browser only on the explicit action.
        final id = uri.host.toLowerCase() == 'youtu.be'
            ? (uri.pathSegments.isEmpty ? '' : uri.pathSegments.first)
            : (uri.queryParameters['v'] ??
                (uri.pathSegments.length > 1 &&
                        (uri.pathSegments.first == 'shorts' ||
                            uri.pathSegments.first == 'live' ||
                            uri.pathSegments.first == 'embed')
                    ? uri.pathSegments[1]
                    : ''));
        final streams = await extractYouTubeStreams(id);
        if (streams.isNotEmpty) {
          await play([for (final s in streams) s.url],
              [for (final s in streams) '$label · ${s.label}'], 0,
              headers: streams.first.headers,
              audioUrls: [for (final s in streams) s.audioUrl ?? '']);
        } else {
          messenger.showSnackBar(SnackBar(
            content: Text(tr('Direct stream not found')),
            action: SnackBarAction(
              label: tr('Open in browser'),
              onPressed: () => browse(link),
            ),
          ));
        }
      } else {
        await play([link], [label], 0);
      }
    } catch (_) {
      if (mounted) setState(() => error = tr('Could not play'));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.fromLTRB(
          16, 0, 16, 16 + MediaQuery.viewInsetsOf(context).bottom),
      child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Play a stream link',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
            const SizedBox(height: 14),
            TextField(
              controller: url,
              autofocus: true,
              keyboardType: TextInputType.url,
              style: TextStyle(color: c.onSurface),
              decoration: const InputDecoration(
                  hintText: 'https://…/stream.m3u8 or YouTube link'),
              onSubmitted: (_) => _play(),
              onChanged: (v) async {
                // Toggle reflects an already-favourited link.
                await loadFavorites();
                if (mounted && !_favTouched && url.text.trim() == v.trim()) {
                  setState(() => saveFav = favorites.value.contains(v.trim()));
                }
              },
            ),
            const SizedBox(height: 12),
            TextField(
              controller: name,
              style: TextStyle(color: c.onSurface),
              decoration: const InputDecoration(hintText: 'Name (optional)'),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Save to favorites'),
              value: saveFav,
              onChanged: (v) => setState(() {
                saveFav = v;
                _favTouched = true;
              }),
            ),
            Text(
                'One direct stream (.m3u8, .mp4 …). The same browser '
                'limits apply as for playlists: CORS, mixed content '
                'and supported formats.',
                style: TextStyle(fontSize: 12, color: c.onSurfaceVariant)),
            if (error != null) ...[
              const SizedBox(height: 8),
              Text(error!, style: TextStyle(fontSize: 12, color: c.error)),
            ],
            const SizedBox(height: 16),
            Row(mainAxisAlignment: MainAxisAlignment.end, children: [
              TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Cancel')),
              const SizedBox(width: 8),
              FilledButton(
                style: _whitePri(context),
                onPressed: busy ? null : _play,
                child: const Text('Play'),
              ),
            ]),
          ]),
    );
  }
}

/// Import links and tick one or more playlists; ticked ones are merged.
/// Pref "playlist": ticked entries, one per line ("" = only Onair Playlist).
/// Pref "playlists": every saved link.
class PlaylistSettings extends StatefulWidget {
  const PlaylistSettings({super.key});
  @override
  State<PlaylistSettings> createState() => _PlaylistState();
}

class _PlaylistState extends State<PlaylistSettings> {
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

  Future<void> _load() async {
    String? playlistPref;
    try {
      playlistPref = await getPref('playlist');
    } catch (_) {}
    final active =
        (playlistPref ?? '').split('\n').where((e) => e.isNotEmpty).toSet();
    var links = <String>[];
    try {
      final s = await getPref('playlists');
      final dynamic decoded = (s == null || s.isEmpty) ? null : jsonDecode(s);
      // Filter, don't cast: one non-string entry emptied the list.
      if (decoded is List) {
        links = [
          for (final e in decoded)
            if (e is String) e
        ];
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
      final dynamic decoded = jsonDecode(await getPref('playlistMeta') ?? '{}');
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
    final result = await showGlassDialog<String>(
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
    // Exit animation rebuilds the field after the future completes.
    Future<void>.delayed(const Duration(milliseconds: 400), text.dispose);
    return result;
  }

  Future<void> _saveNames() => setPref('playlistNames', jsonEncode(names));

  /// Old Import playlist sheet (preview inside the sheet), then
  /// the name prompt, then save + tick it (keeping other ticks).
  Future<void> _importSheet() async {
    if (busy) return;
    final picked = await showImportPlaylistSheet(context);
    if (picked == null || !mounted) return;
    final name = await _askName('Import preview', '${picked.count} channels',
        picked.key.startsWith('file:') ? 'My playlist' : '');
    if (name == null || !mounted) {
      // Cancelled at the name prompt: drop the picked file copy.
      if (picked.key.startsWith('file:') && !saved.contains(picked.key)) {
        await _dropCopy(picked.key.substring(5));
      }
      return;
    }
    setState(() => busy = true);
    try {
      if (!saved.contains(picked.key)) saved = [...saved, picked.key];
      if (name.isNotEmpty) names[picked.key] = name;
      meta[picked.key] = {
        'count': picked.count,
        'at': DateTime.now().toIso8601String(),
      };
      await setPref('playlistMeta', jsonEncode(meta));
      await setPref('playlists', jsonEncode(saved));
      await _saveNames();
      await _apply({...ticked, picked.key});
    } catch (e) {
      debugPrint('Playlist save failed: $e');
      if (mounted) _say(tr('Playlist could not be saved'));
    } finally {
      if (mounted) setState(() => busy = false);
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
    if (channels.isEmpty) return _say(tr('No channels'));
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
      if (mounted && ok == true) _say(tr('File saved'));
    } catch (e) {
      debugPrint('Export failed: $e');
      if (mounted) _say(tr('File could not be saved'));
    }
  }

  String _metaLine(String key) {
    final m = meta[key];
    if (m == null) return tr('Count/date unknown — import again to save it');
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
                    : tr('Onair Playlist · {n} channels').replaceAll('{n}', '${lib.channels.length}')))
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
            : (on) => _apply(
                on == true ? {...ticked, key} : ({...ticked}..remove(key))),
      );

  @override
  Widget build(BuildContext context) => Glass(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Wrap(spacing: 8, runSpacing: 8, children: [
            FilledButton(
                onPressed: busy ? null : _importSheet,
                child: Text(busy ? tr('Loading… please wait') : 'Import playlist')),
          ]),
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
        ]),
      );
}
