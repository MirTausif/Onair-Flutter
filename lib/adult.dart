// Adult section UI for Onair Flutter (parts 66-93, 96).
// Coordinator integration:
//   await AdultGate.load();            // in shell init
//   AdultEntryTile()                   // Categories + Show 18+ entry
//   IAmAbove18Tile()                   // Settings "I am above 18"
//   AdultSettingsSection()             // Settings: PIN + site ON/OFF
//   AdultHubScreen()                   // full Adult/JAV hub
//   JavAiScreen(), AdultCollectScreen()
// Nothing adult renders while the 18+ gate is OFF.
import 'dart:async';
import 'dart:convert';
import 'dart:math' show Random;

import 'dart:typed_data' show ByteData, Uint8List;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'adult_fetch.dart';
import 'bridge.dart';
import 'manga.dart';
import 'theme.dart'
    show PosterSemantics, fontGrow, gridCols, pushOnce;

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

  /// Gate truly open: 18+ ON and (no PIN, or PIN entered this session).
  /// Gaming/JAVair/mature-Kick/Home-recent must use this, not [enabled]
  /// alone, or a set PIN is bypassed outside the Adult hub (manga.dart
  /// already gates this way). [unlockTick] bumps on every lock-state
  /// change so already-visited tabs can listen and re-gate live.
  static bool get open => enabled.value && (!hasPin || unlocked);
  static final ValueNotifier<int> unlockTick = ValueNotifier<int>(0);
  static void _bumpUnlock() => unlockTick.value++;
  static bool siteOn(String id) => !sitesOff.value.contains(id);
  static Set<String> get enabledSiteIds => allAdultSites
      .map((AdultSite s) => s.id)
      .where(siteOn)
      .toSet();

  static Future<void> load() async {
    try {
      enabled.value = (await getPref('adult18')) == '1';
      final String storedPin = (await getPref('adultPin')) ?? '';
      if (storedPin.isEmpty || _isPinHash(storedPin)) {
        _pinHash = storedPin;
      } else if (storedPin.startsWith('v1:')) {
        // Corrupt hash: keeping it would lock the user out forever
        // (no PIN could ever match), so drop it like no PIN.
        debugPrint('AdultGate: corrupt PIN hash dropped');
        _pinHash = '';
        await setPref('adultPin', '');
      } else {
        // Old builds stored the PIN in plaintext: hash it now and
        // overwrite the pref, so the plaintext leaves the disk.
        _pinHash = _hashPin(storedPin);
        await setPref('adultPin', _pinHash);
      }
      final String? off = await getPref('adultSitesOff');
      if (off != null && off.isNotEmpty) {
        sitesOff.value =
            (jsonDecode(off) as List<dynamic>).map((dynamic e) => '$e').toSet();
      }
    } catch (e) {
      debugPrint('AdultGate load failed: $e');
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

  static bool checkPin(String pin) {
    if (_pinHash.isEmpty) return true; // no PIN: nothing to unlock
    if (_pinMatches(pin, _pinHash)) {
      unlocked = true;
      _bumpUnlock();
      return true;
    }
    return false;
  }

  static Future<void> setSiteOn(String id, bool on) async {
    final Set<String> next = Set<String>.from(sitesOff.value);
    if (on) {
      next.remove(id);
    } else {
      next.add(id);
    }
    sitesOff.value = next;
    await setPref('adultSitesOff', jsonEncode(next.toList()));
  }
}

Future<bool> _askPin(BuildContext context, String title) async {
  if (!AdultGate.hasPin || AdultGate.unlocked) return true;
  final TextEditingController c = TextEditingController();
  final bool? ok = await showDialog<bool>(
    context: context,
    builder: (BuildContext ctx) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: c,
        obscureText: true,
        keyboardType: TextInputType.number,
        maxLength: 8,
        decoration: const InputDecoration(labelText: 'PIN'),
      ),
      actions: <Widget>[
        TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel')),
        FilledButton(
            onPressed: () =>
                Navigator.pop(ctx, AdultGate.checkPin(c.text.trim())),
            child: const Text('Unlock')),
      ],
    ),
  );
  // Dialog exit animation still rebuilds the TextField after the
  // future completes; disposing now crashed it (community/manga).
  Future<void>.delayed(const Duration(milliseconds: 400), c.dispose);
  return ok == true;
}

/// Public PIN prompt for other screens that must not bypass the PIN
/// (Settings clear-all wiped the PIN without asking).
Future<bool> askAdultPin(BuildContext context, String title) =>
    _askPin(context, title);

Future<void> _openHub(BuildContext context) async {
  if (!AdultGate.enabled.value) return;
  if (!await _askPin(context, 'Adult PIN')) return;
  if (!context.mounted) return;
  await pushOnce(context,
      MaterialPageRoute<void>(builder: (_) => const AdultHubScreen()));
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
              ? 'Adult PIN locked — Adult tab থেকে PIN দিন'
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
        debugPrint('marks $prefKey load failed: $e');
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
final LocalMarks shortLiked = LocalMarks('shortLiked');
final LocalMarks shortSaved = LocalMarks('shortSaved');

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
        return SwitchListTile(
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
        return ListTile(
          leading: const Icon(Icons.no_adult_content),
          title: Text(label),
          subtitle: const Text('JAV · Western · Exclusive · Hentai'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _openHub(context),
        );
      },
    );
  }
}

/// Settings block: PIN set/change/remove + per-site ON/OFF.
/// Render only when 18+ is ON (coordinator may wrap it either way).
class AdultSettingsSection extends StatefulWidget {
  const AdultSettingsSection({super.key});
  @override
  State<AdultSettingsSection> createState() => _AdultSettingsState();
}

class _AdultSettingsState extends State<AdultSettingsSection> {
  Future<void> _editPin() async {
    // Changing/removing the PIN while it is locked must ask for it
    // first — Settings showed this tile whenever 18+ was ON, so anyone
    // could delete the PIN without knowing it.
    if (AdultGate.hasPin && !AdultGate.unlocked) {
      if (!await _askPin(context, 'Enter current PIN')) return;
      if (!mounted) return;
    }
    final TextEditingController c = TextEditingController();
    final String? pin = await showDialog<String>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: const Text('Adult PIN'),
        content: TextField(
          controller: c,
          obscureText: true,
          keyboardType: TextInputType.number,
          maxLength: 8,
          decoration: const InputDecoration(
              labelText: 'New PIN (empty = remove)'),
        ),
        actions: <Widget>[
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, c.text.trim()),
              child: const Text('Save')),
        ],
      ),
    );
    Future<void>.delayed(const Duration(milliseconds: 400), c.dispose);
    if (pin == null) return;
    await AdultGate.setPin(pin);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    // Self-guarding: only while the gate is truly open. Rendered
    // while PIN-locked, this section let anyone change/remove the
    // PIN and flip adult sites without entering it.
    return ListenableBuilder(
      listenable:
          Listenable.merge(<Listenable>[AdultGate.enabled, AdultGate.unlockTick]),
      builder: (BuildContext context, Widget? child) {
        if (!AdultGate.open) return const SizedBox.shrink();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            ListTile(
              leading: const Icon(Icons.pin),
              title: Text(AdultGate.hasPin
                  ? 'Change / remove Adult PIN'
                  : 'Set Adult PIN'),
              subtitle: const Text('Asked before Adult opens'),
              onTap: _editPin,
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Text('Adult websites ON/OFF',
                  style: TextStyle(fontWeight: FontWeight.w700)),
            ),
            ValueListenableBuilder<Set<String>>(
              valueListenable: AdultGate.sitesOff,
              builder: (BuildContext context, Set<String> off, Widget? ch) {
                return Column(
                  children: allAdultSites.map((AdultSite s) {
                    return SwitchListTile(
                      dense: true,
                      title: Text(s.name),
                      subtitle: Text(s.tag.toUpperCase()),
                      value: !off.contains(s.id),
                      onChanged: (bool v) => AdultGate.setSiteOn(s.id, v),
                    );
                  }).toList(),
                );
              },
            ),
          ],
        );
      },
    );
  }
}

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

class JavCard extends StatelessWidget {
  const JavCard({super.key, required this.item, this.onTap});
  final JavItem item;
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context) {
    final VoidCallback tap = onTap ??
        () => pushOnce(context,
            MaterialPageRoute<void>(
                builder: (_) => JavDetailScreen(item: item)));
    // Clean label instead of merged 'U CODE 3 <title>' fragments.
    return PosterSemantics(
      label: '${item.code.isEmpty ? item.siteName : item.code}'
          '${item.isUncensored ? ', uncensored' : ''}'
          '${item.sources.length > 1 ? ', ${item.sources.length} sources' : ''}'
          '${item.title.isEmpty ? '' : ', ${item.title}'}',
      onTap: tap,
      child: InkWell(
      onTap: tap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: item.poster.isEmpty
                  ? Container(
                      color: Theme.of(context).colorScheme.surfaceContainerHighest,
                      child: const Center(child: Icon(Icons.movie)),
                    )
                  : Image.network(
                      item.poster,
                      fit: BoxFit.cover,
                      width: double.infinity,
                      cacheWidth: 360,
                      errorBuilder: (BuildContext c, Object e, StackTrace? s) =>
                          Container(
                        color:
                            Theme.of(c).colorScheme.surfaceContainerHighest,
                        child: const Center(child: Icon(Icons.broken_image)),
                      ),
                    ),
            ),
          ),
          const SizedBox(height: 4),
          Row(
            children: <Widget>[
              if (item.isUncensored) ...<Widget>[
                const UBadge(),
                const SizedBox(width: 4),
              ],
              Expanded(
                child: Text(
                  item.code.isEmpty ? item.siteName : item.code,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 12, fontWeight: FontWeight.w700),
                ),
              ),
              if (item.sources.length > 1)
                Text('${item.sources.length}',
                    style: const TextStyle(fontSize: 11)),
            ],
          ),
          Text(item.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11)),
        ],
      ),
      ),
    );
  }
}

Widget _grid(BuildContext context, List<JavItem> items) {
  return GridView.builder(
    padding: const EdgeInsets.all(10),
    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
      crossAxisCount: gridCols(context, target: 115),
      crossAxisSpacing: 10,
      mainAxisSpacing: 12,
      childAspectRatio: 0.62,
    ),
    itemCount: items.length,
    itemBuilder: (BuildContext context, int i) =>
        RepaintBoundary(child: JavCard(item: items[i])),
  );
}

// ------------------------------------------------------------------- hub

class AdultHubScreen extends StatefulWidget {
  const AdultHubScreen({super.key});
  @override
  State<AdultHubScreen> createState() => _AdultHubState();
}

class _AdultHubState extends State<AdultHubScreen> with _GateLoad {
  final TextEditingController _search = TextEditingController();
  String _chip = 'Latest';
  String _query = '';
  bool _liveBusy = false;
  List<JavItem> _live = <JavItem>[];
  List<AdultSite> _verify = <AdultSite>[];
  Timer? _debounce;
  List<JavItem>? _visCache;
  String _visKey = '';
  String _hitKey = '';
  String _actressHit = '';
  String _studioHit = '';
  int _liveGen = 0;
  final Set<String> _verifyOpened = <String>{};

  static const List<String> _chips = <String>[
    'Latest',
    'Popular',
    'Most Viewed',
    'Top Rated',
    'Uncensored',
  ];

  @override
  void initState() {
    super.initState();
    gateLoad(() {
      JavCatalogue.instance.load().then((_) {
        if (mounted) setState(() {});
      });
    });
  }

  @override
  void dispose() {
    _liveGen++;
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  List<JavItem> _visible() {
    final JavCatalogue cat = JavCatalogue.instance;
    // Cached by query+chip+catalogue size: search/filter/sort over
    // 86k rows ran on EVERY build — each live-site setState, verify
    // chip tap and gate tick re-searched the whole catalogue.
    final String key =
        '$_query|$_chip|${identityHashCode(cat.items)}|${cat.items.length}';
    if (_visKey == key && _visCache != null) return _visCache!;
    _visKey = key;
    if (_query.isNotEmpty) {
      return _visCache = cat.search(_query, limit: 150);
    }
    if (_chip == 'Latest') {
      return _visCache = cat.items.take(300).toList();
    }
    if (_chip == 'Popular' || _chip == 'Most Viewed') {
      // Top 300 by source count without sorting all ~86k rows on
      // the UI thread (one jank frame per chip tap): count how
      // many items sit at each source count, find the threshold
      // count that fills 300, then collect in catalogue order.
      // Dart's sort is unstable, so equal-count order was already
      // unspecified; catalogue order is at least deterministic.
      final Map<int, int> freq = <int, int>{};
      for (final JavItem i in cat.items) {
        freq[i.sources.length] = (freq[i.sources.length] ?? 0) + 1;
      }
      if (freq.isEmpty) return _visCache = <JavItem>[];
      final List<int> counts = freq.keys.toList()
        ..sort((int a, int b) => b.compareTo(a));
      int threshold = counts.last;
      int filled = 0;
      for (final int c in counts) {
        threshold = c;
        filled += freq[c]!;
        if (filled >= 300) break;
      }
      // One collect pass: above-threshold buckets are small by
      // construction (<300 total), the threshold bucket is capped
      // at what is still needed to reach 300.
      final int above = filled - freq[threshold]!;
      final Map<int, List<JavItem>> buckets = <int, List<JavItem>>{};
      for (final JavItem i in cat.items) {
        final int c = i.sources.length;
        if (c > threshold) {
          (buckets[c] ??= <JavItem>[]).add(i);
        } else if (c == threshold) {
          final List<JavItem> b = buckets[c] ??= <JavItem>[];
          if (b.length < 300 - above) b.add(i);
        }
      }
      final List<JavItem> out = <JavItem>[];
      for (final int c in counts) {
        if (c < threshold) break;
        out.addAll(buckets[c] ?? const <JavItem>[]);
      }
      return _visCache = out.length > 300 ? out.sublist(0, 300) : out;
    }
    // Uncensored / Top Rated: stop at 300 instead of building the
    // full filtered list (tens of thousands) only to take(300).
    final List<JavItem> out = <JavItem>[];
    for (final JavItem i in cat.items) {
      final bool keep = _chip == 'Uncensored'
          ? i.isUncensored
          : i.sources.length >= 3;
      if (keep) {
        out.add(i);
        if (out.length >= 300) break;
      }
    }
    return _visCache = out;
  }

  Future<void> _runLive() async {
    if (!AdultGate.open) return;
    // Submit before the debounce fires must search the typed text, not
    // the previous query still sitting in _query.
    final String q = _search.text.trim();
    if (q.isEmpty || _liveBusy) return;
    _query = q;
    final int gen = ++_liveGen;
    setState(() {
      _liveBusy = true;
      _live = <JavItem>[];
      _verify = <AdultSite>[];
    });
    try {
      await liveSearchJav(q,
          enabled: AdultGate.enabledSiteIds,
          onSite: (LiveSiteResult r) {
        // Stale query results must not append under a newer query.
        if (!mounted || gen != _liveGen) return;
        setState(() {
          final Set<String> seen =
              _live.map((JavItem i) => i.url).toSet();
          _live = <JavItem>[
            ..._live,
            ...r.items.where((JavItem i) => seen.add(i.url)),
          ];
          if (r.verify &&
              !_verify.any((AdultSite s) => s.id == r.site.id)) {
            _verify = <AdultSite>[..._verify, r.site];
          }
        });
      });
    } finally {
      if (mounted && gen == _liveGen) {
        setState(() => _liveBusy = false);
      }
    }
  }

  void _push(Widget w) {
    pushOnce(context, MaterialPageRoute<void>(builder: (_) => w));
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    final JavCatalogue cat = JavCatalogue.instance;
    final List<JavItem> items = _visible();
    // Actress / studio top hits, cached per query: the actress loop
    // lowercased every name (and the query) on every hub build.
    if (_query.length >= 3 && cat.loaded) {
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
      appBar: AppBar(title: const Text('Adult · JAV')),
      body: Column(
        children: <Widget>[
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
            decoration: const BoxDecoration(
              gradient: LinearGradient(colors: <Color>[
                Color(0xFF1A1A1A),
                Color(0xFF3A1020),
              ]),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const Text('JAV',
                    style: TextStyle(
                        color: Colors.white,
                        fontSize: 30,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 3)),
                Text(
                  cat.loaded
                      ? '${cat.items.length} videos · catalogue + live'
                      : cat.error.isEmpty
                          ? 'Catalogue loading…'
                          : cat.error,
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _search,
                  decoration: InputDecoration(
                    hintText: 'Code, actress, studio…',
                    prefixIcon: const Icon(Icons.search),
                    filled: true,
                    border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide: BorderSide.none),
                    suffixIcon: IconButton(
                      tooltip: 'Live search 12 sites',
                      icon: _liveBusy
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child:
                                  CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.travel_explore),
                      onPressed: _runLive,
                    ),
                  ),
                  onChanged: (String v) {
                    _debounce?.cancel();
                    _debounce =
                        Timer(const Duration(milliseconds: 250), () {
                      if (mounted) {
                        _liveGen++;
                        _liveBusy = false;
                        setState(() {
                          _query = v.trim();
                          _live = <JavItem>[];
                          _verify = <AdultSite>[];
                          _verifyOpened.clear();
                        });
                      }
                    });
                  },
                  onSubmitted: (_) => _runLive(),
                ),
              ],
            ),
          ),
          SizedBox(
            height: 52 * fontGrow(context),
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              children: <Widget>[
                _navChip('JAV AI', Icons.smart_toy,
                    () => _push(const JavAiScreen())),
                _navChip('Studios', Icons.business,
                    () => _push(const StudiosScreen())),
                _navChip('Actresses', Icons.person,
                    () => _push(const ActressesScreen())),
                _navChip('Shorts', Icons.swipe_vertical,
                    () => _push(const JavShortsScreen())),
                _navChip('JAVair', Icons.live_tv,
                    () => _push(const JavAirScreen())),
                _navChip('Western', Icons.public,
                    () => _push(const WesternScreen())),
                _navChip('Exclusive', Icons.lock,
                    () => _push(const ExclusiveScreen())),
                _navChip('Wetreel', Icons.swipe_vertical,
                    () => _push(const WetreelScreen())),
                _navChip(
                    'Hentai',
                    Icons.animation,
                    () => _push(const GenericAdultScreen(
                        title: 'Hentai', sites: hentaiSites))),
                _navChip('Indian Platforms', Icons.tv,
                    () => _push(const IndianPlatformsScreen())),
                _navChip('Manga 18+', Icons.menu_book,
                    () => _push(const MangaScreen(adult: true))),
                _navChip('Collect', Icons.collections_bookmark,
                    () => _push(const AdultCollectScreen())),
              ],
            ),
          ),
          SizedBox(
            height: 42 * fontGrow(context),
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              children: _chips.map((String c) {
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(c),
                    selected: _chip == c,
                    onSelected: (_) => setState(() => _chip = c),
                  ),
                );
              }).toList(),
            ),
          ),
          if (actressHit.isNotEmpty)
            ListTile(
              leading: const CircleAvatar(child: Icon(Icons.person)),
              title: Text(actressHit),
              subtitle: const Text('Actress profile'),
              onTap: () => _push(ActressProfileScreen(name: actressHit)),
            ),
          if (studioHit.isNotEmpty)
            ListTile(
              leading: CircleAvatar(child: Text(studioHit[0])),
              title: Text(studioHit),
              subtitle: const Text('Studio'),
              onTap: () => _push(StudioVideosScreen(prefix: studioHit)),
            ),
          if (_verify.isNotEmpty)
            Wrap(
              spacing: 8,
              children: _verify.map((AdultSite s) {
                final bool opened = _verifyOpened.contains(s.id);
                return ActionChip(
                  avatar: const Icon(Icons.verified_user, size: 16),
                  // browse() returns on launch, not on return: first
                  // tap opens Verify, second tap (after coming back)
                  // rechecks. Auto-recheck on launch always re-blocked.
                  label: Text(opened
                      ? 'Verify done? Recheck ${s.name}'
                      : 'Verify ${s.name}'),
                  onPressed: () async {
                    if (!AdultGate.open) return;
                    if (opened) {
                      _verifyOpened.remove(s.id);
                      await _runLive();
                    } else {
                      setState(() => _verifyOpened.add(s.id));
                      await browse(s.searchUrl(_query));
                    }
                  },
                );
              }).toList(),
            ),
          Expanded(
            child: !cat.loaded && cat.error.isEmpty
                ? const Center(child: CircularProgressIndicator())
                // No spread copy of up to 300 items per build when
                // there are no live results to append.
                : _grid(context,
                    _live.isEmpty ? items : <JavItem>[...items, ..._live]),
          ),
        ],
      ),
    );
  }

  Widget _navChip(String label, IconData icon, VoidCallback onTap) {
    return Padding(
      padding: const EdgeInsets.only(right: 8, top: 8, bottom: 8),
      child: ActionChip(
          avatar: Icon(icon, size: 16), label: Text(label), onPressed: onTap),
    );
  }
}

// ---------------------------------------------------------------- detail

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
  bool _busy = false;
  bool _resolveAgain = false;
  Future<void>? _resolveFuture;
  final Set<String> _verifyOpened = <String>{};
  String _note = '';

  @override
  void initState() {
    super.initState();
    _sources = List<JavSource>.from(widget.item.sources);
    gateLoad(() {
      _resolveAll();
      if (widget.item.code.isNotEmpty) _liveMerge();
    });
  }

  Future<void> _liveMerge() async {
    if (!AdultGate.open) return;
    final List<LiveSiteResult> results = await liveSearchJav(
        widget.item.code,
        enabled: AdultGate.enabledSiteIds);
    if (!mounted || !AdultGate.open) return;
    final Set<String> seen = _sources.map((JavSource s) => s.url).toSet();
    final List<JavSource> added = <JavSource>[];
    final List<AdultSite> verify = <AdultSite>[];
    for (final LiveSiteResult r in results) {
      if (r.verify) verify.add(r.site);
      for (final JavItem it in r.items) {
        for (final JavSource s in it.sources) {
          if (_sources.length + added.length >= 40) break;
          if (seen.add(s.url)) added.add(s);
        }
      }
    }
    if (added.isEmpty && verify.isEmpty) return;
    setState(() {
      _sources = <JavSource>[..._sources, ...added];
      _verify = verify;
    });
    if (added.isNotEmpty) _resolveAll();
  }

  Future<void> _resolveAll() {
    if (!AdultGate.open) return Future<void>.value();
    if (_busy) {
      // Live-merged sources arriving mid-resolve were dropped: the
      // busy guard returned and their servers never appeared.
      _resolveAgain = true;
      return _resolveFuture ?? Future<void>.value();
    }
    _resolveFuture = _resolveInner();
    return _resolveFuture!;
  }

  Future<void> _resolveInner() async {
    setState(() {
      _busy = true;
      _servers = <AdultServer>[];
    });
    try {
      final List<AdultServer> servers = await raceResolve(_sources,
          onServer: (AdultServer s) {
        if (!mounted) return;
        setState(() {
          if (!_servers.contains(s)) {
            _servers = <AdultServer>[..._servers, s];
          }
        });
      });
      if (!mounted) return;
      setState(() {
        _servers = servers;
        _note = servers.any((AdultServer s) => s.status == 2)
            ? ''
            : 'No stream proven yet — yellow may still play, Verify blocked sites.';
      });
    } catch (e) {
      debugPrint('detail resolve failed: $e');
      if (mounted) setState(() => _note = 'Server check failed — Refresh চাপুন');
    } finally {
      if (mounted) setState(() => _busy = false);
      _busy = false;
    }
    if (_resolveAgain && mounted) {
      _resolveAgain = false;
      await _resolveAll();
    }
  }

  Future<void> _playServer(AdultServer server) async {
    if (!AdultGate.open) return;
    // Green/yellow click plays THAT server first; a red (proven dead)
    // click queues it last behind usable servers instead of first.
    final List<AdultServer> usable = _servers
        .where((AdultServer s) => s != server && s.status != 0)
        .toList();
    final List<AdultServer> ordered = server.status == 0
        ? <AdultServer>[...usable, server]
        : <AdultServer>[server, ...usable];
    final Set<String> seenUrl = <String>{};
    final List<AdultServer> ready = ordered
        .where((AdultServer s) =>
            s.playUrl.isNotEmpty && seenUrl.add(s.playUrl))
        .toList();
    if (ready.isEmpty) {
      if (server.pageUrl.startsWith('http')) await browse(server.pageUrl);
      return;
    }
    // Per-server referer: each queue item carries its own source
    // page, so referer-gated CDNs accept it and auto-next to
    // another site never sends the previous site's page URL.
    await play(
      ready.map((AdultServer s) => s.playUrl).toList(),
      ready
          .map((AdultServer s) => '${s.name} · ${widget.item.code}')
          .toList(),
      0,
      referers: ready.map((AdultServer s) => s.pageUrl).toList(),
    );
  }

  Future<void> _playNow() async {
    if (!AdultGate.open) return;
    // Wait for an in-flight resolve instead of dumping the user into
    // the website because _servers was still empty.
    if (_busy) await _resolveFuture;
    if (!mounted || !AdultGate.open) return;
    if (_servers.isEmpty) await _resolveAll();
    final List<AdultServer> usable =
        _servers.where((AdultServer s) => s.status != 0).toList();
    if (usable.isNotEmpty) {
      await _playServer(usable.first);
    } else if (_sources.isNotEmpty) {
      await browse(_sources.first.url);
    }
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    final JavItem item = widget.item;
    return Scaffold(
      appBar: AppBar(title: Text(item.code.isEmpty ? item.siteName : item.code)),
      body: ListView(
        padding: const EdgeInsets.all(14),
        children: <Widget>[
          if (item.poster.isNotEmpty)
            ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: Image.network(item.poster,
                  height: 220, width: double.infinity, fit: BoxFit.cover,
                  cacheWidth: 720,
                  errorBuilder:
                      (BuildContext c, Object e, StackTrace? s) =>
                          const SizedBox.shrink()),
            ),
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              if (item.isUncensored ||
                  _sources.any((JavSource s) => s.uncensored)) ...<Widget>[
                const UBadge(),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: Text(
                    item.code.isEmpty ? item.siteName : item.code,
                    style: const TextStyle(
                        fontSize: 18, fontWeight: FontWeight.w800)),
              ),
              if (item.code.isNotEmpty)
                IconButton(
                  tooltip: 'Copy code',
                  icon: const Icon(Icons.copy),
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: item.code));
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text('${item.code} copied')));
                    }
                  },
                ),
            ],
          ),
          Text(item.title),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(
                child: FilledButton.icon(
                  onPressed: _playNow,
                  icon: const Icon(Icons.play_arrow),
                  label: const Text('Play Now'),
                ),
              ),
              const SizedBox(width: 10),
              OutlinedButton.icon(
                onPressed: _busy ? null : _resolveAll,
                icon: const Icon(Icons.refresh),
                label: const Text('Refresh'),
              ),
            ],
          ),
          if (_busy) const LinearProgressIndicator(),
          if (_note.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_note, style: const TextStyle(fontSize: 12)),
            ),
          const SizedBox(height: 16),
          const Text('Where to watch',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
          ..._sources.map((JavSource s) {
            return ListTile(
              dense: true,
              leading:
                  s.uncensored ? const UBadge() : const Icon(Icons.language),
              title: Text(s.name),
              subtitle: Text(s.url,
                  maxLines: 1, overflow: TextOverflow.ellipsis),
              trailing: const Icon(Icons.open_in_browser),
              onTap: () {
                if (AdultGate.open && s.url.startsWith('http')) {
                  browse(s.url);
                }
              },
            );
          }),
          if (_verify.isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: _verify.map((AdultSite s) {
                final bool opened = _verifyOpened.contains(s.id);
                return ActionChip(
                  avatar: const Icon(Icons.verified_user, size: 16),
                  label: Text(opened
                      ? 'Verify done? Recheck ${s.name}'
                      : 'Verify ${s.name}'),
                  onPressed: () async {
                    if (!AdultGate.open) return;
                    if (opened) {
                      _verifyOpened.remove(s.id);
                      await _liveMerge();
                    } else {
                      setState(() => _verifyOpened.add(s.id));
                      await browse(s.searchUrl(item.code));
                    }
                  },
                );
              }).toList(),
            ),
          ],
          const SizedBox(height: 16),
          const Text('Source',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
          if (_servers.isEmpty && !_busy)
            const ListTile(title: Text('No server extracted yet')),
          ..._servers.map((AdultServer s) {
            return ListTile(
              dense: true,
              leading: ServerDot(status: s.status),
              title: Row(
                children: <Widget>[
                  if (s.uncensored) ...<Widget>[
                    const UBadge(),
                    const SizedBox(width: 6),
                  ],
                  Expanded(child: Text(s.name)),
                ],
              ),
              subtitle: Text(
                s.quality > 0
                    ? '${s.quality}p · ${adultSiteName(s.site)}'
                    : adultSiteName(s.site),
              ),
              trailing: const Icon(Icons.play_circle_outline),
              onTap: () => _playServer(s),
            );
          }),
        ],
      ),
    );
  }
}

// ------------------------------------------------- studios / actresses

class StudiosScreen extends StatefulWidget {
  const StudiosScreen({super.key});
  @override
  State<StudiosScreen> createState() => _StudiosState();
}

class _StudiosState extends State<StudiosScreen> with _GateLoad {
  String _q = '';
  List<List<String>>? _studiosCache;
  String _studiosKey = '';
  List<JavItem> _western = <JavItem>[];
  bool _busy = false;
  int _searchGen = 0;

  @override
  void initState() {
    super.initState();
    gateLoad(() {
      JavCatalogue.instance.load().then((_) {
        if (mounted) setState(() {});
      });
    });
  }

  Future<void> _studioSearch() async {
    final String q = _q.trim();
    if (q.isEmpty || !AdultGate.open) return;
    final int gen = ++_searchGen;
    setState(() => _busy = true);
    try {
      // Rule: adult-tag sites only, FullPorn > xMovies > others, no JAV.
      final List<JavItem> r =
          await studioSearch(q, enabled: AdultGate.enabledSiteIds);
      if (!mounted || gen != _searchGen) return;
      setState(() => _western = r);
    } catch (e) {
      debugPrint('studio search failed: $e');
    } finally {
      if (mounted && gen == _searchGen) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    final JavCatalogue cat = JavCatalogue.instance;
    // Exact old ST_LIST (703) + ST_LOGOS (513 exact, +indian merge) from indian-logos.js;
    // Indian platform logos merge in like the old app. Letter
    // placeholder / favicon chain only when no exact logo is known.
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
              decoration: InputDecoration(
                hintText: 'Studio search (FullPorn, xMovies…)',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: IconButton(
                    icon: const Icon(Icons.travel_explore),
                    onPressed: _studioSearch),
                border: const OutlineInputBorder(),
              ),
              onChanged: (String v) => setState(() {
                _q = v;
                _searchGen++;
                _busy = false;
                _western = <JavItem>[];
              }),
              onSubmitted: (_) => _studioSearch(),
            ),
          ),
          if (_busy) const LinearProgressIndicator(),
          if (_western.isNotEmpty)
            Expanded(child: _grid(context, _western))
          else if (studios.isEmpty)
            const Expanded(
                child: Center(child: Text('Studio logos loading…')))
          else
            Expanded(
              child: GridView.builder(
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
                        MaterialPageRoute<void>(
                            builder: (_) =>
                                _PlatformSearchScreen(name: name))),
                    child: Column(
                      children: <Widget>[
                        Expanded(child: _StudioLogo(name: name, domain: domain)),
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

/// Old stBox(): exact logo on its bg/ink, else favicon chain, else
/// letter. Never a poster/photo as logo.
class _StudioLogo extends StatelessWidget {
  const _StudioLogo({required this.name, required this.domain});
  final String name;
  final String domain;

  Color? _hex(String v) {
    final String h = v.replaceAll('#', '');
    if (h.length != 6) return null;
    final int? n = int.tryParse(h, radix: 16);
    return n == null ? null : Color(0xFF000000 | n);
  }

  @override
  Widget build(BuildContext context) {
    final JavCatalogue cat = JavCatalogue.instance;
    final Map<String, String>? logo = cat.studioLogos[name];
    final String indian = cat.indianLogos[name] ?? '';
    String url = logo?['u'] ?? '';
    Color bg = const Color(0xFFF2F2EE);
    if (logo != null) {
      final String b = logo['bg'] ?? 'transparent';
      bg = b == 'transparent'
          ? (logo['ink'] == 'light'
              ? const Color(0xFF111111)
              : const Color(0xFFF2F2EE))
          : (_hex(b) ?? bg);
    }
    Widget inner;
    final Uint8List? dataBytes =
        url.startsWith('data:') ? _logoBytes(url) : null;
    // Indian bytes decoded only in the branch that shows them: the
    // eager decode ran for every studio card build, logo or not.
    if (dataBytes != null) {
      inner = Image.memory(dataBytes,
          cacheWidth: 240,
          fit: BoxFit.contain,
          errorBuilder: (BuildContext c, Object e, StackTrace? st) =>
              _letter());
    } else if (url.isNotEmpty && !url.startsWith('data:')) {
      inner = Image.network(url,
          fit: BoxFit.contain,
          cacheWidth: 240,
          errorBuilder: (BuildContext c, Object e, StackTrace? st) =>
              _favicon());
    } else if (indian.isNotEmpty && _logoBytes(indian) != null) {
      inner = Image.memory(_logoBytes(indian)!,
          cacheWidth: 240,
          fit: BoxFit.contain,
          errorBuilder: (BuildContext c, Object e, StackTrace? st) =>
              _favicon());
    } else {
      inner = _favicon();
    }
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
          color: bg, borderRadius: BorderRadius.circular(20)),
      child: inner,
    );
  }

  Widget _letter() => Center(
        child: Text(name.isEmpty ? '?' : name[0].toUpperCase(),
            style: const TextStyle(
                fontSize: 30,
                fontWeight: FontWeight.w900,
                color: Color(0xFF111111))),
      );

  Widget _favicon() {
    if (domain.isEmpty) return _letter();
    final String d = Uri.encodeComponent(domain.trim());
    final List<String> chain = <String>[
      'https://t3.gstatic.com/faviconV2?client=SOCIAL&type=FAVICON'
          '&url=https://$d&size=128',
      'https://www.google.com/s2/favicons?sz=128&domain=$d',
      'https://icons.duckduckgo.com/ip3/$d.ico',
    ];
    Widget img(int i) => Image.network(chain[i],
        fit: BoxFit.contain,
        cacheWidth: 160,
        errorBuilder: (BuildContext c, Object e, StackTrace? st) =>
            i + 1 < chain.length ? img(i + 1) : _letter());
    return img(0);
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
          : _grid(context, items),
    );
  }
}

class ActressesScreen extends StatefulWidget {
  const ActressesScreen({super.key});
  @override
  State<ActressesScreen> createState() => _ActressesState();
}

class _ActressesState extends State<ActressesScreen> with _GateLoad {
  List<StarItem> _stars = <StarItem>[];
  bool _busy = true;
  String _cat = 'all'; // all | ws | we | jv | saved (old STAR_CATS + saved)
  String _q = '';
  bool _mergeDone = false;
  List<StarItem>? _shownCache;
  String _shownKey = '';

  @override
  void initState() {
    super.initState();
    actressSaved.load();
    actressSaved.ids.addListener(_marksChanged);
    gateLoad(() {
      fetchStars().then((List<StarItem> r) {
        if (!mounted) return;
        setState(() {
          _stars = r;
          _busy = false;
        });
        _mergeDone = false; // fresh star list needs the merge again
        _mergeCatalogue();
      }).catchError((Object e) {
        debugPrint('stars load failed: $e');
        if (mounted) setState(() => _busy = false);
        _mergeDone = false;
        _mergeCatalogue();
      });
      JavCatalogue.instance.load().then((_) => _mergeCatalogue());
    });
  }

  void _marksChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    actressSaved.ids.removeListener(_marksChanged);
    super.dispose();
  }

  /// Catalogue JAV actresses merge into the same grid (84): Worker
  /// stars stay first, catalogue-only names append with their first
  /// video poster — grid is never Worker-only or catalogue-only.
  void _mergeCatalogue() {
    if (!mounted || _mergeDone || !JavCatalogue.instance.loaded) return;
    _mergeDone = true;
    final JavCatalogue cat = JavCatalogue.instance;
    final Set<String> have =
        _stars.map((StarItem st) => st.name.toLowerCase()).toSet();
    final List<StarItem> extra = <StarItem>[];
    for (final MapEntry<String, int> e in cat.actresses()) {
      if (!have.add(e.key.toLowerCase())) continue;
      final List<JavItem> vids = cat.byActress(e.key, limit: 1);
      extra.add(StarItem(<String, dynamic>{
        'id': 'cat:${e.key}',
        'n': e.key,
        'c': 'jv',
        'i': vids.isEmpty ? '' : vids.first.poster,
        'count': e.value,
      }));
    }
    if (extra.isEmpty) return;
    setState(() => _stars = <StarItem>[..._stars, ...extra]);
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    // Cached: filtering + lowercasing every star name ran per build
    // (each keystroke, each save-mark toggle).
    final String shownKey =
        '${identityHashCode(_stars)}|${_stars.length}|$_cat|$_q|'
        '${identityHashCode(actressSaved.ids.value)}';
    if (_shownKey != shownKey || _shownCache == null) {
      _shownKey = shownKey;
      _shownCache = _stars
          .where((StarItem st) =>
              (_cat == 'all' ||
                  st.cat == _cat ||
                  (_cat == 'saved' && actressSaved.has(st.name))) &&
              (_q.isEmpty || st.name.toLowerCase().contains(_q)))
          .toList();
    }
    final List<StarItem> shown = _shownCache!;
    return Scaffold(
      appBar: AppBar(
          title: Text(
              'Actresses${_stars.isEmpty ? '' : ' (${shown.length})'}')),
      body: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              decoration: const InputDecoration(
                hintText: 'Search stars…',
                prefixIcon: Icon(Icons.search),
                border: OutlineInputBorder(),
              ),
              onChanged: (String v) =>
                  setState(() => _q = v.trim().toLowerCase()),
            ),
          ),
          SizedBox(
            height: 42 * fontGrow(context),
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              children: const <List<String>>[
                <String>['all', 'All'],
                <String>['ws', 'Web Series'],
                <String>['we', 'Western'],
                <String>['jv', 'JAV'],
                <String>['saved', 'Saved'],
              ].map((List<String> c) {
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(c[1]),
                    selected: _cat == c[0],
                    onSelected: (_) => setState(() => _cat = c[0]),
                  ),
                );
              }).toList(),
            ),
          ),
          if (_busy) const LinearProgressIndicator(),
          Expanded(
            child: shown.isNotEmpty
                ? GridView.builder(
                    padding: const EdgeInsets.all(10),
                    gridDelegate:
                        SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: gridCols(context, target: 115),
                      crossAxisSpacing: 10,
                      mainAxisSpacing: 10,
                      childAspectRatio: 0.72,
                    ),
                    itemCount: shown.length,
                    itemBuilder: (BuildContext context, int i) {
                      final StarItem st = shown[i];
                      return InkWell(
                        onTap: () => pushOnce(
                            context,
                            MaterialPageRoute<void>(
                                builder: (_) => ActressProfileScreen(
                                    name: st.name, star: st))),
                        child: Column(
                          children: <Widget>[
                            Expanded(
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(12),
                                child: _starPhoto(st),
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(st.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontWeight: FontWeight.w700)),
                            Text(
                                (st.cat == 'jv'
                                        ? 'JAV'
                                        : st.cat == 'we'
                                            ? 'Western'
                                            : st.cat == 'ws'
                                                ? 'Web Series'
                                                : '') +
                                    (st.raw['count'] == null
                                        ? ''
                                        : ' · ${st.raw['count']} videos'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 11)),
                          ],
                        ),
                      );
                    },
                  )
                : _busy
                    ? const Center(child: CircularProgressIndicator())
                    : _catalogueActresses(context),
          ),
        ],
      ),
    );
  }

  /// Worker empty/blocked: catalogue-derived actresses, never dead.
  Widget _catalogueActresses(BuildContext context) {
    final JavCatalogue cat = JavCatalogue.instance;
    final List<MapEntry<String, int>> list = cat
        .actresses()
        .where((MapEntry<String, int> e) =>
            _q.isEmpty || e.key.toLowerCase().contains(_q))
        .toList();
    if (list.isEmpty) {
      return const Center(
          child: Text('Stars could not load — catalogue loading…'));
    }
    return GridView.builder(
      padding: const EdgeInsets.all(10),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: gridCols(context, target: 115),
        crossAxisSpacing: 10,
        mainAxisSpacing: 10,
        childAspectRatio: 0.72,
      ),
      itemCount: list.length,
      itemBuilder: (BuildContext context, int i) {
        final MapEntry<String, int> e = list[i];
        final List<JavItem> vids = cat.byActress(e.key, limit: 1);
        return InkWell(
          onTap: () => pushOnce(
              context,
              MaterialPageRoute<void>(
                  builder: (_) => ActressProfileScreen(name: e.key))),
          child: Column(
            children: <Widget>[
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: vids.isNotEmpty && vids.first.poster.isNotEmpty
                      ? Image.network(vids.first.poster,
                          fit: BoxFit.cover,
                          width: double.infinity,
                          cacheWidth: 300,
                          errorBuilder: (BuildContext c, Object err,
                                  StackTrace? st) =>
                              const Center(child: Icon(Icons.person)))
                      : const Center(child: Icon(Icons.person, size: 44)),
                ),
              ),
              const SizedBox(height: 4),
              Text(e.key,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w700)),
              Text('${e.value} videos',
                  style: const TextStyle(fontSize: 11)),
            ],
          ),
        );
      },
    );
  }
}

Widget _starPhoto(StarItem st) {
  Widget fallback() => st.photoFallback.isEmpty
      ? const Center(child: Icon(Icons.person, size: 44))
      : Image.network(st.photoFallback,
          fit: BoxFit.cover,
          width: double.infinity,
          cacheWidth: 300,
          errorBuilder: (BuildContext c, Object e, StackTrace? s) =>
              const Center(child: Icon(Icons.person, size: 44)));
  if (st.photo.isEmpty) return fallback();
  return Image.network(st.photo,
      fit: BoxFit.cover,
      width: double.infinity,
      cacheWidth: 300,
      errorBuilder: (BuildContext c, Object e, StackTrace? s) => fallback());
}

class ActressProfileScreen extends StatefulWidget {
  const ActressProfileScreen({super.key, required this.name, this.star});
  final String name;
  final StarItem? star;
  @override
  State<ActressProfileScreen> createState() => _ActressProfileState();
}

class _ActressProfileState extends State<ActressProfileScreen> with _GateLoad {
  List<JavItem> _vids = <JavItem>[];
  bool _busy = true;
  bool _liveBusy = false;
  int _catShown = 0; // catalogue rows paged in so far
  int _catTotal = 0;
  List<String>? _photosCache;
  Object? _photosSrc;

  @override
  void initState() {
    super.initState();
    actressSaved.load();
    gateLoad(_load);
  }

  Future<void> _load() async {
    if (!AdultGate.open) return;
    if (mounted) {
      setState(() {
        _busy = true;
        _liveBusy = true;
      });
    }
    await JavCatalogue.instance.load();
    final JavCatalogue cat0 = JavCatalogue.instance;
    _catTotal = cat0.actressCount(widget.name);
    final List<JavItem> cat = cat0.byActress(widget.name, limit: 300);
    _catShown = cat.length;
    if (mounted) {
      setState(() {
        _vids = cat;
        _busy = false;
      });
    }
    // Live merge: JAV stars search JAV sites, western/web-series stars
    // search adult-tag sites. Catalogue rows stay first, no dup urls.
    try {
      final bool jav = widget.star == null || widget.star!.cat == 'jv';
      final List<JavItem> live = <JavItem>[];
      if (jav) {
        final List<LiveSiteResult> r = await liveSearchJav(widget.name,
            enabled: AdultGate.enabledSiteIds);
        for (final LiveSiteResult e in r) {
          live.addAll(e.items);
        }
      } else {
        live.addAll(await westernSearch(widget.name,
            enabled: AdultGate.enabledSiteIds));
      }
      if (!mounted || !AdultGate.open) return;
      final Set<String> seen = _vids.map((JavItem i) => i.url).toSet();
      setState(() {
        if (live.isNotEmpty) {
          _vids = <JavItem>[
            ..._vids,
            ...live.where((JavItem i) => seen.add(i.url)),
          ];
        }
      });
    } catch (e) {
      debugPrint('actress live merge failed: $e');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _liveBusy = false;
        });
      }
    }
  }

  /// Next catalogue page (85 lazy): appended before live rows would
  /// duplicate — url-deduped against everything already shown.
  void _moreCatalogue() {
    final List<JavItem> more = JavCatalogue.instance
        .byActress(widget.name, limit: 300, offset: _catShown);
    _catShown += more.length;
    final Set<String> seen = _vids.map((JavItem i) => i.url).toSet();
    setState(() {
      _vids = <JavItem>[
        ..._vids,
        ...more.where((JavItem i) => seen.add(i.url)),
      ];
    });
  }

  /// Photos (85): Worker gallery first, then star photo/fallback,
  /// then deduped video posters. Empty posters never shown.
  List<String> get _photos {
    // Cached by _vids identity: dedup over 300+ posters ran per build.
    if (identical(_photosSrc, _vids) && _photosCache != null) {
      return _photosCache!;
    }
    final StarItem? st = widget.star;
    final List<String> out = <String>[];
    final Set<String> seen = <String>{};
    void add(String u) {
      if (u.startsWith('http') && seen.add(u)) out.add(u);
    }

    if (st != null) {
      st.gallery.forEach(add);
      add(st.photo);
      add(st.photoFallback);
    }
    for (final JavItem v in _vids) {
      add(v.poster);
    }
    _photosSrc = _vids;
    return _photosCache = out;
  }

  void _openPhoto(int i) {
    final List<String> photos = _photos;
    pushOnce(
        context,
        MaterialPageRoute<void>(
            builder: (_) => _PhotoViewer(photos: photos, start: i)));
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    final StarItem? st = widget.star;
    // Once per build: _photos[i] in the grid itemBuilder rebuilt the
    // whole deduped list for every photo card.
    final List<String> photos = _photos;
    final List<String> details = <String>[
      if (st != null && st.aliases.isNotEmpty)
        'Also known as: ${st.aliases.join(', ')}',
      if (st != null && '${st.raw['k'] ?? ''}'.isNotEmpty)
        'Country: ${st.raw['k']}',
      if (st != null && '${st.raw['u'] ?? ''}'.isNotEmpty)
        'Cup: ${st.raw['u']}',
      if (st != null && '${st.raw['m'] ?? ''}'.isNotEmpty)
        'Bust-Waist-Hip: ${st.raw['m']}',
      if (st != null && '${st.raw['h'] ?? ''}'.isNotEmpty)
        'Hair: ${st.raw['h']}',
      if (st != null && '${st.raw['bd'] ?? ''}'.isNotEmpty)
        'Born: ${st.raw['bd']}',
      if (st != null && '${st.raw['p'] ?? ''}'.isNotEmpty)
        'Birthplace: ${st.raw['p']}',
    ];
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: Text(widget.name,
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
                  MaterialPageRoute<void>(
                      builder: (_) =>
                          JavShortsScreen(actress: widget.name))),
            ),
          ],
          bottom: const TabBar(tabs: <Tab>[
            Tab(text: 'Videos'),
            Tab(text: 'Photos'),
          ]),
        ),
        body: Column(
          children: <Widget>[
            Padding(
                padding: const EdgeInsets.all(12),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: SizedBox(
                          width: 84,
                          height: 112,
                          child: st != null
                              ? _starPhoto(st)
                              : (photos.isEmpty
                                  ? const Center(
                                      child: Icon(Icons.person, size: 44))
                                  : Image.network(photos.first,
                                      fit: BoxFit.cover,
                                      cacheWidth: 300,
                                      errorBuilder: (BuildContext c,
                                              Object e, StackTrace? s) =>
                                          const Center(
                                              child: Icon(Icons.person,
                                                  size: 44))))),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(widget.name,
                              style: const TextStyle(
                                  fontSize: 18, fontWeight: FontWeight.w800)),
                          for (final String d in details)
                            Text(d, style: const TextStyle(fontSize: 12)),
                          Text(
                              '${_vids.length} videos · ${photos.length} photos'
                              '${_liveBusy ? ' · live খোঁজা হচ্ছে…' : ''}',
                              style: const TextStyle(fontSize: 12)),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            if (_busy) const LinearProgressIndicator(),
            Expanded(
              child: TabBarView(
                children: <Widget>[
                  _vids.isEmpty && !_busy
                      ? Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              const Text('No videos found yet'),
                              TextButton(
                                  onPressed: _load,
                                  child: const Text('Retry')),
                            ],
                          ),
                        )
                      : Column(
                          children: <Widget>[
                            Expanded(child: _grid(context, _vids)),
                            if (_catShown < _catTotal)
                              TextButton(
                                  onPressed: _moreCatalogue,
                                  child: Text(
                                      'More catalogue videos ($_catShown/$_catTotal)')),
                          ],
                        ),
                  photos.isEmpty
                      ? Center(
                          child: Text(_busy || _liveBusy
                              ? 'Photos লোড হচ্ছে…'
                              : 'No photos yet'))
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
                            return InkWell(
                              onTap: () => _openPhoto(i),
                              child: Image.network(photos[i],
                                  fit: BoxFit.cover,
                                  cacheWidth: 360,
                                  errorBuilder: (BuildContext c, Object e,
                                          StackTrace? s) =>
                                      const Icon(Icons.broken_image)),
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

/// Full-screen photo viewer: swipe between gallery photos, pinch
/// zoom, lazy (PageView builds neighbours only).
class _PhotoViewer extends StatefulWidget {
  const _PhotoViewer({required this.photos, required this.start});
  final List<String> photos;
  final int start;

  @override
  State<_PhotoViewer> createState() => _PhotoViewerState();
}

class _PhotoViewerState extends State<_PhotoViewer> {
  late final PageController _pages = PageController(
      initialPage: widget.photos.isEmpty
          ? 0
          : widget.start.clamp(0, widget.photos.length - 1));

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    final List<String> photos = widget.photos;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(backgroundColor: Colors.black),
      body: PageView.builder(
        controller: _pages,
        itemCount: photos.length,
        itemBuilder: (BuildContext context, int i) => InteractiveViewer(
          child: Center(
            child: Image.network(photos[i],
                fit: BoxFit.contain,
                cacheWidth: 1080,
                errorBuilder: (BuildContext c, Object e, StackTrace? s) =>
                    const Icon(Icons.broken_image, color: Colors.white)),
          ),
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
class JavShortsScreen extends StatefulWidget {
  const JavShortsScreen({super.key, this.actress = ''});
  final String actress;
  @override
  State<JavShortsScreen> createState() => _JavShortsState();
}

class _JavShortsState extends State<JavShortsScreen> with _GateLoad {
  List<JavItem> _items = <JavItem>[];
  final Map<int, AdultServer?> _streams = <int, AdultServer?>{};
  final Set<int> _resolving = <int>{};
  final PageController _pages = PageController();
  bool _busy = true;
  int _page = 0;
  bool _autoplay = false; // until pref read; default ON (see initState)
  Timer? _settle; // legacy hook; inline view mounts on rebuild
  bool _launching = false;
  int _loadGen = 0;

  @override
  void initState() {
    super.initState();
    shortLiked.load();
    shortSaved.load();
    getPref('javShortsAutoplay').then((String? v) {
      if (!mounted) return;
      setState(() => _autoplay = v == null || v == '1');
      _armAutoplay(_page);
    });
    gateLoad(_loadShorts);
  }

  void _loadShorts() {
      // Generation guard: a slow first load overwrote a Retry's
      // result, and stale index-keyed streams pointed at the old
      // list's shorts after a reload.
      final int gen = ++_loadGen;
      JavCatalogue.instance.load();
      fetchJavShorts(actress: widget.actress).then((List<JavItem> r) {
        if (!mounted || gen != _loadGen) return;
        setState(() {
          _items = r;
          _busy = false;
          _page = 0;
          _streams.clear();
          _resolving.clear();
        });
        if (_pages.hasClients) _pages.jumpToPage(0);
        _prefetch(0);
        _armAutoplay(0);
      }).catchError((Object e) {
        debugPrint('shorts load failed: $e');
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
        debugPrint('short stream failed: $e');
        // A throw left the index in _resolving forever: spinner
        // stuck, that short never retried. Stale gen must not
        // unmark the new list's resolve (see above).
        if (mounted && gen == _loadGen) {
          _resolving.remove(j);
          setState(() => _streams[j] = null);
        }
      });
    }
    // Grow the reel from the catalogue near the end (infinite swipe).
    if (i > _items.length - 6 && widget.actress.isEmpty) {
      final JavCatalogue cat = JavCatalogue.instance;
      final Set<String> seen = _items.map((JavItem e) => e.url).toSet();
      final List<JavItem> more = cat.items
          .where((JavItem e) => e.poster.isNotEmpty && seen.add(e.url))
          .take(40)
          .toList();
      if (more.isNotEmpty) {
        setState(() => _items = <JavItem>[..._items, ...more]);
      }
    }
  }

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
    srv ??= await resolveShortStream(tapped);
    if (srv != null && srv.status == 0) srv = null;
    if (!AdultGate.open || !mounted || gen != _loadGen) return;
    if (srv == null || srv.playUrl.isEmpty) {
      // Autoplay never dumps the user into the browser; manual tap does.
      if (manual) await browse(tapped.url);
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
              precacheImage(
                      ResizeImage(NetworkImage(_items[j].poster), width: 720),
                      context)
                  .catchError((Object _) {});
            }
          }
          _armAutoplay(i);
        },
        itemBuilder: (BuildContext context, int i) {
          final JavItem item = _items[i];
          final String name = actressOfTitle(item.title);
          final AdultServer? srv = _streams[i];
          final bool resolving = _resolving.contains(i);
          return Stack(
            fit: StackFit.expand,
            children: <Widget>[
              if (item.poster.isNotEmpty)
                Image.network(item.poster,
                    fit: BoxFit.cover,
                    cacheWidth: 720,
                    errorBuilder: (BuildContext c, Object e, StackTrace? s) =>
                        const SizedBox.shrink()),
              // Inline autoplay: settled page only, proven stream only.
              if (i == _page &&
                  _autoplay &&
                  srv != null &&
                  srv.status != 0 &&
                  srv.streamUrl.isNotEmpty)
                InlineReelVideo(
                    key: ValueKey<String>(srv.streamUrl),
                    url: srv.streamUrl,
                    referer: srv.pageUrl),
              Positioned(
                left: 14,
                right: 14,
                bottom: 28,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        if (item.isUncensored) ...<Widget>[
                          const UBadge(),
                          const SizedBox(width: 6),
                        ],
                        Expanded(
                          child: Text(
                              item.code.isEmpty ? item.siteName : item.code,
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 18,
                                  fontWeight: FontWeight.w900)),
                        ),
                        if (resolving)
                          const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                  strokeWidth: 2, color: Colors.white))
                        else if (srv != null)
                          ServerDot(status: srv.status),
                      ],
                    ),
                    Text(item.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white)),
                    const SizedBox(height: 8),
                    // Wrap, not Row: chip + Play 1080p + like/save +
                    // autoplay + counter overflowed a 320dp reel
                    // (yellow/black stripes over the controls).
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        if (name.isNotEmpty)
                          ActionChip(
                            avatar: const Icon(Icons.person, size: 16),
                            label: Text(name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis),
                            onPressed: () => pushOnce(
                                context,
                                MaterialPageRoute<void>(
                                    builder: (_) =>
                                        ActressProfileScreen(name: name))),
                          ),
                        FilledButton.icon(
                          icon: const Icon(Icons.play_arrow),
                          label: Text(srv == null
                              ? 'Play'
                              : 'Play ${srv.quality > 0 ? '${srv.quality}p' : ''}'),
                          onPressed: () => _play(i, manual: true),
                        ),
                        MarkButtons(
                            id: item.url,
                            liked: shortLiked,
                            saved: shortSaved,
                            color: Colors.white),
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
                            setState(() => _autoplay = !_autoplay);
                            setPref('javShortsAutoplay',
                                _autoplay ? '1' : '0');
                            // Inline view mounts/unmounts on rebuild.
                          },
                        ),
                        Text('${i + 1}/${_items.length}',
                            style: const TextStyle(color: Colors.white70)),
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

// ---------------------------------------------------------------- JAV AI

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

  static const List<String> _taglines = <String>[
    'কী ধরনের ভিডিও খুঁজছো, বলো তো?',
    'Actress-এর নাম বললেই তার ভিডিও এনে দিচ্ছি',
    'Uncensored চাইলে শুধু বলো',
    'Code জানা থাকলে code-টাই দাও',
  ];

  @override
  void initState() {
    super.initState();
    _chat.add(<String, dynamic>{
      'r': 'm',
      't': 'হাই Ruposh! ${_taglines[DateTime.now().minute % _taglines.length]}',
      'cards': <JavItem>[],
    });
    gateLoad(() {
      _restore();
      JavCatalogue.instance.load();
    });
  }

  Future<void> _restore() async {
    try {
      final String? saved = await getPref('javAiHistory');
      if (saved == null || saved.isEmpty) return;
      final List<dynamic> list = jsonDecode(saved) as List<dynamic>;
      if (!mounted) return;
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
            if (e['r'] == 'm' && text.startsWith('হাই Ruposh!')) continue;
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
      debugPrint('JAV AI history restore failed: $e');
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
    setState(() {
      _chat.add(<String, dynamic>{'r': 'u', 't': q, 'cards': <JavItem>[]});
      _busy = true;
    });
    try {
      await _sendInner(q);
    } catch (e) {
      debugPrint('JAV AI send failed: $e');
      if (mounted) {
        setState(() {
          _busy = false;
          _chat.add(<String, dynamic>{
            'r': 'm',
            't': 'উত্তর আনা গেল না। আবার চেষ্টা করো।',
            'cards': <JavItem>[],
          });
        });
      }
    }
  }

  Future<void> _sendInner(String q) async {
    await JavCatalogue.instance.load();
    final JavCatalogue cat = JavCatalogue.instance;
    // Verified evidence first: only catalogue codes may become cards.
    final bool greeting = RegExp(
            r'^(hi|hello|hey|হাই|হ্যালো|আসসালামু|কেমন আছো)[\s!.]*$',
            caseSensitive: false)
        .hasMatch(q);
    List<JavItem> evidence = <JavItem>[];
    if (!greeting) {
      final JavItem? exact = cat.exact(q);
      evidence = exact != null
          ? <JavItem>[exact]
          : cat.search(q, limit: 6);
    }
    final String evidenceText = evidence
        .map((JavItem i) =>
            '${i.code} | ${i.isUncensored ? 'uncensored' : 'censored/unknown'} | ${i.title}')
        .join('\n');
    final List<Map<String, String>> history = _chat
        .map((Map<String, dynamic> m) =>
            <String, String>{'r': '${m['r']}', 't': '${m['t']}'})
        .toList();
    String reply = greeting
        ? ''
        : await javAiReply(q, history, evidence: evidenceText);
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
            r'দাও|দেখাও|সাজেস্ট|suggest|recommend|ভিডিও|code|কোড|খুঁজ',
            caseSensitive: false)
        .hasMatch(q);
    if (cards.isEmpty && asked && evidence.isNotEmpty) {
      cards.addAll(evidence.take(6));
    }
    if (reply.isEmpty) {
      reply = greeting
          ? 'হাই! কী ধরনের ভিডিও খুঁজছো বলো, আমি catalogue থেকে verified '
              'code এনে দিচ্ছি।'
          : cards.isNotEmpty
              ? 'Catalogue থেকে verified এইগুলো পেলাম:'
              : 'এইটা catalogue-এ verified পেলাম না, তাই বানিয়ে বলছি না। '
                  'Actress বা ধরনটা আরেকটু স্পষ্ট করে বলো।';
    }
    if (!mounted) return;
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

  Widget _buildOpen(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('JAV AI')),
      body: Column(
        children: <Widget>[
          Expanded(
            child: ListView.builder(
              controller: _scroll,
              padding: const EdgeInsets.all(12),
              itemCount: _chat.length,
              itemBuilder: (BuildContext context, int i) {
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
                          SelectableText('${m['t']}'),
                          for (final JavItem it in cards)
                            ListTile(
                              dense: true,
                              leading: it.poster.isEmpty
                                  ? const Icon(Icons.movie)
                                  : Image.network(it.poster,
                                      width: 64,
                                      height: 44,
                                      fit: BoxFit.cover,
                                      cacheWidth: 180,
                                      errorBuilder: (BuildContext c,
                                              Object e, StackTrace? s) =>
                                          const Icon(Icons.movie)),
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
                                    tooltip: 'Copy code',
                                    icon: const Icon(Icons.copy, size: 16),
                                    onPressed: () => Clipboard.setData(
                                        ClipboardData(text: it.code)),
                                  ),
                                ],
                              ),
                              subtitle: Text(
                                '${it.isUncensored ? 'Uncensored' : 'Censored/unknown'} · ${it.title}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              onTap: () => pushOnce(
                                  context,
                                  MaterialPageRoute<void>(
                                      builder: (_) =>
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
          if (_busy) const LinearProgressIndicator(),
          SizedBox(
            height: 44,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              children: <String>[
                'Uncensored সাজেস্ট করো',
                'Married wife ধরনের ভিডিও দাও',
                'Big bust actress-এর ভিডিও দাও',
                'Surprise me',
              ].map((String c) {
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ActionChip(
                      label: Text(c), onPressed: () => _send(c)),
                );
              }).toList(),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(10),
            child: TextField(
              controller: _box,
              decoration: InputDecoration(
                hintText: 'বাংলায় জিজ্ঞেস করো…',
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

// ------------------------------------------- western / generic / indian

class WesternScreen extends StatefulWidget {
  const WesternScreen({super.key});
  @override
  State<WesternScreen> createState() => _WesternState();
}

class _WesternState extends State<WesternScreen> with _GateLoad {
  final TextEditingController _box = TextEditingController();
  List<JavItem> _items = <JavItem>[];
  bool _busy = false;
  bool _keepTrailers = false;
  int _searchGen = 0;

  Future<void> _search() async {
    final String q = _box.text.trim();
    if (q.isEmpty || !AdultGate.open) return;
    final int gen = ++_searchGen;
    setState(() => _busy = true);
    try {
      final List<JavItem> r = await westernSearch(q,
          enabled: AdultGate.enabledSiteIds, keepTrailers: _keepTrailers);
      if (!mounted || gen != _searchGen) return;
      setState(() => _items = r);
    } catch (e) {
      debugPrint('western search failed: $e');
    } finally {
      if (mounted && gen == _searchGen) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _box.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Western')),
      body: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: _box,
              decoration: InputDecoration(
                hintText: 'FullPorn · xMovies · PissVids · AnalVids…',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: IconButton(
                    icon: const Icon(Icons.travel_explore),
                    onPressed: _search),
                border: const OutlineInputBorder(),
              ),
              onSubmitted: (_) => _search(),
            ),
          ),
          SwitchListTile(
            dense: true,
            title: const Text('Show trailers (0-3 min)'),
            subtitle:
                const Text('PissVids/AnalVids always fully shown'),
            value: _keepTrailers,
            onChanged: (bool v) {
              setState(() => _keepTrailers = v);
              // Toggle used to do nothing until a manual re-search.
              if (_box.text.trim().isNotEmpty) _search();
            },
          ),
          if (_busy) const LinearProgressIndicator(),
          Expanded(
            child: _items.isEmpty
                ? const Center(child: Text('Search to load videos'))
                : _grid(context, _items),
          ),
        ],
      ),
    );
  }
}

/// Exclusive (top-4 first: Fapello, LeakGallery, PimpBunny, EroThots,
/// then Wetreel/Reddit) and Hentai sections. Browse + search lists;
/// tapping a card opens the same Where/Source detail, and the site
/// button opens the website itself via browse().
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
  List<JavItem> _items = <JavItem>[];
  bool _busy = false;
  int _loadGen = 0;

  @override
  void initState() {
    super.initState();
    gateLoad(() => _load(''));
  }

  Future<void> _load(String q) async {
    if (!AdultGate.open) return;
    final int gen = ++_loadGen;
    setState(() => _busy = true);
    final List<AdultSite> sites = widget.sites
        .where((AdultSite s) => AdultGate.siteOn(s.id))
        .toList();
    try {
      // Per-site catch: one throwing site used to lose every list and
      // leave _busy spinning forever.
      final List<List<JavItem>> all = await Future.wait(sites.map(
          (AdultSite s) => genericAdultList(s, q).catchError(
              (Object e) => <JavItem>[])));
      if (!mounted || gen != _loadGen) return;
      final Set<String> seen = <String>{};
      setState(() {
        _items = all
            .expand((List<JavItem> l) => l)
            .where((JavItem i) => seen.add(i.url))
            .toList();
      });
    } finally {
      if (mounted && gen == _loadGen) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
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
                    avatar: const Icon(Icons.open_in_browser, size: 16),
                    label: Text(s.name),
                    onPressed: () {
                      if (AdultGate.open) browse(s.browseUrl());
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
                children: const <String>[
                  'uncensored', 'censored', '3d', 'ahegao', 'big breasts',
                  'creampie', 'harem', 'milf', 'schoolgirl', 'tentacle',
                ].map((String t) {
                  return Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ActionChip(
                        label: Text(t), onPressed: () => _load(t)),
                  );
                }).toList(),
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
              onSubmitted: _load,
            ),
          ),
          if (_busy) const LinearProgressIndicator(),
          Expanded(
            child: _items.isEmpty && !_busy
                ? const Center(
                    child: Text(
                        'No list loaded — open a site above (Verify), then search again'))
                : _grid(context, _items),
          ),
        ],
      ),
    );
  }
}

/// Indian platforms (Ullu etc.) with the exact logos from
/// indian-logos.js (data URIs). Tap = search that platform's series.
class IndianPlatformsScreen extends StatefulWidget {
  const IndianPlatformsScreen({super.key});
  @override
  State<IndianPlatformsScreen> createState() => _IndianPlatformsState();
}

class _IndianPlatformsState extends State<IndianPlatformsScreen>
    with _GateLoad {
  List<String>? _namesCache;
  Object? _namesSrc;
  @override
  void initState() {
    super.initState();
    // Was stateless with no load trigger: opened before the catalogue
    // finished, "Logos loading…" stayed forever.
    gateLoad(() {
      JavCatalogue.instance.load().then((_) {
        if (mounted) setState(() {});
      });
    });
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    final Map<String, String> logos = JavCatalogue.instance.indianLogos;
    if (_namesCache == null || !identical(_namesSrc, logos)) {
      _namesSrc = logos;
      _namesCache = logos.keys.toList()..sort();
    }
    final List<String> names = _namesCache!;
    return Scaffold(
      appBar: AppBar(title: const Text('Indian Platforms')),
      body: names.isEmpty
          ? const Center(child: Text('Logos loading with catalogue…'))
          : GridView.builder(
              padding: const EdgeInsets.all(10),
              gridDelegate:
                  SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: gridCols(context, target: 115),
                crossAxisSpacing: 10,
                mainAxisSpacing: 10,
                childAspectRatio: 1.1,
              ),
              itemCount: names.length,
              itemBuilder: (BuildContext context, int i) {
                final String name = names[i];
                final String data = logos[name] ?? '';
                final Uint8List? bytes =
                    data.isEmpty ? null : _logoBytes(data);
                final Widget logo = bytes == null
                    ? CircleAvatar(
                        child: Text(name.isEmpty ? '?' : name[0]))
                    : Image.memory(bytes,
                        cacheWidth: 192,
                        height: 48,
                        fit: BoxFit.contain,
                        errorBuilder: (BuildContext c, Object e,
                                StackTrace? s) =>
                            CircleAvatar(
                                child:
                                    Text(name.isEmpty ? '?' : name[0])));
                return InkWell(
                  onTap: () => pushOnce(
                      context,
                      MaterialPageRoute<void>(
                          builder: (_) =>
                              _PlatformSearchScreen(name: name))),
                  child: Card(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: <Widget>[
                        logo,
                        const SizedBox(height: 6),
                        Text(name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style:
                                const TextStyle(fontWeight: FontWeight.w700)),
                      ],
                    ),
                  ),
                );
              },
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
  List<JavItem> _items = <JavItem>[];
  bool _busy = true;

  @override
  void initState() {
    super.initState();
    gateLoad(() {
      studioSearch(widget.name, enabled: AdultGate.enabledSiteIds)
          .then((List<JavItem> r) {
        if (!mounted) return;
        setState(() {
          _items = r;
          _busy = false;
        });
      }).catchError((Object e) {
        debugPrint('platform search failed: $e');
        if (mounted) setState(() => _busy = false);
      });
    });
  }

  @override
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

  Widget _buildOpen(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
          title: Text(widget.name,
              maxLines: 1, overflow: TextOverflow.ellipsis)),
      body: _busy
          ? const Center(child: CircularProgressIndicator())
          : _items.isEmpty
              ? const Center(child: Text('No series found yet'))
              : _grid(context, _items),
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
        debugPrint('Collect restore failed: $e');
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
  Widget build(BuildContext context) =>
      _gateGuard(() => _buildOpen(context));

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
                    setState(() {
                      _entries = <Map<String, String>>[
                        ..._entries,
                        <String, String>{
                          'url': url,
                          'code': codeInText(url),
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
                    browse(s.browseUrl());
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
                    if (AdultGate.open && u.startsWith('http')) browse(u);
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
      debugPrint('JAVair play failed: $e');
      if (mounted) {
        setState(() {
          _note = '${ch.name} stream এখন পাওয়া গেল না, আবার চেষ্টা করুন।';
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
      _note = '${ch.name} queue তৈরি হচ্ছে…';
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
          ? 'SupJav Verify লাগবে — নিচের Verify চাপুন, তারপর আবার channel চাপুন।'
          : '${ch.name} stream এখন পাওয়া গেল না, আবার চেষ্টা করুন।');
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
                    browse('https://supjav.com/');
                  } else {
                    // Was a dead tap when SupJav site toggle is OFF.
                    setState(() => _note =
                        'SupJav site OFF আছে — Adult sites থেকে ON করুন, তারপর Verify করুন।');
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
        debugPrint('exclusiveCreatorMeta load failed: $e');
      }
    });
    fetchExclusiveCreators().then((List<CreatorItem> r) {
      if (!mounted) return;
      setState(() {
        _creators = r;
        _busy = false;
      });
    }).catchError((Object e) {
      debugPrint('exclusive load failed: $e');
      if (mounted) setState(() => _busy = false);
    });
    });
  }

  void _marksChanged() {
    if (mounted) setState(() {});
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
                  c.source == _source ||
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
              decoration: const InputDecoration(
                hintText: 'Search creators…',
                prefixIcon: Icon(Icons.search),
                border: OutlineInputBorder(),
              ),
              onChanged: (String v) =>
                  setState(() => _q = v.trim().toLowerCase()),
            ),
          ),
          if (_busy) const LinearProgressIndicator(),
          Expanded(
            child: shown.isEmpty && !_busy
                ? Center(
                    child: Text(_source == 'Saved' || _source == 'Liked'
                        ? 'এখনো কিছু $_source করা হয়নি'
                        : 'Creators load হয়নি — site খুলে Verify করে আবার আসুন'))
                : GridView.builder(
                    padding: const EdgeInsets.all(10),
                    gridDelegate:
                        SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: gridCols(context, target: 115),
                      crossAxisSpacing: 10,
                      mainAxisSpacing: 10,
                      childAspectRatio: 0.72,
                    ),
                    itemCount: shown.length,
                    itemBuilder: (BuildContext context, int i) {
                      final CreatorItem c = shown[i];
                      final String img =
                          c.avatar.isNotEmpty ? c.avatar : c.cover;
                      return InkWell(
                        onTap: () => pushOnce(
                            context,
                            MaterialPageRoute<void>(
                                builder: (_) => _CreatorScreen(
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
                                        : Image.network(img,
                                            fit: BoxFit.cover,
                                            width: double.infinity,
                                            cacheWidth: 300,
                                            errorBuilder:
                                                (BuildContext ctx, Object e,
                                                        StackTrace? s) =>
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
                                '${c.source} · ${c.photos.length} photos · ${c.videos.length} videos',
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
                                    final String u =
                                        _url(photos[i]);
                                    if (AdultGate.open &&
                                        u.startsWith('http')) {
                                      browse(u);
                                    }
                                  },
                                  child: img.isEmpty
                                      ? const Icon(Icons.photo)
                                      : Image.network(img,
                                          fit: BoxFit.cover,
                                          cacheWidth: 360,
                                          errorBuilder: (BuildContext c,
                                                  Object e, StackTrace? s) =>
                                              const Icon(Icons.broken_image)),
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
                            : Image.network(img,
                                width: 72,
                                height: 48,
                                fit: BoxFit.cover,
                                cacheWidth: 240,
                                errorBuilder: (BuildContext c, Object e,
                                        StackTrace? s) =>
                                    const Icon(Icons.movie)),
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
                          if (path.endsWith('.mp4') ||
                              path.endsWith('.m3u8')) {
                            await play(<String>[u],
                                <String>['${v['t'] ?? creator.name}'], 0);
                          } else if (u.startsWith('http')) {
                            await browse(u);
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
  String _source = 'Wetreel'; // Wetreel | Reddit | Saved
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
        debugPrint('reelSavedMeta load failed: $e');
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
      debugPrint('reelSavedMeta persist failed: $e');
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
      List<ReelItem> r = source == 'Reddit'
          ? await fetchRedditReels()
          : await fetchWetreelReels();
      // A page of non-video posts is not "no reels": walk a few
      // pages before giving up (cursor already advanced).
      var page = 1;
      while (r.isEmpty && page < 3 && gen == _loadGen && source == _source) {
        page++;
        r = source == 'Reddit'
            ? await fetchRedditReels(page: page)
            : await fetchWetreelReels(page: page);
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
      debugPrint('wetreel load failed: $e');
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
      final List<ReelItem> r = source == 'Reddit'
          ? await fetchRedditReels(page: next)
          : await fetchWetreelReels(page: next);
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
      debugPrint('wetreel more failed: $e');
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
              e.streamUrl.startsWith('http') && seen.add(e.streamUrl))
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
        title: const Text('Wetreel',
            maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: <Widget>[
          for (final String n in <String>['Wetreel', 'Reddit', 'Saved'])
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
                              ? 'Saved reel নেই — bookmark চাপুন'
                              : lastReelFetchError.isEmpty
                                  ? 'Reel load হয়নি'
                                  : 'Reel load হয়নি ($lastReelFetchError)',
                          style: const TextStyle(color: Colors.white)),
                      if (_source != 'Saved') ...<Widget>[
                        TextButton(
                            onPressed: _load, child: const Text('Retry')),
                        TextButton(
                            onPressed: () {
                              if (!AdultGate.open) return;
                              browse(_source == 'Reddit'
                                  ? 'https://www.reddit.com/r/nsfw/'
                                  : 'https://www.redgifs.com/');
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
                                ResizeImage(NetworkImage(shown[j].poster),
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
                          Image.network(r.poster,
                              fit: BoxFit.cover,
                              cacheWidth: 720,
                              errorBuilder: (BuildContext c, Object e,
                                      StackTrace? s) =>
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
                                  : r.pageUrl),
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
