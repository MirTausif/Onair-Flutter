import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart';
import 'data.dart';
import 'live.dart';
import 'player_settings.dart';
import 'playlists.dart';
import 'scanner.dart';
import 'subtitle_settings.dart';
import 'theme.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.mode,
    required this.accent,
    required this.style,
    required this.onStyle,
    required this.onMode,
    required this.onAccent,
  });
  final ThemeMode mode;
  final String accent;
  final String style;
  final ValueChanged<String> onStyle;
  final ValueChanged<ThemeMode> onMode;
  final ValueChanged<String> onAccent;

  @override
  State<SettingsScreen> createState() => _SettingsState();
}

class _SettingsState extends State<SettingsScreen> {
  @override
  void initState() {
    super.initState();
    loadViewPrefs();
  }

  void _say(String text) => ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), behavior: SnackBarBehavior.floating));

  Future<void> _update() async {
    const ch = MethodChannel('onair');
    try {
      final r = await ch.invokeMethod<Map>('update');
      if (!mounted) return;
      final link = r?['url'] as String?;
      if (r?['newer'] != true || link == null) return _say('নতুন update নেই');
      final yes = await showDialog<bool>(
        context: context,
        builder: (d) => AlertDialog(
          title: const Text('নতুন update আছে'),
          content: Text('${r?['note'] ?? ''}'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(d, false),
                child: const Text('পরে')),
            FilledButton(
                onPressed: () => Navigator.pop(d, true),
                child: const Text('Download')),
          ],
        ),
      );
      if (yes == true) await ch.invokeMethod('openLink', {'value': link});
    } catch (e) {
      if (mounted) _say('Update দেখা গেল না। Internet ও login দেখুন।');
    }
  }

  Future<void> _clear() async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('সব data মুছবেন?'),
        content: const Text('Favorites, playlist link, token ও theme মুছে যাবে।'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: const Text('না')),
          FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: const Text('মুছুন')),
        ],
      ),
    );
    if (yes != true) return;
    await setPref('fav', '[]');
    await setPref('tmdb', '');
    for (final k in ['aspect', 'quality', 'background', 'userAgent', 'referer', 'scan', 'hideDead', 'subSize', 'subColor', 'subBg', 'subEdge', 'wrapped', 'layout', 'dataSaver', 'boost', 'subFont', 'recheck', 'lastScan', 'scanCount', 'gfx', 'subAlpha', 'subWin', 'subWinA']) {
      await setPref(k, '');
    }
    favorites.value = {};
    scanStatus.value = {};
    hideDead.value = false;
    gridLayout.value = true;
    dataSaver.value = false;
    widget.onMode(ThemeMode.system);
    widget.onAccent('mono');
    graphics.value = 'high';
    await setPref('playlist', '');
    await setPref('playlists', '');
    await loadLibrary();
    if (mounted) _say('মুছে ফেলা হয়েছে। App বন্ধ করে আবার খুলুন।');
  }

  Widget _head(String text) => Padding(
        padding: const EdgeInsets.only(top: 22, bottom: 10),
        child: Text(text,
            style: TextStyle(
                fontWeight: FontWeight.w700,
                color: Theme.of(context).colorScheme.onSurfaceVariant)),
      );

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final dark = c.brightness == Brightness.dark;
    final p = MediaQuery.paddingOf(context);
    return ListView(
      padding: EdgeInsets.fromLTRB(14, p.top + 16, 14, p.bottom + 16),
      children: [
        const Text('Settings',
            style: TextStyle(fontSize: 30, fontWeight: FontWeight.w800)),
        _head('Playlist'),
        const PlaylistSettings(),
        _head('Player'),
        const PlayerSettings(),
        _head('Channel scanner'),
        const ScannerSettings(),
        _head('Subtitles'),
        const SubtitleSettings(),
        _head('Appearance'),
        Glass(
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SegmentedButton<ThemeMode>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: ThemeMode.system, label: Text('System')),
                ButtonSegment(value: ThemeMode.dark, label: Text('Dark')),
                ButtonSegment(value: ThemeMode.light, label: Text('Light')),
              ],
              selected: {widget.mode},
              onSelectionChanged: (s) => widget.onMode(s.first),
            ),
            const SizedBox(height: 8),
            Row(children: [
              const Expanded(child: Text('Graphics')),
              DropdownButton<String>(
                value: graphics.value,
                items: const [
                  DropdownMenuItem(value: 'high', child: Text('High')),
                  DropdownMenuItem(value: 'balanced', child: Text('Balanced')),
                  DropdownMenuItem(value: 'lite', child: Text('Lite')),
                ],
                onChanged: (v) {
                  graphics.value = v!;
                  setPref('gfx', v);
                },
              ),
            ]),
            const SizedBox(height: 16),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final e in styles.entries)
                ChoiceChip(
                  label: Text(e.value),
                  selected: widget.style == e.key,
                  onSelected: (_) => widget.onStyle(e.key),
                ),
            ]),
            const SizedBox(height: 16),
            Wrap(spacing: 12, runSpacing: 12, children: [
              for (final e in accents.entries)
                Semantics(
                  button: true,
                  label: e.key,
                  selected: widget.accent == e.key,
                  child: GestureDetector(
                    onTap: () => widget.onAccent(e.key),
                    child: CircleAvatar(
                      radius: 20,
                      backgroundColor: widget.accent == e.key
                          ? c.onSurface
                          : Colors.transparent,
                      child: CircleAvatar(
                          radius: 16,
                          backgroundColor: e.value[dark ? 0 : 1]),
                    ),
                  ),
                ),
            ]),
          ]),
        ),
        _head('Channels'),
        Glass(
          child: ListenableBuilder(
            listenable: Listenable.merge([gridLayout, dataSaver]),
            builder: (_, __) => Column(children: [
              Row(children: [
                const Expanded(child: Text('Channel layout')),
                DropdownButton<bool>(
                  value: gridLayout.value,
                  items: const [
                    DropdownMenuItem(value: true, child: Text('Grid')),
                    DropdownMenuItem(value: false, child: Text('List')),
                  ],
                  onChanged: (v) {
                    gridLayout.value = v!;
                    setPref('layout', v ? 'grid' : 'list');
                  },
                ),
              ]),
              Row(children: [
                const Expanded(
                    child: Text('Data saver (no logos, max 480p)')),
                Switch(
                  value: dataSaver.value,
                  onChanged: (v) {
                    dataSaver.value = v;
                    setPref('dataSaver', v ? '1' : '');
                  },
                ),
              ]),
            ]),
          ),
        ),
        _head('Storage'),
        FutureBuilder<int?>(
          future:
              const MethodChannel('onair').invokeMethod<int>('storage'),
          builder: (_, s) => Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(s.data == null
                ? 'হিসাব করা হচ্ছে…'
                : 'App data: ${(s.data! / (1 << 20)).toStringAsFixed(1)} MB'),
          ),
        ),
        Glass(onTap: _clear, child: const Text('Clear all local data')),
        _head('App update'),
        Glass(onTap: _update, child: const Text('Check for update')),
        _head('About'),
        const Glass(child: Text('Onair\nThe first app of Mir Tausif')),
      ],
    );
  }
}
