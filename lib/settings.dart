import 'i18n.dart';
import 'adult.dart';
import 'epg.dart';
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
  bool fpsMeter = false;
  bool _dialogBusy = false; // update/clear double tap stacked dialogs
  bool _sheetBusy = false; // subtitle row double tap stacked sheets
  bool _fpsTouched = false; // tap before load lands wins
  // Cached: creating this future in build re-walked the whole app data
  // directory on every Settings rebuild (every toggle tap).
  late Future<int?> _storage;

  @override
  void initState() {
    super.initState();
    loadViewPrefs();
    _storage = _readStorage();
    _loadToggles();
  }

  bool _storageError = false;

  Future<int?> _readStorage() async {
    try {
      _storageError = false;
      return await const MethodChannel('onair')
          .invokeMethod<int>('storage');
    } catch (_) {
      // The Storage section sits below the fold: an erroring
      // future nobody has built a FutureBuilder for yet surfaced
      // as an unhandled async error. Remember and report inline.
      _storageError = true;
      return null;
    }
  }

  Future<void> _loadToggles() async {
    String? f;
    try {
      f = await getPref('fpsMeter');
    } catch (_) {
      return;
    }
    if (!mounted || _fpsTouched) return;
    setState(() => fpsMeter = f == '1');
    fpsMeterOn.value = fpsMeter;
  }

  void _say(String text) => ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), behavior: SnackBarBehavior.floating));

  Future<void> _update() async {
    if (_dialogBusy) return;
    _dialogBusy = true;
    try {
      await _updateInner();
    } finally {
      _dialogBusy = false;
    }
  }

  Future<void> _updateInner() async {
    const ch = MethodChannel('onair');
    try {
      final r = await ch.invokeMethod<Map>('update');
      if (!mounted) return;
      final link = r?['url'] as String?;
      if (r?['newer'] != true || link == null || link.isEmpty) {
        return _say('নতুন update নেই');
      }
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
    if (_dialogBusy) return;
    _dialogBusy = true;
    try {
      await _clearInner();
    } finally {
      _dialogBusy = false;
    }
  }

  Future<void> _clearInner() async {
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
    // Clear-all wipes the Adult PIN: without this, anyone holding
    // the phone could delete the PIN and turn 18+ on. PIN first.
    if (AdultGate.hasPin && !AdultGate.unlocked) {
      if (!mounted) return;
      if (!await askAdultPin(context, 'Enter PIN to clear data')) return;
    }
    // Native whole-file wipe first (dynamic manga/chat/browser keys
    // the list below cannot name); the list stays as a fallback if
    // the channel call ever fails.
    await clearAllPrefs();
    await setPref('fav', '[]');
    await setPref('tmdb', '');
    // Every pref key the app writes (grep getPref/setPref), incl. adult
    // history/collect/JAVair queues and recent searches — clear-all
    // used to leave those behind.
    const clearKeys = ['aspect', 'quality', 'background', 'userAgent', 'referer', 'scan', 'hideDead', 'subSize', 'subColor', 'subBg', 'subEdge', 'wrapped', 'layout', 'dataSaver', 'boost', 'subFont', 'recheck', 'lastScan', 'scanCount', 'gfx', 'adult18', 'adultPin', 'adultSitesOff', 'ytSubs', 'follows', 'catNames', 'recent', 'lang', 'style', 'theme', 'accent', 'fpsMeter', 'subAlpha', 'subWin', 'subWinA', 'recentSearches', 'epgLink', 'epgSources', 'playlistNames', 'removed', 'adultCollect', 'adultCollectOn', 'javAiHistory', 'sportSaved', 'pip', 'javQueue_jav-mism', 'javQueue_jav-mism-plus', 'javQueue_jav-gtj', 'javQueue_jav-neob', 'javAirResume_jav-mism', 'javAirResume_jav-mism-plus', 'javAirResume_jav-gtj', 'javAirResume_jav-neob', 'learnedDurations', 'exclusiveCreatorMeta', 'exclusiveLiked', 'exclusiveSaved', 'reelLiked', 'reelSaved', 'reelSavedMeta', 'shortLiked', 'shortSaved', 'javShortsAutoplay', 'wetreelAutoplay', 'actressSaved', 'continueWatching', 'downloads', 'links', 'communityDraft', 'showAiHistory', 'shellTab'];
    // One failed key must not abandon the rest of the wipe, and
    // ~70 sequential channel round-trips kept the clear spinner
    // (and the window to toggle things back on) open for seconds.
    await Future.wait([
      for (final k in clearKeys) setPref(k, '').catchError((_) {}),
    ]);
    favorites.value = {};
    recent.value = []; // Home kept showing cleared history in-memory
    // Like/save marks lived on in memory after the wipe and the next
    // toggle re-persisted the supposedly cleared set.
    for (final marks in [
      exclusiveLiked,
      exclusiveSaved,
      reelLiked,
      reelSaved,
      shortLiked,
      shortSaved,
      actressSaved,
    ]) {
      marks.ids.value = {};
    }
    scanStatus.value = {};
    hideDead.value = false;
    gridLayout.value = true;
    dataSaver.value = false;
    // Renamed categories and the EPG guide (memory + epg.json)
    // survived clear-all and the next rename re-persisted them.
    catNames.value = {};
    await clearGuide();
    // In-memory gate must match the cleared prefs, or Adult stays open
    // (and the PIN stays set) until the app is restarted.
    await AdultGate.setEnabled(false);
    await AdultGate.setPin('');
    AdultGate.sitesOff.value = {};
    fpsMeterOn.value = false;
    language.value = 'en';
    _storage = _readStorage();
    if (mounted) setState(() => fpsMeter = false);
    widget.onMode(ThemeMode.system);
    widget.onAccent('mono');
    widget.onStyle('liquid');
    graphics.value = 'high';
    await setPref('playlist', '');
    await setPref('playlists', '');
    await loadLibrary();
    if (mounted) _say('মুছে ফেলা হয়েছে। App বন্ধ করে আবার খুলুন।');
  }

  Widget _head(String text) => Padding(
        padding: const EdgeInsets.only(top: 26, bottom: 12),
        child: Text(text,
            style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: Theme.of(context).colorScheme.onSurfaceVariant)),
      );

  Widget _toggle(String label, bool value, ValueChanged<bool> onChanged) =>
      Row(children: [
        Expanded(child: Text(label, style: const TextStyle(fontSize: 16))),
        Switch(value: value, onChanged: onChanged),
      ]);

  Widget _row(String label, Widget control) => Row(children: [
        Expanded(child: Text(label, maxLines: 2, overflow: TextOverflow.ellipsis)),
        // Cap the control so a long value at a large font ellipsizes
        // inside Pick instead of overflowing the row. Fraction of
        // the screen, not a fixed 220: at 320dp the fixed cap left
        // the label ~70dp ('Color theme' wrapped to 3 lines).
        ConstrainedBox(
            constraints: BoxConstraints(
                maxWidth: (MediaQuery.sizeOf(context).width * .52)
                    .clamp(120.0, 220.0)),
            child: control),
      ]);

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final p = MediaQuery.paddingOf(context);
    // Order matches the settings screenshots.
    final sections = <Widget Function()>[
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head('Profile'),
            Glass(
              padding: const EdgeInsets.all(16),
              child: Row(children: [
                CircleAvatar(
                  radius: 26,
                  backgroundColor: c.onSurface.withValues(alpha: .12),
                  child: Icon(Icons.person, color: c.onSurface),
                ),
                const SizedBox(width: 14),
                const Expanded(
                    child: Text('mir tausif',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 19, fontWeight: FontWeight.w800))),
              ]),
            ),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('Playlist')),
            const PlaylistSettings(),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('Player')),
            const PlayerSettings(),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('Channel scanner')),
            const ScannerSettings(),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('Subtitles')),
            Glass(
              onTap: () async {
                if (_sheetBusy) return;
                _sheetBusy = true;
                try {
                  await showModalBottomSheet<void>(
                context: context,
                isScrollControlled: true,
                useSafeArea: true,
                builder: (sheet) => SafeArea(
                  child: SingleChildScrollView(
                    physics: const BouncingScrollPhysics(),
                    padding: const EdgeInsets.all(16),
                    child: Column(children: [
                      Row(children: [
                        const Expanded(
                            child: Text('Subtitles',
                                style: TextStyle(
                                    fontSize: 20,
                                    fontWeight: FontWeight.w800))),
                        IconButton(
                            onPressed: () => Navigator.pop(sheet),
                            icon: const Icon(Icons.close)),
                      ]),
                      const SubtitleSettings(),
                    ]),
                  ),
                ),
                  );
                } finally {
                  _sheetBusy = false;
                }
              },
              child: const Row(children: [
                Expanded(child: Text('Subtitle style')),
                Icon(Icons.chevron_right),
              ]),
            ),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('Program guide (EPG)')),
            const EpgSettings(),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('Appearance')),
            _row(
                tr('Language'),
                Pick<String>(
                    title: tr('Language'),
                    value: language.value,
                    items: languageNames,
                    onChanged: (v) {
                      setState(() => language.value = v);
                      setPref('lang', v);
                    })),
            _row(
                tr('Graphics'),
                Pick<String>(
                    title: tr('Graphics'),
                    value: graphics.value,
                    items: const {
                      'high': 'High',
                      'balanced': 'Balanced',
                      'lite': 'Lite'
                    },
                    onChanged: (v) {
                      setState(() => graphics.value = v);
                      setPref('gfx', v);
                    })),
            _row(
                tr('Theme'),
                Pick<ThemeMode>(
                    title: tr('Theme'),
                    value: widget.mode,
                    items: const {
                      ThemeMode.system: 'System',
                      ThemeMode.dark: 'Dark',
                      ThemeMode.light: 'Light',
                    },
                    onChanged: widget.onMode)),
            _row(
                tr('Style'),
                Pick<String>(
                    title: tr('Style'),
                    value: widget.style,
                    items: styles,
                    onChanged: widget.onStyle)),
            _row(
                tr('Color theme'),
                Pick<String>(
                    title: tr('Color theme'),
                    value: widget.accent,
                    items: {
                      for (final k in accents.keys)
                        k: k[0].toUpperCase() + k.substring(1)
                    },
                    onChanged: widget.onAccent)),
            _toggle('FPS meter', fpsMeter, (v) {
              _fpsTouched = true;
              setState(() => fpsMeter = v);
              fpsMeterOn.value = v;
              setPref('fpsMeter', v ? '1' : '');
            }),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('Channels')),
            ListenableBuilder(
              listenable: Listenable.merge([gridLayout, dataSaver]),
              builder: (_, __) => Column(children: [
                Row(children: [
                  const Expanded(child: Text('Channel layout')),
                  Pick<bool>(
                      title: 'Channel layout',
                      value: gridLayout.value,
                      items: const {true: 'Grid', false: 'List'},
                      onChanged: (v) {
                        gridLayout.value = v;
                        setPref('layout', v ? 'grid' : 'list');
                      }),
                ]),
                _toggle('Data saver (no logos, max 480p)', dataSaver.value,
                    (v) {
                  dataSaver.value = v;
                  setPref('dataSaver', v ? '1' : '');
                }),
              ]),
            ),
            // PIN-aware tile from adult.dart: this screen's old private
            // toggle turned 18+ on without asking the PIN.
            const IAmAbove18Tile(),
            // Only when the gate is truly open: with 18+ ON but PIN
            // locked, this section let anyone change/remove the PIN
            // (and flip adult sites) without entering it.
            ListenableBuilder(
              listenable:
                  Listenable.merge([AdultGate.enabled, AdultGate.unlockTick]),
              builder: (_, __) => AdultGate.open
                  ? const AdultSettingsSection()
                  : const SizedBox(),
            ),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('Storage')),
            FutureBuilder<int?>(
              future: _storage,
              builder: (_, snap) => Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(_storageError
                    ? 'Storage হিসাব করা গেল না'
                    : snap.data == null
                        ? 'হিসাব করা হচ্ছে…'
                        : 'App data: ${(snap.data! / (1 << 20)).toStringAsFixed(1)} MB'),
              ),
            ),
            Glass(onTap: _clear, child: const Text('Clear all local data')),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('App update')),
            Glass(onTap: _update, child: const Text('Check for update')),
            _head(tr('About')),
            const Glass(child: Text('Onair\nThe first app of Mir Tausif')),
          ]),
    ];
    return ListView.builder(
      physics: const BouncingScrollPhysics(),
      cacheExtent: 300, // 800 pre-built scanner/EPG sections at open
      padding: EdgeInsets.fromLTRB(14, p.top + 8, 14, p.bottom + 96),
      itemCount: sections.length,
      itemBuilder: (_, i) => RepaintBoundary(child: sections[i]()),
    );
  }
}
