import 'i18n.dart';
import 'dart:convert';
import 'adult.dart';
import 'adult_fetch.dart' show collectExport;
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

  @override
  void initState() {
    super.initState();
    loadViewPrefs();
    _loadToggles();
    refreshAdminVerified();
    getPref('adultCollectOn')
        .then((v) => _collectOn.value = v == '1')
        .catchError((_) => false);
  }


  @override
  void dispose() {
    _collectOn.dispose();
    super.dispose();
  }

  Future<int?> _readStorage() async {
    try {
      return await const MethodChannel('onair')
          .invokeMethod<int>('storage');
    } catch (_) {
      // The Storage section sits below the fold: an erroring
      // future nobody has built a FutureBuilder for yet surfaced
      // as an unhandled async error. Remember and report inline.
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
    // Admin-only: a guest must not re-enable it from the saved pref
    // just by opening Settings (shell gates startup the same way).
    fpsMeterOn.value = fpsMeter && adminVerified.value;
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
    const clearKeys = ['aspect', 'quality', 'background', 'userAgent', 'referer', 'scan', 'hideDead', 'subSize', 'subColor', 'subBg', 'subEdge', 'wrapped', 'layout', 'dataSaver', 'boost', 'subFont', 'recheck', 'lastScan', 'scanCount', 'gfx', 'adult18', 'adultPin', 'adultSitesOff', 'ytSubs', 'follows', 'catNames', 'recent', 'lang', 'style', 'theme', 'accent', 'fpsMeter', 'subAlpha', 'subWin', 'subWinA', 'recentSearches', 'epgLink', 'epgSources', 'playlistNames', 'removed', 'adultCollect', 'adultCollectOn', 'javAiHistory', 'sportSaved', 'pip', 'javQueue_jav-mism', 'javQueue_jav-mism-plus', 'javQueue_jav-gtj', 'javQueue_jav-neob', 'javAirResume_jav-mism', 'javAirResume_jav-mism-plus', 'javAirResume_jav-gtj', 'javAirResume_jav-neob', 'learnedDurations', 'exclusiveCreatorMeta', 'exclusiveLiked', 'exclusiveSaved', 'reelLiked', 'reelSaved', 'reelSavedMeta', 'shortLiked', 'shortSaved', 'javShortsAutoplay', 'wetreelAutoplay', 'actressSaved', 'continueWatching', 'downloads', 'links', 'communityDraft', 'showAiHistory', 'shellTab', 'authMode', 'profileName', 'profileEmail', 'profilePhoto', 'pinRecoveryQ', 'pinRecoveryA', 'playlistMeta', 'updateLink', 'problemReports', 'scannerOn', 'recheckHours', 'deadAction', 'subBgColor', 'gamingRecent', 'gamingSearches', 'ytHistory', 'ytLiked', 'communityCache', 'myShowsLocal', 'myShowsDeleted', 'myShowsOrder', 'wrappedSince', 'streamNames', 'browserAds', 'browserDark', 'browserDesktop', 'fav', 'tmdb'];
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
    profileEmail.value = '';
    profilePhoto.value = '';
    adminVerified.value = false;
    authMode.value = '';
  }


  // ---------------------------------------------------------- profile
  bool _profileBusy = false;

  /// Profile tap: guest -> real Google sign-in; signed in -> sign
  /// out / switch account. Admin rows follow automatically: they
  /// need authMode 'google' AND native verified admin (bridge).
  Future<void> _profileTap() async {
    if (_profileBusy) return;
    if (authMode.value == 'google') {
      final String? action = await showDialog<String>(
        context: context,
        builder: (d) => AlertDialog(
          title: Text(profileName.value),
          content: Text(profileEmail.value.isEmpty
              ? tr('Sign out / switch account?')
              : '${profileEmail.value}\n\n'
                  '${tr('Sign out / switch account?')}'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(d),
                child: Text(tr('Cancel'))),
            TextButton(
                onPressed: () => Navigator.pop(d, 'switch'),
                child: Text(tr('Sign out / switch account'))),
            FilledButton(
                onPressed: () => Navigator.pop(d, 'out'),
                child: Text(tr('Sign out'))),
          ],
        ),
      );
      if (!mounted || action == null) return;
      if (action == 'out') {
        _profileBusy = true;
        fpsMeterOn.value = false;
        // authMode '' returns the app to the login screen; local
        // data stays. Native session is signed out too.
        await signOutToLogin();
        _profileBusy = false;
        return;
      }
      // Switch: fall through to the picker. Native sign-in signs
      // the Google client out first so the account chooser shows;
      // cancelling keeps the current session/profile untouched.
    }
    _profileBusy = true;
    final String code = await signInWithGoogle();
    _profileBusy = false;
    if (!mounted) return;
    if (code == 'ok') {
      // Admin may have just landed: restore the FPS pref for admins,
      // keep it off for everyone else.
      final String? f = await getPref('fpsMeter');
      if (mounted && !_fpsTouched) {
        setState(() => fpsMeter = f == '1');
        fpsMeterOn.value = fpsMeter && adminVerified.value;
      }
      return;
    }
    if (code == 'cancelled') return;
    await showDialog<void>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(tr(code.startsWith('not_configured')
            ? 'Google login is not available yet'
            : 'Sign in')),
        content: Text(tr(code.startsWith('not_configured')
            ? 'Firebase is not configured in this build, so Google '
                'login is not available. Stay in guest mode — your data is being saved '
                'on this phone. Google login will work once Firebase is '
                'configured.'
            : 'Could not load. Try again') +
            // Exact missing piece / native error code, e.g.
            // (missing:google_app_id), (google:10).
            (code.contains(':')
                ? '\n(${code.split(':').skip(1).join(':')})'
                : '')),
        actions: [
          FilledButton(
              onPressed: () => Navigator.pop(d),
              child: Text(tr('Got it'))),
        ],
      ),
    );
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
    final stats = await appStatsLoad();
    if (!mounted) return;
    final lines = [
      '${tr('Channels (merged library)')}: ${library.value?.channels.length ?? tr('loading')}',
      '${tr('Favorites')}: ${favorites.value.length}',
      '${tr('Recently watched')}: ${recent.value.length}',
      '${tr('My Shows (local)')}: $shows',
      '${tr('Collect entries')}: $collect',
      '${tr('Problem reports (local)')}: $reports',
      '${tr('App data')}: ${storage == null ? tr('unknown') : _fmtBytes(storage)}',
      'sharedSites: ${sharedSites.value.length}',
      'hides: ${hides.value.length}',
      'appStats installs: ${stats.length}'
          '${stats.isEmpty ? ' (Firebase not configured or no records)' : ''}',
      '${tr('Account')}: ${authMode.value == 'google' ? (profileEmail.value.isEmpty ? profileName.value : profileEmail.value) : authMode.value == 'guest' ? tr('Guest') : tr('Not signed in')}',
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
          Text(tr('The link will only be saved on this phone and copied.')),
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
          Text(tr('The report will be saved on this phone and copied to the clipboard.')),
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

  /// Adult PIN row only. Ruposh 2026-12-23: the adult website
  /// ON/OFF toggle list must not show in Settings; every site
  /// stays ON internally (AdultGate.siteOn is always true).
  Widget _adultPinSection() => Glass(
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
    // Old app Settings: dark navy list in every theme.
    final base = Theme.of(context);
    return Theme(
      data: base.copyWith(
        brightness: Brightness.dark,
        colorScheme: const ColorScheme.dark(
          surface: Color(0xFF0B1428),
          onSurface: Color(0xFFF2F5FF),
          onSurfaceVariant: Color(0xFFA9B4CC),
          primary: Color(0xFFF2F5FF),
          onPrimary: Color(0xFF070D1F),
        ),
      ),
      child: Builder(
        builder: (context) => OnairBackground(
          brand: true,
          child: _buildSettings(context),
        ),
      ),
    );
  }

  Widget _buildSettings(BuildContext context) {
    final p = MediaQuery.paddingOf(context);
    // Order matches the settings screenshots.
    final sections = <Widget Function()>[
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('Profile')),
            // Live account state: google shows name + email (tap =
            // sign out / switch), guest shows Sign in (tap = real
            // Google sign-in). Never a signed-in label for a guest.
            ListenableBuilder(
              listenable: Listenable.merge(
                  [authMode, profileName, profileEmail, profilePhoto]),
              builder: (_, __) {
                final bool google = authMode.value == 'google';
                return Glass(
                  onTap: _profileTap,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                  child: Row(children: [
                    // Google avatar when signed in with one; plain
                    // icon for guest / no photo / load failure.
                    if (google &&
                        profilePhoto.value.startsWith('https://'))
                      CircleAvatar(
                        radius: 13,
                        backgroundImage: NetworkImage(profilePhoto.value),
                        onBackgroundImageError: (_, __) {},
                        child: const Icon(
                            Icons.account_circle_outlined, size: 26),
                      )
                    else
                      Icon(
                          google
                              ? Icons.account_circle_outlined
                              : Icons.person_outline,
                          size: 26),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                              google
                                  ? (profileName.value.isEmpty
                                      ? profileEmail.value
                                      : profileName.value)
                                  : tr('Sign in'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 15)),
                          Text(
                              google
                                  ? profileEmail.value
                                  : tr('Guest'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  fontSize: 12, color: Colors.white54)),
                        ],
                      ),
                    ),
                    const Icon(Icons.chevron_right, size: 20),
                  ]),
                );
              },
            ),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('Recently added')),
            const PlaylistSettings(),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('My websites')),
            Glass(
              onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                      builder: (_) => const MyWebsitesScreen())),
              child: Row(children: [
                const Icon(Icons.language),
                const SizedBox(width: 12),
                Expanded(child: Text(tr('My websites'))),
                const Icon(Icons.chevron_right),
              ]),
            ),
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
            Glass(onTap: _clear, child: Text(tr('Clear all local data'))),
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
            // Only when the gate is truly open: with 18+ ON but PIN
            // locked, this section let anyone change/remove the PIN
            // (and flip adult sites) without entering it.
            ListenableBuilder(
              listenable:
                  Listenable.merge([AdultGate.enabled, AdultGate.unlockTick]),
              builder: (_, __) => AdultGate.open
                  ? Column(children: [
                      Glass(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Column(children: [
                          ListTile(
                            contentPadding:
                                const EdgeInsets.symmetric(horizontal: 16),
                            leading: const Icon(Icons.pin_outlined),
                            title: Text(tr('Set PIN with recovery question')),
                            trailing: const Icon(Icons.chevron_right),
                            onTap: _setPinWithRecovery,
                          ),
                          ListTile(
                            contentPadding:
                                const EdgeInsets.symmetric(horizontal: 16),
                            leading: const Icon(Icons.lock_reset),
                            title: Text(tr('Forgot PIN?')),
                            trailing: const Icon(Icons.chevron_right),
                            onTap: _forgotPin,
                          ),
                        ]),
                      ),
                      const SizedBox(height: 10),
                      _adultPinSection(),
                    ])
                  : const SizedBox(),
            ),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head(tr('About')),
            Glass(
                child: Text(tr('Onair · version 1.0\nThe first app of Mir Tausif') +
                    '\nBuild stamp: 2026-12-24 screenshot-fix-3 (beta-84+)')),
            const SizedBox(height: 10),
            const SizedBox(height: 10),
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
            ValueListenableBuilder<bool>(
              valueListenable: adminVerified,
              builder: (_, adm, __) => !adm
                  ? const SizedBox()
                  : Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: Glass(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                leading: const Icon(Icons.link),
                                title: Text(tr('Upload update link (admins only)')),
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
                                builder: (_, on, __) => _toggle(
                                    tr('Collect mode (admins only)'), on,
                                    _setCollect),
                              ),
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                leading: const Icon(Icons.verified_user),
                                title: Text(tr('Collect verify (admins only)')),
                                trailing: const Icon(Icons.chevron_right),
                                onTap: _collectVerify,
                              ),
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                leading: const Icon(Icons.ios_share),
                                title: Text(tr('Collect export (admins only)')),
                                trailing: const Icon(Icons.chevron_right),
                                onTap: _collectExport,
                              ),
                            ]),
                      ),
                    ),
            ),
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

// ------------------------------------------------------- My websites
// Old app sites-dialog: the user's own websites (local list, type
// tag + on/off, paste-many) plus the shared built-in list
// (Firestore sharedSites, guest read; encoded starx.onair token
// rows excluded and duplicates collapsed by builtInSharedSites —
// the raw sharedSites list stays intact for search/fetch).
// Admins only can add a site
// for everyone / remove a built-in one (native re-checks the
// verified admin; normal users never see those controls).
// Adult-tagged sites (x/j/w) stay hidden unless the 18+ gate is
// truly open, everywhere this screen shows them.
class MyWebsitesScreen extends StatefulWidget {
  const MyWebsitesScreen({super.key});
  @override
  State<MyWebsitesScreen> createState() => _MyWebsitesState();
}

class _MyWebsitesState extends State<MyWebsitesScreen> {
  List<Map> _mine = <Map>[];
  bool _loaded = false;
  final TextEditingController _paste = TextEditingController();
  String _tag = 'm';

  static const Map<String, String> _tags = <String, String>{
    'm': 'Movie / Series',
    'a': 'Anime',
    'd': 'Drama',
    'x': 'Adult Content',
    'j': 'JAV',
    'w': 'Web series',
  };

  static bool _adultTag(String tag) =>
      tag.contains('x') || tag.contains('j') || tag.contains('w');

  @override
  void initState() {
    super.initState();
    refreshAdminVerified();
    startShared();
    getPref('myWebsites').then((String? s) {
      if (!mounted) return;
      try {
        final dynamic v = s == null ? null : jsonDecode(s);
        setState(() {
          _mine = <Map>[
            for (final e in (v is List ? v : const <dynamic>[]))
              if (e is Map && '${e['url'] ?? ''}'.startsWith('http')) e
          ];
          _loaded = true;
        });
      } catch (_) {
        setState(() => _loaded = true);
      }
    }).catchError((Object _) {
      if (mounted) setState(() => _loaded = true);
    });
  }

  @override
  void dispose() {
    _paste.dispose();
    super.dispose();
  }

  Future<void> _save() => setPref('myWebsites', jsonEncode(_mine));

  void _say(String text) => ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), behavior: SnackBarBehavior.floating));

  String _host(String url) => Uri.tryParse(url)?.host ?? url;

  Future<void> _add() async {
    final bool adultOk = AdultGate.open;
    final String tag = (_adultTag(_tag) && !adultOk) ? 'm' : _tag;
    // Normalized keys: pasting the www./https/trailing-slash twin
    // of a site already in Mine or Built-in must not add a second
    // row for the same website.
    final Set<String> have = <String>{
      for (final Map e in _mine) normalizedSiteKey('${e['url']}'),
      for (final Map e in builtInSharedSites(sharedSites.value))
        normalizedSiteKey('${e['url']}'),
    };
    int added = 0;
    for (final String raw
        in _paste.text.split(RegExp(r'[\s,;]+'))) {
      String url = raw.trim();
      if (url.isEmpty) continue;
      if (!url.startsWith('http://') && !url.startsWith('https://')) {
        url = 'https://$url';
      }
      final Uri? u = Uri.tryParse(url);
      if (u == null || !u.host.contains('.')) continue;
      // Encoded token rows are not user websites.
      if (isEncodedSharedSiteUrl(url)) continue;
      if (!have.add(normalizedSiteKey(url))) continue;
      _mine.add(<String, dynamic>{
        'name': u.host,
        'url': url,
        'tag': tag,
        'on': true,
      });
      added++;
    }
    if (added == 0) {
      _say(tr('This website is already added'));
      return;
    }
    _paste.clear();
    setState(() {});
    await _save();
  }

  Future<void> _addForEveryone(Map e) async {
    if (!adminVerified.value) return;
    if (isEncodedSharedSiteUrl('${e['url'] ?? ''}')) return;
    final bool ok = await sharedSitesAdd(<Map>[
      <String, dynamic>{
        'name': '${e['name'] ?? _host('${e['url']}')}',
        'url': '${e['url']}',
        'tag': '${e['tag'] ?? 'm'}',
        'ad': _adultTag('${e['tag'] ?? ''}'),
      }
    ]);
    if (mounted) {
      _say(tr(ok
          ? 'Website added for everyone'
          : 'Could not save for everyone'));
    }
  }

  Future<void> _removeShared(Map e) async {
    if (!adminVerified.value) return;
    final bool? yes = await showDialog<bool>(
      context: context,
      builder: (BuildContext d) => AlertDialog(
        title: Text(tr('Remove this website for everyone?')),
        content: Text('${e['name'] ?? e['url']}'),
        actions: <Widget>[
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: Text(tr('Cancel'))),
          TextButton(
              onPressed: () => Navigator.pop(d, true),
              child: Text(tr('Remove'))),
        ],
      ),
    );
    if (yes != true) return;
    final bool ok = await sharedSitesDel('${e['id'] ?? ''}');
    if (mounted && !ok) _say(tr('Could not save for everyone'));
  }

  Widget _siteRow(Map e, {required bool shared}) {
    final String url = '${e['url'] ?? ''}';
    final String name = '${e['name'] ?? ''}'.isEmpty
        ? _host(url)
        : '${e['name']}';
    final String tag = '${e['tag'] ?? 'm'}';
    final String type = _tags[tag.isEmpty ? 'm' : tag[0]] ?? tag;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: const Icon(Icons.language),
      title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
          shared ? '${tr('Built-in')} · ${tr(type)}\n$url' : '${tr(type)}\n$url',
          maxLines: 2,
          overflow: TextOverflow.ellipsis),
      isThreeLine: true,
      onTap: () => browse(url),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: <Widget>[
        if (!shared)
          Switch(
            value: e['on'] != false,
            onChanged: (bool v) {
              setState(() => e['on'] = v);
              _save();
            },
          ),
        ValueListenableBuilder<bool>(
          valueListenable: adminVerified,
          builder: (BuildContext c, bool admin, Widget? _) =>
              !admin
                  ? const SizedBox.shrink()
                  : IconButton(
                      tooltip: shared
                          ? tr('Remove this website for everyone?')
                          : tr('Add for everyone (built-in)'),
                      icon: Icon(shared
                          ? Icons.delete_outline
                          : Icons.group_add_outlined),
                      onPressed: () =>
                          shared ? _removeShared(e) : _addForEveryone(e),
                    ),
        ),
        if (!shared)
          IconButton(
            tooltip: tr('Remove'),
            icon: const Icon(Icons.close),
            onPressed: () {
              setState(() => _mine.remove(e));
              _save();
            },
          ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool adultOk = AdultGate.open;
    final List<Map> mine = <Map>[
      for (final Map e in _mine)
        if (adultOk || !_adultTag('${e['tag'] ?? ''}')) e
    ];
    return Scaffold(
      appBar: AppBar(title: Text(tr('My websites'))),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: <Widget>[
          Text(tr('Tap a website to open it in BrowsOn.')),
          const SizedBox(height: 16),
          Text(tr('Paste many websites'),
              style: const TextStyle(fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          TextField(
            controller: _paste,
            minLines: 2,
            maxLines: 5,
            decoration: InputDecoration(
              hintText: tr('Paste websites, one per line'),
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          Row(children: <Widget>[
            Expanded(child: Text(tr('Website type'))),
            DropdownButton<String>(
              value: (_adultTag(_tag) && !adultOk) ? 'm' : _tag,
              items: <DropdownMenuItem<String>>[
                for (final MapEntry<String, String> t in _tags.entries)
                  if (adultOk || !_adultTag(t.key))
                    DropdownMenuItem<String>(
                        value: t.key, child: Text(tr(t.value))),
              ],
              onChanged: (String? v) =>
                  setState(() => _tag = v ?? 'm'),
            ),
          ]),
          const SizedBox(height: 8),
          FilledButton(
            onPressed: _add,
            child: Text(tr('Add website')),
          ),
          const SizedBox(height: 20),
          if (!_loaded)
            const Center(child: CircularProgressIndicator())
          else if (mine.isEmpty)
            Text(tr('No website added yet'))
          else
            for (final Map e in mine) _siteRow(e, shared: false),
          const SizedBox(height: 20),
          ValueListenableBuilder<List<Map>>(
            valueListenable: sharedSites,
            builder: (BuildContext c, List<Map> shared, Widget? _) {
              // Adult filter first, then drop encoded starx.onair
              // token rows and collapse duplicates: Built-in shows
              // each real built-in website once, and shown.length
              // is that true count (not the raw sharedSites size).
              final List<Map> shown = builtInSharedSites(<Map>[
                for (final Map e in shared)
                  if (adultOk ||
                      !(_adultTag('${e['tag'] ?? ''}') ||
                          e['ad'] == true))
                    e
              ]);
              if (shown.isEmpty) return const SizedBox.shrink();
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text('${tr('Built-in')} (${shown.length})',
                      style:
                          const TextStyle(fontWeight: FontWeight.w700)),
                  for (final Map e in shown)
                    _siteRow(e, shared: true),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}
