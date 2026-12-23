import 'i18n.dart';
import 'dart:convert';
import 'adult.dart';
import 'adult_fetch.dart' show allAdultSites, collectExport;
import 'epg.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart';
import 'channel.dart' show follows;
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
  bool _checkingUpdate = false;
  final ValueNotifier<bool> _collectOn = ValueNotifier<bool>(false);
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
    refreshAdminVerified();
    getPref('adultCollectOn')
        .then((v) => _collectOn.value = v == '1')
        .catchError((_) => false);
  }

  bool _storageError = false;

  @override
  void dispose() {
    _collectOn.dispose();
    super.dispose();
  }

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
    if (mounted) setState(() => _checkingUpdate = true);
    try {
      final r = await ch.invokeMethod<Map>('update');
      if (!mounted) return;
      final link = r?['url'] as String?;
      if (r?['newer'] != true || link == null || link.isEmpty) {
        return _say(tr('No new update'));
      }
      final yes = await showDialog<bool>(
        context: context,
        builder: (d) => AlertDialog(
          title: Text(tr('A new update is available')),
          content: Text('${r?['note'] ?? ''}'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(d, false),
                child: Text(tr('Later'))),
            FilledButton(
                onPressed: () => Navigator.pop(d, true),
                child: Text(tr('Download'))),
          ],
        ),
      );
      if (yes == true) await ch.invokeMethod('openLink', {'value': link});
    } catch (e) {
      if (mounted) {
        _say(tr('Update check failed — internet or update server problem. This does not mean there is no new update.'));
      }
    } finally {
      if (mounted) setState(() => _checkingUpdate = false);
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
        title: Text(tr('Delete all data?')),
        content: Text(tr('Favorites, playlist links, tokens and theme will be deleted.')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: Text(tr('No'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: Text(tr('Delete'))),
        ],
      ),
    );
    if (yes != true) return;
    // Clear-all wipes the Adult PIN: without this, anyone holding
    // the phone could delete the PIN and turn 18+ on. PIN first.
    if (AdultGate.hasPin && !AdultGate.unlocked) {
      if (!mounted) return;
      if (!await askAdultPin(context, tr('Enter PIN to clear data'))) return;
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
    const clearKeys = ['aspect', 'quality', 'background', 'userAgent', 'referer', 'scan', 'hideDead', 'subSize', 'subColor', 'subBg', 'subEdge', 'wrapped', 'layout', 'dataSaver', 'boost', 'subFont', 'recheck', 'lastScan', 'scanCount', 'gfx', 'adult18', 'adultPin', 'adultSitesOff', 'ytSubs', 'follows', 'catNames', 'recent', 'lang', 'style', 'theme', 'accent', 'fpsMeter', 'subAlpha', 'subWin', 'subWinA', 'recentSearches', 'epgLink', 'epgSources', 'playlistNames', 'removed', 'adultCollect', 'adultCollectOn', 'javAiHistory', 'sportSaved', 'pip', 'javQueue_jav-mism', 'javQueue_jav-mism-plus', 'javQueue_jav-gtj', 'javQueue_jav-neob', 'javAirResume_jav-mism', 'javAirResume_jav-mism-plus', 'javAirResume_jav-gtj', 'javAirResume_jav-neob', 'learnedDurations', 'exclusiveCreatorMeta', 'exclusiveLiked', 'exclusiveSaved', 'reelLiked', 'reelSaved', 'reelSavedMeta', 'shortLiked', 'shortSaved', 'javShortsAutoplay', 'wetreelAutoplay', 'actressSaved', 'continueWatching', 'downloads', 'links', 'communityDraft', 'showAiHistory', 'shellTab', 'authMode', 'profileName', 'pinRecoveryQ', 'pinRecoveryA', 'playlistMeta', 'updateLink', 'problemReports', 'scannerOn', 'recheckHours', 'deadAction', 'subBgColor', 'gamingRecent', 'gamingSearches', 'ytHistory', 'ytLiked', 'communityCache', 'myShowsLocal', 'myShowsDeleted', 'myShowsOrder', 'wrappedSince', 'streamNames', 'browserAds', 'browserDark', 'browserDesktop', 'fav', 'tmdb'];
    // One failed key must not abandon the rest of the wipe, and
    // ~70 sequential channel round-trips kept the clear spinner
    // (and the window to toggle things back on) open for seconds.
    await Future.wait([
      for (final k in clearKeys) setPref(k, '').catchError((_) {}),
    ]);
    favorites.value = {};
    // Kick follows are a global notifier: without this the cleared
    // list stayed on screen and the next toggle re-saved it whole.
    follows.value = [];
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
    if (mounted) _say(tr('Deleted. Close and reopen the app.'));
    // Account choice wiped too: back to the login screen.
    profileName.value = 'Guest';
    authMode.value = '';
  }


  // ---------------------------------------------------------- profile
  Future<void> _googleHonest() => showDialog<void>(
        context: context,
        builder: (d) => AlertDialog(
          title: Text(tr('Google login is not available yet')),
          content: Text(tr(
              'Firebase is not configured in this build, so Google '
              'login is not available. Stay in guest mode — your data '
              'is being saved '
              'on this phone. Google login will work once Firebase is '
              'configured.')),
          actions: [
            FilledButton(
                onPressed: () => Navigator.pop(d),
                child: Text(tr('Got it'))),
          ],
        ),
      );

  Future<void> _signOut() async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(tr('Sign out / switch account?')),
        content: Text(tr(
            'You will return to the login screen. Favorites, playlists and '
            'My Shows will stay on this phone and will not be deleted.')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: Text(tr('No'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: Text(tr('Sign out'))),
        ],
      ),
    );
    if (yes == true) await signOutToLogin();
  }

  Future<void> _editProfileName() async {
    final ctl = TextEditingController(text: profileName.value);
    final name = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(tr('Profile name')),
        content: TextField(
          controller: ctl,
          autofocus: true,
          maxLength: 40,
          decoration: InputDecoration(
              hintText: tr('Name (saved on this phone)')),
          onSubmitted: (v) => Navigator.pop(d, v),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d),
              child: Text(tr('Cancel'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, ctl.text),
              child: Text(tr('Save'))),
        ],
      ),
    );
    Future<void>.delayed(const Duration(milliseconds: 400), ctl.dispose);
    if (name != null) await saveProfileName(name);
  }

  // ------------------------------------------------- PIN + recovery
  static const _recoveryQuestions = [
    'What is your favorite car?',
    'What is your favorite toy?',
    'What is your favorite song?',
    'What is your school name?',
    'What is your favorite food?',
    'What is your childhood nickname?',
  ];

  /// Answer is never stored plain: FNV-1a hash of the normalised
  /// (trim + lowercase) answer, so checking is case-insensitive.
  static String _answerHash(String answer) {
    var h = 0x811c9dc5;
    for (final unit in answer.trim().toLowerCase().codeUnits) {
      h = ((h ^ unit) * 0x01000193) & 0xffffffff;
    }
    return h.toRadixString(16);
  }

  Future<void> _setPinWithRecovery() async {
    if (AdultGate.hasPin && !AdultGate.unlocked) {
      if (!await askAdultPin(context, tr('Enter current PIN'))) return;
      if (!mounted) return;
    }
    var question = _recoveryQuestions.first;
    final pin = TextEditingController();
    final repeat = TextEditingController();
    final answer = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => StatefulBuilder(
        builder: (d, setD) => AlertDialog(
          title: Text(tr('Set PIN with recovery question')),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              TextField(
                controller: pin,
                obscureText: true,
                keyboardType: TextInputType.number,
                maxLength: 8,
                decoration: InputDecoration(labelText: tr('New PIN')),
              ),
              TextField(
                controller: repeat,
                obscureText: true,
                keyboardType: TextInputType.number,
                maxLength: 8,
                decoration: InputDecoration(labelText: tr('Repeat PIN')),
              ),
              DropdownButtonFormField<String>(
                initialValue: question,
                isExpanded: true,
                decoration:
                    InputDecoration(labelText: tr('Recovery question')),
                items: [
                  for (final q in _recoveryQuestions)
                    DropdownMenuItem(value: q, child: Text(tr(q))),
                ],
                onChanged: (v) => setD(() => question = v ?? question),
              ),
              TextField(
                controller: answer,
                decoration: InputDecoration(
                    labelText: tr('Answer (case-insensitive)')),
              ),
            ]),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(d, false),
                child: Text(tr('Cancel'))),
            FilledButton(
                onPressed: () => Navigator.pop(d, true),
                child: Text(tr('Save'))),
          ],
        ),
      ),
    );
    final pinText = pin.text.trim();
    final repeatText = repeat.text.trim();
    final answerText = answer.text.trim();
    for (final ctl in [pin, repeat, answer]) {
      Future<void>.delayed(const Duration(milliseconds: 400), ctl.dispose);
    }
    if (ok != true || !mounted) return;
    if (pinText.length < 4) return _say(tr('PIN must be at least 4 digits'));
    if (pinText != repeatText) return _say(tr('Repeat PIN does not match'));
    if (answerText.isEmpty) return _say(tr('Enter a recovery answer'));
    await AdultGate.setPin(pinText);
    await setPref('pinRecoveryQ', question);
    await setPref('pinRecoveryA', _answerHash(answerText));
    if (mounted) {
      setState(() {});
      _say(tr('PIN and recovery question saved'));
    }
  }

  Future<void> _forgotPin() async {
    if (!AdultGate.hasPin) return _say(tr('No PIN is set'));
    final question = await getPref('pinRecoveryQ');
    final want = await getPref('pinRecoveryA');
    if (!mounted) return;
    if (question == null || question.isEmpty || want == null || want.isEmpty) {
      return showDialog<void>(
        context: context,
        builder: (d) => AlertDialog(
          title: Text(tr('No recovery question is set')),
          content: Text(tr('No recovery question was set for this PIN, so the PIN cannot be changed by answering. If you do not remember the PIN, the only way is Storage > Clear all local data (all local data will be deleted).')),
          actions: [
            FilledButton(
                onPressed: () => Navigator.pop(d),
                child: Text(tr('Got it'))),
          ],
        ),
      );
    }
    final answer = TextEditingController();
    final given = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(tr('Forgot PIN?')),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(tr(question)),
          TextField(
            controller: answer,
            autofocus: true,
            decoration: InputDecoration(
                labelText: tr('Answer (case-insensitive)')),
            onSubmitted: (v) => Navigator.pop(d, v),
          ),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d),
              child: Text(tr('Cancel'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, answer.text),
              child: Text(tr('Check'))),
        ],
      ),
    );
    Future<void>.delayed(const Duration(milliseconds: 400), answer.dispose);
    if (given == null || !mounted) return;
    if (_answerHash(given) != want) return _say(tr('Answer does not match'));
    // Correct answer: let them set a new PIN (with repeat).
    final pin = TextEditingController();
    final repeat = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(tr('Set a new PIN')),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
            controller: pin,
            obscureText: true,
            keyboardType: TextInputType.number,
            maxLength: 8,
            decoration: InputDecoration(labelText: tr('New PIN')),
          ),
          TextField(
            controller: repeat,
            obscureText: true,
            keyboardType: TextInputType.number,
            maxLength: 8,
            decoration: InputDecoration(labelText: tr('Repeat PIN')),
          ),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: Text(tr('Cancel'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: Text(tr('Save'))),
        ],
      ),
    );
    final pinText = pin.text.trim();
    final repeatText = repeat.text.trim();
    for (final ctl in [pin, repeat]) {
      Future<void>.delayed(const Duration(milliseconds: 400), ctl.dispose);
    }
    if (ok != true || !mounted) return;
    if (pinText.length < 4) return _say(tr('PIN must be at least 4 digits'));
    if (pinText != repeatText) return _say(tr('Repeat PIN does not match'));
    await AdultGate.setPin(pinText);
    if (mounted) {
      setState(() {});
      _say(tr('New PIN saved'));
    }
  }

  // ------------------------------------------------------------ admin
  String _fmtBytes(int bytes) => bytes >= 1 << 30
      ? '${(bytes / (1 << 30)).toStringAsFixed(2)} GB'
      : bytes >= 1 << 20
          ? '${(bytes / (1 << 20)).toStringAsFixed(1)} MB'
          : bytes >= 1024
              ? '${(bytes / 1024).toStringAsFixed(1)} KB'
              : '$bytes B';

  Future<int> _countPrefList(String key) async {
    try {
      final raw = await getPref(key);
      if (raw == null || raw.isEmpty) return 0;
      final decoded = jsonDecode(raw);
      return decoded is List ? decoded.length : 0;
    } catch (_) {
      return 0;
    }
  }

  Future<void> _statistics() async {
    if (!adminVerified.value) return;
    final shows = await _countPrefList('myShowsLocal');
    final collect = await _countPrefList('adultCollect');
    final reports = await _countPrefList('problemReports');
    final storage = await _readStorage();
    if (!mounted) return;
    final lines = [
      '${tr('Channels (merged library)')}: ${library.value?.channels.length ?? tr('loading')}',
      '${tr('Favorites')}: ${favorites.value.length}',
      '${tr('Recently watched')}: ${recent.value.length}',
      '${tr('My Shows (local)')}: $shows',
      '${tr('Collect entries')}: $collect',
      '${tr('Problem reports (local)')}: $reports',
      '${tr('App data')}: ${storage == null ? tr('unknown') : _fmtBytes(storage)}',
      '${tr('Account')}: ${authMode.value == 'guest' ? tr('Guest') : tr('Not signed in')} '
          '(${tr('Firebase is not configured')})',
    ];
    await showDialog<void>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(tr('App statistics (admins only)')),
        content: Text(lines.join('\n')),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(
                  ClipboardData(text: lines.join('\n')));
              if (d.mounted) Navigator.pop(d);
            },
            child: Text(tr('Copy')),
          ),
          FilledButton(
              onPressed: () => Navigator.pop(d),
              child: Text(tr('Close'))),
        ],
      ),
    );
  }

  Future<void> _setCollect(bool on) async {
    if (!adminVerified.value) return;
    _collectOn.value = on;
    await setPref('adultCollectOn', on ? '1' : '0');
    if (mounted) {
      _say(on ? tr('Collect mode started') : tr('Collect mode paused'));
    }
  }

  Future<void> _collectVerify() async {
    if (!adminVerified.value) return;
    if (!AdultGate.open) {
      return _say(tr('Collect verify needs 18+ ON and PIN unlock (from the Adult section)'));
    }
    await pushOnce(context,
        MaterialPageRoute<void>(
            builder: (_) => const AdultCollectScreen()));
    _collectOn.value = (await getPref('adultCollectOn')) == '1';
  }

  Future<void> _collectExport() async {
    if (!adminVerified.value) return;
    final entries = <Map<String, String>>[];
    try {
      final raw = await getPref('adultCollect');
      if (raw != null && raw.isNotEmpty) {
        for (final e in jsonDecode(raw) as List) {
          if (e is Map) {
            entries.add(
                {for (final kv in e.entries) '${kv.key}': '${kv.value}'});
          }
        }
      }
    } catch (_) {}
    if (!mounted) return;
    if (entries.isEmpty) return _say(tr('No collect entries'));
    await Clipboard.setData(ClipboardData(text: collectExport(entries)));
    if (mounted) _say(tr('{n} collect entries copied').replaceAll('{n}', '${entries.length}'));
  }

  Future<void> _publishUpdateLink() async {
    if (!adminVerified.value) return;
    final ctl = TextEditingController(
        text: await getPref('updateLink') ?? '');
    if (!mounted) {
      ctl.dispose();
      return;
    }
    final link = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(tr('Upload update link (admins only)')),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(tr('Firebase is not configured, so the link will not be published to a server — it will only be saved on this phone and copied.')),
          TextField(
            controller: ctl,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(hintText: 'https://…'),
          ),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d),
              child: Text(tr('Cancel'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, ctl.text.trim()),
              child: Text(tr('Save + copy'))),
        ],
      ),
    );
    Future<void>.delayed(const Duration(milliseconds: 400), ctl.dispose);
    if (link == null || !mounted) return;
    final uri = Uri.tryParse(link);
    if (link.isNotEmpty &&
        (uri == null || uri.scheme != 'https' || uri.host.isEmpty)) {
      return _say(tr('Enter a valid https link'));
    }
    await setPref('updateLink', link);
    if (link.isNotEmpty) {
      await Clipboard.setData(ClipboardData(text: link));
    }
    if (mounted) {
      _say(link.isEmpty
          ? tr('Update link deleted (local)')
          : tr('Link saved locally and copied, not published'));
    }
  }

  Future<void> _reportProblem() async {
    final ctl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(tr('Report a problem')),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(tr('Server reports are off (Firebase is not configured). The report will be saved on this phone and copied to the clipboard.')),
          TextField(
            controller: ctl,
            autofocus: true,
            maxLines: 4,
            decoration:
                InputDecoration(hintText: tr('What is the problem?')),
          ),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d),
              child: Text(tr('Cancel'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, ctl.text.trim()),
              child: Text(tr('Save report'))),
        ],
      ),
    );
    Future<void>.delayed(const Duration(milliseconds: 400), ctl.dispose);
    if (text == null || text.isEmpty || !mounted) return;
    final reports = <Map<String, String>>[];
    try {
      final raw = await getPref('problemReports');
      if (raw != null && raw.isNotEmpty) {
        for (final e in jsonDecode(raw) as List) {
          if (e is Map) {
            reports.add(
                {for (final kv in e.entries) '${kv.key}': '${kv.value}'});
          }
        }
      }
    } catch (_) {}
    reports.add({
      'text': text,
      'at': DateTime.now().toIso8601String(),
      'account': authMode.value,
    });
    await setPref('problemReports', jsonEncode(reports));
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      _say(tr('Report saved on this phone and copied ({n})').replaceAll('{n}', '${reports.length}'));
    }
  }

  Widget _head(String text) => Padding(
        padding: const EdgeInsets.only(top: 26, bottom: 12),
        child: Text(text,
            style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: Theme.of(context).colorScheme.onSurfaceVariant)),
      );

  Widget _subHead(String text) => Padding(
        padding: const EdgeInsets.only(top: 18, bottom: 8),
        child: Text(text,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
      );

  /// Old-app sized switch. The Material 3 default (52x32, solid
  /// off-white track in mono) read as a giant white pill on the
  /// phone; scale the switch itself down and keep the track
  /// translucent so ON/OFF is clear without dominating the row.
  /// Tap target stays the whole row via the callers' InkWell /
  /// this GestureDetector, so shrinking the pill loses no taps.
  Widget _smallSwitch(bool value, ValueChanged<bool> onChanged) =>
      SizedBox(
        width: 42,
        height: 28,
        child: FittedBox(
          fit: BoxFit.contain,
          child: Switch(
            value: value,
            onChanged: onChanged,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            trackColor: WidgetStateProperty.resolveWith((st) =>
                st.contains(WidgetState.selected)
                    ? Theme.of(context)
                        .colorScheme
                        .onSurface
                        .withValues(alpha: .85)
                    : Theme.of(context)
                        .colorScheme
                        .onSurface
                        .withValues(alpha: .14)),
            thumbColor: WidgetStateProperty.resolveWith((st) =>
                st.contains(WidgetState.selected)
                    ? Theme.of(context).colorScheme.surface
                    : Theme.of(context)
                        .colorScheme
                        .onSurface
                        .withValues(alpha: .75)),
            trackOutlineColor: WidgetStatePropertyAll(
                Theme.of(context).colorScheme.onSurface.withValues(alpha: .18)),
          ),
        ),
      );

  Widget _toggle(String label, bool value, ValueChanged<bool> onChanged) =>
      InkWell(
        onTap: () => onChanged(!value),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 46),
          child: Row(children: [
            Expanded(
                child: Text(label, style: const TextStyle(fontSize: 15))),
            const SizedBox(width: 10),
            _smallSwitch(value, onChanged),
          ]),
        ),
      );

  /// Compact 18+ tile (was adult.dart IAmAbove18Tile: full-height
  /// SwitchListTile with the giant default switch). Same gate
  /// behaviour: turning ON asks the PIN first when one is set.
  Widget _above18Tile() => ValueListenableBuilder<bool>(
        valueListenable: AdultGate.enabled,
        builder: (_, on, __) => Glass(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          child: InkWell(
            onTap: () async {
              final v = !on;
              if (v && AdultGate.hasPin && !AdultGate.unlocked) {
                if (!await askAdultPin(
                    context, tr('Enter PIN to enable 18+'))) {
                  return;
                }
              }
              await AdultGate.setEnabled(v);
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Row(children: [
                const Icon(Icons.no_adult_content, size: 22),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(tr('I am above 18'),
                            style: const TextStyle(fontSize: 15.5)),
                        Text(
                            on
                                ? tr('Adult section is ON')
                                : tr('Adult section is hidden everywhere'),
                            style: TextStyle(
                                fontSize: 12,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant)),
                      ]),
                ),
                const SizedBox(width: 10),
                _smallSwitch(on, (v) async {
                  if (v && AdultGate.hasPin && !AdultGate.unlocked) {
                    if (!await askAdultPin(
                        context, tr('Enter PIN to enable 18+'))) {
                      return;
                    }
                  }
                  await AdultGate.setEnabled(v);
                }),
              ]),
            ),
          ),
        ),
      );

  Future<void> _editAdultPin() async {
    // Changing/removing the PIN while locked must ask for it first.
    if (AdultGate.hasPin && !AdultGate.unlocked) {
      if (!await askAdultPin(context, tr('Enter current PIN'))) return;
      if (!mounted) return;
    }
    final ctl = TextEditingController();
    final pin = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(tr('Adult PIN')),
        content: TextField(
          controller: ctl,
          obscureText: true,
          keyboardType: TextInputType.number,
          maxLength: 8,
          decoration:
              InputDecoration(labelText: tr('New PIN (empty = remove)')),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d), child: Text(tr('Cancel'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, ctl.text.trim()),
              child: Text(tr('Save'))),
        ],
      ),
    );
    Future<void>.delayed(const Duration(milliseconds: 400), ctl.dispose);
    if (pin == null) return;
    await AdultGate.setPin(pin);
    if (mounted) setState(() {});
  }

  /// Compact Adult websites ON/OFF (was adult.dart
  /// AdultSettingsSection: dense SwitchListTiles that still grew
  /// tall from the subtitle + giant switch). One 46dp row per
  /// site, tag inline, small switch, whole row tappable.
  Widget _adultSitesSection() => Glass(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          InkWell(
            onTap: _editAdultPin,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 50),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(children: [
                  const Icon(Icons.pin, size: 22),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                              AdultGate.hasPin
                                  ? tr('Change / remove Adult PIN')
                                  : tr('Set Adult PIN'),
                              style: const TextStyle(fontSize: 15.5)),
                          Text(tr('Asked before Adult opens'),
                              style: TextStyle(
                                  fontSize: 12,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant)),
                        ]),
                  ),
                  const Icon(Icons.chevron_right, size: 20),
                ]),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
            child: Text(tr('Adult websites ON/OFF'),
                style: const TextStyle(
                    fontSize: 14, fontWeight: FontWeight.w700)),
          ),
          ValueListenableBuilder<Set<String>>(
            valueListenable: AdultGate.sitesOff,
            builder: (_, off, __) => Column(children: [
              for (final site in allAdultSites)
                InkWell(
                  onTap: () =>
                      AdultGate.setSiteOn(site.id, off.contains(site.id)),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 46),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Row(children: [
                        Expanded(
                          child: Text(site.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 14.5)),
                        ),
                        Text(site.tag.toUpperCase(),
                            style: TextStyle(
                                fontSize: 10.5,
                                letterSpacing: .6,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant)),
                        const SizedBox(width: 10),
                        _smallSwitch(!off.contains(site.id),
                            (v) => AdultGate.setSiteOn(site.id, v)),
                      ]),
                    ),
                  ),
                ),
            ]),
          ),
        ]),
      );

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
            _head(tr('Profile')),
            Glass(
              padding: const EdgeInsets.all(16),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(children: [
                      Container(
                        width: 52,
                        height: 52,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: onairAccentGradient(context),
                        ),
                        child: Icon(Icons.person,
                            color: onairAccentInk(context)),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              ValueListenableBuilder<String>(
                                valueListenable: profileName,
                                builder: (_, name, __) => Text(name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        fontSize: 19,
                                        fontWeight: FontWeight.w800)),
                              ),
                              Text(
                                  authMode.value == 'guest'
                                      ? tr('Guest · Firebase is not configured, data is saved on this phone')
                                      : tr('Not signed in'),
                                  maxLines: 2,
                                  style: TextStyle(
                                      fontSize: 12.5,
                                      color: c.onSurfaceVariant)),
                            ]),
                      ),
                      IconButton(
                        tooltip: tr('Edit name'),
                        icon: const Icon(Icons.edit_outlined),
                        onPressed: _editProfileName,
                      ),
                    ]),
                    const SizedBox(height: 12),
                    Wrap(spacing: 10, runSpacing: 10, children: [
                      OutlinedButton.icon(
                        onPressed: _googleHonest,
                        icon: const Text('G',
                            style: TextStyle(
                                fontWeight: FontWeight.w900,
                                color: Color(0xFF4285F4))),
                        label: Text(tr('Continue with Google')),
                      ),
                      OutlinedButton.icon(
                        onPressed: _signOut,
                        icon: const Icon(Icons.logout),
                        label: Text(tr('Sign out / switch account')),
                      ),
                    ]),
                  ]),
            ),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('Recently added')),
            const PlaylistSettings(),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('Player')),
            const PlayerSettings(),
            _subHead(tr('Channel scanner')),
            const ScannerSettings(),
            _subHead(tr('Subtitles')),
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
                        Expanded(
                            child: Text(tr('Subtitles'),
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
              child: Row(children: [
                Expanded(child: Text(tr('Subtitles'))),
                const Icon(Icons.chevron_right),
              ]),
            ),
            _subHead(tr('Program guide (EPG)')),
            const EpgSettings(),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('Appearance and data')),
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
                    items: {
                      'high': tr('High'),
                      'balanced': tr('Balanced'),
                      'lite': tr('Lite')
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
                    items: {
                      ThemeMode.system: tr('System'),
                      ThemeMode.dark: tr('Dark'),
                      ThemeMode.light: tr('Light'),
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
                        k: k == 'mono'
                            ? tr('Mono (black & white)')
                            : k[0].toUpperCase() + k.substring(1)
                    },
                    onChanged: widget.onAccent)),
            ValueListenableBuilder<bool>(
              valueListenable: adminVerified,
              builder: (_, adm, __) => adm
                  ? _toggle(tr('FPS meter (admin only)'), fpsMeter, (v) {
                      _fpsTouched = true;
                      setState(() => fpsMeter = v);
                      fpsMeterOn.value = v;
                      setPref('fpsMeter', v ? '1' : '');
                    })
                  : const SizedBox(),
            ),
            ListenableBuilder(
              listenable: Listenable.merge([gridLayout, dataSaver]),
              builder: (_, __) => Column(children: [
                Row(children: [
                  Expanded(child: Text(tr('Channel layout'))),
                  Pick<bool>(
                      title: tr('Channel layout'),
                      value: gridLayout.value,
                      items: {true: tr('Grid'), false: tr('List')},
                      onChanged: (v) {
                        gridLayout.value = v;
                        setPref('layout', v ? 'grid' : 'list');
                      }),
                ]),
                _toggle(tr('Data saver (no logos, cap auto quality at 480p)'), dataSaver.value,
                    (v) {
                  dataSaver.value = v;
                  setPref('dataSaver', v ? '1' : '');
                }),
              ]),
            ),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('Content')),
            // PIN-aware compact tile: turning 18+ on asks the PIN.
            _above18Tile(),
            Padding(
              padding: const EdgeInsets.only(left: 16, bottom: 4, top: 4),
              child: Text(
                  tr('Ticking this adds the Adult category to Categories. A 4-digit PIN is needed.'),
                  style: const TextStyle(fontSize: 12)),
            ),
            // PIN + recovery question (old app): set with repeat PIN,
            // forgot flow answers the question (case-insensitive).
            // Shown even while PIN-locked — forgot must be reachable.
            const SizedBox(height: 10),
            Glass(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Column(children: [
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              leading: const Icon(Icons.pin_outlined),
              title: Text(tr('Set PIN with recovery question')),
              subtitle: Text(AdultGate.hasPin
                  ? tr('PIN is set · can be changed with the recovery question')
                  : tr('Set a PIN and recovery question')),
              trailing: const Icon(Icons.chevron_right),
              onTap: _setPinWithRecovery,
            ),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              leading: const Icon(Icons.lock_reset),
              title: Text(tr('Forgot PIN?')),
              subtitle:
                  Text(tr('Answer the recovery question to set a new PIN')),
              trailing: const Icon(Icons.chevron_right),
              onTap: _forgotPin,
            ),
              ]),
            ),
            const SizedBox(height: 10),
            // Only when the gate is truly open: with 18+ ON but PIN
            // locked, this section let anyone change/remove the PIN
            // (and flip adult sites) without entering it.
            ListenableBuilder(
              listenable:
                  Listenable.merge([AdultGate.enabled, AdultGate.unlockTick]),
              builder: (_, __) =>
                  AdultGate.open ? _adultSitesSection() : const SizedBox(),
            ),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('Storage')),
            FutureBuilder<int?>(
              future: _storage,
              builder: (_, snap) => Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(children: [
                  Expanded(
                    child: Text(_storageError
                        ? tr('Could not calculate storage')
                        : snap.data == null
                            ? tr('Calculating…')
                            : '${tr('App data')}: ${_fmtBytes(snap.data!)}'),
                  ),
                  IconButton(
                    tooltip: tr('Refresh storage size'),
                    icon: const Icon(Icons.refresh),
                    onPressed: () =>
                        setState(() => _storage = _readStorage()),
                  ),
                ]),
              ),
            ),
            Glass(onTap: _clear, child: Text(tr('Clear all local data'))),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('App Update')),
            Glass(
                onTap: _update,
                child: Row(children: [
                  Expanded(child: Text(tr('Update now'))),
                  if (_checkingUpdate)
                    const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2))
                  else
                    const Icon(Icons.system_update_alt),
                ])),
            const SizedBox(height: 10),
            // Admin card lives inside App Update (old app order):
            // Upload update link, App statistics, Collect mode.
            // Verified admins only (old app): normal users never
            // see Collect / statistics / update-upload rows.
            ValueListenableBuilder<bool>(
              valueListenable: adminVerified,
              builder: (_, adm, __) => !adm
                  ? const SizedBox()
                  : Glass(
              padding: const EdgeInsets.all(16),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                        tr('Admin gate: Firebase is not configured, so admin status cannot be verified. The tools below are local — nothing goes to a server.'),
                        style: TextStyle(
                            fontSize: 12.5, color: c.onSurfaceVariant)),
                    const SizedBox(height: 8),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.link),
                      title: Text(tr('Upload update link (admins only)')),
                      subtitle: Text(tr(
                          'The build link will be saved on this phone and copied (publishing is off)')),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: _publishUpdateLink,
                    ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.bar_chart),
                      title: Text(tr('App statistics (admins only)')),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: _statistics,
                    ),
                    ValueListenableBuilder<bool>(
                      valueListenable: _collectOn,
                      builder: (_, on, __) => InkWell(
                        onTap: () => _setCollect(!on),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 52),
                          child: Row(children: [
                            const Icon(Icons.collections_bookmark, size: 22),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                        on
                                            ? tr('Collect mode (admins only): running (pause)')
                                            : tr('Collect mode (admins only): stopped (start)'),
                                        style:
                                            const TextStyle(fontSize: 15.5)),
                                    Text(
                                        tr('Admin collect — title pages are collected after Verify'),
                                        style: TextStyle(
                                            fontSize: 12,
                                            color: c.onSurfaceVariant)),
                                  ]),
                            ),
                            const SizedBox(width: 10),
                            _smallSwitch(on, _setCollect),
                          ]),
                        ),
                      ),
                    ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.verified_user),
                      title: Text(tr('Collect verify (admins only)')),
                      subtitle: Text(tr(
                          'Opens Cloudflare site Verify and the collect page')),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: _collectVerify,
                    ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.ios_share),
                      title: Text(tr('Collect export (admins only)')),
                      subtitle: Text(tr('Copies collected entries to the clipboard')),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: _collectExport,
                    ),
                  ]),
                  ),
            ),
            _head(tr('About')),
            Glass(
                child: Text(tr(
                        'Onair\nThe first app of Mir Tausif\nGuest mode: Firebase is not configured, data stays on this phone.') +
                    '\nBuild stamp: 2026-12-23 screenshot-fix-2 (beta-55+)')),
            const SizedBox(height: 10),
            Glass(
              onTap: _reportProblem,
              child: Row(children: [
                Expanded(child: Text(tr('Report a problem'))),
                const Icon(Icons.report_problem_outlined),
              ]),
            ),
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
