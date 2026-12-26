// Adult section UI for Onair Flutter (parts 66-93, 96).
// Coordinator integration:
//   await AdultGate.load();            // in shell init
//   AdultEntryTile()                   // Categories + Show 18+ entry
//   IAmAbove18Tile()                   // Settings "I am above 18"
//   AdultSettingsSection()             // Settings: PIN + site ON/OFF
//   AdultHubScreen()                   // full Adult/JAV hub
//   JavAiScreen(), AdultCollectScreen()
//   adultSettingsBuilder = (_) => SettingsScreen(...)  // shell wires
// Nothing adult renders while the 18+ gate is OFF.
import 'net_image.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpClient, HttpClientRequest, HttpClientResponse;
import 'dart:math' show Random, sqrt;
import 'dart:ui' as ui;

import 'dart:typed_data' show ByteData, BytesBuilder, Uint8List;

import 'package:flutter/foundation.dart' show compute, kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'adult_fetch.dart';
import 'show_fetch.dart'
    show isLandingEmbedUrl, probeStreamUrl, showNorm, tmdbViaWorker;
import 'jav_hub_assets.dart';
import 'i18n.dart' show language, tr;
import 'bridge.dart';
import 'mini_player.dart';
import 'theme.dart'
    show
        Glass,
        GlassSheet,
        MarqueeRow,
        OnairBackground,
        OnairGlass,
        PosterSemantics,
        fontGrow,
        gridCols,
        pushOnce;

/// Main Settings builder for the JAV hub gear (old jvsetGo exited
/// the hub overlays to the main Settings tab and back restored the
/// hub). settings.dart imports this file, so importing it back
/// would be circular, and SettingsScreen needs the shell's live
/// mode/accent/style + onMode/onAccent/onStyle callbacks, which
/// only the shell owns. The shell therefore injects the builder
/// once (reading its current widget props at tap time, like its
/// cached Settings tab page):
///   adultSettingsBuilder = (_) => SettingsScreen(
///       mode: widget.mode, accent: widget.accent,
///       style: widget.style, onStyle: widget.onStyle,
///       onMode: widget.onMode, onAccent: widget.onAccent);
/// Pushing it as a route keeps the JAV hub (search/scroll) alive
/// underneath, so Back returns to the hub like old jvsetRestore.
WidgetBuilder? adultSettingsBuilder;

void _openAdultSettings(BuildContext context) {
  final WidgetBuilder? builder = adultSettingsBuilder;
  if (builder == null) {
    // Shell has not wired the builder yet: never a dead gear.
    Navigator.of(context).maybePop();
    return;
  }
  pushOnce(
      context,
      opaqueRoute<void>((BuildContext context) => Scaffold(
                // SettingsScreen is a tab page (no Scaffold/AppBar
                // of its own); the pushed route supplies both, so
                // Back is visible and returns to the JAV hub.
                appBar: AppBar(title: Text(tr('Settings'))),
                body: Builder(builder: builder),
              )));
}

/// UI-language pick for JAV AI / hub strings (92/93): tr() entries
/// for the AI taglines mixed English into the Bangla UI, and the
/// AI screen was hardcoded Bangla in every UI language. English
/// UI = English only, Bangla UI = Bangla, Japanese UI = Japanese.
String _uiText(String en, String bn, String ja) =>
    language.value == 'bn' ? bn : language.value == 'ja' ? ja : en;

// ------------------------------------------------------------------ gate

// --- PIN hashing ---------------------------------------------------
// The PIN pref never holds the PIN itself: 'v1:<saltHex>:<hashHex>',
// hash = SHA-256 iterated 4096x over salt+PIN (no crypto package in
// pubspec, so SHA-256 is implemented here in pure Dart). A PIN is at
// most 8 digits, so this only stops casual reading of the prefs file
// and slows offline guessing; it is not a vault.
const List<int> _sha256K = <int>[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
  0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

Uint8List _sha256(Uint8List input) {
  const List<int> h0 = <int>[
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
  ];
  final List<int> h = List<int>.of(h0);
  final int bitLen = input.length * 8;
  final int padded = ((input.length + 9 + 63) ~/ 64) * 64;
  final Uint8List msg = Uint8List(padded)..setAll(0, input);
  msg[input.length] = 0x80;
  ByteData.view(msg.buffer).setUint64(padded - 8, bitLen);
  int rotr(int x, int n) =>
      ((x >> n) | (x << (32 - n))) & 0xffffffff;
  final List<int> w = List<int>.filled(64, 0);
  for (int block = 0; block < padded; block += 64) {
    for (int i = 0; i < 16; i++) {
      final int o = block + i * 4;
      w[i] = (msg[o] << 24) | (msg[o + 1] << 16) |
          (msg[o + 2] << 8) | msg[o + 3];
    }
    for (int i = 16; i < 64; i++) {
      final int s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^
          (w[i - 15] >> 3);
      final int s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^
          (w[i - 2] >> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }
    int a = h[0], b = h[1], c = h[2], d = h[3];
    int e = h[4], f = h[5], g = h[6], hh = h[7];
    for (int i = 0; i < 64; i++) {
      final int s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      final int ch = (e & f) ^ (~e & g);
      final int t1 = (hh + s1 + ch + _sha256K[i] + w[i]) & 0xffffffff;
      final int s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      final int maj = (a & b) ^ (a & c) ^ (b & c);
      final int t2 = (s0 + maj) & 0xffffffff;
      hh = g;
      g = f;
      f = e;
      e = (d + t1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & 0xffffffff;
    }
    h[0] = (h[0] + a) & 0xffffffff;
    h[1] = (h[1] + b) & 0xffffffff;
    h[2] = (h[2] + c) & 0xffffffff;
    h[3] = (h[3] + d) & 0xffffffff;
    h[4] = (h[4] + e) & 0xffffffff;
    h[5] = (h[5] + f) & 0xffffffff;
    h[6] = (h[6] + g) & 0xffffffff;
    h[7] = (h[7] + hh) & 0xffffffff;
  }
  final Uint8List out = Uint8List(32);
  final ByteData bd = ByteData.view(out.buffer);
  for (int i = 0; i < 8; i++) {
    bd.setUint32(i * 4, h[i]);
  }
  return out;
}

String _hex(Uint8List bytes) =>
    bytes.map((int b) => b.toRadixString(16).padLeft(2, '0')).join();

Uint8List _unhex(String s) {
  final Uint8List out = Uint8List(s.length ~/ 2);
  for (int i = 0; i < out.length; i++) {
    out[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

Uint8List _pinDigest(Uint8List salt, String pin) {
  Uint8List d = _sha256(Uint8List.fromList(<int>[...salt, ...utf8.encode(pin)]));
  for (int i = 1; i < 4096; i++) {
    d = _sha256(Uint8List.fromList(<int>[...d, ...salt]));
  }
  return d;
}

/// Stored form of a PIN: salted, iterated hash — never the PIN.
String _hashPin(String pin) {
  final Random rng = Random.secure();
  final Uint8List salt =
      Uint8List.fromList(List<int>.generate(16, (_) => rng.nextInt(256)));
  return 'v1:${_hex(salt)}:${_hex(_pinDigest(salt, pin))}';
}

bool _isPinHash(String s) =>
    RegExp(r'^v1:[0-9a-f]{32}:[0-9a-f]{64}$').hasMatch(s);

bool _pinMatches(String pin, String stored) {
  if (!_isPinHash(stored)) return false;
  final List<String> parts = stored.split(':');
  final Uint8List want = _unhex(parts[2]);
  final Uint8List got = _pinDigest(_unhex(parts[1]), pin);
  // Constant-ish compare: no early exit on the first wrong byte.
  int diff = want.length ^ got.length;
  for (int i = 0; i < want.length && i < got.length; i++) {
    diff |= want[i] ^ got[i];
  }
  return diff == 0;
}

class AdultGate {
  AdultGate._();
  static final ValueNotifier<bool> enabled = ValueNotifier<bool>(false);
  static bool unlocked = false; // PIN entered this session
  /// Stored PIN hash ('v1:salt:hash'), '' when no PIN is set.
  static String _pinHash = '';
  static final ValueNotifier<Set<String>> sitesOff =
      ValueNotifier<Set<String>>(<String>{});

  static bool get hasPin => _pinHash.isNotEmpty;

  /// Salted hash only ('v1:salt:hash'), for Firestore sync.
  static String get pinHash => _pinHash;

  /// Hash a recovery answer the same salted/iterated way as the
  /// PIN (normalised trim+lowercase, case-insensitive check).
  static String hashSecret(String secret) =>
      _hashPin(secret.trim().toLowerCase());

  static bool secretMatches(String secret, String stored) {
    final String norm = secret.trim().toLowerCase();
    if (_isPinHash(stored)) return _pinMatches(norm, stored);
    // Legacy local answers were a bare FNV-1a hex (settings.dart
    // _answerHash before 2026-12-25): still accept, upgraded to
    // the salted form on the next save.
    var h = 0x811c9dc5;
    for (final int unit in norm.codeUnits) {
      h = ((h ^ unit) * 0x01000193) & 0xffffffff;
    }
    return stored.isNotEmpty && h.toRadixString(16) == stored;
  }

  /// Adopt a PIN hash restored from Firestore (same email login
  /// after a data clear): no new PIN set needed, Adult still
  /// asks for the PIN. A corrupt hash is refused, local kept.
  static Future<bool> restorePinHash(String hash) async {
    if (!_isPinHash(hash)) return false;
    if (hash == _pinHash) return true;
    _pinHash = hash;
    unlocked = false;
    _bumpUnlock();
    await setPref('adultPin', _pinHash);
    return true;
  }

  /// Gate truly open: 18+ ON and (no PIN, or PIN entered this session).
  /// Gaming/JAVair/mature-Kick/Home-recent must use this, not [enabled]
  /// alone, or a set PIN is bypassed outside the Adult hub (manga.dart
  /// already gates this way). [unlockTick] bumps on every lock-state
  /// change so already-visited tabs can listen and re-gate live.
  static bool get open => enabled.value && (!hasPin || unlocked);
  static final ValueNotifier<int> unlockTick = ValueNotifier<int>(0);
  static void _bumpUnlock() => unlockTick.value++;
  /// All adult websites always ON internally; no Settings toggle list.
  static bool siteOn(String id) => true;
  static Set<String> get enabledSiteIds =>
      allAdultSites.map((AdultSite s) => s.id).toSet();

  static Future<void> load() async {
    try {
      enabled.value = (await getPref('adult18')) == '1';
      final String storedPin = (await getPref('adultPin')) ?? '';
      if (storedPin.isEmpty || _isPinHash(storedPin)) {
        _pinHash = storedPin;
      } else if (storedPin.startsWith('v1:')) {
        // Corrupt hash: keeping it would lock the user out forever
        // (no PIN could ever match), so drop it like no PIN.
        if (kDebugMode) debugPrint('AdultGate: corrupt PIN hash dropped');
        _pinHash = '';
        await setPref('adultPin', '');
      } else {
        // Old builds stored the PIN in plaintext: hash it now and
        // overwrite the pref, so the plaintext leaves the disk.
        _pinHash = _hashPin(storedPin);
        await setPref('adultPin', _pinHash);
      }
      // Old builds could switch sites off in Settings; that list is
      // gone and every site is ON, so drop any stored off-list.
      sitesOff.value = <String>{};
      await setPref('adultSitesOff', '');
    } catch (e) {
      if (kDebugMode) debugPrint('AdultGate load failed: $e');
    }
  }

  static Future<void> setEnabled(bool on) async {
    enabled.value = on;
    if (!on) unlocked = false;
    _bumpUnlock();
    await setPref('adult18', on ? '1' : '0');
  }

  static Future<void> setPin(String pin) async {
    _pinHash = pin.isEmpty ? '' : _hashPin(pin);
    // Setting a PIN from the (already open) settings section keeps
    // this session unlocked — the lock applies from the next start.
    // Before, the hub locked instantly under the user who had just
    // set it. Removing a PIN never unlocks a locked session
    // (clear-all calls setEnabled(false) then setPin('')).
    if (pin.isNotEmpty) unlocked = true;
    _bumpUnlock();
    await setPref('adultPin', _pinHash);
  }

  // Brute-force throttle: completed wrong entries (Unlock tap or a
  // full 8-digit pad) count; the auto-check prefixes of a longer
  // correct PIN never do. 5 completed failures lock PIN entry for
  // 30 s. In-memory only — an app restart resets it, so this slows
  // casual guessing on an unlocked phone, it is not a vault.
  static int _pinFails = 0;
  static int _pinLockedUntilMs = 0;
  static bool get pinLocked =>
      DateTime.now().millisecondsSinceEpoch < _pinLockedUntilMs;

  static void notePinFailure() {
    if (++_pinFails >= 5) {
      _pinFails = 0;
      _pinLockedUntilMs =
          DateTime.now().millisecondsSinceEpoch + 30 * 1000;
    }
  }

  // Recovery-answer throttle (must-fix): answers are
  // low-entropy, so Forgot PIN gets the same 5-fail / 30 s
  // lock as the PIN pad, on its own counter.
  static int _recoveryFails = 0;
  static int _recoveryLockedUntilMs = 0;
  static bool get recoveryLocked =>
      DateTime.now().millisecondsSinceEpoch < _recoveryLockedUntilMs;

  static void noteRecoveryFailure() {
    if (++_recoveryFails >= 5) {
      _recoveryFails = 0;
      _recoveryLockedUntilMs =
          DateTime.now().millisecondsSinceEpoch + 30 * 1000;
    }
  }

  static void noteRecoverySuccess() {
    _recoveryFails = 0;
    _recoveryLockedUntilMs = 0;
  }

  static bool checkPin(String pin) {
    if (_pinHash.isEmpty) return true; // no PIN: nothing to unlock
    if (pinLocked) return false;
    if (_pinMatches(pin, _pinHash)) {
      _pinFails = 0;
      unlocked = true;
      _bumpUnlock();
      return true;
    }
    return false;
  }

  static Future<void> setSiteOn(String id, bool on) async {
    // No per-site toggles any more: sites always stay ON.
    sitesOff.value = <String>{};
    await setPref('adultSitesOff', '');
  }
}

/// Forgot PIN (Ruposh 2026-12-25): recovery question from the
/// PIN popup, reachable from the PIN pad itself — the Settings
/// PIN rows are gone. Correct answer -> set a new PIN (repeat),
/// saved local + Firestore for the signed-in email.
Future<bool> _forgotAdultPin(BuildContext context) async {
  if (AdultGate.recoveryLocked) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(tr('Too many wrong answers. Wait 30 seconds.')),
        behavior: SnackBarBehavior.floating));
    return false;
  }
  final String question = (await getPref('pinRecoveryQ')) ?? '';
  final String want = (await getPref('pinRecoveryA')) ?? '';
  if (!context.mounted) return false;
  if (question.isEmpty || want.isEmpty) {
    await showDialog<void>(
      context: context,
      builder: (BuildContext d) => AlertDialog(
        title: Text(tr('No recovery question is set')),
        content: Text(tr(
            'No recovery question was set for this PIN, so the PIN cannot be changed by answering.')),
        actions: <Widget>[
          FilledButton(
              onPressed: () => Navigator.pop(d), child: Text(tr('Got it'))),
        ],
      ),
    );
    return false;
  }
  final TextEditingController answer = TextEditingController();
  final String? given = await showDialog<String>(
    context: context,
    builder: (BuildContext d) => AlertDialog(
      title: Text(tr('Forgot PIN?')),
      content: Column(mainAxisSize: MainAxisSize.min, children: <Widget>[
        Text(tr(question)),
        TextField(
          controller: answer,
          autofocus: true,
          decoration:
              InputDecoration(labelText: tr('Answer (case-insensitive)')),
          onSubmitted: (String v) => Navigator.pop(d, v),
        ),
      ]),
      actions: <Widget>[
        TextButton(
            onPressed: () => Navigator.pop(d), child: Text(tr('Cancel'))),
        FilledButton(
            onPressed: () => Navigator.pop(d, answer.text),
            child: Text(tr('Check'))),
      ],
    ),
  );
  Future<void>.delayed(const Duration(milliseconds: 400), answer.dispose);
  if (given == null || !context.mounted) return false;
  if (!AdultGate.secretMatches(given, want)) {
    AdultGate.noteRecoveryFailure();
    if (!context.mounted) return false;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(AdultGate.recoveryLocked
            ? tr('Too many wrong answers. Wait 30 seconds.')
            : tr('Answer does not match')),
        behavior: SnackBarBehavior.floating));
    return false;
  }
  AdultGate.noteRecoverySuccess();
  final TextEditingController pin = TextEditingController();
  final TextEditingController repeat = TextEditingController();
  String error = '';
  final bool? ok = await showDialog<bool>(
    context: context,
    builder: (BuildContext d) => StatefulBuilder(
      builder: (BuildContext d, StateSetter setD) => AlertDialog(
        title: Text(tr('Set a new PIN')),
        content: Column(mainAxisSize: MainAxisSize.min, children: <Widget>[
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
          if (error.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(error,
                  style: TextStyle(color: Theme.of(d).colorScheme.error)),
            ),
        ]),
        actions: <Widget>[
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: Text(tr('Cancel'))),
          FilledButton(
              onPressed: () {
                final String a = pin.text.trim();
                if (a.length < 4 ||
                    !RegExp(r'^\d+$').hasMatch(a)) {
                  setD(() =>
                      error = tr('PIN must be at least 4 digits'));
                } else if (a != repeat.text.trim()) {
                  setD(() => error = tr('Repeat PIN does not match'));
                } else {
                  Navigator.pop(d, true);
                }
              },
              child: Text(tr('Save'))),
        ],
      ),
    ),
  );
  final String pinText = pin.text.trim();
  for (final TextEditingController ctl in <TextEditingController>[pin, repeat]) {
    Future<void>.delayed(const Duration(milliseconds: 400), ctl.dispose);
  }
  if (ok != true || !context.mounted) return false;
  await AdultGate.setPin(pinText);
  // Upgrade a legacy FNV answer hash while we hold the answer.
  final String aHash = AdultGate.hashSecret(given);
  await setPref('pinRecoveryA', aHash);
  if (authMode.value == 'google') {
    await setPref(
        'adultPinOwner', profileEmail.value.trim().toLowerCase());
    final bool saved =
        await adultPinSave(AdultGate.pinHash, question, aHash);
    // Save failed: mark dirty so the next restore uploads this
    // PIN instead of silently reverting to the old server PIN
    // and locking the user out (deep recheck bug 3).
    await setPref('adultPinDirty', saved ? '' : '1');
    if (!saved && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(tr(
              'PIN saved on this phone, but server save failed — check internet and turn 18+ off and on again.')),
          behavior: SnackBarBehavior.floating));
    }
  }
  return true;
}

/// PIN entry is an in-app numeric pad, never a TextField: the system
/// keyboard covered the Adult page after unlock, showed comma/dot/dash
/// keys, and briefly showed the last digit in plain text (problems
/// 15/50/88). Dots only, Unlock stays disabled below the 4-digit
/// minimum, and a correct PIN unlocks as soon as it is complete, so
/// there is no extra Unlock tap. A wrong PIN stays in the dialog.
Future<bool> showAdultPinDialog(BuildContext context, String title) async {
  if (!AdultGate.hasPin || AdultGate.unlocked) return true;
  // Drop any system keyboard left over from the page behind.
  FocusManager.instance.primaryFocus?.unfocus();
  var pin = '';
  var wrong = false;
  var popped = false;
  var forgot = false;
  final bool? ok = await showDialog<bool>(
    context: context,
    builder: (BuildContext ctx) => StatefulBuilder(
      builder: (BuildContext ctx, StateSetter setLocal) {
        // One pop only: auto-unlock plus a habitual Unlock/Cancel tap
        // during the exit animation popped the route underneath.
        void close(bool value) {
          if (popped) return;
          popped = true;
          Navigator.pop(ctx, value);
        }

        void digit(String d) {
          if (popped || pin.length >= 8) return;
          if (AdultGate.pinLocked) {
            setLocal(() {
              wrong = true;
              pin = '';
            });
            return;
          }
          setLocal(() {
            pin += d;
            wrong = false;
          });
          if (pin.length >= 4 && AdultGate.checkPin(pin)) {
            close(true);
          } else if (pin.length >= 8) {
            // 8 is the maximum: a full pad that did not match is
            // wrong now, no extra Unlock tap to learn it.
            AdultGate.notePinFailure();
            setLocal(() {
              wrong = true;
              pin = '';
            });
          }
        }

        void submit() {
          if (popped || pin.length < 4) return;
          if (AdultGate.checkPin(pin)) {
            close(true);
          } else {
            if (!AdultGate.pinLocked) AdultGate.notePinFailure();
            setLocal(() {
              wrong = true;
              pin = '';
            });
          }
        }

        Widget key(String label, VoidCallback? onTap,
            {VoidCallback? onLongPress}) {
          return SizedBox(
            height: 52,
            child: FilledButton.tonal(
              onPressed: onTap,
              onLongPress: onLongPress,
              style: FilledButton.styleFrom(
                padding: EdgeInsets.zero,
                textStyle:
                    const TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
              ),
              child: Text(label),
            ),
          );
        }

        final int slots = pin.length < 4 ? 4 : pin.length;
        return GlassSheet(
          child: AlertDialog(
            title: Text(title),
            content: SizedBox(
              width: 280,
              child: SingleChildScrollView(
                child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: <Widget>[
                      for (int i = 0; i < slots; i++)
                        Container(
                          width: 14,
                          height: 14,
                          margin: const EdgeInsets.symmetric(horizontal: 6),
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: i < pin.length
                                ? Theme.of(ctx).colorScheme.primary
                                : Colors.transparent,
                            border: Border.all(
                                color: Theme.of(ctx)
                                    .colorScheme
                                    .onSurfaceVariant),
                          ),
                        ),
                    ],
                    ),
                  ),
                  SizedBox(
                    height: 28,
                    child: wrong
                        ? Center(
                            child: Text(tr('Wrong PIN'),
                                style: TextStyle(
                                    color:
                                        Theme.of(ctx).colorScheme.error)))
                        : null,
                  ),
                  for (final List<String> row in const <List<String>>[
                    <String>['1', '2', '3'],
                    <String>['4', '5', '6'],
                    <String>['7', '8', '9'],
                  ])
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(
                        children: <Widget>[
                          for (final String d in row)
                            Expanded(
                              child: Padding(
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 4),
                                child: key(d, () => digit(d)),
                              ),
                            ),
                        ],
                      ),
                    ),
                  Row(
                    children: <Widget>[
                      const Expanded(child: SizedBox()),
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: key('0', () => digit('0')),
                        ),
                      ),
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: key(
                            '⌫',
                            pin.isEmpty
                                ? null
                                : () => setLocal(() {
                                      pin = pin.substring(0, pin.length - 1);
                                      wrong = false;
                                    }),
                            onLongPress: pin.isEmpty
                                ? null
                                : () => setLocal(() {
                                      pin = '';
                                      wrong = false;
                                    }),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                ),
              ),
            ),
            actions: <Widget>[
              TextButton(
                  onPressed: () {
                    forgot = true;
                    close(false);
                  },
                  child: Text(tr('Forgot PIN?'))),
              TextButton(
                  onPressed: () => close(false),
                  child: Text(tr('Cancel'))),
              FilledButton(
                  onPressed: pin.length >= 4 ? submit : null,
                  child: Text(tr('Unlock'))),
            ],
          ),
        );
      },
    ),
  );
  if (ok == true) return true;
  if (forgot && context.mounted) return _forgotAdultPin(context);
  return false;
}

Future<bool> _askPin(BuildContext context, String title) =>
    showAdultPinDialog(context, title);

/// Public PIN prompt for other screens that must not bypass the PIN
/// (Settings clear-all wiped the PIN without asking).
Future<bool> askAdultPin(BuildContext context, String title) =>
    _askPin(context, title);

Future<void> _openHub(BuildContext context) async {
  if (!AdultGate.enabled.value) return;
  if (!await _askPin(context, 'Adult PIN')) return;
  if (!context.mounted) return;
  await pushOnce(context,
      opaqueRoute<void>((_) => const AdultHubScreen()));
}

/// Every adult screen builds through this: gate OFF *or PIN locked*
/// shows nothing adult, and toggling the gate / entering the PIN
/// re-gates an already-open screen live. Before, most screens checked
/// only `enabled` once in build (PIN bypass via Show-tab chip / deep
/// route), and Detail/JAV AI/Western/Indian/Collect/Creator checked
/// nothing at all.
Widget _gateGuard(Widget Function() builder) {
  return ListenableBuilder(
    listenable:
        Listenable.merge(<Listenable>[AdultGate.enabled, AdultGate.unlockTick]),
    builder: (BuildContext context, Widget? child) {
      if (AdultGate.open) return builder();
      return Scaffold(
        appBar: AppBar(title: const Text('18+')),
        body: Center(
          child: Text(AdultGate.enabled.value
              ? tr('Adult PIN locked — enter the PIN from the Adult tab')
              : '18+ is OFF'),
        ),
      );
    },
  );
}

/// Run [load] now if the gate is open, else once when it opens — an
/// adult screen opened while locked must not fetch adult content in
/// initState, and must not stay empty after the PIN is entered.
mixin _GateLoad<T extends StatefulWidget> on State<T> {
  bool _gateStarted = false;
  VoidCallback? _gateListener;

  void gateLoad(VoidCallback load) {
    if (AdultGate.open) {
      _gateStarted = true;
      load();
      return;
    }
    void listener() {
      if (!mounted || _gateStarted || !AdultGate.open) return;
      _gateStarted = true;
      _removeGateListener();
      load();
    }

    _gateListener = listener;
    AdultGate.enabled.addListener(listener);
    AdultGate.unlockTick.addListener(listener);
  }

  void _removeGateListener() {
    final VoidCallback? l = _gateListener;
    if (l == null) return;
    AdultGate.enabled.removeListener(l);
    AdultGate.unlockTick.removeListener(l);
    _gateListener = null;
  }

  @override
  void dispose() {
    _removeGateListener();
    super.dispose();
  }
}

/// Decoded data-URI logos, cached: base64Decode ran on every grid
/// item build (scroll jank + repeated allocation of the same bytes).
final Map<String, Uint8List> _logoBytesCache = <String, Uint8List>{};

Uint8List? _logoBytes(String data) {
  // A corrupt/huge data URI was decoded whole and retained as a
  // cache key (96 of them); real logos are far under this.
  if (data.length > 2097152) return null;
  final Uint8List? hit = _logoBytesCache[data];
  if (hit != null) return hit;
  try {
    final Uint8List bytes = base64Decode(data.split(',').last);
    if (_logoBytesCache.length > 96) _logoBytesCache.clear();
    _logoBytesCache[data] = bytes;
    return bytes;
  } catch (e) {
    return null;
  }
}

/// Exact collected studio logo, whatever its file type. 52 of the
/// collected logos are SVG (western 48: 41 http + 7 data-URI, JAV 4);
/// Image.network/memory cannot decode SVG, so in Flutter those exact
/// logos errored and fell back to a domain favicon / letter — the
/// "wrong logos seated" the user saw (13 of the first 24 western
/// strip logos are SVG). SVG goes through flutter_svg, raster is
/// decoded once and painted trimmed (below). On any error the
/// caller's letter placeholder shows, never a favicon substitute.
///
/// Fill (52/60: letter, then tiny/dark/cut logos not filling the
/// square box): plain BoxFit.contain honours the file's own
/// margins, so a wordmark centred in a mostly-empty transparent
/// canvas (or a white-margin JPG) painted tiny inside the tile,
/// the un-clipped rectangle poked square corners over the rounded
/// card (cut look), and a wrong recorded bg made light ink vanish
/// on a light card (dark/blank look). Raster logos are therefore
/// analysed once per URL: content bounding box (alpha, or pixels
/// differing from the baked edge colour) is painted contain into
/// the full box with 2px padding — largest size that cuts
/// nothing, never stretched — the card takes the baked edge
/// colour when margins were trimmed, and a transparent logo whose
/// measured ink would vanish on the recorded bg flips the card
/// to the contrasting colour. SVG has no pixels to trim; it
/// paints contain at full box and flips bg by its explicit fill
/// luminance the same way.
Widget _exactLogoImage(String url, Widget Function(Color ink) fallback,
        {required Color bg,
        double radius = 20,
        double padding = 2,
        Color? border,
        bool priority = false,
        String referer = ''}) =>
    _ExactLogoImage(
        url: url,
        fallback: fallback,
        bg: bg,
        radius: radius,
        padding: padding,
        border: border,
        priority: priority,
        referer: referer);

/// One analysed raster logo: decoded image + content box.
class _LogoRaster {
  const _LogoRaster(this.image, this.src, this.edgeBg, this.contentLum,
      this.transparentBg);
  final ui.Image image;
  final Rect src; // content bbox in image pixels
  final Color? edgeBg; // baked margin colour, when trustworthy
  final double contentLum; // 0 dark .. 1 light, alpha-weighted
  final bool transparentBg;
}

final Map<String, _LogoRaster?> _logoRasterCache =
    <String, _LogoRaster?>{};
final Map<String, Future<_LogoRaster?>> _logoRasterInFlight =
    <String, Future<_LogoRaster?>>{};

Future<_LogoRaster?> _analyseLogo(String key, Uint8List bytes) {
  if (_logoRasterCache.containsKey(key)) {
    // LRU touch: visible tiles must not be the eviction victims.
    final _LogoRaster? hit = _logoRasterCache.remove(key);
    _logoRasterCache[key] = hit;
    return Future<_LogoRaster?>.value(hit);
  }
  return _logoRasterInFlight[key] ??= () async {
    _LogoRaster? out;
    try {
      out = await _decodeLogoRaster(bytes);
    } catch (_) {
      out = null;
    }
    _logoRasterInFlight.remove(key);
    _logoRasterCache[key] = out;
    while (_logoRasterCache.length > 96) {
      // No explicit dispose: a mounted tile may still paint the
      // evicted image; unreachable ui.Images are GC-collected.
      _logoRasterCache.remove(_logoRasterCache.keys.first);
    }
    return out;
  }();
}

Future<_LogoRaster?> _decodeLogoRaster(Uint8List bytes) async {
  // 360px covers the largest tile (~115dp) at 3x; decoding a
  // 4000px wikimedia original per tile was scroll jank + GPU.
  final ui.Codec codec =
      await ui.instantiateImageCodec(bytes, targetWidth: 360);
  final ui.FrameInfo frame = await codec.getNextFrame();
  codec.dispose();
  final ui.Image image = frame.image;
  final ByteData? data =
      await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  if (data == null) {
    image.dispose();
    return null;
  }
  final int w = image.width;
  final int h = image.height;
  final Uint8List px = data.buffer.asUint8List();
  int at(int x, int y, int c) => px[(y * w + x) * 4 + c];
  // Border sample: baked margin colour + transparency share.
  int borderN = 0, borderClear = 0;
  double er = 0, eg = 0, eb = 0;
  void border(int x, int y) {
    borderN++;
    if (at(x, y, 3) < 30) {
      borderClear++;
    } else {
      er += at(x, y, 0);
      eg += at(x, y, 1);
      eb += at(x, y, 2);
    }
  }

  for (int x = 0; x < w; x += 2) {
    border(x, 0);
    if (h > 1) border(x, h - 1);
  }
  for (int y = 0; y < h; y += 2) {
    border(0, y);
    if (w > 1) border(w - 1, y);
  }
  final bool transparentBg =
      borderN > 0 && borderClear / borderN > 0.6;
  final int opaqueBorder = borderN - borderClear;
  final double edgeR = opaqueBorder > 0 ? er / opaqueBorder : 255;
  final double edgeG = opaqueBorder > 0 ? eg / opaqueBorder : 255;
  final double edgeB = opaqueBorder > 0 ? eb / opaqueBorder : 255;
  // Content bbox + ink luminance, sampled every 2px.
  int minX = w, minY = h, maxX = -1, maxY = -1;
  double lumSum = 0, alphaSum = 0;
  int edgeLike = 0, borderSeen = 0;
  for (int y = 0; y < h; y += 2) {
    for (int x = 0; x < w; x += 2) {
      final int a = at(x, y, 3);
      if (a < 40) continue;
      final int r = at(x, y, 0), g = at(x, y, 1), b = at(x, y, 2);
      final double dist = (r - edgeR).abs() +
          (g - edgeG).abs() +
          (b - edgeB).abs();
      final bool isBorder = x < 2 || y < 2 || x >= w - 2 || y >= h - 2;
      if (isBorder) {
        borderSeen++;
        if (dist <= 60) edgeLike++;
      }
      if (!transparentBg && dist <= 60) continue; // baked margin
      if (x < minX) minX = x;
      if (y < minY) minY = y;
      if (x > maxX) maxX = x;
      if (y > maxY) maxY = y;
      final double lum =
          (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255;
      lumSum += lum * a;
      alphaSum += a;
    }
  }
  if (alphaSum == 0) {
    image.dispose();
    return null; // fully transparent file: letter is honest
  }
  if (maxX < 0) {
    // Opaque but uniform (full-bleed flat logo): paint the whole
    // frame contain instead of dropping to the letter.
    return _LogoRaster(
        image,
        Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
        null,
        (0.2126 * edgeR + 0.7152 * edgeG + 0.0722 * edgeB) / 255,
        transparentBg);
  }
  // Trust the edge colour as card bg only when the border really
  // is one flat margin colour; a logo bleeding to its edges must
  // not tint the card with averaged content.
  final bool flatEdge =
      !transparentBg && borderSeen > 0 && edgeLike / borderSeen > 0.85;
  final Rect src = Rect.fromLTRB(
    (minX - 2).clamp(0, w - 1).toDouble(),
    (minY - 2).clamp(0, h - 1).toDouble(),
    (maxX + 3).clamp(1, w).toDouble(),
    (maxY + 3).clamp(1, h).toDouble(),
  );
  return _LogoRaster(
    image,
    src,
    flatEdge
        ? Color.fromARGB(
            255, edgeR.round(), edgeG.round(), edgeB.round())
        : null,
    lumSum / alphaSum,
    transparentBg,
  );
}

class _LogoPainter extends CustomPainter {
  const _LogoPainter(this.raster, this.padding);
  final _LogoRaster raster;
  final double padding;
  @override
  void paint(Canvas canvas, Size size) {
    final Rect box = Rect.fromLTWH(padding, padding,
        size.width - padding * 2, size.height - padding * 2);
    if (box.width <= 0 || box.height <= 0) return;
    final Rect dst = Alignment.center
        .inscribe(
            Size(raster.src.width, raster.src.height)
                .scaleToFit(box.size),
            box);
    canvas.drawImageRect(
        raster.image,
        raster.src,
        dst,
        Paint()
          ..filterQuality = FilterQuality.medium
          ..isAntiAlias = true);
  }

  @override
  bool shouldRepaint(_LogoPainter old) =>
      old.raster != raster || old.padding != padding;
}

extension on Size {
  Size scaleToFit(Size box) {
    if (width <= 0 || height <= 0) return box;
    final double s =
        (box.width / width) < (box.height / height)
            ? box.width / width
            : box.height / height;
    return Size(width * s, height * s);
  }
}

class _ExactLogoImage extends StatefulWidget {
  const _ExactLogoImage(
      {required this.url,
      required this.fallback,
      required this.bg,
      required this.radius,
      required this.padding,
      required this.border,
      required this.priority,
      required this.referer});
  final String url;
  final Widget Function(Color ink) fallback;
  final Color bg;
  final double radius;
  final double padding;
  final Color? border;
  final bool priority;
  final String referer;
  @override
  State<_ExactLogoImage> createState() => _ExactLogoImageState();
}

class _ExactLogoImageState extends State<_ExactLogoImage> {
  Future<Uint8List?>? _bytes;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(_ExactLogoImage old) {
    super.didUpdateWidget(old);
    if (old.url != widget.url) _load();
  }

  void _load() {
    final String u = widget.url.trim();
    _bytes = u.toLowerCase().startsWith('data:')
        ? Future<Uint8List?>.value(null)
        : fetchLogoBytes(u,
            referer: widget.referer, priority: widget.priority);
  }

  Widget _card(Color bg, Widget child) => Container(
        width: double.infinity,
        height: double.infinity,
        // Clip: the logo rectangle used to poke square corners
        // over the rounded card (the "cut" edge in 52/60).
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(widget.radius),
          border: widget.border == null
              ? null
              : Border.all(color: widget.border!),
        ),
        child: child,
      );

  Widget _letter(Color bg) => _card(bg, widget.fallback(_letterInk(bg)));

  /// Card colour that keeps measured ink visible: baked margin
  /// colour wins; transparent ink that would vanish on the
  /// recorded bg flips the card; everything else keeps the
  /// collected bg exactly as seated.
  Color _effectiveBg(_LogoRaster r) {
    if (r.edgeBg != null) return r.edgeBg!;
    if (r.transparentBg) {
      final double bgLum = widget.bg.computeLuminance();
      if (r.contentLum > 0.75 && bgLum > 0.5) {
        return const Color(0xFF111111);
      }
      if (r.contentLum < 0.25 && bgLum <= 0.5) {
        return const Color(0xFFF2F2EE);
      }
    }
    return widget.bg;
  }

  /// SVG ink fix: currentColor (and a fill-less root on a dark
  /// card) renders black in flutter_svg — Team Skeet's exact logo
  /// loaded fine and showed as a blank black card. Point
  /// currentColor at the card ink; explicit fills stay untouched.
  String _svgInk(String svg, Color bg) {
    final bool lightInk = bg.computeLuminance() <= 0.5;
    final String ink = lightInk ? '#ffffff' : '#111111';
    String out = svg.replaceAll('currentColor', ink);
    if (lightInk &&
        !out.toLowerCase().contains('fill') &&
        !out.toLowerCase().contains('<style')) {
      out = out.replaceFirstMapped(
          RegExp(r'<svg\b', caseSensitive: false),
          (Match m) => '<svg fill="$ink"');
    }
    return out;
  }

  /// Mean luminance of explicit SVG fills, -1 when none (the
  /// currentColor path above already follows the card).
  double _svgFillLum(String svg) {
    double sum = 0;
    int n = 0;
    for (final RegExpMatch m in RegExp(
            r'fill\s*[:=]\s*"?#([0-9a-fA-F]{6}|[0-9a-fA-F]{3})\b')
        .allMatches(svg)) {
      String hex = m.group(1)!;
      if (hex.length == 3) {
        hex = hex.split('').map((String c) => '$c$c').join();
      }
      final int v = int.parse(hex, radix: 16);
      sum += (0.2126 * ((v >> 16) & 255) +
              0.7152 * ((v >> 8) & 255) +
              0.0722 * (v & 255)) /
          255;
      n++;
    }
    return n == 0 ? -1 : sum / n;
  }

  // width/height infinity: without them SvgPicture sized to its
  // intrinsic viewBox and floated small inside the tile instead
  // of filling it (Blacked/Tushy/Pure Taboo letter/small tiles).
  Widget _svg(String svg) {
    Color bg = widget.bg;
    final double fillLum = _svgFillLum(svg);
    if (fillLum > 0.75 && bg.computeLuminance() > 0.5) {
      bg = const Color(0xFF111111);
    } else if (fillLum >= 0 &&
        fillLum < 0.25 &&
        bg.computeLuminance() <= 0.5) {
      bg = const Color(0xFFF2F2EE);
    }
    return _card(
        bg,
        Padding(
          padding: EdgeInsets.all(widget.padding),
          child: SvgPicture.string(_svgInk(svg, bg),
              width: double.infinity,
              height: double.infinity,
              fit: BoxFit.contain,
              alignment: Alignment.center,
              placeholderBuilder: (BuildContext c) =>
                  widget.fallback(_letterInk(bg)),
              errorBuilder: (BuildContext c, Object e, StackTrace st) =>
                  widget.fallback(_letterInk(bg))),
        ));
  }

  Widget _raster(String key, Uint8List bytes) {
    // Animated GIF logos (302 JAV) keep Image.memory animation;
    // a trimmed first frame would freeze them.
    final bool gif = bytes.length > 3 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46;
    if (gif) {
      return _card(
          widget.bg,
          Padding(
            padding: EdgeInsets.all(widget.padding),
            child: Image.memory(bytes,
                width: double.infinity,
                height: double.infinity,
                fit: BoxFit.contain,
                alignment: Alignment.center,
                cacheWidth: 360,
                errorBuilder: (BuildContext c, Object e, StackTrace? st) =>
                    widget.fallback(_letterInk(widget.bg))),
          ));
    }
    return FutureBuilder<_LogoRaster?>(
      future: _analyseLogo(key, bytes),
      builder: (BuildContext c, AsyncSnapshot<_LogoRaster?> snap) {
        final _LogoRaster? r = snap.data;
        if (r == null) {
          // Analysis pending/failed: plain contain now, trimmed
          // fill swaps in when ready; a decode failure is the
          // letter, never a blank card.
          if (snap.connectionState == ConnectionState.done) {
            return _letter(widget.bg);
          }
          return _card(
              widget.bg,
              Padding(
                padding: EdgeInsets.all(widget.padding),
                child: Image.memory(bytes,
                    width: double.infinity,
                    height: double.infinity,
                    fit: BoxFit.contain,
                    alignment: Alignment.center,
                    cacheWidth: 360,
                    errorBuilder:
                        (BuildContext c, Object e, StackTrace? st) =>
                            widget.fallback(_letterInk(widget.bg))),
              ));
        }
        return _card(
            _effectiveBg(r),
            CustomPaint(
                size: Size.infinite,
                painter: _LogoPainter(r, widget.padding)));
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final String u = widget.url.trim();
    final String lower = u.toLowerCase();
    final String path = lower.split('?').first.split('#').first;
    final bool isSvg = lower.startsWith('data:image/svg+xml') ||
        path.endsWith('.svg');
    if (lower.startsWith('data:')) {
      if (isSvg) {
        try {
          final String payload = u.substring(u.indexOf(',') + 1);
          final String svg = lower.contains(';base64')
              ? utf8.decode(base64Decode(payload))
              : Uri.decodeComponent(payload);
          return _svg(svg);
        } catch (_) {
          return _letter(widget.bg);
        }
      }
      final Uint8List? bytes = _logoBytes(u);
      return bytes == null ? _letter(widget.bg) : _raster(u, bytes);
    }
    // Remote exact logo: bytes via fetchLogoBytes (browser UA +
    // studio Referer + Worker /img hedge + disk cache). While
    // loading and on real failure the letter shows — never a
    // blank card.
    return FutureBuilder<Uint8List?>(
      future: _bytes,
      builder: (BuildContext c, AsyncSnapshot<Uint8List?> snap) {
        final Uint8List? bytes = snap.data;
        if (bytes == null) return _letter(widget.bg);
        final String head = String.fromCharCodes(
                bytes.take(1024).where((int b) => b < 128))
            .toLowerCase();
        if (isSvg || head.contains('<svg')) {
          try {
            return _svg(utf8.decode(bytes));
          } catch (_) {
            return _letter(widget.bg);
          }
        }
        return _raster(u, bytes);
      },
    );
  }
}

/// Letter colour that stays readable on a logo card background
/// (white letter on a white JAV logo card was invisible).
Color _letterInk(Color bg) =>
    bg.computeLuminance() > 0.5 ? const Color(0xFF111111) : Colors.white;

// ------------------------------------------------- local like/save marks
// Phone-only persistence via bridge prefs (no account, no key):
// one JSON list per pref key, loaded once, toggled in place.
class LocalMarks {
  LocalMarks(this.prefKey);
  final String prefKey;
  final ValueNotifier<Set<String>> ids =
      ValueNotifier<Set<String>>(<String>{});
  Future<void>? _loading;

  Future<void> load() {
    // Cache the future, not a bool: toggle() during the first load used
    // to run on an empty set, overwrite the pref, then the load landed
    // and resurrected the old marks (lost like/save).
    return _loading ??= () async {
      try {
        final String? raw = await getPref(prefKey);
        if (raw != null && raw.isNotEmpty) {
          ids.value = (jsonDecode(raw) as List<dynamic>)
              .map((dynamic e) => '$e')
              .toSet();
        }
      } catch (e) {
        if (kDebugMode) debugPrint('marks $prefKey load failed: $e');
      }
    }();
  }

  bool has(String id) => ids.value.contains(id);

  Future<void> toggle(String id) async {
    if (id.isEmpty) return;
    await load();
    final Set<String> next = Set<String>.from(ids.value);
    if (!next.remove(id)) next.add(id);
    ids.value = next;
    await setPref(prefKey, jsonEncode(next.toList()));
  }
}

final LocalMarks exclusiveLiked = LocalMarks('exclusiveLiked');
final LocalMarks exclusiveSaved = LocalMarks('exclusiveSaved');
final LocalMarks reelLiked = LocalMarks('reelLiked');
final LocalMarks reelSaved = LocalMarks('reelSaved');
final LocalMarks actressSaved = LocalMarks('actressSaved');
final LocalMarks javSaved = LocalMarks('javSaved');
final LocalMarks shortLiked = LocalMarks('shortLiked');
final LocalMarks shortSaved = LocalMarks('shortSaved');

/// Shorts library metadata (Following / Saved / Liked): the marks
/// above store only ids (actress name / short URL), so the real
/// poster/title/counts/avatar/handle persist beside them in bridge
/// prefs — the lists still render and replay after a restart, with
/// no fake data. Legacy id-only marks show honestly (letter avatar /
/// reconstructed Javtiful media when the uid allows it).
class ShortsMeta {
  ShortsMeta._();
  static final ValueNotifier<int> tick = ValueNotifier<int>(0);
  static final Map<String, Map<String, dynamic>> items =
      <String, Map<String, dynamic>>{};
  static final Map<String, Map<String, dynamic>> following =
      <String, Map<String, dynamic>>{};
  static Future<void>? _loading;
  static Future<void> _chain = Future<void>.value();

  static Future<void> load() {
    return _loading ??= () async {
      await Future.wait(<Future<void>>[
        shortLiked.load(),
        shortSaved.load(),
        actressSaved.load(),
      ]);
      Future<void> read(
          String key, Map<String, Map<String, dynamic>> into) async {
        try {
          final String? raw = await getPref(key);
          if (raw == null || raw.isEmpty) return;
          final dynamic j = jsonDecode(raw);
          if (j is! Map) return;
          for (final MapEntry<dynamic, dynamic> e in j.entries) {
            if (e.value is Map) {
              into['${e.key}'] = Map<String, dynamic>.from(
                  e.value as Map<dynamic, dynamic>);
            }
          }
        } catch (e) {
          if (kDebugMode) debugPrint('shorts meta $key load failed: $e');
        }
      }

      await read('shortMeta', items);
      await read('shortFollowingMeta', following);
      tick.value++;
    }();
  }

  static Future<void> _persist() {
    _chain = _chain.then((_) async {
      try {
        await setPref('shortMeta', jsonEncode(items));
        await setPref('shortFollowingMeta', jsonEncode(following));
      } catch (e) {
        if (kDebugMode) debugPrint('shorts meta persist failed: $e');
      }
      tick.value++;
    });
    return _chain;
  }

  /// Remember a short when it is liked/saved (drop the metadata
  /// only when it is neither, so Saved and Liked share one entry).
  static Future<void> rememberItem(JavItem item) async {
    await load();
    if (!shortLiked.has(item.url) && !shortSaved.has(item.url)) {
      if (items.remove(item.url) != null) await _persist();
      return;
    }
    items[item.url] = <String, dynamic>{
      'title': item.title,
      'code': item.code,
      'poster': item.poster,
      'media': item.shortMedia,
      'slug': item.actSlug,
      'actName': item.actName,
      'avatar': item.actAvatar,
      'views': item.views,
      'likes': item.likes,
      'comments': item.comments,
      'caption': item.shortCaption,
      'tags': item.shortTags,
      'duration': item.durationSec,
      'at': DateTime.now().millisecondsSinceEpoch,
    };
    // Cap: one entry per liked/saved short, newest kept.
    if (items.length > 400) {
      final List<String> keys = items.keys.toList()
        ..sort((String a, String b) => ((items[a]?['at'] as num?) ?? 0)
            .compareTo((items[b]?['at'] as num?) ?? 0));
      for (final String k in keys.take(items.length - 400)) {
        items.remove(k);
      }
    }
    await _persist();
  }

  static Future<void> rememberFollowing(
      String name, String photo, String handle) async {
    await load();
    if (!actressSaved.has(name)) {
      if (following.remove(name) != null) await _persist();
      return;
    }
    following[name] = <String, dynamic>{
      'photo': photo,
      'handle': handle,
      'at': DateTime.now().millisecondsSinceEpoch,
    };
    await _persist();
  }

  /// Rebuild a playable JavItem from persisted metadata (or, for a
  /// legacy URL-only mark, from the Javtiful uid in the URL).
  static JavItem itemFor(String url) {
    final Map<String, dynamic> m = items[url] ?? <String, dynamic>{};
    String media = '${m['media'] ?? ''}';
    if (media.isEmpty) {
      final String uid = url.split('/').last;
      if (RegExp(r'^[0-9a-f]{32}$').hasMatch(uid)) {
        media = 'https://shorts.avtik.com/shorts/playback/$uid/v1/v720.m3u8';
      }
    }
    final JavItem out = JavItem(
      code: '${m['code'] ?? ''}',
      site: 'javtiful',
      title: '${m['title'] ?? ''}'.isEmpty ? 'Short' : '${m['title']}',
      poster: '${m['poster'] ?? ''}',
      url: url,
      siteName: 'Javtiful',
      sources: <JavSource>[JavSource('javtiful', url, 1)],
      durationSec: (m['duration'] as num?)?.toInt() ?? 0,
      views: (m['views'] as num?)?.toInt() ?? 0,
    );
    out.shortMedia = media;
    out.actSlug = '${m['slug'] ?? ''}';
    out.actName = '${m['actName'] ?? ''}';
    out.actAvatar = '${m['avatar'] ?? ''}';
    out.likes = (m['likes'] as num?)?.toInt() ?? 0;
    out.comments = (m['comments'] as num?)?.toInt() ?? 0;
    out.shortCaption = '${m['caption'] ?? ''}';
    final dynamic tg = m['tags'];
    if (tg is List) {
      out.shortTags = <String>[for (final dynamic t in tg) '$t'];
    }
    return out;
  }

  /// Clear-all: drop in-memory metadata too, or the next toggle
  /// would re-persist the wiped lists (marks pattern in settings).
  static void clearMemory() {
    items.clear();
    following.clear();
    tick.value++;
  }

  /// Liked/saved shorts, newest first.
  static List<JavItem> listFor(LocalMarks marks) {
    final List<String> urls = marks.ids.value.toList()
      ..sort((String a, String b) => ((items[b]?['at'] as num?) ?? 0)
          .compareTo((items[a]?['at'] as num?) ?? 0));
    return <JavItem>[for (final String u in urls) itemFor(u)];
  }
}
/// Cum Vault pics (old VLT.p): photo urls hearted in the viewer.
final LocalMarks vaultPics = LocalMarks('cumVaultPics');
final LocalMarks vaultGalleries = LocalMarks('cumVaultGalleries');

/// Cum Vault metadata (old VLT.p / VLT.g): a hearted pic/gallery is
/// more than its URL — gallery title + page, source, thumb, photo
/// count, index and save time persist in their own prefs, so the
/// Vault shows real cards and reopens the gallery (not a raw URL in
/// the browser). Legacy URL-only marks migrate in place.
class VaultMeta {
  VaultMeta._();
  static final ValueNotifier<int> tick = ValueNotifier<int>(0);
  static final Map<String, Map<String, dynamic>> pics =
      <String, Map<String, dynamic>>{};
  static final Map<String, Map<String, dynamic>> galleries =
      <String, Map<String, dynamic>>{};
  static Future<void>? _loading;
  static Future<void> _chain = Future<void>.value();

  static Future<void> load() {
    return _loading ??= () async {
      await vaultPics.load();
      await vaultGalleries.load();
      Future<Map<String, Map<String, dynamic>>> read(String key) async {
        try {
          final String? raw = await getPref(key);
          if (raw == null || raw.isEmpty) {
            return <String, Map<String, dynamic>>{};
          }
          final dynamic j = jsonDecode(raw);
          if (j is! Map) return <String, Map<String, dynamic>>{};
          return <String, Map<String, dynamic>>{
            for (final MapEntry<dynamic, dynamic> e in j.entries)
              if (e.value is Map)
                '${e.key}': Map<String, dynamic>.from(
                    e.value as Map<dynamic, dynamic>),
          };
        } catch (e) {
          if (kDebugMode) debugPrint('vault meta $key load failed: $e');
          return <String, Map<String, dynamic>>{};
        }
      }

      pics.addAll(await read('cumVaultPicsMeta'));
      galleries.addAll(await read('cumVaultGalleriesMeta'));
      bool migrated = false;
      for (final String u in vaultPics.ids.value) {
        if (!pics.containsKey(u)) {
          pics[u] = <String, dynamic>{'k': u, 't': u, 'f': u, 'ts': 0};
          migrated = true;
        }
      }
      for (final String u in vaultGalleries.ids.value) {
        if (!galleries.containsKey(u)) {
          galleries[u] = <String, dynamic>{'u': u, 't': u, 'ts': 0};
          migrated = true;
        }
      }
      // Meta whose heart was removed elsewhere must not resurrect.
      pics.removeWhere(
          (String k, Map<String, dynamic> v) => !vaultPics.has(k));
      galleries.removeWhere(
          (String k, Map<String, dynamic> v) => !vaultGalleries.has(k));
      if (migrated) await _persist();
      tick.value++;
    }();
  }

  static Future<void> _persist() async {
    await setPref('cumVaultPicsMeta', jsonEncode(pics));
    await setPref('cumVaultGalleriesMeta', jsonEncode(galleries));
  }

  static Future<bool> _toggle(
      Future<bool> Function() body) {
    final Future<bool> run = _chain.then((_) => body());
    _chain = run.then((_) {}, onError: (Object e) {
      if (kDebugMode) debugPrint('vault toggle failed: $e');
    });
    return run;
  }

  /// Returns true when the pic is now saved.
  static Future<bool> togglePic(String url,
      {String title = '',
      String gallery = '',
      String source = '',
      int index = 0}) {
    return _toggle(() async {
      await load();
      if (vaultPics.has(url)) {
        pics.remove(url);
        await vaultPics.toggle(url);
        await _persist();
        tick.value++;
        return false;
      }
      pics[url] = <String, dynamic>{
        'k': url,
        't': url,
        'f': url,
        'i': index,
        'g': gallery,
        'src': source,
        'gt': title,
        'ts': DateTime.now().millisecondsSinceEpoch,
      };
      await vaultPics.toggle(url);
      await _persist();
      tick.value++;
      return true;
    });
  }

  /// Returns true when the gallery is now saved.
  static Future<bool> toggleGallery(String url,
      {String title = '',
      String source = '',
      String thumb = '',
      int count = 0}) {
    return _toggle(() async {
      await load();
      if (vaultGalleries.has(url)) {
        galleries.remove(url);
        await vaultGalleries.toggle(url);
        await _persist();
        tick.value++;
        return false;
      }
      galleries[url] = <String, dynamic>{
        'u': url,
        't': title.isEmpty ? url : title,
        'src': source,
        'i': thumb,
        'n': count,
        'ts': DateTime.now().millisecondsSinceEpoch,
      };
      await vaultGalleries.toggle(url);
      await _persist();
      tick.value++;
      return true;
    });
  }

  static List<Map<String, dynamic>> sortedPics() {
    final List<Map<String, dynamic>> out = pics.values.toList()
      ..sort((Map<String, dynamic> a, Map<String, dynamic> b) =>
          ((b['ts'] as num?) ?? 0).compareTo((a['ts'] as num?) ?? 0));
    return out;
  }

  static List<Map<String, dynamic>> sortedGalleries() {
    final List<Map<String, dynamic>> out = galleries.values.toList()
      ..sort((Map<String, dynamic> a, Map<String, dynamic> b) =>
          ((b['ts'] as num?) ?? 0).compareTo((a['ts'] as num?) ?? 0));
    return out;
  }
}

/// Heart + bookmark pair bound to two [LocalMarks]; rebuilds on toggle.
class MarkButtons extends StatelessWidget {
  const MarkButtons(
      {super.key,
      required this.id,
      required this.liked,
      required this.saved,
      this.color,
      this.onSaved,
      this.onLiked});
  final String id;
  final LocalMarks liked;
  final LocalMarks saved;
  final Color? color;
  final VoidCallback? onSaved; // called after a save toggle
  final VoidCallback? onLiked; // called after a like toggle

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[liked.ids, saved.ids]),
      builder: (BuildContext context, Widget? child) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            // No visualDensity.compact: it shrank the tap target
            // to ~40dp on every poster overlay / creator row.
            IconButton(
              tooltip: 'Like',
              icon: Icon(
                  liked.has(id) ? Icons.favorite : Icons.favorite_border,
                  color: liked.has(id) ? Colors.redAccent : color),
              onPressed: () async {
                await liked.toggle(id);
                onLiked?.call();
              },
            ),
            IconButton(
              tooltip: 'Save',
              icon: Icon(
                  saved.has(id) ? Icons.bookmark : Icons.bookmark_border,
                  color: color),
              onPressed: () async {
                await saved.toggle(id);
                onSaved?.call();
              },
            ),
          ],
        );
      },
    );
  }
}

/// Settings "I am above 18" button + toggle. Turning ON asks the PIN
/// first when one is set.
class IAmAbove18Tile extends StatelessWidget {
  const IAmAbove18Tile({super.key});
  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: AdultGate.enabled,
      builder: (BuildContext context, bool on, Widget? child) {
        // Glass like the neighbouring Settings cards (Profile /
        // App Update); this tile sat flat between them.
        return Glass(
          padding: EdgeInsets.zero,
          child: SwitchListTile(
          secondary: const Icon(Icons.no_adult_content),
          title: const Text('I am above 18'),
          subtitle: Text(on
              ? 'Adult section is ON'
              : 'Adult section is hidden everywhere'),
          value: on,
          onChanged: (bool v) async {
            if (v && AdultGate.hasPin && !AdultGate.unlocked) {
              if (!await _askPin(context, 'Enter PIN to enable 18+')) return;
            }
            await AdultGate.setEnabled(v);
          },
          ),
        );
      },
    );
  }
}

/// Categories / Show-tab Adult entry. Invisible while 18+ is OFF.
class AdultEntryTile extends StatelessWidget {
  const AdultEntryTile({super.key, this.label = 'Adult'});
  final String label;
  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: AdultGate.enabled,
      builder: (BuildContext context, bool on, Widget? child) {
        if (!on) return const SizedBox.shrink();
        return Glass(
          padding: EdgeInsets.zero,
          onTap: () => _openHub(context),
          child: ListTile(
            leading: const Icon(Icons.no_adult_content),
            title: Text(label),
            subtitle: const Text('JAV · Western · Exclusive · Hentai'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _openHub(context),
          ),
        );
      },
    );
  }
}

/// Settings PIN + per-site ON/OFF lives in settings.dart
/// (_adultSitesSection, compact rows). The old duplicate here
/// rendered giant SwitchListTiles; removed so it cannot return.

// -------------------------------------------------------------- widgets

const Color _uGreen = Color(0xFF9BE15D); // lite green U badge

class UBadge extends StatelessWidget {
  const UBadge({super.key});
  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      decoration: BoxDecoration(
          color: _uGreen, borderRadius: BorderRadius.circular(4)),
      // TalkBack read the bare letter 'U'; say what it means.
      child: Semantics(
        label: 'Uncensored',
        child: const ExcludeSemantics(
          child: Text('U',
              style: TextStyle(
                  fontSize: 9,
                  fontWeight: FontWeight.w900,
                  color: Color(0xFF10240A))),
        ),
      ),
    );
  }
}

/// 8px status dot: spinner while checking, green only stream-proven.
class ServerDot extends StatelessWidget {
  const ServerDot({super.key, required this.status});
  final int status; // -1 checking, 0 red, 1 yellow, 2 green
  @override
  Widget build(BuildContext context) {
    if (status < 0) {
      return const SizedBox(
        width: 8,
        height: 8,
        child: CircularProgressIndicator(strokeWidth: 1.4),
      );
    }
    final Color c = status == 2
        ? const Color(0xFF35D461)
        : status == 0
            ? const Color(0xFFE5484D)
            : const Color(0xFFF5C518);
    // Status was colour-only (green/yellow/red 8px dot): TalkBack
    // and colour-blind users got nothing. Visual unchanged.
    return Semantics(
      label: status == 2
          ? 'Verified playable'
          : status == 0
              ? 'Not playable'
              : 'Not verified yet',
      child: Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(color: c, shape: BoxShape.circle),
      ),
    );
  }
}

/// Card title defence: a URL/junk title never renders as a
/// subtitle, and the code is not repeated under its code row.
String _cardTitle(JavItem item) => cleanListingTitle(item.title,
    siteName: item.siteName, code: item.isProvenJav ? item.code : '');

/// Per-item display-code memo (101): every hub rebuild (live
/// landing, scroll page, duration bump) re-ran normalizeCode +
/// codeInText/provenWesternJavCode regexes for every visible
/// card. Key covers everything the result can change with:
/// source count (live merge), javProven, catalogue loaded.
final Expando<(int, String)> _displayCodeCache =
    Expando<(int, String)>('displayCode');

/// Card code row, one shape for every site (Part1/100): live
/// listings arrive as sone620 / SONE 620 / [SONE-620] / FC2-PPV-…
/// and the raw string rendered verbatim, so neighbouring cards
/// disagreed and long raw forms ellipsised. Display is the
/// catalogue-normalised code; a proven-JAV card whose parser
/// left code empty (GIGA/JavGuru slug-only cards) recovers it
/// from its own title/URL with the JAV-site extractor, and a
/// western card only from a title code with a known prefix —
/// never a tube id invented as a code.
String _displayCode(JavItem item) {
  final int key = (item.sources.length << 2) |
      (item.javProven ? 2 : 0) |
      (JavCatalogue.instance.loaded ? 1 : 0);
  final (int, String)? hit = _displayCodeCache[item];
  if (hit != null && hit.$1 == key) return hit.$2;
  final String out = _displayCodeUncached(item);
  _displayCodeCache[item] = (key, out);
  return out;
}

String _displayCodeUncached(JavItem item) {
  final String norm = normalizeCode(item.code);
  // Proven only: a western tube id also normalises to a
  // code shape (GAXO-542) and must never become the headline.
  if (norm.isNotEmpty && item.isProvenJav) return norm;
  if (item.code.trim().isNotEmpty && item.isProvenJav) {
    return item.code.trim().toUpperCase();
  }
  if (item.isProvenJav) {
    final String derived = codeInText('${item.title} ${item.url}');
    if (derived.isNotEmpty) return derived;
  }
  return provenWesternJavCode(item.title);
}

/// Duration learned from any same-code listing this session
/// (Part1/99): catalogue rows carry no duration and some live
/// parsers (GIGA/JavGuru) leave it 0 because the badge sits
/// outside the anchor, while another site's card for the same
/// code carries it. The badge then shows on every card of that
/// code instead of only the site that printed it. Never
/// invented: only a real listing duration is recorded.
final Map<String, int> _knownDuration = <String, int>{};

/// Bumped (post-frame, learning happens inside build) when a new
/// duration is learned, so a card already on screen gains its
/// badge the moment a twin listing proves it instead of only
/// after some unrelated rebuild (53: badge inconsistent).
final ValueNotifier<int> _durationRev = ValueNotifier<int>(0);
bool _durationBumpQueued = false;
void _bumpDurations() {
  if (_durationBumpQueued) return;
  _durationBumpQueued = true;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    _durationBumpQueued = false;
    _durationRev.value++;
  });
}

/// Western cards carry no code, so the same video from another
/// site in the same row/grid was the only duration evidence and
/// the badge showed on one card but not its twin (Part2/91).
/// Key = exact normalised clean title, long enough that a
/// generic short title cannot borrow a stranger's duration.
/// Title/code are final, so the key never changes (101): the
/// badge builder runs for every visible card on each duration
/// bump and used to redo clean-title + regex strip each time.
final Expando<String> _durationKeyCache =
    Expando<String>('durationKey');
final RegExp _nonAlnumRe = RegExp(r'[^a-z0-9]+');

String _durationTitleKey(JavItem item) {
  final String? hit = _durationKeyCache[item];
  if (hit != null) return hit;
  final String t =
      _cardTitle(item).toLowerCase().replaceAll(_nonAlnumRe, '');
  return _durationKeyCache[item] = t.length >= 16 ? 't:$t' : '';
}

/// Items already learned at the current [_knownDuration]
/// generation (101): _gridSliver/_grid call _learnDurations over
/// the WHOLE shown list on every hub build, and the list grows
/// by 60 a page — each rebuild re-ran normalize + title-key
/// regexes for hundreds of already-known cards on the scroll
/// path (identical-frame stalls). durationSec is final, so one
/// learn per item per generation is enough; the generation
/// bumps when the map clears so relearn still happens then.
final Expando<int> _durationLearned = Expando<int>('durationLearned');
int _durationGen = 0;

void _learnDuration(JavItem item) {
  if (item.durationSec <= 0) return;
  if (_durationLearned[item] == _durationGen) return;
  _durationLearned[item] = _durationGen;
  // Learn under BOTH keys: a coded listing taught only the code
  // key while its codeless twin looked up only the title key
  // (and vice versa), so one card badged and the other did not.
  final String code = normalizeCode(item.code);
  final String titleKey = _durationTitleKey(item);
  bool changed = false;
  for (final String key in <String>[
    if (code.isNotEmpty) code,
    if (titleKey.isNotEmpty) titleKey,
  ]) {
    if ((_knownDuration[key] ?? 0) < item.durationSec) {
      if (_knownDuration.length > 4000) {
        _knownDuration.clear();
        _durationGen++;
        _durationLearned[item] = _durationGen;
      }
      _knownDuration[key] = item.durationSec;
      changed = true;
    }
  }
  if (changed) _bumpDurations();
}

int _durationFor(JavItem item) {
  if (item.durationSec > 0) return item.durationSec;
  final String code = normalizeCode(item.code);
  if (code.isNotEmpty && (_knownDuration[code] ?? 0) > 0) {
    return _knownDuration[code]!;
  }
  final String key = _durationTitleKey(item);
  return key.isEmpty ? 0 : (_knownDuration[key] ?? 0);
}

/// Learn every duration in the list BEFORE its cards build, so
/// a twin card built earlier in the same row/grid already sees
/// the badge evidence instead of only after a later rebuild.
void _learnDurations(List<JavItem> items) {
  for (final JavItem it in items) {
    _learnDuration(it);
  }
}

String _fmtDuration(int sec) {
  if (sec <= 0) return '';
  final int h = sec ~/ 3600;
  final int m = (sec % 3600) ~/ 60;
  final int s = sec % 60;
  String two(int v) => v.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(s)}' : '$m:${two(s)}';
}

/// Placeholder tones, deliberately lighter than the hub's navy/
/// black background in both themes. The old placeholder used
/// surfaceContainerHighest, which the dark theme sets to
/// 0xFF111111 — on the hub it was indistinguishable from an empty
/// black card, so a still-loading thumbnail looked broken.
(Color, Color, Color) _placeholderTones(BuildContext context) {
  final bool dark = Theme.of(context).brightness == Brightness.dark;
  return dark
      ? (const Color(0xFF262C3D), const Color(0xFF39415A),
          const Color(0xB3FFFFFF))
      : (const Color(0xFFE9E4D8), const Color(0xFFF7F3E9),
          const Color(0x8A000000));
}

/// No broken-image icons, no blank cards: a visible placeholder
/// with the site label while a poster loads (shimmering) and when
/// it is missing or has failed (static, so it does not promise a
/// load that already gave up).
Widget _posterPlaceholder(BuildContext context, String label,
    {bool loading = false}) {
  final (Color base, Color highlight, Color ink) =
      _placeholderTones(context);
  final Widget face = Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Icon(Icons.movie_outlined, size: 30, color: ink),
        if (label.isNotEmpty) ...<Widget>[
          const SizedBox(height: 4),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 10, color: ink)),
          ),
        ],
      ],
    ),
  );
  if (!loading || MediaQuery.disableAnimationsOf(context)) {
    return Container(color: base, child: face);
  }
  return _PosterShimmer(base: base, highlight: highlight, child: face);
}

/// Loading shimmer for one card. Only mounted while that card has
/// no frame yet, inside the card's own RepaintBoundary, so it
/// stops the moment the poster lands and never repaints the grid.
class _PosterShimmer extends StatefulWidget {
  const _PosterShimmer(
      {required this.base, required this.highlight, required this.child});
  final Color base;
  final Color highlight;
  final Widget child;
  @override
  State<_PosterShimmer> createState() => _PosterShimmerState();
}

class _PosterShimmerState extends State<_PosterShimmer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1400))
    ..repeat();
  // 101: a dozen-plus loading cards each rebuilt + repainted a
  // gradient at full frame rate while scrolling. Quantise to
  // 16 steps/cycle and hand back the identical widget between
  // steps, so the element short-circuits (no rebuild/repaint);
  // the sweep still reads as moving.
  int _step = -1;
  Widget? _cached;

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (BuildContext c, Widget? child) {
        final int step = (_c.value * 16).floor();
        if (step == _step && _cached != null) return _cached!;
        _step = step;
        final double t = step / 16;
        return _cached = Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment(-1.6 + 3.2 * t, -0.35),
              end: Alignment(-0.6 + 3.2 * t, 0.35),
              colors: <Color>[widget.base, widget.highlight, widget.base],
            ),
          ),
          child: child,
        );
      },
      child: widget.child,
    );
  }
}

/// Mitaku covers/photos: mitaku.net 403s the Dart image client
/// AND the Worker /img proxy (live 2026-12-25: direct 403,
/// proxy 502, weserv/wp.com 403), so every Mitaku card sat on a
/// letter placeholder while the kiutaku listing loaded fine.
/// The native fetch (WebView UA + Verify cookie jar, the path
/// that already rescues Cloudflare-gated pages) is tried first
/// for mitaku.net hosts only; everything else is untouched.
/// Small cache + 4-wide gate: a 20-card grid must not spawn 20
/// native threads at once.
final Map<String, Uint8List> _mitakuBytes = <String, Uint8List>{};
final Map<String, Future<Uint8List?>> _mitakuInflight =
    <String, Future<Uint8List?>>{};
int _mitakuActive = 0;
final List<Completer<void>> _mitakuQueue = <Completer<void>>[];

bool _isMitakuImg(String url) {
  final String host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return host == 'mitaku.net' || host.endsWith('.mitaku.net');
}

Future<Uint8List?> _mitakuLoad(String url) {
  final Uint8List? hit = _mitakuBytes[url];
  if (hit != null) return Future<Uint8List?>.value(hit);
  return _mitakuInflight.putIfAbsent(url, () async {
    if (_mitakuActive >= 4) {
      final Completer<void> wait = Completer<void>();
      _mitakuQueue.add(wait);
      await wait.future;
    }
    _mitakuActive++;
    try {
      // Plain native fetch first (fast when clearance is
      // warm); phone FAIL 2026-12-26 proved Cloudflare still
      // walls it cold, so fall back to the hidden-WebView
      // session fetch (real browser engine, same-origin).
      // Referer is mitaku.net itself: the kiutaku Referer
      // drew an origin hotlink 403 in live probes.
      Uint8List? bytes = await nativeHttpBytes(url,
          referer: 'https://mitaku.net/', timeoutSec: 10);
      bytes ??= await nativeMitakuImage(url, timeoutSec: 25);
      if (bytes != null && bytes.isNotEmpty) {
        if (_mitakuBytes.length >= 80) _mitakuBytes.clear();
        _mitakuBytes[url] = bytes;
      }
      return bytes;
    } finally {
      _mitakuActive--;
      _mitakuInflight.remove(url);
      if (_mitakuQueue.isNotEmpty) {
        _mitakuQueue.removeAt(0).complete();
      }
    }
  });
}

/// Poster/photo chain: direct (browser UA + site Referer) ->
/// Worker /img proxy -> other-source poster -> its proxy -> only
/// then the placeholder. Bare Image.network sent no Referer, so
/// hotlink-guarded hosts (javtiful.com: 21,941 catalogue posters,
/// 294 of the hub's first 300) 403'd into blank placeholder cards
/// on the phone even though every catalogue row has a poster.
class _ChainImage extends StatefulWidget {
  const _ChainImage(
      {super.key,
      required this.candidates,
      required this.placeholder,
      this.cacheWidth = 360,
      this.fit = BoxFit.cover,
      this.alignment = Alignment.center,
      this.hedge = const Duration(milliseconds: 3000)});
  // (url, headers) as (direct, proxy) pairs in try order;
  // placeholder(loading: true) shows until the first frame,
  // placeholder(loading: false) when every candidate failed.
  final List<(String, Map<String, String>)> candidates;
  final Widget Function(BuildContext, bool loading) placeholder;
  final int cacheWidth;
  final BoxFit fit;
  final Alignment alignment;
  // Proxy hedge delay (Part1/94-98): at the provider default
  // 1.4s nearly every hub card launched its Worker-proxy copy
  // while the direct poster was merely queued/slow, doubling
  // downloads and splitting the line ~30 ways — actress,
  // Shorts and Latest all sat on placeholders ~24s. A fast
  // direct failure (403/404) still launches the proxy at once;
  // only a hanging direct waits this long.
  final Duration hedge;
  @override
  State<_ChainImage> createState() => _ChainImageState();
}

class _ChainImageState extends State<_ChainImage> {
  // A failed chain used to stay placeholder forever while the
  // card was on screen (queue drop / one timeout / 403 burst =
  // blank card that never fills, Ruposh 2026-12-24). Retry the
  // whole chain with backoff while mounted; the placeholder
  // keeps shimmering so it never looks dead.
  int _attempt = 0;
  bool _retryArmed = false;
  Timer? _retryTimer;

  @override
  void dispose() {
    _retryTimer?.cancel();
    super.dispose();
  }

  void _armRetry() {
    if (_retryArmed || _attempt >= 4 || _hasFrame) return;
    _retryArmed = true;
    final Duration delay = <Duration>[
      const Duration(seconds: 2),
      const Duration(seconds: 5),
      const Duration(seconds: 10),
      const Duration(seconds: 20),
    ][_attempt];
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _retryTimer?.cancel();
      _retryTimer = Timer(delay, () {
        _retryArmed = false;
        if (mounted && !_hasFrame) {
          setState(() {
            _attempt++;
            // Mitaku: a failed native load must not stay
            // placeholder for the card's whole life — the
            // backoff retry re-tries the WebView session too
            // (clearance may have warmed since).
            if (_mkFailed) {
              _mkFailed = false;
              _mkUrl = '';
            }
          });
        }
      });
    });
  }

  // Candidates actually being loaded/shown. Kept in state so a
  // rebuild that merely APPENDS a candidate (live merge filling
  // posterAlt) does not restart the chain or drop the frame
  // already on screen — the old code reset to candidate 0 on any
  // candidate-list change, and _itemPoster's key included
  // posterAlt, so the whole widget remounted: black flash, then
  // the same poster downloaded again.
  late List<(String, Map<String, String>)> _active = widget.candidates;
  bool _hasFrame = false;
  // Mitaku native-bytes frame (see _mitakuLoad): tried once per
  // URL; on failure the normal chain below still runs.
  Uint8List? _mkBytes;
  String _mkUrl = '';
  bool _mkFailed = false;

  void _tryMitaku() {
    if (_active.isEmpty) return;
    final String url = _active.first.$1;
    if (!_isMitakuImg(url) || url == _mkUrl) return;
    _mkUrl = url;
    _mkBytes = _mitakuBytes[url];
    if (_mkBytes != null) {
      _hasFrame = true;
      return;
    }
    _mitakuLoad(url).then((Uint8List? bytes) {
      if (!mounted || _mkUrl != url) return;
      setState(() {
        if (bytes != null) {
          _mkBytes = bytes;
          _hasFrame = true;
        } else {
          // Native path failed: release the normal chain.
          _mkFailed = true;
        }
      });
    });
  }

  @override
  void didUpdateWidget(_ChainImage old) {
    super.didUpdateWidget(old);
    final Set<String> oldUrls = <String>{
      for (final (String u, Map<String, String> _) in _active) u,
    };
    final bool overlap = widget.candidates
        .any(((String, Map<String, String>) c) => oldUrls.contains(c.$1));
    if (!overlap) {
      // A genuinely different poster (element reused for another
      // item): adopt it and show the placeholder, never the
      // previous item's frame.
      _active = widget.candidates;
      _hasFrame = false;
      _attempt = 0;
      _retryArmed = false;
      _retryTimer?.cancel();
      _mkBytes = null;
      _mkUrl = '';
      _mkFailed = false;
    } else if (!_hasFrame) {
      // Same poster, more candidates than before: adopt the
      // longer chain. RacingDiskImage dedupes in-flight
      // downloads, so the already-running direct load is joined,
      // not restarted.
      _active = widget.candidates;
    }
    // Same poster and a frame is already showing: keep _active
    // untouched so nothing reloads or flickers.
  }

  @override
  Widget build(BuildContext context) {
    if (_active.isEmpty) return widget.placeholder(context, false);
    _tryMitaku();
    if (_mkUrl.isNotEmpty && _mkBytes == null && !_mkFailed) {
      // Mitaku native load in flight: placeholder only, do not
      // also burn the direct+proxy chain that 403/502s anyway.
      return widget.placeholder(context, true);
    }
    if (_mkBytes != null) {
      return Image.memory(
        _mkBytes!,
        fit: widget.fit,
        alignment: widget.alignment,
        filterQuality: widget.cacheWidth >= 540
            ? FilterQuality.high
            : FilterQuality.medium,
        width: double.infinity,
        height: double.infinity,
        gaplessPlayback: true,
        cacheWidth: widget.cacheWidth,
        errorBuilder: (BuildContext c, Object e, StackTrace? st) {
          // Magic bytes passed but decode failed: evict and
          // release the normal chain instead of a placeholder
          // forever (deep recheck bug 7).
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || _mkFailed) return;
            _mitakuBytes.remove(_mkUrl);
            setState(() {
              _mkBytes = null;
              _mkFailed = true;
              _hasFrame = false;
            });
          });
          return widget.placeholder(c, true);
        },
      );
    }
    return Image(
      // Attempt in the key: bumping it remounts the Image state
      // so a retry really re-runs the chain instead of reusing
      // the errored stream.
      key: ValueKey<int>(_attempt),
      image: ResizeImage(
        RacingDiskImage(
            <DiskImage>[
              for (final (String url, Map<String, String> headers)
                  in _active)
                DiskImage(url,
                    headers: headers.isEmpty ? null : headers),
            ],
            hedge: widget.hedge),
        width: widget.cacheWidth,
      ),
      fit: widget.fit,
      alignment: widget.alignment,
      // Default low filter made small Shorts/actress thumbs
      // dark/blurry when a large poster downscaled (Part1/97).
      filterQuality: widget.cacheWidth >= 540
            ? FilterQuality.high
            : FilterQuality.medium,
      width: double.infinity,
      height: double.infinity,
      // A provider swap keeps the previous frame instead of
      // flashing empty while the replacement decodes.
      gaplessPlayback: true,
      // frameBuilder, not loadingBuilder: loadingBuilder's
      // progress is null until the first chunk event, and the
      // old `progress == null ? child : placeholder` therefore
      // rendered the empty child — a pure-black thumbnail — for
      // the whole queue wait + download of a small poster.
      // Here, no frame yet ALWAYS means the visible shimmer
      // placeholder with the site label.
      frameBuilder: (BuildContext c, Widget child, int? frame,
          bool wasSynchronouslyLoaded) {
        if (frame == null) return widget.placeholder(c, true);
        _hasFrame = true;
        if (wasSynchronouslyLoaded) return child;
        // Short fade over the static placeholder: the card is
        // never black between placeholder and poster.
        return Stack(
          fit: StackFit.expand,
          children: <Widget>[
            widget.placeholder(c, false),
            TweenAnimationBuilder<double>(
              tween: Tween<double>(begin: 0, end: 1),
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOut,
              builder: (BuildContext c2, double t, Widget? w) =>
                  Opacity(opacity: t, child: w),
              child: child,
            ),
          ],
        );
      },
      errorBuilder: (BuildContext c, Object e, StackTrace? st) {
        _armRetry();
        return widget.placeholder(c, _attempt < 4);
      },
    );
  }
}

/// Direct (browser UA + Referer) -> Worker proxy candidates for a
/// single photo/poster URL. Bare CachedImage (no headers, no
/// proxy, broken-image icon) blanked Photos/gallery/profile
/// images on hotlink-guarded hosts.
List<(String, Map<String, String>)> _photoCandidates(String url,
    {String referer = ''}) {
  if (url.isEmpty) return const <(String, Map<String, String>)>[];
  final Map<String, String> headers = <String, String>{
    ...imageHeadersFor(url),
    if (referer.isNotEmpty) 'Referer': referer,
  };
  return <(String, Map<String, String>)>[
    (url, headers),
    (workerImgProxy(url), const <String, String>{}),
  ];
}

List<(String, Map<String, String>)> _posterCandidates(JavItem item) {
  final List<(String, Map<String, String>)> directs =
      <(String, Map<String, String>)>[];
  final List<(String, Map<String, String>)> proxies =
      <(String, Map<String, String>)>[];
  final Set<String> seen = <String>{};
  void add(String url, Map<String, String> headers) {
    if (url.isEmpty || !seen.add(url)) return;
    directs.add((url, headers));
    final String proxy = workerImgProxy(url);
    if (seen.add(proxy)) {
      proxies.add((proxy, const <String, String>{}));
    }
  }

  Map<String, String> headersFor(String url, {bool ownSite = false}) {
    final Map<String, String> h =
        imageHeadersFor(url, siteId: ownSite ? item.site : '');
    // Shorts thumbs live on avtik/javtiful hosts that gate on
    // the Shorts page Referer, not the site root the generic
    // header sends (Part1/96: whole row clapper placeholders).
    if (item.shortMedia.isNotEmpty) {
      h['Referer'] = 'https://javtiful.com/shorts';
    }
    return h;
  }

  if (isRealPosterUrl(item.poster)) {
    add(item.poster, headersFor(item.poster, ownSite: true));
  }
  if (isRealPosterUrl(item.posterAlt)) {
    add(item.posterAlt, headersFor(item.posterAlt));
  }
  // Live card whose own poster is empty/junk: the catalogue
  // twin of the same code carries a real poster (Part1/98 —
  // Latest live cards sat on site-name placeholders while the
  // catalogue row had the poster all along).
  final String code = normalizeCode(item.code);
  if (code.isNotEmpty) {
    final JavItem? twin = JavCatalogue.instance.exact(code);
    if (twin != null && !identical(twin, item)) {
      if (isRealPosterUrl(twin.poster)) {
        add(twin.poster, headersFor(twin.poster));
      }
      if (isRealPosterUrl(twin.posterAlt)) {
        add(twin.posterAlt, headersFor(twin.posterAlt));
      }
    }
  }
  // Directs of every host race first, proxies only after
  // (Part1/98): the old poster->its proxy->alt order made a
  // blocked primary host + slow proxy starve the good alt
  // poster for the whole timeout, so the grid never filled.
  return <(String, Map<String, String>)>[...directs, ...proxies];
}

Widget _itemPoster(JavItem item, {int cacheWidth = 360}) => _ChainImage(
      // Stable key: posterAlt used to be part of it, so the live
      // merge filling posterAlt remounted the image mid-scroll
      // (frame dropped, chain restarted, black flash). The alt
      // now reaches the same state via didUpdateWidget.
      key: ValueKey<String>('poster:${item.code}:${item.url}'),
      candidates: _posterCandidates(item),
      cacheWidth: cacheWidth,
      // Part2/19: card poster always fills its tile edge-to-edge
      // (cover, never contain/letterbox). A portrait poster in a
      // landscape tile crops top-weighted so the subject/title
      // band survives instead of the empty middle; landscape
      // thumbs in a 16:9 tile crop ~nothing either way.
      fit: BoxFit.cover,
      alignment: const Alignment(0, -0.35),
      // Poster source name admin-only: placeholder label is the
      // code for normal users, site name only for verified admin.
      placeholder: (BuildContext c, bool loading) =>
          ValueListenableBuilder<bool>(
        valueListenable: adminVerified,
        builder: (_, bool admin, __) => _posterPlaceholder(
            c,
            admin && item.siteName.isNotEmpty
                ? item.siteName
                : (item.isProvenJav ? item.code : ''),
            loading: loading),
      ),
    );

/// Letter placeholder for a star with no real photo — never a
/// random video poster, never a broken image.
Widget _letterPlaceholder(BuildContext context, String name) {
  final String letter = name.trim().isEmpty
      ? '?'
      : name.trim()[0].toUpperCase();
  final (Color base, Color _, Color ink) = _placeholderTones(context);
  return Container(
    color: base,
    child: Center(
      child: Text(letter,
          style: TextStyle(
              fontSize: 34, fontWeight: FontWeight.w900, color: ink)),
    ),
  );
}

/// Duration badge, consistent when known (53): listens for a
/// duration learned later from a twin listing, so the badge
/// appears on this card too; unknown stays no badge (never
/// invented). Always a Positioned (direct Stack child); the
/// listener lives inside it.
Widget _durationBadgeFor(JavItem item) {
  return Positioned(
    right: 5,
    bottom: 5,
    child: ValueListenableBuilder<int>(
      valueListenable: _durationRev,
      builder: (BuildContext c, int rev, Widget? w) {
        final String d = _fmtDuration(_durationFor(item));
        if (d.isEmpty) return const SizedBox.shrink();
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.72),
            borderRadius: BorderRadius.circular(5),
          ),
          child: Text(d,
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 10,
                  fontWeight: FontWeight.w700)),
        );
      },
    ),
  );
}

class JavCard extends StatelessWidget {
  const JavCard(
      {super.key,
      required this.item,
      this.onTap,
      this.wide = false,
      this.portrait = false});
  final JavItem item;
  final VoidCallback? onTap;
  // Old studio/hub video card: thumbnail exactly 16:9, two per
  // row. Portrait grids keep the Expanded poster.
  final bool wide;
  // Hentai only (Ruposh 2026-12-25): old app hentai card was a
  // portrait poster, aspect-ratio 3/4 (#nf-hentai .nf-card.tbw),
  // site/views chip on the poster, heart top-right, no title row
  // under it. The 16:9 wide card cropped the portrait poster.
  final bool portrait;
  @override
  Widget build(BuildContext context) {
    final VoidCallback tap = onTap ??
        () => pushOnce(context,
            opaqueRoute<void>((_) => JavDetailScreen(item: item)));
    _learnDuration(item);
    // Code row only for a real code (normalised/derived above);
    // a western card's heading is its real title (its URL id
    // is not a code).
    final String displayCode = _displayCode(item);
    final bool showCode = displayCode.isNotEmpty;
    // Strip the displayed (derived/normalised) code from the
    // subtitle too, not only the raw parser code.
    final String cardTitle = cleanListingTitle(item.title,
        siteName: item.siteName, code: displayCode);
    final Widget thumb = ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  const ColoredBox(color: Color(0xFF1B2030)),
                  _itemPoster(item),
                  _durationBadgeFor(item),
                  if (portrait && item.siteName.isNotEmpty)
                    Positioned(
                      left: 6,
                      bottom: 6,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.62),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                              color: Colors.white.withValues(alpha: 0.18)),
                        ),
                        child: Text(
                            item.views > 0
                                ? '${item.siteName} · ${item.views >= 1000 ? '${(item.views / 1000).toStringAsFixed(1)}K' : item.views} views'
                                : item.siteName,
                            maxLines: 1,
                            style: const TextStyle(
                                color: Colors.white,
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600)),
                      ),
                    ),
                  Positioned(
                    top: 0,
                    left: 0,
                    child: ValueListenableBuilder<Set<String>>(
                      valueListenable: javSaved.ids,
                      builder: (BuildContext c, Set<String> ids, Widget? w) {
                        final String id =
                            showCode ? displayCode : item.url;
                        final bool fav = ids.contains(id);
                        return IconButton(
                          padding: const EdgeInsets.all(6),
                          constraints: const BoxConstraints(
                              minWidth: 36, minHeight: 36),
                          tooltip: fav ? 'Remove favourite' : 'Favourite',
                          icon: Icon(
                              fav ? Icons.favorite : Icons.favorite_border,
                              color: fav ? Colors.pinkAccent : Colors.white,
                              size: 20,
                              shadows: const <Shadow>[
                                Shadow(color: Colors.black54, blurRadius: 4)
                              ]),
                          onPressed: () => javSaved.toggle(id),
                        );
                      },
                    ),
                  ),
                ],
              ),
            );
    // Clean label instead of merged 'U CODE 3 <title>' fragments.
    return PosterSemantics(
      label: '${showCode ? displayCode : cardTitle}'
          '${item.isUncensored ? ', uncensored' : ''}'
          '${item.sources.length > 1 ? ', ${item.sources.length} sources' : ''}'
          '${showCode && cardTitle.isNotEmpty ? ', $cardTitle' : ''}',
      onTap: tap,
      child: InkWell(
      onTap: tap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (portrait)
            AspectRatio(aspectRatio: 3 / 4, child: thumb)
          else if (wide)
            AspectRatio(aspectRatio: 16 / 9, child: thumb)
          else
            Expanded(child: thumb),
          if (!portrait) const SizedBox(height: 4),
          if (!portrait)
            Row(
            children: <Widget>[
              if (item.isUncensored) ...<Widget>[
                const UBadge(),
                const SizedBox(width: 4),
              ],
              Expanded(
                child: showCode
                    // Code never truncates (Part1/100): long codes
                    // (FC2PPV-…, CARIBBEANCOM-…_001) scale down
                    // to fit the cell instead of ellipsising.
                    ? FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(displayCode,
                            maxLines: 1,
                            softWrap: false,
                            style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700)),
                      )
                    : Text(
                        // Never the site name as a fake code
                        // ("JavSeen" code row): no code -> title
                        // is the heading, 2 lines (same height
                        // budget as code + subtitle).
                        cardTitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 12, fontWeight: FontWeight.w700),
                      ),
              ),

            ],
          ),
          if (!portrait && showCode && cardTitle.isNotEmpty)
            Text(cardTitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11)),
        ],
      ),
      ),
    );
  }
}

/// Admin-removed (hides) card: its page, or every source page,
/// was removed for everyone — never render it again.
bool _itemHidden(JavItem it) =>
    isHiddenUrl(it.url) ||
    (it.sources.isNotEmpty &&
        it.sources.every((JavSource x) => isHiddenUrl(x.url)));

/// Wide (studio/hub) cell: 2 per row, thumbnail exactly 16:9,
/// then code row + up to 2 title lines. mainAxisExtent is
/// computed from the real cell width — a fixed childAspectRatio
/// made the thumbnail ~4:3 on Ruposh's phone, not 16:9.
SliverGridDelegate _wideDelegate(BuildContext context) {
  final double cellW = (MediaQuery.sizeOf(context).width - 18) / 2;
  // Part2/91 card cut: the fixed +54 text block (4 gap + code
  // row + 2 title lines) overflowed the cell at larger system
  // font scales, clipping the title. Grow the cell with the
  // text scale; at scale 1.0 the extent is unchanged.
  final TextScaler scaler = MediaQuery.textScalerOf(context);
  final double textBlock =
      4 + scaler.scale(12) * 1.35 + scaler.scale(11) * 2 * 1.35 + 4;
  return SliverGridDelegateWithFixedCrossAxisCount(
    crossAxisCount: 2,
    crossAxisSpacing: 6,
    mainAxisSpacing: 8,
    mainAxisExtent: cellW * 9 / 16 + (textBlock > 54 ? textBlock : 54),
  );
}

/// Poster prefetch dedupe for the video grids (the hub had none:
/// every thumbnail download started only when its card was built,
/// so a scroll landed on black cards). DiskImage.prefetchEntries
/// itself re-stats the disk cache per call, so never ask twice
/// for the same poster in a session.
final Set<String> _gridPrefetched = <String>{};

/// Warm the disk cache for the next rows while card [from] is
/// being built: direct poster only, with the same Referer/UA
/// headers the card loads with (headerless warming of a
/// hotlink-guarded host only earns a 403). Prefetch runs at spare
/// capacity only inside DiskImage, so visible cards always win.
/// Called every 4th card; the window is the next ~8 rows.
void _prefetchGridPosters(List<JavItem> items, int from) {
  if (from % 4 != 0) return;
  final List<(String, Map<String, String>)> entries =
      <(String, Map<String, String>)>[];
  for (int i = from + 4; i < items.length && entries.length < 6; i++) {
    final JavItem it = items[i];
    if (!isRealPosterUrl(it.poster)) continue;
    if (_gridPrefetched.add(it.poster)) {
      entries.add(
          (it.poster, imageHeadersFor(it.poster, siteId: it.site)));
    }
  }
  if (entries.isEmpty) return;
  if (_gridPrefetched.length > 3000) _gridPrefetched.clear();
  DiskImage.prefetchEntries(entries);
}

/// Scroll position that survives back/re-enter (62): a plain
/// ScrollController starts at 0 and also defeats PageStorageKey
/// restore (initialScrollOffset 0 counts as hasPixels), so the
/// offset is saved per screen identity in-session and handed
/// back as the next controller's initial offset. In-route the
/// live controller also keeps position across grid remounts
/// (busy/filter swaps) instead of resetting to the top.
class _RestoreScroll {
  _RestoreScroll(this.key)
      : controller =
            ScrollController(initialScrollOffset: _offsets[key] ?? 0) {
    if (_offsets.length > 200) _offsets.clear();
    controller.addListener(_save);
  }
  static final Map<String, double> _offsets = <String, double>{};
  final String key;
  final ScrollController controller;

  void _save() {
    if (controller.hasClients) _offsets[key] = controller.offset;
  }

  /// Prefetch trigger (62 batch late): ~9 rows before the end,
  /// and true for a short page that cannot scroll at all, so a
  /// small first batch chains the next page by itself.
  bool get nearEnd =>
      controller.hasClients &&
      controller.position.pixels >=
          controller.position.maxScrollExtent - 1400;

  /// Adult SEARCH pagination trigger (Ruposh 2026-12-25): the
  /// next page loads only when the scroll reaches the very
  /// bottom — never the 1400 px prefetch above, which fetched
  /// page after page while he was still reading and lagged.
  /// 64 px is the last row's tail, not a prefetch window; a
  /// page shorter than the screen is already at its bottom.
  bool get atBottom =>
      controller.hasClients &&
      controller.position.pixels >=
          controller.position.maxScrollExtent - 64;

  /// New search/load starts at the top on purpose; back does not.
  void jumpTop() {
    _offsets[key] = 0;
    if (controller.hasClients) controller.jumpTo(0);
  }

  void dispose() {
    controller.removeListener(_save);
    controller.dispose();
  }
}

/// Next-batch placeholder cell (62): the incoming page paints as
/// two shimmering cards in-grid instead of a 'Load more /
/// Loading…' button under it. No duration badge: the batch has
/// not landed, so no duration is known yet and none is invented;
/// landed cards badge over their poster placeholder via JavCard.
Widget _morePlaceholder(BuildContext context, {bool portrait = false}) =>
    Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        AspectRatio(
          aspectRatio: portrait ? 3 / 4 : 16 / 9,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: _posterPlaceholder(context, '', loading: true),
          ),
        ),
        if (!portrait) ...<Widget>[
          const SizedBox(height: 4),
          const SizedBox(height: 12),
          const SizedBox(height: 11),
        ],
      ],
    );

Widget _grid(BuildContext context, List<JavItem> items,
    {bool shrink = false,
    bool wide = false,
    bool portrait = false,
    bool bottomPad = false,
    ScrollController? controller,
    bool loadingMore = false}) {
  // Blank/junk cards (URL subtitle, no title, no code) never show.
  final List<JavItem> shown = items
      .where((JavItem it) =>
          (it.code.isNotEmpty || _cardTitle(it).isNotEmpty) &&
          !_itemHidden(it))
      .toList();
  _learnDurations(shown);
  return GridView.builder(
    controller: controller,
    shrinkWrap: shrink,
    physics: shrink
        ? const NeverScrollableScrollPhysics()
        : bottomPad
            ? const AlwaysScrollableScrollPhysics()
            : null,
    // 160 (~one row), not the 250 default (Part2/86): every
    // cacheExtent card loads at visible priority and queues
    // ahead of cards scrolled to next — black placeholder
    // cards that popped in very late. _prefetchGridPosters
    // warms further rows at spare capacity instead.
    cacheExtent: 160,
    // Filtered-few search grid (<=10 cards, extent may be 0):
    // padding makes it scrollable to the bottom so page 2+
    // can trigger; long grids keep normal padding.
    padding: EdgeInsets.fromLTRB(
        6,
        6,
        6,
        bottomPad && shown.length <= 10
            ? MediaQuery.sizeOf(context).height * 0.8
            : 6),
    // Every adult video grid: 2 per row, thumbnail exactly 16:9
    // (the portrait 3-col grid is gone; [wide] kept for callers).
    // Hentai is the one exception: portrait 3/4 poster, 2 per row.
    gridDelegate: portrait
        ? SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 2,
            crossAxisSpacing: 6,
            mainAxisSpacing: 8,
            mainAxisExtent: (MediaQuery.sizeOf(context).width - 18) / 2 * 4 / 3,
          )
        : _wideDelegate(context),
    itemCount: shown.length + (loadingMore ? 2 : 0),
    // Manual boundary below; the grid's own boundaries/keep-alives
    // doubled layers per card. Key by code/url so prepend/reset
    // reuses the right element (no poster remount flash).
    addRepaintBoundaries: false,
    addAutomaticKeepAlives: false,
    itemBuilder: (BuildContext context, int i) {
      if (i >= shown.length) {
        return _morePlaceholder(context, portrait: portrait);
      }
      _prefetchGridPosters(shown, i);
      return RepaintBoundary(
          // Code alone collided for duplicate-code cards from
          // different sources (element reused for the wrong
          // poster); code+url is stable and unique per source.
          key: ValueKey<String>('${shown[i].code}|${shown[i].url}'),
          child: JavCard(item: shown[i], wide: true, portrait: portrait));
    },
  );
}

/// Lazy sliver twin of [_grid] for the JAV hub CustomScrollView:
/// header scrolls away with the page, cards still build lazily.
Widget _gridSliver(BuildContext context, List<JavItem> items,
    {bool wide = false, bool prefiltered = false}) {
  final List<JavItem> shown = prefiltered
      ? items
      : items
          .where((JavItem it) =>
              (it.code.isNotEmpty || _cardTitle(it).isNotEmpty) &&
              !_itemHidden(it))
          .toList();
  _learnDurations(shown);
  return SliverPadding(
    padding: const EdgeInsets.all(6),
    sliver: SliverGrid.builder(
      gridDelegate: _wideDelegate(context),
      itemCount: shown.length,
      addRepaintBoundaries: false,
      addAutomaticKeepAlives: false,
      itemBuilder: (BuildContext context, int i) {
        _prefetchGridPosters(shown, i);
        return RepaintBoundary(
            key: ValueKey<String>('${shown[i].code}|${shown[i].url}'),
            child: JavCard(item: shown[i], wide: true));
      },
    ),
  );
}


/// Old Adult hub tile icon: verbatim AD_BX SVG path (24x24) drawn
/// white on the old gradient. Parser covers M/L/H/V/C/Q/Z + the
/// Wetreel <g transform> wrapper; fill-rule evenodd honoured.
class _OldTileIcon extends StatelessWidget {
  const _OldTileIcon(this.svg, {this.size = 27});
  final String svg;
  final double size;
  @override
  Widget build(BuildContext context) => CustomPaint(
      size: Size.square(size), painter: _SvgPathPainter(svg));
}

class _SvgPathPainter extends CustomPainter {
  _SvgPathPainter(this.svg);
  final String svg;
  @override
  void paint(Canvas canvas, Size size) {
    final Paint paint = Paint()..color = Colors.white;
    canvas.scale(size.width / 24, size.height / 24);
    // Wetreel wrapper: translate(12 12.4) scale(.066) translate(-256 -253.5)
    final RegExp tr = RegExp(
        r'translate\(([\d.]+) ([\d.]+)\) scale\(([\d.]+)\) translate\((-?[\d.]+) (-?[\d.]+)\)');
    final RegExpMatch? tm = tr.firstMatch(svg);
    if (tm != null) {
      canvas.translate(double.parse(tm.group(1)!), double.parse(tm.group(2)!));
      final double k = double.parse(tm.group(3)!);
      canvas.scale(k, k);
      canvas.translate(double.parse(tm.group(4)!), double.parse(tm.group(5)!));
    }
    for (final RegExpMatch m
        in RegExp(r'd="([^"]+)"').allMatches(svg)) {
      canvas.drawPath(_parse(m.group(1)!), paint);
    }
  }

  Path _parse(String d) {
    final Path path = Path()..fillType = PathFillType.evenOdd;
    // 'A' (arc) must tokenize: the Wetreel droplet path is built
    // from arcs, and without A its 7 arc numbers were eaten as
    // extra L/C coordinates until num() hit the next command
    // letter and threw FormatException inside paint() — the tile
    // painted its blue gradient, then the throw aborted the rest
    // of the tile, so icon AND label were missing.
    final List<String> tok = RegExp(r'[MLHVCQAZmlhvcqaz]|-?\d*\.?\d+')
        .allMatches(d)
        .map((RegExpMatch m) => m.group(0)!)
        .toList();
    int i = 0;
    double cx = 0, cy = 0, sx = 0, sy = 0;
    String cmd = '';
    bool isCmd(String t) => RegExp(r'^[A-Za-z]$').hasMatch(t);
    // Never throw in paint: a malformed/short tail just ends the
    // path instead of taking the whole tile down with it.
    double? num() {
      if (i >= tok.length || isCmd(tok[i])) return null;
      return double.tryParse(tok[i++]);
    }

    while (i < tok.length) {
      if (isCmd(tok[i])) cmd = tok[i++];
      if (cmd == 'Z' || cmd == 'z') {
        path.close();
        cx = sx;
        cy = sy;
        cmd = '';
        continue;
      }
      final bool rel = cmd == cmd.toLowerCase() && cmd.isNotEmpty;
      final double ox = rel ? cx : 0;
      final double oy = rel ? cy : 0;
      switch (cmd.toUpperCase()) {
        case 'M':
          final double? x = num(), y = num();
          if (x == null || y == null) return path;
          cx = ox + x;
          cy = oy + y;
          sx = cx;
          sy = cy;
          path.moveTo(cx, cy);
          cmd = rel ? 'l' : 'L';
        case 'L':
          final double? x = num(), y = num();
          if (x == null || y == null) return path;
          cx = ox + x;
          cy = oy + y;
          path.lineTo(cx, cy);
        case 'H':
          final double? x = num();
          if (x == null) return path;
          cx = ox + x;
          path.lineTo(cx, cy);
        case 'V':
          final double? y = num();
          if (y == null) return path;
          cy = oy + y;
          path.lineTo(cx, cy);
        case 'C':
          final double? x1 = num(), y1 = num(), x2 = num(), y2 = num();
          final double? x = num(), y = num();
          if (x1 == null || y1 == null || x2 == null || y2 == null ||
              x == null || y == null) {
            return path;
          }
          cx = ox + x;
          cy = oy + y;
          path.cubicTo(ox + x1, oy + y1, ox + x2, oy + y2, cx, cy);
        case 'Q':
          final double? x1 = num(), y1 = num();
          final double? x = num(), y = num();
          if (x1 == null || y1 == null || x == null || y == null) {
            return path;
          }
          cx = ox + x;
          cy = oy + y;
          path.quadraticBezierTo(ox + x1, oy + y1, cx, cy);
        case 'A':
          final double? rx = num(), ry = num(), rot = num();
          final double? large = num(), sweep = num();
          final double? x = num(), y = num();
          if (rx == null || ry == null || rot == null ||
              large == null || sweep == null || x == null || y == null) {
            return path;
          }
          cx = ox + x;
          cy = oy + y;
          path.arcToPoint(Offset(cx, cy),
              radius: Radius.elliptical(rx.abs(), ry.abs()),
              rotation: rot,
              largeArc: large != 0,
              clockwise: sweep != 0);
        default:
          i++;
      }
    }
    return path;
  }

  @override
  bool shouldRepaint(_SvgPathPainter old) => old.svg != svg;
}

Color _hexColor(String h) =>
    Color(0xFF000000 | int.parse(h.substring(1), radix: 16));

// ------------------------------------------------------------------- hub

class _HubFooter extends StatefulWidget {
  const _HubFooter(
      {super.key,
      required this.exhausted,
      required this.onVisible,
      required this.tick});
  final bool exhausted;
  final VoidCallback onVisible;
  // Changes whenever hub content/pages grow: re-triggers the next
  // page from didUpdateWidget instead of remounting the footer
  // (the old length-in-key remounted it on every append, restarting
  // the spinner and churning the element tree each live result).
  final String tick;
  @override
  State<_HubFooter> createState() => _HubFooterState();
}

class _HubFooterState extends State<_HubFooter> {
  bool _queued = false;
  void _queue() {
    if (widget.exhausted || _queued) return;
    _queued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _queued = false;
      if (mounted && !widget.exhausted) widget.onVisible();
    });
  }

  @override
  void initState() {
    super.initState();
    _queue();
  }

  @override
  void didUpdateWidget(_HubFooter old) {
    super.didUpdateWidget(old);
    // Same trigger the remount used to give: content grew (or a
    // live page landed) while the footer is still built near the
    // bottom, so ask for the next page. Post-frame: onVisible
    // setStates the hub, which is illegal during build.
    if (old.tick != widget.tick) _queue();
  }

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 22),
        child: Center(
          child: widget.exhausted
              ? Text(tr('End of results'),
                  style: const TextStyle(color: Colors.white54))
              : const SizedBox(
                  width: 26,
                  height: 26,
                  child: CircularProgressIndicator(strokeWidth: 2.4)),
        ),
      );
}

/// Javtiful items only: fetchJavShorts falls back to catalogue
/// posters when Javtiful fails — those must never pose as shorts.
List<JavItem> _javtifulOnly(List<JavItem> items) => items
    .where((JavItem i) =>
        i.site == 'javtiful' || i.url.contains('javtiful.com'))
    .toList();

/// Banner/wordmark decoded once (base64Decode ran on every hub
/// build before, and the short header cropped the art away).
final Uint8List _javBannerBytes = base64Decode(javBannerB64);
final Uint8List _javLogoBytes = base64Decode(javLogoB64);

/// Spare-capacity warming for the hub's horizontal rows
/// (actress circles / Shorts cards just offscreen), deduped
/// per session like the grid prefetch. Visible row images are
/// normal priority loads and always win the queue.
final Set<String> _rowPrefetched = <String>{};

void _prefetchRowImages(List<(String, Map<String, String>)> entries) {
  final List<(String, Map<String, String>)> fresh =
      <(String, Map<String, String>)>[
    for (final (String, Map<String, String>) e in entries)
      if (_rowPrefetched.add(e.$1)) e,
  ];
  if (fresh.isEmpty) return;
  if (_rowPrefetched.length > 1000) _rowPrefetched.clear();
  DiskImage.prefetchEntries(fresh);
}

// JAV categories: old app 5,035 tags merged to 4390 canonical
// tags (similar variants = aliases of one tag, Ruposh 2026-12-25).
// Format per line: Canonical<TAB>alias1|alias2|... (aliases only
// when merged). Selecting a tag searches every alias on the JAV
// websites + catalogue, deduped. Mapping audit:
// workspace/onair/jav-categories-fix-2026-12-25/merged-tags.md
const String _javTagData =
    'SUBS\nUncensored	MR|No mosaic|#Uncensored|HD Uncensored|JAV LTX De-mosaic|JAV LTX Reduce Mosaic|Minimal Mosaic|Mosaic|Reduce Mosaic|Reducing Mosaic|Uncensored JAV|Uncensored Leak|Uncensored Leaked\nAmateur	AMATEUR|A Real Amateur\nImage Video	IV|Image video\n4K	4K|High Definition\nBig Tits	Big tits|Busty fetish|Huge Tits|Beautiful big breasts|beauty big tits|Big Boobs|Big breast fetish|Big breasts|Big Tits Lover|huge breasts|Large Breasts|Super breasts\nMature Woman	Mature|Attractive Mature Lady|Beautiful mature woman|Mature Beauty|Mature Woma|Mature Woman|Mature Women\nCuckold	Cuckold|Being Cuckolded|Cheating / Cuckold|Cuckold / Cuckold|Cuckold / Cuckold / Ntr|Cuckolding|Cuckolding / Being Cuckolded|Cuckolding/Being Cuckolded|Cuckolding/Cuckolding|Cuckoldry\nHentai collab\nIncest\nCreampie	Creampie|Featured Creampie|Cream Pie|Genuine Creampie\nBlack actor\nRape\nDrama	Drama|A Drama\nBeautiful Girl	Beautiful girl|Beautiful Girl Movie\nMother\nMarried Woman	Married|Wife|Housewife|Housewife / Housewife|Married Woman|Married Woman/Housewife|Married Women/housewives\nLesbian	Lesbian|Lesbians|Lesbian!\nBukkake\nPantyhose	Pantyhose|Pantyhose/Tights|Panty Hose And Tights|Pantyhose and tights|Pantyhose Lovers|Pantyhose mono|Pantyhose Thing|Pantyhose Tights\nButt	Butt fetish|Ass|Ass Fetish|Ass Lover|Butt\nDebut	Debuts|Debut|Debut Productio|Debut Production|Debut Work|Newcomer Debut\nCosplay	Cosplay|Serious cosplay|Girl Cosplay|Cosplay Costume|Cosplay Costumes|Cosplayer|Cosplayers|Home Cosplay\nSolowork	Solowork|Solo Work\nBlowjob	Blowjob|Blow Job\nSlender\nSlut\nPOV\n3P\nBreasts	Boobs fetish|Breast|Breast Fetish|Breasts|Tits\nSquirting	Squirting|Massive Squirting\nDigital Mosaic\nCowgirl\nTitty Fuck	Titty fuck|Cum between tits\n4HR	4HR|4HR+\nNasty\nShaved Pussy	Shaved|Shaved Pussy|Shaving\nFacial	Facials|Facial|facial ejaculation|Facial Cumshot\nAffair\nplan	planning|plan\nHardcore	Hardcore|Erotic/Hardcore\nHandjob	Handjob|Hand Job\nOlder Sister	Older sister|Big sister|elder sister\nUniform\nDocumentary	Documentary|Document|Documentary Piece\nAbuse\nOffice Lady	OL|Office Lady\nDeepthroat	Deep Throat|Deepthroat|Deep Throat Fellatio|Deep Throati|Deep Throating|Ejaculation Deep In The Throat\nBig Butt	Huge Butt|Big Butt|Big ass|Big Asses\nMasturbation\nHumiliation\nOmnibus	Omnibus|Actress Best / Omnibus|Best / Complete|Best / Omnibus|Best Of / Compilation|Best&Omnibus|Best, Omnibus|Best/Compilation\nKiss	Kiss|Kiss Kiss|Kiss / Kiss\nOther fetish	Other fetish|Other Fetishes\nAnal	Anal|anal penetration|Anal Fuck|Anal Intercourse|Anal Play|Anal Sex\nGal\nPickup	Nampa|Pickup|Picking Up Girls|Pick Up|Pick-Up\nEntertainer\nOrgasm	Orgasm|Extreme Orgasm\nPromiscuity\nToys	Toy|Electric Massager|Vibe|Vibrator|Dildo|Toys|Sex Toys\nRestraint	Restraint|Restraints\nVoyeur\nDirty Talk	Dirty Words|Dirty Talk\nMassage	Massage|Erotic massage|Aesthetic massage|Aesthetics And Massage|Beauty and Massage|Esthetic massage|Esthetics and massage|Esthetics/Massage\nSexy\nOriginal\nErotic Wear\nSister	Sister|Sister / sister|Sisters\nCum\nProstitute	Prostitutes|Call Girl|prostitute\nOil Massage	Lotion|Lotion Oil|Oil massage|Lotion / Oil|Lotion and oil|Lotions and oils|Massage Oil\nCunnilingus	Cunnilingus|eatpussy|Eat Pussy\nPetite	Mini|Petite\nTeacher	Female teacher|Teacher\nSmall Tits	Small tits|Small boobs|Small And Small Breasts|Small breasts|Small breasts / small breasts|Small breasts/tiny breasts|Tiny Breasts|Small breasts and small breasts\nRisky Mosaic\nVarious Professions\nOutdoor	Outdoors|Outdoor|Outdoor / Exposure|Outdoor and exposure|Outdoor Exposure|Outdoor/Exposed|Outdoors / Exposure|Outdoors/Exposed|Outdoors・Exposure\nTraining\nBeauty Shop\nBig Cock	huge cocks|Big cock|Huge Dick - Large Dick|Big Cock / Big Cock|Big Dick|Big Dick / Big Dick|Big Dick / Cock|Big Dick / Huge Penis|Big Dick And Big Cock|Big dick/huge cock|Big dick/huge dick|Big Penis|Huge Cock|Huge penis\nUrination	Urination|Urination/Accidental Urination\nBBW	BBW|Fat Woman\nNurse	Nurse|Nurse / nurse\nHot Spring	Hot Spring|Hot Springs\nSweat	Sweat|Sweating\nTall\nSM\nSwimsuit	Swimsuit|Swimsuits\nEvil\nSubmissive Man	Submissive Men|M-man|M Man\nvirgin man\nLingerie	Lingerie|Sexy lingerie\nLeg Fetish	Leg Fetish|Beautiful legs\nGlasses	Glasses|Glasses Girl|beautiful glasses\nCum in Mouth	Cum in mouth|Cum Swallowing|Cum-in-Mouth\nBride\nLesbian Kiss	Lesbian Kiss|Lesbian Kissing\nStepmother\nBack\nMaid	Maid|Maid Costume\nRaw	Raw|Raw Raw\nDrug	Drug|Drugs\nGonzo\nFingering	Finger Fuck|Fingering\nKimono\nCute\nGangbang	Gangbang|Orgy|Group Sex\nClose Up	Close Up|Close-Up\nTranssexual	Transsexual|Shemale|newhalf|New Half|Transsexuals\nFootjob	Footjob|Foot Job\nUnderwear	Underwear|No Bra\nFacesitting	Facesitting|Face Sitting|Facesit\nSubmissive Woman	Submissive Woman|M-girl\nPrank	Prank|Pranks\nCross Dressing	Cross Dressing|cross-dressing/male girl\nShibari\n69\nConfinement\nMolester\nCum Eating\nFemale Boss\nBitch\nAV Actress\nCouple\nMourning\nImpromptu Sex\nFetish\nFair Skin	Fair skin|Beautiful Skin / Whitening|Beautiful Skin And Whitening\nNTR	NTR|Cheating Wife / Ntr / Cuckold|Cheating Wife, Ntr, Cuckold|Cheating/Being Cheated On/NTR|Cheating Wife, Cheating Wife, NTR\nBeautiful Butt\nNice Tits	Nice Tits|Nice Boobs\nWhite Actress\nFemale Detective	Female investigator|Female Detective|Female Inspector\nMiniskirt	Mini Skirt|Miniskirt\nMultiple Story	Multiple Story|Multiple Stories\nBath	Bath|Bathing\nSoapland\nEnema\nSuntan	Sun tan|Suntan\nLove\nPersonal shooting\nTutor\nPornography\nDate\nBondage	Bondage|Japanese Bondage|Binding And Bondage|Bondage / bondage\nStewardess\nUser Submission\nFan Appreciation\nSport	Sport|Sports\nPiss Drinking\nFantasy	Delusion|Fantasy|Delusion Tribe|Daydream|Delusion Group|Delusional|Delusional Tribe|Mousou Zoku|Mousozoku|The Delusional|The Delusionals\nElder Male\nVirgin\nMale Squirting\nBunny Girl\nOld Friend\nSpecial Effects\nSecretary\nFirst Person\nWidow\nHypnosis\nHave boyfriend\nLeotard	Leotard|Leotards\nAnchorwoman\nConceived\nAdultery\nNo\nCheating\nSubordinates&Colleagues	Subordinates / Colleagues|Subordinates and colleagues|Subordinates&Colleagues\nExclusive Distribution\nFemale Dominant	Female Dominant|Female Dominance\nFemale Doctor\nShame\nExposure\nLong Boots\nJD\nMiss\nAthlete\nBreast Milk\nFor Women\nCervix\nMuscle\nBareback\nnipple	Nipples|nipple\nInstructor\nMasturbation Support\nDead Drunk\nTravel\nAction\nModel\nRace Queen\nBusiness Attire\nHotel\nTsundere\nDrinking Party\nLandlady\nCar Sex\nForeign Objects\nRolling Back Eyes&Fainting	Rolling Back Eyes / Fainting|Rolling Back Eyes&Fainting\nInternal Ejaculation\nImmediate Oral\nMasturbator\nEdgeplay\nFellatio\nKissing	Kissing|Kissing And Kissing\nTime Stop	Time Stop|Time Stops\nInnocent\nFighting Action\nCumshot	Cumshots|Cumshot\nAunt\nT*rture\nDance\nSpanking\nEgg Vibrator\nLubricant\nAV OPEN\nFemale Warrior\nHospital&Clinic	Hospital / Clinic|Hospital&Clinic|Hospitals And Clinics\nF cup\nHostess	Hostess|Hostesses\nKnee Socks\nRaw sex\nVoyeurism\nChubby\nUnshaved\nFist	Fisting|Fist\nDoggy Style	Doggy style|Doggystyle\nReversed Role\nPremature Ejaculation\nPaipan\nReserved Role\nPanty flash\nBody Conscious\nYukata\nDoll\nOversea Import\nHow To\nNaked Apron\nVomit	Vomit|Vomiting\nPubic hair\nShower\nSwingers\nTit fuck\nInsult	Insult|Insults\nReal\nCatgirl	Catgirl|Cat Cosplay\nVR\nOther Asian\nFlexible\nSwallow	Swallowing|Swallow\nDelivery table\nNo Undies\nBreast Peeker\nTransformed Heroine\nHot Girl\nFull Service\nCruel Expression\nWaitress\nTickling\nNose Hook\nBeautiful Woman	Beautiful Woman|Beauty / Beautiful Woman\nPure\nBeautiful Skin\nAI-Generated Works\nVacuum\nBooth Girl\nMistress\nFellatio q\nFutanari\nPregnant	Pregnant Woman|Pregnant|Pregnant Women\nOil\nPlump\nPervert\nSex Conversion&Feminized	Sex Conversion / Feminized|Sex Conversion&Feminized\nIdol	Idol & Celebrity|AV Idol|Idol|Idol / Celebrity|Idol / Entertainer|Idol Video|Idols & Entertainers|Idols and Celebrities|Idols And Entertainers|Jav Idols\nSpeculum\nMom Friends\nCelebrity	Celebrity|Celebrities\nSlave	Slave|Sex Slave|Sexual Slavery\nCheongsam\nMasochist\nMask	Masked|Mask|Masks\nReceptionist\nFoot Fetish\nGokkun\nLookalike	Look-alike|Look alike|Lookalike\nOtaku\nLoose Socks\nNude\nAnime Character	Anime Characters|Anime Character\nplural\nPajama	Pajama|pajamas\nYoga\nBlazer\nOther	Others|Other\nCheerleader	Cheerleader|Cheerleaders\nGirl Gacha\nWaist\naphrodisiac\nFighter	Fighters|Fighter\nD cup\nThreesome/Foursome	Threesome / Foursome|3P / 4P|3P&4P|3P, 4P|3P・4P\nCandle\nSuit\nMissionary\nTentacle	Tentacle|Tentacles\nDelivery health\nPanty Voyeur\nRare\nGranny\nOnahole\nClothed Sex\nVoluptuous\nWorks Over Four Hours\nHarem\nOlder Woman\nMom on top\nFlirting\nNetori\nBest of 2025\nToy t*rture\nBus Guide\nInterview\nDark System\nPonytail\nSame-Sex Kissing\nPtM\nFake Penis\nPregnancy\nHistorical Play\nGymnastics Uniform\nCompanion	Companion|A Companion\nBest of 2024\nFemale Ninja\nFat\nPriestess\nImpregnation\n3D\nBreeding\nBest of 2023\nmissionary position\nGay\nSF\nRound girl\nNo moss\nExperience Confession\nBikini\nBest of 2021\nImprove premature ejaculation\nSensitive\nBest of 2019\nLady\nHorror\nBest of 2020\nj	j|j◯\nVtuber\nBest of 2018\nBest of 2017\nCFNM\nNeglect\nMen\'s Esthetic Girl\nBest of 2022\nMen\'s esthetic	Men\'s esthetic|Men\'s esthetics\n2 Ejaculations\nTherapist\nAV OPEN 2014 Middleweight\nASMR\nReprinted Edition\nFetish Clan\nRayya\nSold out\nBathroom\nRomance\nBest of 2016\nBeautiful Pussy	Beautiful Pussy|Beautiful Vagina\nHome\nFemale Streamer\nSuper Short Skirt\nTaiwan\nCoarse hair\nG-cup	G-cup|g cup\nBoob Job\nOnly a few left\nAround 40\nTanned Beauty\nNun\nfaux-skinned\nEyeness\nClit t*rture\nPhoto taken with smartphone\nFirst time	First time|First time filming\nSlutty\nMILF\nWhile stocks last\nNymphomaniac\nBodysuit\nPenis caretaker\nPrivate\nPrincess\nPussy	Pussy|Vagina\nCusco\nInternet cafe\nBlonde	Blonde|Blonde / Blonde\nRealistic\nNude Apron\n40 Years Old\nResale\nMagic Gal\nPet walk\nTaiwan Model\nUS/EU Porn\nGag comedy	Gag · Comedy|Gag comedy\n30 Years Old\nblog\nBeauty Salon\nMan Squirting\nBlow\nage difference\nFalling for pleasure\nTitfuck ejaculation\nIntimate\nMisfire\nYounger Man\nShowgirl\nDouble Blowjob\nCharm	Charm|A Charming\nHas boyfriend\nFirst Shoot\nEarly ejaculation\nOriginal one-shot uncut individual shooting\nRaw change of clothes\nSemen\nFeatured Actress\nVariety\nAV Open 2018 Maniac Fetish Category\nHyper-Girimoza\nVirginity\nBubble socks\nOver 16 Hours\nTesticle Licking\ncensor	Censored|censor|Jav Censored\nDouble Penetration\nAV OPEN 2016 MILF/Housewife Dept.\nVacuum Blowjob\nserious\nPanty Shot	Panty Shot|Panty shots\nAV Open 2016 Housewife & Mature Women Category\nNursing\nheroine\ndrenched in sweat\nFrench kiss\nIndy	Indies|Indy\nBeauty Witch	Beautiful Witch|Beauty Witch\nArmpits\nEjaculation\n4P\nBonus\nClose contact\nFC2 Pay Per View\nCheating Wife\nFC2\n#Personalphotography\n*****-kei\n0930\n1 In Stock\n1 Minute Of Fellatio\n10\'s\n1059 Tokyo	1059 Tokyo|1059.Tokyo\n1080p\n10MU\n10Musume\n1113 Kobo Mousouzoku\n1113 Koubou Mousouzoku\n1113 Studio Delusional Tribe\n140Cm Level\n143Cm\n149Cm\n151Cm\n153Cm\n16 Hours Or More\n167Cm\n173Cm\n18\n18-year-old	18 years old|18-year-old\n19\n19 years old\n1PON\n1Pondo\n2 Hours\n2 Launches\n2 Shots\n2 Times\n20-year-old	20 years old|20-year-old\n2026\n20S\n21 Years Old\n22 Years Old\n25 Years Old\n27 Years Old\n29 Years Old\n3 Cumshot\n3 Million\n3 Oclock Snack\n30S\n30％OFF\n35 Years Old\n37Kg\n4 Ejaculations\n4 Hours Or More\n4 Hours Past Work Time\n4 Queens Of The Reiwa Era\n48Ne\n4K High-Definition\n4K60P\n5 Ejaculations\n50 Minutes\n50 Years Old\n50S\n50％OFFキャンペーン第16弾\n5p\n6 Ejaculations\n60fps\n69 Style\n7 Ejaculations\n7P\n8kvr\nCelebrity Friend	A Celebrity Friend|Celebrity Friend|Celebrity Friends|Celebritys Friend\nA Face Worthy Of A National Treasure.\nA Lewd Family Vr\nA Little Charming\nA Pair Of Sashes\nA Photo\nA Pure Pervert\nA Rare Mosquito\nA Room For Taking In Migokkun\nA Salmon\nA Shop Selling Side Dishes By The Cut\nSingle Work	A Single Work|Single Work\nA Total Of 3 Ejaculations\nA***e\nAaaah\nAaaahh\nAbac Already Sozoku\nAbac Mousouzoku\nAbc Mousouzoku	Abc Delusional Group|Abc Delusional Tribe|Abc Mousou Zoku|Abc Mousouzoku|Abc/delusion\nAbdominal Torture\nAbnormal Companies\nAbortion\nabroad\nAbsolute\nAbsolutely Fantasia\nAbsolutely Fantasy\nAbsolutely Incredible\nAbundance\nAbyss\nAbyss Collectors Occasion\nAcademy Uniform\nAccept\nAccidental Discharge\nAce\nAcme\nAcme Orgasm	Acme Orgasm|Acme · Orgasm|Acme&Orgasm\nActing\nAction & Fighting\nactress\nActress Best\nActress best compilation\nActress Collection\nActress Massage Bar\nActress Massage Stick\nActress Masturbation Stick\nActress Vibrator\nAd Fit In\nAdam Books\nAddictive\nAddition\nAdkenai\nAdministration\nAdministrator Recommended Works\nAdore\nAdult	Adult|Adult Movie\nAdult Summer Campaign\nAdulterer\nAdventure\nAdvertising\nAdvertising Idol\nAdvertising Sales\nAegean\nAerial Lady\nAfro Film\nAge Bracket (30S / 40S / Etc.)\nage fifty\nAge-Old Wife\nAhegao\nAi Energy\nAi Sano\nAiena Rising\nAircontrol	Air Control|Aircontrol\nAkihabara\nAkinori\nAkipin\nAkitori\nAkuma Drama\nAlex\nAli Pagoda\nAlice Japan\nAlien\nAll Japan Camera Club Delusion Group\nAll Japan Kameko Cooperative Mousouzoku\nAll Japan Synergy Delusional Family\nAllstack Pictures\nAlpha International\nAmaenbo\nAmateur 39\nAmateur Anan\nAmateur Bait Delusional Tribe\nAmateur Bait Sweet\nAmateur Baki Baki Video\nAmateur Bakibaki Videos\nAmateur Box Daydream	Amateur Box Daydream|Amateur Box Delusional Tribe|Amateur Box Fantasies|Amateur Box Mousozoku\nAmateur Cafe Fantasies	Amateur Cafe Delusion Group|Amateur Cafe Delusional Tribe|Amateur Cafe Fantasies\nAmateur Clover\nAmateur Express\nAmateur Fishing\nAmateur Floating Around\nAmateur Full On Sleepover\nAmateur Full Taste Test\nAmateur Gallery\nAmateur Girl Delusion Tribe	Amateur Girl Delusion Tribe|Amateur Girl Delusional Group|Amateur Girl Delusional Tribe\nAmateur Hoi Hoi\nAmateur Hoi Hoi Power\nAmateur Hoi Hoi Sh\nAmateur Hoihoi\nAmateur Hoihoi Mousouzoku\nAmateur Huihui\nAmateur Indies\nAmateur Trap	Amateur Lover Trap|Amateur Trap\nAmateur Macchingu Ex\nAmateur Magnet Lover\nAmateur Magnet Z\nAmateur Mamans Sleepover\nAmateur Manman W\nAmateur Manmans Sleepover\nAmateur Mans Genital\nAmateur Mans Pubic Area\nAmateur Matchups Ex Daydream Tribes\nAmateur Mukumuku Genome\nAmateur On The Hill	Amateur On The Hill|The Amateur On The Hill\nAmateur On The Slope\nAmateur Participation Variety\nAmateur Participation Variety Show\nAmateur Pay Pay\nAmateur Paypay\nAmateur Pick-Up\nAmateur porn\nAmateur Pro\nAmateur Pussy Pics\nAmateur Social Club Ex\nAmateur Streamer\nAmateur Time Delusional Tribe	Amateur Time Delusional Tribe|Amateur time/delusion group\nAmateur Tv\nAmateur World	Amateur World|Amateurs Of The World\nAmatur Box Mousouzoku\nAmatur Seduction Daydream Family\nAmazon\nAmbush Hunter\nAmedia\nAmedia Mousouzoku\nAmount Of Work\nAn Amazing Episode\nAnal Creampie\nAnal Cumshot\nAnal Fetish\nanal licking\nAnal penetration ATM\nAnal Sex (cross-dressing Man)\nAnal Sex (TS)\nAnalar\nAnalyst\nAnderhen\nAnderlecht\nAnderuhen\nAndroid Cracked Kumar Te Daydream Trib\nAngra Honpo\nAnii	Ani I|Anii\nAnimation\nAnime\nAnime Cosplay\nAnna And Hanako\nAnna To Hanako\nAnnex Mugon Hero\nAnnoyance\nAnonymous Delusional\nAnus\nAnzu Mousozoku\nAozora Soft\nAozora Software\nApache\nApache Demand\nApollo Mousozoku\nAppachi\nApparel Store Clerk\nAppearance\nApproaching women	Approaching A Woman|Approaching women\nApron\nAqua\nAquamall Hero	Aqua Mall / Hero|Aquamall Hero\nAquinoli\nAra\nArena Entertainment\nAroma Kikaku\nAroma Planning\nAroma Project\nAround\nArtmode	Art Mode|Artmode\nArt Video Sm Mousouzoku\nArtist\nArtvideo Sm Mousou Zoku Burakkure Beru\nAscension\nAshley\nAsia Delusional	Asia Delusional|Asia Mousouzoku|Asia/Delusion\nAsia Mousou Zoku Inta Nashonaru\nAsian Actress\nAsian Delusional Tribe\nAss Licking\nAssembly\nAsshole\nAssmi\nAtagoya Emanuel	Atagoya Emanuel|Atagoya Emmanuelle\nAtena Eizou\nAthena Films	Athena Films|Athena Video\nAthena Pictures\nAtlantis H	Atlantis H|Atlantis-H\nAtmosphere\nAtom\nattacker	Attackers|attacker\nAttackers Studio Jav\nAudaz Japan\nAuntie\nAurora Project Annex\nAuthentic\nAuthentic Idol\nAv	Av|AV女優\nAV Loves Campaign\nAV OPEN 2014 He\nAV OPEN 2014 Heavyweight\nAV OPEN 2014 Mi\nAV OPEN 2014 Su\nAv Open 2014 Super Heavyweight\nAv Open 2015\nAV OPEN 2015 Ac\nAV OPEN 2015 Actress Dept.\nAV OPEN 2015 Am\nAV OPEN 2015 Amateur Dept.\nAv Open 2015 Fetish Department\nAv Open 2015 Girls Department\nAV OPEN 2015 Ma\nAV OPEN 2015 Maiden Dept.\nAv Open 2015 Mature Woman Department\nAV OPEN 2015 Milf Dept.\nAv Open 2015 Ordinary Department\nAV OPEN 2015 Pl\nAV OPEN 2015 Planning Dept.	Av Open 2015 Planning Department|AV OPEN 2015 Planning Dept.\nAV OPEN 2015 SM\nAV OPEN 2015 SM / Hard Dept.\nAv Open 2015 Sm Department\nAv Open 2016 Actress Department\nAV OPEN 2016 Am\nAV OPEN 2016 Amateur Dept.\nAV OPEN 2016 Dr\nAv Open 2016 Drama Department\nAv Open 2016 Fetish Department\nAv Open 2016 Girls Department\nAV OPEN 2016 Ha\nAV OPEN 2016 Hardcore Dept.	Av Open 2016 Hardcore Department|AV OPEN 2016 Hardcore Dept.\nAV OPEN 2016 Maiden Dept.\nAv Open 2016 Mature Woman Department\nAV OPEN 2016 MI\nAv Open 2016 Ordinary Department\nAV OPEN 2016 Pl\nAV OPEN 2016 Planning Dept.	Av Open 2016 Planning Department|AV OPEN 2016 Planning Dept.\nAV OPEN 2016 Va\nAV OPEN 2016 Variety Dept.\nAv Open 2016 Variety Show Department\nAVOPEN 2017 Documentary Dept	Av Open 2017 Documentary Department|AVOPEN 2017 Documentary Dept\nAVOPEN 2017 Drama Dept	Av Open 2017 Drama Department|AVOPEN 2017 Drama Dept\nAVOPEN 2017 Fetish Dept	Av Open 2017 Fetish Department|AVOPEN 2017 Fetish Dept\nAVOPEN 2017 Girl Dept	Av Open 2017 Girls Department|AVOPEN 2017 Girl Dept\nAVOPEN 2017 Hardcore Dept	Av Open 2017 Hardcore Department|AVOPEN 2017 Hardcore Dept\nAv Open 2017 Mania Department\nAv Open 2017 Mature Woman Department\nAv Open 2017 Ordinary Department\nAVOPEN 2017 Planning Dept	Av Open 2017 Planning Department|AVOPEN 2017 Planning Dept\nAV OPEN 2018 Actress Dept\nAV OPEN 2018 Amateur Dept\nAv Open 2018 Fetish Department\nAV OPEN 2018 Hard Dept\nAV OPEN 2018 Maiden Dept\nAv Open 2018 Mature Woman Department\nAv Open 2018 Ordinary Department\nAV OPEN 2018 Planning Dept	Av Open 2018 Planning Department|AV OPEN 2018 Planning Dept\nAva Eiten\nAVOPEN 2017 Act\nAVOPEN 2017 Actress Dept\nAVOPEN 2017 Ama\nAVOPEN 2017 Amatuer Dept\nAVOPEN 2017 Doc\nAVOPEN 2017 Dra\nAVOPEN 2017 Fet\nAVOPEN 2017 Gir\nAVOPEN 2017 Har\nAVOPEN 2017 Man\nAVOPEN 2017 Maniac Dept\nAVOPEN 2017 Mat\nAVOPEN 2017 Mature Dept\nAVOPEN 2017 Pla\nAvs\nAvs Collector\'S\nAvs Collectors Studio Jav\nAyami Yuika\nAygyan\nB An Riri T Brilliant Jizz\nB Kyuu Jukujo Senshuken\nBaba Nuki Emaniel\nBaboon\nBabyentertainment	Babyentertainment|Baby Entertainment\nBabylon Mousozoku	Babylon Delusional Tribe|Babylon Mousozoku\nBack Arch\nbackdrop	Back Drop|backdrop\nBack option\nBackside\nBad Stars Mousouzoku\nBagus\nBalcony\nBald\nBaleman\nBall Gag\nBallet\nBaltan\nBand\nBank Employee\nBaremantsu Mousozoku\nBarikawa\nBarutan\nBaseball Fist\nBasketball\nBathtub\nBatter Spear\nBazooka\nBba\nBdsm\nbearish trader\nBeatle\nBeauty	Beautiful|Beauty\nBeautiful Body\nBeautiful Boy Publishing Company\nBeautiful Breasts\nBeautiful buttocks\nBeautiful Cat\nBeautiful Chest\nBeautiful Feet\nBeautiful Nude Body\nBeautiful Style\nBeautiful Tits\nBeautiful Woman Masturbating\nBeautiful Woman Uncensored\nBeauty Pageant\nBeauty Salon And Massage	Beauty Salon And Massage|Beauty salons and massages\nBeauty System\nBeauty Treatment\nBEAUTY VENUS Campaign\nBeckaku\nBeefly\nBeetle\nBefree	Befree|be free\nBeginner\nBeginner Manman Sleepover\nBeginning\nBelly Dance\nBelly Shot\nBelmuda Already Sozoku\nBen\nBermuda\nBermuda Mousouzoku	Bermuda Delusional Tribe|Bermuda Mousouzoku\nBermuda Mousou Tribe\nBest\nBest Ever\nBest Of All\nBest Offer\nBi\nBibian\nBibid\nBig chestnut\nBig Mocal\nBig Mokal\nBigmorkal	Big Morkal|Bigmorkal\nBig Pennis\nBIG Sale\nBIG Sale Part 2\nBig The Nikumichi Mousozoku\nBig Vibrator\nBig Vocal\nBijin Majo\nBimbo\nbinaural\nBishonen Publishing Company\nBishounen Shuppansha\nBishri\nBizarre\nBlack Bob Hair\nBlack Dog Daydreamers\nBlack Dog Mousozoku	Black Dog Delusional Tribe|Black Dog Mousouzoku|Black Dog Mousozoku\nBlack hair\nBlack Hair Twin Tails\nBlack Male Actor\nBlack Man\nBlack Marathon\nBlack Penis\nBlack people\nBlack Performer\nBlack Ship	Black Ship|Black Ships\nBlack Stockings\nBlackblack\nBleached Spots\nBlindfold\nBlond\nblond hair\nBlonde Amateur\nBloomers\nBlow Mono\nBlowjob without\nBlu ray	Blu ray|Blu-ray\nBlue Sky\nblush girl	Blushing Girl|Blushing Girls|blush girl\nBo Bo\nBob\nBody Education Clothes\nBody Piercing\nBodycon\nBoeing\nBoing\nBoinna Kimito\nBombom Cherry Mousouzoku\nBon Kyun	Bon Kyun|Bon Kyun Bon\nBonbon\nBonbonchieri Mousou Zoku\nBonita Daydream Tribe\nBonita Mousouzoku	Bonita Delusion Group|Bonita Delusional Tribe|Bonita Mousouzoku\nBonito Bussan Mousouzoku\nBonnougumi Mousozoku\nBonus Footage Exclusive To Mgs Included\nBonus Images Included\nBonus Included\nBoobs Gold\nBook Naka\nBoots\nBoston Club\nBotan\nBotepai\nBowlegged\nBoy\nBoyfriend\nboyish\nBrain Trust Company\nBraless\nBravo\nBrazzers\nBreast Gold\nBreast Love Habit\nBreast Massage\nBreast Sex\nBreasts Are Super Golden\nBristle	Bristle|bristles\nBrit\nBritt\nBroccoli Mousouzoku	Broccoli Delusional Tribe|Broccoli Mousouzoku\nBrolle\nBronze\nBrouil\nBrown Hair\nBrunette\nBrush down\nBrutal\nBrutality\nBubble Bath\nBuddha\nBuffet\nBukatsudou\nBullitt\nBumpy Heart\nBunk Emmanuelle\nBuoy And Earl Produce\nBuri Rian To Buri Lianto Jiz\nBuriri Anto Brilliant Jizz\nBuritto\nBurokkori Mousou Zoku\nBus Tour Guide\nBusiness\nBusiness Clothing\nBusiness suit\nButton\nBy Idol\nC Cup\nC Format\nC0930\nCa\nCabaret girls and prostitutes\nCall Your Senior\nCam Coom Gush\nCamouflage\nCampaign Girl\nCampus Story\nCandle Drippings\nCandy\nCantama Cleaning Staff\nCar Love\nCARIB\nCaribbeancom	Caribbean Com|Caribbeancom\nCaribbeancompr\nCarrots\nCat Ears / Animal Type\nCat Eyes\nCatch\nCatcheye\nCatchi\nCategory	Categories|Category\nCatwalk\nCatwoman\nCaucasian\nCaucasian Actress\nCeleb\nCeleb No Tomo\nCenter Village\nCentral Origin\nCh\nch*ldhoodFriend\nch*ldminder\nChanger\nChaos\nCharacter\nChc Studio\nChen Feilong\nCheon Man\nCherries\nCherrys Rebo	Cherries Rebo|Cherrys Rebo\nCherry Boy\nCherry Revolution Daydream Tribe\nCherrys Revo\nChest\nChichi To Haha Emmaniel\nChick\nChickenpod Mousouzoku\nChief\nChijo\nChijo Heaven\nChijo Hebun\nChikichikiba Gu Mousozoku\nChikichikijuri Mousouzoku\nChikitiki Jury Mousouzoku\nChildcare Intern\nChildcare Worker\nChildhood\nChildhood Frien\nChildish Face\nChina\nchina av\nChina Porn\nChinese AV\nChinese Dress\nChinese Porn\nChinese Sub\nChinese Subtitle\nChinese Uncensored\nChinguri-Gaeshi\nChinmake Joyuu Mousozoku\nChiromon Mousouzoku\nChiropractor\nChitty Chitty Burger Delusion Group\nChizuchan\nChn Sub\nChobitch\nChoo Chu Girl\nChou Hayashidou\nChovi\nChovic\nChua Phan Loai\nChuchugirl	Chuchu Girl|Chuchugirl\nCinema Unit Gas\nCinemagic\nCl\nClass\nClassic\ncleaning blowjob\nCleaning fellatio\nCleaning Pussy\nCleanliness\nCleavage\nClerk\nClimax\nClinic\nClinic / Laboratory\nClitoral Suction\nClivibe\nClose Range\nClose-up Of A Specific Area\nClose-Up Of The Joint\nClose-up photography\nClothed Play\nClothes\nClothing\nClothing Fetish\nCloudy Juice\nClown\nClub\nClub Activity Manager	Club Activities / Manager|Club Activities&Manager|Club Activities/managers|Club Activity Manager\nClub Hostess & Sex Worker\nClub Manager\nCmp\nCo\nCollaborative Work\nCollapsed\nCollar\nCollect\nCollection\nCollection Of Stories\nCollege Girl	College Girl|College Girls\nCom\nComa\nCome And Go\nComedy\nComes With Bonus Footage Only For Mgs\nCommencement\nCommon Sense\nCompilation\nComplete Amateur Lol\nComplete appearance\nCompletely original\nCompletely Visible\nCon\nCon Man\nConception\nConfession Experience\nConfessional\nConfuse\nCongratulations!\nConsecutive Coat\nConstraints\nConstriction\nContinuous Lie\nContribution\nconvulsions\nCool Beauty\nCool Type\nCoprophagy\nCore\nCosmos Eizo\nCosmos Film	Cosmos Film|Cosmos Video\nCosmos Images\nCosplay (dressing In Costume\nCosplay Flashy and sexy. 7722\nCosplay Hill 69\nCosplay Slope 69\nCosplayzaka69\nCospuri\nCostume\nCountryside\nCouple Swapping\nCovered In Semen\nCow Calf\nCowgirl position\nCrack	Crack|Cracked\nCram School Instructor\nCram school teacher\nCrane\nCrazy Walker\nCream Pai\nCritical Torture\nCross\nCrossdresser	Cross Dresser|Crossdresser\nCruel\nCrystal Eizo\nCrystal Eizou\nCrystal Footage\nCrystal Image	Crystal Image|Crystal Images\nCrystal Online Studio Jav\nCrystal Picture\nCrystal Video\nCSK Campaign\nCuc\nCuck\nCucumber\nCum Inside While Clothed\nCurls\nCurrent Trends\nCustoms\nCute Face\nCute Little Boy\nCute Voice\nCyber Rasputin\nCzech Republic\nDoc	D O C|Doc\nD***k Girl\nDaddys Private Photos\nDads Photo Shoot\nDads Private Photo Shoot\nDads Private Shoot\nDahlia\nDahuria\nDaihatsu Hat / Ntr\nDaiichi\nDama Chan\nDancing Wife\nDandelion Mousouzoku	Dandelion Delusional Tribe|Dandelion Mousouzoku\nDandelions Daydream Family\nDandy\nDandy Cosmos\nDark\nDark Record	Dark Record|Dark Records\nDark Style\nDarkened\nDarkness\nDas!	Das!|Das!!\nDash\nDashhhhhhhhhhhhhhhh\nDasu\nDating\nDaydreamers\nDcollection	Dcollection|D☆Collection\nDe m\nDeai Ishuu Mousouzoku\ndebt\nDebuts Debut videos. 5208\nDecatin\nDecensored\nDeep	Deep|deeps\nDeep Mousozoku	Deep Delusional Tribe|Deep Mousozoku\nDeep\'S\nDefecation\nDefinitive Edition\nDejitarudori Mu\nDekoboko Haato\nDeldel\nDeleted\ndelicate\nDelivery only\nDelivery-Only Amateur\nDemon\nDemon squid\nDenno Rasputin\nDennou Rasputin\nDense\nDental Assistant\nDepartment Store\nDeparture\nDeputy Life\nDeputy Prime Minister\nDeriheru\nDetention\nDevelopment\nDevil\nDialect\nDiego\nDigest\nDigimo\nDigital Arc\nDigital Ark\nDigital Dream\nDigital Modelling\nDigital Mosa\ndirector	Directors|director\nDirt Edo\nDirty\nDirty Factory\nDisorder\nDispatch To Shito Com\nDistribution only\nDisturbing Tribe Delusional Tribe\nDiva Mousou Zoku Inta Nashonaru\nDiva Mousozoku	Diva Mousouzoku|Diva Mousozoku\nDivine Episode\nDiving\nDiy\nDmm\nDmm Distribution Co., Ltd.\nDmm Division\nDMM Exclusive\nDmm Independent\nDmm Single\nDom	Do M|Dom\nDobadoba Daisakusen Hero\nDock\nDocument De Hamehame	Document De Hamehame|Documents De Hamehame\nDocument De Hamehame Cum\nDocument Of Hamehame\nDocument Studio\nDocument Tv\nDocumentary Tv\nDocumente Tv\nDocumentv\nDog Daydreamers\nDog Delusional Tribe	Dog Delusional Tribe|dog/delusion\nDogma\nDokusen Shirouto\nDokyumen Tv\nDokyumento De Hamehame\nDokyuuun\nDoll Class\nDoll Face\nDolphin Kick\nDomination\nDopyu Ch\nDorobouneko Emanuel\nDouble Fellatio\nDouble Peace Sign\nDouble-Hole Insertion\nDoujin\nDoujin Av\nDoujin Av Club Mousozoku	Doujin Av Club Mousouzoku|Doujin Av Club Mousozoku\nDoujin Av Kurabu Mousozoku\nDoujin Distribution\nDoujinshi\nDpi\nDrag\nDream Stage\nDream Ticket\nDrink Saliva\nDrink Urine	Drink Urine|Drinking Urine\nDrinking Accumulated\nDrinking Party/Mixer\nDrugs and aphrodisiacs\nDrunk\nDrunkenly\nDurability\nDuring life\nDutch Wife\nDvd Tashiki\nDVD Tashiro\nDvd Torrent\nDx\nDx Emmanuelle\nDynamite Body\nE 2Dive\nE Amateur Dx\nE Body	E Body|E-Body\nE Body Studio Jav\ne cup\nE Dora	E Dora|E-dora!\nE Hitodzuma Dx\nEmarried Woman Dx	E Married Woman Dx|Emarried Woman Dx|E★Married woman Dx\nE Nampa Dx	E Nampa Dx|E★Nampa Dx\nE Nanpa Dx\nE Net Frontier	E Net Frontier|e-net frontier\nEarth Diver\nEast Lahaina\nEasy To Grasp\nEat Shit\nEbisusan Mousouzoku	Ebisu San Delusional Tribe|Ebisu San Mousouzoku|Ebisusan Mousou Zoku|Ebisusan Mousouzoku\nEchi Support\nEchitero\nEdge\nEdo	Edo|Edo Edo\nEducation\nEdx\nEgg On Rice\nEh Body\nEiten	Ei Ten|Eiten\nEichi Esu Eizou\nTeen	Eighteen years old|Teen (18+)|Teen\nEizo Cosmos\nEizo Crystal\nEizo Momotaro\nEizo Takara\nEjaculate twice\nEjaculation On The Stomach\nEjection\nEkiben (Train Station Bento Box)\nElderly\nElectric M\nElectric Machine\nElectric Massag\nElectric Massager Masturbation\nElegance\nElegant\nElevator\nEmanieru\nEmanuel	Emanuel|Emmanuelle\nEmbarrassment\nEmblem\nEmmaniel\nEmmanuel\nEmmanuelle 40% Off Sale\nEmmanuelle Serre\nEmployee/Coworker\nEmu Girl Lab\nEmumusume Lab	Emu Musume Lab|Emumusume Lab\nEmulsion\nEmulsion Oil\nEnburemu\nEng Sub\nEnglish Sub\nEnglish Subtitle\nEnjuku Emmanuelle\nEnpera Mousou Zoku\nEnter Net\nEntertainment\nEntrance\nEpickup Dx\nEpos\nEquipped With Both\nEr\nErect Nipples\nErection\nErika-Chan\nErodaruma Emaniel	Ero Daruma Emaniel|Erodaruma Emaniel\nErodaruma Emmanuelle\nErogenous Zones\nEros\nErosugi\nErotic	Erotic|Erotic videos\nErotic Ass\nErotic Clothes\nErotic clothing\nErotic Daruma Emmanuel\nErotic Photo\nErotic Thailand\nErotic Time\nErotic Voice\nErotica\nErovi\nEsp. As A Manga Character\nEsthetic	Esthetic|Esthetics\nEsthetician\nEtc.)\nEtc.) Ejaculation\nEternary Yong Hermit Emmanuel\nEtiquette\nEurope\nEurope And America\nEuropeans\nEvent Con\nEvil Drama\nEvis Soft\nExactly Like\nExcavation\nExcellent Looks\nExcellent Sensitivity\nExcite\nExclusive\nExclusive Amateur\nExclusive release\nExclusive Streaming\nExhibition\nExperience\nExperience Conf\nExperimental Plain White\nExpose\nexposed face\nExtreme\nExtreme Storm Surge\nExtremely Charming\nExtremely Narrow Vagina\nExtremely Rare\nEye Energy\nEye Mask\nEyes\nEyes-Roll-Back\nEyes-Roll-Back, Fainting\nF A	F A|F＆A\nF Factory Mousouzoku\nFa\nFa Pro\nFa Pro Platinum\nFace\nFace Apology\nFace Ride\nFace Riding\nFace Shot\nFace-faced\nFacial Expression\nFaction\nFaculty Of Letters\nFainting\nFair Yee\nFair-skinned\nFair-Skinned Beauty\nFairway	Fairway|Fair＆Way\nFalaeno\nFaleno\nFaleno Tube\nFall BIG Sale\nFamous Actress\nFan Appreciatio\nFan Appreciation And Visit	Fan Appreciation And Visit|Fan appreciation/visit\nFan Appreciation/ Home Visit\nFANZA Exclusive\nFANZA Exclusive Distribution\nFanza Limited\nFarm To Table Deluxe\nFart\nFarting Love\nFat Girl\nFathers Personal Shot\nFavemode	Fave Mode|Favemode\nFavorite Girl\nFavorite Girl Group\nFc2 Is A Liar And A Scammer.\nFC2 PPV	FC2 PPV|FC2PPV\nFc2 Uncensored/Censored\nFe Chika\nFear\nFeast Of Meat\nFeathers Delusional Group	Feathers Delusional Group|Feathers Delusional Tribe\nFeches\nFechi Me\nFechimu Entertainment\nFechirando\nFemale\nFemale Anchor\nFemale announcer\nFemale College\nFemale Disguise\nFemale Dominance Can Be Reversed.\nfemale ejaculation\nFemale Employee\nFemale Investi\nFemale Investig\nFemale Kiss\nFemale Main Angle\nFemale Male\nFemale Mercenary\nFemale Pervert\nFemale Porn Star\nFemale Same-sex Love\nFemale Same-sex Relationship\nFemale Soldier\nFemale Superior\nFemale Top\nFemdom Slave\nFeminine\nFeramono\nFerramono\nFertilization\nFestival\nFetched\nFetish Box Already Peeking\nFetish Box Mousouzoku	Fetish Box Mousou Zoku|Fetish Box Mousouzoku\nFetish Box Moustian Tribe\nFetish Eyes\nFetish Woman\nFifth Dimension\nFifty\nFifty Something\nFight	Fight|Fighting\nFill Your Crotch 40% Off Sale\nFine Pictures\nFinger Insertion\nFinger Man\nFirework\nFiring\nfirst creampie\nFirst experience\nfirst name\nFirst Name Photo\nFirst Person Name\nFirst Person Photography\nFirst shot\nFirst Shot Of Shiroto Manman\nFirststar	First Star|Firststar\nFirst Work\nFirst-person Perspective\nFirst-time Photograph\nFitch\nFitness\nFixed Point\nFlavory\nFlesh Gordon Mousouzoku\nFlesh Sensation\nFlexible body\nFlight Attendant\nFlood Class\nFlower	Flower|Flowers\nFlower Blister\nFlower Honey	Flower Honey|Flowers And Honey\nFlower Nymphomaniac\nFlowers And Nectar\nFluffy Emmanuelle\nFluffy Mature Woman Emanuel\nFns 263\nFoot Crossing\nFootball\nFor distribution only\nFor streaming only\nFor Vr Only\nForbidden\nForced Blowjob\nForceful Insertion\nForeign Actress\nForeign Imports\nForeign Object Insertion\nForeign Object Penetration\nForeigner\nFormer Actor\nFormer Athlete\nFormer Athlete Hopeful\nFormer Idol	Former Idol|Former Underground Idol\nForties\nForty years old\nFour Dimension Emmanuelle\nFox Dance\nFr Produce\nFreedom\nFreeter\nFreja Hero\nFrenzy\nFresh And Innocent\nFresh Gordon Daydream Tribe\nFresh Gordon Delusional Tribe\nFreshly Picked\nFriend\nFriend Of A Celebrity\nfriends with benefits\nFrilly\nFrom A Blowjob Perspective\nFs Knightsvisual	Fs Knightsvisual|Fs.knightsvisual\nFuck Photo Rinet Work Second Edition\nSex	Fucking|Intercourse|Sex\nFuji Mr Ms\nFujinsha Emmanuelle	Fujin Sha Emmanuelle|Fujinsha Emmanuelle\nFujisan\nFukkura\nFukuoka\nFull Body Fishnet Tights\nFull HD (fhd)\nFull high definition (fhd)\nFULL TAG LIST\nFully Clothed\nFuncity Mousozoku	Fun City Mousouzoku|Funcity Delusion Tribe|Funcity Mousouzoku|Funcity Mousozoku\nFuncity\nFutabasha\nFuton\nFuture Okazu Lab\nFuwatoro Jukujo Emanuel\nG Area	G Area|G-Area\nG*******g\nG-Spot\nGab\nGab Amateur Squirrel Section\nGachinko\nGag\nGain Corporation\nGaldqn Mousozoku\nGallery\nGallop\nGang Rape\nGangban\nGansha\nGap\nGarcon\nGarden\nGarlic\nGasping And Scattering\nGathering\nGay Homo\nGeinko Pore Shon\nGekkan Kanojo\nGeneisha\nGeneki\nGenital Close-Up\nGenius\nGenre\nGentle Demeanor\nGentleman Mousouzoku	Gentle Man Mousouzoku|Gentleman Mousouzoku\nGesyami\nGet Bonbon Mousozoku\nGet Her Pregnant\nGets	Gets|Gets!!\nGettsu\nGetz\nGetz Bonbon Delusional Group\nGiga\nGiga De Rain\nGiga De Rain Mk Ii Delusional Group\nGiga De Rain Penimax\nGiga De Rain Sp Delusional Group\nGiga De Rein Assemble\nGiga De Rein Mk Ii Mousouzoku\nGiga De Rein Sp Mousouzoku\nGiga Drain\nGigolo	Gigolo|Gigolo Gigolo\nGigolo Jigoro\nGirimoza\nGirl\nGirl Guide\nGirlfriend\nGirls Ch	Girls Ch|Girl’s Ch\nGladz Corporation\nGlamour\nGlatt Corporation\nGlatz Corporation\nGlay\'Z\nGlobal Media Annex\nGlobal Media Entertainment\nGlory Quest\nGlory Quest 40% Off Sale\nGlory Quest Studio Jav\nGo Go Zu\nGo Gos	Go Gos|The Go Gos\nGod milk\nGod Of Sex\nGodly Body\nGodly Style\nGogos\nGogos Black Mousouzoku\nGogozu Black Mousouzoku\nGoing Crazy With Pleasure\nGoing Out\nGojigen\nGoldbugs Mousozoku	Gold Bug Mousouzoku|Goldbugs Mousozoku\nGold Mousozoku	Gold Mousouzoku|Gold Mousozoku\nGold Ratio\nGolden Shower\nGolden Thailand\nGolden Time\nGood Manners\nGood Mood\nGood Personality\nGood To Be Enthusiastic\nGoonies	Goonies|The Goonies\nGoro Tameike\nGos	Gos|go go\'s\nGotanda Mongoose\nGoth\nGowin X\nGrace\nGraffiti\nGraffiti Japan\nGrand Vacances\nGrandfather\nGrandma\nGrandmother\nGrandpa\nGraphic\nGraphic Violence\nGrasso\nGrasso S Digital\nGratz Corporation\nGravision\ngravure\nGravure Idol\nGravure Model\nGreat Flood\nGreat style\nGreys\nGrimosa\nGrinding\nGroman\nGroping\nGrossac\nGroup	Group|Video Groups\nGroup Bukkake\nGuild\nGulp\nGun-Attached\nGuppi Mousouzoku	Guppi Delusion Group|Guppi Mousouzoku\nGuppi Emanuel\nGuppy Mousouzoku\nGurafiteijapan\nGurin Appuru	Guri N Appuru|Gurin Appuru\nGyarupoyo\nGym Clothes\nGym clothes / bloomers\nGym Suit\nGym Trainer\nGym Wear / Bloomers\nGymnastics Uniform/bloomers\nGyno Exam\nh cup\nH.m.pdorama	H M P Dorama|H.m.p Dorama|H.m.pdorama\nH M P Drama\nH One	H One|H-One\nH*******m\nH.M.P\nH0930\nH4610\nHabx\nHaikara Mousouzoku\nHair\nHair / Public Hair\nHair Salon\nHair Salons And Massage Parlors\nHairless\nHairlessness\nHairy\nHairy Ants\nHaisetsu Kozou\nHajime Kikaku\nHajime Planning\nHalentino\nHalentino Mousouzoku	Halentino Delusion Tribe|Halentino Mousouzoku\nhalf\nHalf Chan	Half Chan|Half-chan\nHalf Outside, Half Inside\nHall Of Famer\nHalloween\nHame Chan	Hame Chan|Hame-chan.\nHamechan Gold Mousozoku	Hame Chan Gold Delusion Tribe|Hamechan Gold Mousozoku\nHamedori Network 2Nd\nHamedori Network Second Edition\nHamedori Network Seconds\nHamemakuru\nHametori Network Second Edition\nHamidori Network Second Edition\nHana To Mitsu\nhand man\nHand Massage\nHand-striped Spear\nHandjob and Blowjob\nHandjob Ejaculation\nHands In\nHarassment\nHarasumento\nHard Sex\nHarentino Mousouzoku\nHarlem\nHatsuura\nHawaii\nHayabusa\nHaydoga\nHazuki Mion\nHd	Hd|Jav Hd\nHDTV\nHealing\nHealth Care\nHealth Soap\nHeaven Tv\nHeavenly Maiden X\nHeavenly Tits\nHeisei\nHell Road\nHenry Tsukamoto\nHentai\nHentai Gentlemens Club\nHentai Shinshi Club\nHentai Shinshi Kurabu\nHermaphrodite\nHero\nHeydouga\nHEYZO\nHgg\nHhh\nHi-Def\nHi-vision\nHibino	Hibi No|Hibino\nHibino Studio Jav\nHidden Side\nHigh\nHigh Collar Delusional Tribe\nHigh Color Delusional Tribe\nHigh Definition (Hd)\nHigh Grade\nHigh Heel	High Heel|High Heels\nHigh Quality\nHigh Quality VR\nhigh resolution\nHigh Sensitivity\nHigh Socks\nHigh Vision\nHigh-Class\nHigh-Class Beauties\nHigh-Definition Bonus\nHigh-Speed Cowgirl Position\nHighway Star\nHiku Studio\nHime Style	Hime Style|Hime.style\nHimegoto\nHimemix Joy Mousouzoku	Himemix Joy Delusional Tribe|Himemix Joy Mousouzoku\nHip Line\nHistorical Drama\nHit On Boys\nHit On Girls\nHitodzuma Hanazono Gekijou\nHitodzuma San\nHitozuma\nHitozuma Engokai\nHitting Spear\nHiyoko\nHm Rash\nHmjm\nHmm A\nHmn Dynamite Mousozoku\nHmn Works\nHms Rks\nHome Visit\nHomemade\nHomeroom Mousou Tribe	Homeroom Daydream Tribe|Homeroom Mousou Tribe\nHomeroom Homeroom Mousozoku\nHomosexual\nHonnaka	Hon Naka|Honnaka\nHoney\nhood Friend\nHook Group And Fun Friends Daydreamers\nHorse Race\nHorse Riding\nHosoda\nHospitality Industry\nHostess / Sex Worker\nHostesses and prostitutes	Hostess/prostitute|Hostesses and prostitutes\nHot Entertainment\nHot Sp\nHot Spr\nHotehel\nHotel Owner\nHouse\nHsoda\nHubx\nHug\nHuge Bu\nHuge Co\nHuh\nHuman Monster\nHuman Works\nHumble Video\nHumiliating Eroticism\nHumiliation Play\nHunter\nHunter Hhh Group\nhunts	Hunting|hunts\nHyoko\nHypertrophy\nHypnosis Institute Annex\nHypnotic Brainwashing\nHysteroscope\ni cup\nI Dont Know\nI Dont Wear Pants.\nIenergy	I Energy|Ie Nergy|Ienergy\nI Got Pregnant\nI Like Fellatio\nI Works\nI.B.Works	I.B.Works|I.b. Works\nIceman	Ice Man|Iceman\nIdea Pocket\nIdea Pocket Studio\nIdol Artist\nIdol Face\nIdol Manager\nIdol Trainees\nIgnoring\nIkase Amateur\nIkikake\nIkimakuru\nIllicit\nIllustrator\nIm Sorry\nImagine\nImmediate\nImmediate Oral Intercourse\nImmediate Oral Sex\nImmediate Saddle\nImmediate sex\nImmediately Cum\nImmediately fuck\nImmediately Saddle\nImmorality\nImpact\nImplantation\nImpregnate\nImprisonment\nIn Broad Daylight\nIn Love\nIn The Book\nIn This Book\nIn-House\nIncest Onii-chan? 7503\nIncident\nIndecent Language\nIndie\nIndividual\nIndividual photography\nIndividual shooting\nInet Frontier\nInfidelity\nIngo\nInitium\nInk\nInner Clothing\nInnocence\nInnocent (Beginner) Type\nInnocent And Carefree\nInnocent Hero\nInserted Foreign Object\nInsertion\nInside the car\nInsta\nInsta Girl\nInstagram\nInstant Pants\nInstant sex\nIntecinc	Intec Inc|Intecinc\nInterracial\nIntestinal Irrigation\nIntravaginal (anal\nIntroduction Video\nIntroduction Video Piece\nIntroductory Planning\nInu Mousozoku\nInverted Nipples\nIon\nIon Mousouzoku\nIppatsuonegai Mousozoku\nIrama\nIramachio\nIraq\nIron Plate\nIrrumatio\nIruka Emmanuel\nish face\nIsojin\nIt\'S Thursday! Everyone Gather Up!!\nIts Hard To Be A Mature Woman\nIts Pretty Clean\nIts Thursday Eh Huh Huh Gather Up\nIts Thursday Everyone Gather\nIts Thursday Everyone Gather Around\nIts Thursday Everyones Here\nIts Tough Being A Mature Woman\nJ Cup\nJ Model\nJackson\njam	Jams|jam\nJamusu\nJanes\nJanesu\nJapanese\nJapanese Clothes / Yukata	Japanese Clothes / Yukata|Japanese clothes/Yukata\nJapanese clothing and yukata	Japanese clothing and yukata|Japanese Clothing/Yukata\nJapanhdv\nJavGiga\nJavhd Today\nJavMost\nJavPlayer Decensored\nJd Hamehame\nJet Eizo\nJet Eizou\nJet Footage\nJet Video\nJET Video 40% Off Sale\nJET映像他30％OFF\nJewel\nJiangshi\nJimmys Scandal\nJintera Jinta\nJirashi\nJitsuroku Shuppan\nJoint 40% Off Sale\nJoint Part\nJoint Party\nJu Tsubo Mousou Zoku\nJuku Dora Emmanuelle\nJuku No Zou Emanieru\nJuku Onna Japan Emmanuelle\nJuku Onna Juku Emmanuelle\nJukujo Bank Emmanuel\nJukujo Bank Emmanuelle\nJukujo Daigaku Jukujo Manji\nJukujo Gahosha\nJukujo Gahousha\nJukujo Ha Tsurai Yo\nJukujo Honpo Emmanuelle\nJukujo Japan\nJukujo Labo\nJukujo Private Emmanuel\nJukujojuku Emmanuelle\nJump	Jump|Jumping\nJump Beyond\nJump Bjorn\nJunkan\nK Tribe\nKcup	K-Cup|Kcup\nKm Produce	K.M.Produce|Km Produce\nKabukicho\nKaccha\nKagekich\nKagoshima\nKaguyahime Pt Mousouzoku	Kaguya Hime Pt Mousozoku|Kaguyahime Pt Mousouzoku\nKaguyahime Ml Works\nKahanshin Tigers Already Sozoku\nKahanshin Tigers Fetika\nKahanshin Tigers Mousozoku\nKaiware\nKakuiro Role\nKakujitsu\nKakuro Performance\nKalimantan\nKamakamu Pyu\nKamata Eizou\nKamikai\nKamu Kamu Pyu\nKamukamu Pyu\nKan Ran Mono\nKanbi\nKansai Dialect\nKaoruzuki Project\nKaren\nKarimantan\nKarma\nKaruma\nKatchiey\nKatsuo Bussan Mousouzoku\nKatsuo Butsusan Mousouzoku\nKawaii\nKawaii Studio Jav\nKazuiro Performance\nKe Toraibu\nKechala Pachala Mousouzoku\nKechara Pachara Delusional Tribe\nKeimoekou Mousouzoku\nKensha No Shokutaku Mousozoku\nKera Koubou\nKeu\nKfir\nKi Planning\nKichikkusu Mousou Zoku\nKichiku\nKichu\nKikaku Uchu\nKimi O Tabetai Mousozoku\nKimono and yukata	Kimono / Yukata|Kimono and yukata\nKimono&Mourning\nKimono/Mourning Clothes\nKIN8\nKin8Tengoku\nKindan No Kajitsu Mousozoku\nKinema Theatre\nKinema Za\nKing Chan\nKing Summit Enterprises\nKinmokusei\nKira Kira	Kira Kira|Kira*Kira\nKiray\nKireina_Onesan\nKiss Of Same-Sex Love\nKita Ikebukuro Voyeur Club\nKitix Mousouzoku\nKitixx Mousouzoku\nKlein\nKmpvr Aya\nKnee-High Socks\nKnip\nKo Japan\nKoala Vr\nKoara Vr\nKobayashi Kogyo\nKobayashi Kougyou\nKobayashi Saburou Kikaku\nKobunsha\nKogal\nKoguma Mou\nKoguma Mousouzoku\nKomyo\nKorezo Shiroto\nKos Deluxe\nKosei Ha Directors\nKosu Paco Hame Dori Uncle\nKosumosu Eizou\nKosupa Saikyoo\nKou Kirameki\nKounai Hassha\nKoyacho\nKs Works\nKsb\nKsb Kikaku\nKsb Kikaku Emmanuelle\nKsb Planning Emmanuel\nKsb Planning Emmanuelle	Ksb Planning Emmanuelle|Ksb Planning/Emanuel\nKt Factory\nKuikomi\nKuki\nKuniyoshi Mousouzoku\nKunka\nKupaa\nKurofune\nKutribe\nKuzubu Kikaku Emmanuelle\nKyacchi\nKyandei\nKyatchi\nKyoshi\nL** / Childlike Look\nL**i\nLa Porno Daydreamers\nLabia\nLabia Minora\nLabo\nLabyrinth / Small\nLabyrinth Sanwa Soft\nLabyrinth Sunsoft\nLadyhunter	Ladyhunter|lady hunter\nLaforet Girl\nLahaina Tokai\nLama\nLama Cos Mousouzoku\nLandlady&Hostess	Landlady / Hostess|Landlady&Hostess\nLandmine\nLarge Amount Of Semen\nLarge Areola\nLast Time\nLateral Position\nLatex\nLaunch\nlayer\nLeader\nLeak\nLeaning Back\nLecturer\nLeeks\nLegend\nLeisurely Mrs Emmanuelle\nLeo\nLesbian Play\nLesle\nLesre\nLets Go\nLewd And Hard-core	Lewd / Hardcore|Lewd And Hard-core|Lewd/Hardcore\nLewd Habit\nLewd Nasty Lady\nLewd/Hard\nLewdness\nLez Re\nLicking\nLife Insurance\nLife Insurance Lady\nLight Night Butterfly\nLight Skin\nLimited Quantity\nLimited Time\nLimited time sale\nLimited To Dmm Distribution\nLimited To One Per Customer.\nLimitless Reality\nLine Communications\nLittle Experience\nLive	Live|Live Filming\nLive Idol\nLive Stream\nLively\nLiving With Parents\nLizard\nLocal close-up\nLocal Idols\nLocal Special Photo\nLocal Up\nLong\nLong hair\nLong Legs\nLooking For A Boyfriend\nLooks Like A Celebrity\nLori\nLost Clothes\nLost People In Line\nLotion Play\nLotus\nLounge\nLounge Girl\nLove Affair\nLove Ando Shikoshiko\nLove For Breasts\nLove Girlfriend\nLove Habit\nLove Mako Mousozoku	Love Ma Ko Mousouzoku|Love Mako Mousozoku|Love Ma * Ko / Mousouzoku\nLove Pssy Daydream Tribe\nLove Rabbits\nLovely Breast Habit\nLover\nLovey-Dovey\nLow Cost Movies\nLow Quality\nLower Body Tigers Delusion Clan\nLower Body Tigers Mousouzoku	Lower Body Tigers Delusional Group|Lower Body Tigers Delusional Tribe|Lower Body Tigers Mousouzoku\nLTX\nLucky Bag\nLucys\nLucys Km Produce\nLuna Shunkosha\nLuna Shunkousha\nLunatics\nLuxury Tv\nLycopene Delusional\nLying Seller\nM Female\nM Girls\' Lab\nM Male\nM Man Paradise\nM Men Paradise\nM O Paradise\nM Woman\nM\'S Video Group\nM-jo\nM-Shaped Leg Spread\nM-type Guy\nM_Yes\nMa\nMa Re Inta Nashonaru\nMacho Man\nMad\nMadoka Ikki\nMadonna	Madonna|Madonna Madonna\nMadonna Studio Jav\nMagic\nMagic Mirror Hard Boiled\nMagical Girl\nMagnolia\nMaguro Bussan\nMaguro Products\nMahjong\nMaiwaifu	Mai Waifu|Maiwaifu\nMai Waifu Mousou Zoku\nMai Wife\nMain Viewing Angle\nMake\nMako Bank\nMako Ginkou\nMale And Female Sex\nMale Ejaculation\nMale Virgin\nMaltreat\nMaman Land\nMan Fart\nMan Juice\nMan Repeating\nMangrigaeshi\nManguri / Piledriver Position\nMania Zero\nManiac Mercury\nManiaq Mousozoku	Maniaq Delusional Tribe|Maniaq Mousozoku\nManmanland	Manman Land|Manmanland\nmanners and customs\nMany P\nMany Stories\nMarc Dorcel\nMare Rare Mousouzoku\nMarey International\nMarigold\nMarion\nMarlomedia	Marlo Media|Marlomedia\nMarriage\nMarried Utsusemibashi\nMarried Woman Dex\nMarried Woman Hanazono Theater\nMarried Woman Kill\nMarried Woman Killing\nMarried Woman Slashing\nMarried Womans Flower Garden Theater\nMarrion\nMarrying For Business\nMarshmallow Body\nMartial Arts\nMaruka Ano Mousozoku	Maruka Ano Mousozoku|Marukaano Mousouzoku\nMarukaas\nMarukusu Kyoudai\nMarx\nMarygold	Mary Gold|Marygold\nMasculine Woman\nMasochist Man\nMasquerade\nMassa Gogo Mousouzoku\nMassage & Reflexology	Massage & Reflexology|Massage and Reflexology\nMassage And Refreshment	Massage And Refreshment|Massage/Refreshment\nMassage Device\nMassage girl\nMassage Parlor\nMassage reflex\nMassage Refre\nMassage Stick\nMaster\nMaster Magnum\nMasterbation\nMasterpiece\nMasterpiece Porn\nMasturbate\nMasturbation Expose\nMasturbation Stick\nMatching Tv\nMaterial\nMateriall\nMature Brewery Emmanuelle\nMature Japan Emmanuelle\nMature Woman / Married Woman\nMature Woman College\nMature Woman Honpo Emmanuelle\nMature Woman Japan Emmanuelle	Mature Woman Japan Emmanuelle|Mature Women Japan Emmanuelle\nMature Woman Labo\nMature Woman School Emmanuelle\nMature Woman University Mature Swastika\nMature Womans Colorway\nMature Womans Sex Path\nMax A	Max A|Max-A\nMaxing\nMaxing Studio Jav\nMaza\nMbm\nMbum\nMdma\nMedeiabanku\nMedia Brand	Media Brand|Media Brands\nMedia General Sales Soleil\nMedia Souhan Soleil\nMedia Station	Media Station|Media Stations\nMedical Checkup\nMedium Eyed Black Wife Mens Esthetic\nMedium Hair\nMeeting\nMega Heart	Mega Heart|Mega Hearts\nMegami\nMellowmoon	Mellow Moon|Mellowmoon\nMemoirs Publishing\nMemories\nMenes\nMera\nMercenary\nMerci Beaucoup\nMercury	Mercury|Mercury Mercury\nMercy Beaucoup\nMetapri\nMgstage\nMicaela\nMichaela\nMichiru\nMicro\nMidday Lover\nMil\nmilk	milk|Milking\nMilk And Mohms Emmanuel\nMilk Habit\nMilk Intercourse\nMilky Lotion\nMilky Pudding	Milky Pudding|Milky pudding♪\nMill\nMillion\nMilou\nMilu\nMiman\nMinami Kobo\nMinami Koubou\nMinamibuchi\nMinamo Retirement Campaign\nMini / Petit\nMini series\nMini Skirt Poli\nMini System\nMini-style\nMini-Type\nMinimalist Train\nMinimamu\nminimum\nMinimum Body\nMinion Man\nMiniskirt Policewoman\nMiracle\nMirage\nMirai Future\nMiru\nMirukipurin	Miruki Purin|Mirukipurin\nMirukiipurin Kigou\nMiscaba\nMischief\nMisesu No Sugao Emanuel	Misesu No Sugao Emanuel|Misesu No Sugao Emmanuelle\nMisesu No Sugao Emmanuel\nMismatch Delusional Tribe\nMiss Hippopotamus\nMiss Kyaba / Miss Customs\nMissAV\nMissing\nMissy\nMisuteria Mousouzoku\nMitsugetsu\nMixing\nMizute Clothes\nMko Bank\nMo\nMobsters\nMochi And Mochi Fantasy Tribe\nModel Figure\nModel System\nModel-Level Body\nModern Sexual Trends\nModest\nModesuto\nMoe Type\nMogura Mousozoku\nMokko Mousozoku\nMole\nMom\nMomoco\nMomotaro Eizo\nMomotaro Eizo Publishing\nMomotaro Film Publishing	Momotaro Film Publishing|Momotaro Video Publishing\nMomotarou Eizou Shuppan\nMoney Refund\nMonomer Work\nMonsters\nMonthly Girlfriend\nMoody S	Moody S|Moody\'s\nMoodyz\nMOODYZ Campaign\nMoodyz Studio Jav\nMoon Force\nMoon Force 2Nd\nMoon Force Gal\nMoon Force Love\nMoon Force Wife\nMoon Force Wooohoo\nMore Than 16 Hours Of Footage\nMother Dog\nMother Friend\nMother-in-Law	Mother in|Mother in law|Mother-In-Law\nMothers Entertainment Pictures\nMotion\nMountain\nMountain And Sky	Mountain And Sky|Mountains And Sky\nMountain And Sky Mousou	Mountain And Sky Mousou|Mountains and Sky/Delusion Group\nMousefuck\nMouth Body\nMouth Cumshot\nMr Fuji\nMr Impact\nMr Michiru Studio Jav\nMr Ms Ebisu Mousouzoku\nMr Ms S Side Dish\nMr. Michiru\nMrs Emmanuelle\nMrs S True Face Emmanuelle\nMs. M\nMt\nMu Girls Lab\nMu Michiru\nMu O Paradise\nMuchimucci Mousozoku	Muchimucci Mousouzoku|Muchimucci Mousozoku\nMuchimuchi\nMuchimutchi Mousozoku\nMugenEntertainment	Mugen Entertainment|MugenEntertainment\nMugon\nMugon Mousou Zoku\nMuku\nMullich\nMultip	Multi-P|Multip\nMulti-Person\nMultiparous Women\nmultiple\nMultiple Episodes\nMultiple S\nMultiple St\nMultiply\nMumei Mousouzoku\nMunekyun Kissa	Mune Kyun Kissa|Munekyun Kissa\nMurach	Mura Ch|Murach\nMuracch\nMuramura Mousou Zoku\nMuramura Sougou Byouin Mousozoku\nMurikurieiteibu\nMurray International\nMuscle Industry\nMuscular\nMushroom Mousozoku	Mushroom Delusion Group|Mushroom Mousozoku\nMushrooms Moustrios\nMuteki\nMutual Masturbation\nmuzzle	Muzzles|muzzle\nMy Amateur Second Impact\nMy Amateur Two Second Pact\nMy Amateur Z	My Amateur Z|my amateur-Z-\nMy Amateur Z Second Impact\nMy Breasts Were Massaged.\nMy Element Z Second Impact\nMy Essence Z Secondimpact	My Essence Z Second Impact|My Essence Z Secondimpact\nMy favorite amateur\nMy Favorite Amateur Squirting Girl\nMywife\nN A\nNabutu\nNadeshiko\nNadeshiko Studio Jav\nNaejo\nNagae Style\nNagae Sutairu\nNagae Thailand\nNagaimo (Japanese Yam)\nNagao Style\nNagira\nNail Artist\nNaive\nNakame Black Woman Mens Esthetic\nNakameguro Black Wife Mens Esthetic\nNakashima Kougyou\nNakata Shi\nNaked Actress\nNaked Clothes\nNamagai Mousozoku	Namagai Mousouzoku|Namagai Mousozoku\nNamahame\nNamanama\nNamanama Net	Namanama Net|Namanama.net\nname\nNameless Delusional Tribe\nNampa Japan\nNampa Tv\nNana\nNanba Master\nNanpa Heaven\nNanpa Japan\nNanpatv\nNasty / Hard\nNasty / hard system\nNasty&Hardcore\nNatural Hair\nNatural High\nNatural High Studio Jav\nNatural J-Cup\nNaughty 0930\nNaughty 4610\nNausea\nNavel Piercing\nNeat\nNeat and clean\nNeat system\nNeatness\nNeighbor\nNekojima Co Ltd\nNekusuto\nNet\nNetorare\nNew Japan Av Actress Directory\nNew Member Of Society\nNew Year\'s Eve Sale\nnewcomer\nNewly shot photos\nNext\nNext Group\nNext Group Thanks Festival\nNext Level\nNha Trang\nNice Ass	Nice Ass|nice butt\nNice Drive / Great Style\nNight Escape\nNihonbashi Eizou Ex Emmanuel\nNihonbashi Video Ex Emmanuelle\nNikuatsu Shokudou Mousozoku\nNile\nNile Daydream Tribe\nNile Mousouzoku\nNipple licking\nNipple Play\nNipple Torture\nNipple-Sama\nNirvana\nNishi Shinjuku Massage Honpo\nNishi Shinjuku Massage Honten\nNishi Shinjuku Massage Shop\nNo Mo\nNo moza\nNo Panties\nNo Skins\nNo Skins Marygold\nNo Underwear\nNon\nNon Fiction\nNon Professional\nNon Style\nNon-Nude\nNon-nude Erotica\nNonstandard\nNormal\nNorskins Marigolds\nNorskins Marygold\nNorth Skins\nNorthskins Marygold	North Skins Marygold|Northskins Marygold\nNorthkins\nNose Fuck\nNot Enough\nNot For Sale\nNothing\nNpj\nNtr Net	Ntr Net|Ntr.net\nNugu No Wa Hajidaga Penisu Tatsu\nNuguno Wa Hajidaga Penis Tatsu\nNumber Of Horse Races\nNumber Of Sexual Partners: One\nObedient\nObject Insertion\nObscene Clothing\nObscene Language\nObscene Massage\nObscenity Writing\nOccasion Cubic\nOccasion Cute\nOff Paco\nOffice\nOffice K	Office K|Officek’s\nOffice K S	Office K S|Office K\'S\nOffice Or Occasion\nOfficer\nOffside\nOffside Trap\nOh Lewd Hero	Oh Lewd Hero|Oh, lewd/hero\nOkazu Research Institute\nOkubo Park\nOkubo Yankees\nOld Guys Filming Pofu Cosplay Sex\nOld Guys Filming Pov Cosplay Sex\nOld Lady\nOld Latin\nOld Man\nOld Man Pal\nOld Playmates\nOld Wife	Old Wife|Old Wife And *****\nOld Woman\nolder sister/younger sister\nOlga\nOlga Black\nOlimpus\nOlympus\nOmegazero\nOmochikaeri Mousozoku\nOnasapo\nOne Day Of Shooting\nOne Line\nOne More\nOne Piece\nOne Piece Dress\nOnetime	One Time|Onetime\nOne Wife\nOnes Factory\nOnion Delusional Tribe\nOnly Angles Like That\nOotsuka Furoppi\nOpen Mouth Ejaculation\nOpen Peni World\nOpenipeni World Femboy Mousozoku\nOpenipeni World Mousozoku\nOpera\nOppa\nOppai\nOppai Studio Jav\noral ejaculation\nOral firing\nOral Intercourse\nOral Sex\nOrdinary Girls\nOrdinary Person\nOreno Shirouto Z\nOrigami\nOrigin\nOriginal Coll\nOriginal Collab\nOriginal Collaboration\nOriginal Feeling\nOriginal Work Collaboration\nOrima\nOrstack Soft\nOrstak Pictures\nOrustak Pictures\nOshi Musu\nOsmanthus\nOther Finger\nOther G\nOther Love Affairs\nOther Love Interests\nOther Traits\nOtokokeya\nOtokuyaka\nOtsuka Floppy\nOut Of Print\nOut Of The\nOutdoor Play\nOutdoor Sex\nOutflow\nOutstanding Amateur\nOutstanding sensitivity\nOver 4 Hours\nOverlapping Teeth\nOvernight Stay\nOverthrow\nOyaji No Kosatsu\nOyashoku Company Mousozoku\nOyster Kaiun\nOyster Shipping\np activity\nP Katsuoitan	P Katsuoitan|Pkatsu Oitan\nP Wife\nPacifier Cooking\nPACO\nPaco Chan	Paco Chan|Paco-chan.\nPaco Paco Dan And Friends\nPacopaco Post\nPacopacomama	Pacopacomama|Paco Pacomama\npaisley\npaizuri\nPakokatsu\nPakopako Post\nPakopakodan To Yukaina Nakamatachi\nPalm-Sized\nPanchira\nPandora\nPanties\nPants\nPants Mask\nPaopao\nParadise Television\nParadise Tv\nParanoid (person)\nPartner Exchange\nPast 1\nPatsukin Amateur\nPatzkin Amateur\nPc\nPeace Sinagarafella\nPeach Boy Film\nPeach butt\nPeach Hero\nPeach Taro Image Publishing\nPear\nPeatube\nPee\nPeeing\nPeel\nPeeping	Peeping|Peeping and peeping\nPenipeni World Mousouzoku\nPeony\nPeriscope\nPerone\nPerrone\nPersonal Letter\nPersonal Pet\nPersonal photoshoot	personal photo shoot|Personal photoshoot\nPersonal Work\nPerverted Gentlemens Club\nPeters\nPeters Max\nPetite Body\nPetshop Mousouzoku\nPheromones\nPhysical Education\nPhysical Education Clothes\nPhysical Works\nPi Ta Zu\nPiano Teacher\nPickup Tv	Picking Up Tv|Pickup Tv\nPickup Amateur\nPiece Of Music\nPien\nPikuchin\nPiledriver	Pile Driver|Piledriver\nPile Driving Riding Position\nPink Champagne\nPink Hair\nPink Puncher\nPink Rotor\nPinky Smile\nPissing\nPissing / Leakage\nPistil\nPitiable\nPj\nPlanet Plus\nPlay\nPlea\nPlot\nPlum\nPlush Mousouzoku\nPochari\nPoint-Of-View Camera\nPoison Banquet\nPole Girl\nPool Club Entertainment\nPoop	Poop|Pooping\nPopular Jav\nPopular Person\nPorchio\nPorn Sub\nPorn video\nPornhub\nPornstar\nPortio\nPost	Post|Posts\nPost Fan Club	Post Fan Club|Posts Fan Club\nPost Market Amateur Itte Q\nPostpartum\nPotato\nPpv\nPrecious Beauty\nPregnancy Confirmation\nPremature Ejacu\nPremium\nPremium Jukujo Emanuel\nPremium Mature Woman Emmanuelle\nPremium Milf Emmanuelle	Premium Milf Emmanuelle|Premium MILF/Emanuel\nPrepared To Have My Identity Revealed.\nPresident Ikharu\nPresident Ikuharu\nPressing\nPrestige	Prestige|Prestige Prestige|prestige, prestige\nPrestige 40% Off Sale\nPrestige Premium\nPrestige Studio Jav\nPrestige Up To 40% Off Sale\nPrestige Up To 50% Off Sale\nPrestigeprestige\nPrestigeprestige Premium\npretty\nPretty Boy Publishing\nPretty clean\nPretty Girl\nPretty Tits\nPrimo\nPrincess & Mademoiselle\nPrincess Kaguya Maru Works\nPrincess Kaguya Pt Delusional Tribe\nPrivate Clothes\nPrivate Mousozoku\nPrivate Teacher\nPrivate The Daydreamers\nPrivate Tutor\nPrivate Window\nProboscis\nprodigy\nProduced By Ku Mo\nProfessional Quality\nProfit\nPromiscu\npromiscuous\nProportions\nProstitution\nProud Pussy\npsychedelic puppet	Psychedelic Puppets|psychedelic puppet\nPub Monitoring\nPubic hairless\nPufferfish\nPuffy Nipple\nPunishment\nPuramu\nPure System\nPuresute Ji\nPurity\nPurple Jam\nPussy Bank\nQtaro\nQueen\nQueen 8\nQueen Road\nQuickie\nRabbit Daydreamers\nRabbit Girl\nRabbit Mousou\nRabu Ando Shikoshiko\nRaburabittsu\nRacing Girl\nRadix\nRaguju Tv\nRaidix\nRainbow Hero	Rainbow Hero|rainbow/hero\nRama\nRanmaru	Ran Maru|Ranmaru\nRanko\nRare Daydream Tribe\nRare Delusional\nRarity\nRaw Cumshot\nRaw Dick\nRaw Digging\nRaw insertion\nRaw Saddle\nRaw Vagina\nRaw vaginal cum shot\nRe\nReader Model\nReal Works\nRealistic Version Of The Game\nRebecca\nReception\nRecommendation Musu\nRecommended\nRecord\nRed\nRed Face Girl\nRedcat\nReddo\nRedhot Collection	Redhot Collection|red hot collection\nReeducation\nRefined\nReflecting The Sky\nReiwa Shiroto\nReiwa Shito\nRejuvenation Massage\nRelationship Sex\nReluctance\nReluctant\nRemastered\nRepeat\nReprint\nReproduce\nReserved\nResort Equipment\nReverse\nReverse Cowgirl Position\nReverse naan\nreverse number\nReverse pick-up\nReverse Play\nReverse Sexual Harassment\nReview Bonus\nReview Bonus Required\nRhythmic Gymnastics\nRib\nRibbon	Ribbon|&ribbon\nRice Man\nRich\nRide\nRiding Facesitting\nRikopin Mousozoku\nRingtone\nRio Chan\nRo Tasu\nRocket\nRocket Inc\nRomantic Girlfriend\nRookie\nRopes & Ties\nRotor\nRough\nRound Face\nRoyal\nRoyal Asian\nRoyal Asian Mousozoku	Royal Asian Mousouzoku|Royal Asian Mousozoku\nRoyal Asian Paranoia\nRubbing Paco Pov Uncle\nRuby\nRuby 40% Off Sale\nRuins\nRunatikkusu\nRush\nRushifa Mousou Zoku Burakkure Beru\nRussia\nRussians\nRyo\nRyoso Shuji\nS Class Amateur\nS Cute	S Cute|S-Cute\nS Digital\nS Kyuu Shirouto\nSm Sniper	S M Sniper|Sm Sniper|S&M Sniper\nSpc	S P C|Spc|S.p.c\nS********l\nS******n\nS1 Campaign\nS1 No 1 Style Studio Jav\nS1No.1 style	S1 No.1 Style|S1No.1 style\nSaddle\nSadi Villain\nSadi Virenow\nSadie Vilenow\nSadie Villenau\nSadism\nSadistic\nSadistic Village\nSadistic Village No\nSadistic Village Nou\nSadistic Village Now\nSadivillainau\nSadivirenao\nSadivirenau\nSadness\nSagging Breasts\nSaibunkan Publishing\nSaidobi\nSaikyou H\nSaikyou Zokusei\nSailor Suit\nSailor Uniform\nSailor\'s Suit\nSaimin Kenkyuujo Bekkan\nSaimin Kenkyuusho Bekkan\nSaimin Rash\nSaimin Red\nSakamichi Series\nSale (limited time)\nSale Items\nSalesperson\nSaliva\nSalt Wipe\nSame-sex Love\nSample Video\nSamurai\nSamurai Porn\nSamurai Porno\nSamushingu\nSanchi Chokuso Derakkusu\nSanhe Publishing\nSanji No Okazu\nSanta\nSanwa Publishing\nSanwa Shuppan\nSapanking\nSardines\nSartre Eizou Shuppan\nSasuke\nSauna\nSc\nScho\nSchool\nSchool Play\nSchool Story\nSchool Stuff\nSchool Swimsuit	School Swi|School Swimsuits|Swimming / School Swimwear|Competitive swimming/school swimsuit|Competitive swimming/school swimsuits|Competitive swimming/school swimwear|School Swimsuit|Swimming race / school swimsuit\nSchool Swimming\nSchool Teacher\nSchool Uniform	School Uniforms|School Uniform\nSchool Work	School Work|School Works\nSchool-themed\nSci-Fi\nScience And Engineering\nScience fiction\nScold\nScoop\nScotch\nScum\'s Wish\nSea\nSea Turtle	Sea Turtle|Sea Turtle Sea Turtle\nSebun\nSebuneito\nSecond Round\nSeductive\nSee-Through Costume\nSeed Ke\nSeeding\nSeishun Recreator\nSeishunsha\nSekimenjoshi\nSelf-Seeking\nselfie\nSemen Extraction\nSemen Mania\nSemen Toilet\nSensitivity\nSensual\nSenta Birejji\nSequel\nSerebu No Tomo\nSeries\nService\nSet Of 10\nSet Product\nSeven\nSex Agent	Sex Agent|Sex Agents\nSex Agent Daydreamers	Sex Agent Daydreamers|Sex Agents Daydreamers\nSex Appeal\nSex Conversion\nSex education\nSex For Business\nSex Friend\nsex machine	Sex Machines|sex machine\nSex Position (Misc)\nSex With Clothes On\nSexelf\nSexual Disturbance\nsexual harassment\nSexual harassment training\nSexual Intercourse\nSexual Trends These Days\nSexy Legs\nSh*ta\nSh*tacon\nShaking\nShame and humiliation\nShark\nshaved bread\nShaved panties\nShaved Pubic Area\nShayin\nShemale A La Carte\nShen Hui\nShibuya Promotion\nShigeki\nShima Planning\nShin Passumo Falenotube\nShin Sekai Mousozoku\nShinjuku Dating Girls\nShinjuku Social Womens Club\nShinkirou\nShinnakano Kogekijou\nShiny\nShipping\nShirokan Shiroto\nShirotomanman	Shiroto Manman|Shirotomanman\nShiroto Manman W\nShiroto Shika Katan\nShirotogaru Mousozoku\nShirouto 39\nShirouto Dispatch Com\nShirouto Girl Delusional Tribe\nShirouto Hoihoi Mousozoku\nShirouto Kissa Mousozoku\nShirouto Matchingu Ex\nShiroutotv	Shirouto Tv|Shiroutotv\nShiroutoneki Mousozoku	Shiroutoneki Delusional Group|Shiroutoneki Mousozoku\nShiroutososhiarukurabu\nShishunki Com\nShitoman\nShitsuke No Jikan\nShiyouzumi Shitagi No Panjimi\nShokushu\nShort hair\nShort Skirt\nShort stature\nShortcut\nShow your face\nShrimp\nShrimp Arch\nShuffle\nShy\nShy Person\nShyness\nSilk\nSilk Labo\nsilk lab	Silk Labs|silk lab\nSimilar\nSimultaneous Insertion Of Two Items\nSingle\nSingle Body Work\nSingle piece\nSiro 5777\nSirot Tv\nSistine\nSix Nine\nSixty\nSkewered\nSkiing\nSkinny\nSkirt mono\nSky High Ent.\nSky High Entertainment\nSkyu Shiroto\nSleeping At Shiruto Manman\nSlender body\nSlim\nSlim Body\nSlim Pixelated\nSlim Waist\nSlr\nSlutty and hard\nTiny	Small|Tiny\nSmall Butt\nSmall Milk\nSmall Molecule\nSmall Penis\nSmartphone Recommendation Animation\nSmile\nSmoke Films Mousouzoku	Smoke Films Delusional Tribe|Smoke Films Mousouzoku\nSnack\nSnap Snap\nSnapxsnap\nSneak Shots\nSoaked\nSoaked In Sweat\nSoapland Girl\nSocial Games\nSod\nSod 30Th Anniversary 40% Off Sale\nSod Create\nSod Create Studio Jav\nSOD Group 40% Off Sale\nSod Magic Mirror\nSod Magic Mirror Vehicle\nSoft Body\nSoft On Demand\nSoft On Demand 40% Off Sale\nSoft Sm\nSoimi Chan\nSolitary\nSomebody\nSomething\nSorority\nSorry\nSorry My Bad\nSoruto Peppa\nSosoru\nSosoruxgarcon	Sosoru X Garcon|Sosoruxgarcon\nSosorua Garcon\nSou Mi Sha Mousou Zoku\nSound Paco\nSp 1\nSpark Vision\nSparklesparkle\nSparky Tamachi Nampa Heaven\nSparky Tamachi Nanpa Tengoku\nSparky Tamachi Pick Up Heaven\nSpartan Already Sozoku\nSpartan Mousouzoku	Spartan Delusional Tribe|Spartan Mousouzoku\nSpeaking\nSpecial Local\nSpecial offer available\nSpice Visual	Spice Visual|Spice Visuals\nSpicy Vr\nSplash\nSplit Tongue\nSpoiled\nSportswear\nSporty\nSpring BIG Sale\nSqu\nSqui\nSquid\nSquid game\nSquirting game\nSquishy Body\nSs Books\nSs Class\nStaff\nStaffPicks01\nStaffPicks03\nStage2Media	Stage 2 Media|Stage2Media\nStandalone Work	Stand-alone Work|Standalone Work\nStanding And Sitting Manners\nStanding back\nStarparadise	Star Paradise|Starparadise\nStepfamily\nStepmom\nStewardess ca\nStewardesses And Flight Attendants\nStimulus\nStockings\nStomach Punch\nStomach Torture\nStool\nStreamer\nStreaming only\nString Pull\nStrong Sex Drive\nStudio I Mousouzoku\nStudio Is\nStudio Is Daydream	Studio Is Daydream|Studio Is Mousozoku\nStudio Teriyaki\nStyle Art\nStyle Art Fantasy Tribe\nStyleart Mousou Zoku	Styleart Mousou Zoku|Style art/delusion group\nSUB Indo\nSubject\nSubjective\nSubjective Perspective\nSubjective Viewing Angle\nSubjectivity\nSubmissiv\nSubordinate Or Colleague\nSubstance Use\nSubThai\nSubtitle Indonesia\nSuccubus\nSuccubus Woman\nSuction\nSudden Erotic Zammai\nSuddenly Erotic Zanmai\nSuicide\nSujiman\nSukekiyo\nSukesuke\nSuku Pu\nSumata (Non-Penetrative)\nSumo\nSun\nSun-Tanned\nSunburn\nSunburn Marks\nSunset Jealousy\nSupa Kubijon\nSupaisubijuaru\nSuparutan Mousou Zoku Inta Nashonaru\nSuper Heroine\nSuper Masterpiece\nSuper Milk\nsupermodel media	Super Model Media|supermodel media\nSuperlative\nSupreme Style\nSurface Area\nSurplus Work\nSurprise Eroticism\nSwallow Sperm\nSwallowing Semen\nSwapping/wife swapping\nSweaty\nSweet\nSweet Ass\nswimming\nSwimming Costume\nSwimwear\nSwitch\nSwitch Jav Studio\nsyncope\nTa Nte Buru\nTaboo Heat\nTag\nTag Gold\nTaito\nTaiwanese Model\nTaiyoutosho\nTakara Eizo\nTakara Eizou\nTakara Film	Takara Film|Takara Video\nTakara Video 40% Off Sale\nTakara Visual Studio Jav\nTake Out\nTakeaway\nTakeaway Mousouzoku\ntaken down\nTakeout Delusional Tribe\nTakeshobo\nTakeshobou\nTaking pictures secretly\nTalented Woman\nTall Girl\nTall Glamorous\nTall Lady\nTama Ari\nTamachi Nampa\nTamachi Nampa Tengoku\nTamanegi Mousouzoku\nTamaya J	Tamaya J|Tamaya (J)\nTamaya Label\nTameike\nTameike Goro\nTamike Goro\nTan\nTanpopo Mousozoku\nTask Visual\nTattoo\nTeacher Daydream Family\nTeacher Mousozoku	Teacher Delusion Group|Teacher Delusional Tribe|Teacher Mousouzoku|Teacher Mousozoku\nTeacher Delusional Person\nTeamzero\nTender\nTennen Joshi Mousozoku\nTenshin Ranman Hero\nTeppan\nTeriyaki\nTesticle Cleaner\nThailand Shinshi Club\nThanks Offering\nThats Crazy\nThe\nThe actual performance\nThe Jimi Scandal\nThe Juice Prince Mousou Tribe\nThe Jukujo Kingdom\nThe Man\nThe Marx Brothers\nThe Master Of Conquest\nThe Sergeant\nThe Sin\nthe white of the eye\nThe Whole Body Is An Erogenous Zone.\nTheoretical Value\nThick\nThief Cat Emanuel	Thief Cat Emanuel|Thief Cat Emmanuelle\nThin Horse Race\nThin Masik\nThin Mosquito\nThirty\nThirty years\nthirty years old\nThis Impure World Edo\nThis Is Crazy\nThis Is It Amateur	This Is It Amateur|This is it! - -Amateur\nThis Is What You Call An Amateur\nThomas\nThree Oclock Snack\nThree Top Publishing\nThreesome\nThud\nThunder Z\nTi\nTickle\nTickle Production Thrill\nTide\nTied Up\nTiger Hall\nTight\nTight Dress\nTightened	Tightened|Tightening\nTikitiki Burg Mousouzoku\nTikitiki Comer\nTiktok\nTime For Discipline\nTime Warp\nTimes Delusional Family\nTitjob	Tit Job|Titjob\nTitty Shots\nTm Create\nTma\nTobikko\nToday Only\nToilet\nTokiwa Video\nTokusatsu\nTokyo Hot\nTokyo Lover\nTokyo Onko\nTokyo Tintin\nTokyo247\nTokyogirlsbadnight\nTokyowota Ren Mousozoku\nTongue\nTongue Ejaculation\nTongue Piercing\nToo Dazzling\nToo Sensitive\nTooth Hair\nTop\nTop-Of-The-Line Specifications\nTora Dou\nTora Tora Tora\nTornado Picture\ntort*re\nTorture\nToukyou Koibito\nToukyou Supesharu\nToxic Bacchanal\nToyohiko\nTrad House\nTrained Mi\nTrainee\nTraining Time\nTrans Club\nTransform To Heroine\ntransformation\nTransgender\nTransgender Woman\nTransparency\nTreasure\nTrending\ntrip\nTriple H\nTriple HAPPY Campaign\nTriple Is\nTrue Story\nTsubakihoin\nTsubakihoin Temple\nTsubaoni\nTsuchinoko Cinderella\nTsukuzuku Onna Wa Tsurai Yo\nTsuya Juku Emmanuelle\nTuition\nTuna Bussan\nTurn Number\nTv\nTwin\nTwin tail	Twin tail|Twin Tails\nTwinkle Waifu\nTwo Consecutive Ejaculations\nTwo Consecutive Ejaculations Inside\nTwo Ejaculations\nTwo Holes Simultaneously\nTwo Shots\nUk	U K|Uk|U.K.\nU Planning\nU Ra\nUbu\nUchu Kikaku\nUkraine\nUltra\nUltra Huge Tits	Ultra Huge Tits|Ultra-Huge Tits\nUltra Slim Pixelated\nUltra-Fine\nUMD\nUmigame Umigame\nUnauthorized\nUnauthorized Ejaculation Inside\nUncategorized\nUncensored Cosplay\nUncle Gonzo\nUncle Pakohame\nUnclean\nUnderground Honpo\nUnderground King\nUnderstanding The Document\nUneven\nUneven Channel\nUneven Heart\nUnevenness\nUnfinished\nUnicorn\nUniversity Debut\nUnprotected Sex\nUnpyoi\nUnreal\nUnreleased\nUp\nUpskirt	Up Skirt|Upskirt\nUps\nUpside down\nUpward Curve\nUpward-Curving Lithin\nUrakin	Ura Kin|Urakin\nUreman Mousozoku\nUrinate\nUrinating\nUrination And Incontinence	Urination / Incontinence|Urination And Incontinence|Urination/incontinence\nUrination and peeing\nUrination/wetting\nUs Uk\nUsagi Mousagi\nUsagi Mousozoku\nUterus\nV One Vr\nV R Products	V R Products|V&R products\nVan Associates\nVanilla\nVarious Occupations\nVarious Profess\nVarious Worker\nVegetables\nVenues\nVenus\nVENUS / Prestige / Dogma SALE\nVerbal Abuse\nVeronica\nVi\nVibrating Egg\nVibrator Masturbation\nVibrator Torture\nVictoria\nVideos\nVie\nVigne\nVirgin M\nVirgin Thing\nVirtual\nVitamin Mousozoku	Vitamin Delusion Group|Vitamin Delusional|Vitamin Delusional Tribe|Vitamin Mousouzoku|Vitamin Mousozoku\nVivian\nVocal\nVoluptuous Body\nVoyeur / Peeping	Voyeur / Peeping|Voyeur/Peeping\nVoyeurism and peep	Voyeurism / Peeping|Voyeurism and peep|Voyeurism And Peeping\nVR Exclusive\nVr Only\nVr Planning\nVr Produce	Vr Produce|V＆Rproduce\nVulgar\nWa\nWa To Miyabi No Kinbaku Kan\nWaap\nWaap Entertainment\nWAAP Group DOD Sale\nWakaras\nWandafuru One Da Full\nWands Factory\nWanich\nWans Factory\nWanz Factory\nWarp Entertainment\nWater Hand Clothes\nwearing erotic\nWedding\nWeekender\nWere She Males\nWestern Corns & Imports\nWestern Goods\nWestern pins/overseas imports\nWesterners\nWet Pot Mousouzoku\nWhat Kind Of Blowjob Scam Is This?\nWheat Skin\nWheat-Colored\nWhite Amateur	White Amateur|White White Amateur\nWhite eyes/fainting\nWhite Liquor\nWhite People\nWhite Skin\nWhitening\nWhites\nWhole Body Sensitive\nWildone	Wild One|Wildone\nWitch\nWith A Rod\nWith bonus video only for mgs\nWith You The Voluptuous One\nWithout blow job\nWoman On Top	Woman On Top|Women On Top\nWoman Sex Path\nWomen\'s Top\nWomens Clothing\nWona Support Vest\nWords Blame\nWork\nWorks Faleno Tube\nWorks Faleno Tubing\nWorks Lasting 4 Hours Or More\nWorks Over 4 Hours\nWorks Over 4 Hours Long\nWow\nXvideo\nYama And Sora\nYama To Sora\nYamiyami\nYandere\nYarimanbitches	Yariman Bitches|Yarimanbitches\nYariman Densetsu\nYariman Gal Bitch!\nYatto Entertainment\nYellow Hero\nYellowmoon	Yellow Moon|Yellow Moon Yellow Moon|Yellowmoon\nYellow Moon Iero Mu N\nYokui\nYonaka\nYor\nYouare	You Are|Youare\nYoung Wife	Younger Wife|Bride / Young Wife|Young Wife|Bride, Young Wife|Young Wife / ***** Wife|Young wife/young wife|Bride&Young Wife\nYouthful\nYui Aragaki\nYuka 18\nYukata / Kimono\nYurietchi Mousozoku\nYuukan Mrs Emaniel\nYuuyake Jealousy\nYuzukoshou Mashimashi Mousozoku\nZ Men	Z Men|Z-Men\nZ Secondimpact	Z Second Impact|Z Secondimpact\nZa Jiru Ooji Mousozoku\nZaa Juice Prince Delusional Tribe\nZajiru Prince Mousozoku\nZakuro Sanwa Soft\nZarujiru Prince Fantasist Group\nZen\nZest Sankuchuari\nZetsubou Eros Mousozoku\nZetton\nZiz\nZokuzoku Musume Mousouzoku\nZooh\nZooo\nZukkon / Bakkon	Zukkon / Bakkon|Zukkon/Bakkon\nクンニ\nスレンダー\nハイビジョン\nハーレム\nパイズリ\nパイパン\nフェラ\nミクロ\n中出し\n偷窥\n口内発射\n巨乳\n手コキ\n獵豔\n生ハメ・生姦\n痴女\n纺录片\n美乳\n美尻\n美脚\n야동\n1Day Daughter\nA Child\nAdolescence\nAdolescence Com\nBaby Face / Childlike Face\nBaby Play\nC Student\nDaughter	Daughter / Adopted Daughter|Adopted Daughter|Daughter/adopted daughter|Daughter\nFemale Science Student\nHonor Student\nLoli\nLolita\nNew Daughter / Wife And Child\nNew Student\nOther Student	Other Student|Other Students\nSpecialist Student\nStudent Teacher\nTeen\'S Candy\nVocational School Students\nZennihon Kameko Kyoudou Kumiai Mousozoku\nAll Japan Amateur Photographers Union Daydream Fantasy Lovers\nAll Japan Amatur Photographers Union Daydream Fantasy Loves\nAll Japan Camera Association Delusional Tribe\nAll Japan Camera Enthusiasts Cooperative Delusional Tribe\nAndroid Cracked Cummer The Daydream Trib\nMarried Woman Support Association Emmanuelle	Married Woman Support Association Emmanuelle|Married Women Support Association/Emanuel\nMarried Womens Support Society Emmanuelle\nO Peni Peni World Femboy Delusional Group\nPaco Paco Gang And Their Joyful Companions\nPako Pako Gang And Their Merry Companions\nThe Table Of The Hard Hearted The Delusional Tribe\nAsian\nR.a.p.e\nJapan Sex\nDrinking\nSod made\nS1 number one style\nOne way\n10 daughters\nAvscollector	Avs collector|Avscollector\npink\nlong style\nK family\nfather\'s personal shooting\nSlut Heaven\nKitchix / Mousouzoku\nKira☆Kira\nglaze\nPervert gentlemen\'s club\nWe buy\nSosoru×Garcon\nAlien Baltan\nKaguyahime Pt/The Tale of the Bamboo Cutter\nChichiki Kamere/Musozoku\nmarried flower garden theater\nfirst plan\nMature Women Japan\nMichiru-san\ndinner company\nPakopakodan and happy friends/delusional group\nMccolabo\nprime time\nSex agent/delusional family\nLadyx\nMature Labo\ngone crazy\nBeautiful Witch/Emanuel\nsmallest\nKambi\nMrs. Real Face/Emmanuel\nCherry\'s Revo/Musozo\nBroccoli/Musozo\nfactory\nBermuda/Budozo\nMature women are difficult/Mature women\'s swastika\nTeacher/Musozo\nHamedori Network 2nd edition\nHamedori Network 2nd place\nAqua Mall/Emanuel\nLower body Tigers/Musozo\nCollar/Musouzo\nThinking about Spring.com\nEbisu-san/Musozo\nSadie Bill Now!\nPenipeni World/Musozo\nmy amateur\nDocument De Saddle\nApricot/Musozo\nReiwashi\nMaizuma\nPerongelion\nOrstuck software sales\nSojisha/Musozo\ntokyo special\nTakeaway/Mature Swastika\nMuchaburi TV\nSkip Jack Products/Delusion Group\nJuku Castle Juku/Emanuel\nLlanes\nGogo!Off\nNakajima Kogyo\ni love my girlfriend\nolstak photo\nBabylon/Musozo\nLycopene/Musouzoku\nAnother 1\ntrance club\nEmperor Musouzo\nMature Banks/Mature Swastika\nApollo/Musouzo\nHipgnosis Lab / Mousouzoku\ngreen apple\nCinema\nRabbit/Musou Zoku\nDispatched Labor.com\nHardman/Delusion Group Table\nMrs. Leisure/Emmanuel\nMan Man Land\nVillage Ch\nAmateur Hoihoi/Musouzoku\nAmateur Hoi Hoi Z\nsoft blue sky\ntraitor/delusion\nbungee entertainment\nGo Go\'s Black/Musozo\nwhite perfect amateur\nBig the Meat Road/Musouzo\nyouth fiction\nSagawa Express\nMature Private/Mature Swastika\nAnnex (Speechless)/Paranoia Family\nAma TV\nancestral spirit label\nOnion/Musouzoku\nSpartan/Musozo\ninfinite entertainment\nunusual company\nInnocent/Musozo\nShipping oysters\nOlstuck software\ngem\none load\nGentleman/Musozo\nNishi-Shinjuku Massage Motoura\nResponsible for\nChilling girl/Musouzoku\nhypnosis rash\nSexual circumstances of Doki Girls now\nmalay international\nLuna Shunkasha\nsuper rare amateur\n1113 Workshop/Delusion Family\nmature college/mature women swastika\nStudioi\'s/delusional family\nYellow/Musouzoku\nnatural girl\nNagoya or Enko\nFareno tube\ncriminal\nNew Century Literary Arts Association\nAll Japan Kameko Cooperative Association/Musozo\ntuna products\nChunfengyuan\nForbidden Fruit/Delusion Group\nIon I want to sleep with a good woman\nWet pot/delusional family\nKaguyahime\ndynamite enterprise\nEd\nspace planning\nMinistry activities\nWarm/Musousezoku\nHalentino/delusional family\nsparkling wife\noriental dream\nfetish box/paranoia	fetish box/paranoia|Fetishbox / Paranoia\nRipe Warehouse/Emanuel\nfuture\nInvisibility\nBrill (jade)\nKamata Video\nbeautiful young publisher\nAmateur Box/Delusion Family\nplay entertainment\nVuwan Vr\nash spider\nInfluence\nSuddenly erotic\nNew Sekai / Mousouzoku\ndream room\nDolphin/Emanuel\nGoodbye - Cherry Boy\nOguma/Musozo\nColorful\nMilk and Mother/Emanuel\nbimbo legend\nBlack＆Black\nWomen\'s Company/Emanuel\nDespair Eros/Musozo\nAmateur Shibata Rokukan\nsun and salt\nthrobbing time\nPinkyrush\nKoreko/Musou Zoku\nIllegal/Musozo\nNctr\nHybrid image/delusional family\nCp idyllic/delusional family\nShiroto Yahoo!\nShiroto Echichi.ch\nOperation Doba Doba/Emanuel\nSky-high\nmature woman painting company\nCube\nmemoir publication\nsister channel\nCome come!\nRapone/Musozo\nRubbing paco saddle shooting uncle\nmoderate\nMaiko Pictures\nKowloon\nasian eyes\nVlog diary\nYuri Ecchi/Musozo\nCosdeluxe\nIzakaya monitoring\nSanji\'s side dish	Sanji\'s side dish|Sanji\'s side dish!\nnew generation girls\nfunny amateur\nSid\nRare/Musouzo\nThick Diner/Delusion Family\nDirty soil -Edo-\nCasanova\nPubic hair/delusion group\ntraitor\nKmpvr-Color-\nShadowwood Ch\nulzzang amateur\nAmateur training\nmarried woman skybridge\nstrongest attribute\nupscale\nBonita/Musozo\namateur professional\nToday with that girl in the spear room\nNanase\nFriday\nOh, lewd/delusional group\ncrystal vr\nfamiliar/delusion\nMade by Tm\nKuroinu/Delusion Group\nKuniyoshi\nAuders Japan\nG trip\nAmateur Hoi Hoi Sweet	Amateur Hoi Hoi Sweet!|Amateur Hoi Hoi Sweet\nAvvr\nLeverage amateur\nPet shop/delusional family\nFirst appearance Av\nP-Man\nBreasts Big Beauty/Musozo\nShiroto Channel\nI love amateurs and specialize in gonzo\nRamakos/Musozo\nSoft faction/delusional family\nchest heat amateur\nRainy/delusional family\nfull sail\nDarumax/delusional family\nKita Ikebukuro Boyer Club\nsoggy flix\nOchano Hydrogen Research Institute\ngravity\nyou are planning\nSengo/Emanuel\namateur diary\nvega factory\nmedia art\nhappiness holic\nRainbow/Musozo\nArt Video Sm/Musozoku\nladyboy/paranoia\nE○ko○1000 people\nLavenus\nPacifier food\nINTEC Co., Ltd.\nErotic Time Pop!\nColored Glasses/Delusion Group\nGirl’sch\nGoddess\nlaurie\'s style\nthank you very much\ntokanhamengers\nticking livestock\nCow Cow Paradise/Musouzo\nToramaru fetch\nDoujin Akiba Circle\nF-Factory/delusional family\njuicy honey\nllama\nJapanese content distribution\nYokohama Kamacho\nnihonbashi video\nFresh Gordon/Musozo\nLana Entertainment\nNiihao Saikou / Mousouzoku\nencourage research institute\nseven eight\nAdam Shobo\nenthusiastic planning\nKleshas / Mousouzoku\ndying army\nMoonshine/Emanuel\nSpyeye\nshy plan\nChipii Pechako/Musozo\nDandelion/Musozo\nAmateur Maching Ex/Musou Zoku\nsalt and pepper\nvoyeur team\nThe secret of ripe honey\nP-Project/Delusional Family\nmodel diet\nlover in tokyo\nCream soda/delusional family\nHallyuCh\nnaughty amateur\nsideby\nGaldqn/Paranoia\n10 days of feelings\npick up saddle\nsaddle land\nChinkos\nraw shellfish\npita bread girl\nKecharapachara/Musouzoku\nSilopaco\nBamboo research\nHideyoshi/Emanuel\nRipe/Emanuel\nYariman★complaint\ncommute faster\nMen’slab	men\'s lab|Men’slab\nring tree\npersonality director\nUno\nStreet Corner Shiko Interview\nshark black\nmature women are difficult\nK * West\nTakiyama Polyester/Musozo\nPien-chan\nIchigo Ichigai/Musozoku\nSlut Lomon/Musozo\nLower body Tigers/Fe underground\nNakamura family\nBrilliant Jizz\nPacoed beautiful girl\nSlut Heaven (Beauty)\nNile/Musozo\nNobunaga/Emanuel\nValkyria\nSaddle Soko/Delusion Group\nGold Bug/Musozo\nsaddle log\nhigh scene\nNukisashi League\nExaltation\nSuddenly Shiroto\nJukurić\nIon/Paranoia\nsartre video publishing\nFour Heavenly Kings of Ringe\nDiva/delusional family\nonanism club\nArousing\npasta fruit\nyellowtail products\nNew Nakano Theater\nperfect communication\nPrivate mask/delusional family\nB Hall/Emanuel\nVr Institute Section 9\nGenesis\nSmart media production/paranoia\nMysterious/Musozo\nP-Box Vr\nClimaxzipang\nFutube\nTuna Motoura\namateur saddle jiro\nCupid/Paranoia\nhighlight\ndaily payment\nsecret taxi driver\nmeat\njumping emerald\nChest Kyun Cafe\nEmo girl.\nSparky/Paranoia\nMeatkyun Paradise Vr\nPassion 4C\nV.o.c\nmilky club\namateur natural water\nmy feminine beauty\nStudio Mfk\nMaxing.vr\nMugen 30\nordinary woman\nIkeike sister\nNakameguro black wife men\'s beauty salon\nWansko/Musozoku\ncall, amateur\nUnderground Fe\nAmateur Tokyo H.s./Busozou\nTokyo love affair\ncupid\nNorthkins/Marygold\nGross/Emanuel\nGem Box/Delusion Family\nAmateur nandez!\nopen\nAmateur shy girl.\nmedia market\nSexual Emperor Souther\nblack sheep\nhot cream\nWife in heat at 14:00 on weekdays\nfirst love\nmother\'s\nDevil\'s\nlucha libre\nice cream\nnaked rhapsody\nyellow\nSelf-publishing/delusion group\nspot\nblow special\nShiroto Pakkuncho!!\n4D/Emanuel\nWet tissue/delusion group\nChichiki Julie/Musozoku\nSilk club\nReal Vision/Paranoia\nBlack Shadow\nChin Chin Vr\nShiroto orgy circle blade\nCardinality\nmacaroni\ntwo bases\nKmpvr-Aunt-\nDirect delivery from production area\nbitch girl\nstrong stimulation\nkobayashi industry\nschool building\nShirotoguru/Musouzoku\nGlay’z Impact\none generation\nWonderful (One Da Full)\n21st century fax\nOld man in Meguro\nBonbon Cherry/Musozo\nCrossing the married bridge. - -/Emanuel\npandeluxe\nAsmr Japan\nuganda\nAnnan\nMinato women\nPacotter\nour boy\'s daughter\nFreya\nCreated by Ixa\nSixty-nine\nSpanky Communication/Delusion Group\nDelusion photo lab\nNampa Heaven\nSparkling glitter\nBekkaku\ncool entertainment\nJesus\ndream room animation\nKamikaze\ndirty uniform\ngreen and water\nMemoir Publishingevolution\nnew gene\nunbranded\nCameron G\nRobbery Group B/Delusion Family\nVond/delusional family\nRaki/delusional family\ngang\nBlood of Fe\ndrama porn\nbeauty of flowers\nDad activity pick up\nJ●Research Team Teamk\nJapanese Art Love Library\nMeat girl is excited♪\nplatinum\nHypnosis Institute\nDoraero\nGaldqn / Hero\nTechno break\nAegean/Musozo\nNiihao\nAmateur knowledge\nPiledriverz\nTurntable\nBrill\nSpearaffi~♪\nTokyo Ol\nV&R Planning (Maniac)\nInfant Lite/Delusion Family\nBad Star/Musozo\nScream! Vr\nAo Oni\ntipsy angel\nNatalie Bunko\nfit channel\nPrompt Red\nZucchini/Zucchini\nTakeout/Musozo\nMaizuma/Musozo\nNitengo\nWorld Pg\naqua wave\nBecome addicted to! - - Lewd sex friend Dx/Musozo\nWap\namateur club\nVR Fantasist\nHypnosis Research Institute Annex\nPandora/Emanuel\nBeauty Ing\nbeauty of nature\nMolestic\nShiratoya\nset thinking\nsupport\ntomato\nNangongfang\nProjectdiamond\npersuasion king\nImmediately Saddle-chan\namateur doggy\nPakopakodan and happy friends\nIrodori/Musozoku\necstasy works\nReiwa amateur legend\nPeachy\nS-Cubic\nRedbabe\nIon Yoasobi\nfalcon\nMax-Legend\nAmedia/Paranoia\ncutie\nShikonuki x Himrock\nTokio\nmania 9\nTranslation amateur\nbuzz amateur\nwhip\nMysticangellabel\nguerrilla\nOperation Doba Doba/Hero\nBinihonpo\nGlovefetish\nGaijin\nMy amateur Z-Plus\nbride in love\nAhegao-chan\nAmateur Girl Sexy Liberation Institute/Delusion Family\nMy girlfriend is a woman in heat anytime and anywhere\nJapan and Miyabi bondage hall\nrash\nTop secret files of private accommodation facility owners\nIchiman Onegai/Musousozoku\nJps/paranoia\nempire\nSlut complains\nAnnex (Speechless) / Hero\nwhip pro\njackpot system\ngot used to seeing\nVip\nT-shirt\nDown\nU・Me Soft\nGonzo Net\nA Great Variety Of Occupations\nBaby Face\nBeautiful (well-shaped) Breasts\nBest Of Actresses - Compilation\nCabaret And Sex Industry Workers\nCollaboration With The Original Work\nCollege student	College student|College Students\nCross-dressing / Male Cross-dressers\nCrossdressing/Male-to-female Transvestite\nSchoolgirl	High School Girl|High School Girls|School Girls|Schoolgirl\nIntermission During A Performance (e.g. Variety Show\nintravaginal (anal, etc.) ejaculation\nIrrumatio (fellatio Wherein The Majority Of Movement Is Performed By The Felatee)\nDaughter Gacha\nDrinking Parties / Group Dates\nEjaculation Onto Partner\'s Face\nFemale College Student\nFemale Medical Student\nFemale Student\nFemale University Student\nGender Reassignment/female Transformation\nJapanese Clothes And Mourning Clothes	Japanese Clothes And Mourning Clothes|Japanese Clothes/mourning Clothes\nLady / daughter\nMasculine Male (homosexual Or Transexual)\nNew Daughter\nPersonal Experience Confession\nphotographing or filming of sex\nProfessional student\nSex Change/Female Transformation\nStudent\nTransvestite / Men\'S Daughter\nUniversity Student\nYoung	Young|Young Lady\nAV OPEN 2018 Housewife/MILF Dept\nAV OPEN 2018 Mania/Fetish Dept';

class _JavTag {
  const _JavTag(this.name, this.aliases);
  final String name;
  final List<String> aliases;
}

List<_JavTag>? _javTagsCache;
List<_JavTag> get _javTags {
  final List<_JavTag>? c = _javTagsCache;
  if (c != null) return c;
  final List<_JavTag> out = <_JavTag>[];
  for (final String line in _javTagData.split('\n')) {
    if (line.isEmpty) continue;
    final int t = line.indexOf('\t');
    if (t < 0) {
      out.add(_JavTag(line, <String>[line]));
    } else {
      out.add(_JavTag(line.substring(0, t),
          line.substring(t + 1).split('|')));
    }
  }
  return _javTagsCache = out;
}

class JavHubScreen extends StatefulWidget {
  const JavHubScreen(
      {super.key, this.initialQuery = '', this.initialSection = ''});

  /// Old Shorts hamburger nav target: ''/home = hub top,
  /// videos = hub videos grid, browse = hub categories.
  final String initialSection;

  /// Show-search JAV scope hands its typed query here: the hub opens
  /// already searching it (catalogue instantly + live sites), not
  /// as a bare hub the user must retype into.
  final String initialQuery;
  @override
  State<JavHubScreen> createState() => _JavHubState();
}

class _JavHubState extends State<JavHubScreen> with _GateLoad {
  final TextEditingController _search = TextEditingController();
  // Own focus node so the hub can drop search focus itself:
  // tapping anywhere else, scrolling, submitting, or leaving
  // for a card/detail must not leave the field selected.
  // A still-focused field makes Flutter reveal it on return,
  // yanking the hub scroll back to the search bar at the top
  // (Ruposh 2026-12-26).
  final FocusNode _searchFocus = FocusNode();
  // Scroll restore (Ruposh 2026-12-26): entering a video and
  // coming back landed at the hub top. The offset is saved
  // while the hub is the current route, ignored while covered
  // (a remount/reset under the detail route must not overwrite
  // it with 0), and restored on return. Static so even a
  // recreated hub state reopens where he left it; chip/query/
  // category reset clears it on purpose (_resetHub).
  static double _hubSavedOffset = 0;
  bool _hubCovered = false;
  final ScrollController _hubScroll =
      ScrollController(initialScrollOffset: _hubSavedOffset);
  final GlobalKey _videosKey = GlobalKey();
  final GlobalKey _browseKey = GlobalKey();
  String _chip = 'Latest';
  String _query = '';
  bool _searchWasEmpty = true;
  // Busy from the first frame when a query arrives with the screen:
  // "not found" must never flash before the search has even run.
  bool _liveBusy = false;
  bool _liveDone = false;
  bool _liveRunning = false;
  int _livePage = 1;
  bool _liveMoreEnd = false;
  int _liveStale = 0;
  List<AdultSite> _verify = <AdultSite>[];
  Timer? _debounce;
  Timer? _liveRebuild;
  int _liveRebuildDeferrals = 0;
  bool _loadMoreQueued = false;
  List<JavItem>? _visCache;
  String _visKey = '';
  String _hitKey = '';
  String _actressHit = '';
  String _studioHit = '';
  int _liveGen = 0;
  final Set<String> _verifyOpened = <String>{};
  bool _supWasBlocked = false;
  List<StarItem> _hubStars = <StarItem>[];
  // Shorts row = Javtiful shorts only (old hub). Catalogue poster
  // cards (SONE-620...) here were wrong; failure shows Retry.
  List<JavItem> _hubShorts = <JavItem>[];
  bool _hubShortsBusy = true;
  bool _uncOnly = false;
  // Merged-category selection: canonical names + every variant
  // alias to search (Deepthroat = Deep Throat/Deepthroat/...).
  List<String> _catNames = <String>[];
  List<String> _catAliases = <String>[];
  // Merged-tag catalogue list is built in time slices (never one
  // long UI-thread block). Ready list is keyed, so re-selecting
  // the same tags / toggling Uncensored-only is instant.
  String _aliasReadyKey = '';
  String _aliasBusyKey = '';
  List<JavItem>? _aliasList;
  final ValueNotifier<int> _aiLine = ValueNotifier<int>(0);
  Timer? _aiTimer;
  // Infinite hub: one append-only merged list. Catalogue paging and
  // live website pages (browse latest / search) both append here,
  // deduped by code/url, so scrolling never jumps and never ends
  // after the first slice. The old hub capped _visible() at 300,
  // had no scroll listener at all, fetched no live site without a
  // query, and search live paging hid behind a Load-more button
  // that declared end when a page folded into catalogue cards.
  List<JavItem> _hubItems = <JavItem>[];
  final Set<String> _hubSeen = <String>{};
  int _catCursor = 0;
  bool _browseRunning = false;
  bool _browseStarted = false;
  int _browsePage = 0;
  bool _browseEnd = false;
  int _browseStale = 0;
  final List<JavItem> _browseCache = <JavItem>[];
  String _resetForKey = '';

  @override
  void initState() {
    super.initState();
    _query = widget.initialQuery.trim();
    _search.text = _query;
    _liveBusy = _query.isNotEmpty;
    if (_query.isNotEmpty || widget.initialSection.isNotEmpty) {
      // Fresh hub opened for a search/section: top (or the
      // section ensureVisible below), not the saved place.
      _hubSavedOffset = 0;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _hubScroll.hasClients) _hubScroll.jumpTo(0);
      });
    }
    _hubScroll.addListener(_onHubScroll);
    _VerifyState.load();
    _VerifyState.rev.addListener(_onVerifyRev);
    javSaved.load();
    fetchStars().then((List<StarItem> r) {
      if (!mounted) return;
      final List<StarItem> stars = r
          .where((StarItem st) =>
              st.cat == 'jv' &&
              (st.photo.isNotEmpty || st.photoFallback.isNotEmpty))
          .take(18)
          .toList();
      setState(() => _hubStars = stars);
      // Warm the next circles while the visible ones load:
      // prefetch runs at spare capacity only, so it never
      // steals from the visible row (Part1/94).
      _prefetchRowImages(<(String, Map<String, String>)>[
        for (final StarItem st in stars.skip(5).take(8))
          if (st.photo.isNotEmpty)
            (st.photo, imageHeadersFor(st.photo)),
      ]);
    }).catchError((Object e) { if (kDebugMode) debugPrint('hub stars failed: $e'); });
    // Only the AI line itself rebuilds (it used to setState the whole
    // hub every 4s: banner, rows, every grid card).
    _aiTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      if (!mounted) return;
      if (ModalRoute.of(context)?.isCurrent != true) return;
      _aiLine.value = (_aiLine.value + 1) % 4;
    });
    gateLoad(() {
      _loadHubShorts();
      JavCatalogue.instance.loadLogos();
      JavCatalogue.instance.load().then((_) {
        if (!mounted) return;
        setState(() {
          _visCache = null;
          _fillHub(36);
        });
        if (_query.isNotEmpty) {
          _runLive();
        } else {
          _runBrowseLive();
        }
      });
    });
    if (widget.initialSection == 'videos' ||
        widget.initialSection == 'browse') {
      // Content (catalogue rows) lands async: try now and once
      // more after it settles, same ensureVisible both times.
      for (final int ms in <int>[60, 450]) {
        Future<void>.delayed(Duration(milliseconds: ms), () {
          if (!mounted) return;
          final BuildContext? c =
              (widget.initialSection == 'videos' ? _videosKey : _browseKey)
                  .currentContext;
          if (c != null) {
            Scrollable.ensureVisible(c,
                alignment: 0.02,
                duration: const Duration(milliseconds: 350));
          }
        });
      }
    }
  }

  /// SupJav chip/row cleared by the return auto-recheck: fetch
  /// the live browse again so SupJav cards actually arrive.
  void _onVerifyRev() {
    if (!mounted) return;
    if (_VerifyState.blocked.containsKey('supjav') &&
        !_VerifyState.isOk('supjav')) {
      _supWasBlocked = true;
    } else if (_supWasBlocked && _VerifyState.isOk('supjav')) {
      _supWasBlocked = false;
      // If SupJav was a chip in _verify, the chips' own reload
      // callback already refreshes; do not run browse twice.
      if (_query.isEmpty &&
          !_verify.any((AdultSite s) => s.id == 'supjav')) {
        _browseStarted = false;
        _browseEnd = false;
        _browseStale = 0;
        _runBrowseLive(refresh: true);
      }
    }
  }

  @override
  void dispose() {
    _VerifyState.rev.removeListener(_onVerifyRev);
    _liveGen++;
    _debounce?.cancel();
    _liveRebuild?.cancel();
    _aiTimer?.cancel();
    _aiLine.dispose();
    _hubScroll.removeListener(_onHubScroll);
    _hubScroll.dispose();
    _searchFocus.dispose();
    _search.dispose();
    super.dispose();
  }

  /// Hub Shorts row: old HUB_CAP = 16 cards. Fetch feed pages
  /// (deduped) until 16 land or pages stop adding new shorts.
  Future<void> _loadHubShorts() async {
    if (!AdultGate.open) return;
    if (mounted && !_hubShortsBusy) {
      setState(() => _hubShortsBusy = true);
    }
    try {
      final List<JavItem> acc = <JavItem>[];
      final Set<String> seen = <String>{};
      for (int page = 1; page <= 3 && acc.length < 16; page++) {
        final List<JavItem> r =
            _javtifulOnly(await fetchJavShorts(page: page));
        int added = 0;
        for (final JavItem it in r) {
          if (seen.add(it.url)) {
            acc.add(it);
            added++;
          }
        }
        if (added == 0) break;
        // Show page 1 at once (Part1/96): waiting for all 16
        // kept the whole row on the loading placeholder while
        // later feed pages were still fetching.
        if (mounted && acc.isNotEmpty) {
          setState(() => _hubShorts = acc.take(16).toList());
          _prefetchRowImages(<(String, Map<String, String>)>[
            for (final JavItem it in acc.skip(4).take(8))
              if (isRealPosterUrl(it.poster))
                (
                  it.poster,
                  <String, String>{
                    ...imageHeadersFor(it.poster, siteId: it.site),
                    'Referer': 'https://javtiful.com/shorts',
                  }
                ),
          ]);
        }
      }
      if (!mounted) return;
      setState(() {
        _hubShorts = acc.take(16).toList();
        _hubShortsBusy = false;
      });
    } catch (e) {
      if (kDebugMode) debugPrint('hub shorts failed: $e');
      if (mounted) setState(() => _hubShortsBusy = false);
    }
  }

  /// Old VIEW ALL: reel at index 0 of the hub items themselves
  /// (same order the row just showed), never a fresh feed. Hub
  /// empty -> load first; still empty -> Shorts search page.
  Future<void> _openAllShorts() async {
    if (_hubShorts.isEmpty) await _loadHubShorts();
    if (!mounted) return;
    if (_hubShorts.isEmpty) {
      _push(const JavShortsSearchScreen());
      return;
    }
    _push(JavShortsScreen(
        initialItems: _hubShorts.take(16).toList(), startIndex: 0));
  }

  void _onHubScroll() {
    if (!_hubScroll.hasClients) return;
    if (!_hubCovered) _hubSavedOffset = _hubScroll.offset;
    if (_loadMoreQueued) return;
    final ScrollPosition pos = _hubScroll.position;
    if (pos.pixels < pos.maxScrollExtent - 1600) return;
    // 101: never fill+setState synchronously inside the scroll
    // listener (mid-gesture, every tick near the end); coalesce
    // to one post-frame page load. The footer path already
    // queues post-frame and calls _loadMoreHub directly.
    _loadMoreQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadMoreQueued = false;
      if (mounted) _loadMoreHub();
    });
  }

  /// Live sites land one by one (12 in parallel); a setState per
  /// site rebuilt the whole hub (banner, rows, grid) up to 12x per
  /// page. Mutations happen immediately, the rebuild coalesces
  /// into one per 90ms window. The finally-block setState of each
  /// run still flushes the tail, so nothing waits on the timer.
  void _scheduleLiveRebuild() {
    if (_liveRebuild != null) return;
    _liveRebuild = Timer(const Duration(milliseconds: 250), () {
      _liveRebuild = null;
      if (!mounted) return;
      // 101: a whole-hub rebuild (header, rows, every visible
      // card) landing mid-fling froze identical frames; live
      // cards prepend above the viewport anyway, so defer the
      // rebuild until the scroll settles (capped ~5s so new
      // cards/Verify chips never wait indefinitely; the run's
      // final update goes through here too).
      final bool scrolling = _hubScroll.hasClients &&
          _hubScroll.position.isScrollingNotifier.value;
      if (scrolling && _liveRebuildDeferrals < 20) {
        _liveRebuildDeferrals++;
        _scheduleLiveRebuild();
        return;
      }
      _liveRebuildDeferrals = 0;
      setState(() {});
    });
  }

  String _hubKeyOf(JavItem i) =>
      i.code.isNotEmpty ? 'c:${i.code}' : 'u:${i.url}';

  /// Live items land at the TOP: appending behind the first
  /// 36+ catalogue cards made live fetch invisible (hub felt
  /// catalogue-only). List identity is replaced so the shown
  /// cache recomputes instead of tail-appending wrongly.
  /// Returns how many landed.
  int _appendHub(List<JavItem> items) {
    final List<JavItem> fresh = <JavItem>[
      for (final JavItem i in items)
        if (_hubSeen.add(_hubKeyOf(i))) i,
    ];
    if (fresh.isEmpty) return 0;
    _hubItems = <JavItem>[...fresh, ..._hubItems];
    return fresh.length;
  }

  /// Next catalogue slice into the hub list. Cursor walks the full
  /// filtered catalogue list, not a 300 cap.
  int _fillHub(int n) {
    final List<JavItem> all = _visibleAll();
    int added = 0;
    while (added < n && _catCursor < all.length) {
      final JavItem i = all[_catCursor++];
      if (_hubSeen.add(_hubKeyOf(i))) {
        _hubItems.add(i);
        added++;
      }
    }
    return added;
  }

  bool get _catExhausted {
    final int n = _visibleAll().length;
    // Merged-tag list still being built: not exhausted, just empty.
    if (_query.isNotEmpty &&
        _catAliases.isNotEmpty &&
        _aliasBusyKey.isNotEmpty) {
      return false;
    }
    return _catCursor >= n;
  }

  /// Key of the merged-tag catalogue list (aliases + which
  /// catalogue + Uncensored tag). _uncOnly is applied on top.
  String _aliasKeyNow() {
    final JavCatalogue cat = JavCatalogue.instance;
    return '${_catAliases.join(',')}|${_catNames.contains('Uncensored')}'
        '|${identityHashCode(cat.items)}|${cat.items.length}';
  }

  void _startAliasBuild(String key) {
    if (_aliasBusyKey == key) return;
    _aliasBusyKey = key;
    unawaited(_buildAliasList(key));
  }

  /// Same union/dedupe/order as before (Uncensored-flag videos
  /// first when the Uncensored tag is picked, then every alias in
  /// order, 2000 hits each) but one slice per frame gap, so the
  /// phone never freezes. Aborts silently if the selection moved.
  Future<void> _buildAliasList(String key) async {
    bool stale() =>
        !mounted ||
        _query.isEmpty ||
        _catAliases.isEmpty ||
        _aliasKeyNow() != key;
    try {
      final JavCatalogue cat = JavCatalogue.instance;
      final List<String> aliases = List<String>.of(_catAliases);
      final bool withUnc = _catNames.contains('Uncensored');
      final Set<String> seen = <String>{};
      final List<JavItem> out = <JavItem>[];
      void addOne(JavItem i) {
        final String k = i.code.isNotEmpty ? i.code : i.url;
        if (seen.add(k)) out.add(i);
      }

      if (withUnc) {
        final List<JavItem> src = cat.items;
        for (int i = 0; i < src.length; i++) {
          if (src[i].isUncensored) addOne(src[i]);
          if ((i & 4095) == 4095) {
            await Future<void>.delayed(const Duration(milliseconds: 8));
            if (stale()) return;
          }
        }
      }
      for (final String a in aliases) {
        await Future<void>.delayed(const Duration(milliseconds: 16));
        if (stale()) return;
        cat.search(a, limit: 2000).forEach(addOne);
      }
      if (stale()) return;
      _aliasList = out;
      _aliasReadyKey = key;
      setState(() {
        _visCache = null;
        _visKey = '';
        _fillHub(36);
      });
    } catch (e) {
      if (kDebugMode) debugPrint('alias list failed: $e');
    } finally {
      if (_aliasBusyKey == key) _aliasBusyKey = '';
    }
  }

  bool get _hubExhausted =>
      _catExhausted &&
      (_query.isNotEmpty
          ? (_liveMoreEnd && !_liveRunning)
          : (_chip == 'Latest' || _chip == 'Uncensored' || _uncOnly
              ? _browseEnd
              : true));

  /// Scroll/footer trigger: grow catalogue, and fetch the next live
  /// website page in parallel (search page or browse-latest page).
  void _loadMoreHub() {
    if (!mounted || !AdultGate.open) return;
    if (!JavCatalogue.instance.loaded) return;
    // The footer sits in a SliverToBoxAdapter, so it is built even when
    // far below the screen. Without this check every new page asked for
    // the next one, loading the whole catalogue frame after frame.
    if (_hubScroll.hasClients && _hubScroll.position.extentAfter > 1600) {
      return;
    }
    final int added = _fillHub(60);
    if (added > 0 && mounted) setState(() {});
    if (_query.isNotEmpty) {
      if (!_liveRunning && !_liveMoreEnd && _liveDone) {
        _runLive(more: true);
      }
    } else if (_chip == 'Latest' || _chip == 'Uncensored' || _uncOnly) {
      if (!_browseRunning && !_browseEnd) _runBrowseLive(more: true);
    }
  }

  /// Chip/query/filter change: restart the merged list. Browse-live
  /// cache re-appends for Latest so returning to it is instant and
  /// still live-merged; other chips are catalogue order only.
  void _resetHub() {
    // New chip/query/category list starts at the top on
    // purpose; only back-from-video restores the old place.
    _hubSavedOffset = 0;
    if (_hubScroll.hasClients && _hubScroll.offset != 0) {
      _hubScroll.jumpTo(0);
    }
    _resetForKey = '$_query|$_chip|$_uncOnly|${_catAliases.join(',')}';
    _hubItems = <JavItem>[];
    _hubSeen.clear();
    _catCursor = 0;
    _visCache = null;
    _fillHub(36);
    if (_query.isEmpty &&
        (_chip == 'Latest' || _chip == 'Uncensored' || _uncOnly)) {
      _appendHub((_uncOnly || _chip == 'Uncensored')
          ? _browseCache.where((JavItem i) => i.isUncensored).toList()
          : _browseCache);
    }
    _fillHub(36);
  }

  /// Full filtered catalogue list (cached), paged by _fillHub.
  List<JavItem> _visibleAll() {
    final JavCatalogue cat = JavCatalogue.instance;
    // Cached by query+chip+catalogue size: search/filter/sort over
    // 86k rows ran on EVERY build — each live-site setState, verify
    // chip tap and gate tick re-searched the whole catalogue.
    final String key =
        '$_query|$_chip|$_uncOnly|${_catAliases.join(',')}|${identityHashCode(cat.items)}|${cat.items.length}';
    if (_visKey == key && _visCache != null) return _visCache!;
    _visKey = key;
    if (!cat.loaded) return _visCache = <JavItem>[];
    if (_query.isNotEmpty) {
      if (_catAliases.isNotEmpty) {
        // Merged tag(s): catalogue hits for EVERY variant alias,
        // deduped; Uncensored also takes every catalogue
        // uncensored-flag video (71,666), not just title matches.
        // The heavy part is built in slices off the build path
        // (_buildAliasList); until ready the list is empty and is
        // NOT cached, so the next call picks the finished list up.
        final String aKey = _aliasKeyNow();
        if (_aliasReadyKey != aKey || _aliasList == null) {
          _startAliasBuild(aKey);
          _visKey = '';
          return const <JavItem>[];
        }
        final List<JavItem> out = _aliasList!;
        return _visCache =
            _uncOnly ? out.where((JavItem i) => i.isUncensored).toList() : out;
      }
      final List<JavItem> r = cat.search(_query, limit: 5000);
      return _visCache =
          _uncOnly ? r.where((JavItem i) => i.isUncensored).toList() : r;
    }
    if (_uncOnly) {
      return _visCache =
          cat.items.where((JavItem i) => i.isUncensored).toList();
    }
    if (_chip == 'Latest') {
      return _visCache = cat.items;
    }
    if (_chip == 'Popular' || _chip == 'Most Viewed') {
      // Full order by source count via buckets (no 86k sort, no
      // 300 cap): catalogue order inside each count bucket.
      final Map<int, List<JavItem>> buckets = <int, List<JavItem>>{};
      for (final JavItem i in cat.items) {
        (buckets[i.sources.length] ??= <JavItem>[]).add(i);
      }
      final List<int> counts = buckets.keys.toList()
        ..sort((int a, int b) => b.compareTo(a));
      return _visCache = <JavItem>[
        for (final int c in counts) ...buckets[c]!
      ];
    }
    // Uncensored / Top Rated: full filtered list, paged by cursor.
    return _visCache = cat.items
        .where((JavItem i) =>
            _chip == 'Uncensored' ? i.isUncensored : i.sources.length >= 3)
        .toList();
  }

  /// Fold one live item into the hub: catalogue code merges its
  /// source + poster into that card (never a duplicate, never
  /// fewer sources); live-only appends as its own card.
  /// Returns 1 when a new card landed, 0 when folded/duplicate.
  bool _foldLiveItem(JavItem i) {
    _learnDuration(i);
    // JAV hub is the 12 javSites only: a western/adult item or
    // source (Sxyprn & co) never folds into a JAV card.
    if (!isJavSiteId(i.site)) return true;
    final JavItem? cat =
        i.code.isEmpty ? null : JavCatalogue.instance.exact(i.code);
    if (cat != null) {
      final Set<String> have = cat.sources
          .map((JavSource s) =>
              '${s.site.toLowerCase()}|${_rowUrlKey(s.url)}')
          .toSet();
      for (final JavSource s in i.sources) {
        if (isJavSiteId(s.site) &&
            have.add('${s.site.toLowerCase()}|${_rowUrlKey(s.url)}') &&
            cat.sources.length < 40) {
          cat.sources.add(s);
        }
      }
      cat.addPosterAlt(i.poster);
      return true;
    }
    return false;
  }

  /// Folds one site's whole batch, then copies the hub list only once.
  /// Order matches the old one-by-one prepend (last item on top).
  /// Returns the cards that landed, in arrival order.
  List<JavItem> _mergeLiveItems(Iterable<JavItem> items,
      {bool appendOnly = false}) {
    final List<JavItem> landed = <JavItem>[
      for (final JavItem i in items)
        if (!_foldLiveItem(i) && _hubSeen.add(_hubKeyOf(i))) i,
    ];
    if (landed.isNotEmpty) {
      // appendOnly = Verify-return refresh (problems 58/66): new
      // cards land below, so the exact cards/scroll/query the user
      // left stay put. Prepending shifted everything under them.
      _hubItems = appendOnly
          ? <JavItem>[..._hubItems, ...landed]
          : <JavItem>[...landed.reversed, ..._hubItems];
    }
    return landed;
  }

  /// Live browse-latest from all 12 JAV sites in parallel (hub
  /// open + each scroll page), merged with the catalogue above.
  Future<void> _runBrowseLive(
      {bool more = false,
      bool refresh = false,
      bool appendOnly = false}) async {
    if (!AdultGate.open || _browseRunning || _query.isNotEmpty) return;
    if (more && _browseEnd) return;
    // refresh re-fetches page 1 from every site (daily new videos
    // merged over catalogue); without it the hub was catalogue-only
    // after the first open and new uploads never appeared.
    if (!more && !refresh && _browseStarted) return;
    if (refresh) {
      _browseEnd = false;
      _browseStale = 0;
    }
    _browseRunning = true;
    _browseStarted = true;
    final int page = more ? _browsePage + 1 : 1;
    int raw = 0;
    int fresh = 0;
    try {
      await JavCatalogue.instance.load();
      await liveBrowseJav(
          enabled: AdultGate.enabledSiteIds,
          page: page,
          onSite: (LiveSiteResult r) {
        if (!mounted) return;
        raw += r.items.length;
        {
          // Mode may have changed mid-flight (search/Popular):
          // fold + cache only, never append into the wrong grid.
          final bool hubIsBrowse = _query.isEmpty &&
              (_chip == 'Latest' || _chip == 'Uncensored' || _uncOnly);
          // One url set per site batch instead of a list scan per item.
          final Set<String> cached = <String>{
            for (final JavItem x in _browseCache) x.url
          };
          if (hubIsBrowse) {
            final bool uncOnly = _uncOnly || _chip == 'Uncensored';
            final List<JavItem> landed = _mergeLiveItems(
                uncOnly
                    ? r.items.where((JavItem i) => i.isUncensored)
                    : r.items,
                appendOnly: appendOnly);
            fresh += landed.length;
            for (final JavItem i in landed) {
              if (cached.add(i.url)) _browseCache.add(i);
            }
          } else {
            for (final JavItem i in r.items) {
              final JavItem? cat = i.code.isEmpty
                  ? null
                  : JavCatalogue.instance.exact(i.code);
              if (cat != null) {
                cat.addPosterAlt(i.poster);
              } else if (cached.add(i.url)) {
                _browseCache.add(i);
                fresh++;
              }
            }
          }
          if (r.verify) {
            _VerifyState.noteVerify(r.site, _query);
            if (!_verify.any((AdultSite s) => s.id == r.site.id)) {
              _verify = <AdultSite>[..._verify, r.site];
            }
          }
        }
        _scheduleLiveRebuild();
      });
    } finally {
      _browseRunning = false;
      if (mounted) {
        _browsePage = page;
        // End only on a truly empty page, or two stale pages
        // (every hit already known) — never after a few cards.
        // Folded-into-catalogue live hits are still live
        // sites answering: end only when sites return
        // nothing, never because every code was already
        // catalogued (that killed live browse after 2 pages).
        if (raw == 0) {
          if (++_browseStale >= 2) _browseEnd = true;
        } else {
          _browseStale = 0;
        }
        _scheduleLiveRebuild();
      }
    }
  }

  Future<void> _runLive({bool more = false, bool appendOnly = false}) async {
    if (!AdultGate.open) return;
    // Submit before the debounce fires must search the typed text, not
    // the previous query still sitting in _query.
    final String q = _search.text.trim();
    // Category mode has no search text (old hub): the picked
    // tag(s) in _catNames drive the live lane below.
    if ((q.isEmpty && _catNames.isEmpty) || _liveRunning) return;
    if (more && _liveMoreEnd) return;
    _liveRunning = true;
    _query = _catNames.isNotEmpty ? _catNames.join(', ') : q;
    final int gen = more ? _liveGen : ++_liveGen;
    final int page = more ? _livePage + 1 : 1;
    int raw = 0;
    int fresh = 0;
    setState(() {
      _liveBusy = true;
      _liveDone = false;
      if (!more) {
        _verify = <AdultSite>[];
        _livePage = 1;
        _liveMoreEnd = false;
        _liveStale = 0;
      }
    });
    try {
      // Catalogue first: folding live hits needs exact() ready, or
      // a 1-source live duplicate shadows the catalogue card.
      await JavCatalogue.instance.load();
      if (!mounted || gen != _liveGen) return;
      if (!more &&
          _resetForKey != '$_query|$_chip|$_uncOnly|${_catAliases.join(',')}') {
        // Submit without debounce: hub still holds the old list.
        setState(() {
          _resetHub();
        });
      }
      if (_catNames.isNotEmpty) {
        // Category: website tag/category pages only (old
        // jvtPage/jvgFetch), one lane — no alias search fan-out.
        await liveCategoryJav(_catNames,
            aliases: _catAliases,
            enabled: AdultGate.enabledSiteIds,
            page: page,
            onSite: (LiveSiteResult r) {
          if (!mounted || gen != _liveGen) return;
          raw += r.items.length;
          fresh += _mergeLiveItems(r.items, appendOnly: appendOnly).length;
          if (!more && r.verify) {
            _VerifyState.noteVerify(r.site, _query);
            if (!_verify.any((AdultSite s) => s.id == r.site.id)) {
              _verify = <AdultSite>[..._verify, r.site];
            }
          }
          _scheduleLiveRebuild();
        });
      } else {
        await liveSearchJav(q,
                enabled: AdultGate.enabledSiteIds,
                page: page,
                onSite: (LiveSiteResult r) {
              // Stale query results must not append under a newer query.
              if (!mounted || gen != _liveGen) return;
              raw += r.items.length;
              fresh +=
                  _mergeLiveItems(r.items, appendOnly: appendOnly).length;
              if (!more && r.verify) {
                _VerifyState.noteVerify(r.site, q);
                if (!_verify.any((AdultSite s) => s.id == r.site.id)) {
                  _verify = <AdultSite>[..._verify, r.site];
                }
              }
              _scheduleLiveRebuild();
            });
      }
    } finally {
      if (gen == _liveGen) _liveRunning = false;
      if (mounted && gen == _liveGen) {
        setState(() {
          _liveBusy = false;
          _liveDone = true;
          if (more) {
            _livePage = page;
            // A page whose hits all folded into catalogue cards is
            // NOT the end (that bug stopped search after a few
            // videos): end on empty, or two stale pages in a row.
            if (raw == 0) {
              if (++_liveStale >= 2) _liveMoreEnd = true;
            } else {
              _liveStale = 0;
            }
          }
        });
      }
    }
  }

  void _push(Widget w) {
    _searchFocus.unfocus();
    pushOnce(context, opaqueRoute<void>((_) => w));
  }

  // Visible-card list, rebuilt only when the hub list (or the admin
  // hide list) changes — not on every setState / live-site result.
  List<JavItem>? _shownSrc;
  int _shownLen = -1;
  Object? _shownHides;
  List<JavItem> _shownCache = <JavItem>[];
  bool _shownOk(JavItem it) =>
      (it.code.isNotEmpty || _cardTitle(it).isNotEmpty) &&
      !_itemHidden(it);
  List<JavItem> _shownItems(List<JavItem> items) {
    if (identical(items, _shownSrc) &&
        identical(_shownHides, hides.value)) {
      if (items.length == _shownLen) return _shownCache;
      if (items.length > _shownLen) {
        // Append-only growth (catalogue/live pages; a reset swaps
        // in a fresh list, so identity changes): filter only the
        // new tail instead of re-scanning every card already shown
        // on each 60-card page. Existing entries cannot change
        // verdict: live merge only adds sources/posterAlt, and a
        // hide-list change breaks the identity check above.
        for (int i = _shownLen; i < items.length; i++) {
          if (_shownOk(items[i])) _shownCache.add(items[i]);
        }
        _shownLen = items.length;
        return _shownCache;
      }
    }
    _shownSrc = items;
    _shownLen = items.length;
    _shownHides = hides.value;
    return _shownCache = items.where(_shownOk).toList();
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    // ModalRoute dependency: isCurrent flipping on push/pop
    // rebuilds the hub, which is the back-from-video moment.
    final bool hubCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    _hubCovered = !hubCurrent;
    if (!hubCurrent && _searchFocus.hasFocus) {
      // Card/detail opened over the hub (not every card tap
      // goes through _push): drop search focus while covered
      // so returning does not reveal the field and scroll
      // the hub back to the top.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _searchFocus.unfocus();
      });
    }
    if (hubCurrent && _hubSavedOffset > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _hubCovered || !_hubScroll.hasClients) return;
        final ScrollPosition pos = _hubScroll.position;
        // Only correct a reset-to-top; a live position the
        // user is actually scrolling is never yanked.
        if (pos.pixels < 1 && _hubSavedOffset > 1) {
          pos.jumpTo(_hubSavedOffset.clamp(0, pos.maxScrollExtent));
        }
      });
    }
    final JavCatalogue cat = JavCatalogue.instance;
    final List<JavItem> items = _hubItems;
    // Actress / studio top hits, cached per query: the actress loop
    // lowercased every name (and the query) on every hub build.
    if (_query.length >= 3 && _catAliases.isEmpty && cat.loaded) {
      final String key = '$_query|${cat.items.length}';
      if (_hitKey != key) {
        _hitKey = key;
        _actressHit = '';
        _studioHit = '';
        final String ql = _query.toLowerCase();
        for (final MapEntry<String, int> e in cat.actresses()) {
          if (e.key.toLowerCase() == ql) {
            _actressHit = e.key;
            break;
          }
        }
        final String up = _query.toUpperCase();
        if (cat.hasPrefix(up)) _studioHit = up;
      }
    } else {
      _hitKey = '';
      _actressHit = '';
      _studioHit = '';
    }
    final String actressHit = _actressHit;
    final String studioHit = _studioHit;
    return Scaffold(
      // No own background: canonical navy (OnairBackground brand
      // gradient, so the white hub text reads in light mode too).
      backgroundColor: Colors.transparent,
      body: OnairBackground(
        brand: true,
        child: DefaultTextStyle.merge(
        style: const TextStyle(color: Color(0xFFF4EEFA)),
        // Whole hub scrolls up entirely: banner/search/AI/Verify
        // are slivers, nothing pinned over content (Ruposh video
        // 2026-12-24 00:00).
        child: CustomScrollView(
        controller: _hubScroll,
        keyboardDismissBehavior:
            ScrollViewKeyboardDismissBehavior.onDrag,
        // 300, not 800 (Part1/94-98): 800 built ~5 offscreen
        // grid rows whose posters competed with the visible
        // actress/Shorts/Latest cards for the same line.
        cacheExtent: 300,
        slivers: <Widget>[
          SliverToBoxAdapter(
            child: Column(children: <Widget>[
          // Old .jh-top: cherry/moon/pagoda banner, back circle,
          // JAV wordmark + bell/gear, search pill over the art.
          Container(
            width: double.infinity,
            decoration: BoxDecoration(
              image: DecorationImage(
                image: MemoryImage(_javBannerBytes),
                fit: BoxFit.cover,
                // Old background: center 24%/cover.
                alignment: const Alignment(0, -0.52),
              ),
            ),
            child: Container(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: <Color>[Color(0x00070D1F), OnairGlass.deepBase],
                  stops: <double>[0.66, 1],
                ),
              ),
              padding: EdgeInsets.fromLTRB(
                  9, MediaQuery.of(context).padding.top + 60, 9, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  // One bar like old .jh-bar (height 23, wordmark
                  // 22.5): back + small wordmark + bell/gear in a
                  // single row, not two tall rows (Ruposh 23:59:
                  // wordmark/banner still much bigger than old).
                  Row(children: <Widget>[
                    _jhCircle(Icons.chevron_left, () async {
                      if (!await Navigator.of(context).maybePop()) {
                        shellBackRequest?.call();
                      }
                    }),
                    const SizedBox(width: 8),
                    Image.memory(_javLogoBytes, height: 22),
                    const Spacer(),
                    _jhCircle(Icons.notifications_none, () {
                      // Bell = newest JAV (old hub Latest): clear any
                      // search so the grid below is the latest list.
                      _liveGen++;
                      _liveRunning = false;
                      setState(() {
                        _chip = 'Latest';
                        _query = '';
                        _catNames = <String>[];
                        _catAliases = <String>[];
                        _catSel = 'All';
                        _search.clear();
                        _resetHub();
                      });
                      _runBrowseLive(refresh: true);
                      // 102: fixed full-width banner sat over the
                      // bottom cards until it timed out. Floating,
                      // safe-area margined, closeable/swipeable,
                      // short-lived; a repeat tap replaces it.
                      ScaffoldMessenger.of(context)
                        ..hideCurrentSnackBar()
                        ..showSnackBar(SnackBar(
                          content: Text(tr('Latest JAV videos')),
                          behavior: SnackBarBehavior.floating,
                          margin: EdgeInsets.fromLTRB(12, 0, 12,
                              MediaQuery.of(context).padding.bottom +
                                  12),
                          showCloseIcon: true,
                          dismissDirection:
                              DismissDirection.horizontal,
                          duration: const Duration(seconds: 2),
                        ));
                    }),
                    const SizedBox(width: 8),
                    _jhCircle(Icons.settings_outlined,
                        () => _openAdultSettings(context)),
                  ]),
                  const SizedBox(height: 12),
                TextField(
                  controller: _search,
                  focusNode: _searchFocus,
                  onTapOutside: (_) => _searchFocus.unfocus(),
                  decoration: InputDecoration(
                    // Shorter hint + smaller type + compact icons
                    // (93): the long hint truncated behind the
                    // prefix/filter icons on a phone-width pill.
                    hintText: _uiText('Search actress, studio, code…',
                        'অভিনেত্রী, স্টুডিও, কোড খুঁজুন…',
                        '女優・スタジオ・コード検索…'),
                    hintStyle: const TextStyle(
                        color: Colors.white54, fontSize: 13.5),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 4, vertical: 13),
                    prefixIconConstraints: const BoxConstraints(
                        minWidth: 40, minHeight: 40),
                    suffixIconConstraints: const BoxConstraints(
                        minWidth: 36, minHeight: 40),
                    filled: true,
                    fillColor: const Color(0x8C280A32),
                    prefixIcon: const Icon(Icons.search, color: Colors.white70),
                    border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(24),
                        borderSide: const BorderSide(
                            color: Color(0x59FF50C8))),
                    enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(24),
                        borderSide: const BorderSide(
                            color: Color(0x59FF50C8))),
                    focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(24),
                        borderSide: const BorderSide(
                            color: Color(0xFFFF2FB3))),
                    suffixIcon: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        if (_search.text.isNotEmpty)
                          IconButton(
                            tooltip: 'Clear',
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                                minWidth: 36, minHeight: 40),
                            icon: const Icon(Icons.close, color: Colors.white70),
                            onPressed: () {
                              _debounce?.cancel();
                              _liveGen++;
                              _liveRunning = false;
                              _search.clear();
                              setState(() {
                                _query = '';
                                _catNames = <String>[];
                                _catAliases = <String>[];
                                _catSel = 'All';
                                _liveBusy = false;
                                _liveDone = false;
                                _verify = <AdultSite>[];
                                _verifyOpened.clear();
                                _resetHub();
                              });
                              _runBrowseLive(refresh: true);
                            },
                          ),
                        IconButton(
                          tooltip: tr('Filters'),
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                              minWidth: 36, minHeight: 40),
                          icon: Icon(Icons.tune,
                              color: _uncOnly ? const Color(0xFFFF2FB3) : Colors.white70),
                          onPressed: _openFilter,
                        ),
                      ],
                    ),
                  ),
                  onChanged: (String v) {
                    if (v.isEmpty != _searchWasEmpty) {
                      _searchWasEmpty = v.isEmpty;
                      setState(() {});
                    }
                    _debounce?.cancel();
                    _debounce =
                        Timer(const Duration(milliseconds: 250), () {
                      if (mounted) {
                        _liveGen++;
                        _liveRunning = false;
                        setState(() {
                          _catNames = <String>[];
                          _catAliases = <String>[];
                          _catSel = 'All';
                          _query = v.trim();
                          // Catalogue search is instant, but the
                          // live lane has not run for this text:
                          // keep Checking until it finishes, never
                          // flash not-found between keystrokes.
                          _liveBusy = _query.isNotEmpty;
                          _liveDone = false;
                          _verify = <AdultSite>[];
                          _verifyOpened.clear();
                          _resetHub();
                        });
                        if (_query.isNotEmpty) {
                          _runLive();
                        } else {
                          _runBrowseLive(refresh: true);
                        }
                      }
                    });
                  },
                  onSubmitted: (_) {
                    _searchFocus.unfocus();
                    _runLive();
                  },
                ),
                ],
              ),
            ),
          ),
          if (_query.isEmpty) ...<Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
              child: InkWell(
                onTap: () => _push(const JavAiScreen()),
                borderRadius: BorderRadius.circular(18),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  decoration: BoxDecoration(
                    color: const Color(0xFF2A0A2E),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: const Color(0x59FF50C8)),
                  ),
                  child: Row(children: <Widget>[
                    Container(
                      width: 44,
                      height: 44,
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(colors: <Color>[
                          Color(0xFFFF2FB3), Color(0xFFC4128A)]),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(Icons.auto_awesome,
                          color: Colors.white, size: 22),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                        child: ValueListenableBuilder<int>(
                      valueListenable: _aiLine,
                      builder: (BuildContext c, int line, Widget? w) =>
                          AnimatedSwitcher(
                      duration: const Duration(milliseconds: 400),
                      // Sequential, never blended (85): the default
                      // crossfade stacked old+new tagline text into
                      // one ghosted double line for 400ms.
                      switchOutCurve: const Interval(0, 0.45),
                      switchInCurve: const Interval(0.55, 1),
                      // Top-aligned stack: a 2-line tagline grows
                      // the box instead of clipping mid-switch.
                      layoutBuilder: (Widget? cur, List<Widget> prev) =>
                          Stack(alignment: Alignment.centerLeft,
                              children: <Widget>[...prev, if (cur != null) cur]),
                      child: Text(
                        <String>[
                          _uiText('Not sure which JAV to watch? Ask me 🫦',
                              'বুঝতে পারছো না কোন JAV দেখবে? আমাকে জিজ্ঞেস করো 🫦',
                              'どのJAVを観るか迷ってる？聞いて 🫦'),
                          _uiText('Tell me the story, I will find the code',
                              'কাহিনীটা বলো, আমি কোড খুঁজে দিচ্ছি',
                              'ストーリーを言って、コードを探すよ'),
                          _uiText(
                              'Uncensored, amateur, married wife — whatever you want, just say it',
                              'আনসেন্সরড, অ্যামেচার, বিবাহিত স্ত্রী — যা চাও শুধু বলো',
                              '無修正、アマチュア、人妻 ― 何でも言って'),
                          _uiText('Ask me — chat to find your video',
                              'আমাকে জিজ্ঞেস করো — কথা বললেই ভিডিও খুঁজে দেব',
                              '聞いて ― チャットで動画を探すよ'),
                        ][line],
                        key: ValueKey<int>(line),
                        maxLines: 3,
                        softWrap: true,
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14.5,
                            height: 1.25,
                            fontWeight: FontWeight.w700),
                      ),
                    ))),
                    const Icon(Icons.chevron_right, color: Colors.white70),
                  ]),
                ),
              ),
            ),
          ],
          // ONE reserved Verify slot (95): the SupJav row / Verify
          // chips used to insert above Studios when a blocked site
          // registered mid-scroll, pushing every row below down
          // (first Studios tile cut mid-push) and collapsing again
          // when cleared. The slot is always 56 high; the row or
          // the chips fill it in place, clearing leaves it empty —
          // Studios never moves. SupJav row only when SupJav truly
          // answered blocked, is not verified, and is not already
          // a chip; row + other chips = chips with SupJav first.
          SizedBox(
            height: 56,
            child: ValueListenableBuilder<int>(
              valueListenable: _VerifyState.rev,
              builder: (BuildContext c, int rev, Widget? w) {
                final AdultSite sup = javSites
                    .firstWhere((AdultSite s) => s.id == 'supjav');
                final bool supRow = _query.isEmpty &&
                    _VerifyState.blocked.containsKey('supjav') &&
                    !_VerifyState.isOk('supjav') &&
                    !_verify.any((AdultSite s) => s.id == 'supjav');
                final bool hasChips = _verify.any((AdultSite s) =>
                    s.id != 'hqporner' &&
                s.id != 'javmost' &&
                s.id != 'porntrex' &&
                !_VerifyState.isOk(s.id));
                if (hasChips) {
                  return Align(
                    alignment: Alignment.centerLeft,
                    child: _verifyChips(
                        supRow
                            ? <AdultSite>[sup, ..._verify]
                            : _verify,
                        _verifyOpened, _query, () async {
                      if (_query.isNotEmpty) {
                        await _runLive(appendOnly: true);
                      } else {
                        _browseStarted = false;
                        _browseEnd = false;
                        _browseStale = 0;
                        await _runBrowseLive(refresh: true, appendOnly: true);
                      }
                    }),
                  );
                }
                if (!supRow) return const SizedBox.shrink();
                final bool checking =
                    _VerifyState.checking.contains('supjav');
                final bool still =
                    _VerifyState.stillBlocked.contains('supjav');
                return Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  child: InkWell(
                    onTap: checking
                        ? null
                        : () {
                            if (AdultGate.open) {
                              _VerifyState.openVerify(sup, '');
                            }
                          },
                    child: Row(children: <Widget>[
                      Checkbox(
                        value: checking,
                        onChanged: checking
                            ? null
                            : (bool? v) {
                                if (AdultGate.open) {
                                  _VerifyState.openVerify(sup, '');
                                }
                              },
                      ),
                      Expanded(
                          child: Text(
                        checking
                            ? tr('Checking SupJav…')
                            : still
                                ? tr('Still blocked') +
                                    ' — ' +
                                    tr('Verify · SupJav')
                                : tr('Please complete the human verification to get started') +
                                    ' — ' +
                                    tr('Verify · SupJav'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      )),
                    ]),
                  ),
                );
              },
            ),
          ),
          if (actressHit.isNotEmpty)
            ListTile(
              leading: const CircleAvatar(child: Icon(Icons.person)),
              title: Text(actressHit),
              subtitle: const Text('Actress profile'),
              onTap: () => _push(ActressProfileScreen(
                  name: actressHit, javTheme: true)),
            ),
          if (studioHit.isNotEmpty)
            ListTile(
              leading: CircleAvatar(child: Text(studioHit[0])),
              title: Text(studioHit),
              subtitle: const Text('Studio'),
              onTap: () => _push(StudioVideosScreen(prefix: studioHit)),
            ),
            ])),
          // Catalogue still parsing: Studios/Actresses/Shorts do
          // not need it, so the whole hub must not sit behind one
          // big spinner (video: banner+AI+Verify, then spinner,
          // rows nowhere). Only the videos grid waits, below.
          if (_query.isNotEmpty && !cat.loaded && items.isEmpty)
            const SliverFillRemaining(
                hasScrollBody: false,
                child: Center(child: CircularProgressIndicator()))
          else if (_query.isNotEmpty && items.isEmpty)
            SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                    child: _liveBusy || !_liveDone
                        ? const Column(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              CircularProgressIndicator(),
                              SizedBox(height: 12),
                              Text('Checking…'),
                            ],
                          )
                        : Text(tr('Not found') + ': "$_query"')))
          else if (_query.isNotEmpty) ...<Widget>[
            _gridSliver(context, _shownItems(items), prefiltered: true),
            _hubFooter(),
          ] else ...<Widget>[
            SliverToBoxAdapter(
                child: Column(children: <Widget>[
              _hubRow(
                  context,
                  tr('Studios'),
                  tr('See All'),
                  () => _push(const JavStudiosScreen()),
                  ValueListenableBuilder<int>(
                      valueListenable: JavCatalogue.instance.logoTick,
                      builder: (BuildContext c, int tick, Widget? child) =>
                          _studioTiles(context))),
              _hubRow(context, tr('Actresses'), tr('See All'),
                  // JAV hub See All = JAV actresses only, JAV theme
                  // (old app) — never the generic all-Stars page.
                  () => _push(const ActressesScreen(javOnly: true)),
                  _actressTiles(context)),
              _hubRow(context, tr('Shorts'), 'VIEW ALL',
                  _openAllShorts, _shortTiles(context, items)),
              KeyedSubtree(key: _videosKey, child: _sortTabs(context)),
              KeyedSubtree(
                  key: _browseKey, child: _categoryChips(context)),
            ])),
            if (!cat.loaded && items.isEmpty)
              const SliverToBoxAdapter(
                  child: Padding(
                      padding: EdgeInsets.symmetric(vertical: 36),
                      child: Center(
                          child: CircularProgressIndicator())))
            else ...<Widget>[
              _gridSliver(context, _shownItems(items),
                  wide: true, prefiltered: true),
              _hubFooter(),
            ],
          ],
        ],
        ),
        ),
      ),
    );
  }


  /// Infinite-scroll footer: building it (near bottom / short
  /// content) triggers the next catalogue+live page; spinner
  /// while more can come, end text only when catalogue AND live
  /// pages are both truly exhausted.
  Widget _hubFooter() {
    final bool exhausted = _hubExhausted;
    return SliverToBoxAdapter(
      child: _HubFooter(
        key: const ValueKey<String>('hubfoot'),
        exhausted: exhausted,
        onVisible: _loadMoreHub,
        tick:
            '${_hubItems.length}:$_catCursor:$_livePage:$_browsePage:$exhausted',
      ),
    );
  }

  Widget _jhCircle(IconData icon, VoidCallback onTap) => InkWell(
        onTap: onTap,
        customBorder: const CircleBorder(),
        child: Container(
          width: 34,
          height: 34,
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.1),
            shape: BoxShape.circle,
          ),
          child: Icon(icon, color: Colors.white, size: 19),
        ),
      );

  void _openFilter() {
    showModalBottomSheet<void>(
      context: context,
      builder: (BuildContext c) => StatefulBuilder(
        builder: (BuildContext c, StateSetter setSheet) => Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
          child: Column(mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(tr('Filters'),
                    style: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.w800)),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(tr('Uncensored only')),
                  value: _uncOnly,
                  onChanged: (bool v) {
                    setSheet(() {});
                    setState(() { _uncOnly = v; _resetHub(); });
                    _runBrowseLive(refresh: true);
                  },
                ),
              ]),
        ),
      ),
    );
  }

  Widget _hubRow(BuildContext context, String title, String seeAll,
      VoidCallback onSeeAll, Widget child) {
    // Old .jh-sec panel: translucent, pink border, pink bar title.
    // RepaintBoundary (101): the Studios marquee and loading
    // shimmers repaint continuously; without a boundary each
    // repaint dragged the whole header sliver with it.
    return RepaintBoundary(
        child: Container(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      padding: const EdgeInsets.fromLTRB(0, 8, 0, 6),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0x2EFF50C8)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 8, 6),
              child: Row(children: <Widget>[
                Container(width: 4, height: 20,
                    color: const Color(0xFFFF2FB3)),
                const SizedBox(width: 8),
                if (title == tr('Shorts')) ...<Widget>[
                  Container(
                    width: 24, height: 24,
                    decoration: BoxDecoration(
                        color: const Color(0xFFE50914),
                        borderRadius: BorderRadius.circular(6)),
                    child: const Icon(Icons.play_arrow,
                        color: Colors.white, size: 17),
                  ),
                  const SizedBox(width: 7),
                ],
                Expanded(child: Text(title,
                    style: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.w800,
                        color: Colors.white))),
                TextButton(
                    onPressed: onSeeAll,
                    child: Text(seeAll == 'VIEW ALL' ? 'VIEW ALL →' : seeAll,
                        style: TextStyle(
                            color: seeAll == 'VIEW ALL'
                                ? const Color(0xFFFF3B47)
                                : const Color(0xFFFF8AD8),
                            letterSpacing: seeAll == 'VIEW ALL' ? 0.5 : 0,
                            fontSize: seeAll == 'VIEW ALL' ? 12.5 : 13,
                            fontWeight: seeAll == 'VIEW ALL'
                                ? FontWeight.w800
                                : FontWeight.w400))),
              ]),
            ),
            child,
          ]),
        ));
  }

  // JAV studios: old JVH_STU_ORD/JVH_LOGO seed (996/647).

  Widget _javStudioLogo(String name, {bool priority = false}) {
    final JavCatalogue cat = JavCatalogue.instance;
    final String url = cat.javStudioLogoFor(name);
    final String bgHex = cat.javStudioLogoBg[name] ?? '';
    Color bg = const Color(0xFF2A0A16);
    if (bgHex.startsWith('#') && bgHex.length == 7) {
      final int? n = int.tryParse(bgHex.substring(1), radix: 16);
      if (n != null) bg = Color(0xFF000000 | n);
    }
    // Plain-text tile (no exact logo): the name inside IS the
    // tile, shrunk to fit on up to 3 lines — 'Tameike Goro…'
    // truncated at 13px in the 84px tile (93).
    Widget letter(Color ink) => Padding(
        padding: const EdgeInsets.all(6),
        child: Center(
            child: FittedBox(
                fit: BoxFit.scaleDown,
                child: SizedBox(
                    width: 72,
                    child: Text(name,
                        maxLines: 3,
                        textAlign: TextAlign.center,
                        softWrap: true,
                        style: TextStyle(
                            color: ink,
                            fontSize: 14,
                            height: 1.15,
                            fontWeight: FontWeight.w900))))));
    if (url.isEmpty) {
      return Container(
        width: double.infinity,
        height: double.infinity,
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: Colors.white24),
        ),
        child: letter(_letterInk(bg)),
      );
    }
    return _exactLogoImage(url, letter,
        bg: bg, radius: 16, border: Colors.white24, priority: priority);
  }

  Widget _studioTiles(BuildContext context) {
    // Old hub: first 24 of JVH_STU_ORD with exact JVH_LOGO logos.
    final List<String> tiles =
        JavCatalogue.instance.javStudios.take(24).toList();
    if (tiles.isEmpty) {
      return const SizedBox(
          height: 72,
          child: Center(
              child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2.4))));
    }
    // Old JAV hub marquee: single row, right-to-left, 24px/s
    // (data-d=1, data-v=24), looping with duplicated tiles.
    return MarqueeRow(
      height: 72,
      direction: 1,
      speed: 24,
      itemWidth: 80,
      itemCount: tiles.length,
      itemBuilder: (BuildContext c, int i) => Padding(
          padding: const EdgeInsets.only(right: 10),
          child: InkWell(
            onTap: () => _push(JavStudioVideosScreen(name: tiles[i])),
            // Logo fills the whole tile (93): the name printed
            // below duplicated the plain-text tile's own name
            // and truncated long studio names.
            child: SizedBox(
              width: 70,
              height: 72,
              child: _javStudioLogo(tiles[i], priority: i < 5),
            ),
          ),
        ),
    );
  }

  Widget _actressTiles(BuildContext context) {
    // 18 actresses from the real Worker stars feed only. The old
    // catalogue-title fill invented fake actress names here too
    // when the feed failed; an honest loading label instead.
    final List<List<String>> tiles = <List<String>>[
      for (final StarItem st in _hubStars)
        <String>[st.name, st.photo, st.photoFallback],
    ];
    // 103: name box is a fixed two-line height (below), so the
    // row height is exact at any text scale instead of names
    // wrapping 1-vs-2 lines unevenly inside a fixed 104.
    final double nameH =
        MediaQuery.textScalerOf(context).scale(11) * 2 * 1.3;
    final double rowH = 62 + nameH;
    if (tiles.isEmpty) {
      // Same height as the loaded row: no layout jump when the
      // stars feed lands.
      return SizedBox(
          height: rowH,
          child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 14),
              child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text('Actresses loading…'))));
    }
    return SizedBox(
      height: rowH,
      child: ListView.builder(
        scrollDirection: Axis.horizontal,
        // Visible circles only (Part1/94): the default cache
        // built offscreen circles whose photos queued ahead
        // of the ones on screen.
        cacheExtent: 0,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        itemCount: tiles.length,
        itemBuilder: (BuildContext c, int i) {
          final String name = tiles[i][0];
          final StarItem star = _hubStars[i];
          return Padding(
            padding: const EdgeInsets.only(right: 12),
            child: InkWell(
              onTap: () => _push(ActressProfileScreen(
                  name: name, star: star, javTheme: true)),
              child: SizedBox(
                width: 68,
                child: Column(children: <Widget>[
                  Container(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                          color: const Color(0xFFFF2FB3), width: 2),
                    ),
                    // Real DP chain over the letter disc:
                    // _starPhoto = photo -> fallback (each direct
                    // Referer+UA -> proxy) + TMDB when seed empty,
                    // with _ChainImage retry; bare CircleAvatar
                    // showed a sada/white circle while loading or
                    // on a hotlink 403. Key forces a fresh state
                    // when the row element is reused for another
                    // actress (no stale photo/TMDB lookup).
                    child: ClipOval(
                      key: ValueKey<String>('hubact:$name'),
                      child: SizedBox(
                        width: 52,
                        height: 52,
                        child: _starPhoto(star, cacheWidth: 192),
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
SizedBox(
                    height: nameH,
                    child: Text(name,
                        maxLines: 2,
                        textAlign: TextAlign.center,
                        softWrap: true,
                        overflow: TextOverflow.ellipsis,
                        strutStyle: const StrutStyle(
                            fontSize: 10.5,
                            height: 1.3,
                            forceStrutHeight: true),
                        style: const TextStyle(
                            fontSize: 10.5, height: 1.3)),
                  ),
                ]),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _shortTiles(BuildContext context, List<JavItem> items) {
    // Javtiful vertical reel cards with real short thumbnails
    // (old hub). Loading / honest Retry — never catalogue posters.
    if (_hubShorts.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: _hubShortsBusy
            ? const Row(children: <Widget>[
                SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2.5)),
                SizedBox(width: 10),
                Text('Shorts loading…'),
              ])
            : Row(children: <Widget>[
                const Expanded(child: Text('Shorts could not load')),
                TextButton.icon(
                  onPressed: _loadHubShorts,
                  icon: const Icon(Icons.refresh, size: 16),
                  label: const Text('Retry'),
                ),
              ]),
      );
    }
    final List<JavItem> shown = _hubShorts.take(16).toList(); // old HUB_CAP
    return _HubShortsRow(
      items: shown,
      onOpen: (int i) =>
          _push(JavShortsScreen(initialItems: shown, startIndex: i)),
    );
  }

  Widget _sortTabs(BuildContext context) {
    const List<String> tabs = <String>[
      'Latest', 'Popular', 'Most Viewed', 'Top Rated'
    ];
    // 103: a plain Row cut the last tab off the right edge
    // (worse in Bangla/Japanese labels / large text scale).
    // Same look, horizontally scrollable with end padding so
    // the last tab is fully reachable, never clipped.
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      child: Row(
        children: <Widget>[
          for (final String t in tabs)
            Padding(
              padding: const EdgeInsets.only(right: 18),
              child: InkWell(
                onTap: () {
                  setState(() {
                    _chip = t;
                    _resetHub();
                  });
                  if (t == 'Latest' || t == 'Uncensored') {
                    _runBrowseLive(refresh: true);
                  }
                },
                child: Container(
                  padding: const EdgeInsets.only(bottom: 6),
                  decoration: BoxDecoration(
                    border: Border(
                        bottom: BorderSide(
                            color: _chip == t
                                ? const Color(0xFFFF2FB3)
                                : Colors.transparent,
                            width: 2)),
                  ),
                  child: Text(tr(t),
                      maxLines: 1,
                      softWrap: false,
                      style: TextStyle(
                          fontSize: 14,
                          fontWeight: _chip == t
                              ? FontWeight.w800
                              : FontWeight.w500,
                          color: _chip == t
                              ? Colors.white
                              : Colors.white60)),
                ),
              ),
            ),
        ],
      ),
    );
  }

  String _catSel = 'All';

  /// Select merged tag(s): catalogue alias list + each website's
  /// OWN tag/category page (old app), never a text search for
  /// the tag word and never written into the search box.
  void _selectJavTags(List<String> names) {
    if (names.isEmpty) return;
    final Map<String, _JavTag> byName = <String, _JavTag>{
      for (final _JavTag t in _javTags) t.name: t
    };
    final List<String> aliases = <String>[];
    for (final String n in names) {
      if (!aliases.contains(n)) aliases.add(n);
      for (final String a in byName[n]?.aliases ?? const <String>[]) {
        if (!aliases.contains(a)) aliases.add(a);
      }
    }
    final String label = names.join(', ');
    // Old hub: picking a category does not type it into search.
    _search.clear();
    setState(() {
      _catNames = List<String>.of(names);
      // Fan-out cap: canonical names first, then shortest
      // variants (broadest: MR/Mosaic before long LTX forms);
      // catalogue uses the same capped alias list.
      final List<String> variants = aliases.skip(names.length).toList()
        ..sort((String a, String b) => a.length.compareTo(b.length));
      _catAliases = <String>[...names, ...variants].take(12).toList();
      _catSel = names.length == 1 ? names.first : '';
      _query = label;
      _liveBusy = true;
      _liveDone = false;
      _verify = <AdultSite>[];
      _resetHub();
    });
    _runLive();
  }

  Future<void> _openJavCategories() async {
    final List<String>? picked =
        await Navigator.of(context).push<List<String>>(
      MaterialPageRoute<List<String>>(
          builder: (_) => const _JavCategoriesScreen()),
    );
    if (!mounted || picked == null || picked.isEmpty) return;
    _selectJavTags(picked);
  }

  Widget _categoryChips(BuildContext context) {
    // All + Categories + 4,390 merged tags, lazy builder: only
    // visible chips build, thousands never build at once.
    final List<_JavTag> tags = _javTags;
    return SizedBox(
      height: 42,
      child: ListView.builder(
        scrollDirection: Axis.horizontal,
        cacheExtent: 0,
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 2),
        itemCount: tags.length + 2,
        itemBuilder: (BuildContext c, int i) {
          final String label =
              i == 0 ? 'All' : i == 1 ? 'Categories' : tags[i - 2].name;
          final bool sel = _catSel == label;
          return Padding(
            padding: const EdgeInsets.only(right: 8),
            child: ActionChip(
              avatar: i == 1
                  ? const Icon(Icons.grid_view_rounded,
                      size: 16, color: Color(0xFFFF8FD8))
                  : null,
              label: Text(tr(label),
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis),
              backgroundColor:
                  sel ? const Color(0xFFFF2FB3) : const Color(0xFF1A0A20),
              labelStyle: TextStyle(
                  color: sel ? Colors.white : const Color(0xFFDDDDDD)),
              side: const BorderSide(color: Color(0x4DFF50C8)),
              onPressed: () {
                if (i == 1) {
                  _openJavCategories();
                  return;
                }
                if (i == 0) {
                  setState(() {
                    _catSel = 'All';
                    _catNames = <String>[];
                    _catAliases = <String>[];
                    _query = '';
                    _search.clear();
                    _resetHub();
                  });
                  _runBrowseLive(refresh: true);
                  return;
                }
                _selectJavTags(<String>[label]);
              },
            ),
          );
        },
      ),
    );
  }

}


/// Full JAV Categories page (old app): search box substring
/// filter over the 4,390 merged tags (alias text matches too,
/// canonical shown once), 2-column chips, 60 per scroll batch
/// (lazy builder — thousands of chips never build at once),
/// multi-select + Search(n)/Clear.
class _JavCategoriesScreen extends StatefulWidget {
  const _JavCategoriesScreen();
  @override
  State<_JavCategoriesScreen> createState() => _JavCategoriesState();
}

class _JavCategoriesState extends State<_JavCategoriesScreen> {
  final TextEditingController _q = TextEditingController();
  final ScrollController _scroll = ScrollController();
  final Set<String> _sel = <String>{};
  List<_JavTag> _filtered = _javTags;
  int _visible = 60;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() {
      if (_scroll.hasClients &&
          _scroll.position.extentAfter < 600 &&
          _visible < _filtered.length) {
        setState(() => _visible += 60);
      }
    });
  }

  @override
  void dispose() {
    _q.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _filter(String v) {
    final String q = v.trim().toLowerCase();
    setState(() {
      _visible = 60;
      _filtered = q.isEmpty
          ? _javTags
          : _javTags
              .where((_JavTag t) =>
                  t.name.toLowerCase().contains(q) ||
                  t.aliases.any((String a) => a.toLowerCase().contains(q)))
              .toList();
    });
  }

  @override
  Widget build(BuildContext context) => _gateGuard(() => Scaffold(
        backgroundColor: const Color(0xFF12041A),
        appBar: AppBar(
          backgroundColor: const Color(0xFF12041A),
          foregroundColor: Colors.white,
          title: Text(tr('Categories')),
        ),
        body: Column(children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 6, 14, 10),
            child: TextField(
              controller: _q,
              style: const TextStyle(color: Colors.white),
              decoration: InputDecoration(
                hintText: tr('Search categories'),
                hintStyle: const TextStyle(color: Colors.white54),
                prefixIcon: const Icon(Icons.search, color: Colors.white70),
                suffixIcon: _q.text.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.close, color: Colors.white70),
                        onPressed: () {
                          _q.clear();
                          _filter('');
                        },
                      ),
                filled: true,
                fillColor: const Color(0xFF1E0A2A),
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                    borderSide: const BorderSide(color: Color(0x66FF50C8))),
                enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                    borderSide: const BorderSide(color: Color(0x66FF50C8))),
                focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                    borderSide: const BorderSide(color: Color(0xFFFF2FB3))),
              ),
              onChanged: _filter,
            ),
          ),
          Expanded(
            child: GridView.builder(
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(14, 4, 14, 14),
              gridDelegate:
                  const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                mainAxisSpacing: 10,
                crossAxisSpacing: 10,
                childAspectRatio: 3.1,
              ),
              itemCount: _visible < _filtered.length
                  ? _visible
                  : _filtered.length,
              itemBuilder: (BuildContext c, int i) {
                final _JavTag t = _filtered[i];
                final bool sel = _sel.contains(t.name);
                return InkWell(
                  borderRadius: BorderRadius.circular(18),
                  onTap: () => setState(() {
                    if (sel) {
                      _sel.remove(t.name);
                    } else {
                      _sel.add(t.name);
                    }
                  }),
                  child: Container(
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      color: sel
                          ? const Color(0xFFFF2FB3)
                          : const Color(0xFF1E0A2A),
                      borderRadius: BorderRadius.circular(18),
                      border:
                          Border.all(color: const Color(0x66FF50C8)),
                    ),
                    child: Text(t.name,
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            color: sel ? Colors.white : const Color(0xFFEEEEEE),
                            fontWeight:
                                sel ? FontWeight.w800 : FontWeight.w500)),
                  ),
                );
              },
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 6, 14, 12),
              child: Row(children: <Widget>[
                TextButton(
                  onPressed: _sel.isEmpty
                      ? null
                      : () => setState(() => _sel.clear()),
                  child: Text(tr('Clear')),
                ),
                const Spacer(),
                FilledButton(
                  style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFFFF2FB3)),
                  onPressed: _sel.isEmpty
                      ? null
                      : () => Navigator.of(context)
                          .pop<List<String>>(_sel.toList()),
                  child: Text('${tr('Search')} (${_sel.length})'),
                ),
              ]),
            ),
          ),
        ]),
      ));
}

/// Global Verify state (one registry for every Adult page):
/// a site chips ONLY when it truly answered with a block wall
/// (adult_fetch proves that) and is not already verified.
/// Verified sites persist (6 h, the clearance-cookie lifetime
/// scale) and their chip disappears everywhere at once; the
/// Adult hub category rows no longer repeat the same chip in
/// every row — they register here and the hub shows it once.
///
/// Return flow (56/59/95): tapping a chip opens the site HOME in
/// the browser (fewest redirects — the search URL bounced through
/// challenge + search + language hops and the address bar
/// flickered for ~7 s; clearance is host-wide, search is not
/// needed to verify). A GLOBAL lifecycle observer (not per-chip:
/// the chip widget can be disposed while the browser is up, and
/// the resumed event then reached nobody) auto-rechecks every
/// opened site on return — cookie-flush delay, one retry — and
/// clears the chip only on proven reachability. Still blocked
/// is said honestly and the chip reopens the browser; a timeout
/// is neither cleared nor called blocked, it stays Recheck.
class _VerifyState {
  static final ValueNotifier<int> rev = ValueNotifier<int>(0);
  static final Map<String, AdultSite> blocked =
      <String, AdultSite>{};
  static final Map<String, String> blockedQuery =
      <String, String>{};
  static final Set<String> opened = <String>{};
  // Recheck in flight / proven still blocked after a return.
  static final Set<String> checking = <String>{};
  static final Set<String> stillBlocked = <String>{};
  static final Set<String> _awaitingReturn = <String>{};
  static final Map<String, Future<bool>> _inFlight =
      <String, Future<bool>>{};
  static final Map<String, int> _okUntil = <String, int>{};
  static bool _loaded = false;
  static bool _observerOn = false;
  static final _VerifyLifecycle _lifecycle = _VerifyLifecycle();

  static bool isOk(String id) =>
      (_okUntil[id] ?? 0) > DateTime.now().millisecondsSinceEpoch;

  static bool _bumpQueued = false;
  static void _bump() {
    // Deferred: markBlocked can run inside a widget initState
    // during the hub build; notifying then would markNeedsBuild
    // during build. One frame later is invisible.
    if (_bumpQueued) return;
    _bumpQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _bumpQueued = false;
      rev.value++;
    });
  }

  static void _ensureObserver() {
    if (_observerOn) return;
    _observerOn = true;
    WidgetsBinding.instance.addObserver(_lifecycle);
  }

  static Future<void> load() async {
    _ensureObserver();
    if (_loaded) return;
    _loaded = true;
    try {
      final String? raw = await getPref('onair_verify_ok_v1');
      if (raw != null && raw.isNotEmpty) {
        final dynamic j = jsonDecode(raw);
        if (j is Map) {
          j.forEach((dynamic k, dynamic v) {
            final int until = int.tryParse('$v') ?? 0;
            if (until > DateTime.now().millisecondsSinceEpoch) {
              _okUntil['$k'] = until;
            }
          });
        }
      }
    } catch (e) {
      if (kDebugMode) debugPrint('verify state load failed: $e');
    }
    // Anything verified in a past session never chips again
    // until its clearance window expires. SupJav/MissAV
    // excepted when a fresh verify verdict already registered
    // this session before the pref landed: that verdict (no
    // exact result, no proven genuine-empty) supersedes the
    // persisted ok, or the chip vanishes again (2026-12-26).
    bool clearedStale = false;
    for (final String id in const <String>['supjav', 'missav', 'javgg']) {
      if (blocked.containsKey(id) && _okUntil.remove(id) != null) {
        clearedStale = true;
      }
    }
    if (clearedStale) {
      setPref('onair_verify_ok_v1', jsonEncode(_okUntil));
    }
    blocked.removeWhere((String id, AdultSite s) => isOk(id));
    _bump();
  }

  static void markBlocked(AdultSite s, String query) {
    // JavMost/Porntrex only (phone 2026-12-26): neither
    // ever asks Verify; a stale/fake blocked entry must
    // not chip anywhere (incl. Checking Porntrex).
    if (s.id == 'javmost' || s.id == 'porntrex') return;
    load();
    if (isOk(s.id)) return;
    final bool fresh = !blocked.containsKey(s.id);
    blocked[s.id] = s;
    if (query.isNotEmpty) blockedQuery[s.id] = query;
    if (fresh) _bump();
  }

  /// Fresh verify verdict from a live search (SupJav/MissAV
  /// only): the search just proved no exact result and no
  /// genuine-empty, so a stale 6 h ok from an earlier proof
  /// must not hide the chip (phone 2026-12-26: Verify worked,
  /// button vanished, source never arrived, then no button at
  /// all). Called ONLY at fresh-verdict sites, never from the
  /// chip widget's stale list entry — markBlocked above keeps
  /// its isOk guard, so a genuine-empty/seated clear is never
  /// resurrected by a rebuild. Other sites: no-op.
  static void noteVerify(AdultSite s, String query) {
    if (s.id != 'supjav' && s.id != 'missav' && s.id != 'javgg') return;
    final bool staleOk = _okUntil.remove(s.id) != null;
    if (staleOk) {
      setPref('onair_verify_ok_v1', jsonEncode(_okUntil));
    }
    markBlocked(s, query);
    if (staleOk) _bump();
  }

  static void markOk(String id) {
    blocked.remove(id);
    blockedQuery.remove(id);
    opened.remove(id);
    stillBlocked.remove(id);
    _awaitingReturn.remove(id);
    _okUntil[id] = DateTime.now().millisecondsSinceEpoch +
        const Duration(hours: 6).inMilliseconds;
    setPref('onair_verify_ok_v1', jsonEncode(_okUntil));
    _bump();
  }

  /// Open the Verify browser on the site home and arm the
  /// auto-recheck for the return. browse() may complete on
  /// launch, not on close, so nothing rechecks on its return —
  /// rechecking then raced the user still solving the challenge
  /// (and a timeout verdict could false-clear the chip).
  static Future<void> openVerify(AdultSite s, String query) async {
    _ensureObserver();
    if (query.isNotEmpty) blockedQuery[s.id] = query;
    opened.add(s.id);
    stillBlocked.remove(s.id);
    _awaitingReturn.add(s.id);
    _bump();
    await browse('${s.base}/', returnToCaller: true);
  }

  /// Back from the Verify browser (app resumed): auto-recheck
  /// every opened site without another tap. Short delay first —
  /// the WebView clearance cookie may not be flushed to the
  /// cookie jar the native fetch reads the instant we resume —
  /// and one retry, so a slow flush never leaves a stale
  /// "Verify done? Recheck" chip behind (59).
  static void onReturned() {
    if (_awaitingReturn.isEmpty) return;
    final List<AdultSite> sites = <AdultSite>[
      for (final String id in _awaitingReturn)
        if (blocked[id] != null)
          blocked[id]!
        else
          for (final AdultSite s in allAdultSites)
            if (s.id == id) s,
    ];
    _awaitingReturn.clear();
    if (sites.isEmpty) return;
    () async {
      await Future<void>.delayed(
          const Duration(milliseconds: 900));
      await Future.wait(sites.map((AdultSite s) async {
        if (await recheck(s, blockedQuery[s.id] ?? '')) return;
        await Future<void>.delayed(
            const Duration(milliseconds: 3500));
        await recheck(s, blockedQuery[s.id] ?? '');
      }));
    }();
  }

  /// Recheck one site after Verify. True only on proven
  /// reachability (items, a non-blocked answer, or the site home
  /// answering non-blocked — a zero-card JAV search is not a
  /// block wall). Proven blocked keeps exactly one honest chip;
  /// timeout/unreachable keeps Recheck, never a false clear.
  /// Concurrent callers (many chip instances) share one flight.
  static Future<bool> recheck(AdultSite s, String query) {
    final Future<bool>? running = _inFlight[s.id];
    if (running != null) return running;
    _ensureObserver();
    final Future<bool> flight = _recheckInner(s, query);
    _inFlight[s.id] = flight;
    flight.whenComplete(() => _inFlight.remove(s.id));
    return flight;
  }

  static Future<bool> _recheckInner(
      AdultSite s, String query) async {
    checking.add(s.id);
    _bump();
    try {
      final LiveSiteResult r = await liveSearchSite(
          s, query.isEmpty ? 'a' : query);
      // SupJav/MissAV only: reachable-empty is an unparsed shell,
      // not proof. Clear only on seated items or the site's
      // own proven genuine-empty; otherwise the chip stays
      // Recheck and the next tap re-runs the strong lane
      // (phone 2026-12-26: button vanished, no source).
      if ((s.id == 'supjav' || s.id == 'missav' || s.id == 'javgg') &&
          r.items.isEmpty &&
          !r.genuineEmpty) {
        opened.add(s.id);
        stillBlocked.remove(s.id);
        return false;
      }
      if (r.items.isNotEmpty || r.reachable) {
        markOk(s.id);
        return true;
      }
      if (r.verify) {
        // Search still walled: confirm on the home the user
        // actually verified. Home non-blocked = clearance took,
        // the search wall was a zero-card/path artefact.
        // SupJav/MissAV excepted: home answering cleared the
        // chip for 6 h while search still seated no card/poster
        // (MBRAA-364) — for these two, only search items /
        // reachable search (hidden-browser render included)
        // proves Verify success; home alone never clears.
        final AdultFetchResult home =
            await adultGet('${s.base}/', timeoutSec: 8);
        if (home.ok &&
            !home.blocked &&
            s.id != 'supjav' &&
            s.id != 'missav' &&
            s.id != 'javgg') {
          markOk(s.id);
          return true;
        }
        if (home.blocked) {
          opened.add(s.id);
          stillBlocked.add(s.id);
          return false;
        }
        // Home unreachable: unknown, not proven blocked.
        opened.add(s.id);
        stillBlocked.remove(s.id);
        return false;
      }
      // Timeout / unreachable: neither cleared nor blocked.
      opened.add(s.id);
      stillBlocked.remove(s.id);
      return false;
    } catch (e) {
      if (kDebugMode) debugPrint('verify recheck ${s.id} failed: $e');
      opened.add(s.id);
      return false;
    } finally {
      checking.remove(s.id);
      _bump();
    }
  }
}

class _VerifyLifecycle with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _VerifyState.onReturned();
    }
  }
}

/// Verify chips for blocked live sites (never silently dropped):
/// tap opens the site home in the browser; the global observer
/// auto-rechecks on return and the chip clears everywhere once
/// reachable (persisted via [_VerifyState]). Fixed 48-high
/// single row, horizontally scrollable: label changes
/// (Verify → Checking → Still blocked) and chip count never
/// grow the row and push the content below (95).
class _VerifyChips extends StatefulWidget {
  const _VerifyChips(this.sites, this.opened, this.query, this.recheck);
  final List<AdultSite> sites;
  final Set<String> opened;
  final String query;
  final Future<void> Function() recheck;
  @override
  State<_VerifyChips> createState() => _VerifyChipsState();
}

class _VerifyChipsState extends State<_VerifyChips> {
  // Sites already reloaded for after their chip cleared, so the
  // rev listener fires the page reload once per clearing.
  final Set<String> _reloadedFor = <String>{};
  final Set<String> _seenBlocked = <String>{};

  @override
  void initState() {
    super.initState();
    _VerifyState.load();
    for (final AdultSite s in widget.sites) {
      _VerifyState.markBlocked(s, widget.query);
      if (!_VerifyState.isOk(s.id)) _seenBlocked.add(s.id);
    }
    _VerifyState.rev.addListener(_onRev);
  }

  @override
  void didUpdateWidget(_VerifyChips old) {
    super.didUpdateWidget(old);
    for (final AdultSite s in widget.sites) {
      _VerifyState.markBlocked(s, widget.query);
      if (!_VerifyState.isOk(s.id)) _seenBlocked.add(s.id);
    }
  }

  @override
  void dispose() {
    _VerifyState.rev.removeListener(_onRev);
    super.dispose();
  }

  /// A chip cleared (auto-recheck on return, or another page's
  /// recheck): reload this page's live lane once so the site's
  /// cards actually arrive, not just its chip vanishing.
  void _onRev() {
    if (!mounted) return;
    bool fire = false;
    for (final AdultSite s in widget.sites) {
      if (_VerifyState.isOk(s.id)) {
        if (_seenBlocked.contains(s.id) && _reloadedFor.add(s.id)) {
          widget.opened.remove(s.id);
          fire = true;
        }
      } else {
        _seenBlocked.add(s.id);
        _reloadedFor.remove(s.id);
      }
    }
    if (fire) widget.recheck();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: _VerifyState.rev,
      builder: (BuildContext c, int rev, Widget? w) {
        // No Verify HQPorner/Porntrex anywhere, incl. a
        // persisted/stale blocked entry from an older build.
        final List<AdultSite> shown = widget.sites
            .where((AdultSite s) =>
                s.id != 'hqporner' &&
                s.id != 'javmost' &&
                s.id != 'porntrex' &&
                !_VerifyState.isOk(s.id))
            .toList();
        if (shown.isEmpty) return const SizedBox.shrink();
        return SizedBox(
          height: 48,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            children: shown.map((AdultSite s) {
              final bool checking =
                  _VerifyState.checking.contains(s.id);
              final bool still =
                  _VerifyState.stillBlocked.contains(s.id);
              final bool wasOpened = widget.opened.contains(s.id) ||
                  _VerifyState.opened.contains(s.id);
              return Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Center(
                  child: ActionChip(
                    avatar: checking
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                                strokeWidth: 2))
                        : const Icon(Icons.verified_user, size: 16),
                    label: Text(checking
                        ? 'Checking ${s.name}…'
                        : still
                            ? 'Still blocked · Verify ${s.name}'
                            : wasOpened
                                ? 'Verify done? Recheck ${s.name}'
                                : 'Verify ${s.name}'),
                    onPressed: checking
                        ? null
                        : () async {
                            if (!AdultGate.open) return;
                            final String q = widget.query.isEmpty
                                ? (_VerifyState.blockedQuery[s.id] ??
                                    '')
                                : widget.query;
                            if (wasOpened) {
                              // Manual recheck first (auto-recheck
                              // on return is the normal path; a
                              // missed lifecycle resume must not
                              // force solving the check again).
                              // Still walled -> reopen browser.
                              final bool ok =
                                  await _VerifyState.recheck(s, q);
                              if (ok) {
                                widget.opened.remove(s.id);
                                await widget.recheck();
                              } else {
                                // Recheck failed/inconclusive:
                                // user tap = intent, always
                                // reopen (dead-loop fix).
                                widget.opened.add(s.id);
                                await _VerifyState.openVerify(s, q);
                              }
                            } else {
                              // First tap, or still blocked after
                              // a return: (re)open the browser —
                              // a failed verify must never trap
                              // the user in recheck-only taps.
                              widget.opened.add(s.id);
                              await _VerifyState.openVerify(s, q);
                            }
                          },
                  ),
                ),
              );
            }).toList(),
          ),
        );
      },
    );
  }
}

Widget _verifyChips(List<AdultSite> sites, Set<String> opened,
        String query, Future<void> Function() recheck) =>
    _VerifyChips(sites, opened, query, recheck);

/// Same Verify chips for Show's inline Adult search, which ran
/// westernSearch without onVerify: blocked sites (Pornhub,
/// Trexporn...) vanished silently there instead of surfacing.
Widget adultVerifyChips(List<AdultSite> sites, Set<String> opened,
        String query, Future<void> Function() recheck) =>
    _VerifyChips(sites, opened, query, recheck);

/// Hub-level chips, shown ONCE under the Adult tiles: category
/// rows register blocked sites here instead of repeating the
/// same Verify chip in every row. Reserved slot is exactly the
/// chip row height (48): a blocked site registering mid-scroll
/// fills it in place instead of pushing Studios/rows down, and
/// clearing leaves the same empty slot (95).
Widget _hubVerifyChips() {
  return ValueListenableBuilder<int>(
      valueListenable: _VerifyState.rev,
      builder: (BuildContext c, int rev, Widget? w) {
        final List<AdultSite> sites = _VerifyState.blocked.values
            .where((AdultSite s) =>
                s.id != 'javmost' &&
                s.id != 'porntrex' &&
                !_VerifyState.isOk(s.id))
            .toList();
        if (sites.isEmpty) return const SizedBox.shrink();
        return SizedBox(
          height: 48,
          child: Align(
            alignment: Alignment.centerLeft,
            child: _VerifyChips(
                sites, _VerifyState.opened, '', () async {}),
          ),
        );
      },
    );
}

// ------------------------------------------------------- Adult 18+ hub
// Old hub (video v4 63s / v5 92s): back + "Adult 18+", 3-col tiles
// Stars / Jerk Frames / Wetreel, Exclusive Sluts / JAV / Cum Vault,
// then "Studios >" 2-row logo marquee (24 logo studios), then the
// A-Z category rows (Amateur first) of wide cards, lazy per row.
const List<String> _adultCategories = <String>[
  'Amateur', 'Anal', 'Anime', 'Arab', 'Asian', 'BBC', 'BBW', 'BDSM',
  'Beach', 'Big Ass', 'Big Tits', 'Blonde', 'Blowjob', 'Bondage',
  'Brunette', 'Bukkake', 'Chubby', 'Cosplay', 'Creampie', 'Cumshot',
  'Deepthroat', 'DP', 'Ebony', 'Facial', 'Fetish', 'Fisting',
  'Gangbang', 'Gym', 'Handjob', 'Hardcore', 'Indian', 'Interracial',
  'Japanese', 'Latina', 'Latest Scenes', 'Lesbian', 'Massage',
  'Mature', 'MILF', 'Mom', 'Movies', 'Nurse', 'Office', 'Orgy',
  'Outdoor', 'POV', 'Pregnant', 'Public',
  'Rough', 'Solo', 'Squirt', 'Teacher', 'Threesome', 'Trans', 'Wife',
];

/// Real hub category count for entry labels: derived from the row
/// list above, never a hard-coded number. Old AD_ROWS held 55
/// entries (52 search categories + JAV/Latest Scenes/Movies) and
/// the entry tile printed AD_ROWS.length; this list was missing
/// Latest Scenes and Movies (53 shown), so both are real rows now
/// and the derived count is 55 again. (JAV is the hub tile, BDSM
/// is an extra row the old list did not have; Bondage was old.)
final int adultCategoryCount = _adultCategories.length;

/// Real search words per hub category. 'Latest Scenes'/'Movies'
/// as literal tube searches returned junk/empty rows, and 'DP'
/// alone is ambiguous on several sites.
String _categoryQuery(String name) => switch (name) {
      'Anime' => 'hentai',
      'Latest Scenes' => 'new',
      'Movies' => 'full movie',
      'DP' => 'double penetration',
      'BBC' => 'bbc',
      _ => name.toLowerCase(),
    };

/// Public wrapper for Show adult search (same mapping).
String adultCategoryQuery(String name) => _categoryQuery(name);

class AdultHubScreen extends StatefulWidget {
  const AdultHubScreen({super.key});
  @override
  State<AdultHubScreen> createState() => _AdultHubState();
}

class _AdultHubState extends State<AdultHubScreen> with _GateLoad {
  @override
  void initState() {
    super.initState();
    refreshAdminVerified().then((_) {
      if (mounted) setState(() {});
    });
    gateLoad(() {
      // Logo-first: strip paints when logo data lands, not after
      // the full catalogue build (16/51/89/90).
      JavCatalogue.instance.loadLogos().then((_) {
        if (mounted) setState(() {});
      });
      JavCatalogue.instance.load().then((_) {
        if (mounted) setState(() {});
      });
    });
  }

  void _push(Widget w) => pushOnce(
      context, opaqueRoute<void>((_) => w));

  Widget _tile(String label, IconData icon, Color a, Color b,
      VoidCallback onTap) {
    final List<String>? old = adultTileIcons
        .where((List<String> e) => e[0] == label)
        .firstOrNull;
    // Glass like Live/Gaming/Show cards; the hub tiles were the
    // only flat surfaceContainerHighest boxes in the sections.
    return Glass(
      radius: 18,
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
      onTap: onTap,
      child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Container(
              width: 46,
              height: 46,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: old == null
                        ? <Color>[a, b]
                        : <Color>[_hexColor(old[1]), _hexColor(old[2])]),
                borderRadius: BorderRadius.circular(16),
              ),
              clipBehavior: Clip.antiAlias,
              child: label == 'JAV'
                  ? Image.memory(base64Decode(javTileB64),
                      fit: BoxFit.cover, width: 46, height: 46)
                  : old != null && old[3].isNotEmpty
                      ? Center(child: _OldTileIcon(old[3], size: 30))
                      : Icon(icon, color: Colors.white, size: 27),
            ),
            const SizedBox(height: 5),
            Text(tr(label),
                maxLines: 2,
                textAlign: TextAlign.center,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    fontSize: 13, fontWeight: FontWeight.w800)),
          ],
        ),
    );
  }

  Widget _header(String label, VoidCallback onTap) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
        child: Row(
          children: <Widget>[
            Text(label,
                style: const TextStyle(
                    fontSize: 16, fontWeight: FontWeight.w800)),
            const Icon(Icons.chevron_right, size: 18),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    final JavCatalogue cat = JavCatalogue.instance;
    // Old stSection: first 24 studios that have an exact logo.
    final List<List<String>> logoStudios = <List<String>>[
      for (final List<String> e in cat.studioList)
        if (cat.studioLogoFor(e[0]) != null) e,
    ].take(24).toList();
    final List<List<String>> strip =
        logoStudios.isNotEmpty ? logoStudios : cat.studioList.take(24).toList();
    // No fixed AppBar (53): the header is the first list item
    // and scrolls away with the content instead of staying
    // pinned over it; bottom padding below already clears the
    // floating nav.
    return Scaffold(
      body: ListView.builder(
        // 300, not 700 (Part2/16,51,89): offscreen rows fired
        // 14-site searches competing with visible thumbnails.
        cacheExtent: 300,
        // Part2/89: bottom padding clears floating nav.
        padding: EdgeInsets.only(
            bottom: 96 + MediaQuery.paddingOf(context).bottom),
        itemCount: 2 + _adultCategories.length,
        itemBuilder: (BuildContext context, int i) {
          if (i == 0) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
            Padding(
              padding: EdgeInsets.fromLTRB(
                  4, MediaQuery.paddingOf(context).top, 14, 0),
              child: Row(
                children: <Widget>[
                  IconButton(
                    tooltip: tr('Back'),
                    icon: const Icon(Icons.arrow_back),
                    // Pushed hub pops to its parent; hub as the
                    // Adult tab has no route to pop — the arrow was
                    // dead there while system Back went Home
                    // (problem 66). Same step as system Back now.
                    onPressed: () async {
                      if (!await Navigator.of(context).maybePop()) {
                        shellBackRequest?.call();
                      }
                    },
                  ),
                  const Text('Adult 18+',
                      style: TextStyle(
                          fontSize: 20, fontWeight: FontWeight.w800)),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 2, 14, 0),
              child: GridView.count(
                crossAxisCount: 3,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                crossAxisSpacing: 10,
                mainAxisSpacing: 10,
                childAspectRatio: 1.08,
                children: <Widget>[
                  _tile('Stars', Icons.star, const Color(0xFFFF4D6D),
                      const Color(0xFF8A2BE2),
                      () => _push(const ActressesScreen())),
                  _tile('Jerk Frames', Icons.crop_free,
                      const Color(0xFFFF8A3D), const Color(0xFFE8467F),
                      () => _push(const JerkFramesScreen())),
                  _tile('Wetreel', Icons.water_drop,
                      const Color(0xFF2D9CDB), const Color(0xFF1450B4),
                      () => _push(const WetreelScreen())),
                  _tile('Exclusive Sluts', Icons.whatshot,
                      const Color(0xFFFF2E88), const Color(0xFF7A0F4D),
                      () => _push(const ExclusiveScreen())),
                  _tile('JAV', Icons.waves, const Color(0xFFFF5A5A),
                      const Color(0xFF8A1020),
                      () => _push(const JavHubScreen())),
                  _tile('Cum Vault', Icons.lock, const Color(0xFFFF3B5C),
                      const Color(0xFF7A0F2E),
                      () => _push(const CumVaultScreen())),
                ],
              ),
            ),
              _hubVerifyChips(),
              ],
            );
          }
          if (i == 1) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                _header('Studios', () => _push(const StudiosScreen())),
                if (strip.isEmpty)
                  // Same height as the 2 marquee rows it becomes
                  // (22/53): logos landing used to grow this
                  // block from one text line to 184px and shove
                  // every category row down mid-scroll.
                  SizedBox(
                    height: 158,
                    child: Padding(
                      padding:
                          const EdgeInsets.symmetric(horizontal: 14),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(cat.loaded && !cat.logosReady
                            ? 'Studio logos unavailable'
                            : 'Studio logos loading…'),
                      ),
                    ),
                  )
                else
                  // Old Adult hub marquee: 2 rows opposite ways —
                  // row 1 left-to-right 22px/s, row 2 right-to-left
                  // 26px/s (data-d -1/1, data-v 22/26), looping.
                  for (int row = 0; row < 2; row++)
                    // Small gap between the two rows so the upper
                    // row's studio name does not touch the lower
                    // row's logo (Ruposh 2026-12-25).
                    Padding(
                      padding:
                          EdgeInsets.only(bottom: row == 0 ? 6 : 0),
                      child: MarqueeRow(
                      height: 76,
                      direction: row == 0 ? -1 : 1,
                      speed: row == 0 ? 22 : 26,
                      itemWidth: 82,
                      itemCount: row == 0
                          ? (strip.length > 12 ? 12 : strip.length)
                          : (strip.length > 12 ? strip.length - 12 : 0),
                      itemBuilder: (BuildContext context, int j) {
                          final int idx = row * 12 + j;
                          if (idx >= strip.length) {
                            return const SizedBox.shrink();
                          }
                          final String name = strip[idx][0];
                          return Padding(
                            padding: const EdgeInsets.only(right: 10),
                            child: InkWell(
                              onTap: () =>
                                  _push(_PlatformSearchScreen(name: name)),
                              child: SizedBox(
                                width: 72,
                                child: Column(
                                  children: <Widget>[
                                    Expanded(
                                        child: _StudioLogo(
                                            key: ValueKey<String>(name),
                                            name: name,
                                            domain: strip[idx][1],
                                            priority: j < 5)),
                                    const SizedBox(height: 3),
                                    Text(
                                        name.isEmpty ? 'Javtiful' : name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(fontSize: 10)),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
              ],
            );
          }
          final String name = _adultCategories[i - 2];
          return _AdultCategoryRow(key: ValueKey<String>(name), name: name);
        },
      ),
    );
  }
}

/// One old hub category row: header tap opens the full category
/// search; the wide-card strip loads when the row is first built
/// (ListView builds near-viewport rows only, like the old IO lazy).
class _AdultCategoryRow extends StatefulWidget {
  const _AdultCategoryRow({super.key, required this.name});
  final String name;
  @override
  State<_AdultCategoryRow> createState() => _AdultCategoryRowState();
}

class _AdultCategoryRowState extends State<_AdultCategoryRow> {
  /// Session cache: revisiting the hub shows rows instantly
  /// instead of skeleton cards while every site refetches.
  static final Map<String, List<JavItem>> _rowCache =
      <String, List<JavItem>>{};
  static int _inFlight = 0;
  static final List<Completer<void>> _queue = <Completer<void>>[];

  static void _noteRows() =>
      rowLoad = 'ROWS loading $_inFlight  queued ${_queue.length}';

  static Future<bool> _acquire() async {
    if (_inFlight < 2) {
      _inFlight++;
      _noteRows();
      return true;
    }
    final Completer<void> c = Completer<void>();
    _queue.add(c);
    _noteRows();
    try {
      // A queued row must not sit on loading cards forever
      // behind hung rows: give up to the Retry state instead.
      await c.future.timeout(const Duration(minutes: 4));
      return true;
    } on TimeoutException {
      _queue.remove(c);
      _noteRows();
      return false;
    }
  }

  static void _release() {
    if (_queue.isNotEmpty) {
      _queue.removeAt(0).complete();
    } else {
      _inFlight--;
    }
    _noteRows();
  }
  List<JavItem> _items = <JavItem>[];
  // Over-cap cards held back while sites are still landing;
  // appended (never inserted) once the search settles.
  List<JavItem> _reserve = <JavItem>[];
  bool _settled = false;
  bool _busy = true;
  bool _started = false;
  final Set<String> _verifySeenHere = <String>{};

  @override
  void initState() {
    super.initState();
    _VerifyState.rev.addListener(_onVerifyRev);
    final List<JavItem>? cached = _rowCache[widget.name];
    if (cached != null && cached.isNotEmpty) {
      _items = cached;
      _busy = false;
      _started = true;
      // Show cache instantly, refresh quietly behind it.
      if (AdultGate.open) _load();
    } else if (AdultGate.open) {
      _started = true;
      _load();
    }
  }

  bool _loading = false;

  /// A site this row saw blocked (Trexporn chip, 59) verified
  /// and cleared: reload once so its cards land in the row,
  /// append-only merge keeps shown cards in place.
  void _onVerifyRev() {
    if (!mounted || _loading || !AdultGate.open) return;
    final List<String> cleared = _verifySeenHere
        .where((String id) => _VerifyState.isOk(id))
        .toList();
    if (cleared.isEmpty) return;
    _verifySeenHere.removeAll(cleared);
    _load();
  }

  @override
  void dispose() {
    _VerifyState.rev.removeListener(_onVerifyRev);
    super.dispose();
  }

  Future<void> _load() async {
    if (_loading) return;
    _loading = true;
    if (_items.isEmpty) {
      // Fresh/Retry load re-arms the per-site cap; a refresh
      // behind shown cards keeps their order untouched.
      _settled = false;
      _reserve = <JavItem>[];
    }
    if (mounted && !_busy && _items.isEmpty) {
      setState(() => _busy = true);
    }
    if (!await _acquire()) {
      _loading = false;
      if (mounted) setState(() => _busy = false);
      return;
    }
    // Scrolled away while waiting: give the turn straight to the
    // next row instead of searching for a row that is gone.
    if (!mounted) {
      _loading = false;
      _release();
      return;
    }
    try {
      // Bounded: one hung website in the Future.wait kept the
      // whole row on skeleton loading cards with no Retry.
      // Progressive: westernSearch waits for ALL ~14 sites, so a
      // row sat on skeleton cards until the slowest site answered
      // (root cause of the long 'X loading...' rows). Each site's
      // cards now render the moment that site lands.
      // Append-only, stable order (20/22/53): a shown card never
      // moves or drops. The old balanced rebuild re-ran its cap
      // over [...shown, ...new] on every site landing: the cap
      // only bit once 12 cards existed, so the fastest site
      // (Sxyprn on Anime/Arab/Asian) filled the first 12, and a
      // later merge could then drop already-shown cards whose
      // site count crossed the cap — cards visibly reordered/
      // vanished while scrolling. Now each site shows at most
      // 4 while others are still landing, over-cap cards wait
      // in reserve, and the settle fill appends them at the end.
      void merge(List<JavItem> incoming, {bool fill = false}) {
        if (!mounted) return;
        if (incoming.isEmpty && !fill) return;
        final Set<String> seen = <String>{
          for (final JavItem it in _items) it.url,
          for (final JavItem it in _reserve) it.url,
        };
        final List<JavItem> add = incoming
            .where((JavItem it) =>
                isRealPosterUrl(it.poster) &&
                _cardTitle(it).isNotEmpty &&
                seen.add(it.url))
            .toList();
        if (add.isEmpty && !(fill && _reserve.isNotEmpty)) return;
        setState(() {
          if (fill) {
            _settled = true;
            for (final JavItem it in _reserve) {
              if (_items.length >= 24) break;
              _items = <JavItem>[..._items, it];
            }
            _reserve = <JavItem>[];
          }
          final Map<String, int> perSite = <String, int>{};
          for (final JavItem it in _items) {
            perSite[it.site] = (perSite[it.site] ?? 0) + 1;
          }
          for (final JavItem it in add) {
            if (_items.length >= 24) break;
            if (!_settled && (perSite[it.site] ?? 0) >= 4) {
              _reserve = <JavItem>[..._reserve, it];
            } else {
              _items = <JavItem>[..._items, it];
              perSite[it.site] = (perSite[it.site] ?? 0) + 1;
            }
          }
          if (_items.isNotEmpty) _busy = false;
        });
        _rowCache[widget.name] = _items;
      }

      final List<JavItem> r = await westernSearch(
          _categoryQuery(widget.name),
          enabled: AdultGate.enabledSiteIds,
          onItems: merge,
          onVerify: (AdultSite s) {
        // No chip in every category row: register once, the hub
        // shows a single chip per blocked site at the top.
        _verifySeenHere.add(s.id);
        _VerifyState.markBlocked(
            s,
            widget.name == 'Anime'
                ? 'hentai'
                : widget.name.toLowerCase());
      }).timeout(const Duration(seconds: 25),
          onTimeout: () => <JavItem>[]);
      if (mounted) {
        // Only real cards render: a row item with no poster and
        // no clean title showed as a blank black card. A timeout/
        // empty final list never wipes cards already shown.
        // Settle fill: reserve appends after the shown cards.
        merge(r, fill: true);
        if (mounted) setState(() => _busy = false);
      }
    } catch (e) {
      if (kDebugMode) debugPrint('adult row ${widget.name} failed: $e');
      if (mounted) setState(() => _busy = false);
    } finally {
      _loading = false;
      _release();
      // Drop the skeleton pads (22) once loading ends.
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_started && AdultGate.open) {
      _started = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _load());
    }
    // Part2/91: title gets the same 2 lines as the grid card
    // (was 1 line at 190 wide, so most western titles truncated)
    // in a fixed reserve, so every card in the row is the same
    // height and none is cut. Thumb height stays ~110 as before;
    // the row grows by the second title line only.
    final double titleH =
        MediaQuery.textScalerOf(context).scale(11) * 2 * 1.35;
    _learnDurations(_items);
    // Skeleton in the real card's exact shape/width (22): while
    // sites are still landing the row pads to 6 slots, so a
    // landing card fills a placeholder in place instead of the
    // row jumping from 6 blanks to 2 cards to more cards.
    Widget skeletonCard(BuildContext c) => Container(
          width: 190,
          margin: const EdgeInsets.only(right: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              AspectRatio(
                aspectRatio: 16 / 9,
                child: Container(
                  decoration: BoxDecoration(
                    color: Theme.of(c).colorScheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                        color: Theme.of(c).colorScheme.outlineVariant),
                  ),
                  child: const Center(
                    child: SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(strokeWidth: 2.5),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 4),
              SizedBox(
                height: titleH,
                child: Text('${widget.name} loading…',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11)),
              ),
            ],
          ),
        );
    final int padCount =
        (_loading || _busy) && _items.length < 6 ? 6 - _items.length : 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        InkWell(
          // Old hub: Anime header opens Hentai (htOpen), Indian
          // header opens Indian Platforms; other rows open the
          // full category search.
          onTap: () => pushOnce(
              context,
              opaqueRoute<void>((_) => widget.name == 'Anime'
                      ? const GenericAdultScreen(
                          title: 'Hentai', sites: hentaiSites)
                      : widget.name == 'Indian'
                          ? const IndianPlatformsScreen()
                          : _AdultCategoryScreen(name: widget.name))),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 16, 14, 8),
            child: Row(
              children: <Widget>[
                Text(widget.name,
                    style: const TextStyle(
                        fontSize: 16, fontWeight: FontWeight.w800)),
                const Icon(Icons.chevron_right, size: 18),
              ],
            ),
          ),
        ),
        SizedBox(
          height: 114 + titleH,
          child: _busy
              // Labelled skeleton, never blank black cards: rows
              // queue 3-at-a-time, so Asian/BBC/BBW sat as empty
              // dark boxes with no sign they were still loading.
              ? ListView.builder(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  itemCount: 6,
                  itemBuilder: (BuildContext c, int j) => skeletonCard(c),
                )
              : _items.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      child: Row(
                        children: <Widget>[
                          const Expanded(
                            child: Text(
                                'No videos loaded — tap the title to search'),
                          ),
                          TextButton.icon(
                            onPressed: _load,
                            icon: const Icon(Icons.refresh, size: 16),
                            label: const Text('Retry'),
                          ),
                        ],
                      ),
                    )
                  : ListView.builder(
                      scrollDirection: Axis.horizontal,
                      // 160, not the 250 default: extra built
                      // cards load at visible priority and steal
                      // the queue from the cards on screen
                      // (Part2/16,18,51,89). Cards further right
                      // warm at spare capacity below instead.
                      cacheExtent: 160,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      itemCount: _items.length + padCount,
                      itemBuilder: (BuildContext c, int j) {
                        if (j >= _items.length) return skeletonCard(c);
                        final JavItem it = _items[j];
                        _prefetchRowImages(<(String, Map<String, String>)>[
                          for (int k = j + 3;
                              k < _items.length && k < j + 7;
                              k++)
                            if (isRealPosterUrl(_items[k].poster))
                              (
                                _items[k].poster,
                                imageHeadersFor(_items[k].poster,
                                    siteId: _items[k].site)
                              ),
                        ]);
                        return Padding(
                          // Key follows the card, not the slot:
                          // poster state can never be reused for
                          // a different video (20).
                          key: ValueKey<String>(it.url),
                          padding: const EdgeInsets.only(right: 10),
                          child: InkWell(
                            onTap: () => pushOnce(
                                c,
                                opaqueRoute<void>((_) =>
                                        JavDetailScreen(item: it))),
                            child: SizedBox(
                              width: 190,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  Expanded(
                                    child: ClipRRect(
                                      borderRadius: BorderRadius.circular(12),
                                      child: Stack(
                                        fit: StackFit.expand,
                                        children: <Widget>[
                                          _itemPoster(it, cacheWidth: 320),
                                          // Same learned-duration
                                          // badge as JavCard (was raw
                                          // durationSec only, so the
                                          // hub row disagreed with
                                          // the grid for one video).
                                          _durationBadgeFor(it),
                                          // Poster source name is
                                          // admin-only everywhere.
                                          Positioned(
                                            left: 6,
                                            bottom: 5,
                                            child:
                                                ValueListenableBuilder<bool>(
                                              valueListenable: adminVerified,
                                              builder: (_, bool admin, __) =>
                                                  admin
                                                      ? Text(it.siteName,
                                                          style:
                                                              const TextStyle(
                                                                  color: Colors
                                                                      .white,
                                                                  fontSize: 10,
                                                                  fontWeight:
                                                                      FontWeight
                                                                          .w700,
                                                                  shadows: <
                                                                      Shadow>[
                                                                    Shadow(
                                                                        blurRadius:
                                                                            4)
                                                                  ]))
                                                      : const SizedBox
                                                          .shrink(),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  SizedBox(
                                    height: titleH,
                                    child: Text(_cardTitle(it),
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style:
                                            const TextStyle(fontSize: 11)),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
        ),
      ],
    );
  }
}

/// Full category page behind a hub row header (old nfCatOpen web).
class _AdultCategoryScreen extends StatefulWidget {
  const _AdultCategoryScreen({required this.name});
  final String name;
  @override
  State<_AdultCategoryScreen> createState() => _AdultCategoryState();
}

class _AdultCategoryState extends State<_AdultCategoryScreen>
    with _GateLoad {
  late final _RestoreScroll _scroll =
      _RestoreScroll('adultcat:${widget.name}');
  List<JavItem> _items = <JavItem>[];
  bool _busy = true;
  int _page = 1;
  bool _moreBusy = false;
  bool _moreEnd = false;
  int _moreFails = 0;
  List<AdultSite> _verify = <AdultSite>[];
  final Set<String> _verifyOpened = <String>{};
  final AdultSearchFilter _filter = AdultSearchFilter();
  bool _savedOnly = false;
  List<JavItem> get _shown {
    List<JavItem> out = adultFilterApply(_items, _filter);
    if (_savedOnly) {
      out = <JavItem>[
        for (final JavItem i in out)
          if (javSaved.has(i.url) ||
              (i.code.isNotEmpty && javSaved.has(i.code)))
            i,
      ];
    }
    return out;
  }
  String get _q =>
      _categoryQuery(widget.name);

  @override
  void initState() {
    super.initState();
    _scroll.controller.addListener(_maybeMore);
    _filter.load().then((_) { if (mounted) setState(() {}); });
    javSaved.load();
    gateLoad(_load);
  }

  @override
  void dispose() {
    _scroll.controller.removeListener(_maybeMore);
    _scroll.dispose();
    super.dispose();
  }

  /// Bottom-scroll pagination (Ruposh 2026-12-25): page 2,3,4...
  /// load only at the very bottom, never prefetched mid-scroll.
  void _maybeMore() {
    if (_busy || _moreBusy || _moreEnd || _items.isEmpty) return;
    if (_scroll.atBottom) _more();
  }


  Future<void> _load({bool preserve = false}) async {
    if (!AdultGate.open) return;
    // preserve = back from the Verify browser (58/66): keep the
    // exact list/scroll/page the user left; the cleared site's
    // cards append below instead of the grid resetting to empty.
    setState(() {
      _busy = true;
      if (!preserve) {
        _page = 1;
        _moreEnd = false;
        _moreFails = 0;
        _items = <JavItem>[];
        _verify = <AdultSite>[];
      }
    });
    if (!preserve) _scroll.jumpTop();
    try {
      if (!_filter.loaded) await _filter.load();
      final List<JavItem> r = await westernSearch(_q,
          enabled: AdultGate.enabledSiteIds,
          keepTrailers: _filter.trailerOnly,
          onItems: (List<JavItem> incoming) {
        // Progressive: cards paint as each site lands instead of
        // waiting for the slowest of 14 sites.
        if (!mounted) return;
        final Set<String> seen = _items.map((JavItem e) => e.url).toSet();
        final List<JavItem> add =
            incoming.where((JavItem e) => seen.add(e.url)).toList();
        if (add.isNotEmpty) {
          setState(() => _items = <JavItem>[..._items, ...add]);
        }
      }, onVerify: (AdultSite s) {
        if (!mounted) return;
        if (!_verify.any((AdultSite e) => e.id == s.id)) {
          setState(() => _verify = <AdultSite>[..._verify, s]);
        }
      });
      if (mounted && r.isNotEmpty) {
        final Set<String> seen = _items.map((JavItem e) => e.url).toSet();
        setState(() => _items = <JavItem>[
              ..._items,
              for (final JavItem e in r)
                if (seen.add(e.url)) e,
            ]);
      }
    } catch (e) {
      if (kDebugMode) debugPrint('adult category ${widget.name} failed: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _more() async {
    if (_busy || _moreBusy || _moreEnd || !AdultGate.open) return;
    setState(() => _moreBusy = true);
    // Cards already shown before this page: fresh = growth, so a
    // progressive landing counts even though the final list then
    // dedupes to nothing new.
    final int before = _items.length;
    try {
      // Progressive like page 1 (62 batch late): each site's cards
      // append as it lands, url-deduped, instead of the whole
      // mixed batch arriving after the slowest site.
      if (!_filter.loaded) await _filter.load();
      final List<JavItem> r = await westernSearch(_q,
          enabled: AdultGate.enabledSiteIds,
          keepTrailers: _filter.trailerOnly,
          page: _page + 1, onItems: (List<JavItem> incoming) {
        if (!mounted) return;
        final Set<String> seen = _items.map((JavItem e) => e.url).toSet();
        final List<JavItem> add =
            incoming.where((JavItem e) => seen.add(e.url)).toList();
        if (add.isNotEmpty) {
          _learnDurations(add);
          setState(() => _items = <JavItem>[..._items, ...add]);
        }
      });
      if (!mounted) return;
      final Set<String> seen = _items.map((JavItem i) => i.url).toSet();
      final List<JavItem> fresh =
          r.where((JavItem i) => seen.add(i.url)).toList();
      setState(() {
        _items = <JavItem>[..._items, ...fresh];
        if (_items.length > before) {
          _moreFails = 0;
          _page++;
        } else if (r.isEmpty) {
          // Transient empty is not the end (no button left to
          // retry with): retry the same page, end after 3.
          if (++_moreFails >= 3) _moreEnd = true;
        } else {
          // Page answered but every card was a duplicate (site
          // ignoring the page param): advance, end after 2 stale.
          _page++;
          if (++_moreFails >= 2) _moreEnd = true;
        }
      });
    } catch (e) {
      if (kDebugMode) debugPrint('adult category more failed: $e');
      if (mounted && ++_moreFails >= 3) {
        setState(() => _moreEnd = true);
      }
    } finally {
      if (mounted) setState(() => _moreBusy = false);
    }
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.name)),
      body: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: AdultFilterBar(
              filter: _filter,
              savedOnly: _savedOnly,
              onChanged: (bool trailerChanged) {
                setState(() {});
                if (trailerChanged) _load();
              },
              onSavedOnly: (bool v) =>
                  setState(() => _savedOnly = v),
              onCategory: () async {
                final String? name =
                    await adultCategorySheet(context);
                if (name == null || !mounted) return;
                pushOnce(
                    context,
                    opaqueRoute<void>(
                        (_) => _AdultCategoryScreen(name: name)));
              },
            ),
          ),
          _verifyChips(_verify, _verifyOpened, _q,
              () => _load(preserve: true)),
          if (_busy) const LinearProgressIndicator(),
          Expanded(
            child: _busy && _items.isEmpty
                ? const Center(child: CircularProgressIndicator())
                : _shown.isEmpty
                    ? (_items.isNotEmpty && !_moreEnd
                        // Filtered-empty: scrollable surface so
                        // bottom-scroll can fetch page 2+.
                        ? ListView(
                            controller: _scroll.controller,
                            physics:
                                const AlwaysScrollableScrollPhysics(),
                            children: <Widget>[
                              const Padding(
                                  padding: EdgeInsets.only(top: 24),
                                  child: Center(
                                      child: Text(
                                          'Nothing matches the filter — widen the duration'))),
                              SizedBox(
                                  height: MediaQuery.sizeOf(context)
                                          .height *
                                      1.2),
                            ],
                          )
                        : Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                Text(_items.isEmpty
                                    ? 'No videos found'
                                    : 'Nothing matches the filter — widen the duration'),
                                TextButton(
                                    onPressed: _load,
                                    child: const Text('Retry')),
                              ],
                            ),
                          ))
                    : _grid(context, _shown,
                        bottomPad: true,
                        controller: _scroll.controller,
                        loadingMore: _moreBusy),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------- Jerk Frames
// Old PHX screen (v5 94-116s): search pill + filter icon, source
// chips All / Western / JAV / Babepedia / Freeones / Mitaku /
// EroPuru, tab chips per source (New/Popular, Latest/Models/Studios,
// Latest/Hot/A-Z...), 2-col gallery cards (title overlaid bottom),
// tap = gallery photos -> photo viewer. Data: the same public
// gallery sites the old app parsed (pornpics/javpics/babepedia/
// freeones/kiutaku/eropuru) via adultGet + generic anchor/img parse;
// a source that returns nothing shows Retry + Open site, never fake
// cards.
/// Old build-115 gallery pics, exact per-source parse (phxPpPics /
/// phxJpPics / phxBbPics / phxFoPics / phxMkPics / phxErPics in
/// Onair2.0-build-115 index.html, identical in NoirGlassTV APK):
/// ONLY the album's own pictures. The generic every-href/src scan
/// pulled related-gallery thumbs and thumb+full doubles (16-pic
/// album showed 51). Null = unknown host (generic fallback).
List<String>? _oldGalleryPics(String html, String url) {
  final String host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  final String origin = Uri.tryParse(url)?.origin ?? '';
  String abs(String u) {
    u = u.replaceAll('&amp;', '&').trim();
    if (u.startsWith('//')) return 'https:$u';
    if (u.startsWith('/')) return '$origin$u';
    return u;
  }

  final List<String> out = <String>[];
  final Set<String> seen = <String>{};
  void add(String u) {
    final String f = abs(u);
    if (f.startsWith('http') && seen.add(f)) out.add(f);
  }

  if (host.contains('javpics')) {
    for (final RegExpMatch m in RegExp(
            r'''<a\b[^>]*href="(/images/[^"]+\.(?:jpe?g|png|webp))"''',
            caseSensitive: false)
        .allMatches(html)) {
      add(m.group(1) ?? '');
    }
  } else if (host.contains('babepedia')) {
    for (final RegExpMatch m in RegExp(
            r"""<a\b[^>]*href=['"](/galleries/[^'"]+\.(?:jpe?g|png|webp))['"]""",
            caseSensitive: false)
        .allMatches(html)) {
      add(m.group(1) ?? '');
    }
  } else if (host.contains('freeones')) {
    for (final RegExpMatch m in RegExp(
            r'''<a\b([^>]*\blightgallery-item\b[^>]*)>\s*<img\b''',
            caseSensitive: false)
        .allMatches(html)) {
      final String at = m.group(1) ?? '';
      if (at.contains('data-gallery-sponsor')) continue;
      final RegExpMatch? hr =
          RegExp(r'''(?:^|\s)href=["']([^"']+)["']''').firstMatch(at);
      if (hr != null) add(hr.group(1) ?? '');
    }
  } else if (host.contains('kiutaku')) {
    final RegExpMatch? a = RegExp(
            r'<div class="article-fulltext">([\s\S]*?)</div>\s*<hr>')
        .firstMatch(html);
    if (a == null) return out;
    for (final RegExpMatch m in RegExp(
            r"""https?://mitaku\.net/wp-content/uploads/[^"'\s<>]+\.(?:jpe?g|png|webp)""",
            caseSensitive: false)
        .allMatches(a.group(1) ?? '')) {
      final String f = m.group(0) ?? '';
      if (RegExp(r'-Cover(?:-\d+x\d+)?\.').hasMatch(f)) continue;
      add(f);
    }
  } else if (host.contains('mitaku')) {
    // Real mitaku.net WordPress post (daily-new galleries live
    // here first; the kiutaku mirror lags days behind). Scope to
    // the post article so related-post covers never leak in, drop
    // the cover, and keep one URL per photo stem (WP serves the
    // same photo at several -<w>x<h> sizes plus the full size).
    String scope = RegExp(r'<article\b[^>]*>([\s\S]*?)</article>',
                caseSensitive: false)
            .firstMatch(html)
            ?.group(1) ??
        html;
    final Map<String, String> byStem = <String, String>{};
    final List<String> order = <String>[];
    for (final RegExpMatch m in RegExp(
            r"""https?://mitaku\.net/wp-content/uploads/[^"'\s<>]+\.(?:jpe?g|png|webp)""",
            caseSensitive: false)
        .allMatches(scope)) {
      final String f = m.group(0) ?? '';
      if (RegExp(r'-Cover(?:-\d+x\d+)?\.', caseSensitive: false)
          .hasMatch(f)) {
        continue;
      }
      final String stem = f
          .toLowerCase()
          .replaceAll(RegExp(r'-\d+x\d+(?=\.(?:jpe?g|png|webp)$)'), '')
          .replaceAll(RegExp(r'-scaled(?=\.(?:jpe?g|png|webp)$)'), '');
      final String? prev = byStem[stem];
      if (prev == null) {
        byStem[stem] = f;
        order.add(stem);
      } else if (RegExp(r'-\d+x\d+\.(?:jpe?g|png|webp)$',
                  caseSensitive: false)
              .hasMatch(prev) &&
          !RegExp(r'-\d+x\d+\.(?:jpe?g|png|webp)$',
                  caseSensitive: false)
              .hasMatch(f)) {
        // Full size beats a resized variant of the same photo.
        byStem[stem] = f;
      }
      if (order.length >= 300) break;
    }
    for (final String stem in order) {
      add(byStem[stem] ?? '');
    }
  } else if (host.contains('eropuru')) {
    for (final RegExpMatch m in RegExp(
            r'''<li[^>]*class=["'][^"']*photo-grid__item[^"']*["'][^>]*>([\s\S]*?)</li>''')
        .allMatches(html)) {
      final RegExpMatch? im = RegExp(r'''<img\b[^>]*\bsrc=["']([^"']+)["']''')
          .firstMatch(m.group(1) ?? '');
      if (im != null) add(im.group(1) ?? '');
    }
  } else if (host.contains('pornpics')) {
    for (final RegExpMatch m
        in RegExp(r'<li[^>]*thumbwook[^>]*>([\s\S]*?)</li>')
            .allMatches(html)) {
      final RegExpMatch? a = RegExp(
              r"""<a\b[^>]*href=['"]([^'"]+\.(?:jpe?g|png|webp)(?:\?[^'"]*)?)['"][^>]*>""",
              caseSensitive: false)
          .firstMatch(m.group(1) ?? '');
      if (a != null) add(a.group(1) ?? '');
    }
  } else {
    return null;
  }
  return out;
}

/// Old phxGalLoad pagination: Mitaku ?page=N, EroPuru ?p=N, at
/// most 10 pages, deduped by full-size URL.
Future<List<String>> _oldGalleryAll(String html, String url) async {
  final List<String>? first = _oldGalleryPics(html, url);
  if (first == null || first.isEmpty) return first ?? <String>[];
  final String host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  int total = 1;
  String param = '';
  if (host.contains('kiutaku')) {
    param = 'page';
    for (final RegExpMatch m
        in RegExp(r'''href=["']/\d+\?page=(\d+)["']''').allMatches(html)) {
      final int n = int.tryParse(m.group(1) ?? '') ?? 1;
      if (n > total) total = n;
    }
  } else if (host.contains('eropuru')) {
    param = 'p';
    final RegExpMatch? m =
        RegExp(r'(\d[\d,]*)\s*[～~〜]\s*(\d[\d,]*)\s*件目\s*/\s*(\d[\d,]*)\s*件中')
            .firstMatch(html);
    if (m != null) {
      int v(int i) => int.tryParse((m.group(i) ?? '').replaceAll(',', '')) ?? 0;
      final int x = v(1), y = v(2), tot = v(3);
      if (tot > 0 && !(x == 1 && y >= tot)) {
        int per = y - x + 1;
        if (y >= tot) per = url.contains('/okini/') ? 50 : 5;
        if (per > 0) total = (tot / per).ceil();
      }
    }
  }
  if (total <= 1 || param.isEmpty) return first;
  final String sep = url.contains('?') ? '&' : '?';
  final int last = total > 10 ? 10 : total;
  final List<AdultFetchResult> pages =
      await Future.wait(<Future<AdultFetchResult>>[
    for (int n = 2; n <= last; n++)
      adultGet('$url$sep$param=$n', timeoutSec: 18)
          .catchError((Object _) => AdultFetchResult(0, '', url)),
  ]);
  final Set<String> seen = first.toSet();
  for (final AdultFetchResult r in pages) {
    if (!r.ok) continue;
    for (final String f in _oldGalleryPics(r.body, url) ?? <String>[]) {
      if (seen.add(f)) first.add(f);
    }
  }
  return first;
}

/// Mitaku.net gallery retry through the hidden browser page:
/// mitaku.net Cloudflare-walls plain fetches on some lines, the
/// rendered page still carries the post's own uploads. Mitaku
/// hosts only; [] on any failure (caller keeps its honest empty).
Future<List<String>> _mitakuHiddenPics(String url) async {
  final String host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  if (host != 'mitaku.net' && !host.endsWith('.mitaku.net')) {
    return <String>[];
  }
  try {
    final String? html = await nativeHiddenPage(url,
        waitFor: 'wp-content/uploads', timeoutSec: 16);
    if (html == null) return <String>[];
    return _oldGalleryPics(html, url) ?? <String>[];
  } catch (e) {
    if (kDebugMode) debugPrint('mitaku hidden pics failed: $e');
    return <String>[];
  }
}

class _GalleryCard {
  const _GalleryCard(this.title, this.url, this.thumb, this.source,
      {this.directory = false});
  final String title;
  final String url;
  final String thumb;
  final String source;
  // Directory row (Stars/Tags/Channels/A-Z/...): tap searches this
  // name inside the source instead of opening a gallery page.
  final bool directory;
}

class JerkFramesScreen extends StatefulWidget {
  const JerkFramesScreen({super.key});
  @override
  State<JerkFramesScreen> createState() => _JerkFramesState();
}

class _JerkFramesState extends State<JerkFramesScreen> with _GateLoad {
  String _src = 'All';
  String _tab = 'New';
  String _q = '';
  bool _busy = true;
  List<_GalleryCard> _cards = <_GalleryCard>[];
  int _gen = 0;
  int _page = 0;
  bool _canMore = false;
  final ScrollController _gridScroll = ScrollController();
  // Last good page-0 results per source|tab|query: a transient
  // failure shows these instantly instead of 'Nothing found'.
  static final Map<String, List<_GalleryCard>> _lastGood =
      <String, List<_GalleryCard>>{};
  // Per-source verify state: ok | empty | failed. A failed/blocked
  // source surfaces Open site (Verify), never silently vanishes.
  final Map<String, String> _srcState = <String, String>{};

  // Old phxTabs, exact: Babepedia/Freeones have one tab only.
  static const Map<String, List<String>> _tabs = <String, List<String>>{
    'All': <String>['New', 'Popular'],
    'Western': <String>['Popular', 'Stars', 'Tags', 'Channels', 'Creators'],
    'JAV': <String>['Latest', 'Models', 'Studios'],
    'Babepedia': <String>['New'],
    'Freeones': <String>['Latest'],
    'Mitaku': <String>['Latest', 'Hot', 'A-Z'],
    'EroPuru': <String>[
      'Latest', 'Actresses', 'Series', 'Tags', 'Makers', 'Directors',
      'Genres', 'Days'
    ],
  };

  static const Map<String, String> _bases = <String, String>{
    'Western': 'https://www.pornpics.com',
    'JAV': 'https://javpics.com',
    'Babepedia': 'https://www.babepedia.com',
    'Freeones': 'https://www.freeones.com',
    'Mitaku': 'https://kiutaku.com',
    'EroPuru': 'https://www.eropuru.com',
  };

  static const List<String> _javStudios = <String>[
    'Heyzo', '1Pondo', 'Caribbeancom', 'CosPuri', 'Amateur',
    'GirlsDelta', 'SpermMania', 'FellatioJapan', 'UraLesbian',
    'TokyoFaceFuck', 'HandjobJapan', 'LegsJapan', 'Afterschool',
    'Lollipopgirls', 'Cumbuffet',
  ];

  bool get _directoryTab =>
      (_src == 'Western' && _tab != 'Popular') ||
      (_src == 'JAV' && _tab == 'Studios') ||
      (_src == 'Mitaku' && _tab == 'A-Z') ||
      (_src == 'EroPuru' && _tab != 'Latest' && _tab != 'Days');

  @override
  void initState() {
    super.initState();
    _gridScroll.addListener(_onGridScroll);
    gateLoad(_load);
  }

  @override
  void dispose() {
    _gridScroll.removeListener(_onGridScroll);
    _gridScroll.dispose();
    super.dispose();
  }

  /// Infinite scroll (no Load more button): near the bottom the
  /// next page loads by itself.
  void _onGridScroll() {
    if (!_gridScroll.hasClients || _busy || !_canMore) return;
    final ScrollPosition pos = _gridScroll.position;
    if (pos.pixels >= pos.maxScrollExtent - 900) _load(more: true);
  }

  String get _cacheKey => '$_src|$_tab|${_q.trim().toLowerCase()}';

  String _slug(String q) => q
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');

  /// Old phxRoot URLs, page-aware. Search shapes are per-source
  /// (Babepedia First_Last, JAV /porn/<slug>, Freeones ?s=, ...),
  /// never one guessed slug for every site.
  String _urlFor(String src, {int page = 0, bool reversed = false}) {
    final String base = _bases[src] ?? '';
    final String q = _q.trim();
    if (q.isNotEmpty) {
      final List<String> words =
          q.split(RegExp(r'\s+')).where((String w) => w.isNotEmpty).toList();
      final String name = reversed && words.length > 1
          ? words.reversed.join(' ')
          : q;
      return switch (src) {
        'Western' => page == 0
            ? '$base/?q=${Uri.encodeQueryComponent(q)}'
            : '$base/search/srch.php?q=${Uri.encodeQueryComponent(q)}'
                '&lang=en&limit=20&offset=${page * 20}',
        'JAV' => '$base/porn/${_slug(name)}${page > 0 ? '/${page + 1}' : ''}',
        'Babepedia' =>
          '$base/babe/${Uri.encodeComponent(name.split(RegExp(r'\s+')).map((String w) => w.isEmpty ? w : '${w[0].toUpperCase()}${w.substring(1).toLowerCase()}').join('_'))}/',
        'Freeones' => '$base/?s=${Uri.encodeQueryComponent(q)}',
        'Mitaku' =>
          '$base/?search=${Uri.encodeQueryComponent(q)}${page > 0 ? '&start=${page * 20}' : ''}',
        _ =>
          '$base/search/?q=${Uri.encodeQueryComponent(q)}&p=${page + 1}',
      };
    }
    // All + Popular must mean popular on every source that has
    // one, not each source's first tab under a Popular label.
    final String tab = src == _src
        ? _tab
        : (_src == 'All' && _tab == 'Popular' && src == 'Mitaku'
            ? 'Hot'
            : _tabs[src]!.first);
    return switch (src) {
      'Western' => switch (tab) {
          'Stars' => '$base/pornstars/list/',
          'Tags' => '$base/tags/',
          'Channels' => '$base/channels/${page > 0 ? '${page + 1}/' : ''}',
          'Creators' => '$base/creators/${page > 0 ? '${page + 1}/' : ''}',
          _ => '$base/popular/?limit=20&offset=${page * 20}',
        },
      'JAV' => _src == 'All' && _tab == 'Popular'
          ? '$base/porn/${page + 2}'
          : '$base/porn${page > 0 ? '/${page + 1}' : ''}',
      'Babepedia' => '$base/',
      'Freeones' => '$base/photos/',
      'Mitaku' => switch (tab) {
          'Hot' => '$base/hot${page > 0 ? '?start=${page * 20}' : ''}',
          'A-Z' => 'https://mitaku.net/a-z-cosplayers/',
          _ => '$base/${page > 0 ? '?start=${page * 20}' : ''}',
        },
      _ => switch (tab) {
          'Actresses' =>
            '$base/zyoyu/mst/${<String>['a', 'k', 's', 't', 'n', 'h', 'm', 'y', 'r', 'w'][page.clamp(0, 9)]}',
          'Series' => '$base/sirizu/index.html',
          'Tags' => '$base/tag/index.html',
          'Makers' => '$base/maker/index.html',
          'Directors' => '$base/kantoku/index.html',
          'Genres' => '$base/janru/index.html',
          'Days' => '$base/ymd/index.html',
          _ => '$base/okini/index.html${page > 0 ? '?p=${page + 1}' : ''}',
        },
    };
  }

  String _clean(String t) => t
      .replaceAll('&amp;', '&')
      .replaceAll('&#39;', "'")
      .replaceAll('&apos;', "'")
      .replaceAll('&quot;', '"')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll(RegExp(r'<[^>]+>'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  String _absUrl(String u, String base) {
    u = _clean(u);
    if (u.startsWith('//')) return 'https:$u';
    if (u.startsWith('/')) return '$base$u';
    return u;
  }

  String _attrOf(String tag, String name) =>
      RegExp('(?:^|\\s)$name=["\']([^"\']*)["\']', caseSensitive: false)
              .firstMatch(tag)
              ?.group(1) ??
          '';

  /// Old per-site parsers (phxErList/phxJpList/phxFoList/
  /// phxMkList/phxBbList/phxPpList), restored: the generic
  /// anchor+img-extension parse missed these sites' real markup
  /// (Freeones CDN thumbs have no extension, Mitaku thumbs are
  /// not inside the title anchor, EroPuru names sit outside the
  /// anchor) — that was the intermittent 'Nothing found'.
  List<_GalleryCard> _parseSpecific(String html, String src, String base) {
    final List<_GalleryCard> out = <_GalleryCard>[];
    final Set<String> seen = <String>{};
    void add(String title, String url, String thumb) {
      url = _absUrl(url, base);
      thumb = _absUrl(thumb, base);
      if (!url.startsWith('http') || !seen.add(url)) return;
      if (thumb.contains('1px') || thumb.startsWith('data:')) thumb = '';
      if (thumb.isEmpty) return;
      title = _clean(title);
      if (title.isEmpty) {
        title = Uri.tryParse(url)
                ?.pathSegments
                .where((String e) => e.isNotEmpty)
                .lastOrNull
                ?.replaceAll(RegExp(r'[-_]+'), ' ')
                .trim() ??
            src;
      }
      out.add(_GalleryCard(title, url, thumb, src));
    }

    switch (src) {
      case 'EroPuru':
        for (final RegExpMatch m in RegExp(
                r"""<li[^>]*class=["'][^"']*collect-box__item[^"']*["'][^>]*>([\s\S]*?)</li>""",
                caseSensitive: false)
            .allMatches(html)) {
          final String li = m.group(1) ?? '';
          final String href = RegExp(r"""<a\b[^>]*href=["']([^"']+)["']""",
                      caseSensitive: false)
                  .firstMatch(li)
                  ?.group(1) ??
              '';
          if (!RegExp(
                  r'/(okini|zyoyu|sirizu|tag|ymd|kantoku|janru|maker|package)/')
              .hasMatch(href)) {
            continue;
          }
          final String img = RegExp(r"""<img\b[^>]*src=["']([^"']+)["']""",
                      caseSensitive: false)
                  .firstMatch(li)
                  ?.group(1) ??
              '';
          final String name = RegExp(
                      r"""class=["'][^"']*collect-box__name[^"']*["'][^>]*>([^<]*)<""",
                      caseSensitive: false)
                  .firstMatch(li)
                  ?.group(1) ??
              '';
          add(name, href, img);
          if (out.length >= 120) break;
        }
      case 'JAV':
        for (final RegExpMatch m in RegExp(
                r"""<div class="pinbox[^"]*"[^>]*>\s*<a\b[^>]*href="(/porn/[^"#?]+)"[^>]*>\s*<img\b[^>]*src="([^"]+)"[^>]*>""",
                caseSensitive: false)
            .allMatches(html)) {
          final String slug = (m.group(1) ?? '').split('/').lastOrNull ?? '';
          add(slug.replaceAll(RegExp(r'[-_]+'), ' '), m.group(1) ?? '',
              m.group(2) ?? '');
          if (out.length >= 120) break;
        }
      case 'Freeones':
        for (final RegExpMatch m in RegExp(
                r"""<a\b[^>]*href=["']((?:https?://www\.freeones\.com)?/photos/([a-z0-9-]+)/)["'][^>]*>\s*<img\b([^>]*)>""",
                caseSensitive: false)
            .allMatches(html)) {
          final String imgTag = m.group(3) ?? '';
          String thumb = _attrOf(imgTag, 'data-src');
          if (thumb.isEmpty) thumb = _attrOf(imgTag, 'src');
          final String title = _attrOf(imgTag, 'title').isNotEmpty
              ? _attrOf(imgTag, 'title')
              : _attrOf(imgTag, 'alt');
          add(
              title.isNotEmpty
                  ? title
                  : (m.group(2) ?? '').replaceAll('-', ' '),
              m.group(1) ?? '',
              thumb.replaceAll('&amp;', '&'));
          if (out.length >= 120) break;
        }
      case 'Mitaku':
        final RegExp rowRe =
            RegExp(r'<div class="items-row[^>]*data-id="(\d+)">');
        final List<RegExpMatch> rows = rowRe.allMatches(html).toList();
        for (int i = 0; i < rows.length; i++) {
          final int from = rows[i].end;
          final int to = i + 1 < rows.length ? rows[i + 1].start : html.length;
          final String chunk = html.substring(from, to);
          final String img =
              RegExp(r"""<img\b[\s\S]*?src=["']([^"']+)["']""",
                          caseSensitive: false)
                      .firstMatch(chunk)
                      ?.group(1) ??
                  '';
          if (img.contains('-800x445')) continue;
          final String title = _clean(RegExp(
                      r'<h2>\s*<a\b[^>]*>([\s\S]*?)</a>',
                      caseSensitive: false)
                  .firstMatch(chunk)
                  ?.group(1) ??
              '');
          if (title.isEmpty ||
              RegExp(r'\(Video\)', caseSensitive: false).hasMatch(title)) {
            continue;
          }
          add(title.replaceAll(RegExp(r'\s*-\s*Mitaku\s*$'), ''),
              '$base/${rows[i].group(1)}', img);
          if (out.length >= 120) break;
        }
      case 'Babepedia':
        for (final RegExpMatch m in RegExp(
                r"""<a\b[^>]*href=["'](/gallery/([^/"'?#]+)/(\d+))["'][^>]*>\s*<img\b([^>]*)>\s*(?:<span class=["']thumbtext["']>([\s\S]*?)</span>)?""",
                caseSensitive: false)
            .allMatches(html)) {
          final String imgTag = m.group(4) ?? '';
          String thumb = _attrOf(imgTag, 'data-src');
          if (thumb.isEmpty) thumb = _attrOf(imgTag, 'src');
          add(
              (m.group(5) ?? '').isNotEmpty
                  ? (m.group(5) ?? '')
                  : _attrOf(imgTag, 'alt'),
              m.group(1) ?? '',
              thumb);
          if (out.length >= 120) break;
        }
      case 'Western':
        for (final RegExpMatch m in RegExp(
                r"""<li[^>]*class=['"][^'"]*thumbwook[^'"]*['"][^>]*>([\s\S]*?)</li>""",
                caseSensitive: false)
            .allMatches(html)) {
          final String li = m.group(1) ?? '';
          final RegExpMatch? a = RegExp(
                  r"""<a\b[^>]*href=['"]([^'"]*/galleries/[^'"]+)['"][^>]*>""",
                  caseSensitive: false)
              .firstMatch(li);
          if (a == null) continue;
          final String thumb =
              RegExp(r"""data-src=['"]([^'"]+)['"]""").firstMatch(li)?.group(1) ??
                  RegExp(r"""<img\b[^>]*src=['"]([^'"]+)['"]""")
                      .firstMatch(li)
                      ?.group(1) ??
                  '';
          final String title = RegExp(r"""\btitle=['"]([^'"]*)['"]""")
                  .firstMatch(a.group(0) ?? '')
                  ?.group(1) ??
              RegExp(r"""\balt=['"]([^'"]*)['"]""").firstMatch(li)?.group(1) ??
              '';
          add(title, a.group(1) ?? '', thumb);
          if (out.length >= 120) break;
        }
    }
    return out;
  }

  List<_GalleryCard> _parse(String html, String src, String base) {
    // Specific old parser first; generic only as fallback
    // (directory tabs still ride the generic no-thumb path).
    if (!(src == _src && _directoryTab && _q.trim().isEmpty)) {
      final List<_GalleryCard> specific = _parseSpecific(html, src, base);
      if (specific.isNotEmpty) return specific;
    }
    // PornPics search paging answers JSON (old phxJson), not HTML.
    final String trimmed = html.trim();
    if (trimmed.startsWith('[') || trimmed.startsWith('{')) {
      try {
        final dynamic j = jsonDecode(trimmed);
        final List<dynamic> items = j is List
            ? j
            : j is Map
                ? (j['items'] ?? j['data'] ?? j['galleries'] ?? <dynamic>[])
                    as List<dynamic>
                : <dynamic>[];
        final List<_GalleryCard> out = <_GalleryCard>[];
        final Set<String> seen = <String>{};
        for (final dynamic e in items) {
          if (e is! Map) continue;
          String u = '${e['g_url'] ?? e['url'] ?? e['link'] ?? ''}';
          if (u.startsWith('/')) u = '$base$u';
          if (!u.startsWith('http') || !seen.add(u)) continue;
          String thumb =
              '${e['t_url_460'] ?? e['t_url'] ?? e['thumb'] ?? e['img'] ?? ''}';
          if (thumb.startsWith('/')) thumb = '$base$thumb';
          if (thumb.contains('1px')) thumb = '';
          out.add(_GalleryCard(
              _clean('${e['desc'] ?? e['title'] ?? e['alt'] ?? src}'),
              u,
              thumb,
              src));
          if (out.length >= 120) break;
        }
        if (out.isNotEmpty) return out;
      } catch (e) {
        if (kDebugMode) debugPrint('jerk json parse failed: $e');
      }
    }
    final List<_GalleryCard> out = <_GalleryCard>[];
    final Set<String> seen = <String>{};
    final bool directory = src == _src && _directoryTab && _q.trim().isEmpty;
    final RegExp re = RegExp(
        r'''<a\b[^>]*href=["']([^"']+)["'][^>]*>([\s\S]{0,900}?)</a>''',
        caseSensitive: false);
    for (final RegExpMatch m in re.allMatches(html)) {
      if (out.length >= 120) break;
      String href = _clean(m.group(1) ?? '');
      final String inner = m.group(2) ?? '';
      if (href.startsWith('//')) href = 'https:$href';
      if (href.startsWith('/')) href = '$base$href';
      final Uri? uri = Uri.tryParse(href);
      if (uri == null || !href.startsWith('http')) continue;
      // Same-site rows only: ads/social/nav links are not galleries.
      final String host = uri.host.toLowerCase();
      final String baseHost = Uri.parse(base).host.toLowerCase();
      final bool sameSite = host == baseHost ||
          host.endsWith('.${baseHost.replaceFirst('www.', '')}') ||
          (src == 'Mitaku' && host.endsWith('mitaku.net'));
      if (!sameSite) continue;
      final String path = uri.path.toLowerCase();
      if (path == '/' ||
          RegExp(r'/(login|signup|register|contact|about|privacy|terms|dmca|2257)(/|$)')
              .hasMatch(path)) {
        continue;
      }
      final RegExpMatch? img = RegExp(
              r'''(?:data-src|data-lazy-src|data-original|src)=["']([^"']+\.(?:jpg|jpeg|png|webp)[^"']*)["']''',
              caseSensitive: false)
          .firstMatch(inner);
      String thumb = img?.group(1) ?? '';
      if (thumb.startsWith('//')) thumb = 'https:$thumb';
      if (thumb.startsWith('/')) thumb = '$base$thumb';
      if (thumb.contains('1px') ||
          thumb.toLowerCase().contains('logo') ||
          thumb.toLowerCase().contains('avatar') ||
          thumb.toLowerCase().contains('icon')) {
        thumb = '';
      }
      if (thumb.isEmpty && !directory) continue;
      if (!seen.add(href)) continue;
      String title = _clean(RegExp(r'''title=["']([^"']+)["']''')
                  .firstMatch(m.group(0) ?? '')
                  ?.group(1) ??
              RegExp(r'''alt=["']([^"']+)["']''')
                  .firstMatch(inner)
                  ?.group(1) ??
              inner);
      // Mitaku video posts are not photo galleries (old rule: title
      // "(Video)" or -800x445 cover — both signals).
      if (src == 'Mitaku' &&
          (RegExp(r'\(Video\)', caseSensitive: false).hasMatch(title) ||
              thumb.contains('-800x445'))) {
        continue;
      }
      if (title.isEmpty || title.length > 160) {
        title = uri.pathSegments
                .where((String e) => e.isNotEmpty)
                .lastOrNull
                ?.replaceAll(RegExp(r'[-_]+'), ' ')
                .trim() ??
            src;
      }
      out.add(_GalleryCard(title, href, thumb, src,
          directory: directory));
    }
    return out;
  }

  /// Mitaku Worker fallback (old phxMkWorker): direct kiutaku empty/
  /// blocked -> sport Worker /mk cards; A-Z names search kiutaku.
  Future<List<_GalleryCard>> _mitakuWorker(int page) async {
    try {
      final String tab = _q.trim().isNotEmpty
          ? 'new'
          : _tab == 'Hot'
              ? 'hot'
              : _tab == 'A-Z'
                  ? 'az'
                  : 'new';
      final String url = '$sportWorkerUrl/mk?tab=$tab'
          '${_q.trim().isEmpty ? '' : '&q=${Uri.encodeQueryComponent(_q.trim())}'}'
          '&page=$page';
      final AdultFetchResult r = await adultGet(url, timeoutSec: 18);
      if (!r.ok) return <_GalleryCard>[];
      final dynamic j = jsonDecode(r.body);
      if (j is! Map || j['ok'] != true) return <_GalleryCard>[];
      if (tab == 'az' && j['models'] is List) {
        return <_GalleryCard>[
          for (final dynamic e in j['models'] as List<dynamic>)
            if (e is Map && '${e['name'] ?? ''}'.isNotEmpty)
              _GalleryCard('${e['name']}', '${e['u'] ?? ''}', '',
                  'Mitaku',
                  directory: true),
        ];
      }
      if (j['creators'] is List) {
        return <_GalleryCard>[
          for (final dynamic e in j['creators'] as List<dynamic>)
            if (e is Map && '${e['u'] ?? ''}'.startsWith('http'))
              _GalleryCard('${e['t'] ?? 'Mitaku'}', '${e['u']}',
                  '${e['i'] ?? ''}', 'Mitaku'),
        ];
      }
    } catch (e) {
      if (kDebugMode) debugPrint('mitaku worker failed: $e');
    }
    return <_GalleryCard>[];
  }

  /// Real mitaku.net WordPress list (home / search / page N):
  /// document order IS newest-first, so daily-new galleries sit
  /// on top. The kiutaku mirror this tab used to read lags days
  /// behind (live 2026-12-27: kiutaku top = 22 Dec post, the
  /// same top the phone showed, while mitaku.net already had
  /// 26 Dec posts) — that lag was the stale Latest. One card
  /// per post anchor carrying an uploads cover; tag/category/
  /// page/author anchors and video posts never seat.
  List<_GalleryCard> _parseMitakuWp(String html) {
    final Map<String, String> titles = <String, String>{};
    for (final RegExpMatch m in RegExp(
            r'''<h[123]\b[^>]*>\s*<a\b[^>]*href=["'](https?://(?:www\.)?mitaku\.net/[^"']+)["'][^>]*>([\s\S]*?)</a>''',
            caseSensitive: false)
        .allMatches(html)) {
      final String u = _mitakuPostUrl(m.group(1) ?? '');
      final String t = _clean(m.group(2) ?? '');
      if (u.isNotEmpty && t.isNotEmpty) titles[u] = t;
    }
    final List<_GalleryCard> out = <_GalleryCard>[];
    final Set<String> seen = <String>{};
    for (final RegExpMatch m in RegExp(
            r'''<a\b([^>]*?)href=["'](https?://(?:www\.)?mitaku\.net/[^"']+)["']([^>]*)>([\s\S]{0,1400}?)</a>''',
            caseSensitive: false)
        .allMatches(html)) {
      final String url = _mitakuPostUrl(m.group(2) ?? '');
      // Not seen.add yet: a title-only anchor for the same post
      // may come before its cover anchor.
      if (url.isEmpty || seen.contains(url)) continue;
      final String inner = m.group(4) ?? '';
      final RegExpMatch? img =
          RegExp(r'<img\b([^>]*)>', caseSensitive: false)
              .firstMatch(inner);
      if (img == null) continue;
      final String imgTag = img.group(1) ?? '';
      String thumb = _attrOf(imgTag, 'data-src');
      if (thumb.isEmpty) thumb = _attrOf(imgTag, 'data-lazy-src');
      if (thumb.isEmpty) thumb = _attrOf(imgTag, 'src');
      if (thumb.isEmpty) {
        final String srcset = _attrOf(imgTag, 'srcset');
        if (srcset.isNotEmpty) {
          thumb = srcset.split(',').first.trim().split(RegExp(r'\s+')).first;
        }
      }
      thumb = _absUrl(thumb, 'https://mitaku.net');
      final String low = thumb.toLowerCase();
      if (!low.contains('mitaku.net/wp-content/uploads/') ||
          low.contains('-800x445') ||
          low.contains('1px') ||
          low.contains('logo') ||
          low.contains('avatar')) {
        continue;
      }
      String title = titles[url] ?? '';
      if (title.isEmpty) title = _clean(_attrOf(imgTag, 'alt'));
      if (title.isEmpty) {
        title = _clean(_attrOf('${m.group(1)} ${m.group(3)}', 'title'));
      }
      title = title.replaceAll(RegExp(r'\s*-\s*Mitaku\s*$'), '').trim();
      if (RegExp(r'\(Video\)', caseSensitive: false).hasMatch(title)) {
        continue;
      }
      if (title.isEmpty) {
        title = Uri.parse(url)
            .pathSegments
            .where((String e) => e.isNotEmpty)
            .last
            .replaceAll(RegExp(r'[-_]+'), ' ')
            .trim();
      }
      if (title.isEmpty) continue;
      seen.add(url);
      out.add(_GalleryCard(title, url, thumb, 'Mitaku'));
      if (out.length >= 120) break;
    }
    return out;
  }

  /// A mitaku.net post URL or '' — single slug segment only, so
  /// /tag/, /category/, /page/, /author/ and index pages (the
  /// A-Z directory included) can never seat as a gallery card.
  String _mitakuPostUrl(String raw) {
    final Uri? uri = Uri.tryParse(_clean(raw));
    if (uri == null) return '';
    final String host = uri.host.toLowerCase();
    if (host != 'mitaku.net' && host != 'www.mitaku.net') return '';
    final List<String> seg =
        uri.pathSegments.where((String e) => e.isNotEmpty).toList();
    if (seg.length != 1) return '';
    final String slug = seg.single.toLowerCase();
    if (const <String>{
      'a-z-cosplayers',
      'feed',
      'wp-admin',
      'wp-login.php',
      'hot',
      'search',
    }.contains(slug)) {
      return '';
    }
    return 'https://mitaku.net/${seg.single}/';
  }

  /// Mitaku Latest/search straight from mitaku.net (newest
  /// first, daily-new included): plain fetch first, hidden
  /// browser page when Cloudflare walls it. [] = caller falls
  /// back to the kiutaku/Worker path exactly as before.
  Future<List<_GalleryCard>> _mitakuDirect(int page) async {
    final String q = _q.trim();
    final String url = q.isNotEmpty
        ? (page == 0
            ? 'https://mitaku.net/?s=${Uri.encodeQueryComponent(q)}'
            : 'https://mitaku.net/page/${page + 1}/'
                '?s=${Uri.encodeQueryComponent(q)}')
        : (page == 0
            ? 'https://mitaku.net/'
            : 'https://mitaku.net/page/${page + 1}/');
    try {
      final AdultFetchResult r = await adultGet(url,
          timeoutSec: 18, referer: 'https://mitaku.net/');
      if (r.ok) {
        final List<_GalleryCard> cards = _parseMitakuWp(r.body);
        if (cards.isNotEmpty) return cards;
      }
      final String? html = await nativeHiddenPage(url,
          waitFor: 'wp-content/uploads', timeoutSec: 16);
      if (html != null) return _parseMitakuWp(html);
    } catch (e) {
      if (kDebugMode) debugPrint('mitaku direct failed: $e');
    }
    return <_GalleryCard>[];
  }

  Future<List<_GalleryCard>> _loadSource(String src, int page) async {
    if (src == 'JAV' && _src == 'JAV' && _tab == 'Studios' &&
        _q.trim().isEmpty) {
      _srcState[src] = 'ok';
      return <_GalleryCard>[
        for (final String name in _javStudios)
          _GalleryCard(name, '${_bases[src]}/porn/$name', '', src,
              directory: true),
      ];
    }
    try {
      // Mitaku: Worker + direct in parallel (old phxMkFeed raced
      // the Worker route) — whichever answers with cards wins,
      // no serial wait behind a hung kiutaku.
      final Future<List<_GalleryCard>>? mkWorker =
          src == 'Mitaku' ? _mitakuWorker(page) : null;
      // Mitaku Latest/search: mitaku.net itself races the
      // kiutaku mirror in parallel and wins whenever it answers
      // — the mirror lags days behind, so its cards are only
      // the fallback now. Hot/A-Z keep the old routes.
      final Future<List<_GalleryCard>>? mkDirect = src == 'Mitaku' &&
              (_q.trim().isNotEmpty ||
                  (_src == 'Mitaku' && _tab == 'Latest') ||
                  (_src == 'All' && _tab == 'New'))
          ? _mitakuDirect(page)
          : null;
      AdultFetchResult r =
          await adultGet(_urlFor(src, page: page), timeoutSec: 18);
      List<_GalleryCard> cards =
          r.ok ? _parse(r.body, src, _bases[src]!) : <_GalleryCard>[];
      // Name-order fallback (old Babepedia/JAV reversed-name retry).
      if (cards.isEmpty &&
          _q.trim().split(RegExp(r'\s+')).length > 1 &&
          (src == 'Babepedia' || src == 'JAV')) {
        r = await adultGet(_urlFor(src, page: page, reversed: true),
            timeoutSec: 18);
        if (r.ok) cards = _parse(r.body, src, _bases[src]!);
      }
      if (cards.isEmpty && mkWorker != null) {
        cards = await mkWorker;
      }
      if (mkDirect != null) {
        final List<_GalleryCard> direct = await mkDirect;
        if (direct.isNotEmpty) cards = direct;
      }
      // One retry on transient empty/failure: a single slow or
      // blocked answer must not become 'Nothing found'. A legit
      // empty search answer is not retried (no extra wait).
      if (cards.isEmpty &&
          (!r.ok ||
              r.blocked ||
              const <String>['EroPuru', 'JAV', 'Freeones', 'Mitaku']
                  .contains(src))) {
        await Future<void>.delayed(const Duration(milliseconds: 700));
        final AdultFetchResult r2 =
            await adultGet(_urlFor(src, page: page), timeoutSec: 18);
        if (r2.ok) {
          cards = _parse(r2.body, src, _bases[src]!);
          if (cards.isNotEmpty) r = r2;
        }
        if (cards.isEmpty && src == 'Mitaku') {
          cards = await _mitakuWorker(page);
        }
      }
      _srcState[src] =
          cards.isNotEmpty ? 'ok' : (r.blocked || !r.ok ? 'failed' : 'empty');
      return cards;
    } catch (e) {
      if (kDebugMode) debugPrint('jerk frames $src failed: $e');
      _srcState[src] = 'failed';
      return <_GalleryCard>[];
    }
  }

  Future<void> _load({bool more = false}) async {
    if (!AdultGate.open) return;
    final int gen = ++_gen;
    final int page = more ? _page + 1 : 0;
    final String key = _cacheKey;
    if (!more) {
      // Instant: last good results for this exact source/tab/query
      // render now; the fresh fetch replaces them when it lands.
      final List<_GalleryCard>? cached = _lastGood[key];
      setState(() {
        _busy = true;
        _cards = cached ?? <_GalleryCard>[];
        _canMore = false;
      });
      if (_gridScroll.hasClients) _gridScroll.jumpTo(0);
    } else {
      setState(() => _busy = true);
    }
    final List<String> srcs = _src == 'All'
        ? <String>['Western', 'JAV', 'Babepedia', 'Freeones', 'Mitaku', 'EroPuru']
        : <String>[_src];
    // Parallel sources, progressive paint: All waited for the
    // slowest of 6 sites before showing anything.
    final List<List<_GalleryCard>> all =
        List<List<_GalleryCard>>.filled(srcs.length, <_GalleryCard>[]);
    int landed = 0;
    bool anyMerged = false;
    void paint() {
      if (!mounted || gen != _gen) return;
      final List<_GalleryCard> merged = <_GalleryCard>[];
      final Set<String> seen = <String>{
        if (more) ..._cards.map((_GalleryCard c) => c.url),
      };
      // Interleave sources like the old multi-feed.
      for (int i = 0; merged.length < 240; i++) {
        bool any = false;
        for (final List<_GalleryCard> list in all) {
          if (i < list.length && seen.add(list[i].url)) {
            merged.add(list[i]);
            any = true;
          }
        }
        if (!any) break;
      }
      if (merged.isNotEmpty) anyMerged = true;
      final bool done = landed >= srcs.length;
      setState(() {
        if (merged.isNotEmpty || done) {
          // Transient failure keeps the cached cards on screen.
          if (merged.isNotEmpty || _cards.isEmpty) {
            _cards = more ? <_GalleryCard>[..._cards, ...merged] : merged;
          }
        }
        if (done) {
          _page = page;
          _canMore = anyMerged &&
              (!_directoryTab ||
                  (_src == 'EroPuru' && _tab == 'Actresses' && page < 9)) &&
              !(_src == 'Babepedia' || _src == 'Freeones');
          _busy = false;
          if (!more && _cards.isNotEmpty) _lastGood[key] = _cards;
        }
      });
    }

    await Future.wait(<Future<void>>[
      for (int i = 0; i < srcs.length; i++)
        _loadSource(srcs[i], page).then((List<_GalleryCard> cards) {
          all[i] = cards;
          landed++;
          paint();
        }).catchError((Object e) {
          if (kDebugMode) debugPrint('jerk load ${srcs[i]} failed: $e');
          landed++;
          paint();
        }),
    ]);
  }

  Future<void> _openGallery(_GalleryCard card) async {
    if (!AdultGate.open) return;
    if (card.directory) {
      // Directory row: search the name inside its own source.
      setState(() {
        _src = card.source;
        _tab = _tabs[card.source]!.first;
        _q = card.title;
      });
      _load();
      return;
    }
    showDialog<void>(
      context: context,
        builder: (_) => const Center(child: CircularProgressIndicator()),
    );
    List<String> photos = <String>[];
    try {
      final AdultFetchResult r = await adultGet(card.url, timeoutSec: 18);
      if (r.ok) {
        if (_oldGalleryPics(r.body, card.url) != null) {
          photos = await _oldGalleryAll(r.body, card.url);
        } else {
        // Full-size hrefs first, then img srcs; dedupe by photo stem
        // so a thumb and its full size do not both appear.
        final Set<String> stems = <String>{};
        final List<String> hrefs = <String>[];
        final List<String> srcs = <String>[];
        for (final RegExpMatch m in RegExp(
                r'''(href|data-src|data-lazy-src|src)=["']([^"']+\.(?:jpg|jpeg|png|webp)(?:\?[^"']*)?)["']''',
                caseSensitive: false)
            .allMatches(r.body)) {
          String u = m.group(2) ?? '';
          if (u.startsWith('//')) u = 'https:$u';
          if (u.startsWith('/')) u = '${Uri.parse(card.url).origin}$u';
          if (!u.startsWith('http')) continue;
          (m.group(1) == 'href' ? hrefs : srcs).add(u);
        }
        for (final String u in <String>[...hrefs, ...srcs]) {
          final String low = u.toLowerCase();
          if (low.contains('1px') ||
              low.contains('logo') ||
              low.contains('avatar') ||
              low.contains('icon') ||
              low.contains('-800x445')) {
            continue;
          }
          final String stem = low
              .split('?')
              .first
              .replaceAll(
                  RegExp(r'[-_](thumb|thumbnail|small|medium|large|\d+x\d+)(?=\.)'),
                  '')
              .replaceAll(RegExp(r'\.(jpg|jpeg|png|webp)$'), '');
          if (stems.add(stem)) photos.add(u);
          if (photos.length >= 300) break;
        }
        }
      }
    } catch (e) {
      if (kDebugMode) debugPrint('jerk gallery failed: $e');
    }
    if (photos.isEmpty) {
      photos = await _mitakuHiddenPics(card.url);
    }
    if (!mounted) return;
    Navigator.of(context).pop();
    if (photos.isEmpty) {
      // Card tap stays in-app: website only if the user taps Verify.
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(tr('Gallery photos could not be loaded')),
        action: SnackBarAction(
            label: 'Verify',
            onPressed: () {
              if (AdultGate.open) browse(card.url, returnToCaller: true);
            }),
      ));
      return;
    }
    pushOnce(
        context,
        opaqueRoute<void>((_) => _GalleryScreen(
                title: card.title,
                photos: photos,
                url: card.url,
                source: card.source)));
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    final List<String> tabs = _tabs[_src] ?? const <String>['Latest'];
    final List<String> failed = _srcState.entries
        .where((MapEntry<String, String> e) => e.value == 'failed')
        .map((MapEntry<String, String> e) => e.key)
        .toList();
    return Scaffold(
      appBar: AppBar(
        title: const Text('Jerk Frames'),
        actions: <Widget>[
          IconButton(
            tooltip: 'Filter list',
            icon: const Icon(Icons.tune),
            onPressed: () => showModalBottomSheet<void>(
              context: context,
              builder: (BuildContext c) => SafeArea(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    const ListTile(title: Text('Source')),
                    Wrap(
                      spacing: 8,
                      children: <Widget>[
                        for (final String s in _tabs.keys)
                          ChoiceChip(
                            label: Text(s),
                            selected: _src == s,
                            onSelected: (_) {
                              Navigator.of(c).pop();
                              setState(() {
                                _src = s;
                                _tab = _tabs[s]!.first;
                              });
                              _load();
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 16),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
      body: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: TextField(
              decoration: InputDecoration(
                hintText: 'Search photos',
                suffixIcon: IconButton(
                    icon: const Icon(Icons.search), onPressed: _load),
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24)),
                isDense: true,
              ),
              onChanged: (String v) => _q = v,
              onSubmitted: (_) => _load(),
            ),
          ),
          SizedBox(
            height: 42 * fontGrow(context),
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              children: <Widget>[
                for (final String s in _tabs.keys)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(s),
                      selected: _src == s,
                      onSelected: (_) {
                        setState(() {
                          _src = s;
                          _tab = _tabs[s]!.first;
                        });
                        _load();
                      },
                    ),
                  ),
              ],
            ),
          ),
          SizedBox(
            height: 40 * fontGrow(context),
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              children: <Widget>[
                for (final String t in tabs)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(t),
                      selected: _tab == t,
                      onSelected: (_) {
                        setState(() => _tab = t);
                        _load();
                      },
                    ),
                  ),
              ],
            ),
          ),
          if (_busy) const LinearProgressIndicator(),
          if (failed.isNotEmpty && !_busy)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 2, 12, 2),
              child: Wrap(
                spacing: 8,
                children: <Widget>[
                  for (final String s in failed)
                    ActionChip(
                      avatar: const Icon(Icons.verified_user, size: 16),
                      label: Text('$s ' + tr('could not be loaded') + ' — Verify'),
                      onPressed: () {
                        if (AdultGate.open) browse(_urlFor(s), returnToCaller: true);
                      },
                    ),
                ],
              ),
            ),
          Expanded(
            child: _cards.isEmpty && !_busy
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(failed.isNotEmpty
                            ? 'Could not load — tap Retry'
                            : 'Nothing found.'),
                        TextButton(
                            onPressed: _load, child: const Text('Retry')),
                        if (_bases[_src] != null)
                          TextButton(
                              onPressed: () {
                                if (AdultGate.open) browse(_urlFor(_src), returnToCaller: true);
                              },
                              child: const Text('Open site (Verify)')),
                      ],
                    ),
                  )
                : GridView.builder(
                    controller: _gridScroll,
                    padding: const EdgeInsets.all(8),
                    gridDelegate:
                        SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: gridCols(context, target: 170),
                      crossAxisSpacing: 8,
                      mainAxisSpacing: 8,
                      childAspectRatio: 0.78,
                    ),
                    // +1 footer while the next infinite page loads.
                    itemCount: _cards.length + (_busy && _canMore ? 1 : 0),
                    itemBuilder: (BuildContext c, int i) {
                      if (i >= _cards.length) {
                        return const Center(
                            child: CircularProgressIndicator());
                      }
                      final _GalleryCard card = _cards[i];
                      return InkWell(
                        onTap: () => _openGallery(card),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(12),
                          child: Stack(
                            fit: StackFit.expand,
                            children: <Widget>[
                              Container(
                                  color: Theme.of(c)
                                      .colorScheme
                                      .surfaceContainerHighest),
                              if (card.thumb.isEmpty)
                                _letterPlaceholder(c, card.title)
                              else
                                _ChainImage(
                                    candidates:
                                        _photoCandidates(card.thumb),
                                    // 320 decoded blurry on a
                                    // ~170dp card at phone DPR;
                                    // preview must stay clear.
                                    cacheWidth: 720,
                                    placeholder: (BuildContext cc,
                                            bool loading) =>
                                        _letterPlaceholder(cc, card.title)),
                              // Source always visible (All mixes
                              // western + JAV cards; the old
                              // title\nsource text lost the
                              // source line under long titles).
                              Positioned(
                                left: 8,
                                top: 8,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 8, vertical: 3),
                                  decoration: BoxDecoration(
                                    color: Colors.black.withValues(
                                        alpha: 0.55),
                                    borderRadius:
                                        BorderRadius.circular(999),
                                  ),
                                  child: Text(card.source,
                                      style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 11,
                                          fontWeight: FontWeight.w700)),
                                ),
                              ),
                              Positioned(
                                left: 8,
                                right: 8,
                                bottom: 8,
                                child: Text(card.title,
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w700,
                                        shadows: <Shadow>[
                                          Shadow(blurRadius: 6)
                                        ])),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

/// Gallery page (old ph-gal): title + count + heart (Cum Vault),
/// 3-col square grid, tap = photo viewer.
/// Gallery folder card for the Stars Photos tab: cover, title and
/// source overlaid at the bottom (old gallery-folder look).
class _StarGalleryCard extends StatelessWidget {
  const _StarGalleryCard({required this.gallery, required this.onTap});
  final StarGallery gallery;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final StarGallery g = gallery;
    return Material(
      color: cs.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            if (g.cover.isNotEmpty)
              // Chain direct (site Referer+UA) -> Worker proxy,
              // then the preloaded second photo + its proxy:
              // single direct load blanked every cover on
              // hotlink-gated photo hosts (26 galleries, all
              // blank image-icon cards in the video).
              _ChainImage(
                  key: ValueKey<String>('gal:${g.url}'),
                  candidates: <(String, Map<String, String>)>[
                    ..._photoCandidates(g.cover,
                        referer: g.base.isEmpty ? '' : '${g.base}/'),
                    if (g.preloaded.length > 1) ...<
                        (String, Map<String, String>)>[
                      (
                        g.preloaded[1],
                        imageHeadersFor(g.preloaded[1])
                      ),
                      (workerImgProxy(g.preloaded[1]),
                          const <String, String>{}),
                    ],
                  ],
                  cacheWidth: 720,
                  placeholder: (BuildContext c, bool loading) =>
                      _posterPlaceholder(c, '', loading: loading))
            else
              const Center(child: Icon(Icons.photo_library_outlined, size: 36)),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Container(
                padding: const EdgeInsets.fromLTRB(10, 22, 10, 10),
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: <Color>[Colors.transparent, Color(0xCC000000)],
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(g.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.w700)),
                    const SizedBox(height: 2),
                    Text(g.source,
                        style: const TextStyle(
                            color: Colors.white70, fontSize: 11)),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _GalleryScreen extends StatelessWidget {
  const _GalleryScreen(
      {required this.title,
      required this.photos,
      this.url = '',
      this.source = ''});
  final String title;
  final List<String> photos;
  final String url;
  final String source;

  @override
  Widget build(BuildContext context) {
    VaultMeta.load();
    return _gateGuard(() => Scaffold(
          appBar: AppBar(
            title: Text(title,
                maxLines: 1, overflow: TextOverflow.ellipsis),
            actions: <Widget>[
              Center(child: Text('${photos.length} photos')),
              if (url.isNotEmpty)
                ListenableBuilder(
                  listenable: vaultGalleries.ids,
                  builder: (BuildContext c, Widget? child) => IconButton(
                    tooltip: 'Cum Vault',
                    icon: Icon(vaultGalleries.has(url)
                        ? Icons.favorite
                        : Icons.favorite_border,
                        color: vaultGalleries.has(url)
                            ? Colors.redAccent
                            : null),
                    onPressed: () async {
                      final bool saved = await VaultMeta.toggleGallery(url,
                          title: title,
                          source: source,
                          thumb: photos.isEmpty ? '' : photos.first,
                          count: photos.length);
                      if (c.mounted) {
                        ScaffoldMessenger.of(c).showSnackBar(SnackBar(
                            content: Text(saved
                                ? 'Saved to Cum Vault'
                                : 'Removed from Cum Vault')));
                      }
                    },
                  ),
                ),
            ],
          ),
          body: GridView.builder(
            padding: const EdgeInsets.all(6),
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: gridCols(context, target: 115),
              crossAxisSpacing: 6,
              mainAxisSpacing: 6,
            ),
            itemCount: photos.length,
            itemBuilder: (BuildContext c, int i) => InkWell(
              onTap: () => pushOnce(
                  c,
                  opaqueRoute<void>((_) => _PhotoViewer(
                          photos: photos,
                          start: i,
                          title: title,
                          galleryUrl: url,
                          source: source))),
              // Same chain as the cover: direct -> proxy, real
              // placeholder while loading (78-photo grid was
              // mostly blank icons trickling in the video).
              child: _ChainImage(
                  key: ValueKey<String>('gpic:${photos[i]}'),
                  candidates: _photoCandidates(photos[i]),
                  cacheWidth: 540,
                  placeholder: (BuildContext cc, bool loading) =>
                      _posterPlaceholder(cc, '', loading: loading)),
            ),
          ),
        ));
  }
}

// ------------------------------------------------------------ Cum Vault
// Old VLT: Galleries / Reels / Pics saved by hearts, each with real
// metadata (title, source, thumb, count, save time). Pics reopen in
// the viewer with their gallery context; Galleries reopen the
// gallery itself (photos re-fetched), never a raw URL in a browser.
class CumVaultScreen extends StatefulWidget {
  const CumVaultScreen({super.key});
  @override
  State<CumVaultScreen> createState() => _CumVaultState();
}

class _CumVaultState extends State<CumVaultScreen> with _GateLoad {
  String _tab = 'Photos';
  List<Map<String, dynamic>> _reels = <Map<String, dynamic>>[];

  @override
  void initState() {
    super.initState();
    VaultMeta.load();
    gateLoad(() {
      getPref('reelSavedMeta').then((String? raw) {
        if (!mounted || raw == null || raw.isEmpty) return;
        try {
          final dynamic j = jsonDecode(raw);
          final List<dynamic> list =
              j is List ? j : (j is Map ? j.values.toList() : <dynamic>[]);
          setState(() {
            _reels = list
                .whereType<Map<dynamic, dynamic>>()
                .map((Map<dynamic, dynamic> e) =>
                    Map<String, dynamic>.from(e))
                .toList();
          });
        } catch (e) {
          if (kDebugMode) debugPrint('cum vault reels failed: $e');
        }
      });
    });
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Cum Vault')),
      body: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.all(10),
            child: ListenableBuilder(
              listenable: VaultMeta.tick,
              builder: (BuildContext c, Widget? child) => Row(
                children: <Widget>[
                  for (final (String, int) t in <(String, int)>[
                    ('Photos', VaultMeta.galleries.length),
                    ('Pictures', VaultMeta.pics.length),
                    ('Reels', _reels.length),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        label: Text('${t.$1} (${t.$2})'),
                        selected: _tab == t.$1,
                        onSelected: (_) => setState(() => _tab = t.$1),
                      ),
                    ),
                ],
              ),
            ),
          ),
          Expanded(child: _body()),
        ],
      ),
    );
  }

  Widget _empty(String msg) => Center(child: Text(msg));

  Widget _card(BuildContext c,
      {required String thumb,
      required String title,
      required String sub,
      required VoidCallback onTap,
      required VoidCallback onRemove}) {
    return InkWell(
      onTap: onTap,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            Container(
                color: Theme.of(c).colorScheme.surfaceContainerHighest),
            if (thumb.startsWith('http'))
              _ChainImage(
                  candidates: _photoCandidates(thumb),
                  cacheWidth: 420,
                  placeholder: (BuildContext cc, bool loading) =>
                      _posterPlaceholder(cc, '', loading: loading))
            else
              const Center(child: Icon(Icons.photo_library, size: 40)),
            Positioned(
              right: 2,
              top: 2,
              child: IconButton(
                tooltip: 'Remove',
                icon: const Icon(Icons.close,
                    color: Colors.white,
                    shadows: <Shadow>[Shadow(blurRadius: 6)]),
                onPressed: onRemove,
              ),
            ),
            Positioned(
              left: 8,
              right: 8,
              bottom: 8,
              child: Text(sub.isEmpty ? title : '$title\n$sub',
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      shadows: <Shadow>[Shadow(blurRadius: 6)])),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openVaultGallery(Map<String, dynamic> g) async {
    if (!AdultGate.open) return;
    final String url = '${g['u'] ?? ''}';
    final String title = '${g['t'] ?? ''}';
    final String source = '${g['src'] ?? ''}';
    if (!url.startsWith('http')) return;
    showDialog<void>(
      context: context,
        builder: (_) => const Center(child: CircularProgressIndicator()),
    );
    List<String> photos = <String>[];
    try {
      final AdultFetchResult r = await adultGet(url, timeoutSec: 18);
      if (r.ok) {
        if (_oldGalleryPics(r.body, url) != null) {
          photos = await _oldGalleryAll(r.body, url);
        } else {
        final Set<String> seen = <String>{};
        for (final RegExpMatch m in RegExp(
                r'''(?:href|data-src|data-lazy-src|src)=["']([^"']+\.(?:jpg|jpeg|png|webp)(?:\?[^"']*)?)["']''',
                caseSensitive: false)
            .allMatches(r.body)) {
          String u = m.group(1) ?? '';
          if (u.startsWith('//')) u = 'https:$u';
          if (u.startsWith('/')) u = '${Uri.parse(url).origin}$u';
          final String low = u.toLowerCase();
          if (u.startsWith('http') &&
              !low.contains('1px') &&
              !low.contains('logo') &&
              !low.contains('avatar') &&
              seen.add(u)) {
            photos.add(u);
          }
          if (photos.length >= 300) break;
        }
        }
      }
    } catch (e) {
      if (kDebugMode) debugPrint('vault gallery failed: $e');
    }
    if (photos.isEmpty) {
      photos = await _mitakuHiddenPics(url);
    }
    if (!mounted) return;
    Navigator.of(context).pop();
    if (photos.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(tr('Gallery photos could not be loaded')),
        action: SnackBarAction(
            label: 'Verify',
            onPressed: () {
              if (AdultGate.open) browse(url, returnToCaller: true);
            }),
      ));
      return;
    }
    pushOnce(
        context,
        opaqueRoute<void>((_) => _GalleryScreen(
                title: title, photos: photos, url: url, source: source)));
  }

  Future<void> _removeReel(Map<String, dynamic> r) async {
    final String page = '${r['pageUrl'] ?? r['url'] ?? r['page'] ?? ''}';
    await reelSaved.load();
    if (page.isNotEmpty && reelSaved.has(page)) {
      await reelSaved.toggle(page);
    }
    setState(() {
      _reels = _reels
          .where((Map<String, dynamic> e) =>
              '${e['pageUrl'] ?? e['url'] ?? e['page'] ?? ''}' != page)
          .toList();
    });
    await setPref('reelSavedMeta', jsonEncode(_reels));
  }

  /// Saved-reel card plays in the native player (saved streamUrl
  /// queue); old entries without one resolve the page in-app.
  /// Never dumps the card tap into the website.
  Future<void> _playSavedReel(Map<String, dynamic> r) async {
    if (!AdultGate.open) return;
    final List<Map<String, dynamic>> queue = <Map<String, dynamic>>[
      r,
      ..._reels.where((Map<String, dynamic> e) => e != r),
    ];
    final List<String> urls = <String>[];
    final List<String> names = <String>[];
    final List<String> referers = <String>[];
    for (final Map<String, dynamic> e in queue) {
      final String stream = '${e['streamUrl'] ?? ''}';
      if (!stream.startsWith('http') ||
          isHardAdStreamUrl(stream) ||
          urls.contains(stream)) {
        continue;
      }
      urls.add(stream);
      final String t = '${e['title'] ?? e['creator'] ?? ''}';
      names.add(t.isEmpty ? 'Saved reel' : t);
      referers.add('${e['pageUrl'] ?? e['url'] ?? e['page'] ?? ''}');
      if (urls.length >= 20) break;
    }
    if (urls.isEmpty) {
      final String page = '${r['pageUrl'] ?? r['url'] ?? r['page'] ?? ''}';
      if (page.startsWith('http')) {
        final List<AdultServer> servers =
            await raceResolve(<JavSource>[JavSource('', page, 0)]);
        if (!mounted || !AdultGate.open) return;
        for (final AdultServer srv in servers) {
          if (srv.status == 0 ||
              srv.playUrl.isEmpty ||
              isAdStreamUrl(srv.playUrl, allowPreview: true)) {
            continue;
          }
          urls.add(srv.playUrl);
          names.add('${r['title'] ?? 'Saved reel'}');
          referers.add(srv.pageUrl);
        }
      }
    }
    if (!mounted || !AdultGate.open) return;
    if (urls.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(tr('Reel stream not found — try again'))));
      return;
    }
    await play(urls, names, 0, shorts: true, referers: referers);
  }

  Widget _body() {
    if (_tab == 'Pictures') {
      return ListenableBuilder(
        listenable: Listenable.merge(
            <Listenable>[vaultPics.ids, VaultMeta.tick]),
        builder: (BuildContext c, Widget? child) {
          final List<Map<String, dynamic>> pics = VaultMeta.sortedPics();
          if (pics.isEmpty) {
            return _empty(tr('No pictures yet — tap the heart in the photo viewer'));
          }
          final List<String> urls = <String>[
            for (final Map<String, dynamic> e in pics) '${e['k'] ?? ''}',
          ];
          return GridView.builder(
            padding: const EdgeInsets.all(8),
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: gridCols(c, target: 150),
              crossAxisSpacing: 8,
              mainAxisSpacing: 8,
              childAspectRatio: 0.78,
            ),
            itemCount: pics.length,
            itemBuilder: (BuildContext cc, int i) {
              final Map<String, dynamic> e = pics[i];
              final String gt = '${e['gt'] ?? ''}';
              final String src = '${e['src'] ?? ''}';
              return _card(cc,
                  thumb: '${e['t'] ?? e['k'] ?? ''}',
                  title: gt.isEmpty ? 'Photo' : gt,
                  sub: src,
                  onTap: () => pushOnce(
                      cc,
                      opaqueRoute<void>((_) => _PhotoViewer(
                              photos: urls,
                              start: i,
                              title: gt,
                              galleryUrl: '${e['g'] ?? ''}',
                              source: src))),
                  onRemove: () => VaultMeta.togglePic(urls[i]));
            },
          );
        },
      );
    }
    if (_tab == 'Photos') {
      return ListenableBuilder(
        listenable: Listenable.merge(
            <Listenable>[vaultGalleries.ids, VaultMeta.tick]),
        builder: (BuildContext c, Widget? child) {
          final List<Map<String, dynamic>> gals =
              VaultMeta.sortedGalleries();
          if (gals.isEmpty) {
            return _empty(tr('No photos yet — tap the heart in a gallery'));
          }
          return GridView.builder(
            padding: const EdgeInsets.all(8),
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: gridCols(c, target: 150),
              crossAxisSpacing: 8,
              mainAxisSpacing: 8,
              childAspectRatio: 0.78,
            ),
            itemCount: gals.length,
            itemBuilder: (BuildContext cc, int i) {
              final Map<String, dynamic> g = gals[i];
              final int n = (g['n'] as num?)?.toInt() ?? 0;
              final String src = '${g['src'] ?? ''}';
              return _card(cc,
                  thumb: '${g['i'] ?? ''}',
                  title: '${g['t'] ?? ''}',
                  sub: <String>[
                    if (n > 0) '$n photos',
                    if (src.isNotEmpty) src,
                  ].join(' · '),
                  onTap: () => _openVaultGallery(g),
                  onRemove: () =>
                      VaultMeta.toggleGallery('${g['u'] ?? ''}'));
            },
          );
        },
      );
    }
    if (_reels.isEmpty) {
      return _empty(tr('No saved reels yet — tap bookmark in Wetreel'));
    }
    return GridView.builder(
      padding: const EdgeInsets.all(8),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: gridCols(context, target: 130),
        crossAxisSpacing: 8,
        mainAxisSpacing: 8,
        childAspectRatio: 0.62,
      ),
      itemCount: _reels.length,
      itemBuilder: (BuildContext c, int i) {
        final Map<String, dynamic> r = _reels[i];
        final String poster = '${r['poster'] ?? r['thumb'] ?? ''}';
        return InkWell(
          onTap: () => _playSavedReel(r),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: Stack(
                  fit: StackFit.expand,
                  children: <Widget>[
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: poster.isEmpty
                          ? const Center(child: Icon(Icons.movie))
                          : _ChainImage(
                              candidates: _photoCandidates(poster),
                              cacheWidth: 360,
                              placeholder: (BuildContext cc, bool loading) =>
                                  const Center(child: Icon(Icons.movie))),
                    ),
                    Positioned(
                      right: 2,
                      top: 2,
                      child: IconButton(
                        tooltip: 'Remove',
                        icon: const Icon(Icons.close,
                            color: Colors.white,
                            shadows: <Shadow>[Shadow(blurRadius: 6)]),
                        onPressed: () => _removeReel(r),
                      ),
                    ),
                  ],
                ),
              ),
              Text('${r['title'] ?? r['creator'] ?? ''}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11)),
              if ('${r['creator'] ?? ''}'.isNotEmpty)
                Text('${r['creator']}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11)),
            ],
          ),
        );
      },
    );
  }
}


// ---------------------------------------------------------------- detail

/// Duplicate/junk source-row keys: scheme/www/trailing-slash and
/// query variants of one page, and re-signed copies of one
/// stream, showed as repeated Where/Source rows (Sxyprn
/// Mlmm-066.html x6, each differing only past the visible URL).
/// Only identity query params stay (v/id/p/viewkey/...); every
/// other param is tracking/session noise on a path that already
/// names the title, so it drops from the canonical key.
String _rowUrlKey(String url) {
  final Uri? uri = Uri.tryParse(url.trim());
  if (uri == null || uri.host.isEmpty) return url.trim().toLowerCase();
  String host = uri.host.toLowerCase();
  if (host.startsWith('www.')) host = host.substring(4);
  String path = uri.path.toLowerCase().replaceAll(RegExp(r'/+'), '/');
  while (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  const Set<String> identity = <String>{
    'v', 'id', 'p', 'viewkey', 'video_id', 'vid', 'post_id',
    // Generic embed identity (deep recheck bug 8): ?url=/?src=/
    // ?c= servers collapsed to one row on other hosts too.
    'url', 'src', 'c', 'link', 'file', 'video', 'embed',
    'stream', 'server', 'ep', 'episode', 'part', 'key', 'code',
  };
  const Set<String> tracking = <String>{
    'utm_source', 'utm_medium', 'utm_campaign', 'token',
    'expires', 'signature', 'sig', 'auth', 'session', 't',
  };
  // Generic script/player paths carry identity in the query:
  // keep every non-tracking param there.
  final bool genericPath = path.endsWith('.php') ||
      path.endsWith('.aspx') ||
      path.contains('/embed') ||
      path.contains('/player') ||
      path.contains('/watch');
  // JavGuru searcho server identity is its query (?xd=/?td=/
  // ...): dropping it collapsed six STREAM servers to one
  // Source row (phone SKMJ-82, only STREAM SB).
  final bool guruSearcho =
      host == 'jav.guru' && path.startsWith('/searcho');
  // SupJav lk1 server identity is its ?c= hex: dropping it
  // collapsed every SupJav server to one Source row.
  final bool supjavLk =
      host.endsWith('supremejav.com') && path.endsWith('supjav.php');
  final List<String> keep = <String>[
    for (final MapEntry<String, String> e in uri.queryParameters.entries)
      if (guruSearcho ||
          supjavLk ||
          identity.contains(e.key.toLowerCase()) ||
          (genericPath && !tracking.contains(e.key.toLowerCase())))
        '${e.key.toLowerCase()}=${e.value}',
  ]..sort();
  return '$host$path${keep.isEmpty ? '' : '?${keep.join('&')}'}';
}

List<JavSource> _dedupeSources(List<JavSource> list) {
  final Set<String> seen = <String>{};
  return <JavSource>[
    for (final JavSource x in list)
      if (x.url.startsWith('http') &&
          !isHiddenUrl(x.url) &&
          seen.add('${x.site.toLowerCase()}|${_rowUrlKey(x.url)}'))
        x,
  ];
}

/// JavGG/KissJav only (phone 2026-12-26): one card's Where was
/// flooded with 10+ identical JavGG 720p / KissJav Verified rows
/// — other videos' sources merged into this card (catalogue rows
/// can carry hundreds of same-site sources for one code, and the
/// fuzzy KVS search seats look-alikes). A JavGG/KissJav row now
/// survives only when its own URL proves this exact code, or
/// proves nothing (numeric KVS id) — and then only one row per
/// site+host+part, so duplicate uploads / other videos cannot
/// flood Where/Source. Legit JavGG part pages (slug carries the
/// code + part number) and censored/uncensored twins each keep
/// their row. Every other site is untouched.
List<JavSource> _filterJavggKissjav(
    List<JavSource> list, String detailCode) {
  final String want =
      normalizeCode(detailCode).replaceAll('-MR', '');
  if (want.isEmpty) return list;
  final Set<String> seen = <String>{};
  final List<JavSource> out = <JavSource>[];
  for (final JavSource s in list) {
    final String site = s.site.toLowerCase();
    if (site != 'javgg' && site != 'kissjav') {
      out.add(s);
      continue;
    }
    final String urlCode =
        codeInText(s.url).replaceAll('-MR', '');
    // Exact code as a URL segment proves this video even when
    // extraction reads a suffix variant (star-687-part-1 ->
    // STAR-687-P, star-687-uncensored -> STAR-687-U) or an
    // earlier slug word as the first code.
    final bool exactInUrl = RegExp(
            '${want.split('').join(r'[-_ ]?')}(?![0-9])',
            caseSensitive: false)
        .hasMatch(s.url);
    // URL proves a DIFFERENT video: never seat it on this card.
    if (!exactInUrl &&
        urlCode.isNotEmpty &&
        urlCode != want &&
        !urlCode.startsWith('$want-')) {
      continue;
    }
    final String host =
        (Uri.tryParse(s.url)?.host ?? '').toLowerCase();
    final RegExpMatch? part = RegExp(
            r'part[-_ ]?(\d{1,2})(?![0-9])',
            caseSensitive: false)
        .firstMatch(s.url);
    final String key = '$site|$host|${part?.group(1) ?? '0'}'
        '|${s.uncensored ? 'u' : 'c'}';
    if (!seen.add(key)) continue;
    out.add(s);
  }
  return out;
}

/// Noodlemagazine same-site ladder order (Part8/29): quality
/// before probe status when both rungs are usable (status >= 1,
/// never red). The cookieless Dart probe 403'd on the CDN while
/// the native player played it, so only the 240p rung painted
/// green and status-first sorting headed the queue with 240p
/// labelled Best match under a green 720p, dropping playback
/// 720P -> 240P. A yellow higher rung is tried first and
/// auto-nexts to the proven lower rung on a real error; red
/// still never outranks anything. Scoped to this one site:
/// JAV/multi-site green-first ordering is unchanged.
/// Returns null when the pair is not a Noodle ladder pair.
/// Effective status for ordering: a usable fixed ladder rung
/// (yellow, quality known, not adaptive) counts as green
/// cross-site, else ladder pair + status + rank preferences
/// cycle in mixed-site queues (XNXX 2160y < XNXX HLSg <
/// other-site yellow rank0 < XNXX 2160y). Single-site ladder
/// order itself is _ladderFirst below, unchanged.
// Scaled: proven green (30) always ahead of a yellow ladder
// rung (20), which stays ahead of plain yellow (10) so the
// mixed-site comparator cannot cycle. Yellow never counts
// as green/proven (deep recheck bug 9); dot stays yellow.
int _effStatus(AdultServer s) => switch (s.status) {
      2 => 30,
      1 => s.quality > 0 &&
              !s.name.endsWith(' HLS') &&
              (s.site == 'xhamster' || s.site == 'xnxx')
          ? 20
          : 10,
      0 => 0,
      _ => -10,
    };

int? _ladderFirst(AdultServer a, AdultServer b) {
  // Noodlemagazine (Part8/29), xHamster (2026-12-25, highest
  // rung up to 2160p first) and XNXX (2026-12-25, highest HLS
  // rung first, mp4_sd 360p was heading the queue) ladders only.
  if (a.site != b.site ||
      (a.site != 'noodlemagazine' &&
          a.site != 'xhamster' &&
          a.site != 'xnxx')) {
    return null;
  }
  if (a.status < 1 || b.status < 1) return null;
  // Adaptive master/auto rows (label ends ' HLS', quality 0 or
  // copied from the top rung) sort BEHIND every fixed rung,
  // whatever their probe colour: returning null here let
  // status decide, so a green master headed the queue over a
  // yellow top rung (ABR ramp from low = the reported bug)
  // and the comparator cycled (2160y<1080g<autog<2160y).
  // Noodlemagazine keeps its ORIGINAL rule exactly.
  if (a.site == 'noodlemagazine' &&
      (a.quality <= 0 || b.quality <= 0 || a.quality == b.quality)) {
    return null;
  }
  final bool aAuto = a.name.endsWith(' HLS') || a.quality <= 0;
  final bool bAuto = b.name.endsWith(' HLS') || b.quality <= 0;
  if (aAuto != bAuto) return aAuto ? 1 : -1;
  if (aAuto && bAuto) {
    // Master HLS ahead of the quality-0 mp4_sd (XNXX miss
    // fallback: green 360p mp4 must not head over the master).
    final bool aHls = a.name.endsWith(' HLS');
    final bool bHls = b.name.endsWith(' HLS');
    if (aHls != bHls) return aHls ? -1 : 1;
    return null;
  }
  if (a.quality == b.quality) return null;
  // 1080 cap is Noodle's; xHamster/XNXX order by real quality.
  final int aq = a.site == 'xhamster' ||
          a.site == 'xnxx' ||
          a.quality <= 1080
      ? a.quality
      : 1080;
  final int bq = b.site == 'xhamster' ||
          b.site == 'xnxx' ||
          b.quality <= 1080
      ? b.quality
      : 1080;
  if (aq != bq) return bq.compareTo(aq);
  return a.quality.compareTo(b.quality);
}

List<AdultServer> _dedupeServers(List<AdultServer> listIn) {
  // Best first BEFORE dedupe: append order let a yellow row claim
  // the site+name slot and the later green twin was dropped, so
  // Source showed yellow on top while a proven server existed.
  final List<AdultServer> list = <AdultServer>[...listIn]
    ..sort((AdultServer a, AdultServer b) {
      final int? ladder = _ladderFirst(a, b);
      if (ladder != null) return ladder;
      if (_effStatus(a) != _effStatus(b)) {
        return _effStatus(b).compareTo(_effStatus(a));
      }
      if (a.uncensored != b.uncensored) return a.uncensored ? -1 : 1;
      final int sa = a.streamUrl.isNotEmpty ? 1 : 0;
      final int sb = b.streamUrl.isNotEmpty ? 1 : 0;
      if (sa != sb) return sb.compareTo(sa);
      if (a.rank != b.rank) return a.rank.compareTo(b.rank);
      return b.quality.compareTo(a.quality);
    });
  final Set<String> seen = <String>{};
  final bool anyPlayable =
      list.any((AdultServer x) => x.playUrl.startsWith('http'));
  final List<AdultServer> out = <AdultServer>[];
  const Set<String> junkNames = <String>{
    'img', 'image', 'images', 'thumb', 'thumbs', 'thumbnail',
    'poster', 'static', 'favicon', 'logo', 'icon', 'banner', 'ad',
  };
  final Set<String> seenName = <String>{};
  for (final AdultServer x in list) {
    final String name = x.name.trim();
    if (name.isEmpty || name.startsWith('http')) continue; // junk row
    if (junkNames.contains(name.toLowerCase())) continue; // Img junk
    // Same site + same label + unknown quality = the duplicate
    // 'FullPorn 0p' rows, even on different CDN URLs. Known-
    // quality siblings/backups keep their own rows.
    if (x.quality == 0 &&
        !seenName.add(
            '${x.site.toLowerCase()}|${name.toLowerCase().replaceAll(RegExp(r'\s*0p$'), '')}')) {
      continue;
    }
    // Ad/preview server rows never show a dot or enter a queue.
    if (isAdStreamUrl(x.streamUrl) || isAdStreamUrl(x.embedUrl)) continue;
    if (x.playUrl.startsWith('http')) {
      // Same file under another label/site is still one row.
      if (!seen.add(_rowUrlKey(x.playUrl))) {
        continue;
      }
    } else {
      // Empty-playUrl rows duplicated without limit before; one
      // per site+name, and none once a real server exists.
      if (anyPlayable) continue;
      if (!seen.add('${x.site.toLowerCase()}|${name.toLowerCase()}|empty')) {
        continue;
      }
    }
    out.add(x);
  }
  return out;
}

class JavDetailScreen extends StatefulWidget {
  const JavDetailScreen({super.key, required this.item});
  final JavItem item;
  @override
  State<JavDetailScreen> createState() => _JavDetailState();
}

class _JavDetailState extends State<JavDetailScreen> with _GateLoad {
  List<JavSource> _sources = <JavSource>[];
  List<AdultServer> _servers = <AdultServer>[];
  List<AdultSite> _verify = <AdultSite>[];
  // Busy from frame one: resolve starts in gateLoad, and the old
  // false flashed "No server extracted yet" before it even ran.
  bool _busy = true;
  // _busy starts true for the first frame, so it cannot also be the
  // "resolve already running" guard: _resolveAll saw _busy, queued
  // _resolveAgain and returned — the initial resolve NEVER ran and
  // Refresh stayed disabled forever. _resolving is that guard.
  bool _resolving = false;
  List<JavSource> _pendingSources = <JavSource>[];
  Future<void>? _resolveFuture;
  final Set<String> _verifyOpened = <String>{};
  String _note = '';
  // Mini player proved no playable queue (its Stream not
  // found): the detail behind it must stop claiming Found /
  // Play Now as if nothing happened (55/80). Cleared when a
  // green server lands or a fresh queue exists.
  bool _miniFailed = false;
  // Western silent auto-retry is pending: still Checking,
  // never a Failed flash between the two attempts.
  bool _retryPending = false;

  bool get _checking =>
      _busy ||
      _resolving ||
      _activeResolves > 0 ||
      _pendingSources.isNotEmpty ||
      _liveMerging ||
      _retryPending;

  /// A server that can actually enter the play queue (mirrors
  /// _toVariants: stream, or a non-landing embed).
  bool _usableServer(AdultServer s) =>
      s.status >= 1 &&
      !isAdStreamUrl(s.playUrl) &&
      (s.streamUrl.isNotEmpty ||
          (s.embedUrl.isNotEmpty &&
              !isLandingEmbedUrl(s.embedUrl) &&
              !s.embedUrl.contains('/searcho/')));

  /// Settled with nothing playable, or the mini already proved
  /// it: Play Now becomes Retry, Where rows read Failed.
  bool get _detailFailed =>
      _miniFailed ||
      (!_checking &&
          _sources.isNotEmpty &&
          !_servers.any(_usableServer));

  /// Honest per-site Where status (55/80/82): 2 green only
  /// stream-proven, 1 yellow usable-but-unproven, -1 checking,
  /// 0 red failed (all dead, landing-only after settle, or no
  /// server at all once resolve finished — the old row said
  /// Found forever in exactly that case).
  int _whereStatus(JavSource src) {
    final List<AdultServer> mine = _servers
        .where((AdultServer x) => x.site == src.site)
        .toList();
    if (mine.any((AdultServer x) => x.status == 2)) return 2;
    if (mine.any(_usableServer)) return _miniFailed ? 0 : 1;
    if (mine.any((AdultServer x) => x.status < 0)) return -1;
    if (_checking && mine.isEmpty) return -1;
    return 0;
  }
  // Live queue feed for the mini player: servers proven after
  // Play Now (probe queue can take >40 s with 17 sources) must
  // join the playing queue. Without it the mini page took one
  // snapshot, got embed-only/empty, and sat poster-only forever
  // while this detail later proved green servers (MLMM-066).
  final StreamController<List<MiniVariant>> _variantFeed =
      StreamController<List<MiniVariant>>.broadcast();

  void _emitVariants() {
    if (_variantFeed.isClosed) return;
    final List<MiniVariant> v = _orderedVariants();
    // Pre-probe rows (status -1, raceResolve's first onServer)
    // must not feed the player: the unproven head started
    // black, then the probed re-order replaced the queue
    // mid-buffer and playback dropped a quality (Part8/29,
    // black ~14 s then 720P -> 240P). Play Now's own
    // initialVariants snapshot is untouched (fast tap), and
    // the first probed emit (any status >= 1) still lands.
    if (v.any((MiniVariant x) => (x.status ?? 1) >= 1)) {
      _variantFeed.add(v);
    }
  }

  @override
  void dispose() {
    _variantFeed.close();
    super.dispose();
  }
  final Set<String> _selTags = <String>{};
  bool _titleExpanded = false;

  /// '1 source', never '1 sources' (Part6/54).
  String get _sourceCountLabel {
    // xMovies: count its embed servers, not the title-page
    // fallback source appended beside them.
    int n = _sources.length;
    if (_xm) {
      final int embeds = _sources
          .where((JavSource s) =>
              !(Uri.tryParse(s.url)?.host ?? '').contains('xmovies'))
          .length;
      if (embeds > 0) n = embeds;
    }
    return n == 1
        ? tr('{n} source').replaceAll('{n}', '1')
        : tr('{n} sources').replaceAll('{n}', '$n');
  }
  bool _retried = false;

  /// Western main video comes from ONE website (Ruposh 2026-12-24):
  /// a western-sourced card keeps only its own site in Where, no
  /// cross-site live merge. JAV detail is separate, unchanged
  /// (catalogue + live merge as before).
  bool get _western => westernSites
      .any((AdultSite s) => s.id == widget.item.site.toLowerCase());

  /// xMovies is western (one website) but its catalogue card
  /// carries that site's OWN embed servers (mixdrop/streamtape/
  /// dood) as separate sources. The western take(1) below kept
  /// only the first (dood/myvidplay, Cloudflare-blocked) and
  /// dropped the playable servers: '1 source, URL myvidplay
  /// mismatch, Stream not found' (Problems 28/65).
  bool get _xm => widget.item.site.toLowerCase() == 'xmovies';

  /// Where rows: one website row for xMovies (title page), never
  /// one row per embed host. Other lanes unchanged.
  List<JavSource> get _whereSources {
    if (!_xm) return _sources;
    final String u = widget.item.url;
    if (u.startsWith('http') &&
        (Uri.tryParse(u)?.host ?? '').contains('xmovies')) {
      return <JavSource>[JavSource('xmovies', u, 0)];
    }
    return _sources.take(1).toList();
  }

  /// Detail lane, from the item itself: 'jav' (the 12 javSites
  /// only), 'adult' (western only), another tag, or '' unknown.
  /// A catalogue JAV card carries a jav site/source even when a
  /// western source was merged into its row, so any jav source
  /// makes it JAV; a western card opened from Adult has only
  /// western sources and stays adult. Unknown origin is JAV only
  /// when proven (Collect entry whose code is in the catalogue);
  /// a bare code string from a tube URL id proves nothing and
  /// must not pull the detail into the JAV lane/merge.
  String get _kind {
    final String tag = adultSiteTag(widget.item.site);
    if (tag == 'jav' ||
        widget.item.sources.any((JavSource s) => isJavSiteId(s.site))) {
      return 'jav';
    }
    if (tag.isNotEmpty) return tag;
    return widget.item.isProvenJav ? 'jav' : '';
  }

  /// Proven JAV identity for headline/studio/U/copy: catalogue,
  /// JAV site/source, or title-proven code. Western detail shows
  /// its real title instead of a code identity.
  bool get _provenJav => widget.item.isProvenJav;

  /// Search/Verify identity: the code for proven JAV, the real
  /// title for western (Verify used to search HQPorner for the
  /// fake tube-id code GAXO-542).
  String get _detailQuery {
    if (_provenJav && widget.item.code.isNotEmpty) {
      return widget.item.code;
    }
    // Proven JAV with no code field: the code recovered from the
    // title/URL is the search identity (the cleaned headline has
    // that code stripped as a duplicate). Western: the cleaned
    // headline, never the raw URL/hashtag junk title.
    if (_provenJav) {
      final String derived = _displayCode(widget.item);
      if (derived.isNotEmpty) return derived;
    }
    return _headline;
  }

  /// Detail/mini headline: code for proven JAV, real title for
  /// western, site name only when no real title exists (never a
  /// URL, never a tube-id code). The raw title is NOT trusted:
  /// a Sxyprn/FullPorn/xMovies title carrying an embedded URL +
  /// hashtags (or date/username meta) rendered verbatim over 12
  /// lines while its card was cleaned (Part6/21,54,63,72,83).
  /// Same cleaner as the card, with the card's displayed code,
  /// so card and detail agree; slug fallback second, site name
  /// only when neither yields a real title.
  String get _headline {
    final JavItem item = widget.item;
    if (_provenJav && item.code.isNotEmpty) return item.code;
    final String t = cleanListingTitle(item.title,
        siteName: item.siteName, code: _displayCode(item));
    if (t.isNotEmpty) return t;
    final String slug =
        slugTitleFromUrl(item.url, siteName: item.siteName);
    return slug.isNotEmpty ? slug : item.siteName;
  }

  /// Detail description / mini about (proven JAV only): the
  /// catalogue title cleaned the same way, '' when nothing real
  /// remains — never the raw URL/hashtag/date/username junk.
  String get _description {
    final JavItem item = widget.item;
    if (!_provenJav) return '';
    return cleanListingTitle(item.title,
        siteName: item.siteName, code: item.code);
  }

  /// Where/Source rows stay inside the detail's lane: JAV detail
  /// shows ONLY the 12 javSites (no Sxyprn/western leak), adult
  /// detail only western, other lanes only their own tag. The
  /// item's own row always survives (unknown Collect host).
  bool _sourceAllowed(JavSource s) => _siteAllowed(s.site);

  bool _siteAllowed(String site) {
    if (canonicalSiteId(site) == canonicalSiteId(widget.item.site)) {
      // Own row, unless it is a known non-JAV row on a JAV card
      // (the catalogue-merged leak itself). An unknown own host
      // (Collect entry) survives.
      final String t = adultSiteTag(site);
      if (_kind != 'jav' || t.isEmpty || t == 'jav') return true;
    }
    final String kind = _kind;
    if (kind.isEmpty) return true;
    if (kind == 'jav') return isJavSiteId(site);
    return adultSiteTag(site) == kind;
  }

  @override
  void initState() {
    super.initState();
    // Site ON/OFF applies to catalogue sources too: an OFF site must
    // not appear in Where or be resolved in Source. Lane filter
    // too: catalogue rows merged with western sources must not
    // show them in a JAV Where/Source.
    _sources = _filterJavggKissjav(
        _dedupeSources(widget.item.sources
            .where((JavSource s) =>
                AdultGate.siteOn(s.site) && _sourceAllowed(s))
            .toList()),
        widget.item.code);
    if (_western) {
      // Single Where row: own site only, even if an earlier merge
      // seated other sites (XNXX + Sxyprn ...) on this item.
      // xMovies keeps ALL own-site sources: they are that one
      // site's embed servers, not other websites.
      final String own = widget.item.site.toLowerCase();
      _sources = _sources
          .where((JavSource s) => s.site.toLowerCase() == own)
          .toList();
      if (!_xm) _sources = _sources.take(1).toList();
      if (_sources.isEmpty && widget.item.url.startsWith('http')) {
        _sources = <JavSource>[JavSource(own, widget.item.url, 0)];
      }
      // Catalogue embeds can go stale while the title page RSC
      // carries the fresh server list: resolve the title page
      // beside the embeds (parallel, servers dedupe by URL).
      if (_xm &&
          widget.item.url.startsWith('http') &&
          (Uri.tryParse(widget.item.url)?.host ?? '')
              .contains('xmovies') &&
          !_sources.any((JavSource s) => s.url == widget.item.url)) {
        _sources = <JavSource>[
          ..._sources,
          JavSource(own, widget.item.url, 0),
        ];
      }
    }
    gateLoad(() => _afterRoute(() {
      _resolveAll();
      // xHamster card with empty / 16x9-pixel listing poster:
      // rescue the real detail poster (thumbBig/og:image
      // 526-640 wide) into posterAlt so the hero is not the
      // blank placeholder (phone 2026-12-25). xHamster only;
      // a real listing poster never triggers the fetch.
      if (widget.item.site.toLowerCase() == 'xhamster' &&
          widget.item.url.startsWith('http')) {
        int posterW(String u) =>
            int.tryParse(
                RegExp(r's\(w:(\d+),').firstMatch(u)?.group(1) ??
                    '') ??
            0;
        bool bad(String u) =>
            !isRealPosterUrl(u) ||
            (posterW(u) > 0 && posterW(u) <= 16);
        if (bad(widget.item.poster) && bad(widget.item.posterAlt)) {
          xhamsterDetailPoster(widget.item.url).then((String url) {
            if (!mounted || url.isEmpty) return;
            // Both slots: backdrop (alt) AND portrait overlay
            // (poster) — alt-only left the 16px poster showing.
            setState(() {
              widget.item.posterAlt = url;
              widget.item.poster = url;
            });
          }).catchError((Object _) {});
        }
      }
      // JAV merges by code; adult merges by title. Western main
      // video comes from ONE website: no cross-site live merge.
      if (!_western && (_kind == 'jav' || _kind == 'adult')) {
        _liveMerge();
      }
    }));
  }

  /// Runs [run] once the page-open animation has finished: the 12-site
  /// search + stream resolve started inside the transition and made
  /// opening a video card stutter.
  void _afterRoute(VoidCallback run) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final Animation<double>? a = ModalRoute.of(context)?.animation;
      if (a == null ||
          a.status == AnimationStatus.completed ||
          a.status == AnimationStatus.dismissed) {
        run();
        return;
      }
      late AnimationStatusListener l;
      l = (AnimationStatus st) {
        if (st == AnimationStatus.completed ||
            st == AnimationStatus.dismissed) {
          a.removeStatusListener(l);
          if (mounted) run();
        }
      };
      a.addStatusListener(l);
    });
  }

  bool _liveMerging = false;
  bool _liveMergeAgain = false;
  int _activeResolves = 0;

  /// Progressive merge: each site folds into Where/Source the
  /// moment it answers (onSite). Lane-pure: a JAV detail live-
  /// searches ONLY the 12 javSites and an adult detail ONLY
  /// western — westernSearch used to run beside JAV here and
  /// fold exact-code western hits (Sxyprn Mlmm-066.html x6 +
  /// /post/ rows) into the JAV Where/Source. Other lanes
  /// (webseries/hentai/...) keep their own rows, no live lane.
  Future<void> _liveMerge() async {
    if (_western || !AdultGate.open) return;
    if (_liveMerging) {
      // Verify-clear reload landing mid-merge was dropped, so
      // the just-verified site never refetched on this detail.
      _liveMergeAgain = true;
      return;
    }
    _liveMerging = true;
    try {
      void fold(List<JavItem> items, List<AdultSite> verify,
          {String genuineSite = ''}) {
        if (!mounted || !AdultGate.open) return;
        final Set<String> seen = _sources
            .map((JavSource s) => '${s.site.toLowerCase()}|${_rowUrlKey(s.url)}')
            .toSet();
        final List<JavSource> added = <JavSource>[];
        final String altBefore = widget.item.posterAlt;
        for (final JavItem it in items) {
          // Defence in depth: even a wrong-lane item folds
          // nothing (and lends no poster) into this detail.
          if (!_siteAllowed(it.site)) {
            continue;
          }
          // JavGG/KissJav only: a live item whose own code is
          // not this card's exact code is another video (fuzzy
          // KVS search look-alike) — fold nothing, lend no
          // poster. Code-less items still pass to the URL
          // filter below.
          final String itSite = it.site.toLowerCase();
          if ((itSite == 'javgg' || itSite == 'kissjav') &&
              it.code.isNotEmpty &&
              normalizeCode(it.code).replaceAll('-MR', '') !=
                  normalizeCode(widget.item.code)
                      .replaceAll('-MR', '')) {
            continue;
          }
          widget.item.addPosterAlt(it.poster);
          for (final JavSource src in it.sources) {
            if (_sources.length + added.length >= 40) break;
            if (_sourceAllowed(src) &&
                seen.add(
                    '${src.site.toLowerCase()}|${_rowUrlKey(src.url)}')) {
              added.add(src);
            }
          }
        }
        // JavGG/KissJav flood guard on the merged list too:
        // existing rows keep their slots, only surviving new
        // rows count as added (resolve/Verify-clear below).
        final List<JavSource> mergedAll = _filterJavggKissjav(
            <JavSource>[..._sources, ...added], widget.item.code);
        final Set<String> beforeKeys = _sources
            .map((JavSource s) =>
                '${s.site.toLowerCase()}|${_rowUrlKey(s.url)}')
            .toSet();
        added
          ..clear()
          ..addAll(mergedAll.where((JavSource s) => !beforeKeys
              .contains(
                  '${s.site.toLowerCase()}|${_rowUrlKey(s.url)}')));
        // A site that seated a source is not blocked: its
        // stale Verify row goes (success disappears). Seated
        // includes catalogue sources already on the detail —
        // only counting newly-added live rows left the Verify
        // button up beside a seated source for the same site.
        final Set<String> seated = <String>{
          for (final JavSource s in _sources) canonicalSiteId(s.site),
          for (final JavSource s in added) canonicalSiteId(s.site),
        };
        // Fresh SupJav/MissAV verify verdict, not seated and
        // not proven genuine-empty: a stale ok must not hide
        // the chip in this Where (2026-12-26). Genuine-empty
        // removes any stale chip row below instead.
        for (final AdultSite v in verify) {
          if (!seated.contains(canonicalSiteId(v.id)) &&
              v.id != genuineSite) {
            _VerifyState.noteVerify(v, _detailQuery);
          }
        }
        final List<AdultSite> newVerify = <AdultSite>[
          for (final AdultSite v in verify)
            if (!_VerifyState.isOk(v.id) &&
                v.id != genuineSite &&
                !seated.contains(canonicalSiteId(v.id)) &&
                !_verify.any((AdultSite x) => x.id == v.id))
              v,
        ];
        final bool verifyChanged = newVerify.isNotEmpty ||
            _verify.any((AdultSite v) =>
                seated.contains(canonicalSiteId(v.id)) ||
                v.id == genuineSite);
        if (added.isEmpty &&
            !verifyChanged &&
            widget.item.posterAlt == altBefore) {
          return;
        }
        setState(() {
          // Dedupe by site+canonical URL on every fold, so a
          // repeated fold can never re-add a Where row.
          _sources = _filterJavggKissjav(
              _dedupeSources(<JavSource>[..._sources, ...added]),
              widget.item.code);
          _verify = <AdultSite>[
            for (final AdultSite v in _verify)
              if (!seated.contains(canonicalSiteId(v.id)) &&
                  v.id != genuineSite)
                v,
            ...newVerify,
          ];
        });
        // Live-seated source = proven reachable: clear the
        // site's Verify chip everywhere, not just this detail.
        for (final JavSource s in added) {
          final String id = canonicalSiteId(s.site);
          if (_VerifyState.blocked.containsKey(id)) {
            _VerifyState.markOk(id);
          }
        }
        if (added.isNotEmpty) _resolveSources(added);
      }

      final String kind = _kind;
      if (kind == 'jav') {
        await liveSearchJav(widget.item.code,
            enabled: AdultGate.enabledSiteIds,
            onSite: (LiveSiteResult r) => fold(
                r.items, r.verify ? <AdultSite>[r.site] : <AdultSite>[],
                genuineSite: r.genuineEmpty ? r.site.id : ''));
      } else if (kind == 'adult') {
        // Live web is the main source for adult: every enabled
        // western site searched separately by title, exact-ish
        // title + duration match only (a wrong video is worse
        // than one source), own site excluded (already resolving),
        // max 2 rows per site so Where stays readable. Catalogue
        // rows already on the card stay as the fast first paint.
        String flat(String v) =>
            v.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();
        final List<String> want = flat(widget.item.title)
            .split(' ')
            .where((String w) => w.length >= 3)
            .toSet()
            .toList();
        if (want.isEmpty) return;
        final String query = want.take(6).join(' ');
        final Map<String, int> perSite = <String, int>{};
        bool titleMatch(JavItem it) {
          if (canonicalSiteId(it.site) ==
              canonicalSiteId(widget.item.site)) {
            // xMovies exception: a live card carries only the title
            // page, the catalogue row for the SAME slug carries the
            // proven embed servers (dood/mixdrop/streamtape). Fold
            // that exact-slug row only; every other own-site row is
            // still a duplicate of the card already resolving.
            String slugOf(String u) =>
                (Uri.tryParse(u)?.pathSegments ?? const <String>[])
                    .where((String e) => e.isNotEmpty)
                    .join('/');
            return it.site == 'xmovies' &&
                slugOf(it.url).isNotEmpty &&
                slugOf(it.url) == slugOf(widget.item.url) &&
                (perSite[it.site] = (perSite[it.site] ?? 0) + 1) <= 2;
          }
          // Whole-word match: substring let 'love' hit 'glove'
          // and seat a wrong video as a source.
          final Set<String> hay = flat(it.title).split(' ').toSet();
          final int hit = want.where(hay.contains).length;
          if (hit * 10 < want.length * 7) return false;
          final int a = widget.item.durationSec;
          final int b = it.durationSec;
          if (a > 0 && b > 0 && (a - b).abs() > 180 && (a - b).abs() * 5 > a) {
            return false;
          }
          return (perSite[it.site] = (perSite[it.site] ?? 0) + 1) <= 2;
        }

        await westernSearch(query,
            enabled: AdultGate.enabledSiteIds,
            onItems: (List<JavItem> items) =>
                fold(items.where(titleMatch).toList(), <AdultSite>[]),
            onVerify: (AdultSite site) {
              if (!mounted || !AdultGate.open) return;
              if (_verify.any((AdultSite x) => x.id == site.id)) return;
              setState(() => _verify = <AdultSite>[..._verify, site]);
            });
      }
    } finally {
      _liveMerging = false;
      if (_liveMergeAgain && mounted) {
        _liveMergeAgain = false;
        unawaited(_liveMerge());
      }
    }
  }

  Future<void> _resolveAll() => _resolveSources(_sources, replace: true);

  Future<void> _resolveSources(List<JavSource> sources,
      {bool replace = false}) {
    if (!AdultGate.open) return Future<void>.value();
    if (_western) {
      final String own = widget.item.site.toLowerCase();
      sources = sources
          .where((JavSource s) => s.site.toLowerCase() == own)
          .toList();
      // xMovies: every own embed server resolves in parallel;
      // take(1) was the 1-source myvidplay bug (28/65).
      if (!_xm) sources = sources.take(1).toList();
      if (sources.isEmpty) return Future<void>.value();
    }
    if (_resolving && replace) {
      _pendingSources = <JavSource>[..._pendingSources, ...sources];
      return _resolveFuture ?? Future<void>.value();
    }
    // Non-replace batches (live-merged sources) resolve beside
    // the initial race instead of queueing behind its slowest
    // hidden-render; _dedupeServers merges the rows green-first.
    _resolveFuture = _resolveInner(sources, replace: replace);
    return _resolveFuture!;
  }

  Future<void> _resolveInner(List<JavSource> sources,
      {bool replace = false}) async {
    if (replace) _resolving = true;
    _activeResolves++;
    if (mounted) {
      setState(() {
        _busy = true;
        if (replace) {
          _servers = <AdultServer>[];
          // Fresh attempt: Checking until it settles, the old
          // failure no longer describes this resolve.
          _miniFailed = false;
        }
      });
    }
    try {
      final List<AdultServer> servers = await raceResolve(sources,
          onServer: (AdultServer s) {
        if (!mounted) return;
        setState(() {
          _servers = _dedupeServers(<AdultServer>[..._servers, s]);
          if (_usableServer(s)) _miniFailed = false;
        });
        _emitVariants();
      });
      if (!mounted) return;
      setState(() {
        // Always merge current rows: a concurrent live batch may
        // have proven a green server while this batch ran, and
        // replace-wiping it lost that row. Pre-refresh stale rows
        // were already cleared when the replace batch started.
        _servers = _dedupeServers(<AdultServer>[
          ..._servers,
          ...servers,
        ])
          ..sort((AdultServer a, AdultServer b) {
            final int? ladder = _ladderFirst(a, b);
            if (ladder != null) return ladder;
            if (_effStatus(a) != _effStatus(b)) {
        return _effStatus(b).compareTo(_effStatus(a));
      }
            final int sa = a.streamUrl.isNotEmpty ? 1 : 0;
            final int sb = b.streamUrl.isNotEmpty ? 1 : 0;
            if (sa != sb) return sb.compareTo(sa);
            if (a.rank != b.rank) return a.rank.compareTo(b.rank);
            return b.quality.compareTo(a.quality);
          });
        if (_servers.any((AdultServer s) => s.status == 2)) {
          _miniFailed = false;
        }
        _note = _servers.any((AdultServer s) => s.status == 2)
            ? ''
            : _western
                ? ''
                : tr('No stream proven yet — yellow may still play, Verify blocked sites.');
      });
      _emitVariants();
    } catch (e) {
      if (kDebugMode) debugPrint('detail resolve failed: $e');
      if (_western) {
        // No 'Server check failed' text: retry the own site once,
        // silently; Refresh stays for a manual retry (old style).
        if (mounted) setState(() => _note = '');
        if (!_retried && mounted) {
          _retried = true;
          setState(() => _retryPending = true);
          Future<void>.delayed(const Duration(seconds: 2), () {
            _retryPending = false;
            if (mounted && AdultGate.open) _resolveAll();
          });
        }
      } else if (mounted) {
        setState(() => _note = tr('Server check failed — tap Refresh'));
      }
    } finally {
      _activeResolves--;
      if (replace) _resolving = false;
      final bool busy =
          _activeResolves > 0 || _pendingSources.isNotEmpty;
      if (mounted) setState(() => _busy = busy);
      _busy = busy;
    }
    if (_pendingSources.isNotEmpty && mounted) {
      final List<JavSource> next = _pendingSources;
      _pendingSources = <JavSource>[];
      await _resolveSources(next);
    }
  }

  bool _miniOpen = false; // double-tap Play Now / server row

  /// Server-row tap: opens the mini-player/watch page with that
  /// server first, never fullscreen direct (old watch page).
  void _playServer(AdultServer server) => _openMini(first: server);

  /// Play Now: always opens the mini-player/watch page at once,
  /// even while servers are still resolving — the page shows its
  /// loading state and starts when a server is ready, instead of
  /// the tap silently waiting on the resolve behind the detail.
  void _playNow() => _openMini();

  void _openMini({AdultServer? first}) {
    if (!AdultGate.open || _miniOpen) return;
    _miniOpen = true;
    final item = widget.item;
    // Old pp-vf Verify rows inside the watch page: only sites
    // the live merge proved blocked (_verify) and not already
    // verified. Tap = the same flow as the detail Verify chips:
    // first tap opens the site search page in the browser, a
    // later tap rechecks; verified removes the row (and the
    // detail chips auto-recheck on resume via _VerifyChips).
    final Set<String> verifySeen = <String>{};
    final List<MiniVerifySite> verifySites = <MiniVerifySite>[
      // Western: no Verify rows at all (incl. HQPorner). Only
      // truly blocked: a site that already proved a stream for
      // this title is not blocked, no Verify row.
      for (final AdultSite site in _western
          ? const <AdultSite>[]
          : _verify.where((AdultSite v) => v.id != 'hqporner' && v.id != 'javmost' && v.id != 'porntrex'))
        if (!_VerifyState.isOk(site.id) &&
            !_sources.any((JavSource s) =>
                canonicalSiteId(s.site) == canonicalSiteId(site.id)) &&
            !_servers.any((AdultServer s) =>
                s.site == site.id && s.status == 2) &&
            verifySeen.add(site.id))
          MiniVerifySite(
            id: site.id,
            name: site.name,
            verifyRev: _VerifyState.rev,
            isVerified: () => _VerifyState.isOk(site.id),
            onVerify: () async {
              if (!AdultGate.open) return false;
              if (_VerifyState.isOk(site.id)) return true;
              final bool wasOpened = (_verifyOpened.contains(site.id) ||
                      _VerifyState.opened.contains(site.id)) &&
                  !_VerifyState.stillBlocked.contains(site.id);
              if (wasOpened) {
                final bool ok =
                    await _VerifyState.recheck(site, _detailQuery);
                if (ok) {
                  _verifyOpened.remove(site.id);
                  if (mounted) await _liveMerge();
                  return true;
                }
                _verifyOpened.add(site.id);
                await _VerifyState.openVerify(site, _detailQuery);
                return _VerifyState.isOk(site.id);
              }
              _verifyOpened.add(site.id);
              await _VerifyState.openVerify(site, _detailQuery);
              return _VerifyState.isOk(site.id);
            },
          ),
    ];
    pushOnce(
        context,
        opaqueRoute<void>((_) => MiniWatchScreen(
                  title: _headline,
                  poster: item.poster,
                  // Western headline IS the title; repeating it as
                  // the description was the screenshot layout.
                  about: _description,
                  meta: <String>[
                    tr('ADULT 18+'),
                    item.siteName,
                    if (_durationFor(item) > 0)
                      tr('{n} min').replaceAll(
                          '{n}', '${_durationFor(item) ~/ 60}'),
                    _sourceCountLabel,
                  ].join(' · '),
                  emptyNote: _western
                      ? tr('Stream not found — tap Refresh')
                      : tr('Stream not found — try Refresh / Verify'),
                  verifySites: verifySites,
                  // Old Play Now report: EVERY server tried,
                  // including dead/embed-only rows that never
                  // enter the playable queue, evaluated when
                  // the report opens so statuses are final.
                  reportSources: () {
                    final List<MiniVariant> ordered =
                        _orderedVariants(first: first);
                    final String bestUrl =
                        ordered.isEmpty ? '' : ordered.first.url;
                    return <MiniReportSource>[
                      for (final AdultServer srv in _servers)
                        MiniReportSource(
                          name: adultSiteName(srv.site),
                          title: srv.name,
                          url: srv.pageUrl,
                          streamUrl: srv.playUrl,
                          failed: srv.status == 0,
                          uncensored: _provenJav && srv.uncensored,
                          best: bestUrl.isNotEmpty &&
                              srv.playUrl == bestUrl,
                        ),
                    ];
                  },
                  // Ready stream plays on frame one (click-to-play);
                  // late-proven servers join via the feed; Refresh
                  // forces a fresh resolve instead of replaying
                  // the same embed-only snapshot.
                  initialVariants: _orderedVariants(first: first),
                  variantUpdates: () async* {
                    final List<MiniVariant> now =
                        _orderedVariants(first: first);
                    if (now.isNotEmpty) yield now;
                    yield* _variantFeed.stream;
                  },
                  loadVariants: () => _miniVariants(first: first),
                  refreshVariants: () async {
                    unawaited(_liveMerge());
                    await _resolveAll()
                        .timeout(const Duration(seconds: 45),
                            onTimeout: () {});
                    final List<MiniVariant> v =
                        _orderedVariants(first: first);
                    if (mounted) {
                      setState(() => _miniFailed = v.isEmpty);
                    }
                    return v;
                  },
                  onRemoveAdmin: () => hidesSet(<Map>[
                    for (final JavSource s in _sources)
                      if (s.url.startsWith('http'))
                        <String, String>{
                          'k': s.url,
                          'm': 'hide',
                          'sn': s.site,
                        },
                  ]),
                ))).whenComplete(() => _miniOpen = false);
  }

  static int _serverOrder(AdultServer a, AdultServer b) {
    final int? ladder = _ladderFirst(a, b);
    if (ladder != null) return ladder;
    if (_effStatus(a) != _effStatus(b)) {
        return _effStatus(b).compareTo(_effStatus(a));
      }
    if (a.uncensored != b.uncensored) return a.uncensored ? -1 : 1;
    final int sa = a.streamUrl.isNotEmpty ? 1 : 0;
    final int sb = b.streamUrl.isNotEmpty ? 1 : 0;
    if (sa != sb) return sb.compareTo(sa);
    if (a.rank != b.rank) return a.rank.compareTo(b.rank);
    return b.quality.compareTo(a.quality);
  }

  List<MiniVariant> _toVariants(List<AdultServer> ordered) {
    // Play Now plays the own site only for western, even if a
    // stale cross-site server row is still in _servers.
    if (_western) {
      final String own = widget.item.site.toLowerCase();
      ordered = ordered
          .where((AdultServer s) => s.site.toLowerCase() == own)
          .toList();
    }
    final Set<String> seenUrl = <String>{};
    // Stream rows only: an embed-only playUrl is landing HTML —
    // ExoPlayer parse-errors on it and the bridge gate drops it,
    // so the mini queue "played" nothing server after server.
    // raceResolve resolves embeds to files; one that would not
    // resolve stays a yellow detail row, never a mini variant.
    String urlOf(AdultServer s) => s.streamUrl.isNotEmpty
        ? s.streamUrl
        : (s.embedUrl.isNotEmpty &&
                !isLandingEmbedUrl(s.embedUrl) &&
                // JavGuru searcho player shell is landing HTML
                // isLandingEmbedUrl does not know: seating it
                // queued a web page as a "stream".
                !s.embedUrl.contains('/searcho/')
            ? s.embedUrl
            : '');
    // Only-red queue: _orderedVariants already falls back to
    // every playUrl row when nothing usable exists ("only-red
    // rows still try natively last"), but this status!=0 filter
    // then dropped them all — a Dart-probe 404 (CDN token bound
    // to the native UA/cookie jar the probe does not send)
    // became Stream not found without the player ever trying
    // (Part7/24). Red beside any green/yellow still never queues.
    final bool onlyRed = ordered.isNotEmpty &&
        ordered.every((AdultServer s) => s.status == 0);
    return <MiniVariant>[
      for (final AdultServer s in ordered)
        if ((s.status != 0 || onlyRed) &&
            urlOf(s).isNotEmpty &&
            !isAdStreamUrl(urlOf(s)) &&
            seenUrl.add(urlOf(s)))
          MiniVariant(
            url: urlOf(s),
            label: s.name,
            siteName: adultSiteName(s.site),
            quality: s.quality,
            // Per-server referer: each queue item carries its own
            // source page, so referer-gated CDNs accept it and
            // auto-next never sends the previous site's page URL.
            referer: s.referer.isNotEmpty ? s.referer : s.pageUrl,
            status: s.status,
            // U identity is proven-JAV only, even if a western
            // source row carried an uncensored/mosaic marker.
            uncensored: _provenJav && s.uncensored,
          ),
    ];
  }

  /// Background resolve for the watch page (runs behind the mini
  /// player's loading state, never in front of Play Now).
  Future<List<MiniVariant>> _miniVariants({AdultServer? first}) async {
    if (!AdultGate.open) return const <MiniVariant>[];
    if (first != null &&
        first.streamUrl.isEmpty &&
        (first.embedUrl.isEmpty || isLandingEmbedUrl(first.embedUrl))) {
      // Server row with no stream yet: resolve its page in-app;
      // website only via Where/Verify, never here.
      if (first.pageUrl.startsWith('http')) {
        final List<AdultServer> fresh = await raceResolve(
            <JavSource>[JavSource(first.site, first.pageUrl, 0)]);
        if (!mounted || !AdultGate.open) return const <MiniVariant>[];
        final List<AdultServer> usableFresh = fresh
            .where((AdultServer s) =>
                s.status != 0 &&
                !isAdStreamUrl(s.playUrl) &&
                (s.streamUrl.isNotEmpty ||
                    (s.embedUrl.isNotEmpty &&
                        !isLandingEmbedUrl(s.embedUrl))))
            .toList()
          ..sort(_serverOrder);
        if (usableFresh.isNotEmpty) {
          setState(() => _servers =
              _dedupeServers(<AdultServer>[...fresh, ..._servers]));
          // Fall through with the fresh stream first so the rest
          // of the queue stays as auto-next backups.
          first = usableFresh.first;
        }
      }
      final AdultServer? picked = first;
      if (picked != null &&
          picked.streamUrl.isEmpty &&
          (picked.embedUrl.isEmpty || isLandingEmbedUrl(picked.embedUrl))) {
        // This server would not resolve: other servers still get
        // their turn instead of an empty mini page.
        if (mounted) {
          setState(() => _note = tr(
              'Stream not found on this server — try another server / Verify'));
        }
        first = null;
      }
    }
    if (first == null) {
      // A proven/usable stream already resolved plays NOW: waiting
      // out the whole busy resolve (then live-merge) first was the
      // mini page spinning while a green server sat ready. Only
      // wait when nothing stream-shaped exists yet, and cap the
      // whole chain at 40 s (four 25 s waits stacked past the
      // mini loader's own cap and returned empty).
      bool usable() => _servers.any((AdultServer s) =>
          s.status != 0 &&
          !isAdStreamUrl(s.playUrl) &&
          (s.streamUrl.isNotEmpty ||
              (s.embedUrl.isNotEmpty && !isLandingEmbedUrl(s.embedUrl))));
      final watch = Stopwatch()..start();
      Duration left() {
        final r = 40 - watch.elapsed.inSeconds;
        return Duration(seconds: r < 1 ? 1 : r);
      }

      if (!usable() && _busy) {
        await _resolveFuture?.timeout(left(), onTimeout: () {});
      }
      if (!mounted || !AdultGate.open) return const <MiniVariant>[];
      if (!usable() && _servers.isEmpty) {
        await _resolveAll().timeout(left(), onTimeout: () {});
      }
      // Embed-only yellow rows are NOT usable: the old
      // any(status!=0) test saw yellow, skipped the retry, and
      // _toVariants then dropped every landing embed = empty
      // queue, poster only (MLMM-066 JavMost/nJAV/GIGA).
      if (!usable() &&
          (_kind == 'jav' || _kind == 'adult') &&
          watch.elapsed < const Duration(seconds: 25)) {
        // One live-merge + re-resolve retry instead of dumping
        // the user into the source website.
        await _liveMerge().timeout(left(), onTimeout: () {});
        if (_busy) {
          await _resolveFuture?.timeout(left(), onTimeout: () {});
        }
      }
      if (!mounted || !AdultGate.open) return const <MiniVariant>[];
    }
    final List<MiniVariant> variants = _orderedVariants(first: first);
    if (mounted) {
      setState(() {
        _miniFailed = variants.isEmpty;
        if (variants.isEmpty) {
          _note = tr('Stream not found — try Refresh / Verify');
        }
      });
    }
    return variants;
  }

  /// Queue build, green-first: proven (uncensored first) >
  /// yellow stream > embed, rank/quality inside a tier. A
  /// clicked green/yellow server plays first unless a proven
  /// server exists and the click was not proven; a red click
  /// queues last. Only-red rows still try natively last.
  List<MiniVariant> _orderedVariants({AdultServer? first}) {
    List<AdultServer> usable = _servers
        .where((AdultServer s) =>
            s != first && s.status != 0 && !isAdStreamUrl(s.playUrl))
        .toList()
      ..sort(_serverOrder);
    // Checking rows (status -1) never sit in a probed queue:
    // beside a proven/yellow rung they only re-head the queue
    // unproven on the next emit (Part8/29). All-checking keeps
    // them (Play Now fast start before any probe lands).
    if (usable.any((AdultServer s) => s.status >= 1)) {
      // Checking row WITH an extracted file (probe still
      // running, xMovies Mixdrop Part1) is a real queue row;
      // only stream-less checking rows drop beside probed ones.
      usable = usable
          .where((AdultServer s) =>
              s.status >= 1 || s.streamUrl.isNotEmpty)
          .toList();
    }
    final List<AdultServer> ordered = first == null
        ? (usable.isNotEmpty
            ? usable
            : _servers
                .where((AdultServer s) => s.playUrl.isNotEmpty)
                .toList()
              ..sort(_serverOrder))
        : (first.status == 2 ||
                // A manually tapped Noodle rung plays first even
                // when a lower rung is the only green: the old
                // rule queued the tap LAST behind green 240p, so
                // manual 720P sat black behind the wrong rung
                // (Part8/29). Red taps still queue last.
                ((first.site == 'noodlemagazine' ||
                        first.site == 'xhamster' ||
                        first.site == 'xnxx') &&
                    first.status >= 1) ||
                !usable.any((AdultServer s) => s.status == 2)
            ? <AdultServer>[first, ...usable]
            : <AdultServer>[...usable, first]);
    final List<MiniVariant> variants = _toVariants(ordered);
    if (variants.isEmpty && mounted && !_western) {
      setState(() => _note = tr('Stream not found — try Refresh / Verify'));
    }
    return variants;
  }

  /// Tags from evidence only: genre words actually present in the
  /// title (never invented). Multi-select + Search, old style.
  List<String> _tagsOf(JavItem item) {
    const List<String> genreWords = <String>[
      'Uncensored', 'Creampie', 'Blowjob', 'Big Tits', 'Schoolgirl',
      'Uniform', 'Cosplay', 'Nurse', 'Teacher', 'Office', 'Married',
      'Milf', 'Mature', 'Squirting', 'Facial', 'Bukkake', 'Threesome',
      'Lesbian', 'Massage', 'Outdoor', 'Public', 'Bondage', 'Anal',
      'Deepthroat', 'Handjob', 'Footjob', 'Titjob', 'Cowgirl',
      'Doggy', 'POV', 'VR', '4K', 'Decensored', 'Leaked',
    ];
    final String low = item.title.toLowerCase();
    return <String>[
      for (final String g in genreWords)
        if (low.contains(g.toLowerCase())) g,
    ].take(12).toList();
  }

  Widget _siteIcon(String url, String name) {
    final String host = Uri.tryParse(url)?.host ?? '';
    Widget letter() => Container(
          width: 38,
          height: 38,
          alignment: Alignment.center,
          decoration: BoxDecoration(
              color: Theme.of(context)
                  .colorScheme
                  .onSurface
                  .withValues(alpha: .08),
              borderRadius: BorderRadius.circular(10)),
          child: Text(name.isEmpty ? '?' : name[0].toUpperCase(),
              style: const TextStyle(fontWeight: FontWeight.w800)),
        );
    if (host.isEmpty) return letter();
    // Letter tile behind the favicon (Part6/64): the Google
    // favicon fetch landed late and the icon slot sat blank;
    // now the letter shows instantly and the favicon swaps in.
    return SizedBox(
      width: 38,
      height: 38,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          letter(),
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: CachedImage(
              'https://www.google.com/s2/favicons?sz=64&domain=$host',
              width: 38,
              height: 38,
              cacheWidth: 76,
              fit: BoxFit.cover,
              errorBuilder: (BuildContext c, Object e, StackTrace? s) =>
                  letter(),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    final JavItem item = widget.item;
    final ColorScheme c = Theme.of(context).colorScheme;
    final double width = MediaQuery.sizeOf(context).width;
    final double heroH = width * 11 / 16;
    // U / actress / studio are JAV identities: proven JAV only.
    // A western detail keeps its real title headline, tags and
    // Where rows, with no code/studio/U invented from its URL id
    // or an uncensored/mosaic marker on a western source.
    final bool unc = _provenJav &&
        (item.isUncensored ||
            _sources.any((JavSource s) => s.uncensored));
    final String actress =
        _provenJav ? actressOfTitle(item.title) : '';
    final String studio =
        _provenJav && item.code.contains('-') ? item.prefix : '';
    final List<String> tags = _tagsOf(item);
    final String meta = <String>[
      tr('ADULT 18+'),
      item.siteName,
      if (_durationFor(item) > 0)
        tr('{n} min').replaceAll('{n}', '${_durationFor(item) ~/ 60}'),
      _sourceCountLabel,
    ].join(' · ');
    void push(Widget w) =>
        pushOnce(context, opaqueRoute<void>((_) => w));
    // Backdrop vs portrait dedupe (Part6/63): both used the same
    // _itemPoster, so one image showed twice. A distinct alt
    // poster becomes the backdrop; with no distinct image a
    // western detail drops the duplicate portrait overlay (JAV
    // keeps the old hero exactly).
    final bool hasAltPoster = isRealPosterUrl(item.posterAlt) &&
        item.posterAlt != item.poster;
    final bool showPortrait = _provenJav || hasAltPoster;
    final JavItem backdropItem = hasAltPoster
        ? (JavItem(
            code: item.code,
            site: item.site,
            title: item.title,
            poster: item.posterAlt,
            url: item.url,
            siteName: item.siteName,
            sources: item.sources,
            durationSec: item.durationSec,
          )
            ..posterAlt = item.poster
            ..javProven = item.javProven
            ..shortMedia = item.shortMedia)
        : item;
    return Scaffold(
      body: ListView(
        padding: EdgeInsets.zero,
        children: <Widget>[
          // Old hero: 16/11 backdrop fade, glass X top-left,
          // poster overlapping the bottom edge with U on it.
          Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              SizedBox(
                width: width,
                height: heroH,
                child: Stack(
                  fit: StackFit.expand,
                  children: <Widget>[
                    _itemPoster(backdropItem, cacheWidth: 780),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: <Color>[
                            Colors.black.withValues(alpha: .25),
                            Colors.transparent,
                            Theme.of(context).scaffoldBackgroundColor,
                          ],
                          stops: const <double>[0, .55, 1],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Positioned(
                left: 14,
                top: MediaQuery.paddingOf(context).top + 10,
                child: ClipOval(
                  child: BackdropFilter(
                    filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
                    child: Material(
                      color: Colors.black.withValues(alpha: .38),
                      child: IconButton(
                        tooltip: tr('Close'),
                        icon: const Icon(Icons.close, color: Colors.white),
                        onPressed: () => Navigator.of(context).maybePop(),
                      ),
                    ),
                  ),
                ),
              ),
              if (showPortrait)
                Positioned(
                left: 16,
                bottom: -44,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: Stack(
                    children: <Widget>[
                      SizedBox(
                          width: 104,
                          height: 156,
                          child: _itemPoster(item, cacheWidth: 342)),
                      if (unc)
                        const Positioned(
                            left: 6, top: 6, child: UBadge()),
                    ],
                  ),
                ),
              ),
            ],
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(showPortrait ? 136 : 16, 10, 16, 0),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 58),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      if (unc) ...<Widget>[
                        const UBadge(),
                        const SizedBox(width: 6),
                      ],
                      Expanded(
                        child: GestureDetector(
                          // Long western titles capped at 3 lines
                          // (a 12-line title pushed everything
                          // below off screen); tap expands.
                          onTap: _provenJav
                              ? null
                              : () => setState(
                                  () => _titleExpanded = !_titleExpanded),
                          child: Text(_headline,
                              maxLines: _provenJav
                                  ? 1
                                  : (_titleExpanded ? null : 3),
                              overflow: _titleExpanded && !_provenJav
                                  ? TextOverflow.visible
                                  : TextOverflow.ellipsis,
                              style: const TextStyle(
                                  fontSize: 20,
                                  fontWeight: FontWeight.w800)),
                        ),
                      ),
                      if (!_provenJav && _headline.length > 80)
                        IconButton(
                          tooltip: tr(_titleExpanded ? 'Less' : 'More'),
                          icon: Icon(_titleExpanded
                              ? Icons.expand_less
                              : Icons.expand_more),
                          onPressed: () => setState(
                              () => _titleExpanded = !_titleExpanded),
                        ),
                      if (_provenJav && item.code.isNotEmpty)
                        IconButton(
                          tooltip: tr('Copy code'),
                          icon: const Icon(Icons.copy),
                          onPressed: () async {
                            await Clipboard.setData(
                                ClipboardData(text: item.code));
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                      content: Text(tr('{code} copied')
                                          .replaceAll('{code}', item.code))));
                            }
                          },
                        ),
                    ],
                  ),
                  Text(meta,
                      style: TextStyle(
                          fontSize: 12.5, color: c.onSurfaceVariant)),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                // Description: the catalogue title is the only
                // description data that exists (no invented story).
                // Western headline already is that title, so it is
                // not repeated below as a fake description.
                // Cleaned (Part6): raw title junk never renders.
                if (_description.isNotEmpty)
                  Text(_description,
                      maxLines: 4, overflow: TextOverflow.ellipsis),
                if (actress.isNotEmpty || studio.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 12),
                  Wrap(spacing: 8, runSpacing: 8, children: <Widget>[
                    if (actress.isNotEmpty)
                      ActionChip(
                        avatar: const Icon(Icons.person, size: 16),
                        label: Text(actress),
                        onPressed: () =>
                            push(ActressProfileScreen(
                                name: actress, javTheme: true)),
                      ),
                    if (studio.isNotEmpty)
                      ActionChip(
                        avatar: const Icon(Icons.business, size: 16),
                        label: Text(studio),
                        onPressed: () =>
                            push(StudioVideosScreen(prefix: studio)),
                      ),
                  ]),
                ],
                if (tags.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 16),
                  Text(tr('Tags'),
                      style: const TextStyle(
                          fontSize: 16, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 4),
                  Text(tr('Select tags, then tap Search'),
                      style: TextStyle(
                          fontSize: 12, color: c.onSurfaceVariant)),
                  const SizedBox(height: 8),
                  Wrap(spacing: 8, runSpacing: 8, children: <Widget>[
                    for (final String t in tags)
                      FilterChip(
                        label: Text(t),
                        selected: _selTags.contains(t),
                        onSelected: (bool on) => setState(() {
                          if (on) {
                            _selTags.add(t);
                          } else {
                            _selTags.remove(t);
                          }
                        }),
                      ),
                    // Search appears only once a tag is picked:
                    // a permanently greyed button read as broken.
                    if (_selTags.isNotEmpty)
                      FilledButton.icon(
                        onPressed: () => push(JavHubScreen(
                            initialQuery: _selTags.join(' '))),
                        icon: const Icon(Icons.search, size: 18),
                        label: Text(tr('Search')),
                      ),
                  ]),
                ],
                const SizedBox(height: 20),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                          '${tr('Where to watch')} · ${_whereSources.length}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: 17, fontWeight: FontWeight.w700)),
                    ),
                    IconButton(
                      tooltip: tr('Refresh'),
                      icon: const Icon(Icons.refresh),
                      onPressed: _busy ? null : _resolveAll,
                    ),
                    // Honest state (80): after a proven failure
                    // this is Retry (fresh resolve + mini), not
                    // an unchanged Play Now pretending the last
                    // attempt never happened. While checking or
                    // playable it stays Play Now (fast start).
                    FilledButton.icon(
                      onPressed: _detailFailed
                          ? () {
                              _resolveAll();
                              _playNow();
                            }
                          : _playNow,
                      icon: Icon(_detailFailed
                          ? Icons.refresh
                          : Icons.play_arrow),
                      label: Text(
                          tr(_detailFailed ? 'Retry' : 'Play Now')),
                    ),
                  ],
                ),
                if (_busy) const LinearProgressIndicator(),
                if (_detailFailed || _note.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                        _detailFailed
                            ? tr(item.site == 'hqporner' &&
                                    hqpornerDeadKnown(item.url)
                                ? 'This video was removed from HQPorner'
                                : _western || _verify.isEmpty
                                    ? 'Stream not found — tap Retry'
                                    : 'Stream not found — tap Retry / Verify')
                            : _note,
                        style: const TextStyle(fontSize: 12)),
                  ),
                const SizedBox(height: 10),
                // Every Where site stays visible with its real
                // state (55/80/82): Checking spinner, yellow
                // Found (usable, unproven), green Verified
                // (stream-proven only), red Failed. The old row
                // printed Found unconditionally and hid dead
                // sites, so Stream not found sat above Found.
                for (final JavSource s in _whereSources) ...<Widget>[
                  Builder(builder: (BuildContext context) {
                    // Quality/duration/host, never the raw URL
                    // truncated mid-path (Part6/83).
                    int bestQ = 0;
                    for (final AdultServer x in _servers) {
                      if (x.site == s.site && x.quality > bestQ) {
                        bestQ = x.quality;
                      }
                    }
                    final String host =
                        Uri.tryParse(s.url)?.host ?? '';
                    final int status = _whereStatus(s);
                    final String sub = <String>[
                      if (bestQ > 0) '${bestQ}p',
                      if (_durationFor(item) > 0)
                        _fmtDuration(_durationFor(item)),
                      if (host.isNotEmpty) host,
                    ].join(' · ');
                    return Glass(
                    radius: 18,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 10),
                    onTap: () {
                      if (AdultGate.open && s.url.startsWith('http')) {
                        browse(s.url, returnToCaller: true);
                      }
                    },
                    child: Row(
                      children: <Widget>[
                        _siteIcon(s.url, s.name),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Row(
                                children: <Widget>[
                                  if (_provenJav && s.uncensored) ...<Widget>[
                                    const UBadge(),
                                    const SizedBox(width: 6),
                                  ],
                                  Expanded(
                                    child: Text(s.name,
                                        style: const TextStyle(
                                            fontWeight: FontWeight.w700)),
                                  ),
                                ],
                              ),
                              if (sub.isNotEmpty)
                                Text(sub,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                        fontSize: 12,
                                        color: c.onSurfaceVariant)),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        ServerDot(status: status),
                        const SizedBox(width: 6),
                        Text(
                            tr(status == 2
                                ? 'Verified'
                                : status == 1
                                    ? 'Found'
                                    : status < 0
                                        ? 'Checking'
                                        : 'Failed'),
                            style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: status == 0
                                    ? const Color(0xFFE5484D)
                                    : null)),
                        const SizedBox(width: 4),
                        const Icon(Icons.open_in_browser, size: 18),
                      ],
                    ),
                    );
                  }),
                  const SizedBox(height: 8),
                ],
                if (!_western)
                  _verifyChips(
                      _verify
                          .where((AdultSite v) => v.id != 'hqporner' && v.id != 'javmost' && v.id != 'porntrex')
                          .toList(),
                      _verifyOpened,
                      _detailQuery,
                      _liveMerge),
                const SizedBox(height: 16),
                if (actress.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 18),
                  Text(tr('Performers'),
                      style: const TextStyle(
                          fontSize: 16, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 10),
                  SizedBox(
                    height: 112 * fontGrow(context),
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      children: <Widget>[
                        GestureDetector(
                          onTap: () =>
                              push(ActressProfileScreen(
                                name: actress, javTheme: true)),
                          child: SizedBox(
                            width: 84,
                            child: Column(
                              children: <Widget>[
                                CircleAvatar(
                                  radius: 34,
                                  backgroundColor:
                                      c.surfaceContainerHighest,
                                  child: Text(
                                      actress[0].toUpperCase(),
                                      style: const TextStyle(
                                          fontSize: 26,
                                          fontWeight: FontWeight.w800)),
                                ),
                                const SizedBox(height: 6),
                                Text(actress,
                                    maxLines: 2,
                                    textAlign: TextAlign.center,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600)),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

}

// ------------------------------------------------- studios / actresses

/// JAV Studios See All: old 996 studios, 647 exact logos, search.
/// Tap = that studio's videos (catalogue + live JAV search).
class JavStudiosScreen extends StatefulWidget {
  const JavStudiosScreen({super.key});
  @override
  State<JavStudiosScreen> createState() => _JavStudiosState();
}

class _JavStudiosState extends State<JavStudiosScreen> with _GateLoad {
  String _q = '';
  @override
  void initState() {
    super.initState();
    gateLoad(() {
      JavCatalogue.instance.loadLogos().then((_) {
        if (mounted) setState(() {});
      });
      JavCatalogue.instance.load().then((_) {
        if (mounted) setState(() {});
      });
    });
  }

  @override
  Widget build(BuildContext context) => _gateGuard(() {
        final JavCatalogue cat = JavCatalogue.instance;
        final String ql = _q.toLowerCase();
        final List<String> list = cat.javStudios
            .where((String e) => ql.isEmpty || e.toLowerCase().contains(ql))
            .toList();
        return Scaffold(
          appBar: AppBar(title: Text('Studios (${cat.javStudios.length})')),
          body: Column(children: <Widget>[
            Padding(
              padding: const EdgeInsets.all(12),
              child: TextField(
                decoration: const InputDecoration(
                  hintText: 'Search studios…',
                  prefixIcon: Icon(Icons.search),
                  border: OutlineInputBorder(),
                ),
                onChanged: (String v) => setState(() => _q = v),
              ),
            ),
            Expanded(
              child: list.isEmpty
                  ? Center(
                      child: Text(!cat.logosReady
                          ? 'Studio logos loading…'
                          : 'Studio not found: "${_q.trim()}"'))
                  : GridView.builder(
                      padding: const EdgeInsets.all(10),
                      gridDelegate:
                          SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: gridCols(context, target: 115),
                        crossAxisSpacing: 10,
                        mainAxisSpacing: 10,
                        childAspectRatio: 0.92,
                      ),
                      itemCount: list.length,
                      itemBuilder: (BuildContext c, int i) => InkWell(
                        onTap: () => pushOnce(
                            context,
                            opaqueRoute<void>((_) =>
                                    JavStudioVideosScreen(name: list[i]))),
                        // Logo fills the cell, no name duplicated
                        // below it (93, same as the hub row).
                        child: _JavStudioLogoTile(
                            key: ValueKey<String>(list[i]),
                            name: list[i]),
                      ),
                    ),
            ),
          ]),
        );
      });
}

class _JavStudioLogoTile extends StatelessWidget {
  const _JavStudioLogoTile({super.key, required this.name});
  final String name;
  @override
  Widget build(BuildContext context) {
    final JavCatalogue cat = JavCatalogue.instance;
    final String url = cat.javStudioLogoFor(name);
    final String bgHex = cat.javStudioLogoBg[name] ?? '';
    Color bg = const Color(0xFFF2F2EE);
    if (bgHex.startsWith('#') && bgHex.length == 7) {
      final int? n = int.tryParse(bgHex.substring(1), radix: 16);
      if (n != null) bg = Color(0xFF000000 | n);
    }
    Widget letter(Color ink) => Padding(
        padding: const EdgeInsets.all(8),
        child: Center(
            child: FittedBox(
                fit: BoxFit.scaleDown,
                child: SizedBox(
                    width: 96,
                    child: Text(name,
                        maxLines: 3,
                        textAlign: TextAlign.center,
                        softWrap: true,
                        style: TextStyle(
                            color: ink,
                            fontSize: 15,
                            height: 1.15,
                            fontWeight: FontWeight.w900))))));
    if (url.isEmpty) {
      return Container(
        width: double.infinity,
        height: double.infinity,
        decoration: BoxDecoration(
            color: bg, borderRadius: BorderRadius.circular(20)),
        child: letter(_letterInk(bg)),
      );
    }
    return _exactLogoImage(url, letter, bg: bg);
  }
}

/// One JAV studio's videos: catalogue title match + live JAV search.
class JavStudioVideosScreen extends StatefulWidget {
  const JavStudioVideosScreen({super.key, required this.name});
  final String name;
  @override
  State<JavStudioVideosScreen> createState() => _JavStudioVideosState();
}

class _JavStudioVideosState extends State<JavStudioVideosScreen>
    with _GateLoad {
  List<JavItem> _items = <JavItem>[];
  bool _busy = true;
  @override
  void initState() {
    super.initState();
    gateLoad(_load);
  }

  Future<void> _load() async {
    await JavCatalogue.instance.load();
    final List<JavItem> cat =
        JavCatalogue.instance.search(widget.name, limit: 120);
    if (mounted) {
      setState(() {
        _items = cat;
        _busy = false;
      });
    }
    try {
      final List<LiveSiteResult> r = await liveSearchJav(widget.name,
          enabled: AdultGate.enabledSiteIds);
      final Set<String> seen =
          _items.map((JavItem e) => e.code).toSet();
      final List<JavItem> extra = <JavItem>[
        for (final LiveSiteResult x in r)
          for (final JavItem it in x.items)
            if (seen.add(it.code)) it,
      ];
      if (mounted && extra.isNotEmpty) {
        setState(() => _items = <JavItem>[..._items, ...extra]);
      }
    } catch (e) {
      if (kDebugMode) debugPrint('jav studio live failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) => _gateGuard(() => Scaffold(
        appBar: AppBar(title: Text(widget.name)),
        body: _busy
            ? const Center(child: CircularProgressIndicator())
            : _items.isEmpty
                ? const Center(child: Text('No videos found'))
                : _grid(context, _items, wide: true),
      ));
}

/// Progressive studio-search list in rule order
/// (FullPorn > xMovies > others) from the per-site batches
/// landed so far, deduped by url. The final studioSearch return
/// replaces it with the same set globally matched-first.
List<JavItem> _studioProgressive(
    Map<String, List<JavItem>> bySite) {
  final Set<String> seen = <String>{};
  return <JavItem>[
    for (final String id in studioSearchOrder)
      for (final JavItem it in bySite[id] ?? const <JavItem>[])
        if (seen.add(it.url)) it,
  ];
}

class StudiosScreen extends StatefulWidget {
  const StudiosScreen({super.key});
  @override
  State<StudiosScreen> createState() => _StudiosState();
}

class _StudiosState extends State<StudiosScreen> with _GateLoad {
  final TextEditingController _box = TextEditingController();
  // Separate positions: results grid and logo grid must not
  // inherit each other's offset; both survive back/re-enter.
  final _RestoreScroll _scroll = _RestoreScroll('studios:results');
  final _RestoreScroll _logoScroll = _RestoreScroll('studios:logos');
  String _q = '';
  bool _searched = false;
  List<List<String>>? _studiosCache;
  String _studiosKey = '';
  List<JavItem> _western = <JavItem>[];
  bool _busy = false;
  int _searchGen = 0;
  int _page = 1;
  bool _moreBusy = false;
  bool _moreEnd = false;
  int _moreFails = 0;
  final AdultSearchFilter _filter = AdultSearchFilter();
  bool _savedOnly = false;
  List<JavItem> get _shown {
    List<JavItem> out = adultFilterApply(_western, _filter, ignoreTrailer: true);
    if (_savedOnly) {
      out = <JavItem>[
        for (final JavItem i in out)
          if (javSaved.has(i.url) ||
              (i.code.isNotEmpty && javSaved.has(i.code)))
            i,
      ];
    }
    return out;
  }

  @override
  void initState() {
    super.initState();
    _scroll.controller.addListener(_maybeMore);
    _filter.load().then((_) { if (mounted) setState(() {}); });
    javSaved.load();
    gateLoad(() {
      JavCatalogue.instance.loadLogos().then((_) {
        if (mounted) setState(() {});
      });
      JavCatalogue.instance.load().then((_) {
        if (mounted) setState(() {});
      });
    });
  }

  /// Infinite scroll (62): next studio page prefetches ~9 rows
  /// before the end / on a short page, no Load more tap.
  void _maybeMore() {
    if (_busy || _moreBusy || _moreEnd || _western.isEmpty) return;
    if (_scroll.atBottom) _moreStudio();
  }


  Future<void> _studioSearch() async {
    final String q = _q.trim();
    if (q.isEmpty || !AdultGate.open) return;
    final int gen = ++_searchGen;
    setState(() {
      _busy = true;
      _moreBusy = false;
      _searched = false;
      _page = 1;
      _moreEnd = false;
      _moreFails = 0;
      _western = <JavItem>[];
    });
    _scroll.jumpTop();
    try {
      // Rule: adult-tag sites only, FullPorn > xMovies > others, no JAV.
      // Progressive (Part2/61): cards paint as each site lands
      // instead of after the slowest of 6; thumbnails start
      // with the first site, not all at once at the end.
      final Map<String, List<JavItem>> bySite =
          <String, List<JavItem>>{};
      final List<JavItem> r = await studioSearch(q,
          enabled: AdultGate.enabledSiteIds,
          onItems: (String siteId, List<JavItem> items) {
        if (!mounted || gen != _searchGen) return;
        bySite[siteId] = <JavItem>[
          ...?bySite[siteId],
          ...items,
        ];
        setState(() => _western = _studioProgressive(bySite));
      });
      if (!mounted || gen != _searchGen) return;
      setState(() {
        _western = r;
        _searched = true;
      });
    } catch (e) {
      if (kDebugMode) debugPrint('studio search failed: $e');
    } finally {
      if (mounted && gen == _searchGen) setState(() => _busy = false);
    }
  }

  Future<void> _moreStudio() async {
    final String q = _q.trim();
    if (q.isEmpty || _busy || _moreBusy || _moreEnd || !AdultGate.open) {
      return;
    }
    final int gen = _searchGen;
    setState(() => _moreBusy = true);
    final int before = _western.length;
    try {
      // Progressive like page 1 (62 batch late / mixed sources):
      // append each site's deduped cards as it lands; already
      // visible cards never reshuffle, final list only fills gaps.
      final List<JavItem> r = await studioSearch(q,
          enabled: AdultGate.enabledSiteIds,
          page: _page + 1,
          onItems: (String siteId, List<JavItem> items) {
        if (!mounted || gen != _searchGen) return;
        final Set<String> seen = _western.map((JavItem e) => e.url).toSet();
        final List<JavItem> add =
            items.where((JavItem e) => seen.add(e.url)).toList();
        if (add.isNotEmpty) {
          _learnDurations(add);
          setState(() => _western = <JavItem>[..._western, ...add]);
        }
      });
      if (!mounted || gen != _searchGen) return;
      final Set<String> seen = _western.map((JavItem e) => e.url).toSet();
      final List<JavItem> fresh =
          r.where((JavItem e) => seen.add(e.url)).toList();
      setState(() {
        _western = <JavItem>[..._western, ...fresh];
        if (_western.length > before) {
          _moreFails = 0;
          _page++;
        } else if (r.isEmpty) {
          if (++_moreFails >= 3) _moreEnd = true;
        } else {
          _page++;
          if (++_moreFails >= 2) _moreEnd = true;
        }
      });
    } catch (e) {
      if (kDebugMode) debugPrint('studio more failed: $e');
      if (mounted && gen == _searchGen && ++_moreFails >= 3) {
        setState(() => _moreEnd = true);
      }
    } finally {
      if (mounted) setState(() => _moreBusy = false);
    }
  }

  @override
  void dispose() {
    _scroll.controller.removeListener(_maybeMore);
    _scroll.dispose();
    _logoScroll.dispose();
    _box.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    final JavCatalogue cat = JavCatalogue.instance;
    // Exact old ST_LIST (703) + ST_LOGOS (513 exact, +indian merge) from indian-logos.js;
    // Indian platform logos merge in like the old app. Letter
    // placeholder only when no exact collected logo is known.
    final String sKey =
        '$_q|${identityHashCode(cat.studioList)}|${cat.studioList.length}';
    if (_studiosKey != sKey || _studiosCache == null) {
      _studiosKey = sKey;
      final String ql = _q.toLowerCase();
      _studiosCache = cat.studioList
          .where((List<String> e) =>
              ql.isEmpty || e[0].toLowerCase().contains(ql))
          .toList();
    }
    final List<List<String>> studios = _studiosCache!;
    return Scaffold(
      appBar: AppBar(title: Text('Studios (${cat.studioList.length})')),
      body: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: _box,
              decoration: InputDecoration(
                hintText: 'Studio search (FullPorn, xMovies…)',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      if (_q.isNotEmpty)
                        IconButton(
                          tooltip: 'Clear',
                          icon: const Icon(Icons.close),
                          onPressed: () {
                            _box.clear();
                            setState(() {
                              _q = '';
                              _searchGen++;
                              _busy = false;
                              _searched = false;
                              _western = <JavItem>[];
                            });
                          },
                        ),
                      IconButton(
                          icon: const Icon(Icons.travel_explore),
                          onPressed: _studioSearch),
                    ]),
                border: const OutlineInputBorder(),
              ),
              onChanged: (String v) => setState(() {
                _q = v;
                _searchGen++;
                _busy = false;
                _searched = false;
                _western = <JavItem>[];
              }),
              onSubmitted: (_) => _studioSearch(),
            ),
          ),
          if (_q.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: AdultFilterBar(
                showTrailer: false,
                filter: _filter,
                savedOnly: _savedOnly,
                onChanged: (bool trailerChanged) {
                  setState(() {});
                  if (trailerChanged) _studioSearch();
                },
                onSavedOnly: (bool v) =>
                    setState(() => _savedOnly = v),
                onCategory: () async {
                  final String? name =
                      await adultCategorySheet(context);
                  if (name == null || !mounted) return;
                  pushOnce(
                      context,
                      opaqueRoute<void>(
                          (_) => _AdultCategoryScreen(name: name)));
                },
              ),
            ),
          if (_busy) const LinearProgressIndicator(),
          if (_shown.isNotEmpty)
            Expanded(
                child: _grid(context, _shown,
                    wide: true,
                    bottomPad: true,
                    controller: _scroll.controller,
                    loadingMore: _moreBusy))
          else if (_searched &&
              !_busy &&
              _western.isNotEmpty &&
              !_moreEnd)
            // Filtered-empty: scrollable surface on the results
            // controller so bottom-scroll can fetch page 2+
            // (logo grid / Center left pagination dead).
            Expanded(
                child: ListView(
              controller: _scroll.controller,
              physics: const AlwaysScrollableScrollPhysics(),
              children: <Widget>[
                const Padding(
                    padding: EdgeInsets.only(top: 24),
                    child: Center(
                        child: Text(
                            'Nothing matches the filter — widen the duration'))),
                SizedBox(
                    height: MediaQuery.sizeOf(context).height * 1.2),
              ],
            ))
          else if (_searched && !_busy && studios.isEmpty)
            Expanded(
                child: Center(
                    child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text('No videos found for "${_q.trim()}" yet',
                  textAlign: TextAlign.center),
            )))
          else if (_busy)
            const Expanded(
                child: Center(
                    child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                      CircularProgressIndicator(),
                      SizedBox(height: 12),
                      Text('Checking…'),
                    ])))
          else if (studios.isEmpty)
            Expanded(
                child: Center(
                    child: Text(!cat.logosReady && _q.trim().isEmpty
                        ? 'Studio logos loading…'
                        : _searched || _q.trim().isNotEmpty
                            ? tr('Studio not found') + ': "${_q.trim()}"'
                            : cat.loaded
                                ? 'Studio logos unavailable'
                                : 'Studio logos loading…')))
          else
            Expanded(
              child: GridView.builder(
                controller: _logoScroll.controller,
                padding: const EdgeInsets.all(10),
                gridDelegate:
                    SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: gridCols(context, target: 115),
                  crossAxisSpacing: 10,
                  mainAxisSpacing: 10,
                  childAspectRatio: 0.92,
                ),
                itemCount: studios.length,
                itemBuilder: (BuildContext context, int i) {
                  final String name = studios[i][0];
                  final String domain = studios[i][1];
                  return InkWell(
                    onTap: () => pushOnce(
                        context,
                        opaqueRoute<void>((_) =>
                                _PlatformSearchScreen(name: name))),
                    child: Column(
                      children: <Widget>[
                        Expanded(
                            child: _StudioLogo(
                                key: ValueKey<String>(name),
                                name: name,
                                domain: domain)),
                        const SizedBox(height: 5),
                        Text(name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 11, fontWeight: FontWeight.w700)),
                      ],
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

/// Collected contrast/scale overrides (western-logo-poster-fix
/// 2026-12-20 ST_LOGO_FIX) that the Flutter port dropped: white-part
/// logos need a dark card, tiny wide logos need small padding.
/// name -> card bg hex; pad set = small-padding names.
const Map<String, String> _stLogoFixBg = <String, String>{
  'TheArtemixxx': '#111111', 'TeenSexMania': '#111111',
  'BangVan': '#111111', 'SexWithMuslims': '#111111',
  'MomsTight': '#111111', 'StrapLez': '#F2F2EE',
  'BrattySis': '#111111', 'LadyLyne': '#111111',
  'Milflicious': '#111111', 'Strippers4K': '#111111',
};
const Set<String> _stLogoFixPad = <String>{
  'SheSeducedMe', 'MilfAF', 'MyMilfz', 'MongerInAsia',
  'GangbangCreampie', 'DatingMyStepson', 'DivineBitches',
  'SexAndSubmission', 'RiggsFilms', 'SofieMarieXXX', 'MomDrips',
  'HerLimit', 'BadDaddyPOV', 'BaddiesOnlyPOV', 'Swallowed',
  'ATKGirlfriends', 'JapanHDV', 'MrLuckyPOV',
};

/// Old stBox(): exact collected logo on its bg/ink, else letter
/// placeholder. Never a poster/photo/favicon as logo: the favicon
/// chain seated generic/wrong marks for every studio without an
/// exact logo (and for every SVG exact logo Image could not decode).
class _StudioLogo extends StatelessWidget {
  const _StudioLogo(
      {super.key,
      required this.name,
      required this.domain,
      this.priority = false});
  final String name;
  final String domain;
  final bool priority;

  Color? _hex(String v) {
    final String h = v.replaceAll('#', '');
    if (h.length != 6) return null;
    final int? n = int.tryParse(h, radix: 16);
    return n == null ? null : Color(0xFF000000 | n);
  }

  @override
  Widget build(BuildContext context) {
    final JavCatalogue cat = JavCatalogue.instance;
    final Map<String, String>? logo = cat.studioLogoFor(name);
    final String indian = cat.indianLogoFor(name);
    final String url = logo?['u'] ?? '';
    Color bg = const Color(0xFFF2F2EE);
    if (logo != null) {
      final String b = logo['bg'] ?? 'transparent';
      bg = b == 'transparent'
          ? (logo['ink'] == 'light'
              ? const Color(0xFF111111)
              : const Color(0xFFF2F2EE))
          : (_hex(b) ?? bg);
    }
    final String? fixBg = _stLogoFixBg[name];
    if (fixBg != null) bg = _hex(fixBg) ?? bg;
    Widget letter(Color ink) => Center(
          child: Text(name.isEmpty ? '?' : name[0].toUpperCase(),
              style: TextStyle(
                  fontSize: 30, fontWeight: FontWeight.w900, color: ink)),
        );
    // Exact collected logo first (SVG included), then the exact
    // collected Indian-platform logo, else letter placeholder.
    final String ref = domain.contains('.')
        ? 'https://${domain.replaceAll(RegExp(r'^https?://'), '').split('/').first}/'
        : '';
    final double pad = _stLogoFixPad.contains(name) ? 0 : 2;
    if (url.isNotEmpty) {
      return _exactLogoImage(url, letter,
          bg: bg, padding: pad, priority: priority, referer: ref);
    }
    if (indian.isNotEmpty) {
      return _exactLogoImage(indian, letter,
          bg: bg, padding: pad, priority: priority, referer: ref);
    }
    return Container(
      width: double.infinity,
      height: double.infinity,
      decoration:
          BoxDecoration(color: bg, borderRadius: BorderRadius.circular(20)),
      child: letter(_letterInk(bg)),
    );
  }
}

class StudioVideosScreen extends StatelessWidget {
  const StudioVideosScreen({super.key, required this.prefix});
  final String prefix;
  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    final List<JavItem> items =
        JavCatalogue.instance.byPrefix(prefix, limit: 300);
    return Scaffold(
      appBar: AppBar(title: Text(prefix)),
      body: items.isEmpty
          ? const Center(child: Text('No catalogue videos'))
          : _grid(context, items, wide: true),
    );
  }
}

/// Stars page. [javOnly] = the JAV hub's Actresses page: JAV
/// actresses only (no Western / Web Series chips or rows), JAV
/// purple/pink theme, pink-ring circles, 3-column grid — exactly
/// the old app. The generic Stars page (Adult hub tile) is the
/// default and stays as it was.
class ActressesScreen extends StatefulWidget {
  const ActressesScreen({super.key, this.javOnly = false});
  final bool javOnly;
  @override
  State<ActressesScreen> createState() => _ActressesState();
}

/// Sort keys (lower name, source count, video count), built once per
/// star: building them inside every comparison stalled the page open.
final Expando<(String, int, num)> _starSortKeys =
    Expando<(String, int, num)>('starSort');

(String, int, num) _starKey(StarItem st) => _starSortKeys[st] ??= (
      st.name.toLowerCase(),
      st.raw['s'] is List ? (st.raw['s'] as List<dynamic>).length : 0,
      num.tryParse('${st.raw['v'] ?? 0}') ?? 0,
    );

final Expando<Map<String, List<StarItem>>> _sortedStars =
    Expando<Map<String, List<StarItem>>>('sortedStars');
final Expando<String> _starText = Expando<String>('starText');

List<StarItem> _sortStars(List<StarItem> all, String sort) {
  // Worker order is newest-last in the old feed; reversed.
  if (sort == 'new') return all.reversed.toList();
  final List<StarItem> list = all.toList();
  switch (sort) {
    case 'az':
      list.sort((StarItem a, StarItem b) =>
          _starKey(a).$1.compareTo(_starKey(b).$1));
    case 'za':
      list.sort((StarItem a, StarItem b) =>
          _starKey(b).$1.compareTo(_starKey(a).$1));
    default: // pop: sources, then videos, then name
      list.sort((StarItem a, StarItem b) {
        final (String, int, num) x = _starKey(a);
        final (String, int, num) y = _starKey(b);
        if (y.$2 != x.$2) return y.$2 - x.$2;
        if (y.$3 != x.$3) return y.$3.compareTo(x.$3);
        return x.$1.compareTo(y.$1);
      });
  }
  return list;
}

class _ActressesState extends State<ActressesScreen> with _GateLoad {
  List<StarItem> _stars = <StarItem>[];
  bool _busy = true;
  String _cat = 'all'; // all | ws | we | jv | saved (old STAR_CATS + saved)
  bool get _jav => widget.javOnly;
  String _q = '';
  String _sort = 'pop'; // pop | new | az | za (old STX.sort)
  final Map<String, String> _filters = <String, String>{};
  List<StarItem>? _shownCache;
  String _shownKey = '';
  final TextEditingController _searchCtl = TextEditingController();

  @override
  void initState() {
    super.initState();
    if (_jav) _cat = 'jv';
    actressSaved.load();
    actressSaved.ids.addListener(_marksChanged);
    gateLoad(_loadStars);
  }

  /// Worker /stars only (50,277). No catalogue-title fallback:
  /// deriving "actresses" from JAV title tails invented fake
  /// names (Absolute Obedience…) — 2,265 of them filled this
  /// grid when the feed download was truncated at 6 MB. A failed
  /// feed now shows loading/retry, never a fake list.
  void _loadStars() {
    if (mounted && !_busy) setState(() => _busy = true);
    fetchStars().then((List<StarItem> r) {
      if (!mounted) return;
      setState(() {
        _stars = r;
        _busy = false;
      });
    }).catchError((Object e) {
      if (kDebugMode) debugPrint('stars load failed: $e');
      if (mounted) setState(() => _busy = false);
    });
  }

  void _marksChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    actressSaved.ids.removeListener(_marksChanged);
    _searchCtl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    // Cached: filtering + lowercasing every star name ran per build
    // (each keystroke, each save-mark toggle).
    final String shownKey =
        '${identityHashCode(_stars)}|${_stars.length}|$_cat|$_q|$_sort|'
        '${_filters.entries.map((MapEntry<String, String> e) => '${e.key}=${e.value}').join(',')}|'
        '${identityHashCode(actressSaved.ids.value)}';
    if (_shownKey != shownKey || _shownCache == null) {
      _shownKey = shownKey;
      final int t0 = slowClockUs();
      // Sorted once per loaded list and order; typing and filters
      // then only pick from it, which keeps the same order.
      final List<StarItem> base =
          (_sortedStars[_stars] ??= <String, List<StarItem>>{})[_sort] ??=
              _sortStars(_stars, _sort);
      final List<StarItem> list = base
          .where((StarItem st) =>
              (!_jav || st.cat == 'jv') &&
              (_cat == 'all' ||
                  st.cat == _cat ||
                  (_cat == 'saved' && actressSaved.has(st.name))) &&
              (_q.isEmpty ||
                  (_starText[st] ??=
                          '${st.name}\n${st.aliases.join('\n')}'.toLowerCase())
                      .contains(_q)) &&
              _filters.entries.every((MapEntry<String, String> e) =>
                  _starField(st, e.key) == e.value))
          .toList();
      noteSlow('stars filter+sort', t0);
      _shownCache = list;
    }
    final List<StarItem> shown = _shownCache!;
    // Title/search/chips/count scroll away with the grid
    // (sliver header) instead of blocking the view fixed.
    final Widget scroll = CustomScrollView(
          slivers: <Widget>[
            SliverToBoxAdapter(
              child: Column(
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      if (_jav)
                        Padding(
                          padding: const EdgeInsets.only(left: 10),
                          child: InkWell(
                            onTap: () =>
                                Navigator.of(context).maybePop(),
                            customBorder: const CircleBorder(),
                            child: Container(
                              width: 34,
                              height: 34,
                              decoration: const BoxDecoration(
                                color: Color(0xFFFF2FB3),
                                shape: BoxShape.circle,
                              ),
                              child: const Icon(Icons.chevron_left,
                                  color: Colors.white, size: 20),
                            ),
                          ),
                        )
                      else
                        IconButton(
                          tooltip: 'Back',
                          icon: const Icon(Icons.arrow_back),
                          onPressed: () =>
                              Navigator.of(context).maybePop(),
                        ),
                      if (_jav) ...<Widget>[
                        const SizedBox(width: 10),
                        Container(
                            width: 4,
                            height: 20,
                            color: const Color(0xFFFF2FB3)),
                        const SizedBox(width: 8),
                      ],
                      Text(_jav ? tr('Actresses') : 'Stars',
                          style: const TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w800)),
                    ],
                  ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: TextField(
                    controller: _searchCtl,
                    style: _jav
                        ? const TextStyle(color: Colors.white)
                        : null,
                    decoration: InputDecoration(
                      hintText:
                          _jav ? tr('Search actresses') : 'Search stars',
                      hintStyle: _jav
                          ? const TextStyle(color: Colors.white54)
                          : null,
                      filled: _jav,
                      fillColor:
                          _jav ? const Color(0x8C280A32) : null,
                      prefixIcon: _jav
                          ? const Icon(Icons.search,
                              color: Colors.white70)
                          : null,
                      border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(24),
                          borderSide: _jav
                              ? const BorderSide(
                                  color: Color(0x59FF50C8))
                              : const BorderSide()),
                      enabledBorder: _jav
                          ? OutlineInputBorder(
                              borderRadius: BorderRadius.circular(24),
                              borderSide: const BorderSide(
                                  color: Color(0x59FF50C8)))
                          : null,
                      focusedBorder: _jav
                          ? OutlineInputBorder(
                              borderRadius: BorderRadius.circular(24),
                              borderSide: const BorderSide(
                                  color: Color(0xFFFF2FB3)))
                          : null,
                      isDense: true,
                    ),
                    onChanged: (String v) =>
                        setState(() => _q = v.trim().toLowerCase()),
                  ),
                ),
                const SizedBox(width: 8),
                Stack(
                  children: <Widget>[
                    IconButton(
                      tooltip: 'Filters',
                      icon: const Icon(Icons.tune),
                      onPressed: _openFilters,
                    ),
                    if (_filters.isNotEmpty)
                      Positioned(
                        right: 2,
                        top: 2,
                        child: CircleAvatar(
                          radius: 9,
                          child: Text('${_filters.length}',
                              style: const TextStyle(fontSize: 10)),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
          SizedBox(
            height: 42 * fontGrow(context),
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              children: (_jav
                      ? const <List<String>>[
                          <String>['jv', 'JAV'],
                          <String>['saved', 'Saved'],
                        ]
                      : const <List<String>>[
                          <String>['all', 'All'],
                          <String>['ws', 'Web Series'],
                          <String>['we', 'Western'],
                          <String>['jv', 'JAV'],
                          <String>['saved', 'Saved'],
                        ])
                  .map((List<String> c) {
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(c[1]),
                    selected: _cat == c[0],
                    selectedColor:
                        _jav ? const Color(0xFFFF2FB3) : null,
                    backgroundColor:
                        _jav ? const Color(0xFF2A0A2E) : null,
                    labelStyle: _jav
                        ? TextStyle(
                            color: _cat == c[0]
                                ? Colors.white
                                : Colors.white70)
                        : null,
                    side: _jav
                        ? const BorderSide(color: Color(0x59FF50C8))
                        : null,
                    onSelected: (_) => setState(() => _cat = c[0]),
                  ),
                );
              }).toList(),
            ),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 2, 14, 4),
              child: Text(
                  _busy && _stars.isEmpty
                      ? (_jav ? 'Loading actresses…' : 'Loading stars…')
                      : '${shown.length} Stars',
                  style: const TextStyle(fontSize: 11)),
            ),
          ),
          if (_busy)
            LinearProgressIndicator(
                color: _jav ? const Color(0xFFFF2FB3) : null),
                ],
              ),
            ),
            if (shown.isNotEmpty)
              SliverPadding(
                padding: const EdgeInsets.all(10),
                sliver: SliverGrid.builder(
                    gridDelegate:
                        SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount:
                          _jav ? 3 : gridCols(context, target: 115),
                      crossAxisSpacing: 10,
                      mainAxisSpacing: 10,
                      childAspectRatio: 0.82,
                    ),
                    itemCount: shown.length,
                    itemBuilder: (BuildContext context, int i) {
                      final StarItem st = shown[i];
                      return InkWell(
                        onTap: () => pushOnce(
                            context,
                            opaqueRoute<void>((_) => ActressProfileScreen(
                                    name: st.name,
                                    star: st,
                                    javTheme: _jav))),
                        child: Column(
                          children: <Widget>[
                            Expanded(
                              child: AspectRatio(
                                aspectRatio: 1,
                                child: _jav
                                    ? Container(
                                        decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          border: Border.all(
                                              color:
                                                  const Color(0xFFFF2FB3),
                                              width: 2),
                                        ),
                                        child: ClipOval(
                                            child: _starPhoto(st)),
                                      )
                                    : ClipOval(child: _starPhoto(st)),
                              ),
                            ),
                            const SizedBox(height: 5),
                            Text(st.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600)),
                          ],
                        ),
                      );
                    },
                ),
              )
            else
              SliverFillRemaining(
                hasScrollBody: false,
                child: _busy
                    ? const Center(child: CircularProgressIndicator())
                    : _starsEmpty(context),
              ),
          ],
        );
    if (!_jav) {
      return Scaffold(body: SafeArea(child: scroll));
    }
    // JAV theme: dark purple gradient + white text, like the hub.
    return Scaffold(
      backgroundColor: const Color(0xFF1A0A20),
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[
              Color(0xFF2A0A2E),
              Color(0xFF1A0A20),
              OnairGlass.deepBase,
            ],
          ),
        ),
        child: SafeArea(
          child: DefaultTextStyle.merge(
            style: const TextStyle(color: Color(0xFFF4EEFA)),
            child: IconTheme.merge(
              data: const IconThemeData(color: Colors.white),
              child: scroll,
            ),
          ),
        ),
      ),
    );
  }


  /// Old SR_G field values (srPrep derivations included).
  static String _starField(StarItem st, String key) {
    final Map<String, dynamic> r = st.raw;
    switch (key) {
      case 'k':
        return '${r['k'] ?? 'Other'}';
      case 'u':
        final String u = '${r['u'] ?? ''}';
        return RegExp(r'^[A-Z]{1,3}$').hasMatch(u) ? u : '';
      case 'bs':
        const List<String> ord = <String>[
          'AA', 'A', 'B', 'C', 'D', 'DD', 'DDD', 'E', 'F', 'FF', 'G',
          'GG', 'H', 'HH', 'HHH', 'I', 'J', 'JJ', 'K', 'KK', 'L'
        ];
        final int t = ord.indexOf('${r['u'] ?? ''}');
        return t < 0
            ? ''
            : t <= 2
                ? 'Small'
                : t <= 4
                    ? 'Medium'
                    : t <= 8
                        ? 'Big'
                        : 'Very big';
      case 'as':
        final List<num> a = '${r['m'] ?? ''}'
            .split('-')
            .map((String e) => num.tryParse(e) ?? 0)
            .toList();
        final num n =
            a.length == 3 && a.every((num e) => e >= 40 && e <= 200)
                ? a[2]
                : 0;
        return n == 0
            ? ''
            : n < 90
                ? 'Small'
                : n < 100
                    ? 'Medium'
                    : n < 110
                        ? 'Big'
                        : 'Very big';
      case 'bt':
        const Map<String, String> map = <String, String>{
          'Slim': 'Slim', 'Athletic': 'Athletic', 'Average': 'Average',
          'Curvy': 'Curvy', 'Stocky': 'Chubby', 'Large': 'Chubby',
          'Chubby': 'Chubby', 'BBW': 'Chubby',
        };
        String bt = map['${r['bt'] ?? ''}'] ?? '';
        final num t = num.tryParse('${r['t'] ?? 0}') ?? 0;
        final num w = num.tryParse('${r['w'] ?? 0}') ?? 0;
        if (bt.isEmpty && t >= 120 && t <= 220 && w >= 30 && w <= 200) {
          final double bmi = w / ((t / 100) * (t / 100));
          bt = bmi < 18.5
              ? 'Slim'
              : bmi < 23.5
                  ? 'Average'
                  : bmi < 27
                      ? 'Curvy'
                      : 'Chubby';
        }
        return bt;
      case 'h':
        return '${r['h'] ?? ''}';
      case 'e':
        return '${r['e'] ?? ''}';
      case 'r':
        return '${r['r'] ?? ''}';
      case 'ag':
        final int age = _starAge(st);
        return age < 18
            ? ''
            : age <= 25
                ? '18–25'
                : age <= 35
                    ? '26–35'
                    : age <= 45
                        ? '36–45'
                        : age <= 90
                            ? '46+'
                            : '';
      case 'ht':
        final num t = num.tryParse('${r['t'] ?? 0}') ?? 0;
        return t >= 120 && t <= 220
            ? t < 160
                ? 'Under 5 ft 3 in'
                : t <= 170
                    ? '5 ft 3 in – 5 ft 7 in'
                    : 'Over 5 ft 7 in'
            : '';
      case 'b':
        return r['b'] == 'natural'
            ? 'Natural'
            : r['b'] == 'enhanced'
                ? 'Enhanced'
                : '';
      case 'tt':
        return r['o'] == 1 ? 'Yes' : r['o'] == 0 ? 'No' : '';
      case 'px':
        return r['x'] == 1 ? 'Yes' : r['x'] == 0 ? 'No' : '';
      default:
        return '';
    }
  }

  static int _starAge(StarItem st) {
    final String bd = '${st.raw['bd'] ?? ''}';
    final DateTime now = DateTime.now();
    if (RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(bd)) {
      final DateTime d = DateTime.parse(bd);
      return now.year -
          d.year -
          (now.month < d.month ||
                  (now.month == d.month && now.day < d.day)
              ? 1
              : 0);
    }
    final int ag = int.tryParse('${st.raw['ag'] ?? 0}') ?? 0;
    return ag >= 18 && ag <= 80 ? ag + (now.year - 2026).clamp(0, 99) : 0;
  }

  static const List<List<String>> _filterDefs = <List<String>>[
    <String>['k', 'Pick by country'],
    <String>['u', 'Cup size'],
    <String>['bs', 'Boobs size'],
    <String>['as', 'Butt size'],
    <String>['bt', 'Body type'],
    <String>['h', 'Hair color'],
    <String>['e', 'Eye color'],
    <String>['r', 'Ethnicity'],
    <String>['ag', 'Age'],
    <String>['ht', 'Height'],
    <String>['b', 'Breasts'],
    <String>['tt', 'Tattoos'],
    <String>['px', 'Piercings'],
  ];

  /// Old Filters sheet: Sort + collapsible groups with counts,
  /// Reset / X, white "Show N Stars" pill applying the draft.
  void _openFilters() {
    String sort = _sort;
    final Map<String, String> draft = Map<String, String>.from(_filters);
    int countFor(Map<String, String> f) => _stars
        .where((StarItem st) =>
            (!_jav || st.cat == 'jv') &&
            (_cat == 'all' ||
                st.cat == _cat ||
                (_cat == 'saved' && actressSaved.has(st.name))) &&
            f.entries.every((MapEntry<String, String> e) =>
                _starField(st, e.key) == e.value))
        .length;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext c) => StatefulBuilder(
        builder: (BuildContext c, StateSetter setSheet) {
          final int n = countFor(draft);
          return SafeArea(
            child: SizedBox(
              height: MediaQuery.of(c).size.height * 0.88,
              child: Column(
                children: <Widget>[
                  ListTile(
                    title: const Text('Filters',
                        style: TextStyle(fontWeight: FontWeight.w800)),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        TextButton(
                          onPressed: () => setSheet(() {
                            draft.clear();
                            sort = 'pop';
                          }),
                          child: const Text('Reset'),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () => Navigator.of(c).pop(),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: ListView(
                      children: <Widget>[
                        ExpansionTile(
                          title: const Text('Sort'),
                          trailing: Text(<String, String>{
                                'pop': 'Popular',
                                'new': 'Newly added',
                                'az': 'A to Z',
                                'za': 'Z to A',
                              }[sort] ??
                              ''),
                          children: <Widget>[
                            Padding(
                              padding: const EdgeInsets.all(10),
                              child: Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: <Widget>[
                                  for (final List<String> o
                                      in const <List<String>>[
                                    <String>['pop', 'Popular'],
                                    <String>['new', 'Newly added'],
                                    <String>['az', 'A to Z'],
                                    <String>['za', 'Z to A'],
                                  ])
                                    ChoiceChip(
                                      label: Text(o[1]),
                                      selected: sort == o[0],
                                      onSelected: (_) =>
                                          setSheet(() => sort = o[0]),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        for (final List<String> def in _filterDefs)
                          if (!(_cat == 'jv' && def[0] == 'k'))
                            Builder(builder: (BuildContext cc) {
                              final Map<String, int> counts =
                                  <String, int>{};
                              for (final StarItem st in _stars) {
                                if (_jav && st.cat != 'jv') continue;
                                if (_cat != 'all' &&
                                    _cat != 'saved' &&
                                    st.cat != _cat) {
                                  continue;
                                }
                                final String v = _starField(st, def[0]);
                                if (v.isNotEmpty) {
                                  counts[v] = (counts[v] ?? 0) + 1;
                                }
                              }
                              if (counts.isEmpty) {
                                return const SizedBox.shrink();
                              }
                              final List<MapEntry<String, int>> opts =
                                  counts.entries.toList()
                                    ..sort((MapEntry<String, int> a,
                                            MapEntry<String, int> b) =>
                                        b.value.compareTo(a.value));
                              return ExpansionTile(
                                title: Text(def[1]),
                                trailing: Text(draft[def[0]] ?? ''),
                                children: <Widget>[
                                  Padding(
                                    padding: const EdgeInsets.all(10),
                                    child: Wrap(
                                      spacing: 8,
                                      runSpacing: 8,
                                      children: <Widget>[
                                        for (final MapEntry<String, int> o
                                            in opts)
                                          ChoiceChip(
                                            label:
                                                Text('${o.key} ${o.value}'),
                                            selected:
                                                draft[def[0]] == o.key,
                                            onSelected: (bool sel) =>
                                                setSheet(() {
                                              if (sel) {
                                                draft[def[0]] = o.key;
                                              } else {
                                                draft.remove(def[0]);
                                              }
                                            }),
                                          ),
                                      ],
                                    ),
                                  ),
                                ],
                              );
                            }),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: Colors.white,
                          foregroundColor: Colors.black,
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(24)),
                        ),
                        onPressed: () {
                          setState(() {
                            _sort = sort;
                            _filters
                              ..clear()
                              ..addAll(draft);
                          });
                          Navigator.of(c).pop();
                        },
                        child: Text('Show $n Stars'),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// Feed failed (or filter/search matched nothing): honest
  /// empty state with Retry — never catalogue-title fake names.
  Widget _starsEmpty(BuildContext context) {
    final bool feedFailed = _stars.isEmpty;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(feedFailed ? Icons.cloud_off : Icons.search_off,
              size: 40),
          const SizedBox(height: 10),
          Text(feedFailed
              ? 'Stars could not load'
              : 'No stars match this search/filter'),
          if (feedFailed) ...<Widget>[
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _loadStars,
              icon: const Icon(Icons.refresh, size: 18),
              label: const Text('Retry'),
            ),
          ],
        ],
      ),
    );
  }
}

// Old srPhoto/srTmdbPic, restored exactly: seed photo (i) first,
// fi on error; no i -> TMDB search/person include_adult, exact
// normalized-name match only, w342 profile, result (even empty)
// cached on the phone (old onair_star_img), max 6 lookups at
// once with the old 120 ms pump. No PornDude API in the old app:
// seed i/fi hosts are babepedia/javdatabase/etc. from Worker
// /stars, TMDB through the Worker (no key in app).
final Map<String, String> _starImgCache = <String, String>{};
bool _starImgLoaded = false;
final List<Future<void> Function()> _starImgQueue =
    <Future<void> Function()>[];
int _starImgRunning = 0;

Future<void> _starImgLoad() async {
  if (_starImgLoaded) return;
  _starImgLoaded = true;
  try {
    final String? raw = await getPref('onair_star_img');
    if (raw != null && raw.isNotEmpty) {
      final dynamic j = jsonDecode(raw);
      if (j is Map) {
        j.forEach((dynamic k, dynamic v) =>
            _starImgCache['$k'] = '${v ?? ''}');
      }
    }
  } catch (_) {}
}

Timer? _starImgSaveTimer;
void _starImgSave() {
  _starImgSaveTimer?.cancel();
  _starImgSaveTimer = Timer(const Duration(milliseconds: 500), () {
    setPref('onair_star_img', jsonEncode(_starImgCache));
  });
}

void _starImgPump() {
  while (_starImgRunning < 6 && _starImgQueue.isNotEmpty) {
    final Future<void> Function() job = _starImgQueue.removeAt(0);
    _starImgRunning++;
    job().catchError((Object _) {}).whenComplete(() {
      _starImgRunning--;
      Timer(const Duration(milliseconds: 120), _starImgPump);
    });
  }
}

Future<String> _starTmdbPic(StarItem st) async {
  await _starImgLoad();
  if (_starImgCache.containsKey(st.id)) return _starImgCache[st.id]!;
  String found = '';
  try {
    final dynamic data = await tmdbViaWorker('search/person', {
      'include_adult': 'true',
      'language': 'en-US',
      'page': '1',
      'query': st.name,
    }).timeout(const Duration(seconds: 6),
        onTimeout: () => null);
    // Negative-cache poison: a timeout / Worker error used to
    // cache '' in prefs forever, so that actress stayed a
    // letter/white circle on every future visit. Only a real
    // TMDB answer (Map with a results list) may be cached,
    // including a real empty result.
    if (data is! Map || data['results'] is! List) return '';
    final List<dynamic> results = data['results'] as List<dynamic>;
    for (final dynamic r in results) {
      if (r is Map &&
          '${r['profile_path'] ?? ''}'.isNotEmpty &&
          showNorm('${r['name'] ?? ''}') == showNorm(st.name)) {
        found = 'https://image.tmdb.org/t/p/w342${r['profile_path']}';
        break;
      }
    }
    _starImgCache[st.id] = found;
    _starImgSave();
  } catch (_) {}
  return found;
}

class _StarPhoto extends StatefulWidget {
  const _StarPhoto(this.st, {super.key, this.cacheWidth = 300});
  final StarItem st;
  final int cacheWidth;
  @override
  State<_StarPhoto> createState() => _StarPhotoState();
}

class _StarPhotoState extends State<_StarPhoto> {
  String _tmdb = '';

  void _queueTmdb() {
    final StarItem st = widget.st;
    // TMDB is the last candidate, so look it up whenever the
    // seed chain has a single point of failure (no photo, or
    // photo with no fallback): a dead seed photo used to end
    // at the letter circle even though TMDB had her DP.
    if (st.id.isEmpty ||
        (st.photo.isNotEmpty && st.photoFallback.isNotEmpty)) {
      return;
    }
    _starImgQueue.add(() async {
      final String u = await _starTmdbPic(st);
      if (mounted && u.isNotEmpty && widget.st.id == st.id) {
        setState(() => _tmdb = u);
      }
    });
    _starImgPump();
  }

  @override
  void initState() {
    super.initState();
    _queueTmdb();
  }

  @override
  void didUpdateWidget(_StarPhoto old) {
    super.didUpdateWidget(old);
    // Stars grid has no per-item key: element reuse handed the
    // next actress the previous one's _tmdb (wrong photo) and
    // never queued her own lookup (white/letter circle).
    if (old.st.id != widget.st.id ||
        old.st.name != widget.st.name ||
        old.st.photo != widget.st.photo ||
        old.st.photoFallback != widget.st.photoFallback) {
      _tmdb = '';
      _queueTmdb();
    }
  }

  @override
  Widget build(BuildContext context) {
    final StarItem st = widget.st;
    // DP photo first, fi fallback, each direct (Referer+UA) then
    // Worker proxy; TMDB only when the seed has no photo. Bare
    // Image.network blanked hotlink-guarded DP hosts.
    // Directs of every source race first, proxies after
    // (Part1/94): photo->its proxy->fallback starved the good
    // fallback behind a blocked primary + slow proxy, so the
    // letter circle stayed while a working photo existed.
    final List<(String, Map<String, String>)> directs =
        <(String, Map<String, String>)>[];
    final List<(String, Map<String, String>)> proxies =
        <(String, Map<String, String>)>[];
    final Set<String> seen = <String>{};
    void add(String u) {
      if (u.isEmpty || !seen.add(u)) return;
      directs.add((u, imageHeadersFor(u)));
      final String proxy = workerImgProxy(u);
      if (seen.add(proxy)) {
        proxies.add((proxy, const <String, String>{}));
      }
    }

    add(st.photo);
    add(st.photoFallback);
    add(_tmdb);
    return _ChainImage(
      key: ValueKey<String>('star:${st.id}:${st.photo}:${st.photoFallback}'),
      candidates: <(String, Map<String, String>)>[
        ...directs,
        ...proxies
      ],
      cacheWidth: widget.cacheWidth,
      hedge: const Duration(milliseconds: 2500),
      placeholder: (BuildContext c, bool loading) =>
          _letterPlaceholder(c, st.name),
    );
  }
}

Widget _starPhoto(StarItem st, {int cacheWidth = 300}) => _StarPhoto(st,
    key: ValueKey<String>(
        'starphoto:${st.id}:${st.name}:${st.photo}:${st.photoFallback}'),
    cacheWidth: cacheWidth);

/// Old SO_SVG / SO_NAME / SO_ORDER / SO_ALIAS (build-91 index),
/// verbatim: 58 real brand icons, not generic camera/@/music.
/// TXT icons (Wikipedia/Fansly/SHOWROOM/FANZA) expanded the old
/// SO_TXT way; pixiv/reddit/twitcasting use their later real
/// SVG overwrite, exactly as the old Object.assign did.
const Map<String, String> _soSvg = <String, String>{
  'instagram': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" aria-hidden="true"><rect x="3.5" y="3.5" width="17" height="17" rx="5"/><circle cx="12" cy="12" r="4"/><circle cx="17.2" cy="6.8" r="1" fill="currentColor" stroke="none"/></svg>',
  'x': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><path d="M4.5 4.5l15 15M19.5 4.5l-15 15" stroke-width="0"/><path d="M5 4.5h3.6l10.4 15h-3.6z" stroke-linejoin="round"/><path d="M18.6 4.5l-5.7 6.5M5.4 19.5l5.7-6.5"/></svg>',
  'facebook': '<svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><path d="M13.6 21v-7.6h2.6l.4-3h-3V8.5c0-.9.3-1.5 1.5-1.5h1.6V4.3c-.3 0-1.2-.1-2.3-.1-2.3 0-3.8 1.4-3.8 3.9v2.3H8V13.4h2.6V21z"/></svg>',
  'tiktok': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M14 4v10.3a3.3 3.3 0 1 1-3.3-3.3"/><path d="M14 4c.3 2.3 1.9 3.9 4.5 4.1"/></svg>',
  'youtube': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round" aria-hidden="true"><rect x="2.8" y="5.8" width="18.4" height="12.4" rx="3.6"/><path d="M10.2 9.4v5.2l4.6-2.6z" fill="currentColor"/></svg>',
  'onlyfans': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><circle cx="9.5" cy="12" r="4.8"/><path d="M14.3 12h2.700M14.300 9.200c3.500-1.200 6 .5 6 2.800s-2.500 4-6 2.800"/></svg>',
  'fansly': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><rect x="2.5" y="5.5" width="19" height="13" rx="4"/><text x="12" y="14.6" text-anchor="middle" font-size="6.2" font-weight="800" font-family="Arial,sans-serif" fill="currentColor" stroke="none">fans</text></svg>',
  'snapchat': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round" stroke-linecap="round" aria-hidden="true"><path d="M12 3.5c-2.8 0-4.4 2.1-4.4 4.6v2.2c-.8.2-1.8.4-2.6.7.7 1 1.5 1.3 2.4 1.5-.4 1.3-1.4 2.3-2.8 2.9.9.6 2 .6 2.8.8.3.5.4 1.3 1 1.3.9 0 1.6-.8 3.6-.8s2.7.8 3.6.8c.6 0 .7-.8 1-1.3.8-.2 1.9-.2 2.8-.8-1.4-.6-2.4-1.6-2.8-2.9.9-.2 1.7-.5 2.4-1.5-.8-.3-1.8-.5-2.6-.7V8.1c0-2.500-1.600-4.600-4.400-4.600z"/></svg>',
  'telegram': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round" stroke-linecap="round" aria-hidden="true"><path d="M20.5 4.2L3.4 10.8l5.3 2 1.9 5.9 3-3.6 4.6 3.4z"/><path d="M8.7 12.8l8.6-5.4"/></svg>',
  'threads': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><path d="M17.500 9.200c-.6-3-2.400-4.600-5.400-4.600-3.600 0-5.600 2.700-5.600 7.400s2 7.400 5.600 7.400c2.800 0 4.600-1.400 4.600-3.500 0-2.200-1.900-3.100-4.400-3.100-1.800 0-2.900.8-2.900 2 0 1.100.9 1.800 2.200 1.800 2.100 0 3.300-1.500 3.300-4.300 0-1.100-.1-1.700-.4-2.300"/></svg>',
  'line': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round" aria-hidden="true"><path d="M12 4C7.300 4 3.500 7 3.500 10.700c0 3.300 3 6 7 6.600.3.100.6.300.5.800l-.2 1.300c0 .4-.2 1.200 1 .6 1.200-.6 6.400-3.800 8.700-6.500 1.100-1.200 1.500-2.400 1.500-3.800C21.500 7 17.700 4 12 4z"/></svg>',
  'blog': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M4 20l1-4.200L16.200 4.600a2 2 0 0 1 2.800 0l.4.4a2 2 0 0 1 0 2.800L8.200 19z"/><path d="M14.500 6.300l3.200 3.200"/></svg>',
  'linktree': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 3.500v17M7 8.500l5 3.500 5-3.500M7 14l5 3.500 5-3.500M12 3.500L8.500 7M12 3.500L15.500 7"/></svg>',
  'twitcasting': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="2" fill="currentColor" stroke="none"/><path d="M7.500 7.500a6.400 6.400 0 0 0 0 9M16.500 7.500a6.400 6.400 0 0 1 0 9M4.800 4.800a10.200 10.200 0 0 0 0 14.400M19.200 4.800a10.200 10.200 0 0 1 0 14.400"/></svg>',
  'showroom': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><rect x="2.5" y="5.5" width="19" height="13" rx="4"/><text x="12" y="14.6" text-anchor="middle" font-size="8" font-weight="800" font-family="Arial,sans-serif" fill="currentColor" stroke="none">SR</text></svg>',
  'fanza': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><rect x="2.5" y="5.5" width="19" height="13" rx="4"/><text x="12" y="14.6" text-anchor="middle" font-size="8" font-weight="800" font-family="Arial,sans-serif" fill="currentColor" stroke="none">DMM</text></svg>',
  'pixiv': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3.500" y="3.500" width="17" height="17" rx="4.500"/><path d="M9 18V7.500h3.300a2.800 2.800 0 0 1 0 5.600H9"/></svg>',
  'reddit': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><ellipse cx="12" cy="14" rx="7.500" ry="5"/><circle cx="19.300" cy="11.300" r="1.500"/><circle cx="4.700" cy="11.300" r="1.500"/><path d="M12 9l1-4.500 3.500.8"/><circle cx="16.800" cy="5.400" r="1.200"/><circle cx="9.300" cy="13.500" r="1" fill="currentColor" stroke="none"/><circle cx="14.700" cy="13.500" r="1" fill="currentColor" stroke="none"/><path d="M9.500 16.300c1.400 1 3.600 1 5 0"/></svg>',
  'wikipedia': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><rect x="2.5" y="5.5" width="19" height="13" rx="4"/><text x="12" y="14.6" text-anchor="middle" font-size="8" font-weight="800" font-family="Arial,sans-serif" fill="currentColor" stroke="none">W</text></svg>',
  'imdb': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><rect x="2.5" y="6" width="19" height="12" rx="2.6"/><text x="12" y="14.9" text-anchor="middle" font-size="7.4" font-weight="800" font-family="Arial,sans-serif" fill="currentColor" stroke="none">IMDb</text></svg>',
  'myspace': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" aria-hidden="true"><circle cx="7" cy="8.5" r="2"/><circle cx="12" cy="7.2" r="2.3"/><circle cx="17" cy="8.5" r="2"/><path d="M3.5 18c0-3 1.7-4.6 3.5-4.6S10.5 15 10.5 18M8.5 18c0-3.6 1.4-5.6 3.5-5.6s3.5 2 3.5 5.6M13.5 18c0-3 1.7-4.6 3.5-4.6s3.5 1.6 3.5 4.6"/></svg>',
  'web': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><circle cx="12" cy="12" r="8.5"/><path d="M3.5 12h17M12 3.5c2.6 2.4 2.6 14.6 0 17M12 3.5c-2.6 2.4-2.6 14.6 0 17"/></svg>',
  'whatsapp': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 3.5a8.5 8.5 0 0 0-7.3 12.8L3.5 20.5l4.300-1.100A8.500 8.500 0 1 0 12 3.500z"/><path d="M9.300 8.800c.3 2.600 3.100 5.400 5.800 5.800l1.100-1.300-2-1-.9.7c-.8-.4-1.700-1.300-2.100-2.100l.7-.9-1-2z"</svg>',
  'wechat': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M9.500 4C5.900 4 3 6.400 3 9.400c0 1.700.9 3.200 2.400 4.200L4.900 16l2.400-1.200c.7.2 1.400.3 2.200.3"/><path d="M15.800 10.300c3 .1 5.200 2 5.200 4.300 0 1.300-.7 2.400-1.800 3.200l.4 1.900-2-1c-.5.1-1.100.2-1.600.2-2.900 0-5.200-1.900-5.200-4.200s2.300-4.400 5-4.400z"/><path d="M7.300 8.200v.1M11.700 8.200v.1M14.400 14.100v.1M18 14.100v.1"/></svg>',
  'messenger': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 3C7 3 3.200 6.700 3.200 11.400c0 2.500 1.100 4.700 2.900 6.200V21l3.100-1.700c.9.300 1.800.4 2.800.4 5 0 8.800-3.700 8.800-8.400S17 3 12 3z"/><path d="M6.800 13.600l3.400-3.600 2.200 2 3.700-2.900-3.400 3.600-2.200-2z"</svg>',
  'linkedin': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3.500" y="3.500" width="17" height="17" rx="4"/><path d="M8 10.500v6M8 7.600v.1M11.500 16.500v-6M11.500 13c0-1.600 1-2.600 2.400-2.600s2.100 1 2.100 2.600v3.500"/></svg>',
  'pinterest': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="8.800"/><path d="M10.800 18.500l1.400-6.200M9.400 12.300c-.9-2.600.8-5 3.400-5 2.200 0 3.500 1.500 3.300 3.400-.2 2-1.400 3.400-2.800 3.400-.8 0-1.400-.5-1.600-1.100"/></svg>',
  'quora': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="11.500" cy="11.200" r="6.700"/><path d="M13.600 14.300l3.800 3.800"/></svg>',
  'discord': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M7 7.500c1.600-.8 3.300-1.200 5-1.200s3.400.4 5 1.200c1.500 2.400 2.300 5 2.500 8-1.300 1-2.600 1.600-4 1.900l-.9-1.500c.5-.2 1-.4 1.400-.7-2.500 1-5.500 1-8 0 .4.300.9.500 1.400.700l-.9 1.500c-1.400-.3-2.700-.9-4-1.900.2-3 1-5.600 2.500-8z"/><circle cx="9.400" cy="12.200" r="1"  fill="currentColor" stroke="none"/><circle cx="14.600" cy="12.200" r="1" </svg>',
  'twitch': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 3.500h14.500v10l-4 4h-3.200l-2.600 2.500v-2.500H5z"/><path d="M12 7.500v4M16 7.500v4"/></svg>',
  'signal': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="9" stroke-dasharray="1.300 2.600"/><path d="M12 6.500a5.500 5.500 0 0 0-4.700 8.300l-.6 2.600 2.600-.6A5.500 5.500 0 1 0 12 6.500z"/></svg>',
  'tumblr': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M10 3.500c-.3 2.200-1.400 3.700-3.500 4v2.700h2.200v4.600c0 2.400 1.500 3.700 3.800 3.700 1 0 2-.3 2.700-.7v-2.600c-.5.300-1.100.5-1.600.5-.9 0-1.300-.5-1.300-1.400v-4.100h3V7.500h-3v-4z"</svg>',
  'bluesky': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 11c-1.200-2.400-3.600-5-6-5.700-1.600-.5-2.300.5-2.300 2.400 0 1.900.7 5 1.600 5.600 1.200.8 3.200.6 4.400.2-2 .4-3.500 1.100-1.800 3 1.800 1.800 3.200.3 4.100-1.700.9 2 2.300 3.500 4.100 1.700 1.700-1.900.2-2.600-1.800-3 1.200.4 3.200.6 4.400-.2.9-.6 1.600-3.700 1.600-5.600 0-1.900-.7-2.900-2.300-2.400-2.400.7-4.800 3.300-6 5.700z"</svg>',
  'nextdoor': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M4 11.500L12 4l8 7.500V20H4z"/><path d="M9.500 16.500v-5l5 5v-5"/></svg>',
  'ameba': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 3.800c3.500-.5 7.800 1.800 8 6.200.2 3.800-2.600 6.200-4.500 6.800-1.400.4-2 1.800-3.500 3.200-2.200 1.600-5.600-.3-5.800-3.300-.1-1.600.6-2.400.1-3.500C5.200 7.700 7.800 4.400 12 3.800z"/><path d="M9.500 15l2.500-6.500 2.500 6.500M10.400 12.800h3.200"/></svg>',
  'note': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3.500" y="3.500" width="17" height="17" rx="4.500"/><path d="M8.500 16.500v-6M8.500 12.600c0-1.400 1-2.200 2.300-2.200 1.400 0 2.200.9 2.200 2.300v3.800"/><path d="M16 10.400v6"/></svg>',
  'bereal': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3.500" y="3.500" width="17" height="17" rx="5"/><path d="M8 8.500v7M8 8.500h2.300a1.700 1.700 0 0 1 0 3.400H8m2.300 0a1.800 1.800 0 0 1 0 3.600H8"/><path d="M14.200 8.500v7M14.200 12.200c1.500-1.200 3-.8 3.300 0"/></svg>',
  'niconico': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3.500" y="7.500" width="17" height="11" rx="3.500"/><path d="M8.500 7.500L7 4.500M15.500 7.500l1.500-3M8 18.500v1.700M16 18.500v1.700"/><path d="M8.800 11.800v1.300M15.200 11.800v1.300M10.300 15.200c1 .6 2.400.6 3.400 0"/></svg>',
  'mixi2': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 3.500l8.500 8.500-8.500 8.500L3.500 12z"/><path d="M9.500 9.500l5 5M14.500 9.500l-5 5"/></svg>',
  'bilibili': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3.500" y="7" width="17" height="12" rx="3.500"/><path d="M8 4l2.500 3M16 4l-2.500 3"/><path d="M8.300 11.300l1.800 1.100M15.700 11.300l-1.800 1.100M10.500 15.500c.9.500 2.100.5 3 0"/></svg>',
  'xiaohongshu': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M6 4.500h11a1.500 1.500 0 0 1 1.500 1.500v13.500H7.500A1.500 1.500 0 0 1 6 18z"/><path d="M12 14.600l-2.400-2.300a1.600 1.600 0 0 1 2.400-2 1.600 1.600 0 0 1 2.400 2z"/><path d="M6 18a1.500 1.500 0 0 1 1.500-1.500h11"/></svg>',
  'tieba': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="6.800" cy="10.500" r="1.700" fill="currentColor" stroke="none"/><circle cx="10.300" cy="6.600" r="1.700" fill="currentColor" stroke="none"/><circle cx="14.700" cy="6.600" r="1.700" fill="currentColor" stroke="none"/><circle cx="18.200" cy="10.500" r="1.700" fill="currentColor" stroke="none"/><path d="M12.500 11.300c3 0 5 3 5 5.500 0 1.800-1.500 2.500-3 2-1-.4-1.500-.5-2-.5s-1 .1-2 .5c-1.500.5-3-.2-3-2 0-2.500 2-5.500 5-5.500z"</svg>',
  'toutiao': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3.500" y="3.500" width="17" height="17" rx="4"/><path d="M8 9h8M12 9v7.500"/></svg>',
  'zhihu': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3.500" y="3.500" width="17" height="17" rx="4"/><path d="M8.500 9h7l-7 6h7"/></svg>',
  'douban': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3.500" y="3.500" width="17" height="17" rx="4"/><path d="M8 8h8M9 11.500h6M8 15h8M12 15v2.500"/></svg>',
  'dianping': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 21s-6-5.600-6-10.500a6 6 0 0 1 12 0C18 15.400 12 21 12 21z"/><circle cx="12" cy="10.500" r="2.300"/></svg>',
  'youku': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="8.800"/><path d="M8.500 8l3.500 4.500L15.500 8M12 12.500V17"/></svg>',
  'tencentvideo': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3.500" y="5" width="17" height="14" rx="5"/><path d="M10 8.800v6.400l5.500-3.200z"</svg>',
  'iqiyi': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3.500" y="5" width="17" height="14" rx="5"/><path d="M8 11.500v5M8 8.700v.1"/><circle cx="13.300" cy="12.800" r="3.200"/><path d="M15.500 15l2 2"/></svg>',
  'huya': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3.500" y="3.500" width="17" height="17" rx="5"/><path d="M8.500 8v8M15.500 8v8M8.500 12h7"/></svg>',
  'douyu': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3.500 12c3-4.500 8-5 11-2l4.500-2.500v9L14.500 14c-3 3-8 2.500-11-2z"/><circle cx="8" cy="11.300" r=".9"</svg>',
  'momo': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="8.800"/><path d="M9 10v.1M15 10v.1M8.500 14c1 1.500 2.200 2.200 3.500 2.200s2.500-.7 3.500-2.200"/></svg>',
  'tantan': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 20s-7-4.400-7-9.700A4.100 4.100 0 0 1 12 8a4.100 4.100 0 0 1 7 2.300C19 15.600 12 20 12 20z"/></svg>',
  'douyin': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M13 4v10.300a3.300 3.300 0 1 1-3.300-3.300" opacity=".45" transform="translate(-1.200 .9)"/><path d="M14 4v10.300a3.300 3.300 0 1 1-3.300-3.300"/><path d="M14 4c.3 2.300 1.900 3.900 4.500 4.100"/></svg>',
  'kuaishou': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3.500" y="6.500" width="12" height="11" rx="3"/><path d="M15.500 11l5-3v8l-5-3z"/></svg>',
  'weibo': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><ellipse cx="10.500" cy="14" rx="6.500" ry="4.500"/><circle cx="9.500" cy="14.500" r="1.800" fill="currentColor" stroke="none"/><path d="M16 5.500a6 6 0 0 1 4.500 4.500M15 8.500a3.200 3.200 0 0 1 2.500 2.500"/></svg>',
  'qq': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 3.500c-3 0-4.800 2.400-4.800 5.200 0 1.400-.7 2.200-1.800 3.600-1.500 1.900-2.200 3.600-1.500 4.700.5.800 1.500.5 2.300-.3.3 1.600 1.400 2.800 2.800 3.300h6c1.400-.5 2.500-1.700 2.800-3.300.8.800 1.800 1.100 2.300.3.7-1.100 0-2.800-1.500-4.700-1.100-1.400-1.800-2.200-1.800-3.600 0-2.800-1.800-5.200-4.800-5.200z"/><path d="M10.300 8v1.400M13.700 8v1.400"/></svg>',
  'qzone': '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 4l2.300 5 5.200.6-3.900 3.600 1.100 5.300-4.700-2.700-4.700 2.700 1.100-5.300L4.500 9.600l5.200-.6z"/></svg>',
};
const Map<String, String> _soName = <String, String>{
  'instagram': 'Instagram',
  'x': 'X (Twitter)',
  'facebook': 'Facebook',
  'tiktok': 'TikTok',
  'youtube': 'YouTube',
  'onlyfans': 'OnlyFans',
  'fansly': 'Fansly',
  'snapchat': 'Snapchat',
  'telegram': 'Telegram',
  'threads': 'Threads',
  'line': 'LINE',
  'blog': 'Blog',
  'linktree': 'Links',
  'twitcasting': 'TwitCasting',
  'showroom': 'SHOWROOM',
  'fanza': 'FANZA',
  'pixiv': 'pixiv',
  'reddit': 'Reddit',
  'wikipedia': 'Wikipedia',
  'imdb': 'IMDb',
  'myspace': 'MySpace',
  'web': 'Website',
  'whatsapp': 'WhatsApp',
  'wechat': 'WeChat',
  'messenger': 'Messenger',
  'linkedin': 'LinkedIn',
  'pinterest': 'Pinterest',
  'discord': 'Discord',
  'twitch': 'Twitch',
  'signal': 'Signal',
  'tumblr': 'Tumblr',
  'bluesky': 'Bluesky',
  'nextdoor': 'Nextdoor',
  'ameba': 'Ameba',
  'note': 'note',
  'bereal': 'BeReal',
  'niconico': 'Niconico',
  'mixi2': 'mixi2',
  'bilibili': 'Bilibili',
  'xiaohongshu': 'Xiaohongshu',
  'tieba': 'Baidu Tieba',
  'toutiao': 'Toutiao',
  'zhihu': 'Zhihu',
  'douban': 'Douban',
  'dianping': 'Dianping',
  'youku': 'Youku',
  'tencentvideo': 'Tencent Video',
  'iqiyi': 'iQIYI',
  'huya': 'Huya',
  'douyu': 'Douyu',
  'momo': 'Momo',
  'tantan': 'Tantan',
  'douyin': 'Douyin',
  'kuaishou': 'Kuaishou',
  'weibo': 'Weibo',
  'qq': 'QQ',
  'qzone': 'Qzone',
  'quora': 'Quora',
};
const List<String> _soOrder = <String>['instagram', 'x', 'facebook', 'tiktok', 'youtube', 'onlyfans', 'fansly', 'snapchat', 'telegram', 'threads', 'line', 'blog', 'linktree', 'twitcasting', 'showroom', 'fanza', 'pixiv', 'reddit', 'wikipedia', 'imdb', 'myspace', 'web', 'whatsapp', 'wechat', 'messenger', 'linkedin', 'pinterest', 'quora', 'discord', 'twitch', 'signal', 'tumblr', 'bluesky', 'nextdoor', 'ameba', 'note', 'bereal', 'niconico', 'mixi2', 'bilibili', 'xiaohongshu', 'tieba', 'toutiao', 'zhihu', 'douban', 'dianping', 'youku', 'tencentvideo', 'iqiyi', 'huya', 'douyu', 'momo', 'tantan', 'douyin', 'kuaishou', 'weibo', 'qq', 'qzone'];
const Map<String, String> _soAlias = <String, String>{
  'facebook messenger': 'messenger',
  'fb messenger': 'messenger',
  'note.com': 'note',
  'be real': 'bereal',
  'nico nico': 'niconico',
  'nico nico douga': 'niconico',
  'baidu tieba': 'tieba',
  'tencent video': 'tencentvideo',
  'little red book': 'xiaohongshu',
  'sina weibo': 'weibo',
  'tik tok': 'tiktok',
  'twitter': 'x',
  'weixin': 'wechat',
  'bsky': 'bluesky',
  'ameblo': 'ameba',
  'nicovideo': 'niconico',
  'rednote': 'xiaohongshu',
  'xhs': 'xiaohongshu',
  'kwai': 'kuaishou',
  'tencent': 'tencentvideo',
};

/// Old soHostKey: brand from a link's host when the key is
/// unknown or plain "web".
String _soHostKey(String url) {
  final String host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  if (host.isEmpty) return '';
  const List<(String, String)> rules = <(String, String)>[
    (r'(^|\.)wa\.me$|whatsapp\.', 'whatsapp'),
    (r'weixin|wechat', 'wechat'),
    (r'(^|\.)m\.me$|messenger\.com', 'messenger'),
    (r'linkedin\.', 'linkedin'),
    (r'douyin\.', 'douyin'),
    (r'kuaishou|kwai', 'kuaishou'),
    (r'weibo\.', 'weibo'),
    (r'pinterest\.|(^|\.)pin\.it$', 'pinterest'),
    (r'qzone\.', 'qzone'),
    (r'(^|\.)qq\.com$', 'qq'),
    (r'quora\.', 'quora'),
    (r'discord\.|discordapp', 'discord'),
    (r'twitch\.tv', 'twitch'),
    (r'signal\.(me|org)', 'signal'),
    (r'tumblr\.', 'tumblr'),
    (r'bsky\.', 'bluesky'),
    (r'nextdoor\.', 'nextdoor'),
    (r'ameblo\.jp|ameba\.jp', 'ameba'),
    (r'(^|\.)note\.com$', 'note'),
    (r'bereal\.', 'bereal'),
    (r'nicovideo|nico\.ms', 'niconico'),
    (r'mixi\.', 'mixi2'),
    (r'bilibili|b23\.tv', 'bilibili'),
    (r'xiaohongshu|xhslink', 'xiaohongshu'),
    (r'tieba\.baidu', 'tieba'),
    (r'toutiao\.', 'toutiao'),
    (r'zhihu\.', 'zhihu'),
    (r'douban\.', 'douban'),
    (r'dianping\.', 'dianping'),
    (r'youku\.', 'youku'),
    (r'v\.qq\.com', 'tencentvideo'),
    (r'iqiyi\.', 'iqiyi'),
    (r'huya\.', 'huya'),
    (r'douyu\.', 'douyu'),
    (r'immomo|(^|\.)momo\.', 'momo'),
    (r'tantanapp', 'tantan'),
    (r'pixiv\.', 'pixiv'),
    (r'twitcasting\.', 'twitcasting'),
    (r'reddit\.', 'reddit'),
    (r'instagram\.', 'instagram'),
    (r'(^|\.)x\.com$|twitter\.', 'x'),
    (r'facebook\.', 'facebook'),
    (r'tiktok\.', 'tiktok'),
    (r'youtube\.|youtu\.be', 'youtube'),
    (r'onlyfans\.', 'onlyfans'),
    (r'fansly\.', 'fansly'),
    (r'snapchat\.', 'snapchat'),
    (r't\.me$|telegram\.', 'telegram'),
    (r'threads\.', 'threads'),
    (r'line\.me|lin\.ee', 'line'),
    (r'linktr\.ee', 'linktree'),
    (r'wikipedia\.', 'wikipedia'),
    (r'imdb\.', 'imdb'),
    (r'myspace\.', 'myspace'),
    (r'showroom-live\.com', 'showroom'),
    (r'dmm\.co\.jp|fanza', 'fanza'),
  ];
  for (final (String, String) r in rules) {
    if (RegExp(r.$1).hasMatch(host)) return r.$2;
  }
  return '';
}

/// Old soUrl: bare handle -> profile url for the main brands.
String _soUrl(String key, String handle) {
  final String t = handle.trim();
  if (t.isEmpty || !RegExp(r'^[\w@./-]+$').hasMatch(t)) return '';
  final String h = t.replaceFirst(RegExp(r'^@'), '');
  return switch (key) {
    'instagram' => 'https://www.instagram.com/$h',
    'facebook' => 'https://www.facebook.com/$t',
    'x' => 'https://x.com/$h',
    'tiktok' => 'https://www.tiktok.com/@$h',
    'youtube' =>
      'https://www.youtube.com/${t.startsWith('@') || t.startsWith('/') ? t : '@$t'}',
    'imdb' => 'https://www.imdb.com/name/$t/',
    _ => '',
  };
}

class ActressProfileScreen extends StatefulWidget {
  const ActressProfileScreen(
      {super.key,
      required this.name,
      this.star,
      this.javTheme = false,
      this.photo = ''});
  final String name;
  final StarItem? star;
  // Known real photo from the caller (Shorts profile/reel avatar):
  // header candidate before letter fallback, never dropped.
  final String photo;
  // Opened from a JAV context (hub actress, JAV Actresses page,
  // Shorts Visit profile): dark purple/pink JAV theme, never the
  // generic Stars theme (Ruposh 2026-12-24).
  final bool javTheme;
  @override
  State<ActressProfileScreen> createState() => _ActressProfileState();
}

class _ActressProfileState extends State<ActressProfileScreen> with _GateLoad {
  // Session cache: reopening a star shows her videos instantly
  // while live refresh merges behind them.
  static final Map<String, List<JavItem>> _vidsCache =
      <String, List<JavItem>>{};
  List<JavItem> _vids = <JavItem>[];
  bool _busy = true;
  bool _liveBusy = false;
  List<AdultSite> _verify = <AdultSite>[];
  final Set<String> _verifyOpened = <String>{};
  int _catShown = 0; // catalogue rows paged in so far
  int _catTotal = 0;
  late final _RestoreScroll _scroll =
      _RestoreScroll('actress:${widget.name.toLowerCase()}');
  // Live gallery photos (old phxStarLoad sources), merged as each
  // source lands; seed photo alone showed "1 photo".
  List<StarGallery> _galleries = <StarGallery>[];
  bool _photosBusy = false;
  // Star row resolved by name when the caller had none (Shorts
  // Visit profile, hub search hit): chips/facts/photo/socials
  // need it, a name-only profile showed none of them.
  StarItem? _starByName;
  StarItem? get _star => widget.star ?? _starByName;
  bool get _jav => widget.javTheme;

  @override
  void initState() {
    super.initState();
    _scroll.controller.addListener(_maybeMoreCatalogue);
    actressSaved.load();
    if (widget.star == null) {
      fetchStars().then((List<StarItem> r) {
        if (!mounted) return;
        final String want = widget.name.trim().toLowerCase();
        StarItem? hit;
        for (final StarItem st in r) {
          final bool match = st.name.trim().toLowerCase() == want ||
              st.aliases
                  .any((String a) => a.trim().toLowerCase() == want);
          if (!match) continue;
          hit ??= st;
          if (_jav && st.cat == 'jv') {
            hit = st;
            break;
          }
          if (!_jav) break;
        }
        if (hit != null) setState(() => _starByName = hit);
      }).catchError((Object e) { if (kDebugMode) debugPrint('star lookup failed: $e'); });
    }
    gateLoad(_load);
  }

  @override
  void dispose() {
    _scroll.controller.removeListener(_maybeMoreCatalogue);
    _scroll.dispose();
    super.dispose();
  }

  /// Infinite catalogue paging (62): near the end of the Videos
  /// tab the next 300 catalogue rows page in by themselves.
  void _maybeMoreCatalogue() {
    if (_photosTab || _catShown >= _catTotal) return;
    if (_scroll.nearEnd) _moreCatalogue();
  }

  Future<void> _load() async {
    if (!AdultGate.open) return;
    final List<JavItem>? cached =
        _vidsCache[widget.name.toLowerCase()];
    if (mounted) {
      setState(() {
        _busy = cached == null || cached.isEmpty;
        _liveBusy = true;
        _photosBusy = true;
        if (cached != null && cached.isNotEmpty) _vids = cached;
      });
    }
    // Catalogue, live sites and photos all start together: the
    // old code awaited the 85k catalogue load before even
    // contacting a website, so Videos arrived very late.
    // Catalogue rows merge in front when they land, live cards
    // merge per site as each answers (fastest first).
    JavCatalogue.instance.load().then((_) async {
      await JavCatalogue.instance.prepareActress(widget.name);
      if (!mounted || !AdultGate.open) return;
      final JavCatalogue cat0 = JavCatalogue.instance;
      _catTotal = cat0.actressCount(widget.name);
      final List<JavItem> cat =
          cat0.byActress(widget.name, limit: 300);
      _catShown = cat.length;
      final Set<String> catUrls =
          cat.map((JavItem i) => i.url).toSet();
      setState(() {
        _vids = <JavItem>[
          ...cat,
          ..._vids.where((JavItem i) => !catUrls.contains(i.url)),
        ];
        _busy = false;
      });
      _vidsCache[widget.name.toLowerCase()] = _vids;
    }).catchError((Object e) {
      if (kDebugMode) debugPrint('star catalogue failed: $e');
    });
    // Live merge, old spLoad way: JAV stars search JAV sites,
    // western/web-series stars search adult-tag sites, cards land
    // per site as each answers (never all-or-nothing), then
    // aliases are searched too while confirmed rows are < 12.
    // Catalogue rows stay first, no dup urls. Photos fetch in
    // parallel (old phxStarLoad), merged per source.
    final bool jav = _jav || _star == null || _star!.cat == 'jv';
    // Photo source set is strict (Ruposh 2026-12-25): JAV =
    // EroPuru/JavPics/Mitaku only, western = PornPics/Babepedia/
    // Freeones only. Type evidence order: seed cat when the star
    // row is known; JAV context (javTheme) when name-only; a
    // name-only unknown resolves through the stars seed first
    // (exact name/alias) instead of defaulting to JAV, so a
    // western actress never gets JAV sources or vice versa.
    void startPhotos(bool photoJav, List<String> aliases) {
      fetchStarGalleries(widget.name, aliases,
          jav: photoJav, onGalleries: (List<StarGallery> fresh) {
        if (!mounted || !AdultGate.open) return;
        final Set<String> seen =
            _galleries.map((StarGallery g) => g.url).toSet();
        setState(() => _galleries = <StarGallery>[
              ..._galleries,
              ...fresh.where((StarGallery g) => seen.add(g.url)),
            ]);
      }).then((_) {
        if (mounted) setState(() => _photosBusy = false);
      }).catchError((Object e) {
        if (kDebugMode) debugPrint('star photos failed: $e');
        if (mounted) setState(() => _photosBusy = false);
      });
    }

    if (_star != null) {
      startPhotos(_star!.cat == 'jv', _star!.aliases);
    } else if (_jav) {
      startPhotos(true, const <String>[]);
    } else {
      fetchStars()
          .timeout(const Duration(seconds: 3),
              onTimeout: () => <StarItem>[])
          .then((List<StarItem> r) {
        if (!mounted || !AdultGate.open) return;
        final String want = widget.name.trim().toLowerCase();
        StarItem? hit;
        for (final StarItem st in r) {
          final bool match = st.name.trim().toLowerCase() == want ||
              st.aliases
                  .any((String a) => a.trim().toLowerCase() == want);
          if (!match) continue;
          // Same name in both industries: non-JAV context takes
          // the non-JAV row, never a mixed source set.
          if (st.cat != 'jv') {
            hit = st;
            break;
          }
          hit ??= st;
        }
        if (hit != null && _starByName == null) {
          setState(() => _starByName = hit);
        }
        startPhotos(hit?.cat == 'jv', hit?.aliases ?? const <String>[]);
      }).catchError((Object e) {
        if (kDebugMode) debugPrint('star photo type failed: $e');
        if (mounted && AdultGate.open) {
          startPhotos(false, const <String>[]);
        }
      });
    }
    void mergeLive(List<JavItem> items) {
      if (!mounted || !AdultGate.open || items.isEmpty) return;
      final Set<String> seen = _vids.map((JavItem i) => i.url).toSet();
      final List<JavItem> fresh =
          items.where((JavItem i) => seen.add(i.url)).toList();
      if (fresh.isEmpty) return;
      setState(() {
        _vids = <JavItem>[..._vids, ...fresh];
        _busy = false;
      });
      if (_vidsCache.length > 30) _vidsCache.clear();
      _vidsCache[widget.name.toLowerCase()] = _vids;
    }

    void addVerify(AdultSite s) {
      if (!mounted) return;
      _VerifyState.noteVerify(s, widget.name);
      if (!_verify.any((AdultSite e) => e.id == s.id)) {
        setState(() => _verify = <AdultSite>[..._verify, s]);
      }
    }

    Future<void> searchName(String q) async {
      if (jav) {
        await liveSearchJav(q,
            enabled: AdultGate.enabledSiteIds,
            onSite: (LiveSiteResult e) {
          if (e.verify) addVerify(e.site);
          mergeLive(e.items);
        });
      } else {
        await westernSearch(q,
            enabled: AdultGate.enabledSiteIds,
            onVerify: addVerify,
            onItems: mergeLive);
      }
    }

    try {
      await searchName(widget.name);
      // Aliases (old spLoad: name + up to 3 aliases, skipped once
      // 12+ rows confirmed).
      final List<String> aliases = (_star?.aliases ?? <String>[])
          .where((String a) =>
              a.trim().isNotEmpty &&
              a.trim().toLowerCase() != widget.name.toLowerCase())
          .take(3)
          .toList();
      for (final String alias in aliases) {
        if (!mounted || !AdultGate.open || _vids.length >= 12) break;
        await searchName(alias);
      }
    } catch (e) {
      if (kDebugMode) debugPrint('actress live merge failed: $e');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _liveBusy = false;
        });
      }
    }
  }

  /// Next catalogue page (85 lazy, 62 infinite): appended at the
  /// end (inserting above the viewport would shift the scroll
  /// position) — url-deduped against everything already shown.
  void _moreCatalogue() {
    if (_catShown >= _catTotal) return;
    final List<JavItem> more = JavCatalogue.instance
        .byActress(widget.name, limit: 300, offset: _catShown);
    _catShown += more.length;
    final Set<String> seen = _vids.map((JavItem i) => i.url).toSet();
    final List<JavItem> fresh =
        more.where((JavItem i) => seen.add(i.url)).toList();
    _learnDurations(fresh);
    setState(() {
      if (more.isEmpty) _catTotal = _catShown; // count mismatch: stop
      _vids = <JavItem>[..._vids, ...fresh];
    });
    _vidsCache[widget.name.toLowerCase()] = _vids;
    // An all-duplicate page grew nothing: keep paging while the
    // user is still near the end instead of stalling there.
    if (fresh.isEmpty && _catShown < _catTotal) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _maybeMoreCatalogue();
      });
    }
  }

  /// Photos tab = gallery folders (old phxStarLoad): the seed
  /// profile photos first as one folder, then every website
  /// gallery found. Photos of a folder load only when opened.
  List<StarGallery> get _galleryList {
    final StarItem? st = _star;
    final List<String> seed = <String>[];
    if (st != null) {
      final Set<String> seen = <String>{};
      for (final String u in st.gallery) {
        // Seed "gallery" rows can carry video posters/covers;
        // Photos = real photos only (Ruposh 2026-12-24).
        final String low = u.toLowerCase();
        if (low.contains('avtik.com') ||
            low.contains('shorts/playback') ||
            low.contains('/cover.') ||
            low.contains('cover.jpg') ||
            low.contains('/poster') ||
            low.contains('javtiful.com')) {
          continue;
        }
        if (isRealPosterUrl(u) && seen.add(u)) seed.add(u);
      }
    }
    return <StarGallery>[
      if (seed.isNotEmpty)
        StarGallery(
            url: 'seed:${widget.name}',
            cover: seed.first,
            title: 'Profile photos',
            source: 'Stars',
            base: '',
            preloaded: seed),
      ..._galleries,
    ];
  }

  Future<void> _openGallery(StarGallery g) async {
    if (!AdultGate.open) return;
    List<String> photos = g.preloaded;
    if (photos.isEmpty) {
      showDialog<void>(
        context: context,
            builder: (_) => const Center(child: CircularProgressIndicator()),
      );
      photos = await fetchGalleryPics(g);
      if (!mounted) return;
      Navigator.of(context).pop();
    }
    if (photos.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(tr('Gallery photos could not be loaded')),
      ));
      return;
    }
    pushOnce(
        context,
        opaqueRoute<void>((_) => _GalleryScreen(
                title: g.title,
                photos: photos,
                url: g.url.startsWith('http') ? g.url : '',
                source: g.source)));
  }

  bool _photosTab = false;
  bool _bioOpen = true;

  String _raw(String k) => '${_star?.raw[k] ?? ''}'.trim();

  /// Old spInfo fact cards, same order/keys.
  List<List<String>> _facts() {
    final StarItem? st = _star;
    if (st == null) return <List<String>>[];
    final List<List<String>> out = <List<String>>[];
    void add(String label, String v) {
      if (v.isNotEmpty && v != 'null') out.add(<String>[label, v]);
    }

    String cap(String v) =>
        v.isEmpty ? v : v[0].toUpperCase() + v.substring(1);
    String yn(String k) =>
        st.raw[k] == 1 ? 'Yes' : st.raw[k] == 0 ? 'No' : '';
    final num uv = num.tryParse(_raw('uv')) ?? -1;
    final num v = num.tryParse(_raw('v')) ?? 0;
    if (uv >= 0 && _raw('uv').isNotEmpty) {
      add('Unique videos', '${uv.toInt()}');
    } else if (v > 0) {
      add('Videos on source', '${v.toInt()}');
    }
    final int age = _ActressesState._starAge(st);
    if (age >= 18 && age <= 90) add('Age', '$age');
    add('Born', _raw('bd'));
    add('Birthplace', _raw('p'));
    add('Eyes', cap(_raw('e')));
    add('Ethnicity', cap(_raw('r')));
    final num w = num.tryParse(_raw('w')) ?? 0;
    if (w > 0) add('Weight', '${w.toInt()} kg');
    add('Hair length', cap(_raw('hl')));
    add('Body type', cap(_raw('bt')));
    add('Breasts', cap(_raw('b')));
    add('Butt', cap(_raw('y')));
    add('Tattoos', yn('o'));
    add('Piercings', yn('x'));
    add('Star sign', cap(_raw('zs')));
    add('Blood type', _raw('bl'));
    if (_raw('sh').isNotEmpty) add('Shoe size', '${_raw('sh')} cm');
    add('Orientation', cap(_raw('so')));
    final int cy = int.tryParse(_raw('cy')) ?? 0;
    if (cy >= 1960) add('Career started', '$cy');
    if (st.raw['st'] is List) {
      add('Studios', (st.raw['st'] as List<dynamic>).join(', '));
    }
    add('Hobbies', _raw('hb'));
    add('Instagram followers', _raw('ig'));
    return out;
  }

  /// Old spBody chips: measurements / cup / height / hair.
  List<String> _bodyChips() {
    final List<String> out = <String>[];
    final StarItem? st = _star;
    if (st == null) return out;
    int cm2in(num cm) => (cm / 2.54).round();
    final List<String> m = _raw('m').split('-');
    if (m.length == 3 &&
        m.every((String e) => RegExp(r'^\d{2,3}$').hasMatch(e))) {
      final List<int> n = m.map(int.parse).toList();
      out.add(
          'B${cm2in(n[0])} W${cm2in(n[1])} H${cm2in(n[2])} in');
    }
    if (RegExp(r'^[A-Z]{1,2}$').hasMatch(_raw('u'))) {
      out.add('${_raw('u')} cup');
    }
    final num t = num.tryParse(_raw('t')) ?? 0;
    if (t >= 120 && t <= 220) {
      final int inches = cm2in(t);
      out.add('${inches ~/ 12} ft ${inches % 12} in');
    }
    if (_raw('h').isNotEmpty) out.add('Hair: ${_raw('h')}');
    return out;
  }

  /// Social buttons (old sp-so / soPaint / slLinks): every real
  /// link the star row carries (sl map, links/socials map, or
  /// top-level brand keys/handles) with its exact old brand icon
  /// in SO_ORDER; sn-only brands become dashed search buttons
  /// (old .sch); no data at all keeps the five main search
  /// buttons, now with real icons. Tap opens the phone's own
  /// app directly (openSocialApp), browser only as fallback.
  List<Widget> _socialButtons() {
    final StarItem? st = _star;
    final String name = widget.name;
    // (brand, url, isSearch)
    final List<(String, String, bool)> out =
        <(String, String, bool)>[];
    final Set<String> have = <String>{};
    void add(String rawKey, String rawVal) {
      String key = rawKey.trim().toLowerCase();
      key = _soAlias[key] ?? key;
      if (key == 'website' || key == 'homepage' || key == 'url') {
        key = 'web';
      }
      String url = rawVal.trim();
      if (!url.startsWith('http')) {
        url = _soUrl(key, url);
        if (url.isEmpty) return;
      }
      if (!_soSvg.containsKey(key) || key == 'web') {
        final String hk = _soHostKey(url);
        if (hk.isNotEmpty) key = hk;
      }
      if (!_soSvg.containsKey(key) || !have.add(key)) return;
      out.add((key, url, false));
    }

    if (st != null) {
      for (final String mapKey in <String>['sl', 'links', 'socials']) {
        final dynamic m = st.raw[mapKey];
        if (m is Map) {
          m.forEach((dynamic k, dynamic v) => add('$k', '$v'));
        }
      }
      // Top-level brand keys / handles on the star row.
      for (final String k in <String>[
        // 'x' excluded: on the star row it is the piercings flag.
        ..._soOrder.where((String e) => e != 'x'),
        'twitter',
        'ig_url',
        'insta',
        'tw',
        'tt',
        'yt',
        'website',
        'homepage',
      ]) {
        final dynamic v = st.raw[k];
        if (v != null && '$v'.trim().isNotEmpty) {
          add(k == 'ig_url' || k == 'insta'
              ? 'instagram'
              : k == 'tw'
                  ? 'x'
                  : k == 'tt'
                      ? 'tiktok'
                      : k == 'yt'
                          ? 'youtube'
                          : k, '$v');
        }
      }
      // Old sn: brands she is known on, no direct link -> search.
      final dynamic sn = st.raw['sn'];
      if (sn is List) {
        for (final dynamic e in sn) {
          String key = '$e'.trim().toLowerCase();
          key = _soAlias[key] ?? key;
          if (_soSvg.containsKey(key) && have.add(key)) {
            out.add((
              key,
              'https://www.google.com/search?q='
                  '${Uri.encodeQueryComponent('$name ${_soName[key] ?? key}')}',
              true,
            ));
          }
        }
      }
    }
    if (out.isEmpty) {
      for (final (String, String) d in <(String, String)>[
        (
          'instagram',
          'https://www.instagram.com/explore/search/keyword/?q=${Uri.encodeQueryComponent(name)}'
        ),
        ('x', 'https://x.com/search?q=${Uri.encodeQueryComponent(name)}'),
        (
          'tiktok',
          'https://www.tiktok.com/search?q=${Uri.encodeQueryComponent(name)}'
        ),
        (
          'youtube',
          'https://www.youtube.com/results?search_query=${Uri.encodeQueryComponent(name)}'
        ),
        (
          'web',
          'https://www.google.com/search?q=${Uri.encodeQueryComponent(name)}'
        ),
      ]) {
        out.add((d.$1, d.$2, true));
      }
    }
    out.sort(((String, String, bool) a, (String, String, bool) b) =>
        _soOrder.indexOf(a.$1).compareTo(_soOrder.indexOf(b.$1)));
    final Color ink =
        _jav ? Colors.white : Theme.of(context).colorScheme.onSurface;
    return <Widget>[
      for (final (String, String, bool) d in out)
        Padding(
          padding: const EdgeInsets.only(right: 10, bottom: 10),
          child: Tooltip(
            message:
                '${_soName[d.$1] ?? d.$1}${d.$3 ? ' (Search)' : ''}',
            child: InkWell(
              onTap: () async {
                if (!AdultGate.open) return;
                // Direct native app open (Instagram/X/TikTok/...
                // package-pinned native-side); in-app browser
                // only when no app claimed the link.
                if (!await openSocialApp(d.$2)) {
                  await browse(d.$2);
                }
              },
              borderRadius: BorderRadius.circular(14),
              child: Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: _jav
                        ? const Color(0x59FF50C8)
                        : d.$3
                            ? Theme.of(context)
                                .colorScheme
                                .outline
                                .withValues(alpha: 0.45)
                            : Theme.of(context).colorScheme.outline,
                  ),
                  color: _jav
                      ? const Color(0xFF2A0A2E)
                      : Theme.of(context)
                          .colorScheme
                          .surfaceContainerHighest,
                ),
                child: Center(
                  child: SvgPicture.string(
                    _soSvg[d.$1]!,
                    width: 24,
                    height: 24,
                    colorFilter:
                        ColorFilter.mode(ink, BlendMode.srcIn),
                  ),
                ),
              ),
            ),
          ),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    final StarItem? st = _star;
    final List<StarGallery> gals = _galleryList;
    // Same learn-before-build as _grid (62): a twin listing's
    // known duration badges every card of that code/title,
    // placeholder included, not only the site that printed it.
    _learnDurations(_vids);
    // Header photo when no star row resolved: the seed profile
    // photos already in the gallery list (was undefined `photos`).
    final List<String> photos = <String>[
      for (final StarGallery g in gals) ...g.preloaded,
    ];
    final List<List<String>> facts = _facts();
    final String bio =
        _raw('bio').isNotEmpty ? _raw('bio') : _raw('about');
    final String catLabel = st == null
        ? 'JAV'
        : st.cat == 'jv'
            ? 'JAV'
            : st.cat == 'we'
                ? 'Western'
                : 'Web Series';
    return Scaffold(
      backgroundColor: _jav ? const Color(0xFF1A0A20) : null,
      appBar: AppBar(
        backgroundColor: _jav ? const Color(0xFF1A0A20) : null,
        foregroundColor: _jav ? Colors.white : null,
        elevation: 0,
        leading: _jav
            ? Padding(
                padding: const EdgeInsets.all(10),
                child: InkWell(
                  onTap: () => Navigator.of(context).maybePop(),
                  customBorder: const CircleBorder(),
                  child: Container(
                    decoration: const BoxDecoration(
                      color: Color(0xFFFF2FB3),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(Icons.chevron_left,
                        color: Colors.white, size: 20),
                  ),
                ),
              )
            : null,
        title: _jav
            ? Row(children: <Widget>[
                Container(
                    width: 4,
                    height: 20,
                    color: const Color(0xFFFF2FB3)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(widget.name,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ])
            : Text(widget.name,
                maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: <Widget>[
          ListenableBuilder(
            listenable: actressSaved.ids,
            builder: (BuildContext context, Widget? child) => IconButton(
              tooltip: 'Save actress',
              icon: Icon(actressSaved.has(widget.name)
                  ? Icons.bookmark
                  : Icons.bookmark_border),
              onPressed: () => actressSaved.toggle(widget.name),
            ),
          ),
          IconButton(
            tooltip: 'Shorts',
            icon: const Icon(Icons.swipe_vertical),
            onPressed: () => pushOnce(
                context,
                opaqueRoute<void>((_) =>
                        JavShortsScreen(actress: widget.name))),
          ),
        ],
      ),
      body: _javWrap(CustomScrollView(
        controller: _scroll.controller,
        slivers: <Widget>[
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Container(
                        width: 84,
                        height: 84,
                        decoration: _jav
                            ? BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(
                                    color: const Color(0xFFFF2FB3),
                                    width: 2),
                              )
                            : null,
                        child: ClipOval(
                          // Caller photo first, then star DP/fallback
                          // (via _starPhoto when no caller photo),
                          // then gallery seed: chain direct->proxy
                          // over the letter, never a bare letter
                          // disc while a real photo is known.
                          child: widget.photo.isNotEmpty
                              ? _ChainImage(
                                  key: ValueKey<String>(
                                      'prof:${widget.name}'),
                                  candidates: <
                                      (String, Map<String, String>)>[
                                    (
                                      widget.photo,
                                      imageHeadersFor(widget.photo)
                                    ),
                                    (
                                      workerImgProxy(widget.photo),
                                      const <String, String>{}
                                    ),
                                    // Star DP + its fallback too:
                                    // caller photo dead must not
                                    // end at the letter while a
                                    // known fallback exists.
                                    for (final String u in <String>[
                                      if (st != null) st.photo,
                                      if (st != null) st.photoFallback,
                                    ])
                                      if (u.isNotEmpty &&
                                          u != widget.photo) ...<
                                          (String,
                                              Map<String, String>)>[
                                        (u, imageHeadersFor(u)),
                                        (
                                          workerImgProxy(u),
                                          const <String, String>{}
                                        ),
                                      ],
                                  ],
                                  cacheWidth: 300,
                                  placeholder: (BuildContext c,
                                          bool loading) =>
                                      _letterPlaceholder(
                                          c, widget.name),
                                )
                              : st != null
                                  ? _starPhoto(st)
                                  : photos.isEmpty
                                      ? _letterPlaceholder(
                                          context, widget.name)
                                      : _ChainImage(
                                          candidates: <
                                              (String,
                                                  Map<String, String>)>[
                                            (
                                              photos.first,
                                              imageHeadersFor(
                                                  photos.first)
                                            ),
                                            (
                                              workerImgProxy(
                                                  photos.first),
                                              const <String, String>{}
                                            ),
                                          ],
                                          cacheWidth: 300,
                                          placeholder: (BuildContext c,
                                                  bool loading) =>
                                              _letterPlaceholder(
                                                  c, widget.name),
                                        ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(widget.name,
                                style: const TextStyle(
                                    fontSize: 18,
                                    fontWeight: FontWeight.w800)),
                            const SizedBox(height: 5),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: <Widget>[
                                for (final String chip in <String>[
                                  catLabel,
                                  if (_raw('k').isNotEmpty) _raw('k'),
                                  ..._bodyChips(),
                                ])
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 9, vertical: 4),
                                    decoration: BoxDecoration(
                                      color: _jav
                                          ? const Color(0xFF2A0A2E)
                                          : null,
                                      borderRadius:
                                          BorderRadius.circular(20),
                                      border: Border.all(
                                          color: _jav
                                              ? const Color(0x59FF50C8)
                                              : Theme.of(context)
                                                  .colorScheme
                                                  .outlineVariant),
                                    ),
                                    child: Text(chip,
                                        style:
                                            const TextStyle(fontSize: 11)),
                                  ),
                              ],
                            ),
                            if (st != null && st.aliases.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(top: 6),
                                child: Text(
                                    'Also known as: ${st.aliases.join(', ')}',
                                    style: const TextStyle(fontSize: 12)),
                              ),
                            Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: Text(
                                  '${_vids.length} videos · ${gals.length} galleries'
                                  '${_liveBusy ? ' · ' + tr('searching live…') : ''}',
                                  style: const TextStyle(fontSize: 12)),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  if (facts.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 14),
                    GridView.count(
                      crossAxisCount: 2,
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      crossAxisSpacing: 10,
                      mainAxisSpacing: 10,
                      childAspectRatio: 2.6,
                      children: <Widget>[
                        for (final List<String> f in facts)
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 8),
                            decoration: BoxDecoration(
                              color: _jav
                                  ? const Color(0xFF2A0A2E)
                                  : Theme.of(context)
                                      .colorScheme
                                      .surfaceContainerHighest,
                              border: _jav
                                  ? Border.all(
                                      color: const Color(0x2EFF50C8))
                                  : null,
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: <Widget>[
                                Text(f[0],
                                    style: const TextStyle(fontSize: 11)),
                                Text(f[1],
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w700)),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 14),
                  Wrap(children: _socialButtons()),
                  if (bio.isNotEmpty) ...<Widget>[
                    InkWell(
                      onTap: () => setState(() => _bioOpen = !_bioOpen),
                      child: Row(
                        children: <Widget>[
                          Icon(_bioOpen
                              ? Icons.arrow_drop_down
                              : Icons.arrow_right),
                          const Text('More About Her',
                              style:
                                  TextStyle(fontWeight: FontWeight.w800)),
                        ],
                      ),
                    ),
                    if (_bioOpen)
                      Padding(
                        padding: const EdgeInsets.only(top: 6, bottom: 8),
                        child: Text(bio,
                            style: const TextStyle(height: 1.45)),
                      ),
                  ],
                  const SizedBox(height: 8),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: FilledButton(
                          style: FilledButton.styleFrom(
                            backgroundColor: !_photosTab
                                ? (_jav
                                    ? const Color(0xFFFF2FB3)
                                    : Theme.of(context).colorScheme.primary)
                                : _jav
                                    ? const Color(0xFF2A0A2E)
                                    : Theme.of(context)
                                        .colorScheme
                                        .surfaceContainerHighest,
                            foregroundColor: _jav
                                ? Colors.white
                                : !_photosTab
                                    ? Theme.of(context).colorScheme.onPrimary
                                    : Theme.of(context).colorScheme.onSurface,
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(22)),
                          ),
                          onPressed: () =>
                              setState(() => _photosTab = false),
                          child: const Text('Videos'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: FilledButton(
                          style: FilledButton.styleFrom(
                            backgroundColor: _photosTab
                                ? (_jav
                                    ? const Color(0xFFFF2FB3)
                                    : Theme.of(context).colorScheme.primary)
                                : _jav
                                    ? const Color(0xFF2A0A2E)
                                    : Theme.of(context)
                                        .colorScheme
                                        .surfaceContainerHighest,
                            foregroundColor: _jav
                                ? Colors.white
                                : _photosTab
                                    ? Theme.of(context).colorScheme.onPrimary
                                    : Theme.of(context).colorScheme.onSurface,
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(22)),
                          ),
                          onPressed: () =>
                              setState(() => _photosTab = true),
                          child: const Text('Photos'),
                        ),
                      ),
                    ],
                  ),
                  if (_photosTab)
                    Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(widget.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontWeight: FontWeight.w700)),
                          ),
                          Text('${gals.length} galleries'),
                          ListenableBuilder(
                            listenable: actressSaved.ids,
                            builder: (BuildContext c, Widget? child) =>
                                IconButton(
                              tooltip: 'Save actress',
                              icon: Icon(
                                  actressSaved.has(widget.name)
                                      ? Icons.favorite
                                      : Icons.favorite_border,
                                  color: actressSaved.has(widget.name)
                                      ? Colors.redAccent
                                      : null),
                              onPressed: () =>
                                  actressSaved.toggle(widget.name),
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (_busy) const LinearProgressIndicator(),
                ],
              ),
            ),
          ),
          if (!_photosTab)
            _vids.isEmpty && !_busy
                ? SliverFillRemaining(
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          // Never "No videos" while live search is
                          // still running (screenshot: 0 videos +
                          // searching live + No videos found).
                          if (_liveBusy) ...<Widget>[
                            const CircularProgressIndicator(),
                            const SizedBox(height: 12),
                            Text(tr('searching live…')),
                          ] else ...<Widget>[
                            const Text('No videos found yet'),
                            TextButton(
                                onPressed: _load,
                                child: const Text('Retry')),
                          ],
                        ],
                      ),
                    ),
                  )
                : SliverPadding(
                    padding: const EdgeInsets.all(10),
                    sliver: SliverGrid.builder(
                      // Stars Videos: 2 per row, thumbnail 16:9.
                      gridDelegate: _wideDelegate(context),
                      itemCount: _vids.length,
                      itemBuilder: (BuildContext c, int i) =>
                          RepaintBoundary(
                              key: ValueKey<String>(
                                  '${_vids[i].code}|${_vids[i].url}'),
                              child: JavCard(item: _vids[i], wide: true)),
                    ),
                  )
          else
            gals.isEmpty
                ? SliverFillRemaining(
                    child: Center(
                        child: Text(_photosBusy
                            ? tr('Loading photos…')
                            : 'No photos yet')),
                  )
                : SliverPadding(
                    padding: const EdgeInsets.all(10),
                    sliver: SliverGrid.builder(
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: 2,
                        crossAxisSpacing: 10,
                        mainAxisSpacing: 10,
                        childAspectRatio: 0.8,
                      ),
                      itemCount: gals.length,
                      itemBuilder: (BuildContext c, int i) =>
                          RepaintBoundary(
                              key: ValueKey<String>(gals[i].url),
                              child: _StarGalleryCard(
                                  gallery: gals[i],
                                  onTap: () => _openGallery(gals[i]))),
                    ),
                  ),
          if (_photosTab && _photosBusy && gals.isNotEmpty)
            const SliverToBoxAdapter(
                child: Padding(
                    padding: EdgeInsets.all(12),
                    child: LinearProgressIndicator())),
          if (_verify.isNotEmpty)
            SliverToBoxAdapter(
                child:
                    _verifyChips(_verify, _verifyOpened, widget.name, _load)),
          if (!_photosTab && _catShown < _catTotal)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 18),
                child: Center(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                              strokeWidth: 2.2)),
                      const SizedBox(width: 10),
                      Text('$_catShown/$_catTotal'),
                    ],
                  ),
                ),
              ),
            ),
        ],
      )),
    );
  }

  /// JAV theme shell: dark purple gradient + white text/icons.
  Widget _javWrap(Widget child) {
    if (!_jav) return child;
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[
            Color(0xFF2A0A2E),
            Color(0xFF1A0A20),
            OnairGlass.deepBase,
          ],
        ),
      ),
      child: DefaultTextStyle.merge(
        style: const TextStyle(color: Color(0xFFF4EEFA)),
        child: IconTheme.merge(
          data: const IconThemeData(color: Colors.white),
          child: child,
        ),
      ),
    );
  }
}


/// Enhancer pixel pass (old phxEnhLocal math), top-level for
/// compute(): [px, w, h, contrast, saturation, sharpen, radius].
Uint8List _enhancePixels(List<Object> a) {
  final Uint8List px = a[0] as Uint8List;
  final int w = a[1] as int;
  final int h = a[2] as int;
  final double contrast = a[3] as double;
  final double saturation = a[4] as double;
  final double sharpen = a[5] as double;
  final int u = a[6] as int;
  final Uint8List orig = Uint8List.fromList(px);
  for (int y = 0; y < h; y++) {
    final int yUp = (y - u).clamp(0, h - 1);
    final int yDn = (y + u).clamp(0, h - 1);
    for (int x = 0; x < w; x++) {
      final int i = 4 * (y * w + x);
      final int iL = 4 * (y * w + (x - u).clamp(0, w - 1));
      final int iR = 4 * (y * w + (x + u).clamp(0, w - 1));
      final int iU = 4 * (yUp * w + x);
      final int iD = 4 * (yDn * w + x);
      double r = 0, g = 0, b = 0;
      for (int ch = 0; ch < 3; ch++) {
        final double t = orig[i + ch] / 255;
        double d = t -
            (orig[iL + ch] + orig[iR + ch] + orig[iU + ch] + orig[iD + ch]) /
                1020;
        d = d.clamp(-0.15, 0.15);
        final double v = ((t + d * sharpen) - 0.5) * contrast + 0.5;
        if (ch == 0) {
          r = v;
        } else if (ch == 1) {
          g = v;
        } else {
          b = v;
        }
      }
      final double lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
      px[i] = ((lum + (r - lum) * saturation) * 255).round().clamp(0, 255);
      px[i + 1] =
          ((lum + (g - lum) * saturation) * 255).round().clamp(0, 255);
      px[i + 2] =
          ((lum + (b - lum) * saturation) * 255).round().clamp(0, 255);
    }
  }
  return px;
}

/// Full-screen photo viewer (old ph-lb): swipe, pinch zoom, bottom
/// pill — n/total, heart (Cum Vault + metadata), Google Lens
/// (external Chrome, image via Worker /img proxy so Lens can fetch
/// a hotlink-blocked photo), real download (native engine, proxy
/// first), quality enhancer (Off/AI/1x/2x/3x — AI via Worker /enh,
/// 1x/2x/3x actual on-phone pixel sharpen/contrast/saturation with
/// the old PHXE_P params, persisted), expand, close.
class _PhotoViewer extends StatefulWidget {
  const _PhotoViewer(
      {required this.photos,
      required this.start,
      this.title = '',
      this.galleryUrl = '',
      this.source = ''});
  final List<String> photos;
  final int start;
  final String title;
  final String galleryUrl;
  final String source;

  @override
  State<_PhotoViewer> createState() => _PhotoViewerState();
}

class _PhotoViewerState extends State<_PhotoViewer>
    with SingleTickerProviderStateMixin {
  late final PageController _pages = PageController(
      initialPage: widget.photos.isEmpty
          ? 0
          : widget.start.clamp(0, widget.photos.length - 1));
  late int _page = widget.photos.isEmpty
      ? 0
      : widget.start.clamp(0, widget.photos.length - 1);
  String _enhancer = 'Off'; // Off | AI | 1x | 2x | 3x (old PHXE_N)
  bool _enhBusy = false;
  bool _dlBusy = false;
  int _enhGen = 0;
  // Enhanced results, keyed url|level; ui.Image so no re-encode.
  final Map<String, ui.Image> _enhCache = <String, ui.Image>{};
  final Set<String> _enhFailed = <String>{};
  // Gallery zoom: one transform for the settled page; PageView
  // swipe locks while zoomed so pan does not fight page turns.
  final TransformationController _zoom = TransformationController();
  late final AnimationController _zoomAnim = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 220));
  Animation<Matrix4>? _zoomTween;
  bool _zoomed = false;
  Offset _doubleTapAt = Offset.zero;

  String get _referer {
    if (widget.galleryUrl.startsWith('http')) return widget.galleryUrl;
    return switch (widget.source) {
      'Mitaku' => 'https://mitaku.net/',
      'JAV' => 'https://javpics.com/',
      'Babepedia' => 'https://www.babepedia.com/',
      'Freeones' => 'https://www.freeones.com/',
      'EroPuru' => 'https://www.eropuru.com/',
      'Western' => 'https://www.pornpics.com/',
      _ => '',
    };
  }

  String _proxy(String url) =>
      '$adultWorkerUrl/img?u=${Uri.encodeComponent(url)}'
      '&r=${Uri.encodeComponent(_referer)}';

  @override
  void initState() {
    super.initState();
    // Auto-rotate like the gallery: phone horizontal = landscape
    // photo, vertical = portrait. Restored on close (dispose).
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    photoAutoRotate(true);
    _zoomAnim.addListener(() {
      final Animation<Matrix4>? t = _zoomTween;
      if (t != null) _zoom.value = t.value;
    });
    VaultMeta.load();
    getPref('phxEnh2').then((String? v) {
      if (!mounted || v == null) return;
      if (<String>['Off', 'AI', '1x', '2x', '3x'].contains(v) &&
          v != _enhancer) {
        setState(() => _enhancer = v);
        _enhanceCurrent();
      }
    });
  }

  @override
  void dispose() {
    // Back to the app's portrait lock.
    photoAutoRotate(false);
    SystemChrome.setPreferredOrientations(
        const <DeviceOrientation>[DeviceOrientation.portraitUp]);
    _zoomAnim.dispose();
    _zoom.dispose();
    _pages.dispose();
    for (final ui.Image img in _enhCache.values) {
      img.dispose();
    }
    super.dispose();
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
          content: Text(msg), duration: const Duration(seconds: 2)));
  }

  String get _current => widget.photos.isEmpty
      ? ''
      : widget.photos[_page.clamp(0, widget.photos.length - 1)];

  Future<Uint8List?> _fetchBytes(String url,
      {bool proxy = true, int timeoutSec = 25}) async {
    // Mitaku enhancer: native jar path first (Dart/proxy 403).
    if (_isMitakuImg(url)) {
      final Uint8List? mk = await _mitakuLoad(url);
      if (mk != null && mk.length > 512) return mk;
    }
    final List<String> tries = <String>[
      if (proxy) _proxy(url),
      url,
    ];
    for (final String u in tries) {
      final HttpClient client = HttpClient()
        ..connectionTimeout = Duration(seconds: timeoutSec);
      try {
        final HttpClientRequest req = await client
            .getUrl(Uri.parse(u))
            .timeout(Duration(seconds: timeoutSec));
        req.headers.set('User-Agent',
            'Mozilla/5.0 (Linux; Android 13; RMX3363) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36');
        if (!proxy && _referer.isNotEmpty) {
          req.headers.set('Referer', _referer);
        }
        final HttpClientResponse res =
            await req.close().timeout(Duration(seconds: timeoutSec));
        final String ct =
            (res.headers.contentType?.mimeType ?? '').toLowerCase();
        if (res.statusCode < 200 ||
            res.statusCode >= 300 ||
            !ct.startsWith('image/')) {
          await res.drain<void>().catchError((Object _) {});
          continue;
        }
        final BytesBuilder bb = BytesBuilder(copy: false);
        await for (final List<int> chunk
            in res.timeout(Duration(seconds: timeoutSec))) {
          bb.add(chunk);
          if (bb.length > 25 * 1024 * 1024) break;
        }
        final Uint8List bytes = bb.takeBytes();
        if (bytes.length > 512) return bytes;
      } catch (e) {
        if (kDebugMode) debugPrint('photo fetch failed: $e');
      } finally {
        client.close(force: true);
      }
    }
    return null;
  }

  Future<ui.Image?> _decode(Uint8List bytes) async {
    try {
      final ui.Codec codec = await ui.instantiateImageCodec(bytes);
      final ui.FrameInfo frame = await codec.getNextFrame();
      codec.dispose();
      return frame.image;
    } catch (e) {
      if (kDebugMode) debugPrint('photo decode failed: $e');
      return null;
    }
  }

  /// Old phxEnhLocal: unsharp mask + contrast + saturation, params
  /// per level (1x/2x/3x). Runs on the real pixels (capped 9 MP
  /// like the old canvas), never a cacheWidth relabel.
  Future<ui.Image?> _enhanceLocal(String url, String level) async {
    final Uint8List? bytes = await _fetchBytes(url);
    if (bytes == null) return null;
    ui.Image? src = await _decode(bytes);
    if (src == null) return null;
    try {
      if (src.width * src.height > 9000000) {
        final double scale = sqrt(9000000 / (src.width * src.height));
        final ui.Codec codec = await ui.instantiateImageCodec(bytes,
            targetWidth: (src.width * scale).round(),
            targetHeight: (src.height * scale).round());
        final ui.FrameInfo frame = await codec.getNextFrame();
        codec.dispose();
        src.dispose();
        src = frame.image;
      }
      final int w = src.width;
      final int h = src.height;
      final ByteData? raw =
          await src.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (raw == null) return null;
      final Uint8List px = raw.buffer.asUint8List();
      final List<double> par = switch (level) {
        '1x' => const <double>[1.03, 1.02, 0.9],
        '2x' => const <double>[1.05, 1.04, 1.6],
        _ => const <double>[1.08, 1.07, 2.3], // 3x / AI fallback
      };
      final double contrast = par[0];
      final double saturation = par[1];
      final double sharpen = par[2];
      final int u = (w / 1080).round().clamp(1, 3);
      // Pixel loop off the UI isolate: 9 MP on the main thread
      // froze swipe/zoom for seconds.
      final Uint8List donePx = await compute(_enhancePixels,
          <Object>[px, w, h, contrast, saturation, sharpen, u]);
      px.setAll(0, donePx);
      final Completer<ui.Image> done = Completer<ui.Image>();
      ui.decodeImageFromPixels(
          px, w, h, ui.PixelFormat.rgba8888, done.complete);
      return await done.future;
    } catch (e) {
      if (kDebugMode) debugPrint('local enhance failed: $e');
      return null;
    } finally {
      src?.dispose();
    }
  }

  /// AI level: Worker /enh (Picsart upscale server-side, key stays
  /// in the Worker). No key / failure -> old behaviour: toast +
  /// local 3x, never a fake "AI" label on an untouched photo.
  Future<ui.Image?> _enhanceAi(String url, {bool quiet = false}) async {
    final String enhUrl = '$adultWorkerUrl/enh'
        '?u=${Uri.encodeComponent(url)}'
        '&r=${Uri.encodeComponent(_referer)}&s=2';
    final Uint8List? bytes =
        await _fetchBytes(enhUrl, proxy: false, timeoutSec: 45);
    if (bytes != null) {
      final ui.Image? img = await _decode(bytes);
      if (img != null) return img;
    }
    if (quiet) return null;
    _toast('AI is not available now: 3x used');
    return _enhanceLocal(url, '3x');
  }

  Future<void> _enhanceCurrent() async {
    final String level = _enhancer;
    final String url = _current;
    if (level == 'Off' || url.isEmpty || !AdultGate.open) return;
    final String key = '$url|$level';
    if (_enhCache.containsKey(key) || _enhFailed.contains(key)) return;
    final int gen = ++_enhGen;
    setState(() => _enhBusy = true);
    final ui.Image? img =
        level == 'AI' ? await _enhanceAi(url) : await _enhanceLocal(url, level);
    if (!mounted) {
      img?.dispose();
      return;
    }
    setState(() => _enhBusy = false);
    if (img == null) {
      _enhFailed.add(key);
      if (gen == _enhGen && _current == url && _enhancer == level) {
        _toast('Could not enhance this photo');
      }
      return;
    }
    // Bounded cache: enhanced frames are full-size bitmaps.
    while (_enhCache.length >= 8) {
      final String old = _enhCache.keys.first;
      _enhCache.remove(old)?.dispose();
    }
    setState(() => _enhCache[key] = img);
    // AI ahead-prefetch (old phxEnhAhead, capped to the next two so
    // a long gallery does not burn the whole AI quota at once).
    if (level == 'AI') {
      for (int j = _page + 1;
          j < widget.photos.length && j <= _page + 2;
          j++) {
        final String next = widget.photos[j];
        final String nkey = '$next|AI';
        if (_enhCache.containsKey(nkey) || _enhFailed.contains(nkey)) {
          continue;
        }
        final ui.Image? ahead = await _enhanceAi(next, quiet: true);
        if (!mounted) {
          ahead?.dispose();
          return;
        }
        if (ahead == null) {
          _enhFailed.add(nkey);
          break;
        }
        while (_enhCache.length >= 8) {
          final String old = _enhCache.keys.first;
          _enhCache.remove(old)?.dispose();
        }
        setState(() => _enhCache[nkey] = ahead);
      }
    }
  }

  Future<void> _openLens() async {
    String url = _current;
    if (url.isEmpty || !AdultGate.open) return;
    // Unwrap an already-proxied photo: proxying the proxy made
    // Lens fetch a Worker URL whose inner image was double-encoded.
    final Uri? parsed = Uri.tryParse(url);
    if (parsed != null &&
        parsed.host.contains('workers.dev') &&
        parsed.path == '/img') {
      final String inner = parsed.queryParameters['u'] ?? '';
      if (inner.startsWith('http')) url = inner;
    }
    // Lens fetches the image itself: hand it the Worker /img copy
    // (hotlink-blocked originals fail in Lens), opened in external
    // Chrome like the old openApp. Fallback chain so one dead
    // route is not "Lens broken": proxy Lens -> direct-image Lens
    // -> in-app browser Lens; toast only when every route fails.
    final String lensProxy = 'https://lens.google.com/uploadbyurl?url='
        '${Uri.encodeComponent(_proxy(url))}';
    if (await openExternalChrome(lensProxy)) return;
    final String lensDirect = 'https://lens.google.com/uploadbyurl?url='
        '${Uri.encodeComponent(url)}';
    if (await openExternalChrome(lensDirect)) return;
    if (!mounted) return;
    browse(lensProxy);
  }

  Future<void> _download() async {
    final String url = _current;
    if (url.isEmpty || _dlBusy || !AdultGate.open) return;
    setState(() => _dlBusy = true);
    final String base = widget.title
        .replaceAll(RegExp(r'[^\w\- ]+'), '')
        .trim();
    final String name =
        '${base.isEmpty ? 'photo' : base.substring(0, base.length.clamp(0, 40))}-${_page + 1}';
    final String ext = RegExp(r'\.(jpg|jpeg|png|webp)(?:\?|$)')
            .firstMatch(url.toLowerCase())
            ?.group(1) ??
        'jpg';
    // Mitaku download: native bytes (proxy/direct 403) saved
    // straight to Pictures/Onair (deep recheck bug 7).
    if (_isMitakuImg(url)) {
      final Uint8List? bytes = await _mitakuLoad(url);
      if (bytes != null &&
          await savePhotoBytes(bytes, name, ext == 'jpeg' ? 'jpg' : ext)) {
        if (!mounted) return;
        setState(() => _dlBusy = false);
        _toast('Download started');
        return;
      }
    }
    // Real download through the native engine (Download/Onair).
    // Proxy first (referer/hotlink-proof), direct as fallback.
    Map r = await dlAdd(_proxy(url), name, ext == 'jpeg' ? 'jpg' : ext,
        referer: _referer);
    if (r['ok'] != true) {
      r = await dlAdd(url, name, ext == 'jpeg' ? 'jpg' : ext,
          referer: _referer);
    }
    if (!mounted) return;
    setState(() => _dlBusy = false);
    _toast(r['ok'] == true
        ? 'Download started'
        : '${r['error'] ?? 'Could not save'}');
  }

  void _animateZoom(Matrix4 target) {
    _zoomTween = Matrix4Tween(begin: _zoom.value, end: target)
        .animate(CurvedAnimation(parent: _zoomAnim, curve: Curves.easeOut));
    _zoomAnim.forward(from: 0);
  }

  void _doubleTapZoom() {
    if (_zoom.value.getMaxScaleOnAxis() > 1.05) {
      _animateZoom(Matrix4.identity());
      setState(() => _zoomed = false);
    } else {
      // Zoom 2.5x into the tapped point, gallery-style.
      final Offset at = _doubleTapAt;
      _animateZoom(Matrix4.identity()
        ..translateByDouble(at.dx, at.dy, 0, 1)
        ..scaleByDouble(2.5, 2.5, 1, 1)
        ..translateByDouble(-at.dx, -at.dy, 0, 1));
      setState(() => _zoomed = true);
    }
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    final List<String> photos = widget.photos;
    final String current = _current;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            PageView.builder(
              controller: _pages,
              physics: _zoomed
                  ? const NeverScrollableScrollPhysics()
                  : const PageScrollPhysics(),
              itemCount: photos.length,
              onPageChanged: (int i) {
                _zoom.value = Matrix4.identity();
                setState(() {
                  _page = i;
                  _zoomed = false;
                });
                _enhanceCurrent();
              },
              itemBuilder: (BuildContext context, int i) {
                final ui.Image? enhanced =
                    _enhancer == 'Off' ? null : _enhCache['${photos[i]}|$_enhancer'];
                return GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onDoubleTapDown: (TapDownDetails d) =>
                      _doubleTapAt = d.localPosition,
                  onDoubleTap: _doubleTapZoom,
                  child: InteractiveViewer(
                  transformationController: _zoom,
                  minScale: 1,
                  maxScale: 5,
                  panEnabled: true,
                  scaleEnabled: true,
                  onInteractionUpdate: (_) {
                    final bool z =
                        _zoom.value.getMaxScaleOnAxis() > 1.05;
                    if (z != _zoomed && mounted) {
                      setState(() => _zoomed = z);
                    }
                  },
                  onInteractionEnd: (_) {
                    // Pinched back to ~1x: snap clean, swipe again.
                    if (_zoom.value.getMaxScaleOnAxis() <= 1.05) {
                      _animateZoom(Matrix4.identity());
                      if (_zoomed && mounted) {
                        setState(() => _zoomed = false);
                      }
                    }
                  },
                  child: Center(
                    child: enhanced != null
                        ? RawImage(
                            image: enhanced,
                            fit: BoxFit.contain,
                          )
                        : _ChainImage(
                            candidates: _photoCandidates(photos[i]),
                            cacheWidth: 1600,
                            fit: BoxFit.contain,
                            placeholder: (BuildContext c, bool loading) =>
                                loading
                                    ? const Center(
                                        child: CircularProgressIndicator(
                                            color: Colors.white))
                                    : const Icon(Icons.broken_image,
                                        color: Colors.white)),
                  ),
                  ),
                );
              },
            ),
            if (_enhBusy)
              const Positioned(
                top: 16,
                right: 16,
                child: SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(
                      strokeWidth: 2.5, color: Colors.white),
                ),
              ),
            // Old bottom pill bar: n / total, heart (Cum Vault),
            // Lens, download, quality enhancer, X (no expand button).
            Positioned(
              left: 0,
              right: 0,
              bottom: 18,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 430),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 26),
                    child: ClipRRect(
                borderRadius: BorderRadius.circular(24),
                child: BackdropFilter(
                  filter: ui.ImageFilter.blur(sigmaX: 8, sigmaY: 8),
                  child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    // Light watercolor wash (Ruposh: halka
                    // watercolor blur, ash/black noy).
                    colors: <Color>[
                      Colors.white.withValues(alpha: 0.10),
                      const Color(0xFFFFC7DD).withValues(alpha: 0.08),
                    ],
                  ),
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(
                      color: Colors.white.withValues(alpha: 0.30)),
                  boxShadow: <BoxShadow>[
                    BoxShadow(
                        color: Colors.black.withValues(alpha: 0.18),
                        blurRadius: 18,
                        offset: const Offset(0, 6)),
                  ],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text('${photos.isEmpty ? 0 : _page + 1} / ${photos.length}',
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.w600)),
                    const SizedBox(width: 10),
                    ListenableBuilder(
                      listenable: vaultPics.ids,
                      builder: (BuildContext c, Widget? child) =>
                          IconButton(
                        tooltip: 'Cum Vault',
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.all(6),
                        constraints: const BoxConstraints(
                            minWidth: 36, minHeight: 36),
                        icon: Icon(
                            vaultPics.has(current)
                                ? Icons.favorite_rounded
                                : Icons.favorite_border_rounded,
                            size: 20,
                            color: vaultPics.has(current)
                                ? Colors.redAccent
                                : Colors.white),
                        onPressed: current.isEmpty
                            ? null
                            : () async {
                                final bool saved =
                                    await VaultMeta.togglePic(current,
                                        title: widget.title,
                                        gallery: widget.galleryUrl,
                                        source: widget.source,
                                        index: _page);
                                _toast(saved
                                    ? 'Saved to Cum Vault'
                                    : 'Removed from Cum Vault');
                              },
                      ),
                    ),
                    IconButton(
                      tooltip: 'Google Lens',
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.all(6),
                      constraints:
                          const BoxConstraints(minWidth: 36, minHeight: 36),
                      icon: const Icon(Icons.center_focus_strong_rounded,
                          color: Colors.white, size: 20),
                      onPressed: current.isEmpty ? null : _openLens,
                    ),
                    IconButton(
                      tooltip: 'Download',
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.all(6),
                      constraints:
                          const BoxConstraints(minWidth: 36, minHeight: 36),
                      icon: _dlBusy
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                  strokeWidth: 2, color: Colors.white))
                          : const Icon(Icons.download_rounded,
                              color: Colors.white, size: 20),
                      onPressed: current.isEmpty ? null : _download,
                    ),
                    PopupMenuButton<String>(
                      tooltip: 'Quality enhancer',
                      padding: const EdgeInsets.all(6),
                      icon: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          const Icon(Icons.auto_awesome,
                              color: Colors.white, size: 20),
                          if (_enhancer != 'Off')
                            Text(' $_enhancer',
                                style: const TextStyle(
                                    color: Colors.white, fontSize: 11)),
                        ],
                      ),
                      initialValue: _enhancer,
                      onSelected: (String v) {
                        setState(() => _enhancer = v);
                        setPref('phxEnh2', v);
                        _toast(v == 'Off'
                            ? 'Quality enhancer off'
                            : 'Quality enhancer: $v');
                        _enhanceCurrent();
                      },
                      itemBuilder: (BuildContext c) =>
                          <PopupMenuEntry<String>>[
                        const PopupMenuItem<String>(
                            enabled: false,
                            child: Text('QUALITY ENHANCER')),
                        for (final String v in <String>[
                          'Off', 'AI', '1x', '2x', '3x'
                        ])
                          PopupMenuItem<String>(
                            value: v,
                            child: Row(
                              children: <Widget>[
                                Expanded(child: Text(v)),
                                if (_enhancer == v)
                                  const Icon(Icons.check, size: 16),
                              ],
                            ),
                          ),
                      ],
                    ),
                    IconButton(
                      tooltip: 'Close',
                      icon: const Icon(Icons.close_rounded,
                          color: Colors.white, size: 20),
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.all(6),
                      constraints:
                          const BoxConstraints(minWidth: 36, minHeight: 36),
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                  ],
                ),
                  ),
                ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- shorts

/// Full-screen vertical reel, swipe = next (86). Stream for the
/// visible + neighbours is resolved/probed ahead (Javtiful ticket
/// route first). Autoplay (toggle, persisted, default ON): the
/// settled page plays INLINE in the PageView (ExoPlayer platform
/// view 'onair/inline' in MainActivity, muted, loop, tap = sound,
/// seek slider) — swipe disposes it and mounts the next page's.
/// Only a proven streamUrl goes inline (embed pages stay poster);
/// manual Play still opens the native queue. No detail/Where here.
/// Shorts avatar with a real initial-letter fallback UNDER the
/// photo: a dead avatar URL shows the initial, never a blank disc
/// (old reel chip / profile / Following rows).
Widget _shortAvatar(String url, String name, double radius,
        {String fallback = ''}) =>
    Container(
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: const Color(0xFFE50914), width: 2),
      ),
      child: Stack(alignment: Alignment.center, children: <Widget>[
        CircleAvatar(
          radius: radius,
          backgroundColor: const Color(0xFF262626),
          child: Text(name.trim().isEmpty ? '?' : name.trim()[0].toUpperCase(),
              style: TextStyle(
                  color: Colors.white,
                  fontSize: radius * 0.8,
                  fontWeight: FontWeight.w900)),
        ),
        // Photo chain: primary -> fallback -> initial letter.
        // A single dead URL (stale star photo) used to leave the
        // letter even though the Javtiful avatar was fine.
        if (url.isNotEmpty || fallback.isNotEmpty)
          ClipOval(
            child: SizedBox(
              width: radius * 2,
              height: radius * 2,
              // Direct (Referer+UA) -> proxy for BOTH urls, retry
              // included; bare CachedImage 403'd on hotlink hosts
              // and left the letter disc. Letter stays under.
              child: _ChainImage(
                candidates: <(String, Map<String, String>)>[
                  ..._photoCandidates(url),
                  if (fallback != url) ..._photoCandidates(fallback),
                ],
                cacheWidth: (radius * 4).round(),
                placeholder: (BuildContext c, bool loading) =>
                    const SizedBox.shrink(),
              ),
            ),
          ),
      ]),
    );

class JavShortsScreen extends StatefulWidget {
  const JavShortsScreen(
      {super.key,
      this.actress = '',
      this.initialItems = const <JavItem>[],
      this.startIndex = 0,
      this.finite = false,
      this.growStartPage = 1,
      this.growSort = 'latest'});
  final String actress;
  // Opened from a shorts-profile grid tap: start the reel on the
  // tapped short with her already-loaded shorts around it.
  final List<JavItem> initialItems;
  final int startIndex;
  // Old finite contexts (Saved/Liked/search-filtered): swipe stays
  // inside this list, the general feed is never appended.
  final bool finite;
  // Profile reel: infinite grow continues HER pages from the last
  // page the profile grid already loaded, in the same API sort —
  // resetting to page 1 refetched duplicates and ended early.
  final int growStartPage;
  final String growSort;
  @override
  State<JavShortsScreen> createState() => _JavShortsState();
}

class _JavShortsState extends State<JavShortsScreen> with _GateLoad {
  List<JavItem> _items = <JavItem>[];
  final Map<int, AdultServer?> _streams = <int, AdultServer?>{};
  final Set<int> _resolving = <int>{};
  late final PageController _pages =
      PageController(initialPage: widget.startIndex);
  bool _busy = true;
  int _page = 0;
  bool _autoplay = true; // default ON from frame 1; pref read below only turns it OFF (was false until pref: play-icon flash, video 22:36)
  Timer? _settle; // legacy hook; inline view mounts on rebuild
  bool _launching = false;
  bool _growingShorts = false;
  int _loadGen = 0;
  int _growPage = 1; // last Javtiful page loaded into the reel
  bool _growEnd = false; // a page added zero new shorts (twice)
  final Set<String> _expandedTitles = <String>{};
  // Actress name -> real star photo for the reel profile chip.
  final Map<String, String> _starPhotos = <String, String>{};

  @override
  void initState() {
    super.initState();
    shortLiked.load();
    shortSaved.load();
    actressSaved.load();
    loadReelMuted(); // persisted mute label right from first frame
    fetchStars().then((List<StarItem> r) {
      if (!mounted) return;
      setState(() {
        for (final StarItem st in r) {
          if (st.cat != 'jv') continue;
          final String photo =
              st.photo.isEmpty ? st.photoFallback : st.photo;
          if (photo.isNotEmpty) {
            _starPhotos[st.name.trim().toLowerCase()] = photo;
          }
        }
      });
    }).catchError((Object e) { if (kDebugMode) debugPrint('shorts stars failed: $e'); });
    getPref('javShortsComments').then((String? v) {
      if (v == null || v.isEmpty) return;
      try {
        final dynamic d = jsonDecode(v);
        if (d is Map) {
          d.forEach((dynamic k, dynamic val) {
            if (val is List) {
              _localComments['$k'] = val.map((dynamic e) => '$e').toList();
            }
          });
          if (mounted) setState(() {});
        }
      } catch (_) {}
    });
    getPref('javShortsAutoplay').then((String? v) {
      if (!mounted) return;
      setState(() => _autoplay = v == null || v == '1');
      _armAutoplay(_page);
    });
    gateLoad(_loadShorts);
  }

  void _loadShorts() {
      if (widget.initialItems.isNotEmpty) {
        // Profile-grid entry: reel on the tapped short instantly;
        // grow continues from her last loaded page (growStartPage),
        // or never for a finite Saved/Liked/search list.
        _loadGen++;
        setState(() {
          _items = _javtifulOnly(widget.initialItems);
          _busy = false;
          _page = widget.startIndex.clamp(0, _items.length - 1);
          _growPage = widget.growStartPage;
          _growEnd = widget.finite;
          _streams.clear();
          _resolving.clear();
        });
        _prefetch(_page);
        _armAutoplay(_page);
        return;
      }
      // Generation guard: a slow first load overwrote a Retry's
      // result, and stale index-keyed streams pointed at the old
      // list's shorts after a reload.
      final int gen = ++_loadGen;
      JavCatalogue.instance.load();
      fetchJavShorts(actress: widget.actress).then((List<JavItem> r) async {
        // Javtiful only: the catalogue-poster fallback inside
        // fetchJavShorts is not shorts. One retry, then the
        // honest Retry screen — never catalogue cards in the reel.
        List<JavItem> items = _javtifulOnly(r);
        if (items.isEmpty) {
          items = _javtifulOnly(
              await fetchJavShorts(actress: widget.actress));
        }
        if (!mounted || gen != _loadGen) return;
        setState(() {
          _items = items;
          _busy = false;
          _page = 0;
          _growPage = 1;
          _growEnd = false;
          _streams.clear();
          _resolving.clear();
        });
        if (_pages.hasClients) _pages.jumpToPage(0);
        _prefetch(0);
        _armAutoplay(0);
      }).catchError((Object e) {
        if (kDebugMode) debugPrint('shorts load failed: $e');
        if (mounted && gen == _loadGen) setState(() => _busy = false);
      });
  }

  @override
  void dispose() {
    _settle?.cancel();
    _pages.dispose();
    super.dispose();
  }

  /// Inline autoplay needs no launch timer any more: build() mounts
  /// InlineReelVideo on the settled page when autoplay is ON and a
  /// stream is resolved; _prefetch completion setState()s, which
  /// mounts it then. Kept as a no-op hook for existing call sites.
  void _armAutoplay(int i) {
    _settle?.cancel();
  }

  void _prefetch(int i) {
    final int gen = _loadGen;
    // Preload next 3 reels' media into the native disk cache
    // (manifest + first segments) so a swipe starts instantly
    // instead of buffering (Ruposh 2026-12-24). shortMedia is
    // known from the API, no resolve wait.
    preloadReels(<String>[
      for (final int j in <int>[i, i + 1, i + 2, i + 3])
        if (j >= 0 && j < _items.length && _items[j].shortMedia.isNotEmpty)
          _items[j].shortMedia,
    ], referer: 'https://javtiful.com/shorts');
    // Infinite reel: resolved-stream cache must not grow forever.
    _streams.removeWhere((int k, AdultServer? v) => k < i - 2 || k > i + 8);
    for (final int j in <int>[i - 1, i, i + 1, i + 2, i + 3]) {
      if (j < 0 || j >= _items.length) continue;
      // A failed resolve was cached null forever: swiping back to
      // that short never retried. Retry the settled page only, so
      // neighbours do not hammer a dead source on every swipe.
      if (_resolving.contains(j)) continue;
      if (_streams.containsKey(j) && (_streams[j] != null || j != i)) {
        continue;
      }
      _resolving.add(j);
      resolveShortStream(_items[j]).then((AdultServer? srv) {
        // Reload replaced _items: this index now points at a
        // different short, so the stale stream must not be cached.
        // Removing j first also unmarked the NEW list's resolve of
        // the same index, allowing a duplicate resolve race.
        if (!mounted || gen != _loadGen) return;
        _resolving.remove(j);
        setState(() => _streams[j] = srv);
        if (j == _page) _armAutoplay(j);
      }).catchError((Object e) {
        if (kDebugMode) debugPrint('short stream failed: $e');
        // A throw left the index in _resolving forever: spinner
        // stuck, that short never retried. Stale gen must not
        // unmark the new list's resolve (see above).
        if (mounted && gen == _loadGen) {
          _resolving.remove(j);
          setState(() => _streams[j] = null);
        }
      });
    }
    // Grow the reel near the end with the next Javtiful page
    // (infinite swipe, actress reels included) — catalogue
    // posters never enter the reel. A page that adds zero new
    // shorts is retried once with the following page; only then
    // is the reel truly exhausted and growing stops.
    if (!widget.finite &&
        i > _items.length - 6 &&
        !_growingShorts &&
        !_growEnd) {
      _growingShorts = true;
      final int gen = _loadGen;
      () async {
        try {
          for (int attempt = 0; attempt < 2; attempt++) {
            final List<JavItem> r = await fetchJavShorts(
                actress: widget.actress,
                page: _growPage + 1,
                sort: widget.growSort);
            if (!mounted || gen != _loadGen) return;
            _growPage++;
            final Set<String> seen =
                _items.map((JavItem e) => e.url).toSet();
            final List<JavItem> more = _javtifulOnly(r)
                .where((JavItem e) => seen.add(e.url))
                .toList();
            if (more.isNotEmpty) {
              setState(() => _items = <JavItem>[..._items, ...more]);
              return;
            }
          }
          _growEnd = true;
        } catch (e) {
          if (kDebugMode) debugPrint('shorts grow failed: $e');
        } finally {
          _growingShorts = false;
        }
      }();
    }
  }

  // ---------------- old-app reel UI helpers (red Javtiful look) ----------------
  static const Color _red = Color(0xFFE50914);
  final Map<String, List<String>> _localComments = <String, List<String>>{};

  String _fmtCount(int n) {
    if (n >= 1000000) {
      return '${(n / 1000000).toStringAsFixed(n >= 10000000 ? 0 : 1)}M'
          .replaceAll('.0M', 'M');
    }
    if (n >= 1000) {
      return '${(n / 1000).toStringAsFixed(n >= 10000 ? 0 : 1)}K'
          .replaceAll('.0K', 'K');
    }
    return '$n';
  }

  /// True when [text] ellipsizes on one line at [maxWidth] —
  /// "more..." shows only when there is really more to see.
  bool _textTruncated(String text, double maxWidth) {
    if (maxWidth <= 40) return text.length > 12;
    final TextPainter tp = TextPainter(
      text: TextSpan(
          text: text,
          style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600)),
      maxLines: 1,
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: maxWidth);
    return tp.didExceedMaxLines;
  }

  String _handleOf(JavItem item, String name) {
    if (item.actSlug.isNotEmpty) return item.actSlug;
    return name
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
  }

  void _openProfile(String name, String photo) {
    if (name.trim().isEmpty) return;
    pushOnce(
        context,
        opaqueRoute<void>((_) => JavShortsProfileScreen(name: name, photo: photo)));
  }

  Future<void> _sheet(WidgetBuilder b) => showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        backgroundColor: const Color(0xFF141414),
        shape: const RoundedRectangleBorder(
            borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
        builder: b,
      );

  Widget _sheetRow(BuildContext c, IconData icon, String label,
          VoidCallback onTap) =>
      ListTile(
        leading: Icon(icon, color: Colors.white),
        title: Text(label,
            style: const TextStyle(
                color: Colors.white,
                fontSize: 15.5,
                fontWeight: FontWeight.w600)),
        onTap: () {
          Navigator.of(c).pop();
          onTap();
        },
      );

  Future<void> _toggleShortLike(JavItem item) async {
    await shortLiked.toggle(item.url);
    await ShortsMeta.rememberItem(item);
  }

  Future<void> _toggleShortSave(JavItem item) async {
    await shortSaved.toggle(item.url);
    await ShortsMeta.rememberItem(item);
  }

  /// Double-tap like: ON only, never un-like (old reel).
  Future<void> _likeOn(JavItem item) async {
    if (shortLiked.has(item.url)) return;
    await shortLiked.toggle(item.url);
    await ShortsMeta.rememberItem(item);
  }

  Future<void> _toggleFollow(
      String name, String photo, String handle) async {
    if (name.trim().isEmpty) return; // never mark '' as followed
    await actressSaved.toggle(name);
    await ShortsMeta.rememberFollowing(name, photo, handle);
  }

  void _openLibrary(String tab) {
    pushOnce(
        context,
        opaqueRoute<void>((_) => JavShortsLibraryScreen(initialTab: tab)));
  }

  /// Old hamburger nav destinations: Home/Videos/Browse = JAV hub
  /// (top / videos grid / categories), Shorts = fresh reel feed,
  /// Profile = My Shorts (Saved tab). Hub/feed replace the reel
  /// so Back does not return to a stale paused reel.
  void _navGo(String dest) {
    final NavigatorState nav = Navigator.of(context);
    switch (dest) {
      case 'home':
      case 'videos':
      case 'browse':
        nav.pushReplacement(opaqueRoute<void>((_) => JavHubScreen(initialSection: dest)));
      case 'shorts':
        nav.pushReplacement(opaqueRoute<void>((_) => const JavShortsScreen()));
      case 'profile':
        _openLibrary('saved');
      case 'saved':
        _openLibrary('saved');
      case 'liked':
        _openLibrary('liked');
      case 'search':
        _openSearch();
    }
  }

  void _menuSheet() {
    _sheet((BuildContext c) => SafeArea(
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: <Widget>[
              const SizedBox(height: 8),
              _sheetRow(c, Icons.home_outlined, 'Home', () => _navGo('home')),
              _sheetRow(c, Icons.play_circle_outline, 'Videos',
                  () => _navGo('videos')),
              _sheetRow(c, Icons.swipe_vertical_outlined, 'Shorts',
                  () => _navGo('shorts')),
              _sheetRow(c, Icons.grid_view_outlined, 'Browse',
                  () => _navGo('browse')),
              _sheetRow(c, Icons.person_outline, 'Profile',
                  () => _navGo('profile')),
              const Divider(color: Colors.white12, height: 16),
              _sheetRow(
                  c, Icons.bookmark_border, 'Saved', () => _navGo('saved')),
              _sheetRow(
                  c, Icons.favorite_border, 'Liked', () => _navGo('liked')),
              _sheetRow(c, Icons.search, 'Search', () => _navGo('search')),
              _sheetRow(
                  c,
                  _autoplay ? Icons.play_circle : Icons.play_circle_outline,
                  _autoplay ? 'Autoplay: ON' : 'Autoplay: OFF', () {
                setState(() => _autoplay = !_autoplay);
                setPref('javShortsAutoplay', _autoplay ? '1' : '0');
                _armAutoplay(_page);
              }),
              const SizedBox(height: 8),
            ]),
          ),
        ));
  }

  void _dotsSheet(JavItem item, String name, String photo) {
    void copyLink(String done) {
      Clipboard.setData(ClipboardData(text: item.url));
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(done)));
    }

    // Old ••• sheet: Share / Save(Saved) / Visit full profile
    // (Shorts profile, only with an actress) / Copy link. No
    // share plugin in the app, so Share uses the old fallback:
    // copy the link + "Link copied" status.
    _sheet((BuildContext c) => SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: <Widget>[
            const SizedBox(height: 8),
            _sheetRow(c, Icons.share_outlined, 'Share',
                () => copyLink('Link copied')),
            _sheetRow(
                c,
                shortSaved.has(item.url)
                    ? Icons.bookmark
                    : Icons.bookmark_border,
                shortSaved.has(item.url) ? 'Saved' : 'Save',
                () => _toggleShortSave(item)),
            if (name.isNotEmpty)
              _sheetRow(c, Icons.person_outline, 'Visit full profile',
                  () => _openProfile(name, photo)),
            _sheetRow(c, Icons.link, 'Copy link',
                () => copyLink('Link copied')),
            const SizedBox(height: 8),
          ]),
        ));
  }

  Future<void> _commentsSheet(JavItem item) async {
    final TextEditingController tc = TextEditingController();
    await _sheet((BuildContext c) => StatefulBuilder(
          builder: (BuildContext c, StateSetter setSheet) {
            final List<String> list =
                _localComments[item.url] ?? <String>[];
            // Local-only comments (old behaviour): API count +
            // own local ones, 300-char cap, never posted.
            void post() {
              final String t = tc.text.trim();
              if (t.isEmpty) return;
              _localComments
                  .putIfAbsent(item.url, () => <String>[])
                  .add(t.length > 300 ? t.substring(0, 300) : t);
              tc.clear();
              setPref('javShortsComments', jsonEncode(_localComments));
              setSheet(() {});
              if (mounted) setState(() {});
            }

            return Padding(
              padding: EdgeInsets.fromLTRB(
                  16, 16, 16, MediaQuery.of(c).viewInsets.bottom + 16),
              child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text('Comments ${_fmtCount(item.comments + list.length)}',
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                            fontWeight: FontWeight.w800)),
                    const SizedBox(height: 4),
                    const Text(
                        'Local comments — saved on this phone only, not posted to Javtiful.',
                        style: TextStyle(
                            color: Color(0xFF9A9A9A), fontSize: 12.5)),
                    const SizedBox(height: 10),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 220),
                      child: list.isEmpty
                          ? const Text('No comments yet.',
                              style: TextStyle(
                                  color: Color(0xFF9A9A9A), fontSize: 12.5))
                          : ListView(shrinkWrap: true, children: <Widget>[
                              for (final String t in list)
                                Padding(
                                  padding:
                                      const EdgeInsets.only(bottom: 10),
                                  child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: <Widget>[
                                        const Text('You',
                                            style: TextStyle(
                                                color: Colors.white,
                                                fontSize: 13,
                                                fontWeight:
                                                    FontWeight.w800)),
                                        Text(t,
                                            style: const TextStyle(
                                                color: Color(0xFFE6E6E6),
                                                fontSize: 14)),
                                      ]),
                                ),
                            ]),
                    ),
                    const SizedBox(height: 8),
                    Row(children: <Widget>[
                      Expanded(
                        child: TextField(
                          controller: tc,
                          textInputAction: TextInputAction.send,
                          onSubmitted: (_) => post(),
                          style: const TextStyle(color: Colors.white),
                          decoration: InputDecoration(
                            hintText: 'Add a comment…',
                            hintStyle:
                                const TextStyle(color: Color(0xFF9A9A9A)),
                            filled: true,
                            fillColor: const Color(0xFF1E1E1E),
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 14, vertical: 10),
                            border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(99),
                                borderSide: BorderSide.none),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        style: FilledButton.styleFrom(
                            backgroundColor: _red,
                            foregroundColor: Colors.white),
                        onPressed: post,
                        child: const Text('Post'),
                      ),
                    ]),
                  ]),
            );
          },
        ));
    tc.dispose();
  }

  /// Old Shorts search page (client filter over the feed), not
  /// the exact-slug actress dialog. Seed = current reel items so
  /// a tag tap matches at once while more feed pages auto-load.
  void _openSearch([String query = '']) {
    pushOnce(
        context,
        opaqueRoute<void>((_) =>
                JavShortsSearchScreen(initialQuery: query, seed: _items)));
  }

  Widget _railButton(IconData icon, String label,
          {Color color = Colors.white, required VoidCallback onTap}) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: SizedBox(
          // Fixed rail width: intrinsic width clipped wide like
          // counts at the screen edge.
          width: 60,
          child: InkWell(
            onTap: onTap,
            customBorder: const CircleBorder(),
            child: Column(mainAxisSize: MainAxisSize.min, children: <Widget>[
              Icon(icon, color: color, size: 30, shadows: const <Shadow>[
                Shadow(color: Colors.black54, blurRadius: 6)
              ]),
              const SizedBox(height: 2),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(label,
                    maxLines: 1,
                    softWrap: false,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700)),
              ),
            ]),
          ),
        ),
      );

  Future<void> _play(int i, {bool manual = false}) async {
    if (_launching) return;
    _launching = true;
    try {
      await _playInner(i, manual: manual);
    } finally {
      _launching = false;
    }
  }

  Future<void> _playInner(int i, {bool manual = false}) async {
    if (!AdultGate.open || i < 0 || i >= _items.length) return;
    // Capture item+gen: a reload during resolve replaced _items,
    // so _items[i] afterwards was a different short (or out of
    // range) while srv belonged to the tapped one.
    final JavItem tapped = _items[i];
    final int gen = _loadGen;
    AdultServer? srv = _streams[i];
    // Proven-dead (status 0) cached stream was played as-is forever.
    if (srv != null && srv.status == 0) srv = null;
    if (srv != null && isHardAdStreamUrl(srv.playUrl)) srv = null;
    srv ??= await resolveShortStream(tapped);
    if (srv != null && srv.status == 0) srv = null;
    if (!AdultGate.open || !mounted || gen != _loadGen) return;
    if ((srv == null || srv.playUrl.isEmpty) && manual) {
      // Manual tap retries the native resolve once; a short card
      // never dumps the user into the website.
      srv = await resolveShortStream(tapped);
      if (srv != null && srv.status == 0) srv = null;
      if (!AdultGate.open || !mounted || gen != _loadGen) return;
    }
    if (srv == null || srv.playUrl.isEmpty) {
      if (manual && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(tr('Short stream not found — try again'))));
      }
      return;
    }
    // Queue = this + already-resolved following shorts, in order.
    final List<String> urls = <String>[srv.playUrl];
    final List<String> names = <String>['${tapped.code} Short'];
    final List<String> referers = <String>[srv.pageUrl];
    for (int j = i + 1; j < _items.length && urls.length < 20; j++) {
      final AdultServer? n = _streams[j];
      if (n != null &&
          n.status != 0 &&
          n.playUrl.isNotEmpty &&
          !isHardAdStreamUrl(n.playUrl) &&
          !urls.contains(n.playUrl)) {
        urls.add(n.playUrl);
        names.add('${_items[j].code} Short');
        referers.add(n.pageUrl);
      }
    }
    await play(urls, names, 0, shorts: true, referers: referers);
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    if (_busy) {
      return const Scaffold(
          backgroundColor: Colors.black,
          body: Center(child: CircularProgressIndicator()));
    }
    if (_items.isEmpty) {
      // Dead end before: back was the only way out.
      return Scaffold(
          backgroundColor: Colors.black,
          body: Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('No shorts loaded',
                style: TextStyle(color: Colors.white)),
            TextButton(
                onPressed: () {
                  setState(() => _busy = true);
                  _loadShorts();
                },
                child: const Text('Retry')),
            Wrap(spacing: 4, children: <Widget>[
              TextButton(
                  onPressed: () => _openLibrary('following'),
                  child: const Text('Following')),
              TextButton(
                  onPressed: () => _openLibrary('saved'),
                  child: const Text('Saved')),
              TextButton(
                  onPressed: () => _openLibrary('liked'),
                  child: const Text('Liked')),
            ]),
          ])));
    }
    return Scaffold(
      backgroundColor: Colors.black,
      body: PageView.builder(
        controller: _pages,
        scrollDirection: Axis.vertical,
        // Pre-build neighbour pages (poster decoded) so swipe lands
        // on an image, not a black frame (86 preload).
        allowImplicitScrolling: true,
        itemCount: _items.length,
        onPageChanged: (int i) {
          _settle?.cancel(); // swipe = pause pending autoplay
          setState(() => _page = i);
          _prefetch(i);
          for (final int j in <int>[i + 1, i + 2, i + 3]) {
            if (j < _items.length && _items[j].poster.isNotEmpty) {
              // Same Referer the reel overlay loads with:
              // headerless precache 403'd on javtiful and warmed
              // nothing (disk file is URL-keyed, so a success
              // here is an overlay disk hit).
              precacheImage(
                      ResizeImage(
                          DiskImage(_items[j].poster,
                              headers: const <String, String>{
                                'Referer': 'https://javtiful.com/shorts'
                              }),
                          width: 720),
                      context)
                  .catchError((Object _) {});
            }
          }
          _armAutoplay(i);
        },
        itemBuilder: (BuildContext context, int i) {
          final JavItem item = _items[i];
          // Real API name first, slug second — no caption guess:
          // no actress = no chip at all (old reel), never a blank
          // chip with a Follow button marking an empty name.
          final String name = item.actName.isNotEmpty
              ? item.actName
              : item.actSlug.isNotEmpty
                  ? item.actSlug
                      .split('-')
                      .map((String w) => w.isEmpty
                          ? w
                          : '${w[0].toUpperCase()}${w.substring(1)}')
                      .join(' ')
                  : '';
          final String caption = item.shortCaption;
          final List<String> tags = item.shortTags.take(6).toList();
          final AdultServer? srv = _streams[i];
          final bool resolving = _resolving.contains(i);
          final String photo =
              _starPhotos[name.trim().toLowerCase()] ?? '';
          final bool expanded = _expandedTitles.contains(item.url);
          final String avatarUrl =
              item.actAvatar.isNotEmpty ? item.actAvatar : photo;
          final bool inline = i == _page &&
              _autoplay &&
              srv != null &&
              srv.status != 0 &&
              srv.streamUrl.isNotEmpty;
          // Instagram-reel frame: 9:16 video centred, small black
          // bars top/bottom (or sides) only when the phone's
          // aspect differs — never a stretched/cropped poster.
          return LayoutBuilder(
            builder: (BuildContext context, BoxConstraints cons) {
              double vw = cons.maxWidth;
              double vh = vw * 16 / 9;
              if (vh > cons.maxHeight) {
                vh = cons.maxHeight;
                vw = vh * 9 / 16;
              }
              // "more..." only when truncated/expandable (old):
              // real caption beyond the label, tags, or ellipsis.
              final bool expandable =
                  (caption.isNotEmpty && caption != item.title) ||
                      tags.isNotEmpty ||
                      _textTruncated(item.title, cons.maxWidth - 190);
              return Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  Center(
                    child: SizedBox(
                      width: vw,
                      height: vh,
                      child: Stack(
                        fit: StackFit.expand,
                        children: <Widget>[
                          _itemPoster(item, cacheWidth: 720),
                          // Inline autoplay: settled page only,
                          // proven stream only. Gestures (bridge):
                          // tap play/pause, double-tap like-ON,
                          // long-press 2x. Mute = rail button.
                          if (i == _page &&
                              _autoplay &&
                              srv != null &&
                              srv.status != 0 &&
                              srv.streamUrl.isNotEmpty)
                            InlineReelVideo(
                                key: ValueKey<String>(srv.streamUrl),
                                url: srv.streamUrl,
                                referer: srv.pageUrl,
                                cacheMedia: true,
                                posterUrl: item.poster,
                                onDoubleTapLike: () => _likeOn(item)),
                          const Positioned(
                            left: 0,
                            right: 0,
                            bottom: 0,
                            height: 230,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  begin: Alignment.topCenter,
                                  end: Alignment.bottomCenter,
                                  colors: <Color>[
                                    Colors.transparent,
                                    Color(0xC7000000),
                                  ],
                                ),
                              ),
                            ),
                          ),
                          // No inline video (autoplay off / still
                          // resolving): tap the poster = play.
                          if (!inline)
                            Positioned.fill(
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () => _play(i, manual: true),
                                onDoubleTap: () => _likeOn(item),
                                child: const Center(
                                  child: Icon(Icons.play_circle_fill,
                                      color: Colors.white70, size: 64),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  // ---- Old Javtiful-style reel UI (red): top = menu + search ----
                  Positioned(
                    left: 4,
                    right: 4,
                    top: MediaQuery.of(context).padding.top + 6,
                    child: Row(children: <Widget>[
                      IconButton(
                        tooltip: 'Menu',
                        icon: const Icon(Icons.menu,
                            color: Colors.white,
                            size: 30,
                            shadows: <Shadow>[
                              Shadow(color: Colors.black87, blurRadius: 6)
                            ]),
                        onPressed: _menuSheet,
                      ),
                      const Spacer(),
                      if (resolving)
                        const Padding(
                          padding: EdgeInsets.only(right: 6),
                          child: SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                  strokeWidth: 2, color: Colors.white)),
                        ),
                      IconButton(
                        tooltip: 'Search',
                        icon: const Icon(Icons.search,
                            color: Colors.white,
                            size: 30,
                            shadows: <Shadow>[
                              Shadow(color: Colors.black87, blurRadius: 6)
                            ]),
                        onPressed: () => _openSearch(),
                      ),
                    ]),
                  ),
                  // ---- Right rail: Like(count) / Comments(count) / Save / Mute ----
                  Positioned(
                    right: 6,
                    bottom: MediaQuery.of(context).padding.bottom + 92,
                    child: ListenableBuilder(
                      listenable: Listenable.merge(<Listenable>[
                        shortLiked.ids,
                        shortSaved.ids,
                        reelMuted,
                      ]),
                      builder: (BuildContext c, Widget? child) =>
                          Column(children: <Widget>[
                        _railButton(
                          shortLiked.has(item.url)
                              ? Icons.favorite
                              : Icons.favorite_border,
                          _fmtCount(item.likes +
                              (shortLiked.has(item.url) ? 1 : 0)),
                          color: shortLiked.has(item.url)
                              ? const Color(0xFFFF2436)
                              : Colors.white,
                          onTap: () => _toggleShortLike(item),
                        ),
                        _railButton(
                          Icons.mode_comment_outlined,
                          _fmtCount(item.comments +
                              (_localComments[item.url]?.length ?? 0)),
                          onTap: () => _commentsSheet(item),
                        ),
                        _railButton(
                          shortSaved.has(item.url)
                              ? Icons.bookmark
                              : Icons.bookmark_border,
                          shortSaved.has(item.url) ? 'Saved' : 'Save',
                          onTap: () => _toggleShortSave(item),
                        ),
                        _railButton(
                          reelMuted.value
                              ? Icons.volume_off
                              : Icons.volume_up,
                          reelMuted.value ? 'Unmute' : 'Mute',
                          onTap: () => reelMuted.value = !reelMuted.value,
                        ),
                      ]),
                    ),
                  ),
                  // ---- Bottom: avatar + name/@handle + red Follow; caption
                  // one line + "more..." + "•••" ----
                  Positioned(
                    left: 14,
                    right: 78,
                    bottom: MediaQuery.of(context).padding.bottom + 46,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        // Profile chip (old reel): avatar +
                        // name/@handle + Follow, tap = Shorts
                        // profile. Hidden whole when the short
                        // has no actress — no blank chip/Follow.
                        if (name.isNotEmpty) ...<Widget>[
                        Row(children: <Widget>[
                            InkWell(
                              customBorder: const CircleBorder(),
                              onTap: () => _openProfile(name, avatarUrl),
                              child: _shortAvatar(avatarUrl, name, 20, fallback: photo),
                            ),
                            const SizedBox(width: 10),
                            Flexible(
                              child: InkWell(
                                onTap: () => _openProfile(name, avatarUrl),
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: <Widget>[
                                    Text(name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 16,
                                            fontWeight: FontWeight.w800,
                                            height: 1.2,
                                            shadows: <Shadow>[
                                              Shadow(
                                                  color: Colors.black87,
                                                  blurRadius: 6)
                                            ])),
                                    Text('@${_handleOf(item, name)}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                            color: Color(0xFFC9C9C9),
                                            fontSize: 12.5,
                                            height: 1.25)),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            ListenableBuilder(
                              listenable: actressSaved.ids,
                              builder: (BuildContext c, Widget? child) {
                                final bool on = actressSaved.has(name);
                                return Material(
                                  color: on ? Colors.black45 : _red,
                                  shape: StadiumBorder(
                                      side: on
                                          ? const BorderSide(
                                              color: Colors.white,
                                              width: 1.5)
                                          : BorderSide.none),
                                  child: InkWell(
                                    customBorder: const StadiumBorder(),
                                    onTap: () => _toggleFollow(name,
                                        avatarUrl, _handleOf(item, name)),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 17, vertical: 8),
                                      child: Text(
                                          on ? 'Following' : 'Follow',
                                          style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 13,
                                              fontWeight: FontWeight.w800)),
                                    ),
                                  ),
                                );
                              },
                            ),
                          ]),
                        const SizedBox(height: 10),
                        ],
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            if (item.isUncensored) ...<Widget>[
                              const UBadge(),
                              const SizedBox(width: 6),
                            ],
                            Expanded(
                              child: InkWell(
                                onTap: expandable
                                    ? () => setState(() {
                                          if (expanded) {
                                            _expandedTitles
                                                .remove(item.url);
                                          } else {
                                            _expandedTitles.add(item.url);
                                          }
                                        })
                                    : null,
                                child: Text(
                                    expanded && caption.isNotEmpty
                                        ? caption
                                        : item.title,
                                    maxLines: expanded ? 8 : 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 14.5,
                                        fontWeight: FontWeight.w600,
                                        shadows: <Shadow>[
                                          Shadow(
                                              color: Colors.black87,
                                              blurRadius: 6)
                                        ])),
                              ),
                            ),
                            if (expandable)
                              InkWell(
                                onTap: () => setState(() {
                                  if (expanded) {
                                    _expandedTitles.remove(item.url);
                                  } else {
                                    _expandedTitles.add(item.url);
                                  }
                                }),
                                child: Padding(
                                  padding:
                                      const EdgeInsets.fromLTRB(8, 2, 4, 2),
                                  child: Text(expanded ? 'less' : 'more...',
                                      style: const TextStyle(
                                          color: Color(0xFFC9C9C9),
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w600)),
                                ),
                              ),
                            InkWell(
                              onTap: () => _dotsSheet(item, name, avatarUrl),
                              child: const Padding(
                                padding: EdgeInsets.fromLTRB(4, 0, 4, 2),
                                child: Text('•••',
                                    style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 15,
                                        fontWeight: FontWeight.w800,
                                        letterSpacing: 1)),
                              ),
                            ),
                          ],
                        ),
                        if (expanded && tags.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: <Widget>[
                                for (final String t in tags)
                                  InkWell(
                                    onTap: () => _openSearch(t),
                                    borderRadius: BorderRadius.circular(99),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 10, vertical: 5),
                                      decoration: BoxDecoration(
                                        color: Colors.white24,
                                        borderRadius:
                                            BorderRadius.circular(99),
                                      ),
                                      child: Text('#$t',
                                          style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.w700)),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        if (expanded &&
                            (item.views > 0 || item.durationSec > 0))
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Text(
                                <String>[
                                  if (item.views > 0)
                                    '${_fmtCount(item.views)} views',
                                  if (item.durationSec > 0)
                                    _fmtDuration(item.durationSec),
                                ].join(' · '),
                                style: const TextStyle(
                                    color: Color(0xFFD6D6D6),
                                    fontSize: 12.5)),
                          ),
                      ],
                    ),
                  ),
                ],
              );
            },
          );
        },
      ),
    );
  }
}


/// Shorts profile (old Javtiful profile): avatar, name, N SHORTS,
/// red Visit profile, Latest/Popular, 3-column grid with views +
/// duration, infinite scroll (next Javtiful page appended,
/// deduped; end only when a page adds nothing new twice).
class JavShortsProfileScreen extends StatefulWidget {
  const JavShortsProfileScreen(
      {super.key, required this.name, this.photo = ''});
  final String name;
  final String photo;
  @override
  State<JavShortsProfileScreen> createState() =>
      _JavShortsProfileState();
}

class _JavShortsProfileState extends State<JavShortsProfileScreen>
    with _GateLoad {
  List<JavItem> _items = <JavItem>[];
  bool _busy = true; // first page
  bool _loadingMore = false;
  bool _exhausted = false;
  bool _error = false;
  int _page = 0; // last page loaded
  String _sort = 'latest'; // latest | popular (API sort, refetched)
  bool _sortOpen = false;
  int _total = 0; // real API total, 0 = unknown
  String _apiPhoto = ''; // data.actress.avatar from profile API
  int _gen = 0; // sort-change race guard
  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    gateLoad(_loadFirst);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final ScrollPosition pos = _scroll.position;
    if (pos.pixels >= pos.maxScrollExtent - 900) _loadMore();
  }

  /// Few shorts = grid shorter than the screen = nothing to
  /// scroll, so the scroll listener would never fire and the
  /// footer spinner would sit forever. Fill until scrollable.
  void _maybeFill() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      if (_scroll.position.maxScrollExtent <= 900) _loadMore();
    });
  }

  Future<void> _loadFirst() async {
    final int gen = ++_gen;
    final String sort = _sort;
    if (mounted) {
      setState(() {
        _busy = true;
        _error = false;
      });
    }
    try {
      Future<List<JavItem>> once() async => _javtifulOnly(
          await fetchJavShorts(
              actress: widget.name,
              sort: sort,
              onTotal: (int t) {
                if (mounted && gen == _gen) {
                  setState(() => _total = t);
                }
              },
              onActress: (String n, String avatar) {
                if (mounted && gen == _gen && avatar.isNotEmpty) {
                  setState(() => _apiPhoto = avatar);
                }
              }).timeout(const Duration(seconds: 32),
              onTimeout: () => <JavItem>[]));
      List<JavItem> items = await once();
      if (items.isEmpty) items = await once();
      if (!mounted || gen != _gen) return;
      setState(() {
        _items = items;
        _page = 1;
        _busy = false;
        _error = items.isEmpty;
        _exhausted = items.isEmpty ||
            (_total > 0 && items.length >= _total);
      });
      _maybeFill();
    } catch (e) {
      if (kDebugMode) debugPrint('shorts profile load failed: $e');
      if (mounted && gen == _gen) {
        setState(() {
          _busy = false;
          _error = true;
        });
      }
    }
  }

  Future<void> _loadMore() async {
    if (_busy || _loadingMore || _exhausted || _error) return;
    _loadingMore = true;
    final int gen = _gen;
    final String sort = _sort;
    if (mounted) setState(() {});
    try {
      for (int attempt = 0; attempt < 2; attempt++) {
        final List<JavItem> r = await fetchJavShorts(
            actress: widget.name,
            page: _page + 1,
            sort: sort,
            onTotal: (int t) {
              if (mounted && gen == _gen) _total = t;
            }).timeout(const Duration(seconds: 32),
            onTimeout: () => <JavItem>[]);
        if (!mounted || gen != _gen) return;
        _page++;
        final Set<String> seen = _items.map((JavItem e) => e.url).toSet();
        final List<JavItem> more =
            _javtifulOnly(r).where((JavItem e) => seen.add(e.url)).toList();
        if (more.isNotEmpty) {
          setState(() {
            _items = <JavItem>[..._items, ...more];
            if (_total > 0 && _items.length >= _total) {
              _exhausted = true;
            }
          });
          if (!_exhausted) _maybeFill();
          return;
        }
      }
      // Two pages added nothing new: truly exhausted.
      if (mounted && gen == _gen) setState(() => _exhausted = true);
    } catch (e) {
      // A failed page is not the end: footer offers Retry.
      if (kDebugMode) debugPrint('shorts profile page failed: $e');
      if (mounted && gen == _gen) setState(() => _error = true);
    } finally {
      _loadingMore = false;
      if (mounted) setState(() {});
    }
  }

  // Order is the API's (sort=latest|popular refetch) — no local
  // re-sort of loaded pages reshuffling the grid under the user.
  List<JavItem> get _shown => _items;

  static String _compactViews(int v) {
    if (v >= 1000000) {
      return '${(v / 1000000).toStringAsFixed(1)}M'.replaceAll('.0M', 'M');
    }
    if (v >= 1000) {
      return '${(v / 1000).toStringAsFixed(1)}K'.replaceAll('.0K', 'K');
    }
    return '$v';
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _avatar(double radius) => _shortAvatar(
      _apiPhoto.isNotEmpty ? _apiPhoto : widget.photo, widget.name, radius,
      fallback: widget.photo);

  // Old Javtiful shorts profile (screenshots 2026-12-24): black,
  // grey back square + name + small avatar, big red-ring avatar,
  // name, count over SHORTS, red Visit profile pill, Latest
  // dropdown (Latest / Popular) at the right, tight 3-column grid.
  Widget _buildOpen(BuildContext context) {
    final List<JavItem> shown = _shown;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: DefaultTextStyle.merge(
          style: const TextStyle(color: Colors.white),
          child: CustomScrollView(
            controller: _scroll,
            slivers: <Widget>[
              SliverToBoxAdapter(
                child: Column(children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 8, 14, 0),
                    child: Row(children: <Widget>[
                      InkWell(
                        onTap: () => Navigator.of(context).maybePop(),
                        borderRadius: BorderRadius.circular(8),
                        child: Container(
                          width: 34,
                          height: 34,
                          decoration: BoxDecoration(
                            color: const Color(0xFF4A4A4A),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: const Icon(Icons.chevron_left,
                              color: Colors.white, size: 22),
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Text(widget.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 19, fontWeight: FontWeight.w800)),
                      ),
                      _avatar(19),
                    ]),
                  ),
                  const SizedBox(height: 26),
                  _avatar(58),
                  const SizedBox(height: 14),
                  Text(widget.name,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                          fontSize: 26, fontWeight: FontWeight.w900)),
                  const SizedBox(height: 12),
                  // Real API total when given; else the honest
                  // loaded count — never a fake growing "N+".
                  if (_busy && _total == 0 && _items.isEmpty)
                    const SizedBox(
                        height: 25,
                        child: Center(
                            child: SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2.4,
                                    color: Colors.white))))
                  else
                    Text(
                        _compactViews(_total > _items.length
                            ? _total
                            : _items.length),
                        style: const TextStyle(
                            fontSize: 21, fontWeight: FontWeight.w900)),
                  const Text('SHORTS',
                      style: TextStyle(
                          color: Color(0xFF9A9A9A),
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.6)),
                  const SizedBox(height: 18),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFFE50914),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 54, vertical: 14),
                      shape: const StadiumBorder(),
                    ),
                    // Star profile in JAV theme, never generic.
                    onPressed: () => pushOnce(
                        context,
                        opaqueRoute<void>((_) => ActressProfileScreen(
                                name: widget.name,
                                javTheme: true,
                                // The photo this profile already
                                // shows: dropping it made the star
                                // profile open on a letter disc
                                // ("O" for Ono Yuuko, video 22:36).
                                photo: _apiPhoto.isNotEmpty
                                    ? _apiPhoto
                                    : widget.photo))),
                    child: const Text('Visit profile ›',
                        style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w800)),
                  ),
                  const SizedBox(height: 22),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: <Widget>[
                        InkWell(
                          onTap: () =>
                              setState(() => _sortOpen = !_sortOpen),
                          borderRadius: BorderRadius.circular(99),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 18, vertical: 10),
                            decoration: BoxDecoration(
                              color: const Color(0xFF1A1A1A),
                              borderRadius: BorderRadius.circular(99),
                              border: Border.all(color: Colors.white24),
                            ),
                            child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  Text(
                                      _sort == 'popular'
                                          ? 'Popular'
                                          : 'Latest',
                                      style: const TextStyle(
                                          fontSize: 15,
                                          fontWeight: FontWeight.w700)),
                                  const SizedBox(width: 8),
                                  Icon(
                                      _sortOpen
                                          ? Icons.keyboard_arrow_up
                                          : Icons.keyboard_arrow_down,
                                      color: Colors.white,
                                      size: 20),
                                ]),
                          ),
                        ),
                        if (_sortOpen)
                          Container(
                            width: 190,
                            margin: const EdgeInsets.only(top: 8),
                            padding: const EdgeInsets.all(6),
                            decoration: BoxDecoration(
                              color: const Color(0xFF1D1026),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(color: Colors.white12),
                            ),
                            child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  for (final List<String> t
                                      in const <List<String>>[
                                    <String>['latest', 'Latest'],
                                    <String>['popular', 'Popular'],
                                  ])
                                    InkWell(
                                      onTap: () {
                                        if (_sort == t[0]) {
                                          setState(() => _sortOpen = false);
                                          return;
                                        }
                                        // Popular refetches page 1
                                        // with sort=popular (old).
                                        setState(() {
                                          _sort = t[0];
                                          _sortOpen = false;
                                          _items = <JavItem>[];
                                          _page = 0;
                                          _total = 0;
                                          _exhausted = false;
                                          _error = false;
                                        });
                                        _loadFirst();
                                      },
                                      borderRadius:
                                          BorderRadius.circular(10),
                                      child: Container(
                                        width: double.infinity,
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 14, vertical: 11),
                                        decoration: BoxDecoration(
                                          color: _sort == t[0]
                                              ? const Color(0xFF4A0E18)
                                              : Colors.transparent,
                                          borderRadius:
                                              BorderRadius.circular(10),
                                          border: Border.all(
                                              color: _sort == t[0]
                                                  ? const Color(0xFFE50914)
                                                  : Colors.transparent),
                                        ),
                                        child: Text(t[1],
                                            style: const TextStyle(
                                                fontSize: 15.5,
                                                fontWeight:
                                                    FontWeight.w700)),
                                      ),
                                    ),
                                ]),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                ]),
              ),
              if (_busy)
                const SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (shown.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(
                    child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(_error
                              ? 'Shorts could not load'
                              : 'No shorts yet'),
                          TextButton(
                              onPressed: _loadFirst,
                              child: const Text('Retry')),
                        ]),
                  ),
                )
              else ...<Widget>[
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 4, 4),
                  sliver: SliverGrid.builder(
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 3,
                      crossAxisSpacing: 4,
                      mainAxisSpacing: 4,
                      childAspectRatio: 0.62,
                    ),
                    itemCount: shown.length,
                    itemBuilder: (BuildContext c, int i) {
                      final JavItem item = shown[i];
                      return InkWell(
                        onTap: () => pushOnce(
                            context,
                            opaqueRoute<void>((_) => JavShortsScreen(
                                      actress: widget.name,
                                      initialItems: shown,
                                      startIndex: i,
                                      growStartPage: _page < 1 ? 1 : _page,
                                      growSort: _sort,
                                    ))),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: Stack(fit: StackFit.expand, children: <Widget>[
                            _itemPoster(item, cacheWidth: 300),
                            const Positioned(
                              left: 0,
                              right: 0,
                              bottom: 0,
                              height: 56,
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: <Color>[
                                      Colors.transparent,
                                      Color(0x99000000),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            Positioned(
                              left: 6,
                              right: 6,
                              bottom: 5,
                              child: Row(children: <Widget>[
                                if (item.views > 0) ...<Widget>[
                                  const Icon(Icons.play_arrow,
                                      color: Colors.white, size: 14),
                                  const SizedBox(width: 2),
                                  Text(_compactViews(item.views),
                                      style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w800)),
                                ],
                                const Spacer(),
                                if (item.durationSec > 0)
                                  Text(_fmtDuration(item.durationSec),
                                      style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w800)),
                              ]),
                            ),
                          ]),
                        ),
                      );
                    },
                  ),
                ),
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 18),
                    child: Center(
                      child: _error
                          ? TextButton.icon(
                              onPressed: () {
                                setState(() => _error = false);
                                _loadMore();
                              },
                              icon: const Icon(Icons.refresh, size: 16),
                              label: const Text('Retry loading more'),
                            )
                          : _exhausted
                              ? const Text('End of shorts',
                                  style: TextStyle(color: Colors.white54))
                              : const SizedBox(
                                  width: 24,
                                  height: 24,
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2.4)),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Shorts library (old hamburger menu): Following / Saved / Liked.
/// Follow, bookmark and heart persist locally (LocalMarks +
/// ShortsMeta bridge prefs); tap a short = reel at that short,
/// tap a followed actress = her shorts profile. Honest empty
/// states, no fake rows.
class JavShortsLibraryScreen extends StatefulWidget {
  const JavShortsLibraryScreen({super.key, this.initialTab = 'saved'});
  final String initialTab; // following | saved | liked
  @override
  State<JavShortsLibraryScreen> createState() =>
      _JavShortsLibraryState();
}

class _JavShortsLibraryState extends State<JavShortsLibraryScreen> {
  late String _tab = widget.initialTab;

  @override
  void initState() {
    super.initState();
    ShortsMeta.load().then((_) {
      if (mounted) setState(() {});
    });
  }

  static String _compact(int v) {
    if (v >= 1000000) {
      return '${(v / 1000000).toStringAsFixed(1)}M'.replaceAll('.0M', 'M');
    }
    if (v >= 1000) {
      return '${(v / 1000).toStringAsFixed(1)}K'.replaceAll('.0K', 'K');
    }
    return '$v';
  }

  Widget _empty(String text) => Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Text(text,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Color(0xFF9A9A9A), fontSize: 14)),
        ),
      );

  Widget _followingBody() {
    final List<String> names = actressSaved.ids.value.toList()
      ..sort((String a, String b) =>
          ((ShortsMeta.following[b]?['at'] as num?) ?? 0)
              .compareTo((ShortsMeta.following[a]?['at'] as num?) ?? 0));
    if (names.isEmpty) {
      return _empty(
          'No one followed yet — tap Follow on a short and she will be here.');
    }
    return ListView.builder(
      itemCount: names.length,
      itemBuilder: (BuildContext c, int i) {
        final String name = names[i];
        final Map<String, dynamic> m =
            ShortsMeta.following[name] ?? <String, dynamic>{};
        final String photo = '${m['photo'] ?? ''}';
        final String handle = '${m['handle'] ?? ''}'.isEmpty
            ? name
                .toLowerCase()
                .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
                .replaceAll(RegExp(r'^-+|-+$'), '')
            : '${m['handle']}';
        return ListTile(
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          leading: _shortAvatar(photo, name, 26),
          title: Text(name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w800)),
          subtitle: Text('@$handle',
              style: const TextStyle(color: Color(0xFF9A9A9A))),
          // Old Following rows: tap = her Shorts profile, no
          // unfollow button here (unfollow via reel Follow toggle).
          trailing: const Icon(Icons.chevron_right, color: Colors.white54),
          onTap: () => pushOnce(
              context,
              opaqueRoute<void>((_) =>
                      JavShortsProfileScreen(name: name, photo: photo))),
        );
      },
    );
  }

  Widget _gridBody(LocalMarks marks, String emptyText) {
    final List<JavItem> items = ShortsMeta.listFor(marks);
    if (items.isEmpty) return _empty(emptyText);
    return GridView.builder(
      padding: const EdgeInsets.all(4),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        crossAxisSpacing: 4,
        mainAxisSpacing: 4,
        childAspectRatio: 0.62,
      ),
      itemCount: items.length,
      itemBuilder: (BuildContext c, int i) {
        final JavItem item = items[i];
        return InkWell(
          onTap: () => pushOnce(
              context,
              opaqueRoute<void>((_) => JavShortsScreen(
                      initialItems: items, startIndex: i, finite: true))),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: Stack(fit: StackFit.expand, children: <Widget>[
              if (item.poster.isEmpty)
                const DecoratedBox(
                  decoration: BoxDecoration(color: Color(0xFF262626)),
                  child: Center(
                      child: Icon(Icons.play_circle_outline,
                          color: Colors.white54, size: 34)),
                )
              else
                _itemPoster(item, cacheWidth: 300),
              const Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: 56,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: <Color>[
                        Colors.transparent,
                        Color(0x99000000),
                      ],
                    ),
                  ),
                ),
              ),
              Positioned(
                left: 6,
                right: 6,
                bottom: 5,
                child: Row(children: <Widget>[
                  if (item.views > 0) ...<Widget>[
                    const Icon(Icons.play_arrow,
                        color: Colors.white, size: 14),
                    const SizedBox(width: 2),
                    Text(_compact(item.views),
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w800)),
                  ],
                  const Spacer(),
                  if (item.durationSec > 0)
                    Text(_fmtDuration(item.durationSec),
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w800)),
                ]),
              ),
              Positioned(
                right: 2,
                top: 2,
                child: IconButton(
                  tooltip: marks == shortSaved ? 'Remove saved' : 'Remove liked',
                  icon: Icon(
                      marks == shortSaved
                          ? Icons.bookmark
                          : Icons.favorite,
                      color: const Color(0xFFFF2436),
                      size: 20),
                  onPressed: () async {
                    await marks.toggle(item.url);
                    await ShortsMeta.rememberItem(item);
                  },
                ),
              ),
            ]),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) => _gateGuard(() {
        return Scaffold(
          backgroundColor: Colors.black,
          appBar: AppBar(
            backgroundColor: Colors.black,
            foregroundColor: Colors.white,
            elevation: 0,
            title: const Text('My Shorts',
                style: TextStyle(fontWeight: FontWeight.w900)),
          ),
          body: ListenableBuilder(
            listenable: Listenable.merge(<Listenable>[
              actressSaved.ids,
              shortSaved.ids,
              shortLiked.ids,
              ShortsMeta.tick,
            ]),
            builder: (BuildContext c, Widget? child) =>
                Column(children: <Widget>[
              // Old My Shorts header: ▶ avatar, name, 3 live stats.
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                child: Row(children: <Widget>[
                  Container(
                    width: 52,
                    height: 52,
                    decoration: const BoxDecoration(
                        color: Color(0xFFE50914), shape: BoxShape.circle),
                    child: const Icon(Icons.play_arrow,
                        color: Colors.white, size: 30),
                  ),
                  const SizedBox(width: 14),
                  const Expanded(
                    child: Text('My Shorts',
                        style: TextStyle(
                            color: Colors.white,
                            fontSize: 21,
                            fontWeight: FontWeight.w900)),
                  ),
                  for (final List<dynamic> st in <List<dynamic>>[
                    <dynamic>['Saved', shortSaved.ids.value.length],
                    <dynamic>['Liked', shortLiked.ids.value.length],
                    <dynamic>['Following', actressSaved.ids.value.length],
                  ])
                    Padding(
                      padding: const EdgeInsets.only(left: 18),
                      child: Column(children: <Widget>[
                        Text('${st[1]}',
                            style: const TextStyle(
                                color: Colors.white,
                                fontSize: 17,
                                fontWeight: FontWeight.w900)),
                        Text('${st[0]}',
                            style: const TextStyle(
                                color: Color(0xFF9A9A9A), fontSize: 11)),
                      ]),
                    ),
                ]),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                child: Row(children: <Widget>[
                  for (final List<dynamic> t in <List<dynamic>>[
                    <dynamic>['saved', 'Saved', shortSaved.ids.value.length],
                    <dynamic>['liked', 'Liked', shortLiked.ids.value.length],
                    <dynamic>[
                      'following',
                      'Following',
                      actressSaved.ids.value.length
                    ],
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        label: Text('${t[1]} ${t[2]}'),
                        selected: _tab == t[0],
                        selectedColor: const Color(0xFFE50914),
                        backgroundColor: const Color(0xFF1A1A1A),
                        labelStyle: TextStyle(
                            color: _tab == t[0]
                                ? Colors.white
                                : const Color(0xFFC9C9C9),
                            fontWeight: FontWeight.w800),
                        side: const BorderSide(color: Colors.white24),
                        onSelected: (_) =>
                            setState(() => _tab = '${t[0]}'),
                      ),
                    ),
                ]),
              ),
              Expanded(
                child: _tab == 'following'
                    ? _followingBody()
                    : _tab == 'saved'
                        ? _gridBody(shortSaved,
                            'No saved shorts yet — tap Save (bookmark) on a short and it will be here.')
                        : _gridBody(shortLiked,
                            'No liked shorts yet — tap the heart on a short and it will be here.'),
              ),
            ]),
          ),
        );
      });
}

/// Old Shorts search page: client-side filter over the Javtiful
/// feed (title/code/handle/actress/tags), auto-loading feed pages
/// until >=12 matches (max 6 pages) or the feed ends. Empty query
/// = plain feed grid, infinite scroll. Tap = reel over the
/// filtered list (finite) or the feed (grows).
class JavShortsSearchScreen extends StatefulWidget {
  const JavShortsSearchScreen(
      {super.key, this.initialQuery = '', this.seed = const <JavItem>[]});
  final String initialQuery;
  final List<JavItem> seed;
  @override
  State<JavShortsSearchScreen> createState() => _JavShortsSearchState();
}

class _JavShortsSearchState extends State<JavShortsSearchScreen>
    with _GateLoad {
  late final TextEditingController _box =
      TextEditingController(text: widget.initialQuery);
  final ScrollController _scroll = ScrollController();
  List<JavItem> _feed = <JavItem>[];
  bool _busy = true;
  bool _loading = false;
  bool _end = false;
  int _feedPage = 0; // last feed page fetched
  int _stale = 0; // pages that added nothing new
  int _gen = 0;
  Timer? _debounce;

  String get _q =>
      _box.text.trim().toLowerCase().replaceFirst(RegExp(r'^#+'), '');

  bool _matches(JavItem it) {
    final String q = _q;
    if (q.isEmpty) return true;
    final String hay = <String>[
      it.title,
      it.code,
      it.actSlug,
      it.actName,
      it.shortCaption,
      for (final String t in it.shortTags) '#$t $t',
    ].join(' ').toLowerCase();
    return hay.contains(q);
  }

  List<JavItem> get _shown => _feed.where(_matches).toList();

  @override
  void initState() {
    super.initState();
    final Set<String> seen = <String>{};
    _feed = _javtifulOnly(widget.seed)
        .where((JavItem e) => seen.add(e.url))
        .toList();
    _scroll.addListener(_onScroll);
    gateLoad(_start);
  }

  @override
  void dispose() {
    _gen++;
    _debounce?.cancel();
    _scroll.dispose();
    _box.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final ScrollPosition pos = _scroll.position;
    if (pos.pixels >= pos.maxScrollExtent - 700) _loadMoreFeed();
  }

  Future<void> _start() async {
    await _loadMoreFeed();
    if (mounted) setState(() => _busy = false);
    _ensureMatches();
  }

  /// One more feed page, deduped. Returns new items added.
  Future<int> _loadMoreFeed() async {
    if (_loading || _end) return 0;
    _loading = true;
    if (mounted) setState(() {});
    try {
      final List<JavItem> r =
          _javtifulOnly(await fetchJavShorts(page: _feedPage + 1));
      // Feed pages are query-independent: a query typed mid-fetch
      // must not discard the page or stall _ensureMatches.
      if (!mounted) return 0;
      _feedPage++;
      final Set<String> seen = _feed.map((JavItem e) => e.url).toSet();
      final List<JavItem> more =
          r.where((JavItem e) => seen.add(e.url)).toList();
      if (more.isEmpty) {
        if (++_stale >= 2) _end = true;
      } else {
        _stale = 0;
        setState(() => _feed = <JavItem>[..._feed, ...more]);
      }
      return more.length;
    } catch (e) {
      if (kDebugMode) debugPrint('shorts search feed failed: $e');
      return 0;
    } finally {
      _loading = false;
      if (mounted) setState(() {});
    }
  }

  /// Old search: keep loading feed pages (max 6) until at least
  /// 12 matches are on screen or the feed is exhausted.
  Future<void> _ensureMatches() async {
    final int gen = _gen;
    for (int n = 0; n < 6; n++) {
      if (!mounted || gen != _gen || _q.isEmpty || _end) return;
      if (_shown.length >= 12) return;
      await _loadMoreFeed();
    }
  }

  void _onQuery(String v) {
    _gen++;
    setState(() {});
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 450), _ensureMatches);
  }

  void _navGo(String dest) {
    final NavigatorState nav = Navigator.of(context);
    if (dest == 'shorts') {
      nav.pushReplacement(opaqueRoute<void>((_) => const JavShortsScreen()));
    } else if (dest == 'profile') {
      pushOnce(
          context,
          opaqueRoute<void>((_) =>
                  const JavShortsLibraryScreen(initialTab: 'saved')));
    } else {
      nav.pushReplacement(opaqueRoute<void>((_) => JavHubScreen(initialSection: dest)));
    }
  }

  Widget _navItem(IconData icon, String label, String dest,
          {bool active = false}) =>
      Expanded(
        child: InkWell(
          onTap: active ? null : () => _navGo(dest),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 7),
            child: Column(mainAxisSize: MainAxisSize.min, children: <Widget>[
              Icon(icon,
                  color: active ? const Color(0xFFE50914) : Colors.white70,
                  size: 22),
              Text(label,
                  style: TextStyle(
                      color:
                          active ? const Color(0xFFE50914) : Colors.white70,
                      fontSize: 11,
                      fontWeight: FontWeight.w700)),
            ]),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) => _gateGuard(() {
        final List<JavItem> shown = _shown;
        return Scaffold(
          backgroundColor: Colors.black,
          appBar: AppBar(
            backgroundColor: Colors.black,
            foregroundColor: Colors.white,
            elevation: 0,
            title: const Text('Shorts',
                style: TextStyle(fontWeight: FontWeight.w900)),
          ),
          bottomNavigationBar: SafeArea(
            child: Container(
              color: const Color(0xFF0D0D0D),
              child: Row(children: <Widget>[
                _navItem(Icons.home_outlined, 'Home', 'home'),
                _navItem(Icons.play_circle_outline, 'Videos', 'videos'),
                _navItem(Icons.swipe_vertical_outlined, 'Shorts', 'shorts',
                    active: true),
                _navItem(Icons.grid_view_outlined, 'Browse', 'browse'),
                _navItem(Icons.person_outline, 'Profile', 'profile'),
              ]),
            ),
          ),
          body: Column(children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 4, 14, 10),
              child: TextField(
                controller: _box,
                autofocus: widget.initialQuery.isEmpty,
                style: const TextStyle(color: Colors.white),
                onChanged: _onQuery,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  hintText: 'Search shorts, actress, code…',
                  hintStyle: const TextStyle(color: Color(0xFF9A9A9A)),
                  prefixIcon: const Icon(Icons.search, color: Colors.white70),
                  filled: true,
                  fillColor: const Color(0xFF1E1E1E),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(99),
                      borderSide: BorderSide.none),
                ),
              ),
            ),
            Expanded(
              child: _busy && shown.isEmpty
                  ? const Center(child: CircularProgressIndicator())
                  : shown.isEmpty
                      ? Center(
                          child: Text(
                              _loading ? 'Loading…' : 'Nothing found.',
                              style: const TextStyle(
                                  color: Color(0xFF9A9A9A), fontSize: 14)))
                      : GridView.builder(
                          controller: _scroll,
                          padding: const EdgeInsets.all(4),
                          gridDelegate:
                              const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 3,
                            crossAxisSpacing: 4,
                            mainAxisSpacing: 4,
                            childAspectRatio: 0.62,
                          ),
                          itemCount: shown.length,
                          itemBuilder: (BuildContext c, int i) {
                            final JavItem item = shown[i];
                            return InkWell(
                              onTap: () => pushOnce(
                                  context,
                                  opaqueRoute<void>((_) => JavShortsScreen(
                                            initialItems: shown,
                                            startIndex: i,
                                            finite: _q.isNotEmpty,
                                          ))),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(6),
                                child: Stack(
                                    fit: StackFit.expand,
                                    children: <Widget>[
                                      _itemPoster(item, cacheWidth: 300),
                                      const Positioned(
                                        left: 0,
                                        right: 0,
                                        bottom: 0,
                                        height: 56,
                                        child: DecoratedBox(
                                          decoration: BoxDecoration(
                                            gradient: LinearGradient(
                                              begin: Alignment.topCenter,
                                              end: Alignment.bottomCenter,
                                              colors: <Color>[
                                                Colors.transparent,
                                                Color(0x99000000),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                      Positioned(
                                        left: 6,
                                        right: 6,
                                        bottom: 5,
                                        child: Row(children: <Widget>[
                                          if (item.views > 0) ...<Widget>[
                                            const Icon(Icons.play_arrow,
                                                color: Colors.white, size: 14),
                                            const SizedBox(width: 2),
                                            Text(
                                                item.views >= 1000
                                                    ? '${(item.views / 1000).toStringAsFixed(1)}K'
                                                        .replaceAll('.0K', 'K')
                                                    : '${item.views}',
                                                style: const TextStyle(
                                                    color: Colors.white,
                                                    fontSize: 11.5,
                                                    fontWeight:
                                                        FontWeight.w800)),
                                          ],
                                          const Spacer(),
                                          if (item.durationSec > 0)
                                            Text(
                                                _fmtDuration(
                                                    item.durationSec),
                                                style: const TextStyle(
                                                    color: Colors.white,
                                                    fontSize: 11.5,
                                                    fontWeight:
                                                        FontWeight.w800)),
                                        ]),
                                      ),
                                    ]),
                              ),
                            );
                          },
                        ),
            ),
            if (_loading && shown.isNotEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 10),
                child: SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(strokeWidth: 2.4)),
              ),
          ]),
        );
      });
}


// ---------------------------------------------------------------- JAV AI

/// Animated typing indicator: a real AI answer takes a few seconds;
/// showing "ভাবছি…" with moving dots makes the wait read as thinking,
/// not as a frozen/canned reply (Ruposh 2026-12-24).
class _TypingDots extends StatefulWidget {
  const _TypingDots({required this.label});
  final String label;
  @override
  State<_TypingDots> createState() => _TypingDotsState();
}

class _TypingDotsState extends State<_TypingDots>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1200))
    ..repeat();
  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: _c,
        builder: (BuildContext context, Widget? _) {
          final int lit = (_c.value * 3).floor() % 3;
          return Text(
            '${widget.label}${'.' * (lit + 1)}',
            style: const TextStyle(fontStyle: FontStyle.italic),
          );
        },
      );
}

class JavAiScreen extends StatefulWidget {
  const JavAiScreen({super.key});
  @override
  State<JavAiScreen> createState() => _JavAiState();
}

class _JavAiState extends State<JavAiScreen> with _GateLoad {
  final TextEditingController _box = TextEditingController();
  final ScrollController _scroll = ScrollController();
  final List<Map<String, dynamic>> _chat = <Map<String, dynamic>>[];
  bool _busy = false;
  // Chat generation: + (new chat) bumps it, so a reply/restore
  // still in flight for the old chat can never land in the new one.
  int _gen = 0;
  // Stars matching index, rebuilt only when fetchStars hands back
  // a different list object (seed -> Worker merge), never per
  // message: per-star lowercase name/aliases + their tokens, and
  // token -> star indexes, so a message scores only the handful
  // of candidates its words can hit instead of split/RegExp/
  // contains over all ~50k stars on the UI isolate (must-fix 11).
  static List<StarItem>? _starHayFor;
  static List<List<String>> _starParts = <List<String>>[];
  static List<List<String>> _starNameTokens = <List<String>>[];
  static List<List<String>> _starAliasTokens = <List<String>>[];
  static Map<String, List<int>> _starTokenIndex =
      <String, List<int>>{};
  static int _starIndexSeq = 0;
  static int _srcTotalFor = -1;
  static int _srcTotal = 0;

  // Greeting/taglines follow the UI language (92): the old
  // greeting mixed Bangla with English words in every UI.
  List<String> get _taglines => <String>[
        _uiText('What kind of video are you looking for?',
            'কী ধরনের ভিডিও খুঁজছো, বলো তো?',
            'どんな動画を探してる？'),
        _uiText('Tell me an actress name and I will bring her videos',
            'অভিনেত্রীর নাম বললেই তার ভিডিও এনে দিচ্ছি',
            '女優の名前を言えば動画を持ってくるよ'),
        _uiText('Want uncensored? Just say so',
            'আনসেন্সরড চাইলে শুধু বলো', '無修正が欲しければ言って'),
        _uiText('Know the code? Just give me the code',
            'কোড জানা থাকলে কোডটাই দাও',
            'コードが分かればコードだけちょうだい'),
      ];

  List<String> get _chips => <String>[
        _uiText('Suggest uncensored videos', 'আনসেন্সরড সাজেস্ট করো',
            '無修正をおすすめして'),
        _uiText('Suggest married wife videos', 'বিবাহিত স্ত্রীর ভিডিও দাও',
            '人妻の動画をおすすめして'),
        _uiText('Suggest big bust actress videos',
            'বড় বুকের অভিনেত্রীর ভিডিও দাও', '巨乳女優の動画をおすすめして'),
        _uiText('Surprise me', 'চমকে দাও', 'おまかせでおすすめして'),
      ];

  Map<String, dynamic> _greeting() {
    final List<String> lines = _taglines;
    return <String, dynamic>{
      'r': 'm',
      't': '${_uiText('Hi Ruposh!', 'হাই Ruposh!', 'やあ Ruposh!')} '
          '${lines[DateTime.now().minute % lines.length]}',
      'cards': <JavItem>[],
    };
  }

  /// Top-right + : fresh chat. Old history pref cleared, any
  /// in-flight reply for the old chat is gen-guarded out.
  void _newChat() {
    _gen++;
    _box.clear();
    setState(() {
      _busy = false;
      _chat
        ..clear()
        ..add(_greeting());
    });
    setPref('javAiHistory', '');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) _scroll.jumpTo(0);
    });
  }

  @override
  void initState() {
    super.initState();
    _chat.add(_greeting());
    gateLoad(() {
      _restore();
      JavCatalogue.instance.load();
    });
  }

  Future<void> _restore() async {
    final int gen = _gen;
    try {
      final String? saved = await getPref('javAiHistory');
      if (saved == null || saved.isEmpty) return;
      final List<dynamic> list = jsonDecode(saved) as List<dynamic>;
      if (!mounted || gen != _gen) return;
      setState(() {
        // Sent before the restore landed: history is inserted after
        // the greeting, before the new messages. Dropping it let
        // _save overwrite the saved history with only the new chat.
        final List<Map<String, dynamic>> restored =
            <Map<String, dynamic>>[];
        for (final dynamic e in list) {
          if (e is Map) {
            final String text = '${e['t']}';
            // Saved history includes the greeting; skip it or every
            // restart stacks another greeting into the 40-message cap.
            if (e['r'] == 'm' &&
                (text.startsWith('হাই Ruposh!') ||
                    text.startsWith('Hi Ruposh!') ||
                    text.startsWith('やあ Ruposh!'))) {
              continue;
            }
            restored.add(<String, dynamic>{
              'r': '${e['r']}',
              't': text,
              'cards': <JavItem>[],
            });
          }
        }
        _chat.insertAll(_chat.isEmpty ? 0 : 1, restored);
      });
    } catch (e) {
      if (kDebugMode) debugPrint('JAV AI history restore failed: $e');
    }
  }

  Future<void> _save() async {
    final List<Map<String, String>> out = _chat
        .map((Map<String, dynamic> m) =>
            <String, String>{'r': '${m['r']}', 't': '${m['t']}'})
        .toList();
    await setPref('javAiHistory',
        jsonEncode(out.length > 40 ? out.sublist(out.length - 40) : out));
  }

  @override
  void dispose() {
    _box.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _send(String raw) async {
    final String q = raw.trim();
    if (q.isEmpty || _busy || !AdultGate.open) return;
    _box.clear();
    final int gen = _gen;
    setState(() {
      _chat.add(<String, dynamic>{'r': 'u', 't': q, 'cards': <JavItem>[]});
      _busy = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
    try {
      await _sendInner(q, gen);
    } catch (e) {
      if (kDebugMode) debugPrint('JAV AI send failed: $e');
      if (mounted && gen == _gen) {
        setState(() {
          _busy = false;
          _chat.add(<String, dynamic>{
            'r': 'm',
            't': _uiText('Could not bring an answer. Try again.',
                'উত্তর আনা গেল না। আবার চেষ্টা করো।',
                '答えを持ってこられなかった。もう一度試して。'),
            'cards': <JavItem>[],
          });
        });
      }
    }
  }

  Future<void> _sendInner(String q, int gen) async {
    await JavCatalogue.instance.load();
    final JavCatalogue cat = JavCatalogue.instance;
    // Verified evidence first: only catalogue codes may become cards.
    final bool greeting = RegExp(
            r'^(hi|hello|hey|হাই|হ্যালো|আসসালামু|কেমন আছো)[\s!.]*$',
            caseSensitive: false)
        .hasMatch(q);
    // (7) Bound what retrieval scans: a pasted mega-message must
    // not make every word/phrase check walk the whole paste.
    // The full q still goes to the AI/history; only scanning is
    // capped (first 600 runes carry the ask in practice).
    final String scanQ = q.runes.length > 600
        ? String.fromCharCodes(q.runes.take(600))
        : q;
    final String ql = scanQ.toLowerCase();
    // (4) ONE uncensored intent for every evidence path (early,
    // theme, star, pool). The old wantUnc2 missed 'no mosaic' /
    // 'মোজাইক নেই', so theme/star evidence ignored those asks.
    final bool wantUnc = ql.contains('uncensored') ||
        scanQ.contains('আনসেন্সর') ||
        scanQ.contains('無修正') ||
        ql.contains('no mosaic') ||
        ql.contains('no-mosaic') ||
        scanQ.contains('মোজাইক নেই') ||
        scanQ.contains('মোজাইক ছাড়া');
    // Exact codes named anywhere in the ask (compare asks:
    // "Meguri vs START-255 konta best"), capped at 3. Reserved
    // in the evidence merge (6) instead of being pushed out by
    // theme/star fills, and never uncensored-filtered away: the
    // user named that code, the packet states its real status.
    final List<JavItem> exactItems = <JavItem>[];
    if (!greeting) {
      final Set<String> exactSeen = <String>{};
      void addExact(JavItem? it) {
        if (it != null &&
            exactItems.length < 3 &&
            exactSeen.add(it.code)) {
          exactItems.add(it);
        }
      }

      addExact(cat.exact(scanQ));
      for (final String tok
          in scanQ.split(RegExp(r'\s+')).take(48)) {
        if (exactItems.length >= 3) break;
        if (tok.length >= 5 &&
            (tok.contains('-') ||
                RegExp(r'^[A-Za-z]{2,}\d{2,}').hasMatch(tok))) {
          addExact(cat.exact(tok));
        }
      }
      for (final RegExpMatch m in RegExp(
              r'\b([A-Za-z][A-Za-z0-9]{1,14}-\d[0-9_-]*|\d{6}-\d{2,3})\b')
          .allMatches(scanQ)) {
        if (exactItems.length >= 3) break;
        addExact(cat.exact(m.group(1) ?? ''));
      }
    }
    List<JavItem> evidence = <JavItem>[];
    if (!greeting) {
      // Bangla/type requests ("Uncensored সাজেস্ট করো", married wife)
      // match no English catalogue title, so evidence was empty and
      // the model refused with nothing verified to fall back on.
      // Build evidence from the catalogue itself for those intents.
      // (4) Filter BEFORE the take: uncensored asks fetch a wide
      // pool first, so six censored head rows cannot empty it.
      evidence = exactItems.isNotEmpty
          ? <JavItem>[...exactItems]
          : cat
              .search(scanQ, limit: wantUnc ? 400 : 6)
              .where((JavItem i) => !wantUnc || i.isUncensored)
              .take(6)
              .toList();
      if (exactItems.isEmpty &&
          evidence.isEmpty &&
          (ql.contains('married') || ql.contains('wife') ||
              scanQ.contains('বউ') || scanQ.contains('স্ত্রী'))) {
        evidence = cat
            .search('married wife', limit: wantUnc ? 400 : 6)
            .where((JavItem i) => !wantUnc || i.isUncensored)
            .take(6)
            .toList();
        if (evidence.isEmpty) {
          evidence = cat
              .search('housewife', limit: wantUnc ? 400 : 6)
              .where((JavItem i) => !wantUnc || i.isUncensored)
              .take(6)
              .toList();
        }
      }
      final bool askedType = RegExp(
              r'দাও|দেখাও|সাজেস্ট|চমক|suggest|recommend|surprise|ভিডিও|code|কোড|খুঁজ|uncensored|আনসেন্সর|no[ -]mosaic|মোজাইক নেই|মোজাইক ছাড়া|おすすめ|動画|無修正',
              caseSensitive: false)
          .hasMatch(scanQ);
      if (exactItems.isEmpty &&
          evidence.length < 6 &&
          askedType &&
          cat.items.isNotEmpty) {
        // Verified pool: proven-uncensored when asked, else any;
        // most sources first (likeliest to play), rotated by chat
        // length so repeat asks do not return the same six.
        // (7) Sliced top-60 scan: the old code built + sorted a
        // list of the whole 96k catalogue on the UI isolate.
        // Uncensored filter runs during the scan, before any
        // limit, so the pool is non-empty whenever proven-
        // uncensored rows exist at all (4).
        final List<JavItem> pool = <JavItem>[];
        for (int idx = 0; idx < cat.items.length; idx++) {
          final JavItem i = cat.items[idx];
          if (!wantUnc || i.isUncensored) {
            if (pool.length < 60 ||
                i.sources.length > pool.last.sources.length) {
              int at = pool.length;
              while (at > 0 &&
                  pool[at - 1].sources.length < i.sources.length) {
                at--;
              }
              pool.insert(at, i);
              if (pool.length > 60) pool.removeLast();
            }
          }
          if (idx % 4000 == 3999) {
            await Future<void>.delayed(Duration.zero);
            if (gen != _gen) return;
          }
        }
        if (pool.isNotEmpty) {
          final int start =
              (_chat.length * 6) % pool.length;
          final Set<String> have = <String>{
            for (final JavItem i in evidence) i.code
          };
          for (int k = 0;
              k < pool.length && evidence.length < 6;
              k++) {
            final JavItem i = pool[(start + k) % pool.length];
            if (have.add(i.code)) evidence.add(i);
          }
        }
      }
    }
    // Full-access retrieval (Ruposh 2026-12-26): the packet is
    // built by searching the WHOLE JAV catalogue + Stars seed for
    // this question (theme words, actress/star name+aliases,
    // studio/prefix), so the AI answers from app data instead of
    // "catalogue-এ পাইনি". Cards stay catalogue-only.
    final String ql2 = ql;
    // (7) Cap scanned words: candidate/prefix work is per word.
    final Set<String> qWords = ql2
        .split(RegExp(r'[^a-z0-9]+'))
        .where((String w) => w.isNotEmpty)
        .take(48)
        .toSet();
    // Theme words: cat.search needs every word in one title, so
    // "mother and teacher" found nothing. Search each theme term
    // (Bangla/Roman mapped) and rank by term hits + sources.
    const Map<String, String> themeMap = <String, String>{
      'mother': 'mother', 'mom': 'mother', 'teacher': 'teacher',
      'wife': 'wife', 'married': 'married', 'sister': 'sister',
      'aunt': 'aunt', 'nurse': 'nurse', 'maid': 'maid',
      'student': 'student', 'office': 'office', 'boss': 'boss',
      'neighbor': 'neighbor', 'neighbour': 'neighbor',
      'daughter': 'daughter', 'widow': 'widow',
      'lesbian': 'lesbian', 'massage': 'massage',
      'bath': 'bath', 'onsen': 'onsen', 'uniform': 'uniform',
      'glasses': 'glasses', 'big': 'big', 'bust': 'bust',
      'tits': 'tits', 'ass': 'ass', 'mature': 'mature',
      'young': 'young', 'first': 'first', 'virgin': 'virgin',
      'cheating': 'cheating', 'affair': 'affair',
    };
    // Bangla theme words match as standalone tokens (plus common
    // case suffixes: মাকে/মায়ের, শিক্ষকের, বউয়ের...), never as a
    // substring: a bare contains-মা fired on তোমার/আমার/মানে, so
    // almost every Bangla message pulled mother evidence (9).
    final Set<String> bnTokens = scanQ
        .split(RegExp(r'[\s,।.!?;:()\[\]{}"“”‘’/\\|_-]+'))
        .where((String t) => t.isNotEmpty)
        .toSet();
    bool bnHas(String word) {
      const Set<String> suffixes = <String>{
        'কে', 'র', 'য়ের', 'এর', 'ের', 'দের', 'দেরকে', 'সহ', 'ও', 'ই',
        'টিকে', 'টির',
      };
      for (final String t in bnTokens) {
        if (t == word) return true;
        if (t.length > word.length &&
            t.startsWith(word) &&
            suffixes.contains(t.substring(word.length))) {
          return true;
        }
      }
      return false;
    }

    final Set<String> terms = <String>{
      for (final String w in qWords)
        if (themeMap[w] != null) themeMap[w]!,
      if (bnHas('মা') || bnHas('মাদার')) 'mother',
      if (bnHas('শিক্ষক') || bnHas('শিক্ষিকা') || bnHas('টিচার'))
        'teacher',
      if (bnHas('বউ') || bnHas('স্ত্রী')) 'wife',
      if (bnHas('বোন')) 'sister',
      if (bnHas('খালা') || bnHas('ফুফু')) 'aunt',
      if (bnHas('নার্স')) 'nurse',
      if (scanQ.contains('কাজের মেয়ে') || bnHas('মেইড')) 'maid',
      if (bnHas('ছাত্রী')) 'student',
      if (scanQ.contains('বড় বুক')) 'big bust',
    };
    // (7) Cap theme terms: a paste full of theme words used to
    // run one synchronous 96k cat.search per term on the UI
    // isolate. Now at most 4 terms, ONE sliced pass over the
    // catalogue scoring every term per row, yielding to the
    // frame loop every 4000 rows. (4) The uncensored filter
    // runs during that pass, before ranking/limit, so theme
    // evidence cannot come back empty while uncensored theme
    // rows exist deeper in the catalogue (the old search-limit
    // 800-then-filter dropped them).
    final List<String> termList = terms.take(4).toList();
    if (!greeting && termList.isNotEmpty && cat.items.isNotEmpty) {
      final List<List<String>> termWords = <List<String>>[
        for (final String t in termList) t.split(' '),
      ];
      // Bounded buckets by hit count: top 120 per bucket by
      // sources, catalogue order kept on ties. No 96k sort.
      final List<List<JavItem>> buckets = <List<JavItem>>[
        for (int i = 0; i <= termList.length; i++) <JavItem>[],
      ];
      for (int idx = 0; idx < cat.items.length; idx++) {
        final JavItem i = cat.items[idx];
        if (!wantUnc || i.isUncensored) {
          final String hay = '${i.code} ${i.title}'.toLowerCase();
          int hits = 0;
          for (final List<String> tw in termWords) {
            bool ok = true;
            for (final String w in tw) {
              if (!hay.contains(w)) {
                ok = false;
                break;
              }
            }
            if (ok) hits++;
          }
          if (hits > 0) {
            final List<JavItem> bucket = buckets[hits];
            if (bucket.length < 120 ||
                i.sources.length > bucket.last.sources.length) {
              int at = bucket.length;
              while (at > 0 &&
                  bucket[at - 1].sources.length <
                      i.sources.length) {
                at--;
              }
              bucket.insert(at, i);
              if (bucket.length > 120) bucket.removeLast();
            }
          }
        }
        if (idx % 4000 == 3999) {
          await Future<void>.delayed(Duration.zero);
          if (gen != _gen) return;
        }
      }
      // Multi-term hits first (mother+teacher), then the rest;
      // theme evidence replaces the random pool fallback but
      // never the exact codes the user named (6).
      final List<JavItem> ranked = <JavItem>[
        for (int h = termList.length; h >= 1; h--) ...buckets[h],
      ];
      final List<JavItem> multi = <JavItem>[
        for (int h = termList.length; h >= 2; h--) ...buckets[h],
      ];
      final List<JavItem> themed =
          (multi.isNotEmpty ? multi : ranked).toList();
      if (themed.isNotEmpty) {
        final Set<String> seenCodes = <String>{};
        evidence = <JavItem>[
          for (final JavItem i in <JavItem>[
            ...exactItems,
            ...themed,
          ])
            if (seenCodes.add(i.code)) i,
        ].take(12).toList();
      }
    }
    // Stars seed match: full name, alias, or a name token the
    // question carries ("megurir details" -> Meguri Fujiura).
    final StringBuffer starPacket = StringBuffer();
    int starsTotal = 0;
    int starsJav = 0;
    if (!greeting && RegExp(r'[a-z]{3,}').hasMatch(ql2)) {
      try {
        final List<StarItem> stars = await fetchStars()
            .timeout(const Duration(seconds: 8));
        if (gen != _gen) return;
        starsTotal = stars.length;
        starsJav = stars.where((StarItem s) => s.cat == 'jv').length;
        // Index built once per stars list (11), in slices that
        // yield to the frame loop: the old per-message scan did
        // split + fresh RegExp + contains for all ~50k stars
        // synchronously on the UI isolate, freezing the typing
        // animation. A message now only scores index candidates.
        if (!identical(_starHayFor, stars)) {
          final int seq = ++_starIndexSeq;
          final RegExp nonAlnum = RegExp(r'[^a-z0-9]+');
          List<String> tokensOf(String v) => v
              .split(nonAlnum)
              .where((String t) => t.length >= 2)
              .toList();
          final List<List<String>> parts = <List<String>>[];
          final List<List<String>> nameTokens = <List<String>>[];
          final List<List<String>> aliasTokens = <List<String>>[];
          final Map<String, List<int>> tokenIndex =
              <String, List<int>>{};
          for (int i = 0; i < stars.length; i++) {
            final StarItem st = stars[i];
            final List<String> ps = <String>[
              st.name.toLowerCase(),
              for (final String a in st.aliases) a.toLowerCase(),
            ];
            final List<String> nt = tokensOf(ps.first);
            final List<String> at = <String>[
              for (final String aL in ps.skip(1)) ...tokensOf(aL),
            ];
            parts.add(ps);
            nameTokens.add(nt);
            aliasTokens.add(at);
            for (final String t in <String>{...nt, ...at}) {
              (tokenIndex[t] ??= <int>[]).add(i);
            }
            if (i % 4000 == 3999) {
              await Future<void>.delayed(Duration.zero);
            }
          }
          // A newer build (seed -> merged list) wins; an older
          // in-flight build must not overwrite it afterwards.
          if (seq == _starIndexSeq) {
            _starHayFor = stars;
            _starParts = parts;
            _starNameTokens = nameTokens;
            _starAliasTokens = aliasTokens;
            _starTokenIndex = tokenIndex;
          }
        }
        if (gen != _gen) return;
        // (5) Common/theme/ask words are not name evidence: a
        // short ask ("mother video dao") used to token-match a
        // star whose name merely contains that word (score 30,
        // tokenOnlyOk on short asks) and her videos replaced
        // the theme evidence. Such tokens neither generate
        // candidates nor score; a real full-name/alias phrase
        // hit still counts via its uncommon tokens.
        const Set<String> commonWords = <String>{
          'mother', 'mom', 'teacher', 'wife', 'married',
          'sister', 'aunt', 'nurse', 'maid', 'student',
          'office', 'boss', 'neighbor', 'neighbour',
          'daughter', 'widow', 'lesbian', 'massage', 'bath',
          'onsen', 'uniform', 'glasses', 'big', 'bust',
          'tits', 'ass', 'mature', 'young', 'first', 'virgin',
          'cheating', 'affair', 'video', 'videos', 'suggest',
          'recommend', 'surprise', 'details', 'detail',
          'actress', 'star', 'code', 'codes', 'uncensored',
          'mosaic', 'censored', 'best', 'new', 'hot', 'love',
          'girl', 'girls', 'woman', 'women', 'man', 'men',
          'sex', 'jav', 'watch', 'show', 'give', 'dao', 'de',
          'konta', 'compare', 'versus', 'vs', 'ai',
        };
        bool tokenHit(String token) => token.length >= 3 &&
            !commonWords.contains(token) &&
            qWords.any((String w) =>
                w == token ||
                (token.length >= 4 && w.startsWith(token)));
        // Full name/alias counts only at a word boundary: an
        // alias "meguri" sitting inside "megurir" scored 90 and
        // beat the real Meguri Fujiura name-token hit (10).
        bool phraseHit(String phrase) {
          bool alnumAt(int i) {
            if (i < 0 || i >= ql2.length) return false;
            final int c = ql2.codeUnitAt(i);
            return (c >= 97 && c <= 122) || (c >= 48 && c <= 57);
          }

          int from = 0;
          while (true) {
            final int at = ql2.indexOf(phrase, from);
            if (at < 0) return false;
            if (!alnumAt(at - 1) &&
                !alnumAt(at + phrase.length)) {
              return true;
            }
            from = at + 1;
          }
        }
        // Candidates: exact token, plus any indexed token that
        // is a >=4-char prefix of a question word ("megurir"
        // -> token "meguri"). Full-name/alias hits surface via
        // their tokens and are verified by contains below.
        // (7) qWords is capped, common words generate nothing,
        // and over-long paste tokens do no prefix expansion.
        final Set<int> candidates = <int>{};
        for (final String w in qWords) {
          if (w.length < 3 || w.length > 32) continue;
          if (commonWords.contains(w)) continue;
          candidates.addAll(_starTokenIndex[w] ?? const <int>[]);
          for (int len = w.length - 1; len >= 4; len--) {
            candidates.addAll(
                _starTokenIndex[w.substring(0, len)] ??
                    const <int>[]);
          }
        }
        // Token-only hit on a long theme question ("mother and
        // teacher...") is usually a stage-name coincidence;
        // full-name/alias hits always count.
        final bool tokenOnlyOk = qWords.length <= 4 ||
            ql2.contains('details') ||
            ql2.contains('actress') ||
            scanQ.contains('বিস্তারিত') ||
            scanQ.contains('অভিনেত্রী');
        // A phrase made only of common words ("Young Wife")
        // is a theme ask, not name evidence (5): it needs at
        // least one uncommon token to score as a phrase.
        final RegExp nonAlnumSplit = RegExp(r'[^a-z0-9]+');
        bool phraseSignal(String phrase) => phrase
            .split(nonAlnumSplit)
            .any((String t) =>
                t.length >= 3 && !commonWords.contains(t));
        final List<(int, int, StarItem)> scored =
            <(int, int, StarItem)>[];
        final List<int> candidateList = candidates.toList();
        for (int ci = 0; ci < candidateList.length; ci++) {
          final int i = candidateList[ci];
          if (i < stars.length && i < _starParts.length) {
            final StarItem s = stars[i];
            final List<String> parts = _starParts[i];
            final String nameL = parts.first;
            // (5) Best single phrase only: alias hits used to
            // stack +90 each, so two aliases (180) beat a real
            // full-name hit (100). Alias contribution is capped
            // at one 90; full name stays 100, never summed.
            int phraseScore = 0;
            if (nameL.length >= 4 &&
                phraseSignal(nameL) &&
                phraseHit(nameL)) {
              phraseScore = 100;
            }
            for (final String aL in parts.skip(1).take(12)) {
              if (aL.length >= 4 &&
                  phraseSignal(aL) &&
                  phraseHit(aL)) {
                if (phraseScore < 90) phraseScore = 90;
                break;
              }
            }
            // Token score is capped too, below any phrase hit:
            // distinct uncommon name tokens 30/55/80, alias
            // tokens 20/35/50. Common-word tokens score 0 (5).
            int tokenScore = 0;
            final int nameHits = _starNameTokens[i]
                .toSet()
                .where(tokenHit)
                .length;
            if (nameHits > 0) {
              tokenScore = 30 + 25 * (nameHits - 1);
              if (tokenScore > 80) tokenScore = 80;
            } else {
              final int aliasHits = _starAliasTokens[i]
                  .toSet()
                  .where(tokenHit)
                  .length;
              if (aliasHits > 0) {
                tokenScore = 20 + 15 * (aliasHits - 1);
                if (tokenScore > 50) tokenScore = 50;
              }
            }
            final int score =
                phraseScore > tokenScore ? phraseScore : tokenScore;
            if (score >= 90 || (score >= 30 && tokenOnlyOk)) {
              scored.add((score + (s.cat == 'jv' ? 5 : 0), i, s));
            }
          }
          // (7) A common surname can candidate thousands of
          // stars; score in slices, never one UI-isolate block.
          if (ci % 500 == 499) {
            await Future<void>.delayed(Duration.zero);
            if (gen != _gen) return;
          }
        }
        // Seed order breaks score ties (Dart sort is unstable;
        // an equal-score swap could drop the real match).
        scored.sort(((int, int, StarItem) x, (int, int, StarItem) y) {
          final int c = y.$1.compareTo(x.$1);
          return c != 0 ? c : x.$2.compareTo(y.$2);
        });
        // Best star first (10): collect each star's videos in
        // score order and merge once. The old loop replaced the
        // evidence head per star, so the LOWEST-score of the
        // top 3 ended up owning the cards and the real match
        // (Meguri) was lost.
        final List<List<JavItem>> starLists = <List<JavItem>>[];
        int starRank = 0;
        for (final (int, int, StarItem) hit in scored.take(3)) {
          final StarItem s = hit.$3;
          starRank++;
          // Every seed field except photo URLs / id: bio, born,
          // measurements, studios, socials, counts — all of it.
          final Map<String, dynamic> raw = <String, dynamic>{
            for (final MapEntry<String, dynamic> e in s.raw.entries)
              if (!const <String>{
                'i', 'fi', 'photo', 'avatar', 'img', 'cover',
                'photos', 'gallery', 'pics', 'id'
              }.contains(e.key))
                e.key: e.value,
          };
          String dump = jsonEncode(raw);
          // Per-star budget (13): best match keeps the detail,
          // runners-up cannot crowd the evidence codes out.
          final int dumpCap = starRank == 1 ? 1200 : 500;
          if (dump.length > dumpCap) {
            dump = dump.substring(0, dumpCap);
          }
          // (7) Reuse the catalogue actress index: prepareActress
          // is instant when indexed and a sliced (yielding) scan
          // when not, so byActress/actressCount below never run
          // a synchronous 96k title scan per alias. Aliases are
          // capped at 4 and common-word aliases are skipped
          // (they would pull theme rows in as "hers").
          final List<String> aliasPool = <String>[
            for (final String al in s.aliases)
              if (al.trim().length >= 4 &&
                  al.trim().toLowerCase() !=
                      s.name.trim().toLowerCase() &&
                  !commonWords
                      .contains(al.trim().toLowerCase()))
                al,
          ];
          // The alias the user actually typed goes first, so
          // the cap cannot drop the matching one.
          final List<String> useAliases = <String>[
            for (final String al in aliasPool)
              if (phraseHit(al.trim().toLowerCase())) al,
            for (final String al in aliasPool)
              if (!phraseHit(al.trim().toLowerCase())) al,
          ].take(4).toList();
          await cat.prepareActress(s.name);
          if (gen != _gen) return;
          for (final String al in useAliases) {
            await cat.prepareActress(al);
            if (gen != _gen) return;
          }
          // (4) Filter BEFORE the limit: fetch her full indexed
          // list, keep proven-uncensored when asked, sort, and
          // only then cap at 24. The old limit-80-then-no-filter
          // returned censored rows (or, filtered later, none)
          // even when she has uncensored videos deeper down.
          final List<JavItem> hers = <JavItem>[
            ...cat.byActress(s.name, limit: 1 << 30),
            for (final String al in useAliases)
              ...cat.byActress(al, limit: 1 << 30),
          ];
          final Set<String> seenCodes = <String>{};
          hers.retainWhere((JavItem i) =>
              (!wantUnc || i.isUncensored) &&
              seenCodes.add(i.code));
          hers.sort((JavItem x, JavItem y) =>
              y.sources.length.compareTo(x.sources.length));
          starPacket.writeln(
              'STAR (Stars seed): ${s.name} | cat=${s.cat} | '
              'aliases=${s.aliases.join(', ')} | '
              'catalogue videos=${cat.actressCount(s.name)} | '
              'seed fields: $dump');
          starLists.add(hers.take(24).toList());
        }
        final List<List<JavItem>> activeStars = <List<JavItem>>[
          for (final List<JavItem> l in starLists)
            if (l.isNotEmpty) l,
        ];
        if (activeStars.isNotEmpty) {
          // (6) Reserve slots: the best star used to fill all
          // 12 evidence rows, so a compare ask's second star
          // (and any exact code) never reached the packet.
          // Cap per star when another star/code is present
          // (2 stars 8+4, 3 stars 6+3+3, star+code 8), exact
          // codes first, then prior theme evidence, then any
          // leftover star rows fill what is still empty.
          final List<int> caps = activeStars.length >= 3
              ? <int>[6, 3, 3]
              : activeStars.length == 2
                  ? <int>[8, 4]
                  : exactItems.isNotEmpty
                      ? <int>[8]
                      : <int>[12];
          // Shrink the largest cap until stars + exact codes
          // fit 12, so every reserved party keeps slots.
          while (caps.fold<int>(0, (int a, int b) => a + b) >
              12 - exactItems.length) {
            int big = 0;
            for (int i = 1; i < caps.length; i++) {
              if (caps[i] > caps[big]) big = i;
            }
            if (caps[big] <= 2) break;
            caps[big]--;
          }
          final List<JavItem> merged = <JavItem>[];
          final Set<String> mergedSeen = <String>{};
          void addMerged(JavItem i) {
            if (merged.length < 12 && mergedSeen.add(i.code)) {
              merged.add(i);
            }
          }

          for (final JavItem i in exactItems) {
            addMerged(i);
          }
          for (int si = 0; si < activeStars.length; si++) {
            for (final JavItem i in activeStars[si].take(caps[si])) {
              addMerged(i);
            }
          }
          for (final JavItem i in evidence) {
            addMerged(i);
          }
          for (final List<JavItem> l in activeStars) {
            for (final JavItem i in l) {
              addMerged(i);
            }
          }
          evidence = merged;
        }
      } catch (e) {
        if (kDebugMode) debugPrint('JAV AI stars retrieval failed: $e');
      }
    }
    // Studio / code-prefix match over the whole catalogue.
    final StringBuffer studioPacket = StringBuffer();
    if (!greeting && cat.loaded) {
      final Map<String, int> prefixCounts = <String, int>{
        for (final MapEntry<String, int> e in cat.studios())
          e.key: e.value
      };
      for (final String w in qWords) {
        final String up = w.toUpperCase();
        final int? n = prefixCounts[up];
        if (n != null && up.length >= 2) {
          final List<JavItem> top = cat.byPrefix(up, limit: 80)
            ..sort((JavItem x, JavItem y) =>
                y.sources.length.compareTo(x.sources.length));
          studioPacket.writeln(
              'PREFIX/STUDIO $up: $n catalogue videos; top codes: '
              '${top.take(8).map((JavItem i) => i.code).join(', ')}');
        }
      }
      for (final String st in cat.javStudios) {
        if (st.length >= 4 && ql2.contains(st.toLowerCase())) {
          studioPacket.writeln('JAV STUDIO in app list: $st '
              '(of ${cat.javStudios.length} studios)');
        }
      }
    }
    if (_srcTotalFor != cat.items.length) {
      _srcTotalFor = cat.items.length;
      _srcTotal = cat.items
          .fold<int>(0, (int sum, JavItem i) => sum + i.sources.length);
    }
    // Packet budget (13): evidence codes come FIRST after the
    // header and every section is capped, so the 7500-char
    // ceiling can only trim star/studio detail at the tail —
    // never the codes the AI must name. Old order (star dump +
    // studio, codes last) cut the codes off entirely.
    String capLines(String text, int cap) {
      if (text.length <= cap) return text;
      final String cut = text.substring(0, cap);
      final int nl = cut.lastIndexOf('\n');
      return nl > 0 ? cut.substring(0, nl) : cut;
    }

    final String evidenceLines = capLines(
        evidence.map((JavItem i) {
          final Set<String> sites = <String>{
            for (final JavSource s in i.sources) s.name
          };
          final String actress = actressOfTitle(i.title);
          final String title = i.title.length > 140
              ? i.title.substring(0, 140)
              : i.title;
          return '${i.code} | ${i.isUncensored ? 'uncensored' : 'censored/unknown'} | '
              '${i.sources.length} websites (${sites.take(8).join(', ')})'
              '${i.durationSec > 0 ? ' | ${i.durationSec ~/ 60} min' : ''}'
              '${actress.isEmpty ? '' : ' | actress: $actress'} | $title';
        }).join('\n'),
        3400);
    String evidenceText = <String>[
      'CATALOGUE ACCESS: ${cat.items.length} JAV codes, '
          '$_srcTotal sources, ${cat.prefixes.length} code '
          'prefixes/studios, ${cat.javStudios.length} JAV studios'
          '${starsTotal > 0 ? ', Stars seed $starsTotal stars ($starsJav JAV)' : ''}. '
          'Below is retrieval from that full data for this question.',
      'EVIDENCE CODES:',
      if (evidenceLines.isNotEmpty) evidenceLines,
      if (starPacket.isNotEmpty)
        capLines(starPacket.toString().trim(), 3300),
      if (studioPacket.isNotEmpty)
        capLines(studioPacket.toString().trim(), 500),
    ].join('\n');
    if (evidenceText.length > 7500) {
      evidenceText = evidenceText.substring(0, 7500);
    }
    final List<Map<String, String>> history = _chat
        .map((Map<String, dynamic> m) =>
            <String, String>{'r': '${m['r']}', 't': '${m['t']}'})
        .toList();
    String reply = greeting
        ? ''
        : await javAiReply(q, history, evidence: evidenceText);
    if (!mounted || gen != _gen) return; // new chat meanwhile
    // Cards: codes named in the reply that exist in the catalogue,
    // max 6. If the Worker named none, fall back to the evidence list
    // only when the user actually asked for suggestions.
    final List<JavItem> cards = <JavItem>[];
    final Set<String> seen = <String>{};
    for (final RegExpMatch m in RegExp(
            r'\b([A-Za-z][A-Za-z0-9]{1,14}-\d[0-9_-]*|\d{6}-\d{2,3})\b')
        .allMatches(reply)) {
      final JavItem? it = cat.exact(m.group(1) ?? '');
      if (it != null && seen.add(it.code) && cards.length < 6) cards.add(it);
    }
    final bool asked = RegExp(
            r'দাও|দেখাও|সাজেস্ট|চমক|suggest|recommend|surprise|ভিডিও|code|কোড|খুঁজ|uncensored|আনসেন্সর|no[ -]mosaic|মোজাইক নেই|মোজাইক ছাড়া|married|wife|details|বিস্তারিত|সম্পর্কে|actress|অভিনেত্রী|studio|স্টুডিও|おすすめ|動画|無修正|人妻',
            caseSensitive: false)
        .hasMatch(q);
    if (cards.isEmpty && asked && evidence.isNotEmpty) {
      cards.addAll(evidence.take(6));
    }
    // A provider refusal must never reach the user when verified
    // catalogue cards exist (phone 2026-12-23: "দুঃখিত, আমি
    // এধরনের অনুরোধে সাহায্য করতে পারব না" with no cards).
    if (RegExp(
            r"(সাহায্য|সহায়তা|সহায়তা) করতে পার(ব|ছি) না|can['’]?t help|cannot help|unable to help|sorry,? but I|দুঃখিত[^।\n]{0,40}পার(ব|ছি) না",
            caseSensitive: false)
        .hasMatch(reply)) {
      reply = '';
      if (cards.isEmpty && evidence.isNotEmpty) {
        cards.addAll(evidence.take(6));
      }
    }
    if (reply.isEmpty) {
      reply = greeting
          ? _uiText(
              'Hi! Tell me what kind of video you want and I will '
                  'bring verified codes from the catalogue.',
              'হাই! কী ধরনের ভিডিও খুঁজছো বলো, আমি ক্যাটালগ থেকে '
                  'যাচাই করা কোড এনে দিচ্ছি।',
              'やあ！どんな動画が欲しいか言って、カタログから確認済みコードを持ってくるよ。')
          : cards.isNotEmpty
              // Honest: this text means the AI reply did not arrive
              // (Worker/provider failure) — never dress a local
              // fallback up as the AI talking (Ruposh 2026-12-24).
              ? _uiText(
                  'My answer did not arrive this time — send again '
                      'and I will reply with the story. Meanwhile, '
                      'here are verified ones from the catalogue:',
                  'AI-এর উত্তরটা এইবার আসেনি, আবার পাঠালে গল্পসহ '
                      'উত্তর দেব। ততক্ষণ ক্যাটালগ থেকে যাচাই করা '
                      'এইগুলো রেখে দিলাম:',
                  '今回は答えが届かなかった ― もう一度送ればストーリー付きで答えるよ。'
                      'とりあえずカタログの確認済みを置いておくね：')
              : _uiText(
                  'My answer did not arrive this time. Send once '
                      'more — tell me an actress or a type and I '
                      'will bring verified codes.',
                  'AI-এর উত্তরটা এইবার আসেনি। আরেকবার পাঠাও, '
                      'আমি আছি — অভিনেত্রী বা ধরনটা বললেই যাচাই করা '
                      'কোড এনে দিচ্ছি।',
                  '今回は答えが届かなかった。もう一度送って ― 女優かタイプを言えば'
                      '確認済みコードを持ってくるよ。');
    }
    if (!mounted || gen != _gen) return;
    setState(() {
      _busy = false;
      _chat.add(<String, dynamic>{'r': 'm', 't': reply, 'cards': cards});
    });
    await _save();
    // After the frame: maxScrollExtent read in the same frame as the
    // setState is the old extent, so the reply landed below the fold.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) {
        _scroll
            .animateTo(_scroll.position.maxScrollExtent,
                duration: const Duration(milliseconds: 300),
                curve: Curves.easeOut)
            .catchError((Object _) {});
      }
    });
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  /// Suggestion chips (92): wrap in the welcome panel so none
  /// is cut at the right edge; once chatting, one scrollable
  /// row with end padding so the last chip scrolls fully in.
  Widget _chipRow() => SizedBox(
        height: 44,
        child: ListView(
          scrollDirection: Axis.horizontal,
          physics: const BouncingScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(10, 4, 16, 4),
          children: <Widget>[
            for (final String c in _chips)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: ActionChip(
                    label: Text(c), onPressed: () => _send(c)),
              ),
          ],
        ),
      );

  Widget _chipWrap() => Wrap(
        spacing: 8,
        runSpacing: 8,
        children: <Widget>[
          for (final String c in _chips)
            ActionChip(label: Text(c), onPressed: () => _send(c)),
        ],
      );

  Widget _buildOpen(BuildContext context) {
    // Greeting-only chat gets a welcome panel under it (92: one
    // small card over a huge empty black screen). Once the chat
    // grows the panel goes and the chips sit above the input.
    final bool fresh = _chat.length <= 1 && !_busy;
    return Scaffold(
      appBar: AppBar(
        title: const Text('JAV AI'),
        actions: <Widget>[
          IconButton(
            tooltip: _uiText('New chat', 'নতুন চ্যাট', '新しいチャット'),
            icon: const Icon(Icons.add),
            onPressed: _newChat,
          ),
        ],
      ),
      body: Column(
        children: <Widget>[
          Expanded(
            child: ListView.builder(
              controller: _scroll,
              // Whole chat scrolls as one: SelectableText inside
              // each bubble had its own inner scroll (video
              // 2026-12-26: greeting/user fixed, bubble text
              // scrolled clipped inside the card, cards below
              // unreachable). Plain Text + long-press copy below.
              physics: const AlwaysScrollableScrollPhysics(
                  parent: BouncingScrollPhysics()),
              keyboardDismissBehavior:
                  ScrollViewKeyboardDismissBehavior.onDrag,
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
              itemCount: _chat.length + (fresh ? 1 : 0),
              itemBuilder: (BuildContext context, int i) {
                if (i >= _chat.length) {
                  return Padding(
                    padding: const EdgeInsets.fromLTRB(8, 40, 8, 8),
                    child: Column(children: <Widget>[
                      Container(
                        width: 64,
                        height: 64,
                        decoration: const BoxDecoration(
                          gradient: LinearGradient(colors: <Color>[
                            Color(0xFFFF2FB3), Color(0xFFC4128A)]),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.auto_awesome,
                            color: Colors.white, size: 30),
                      ),
                      const SizedBox(height: 14),
                      Text(
                        _uiText(
                            'Tell me a type, an actress or a code — '
                                'I will bring verified videos.',
                            'ধরন, অভিনেত্রী বা কোড বলো — যাচাই করা '
                                'ভিডিও এনে দিচ্ছি।',
                            'タイプ、女優、コードを言って ― 確認済み動画を持ってくるよ。'),
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 15, height: 1.35),
                      ),
                      const SizedBox(height: 18),
                      _chipWrap(),
                    ]),
                  );
                }
                final Map<String, dynamic> m = _chat[i];
                final bool user = m['r'] == 'u';
                final List<JavItem> cards =
                    (m['cards'] as List<JavItem>?) ?? <JavItem>[];
                return Align(
                  alignment:
                      user ? Alignment.centerRight : Alignment.centerLeft,
                  child: Card(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          GestureDetector(
                            onLongPress: () {
                              Clipboard.setData(
                                  ClipboardData(text: '${m['t']}'));
                              ScaffoldMessenger.of(context)
                                  .showSnackBar(SnackBar(
                                      content: Text(_uiText(
                                          'Copied', 'কপি হয়েছে', 'コピーした'))));
                            },
                            child: Text('${m['t']}'),
                          ),
                          for (final JavItem it in cards)
                            ListTile(
                              dense: true,
                              leading: SizedBox(
                                  width: 64,
                                  height: 44,
                                  child: _itemPoster(it, cacheWidth: 180)),
                              title: Row(
                                children: <Widget>[
                                  if (it.isUncensored) ...<Widget>[
                                    const UBadge(),
                                    const SizedBox(width: 6),
                                  ],
                                  Text(it.code,
                                      style: const TextStyle(
                                          fontWeight: FontWeight.w800)),
                                  IconButton(
                                    tooltip: tr('Copy code'),
                                    icon: const Icon(Icons.copy, size: 16),
                                    onPressed: () => Clipboard.setData(
                                        ClipboardData(text: it.code)),
                                  ),
                                ],
                              ),
                              // Cleaned card title (Part6): the raw
                              // catalogue title could carry URL /
                              // hashtag / date / username junk.
                              subtitle: Text(
                                '${it.isUncensored ? tr('Uncensored') : _uiText('Censored/unknown', 'সেন্সরড/অজানা', 'モザイクあり/不明')}'
                                '${_cardTitle(it).isEmpty ? '' : ' · ${_cardTitle(it)}'}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              onTap: () => pushOnce(
                                  context,
                                  opaqueRoute<void>((_) =>
                                          JavDetailScreen(item: it))),
                            ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          if (_busy)
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
                child: Card(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 10),
                    child: _TypingDots(
                        label: _uiText('Thinking', 'ভাবছি', '考え中')),
                  ),
                ),
              ),
            ),
          if (!fresh) _chipRow(),
          Padding(
            padding: const EdgeInsets.all(10),
            child: TextField(
              controller: _box,
              decoration: InputDecoration(
                hintText: _uiText('Ask in English…', 'বাংলায় জিজ্ঞেস করো…',
                    '日本語で聞いて…'),
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                    icon: const Icon(Icons.send),
                    onPressed: () => _send(_box.text)),
              ),
              onSubmitted: _send,
            ),
          ),
        ],
      ),
    );
  }
}

// ------------------------------------- adult search filter (old app)
// Old index.html tf* system (nf-dur panel): Filter toggle expands
// Duration Min-Max custom inputs + clear, preset chips
// Any/10+/20+/30+/60+, Trailer 0-3 min chip, sort chips
// Best/Views/Longest/Shortest (tap active sort again = Best),
// heart saved chip with count, Category button beside Filter.
// tfOk applied ONLY to adult/studio search (anime exempt, JAV/
// Movie never); client-side over seated cards, persisted in
// settings (S.dmin/dmax/dtr/tsort). Trailer mode: only 0-3 min,
// PissVids/AnalVids always fully shown; duration mode: known
// duration inside min-max (unknown duration dropped, old tfOk).
class AdultSearchFilter {
  bool loaded = false;
  int minMin = 0;
  int maxMin = 0;
  bool trailerOnly = false;
  String sort = 'best'; // best | views | long | short
  bool get active =>
      trailerOnly || minMin > 0 || maxMin > 0 || sort != 'best';

  Future<void> load() async {
    try {
      final String? raw = await getPref('adultFilter');
      if (raw == null || raw.isEmpty) return;
      final dynamic j = jsonDecode(raw);
      if (j is! Map) return;
      minMin = ((j['min'] as num?)?.toInt() ?? 0).clamp(0, 9999);
      maxMin = ((j['max'] as num?)?.toInt() ?? 0).clamp(0, 9999);
      trailerOnly = j['trailerOnly'] == true;
      final String s = '${j['sort'] ?? 'best'}';
      sort = switch (s) {
        'views' || 'long' || 'short' => s,
        'longest' => 'long',
        'shortest' => 'short',
        _ => 'best',
      };
    } catch (e) {
      if (kDebugMode) debugPrint('adult filter load failed: $e');
    } finally {
      loaded = true;
    }
  }

  Future<void> save() => setPref(
      'adultFilter',
      jsonEncode(<String, dynamic>{
        'min': minMin,
        'max': maxMin,
        'trailerOnly': trailerOnly,
        'sort': sort,
      }));
}

/// Old tfOk + tfCmp over seated adult-search cards. Best keeps
/// the search order; Views/Longest/Shortest sort by the real
/// listing values (unknown views last, unknown duration last
/// for Shortest), stable for ties.
List<JavItem> adultFilterApply(
    List<JavItem> items, AdultSearchFilter f,
    {bool ignoreTrailer = false}) {
  _learnDurations(items);
  bool ok(JavItem i) {
    if (f.trailerOnly) {
      if (ignoreTrailer) return true;
      if (i.site == 'pissvids' || i.site == 'analvids') return true;
      final int d = _durationFor(i);
      return d > 0 && d <= 180;
    }
    if (f.minMin <= 0 && f.maxMin <= 0) return true;
    final int d = _durationFor(i);
    return d > 0 &&
        (f.minMin <= 0 || d >= f.minMin * 60) &&
        (f.maxMin <= 0 || d <= f.maxMin * 60);
  }

  final List<(int, JavItem)> rows = <(int, JavItem)>[
    for (int n = 0; n < items.length; n++)
      if (ok(items[n])) (n, items[n]),
  ];
  int cmp((int, JavItem) a, (int, JavItem) b) {
    final int r = switch (f.sort) {
      'views' => (b.$2.views <= 0 ? -1 : b.$2.views)
          .compareTo(a.$2.views <= 0 ? -1 : a.$2.views),
      'long' => _durationFor(b.$2).compareTo(_durationFor(a.$2)),
      'short' => (_durationFor(a.$2) <= 0
              ? 1 << 30
              : _durationFor(a.$2))
          .compareTo(
              _durationFor(b.$2) <= 0 ? 1 << 30 : _durationFor(b.$2)),
      _ => 0,
    };
    return r != 0 ? r : a.$1.compareTo(b.$1);
  }

  rows.sort(cmp);
  return <JavItem>[for (final (int, JavItem) r in rows) r.$2];
}

/// Old nf-dur bar: [Filter] [Category] buttons; Filter expands
/// the duration/preset/trailer/sort/saved panel in place.
/// onChanged fires after every real change (already persisted);
/// trailerChanged tells the parent a re-search is owed because
/// trailer cards are only fetched in trailer mode.
class AdultFilterBar extends StatefulWidget {
  const AdultFilterBar(
      {super.key,
      required this.filter,
      required this.savedOnly,
      required this.onChanged,
      required this.onSavedOnly,
      required this.onCategory,
      this.showTrailer = true});
  final bool showTrailer;
  final AdultSearchFilter filter;
  final bool savedOnly;
  final void Function(bool trailerChanged) onChanged;
  final void Function(bool savedOnly) onSavedOnly;
  final VoidCallback onCategory;
  @override
  State<AdultFilterBar> createState() => _AdultFilterBarState();
}

class _AdultFilterBarState extends State<AdultFilterBar> {
  bool _open = false;
  late final TextEditingController _minBox =
      TextEditingController(text: _txt(widget.filter.minMin));
  late final TextEditingController _maxBox =
      TextEditingController(text: _txt(widget.filter.maxMin));
  static String _txt(int v) => v > 0 ? '$v' : '';
  final FocusNode _minF = FocusNode();
  final FocusNode _maxF = FocusNode();

  @override
  void didUpdateWidget(AdultFilterBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Persisted filter may load after first build: resync the
    // Min/Max boxes (only when not being edited into a
    // different value than the filter already holds).
    if (!_minF.hasFocus && _minBox.text != _txt(widget.filter.minMin)) {
      _minBox.text = _txt(widget.filter.minMin);
    }
    if (!_maxF.hasFocus && _maxBox.text != _txt(widget.filter.maxMin)) {
      _maxBox.text = _txt(widget.filter.maxMin);
    }
  }

  @override
  void dispose() {
    _minF.dispose();
    _maxF.dispose();
    _minBox.dispose();
    _maxBox.dispose();
    super.dispose();
  }

  void _syncBoxes() {
    _minBox.text = _txt(widget.filter.minMin);
    _maxBox.text = _txt(widget.filter.maxMin);
  }

  void _changed({bool trailerChanged = false}) {
    widget.filter.save();
    setState(_syncBoxes);
    widget.onChanged(trailerChanged);
  }

  Widget _chip(String label, bool on, VoidCallback tap) =>
      ChoiceChip(
        label: Text(label),
        selected: on,
        visualDensity: VisualDensity.compact,
        onSelected: (_) => tap(),
      );

  @override
  Widget build(BuildContext context) {
    final AdultSearchFilter f = widget.filter;
    return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(children: <Widget>[
            ChoiceChip(
              label: Text(tr('Filter')),
              selected: _open || f.active || widget.savedOnly,
              onSelected: (_) => setState(() => _open = !_open),
            ),
            const SizedBox(width: 8),
            ActionChip(
              label: Text(tr('Category')),
              onPressed: widget.onCategory,
            ),
          ]),
          if (_open) ...<Widget>[
            const SizedBox(height: 10),
            Row(children: <Widget>[
              Text(tr('Duration')),
              const SizedBox(width: 10),
              SizedBox(
                width: 76,
                child: TextField(
                  controller: _minBox,
                  focusNode: _minF,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                      hintText: tr('Min'), isDense: true),
                  onSubmitted: (String v) {
                    final bool wasTrailer = f.trailerOnly;
                    f.minMin =
                        (int.tryParse(v.trim()) ?? 0).clamp(0, 9999);
                    f.trailerOnly = false;
                    _changed(trailerChanged: wasTrailer);
                  },
                ),
              ),
              const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 6),
                  child: Text('–')),
              SizedBox(
                width: 76,
                child: TextField(
                  controller: _maxBox,
                  focusNode: _maxF,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                      hintText: tr('Max'), isDense: true),
                  onSubmitted: (String v) {
                    final bool wasTrailer = f.trailerOnly;
                    f.maxMin =
                        (int.tryParse(v.trim()) ?? 0).clamp(0, 9999);
                    f.trailerOnly = false;
                    _changed(trailerChanged: wasTrailer);
                  },
                ),
              ),
              const SizedBox(width: 6),
              Text(tr('min')),
              const Spacer(),
              IconButton(
                tooltip: tr('Clear'),
                icon: const Icon(Icons.close),
                onPressed: () {
                  // Old tf-dur-clear: duration, trailer and sort
                  // all reset to Best/Any.
                  final bool wasTrailer = f.trailerOnly;
                  f.minMin = 0;
                  f.maxMin = 0;
                  f.trailerOnly = false;
                  f.sort = 'best';
                  _changed(trailerChanged: wasTrailer);
                },
              ),
            ]),
            Wrap(spacing: 8, runSpacing: 4, children: <Widget>[
              for (final int p in const <int>[0, 10, 20, 30, 60])
                _chip(p == 0 ? tr('Any') : '$p+',
                    !f.trailerOnly &&
                        ((p == 0 && f.minMin <= 0 && f.maxMin <= 0) ||
                            (p > 0 && f.minMin == p && f.maxMin <= 0)), () {
                  final bool wasTrailer = f.trailerOnly;
                  // Tap the active preset again = Any (old).
                  f.minMin =
                      (p > 0 && f.minMin == p && f.maxMin <= 0)
                          ? 0
                          : p;
                  f.maxMin = 0;
                  f.trailerOnly = false;
                  _changed(trailerChanged: wasTrailer);
                }),
              if (widget.showTrailer)
              _chip('${tr('Trailer')} 0–3 ${tr('min')}', f.trailerOnly,
                  () {
                f.trailerOnly = !f.trailerOnly;
                f.minMin = 0;
                f.maxMin = f.trailerOnly ? 3 : 0;
                _changed(trailerChanged: true);
              }),
            ]),
            const SizedBox(height: 4),
            Wrap(spacing: 8, runSpacing: 4, children: <Widget>[
              for (final (String, String) o
                  in const <(String, String)>[
                ('best', 'Best'),
                ('views', 'Views'),
                ('long', 'Longest'),
                ('short', 'Shortest'),
              ])
                _chip(tr(o.$2), f.sort == o.$1, () {
                  // Tap active sort again = Best (old).
                  f.sort = f.sort == o.$1 ? 'best' : o.$1;
                  _changed();
                }),
              ValueListenableBuilder<Set<String>>(
                valueListenable: javSaved.ids,
                builder: (BuildContext c, Set<String> ids,
                        Widget? w) =>
                    _chip('♥ ${ids.length}', widget.savedOnly,
                        () => widget.onSavedOnly(!widget.savedOnly)),
              ),
            ]),
          ],
        ]);
  }
}

/// Old Category sheet (catSheet): pick a category, it becomes
/// the adult search query. Names are the hub's real 55.
Future<String?> adultCategorySheet(BuildContext context) =>
    showModalBottomSheet<String>(
      context: context,
      builder: (BuildContext c) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: <Widget>[
            ListTile(
                title: Text(tr('Category'),
                    style: const TextStyle(
                        fontWeight: FontWeight.w800))),
            for (final String name in _adultCategories)
              ListTile(
                title: Text(name),
                onTap: () => Navigator.of(c).pop(name),
              ),
          ],
        ),
      ),
    );

// ------------------------------------------- western / generic / indian

class WesternScreen extends StatefulWidget {
  const WesternScreen({super.key, this.initialQuery = '', this.title = 'Western'});

  /// Show-search Adult scope hands its typed query here and the
  /// search runs on open, instead of a bare hub.
  final String initialQuery;
  final String title;
  @override
  State<WesternScreen> createState() => _WesternState();
}

class _WesternState extends State<WesternScreen> with _GateLoad {
  final TextEditingController _box = TextEditingController();
  late final _RestoreScroll _scroll = _RestoreScroll(
      'western:${widget.title}:${widget.initialQuery.trim()}');
  List<JavItem> _items = <JavItem>[];
  // Busy from frame one when a query arrives: no not-found flash.
  bool _busy = false;
  bool _searched = false;
  // Old-app adult filter (shared with Show Adult Content).
  final AdultSearchFilter _filter = AdultSearchFilter();
  bool _savedOnly = false;
  int _searchGen = 0;
  int _page = 1;
  bool _moreBusy = false;
  bool _moreEnd = false;
  int _moreFails = 0;
  List<AdultSite> _verify = <AdultSite>[];
  final Set<String> _verifyOpened = <String>{};

  @override
  void initState() {
    super.initState();
    _scroll.controller.addListener(_maybeMore);
    _box.text = widget.initialQuery.trim();
    _busy = _box.text.isNotEmpty;
    gateLoad(() async {
      await _loadFilter();
      if (_box.text.trim().isNotEmpty) _search();
    });
  }

  Future<void> _loadFilter() async {
    await _filter.load();
    await javSaved.load();
    if (mounted) setState(() {});
  }

  /// Old tfOk/tfCmp over the fetched list (+ heart saved-only).
  List<JavItem> get _shown {
    List<JavItem> out = adultFilterApply(_items, _filter);
    if (_savedOnly) {
      out = <JavItem>[
        for (final JavItem i in out)
          if (javSaved.has(i.url) ||
              (i.code.isNotEmpty && javSaved.has(i.code)))
            i,
      ];
    }
    return out;
  }

  /// Bottom-scroll pagination (Ruposh 2026-12-25): page 2,3,4...
  /// load only at the very bottom, never prefetched mid-scroll.
  void _maybeMore() {
    if (_busy || _moreBusy || _moreEnd || _items.isEmpty) return;
    if (_scroll.atBottom) _more();
  }


  Future<void> _search({bool preserve = false}) async {
    final String q = _box.text.trim();
    if (q.isEmpty || !AdultGate.open) return;
    final int gen = ++_searchGen;
    // preserve = back from the Verify browser (58/66): same query,
    // same list/scroll/page; cleared-site cards append below.
    setState(() {
      _busy = true;
      if (!preserve) {
        _searched = false;
        _page = 1;
        _moreEnd = false;
        _moreFails = 0;
        _verify = <AdultSite>[];
        _items = <JavItem>[];
      }
    });
    if (!preserve) _scroll.jumpTop();
    try {
      // Progressive (Part2/57,86): this screen waited for all
      // ~14 sites, then the whole grid's thumbnails started at
      // once and popped in very late. Cards now paint (and
      // thumbnails load) as each site lands, like the category
      // screen already did.
      final List<JavItem> r = await westernSearch(q,
          enabled: AdultGate.enabledSiteIds,
          keepTrailers: _filter.trailerOnly,
          onItems: (List<JavItem> incoming) {
        if (!mounted || gen != _searchGen) return;
        final Set<String> seen = _items.map((JavItem e) => e.url).toSet();
        final List<JavItem> add =
            incoming.where((JavItem e) => seen.add(e.url)).toList();
        if (add.isNotEmpty) {
          setState(() => _items = <JavItem>[..._items, ...add]);
        }
      }, onVerify: (AdultSite s) {
        if (!mounted || gen != _searchGen) return;
        if (!_verify.any((AdultSite e) => e.id == s.id)) {
          setState(() => _verify = <AdultSite>[..._verify, s]);
        }
      });
      if (!mounted || gen != _searchGen) return;
      setState(() {
        if (preserve) {
          final Set<String> seen =
              _items.map((JavItem e) => e.url).toSet();
          _items = <JavItem>[
            ..._items,
            for (final JavItem e in r)
              if (seen.add(e.url)) e,
          ];
        } else {
          _items = r;
        }
        _searched = true;
      });
    } catch (e) {
      if (kDebugMode) debugPrint('western search failed: $e');
    } finally {
      if (mounted && gen == _searchGen) {
        setState(() {
          _busy = false;
          _searched = true;
        });
      }
    }
  }

  Future<void> _more() async {
    final String q = _box.text.trim();
    if (q.isEmpty || _busy || _moreBusy || _moreEnd || !AdultGate.open) {
      return;
    }
    final int gen = _searchGen;
    setState(() => _moreBusy = true);
    final int before = _items.length;
    try {
      // Progressive like page 1 (62 batch late): per-site cards
      // append deduped as they land, not one late mixed batch.
      final List<JavItem> r = await westernSearch(q,
          enabled: AdultGate.enabledSiteIds,
          keepTrailers: _filter.trailerOnly,
          page: _page + 1, onItems: (List<JavItem> incoming) {
        if (!mounted || gen != _searchGen) return;
        final Set<String> seen = _items.map((JavItem e) => e.url).toSet();
        final List<JavItem> add =
            incoming.where((JavItem e) => seen.add(e.url)).toList();
        if (add.isNotEmpty) {
          _learnDurations(add);
          setState(() => _items = <JavItem>[..._items, ...add]);
        }
      });
      if (!mounted || gen != _searchGen) return;
      final Set<String> seen = _items.map((JavItem i) => i.url).toSet();
      final List<JavItem> fresh =
          r.where((JavItem i) => seen.add(i.url)).toList();
      setState(() {
        _items = <JavItem>[..._items, ...fresh];
        if (_items.length > before) {
          _moreFails = 0;
          _page++;
        } else if (r.isEmpty) {
          if (++_moreFails >= 3) _moreEnd = true;
        } else {
          _page++;
          if (++_moreFails >= 2) _moreEnd = true;
        }
      });
    } catch (e) {
      if (kDebugMode) debugPrint('western more failed: $e');
      if (mounted && gen == _searchGen && ++_moreFails >= 3) {
        setState(() => _moreEnd = true);
      }
    } finally {
      if (mounted) setState(() => _moreBusy = false);
      // No auto-chain (Ruposh 2026-12-25): next page only on
      // the next bottom scroll, never by itself.
    }
  }

  @override
  void dispose() {
    _scroll.controller.removeListener(_maybeMore);
    _scroll.dispose();
    _box.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: _box,
              decoration: InputDecoration(
                hintText: 'FullPorn · xMovies · PissVids · AnalVids…',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      if (_box.text.isNotEmpty)
                        IconButton(
                          tooltip: 'Clear',
                          icon: const Icon(Icons.close),
                          onPressed: () {
                            _searchGen++;
                            _box.clear();
                            setState(() {
                              _items = <JavItem>[];
                              _busy = false;
                              _searched = false;
                            });
                          },
                        ),
                      IconButton(
                          icon: const Icon(Icons.travel_explore),
                          onPressed: _search),
                    ]),
                border: const OutlineInputBorder(),
              ),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _search(),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: AdultFilterBar(
              filter: _filter,
              savedOnly: _savedOnly,
              onChanged: (bool trailerChanged) {
                setState(() {});
                // Trailer cards are only fetched in trailer
                // mode: toggling it re-runs the search.
                if (trailerChanged && _box.text.trim().isNotEmpty) {
                  _search();
                }
              },
              onSavedOnly: (bool v) => setState(() => _savedOnly = v),
              onCategory: () async {
                final String? name = await adultCategorySheet(context);
                if (name == null || !mounted) return;
                _box.text = _categoryQuery(name);
                _search();
              },
            ),
          ),
          _verifyChips(_verify, _verifyOpened, _box.text.trim(),
              () async {
            await _search(preserve: true);
          }),
          if (_busy) const LinearProgressIndicator(),
          Expanded(
            child: _shown.isEmpty
                ? (_items.isNotEmpty && !_moreEnd
                    // Filtered-empty: keep a scrollable surface
                    // so bottom-scroll can still fetch page 2+
                    // (unmounted grid = pagination dead).
                    ? ListView(
                        controller: _scroll.controller,
                        physics:
                            const AlwaysScrollableScrollPhysics(),
                        children: <Widget>[
                          const Padding(
                              padding: EdgeInsets.only(top: 24),
                              child: Center(
                                  child: Text(
                                      'Nothing matches the filter — widen the duration'))),
                          SizedBox(
                              height: MediaQuery.sizeOf(context)
                                      .height *
                                  1.2),
                        ],
                      )
                    : Center(
                    child: _busy
                        ? const Column(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              CircularProgressIndicator(),
                              SizedBox(height: 12),
                              Text('Checking…'),
                            ],
                          )
                        : Text(_searched
                            ? (_items.isEmpty
                                ? tr('Nothing found')
                                : tr('Nothing matches the filter — widen the duration'))
                            : 'Search to load videos')))
                : _grid(context, _shown,
                    bottomPad: true,
                    controller: _scroll.controller,
                    loadingMore: _moreBusy),
          ),
        ],
      ),
    );
  }
}

/// Exclusive (top-4 first: Fapello, LeakGallery, PimpBunny, EroThots,
/// then Wetreel/Reddit) and Hentai sections. Browse + search lists;
/// tapping a card opens the same Where/Source detail, and a site
/// chip filters that site's list in-app (website = Where/Verify).
class GenericAdultScreen extends StatefulWidget {
  const GenericAdultScreen(
      {super.key, required this.title, required this.sites});
  final String title;
  final List<AdultSite> sites;
  @override
  State<GenericAdultScreen> createState() => _GenericAdultState();
}

class _GenericAdultState extends State<GenericAdultScreen> with _GateLoad {
  final TextEditingController _box = TextEditingController();
  late final _RestoreScroll _scroll =
      _RestoreScroll('generic:${widget.title}');
  late final _RestoreScroll _pordaxScroll =
      _RestoreScroll('generic:${widget.title}:pordax');
  List<JavItem> _items = <JavItem>[];
  bool _busy = true; // load starts in gateLoad: no not-found flash
  int _loadGen = 0;
  String _onlySite = ''; // '' = all sites, else one site id
  int _page = 1;
  bool _moreBusy = false;
  bool _moreEnd = false;
  int _moreFails = 0;
  // Page-1 fetch still running even after progressive paint
  // cleared _busy: _more must not interleave page 2 into it.
  bool _page1Busy = false;
  String _query = '';
  List<AdultSite> _verify = <AdultSite>[];
  final Set<String> _verifyOpened = <String>{};
  // Pordax adult Anime (Hentai screen only, 18+ gate): '' = the
  // existing Hanime/HentaiHaven browse; ecchi|harem|erotica|hentai
  // = live Pordax anime rows for that category.
  String _pordaxFilter = '';
  List<PordaxPost> _pordaxItems = <PordaxPost>[];
  // Hentai All-mode search also merges Pordax anime results
  // (strip above the Hanime/HentaiHaven grid).
  List<PordaxPost> _pordaxSearchItems = <PordaxPost>[];
  bool _pordaxBusy = false;
  bool _pordaxMoreEnd = false;
  int _pordaxPage = 1;
  int _pordaxMoreFails = 0;

  @override
  void initState() {
    super.initState();
    _scroll.controller.addListener(_maybeMore);
    _pordaxScroll.controller.addListener(_maybeMorePordax);
    gateLoad(() => _load(''));
  }

  /// Browse infinite scroll (62): next page prefetches ~9 rows
  /// before the end / on a short page. SEARCH is bottom-only
  /// (Ruposh 2026-12-25): page 2+ loads only at the very
  /// bottom, never prefetched while reading. Pordax category
  /// browse pages its own grid below.
  void _maybeMore() {
    if (_page1Busy || _moreBusy || _moreEnd || _items.isEmpty) return;
    if (widget.title == 'Hentai' && _pordaxFilter.isNotEmpty) return;
    if (_query.isNotEmpty ? _scroll.atBottom : _scroll.nearEnd) {
      _more();
    }
  }

  void _maybeMorePordax() {
    if (_pordaxFilter.isEmpty || _pordaxItems.isEmpty) return;
    if (_pordaxScroll.nearEnd) _morePordax();
  }

  void _queueMaybeMore() =>
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        // Search never auto-chains (bottom-scroll only, Ruposh
        // 2026-12-25); browse short-page chaining kept.
        if (_query.isEmpty) _maybeMore();
        _maybeMorePordax();
      });

  Future<void> _loadPordax(String filter) async {
    if (!AdultGate.open) return;
    setState(() {
      _pordaxFilter = filter;
      _pordaxBusy = true;
      _pordaxPage = 1;
      _pordaxMoreEnd = false;
      _pordaxMoreFails = 0;
      _pordaxItems = <PordaxPost>[];
    });
    _pordaxScroll.jumpTop();
    if (filter.isEmpty) {
      setState(() => _pordaxBusy = false);
      return;
    }
    final List<PordaxPost> r = await pordaxPosts(
        section: 'anime', filter: filter, page: 1);
    if (!mounted || !AdultGate.open || _pordaxFilter != filter) return;
    setState(() {
      _pordaxItems = r;
      _pordaxBusy = false;
      _pordaxMoreEnd = r.isEmpty;
    });
    _queueMaybeMore();
  }

  Future<void> _morePordax() async {
    if (_pordaxBusy || _pordaxMoreEnd || _pordaxFilter.isEmpty ||
        !AdultGate.open) {
      return;
    }
    final String filter = _pordaxFilter;
    setState(() => _pordaxBusy = true);
    final List<PordaxPost> r = await pordaxPosts(
        section: 'anime', filter: filter, page: _pordaxPage + 1);
    if (!mounted) return;
    if (_pordaxFilter != filter) {
      // Filter switched mid-page: busy must clear or the new
      // grid's infinite scroll + spinner die for its life.
      setState(() => _pordaxBusy = false);
      return;
    }
    final Set<String> seen =
        _pordaxItems.map((PordaxPost e) => '${e.provider}|${e.link}').toSet();
    final List<PordaxPost> fresh =
        r.where((PordaxPost e) => seen.add('${e.provider}|${e.link}')).toList();
    setState(() {
      _pordaxBusy = false;
      if (fresh.isEmpty) {
        // Transient empty != end (same rule as PordaxTitlesScreen):
        // retry the same page, end only after 3 empties.
        if (++_pordaxMoreFails >= 3) _pordaxMoreEnd = true;
      } else {
        _pordaxMoreFails = 0;
        _pordaxPage++;
        _pordaxItems = <PordaxPost>[..._pordaxItems, ...fresh];
      }
    });
    _queueMaybeMore();
  }

  Future<List<JavItem>> _fetchPage(String q, int page, int gen) async {
    final List<AdultSite> sites = widget.sites
        .where((AdultSite s) =>
            AdultGate.siteOn(s.id) &&
            (_onlySite.isEmpty || s.id == _onlySite))
        .toList();
    // Adult Web Series search/browse fetches ZMaal/Aagmaal/IsitMaal
    // through webSeriesSearch (all-sites mode); a single-site chip
    // still goes through genericAdultList for that site only.
    if (widget.title == 'Adult Web Series' && _onlySite.isEmpty) {
      return webSeriesSearch(q,
          enabled: AdultGate.enabledSiteIds,
          page: page,
          onItems: (List<JavItem> incoming) {
        // Progressive on every page (62 batch late), not only 1.
        if (!mounted || gen != _loadGen) return;
        final Set<String> seen = _items.map((JavItem e) => e.url).toSet();
        final List<JavItem> add =
            incoming.where((JavItem e) => seen.add(e.url)).toList();
        if (add.isNotEmpty) {
          setState(() {
            _items = <JavItem>[..._items, ...add];
            _busy = false;
          });
        }
      }, onVerify: (AdultSite v) {
        if (!mounted || gen != _loadGen) return;
        _VerifyState.noteVerify(v, q);
        if (!_verify.any((AdultSite e) => e.id == v.id)) {
          setState(() => _verify = <AdultSite>[..._verify, v]);
        }
      });
    }
    // Per-site catch: one throwing site used to lose every list and
    // leave _busy spinning forever. Progressive paint: one slow/
    // blocked site (Hanime hidden-browser 20s) must not hold the
    // other sites' daily-new cards behind a spinner.
    final List<List<JavItem>> all = await Future.wait(sites.map(
        (AdultSite s) => genericAdultList(s, q,
                page: page,
                onVerify: (AdultSite v) {
              if (!mounted || gen != _loadGen) return;
              _VerifyState.noteVerify(v, q);
              if (!_verify.any((AdultSite e) => e.id == v.id)) {
                setState(() => _verify = <AdultSite>[..._verify, v]);
              }
            }).then((List<JavItem> items) {
              if (mounted && gen == _loadGen && items.isNotEmpty) {
                final Set<String> seen =
                    _items.map((JavItem e) => e.url).toSet();
                final List<JavItem> add =
                    items.where((JavItem e) => seen.add(e.url)).toList();
                if (add.isNotEmpty) {
                  setState(() {
                    _items = <JavItem>[..._items, ...add];
                    _busy = false;
                  });
                }
              }
              return items;
            }).catchError((Object e) => <JavItem>[])));
    final Set<String> seen = <String>{};
    return all
        .expand((List<JavItem> l) => l)
        .where((JavItem i) => seen.add(i.url))
        .toList();
  }

  Future<void> _load(String q, {bool preserve = false}) async {
    if (!AdultGate.open) return;
    final int gen = ++_loadGen;
    // preserve = back from the Verify browser (58/62): keep the
    // exact list/scroll/page; cleared-site cards append below
    // instead of the grid resetting to page 1 at the top.
    setState(() {
      _busy = true;
      _page1Busy = true;
      _query = q;
      if (!preserve) {
        _page = 1;
        _moreEnd = false;
        _moreFails = 0;
        _items = <JavItem>[];
        _verify = <AdultSite>[];
      }
    });
    if (!preserve) _scroll.jumpTop();
    try {
      final List<JavItem> r = await _fetchPage(q, 1, gen);
      if (!mounted || gen != _loadGen) return;
      if (preserve) {
        final Set<String> seen = _items.map((JavItem i) => i.url).toSet();
        setState(() => _items = <JavItem>[
              ..._items,
              for (final JavItem e in r)
                if (seen.add(e.url)) e,
            ]);
      } else {
        setState(() => _items = r);
      }
    } finally {
      if (mounted && gen == _loadGen) {
        setState(() {
          _busy = false;
          _page1Busy = false;
        });
      }
      _queueMaybeMore();
    }
  }

  Future<void> _more() async {
    if (_page1Busy || _moreBusy || _moreEnd || !AdultGate.open) return;
    if (widget.title == 'Hentai' && _pordaxFilter.isNotEmpty) return;
    final int gen = _loadGen;
    setState(() => _moreBusy = true);
    final int before = _items.length;
    try {
      // _fetchPage paints per site as it lands (62 batch late);
      // this final list only fills deduped gaps.
      final List<JavItem> r = await _fetchPage(_query, _page + 1, gen);
      if (!mounted || gen != _loadGen) return;
      final Set<String> seen = _items.map((JavItem i) => i.url).toSet();
      final List<JavItem> fresh =
          r.where((JavItem i) => seen.add(i.url)).toList();
      setState(() {
        _items = <JavItem>[..._items, ...fresh];
        if (_items.length > before) {
          _moreFails = 0;
          _page++;
        } else if (r.isEmpty) {
          if (++_moreFails >= 3) _moreEnd = true;
        } else {
          _page++;
          if (++_moreFails >= 2) _moreEnd = true;
        }
      });
    } catch (e) {
      if (kDebugMode) debugPrint('generic more failed: $e');
      if (mounted && gen == _loadGen && ++_moreFails >= 3) {
        setState(() => _moreEnd = true);
      }
    } finally {
      if (mounted) setState(() => _moreBusy = false);
      _queueMaybeMore();
    }
  }

  @override
  void dispose() {
    _scroll.controller.removeListener(_maybeMore);
    _pordaxScroll.controller.removeListener(_maybeMorePordax);
    _scroll.dispose();
    _pordaxScroll.dispose();
    _box.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
          title: Text(widget.title,
              maxLines: 1, overflow: TextOverflow.ellipsis)),
      body: Column(
        children: <Widget>[
          SizedBox(
            height: 52 * fontGrow(context),
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              children: widget.sites
                  .where((AdultSite s) => AdultGate.siteOn(s.id))
                  .map((AdultSite s) {
                return Padding(
                  padding: const EdgeInsets.only(right: 8, top: 8, bottom: 8),
                  child: ActionChip(
                    avatar: Icon(
                        _onlySite == s.id
                            ? Icons.check_circle
                            : Icons.language,
                        size: 16),
                    label: Text(s.name),
                    onPressed: () {
                      if (!AdultGate.open) return;
                      // Site chip browses that site in-app; tapping
                      // again clears back to all sites.
                      setState(
                          () => _onlySite = _onlySite == s.id ? '' : s.id);
                      _load(_box.text.trim());
                    },
                  ),
                );
              }).toList(),
            ),
          ),
          if (widget.title == 'Hentai')
            SizedBox(
              height: 42 * fontGrow(context),
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                children: <Widget>[
                  // Pordax adult Anime categories (live-fetch,
                  // Anime end / Hentai screen only, 18+ gate).
                  for (final (String, String) c in const <(String, String)>[
                    ('', 'All'),
                    ('ecchi', 'Ecchi'),
                    ('harem', 'Harem'),
                    ('erotica', 'Erotica'),
                    ('hentai', 'Hentai'),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ActionChip(
                        avatar: Icon(
                            _pordaxFilter == c.$1
                                ? Icons.check_circle
                                : Icons.animation,
                            size: 16),
                        label: Text(c.$2),
                        onPressed: () => _loadPordax(c.$1),
                      ),
                    ),
                  for (final String t in const <String>[
                    'uncensored', 'censored', '3d', 'ahegao',
                    'big breasts', 'creampie', 'milf', 'schoolgirl',
                    'tentacle',
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ActionChip(
                          label: Text(t),
                          onPressed: () {
                            setState(() {
                              _pordaxFilter = '';
                              _pordaxSearchItems = <PordaxPost>[];
                            });
                            _load(t);
                          }),
                    ),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: TextField(
              controller: _box,
              decoration: InputDecoration(
                hintText: 'Search ${widget.title}…',
                prefixIcon: const Icon(Icons.search),
                border: const OutlineInputBorder(),
              ),
              onSubmitted: (String q) async {
                if (widget.title == 'Hentai' &&
                    _pordaxFilter.isEmpty &&
                    q.trim().isNotEmpty &&
                    AdultGate.open) {
                  // All mode: Hanime/HentaiHaven + Pordax anime
                  // together, neither silently dropped.
                  setState(() => _pordaxSearchItems = <PordaxPost>[]);
                  pordaxSearch(q, section: 'anime')
                      .then((List<PordaxPost> r) {
                    if (mounted && AdultGate.open) {
                      setState(() => _pordaxSearchItems = r);
                    }
                  });
                  _load(q);
                  return;
                }
                if (widget.title == 'Hentai' &&
                    _pordaxFilter.isNotEmpty &&
                    AdultGate.open) {
                  setState(() => _pordaxBusy = true);
                  final List<PordaxPost> r =
                      await pordaxSearch(q, section: 'anime');
                  if (!mounted) return;
                  setState(() {
                    _pordaxItems = r;
                    _pordaxBusy = false;
                    _pordaxMoreEnd = true;
                  });
                  return;
                }
                _load(q);
              },
            ),
          ),
          _verifyChips(_verify, _verifyOpened, _box.text.trim(),
              () async {
            await _load(_box.text.trim(), preserve: true);
          }),
          if (_busy || _pordaxBusy) const LinearProgressIndicator(),
          if (widget.title == 'Hentai' &&
              _pordaxFilter.isEmpty &&
              _pordaxSearchItems.isNotEmpty)
            SizedBox(
              height: 168,
              child: ListView.builder(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                itemCount: _pordaxSearchItems.length,
                itemBuilder: (BuildContext context, int i) => SizedBox(
                  // Portrait 3/4 poster in the 168-high strip.
                  width: 126,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 10),
                    child: PordaxCard(
                        post: _pordaxSearchItems[i], portrait: true),
                  ),
                ),
              ),
            ),
          Expanded(
            child: widget.title == 'Hentai' && _pordaxFilter.isNotEmpty
                ? (_pordaxItems.isEmpty && !_pordaxBusy
                    ? Center(child: Text(tr('Nothing found')))
                    : GridView.builder(
                        controller: _pordaxScroll.controller,
                        padding: const EdgeInsets.all(6),
                        gridDelegate:
                            const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 2,
                          crossAxisSpacing: 6,
                          mainAxisSpacing: 8,
                          // Hentai anime rows: portrait 3/4 poster
                          // like the Hanime/HentaiHaven grid.
                          childAspectRatio: 3 / 4,
                        ),
                        itemCount: _pordaxItems.length,
                        itemBuilder: (BuildContext context, int i) =>
                            PordaxCard(
                                post: _pordaxItems[i], portrait: true),
                      ))
                : _items.isEmpty && !_busy
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                              tr('No list loaded — try a site chip / search again'),
                              textAlign: TextAlign.center),
                          TextButton.icon(
                            onPressed: () => _load(_box.text.trim()),
                            icon: const Icon(Icons.refresh, size: 16),
                            label: Text(tr('Retry')),
                          ),
                          if (widget.title == 'Hentai')
                            for (final AdultSite s in widget.sites)
                              if (adultDiag[s.id] != null)
                                Padding(
                                  padding: const EdgeInsets.only(top: 8),
                                  child: Text(adultDiag[s.id]!,
                                      textAlign: TextAlign.center,
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall),
                                ),
                        ],
                      ),
                    ),
                  )
                : _grid(context, _items,
                    portrait: widget.title == 'Hentai',
                    bottomPad: _query.isNotEmpty,
                    controller: _scroll.controller,
                    loadingMore: _moreBusy),
          ),
          if (widget.title == 'Hentai' &&
              _pordaxFilter.isNotEmpty &&
              _pordaxBusy &&
              _pordaxItems.isNotEmpty)
            const Padding(
              padding: EdgeInsets.all(12),
              child: Center(child: CircularProgressIndicator()),
            ),
        ],
      ),
    );
  }
}

/// Indian Platforms: ONLY the 55 Pordax Indian OTT platforms
/// (Ruposh 2026-12-24; old 113 OTT_AG list deleted). Exact logo
/// fills the square box edge-to-edge; letter placeholder only when
/// Pordax has no logo (Funtyy/Xtreme/Nuefliks/MojFlix), never a
/// poster as logo. Tap = live Pordax titles for that platform.
class IndianPlatformsScreen extends StatefulWidget {
  const IndianPlatformsScreen({super.key});
  @override
  State<IndianPlatformsScreen> createState() => _IndianPlatformsState();
}

class _IndianPlatformsState extends State<IndianPlatformsScreen>
    with _GateLoad {
  Map<String, String> _logoOverride = const <String, String>{};

  @override
  void initState() {
    super.initState();
    gateLoad(() async {
      if (!AdultGate.open) return;
      final Map<String, String> logos = await pordaxPlatformLogos();
      if (mounted && AdultGate.open && logos.isNotEmpty) {
        setState(() => _logoOverride = logos);
      }
    });
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
          title: Text(
              'Indian Platforms (${pordaxIndianPlatforms.length})')),
      body: GridView.builder(
        padding: const EdgeInsets.all(10),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: gridCols(context, target: 115),
          crossAxisSpacing: 10,
          mainAxisSpacing: 10,
          childAspectRatio: 0.85,
        ),
        itemCount: pordaxIndianPlatforms.length,
        itemBuilder: (BuildContext context, int i) {
          final PordaxPlatform p = pordaxIndianPlatforms[i];
          final String logo = _logoOverride[p.slug] ?? p.logo;
          return InkWell(
            onTap: () {
              if (!AdultGate.open) return;
              pushOnce(
                  context,
                  opaqueRoute<void>((_) => PordaxTitlesScreen(
                            title: p.name,
                            section: 'webseries',
                            platform: p.slug,
                          )));
            },
            child: Column(
              children: <Widget>[
                // Square logo box, exact logo fills it (cover,
                // zero padding, rounded clip) like Show Platforms.
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(18),
                    child: logo.isEmpty
                        ? _posterPlaceholder(context, p.name)
                        : _ChainImage(
                            candidates: _photoCandidates(logo),
                            cacheWidth: 240,
                            placeholder: (BuildContext c, bool loading) =>
                                _posterPlaceholder(c, p.name,
                                    loading: loading)),
                  ),
                ),
                const SizedBox(height: 4),
                Text(p.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 11, fontWeight: FontWeight.w700)),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// One Pordax post card (16:9 poster, title, pill/language).
/// Shared by Indian Platforms titles, Vivamax/TBONX, Hentai anime
/// rows and Show 'Adult Web Series' search.
class PordaxCard extends StatelessWidget {
  const PordaxCard({super.key, required this.post, this.portrait = false});
  final PordaxPost post;
  // Hentai anime rows only: portrait 3/4 poster, chip on poster,
  // no title row under it (same card as Hanime/HentaiHaven).
  // Indian/Vivamax/TBONX/web-series keep 16:9 + title.
  final bool portrait;

  @override
  Widget build(BuildContext context) {
    final String sub = <String>[
      if (post.pill.isNotEmpty) post.pill,
      if (post.language.isNotEmpty) post.language,
      if (post.platform.isNotEmpty) post.platform,
    ].join(' · ');
    return InkWell(
      onTap: () {
        if (!AdultGate.open) return;
        pushOnce(
            context,
            opaqueRoute<void>((_) => PordaxDetailScreen(post: post)));
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          AspectRatio(
            aspectRatio: portrait ? 3 / 4 : 16 / 9,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  if (post.image.isEmpty)
                    _posterPlaceholder(context, post.title)
                  else
                    _ChainImage(
                        candidates: _photoCandidates(post.image),
                        cacheWidth: 480,
                        placeholder: (BuildContext c, bool loading) =>
                            _posterPlaceholder(c, post.title,
                                loading: loading)),
                  if (portrait && sub.isNotEmpty)
                    Positioned(
                      left: 6,
                      bottom: 6,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.62),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                              color: Colors.white.withValues(alpha: 0.18)),
                        ),
                        child: Text(sub,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Colors.white,
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600)),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (!portrait) const SizedBox(height: 4),
          if (!portrait)
            Text(post.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    fontSize: 12, fontWeight: FontWeight.w600)),
          if (!portrait && sub.isNotEmpty)
            Text(sub,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 10, color: Colors.grey)),
        ],
      ),
    );
  }
}

/// Live Pordax titles for one section/platform (Indian platform,
/// Vivamax, TBONX, anime category). Search stays inside the same
/// section; Load more pages the Worker posts route.
class PordaxTitlesScreen extends StatefulWidget {
  const PordaxTitlesScreen({
    super.key,
    required this.title,
    required this.section,
    this.platform = '',
    this.filter = '',
  });
  final String title;
  final String section; // webseries | vivamax | tbonx | anime
  final String platform; // Indian platform slug, '' otherwise
  final String filter; // anime: ecchi | harem | erotica | hentai
  @override
  State<PordaxTitlesScreen> createState() => _PordaxTitlesState();
}

class _PordaxTitlesState extends State<PordaxTitlesScreen> with _GateLoad {
  final TextEditingController _box = TextEditingController();
  final ScrollController _scroll = ScrollController();
  List<PordaxPost> _items = <PordaxPost>[];
  bool _busy = true;
  bool _moreBusy = false;
  bool _moreEnd = false;
  bool _searched = false;
  int _page = 1;
  int _gen = 0;
  int _moreFails = 0;

  @override
  void initState() {
    super.initState();
    // Infinite scroll (Load more button was the complaint): next
    // page loads as the grid nears its end, no tap needed.
    _scroll.addListener(() {
      if (_scroll.hasClients &&
          _scroll.position.pixels >
              _scroll.position.maxScrollExtent - 600) {
        _more();
      }
    });
    gateLoad(() => _load());
  }

  Future<void> _load() async {
    if (!AdultGate.open) return;
    final int gen = ++_gen;
    setState(() {
      _busy = true;
      _searched = false;
      _page = 1;
      _moreEnd = false;
    });
    final List<PordaxPost> r = await pordaxPosts(
        section: widget.section,
        platform: widget.platform,
        filter: widget.filter,
        page: 1);
    if (!mounted || gen != _gen) return;
    setState(() {
      _items = r;
      _busy = false;
      _moreFails = 0;
      _moreEnd = r.isEmpty;
    });
    _prefetchIfShort();
  }

  Future<void> _search(String q) async {
    if (!AdultGate.open) return;
    if (q.trim().isEmpty) {
      await _load();
      return;
    }
    final int gen = ++_gen;
    setState(() {
      _busy = true;
      _searched = true;
    });
    List<PordaxPost> r =
        await pordaxSearch(q, section: widget.section);
    if (!mounted || gen != _gen) return;
    // Inside one Indian platform, search must stay in that
    // platform: the Worker search is section-wide and returned
    // other platforms' titles under this platform's name.
    if (widget.platform.isNotEmpty) {
      final String want = widget.title.toLowerCase();
      final List<PordaxPost> mine = r
          .where((PordaxPost e) =>
              e.platform.toLowerCase() == want ||
              e.platform.toLowerCase().replaceAll(' ', '-') ==
                  widget.platform ||
              e.title.toLowerCase().contains(want))
          .toList();
      // Same title/episode from another provider is a backup
      // source, not another platform's junk: dropping it left
      // Lady Conductor on one dead host. Keep exact-episode
      // matches behind this platform's own rows, labelled by
      // their provider in the card sub-line.
      String core(String t) => t
          .toLowerCase()
          .replaceAll(RegExp(r'[^a-z0-9]+'), ' ')
          // Episode markers differ per provider (E6 vs Episode 6
          // vs S01E06): unstripped, the same episode's backup
          // never core-matched and was dropped.
          .replaceAll(
              RegExp(r'\b(s\d{1,2} ?e\d{1,3}|episode \d{1,3}|ep ?\d{1,3}|e\d{1,3})\b'),
              ' ')
          .replaceAll(
              RegExp(r'\b(202\d|hindi|xxx|web|series|originals|ullu|chill)\b'),
              ' ')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      final Set<String> cores = mine.map((PordaxPost e) => core(e.title)).toSet();
      final List<PordaxPost> backups = r
          .where((PordaxPost e) =>
              !mine.contains(e) && cores.contains(core(e.title)))
          .toList();
      if (mine.isNotEmpty) r = <PordaxPost>[...mine, ...backups];
    }
    setState(() {
      _items = r;
      _busy = false;
      _moreEnd = true;
    });
  }

  Future<void> _more() async {
    if (_moreBusy || _moreEnd || _searched || !AdultGate.open) return;
    final int gen = _gen;
    setState(() => _moreBusy = true);
    final List<PordaxPost> r = await pordaxPosts(
        section: widget.section,
        platform: widget.platform,
        filter: widget.filter,
        page: _page + 1);
    // Search/load bumped the gen mid-page: _moreBusy must still
    // clear, or infinite scroll + the footer spinner died for
    // the rest of the screen's life.
    if (!mounted) return;
    if (gen != _gen) {
      setState(() => _moreBusy = false);
      return;
    }
    final Set<String> seen =
        _items.map((PordaxPost p) => '${p.provider}|${p.link}').toSet();
    final List<PordaxPost> fresh = r
        .where((PordaxPost p) => seen.add('${p.provider}|${p.link}'))
        .toList();
    setState(() {
      _moreBusy = false;
      if (fresh.isEmpty) {
        // One empty page is not the end: a transient Worker/upstream
        // failure (or an all-duplicate page) used to kill infinite
        // scroll for the screen's life and skip the page. Retry the
        // same page on the next scroll; end only after 3 empties.
        if (++_moreFails >= 3) _moreEnd = true;
      } else {
        _moreFails = 0;
        _page++;
        _items = <PordaxPost>[..._items, ...fresh];
      }
    });
    _prefetchIfShort();
  }

  /// A short first page never scrolls, so the scroll listener
  /// never fires: prefetch until the grid can scroll or ends.
  void _prefetchIfShort() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _moreBusy || _moreEnd || _searched) return;
      if (!_scroll.hasClients ||
          _scroll.position.maxScrollExtent <= 0) {
        _more();
      }
    });
  }

  @override
  void dispose() {
    _box.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
          title: Text(widget.title,
              maxLines: 1, overflow: TextOverflow.ellipsis)),
      body: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: TextField(
              controller: _box,
              decoration: InputDecoration(
                hintText: 'Search ${widget.title}…',
                prefixIcon: const Icon(Icons.search),
                border: const OutlineInputBorder(),
              ),
              onSubmitted: _search,
            ),
          ),
          if (_busy) const LinearProgressIndicator(),
          Expanded(
            child: _items.isEmpty && !_busy
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(tr('Nothing found'),
                              textAlign: TextAlign.center),
                          TextButton(
                              onPressed: _load,
                              child: Text(tr('Retry'))),
                        ],
                      ),
                    ),
                  )
                : GridView.builder(
                    controller: _scroll,
                    padding: const EdgeInsets.all(6),
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 2,
                      crossAxisSpacing: 6,
                      mainAxisSpacing: 8,
                      // Anime (hentai) rows portrait 3/4; Indian/
                      // Vivamax/TBONX keep the 16:9 card extent.
                      childAspectRatio:
                          widget.section == 'anime' ? 3 / 4 : 1.18,
                    ),
                    itemCount: _items.length,
                    itemBuilder: (BuildContext context, int i) => PordaxCard(
                        post: _items[i],
                        portrait: widget.section == 'anime'),
                  ),
          ),
          if (_moreBusy)
            const Padding(
              padding: EdgeInsets.all(12),
              child: Center(child: CircularProgressIndicator()),
            ),
        ],
      ),
    );
  }
}

/// Pordax title detail: meta (synopsis/poster/linkList), episode
/// list when the meta carries episodesLink, Play in the existing
/// mini player. Stream servers resolve through the Worker; a
/// failed server auto-nexts inside the mini player queue.
class PordaxDetailScreen extends StatefulWidget {
  const PordaxDetailScreen({super.key, required this.post});
  final PordaxPost post;
  @override
  State<PordaxDetailScreen> createState() => _PordaxDetailState();
}

class _PordaxDetailState extends State<PordaxDetailScreen> with _GateLoad {
  PordaxMeta? _meta;
  List<PordaxEpisode> _episodes = <PordaxEpisode>[];
  // Every linkGroup with episodesLink is a season: only the first
  // group was loaded, so season 2+ never existed in the selector.
  List<List<PordaxEpisode>> _episodeGroups = <List<PordaxEpisode>>[];
  String _episodesUrl = '';
  bool _busy = true;
  // Late backup servers stream into the open mini player instead
  // of blocking first play (see _queueOwn).
  final StreamController<List<MiniVariant>> _backupFeed =
      StreamController<List<MiniVariant>>.broadcast();

  @override
  void initState() {
    super.initState();
    gateLoad(_load);
  }

  @override
  void dispose() {
    _backupFeed.close();
    super.dispose();
  }

  Future<void> _load() async {
    if (!AdultGate.open) return;
    final PordaxMeta? meta =
        await pordaxMeta(widget.post.provider, widget.post.link);
    if (!mounted || !AdultGate.open) return;
    List<List<PordaxEpisode>> groups = <List<PordaxEpisode>>[];
    String epsUrl = '';
    if (meta != null) {
      final List<String> urls = <String>[
        for (final PordaxLinkGroup g in meta.linkList)
          if (g.episodesLink.isNotEmpty) g.episodesLink,
      ];
      if (urls.isNotEmpty) {
        epsUrl = urls.first;
        groups = await Future.wait(urls.map(
            (String u) => pordaxEpisodes(widget.post.provider, u)));
        groups = groups
            .where((List<PordaxEpisode> g) => g.isNotEmpty)
            .toList();
      }
    }
    if (!mounted || !AdultGate.open) return;
    setState(() {
      _meta = meta;
      _episodeGroups = groups;
      _episodes = groups.isEmpty ? <PordaxEpisode>[] : groups.first;
      _episodesUrl = epsUrl;
      _busy = false;
    });
  }

  String get _type => _meta?.type ?? 'series';

  /// Source name is the platform (Vivamax/TBONX/Ullu/Chill), never
  /// the provider slug (moviekhhd leaked into Source gear).
  String get _siteName => widget.post.platform.isNotEmpty
      ? widget.post.platform
      : (pordaxSectionName(widget.post.section).isNotEmpty
          ? pordaxSectionName(widget.post.section)
          : 'Pordax');

  List<MiniVariant> _lastQueue = const <MiniVariant>[];

  /// Episode number the title itself carries (E6 / Episode 5):
  /// single-episode posts opened as Ep 1 in the mini player.
  int get _titleEpisode => _epOf(widget.post.title) ?? 1;

  /// Direct links that are really episodes (distinct episode
  /// numbers in their titles, no episodesLink): they were flattened
  /// into the server queue, so auto-next jumped episodes and no
  /// episode selector existed. Server groups (same/no episode
  /// number) stay servers.
  List<PordaxDirectLink> get _directEpisodes {
    if (_episodes.isNotEmpty || _meta == null) {
      return const <PordaxDirectLink>[];
    }
    final List<PordaxDirectLink> direct = <PordaxDirectLink>[
      for (final PordaxLinkGroup g in _meta!.linkList) ...g.directLinks,
    ];
    final Set<int> nums = <int>{
      for (final PordaxDirectLink d in direct)
        if (_epOf(d.title) != null) _epOf(d.title)!,
    };
    if (direct.length < 2 || nums.length < 2) {
      return const <PordaxDirectLink>[];
    }
    final List<PordaxDirectLink> eps = direct
        .where((PordaxDirectLink d) => _epOf(d.title) != null)
        .toList()
      ..sort((PordaxDirectLink a, PordaxDirectLink b) =>
          _epOf(a.title)!.compareTo(_epOf(b.title)!));
    // One row per episode number (first server wins; its proxy
    // twin rides in also).
    final Set<int> seen = <int>{};
    return eps
        .where((PordaxDirectLink d) => seen.add(_epOf(d.title)!))
        .toList();
  }

  PordaxDirectLink? _directEpisodeAt(int ep) {
    for (final PordaxDirectLink d in _directEpisodes) {
      if (_epOf(d.title) == ep) return d;
    }
    final List<PordaxDirectLink> eps = _directEpisodes;
    return (ep - 1 >= 0 && ep - 1 < eps.length) ? eps[ep - 1] : null;
  }

  /// Episode number a title carries (S01E06 / Episode 5 / E6), or
  /// null when it carries none. SxxExx has no word boundary before
  /// the E, so the plain \be pattern missed it (opened as Ep 1).
  static int? _epOf(String t) {
    final RegExpMatch? m = RegExp(
            r'(?:\bs\d{1,2}\s*e|\b(?:episode|ep|e)\s*)0*(\d{1,3})\b',
            caseSensitive: false)
        .firstMatch(t);
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  String _coreTitle(String t) => t
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), ' ')
      // Episode markers differ per provider (E6 vs Episode 6 vs
      // S01E06): unstripped, the same episode's other-provider
      // backup never core-matched (Lady Conductor class).
      .replaceAll(
          RegExp(
              r'\b(s\d{1,2} ?e\d{1,3}|episode \d{1,3}|ep ?\d{1,3}|e\d{1,3})\b'),
          ' ')
      .replaceAll(
          RegExp(
              r'\b(202\d|hindi|xxx|web|series|originals|ullu|chill|episode|ep)\b'),
          ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  /// Stream variants for playable links: every direct link of the
  /// title (not only the first), proxy + raw file as separate
  /// auto-next rows, probed before queueing so green means proven
  /// and a dead first host auto-nexts instead of black-buffering.
  Future<List<MiniVariant>> _variantsFor(String link,
      {String provider = '',
      String site = '',
      List<String> also = const <String>[]}) async {
    if (!AdultGate.open) return const <MiniVariant>[];
    final String prov = provider.isEmpty ? widget.post.provider : provider;
    final String siteName = site.isEmpty ? _siteName : site;
    final List<String> links = <String>{
      link,
      ...also.where((String e) => e.isNotEmpty),
    }.toList();
    // Only opaque ids (mk:ID:N, ak:...:N, castle://...) go to the
    // stream endpoint. Direct media URLs and Worker proxy twins
    // were also sent there: the endpoint answered []/junk for them,
    // doubling resolve calls and delaying first play; they are
    // already playable rows (added below).
    bool isMedia(String l) =>
        l.contains('/pordax/media?') ||
        RegExp(r'\.(mp4|m3u8|mkv|webm|m4v)(\?|$)').hasMatch(l);
    final List<String> ids =
        links.where((String l) => !isMedia(l)).toList();
    final List<String> media =
        links.where(isMedia).toList();
    List<PordaxStream> streams = <PordaxStream>[
      for (final List<PordaxStream> r in await Future.wait(
          ids.map((String l) => pordaxStream(prov, l, _type))))
        ...r,
    ];
    if (streams.isEmpty && ids.isNotEmpty) {
      // Type in meta is a claim (Lady Conductor: movie/series flip
      // returned 0): try the other type before giving up.
      streams = <PordaxStream>[
        for (final List<PordaxStream> r in await Future.wait(ids.map(
            (String l) => pordaxStream(
                prov, l, _type == 'movie' ? 'series' : 'movie'))))
          ...r,
      ];
    }
    final Set<String> seen = <String>{};
    final List<MiniVariant> rows = <MiniVariant>[];
    void addRow(String url, PordaxStream s, String suffix) {
      if (url.isEmpty || !seen.add(url)) return;
      // "English Sub" server with no subtitle track is a false
      // claim: name it plainly; real tracks ride in subs.
      String server = s.server.trim();
      if (server.toLowerCase().contains('sub') && s.subs.isEmpty) {
        server = 'Server';
      }
      rows.add(MiniVariant(
        url: url,
        // Raw upstream hosts gate on the Pordax referer (403
        // without it): the Direct twin must carry it, the Worker
        // proxy row sets it server-side and needs none.
        referer: suffix == 'Direct' ? 'https://pordax.pages.dev/' : '',
        label: <String>[
          if (server.isNotEmpty) server,
          if (suffix.isNotEmpty) suffix,
          if (s.subs.isNotEmpty) '${s.subs.length} subs',
        ].join(' · '),
        siteName: siteName,
        quality:
            int.tryParse(s.quality.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0,
        status: 1,
        subs: <MiniSub>[
          for (final PordaxSub x in s.subs) MiniSub(x.label, x.url),
        ],
      ));
    }

    for (final PordaxStream s in streams) {
      addRow(s.link, s, '');
      if (s.directUrl.isNotEmpty && s.directUrl != s.link) {
        addRow(s.directUrl, s, 'Direct');
      }
    }
    // Direct media links from meta (webseries MP4 + proxy twin)
    // are rows in their own right, beside any stream-endpoint
    // servers: proxy first (referer-safe), raw file as Direct.
    for (final String l in media) {
      if (!seen.add(l)) continue;
      final bool proxy = l.contains('/pordax/media?');
      rows.add(MiniVariant(
          url: l,
          label: proxy ? 'Server' : 'Direct',
          siteName: siteName,
          referer: proxy ? '' : 'https://pordax.pages.dev/',
          status: 1));
    }
    // Probe in parallel, bounded to the first 12 rows (the rest
    // stay honest yellow): green proven only, red last. Probing
    // every link of every group unbounded delayed first play.
    // Probe in batches of 4, first 16 rows: 12-16 parallel HLS
    // probes (playlist+variant+segment each) tripped the segment
    // host / Worker media fallback into 403s that a single player
    // fetch does not hit — probe storm made playable rows yellow
    // and competed with the player itself.
    final List<int> statuses =
        List<int>.filled(rows.length, 1);
    for (int start = 0; start < rows.length && start < 16; start += 4) {
      final int end =
          start + 4 > rows.length ? rows.length : start + 4;
      final List<int> batch = await Future.wait(<Future<int>>[
        for (int i = start; i < end; i++)
          // Probe exactly as the player will fetch (referer
          // included), or gated Direct rows probe yellow/red
          // while they would play, and vice versa.
          probeStreamUrl(rows[i].url, referer: rows[i].referer)
              .timeout(const Duration(seconds: 7), onTimeout: () => 1),
      ]);
      for (int i = start; i < end; i++) {
        statuses[i] = batch[i - start];
      }
      // A proven green in the head batch is enough to start:
      // remaining rows stay honest yellow, first play is not
      // held for the whole ladder's probes.
      if (batch.contains(2)) break;
    }
    final List<MiniVariant> probed = <MiniVariant>[
      for (int i = 0; i < rows.length; i++)
        MiniVariant(
          url: rows[i].url,
          label: rows[i].label,
          siteName: rows[i].siteName,
          quality: rows[i].quality,
          referer: rows[i].referer,
          status: statuses[i],
          subs: rows[i].subs,
        ),
    ];
    int capQ(MiniVariant v) => v.quality > 1080 ? 1080 : v.quality;
    probed.sort((MiniVariant a, MiniVariant b) {
      final int st = (b.status ?? 1).compareTo(a.status ?? 1);
      if (st != 0) return st;
      final int q = capQ(b).compareTo(capQ(a));
      if (q != 0) return q;
      return a.quality.compareTo(b.quality);
    });
    return probed;
  }

  /// Full queue: this title's own links first, then the same
  /// title+episode from other Pordax providers as separate backup
  /// rows (webseries lane). One dead host must not end playback
  /// while another site carries the same episode.
  /// Own servers only: first play must not wait for the backup
  /// search+meta+stream+probe chain (that wait was the long
  /// Finding.../0:00 spinner, and past the mini player's 50 s
  /// loader cap the whole queue read empty). Backups resolve in
  /// parallel and stream in through [_backupFeed].
  Future<List<MiniVariant>> _queueOwn(String link,
      {List<String> also = const <String>[], int episode = 1}) async {
    final List<MiniVariant> own = await _variantsFor(link, also: also);
    _lastQueue = own;
    // Fire-and-forget backup lane; failures stay silent (own rows
    // already playing), successes append as auto-next rows.
    _backupsFor(episode).then((List<MiniVariant> backups) {
      if (backups.isEmpty || _backupFeed.isClosed) return;
      final Set<String> seen = _lastQueue.map((MiniVariant v) => v.url).toSet();
      _lastQueue = <MiniVariant>[
        ..._lastQueue,
        for (final MiniVariant v in backups)
          if (seen.add(v.url)) v,
      ];
      _backupFeed.add(backups);
    }).catchError((Object _) {});
    return own;
  }

  Future<List<MiniVariant>> _backupsFor(int episode) async {
    Future<List<MiniVariant>> backupsF() async {
      // Every Pordax section (Vivamax/TBONX/anime too), not only
      // webseries: one dead host must not end playback while
      // another provider in the same section carries the title.
      final String core = _coreTitle(widget.post.title);
      if (core.isEmpty) return const <MiniVariant>[];
      final List<PordaxPost> found =
          await pordaxSearch(core, section: widget.post.section);
      final List<PordaxPost> others = found
          .where((PordaxPost e) =>
              e.provider != widget.post.provider &&
              _coreTitle(e.title) == core)
          .take(3)
          .toList();
      final List<List<MiniVariant>> all =
          await Future.wait(others.map((PordaxPost e) async {
        final PordaxMeta? meta = await pordaxMeta(e.provider, e.link);
        // Episode guard: when the backup meta's groups/links carry
        // episode numbers, keep only THIS episode's links — a
        // series-page backup must not auto-next into a wrong
        // episode. No markers anywhere = server groups, keep all.
        final List<(int?, String)> tagged = <(int?, String)>[
          if (meta != null)
            for (final PordaxLinkGroup g in meta.linkList)
              for (final PordaxDirectLink d in g.directLinks) ...<
                  (int?, String)>[
                (_epOf(d.title) ?? _epOf(g.title), d.link),
                if (d.playUrl.isNotEmpty)
                  (_epOf(d.title) ?? _epOf(g.title), d.playUrl),
              ],
        ];
        final bool marked = tagged.any(((int?, String) x) => x.$1 != null);
        final List<String> links = <String>[
          for (final (int?, String) x in tagged)
            if (!marked || x.$1 == episode) x.$2,
        ];
        return _variantsFor(links.isEmpty ? e.link : links.first,
            provider: e.provider,
            // Backup row, never the provider slug as site name.
            site: '$_siteName · backup',
            also: links.skip(1).toList());
      }));
      return <MiniVariant>[for (final List<MiniVariant> r in all) ...r];
    }

    // Bounded: a hung backup search must not hold the feed (or a
    // refresh) forever; own rows are already playing by now.
    return backupsF().timeout(const Duration(seconds: 45),
        onTimeout: () => const <MiniVariant>[]);
  }

  void _play(String link,
      {int episode = 1,
      int season = 1,
      List<String> also = const <String>[]}) {
    if (!AdultGate.open) return;
    final PordaxPost post = widget.post;
    final int ep =
        (_episodes.isEmpty && _directEpisodes.isEmpty)
            ? _titleEpisode
            : episode;
    pushOnce(
        context,
        opaqueRoute<void>((_) => MiniWatchScreen(
                  title: _meta?.title.isNotEmpty == true
                      ? _meta!.title
                      : post.title,
                  poster: _meta?.image.isNotEmpty == true
                      ? _meta!.image
                      : post.image,
                  about: _meta?.synopsis ?? '',
                  meta: <String>[
                    tr('ADULT 18+'),
                    _siteName,
                    // No language/sub claim here: _lastQueue is
                    // empty (or stale from a previous title) when
                    // this meta line is built, before variants
                    // resolve. Proven tracks show in the gear.
                    if (post.pill.isNotEmpty) post.pill,
                  ].join(' · '),
                  emptyNote: tr('Stream not found — try Refresh / Verify'),
                  loadVariants: () =>
                      _queueOwn(link, also: also, episode: ep),
                  // Backup providers append live (auto-next tail)
                  // without blocking first play.
                  variantUpdates: () => _backupFeed.stream,
                  // Refresh re-resolves fresh (own now, backups
                  // stream in again), and the old report lists
                  // every row tried after ALL sources fail.
                  refreshVariants: () =>
                      _queueOwn(link, also: also, episode: ep),
                  reportSources: () => <MiniReportSource>[
                    for (final MiniVariant v in _lastQueue)
                      MiniReportSource(
                        name: v.siteName,
                        title: v.label,
                        url: post.link,
                        streamUrl: v.url,
                        failed: v.status == 0,
                        best: _lastQueue.isNotEmpty &&
                            v.url == _lastQueue.first.url,
                      ),
                  ],
                  seasons: _directEpisodes.isNotEmpty
                      ? const <int>[1]
                      : <int>[
                          for (int i = 0; i < _episodeGroups.length; i++)
                            i + 1
                        ],
                  season: _directEpisodes.isNotEmpty ||
                          _episodeGroups.isNotEmpty
                      ? season
                      : 0,
                  episode: ep,
                  episodeTotal: _directEpisodes.isNotEmpty
                      ? _directEpisodes.length
                      : (season - 1 >= 0 &&
                              season - 1 < _episodeGroups.length
                          ? _episodeGroups[season - 1].length
                          : _episodes.length),
                  loadEpisode: _directEpisodes.isNotEmpty
                      ? (int season, int ep) async {
                          final PordaxDirectLink? d =
                              _directEpisodeAt(ep);
                          if (d == null) {
                            return const MiniEpisodeData(
                                variants: <MiniVariant>[]);
                          }
                          return MiniEpisodeData(
                            variants: await _queueOwn(d.link,
                                also: <String>[
                                  if (d.playUrl.isNotEmpty) d.playUrl,
                                ],
                                episode: ep),
                            episodeTotal: _directEpisodes.length,
                          );
                        }
                      : _episodeGroups.isEmpty
                          ? null
                          : (int season, int ep) async {
                              final int gi = season - 1;
                              if (gi < 0 || gi >= _episodeGroups.length) {
                                return const MiniEpisodeData(
                                    variants: <MiniVariant>[]);
                              }
                              final List<PordaxEpisode> eps =
                                  _episodeGroups[gi];
                              // Episode numbers in titles win over
                              // list position (specials/ep0 shift
                              // every later index by one).
                              PordaxEpisode? hit;
                              for (final PordaxEpisode e in eps) {
                                if (_epOf(e.title) == ep) hit = e;
                              }
                              hit ??= (ep - 1 >= 0 && ep - 1 < eps.length)
                                  ? eps[ep - 1]
                                  : null;
                              if (hit == null) {
                                return MiniEpisodeData(
                                    variants: const <MiniVariant>[],
                                    episodeTotal: eps.length);
                              }
                              return MiniEpisodeData(
                                variants: await _queueOwn(hit.link,
                                    episode: ep),
                                episodeTotal: eps.length,
                              );
                            },
                )));
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    final PordaxPost post = widget.post;
    final String poster =
        _meta?.image.isNotEmpty == true ? _meta!.image : post.image;
    final List<PordaxDirectLink> direct = <PordaxDirectLink>[
      if (_meta != null)
        for (final PordaxLinkGroup g in _meta!.linkList) ...g.directLinks,
    ];
    return Scaffold(
      appBar: AppBar(
          title: Text(post.title,
              maxLines: 1, overflow: TextOverflow.ellipsis)),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: <Widget>[
          AspectRatio(
            aspectRatio: 16 / 9,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: poster.isEmpty
                  ? _posterPlaceholder(context, post.title)
                  : _ChainImage(
                      candidates: _photoCandidates(poster),
                      cacheWidth: 720,
                      placeholder: (BuildContext c, bool loading) =>
                          _posterPlaceholder(c, post.title,
                              loading: loading)),
            ),
          ),
          const SizedBox(height: 10),
          Text(
              _meta?.title.isNotEmpty == true ? _meta!.title : post.title,
              style: const TextStyle(
                  fontSize: 17, fontWeight: FontWeight.w800)),
          if (_busy) ...<Widget>[
            const SizedBox(height: 10),
            const LinearProgressIndicator(),
          ],
          if ((_meta?.synopsis ?? '').isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            Text(_meta!.synopsis),
          ],
          const SizedBox(height: 14),
          if (_episodes.isNotEmpty) ...<Widget>[
            FilledButton.icon(
              onPressed: () => _play(_episodes.first.link),
              icon: const Icon(Icons.play_arrow),
              label: Text(tr('Play Now')),
            ),
            const SizedBox(height: 12),
            Text('${tr('Episodes')} (${_episodes.length})',
                style: const TextStyle(
                    fontSize: 15, fontWeight: FontWeight.w700)),
            for (int gi = 0; gi < _episodeGroups.length; gi++) ...<Widget>[
              if (_episodeGroups.length > 1)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text('Season ${gi + 1}',
                      style: const TextStyle(
                          fontSize: 13, fontWeight: FontWeight.w700)),
                ),
              for (int i = 0; i < _episodeGroups[gi].length; i++)
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.play_circle_outline),
                  title: Text(_episodeGroups[gi][i].title.isEmpty
                      ? 'Episode ${i + 1}'
                      : _episodeGroups[gi][i].title),
                  onTap: () => _play(_episodeGroups[gi][i].link,
                      season: gi + 1,
                      episode:
                          _epOf(_episodeGroups[gi][i].title) ?? i + 1),
                ),
            ],
          ] else if (_directEpisodes.isNotEmpty) ...<Widget>[
            FilledButton.icon(
              onPressed: () {
                final PordaxDirectLink d = _directEpisodes.first;
                _play(d.link,
                    episode: _epOf(d.title) ?? 1,
                    also: <String>[
                      if (d.playUrl.isNotEmpty) d.playUrl,
                    ]);
              },
              icon: const Icon(Icons.play_arrow),
              label: Text(tr('Play Now')),
            ),
            const SizedBox(height: 12),
            Text('${tr('Episodes')} (${_directEpisodes.length})',
                style: const TextStyle(
                    fontSize: 15, fontWeight: FontWeight.w700)),
            for (final PordaxDirectLink d in _directEpisodes)
              ListTile(
                dense: true,
                leading: const Icon(Icons.play_circle_outline),
                title: Text(d.title.isEmpty
                    ? 'Episode ${_epOf(d.title) ?? ''}'
                    : d.title),
                onTap: () => _play(d.link,
                    episode: _epOf(d.title) ?? 1,
                    also: <String>[
                      if (d.playUrl.isNotEmpty) d.playUrl,
                    ]),
              ),
          ] else if (direct.isNotEmpty) ...<Widget>[
            FilledButton.icon(
              onPressed: () => _play(direct.first.link, also: <String>[
                for (final PordaxDirectLink d in direct) ...<String>[
                  d.link,
                  if (d.playUrl.isNotEmpty) d.playUrl,
                ],
              ]),
              icon: const Icon(Icons.play_arrow),
              label: Text(tr('Play Now')),
            ),
            if (direct.length > 1)
              for (final PordaxDirectLink d in direct)
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.play_circle_outline),
                  title: Text(d.title.isEmpty ? 'Server' : d.title),
                  onTap: () => _play(d.link, also: <String>[
                    for (final PordaxDirectLink x in direct) ...<String>[
                      x.link,
                      if (x.playUrl.isNotEmpty) x.playUrl,
                    ],
                  ]),
                ),
          ] else if (!_busy) ...<Widget>[
            // Meta carried no playable group (or failed): one honest
            // Play attempt straight from the post link; the mini
            // player shows its empty note if no stream resolves.
            FilledButton.icon(
              onPressed: () => _play(post.link),
              icon: const Icon(Icons.play_arrow),
              label: Text(tr('Play Now')),
            ),
            if (_episodesUrl.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(tr('Nothing found'),
                    style: const TextStyle(color: Colors.grey)),
              ),
          ],
        ],
      ),
    );
  }
}

class _PlatformSearchScreen extends StatefulWidget {
  const _PlatformSearchScreen({required this.name});
  final String name;
  @override
  State<_PlatformSearchScreen> createState() => _PlatformSearchState();
}

class _PlatformSearchState extends State<_PlatformSearchScreen> with _GateLoad {
  late final _RestoreScroll _scroll =
      _RestoreScroll('studio:${widget.name}');
  List<JavItem> _items = <JavItem>[];
  bool _busy = true;
  int _page = 1;
  bool _moreBusy = false;
  bool _moreEnd = false;
  int _moreFails = 0;
  final AdultSearchFilter _filter = AdultSearchFilter();
  bool _savedOnly = false;
  List<JavItem> get _shown {
    List<JavItem> out = adultFilterApply(_items, _filter, ignoreTrailer: true);
    if (_savedOnly) {
      out = <JavItem>[
        for (final JavItem i in out)
          if (javSaved.has(i.url) ||
              (i.code.isNotEmpty && javSaved.has(i.code)))
            i,
      ];
    }
    return out;
  }

  void _load() {
    if (!AdultGate.open) return;
    setState(() {
      _busy = true;
      _page = 1;
      _moreEnd = false;
      _moreFails = 0;
      _items = <JavItem>[];
    });
    final Map<String, List<JavItem>> bySite =
        <String, List<JavItem>>{};
    studioSearch(widget.name,
            enabled: AdultGate.enabledSiteIds,
            onItems: (String siteId, List<JavItem> items) {
      if (!mounted) return;
      bySite[siteId] = <JavItem>[...?bySite[siteId], ...items];
      setState(() => _items = _studioProgressive(bySite));
    }).then((List<JavItem> r) {
      if (!mounted) return;
      setState(() {
        _items = r;
        _busy = false;
      });
    }).catchError((Object e) {
      if (kDebugMode) debugPrint('platform search failed: $e');
      if (mounted) setState(() => _busy = false);
    });
  }

  /// Bottom-scroll pagination (Ruposh 2026-12-25): next page
  /// only at the very bottom, never prefetched mid-scroll; the
  /// scroll position survives back from a card / re-enter.
  void _maybeMore() {
    if (_busy || _moreBusy || _moreEnd || _items.isEmpty) return;
    if (_scroll.atBottom) _more();
  }

  Future<void> _more() async {
    if (_busy || _moreBusy || _moreEnd || !AdultGate.open) return;
    setState(() => _moreBusy = true);
    final int before = _items.length;
    try {
      // Progressive like page 1 (62 batch late / mixed xMovies):
      // each site's deduped cards append as it lands (durations
      // learned at once so twin cards badge over placeholders);
      // visible cards never reshuffle, final list fills gaps.
      final List<JavItem> r = await studioSearch(widget.name,
          enabled: AdultGate.enabledSiteIds,
          page: _page + 1,
          onItems: (String siteId, List<JavItem> items) {
        if (!mounted) return;
        final Set<String> seen = _items.map((JavItem e) => e.url).toSet();
        final List<JavItem> add =
            items.where((JavItem e) => seen.add(e.url)).toList();
        if (add.isNotEmpty) {
          _learnDurations(add);
          setState(() => _items = <JavItem>[..._items, ...add]);
        }
      });
      if (!mounted) return;
      final Set<String> seen = _items.map((JavItem e) => e.url).toSet();
      final List<JavItem> fresh =
          r.where((JavItem e) => seen.add(e.url)).toList();
      setState(() {
        _items = <JavItem>[..._items, ...fresh];
        if (_items.length > before) {
          _moreFails = 0;
          _page++;
        } else if (r.isEmpty) {
          if (++_moreFails >= 3) _moreEnd = true;
        } else {
          _page++;
          if (++_moreFails >= 2) _moreEnd = true;
        }
      });
    } catch (e) {
      if (kDebugMode) debugPrint('platform more failed: $e');
      if (mounted && ++_moreFails >= 3) {
        setState(() => _moreEnd = true);
      }
    } finally {
      if (mounted) setState(() => _moreBusy = false);
    }
  }

  @override
  void initState() {
    super.initState();
    _scroll.controller.addListener(_maybeMore);
    _filter.load().then((_) { if (mounted) setState(() {}); });
    javSaved.load();
    gateLoad(_load);
  }

  @override
  void dispose() {
    _scroll.controller.removeListener(_maybeMore);
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
          title: Text(widget.name,
              maxLines: 1, overflow: TextOverflow.ellipsis)),
      body: _busy && _items.isEmpty
          ? const Center(child: CircularProgressIndicator())
          : _items.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                        'No videos found for ${widget.name} yet',
                        textAlign: TextAlign.center),
                  ),
                )
              : Column(children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                    child: AdultFilterBar(
                      showTrailer: false,
                      filter: _filter,
                      savedOnly: _savedOnly,
                      onChanged: (bool trailerChanged) {
                        setState(() {});
                        if (trailerChanged) _load();
                      },
                      onSavedOnly: (bool v) =>
                          setState(() => _savedOnly = v),
                      onCategory: () async {
                        final String? name =
                            await adultCategorySheet(context);
                        if (name == null || !mounted) return;
                        pushOnce(
                            context,
                            opaqueRoute<void>((_) =>
                                _AdultCategoryScreen(name: name)));
                      },
                    ),
                  ),
                  if (_busy) const LinearProgressIndicator(),
                  Expanded(
                      child: _shown.isEmpty
                          ? (_items.isNotEmpty && !_moreEnd
                              // Filtered-empty: scrollable so
                              // bottom-scroll fetches page 2+.
                              ? ListView(
                                  controller: _scroll.controller,
                                  physics:
                                      const AlwaysScrollableScrollPhysics(),
                                  children: <Widget>[
                                    const Padding(
                                        padding: EdgeInsets.only(top: 24),
                                        child: Center(
                                            child: Text(
                                                'Nothing matches the filter — widen the duration'))),
                                    SizedBox(
                                        height:
                                            MediaQuery.sizeOf(context)
                                                    .height *
                                                1.2),
                                  ],
                                )
                              : const Center(
                                  child: Text(
                                      'Nothing matches the filter — widen the duration')))
                          : _grid(context, _shown,
                              wide: true,
                              bottomPad: true,
                              controller: _scroll.controller,
                              loadingMore: _moreBusy)),
                ]),
    );
  }
}

// ---------------------------------------------------------------- collect

/// Admin Collect mode: collect title-page URLs (e.g. SupJav after
/// Verify), stored in a pref, export = clipboard text.
class AdultCollectScreen extends StatefulWidget {
  const AdultCollectScreen({super.key});
  @override
  State<AdultCollectScreen> createState() => _AdultCollectState();
}

class _AdultCollectState extends State<AdultCollectScreen> with _GateLoad {
  final TextEditingController _box = TextEditingController();
  List<Map<String, String>> _entries = <Map<String, String>>[];
  bool _on = false;
  bool _restored = false;

  @override
  void initState() {
    super.initState();
    gateLoad(_restore);
  }

  Future<void> _restore() async {
    _on = (await getPref('adultCollectOn')) == '1';
    final String? saved = await getPref('adultCollect');
    if (saved != null && saved.isNotEmpty) {
      try {
        // One non-Map row threw and emptied every entry (then the
        // next save overwrote the pref); filter like other restores.
        _entries = (jsonDecode(saved) as List<dynamic>)
            .whereType<Map<dynamic, dynamic>>()
            .map((Map<dynamic, dynamic> e) => Map<String, String>.from(
                e
                    .map((dynamic k, dynamic v) =>
                        MapEntry<String, String>('$k', '$v'))))
            .toList();
      } catch (e) {
        if (kDebugMode) debugPrint('Collect restore failed: $e');
      }
    }
    _restored = true;
    if (mounted) setState(() {});
  }

  Future<void> _save() async {
    await setPref('adultCollect', jsonEncode(_entries));
    await setPref('adultCollectOn', _on ? '1' : '0');
  }

  @override
  void dispose() {
    _box.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
        valueListenable: adminVerified,
        builder: (_, bool admin, __) => !admin
            ? Scaffold(
                appBar: AppBar(title: const Text('Collect (admin)')),
                body: const Center(
                    child: Text('Admins only. Sign in with a verified '
                        'admin account.')))
            : _gateGuard(() => _buildOpen(context)),
      );

  Widget _buildOpen(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Collect (admin)'),
        actions: <Widget>[
          IconButton(
            tooltip: 'Export to clipboard',
            icon: const Icon(Icons.ios_share),
            onPressed: () async {
              await Clipboard.setData(
                  ClipboardData(text: collectExport(_entries)));
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                    content:
                        Text('${_entries.length} entries exported')));
              }
            },
          ),
        ],
      ),
      body: Column(
        children: <Widget>[
          SwitchListTile(
            title: const Text('Collect mode'),
            subtitle: const Text(
                'Collect Cloudflare-site title pages after Verify'),
            value: _on,
            onChanged: (bool v) {
              setState(() => _on = v);
              _save();
            },
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: _box,
              decoration: InputDecoration(
                hintText: 'Paste title-page URL…',
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.add),
                  onPressed: () {
                    final String url = _box.text.trim();
                    // Adding before restore landed got overwritten by it;
                    // non-http URLs must never reach browse() later.
                    if (!_restored ||
                        !url.startsWith('http') ||
                        _entries.any(
                            (Map<String, String> e) => e['url'] == url)) {
                      return;
                    }
                    // Code from a pasted URL only with JAV proof:
                    // a javSite host (slug code is real there), or
                    // a hyphenated slug code with a catalogue-known
                    // prefix (mirror). A western tube id in the
                    // path (XNXX video-gaxo542) is not a code.
                    final String host =
                        (Uri.tryParse(url)?.host ?? '')
                            .replaceAll('www.', '');
                    final bool javHost = javSites.any((AdultSite s) =>
                        (Uri.tryParse(s.base)?.host ?? '')
                                .replaceAll('www.', '') ==
                            host);
                    final String code = javHost
                        ? codeInText(url)
                        : provenWesternJavCode(
                            Uri.tryParse(url)?.path ?? '');
                    setState(() {
                      _entries = <Map<String, String>>[
                        ..._entries,
                        <String, String>{
                          'url': url,
                          'code': code,
                          'at': DateTime.now().toIso8601String(),
                        },
                      ];
                    });
                    _box.clear();
                    _save();
                  },
                ),
              ),
            ),
          ),
          Wrap(
            spacing: 8,
            children: javSites
                .where((AdultSite s) =>
                    s.id == 'supjav' ||
                    s.id == 'missav' ||
                    s.id == 'javgg' ||
                    s.id == 'bestjavporn')
                .map((AdultSite s) {
              return ActionChip(
                avatar: const Icon(Icons.verified_user, size: 16),
                label: Text('Verify ${s.name}'),
                onPressed: () {
                  if (AdultGate.open && AdultGate.siteOn(s.id)) {
                    _VerifyState.openVerify(s, '');
                  }
                },
              );
            }).toList(),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: _entries.length,
              itemBuilder: (BuildContext context, int i) {
                final Map<String, String> e = _entries[i];
                return ListTile(
                  dense: true,
                  title: Text(e['code']?.isNotEmpty == true
                      ? e['code']!
                      : (e['url'] ?? '')),
                  subtitle: Text(e['url'] ?? '',
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  trailing: IconButton(
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () {
                      setState(() => _entries.removeAt(i));
                      _save();
                    },
                  ),
                  onTap: () {
                    final String u = e['url'] ?? '';
                    if (!AdultGate.open || !u.startsWith('http')) return;
                    // Entry card opens the native detail (in-app
                    // resolve + Where/Verify), never the website.
                    final String host = Uri.tryParse(u)?.host ?? '';
                    AdultSite? match;
                    for (final AdultSite site in javSites) {
                      if (Uri.tryParse(site.base)?.host == host) {
                        match = site;
                        break;
                      }
                    }
                    final String code = e['code'] ?? '';
                    pushOnce(
                        context,
                        opaqueRoute<void>((_) => JavDetailScreen(
                                item: JavItem(
                                  code: code,
                                  site: match?.id ?? host,
                                  title: code.isEmpty ? u : code,
                                  poster: '',
                                  url: u,
                                  siteName: match?.name ?? host,
                                  sources: <JavSource>[
                                    JavSource(match?.id ?? host, u, 0),
                                  ],
                                ))));
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

// ------------------------------------------------------------ JAVair 46
// Gated virtual channels with exact old logos (indian-logos.js
// JAVAIR_LOGOS) + red LIVE badge. Live-sync (46): the tier-weighted
// queue is deterministic per UTC day and javAirNow() walks epoch
// time through queue durations, so every device shows the same
// "now playing" code + offset. Tap resolves from the live slot
// forward (SupJav page + catalogue backup), plays that queue, and
// writes pref javQueue_<id> + javAirResume_<id> {code,offsetSec,
// epochSec} for the Live tab. Native seek (46): bridge play(startSec)
// -> MainActivity startMs -> PlayerActivity setMediaItems start
// position, applied ONLY when the first resolved stream really is
// the live slot entry (a failed slot must not seek into the next
// video). Real durations learned by PlayerActivity (pref
// learnedDurations) feed the schedule via setLearnedDurationsJson.

class JavAirScreen extends StatefulWidget {
  const JavAirScreen({super.key});
  @override
  State<JavAirScreen> createState() => _JavAirState();
}

class _JavAirState extends State<JavAirScreen> with _GateLoad {
  String _busyId = '';
  String _note = '';
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    gateLoad(() {
      getPref('learnedDurations').then((String? raw) {
        setLearnedDurationsJson(raw);
        if (mounted) setState(() {});
      });
      JavCatalogue.instance.load().then((_) {
        if (mounted) setState(() {});
      });
    });
    // Keep LIVE now-playing / offset fresh while the screen is open.
    _tick = Timer.periodic(const Duration(seconds: 30), (_) {
      // No rebuild while covered by another route or gate-locked:
      // the tick kept repainting a screen nobody could see.
      if (!mounted || !AdultGate.open) return;
      if (ModalRoute.of(context)?.isCurrent != true) return;
      setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  Widget _liveBadge() => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
            color: Colors.red, borderRadius: BorderRadius.circular(4)),
        child: const Text('LIVE',
            style: TextStyle(
                color: Colors.white,
                fontSize: 10,
                fontWeight: FontWeight.w900)),
      );

  Widget _logo(String id, String name) {
    final String data = JavCatalogue.instance.javAirLogos[id] ?? '';
    final Uint8List? bytes = data.isEmpty ? null : _logoBytes(data);
    if (bytes == null) return const Icon(Icons.live_tv, size: 44);
    return Image.memory(bytes,
        cacheWidth: 256,
        height: 64,
        fit: BoxFit.contain,
        errorBuilder: (BuildContext c, Object e, StackTrace? s) =>
            const Icon(Icons.live_tv, size: 44));
  }

  Future<void> _playChannel(JavAirChannel ch) async {
    if (_busyId.isNotEmpty || !AdultGate.open) return;
    try {
      await _playChannelInner(ch);
    } catch (e) {
      if (kDebugMode) debugPrint('JAVair play failed: $e');
      if (mounted) {
        setState(() {
          _note = '${ch.name} ' + tr('stream is not available right now, try again.');
        });
      }
    } finally {
      // Busy held through prefs+play launch: clearing it before
      // play() let a second tap start a racing resolve.
      if (mounted && _busyId == ch.id) setState(() => _busyId = '');
    }
  }

  Future<void> _playChannelInner(JavAirChannel ch) async {
    setState(() {
      _busyId = ch.id;
      _note = '${ch.name} ' + tr('queue is being prepared…');
    });
    await JavCatalogue.instance.load();
    setLearnedDurationsJson(await getPref('learnedDurations'));
    final JavAirSlot? slot = javAirNow(ch.queueKey);
    final List<JavAirEntry> queue = javAirQueueFromNow(ch.queueKey);
    final List<String> urls = <String>[];
    final List<String> names = <String>[];
    final List<String> referers = <String>[];
    String firstCode = '';
    bool blocked = false;
    // Resolve ahead in parallel batches until 8 playable are ready
    // (old app prefetched current+next; native player takes a list).
    int i = 0;
    while (urls.length < 8 && i < queue.length && i < 40) {
      final List<JavAirEntry> batch = queue.skip(i).take(6).toList();
      i += batch.length;
      final List<({AdultServer? server, bool blocked})> results =
          await Future.wait(batch.map(resolveJavAirEntry));
      for (int j = 0; j < batch.length; j++) {
        if (results[j].blocked) blocked = true;
        final AdultServer? srv = results[j].server;
        // Same code/stream twice in the queue played back-to-back;
        // batch overshoot queued up to 13 instead of 8.
        if (srv != null &&
            srv.playUrl.isNotEmpty &&
            !isAdStreamUrl(srv.playUrl) &&
            urls.length < 8 &&
            !urls.contains(srv.playUrl) &&
            !names.contains('${ch.name} · ${batch[j].code}')) {
          if (urls.isEmpty) firstCode = batch[j].code;
          urls.add(srv.playUrl);
          names.add('${ch.name} · ${batch[j].code}');
          referers.add(srv.pageUrl);
        }
      }
      if (!mounted) return;
      setState(() => _note = '${ch.name}: ${urls.length} ready…');
    }
    if (!mounted) return;
    if (urls.isEmpty) {
      setState(() => _note = blocked
          ? tr('SupJav needs Verify — tap Verify below, then tap the channel again.')
          : '${ch.name} ' + tr('stream is not available right now, try again.'));
      return;
    }
    // Gate closed during the (long) resolve: do not persist adult
    // queue URLs or play.
    if (!mounted || !AdultGate.open) return;
    // Resolve took time: the live offset moved. Re-read the slot so
    // seek/resume land where the channel is NOW, not at tap time.
    final JavAirSlot? fresh = javAirNow(ch.queueKey);
    final JavAirSlot? liveSlot =
        (fresh != null && fresh.entry.code == firstCode) ? fresh : slot;
    // Live tab reads these prefs (queue playback + resume offset).
    await setPref('javQueue_${ch.id}', jsonEncode(urls));
    if (!AdultGate.open) {
      // Gate closed while writing: do not leave the adult queue
      // persisted for the Live tab.
      await setPref('javQueue_${ch.id}', '');
      await setPref('javAirResume_${ch.id}', '');
      return;
    }
    await setPref(
        'javAirResume_${ch.id}',
        jsonEncode(<String, dynamic>{
          'code': firstCode,
          'offsetSec':
              (liveSlot != null && firstCode == liveSlot.entry.code)
                  ? liveSlot.offsetSec
                  : 0,
          'epochSec':
              DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000,
          'names': names,
          'referers': referers,
        }));
    if (!mounted || !AdultGate.open) return;
    setState(() => _note = '');
    // Seek into the live slot only if urls[0] IS that slot entry;
    // cap inside its (real or estimated) duration. PlayerActivity
    // re-clamps against the stream's real duration on READY.
    final int cap = liveSlot == null
        ? 0
        : (liveSlot.entry.durationSec - 10).clamp(0, 1 << 30);
    final int startSec =
        (liveSlot != null && firstCode == liveSlot.entry.code)
            ? liveSlot.offsetSec.clamp(0, cap)
            : 0;
    await play(urls, names, 0, startSec: startSec, referers: referers);
  }

  String _fmtDur(int sec) {
    final int h = sec ~/ 3600;
    final int m = (sec % 3600) ~/ 60;
    return h > 0 ? '${h}h ${m}m' : '${m}m';
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('JAVair 18+')),
      body: ListView(
        padding: const EdgeInsets.all(14),
        children: <Widget>[
          for (final JavAirChannel ch in javAirChannels)
            Card(
              child: ListTile(
                leading: Stack(
                  children: <Widget>[
                    SizedBox(width: 96, child: _logo(ch.id, ch.name)),
                    Positioned(left: 0, top: 0, child: _liveBadge()),
                  ],
                ),
                title: Text(ch.name,
                    style: const TextStyle(fontWeight: FontWeight.w800)),
                subtitle: Text(() {
                  final JavAirSlot? slot =
                      JavCatalogue.instance.loaded
                          ? javAirNow(ch.queueKey)
                          : null;
                  final String base =
                      '${javAirEntries(ch.queueKey).length} videos · queue';
                  if (slot == null) return base;
                  return '$base\nLIVE ${slot.entry.code} · '
                      '${slot.offsetLabel} / ${_fmtDur(slot.entry.durationSec)}'
                      '${slot.entry.durationIsReal ? '' : ' (est)'} in'
                      '${slot.next == null ? '' : ' · next ${slot.next!.code}'}';
                }()),
                trailing: _busyId == ch.id
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.play_arrow),
                onTap: () => _playChannel(ch),
              ),
            ),
          if (_note.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(_note),
            ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            children: <Widget>[
              ActionChip(
                avatar: const Icon(Icons.verified_user, size: 16),
                label: const Text('Verify SupJav'),
                onPressed: () {
                  if (AdultGate.open && AdultGate.siteOn('supjav')) {
                    _VerifyState.openVerify(
                        javSites.firstWhere(
                            (AdultSite s) => s.id == 'supjav'),
                        '');
                  } else {
                    // Was a dead tap when SupJav site toggle is OFF.
                    setState(() => _note =
                        tr('SupJav is OFF — turn it ON in Adult sites, then Verify.'));
                  }
                },
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// --------------------------------------------------------- exclusive 91
// Top-4 creators (LeakGallery/PimpBunny/EroThots/Fapello Worker
// routes), deduped by handle. Creator page: Photos + Videos tabs.
// Like/save are phone-local (exclusiveLiked/exclusiveSaved prefs,
// key = handle-or-name; media key = media url) with Saved/Liked
// filters — no account, nothing leaves the phone. Creator metadata
// for liked/saved creators persists in exclusiveCreatorMeta (91),
// so Saved/Liked still show avatar/photos/videos after restart or
// when the Worker feed no longer returns that creator.

class ExclusiveScreen extends StatefulWidget {
  const ExclusiveScreen({super.key});
  @override
  State<ExclusiveScreen> createState() => _ExclusiveState();
}

class _ExclusiveState extends State<ExclusiveScreen> with _GateLoad {
  List<CreatorItem> _creators = <CreatorItem>[];
  List<CreatorItem> _meta = <CreatorItem>[]; // persisted liked/saved
  bool _busy = true;
  String _source = 'All';
  String _q = '';
  List<CreatorItem>? _shownCache;
  String _shownKey = '';

  static String keyOf(CreatorItem c) =>
      (c.handle.isEmpty ? c.name : c.handle).toLowerCase();

  @override
  void initState() {
    super.initState();
    exclusiveLiked.load();
    exclusiveSaved.load();
    exclusiveLiked.ids.addListener(_marksChanged);
    exclusiveSaved.ids.addListener(_marksChanged);
    gateLoad(() {
    getPref('exclusiveCreatorMeta').then((String? raw) {
      if (!mounted || raw == null || raw.isEmpty) return;
      try {
        final List<dynamic> list = jsonDecode(raw) as List<dynamic>;
        setState(() {
          _meta = list
              .whereType<Map<dynamic, dynamic>>()
              .map((Map<dynamic, dynamic> m) => CreatorItem(
                  Map<String, dynamic>.from(
                      (m['raw'] as Map<dynamic, dynamic>?) ??
                          <dynamic, dynamic>{}),
                  '${m['source'] ?? ''}'))
              .where((CreatorItem c) => c.name.isNotEmpty)
              .toList();
        });
      } catch (e) {
        if (kDebugMode) debugPrint('exclusiveCreatorMeta load failed: $e');
      }
    });
    _loadCreators('');
    });
  }

  void _marksChanged() {
    if (mounted) setState(() {});
  }

  int _loadGen = 0;

  /// Daily feed (query '') or live website search: each source
  /// paints as it lands, a dead source never holds the others.
  void _loadCreators(String query) {
    if (!AdultGate.open) return;
    final int gen = ++_loadGen;
    setState(() {
      _busy = true;
      if (query.isNotEmpty) _creators = <CreatorItem>[];
    });
    final Map<String, CreatorItem> acc = <String, CreatorItem>{};
    fetchExclusiveCreators(query: query, onSource: (List<CreatorItem> r) {
      if (!mounted || gen != _loadGen) return;
      for (final CreatorItem c in r) {
        acc[_ExclusiveState.keyOf(c)] = c;
      }
      setState(() => _creators = acc.values.toList());
    }).then((List<CreatorItem> r) {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _creators = r;
        _busy = false;
      });
    }).catchError((Object e) {
      if (kDebugMode) debugPrint('exclusive load failed: $e');
      if (mounted && gen == _loadGen) setState(() => _busy = false);
    });
  }

  /// Persist (or drop) one creator's metadata when liked/saved
  /// toggles. Photos/videos capped so the pref stays small.
  Future<void> _metaChain = Future<void>.value();

  Future<void> _persistCreatorMeta(CreatorItem c) {
    // Serialize read-modify-write: two quick toggles raced on _meta
    // and the slower pref write overwrote the newer one.
    _metaChain = _metaChain.then((_) => _persistCreatorMetaInner(c));
    return _metaChain;
  }

  Future<void> _persistCreatorMetaInner(CreatorItem c) async {
    final String key = _ExclusiveState.keyOf(c);
    final Map<String, CreatorItem> byKey = <String, CreatorItem>{
      for (final CreatorItem e in _meta) _ExclusiveState.keyOf(e): e,
    };
    if (exclusiveLiked.has(key) || exclusiveSaved.has(key)) {
      final Map<String, dynamic> raw = Map<String, dynamic>.from(c.raw);
      raw['photos'] = c.photos.take(60).toList();
      raw['videos'] = c.videos.take(60).toList();
      byKey[key] = CreatorItem(raw, c.source);
    } else {
      byKey.remove(key);
    }
    _meta = byKey.values.toList();
    await setPref(
        'exclusiveCreatorMeta',
        jsonEncode(<Map<String, dynamic>>[
          for (final CreatorItem e in _meta)
            <String, dynamic>{'raw': e.raw, 'source': e.source},
        ]));
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    exclusiveLiked.ids.removeListener(_marksChanged);
    exclusiveSaved.ids.removeListener(_marksChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    // Saved/Liked merge persisted metadata under the live feed, so a
    // creator missing from today's feed still opens with media.
    // Cached merge+filter: it rebuilt the creator map and lowercased
    // every name/handle per build (each like/save toggle rebuilt all).
    final String shownKey =
        '${identityHashCode(_creators)}|${identityHashCode(_meta)}|'
        '$_source|$_q|${identityHashCode(exclusiveLiked.ids.value)}|'
        '${identityHashCode(exclusiveSaved.ids.value)}';
    if (_shownKey != shownKey || _shownCache == null) {
      _shownKey = shownKey;
      final Map<String, CreatorItem> merged = <String, CreatorItem>{
        if (_source == 'Saved' || _source == 'Liked')
          for (final CreatorItem c in _meta) _ExclusiveState.keyOf(c): c,
        for (final CreatorItem c in _creators) _ExclusiveState.keyOf(c): c,
      };
      _shownCache = merged.values
          .where((CreatorItem c) =>
              (_source == 'All' ||
                  c.sources.contains(_source) ||
                  (_source == 'Saved' &&
                      exclusiveSaved.has(_ExclusiveState.keyOf(c))) ||
                  (_source == 'Liked' &&
                      exclusiveLiked.has(_ExclusiveState.keyOf(c)))) &&
              (_q.isEmpty ||
                  c.name.toLowerCase().contains(_q) ||
                  c.handle.toLowerCase().contains(_q)))
          .toList();
    }
    final List<CreatorItem> shown = _shownCache!;
    return Scaffold(
      appBar: AppBar(title: const Text('Exclusive')),
      body: Column(
        children: <Widget>[
          SizedBox(
            height: 52 * fontGrow(context),
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              children: <String>[
                'All',
                for (final AdultSite s in exclusiveSites) s.name,
                'Saved',
                'Liked',
              ].map((String n) {
                return Padding(
                  padding:
                      const EdgeInsets.only(right: 8, top: 8, bottom: 8),
                  child: ChoiceChip(
                    label: Text(n),
                    selected: _source == n,
                    onSelected: (_) => setState(() => _source = n),
                  ),
                );
              }).toList(),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: TextField(
              decoration: InputDecoration(
                hintText: 'Search creators…',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: _q.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.close),
                        onPressed: () {
                          setState(() => _q = '');
                          _loadCreators('');
                        }),
                border: const OutlineInputBorder(),
              ),
              onChanged: (String v) =>
                  setState(() => _q = v.trim().toLowerCase()),
              // Submit searches the 4 websites live; typing only
              // filters the loaded feed instantly.
              onSubmitted: (String v) => _loadCreators(v.trim()),
            ),
          ),
          if (_busy) const LinearProgressIndicator(),
          Expanded(
            child: shown.isEmpty && !_busy
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                              _source == 'Saved' || _source == 'Liked'
                                  ? tr('Nothing saved from this source yet')
                                  : tr('Creators could not be loaded — open the site, Verify, then come back'),
                              textAlign: TextAlign.center),
                          if (_source != 'Saved' && _source != 'Liked') ...<Widget>[
                            for (final AdultSite site in exclusiveSites)
                              if ((_source == 'All' ||
                                      _source == site.name) &&
                                  (exclusiveSourceError[site.name] ?? '')
                                      .isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: Text(
                                      exclusiveSourceError[site.name]!,
                                      style: const TextStyle(fontSize: 12)),
                                ),
                            Wrap(
                              alignment: WrapAlignment.center,
                              children: <Widget>[
                                TextButton.icon(
                                  onPressed: () => _loadCreators(_q),
                                  icon: const Icon(Icons.refresh, size: 16),
                                  label: Text(tr('Retry')),
                                ),
                                for (final AdultSite site in exclusiveSites)
                                  if (_source == 'All' ||
                                      _source == site.name)
                                    TextButton(
                                      onPressed: () {
                                        if (!AdultGate.open) return;
                                        _VerifyState.openVerify(
                                            site, '');
                                      },
                                      child: Text('Verify ${site.name}'),
                                    ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ))
                : GridView.builder(
                    padding: const EdgeInsets.all(10),
                    gridDelegate:
                        SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: gridCols(context, target: 115),
                      crossAxisSpacing: 10,
                      mainAxisSpacing: 10,
                      childAspectRatio: 0.82,
                    ),
                    itemCount: shown.length,
                    itemBuilder: (BuildContext context, int i) {
                      final CreatorItem c = shown[i];
                      final String img =
                          c.avatar.isNotEmpty ? c.avatar : c.cover;
                      return InkWell(
                        onTap: () => pushOnce(
                            context,
                            opaqueRoute<void>((_) => _CreatorScreen(
                                    creator: c,
                                    onMetaChanged: () =>
                                        _persistCreatorMeta(c)))),
                        child: Column(
                          children: <Widget>[
                            Expanded(
                              child: Stack(
                                fit: StackFit.expand,
                                children: <Widget>[
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(12),
                                    child: img.isEmpty
                                        ? const Center(
                                            child:
                                                Icon(Icons.person, size: 44))
                                        : _ChainImage(
                                            candidates:
                                                _photoCandidates(img),
                                            cacheWidth: 300,
                                            placeholder: (BuildContext ctx,
                                                    bool loading) =>
                                                const Center(
                                                    child: Icon(
                                                        Icons.person))),
                                  ),
                                  Positioned(
                                    right: 0,
                                    top: 0,
                                    child: MarkButtons(
                                        id: _ExclusiveState.keyOf(c),
                                        liked: exclusiveLiked,
                                        saved: exclusiveSaved,
                                        color: Colors.white,
                                        onSaved: () =>
                                            _persistCreatorMeta(c),
                                        onLiked: () =>
                                            _persistCreatorMeta(c)),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(c.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontWeight: FontWeight.w700)),
                            Text(
                                '${c.sources.join(' · ')} · ${c.photos.length} photos · ${c.videos.length} videos',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 10)),
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _CreatorScreen extends StatelessWidget {
  const _CreatorScreen({required this.creator, this.onMetaChanged});
  final CreatorItem creator;
  final VoidCallback? onMetaChanged; // persist liked/saved metadata

  String _first(Map<String, dynamic> m, List<String> keys) {
    for (final String k in keys) {
      final String v = '${m[k] ?? ''}';
      if (v.isNotEmpty) return v;
    }
    return '';
  }

  // '' values used to block the fallback keys (?? only skips null).
  String _img(Map<String, dynamic> m) =>
      _first(m, const <String>['th', 'thumb', 'u', 'url']);
  String _url(Map<String, dynamic> m) =>
      _first(m, const <String>['u', 'url', 'th']);

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    final List<Map<String, dynamic>> photos = creator.photos;
    final List<Map<String, dynamic>> videos = creator.videos;
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: Text(creator.name,
              maxLines: 1, overflow: TextOverflow.ellipsis),
          actions: <Widget>[
            MarkButtons(
                id: _ExclusiveState.keyOf(creator),
                liked: exclusiveLiked,
                saved: exclusiveSaved,
                onSaved: onMetaChanged,
                onLiked: onMetaChanged),
          ],
          bottom: const TabBar(tabs: <Tab>[
            Tab(text: 'Photos'),
            Tab(text: 'Videos'),
          ]),
        ),
        body: Column(
          children: <Widget>[
            if (creator.bio.isNotEmpty)
              Padding(
                padding: const EdgeInsets.all(12),
                child: Text(creator.bio,
                    maxLines: 3, overflow: TextOverflow.ellipsis),
              ),
            Expanded(
              child: TabBarView(
                children: <Widget>[
                  photos.isEmpty
                      ? const Center(child: Text('No photos'))
                      : GridView.builder(
                          padding: const EdgeInsets.all(8),
                          gridDelegate:
                              SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: gridCols(context, target: 115),
                            crossAxisSpacing: 6,
                            mainAxisSpacing: 6,
                          ),
                          itemCount: photos.length,
                          itemBuilder: (BuildContext context, int i) {
                            final String img = _img(photos[i]);
                            return Stack(
                              fit: StackFit.expand,
                              children: <Widget>[
                                InkWell(
                                  onTap: () {
                                    if (!AdultGate.open) return;
                                    final List<String> urls = <String>[
                                      for (final Map<String, dynamic> e
                                          in photos)
                                        if (_url(e).startsWith('http'))
                                          _url(e),
                                    ];
                                    final int at =
                                        urls.indexOf(_url(photos[i]));
                                    if (at < 0) return;
                                    pushOnce(
                                        context,
                                        opaqueRoute<void>((_) => _PhotoViewer(
                                                photos: urls,
                                                start: at,
                                                title: creator.name,
                                                source: creator.source)));
                                  },
                                  child: img.isEmpty
                                      ? const Icon(Icons.photo)
                                      : _ChainImage(
                                          candidates: _photoCandidates(img),
                                          cacheWidth: 360,
                                          placeholder: (BuildContext c,
                                                  bool loading) =>
                                              _posterPlaceholder(c, '',
                                                  loading: loading)),
                                ),
                                Positioned(
                                  right: 0,
                                  top: 0,
                                  child: MarkButtons(
                                      id: _url(photos[i]),
                                      liked: exclusiveLiked,
                                      saved: exclusiveSaved,
                                      color: Colors.white),
                                ),
                              ],
                            );
                          },
                        ),
                  videos.isEmpty
                      ? const Center(child: Text('No videos'))
                      : ListView.builder(
                    itemCount: videos.length,
                    itemBuilder: (BuildContext context, int i) {
                      final Map<String, dynamic> v = videos[i];
                      final String img = _img(v);
                      return ListTile(
                        leading: img.isEmpty
                            ? const Icon(Icons.movie)
                            : SizedBox(
                                width: 72,
                                height: 48,
                                child: _ChainImage(
                                    candidates: _photoCandidates(img),
                                    cacheWidth: 240,
                                    placeholder: (BuildContext c,
                                            bool loading) =>
                                        const Icon(Icons.movie))),
                        title: Text('${v['t'] ?? v['title'] ?? creator.name}',
                            maxLines: 2, overflow: TextOverflow.ellipsis),
                        subtitle: Text(
                            creator.source +
                                (v['dur'] == null || '${v['dur']}'.isEmpty
                                    ? ''
                                    : ' · ${v['dur']}')),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            MarkButtons(
                                id: _url(v),
                                liked: exclusiveLiked,
                                saved: exclusiveSaved),
                            const Icon(Icons.play_circle_outline),
                          ],
                        ),
                        onTap: () async {
                          if (!AdultGate.open) return;
                          final String u = _url(v);
                          final String path =
                              (Uri.tryParse(u)?.path ?? '').toLowerCase();
                          if ((path.endsWith('.mp4') ||
                                  path.endsWith('.m3u8')) &&
                              !isAdStreamUrl(u)) {
                            await play(<String>[u],
                                <String>['${v['t'] ?? creator.name}'], 0);
                          } else if (u.startsWith('http')) {
                            // Video card resolves in-app and plays
                            // natively; never the website.
                            final List<AdultServer> servers =
                                await raceResolve(<JavSource>[
                              JavSource(creator.source, u, 0)
                            ]);
                            if (!context.mounted || !AdultGate.open) {
                              return;
                            }
                            final List<AdultServer> usable = servers
                                .where((AdultServer srv) =>
                                    srv.status != 0 &&
                                    srv.playUrl.isNotEmpty &&
                                    !isAdStreamUrl(srv.playUrl))
                                .toList()
                              ..sort((AdultServer a, AdultServer b) {
                                if (a.status != b.status) {
                                  return b.status.compareTo(a.status);
                                }
                                return b.quality.compareTo(a.quality);
                              });
                            if (usable.isEmpty) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                      content: Text(
                                          tr('Video stream not found — try again'))));
                              return;
                            }
                            await play(
                              usable
                                  .map((AdultServer srv) => srv.playUrl)
                                  .toList(),
                              usable
                                  .map((AdultServer srv) =>
                                      '${v['t'] ?? creator.name}')
                                  .toList(),
                              0,
                              referers: usable
                                  .map((AdultServer srv) => srv.pageUrl)
                                  .toList(),
                            );
                          }
                        },
                      );
                    },
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------- wetreel/reddit 92
// Vertical reel swipe. Autoplay (toggle, persisted, default ON):
// settled page plays INLINE (ExoPlayer platform view, muted, loop,
// tap = sound, seek slider — same as Shorts 86); manual Play opens
// the native queue. Like/save phone-local (reelLiked/
// reelSaved, key = pageUrl), Saved filter, paging near reel end.

class WetreelScreen extends StatefulWidget {
  const WetreelScreen({super.key});
  @override
  State<WetreelScreen> createState() => _WetreelState();
}

class _WetreelState extends State<WetreelScreen> with _GateLoad {
  List<ReelItem> _reels = <ReelItem>[];
  bool _busy = true;
  String _source =
      'Wetreel'; // Wetreel | TikPorn | Shorties | Reddit | Saved
  String _query = '';

  Future<List<ReelItem>> _fetchSource(String source, int page) {
    switch (source) {
      case 'Reddit':
        return fetchRedditReels(query: _query, page: page);
      case 'TikPorn':
        return fetchTikPornReels(query: _query, page: page);
      case 'Shorties':
        // Shorties has no search endpoint: page 1 is the daily
        // feed, a typed query filters it by title/creator.
        return fetchShortiesReels(page: page).then((List<ReelItem> r) =>
            _query.isEmpty
                ? r
                : r
                    .where((ReelItem e) =>
                        '${e.title} ${e.creator}'
                            .toLowerCase()
                            .contains(_query.toLowerCase()))
                    .toList());
      default:
        return fetchWetreelReels(query: _query, page: page);
    }
  }

  Future<void> _askSearch() async {
    if (!AdultGate.open) return;
    final TextEditingController box =
        TextEditingController(text: _query);
    final String? q = await showDialog<String>(
      context: context,
      builder: (BuildContext c) => AlertDialog(
        title: const Text('Search reels'),
        content: TextField(
          controller: box,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'Search…'),
          onSubmitted: (String v) => Navigator.pop(c, v.trim()),
        ),
        actions: <Widget>[
          TextButton(
              onPressed: () => Navigator.pop(c, ''),
              child: const Text('Clear')),
          FilledButton(
              onPressed: () => Navigator.pop(c, box.text.trim()),
              child: const Text('Search')),
        ],
      ),
    );
    box.dispose();
    if (q == null || !mounted || q == _query) return;
    setState(() {
      _query = q;
      _page = 0;
      _reelsSource = '';
    });
    if (_pages.hasClients) _pages.jumpToPage(0);
    if (_source != 'Saved') _load();
  }
  String _reelsSource = ''; // which source _reels actually holds
  int _page = 0;
  int _fetchPage = 1;
  bool _loadingMore = false;
  bool _autoplay = false; // until pref read; default ON (see initState)
  Timer? _settle; // legacy hook; inline view mounts on rebuild
  bool _launching = false;
  final PageController _pages = PageController();
  List<ReelItem> _savedMeta = <ReelItem>[];
  int _loadGen = 0;
  bool _moreExhausted = false;
  int _emptyStreak = 0;
  List<ReelItem>? _shownCache;
  String _shownKey = '';

  @override
  void initState() {
    super.initState();
    reelLiked.load();
    reelSaved.load();
    reelSaved.ids.addListener(_marksChanged);
    getPref('wetreelAutoplay').then((String? v) {
      if (!mounted) return;
      setState(() => _autoplay = v == null || v == '1');
      _armAutoplay(_page);
    });
    getPref('reelSavedMeta').then((String? raw) {
      if (!mounted || raw == null || raw.isEmpty) return;
      try {
        final List<dynamic> list = jsonDecode(raw) as List<dynamic>;
        setState(() {
          // A save that landed before this load finished is in
          // _savedMeta already; overwriting it lost that reel from
          // Saved on the next persist. Loaded entries go first,
          // in-memory (newer) entries win by pageUrl.
          final Map<String, ReelItem> merged = <String, ReelItem>{
            for (final ReelItem r in _savedMeta) r.pageUrl: r,
          };
          _savedMeta = list
              .whereType<Map<dynamic, dynamic>>()
              .map((Map<dynamic, dynamic> m) => ReelItem(
                    id: '${m['id'] ?? ''}',
                    title: '${m['title'] ?? ''}',
                    poster: '${m['poster'] ?? ''}',
                    streamUrl: '${m['streamUrl'] ?? ''}',
                    pageUrl: '${m['pageUrl'] ?? ''}',
                    source: '${m['source'] ?? ''}',
                    creator: '${m['creator'] ?? ''}',
                  ))
              .where((ReelItem r) =>
                  r.pageUrl.startsWith('https://') &&
                  r.streamUrl.startsWith('https://'))
              .toList();
          final Map<String, ReelItem> byUrl = <String, ReelItem>{
            for (final ReelItem r in _savedMeta) r.pageUrl: r,
            ...merged,
          };
          _savedMeta = byUrl.values.toList();
        });
      } catch (e) {
        if (kDebugMode) debugPrint('reelSavedMeta load failed: $e');
      }
    });
    gateLoad(_load);
  }

  void _marksChanged() {
    if (mounted && _source == 'Saved') setState(() {});
  }

  @override
  void dispose() {
    _settle?.cancel();
    _pages.dispose();
    reelSaved.ids.removeListener(_marksChanged);
    super.dispose();
  }

  List<ReelItem> get _shown {
    // Never show the other source's reels under this label (a failed
    // switch load left them playable as the wrong source).
    if (_source != 'Saved') {
      return _reelsSource == _source ? _reels : const <ReelItem>[];
    }
    final String key =
        '${identityHashCode(_reels)}|${identityHashCode(_savedMeta)}|'
        '${identityHashCode(reelSaved.ids.value)}';
    if (_shownKey == key && _shownCache != null) return _shownCache!;
    _shownKey = key;
    final Map<String, ReelItem> byUrl = <String, ReelItem>{
      for (final ReelItem r in _savedMeta) r.pageUrl: r,
      for (final ReelItem r in _reels) r.pageUrl: r,
    };
    return _shownCache = byUrl.values
        .where((ReelItem r) => reelSaved.has(r.pageUrl))
        .toList();
  }

  /// Persist saved-reel metadata so Saved replays after restart,
  /// not only while the same feed page is still loaded.
  Future<void> _metaChain = Future<void>.value();

  Future<void> _persistSavedMeta(ReelItem r) {
    // catchError: one failed pref write poisoned the chain, so
    // every later save silently never persisted its metadata.
    _metaChain = _metaChain
        .then((_) => _persistSavedMetaInner(r))
        .catchError((Object e) {
      if (kDebugMode) debugPrint('reelSavedMeta persist failed: $e');
    });
    return _metaChain;
  }

  Future<void> _persistSavedMetaInner(ReelItem r) async {
    final Map<String, ReelItem> byUrl = <String, ReelItem>{
      for (final ReelItem e in _savedMeta) e.pageUrl: e,
    };
    if (reelSaved.has(r.pageUrl)) {
      byUrl[r.pageUrl] = r;
    } else {
      byUrl.remove(r.pageUrl);
    }
    _savedMeta = byUrl.values.toList();
    // Cap: saved meta grew one entry per save forever.
    if (_savedMeta.length > 200) {
      _savedMeta = _savedMeta.sublist(_savedMeta.length - 200);
    }
    await setPref(
        'reelSavedMeta',
        jsonEncode(<Map<String, String>>[
          for (final ReelItem e in _savedMeta)
            <String, String>{
              'id': e.id,
              'title': e.title,
              'poster': e.poster,
              'streamUrl': e.streamUrl,
              'pageUrl': e.pageUrl,
              'source': e.source,
              'creator': e.creator,
            },
        ]));
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    if (!AdultGate.open || _source == 'Saved') return;
    _settle?.cancel();
    final int gen = ++_loadGen;
    final String source = _source;
    setState(() => _busy = true);
    _fetchPage = 1;
    _moreExhausted = false;
    _emptyStreak = 0;
    try {
      List<ReelItem> r = await _fetchSource(source, 1);
      // A page of non-video posts is not "no reels": walk a few
      // pages before giving up (cursor already advanced).
      var page = 1;
      while (r.isEmpty && page < 3 && gen == _loadGen && source == _source) {
        page++;
        r = await _fetchSource(source, page);
      }
      if (!mounted || gen != _loadGen || source != _source) return;
      _fetchPage = page;
      setState(() {
        _reels = r;
        _reelsSource = source;
        _busy = false;
        _page = 0;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _pages.hasClients) _pages.jumpToPage(0);
      });
      _armAutoplay(0);
    } catch (e) {
      if (kDebugMode) debugPrint('wetreel load failed: $e');
      if (mounted && gen == _loadGen) setState(() => _busy = false);
    }
  }

  Future<void> _more() async {
    if (_loadingMore || _moreExhausted || _source == 'Saved') return;
    if (!AdultGate.open) return;
    _loadingMore = true;
    final String source = _source;
    final int gen = _loadGen;
    try {
      // Loop, not recursion: the outer finally cleared
      // _loadingMore while a recursive _more was still running.
      while (true) {
      final int next = _fetchPage + 1;
      final List<ReelItem> r = await _fetchSource(source, next);
      // A reload (Retry/source switch) during this page fetch reset
      // _reels/_fetchPage: appending the stale page and jumping
      // _fetchPage skipped pages of the fresh list.
      if (!mounted || source != _source || gen != _loadGen) return;
      if (r.isEmpty) {
        // Empty page (all non-video) != end of feed while the
        // cursor advanced; only a streak of empties exhausts.
        _fetchPage = next;
        if (++_emptyStreak >= 3) {
          _moreExhausted = true;
          return;
        }
        continue;
      }
      _emptyStreak = 0;
      final Set<String> seen =
          _reels.map((ReelItem e) => e.pageUrl).toSet();
      final List<ReelItem> fresh =
          r.where((ReelItem e) => seen.add(e.pageUrl)).toList();
      if (fresh.isEmpty) {
        // Overlapping page (all duplicates) is not the end: advance
        // so the next swipe tries the following page.
        _fetchPage = next;
        return;
      }
      _fetchPage = next;
      setState(() => _reels = <ReelItem>[..._reels, ...fresh]);
      return;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('wetreel more failed: $e');
    } finally {
      _loadingMore = false;
    }
  }

  void _armAutoplay(int i) {
    _settle?.cancel();
  }

  Future<void> _playFrom(int i) async {
    if (_launching || !AdultGate.open) return;
    _launching = true;
    try {
      final Set<String> seen = <String>{};
      final List<ReelItem> q = _shown
          .skip(i)
          .where((ReelItem e) =>
              e.streamUrl.startsWith('http') &&
              !isHardAdStreamUrl(e.streamUrl) &&
              seen.add(e.streamUrl))
          .take(20)
          .toList();
      if (q.isEmpty) return;
      await play(
        q.map((ReelItem e) => e.streamUrl).toList(),
        q.map((ReelItem e) => e.title.isEmpty ? e.source : e.title).toList(),
        0,
        shorts: true,
        referers: q
            .map((ReelItem e) =>
                e.source == 'RedGIF' ? 'https://www.redgifs.com/' : e.pageUrl)
            .toList(),
      );
    } finally {
      _launching = false;
    }
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    // Once per build: _shown[i] in itemBuilder rebuilt the Saved map
    // for every reel card.
    final List<ReelItem> shown = _shown;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        // Back + title + 3 source buttons overflowed 320dp at
        // large font: title ellipsises, buttons go compact.
        title: Text(_query.isEmpty ? 'Wetreel' : 'Wetreel · $_query',
            maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: <Widget>[
          IconButton(
            tooltip: 'Search reels',
            icon: const Icon(Icons.search),
            onPressed: _askSearch,
          ),
          for (final String n in <String>[
            if (AdultGate.siteOn('wetreel')) 'Wetreel',
            if (AdultGate.siteOn('tikporn')) 'TikPorn',
            if (AdultGate.siteOn('shorties')) 'Shorties',
            if (AdultGate.siteOn('reddit')) 'Reddit',
            'Saved',
          ])
            TextButton(
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 40),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: () {
                if (_source == n) return;
                setState(() {
                  _source = n;
                  _page = 0;
                  // Switching to Saved mid-load left _busy true
                  // forever (the load returns on source mismatch).
                  if (n == 'Saved') _busy = false;
                });
                _settle?.cancel();
                if (_pages.hasClients) _pages.jumpToPage(0);
                // _reels may hold the OTHER source (Wetreel -> Saved
                // -> Reddit showed Wetreel reels as Reddit).
                if (n != 'Saved' && _reelsSource != n) {
                  _load();
                } else {
                  _armAutoplay(0);
                }
              },
              child: Text(n,
                  style: TextStyle(
                      fontWeight:
                          _source == n ? FontWeight.w900 : FontWeight.w400)),
            ),
        ],
      ),
      body: _busy
          ? const Center(child: CircularProgressIndicator())
          : shown.isEmpty
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                          _source == 'Saved'
                              ? tr('No saved reels — tap bookmark')
                              : lastReelFetchError.isEmpty
                                  ? tr('Reel could not be loaded')
                                  : tr('Reel could not be loaded') + ' ($lastReelFetchError)',
                          style: const TextStyle(color: Colors.white)),
                      if (_source != 'Saved') ...<Widget>[
                        TextButton(
                            onPressed: _load, child: const Text('Retry')),
                        TextButton(
                            onPressed: () {
                              if (!AdultGate.open) return;
                              browse(
                                  _source == 'Reddit'
                                      ? 'https://www.reddit.com/r/nsfw/'
                                      : _source == 'TikPorn'
                                          ? 'https://tik.porn/'
                                          : _source == 'Shorties'
                                              ? 'https://www.pornhub.com/shorties/'
                                              : 'https://www.redgifs.com/',
                                  returnToCaller: true);
                            },
                            child: const Text('Open site (Verify)')),
                      ],
                    ],
                  ),
                )
              : PageView.builder(
                  controller: _pages,
                  scrollDirection: Axis.vertical,
                  allowImplicitScrolling: true,
                  itemCount: shown.length,
                  onPageChanged: (int i) {
                    _settle?.cancel();
                    setState(() => _page = i);
                    if (i > shown.length - 6) _more();
                    // Prefetch next posters so swipe is instant.
                    for (final int j in <int>[i + 1, i + 2]) {
                      if (j < shown.length &&
                          shown[j].poster.isNotEmpty) {
                        precacheImage(
                                ResizeImage(DiskImage(shown[j].poster),
                                    width: 720),
                                context)
                            .catchError((Object _) {});
                      }
                    }
                    _armAutoplay(i);
                  },
                  itemBuilder: (BuildContext context, int i) {
                    final ReelItem r = shown[i];
                    return Stack(
                      fit: StackFit.expand,
                      children: <Widget>[
                        if (r.poster.isNotEmpty)
                          _ChainImage(
                              candidates: _photoCandidates(r.poster),
                              cacheWidth: 720,
                              placeholder: (BuildContext c, bool loading) =>
                                  const SizedBox.shrink()),
                        if (i == _page &&
                            _autoplay &&
                            r.streamUrl.isNotEmpty)
                          InlineReelVideo(
                              key: ValueKey<String>(r.streamUrl),
                              url: r.streamUrl,
                              // Reddit inline gets its page referer
                              // too (queue already did): a referer-
                              // gated stream played from Play but
                              // not inline.
                              referer: r.source == 'RedGIF'
                                  ? 'https://www.redgifs.com/'
                                  : r.source == 'TikPorn'
                                      ? 'https://tik.porn/'
                                      : r.source == 'Shorties'
                                          ? 'https://www.pornhub.com/'
                                          : r.pageUrl,
                              tapToMute: true),
                        Positioned(
                          left: 14,
                          right: 14,
                          bottom: 28,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Text(
                                  r.creator.isEmpty
                                      ? r.source
                                      : '${r.source} · ${r.creator}',
                                  style: const TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.w800)),
                              Text(r.title,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style:
                                      const TextStyle(color: Colors.white)),
                              const SizedBox(height: 8),
                              // Wrap: Play + like/save + autoplay +
                              // counter overflowed 320dp at 1.3 font.
                              Wrap(
                                spacing: 8,
                                runSpacing: 4,
                                crossAxisAlignment:
                                    WrapCrossAlignment.center,
                                children: <Widget>[
                                  FilledButton.icon(
                                    icon: const Icon(Icons.play_arrow),
                                    label: const Text('Play'),
                                    onPressed: () => _playFrom(i),
                                  ),
                                  MarkButtons(
                                      id: r.pageUrl,
                                      liked: reelLiked,
                                      saved: reelSaved,
                                      color: Colors.white,
                                      onSaved: () =>
                                          _persistSavedMeta(r)),
                                  IconButton(
                                    tooltip: _autoplay
                                        ? 'Autoplay ON'
                                        : 'Autoplay OFF',
                                    icon: Icon(
                                        _autoplay
                                            ? Icons.play_circle
                                            : Icons.play_circle_outline,
                                        color: Colors.white),
                                    onPressed: () {
                                      setState(
                                          () => _autoplay = !_autoplay);
                                      setPref('wetreelAutoplay',
                                          _autoplay ? '1' : '0');
                                      // Inline mounts/unmounts on rebuild.
                                    },
                                  ),
                                  Text('${i + 1}/${shown.length}',
                                      style: const TextStyle(
                                          color: Colors.white70)),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                    );
                  },
                ),
    );
  }
}


/// Hub "Shorts" row (old app): 4 tall rounded cards per screen, views
/// bottom-left, red page dots under the row (one dot per 4 cards, the
/// active one is a long red pill). Tap a card = reel on that short.
class _HubShortsRow extends StatefulWidget {
  const _HubShortsRow({required this.items, required this.onOpen});
  final List<JavItem> items;
  final void Function(int index) onOpen;
  @override
  State<_HubShortsRow> createState() => _HubShortsRowState();
}

class _HubShortsRowState extends State<_HubShortsRow> {
  static const double _pad = 14;
  static const double _gap = 6;
  final ScrollController _sc = ScrollController();
  final ValueNotifier<int> _active = ValueNotifier<int>(0);
  double _pageW = 1;

  @override
  void initState() {
    super.initState();
    _sc.addListener(() {
      if (!_sc.hasClients || _pageW <= 0) return;
      final int pages = (widget.items.length / 4).ceil();
      final int a = (_sc.offset / _pageW).round().clamp(0, pages - 1);
      if (a != _active.value) _active.value = a;
    });
  }

  @override
  void dispose() {
    _sc.dispose();
    _active.dispose();
    super.dispose();
  }

  String _views(int n) {
    if (n >= 1000000) return '${(n / 1000000).toStringAsFixed(1)}M'.replaceAll('.0M', 'M');
    if (n >= 1000) return '${(n / 1000).toStringAsFixed(1)}K'.replaceAll('.0K', 'K');
    return '$n';
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (BuildContext c, BoxConstraints cons) {
      final double inner = cons.maxWidth - _pad * 2;
      final double w = (inner - _gap * 3) / 4;
      _pageW = (w + _gap) * 4;
      final int pages = (widget.items.length / 4).ceil();
      return Column(mainAxisSize: MainAxisSize.min, children: <Widget>[
        SizedBox(
          height: w * 1.45,
          child: ListView.builder(
            controller: _sc,
            scrollDirection: Axis.horizontal,
            // Visible cards only (Part1/96/97): offscreen
            // thumbs queued ahead of the 4 on screen.
            cacheExtent: 0,
            padding: const EdgeInsets.symmetric(horizontal: _pad),
            itemCount: widget.items.length,
            itemBuilder: (BuildContext c, int i) {
              final JavItem it = widget.items[i];
              return Padding(
                padding: EdgeInsets.only(right: i == widget.items.length - 1 ? 0 : _gap),
                child: SizedBox(
                  width: w,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => widget.onOpen(i),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: Stack(fit: StackFit.expand, children: <Widget>[
                        const DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                              colors: <Color>[Color(0xFF262626), Color(0xFF101010)],
                            ),
                          ),
                        ),
                        _itemPoster(it, cacheWidth: 300),
                        // Views scrim only (Part1/97): 60dp at
                        // 72% black darkened ~40% of the small
                        // card; 34dp at 45% keeps views readable
                        // without dimming the thumbnail.
                        const Positioned(
                          left: 0, right: 0, bottom: 0, height: 34,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.bottomCenter,
                                end: Alignment.topCenter,
                                colors: <Color>[Color(0x73000000), Color(0x00000000)],
                              ),
                            ),
                          ),
                        ),
                        if (it.views > 0)
                          Positioned(
                            left: 7, bottom: 6,
                            child: Row(mainAxisSize: MainAxisSize.min, children: <Widget>[
                              const Icon(Icons.play_arrow, color: Colors.white, size: 13),
                              const SizedBox(width: 1),
                              Text(_views(it.views),
                                  style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w800,
                                      shadows: <Shadow>[Shadow(color: Colors.black87, blurRadius: 4)])),
                            ]),
                          ),
                      ]),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        if (pages > 1)
          ValueListenableBuilder<int>(
            valueListenable: _active,
            builder: (BuildContext c, int a, Widget? _) => Padding(
              padding: const EdgeInsets.only(top: 5, bottom: 0),
              child: Row(mainAxisAlignment: MainAxisAlignment.center, children: <Widget>[
                for (int i = 0; i < pages; i++)
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    margin: const EdgeInsets.symmetric(horizontal: 2.5),
                    width: i == a ? 18 : 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: i == a ? const Color(0xFFE50914) : const Color(0xFF4D4D4D),
                      borderRadius: BorderRadius.circular(99),
                    ),
                  ),
              ]),
            ),
          ),
      ]);
    });
  }
}
