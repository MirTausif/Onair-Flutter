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
  late Future<int?> _storage;

  @override
  void initState() {
    super.initState();
    loadViewPrefs();
    _storage = _readStorage();
    _loadToggles();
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
      if (mounted) {
        _say('Update check holo na — internet ba update server-e '
            'problem. Eta mane notun update nei, emon na.');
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
    if (mounted) _say('মুছে ফেলা হয়েছে। App বন্ধ করে আবার খুলুন।');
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
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(d, ctl.text),
              child: const Text('Save')),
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
      if (!await askAdultPin(context, 'Enter current PIN')) return;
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
          title: const Text('Set PIN with recovery question'),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              TextField(
                controller: pin,
                obscureText: true,
                keyboardType: TextInputType.number,
                maxLength: 8,
                decoration: const InputDecoration(labelText: 'New PIN'),
              ),
              TextField(
                controller: repeat,
                obscureText: true,
                keyboardType: TextInputType.number,
                maxLength: 8,
                decoration: const InputDecoration(labelText: 'Repeat PIN'),
              ),
              DropdownButtonFormField<String>(
                initialValue: question,
                isExpanded: true,
                decoration:
                    const InputDecoration(labelText: 'Recovery question'),
                items: [
                  for (final q in _recoveryQuestions)
                    DropdownMenuItem(value: q, child: Text(q)),
                ],
                onChanged: (v) => setD(() => question = v ?? question),
              ),
              TextField(
                controller: answer,
                decoration: const InputDecoration(
                    labelText: 'Answer (case-insensitive)'),
              ),
            ]),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(d, false),
                child: const Text('Cancel')),
            FilledButton(
                onPressed: () => Navigator.pop(d, true),
                child: const Text('Save')),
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
    if (pinText.length < 4) return _say('PIN kompokkhe 4 digit din');
    if (pinText != repeatText) return _say('Repeat PIN mile ni');
    if (answerText.isEmpty) return _say('Recovery answer din');
    await AdultGate.setPin(pinText);
    await setPref('pinRecoveryQ', question);
    await setPref('pinRecoveryA', _answerHash(answerText));
    if (mounted) {
      setState(() {});
      _say('PIN + recovery question save hoyeche');
    }
  }

  Future<void> _forgotPin() async {
    if (!AdultGate.hasPin) return _say('PIN set kora nai');
    final question = await getPref('pinRecoveryQ');
    final want = await getPref('pinRecoveryA');
    if (!mounted) return;
    if (question == null || question.isEmpty || want == null || want.isEmpty) {
      return showDialog<void>(
        context: context,
        builder: (d) => AlertDialog(
          title: const Text('Recovery question set nai'),
          content: const Text(
              'Ei PIN-er jonno recovery question set kora hoy ni, tai '
              'answer diye PIN bodlano jabe na. PIN mone na thakle '
              'Storage > Clear all local data chara upay nai (sob '
              'local data muchbe).'),
          actions: [
            FilledButton(
                onPressed: () => Navigator.pop(d),
                child: const Text('Bujhlam')),
          ],
        ),
      );
    }
    final answer = TextEditingController();
    final given = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Forgot PIN?'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(question),
          TextField(
            controller: answer,
            autofocus: true,
            decoration: const InputDecoration(
                labelText: 'Answer (case-insensitive)'),
            onSubmitted: (v) => Navigator.pop(d, v),
          ),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(d, answer.text),
              child: const Text('Check')),
        ],
      ),
    );
    Future<void>.delayed(const Duration(milliseconds: 400), answer.dispose);
    if (given == null || !mounted) return;
    if (_answerHash(given) != want) return _say('Answer mile ni');
    // Answer thik: notun PIN (repeat shoho) set korte din.
    final pin = TextEditingController();
    final repeat = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Notun PIN din'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
            controller: pin,
            obscureText: true,
            keyboardType: TextInputType.number,
            maxLength: 8,
            decoration: const InputDecoration(labelText: 'New PIN'),
          ),
          TextField(
            controller: repeat,
            obscureText: true,
            keyboardType: TextInputType.number,
            maxLength: 8,
            decoration: const InputDecoration(labelText: 'Repeat PIN'),
          ),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: const Text('Save')),
        ],
      ),
    );
    final pinText = pin.text.trim();
    final repeatText = repeat.text.trim();
    for (final ctl in [pin, repeat]) {
      Future<void>.delayed(const Duration(milliseconds: 400), ctl.dispose);
    }
    if (ok != true || !mounted) return;
    if (pinText.length < 4) return _say('PIN kompokkhe 4 digit din');
    if (pinText != repeatText) return _say('Repeat PIN mile ni');
    await AdultGate.setPin(pinText);
    if (mounted) {
      setState(() {});
      _say('Notun PIN save hoyeche');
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
    final shows = await _countPrefList('myShowsLocal');
    final collect = await _countPrefList('adultCollect');
    final reports = await _countPrefList('problemReports');
    final storage = await _readStorage();
    if (!mounted) return;
    final lines = [
      'Channels (merged library): ${library.value?.channels.length ?? 'loading'}',
      'Favorites: ${favorites.value.length}',
      'Recently watched: ${recent.value.length}',
      'My Shows (local): $shows',
      'Collect entries: $collect',
      'Problem reports (local): $reports',
      'App data: ${storage == null ? 'jana jay ni' : _fmtBytes(storage)}',
      'Account: ${authMode.value == 'guest' ? 'Guest' : 'login nai'} '
          '(Firebase config nai)',
    ];
    await showDialog<void>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('App statistics (admins only)'),
        content: Text(lines.join('\n')),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(
                  ClipboardData(text: lines.join('\n')));
              if (d.mounted) Navigator.pop(d);
            },
            child: const Text('Copy'),
          ),
          FilledButton(
              onPressed: () => Navigator.pop(d),
              child: const Text('Close')),
        ],
      ),
    );
  }

  Future<void> _setCollect(bool on) async {
    _collectOn.value = on;
    await setPref('adultCollectOn', on ? '1' : '0');
    if (mounted) {
      _say(on ? 'Collect mode start hoyeche' : 'Collect mode pause');
    }
  }

  Future<void> _collectVerify() async {
    if (!AdultGate.open) {
      return _say('Collect verify-r jonno 18+ ON + PIN unlock lagbe '
          '(Adult section theke)');
    }
    await pushOnce(context,
        MaterialPageRoute<void>(
            builder: (_) => const AdultCollectScreen()));
    _collectOn.value = (await getPref('adultCollectOn')) == '1';
  }

  Future<void> _collectExport() async {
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
    if (entries.isEmpty) return _say('Collect-e kono entry nai');
    await Clipboard.setData(ClipboardData(text: collectExport(entries)));
    if (mounted) _say('${entries.length} collect entries copy hoyeche');
  }

  Future<void> _publishUpdateLink() async {
    final ctl = TextEditingController(
        text: await getPref('updateLink') ?? '');
    if (!mounted) {
      ctl.dispose();
      return;
    }
    final link = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Upload update link (admins only)'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text(
              'Firebase config nai, tai link ekhon server-e publish '
              'hobe na — phone-e save + copy hobe matro.'),
          TextField(
            controller: ctl,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(hintText: 'https://…'),
          ),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(d, ctl.text.trim()),
              child: const Text('Save + copy')),
        ],
      ),
    );
    Future<void>.delayed(const Duration(milliseconds: 400), ctl.dispose);
    if (link == null || !mounted) return;
    final uri = Uri.tryParse(link);
    if (link.isNotEmpty &&
        (uri == null || uri.scheme != 'https' || uri.host.isEmpty)) {
      return _say('Sothik https link din');
    }
    await setPref('updateLink', link);
    if (link.isNotEmpty) {
      await Clipboard.setData(ClipboardData(text: link));
    }
    if (mounted) {
      _say(link.isEmpty
          ? 'Update link muche fela hoyeche (local)'
          : 'Link local save + copy hoyeche, publish hoy ni');
    }
  }

  Future<void> _reportProblem() async {
    final ctl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Report a problem'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text(
              'Server report ekhon off (Firebase config nai). Report '
              'phone-e save hobe ar clipboard-e copy hobe.'),
          TextField(
            controller: ctl,
            autofocus: true,
            maxLines: 4,
            decoration:
                const InputDecoration(hintText: 'Ki problem hocche?'),
          ),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(d, ctl.text.trim()),
              child: const Text('Save report')),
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
      _say('Report phone-e save + copy hoyeche (${reports.length}ta)');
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
                                      ? 'Guest · Firebase config nai, data phone-ei save hocche'
                                      : 'Login kora nai',
                                  maxLines: 2,
                                  style: TextStyle(
                                      fontSize: 12.5,
                                      color: c.onSurfaceVariant)),
                            ]),
                      ),
                      IconButton(
                        tooltip: 'Edit name',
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
                        label: const Text('Continue with Google'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _signOut,
                        icon: const Icon(Icons.logout),
                        label: const Text('Sign out / switch account'),
                      ),
                    ]),
                  ]),
            ),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head('Recently added'),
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
                Expanded(child: Text('Subtitles')),
                Icon(Icons.chevron_right),
              ]),
            ),
            _subHead(tr('Program guide (EPG)')),
            const EpgSettings(),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head('Appearance and data'),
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
                        k: k == 'mono'
                            ? 'Mono (black & white)'
                            : k[0].toUpperCase() + k.substring(1)
                    },
                    onChanged: widget.onAccent)),
            _toggle('FPS meter (admin only)', fpsMeter, (v) {
              _fpsTouched = true;
              setState(() => fpsMeter = v);
              fpsMeterOn.value = v;
              setPref('fpsMeter', v ? '1' : '');
            }),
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
                _toggle('Data saver (no logos, cap auto quality at 480p)', dataSaver.value,
                    (v) {
                  dataSaver.value = v;
                  setPref('dataSaver', v ? '1' : '');
                }),
              ]),
            ),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head('Content'),
            // PIN-aware tile from adult.dart: this screen's old private
            // toggle turned 18+ on without asking the PIN.
            const IAmAbove18Tile(),
            const Padding(
              padding: EdgeInsets.only(left: 16, bottom: 4),
              child: Text(
                  'Ticking this adds the Adult category to Categories. '
                  'A 4-digit PIN is needed.',
                  style: TextStyle(fontSize: 12)),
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
              title: const Text('Set PIN with recovery question'),
              subtitle: Text(AdultGate.hasPin
                  ? 'PIN set ache · recovery question diye bodlano jabe'
                  : 'PIN + recovery question set korun'),
              trailing: const Icon(Icons.chevron_right),
              onTap: _setPinWithRecovery,
            ),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              leading: const Icon(Icons.lock_reset),
              title: const Text('Forgot PIN?'),
              subtitle:
                  const Text('Recovery question-er answer diye notun PIN'),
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
                child: Row(children: [
                  Expanded(
                    child: Text(_storageError
                        ? 'Storage হিসাব করা গেল না'
                        : snap.data == null
                            ? 'হিসাব করা হচ্ছে…'
                            : 'App data: ${_fmtBytes(snap.data!)}'),
                  ),
                  IconButton(
                    tooltip: 'Refresh storage size',
                    icon: const Icon(Icons.refresh),
                    onPressed: () =>
                        setState(() => _storage = _readStorage()),
                  ),
                ]),
              ),
            ),
            Glass(onTap: _clear, child: const Text('Clear all local data')),
          ]),
      () => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _head('App Update'),
            Glass(
                onTap: _update,
                child: Row(children: [
                  const Expanded(child: Text('Update now')),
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
            Glass(
              padding: const EdgeInsets.all(16),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                        'Admin gate: Firebase config nai, tai admin kina '
                        'jachai hoy na. Nicher tools local — server-e '
                        'kichu jay na.',
                        style: TextStyle(
                            fontSize: 12.5, color: c.onSurfaceVariant)),
                    const SizedBox(height: 8),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.link),
                      title: const Text('Upload update link (admins only)'),
                      subtitle: const Text(
                          'Build link phone-e save + copy hobe (publish ekhon off)'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: _publishUpdateLink,
                    ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.bar_chart),
                      title: const Text('App statistics (admins only)'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: _statistics,
                    ),
                    ValueListenableBuilder<bool>(
                      valueListenable: _collectOn,
                      builder: (_, on, __) => SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        secondary: const Icon(Icons.collections_bookmark),
                        title: Text(on
                            ? 'Collect mode (admins only): cholche (pause)'
                            : 'Collect mode (admins only): bondho (start)'),
                        subtitle: const Text(
                            'Admin collect — Verify-er por title page joma hoy'),
                        value: on,
                        onChanged: _setCollect,
                      ),
                    ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.verified_user),
                      title: const Text('Collect verify (admins only)'),
                      subtitle: const Text(
                          'Cloudflare site Verify + collect page khulbe'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: _collectVerify,
                    ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.ios_share),
                      title: const Text('Collect export (admins only)'),
                      subtitle: const Text('Joma entries clipboard-e copy'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: _collectExport,
                    ),
                  ]),
            ),
            _head(tr('About')),
            const Glass(
                child: Text('Onair\nThe first app of Mir Tausif\n'
                    'Guest mode: Firebase config nai, data phone-ei thake.')),
            const SizedBox(height: 10),
            Glass(
              onTap: _reportProblem,
              child: const Row(children: [
                Expanded(child: Text('Report a problem')),
                Icon(Icons.report_problem_outlined),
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
